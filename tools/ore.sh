#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# ore.sh — the normal compile-run wrapper for ORE. the native build needs no Rust compiler.
#
# The seed compiler (seed/obecir) is a committed Mach-O binary built from the
# ORE source (stdlib/*.ore). On every invocation, seed freshness is decided
# by content only (SR7-P1 provenance v2 below binds source fingerprint +
# seed binary hash; never mtimes): a stale seed is self-rebuilt from the
# CURRENT seed (the self-hosting bootstrap step) with provenance recorded
# LAST, and custody hashes recorded in seed/SHA256SUMS.
#
# Usage:
#   ore.sh <file.ore> [out.s]          compile via reg backend (default) to out.s
#   ore.sh --stack <file.ore> [out.s]  compile via stack backend (oracle) to out.s
#   ore.sh --noopt <file.ore> [out.s]  compile with the optimizer disabled (--noopt)
#   ore.sh --asm <file.ore>            print the assembly (reg backend) to stdout
#   ore.sh --exe <file.ore> OUT        materialize the same hosted image without executing it
#   ore.sh --run <file.ore>            compile, assemble, link and run; prints program stdout
#   --stack/--noopt combine with --asm/--run
set -u
set -o pipefail

ORIG_PWD=$(pwd)
cd "$(dirname "$0")/.." || exit 1   # run from the ore/ root regardless of invocation dir

SEED=./seed/obecir
ORE_SRCS=(stdlib/*.ore)
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/ore-run.XXXXXX")" || exit 1
LOCK_TOKEN=
STAGED=
LOCK_PATH=seed/.rebuild.lock.owner
cleanup(){
    if [ -n "$LOCK_TOKEN" ]; then
        if [ "$LOCK_TOKEN" -ef "$LOCK_PATH" ]; then rm -f "$LOCK_PATH"; fi
        rm -f "$LOCK_TOKEN"
    fi
    if [ -n "$STAGED" ]; then rm -f "$STAGED"; fi
    rm -rf "$SCRATCH"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -z "$SDKS" ]; then
    echo "ore.sh: cannot find macOS SDK (xcrun --sdk macosx --show-sdk-path)" >&2
    exit 1
fi

file_sha() {
    local sum
    sum=$(shasum -a 256 < "$1") || return 1
    printf '%s\n' "${sum%% *}"
}
seed_bin_hash() { file_sha "$SEED"; }
install_seed() {
    local pinned="$1" expected="$2" predecessor="$3" installed current
    [ -n "$pinned" ] && [ -n "$expected" ] && [ -n "$predecessor" ] || return 1
    STAGED=$(mktemp seed/.obecir.XXXXXX) || return 1
    cp "$SCRATCH/seed.new" "$STAGED" && chmod 755 "$STAGED" || return 1
    [ "$(file_sha "$STAGED")" = "$expected" ] || return 1
    current=$(tools/seed_fingerprint.sh) || return 1
    [ "$current" = "$pinned" ] && [ "$(seed_bin_hash)" = "$predecessor" ] || {
        echo 'ore.sh: inputs changed during seed rebuild; refusing installation' >&2; return 1; }
    mv -f "$STAGED" "$SEED" || return 1; STAGED=
    installed=$(seed_bin_hash) || return 1; [ "$installed" = "$expected" ] || return 1
    STAGED=$(mktemp seed/.custody.XXXXXX) || return 1
    (export LC_ALL=C; shasum -a 256 seed/obecir seed/orelink seed/oreasm seed/oreasm.receipt stdlib/*.ore) > "$STAGED" || return 1
    mv -f "$STAGED" seed/SHA256SUMS || return 1; STAGED=
    STAGED=$(mktemp seed/.srcfp.XXXXXX) || return 1
    printf 'source=%s\nseed=%s\n' "$pinned" "$expected" > "$STAGED" || return 1
    current=$(tools/seed_fingerprint.sh) || return 1
    [ "$current" = "$pinned" ] && [ "$(seed_bin_hash)" = "$expected" ] || return 1
    mv -f "$STAGED" seed/.srcfp || return 1; STAGED=
}

seed_stale() {
    [ ! -f "$SEED" ] && return 0
    [ ! -f seed/.srcfp ] && return 0
    local ws ss
    ws=$(grep '^source=' seed/.srcfp 2>/dev/null | cut -d= -f2)
    ss=$(grep '^seed=' seed/.srcfp 2>/dev/null | cut -d= -f2)
    [ -z "$ws" ] && return 0
    [ -z "$ss" ] && return 0
    local fp
    fp=$(./tools/seed_fingerprint.sh) || exit 1
    [ "$fp" = "$ws" ] || return 0
    [ "$(seed_bin_hash)" = "$ss" ] || return 0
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
    # Re-entrancy guard: the builders invoked below (obj_ore.sh ->
    # make_assembler.sh -> ore.sh) inherit ORE_SEED_REBUILDING and must NOT
    # trigger their own seed rebuild while this one is in flight — the outer
    # rebuild owns the seed transition. (Nested calls skip rebuild_seed
    # before reaching the lock below; the lock is for CONCURRENT separate
    # invocations only.) Without the guard, every seed rebuild nests into
    # redundant full compiler+assembler rebuilds (one per nesting level).
    export ORE_SEED_REBUILDING=1
    # Publish a complete owner atomically. A missing/stale PID is never a
    # licence to remove another lock. Old-format locks require manual recovery.
    [ ! -e seed/.rebuild.lock ] || { echo 'ore.sh: legacy lock exists; inspect it before retrying' >&2; exit 1; }
    LOCK_TOKEN=$(mktemp seed/.owner.XXXXXX) || exit 1
    printf '%s\n' "$$" > "$LOCK_TOKEN" || exit 1
    { [ ! -d "$LOCK_PATH" ] && ln "$LOCK_TOKEN" "$LOCK_PATH" && [ "$LOCK_TOKEN" -ef "$LOCK_PATH" ]; } || { echo 'ore.sh: seed rebuild locked; retry, or inspect a stale owner offline' >&2; exit 1; }
    if ! seed_stale; then return 0; fi
    local source_before predecessor product
    source_before=$(tools/seed_fingerprint.sh) || exit 1
    predecessor=$(seed_bin_hash) || exit 1
    echo "ore.sh: self-rebuild: rebuilding seed/obecir from current ORE sources..." >&2
    # Resource note (attempt, do not refuse on forecast).
    # The rebuild peaks at 2.5GB RSS (seed compile of obec-ir) then ~4GB
    # (assembler on the 401k-line seed.s), sequentially. Low free RAM only
    # slows the build (swap); the supervisor below is the backstop for the
    # compile step (the assembler step carries its own supervision in
    # obj_ore.sh) and kills loudly with measured values on genuine breach.
    if command -v vm_stat >/dev/null 2>&1; then
        _ore_psz=$(pagesize 2>/dev/null || echo 16384)
        _ore_free=$(vm_stat 2>/dev/null | awk '/^Pages free:/ {gsub(/\./, "", $3); print $3}')
        case "$_ore_free" in ''|*[!0-9]*) _ore_free=0;; esac
        if [ "$_ore_free" -gt 0 ]; then
            echo "ore.sh: proceeding with $(( _ore_free * _ore_psz / 1048576 ))MB free RAM (rebuild peaks ~5GB; supervisor-bounded, may be slow under load)" >&2
        fi
    fi
    # Compile from a private snapshot, not live inputs which could be edited
    # and restored between two fingerprint reads. No inherited product cache.
    local snap="$SCRATCH/tree"
    mkdir -p "$snap/seed" "$snap/stdlib" "$snap/tools" || exit 1
    cp -p stdlib/*.ore "$snap/stdlib/" || exit 1
    cp -Rp tools/. "$snap/tools/" || exit 1
    cp -p seed/obecir seed/orelink seed/oreasm seed/oreasm.receipt seed/SHA256SUMS "$snap/seed/" || exit 1
    (cd "$snap" && [ "$(tools/seed_fingerprint.sh)" = "$source_before" ] &&
        [ "$(seed_bin_hash)" = "$predecessor" ] && compile_seed_snapshot) || exit 1
    product=$(file_sha "$SCRATCH/seed.new") || exit 1
    install_seed "$source_before" "$product" "$predecessor" || exit 1
    echo "ore.sh: self-rebuild done" >&2
}

compile_seed_snapshot(){
    if ! python3 tools/ore_limit.py --rss-mb 4096 --cpu-secs 900 -- "$SEED" --backend reg stdlib/obec-ir.ore > "$SCRATCH/seed.s" 2> "$SCRATCH/seed.err"; then
        echo "ore.sh: seed self-rebuild compile failed:" >&2
        head -20 "$SCRATCH/seed.err" >&2
        exit 1
    fi
    # ORE-owned object path: the seed's own assembly is encoded
    # by the ORE assembler (stdlib/assembler.ore --obj) and linked through
    # the verified ore_link step. Host `as` never sees ORE-generated code;
    # it assembles only the three classified hand-written host shims below.
    if ! ./tools/obj_ore.sh "$SCRATCH/seed.s" "$SCRATCH/seed.o" 2> "$SCRATCH/seed-as.err"; then
        echo "ore.sh: seed self-rebuild ORE-object failed:" >&2
        head -20 "$SCRATCH/seed-as.err" >&2
        exit 1
    fi
    # Compile the hosted region and file policies with their ABI adapters.
    local shims=()
    collect_shims seed || exit 1
    if ! tools/ore_link.sh -e start -o "$SCRATCH/seed.new" "${shims[@]}" "$SCRATCH/seed.o" 2> "$SCRATCH/seed-ld.err"; then
        cat "$SCRATCH/seed-ld.err" >&2; exit 1
    fi
    chmod 755 "$SCRATCH/seed.new" || exit 1
}

collect_shims(){
    # Bash 3.2 (Darwin): no nameref. Use one dynamically scoped array owned by caller.
    local f
    for f in free_raw vfs clock; do
        if [ "$f" = free_raw ]; then
            tools/make_host_heap.sh "$SCRATCH/${f}_$1.o" || return 1
        elif [ "$f" = clock ]; then
            tools/obj_ore.sh "tools/${f}_host.s" "$SCRATCH/${f}_$1.o" || return 1
        else
            tools/make_host_vfs.sh "$SCRATCH/${f}_$1.o" || return 1
        fi
        shims+=(-s "$SCRATCH/${f}_$1.o")
    done
}

link_ore() {
    local shims=()
    collect_shims run || return 1
    ./tools/obj_ore.sh "$1" "$2.o" 2> "$SCRATCH/as.err" &&
        ./tools/ore_link.sh -e start -o "$2" "${shims[@]}" "$2.o" 2> "$SCRATCH/ld.err"
}

# ---- parse args ----
MODE=compile     # compile|asm|run
BACKEND=reg      # reg|stack
NOOPT=0          # forward --noopt to the driver (disable the optimizer)
OPTTIER=""       # forward --opt-tier=legacy|t0|t2 (trust tiers; default legacy)
OPTEN=""         # forward --opt-enable=<pass> (opt-in passes, e.g. gvn for T3 alias tests)
LIB=0            # forward --lib to the driver (suppress _start scaffold)
FILE=""
OUT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --stack) BACKEND=stack ;;
        --noopt) NOOPT=1 ;;
        --opt-tier=legacy|--opt-tier=t0|--opt-tier=t2) OPTTIER="$1" ;;
        --opt-enable=*) OPTEN="$1" ;;
        --lib)   LIB=1 ;;
        --no-start) LIB=1 ;;
        --build-inputs) MODE=inputs ;;
        --asm)   MODE=asm ;;
        --run)   MODE=run ;;
        --exe)   MODE=exe ;;
        -h|--help)
            echo "usage: ore.sh [--stack] [--noopt] [--opt-tier=legacy|t0|t2] [--opt-enable=<pass>] [--lib] [--asm|--run|--exe] <file.ore> [out.s]"; exit 0 ;;
        -*)
            echo "ore.sh: unknown option: $1" >&2; exit 1 ;;
        *)
            if [ -z "$FILE" ]; then FILE="$1"; elif [ -z "$OUT" ]; then OUT="$1"; else echo "ore.sh: extra argument: $1" >&2; exit 2; fi ;;
    esac
    shift
done

if [ -z "$FILE" ]; then
    echo "ore.sh: no input .ore file" >&2
    echo "usage: ore.sh [--stack] [--noopt] [--opt-tier=legacy|t0|t2] [--opt-enable=<pass>] [--asm|--run|--exe] <file.ore> [out.s]" >&2
    exit 1
fi
# Resolve FILE with the shell only. The mandatory S3 path must not require a
# Python/Rust helper merely to normalize an input pathname.
case "$FILE" in
    /*) ;;
    *)
        FILE_DIR=$(cd "$ORIG_PWD/$(dirname "$FILE")" 2>/dev/null && pwd) || exit 1
        FILE="$FILE_DIR/$(basename "$FILE")"
        ;;
esac

case "$MODE" in
    asm|run|inputs) [ -z "$OUT" ] || { echo "ore.sh: unexpected output for $MODE" >&2; exit 2; };;
    exe) [ -n "$OUT" ] || { echo 'ore.sh: --exe needs an output file' >&2; exit 2; };;
    compile) if [ -z "$OUT" ]; then case "$FILE" in *.ore) OUT="${FILE%.ore}.s";; *) OUT="$FILE.s";; esac; fi;;
esac
if [ -n "$OUT" ]; then
    case "$OUT" in /*) ;; *) OUT="$ORIG_PWD/$OUT";; esac
    [ ! -d "$OUT" ] && [ ! -L "$OUT" ] && { [ ! -e "$OUT" ] || [ -f "$OUT" ]; } || { echo 'ore.sh: output is not a regular file' >&2; exit 2; }
fi

if [ -z "${ORE_SEED_REBUILDING:-}" ]; then
    if seed_stale; then
        rebuild_seed
    fi
else
    # Nested inside an outer self-rebuild (see rebuild_seed): the outer owns
    # the seed transition and provenance. Use the current binary as-is.
    if seed_stale; then
        echo "ore.sh: nested build with transitioning seed (outer rebuild owns it); proceeding with current seed..." >&2
    fi
fi

# S2.1 move/init check — ORE owns S2.1 (front.ore is_copyable + EnvRef moved-state)
# Host oracles (s2.rs + s2_check.py) remain as oracles for comparison, not gates.
# To run oracle gate explicitly: ORE_USE_S2_CHECK=1 ore.sh --run file.ore
if [ "${ORE_USE_S2_CHECK:-0}" = "1" ] && [ -f "tools/s2_check.py" ]; then
    if ! python3 tools/s2_check.py "$FILE" 2> "$SCRATCH/s2.err"; then
        cat "$SCRATCH/s2.err" >&2
        echo "ore.sh: S2 oracle check failed for $FILE" >&2
        exit 1
    fi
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
opttier_flag="$OPTTIER"
opten_flag="$OPTEN"
if [ "$LIB" = "1" ]; then
    lib_flag="--lib"
else
    lib_flag=""
fi

case "$MODE" in
    inputs) "$SEED" --build-inputs "$FILE"; exit "$?";;
    asm)
        # shellcheck disable=SC2086  # backend/noopt/opttier/opten/lib flags are empty or set
        if ! "$SEED" $backend_flag $noopt_flag $opttier_flag $opten_flag $lib_flag "$FILE" > "$SCRATCH/out.s" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        cat "$SCRATCH/out.s"
        ;;
    run|exe)
        # shellcheck disable=SC2086  # backend/noopt/opttier/opten/lib flags are empty or set
        if ! "$SEED" $backend_flag $noopt_flag $opttier_flag $opten_flag $lib_flag "$FILE" > "$SCRATCH/out.s" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        if ! link_ore "$SCRATCH/out.s" "$SCRATCH/out.bin"; then
            echo "ore.sh: obj/link failed for $FILE (sovereign path: obj_ore.sh + ore_link.sh)" >&2
            [ -f "$SCRATCH/as.err" ] && head -20 "$SCRATCH/as.err" >&2
            [ -f "$SCRATCH/ld.err" ] && head -20 "$SCRATCH/ld.err" >&2
            exit 1
        fi
        if [ "$MODE" = exe ]; then
            STAGED=$(mktemp "$OUT.XXXXXX") || exit 1
            cp "$SCRATCH/out.bin" "$STAGED" && chmod 755 "$STAGED" && mv -f "$STAGED" "$OUT" || exit 1
            STAGED=; exit 0
        fi
        "$SCRATCH/out.bin"
        exit "$?"
        ;;
    compile)
        STAGED=$(mktemp "$OUT.XXXXXX") || exit 1
        # shellcheck disable=SC2086  # backend/noopt/opttier/opten/lib flags are empty or set
        if ! "$SEED" $backend_flag $noopt_flag $opttier_flag $opten_flag $lib_flag "$FILE" > "$STAGED" 2> "$SCRATCH/ore.err"; then
            echo "ore.sh: compile failed for $FILE" >&2
            head -20 "$SCRATCH/ore.err" >&2
            exit 1
        fi
        mv -f "$STAGED" "$OUT" || exit 1; STAGED=
        ;;
esac
