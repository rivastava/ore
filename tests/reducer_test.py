#!/usr/bin/env python3
"""test-the-tester for the reducer (Track B): inject a known backend bug,
reduce a program, and assert the failure class is preserved and the output is
smaller. This is the meta-rule — correctness infrastructure needs regression
tests too (Track H).
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE = os.path.join(ROOT, "target", "release", "ore")
REDUCE = os.path.join(ROOT, "tools", "reduce")
CHECK = os.path.join(ROOT, "tools", "check-class")

TARGET = """fn helper(a: int, b: int) -> int {
    var s = 0;
    var i = 0;
    while (i < 3) {
        s = s + a - 0;
        i = i + 1;
    }
    return s + b;
}
fn unused(c: int) -> int {
    print(c * 3);
    print(c - 0);
    return c;
}
fn main() -> int {
    var x = -42;
    print(helper(x, 7));
    print(helper(x - 0, 0));
    print(unused(3));
    return 0;
}
"""


def run(args, env=None, timeout=120, cwd=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout, env=e, cwd=cwd)


def main():
    work = tempfile.mkdtemp(prefix="ore-redtest.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        # copy the crate into scratch so the tracked tree is never mutated
        for f in ("Cargo.toml", "Cargo.lock"):
            shutil.copy(os.path.join(ROOT, f), os.path.join(work, f))
        shutil.copytree(os.path.join(ROOT, "src"), os.path.join(work, "src"))
        src = os.path.join(work, "target.ore")
        with open(src, "w") as f:
            f.write(TARGET)
        # inject the bug into the SCRATCH copy of codegen.rs, then rebuild there
        codegen = os.path.join(work, "src", "codegen.rs")
        orig = open(codegen).read()
        old = """                    // a - 0 => a (NOT neg a! a - 0 == a)
                    if let Some(ConstVal::Int(0)) = bc {
                        if !a.is_empty() {
                            let _ = writeln!(self.out, "    mov {}, {}", d, a);
                            return;
                        }
                    }"""
        bad = """                    // injected test bug: a - 0 => neg a (WRONG)
                    if let Some(ConstVal::Int(0)) = bc {
                        if !a.is_empty() {
                            let _ = writeln!(self.out, "    neg {}, {}", d, a);
                            return;
                        }
                    }"""
        if old not in orig:
            print("FAIL: codegen fix not found to patch")
            return 1
        open(codegen, "w").write(orig.replace(old, bad))
        # build into a scratch target dir so the injected-bug binary is isolated
        b = run(["cargo", "build", "--release"],
                cwd=work,
                env={**os.environ, "CARGO_TARGET_DIR": os.path.join(work, "target")})
        if b.returncode != 0:
            print("FAIL: cargo build with injected bug:", b.stderr[-300:])
            return 1
        orebad = os.path.join(work, "target", "release", "ore")
        # predicate must fire on original
        p = run([orebad, src, "--check-class", "backend"])
        if p.returncode != 0:
            print("FAIL: predicate did not fire on original (injected bug inactive)")
            return 1
        # run the reducer (predicate uses the scratch-built binary)
        check = os.path.join(work, "check-class")
        cc = open(CHECK).read().replace(
            'ORE = os.path.join(ROOT, "target", "release", "ore")',
            f'ORE = "{orebad}"')
        with open(check, "w") as f:
            f.write(cc)
        os.chmod(check, 0o755)
        r = run(["python3", REDUCE, src, check, "--class", "backend"], timeout=600)
        out = r.stdout + r.stderr
        minf = os.path.join(os.path.dirname(src), "minimized.ore")
        if not os.path.exists(minf):
            print("FAIL: reducer wrote no minimized.ore")
            print(out[-500:])
            return 1
        mini = open(minf).read()
        # assertions: smaller, still fails with the same class
        if len(mini.split("\n")) >= len(TARGET.split("\n")):
            print("FAIL: minimized not smaller:", len(mini.split("\n")), "vs", len(TARGET.split("\n")))
            return 1
        p = run([orebad, minf, "--check-class", "backend"])
        if p.returncode != 0:
            print("FAIL: minimized program no longer fails class 'backend'")
            print(out[-500:])
            return 1
        print(f"PASS: {len(TARGET.split(chr(10)))} lines -> {len(mini.split(chr(10)))} lines, class preserved")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
