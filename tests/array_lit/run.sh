#!/bin/bash
# Focused array-literal suite for the self-hosted ORE compiler.
# Positive programs must match .expected under --run and --noopt --run.
# Runtime out-of-range cases must print the prior output, emit the bounds
# trap message, and exit 134 (the bounds_trap status). Negative programs
# must fail compilation in both modes with the expected diagnostic substring.
set -u
cd "$(dirname "$0")/../.." || exit 1
ORE=./tools/ore.sh
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-arraylit.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
pass=0
fail=0

run_positive() {
    local n="$1" mode rc
    for mode in opt noopt; do
        if [ "$mode" = noopt ]; then
            "$ORE" --noopt --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        else
            "$ORE" --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        fi
        rc=$?
        if [ $rc -eq 0 ] && diff -q "$SCRATCH/$n.$mode.out" "tests/array_lit/$n.expected" >/dev/null 2>&1; then
            pass=$((pass+1))
        else
            fail=$((fail+1))
            echo "FAIL positive $n ($mode rc=$rc)"
            diff "tests/array_lit/$n.expected" "$SCRATCH/$n.$mode.out" | head -10
            head -5 "$SCRATCH/$n.$mode.err"
        fi
    done
}

run_trap() {
    local n="$1" mode rc
    for mode in opt noopt; do
        if [ "$mode" = noopt ]; then
            "$ORE" --noopt --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        else
            "$ORE" --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        fi
        rc=$?
        if [ $rc -eq 134 ] && diff -q "$SCRATCH/$n.$mode.out" "tests/array_lit/$n.expected" >/dev/null 2>&1; then
            pass=$((pass+1))
        else
            fail=$((fail+1))
            echo "FAIL trap $n ($mode rc=$rc, want 134)"
            diff "tests/array_lit/$n.expected" "$SCRATCH/$n.$mode.out" | head -10
            head -5 "$SCRATCH/$n.$mode.err"
        fi
    done
}

run_negative() {
    local n="$1" pattern="$2" mode rc
    for mode in opt noopt; do
        if [ "$mode" = noopt ]; then
            "$ORE" --noopt --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        else
            "$ORE" --run "tests/array_lit/$n.ore" >"$SCRATCH/$n.$mode.out" 2>"$SCRATCH/$n.$mode.err"
        fi
        rc=$?
        if [ $rc -ne 0 ] && grep -Fq "$pattern" "$SCRATCH/$n.$mode.err"; then
            pass=$((pass+1))
        else
            fail=$((fail+1))
            echo "FAIL negative $n ($mode rc=$rc, want nonzero + '$pattern')"
            head -6 "$SCRATCH/$n.$mode.err"
        fi
    done
}

for n in pos_basic pos_eval_order pos_types; do run_positive "$n"; done
for n in trap_oob_read trap_oob_write trap_neg_index trap_alias_oob trap_direct_oob trap_struct_oob; do run_trap "$n"; done
run_negative neg_empty 'array literal must have at least one element'
run_negative neg_mixed 'array literal elements must have the same type'
run_negative neg_int_float 'array literal elements must have the same type'
run_negative neg_index_type 'array index must be int'
run_negative neg_store_type 'assigning str into an indexed value of type int'
run_negative neg_untracked_param 'FI-REQ-022-B: unchecked thin-pointer index'
run_negative neg_newarr_alias_untracked "FI-REQ-022-B: unchecked thin-pointer index of 'p'"
run_negative neg_fixed_array_annot 'fixed-size array [N]T'
run_negative neg_nested 'raw untyped pointers'
run_negative neg_typed_ptr_elem 'raw untyped pointers'

echo "array_lit: $pass passed, $fail failed"
[ $fail -eq 0 ]
