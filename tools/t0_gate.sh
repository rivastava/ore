#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t0_gate.sh — canonical cumulative T0 gate (S4 T0 R6).
#
# From this point on, T0 capability == what this script proves. It is an
# orchestrator, not a new test universe: it invokes the permanent focused
# R1-R6 proof families plus the minimum inherited gates they depend on.
# Every R1-R6 focused test added during T0 remains part of this stack.
#
# Families:
#   R1 entry/exit/kill + abort-container/reclaim + isolation:
#       boot_m13_4_lifecycle, boot_isolation
#   R2 panic/trap/assert + R3 OOM/D12 layers:
#       boot_runtime_edge (RTE-B)
#   R4 ownership-aware destruction: tools/t0_ownership.sh (123)
#   R5 capability/privilege truth: tools/r5_authority.sh (32)
#   R6 VFS/resource policy: tools/r6_vfs.sh (33) + boot_kalloc_reuse.sh (§18)
#   Foundation (shared by R1-R6): negatives (86), M13 file authority +
#       range + reuse + capacity, syscall abuse, V2/V4/mini smoke.
#
# Deliberately NOT here (owned by the §21 heavyweight T0 exit, not skipped):
#   s3_gate.sh, corpus test.sh, bootstrap/M1/M2 machine loop.
#
# Usage: tools/t0_gate.sh
# Exit 0 iff every family passes. Serial (QEMU timing determinism).
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[GATE-OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[GATE-FAIL] %s\n' "$1"; }

run_gate() {
    label="$1"; shift
    if "$@" > "/tmp/t0gate_$label.log" 2>&1; then
        ok "$label"
    else
        bad "$label (see /tmp/t0gate_$label.log)"
        tail -3 "/tmp/t0gate_$label.log"
    fi
}

run_gate R1-lifecycle ./tools/boot_m13_4_lifecycle.sh
run_gate R1-isolation ./tools/boot_isolation.sh
run_gate R2R3-runtime-edge ./tools/boot_runtime_edge.sh
run_gate R4-ownership ./tools/t0_ownership.sh
run_gate R5-authority ./tools/r5_authority.sh
run_gate R6-vfs ./tools/r6_vfs.sh
run_gate R6-kalloc-reuse ./tools/boot_kalloc_reuse.sh tests/r6/r6_pm_victim.ore
run_gate M13-file-auth ./tools/boot_m13_5_file_auth.sh
run_gate M13-range ./tools/boot_m13_6_range.sh
run_gate M13-reuse ./tools/boot_m13_6_reuse.sh
run_gate M13-capacity ./tools/boot_m13_6_capacity.sh
run_gate syscall-abuse ./tools/boot_syscall_abuse.sh

# Foundation negatives: every tests/errors/*.ore must be rejected.
neg_pass=0
neg_fail=0
for f in tests/errors/*.ore; do
    if ./seed/obecir --noopt "$f" > /dev/null 2>&1; then
        neg_fail=$((neg_fail + 1))
    else
        neg_pass=$((neg_pass + 1))
    fi
done
if [ "$neg_fail" -eq 0 ]; then
    ok "negatives ($neg_pass rejected)"
else
    bad "negatives ($neg_fail accepted)"
fi

# V2/V4/mini smoke.
if printf 'fn main() -> int {\n    return 0;\n}\n' > /tmp/t0gate_mini.ore \
    && ./tools/ore.sh --run /tmp/t0gate_mini.ore > /dev/null 2>&1; then
    ok "mini smoke"
else
    bad "mini smoke"
fi

echo "t0_gate: families pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
