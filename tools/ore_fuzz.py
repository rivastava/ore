#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# ore_fuzz.py — the ORE fuzz workflow.
#
# Deterministic half (no toolchain): gen writes a corpus with MANIFEST.tsv
# (name, kind, seed, sha256); replay reruns one case; min shrinks a case by
# line deletion while the classification is preserved.
# Execution half (seed compile-only, never assemble/link/run): run classifies
# each case as OK (rc 0), REJECT (rc 1 with a diagnostic), CRASH (signal
# death), or TIMEOUT (killed after --secs, default 20). Timeouts use
# subprocess (no `timeout(1)` dependency); every case runs exactly once.
# A CRASH or TIMEOUT fails the run loudly — the fuzzer never hides a
# compiler robustness hole (see deep expressions segfault the
# pre-fix seed; the fixed tree must REJECT them).
# Usage: ore_fuzz.py gen <seed> <count> <dir>
#        ore_fuzz.py run <dir> [--secs N]
#        ore_fuzz.py replay <file.ore> [--secs N]
#        ore_fuzz.py min <file.ore> [--secs N]
import os
import random
import subprocess
import sys

SEED_BIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "seed", "obecir")
DOMAINS = ("soup", "depth", "width")

def gen_soup(rng):
    alpha = "fnmainretu(){}[];:,.<>=!+-*/&|^% \t0123456789\"'x"
    n = rng.randint(1, 400)
    return "".join(rng.choice(alpha) for _ in range(n)) + "\n"

def gen_depth(rng):
    n = rng.randint(1, 1200)
    style = rng.randint(0, 2)
    if style == 0:
        return "fn main() -> int {\n" + "    if (1) {\n" * n + "    return 0;\n" + "    }\n" * n + "    return 1;\n}\n"
    if style == 1:
        return "fn main() -> int {\n    return " + "(" * n + "1" + ")" * n + ";\n    return 0;\n}\n"
    return "fn main() -> int {\n    var x = 1" + "+1" * n + ";\n    return x;\n}\n"

def gen_width(rng):
    n = rng.randint(1, 300)
    fields = ",\n".join("    f%d: int" % i for i in range(n))
    return "struct Big {\n%s,\n}\nfn main() -> int {\n    return 0;\n}\n" % fields

GENS = {"soup": gen_soup, "depth": gen_depth, "width": gen_width}

def cmd_gen(seed, count, outdir):
    seed = int(seed)
    count = int(count)
    if count <= 0 or count > 10000:
        print("ore_fuzz.py: count must be 1..10000", file=sys.stderr)
        return 2
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "MANIFEST.tsv"), "w", encoding="utf-8") as mf:
        mf.write("name\tkind\tseed\tsha256\n")
        for idx in range(count):
            rng = random.Random(seed + idx * 1000003)
            kind = DOMAINS[(seed + idx) % len(DOMAINS)]
            src = GENS[kind](rng)
            name = "f%04d_%s.ore" % (idx, kind)
            with open(os.path.join(outdir, name), "w", encoding="utf-8") as fh:
                fh.write(src)
            import hashlib
            mf.write("%s\t%s\t%d\t%s\n" % (name, kind, seed + idx, hashlib.sha256(src.encode()).hexdigest()))
    print("fuzz: generated %d cases in %s (seed %d)" % (count, outdir, seed))
    return 0

def classify(path, secs):
    try:
        p = subprocess.run([SEED_BIN, "--backend", "reg", "--dump-ir", path],
                           capture_output=True, text=True, timeout=secs)
    except subprocess.TimeoutExpired:
        return "TIMEOUT", ""
    if p.returncode == 0:
        return "OK", ""
    if p.returncode < 0:
        return "CRASH", "signal %d" % (-p.returncode)
    first = (p.stderr or "").strip().split("\n")
    first = first[0][:120] if first and first[0] else "rc=%d no diagnostic" % p.returncode
    return "REJECT", first

def cmd_run(outdir, secs):
    if not os.path.isdir(outdir):
        print("ore_fuzz.py: not a directory: %s" % outdir, file=sys.stderr)
        return 2
    names = sorted(f for f in os.listdir(outdir) if f.endswith(".ore"))
    if not names:
        print("ore_fuzz.py: no .ore cases in %s" % outdir, file=sys.stderr)
        return 2
    counts = {"OK": 0, "REJECT": 0, "CRASH": 0, "TIMEOUT": 0}
    bad = []
    for name in names:
        cls, detail = classify(os.path.join(outdir, name), secs)
        counts[cls] += 1
        print("%s %s %s" % (cls, name, detail))
        if cls in ("CRASH", "TIMEOUT"):
            bad.append(name)
    print("fuzz: OK=%d REJECT=%d CRASH=%d TIMEOUT=%d total=%d" % (
        counts["OK"], counts["REJECT"], counts["CRASH"], counts["TIMEOUT"], len(names)))
    if bad:
        print("fuzz: FAILING cases: %s" % " ".join(bad), file=sys.stderr)
        return 1
    return 0

def cmd_replay(path, secs):
    if not os.path.isfile(path):
        print("ore_fuzz.py: no such file: %s" % path, file=sys.stderr)
        return 2
    cls, detail = classify(path, secs)
    print("%s %s %s" % (cls, path, detail))
    return 0 if cls in ("OK", "REJECT") else 1

def cmd_min(path, secs):
    if not os.path.isfile(path):
        print("ore_fuzz.py: no such file: %s" % path, file=sys.stderr)
        return 2
    want, want_detail = classify(path, secs)
    if want in ("OK",):
        print("ore_fuzz.py: min: case already OK, nothing to shrink", file=sys.stderr)
        return 2
    lines = open(path, encoding="utf-8").read().split("\n")
    cur = lines[:]
    changed = True
    while changed:
        changed = False
        i = 0
        while i < len(cur):
            if cur[i].strip() == "":
                i += 1
                continue
            trial = cur[:i] + cur[i + 1:]
            open(path + ".trial", "w", encoding="utf-8").write("\n".join(trial))
            got, _ = classify(path + ".trial", secs)
            if got == want:
                cur = trial
                changed = True
            else:
                i += 1
    try:
        os.remove(path + ".trial")
    except OSError:
        pass
    open(path + ".min", "w", encoding="utf-8").write("\n".join(cur))
    print("fuzz: minimized %d -> %d lines (%s preserved): %s.min" % (len(lines), len(cur), want, path))
    return 0

def main(argv):
    if len(argv) < 2:
        print("usage: ore_fuzz.py (gen <seed> <count> <dir> | run <dir> | replay <f> | min <f>) [--secs N]", file=sys.stderr)
        return 2
    secs = 20
    args = []
    i = 1
    while i < len(argv):
        if argv[i] == "--secs":
            secs = int(argv[i + 1])
            i += 2
        else:
            args.append(argv[i])
            i += 1
    if not args:
        print("usage: ore_fuzz.py (gen|run|replay|min) ...", file=sys.stderr)
        return 2
    if args[0] == "gen" and len(args) == 4:
        return cmd_gen(args[1], args[2], args[3])
    if args[0] == "run" and len(args) == 2:
        return cmd_run(args[1], secs)
    if args[0] == "replay" and len(args) == 2:
        return cmd_replay(args[1], secs)
    if args[0] == "min" and len(args) == 2:
        return cmd_min(args[1], secs)
    print("usage: ore_fuzz.py (gen <seed> <count> <dir> | run <dir> | replay <f> | min <f>) [--secs N]", file=sys.stderr)
    return 2

if __name__ == "__main__":
    sys.exit(main(sys.argv))
