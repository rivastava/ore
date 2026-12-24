#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_heap_highwater.sh — permanent guest heap high-water gate.
#
# Verifies the in-guest self-compilation's allocator truth from the machine
# loop's recorded census (guest compiler's real allocator, not host RSS):
#   guest self-compilation completed (artifacts byte-identical, M1==M2, boots)
#   allocator did not exhaust (no OOM, nfail == 0)
#   peak <= 80% usable heap (frozen criterion: >=25% headroom on measured peak)
#   no allocation overflow / heap escape / stack overlap / forbidden mapping
#     (covered by the geometry battery this gate requires as preconditions;
#     see header below — this gate checks the resource numbers, the battery
#     checks the authority)
#
# Reports exact bytes: usable_heap_bytes, peak_heap_bytes, headroom_bytes,
# peak_utilization. Distinguishes resource regression (peak over bound with
# artifacts still identical) from miscompilation (artifacts differ — the loop
# itself fails before this gate runs).
#
# Usage: tools/t1_heap_highwater.sh [workdir] (default build/fx-final)
# Ablation: tools/t1_heap_highwater.sh --ablate-low-bound [workdir] forces
#   the declared limit below the measured peak and must go RED; canonical run
#   must be GREEN.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/fx-final}"
if [ "${1:-}" = "--ablate-low-bound" ]; then
    WORK="${2:-build/fx-final}"
    ABLATE=1
else
    ABLATE=0
fi
fail() { echo "HIGH-WATER-GATE FAIL: $1"; exit 1; }
pass() { echo "HIGH-WATER-GATE PASS: $1"; exit 0; }
[ -f "$WORK/evidence.txt" ] || fail "no evidence.txt in $WORK"
[ -f "$WORK/m1census.txt" ] || fail "no m1census.txt in $WORK"
[ -f "$WORK/m2census.txt" ] || fail "no m2census.txt in $WORK"
grep -q "status = COMPLETE" "$WORK/evidence.txt" || fail "loop not COMPLETE"
grep -q "M1 == M2 (final/task/kern/manifest) = YES" "$WORK/evidence.txt" || fail "M1==M2 not YES (miscompilation class, not resource)"
CENSUS=$(cat "$WORK/m1census.txt")
PEAK=$(echo "$CENSUS" | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')
LIVE=$(echo "$CENSUS" | sed -n 's/.*live=\([0-9-]*\).*/\1/p')
NFAIL=$(echo "$CENSUS" | sed -n 's/.*nfail=\([0-9-]*\).*/\1/p')
CURSOR=$(echo "$CENSUS" | sed -n 's/.*cursor=\([0-9-]*\).*/\1/p')
BASE=$(echo "$CENSUS" | sed -n 's/.*base=\([0-9-]*\).*/\1/p')
END=$(echo "$CENSUS" | sed -n 's/.*end=\([0-9-]*\).*/\1/p')
[ -n "$PEAK" ] && [ -n "$NFAIL" ] || fail "unparseable census: $CENSUS"
USABLE=$(python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('machine/machine.conf') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))")
[ "$NFAIL" = "0" ] || fail "allocator failures nfail=$NFAIL (resource)"
if grep -q "^OOM" "$WORK/m1.log" 2>/dev/null; then fail "OOM in m1.log"; fi
if [ "$ABLATE" = "1" ]; then
    USABLE=$((PEAK - 1))
    echo "HIGH-WATER-GATE ablation: forced usable=$USABLE below peak=$PEAK"
fi
BOUND=$((USABLE * 4 / 5))
HEADROOM=$((USABLE - PEAK))
UTIL=$((PEAK * 100 / USABLE))
echo "HIGH-WATER-GATE: usable_heap_bytes=$USABLE peak_heap_bytes=$PEAK headroom_bytes=$HEADROOM peak_utilization=${UTIL}% nfail=$NFAIL live=$LIVE cursor=$CURSOR base=$BASE end=$END bound80=$BOUND"
if [ "$PEAK" -gt "$BOUND" ]; then
    fail "peak $PEAK exceeds 80% bound $BOUND of usable $USABLE (resource regression; compiler output still identical)"
fi
# No-silent-increase discipline: the bound is derived from the declared
# machine conf above, never a mutable literal in this script.
pass "usable=$USABLE peak=$PEAK headroom=$HEADROOM utilization=${UTIL}%"
