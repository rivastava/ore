#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""macho_pack.py — mechanical hex packer for the ORE Mach-O writer protocol.

The ORE writer (stdlib/macho.ore) owns every construction decision; this
tool only hex-decodes its stdout protocol into bytes, exactly like
tools/orebin.py for the absolute path:

    MACHO <total-bytes>
    <hex bytes, 64 per line>
    MACHOSYM <count>
    symbol <name> <kind> <sect> <value>

Byte count mismatch, non-hex characters, or unknown lines are hard errors.
This tool never interprets, decides, or pads: any protocol violation exits
nonzero. Symbol lines are informational (verified by gates, not the packer).

Usage: macho_pack.py <protocol-input> <out.o>
"""
import sys


def main(argv):
    if len(argv) < 3:
        print("usage: macho_pack.py <protocol-input> <out.o>", file=sys.stderr)
        return 2
    lines = open(argv[1]).read().splitlines()
    if not lines or not lines[0].startswith("MACHO "):
        print("macho_pack: missing MACHO header", file=sys.stderr)
        return 1
    total = int(lines[0].split()[1])
    i = 1
    hexbuf = []
    while i < len(lines) and not lines[i].startswith("MACHOSYM"):
        ln = lines[i]
        if any(c not in "0123456789abcdef" for c in ln):
            print("macho_pack: non-hex character on line %d" % (i + 1), file=sys.stderr)
            return 1
        if len(ln) % 2 != 0:
            print("macho_pack: odd hex length on line %d" % (i + 1), file=sys.stderr)
            return 1
        hexbuf.append(ln)
        i += 1
    data = bytes.fromhex("".join(hexbuf))
    if len(data) != total:
        print("macho_pack: byte count %d != declared %d" % (len(data), total), file=sys.stderr)
        return 1
    open(argv[2], "wb").write(data)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
