#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# machine_negative.sh — M9 negative proofs: the ORE-generated page tables are
# load-bearing and the machine model is their only authority.
#
# Proofs, in order:
#   1. CONTROL    — the demo kernel materialized WITH generated tables boots
#                   the stress task and prints STRESS-OK.
#   2. NO-TABLES  — the same kernel materialized with --no-tables (table
#                   region zero-filled, every slot still patched) produces NO
#                   STRESS-OK: the machine cannot boot on empty tables.
#   3. TAMPER     — the control kernel with the PT_LO UART descriptor (the
#                   first thing every boot touches) invalidated produces NO
#                   STRESS-OK: the embedded artifact is what runs the
#                   machine, not stale RAM or leftover state.
#   4. MOVE-UART  — a variant description with device.uart_base moved makes
#                   the generated PT_LO descriptor AND the patched _uart_base
#                   slot move together (artifact-level proof: mapping and
#                   access derive from one model; QEMU's PL011 is fixed, so
#                   the moved machine is checked structurally, not booted).
#
# A boot that produces the sentinel where failure is required fails the gate;
# a boot that produces nothing where success is required fails the gate.
# Validator-level rejection proofs (overlap, EL0-mapping, unbacked ram_top,
# misalignment) live in tools/machine_diff.sh — not duplicated here.
#
# Usage: tools/machine_negative.sh
set -u
cd "$(dirname "$0")/.." || exit 1

command -v qemu-system-aarch64 > /dev/null 2>&1 || {
    echo "MACHINE-NEG: SKIP (no qemu-system-aarch64)"; exit 0; }

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-mneg.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

DRIVER=$(./tools/make_machine_driver.sh) || exit 1

FAILS=0
fail() { echo "MACHINE-NEG-FAIL: $1" >&2; FAILS=$((FAILS+1)); }

# ---- the kernel sources and stress task, shared by every boot ----
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "kern.ore compile failed" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
# Canonical W^X composition (see tools/task_compose.sh), then derive the
# guard split from the built artifact — build_kernel.sh requires it.
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/mn_t.txt" "$SCRATCH/mn_t.dat" \
    tests/kernel_stress.s "$TASK_RT"
if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
    echo "machine_negative: stress task materialization failed" >&2; exit 1
fi
# The W^X guard split is derived by the ORE driver from this run's own task
# artifact (presence/alignment/range enforced in derive_exec_pages).
export TASK_SYMS="$SCRATCH/task.log"
ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")

# kern_with <out.bin> [--no-tables]: materialize + combine to a bootable
# image via the ORE image layer (task wiring + container decided by ORE).
kern_with() { # $1 = out prefix
    local extra="${2:-}"
    ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$1.kern.bin" "$1.kern.log" $extra >&2 || return 1
    TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$1.kern.bin.layout")
    KBASE=$(sed -n 's/^kernel_base=//p' "$1.kern.bin.layout")
    ./tools/mkimage_final.sh machine/machine-demo.conf "$1.kern.bin.plan" \
        "$1.kern.bin" "$1.kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
        "$1.final.bin" "$1.final.plan" || return 1
}

# boot_and_report <image> : runs QEMU, echoes the cleaned UART output.
boot_uart() { # $1 = final.bin, $2 = seconds
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/ctl.kern.bin.layout")
    $QEMU_CMD "$1" -nographic > "$SCRATCH/uart.log" 2>&1 &
    local qpid=$!
    sleep "$2"
    # the machine must have actually booted under QEMU: the process must stay
    # alive for the whole window (a launch failure would exit immediately).
    if ! kill -0 "$qpid" 2>/dev/null; then
        echo "MNEG-HARNESS-FAIL: QEMU process died during the boot window" >&2
        return 3
    fi
    kill "$qpid" 2>/dev/null
    wait "$qpid" 2>/dev/null
    sed '/qemu-system-aarch64: terminating/d' "$SCRATCH/uart.log" | tr -d '\000'
}

# region_delta <a.bin> <b.bin> <layout> <name> : verify a differs from b ONLY
# in the page-table region (zeroed in the no-tables proof) or in a single
# declared descriptor range (given as <start> <len> in hex). Prints the diff
# summary; exits nonzero on an unexpected delta.
region_delta() { # $1=ref, $2=tampered, $3=layout, $4=label, $5=allow-range(hex) $6=allow-len
    python3 - "$1" "$2" "$3" "$4" "${5:-}" "${6:-}" <<'PYEOF'
import sys
ref = open(sys.argv[1], "rb").read()
img = open(sys.argv[2], "rb").read()
layout = dict(l.rstrip("\n").split("=", 1) for l in open(sys.argv[3]) if "=" in l)
pt_off = int(layout["pt_embed_offset"], 0)
pt_len = int(layout["pt_size"], 0)
allow = set()
if sys.argv[5] and sys.argv[6]:
    s = int(sys.argv[5], 0); l = int(sys.argv[6], 0)
    allow = set(range(s, s + l))
diffs = [i for i in range(min(len(ref), len(img))) if ref[i] != img[i]]
outside = [i for i in diffs
           if not (pt_off <= i < pt_off + pt_len) and i not in allow]
if outside:
    print("MNEG-DIFF-FAIL: %s differs outside the allowed range: first %d bytes (%d total)"
          % (sys.argv[4], outside[0], len(outside)), file=sys.stderr)
    sys.exit(1)
print("MNEG-OK: %s differs from control ONLY where intended (%d bytes in the allowed region)"
      % (sys.argv[4], len(diffs)))
PYEOF
}

# ---- 1. CONTROL: generated tables boot ----
if ! kern_with "$SCRATCH/ctl"; then
    fail "control kernel materialization failed"; else
    OUT=$(boot_uart "$SCRATCH/ctl.final.bin" 30)
    if echo "$OUT" | grep -q 'STRESS-OK'; then
        echo "MNEG-1 (control: generated tables boot): PASS"
    else
        fail "control boot produced no STRESS-OK (output: $(echo "$OUT" | head -c 60))"
    fi
fi

# ---- 2. NO-TABLES: the same kernel without the table artifact cannot boot ----
# Evidence of a real boot attempt: the no-tables image must be byte-identical
# to the CONTROL image except for the page-table region (deterministically
# zero-filled), and QEMU must survive the boot window. An empty UART where
# the control boots proves the MACHINE reached the MMU-activation path and
# failed on the missing tables — not that QEMU failed to start.
if ! kern_with "$SCRATCH/notab" --no-tables; then
    fail "no-tables kernel materialization failed"; else
    if ! region_delta "$SCRATCH/ctl.final.bin" "$SCRATCH/notab.final.bin" \
            "$SCRATCH/ctl.kern.bin.layout" "no-tables"; then
        FAILS=$((FAILS+1))
    fi
    OUT=$(boot_uart "$SCRATCH/notab.final.bin" 10)
    RC=$?
    if [ "$RC" = "3" ]; then
        fail "MNEG-2: QEMU died during the boot window (no boot attempt)"
    elif echo "$OUT" | grep -q 'STRESS-OK'; then
        fail "no-tables boot reached STRESS-OK — the machine boots WITHOUT the generated tables"
    else
        echo "MNEG-2 (no-tables image cannot boot): PASS — machine reached boot, failed on empty tables"
    fi
fi

# ---- 3. TAMPER: invalidate the PT_LO UART descriptor (a known load-bearing
#      descriptor — the kernel banner write is the first UART access) ----
if [ ! -f "$SCRATCH/ctl.final.bin" ]; then
    fail "tamper proof skipped (no control image)"; else
    if ! python3 - "$SCRATCH/ctl.final.bin" "$SCRATCH/ctl.kern.bin.layout" "$SCRATCH/tamper.final.bin" <<'PYEOF'
import sys
img = bytearray(open(sys.argv[1], "rb").read())
layout = dict(l.rstrip("\n").split("=", 1) for l in open(sys.argv[2]) if "=" in l)
pt_off = int(layout["pt_embed_offset"], 0)
uart = int(layout["uart_base"], 0)
uart_idx = ((uart >> 21) & 0x1FF) * 8   # PT_LO entry for the declared UART
tamper_off = pt_off + uart_idx
img[tamper_off : tamper_off + 8] = b"\x00" * 8
open(sys.argv[3], "wb").write(bytes(img))
print("tamper_off=0x%x" % tamper_off)
PYEOF
    then
        fail "tamper image construction failed"
    else
        # prove the tamper changed ONLY the intended 8-byte UART descriptor
        TAMPER_OFF_NUM=$(python3 -c "
d=dict(l.rstrip('\n').split('=',1) for l in open('$SCRATCH/ctl.kern.bin.layout') if '=' in l)
print(int(d['pt_embed_offset'],0) + (((int(d['uart_base'],0)>>21)&0x1FF)*8))
")
        if ! region_delta "$SCRATCH/ctl.final.bin" "$SCRATCH/tamper.final.bin" \
                "$SCRATCH/ctl.kern.bin.layout" "tamper" \
                "$TAMPER_OFF_NUM" 8; then
            FAILS=$((FAILS+1))
        fi
        OUT=$(boot_uart "$SCRATCH/tamper.final.bin" 10)
        RC=$?
        if [ "$RC" = "3" ]; then
            fail "MNEG-3: QEMU died during the boot window (no boot attempt)"
        elif echo "$OUT" | grep -q 'STRESS-OK'; then
            fail "tampered-tables boot reached STRESS-OK — the UART descriptor is not load-bearing"
        else
            echo "MNEG-3 (invalidated UART descriptor kills the boot): PASS — machine reached boot, failed on the descriptor"
        fi
    fi
fi

# ---- 4. MOVE-UART: the mapping and the runtime access move together ----
# Move the UART to a different 2 MiB-aligned device address in a variant
# description. The generated PT_LO descriptor (at the model-derived index
# uart>>21) and the patched _uart_base slot must BOTH carry the new base:
# mapping and access derive from one model. QEMU's PL011 is physically
# fixed at 0x09000000, so the moved machine is verified structurally, not
# booted.
MOVED_UART=0x09200000
awk -v u="$MOVED_UART" 'BEGIN{printf "device.uart_base = 0x%x\n", u} /^device.uart_base/{next} {print}' \
    machine/machine-demo.conf > "$SCRATCH/moved.conf"
if ./tools/build_kernel.sh "$SCRATCH/moved.conf" "$SCRATCH/kern.s" "$SCRATCH/moved.kern.bin" "$SCRATCH/moved.kern.log" >/dev/null 2>&1; then
    python3 - "$SCRATCH/moved.kern.bin" "$SCRATCH/moved.kern.bin.layout" "$SCRATCH/moved.kern.log" "$MOVED_UART" <<'PYEOF'
import sys, struct
img = open(sys.argv[1], "rb").read()
layout = dict(l.rstrip("\n").split("=", 1) for l in open(sys.argv[2]) if "=" in l)
base = int(sys.argv[4], 0)
pt_off = int(layout["pt_embed_offset"], 0)
idx = (base >> 21) & 0x1FF
desc = int.from_bytes(img[pt_off + idx*8 : pt_off + idx*8 + 8], "little")
syms = {}
for line in open(sys.argv[3]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
uoff = syms["_uart_base"] - 0x40000000
slot = int.from_bytes(img[uoff : uoff + 8], "little")
problems = []
if (desc & 0x0000FFFFFFE00000) != base:
    problems.append("PT_LO[0x%x] descriptor address is 0x%x, expected 0x%x" % (idx, desc & 0x0000FFFFFFE00000, base))
if slot != base:
    problems.append("_uart_base slot is 0x%x, expected 0x%x" % (slot, base))
if problems:
    print("MACHINE-NEG-FAIL: move-uart: " + "; ".join(problems), file=sys.stderr)
    sys.exit(1)
print("MNEG-4 (moved uart_base moves descriptor + slot together): PASS")
PYEOF
    [ $? -eq 0 ] || FAILS=$((FAILS+1))
else
    fail "moved-uart machine was rejected by the model (variant must validate)"
fi

if [ "$FAILS" -gt 0 ]; then
    echo "MACHINE-NEG: FAIL ($FAILS proof(s) failed)"
    exit 1
fi
echo "MACHINE-NEG: PASS — tables are load-bearing and model-owned"
