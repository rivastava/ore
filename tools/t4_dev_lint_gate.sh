#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_lint_gate.sh — DEV-06 linter gate.
#
# Proves: fixture positives flag with exact codes (S1 eager-guard, N1/N2/N3),
# fixture negatives stay clean, output is deterministic (byte-identical
# across runs), and lint is read-only (stdlib bytes identical before/after —
# lint must not alter compile semantics, trivially by never writing).
# The native linter is materialized on first use. Exit 0 iff ALL pass.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-LINT-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-LINT-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-lintgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
shasum -a 256 stdlib/*.ore > "$SCRATCH/before" || exit 1

# Positive fixtures: each must flag with its exact code.
printf 'fn main() -> int {\n    var a = new Arr(3);\n    if (a[0] == 1 && a[1] == 2) {\n        return 1;\n    }\n    return 0;\n}\n' > "$SCRATCH/pos_s1.ore"
if tools/ore_lint.sh "$SCRATCH/pos_s1.ore" > "$SCRATCH/pos_s1.out" 2>&1; then
    fail "pos-s1-accepted"
else
    if grep -q ": S1 " "$SCRATCH/pos_s1.out"; then pass "pos-s1-flagged"; else fail "pos-s1-wrong-code"; cat "$SCRATCH/pos_s1.out"; fi
fi
printf 'fn f(a: int || b: int) -> int {\n    return a;\n}\n' > "$SCRATCH/pos_s1b.ore"
if tools/ore_lint.sh "$SCRATCH/pos_s1b.ore" > "$SCRATCH/pos_s1b.out" 2>&1; then
    pass "pos-s1b-clean (no index, no flag)"
else
    if grep -q ": S1 " "$SCRATCH/pos_s1b.out"; then fail "pos-s1b-false-positive"; else pass "pos-s1b-clean (only other codes)"; fi
fi
printf 'fn main() -> int {\n    print(1);   \n\tprint(2);\n    return 0;\n}\n' > "$SCRATCH/pos_n.ore"
if tools/ore_lint.sh "$SCRATCH/pos_n.ore" > "$SCRATCH/pos_n.out" 2>&1; then
    fail "pos-n-accepted"
else
    n1=0; n2=0
    grep -q ": N1 " "$SCRATCH/pos_n.out" && n1=1
    grep -q ": N2 " "$SCRATCH/pos_n.out" && n2=1
    if [ "$n1" = "1" ] && [ "$n2" = "1" ]; then pass "pos-n1-n2-flagged"; else fail "pos-n-wrong-codes"; cat "$SCRATCH/pos_n.out"; fi
fi
printf 'fn main() -> int {\n    return 0;\n}' > "$SCRATCH/pos_n3.ore"
if tools/ore_lint.sh "$SCRATCH/pos_n3.ore" > "$SCRATCH/pos_n3.out" 2>&1; then
    fail "pos-n3-accepted"
else
    if grep -q ": N3 " "$SCRATCH/pos_n3.out"; then pass "pos-n3-flagged"; else fail "pos-n3-wrong-code"; cat "$SCRATCH/pos_n3.out"; fi
fi
# Negative fixture: clean file exits 0 silently.
printf 'fn main() -> int {\n    print(6 * 7);\n    return 0;\n}\n' > "$SCRATCH/neg_clean.ore"
if tools/ore_lint.sh "$SCRATCH/neg_clean.ore" > "$SCRATCH/neg_clean.out" 2>&1; then
    if [ -s "$SCRATCH/neg_clean.out" ]; then fail "neg-clean-noisy"; else pass "neg-clean-silent-rc0"; fi
else
    fail "neg-clean-flagged"; cat "$SCRATCH/neg_clean.out"
fi
# Real negative: lint-clean stdlib file stays clean.
if tools/ore_lint.sh stdlib/array.ore > "$SCRATCH/array.out" 2>&1; then
    pass "neg-array-clean"
else
    fail "neg-array-flagged"; head -3 "$SCRATCH/array.out"
fi
# Determinism: identical bytes across runs (stdlib-wide).
tools/ore_lint.sh stdlib/*.ore > "$SCRATCH/run1.txt" 2>&1
rc1=$?
tools/ore_lint.sh stdlib/*.ore > "$SCRATCH/run2.txt" 2>&1
rc2=$?
if [ "$rc1" -le 1 ] && [ "$rc1" = "$rc2" ] && cmp -s "$SCRATCH/run1.txt" "$SCRATCH/run2.txt"; then
    pass "lint-deterministic ($(wc -l < "$SCRATCH/run1.txt") findings, stable)"
else
    fail "lint-nondeterministic"; diff "$SCRATCH/run1.txt" "$SCRATCH/run2.txt" | head -5
fi
# Read-only: stdlib bytes identical before/after the lint runs.
if shasum -a 256 stdlib/*.ore > "$SCRATCH/after" && cmp -s "$SCRATCH/before" "$SCRATCH/after"; then
    pass "lint-read-only (tree untouched)"
else
    fail "lint-mutated-tree"; diff "$SCRATCH/before" "$SCRATCH/after" | head -6
fi
# Tool errors are loud (rc 2), not silent pass.
if tools/ore_lint.sh /tmp/ore-lint-definitely-missing-$$.ore >/dev/null 2>&1; then
    fail "lint-missing-accepted"
else
    if [ "$?" = "2" ]; then pass "lint-missing-rc2"; else fail "lint-missing-wrong-rc"; fi
fi

echo "T4-LINT: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
