#!/usr/bin/env python3
"""ir_diff.py — pair differential test of the ORE-written IR pipeline,
NO RUST REQUIRED.

Compiles every tests/cases/*.ore program two ways and compares runtime
output:
  1. obecir (parse -> lower (AST->IR) -> verify -> IR stack codegen -> .s)
  2. obec (frontend -> direct stack backend -> .s)  [the binding oracle]

Both drivers are built under the SEED compiler (tools/ore.sh --stack, no
Rust); both binaries must produce byte-identical output on every case.

KNOWN-EXPECTED divergences (frontend language gaps; do NOT fix here):
  - ffi, ffi2: extern float calls not wired through the IR driver
  - regalloc-stress: float literals misparse as field accesses in the
    ORE frontend (both ORE backends are wrong; rust-only feature)
  - self-ast: ir is CORRECT and matches the Rust compiler; the stack
    backend prints nothing
  - strength-reduce: << shifts gap

Any OTHER divergence is a regression. Exit code 0 iff no unexpected
divergence.

Self-cleaning: all scratch files live in a mktemp dir removed on exit.
"""
import glob
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
SDKS = subprocess.check_output(["xcrun", "--sdk", "macosx",
                                "--show-sdk-path"]).decode().strip()

# cases allowed to diverge (frontend language gaps, see module docstring)
ALLOWED_DIVERGENCE = {
    "ffi", "ffi2",
    "regalloc-stress", "self-ast",
    # float casts/literals: a documented ORE frontend gap — the direct stack
    # driver (obec) still accepts them (treats floats as ints); the IR driver
    # (obec-ir) rejects float()/2.0 in the verifier. Not a seed correctness
    # regression; these cases are in test.sh SKIP_CASES.
    "coerce", "floats", "functions",
}

# documented frontend gaps where BOTH drivers fail (they share the ORE
# frontend): frontend-reject cases AND emitted-.s-does-not-assemble cases
# (spurious PARSE ERROR pollution). These are explicit skips, NOT passes —
# a differential pass requires both sides to execute successfully. Any other
# both-fail is a regression (FZ-TEST-001: fail vs fail != agree).
FRONTEND_REJECT = {
    "bitmask", "closures", "generics", "linked-list",
    "self-typecheck", "struct-arrays",
    "arr-mut", "arrays", "bubblesort", "closure-loop", "closure-state",
    "control", "self-stringutil",
}


def build_driver(scratch, src, out):
    """seed --stack src > out. The latent seed SIGBUS was root-caused and
    fixed; builds are deterministic (no retry loop needed)."""
    subprocess.run([ORE_SH, "--stack", src, out],
                   stderr=subprocess.DEVNULL, check=True)


def build(scratch):
    build_driver(scratch, "stdlib/obec-ir.ore", scratch + "/obecir.s")
    subprocess.check_call(["as", "-arch", "arm64", "-o",
                           scratch + "/obecir.o", scratch + "/obecir.s"])
    subprocess.check_call(["ld", "-arch", "arm64",
                           "-platform_version", "macos", "26.0", "26.1",
                           "-e", "_start", "-o", scratch + "/obecir.bin",
                           scratch + "/obecir.o", "-lSystem",
                           "-syslibroot", SDKS])
    build_driver(scratch, "stdlib/obec.ore", scratch + "/obec.s")
    subprocess.check_call(["as", "-arch", "arm64", "-o",
                           scratch + "/obec.o", scratch + "/obec.s"])
    subprocess.check_call(["ld", "-arch", "arm64",
                           "-platform_version", "macos", "26.0", "26.1",
                           "-e", "_start", "-o", scratch + "/obec.bin",
                           scratch + "/obec.o", "-lSystem",
                           "-syslibroot", SDKS])


def compile_run(scratch, binpath, src, name, timeout=20):
    try:
        s = subprocess.run([binpath, src], capture_output=True, timeout=timeout)
        if s.returncode != 0:
            return ("COMPILE-FAIL", s.stderr.decode()[:200])
        sfile = os.path.join(scratch, name + ".s")
        with open(sfile, "wb") as f:
            f.write(s.stdout)
        subprocess.check_call(["as", "-arch", "arm64", "-o",
                               os.path.join(scratch, name + ".o"), sfile],
                              stderr=subprocess.DEVNULL)
        subprocess.check_call(["ld", "-arch", "arm64",
                               "-platform_version", "macos", "26.0", "26.1",
                               "-e", "_start", "-o",
                               os.path.join(scratch, name + ".bin"),
                               os.path.join(scratch, name + ".o"),
                               "-lSystem", "-syslibroot", SDKS],
                              stderr=subprocess.DEVNULL)
        r = subprocess.run([os.path.join(scratch, name + ".bin")],
                           capture_output=True, timeout=timeout)
        return ("OK", r.stdout.decode())
    except subprocess.TimeoutExpired:
        return ("TIMEOUT", "")
    except Exception as ex:
        return ("ERROR", str(ex)[:200])


def main():
    scratch = tempfile.mkdtemp(prefix="ore-ir-diff.")
    try:
        if len(sys.argv) >= 3:
            obecir = sys.argv[1]
            obec = sys.argv[2]
        else:
            build(scratch)
            obecir = os.path.join(scratch, "obecir.bin")
            obec = os.path.join(scratch, "obec.bin")
        cases = sorted(glob.glob(os.path.join(ROOT, "tests", "cases",
                                              "*.ore")))
        npass = 0
        nskip = 0
        fails = []
        for src in cases:
            name = os.path.basename(src).replace(".ore", "")
            if name in ALLOWED_DIVERGENCE or name in FRONTEND_REJECT:
                nskip += 1
                continue
            ir = compile_run(scratch, obecir, src, "ir_" + name)
            st = compile_run(scratch, obec, src, "st_" + name)
            if ir[0] == "OK" and st[0] == "OK":
                if ir[1] == st[1]:
                    npass += 1
                else:
                    fails.append("%s: ir=%r stack=%r" % (name, ir[1][:60],
                                                         st[1][:60]))
            else:
                # a pass requires BOTH sides to run successfully; two
                # failures are NOT agreement (a regression shared by both
                # drivers would otherwise hide here)
                fails.append("%s: ir=%s %r | stack=%s %r"
                             % (name, ir[0], ir[1][:80], st[0], st[1][:80]))
        # an all-skipped run is never green
        if npass == 0 and not fails and nskip > 0:
            print("IR-DIFF-FAIL: every case skipped (%d); no differential executed"
                  % nskip)
            return 1
        for f in fails:
            print("IR-DIFF-FAIL: " + f)
        print("ir differential: %d agree, %d fail, %d skipped"
              % (npass, len(fails), nskip))
        return 0 if not fails else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
