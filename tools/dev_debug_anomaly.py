#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# dev_debug_anomaly.py — property checker (shared by the
# debug gate's assembler block and its tree-wide section).
#
# Reads a roundtrip MISS log for one <root>.ore compiled in <mir> and
# decides: CHARACTERIZED (every miss is an early-shifted mapping inside a
# file that contains a dup-dropped #include for this root's expansion —
# uniform positive shift per file), ABSENT (no misses: the anomaly is
# gone — delete the callers' anomaly blocks and extend the exact corpus),
# or DRIFTED <reason> (anything else: fix or re-characterize loudly).
# Usage: dev_debug_anomaly.py <mir> <miss-log> <root.ore>
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ore_debug import decl_matches


def dupfiles_for(mir, root):
    seen = set()
    dup = set()

    def visit(path):
        try:
            lines = open(mir + "/" + path).read().split("\n")
        except OSError:
            return
        for ln in lines:
            m = re.match(r'^#include "([^"]+)"$', ln)
            if not m:
                continue
            tgt = m.group(1)
            if tgt in seen:
                dup.add(path)
            else:
                seen.add(tgt)
                visit(tgt)

    seen.add(root)
    visit(root)
    return dup


def main():
    mir, errpath, root = sys.argv[1], sys.argv[2], sys.argv[3]
    dup = dupfiles_for(mir, root)
    misses = []
    bad = []
    perfile = {}
    for ln in open(errpath).read().split("\n"):
        if "MISS" not in ln:
            continue
        m = re.search(r"MISS (\S+): .*?(\S+):(\d+) does not declare", ln)
        if not m:
            bad.append("unparsed")
            continue
        name, f, line = m.group(1), m.group(2), int(m.group(3))
        misses.append((name, f, line))
        if f not in dup:
            bad.append("non-dup-file")
            continue
        try:
            src = open(mir + "/" + f).read().split("\n")
        except OSError:
            bad.append("nofile")
            continue
        hit = None
        for d in (-4, -3, -2, -1, 0, 1, 2, 3, 4):
            l = line + d
            if 1 <= l <= len(src) and decl_matches(src[l - 1], name):
                hit = d
                break
        if hit is None or hit <= 0:
            bad.append("non-early-shift")
            continue
        perfile.setdefault(f, set()).add(hit)
    if not misses:
        print("ABSENT")
        return 0
    for f, hits in perfile.items():
        if len(hits) != 1:
            bad.append("non-uniform-per-file")
            break
    if not bad:
        print("CHARACTERIZED %d" % len(misses))
    else:
        print("DRIFTED %s" % bad[0])
    return 0


if __name__ == "__main__":
    sys.exit(main())
