#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Compile the shared policy through the admitted ORE compiler and encoder.
# The old materialized compiler supports --lib (no entry); its local runtime
# prelude is not a second exported owner. No fallback to historical assembly.
set -eu
cd "$(dirname "$0")/.."
[ "$#" = 1 ] || [ "$#" = 4 ] || exit 2
output=$1; assembler=seed/oreasm
[ ! -d "$output" ] || exit 2
[ -z "${FAIL_ORE_VFS:-}" ] || { echo 'make_host_vfs: native VFS owner disabled by FAIL_ORE_VFS' >&2; exit 1; }
hash(){ sum=$(shasum -a 256 <"$1") || return 1;printf '%s\n' "${sum%% *}"; }
if [ "$#" = 4 ]; then
    # Only explicit bootstrap enrollment can supply an independent pinned
    # assembler. The same helper can reconstruct its mathematical object
    # through the audited successor during installation.
    [ "$2" = --with ] && [ "${#4}" = 64 ] && [ "$4" = "$(hash "$3")" ] || exit 1
    case "$4" in *[!0123456789abcdef]*) exit 1;; esac
    tools/check_boot_anchors.sh
    assembler=$3
else
    tools/check_boot_anchors.sh --with-assembler
    tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt
fi
identity(){
    for f in seed/obecir "$assembler" stdlib/vfs_host_policy.ore tools/vfs_host_primitives.s tools/make_host_vfs.sh tools/ore_assemble_with.sh tools/macho_pack.py tools/ore_limit.py; do hash "$f" || return 1; done
}
before=$(identity)
d=$(mktemp -d "$(dirname "$output")/.vfs-owner.XXXXXX")
trap 'rm -rf "$d"' EXIT
# This small library is deliberately compiled directly, not ore.sh: the
# ordinary compiler refresh and assembler builders themselves need it.
python3 tools/ore_limit.py --rss-mb 4096 --cpu-secs 900 -- \
    seed/obecir --lib --noopt --backend reg stdlib/vfs_host_policy.ore >"$d/policy.s"
[ -s "$d/policy.s" ] || exit 1
# Optimization can otherwise remove functions not reachable from main.
# A library must expose all public ABI entries in its generated assembly.
for sym in arch_svc_auth_root vfs_open_raw vfs_open_write_raw vfs_create_raw vfs_read_raw vfs_read_off_raw vfs_seek_raw vfs_close_raw vfs_write_raw vfs_write_off_raw vfs_sync_raw vfs_truncate_raw; do
    grep -Fxq ".globl _$sym" "$d/policy.s" || { echo "make_host_vfs: missing native library export $sym" >&2; exit 1; }
done
if grep -Fxq '.globl _start' "$d/policy.s"; then echo 'make_host_vfs: library defines program entry' >&2; exit 1; fi
# Shared local assembler names in policy and primitive fragment are disjoint.
# Native assembler encodes the policy and the mechanical leaves together.
cat "$d/policy.s" tools/vfs_host_primitives.s >"$d/combined.s"
tools/ore_assemble_with.sh "$assembler" "$d/combined.s" "$d/vfs.o"
[ -s "$d/vfs.o" ] || exit 1
[ "$(identity)" = "$before" ] || { echo "make_host_vfs: inputs changed" >&2; exit 1; }
mv -f "$d/vfs.o" "$output"
