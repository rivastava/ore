#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# asm_ore.sh — the production assembler invocation (M10).
#
# CLI-contract identical to the oracle tools/ore_asm.py:
#
#   tools/asm_ore.sh <in.s> <out.bin> [base_addr] [--symbols]
#
# Runs the ORE assembler binary (stdlib/assembler.ore, built/cached by
# tools/make_assembler.sh), pipes its OREBIN/ORESYM record stream through the
# mechanical packer tools/orebin.py, and prints the same stdout contract as
# the oracle ("assembled N bytes, base=0x..." + sorted `symbol x = 0x...`).
#
# This wrapper holds NO semantic authority: no encodings, no symbol
# resolution, no layout decision. The assembler decides; orebin.py writes.
# tools/ore_asm.py is never consulted in production — it is a differential
# oracle only (tests/asm_diff.py, tests/asm_ore_diff.sh).
set -u
cd "$(dirname "$0")/.." || exit 1

ASM_BIN=$(./tools/make_assembler.sh) || exit 1
ORE_BIN=tools/orebin.py

IN="${1:?usage: asm_ore.sh <in.s> <out.bin> [base_addr] [--symbols]}"
OUT="${2:?}"
BASE="${3:-0x40000000}"
SYMS=0
for a in "$@"; do [ "$a" = "--symbols" ] && SYMS=1; done

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/asm-ore.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! "$ASM_BIN" "$IN" "$BASE" > "$SCRATCH/records" 2> "$SCRATCH/asm.err"; then
    cat "$SCRATCH/asm.err" >&2
    exit 1
fi
if ! python3 "$ORE_BIN" "$SCRATCH/records" "$OUT" --syms "$SCRATCH/out.syms" 2> "$SCRATCH/bin.err"; then
    cat "$SCRATCH/bin.err" >&2
    exit 1
fi
echo "assembled $(wc -c < "$OUT" | tr -d ' ') bytes, base=$BASE"
if [ "$SYMS" -eq 1 ]; then
    cat "$SCRATCH/out.syms"
fi