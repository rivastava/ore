#!/bin/bash
# check_kernel_size.sh <kern.bin> — FZ-KERN-001 build-time size assert.
#
# The boot loader copies the first 16 KiB (0x4000) of the flash image into
# RAM at 0x40000000 (tools/ore_boot_loader.s:12). The kernel image (loader +
# tests/kernel.s + runtime, WITHOUT the task payload at offset 0x8000) must
# therefore be strictly smaller than 16 KiB, else the tail of the image (and
# with it parts of the kernel data/allocator) is never copied and the boot
# silently runs truncated code. Exit 0 = OK; exit 1 = image too large.
set -u
KERN_BIN="$1"
[ -n "$KERN_BIN" ] || { echo "check_kernel_size: no kernel image given" >&2; exit 2; }
SIZE=$(wc -c < "$KERN_BIN" | tr -d ' ')
if [ "$SIZE" -ge 16384 ]; then
    echo "KERN-SIZE-FAIL: kernel image is $SIZE bytes (>= 16 KiB loader-copy limit)" >&2
    exit 1
fi
echo "KERN-SIZE-OK: kernel image is $SIZE bytes (< 16 KiB loader-copy limit)"
exit 0
