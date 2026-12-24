#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Do not compile through an unrecorded native bootstrap binary. Only the
# original anchors can be checked before enrollment: source can have changed since
# this predecessor was cut, so its old source manifest is not a source freeze.
set -eu
cd "$(dirname "$0")/.."
case "$#:${1:-}" in
  0:) set -- seed/obecir seed/orelink;;
  1:--with-assembler) set -- seed/obecir seed/orelink seed/oreasm seed/oreasm.receipt;;
  *) echo 'usage: check_boot_anchors.sh [--with-assembler]' >&2;exit 2;;
esac
for f do
    [ -f "$f" ] && [ ! -L "$f" ] || { echo "ORE anchor missing: $f" >&2; exit 1; }
    case "$f" in *.receipt) :;; *) [ -x "$f" ] || exit 1;; esac
    want=$(awk -v f="$f" 'NF==2 && $2==f {n++; h=$1} END {if(n!=1) exit 1; print h}' seed/SHA256SUMS) || { echo "ORE anchor custody ambiguous: $f" >&2; exit 1; }
    [ "${#want}" = 64 ] || exit 1; case "$want" in *[!0123456789abcdef]*) exit 1;; esac
    live=$(shasum -a 256 < "$f"); [ "${live%% *}" = "$want" ] || { echo "ORE anchor digest mismatch: $f" >&2; exit 1; }
done
