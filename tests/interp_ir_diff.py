#!/usr/bin/env python3
"""interp_ir_diff.py — IR semantic-interpreter differential gate.

For every tests/cases/*.ore program the ORE-written IR pipeline (obec-ir)
compiles, the pipeline's SEMANTIC INTERPRETER (obec-ir --check, backed by
ore/stdlib/interp.ore) must produce byte-identical stdout to the pipeline's
native binary (obec-ir -> .s -> as+ld+run). This is the ORE-owned analog of
the Rust compiler's --check-execution gate: interp == native must hold.

Skipped cases (documented byte-for-byte gaps; not gate failures):
  - obec-ir exits nonzero on frontend language gaps: closures, ffi, ffi2,
    floats, functions, generics, linked-list, regalloc-stress;
  - the ORE IR interpreter does not model host extern calls (ffi/ffi2), the
    floating-point tail of regalloc-stress, or self-typecheck (it traps
    `code out of range`; the native reg and stack backends agree there);
  - the native binary crashes at runtime (Python reports signal deaths as
    negative return codes): tailcall — obec-ir's fixed 2KB stack frames
    exhaust the process stack at 100k-deep recursion while the interpreter
    executes it correctly.

Expected exit status is read from tests/cases/<name>.status via
expected_status.py; native exit status AND byte-identical stdout are
checked, and the interpreter must agree with the native stdout.

Exit 0 iff every comparable case agrees.
"""
import glob
import os
import shutil
import subprocess
import sys
import tempfile

from bounded import cpu_limit_rc, run_cpu
from expected_status import expected_status

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
SDKS = subprocess.check_output(["xcrun", "--sdk", "macosx",
                                "--show-sdk-path"]).decode().strip()

# Documented skip classes (FZ-TEST-004): a case is skipped ONLY when its
# observed failure mode matches a documented gap for that exact case name.
# Anything else is a gate failure. An all-skipped run is never green.
# The set contains only current frontend gaps; callable/loop cases are
# comparable here because the ORE IR now executes them on both paths.
NOC_SKIP = {
    "closures", "ffi", "ffi2", "floats", "functions",
    "generics", "linked-list", "regalloc-stress",
}
# Documented IR-interpreter gaps (exact case names): self-typecheck traps
# `code out of range` under the semantic interpreter while the native reg
# and stack backends agree on its output; ffi/ffi2/regalloc-stress do not
# model host extern calls or the FP tail.
INTERP_SKIP = {"ffi", "ffi2", "regalloc-stress", "self-typecheck"}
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


def ensure_shims(scratch):
    for src, obj in (("tools/free_raw_host.s", "shim.o"),
                     ("tools/vfs_host.s", "vfs_host.o"),
                     ("tools/clock_host.s", "clock_host.o")):
        dst = os.path.join(scratch, obj)
        if not os.path.isfile(dst):
            subprocess.check_call(["as", "-arch", "arm64", "-o", dst,
                                   os.path.join(ROOT, src)],
                                  stderr=subprocess.DEVNULL)


def build(scratch):
    ensure_shims(scratch)
    build_driver(scratch, "stdlib/obec-ir.ore", scratch + "/obecir.s")
    subprocess.check_call(["as", "-arch", "arm64", "-o",
                           scratch + "/obecir.o", scratch + "/obecir.s"])
    subprocess.check_call(["ld", "-arch", "arm64",
                           "-platform_version", "macos", "26.0", "26.1",
                           "-e", "_start", "-o", scratch + "/obecir.bin",
                           scratch + "/obecir.o",
                           scratch + "/shim.o",
                           scratch + "/vfs_host.o", scratch + "/clock_host.o", "-lSystem",
                           "-syslibroot", SDKS])
    return scratch + "/obecir.bin"


def run_check(obecir, src, cpu_s=120):
    """CPU-second bound (load-insensitive; see tests/bounded.py)."""
    try:
        s = run_cpu([obecir, "--check", src], cpu_s)
        if cpu_limit_rc(s.returncode):
            return ("CPU-LIMIT", -1, b"")
        return ("OK", s.returncode, s.stdout)
    except subprocess.TimeoutExpired:
        return ("HANG", -1, b"")
    except Exception as ex:
        return ("ERROR", -1, str(ex).encode()[:200])


def compile_run(scratch, obecir, src, name, cpu_s=120):
    """Compile and run natively; returns (status, rc, stdout)."""
    try:
        s = run_cpu([obecir, src], cpu_s)
        if cpu_limit_rc(s.returncode):
            return ("CPU-LIMIT", 0, b"")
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
                               os.path.join(scratch, "shim.o"),
                               os.path.join(scratch, "vfs_host.o"),
                               os.path.join(scratch, "clock_host.o"),
                               "-lSystem", "-syslibroot", SDKS],
                              stderr=subprocess.DEVNULL)
        r = run_cpu([os.path.join(scratch, name + ".bin")], cpu_s)
        if cpu_limit_rc(r.returncode):
            return ("CPU-LIMIT", 0, b"")
        return ("OK", r.returncode, r.stdout)
    except subprocess.TimeoutExpired:
        return ("HANG", -1, b"")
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
            ensure_shims(scratch)
            obecir = sys.argv[1]
        else:
            obecir = build(scratch)
        cases = sorted(glob.glob(os.path.join(ROOT, "tests", "cases",
                                              "*.ore")))
        npass = 0
        nskip_noc = 0
        nskip_interp = 0
        nskip_noa = 0
        nskip_crash = 0
        fails = []
        for src in cases:
            name = os.path.basename(src).replace(".ore", "")
            try:
                want_rc = expected_status(name)
            except Exception as ex:
                fails.append("%s: %s" % (name, ex))
                continue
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
            if nrc != want_rc:
                fails.append("%s: native exit status %d, expected %d"
                             % (name, nrc, want_rc))
                continue
            if name in INTERP_SKIP:
                nskip_interp += 1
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
        nskip = nskip_noc + nskip_interp + nskip_noa + nskip_crash
        # an all-skipped run is never green (FZ-TEST-004)
        if npass == 0 and not fails and nskip > 0:
            print("IR-INTERP-FAIL: every case skipped (%d); differential never executed" % nskip)
            return 1
        for f in fails:
            print("IR-INTERP-FAIL: " + f)
        print("ir interp differential: %d agree, %d fail, %d skipped "
              "(%d no-compile, %d interpreter-gap, %d no-assemble, %d native-crash)"
              % (npass, len(fails),
                 nskip,
                 nskip_noc, nskip_interp, nskip_noa, nskip_crash))
        return 0 if not fails else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
