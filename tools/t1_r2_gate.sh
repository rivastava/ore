#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_r2_gate.sh — T1 R2 Arena/Region/Slab family proof owner.
#
# Owns: structural RegionId + real SRegion lifecycle (rt.ore + hosted
# mechanical adapter), escape/move/destroy checking (front.ore), all-exit
# lowering (lower.ore), Slab + regalloc RAct consumer, S2 39/38/0.
#   hosted: r2_func via ore.sh --run (portable behavior only)
#   QEMU:   r2_func (differential: identical OK line as hosted),
#           r2_prov (census/provenance/reclaim, freestanding-only).
#   compile: r2n_* negatives must fail with the recorded marker.
#   chain: canonical s2_gate (exact-HEAD 39/38/0) runs nested; S2 RED => R2 RED.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1-r2}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# manifest: exactly these POSITIVES, no silent additions/removals/renames.
# Compare actual tests/t1/r2_*.ore (excluding r2n_* negatives) against the
# canonical positive list: an unlisted r2_*.ore (e.g. r2_manifest_probe)
# or a missing/renamed positive trips RED.
LISTED_POS="r2_func r2_prov"
for n in $LISTED_POS; do
    [ -f "tests/t1/$n.ore" ] || { bad "missing tests/t1/$n.ore"; }
done
disk_pos=$(ls tests/t1/r2_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^r2n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="r2_func r2_prov"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi
# negative manifest with required markers (structural diagnostic custody).
NEG="r2n_return_escape|escapes through return
r2n_outer_store|longer-lived owner
r2n_cross_renamed|cross-arena misuse
r2n_shadow_nested|cross-arena misuse
r2n_use_after_destroy|use after destroy
r2n_lexical_uad|undefined variable
r2n_double_destroy|double destroy
r2n_moved_from|use of moved value
r2n_field_escape|longer-lived owner
r2n_regionid_alloc|must be Arena
r2n_call_escape|escapes through return"
nneg=$(printf '%s\n' "$NEG" | grep -c '|')
ndisk=$(ls tests/t1/r2n_*.ore 2>/dev/null | wc -l | tr -d ' ')
if [ "$ndisk" != "$nneg" ]; then bad "negative manifest drift (disk=$ndisk listed=$nneg)"; else ok "negative manifest disk==listed==$nneg"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}

# 0. canonical S2 chain: R2 inherits the three restored region positives,
# so an S2 regression must propagate RED here (and thus through t1_gate).
# Requires the canonical s2_gate receipt at this exact HEAD: 39/38/0.
if ./tools/s2_gate.sh "$WORK/s2" > "$WORK/s2.log" 2>&1; then
    ok "canonical s2_gate PASS"
else
    bad "canonical s2_gate FAIL (see $WORK/s2.log)"
fi
S2RCPT="$WORK/s2/receipt.txt"
if [ -f "$S2RCPT" ] \
    && grep -q "^status=PASS$" "$S2RCPT" \
    && grep -q "^head=$HEAD$" "$S2RCPT" \
    && grep -q "^accept=39$" "$S2RCPT" \
    && grep -q "^reject=38$" "$S2RCPT" \
    && grep -q "^deferred_t1=0$" "$S2RCPT"; then
    ok "s2 receipt exact-HEAD 39/38/0 PASS"
else
    bad "s2 receipt mismatch (want PASS + head=$HEAD + 39/38/0)"
fi

# 1. hosted functional (manifest count 18: program self-asserts, runner
# independently requires — deleting a block trips RED on both layers).
if ./tools/ore.sh --run tests/t1/r2_func.ore > "$WORK/func_host.out" 2>&1; then
    if grep -q "R2-FUNC-OK" "$WORK/func_host.out" && ! grep -q "FAIL" "$WORK/func_host.out"; then
        HOST_N=$(grep -A1 'R2-FUNC-OK' "$WORK/func_host.out" | tail -1 | tr -d ' \r')
        if [ "$HOST_N" = "18" ]; then
            ok "hosted r2_func: R2-FUNC-OK passes= 18"
        else
            bad "hosted r2_func count drift (want 18, got $HOST_N)"
        fi
        HOST_OK="R2-FUNC-OK passes= $HOST_N"
    else
        bad "hosted r2_func output: $(tail -3 "$WORK/func_host.out" | tr '\n' ' ')"; HOST_OK=""
    fi
else
    bad "hosted r2_func run failed"; HOST_OK=""
fi

# 2. QEMU functional (differential vs hosted)
if ./tools/boot_kernel_ore.sh tests/t1/r2_func.ore > "$WORK/func_qemu.log" 2>&1; then
    uart_of "$WORK/func_qemu.log" > "$WORK/func_qemu.out"
    if grep -q "R2-FUNC-OK" "$WORK/func_qemu.out" && ! grep -q "FAIL" "$WORK/func_qemu.out"; then
        ok "qemu r2_func green"
        QEMU_N=$(grep -A1 'R2-FUNC-OK' "$WORK/func_qemu.out" | tail -1 | tr -d ' \r')
        QEMU_OK="R2-FUNC-OK passes= $QEMU_N"
        if [ "$QEMU_N" != "18" ]; then
            bad "qemu r2_func count drift (want 18, got $QEMU_N)"
        fi
        if [ -n "$HOST_OK" ] && [ "$HOST_OK" = "$QEMU_OK" ]; then
            ok "hosted==qemu differential ($HOST_OK)"
        else
            bad "hosted!=qemu differential (host=[$HOST_OK] qemu=[$QEMU_OK])"
        fi
    else
        bad "qemu r2_func output: $(tail -3 "$WORK/func_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r2_func boot failed"
fi

# 3. QEMU provenance/census (manifest count 10) + defer LIFO order.
if ./tools/boot_kernel_ore.sh tests/t1/r2_prov.ore > "$WORK/prov_qemu.log" 2>&1; then
    uart_of "$WORK/prov_qemu.log" > "$WORK/prov_qemu.out"
    if grep -q "R2-PROV-OK" "$WORK/prov_qemu.out" && ! grep -q "FAIL" "$WORK/prov_qemu.out"; then
        PROV_N=$(grep -A1 'R2-PROV-OK' "$WORK/prov_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$PROV_N" = "10" ]; then
            ok "qemu r2_prov: R2-PROV-OK passes= 10"
        else
            bad "qemu r2_prov count drift (want 10, got $PROV_N)"
        fi
        # LIFO: second-pushed defer (1002) must print before first (1001).
        L2=$(grep -n '^1002$' "$WORK/prov_qemu.out" | head -1 | cut -d: -f1)
        L1=$(grep -n '^1001$' "$WORK/prov_qemu.out" | head -1 | cut -d: -f1)
        if [ -n "$L2" ] && [ -n "$L1" ] && [ "$L2" -lt "$L1" ]; then
            ok "qemu r2_prov defer LIFO order (1002 before 1001)"
        else
            bad "qemu r2_prov defer order (want 1002 then 1001)"
        fi
    else
        bad "qemu r2_prov output: $(tail -4 "$WORK/prov_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r2_prov boot failed"
fi

# 4. structural negatives: each must fail with its recorded marker.
while IFS= read -r spec; do
    [ -z "$spec" ] && continue
    n="${spec%%|*}"; marker="${spec#*|}"
    if ./seed/obecir --backend reg "tests/t1/$n.ore" -o "$WORK/$n.s" > "$WORK/$n.err" 2>&1; then
        bad "negative accepted: $n"
    elif grep -qF "$marker" "$WORK/$n.err"; then
        ok "negative $n rejects ($marker)"
    else
        bad "negative $n wrong reason (want '$marker'): $(head -1 "$WORK/$n.err")"
    fi
done <<EOF
$NEG
EOF

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t1-r2"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
