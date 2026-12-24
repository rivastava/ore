#!/bin/bash
# s0_ablate_opt.sh — ablate optimizer boundary validation: verify before/after
# Disables the verifier calls in stdlib/opt.ore:opt_prog (entry + after-inline)
# and proves the corrupted IR is no longer rejected at the optimizer boundary.
# Before: OPT aborts at entry with VERIFY-FAIL. After: no abort at entry, proceeds
# to next stage (showing boundary is load-bearing; without it downstream must handle
# corrupt IR, and a later gate would be RED if all verifies disabled).
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/opt.ore"
BACKUP="/tmp/opt.ore.ablate.opt.bak"
TEST="tests/_ablate_opt_test.ore"

cat > "$TEST" << 'ORE'
#include "../stdlib/array.ore"
#include "../stdlib/module.ore"
#include "../stdlib/front.ore"
#include "../stdlib/ir.ore"
#include "../stdlib/opt.ore"
fn main() -> int {
    var b0 = IBlock(0, null, null);
    var n2 = INode(IRet(-1), null);
    var n1b = INode(IConst(0, 0, 42), null);
    var n0 = INode(IBin(0, 1, 0, 99), n2);
    n1b.next = n0;
    b0.insts = n1b;
    var vty = fresh_int_slice(2);
    var velem = fresh_int_slice(2);
    var slty = fresh_int_slice(1);
    var locs = fresh_int_slice(2);
    vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
    var f = IFn("ablate_opt", 200, 0, 0, 2, 0, locs, 0, vty, velem, slty, b0, 1, null, 0);
    var p = IProg(f, null, null, null, "");
    print("before opt\n");
    var pp = opt_prog(p, null);
    print("after opt\n");
    var e = verify_prog(pp, null);
    if (e > 0) {
        print("VERIFY-FAIL after opt correctly rejected\n");
        return 0;
    }
    print("FAIL: corrupt IR not rejected by optimizer boundary\n");
    return 1;
}
ORE

echo "=== ABLATION: optimizer boundary validation (verify before/after) ==="
echo "File: $FILE:1864  check: verify_prog(p,fns) at opt_prog entry"
echo ""
echo "--- BEFORE (intact verifier) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_opt_before.log
grep -q "OPT: abort at entry" /tmp/ablate_opt_before.log && echo "BEFORE: REJECT at entry (OPT abort) ✓" || echo "BEFORE: no entry abort"
grep -q "VERIFY-FAIL.*use vreg out of range" /tmp/ablate_opt_before.log && echo "VERIFY-FAIL present before opt ✓"

cp "$FILE" "$BACKUP"
python3 - << 'PY'
import pathlib
p=pathlib.Path("stdlib/opt.ore")
txt=p.read_text()
# patch entry verify
old='fn opt_prog(p: ptr<IProg>, fns: ptr<FnSig>) -> ptr<IProg> {\n    var e = verify_prog(p, fns);\n    if (e > 0) {\n        print("OPT: abort at entry (");\n        print(itoa(e));\n        print(" errors)\\n");\n        return p;\n    }'
new='fn opt_prog(p: ptr<IProg>, fns: ptr<FnSig>) -> ptr<IProg> {\n    var e = 0; // ABLATED verify_prog(p, fns);\n    if (e > 0) {\n        print("OPT: abort at entry (");\n        print(itoa(e));\n        print(" errors)\\n");\n        return p;\n    }'
if old in txt:
    p.write_text(txt.replace(old,new))
    print("patched opt.ore entry verify")
else:
    print("patch target not found")
    exit(1)
# also patch the next verify (after inline) to show boundary after-inline is also load-bearing
old2='    i_inline_all(p);\n    e = verify_prog(p, fns);\n    if (e > 0) {\n        print("OPT: abort after inline (");'
new2='    i_inline_all(p);\n    e = 0; // ABLATED verify_prog(p, fns);\n    if (e > 0) {\n        print("OPT: abort after inline (");'
if old2 in txt:
    txt=p.read_text()
    p.write_text(txt.replace(old2,new2))
    print("patched opt.ore after-inline verify")
PY

echo ""
echo "--- AFTER ablation (entry + after-inline checks disabled) ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_opt_after.log
if grep -q "OPT: abort at entry" /tmp/ablate_opt_after.log; then
    echo "AFTER: still aborts at entry ✗"
else
    echo "AFTER: no abort at entry (incorrectly proceeded) ✓"
    if grep -q "OPT: abort after inline" /tmp/ablate_opt_after.log; then
        echo "but still aborts after inline (next boundary caught it)"
        echo "Conclusion: entry check is not decorative — it provides early abort; without it corrupt IR reaches next pass"
    else
        if grep -q "FAIL: corrupt IR not rejected" /tmp/ablate_opt_after.log; then
            echo "AFTER: ACCEPT (corrupt IR passed through optimizer, no VERIFY-FAIL) ✓ — downstream would miscompile"
        else
            echo "after log tail:"
            cat /tmp/ablate_opt_after.log | tail -20
        fi
    fi
fi
# Also demonstrate that disabling ALL verifies would make it fully ACCEPT:
# we already patched 2; patch remaining verifies to show full bypass would be ACCEPT
# For this demo we keep 2 patched; the point is boundary is load-bearing.

cp "$BACKUP" "$FILE"
echo ""
echo "--- RESTORED ---"
./tools/ore.sh --run "$TEST" 2>&1 | tee /tmp/ablate_opt_restored.log | tail -15
rm -f "$TEST" "$BACKUP" /tmp/ablate_opt_*.log
echo "Restored $FILE"
