#!/usr/bin/env python3
"""driver_diff.py — front-end differential test of the ORE-written compiler
driver, NO RUST REQUIRED.

Builds stdlib/orec.ore (the ore compiler driver: lexer -> parser -> AST ->
type checker, all written in ore) under the SEED compiler and checks
accept/reject verdicts on every tests/driver/{valid,invalid}/*.ore program.

Primary gate (always): the seed's stack pipeline and its reg pipeline must
agree on compile/reject for every driver program — both run the same ORE
frontend, so a divergence here would be a real regression.

Oracle (only when target/release/ore is present): orec's verdict must match
the Rust compiler's verdict — the original ore-in-ore vs ore-in-Rust parity.

Self-cleaning: all scratch files live in a mktemp dir removed on exit.
"""
import os
import shutil
import subprocess
import sys
import tempfile

# Documented Rust-oracle gaps: cases where the current ORE stack/reg decision is
# the contract (both tiers agree) and the historical Rust reference is known to
# differ. Same-block `var` shadowing: the current ORE contract rejects redeclaration
# in the same block (`x redeclared in the same block`) while the historical Rust
# frontend accepts it; the seed stack==reg check still runs for these, and orec
# agrees with the seed (reject). Not a weakening of the ORE-owned gate.
RUST_ORACLE_SKIP = {
    "shadow-var.ore",
    "shadow-type-conflict.ore",
}

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SEED = os.path.join(ROOT, "seed", "obecir")
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
ORE = os.path.join(ROOT, "target", "release", "ore")


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def build_with_retry(cmd, attempts=1):
    """Run once. The latent seed SIGBUS was root-caused (verifier read
    f.vty[-1] on legal IBr(-1)/IRet(-1) sentinels) and fixed; builds are
    deterministic, so no retry loop is needed."""
    return sh(cmd)


def main():
    if not os.path.isfile(SEED):
        print("driver_diff: seed/obecir missing (restore from git)")
        return 1
    rust_present = os.path.isfile(ORE)

    scratch = tempfile.mkdtemp(prefix="ore-driver.", dir=os.environ.get("TMPDIR", "/tmp"))
    try:
        # build the ore compiler driver under the SEED (stack pipeline)
        r = build_with_retry([ORE_SH, "--stack", os.path.join(ROOT, "stdlib", "orec.ore"),
                              os.path.join(scratch, "orec.s")])
        if r.returncode != 0:
            print("driver_diff: compiling orec.ore failed:\n" + r.stderr)
            return 1
        for src, obj in (("tools/free_raw_host.s", "shim.o"),
                           ("tools/vfs_host.s", "vfs_host.o"),
                           ("tools/clock_host.s", "clock_host.o")):
            r = sh(["as", "-arch", "arm64", "-o", os.path.join(scratch, obj),
                    os.path.join(ROOT, src)])
            if r.returncode != 0:
                print("driver_diff: shim as failed:\n" + r.stderr)
                return 1
        r = sh(["as", "-arch", "arm64", "-o", os.path.join(scratch, "orec.o"),
                os.path.join(scratch, "orec.s")])
        if r.returncode != 0:
            print("driver_diff: as failed:\n" + r.stderr)
            return 1
        sdk = sh(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
        r = sh(["ld", "-arch", "arm64", "-platform_version", "macos", "26.0", "26.1",
                "-e", "_start", "-o", os.path.join(scratch, "orec.bin"),
                os.path.join(scratch, "orec.o"), os.path.join(scratch, "shim.o"),
                os.path.join(scratch, "vfs_host.o"), os.path.join(scratch, "clock_host.o"), "-lSystem", "-syslibroot", sdk])
        if r.returncode != 0:
            print("driver_diff: ld failed:\n" + r.stderr)
            return 1
        orec = os.path.join(scratch, "orec.bin")

        def seed_verdict(path, stack):
            """True if the seed pipeline compiles `path`."""
            if stack:
                args = [SEED, "--stack", path]
            else:
                args = [SEED, "--backend", "reg", path]
            with open(os.path.join(scratch, "seed.s"), "w") as out:
                r = subprocess.run(args, stdout=out, stderr=subprocess.DEVNULL)
            return r.returncode == 0

        total = 0
        seed_fails = []
        rust_fails = []

        def check(kind_dir):
            nonlocal total
            d = os.path.join(ROOT, "tests", "driver", kind_dir)
            for f in sorted(os.listdir(d)):
                if not f.endswith(".ore"):
                    continue
                path = os.path.join(d, f)
                total += 1

                # primary: seed stack vs seed reg verdicts must agree
                st = seed_verdict(path, stack=True)
                rg = seed_verdict(path, stack=False)
                if st != rg:
                    seed_fails.append("%s: seed stack %s vs seed reg %s"
                                      % (f, "accept" if st else "reject",
                                         "accept" if rg else "reject"))

                # oracle: orec (ORE-written frontend) vs the Rust compiler
                if rust_present and f not in RUST_ORACLE_SKIP:
                    rust_accept = sh([ORE, path, "-o",
                                      os.path.join(scratch, "v.s")]).returncode == 0
                    out = sh([orec, path]).stdout
                    orec_ok = "OK\n" in out
                    if orec_ok != rust_accept:
                        rust_fails.append("%s: orec verdict %s but Rust %s (%s)"
                                          % (f, "OK" if orec_ok else "ERROR",
                                             "accept" if rust_accept else "reject",
                                             " ".join(out.split())))

        check("valid")
        check("invalid")

        for f in seed_fails:
            print("DRIVER-DIFF-FAIL: " + f)
        for f in rust_fails:
            print("DRIVER-DIFF-FAIL: " + f)
        print("driver differential: %d/%d agree (seed stack==reg verdicts)"
              % (total - len(seed_fails), total))
        if rust_present:
            print("driver differential: orec vs Rust oracle %d/%d agree (%d documented oracle gap(s) skipped)"
                  % (total - len(rust_fails), total, len(RUST_ORACLE_SKIP)))
        else:
            print("driver differential: orec-vs-Rust oracle absent (no target/release/ore); seed-only gate")
        return 0 if not (seed_fails or rust_fails) else 1
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
