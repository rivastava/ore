#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_2_gate.sh — T2.2 optimizer-sovereignty gate (fast, hosted, no QEMU).
#
# NAMING: this is the OPTIMIZER T2.2 gate. It is deliberately NOT named
# t2_gate.sh — that name belongs to the T2 cumulative storage/time/file-API
# slice orchestrator (families i1/i2/i3), which is unrelated work that
# must keep its own proof owner.
#
# Proves on the live tree:
#   T2 optimizer tier selectable and fail-closed (unknown tiers reject at
#   both the driver and the ore.sh layer);
#   T2 base identical to trusted T0 on the semantic corpus (differentials);
#   candidate staging/rollback exact on live IR (stage fixture);
#   OPT-02 fold-witness validator accepts sound folds and rejects forged,
#   narrow, mixed-sign and out-of-allowlist folds (unit fixture), with zero
#   witness rejections on the semantic corpus (T2 == T0 on admitted folds);
#   T0 + legacy stability (delegates to the closed T2.1 gate, untouched).
#
# Fail-closed discipline (inherited from T2.1): every check enforces the
# process exit status AND the expected marker.
# Heavyweight proofs (QEMU, M1/M2, whole-machine) are DEFERRED-TO-T2-FINAL.
set -u
cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
SEED=./seed/obecir
fail=0
report() { echo "T2-GATE $1"; fail=1; }

# run_fixture <file> <marker>: echoes output; rc 0 iff run exited 0 AND
# the marker is present.
run_fixture() {
    local out rc
    out=$($ORE --run "$1" 2>&1); rc=$?
    echo "$out"
    if [ $rc -ne 0 ]; then echo "fixture $1 exited $rc"; return 1; fi
    echo "$out" | grep -q "$2" || { echo "fixture $1 missing marker $2"; return 1; }
    return 0
}

# ---- T2 tier selectable; staging/rollback proof ----
T2_STAGE_OUT=$(run_fixture tests/t2_2_stage.ore "T2-STAGE-FIXTURE PASS") || report "FAIL stage fixture"

# ---- OPT-02 fold-witness validator ----
run_fixture tests/t2_2_fold_witness.ore "T2-FOLD-WITNESS PASS" || report "FAIL fold-witness fixture"

# ---- OPT-02 CFG staging hostile negatives ----
run_fixture tests/t2_2_cfg_hostile.ore "T2-CFG-HOSTILE PASS" || report "FAIL cfg-hostile fixture"

# ---- OPT-02 CFG edge-map validator ----
run_fixture tests/t2_2_cfg_validate.ore "T2-CFG-VALIDATE PASS" || report "FAIL cfg-validate fixture"

# ---- OPT-02 inline expansion validator ----
run_fixture tests/t2_2_inline_validate.ore "T2-INLINE-VALIDATE PASS" || report "FAIL inline-validate fixture"

# ---- OPT-03 alias must-facts + non-interference ----
run_fixture tests/t2_2_alias_validate.ore "T2-ALIAS-VALIDATE PASS" || report "FAIL alias-validate fixture"

# ---- OPT-04 cross-block load GVN ----
run_fixture tests/t2_2_gvn_validate.ore "T2-GVN-VALIDATE PASS" || report "FAIL gvn-validate fixture"

# ---- OPT-05 loop certs + guards ----
run_fixture tests/t2_2_loop_validate.ore "T2-LOOP-VALIDATE PASS" || report "FAIL loop-validate fixture"

# ---- OPT-05 bounded unrolling + cost gate ----
run_fixture tests/t2_2_unroll_validate.ore "T2-UNROLL-VALIDATE PASS" || report "FAIL unroll-validate fixture"

# ---- OPT-08 static layout validator ----
run_fixture tests/t2_2_layout_validate.ore "T2-LAYOUT-VALIDATE PASS" || report "FAIL layout-validate fixture"

# ---- IR arity lint (ILoad is 3-field: dst, base, idx) ----
# A 2-name + wildcard ILoad pattern binds dst->base (always >= 0, so a
# `< 0` frame check silently never fires). Four instances of this slip
# were caught during unroll development; this fails the gate loudly.
if grep -rn --include="*.ore" -E "ILoad\([a-z][A-Za-z_0-9]*, [a-z][A-Za-z_0-9]*, _\)" stdlib/ tests/t2_2_unroll_validate.ore > /dev/null 2>&1; then
    report "FAIL ILoad arity slip (2-name + wildcard binds dst as base)"
fi

# ---- stdout-pollution lint (compiler diagnostics must not corrupt artifacts) ----
# opt.ore runs inside the compiler: print() goes to stdout, which IS the
# .s/IR artifact for --asm/--dump-ir. Allowed: OPT-abort lines (failed
# builds discard stdout), the flag-gated PERF dump, and comments.
# Everything else (especially per-candidate tracing) must use diag.
python3 - stdlib/opt.ore <<'EOF' || report "FAIL stdout print in opt.ore outside allowlist (use diag)"
import sys
allow = ("OPT: abort", "itoa(e)", " errors)", "PERF", "c_perf", "c_licm",
         " licm", " gvn", " srounds", " edge", " digest", " ur", " iv",
         " lsr", " lay", '"\\n"')
bad = []
for i, line in enumerate(open(sys.argv[1]), start=1):
    s = line.strip()
    if "print(" not in s:
        continue
    if s.startswith("//"):
        continue
    if any(a in s for a in allow):
        continue
    bad.append("%d:%s" % (i, s[:70]))
if bad:
    print("BADPRINTS: " + "; ".join(bad[:5]))
    sys.exit(1)
EOF

# ---- T2 fuzz corpus replay (pinned subset; full sweep: t2_fuzz.py) ----
# loopcarry_gvn01 is the minimized FZ-T2-GVN-01 regression (hung pre-fix);
# the generated files pin opt-domain coverage across seeds.
for prog in tests/t2_fuzz_corpus/loopcarry_gvn01.ore tests/t2_fuzz_corpus/unroll_tripedge.ore tests/t2_fuzz_corpus/unroll_zeroeffect.ore tests/t2_fuzz_corpus/f7_0.ore tests/t2_fuzz_corpus/f7_4.ore tests/t2_fuzz_corpus/f42_10.ore tests/t2_fuzz_corpus/f99_5.ore tests/t2_fuzz_corpus/f99_19.ore; do
    F0_OUT=$($ORE --run --noopt "$prog" 2>&1); F0_RC=$?
    FT_OUT=$($ORE --run --opt-tier=t0 "$prog" 2>&1); FT_RC=$?
    F2_OUT=$($ORE --run --opt-tier=t2 "$prog" 2>&1); F2_RC=$?
    [ "$F0_RC" -eq 0 ] || report "FAIL fuzz $prog O0 rc=$F0_RC"
    [ "$FT_RC" -eq 0 ] || report "FAIL fuzz $prog T0 rc=$FT_RC"
    [ "$F2_RC" -eq 0 ] || report "FAIL fuzz $prog T2 rc=$F2_RC"
    if [ "$F0_OUT" != "$FT_OUT" ]; then report "FAIL fuzz $prog O0-vs-T0 differ"; fi
    if [ "$F0_OUT" != "$F2_OUT" ]; then report "FAIL fuzz $prog O0-vs-T2 differ"; fi
    echo "$F2_OUT" | grep -q "T2-REJECT" && report "FAIL fuzz $prog T2-REJECT present"
    if [ "$F2_OUT" != "$(cat "$prog.expected")" ]; then report "FAIL fuzz $prog golden mismatch"; fi
done

# ---- OPT-07 whole-program reachability ----
run_fixture tests/t2_2_reach_validate.ore "T2-REACH-VALIDATE PASS" || report "FAIL reach-validate fixture"

# ---- OPT-06 devirtualization ----
run_fixture tests/t2_2_devirt_validate.ore "T2-DEVIRT-VALIDATE PASS" || report "FAIL devirt-validate fixture"

# ---- Cost model v1 units (explicitly unconsumed in T2.2) ----
run_fixture tests/t2_2_cost_validate.ore "T2-COST-VALIDATE PASS" || report "FAIL cost-validate fixture"

# ---- T2 base identical to T0 on the semantic corpus ----
for prog in tests/t2_1_sem.ore tests/t2_1_inline.ore tests/s0_semantics.ore; do
    T0_OUT=$($ORE --run --opt-tier=t0 "$prog" 2>&1); T0_RC=$?
    T2_OUT=$($ORE --run --opt-tier=t2 "$prog" 2>&1); T2_RC=$?
    [ "$T0_RC" -eq 0 ] || report "FAIL T0 run rc=$T0_RC on $prog"
    [ "$T2_RC" -eq 0 ] || report "FAIL T2 run rc=$T2_RC on $prog"
    [ -n "$T0_OUT" ] || report "FAIL empty T0 output on $prog"
    if [ "$T0_OUT" != "$T2_OUT" ]; then report "FAIL T0-vs-T2 differ on $prog"; fi
    echo "$T2_OUT" | grep -q "T2-REJECT" && report "FAIL unexpected T2-REJECT on $prog"
done
# s0 golden under t2 as well
G_OUT=$($ORE --run --opt-tier=t2 tests/s0_semantics.ore 2>&1); G_RC=$?
[ $G_RC -eq 0 ] || report "FAIL s0_semantics rc=$G_RC under t2"
echo "$G_OUT" | diff - tests/s0_semantics.expected > /dev/null || report "FAIL s0_semantics golden under t2"

# ---- unknown tiers still rejected at both layers ----
"$SEED" --backend reg --opt-tier=t3 tests/t2_1_inline.ore > /dev/null 2>/tmp/t2_bt.err
if [ $? -eq 0 ]; then
    report "FAIL driver accepted --opt-tier=t3"
elif ! grep -q "OPT-TIER-INVALID" /tmp/t2_bt.err; then
    report "FAIL driver t3 rejection reason wrong"
fi
if $ORE --run --opt-tier=t3 tests/t2_1_inline.ore > /dev/null 2>&1; then
    report "FAIL ore.sh accepted --opt-tier=t3"
fi

# ---- T0 + legacy stability: the closed T2.1 gate still passes ----
if ! bash tools/t2_1_gate.sh > /tmp/t2_delegated_t21.log 2>&1; then
    report "FAIL delegated t2_1_gate.sh (T0/legacy moved; see /tmp/t2_delegated_t21.log)"
fi

# ---- recorded limitations (deferred, not claimed) ----
echo "T2-GATE LIMITATION-RECORDED: self-host/M1==M2 + guest evidence DEFERRED-TO-T2-FINAL."
echo "T2-GATE LIMITATION-RECORDED: T2 candidate families beyond the T0 base ship only with per-family validators (in progress)."

if [ "$fail" -ne 0 ]; then
    echo "T2-GATE FAIL"
    exit 1
fi
echo "T2-GATE PASS"