#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_test_gate.sh — DEV-02 run + DEV-03 test gates.
#
# Fast section (always runs, NEVER invokes the toolchain, so it can never
# stampede a seed rebuild): missing/empty dirs fail loudly; tests without
# .expected are ERRORS before any execution; --only selection and discovery
# order are proven on an all-error corpus (every test ERRORs pre-run, so
# zero compiles happen by construction).
# Exec section (sovereign --run over a hand-verified fixture corpus)
# runs unconditionally (attempt, do not defer on
# forecast). A stale seed triggers the supervised sovereign rebuild
# inside ore.sh; failures surface loudly below as RED, never skipped.
# Exit 0 iff ALL executed checks pass. No retries. Runs are sequential.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-TEST-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-TEST-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-testgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# Freshness oracle (mirrors ore.sh seed_stale): exec needs a fresh seed.
seed_fresh() {
    [ -f seed/obecir ] && [ -f seed/.srcfp ] || return 1
    ws=$(grep '^source=' seed/.srcfp 2>/dev/null | cut -d= -f2)
    ss=$(grep '^seed=' seed/.srcfp 2>/dev/null | cut -d= -f2)
    [ -n "$ws" ] && [ -n "$ss" ] || return 1
    live_src=$(./tools/seed_fingerprint.sh) || return 1
    live_bin=$(shasum -a 256 seed/obecir 2>/dev/null | awk '{print $1}')
    [ "$live_src" = "$ws" ] && [ "$live_bin" = "$ss" ]
}

if sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/nope" >/dev/null 2>"$SCRATCH/e1.err"; then
    fail "missing-dir-accepted"
else
    if grep -q "not a directory" "$SCRATCH/e1.err"; then pass "missing-dir-loud"; else fail "missing-dir-reason"; head -2 "$SCRATCH/e1.err"; fi
fi
mkdir -p "$SCRATCH/empty"
if sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/empty" >/dev/null 2>"$SCRATCH/e2.err"; then
    fail "empty-accepted"
else
    if grep -q "no .ore files" "$SCRATCH/e2.err"; then pass "empty-loud"; else fail "empty-reason"; head -2 "$SCRATCH/e2.err"; fi
fi
# All-error corpus: no .expected anywhere, so every test ERRORs pre-run and
# the toolchain is never invoked (nothing here can rebuild or hang).
mkdir -p "$SCRATCH/errcorp"
printf 'fn main() -> int {\n    print(3);\n    return 0;\n}\n' > "$SCRATCH/errcorp/c.ore"
printf 'fn main() -> int {\n    print(1);\n    return 0;\n}\n' > "$SCRATCH/errcorp/a.ore"
printf 'fn main() -> int {\n    print(2);\n    return 0;\n}\n' > "$SCRATCH/errcorp/b.ore"
if sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/errcorp" >"$SCRATCH/err.out" 2>&1; then
    fail "all-error-accepted"
else
    if grep -q "TEST-ERROR a" "$SCRATCH/err.out" && grep -q "TEST-ERROR b" "$SCRATCH/err.out" && grep -q "TEST-ERROR c" "$SCRATCH/err.out"; then
        pass "all-error-listed (pre-run, zero toolchain invocations)"
    else
        fail "all-error-shape"; head -5 "$SCRATCH/err.out"
    fi
fi
# Discovery order is sorted (a, b, c) and deterministic across runs.
ord1=$(grep "^TEST-ERROR" "$SCRATCH/err.out" | awk '{print $2}' | tr '\n' ' ')
sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/errcorp" 2>&1 | grep "^TEST-ERROR" | awk '{print $2}' | tr '\n' ' ' > "$SCRATCH/ord2.txt"
ord2=$(cat "$SCRATCH/ord2.txt")
if [ "$ord1" = "a b c " ] && [ "$ord1" = "$ord2" ]; then
    pass "discovery-sorted-deterministic"
else
    fail "discovery-order"; echo "run1=[$ord1] run2=[$ord2]"
fi
# --only selects on the error corpus (no execution possible by construction).
sh "$TOOLS_ABS/ore_test.sh" --only b "$SCRATCH/errcorp" >"$SCRATCH/only.out" 2>&1
if grep -q "TEST-ERROR b" "$SCRATCH/only.out" && ! grep -q "TEST-ERROR a" "$SCRATCH/only.out" && ! grep -q "TEST-ERROR c" "$SCRATCH/only.out"; then
    pass "only-selects-subset"
else
    fail "only-wrong-selection"; head -4 "$SCRATCH/only.out"
fi

# Exec section runs unconditionally (attempt, do not
# defer on forecast). A stale seed triggers the supervised sovereign
# rebuild inside ore.sh; failures surface loudly below as RED, never
# skipped.
mkdir -p "$SCRATCH/corp"
printf 'fn main() -> int {\n    print(6 * 7);\n    return 0;\n}\n' > "$SCRATCH/corp/arith.ore"
printf '42\n' > "$SCRATCH/corp/arith.expected"
printf 'fn main() -> int {\n    print(1);\n    return 0;\n}\n' > "$SCRATCH/corp/one.ore"
printf '1\n' > "$SCRATCH/corp/one.expected"
if sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/corp" >"$SCRATCH/exec.out" 2>&1; then
    if grep -q "TEST-PASS arith" "$SCRATCH/exec.out" && grep -q "TEST-PASS one" "$SCRATCH/exec.out" && grep -q "pass=2 fail=0 error=0" "$SCRATCH/exec.out"; then
        pass "exec-corpus-42-and-1 (sovereign --run, real pass)"
    else
        fail "exec-wrong-summary"; head -5 "$SCRATCH/exec.out"
    fi
else
    fail "exec-corpus-red"; head -8 "$SCRATCH/exec.out"
fi
# Failure propagation: wrong expectation fails, exit nonzero (no retry).
printf '43\n' > "$SCRATCH/corp/arith.expected"
if sh "$TOOLS_ABS/ore_test.sh" "$SCRATCH/corp" >"$SCRATCH/neg.out" 2>&1; then
    fail "mismatch-accepted"
else
    if grep -q "TEST-FAIL arith" "$SCRATCH/neg.out"; then pass "mismatch-nonzero-loud"; else fail "mismatch-reason"; head -4 "$SCRATCH/neg.out"; fi
fi

echo "T4-TEST: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
