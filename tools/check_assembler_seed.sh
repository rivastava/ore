#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Audit a seed pair. The receipt is immutable repository custody, not a
# new trust root fetched at runtime. Re-enrollment is always explicit.
set -eu
[ "$#" = 2 ] || { echo 'usage: check_assembler_seed.sh binary receipt' >&2; exit 2; }
bin=$1; receipt=$2
bad(){ echo "oreasm: invalid or missing enrolled assembler seed: $*" >&2; exit 1; }
[ -f "$bin" ] && [ -x "$bin" ] && [ ! -L "$bin" ] && [ -s "$receipt" ] && [ ! -L "$receipt" ] || bad 'expected binary and receipt'
field(){ case "$1" in "$2="*) val=${1#*=};; *) bad "field $2";; esac
    [ "${#val}" = 64 ] || bad "bad $2 length"; case "$val" in *[!0123456789abcdef]*) bad "bad $2 digest";; esac; }
{
    IFS= read -r header || bad format
    case "$header" in
        OREASM-SEED-V2) ;;
        OREASM-SEED-V1) h=$(shasum -a 256 <"$receipt") || bad legacy
            [ "${h%% *}" = 2d58da38420154a495330e6cd9b117ea3827921d6d8c0cd8e3a97c5cda080f55 ] || bad 'unknown legacy receipt';;
        *) bad format;;
    esac
    IFS= read -r arch && [ "$arch" = 'target=darwin-arm64' ] || bad target
    IFS= read -r a || bad predecessor; field "$a" predecessor
    IFS= read -r a || bad compiler; field "$a" compiler
    IFS= read -r a || bad linker; field "$a" linker
    IFS= read -r a || bad source; field "$a" source_tree
    IFS= read -r a || bad assembly; field "$a" assembly
    if [ "$header" = OREASM-SEED-V2 ]; then
        for f in stage0_object free_object vfs_object; do IFS= read -r a || bad "$f";field "$a" "$f";done
    fi
    IFS= read -r a || bad stage1; field "$a" stage1_object; first=$val
    IFS= read -r a || bad stage2; field "$a" stage2_object; [ "$first" = "$val" ] || bad 'object fixed point'
    IFS= read -r a || bad binary; field "$a" binary; want=$val
    rest=''; if IFS= read -r rest || [ -n "$rest" ]; then bad 'trailing receipt fields'; fi
} < "$receipt"
live=$(shasum -a 256 < "$bin"); live=${live%% *}; [ "$live" = "$want" ] || bad 'binary digest differs'
