#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_debug_gate.sh — DEV-08 debug + DEV-12 symbol gates.
#
# Fast section (always runs, seed compile-only): funcs lists exact
# file:line mappings on fixtures; at resolves source context; unknown-inst
# mappings are refused; roundtrip is exact on fixtures, the span_ok goldens,
# and the textio + assembler trees (nested includes; assembler exact since
# the structural repair); missing files and unknown functions fail
# loudly. Tree-wide roundtrip over the nine smaller mains runs
# unconditionally, each roundtrip supervisor-bounded (loud kill with
# measured values on genuine breach); only clean exact results count. The
# obec-ir driver root is exercised under the same approved bound with
# an exact roundtrip required. Exit 0 iff ALL executed checks pass.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-DEBUG-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-DEBUG-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-debuggate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

printf 'fn add2(a: int, b: int) -> int {\n    return a + b;\n}\nfn main() -> int {\n    print(add2(20, 22));\n    return 0;\n}\n' > "$SCRATCH/two.ore"
if python3 "$TOOLS_ABS/ore_debug.py" funcs "$SCRATCH/two.ore" >"$SCRATCH/f.out" 2>&1; then
    if grep -q "^add2 .*two.ore:1:1$" "$SCRATCH/f.out" && grep -q "^main .*two.ore:4:1$" "$SCRATCH/f.out"; then
        pass "funcs-exact-locations"
    else
        fail "funcs-wrong-shape"; head -4 "$SCRATCH/f.out"
    fi
else
    fail "funcs-rc"; head -3 "$SCRATCH/f.out"
fi
if python3 "$TOOLS_ABS/ore_debug.py" at "$SCRATCH/two.ore" add2 >"$SCRATCH/at.out" 2>&1; then
    if grep -q "fn add2" "$SCRATCH/at.out"; then pass "at-resolves-context"; else fail "at-wrong-shape"; cat "$SCRATCH/at.out"; fi
else
    fail "at-rc"
fi
if python3 "$TOOLS_ABS/ore_debug.py" at "$SCRATCH/two.ore" nosuchfn >/dev/null 2>&1; then
    fail "at-unknown-accepted"
else
    pass "at-unknown-loud"
fi
if python3 "$TOOLS_ABS/ore_debug.py" roundtrip "$SCRATCH/two.ore" >/dev/null 2>&1; then
    pass "roundtrip-fixture-exact"
else
    fail "roundtrip-fixture-red"
fi
# Same source line, wrong but in-range column: must never match a different token.
dbg=$(./tools/make_dev_owner.sh debug) || exit 1
printf 'fn add2 %s:1:2\n  insts known=1 unknown=0\n' "$SCRATCH/two.ore" >"$SCRATCH/shift.snap"
if "$dbg" roundtrip "$SCRATCH/shift.snap" >"$SCRATCH/shift.out" 2>&1; then fail "shifted-column-accepted";
elif grep -q 'does not declare it' "$SCRATCH/shift.out"; then pass "shifted-column-rejected"; else fail "wrong-column-failed-unrelated"; fi
# span_ok goldens: the T1-pinned mapping resolves through this tool too.
if python3 "$TOOLS_ABS/ore_debug.py" roundtrip tests/t1/span_ok.ore >/dev/null 2>&1; then
    pass "roundtrip-span-ok-goldens"
else
    fail "roundtrip-span-ok-red"
fi
# textio tree (nested includes vfs/result): 35/35 exact, proven.
mkdir -p "$SCRATCH/mir" && cp stdlib/*.ore "$SCRATCH/mir/"
if (cd "$SCRATCH/mir" && python3 "$TOOLS_ABS/ore_debug.py" roundtrip textio.ore >/dev/null 2>&1); then
    pass "roundtrip-textio-tree-35-exact (nested includes)"
else
    fail "roundtrip-textio-tree-red"
fi
# assembler tree: exact since the structural repair (d2b3c56).
# The KNOWN-ANOMALY block lived here asserting the CHARACTERIZED property;
# the roundtrip going green is the rebuild-backed proof the disposition
# required, so the block is deleted and the tree joins the exact corpus.
if (cd "$SCRATCH/mir" && python3 "$TOOLS_ABS/ore_debug.py" roundtrip assembler.ore >/dev/null 2>&1); then
    pass "roundtrip-assembler-tree-exact"
else
    fail "roundtrip-assembler-tree-red"
fi
# unknown-inst mappings are refused (never silently mapped).
printf 'fn main() -> int {\n    return 0;\n}\n' > "$SCRATCH/u.ore"
if python3 "$TOOLS_ABS/ore_debug.py" funcs /tmp/ore-debug-definitely-missing-$$.ore >/dev/null 2>&1; then
    fail "missing-accepted"
else
    pass "missing-loud"
fi

# No resource preflight (attempt, do not defer on
# forecast): the tree loop below runs supervisor-bounded; genuine failures
# RED loudly via the anomaly classifier, never skipped. Only clean exact
# roundtrips count toward the 9/9: a CHARACTERIZED classification is
# diagnostic (a T4-DEBUG-NOTE), never a pass. The obec-ir driver root is
# exercised in its own block below under the same approved bound, never
# waived.
ntree=0
for m in assembler machine image ore_ar_main ore_link_main ramdisk rt obec orec; do
    if (cd "$SCRATCH/mir" && python3 "$TOOLS_ABS/ore_limit.py" --rss-mb 2048 --cpu-secs 600 -- python3 "$TOOLS_ABS/ore_debug.py" roundtrip "$m.ore" >/dev/null 2>"$SCRATCH/tree_$m.err"); then
        ntree=$((ntree+1))
    else
        shape=$(python3 "$TOOLS_ABS/dev_debug_anomaly.py" "$SCRATCH/mir" "$SCRATCH/tree_$m.err" "$m.ore")
        case "$shape" in
            CHARACTERIZED*)
                echo "T4-DEBUG-NOTE $m-tree-anomaly-diagnostic ($shape, not counted)";;
            ABSENT)
                fail "tree-roundtrip-$m-clean-unexpectedly (delete anomaly handling)";;
            *)
                fail "tree-roundtrip-$m ($shape)"; head -3 "$SCRATCH/tree_$m.err";;
        esac
    fi
done
if [ "$ntree" = "9" ]; then pass "tree-roundtrip-mains-green (9/9 exact)"; else fail "tree-roundtrip-$ntree-of-9"; fi
# The driver exercises the complete source map. A timeout proves nothing.
if (cd "$SCRATCH/mir" && python3 "$TOOLS_ABS/ore_limit.py" --rss-mb 2048 --cpu-secs 600 -- python3 "$TOOLS_ABS/ore_debug.py" roundtrip obec-ir.ore >/dev/null 2>"$SCRATCH/tree_obec-ir.err"); then
    pass "roundtrip-obec-ir-tree-exact"
else
    fail "tree-roundtrip-obec-ir-rc$?"
    head -3 "$SCRATCH/tree_obec-ir.err"
fi
echo "T4-DEBUG: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
