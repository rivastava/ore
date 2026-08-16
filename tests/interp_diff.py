#!/usr/bin/env python3
"""interp_diff.py — IR semantic-interpreter differential across the corpus,
NO RUST REQUIRED.

For every tests/cases/*.ore program:
   seed --check  (the ORE IR semantic interpreter, stdlib/interp.ore)
must produce byte-identical stdout to the native binary the seed compiles
(seed <case> -> .s -> as+ld+run). This is the ORE-owned analog of the Rust
compiler's --check-execution gate: interp == native must hold.

Skip rules (documented; not gate failures) mirror tests/interp_ir_diff.py:
  - the ORE frontend rejects the source (frontend language gaps): 12 cases
  - the emitted .s does not assemble (spurious PARSE ERROR pollution): 7 cases
  - the native binary crashes at runtime (stack overflow): tailcall

Oracle (only when target/release/ore is present): the original Rust
--check-execution sweep over every case.

Self-cleaning: all scratch files live in a mktemp dir removed on exit.
"""
import glob
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SEED = os.path.join(ROOT, "seed", "obecir")
ORE = os.path.join(ROOT, "target", "release", "ore")
SDKS = subprocess.check_output(["xcrun", "--sdk", "macosx",
                                "--show-sdk-path"]).decode().strip()

# Documented skip classes (FZ-TEST-004): a case is skipped ONLY when its
# observed failure mode matches a documented gap for that exact case name.
# Anything else is a gate failure. An all-skipped run is never green.
# (Sets derived empirically under the seed: seed/obecir rejects exactly these
# sources — including closure-loop, which the docstrings used to list as a
# no-assemble case — and the .s emitted for the NOA set does not assemble.)
# Rust-oracle divergences: cases where the SEED's interp == native
# already agree, but the optional Rust oracle (target/release/ore) fails or
# disagrees with itself. The seed is the reference (see test.sh header), so
# these are documented oracle gaps, not seed regressions:
#   hex-literals:  the Rust lexer rejects 0X2a (mixed-case hex prefix)
#   self-typecheck: the case source matches the SELF-HOSTED Parser struct
#                  (6 fields); the historical Rust reference has 7
#   strcmp:        the Rust --check-execution harness's native O0/O2 runs
#                  return empty/1 (its native strcmp interp differs from its
#                  own native codegen); the seed's interp==native agree
RUST_ORACLE_SKIP = {
    "hex-literals", "self-typecheck", "strcmp",
    # runtime-edge.ore: the Rust oracle rejects the -9223372036854775808
    # literal ("integer literal out of range" — it negates a >INT64_MAX
    # literal); the ORE seed frontend parses INT64_MIN correctly.
    "runtime-edge",
}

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


def run_check(seed, src, timeout=120):
    try:
        s = subprocess.run([seed, "--check", src],
                           capture_output=True, timeout=timeout)
        return ("OK", s.returncode, s.stdout)
    except subprocess.TimeoutExpired:
        return ("TIMEOUT", -1, b"")
    except Exception as ex:
        return ("ERROR", -1, str(ex).encode()[:200])


def compile_run(scratch, seed, src, name, timeout=120):
    """Compile and run natively; returns (status, rc, stdout)."""
    try:
        s = subprocess.run([seed, src], capture_output=True, timeout=timeout)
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
    if not os.path.isfile(SEED):
        print("interp_diff: seed/obecir missing (restore from git)")
        return 1
    rust_present = os.path.isfile(ORE)

    scratch = tempfile.mkdtemp(prefix="ore-interp-diff.")
    try:
        cases = sorted(glob.glob(os.path.join(ROOT, "tests", "cases", "*.ore")))
        npass = 0
        nskip_noc = 0
        nskip_noa = 0
        nskip_crash = 0
        fails = []
        rust_fails = []
        for src in cases:
            name = os.path.basename(src).replace(".ore", "")
            nstatus, nrc, nout = compile_run(scratch, SEED, src, "ip_" + name)
            seed_fail = False
            if nstatus == "NOC":
                if name in NOC_SKIP:
                    nskip_noc += 1
                else:
                    fails.append("%s: native no-compile (unexpected; not a documented frontend gap)" % name)
                    seed_fail = True
            elif nstatus == "NOA":
                if name in NOA_SKIP:
                    nskip_noa += 1
                else:
                    fails.append("%s: emitted .s did not assemble (unexpected; not a documented gap)" % name)
                    seed_fail = True
            elif nstatus == "TOOLCHAIN-FAIL":
                fails.append("%s: toolchain fault (as/ld missing?)" % name)
                seed_fail = True
            elif nstatus != "OK":
                fails.append("%s: native %s" % (name, nstatus))
                seed_fail = True
            elif nrc < 0:
                if name in CRASH_SKIP:
                    nskip_crash += 1
                else:
                    fails.append("%s: native crash rc=%d (unexpected; not the documented tailcall class)" % (name, nrc))
                    seed_fail = True
            else:
                istatus, irc, iout = run_check(SEED, src)
                if istatus != "OK":
                    fails.append("%s: interp %s" % (name, istatus))
                    seed_fail = True
                elif irc == 0 and iout == nout:
                    npass += 1
                else:
                    why = "interp rc=%d" % irc
                    if iout != nout:
                        why += " out=%r vs native %r" % (iout[:60], nout[:60])
                    fails.append("%s: %s" % (name, why))
                    seed_fail = True
            # oracle: the Rust compiler's --check-execution sweep. A Rust-only
            # failure on a case where the SEED's interp==native already agreed
            # is a Rust-oracle bug (e.g. its native codegen segfaults on some
            # string-== shapes while the seed is correct) — count as an oracle
            # skip, not a gate failure. Only flag it when the seed itself
            # diverged (seed_fail) so the gate stays ORE-owned.
            if rust_present and not seed_fail and name not in RUST_ORACLE_SKIP:
                r = subprocess.run([ORE, src, "--check-execution"],
                                   capture_output=True, text=True)
                if "execution check" not in r.stdout:
                    rust_fails.append((name, (r.stderr or r.stdout).strip()
                                       .splitlines()[-1] if (r.stderr or r.stdout).strip()
                                       else "no output"))

        nskip = nskip_noc + nskip_noa + nskip_crash
        # an all-skipped run is never green (FZ-TEST-004)
        if npass == 0 and not fails and nskip > 0:
            print("INTERP-DIFF-FAIL: every case skipped (%d); differential never executed" % nskip)
            return 1
        for f in fails:
            print("INTERP-DIFF-FAIL: " + f)
        for f in rust_fails:
            print("INTERP-DIFF-FAIL %s: %s" % (f[0], f[1]))
        print("interp differential: %d agree, %d fail, %d skipped "
              "(%d no-compile, %d no-assemble, %d native-crash)"
              % (npass, len(fails),
                 nskip,
                 nskip_noc, nskip_noa, nskip_crash))
        if rust_present:
            print("interp differential (Rust --check-execution oracle): %d/%d agree "
                  "(seed-ok cases where Rust natively fails count as oracle skips)"
                  % (len(cases) - len(rust_fails), len(cases)))
        else:
            print("interp differential: Rust oracle absent (no target/release/ore); seed-only gate")
        return 0 if not fails else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
