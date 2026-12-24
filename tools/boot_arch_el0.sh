#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_arch_el0.sh — M13.5 EL0 arch-shim gate: SVC positives + §9 UART
# raw-MMIO negative (under the kernel).
#
# The ORE program tests/arch_el0.ore runs as task2 at EL0 under the ORE
# kernel. It consumes the typed arch boundary (stdlib/arch.ore +
# stdlib/arch_aarch64.s) for two real architectural paths:
#
#   EL0 SVC  - arch_svc3() is the ONLY way the program can reach the kernel:
#              two kalloc allocations returning distinct nonzero bases, both
#              accepted by free(), plus SVC1 putchar with a live UART
#              authority, all through the trap (kernel.s dispatches on x8).
#              If the leaf, the trap, or the return-value register is wrong,
#              a marker is lost.
#   EL0 raw-MMIO negative - M13.5 F4 maps the UART EL1-only (AP=0), so the
#              program's final raw PL011 FR poll (arch_mmio_read32 on
#              uart_base+0x18, the model-derived _uart_base extern static)
#              faults: ISOL-KILL EC=24 W=0 VA=0x09000018. The gate asserts
#              that exact line. Under an A5 ablation (UART AP back to 01)
#              the read succeeds and the gate goes RED.
#
# Expected guest output: the SVC markers 'C','D','E','F','Z' in order, then
# the ISOL-KILL line from the raw-MMIO probe. The demo tasks never print
# (their SVC1 is not authority-gated), so after stripping 'A'/'B' chatter the
# markers appear as the contiguous string CDEFZ.
# Exit 0 = green. Removing/corrupting stdlib/arch_aarch64.s breaks assembly
# or loses a marker, so the gate is load-bearing for the boundary.
#
# Usage: tools/boot_arch_el0.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-archel0.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

CONF=machine/machine-demo.conf
PROG=tests/arch_el0.ore
PROGNAME=arch_el0

# 1. compile the user program with the ORE reg backend
if ! ./tools/ore.sh "$PROG" "$SCRATCH/$PROGNAME.s" 2> "$SCRATCH/prog.err"; then
    echo "ARCH-EL0-FAIL: ORE compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi

# 2. materialize the TASK image: program + ORE-native runtime (arch leaves +
#    machine bindings are part of it — the arch_svc_*/arch_mmio_* leaves the
#    program calls come from stdlib/arch_aarch64.s inside the task runtime).
sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"
TASK_RT=$(./tools/make_task_runtime.sh "$CONF") || exit 1
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/archel0_t.txt" "$SCRATCH/archel0_t.dat" \
    "$SCRATCH/$PROGNAME.ren.s" "$TASK_RT"
if ! ./tools/build_task.sh "$CONF" "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.asm.log"; then
    echo "ARCH-EL0-FAIL: task materialization failed" >&2
    cat "$SCRATCH/task.asm.log" >&2 2>/dev/null
    exit 1
fi
# Derive W^X guard split from the built artifact; build_kernel consumes it.
# W^X guard split derived by the ORE driver from this run's own
# task artifact (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.asm.log"
TASK_ENTRY=$(awk '$1 == "symbol" && $2 == "_ore_task" { print $4 }' "$SCRATCH/task.asm.log")
[ -n "$TASK_ENTRY" ] || { echo "ARCH-EL0-FAIL: _ore_task symbol not found" >&2; exit 1; }

# 3. materialize the KERNEL image via the single canonical materializer
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh "$CONF" "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "ARCH-EL0-FAIL: kernel materialization failed" >&2
    exit 1
fi
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")

# 4. patch the kernel's task wiring and combine via the single image tool
if ! ./tools/mkimage_final.sh "$CONF" "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.asm.log" 0 \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "ARCH-EL0-FAIL: final image construction failed" >&2
    exit 1
fi

echo "booting EL0 arch-shim proof '$PROG' under QEMU (expect CDEFZ + ISOL-KILL EC=24 W=0 VA=0x09000018)..."
echo "--- guest UART output ---"
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"

if [ ! -s "$SCRATCH/qemu.log" ]; then
    echo "ARCH-EL0-FAIL: no UART output (guest did not boot)" >&2
    exit 1
fi
# The demo tasks print only 'A'/'B', so stripping them leaves the ORE task's
# markers contiguous. 'CDEFZ' proves the SVC trap and its return path end to
# end (alloc/free/putchar with live UART authority); the ISOL-KILL line
# proves the §9 raw-MMIO negative: the raw FR read at uart_base+0x18 faults
# on the EL1-only UART page (EC=24, W=0, FAR=0x09000018). Both must hold.
OUT=$(cat "$SCRATCH/qemu.log")
STRIPPED=$(echo "$OUT" | tr -d 'AB')
if echo "$STRIPPED" | grep -q 'CDEFZ' \
    && echo "$OUT" | grep -q 'ISOL-KILL EC=24 W=0 VA=0x09000018'; then
    echo "ARCH-EL0: PASS (SVC alloc/free/putchar CDEFZ + raw-MMIO UART fault ISOL-KILL EC=24 W=0 VA=0x09000018)"
    exit 0
fi
echo "ARCH-EL0-FAIL: expected SVC markers CDEFZ and the raw-MMIO fault line (ISOL-KILL EC=24 W=0 VA=0x09000018) not all present" >&2
exit 1