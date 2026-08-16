#!/bin/bash
# boot_kernel.sh — FIRST KERNEL PROOF under QEMU virt.
#
# EL1 kernel entry -> installs the exception vector table (VBAR_EL1) ->
# creates an EL0 user task (SP_EL0, ELR_EL1, SPSR_EL1=EL0t) -> eret to EL0 ->
# the user task runs at EL0 and issues SVC syscalls -> the kernel's sync
# handler dispatches (putchar syscall prints via the PL011 runtime, exit
# halts). No macOS/libc/libSystem anywhere.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-kernel.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

sed 's/^_start:/_entry:/' tests/kernel.s > "$SCRATCH/kernel.s"
cat tools/ore_boot_loader.s "$SCRATCH/kernel.s" tests/ore_rt.s > "$SCRATCH/kernel_full.s"
if ! python3 tools/ore_asm.py "$SCRATCH/kernel_full.s" "$SCRATCH/kernel.bin" 0x40000000 > /dev/null; then
    echo "boot_kernel: ORE assembler failed" >&2
    exit 1
fi
# FZ-KERN-001: the boot loader copies the first 16 KiB; the kernel image
# must fit or the boot silently runs truncated code.
if ! ./tools/check_kernel_size.sh "$SCRATCH/kernel.bin"; then
    echo "boot_kernel: kernel image exceeds the 16 KiB loader-copy limit" >&2
    exit 1
fi
echo "booting the ORE kernel under QEMU virt (EL1 kernel -> EL0 user -> SVC)..."
echo "--- guest UART output ---"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/kernel.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 3
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
