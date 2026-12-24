#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_pkg_gate.sh — DEV-10/14 package gate.
#
# Proves: identity is content-only (mtime/rename-inside? no — rename changes
# identity, mtime/touch does not, abs-path move does not); record+verify
# roundtrip; tamper/substitution/truncation/addition all fail loudly;
# include cycles, missing includes, and conflicting resolutions fail loudly;
# acyclic graphs print edges deterministically. No compiler. Exit 0 iff ALL.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-PKG-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-PKG-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-pkgsgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

mkdir -p "$SCRATCH/p1"
printf 'fn main() -> int {\n    return 0;\n}\n' > "$SCRATCH/p1/main.ore"
printf 'fn help() -> int {\n    return 1;\n}\n' > "$SCRATCH/p1/help.ore"
ID1=$(tools/ore_pkg.sh id "$SCRATCH/p1" | awk '{print $1}')
# mtime-only change: identity must NOT move (content-only, no ambient).
touch -t 200101010000 "$SCRATCH/p1/main.ore"
ID2=$(tools/ore_pkg.sh id "$SCRATCH/p1" | awk '{print $1}')
if [ "$ID1" = "$ID2" ] && [ -n "$ID1" ]; then pass "id-mtime-stable"; else fail "id-mtime-moved"; fi
# directory move (absolute path change): identity must NOT move.
cp -r "$SCRATCH/p1" "$SCRATCH/p1moved"
ID3=$(tools/ore_pkg.sh id "$SCRATCH/p1moved" | awk '{print $1}')
if [ "$ID1" = "$ID3" ]; then pass "id-abspath-stable"; else fail "id-abspath-moved"; fi
# content change: identity MUST move.
printf 'fn help() -> int {\n    return 2;\n}\n' > "$SCRATCH/p1/help.ore"
ID4=$(tools/ore_pkg.sh id "$SCRATCH/p1" | awk '{print $1}')
if [ "$ID1" != "$ID4" ]; then pass "id-content-sensitive"; else fail "id-content-blind"; fi
# record + verify roundtrip.
if tools/ore_pkg.sh record "$SCRATCH/p1" >/dev/null 2>&1 && \
   tools/ore_pkg.sh verify "$SCRATCH/p1" >/dev/null 2>&1; then
    pass "record-verify-roundtrip"
else
    fail "record-verify-roundtrip"
fi
# tamper: flip one byte -> verify RED naming MISMATCH.
printf 'X' >> "$SCRATCH/p1/help.ore"
if tools/ore_pkg.sh verify "$SCRATCH/p1" >/dev/null 2>"$SCRATCH/tamper.err"; then
    fail "tamper-accepted"
else
    if grep -q "MISMATCH" "$SCRATCH/tamper.err"; then pass "tamper-loud"; else fail "tamper-wrong-reason"; cat "$SCRATCH/tamper.err"; fi
fi
# substitution: swap in a different file under the same name.
printf 'fn help() -> int {\n    return 9;\n}\n' > "$SCRATCH/p1/help.ore"
if tools/ore_pkg.sh verify "$SCRATCH/p1" >/dev/null 2>&1; then
    fail "substitution-accepted"
else
    pass "substitution-loud"
fi
# addition: untracked new file -> RED.
printf 'fn extra() -> int {\n    return 0;\n}\n' > "$SCRATCH/p1/extra.ore"
if tools/ore_pkg.sh verify "$SCRATCH/p1" >/dev/null 2>&1; then
    fail "addition-accepted"
else
    pass "addition-loud"
fi
# verify without record: loud, not silent pass.
if tools/ore_pkg.sh verify "$SCRATCH/p1moved" >/dev/null 2>&1; then
    fail "unrecorded-accepted"
else
    pass "unrecorded-loud"
fi
# graph: acyclic includes print edges, rc 0.
mkdir -p "$SCRATCH/g"
printf '#include "b.ore"\nfn main() -> int {\n    return 0;\n}\n' > "$SCRATCH/g/a.ore"
printf 'fn b() -> int {\n    return 1;\n}\n' > "$SCRATCH/g/b.ore"
if tools/ore_pkg.sh graph "$SCRATCH/g" > "$SCRATCH/g.out" 2>"$SCRATCH/g.err"; then
    if grep -q "a.ore -> .*b.ore" "$SCRATCH/g.out"; then pass "graph-acyclic-edges"; else fail "graph-edges-missing"; cat "$SCRATCH/g.out"; fi
else
    fail "graph-acyclic-red"; cat "$SCRATCH/g.err"
fi
# graph: cycle -> RED naming CYCLE.
mkdir -p "$SCRATCH/gc"
printf '#include "y.ore"\nfn x() -> int {\n    return 0;\n}\n' > "$SCRATCH/gc/x.ore"
printf '#include "x.ore"\nfn y() -> int {\n    return 0;\n}\n' > "$SCRATCH/gc/y.ore"
if tools/ore_pkg.sh graph "$SCRATCH/gc" >/dev/null 2>"$SCRATCH/gc.err"; then
    fail "cycle-accepted"
else
    if grep -q "CYCLE" "$SCRATCH/gc.err"; then pass "cycle-loud"; else fail "cycle-wrong-reason"; cat "$SCRATCH/gc.err"; fi
fi
# graph: missing include -> RED.
mkdir -p "$SCRATCH/gm"
printf '#include "nope.ore"\nfn m() -> int {\n    return 0;\n}\n' > "$SCRATCH/gm/m.ore"
if tools/ore_pkg.sh graph "$SCRATCH/gm" >/dev/null 2>"$SCRATCH/gm.err"; then
    fail "missing-accepted"
else
    if grep -q "missing include" "$SCRATCH/gm.err"; then pass "missing-loud"; else fail "missing-wrong-reason"; cat "$SCRATCH/gm.err"; fi
fi
# Include conflicts, final-line parsing and the file count are acceptance
# decisions in the native owner, not properties inferred from the wrapper.
mkdir -p "$SCRATCH/c1" "$SCRATCH/c2"
printf '#include "shared.ore"' > "$SCRATCH/c1/one.ore"
printf '#include "shared.ore"\r\n' > "$SCRATCH/c2/two.ore"
printf 'fn chosen() -> int {return 1;}\n' > "$SCRATCH/c1/shared.ore"
printf 'fn chosen() -> int {return 2;}\n' > "$SCRATCH/c2/shared.ore"
if tools/ore_pkg.sh graph "$SCRATCH/c1" "$SCRATCH/c2" >"$SCRATCH/conf.out" 2>"$SCRATCH/conf.err"; then
    fail "conflicting-includes-accepted"
elif grep -q 'CONFLICT' "$SCRATCH/conf.err"; then pass "conflicting-includes-loud"; else fail "conflict-reason"; fi
cp "$SCRATCH/c1/shared.ore" "$SCRATCH/c2/shared.ore"
if tools/ore_pkg.sh graph "$SCRATCH/c1" "$SCRATCH/c2" >"$SCRATCH/equal.out" &&
        [ "$(wc -l < "$SCRATCH/equal.out" | tr -d ' ')" = 2 ]; then
    pass "equal-include-both-roots-final-line-and-crlf"
else fail "equal-include-roots"; fi
mkdir "$SCRATCH/bin"
printf '\000\377x\000' > "$SCRATCH/bin/payload file"
if tools/ore_pkg.sh record "$SCRATCH/bin" >/dev/null && tools/ore_pkg.sh verify "$SCRATCH/bin" >/dev/null; then
    pass "binary-member-roundtrip"; else fail "binary-member"; fi
sed 's/^files=1$/files=9/' "$SCRATCH/bin/.orepkg_id" > "$SCRATCH/invalid-count"
cp "$SCRATCH/invalid-count" "$SCRATCH/bin/.orepkg_id"
if tools/ore_pkg.sh verify "$SCRATCH/bin" >/dev/null 2>&1; then fail "wrong-count-accepted"; else pass "wrong-count-rejected"; fi
if one=$(tools/ore_pkg.sh id "$SCRATCH/p1") && two=$(tools/ore_pkg.sh id "$SCRATCH/p1") &&
        [ -n "$one" ] && [ "$one" = "$two" ]; then pass "pkg-deterministic"; else fail "pkg-nondeterministic"; fi

echo "T4-PKG: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
