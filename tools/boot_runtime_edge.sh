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
#    8GB array. malloc (RAW layer, FZ-ABI-007) returns NULL after the
#    non-allocating oom_diag census; the language-level construction is
#    INFALLIBLE, so _malloc_or_die aborts deterministically (OOM: line +
#    fatal exit, no ISOL-KILL, no silent invalid memory handed out, system
#    continues). An empty log or a hang is a FAIL.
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
    if ! ./tools/asm_ore.sh "$SCRATCH/edge.full.s" "$SCRATCH/edge.bin" 0x40000000 --symbols > "$SCRATCH/edge.sym"; then
        echo "RTE-A-FAIL: freestanding assembly failed"; PASS=0
    elif [ "$(wc -c < "$SCRATCH/edge.bin" | tr -d ' ')" -ge 16384 ]; then
        # the stated freestanding loader contract copies 16 KiB; a larger
        # image would silently run truncated code
        echo "RTE-A-FAIL: image exceeds the 16 KiB freestanding loader-copy limit"; PASS=0
    else
        # Freestanding boot contract (stated HERE — this path is outside the
        # machine model and owns its loader slots explicitly): copy the first
        # 16 KiB to 0x40000000, no task image (task header at flash 0x8000 is
        # padded to zero inside the image).
        python3 - "$SCRATCH/edge.bin" "$SCRATCH/edge.sym" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
syms = {}
for line in open(sys.argv[2]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
for name, val in (("_ld_kernel_base", 0x40000000), ("_ld_kernel_max", 0x4000),
                  ("_ld_task_src", 0x8000), ("_ld_task_base", 0x40800000)):
    off = syms[name] - 0x40000000
    img[off:off+8] = struct.pack("<Q", val)
img += b"\x00" * ((0x8000 - len(img)) % 0x8000)
open(sys.argv[1], "wb").write(bytes(img))
EOF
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
    TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
    source "$(dirname "$0")/task_compose.sh"
    compose_task_image "$SCRATCH/task.s" "$SCRATCH/rte_t.txt" "$SCRATCH/rte_t.dat" \
        "$SCRATCH/mx.ren.s" "$TASK_RT"
    if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
        echo "RTE-B-FAIL: task materialization failed"; PASS=0
    else
        # Derive W^X guard split from the built artifact; build_kernel consumes it.
        # W^X guard split derived by the ORE driver from this run's own
        # task artifact (range/alignment enforced in machine.ore).
        export TASK_SYMS="$SCRATCH/task.log"
        ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
        ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
        cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
        # tools/build_kernel.sh is the single canonical kernel materializer
        # (ORE-generated tables from machine-demo.conf).
        if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
            echo "RTE-B-FAIL: kernel materialization failed"; PASS=0
        fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
        TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
        KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
        if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
                "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
                "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
                "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
            echo "RTE-B-FAIL: final image construction failed"; PASS=0
        fi
        $QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/mx.log" 2>&1 &
        QPID=$!
        sleep 20
        kill "$QPID" 2>/dev/null
        wait "$QPID" 2>/dev/null
        if grep -q "OOM: n=8000000000" "$SCRATCH/mx.log" && ! grep -q "ISOL-KILL" "$SCRATCH/mx.log" && ! grep -q "^X" "$SCRATCH/mx.log"; then
            echo "RTE-B (malloc exhaustion -> OOM census -> deterministic infallible abort): PASS"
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
