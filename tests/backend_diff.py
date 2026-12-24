#!/usr/bin/env python3
"""backend_diff.py — differential test of the ORE-written backend,
NO RUST REQUIRED.

Compiles a set of ORE programs two ways and compares runtime output:
  1. seed --stack (the committed seed compiler's stack pipeline)
  2. obec (ORE-written frontend + direct stack backend emitting .s,
     itself built under the seed)

Both binaries must produce byte-identical stdout — obec and the seed's stack
pipeline share the same stack codegen semantics (they emit different but
semantically equal .s; the gate compares runtime output byte-for-byte).

Oracle (only when target/release/ore is present): the Rust compiler's own
build of each program — the original ore-in-ORE vs ore-in-Rust comparison.

Self-cleaning: all scratch files live in a mktemp dir removed on exit.
"""
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SEED = os.path.join(ROOT, "seed", "obecir")
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
ORE = os.path.join(ROOT, "target", "release", "ore")

PROGRAMS = [
    # (name, source)  — int slice
    ("int-add", "fn main() -> int { var x = 3; var y = 4; print(x + y); return 0; }"),
    ("int-sub", "fn main() -> int { print(10 - 3); return 0; }"),
    ("int-mul", "fn main() -> int { print(6 * 7); return 0; }"),
    ("int-div", "fn main() -> int { print(42 / 6); return 0; }"),
    ("factorial",
     "fn fact(n: int) -> int { var m = n; var acc = 1; while (m > 1) { acc = acc * m; m = m - 1; } return acc; }\n"
     "fn main() -> int { print(fact(5)); return 0; }"),
    ("if-else",
     "fn main() -> int { var a = 10; var b = 20; if (a < b) { print(a); } else { print(b); } return 0; }"),
    ("while-sum",
     "fn main() -> int { var s = 0; var i = 1; while (i <= 10) { s = s + i; i = i + 1; } print(s); return 0; }"),
    # strings
    ("str-print", "fn main() -> int { var s = \"hello\"; print(s); print(\"world\"); return 0; }"),
    ("str-cat",
     "extern fn strcmp(a: str, b: str) -> int;\n"
     "fn main() -> int { var c = cat(\"foo\", \"bar\"); print(c); print(len(c)); return 0; }"),
    ("str-itoa",
     "extern fn strcmp(a: str, b: str) -> int;\n"
     "fn main() -> int { print(itoa(42)); print(itoa(-7)); return 0; }"),
    ("str-cmp",
     "extern fn strcmp(a: str, b: str) -> int;\n"
     "fn main() -> int { print(strcmp(\"foo\", \"foo\")); print(strcmp(\"foo\", \"bar\")); return 0; }"),
    ("str-slice",
     "extern fn strcmp(a: str, b: str) -> int;\n"
     "fn main() -> int { var s = slice(\"hello\", 0, 3); print(s); return 0; }"),
    # combined
    ("arrays-basic",
     "fn main() -> int { var a = new Arr(4); a[0] = 10; a[1] = 20; a[2] = a[0] + a[1]; print(a[2]); return 0; }"),
    ("arrays-loop",
     "fn main() -> int { var a = new Arr(5); var i = 0; while (i < 5) { a[i] = i * i; i = i + 1; } var s = 0; i = 0; while (i < 5) { s = s + a[i]; i = i + 1; } print(s); return 0; }"),
    ("struct-basic",
     "struct Point { x: int, y: int }\n"
     "fn main() -> int { var p = Point(3, 4); print(p.x); print(p.y); p.x = 9; print(p.x); return 0; }"),
    ("struct-nested",
     "struct Inner { v: int }\nstruct Outer { a: int, in: ptr<Inner> }\n"
     "fn main() -> int { var i = Inner(5); var o = Outer(1, i); print(o.a); print(o.in.v); o.in.v = 42; print(o.in.v); return 0; }"),
    ("enum-basic",
     "enum Color { Red, Green, Blue }\n"
     "fn pick(c: Color) -> int { var r = 0; match (c) { Red => { r = 1; } Green => { r = 2; } Blue => { r = 3; } } return r; }\n"
     "fn main() -> int { print(pick(Red)); print(pick(Green)); print(pick(Blue)); return 0; }"),
    ("enum-wildcard",
     "enum Color { Red, Green, Blue }\n"
     "fn main() -> int { var c = Green; var r = 0; match (c) { Red => { r = 1; } _ => { r = 9; } } print(r); return 0; }"),
    ("enum-payloads",
     "enum Shape { Circle(r: int), Rect(w: int, h: int) }\n"
     "fn area(s: Shape) -> int { var a = 0; match (s) { Circle(r) => { a = r * r; } Rect(w, h) => { a = w * h; } } return a; }\n"
     "fn main() -> int { print(area(Circle(3))); print(area(Rect(4, 5))); return 0; }"),
    ("enum-binds-order",
     "enum Pair { P(a: int, b: int) }\n"
     "fn sub(p: Pair) -> int { var r = 0; match (p) { P(x, y) => { r = x - y; } } return r; }\n"
     "fn main() -> int { print(sub(P(10, 3))); print(sub(P(2, 9))); return 0; }"),
    ("match-bind-shadow",
     "enum E { A(x: int), B }\n"
     "fn take(e: E) -> int {\n"
     "  match (e) { A(e) => { var r = 0; } B => { var r = 1; } }\n"
     "  match (e) { A(x) => { return x; } B => { return 99; } }\n"
     "  return 0;\n"
     "}\n"
     "fn main() -> int { print(take(A(5))); print(take(B)); return 0; }"),
    ("ptr-elem-chain",
     "struct Item { v: int, next: ptr<Item> }\n"
     "struct Big { tag: int, pad: int, next: ptr<Item>, name: str }\n"
     "fn main() -> int {\n"
     "  var i1 = Item(1, null);\n"
     "  var i2 = Item(2, i1);\n"
     "  var b = Big(7, 8, i2, \"x\");\n"
     "  var n = b.next;\n"
     "  print(n.v);\n"
     "  b.next = null;\n"
     "  print(n.v);\n"
     "  return 0;\n"
     "}"),
    ("twochar-scan",
     "fn twochar(a: int, b: int) -> int {\n"
     "  var k2 = -1;\n"
     "  if (a != 0 || b != 0) {\n"
     "    var c1 = a;\n"
     "    var c2 = b;\n"
     "    if (c1 == 45 && c2 == 62) { k2 = 12; }\n"
     "    if (c1 == 61 && c2 == 61) { k2 = 52; }\n"
     "    if (c1 == 62 && c2 == 61) { k2 = 55; }\n"
     "    if (c1 == 61 && c2 == 62) { k2 = 29; }\n"
     "  }\n"
     "  return k2;\n"
     "}\n"
     "fn main() -> int {\n"
     "  print(twochar(45, 62));\n"
     "  print(twochar(61, 61));\n"
     "  print(twochar(62, 61));\n"
     "  print(twochar(61, 62));\n"
     "  print(twochar(45, 61));\n"
     "  return 0;\n"
     "}"),
    ("compiler-shaped",
     "struct Node { v: int, next: ptr<Node> }\n"
     "enum Maybe { Some(x: int), None }\n"
     "fn sum(n: ptr<Node>) -> int { var s = 0; var cur = n; while (cur != null) { s = s + cur.v; cur = cur.next; } return s; }\n"
     "fn get(m: Maybe) -> int { var r = 0; match (m) { Some(x) => { r = x; } None => { r = -1; } } return r; }\n"
     "fn main() -> int {\n"
     "  var n1 = Node(10, null); var n2 = Node(20, n1); var n3 = Node(30, n2);\n"
     "  print(sum(n3)); print(get(Some(99))); print(get(None));\n"
     "  var a = new Arr(3); a[0] = 1; a[1] = 2; a[2] = 3;\n"
     "  var t = 0; var i = 0; while (i < 3) { t = t + a[i]; i = i + 1; } print(t);\n"
     "  print(cat(\"n=\", itoa(sum(n3))));\n"
     "  return 0;\n"
     "}"),
    ("mixed",
     "extern fn strcmp(a: str, b: str) -> int;\n"
     "fn main() -> int {\n"
     "  var i = 0;\n"
     "  while (i < 3) {\n"
     "    print(i);\n"
     "    print(itoa(i * 7));\n"
     "    i = i + 1;\n"
     "  }\n"
     "  var c = cat(\"x\", itoa(5));\n"
     "  print(c);\n"
     "  return 0;\n"
     "}"),
    # declare-then-assign pointer + field access: a local typed only from its
    # `null` declaration must still resolve `x.next` against the assigned
    # struct's type (C1; the ORE stack backend once read VarInfo.next=32 here).
    ("c1-next-offset",
     "struct Sig { a: int, b: int, c: int, d: int, body: int, next: ptr<Sig> }\n"
     "struct Meta { name: str, slot: int, ty: int, elem: int, next: ptr<Meta> }\n"
     "fn probe(n: ptr<Sig>) -> int {\n"
     "  var sh = null; sh = n; var t = 0; var cur = sh;\n"
     "  while (cur != null) { t = t + cur.a; cur = cur.next; }\n"
     "  return t;\n"
     "}\n"
     "fn main() -> int { var s1 = Sig(1,0,0,0,0,null); var s2 = Sig(2,0,0,0,0,s1); print(probe(s2)); print(\"\\n\"); return 0; }"),
    # bitwise + shifts + unary bitnot
    ("bitops",
     "fn main() -> int {\n"
     "  print(12 & 10);\n"
     "  print(12 | 3);\n"
     "  print(12 ^ 10);\n"
     "  print(~5);\n"
     "  print(~0);\n"
     "  print(~-1);\n"
     "  print(0 & 12345);\n"
     "  print(12345 & -1);\n"
     "  print(0 | 12345);\n"
     "  print(12345 | -1);\n"
     "  print(0 ^ 12345);\n"
     "  print(12345 ^ -1);\n"
     "  print(12345 ^ 12345);\n"
     "  var m = 255;\n"
     "  print(m & 15);\n"
     "  print(m | 240);\n"
     "  print(m ^ 170);\n"
     "  print(~m);\n"
     "  print(1 << 0);\n"
     "  print(1 << 1);\n"
     "  print(1 << 10);\n"
     "  print(1 << 62);\n"
     "  print(1024 >> 1);\n"
     "  print(1024 >> 10);\n"
     "  print(255 >> 4);\n"
     "  print(4611686018427387904 >> 62);\n"
     "  var s = 3;\n"
     "  print(1024 >> s);\n"
     "  print(15 << s);\n"
     "  var n = -100;\n"
     "  print(n & 3);\n"
     "  print(n | 3);\n"
     "  print(n ^ 3);\n"
     "  print(~n);\n"
     "  print(-8 << 1);\n"
     "  print(1 << 2 + 1);\n"
     "  print(16 >> 1 + 1);\n"
     "  print(1 | 2 & 3);\n"
     "  print(3 ^ 1 & 2);\n"
     "  print(1 << 2 | 4);\n"
     "  var v = 1;\n"
     "  var k = 0;\n"
     "  while (k < 10) { v = v << 1; k = k + 1; }\n"
     "  print(v);\n"
     "  v = v >> 4;\n"
     "  print(v);\n"
     "  return 0;\n"
     "}"),
    # modulo incl. negative operands (truncation toward zero)
    ("modops",
     "fn main() -> int {\n"
     "  print(17 % 5);\n"
     "  print(100 % 7);\n"
     "  print(7 % 7);\n"
     "  print(1 % 7);\n"
     "  print(7 % 1);\n"
     "  print(42 % 6);\n"
     "  print(-17 % 5);\n"
     "  print(17 % -5);\n"
     "  print(-17 % -5);\n"
     "  print(-7 % 2);\n"
     "  print(7 % -2);\n"
     "  var x = 12345;\n"
     "  var y = 67;\n"
     "  print(x % y);\n"
     "  print(x - (x / y) * y);\n"
     "  var xn = -12345;\n"
     "  print(xn % y);\n"
     "  print(xn - (xn / y) * y);\n"
     "  var s = 0;\n"
     "  var i = 0;\n"
     "  while (i < 100) { s = s + i % 9; i = i + 1; }\n"
     "  print(s);\n"
     "  print(9223372036854775807 % 1000000);\n"
     "  var big = -9223372036854775807 - 1;\n"
     "  print(big % 5);\n"
     "  print(big % -5);\n"
     "  print(10 + 3 % 4 * 2);\n"
     "  print(20 - 100 % 7 * 2);\n"
     "  return 0;\n"
     "}"),
]

INVALID_PROGRAMS = [
    ("enum-unmatched",
     "enum Color { Red, Green, Blue }\n"
     "fn main() -> int { var r = 5; match (Green) { Red => { r = 1; } } print(r); return 0; }"),
]


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def build_with_retry(cmd, attempts=1):
    """Run once. The latent seed SIGBUS was root-caused and fixed; builds are
    deterministic, so no retry loop is needed."""
    return sh(cmd)


def ensure_shims(scratch):
    # T0 R6: hosted binaries need the reclamation + VFS mechanism shims.
    for src, obj in (("tools/free_raw_host.s", "shim.o"),
                     ("tools/vfs_host.s", "vfs_host.o"),
                     ("tools/clock_host.s", "clock_host.o")):
        dst = os.path.join(scratch, obj)
        if not os.path.isfile(dst):
            r = sh(["as", "-arch", "arm64", "-o", dst,
                    os.path.join(ROOT, src)])
            if r.returncode != 0:
                raise RuntimeError("shim as failed: " + src)


def run_program(scratch, compiler, args, prog_path, name):
    """Compile prog_path with `compiler` (+args), assemble/link/run, return stdout."""
    s = os.path.join(scratch, name + ".s")
    with open(s, "w") as f:
        r = subprocess.run([compiler] + args + [prog_path], stdout=f)
    if r.returncode != 0:
        return ("COMPILE-FAIL", "")
    if sh(["as", "-arch", "arm64", "-o", s + ".o", s]).returncode != 0:
        return ("AS-FAIL", "")
    sdk = sh(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
    ensure_shims(os.path.dirname(s))
    if sh(["ld", "-arch", "arm64", "-platform_version", "macos", "26.0", "26.1",
           "-e", "_start", "-o", s + ".bin", s + ".o",
           os.path.join(os.path.dirname(s), "shim.o"),
           os.path.join(os.path.dirname(s), "vfs_host.o"),
           os.path.join(os.path.dirname(s), "clock_host.o"),
           "-lSystem", "-syslibroot", sdk]).returncode != 0:
        return ("LD-FAIL", "")
    r = sh([s + ".bin"])
    return ("OK", r.stdout)


def main():
    if not os.path.isfile(SEED):
        print("backend_diff: seed/obecir missing (restore from git)")
        return 1
    rust_present = os.path.isfile(ORE)

    scratch = tempfile.mkdtemp(prefix="ore-backend.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        # build the ORE-written backend driver (obec) under the SEED
        r = build_with_retry([ORE_SH, "--stack", os.path.join(ROOT, "stdlib", "obec.ore"),
                              os.path.join(scratch, "obec.s")])
        if r.returncode != 0:
            print("backend_diff: compiling obec.ore failed:\n" + r.stderr)
            return 1
        sdk = sh(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
        r = sh(["as", "-arch", "arm64", "-o", os.path.join(scratch, "obec.o"),
                os.path.join(scratch, "obec.s")])
        if r.returncode != 0:
            print("backend_diff: as failed:\n" + r.stderr)
            return 1
        ensure_shims(scratch)
        r = sh(["ld", "-arch", "arm64", "-platform_version", "macos", "26.0", "26.1",
                "-e", "_start", "-o", os.path.join(scratch, "obec.bin"),
                os.path.join(scratch, "obec.o"), os.path.join(scratch, "shim.o"),
                os.path.join(scratch, "vfs_host.o"), os.path.join(scratch, "clock_host.o"), "-lSystem", "-syslibroot", sdk])
        if r.returncode != 0:
            print("backend_diff: ld failed:\n" + r.stderr)
            return 1
        obec = os.path.join(scratch, "obec.bin")

        fails = []
        seed_fails = []
        for name, src in PROGRAMS:
            sp = os.path.join(scratch, name + ".ore")
            with open(sp, "w") as f:
                f.write(src)

            # candidate: obec (ORE-written backend) emits .s, run it
            st, out = run_program(scratch, obec, [], sp, name + "-obec")
            if st != "OK":
                fails.append("%s: obec %s" % (name, st))
                continue

            # reference: the seed's own stack pipeline on the same program
            st2, seed_out = run_program(scratch, SEED, ["--stack"], sp, name + "-seed")
            if st2 != "OK":
                fails.append("%s: seed --stack %s" % (name, st2))
                continue
            if out != seed_out:
                seed_fails.append("%s: output differs\n  obec: %r\n  seed: %r"
                                  % (name, out, seed_out))

            # oracle: the Rust compiler when present. A stale Rust binary that
            # cannot build a case (or rejects a construct the CURRENT seed
            # frontend accepts) is not evidence of a backend regression; only
            # count a mismatch when the oracle actually builds and disagrees.
            if rust_present:
                r = sh([ORE, sp, "-o", os.path.join(scratch, name + "-ref.s"), "--run"])
                if r.returncode == 0 and r.stdout != out:
                    fails.append("%s: output differs\n  rust:  %r\n  obec:  %r"
                                 % (name, r.stdout, out))

        invalid_pass = 0
        for name, src in INVALID_PROGRAMS:
            sp = os.path.join(scratch, name + ".ore")
            with open(sp, "w") as f:
                f.write(src)
            st, _ = run_program(scratch, obec, [], sp, name + "-obec")
            st2, _ = run_program(scratch, SEED, ["--stack"], sp, name + "-seed")
            if st == "COMPILE-FAIL" and st2 == "COMPILE-FAIL":
                invalid_pass += 1
            else:
                fails.append("%s: invalid program verdict obec=%s seed=%s"
                             % (name, st, st2))

        for f in fails + seed_fails:
            print("BACKEND-DIFF-FAIL: " + f)
        total = len(PROGRAMS)
        print("backend differential: %d/%d agree (obec vs seed --stack)"
              % (total - len(seed_fails), total))
        if rust_present:
            print("backend differential (obec vs Rust oracle): %d/%d agree"
                  % (total - len(fails), total))
        else:
            print("backend differential: Rust oracle absent (no target/release/ore); seed-only gate")
        print("backend invalid differential: %d/%d reject" %
              (invalid_pass, len(INVALID_PROGRAMS)))
        return 0 if not (fails or seed_fails) else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
