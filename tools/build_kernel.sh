#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# build_kernel.sh — the single canonical kernel-image materializer (M9).
#
# Assembles a bootable kernel image from a declared machine description:
#
#   ORE plan (machine.ore: validate + dump + plan + pagetables)
#       -> kernel core assembled at memory.kernel_base
#       -> ORE-generated page tables assembled at memory.pt_base
#       -> tables embedded in the image at plan.pt.embed_offset
#       -> every machine-geometry slot patched from the same plan
#       -> mandatory-binding verification (a still-poison slot fails the build)
#
# build_machine.sh consumes this script for the whole-machine construction;
# the kernel-carrying boot scripts consume it directly. There is exactly one
# kernel materialization path — no script may assemble or patch a kernel
# image any other way.
#
# The caller owns ONLY the task wiring (_task_entry/_task_argc/
# _task_argv_ptr/_task_ab/_rd_base/_rd_size): symbol offsets are unchanged
# by the embedding, so the caller patches those on the produced image using
# the emitted symbol table.
#
# Usage:
#   tools/build_kernel.sh <conf> <kern.s> <out.bin> <out.syms> [--kernel-only | --no-tables] [--sync]
#
# <kern.s> is the pre-concatenated kernel source (loader + kernel.s
# [+ per-boot ramdisk insert] + runtime). Outputs, alongside <out.bin>:
# <out.syms> gets the core symbol table (for the caller's task-wiring
# patches); <out.bin>.pt.bin is the table artifact; <out.bin>.layout holds
# the plan-derived layout facts (task_flash_offset, pt_embed_offset,
# kernel_image_limit) consumers must use instead of private constants.
#
# --no-tables leaves the table region zero-filled: the image is structurally
# identical but CANNOT boot (the MMU installer would enable translation on
# empty tables). It exists only for the machine_negative.sh missing-tables
# proof; never use it for a real boot.
# --sync explicitly syncs a stale memory.exec_page_count literal to the
# derived KEP (manual step). Without --sync, a stale literal is a hard FAIL
# (single-source exec boundary must FAIL not silent auto-patch).
#
# Deterministic: same conf + same kern.s -> byte-identical out.bin.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${1:?usage: build_kernel.sh <conf> <kern.s> <out.bin> <out.syms> [--kernel-only | --no-tables] [--sync]}"
KERN_SRC="${2:?}"
OUT_BIN="${3:?}"
OUT_SYMS="${4:?}"
NO_TABLES=0
SYNC=0
KERNEL_ONLY=0
for flag in "${@:5}"; do
    case "$flag" in
        --no-tables) NO_TABLES=1;;
        --kernel-only) KERNEL_ONLY=1;;
        --sync) SYNC=1;;
        *) echo "build_kernel: unknown flag $flag" >&2; exit 1;;
    esac
done
if [ "$KERNEL_ONLY" -eq 1 ] && { [ -n "${TASK_SYMS:-}" ] || [ "$NO_TABLES" -eq 1 ]; }; then
    echo "build_kernel: --kernel-only conflicts with TASK_SYMS or --no-tables" >&2
    exit 1
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-bk.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

DRIVER=$(./tools/make_machine_driver.sh) || exit 1

# ---- 1. validate the description, then load the ORE-derived model + plan ----
if ! "$DRIVER" "$CONF" validate >&2; then
    echo "build_kernel: invalid machine description ($CONF)" >&2
    exit 1
fi
eval "$("$DRIVER" "$CONF" dump)"
: "${memory_kernel_base:?}" "${memory_pt_base:?}" "${memory_stack_top:?}" \
  "${memory_stack_floor:?}" "${memory_heap_end:?}" "${memory_ram_top:?}" \
  "${device_uart_base:?}" "${image_kernel_max:?}"
"$DRIVER" "$CONF" plan > "$SCRATCH/plan.txt" || exit 1
plan_val() { awk -F'=' -v k="$1" '$1==k {print $2}' "$SCRATCH/plan.txt"; }
# Layout facts come from the plan — the shell performs no layout arithmetic.
PT_EMBED_OFF=$(plan_val plan.pt.embed_offset)
PT_SIZE_DECL=$(plan_val plan.pt.size)
TASK_FLASH_OFF=$(plan_val plan.loader.task_src)
[ -n "$PT_EMBED_OFF" ] && [ -n "$PT_SIZE_DECL" ] && [ -n "$TASK_FLASH_OFF" ] || {
    echo "build_kernel: plan missing pt/loader layout facts" >&2; exit 1; }

# ---- 2. assemble the kernel core at kernel_base ----
# The ORE assembler (stdlib/assembler.ore) is the production encoder.
if ! ./tools/asm_ore.sh "$KERN_SRC" "$SCRATCH/core.bin" "$memory_kernel_base" --symbols > "$OUT_SYMS"; then
    echo "build_kernel: kernel assembly failed" >&2
    exit 1
fi
if [ -n "${KEEP_CORE:-}" ]; then
    cp "$SCRATCH/core.bin" "$KEEP_CORE/core.bin"
    cp "$OUT_SYMS" "$KEEP_CORE/kern.syms"
    cp "$SCRATCH/pt.s" "$KEEP_CORE/pt.s" 2>/dev/null || true
fi

# ---- 3. the ORE-generated page tables ----
# TASK/task split and KERNEL text/data split are DERIVED BY ORE from the
# built artifacts' symbol tables (stdlib/machine.ore derive_exec_pages):
# the task W^X split from ore_data_zone, the kernel split from
# _current/_vectors. No shell arithmetic decides these boundaries; the conf
# memory.exec_page_count literal is a receipt the driver cross-checks
# (stale literal = hard FAIL). Only an explicit --sync may refresh the
# literal, and only with the ORE-derived value. TASK_SYMS (task .syms path)
# arrives from the caller alongside the kernel sources.
if [ "$NO_TABLES" -eq 0 ]; then
    # Absence of TASK_SYMS alone is an error. The caller must explicitly
    # select a kernel whose only tasks are built into its own text.
    if [ "$KERNEL_ONLY" -eq 1 ]; then
        EP_MODE=exec-pages-kernel
        PT_MODE=pagetables-kernel
        ARTIFACTS=("$OUT_SYMS")
    else
        if [ -z "${TASK_SYMS:-}" ]; then
            echo "build_kernel: TASK_SYMS not set (task .syms required for pagetables)" >&2
            exit 1
        fi
        if [ ! -f "$TASK_SYMS" ]; then
            echo "build_kernel: task syms $TASK_SYMS missing" >&2
            exit 1
        fi
        EP_MODE=exec-pages
        PT_MODE=pagetables
        ARTIFACTS=("$TASK_SYMS" "$OUT_SYMS")
    fi
    EP_OUT=$("$DRIVER" "$CONF" "$EP_MODE" "${ARTIFACTS[@]}") || {
        echo "build_kernel: exec-page derivation failed" >&2
        exit 1
    }
    KERNEL_EXEC_PAGES=$(expr "$EP_OUT" : '.*KERNEL_EXEC_PAGES=\([0-9][0-9]*\)')
    [ -n "$KERNEL_EXEC_PAGES" ] || { echo "build_kernel: exec-pages query malformed" >&2; exit 1; }
    # Derive kernel exec pages from _current (first data after text). The
    # symbol is the canonical text/data boundary: pages [0,KERNEL_EXEC_PAGES)
    # are RO+X, page KERNEL_EXEC_PAGES is first XN. This makes the boundary
    # mechanically owned by the image, not by machine.conf's literal.
    # (Computation moved to the ORE driver above; this comment records the
    # invariant for the reader of the --sync path below.)
    # Cross-check against the conf's literal: stale literal is a hard FAIL,
    # never a silent auto-patch (single-source exec boundary). Only --sync
    # may patch the literal explicitly, and only with the ORE-derived value.
    CONF_EXEC=$(grep -E '^[[:space:]]*memory.exec_page_count' "$CONF" | grep -v '^[[:space:]]*#' | head -1 | awk '{print $3}' | tr -d '\r')
    if [ -n "$CONF_EXEC" ]; then CONF_EXEC=$(printf '%d' "$CONF_EXEC" 2>/dev/null || echo ""); fi
    if [ -n "$CONF_EXEC" ] && [ "$CONF_EXEC" != "$KERNEL_EXEC_PAGES" ]; then
        if [ "$SYNC" -eq 1 ]; then
            echo "build_kernel: derived KERNEL_EXEC_PAGES $KERNEL_EXEC_PAGES != conf exec_page_count $CONF_EXEC — syncing $CONF (--sync)" >&2
            python3 - "$CONF" "$KERNEL_EXEC_PAGES" <<'PY'
import pathlib, re, sys
conf_path=pathlib.Path(sys.argv[1])
kep=sys.argv[2]
txt=conf_path.read_text()
new_txt=re.sub(r'(memory\.exec_page_count\s*=\s*)(\d+)(\s)', r'\g<1>'+kep+r'\3', txt, count=1)
if new_txt != txt:
    conf_path.write_text(new_txt)
    print(f"build_kernel: synced {conf_path} exec_page_count->{kep} (--sync)", file=sys.stderr)
PY
            OTHER=""
            if echo "$CONF" | grep -q "machine-demo.conf"; then
                OTHER="machine/machine.conf"
            elif echo "$CONF" | grep -q "machine.conf"; then
                if [ -f "machine/machine-demo.conf" ]; then OTHER="machine/machine-demo.conf"; fi
            fi
            if [ -n "$OTHER" ] && [ -f "$OTHER" ]; then
                python3 - "$OTHER" "$KERNEL_EXEC_PAGES" <<'PY'
import pathlib, re, sys
conf_path=pathlib.Path(sys.argv[1])
kep=sys.argv[2]
txt=conf_path.read_text()
new_txt=re.sub(r'(memory\.exec_page_count\s*=\s*)(\d+)(\s)', r'\g<1>'+kep+r'\3', txt, count=1)
if new_txt != txt:
    conf_path.write_text(new_txt)
    print(f"build_kernel: synced {conf_path} exec_page_count ->{kep} (--sync, peer)", file=sys.stderr)
PY
            fi
        else
            echo "build_kernel: derived KERNEL_EXEC_PAGES $KERNEL_EXEC_PAGES != conf exec_page_count $CONF_EXEC — validation FAIL" >&2
            echo "build_kernel: stale exec_page_count; derived floor(_current - kernel_base)/4K = $KERNEL_EXEC_PAGES, conf has $CONF_EXEC" >&2
            echo "build_kernel: refusing to auto-patch $CONF; fix the literal manually or re-run with --sync to sync to $KERNEL_EXEC_PAGES" >&2
            exit 1
        fi
    fi
    if ! "$DRIVER" "$CONF" "$PT_MODE" "${ARTIFACTS[@]}" > "$SCRATCH/pt.s" 2> "$SCRATCH/pt.err"; then
        echo "build_kernel: page-table generation failed" >&2
        cat "$SCRATCH/pt.err" >&2
        exit 1
    fi
    if ! ./tools/asm_ore.sh "$SCRATCH/pt.s" "$SCRATCH/pt.bin" "$memory_pt_base" --symbols > "$SCRATCH/pt.log"; then
        echo "build_kernel: page-table assembly failed" >&2
        exit 1
    fi
    PT_SIZE=$(wc -c < "$SCRATCH/pt.bin" | tr -d ' ')
    if [ "$((PT_SIZE))" != "$((PT_SIZE_DECL))" ]; then
        printf 'build_kernel: generated page-table blob %s bytes != declared pt_size %s\n' \
            "$PT_SIZE" "$PT_SIZE_DECL" >&2
        exit 1
    fi
else
    python3 - "$SCRATCH/pt.bin" "$PT_SIZE_DECL" <<'PYEOF'
import sys
open(sys.argv[1], "wb").write(b"\x00" * int(sys.argv[2], 0))
PYEOF
    PT_SIZE="$PT_SIZE_DECL"
fi
cp "$SCRATCH/pt.bin" "$OUT_BIN.pt.bin"

# ---- 4. ORE image layer: kernel image construction ----
# image.ore decides the layout (core at 0, explicit zero pad to the page-table
# embed offset, pt at the embed offset, and every geometry slot offset+value
# lowered to bytes from the ORE symbol table and plan). ore_mkimage.py only
# writes the emitted construction stream mechanically.
IMG_EMITTER=$(./tools/make_image.sh) || exit 1
if ! "$IMG_EMITTER" kern "$SCRATCH/plan.txt" "$OUT_SYMS" \
        "$(wc -c < "$SCRATCH/core.bin" | tr -d ' ')" "$PT_SIZE" \
        > "$SCRATCH/kern.plan" 2> "$SCRATCH/img.err"; then
    echo "build_kernel: image-plan emission failed" >&2
    cat "$SCRATCH/img.err" >&2
    exit 1
fi
if ! python3 tools/ore_mkimage.py "$SCRATCH/kern.plan" \
        --artifact artifact.core="$SCRATCH/core.bin" \
        --artifact artifact.pt="$SCRATCH/pt.bin" \
        --image kern.bin="$OUT_BIN" > "$SCRATCH/mkimg.log" 2>&1; then
    echo "build_kernel: kernel image materialization failed" >&2
    cat "$SCRATCH/mkimg.log" >&2
    exit 1
fi
KERN_SIZE=$(wc -c < "$OUT_BIN" | tr -d ' ')
# Exact fit is fine (the loader copies [0,kernel_max)); only overflow fails.
if [ "$KERN_SIZE" -gt "$image_kernel_max" ]; then
    echo "build_kernel: kernel image %d bytes > kernel_max %d" "$KERN_SIZE" "$image_kernel_max" >&2
    exit 1
fi

# ---- 5. (geometry slots are decided by the ORE image layer above) ----

# ---- 6. mandatory-binding verification ----
# Every geometry slot is a MANDATORY GENERATED BINDING: the assembly sources
# carry zero (poison) defaults, so an image reaching this check with any slot
# still zero means the ORE image layer silently skipped it — refuse to emit.
python3 - "$OUT_BIN" "$OUT_SYMS" "$memory_kernel_base" <<'PYEOF'
import sys
img = open(sys.argv[1], "rb").read()
base = int(sys.argv[3], 0)
syms = {}
for line in open(sys.argv[2]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
MANDATORY = ("_ld_kernel_base", "_ld_kernel_max", "_ld_task_src", "_ld_task_base",
             "_task_stack_top", "_task_stack_floor",
             "_task_stack_top0", "_task_stack_floor0",
             "_task_stack_top1", "_task_stack_floor1",
             "_heap_end", "_ram_top",
             "_early_stack", "_kstack0", "_kstack1", "_kstack2",
             "_uart_base", "_gic_dist_base", "_gic_cpu_base",
             "_kalloc_start", "_kalloc_end",
             "_dyn_pool_base", "_dyn_pool_end",
             "_task_img_base", "_task_img_end",
             "_pt_ttbr0", "_pt_l0_0", "_pt_l0_1", "_pt_l0_2",
             "_pt_mair", "_pt_tcr", "_pt_sctlr")
bad = []
for s in MANDATORY:
    if s not in syms:
        bad.append(s + " (missing symbol)")
        continue
    off = syms[s] - base
    v = int.from_bytes(img[off:off+8], "little")
    if v == 0:
        bad.append(s + " (still poison)")
if bad:
    print("build_kernel: mandatory generated bindings not patched: " + ", ".join(bad), file=sys.stderr)
    sys.exit(1)
PYEOF
[ $? -eq 0 ] || exit 1
# ---- 7. emit the plan-derived layout facts for consumers ----
cp "$SCRATCH/plan.txt" "$OUT_BIN.plan"
{
    echo "task_flash_offset=$TASK_FLASH_OFF"
    echo "pt_embed_offset=$PT_EMBED_OFF"
    echo "kernel_image_limit=$image_kernel_max"
    echo "kernel_base=$memory_kernel_base"
    echo "pt_base=$(plan_val plan.pt.base)"
    echo "pt_size=$PT_SIZE_DECL"
    echo "uart_base=$(plan_val plan.device.uart_base)"
    echo "qemu_cmd=$(plan_val plan.qemu.cmd)"
} > "$OUT_BIN.layout"

printf 'build_kernel: %s -> %s (image %s bytes, tables %s bytes @ +0x%s)\n' \
    "$CONF" "$OUT_BIN" "$KERN_SIZE" "$PT_SIZE" "${PT_EMBED_OFF#0x}" >&2
