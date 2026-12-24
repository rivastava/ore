#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Focused final-reconciliation coverage for S1.5 numeric coercion.
#
# Runs tests/final_reconciliation/coerce_contract.ore through the production
# seed pipeline (tools/ore.sh) with optimization on and with --noopt. Both runs
# must exit 0, print exactly coerce_contract.expected on stdout and emit
# exactly coerce_contract.stderr.expected on stderr; both streams must also be
# byte-identical between opt and --noopt. The program asserts runtime widening,
# cast results,
# front-end acceptance of valid mixed int/float sources (including narrow-int
# comparisons and narrow-int->float call arguments), and front-end type
# rejection of implicit float->int, narrow-int arithmetic widening in either
# operand order, and f32/f64 mixed arithmetic (each negative source is parsed
# first to prove rejection is not a parse failure).
#
# Usage: tests/final_reconciliation/run.sh
set -u
cd "$(dirname "$0")/../.." || exit 1
ORE=./tools/ore.sh
CASE=tests/final_reconciliation/coerce_contract
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-final-reconciliation.XXXXXX") || { echo "cannot create scratch dir"; exit 1; }
trap 'rm -rf "$SCRATCH"' EXIT
status=0
for mode in opt noopt; do
    if [ "$mode" = opt ]; then
        "$ORE" --run "$CASE.ore" > "$SCRATCH/$mode.out" 2> "$SCRATCH/$mode.err"
    else
        "$ORE" --noopt --run "$CASE.ore" > "$SCRATCH/$mode.out" 2> "$SCRATCH/$mode.err"
    fi
    rc=$?
    if [ "$rc" -ne 0 ]; then
        status=1
        echo "FINAL-RECONCILIATION: $mode run exit $rc (expected 0)"
        head -10 "$SCRATCH/$mode.err"
    fi
    if ! diff -q "$SCRATCH/$mode.out" "$CASE.expected" >/dev/null 2>&1; then
        status=1
        echo "FINAL-RECONCILIATION: $mode stdout differs from $CASE.expected"
        diff -u "$CASE.expected" "$SCRATCH/$mode.out" | head -40
    fi
    if ! diff -q "$SCRATCH/$mode.err" "$CASE.stderr.expected" >/dev/null 2>&1; then
        status=1
        echo "FINAL-RECONCILIATION: $mode stderr differs from $CASE.stderr.expected"
        diff -u "$CASE.stderr.expected" "$SCRATCH/$mode.err" | head -40
    fi
done
if ! diff -q "$SCRATCH/opt.out" "$SCRATCH/noopt.out" >/dev/null 2>&1; then
    status=1
    echo "FINAL-RECONCILIATION: opt/noopt stdout differ"
fi
if ! diff -q "$SCRATCH/opt.err" "$SCRATCH/noopt.err" >/dev/null 2>&1; then
    status=1
    echo "FINAL-RECONCILIATION: opt/noopt stderr differ"
fi
if [ "$status" -eq 0 ]; then
    echo "FINAL-RECONCILIATION: PASS (coerce contract: opt+noopt exact, rc 0)"
fi
exit "$status"
