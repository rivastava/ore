#!/bin/bash
# repro_sigbus.sh — regression harness for the seed's SIGBUS on the
# deep-recursion self-compile of the big stdlib driver (obec-ir.ore).
#
# The harness runs the seed compiler (seed/obecir) over stdlib/obec-ir.ore up
# to N times and requires every attempt to complete. Compilation is
# DETERMINISTIC: a build either succeeds or fails with a diagnostic — any
# crash (a nonzero exit without a diagnostic) is a regression.
#
# The invariant that makes this hold: the structural verifier
# (stdlib/ir.ore vf_block) must guard every vty read, because legal IR
# sentinels — IBr(-1,tgt,tgt) (unconditional jumps), IRet(-1) (void returns)
# and IPrint(-1,0) (bare print()) — produce f.vty[-1]. ORE's && / || are
# eager, so a type-check branch must never read f.vty[c]/f.vty[v] before its
# guard, and inst_nuses must count a sentinel operand only when v >= 0.
# Nested-if guards plus an early return after the range/def checks in ir.ore
# keep the failing read unreachable.
#
# Usage: tools/repro_sigbus.sh [N]    # run up to N compile attempts (default 80)
set -u
cd "$(dirname "$0")/.." || exit 1
N="${1:-80}"

OUT="${TMPDIR:-/tmp}/ore-sigbus-$$"
mkdir -p "$OUT"
trap 'rm -rf "$OUT"' EXIT

echo "hammering seed/obecir --stack stdlib/obec-ir.ore ($N attempts)..."
echo "(note: if the seed exits 137 = SIGKILL, re-sign it: codesign --force --sign - seed/obecir)"
for i in $(seq 1 "$N"); do
    ./seed/obecir --stack stdlib/obec-ir.ore > "$OUT/obecir.s" 2>"$OUT/err.txt"
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "CRASH on attempt $i (rc=$rc) — a build must succeed deterministically or fail with a diagnostic"
        echo "output bytes: $(wc -c < "$OUT/obecir.s" 2>/dev/null || echo 0)"
        [ -s "$OUT/err.txt" ] && { echo "stderr:"; head -5 "$OUT/err.txt"; }
        echo "crash report: $(ls -t ~/Library/Logs/DiagnosticReports/ | grep -E '^obecir' | head -1)"
        exit 1
    fi
done
echo "no crash in $N attempts"
exit 0
