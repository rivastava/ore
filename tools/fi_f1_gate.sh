#!/bin/bash
# FI-F1 gate: canonical type identity conformance (FI-REQ-001..012)
# Usage: tools/fi_f1_gate.sh
#
# Matching discipline (FI-16, exact not substring):
# - run_test: RC must be 0 AND stdout must be byte-identical to the
#   expected file (empty for scale/existence checks). RC alone is NOT
#   sufficient: a test that prints nothing expected but emits text fails.
# - run_test_output: same as run_test (name retained for readability).
# - run_test_neg: RC must be nonzero AND the FIRST compiler diagnostic line
#   must equal the expected .diag file byte-for-byte (grep -xF whole-line
#   fixed-string). A different diagnostic with a shared substring fails.
# - Structural checks (symbol counts, byte comparisons) are exact by
#   construction (integer equality, cmp -s).
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
TOTAL=0
EXP="tests/expected"

run_test() {
    local name="$1"
    local file="$2"
    TOTAL=$((TOTAL + 1))
    if tools/ore.sh --run "$file" > /tmp/scratchpad/fi_f1_${name}.out 2> /tmp/scratchpad/fi_f1_${name}.err; then
        if cmp -s /tmp/scratchpad/fi_f1_${name}.out "$EXP/fi_f1_${name}.stdout"; then
            echo "PASS: $name"
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (stdout differs from $EXP/fi_f1_${name}.stdout)"
            diff /tmp/scratchpad/fi_f1_${name}.out "$EXP/fi_f1_${name}.stdout" | head -5
            FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $name (compile/run failed)"
        cat /tmp/scratchpad/fi_f1_${name}.err | head -5
        FAIL=$((FAIL + 1))
    fi
}

run_test_output() {
    run_test "$1" "$2"
}

run_test_neg() {
    local name="$1"
    local file="$2"
    TOTAL=$((TOTAL + 1))
    if tools/ore.sh --run "$file" > /tmp/scratchpad/fi_f1_${name}.out 2> /tmp/scratchpad/fi_f1_${name}.err; then
        echo "FAIL: $name (expected rejection, but passed)"
        FAIL=$((FAIL + 1))
    else
        local first=""
        first=$(grep -v "^ore.sh:" /tmp/scratchpad/fi_f1_${name}.err | head -1)
        local want=""
        want=$(head -1 "$EXP/fi_f1_${name}.diag")
        if [ "$first" = "$want" ]; then
            echo "PASS: $name"
            PASS=$((PASS + 1))
        else
            echo "FAIL: $name (diagnostic mismatch)"
            echo "  want: $want"
            echo "  got:  $first"
            FAIL=$((FAIL + 1))
        fi
    fi
}

echo "=== FI-F1 Gate (exact-match) ==="
echo "Source: $(git rev-parse HEAD)"
echo "Seed: $(shasum -a 256 seed/obecir | awk '{print $1}')"
echo ""

echo "--- A: Declaration scalability (RC=0, empty stdout) ---"
run_test "256_structs" "tests/fi_f1_typeid/fi_f1_256_structs.ore"
run_test "256_enums" "tests/fi_f1_typeid/fi_f1_256_enums.ore"
run_test "mixed" "tests/fi_f1_typeid/fi_f1_mixed.ore"

echo "--- B: Collision negatives (RC!=0, exact diagnostic) ---"
run_test_neg "wrong_enum" "tests/fi_f1_typeid/fi_f1_wrong_enum.ore"
run_test_neg "ambiguous" "tests/fi_f1_typeid/fi_f1_ambiguous.ore"
run_test "void_enums" "tests/fi_f1_typeid/fi_f1_void_enums.ore"
run_test_neg "unknown_type" "tests/fi_f1_typeid/fi_f1_unknown_type.ore"

echo "--- C: Layout (exact stdout) ---"
run_test_output "layout" "tests/fi_f1_typeid/fi_f1_layout.ore"
run_test_output "enum_payload" "tests/fi_f1_typeid/fi_f1_enum_payload.ore"
run_test_output "generic_enum" "tests/fi_f1_typeid/fi_f1_generic_enum.ore"

echo "--- D: Ownership/copyability (roundtrip exits 49) ---"
TOTAL=$((TOTAL + 1))
tools/ore.sh --run "tests/fi_f1_typeid/roundtrip.ore" > /tmp/scratchpad/fi_f1_roundtrip.out 2> /tmp/scratchpad/fi_f1_roundtrip.err
if [ $? -eq 49 ]; then
    echo "PASS: roundtrip"
    PASS=$((PASS + 1))
else
    echo "FAIL: roundtrip (want exit 49)"
    cat /tmp/scratchpad/fi_f1_roundtrip.err | head -5
    FAIL=$((FAIL + 1))
fi

echo "--- E: 1024 specializations (exact stdout) ---"
run_test_output "1024_structs" "tests/fi_f1_typeid/fi_f1_1024_structs.ore"

echo "--- F: Determinism (byte-identical) ---"
TOTAL=$((TOTAL + 1))
tools/ore.sh --asm "tests/fi_f1_typeid/roundtrip.ore" > /tmp/scratchpad/fi_f1_det1.s 2>/dev/null
tools/ore.sh --asm "tests/fi_f1_typeid/roundtrip.ore" > /tmp/scratchpad/fi_f1_det2.s 2>/dev/null
if cmp -s /tmp/scratchpad/fi_f1_det1.s /tmp/scratchpad/fi_f1_det2.s; then
    echo "PASS: determinism"
    PASS=$((PASS + 1))
else
    echo "FAIL: determinism (repeated compilation differs)"
    FAIL=$((FAIL + 1))
fi

echo "--- G: Ablations (behavioral, exact diagnostic) ---"
run_test_neg "ablation_no_annot" "tests/fi_f1_typeid/fi_f1_ambiguous.ore"
run_test_neg "ablation_wrong_enum" "tests/fi_f1_typeid/fi_f1_wrong_enum.ore"

echo "--- H: Callable/array regression (exact stdout) ---"
run_test_output "callable" "tests/fi_f1_typeid/fi_f1_callable.ore"
run_test_output "array" "tests/fi_f1_typeid/fi_f1_array.ore"

echo "--- I: Generic specialization identity (FI-REQ-004) ---"
run_test_output "1024_generics" "tests/fi_f1_typeid/fi_f1_1024_generics.ore"
run_test_neg "generic_mismatch" "tests/fi_f1_typeid/fi_f1_generic_mismatch.ore"
run_test_output "generic_fn8" "tests/fi_f1_typeid/fi_f1_generic_fn8.ore"
TOTAL=$((TOTAL + 1))
tools/ore.sh --asm "tests/fi_f1_typeid/fi_f1_generic_fn8.ore" > /tmp/scratchpad/fi_f1_fn8.s 2>/dev/null
nspec=$(grep -o '_pick__[A-Za-z_0-9]*' /tmp/scratchpad/fi_f1_fn8.s | sort -u | wc -l | tr -d ' ')
if [ "$nspec" = "8" ]; then
    echo "PASS: generic_fn8_symbols (8 distinct monomorphizations)"
    PASS=$((PASS + 1))
else
    echo "FAIL: generic_fn8_symbols (want 8 distinct _pick__ symbols, got $nspec)"
    FAIL=$((FAIL + 1))
fi

echo "--- J: Module order independence (FI-REQ-005) ---"
run_test_output "modorder_ab" "tests/fi_f1_typeid/fi_f1_modorder_ab.ore"
run_test_output "modorder_ba" "tests/fi_f1_typeid/fi_f1_modorder_ba.ore"
TOTAL=$((TOTAL + 1))
tools/ore.sh --asm "tests/fi_f1_typeid/fi_f1_modorder_ab.ore" > /tmp/scratchpad/fi_f1_mod_ab.s 2>/dev/null
tools/ore.sh --asm "tests/fi_f1_typeid/fi_f1_modorder_ba.ore" > /tmp/scratchpad/fi_f1_mod_ba.s 2>/dev/null
if cmp -s /tmp/scratchpad/fi_f1_mod_ab.s /tmp/scratchpad/fi_f1_mod_ba.s; then
    echo "PASS: modorder_identical_asm"
    PASS=$((PASS + 1))
else
    echo "FAIL: modorder_identical_asm (reordered imports changed assembly)"
    FAIL=$((FAIL + 1))
fi

echo ""
echo "=== Results: $PASS/$TOTAL PASS, $FAIL FAIL ==="
if [ $FAIL -gt 0 ]; then exit 1; fi
exit 0
