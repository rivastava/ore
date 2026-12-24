#!/bin/bash
# boot_selfhost.sh — THE SECOND SELF-HOSTING LOOP.
#
# The ORE compiler (obec-ir.ore, the seed's own IR pipeline, compiled by the
# seed with the reg backend) runs INSIDE the ORE environment: as an EL0 task
# under the ORE kernel on QEMU virt, preempted by the real timer. It reads
# its OWN SOURCE + all transitive includes from a ramdisk (served by the
# kernel's file syscalls), recompiles itself (--backend reg), and emits the
# assembly to the UART.
#
# The host captures the UART output and compares it byte-for-byte with the
# seed's own output. Identical bytes = the compiler reproduced itself inside
# its own environment = provenance. The emitted .s is then assembled with the
# same tools to rebuild the task image; its SHA-256 must equal the original
# task image (fixed point), and that rebuilt image is booted (reboot proof).
#
# Layout (kernel image stays small; the big payloads ride in the TASK image):
#   KERNEL (0x40000000): loader + kernel.s + runtime. Patched slots:
#     _task_entry   = task entry (the compiler's _start)
#     _task_argc    = 4
#     _task_argv_ptr= task-side _task_argv (array of pointers + strings)
#     _task_ab      = 0  (suppress demo-task UART chatter)
#     _rd_base      = task-side _sources (the ramdisk serves FROM the task
#                     image — EL1 can read block 4, AP=0b01)
#   TASK (0x40800000): the compiler binary + _sources (ramdisk blob: the 11
#     stdlib files) + _task_argv (["obec-ir","--backend","reg","stdlib/obec-ir.ore"])
#     + runtime. _heap_cursor patched to 0x42000000 (the compiler's working
#     set is tens of MB — far above the image at 0x40800000).
#
# Usage: tools/boot_selfhost.sh [workdir]
#   With an explicit workdir the run is checkpointed (tools/checkpoint.sh):
#   completed stages sealed with exact-HEAD receipts are reused, so an
#   externally reaped run resumes without losing proven stages. Without an
#   argument the legacy temp-dir behavior is kept (no persistence).
set -u
cd "$(dirname "$0")/.." || exit 1
if [ "${1:-}" != "" ]; then
    SCRATCH="$1"
    CKPT=1
    mkdir -p "$SCRATCH" || exit 1
else
    SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-selfhost.XXXXXX") || exit 1
    CKPT=0
fi
QPID=
stop_selfhost_guest() {
    if [ -n "$QPID" ]; then
        kill "$QPID" 2>/dev/null || :
        wait "$QPID" 2>/dev/null || :
        QPID=
    fi
}
trap 'stop_selfhost_guest; if [ "$CKPT" = 0 ]; then rm -rf "$SCRATCH"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
if [ "$CKPT" = 1 ]; then
    WORK="$SCRATCH"
    CKPT_SCRIPTS="tools/make_dev_owner.sh tools/boot_rules.ore tools/boot_proof_main.ore tools/dev_lex.ore tools/dev_stdout_host.s tools/boot_selfhost.sh tools/build_task.sh tools/build_kernel.sh tools/mkimage_final.sh tools/make_ramdisk.sh tools/make_task_runtime.sh tools/task_compose.sh tools/checkpoint.sh"
    # shellcheck disable=SC1091
    source "$(dirname "$0")/checkpoint.sh"
    ckpt_begin || exit 1
else
    ckpt_valid() { return 1; }
    ckpt_ok() { return 0; }
fi

BOOT_OWNER=$(./tools/make_dev_owner.sh boot) || { echo "SELFHOST-FAIL: native boot provenance owner unavailable" >&2; exit 1; }
MONFLAGS=""
[ -n "${ORE_QEMU_MON:-}" ] && MONFLAGS="-monitor unix:${ORE_QEMU_MON},server,nowait"
echo "boot_selfhost: compiling the compiler (seed reg backend)..."
if ckpt_valid SH0-compiler; then
    echo "SH0 compiler build: CACHED"
else
rm -f "$SCRATCH/compiler.s" "$SCRATCH/compiler.ren.s"
if ! ./tools/ore.sh stdlib/obec-ir.ore "$SCRATCH/compiler.s" 2> "$SCRATCH/compiler.err"; then
    echo "boot_selfhost: compiler build failed" >&2
    cat "$SCRATCH/compiler.err" >&2
    exit 1
fi
sed 's/^_start:/_ore_task:/' "$SCRATCH/compiler.s" > "$SCRATCH/compiler.ren.s"
ckpt_ok SH0-compiler compiler.s compiler.ren.s || exit 1
fi

# ---- sources blob: ORE-owned ramdisk representation (M10.5D) ----
# (Emitted inside SH1-task below so cached runs skip reconstruction. Archive
# layout, #include closure walk, _sources/_task_argv labels: stdlib/ramdisk.ore.)

# ---- materialize the TASK image via the single canonical path ----
# tools/build_task.sh owns the task-side mandatory bindings (the compiler's
# working-set heap comes from the machine description, not literals here);
# this script extracts only the wiring symbols it patches below. The task
# runtime is the ORE-native runtime (M11.3), not the kernel-side ore_rt.s.
if ckpt_valid SH1-task; then
    echo "SH1 task construction: CACHED"
    BLOB_SIZE=$(cat "$SCRATCH/blobsize.txt")
    TASK_RT="$SCRATCH/task_rt.s"
else
rm -f "$SCRATCH/blobs.s" "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"
RD_EMITTER=$(./tools/make_ramdisk.sh) || exit 1
if ! "$RD_EMITTER" machine/machine.conf > "$SCRATCH/blobs.s" 2> "$SCRATCH/rd.err"; then
    echo "boot_selfhost: ramdisk blob emission failed" >&2
    cat "$SCRATCH/rd.err" >&2
    exit 1
fi
TASK_RT=$(./tools/make_task_runtime.sh machine/machine.conf) || exit 1
# A resumed proof may have an empty build cache. Seal the runtime bytes
# consumed by both constructions alongside the other task inputs.
cp "$TASK_RT" "$SCRATCH/task_rt.s" || exit 1
TASK_RT="$SCRATCH/task_rt.s"
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/sh_t.txt" "$SCRATCH/sh_t.dat" \
    "$SCRATCH/compiler.ren.s" "$SCRATCH/blobs.s" "$TASK_RT"
if ! ./tools/build_task.sh machine/machine.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
    echo "boot_selfhost: task materialization failed" >&2
    exit 1
fi
BLOB_SIZE=$(sed -n 's/^ramdisk: blob size \([0-9]*\) bytes$/\1/p' "$SCRATCH/rd.err")
[ -n "$BLOB_SIZE" ] || { echo "boot_selfhost: ramdisk blob size missing" >&2; exit 1; }
echo "$BLOB_SIZE" > "$SCRATCH/blobsize.txt"
echo "sources blob size: $BLOB_SIZE bytes"
ckpt_ok SH1-task blobs.s task.s sh_t.txt sh_t.dat task.bin task.log blobsize.txt task_rt.s || exit 1
fi
if ckpt_valid SH2-kernel; then
    echo "SH2 kernel/final construction: CACHED"
    QEMU_CMD=$(cat "$SCRATCH/qemu_cmd.txt")
    export TASK_SYMS="$SCRATCH/task.log"
else
rm -f "$SCRATCH/kern_ore.s" "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log" "$SCRATCH/final.bin" "$SCRATCH/final.plan" "$SCRATCH/ref.s"
# The W^X guard split is derived by the ORE driver from this run's own task
# artifact; pass the syms path (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.log"
TASK_ENTRY=$(awk '$1=="symbol" && $2=="_ore_task" {print $4}' "$SCRATCH/task.log")
SRC_ADDR=$(awk '$1=="symbol" && $2=="_sources" {print $4}' "$SCRATCH/task.log")
ARGV_ADDR=$(awk '$1=="symbol" && $2=="_task_argv" {print $4}' "$SCRATCH/task.log")
[ -n "$TASK_ENTRY" ] || { echo "task symbols missing" >&2; exit 1; }
echo "task entry=$TASK_ENTRY sources=$SRC_ADDR argv=$ARGV_ADDR"


# ---- materialize the KERNEL image (no ramdisk: _rd_base is patched to the
# task-side sources blob). tools/build_kernel.sh is the single canonical
# materializer: it embeds the ORE-generated page tables and patches every
# machine-geometry slot (stack window, heap/identity bounds, ram_top) from
# machine/machine.conf — this script adds only the task wiring below. ----
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh machine/machine.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "boot_selfhost: kernel materialization failed" >&2
    exit 1
fi
# task wiring ONLY (every geometry fact was patched by the materializers);
# FZ-FS-001: _rd_size bounds every walker field against the blob size.
TASK_FLASH=$(sed -n 's/^task_flash_offset=//p' "$SCRATCH/kern.bin.layout")
KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")
if ! ./tools/mkimage_final.sh machine/machine.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.log" "$BLOB_SIZE" \
        "$SCRATCH/final.bin" "$SCRATCH/final.plan"; then
    echo "boot_selfhost: final image construction failed" >&2
    exit 1
fi

# ---- the reference: the seed's own output for the same self-compile ----
if ! ./tools/ore.sh stdlib/obec-ir.ore "$SCRATCH/ref.s" 2> "$SCRATCH/ref.err"; then
    echo "boot_selfhost: reference compile failed" >&2
    exit 1
fi
echo "$QEMU_CMD" > "$SCRATCH/qemu_cmd.txt"
ckpt_ok SH2-kernel kern_ore.s kern.s kern.bin kern.log final.bin final.plan ref.s qemu_cmd.txt || exit 1
fi

echo "booting the ORE compiler INSIDE ORE (EL0 task, timer-preempted)..."
echo "--- guest UART output (captured; A/B demo chatter suppressed) ---"
QEMU_BOUND="${ORE_QEMU_BOUND:-7200}"
if ckpt_valid SH3-firstboot && ckpt_valid SH4-provenance; then
    echo "SH3 first boot: CACHED"
else
rm -f "$SCRATCH/qemu.log" "$SCRATCH/guest.s"
DBGFLAGS=""
[ "${DEBUG:-0}" = "1" ] && DBGFLAGS="-d int -D $SCRATCH/qemu-int.log"
# Observability-only launch flags (default empty: guest behavior identical).
# ORE_QEMU_MON=unix-socket path adds a QEMU monitor (liveness sampling);
# ORE_QEMU_BOUND overrides the poll bound (default 7200 x 2s = 4h).
# QEMU server sockets fail if the path already exists; each launch owns it.
[ -n "${ORE_QEMU_MON:-}" ] && rm -f "${ORE_QEMU_MON}"
$QEMU_CMD $DBGFLAGS "$SCRATCH/final.bin" $MONFLAGS -nographic > "$SCRATCH/qemu.log" 2> "$SCRATCH/qemu-host.err" &
QPID=$!
# the compiler self-compile under TCG takes a while: poll until the captured
# output reaches the reference size. The compiler emits progressively, so an
# 8-second-stable quiescence detector false-fires during long silent compute
# phases; the authoritative gate is the byte comparison below, and waiting
# for the known reference size cannot mask a difference (a short/crashing
# guest never reaches it). Worst-case bound: 7200 x 2s = 4h, sized from the
# host workload (223s) x ~10 TCG factor (~37min) plus loaded-host/swap headroom
# (niced QEMU under memory pressure); a genuinely dead
# boot fails only by this bound. NOTE (2026-11-06): measured host 221s but
# the guest needs >4h (two runs, zero faults) -> effective TCG factor >65x;
# the 10x assumption is refuted. Long runs set ORE_QEMU_BOUND=14400 (8h).
BEST=0
RSZ_PRE=$(wc -c < "$SCRATCH/ref.s" | tr -d ' ')
for i in $(seq 1 "$QEMU_BOUND"); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ -f "$SCRATCH/qemu.log" ]; then
        SZ=$(wc -c < "$SCRATCH/qemu.log")
        if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
        if [ "$SZ" -ge "$RSZ_PRE" ]; then break; fi
        # FI: the allocator's terminal OOM line means the compile can never
        # finish. The task dies but the machine loop keeps idling, so without
        # this check the harness polls the full bound on a dead guest (a run
        # was lost this way: 4h of apparent activity after exhaustion).
        if grep -q "OOM: n=" "$SCRATCH/qemu.log" 2>/dev/null; then
            echo "SELFHOST-FAIL: guest allocator OOM (terminal failure)" >&2
            break
        fi
    fi
done
stop_selfhost_guest

# The ORE owner requires the entire reference first, validates only the
# known optional UART accounting trailer, and emits the actual guest prefix.
# Emulator stderr is kept separately; no host program removes assembly lines.
if ! "$BOOT_OWNER" transcript "$SCRATCH/qemu.log" "$SCRATCH/ref.s" > "$SCRATCH/guest.s"; then
    echo "SELFHOST-FAIL: first-boot assembly provenance; see $SCRATCH/qemu.log" >&2
    exit 1
fi
echo "SELFHOST-PROVENANCE: in-ORE compiler output == seed output (byte-identical)"
ckpt_ok SH3-firstboot qemu.log guest.s || exit 1
ckpt_ok SH4-provenance guest.s ref.s || exit 1
fi

# ---- rebuild + reboot proof ----
if ckpt_valid SH5-rebuild; then
    echo "SH5 rebuild: CACHED"
else
rm -f "$SCRATCH/rebuild.ren.s" "$SCRATCH/rebuild.s" "$SCRATCH/rebuild.bin" "$SCRATCH/rebuild.log"
sed 's/^_start:/_ore_task:/' "$SCRATCH/guest.s" > "$SCRATCH/rebuild.ren.s"
# the rebuilt task goes through the SAME materializer (identical mandatory
# bindings), so SHA equality with the original task image is meaningful
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/rebuild.s" "$SCRATCH/sh2_t.txt" "$SCRATCH/sh2_t.dat" \
    "$SCRATCH/rebuild.ren.s" "$SCRATCH/blobs.s" "$TASK_RT"
if ! ./tools/build_task.sh machine/machine.conf "$SCRATCH/rebuild.s" "$SCRATCH/rebuild.bin" "$SCRATCH/rebuild.log"; then
    echo "SELFHOST-FAIL: rebuild materialization failed" >&2
    exit 1
fi
if ! "$BOOT_OWNER" same-image "$SCRATCH/rebuild.bin" "$SCRATCH/task.bin"; then
    echo "SELFHOST-FAIL: rebuilt image differs from original" >&2
    exit 1
fi
echo "SELFHOST-FIXEDPOINT: rebuilt compiler image == original (byte identical)"
ckpt_ok SH5-rebuild rebuild.ren.s rebuild.s rebuild.bin rebuild.log || exit 1
fi
if ckpt_valid SH6-reboot-image; then
    echo "SH6 reboot image: CACHED"
else
rm -f "$SCRATCH/reboot.bin" "$SCRATCH/reboot.plan"
if ! ./tools/mkimage_final.sh machine/machine.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/rebuild.bin" "$SCRATCH/rebuild.log" "$BLOB_SIZE" \
        "$SCRATCH/reboot.bin" "$SCRATCH/reboot.plan"; then
    echo "SELFHOST-FAIL: reboot image construction failed" >&2
    exit 1
fi
ckpt_ok SH6-reboot-image rebuild.bin task.bin reboot.bin reboot.plan || exit 1
fi
echo "rebooting with the rebuilt compiler..."
if ckpt_valid SH7-reboot; then
    echo "SH7 reboot: CACHED"
else
rm -f "$SCRATCH/reboot.log" "$SCRATCH/reboot.s"
[ -n "${ORE_QEMU_MON:-}" ] && rm -f "${ORE_QEMU_MON}"
RSZ=$(wc -c < "$SCRATCH/ref.s" | tr -d ' ')
$QEMU_CMD "$SCRATCH/reboot.bin" $MONFLAGS -nographic > "$SCRATCH/reboot.log" 2> "$SCRATCH/reboot-host.err" &
QPID=$!
# FZ-BOOT-002: wait for the reference size exactly like the first phase —
# quiescence detectors false-fire during long silent compute phases. Same
# bound variable as the first phase (default 7200 x 2s = 4h; long runs use
# ORE_QEMU_BOUND=14400).
BEST=0
for i in $(seq 1 "$QEMU_BOUND"); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ -f "$SCRATCH/reboot.log" ]; then
        SZ=$(wc -c < "$SCRATCH/reboot.log")
        if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
        if [ "$SZ" -ge "$RSZ" ]; then break; fi
        # FI: same terminal-OOM detection as the first phase.
        if grep -q "OOM: n=" "$SCRATCH/reboot.log" 2>/dev/null; then
            echo "SELFHOST-FAIL: guest allocator OOM during reboot (terminal failure)" >&2
            break
        fi
    fi
done
stop_selfhost_guest
if ! "$BOOT_OWNER" transcript "$SCRATCH/reboot.log" "$SCRATCH/ref.s" > "$SCRATCH/reboot.s"; then
    echo "SELFHOST-FAIL: reboot assembly provenance; see $SCRATCH/reboot.log" >&2
    exit 1
fi
echo "SELFHOST-REBOOT: the rebuilt compiler boots and reproduces itself"
ckpt_ok SH7-reboot reboot.log reboot.s || exit 1
fi
{
    echo "SECOND SELF-HOSTING LOOP"
    echo "status = COMPLETE"
    echo "compiler.assembly(seed) = $(shasum -a 256 "$SCRATCH/ref.s" | awk '{print $1}')"
    echo "compiler.assembly(in-ORE) = $(shasum -a 256 "$SCRATCH/guest.s" | awk '{print $1}')"
    echo "task image fixed point = YES"
    echo "reboot reproduces = YES"
} > "$SCRATCH/evidence.txt"
ckpt_ok SH8-complete evidence.txt || exit 1
echo "===== SECOND SELF-HOSTING LOOP COMPLETE ====="
