#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t0_ownership.sh — S4 T0 R4 ownership gate (QEMU census + drop-site + reject).
#
# Proves ownership-aware destruction end to end on real machine execution:
# every guest boots as an EL0 task under the ORE kernel and reports the
# allocator census (heap_nalloc/heap_nfree from the task runtime). Exact
# balance (nalloc == nfree with pinned absolute counts) proves every owned
# value dies exactly once; the drop-site count (bl _free_raw in guest
# assembly) proves the mechanism shape (no missing sites, no extra sites —
# a double-destroy is census-silent because free_raw is idempotent, so the
# site count is the load-bearing assertion for over-drop); the reject tests
# prove the front rules (move-then-use, ctor transfer, live-payload
# destroy) fire.
#
# Usage: tools/t0_ownership.sh
# Exit 0 iff every check passes. Serial (QEMU timing determinism).
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# name expected-sites. These are the per-shape drop-site counts as emitted
# today: the retired compiler-emitted whole-file helper used to add one
# unconditional error-path bl _free_raw to every program (the former T0 R6
# +1), and T2 I1 deleted that helper from both backends — no emitted
# program references _vfs_read_file_raw any more (asserted below), so the
# R4e-era per-shape counts are current again. The invariants are unchanged:
# exact count per shape (no missing/extra sites) plus census/balance.
SITES="t01_root_temp:3 t02_move_scope:2 t03_no_double:1 t04_partial:3 t05_return:1 t06_replace:2 t07_if_local:1 t07b_if_live_drop:2 t09_while:1 t09b_while_live_drop:2 t10_break_continue:3 t11_for:1 t12_match_moveout:2 t12b_match_borrow:3 t13_match_temp:3 t15_try:6 t16_param:2 t16b_void_fallthrough:2 t17_closure_borrow:3 t17b_closure_move:4 t18_field_replace:3 t22_destroy_payload_ok:3 t23_destroy_after_moveout_ok:4 t24_return_arm:1 t25_nested_if:3 t27_nested_partial:5 t28_defer_owned:1 t29_cond_move:2 t30_cond_move_param:2 t31_both_move:1 t32_match_outer_move:4 t33_zero_trip_balanced:2 t34_move_break_loop:2 t35_restore_backedge:2 t36b_for_move_break:2 t36c_for_zero_trip:2 t38_move_return_loop:1"

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-t0own.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

for entry in $SITES; do
    name="${entry%%:*}"
    want="${entry##*:}"
    src="tests/t0/$name.ore"
    exp="tests/t0/$name.expected"
    # 1. census: boot as EL0 task, compare UART with pinned expectation.
    if ! ./tools/boot_kernel_ore.sh "$src" > "$SCRATCH/$name.boot" 2>&1; then
        bad "$name boot flow"
        continue
    fi
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/$name.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/$name.uart"
    if [ ! -f "$exp" ]; then
        bad "$name missing $exp"
    elif cmp -s "$SCRATCH/$name.uart" "$exp"; then
        ok "$name census"
    else
        gotuart=$(tr '\n' ' ' < "$SCRATCH/$name.uart")
        bad "$name census (got: $gotuart)"
    fi
    # 1b. hard balance invariant (R4e): every accepted census guest must
    # report nalloc == nfree as its last two UART lines. Expected-output
    # matching alone is insufficient; a pinned leak can never be green.
    pair=$(awk '{a=b; b=$0} END{print a, b}' "$SCRATCH/$name.uart")
    set -- $pair
    if [ $# -ne 2 ]; then
        bad "$name balance (uart too short)"
    elif [ "$1" = "$2" ]; then
        ok "$name balanced ($1==$2)"
    else
        bad "$name UNBALANCED (nalloc=$1 nfree=$2)"
    fi
    # 2. mechanism shape: exact drop-site count in guest assembly.
    if ! ./tools/ore.sh "$src" "$SCRATCH/$name.s" 2> "$SCRATCH/$name.err"; then
        bad "$name recompile"
        continue
    fi
    got=$(grep -c 'bl _free_raw' "$SCRATCH/$name.s")
    if [ "$got" = "$want" ]; then
        ok "$name sites=$got"
    else
        bad "$name sites (want $want, got $got)"
    fi
    # T2 I1 retired the compiler-emitted whole-file helper; the drop-site
    # expectations above are the per-shape counts only because that
    # unconditional error-path site is gone. A reappearing reference means
    # a hidden compiler owner came back and the counts above are stale.
    legacy=$(grep -c '_vfs_read_file_raw' "$SCRATCH/$name.s")
    if [ "$legacy" = 0 ]; then
        ok "$name no retired whole-file helper reference"
    else
        bad "$name references the retired _vfs_read_file_raw ($legacy)"
    fi
done

# 3. front rejects: name:diagnostic-substring
REJECTS="t08_onebranch_reject:use of moved value
t19_move_use_reject:use of moved value
t20_ctor_move_reject:use of moved value
t21_destroy_live_reject:while borrowed payload
t26_while_moveout:changed across loop backedge
t26b_loop_untaken_debt:changed across loop backedge
t26c_zerotrip_move_reject:changed across loop backedge
t36a_for_cond_move:changed across loop backedge
t37_continue_after_move:changed across loop backedge"
while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    name="${entry%%:*}"
    want="${entry#*:}"
    if ./tools/ore.sh "tests/t0/$name.ore" "$SCRATCH/$name.s" 2> "$SCRATCH/$name.err"; then
        bad "$name accepted (must reject)"
    elif grep -qF "$want" "$SCRATCH/$name.err"; then
        ok "$name rejects ($want)"
    else
        bad "$name rejects but wrong diagnostic"
        head -3 "$SCRATCH/$name.err"
    fi
done <<< "$REJECTS"

echo "t0_ownership: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
