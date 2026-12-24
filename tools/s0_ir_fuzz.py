#!/usr/bin/env python3
"""
S0.3 IR verifier fuzz: generate random corrupted IR and assert rejection.
Uses ORE construction via temporary .ore files that build an IFn manually
and call verify_prog. Each case mutates one field (op, vreg, slot, target,
loc, type) and checks VERIFY-FAIL appears. Reports pass/fail.
"""
import subprocess, random, tempfile, sys, pathlib, textwrap

ORE = pathlib.Path(__file__).parent.parent / "tools" / "ore.sh"
if not ORE.exists():
    ORE = pathlib.Path("ore/tools/ore.sh")

# Template for a valid IFn (2 vregs, 1 block, simple const+ret)
def make_valid_ore():
    return textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(0), null);
            var n1 = INode(IConst(0, 0, 1), n2);
            b0.insts = n1;
            var vty = fresh_int_slice(2);
            var velem = fresh_int_slice(2);
            var slty = fresh_int_slice(1);
            var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("fuzz", 0, 0, 0, 2, 0, locs, 0, vty, velem, slty, b0, 1, null, 0);
            var p = IProg(f, null, null, null, "");
            var e = verify_prog(p, null);
            if (e==0) { print("VERIFY-PASS"); } else { print("VERIFY-FAIL"); }
            return 0;
        }
    ''')

# Mutations: return (desc, ore_source, expect_fail)
def mutations():
    cases = []
    # 1: IBin unknown op
    cases.append(("IBin op 99", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(-1), null);
            var n1 = INode(IBin(99, 1, 0, 0), n2);
            b0.insts = n1;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 2: ICmp unknown
    cases.append(("ICmp op 99", cases[0][1].replace("IBin(99","ICmp(99"), True))
    # we will generate more programmatically
    # 3: IUn unknown
    cases.append(("IUn op 99", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(-1), null);
            var n1 = INode(IUn(99, 1, 0), n2);
            b0.insts = n1;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 4: vreg oob
    cases.append(("vreg oob 99", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(-1), null);
            var n1 = INode(IBin(0, 1, 0, 99), n2);
            b0.insts = n1;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 5: slot oob
    cases.append(("slot oob", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(-1), null);
            var n1 = INode(ILoad(1, -1, 5), n2);
            b0.insts = n1;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,2,1,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 6: branch outside
    cases.append(("branch outside", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var b1 = IBlock(1, null, null);
            var foreign = IBlock(99, null, null);
            b0.next=b1;
            b0.insts = INode(IBr(-1, foreign, foreign), null);
            b1.insts = INode(IRet(-1), null);
            var vty = fresh_int_slice(1); var velem = fresh_int_slice(1); var slty = fresh_int_slice(1); var locs = fresh_int_slice(1);
            vty[0]=0; velem[0]=0; locs[0]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,1,0,locs,0,vty,velem,slty,b0,2,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 7: locs invalid
    cases.append(("locs -50", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            b0.insts = INode(IRet(-1), null);
            var vty = fresh_int_slice(1); var velem = fresh_int_slice(1); var slty = fresh_int_slice(1); var locs = fresh_int_slice(1);
            vty[0]=0; velem[0]=0; locs[0]=-50; slty[0]=0;
            var f = IFn("m", 200,0,0,1,0,locs,2,vty,velem,slty,b0,1,null,0);
            f.nspills=2;
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 8: dup def
    cases.append(("dup def", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n2 = INode(IRet(-1), null);
            var n1 = INode(IConst(1,0,2), n2);
            var n0 = INode(IConst(1,0,1), n1);
            b0.insts=n0;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 200,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # 9: ret type mismatch
    cases.append(("ret mismatch", textwrap.dedent('''
        #include "../stdlib/front.ore"
        #include "../stdlib/ir.ore"
        fn main() -> int {
            var b0 = IBlock(0, null, null);
            var n1 = INode(IRet(1), null);
            var n0 = INode(IConst(1, 3, 0), n1);
            b0.insts=n0;
            var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
            vty[0]=0; vty[1]=3; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
            var f = IFn("m", 221,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
            var p = IProg(f,null,null,null,"");
            var e = verify_prog(p,null);
            if (e>0) { print("VERIFY-FAIL"); } else { print("UNEXPECTED-PASS"); }
            return 0;
        }
    '''), True))
    # positive
    cases.append(("positive", make_valid_ore(), False))
    return cases

def run_one(src, expect_fail):
    # A private directory at the same depth as tests preserves relative
    # includes without leaving generated cases in the tracked corpus.
    with tempfile.TemporaryDirectory(dir=ORE.resolve().parents[1]) as tmp:
        fname = pathlib.Path(tmp) / "probe.ore"
        # front.ore uses the canonical array type helpers; probes that build
        # the verifier IR must use the same prelude order as obec-ir.
        # module.ore provides module_path_by_id used by front.ore's DEV-11
        # fn-span capture (stale-prelude repair: same class as the
        # array.ore injection above).
        fname.write_text(src.replace('#include "../stdlib/front.ore"',
                           '#include "../stdlib/array.ore"\n#include "../stdlib/module.ore"\n#include "../stdlib/front.ore"'))
        try:
            result = subprocess.run([str(ORE), "--run", str(fname)], capture_output=True,
                                    text=True, timeout=240)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return False, str(exc)
        # Only the probe itself can supply the terminal verdict. Compiler
        # diagnostics also contain VERIFY-FAIL and must never earn a pass.
        verdict = "VERIFY-FAIL" if expect_fail else "VERIFY-PASS"
        lines = result.stdout.splitlines()
        return (result.returncode == 0 and lines[-1:] == [verdict],
                result.stdout + result.stderr)

def main():
    cases = mutations()
    passed = 0
    total = len(cases)
    for name, src, expect_fail in cases:
        ok, out = run_one(src, expect_fail)
        status = "PASS" if ok else "FAIL"
        print(f"{status}: {name} expect_fail={expect_fail} -> {'VERIFY-FAIL' if 'VERIFY-FAIL' in out else out[:80]!r}")
        if ok: passed += 1
        else: print(out[-800:], flush=True)
    # random additional fuzz: 10 random op corruptions
    random.seed(0xC0FFEE)
    for i in range(10):
        op = random.choice([99, 30, -1, 100])
        src = textwrap.dedent(f'''
            #include "../stdlib/front.ore"
            #include "../stdlib/ir.ore"
            fn main() -> int {{
                var b0 = IBlock(0, null, null);
                b0.insts = INode(IBin({op}, 1, 0, 0), INode(IRet(-1), null));
                var vty = fresh_int_slice(2); var velem = fresh_int_slice(2); var slty = fresh_int_slice(1); var locs = fresh_int_slice(2);
                vty[0]=0; vty[1]=0; velem[0]=0; velem[1]=0; locs[0]=-100; locs[1]=-100; slty[0]=0;
                var f = IFn("fuzz{i}", 200,0,0,2,0,locs,0,vty,velem,slty,b0,1,null,0);
                var p = IProg(f,null,null,null,"");
                var e = verify_prog(p,null);
                if (e>0) {{ print("VERIFY-FAIL"); }} else {{ print("UNEXPECTED-PASS"); }}
                return 0;
            }}
        ''')
        ok, out = run_one(src, True)
        print(f"{'PASS' if ok else 'FAIL'}: random IBin op {op}")
        total += 1
        if ok: passed += 1
        else: print(out[-800:], flush=True)
    print(f"\\nFuzz summary: {passed}/{total} correctly classified (malformed rejected, positive accepted)")
    sys.exit(0 if passed==total else 1)

if __name__ == "__main__":
    main()
