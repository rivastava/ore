#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# machine_loop.sh — the third self-hosting / machine-construction loop.
#
# Proof:
#     DECLARED MACHINE D (machine/machine.conf)
#       -> seed/obecir (committed seed compiler)
#       -> C1: the rebuilt ORE compiler (obec-ir.ore, reg backend)
#       -> M1: complete machine image constructed from D via build_machine.sh
#       -> boot M1 under QEMU
#       -> compiler inside M1 reads its declared sources from the ramdisk and
#          recompiles itself -> guest.s
#       -> guest.s must equal the seed's own output byte-for-byte
#       -> M2: the same declared machine reconstructed with the IN-MACHINE
#          rebuild (guest.s) as the compiler task
#       -> construction provenance agrees (deterministic manifest)
#       -> M1 == M2 for all machine artifacts
#       -> M2 boots and reproduces
#
# A deterministic-construction gate runs first: two independent
# constructions of the SAME declared machine must produce byte-identical
# images, so a false positive image-equality cannot be hidden by a flaky
# capture path — byte identity holds before any boots happen.
#
# Usage: tools/machine_loop.sh <workdir>
#   workdir defaults to build/machine-loop (must be an empty/new path).
set -u
cd "$(dirname "$0")/.." || exit 1

CONF=machine/machine.conf
WORK="${1:-build/machine-loop}"
mkdir -p "$WORK"

# ---- reference (seed output for the same self-compile) ----
./tools/ore.sh stdlib/obec-ir.ore "$WORK/ref.s" 2>/dev/null \
    || { echo "LOOP-FAIL: reference compile failed" >&2; exit 1; }

# ---- determinism gate — two independent identical constructions ----
echo "=== deterministic-construction gate ==="
rm -rf "$WORK/det1" "$WORK/det2"
tools/build_machine.sh "$WORK/det1" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: determinism run 1" >&2; exit 1; }
tools/build_machine.sh "$WORK/det2" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: determinism run 2" >&2; exit 1; }
if cmp -s "$WORK/det1/final.bin" "$WORK/det2/final.bin" \
   && cmp -s "$WORK/det1/task.bin" "$WORK/det2/task.bin" \
   && cmp -s "$WORK/det1/kern.bin" "$WORK/det2/kern.bin" \
   && cmp -s "$WORK/det1/construction.manifest" "$WORK/det2/construction.manifest"; then
    echo "DETERMINISM-OK: two independent constructions of D are byte-identical"
else
    echo "LOOP-FAIL: nondeterministic construction" >&2
    exit 1
fi

# ---- M1: construct the declared machine with compiler task from the seed ----
echo "=== M1 construction ==="
rm -rf "$WORK/M1"
tools/build_machine.sh "$WORK/M1" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: M1 construction" >&2; exit 1; }

# ---- boot M1; capture the in-machine self-recompile ----
echo "=== M1 boot (in-machine rebuild) ==="
S=$(mktemp -d "${TMPDIR:-/tmp}/ore-loop.XXXXXX") || exit 1
trap 'rm -rf "$S"' EXIT
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 3G \
    -bios "$WORK/M1/final.bin" -nographic > "$S/m1.log" 2>&1 &
QPID=$!
BEST=0; STABLE=0
for i in $(seq 1 90); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    SZ=$(wc -c < "$S/m1.log" 2>/dev/null || echo 0)
    if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
    if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 1000 ]; then
        STABLE=$((STABLE+1)); [ "$STABLE" -ge 4 ] && break
    else
        STABLE=0
    fi
done
kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null
sed '/qemu-system-aarch64: terminating/d' "$S/m1.log" > "$S/guest.s"
GSZ=$(wc -c < "$S/guest.s" | tr -d ' ')
if [ "$GSZ" -lt 1000 ]; then
    echo "LOOP-FAIL: M1 capture too small ($GSZ bytes)" >&2
    head -c 400 "$S/m1.log"; exit 1
fi
cp "$S/guest.s" "$WORK/guest.s"
if cmp -s "$S/guest.s" "$WORK/ref.s"; then
    echo "M1-PROVENANCE: in-machine rebuild == seed output (byte-identical, $GSZ bytes)"
else
    echo "LOOP-FAIL: M1 in-machine output differs from the seed reference" >&2
    exit 1
fi

# ---- M2: reconstruct the declared machine with the in-machine rebuild ----
echo "=== M2 construction (in-machine rebuild as the compiler task) ==="
rm -rf "$WORK/M2"
tools/build_machine.sh "$WORK/M2" --compiler-s "$WORK/guest.s" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: M2 construction" >&2; exit 1; }

# ---- M1 == M2 (all machine artifacts) ----
if cmp -s "$WORK/M1/final.bin" "$WORK/M2/final.bin" \
   && cmp -s "$WORK/M1/task.bin" "$WORK/M2/task.bin" \
   && cmp -s "$WORK/M1/kern.bin" "$WORK/M2/kern.bin"; then
    echo "M1==M2: machine reconstructed from the in-machine rebuild byte-identically"
else
    echo "LOOP-FAIL: M1 != M2" >&2; exit 1
fi
if cmp -s "$WORK/M1/construction.manifest" "$WORK/M2/construction.manifest"; then
    echo "M1==M2: construction manifest (provenance) identical"
else
    echo "LOOP-FAIL: provenance differs between M1 and M2" >&2; exit 1
fi

# The M2 task image is built from guest.s (the in-machine rebuild). Because
# the in-machine rebuild must equal the seed output byte-for-byte, M2's
# artifacts should equal M1's; if the capture were ever truncated or filtered
# to mask a difference, guest.s would not be byte-identical to ref.s and this
# comparison would already have failed above. The manifest records both the
# seed-derived and the in-machine compiler assembly hashes, so M1 == M2 is
# an artifact-level fixed point, not a length or prefix match.

# ---- boot M2; verify it reproduces too ----
echo "=== M2 boot ==="
qemu-system-aarch64 -machine virt -cpu cortex-a72 -m 3G \
    -bios "$WORK/M2/final.bin" -nographic > "$S/m2.log" 2>&1 &
QPID=$!
BEST=0; STABLE=0
for i in $(seq 1 90); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    SZ=$(wc -c < "$S/m2.log" 2>/dev/null || echo 0)
    if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
    if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 1000 ]; then
        STABLE=$((STABLE+1)); [ "$STABLE" -ge 4 ] && break
    else
        STABLE=0
    fi
done
kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null
sed '/qemu-system-aarch64: terminating/d' "$S/m2.log" > "$S/m2guest.s"
if cmp -s "$S/m2guest.s" "$WORK/ref.s"; then
    echo "M2-BOOT-PROVENANCE: M2 boots and reproduces the seed output"
else
    echo "LOOP-FAIL: M2 did not reproduce" >&2; exit 1
fi

# ---- final evidence record ----
{
    echo "THIRD SELF-HOSTING / MACHINE-CONSTRUCTION LOOP"
    echo "status = COMPLETE"
    echo "machine.description = $(shasum -a 256 "$CONF" | awk '{print $1}')"
    echo "compiler.source = stdlib/obec-ir.ore ($(shasum -a 256 stdlib/obec-ir.ore | awk '{print $1}'))"
    echo "seed = seed/obecir ($(shasum -a 256 seed/obecir | awk '{print $1}'))"
    echo "compiler.assembly(M1) = $(shasum -a 256 "$WORK/M1/compiler.s" | awk '{print $1}')"
    echo "compiler.assembly(M2, in-machine) = $(shasum -a 256 "$WORK/guest.s" | awk '{print $1}')"
    echo "M1.final.bin = $(shasum -a 256 "$WORK/M1/final.bin" | awk '{print $1}')"
    echo "M2.final.bin = $(shasum -a 256 "$WORK/M2/final.bin" | awk '{print $1}')"
    echo "M1 == M2 (final/task/kern/manifest) = YES"
    echo "M1.boot = PASS"
    echo "M2.boot = PASS"
    echo "in-machine rebuild == seed output = YES"
} > "$WORK/evidence.txt"
cat "$WORK/evidence.txt"
echo "===== THIRD LOOP COMPLETE: workdir=$WORK ====="