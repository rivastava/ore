#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_arch_el1.sh — M11.2 canonical EL1 arch-shim proof (freestanding).
#
# Boots tests/arch_el1.ore WITHOUT a kernel (loader + program + arch leaves +
# runtime, QEMU virt -bios), so the program runs at the boot exception level
# (secure off => EL1) and can execute the EL1-only control leaves:
# arch_read_timer / arch_set_timer / arch_tlbi_all / arch_set_vbar /
# arch_pipeline_sync / arch_data_barrier / arch_read_esr / arch_read_far.
# At EL0 the mrs/msr to these registers would trap; the gate proves they
# execute at EL1 and that the physical counter genuinely advances.
#
# Expected guest output, exactly three lines (each print ends with \n):
#   1            timer counter progressed across the busy loop
#   300000       the loop accumulator survived compilation
#   7            every EL1 leaf executed and returned
# Exit 0 = green. Removing/corrupting stdlib/arch_aarch64.s breaks assembly
# or loses a value line, so the gate is load-bearing for the boundary.
#
# Usage: tools/boot_arch_el1.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-archel1.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

PROG=tests/arch_el1.ore
NAME=arch_el1

if ! ./tools/ore.sh "$PROG" "$SCRATCH/$NAME.s" 2> "$SCRATCH/$NAME.err"; then
    echo "ARCH-EL1-FAIL: ORE compile failed" >&2
    cat "$SCRATCH/$NAME.err" >&2
    exit 1
fi
sed 's/^_start:/_entry:/' "$SCRATCH/$NAME.s" > "$SCRATCH/$NAME.ren.s"
cat tools/ore_boot_loader.s "$SCRATCH/$NAME.ren.s" stdlib/arch_aarch64.s tests/ore_rt.s > "$SCRATCH/$NAME.full.s"
if ! ./tools/asm_ore.sh "$SCRATCH/$NAME.full.s" "$SCRATCH/$NAME.bin" 0x40000000 --symbols > "$SCRATCH/$NAME.sym"; then
    echo "ARCH-EL1-FAIL: ORE assembler failed" >&2
    exit 1
fi
# Freestanding boot contract (same as boot_freestanding.sh): copy the first
# 16 KiB to 0x40000000, no task image; loader slots are packed explicitly.
if [ "$(wc -c < "$SCRATCH/$NAME.bin")" -ge 16384 ]; then
    echo "ARCH-EL1-FAIL: image exceeds the 16 KiB loader-copy limit" >&2
    exit 1
fi
python3 - "$SCRATCH/$NAME.bin" "$SCRATCH/$NAME.sym" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
syms = {}
for line in open(sys.argv[2]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
for name, val in (("_ld_kernel_base", 0x40000000), ("_ld_kernel_max", 0x4000),
                  ("_ld_task_src", 0x8000), ("_ld_task_base", 0x40800000)):
    off = syms[name] - 0x40000000
    img[off:off+8] = struct.pack("<Q", val)
img += b"\x00" * ((0x8000 - len(img)) % 0x8000)
open(sys.argv[1], "wb").write(bytes(img))
EOF

echo "booting EL1 arch-shim proof '$PROG' under QEMU (freestanding, no kernel)..."
echo "--- guest UART output ---"
# stdout carries the -nographic serial stream (the program's typed prints);
# stderr carries the QEMU teardown message, which must NOT pollute the exact
# output assertion below.
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/$NAME.bin" -nographic > "$SCRATCH/qemu.log" 2> "$SCRATCH/qemu.err" &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"

expected="1
300000
7"
got=$(tr -d '\r' < "$SCRATCH/qemu.log")
if [ "$got" = "$expected" ]; then
    echo "ARCH-EL1: PASS (EL1 control leaves execute; physical counter advances)"
    exit 0
fi
echo "ARCH-EL1-FAIL: expected output not observed" >&2
echo "expected: [$(printf '%s' "$expected" | tr '\n' ';')]" >&2
echo "got:      [$(printf '%s' "$got" | tr '\n' ';')]" >&2
exit 1
