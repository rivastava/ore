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

cat tools/ore_boot_loader.s tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"; then
    echo "boot_stress: kernel assembly failed" >&2
    exit 1
fi
    if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
        echo "boot_stress.sh: kernel image exceeds the 16 KiB loader-copy limit"
        exit 1
    fi
cat tests/kernel_stress.s tests/ore_rt.s > "$SCRATCH/task.s"
if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
    echo "boot_stress: task assembly failed" >&2
    exit 1
fi
ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
[ -n "$ENTRY" ] || { echo "boot_stress: _ore_task missing" >&2; exit 1; }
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
patch("_task_ab", 0)
kern = bytes(img)
task = open(sys.argv[4], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
open(sys.argv[5], "wb").write(kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task)
PYEOF
echo "booting the register-preservation stress task (svc + timer preemption)..."
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
QPID=$!
sleep 10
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
