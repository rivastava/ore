#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# ore_pkg.py — the ORE package tool.
#
# A package is a directory; its IDENTITY is the sha256 over the sorted
# `relpath + NUL + file-sha256 + NUL` stream (content only: names, bytes,
# nothing ambient — mtimes, owners, absolute paths never enter).
# Subcommands (deterministic, read-only except `record`):
#   id <dir>          print the identity hash
#   record <dir>      write <dir>/.orepkg_id (identity + file count)
#   verify <dir>      recompute; Ok iff it matches .orepkg_id (tamper /
#                     substitution / truncation all fail loudly, naming the
#                     first divergence class)
#   graph <dir>...    include graph over #include lines: print edges
#                     `a -> b`; cycles and missing targets fail loudly
#                     (exit 1); conflict = two roots resolving the same
#                     relative include to different bytes (exit 1).
# No network, no registry, no ambient authority. Exit 2 on tool errors.
import hashlib
import os
import sys
if __name__ == "__main__":
    if sys.argv[1:2] == ["--python-oracle"]:
        del sys.argv[1]
    else:
        executable = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ore_pkg.sh")
        os.execv(executable, [executable, *sys.argv[1:]])

def files_of(root):
    out = []
    for dp, dns, fns in os.walk(root):
        dns.sort()
        for fn in sorted(fns):
            if fn == ".orepkg_id":
                continue
            p = os.path.join(dp, fn)
            out.append(os.path.relpath(p, root))
    return sorted(out)

def sha_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            b = fh.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()

def identity(root):
    h = hashlib.sha256()
    for rel in files_of(root):
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update(sha_file(os.path.join(root, rel)).encode("ascii"))
        h.update(b"\0")
    return h.hexdigest(), len(files_of(root))

def cmd_id(root):
    ident, n = identity(root)
    print("%s  files=%d" % (ident, n))
    return 0

def cmd_record(root):
    ident, n = identity(root)
    with open(os.path.join(root, ".orepkg_id"), "w", encoding="utf-8") as fh:
        fh.write("identity=%s\nfiles=%d\n" % (ident, n))
    print("recorded %s files=%d" % (ident, n))
    return 0

def cmd_verify(root):
    idpath = os.path.join(root, ".orepkg_id")
    try:
        with open(idpath, "r", encoding="utf-8") as fh:
            rec = fh.read().split()
    except OSError:
        print("ore_pkg.py: verify: no .orepkg_id in %s (record first)" % root, file=sys.stderr)
        return 1
    want = None
    for tok in rec:
        if tok.startswith("identity="):
            want = tok[len("identity="):]
    ident, n = identity(root)
    if want is None:
        print("ore_pkg.py: verify: malformed .orepkg_id in %s" % root, file=sys.stderr)
        return 1
    if ident != want:
        print("ore_pkg.py: verify: MISMATCH in %s: recorded=%s live=%s (tamper/substitution/truncation)" % (root, want, ident), file=sys.stderr)
        return 1
    print("verify: OK %s files=%d" % (ident, n))
    return 0

def includes_of(path):
    incs = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for ln in fh:
                if ln.startswith('#include "') and ln.rstrip("\n").endswith('"'):
                    incs.append(ln[len('#include "'):-2])
    except OSError:
        pass
    return incs

def cmd_graph(roots):
    # nodes: (root, relpath); edges resolve relative to the including file.
    edges = []
    seen = {}
    failed = False
    N = os.path.normpath  # node identity: walk paths may carry `//` from a
    for root in roots:    # trailing-slash TMPDIR while resolutions are
        for rel in files_of(root):  # normpath'd — same file, one node.
            if not rel.endswith(".ore"):
                continue
            full = N(os.path.join(root, rel))
            for inc in includes_of(full):
                base = os.path.dirname(full)
                cand = os.path.normpath(os.path.join(base, inc))
                if not os.path.isfile(cand):
                    cand2 = os.path.normpath(os.path.join(root, inc))
                    if os.path.isfile(cand2):
                        cand = cand2
                    else:
                        print("ore_pkg.py: graph: missing include %s from %s" % (inc, full), file=sys.stderr)
                        failed = True
                        continue
                edges.append((full, cand))
                key = inc
                digest = sha_file(cand)
                if key in seen and seen[key] != digest:
                    print("ore_pkg.py: graph: CONFLICT: %s resolves to different bytes via %s" % (inc, full), file=sys.stderr)
                    failed = True
                seen[key] = digest
    for a, b in sorted(set(edges)):
        print("%s -> %s" % (a, b))
    # Cycle check over the resolved graph.
    adj = {}
    for a, b in edges:
        adj.setdefault(a, []).append(b)
    color = {}
    stack = []
    def visit(u):
        color[u] = 1
        stack.append(u)
        for v in adj.get(u, []):
            if color.get(v) == 1:
                print("ore_pkg.py: graph: CYCLE: %s" % (" -> ".join(stack + [v])), file=sys.stderr)
                return True
            if color.get(v) is None and visit(v):
                return True
        stack.pop()
        color[u] = 2
        return False
    cyclic = any(visit(u) for u in adj if color.get(u) is None)
    if cyclic:
        failed = True
    return 1 if failed else 0

def main(argv):
    if len(argv) < 3 or argv[1] not in ("id", "record", "verify", "graph"):
        print("usage: ore_pkg.py (id|record|verify <dir> | graph <dir>...)", file=sys.stderr)
        return 2
    try:
        if argv[1] == "graph":
            return cmd_graph(argv[2:])
        root = argv[2]
        if not os.path.isdir(root):
            print("ore_pkg.py: not a directory: %s" % root, file=sys.stderr)
            return 2
        if argv[1] == "id":
            return cmd_id(root)
        if argv[1] == "record":
            return cmd_record(root)
        if argv[1] == "verify":
            return cmd_verify(root)
    except OSError as e:
        print("ore_pkg.py: %s" % e, file=sys.stderr)
        return 2
    return 2

if __name__ == "__main__":
    sys.exit(main(sys.argv))
