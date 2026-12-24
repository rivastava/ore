#!/bin/bash
# boot_ore_rt.sh — assemble the ORE freestanding runtime + test program with
# the ORE assembler (stdlib/assembler.ore via tools/asm_ore.sh) and boot the
# raw image under QEMU virt.
#
#   .s (ORE backend output / hand-written freestanding source)
#     -> stdlib/assembler.ore via tools/asm_ore.sh (production encoder)
#     -> raw image at 0x40000000
#     -> QEMU virt -bios boots it (no kernel, no libc, no host)
#     -> ORE runtime writes to the PL011 UART
#
# Usage: tools/boot_ore_rt.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-rt.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

cat "$SCRATCH" > /dev/null 2>&1 || true
# boot stub (sets sp) + rt test + runtime
STUB=tests/ore_rt_boot.s
TEST=tests/ore_rt_test.s
RT=tests/ore_rt.s
cat "$STUB" "$TEST" "$RT" > "$SCRATCH/full.s"
if ! ./tools/asm_ore.sh "$SCRATCH/full.s" "$SCRATCH/full.bin" 0x40000000; then
    echo "boot_ore_rt: assembly failed" >&2
    exit 1
fi
echo "booting ORE-assembled freestanding image under QEMU virt..."
echo "--- guest UART output ---"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/full.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 5
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
