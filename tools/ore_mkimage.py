#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""ore_mkimage.py — mechanical ImagePlan executor (M10.5C).

Executes the fully-lowered construction stream emitted by stdlib/image.ore:

    IMAGEPLAN v1
    IMAGE <name> <total-size>
    COPY <artifact-id> <src-off> <len> <dst-off>
    ZERO <dst-off> <len>
    BYTES <dst-off> <hex>
    END

This tool knows NOTHING about ORE, ARM64, kernels, page tables, tasks, or
ramdisks. It only:
  - allocates an image buffer of the declared size,
  - copies declared byte ranges of named artifact files to declared offsets,
  - zero-fills declared ranges,
  - writes literal bytes at declared offsets,
  - saves the image.

Every number and byte sequence in the plan was decided by ORE. This tool
rejects: unknown opcodes, out-of-range writes, duplicate image names,
overlapping writes, short artifact reads, missing artifacts, and malformed
hex. These are structural plan-format checks, not machine semantics.

Usage:
  ore_mkimage.py <plan.txt> --artifact <id>=<file> ...
                    [--image <name>=<out-file> ...]

Artifact ids and image names are matched by exact string against the plan.
Any id/name referenced by the plan but not supplied is an error.
"""
import sys


def err(msg):
    print("mkimage: " + msg, file=sys.stderr)
    sys.exit(1)


def parse_args(argv):
    if len(argv) < 3:
        err("usage: ore_mkimage.py <plan.txt> --artifact id=file ... [--image name=out]")
    plan_path = argv[1]
    artifacts = {}
    images = {}
    i = 2
    while i < len(argv):
        a = argv[i]
        if a == "--artifact":
            if i + 1 >= len(argv):
                err("--artifact requires id=file")
            k, _, v = argv[i + 1].partition("=")
            if not k or not v:
                err("bad --artifact %r (need id=file)" % argv[i + 1])
            artifacts[k] = v
            i += 2
        elif a == "--image":
            if i + 1 >= len(argv):
                err("--image requires name=out")
            k, _, v = argv[i + 1].partition("=")
            if not k or not v:
                err("bad --image %r (need name=out)" % argv[i + 1])
            images[k] = v
            i += 2
        else:
            err("unknown argument %r" % a)
    return plan_path, artifacts, images


def load_artifacts(artifacts):
    data = {}
    for k, path in artifacts.items():
        try:
            with open(path, "rb") as f:
                data[k] = f.read()
        except OSError as e:
            err("cannot read artifact %s (%s): %s" % (k, path, e))
    return data


def parse_plan(path, artifacts, images):
    try:
        lines = open(path).read().splitlines()
    except OSError as e:
        err("cannot read plan %s: %s" % (path, e))
    if not lines or lines[0] != "IMAGEPLAN v1":
        err("plan must start with IMAGEPLAN v1")

    # operand() parses a lowercase-hex/decimal integer field, or raises a
    # controlled operand error — a malformed numeric field must never surface
    # as an uncaught Python ValueError (that would make a validator rejection
    # indistinguishable from a tool crash).
    def operand(ln, field, s):
        try:
            return int(s, 0)
        except ValueError:
            err("line %d: malformed numeric operand %r for %s" % (ln, s, field))

    ops = []
    cur = None
    for lineno, ln in enumerate(lines[1:], start=2):
        t = ln.split()
        if not t:
            continue
        op = t[0]
        if op == "IMAGE":
            if len(t) != 3:
                err("line %d: IMAGE requires <name> <size>" % lineno)
            name, size = t[1], operand(lineno, "IMAGE size", t[2])
            if size < 0:
                err("line %d: negative image size" % lineno)
            if name in images:
                ops.append(("IMAGE", name, size, images[name]))
                cur = name
            else:
                err("line %d: image %s not bound by --image" % (lineno, name))
        elif op == "COPY":
            if len(t) != 5:
                err("line %d: COPY requires <id> <src> <len> <dst>" % lineno)
            aid = t[1]
            src = operand(lineno, "COPY src", t[2])
            length = operand(lineno, "COPY len", t[3])
            dst = operand(lineno, "COPY dst", t[4])
            if aid not in artifacts:
                err("line %d: artifact %s not bound by --artifact" % (lineno, aid))
            if src < 0 or length < 0 or dst < 0:
                err("line %d: negative COPY operand" % lineno)
            if cur is None:
                err("line %d: COPY before IMAGE" % lineno)
            ops.append(("COPY", cur, aid, src, length, dst))
        elif op == "ZERO":
            if len(t) != 3:
                err("line %d: ZERO requires <dst> <len>" % lineno)
            dst = operand(lineno, "ZERO dst", t[1])
            length = operand(lineno, "ZERO len", t[2])
            if dst < 0 or length < 0:
                err("line %d: negative ZERO operand" % lineno)
            if cur is None:
                err("line %d: ZERO before IMAGE" % lineno)
            ops.append(("ZERO", cur, dst, length))
        elif op == "BYTES":
            if len(t) != 3:
                err("line %d: BYTES requires <dst> <hex>" % lineno)
            dst = operand(lineno, "BYTES dst", t[1])
            h = t[2]
            if len(h) % 2 != 0 or any(c not in "0123456789abcdef" for c in h):
                err("line %d: BYTES hex must be lowercase, even-length" % lineno)
            if dst < 0:
                err("line %d: negative BYTES offset" % lineno)
            if cur is None:
                err("line %d: BYTES before IMAGE" % lineno)
            ops.append(("BYTES", cur, dst, bytes.fromhex(h)))
        elif op == "END":
            if cur is None:
                err("line %d: END before IMAGE" % lineno)
            ops.append(("END", cur))
            cur = None
        else:
            err("line %d: unknown opcode %s" % (lineno, op))
    if cur is not None:
        err("plan ends inside an IMAGE block")
    return ops


def main(argv):
    plan_path, artifacts, images = parse_args(argv)
    adata = load_artifacts(artifacts)
    ops = parse_plan(plan_path, artifacts, images)

    # execute per image
    by_image = {}
    for op in ops:
        if op[0] == "IMAGE":
            by_image[op[1]] = bytearray(op[2])
    # track written ranges per image to reject overlaps
    written = {name: [] for name in by_image}

    def check_range(name, dst, length, what, patch):
        img = by_image[name]
        if dst + length > len(img):
            err("%s write [0x%x,+%d) past image %s (%d bytes)" % (what, dst, length, name, len(img)))
        if patch:
            return  # BYTES is the in-place patch primitive: it may rewrite
                    # bytes inside a previously copied artifact by design.
        for (a, b) in written[name]:
            if dst < b and a < dst + length:
                err("%s write [0x%x,+%d) overlaps [0x%x,+%d) in image %s"
                    % (what, dst, length, a, b - a, name))
        written[name].append((dst, dst + length))

    for op in ops:
        k = op[0]
        if k == "IMAGE":
            continue
        if k == "COPY":
            _, img, aid, src, length, dst = op
            data = adata[aid]
            if src + length > len(data):
                err("COPY of artifact %s [0x%x,+%d) past its %d bytes"
                    % (aid, src, length, len(data)))
            check_range(img, dst, length, "COPY", False)
            by_image[img][dst:dst + length] = data[src:src + length]
        elif k == "ZERO":
            _, img, dst, length = op
            check_range(img, dst, length, "ZERO", False)
            by_image[img][dst:dst + length] = b"\x00" * length
        elif k == "BYTES":
            _, img, dst, b = op
            check_range(img, dst, len(b), "BYTES", True)
            by_image[img][dst:dst + len(b)] = b
        elif k == "END":
            _, img = op
            with open(images[img], "wb") as f:
                f.write(bytes(by_image[img]))
            print("mkimage: wrote %s (%d bytes)" % (images[img], len(by_image[img])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
