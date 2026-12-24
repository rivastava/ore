#!/bin/bash
# boot_alloc_regress.sh — M11 closure blocker regression gate.
# Exercises the allocator through the canonical EL0 -> SVC -> ORE path:
#   alloc(-1), alloc(-16), alloc(0), min valid 1, normal 64, largest 4M,
#   oversized 5M, alignment-overflow max. For each rejected request,
#   proves next valid alloc is in-range and state unchanged.
# PASS sentinel OK-ALLOC-REGRESS, failure '!' must not appear.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-allocregress.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_image() {
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/allocreg_t.txt" "$SCRATCH/allocreg_t.dat" \
        tests/kernel_alloc_regress.s "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_alloc_regress: task materialization failed" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_alloc_regress: _ore_task missing" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_alloc_regress: kernel materialization failed" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_alloc_regress: final image construction failed" >&2
        exit 1
    fi
    echo "$QEMU_CMD" > "$SCRATCH/qemu_cmd"
}

build_image
QEMU_CMD=$(cat "$SCRATCH/qemu_cmd")
echo "booting the ALLOC-REGRESS task..."
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
QPID=$!
sleep 20
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
OUT=$(python3 - "$SCRATCH/uart.log" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
d = d.replace(b"qemu-system-aarch64: terminating", b"")
d = d.replace(b"\x00", b"")
print(d.decode("latin-1"))
EOF
)
TASKOUT=$(echo "$OUT" | tr -d 'AB')
if echo "$TASKOUT" | grep -q "OK-LLOC-REGRESS" && ! echo "$TASKOUT" | grep -q '!' && ! echo "$OUT" | grep -q '!'; then
    echo "ALLOC-REGRESS: PASS — negative/zero/overflow rejected, metadata intact, bounds upheld"
    exit 0
elif [ -z "$TASKOUT" ]; then
    echo "ALLOC-REGRESS-FAIL: no UART output — kernel never booted or task never ran"
    echo "--- raw ---"
    echo "$OUT" | head -c 500
    exit 1
else
    echo "ALLOC-REGRESS-FAIL: no OK-ALLOC-REGRESS sentinel; output was: $(echo "$TASKOUT" | head -c 500)"
    echo "--- raw ---"
    echo "$OUT" | head -c 500
    exit 1
fi
