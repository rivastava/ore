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

ramdisk_s() { # $1 = blob.bin -> emits $SCRATCH/ramdisk.s
    BLOB_SIZE=$(wc -c < "$1" | tr -d ' ')
    python3 - "$1" "$BLOB_SIZE" > "$SCRATCH/ramdisk.s" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
print(".section __DATA,__data")
print("_rd_size: .quad %d" % int(sys.argv[2]))
print("_ramdisk:")
for i in range(0, len(d), 8):
    c = d[i:i+8].ljust(8, b"\x00")
    print("    .byte " + " ".join(str(b) for b in c))
print(".text")
EOF
}

build_image() { # $1 = task.s, $2 = sentinel out-file prefix
    cat "$1" tests/ore_rt.s > "$SCRATCH/task.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.log"; then
        echo "boot_syscall_abuse: task assembly failed ($1)" >&2
        exit 1
    fi
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
    [ -n "$ENTRY" ] || { echo "boot_syscall_abuse: _ore_task missing ($1)" >&2; exit 1; }
    cat tools/ore_boot_loader.s tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 --symbols > "$SCRATCH/kern.log"; then
        echo "boot_syscall_abuse: kernel assembly failed ($1)" >&2
        exit 1
    fi
    if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
        echo "boot_syscall_abuse.sh: kernel image exceeds the 16 KiB loader-copy limit"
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
# keep _task_ab = 1 so the task's putchar reaches the UART (the demo ABAB
# chatter is stripped by the gate before matching)
kern = bytes(img)
task = open(sys.argv[4], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
open(sys.argv[5], "wb").write(kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task)
PYEOF
}

boot_one() { # $1 = task.s, $2 = label, $3 = sentinel
    build_image "$1" "$2"
    echo "booting $2 under the ORE kernel..."
    qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
        -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/uart.log" 2>&1 &
    QPID=$!
    sleep 8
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
