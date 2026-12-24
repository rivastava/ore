#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# ore_san.sh — the ORE sanitizer campaign.
#
# Sanitizer-as-enforcement (SOV-051/088 disposition, classified here, not
# as IR flags): ORE owns (a) compile-time fail-closed indexing
# (FI-REQ-022-B: unchecked thin-pointer indexing is LOWER-FAIL unless the
# base carries a tracked extent, an explicit unsafe(Cap) scope, or the
# --allow-022-unsafe test hook), and (b) runtime bounds traps (_slice out
# of range_ / _index out of range_ + exit 134). This driver runs the
# tests/san corpus in two halves: --compile-only (always runnable: deny
# rejects, allow-ablation accepts, clean compiles) and exec (needs a fresh
# seed + quiet machine: in-bounds runs clean, OOB traps loudly).
# Usage: ore_san.sh [--allow-022-unsafe] [--compile-only] <dir>
set -u
cd "$(dirname "$0")/.." || exit 1
ALLOW=""
CONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --allow-022-unsafe) ALLOW="--allow-022-unsafe"; shift;;
        --compile-only) CONLY=1; shift;;
        --) shift; break;;
        -*) echo "ore_san: unknown option: $1" >&2; exit 2;;
        *) break;;
    esac
done
[ "$#" = 1 ] || { echo "ore_san: expected one corpus directory" >&2; exit 2; }
DIR="${1:?usage: ore_san.sh [--allow-022-unsafe] [--compile-only] <dir>}"
[ -d "$DIR" ] || { echo "ore_san: not a directory: $DIR" >&2; exit 2; }
SEED=./seed/obecir
[ -x "$SEED" ] || { echo "ore_san: no seed" >&2; exit 1; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-san.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
owner=$(./tools/make_dev_owner.sh test) || exit 1
mode=execute; [ "$CONLY" = 0 ] || mode=compile
allow=deny; [ -z "$ALLOW" ] || allow=allow
"$owner" san-plan > "$SCRATCH/plan" || exit 1
: > "$SCRATCH/rows"; : > "$SCRATCH/empty"
# Filesystem inventories must equal the native plan, never silently drop a new case.
for f in "$DIR"/san_*.ore; do
    [ -f "$f" ] && [ ! -L "$f" ] || exit 1
    basename "$f" .ore
done > "$SCRATCH/names" || exit 1
LC_ALL=C sort "$SCRATCH/names" > "$SCRATCH/inv" || exit 1
LC_ALL=C sort "$SCRATCH/plan" > "$SCRATCH/ordered" || exit 1
cmp -s "$SCRATCH/ordered" "$SCRATCH/inv" || { echo "ore_san: inventory/plan mismatch" >&2;exit 1; }
while IFS= read -r b; do
    f="$DIR/$b.ore"; rc=0
    "$SEED" --backend reg $ALLOW --dump-ir "$f" >/dev/null 2>"$SCRATCH/err" || rc=$?
    kind=$("$owner" san-compile "$b" "$allow" "$mode" "$rc" "$SCRATCH/err") || { echo "SAN-COMPILE-FAIL $b (rc=$rc)" >&2;exit 1; }
    echo "SAN-COMPILE-PASS $b"
    case "$kind" in
        skip) ;;
        clean|checked-trap)
            exp="$SCRATCH/empty"; [ "$kind" != clean ] || exp="$DIR/$b.expected"
            [ -f "$exp" ] || exit 1
            ./tools/ore.sh --exe "$f" "$SCRATCH/product" || exit 1
            rc=0; "$SCRATCH/product" >"$SCRATCH/actual" 2>&1 || rc=$?
            "$owner" san "$kind" "$rc" "$SCRATCH/actual" "$exp" || { echo "SAN-EXEC-FAIL $b" >&2;exit 1; }
            echo "SAN-EXEC-PASS $b";;
        *) exit 2;;
    esac
    printf '%s:%s\n' "$b" "$kind" >> "$SCRATCH/rows" || exit 1
done < "$SCRATCH/plan"
"$owner" san-finish "$mode" "$SCRATCH/rows"
