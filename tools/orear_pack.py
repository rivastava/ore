#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""orear_pack.py — mechanical hex packer for the ORE archive protocol.

The ORE archiver (stdlib/orear.ore) owns every semantic decision (membership,
offsets, index, hashes); this tool only hex-decodes its stdout protocol into
bytes, exactly like tools/orebin.py and tools/macho_pack.py:

    OREAR <total-bytes>
    <hex bytes, 64 per line>
    OREAMEM <count>
    member <name> <offset> <size> <sha256hex>
    OREASYM <count>
    symbol <name> <member-index>

Any protocol violation is a hard error. This tool never interprets, decides,
or pads. Member/symbol lines are informational (verified by gates, not the
packer).

Usage: orear_pack.py <protocol-input> <out.a>
"""
import sys


def main(argv):
    if len(argv) < 3:
        print("usage: orear_pack.py <protocol-input> <out.a>", file=sys.stderr)
        return 2
    lines = open(argv[1]).read().splitlines()
    if not lines or not lines[0].startswith("OREAR "):
        print("orear_pack: missing OREAR header", file=sys.stderr)
        return 1
    total = int(lines[0].split()[1])
    i = 1
    hexbuf = []
    while i < len(lines) and not lines[i].startswith("OREAMEM"):
        ln = lines[i]
        if any(c not in "0123456789abcdef" for c in ln):
            print("orear_pack: non-hex character on line %d" % (i + 1), file=sys.stderr)
            return 1
        if len(ln) % 2 != 0:
            print("orear_pack: odd hex length on line %d" % (i + 1), file=sys.stderr)
            return 1
        hexbuf.append(ln)
        i += 1
    data = bytes.fromhex("".join(hexbuf))
    if len(data) != total:
        print("orear_pack: byte count %d != declared %d" % (len(data), total), file=sys.stderr)
        return 1
    open(argv[2], "wb").write(data)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
