#!/bin/bash
# Differential test: ore's constant-division strength reduction vs C semantics.
# Covers every divisor in a range plus edge dividends. Scratch files are
# removed on exit.
set -e
cd "$(dirname "$0")/../.."
ORE=./target/release/ore
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-sweep.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT
$ORE bench/divmod/divmod_gen.ore -o "$SCRATCH/dm.s" --run > "$SCRATCH/ore.out"
clang -O0 -o "$SCRATCH/dm" bench/divmod/divmod_gen.c
"$SCRATCH/dm" > "$SCRATCH/c.out"
if diff -q "$SCRATCH/ore.out" "$SCRATCH/c.out" > /dev/null; then
    echo "DIVMOD SWEEP MATCHES C ($(wc -l < "$SCRATCH/ore.out") results)"
else
    echo "MISMATCH:"
    diff "$SCRATCH/ore.out" "$SCRATCH/c.out" | head -10
    exit 1
fi
