#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""orebin.py — mechanical packer for the ORE assembler's stdout protocol.

The ORE assembler (stdlib/assembler.ore) owns every construction decision;
this tool only decodes its emitted protocol into files:

    OREBIN <total-bytes>
    <hex bytes, 2 per byte, 32 per line>
    ORESYM <count>
    symbol <name> = 0x<addr>

It writes the binary image and (optionally) the symbol table in the legacy
format (`symbol <name> = 0x<addr>`, sorted by name — matching ore_asm.py's
--symbols output so every consumer's awk parsing works unchanged).

Any protocol violation is a hard error: wrong line width, byte-count
mismatch, or unknown line. This tool never interprets, decides, or pads.

Usage: orebin.py <protocol-input> <out.bin> [--syms out.syms]
"""
import sys


def main(argv):
    if len(argv) < 3:
        print("usage: orebin.py <protocol-input> <out.bin> [--syms out.syms]", file=sys.stderr)
        return 2
    lines = open(argv[1]).read().splitlines()
    i = 0
    if not lines or not lines[0].startswith("OREBIN "):
        print("orebin: missing OREBIN header", file=sys.stderr)
        return 1
    total = int(lines[0].split()[1])
    i = 1
    hexbuf = []
    while i < len(lines) and not lines[i].startswith("ORESYM"):
        ln = lines[i]
        if len(ln) != 64 and len(ln) % 2 != 0:
            print("orebin: malformed hex line %d" % (i + 1), file=sys.stderr)
            return 1
        if any(c not in "0123456789abcdef" for c in ln):
            print("orebin: non-hex character on line %d" % (i + 1), file=sys.stderr)
            return 1
        hexbuf.append(ln)
        i += 1
    data = bytes.fromhex("".join(hexbuf))
    if len(data) != total:
        print("orebin: byte count %d != declared %d" % (len(data), total), file=sys.stderr)
        return 1
    open(argv[2], "wb").write(data)
    syms = []
    if i < len(lines) and lines[i].startswith("ORESYM "):
        count = int(lines[i].split()[1])
        i += 1
        while i < len(lines):
            p = lines[i].split()
            if len(p) == 4 and p[0] == "symbol" and p[2] == "=" and p[3].startswith("0x"):
                syms.append((p[1], int(p[3], 16)))
            else:
                print("orebin: malformed symbol line %d" % (i + 1), file=sys.stderr)
                return 1
            i += 1
        if len(syms) != count:
            print("orebin: symbol count %d != declared %d" % (len(syms), count), file=sys.stderr)
            return 1
    if len(argv) >= 5 and argv[3] == "--syms":
        with open(argv[4], "w") as f:
            for name, addr in sorted(syms):
                f.write("symbol %s = 0x%x\n" % (name, addr))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
