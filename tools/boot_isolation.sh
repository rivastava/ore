#!/bin/bash
# boot_isolation.sh — per-task isolation gate (FZ-ISOL-001).
#
# Six boots under the per-task-address-space kernel:
#   A. read another task's memory  (ldr 0x40008000)  -> ISOL-KILL FAR=0x40008000 W=0
#   B. write another task's memory (str 0x40008000)  -> ISOL-KILL FAR=0x40008000 W=1
#   C. write kernel code           (str 0x40000000)  -> ISOL-KILL FAR=0x40000000 W=1
#   D. write page tables           (str 0x40010000)  -> ISOL-KILL FAR=0x40010000 W=1
#   E. read the GIC (forbidden device)               -> ISOL-KILL FAR=0x08000000 W=0
#   F. syscall rejections (bad #/foreign free/invalid fd/overflow/device buf)
#      + positive control (own-memory access, alloc/free, open/read/close)
#      -> ISOL-OK
# The kernel kills the faulting task (report + continue) — a whole-system
# hang on any probe is a FAIL. The demo ABAB chatter is stripped.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-isol.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_ramdisk() { # $1 = out.bin (one file "tests/real.ore", 32 bytes)
    # The archive-bytes fixture is a gate input; the fragment that binds it
    # into the kernel (_rd_size/_rd_base/_rd_base payload) is ORE-owned via
    # ramdisk.ore emit below.
    python3 - "$1" <<'EOF'
import sys, struct
name = b"tests/real.ore"
data = b"GOOD5" + b"\x00" * 27      # 32 bytes: len must survive the read() clamp
buf = struct.pack("<Q", 1)
buf += struct.pack("<Q", len(name)) + name + struct.pack("<Q", len(data)) + data
open(sys.argv[1], "wb").write(bytes(buf))
EOF
}

ramdisk_s() { # $1 = blob.bin -> emits $SCRATCH/ramdisk.s via the ORE emitter
    RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
    BLOB_SIZE=$(wc -c < "$1" | tr -d ' ')
    if ! "$RD_EMITTER" emit "$1" "$BLOB_SIZE" > "$SCRATCH/ramdisk.s" 2> "$SCRATCH/rd.err"; then
        echo "boot_isolation: ramdisk fragment emission failed" >&2
        cat "$SCRATCH/rd.err" >&2
        exit 1
    fi
}

build_image() { # $1 = task.s, $2 = need-ramdisk (0|1)
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    _san=$(echo "$1" | tr '/.' '__')
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/${_san}_t.txt" "$SCRATCH/${_san}_t.dat"         "$1" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_isolation: task materialization failed ($1)" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_isolation: _ore_task missing ($1)" >&2; exit 1; }
    if [ "$2" = "1" ]; then
        ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
        cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
    else
        ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
        cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
    fi
    # tools/build_kernel.sh is the single canonical kernel materializer: it
    # embeds the ORE-generated page tables (machine-demo.conf) and patches
    # every machine-geometry slot from that description. The per-task address
    # spaces this gate probes ARE the generated tables.
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_isolation: kernel materialization failed ($1)" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if [ "$2" = "1" ]; then
        BINDBLOB="$BLOB_SIZE"
    else
        BINDBLOB=0
    fi
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" "$BINDBLOB" \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_isolation: final image construction failed ($1)" >&2
        exit 1
    fi
}

boot_one() { # $1 = task.s, $2 = label, $3 = grep pattern, $4 = need-ramdisk (0|1)
    build_image "$1" "$4"
    echo "booting $2 under the per-task-address-space kernel..."
    $QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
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
    if echo "$TASKOUT" | grep -q "$3" && ! echo "$TASKOUT" | grep -q '!'; then
        echo "$2: PASS"
        return 0
    elif [ -z "$TASKOUT" ]; then
        echo "$2-FAIL: no UART output — the kernel never booted or the task never ran"
        return 1
    else
        echo "$2-FAIL: no '$3' sentinel; output was: $(echo "$TASKOUT" | head -c 160)"
        return 1
    fi
}

PASS=1
boot_one tests/kernel_isolation_a.s "ISOL-A (read another task's memory blocked)" "ISOL-KILL EC=24 W=0 V=0x40008000" 0 || PASS=0
boot_one tests/kernel_isolation_b.s "ISOL-B (write another task's memory blocked)" "ISOL-KILL EC=24 W=1 V=0x40008000" 0 || PASS=0
boot_one tests/kernel_isolation_c.s "ISOL-C (write kernel code blocked)" "ISOL-KILL EC=24 W=1 V=0x40000000" 0 || PASS=0
boot_one tests/kernel_isolation_d.s "ISOL-D (write page tables blocked)" "ISOL-KILL EC=24 W=1 V=0x40010000" 0 || PASS=0
boot_one tests/kernel_isolation_e.s "ISOL-E (forbidden device read blocked)" "ISOL-KILL EC=24 W=0 V=0x08000000" 0 || PASS=0
build_ramdisk "$SCRATCH/blob_f.bin" && ramdisk_s "$SCRATCH/blob_f.bin"
boot_one tests/kernel_isolation_f.s "ISOL-F (syscall rejections + positive control)" "ISOL-OK" 1 || PASS=0

if [ "$PASS" = "1" ]; then
    echo "ISOLATION: PASS — per-task isolation: A/B/C/D/E fault-contained, F functional"
    exit 0
else
    echo "ISOLATION-FAIL: one or more isolation boots failed"
    exit 1
fi
