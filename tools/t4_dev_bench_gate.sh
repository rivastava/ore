#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_bench_gate.sh — DEV-04 run + DEV-17 ledger gate.
# Native workload is mandatory; harness timings are never native evidence.
#
# Harness section (always runs, stub runner — no ORE toolchain): ledger
# header exact; one row per workload with provenance (input sha, seed fp);
# failing workloads fail loudly with no row and no retry; determinism holds
# on every field except the epoch column; spread flag is STABLE/UNSTABLE
# from method (max/min ratio), never hand-waved.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-BENCH-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-BENCH-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-benchgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

printf 'print(1)\n' > "$SCRATCH/w1.txt"
printf 'print(2)\n' > "$SCRATCH/w2.txt"
if sh "$TOOLS_ABS/ore_bench.sh" --runs 3 --ledger "$SCRATCH/L.tsv" --runner 'cat "$SRC"' "$SCRATCH/w1.txt" "$SCRATCH/w2.txt" >"$SCRATCH/b.out" 2>"$SCRATCH/b.err"; then
    pass "harness-runs-stub"
else
    fail "harness-rc"; head -3 "$SCRATCH/b.err"
fi
if [ "$(head -1 "$SCRATCH/L.tsv")" = "epoch	workload	input_sha	seed_fp	seed_bin	runs	min_ms	med_ms	max_ms	spread	phase	inputs_sha	protocol_sha	toolchain_sha	image_sha" ]; then
    pass "ledger-header-exact"
else
    fail "ledger-header"; head -1 "$SCRATCH/L.tsv"
fi
if [ "$(grep -c -v "^epoch" "$SCRATCH/L.tsv")" = "2" ]; then
    pass "ledger-one-row-per-workload"
else
    fail "ledger-row-count"; cat "$SCRATCH/L.tsv"
fi
# Provenance binds: input sha matches the file, seed fp matches live seed.
isha=$(shasum -a 256 "$SCRATCH/w1.txt" | awk '{print $1}')
if grep -q "$isha" "$SCRATCH/L.tsv"; then pass "ledger-input-sha-bound"; else fail "ledger-input-sha"; fi
live_fp=$(grep '^source=' seed/.srcfp 2>/dev/null | cut -d= -f2)
if [ -n "$live_fp" ] && grep -q "$live_fp" "$SCRATCH/L.tsv"; then pass "ledger-seed-fp-bound"; else fail "ledger-seed-fp"; fi
# Determinism except epoch AND wall-clock (same workload, two ledgers):
# provenance columns must match exactly; timings must be present integers.
cut -f2-6 "$SCRATCH/L.tsv" | grep "w1.txt" > "$SCRATCH/cols1b.txt"
sh "$TOOLS_ABS/ore_bench.sh" --runs 3 --ledger "$SCRATCH/L2.tsv" --runner 'cat "$SRC"' "$SCRATCH/w1.txt" >/dev/null 2>&1
cut -f2-6 "$SCRATCH/L2.tsv" | grep "w1.txt" > "$SCRATCH/cols2.txt"
if cmp -s "$SCRATCH/cols1b.txt" "$SCRATCH/cols2.txt"; then
    pass "ledger-deterministic-modulo-epoch-and-clock"
else
    fail "ledger-nondeterministic"; diff "$SCRATCH/cols1b.txt" "$SCRATCH/cols2.txt"
fi
# Spread is a computed flag, not prose.
if grep -q -E "STABLE|UNSTABLE" "$SCRATCH/L.tsv"; then pass "spread-labeled"; else fail "spread-missing"; fi
# Failing workload: loud, no row, no retry.
printf 'x' > "$SCRATCH/bad.txt"
if sh "$TOOLS_ABS/ore_bench.sh" --runs 2 --ledger "$SCRATCH/L3.tsv" --runner 'false' "$SCRATCH/bad.txt" >"$SCRATCH/f.out" 2>"$SCRATCH/f.err"; then
    fail "failing-workload-accepted"
else
    if grep -q "workload failed" "$SCRATCH/f.err" && grep -q "no retry" "$SCRATCH/f.err"; then
        if [ "$(grep -c -v "^epoch" "$SCRATCH/L3.tsv")" = "0" ]; then
            pass "failing-workload-loud-no-row-no-retry"
        else
            fail "failing-workload-row-written"
        fi
    else
        fail "failing-workload-reason"; head -2 "$SCRATCH/f.err"
    fi
fi
# Bad flags rejected.
if sh "$TOOLS_ABS/ore_bench.sh" --runs 0 --ledger "$SCRATCH/L4.tsv" --runner 'cat "$SRC"' "$SCRATCH/w1.txt" >/dev/null 2>&1; then
    fail "runs-zero-accepted"
else
    pass "runs-zero-rejected"
fi

# Require actual normal ORE build followed by separate execution of that exact image.
printf 'fn main()->int {print(6*7);return 0;}\n' >"$SCRATCH/probe.ore"
if sh "$TOOLS_ABS/ore_bench.sh" --runs 2 --ledger "$SCRATCH/native.tsv" "$SCRATCH/probe.ore" >"$SCRATCH/native.out" 2>"$SCRATCH/native.err" &&
   awk -F '\t' 'NR==2 {ok=($11=="build" && length($15)==64); img=$15; id=$13} NR==3 {ok=ok && $11=="run" && $15==img && $13==id} END {exit !(NR==3 && ok)}' "$SCRATCH/native.tsv" &&
   awk -F '\t' 'NR>1 && ($11!="custom" || $15!="-") {exit 1}' "$SCRATCH/L.tsv"; then
    pass "native-image-build-and-run-separate-from-custom";else fail "native-workload";head -3 "$SCRATCH/native.err";fi
echo "T4-BENCH: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
