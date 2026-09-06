#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# machine_desc.py — parser and validator for the ORE machine description.
#
# The machine description (machine/machine.conf) is the single declarative
# source of truth for construction-critical constants. This tool:
#   * parses the file strictly (unknown keys are rejected so a typo cannot
#     silently drift the build),
#   * validates the declared invariants (region ownership, non-overlap,
#     entry bounds, construction-input existence) BEFORE any image is built,
#   * emits a normalized key/value dump for the construction pipeline.
#
# Usage:
#   machine_desc.py validate <conf>          exit 0/1 with diagnostics
#   machine_desc.py dump <conf>              normalized key=value (shell-safe)
#   machine_desc.py get <conf> <key>         print one value
#
# The grammar is deliberately trivial (one `key = value` per line, '#' comment)
# so the same file can later be parsed by ORE itself when the machine model
# becomes ORE-native.

import sys


def parse(path):
    """Return an ordered dict of {key: raw_value}. Raises ValueError on
    malformed lines. Unknown keys are NOT rejected here — the schema check
    lives in validate() so callers that want raw access can use dump()."""
    out = {}
    for lineno, line in enumerate(open(path), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        # Inline comments: strip from a '#' preceded by whitespace (addresses
        # and tokens never contain '#', and a '#' glued to a token would be a
        # syntax error below anyway).
        hash_i = line.find("#")
        if hash_i > 0 and line[hash_i - 1].isspace():
            line = line[:hash_i].strip()
        if not line:
            continue
        if "=" not in line:
            raise ValueError("%s:%d: expected 'key = value': %r" % (path, lineno, line))
        k, v = line.split("=", 1)
        k, v = k.strip(), v.strip()
        if not k or not v:
            raise ValueError("%s:%d: empty key or value" % (path, lineno))
        if k in out:
            raise ValueError("%s:%d: duplicate key %r" % (path, lineno, k))
        out[k] = v
    return out


def as_int(v):
    return int(v, 0)


def region(name, base, size):
    return {"name": name, "base": base, "end": base + size}


def regions_ok(a, b):
    """Two [base,end) regions must be disjoint."""
    return a["end"] <= b["base"] or b["end"] <= a["base"]


def addr_in(addr, r):
    return r["base"] <= addr < r["end"]


class Schema:
    # key -> value kind: int (0x/decimal), str, list (comma-separated)
    INT = "int"
    STR = "str"
    LIST = "list"

    KEYS = {
        "meta.schema": INT,
        "machine.name": STR,
        "machine.arch": STR,
        "machine.cpu": STR,
        "machine.board": STR,
        "machine.ram_size": INT,
        "machine.page_size": INT,
        "machine.block_granularity": INT,
        "memory.image_base": INT,
        "memory.kernel_base": INT,
        "memory.task_base": INT,
        "memory.allocator_base": INT,
        "memory.allocator_size": INT,
        "memory.heap_base": INT,
        "memory.heap_end": INT,
        "memory.stack_top": INT,
        "memory.stack_floor": INT,
        "memory.ram_top": INT,
        "memory.identity_top": INT,
        "device.uart_base": INT,
        "device.gic_dist": INT,
        "device.gic_cpu": INT,
        "image.kernel_max": INT,
        "image.kernel_pad": INT,
        "task.name": STR,
        "task.entry": STR,
        "task.privilege": STR,
        "task.argc": INT,
        "task.argv": LIST,
        "ramdisk.format": STR,
        "ramdisk.owner": STR,
        "ramdisk.root": STR,
        "syscall.version": INT,
        "syscall.open": INT,
        "syscall.lseek": INT,
        "syscall.read": INT,
        "syscall.close": INT,
        "boot.order": LIST,
        "build.compiler": STR,
        "build.backend": STR,
        "build.kernel_source": STR,
        "build.runtime_source": STR,
        "build.loader_source": STR,
        "build.assembler": STR,
        "build.qemu": STR,
    }


def coerce(k, v):
    kind = Schema.KEYS.get(k)
    if kind == Schema.INT:
        try:
            return as_int(v)
        except ValueError:
            raise ValueError("key %r: not an integer: %r" % (k, v))
    if kind == Schema.LIST:
        return [t.strip() for t in v.split(",") if t.strip()]
    return v


def validate(path, root="."):
    """Return list of diagnostic strings (empty = valid)."""
    errs = []
    raw = parse(path)
    for k in Schema.KEYS:
        if k not in raw:
            errs.append("missing required key: %r" % k)
    if errs:
        return errs
    for k, v in raw.items():
        if k not in Schema.KEYS:
            errs.append("unknown key: %r" % k)
        else:
            try:
                coerce(k, v)
            except ValueError as e:
                errs.append(str(e))
    if errs:
        return errs
    c = {k: coerce(k, v) for k, v in raw.items()}

    if c["meta.schema"] != 1:
        errs.append("meta.schema must be 1 (got %d)" % c["meta.schema"])
    if c["machine.arch"] != "aarch64":
        errs.append("machine.arch must be aarch64")

    # ---- regions ----
    page = c["machine.page_size"]
    block = c["machine.block_granularity"]
    if page != 0x1000:
        errs.append("page_size must be 0x1000")
    if block != 0x200000:
        errs.append("block_granularity must be 0x200000")

    ram_top = c["memory.ram_top"]
    kernel = region("kernel", c["memory.kernel_base"], c["image.kernel_max"])
    alloc = region("allocator", c["memory.allocator_base"], c["memory.allocator_size"])
    taskimg = region("task-image", c["memory.task_base"], block)
    stack = region("stack", c["memory.stack_floor"],
                   c["memory.stack_top"] - c["memory.stack_floor"])
    heap = region("heap", c["memory.heap_base"],
                  c["memory.heap_end"] - c["memory.heap_base"])
    allr = [kernel, alloc, taskimg, stack, heap]

    # 1. memory regions do not overlap illegally.
    for i in range(len(allr)):
        for j in range(i + 1, len(allr)):
            if not regions_ok(allr[i], allr[j]):
                errs.append("illegal overlap: %s [0x%x,0x%x) x %s [0x%x,0x%x)" % (
                    allr[i]["name"], allr[i]["base"], allr[i]["end"],
                    allr[j]["name"], allr[j]["base"], allr[j]["end"]))

    # 2. allocator does not own image memory: allocator must sit strictly
    #    between the kernel image bound and the task image, and end exactly at
    #    the task base (the handwritten kernel's _kalloc_end = 0x40800000).
    #    It need not be adjacent to the kernel: the page tables, kernel
    #    stacks, and task0/1 private pages live in the gap.
    if c["memory.allocator_base"] <= c["memory.kernel_base"] + c["image.kernel_max"]:
        errs.append("allocator_base must lie above the kernel image")
    if c["memory.allocator_base"] + c["memory.allocator_size"] != c["memory.task_base"]:
        errs.append("allocator_base+allocator_size must equal task_base")

    # 3. task image lies inside its declared region (block 4) and fits in RAM.
    if c["memory.task_base"] % block != 0:
        errs.append("task_base must be block-aligned (2 MiB)")
    if taskimg["end"] > ram_top:
        errs.append("task image extends beyond ram_top")

    # 4. stack is a whole number of blocks between the task image and heap.
    if c["memory.stack_floor"] != taskimg["end"]:
        errs.append("stack_floor must equal the task-image block end")
    if c["memory.stack_top"] > c["memory.heap_base"]:
        errs.append("stack_top must be at or below heap_base")
    if (c["memory.stack_top"] - c["memory.stack_floor"]) % block != 0:
        errs.append("stack region must span whole 2 MiB blocks")

    # 5. EL0 task-owned regions (task image, stack, heap) must NOT contain any
    #    EL1-only/device region: the kernel image or the UART/GIC devices.
    for owned in (taskimg, stack, heap):
        for probe in ("memory.kernel_base", "device.uart_base",
                      "device.gic_dist", "device.gic_cpu"):
            a = c[probe]
            if addr_in(a, owned):
                errs.append("%s (0x%x) lies inside EL0-owned %s [0x%x,0x%x)" % (
                    probe, a, owned["name"], owned["base"], owned["end"]))

    # 6. heap lies inside the declared RAM window and below ram_top.
    if c["memory.heap_base"] < c["memory.task_base"]:
        errs.append("heap_base must be above the task image")
    if c["memory.heap_end"] > c["memory.identity_top"]:
        errs.append("heap_end must be <= identity_top (the EL0 identity window "
                    "ends there)")
    if c["memory.identity_top"] > c["memory.ram_top"]:
        errs.append("identity_top must be <= ram_top")
    if c["memory.heap_base"] >= c["memory.heap_end"]:
        errs.append("heap region empty")

    # 7. devices must be distinct and outside every owned region.
    devs = [c["device.uart_base"], c["device.gic_dist"], c["device.gic_cpu"]]
    if len(set(devs)) != len(devs):
        errs.append("device bases are not unique")

    # 8. kernel image must fit the loader copy bound and lie below allocator.
    if kernel["end"] > c["memory.allocator_base"]:
        errs.append("kernel image must end before the allocator range")

    # 9. task identities are unique (single task today; list would extend here).
    if c["task.name"] != "compiler":
        errs.append("task.name must be 'compiler' in the v1 machine")
    if c["task.privilege"] != "EL0":
        errs.append("task.privilege must be EL0")

    # 10. construction references resolve.
    for key in ("build.compiler", "build.kernel_source", "build.runtime_source",
                "build.loader_source", "build.assembler"):
        p = c[key]
        try:
            with open("%s/%s" % (root, p), "rb"):
                pass
        except OSError:
            errs.append("construction input missing: %s (%r)" % (key, p))
    # ramdisk root must resolve too.
    try:
        with open("%s/%s" % (root, c["ramdisk.root"]), "rb"):
            pass
    except OSError:
        errs.append("ramdisk root missing: %r" % c["ramdisk.root"])

    # 10b. the declared task argv count must match the declared argc.
    if len(c["task.argv"]) != c["task.argc"]:
        errs.append("task.argc (%d) != task.argv length (%d)" % (
            c["task.argc"], len(c["task.argv"])))

    # 11. required machine components exist (loader/kernel/runtime are the
    #     handwritten inputs; presence already checked above).
    if c["boot.order"] != ["loader", "kernel", "runtime", "task"]:
        errs.append("boot.order must be loader,kernel,runtime,task")

    return errs


def main():
    if len(sys.argv) < 3:
        sys.stderr.write("usage: machine_desc.py validate|dump|get <conf> [key]\n")
        return 2
    cmd, conf = sys.argv[1], sys.argv[2]
    try:
        raw = parse(conf)
    except ValueError as e:
        sys.stderr.write("machine_desc: parse error: %s\n" % e)
        return 1
    if cmd == "get":
        if len(sys.argv) < 4 or sys.argv[3] not in raw:
            sys.stderr.write("machine_desc: unknown key\n")
            return 1
        print(raw[sys.argv[3]])
        return 0
    if cmd == "dump":
        for k in Schema.KEYS:
            if k in raw:
                v = coerce(k, raw[k])
                if isinstance(v, list):
                    v = ",".join(v)
                elif not isinstance(v, int):
                    # shell-quote string values so `eval` on the dump is safe
                    v = repr(v)
                print("%s=%s" % (k.replace(".", "_"), v))
        return 0
    if cmd == "validate":
        errs = validate(conf)
        if errs:
            for e in errs:
                sys.stderr.write("machine-desc-invalid: %s\n" % e)
            return 1
        print("machine-desc-valid: %s" % conf)
        return 0
    sys.stderr.write("machine_desc: unknown command %r\n" % cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main())
