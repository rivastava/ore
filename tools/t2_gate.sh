#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_gate.sh — T2 cumulative executable proof orchestrator.
#
# Family scripts own tests; this file orchestrates, validates exact-HEAD
# receipts, and writes the cumulative receipt. Families land in slice
# order (i1 -> i2 -> i3); the manifest below names only LANDED families.
# Adding a family extends T2_FAMILIES explicitly; removing one without an
# architectural decision trips RED before any family runs.
# Not wired into sovereignty yet: per the T2 entry directive, sovereignty
# consumes T2 at T2 final closure, not at I1.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t2}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
# Landed T2 slice families (i1 native file API, i2 monotonic time + mock
# clock, i3 durable storage). i3 landed at its own semantic boundary (its
# family gate green first); the list is never widened preemptively.
T2_FAMILIES="i1 i2 i3"
# Manifest guard: exactly the landed families. Dropping one without an
# architectural decision trips RED before any family runs.
if [ "$(echo "$T2_FAMILIES" | wc -w | tr -d ' ')" != 3 ]; then
    printf '[FAIL] T2_FAMILIES manifest drift (want 3 families)\n'
    {
        echo "gate=t2"
        echo "status=FAIL"
        echo "head=$HEAD"
        echo "families=$(echo "$T2_FAMILIES" | wc -w | tr -d ' ')"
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

for fam in $T2_FAMILIES; do
    case "$fam" in
        i1) run_fam i1 ./tools/t2_i1_gate.sh ;;
        i2) run_fam i2 ./tools/t2_i2_gate.sh ;;
        i3) run_fam i3 ./tools/t2_i3_gate.sh ;;
        *) bad "unknown family $fam" ;;
    esac
done

# receipt validation: every landed family PASS at this exact HEAD.
listed=$(echo "$T2_FAMILIES" | wc -w | tr -d ' ')
for fam in $T2_FAMILIES; do
    if grep -q "^status=PASS" "$WORK/${fam}_receipt.txt" 2>/dev/null \
        && grep -q "^head=$HEAD" "$WORK/${fam}_receipt.txt" 2>/dev/null; then
        ok "receipt $fam exact-HEAD PASS"
    else
        bad "receipt $fam missing/stale"
    fi
done

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t2"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "families=$listed"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
