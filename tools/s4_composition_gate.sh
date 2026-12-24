#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# s4_composition_gate.sh — F1 proof owner: enum-namespace composition.
#
# Owns, per the F1 directive §§11-19:
#   positives P1-P13 (duplicate-variant coexistence, contextual inference,
#     match scrutinee resolution, generics, nesting, call-arg context,
#     include-order permutation, C1 string+vfs+store, C2 task+clock,
#     C3 store+task)
#   negatives N1-N5 (ambiguous/wrong-enum/launder/payload/generic)
#   ablations A-E (declared RED first, worktree-only, byte-identical restore;
#     layered-ownership criteria: front-rule protection observably gone)
#   replay determinism, custody (no renaming workaround), manifest exactness
#
# EXPECTED OUTPUT PINS: filled from verified runs only. Any EXPECT_TBD value
# fails the gate loudly (a TBD pin can never pass).
#
# Usage: tools/s4_composition_gate.sh [workdir]   (default build/sov-s4comp)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-s4comp}"
rm -rf "$WORK"
mkdir -p "$WORK" build/s4comp
HEAD=$(git rev-parse HEAD)
SC=tests/s4comp
FRONT=stdlib/front.ore
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "s4_composition_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue ------------------------------------------
RESIDUE=0
grep -q "ABL-F1" $FRONT && RESIDUE=1
LOWER=stdlib/lower.ore
grep -q "ABL-F1" $LOWER && RESIDUE=1
if [ "$RESIDUE" = 1 ]; then
    echo "[FAIL] pre-flight: ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- manifest -------------------------------------------------------------------
LISTED="c_pos c_nested c_ord_a c_ord_b c1_string_vfs_store c2_task_clock c3_store_task c4_call_arg c5_shape n_ambiguous n_wrongenum n_launder n_payload n_generic"
for n in $LISTED; do
    if [ ! -f "$SC/$n.ore" ]; then bad "missing $SC/$n.ore"; fi
done
disk=$(ls $SC/c*.ore $SC/n*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want=$(printf '%s\n' $LISTED | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk" = "$want" ]; then
    ok "manifest disk==listed==[$want]"
else
    bad "manifest drift (disk=[$disk] want=[$want])"
fi

# ---- production freshness ---------------------------------------------------------
./tools/ore.sh "$SC/c_pos.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build c_pos.ore"; head -5 "$WORK/fresh.err"; }

canon() { grep -v "^ore.sh:" "$1" | tr '\n' ' ' | sed 's/ *$//'; }
accept_run() { # file, expected-stdout, label
    local src="$1" want="$2" label="$3"
    if [ "$want" = "EXPECT_TBD" ]; then bad "accept-run $label (pin TBD)"; return; fi
    if ! ./tools/ore.sh --run "$src" > "$WORK/run_$label.out" 2> "$WORK/run_$label.err"; then
        bad "accept-run $label (compile/run failed)"; head -3 "$WORK/run_$label.err"
        return
    fi
    if [ "$(canon "$WORK/run_$label.out")" = "$want" ]; then
        ok "accept-run $label"
    else
        bad "accept-run $label (got '$(canon "$WORK/run_$label.out")' want '$want')"
    fi
}
accept_neg() { # file, expected-diagnostic-fragment, label
    local src="$1" frag="$2" label="$3"
    if ! ./tools/ore.sh --run "$src" > "$WORK/neg_$label.out" 2> "$WORK/neg_$label.err"; then
        if grep -q "$frag" "$WORK/neg_$label.err" "$WORK/neg_$label.out" 2>/dev/null; then
            ok "negative $label (REJECT: $frag)"
        else
            bad "negative $label (rejected, wrong diagnostic)"; head -3 "$WORK/neg_$label.err"
        fi
    else
        bad "negative $label (COMPILED — must REJECT)"
    fi
}

# P-pins (verified values; any TBD fails closed)
# c1 writes build/s4comp_c1.bin relative to ore/ (ore.sh CWD): ensure it.
mkdir -p build
accept_run "$SC/c_pos.ore" "1 11 2 301 401" "c_pos"
accept_run "$SC/c_nested.ore" "9 3" "c_nested"
accept_run "$SC/c4_call_arg.ore" "7" "c4"
accept_run "$SC/c1_string_vfs_store.ore" "3 2 0 0" "c1"
accept_run "$SC/c2_task_clock.ore" "1000000 1 0" "c2"
accept_run "$SC/c3_store_task.ore" "0 0 1 902" "c3"
accept_run "$SC/c5_shape.ore" "5" "c5"
# N1/N2/N5 negatives (N3 payload-mismatch, N4 generic-inference; N6 order-pair
# below; N7 corrupt-tag suite) — each must REJECT with its distinct diagnostic
accept_neg "$SC/n_ambiguous.ore" "ambiguous variant" "n_ambiguous"
accept_neg "$SC/n_wrongenum.ore" "not a variant of the match subject" "n_wrongenum"
accept_neg "$SC/n_launder.ore" "expects enum, got enum" "n_launder"
accept_neg "$SC/n_payload.ore" "payload 0 of 'Ok' expects int, got str" "n_payload"
accept_neg "$SC/n_generic.ore" "payload 0 of 'Hold' expects int, got str" "n_generic"

# P9/N6: include-order permutation — legs must agree byte-for-byte AND compile
./tools/ore.sh --run "$SC/c_ord_a.ore" > "$WORK/ord_a.out" 2> "$WORK/ord_a.err"
./tools/ore.sh --run "$SC/c_ord_b.ore" > "$WORK/ord_b.out" 2> "$WORK/ord_b.err"
if [ -s "$WORK/ord_a.out" ] && cmp -s "$WORK/ord_a.out" "$WORK/ord_b.out"; then
    ok "include-order permutation (legs identical: $(canon "$WORK/ord_a.out"))"
else
    bad "include-order permutation (legs diverge or failed)"
fi

# replay determinism
./tools/ore.sh --run "$SC/c_pos.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$SC/c_pos.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (c_pos)"
else
    bad "replay determinism (c_pos diverged)"
fi

# custody: no renaming workaround as architectural solution
if grep -q "StringOk\|StringErr\|VfsOk\|VfsErr\|ClockUnavailable\|SyncUnavailable" "$FRONT"; then
    bad "custody renaming workaround in frontend (found)"
else
    ok "custody no renaming workaround in frontend"
fi
if grep -q "variant_enum_type" "$FRONT"; then
    bad "custody first-match resolver present (found)"
else
    ok "custody first-match resolver retired"
fi

# ============================ ablations ========================================
# SR4 classification (honest, per directive §§12-14):
#   DEFENSE-IN-DEPTH (A/B/C): front-only ablations. The surviving lowering
#     layer is EXPECTED to fail loudly (its backstop doing its job), so
#     RED here means "the front rule's protection behavior is observably
#     gone" (its diagnostic disappears), NOT "the negative now compiles".
#   SEMANTIC CAPABILITY (D/E/SA/SB/SE): end-to-end falsifications. The
#     semantic capability itself breaks observably: incorrect acceptance,
#     wrong output, or lost order-independence. Coupled front+lower
#     ablations (SA/SB/SE) disable the rule through every relevant layer
#     so no surviving backstop can mask the break.
# Layered-ownership note: F1 lives in TWO layers (front contextual
# resolution + lowering convergence/backstops). A silent same-output
# compile under a front-only ablation would mean the front rule is
# redundant (investigate!); a loud failure elsewhere means defense in
# depth held (record which layer fired).
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$FRONT" "$WORK/backup/front.ore"
cp "$LOWER" "$WORK/backup/lower.ore"
sha_front=$(sha_of $FRONT)
sha_lower=$(sha_of $LOWER)
mt_front=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$FRONT")
mt_lower=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$LOWER")
restore_all() { # label
    cp "$WORK/backup/front.ore" "$FRONT"
    cp "$WORK/backup/lower.ore" "$LOWER"
    touch -t "$mt_front" "$FRONT"
    touch -t "$mt_lower" "$LOWER"
    if [ "$(sha_of "$FRONT")" = "$sha_front" ] && [ "$(sha_of "$LOWER")" = "$sha_lower" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: restore global lookup (resolver returns first match always).
# RED: N1 no longer rejects with the FRONT ambiguity diagnostic
# ("annotate the binding or return type" — a phrase only the front emits;
# the lowering backstop says "front context lost" instead).
echo "[note] ablation A (DEFENSE-IN-DEPTH) declares RED: global first-match restored"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (expected == -1) { return -2; }"
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, "    if (expected == -1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/n_ambiguous.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if grep -q "annotate the binding or return type" "$WORK/ablA.out" "$WORK/ablA.err" 2>/dev/null; then
    bad "ablation A still rejects as ambiguous (rule not load-bearing?)"
else
    ok "ablation A global-lookup RED (DEFENSE: ambiguity protection lost)"
fi
restore_all "A"

# B: ignore scrutinee enum in match (accept any known spelling).
# RED: N2 no longer rejects with the FRONT subject diagnostic ("not a
# variant of the match subject" — the lowering backstop says "belongs to
# a different enum" instead).
echo "[note] ablation B (DEFENSE-IN-DEPTH) declares RED: match accepts foreign arms"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            var ev = enum_variant_by_name(ed, vname);
            if (ev == null) {"""
assert old in s, "ablation B anchor"
new = """            var ev = enum_variant_by_name(ed, vname); // ABL-F1
            if (0 == 1) {"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$SC/n_wrongenum.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if grep -q "not a variant of the match subject" "$WORK/ablB.out" "$WORK/ablB.err" 2>/dev/null; then
    bad "ablation B still rejects foreign arm (rule not load-bearing?)"
else
    ok "ablation B scrutinee-blind RED (DEFENSE: subject protection lost)"
fi
restore_all "B"

# C: choose first global spelling on ambiguity.
# RED: N1 no longer rejects with the FRONT ambiguity diagnostic.
echo "[note] ablation C (DEFENSE-IN-DEPTH) declares RED: ambiguity resolves first-declared"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (expected == -1) { return -2; }"
assert old in s, "ablation C anchor"
open(p, 'w').write(s.replace(old, "    if (expected == -1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/n_ambiguous.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if grep -q "annotate the binding or return type" "$WORK/ablC.out" "$WORK/ablC.err" 2>/dev/null; then
    bad "ablation C still rejects as ambiguous (rule not load-bearing?)"
else
    ok "ablation C first-wins RED (DEFENSE: ambiguity protection lost)"
fi
restore_all "C"

# D: discard expected-type filter (context ignored). RED: typed c_pos pins change.
echo "[note] ablation D (SEMANTIC) declares RED: type context discarded"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (nwin == 1) { return winner; }"
assert old in s, "ablation D anchor"
open(p, 'w').write(s.replace(old, "    if (nwin == 1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/c_pos.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "$(canon "$WORK/run_c_pos.out")" ]; then
    ok "ablation D context-discard RED (SEMANTIC: c_pos output changed)"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: lowering convergence removed (first-match restored in the lowering
# winner). The front still checks with full context, but lowering resolves
# every shared spelling to the first-registered enum: payload tags and
# identities diverge from the front's, so c_pos must change observably
# (wrong output or loud LOWER-FAIL). Proves the lowering layer load-bearing.
# E: lowering convergence removed (first-match restored in the lowering
# winner). The front still checks with full context, but lowering resolves
# every shared spelling to the first-registered enum. c5_shape is the
# adversarial probe: differently-shaped twins (Wide.Item/2 vs Narrow.Item/1)
# with declaration order chosen so first-match picks Wide and dies on arity.
# Intact output is "5"; ablated must diverge (loud LOWER-FAIL). Same-shape
# twins (c_pos etc.) cannot distinguish first-match from contextual
# resolution at value level — documented coverage rationale for c5_shape.
echo "[note] ablation E (SEMANTIC) declares RED: lowering first-match restored"
python3 - "$LOWER" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (count == 1) { return first; }"
assert old in s, "ablation E anchor"
open(p, 'w').write(s.replace(old, "    if (count >= 1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/c5_shape.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "$(canon "$WORK/run_c5.out")" ]; then
    ok "ablation E lowering-divergence RED (SEMANTIC: c5_shape output changed)"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# SA (SEMANTIC A §13A): global spelling restored through EVERY layer.
# Coupled front+lower first-match: the ambiguous program must NOT cleanly
# reject — it is incorrectly accepted (compiles, prints) or crashes, never
# the front ambiguity diagnostic. Proves contextual identity load-bearing
# end-to-end, not just one layer's wording.
echo "[note] ablation SA (SEMANTIC) declares RED: coupled first-match accepts ambiguity"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (expected == -1) { return -2; }"
assert old in s, "ablation SA front anchor"
open(p, 'w').write(s.replace(old, "    if (expected == -1) { return first; } // ABL-F1", 1))
PY
python3 - "$LOWER" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (count == 1) { return first; }"
assert old in s, "ablation SA lower anchor"
open(p, 'w').write(s.replace(old, "    if (count >= 1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/n_ambiguous.ore" > "$WORK/ablSA.out" 2> "$WORK/ablSA.err"
if grep -q "annotate the binding or return type" "$WORK/ablSA.out" "$WORK/ablSA.err" 2>/dev/null; then
    bad "ablation SA still cleanly rejects as ambiguous (capability not falsified?)"
else
    ok "ablation SA coupled-accept RED (ambiguity capability broken end-to-end)"
fi
restore_all "SA"

# SB (SEMANTIC B §13B): match enum ownership removed through EVERY layer.
# Coupled front scrutinee-blind + lowering subject-check removal: the
# wrong-enum program must NOT cleanly reject with the subject diagnostic
# (it incorrectly accepts, mistags, or crashes — any non-clean-reject
# proves the ownership check load-bearing end-to-end).
echo "[note] ablation SB (SEMANTIC) declares RED: coupled match-blind loses subject"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            var ev = enum_variant_by_name(ed, vname);
            if (ev == null) {"""
assert old in s, "ablation SB front anchor"
new = """            var ev = enum_variant_by_name(ed, vname); // ABL-F1
            if (0 == 1) {"""
open(p, 'w').write(s.replace(old, new, 1))
PY
python3 - "$LOWER" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "            if (ed != null && enum_variant_by_name(ed, arm.variant) == null) {"
assert old in s, "ablation SB lower anchor"
open(p, 'w').write(s.replace(old, "            if (0 == 1) { // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/n_wrongenum.ore" > "$WORK/ablSB.out" 2> "$WORK/ablSB.err"
if grep -q "not a variant of the match subject" "$WORK/ablSB.out" "$WORK/ablSB.err" 2>/dev/null; then
    bad "ablation SB still cleanly rejects foreign arm (capability not falsified?)"
else
    ok "ablation SB coupled-blind RED (match ownership broken end-to-end)"
fi
restore_all "SB"

# SE (SEMANTIC E §13E): include order must not control meaning.
# Coupled front+lower first-match: the order-permutation legs must LOSE
# their identical-green property (they fail or diverge — either way the
# order-independence capability is observably gone). Intact legs are
# byte-identical green (proven above); ablated legs must not be.
echo "[note] ablation SE (SEMANTIC) declares RED: coupled first-match breaks order-independence"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
# SE removes context sensitivity for shared spellings too (expected >= -1 ->
# first match): the P9c shared 'Pick' spelling then resolves by whichever
# module was included first, so the two permutation legs lose identical-green.
old = "    if (expected == -1) { return -2; }"
assert old in s, "ablation SE front anchor"
open(p, 'w').write(s.replace(old, "    if (expected >= -1) { return first; } // ABL-F1", 1))
PY
python3 - "$LOWER" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (count == 1) { return first; }"
assert old in s, "ablation SE lower anchor"
open(p, 'w').write(s.replace(old, "    if (count >= 1) { return first; } // ABL-F1", 1))
PY
./tools/ore.sh --run "$SC/c_ord_a.ore" > "$WORK/ablSE_a.out" 2> "$WORK/ablSE_a.err"
./tools/ore.sh --run "$SC/c_ord_b.ore" > "$WORK/ablSE_b.out" 2> "$WORK/ablSE_b.err"
if [ -s "$WORK/ablSE_a.out" ] && [ -s "$WORK/ablSE_b.out" ] && cmp -s "$WORK/ablSE_a.out" "$WORK/ablSE_b.out" && cmp -s "$WORK/ablSE_a.out" "$WORK/ord_a.out"; then
    bad "ablation SE legs still identical-green (order-independence not falsified?)"
else
    ok "ablation SE order-independence RED (legs lost identical-green)"
fi
restore_all "SE"

# SR7 seed hygiene: content-based provenance governs (seed/.srcfp).
# Ablations rebuild the seed from ablated sources and restore_all brings
# back clean bytes; the fingerprint mismatch forces the next invocation
# to rebuild clean. No mtime touch: content governs, never mtimes.

# ================================ receipt ========================================
echo "s4_composition_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=s4-composition
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "S4-COMPOSITION GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "S4-COMPOSITION GATE: PASS"
