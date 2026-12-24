#!/usr/bin/env python3
"""I1 gate: effective permission checks — no W+X, no EL0-writable exec, stacks/PT XN"""
import pathlib, struct, sys
build = pathlib.Path(sys.argv[1]) if len(sys.argv)>1 else pathlib.Path("build/machine")
pt_candidates = [build / "pt.bin", build / "kern.bin.pt.bin"]
pt_path = next((p for p in pt_candidates if p.exists()), None)
if not pt_path:
    print(f"FAIL: no pt.bin in {build}", file=sys.stderr); sys.exit(1)
pt = pt_path.read_bytes()
# PT layout: fixed tables at fixed offsets from pt_base, plus one L3 per
# task-image block beyond the first (L3T_2 at +0xF000, ...). Single-block
# machines have 15 tables; the two-block selfhost machine has 16.
# We check all page/block descriptors in the blob for W+X and EL0-writable exec
def check_desc(desc, name):
    typ = desc & 0x3
    if typ == 0: return None  # invalid
    # page: 0b11, block: 0b01
    if typ not in (1,3):
        return None
    # AF must be 1 for valid mapping
    af = (desc >> 10) & 1
    if af == 0:
        return None  # ignore non-AF (should not happen)
    ap = (desc >> 6) & 0x3
    xn = (desc >> 54) & 1  # UXN
    # W+X: writable (AP 0b00 EL1 RW or 0b01 EL0+EL1 RW) and executable (XN==0)
    writable = ap in (0,1)
    if writable and xn == 0:
        return f"{name} W+X violation: AP={ap:02b} XN={xn} desc=0x{desc:016x}"
    # EL0-writable exec (privileged exec from EL0-writable) is same as W+X for ap==1
    # Already covered, but explicit:
    if ap == 1 and xn == 0:
        return f"{name} EL0-writable exec: AP=01 XN=0 desc=0x{desc:016x}"
    return None

# Walk all tables (each 512*8 bytes); order matches the ORE pagetables
# fragment placement: L3G_2 at ptb+0xD000, L3H_2 (heap pool) at ptb+0xE000,
# then one L3T_2 per extra task-image block starting at ptb+0xF000.
table_names = ["PT_LO","L0_0","L1_0","L2M_0","L3_0","L0_1","L1_1","L2M_1","L3_1","L0_2","L1_2","L2M_2","L2H_2","L3G_2","L3H_2"]
if len(pt) == 16 * 0x1000:
    table_names = table_names + ["L3T_2"]
failures = []
expected_bytes = len(table_names) * 0x1000
if len(pt) != expected_bytes:
    failures.append(f"pt blob is {len(pt)} bytes, expected {expected_bytes} ({len(table_names)} tables)")
for idx, name in enumerate(table_names):
    off = idx * 0x1000
    if off + 0x1000 > len(pt):
        continue
    for i in range(512):
        desc = struct.unpack("<Q", pt[off + i*8: off + i*8+8])[0]
        if desc == 0:
            continue
        # only check page/block descriptors, not table descriptors (0b11 vs 0b01)
        # table descriptors have bit0=1, bit1=1 but high bits zero and no AF? Actually table has AF? No
        # Distinguish: table desc = next|0b11 with no AF? But we check AF above, table has no AF? In our generation, table desc = next|3, no AF bit, so af check will fail? Actually table desc has no AF at bit10, but our check requires AF==1, so table will be ignored.
        # For block vs page, both have AF, so we check.
        err = check_desc(desc, f"{name}[{i}]")
        if err:
            failures.append(err)

# Additional specific checks: exec pages should be RO (ap 2 or 3) and XN 0
# Derive exec page count from the plan when available, otherwise probe.
execp = 12  # default for current kernels (must match machine.conf)
try:
    import subprocess, pathlib as _pl
    # Try to read exec_page_count from machine-demo.conf via driver or direct grep
    for conf in ["machine/machine-demo.conf", "machine/machine.conf"]:
        p = _pl.Path(conf)
        if p.exists():
            for line in p.read_text().splitlines():
                if "exec_page_count" in line and "=" in line and not line.strip().startswith("#"):
                    try:
                        v = line.split("=")[1].strip().split()[0]
                        execp = int(v, 0)
                        break
                    except: pass
            break
except: pass
for l3_off, l3_name in [(4*0x1000, "L3_0"), (8*0x1000, "L3_1")]:
    for i in range(execp):
        desc = struct.unpack("<Q", pt[l3_off + i*8: l3_off + i*8+8])[0]
        ap = (desc >> 6) & 0x3
        xn = (desc >> 54) & 1
        if ap not in (2,3) or xn != 0:
            failures.append(f"{l3_name}[{i}] exec page expected RO+X (ap 2/3 xn0) got ap={ap:02b} xn={xn} 0x{desc:016x} (execp={execp})")
# Also ensure first data page بعد exec is XN=1 (no exec spill)
for l3_off, l3_name in [(4*0x1000, "L3_0"), (8*0x1000, "L3_1")]:
    i = execp
    desc = struct.unpack("<Q", pt[l3_off + i*8: l3_off + i*8+8])[0]
    if desc != 0:
        xn = (desc >> 54) & 1
        ap = (desc >> 6) & 0x3
        if xn != 1:
            failures.append(f"{l3_name}[{i}] first data page بعد exec expected XN=1 got xn={xn} ap={ap:02b} 0x{desc:016x} (execp={execp})")

# Stack/PT pages must be XN=1 (check a few known stack-related pages if we can infer)
# PT region pages 16-29 are data, already covered by W+X check (they are ap0 xn1)
# Priv pages + the demo-task user-stack pages (tstack0/tstack1): EL0 RW data
# pages, never executable. Derive the page indices from the machine
# description by VA so the check tracks layout moves (the old hardcoded
# page 35/36 silently checked pages that were not the priv pages).
conf_pages = {}
try:
    for conf in ["machine/machine-demo.conf", "machine/machine.conf"]:
        p = _pl.Path(conf)
        if p.exists():
            for line in p.read_text().splitlines():
                if line.startswith("memory.") and "=" in line and not line.strip().startswith("#"):
                    parts = line.split("=")
                    key = parts[0].strip().replace("memory.", "")
                    try:
                        val = int(parts[1].strip().split()[0], 0)
                    except (ValueError, IndexError):
                        continue
                    if key in ("priv0", "priv1", "tstack0", "tstack1", "kernel_base"):
                        conf_pages[key] = val
            break
except Exception:
    pass
if "kernel_base" in conf_pages:
    kb = conf_pages["kernel_base"]
    for l3_off, l3_name, priv_key, tst_key in [
            (4 * 0x1000, "L3_0", "priv0", "tstack0"),
            (8 * 0x1000, "L3_1", "priv1", "tstack1")]:
        for key in (priv_key, tst_key):
            if key not in conf_pages:
                continue
            page_idx = (conf_pages[key] - kb) >> 12
            if not (0 <= page_idx < 512):
                failures.append(f"{l3_name} {key} page index {page_idx} out of range")
                continue
            desc = struct.unpack("<Q", pt[l3_off + page_idx * 8: l3_off + page_idx * 8 + 8])[0]
            if desc != 0:
                xn = (desc >> 54) & 1
                ap = (desc >> 6) & 0x3
                if xn != 1:
                    failures.append(f"{l3_name}[{page_idx}] {key} page expected XN=1 got {xn} 0x{desc:016x}")
                if ap != 1:
                    failures.append(f"{l3_name}[{page_idx}] {key} page expected EL0 RW (ap=01) got ap={ap:02b} 0x{desc:016x}")

if failures:
    for f in failures:
        print(f"FAIL {f}", file=sys.stderr)
    sys.exit(1)
print(f"PASS no W+X, exec RO+X, priv/stack XN for {len(table_names)} tables")
