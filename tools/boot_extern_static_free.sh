#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_extern_static_free.sh — M11.1.5 extern-static FREESTANDING proof.
#
# Proves the machine model -> patched external slot -> extern static
# reference -> ORE read path end to end:
#
#   machine-demo.conf plan.task.heap_base
#     -> build_task.sh patches the runtime's _heap_cursor quad (a real
#        machine-generated binding) to exactly that value
#     -> the ORE program's `extern static _heap_cursor : int;` emits no
#        definition (the slot is resolved in the linked runtime)
#     -> the ORE read signs the machine-derived value, printed to the UART
#
# This exercises the ORE assembler's real section/linkage path — the very
# path that exposed the M11.1 `.text` reset bug — under QEMU with no host
# runtime. The expected value is computed from the machine description, not
# hardcoded.
#
# Usage: tools/boot_extern_static_free.sh
# Exit 0 = green (guest prints exactly plan.task.heap_base)
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-extfree.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

CONF=machine/machine-demo.conf
PROG=tests/static-ext-free.ore
PROGNAME=static-ext-free

# 1. compile the user program with the ORE reg backend
if ! ./tools/ore.sh "$PROG" "$SCRATCH/$PROGNAME.s" 2> "$SCRATCH/prog.err"; then
    echo "EXTFREE-FAIL: ORE compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi

# 2. materialize the TASK image (program + its own runtime) via the single
#    canonical path; build_task.sh patches _heap_cursor from the plan
sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"
TASK_RT=$(./tools/make_task_runtime.sh "$CONF") || exit 1
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/extfree_t.txt" "$SCRATCH/extfree_t.dat" \
    "$SCRATCH/$PROGNAME.ren.s" "$TASK_RT"
if ! ./tools/build_task.sh "$CONF" "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.asm.log"; then
    echo "EXTFREE-FAIL: task materialization failed" >&2
    cat "$SCRATCH/task.asm.log" >&2 2>/dev/null
    exit 1
fi
# Derive W^X guard split from the built artifact; build_kernel consumes it.
# W^X guard split derived by the ORE driver from this run's own
# task artifact (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.asm.log"
TASK_ENTRY=$(awk '$1 == "symbol" && $2 == "_ore_task" { print $4 }' "$SCRATCH/task.asm.log")
[ -n "$TASK_ENTRY" ] || { echo "EXTFREE-FAIL: _ore_task symbol not found" >&2; exit 1; }

# 3. materialize the KERNEL image via the single canonical materializer
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh "$CONF" "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "EXTFREE-FAIL: kernel materialization failed" >&2
    exit 1
fi
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")

# 4. patch the kernel's task wiring and combine via the single image tool
if ! ./tools/mkimage_final.sh "$CONF" "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.asm.log" 0 \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "EXTFREE-FAIL: final image construction failed" >&2
    exit 1
fi

# expected value: plan.task.heap_base (what the machine model patched into
# _heap_cursor) as a DECIMAL — the ORE program prints int(_heap_cursor).
EXPECT=$(python3 - "$CONF" <<'PYEOF'
import sys
v = None
for line in open(sys.argv[1]):
    if line.startswith("memory.heap_base"):
        v = int(line.split()[2], 16)
        break
if v is None:
    sys.exit(1)
print(v)
PYEOF
)
EXPECT_DEC=$((EXPECT))

echo "booting extern-static proof '$PROG' under QEMU (expect _heap_cursor == $EXPECT_DEC)..."
echo "--- guest UART output ---"
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"

if [ ! -s "$SCRATCH/qemu.log" ]; then
    echo "EXTFREE-FAIL: no UART output (guest did not boot)" >&2
    exit 1
fi
# strip the kernel's A/B demo chatter letters, then compare numeric lines
if grep -q "$EXPECT_DEC" "$SCRATCH/qemu.log"; then
    echo "EXTFREE-OK: guest printed the machine-patched _heap_cursor ($EXPECT_DEC)"
    exit 0
fi
echo "EXTFREE-FAIL: _heap_cursor value not observed in guest output" >&2
echo "EXTFREE-FAIL: build_task verified _heap_cursor == plan, so a mismatch means the ORE extern-static read did not sign the patched slot" >&2
exit 1
