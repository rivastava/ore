#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The ORE planner parses OreBuild, selects targets and decides freshness.
# This transport reads/writes files, measures their bytes and runs commands.
set -efu
OREROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
spec=OreBuild
dir=.
while [ "$#" -gt 0 ]; do
    case "$1" in
        --spec|--dir) [ "$#" -ge 2 ] || { echo "ore_build: $1 needs a value" >&2; exit 2; }
            if [ "$1" = --spec ]; then spec=$2; else dir=$2; fi; shift 2 ;;
        --) shift; break ;;
        -*) echo "ore_build: unknown option: $1" >&2; exit 2 ;;
        *) break ;;
    esac
done
cd "$dir"
cd "$(dirname "$spec")"
spec=$(basename "$spec")
[ -f "$spec" ] || { echo "ore_build: no spec: $spec" >&2; exit 1; }
owner=$("$OREROOT/tools/make_build_policy.sh")
[ -x "$owner" ] || { echo "ore_build: missing ORE build planner" >&2; exit 1; }
mkdir -p build
tmp=$(mktemp -d "$PWD/build/.ore-driver.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
deps=build/.oredeps
fresh=0
built=0

digest() {
    # Feed bytes on stdin so filenames cannot become options or alter
    # the format of shasum's output.
    sum=$(shasum -a 256 < "$1") || return 1
    printf '%s\n' "${sum%% *}"
}
input_key() {
    root=$1
    # Input enumeration uses the same compiler, cwd and flags as --exe.
    # Shell recipes track explicit inputs; their external environment is not inferred.
    if [ "$mode" = ore ]; then
        "$OREROOT/tools/ore.sh" --build-inputs "$root" > "$tmp/resolved" || return 1
        [ "$(sed -n '1p' "$tmp/resolved")" = ORE-INPUTS-1 ] &&
        [ "$(tail -n 1 "$tmp/resolved")" = ORE-INPUTS-END ] || {
            echo 'ore_build: compiler did not supply a dependency manifest' >&2; return 1; }
        sed '1d;$d' "$tmp/resolved" > "$tmp/paths" || return 1
        [ -s "$tmp/paths" ] || return 1
        toolchain=$("$OREROOT/tools/seed_fingerprint.sh") || return 1
        compiler=$(digest "$OREROOT/seed/obecir") || return 1
    else
        : > "$tmp/paths" || return 1
        toolchain=$(digest "$OREROOT/tools/ore_build.sh") || return 1
        compiler=$(digest "$owner") || return 1
    fi
    for f in "$@"; do
        [ -f "$f" ] || { echo "ore_build: missing input: $f" >&2; return 1; }
        h=$(digest "$f") || return 1
        shift; set -- "$@" declared "$f" "$h"
    done
    while IFS= read -r file; do
        case "$file" in /*) loc="$file";; *) loc="$OREROOT/$file";; esac
        h=$(digest "$loc") || return 1
        set -- "$@" resolved "$file" "$h"
    done < "$tmp/paths"
    "$owner" manifest "$mode" "$out" "$cmd" "$toolchain" "$compiler" "$@"
}
forget() {
    if [ -f "$deps" ]; then
        ORE_RECORD_PATH="$out" awk -F '\t' '$NF != ENVIRON["ORE_RECORD_PATH"]' "$deps" > "$tmp/deps" || return 1
        mv -f "$tmp/deps" "$deps" || return 1
    fi
}
run_rule() {
    # $@ are literal, normalized input paths; the caller disabled globbing.
    key=$(input_key "$@") || return 1
    old=; oldout=; actual=
    if [ -f "$deps" ]; then
        record=$(ORE_RECORD_PATH="$out" awk -F '\t' 'NF == 3 && $3 == ENVIRON["ORE_RECORD_PATH"] {print $1 " " $2; exit}' "$deps") || return 1
        old=${record%% *}; oldout=${record#* }
    fi
    if [ -f "$out" ]; then actual=$(digest "$out") || return 1; fi
    decision=$("$owner" fresh "$key" "$old" "$actual" "$oldout") || return 1
    case "$decision" in
        fresh) echo "ore_build: fresh $out"; fresh=$((fresh+1)); return 0 ;;
        rebuild) ;;
        *) echo "ore_build: invalid planner freshness response" >&2; return 1 ;;
    esac
    # Invalidate before executing: a failing recipe can leave an output
    # behind. No previous receipt may certify that artifact afterward.
    forget || return 1
    echo "ore_build: building $out"
    case "$mode" in
        shell) OUT="$out" IN="$inputs" sh -c "$cmd" || { echo "ore_build: command failed for $out" >&2; return 1; } ;;
        ore)
            case "$1" in *.ore) ;; *) echo "ore_build: ORE rule root must be .ore: $1" >&2; return 1 ;; esac
            case "$out" in /*) path=$out ;; *) path="$PWD/$out" ;; esac
            "$OREROOT/tools/ore.sh" --exe "$1" "$path" || return 1 ;;
    esac
    [ -f "$out" ] || { echo "ore_build: rule produced no output: $out" >&2; return 1; }
    after=$(input_key "$@") || return 1
    [ "$key" = "$after" ] || { echo "ore_build: inputs changed while building $out" >&2; return 1; }
    actual=$(digest "$out") || return 1
    if [ -f "$deps" ]; then cat "$deps" > "$tmp/deps" || return 1; else : > "$tmp/deps"; fi
    printf '%s\t%s\t%s\n' "$key" "$actual" "$out" >> "$tmp/deps" || return 1
    mv -f "$tmp/deps" "$deps" || return 1
    built=$((built+1))
}
while IFS= read -r line || [ -n "$line" ]; do
    if ! "$owner" plan "$line" "$@" > "$tmp/rule"; then
        printf 'ore_build: ' >&2; cat "$tmp/rule" >&2; exit 1
    fi
    {
        IFS= read -r mode || exit 1
        case "$mode" in skip) continue ;; shell|ore) ;; *) echo "ore_build: invalid planner mode" >&2; exit 1 ;; esac
        IFS= read -r out && IFS= read -r inputs && IFS= read -r cmd || exit 1
    } < "$tmp/rule"
    # The native planner emits a space-separated list of path tokens;
    # no quoting or evaluation takes place and glob expansion is disabled.
    # shellcheck disable=SC2086
    run_rule $inputs
done < "$spec"
printf 'ore_build: fresh=%d built=%d\n' "$fresh" "$built"
