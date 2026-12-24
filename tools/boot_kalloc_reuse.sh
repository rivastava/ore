#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_kalloc_reuse.sh — T0 R6 §18 death-reclaim proof boot.
#
# Same pipeline as tools/boot_kernel_ore.sh (compile task, pack ramdisk,
# compose task image, materialize kernel, combine images) with two deltas:
#   1. patches the kernel's _kalloc_postmortem slot to 1 by symbol offset,
#      arming task1's postmortem drain/reuse proof for this boot only
#      (default 0: every other boot is unaffected).
#   2. supervised QEMU wait: polls the UART log for the postmortem fault
#      address instead of a fixed sleep (success usually lands in seconds;
#      bound 100s; timeout is a real failure, not a retry).
#
# Pass criteria (checked here): victim prints HELD 200 (guards vacuous
# success where the victim acquired nothing) and the kernel reports
# ISOL-KILL with VA=0x60000100 (postmortem drained all 256 slots after the
# victim's death). VA=0x6FFFFFFF means attempt exhaustion (reclaim failed).
# Usage: tools/boot_kalloc_reuse.sh tests/r6/r6_pm_victim.ore
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-kpm.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

PROG="${1:-tests/r6/r6_pm_victim.ore}"
[ -f "$PROG" ] || { echo "no such program: $PROG" >&2; exit 1; }
PROGNAME=$(basename "$PROG" .ore)

if ! ./tools/ore.sh "$PROG" "$SCRATCH/$PROGNAME.s" 2> "$SCRATCH/prog.err"; then
    echo "boot_kalloc_reuse: ORE compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi

RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
if ! "$RD_EMITTER" pack "$PROG" > "$SCRATCH/ramdisk.s" 2> "$SCRATCH/rd.err"; then
    echo "boot_kalloc_reuse: ramdisk emission failed" >&2
    cat "$SCRATCH/rd.err" >&2
    exit 1
fi
BLOB_SIZE=$(sed -n 's/^ramdisk: blob size \([0-9]*\) bytes$/\1/p' "$SCRATCH/rd.err")
[ -n "$BLOB_SIZE" ] || { echo "boot_kalloc_reuse: ramdisk blob size missing" >&2; exit 1; }

if grep -qE '^__ore_task:' "$SCRATCH/$PROGNAME.s"; then
    cp "$SCRATCH/$PROGNAME.s" "$SCRATCH/$PROGNAME.ren.s"
else
    sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"
fi
TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/kore_t.txt" "$SCRATCH/kore_t.dat" \
    "$SCRATCH/$PROGNAME.ren.s" "$TASK_RT"
if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.asm.log"; then
    echo "boot_kalloc_reuse: task materialization failed" >&2
    exit 1
fi
KORE_ARGD=$(awk '$1=="symbol" && $2=="ore_data_zone" {print $4}' "$SCRATCH/task.asm.log")
[ -n "$KORE_ARGD" ] || { echo "boot_kalloc_reuse: ore_data_zone missing" >&2; exit 1; }
# W^X guard split derived by the ORE driver from this run's own task
# artifact (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.asm.log"

./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "boot_kalloc_reuse: kernel materialization failed" >&2
    exit 1
fi
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.asm.log" "$BLOB_SIZE" \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "boot_kalloc_reuse: final image construction failed" >&2
    exit 1
fi

# Delta 1: arm the postmortem by overwriting task_b's first word (a
# `b task_b_demo` placeholder) with `b pm_start`, by symbol offset. The
# default image runs the demo; only this boot is diverted (kernel at file
# offset 0 in final.bin).
TB=$(awk '$1 == "symbol" && $2 == "task_b" { print $4; exit }' "$SCRATCH/kern.log")
PM=$(awk '$1 == "symbol" && $2 == "pm_start" { print $4; exit }' "$SCRATCH/kern.log")
[ -n "$TB" ] || { echo "boot_kalloc_reuse: task_b symbol missing" >&2; exit 1; }
[ -n "$PM" ] || { echo "boot_kalloc_reuse: pm_start symbol missing" >&2; exit 1; }
python3 - "$SCRATCH/final.bin" "$TB" "$PM" "$KBASE" <<'PY'
import struct, sys
path, tb, pm, kb = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0), int(sys.argv[4], 0)
off_words = (pm - tb) // 4
assert pm > tb and off_words < 0x4000000, "pm_start out of branch range"
insn = 0x14000000 | (off_words & 0x3FFFFFF)
off = tb - kb
with open(path, 'r+b') as f:
    f.seek(off)
    f.write(struct.pack('<I', insn))
print(f"postmortem armed: task_b@{hex(tb)} -> b pm_start@{hex(pm)} (file offset {hex(off)})")
PY

# Delta 2: supervised wait for the fault address.
echo "booting $PROG (victim) with postmortem armed; awaiting VA=0x60000100 ..."
echo "--- guest UART output ---"
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
FOUND=""
for i in $(seq 1 50); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if grep -q 'VA=0x60000100' "$SCRATCH/qemu.log" 2>/dev/null; then FOUND="ok"; break; fi
    if grep -q 'VA=0x6FFFFFFF' "$SCRATCH/qemu.log" 2>/dev/null; then FOUND="timeout"; break; fi
done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
if ! grep -q '^200$' "$SCRATCH/qemu.log"; then
    echo "KALLOC-REUSE-FAIL: victim did not hold 200 blocks (vacuous proof)" >&2
    exit 1
fi
if [ "$FOUND" = "ok" ]; then
    echo "KALLOC-REUSE: PASS — victim died holding 200, successor drained 256"
    exit 0
fi
echo "KALLOC-REUSE-FAIL: no VA=0x60000100 (found=$FOUND)" >&2
exit 1
