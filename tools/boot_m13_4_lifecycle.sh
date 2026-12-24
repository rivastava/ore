#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_m13_4_lifecycle.sh — M13.4 full dynamic-memory lifecycle gate (21/21).
#
# Runs ore/tests/dyn_memory_proof.ore as the EL0 task under the ORE kernel
# (tools/boot_kernel_ore.sh is the committed full-lifecycle harness) and
# asserts, host-side:
#
#   1. "DYN-MEMORY-PROOF PASS" — every one of the 21 checks passed
#      (the guest prints it only when passed == total).
#   2. "TOTAL 21 PASSED 21"     — the full 21-check run completed end to end.
#   3. "ISOL-KILL EC=24 W=1 VA=0x43001000" — the deliberate hardware
#      write-denial probe: after the summary lines the guest stores to the
#      still-live AP=3 (hardware-RO) mapping at 0x43001000 and the kernel
#      kills the task. If the RO PTE were weakened to writable (ablation),
#      the store succeeds, no ISOL-KILL line appears, and the gate goes RED.
#
# Exit 0 = green. Usage: tools/boot_m13_4_lifecycle.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-m134.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/boot_kernel_ore.sh tests/dyn_memory_proof.ore > "$SCRATCH/gate.log" 2>&1; then
    echo "M13.4-LIFECYCLE: FAIL (harness run failed)" >&2
    cat "$SCRATCH/gate.log" >&2
    exit 1
fi

cat "$SCRATCH/gate.log"

OUT=$(cat "$SCRATCH/gate.log")
if echo "$OUT" | grep -q 'DYN-MEMORY-PROOF PASS' \
    && echo "$OUT" | grep -q 'TOTAL 21 PASSED 21' \
    && echo "$OUT" | grep -q 'ISOL-KILL EC=24 W=1 VA=0x43001000'; then
    echo "M13.4-LIFECYCLE: PASS (21/21 DYN-MEMORY-PROOF + hardware write-denial ISOL-KILL EC=24 W=1 VA=0x43001000)"
    exit 0
fi
echo "M13.4-LIFECYCLE: FAIL (missing DYN-MEMORY-PROOF PASS, TOTAL 21 PASSED 21, or ISOL-KILL EC=24 W=1 VA=0x43001000)" >&2
exit 1