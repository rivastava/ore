#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_r1_gate.sh — T1 R1 allocator-contract family proof owner.
#
# Owns: sized/realloc/aligned/census/per-task falsifiers over rt.ore
# (freestanding truth) + free_raw_host.s (hosted mechanical adapter).
#   hosted: r1_func via ore.sh --run (portable behavior only)
#   QEMU:   r1_func (differential: identical OK line as hosted),
#           r1_prov (provenance/OOM/census/balance, freestanding-only),
#           r1_fatal (checked-fatal OOM: PRE + OOM census, no POST).
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1-r1}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# manifest: exactly these sources, no silent additions/removals.
LISTED="r1_func r1_fatal r1_prov"
for n in $LISTED; do
    [ -f "tests/t1/$n.ore" ] || { bad "missing tests/t1/$n.ore"; }
done
disk=$(ls tests/t1/r1_*.ore 2>/dev/null | wc -l | tr -d ' ')
listed=$(echo "$LISTED" | wc -w | tr -d ' ')
if [ "$disk" != "$listed" ]; then bad "manifest drift (disk=$disk listed=$listed)"; else ok "manifest disk==listed==$listed"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}

# 1. hosted functional (manifest count 19: program self-asserts, runner
# independently requires — deleting a block trips RED on both layers).
if ./tools/ore.sh --run tests/t1/r1_func.ore > "$WORK/func_host.out" 2>&1; then
    if grep -q "R1-FUNC-OK" "$WORK/func_host.out" && ! grep -q "FAIL" "$WORK/func_host.out"; then
        HOST_N=$(grep -A1 'R1-FUNC-OK' "$WORK/func_host.out" | tail -1 | tr -d ' \r')
        if [ "$HOST_N" = "19" ]; then
            ok "hosted r1_func: R1-FUNC-OK passes= 19"
        else
            bad "hosted r1_func count drift (want 19, got $HOST_N)"
        fi
        HOST_OK="R1-FUNC-OK passes= $HOST_N"
    else
        bad "hosted r1_func output: $(tail -3 "$WORK/func_host.out" | tr '\n' ' ')"; HOST_OK=""
    fi
else
    bad "hosted r1_func run failed"; HOST_OK=""
fi

# 2. QEMU functional (differential vs hosted)
if ./tools/boot_kernel_ore.sh tests/t1/r1_func.ore > "$WORK/func_qemu.log" 2>&1; then
    uart_of "$WORK/func_qemu.log" > "$WORK/func_qemu.out"
    if grep -q "R1-FUNC-OK" "$WORK/func_qemu.out" && ! grep -q "FAIL" "$WORK/func_qemu.out"; then
        ok "qemu r1_func green"
        QEMU_N=$(grep -A1 'R1-FUNC-OK' "$WORK/func_qemu.out" | tail -1 | tr -d ' \r')
        QEMU_OK="R1-FUNC-OK passes= $QEMU_N"
        if [ "$QEMU_N" != "19" ]; then
            bad "qemu r1_func count drift (want 19, got $QEMU_N)"
        fi
        if [ -n "$HOST_OK" ] && [ "$HOST_OK" = "$QEMU_OK" ]; then
            ok "hosted==qemu differential ($HOST_OK)"
        else
            bad "hosted!=qemu differential (host=[$HOST_OK] qemu=[$QEMU_OK])"
        fi
    else
        bad "qemu r1_func output: $(tail -3 "$WORK/func_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r1_func boot failed"
fi

# 3. QEMU provenance/OOM/census
if ./tools/boot_kernel_ore.sh tests/t1/r1_prov.ore > "$WORK/prov_qemu.log" 2>&1; then
    uart_of "$WORK/prov_qemu.log" > "$WORK/prov_qemu.out"
    if grep -q "R1-PROV-OK" "$WORK/prov_qemu.out" && ! grep -q "FAIL" "$WORK/prov_qemu.out"; then
        PROV_N=$(grep -A1 'R1-PROV-OK' "$WORK/prov_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$PROV_N" = "9" ]; then
            ok "qemu r1_prov: R1-PROV-OK passes= 9"
        else
            bad "qemu r1_prov count drift (want 9, got $PROV_N)"
        fi
    else
        bad "qemu r1_prov output: $(tail -4 "$WORK/prov_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r1_prov boot failed"
fi

# 4. QEMU checked-fatal: PRE + OOM census present, POST absent (loud death,
# never silent null success, never continued execution).
if ./tools/boot_kernel_ore.sh tests/t1/r1_fatal.ore > "$WORK/fatal_qemu.log" 2>&1; then
    uart_of "$WORK/fatal_qemu.log" > "$WORK/fatal_qemu.out"
    if grep -q "R1-FATAL-PRE" "$WORK/fatal_qemu.out" \
       && grep -q "OOM:" "$WORK/fatal_qemu.out" \
       && ! grep -q "R1-FATAL-POST" "$WORK/fatal_qemu.out"; then
        ok "qemu r1_fatal: loud OOM death, no continuation"
    else
        bad "qemu r1_fatal output: $(tail -4 "$WORK/fatal_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r1_fatal boot failed"
fi

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t1-r1"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
