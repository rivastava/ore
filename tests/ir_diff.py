#!/usr/bin/env python3
"""ir_diff.py — pair differential test of the ORE-written IR pipeline,
NO RUST REQUIRED.

Compiles every tests/cases/*.ore program two ways and compares runtime
output:
  1. obecir (parse -> lower (AST->IR) -> verify -> IR stack codegen -> .s)
  2. obec (frontend -> direct stack backend -> .s)  [the binding oracle]

Both drivers are built under the SEED compiler (tools/ore.sh --stack, no
Rust); both binaries must produce byte-identical output on every case.

KNOWN-EXPECTED divergences (documented gaps; do NOT fix here):
  - ffi, ffi2: extern float calls not wired through the IR driver
  - regalloc-stress: float literals misparse as field accesses in the
    ORE frontend (both ORE backends are wrong; rust-only feature)
  - self-ast: ir is CORRECT and matches the Rust compiler; the stack
    backend prints nothing
  - coerce, floats, functions: the legacy direct stack backend `obec`
    mishandles float conversions/calls (the IR driver is correct); these
    cases remain outside this two-backend comparison
  - FRONTEND_REJECT: documented direct-backend gaps (legacy `obec` cannot
    compile/link S3 constructs, Slice runtime users, or the array-literal
    internal calls); the IR/reg/stack/interp differentials and test.sh
    cover those cases.

Expected exit status is read from tests/cases/<name>.status via
expected_status.py; both drivers must exit with that status and produce
byte-identical stdout.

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
SDKS = subprocess.check_output(["xcrun", "--sdk", "macosx",
                                "--show-sdk-path"]).decode().strip()

# cases allowed to diverge (frontend language gaps, see module docstring)
ALLOWED_DIVERGENCE = {
    "ffi", "ffi2",
    "regalloc-stress", "self-ast",
    # Both default (stack) pipelines overflow at 100k-deep recursion
    # (tailcall has no tail-call elimination on the stack backends).
    # tests/ir_reg_diff.py covers tailcall with its documented reg-vs-stack
    # special case; the general runner runs tailcall through the reg backend.
    "tailcall",
    # float casts/literals: documented direct-backend gap — the legacy
    # stack backend (obec) treats floats as ints (coerce prints 14 bytes vs
    # the expected 22), while the IR driver/seed are correct. Not a seed
    # correctness regression; all three run in test.sh (coerce unskipped).
    "coerce", "floats", "functions",
}

# documented direct-backend gaps. `obec` is the legacy AST stack backend and
# intentionally does not consume the typed callable/generic/const/Result
# constructs owned by the S3 IR path; it also emits unassemblable symbolic
# calls for array literals (arr-mut/arrays/bubblesort/self-stringutil/
# struct-arrays) and cannot link the Slice runtime used by self-typecheck.
# Those cases are covered by the general runner, tests/array_lit/run.sh, the
# IR/reg/stack/interp differentials and s3_gate/s3_three_compiler; comparing
# them to `obec` would only test an unsupported legacy consumer. The names
# are explicit so a new gap cannot be hidden accidentally.
FRONTEND_REJECT = {
    "closures", "generics", "linked-list",
    "self-typecheck", "struct-arrays",
    "arr-mut", "arrays", "bubblesort", "closure-loop", "closure-state",
    "control", "self-stringutil",
    "fnptr", "method", "r1-verifier-negative",
    "identity-rename", "identity-rename2", "identity-reorder", "identity-reorder2",
    "s3-r10-const",
    "s3-r3-large-closure-call",
    "s3-r2-generic-pointer", "s3-r2-generic-renamed", "s3-r2-generics",
    "s3-r2-nominal", "s3-r2-value-generic",
    "s3-r3-aggregate-capture", "s3-r3-closure-call", "s3-r3-direct-fnptr",
    "s3-r3-mutable-capture", "s3-r3-nonint", "s3-r3-shared-capture",
    "s3-r4-bound", "s3-r4-dynamic", "s3-r4-generated-witness",
    "s3-r5-method-identity", "s3-r5-receivers", "s3-r5-visibility",
    "s3-r6-generic-layout",
    "s3-r7-generic-slice", "s3-r7-iteration-control", "s3-r7-range-mutable",
    "s3-r7-slice-iteration",
    "s3-r8-cleanup-error", "s3-r8-generic-result", "s3-r8-try",
    # FI-REQ-022-B checked-lane fixtures: these route raw pointer accesses
    # through checked_read/checked_write, whose bodies use slice_from_ptr/
    # slice_len (same slice runtime as the s3-r7-* cases above). The legacy
    # AST stack backend `obec` does not link the slice runtime (ld: undefined
    # _slice_from_ptr/_slice_len), so the direct-stack oracle cannot execute
    # them; the IR driver, interpreter, corpus and native diffs cover them.
    "s0_semantics", "statics", "static-nulladdr", "self-parser",
}


def build_driver(scratch, src, out):
    """seed --stack src > out. The latent seed SIGBUS was root-caused and
    fixed; builds are deterministic (no retry loop needed)."""
    subprocess.run([ORE_SH, "--stack", src, out],
                   stderr=subprocess.DEVNULL, check=True)


def build_shims(scratch):
    # T0 R6: hosted binaries need the reclamation + VFS mechanism shims
    # (tasks get them from rt.ore / arch leaves instead).
    for src, obj in (("tools/free_raw_host.s", "shim.o"),
                     ("tools/vfs_host.s", "vfs_host.o"),
                     ("tools/clock_host.s", "clock_host.o")):
        subprocess.check_call(["as", "-arch", "arm64", "-o",
                               os.path.join(scratch, obj),
                               os.path.join(ROOT, src)])


def build(scratch):
    build_shims(scratch)
    build_driver(scratch, "stdlib/obec-ir.ore", scratch + "/obecir.s")
    subprocess.check_call(["as", "-arch", "arm64", "-o",
                           scratch + "/obecir.o", scratch + "/obecir.s"])
    subprocess.check_call(["ld", "-arch", "arm64",
                           "-platform_version", "macos", "26.0", "26.1",
                           "-e", "_start", "-o", scratch + "/obecir.bin",
                           scratch + "/obecir.o", scratch + "/shim.o",
                           scratch + "/vfs_host.o", scratch + "/clock_host.o", "-lSystem",
                           "-syslibroot", SDKS])
    build_driver(scratch, "stdlib/obec.ore", scratch + "/obec.s")
    subprocess.check_call(["as", "-arch", "arm64", "-o",
                           scratch + "/obec.o", scratch + "/obec.s"])
    subprocess.check_call(["ld", "-arch", "arm64",
                           "-platform_version", "macos", "26.0", "26.1",
                           "-e", "_start", "-o", scratch + "/obec.bin",
                           scratch + "/obec.o", scratch + "/shim.o",
                           scratch + "/vfs_host.o", scratch + "/clock_host.o", "-lSystem",
                           "-syslibroot", SDKS])


def compile_run(scratch, binpath, src, name, cpu_s=20, expected_rc=0):
    """CPU-second bound (load-insensitive; see tests/bounded.py)."""
    try:
        s = run_cpu([binpath, src], cpu_s)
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
        if r.returncode != expected_rc:
            return ("RC-MISMATCH", "exit %d, expected %d"
                    % (r.returncode, expected_rc))
        return ("OK", r.stdout.decode())
    except subprocess.TimeoutExpired:
        return ("HANG", "")
    except Exception as ex:
        return ("ERROR", str(ex)[:200])


def main():
    scratch = tempfile.mkdtemp(prefix="ore-ir-diff.")
    try:
        if len(sys.argv) >= 3:
            build_shims(scratch)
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
            try:
                want_rc = expected_status(name)
            except Exception as ex:
                fails.append("%s: %s" % (name, ex))
                continue
            ir = compile_run(scratch, obecir, src, "ir_" + name,
                             expected_rc=want_rc)
            st = compile_run(scratch, obec, src, "st_" + name,
                             expected_rc=want_rc)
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
