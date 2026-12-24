#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# s4_t3_gate.sh — cumulative T3 orchestrator.
#
# Runs the T3 component gates in order and verifies that every component
# receipt binds the SAME exact production HEAD. Component membership is
# frozen: entry x1 x2 x3 (exact count 4).
#
# Usage: tools/s4_t3_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t3}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
COMPONENTS="entry x1 x2 x3"
NCOMP=4

echo "t3_gate: head=$HEAD components='$COMPONENTS'"

run_component() { # name, gate-script, workdir
    local name="$1" gate="$2" wd="$WORK/$1"
    echo "--- component $name: $gate"
    if ! "$gate" "$wd" > "$WORK/$name.log" 2>&1; then
        echo "[FAIL] component $name"
        tail -5 "$WORK/$name.log"
        return 1
    fi
    if [ ! -f "$wd/receipt.txt" ]; then
        echo "[FAIL] component $name: no receipt"
        return 1
    fi
    local rhead status
    rhead=$(grep '^head=' "$wd/receipt.txt" | head -1 | cut -d= -f2)
    status=$(grep '^status=' "$wd/receipt.txt" | head -1 | cut -d= -f2)
    if [ "$rhead" != "$HEAD" ]; then
        echo "[FAIL] component $name: receipt head $rhead != $HEAD"
        return 1
    fi
    if [ "$status" != "PASS" ]; then
        echo "[FAIL] component $name: receipt status $status"
        return 1
    fi
    echo "[OK]   component $name (head $rhead)"
    return 0
}

count=0
for c in $COMPONENTS; do
    count=$((count+1))
done
if [ "$count" -ne "$NCOMP" ]; then
    echo "[FAIL] component count $count != frozen $NCOMP"
    exit 1
fi
echo "[OK]   component membership exact: $COMPONENTS ($count)"

fail=0
run_component entry ./tools/t3_entry_gate.sh || fail=1
run_component x1    ./tools/t3_x1_gate.sh    || fail=1
run_component x2    ./tools/t3_x2_gate.sh    || fail=1
run_component x3    ./tools/t3_x3_gate.sh    || fail=1

cat > "$WORK/receipt.txt" <<EOF
gate=t3
status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)
head=$HEAD
components=entry x1 x2 x3
component_count=$NCOMP
EOF
cat "$WORK/receipt.txt"
if [ "$fail" -ne 0 ]; then
    echo "T3 GATE: FAIL"
    exit 1
fi
echo "T3 GATE: PASS (entry x1 x2 x3, exact-HEAD receipts)"
