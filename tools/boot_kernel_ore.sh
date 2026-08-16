#!/bin/bash
# boot_kernel_ore.sh — ORE program running as an EL0 task under the ORE kernel,
# with a ramdisk filesystem served by kernel file syscalls.
#
# Layout:
#   KERNEL image (0x40000000, block 0 AP=0b00 EL1 RWX / EL0 exec-only):
#     loader + kernel.s + ramdisk.s + runtime — the kernel owns the ramdisk
#     (_rd_base -> _ramdisk resolves inside the kernel image) and serves the
#     file syscalls from it.
#   TASK image (0x40800000, block 4 AP=0b01 EL0+EL1 RW + executable):
#     the ORE program (its _start renamed to _ore_task) + its own runtime copy.
#     Block 4 is EL0 read/write/execute so the task can touch its own code and
#     data (block 0 is EL0-execute-only).
#
# The kernel's _task_entry slot is patched to the task's entry address (read
# from the assembler's symbol dump, so no layout assumptions), and the loader
# copies the task image from flash offset 0x8000 to 0x40800000.
#
# Usage: tools/boot_kernel_ore.sh <prog.ore> [srcfile1 srcfile2 ...]
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-kore.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

PROG="${1:-tests/freestanding.ore}"
[ -f "$PROG" ] || { echo "no such program: $PROG" >&2; exit 1; }
shift 2>/dev/null || true
FILES=("$@")
[ "${#FILES[@]}" -gt 0 ] || FILES=("$PROG")
PROGNAME=$(basename "$PROG" .ore)

# 1. compile the user program with the ORE reg backend
if ! ./tools/ore.sh "$PROG" "$SCRATCH/$PROGNAME.s" 2> "$SCRATCH/prog.err"; then
    echo "boot_kernel_ore: ORE compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi

# 2. build the ramdisk blob and emit it as .byte directives
BLOB_SIZE=$(python3 - "$SCRATCH/ramdisk.bin" "${FILES[@]}" <<'EOF'
import sys, struct
out = sys.argv[1]; files = sys.argv[2:]
buf = bytearray(); buf += struct.pack("<Q", len(files))
for f in files:
    data = open(f, "rb").read(); name = f.encode()
    buf += struct.pack("<Q", len(name)) + name + struct.pack("<Q", len(data)) + data
open(out, "wb").write(bytes(buf))
sys.stderr.write("ramdisk: %d files, %d bytes\n" % (len(files), len(buf)))
print(len(buf))
EOF
)
[ -n "$BLOB_SIZE" ] || { echo "boot_kernel_ore: ramdisk build failed" >&2; exit 1; }
# FZ-FS-001: the kernel's _fs_open walker bounds every field against the
# blob size, so the ramdisk must publish its own byte count. The emitter
# defines _rd_size AFTER kernel.s's slot (last-wins in the assembler), so the
# kernel resolves the real blob size instead of the placeholder 0.
python3 - "$SCRATCH/ramdisk.bin" "$BLOB_SIZE" > "$SCRATCH/ramdisk.s" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
print(".section __DATA,__data")
print("_rd_size: .quad %d" % int(sys.argv[2]))
print("_ramdisk:")
for i in range(0, len(d), 8):
    c = d[i:i+8].ljust(8, b"\x00")
    print("    .byte " + " ".join(str(b) for b in c))
print(".text")
EOF

# 3. assemble the TASK image (program + its own runtime) at base 0x40800000
sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"
cat "$SCRATCH/$PROGNAME.ren.s" tests/ore_rt.s > "$SCRATCH/task.s"
python3 tools/ore_asm.py "$SCRATCH/task.s" "$SCRATCH/task.bin" 0x40800000 --symbols > "$SCRATCH/task.asm.log"
if [ ! -s "$SCRATCH/task.bin" ]; then
    echo "boot_kernel_ore: task assembly failed" >&2
    cat "$SCRATCH/task.asm.log" >&2
    exit 1
fi
TASK_ENTRY=$(awk '$1 == "symbol" && $2 == "_ore_task" { print $4 }' "$SCRATCH/task.asm.log")
[ -n "$TASK_ENTRY" ] || { echo "boot_kernel_ore: _ore_task symbol not found" >&2; exit 1; }
echo "task entry: $TASK_ENTRY"

# 4. assemble the KERNEL image (loader + kernel + ramdisk + runtime) at
#    base 0x40000000. The ramdisk is part of the kernel image so the kernel's
#    file syscalls read it directly.
cat tools/ore_boot_loader.s tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
if ! python3 tools/ore_asm.py "$SCRATCH/kern.s" "$SCRATCH/kern.bin" 0x40000000 > /dev/null; then
    echo "boot_kernel_ore: kernel assembly failed" >&2
    exit 1
fi
    if ! ./tools/check_kernel_size.sh "$SCRATCH/kern.bin"; then
        echo "boot_kernel_ore: kernel image exceeds the 16 KiB loader-copy limit" >&2
        exit 1
    fi

# 5. patch _task_entry in kern.bin: find the marker bytes 0x4F52455F5441534B
#    ("ORE_TASK") and replace with the task entry address.
python3 - "$SCRATCH/kern.bin" "$TASK_ENTRY" <<'EOF'
import sys, struct
img = bytearray(open(sys.argv[1], "rb").read())
marker = struct.pack("<Q", 0x4F52455F5441534B)
idx = img.find(marker)
if idx < 0:
    print("ERROR: _task_entry marker not found in kernel image")
    sys.exit(1)
entry = int(sys.argv[2], 16)
img[idx:idx+8] = struct.pack("<Q", entry & 0xFFFFFFFFFFFFFFFF)
open(sys.argv[1], "wb").write(bytes(img))
print("patched _task_entry at offset 0x%x = 0x%x" % (idx, entry))
EOF

# 6. combine: kernel.bin padded to 32KB, then [task_size:8][task.bin]
python3 - "$SCRATCH/kern.bin" "$SCRATCH/task.bin" "$SCRATCH/final.bin" <<'EOF'
import sys, struct
kern = open(sys.argv[1], "rb").read()
task = open(sys.argv[2], "rb").read()
pad = (0x8000 - len(kern)) % 0x8000
if pad < 0: pad += 0x8000
out = kern + b"\x00" * pad + struct.pack("<Q", len(task)) + task
open(sys.argv[3], "wb").write(out)
print("final image: %d bytes (kernel %d + pad + task %d)" % (len(out), len(kern), len(task)))
EOF

echo "booting ORE program '$PROG' as an EL0 task under the ORE kernel..."
echo "--- guest UART output ---"
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 256M \
    -bios "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
