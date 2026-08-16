#!/usr/bin/env python3
"""interp_ir_diff.py — IR semantic-interpreter differential gate.

For every tests/cases/*.ore program the ORE-written IR pipeline (obec-ir)
compiles, the pipeline's SEMANTIC INTERPRETER (obec-ir --check, backed by
ore/stdlib/interp.ore) must produce byte-identical stdout to the pipeline's
native binary (obec-ir -> .s -> as+ld+run). This is the ORE-owned analog of
the Rust compiler's --check-execution gate: interp == native must hold.

Skipped cases (documented; not gate failures):
  - obec-ir exits nonzero (frontend language gaps; the stage0 Rust compiler
    has features the ORE frontend does not): bitmask, closures, coerce, ffi,
    ffi2, floats, functions, generics, linked-list, regalloc-stress,
    self-typecheck, struct-arrays;
  - the emitted .s does not assemble: spurious frontend "PARSE ERROR" text
    pollutes stdout (the lenient parser prints and skips unknown tokens):
    arr-mut, arrays, bubblesort, closure-loop, closure-state, control,
    self-stringutil;
  - the native binary crashes at runtime (Python reports signal deaths as
    negative return codes): tailcall — obec-ir's fixed 2KB stack frames
    exhaust the process stack at 100k-deep recursion while the interpreter
    executes it correctly.

Exit 0 iff every comparable case agrees.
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

# Documented skip classes (FZ-TEST-004): a case is skipped ONLY when its
# observed failure mode matches a documented gap for that exact case name.
# Anything else is a gate failure. An all-skipped run is never green.
# (Sets derived empirically under the same frontend the seed builds:
# closure-loop is a no-compile, bitmask compiles fine.)
NOC_SKIP = {
    "closures", "coerce", "ffi", "ffi2", "floats", "functions",
    "generics", "linked-list", "regalloc-stress", "self-typecheck",
    "struct-arrays", "closure-loop",  # frontend rejects (language gaps)
    "control",  # `for` loops unsupported; break/continue outside a while now
                # rejects loudly (previously polluted .s -> no-assemble)
    # array literals are explicitly rejected by the frontend, so
    # these no longer reach assembly.
    "arr-mut", "arrays", "bubblesort", "closure-state",
    "self-stringutil",
}
NOA_SKIP = {
}
CRASH_SKIP = {
    "tailcall",  # native stack overflow at 100k-deep recursion; interp correct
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
    return scratch + "/obecir.bin"


def run_check(obecir, src, timeout=120):
    try:
        s = subprocess.run([obecir, "--check", src],
                           capture_output=True, timeout=timeout)
        return ("OK", s.returncode, s.stdout)
    except subprocess.TimeoutExpired:
        return ("TIMEOUT", -1, b"")
    except Exception as ex:
        return ("ERROR", -1, str(ex).encode()[:200])


def compile_run(scratch, obecir, src, name, timeout=120):
    """Compile and run natively; returns (status, rc, stdout)."""
    try:
        s = subprocess.run([obecir, src], capture_output=True, timeout=timeout)
        if s.returncode != 0:
            return ("NOC", 0, b"")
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
        return ("OK", r.returncode, r.stdout)
    except subprocess.TimeoutExpired:
        return ("TIMEOUT", -1, b"")
    except FileNotFoundError:
        return ("TOOLCHAIN-FAIL", 0, b"")
    except subprocess.CalledProcessError:
        return ("NOA", 0, b"")
    except Exception as ex:
        return ("ERROR", 0, str(ex).encode()[:200])


def main():
    scratch = tempfile.mkdtemp(prefix="ore-interp-diff.")
    try:
        if len(sys.argv) >= 2:
            obecir = sys.argv[1]
        else:
            obecir = build(scratch)
        cases = sorted(glob.glob(os.path.join(ROOT, "tests", "cases",
                                              "*.ore")))
        npass = 0
        nskip_noc = 0
        nskip_noa = 0
        nskip_crash = 0
        fails = []
        for src in cases:
            name = os.path.basename(src).replace(".ore", "")
            nstatus, nrc, nout = compile_run(scratch, obecir, src,
                                             "ip_" + name)
            if nstatus == "NOC":
                if name in NOC_SKIP:
                    nskip_noc += 1
                else:
                    fails.append("%s: native no-compile (unexpected; not a documented frontend gap)" % name)
                continue
            if nstatus == "NOA":
                if name in NOA_SKIP:
                    nskip_noa += 1
                else:
                    fails.append("%s: emitted .s did not assemble (unexpected; not a documented gap)" % name)
                continue
            if nstatus == "TOOLCHAIN-FAIL":
                fails.append("%s: toolchain fault (as/ld missing?)" % name)
                continue
            if nstatus != "OK":
                fails.append("%s: native %s" % (name, nstatus))
                continue
            if nrc < 0:
                if name in CRASH_SKIP:
                    nskip_crash += 1
                else:
                    fails.append("%s: native crash rc=%d (unexpected; not the documented tailcall class)" % (name, nrc))
                continue
            istatus, irc, iout = run_check(obecir, src)
            if istatus != "OK":
                fails.append("%s: interp %s" % (name, istatus))
                continue
            if irc == 0 and iout == nout:
                npass += 1
            else:
                why = "interp rc=%d" % irc
                if iout != nout:
                    why += " out=%r vs native %r" % (iout[:60], nout[:60])
                fails.append("%s: %s" % (name, why))
        nskip = nskip_noc + nskip_noa + nskip_crash
        # an all-skipped run is never green (FZ-TEST-004)
        if npass == 0 and not fails and nskip > 0:
            print("IR-INTERP-FAIL: every case skipped (%d); differential never executed" % nskip)
            return 1
        for f in fails:
            print("IR-INTERP-FAIL: " + f)
        print("ir interp differential: %d agree, %d fail, %d skipped "
              "(%d no-compile, %d no-assemble, %d native-crash)"
              % (npass, len(fails),
                 nskip,
                 nskip_noc, nskip_noa, nskip_crash))
        return 0 if not fails else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
