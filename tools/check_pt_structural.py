#!/usr/bin/env python3
import pathlib, struct, sys
build = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("build/machine")
layout = {}
for line in open(build / "kern.bin.layout"):
    if "=" in line: k,v = line.strip().split("=",1); layout[k.strip()]=v.strip()
pt_off = int(layout["pt_embed_offset"],0)
pt_size = int(layout.get("pt_size","0xe000"),0)
pt_base = int(layout["pt_base"],0)
k_lim = int(layout["kernel_image_limit"],0)
t_off = int(layout["task_flash_offset"],0)
final = (build/"final.bin").read_bytes()
pt = (build/"pt.bin").read_bytes() if (build/"pt.bin").exists() else (build/"kern.bin.pt.bin").read_bytes()
# 1. L0 at pt_off+0x1000 must be table
l0 = struct.unpack("<Q", final[pt_off+0x1000:pt_off+0x1008])[0]
assert (l0 & 0b11) == 0b11, f"L0@0x{pt_off+0x1000:x} not table 0x{l0:x}"
print(f"PASS L0@0x{pt_off+0x1000:x} table")
# 2. L0/L1/L2 table targets inside PT region (L3 entries are pages, not tables)
for off in [0x1000, 0x1000+8, 0x1000+16, 0x2000, 0x2000+8, 0x5000, 0x6000, 0x9000, 0xa000]:
    if off+8 > len(pt): continue
    v = struct.unpack("<Q", pt[off:off+8])[0]
    if v & 0b11 == 0b11:
        tgt = v & 0x0000fffffffff000
        assert pt_base <= tgt < pt_base+pt_size, f"table at pt+0x{off:x} -> 0x{tgt:x} outside"
print(f"PASS L0/L1/L2 table targets inside [{pt_base:#x},{pt_base+pt_size:#x})")
# 3. PT inside kernel image, no task overlap
assert pt_off+pt_size <= k_lim, f"PT beyond kernel_image_limit"
assert pt_off+pt_size <= t_off or t_off == 0, f"PT overlaps task"
print(f"PASS PT inside kernel [0,0x{k_lim:x}) before task 0x{t_off:x}")
# 4. walk critical VAs
def walk(va):
    l0_idx=(va>>39)&511; l1_idx=(va>>30)&511; l2_idx=(va>>21)&511; l3_idx=(va>>12)&511
    l0v=struct.unpack("<Q", final[pt_off+0x1000+l0_idx*8:pt_off+0x1000+8+l0_idx*8])[0]
    assert l0v & 0b11 == 0b11
    l1_base=l0v & 0x0000fffffffff000; l1_off=l1_base-0x40000000
    l1v=struct.unpack("<Q", final[l1_off+l1_idx*8:l1_off+8+l1_idx*8])[0]
    assert l1v & 0b11 == 0b11
    l2_base=l1v & 0x0000fffffffff000; l2_off=l2_base-0x40000000
    l2v=struct.unpack("<Q", final[l2_off+l2_idx*8:l2_off+8+l2_idx*8])[0]
    if l2v & 0b11 == 0b01:
        print(f"PASS VA 0x{va:x} block")
        return
    assert l2v & 0b11 == 0b11
    l3_base=l2v & 0x0000fffffffff000; l3_off=l3_base-0x40000000
    l3v=struct.unpack("<Q", final[l3_off+l3_idx*8:l3_off+8+l3_idx*8])[0]
    assert l3v & 0b11 == 0b11, f"L3 not page 0x{l3v:x}"
    print(f"PASS VA 0x{va:x} page")
for va in [0x40008d80, 0x09000000, 0x40000000]: walk(va)
print("PASS all critical VA walks")
