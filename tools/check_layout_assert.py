#!/usr/bin/env python3
"""I2 permanent layout-assertion gate (M13.5 blocker-1 + S1 heap/pool).

Asserts the machine layout invariants that the pre-I2 construction pipeline
violated: the task0/task1 private RW pages (memory.priv0/priv1) were aliased
onto the demo tasks' user stacks (priv1 aliased onto the task_b stack page) — one page claimed by two
model entities — and the S1 heap/pool overlap (heap grew across the
conf-owned dynamic pool range).

The gate verifies, mechanically from the machine description:

  1. every scaffolding page (kstack0/1/2, priv0/1, tstack0/1) is page-aligned;
  2. every scaffolding page sits inside its intended region — the scaffolding
     gap [kernel_base + kernel_max, allocator_base) — so it is disjoint from
     the kernel image (kernel writable state) and the allocator arena;
  3. private pages never overlap task stacks (THE blocker-1 assertion);
  4. all scaffolding pages are pairwise disjoint;
  5. no scaffolding page overlaps the page-table region, the kernel image,
     the allocator arena, or the M13.4 dynamic pool (conf-owned range);
  6. the task heap [heap_base, heap_end) is disjoint from the dynamic pool.

A violation prints LAYOUT-ASSERT FAIL with the offending regions and exits
1; a clean layout prints LAYOUT-ASSERT PASS with every region's
base/size/end and exits 0. The same predicates run inside the construction
pipeline (stdlib/machine.ore validate), so an overlap can never build.

Usage: python3 tools/check_layout_assert.py [machine.conf]
"""
import sys

sys.path.insert(0, __import__("os").path.dirname(__file__))
from machine_desc import parse, coerce, Schema  # noqa: E402

PAGE = 0x1000
# DYN pool bounds are owned by machine.conf (memory.dyn_pool_base/size),
# derived here per conf — never restated as literals. This gate is a reader
# of the plan, not a second owner of the pool address.


def page_regions(c):
    kb = c["memory.kernel_base"]
    return {
        "kstack0": c["memory.kstack0"],
        "kstack1": c["memory.kstack1"],
        "kstack2": c["memory.kstack2"],
        "priv0": c["memory.priv0"],
        "priv1": c["memory.priv1"],
        "tstack0": c["memory.tstack0"],
        "tstack1": c["memory.tstack1"],
    }, kb


def overlap(a0, a1, b0, b1):
    return a0 < b1 and b0 < a1


def main():
    conf = sys.argv[1] if len(sys.argv) > 1 else "machine/machine.conf"
    raw = parse(conf)
    missing = [k for k in Schema.KEYS if k not in raw]
    if missing:
        print("LAYOUT-ASSERT FAIL: conf missing keys: %s" % ", ".join(missing))
        return 1
    c = {k: coerce(k, raw[k]) for k, v in raw.items()}
    regions, kb = page_regions(c)
    POOL0 = c["memory.dyn_pool_base"]
    POOL1 = POOL0 + c["memory.dyn_pool_size"]
    kmax = c["image.kernel_max"]
    ab = c["memory.allocator_base"]
    asz = c["memory.allocator_size"]
    ptb = c["memory.pt_base"]
    ptsz = c["memory.pt_size"]
    gap0 = kb + kmax
    gap1 = ab
    estk = c["memory.early_stack"]

    fail = []
    for name, base in regions.items():
        if base % PAGE != 0:
            fail.append("%s 0x%x not page-aligned" % (name, base))
        if base < gap0 or base >= gap1:
            fail.append("%s 0x%x outside scaffolding gap [0x%x,0x%x)"
                        % (name, base, gap0, gap1))
    if estk % PAGE != 0:
        fail.append("early_stack 0x%x not page-aligned" % estk)
    if estk < kb or estk > ab:
        fail.append("early_stack 0x%x outside constructed RAM" % estk)

    names = list(regions)
    for i in range(len(names)):
        for j in range(i + 1, len(names)):
            a, b = names[i], names[j]
            if overlap(regions[a], regions[a] + PAGE, regions[b], regions[b] + PAGE):
                fail.append("%s [0x%x,0x%x) overlaps %s [0x%x,0x%x)"
                            % (a, regions[a], regions[a] + PAGE,
                               b, regions[b], regions[b] + PAGE))

    for name, base in regions.items():
        for r0, r1, label in ((ptb, ptb + ptsz, "page-table region"),
                              (kb, kb + kmax, "kernel image (writable state)"),
                              (ab, ab + asz, "allocator arena"),
                              (POOL0, POOL1, "dynamic pool")):
            if overlap(base, base + PAGE, r0, r1):
                fail.append("%s [0x%x,0x%x) overlaps %s [0x%x,0x%x)"
                            % (name, base, base + PAGE, label, r0, r1))

    # THE blocker-1 assertion: private pages vs task stacks.
    for pkey in ("priv0", "priv1"):
        for tkey in ("tstack0", "tstack1"):
            p, t = regions[pkey], regions[tkey]
            if overlap(p, p + PAGE, t, t + PAGE):
                fail.append("BLOCKER: %s [0x%x,0x%x) overlaps task stack %s [0x%x,0x%x)"
                            % (pkey, p, p + PAGE, tkey, t, t + PAGE))

    # S1 closure: heap must be disjoint from the dynamic pool (construction-time).
    hb = c["memory.heap_base"]
    he = c["memory.heap_end"]
    if overlap(hb, he, POOL0, POOL1):
        fail.append("heap [0x%x,0x%x) overlaps dynamic pool [0x%x,0x%x)"
                    % (hb, he, POOL0, POOL1))

    print("layout regions (base, size, end):")
    order = ["kstack0", "kstack1", "kstack2", "priv0", "priv1",
             "tstack0", "tstack1", "early_stack"]
    for name in order:
        if name == "early_stack":
            base, size = estk - PAGE, PAGE
        else:
            base, size = regions[name], PAGE
        print("  %-12s base=0x%-10x size=0x%-6x end=0x%x"
              % (name, base, size, base + size))
    print("  %-12s base=0x%-10x size=0x%-6x end=0x%x" % ("pt", ptb, ptsz, ptb + ptsz))
    print("  %-12s base=0x%-10x size=0x%-6x end=0x%x"
          % ("kernel", kb, kmax, kb + kmax))
    print("  %-12s base=0x%-10x size=0x%-6x end=0x%x"
          % ("allocator", ab, asz, ab + asz))
    print("  %-12s base=0x%-10x size=0x%-6x end=0x%x"
          % ("dyn_pool", POOL0, POOL1 - POOL0, POOL1))
    print("  %-12s base=0x%-10x size=0x%-6x end=0x%x"
          % ("heap", hb, he - hb, he))

    if fail:
        for f in fail:
            print("LAYOUT-ASSERT FAIL: %s" % f)
        return 1
    print("LAYOUT-ASSERT PASS: private pages disjoint from task stacks, "
          "PT, kernel writable state, dynamic pool, allocator; "
          "all scaffolding pages page-aligned in the scaffolding gap")
    return 0


if __name__ == "__main__":
    sys.exit(main())