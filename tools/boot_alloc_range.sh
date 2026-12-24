#!/bin/bash
# boot_alloc_range.sh — allocator/image disjointness gate (FZ-ABI-011).
#
# The kernel allocator's managed range must be STRUCTURALLY DISJOINT from the
# running task's image/stack/heap. The task drains the allocator and verifies:
#   A. a single 4MB alloc (the whole fixed range) returns a base < 0x40800000
#      with base+size <= 0x40800000 (never reaching the task image base);
#   B. draining the allocator in 64KB steps never hands out a block that
#      touches the image base;
#   C. after exhaustion alloc() returns 0 (no silent wrap / overlap).
# PASS sentinel OK-RNG011 (no A/B letters) — an empty UART must FAIL.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-allocrange.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_image() { # $1 = task.s
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    _san=$(echo "$1" | tr '/.' '__')
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/${_san}_t.txt" "$SCRATCH/${_san}_t.dat"         "$1" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_alloc_range: task materialization failed ($1)" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_alloc_range: _ore_task missing ($1)" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    # tools/build_kernel.sh is the single canonical kernel materializer: it
    # embeds the ORE-generated page tables (machine-demo.conf) and patches
    # every machine-geometry slot — including the allocator range this gate
    # probes — from that description.
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_alloc_range: kernel materialization failed ($1)" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_alloc_range: final image construction failed ($1)" >&2
        exit 1
    fi
}

build_image tests/kernel_alloc_range.s
echo "booting the FZ-ABI-011 allocator-range task..."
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
if echo "$TASKOUT" | grep -q "OK-RNG011" && ! echo "$TASKOUT" | grep -q '!'; then
    echo "ALLOC-RANGE: PASS — allocator memory structurally disjoint from the task image"
    exit 0
elif [ -z "$TASKOUT" ]; then
    echo "ALLOC-RANGE-FAIL: no UART output — the kernel never booted or the task never ran"
    exit 1
else
    echo "ALLOC-RANGE-FAIL: no OK-RNG011 sentinel; output was: $(echo "$TASKOUT" | head -c 200)"
    exit 1
fi
