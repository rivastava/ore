#!/bin/bash
# s0_ablate_vreg.sh — ablate IR reference validity: vreg out-of-range check
# Disables the use-vreg range check in stdlib/ir.ore:514-516 and proves
# the negative test becomes incorrectly ACCEPTED.
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/ir.ore"
BACKUP="/tmp/ir.ore.ablate.vreg.bak"
TEST="tests/_ablate_vreg_test.ore"

# create isolated negative test (only vreg OOB, no other violation)
cat > "$TEST" << 'ORE'
#include "../stdlib/array.ore"
#include "../stdlib/module.ore"
#include "../stdlib/front.ore"
#include "../stdlib/ir.ore"
fn main() -> int {
    var b0 = IBlock(0, null, null);
    var n2 = INode(IRet(-1), null);
    var n1 = INode(IPrint(99, 0), n2);
    var n0 = INode(IConst(0, 0, 1), n1);
    b0.insts = n0;
    var vty = fresh_int_slice(2);
    var velem = fresh_int_slice(2);
    var slty = fresh_int_slice(1);
    var locs = fresh_int_slice(2);
    vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
    var f = IFn("ablate_vreg", 200, 0, 0, 2, 0, locs, 0, vty, velem, slty, b0, 1, null, 0);
    var p = IProg(f, null, null, null, "");
    var e = verify_prog(p, null);
    if (e > 0) { print("VERIFY-FAIL vreg oob correctly rejected\n"); return 0; }
    print("FAIL: corrupt vreg not rejected\n");
    return 1;
}
ORE

echo "=== ABLATION: IR reference validity (vreg out-of-range) ==="
echo "File: $FILE:514-516  check: if (u < 0 || u >= f.nvregs) ..."
echo ""
echo "--- BEFORE (intact verifier) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_vreg_before.log
echo "exit code: $?"
grep -q "VERIFY-FAIL.*use vreg out of range" /tmp/ablate_vreg_before.log && echo "BEFORE: REJECT (VERIFY-FAIL present) ✓" || echo "BEFORE: unexpected"

# backup and patch
cp "$FILE" "$BACKUP"
python3 - << 'PY'
import pathlib
p=pathlib.Path("stdlib/ir.ore")
txt=p.read_text()
old='            if (u < 0 || u >= f.nvregs) {\n                e = e + vf_fail_span(f.name, blk.id, span_get(n), cat("use vreg out of range: %", itoa(u)));\n            }'
new='            if (u < 0 || u >= f.nvregs) {\n                // ABLATED: e = e + vf_fail_span(f.name, blk.id, span_get(n), cat("use vreg out of range: %", itoa(u)));\n            }'
if old in txt:
    p.write_text(txt.replace(old,new))
    print("patched ir.ore vreg check")
else:
    print("patch target not found")
    exit(1)
PY

echo ""
echo "--- AFTER ablation (check disabled, seed rebuilds) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_vreg_after.log
echo "exit code after: $?"
if grep -q "use vreg out of range" /tmp/ablate_vreg_after.log; then
    echo "AFTER: still REJECT (test weak or second check) ✗"
else
    if grep -q "FAIL: corrupt vreg not rejected" /tmp/ablate_vreg_after.log; then
        echo "AFTER: ACCEPT (no VERIFY-FAIL, corrupt IR incorrectly accepted) ✓ — downstream gate RED (negative test FAIL)"
    else
        echo "AFTER: unknown"
    fi
fi

# restore
cp "$BACKUP" "$FILE"
echo ""
echo "--- RESTORED (rebuild) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_vreg_restored.log | tail -5
rm -f "$TEST" "$BACKUP" /tmp/ablate_vreg_*.log
echo "Restored $FILE and rebuilt seed."
