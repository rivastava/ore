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
# copies the task image from the plan-derived flash offset to 0x40800000.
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

# 2. ramdisk archive + fragment: ORE-owned representation (M10.5D). The
#    ore-ramdisk-v1 archive layout, the [nfiles][name_len][name][data_len]
#    packing, and the _rd_size/_rd_base/_ramdisk fragment are all defined in
#    stdlib/ramdisk.ore (pack mode: explicit file list). This script writes
#    the ORE-emitted fragment; it never packs the archive itself.
RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
if ! "$RD_EMITTER" pack "${FILES[@]}" > "$SCRATCH/ramdisk.s" 2> "$SCRATCH/rd.err"; then
    echo "boot_kernel_ore: ramdisk emission failed" >&2
    cat "$SCRATCH/rd.err" >&2
    exit 1
fi
BLOB_SIZE=$(sed -n 's/^ramdisk: blob size \([0-9]*\) bytes$/\1/p' "$SCRATCH/rd.err")
[ -n "$BLOB_SIZE" ] || { echo "boot_kernel_ore: ramdisk blob size missing" >&2; exit 1; }
# FZ-FS-001: the kernel's _fs_open walker bounds every field against the
# blob size, so the ramdisk must publish its own byte count. The emitter
# defines _rd_size AFTER kernel.s's slot (last-wins in the assembler), so the
# kernel resolves the real blob size instead of the placeholder 0.

# 3. materialize the TASK image (program + the ORE-native runtime + arch
#    leaves + machine bindings) via the single canonical path.
#    Task entry resolution: a program that declares its own entry
#    (`fn _ore_task`, emitted as `__ore_task:` by the backend) runs at that
#    function — the `_start` scaffold is left UNRENAMED so it can never
#    shadow the program's real entry (the image layer resolves `_ore_task`
#    then `__ore_task`; renaming `_start` would alias the scaffold onto
#    `_ore_task` and silently boot the program's no-op main instead of its
#    harness). Programs without their own entry (a plain `main()` program)
#    get the traditional rename: `_start` becomes the task entry.
if grep -qE '^__ore_task:' "$SCRATCH/$PROGNAME.s"; then
    cp "$SCRATCH/$PROGNAME.s" "$SCRATCH/$PROGNAME.ren.s"
else
    sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"
fi
TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
# Canonical W^X composition (see tools/task_compose.sh).
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/kore_t.txt" "$SCRATCH/kore_t.dat" \
    "$SCRATCH/$PROGNAME.ren.s" "$TASK_RT"
if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.asm.log"; then
    echo "boot_kernel_ore: task materialization failed" >&2
    cat "$SCRATCH/task.asm.log" >&2 2>/dev/null
    exit 1
fi
# Derive the W^X guard split from the built artifact via the ORE driver;
# build_kernel consumes the task syms path from the environment.
export TASK_SYMS="$SCRATCH/task.asm.log"
TASK_ENTRY=$(awk '$1 == "symbol" && $2 == "_ore_task" { print $4; exit }' "$SCRATCH/task.asm.log")
if [ -z "$TASK_ENTRY" ]; then
    # the program declares its own entry (`fn _ore_task`), emitted behind the
    # backend's `__ore_task` label — same fallback order as image.ore final
    TASK_ENTRY=$(awk '$1 == "symbol" && $2 == "__ore_task" { print $4; exit }' "$SCRATCH/task.asm.log")
fi
[ -n "$TASK_ENTRY" ] || { echo "boot_kernel_ore: _ore_task/__ore_task symbol not found" >&2; exit 1; }
echo "task entry: $TASK_ENTRY"

# 4. materialize the KERNEL image (loader + kernel + ramdisk + runtime).
#    The ramdisk is part of the kernel image so the kernel's file syscalls
#    read it directly. tools/build_kernel.sh is the single canonical kernel
#    materializer: it embeds the ORE-generated page tables (machine-demo.conf)
#    and patches every machine-geometry slot from that description.
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s "$SCRATCH/ramdisk.s" tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "boot_kernel_ore: kernel materialization failed" >&2
    exit 1
fi
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")

# 5. patch the kernel's task wiring and combine via the single image tool.
#    _task_entry is patched BY SYMBOL from the assembler's table — the old
#    ORE_TASK marker byte-scan was a second, first-match symbol resolver.
TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.asm.log" "$BLOB_SIZE" \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "boot_kernel_ore: final image construction failed" >&2
    exit 1
fi

echo "booting ORE program '$PROG' as an EL0 task under the ORE kernel..."
echo "--- guest UART output ---"
$QEMU_CMD "$SCRATCH/final.bin" -nographic > "$SCRATCH/qemu.log" 2>&1 &
QPID=$!
sleep 4
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null
cat "$SCRATCH/qemu.log"
echo "--- end ---"
# a dead boot produces no UART bytes; report that as failure rather than
# letting the final echo mask it (the task entry/ramdisk patches are what
# make the guest reachable, so empty output means the boot path failed)
if [ ! -s "$SCRATCH/qemu.log" ]; then
    echo "KORE-FAIL: no UART output (guest did not boot)" >&2
    exit 1
fi
exit 0
