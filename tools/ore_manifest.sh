#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in emit)[ "$#" -eq 2 ] || exit 2;;check)[ "$#" -ge 2 ] && [ "$#" -le 3 ] || exit 2;;*) echo "usage: ore_manifest.sh emit DIR | check DIR [MANIFEST]" >&2;exit 2;;esac
mode=$1;root=$2
[ -d "$root" ] || { echo "ore_manifest: not a directory: $root" >&2;exit 2; }
owner=$(./tools/make_dev_owner.sh manifest);fp=$(./tools/seed_fingerprint.sh)
sdk=$(xcrun --sdk macosx --show-sdk-version)
asv=$(as -v -o /dev/null </dev/null 2>&1 | head -n 1)
ldv=$(ld -v 2>&1 | head -n 1)
if [ "$mode" = check ];then man=${3:-$root/.oremanifest};[ -f "$man" ] || { echo "ore_manifest: no manifest: $man" >&2;exit 1; };set -- "$man";else set --;fi
exec python3 ./tools/manifest_transport.py "$owner" "$mode" "$root" "$fp" "$sdk" "$asv" "$ldv" "$@"
