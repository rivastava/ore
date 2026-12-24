#!/bin/bash
# boot_stress.sh — register-preservation stress for the kernel's preemptive
# context switch. An EL0 task keeps a distinctive live value in EVERY
# register and verifies all of them after every syscall round-trip AND every
# timer preemption (1000 clean rounds). ANY corruption prints 'C<reg>' and
# floods the failure character; a clean run prints the STRESS-OK sentinel.
#
# This gate exists because the ORE compiler's reg-backend code keeps live
# values in x9..x28 across syscalls — the kernel once corrupted x9 (the
# restore clobbered it with the SPSR) and x16 (the exception entry), which
# the simple demo tasks never noticed.
#
# Positive completion is REQUIRED (FZ-TEST-005): a kernel that never boots
# produces an empty UART, which must FAIL, not read as "clean".
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-stress.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/stress_t.txt" "$SCRATCH/stress_t.dat" \
    tests/kernel_stress.s "$TASK_RT"
if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
    echo "boot_stress: task materialization failed" >&2
    exit 1
fi
# Derive W^X guard split from the built artifact; build_kernel consumes it.
# W^X guard split derived by the ORE driver from this run's own
# task artifact (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.log"
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
# tools/build_kernel.sh is the single canonical kernel materializer: it
# embeds the ORE-generated page tables (machine-demo.conf) and patches every
# machine-geometry slot from that description.
if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "boot_stress: kernel materialization failed" >&2
    exit 1
fi
ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
[ -n "$ENTRY" ] || { echo "boot_stress: _ore_task missing" >&2; exit 1; }
TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
# Final image via the ORE image layer (image.ore + ore_mkimage.py): the
# container and task wiring are decided by ORE, not by a Python packer.
if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "boot_stress: final image construction failed" >&2
    exit 1
fi
echo "booting the register-preservation stress task (svc + timer preemption)..."
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
QPID=$!
# FZ-BOOT-002: poll for quiescence instead of a fixed sleep — the 1000-round
# sweep takes ~10s even when idle; under full-suite QEMU load a fixed sleep
# false-fails a healthy kernel. Completion is still REQUIRED: the sentinel
# must appear (a dead boot produces no UART and still fails).
BEST=0; STABLE=0
for i in $(seq 1 30); do
    sleep 1
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ -f "$SCRATCH/uart.log" ]; then
        SZ=$(wc -c < "$SCRATCH/uart.log")
        if grep -q 'STRESS-OK' "$SCRATCH/uart.log"; then break; fi
        if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 50 ] && [ "$STABLE" -ge 4 ]; then break; fi
        if [ "$SZ" -gt 50 ] && [ "$SZ" != "$BEST" ]; then BEST=$SZ; STABLE=0; fi
        STABLE=$((STABLE+1))
    fi
done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
OUT=$(sed '/qemu-system-aarch64: terminating/d' "$SCRATCH/uart.log" | tr -d '\n')
if echo "$OUT" | grep -q 'STRESS-OK'; then
    echo "STRESS: clean — 1000 preemption rounds survived (sentinel STRESS-OK)"
    exit 0
elif [ -z "$OUT" ]; then
    echo "STRESS-FAIL: no UART output — the kernel never booted or the task never ran"
    exit 1
else
    echo "STRESS-FAIL: no completion sentinel; output was: $(echo "$OUT" | head -c 80)"
    exit 1
fi
