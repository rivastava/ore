#!/bin/bash
# self_typecheck.sh — permanent gate: the ORE-written frontend (front.ore)
# must typecheck its own source. Run from ore/ (or any subdirectory).
set -u
cd "$(dirname "$0")/.."
ORE=./target/release/ore
SDKS=$(xcrun --sdk macosx --show-sdk-path) || { echo "no SDK"; exit 1; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-selftype.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

"$ORE" stdlib/orec.ore -o "$SCRATCH/orec.s" 2>/dev/null || { echo "FAIL: compile orec.ore"; exit 1; }
as -arch arm64 -o "$SCRATCH/orec.o" "$SCRATCH/orec.s" 2>/dev/null || { echo "FAIL: as"; exit 1; }
ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/orec.bin" \
   "$SCRATCH/orec.o" -lSystem -syslibroot "$SDKS" 2>/dev/null || { echo "FAIL: ld"; exit 1; }

if "$SCRATCH/orec.bin" stdlib/front.ore 2>/dev/null; then
    echo "SELF-TYPECHECK PASS: front.ore typechecks under the ORE frontend"
else
    echo "SELF-TYPECHECK FAIL"
    exit 1
fi

# the full driver (with #include expansion) must also typecheck itself
if (cd stdlib && "$SCRATCH/orec.bin" orec.ore 2>/dev/null); then
    echo "SELF-TYPECHECK PASS: orec.ore driver (with #include) typechecks itself"
    exit 0
else
    echo "SELF-TYPECHECK FAIL: orec.ore driver"
    exit 1
fi
