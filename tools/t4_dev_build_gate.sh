#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_build_gate.sh — DEV-01 build gate.
#
# Shell-rule section (using the native ORE build planner):
# missing spec/input/malformed rules fail loudly; content-keyed freshness
# (touch never rebuilds, content change rebuilds exactly once, second run
# is fresh); named targets select; outputs recorded with hashes.
# ORE-rule section (sovereign compile+obj+link chain through ore_build.sh
# ORE rules): attempt-or-fail. The stack's own guards (stale seed, loaded
# machine) adjudicate eligibility; DEFERRED-with-green is rejected, so this
# section is RED until the sovereign path actually executes.
# Exit 0 iff ALL executed checks pass. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-BUILD-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-BUILD-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-buildgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# Missing spec / missing input / malformed rule: all loud.
if sh "$TOOLS_ABS/ore_build.sh" --dir "$SCRATCH" --spec NopeBuild >/dev/null 2>"$SCRATCH/e1.err"; then
    fail "missing-spec-accepted"
else
    if grep -q "no spec" "$SCRATCH/e1.err"; then pass "missing-spec-loud"; else fail "missing-spec-reason"; head -2 "$SCRATCH/e1.err"; fi
fi
mkdir -p "$SCRATCH/w1"
printf 'out1 : missing.ore ; cp x y\n' > "$SCRATCH/w1/OreBuild"
if (cd "$SCRATCH/w1" && sh "$TOOLS_ABS/ore_build.sh" >/dev/null 2>"$SCRATCH/e2.err"); then
    fail "missing-input-accepted"
else
    if grep -q "missing input" "$SCRATCH/e2.err"; then pass "missing-input-loud"; else fail "missing-input-reason"; head -2 "$SCRATCH/e2.err"; fi
fi
mkdir -p "$SCRATCH/w2"
printf 'this line has no colon\n' > "$SCRATCH/w2/OreBuild"
if (cd "$SCRATCH/w2" && sh "$TOOLS_ABS/ore_build.sh" >/dev/null 2>"$SCRATCH/e3.err"); then
    fail "malformed-accepted"
else
    if grep -q "malformed rule" "$SCRATCH/e3.err"; then pass "malformed-loud"; else fail "malformed-reason"; head -2 "$SCRATCH/e3.err"; fi
fi
# Content-keyed freshness with shell commands (no ORE toolchain involved).
mkdir -p "$SCRATCH/w3"
printf 'hello\n' > "$SCRATCH/w3/in.txt"
printf 'copied.txt : in.txt ; cp "$IN" "$OUT"\n' > "$SCRATCH/w3/OreBuild"
(cd "$SCRATCH/w3" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b1.out" 2>&1) || { fail "first-build-rc"; head -3 "$SCRATCH/b1.out"; }
if [ "$(cat "$SCRATCH/w3/copied.txt")" = "hello" ] && grep -q "built=1" "$SCRATCH/b1.out"; then
    pass "first-build-built"
else
    fail "first-build-wrong"; head -3 "$SCRATCH/b1.out"
fi
# Second run: fresh (no rebuild).
(cd "$SCRATCH/w3" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b2.out" 2>&1) || fail "second-build-rc"
if grep -q "fresh=1 built=0" "$SCRATCH/b2.out"; then
    pass "second-run-fresh"
else
    fail "second-run-rebuilt"; head -3 "$SCRATCH/b2.out"
fi
# touch (mtime only): still fresh — no timestamps anywhere.
touch "$SCRATCH/w3/in.txt"
(cd "$SCRATCH/w3" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b3.out" 2>&1) || fail "touch-run-rc"
if grep -q "fresh=1 built=0" "$SCRATCH/b3.out"; then
    pass "touch-does-not-rebuild"
else
    fail "touch-rebuilt"; head -3 "$SCRATCH/b3.out"
fi
# Content change: rebuilds exactly once, output updated.
printf 'world\n' > "$SCRATCH/w3/in.txt"
(cd "$SCRATCH/w3" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b4.out" 2>&1) || fail "change-run-rc"
if [ "$(cat "$SCRATCH/w3/copied.txt")" = "world" ] && grep -q "fresh=0 built=1" "$SCRATCH/b4.out"; then
    pass "content-change-rebuilds-once"
else
    fail "content-change-wrong"; head -3 "$SCRATCH/b4.out"
fi
# Failing command: loud, records nothing (next run retries the build).
mkdir -p "$SCRATCH/w4"
printf 'data\n' > "$SCRATCH/w4/in.txt"
printf 'never.txt : in.txt ; false\n' > "$SCRATCH/w4/OreBuild"
if (cd "$SCRATCH/w4" && sh "$TOOLS_ABS/ore_build.sh" >/dev/null 2>"$SCRATCH/e4.err"); then
    fail "failing-command-accepted"
else
    if grep -q "command failed" "$SCRATCH/e4.err"; then pass "failing-command-loud"; else fail "failing-command-reason"; head -2 "$SCRATCH/e4.err"; fi
fi
if [ ! -f "$SCRATCH/w4/build/.oredeps" ] || ! grep -q "never.txt" "$SCRATCH/w4/build/.oredeps" 2>/dev/null; then
    pass "failed-build-records-nothing"
else
    fail "failed-build-recorded"
fi
# Named targets select; others untouched.
mkdir -p "$SCRATCH/w5"
printf 'a\n' > "$SCRATCH/w5/a.in"
printf 'b\n' > "$SCRATCH/w5/b.in"
printf 'a.out : a.in ; cp "$IN" "$OUT"\nb.out : b.in ; cp "$IN" "$OUT"\n' > "$SCRATCH/w5/OreBuild"
(cd "$SCRATCH/w5" && sh "$TOOLS_ABS/ore_build.sh" a.out >/dev/null 2>&1) || fail "target-rc"
if [ -f "$SCRATCH/w5/a.out" ] && [ ! -f "$SCRATCH/w5/b.out" ]; then
    pass "named-target-selects"
else
    fail "named-target-wrong"
fi

# A receipt binds rule and output, not just input bytes. A failed rule,
# including one that wrote an output before failing, must leave no receipt.
mkdir -p "$SCRATCH/receipt"
printf 'a\n' > "$SCRATCH/receipt/input"
printf 'out : input ; cp "$IN" "$OUT"\n' > "$SCRATCH/receipt/OreBuild"
receipt_build() { sh "$TOOLS_ABS/ore_build.sh" --dir "$SCRATCH/receipt"; }
if receipt_build >"$SCRATCH/receipt1.log" 2>&1; then
    printf 'not the product\n' > "$SCRATCH/receipt/out"
    if receipt_build >"$SCRATCH/receipt2.log" 2>&1 && cmp -s "$SCRATCH/receipt/input" "$SCRATCH/receipt/out"; then
        pass "changed-output-rebuilt"
    else fail "changed-output-certified"; fi
    printf 'out : input ; printf replacement > "$OUT"\n' > "$SCRATCH/receipt/OreBuild"
    if receipt_build >"$SCRATCH/receipt3.log" 2>&1 && [ "$(cat "$SCRATCH/receipt/out")" = replacement ]; then
        pass "changed-recipe-rebuilt"
    else fail "changed-recipe-ignored"; fi
    printf 'out : input ; printf unfinished > "$OUT"; false\n' > "$SCRATCH/receipt/OreBuild"
    if receipt_build >"$SCRATCH/receipt4.log" 2>&1 || grep -q 'out$' "$SCRATCH/receipt/build/.oredeps"; then
        fail "failed-recipe-left-receipt"
    else pass "failed-recipe-no-receipt"; fi
    printf 'out : absent ; printf not-run > "$OUT"\n' > "$SCRATCH/receipt/OreBuild"
    if receipt_build >"$SCRATCH/receipt5.log" 2>&1 || [ "$(cat "$SCRATCH/receipt/out")" != unfinished ]; then
        fail "missing-input-ran-command"
    else pass "missing-input-stops-before-command"; fi
else fail "receipt-fixture-build"; fi

# ORE-rule section (DEV-01 positive proof: real multi-unit project through
# the sovereign chain). Attempt-or-fail: a stale seed or loaded machine
# fails loudly via the stack's own guards; no DEFERRED green.
mkdir -p "$SCRATCH/b5"
printf 'fn answer() -> int {\n    return 42;\n}\n' > "$SCRATCH/b5/lib.ore"
printf '#include "lib.ore"\nfn main() -> int {\n    print(answer());\n    return 0;\n}\n' > "$SCRATCH/b5/main.ore"
printf 'prog : main.ore\n' > "$SCRATCH/b5/OreBuild"
if (cd "$SCRATCH/b5" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b5.out" 2>&1); then
    if [ -x "$SCRATCH/b5/prog" ] && [ "$("$SCRATCH/b5/prog")" = "42" ]; then
        pass "ore-rule-build-runs-42"
    else
        fail "ore-rule-wrong-output"; head -3 "$SCRATCH/b5.out"
    fi
else
    fail "ore-rule-build-rc"; head -5 "$SCRATCH/b5.out"
fi
# A changed, compiler-discovered dependency must reach the compiled executable.
printf 'fn answer() -> int {\n    return 43;\n}\n' > "$SCRATCH/b5/lib.ore"
if (cd "$SCRATCH/b5" && sh "$TOOLS_ABS/ore_build.sh" >"$SCRATCH/b5b.out" 2>&1) && grep -q 'built=1' "$SCRATCH/b5b.out" && [ "$("$SCRATCH/b5/prog")" = "43" ]; then
    pass "ore-rule-content-change-rebuilds"
else
    fail "ore-rule-rebuild-rc"; head -5 "$SCRATCH/b5b.out"
fi
echo "T4-BUILDDRV: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
