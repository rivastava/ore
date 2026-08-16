#!/usr/bin/env python3
"""ore fuzzer: generates random ore programs, checks the compiler never crashes
and that optimized vs unoptimized binaries agree.

Generates functions, control flow, arithmetic, structs, enums and strings.
Usage: fuzz/fuzz.py [iterations] [seed]

Every generated while-loop is bounded by a fresh counter that increments in
the body, so all generated programs terminate. Programs are checked two ways:
optimized output must equal unoptimized output, and the ORE IR semantic
interpreter (seed --check) must agree with native execution.
"""
import random
import shutil
import subprocess
import sys
import os
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Drive the ORE-OWNED compiler (seed via ore.sh) — the Rust oracle is no
# longer the fuzz target. --run links+executes; ORE_NOOPT=1 disables opt.
ORE = [os.path.join(ROOT, "tools", "ore.sh"), "--run"]
ORE_NOOPT = [os.path.join(ROOT, "tools", "ore.sh"), "--noopt", "--run"]
# ORE IR semantic interpreter: seed --check runs interp.ore on the lowered
# program. stdout is the interp's program output (must equal native).
ORE_CHECK = [os.path.join(ROOT, "seed", "obecir"), "--check"]


class Gen:
    def __init__(self, rng):
        self.rng = rng
        self.fn_counter = 0
        self.var_counter = 0
        self.depth = 0
        self.structs = []  # (name, [field names])
        self.enums = []  # (name, [(variant, nfields)])
        self.strs = ["\"a\"", "\"hello\"", "\"xyz\"", "\"\"", "\"0\"", "\"  \""]

    def intlit(self):
        c = self.rng.randrange(6)
        if c == 0:
            return str(self.rng.randint(-1000000, 1000000))
        if c == 1:
            return str(self.rng.choice([0, 1, -1, 2, 7, 255, 4095, 4096, 65536, 1 << 62, -(1 << 62)]))
        if c == 2:
            # decimal-only (the ORE lexer has no hex literal support)
            return str(self.rng.choice([0x0f0f0f0f, 0xff00ff00ff00ff00, 0x7fffffffffffffff, 0xaaaaaaaaaaaaaaaa]))
        if c == 3:
            return str(self.rng.choice([100, -100, 3, 5, 9, 8, 16, 1024, 1000000]))
        if c == 4:
            return str(self.rng.randint(-1000, 1000))
        return str(self.rng.choice([2, 4, 32, 64, 256, 100000]))

    def vexpr(self, ctx):
        if not ctx["vars"]:
            return "0"
        return ctx["vars"][self.rng.randrange(len(ctx["vars"]))][1]

    def expr(self, ctx):
        if self.depth > 4 or ctx["stack"] < 1:
            return self.vexpr(ctx)
        self.depth += 1
        try:
            k = self.rng.random()
            if k < 0.2:
                r = self.intlit()
            elif k < 0.35 and ctx["vars"]:
                r = self.vexpr(ctx)
            elif k < 0.55:
                a = self.expr(ctx)
                b = self.expr(ctx)
                op = self.rng.choice(["+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>"])
                r = f"({a} {op} {b})"
            elif k < 0.7:
                a = self.expr(ctx)
                b = self.expr(ctx)
                op = self.rng.choice(["<", "<=", ">", ">=", "==", "!="])
                r = f"({a} {op} {b})"
            elif k < 0.8:
                a = self.expr(ctx)
                op = self.rng.choice(["&&", "||"])
                b = self.expr(ctx)
                r = f"({a} {op} {b})"
            elif k < 0.88:
                a = self.expr(ctx)
                op = self.rng.choice(["+", "-", "~", "!"])
                r = f"({op}{a})"
            elif k < 0.93 and self.structs and ctx["vars"]:
                name = self.rng.choice(self.structs)[0]
                args = [self.expr(ctx) for _ in range(self.rng.randint(1, 3))]
                r = f"{name}({', '.join(args)})"
            elif k < 0.97 and self.enums and ctx["vars"]:
                ename = self.rng.choice(self.enums)
                v, nf = self.rng.choice(ename[1])
                if nf == 0:
                    r = v
                else:
                    args = [self.expr(ctx) for _ in range(nf)]
                    r = f"{v}({', '.join(args)})"
            elif k < 0.99 and ctx["vars"]:
                v = self.vexpr(ctx)
                r = f"int({v})"
            else:
                r = self.strs[self.rng.randrange(len(self.strs))]
            return r
        finally:
            self.depth -= 1

    def stmt(self, ctx):
        k = self.rng.random()
        if k < 0.3 and ctx["stack"] < 26:
            name = f"v{self.var_counter}"
            self.var_counter += 1
            ctx["vars"].append((name, name))
            ctx["stack"] += 1
            return f"    var {name} = {self.expr(ctx)};"
        if k < 0.45 and ctx["stack"] > 0:
            v = ctx["vars"][self.rng.randrange(len(ctx["vars"]))][1]
            return f"    {v} = {self.expr(ctx)};"
        if k < 0.55:
            return f"    print({self.expr(ctx)});"
        if k < 0.7:
            cond = self.expr(ctx)
            body = self.stmt_block(dict(ctx), self.rng.randint(1, 3))
            return f"    if ({cond}) {{\n{body}\n    }}"
        if k < 0.85:
            # bounded while-loop: a fresh counter increments in the body and
            # the condition compares it to a small constant, so the loop is
            # guaranteed to terminate (no break in ORE).
            cn = f"c{self.var_counter}"
            self.var_counter += 1
            bound = self.rng.randint(1, 4)
            ctxc = dict(ctx)
            ctxc["vars"] = list(ctx["vars"]) + [(cn, cn)]
            ctxc["stack"] += 1
            body = self.stmt_block(ctxc, self.rng.randint(1, 3))
            return (f"    var {cn} = 0;\n"
                    f"    while ({cn} < {bound}) {{\n"
                    f"        {cn} = {cn} + 1;\n{body}\n    }}")
        if self.enums and ctx["vars"]:
            ename = self.rng.choice(self.enums)
            arms = []
            for v, nf in ename[1]:
                binds = []
                args = []
                for _ in range(nf):
                    b = f"m{self.var_counter}"
                    self.var_counter += 1
                    binds.append(b)
                    args.append(b)
                arms.append(f"{v}({', '.join(args)}) => {{ print({self.expr(ctx)}); }}")
            subj = self.vexpr(ctx)
            return f"    match ({subj}) {{\n        {', '.join(arms)}\n    }}"
        return "    print(0);"

    def stmt_block(self, ctx, n):
        return "\n".join(self.stmt(ctx) for _ in range(n))

    def decls(self):
        out = []
        # structs
        for i in range(self.rng.randint(0, 2)):
            name = f"S{self.fn_counter}{i}"
            nf = self.rng.randint(1, 3)
            fields = ", ".join(f"{name.lower()}_{j}: int" for j in range(nf))
            out.append(f"struct {name} {{ {fields} }}")
            self.structs.append((name, nf))
        # enums
        for i in range(self.rng.randint(0, 2)):
            name = f"E{self.fn_counter}{i}"
            nv = self.rng.randint(2, 4)
            variants = []
            for j in range(nv):
                if self.rng.random() < 0.5:
                    variants.append((f"V{self.fn_counter}_{j}", 0))
                else:
                    variants.append((f"V{self.fn_counter}_{j}", 1))
            vs = ", ".join(
                f"{v}(x{self.fn_counter}_{j}: int)" if nf else v
                for j, (v, nf) in enumerate(variants)
            )
            out.append(f"enum {name} {{ {vs} }}")
            self.enums.append((name, variants))
        return out

    def fn(self):
        self.fn_counter += 1
        name = f"f{self.fn_counter}"
        ctx = {"vars": [("x", "x")], "stack": 1}
        body = self.stmt_block(ctx, self.rng.randint(2, 8))
        ret = ctx["vars"][self.rng.randrange(len(ctx["vars"]))][1] if ctx["vars"] else "0"
        return f"fn {name}(x: int) -> int {{\n{body}\n    return {ret};\n}}"


def run(args, env=None, timeout=120):
    e = dict(os.environ)
    if env:
        e.update(env)
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=e)
    except subprocess.TimeoutExpired:
        return None


def main():
    iters = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    rng = random.Random(seed)
    g = Gen(rng)
    crashes = 0
    miscompiles = 0
    # one scratch dir for the whole run, removed at the end (no /tmp churn)
    work = tempfile.mkdtemp(prefix="ore-fuzz.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        _main(work, rng, g, iters, seed, crashes, miscompiles)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _main(work, rng, g, iters, seed, crashes, miscompiles):
    for i in range(iters):
        decls = g.decls()
        nfns = rng.randint(1, 4)
        src = "\n".join(decls)
        src += "\n" + "\n".join(g.fn() for _ in range(nfns))
        src += f"\nfn main() -> int {{ return f1({rng.choice([0, 1, 7, -3, 100, 4096, -999999])}); }}"
        path = os.path.join(work, "prog.ore")
        with open(path, "w") as f:
            f.write(src)
        opt = run(ORE + [path])
        if opt is None:
            crashes += 1
            print(f"[{i}] TIMEOUT (opt) seed={seed}")
            open(os.path.join(work, "timeout.ore"), "w").write(src)
            continue
        if opt.returncode != 0:
            if "panic" in opt.stderr.lower() or "thread '" in opt.stderr:
                crashes += 1
                print(f"[{i}] PANIC:\n{opt.stderr[:400]}")
                open(os.path.join(work, "panic.ore"), "w").write(src)
            continue
        noopt = run(ORE_NOOPT + [path])
        if noopt is None:
            crashes += 1
            print(f"[{i}] TIMEOUT (noopt)")
            continue
        if opt.stdout != noopt.stdout:
            miscompiles += 1
            print(f"[{i}] MISCOMPILE (opt != noopt):")
            print(src[:900])
            print("--- opt:", opt.stdout[:300])
            print("--- noopt:", noopt.stdout[:300])
            open(os.path.join(work, "miscompile.ore"), "w").write(src)
        # ORE IR semantic interpreter differential: interp output must equal
        # native output. Runs seed --check (interp.ore) on the lowered program.
        interp = run(ORE_CHECK + [path])
        if interp is not None and interp.returncode != 0:
            miscompiles += 1
            print(f"[{i}] INTERP DIFF seed={seed}:")
            print(interp.stderr[-400:])
            print(src[:600])
            open(os.path.join(work, "interp-diff.ore"), "w").write(src)
        elif interp is not None and interp.stdout != opt.stdout:
            miscompiles += 1
            print(f"[{i}] INTERP/NATIVE MISMATCH seed={seed}:")
            print("--- interp:", interp.stdout[:300])
            print("--- native:", opt.stdout[:300])
            print(src[:600])
            open(os.path.join(work, "interp-diff.ore"), "w").write(src)
    print(f"done: {iters} programs, {crashes} crashes/panics, {miscompiles} miscompiles")
    sys.exit(1 if (crashes or miscompiles) else 0)


if __name__ == "__main__":
    main()
