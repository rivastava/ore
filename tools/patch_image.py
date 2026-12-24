#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""patch_image.py — the single owner of image patching and the flash container.

Every boot/construction path applies symbol-addressed patches and combines
the kernel image with its task through THIS tool, so the container format
([kernel][zero pad][task_size:8][task]) and the symbol-offset arithmetic
exist in exactly one place. The values themselves (base, offsets) arrive
from the caller and must be plan-derived (see tools/build_kernel.sh layout).

Usage:
  patch_image.py <image.bin> <syms> --base 0x40000000 \
      [--patch SYM=0xVAL ...] [--combine task.bin --at 0x20000] \
      [--pad-to 0x20000] [--out out.bin]

Patches write 8-byte little-endian values at (symbol - base). --combine
appends [zero pad][len(task):8][task] so the task header lands at --at.
--pad-to zero-pads the final image to a byte boundary (no task header).
Overlapping an out-of-range patch offset is a hard error, never a silent
skip. Without --out the image is modified in place.
"""
import sys
import struct


def load_syms(path):
    syms = {}
    for line in open(path):
        p = line.split()
        if len(p) == 4 and p[0] == "symbol":
            syms.setdefault(p[1], int(p[3], 16))
    return syms


def main(argv):
    if len(argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    img_path, syms_path = argv[1], argv[2]
    base = None
    patches = []
    combine = None
    combine_at = None
    pad_to = None
    out_path = None
    i = 3
    while i < len(argv):
        a = argv[i]
        if a == "--base":
            base = int(argv[i + 1], 0); i += 2
        elif a == "--patch":
            name, _, val = argv[i + 1].partition("=")
            patches.append((name, int(val, 0))); i += 2
        elif a == "--combine":
            combine = argv[i + 1]; i += 2
        elif a == "--at":
            combine_at = int(argv[i + 1], 0); i += 2
        elif a == "--pad-to":
            pad_to = int(argv[i + 1], 0); i += 2
        elif a == "--out":
            out_path = argv[i + 1]; i += 2
        else:
            print("patch_image: unknown argument %r" % a, file=sys.stderr)
            return 2
    if base is None:
        print("patch_image: --base is required (plan-derived image base)", file=sys.stderr)
        return 2
    if (combine is None) != (combine_at is None):
        print("patch_image: --combine and --at must be given together", file=sys.stderr)
        return 2

    syms = load_syms(syms_path)
    img = bytearray(open(img_path, "rb").read())

    for name, val in patches:
        if name not in syms:
            print("patch_image: symbol %s missing from %s" % (name, syms_path), file=sys.stderr)
            return 1
        off = syms[name] - base
        if off < 0 or off + 8 > len(img):
            print("patch_image: %s offset 0x%x out of bounds (image %d bytes)"
                  % (name, off, len(img)), file=sys.stderr)
            return 1
        img[off:off + 8] = struct.pack("<Q", val & 0xFFFFFFFFFFFFFFFF)

    if combine is not None:
        task = open(combine, "rb").read()
        if len(img) > combine_at:
            print("patch_image: image (%d bytes) exceeds the task offset 0x%x"
                  % (len(img), combine_at), file=sys.stderr)
            return 1
        img += b"\x00" * (combine_at - len(img))
        img += struct.pack("<Q", len(task)) + task

    if pad_to is not None:
        if len(img) > pad_to:
            print("patch_image: image (%d bytes) exceeds pad boundary 0x%x"
                  % (len(img), pad_to), file=sys.stderr)
            return 1
        img += b"\x00" * (pad_to - len(img))

    open(out_path or img_path, "wb").write(bytes(img))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
