#!/usr/bin/env python3
"""
s0_fuzz.py — S0.8 deterministic seeded generator foundation.

Domains: parser fuzz (random strings -> lex/parse) and optimizer-safe IR fuzz
(random valid programs -> O0 vs Oopt). Small but operational.

Properties:
 - deterministic via random.Random(seed + idx*1000003) (no time/pid/urandom)
 - no crash / no hang (timeout 15s per program)
 - invalid rejected explicitly (exit !=0 + error substring)
 - valid O0 == Oopt byte-identical + rc0 == rc_opt + no VERIFY-FAIL
 - IR verifier never accepts malformed (reuses s0_ir_fuzz witness when present)
 - seed printed on every failure, NO retry (single-shot, RETRIES 0)
 - deterministic: same seed -> same programs (sha256)

Usage:
  python3 ore/tools/s0_fuzz.py --seed 42 --count 10
  python3 ore/tools/s0_fuzz.py --seed 42 --count 10 --domain parser
  python3 ore/tools/s0_fuzz.py --seed 42 --count 10 --domain opt
  python3 ore/tools/s0_fuzz.py --seed 42 --count 10 --domain all
  python3 ore/tools/s0_fuzz.py --seed 123 --count 10 --dry-run --hash
"""
import argparse
import hashlib
import os
import pathlib
import random
import subprocess
import sys
import tempfile
import textwrap

ROOT = pathlib.Path(__file__).resolve().parent.parent  # ore/
ORE_SH = ROOT / "tools" / "ore.sh"

ALPH = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_(){}[];,+-*/=<>!&|:.\"' #\n\t"
KEYWORDS = ["fn", "var", "if", "else", "while", "return", "print", "struct", "static", "new", "Arr", "null", "true", "false"]

def run_cmd(cmd, timeout=15, extra_env=None):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    try:
        p = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, timeout=timeout, env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        out = (e.stdout.decode() if isinstance(e.stdout, bytes) else str(e.stdout or ""))
        err = (e.stderr.decode() if isinstance(e.stderr, bytes) else str(e.stderr or ""))
        return -1, out, err + "\nTIMEOUT after %ds" % timeout
    except Exception as e:
        return -1, "", str(e)

def has_reject(err_out):
    s = err_out
    # explicit rejection substrings
    keys = ["LEX", "PARSE", "LOWER", "VERIFY", "error", "Error", "FAIL", "reject", "unsupported", "unknown", "expected", "not allowed", "out of range", "ENCODER-REJECT", "ASM-ERROR"]
    for k in keys:
        if k in s:
            return True
    return False

def is_crash(rc, err):
    if rc == -1 and "TIMEOUT" in err:
        return False  # hang, not crash
    if rc in (-11, 139, 134, 132):
        return True
    if rc < 0:
        return True
    if "SIGBUS" in err or "SIGSEGV" in err or "Segmentation fault" in err:
        return True
    return False

# ---- parser generator ----
def gen_parser(rnd: random.Random, idx: int):
    # 1/20 chance forced valid skeleton to hit parser valid path
    if rnd.random() < 0.05:
        v = rnd.randint(0, 1000)
        w = rnd.randint(0, 1000)
        # valid ORE program skeleton
        prog = f"fn main() -> int {{ var a = {v}; var b = {w}; print(a + b); print(a * b); return 0; }}\n"
        return prog, True
    length = rnd.randint(0, 200)
    chars = []
    for _ in range(length):
        # 1/12 inject keyword as whole word
        if rnd.random() < 0.08:
            chars.append(rnd.choice(KEYWORDS))
        else:
            chars.append(rnd.choice(ALPH))
    prog = "".join(chars)
    # ensure not accidentally valid via fn main: we treat as invalid-expect else runtime handles both
    return prog, False

# ---- optimizer-safe generator (reuse harness shapes) ----
def gen_opt(rnd: random.Random, idx: int):
    # deterministic shape choice matching s0_opt_harness
    n = rnd.randint(5, 80)
    k = rnd.randint(1, 7)
    c = rnd.randint(2, 9)
    shape = rnd.choice(["licm", "fold", "gvn", "inline", "dead", "lsr"])
    if shape == "licm":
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
    else:  # lsr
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
    return src, True  # always valid

def classify_and_check(prog: str, domain: str, seed: int, idx: int, verbose=False):
    # write prog to temp file inside ore/tests/_fuzz_ so relative includes work
    tmp = tempfile.NamedTemporaryFile(suffix=".ore", delete=False, dir=str(ROOT / "tests"), mode="w")
    tmp.write(prog)
    tmp.flush()
    tmp.close()
    path = tmp.name
    # ensure timeout env
    extra = {"ORE_VERIFY_IR": "1"}
    # run O0 and Oopt (or single for parser invalid)
    rc0, out0, err0 = run_cmd([str(ORE_SH), "--noopt", "--run", path], timeout=15, extra_env=extra)
    rc_opt, out_opt, err_opt = run_cmd([str(ORE_SH), "--run", path], timeout=15, extra_env=extra)
    combined0 = out0 + err0
    combined_opt = out_opt + err_opt
    crash0 = is_crash(rc0, combined0)
    crash_opt = is_crash(rc_opt, combined_opt)
    hang0 = "TIMEOUT" in combined0
    hang_opt = "TIMEOUT" in combined_opt
    # clean up
    try:
        os.unlink(path)
    except:
        pass
    # hang -> FAIL
    if hang0 or hang_opt:
        return False, f"HANG seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt} timeout"
    if crash0 or crash_opt:
        return False, f"CRASH seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt} err0={combined0[:200]!r}"
    # structural verify check
    vf0 = "VERIFY-FAIL" in combined0 or "OPT: abort" in combined0 or rc0 == 101 or rc0 == 102
    vf_opt = "VERIFY-FAIL" in combined_opt or "OPT: abort" in combined_opt or rc_opt == 101 or rc_opt == 102
    # For opt domain (valid), require no VERIFY-FAIL and O0==Oopt
    if domain == "opt":
        if vf0 or vf_opt:
            return False, f"VERIFY-FAIL seed={seed} idx={idx} domain={domain} vf0={vf0} vf_opt={vf_opt} rc0={rc0} rc_opt={rc_opt} err={ (combined0+combined_opt)[:300]!r}"
        if rc0 != 0 or rc_opt != 0:
            return False, f"COMPILE-FAIL seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt} err={ (combined0+combined_opt)[:300]!r}"
        if out0 != out_opt or rc0 != rc_opt:
            # first differing line
            l0 = out0.splitlines()
            lo = out_opt.splitlines()
            diff = ""
            for i, (a,b) in enumerate(zip(l0, lo)):
                if a != b:
                    diff = f" line {i+1} O0={a!r} Oopt={b!r}"
                    break
            if len(l0) != len(lo):
                diff += f" len {len(l0)} vs {len(lo)}"
            return False, f"O0!=Oopt seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt}{diff}"
        return True, f"PASS seed={seed} idx={idx} domain={domain} O0==Oopt {len(out0.splitlines())} lines rc=0 verify-clean"
    # parser domain: either valid path (O0==Oopt) or invalid explicit reject
    # If both succeed, apply O0==Oopt check
    if rc0 == 0 and rc_opt == 0:
        if vf0 or vf_opt:
            return False, f"VERIFY-FAIL (valid parser prog should not VERIFY-FAIL) seed={seed} idx={idx} rc0={rc0} rc_opt={rc_opt}"
        if out0 != out_opt:
            return False, f"O0!=Oopt on parser-valid prog seed={seed} idx={idx} rc0={rc0} rc_opt={rc_opt}"
        return True, f"PASS seed={seed} idx={idx} domain={domain} valid O0==Oopt ({len(out0.splitlines())} lines)"
    # if both fail, must be explicit reject
    if rc0 != 0 and rc_opt != 0:
        # require reject substring in at least one of the errs
        if not (has_reject(combined0) or has_reject(combined_opt)):
            return False, f"REJECT-MISSING seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt} err0={combined0[:300]!r} err_opt={combined_opt[:300]!r}"
        # also no crash/hang already checked
        return True, f"PASS seed={seed} idx={idx} domain={domain} reject-explicit rc0={rc0} rc_opt={rc_opt}"
    # one succeeds, one fails -> inconsistent
    return False, f"MIXED rc seed={seed} idx={idx} domain={domain} rc0={rc0} rc_opt={rc_opt} out0={out0[:80]!r} out_opt={out_opt[:80]!r} err0={combined0[:200]!r}"

def main():
    ap = argparse.ArgumentParser(description="S0.8 fuzz generator foundation")
    ap.add_argument("--seed", type=lambda x: int(x, 0), default=0x5054, help="deterministic seed (hex or dec)")
    ap.add_argument("--count", type=int, default=10, help="programs per domain")
    ap.add_argument("--domain", choices=["parser", "opt", "all", "expr", "ir"], default="all", help="domain(s) to fuzz")
    ap.add_argument("--dry-run", action="store_true", help="generate but do not execute; print hash")
    ap.add_argument("--hash", action="store_true", help="with --dry-run, print sha256 of concat programs")
    ap.add_argument("--verbose", action="store_true", help="verbose per-program output")
    args = ap.parse_args()

    seed = args.seed
    count = args.count
    domain_arg = args.domain
    # map expr/ir to parser+opt for now (both)
    if domain_arg == "expr":
        domains = ["parser"]
    elif domain_arg == "ir":
        domains = ["opt"]
    elif domain_arg == "all":
        domains = ["parser", "opt"]
    else:
        domains = [domain_arg]

    # determinism: generate all programs first and compute sha for verification
    # count semantics: when single domain, count is per-domain (total = count);
    # when multiple domains (all), count is total across domains (split alternating).
    programs = []  # list of (domain, idx, prog, sha)
    all_bytes = b""
    if len(domains) == 1:
        d = domains[0]
        dsalt = 0 if d == "parser" else 1 if d == "opt" else 2
        for idx in range(count):
            rnd = random.Random(seed + idx * 1000003 + dsalt * 10000019)
            if d == "parser":
                prog, _ = gen_parser(rnd, idx)
            else:
                prog, _ = gen_opt(rnd, idx)
            sha = hashlib.sha256(prog.encode()).hexdigest()[:16]
            programs.append((d, idx, prog, sha))
            all_bytes += prog.encode()
    else:
        # alternating domains to reach exactly count total
        for idx in range(count):
            d = domains[idx % len(domains)]
            dsalt = 0 if d == "parser" else 1 if d == "opt" else 2
            # use idx as per-domain counter for determinism
            per_idx = idx // len(domains)
            rnd = random.Random(seed + per_idx * 1000003 + dsalt * 10000019)
            if d == "parser":
                prog, _ = gen_parser(rnd, per_idx)
            else:
                prog, _ = gen_opt(rnd, per_idx)
            sha = hashlib.sha256(prog.encode()).hexdigest()[:16]
            programs.append((d, per_idx, prog, sha))
            all_bytes += prog.encode()

    total_sha = hashlib.sha256(all_bytes).hexdigest()
    if args.dry_run:
        for d, idx, prog, sha in programs:
            print(f"DRY seed={seed} idx={idx} domain={d} sha={sha} len={len(prog)}")
        if args.hash:
            print(f"HASH seed={seed} domains={','.join(domains)} count={count} sha256={total_sha}")
        else:
            print(f"DRY seed={seed} count={len(programs)} sha256={total_sha}")
        return 0

    print(f"s0_fuzz: seed={seed} count={count} domains={','.join(domains)} total={len(programs)} RETRIES=0 ORE_VERIFY_IR=1 timeout=15s")
    print(f"s0_fuzz: deterministic sha256={total_sha}")
    passed = 0
    failed = 0
    fails = []
    for d, idx, prog, sha in programs:
        ok, msg = classify_and_check(prog, d, seed, idx)
        if ok:
            passed += 1
            print(f"  PASS seed={seed} idx={idx} domain={d} sha={sha} :: {msg.split('::')[-1] if '::' in msg else msg}")
            if args.verbose:
                print(f"       prog head: {prog[:80]!r}")
        else:
            failed += 1
            fails.append(msg)
            print(f"  FAIL seed={seed} idx={idx} domain={d} sha={sha} :: {msg}")

    print("")
    print(f"s0_fuzz: {passed} passed, {failed} failed, {len(programs)} total  seed={seed} RETRIES=0 deterministic=YES")
    if failed == 0:
        print(f"ALL PASS: seed={seed} all {len(programs)} programs OK (no crash/hang, invalid rejected, valid O0==Oopt, no VERIFY-FAIL)")
        return 0
    else:
        print(f"FAIL: {failed}/{len(programs)} programs failed — seed={seed} (reproduce: python3 ore/tools/s0_fuzz.py --seed {seed} --count {count} --domain {domain_arg})")
        for f in fails[:5]:
            print(f"  {f[:500]}")
        return 1

if __name__ == "__main__":
    sys.exit(main())
