#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""t4_obj_diff.py — mechanical differential comparator for T4.1b (TOOL-01).

Compares an ORE-owned object against a host-`as` object assembled from the
SAME .s input. Exits 0 iff all of the following hold, nonzero otherwise:

1. __TEXT section bytes are byte-identical.
2. ORE __DATA bytes equal the host extra data sections concatenated in
   address order (host `as` splits strings into __TEXT,__const; ORE keeps
   one __DATA — a documented, proven-benign layout difference).
3. Every ORE relocation has a host counterpart at the same section offset
   with the same (type, pcrel, length) and the same RESOLVED target:
   ORE symbol value vs host (section-symbol value + ADDEND where the
   host stripped a local label).
4. Every host symbol table entry is present in the ORE symtab with the
   same (kind, section, value), except host-generated `ltmp*` section
   symbols (no ORE counterpart by design; their values must equal
   section bases, which rule 2 already constrains).

Local `L*` labels retained in the ORE symtab have no host counterpart;
that direction is allowed (documented retention: keeps every reference
exact without ADDEND machinery) and covered by rule 3.

Usage: t4_obj_diff.py <ore.o> <host.o>
"""
import struct
import subprocess
import sys


def load(path):
    d = open(path, "rb").read()
    magic, _, _, _, ncmds, _ = struct.unpack("<6I", d[:24])
    assert magic == 0xFEEDFACF, "not MH_OBJECT"
    off = 32
    sects = []
    sym = None
    for _ in range(ncmds):
        cmd, size = struct.unpack("<2I", d[off : off + 8])
        if cmd == 0x19:
            n = struct.unpack("<I", d[off + 64 : off + 68])[0]
            so = off + 72
            for _ in range(n):
                e = d[so : so + 80]
                name = e[:16].rstrip(b"\0").decode()
                seg = e[16:32].rstrip(b"\0").decode()
                saddr, ssize, soffset = struct.unpack("<QQI", e[32:52])
                align, reloff, nreloc = struct.unpack("<III", e[52:64])
                sects.append((seg, name, saddr, ssize, soffset))
                so += 80
        if cmd == 0x2:
            sym = struct.unpack("<6I", d[off : off + 24])
        off += size
    _, _, symoff, nsyms, stroff, strsize = sym
    names = []
    for i in range(nsyms):
        e = d[symoff + i * 16 : symoff + i * 16 + 16]
        strx, ntype, nsect, ndesc, nval = struct.unpack("<IBBHQ", e)
        end = d.index(b"\0", stroff + strx)
        names.append((d[stroff + strx : end].decode(), ntype, nsect, nval))
    return d, sects, names


def secbytes(d, sects, seg, name):
    for s, n, addr, size, off in sects:
        if s == seg and n == name:
            return d[off : off + size], addr
    return b"", None


def relocs(path):
    out = subprocess.run(["otool", "-r", path], capture_output=True, text=True).stdout
    cur = None
    out_recs = []
    import re

    for l in out.splitlines():
        if "Relocation information" in l:
            cur = l.strip().split()[2].strip("()")
            continue
        m = re.match(r"^([0-9a-f]{8}) ([01]) +([0-9]) +([01]) +([0-9]+).* ([0-9]+)$", l)
        if m:
            out_recs.append((cur, int(m.group(1), 16), m.group(2) == "1",
                             int(m.group(3)), m.group(4) == "1", int(m.group(5)), int(m.group(6))))
    return out_recs


def main(argv):
    ore_p, host_p = argv[1], argv[2]
    fails = []
    od, osects, onames = load(ore_p)
    hd, hsects, hnames = load(host_p)

    # 1. __TEXT identical.
    ot, _ = secbytes(od, osects, "__TEXT", "__text")
    ht, _ = secbytes(hd, hsects, "__TEXT", "__text")
    if ot != ht:
        fails.append("TEXT bytes differ (%d vs %d)" % (len(ot), len(ht)))

    # 2. ORE __DATA == host extra data sections concatenated in addr order.
    odata, oaddr = secbytes(od, osects, "__DATA", "__data")
    # Host splits strings into extra sections (__DATA,__data + __TEXT,__const);
    # ORE keeps one __DATA. Compare address-ordered concatenation.
    extras = []
    for s, n, a, sz, o in hsects:
        if s == "__TEXT" and n == "__text":
            continue
        extras.append((a, hd[o : o + sz]))
    extras.sort()
    hdata = b"".join(b for _, b in extras)
    if odata != hdata:
        fails.append("DATA bytes differ (ore %d vs host-concat %d)" % (len(odata), len(hdata)))

    # Host section bases for ADDEND resolution.
    hsecbase = {}
    for s, n, a, sz, o in hsects:
        hsecbase[(s, n)] = a

    def htarget(idx, extra):
        nm, ty, se, va = hnames[idx]
        if se == 0:
            return ("undef", nm)
        # section symbol + addend?
        return ("abs", va + extra)

    def otarget(idx):
        nm, ty, se, va = onames[idx]
        if se == 0:
            return ("undef", nm)
        # ORE section addresses start at 0 (text) / text-size (data).
        return ("abs", va)

    # 3. Reloc equivalence at the same section offsets.
    hrel = relocs(host_p)
    orel = relocs(ore_p)
    # group host by (sect, off): collect (type -> (pcrel, len, target))
    from collections import defaultdict
    hby = defaultdict(list)
    i = 0
    while i < len(hrel):
        sect, off, pcrel, ln, ext, typ, sn = hrel[i]
        if typ == 10:  # ADDEND: attaches to the next entry at same off
            i += 1
            continue
        # look back for an ADDEND at same (sect, off)
        add = 0
        for sect2, off2, _, _, _, typ2, sn2 in hrel:
            if sect2 == sect and off2 == off and typ2 == 10:
                add = sn2
                break
        hby[(sect, off)].append((typ, pcrel, ln, htarget(sn, add) if ext else ("abs", sn)))
        i += 1
    for sect, off, pcrel, ln, ext, typ, sn in orel:
        key = (sect, off)
        want = (typ, pcrel, ln, otarget(sn) if ext else ("abs", sn))
        if want not in hby.get(key, []):
            fails.append("reloc mismatch %s+0x%x type%d want=%r have=%r" % (sect, off, typ, want, hby.get(key, [])))

    # 4. Host symtab subset (ltmp* exempt: section symbols by design).
    omap = {}
    for nm, ty, se, va in onames:
        omap[nm] = (ty, se, va)
    for nm, ty, se, va in hnames:
        if nm.startswith("ltmp"):
            continue
        if nm not in omap:
            fails.append("host symbol missing in ORE: %s" % nm)
        elif omap[nm] != (ty, se, va):
            fails.append("symbol mismatch %s ore=%r host=%r" % (nm, omap[nm], (ty, se, va)))

    if fails:
        print("T4-OBJ-DIFF-FAIL")
        for f in fails[:20]:
            print("  " + f)
        return 1
    print("T4-OBJ-DIFF-OK text=%d data=%d orelocs=%d hrelocs=%d" % (len(ot), len(odata), len(orel), len(hrel)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
