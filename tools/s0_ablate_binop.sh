#!/bin/bash
# s0_ablate_binop.sh — ablate type/form consistency: IBin unknown op check
# Disables IBin opcode domain check in stdlib/ir.ore:569 and proves
# the negative test becomes incorrectly ACCEPTED.
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/ir.ore"
BACKUP="/tmp/ir.ore.ablate.binop.bak"
TEST="tests/_ablate_bin_test.ore"

cat > "$TEST" << 'ORE'
#include "../stdlib/array.ore"
#include "../stdlib/module.ore"
#include "../stdlib/front.ore"
#include "../stdlib/ir.ore"
fn main() -> int {
    var b0 = IBlock(0, null, null);
    var n2 = INode(IRet(-1), null);
    var n0b = INode(IConst(0, 0, 5), null);
    var n1 = INode(IBin(99, 1, 0, 0), n2);
    n0b.next = n1;
    b0.insts = n0b;
    var vty = fresh_int_slice(2);
    var velem = fresh_int_slice(2);
    var slty = fresh_int_slice(1);
    var locs = fresh_int_slice(2);
    vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
    var f = IFn("ablate_bin", 200, 0, 0, 2, 0, locs, 0, vty, velem, slty, b0, 1, null, 0);
    var p = IProg(f, null, null, null, "");
    var e = verify_prog(p, null);
    if (e > 0) { print("VERIFY-FAIL bin op correctly rejected\n"); return 0; }
    print("FAIL: corrupt IBin not rejected\n");
    return 1;
}
ORE

echo "=== ABLATION: type/form consistency (IBin unknown op) ==="
echo "File: $FILE:569  check: if (!(op == 0 || ... || op == 27)) ..."
echo ""
echo "--- BEFORE (intact verifier) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_bin_before.log
grep -q "IBin unknown op" /tmp/ablate_bin_before.log && echo "BEFORE: REJECT (VERIFY-FAIL present) ✓" || echo "BEFORE: unexpected - no VERIFY-FAIL"
grep -q "VERIFY-FAIL bin" /tmp/ablate_bin_before.log && echo "test correctly rejected"

cp "$FILE" "$BACKUP"
python3 - << 'PY'
import pathlib
p=pathlib.Path("stdlib/ir.ore")
txt=p.read_text()
old='            if (!(op == 0 || op == 1 || op == 2 || op == 3 || op == 20 || op == 21 || op == 22 || op == 23 || op == 24 || op == 25 || op == 26 || op == 27)) {\n                e = e + vf_fail_span(f.name, blk.id, span_get(n), cat("IBin unknown op: ", itoa(op)));\n            }'
new='            if (!(op == 0 || op == 1 || op == 2 || op == 3 || op == 20 || op == 21 || op == 22 || op == 23 || op == 24 || op == 25 || op == 26 || op == 27)) {\n                // ABLATED: e = e + vf_fail_span(f.name, blk.id, span_get(n), cat("IBin unknown op: ", itoa(op)));\n            }'
if old in txt:
    p.write_text(txt.replace(old,new))
    print("patched ir.ore IBin op check")
else:
    print("patch target not found")
    exit(1)
PY

echo ""
echo "--- AFTER ablation (check disabled) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_bin_after.log
if grep -q "IBin unknown op" /tmp/ablate_bin_after.log; then
    echo "AFTER: still REJECT ✗"
else
    if grep -q "FAIL: corrupt IBin not rejected" /tmp/ablate_bin_after.log; then
        echo "AFTER: ACCEPT (no VERIFY-FAIL, corrupt IR incorrectly accepted) ✓"
    fi
fi

cp "$BACKUP" "$FILE"
echo ""
echo "--- RESTORED ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_bin_restored.log | tail -5
rm -f "$TEST" "$BACKUP" /tmp/ablate_bin_*.log
echo "Restored $FILE"
