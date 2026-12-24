#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_san_gate.sh — DEV-15 sanitizer gate.
#
# Fast section (always runs, compile-only): clean corpus compiles; the
# unchecked-index fixture is DENY-rejected with the exact FI-REQ-022-B
# diagnostic; the --allow-022-unsafe ablation flips it to accept
# (RED-then-GREEN: the enforcement is load-bearing, not decorative), and
# restoring the flag flips it back; injected-fault (neutered bounds print?)
# is covered by the deny/allow polarity — a neutered check would accept
# under the default flag and RED here. Exec section (in-bounds clean,
# OOB traps) attempts the sovereign exec matrix; the stack's own guards
# adjudicate eligibility, and missing proof fails loudly (never DEFERRED).
# Exit 0 iff ALL executed checks pass. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-SAN-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-SAN-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-sangate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if sh "$TOOLS_ABS/ore_san.sh" --compile-only tests/san >"$SCRATCH/c.out" 2>&1; then
    if grep -q "SAN-COMPILE-PASS san_ok" "$SCRATCH/c.out" && \
       grep -q "SAN-COMPILE-PASS san_unchecked" "$SCRATCH/c.out" && \
       grep -q "SAN-COMPILE-PASS san_oob" "$SCRATCH/c.out"; then
        pass "compile-matrix-3-3 (ok/unchecked-deny/oob-compiles)"
    else
        fail "compile-matrix-shape"; cat "$SCRATCH/c.out"
    fi
else
    fail "compile-matrix-rc"; head -5 "$SCRATCH/c.out"
fi
# Exact deny diagnostic (fail-closed names the base and the remedy).
if ./seed/obecir --backend reg --dump-ir tests/san/san_unchecked.ore >/dev/null 2>"$SCRATCH/deny.err"; then
    fail "deny-accepted"
else
    if grep -q "FI-REQ-022-B: unchecked thin-pointer index of 'buf'" "$SCRATCH/deny.err"; then
        pass "deny-loud-exact (names base + remedy)"
    else
        fail "deny-wrong-reason"; head -2 "$SCRATCH/deny.err"
    fi
fi
# Ablation: the test hook flips enforcement (RED-then-GREEN at the gate).
if ./seed/obecir --backend reg --allow-022-unsafe --dump-ir tests/san/san_unchecked.ore >/dev/null 2>&1; then
    pass "allow-ablation-accepts (hook is load-bearing)"
else
    fail "allow-ablation-still-rejects"
fi
if ./seed/obecir --backend reg --dump-ir tests/san/san_unchecked.ore >/dev/null 2>&1; then
    fail "allow-ablation-stuck-open"
else
    pass "enforcement-restored-after-ablation"
fi
# Run both public modes; only a complete native owner receipt is accepted.
if sh "$TOOLS_ABS/ore_san.sh" --compile-only --allow-022-unsafe tests/san >"$SCRATCH/ac.out" 2>&1 &&
   grep -qx 'SAN-SUMMARY compile-pass=3 exec-pass=0 mode=compile' "$SCRATCH/ac.out"; then
    pass "native-compile-only-ablation"; else fail "native-compile-only-ablation"; fi
if sh "$TOOLS_ABS/ore_san.sh" tests/san >"$SCRATCH/ex.out" 2>&1 &&
   grep -qx 'SAN-SUMMARY compile-pass=3 exec-pass=2 mode=execute' "$SCRATCH/ex.out"; then
    pass "normal-sanitizer-entry"; else fail "normal-sanitizer-entry"; head -8 "$SCRATCH/ex.out"; fi
echo "T4-SAN: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
