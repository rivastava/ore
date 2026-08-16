#!/usr/bin/env python3
"""loop_torture.py — targeted fuzzing of the loop-optimizer bug class.

The LICM incident: a conditionally-executed assignment into a mutable variable
inside a loop was hoisted to the preheader, clobbering the real initializer.
This generator attacks exactly that class: loops containing conditional
assignments, multiple definitions, nested branches, early exits, loop-carried
values, nested loops and function calls.

Each generated program is compiled twice — optimized and ORE_NOOPT — run, and
must produce byte-identical output (catches any optimizer miscompile), and
must not crash the compiler. Self-cleaning scratch dir.

Usage: fuzz/loop_torture.py [iterations] [seed]
"""
import os
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Drive the ORE-OWNED compiler (seed via ore.sh); the Rust oracle is not the
# fuzz target.
ORE = os.path.join(ROOT, "tools", "ore.sh")


I64_MAX = (1 << 63) - 1
I64_MIN_EXPR = "(-%d - 1)" % I64_MAX


def gen_trip(rng):
    """Trip-count torture (F3): loops at the analysis boundaries — step +-1/+-2,
    bounds 0/1/2/INT_MAX/INT_MIN, negative/zero starts, Cmp+BrZero header form.
    To keep execution bounded, loops with extreme bounds use a short-circuit
    break after a few iterations; the point is to exercise the trip-count
    ANALYSIS (stats), not to run long. Verified optimized==unoptimized and
    via the interpreter differential."""
    body = []
    body.append("    var acc = 0;")
    step = rng.choice([1, -1, 2, -2, 1, -1])
    start = rng.choice([0, 1, 2, -1, I64_MAX, I64_MIN_EXPR, 0, 1])
    bound = rng.choice([0, 1, 2, 3, 5, 10, I64_MAX, I64_MIN_EXPR])
    op = rng.choice(["<", ">", "<=", ">="])
    body.append("    var i = %s;" % start)
    body.append("    while (i %s %s) {" % (op, bound))
    body.append("        acc = acc + 1;")
    body.append("        if (acc == 5) { break; }")
    body.append("        i = i + %d;" % step)
    body.append("    }")
    body.append("    print(acc);")
    body.append("    print(i);")
    if rng.random() < 0.6:
        c = rng.choice([2, 3, -1, -2])
        body.append("    print(i * %d);" % c)
    body.append("    return 0;")
    return "\nfn main() -> int {\n" + "\n".join(body) + "\n}\n"


def gen(rng):
    """Return a random program in the dangerous loop pattern class."""
    fns = []
    for k in range(rng.randint(0, 2)):
        fns.append("fn helper%d(x: int) -> int { return x * %d + %d; }" % (
            k, rng.randint(1, 3), rng.randint(-5, 5)))
    body = []
    body.append("    var acc = %d;" % rng.randint(0, 10))
    body.append("    var i = %d;" % rng.randint(0, 3))
    body.append("    var flag = %d;" % rng.choice([0, 1]))
    body.append("    var t = %d;" % rng.randint(-3, 3))
    bound = rng.randint(4, 30)
    body.append("    while (i < %d) {" % bound)
    # conditional assignment into a mutable variable (the LICM class)
    body.append("        var r = i * %d + %d;" % (rng.randint(2, 5), rng.randint(0, 9)))
    if fns:
        body.append("        var h = helper0(r);")
        body.append("        r = h;")
    body.append("        if (r %% %d != 0) { acc = acc + 1; }" % rng.randint(2, 4))
    body.append("        if (i == %d) { acc = acc - 2; }" % rng.randint(1, bound - 1))
    # multiple definitions of the same variable in different branches
    body.append("        if (i > %d) { flag = 1; } else { flag = 0; }" % rng.randint(1, bound - 1))
    body.append("        if (flag == 1) { t = t + i; }")
    body.append("        i = i + 1;")
    # nested loop with its own conditional writes
    if rng.random() < 0.5:
        body.append("        var j = 0;")
        body.append("        while (j < 3) {")
        body.append("            if (j == 1) { acc = acc + j; }")
        body.append("            t = t - 1;")
        body.append("            j = j + 1;")
        body.append("        }")
    body.append("    }")
    # second loop with early exit
    if rng.random() < 0.5:
        body.append("    var k = 0;")
        body.append("    while (k < 10) {")
        body.append("        if (k == %d) { k = 100; }" % rng.randint(1, 8))
        body.append("        acc = acc + k;")
        body.append("        k = k + 1;")
        body.append("    }")
    body.append("    print(acc);")
    body.append("    print(flag);")
    body.append("    print(t);")
    body.append("    return 0;")
    src = "\n".join(fns)
    src += "\nfn main() -> int {\n" + "\n".join(body) + "\n}\n"
    return src


def main():
    iters = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    rng = random.Random(seed)
    scratch = tempfile.mkdtemp(prefix="ore-loop-torture.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        fails = 0
        for it in range(iters):
            src = gen(rng)
            if it % 2 == 0:
                src = gen_trip(rng)
            path = os.path.join(scratch, "t.ore")
            with open(path, "w") as f:
                f.write(src)
            # optimized (ore.sh --run; nonzero exit is main's return, not a
            # failure — stdout equality is the semantic contract)
            r1 = subprocess.run([ORE, "--run", path], capture_output=True, text=True)
            if r1.returncode != 0 and "compile failed" in r1.stderr:
                fails += 1
                print("CRASH(opt) seed=%d iter=%d rc=%d:\n%s" % (seed, it, r1.returncode, src))
                continue
            # unoptimized
            r2 = subprocess.run([ORE, "--noopt", "--run", path],
                                capture_output=True, text=True)
            if r2.returncode != 0 and "compile failed" in r2.stderr:
                fails += 1
                print("CRASH(noopt) seed=%d iter=%d:\n%s" % (seed, it, src))
                continue
            if r1.stdout != r2.stdout:
                fails += 1
                print("MISCOMPILE seed=%d iter=%d\nopt:    %r\nnoopt:  %r\n%s"
                      % (seed, it, r1.stdout, r2.stdout, src))
                continue
            if fails > 10:
                print("aborting after 10 failures")
                break
        print("loop torture: %d programs, %d failures" % (iters, fails))
        return 1 if fails else 0
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
