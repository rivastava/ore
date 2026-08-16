#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# ore.sh — the normal compile-run wrapper for ORE. NO RUST ANYWHERE.
#
# The seed compiler (seed/obecir) is a committed Mach-O binary built from the
# ORE source (stdlib/*.ore). On every invocation, if any stdlib/*.ore source
# is newer than seed/obecir, this script self-rebuilds the seed from the
# CURRENT seed (the self-hosting bootstrap step) and records new hashes in
# seed/SHA256SUMS.
#
# Usage:
#   ore.sh <file.ore> [out.s]          compile via reg backend (default) to out.s
#   ore.sh --stack <file.ore> [out.s]  compile via stack backend (oracle) to out.s
#   ore.sh --noopt <file.ore> [out.s]  compile with the optimizer disabled (--noopt)
#   ore.sh --asm <file.ore>            print the assembly (reg backend) to stdout
#   ore.sh --run <file.ore>            compile + as + ld + run; prints program stdout
#   --stack/--noopt combine with --asm/--run
set -u

cd "$(dirname "$0")/.." || exit 1   # run from the ore/ root regardless of invocation dir

SEED=./seed/obecir
ORE_SRCS=(stdlib/*.ore)
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/ore-run.XXXXXX")" || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if [ -z "$SDKS" ]; then
    echo "ore.sh: cannot find macOS SDK (xcrun --sdk macosx --show-sdk-path)" >&2
    exit 1
fi

record_seed_hash() {
    if [ -f "$SEED" ] && [ -d stdlib ]; then
        { shasum -a 256 "$SEED"; for f in stdlib/*.ore; do shasum -a 256 "$f"; done; } \
            | sed "s|$SEED|seed/obecir|" > seed/SHA256SUMS
    fi
}

seed_stale() {
    [ ! -f "$SEED" ] && return 0
    for src in "${ORE_SRCS[@]}"; do
        [ "$src" -nt "$SEED" ] && return 0
    done
    return 1
}

# Rebuild seed/obecir from the CURRENT seed + current sources (self-hosting).
# This is the ONLY path that re-boots the compiler; if the seed is missing the
# user must restore it (git checkout ore/seed) or use the one-time historical
# Rust recipe documented in tools/bootstrap.
rebuild_seed() {
    if [ ! -f "$SEED" ]; then
        echo "ore.sh: seed/obecir missing — restore it from git, or rebuild via the one-time" >&2
        echo "         historical Rust recipe (see 'seed bootstrap' gate in tools/bootstrap)." >&2
        exit 1
    fi
    echo "ore.sh: self-rebuild: rebuilding seed/obecir from current ORE sources..." >&2
    if ! "$SEED" --backend reg stdlib/obec-ir.ore > "$SCRATCH/seed.s" 2> "$SCRATCH/seed.err"; then
        echo "ore.sh: seed self-rebuild compile failed:" >&2
        head -20 "$SCRATCH/seed.err" >&2
        exit 1
    fi
    if ! as -arch arm64 -o "$SCRATCH/seed.o" "$SCRATCH/seed.s" 2> "$SCRATCH/seed-as.err" \
       || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
            -o "$SCRATCH/seed.new" "$SCRATCH/seed.o" -lSystem -syslibroot "$SDKS" 2> "$SCRATCH/seed-ld.err"; then
        echo "ore.sh: seed self-rebuild as/ld failed:" >&2
        head -20 "$SCRATCH/seed-as.err" >&2
        head -20 "$SCRATCH/seed-ld.err" >&2
        exit 1
    fi
    chmod +x "$SCRATCH/seed.new"
    cp "$SCRATCH/seed.new" "$SEED"
    record_seed_hash
    echo "ore.sh: self-rebuild done: seed/obecir updated; seed/SHA256SUMS recorded." >&2
}

# assemble+link an emitted .s to a runnable binary
link_ore() { # $1 = .s, $2 = output binary
    as -arch arm64 -o "$2.o" "$1" 2> "$SCRATCH/as.err" \
        && ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
           -o "$2" "$2.o" -lSystem -syslibroot "$SDKS" 2> "$SCRATCH/ld.err"
}

# ---- parse args ----
MODE=compile     # compile|asm|run
BACKEND=reg      # reg|stack
NOOPT=0          # forward --noopt to the driver (disable the optimizer)
FILE=""
OUT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --stack) BACKEND=stack ;;
        --noopt) NOOPT=1 ;;
        --asm)   MODE=asm ;;
        --run)   MODE=run ;;
        -h|--help)
            echo "usage: ore.sh [--stack] [--noopt] [--asm|--run] <file.ore> [out.s]"; exit 0 ;;
        -*)
            echo "ore.sh: unknown option: $1" >&2; exit 1 ;;
        *)
            if [ -z "$FILE" ]; then FILE="$1"; else OUT="$1"; fi ;;
    esac
    shift
done

if [ -z "$FILE" ]; then
    echo "ore.sh: no input .ore file" >&2
    echo "usage: ore.sh [--stack] [--noopt] [--asm|--run] <file.ore> [out.s]" >&2
    exit 1
fi

if seed_stale; then
    rebuild_seed
fi

if [ "$BACKEND" = "stack" ]; then
    backend_flag=""
else
    backend_flag="--backend reg"
fi
if [ "$NOOPT" = "1" ]; then
    noopt_flag="--noopt"
else
    noopt_flag=""
fi

case "$MODE" in
    asm)
        # shellcheck disable=SC2086  # backend_flag/noopt_flag are empty or set
        if ! "$SEED" $backend_flag $noopt_flag "$FILE" > "$SCRATCH/out.s" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        cat "$SCRATCH/out.s"
        ;;
    run)
        # shellcheck disable=SC2086  # backend_flag/noopt_flag are empty or set
        if ! "$SEED" $backend_flag $noopt_flag "$FILE" > "$SCRATCH/out.s" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        if ! link_ore "$SCRATCH/out.s" "$SCRATCH/out.bin"; then
            echo "ore.sh: as/ld failed for $FILE" >&2
            head -20 "$SCRATCH/as.err" >&2
            head -20 "$SCRATCH/ld.err" >&2
            exit 1
        fi
        "$SCRATCH/out.bin"
        exit "$?"
        ;;
    compile)
        if [ -z "$OUT" ]; then
            case "$FILE" in
                *.ore) OUT="${FILE%.ore}.s" ;;
                *)     OUT="${FILE}.s" ;;
            esac
        fi
        # shellcheck disable=SC2086  # backend_flag/noopt_flag are empty or set
        if ! "$SEED" $backend_flag $noopt_flag "$FILE" > "$OUT" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        ;;
esac
