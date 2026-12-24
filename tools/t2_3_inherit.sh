#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_3_inherit.sh — inherited-defect regression harness (principal-authorized
# S1-S4 repairs). Additive: modifies no closed gate. Each case asserts exact
# behavior; any mismatch FAILs loudly. No retries.
#
# Cases:
#   f64_exact / f32_exact : F-103 bit-exact float literals (independent
#                           Python oracle; power-of-two scaling is exact,
#                           float == is exact). Expect rc=0 + marker.
#   f109_float_param      : F-109 float callee prologue (already fixed at
#                           HEAD; locks the repair). Expect golden stdout.
#   lower_fail_stream     : F-205 LOWER-FAIL on stderr, stdout empty, rc!=0.
#   (au2/au3/char live in tests/t2_3_cert/, replayed by t2_2_gate.)
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/t2-3-inherit}"
mkdir -p "$WORK"
pass=0; fail=0

exact_run() { # file marker label
    if ./tools/ore.sh --run "tests/t2_3_inherit/$1" > "$WORK/$1.out" 2> "$WORK/$1.err"; then
        if grep -qx "$2" "$WORK/$1.out"; then
            echo "INHERIT-OK $3"; pass=$((pass+1));
        else
            echo "INHERIT-FAIL $3 (wrong output)"; fail=$((fail+1));
        fi
    else
        echo "INHERIT-FAIL $3 (rc!=0)"; fail=$((fail+1));
    fi
}

golden_run() { # file golden label
    if ./tools/ore.sh --run "tests/t2_3_inherit/$1" > "$WORK/$1.out" 2> "$WORK/$1.err"; then
        if cmp -s "$WORK/$1.out" "tests/t2_3_inherit/$2"; then
            echo "INHERIT-OK $3"; pass=$((pass+1));
        else
            echo "INHERIT-FAIL $3 (golden mismatch)"; fail=$((fail+1));
        fi
    else
        echo "INHERIT-FAIL $3 (rc!=0)"; fail=$((fail+1));
    fi
}

exact_run f64_exact.ore "777" "f64-literals-bit-exact"
exact_run f32_exact.ore "778" "f32-literals-bit-exact"
exact_run raw_io.ore "779" "raw-file-io-slice-u8"
exact_run defer_loop.ore "780" "loop-body-defers-per-iteration"
exact_run many_stmts.ore "1999000" "program-length-statement-chains"
exact_run map_drop_twice.ore "782" "explicit-drop-idempotent"
golden_run f109_float_param.ore f109_float_param.expected "f109-float-prologue"
golden_run f109b_f32_param.ore f109b_f32_param.expected "f109b-f32-prologue"

# F-205: must fail, LOWER-FAIL on stderr, stdout empty.
if ./tools/ore.sh --run tests/t2_3_inherit/lower_fail_stream.ore > "$WORK/lower.out" 2> "$WORK/lower.err"; then
    echo "INHERIT-FAIL lower-fail-stream (accepted)"; fail=$((fail+1));
elif [ -s "$WORK/lower.out" ]; then
    echo "INHERIT-FAIL lower-fail-stream (stdout not empty)"; fail=$((fail+1));
elif grep -q "LOWER-FAIL" "$WORK/lower.err"; then
    echo "INHERIT-OK lower-fail-stream"; pass=$((pass+1));
else
    echo "INHERIT-FAIL lower-fail-stream (no LOWER-FAIL on stderr)"; fail=$((fail+1));
fi

# F-1038: well-formed escapes agree native vs --check.
if ./tools/ore.sh --run tests/t2_3_inherit/escapes_agree.ore > "$WORK/esc_nat.out" 2> "$WORK/esc_nat.err" \
   && ./seed/obecir --check tests/t2_3_inherit/escapes_agree.ore > "$WORK/esc_chk.out" 2> "$WORK/esc_chk.err"; then
    if cmp -s "$WORK/esc_nat.out" "$WORK/esc_chk.out"; then
        echo "INHERIT-OK escapes-agree"; pass=$((pass+1));
    else
        echo "INHERIT-FAIL escapes-agree (tier divergence)"; fail=$((fail+1));
    fi
else
    echo "INHERIT-FAIL escapes-agree (rc!=0)"; fail=$((fail+1));
fi
# F-1038: ambiguous greedy hex escape fails loudly (stderr marker, rc!=0).
if ./tools/ore.sh --run tests/t2_3_inherit/escapes_ambiguous.ore > "$WORK/esc_amb.out" 2> "$WORK/esc_amb.err"; then
    echo "INHERIT-FAIL escapes-ambiguous (accepted)"; fail=$((fail+1));
elif grep -q "hex digits" "$WORK/esc_amb.err"; then
    echo "INHERIT-OK escapes-ambiguous"; pass=$((pass+1));
else
    echo "INHERIT-FAIL escapes-ambiguous (wrong diagnostic)"; fail=$((fail+1));
fi

echo "INHERIT pass=$pass fail=$fail"
[ "$fail" = "0" ]
