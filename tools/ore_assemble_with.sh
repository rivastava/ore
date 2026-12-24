#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Mechanical transport for one explicitly selected ORE assembler. The
# public path selects a custodied owner; provisioning uses this same worker.
set -eu
cd "$(dirname "$0")/.."
[ "$#" = 3 ] || { echo 'usage: ore_assemble_with.sh OWNER input.s output.o' >&2; exit 2; }
owner=$1; input=$2; output=$3
[ -z "${FAIL_ORE_OBJ:-}" ] || { echo 'obj_ore: ORE object owner disabled by FAIL_ORE_OBJ' >&2; exit 1; }
[ -x "$owner" ] && [ -r "$input" ] || { echo 'obj_ore: missing owner or input' >&2; exit 1; }
dir=$(dirname "$output"); [ -d "$dir" ] || exit 1
tmp=$(mktemp -d "$dir/.ore-encode.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
if ! python3 tools/ore_limit.py --rss-mb 8192 --cpu-secs 1800 -- "$owner" "$input" --obj > "$tmp/records"; then
    echo 'obj_ore: selected encoder failed' >&2; exit 1
fi
python3 tools/macho_pack.py "$tmp/records" "$tmp/output.o"
[ -s "$tmp/output.o" ] || { echo 'obj_ore: empty output' >&2; exit 1; }
mv -f "$tmp/output.o" "$output"
