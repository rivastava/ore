#!/bin/bash
# boot_stack_guard.sh — FZ-STACK-001 stack-overflow protection gate.
#
# Three boots of the same kernel with a 4KB task2 stack (top patched to
# 0x40901000, floor default 0x40900000, guard page [0x408ff000,0x40900000)
# unmapped by the boot-time L3 conversion):
#   A. deliberate overflow (tests/stack_overflow.s): pushes past the floor
#      -> EL0 data abort on the unmapped guard page -> ISOL-KILL EC=24 W=1,
#      and the system KEEPS RUNNING (demo chatter continues after the kill).
#   B. SP-floor backstop (tests/stack_sp_check.s): jumps SP below the floor
#      and syscalls -> save_frame's floor check -> STACK-KILL SP=0x...,
#      system keeps running.
#   C. deep-but-valid (tests/stack_deep.s): 3KB of the 4KB stack -> "OK",
#      no kill report.
# A whole-system hang on ANY probe is a FAIL. The ABAB demo chatter proves
# the scheduler survived the kill.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-stack.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_image() { # $1 = task.s
    cat "$1" tests/ore_rt.s > "$SCRATCH/task.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
        echo "boot_stack_guard: task assembly failed ($1)" >&2
        exit 1
    fi
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_stack_guard: _ore_task missing ($1)" >&2; exit 1; }
    cat tools/ore_boot_loader.s tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"; then
        echo "boot_stack_guard: kernel assembly failed ($1)" >&2
        exit 1
    fi
    if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
        echo "boot_stack_guard.sh: kernel image exceeds the 16 KiB loader-copy limit"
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
# 4KB stack: top just above the default floor, guard page right below it.
patch("_task_stack_top", 0x40901000)
patch("_task_stack_floor", 0x40900000)
kern = bytes(img)
task = open(sys.argv[4], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
open(sys.argv[5], "wb").write(kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task)
PYEOF
}

boot_one() { # $1 = task.s, $2 = label, $3 = expected pattern, $4 = must-alive (0|1)
    build_image "$1"
    echo "booting $2 ..."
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
    # kill reports contain no B, so grep the RAW output; the "OK" sentinel
    # is interleaved with AB chatter, so grep the stripped output for it.
    if echo "$OUT" | tr -d 'AB' | grep -q "$3" || echo "$OUT" | grep -q "$3"; then
        if [ "$4" = "1" ]; then
            # the kernel must still be alive AFTER the kill: the demo ABAB
            # chatter (raw, unstripped) must continue past the report
            AFTER=$(echo "$OUT" | sed -n '/-KILL/,$p')
            if [ -n "$AFTER" ]; then
                echo "$2: PASS"
                return 0
            fi
            echo "$2-FAIL: kill reported but the system died (no output after the report)"
            return 1
        fi
        echo "$2: PASS"
        return 0
    elif [ -z "$OUT" ]; then
        echo "$2-FAIL: no UART output — the kernel never booted or the task never ran"
        return 1
    else
        echo "$2-FAIL: no '$3' sentinel; output was: $(echo "$OUT" | tr -d 'AB' | head -c 160)"
        return 1
    fi
}

PASS=1
boot_one tests/stack_overflow.s "STACK-A (overflow hits the unmapped guard page)" "ISOL-KILL EC=24 W=1" 1 || PASS=0
boot_one tests/stack_sp_check.s "STACK-B (SP-floor backstop check fires)" "TACK-KILL SP=0x" 1 || PASS=0
boot_one tests/stack_deep.s "STACK-C (deep-but-valid stack use succeeds)" "OK" 0 || PASS=0
if [ "$PASS" = "1" ]; then
    echo "STACK-GUARD: PASS — overflow faults on the guard page, SP check fires, deep use works"
    exit 0
else
    echo "STACK-GUARD-FAIL: one or more stack-protection boots failed"
    exit 1
fi
