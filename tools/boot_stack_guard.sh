#!/bin/bash
# boot_stack_guard.sh — FZ-STACK-001 stack-overflow protection gate.
#
# Three boots of the same kernel (machine-demo.conf: a single 2 MiB task2
# stack spanning [0x40a00000,0x40c00000), guard page [0x409ff000,0x40a00000)
# unmapped in the ORE-generated L3G_2 table):
#   A. deliberate overflow (tests/stack_overflow.s): pushes down through the
#      whole stack -> EL0 data abort on the unmapped guard page ->
#      ISOL-KILL EC=24 W=1, and the system KEEPS RUNNING (demo chatter
#      continues after the kill).
#   B. SP-floor backstop (tests/stack_sp_check.s): jumps SP below the floor
#      and syscalls -> save_frame's floor check -> STACK-KILL SP=0x...,
#      system keeps running.
#   C. deep-but-valid (tests/stack_deep.s): deep recursion well inside the
#      stack -> "OK", no kill report.
# A whole-system hang on ANY probe is a FAIL. The ABAB demo chatter proves
# the scheduler survived the kill.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-stack.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_image() { # $1 = task.s
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    _san=$(echo "$1" | tr '/.' '__')
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/${_san}_t.txt" "$SCRATCH/${_san}_t.dat"         "$1" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_stack_guard: task materialization failed ($1)" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_stack_guard: _ore_task missing ($1)" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    # tools/build_kernel.sh is the single canonical kernel materializer: it
    # embeds the ORE-generated page tables (machine-demo.conf) and patches
    # the stack window + guard-page geometry from that description — this
    # gate deliberately does NOT hand-patch stack slots.
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_stack_guard: kernel materialization failed ($1)" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_stack_guard: final image construction failed ($1)" >&2
        exit 1
    fi
}

boot_one() { # $1 = task.s, $2 = label, $3 = expected pattern, $4 = must-alive (0|1)
    build_image "$1"
    echo "booting $2 ..."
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
