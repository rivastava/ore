#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# fi_heap_headroom.sh — FI-13 resource criterion for the self-host proof.
#
# boot_selfhost.sh strips the task runtime's HEAP-CENSUS trailer from the
# captured UART (it is harness chatter, not compiler output) but does not
# itself enforce the frozen high-water bound. This gate reads that census from
# the proof workdir and applies the same criterion as t1_heap_highwater.sh:
# the guest self-compilation's peak must not exceed 80% of the usable heap,
# with the bound derived from machine.conf (never a mutable literal here).
#
# Usage: tools/fi_heap_headroom.sh <proof-workdir>
set -u
WORK="${1:?provide the directory containing qemu.log}"
cd "$(dirname "$0")/.." || exit 1

CENSUS=$(grep -a "HEAP-CENSUS" "$WORK/qemu.log" 2>/dev/null | head -1)
[ -n "$CENSUS" ] || { echo "HEAP-HEADROOM FAIL: no HEAP-CENSUS in $WORK/qemu.log"; exit 1; }
peak=$(echo "$CENSUS"  | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')
live=$(echo "$CENSUS"  | sed -n 's/.*live=\([0-9-]*\).*/\1/p')
nfail=$(echo "$CENSUS" | sed -n 's/.*nfail=\([0-9-]*\).*/\1/p')
nalloc=$(echo "$CENSUS" | sed -n 's/.*nalloc=\([0-9-]*\).*/\1/p')
nfree=$(echo "$CENSUS" | sed -n 's/.*nfree=\([0-9-]*\).*/\1/p')
[ -n "$peak" ] && [ -n "$nfail" ] || { echo "HEAP-HEADROOM FAIL: unparseable census: $CENSUS"; exit 1; }

USABLE=$(python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('machine/machine.conf') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))")
[ "$nfail" = "0" ] || { echo "HEAP-HEADROOM FAIL: allocator failures nfail=$nfail"; exit 1; }
if grep -q "^OOM" "$WORK/run.log" 2>/dev/null; then
    echo "HEAP-HEADROOM FAIL: OOM in run.log"; exit 1
fi
BOUND=$((USABLE * 4 / 5))
HEADROOM=$((USABLE - peak))
UTIL=$((peak * 100 / USABLE))
echo "HEAP-HEADROOM: usable=$USABLE peak=$peak headroom=$HEADROOM util=${UTIL}% bound80=$BOUND nalloc=$nalloc nfree=$nfree nfail=$nfail"
if [ "$peak" -gt "$BOUND" ]; then
    echo "HEAP-HEADROOM FAIL: peak $peak exceeds 80% bound $BOUND of usable $USABLE"
    exit 1
fi
echo "HEAP-HEADROOM PASS: peak is ${UTIL}% of the usable heap (bound 80%)"
