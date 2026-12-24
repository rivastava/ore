#!/usr/bin/env python3
"""
s0_opt_harness.py — S0.5 optimizer correctness harness.

For each program:
  compile with --noopt (O0) -> run -> capture out0, rc0
  compile optimized (default) -> run -> capture out_opt, rc_opt
  compare out0 == out_opt byte-identical and rc0 == rc_opt -> PASS else FAIL
  also run verify before/after each pass via ORE_VERIFY_IR (env) or --verify-passes

The harness exits 0 only if all programs PASS, prints per-program PASS/FAIL,
records seed, RETRIES 0 (no retry-based correctness).

Corpus default: ore/tests/s0_opt_*.ore (5 adversarial) + 3 existing cases
                + optionally ore/tests/s0_lowering_*.ore
Supports --adversarial N --seed S to generate additional programs via a
seeded ORE generator that emits optimizer-sensitive shapes (LICM, GVN, LSR,
inline, const-fold edge).

Pass-boundary IR verification: harness sets ORE_VERIFY_IR=1 (and optionally
ORE_VERIFY_SEMANTICS=1); a pass producing invalid IR exits 101 (or prints
VERIFY-FAIL) and is immediately RED.
"""
import argparse, glob, os, pathlib, random, subprocess, sys, tempfile, textwrap

ROOT = pathlib.Path(__file__).resolve().parent.parent  # ore/
ORE_SH = ROOT / "tools" / "ore.sh"
CARGO = "cargo"
DEFAULT_SEED = 0x5054
RETRIES = 0

def run_cmd(cmd, cwd=ROOT, timeout=30, extra_env=None):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    try:
        p = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, "", "TIMEOUT"
    except Exception as e:
        return -1, "", str(e)

def compile_and_run(src_path, noopt=False, verify_ir=True, verify_sem=False):
    extra = {}
    if verify_ir:
        extra["ORE_VERIFY_IR"] = "1"
    if verify_sem:
        extra["ORE_VERIFY_SEMANTICS"] = "1"
    args = [str(ORE_SH)]
    if noopt:
        args.append("--noopt")
    args.extend(["--run", str(src_path)])
    rc, out, err = run_cmd(args, timeout=30, extra_env=extra)
    combined = out + err
    verify_fail = "VERIFY-FAIL" in combined or "OPT: abort" in combined
    # verification failure is exit 101 from Rust or VERIFY-FAIL lines from ORE
    return rc, out, err, verify_fail

def verify_passes_rust(src_path):
    # Rust --verify-passes: semantic bisect, requires cargo
    rc, out, err = run_cmd([CARGO, "run", "--quiet", "--", str(src_path), "--verify-passes"], timeout=40)
    combined = out + err
    return rc == 0 and "verify-passes: all phases preserved" in combined, combined

def generate_adversarial(seed, idx):
    # Deterministic optimizer-sensitive ORE program generator.
    # Shapes: LICM invariant, const-fold edge, GVN, LSR, inline, dead code
    rnd = random.Random(seed + idx * 1000003)
    n = rnd.randint(5, 80)
    k = rnd.randint(1, 7)
    c = rnd.randint(2, 9)
    # pick a shape
    shape = rnd.choice(["licm", "fold", "gvn", "inline", "dead", "lsr"])
    if shape == "licm":
        # loop with invariant k*7
        src = textwrap.dedent(f"""\
            fn work(k: int, n: int) -> int {{
                var i = 0;
                var s = 0;
                while (i < n) {{
                    var t = k * 7;
                    s = s + t + i;
                    i = i + 1;
                }}
                return s;
            }}
            fn main() -> int {{
                print(work({k}, {n}));
                print(work({k+1}, {n//2+1}));
                return 0;
            }}
        """)
    elif shape == "fold":
        # constant folding edge with INT64_MIN etc.
        a = rnd.randint(-5, 20)
        b = rnd.randint(1, 20)
        src = textwrap.dedent(f"""\
            fn main() -> int {{
                var mi = -9223372036854775807 - 1;
                print(mi);
                print(mi + 1);
                print(mi * 2);
                print(1 << 64);
                print(1 << 65);
                print(~{a});
                print({a} + {b} * 3);
                print({b} / 1);
                print({b} % 3);
                return 0;
            }}
        """)
    elif shape == "gvn":
        x = rnd.randint(1, 20)
        y = rnd.randint(1, 20)
        src = textwrap.dedent(f"""\
            fn cse(x: int, y: int) -> int {{
                var a = (x + y) * (x + y);
                var b = (x * y) + (x * y);
                var z = x + y;
                x = 100;
                var z2 = x + y;
                print(a);
                print(b);
                print(z);
                print(z2);
                return 0;
            }}
            fn main() -> int {{
                cse({x}, {y});
                cse({y}, {x});
                return 0;
            }}
        """)
    elif shape == "inline":
        v = rnd.randint(2, 9)
        src = textwrap.dedent(f"""\
            fn helper(x: int) -> int {{
                return x * 3;
            }}
            fn square(n: int) -> int {{
                return helper(n) + helper(n);
            }}
            fn main() -> int {{
                var sum = 0;
                var i = 0;
                while (i < 10) {{
                    sum = sum + square(i % {v});
                    i = i + 1;
                }}
                print(sum);
                print(helper({v}));
                print(square({v}));
                return 0;
            }}
        """)
    elif shape == "dead":
        src = textwrap.dedent(f"""\
            fn after_return(c: int) -> int {{
                if (c > 0) {{ return 10; }} else {{ return 20; }}
                var dead = 1 + 2;
                var boom = 5 / 0;
                print(dead);
                print(boom);
                return 30;
            }}
            fn unused_pure(x: int) -> int {{
                var t1 = x * 2;
                var t2 = t1 + 5;
                var t3 = 3 + 4;
                return x;
            }}
            fn main() -> int {{
                print(after_return(1));
                print(after_return(-1));
                print(unused_pure(9));
                var a = new Arr(1);
                a[0] = 7;
                print(a[0]);
                return 0;
            }}
        """)
    else: # lsr
        src = textwrap.dedent(f"""\
            fn main() -> int {{
                var i = 0;
                var sum = 0;
                while (i < {n}) {{
                    sum = sum + i * {c};
                    i = i + 1;
                }}
                print(sum);
                return 0;
            }}
        """)
    return src

def main():
    ap = argparse.ArgumentParser(description="S0.5 optimizer correctness harness: O0 vs Oopt")
    ap.add_argument("files", nargs="*", help="explicit .ore files (default: s0_opt_*.ore + 3 cases)")
    ap.add_argument("--adversarial", type=int, default=0, help="generate N adversarial programs (seeded)")
    ap.add_argument("--seed", type=int, default=DEFAULT_SEED, help="seed for adversarial generation")
    ap.add_argument("--cases", type=int, default=3, help="how many cases/*.ore to include in default corpus (0 = none)")
    ap.add_argument("--lowering", action="store_true", help="also include s0_lowering_*.ore")
    ap.add_argument("--verify-semantics", action="store_true", help="also set ORE_VERIFY_SEMANTICS=1")
    oracle = ap.add_mutually_exclusive_group()
    oracle.add_argument("--rust-oracle", action="store_true", help="require Rust pass bisect on the selected corpus")
    oracle.add_argument("--no-verify-passes", action="store_true", help="ORE-only comparison (default)")
    args = ap.parse_args()

    seed = args.seed
    random.seed(seed)

    corpus = []
    if args.files:
        for f in args.files:
            # expand globs
            if "*" in f or "?" in f:
                corpus.extend(sorted(glob.glob(f)))
            else:
                corpus.append(f)
    else:
        # default: 5 s0_opt_*.ore + N cases
        s0opts = sorted(glob.glob(str(ROOT / "tests" / "s0_opt_*.ore")))
        corpus.extend(s0opts)
        if args.cases > 0:
            # pick a stable subset of cases that are optimizer-sensitive and not in SKIP_CASES
            preferred = ["opt-fold.ore", "loop-licm.ore", "gvn.ore", "lsr-basic.ore", "opt-dead.ore", "inline-calls.ore", "strength-reduce.ore"]
            cases_dir = ROOT / "tests" / "cases"
            picked = []
            for name in preferred:
                p = cases_dir / name
                if p.exists():
                    picked.append(str(p))
                    if len(picked) >= args.cases:
                        break
            # fallback: any cases/*.ore not skipped
            if len(picked) < args.cases:
                all_cases = sorted(glob.glob(str(cases_dir / "*.ore")))
                # skip documented gaps would be filtered by ore.sh but we filter a few known large ones for stability
                for p in all_cases:
                    if p not in picked:
                        picked.append(p)
                        if len(picked) >= args.cases:
                            break
            corpus.extend(picked)
        if args.lowering:
            lowering = sorted(glob.glob(str(ROOT / "tests" / "s0_lowering_*.ore")))
            corpus.extend(lowering)
        # also include s0_opt files already counted; dedup
        corpus = sorted(set(corpus))

    # adversarial generation into temp dir
    tmpdir = None
    gen_files = []
    if args.adversarial > 0:
        tmpdir = tempfile.mkdtemp(prefix="s0_opt_adv_")
        for i in range(args.adversarial):
            src = generate_adversarial(seed, i)
            path = os.path.join(tmpdir, f"adv_{i}.ore")
            with open(path, "w") as f:
                f.write(src)
            gen_files.append(path)
        corpus.extend(gen_files)
        corpus = sorted(corpus)

    if not corpus:
        print("s0_opt_harness: no programs in corpus (need s0_opt_*.ore or --adversarial)")
        return 1

    print(f"s0_opt_harness: seed={seed} RETRIES={RETRIES} ORE_VERIFY_IR=1" + (" ORE_VERIFY_SEMANTICS=1" if args.verify_semantics else ""))
    print(f"s0_opt_harness: corpus {len(corpus)} programs ({len(gen_files)} generated adversarial)")
    # The reference frontend has different language coverage. Run it
    # only for explicitly selected differential campaigns.
    do_bisect = args.rust_oracle
    overall_fail = 0
    passed = 0
    for prog in corpus:
        name = pathlib.Path(prog).stem
        src = str(prog)
        # Existence check for generated vs corpus
        if not os.path.exists(src):
            print(f"  FAIL: {name} missing file")
            overall_fail += 1
            continue

        rc0, out0, err0, vf0 = compile_and_run(src, noopt=True, verify_ir=True, verify_sem=args.verify_semantics)
        rc_opt, out_opt, err_opt, vf_opt = compile_and_run(src, noopt=False, verify_ir=True, verify_sem=args.verify_semantics)

        structural_fail = vf0 or vf_opt
        # Equal timeouts or compiler failures cannot prove equivalence.
        semantic_ok = rc0 == 0 and rc_opt == 0 and out0 == out_opt
        bisect_ok = True
        bisect_msg = "ORE-only"
        if do_bisect:
            bisect_ok, b_out = verify_passes_rust(src)
            bisect_msg = "PASS" if bisect_ok else "FAIL"
            if not bisect_ok:
                print(b_out[-800:])

        file_pass = (not structural_fail) and semantic_ok and bisect_ok

        # Detailed per-program line
        status = "PASS" if file_pass else "FAIL"
        detail = []
        if structural_fail:
            detail.append(f"VERIFY-FAIL(O0={vf0} rc0={rc0} Oopt={vf_opt} rc_opt={rc_opt})")
        if not semantic_ok:
            # show truncation
            detail.append(f"O0_vs_Oopt diff rc0={rc0} rc_opt={rc_opt} out0_len={len(out0)} out_opt_len={len(out_opt)}")
            # first differing line
            l0 = out0.splitlines()
            lo = out_opt.splitlines()
            for i, (a,b) in enumerate(zip(l0, lo)):
                if a != b:
                    detail.append(f"line {i+1} O0={a!r} Oopt={b!r}")
                    break
            if len(l0) != len(lo):
                detail.append(f"line_count {len(l0)} vs {len(lo)}")
        if not bisect_ok:
            detail.append(f"verify-passes: {bisect_msg}")
        else:
            # still record bisect msg on pass
            pass

        print(f"  {status}: {name}  O0(rc={rc0},{len(out0.splitlines())} lines) vs Oopt(rc={rc_opt},{len(out_opt.splitlines())} lines)  verify-passes:{bisect_msg}" + (f"  [{'; '.join(detail)}]" if detail else ""))
        if "VERIFY-FAIL" in (err0+out0+err_opt+out_opt):
            # print first VERIFY-FAIL line
            for line in (err0+out0+err_opt+out_opt).splitlines():
                if "VERIFY-FAIL" in line or "OPT: abort" in line:
                    print(f"    {line[:300]}")
                    break
        if not file_pass:
            # on semantic fail, also print out diff head
            if not semantic_ok and not structural_fail:
                import difflib
                # not printing full diff to keep output small
                pass
            overall_fail += 1
        else:
            passed += 1

    print("")
    print(f"s0_opt_harness: {passed} passed, {overall_fail} failed, {len(corpus)} total  seed={seed} RETRIES={RETRIES}")
    if overall_fail == 0:
        print(f"ALL PASS: O0 == Oopt on all {len(corpus)} programs (optimizer preserves observable behavior, no VERIFY-FAIL)")
        status = 0
    else:
        print(f"FAIL: {overall_fail}/{len(corpus)} programs failed — optimizer miscompile or invalid IR (see above)")
        status = 1

    # cleanup adversarial tmp
    if tmpdir and os.path.isdir(tmpdir):
        import shutil
        try:
            shutil.rmtree(tmpdir)
        except:
            pass
    return status

if __name__ == "__main__":
    sys.exit(main())
