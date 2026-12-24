#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# extern_static_hosted.sh — M11.1.5 extern-static HOSTED linkage gate.
#
# Proves, on the hosted (macOS as+ld) path, that an `extern static` slot
# declared by an ORE program resolves against an external `.quad` definition
# and the typed read signs the LINKED value — and that an unresolved extern
# static is a HARD failure (the link must refuse, not silently produce zero).
#
# This is the durable, committed version of the M11.1 manual extern-static
# spot check: the external definition lives in a real .s fragment assembled
# and linked with the ORE-emitted program, so the exact section/linkage path
# the task/kernel materializers use is exercised every gate run.
#
# Usage: tools/extern_static_hosted.sh
# Exit 0 = green (typed read == linked value AND unresolved -> link fails)
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-extstatic.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

ORE=./tools/ore.sh
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "extern_static_hosted: no macOS SDK" >&2; exit 1; }
SRC=tests/static-ext-hosted.ore
LINKED_VALUE=99179

build_and_run() { # $1 = label, $2 = with-definition (0/1)
    local label="$1" withdef="$2"
    if ! $ORE "$SRC" "$SCRATCH/prog.s" 2> "$SCRATCH/prog.err"; then
        echo "EXTSTATIC-FAIL: $label ORE compile failed" >&2
        cat "$SCRATCH/prog.err" >&2
        return 1
    fi
    if [ "$withdef" = "1" ]; then
        # external definition of the extern-static slot, same section/linkage
        # style the task/kernel materializers use for machine-patched slots.
        cat >> "$SCRATCH/prog.s" <<S
.section __DATA,__data
_x: .quad $LINKED_VALUE
.text
S
    fi
    if ! as -arch arm64 -o "$SCRATCH/prog.o" "$SCRATCH/prog.s" 2> "$SCRATCH/as.err" \
       || ! as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2> "$SCRATCH/as.err" \
       || ! as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2> "$SCRATCH/as.err" \
       || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
            -o "$SCRATCH/prog.bin" "$SCRATCH/prog.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDKS" 2> "$SCRATCH/ld.err"; then
        if [ "$withdef" = "1" ]; then
            echo "EXTSTATIC-FAIL: $label as/ld failed" >&2
            head -5 "$SCRATCH/as.err" >&2
            head -5 "$SCRATCH/ld.err" >&2
            return 1
        fi
        # unresolved extern static: the link MUST fail loudly.
        echo "EXTSTATIC-OK: $label unresolved extern static -> hard link failure"
        return 0
    fi
    if [ "$withdef" != "1" ]; then
        echo "EXTSTATIC-FAIL: $label unresolved extern static silently linked (must be a hard failure)" >&2
        return 1
    fi
    local out
    out=$("$SCRATCH/prog.bin" 2>&1)
    local want
    want="$LINKED_VALUE
$((LINKED_VALUE + 1))"
    if [ "$out" = "$want" ]; then
        echo "EXTSTATIC-OK: $label typed read == linked value ($LINKED_VALUE)"
        return 0
    fi
    echo "EXTSTATIC-FAIL: $label typed read mismatch" >&2
    echo "  got:  $out" >&2
    echo "  want: $want" >&2
    return 1
}

fails=0
build_and_run "hosted extern-static linkage" 1 || fails=$((fails+1))
build_and_run "unresolved extern-static" 0 || fails=$((fails+1))

if [ "$fails" -gt 0 ]; then
    echo "extern_static_hosted: $fails gate(s) failed" >&2
    exit 1
fi
echo "extern_static_hosted: 2 gates passed"
exit 0
