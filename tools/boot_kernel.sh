#!/bin/bash
# boot_kernel.sh — FIRST KERNEL PROOF under QEMU virt.
#
# Both built-in tasks must return to EL0 after their SVCs and preserve
# their register markers. Neither task holds the UART capability.
#
# The kernel boots on the ORE-generated page tables: tools/build_kernel.sh
# (machine-demo.conf) materializes the image. No task image is attached —
# _task_entry keeps its "ORE_TASK" marker so the kernel runs its built-in
# demo tasks.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-kernel.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot_kernel: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kernel_full.s"
if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kernel_full.s" "$SCRATCH/kernel.bin" "$SCRATCH/kernel.log" --kernel-only; then
    echo "boot_kernel: kernel materialization failed" >&2
    exit 1
fi
# Only principal 3 holds the UART capability. With that task absent, a
# successful boot is silent. Observe the actual EL0 return sites after
# mailbox receive and denied putchar, including a return to the first task.
python3 - "$SCRATCH" <<'PY'
import pathlib
import re
import shlex
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
image = root / "kernel.bin"
layout = dict(line.split("=", 1) for line in (root / "kernel.bin.layout").read_text().splitlines() if "=" in line)
pad_to = int(layout["task_flash_offset"], 0)
if image.stat().st_size > pad_to:
    raise SystemExit("boot_kernel: kernel overlaps task header")
with image.open("ab") as f:
    f.truncate(pad_to + 8)  # explicit zero size at the loader's task header

symbols = {}
for line in (root / "kernel.log").read_text().splitlines():
    fields = line.split()
    if len(fields) == 4 and fields[0] == "symbol":
        symbols[fields[1]] = int(fields[3], 0)
a, b = symbols["task_a_after_recv"], symbols["task_b_after_putchar"]
if a == b:
    raise SystemExit("boot_kernel: aliased task observation sites")
trace = root / "trace"
uart = root / "uart"
cmd = shlex.split(layout["qemu_cmd"]) + [
    str(image), "-display", "none", "-monitor", "none", "-serial", "file:" + str(uart),
    "-d", "exec,cpu,nochain", "-dfilter", f"{a:#x}+4,{b:#x}+4", "-D", str(trace),
]
with subprocess.Popen(cmd, stdin=subprocess.DEVNULL) as guest:
    try:
        guest.wait(timeout=4)
    except subprocess.TimeoutExpired:
        guest.terminate()
        try:
            guest.wait(timeout=5)
        except subprocess.TimeoutExpired:
            guest.kill()
            raise SystemExit("boot_kernel: QEMU failed to stop")
    else:
        raise SystemExit(f"boot_kernel: QEMU exited early ({guest.returncode})")

if uart.read_bytes():
    raise SystemExit("boot_kernel: unexpected UART output from unprivileged tasks")
expected = {a: (18, 0, 0x1111), b: (1, (1 << 64) - 1, 0x2222)}
order = []
for block in trace.read_text().split("Trace "):
    regs = dict((name, int(value, 16)) for name, value in re.findall(r"(PC|X00|X08|X19|X20)=([0-9a-fA-F]+)", block))
    pc = regs.get("PC")
    if pc not in expected:
        continue
    svc, result, marker = expected[pc]
    if (regs.get("X08"), regs.get("X00"), regs.get("X19"), regs.get("X20")) != (svc, result, marker, marker) or " EL0t" not in block:
        raise SystemExit(f"boot_kernel: invalid EL0 return at {pc:#x}")
    if not order or order[-1] != pc:
        order.append(pc)
if not any(order[i:i+3] == [a, b, a] for i in range(len(order)-2)):
    raise SystemExit("boot_kernel: missing EL0 A/B/A execution after SVCs")
print("boot_kernel: PASS EL0 A/B/A, mailbox empty, UART denied, markers intact")
PY
