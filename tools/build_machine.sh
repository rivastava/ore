#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# build_machine.sh — the ORE whole-machine construction entry point (M7.3).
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
#      validate machine.conf (M8) — reject an invalid description before
#      construction (M7.6). ORE, not Python, owns the machine semantics.
#   2. compile the compiler task source (or use --compiler-s <file.s> to
#      construct from a pre-emitted compiler assembly — the in-machine
#      rebuild path of the third loop).
#   3. build the ramdisk closure blob (deterministic transitive-#include
#      walk) and emit it as raw .byte directives.
#   4. assemble the TASK image at task_base; extract symbol addresses.
#   5. materialize the KERNEL image via tools/build_kernel.sh (M9): core +
#      ORE-generated page tables + geometry slots. This script adds only
#      the task wiring (_task_entry/argc/argv/_rd_base/_rd_size).
#   6. validate the assembled images against the declared regions.
#   7. combine: kernel padded to kernel_pad + [task_size:8][task] -> final.bin.
#   8. emit the construction manifest + provenance record (M7.5).
#
# Output (written to <outdir>/, created fresh):
#   compiler.s          the compiler task assembly used
#   task.bin            assembled+patched task image
#   kern.bin            assembled+patched kernel image
#   final.bin           the complete bootable machine image
#   construction.manifest   deterministic record of every input, transform,
#                           and produced-artifact hash (M7.5)
#
# Usage:
#   tools/build_machine.sh <outdir>
#   tools/build_machine.sh <outdir> --compiler-s <file.s>
#
# Deterministic: the same declared inputs produce byte-identical final.bin.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${ORE_MACHINE_CONF:-machine/machine.conf}"
OUTDIR="${1:-build/machine}"
[ -n "${2:-}" ] && [ "$2" = "--compiler-s" ] && COMPILER_S="${3:-}"

mkdir -p "$OUTDIR"
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-machine.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# ---- 1. build the ORE machine-semantic driver, then validate the machine
# description with it. ORE is the semantic authority; the shell only consumes
# the ORE-emitted model and plan (M8). The driver comes from the single
# shared materializer so every construction path uses the same binary. ----
DRIVER=$(./tools/make_machine_driver.sh) || exit 1
if ! "$DRIVER" "$CONF" validate >&2; then
    echo "build_machine: invalid machine description (rejected by ORE before construction)" >&2
    exit 1
fi

# ---- 1b. contract graph hash (M12.3) — Graph is now construction authority ----
GRAPH_HASH=$("$DRIVER" "$CONF" contract | shasum -a 256 | cut -d' ' -f1)
[ -n "$GRAPH_HASH" ] || { echo "build_machine: contract graph hash failed" >&2; exit 1; }
# ---- 1c. ORE-owned canonical hash (M12.4) — deterministic, insertion-order independent ----
GRAPH_ORE_HASH=$("$DRIVER" "$CONF" contract-hash | awk '{print $2}')
[ -n "$GRAPH_ORE_HASH" ] || { echo "build_machine: contract ore hash failed" >&2; exit 1; }
# ---- 1d. authority seed hash (M13.1R) — explicit initial authority, verified against Graph ----
AUTHORITY_ORE_HASH=$("$DRIVER" "$CONF" authority-hash | awk '{print $2}')
[ -n "$AUTHORITY_ORE_HASH" ] || { echo "build_machine: authority ore hash failed" >&2; exit 1; }
AUTHORITY_HASH=$("$DRIVER" "$CONF" authority | shasum -a 256 | cut -d' ' -f1)
[ -n "$AUTHORITY_HASH" ] || { echo "build_machine: authority hash failed" >&2; exit 1; }

# ---- load the ORE-derived model into shell variables (key.dotted -> key_) ----
eval "$("$DRIVER" "$CONF" dump)"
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
    # T2.3: ORE_COMPILER_TIER forwards e.g. --opt-tier=t2 for the T2
    # certification variant; empty by default (canonical behavior).
    # shellcheck disable=SC2086
    if ! ./tools/ore.sh ${ORE_COMPILER_TIER:-} "$build_compiler" "$OUTDIR/compiler.s" 2> "$SCRATCH/compiler.err"; then
        echo "build_machine: compiler build failed" >&2
        cat "$SCRATCH/compiler.err" >&2
        exit 1
    fi
    echo "build_machine: compiler task built from $build_compiler (backend $build_backend)"
fi
# Task entry resolution: a task program that declares its own entry
# (`fn _ore_task`, emitted as `__ore_task:` by the backend) keeps its
# `_start` scaffold UNRENAMED so the scaffold can never shadow the real
# entry — the image layer resolves `_ore_task` then `__ore_task`, and
# renaming `_start` would alias the scaffold onto `_ore_task`, silently
# booting the program's no-op main instead of its harness. Programs without
# their own entry (plain `main()` task programs) get the traditional rename.
if grep -qE '^__ore_task:' "$OUTDIR/compiler.s"; then
    cp "$OUTDIR/compiler.s" "$SCRATCH/compiler.ren.s"
else
    python3 - "$OUTDIR/compiler.s" "$SCRATCH/compiler.ren.s" <<'PY'
import re, sys
open(sys.argv[2], 'w', encoding='utf-8').write(re.sub(r'^_start:', '_ore_task:', open(sys.argv[1], encoding='utf-8').read(), flags=re.M))
PY
fi

# ---- 3. ramdisk closure blob (ORE-owned representation, M10.5D) ----
# The archive layout, the #include closure walk, and the _sources/_task_argv
# label layout are defined in stdlib/ramdisk.ore; this script only writes the
# ORE-emitted assembly fragment to a file. The blob byte count for the
# _rd_size binding is reported by the emitter on stderr.
RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
if ! "$RD_EMITTER" "$CONF" > "$SCRATCH/blobs.s" 2> "$SCRATCH/rd.err"; then
    echo "build_machine: ramdisk blob emission failed" >&2
    cat "$SCRATCH/rd.err" >&2
    exit 1
fi
BLOB_SIZE=$(python3 - "$SCRATCH/rd.err" <<'PY'
import re, sys
m=re.search(r'^ramdisk: blob size ([0-9]+) bytes$', open(sys.argv[1], encoding='utf-8', errors='replace').read(), re.M)
print(m.group(1) if m else '')
PY
)
[ -n "$BLOB_SIZE" ] || { echo "build_machine: ramdisk blob size missing" >&2; exit 1; }

# ---- 4. materialize the TASK image via the single canonical path ----
# tools/build_task.sh owns task materialization: assembly at task_base plus
# the task-side mandatory bindings (_uart_base/_heap_cursor/_heap_end) from
# the same plan. The task runtime is the ORE-native runtime (M11.3):
# stdlib/rt.ore compiled to assembly + the arch leaves + the model-generated
# binding fragment — NOT tests/ore_rt.s (that remains the kernel/EL1 copy).
TASK_RT=$(./tools/make_task_runtime.sh "$CONF") || exit 1
# W^X task-image separation (I1): compose via the shared canonical composer —
# one executable prefix, then one page-aligned writable region. The guard
# table split point is DERIVED from the built artifact (7b below), not guessed.
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/c.txt" "$SCRATCH/c.dat" \
    "$SCRATCH/compiler.ren.s" "$TASK_RT"
# The ramdisk blob fragment is markerless pure __DATA; it continues the
# writable region started above.
cat "$SCRATCH/blobs.s" >> "$SCRATCH/task.s"
# The assembler resolves the current-location symbol against the actual PC.
if ! ./tools/build_task.sh "$CONF" "$SCRATCH/task.s" "$OUTDIR/task.bin" "$SCRATCH/task.syms"; then
    echo "build_machine: task materialization failed" >&2
    exit 1
fi
TASK_ENTRY=$(awk '$1=="symbol" && $2=="'"$task_entry"'" {print $4}' "$SCRATCH/task.syms")
if [ -z "$TASK_ENTRY" ]; then
    # program-declared task entry (`fn _ore_task` -> backend `__ore_task`)
    TASK_ENTRY=$(awk '$1=="symbol" && $2=="__ore_task" {print $4}' "$SCRATCH/task.syms")
fi
SRC_ADDR=$(awk '$1=="symbol" && $2=="_sources" {print $4}' "$SCRATCH/task.syms")
ARGV_ADDR=$(awk '$1=="symbol" && $2=="_task_argv" {print $4}' "$SCRATCH/task.syms")
[ -n "$TASK_ENTRY" ] && [ -n "$SRC_ADDR" ] && [ -n "$ARGV_ADDR" ] \
    || { echo "build_machine: task symbols missing" >&2; exit 1; }
TASK_SIZE=$(wc -c < "$OUTDIR/task.bin" | tr -d ' ')

# ---- 7a. task-image validation against declared regions ----
# Decided by the ORE image layer (stdlib/image.ore final mode), which owns
# layout: entry inside image, image below stack floor, ramdisk blob inside
# image. The awk reads above are mechanical manifest inputs only.

# ---- 7b. W^X boundary from the built artifact (I1) ----
# The guard-table split point is the page index of the ore_data_zone marker:
# every emitter places all writable bytes at/after that symbol on a
# page-aligned trailing region, and nothing executable follows it. The COUNT
# is derived by the ORE machine driver from the artifact symbol tables (never guessed,
# never shell-computed); this script only passes the task syms path through.
# Range/alignment enforcement lives in derive_exec_pages (machine.ore).
export TASK_SYMS="$SCRATCH/task.syms"

# ---- 5. materialize the KERNEL image via the single canonical path ----
# The selfhost machine carries no kernel-side ramdisk (the sources blob rides
# in the task image; _rd_base is patched to it below). The kernel's _rd_base
# default is 0 (no ramdisk); the _rd_base patch below binds it to the task.
# tools/build_kernel.sh is the single canonical kernel materializer: core
# assembly, ORE page-table generation + embedding at the plan-derived
# offset, geometry slot patches, and mandatory-binding verification. This
# script adds only the task wiring on top of its output.
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "build_machine: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat "$build_loader_source" "stdlib/arch_kern.s" "stdlib/arch_aarch64.s" "$SCRATCH/kern_ore.s" "$build_kernel_source" "$build_runtime_source" > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh "$CONF" "$SCRATCH/kern.s" "$OUTDIR/kern.bin" "$SCRATCH/kern.syms"; then
    echo "build_machine: kernel materialization failed" >&2
    exit 1
fi
cp "$OUTDIR/kern.bin.pt.bin" "$OUTDIR/pt.bin"
KERN_SIZE=$(wc -c < "$OUTDIR/kern.bin" | tr -d ' ')
# Exact fit is fine (same predicate as build_kernel.sh above).
if [ "$KERN_SIZE" -gt "$image_kernel_max" ]; then
    echo "build_machine: kernel image %d bytes > kernel_max %d" "$KERN_SIZE" "$image_kernel_max" >&2
    exit 1
fi

# ---- M8.5/post-M8 closure: emit the ORE construction plan. The loader copy
# contract consumed below is ORE-derived; the kernel geometry it used to
# feed is now entirely inside tools/build_kernel.sh.
"$DRIVER" "$CONF" plan > "$SCRATCH/plan.txt" || exit 1
PLAN_HASH=$(shasum -a 256 "$SCRATCH/plan.txt" | cut -d' ' -f1)
[ -n "$PLAN_HASH" ] || { echo "build_machine: plan hash failed" >&2; exit 1; }
plan_val() { awk -F'=' -v k="$1" '$1==k {print $2}' "$SCRATCH/plan.txt"; }
LD_TASK_SRC=$(plan_val plan.loader.task_src)

# ---- 8. ORE image layer: final image construction ----
# image.ore decides the task-wiring slot offsets/values (from the ORE kernel
# and task symbol tables) and the flash container: [kernel][explicit zero pad
# to task_src][task_size:8][task]. ore_mkimage.py only writes the stream.
LD_PAD_D=$(( LD_TASK_SRC ))
if [ "$LD_PAD_D" != "$image_kernel_pad" ]; then
    echo "build_machine: loader task_src ($LD_TASK_SRC) != image.kernel_pad ($image_kernel_pad)" >&2
    exit 1
fi
IMG_EMITTER=$(./tools/make_image.sh) || exit 1
if ! "$IMG_EMITTER" final "$SCRATCH/plan.txt" "$SCRATCH/kern.syms" "$SCRATCH/task.syms" \
        "$KERN_SIZE" "$TASK_SIZE" "$BLOB_SIZE" \
        > "$SCRATCH/final.plan" 2> "$SCRATCH/img.err"; then
    echo "build_machine: image-plan emission failed" >&2
    cat "$SCRATCH/img.err" >&2
    exit 1
fi
if ! python3 tools/ore_mkimage.py "$SCRATCH/final.plan" \
        --artifact image.kern.bin="$OUTDIR/kern.bin" \
        --artifact artifact.task.bin="$OUTDIR/task.bin" \
        --image final.bin="$OUTDIR/final.bin" > "$SCRATCH/mkimg.log" 2>&1; then
    echo "build_machine: final image materialization failed" >&2
    cat "$SCRATCH/mkimg.log" >&2
    exit 1
fi
FINAL_SIZE=$(wc -c < "$OUTDIR/final.bin" | tr -d ' ')

# ---- 9. construction manifest + provenance (M7.5) ----
# The manifest's exec-page number is the ORE-derived value (queried from the
# built artifacts' symbol tables), identical in kind to build_kernel's use.
EP_OUT=$("$DRIVER" "$CONF" exec-pages "$SCRATCH/task.syms" "$SCRATCH/kern.syms") || {
    echo "build_machine: exec-pages query failed" >&2; exit 1; }
TASK_EXEC_PAGES=$(expr "$EP_OUT" : 'TASK_EXEC_PAGES=\([0-9][0-9]*\)')
[ -n "$TASK_EXEC_PAGES" ] || { echo "build_machine: exec-pages query malformed" >&2; exit 1; }
python3 - "$OUTDIR" "$CONF" "$BLOB_SIZE" "$TASK_ENTRY" "$ARGV_ADDR" "$SRC_ADDR" \
    "$build_compiler" "$build_backend" "$build_kernel_source" \
    "stdlib/rt.ore" "stdlib/arch_aarch64.s" "tests/ore_rt.s" \
    "$build_loader_source" "$build_assembler" "stdlib/machine.ore" "$GRAPH_HASH" "$GRAPH_ORE_HASH" "$PLAN_HASH" "$AUTHORITY_HASH" "$AUTHORITY_ORE_HASH" "$TASK_EXEC_PAGES" <<'PYEOF'
import sys, hashlib, os, glob

out, conf = sys.argv[1], sys.argv[2]
blob_size = int(sys.argv[3])
task_entry, argv_addr, src_addr = sys.argv[4], sys.argv[5], sys.argv[6]
build_compiler, backend = sys.argv[7], sys.argv[8]
kern_src, rt_src, rt_arch, rt_kernel = sys.argv[9], sys.argv[10], sys.argv[11], sys.argv[12]
ld_src, asm_tool, machine_semantic = sys.argv[13], sys.argv[14], sys.argv[15]
graph_hash = sys.argv[16]
ore_hash = sys.argv[17]
plan_hash = sys.argv[18]
authority_hash = sys.argv[19]
authority_ore_hash = sys.argv[20]
task_exec_pages = int(sys.argv[21])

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
# the task runtime is ORE (stdlib/rt.ore + arch leaves); the kernel
# (EL1) copy of the old asm runtime remains a separate input.
L.append("input.runtime.task = %s (%s)" % (rt_src, h(rt_src)))
L.append("input.runtime.arch = %s (%s)" % (rt_arch, h(rt_arch)))
L.append("input.runtime.kernel = %s (%s)" % (rt_kernel, h(rt_kernel)))
L.append("input.loader = %s (%s)" % (ld_src, h(ld_src)))
L.append("tool.assembler = %s (%s)" % (asm_tool, h(asm_tool)))
L.append("tool.encoder = stdlib/assembler.ore (%s)" % h("stdlib/assembler.ore"))
L.append("tool.encoder.packer = tools/orebin.py (%s)" % h("tools/orebin.py"))
L.append("tool.image = stdlib/image.ore (%s)" % h("stdlib/image.ore"))
L.append("tool.image.packer = tools/ore_mkimage.py (%s)" % h("tools/ore_mkimage.py"))
L.append("tool.ramdisk = stdlib/ramdisk.ore (%s)" % h("stdlib/ramdisk.ore"))
L.append("tool.machine_semantic = %s (%s)" % (machine_semantic, h(machine_semantic)))
L.append("tool.construction = tools/build_machine.sh (%s)" % h("tools/build_machine.sh"))
L.append("tool.construction.ore = tools/ore.sh (%s)" % h("tools/ore.sh"))
L.append("tool.construction.kernel = tools/build_kernel.sh (%s)" % h("tools/build_kernel.sh"))
L.append("tool.construction.task = tools/build_task.sh (%s)" % h("tools/build_task.sh"))
L.append("tool.construction.driver = tools/make_machine_driver.sh (%s)" % h("tools/make_machine_driver.sh"))
L.append("tool.construction.ramdisk = tools/make_ramdisk.sh (%s)" % h("tools/make_ramdisk.sh"))
L.append("tool.construction.image = tools/make_image.sh (%s)" % h("tools/make_image.sh"))
L.append("tool.construction.runtime = tools/make_task_runtime.sh (%s)" % h("tools/make_task_runtime.sh"))
# ramdisk
L.append("ramdisk.format = ore-ramdisk-v1")
L.append("ramdisk.size = %d" % blob_size)
L.append("ramdisk.root = %s" % build_compiler)
# produced artifacts
for name in ("pt.bin", "task.bin", "kern.bin", "final.bin"):
    p = os.path.join(out, name)
    L.append("artifact.%s = %s (%d bytes)" % (name, h(p), os.path.getsize(p)))
L.append("layout.task_entry = %s" % task_entry)
L.append("layout.task_argv = %s" % argv_addr)
L.append("layout.task_sources = %s" % src_addr)
L.append("layout.task_exec_pages = %d" % task_exec_pages)
L.append("contract.graph.hash = %s" % graph_hash)
L.append("contract.graph.ore_hash = %s" % ore_hash)
L.append("plan.hash = %s" % plan_hash)
L.append("machine.authority = machine/authority.seed (%s)" % h("machine/authority.seed"))
L.append("authority.hash = %s" % authority_hash)
L.append("authority.ore_hash = %s" % authority_ore_hash)
with open(os.path.join(out, "construction.manifest"), "w") as f:
    f.write("\n".join(L) + "\n")
print("construction.manifest written (%d lines)" % len(L))
PYEOF

echo "build_machine: complete"
echo "  final.bin: $FINAL_SIZE bytes"
echo "  task.bin:  $TASK_SIZE bytes (entry $TASK_ENTRY, blob ${BLOB_SIZE}B @ $SRC_ADDR)"
echo "  kern.bin:  $KERN_SIZE bytes (<= $image_kernel_max)"
echo "  manifest:  $OUTDIR/construction.manifest"
