#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# machine_loop_t2.sh -- T2 certification variant of the machine loop (T2.3 F).
#
# Runs the canonical machine_loop.sh under a pinned T2 configuration, then
# applies additive T2-specific assertions. Canonical default behavior is
# untouched (env overrides only take effect in this wrapper's environment).
#
# Configuration (this wrapper ONLY):
#   ORE_MACHINE_CONF=machine/machine-t2cert.conf (argc 6, --opt-tier=t2 argv)
#   ORE_COMPILER_TIER=--opt-tier=t2  (seed builds the guest compiler under T2)
#   ORE_REF_TIER=--opt-tier=t2       (hosted T2 reference for byte-compare)
#   ORE_BOOT_BOUND=27000             (15h: T2 guest compile is slower)
#
# Additive T2 assertions (failures here never alter canonical receipts):
#   T2-A guest.s == hosted T2 reference (the tier actually executed).
#   T2-B guest.s != hosted default-tier reference (T2 output is distinct;
#        guards against a silent tier-flag drop making T2==default).
#   T2-C 60% exit resource policy via t2_3_heapcheck on real M1/M2 census.
#   T2-D 80% hard bound via t2_1_heapcheck on real M1/M2 census.
#   T2-E variant pin: machine-t2cert.conf body differs from canonical only
#        in the two task lines.
#
# Usage: tools/machine_loop_t2.sh [workdir]
#   workdir defaults to build/machine-loop-t2 (must be an empty/new path).
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/machine-loop-t2}"

export ORE_MACHINE_CONF="machine/machine-t2cert.conf"
export ORE_COMPILER_TIER="--opt-tier=t2"
export ORE_REF_TIER="--opt-tier=t2"
export ORE_BOOT_BOUND="27000"

# T2-E: variant pin before any heavy work.
BODY_FROM=$(grep -n 'schema v1$' machine/machine-t2cert.conf | head -1 | cut -d: -f1)
CANON_BODY=$(grep -n 'schema v1$' machine/machine.conf | head -1 | cut -d: -f1)
# Compare bodies excluding task.argc and task.argv lines (which are the
# only permitted differences between canonical and T2 variant).
VARIANT_BODY=$(tail -n +"$BODY_FROM" machine/machine-t2cert.conf | grep -v '^task\.argc' | grep -v '^task\.argv')
CANON_BODY_TEXT=$(tail -n +"$CANON_BODY" machine/machine.conf | grep -v '^task\.argc' | grep -v '^task\.argv')
if [ -z "$BODY_FROM" ] || [ "$VARIANT_BODY" != "$CANON_BODY_TEXT" ]; then
    echo "T2-LOOP-FAIL: machine-t2cert.conf pin broken (body differs beyond task lines)" >&2
    diff <(echo "$CANON_BODY_TEXT") <(echo "$VARIANT_BODY") >&2
    exit 1
fi
echo "T2-PIN-OK: variant differs from canonical only in task.argc/argv"

# Hosted default-tier reference for the T2-B distinctness assertion.
# (Built with the default tier: no ORE_REF_TIER in this environment.)
if [ ! -f "$WORK/ref_default.s" ]; then
    mkdir -p "$WORK"
    ./tools/ore.sh stdlib/obec-ir.ore "$WORK/ref_default.s" 2>/dev/null \
        || { echo "T2-LOOP-FAIL: default-tier reference compile failed" >&2; exit 1; }
    echo "T2-REF-DEFAULT: built $(wc -c < "$WORK/ref_default.s" | tr -d ' ') bytes"
fi

tools/machine_loop.sh "$WORK" || exit "$?"

echo "=== T2 additive assertions ==="
# T2-A: guest output is the T2 reference.
if cmp -s "$WORK/guest.s" "$WORK/ref.s"; then
    echo "T2-A-OK: in-machine rebuild == hosted T2 reference"
else
    echo "T2-LOOP-FAIL: T2-A guest.s differs from hosted T2 reference" >&2
    exit 1
fi
# T2-B: T2 output is distinct from default-tier output.
if cmp -s "$WORK/guest.s" "$WORK/ref_default.s"; then
    echo "T2-LOOP-FAIL: T2-B guest.s identical to default-tier reference (tier flag dropped?)" >&2
    exit 1
fi
echo "T2-B-OK: T2 guest output distinct from default-tier reference"
# T2-C/D: resource policy on the real census files.
tools/t2_3_heapcheck.sh "$WORK/m1census.txt" "$WORK/m2census.txt" "$ORE_MACHINE_CONF" \
    || { echo "T2-LOOP-FAIL: T2-C 60% exit policy" >&2; exit 1; }
tools/t2_1_heapcheck.sh "$WORK/m1census.txt" "$WORK/m2census.txt" "$ORE_MACHINE_CONF" \
    || { echo "T2-LOOP-FAIL: T2-D 80% hard bound" >&2; exit 1; }
{
    echo "T2 VARIANT LOOP COMPLETE"
    echo "status = COMPLETE"
    echo "variant = machine-t2cert.conf ($(shasum -a 256 machine/machine-t2cert.conf | awk '{print $1}'))"
    echo "tier = t2 (compiler build + guest argv + hosted reference)"
    echo "T2-A guest==t2ref = YES"
    echo "T2-B guest!=defaultref = YES"
    echo "T2-C 60% exit = PASS"
    echo "T2-D 80% hard = PASS"
} > "$WORK/t2evidence.txt"
cat "$WORK/t2evidence.txt"
echo "===== T2 LOOP COMPLETE: workdir=$WORK ====="
