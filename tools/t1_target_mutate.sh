#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_target_mutate.sh — T1 target-property mutation harness (TGT-02).
#
# Corrupts one representative target fact at a time in
# stdlib/target_aarch64.ore, builds a DISPOSABLE mutant seed to a scratch
# path (the installed seed is never replaced: a corrupted description
# bricks its own driver at startup, so in-place rebuild would wedge the
# toolchain), and requires LOUD failure from the mutant: TARGET-INVALID
# from target_validate, VERIFY-FAIL, or a hard compile failure on the
# probe corpus. A corruption the mutant compiles silently is a harness
# FAILURE (the description is incomplete).
#
# Usage: sh tools/t1_target_mutate.sh  (one mutation at a time, sequential)
set -u
cd "$(dirname "$0")/.." || exit 1

SEED=./seed/obecir
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/t1mut.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT
TGT=stdlib/target_aarch64.ore
CP="$SCRATCH/target.orig"
cp "$TGT" "$CP"
PROBE=tests/s0_lowering_divzero.ore
pass=0
fail=0

build_mutant() { # $1 = output binary; uses current (possibly patched) stdlib
    # Mutants build with --noopt: the effects under test (TARGET-INVALID at
    # startup, verifier flips) are optimization-independent, and full-opt
    # builds of the whole stdlib are too slow for a 7-mutation loop on a
    # loaded host. Production-codegen equivalence is proven separately by
    # the O0-vs-opt harness, not here.
    if ! "$SEED" --backend reg --noopt stdlib/obec-ir.ore > "$SCRATCH/seed.s" 2> "$SCRATCH/seed.err"; then
        return 1
    fi
    if ! as -arch arm64 -o "$SCRATCH/seed.o" "$SCRATCH/seed.s" 2> "$SCRATCH/seed-as.err"; then
        return 1
    fi
    SHIM_O=""
    if [ -f tools/free_raw_host.s ]; then
        as -arch arm64 -o "$SCRATCH/free_raw_host.o" tools/free_raw_host.s 2>/dev/null || return 1
        SHIM_O="$SHIM_O $SCRATCH/free_raw_host.o"
    fi
    if [ -f tools/vfs_host.s ]; then
        as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>/dev/null || return 1
        SHIM_O="$SHIM_O $SCRATCH/vfs_host.o"
    fi
    if ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
            -o "$1" "$SCRATCH/seed.o" $SHIM_O -lSystem -syslibroot "$SDKS" 2> "$SCRATCH/seed-ld.err"; then
        return 1
    fi
    chmod +x "$1"
    return 0
}

mutate() { # $1 = label, $2 = sed-expr
    echo "--- mutation: $1"
    cp "$CP" "$TGT"
    case "$2" in
        PY:*)
            python3 - "$CP" "$TGT" "${2#PY:}" <<'PYEOF'
import sys
src = open(sys.argv[1]).read()
old, new = sys.argv[2].split('|||')
assert src.count(old) == 1, "pattern not unique: %r" % old
open(sys.argv[2 - 2 + 1], 'w').write(src.replace(old, new))
PYEOF
            ;;
        *)
            sed "$2" "$CP" > "$TGT" || true
            ;;
    esac
    if ! build_mutant "$SCRATCH/mutant" 2>/dev/null; then
        echo "  LOUD-FAIL (mutant seed does not build)"
        pass=$((pass+1))
        cp "$CP" "$TGT"
        return
    fi
    out=$("$SCRATCH/mutant" --backend reg "$PROBE" 2>&1)
    if echo "$out" | grep -q 'TARGET-INVALID\|VERIFY-FAIL\|RA-INTERNAL\|IR VERIFY FAILED\|TYPE CHECK FAILED'; then
        echo "  LOUD-FAIL (expected): $(echo "$out" | grep -m1 'TARGET-INVALID\|VERIFY-FAIL\|RA-INTERNAL\|IR VERIFY FAILED\|TYPE CHECK FAILED')"
        pass=$((pass+1))
    else
        echo "  SILENT (harness failure — mutant compiled the probe cleanly)"
        fail=$((fail+1))
    fi
    cp "$CP" "$TGT"
}

# representative corruptions across all five property classes
mutate "register-class: GP callee_hi 16->15" 's|target_gp_callee_hi() -> int { return 16; }|target_gp_callee_hi() -> int { return 15; }|'
mutate "reserved-register: drop x30" 's|    if (phys == 30) { return 1; }|    if (phys == 30) { return 0; }|'
mutate "ABI: max_extern 8->9" 's|target_abi_max_extern() -> int { return 8; }|target_abi_max_extern() -> int { return 9; }|'
mutate "frame-limit: ldr_max 32760->32752" 's|target_mem_ldr_max() -> int { return 32760; }|target_mem_ldr_max() -> int { return 32752; }|'
mutate "frame-limit: addsub_max 4095->4094" 's|target_mem_addsub_max() -> int { return 4095; }|target_mem_addsub_max() -> int { return 4094; }|'
mutate "stack-alignment: frame_align 16->8" 's|target_frame_align() -> int { return 16; }|target_frame_align() -> int { return 8; }|'
mutate "pool-map: gp_phys base 9->8" 's|if (enc <= 6) { return 9 + enc; }|if (enc <= 6) { return 8 + enc; }|'

cp "$CP" "$TGT"
echo "mutations loud=$pass silent=$fail"
if [ "$fail" -ne 0 ]; then echo "TARGET-MUTATION FAIL"; exit 1; fi
echo "TARGET-MUTATION PASS"
