#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# mkimage_final.sh — ORE-owned final-image materialization for boot paths
# (M10.5B/C).
#
# Constructs the bootable final image from an already-materialized kernel
# image and task image:
#
#     [kernel][explicit zero pad to plan.loader.task_src][task_size:8][task]
#
# All layout/placement/padding/container and task-wiring decisions are made
# by stdlib/image.ore (consuming the ORE machine plan + the ORE symbol tables)
# and lowered to an IMAGEPLAN stream; tools/ore_mkimage.py executes it
# mechanically. This script performs no offset, padding, or container
# arithmetic of its own.
#
# Usage:
#   tools/mkimage_final.sh <conf> <plan.txt> <kern.bin> <kern.syms> \
#       <task.bin> <task.syms> <blob_size> <out.bin> <out.plan>
#
# <blob_size> is the ramdisk blob byte count (0 when the task carries none).
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${1:?usage: mkimage_final.sh <conf> <plan.txt> <kern.bin> <kern.syms> <task.bin> <task.syms> <blob_size> <out.bin> <out.plan>}"
PLAN="${2:?}"
KERN="${3:?}"
KERN_SYMS="${4:?}"
TASK="${5:?}"
TASK_SYMS="${6:?}"
BLOB_SIZE="${7:?}"
OUT="${8:?}"
OUT_PLAN="${9:?}"

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-mkf.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

IMG_EMITTER=$(./tools/make_image.sh) || exit 1
KERN_SIZE=$(wc -c < "$KERN" | tr -d ' ')
TASK_SIZE=$(wc -c < "$TASK" | tr -d ' ')

if ! "$IMG_EMITTER" final "$PLAN" "$KERN_SYMS" "$TASK_SYMS" \
        "$KERN_SIZE" "$TASK_SIZE" "$BLOB_SIZE" \
        > "$OUT_PLAN" 2> "$SCRATCH/img.err"; then
    echo "mkimage_final: image-plan emission failed ($CONF)" >&2
    cat "$SCRATCH/img.err" >&2
    exit 1
fi
if ! python3 tools/ore_mkimage.py "$OUT_PLAN" \
        --artifact image.kern.bin="$KERN" \
        --artifact artifact.task.bin="$TASK" \
        --image final.bin="$OUT" > "$SCRATCH/mkimg.log" 2>&1; then
    echo "mkimage_final: final image materialization failed ($CONF)" >&2
    cat "$SCRATCH/mkimg.log" >&2
    exit 1
fi