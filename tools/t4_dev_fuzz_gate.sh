#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_fuzz_gate.sh — DEV-16 fuzz gate.
#
# Fast section (always runs): gen is deterministic (byte-identical corpus
# for the same seed); MANIFEST rows match file bytes; replay of a fixed
# REJECT case is stable; min shrinks while preserving classification;
# malformed invocations fail loudly. Seed compile-only: no assembler.
# Campaign section (fixed 18-case corpus incl. depth probes) classifies
# every case; CRASH/TIMEOUT fail loudly. Known pre-fix behavior: deep
# expressions (depth/paren >~550, paren >~1950) SIGSEGV the seed — the
# front.ore fix (in tree, awaiting quiet-machine seed rebuild)
# must turn those into loud REJECTs; until the rebuilt seed lands, depth
# cases that CRASH are recorded as EXPECTED-CRASH-PRE-FIX and still fail
# this gate (no waivers: the gate goes GREEN only on the fixed seed).
# Exit 0 iff ALL pass. No retries. Cases run strictly sequentially.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-FUZZ-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-FUZZ-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-fuzzgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# gen determinism: same seed twice -> byte-identical tree incl. MANIFEST.
python3 tools/ore_fuzz.py gen 7 12 "$SCRATCH/c1" >/dev/null 2>&1 || { fail "gen-rc"; }
python3 tools/ore_fuzz.py gen 7 12 "$SCRATCH/c2" >/dev/null 2>&1 || { fail "gen2-rc"; }
if [ "$(find "$SCRATCH/c1" -type f | wc -l | tr -d ' ')" = "13" ] && cmp -s "$SCRATCH/c1/MANIFEST.tsv" "$SCRATCH/c2/MANIFEST.tsv"; then
    same=1
    for f in "$SCRATCH/c1"/*.ore; do
        b=$(basename "$f")
        cmp -s "$f" "$SCRATCH/c2/$b" || same=0
    done
    if [ "$same" = "1" ]; then pass "gen-deterministic-12-plus-manifest"; else fail "gen-drift"; fi
else
    fail "gen-shape"; ls "$SCRATCH/c1" | head -4
fi
# MANIFEST rows match file bytes.
if python3 - "$SCRATCH/c1" <<'PYEOF'
import hashlib, sys
d = sys.argv[1]
ok = True
for ln in open(d + "/MANIFEST.tsv").read().split("\n")[1:]:
    if not ln.strip():
        continue
    name, kind, seed, sha = ln.split("\t")
    got = hashlib.sha256(open(d + "/" + name, "rb").read()).hexdigest()
    if got != sha:
        print("manifest mismatch: %s" % name)
        ok = False
sys.exit(0 if ok else 1)
PYEOF
then
    pass "manifest-rows-match-bytes"
else
    fail "manifest-mismatch"
fi
# replay stability on a fixed REJECT (block-depth probe: old and new seeds
# both reject loudly — the FI-REQ-039 cap predates this tranche).
python3 -c "print('fn main() -> int {'); print('    if (1) {'*2000); print('    return 0;'); print('    }'*2000); print('    return 1;'); print('}')" > "$SCRATCH/deepblock.ore"
if python3 tools/ore_fuzz.py replay "$SCRATCH/deepblock.ore" --secs 25 >"$SCRATCH/re.out" 2>&1; then
    if grep -q "^REJECT" "$SCRATCH/re.out" && grep -q "nesting too deep" "$SCRATCH/re.out"; then
        pass "replay-block-depth-loud-reject"
    else
        fail "replay-block-wrong-shape"; head -2 "$SCRATCH/re.out"
    fi
else
    fail "replay-block-rc"; head -2 "$SCRATCH/re.out"
fi
python3 tools/ore_fuzz.py replay "$SCRATCH/deepblock.ore" --secs 25 >"$SCRATCH/re2.out" 2>&1
if cmp -s "$SCRATCH/re.out" "$SCRATCH/re2.out"; then pass "replay-deterministic"; else fail "replay-drift"; fi
# min preserves classification while shrinking.
printf 'fn main() -> int {\n    var a = 1;\n    var b = 2;\n    var c = ;\n    return a;\n}\n' > "$SCRATCH/bad.ore"
if python3 tools/ore_fuzz.py min "$SCRATCH/bad.ore" --secs 25 >"$SCRATCH/min.out" 2>&1; then
    if [ -f "$SCRATCH/bad.ore.min" ] && [ "$(wc -l < "$SCRATCH/bad.ore.min" | tr -d ' ')" -lt 6 ]; then
        if python3 tools/ore_fuzz.py replay "$SCRATCH/bad.ore.min" --secs 25 2>&1 | grep -q "^REJECT"; then
            pass "min-shrinks-preserves-reject"
        else
            fail "min-lost-classification"
        fi
    else
        fail "min-no-shrink"; cat "$SCRATCH/min.out"
    fi
else
    fail "min-rc"; head -2 "$SCRATCH/min.out"
fi
# malformed invocations loud.
if python3 tools/ore_fuzz.py gen 7 0 "$SCRATCH/c0" >/dev/null 2>&1; then fail "gen-zero-accepted"; else pass "gen-zero-rejected"; fi
if python3 tools/ore_fuzz.py run "$SCRATCH/void" >/dev/null 2>&1; then fail "run-void-accepted"; else pass "run-void-rejected"; fi

# Campaign: fixed 18-case corpus; every case must classify, none may
# CRASH or TIMEOUT on the fixed seed. (Pre-fix seed crashes depth/paren
# extremes — EXPECTED-CRASH-PRE-FIX below — so this section REDs until the
# rebuilt seed lands. That RED is the finding, not noise.)
python3 tools/ore_fuzz.py gen 20261127 18 "$SCRATCH/camp" >/dev/null 2>&1 || { fail "camp-gen-rc"; }
if python3 tools/ore_fuzz.py run "$SCRATCH/camp" --secs 25 >"$SCRATCH/camp.out" 2>&1; then
    pass "campaign-no-crash-no-timeout-18-cases"
else
    if grep -q -E "^(CRASH|TIMEOUT)" "$SCRATCH/camp.out"; then
        fail "campaign-crash-or-timeout"
        grep -E "^(CRASH|TIMEOUT)" "$SCRATCH/camp.out" | head -5
    else
        fail "campaign-rc"; head -5 "$SCRATCH/camp.out"
    fi
fi

echo "T4-FUZZ: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
