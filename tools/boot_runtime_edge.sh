#!/bin/bash
# boot_runtime_edge.sh — runtime-edge gate (FZ-ABI-001/002/006/007/009).
#
# A. FREESTANDING differential: tests/cases/runtime-edge.ore (print-empty,
#    "" literal, 0/±1/INT64_MAX/INT64_MIN/19-digit decimals, itoa(INT64_MIN),
#    valid slice bounds incl. empty slices) is compiled by the seed, assembled
#    by the ORE assembler, and booted with NO host runtime (MMU off, 256M).
#    The UART output must be byte-identical to the hosted libc-printf output
#    (tests/cases/runtime-edge.expected) — this proves the bare-metal
#    _printf/_itoa_uart/_ore_slice agree with the hosted pipeline on every
#    boundary value.
# B. MALLOC EXHAUSTION (kernel): tests/malloc_exhaust.ore requests an
#    8GB array. _malloc returns NULL (the FZ-ABI-007 contract), the array
#    store dereferences NULL and faults at EL0 -> ISOL-KILL report (no silent
#    invalid memory is ever handed out; the system continues). An empty log
#    or a hang is a FAIL.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-rte.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
PASS=1

# ---- A. freestanding boundary differential ----
if ! ./tools/ore.sh tests/cases/runtime-edge.ore "$SCRATCH/edge.s" 2> "$SCRATCH/edge.err"; then
    echo "RTE-A-FAIL: runtime-edge.ore compile failed"; PASS=0
else
    sed 's/^_start:/_entry:/' "$SCRATCH/edge.s" > "$SCRATCH/edge.ren.s"
    cat tools/ore_boot_loader.s "$SCRATCH/edge.ren.s" tests/ore_rt.s > "$SCRATCH/edge.full.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/edge.full.s" "$SCRATCH/edge.bin" 0x40000000 > /dev/null; then
        echo "RTE-A-FAIL: freestanding assembly failed"; PASS=0
    else
        qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
            -bios "$SCRATCH/edge.bin" -nographic > "$SCRATCH/edge.log" 2>&1 &
        QPID=$!
        sleep 4
        kill "$QPID" 2>/dev/null
        wait "$QPID" 2>/dev/null
        python3 - "$SCRATCH/edge.log" > "$SCRATCH/edge.uart" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
i = d.find(b"qemu-system-aarch64:")
if i >= 0:
    d = d[:i]
d = d.replace(b"\x00", b"")
sys.stdout.buffer.write(d)
EOF
        if cmp -s "$SCRATCH/edge.uart" tests/cases/runtime-edge.expected; then
            echo "RTE-A (freestanding boundary differential vs hosted libc): PASS"
        else
            echo "RTE-A-FAIL: freestanding UART output differs from the hosted reference"
            diff tests/cases/runtime-edge.expected "$SCRATCH/edge.uart" | head -8
            PASS=0
        fi
    fi
fi

# ---- B. malloc exhaustion -> NULL -> contained EL0 fault (kernel) ----
if ! ./tools/ore.sh tests/malloc_exhaust.ore "$SCRATCH/mx.s" 2> "$SCRATCH/mx.err"; then
    echo "RTE-B-FAIL: malloc_exhaust.ore compile failed"; PASS=0
else
    sed 's/^_start:/_ore_task:/' "$SCRATCH/mx.s" > "$SCRATCH/mx.ren.s"
    cat "$SCRATCH/mx.ren.s" tests/ore_rt.s > "$SCRATCH/task.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
        echo "RTE-B-FAIL: task assembly failed"; PASS=0
    else
        ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
        cat tools/ore_boot_loader.s tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
        python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"
        if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
            echo "RTE-B-FAIL: kernel image exceeds the 16 KiB loader-copy limit"; PASS=0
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
        qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
            -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/mx.log" 2>&1 &
        QPID=$!
        sleep 8
        kill "$QPID" 2>/dev/null
        wait "$QPID" 2>/dev/null
        if grep -q "ISOL-KILL EC=24 W=1" "$SCRATCH/mx.log"; then
            echo "RTE-B (malloc exhaustion -> NULL -> contained EL0 fault): PASS"
        else
            echo "RTE-B-FAIL: no contained NULL-deref fault; log: $(grep -o 'ISOL-KILL[^ ]*' "$SCRATCH/mx.log" | head -1)"
            PASS=0
        fi
    fi
fi

if [ "$PASS" = "1" ]; then
    echo "RUNTIME-EDGE: PASS — freestanding/hosted differential + exhaustion containment green"
    exit 0
else
    echo "RUNTIME-EDGE-FAIL: one or more runtime-edge checks failed"
    exit 1
fi
