#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""orear_unpack.py — mechanical bytes-to-hex unpacker for ORE archives.

Inverse of orear_pack.py: reads archive bytes, emits the hex protocol text
the ORE archiver driver consumes:

    OREAR <total-bytes>
    <hex bytes, 64 per line>

No semantic role: no validation, no index interpretation. All decisions
belong to stdlib/orear.ore.

Usage: orear_unpack.py <in.a> <out.proto>
"""
import sys


def main(argv):
    if len(argv) < 3:
        print("usage: orear_unpack.py <in.a> <out.proto>", file=sys.stderr)
        return 2
    data = open(argv[1], "rb").read()
    out = ["OREAR %d" % len(data)]
    hx = data.hex()
    out += [hx[i:i + 64] for i in range(0, len(hx), 64)]
    open(argv[2], "w").write("\n".join(out) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
