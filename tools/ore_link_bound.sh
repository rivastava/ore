#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# tools/ore_link.sh [--verify-final] -e entry -o output [-s shim.o]... input.o...
#
# The ORE link driver owns symbol resolution, platform and layout policy. The
# transport invokes ld once, using the exact object snapshots examined by
# both compiler passes. An existing output survives any rejection.
set -fu
cd "$(dirname "$0")/.." || exit 1
fail() { echo "ore_link: $*" >&2; exit 1; }

POLICY=${1:?missing pinned policy owner}; shift
ENTRY=
OUT=
SHIMS=
VERIFY_FINAL=0
# Newlines delimit paths in the two positional lists. Preserve spaces and
# literal glob characters, and never let a path become an ld option.
IFS='
'
while [ "$#" -gt 0 ]; do
    case "$1" in
        --verify-final) VERIFY_FINAL=1; shift;;
        -e) ENTRY="${2:?ore_link: -e needs an entry symbol}"; shift 2;;
        -o) OUT="${2:?ore_link: -o needs an output}"; shift 2;;
        -s|--shim)
            case "${2:?ore_link: -s needs a shim}" in *"$IFS"*) fail "newline in shim path";; esac
            [ -f "$2" ] || fail "missing shim object: $2"
            SHIMS="$SHIMS$IFS$2"
            shift 2;;
        --) shift; break;;
        -*) fail "unknown option: $1";;
        *) break;;
    esac
done
[ -n "$ENTRY" ] || fail "missing -e <entry>"
[ -n "$OUT" ] || fail "missing -o <output>"
[ "$#" -ge 1 ] || fail "no input objects"
[ -x "$POLICY" ] || fail "missing ORE link policy owner"
[ "$("$POLICY" --link-policy version)" = ORELINK-PLAN-2 ] || fail "link policy must be rebuilt; missing ORELINK-PLAN-2"
case "$ENTRY$OUT" in *"$IFS"*) fail "newline in link arguments";; esac
case "$OUT" in -*) OUT="./$OUT";; esac
[ ! -d "$OUT" ] || fail "output is a directory: $OUT"
if [ "$VERIFY_FINAL" = 1 ]; then
    [ -f "$OUT" ] || fail "--verify-final: no such binary: $OUT"
    DIR="${TMPDIR:-/tmp}"
else
    # Same filesystem for atomic publication, same basename for signing.
    DIR=$(dirname "$OUT") || exit 1
fi
case "$DIR" in *"$IFS"*) fail "newline in link staging directory";; esac
SCRATCH=$(mktemp -d "$DIR/ore-link.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

OBJECTS=
STUBS=
N=0
COUNT=$#
for path in "$@" $SHIMS; do
    case "$path" in *"$IFS"*) fail "newline in object path";; -*) path="./$path";; esac
    [ -f "$path" ] || fail "missing object: $path"
    N=$((N + 1))
    object="$SCRATCH/$N/${path##*/}"
    mkdir "$SCRATCH/$N" && cp "$path" "$object" || fail "cannot stage $path"
    if [ "$N" -le "$COUNT" ]; then
        OBJECTS="$OBJECTS$IFS$object"
    else
        STUBS="$STUBS$IFS$object"
    fi
done
if [ "$VERIFY_FINAL" = 0 ]; then
    mkdir "$SCRATCH/output" || exit 1
    BIN="$SCRATCH/output/${OUT##*/}"
    "$POLICY" --link-policy plan-v2 "$ENTRY" "$BIN" $OBJECTS --shims $STUBS >"$SCRATCH/plan" || exit 1
    # The command consumes the ORE plan, not a second host-side order.
    # Each selected pathname must name one of the immutable staged inputs,
    # with no duplicates/omissions. Never interpret plan text as shell code.
    set --
    seen=
    exec 3< "$SCRATCH/plan"
    IFS= read -r magic <&3 && [ "$magic" = ORELINK-PLAN-2 ] || fail "bad plan protocol"
    IFS= read -r ent <&3 && [ "$ent" = "ENTRY _$ENTRY" ] || fail "bad plan entry"
    TARGET=${ent#ENTRY }
    ended=0
    while IFS= read -r row <&3; do
        case "$row" in
            'OBJECT '*) v=${row#OBJECT }; match=0
                for candidate in $OBJECTS $STUBS; do [ "$candidate" != "$v" ] || match=1; done
                [ "$match" = 1 ] || fail "plan object outside snapshot"
                for used in $seen; do [ "$used" != "$v" ] || fail "duplicate plan object"; done
                seen="$seen$IFS$v"; set -- "$@" "$v";;
            'T '*|'D '*|'FIX '*|'DEF '*|'LIBSYSTEM '*) :;;
            'END ORELINK-PLAN-2') ended=1; break;;
            *) fail "unrecognized plan record";;
        esac
    done
    [ "$ended" = 1 ] && [ "$#" = "$N" ] || fail "incomplete layout plan"
    if IFS= read -r tail <&3 || [ -n "$tail" ]; then fail "trailing plan data"; fi
    exec 3<&-
    if ! tools/ore_ld_transport.sh "$TARGET" "$BIN" "$@" 2> "$SCRATCH/ld.err"; then
        head -20 "$SCRATCH/ld.err" >&2
        fail "ld failed for entry $TARGET"
    fi
else
    BIN="$OUT"
fi
VERDICT=$("$POLICY" --link-policy verify "$ENTRY" "$BIN" $OBJECTS --shims $STUBS) || exit 1
[ "$VERDICT" = 'ORELINK VERIFIED' ] || fail "missing ORE final verification"
if [ "$VERIFY_FINAL" = 0 ]; then
    mv -f "$BIN" "$OUT" || fail "cannot install verified binary: $OUT"
fi
