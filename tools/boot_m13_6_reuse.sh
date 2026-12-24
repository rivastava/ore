#!/bin/bash
# boot_m13_6_reuse.sh — M13.6 reuse/ABA gate.
#
# Boots tests/m13_6_reuse.ore under the per-task-address-space kernel
# with a ramdisk containing tests/real.ore ("GOOD5" blob). The proof
# exercises handle reuse after free/destroy, generation counters,
# and ABA via same slot/handle:
# - reuse AUTH id after destroy with new auth (new id != old, old invalid, monotonic)
# - reuse FD handle after close (new handle != old, old invalid, monotonic)
# - reuse DYN handle after free (new id != old, old invalid, monotonic, zeroed)
# - ABA where recycled handle tried with old authority — fail-closed
# plus monotonic handle/id counters and generation check.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-reuse.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

build_ramdisk() {
    python3 - "$1" <<'EOF'
import sys, struct
name = b"tests/real.ore"
data = b"GOOD5" + b"\x00" * 27
buf = struct.pack("<Q", 1)
buf += struct.pack("<Q", len(name)) + name + struct.pack("<Q", len(data)) + data
open(sys.argv[1], "wb").write(bytes(buf))
EOF
}

ramdisk_s() {
    RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
    BLOB_SIZE=$(wc -c < "$1" | tr -d ' ')
    if ! "$RD_EMITTER" emit "$1" "$BLOB_SIZE" > "$SCRATCH/ramdisk.s" 2> "$SCRATCH/rd.err"; then
        echo "boot_m13_6_reuse: ramdisk fragment emission failed" >&2
        cat "$SCRATCH/rd.err" >&2
        exit 1
    fi
}

build_image() {
    if ! ./tools/ore.sh "$1" "$SCRATCH/task_prog.s" 2> "$SCRATCH/prog.err"; then
        echo "boot_m13_6_reuse: program compile failed" >&2
        cat "$SCRATCH/prog.err" >&2
        exit 1
    fi
    if grep -qE '^__ore_task:' "$SCRATCH/task_prog.s"; then
        cp "$SCRATCH/task_prog.s" "$SCRATCH/task_prog.ren.s"
    else
        sed 's/^_start:/_ore_task:/' "$SCRATCH/task_prog.s" > "$SCRATCH/task_prog.ren.s"
    fi
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/t.txt" "$SCRATCH/t.dat" "$SCRATCH/task_prog.ren.s" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_m13_6_reuse: task materialization failed" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4; exit}' "$SCRATCH/task.log")
    if [ -z "$ENTRY" ]; then
        ENTRY=$(awk '$1=="symbol" && $2=="__ore_task" {print $4; exit}' "$SCRATCH/task.log")
    fi
    [ -n "$ENTRY" ] || { echo "boot_m13_6_reuse: _ore_task/__ore_task missing" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_m13_6_reuse: kernel materialization failed" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" "$BLOB_SIZE" \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_m13_6_reuse: final image construction failed" >&2
        exit 1
    fi
}

build_ramdisk "$SCRATCH/blob.bin" && ramdisk_s "$SCRATCH/blob.bin"
build_image tests/m13_6_reuse.ore
echo "booting M13.6 reuse/ABA proof under the ORE kernel (reuse + ABA + monotonic)..."
pgrep -fl qemu >/dev/null 2>&1 && { echo "REUSE FAIL: stray qemu still alive before boot" >&2; exit 1; }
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
echo "$OUT" | tail -n 80
BASE_OK=0
if echo "$OUT" | grep -q "M136-REUSE PASS"; then BASE_OK=1; fi
REUSE_OK=0
if echo "$OUT" | grep -q "REUSE PASS"; then REUSE_OK=1; fi
RTOTAL_OK=0
if echo "$OUT" | grep -q "REUSE-TOTAL 8 REUSE-PASSED 8"; then RTOTAL_OK=1; fi
# per-case
R1=0; R2=0; R3=0; R4=0; R5=0; R6=0; R7=0; R8=0
if echo "$OUT" | grep -q "PASS REUSE-AUTH-STORAGE"; then R1=1; fi
if echo "$OUT" | grep -q "PASS REUSE-AUTH-HEAP"; then R2=1; fi
if echo "$OUT" | grep -q "PASS REUSE-FD-HANDLE"; then R3=1; fi
if echo "$OUT" | grep -q "PASS REUSE-DYN-HANDLE"; then R4=1; fi
if echo "$OUT" | grep -q "PASS ABA-FD-RECYCLED"; then R5=1; fi
if echo "$OUT" | grep -q "PASS ABA-AUTH-RECYCLED"; then R6=1; fi
if echo "$OUT" | grep -q "PASS ABA-DYN-RECYCLED"; then R7=1; fi
if echo "$OUT" | grep -q "PASS GENERATION-COUNTER-MONOTONIC"; then R8=1; fi
if [ "$BASE_OK" = "1" ] && [ "$REUSE_OK" = "1" ] && [ "$RTOTAL_OK" = "1" ] && [ "$R1" = "1" ] && [ "$R2" = "1" ] && [ "$R3" = "1" ] && [ "$R4" = "1" ] && [ "$R5" = "1" ] && [ "$R6" = "1" ] && [ "$R7" = "1" ] && [ "$R8" = "1" ]; then
    echo "M136-REUSE: PASS — reuse/ABA suite 8/8 (AUTH FD DYN + ABA + monotonic generation)"
    exit 0
else
    echo "M136-REUSE: FAIL — missing sentinel (BASE=$BASE_OK REUSE=$REUSE_OK RTOTAL=$RTOTAL_OK R1=$R1 R2=$R2 R3=$R3 R4=$R4 R5=$R5 R6=$R6 R7=$R7 R8=$R8); tail: $(echo "$OUT" | tail -c 500)"
    exit 1
fi
