#!/bin/bash
# t3_entry_gate.sh — T3 entry repair proof owner.
#
# Owns the carried move-only loop/control-flow linearity repair:
#   - invalid classes: a move that can be re-observed after a loop/control
#     join (conditional body move, break/continue, for body/cond/step,
#     nested loop, partial/payload/field moves) must be a compile-time
#     REJECT with the owning diagnostic — never a runtime fault;
#   - valid classes: move+return, move+break with no later use, zero-move
#     loops, borrow loops, restore-before-backedge, exhaustive-match tails,
#     payload binds, and the Handle/vfs_close integration witness must
#     compile and run;
#   - lowering/CFG: an exhaustive no-wildcard match's corrupt-tag edge must
#     fail closed (loud trap), never join: joining made the value function's
#     dead tail reachable and rejected valid programs (the repair);
#   - destruction census under the freestanding runtime: values moved
#     through loop exits are released exactly once (balance-exact);
#   - ablation: removing the repaired corrupt-tag handling must flip the
#     generic match-tail witness back to RED (scratch compiler; the
#     production seed is never mutated).
#
# Usage: tools/t3_entry_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
WORK="${1:-build/sov-t3-entry}"
mkdir -p "$WORK" || exit 1
HEAD=$(git rev-parse HEAD 2>/dev/null || echo unknown)
PASS=0
FAIL=0
REC="$WORK/receipt.txt"
LOWER_BAK="$WORK/lower.ore.backup"

ok()  { PASS=$((PASS+1)); echo "[OK] $1"; }
bad() { FAIL=$((FAIL+1)); echo "[FAIL] $1"; }

restore_lower() {
    if [ -f "$LOWER_BAK" ]; then
        if ! cmp -s "$LOWER_BAK" stdlib/lower.ore; then
            cp "$LOWER_BAK" stdlib/lower.ore
            echo "[gate] restored stdlib/lower.ore from backup"
        fi
        # Restore the original mtime so tools/ore.sh does not see stdlib as
        # newer than the seed and trigger a spurious self-rebuild.
        if [ -n "${LOWER_MTIME:-}" ]; then
            touch -t "$LOWER_MTIME" stdlib/lower.ore
        fi
    fi
}
trap restore_lower EXIT

compile() { # $1 = test basename (under tests/t3); stdout -> $WORK/$1.s
    "$SEED" --backend reg "tests/t3/$1.ore" > "$WORK/$1.s" 2> "$WORK/$1.err"
}

echo "== t3_entry_gate at $HEAD =="

# ---- manifest (explicit; disk self-checked) ----
INVALID="e1_cond_loop_move_use|ownership of 't' changed across loop backedge
e2_move_break_use|use of moved value
e3_move_continue_use|ownership of 't' changed across loop backedge
e4_for_move_use|ownership of 't' changed across loop backedge
e5_partial_move_loop|ownership of 'e' changed across loop backedge
e6_nested_loop_move|ownership of 't' changed across loop backedge
e7_field_move_loop|ownership of 't' changed across loop backedge
e8_for_cond_move|use of moved value
e9_for_step_move|ownership of 't' changed across loop backedge"
VALID="v1_move_return v2_break_no_use v3_no_move_loop v4_borrow_loop
v5_restore_backedge v6_match_tail_return v7_match_payload_tail
v8_loop_in_match_tail v9_handle_integration v10_closure_read_capture
v11_vec_loop_drop"
CENSUS="c1_destruction_census"
NINV=$(printf '%s\n' "$INVALID" | grep -c .)
NVAL=$(printf '%s\n' "$VALID" | wc -w | tr -d ' ')
NDISK=$(ls tests/t3/*.ore 2>/dev/null | wc -l | tr -d ' ')
NMAN=$((NINV + NVAL + 1))
if [ "$NDISK" = "$NMAN" ]; then ok "manifest: $NDISK tests present"; else bad "manifest: disk=$NDISK expected=$NMAN"; fi

# ---- invalid classes: compile-time REJECT with the owning diagnostic ----
printf '%s\n' "$INVALID" | while IFS='|' read -r name marker; do
    if compile "$name"; then
        echo "FAIL $name: accepted (must reject)"
    elif grep -F "$marker" "$WORK/$name.err" > /dev/null; then
        echo "OK   $name: reject [$marker]"
    else
        echo "FAIL $name: wrong diagnostic [$(head -1 "$WORK/$name.err")]"
    fi
done > "$WORK/invalid.out"
NIOK=$(grep -c '^OK' "$WORK/invalid.out")
NIBAD=$(grep -c '^FAIL' "$WORK/invalid.out")
if [ "$NIBAD" = 0 ]; then ok "invalid classes: $NIOK/$NINV reject with owning diagnostics"; else bad "invalid classes: $NIBAD wrong"; fi
grep '^FAIL' "$WORK/invalid.out" || true

# ---- valid classes: compile ----
NVOK=0
for name in $VALID; do
    if compile "$name"; then
        NVOK=$((NVOK+1))
    else
        bad "valid $name: compile REJECT [$(head -1 "$WORK/$name.err")]"
    fi
done
if [ "$NVOK" = "$NVAL" ]; then ok "valid classes: $NVOK/$NVAL compile"; fi

# ---- valid classes: hosted execution with exact verdicts ----
run_hosted() { # $1 name, $2 expected rc, $3 expected marker ("" = none)
    local out rc
    out=$(./tools/ore.sh --run "tests/t3/$1.ore" 2>&1)
    rc=$?
    if [ "$rc" != "$2" ]; then bad "hosted $1: rc=$rc want=$2 [$(printf '%s' "$out" | tail -1)]"; return; fi
    if [ -n "$3" ]; then
        if printf '%s' "$out" | grep -F "$3" > /dev/null; then ok "hosted $1: rc=$rc $3"; else bad "hosted $1: marker $3 missing"; fi
    else
        ok "hosted $1: rc=$rc"
    fi
}
run_hosted v1_move_return 0 T3-ENTRY-V1-OK
run_hosted v2_break_no_use 0 T3-ENTRY-V2-OK
run_hosted v3_no_move_loop 0 T3-ENTRY-V3-OK
run_hosted v4_borrow_loop 0 T3-ENTRY-V4-OK
run_hosted v5_restore_backedge 0 T3-ENTRY-V5-OK
run_hosted v6_match_tail_return 0 ""
run_hosted v7_match_payload_tail 5 ""
run_hosted v8_loop_in_match_tail 5 ""
run_hosted v9_handle_integration 0 ""
run_hosted v10_closure_read_capture 7 ""
run_hosted v11_vec_loop_drop 0 T3-ENTRY-V11-OK

# ---- destruction census (freestanding) ----
if ./tools/boot_kernel_ore.sh "tests/t3/$CENSUS.ore" > "$WORK/$CENSUS.qemu.log" 2>&1; then
    if grep -F "T3-ENTRY-CENSUS-OK" "$WORK/$CENSUS.qemu.log" > /dev/null; then
        ok "census: balance-exact destruction (freestanding)"
    else
        bad "census: marker missing [$(tail -2 "$WORK/$CENSUS.qemu.log" | tr '\n' ' ')]"
    fi
else
    bad "census: boot/run failed [$(tail -3 "$WORK/$CENSUS.qemu.log" | tr '\n' ' ')]"
fi

# ---- emitted-IR guard: an exhaustive match's corrupt-tag edge is a
#      loud trap (store to null + self-loop), not a join ----
if "$SEED" --backend reg --dump-ir tests/t3/v6_match_tail_return.ore > "$WORK/v6.ir" 2> /dev/null; then
    if awk '
        /^b[0-9]+:$/ { if (inblk==1 && selfjmp==1 && hasstore==1) found=1;
                       blk=$0; sub(/^b/,"",blk); sub(/:$/,"",blk); inblk=1; selfjmp=0; hasstore=0; next }
        /^  store \[/ { if (inblk==1) hasstore=1; next }
        /^  jmp b[0-9]+$/ { t=$2; sub(/^b/,"",t); if (inblk==1 && t==blk) selfjmp=1; next }
        END { if (inblk==1 && selfjmp==1 && hasstore==1) found=1; exit (found==1)?0:1 }
    ' "$WORK/v6.ir"; then
        ok "structural: exhaustive-match corrupt-tag trap present in verified IR"
    else
        bad "structural: corrupt-tag trap missing from v6 IR"
    fi
else
    bad "structural: v6 IR dump failed"
fi
if grep -F 'exhaustive == 1' stdlib/lower.ore > /dev/null; then
    ok "guard: lower.ore owns the exhaustive no-wildcard trap"
else
    bad "guard: lower.ore exhaustive trap emission missing"
fi

# ---- ablation: remove the repaired corrupt-tag handling (scratch compiler;
#      seed/obecir untouched), witness must flip RED, restore byte-identically ----
LOWER_SHA_BEFORE=$(shasum -a 256 stdlib/lower.ore | awk '{print $1}')
LOWER_MTIME=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" stdlib/lower.ore)
cp stdlib/lower.ore "$LOWER_BAK"
SDKS=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
build_scratch() { # $1 = output compiler binary
    "$SEED" --backend reg stdlib/obec-ir.ore > "$WORK/scratch.s" 2> "$WORK/scratch.err" || return 1
    as -arch arm64 -o "$WORK/scratch.o" "$WORK/scratch.s" 2> "$WORK/scratch-as.err" || return 1
    as -arch arm64 -o "$WORK/free_raw_host.o" tools/free_raw_host.s 2> /dev/null || return 1
    as -arch arm64 -o "$WORK/vfs_host.o" tools/vfs_host.s 2> /dev/null || return 1
    as -arch arm64 -o "$WORK/clock_host.o" tools/clock_host.s 2> /dev/null || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$1" "$WORK/scratch.o" "$WORK/free_raw_host.o" "$WORK/vfs_host.o" \
        "$WORK/clock_host.o" -lSystem -syslibroot "$SDKS" 2> "$WORK/scratch-ld.err" || return 1
    return 0
}
python3 - "$LOWER_BAK" <<'PY'
import sys
p = 'stdlib/lower.ore'
s = open(p).read()
start = s.index('        var exhaustive = 0;')
anchor = ('        } else {\n'
          '            b_emit(c, IBr(-1, end_blk, end_blk));\n'
          '        }\n')
end = s.index(anchor, start) + len(anchor)
removed = s[start:end]
new = ('        // ABLATION: corrupt-tag edge joins again (entry repair removed)\n'
       '        b_emit(c, IBr(-1, end_blk, end_blk));\n')
s2 = s[:start] + new + s[end:]
assert s2 != s and 'exhaustive == 1' not in s2
open(p, 'w').write(s2)
print('ABLATION applied: exhaustive trap removed (%d bytes)' % (len(removed) - len(new)))
PY
ABL_OK=0
if build_scratch "$WORK/abl_seed"; then
    if "$WORK/abl_seed" --backend reg tests/t3/v6_match_tail_return.ore > /dev/null 2> "$WORK/abl_v6.err"; then
        bad "ablation: ablated compiler ACCEPTED v6 (expected RED)"
    elif grep -E "VERIFY-FAIL|IR VERIFY FAILED" "$WORK/abl_v6.err" > /dev/null; then
        ok "ablation: ablated compiler rejects v6 [$(head -1 "$WORK/abl_v6.err")]"
        ABL_OK=1
    else
        bad "ablation: ablated compiler failed for the wrong reason [$(head -1 "$WORK/abl_v6.err")]"
    fi
else
    bad "ablation: scratch compiler build failed [$(head -2 "$WORK/scratch.err" "$WORK/scratch-as.err" "$WORK/scratch-ld.err" 2>/dev/null | tr '\n' ' ')]"
fi
restore_lower
LOWER_SHA_AFTER=$(shasum -a 256 stdlib/lower.ore | awk '{print $1}')
if [ "$LOWER_SHA_BEFORE" = "$LOWER_SHA_AFTER" ]; then
    ok "ablation: stdlib/lower.ore restored byte-identically"
else
    bad "ablation: restore mismatch $LOWER_SHA_BEFORE vs $LOWER_SHA_AFTER"
fi
if [ "$ABL_OK" = 1 ]; then
    if build_scratch "$WORK/restored_seed" && "$WORK/restored_seed" --backend reg tests/t3/v6_match_tail_return.ore > /dev/null 2> "$WORK/rest_v6.err"; then
        ok "ablation: restored sources re-green (scratch compiler accepts v6)"
    else
        bad "ablation: restored sources do not re-green [$(head -1 "$WORK/rest_v6.err")]"
    fi
fi
rm -f "$LOWER_BAK"

# ---- receipt ----
STATUS=PASS
if [ "$FAIL" != 0 ]; then STATUS=FAIL; fi
{
    echo "gate=t3-entry"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
    echo "families=entry"
    echo "manifest_tests=$NDISK"
    echo "ablation=RED-then-restored-byte-identical"
} > "$REC"
echo "== t3_entry_gate: $STATUS (pass=$PASS fail=$FAIL) =="
echo "receipt: $REC"
[ "$STATUS" = PASS ]
