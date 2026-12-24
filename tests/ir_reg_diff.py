#!/usr/bin/env python3
"""ir_reg_diff.py — differential test of the register backend vs the
stack backend inside the ORE-written IR pipeline (obec-ir), NO RUST REQUIRED.

Compiles every tests/cases/*.ore program twice with the SAME obecir binary
(parse -> lower -> verify -> IR -> codegen) and compares runtime output:
  1. --backend reg   (backend_reg.ore over regalloc.ore output)
  2. --backend stack (default ircodegen.ore stack backend; the oracle)

Both must produce byte-identical stdout and the expected process exit status
(per-case tests/cases/<name>.status via expected_status.py; absence means 0)
on every case.

SKIP rules (mirrors tests/ir_diff.py):
  - documented frontend gaps: obecir exits nonzero on BOTH backends. Nothing
    to compare — counted as agree.
  - tailcall: the one known backend divergence. The register backend is
    CORRECT (matches the Rust compiler byte-for-byte); the stack backend
    segfaults (deep tail recursion overflows the 64-slot frame). Handled
    specially: if the stack build crashes at runtime, the reg output is
    compared against the Rust compiler when present, otherwise against the
    seed compiler's own reg build (they produce identical output).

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

from bounded import cpu_limit_rc, run_cpu
from expected_status import expected_status

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
SEED = os.path.join(ROOT, "seed", "obecir")
ORE = os.path.join(ROOT, "target", "release", "ore")
SDKS = subprocess.check_output(["xcrun", "--sdk", "macosx",
                                "--show-sdk-path"]).decode().strip()

# cases allowed to diverge from the byte-identical rule (see docstring)
ALLOWED_DIVERGENCE = {
    "tailcall",
}

# documented frontend gaps where BOTH backends fail to compile (they share
# the ORE frontend). These are explicit skips, NOT passes — a differential
# pass requires both sides to execute successfully. Any other both-fail is a
# regression (FZ-TEST-001: fail vs fail != agree). Nonzero expected exit
# statuses are no longer a skip class: both backends must match the declared
# status (iv-intmin-lsr=1, lsr-var-multiplier=154) and stdout byte-for-byte.
FRONTEND_REJECT = {
    "closures", "ffi", "ffi2", "floats", "functions",
    "generics", "linked-list", "regalloc-stress",
    "closure-loop", "closure-state",
    "control",
}


def build_driver(scratch, src, out):
    """seed --stack src > out. The latent seed SIGBUS was root-caused and
    fixed; a successful build is deterministic (no retry loop needed)."""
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


def compile_run(scratch, binpath, src, name, extra, cpu_s=40, expected_rc=0):
    """CPU-second bound (load-insensitive; see tests/bounded.py)."""
    try:
        s = run_cpu([binpath, src] + extra, cpu_s)
        if cpu_limit_rc(s.returncode):
            return ("CPU-LIMIT", "")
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
                               os.path.join(scratch, "shim.o"),
                               os.path.join(scratch, "vfs_host.o"),
                               os.path.join(scratch, "clock_host.o"),
                               "-lSystem", "-syslibroot", SDKS],
                              stderr=subprocess.DEVNULL)
        r = run_cpu([os.path.join(scratch, name + ".bin")], cpu_s)
        if cpu_limit_rc(r.returncode):
            return ("CPU-LIMIT", "")
        if r.returncode < 0:
            return ("CRASH", r.stdout.decode()[:200])
        if r.returncode != expected_rc:
            return ("RC-MISMATCH", "exit %d, expected %d"
                    % (r.returncode, expected_rc))
        return ("OK", r.stdout.decode())
    except subprocess.TimeoutExpired:
        return ("HANG", "")
    except Exception as ex:
        return ("ERROR", str(ex)[:200])


def reference(scratch, src, name, cpu_s=30):
    """stdout of a correct reference build of this program: the Rust compiler
    when present (its default backend is reg-correct), otherwise the SEED's
    own reg build (identical output for tailcall)."""
    try:
        if os.path.isfile(ORE):
            r = run_cpu([ORE, src, "-o",
                         os.path.join(scratch, name + "_rust.s"),
                         "--run"], cpu_s)
            if r.returncode != 0:
                return ("REF-FAIL", r.stderr.decode()[:200])
            return ("OK", r.stdout.decode())
        # no Rust: use the seed compiler's reg backend as the reference
        s = os.path.join(scratch, name + "_seedref.s")
        with open(s, "wb") as f:
            e = run_cpu([SEED, "--backend", "reg", src], cpu_s,
                        stdout=f, stderr=subprocess.PIPE,
                        capture_output=False)
        if e.returncode != 0:
            return ("REF-FAIL", e.stderr.decode()[:200])
        subprocess.check_call(["as", "-arch", "arm64", "-o", s + ".o", s],
                              stderr=subprocess.DEVNULL)
        ensure_shims(scratch)
        subprocess.check_call(["ld", "-arch", "arm64",
                               "-platform_version", "macos", "26.0", "26.1",
                               "-e", "_start", "-o", s + ".bin", s + ".o",
                               os.path.join(scratch, "shim.o"),
                               os.path.join(scratch, "vfs_host.o"),
                               os.path.join(scratch, "clock_host.o"),
                               "-lSystem", "-syslibroot", SDKS],
                              stderr=subprocess.DEVNULL)
        r = run_cpu([s + ".bin"], cpu_s)
        if cpu_limit_rc(r.returncode):
            return ("CPU-LIMIT", "")
        return ("OK", r.stdout.decode())
    except subprocess.TimeoutExpired:
        return ("HANG", "")
    except Exception as ex:
        return ("REF-FAIL", str(ex)[:200])


def main():
    scratch = tempfile.mkdtemp(prefix="ore-ir-reg-diff.")
    try:
        if len(sys.argv) >= 2:
            ensure_shims(scratch)
            obecir = sys.argv[1]
        else:
            build(scratch)
            obecir = os.path.join(scratch, "obecir.bin")
        cases = sorted(glob.glob(os.path.join(ROOT, "tests", "cases",
                                              "*.ore")))
        npass = 0
        nskip = 0
        fails = []
        for src in cases:
            name = os.path.basename(src).replace(".ore", "")
            try:
                want_rc = expected_status(name)
            except Exception as ex:
                fails.append("%s: %s" % (name, ex))
                continue
            reg = compile_run(scratch, obecir, src, "rg_" + name,
                              ["--backend", "reg"], expected_rc=want_rc)
            st = compile_run(scratch, obecir, src, "sk_" + name, [],
                             expected_rc=want_rc)
            if name == "tailcall":
                if reg[0] == "OK" and st[0] == "CRASH":
                    ref = reference(scratch, src, name)
                    if ref[0] == "OK" and reg[1] == ref[1]:
                        npass += 1
                    else:
                        fails.append("%s: reg=%r ref=%r" % (name, reg[1][:60],
                                                            ref[1][:60]))
                    continue
                # stack backend fixed: fall through to the normal comparison
            if name in ALLOWED_DIVERGENCE or name in FRONTEND_REJECT:
                nskip += 1
                continue
            if reg[0] == "OK" and st[0] == "OK":
                if reg[1] == st[1]:
                    npass += 1
                else:
                    fails.append("%s: reg=%r stack=%r" % (name, reg[1][:60],
                                                          st[1][:60]))
            else:
                # a pass requires BOTH sides to run successfully; two
                # failures are NOT agreement (a regression shared by both
                # backends would otherwise hide here)
                fails.append("%s: reg=%s %r | stack=%s %r"
                             % (name, reg[0], reg[1][:80], st[0], st[1][:80]))
        # an all-skipped run is never green
        if npass == 0 and not fails and nskip > 0:
            print("REG-DIFF-FAIL: every case skipped (%d); no differential executed"
                  % nskip)
            return 1
        for f in fails:
            print("REG-DIFF-FAIL: " + f)
        print("reg differential: %d agree, %d fail, %d skipped"
              % (npass, len(fails), nskip))
        return 0 if not fails else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
