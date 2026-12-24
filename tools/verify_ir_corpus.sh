#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Require exactly one receipt per path and a zero exit independent of the
# program's own return value. Never treat absence of a diagnostic as evidence.
set -eu
[ "$#" = 2 ] || exit 2
driver=$1; corpus=$2; n=0
d=$(mktemp -d "${TMPDIR:-/tmp}/ore-ir-verifier.XXXXXX")
trap 'rm -rf "$d"' EXIT
export LC_ALL=C
if [ "$corpus" = tests/cases ]; then
    # Directory globbing alone cannot detect the disappearance of a tracked test.
    git -c core.quotePath=false ls-tree -r --name-only HEAD -- "$corpus" >"$d/tracked"
    grep -E '^tests/cases/[^/]+[.]ore$' "$d/tracked" > "$d/expected" || exit 1
    : >"$d/seen"
fi
for f in "$corpus"/*.ore; do
    [ -f "$f" ] || { echo "missing IR corpus input: $f" >&2; exit 1; }
    if ! "$driver" --verify-only "$f" >"$d/actual" 2>"$d/err"; then
        cat "$d/err" >&2; echo "IR verification failed: $f" >&2; exit 1
    fi
    printf 'ORE-IR-VERIFIED %s\n' "$f" >"$d/want"
    cmp -s "$d/want" "$d/actual" || { echo "wrong or missing IR receipt: $f" >&2; exit 1; }
    if [ "$corpus" = tests/cases ]; then printf '%s\n' "$f" >> "$d/seen"; fi
    n=$((n+1))
done
[ "$n" -gt 0 ] || exit 1
if [ "$corpus" = tests/cases ]; then
    cmp -s "$d/seen" "$d/expected" || { echo 'IR corpus differs from exact checkout' >&2; exit 1; }
fi
printf 'ORE-IR-CORPUS-VERIFIED %s\n' "$n"
