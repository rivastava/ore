#!/bin/bash
# boot_m13_5_file_auth.sh — M13.5 file-authority gate.
#
# Boots tests/m13_5_file_auth.ore under the per-task-address-space kernel
# with a ramdisk containing tests/real.ore ("GOOD5" blob). The proof
# exercises the storage-authority file surface: open with auto backing and
# explicit backing authority 22, read (5 bytes, "GO"), lseek, capacity
# atomicity (14 handles + 1 rejected), monotonic handle reuse, invalid
# close, destroy-backing staleness, and open-after-destroy rejection,
# plus the canonical X1-X6 cross-resource matrix (six non-mutating FAILs
# via real SVCs: HEAP->FILE, HEAP->UART, FILE->MEMORY, FILE->UART,
# UART->MEMORY, UART->FILE) with Principal/AuthorityId/root/service/result
# and protected state before/after. The gate PASSES only on the exact
# "M13.5-FILE-AUTH PASS" and "X-MATRIX PASS" sentinels plus X1..X6 PASS lines.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-fa.XXXXXX") || exit 1
# Debuggability: KEEP_SCRATCH=1 preserves the image build products
# (kern.bin, plan, syms, uart.log) for post-mortem instead of deleting them.
if [ "${KEEP_SCRATCH:-0}" != "1" ]; then trap 'rm -rf "$SCRATCH"' EXIT; fi
echo "boot: scratch=$SCRATCH (KEEP_SCRATCH=${KEEP_SCRATCH:-0})" >&2

build_ramdisk() { # $1 = out.bin (one file "tests/real.ore", 32 bytes)
    # The archive-bytes fixture is a gate input; the fragment that binds it
    # into the kernel (_rd_size/_rd_base payload) is ORE-owned via the
    # ramdisk.ore emit path below.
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
        echo "boot_m13_5_file_auth: ramdisk fragment emission failed" >&2
        cat "$SCRATCH/rd.err" >&2
        exit 1
    fi
}

build_image() { # $1 = task.ore source
    if ! ./tools/ore.sh "$1" "$SCRATCH/task_prog.s" 2> "$SCRATCH/prog.err"; then
        echo "boot_m13_5_file_auth: program compile failed" >&2
        cat "$SCRATCH/prog.err" >&2
        exit 1
    fi
    # Task entry resolution: a program that declares its own entry
    # (`fn _ore_task`, emitted as `__ore_task:`) runs at that function; the
    # `_start` scaffold is left unrenamed so it can never shadow the real
    # entry. Programs without their own entry get the traditional rename.
    if grep -qE '^__ore_task:' "$SCRATCH/task_prog.s"; then
        cp "$SCRATCH/task_prog.s" "$SCRATCH/task_prog.ren.s"
    else
        sed 's/^_start:/_ore_task:/' "$SCRATCH/task_prog.s" > "$SCRATCH/task_prog.ren.s"
    fi
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/t.txt" "$SCRATCH/t.dat" "$SCRATCH/task_prog.ren.s" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "boot_m13_5_file_auth: task materialization failed" >&2
        exit 1
    fi
    # W^X guard split derived by the ORE driver from this run's own
    # task artifact (range/alignment enforced in machine.ore).
    export TASK_SYMS="$SCRATCH/task.log"
    ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4; exit}' "$SCRATCH/task.log")
    if [ -z "$ENTRY" ]; then
        ENTRY=$(awk '$1=="symbol" && $2=="__ore_task" {print $4; exit}' "$SCRATCH/task.log")
    fi
    [ -n "$ENTRY" ] || { echo "boot_m13_5_file_auth: _ore_task/__ore_task missing" >&2; exit 1; }
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
    if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
        echo "boot_m13_5_file_auth: kernel materialization failed" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
    if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
            "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
            "$SCRATCH/task.bin" "$SCRATCH/task.log" "$BLOB_SIZE" \
            "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
        echo "boot_m13_5_file_auth: final image construction failed" >&2
        exit 1
    fi
}

build_ramdisk "$SCRATCH/blob.bin" && ramdisk_s "$SCRATCH/blob.bin"
build_image tests/m13_5_file_auth.ore
echo "booting M13.5 file-authority proof under the ORE kernel (file + X-matrix)..."
pgrep -fl qemu >/dev/null 2>&1 && { echo "X-MATRIX FAIL: stray qemu still alive before boot" >&2; exit 1; }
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
echo "$OUT" | tail -n 50
# Check base sentinel
BASE_OK=0
if echo "$OUT" | grep -q "M13.5-FILE-AUTH PASS"; then BASE_OK=1; fi
# Check X-matrix sentinel and per-X PASS lines
XMATRIX_OK=0
if echo "$OUT" | grep -q "X-MATRIX PASS"; then XMATRIX_OK=1; fi
X1_OK=0; X2_OK=0; X3_OK=0; X4_OK=0; X5_OK=0; X6_OK=0
if echo "$OUT" | grep -q "PASS X1 HEAP->FILE"; then X1_OK=1; fi
if echo "$OUT" | grep -q "PASS X2 HEAP->UART"; then X2_OK=1; fi
if echo "$OUT" | grep -q "PASS X3 FILE->MEMORY"; then X3_OK=1; fi
if echo "$OUT" | grep -q "PASS X4 FILE->UART"; then X4_OK=1; fi
if echo "$OUT" | grep -q "PASS X5 UART->MEMORY"; then X5_OK=1; fi
if echo "$OUT" | grep -q "PASS X6 UART->FILE"; then X6_OK=1; fi
if [ "$BASE_OK" = "1" ] && [ "$XMATRIX_OK" = "1" ] && [ "$X1_OK" = "1" ] && [ "$X2_OK" = "1" ] && [ "$X3_OK" = "1" ] && [ "$X4_OK" = "1" ] && [ "$X5_OK" = "1" ] && [ "$X6_OK" = "1" ]; then
    echo "M13.5-FILE-AUTH: PASS — file authority (open/read/lseek/capacity/monotonic/stale/after-destroy)"
    echo "X-MATRIX: PASS — canonical cross-resource matrix 6/6 (X1 HEAP->FILE, X2 HEAP->UART, X3 FILE->MEMORY, X4 FILE->UART, X5 UART->MEMORY, X6 UART->FILE) non-mutating"
    exit 0
else
    echo "M13.5-FILE-AUTH/X-MATRIX: FAIL — missing sentinel (BASE=$BASE_OK XMATRIX=$XMATRIX_OK X1=$X1_OK X2=$X2_OK X3=$X3_OK X4=$X4_OK X5=$X5_OK X6=$X6_OK); output tail was: $(echo "$OUT" | tail -c 400)"
    exit 1
fi