#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# ore_lint.py — the ORE linter.
#
# Read-only: reports findings, never modifies sources (the gate asserts byte
# identity before/after). Two explicit classes:
#   semantic (likely wrong, compiler accepts):
#     S1 eager-guard .... `&&`/`||` in a statement that also indexes `a[i]`.
#                        ORE &&/|| are eager, so the guard does not protect
#                        the index; use nested `if`s (SOV-006 class).
#   nonsemantic (hygiene, never semantic):
#     N1 trailing-whitespace, N2 tab-indentation, N3 missing-final-newline,
#     N4 line-over-200-columns.
# Findings print as `path:line: CODE message`. Exit 0 iff clean, 1 iff
# findings, 2 on tool error (unreadable file, unlexable input).
import os
import sys

# Keep the frozen Python oracle for explicit differential testing only.
if __name__ == "__main__":
    if sys.argv[1:2] == ["--python-oracle"]:
        del sys.argv[1]
    else:
        executable = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ore_lint.sh")
        os.execv(executable, [executable, *sys.argv[1:]])

def _load_fmt():
    import importlib.util
    here = os.path.dirname(os.path.abspath(__file__))
    spec = importlib.util.spec_from_file_location(
        "ore_fmt", os.path.join(here, "ore_fmt.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod

ore_fmt = _load_fmt()

MAX_COLS = 200

def lint_file(path):
    try:
        with open(path, "r", encoding="utf-8") as fh:
            src = fh.read()
    except OSError as e:
        return None, ["%s:0: TOOL cannot read: %s" % (path, e)]
    findings = []
    lines = src.split("\n")
    for idx, ln in enumerate(lines, 1):
        if ln != ln.rstrip(" \t\r"):
            findings.append("%s:%d: N1 trailing whitespace" % (path, idx))
        if ln.startswith("\t") or "\t" in ln[:len(ln) - len(ln.lstrip())]:
            findings.append("%s:%d: N2 tab indentation" % (path, idx))
        if len(ln) > MAX_COLS:
            findings.append("%s:%d: N4 line exceeds %d columns (%d)" % (path, idx, MAX_COLS, len(ln)))
    if src and not src.endswith("\n"):
        findings.append("%s:%d: N3 missing final newline" % (path, len(lines)))
    # S1 needs tokens: fail-closed lex (same owner as the formatter).
    try:
        toks = ore_fmt.lex(src, path)
    except ValueError as e:
        return None, ["%s:0: TOOL %s" % (path, e)]
    # Statements are token runs between `;` `{` `}` (comments ignored).
    stmt = []
    for kind, text, line in toks:
        if kind == "comment":
            continue
        if text in ";{}":
            check_stmt(path, stmt, findings)
            stmt = []
        else:
            stmt.append((kind, text, line))
    check_stmt(path, stmt, findings)
    return findings, []

def check_stmt(path, stmt, findings):
    has_guard = False
    guard_line = 0
    has_index = False
    for kind, text, line in stmt:
        if kind == "op" and text in ("&&", "||"):
            has_guard = True
            guard_line = guard_line or line
        if kind == "op" and text == "[":
            has_index = True
    if has_guard and has_index:
        findings.append("%s:%d: S1 eager &&/|| guards an index: use nested ifs" % (path, guard_line))

def main(argv):
    files = [a for a in argv[1:] if not a.startswith("-")]
    if not files or any(a.startswith("-") for a in argv[1:]):
        if not files:
            print("usage: ore_lint.py <file.ore>...", file=sys.stderr)
            return 2
    rc = 0
    for f in files:
        findings, errors = lint_file(f)
        if errors:
            for e in errors:
                print(e, file=sys.stderr)
            return 2
        for x in findings:
            print(x)
        if findings:
            rc = 1
    return rc

if __name__ == "__main__":
    sys.exit(main(sys.argv))
