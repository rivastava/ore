#!/usr/bin/env python3
"""T2.2 fuzz driver: deterministic generation + O0/T0/T2 differentials.

Generates opt-domain programs with fixed seeds (reusing s0_fuzz's
generator), runs each under --noopt / --opt-tier=t0 / --opt-tier=t2 with
verifier checks on, and requires rc==0, verify-clean, zero T2-REJECT and
byte-identical stdout across tiers. Passing programs materialize into
ore/tests/t2_fuzz_corpus/ with expected outputs and a manifest.
Divergences are reported with reproducers, never silently dropped.

Usage: python3 ore/tools/t2_fuzz.py [--seeds 7,42,99] [--count 10]
                                     [--materialize] [--seed SEED_RUN]
"""
import argparse
import hashlib
import os
import random
import subprocess
import sys
import tempfile

TOOLS = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)
from s0_fuzz import gen_opt  # noqa: E402 (reuses the S0.8 generator)

ORE_SH = os.path.join(ROOT, "tools", "ore.sh")
CORPUS = os.path.join(ROOT, "tests", "t2_fuzz_corpus")


def run_tier(path, tier, timeout=90):
    import signal
    cmd = [ORE_SH, "--run", tier, path] if tier else [ORE_SH, "--run", path]
    env = dict(os.environ)
    env["ORE_VERIFY_IR"] = "1"
    # New session per run so a timeout kills the whole process group
    # (ore.sh children such as out.bin must never outlive the harness).
    proc = subprocess.Popen(cmd, cwd=ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, env=env,
                            start_new_session=True)
    try:
        out, err = proc.communicate(timeout=timeout)
        return proc.returncode, out, err
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            out, err = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            out, err = "", ""
        return -99, out or "", (err or "") + "TIMEOUT"


def check_prog(prog, label, verbose=False):
    with tempfile.NamedTemporaryFile(suffix=".ore", delete=False,
                                     dir=os.path.join(ROOT, "tests"),
                                     mode="w") as tmp:
        tmp.write(prog)
        path = tmp.name
    try:
        outs = {}
        for tier in ["--noopt", "--opt-tier=t0", "--opt-tier=t2"]:
            rc, out, err = run_tier(path, tier)
            outs[tier] = (rc, out, err)
        rc0, out0, err0 = outs["--noopt"]
        rct, outt, errt = outs["--opt-tier=t0"]
        rc2, out2, err2 = outs["--opt-tier=t2"]
        combined = out0 + err0 + outt + errt + out2 + err2
        if "TIMEOUT" in combined:
            return False, "%s HANG" % label, None
        for tier, (rc, out, err) in outs.items():
            blob = out + err
            if "VERIFY-FAIL" in blob or "OPT: abort" in blob:
                return False, "%s VERIFY-FAIL tier=%s rc=%d err=%r" % (
                    label, tier, rc, blob[:200]), prog
            if rc != 0:
                return False, "%s COMPILE-FAIL tier=%s rc=%d err=%r" % (
                    label, tier, rc, blob[:200]), prog
        if "T2-REJECT" in out2 + err2:
            return False, "%s T2-REJECT tier=t2 out=%r" % (
                label, (out2 + err2)[:200]), prog
        if not (out0 == outt == out2):
            return False, "%s OUTPUT-DIVERGENCE o0=%r t0=%r t2=%r" % (
                label, out0[:80], outt[:80], out2[:80]), prog
        return True, "%s PASS %d lines" % (label, len(out0.splitlines())), (prog, out0)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--seeds", default="7,42,99")
    ap.add_argument("--count", type=int, default=10)
    ap.add_argument("--materialize", action="store_true",
                    help="write passing programs to tests/t2_fuzz_corpus/")
    args = ap.parse_args()
    seeds = [int(x) for x in args.seeds.split(",")]
    npass, nfail = 0, 0
    failures = []
    materialized = []
    for seed in seeds:
        for idx in range(args.count):
            rnd = random.Random((seed << 16) + idx)
            prog, _ = gen_opt(rnd, idx)
            label = "seed=%d idx=%d" % (seed, idx)
            ok, msg, data = check_prog(prog, label)
            print(msg, flush=True)
            if ok:
                npass += 1
                if args.materialize:
                    materialized.append((seed, idx, data[0], data[1]))
            else:
                nfail += 1
                failures.append((label, msg, data))
    if args.materialize and materialized:
        os.makedirs(CORPUS, exist_ok=True)
        lines = ["# T2 fuzz corpus manifest: seed\tidx\tsha256\tstdout_lines",
                 "# generator: s0_fuzz.gen_opt, deterministic per (seed, idx)",
                 "# acceptance: rc==0, verify-clean, zero T2-REJECT, O0==T0==T2 stdout"]
        for seed, idx, prog, out in materialized:
            name = "f%d_%d.ore" % (seed, idx)
            with open(os.path.join(CORPUS, name), "w") as fh:
                fh.write(prog)
            with open(os.path.join(CORPUS, name + ".expected"), "w") as fh:
                fh.write(out)
            sha = hashlib.sha256(prog.encode()).hexdigest()
            lines.append("%d\t%d\t%s\t%d" % (seed, idx, sha, len(out.splitlines())))
        with open(os.path.join(CORPUS, "MANIFEST.tsv"), "w") as fh:
            fh.write("\n".join(lines) + "\n")
        print("materialized %d programs" % len(materialized))
    print("t2_fuzz: pass=%d fail=%d RETRIES=0" % (npass, nfail))
    for label, msg, data in failures:
        if data and not isinstance(data, tuple):
            fp = "/tmp/t2_fuzz_fail_%s.ore" % label.replace(" ", "_").replace("=", "-")
            with open(fp, "w") as fh:
                fh.write(data)
            print("reproducer: %s" % fp)
    return 1 if nfail else 0


if __name__ == "__main__":
    sys.exit(main())
