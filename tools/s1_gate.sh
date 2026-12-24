#!/bin/bash
# s1_gate.sh — S1 numeric/layout/ABI/FP corpus as a current proof owner.
#
# S1 closed at 1147703 (36 .ore cases in tests/cases/s1/). The corpus fell
# out of canonical invocation (test.sh globs only tests/cases/*.ore). This
# gate runs all 36 through CURRENT production paths (seed/obecir, ORE-owned).
#
# Manifest (explicit, not a bare glob):
#   RUN (31): compile via reg backend, --run must exit 0. The programs are
#     self-checking (boundary values, ABI sums, layout asserts, verifier
#     probes that print "correctly rejected" and return 0).
#   REJECT (5): current production must refuse to compile, with the
#     recorded diagnostic marker (proves the rejection is the intended
#     semantic check, not an accidental break).
#
# Width fixtures use explicit conversions. Mixed arithmetic permits
# int/i64 widening to float, but narrow integers need an explicit cast.
# - S1.3 layout: front checker owns the field_offset builtin alongside the
#   lowerer (consolidation repair); the 4 struct files prove it.
# - S1.2 verifier probes: IFn 15th field (S3-A declId) + array.ore include
#   migrated; probes reject with genuine VERIFY-FAIL width messages.
# - s0_float_literal skip token removed: no such file; S1 float corpus is
#   the semantic successor of the retired S0 float rejection.
#
# Usage: tools/s1_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
WORK="${1:-build/sov-s1}"
mkdir -p "$WORK" || exit 1
HEAD=$(git rev-parse HEAD 2>/dev/null || echo unknown)

RUN_CASES="s1_abi_args s1_abi_narrow_store s1_abi_spill s1_abi_sxtw s1_abi_u32_load s1_abi_uxtw s1_as_casts s1_f32_literals s1_f64_literals s1_float_abi s1_float_all_literals s1_float_arith s1_float_cmp s1_float_constfold s1_float_conv s1_float_loadstore s1_float_nan s1_float_spill s1_layout_model s1_mixed_width_pos s1_struct_AB s1_struct_nested s1_struct_tailpad s1_struct_u8 s1_u32_mmio s1_verify_const_mismatch s1_verify_ext_invalid s1_verify_trunc_invalid s1_verify_width_bin s1_widths_boundaries s1_widths_optimizer"
# name:marker pairs; rejection must carry the recorded diagnostic.
REJECT_CASES="s1_hex_empty:empty&hex&literal s1_hex_overflow:integer&literal&out&of&range s1_int_overflow:integer&literal&out&of&range s1_mixed_width_neg:width&mismatch s1_u32_mismatch:binop&width&mismatch"
REJECT_NAMES="s1_hex_empty s1_hex_overflow s1_int_overflow s1_mixed_width_neg s1_u32_mismatch"

pass=0; fail=0
for n in $RUN_CASES; do
    if "$ORE" --run "tests/cases/s1/$n.ore" > "$WORK/$n.out" 2> "$WORK/$n.err"; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S1-FAIL run: $n"
        head -3 "$WORK/$n.err"
    fi
done
for spec in $REJECT_CASES; do
    n="${spec%%:*}"; markers="${spec#*:}"
    # documented-invalid: must be rejected by BOTH the stack and the
    # (verifier-running) reg path — mirrors the tests/errors gate logic.
    if "$ORE" --stack "tests/cases/s1/$n.ore" "$WORK/$n.st.s" >/dev/null 2>&1 \
        || "$ORE" --noopt "tests/cases/s1/$n.ore" "$WORK/$n.s" >/dev/null 2>&1; then
        fail=$((fail+1))
        echo "S1-FAIL reject-accepted: $n (documented-invalid program accepted)"
        continue
    fi
    "$ORE" --noopt "tests/cases/s1/$n.ore" "$WORK/$n.s" > "$WORK/$n.err" 2>&1 < /dev/null || true
    ok=1
    rest="$markers"
    while [ -n "$rest" ]; do
        m="${rest%%&*}"
        grep -q "$m" "$WORK/$n.err" || ok=0
        [ "$rest" = "$m" ] && break
        rest="${rest#*&}"
    done
    if [ "$ok" = 1 ]; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S1-FAIL reject-reason: $n (rejected without '$markers')"
        head -3 "$WORK/$n.err"
    fi
done

# manifest self-check: every s1 .ore file must be owned above (no silent drop/add).
have=$(ls tests/cases/s1/*.ore | wc -l | tr -d ' ')
listed=$(( $(echo "$RUN_CASES" | wc -w | tr -d ' ') + $(echo "$REJECT_NAMES" | wc -w | tr -d ' ') ))
if [ "$have" != "$listed" ]; then
    echo "S1-FAIL manifest drift: disk=$have listed=$listed"
    fail=$((fail+1))
fi

{
    echo "gate=s1"
    echo "status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)"
    echo "head=$HEAD"
    echo "positives=31"
    echo "negatives=5"
    echo "pass=$pass"
    echo "fail=$fail"
} > "$WORK/receipt.txt"
cat "$WORK/receipt.txt"
[ "$fail" -eq 0 ]
