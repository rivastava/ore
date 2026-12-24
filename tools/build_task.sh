#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# build_task.sh — the single canonical TASK-image materializer (M10.0).
#
# Assembles an EL0 task image (any concatenation of task code + generated
# blobs + the freestanding runtime) at the declared task_base and patches
# the task-side MANDATORY GENERATED BINDINGS from the machine plan:
#
#   _uart_base    <- plan.device.uart_base  (the runtime's UART access)
#   _heap_cursor  <- plan.task.heap_base    (bump-heap start)
#   _heap_end     <- plan.task.heap_end     (bump-heap bound)
#   _heap_base    <- plan.task.heap_base    (heap window floor: free_raw's
#                    range validation and R1 provenance resolve against it)
#
# The runtime's assembled defaults are the FREESTANDING contract (paths
# outside the machine model rely on them); under the machine model they must
# be overwritten by the ImagePlan, so this materializer verifies each of the
# three slots equals its EXACT plan value and refuses to emit any image that
# disagrees — a leftover nonzero default fails the build. No stale assembly
# default may silently satisfy the machine-mode build.
# The kernel geometry has the same rule (tools/build_kernel.sh).
#
# Usage:
#   tools/build_task.sh <conf> <task.s> <out.bin> <out.syms>
#
# <out.syms> receives the task symbol table (the ORE image layer derives the
# task-side binding offsets from it; see stdlib/image.ore).
# <out.bin>.layout receives task_base + the plan's QEMU command.
#
# Deterministic: same conf + same task.s -> byte-identical out.bin.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${1:?usage: build_task.sh <conf> <task.s> <out.bin> <out.syms>}"
TASK_SRC="${2:?}"
OUT_BIN="${3:?}"
OUT_SYMS="${4:?}"

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-bt.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

DRIVER=$(./tools/make_machine_driver.sh) || exit 1

# ---- 1. validate the description, then load the ORE-derived model + plan ----
if ! "$DRIVER" "$CONF" validate >&2; then
    echo "build_task: invalid machine description ($CONF)" >&2
    exit 1
fi
eval "$("$DRIVER" "$CONF" dump)"
: "${memory_task_base:?}" "${device_uart_base:?}" "${memory_heap_base:?}" \
  "${memory_heap_end:?}"
"$DRIVER" "$CONF" plan > "$SCRATCH/plan.txt" || exit 1
plan_val() { awk -F'=' -v k="$1" '$1==k {print $2}' "$SCRATCH/plan.txt"; }

# ---- 2. assemble the task image at task_base ----
# The ORE assembler (stdlib/assembler.ore) is the production encoder. The
# assembled image is the raw task core; the mandatory task-side bindings are
# applied by the ORE image layer (stdlib/image.ore + tools/ore_mkimage.py),
# never by shell/python patch arithmetic.
# The assembler resolves the current-location symbol against the actual PC.
if ! ./tools/asm_ore.sh "$TASK_SRC" "$SCRATCH/core.bin" "$memory_task_base" --symbols > "$OUT_SYMS"; then
    echo "build_task: task assembly failed" >&2
    exit 1
fi
TASK_SIZE=$(wc -c < "$SCRATCH/core.bin" | tr -d ' ')

# ---- 3. ORE image layer: bind task slots from the plan ----
# image.ore decides the offsets (via the ORE symbol table, symbol - task_base)
# and lowers every value to bytes; ore_mkimage.py just writes them.
IMG_EMITTER=$(./tools/make_image.sh) || exit 1
if ! "$IMG_EMITTER" task "$SCRATCH/plan.txt" "$OUT_SYMS" "$TASK_SIZE" \
        > "$SCRATCH/task.plan" 2> "$SCRATCH/img.err"; then
    echo "build_task: image-plan emission failed" >&2
    cat "$SCRATCH/img.err" >&2
    exit 1
fi
if ! python3 tools/ore_mkimage.py "$SCRATCH/task.plan" \
        --artifact artifact.taskcore="$SCRATCH/core.bin" \
        --image task.bin="$OUT_BIN" > "$SCRATCH/mkimg.log" 2>&1; then
    echo "build_task: task image materialization failed" >&2
    cat "$SCRATCH/mkimg.log" >&2
    exit 1
fi

# ---- 4. mandatory-binding verification (a wrong slot never reaches a boot) ----
# Every task-side slot must equal its exact ORE-plan value. The runtime's
# assembled defaults are the FREESTANDING contract (nonzero); under the
# machine model they must be overwritten by the ImagePlan, so a leftover
# default — even a nonzero one that merely disagrees with the plan — is a
# hard error. No stale assembly default can satisfy the machine-mode build.
EXPECT_UART=$(plan_val plan.device.uart_base)
EXPECT_HCUR=$(plan_val plan.task.heap_base)
EXPECT_HEND=$(plan_val plan.task.heap_end)
EXPECT_HBASE=$(plan_val plan.task.heap_base)
[ -n "$EXPECT_UART" ] && [ -n "$EXPECT_HCUR" ] && [ -n "$EXPECT_HEND" ] && [ -n "$EXPECT_HBASE" ] || {
    echo "build_task: plan missing task/heap/uart values" >&2; exit 1; }
python3 - "$OUT_BIN" "$OUT_SYMS" "$memory_task_base" \
        "$EXPECT_UART" "$EXPECT_HCUR" "$EXPECT_HEND" "$EXPECT_HBASE" <<'PYEOF'
import sys
img = open(sys.argv[1], "rb").read()
base = int(sys.argv[3], 0)
syms = {}
for line in open(sys.argv[2]):
    p = line.split()
    if len(p) == 4 and p[0] == "symbol":
        syms[p[1]] = int(p[3], 16)
expect = {"_uart_base": int(sys.argv[4], 0),
          "_heap_cursor": int(sys.argv[5], 0),
          "_heap_end": int(sys.argv[6], 0),
          "_heap_base": int(sys.argv[7], 0)}
bad = []
for s, want in expect.items():
    off = syms[s] - base
    v = int.from_bytes(img[off:off+8], "little")
    if v != want:
        bad.append("%s (got 0x%x, plan wants 0x%x)" % (s, v, want))
if bad:
    print("build_task: mandatory generated bindings wrong: " + "; ".join(bad), file=sys.stderr)
    sys.exit(1)
PYEOF
[ $? -eq 0 ] || exit 1

# ---- 5. layout facts for consumers ----
{
    echo "task_base=$memory_task_base"
    echo "uart_base=$(plan_val plan.device.uart_base)"
    echo "heap_base=$(plan_val plan.task.heap_base)"
    echo "heap_end=$(plan_val plan.task.heap_end)"
    echo "qemu_cmd=$(plan_val plan.qemu.cmd)"
} > "$OUT_BIN.layout"

printf 'build_task: %s -> %s (%d bytes, heap+uart bound to the plan)\n' \
    "$CONF" "$OUT_BIN" "$(wc -c < "$OUT_BIN" | tr -d ' ')" >&2
