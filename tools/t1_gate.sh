#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_gate.sh — T1 cumulative executable proof orchestrator.
#
# Family scripts own tests; this file orchestrates, validates exact-HEAD
# receipts, and writes the cumulative receipt. Families land in slice
# order (R1 -> R2 -> R3 -> R4 -> R5); the manifest below names only
# LANDED families. Adding a family extends T1_FAMILIES explicitly;
# removing one without an architectural decision trips RED.
# Wired into sovereignty_gate at T1 final closure (family 7).
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
# Landed T1 slice families (R1 allocator contract, R2 Arena/Region/Slab,
# R3 Vec/ByteBuf, R4 String/text/format/parse/cursor, R5 HashMap/
# iterators/determinism). R5 extended this list at its semantic
# boundary; never preemptively (wired only once r5 green).
T1_FAMILIES="r1 r2 r3 r4 r5"
# Manifest guard: exactly the landed families. Dropping one without an
# architectural decision trips RED before any family runs.
if [ "$(echo "$T1_FAMILIES" | wc -w | tr -d ' ')" != 5 ]; then
    printf '[FAIL] T1_FAMILIES manifest drift (want 5 families)\n'
    {
        echo "gate=t1"
        echo "status=FAIL"
        echo "head=$HEAD"
        echo "families=$(echo "$T1_FAMILIES" | wc -w | tr -d ' ')"
        echo "pass=0"
        echo "fail=1"
    } > "$WORK/receipt.txt"
    exit 1
fi
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

run_fam() { # $1 = name, $2... = gate script + args
    local name="$1"; shift
    if "$@" "$WORK/$name" > "$WORK/$name.log" 2>&1; then
        ok "family $name PASS"
    else
        bad "family $name FAIL"; tail -6 "$WORK/$name.log"
    fi
    if [ -f "$WORK/$name/receipt.txt" ]; then
        cp "$WORK/$name/receipt.txt" "$WORK/${name}_receipt.txt"
    else
        bad "family $name missing receipt"
    fi
}

for fam in $T1_FAMILIES; do
    case "$fam" in
        r1) run_fam r1 ./tools/t1_r1_gate.sh ;;
        r2) run_fam r2 ./tools/t1_r2_gate.sh ;;
        r3) run_fam r3 ./tools/t1_r3_gate.sh ;;
        r4) run_fam r4 ./tools/t1_r4_gate.sh ;;
        r5) run_fam r5 ./tools/t1_r5_gate.sh ;;
        *) bad "unknown family $fam" ;;
    esac
done

# receipt validation: every landed family PASS at this exact HEAD.
listed=$(echo "$T1_FAMILIES" | wc -w | tr -d ' ')
for fam in $T1_FAMILIES; do
    if grep -q "^status=PASS" "$WORK/${fam}_receipt.txt" 2>/dev/null \
        && grep -q "^head=$HEAD" "$WORK/${fam}_receipt.txt" 2>/dev/null; then
        ok "receipt $fam exact-HEAD PASS"
    else
        bad "receipt $fam missing/stale"
    fi
done

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t1"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "families=$listed"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
