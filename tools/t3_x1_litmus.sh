#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t3_x1_litmus.sh — T3 X1 E-layer runner: build one 2-vCPU litmus image from
# ORE source through the production pipeline (seed compiler -> ORE assembler
# -> raw image) and run it under QEMU virt with -smp 2.
#
# The image is: ore_boot_loader.s (flash->RAM copy) + litmus_boot.s (identity
# MMU + PSCI + UART leaves) + the compiled ORE litmus program + ore_rt.s.
# Every atomic instruction in the program comes from the ORE compiler and the
# ORE assembler; this script owns only construction and the QEMU invocation.
#
# Usage: tools/t3_x1_litmus.sh <name> [seconds]
#   prints the guest UART census on stdout; exits nonzero if the image could
#   not be built or QEMU produced no output.
set -u
cd "$(dirname "$0")/.." || exit 1

NAME="${1:?usage: t3_x1_litmus.sh <name> [seconds]}"
SECS="${2:-8}"
SRC="tests/t3/x1/litmus/$NAME.ore"
[ -f "$SRC" ] || { echo "X1-LITMUS-FAIL: no such litmus: $SRC" >&2; exit 1; }

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-x1lit.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/ore.sh --lib "$SRC" "$SCRATCH/prog.s" 2> "$SCRATCH/prog.err"; then
    echo "X1-LITMUS-FAIL: compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi

cat tools/ore_boot_loader.s tests/t3/x1/litmus/litmus_boot.s \
    "$SCRATCH/prog.s" tests/ore_rt.s tests/t3/x1/litmus/litmus_tail.s > "$SCRATCH/full.s"

if ! ./tools/asm_ore.sh "$SCRATCH/full.s" "$SCRATCH/img.bin" 0x40000000 --symbols > "$SCRATCH/sym" 2> "$SCRATCH/asm.err"; then
    echo "X1-LITMUS-FAIL: assemble failed" >&2
    cat "$SCRATCH/asm.err" >&2
    exit 1
fi

# Patch the loader copy contract (same shape as tools/boot_freestanding.sh):
# copy the whole image to 0x40000000, no task image (the header at flash
# 0x8000 stays zero), and require the image to fit below the bootstrap stack.
python3 - "$SCRATCH/img.bin" "$SCRATCH/sym" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
if len(img) >= 0x3F000:
    print("X1-LITMUS-FAIL: image exceeds the loader copy window", file=sys.stderr)
    sys.exit(1)
syms = {}
for line in open(sys.argv[2]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
# The loader reads the task-image size header at _ld_task_src; the litmus
# image has no task, so the header must be a zero word placed past the image
# (never inside it: an image larger than the old fixed 0x8000 slot would make
# the loader read code bytes as a copy size).
task_src = (len(img) + 0xFFF) & ~0xFFF
for name, val in (("_ld_kernel_base", 0x40000000), ("_ld_kernel_max", len(img)),
                  ("_ld_task_src", task_src), ("_ld_task_base", 0x40800000)):
    off = syms[name] - 0x40000000
    img[off:off+8] = struct.pack("<Q", val)
img += b"\x00" * ((task_src + 8 - len(img)))
open(sys.argv[1], "wb").write(bytes(img))
EOF

pkill -f "qemu-system-aarch64.*$SCRATCH" 2>/dev/null
# thread=single is a deliberate E-platform choice: multi-threaded TCG does
# not emulate the cross-vCPU exclusive-monitor window atomically (two racing
# LDXR/STXR pairs can both succeed), which is a QEMU limitation, not the
# architecture. Single-threaded TCG still runs two real vCPU contexts over
# real shared memory and preserves the exclusive semantics; the limitation is
# specific to the emulator.
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M -smp 2 \
    -accel tcg,thread=single \
    -bios "$SCRATCH/img.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
# Wait for the census line (or the bootcheck banner) up to SECS; the wait is
# a bounded observation window, not a retry: the program either completes or
# the harness reports failure.
ELAPSED=0
while [ "$ELAPSED" -lt "$SECS" ]; do
    if grep -qE "^(L[0-9]:|B0|BD|1/0/1/1)" "$SCRATCH/qemu.log" 2>/dev/null; then
        break
    fi
    sleep 0.5
    ELAPSED=$((ELAPSED + 1))
done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null

if [ ! -s "$SCRATCH/qemu.log" ]; then
    echo "X1-LITMUS-FAIL: no guest output" >&2
    exit 1
fi
cat "$SCRATCH/qemu.log"
