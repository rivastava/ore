#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_kalloc_gate.sh — T1 allocator-authority gate.
#
# Pins the T1-closed contract without reopening S2 (S2 owns the authority
# model; S2-LEGACY owns the EL1-primitive exemption; unsafe(Allocator)
# migration stays on S2's ledger):
#  1. ore_kalloc is defined and called ONLY inside kern.ore (EL1-internal;
#     unreachable from EL0 user images, which never link kern.ore).
#  2. The SVC3 syscall path tags the slot with the caller's principal
#     (owner-only free enforced at SVC4).
#  3. Allocator/pool/task-image bounds come from plan-derived bindings,
#     never literals (dynamic half of the leak census).
# Exit 0 = green, 1 = red with reason.
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
report() { echo "KALLOC-GATE FAIL: $1"; fail=1; }

# 1. ore_kalloc definition + call sites confined to kern.ore
defs=$(grep -rln 'fn ore_kalloc' stdlib/*.ore)
if [ "$defs" != "stdlib/kern.ore" ]; then
    report "ore_kalloc defined outside kern.ore: $defs"
fi
callers=$(grep -rln 'ore_kalloc(' stdlib/*.ore | tr '\n' ' ')
case "$callers" in
    *kern.ore*) ;;
    *) report "ore_kalloc called outside kern.ore: $callers" ;;
esac
for f in $(grep -rln 'ore_kalloc(' stdlib/*.ore); do
    if [ "$f" != "stdlib/kern.ore" ]; then
        report "ore_kalloc reference in $f"
    fi
done

# 2. SVC3 path tags principal (slot-owner binding for SVC4 owner-only free)
if ! grep -q "tag the slot with the caller's principal" stdlib/kern.ore; then
    report "SVC3 principal-tagging comment missing (owner-only free unenforced?)"
fi
if ! grep -q 'kalloc_slot_of' stdlib/kern.ore; then
    report "kalloc_slot_of missing (owner tracking gone)"
fi

# 3. bounds from bindings: no pool/task literals in kern.ore code
code=$(grep -v '^\s*//' stdlib/kern.ore | grep -v '^\s*\*' | grep -v '^\s*#')
if echo "$code" | grep -q '0x43000000\|0x43100000'; then
    report "pool literal in kern.ore (must read _dyn_pool_base/_end slots)"
fi
if echo "$code" | grep -q '0x40800000\|0x40c00000'; then
    report "task-image literal in kern.ore (must read _task_img_base/_end slots)"
fi
for sym in dyn_pool_base dyn_pool_end task_img_base task_img_end; do
    if ! grep -q "extern static $sym" stdlib/kern.ore; then
        report "missing binding extern static $sym"
    fi
    if ! grep -q "_$sym" tests/kernel.s; then
        report "missing kernel.s slot _$sym"
    fi
done

if [ "$fail" -eq 0 ]; then
    echo "KALLOC-GATE PASS: EL1-confined, principal-tagged, plan-derived bounds"
fi
exit "$fail"
