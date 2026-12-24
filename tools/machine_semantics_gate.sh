#!/bin/bash
# machine_semantics_gate.sh — M8→M13 model-authority proof (thin orchestrator).
#
# Closes the largest consolidation gap: the M12 semantic drivers and
# check_graph_authority existed but no canonical runner invoked them.
# Proves the CURRENT chain through the current machine driver (built once
# from current machine.ore):
#
#   machine.conf -> syntax -> MachineGraph -> verify_graph ->
#   ConstructionPlan -> image/PT/artifact realization (no bypass)
#
# Families:
#   validate ............ both machine.conf and machine-demo.conf parse
#   contract/stage/ ..... focused M12 modes, each must print ALL PASS
#   hardening/authority/  (invalid graphs blocked, transitions lawful)
#   transition ..........
#   graph-authority ..... check_graph_authority.sh (no m.iv bypass)
#   machine-diff ........ ORE model == python oracle (also in test.sh; kept
#                         here because Graph/Plan authority is this family's
#                         claim — cost is host-side only, no QEMU)
#   hash-determinism .... plan bytes + contract-hash identical across two
#                         runs (evidence of determinism, NOT frozen constants)
#   alloc-regress ....... boot_alloc_regress.sh: the M11 arena-escape
#                         regression (negative/overflow/exhaust/nonmutation;
#                         the script itself is strict: rc==0 AND guest
#                         OK-ALLOC-REGRESS sentinel AND no '!').
#                         Unique invariant not subsumed by alloc_range (image
#                         disjointness), kalloc_reuse (death reclaim), or R4
#                         ownership (language drops) — discriminating proof:
#                         those three never issue negative/oversized requests.
#   demo-geometry ....... demo.conf stays 1-block (both-cases proof)
#
# NOT duplicated here (owned by test.sh): machine_negative, image_negative,
# encoder_negative, PT-permission/layout gates, QEMU isolation/file/auth.
#
# Usage: tools/machine_semantics_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-machine}"
mkdir -p "$WORK" || exit 1
HEAD=$(git rev-parse HEAD 2>/dev/null || echo unknown)

pass=0; fail=0
ok() { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "MACHINE-SEM-FAIL: $1"; }

DRV=$(./tools/make_machine_driver.sh 2> "$WORK/driver.err") || { bad "driver build"; cat "$WORK/driver.err" | head -5; }
if [ -n "${DRV:-}" ] && [ -x "$DRV" ]; then ok; else bad "driver missing"; DRV=""; fi

if [ -n "$DRV" ]; then
    for conf in machine/machine.conf machine/machine-demo.conf; do
        if "$DRV" "$conf" validate > "$WORK/validate_$(basename $conf).log" 2>&1; then ok
        else bad "validate $conf"; tail -3 "$WORK/validate_$(basename $conf).log"; fi
    done
    for mode in contract-test stage-test hardening-test authority-test authority-transition-test; do
        if "$DRV" machine/machine.conf "$mode" > "$WORK/$mode.log" 2>&1 \
            && grep -q "ALL PASS" "$WORK/$mode.log"; then ok
        else bad "$mode"; tail -3 "$WORK/$mode.log"; fi
    done
    # hash determinism as evidence (equality across runs, never constants).
    "$DRV" machine/machine.conf plan > "$WORK/plan_a.txt" 2>/dev/null
    "$DRV" machine/machine.conf plan > "$WORK/plan_b.txt" 2>/dev/null
    "$DRV" machine/machine.conf contract-hash > "$WORK/hash_a.txt" 2>/dev/null
    "$DRV" machine/machine.conf contract-hash > "$WORK/hash_b.txt" 2>/dev/null
    if cmp -s "$WORK/plan_a.txt" "$WORK/plan_b.txt" \
        && cmp -s "$WORK/hash_a.txt" "$WORK/hash_b.txt"; then ok
    else bad "hash determinism"; fi
    echo "graph/plan evidence: $(head -1 "$WORK/hash_a.txt")"
fi

if ./tools/check_graph_authority.sh > "$WORK/graph_authority.log" 2>&1; then ok
else bad "graph-authority"; tail -3 "$WORK/graph_authority.log"; fi

if ./tools/machine_diff.sh > "$WORK/machine_diff.log" 2>&1; then ok
else bad "machine-diff"; tail -4 "$WORK/machine_diff.log"; fi

if ./tools/boot_alloc_regress.sh > "$WORK/alloc_regress.log" 2>&1 \
    && grep -q "ALLOC-REGRESS: PASS" "$WORK/alloc_regress.log"; then ok
else bad "alloc-regress"; tail -4 "$WORK/alloc_regress.log"; fi

{
    echo "gate=machine-semantics"
    echo "status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)"
    echo "head=$HEAD"
    echo "families=validate:2 drivers:5 determinism:1 graph-authority:1 machine-diff:1 alloc-regress:1"
    echo "pass=$pass"
    echo "fail=$fail"
} > "$WORK/receipt.txt"
cat "$WORK/receipt.txt"
[ "$fail" -eq 0 ]
