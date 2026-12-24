#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# ore_fmt.py — the ORE canonical formatter.
#
# Reads ORE source, emits canonical layout. Lexer-based: the output is a
# deterministic function of the input TOKEN stream, so formatting is
# idempotent by construction (fmt(fmt(x)) == fmt(x)) and parse-preserving
# for whitespace-insensitive ORE (verified per-file by --dump-ir equality
# in t4_dev_fmt_gate.sh, never assumed here).
#
# Fail-closed: anything the lexer does not recognize (block comments, raw
# strings, backticks, stray characters) is a loud error naming the
# file:line — never silent corruption. ORE has no block comments and no
# raw strings (verified by corpus grep); `#` joins its directive word
# (`#include "p"` must stay one line: the include expander matches the
# literal prefix `#include `).
#
# Canonical rules (total, deterministic):
#   - one space between atoms, except no space before `, ; : ) ] }` and no
#     space after `( [ #` and unary-position operators;
#   - `<` `>` always spaced (Slice<int> -> Slice < int >): valid ORE,
#     canonical, no generic-vs-compare ambiguity by construction;
#   - newline after `{` `}` `;` and after every `//` comment;
#   - 4-space indent by brace depth; at most one blank line, none at BOF;
#   - `//` comments keep their line (trailing or own-line), text verbatim;
#   - `#` directives are line-anchored: `#` starts a line and
#     `#include "..."` ends it (the include expander matches line prefixes,
#     so consecutive includes must never merge).
#
# Usage: ore_fmt.py [--check] <file.ore>...  (--check: exit 2 listing files
# that differ from canonical, no output; suitable for gates/CI.)
import sys
if __name__ == "__main__":
    if sys.argv[1:2] == ["--python-oracle"]:
        del sys.argv[1]
    else:
        import os
        executable = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ore_fmt.sh")
        os.execv(executable, [executable, *sys.argv[1:]])

MULTI_OPS = ["->", "=>", "==", "!=", "<=", ">=", "&&", "||", "<<", ">>"]
NO_SPACE_BEFORE = set(",;:)]}")
NO_SPACE_AFTER_OPEN = set("([")
OPERATORS = set("+-*/%<>=!&|^~?:.#")
CLOSERS = set(",;:)]}.")
OPENERS = set("([#.")
OPERAND_KINDS = set(("word", "num", "str", "char"))
CLOSER_TEXTS = set(")]}")
CTL_SPACE_PAREN = set(("if",))  # `if (` keeps its space; all other calls join.

def lex(src, path):
    toks = []  # (kind, text, line)
    i, n, line = 0, len(src), 1
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
            continue
        if c in " \t\r":
            i += 1
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = i + 2
            while j < n and src[j] != "\n":
                j += 1
            toks.append(("comment", src[i:j], line))
            i = j
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            raise ValueError("%s:%d: block comments are not ORE (fail-closed)" % (path, line))
        if c == '"':
            j = i + 1
            while True:
                if j >= n:
                    raise ValueError("%s:%d: unterminated string" % (path, line))
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == '"':
                    break
                if src[j] == "\n":
                    raise ValueError("%s:%d: newline in string literal" % (path, line))
                j += 1
            toks.append(("str", src[i:j + 1], line))
            i = j + 1
            continue
        if c == "'":
            j = i + 1
            if j < n and src[j] == "\\":
                j += 2
            else:
                j += 1
            if j >= n or src[j] != "'":
                raise ValueError("%s:%d: bad char literal" % (path, line))
            toks.append(("char", src[i:j + 1], line))
            i = j + 1
            continue
        if c.isalpha() or c == "_":
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == "_"):
                j += 1
            toks.append(("word", src[i:j], line))
            i = j
            continue
        if c.isdigit():
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in "_."):
                j += 1
            toks.append(("num", src[i:j], line))
            i = j
            continue
        if c == "`":
            raise ValueError("%s:%d: backticks are not ORE (fail-closed)" % (path, line))
        matched = False
        for op in MULTI_OPS:
            if src.startswith(op, i):
                toks.append(("op", op, line))
                i += len(op)
                matched = True
                break
        if matched:
            continue
        if c in OPERATORS or c in "(){}[],;:":
            toks.append(("op", c, line))
            i += 1
            continue
        raise ValueError("%s:%d: unexpected character %r (fail-closed)" % (path, line, c))
    return toks

def is_operand(kind, text):
    return kind in OPERAND_KINDS or text in CLOSER_TEXTS

def space_between(pk, pt, kind, text, prev_op_binary):
    # Total deterministic pair rule. `}`-as-text never reaches here (own
    # line); `{`/`;` never reach here (force breaks).
    if text in CLOSERS:
        return False
    if pt is not None and pt in OPENERS:
        return False
    if text == "(":
        return pt == "if" and pk == "word"
    if text == "[":
        return not is_operand(pk, pt)
    if is_operand(pk, pt):
        # Operand followed by operator (binary) or operand (two words).
        return True
    if pt == "," or pt == ":":
        # `f(a, b)`, `x: int`: separators breathe on the right.
        return True
    if pk == "op" and prev_op_binary:
        # After a binary operator the next atom spaces (`6 * 7`, `-> int`).
        return True
    if kind == "op" and text not in "()[]{}":
        # Operator after operator spaces (`a + -b` keeps both spaces).
        return True
    # After a unary-prefix operator the operand joins (`= -x`, `(!ok`).
    return False

def fmt_tokens(toks):
    out_lines = []
    cur = ""
    depth = 0
    blank_pending = False
    prev = (None, None)  # (kind, text) of last emitted atom on this line
    prev_op_binary = False  # was the previous op atom in binary position?
    inc_str_pending = False  # just emitted `#include`; its string ends the line
    at_line_start = True

    def flush():
        s = cur
        return s

    def newline(keep_blank=False):
        nonlocal cur, out_lines, prev, prev_op_binary, inc_str_pending, at_line_start, blank_pending
        prev_op_binary = False
        inc_str_pending = False
        if cur.strip() == "":
            if keep_blank and out_lines and out_lines[-1].strip() != "":
                out_lines.append("")
            cur = ""
            prev = (None, None)
            at_line_start = True
            blank_pending = False
            return
        out_lines.append(("    " * depth) + cur.strip())
        cur = ""
        prev = (None, None)
        at_line_start = True
        blank_pending = False

    for kind, text, _ in toks:
        if kind == "comment":
            if not at_line_start and cur.strip() != "":
                cur += " " + text
            else:
                if cur.strip() != "":
                    newline()
                cur = text
            newline()
            continue
        if text == "{":
            if not at_line_start and cur.strip() != "":
                cur += " {"
            else:
                if cur.strip() != "":
                    newline()
                cur = "{"
            newline()
            depth += 1
            continue
        if text == "}":
            if cur.strip() != "":
                newline()
            depth = max(0, depth - 1)
            cur = "}"
            # `else` after `}` starts its own line (Allman style, canonical).
            newline()
            continue
        if text == ";":
            cur = ("" if at_line_start else cur) + ";"
            newline()
            continue
        # Ordinary atom: spacing by total pair rule.
        # `#` directives are line-based (the include expander matches line
        # prefixes): `#` always starts a line, and `#include "..."` ends one.
        pk, pt = prev
        if text == "#" and not at_line_start:
            newline()
            pk, pt = prev
        if at_line_start:
            cur = text
        else:
            sep = " " if space_between(pk, pt, kind, text, prev_op_binary) else ""
            cur += sep + text
        if kind == "op" and text not in "()[]{},;.:":
            prev_op_binary = is_operand(pk, pt)
        else:
            prev_op_binary = False
        if text == "#" or (kind == "word" and text == "include" and pt == "#"):
            inc_str_pending = (kind == "word")
        elif kind == "str" and inc_str_pending:
            newline()
        prev = (kind, text)
        at_line_start = False
    if cur.strip() != "":
        newline()
    # Collapse runs of blank lines to at most one (fixed point: stable).
    final = []
    for ln in out_lines:
        if ln.strip() == "" and final and final[-1].strip() == "":
            continue
        final.append(ln)
    while final and final[-1].strip() == "":
        final.pop()
    text = "\n".join(final)
    if text:
        text += "\n"
    return text

def fmt_source(src, path="<input>"):
    return fmt_tokens(lex(src, path))

def main(argv):
    check = False
    files = []
    for a in argv[1:]:
        if a == "--check":
            check = True
        elif a.startswith("-"):
            print("ore_fmt.py: unknown option: %s" % a, file=sys.stderr)
            return 1
        else:
            files.append(a)
    if not files:
        print("usage: ore_fmt.py [--check] <file.ore>...", file=sys.stderr)
        return 1
    rc = 0
    for f in files:
        try:
            with open(f, "r", encoding="utf-8") as fh:
                src = fh.read()
        except OSError as e:
            print("ore_fmt.py: cannot read %s: %s" % (f, e), file=sys.stderr)
            return 1
        try:
            out = fmt_source(src, f)
        except ValueError as e:
            print("ore_fmt.py: %s" % e, file=sys.stderr)
            return 1
        if check:
            if out != src:
                print("fmt-dirty: %s" % f)
                rc = 2
        else:
            sys.stdout.write(out)
    return rc

if __name__ == "__main__":
    sys.exit(main(sys.argv))
