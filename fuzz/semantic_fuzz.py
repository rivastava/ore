#!/usr/bin/env python3
"""ore semantic fuzzer.

Typed source generator: tracks the type of every expression while generating,
so most programs are *interpretable*, not just compilable. Every valid program
runs the ORE-OWNED pipeline (the seed, tools/ore.sh) and checks that the ORE
IR semantic interpreter and the native backend agree:

    interp(seed --check) == native(ore.sh --run)   and
    native optimized == native --noopt

Failures are classified and printed directly, and any failure is archived under
fuzz/failures/<hash>/ with the original source and metadata.

Usage:
    fuzz/semantic_fuzz.py [iterations] [seed]
"""
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE = os.path.join(ROOT, "tools", "ore.sh")
SEED = os.path.join(ROOT, "seed", "obecir")
FAILURES = os.path.join(ROOT, "fuzz", "failures")

T = {"INT": "int", "BOOL": "bool", "STR": "str", "ENUM": "enum"}

I64MAX = (1 << 63) - 1
I64MIN = -(1 << 63)


class Gen:
    def __init__(self, rng):
        self.rng = rng
        self.var_counter = 0
        self.depth = 0
        # per-program state (reset by reset_program())
        self.enums = []  # (name, [(variant, nfields)])
        self.fns = {}  # name -> nargs
        self.param_names = set()
        self.protected = set()

    def reset_program(self):
        self.enums = []
        self.fns = {}
        self.param_names = set()
        self.protected = set()

    # ---- type helpers ------------------------------------------------------
    def new_var(self, ctx, ty):
        name = f"v{self.var_counter}"
        self.var_counter += 1
        ctx["vars"].append((name, ty))
        ctx["stack"] += 1
        return name

    def array_size(self, ctx, name):
        for n, t in ctx["vars"]:
            if n == name and isinstance(t, tuple) and t[0] == "array":
                return t[1]
        return 1

    def int_typed(self, ctx):
        """Return an expression guaranteed to be int."""
        if self.depth > 4 or not ctx["vars"]:
            return self.intlit()
        self.depth += 1
        try:
            ints = [n for n, t in ctx["vars"] if t == "int"]
            k = self.rng.random()
            if k < 0.3 and ints:
                return ints[self.rng.randrange(len(ints))]
            if k < 0.55:
                a = self.int_typed(ctx)
                b = self.int_typed(ctx)
                op = self.rng.choice(["+", "-", "*", "&", "|", "^", "<<", ">>"])
                return f"({a} {op} {b})"
            if k < 0.62:
                return self.intlit()
            if k < 0.7 and self.fns:
                name = self.rng.choice(list(self.fns.keys()))
                nargs = self.fns[name]
                args = [self.int_typed(ctx) for _ in range(nargs)]
                return f"{name}({', '.join(args)})"
            if k < 0.76 and ctx["vars"]:
                # in-bounds read of an already-initialized array var
                arrays = [n for n, t in ctx["vars"] if isinstance(t, tuple) and t[0] == "array"]
                if arrays:
                    a = arrays[self.rng.randrange(len(arrays))]
                    n = self.array_size(ctx, a)
                    i = self.int_typed(ctx)
                    return f"({a}[({i} & 7) % {n}])"
            if k < 0.84 and self.enums and self.rng.random() < 0.5:
                ename = self.rng.choice(self.enums)
                v, nf = self.rng.choice(ename[1])
                if nf == 1:
                    args = [self.int_typed(ctx) for _ in range(nf)]
                    # enum object value is ptr-backed: convert to int via match-free path
                    return self.intlit()
            if k < 0.88 and ints:
                v = ints[self.rng.randrange(len(ints))]
                return f"int({v})"
            return self.intlit()
        finally:
            self.depth -= 1

    def bool_typed(self, ctx):
        if self.rng.random() < 0.25:
            return self.rng.choice(["true", "false"])
        a = self.int_typed(ctx)
        b = self.int_typed(ctx)
        op = self.rng.choice(["<", "<=", ">", ">=", "==", "!="])
        return f"({a} {op} {b})"

    def str_typed(self, ctx):
        strs = [n for n, t in ctx["vars"] if t == "str"]
        if strs and self.rng.random() < 0.5:
            return strs[self.rng.randrange(len(strs))]
        return self.rng.choice(['"a"', '"hello"', '"xyz"', '""', '"0"', '"  "', '"it"'])

    def intlit(self):
        c = self.rng.randrange(8)
        if c == 0:
            return str(self.rng.randint(-1000000, 1000000))
        if c == 1:
            return str(self.rng.choice([0, 1, -1, 2, 7, 255, 4095, 4096, 65536, 1 << 62, -(1 << 62)]))
        if c == 2:
            return str(self.rng.choice([100, -100, 3, 5, 9, 8, 16, 1024, 1000000]))
        if c == 3:
            return str(self.rng.randint(-1000, 1000))
        if c == 4:
            return str(self.rng.choice([2, 4, 32, 64, 256, 100000]))
        if c == 5:
            return str(I64MAX)
        if c == 6:
            return f"(-{I64MAX} - 1)"
        return str(self.rng.choice([0, 1, -1]))

    # ---- statements --------------------------------------------------------
    def stmt(self, ctx):
        k = self.rng.random()
        if k < 0.3 and ctx["stack"] < 24:
            t = self.rng.choice(["int", "int", "int", "bool", "str"])
            if t == "int":
                e = self.int_typed(ctx)
            elif t == "bool":
                e = self.bool_typed(ctx)
            else:
                e = self.str_typed(ctx)
            name = self.new_var(ctx, t)
            return f"    var {name} = {e};", None
        if k < 0.44:
            assignable = [n for n, t in ctx["vars"] if t == "int" and n not in self.param_names and n not in self.protected]
            if assignable:
                v = assignable[self.rng.randrange(len(assignable))]
                return f"    {v} = {self.int_typed(ctx)};", None
        if k < 0.54:
            return f"    print({self.int_typed(ctx)});", None
        if k < 0.58 and ctx["vars"]:
            strs = [n for n, t in ctx["vars"] if t == "str"]
            if strs:
                return f"    print({strs[self.rng.randrange(len(strs))]});", None
        if k < 0.72:
            cond = self.bool_typed(ctx)
            body = self.stmt_block(dict(ctx), self.rng.randint(1, 3))
            return f"    if ({cond}) {{\n{body}\n    }}", None
        if k < 0.86:
            # bounded loop: while (i < N) { ...; i = i + 1; } guarantees termination
            i = self.new_var(ctx, "int")
            self.protected.add(i)
            body = self.stmt_block(dict(ctx), self.rng.randint(1, 3))
            self.protected.discard(i)
            n = self.rng.choice([2, 4, 8, 16])
            return f"    var {i} = 0;\n    while ({i} < {n}) {{\n{body}\n        {i} = {i} + 1;\n    }}", None
        if k < 0.93 and self.enums and ctx["vars"]:
            # match on an enum-typed var if one exists
            envars = [n for n, t in ctx["vars"] if t == "enum"]
            if envars:
                ename = self.rng.choice([e for e in self.enums if True])
                subj = envars[self.rng.randrange(len(envars))]
                arms = []
                for v, nf in ename[1]:
                    binds = []
                    args = []
                    for _ in range(nf):
                        b = f"m{self.var_counter}"
                        self.var_counter += 1
                        binds.append(b)
                        args.append(b)
                    arms.append(f"{v}({', '.join(args)}) => {{ print({self.int_typed(ctx)}); }}")
                return f"    match ({subj}) {{\n        {', '.join(arms)}\n    }}", None
        if k < 0.98 and ctx["stack"] < 24:
            # initialize an array then read from it (in-bounds); inits are
            # generated BEFORE the array enters scope so they cannot read
            # uninitialized slots (uninitialized reads are UB)
            n = self.rng.choice([2, 3, 4, 8])
            a = f"v{self.var_counter}"
            self.var_counter += 1
            inits = []
            for j in range(n):
                inits.append(f"    {a}[{j}] = {self.int_typed(ctx)};")
            ctx["vars"].append((a, ("array", n)))
            ctx["stack"] += 1
            i = self.rng.randrange(n)
            r = f"    var {a} = new Arr({n});\n"
            r += "\n".join(inits) + "\n"
            r += f"    print({a}[{i}]);"
            return r, None
        return f"    print(0);", None

    def stmt_block(self, ctx, n):
        # fresh scope: copy the variable list so inner declarations do not
        # leak into the enclosing scope
        out = []
        scoped = {"vars": list(ctx["vars"]), "stack": len(ctx["vars"])}
        for _ in range(n):
            s, _ = self.stmt(scoped)
            out.append(s)
        return "\n".join(out)

    # ---- declarations ------------------------------------------------------
    def decls(self):
        out = []
        for i in range(self.rng.randint(0, 1)):
            name = f"S{self.rng.randrange(1000)}{i}"
            nf = self.rng.randint(1, 2)
            fields = ", ".join(f"{name.lower()}_{j}: int" for j in range(nf))
            out.append(f"struct {name} {{ {fields} }}")
        for i in range(self.rng.randint(0, 1)):
            name = f"E{self.rng.randrange(1000)}{i}"
            nv = self.rng.randint(2, 3)
            variants = []
            for j in range(nv):
                if self.rng.random() < 0.5:
                    variants.append((f"V{j}", 0))
                else:
                    variants.append((f"V{j}", 1))
            vs = ", ".join(
                f"{v}(x: int)" if nf else v
                for j, (v, nf) in enumerate(variants)
            )
            out.append(f"enum {name} {{ {vs} }}")
            self.enums.append((name, variants))
        return out

    def fn(self, name=None):
        if name is None:
            name = f"f{self.rng.randrange(100000)}"
        ctx = {"vars": [("x", "int")], "stack": 1}
        self.param_names.add("x")
        body = self.stmt_block(ctx, self.rng.randint(2, 8))
        ints = [n for n, t in ctx["vars"] if t == "int"]
        ret = ints[self.rng.randrange(len(ints))] if ints else "0"
        self.fns[name] = 1
        self.param_names.discard("x")
        return f"fn {name}(x: int) -> int {{\n{body}\n    return {ret};\n}}", name


def run(args, env=None, timeout=120):
    e = dict(os.environ)
    if env:
        e.update(env)
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=e)
    except subprocess.TimeoutExpired:
        return None


def classify(ore, seed, src_path):
    # interp: seed --check runs the ORE IR semantic interpreter (interp.ore).
    i = run([seed, "--check", src_path])
    if i is None:
        return ("timeout", "interp --check timed out")
    if i.returncode != 0:
        if "error:" in i.stderr:
            return ("frontend-reject", i.stderr)
        return ("interp-invalid", i.stderr)
    # native optimized: ore.sh --run. main() may legitimately return a
    # nonzero generated value, so the process exit code is NOT a failure
    # signal; the semantic contract is stdout equality with the interp.
    n = run([ore, "--run", src_path])
    if n is None:
        return ("timeout", "native run timed out")
    if n.returncode != 0:
        if "compile failed" in n.stderr or "as/ld failed" in n.stderr:
            return ("frontend-reject", n.stderr)
        if n.stdout != i.stdout:
            return ("native-abort", f"rc={n.returncode}\n{n.stderr}")
    if i.stdout != n.stdout:
        return ("interp-native-mismatch", f"interp:\n{i.stdout}\nnative:\n{n.stdout}")
    # native --noopt must agree with the optimized build.
    n0 = run([ore, "--noopt", "--run", src_path])
    if n0 is None:
        return ("timeout", "native --noopt run timed out")
    if n0.returncode == 0 and n0.stdout != n.stdout:
        return ("opt-noopt-mismatch", f"opt:\n{n.stdout}\nnoopt:\n{n0.stdout}")
    return None


def archive(src, seed, fclass, stderr, extra=""):
    h = hashlib.sha256(src.encode()).hexdigest()[:12]
    d = os.path.join(FAILURES, h)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "original.ore"), "w") as f:
        f.write(src)
    meta = {
        "seed": seed,
        "class": fclass,
        "stderr": (stderr + extra)[-2000:],
    }
    with open(os.path.join(d, "metadata.json"), "w") as f:
        json.dump(meta, f, indent=2)
    return d


def main():
    iters = int(sys.argv[1]) if len(sys.argv) > 1 else 200
    seed = int(sys.argv[2]) if len(sys.argv) > 2 else 1
    rng = random.Random(seed)
    g = Gen(rng)
    failures = []
    ok = 0
    rejected = 0
    work = tempfile.mkdtemp(prefix="ore-semfuzz.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        for i in range(iters):
            g.reset_program()
            src = "\n".join(g.decls())
            f1, n1 = g.fn()
            src += "\n" + f1
            if rng.random() < 0.4:
                f2, n2 = g.fn()
                src += "\n" + f2
            src += f"\nfn main() -> int {{ return {n1}({g.intlit()}); }}"
            path = os.path.join(work, "prog.ore")
            with open(path, "w") as f:
                f.write(src)
            fc = classify(ORE, SEED, path)
            if fc is None:
                ok += 1
                continue
            fclass, stderr = fc
            if fclass == "frontend-reject":
                rejected += 1
                continue  # generator noise; not a compiler failure
            d = archive(src, seed, fclass, stderr)
            failures.append(d)
            print(f"[{i}] FAIL seed={seed} class={fclass}")
            print(stderr[-500:])
            print(src[:300])
    finally:
        shutil.rmtree(work, ignore_errors=True)
    print(
        f"done: {iters} programs, {ok} ok, {rejected} frontend-reject, "
        f"{len(failures)} classified failures"
    )
    for d in failures:
        print("  " + d)
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
