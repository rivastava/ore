#!/bin/bash
# s0_ablate_branch.sh — ablate CFG/terminator integrity: branch target outside function
# Disables the block_in_fn check in stdlib/ir.ore:902-903,909-910 and proves
# the negative test becomes incorrectly ACCEPTED.
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/ir.ore"
BACKUP="/tmp/ir.ore.ablate.branch.bak"
TEST="tests/_ablate_br_test.ore"

cat > "$TEST" << 'ORE'
#include "../stdlib/array.ore"
#include "../stdlib/module.ore"
#include "../stdlib/front.ore"
#include "../stdlib/ir.ore"
fn main() -> int {
    var b0 = IBlock(0, null, null);
    var b1 = IBlock(1, null, null);
    var foreign = IBlock(99, null, null);
    b0.next = b1;
    var n0 = INode(IBr(-1, foreign, foreign), null);
    b0.insts = n0;
    b1.insts = INode(IRet(-1), null);
    var vty = fresh_int_slice(1);
    var velem = fresh_int_slice(1);
    var slty = fresh_int_slice(1);
    var locs = fresh_int_slice(1);
    vty[0]=0; velem[0]=0; locs[0]=-100; slty[0]=0;
    var f = IFn("ablate_br", 200, 0, 0, 1, 0, locs, 0, vty, velem, slty, b0, 2, null, 0);
    var p = IProg(f, null, null, null, "");
    var e = verify_prog(p, null);
    if (e > 0) { print("VERIFY-FAIL br outside correctly rejected\n"); return 0; }
    print("FAIL: corrupt branch not rejected\n");
    return 1;
}
ORE

echo "=== ABLATION: CFG/terminator integrity (branch target outside function) ==="
echo "File: $FILE:902-903  check: block_in_fn(f, tgt) == 0 -> VERIFY-FAIL"
echo ""
echo "--- BEFORE (intact verifier) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_br_before.log
grep -q "branch target outside function" /tmp/ablate_br_before.log && echo "BEFORE: REJECT (VERIFY-FAIL present) ✓" || echo "BEFORE: unexpected"

cp "$FILE" "$BACKUP"
python3 - << 'PY'
import pathlib
p=pathlib.Path("stdlib/ir.ore")
txt=p.read_text()
old1='                    if (tgt != null) {\n                        if (block_in_fn(f, tgt) == 0) {\n                            e = e + vf_fail_span(f.name, bid, span_get(nn), "branch target outside function");\n                        } else {'
new1='                    if (tgt != null) {\n                        if (block_in_fn(f, tgt) == 0) {\n                            // ABLATED: e = e + vf_fail_span(f.name, bid, span_get(nn), "branch target outside function");\n                        } else {'
old2='                    if (etgt != null) {\n                        if (block_in_fn(f, etgt) == 0) {\n                            e = e + vf_fail_span(f.name, bid, span_get(nn), "branch else target outside function");\n                        } else {'
new2='                    if (etgt != null) {\n                        if (block_in_fn(f, etgt) == 0) {\n                            // ABLATED: e = e + vf_fail_span(f.name, bid, span_get(nn), "branch else target outside function");\n                        } else {'
if old1 in txt and old2 in txt:
    txt=txt.replace(old1,new1).replace(old2,new2)
    p.write_text(txt)
    print("patched branch checks")
else:
    print("patch target not found")
    exit(1)
PY

echo ""
echo "--- AFTER ablation (checks disabled) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_br_after.log
if grep -q "branch target outside function" /tmp/ablate_br_after.log; then
    echo "AFTER: still REJECT ✗"
else
    if grep -q "FAIL: corrupt branch not rejected" /tmp/ablate_br_after.log; then
        echo "AFTER: ACCEPT (no VERIFY-FAIL, corrupt IR incorrectly accepted) ✓ — would jump to foreign block, privilege violation"
    fi
fi

cp "$BACKUP" "$FILE"
echo ""
echo "--- RESTORED ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_br_restored.log | tail -5
rm -f "$TEST" "$BACKUP" /tmp/ablate_br_*.log
echo "Restored $FILE"
