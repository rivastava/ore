#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_profile_gate.sh — DEV-09 profile gate.
#
# Proves: capture is deterministic (byte-identical across runs); check
# accepts fresh captures; tampered counters, stale seed provenance, foreign
# headers/lines, and missing files are all rejected loudly. Seed
# compile-only: safe under load. Exit 0 iff ALL pass.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-PROFILE-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-PROFILE-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-profilegate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

printf 'fn fib(n: int) -> int {\n    if (n < 2) {\n        return n;\n    }\n    return fib(n - 1) + fib(n - 2);\n}\nfn main() -> int {\n    print(fib(10));\n    return 0;\n}\n' > "$SCRATCH/fib.ore"
sh "$TOOLS_ABS/ore_profile.sh" capture "$SCRATCH/fib.ore" "$SCRATCH/a.prof" >/dev/null 2>"$SCRATCH/cap.err" || { fail "capture-rc"; head -3 "$SCRATCH/cap.err"; }
sh "$TOOLS_ABS/ore_profile.sh" capture "$SCRATCH/fib.ore" "$SCRATCH/b.prof" >/dev/null 2>&1 || fail "capture2-rc"
if cmp -s "$SCRATCH/a.prof" "$SCRATCH/b.prof"; then
    pass "capture-deterministic"
else
    fail "capture-nondeterministic"
fi
if grep -q "^PERF" "$SCRATCH/a.prof" && grep -q "^seed source=" "$SCRATCH/a.prof"; then
    pass "capture-shape (PERF + provenance)"
else
    fail "capture-shape"; head -5 "$SCRATCH/a.prof"
fi
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/a.prof" >/dev/null 2>&1; then
    pass "check-fresh-green"
else
    fail "check-fresh-red"
fi
# Tamper a counter -> RED on recompute (integrity, not just format).
cp "$SCRATCH/a.prof" "$SCRATCH/t.prof"
python3 - "$SCRATCH/t.prof" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = "\n licm=\n2\n"
assert s.count(old) == 1, "tamper anchor drifted"
open(p, "w").write(s.replace(old, "\n licm=\n99999\n"))
PYEOF
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/t.prof" "$SCRATCH/fib.ore" >"$SCRATCH/t.out" 2>"$SCRATCH/t.err"; then
    fail "tamper-accepted"
else
    if grep -q "COUNTERS-DIVERGED" "$SCRATCH/t.err"; then pass "tamper-loud"; else fail "tamper-wrong-reason"; cat "$SCRATCH/t.err"; fi
fi
# Untampered recompute verifies identical (value integrity green path).
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/a.prof" "$SCRATCH/fib.ore" >/dev/null 2>&1; then
    pass "recompute-identical-green"
else
    fail "recompute-identical-red"
fi
# Stale seed provenance -> RED naming STALE.
cp "$SCRATCH/a.prof" "$SCRATCH/s.prof"
python3 - "$SCRATCH/s.prof" <<'PYEOF'
import sys
p = sys.argv[1]
ls = open(p).read().split("\n")
for i, ln in enumerate(ls):
    if ln.startswith("seed source="):
        ls[i] = "seed source=0000000000000000000000000000000000000000000000000000000000000000 seed=1111111111111111111111111111111111111111111111111111111111111111"
open(p, "w").write("\n".join(ls))
PYEOF
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/s.prof" >"$SCRATCH/s.out" 2>"$SCRATCH/s.err"; then
    fail "stale-accepted"
else
    if grep -q "STALE" "$SCRATCH/s.err"; then pass "stale-loud"; else fail "stale-wrong-reason"; cat "$SCRATCH/s.err"; fi
fi
# Foreign header/lines -> RED.
printf 'junk\n' > "$SCRATCH/f.prof"
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/f.prof" >/dev/null 2>&1; then
    fail "foreign-accepted"
else
    pass "foreign-loud"
fi
cp "$SCRATCH/a.prof" "$SCRATCH/f2.prof"
printf 'INJECTED=1\n' >> "$SCRATCH/f2.prof"
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/f2.prof" >/dev/null 2>&1; then
    fail "foreign-line-accepted"
else
    pass "foreign-line-loud"
fi
# Missing file -> rc 2 loud.
if sh "$TOOLS_ABS/ore_profile.sh" check "$SCRATCH/nope.prof" >/dev/null 2>&1; then
    fail "missing-accepted"
else
    if [ "$?" = "2" ]; then pass "missing-rc2"; else fail "missing-wrong-rc"; fi
fi

echo "T4-PROFILE: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
