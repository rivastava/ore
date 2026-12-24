#!/bin/bash
# s0_ablate_locs.sh — ablate backend frame/register invariant: locs encoding check
# Disables the locs encoding validation in stdlib/ir.ore:vf_locs and
# stdlib/regalloc.ore:ra_verify and proves corrupt locs becomes incorrectly ACCEPTED.
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/ir.ore"
BACKUP="/tmp/ir.ore.ablate.locs.bak"
TEST="tests/_ablate_locs_test.ore"

cat > "$TEST" << 'ORE'
#include "../stdlib/array.ore"
#include "../stdlib/module.ore"
#include "../stdlib/front.ore"
#include "../stdlib/ir.ore"
fn main() -> int {
    var b0 = IBlock(0, null, null);
    b0.insts = INode(IRet(-1), null);
    var vty = fresh_int_slice(2);
    var velem = fresh_int_slice(2);
    var slty = fresh_int_slice(1);
    var locs = fresh_int_slice(2);
    vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-50; locs[1]=-100; slty[0]=0;
    var f = IFn("ablate_locs", 200, 0, 0, 2, 0, locs, 2, vty, velem, slty, b0, 1, null, 0);
    f.nspills = 2;
    var p = IProg(f, null, null, null, "");
    var e = verify_prog(p, null);
    if (e > 0) { print("VERIFY-FAIL locs correctly rejected\n"); return 0; }
    print("FAIL: corrupt locs not rejected\n");
    return 1;
}
ORE

echo "=== ABLATION: backend frame/register invariant (locs encoding) ==="
echo "File: $FILE:827-829  check: if (v < -17 || v > -1) -> invalid loc encoding"
echo "Also: stdlib/regalloc.ore:ra_verify frame & locs checks"
echo ""
echo "--- BEFORE (intact verifier) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_locs_before.log
grep -q "invalid loc encoding" /tmp/ablate_locs_before.log && echo "BEFORE: REJECT (VERIFY-FAIL present) ✓" || echo "BEFORE: unexpected"

cp "$FILE" "$BACKUP"
python3 - << 'PY'
import pathlib
p=pathlib.Path("stdlib/ir.ore")
txt=p.read_text()
# S1.4 moved the encoding check into the loc_valid central helper; ablate it
# there (single owner). Forcing return 1 accepts every encoding.
old2='fn loc_valid(v: int, nspills: int) -> int {\n    if (v == -100) { return 1; }'
new2='fn loc_valid(v: int, nspills: int) -> int {\n    return 1; // ABLATED loc_valid (all encodings accepted)\n    if (v == -100) { return 1; }'
if old2 in txt:
    p.write_text(txt.replace(old2,new2))
    print("patched ir.ore loc_valid central check")
else:
    print("patch target not found")
    exit(1)
PY

echo ""
echo "--- AFTER ablation (checks disabled) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_locs_after.log
if grep -q "invalid loc encoding" /tmp/ablate_locs_after.log; then
    echo "AFTER: still REJECT ✗"
else
    if grep -q "FAIL: corrupt locs not rejected" /tmp/ablate_locs_after.log; then
        echo "AFTER: ACCEPT (no VERIFY-FAIL, corrupt locs incorrectly accepted) ✓ — would emit spill slot -50, corrupt stack"
    fi
fi

cp "$BACKUP" "$FILE"

echo ""
echo "--- RESTORED ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_locs_restored.log | tail -5
rm -f "$TEST" "$BACKUP" /tmp/ablate_locs_*.log
echo "Restored $FILE"
