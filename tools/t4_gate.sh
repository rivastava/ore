#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t4_gate.sh — cumulative T4 orchestrator.
#
# Runs the T4 component gates in order and verifies that every component
# receipt binds the SAME exact production HEAD. Component membership grows
# per directive §9: y1 after Y1, y1 y2 after Y2, y1 y2 y3 after Y3.
# Frozen now: y1 y2 y3 (exact count 3).
#
# Usage: tools/t4_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t4}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
COMPONENTS="y1 y2 y3"
NCOMP=3

echo "t4_gate: head=$HEAD components='$COMPONENTS'"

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
run_component y1 ./tools/t4_y1_gate.sh || fail=1
run_component y2 ./tools/t4_y2_gate.sh || fail=1
run_component y3 ./tools/t4_y3_gate.sh || fail=1

echo "t4_gate: fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t4
status=PASS
head=$HEAD
components=$COMPONENTS
component_count=$NCOMP
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T4 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T4 GATE: PASS (y1 y2 y3, exact-HEAD receipts)"
