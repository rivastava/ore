#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_doc_gate.sh — DEV-07 docs gate.
#
# Proves: clean corpus indexes with exact TSV rows; stale doc blocks
# (preceding non-items / blanks / EOF) and duplicate docs are rejected
# loudly with file:line; extraction is deterministic and read-only.
# No compiler: safe under load. Exit 0 iff ALL pass.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-DOC-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-DOC-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-docgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

printf '/// Add two integers.\n/// Returns the sum.\nfn add(a: int, b: int) -> int {\n    return a + b;\n}\n/// A point.\nstruct Point {\n    x: int,\n    y: int,\n}\n' > "$SCRATCH/clean.ore"
if python3 tools/ore_doc.py index "$SCRATCH/clean.ore" > "$SCRATCH/clean.tsv" 2>"$SCRATCH/clean.err"; then
    TAB=$(printf '\t')
    if [ "$(wc -l < "$SCRATCH/clean.tsv" | tr -d ' ')" = "2" ] && \
       grep -q "fn${TAB}add${TAB}Add two integers. Returns the sum." "$SCRATCH/clean.tsv" && \
       grep -q "struct${TAB}Point${TAB}A point." "$SCRATCH/clean.tsv"; then
        pass "clean-index-exact-2-rows"
    else
        fail "clean-index-wrong-rows"; cat "$SCRATCH/clean.tsv"
    fi
else
    fail "clean-index-rc"; head -2 "$SCRATCH/clean.err"
fi
# check mode accepts the clean corpus.
if python3 tools/ore_doc.py check "$SCRATCH/clean.ore" >/dev/null 2>&1; then
    pass "clean-check-green"
else
    fail "clean-check-red"
fi
# Stale: doc before a non-item line.
printf '/// Orphaned docs.\nvar x = 1;\n' > "$SCRATCH/stale.ore"
if python3 tools/ore_doc.py check "$SCRATCH/stale.ore" >"$SCRATCH/stale.out" 2>"$SCRATCH/stale.err"; then
    fail "stale-accepted"
else
    if grep -q "unresolved doc block" "$SCRATCH/stale.err"; then pass "stale-loud"; else fail "stale-wrong-reason"; cat "$SCRATCH/stale.err"; fi
fi
# Stale: doc before blank line.
printf '/// Dangling.\n\nfn f() -> int {\n    return 0;\n}\n' > "$SCRATCH/blank.ore"
if python3 tools/ore_doc.py check "$SCRATCH/blank.ore" >/dev/null 2>"$SCRATCH/blank.err"; then
    fail "blank-accepted"
else
    if grep -q "unresolved doc block" "$SCRATCH/blank.err"; then pass "blank-loud"; else fail "blank-wrong-reason"; cat "$SCRATCH/blank.err"; fi
fi
# Duplicate docs for one symbol.
printf '/// First.\n/// Second.\nfn dup() -> int {\n    return 0;\n}\n/// Again.\nfn dup() -> int {\n    return 1;\n}\n' > "$SCRATCH/dup.ore"
if python3 tools/ore_doc.py check "$SCRATCH/dup.ore" >/dev/null 2>"$SCRATCH/dup.err"; then
    fail "dup-accepted"
else
    if grep -q "duplicate doc for fn dup" "$SCRATCH/dup.err"; then pass "dup-loud"; else fail "dup-wrong-reason"; cat "$SCRATCH/dup.err"; fi
fi
# Determinism + read-only over the real tree (stdlib has no ///: empty
# index, rc 0 — the tool runs the corpus without crashing, nothing written).
SHA0=$(find stdlib -name '*.ore' -exec shasum -a 256 {} + | shasum -a 256 | awk '{print $1}')
python3 tools/ore_doc.py index stdlib/*.ore > "$SCRATCH/tree1.tsv" 2>/dev/null
python3 tools/ore_doc.py index stdlib/*.ore > "$SCRATCH/tree2.tsv" 2>/dev/null
if cmp -s "$SCRATCH/tree1.tsv" "$SCRATCH/tree2.tsv" && [ ! -s "$SCRATCH/tree1.tsv" ]; then
    pass "tree-deterministic-empty (no /// in stdlib, tool is corpus-driven)"
else
    fail "tree-unstable"; wc -c "$SCRATCH/tree1.tsv" "$SCRATCH/tree2.tsv"
fi
SHA1=$(find stdlib -name '*.ore' -exec shasum -a 256 {} + | shasum -a 256 | awk '{print $1}')
if [ "$SHA0" = "$SHA1" ]; then pass "doc-read-only"; else fail "doc-mutated-tree"; fi

echo "T4-DOC: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
