#!/usr/bin/env python3
"""SH1 readiness dashboard.

Measures how much of the ORE compiler's own source is accepted by the
ORE-written frontend, so progress toward self-hosting is quantitative rather
than a list of unsupported features.

For each tracked source file it runs the orec frontend (ore-in-ore type
checker) and classifies the verdict. It also greps the frontend's own feature
matrix to report per-feature readiness.

Note: this script tests the frontend only; the ORE-written backend is
separately gated by tests/backend_diff.py.

Usage: tools/sh1_metrics.py
"""
import csv
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE = os.path.join(ROOT, "target", "release", "ore")

FEATURES = os.path.join(ROOT, "tools", "FEATURES.csv")
SRC = [
    ("stdlib/front.ore", "frontend"),
    ("stdlib/orec.ore", "driver"),
    ("src/lexer.rs", "rust"),
    ("src/parser.rs", "rust"),
    ("src/ast.rs", "rust"),
    ("src/lower.rs", "rust"),
    ("src/opt.rs", "rust"),
    ("src/loops.rs", "rust"),
    ("src/ir.rs", "rust"),
    ("src/cfg.rs", "rust"),
    ("src/interp.rs", "rust"),
    ("src/verify.rs", "rust"),
    ("src/codegen.rs", "rust"),
    ("src/regalloc.rs", "rust"),
]


def sh(args):
    return subprocess.run(args, capture_output=True, text=True)


def main():
    # feature readiness from the matrix
    rows = list(csv.reader(open(FEATURES)))
    ready = []
    partial = []
    blocked = []
    for r in rows[1:]:
        if not r:
            continue
        f, _, ofe, _, _, _, _ = r[:7]
        if ofe == "full":
            ready.append(f)
        elif ofe == "partial":
            partial.append(f)
        else:
            blocked.append(f)

    print("SH1 readiness (ORE-written frontend)")
    print("=" * 50)
    print(f"features READY    : {len(ready)}  {', '.join(ready)}")
    print(f"features PARTIAL  : {len(partial)}  {', '.join(partial)}")
    print(f"features BLOCKED  : {len(blocked)}  {', '.join(blocked)}")

    # files accepted by the orec frontend
    print()
    print("compiler files vs ORE-written frontend")
    print("-" * 50)
    accepted = 0
    total = 0
    detail = []
    for path, kind in SRC:
        ap = os.path.join(ROOT, path)
        if not os.path.isfile(ap):
            continue
        total += 1
        if kind == "rust":
            verdict = "N/A (Rust source, not ORE)"
        else:
            r = sh([ORE, os.path.join(ROOT, "stdlib", "orec.ore"), "-o",
                    "/tmp/sh1_orec.s"])
            if r.returncode != 0:
                verdict = "driver-build-fail"
            else:
                # orec is a binary; rebuild it under scratch? use prebuilt path
                sdk = sh(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).stdout.strip()
                r = sh(["as", "-arch", "arm64", "-o", "/tmp/sh1_orec.o",
                        "/tmp/sh1_orec.s"])
                if r.returncode != 0:
                    verdict = "asm-fail"
                else:
                    r = sh(["ld", "-arch", "arm64", "-platform_version", "macos",
                            "26.0", "26.1", "-e", "_start", "-o", "/tmp/sh1_orec.bin",
                            "/tmp/sh1_orec.o", "-lSystem", "-syslibroot", sdk])
                    if r.returncode != 0:
                        verdict = "link-fail"
                    else:
                        r = sh(["/tmp/sh1_orec.bin", ap])
                        verdict = "ACCEPTED" if r.returncode == 0 else "REJECTED"
        detail.append((path, verdict))
        if verdict == "ACCEPTED":
            accepted += 1

    for path, verdict in detail:
        print(f"  {path:28s} {verdict}")
    print("-" * 50)
    print(f"frontend source files accepted: {accepted}/{total} (driver + frontend lib)")


if __name__ == "__main__":
    main()
