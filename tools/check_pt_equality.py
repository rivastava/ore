#!/usr/bin/env python3
"""M13.4-I1 gate: declared pt_base == final.bin[pt_base:pt_base+pt_size] == pt.bin"""
import pathlib, struct, sys
build = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("build/machine")
for p in [build / "kern.bin.layout", build / "construction.manifest"]:
    if not p.exists(): print(f"FAIL: missing {p}", file=sys.stderr); sys.exit(1)
layout = {}
for line in open(build / "kern.bin.layout"):
    if "=" in line:
        k,v = line.strip().split("=",1); layout[k.strip()] = v.strip()
pt_off = int(layout["pt_embed_offset"], 0)
pt_size = int(layout.get("pt_size","0xe000"),0)
candidates = [build / "pt.bin", build / "kern.bin.pt.bin"]
pt_path = next((p for p in candidates if p.exists()), None)
if not pt_path: print(f"FAIL: no pt.bin in {build}", file=sys.stderr); sys.exit(1)
pt = pt_path.read_bytes()
for name, path in [("kern.bin", build/"kern.bin"), ("final.bin", build/"final.bin")]:
    blob = path.read_bytes()
    if len(blob) < pt_off + len(pt): print(f"FAIL {name} too small"); sys.exit(1)
    got = blob[pt_off:pt_off+len(pt)]
    if got != pt:
        for i in range(len(pt)):
            if got[i] != pt[i]: print(f"FAIL {name}[0x{pt_off:x}:0x{pt_off+len(pt):x}] != pt.bin at {i}"); sys.exit(1)
    print(f"PASS {name}[0x{pt_off:x}:0x{pt_off+len(pt):x}] == pt.bin ({len(pt)} bytes)")
