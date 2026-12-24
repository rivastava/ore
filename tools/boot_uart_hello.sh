#!/bin/bash
# boot_uart_hello.sh — regenerate the ORE-encoded freestanding UART hello and
# boot it under QEMU virt. Produces a raw AArch64 binary whose machine code is
# generated entirely by ORE's own encoder (stdlib/encoder.ore) — no assembler
# is used for the guest image.
#
#   ORE source (tests/uart_hello.ore)
#     -> ORE compiler (Rust reference or seed) builds the word-emitter driver
#     -> driver prints 32-bit words via stdlib/encoder.ore
#     -> python writes them little-endian to hello.bin (raw image)
#     -> QEMU virt -bios hello.bin boots straight into the image (no kernel,
#        no libc, no host) and the image writes "ORE HAS THE MACHINE" to the
#        PL011 UART at 0x09000000
#
# Usage: tools/boot_uart_hello.sh
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-uart.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# build the word-emitter driver (Rust reference, or the seed if no cargo)
ORE_BIN=""
if [ -x target/release/ore ]; then
    ORE_BIN=target/release/ore
else
    ORE_BIN=./seed/obecir
fi
if ! "$ORE_BIN" -o "$SCRATCH/uart.s" tests/uart_hello.ore 2>"$SCRATCH/err.txt"; then
    echo "boot_uart_hello: compile of tests/uart_hello.ore failed" >&2
    head -5 "$SCRATCH/err.txt" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
if [ -z "$SDKS" ]; then
    echo "boot_uart_hello: no macOS SDK" >&2
    exit 1
fi
if ! as -arch arm64 -o "$SCRATCH/uart.o" "$SCRATCH/uart.s" 2>"$SCRATCH/as.err" \
   || ! as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>"$SCRATCH/as.err" \
   || ! as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>"$SCRATCH/as.err" \
   || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/uart.bin" "$SCRATCH/uart.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDKS" 2>"$SCRATCH/ld.err"; then
    echo "boot_uart_hello: as/ld of the driver failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    head -5 "$SCRATCH/ld.err" >&2
    exit 1
fi
if ! "$SCRATCH/uart.bin" > "$SCRATCH/words.txt" 2>/dev/null; then
    echo "boot_uart_hello: word-emitter driver failed" >&2
    exit 1
fi
python3 - <<EOF
import struct
words = []
for line in open("$SCRATCH/words.txt"):
    line = line.strip()
    if line and line.lstrip("-").isdigit():
        words.append(int(line) & 0xFFFFFFFF)
open("$SCRATCH/hello.bin", "wb").write(b"".join(struct.pack("<I", w) for w in words))
print("encoded %d words (%d bytes) of guest machine code" % (len(words), len(words) * 4))
EOF

echo "booting ORE-encoded freestanding image under QEMU virt (no libc, no host)..."
echo "--- guest UART output ---"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/hello.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
