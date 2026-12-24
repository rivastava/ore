#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Custody ceremony, not an alternate general-purpose link path. Only the
# two prescribed owner constructors and hand shims may consume the exact
# H11 predecessor protocol before a v2 link owner can verify itself.
set -eu
cd "$(dirname "$0")/.."
[ "$#" = 3 ] || exit 2
op=$1; dir=$2; gen=$3
case "$(basename "$dir")" in .oreasm-enroll.*) [ "$op" = oreasm ] || exit 2;; .orelink.*) [ "$op" = orelink ] || exit 2;; *) exit 2;; esac
case "$op:$gen" in
 oreasm:gen1) obj="$dir/gen0.o"; out="$dir/gen1";;
 oreasm:gen2) obj="$dir/gen1.o"; out="$dir/gen2";;
 orelink:bootstrap) obj="$dir/main.o"; out="$dir/predecessor-output";;
 *) exit 2;;
esac
tools/check_boot_anchors.sh
if [ "$(seed/orelink --link-policy version 2>/dev/null || :)" = ORELINK-PLAN-2 ]; then
    exec tools/ore_link.sh -e start -s "$dir/free_raw.o" -s "$dir/vfs.o" -o "$out" "$obj"
fi
sum=$(shasum -a 256 <seed/orelink)
[ "${sum%% *}" = ff141be4758120cd677ffa3ac328b65dd122c5c6fc050845809e7c82990e488e ] || {
    echo 'owner enrollment: unrecognized predecessor; no fallback' >&2; exit 1; }
target=$(seed/orelink --link-policy plan start "$out" "$obj" --shims "$dir/free_raw.o" "$dir/vfs.o")
[ "$target" = _start ] || exit 1
tools/ore_ld_transport.sh "$target" "$out" "$obj" "$dir/free_raw.o" "$dir/vfs.o"
ok=$(seed/orelink --link-policy verify start "$out" "$obj" --shims "$dir/free_raw.o" "$dir/vfs.o")
[ "$ok" = 'ORELINK VERIFIED' ]
