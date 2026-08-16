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
    cat "$1" tests/ore_rt.s > "$SCRATCH/task.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
        echo "boot_alloc_range: task assembly failed ($1)" >&2
        exit 1
    fi
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_alloc_range: _ore_task missing ($1)" >&2; exit 1; }
    cat tools/ore_boot_loader.s tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"; then
        echo "boot_alloc_range: kernel assembly failed ($1)" >&2
        exit 1
    fi
    if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
        echo "boot_alloc_range.sh: kernel image exceeds the 16 KiB loader-copy limit"
        exit 1
    fi
    python3 - "$SCRATCH/kern.bin" "$SCRATCH/kern.log" "$ENTRY" "$SCRATCH/task.bin" "$SCRATCH/final.bin" <<'PYEOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
def sym(name):
    for line in open(sys.argv[2]):
        p = line.split()
        if len(p) == 4 and p[0] == "symbol" and p[1] == name:
            return int(p[3], 16)
    raise KeyError(name)
def patch(name, val):
    off = sym(name) - 0x40000000
    img[off:off+8] = struct.pack("<Q", val)
patch("_task_entry", int(sys.argv[3], 16))
kern = bytes(img)
task = open(sys.argv[4], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
open(sys.argv[5], "wb").write(kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task)
PYEOF
}

build_image tests/kernel_alloc_range.s
echo "booting the FZ-ABI-011 allocator-range task..."
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
QPID=$!
sleep 8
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
