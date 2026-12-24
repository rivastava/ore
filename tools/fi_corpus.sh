#!/bin/bash
# fi_corpus.sh — single reproducible runner for fi_f3..fi_f6 (FI-16).
# Every verdict is exact: pos tests must exit 0 with byte-identical stdout
# to tests/expected/<name>.stdout; neg tests must exit nonzero with the
# first compiler diagnostic line byte-identical to tests/expected/<name>.diag
# (ore.sh wrapper lines excluded). No substring matching anywhere.
# Usage: tools/fi_corpus.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/fi-corpus}"
mkdir -p "$WORK" || exit 1
PASS=0; FAIL=0; TOTAL=0
EXP="tests/expected"

run_pos() { # $1 = file (no dir), $2 = corpus dir
    local n; n=$(basename "$1" .ore)
    TOTAL=$((TOTAL + 1))
    if tools/ore.sh --run "$2/$1" > "$WORK/$n.out" 2> "$WORK/$n.err"; then
        if cmp -s "$WORK/$n.out" "$EXP/$n.stdout"; then
            echo "PASS: $n"; PASS=$((PASS + 1))
        else
            echo "FAIL: $n (stdout differs)"; diff "$WORK/$n.out" "$EXP/$n.stdout" | head -4; FAIL=$((FAIL + 1))
        fi
    else
        echo "FAIL: $n (RC!=0)"; head -3 "$WORK/$n.err"; FAIL=$((FAIL + 1))
    fi
}

run_neg() { # $1 = file, $2 = corpus dir
    local n; n=$(basename "$1" .ore)
    TOTAL=$((TOTAL + 1))
    if ./seed/obecir --backend reg --asm "$2/$1" > /dev/null 2> "$WORK/$n.derr"; then
        echo "FAIL: $n (expected rejection, compiled RC=0)"; FAIL=$((FAIL + 1))
    else
        local got; got=$(head -1 "$WORK/$n.derr")
        local want; want=$(head -1 "$EXP/$n.diag")
        if [ "$got" = "$want" ]; then
            echo "PASS: $n"; PASS=$((PASS + 1))
        else
            echo "FAIL: $n (diagnostic mismatch)"; echo "  want: $want"; echo "  got:  $got"; FAIL=$((FAIL + 1))
        fi
    fi
}

echo "=== fi_f3 ==="
for t in f3_009_take_raw_pos.ore f3_023_block_pos.ore f3_024_outer_mut_pos.ore f3_025_armdefer_pos.ore f3_025_blockdefer_pos.ore f3_025_matcharmdefer_pos.ore f3_025_nesteddefer_pos.ore f3_025_whiledefer_pos.ore f3_026_loop_capture_pos.ore f3_026_loopref_pos.ore f3_026b_matchbind_order_pos.ore f3_028_early_return_pos.ore f3_028_whole_move_pos.ore f3_048_partial_move_pos.ore f3_049_lastuse_pos.ore f3_049_whilelastuse_pos.ore f3_u7_cap_leave_pos.ore; do run_pos "$t" tests/fi_f3; done
for t in f3_009_take_raw_neg.ore f3_023_blockredecl_neg.ore f3_027_branchescape_neg.ore f3_027_closescape_neg.ore f3_027_forescape_neg.ore f3_027_matchescape_neg.ore f3_028_whole_use_neg.ore f3_048_loopmove_neg.ore f3_048_partial_use_neg.ore f3_049_branchmut_neg.ore f3_049_matchmut_neg.ore f3_049_whileconflict_neg.ore f3_u7_cap_revoked_neg.ore; do run_neg "$t" tests/fi_f3; done

echo "=== fi_f4 ==="
for t in f4_029_return_pos.ore f4_030_storage_pos.ore f4_031_identity_pos.ore f4_032_closure_pos.ore f4_033_drop_pos.ore f4_034_closure_argorder_pos.ore f4_035_closure_order3_pos.ore f4_050_nested_pos.ore; do run_pos "$t" tests/fi_f4; done
for t in f4_029_return_neg.ore f4_030_storage_confusion_neg.ore f4_031_identity_neg.ore f4_050_nested_confusion_neg.ore; do run_neg "$t" tests/fi_f4; done

echo "=== fi_f5 ==="
for t in f5_034_args.ore f5_037_agg.ore f5_038_capacity.ore f5_067_closcall63_pos.ore f5_068_closcall63_weighted_pos.ore f5_069_direct64_weighted_pos.ore f5_070_direct8_weighted_pos.ore; do run_pos "$t" tests/fi_f5; done
for t in f5_039_nestneg.ore f5_065_neg.ore f5_066_closparam_neg.ore; do run_neg "$t" tests/fi_f5; done

echo "=== fi_f6 ==="
for t in f6_003_borrowfield_pos.ore f6_040_char.ore f6_041_ternary.ore f6_043_free.ore f6_044_core.ore; do run_pos "$t" tests/fi_f6; done
for t in f6_check_neg.ore; do run_neg "$t" tests/fi_f6; done

echo ""
echo "=== corpus: $PASS/$TOTAL PASS, $FAIL FAIL ==="
[ "$FAIL" -eq 0 ]
