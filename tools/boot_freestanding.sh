#!/bin/bash
# boot_freestanding.sh — THE ORE-OWNED FREESTANDING PIPELINE.
#
#   ORE source (.ore)
#     -> seed compiler (tools/ore.sh --backend reg, the ORE-written compiler)
#     -> ORE assembly (.s)
#     -> ORE assembler (tools/ore_asm.py)
#     -> raw image = tools/ore_boot_loader.s (flash->RAM copy) + program + runtime
#     -> QEMU virt -bios boots it; program runs from writable RAM at 0x40000000
#        (no macOS, no libc, no libSystem, no host runtime)
#
# The flash boot loader copies the whole image from flash (0x0, where -bios
# loads it) into RAM at 0x40000000 and jumps there, so the mutable globals
# (_heap_cursor, _ore_argc_data/argv_data) live in writable RAM — the image
# itself is never corrupted by stores.
#
# Usage: tools/boot_freestanding.sh [file.ore]   (default tests/freestanding.ore)
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-free.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

SRC="${1:-tests/freestanding.ore}"
[ -f "$SRC" ] || { echo "no such source: $SRC" >&2; exit 1; }
NAME=$(basename "$SRC" .ore)

if ! ./tools/ore.sh "$SRC" "$SCRATCH/$NAME.s" 2> "$SCRATCH/$NAME.err"; then
    echo "boot_freestanding: ORE compile failed" >&2
    cat "$SCRATCH/$NAME.err" >&2
    exit 1
fi
# the backend emits its own _start (which expects argc/argv); rename it so the
# flash loader's adr target is unambiguous, and strip pos/srcpos debug lines.
sed 's/^_start:/_entry:/' "$SCRATCH/$NAME.s" > "$SCRATCH/$NAME.ren.s"
cat tools/ore_boot_loader.s "$SCRATCH/$NAME.ren.s" tests/ore_rt.s > "$SCRATCH/$NAME.full.s"
if ! python3 tools/ore_asm.py "$SCRATCH/$NAME.full.s" "$SCRATCH/$NAME.bin" 0x40000000 > /dev/null; then
    echo "boot_freestanding: ORE assembler failed" >&2
    exit 1
fi
# FZ-KERN-001: the boot loader copies the first 16 KiB of the flash image;
# a larger image would silently run truncated code.
if ! ./tools/check_kernel_size.sh "$SCRATCH/$NAME.bin"; then
    echo "boot_freestanding: image exceeds the 16 KiB loader-copy limit" >&2
    exit 1
fi
echo "booting ORE-compiled '$SRC' under QEMU virt (no host runtime)..."
echo "--- guest UART output ---"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/$NAME.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
