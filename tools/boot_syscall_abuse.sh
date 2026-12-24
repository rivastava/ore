#!/bin/bash
# boot_syscall_abuse.sh — kernel trust-boundary gate
# (FZ-SYS-001/002/003, FZ-FS-001).
#
# Three boots under the hardened kernel:
#   A. syscall-abuse task (tests/kernel_abuse.s): hammers every previously-
#      unvalidated syscall argument — read(fd,buf) into kernel block 0 /
#      above 3GB / fd>=4, lseek+close(fd>=4) (close(fd=5) used to zero
#      _heap_cursor), free(out-of-range / misaligned / zero / overrunning
#      base) — against a ramdisk with a NEGATIVE name_len. Every probe must
#      return -1 and the kernel must still work afterwards.
#   B. wildcard task (tests/kernel_abuse2.s): the ramdisk's name_len=0 entry
#      must NOT wildcard-match (open of any path returns -1).
#   C. positive control (tests/kernel_abuse3.s): a well-formed ramdisk must
#      still open and read back the real file ("GOOD5").
# PASS sentinels (OK-12345 / OK-23456 / OK-34567, no A/B letters so the gate
# can strip the demo chatter) are required — an empty UART must FAIL
# (FZ-TEST-005).
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-abuse.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_ramdisk() { # $1 = out.bin, $2 = blob-mode (neg|wild|valid)
    python3 - "$1" "$2" <<'EOF'
import sys, struct
mode = sys.argv[2]
buf = bytearray()
if mode == "neg":
    # one entry with name_len = -1: the walker must reject the whole blob
    buf += struct.pack("<Q", 1)
    buf += struct.pack("<Q", -1 & 0xFFFFFFFFFFFFFFFF)
    buf += b"tests/poison.ore"
    buf += struct.pack("<Q", 5)
    buf += b"AAAAA"
elif mode == "wild":
    # one entry with name_len = 0: must NOT wildcard-match any path
    buf += struct.pack("<Q", 1)
    buf += struct.pack("<Q", 0)
    buf += struct.pack("<Q", 4)
    buf += b"WILD"
else:  # valid
    buf += struct.pack("<Q", 1)
    name = b"tests/real.ore"
    buf += struct.pack("<Q", len(name))
    buf += name
    buf += struct.pack("<Q", 5)
    buf += b"GOOD5"
open(sys.argv[1], "wb").write(bytes(buf))
EOF
}

ramdisk_s() { # $1 = blob.bin -> emits $SCRATCH/ramdisk.s via the ORE emitter
    RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
    BLOB_SIZE=$(wc -c < "$1" | tr -d ' ')
    if ! "$RD_EMITTER" emit "$1" "$BLOB_SIZE" > "$SCRATCH/ramdisk.s" 2> "$SCRATCH/rd.err"; then
        echo "boot_syscall_abuse: ramdisk fragment emission failed" >&2
        cat "$SCRATCH/rd.err" >&2
        exit 1
    fi
}

build_image() { # $1 = task.s, $2 = sentinel out-file prefix
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    # sanitize label for temp files (task.s path contains '/')
    _san=$(echo "$1" | tr '/.' '__')
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/${_san}_t.txt" "$SCRATCH/${_san}_t.dat"         "$1" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_syscall_abuse: task materialization failed ($1)" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_syscall_abuse: _ore_task missing ($1)" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
    # tools/build_kernel.sh is the single canonical kernel materializer: it
    # embeds the ORE-generated page tables (machine-demo.conf) and patches
    # every machine-geometry slot from that description.
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_syscall_abuse: kernel materialization failed ($1)" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    # _task_ab stays 1 so the task's putchar reaches the UART (the demo ABAB
    # chatter is stripped by the gate before matching)
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" "$BLOB_SIZE" \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_syscall_abuse: final image construction failed ($1)" >&2
        exit 1
    fi
}

boot_one() { # $1 = task.s, $2 = label, $3 = sentinel
    build_image "$1" "$2"
    echo "booting $2 under the ORE kernel..."
    $QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
    QPID=$!
    sleep 20
    kill "$QPID" 2>/dev/null
    wait "$QPID" 2>/dev/null
    # UART is a raw byte stream with an embedded '\n' in the sentinel, so
    # line tools would split it — parse with python instead.
    OUT=$(python3 - "$SCRATCH/uart.log" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
d = d.replace(b"qemu-system-aarch64: terminating", b"")
d = d.replace(b"\x00", b"")
print(d.decode("latin-1"))
EOF
)
    TASKOUT=$(echo "$OUT" | tr -d 'AB')
    if echo "$TASKOUT" | grep -q "$3" && ! echo "$OUT" | grep -q '!'; then
        echo "$2: PASS"
        return 0
    elif [ -z "$OUT" ]; then
        echo "$2-FAIL: no UART output — the kernel never booted or the task never ran"
        return 1
    else
        echo "$2-FAIL: no $3 sentinel; task output was: $(echo "$TASKOUT" | head -c 200)"
        return 1
    fi
}

PASS=1
build_ramdisk "$SCRATCH/blob_a.bin" neg && ramdisk_s "$SCRATCH/blob_a.bin"
boot_one tests/kernel_abuse.s "SYSABUSE-A (13 syscall-abuse probes, neg name_len)" "OK-12345" || PASS=0
build_ramdisk "$SCRATCH/blob_b.bin" wild && ramdisk_s "$SCRATCH/blob_b.bin"
boot_one tests/kernel_abuse2.s "SYSABUSE-B (name_len=0 wildcard rejected)" "OK-23456" || PASS=0
build_ramdisk "$SCRATCH/blob_c.bin" valid && ramdisk_s "$SCRATCH/blob_c.bin"
boot_one tests/kernel_abuse3.s "SYSABUSE-C (valid blob opens+reads)" "OK-34567" || PASS=0
# boot D: allocator ownership (FZ-ALLOC-001/002) — uses the same valid blob
# (the task ignores the ramdisk; it only drives alloc/free syscalls).
boot_one tests/kernel_alloc_abuse.s "SYSABUSE-D (allocator ownership)" "OK-45678" || PASS=0

if [ "$PASS" = "1" ]; then
    echo "SYSABUSE: PASS — all abuse probes + positive control green"
    exit 0
else
    echo "SYSABUSE-FAIL: one or more boots failed"
    exit 1
fi
