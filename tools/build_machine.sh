#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# build_machine.sh — the ORE whole-machine construction entry point.
#
# Constructs the complete bootable ORE machine image from the DECLARED
# machine description (machine/machine.conf) plus the declared construction
# inputs. This is the single source of truth for construction: every address,
# size, ownership boundary, and limit below is DERIVED FROM the machine
# description, and the assembled images are VALIDATED AGAINST the declared
# regions before the boot image is combined.
#
# Pipeline:
#   1. build the ORE machine-semantic driver (stdlib/machine.ore) and use it to
#      validate machine.conf — reject an invalid description before
#      construction. ORE, not Python, owns the machine semantics.
#   2. compile the compiler task source (or use --compiler-s <file.s> to
#      construct from a pre-emitted compiler assembly — the in-machine
#      rebuild path of the third loop).
#   3. build the ramdisk closure blob (deterministic transitive-#include
#      walk) and emit it as raw .byte directives.
#   4. assemble the TASK image at task_base; extract symbol addresses.
#   5. assemble the KERNEL image (loader + kernel.s + runtime) at kernel_base.
#   6. patch the kernel task/ramdisk/stack/heap slots and the task heap slots
#      from the ORE-derived construction plan.
#   7. validate the assembled images against the declared regions.
#   8. combine: kernel padded to kernel_pad + [task_size:8][task] -> final.bin.
#   9. emit the construction manifest + provenance record.
#
# Output (written to <outdir>/, created fresh):
#   compiler.s          the compiler task assembly used
#   task.bin            assembled+patched task image
#   kern.bin            assembled+patched kernel image
#   final.bin           the complete bootable machine image
#   construction.manifest   deterministic record of every input, transform,
#                           and produced-artifact hash
#
# Usage:
#   tools/build_machine.sh <outdir>
#   tools/build_machine.sh <outdir> --compiler-s <file.s>
#
# Deterministic: the same declared inputs produce byte-identical final.bin.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF=machine/machine.conf
OUTDIR="${1:-build/machine}"
[ -n "${2:-}" ] && [ "$2" = "--compiler-s" ] && COMPILER_S="${3:-}"

mkdir -p "$OUTDIR"
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-machine.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# ---- 1. build the ORE machine-semantic driver, then validate the machine
# description with it. ORE is the semantic authority; the shell only consumes
# the ORE-emitted model and plan. ----
if ! ./tools/ore.sh stdlib/machine.ore "$SCRATCH/machine.s" 2> "$SCRATCH/machine.err"; then
    echo "build_machine: machine-semantic driver build failed" >&2
    cat "$SCRATCH/machine.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "build_machine: no macOS SDK (xcrun)" >&2; exit 1; }
if ! as -arch arm64 -o "$SCRATCH/machine.o" "$SCRATCH/machine.s" 2> "$SCRATCH/machine-as.err" \
   || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/machine_ore" "$SCRATCH/machine.o" -lSystem -syslibroot "$SDKS" 2> "$SCRATCH/machine-ld.err"; then
    echo "build_machine: machine-semantic driver as/ld failed" >&2
    head -10 "$SCRATCH/machine-as.err" >&2
    head -10 "$SCRATCH/machine-ld.err" >&2
    exit 1
fi
if ! "$SCRATCH/machine_ore" "$CONF" validate >&2; then
    echo "build_machine: invalid machine description (rejected by ORE before construction)" >&2
    exit 1
fi

# ---- load the ORE-derived model into shell variables (key.dotted -> key_) ----
eval "$("$SCRATCH/machine_ore" "$CONF" dump)"
: "${memory_task_base:?}" "${memory_kernel_base:?}" "${image_kernel_max:?}" \
  "${image_kernel_pad:?}" "${memory_heap_base:?}" "${memory_heap_end:?}" \
  "${memory_stack_top:?}" "${memory_stack_floor:?}" "${memory_ram_top:?}" \
  "${task_name:?}" "${task_entry:?}" "${task_argc:?}" "${task_argv:?}" \
  "${ramdisk_root:?}" "${build_compiler:?}" "${build_backend:?}" \
  "${build_kernel_source:?}" "${build_runtime_source:?}" "${build_loader_source:?}"

# task.argv is comma-separated; split into argv0..argvN
IFS=',' read -r -a ARGV <<< "$task_argv"

# ---- 2. compiler task assembly (from source, or a provided rebuild) ----
if [ -n "${COMPILER_S:-}" ]; then
    cp "$COMPILER_S" "$OUTDIR/compiler.s"
    echo "build_machine: using provided compiler assembly: $COMPILER_S"
else
    if ! ./tools/ore.sh "$build_compiler" "$OUTDIR/compiler.s" 2> "$SCRATCH/compiler.err"; then
        echo "build_machine: compiler build failed" >&2
        cat "$SCRATCH/compiler.err" >&2
        exit 1
    fi
    echo "build_machine: compiler task built from $build_compiler (backend $build_backend)"
fi
sed 's/^_start:/_ore_task:/' "$OUTDIR/compiler.s" > "$SCRATCH/compiler.ren.s"

# ---- 3. ramdisk closure blob (deterministic walk of the #include closure) ----
BLOB_OUT=$(python3 - "$SCRATCH/blobs.s" "$ramdisk_root" "${ARGV[@]}" <<'EOF'
import sys, struct
root = sys.argv[2]
seen, files, queue = set(), [], [root]
while queue:
    f = queue.pop(0)
    if f in seen:
        continue
    seen.add(f); files.append(f)
    for line in open(f):
        line = line.strip()
        if line.startswith('#include "') and line.endswith('"'):
            dep = "stdlib/" + line[len('#include "'):-1]
            if dep not in seen:
                queue.append(dep)
buf = bytearray(struct.pack("<Q", len(files)))
for f in files:
    data = open(f, "rb").read(); name = f.encode()
    buf += struct.pack("<Q", len(name)) + name + struct.pack("<Q", len(data)) + data
out = [".section __DATA,__data", "_sources:"]
for i in range(0, len(buf), 8):
    out.append("    .byte " + " ".join(str(b) for b in buf[i:i+8].ljust(8, b"\x00")))
out.append("_task_argv:")
argv = sys.argv[3:]
for i in range(len(argv)):
    out.append("    .quad _argv%d" % i)
for i, a in enumerate(argv):
    out.append("_argv%d: .asciz \"%s\"" % (i, a))
out.append(".text")
open(sys.argv[1], "w").write("\n".join(out) + "\n")
print(len(buf))
EOF
)
BLOB_SIZE=$(echo "$BLOB_OUT" | tail -1)
[ -n "$BLOB_SIZE" ] || { echo "build_machine: blob build failed" >&2; exit 1; }

# ---- 4. assemble the TASK image ----
cat "$SCRATCH/compiler.ren.s" "$SCRATCH/blobs.s" "$build_runtime_source" > "$SCRATCH/task.s"
if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$OUTDIR/task.bin" "$memory_task_base" --symbols > "$SCRATCH/task.log"; then
    echo "build_machine: task assembly failed" >&2
    exit 1
fi
TASK_ENTRY=$(awk '$1=="symbol" && $2=="'"$task_entry"'" {print $4}' "$SCRATCH/task.log")
SRC_ADDR=$(awk '$1=="symbol" && $2=="_sources" {print $4}' "$SCRATCH/task.log")
ARGV_ADDR=$(awk '$1=="symbol" && $2=="_task_argv" {print $4}' "$SCRATCH/task.log")
HEAP_ADDR=$(awk '$1=="symbol" && $2=="_heap_cursor" {print $4}' "$SCRATCH/task.log")
HEAP_END_ADDR=$(awk '$1=="symbol" && $2=="_heap_end" {print $4}' "$SCRATCH/task.log")
[ -n "$TASK_ENTRY" ] && [ -n "$SRC_ADDR" ] && [ -n "$ARGV_ADDR" ] && [ -n "$HEAP_ADDR" ] && [ -n "$HEAP_END_ADDR" ] \
    || { echo "build_machine: task symbols missing" >&2; exit 1; }
TASK_SIZE=$(wc -c < "$OUTDIR/task.bin" | tr -d ' ')

# ---- 7a. task-image validation against declared regions ----
# Entry must lie inside the assembled task image. (shell arithmetic is
# decimal, so the hex symbol addresses are normalized first)
dec() { printf '%d' "$1"; }
TASK_BASE_D=$(dec "$memory_task_base")
TASK_ENTRY_D=$(dec "$TASK_ENTRY")
STACK_FLOOR_D=$(dec "$memory_stack_floor")
SRC_ADDR_D=$(dec "$SRC_ADDR")
TASK_END=$((TASK_BASE_D + TASK_SIZE))
if [ "$TASK_ENTRY_D" -lt "$TASK_BASE_D" ] || [ "$TASK_ENTRY_D" -ge "$TASK_END" ]; then
    echo "build_machine: task entry $TASK_ENTRY not inside task image [0x%x,0x%x)" \
        "$memory_task_base" "$TASK_END" >&2
    exit 1
fi
# The task image must fit below the declared stack floor (its block must not
# collide with the stack region). stack_floor == task block end (2 MiB).
if [ "$TASK_END" -gt "$STACK_FLOOR_D" ]; then
    echo "build_machine: task image (%d bytes) exceeds the task block [0x%x,0x%x)" \
        "$TASK_SIZE" "$memory_task_base" "$memory_stack_floor" >&2
    exit 1
fi
# The ramdisk blob must lie inside the task image.
SRC_END=$((SRC_ADDR_D + BLOB_SIZE))
if [ "$SRC_ADDR_D" -lt "$TASK_BASE_D" ] || [ "$SRC_END" -gt "$TASK_END" ]; then
    echo "build_machine: ramdisk blob not inside task image" >&2
    exit 1
fi

# ---- patch the task image: heap cursor -> heap_base, heap end -> heap_end,
# UART base -> declared device address (the runtime's _uart_base slot; ORE
# owns the device mapping, the .quad default in ore_rt.s is a placeholder) ----
patch_task() { # $1 = file, $2 = symbol addr, $3 = value
    python3 - "$1" "$2" "$3" "$memory_task_base" <<'PYEOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 0) - int(sys.argv[4], 0)
img[off:off+8] = struct.pack("<Q", int(sys.argv[3], 0) & 0xFFFFFFFFFFFFFFFF)
open(sys.argv[1], "wb").write(bytes(img))
PYEOF
}
patch_task "$OUTDIR/task.bin" "$HEAP_ADDR" "$memory_heap_base"
patch_task "$OUTDIR/task.bin" "$HEAP_END_ADDR" "$memory_heap_end"
UART_ADDR=$(awk '$1=="symbol" && $2=="_uart_base" {print $4}' "$SCRATCH/task.log")
if [ -n "$UART_ADDR" ]; then
    patch_task "$OUTDIR/task.bin" "$UART_ADDR" "$device_uart_base"
    echo "build_machine: patched _uart_base -> $device_uart_base (ORE device plan)"
fi

# ---- 5. assemble the KERNEL image ----
cat "$build_loader_source" "$build_kernel_source" "$build_runtime_source" > "$SCRATCH/kern.s"
if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$OUTDIR/kern.bin" "$memory_kernel_base" --symbols > "$SCRATCH/kern.log"; then
    echo "build_machine: kernel assembly failed" >&2
    exit 1
fi
KERN_SIZE=$(wc -c < "$OUTDIR/kern.bin" | tr -d ' ')
if [ "$KERN_SIZE" -ge "$image_kernel_max" ]; then
    echo "build_machine: kernel image %d bytes >= kernel_max %d" "$KERN_SIZE" "$image_kernel_max" >&2
    exit 1
fi

# ---- cross-check: the ORE-derived allocator/image constants must agree
# with the handwritten kernel's movk declarations (tests/kernel.s hard-codes
# them as 16-bit immediates). ORE owns the values; kernel.s is validated
# against the ORE plan so a description/kernel drift is rejected at build time.
"$SCRATCH/machine_ore" "$CONF" plan > "$SCRATCH/plan.txt" || exit 1
alloc_base=$(awk -F'=' '$1=="plan.kernel.allocator_base" {print $2}' "$SCRATCH/plan.txt")
alloc_end=$(awk -F'=' '$1=="plan.kernel.allocator_end" {print $2}' "$SCRATCH/plan.txt")
check_alloc_const() { # $1 = label, $2 = hex addr, $3 = kernel.s register name
    local hi
    hi=$(printf '0x%x' $(( $2 >> 16 )))   # the bits-16-31 immediate kernel.s encodes
    hi=${hi#0x}                            # strip 0x for the movk literal
    if grep -q "movk $3, #0x${hi}" "$build_kernel_source"; then
        echo "kernel-declared $1 ($2) agrees with the ORE plan"
    else
        echo "build_machine: kernel.s does not declare $1 as the ORE plan requires ($2)" >&2
        exit 1
    fi
}
check_alloc_const "allocator_base" "$alloc_base" "x9"
check_alloc_const "allocator_end" "$alloc_end" "x10"
echo "cross-check: allocator/image constants agree with the ORE plan"

patch_kernel() { # $1 = symbol, $2 = value
    local addr hex
    addr=$(awk -v s="$1" '$1=="symbol" && $2==s {print $4}' "$SCRATCH/kern.log")
    [ -n "$addr" ] || { echo "build_machine: kernel symbol $1 missing" >&2; exit 1; }
    hex=$(printf "0x%x" "$((addr - memory_kernel_base))")
    python3 - "$OUTDIR/kern.bin" "$hex" "$2" <<'PYEOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 0)
img[off:off+8] = struct.pack("<Q", int(sys.argv[3], 0) & 0xFFFFFFFFFFFFFFFF)
open(sys.argv[1], "wb").write(bytes(img))
PYEOF
}
patch_kernel _task_entry "$TASK_ENTRY"
patch_kernel _task_argc "$task_argc"
patch_kernel _task_argv_ptr "$ARGV_ADDR"
patch_kernel _task_ab 0
patch_kernel _rd_base "$SRC_ADDR"
patch_kernel _rd_size "$BLOB_SIZE"
patch_kernel _ram_top "$memory_ram_top"
patch_kernel _task_stack_top "$memory_stack_top"
patch_kernel _task_stack_floor "$memory_stack_floor"
patch_kernel _heap_end "$memory_heap_end"
patch_kernel _uart_base "$device_uart_base"

# ---- 8. combine: kernel padded to kernel_pad + [task_size:8][task] ----
python3 - "$OUTDIR/kern.bin" "$OUTDIR/task.bin" "$OUTDIR/final.bin" "$image_kernel_pad" <<'PYEOF'
import sys, struct
kern = open(sys.argv[1], "rb").read()
task = open(sys.argv[2], "rb").read()
pad_to = int(sys.argv[4], 0)
pad = (pad_to - len(kern)) % pad_to
out = kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task
open(sys.argv[3], "wb").write(out)
PYEOF
FINAL_SIZE=$(wc -c < "$OUTDIR/final.bin" | tr -d ' ')

# ---- 9. construction manifest + provenance ----
python3 - "$OUTDIR" "$CONF" "$BLOB_SIZE" "$TASK_ENTRY" "$ARGV_ADDR" "$SRC_ADDR" \
    "$build_compiler" "$build_backend" "$build_kernel_source" "$build_runtime_source" \
    "$build_loader_source" "$build_assembler" "stdlib/machine.ore" <<'PYEOF'
import sys, hashlib, os, glob

out, conf = sys.argv[1], sys.argv[2]
blob_size = int(sys.argv[3])
task_entry, argv_addr, src_addr = sys.argv[4], sys.argv[5], sys.argv[6]
build_compiler, backend = sys.argv[7], sys.argv[8]
kern_src, rt_src, ld_src, asm_tool = sys.argv[9], sys.argv[10], sys.argv[11], sys.argv[12]
machine_semantic = sys.argv[13]

def h(path):
    d = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            d.update(chunk)
    return d.hexdigest()

def norm(path):
    return path[2:] if path.startswith("./") else path

L = []
L.append("ORE machine-construction provenance — schema v1")
L.append("machine.description = %s (%s)" % (conf, h(conf)))
# compiler source closure
srcdir = os.path.dirname(build_compiler)
srcs = sorted(glob.glob(os.path.join(srcdir, "*.ore")))
L.append("compiler.backend = %s" % backend)
L.append("compiler.source = %s (%s)" % (build_compiler, h(build_compiler)))
for s in srcs:
    L.append("compiler.source %s (%s)" % (norm(s), h(s)))
L.append("seed = seed/obecir (%s)" % h("seed/obecir"))
L.append("compiler.assembly = compiler.s (%s)" % h(os.path.join(out, "compiler.s")))
# handwritten machine inputs
L.append("input.kernel = %s (%s)" % (kern_src, h(kern_src)))
L.append("input.runtime = %s (%s)" % (rt_src, h(rt_src)))
L.append("input.loader = %s (%s)" % (ld_src, h(ld_src)))
L.append("tool.assembler = %s (%s)" % (asm_tool, h(asm_tool)))
L.append("tool.machine_semantic = %s (%s)" % (machine_semantic, h(machine_semantic)))
L.append("tool.construction = tools/build_machine.sh (%s)" % h("tools/build_machine.sh"))
# ramdisk
L.append("ramdisk.format = ore-ramdisk-v1")
L.append("ramdisk.size = %d" % blob_size)
L.append("ramdisk.root = %s" % build_compiler)
# produced artifacts
for name in ("task.bin", "kern.bin", "final.bin"):
    p = os.path.join(out, name)
    L.append("artifact.%s = %s (%d bytes)" % (name, h(p), os.path.getsize(p)))
L.append("layout.task_entry = %s" % task_entry)
L.append("layout.task_argv = %s" % argv_addr)
L.append("layout.task_sources = %s" % src_addr)
with open(os.path.join(out, "construction.manifest"), "w") as f:
    f.write("\n".join(L) + "\n")
print("construction.manifest written (%d lines)" % len(L))
PYEOF

echo "build_machine: complete"
echo "  final.bin: $FINAL_SIZE bytes"
echo "  task.bin:  $TASK_SIZE bytes (entry $TASK_ENTRY, blob ${BLOB_SIZE}B @ $SRC_ADDR)"
echo "  kern.bin:  $KERN_SIZE bytes (< $image_kernel_max)"
echo "  manifest:  $OUTDIR/construction.manifest"
