#!/bin/bash
# boot_selfhost.sh — THE SECOND SELF-HOSTING LOOP.
#
# The ORE compiler (obec-ir.ore, the seed's own IR pipeline, compiled by the
# seed with the reg backend) runs INSIDE the ORE environment: as an EL0 task
# under the ORE kernel on QEMU virt, preempted by the real timer. It reads
# its OWN SOURCE + all transitive includes from a ramdisk (served by the
# kernel's file syscalls), recompiles itself (--backend reg), and emits the
# assembly to the UART.
#
# The host captures the UART output and compares it byte-for-byte with the
# seed's own output. Identical bytes = the compiler reproduced itself inside
# its own environment = provenance. The emitted .s is then assembled with the
# same tools to rebuild the task image; its SHA-256 must equal the original
# task image (fixed point), and that rebuilt image is booted (reboot proof).
#
# Layout (kernel image stays small; the big payloads ride in the TASK image):
#   KERNEL (0x40000000): loader + kernel.s + runtime. Patched slots:
#     _task_entry   = task entry (the compiler's _start)
#     _task_argc    = 4
#     _task_argv_ptr= task-side _task_argv (array of pointers + strings)
#     _task_ab      = 0  (suppress demo-task UART chatter)
#     _rd_base      = task-side _sources (the ramdisk serves FROM the task
#                     image — EL1 can read block 4, AP=0b01)
#   TASK (0x40800000): the compiler binary + _sources (ramdisk blob: the 11
#     stdlib files) + _task_argv (["obec-ir","--backend","reg","stdlib/obec-ir.ore"])
#     + runtime. _heap_cursor patched to 0x42000000 (the compiler's working
#     set is tens of MB — far above the image at 0x40800000).
#
# Usage: tools/boot_selfhost.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-selfhost.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

echo "boot_selfhost: compiling the compiler (seed reg backend)..."
if ! ./tools/ore.sh stdlib/obec-ir.ore "$SCRATCH/compiler.s" 2> "$SCRATCH/compiler.err"; then
    echo "boot_selfhost: compiler build failed" >&2
    cat "$SCRATCH/compiler.err" >&2
    exit 1
fi
sed 's/^_start:/_ore_task:/' "$SCRATCH/compiler.s" > "$SCRATCH/compiler.ren.s"

# ---- sources blob: transitive #include closure of stdlib/obec-ir.ore ----
# Packed ramdisk format (matches the kernel's _fs_open walker exactly):
#   [nfiles:8] then per file [name_len:8][name bytes][data_len:8][data bytes].
# Emitted as RAW .byte directives — .quad would make the assembler 8-align
# each field and insert padding the walker does not expect.
BLOB_OUT=$(python3 - "$SCRATCH/blobs.s" <<'EOF'
import sys, struct
seen, files, queue = set(), [], ["stdlib/obec-ir.ore"]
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
argv = ["obec-ir", "--backend", "reg", "stdlib/obec-ir.ore"]
out.append("_task_argv:")
for i in range(len(argv)):
    out.append("    .quad _argv%d" % i)
for i, a in enumerate(argv):
    out.append("_argv%d: .asciz \"%s\"" % (i, a))
out.append(".text")
open(sys.argv[1], "w").write("\n".join(out) + "\n")
sys.stderr.write("sources blob: %d files, %d bytes\n" % (len(files), len(buf)))
print(len(buf))
EOF
)
BLOB_SIZE=$(echo "$BLOB_OUT" | tail -1)
echo "sources blob size: $BLOB_SIZE bytes"

# ---- assemble the TASK image ----
cat "$SCRATCH/compiler.ren.s" "$SCRATCH/blobs.s" tests/ore_rt.s > "$SCRATCH/task.s"
if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
    echo "boot_selfhost: task assembly failed" >&2
    exit 1
fi
TASK_ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
SRC_ADDR=$(awk '$1=="symbol" && $2=="_sources" {print $4}' "$SCRATCH/task.log")
ARGV_ADDR=$(awk '$1=="symbol" && $2=="_task_argv" {print $4}' "$SCRATCH/task.log")
HEAP_ADDR=$(awk '$1=="symbol" && $2=="_heap_cursor" {print $4}' "$SCRATCH/task.log")
HEAP_END_ADDR=$(awk '$1=="symbol" && $2=="_heap_end" {print $4}' "$SCRATCH/task.log")
[ -n "$TASK_ENTRY" ] || { echo "task symbols missing" >&2; exit 1; }
echo "task entry=$TASK_ENTRY sources=$SRC_ADDR argv=$ARGV_ADDR heap=$HEAP_ADDR"

# patch the task image: _heap_cursor -> 0x42000000 (compiler working set)
python3 - "$SCRATCH/task.bin" "$HEAP_ADDR" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 16) - 0x40800000
img[off:off+8] = struct.pack("<Q", 0x42000000)
open(sys.argv[1], "wb").write(bytes(img))
print("patched _heap_cursor -> 0x42000000")
EOF
# FZ-ABI-007: bound the task's _malloc bump by the end of the task's mapped
# identity window (L2H_2 covers [0x80000000, 0xC0000000) under -m 3G).
python3 - "$SCRATCH/task.bin" "$HEAP_END_ADDR" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 16) - 0x40800000
img[off:off+8] = struct.pack("<Q", 0xC0000000)
open(sys.argv[1], "wb").write(bytes(img))
print("patched _heap_end -> 0xC0000000")
EOF

# ---- assemble the KERNEL image (no ramdisk: _rd_base is patched to the
# task-side sources blob) ----
cat tools/ore_boot_loader.s tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"; then
    echo "boot_selfhost: kernel assembly failed" >&2
    exit 1
fi
if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
    echo "boot_selfhost: kernel image exceeds the 16 KiB loader-copy limit" >&2
    exit 1
fi
patch_kernel() { # $1 = symbol, $2 = value
    local addr hex
    addr=$(awk -v s="$1" '$1=="symbol" && $2==s {print $4}' "$SCRATCH/kern.log")
    [ -n "$addr" ] || { echo "kernel symbol $1 missing" >&2; exit 1; }
    hex=$(printf "0x%x" "$((addr - 0x40000000))")
    python3 - "$SCRATCH/kern.bin" "$hex" "$2" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 0)
img[off:off+8] = struct.pack("<Q", int(sys.argv[3], 0) & 0xFFFFFFFFFFFFFFFF)
open(sys.argv[1], "wb").write(bytes(img))
EOF
}
patch_kernel _task_entry "$TASK_ENTRY"
patch_kernel _task_argc 4
patch_kernel _task_argv_ptr "$ARGV_ADDR"
patch_kernel _task_ab 0
patch_kernel _rd_base "$SRC_ADDR"
# FZ-FS-001: the walker bounds every field against the blob size.
patch_kernel _rd_size "$BLOB_SIZE"
# RAM-backed window top for the read() buffer walker (-m 3G).
patch_kernel _ram_top 0xD0000000
# The compiler's recursion (parser/optimizer, multi-KB frames) needs a DEEP
# user stack. The kernel's default task2 stack top (0x40a00000) gives ~1.5MB
# before it collides with the task image (which holds the sources blob and
# _heap_cursor — a stack overflow there corrupts them). Move the stack top
# to 0x41e00000, right below the heap base (0x42000000): ~20MB of stack.
patch_kernel _task_stack_top 0x41e00000
# FZ-STACK-001: the stack floor sits at the image-block top (0x40a00000) —
# the guard page just below it is unmapped and the kernel kills the task if
# SP goes under it, so an exhausted compiler stack faults/terminates
# deterministically instead of corrupting the image.
patch_kernel _task_stack_floor 0x40a00000
# FZ-ABI-007: the kernel-image copy of the runtime's heap bound is patched
# too (the task-side copy was already bounded above); the kernel never calls
# _malloc, so this is only for consistency.
patch_kernel _heap_end 0xC0000000

# ---- combine: kernel padded to 32KB + [task_size][task] ----
python3 - "$SCRATCH/kern.bin" "$SCRATCH/task.bin" "$SCRATCH/final.bin" <<'EOF'
import sys, struct
kern = open(sys.argv[1], "rb").read()
task = open(sys.argv[2], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
out = kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task
open(sys.argv[3], "wb").write(out)
print("final image: %d bytes (kernel %d + pad + task %d)" % (len(out), len(kern), len(task)))
EOF

# ---- the reference: the seed's own output for the same self-compile ----
if ! ./tools/ore.sh stdlib/obec-ir.ore "$SCRATCH/ref.s" 2> "$SCRATCH/ref.err"; then
    echo "boot_selfhost: reference compile failed" >&2
    exit 1
fi

echo "booting the ORE compiler INSIDE ORE (EL0 task, timer-preempted)..."
echo "--- guest UART output (captured; A/B demo chatter suppressed) ---"
DBGFLAGS=""
[ "${DEBUG:-0}" = "1" ] && DBGFLAGS="-d int -D $SCRATCH/qemu-int.log"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 3G $DBGFLAGS \
    -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
# the compiler self-compile under TCG takes a while: poll for quiescence
BEST=0
for i in $(seq 1 60); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ -f "$SCRATCH/qemu.log" ]; then
        SZ=$(wc -c < "$SCRATCH/qemu.log")
        if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
        if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 1000 ]; then
            # two stable samples with no growth = the compiler halted
            STABLE=$((STABLE+1))
            [ "$STABLE" -ge 4 ] && break
        else
            STABLE=0
        fi
    fi
done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null

# extract the .s: everything before QEMU's shutdown line
sed '/qemu-system-aarch64: terminating/d; /^--- end ---$/d' "$SCRATCH/qemu.log" > "$SCRATCH/guest.s"
GSZ=$(wc -c < "$SCRATCH/guest.s")
RSZ=$(wc -c < "$SCRATCH/ref.s")
echo "guest output: $GSZ bytes, reference: $RSZ bytes"
if [ "$GSZ" -lt 1000 ]; then
    echo "SELFHOST-FAIL: the compiler did not complete (log too small)"
    head -c 400 "$SCRATCH/guest.s"
    exit 1
fi
if cmp -s "$SCRATCH/guest.s" "$SCRATCH/ref.s"; then
    echo "SELFHOST-PROVENANCE: in-ORE compiler output == seed output (byte-identical)"
else
    echo "SELFHOST-FAIL: guest output differs from the seed reference"
    diff <(head -c 400 "$SCRATCH/guest.s") <(head -c 400 "$SCRATCH/ref.s") | head -20
    exit 1
fi

# ---- rebuild + reboot proof ----
sed 's/^_start:/_ore_task:/' "$SCRATCH/guest.s" > "$SCRATCH/rebuild.ren.s"
cat "$SCRATCH/rebuild.ren.s" "$SCRATCH/blobs.s" tests/ore_rt.s > "$SCRATCH/rebuild.s"
if ! python3 tools/ore_asm.py "$SCRATCH/rebuild.s" "$SCRATCH/rebuild.bin" 0x40800000 > /dev/null; then
    echo "SELFHOST-FAIL: rebuild assembly failed" >&2
    exit 1
fi
python3 - "$SCRATCH/rebuild.bin" "$HEAP_ADDR" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 16) - 0x40800000
img[off:off+8] = struct.pack("<Q", 0x42000000)
open(sys.argv[1], "wb").write(bytes(img))
EOF
python3 - "$SCRATCH/rebuild.bin" "$HEAP_END_ADDR" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2], 16) - 0x40800000
img[off:off+8] = struct.pack("<Q", 0xC0000000)
open(sys.argv[1], "wb").write(bytes(img))
EOF
python3 - "$SCRATCH/rebuild.bin" "$SCRATCH/task.bin" <<'EOF'
import sys, hashlib
a = open(sys.argv[1], "rb").read(); b = open(sys.argv[2], "rb").read()
ha, hb = hashlib.sha256(a).hexdigest(), hashlib.sha256(b).hexdigest()
print("rebuilt task sha256: %s" % ha)
print("original task sha256: %s" % hb)
if ha == hb:
    print("SELFHOST-FIXEDPOINT: rebuilt compiler image == original (provenance locked)")
else:
    print("SELFHOST-FAIL: rebuilt image differs from the original")
    sys.exit(1)
EOF
python3 - "$SCRATCH/kern.bin" "$SCRATCH/rebuild.bin" "$SCRATCH/reboot.bin" <<'EOF'
import sys, struct
kern = open(sys.argv[1], "rb").read()
task = open(sys.argv[2], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
open(sys.argv[3], "wb").write(kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task)
EOF
echo "rebooting with the rebuilt compiler..."
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 3G \
    -bios "$SCRATCH/reboot.bin" -nographic > "$SCRATCH/reboot.log" 2>&1 &
QPID=$!
# FZ-BOOT-002: poll for quiescence exactly like the first phase — the old
# fixed `sleep 20` could false-fail a healthy rebuild on a slow/thrashing
# machine (the self-compile takes far longer than 20s under TCG).
BEST=0; STABLE=0
for i in $(seq 1 60); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ -f "$SCRATCH/reboot.log" ]; then
        SZ=$(wc -c < "$SCRATCH/reboot.log")
        if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
        if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 1000 ]; then
            STABLE=$((STABLE+1))
            [ "$STABLE" -ge 4 ] && break
        else
            STABLE=0
        fi
    fi
done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
sed '/qemu-system-aarch64: terminating/d; /^--- end ---$/d' "$SCRATCH/reboot.log" > "$SCRATCH/reboot.s"
if cmp -s "$SCRATCH/reboot.s" "$SCRATCH/ref.s"; then
    echo "SELFHOST-REBOOT: the rebuilt compiler boots and reproduces itself"
else
    echo "SELFHOST-FAIL: rebuilt compiler did not reproduce (size %d vs %d)" \
        "$(wc -c < "$SCRATCH/reboot.s")" "$RSZ"
    exit 1
fi
echo "===== SECOND SELF-HOSTING LOOP COMPLETE ====="
