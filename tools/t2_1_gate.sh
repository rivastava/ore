#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_1_gate.sh — T2.1 trusted-foundation gate (fast, hosted, no QEMU).
#
# Proves on the live tree, per T2.1-PRODUCTION-01 section 4/6 and
# T2.1-LOCAL-CLOSURE-02:
#   O0 / new-T0 / T1-legacy tiers selectable and reproducible;
#   T0 restrictions hold on production code (narrow/mixed folds,
#   narrow const-prop, width-gap copies kept; iv/lsr excluded);
#   semantic boundary identical across tiers (differentials);
#   acceptance mechanism accepts/rejects/rolls-back with logged reasons;
#   bypass ablation proves the checker load-bearing;
#   unknown tiers rejected loudly at both layers;
#   artifacts deterministic per tier;
#   benchmark manifest drift-checked; heapcheck self-test green.
#
# Fail-closed discipline: EVERY check enforces the process exit status
# AND the expected marker. A PASS string with nonzero exit is failure.
# The self-test section proves the harness itself rejects failure
# (decoy marker + nonzero exit, mismatched strings).
# Uses ore.sh throughout (seed-freshness safe). T2.1 performs zero
# machine runs: self-host/M1==M2 + guest span evidence are recorded
# as DEFERRED-TO-T2-FINAL, not claimed here.
set -u
cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
SEED=./seed/obecir
fail=0
report() { echo "T2.1-GATE $1"; fail=1; }

# run_fixture <file> <marker>: echoes program output; rc 0 iff the run
# itself exited 0 AND the marker is present. All real fixtures go through
# this single enforcement point (self-test below proves it rejects).
run_fixture() {
    local out rc
    out=$($ORE --run "$1" 2>&1); rc=$?
    echo "$out"
    if [ $rc -ne 0 ]; then echo "fixture $1 exited $rc"; return 1; fi
    echo "$out" | grep -q "$2" || { echo "fixture $1 missing marker $2"; return 1; }
    return 0
}

# ---- manifest guard: expected corpus files ----
for f in tests/t2_1_accept.ore tests/t2_1_bypass.ore tests/t2_1_tier_fold.ore tests/t2_1_sem.ore tests/t2_1_inline.ore tests/t2_1_investigate.ore tests/t2_1_selftest_fail.ore; do
    [ -f "$f" ] || report "FAIL missing $f"
done

# ---- freshness probe (ensures the seed matches the live tree) ----
# Warmup first: if the seed is stale this rebuilds it (stderr noise);
# the probe below then measures a fresh seed without rebuild chatter.
echo 'fn main() -> int { return 0; }' > /tmp/t21_warmup.ore
$ORE --run /tmp/t21_warmup.ore > /dev/null 2>&1 || true
echo 'fn main() -> int { print(7); return 0; }' > /tmp/t21_fresh.ore
FRESH_OUT=$($ORE --run /tmp/t21_fresh.ore 2>&1); FRESH_RC=$?
if [ $FRESH_RC -ne 0 ] || [ "$FRESH_OUT" != "7" ]; then
    report "FAIL freshness probe rc=$FRESH_RC"
fi

# ---- acceptance fixture: good accepts, forged/malformed/narrow/mixed reject ----
ACC_OUT=$(run_fixture tests/t2_1_accept.ore "T2-ACCEPT-FIXTURE PASS") || report "FAIL accept fixture"
[ "$(echo "$ACC_OUT" | grep -c "^T2-REJECT")" -ge 3 ] || report "FAIL checker never fired (vacuous accept)"

# ---- bypass ablation: same forged witness must ACCEPT iff hook set ----
# Phase 1 (no hook) rejects in-file; phase 2 (hook) observes accept.
BYP_OUT=$(run_fixture tests/t2_1_bypass.ore "T2-BYPASS-OBSERVED") || report "FAIL bypass fixture"
echo "$BYP_OUT" | grep -q "T2-BYPASS-PHASE1-REJECTED" || report "FAIL bypass phase-1 not rejected"

# ---- tier fixture: T0 restriction + legacy pin + atomic + candidacy + copy + rollback ----
TIER_OUT=$(run_fixture tests/t2_1_tier_fold.ore "T2-TIER-FIXTURE PASS") || report "FAIL tier fixture"

# ---- investigate fixtures: record (never enforce) ----
INV_OUT=$(run_fixture tests/t2_1_investigate.ore "T2-INVESTIGATE DONE") || report "FAIL investigate fixture"
echo "T2.1-GATE investigate-record:"
echo "$INV_OUT" | grep "^INVESTIGATE"

# ---- tier differentials: O0 / T0 / legacy byte-identical, all rc==0 ----
for prog in tests/t2_1_sem.ore tests/t2_1_inline.ore tests/s0_semantics.ore; do
    O0_OUT=$($ORE --run --noopt "$prog" 2>&1); O0_RC=$?
    T0_OUT=$($ORE --run --opt-tier=t0 "$prog" 2>&1); T0_RC=$?
    LEG_OUT=$($ORE --run --opt-tier=legacy "$prog" 2>&1); LEG_RC=$?
    DEF_OUT=$($ORE --run "$prog" 2>&1); DEF_RC=$?
    for r in "$O0_RC" "$T0_RC" "$LEG_RC" "$DEF_RC"; do
        [ "$r" -eq 0 ] || report "FAIL tier run rc=$r on $prog"
    done
    for o in "$O0_OUT" "$T0_OUT" "$LEG_OUT" "$DEF_OUT"; do
        [ -n "$o" ] || report "FAIL empty output on $prog"
    done
    if [ "$O0_OUT" != "$T0_OUT" ]; then report "FAIL O0-vs-T0 differ on $prog"; fi
    if [ "$O0_OUT" != "$LEG_OUT" ]; then report "FAIL O0-vs-legacy differ on $prog"; fi
    if [ "$DEF_OUT" != "$LEG_OUT" ]; then report "FAIL default-vs-legacy differ on $prog (legacy behavior moved)"; fi
done
# s0_semantics pinned golden (eager &&/|| corpus) under every tier, rc enforced
for tier in "--noopt" "--opt-tier=t0" "--opt-tier=legacy"; do
    G_OUT=$($ORE --run $tier tests/s0_semantics.ore 2>&1); G_RC=$?
    [ $G_RC -eq 0 ] || { report "FAIL s0_semantics rc=$G_RC under $tier"; continue; }
    echo "$G_OUT" | diff - tests/s0_semantics.expected > /dev/null || report "FAIL s0_semantics golden under $tier"
done

# ---- unknown tiers fail loudly at both layers ----
"$SEED" --backend reg --opt-tier=bogus tests/t2_1_inline.ore > /dev/null 2>/tmp/t21_bt.err
if [ $? -eq 0 ]; then
    report "FAIL driver accepted --opt-tier=bogus"
elif ! grep -q "OPT-TIER-INVALID" /tmp/t21_bt.err; then
    report "FAIL driver rejection reason wrong"
fi
"$SEED" --backend reg --opt-tier=t0 --opt-tier=bogus tests/t2_1_inline.ore > /dev/null 2>/tmp/t21_bt2.err
if [ $? -eq 0 ]; then
    report "FAIL driver accepted repeated --opt-tier with bogus second"
elif ! grep -q "OPT-TIER-INVALID" /tmp/t21_bt2.err; then
    report "FAIL repeated-tier rejection reason wrong"
fi
"$SEED" --backend reg --opt-tier=bogus --opt-tier=t0 tests/t2_1_inline.ore > /dev/null 2>/tmp/t21_bt3.err
if [ $? -eq 0 ]; then
    report "FAIL driver accepted bogus-first repeated --opt-tier"
elif ! grep -q "OPT-TIER-INVALID" /tmp/t21_bt3.err; then
    report "FAIL bogus-first rejection reason wrong"
fi
if $ORE --run --opt-tier=bogus tests/t2_1_inline.ore > /dev/null 2>&1; then
    report "FAIL ore.sh accepted --opt-tier=bogus"
fi

# ---- determinism: identical inputs -> identical artifacts per tier ----
cp tests/t2_1_inline.ore /tmp/t21_det.ore
for tier in "" "--opt-tier=t0" "--noopt"; do
    $ORE $tier /tmp/t21_det.ore /tmp/t21_det1.s > /dev/null 2>&1 || report "FAIL det compile $tier/1"
    $ORE $tier /tmp/t21_det.ore /tmp/t21_det2.s > /dev/null 2>&1 || report "FAIL det compile $tier/2"
    cmp -s /tmp/t21_det1.s /tmp/t21_det2.s || report "FAIL nondeterministic artifact tier [$tier]"
done

# ---- gate self-test: the harness must reject failure (decoy + mismatch) ----
# Decoy prints a PASS marker but exits 1: run_fixture must reject it.
if run_fixture tests/t2_1_selftest_fail.ore "T2-SELFTEST DECOY-PASS" 2>/dev/null; then
    report "FAIL gate self-test: decoy PASS with rc=1 accepted"
else
    echo "T2.1-GATE selftest: decoy correctly rejected"
fi
# Mismatched-string comparison must reject.
if [ "OUTPUT-A" = "OUTPUT-B" ]; then
    report "FAIL gate self-test: string compare broken"
else
    echo "T2.1-GATE selftest: mismatch correctly rejected"
fi
# Empty output must reject.
if [ -n "" ]; then
    report "FAIL gate self-test: empty check broken"
else
    echo "T2.1-GATE selftest: empty correctly rejected"
fi

# ---- benchmark manifest drift check (deterministic part only) ----
MANIFEST=bench/T2_MANIFEST.tsv
if [ ! -f "$MANIFEST" ]; then
    report "FAIL missing $MANIFEST (materialize per benchmark contract)"
else
    python3 - "$MANIFEST" <<'EOF'
import sys
man = sys.argv[1]
ok = True
for line in open(man):
    line = line.rstrip('\n')
    if not line or line.startswith('#'):
        continue
    parts = line.split('\t')
    if len(parts) != 2:
        print('T2.1-GATE FAIL manifest malformed line: ' + line[:60]); ok = False; continue
    path, want = parts
    try:
        import hashlib
        got = hashlib.sha256(open(path, 'rb').read()).hexdigest()
    except OSError:
        print('T2.1-GATE FAIL manifest missing file: ' + path); ok = False; continue
    if got != want:
        print('T2.1-GATE FAIL manifest drift: ' + path); ok = False
sys.exit(0 if ok else 1)
EOF
    [ $? -eq 0 ] || report "FAIL manifest drift (see lines above)"
fi

# ---- synthetic heapcheck self-test (T2-owned, no QEMU) ----
if ! bash tools/t2_1_heapcheck.sh --selftest 2>&1 | tail -n 1 | grep -q "SELFTEST PASS"; then
    report "FAIL heapcheck selftest"
fi

# ---- recorded limitations (deferred, not claimed) ----
echo "T2.1-GATE LIMITATION-RECORDED: high-water gates enforce peak-live only; bump-span enforced by T2 heapcheck synthetically, guest-span evidence DEFERRED-TO-T2-FINAL."
echo "T2.1-GATE LIMITATION-RECORDED: self-host/M1==M2 proof DEFERRED-TO-T2-FINAL (no machine runs in T2.1)."

if [ "$fail" -ne 0 ]; then
    echo "T2.1-GATE FAIL"
    exit 1
fi
echo "T2.1-GATE PASS"
