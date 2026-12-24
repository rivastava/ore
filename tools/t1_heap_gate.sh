#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_heap_gate.sh — compiler heap high-water gate.
#
# The in-guest self-compile OOM'd at a 2.7 GiB heap (heap geometry
# repair). This gate fails BEFORE the guest can OOM: it measures the HOSTED
# peak RSS of a full stdlib compile and asserts a frozen bound. Guest need
# tracks host peak by a structural factor (~2x: 32B guest headers vs 16B
# host, no host-side reuse in bump regions, S0 verifier temps), so the
# frozen host bound plus the documented factor must stay under the guest
# heap with margin. If this gate fails, either the compiler regressed in
# memory (fix the growth; see T2-entry diet constraint) or the bound needs
# a revised bound with fresh headroom analysis — never a
# silent bump.
#
# Frozen 2026-10-08: HOST_PEAK_MAX = 1879048192 (1.75 GiB) against measured
# 1475756032 (1.37 GiB); guest heap 0x43200000-0x140000000 (~4.2 GiB usable).
# Uses the installed seed binary directly (never ore.sh: no rebuild side
# effects; the seed must already be fresh).
set -u
cd "$(dirname "$0")/.." || exit 1
BOUND=1879048192
[ -x ./seed/obecir ] || { echo "HEAP-GATE FAIL: no seed binary"; exit 1; }
PEAK=$(/usr/bin/time -l ./seed/obecir --backend reg stdlib/obec-ir.ore > /dev/null 2>/tmp/t1heap.time; grep -E "maximum resident" /tmp/t1heap.time | awk '{print $1}')
if [ -z "$PEAK" ]; then echo "HEAP-GATE FAIL: no peak reading"; exit 1; fi
echo "HEAP-GATE: hosted self-compile peak RSS = $PEAK bytes (bound $BOUND)"
if [ "$PEAK" -gt "$BOUND" ]; then
    echo "HEAP-GATE FAIL: peak $PEAK exceeds frozen bound $BOUND (compiler memory growth; see gate header)"
    exit 1
fi
echo "HEAP-GATE PASS"
