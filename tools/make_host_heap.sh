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
[ -z "${FAIL_ORE_REGION:-}" ] || { echo 'make_host_heap: native region owner disabled by FAIL_ORE_REGION' >&2; exit 1; }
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
    for f in seed/obecir "$assembler" stdlib/region_host.ore stdlib/region_runtime.ore tools/heap_primitives_host.s tools/make_host_heap.sh; do hash "$f" || return 1; done
}
before=$(identity)
d=$(mktemp -d "$(dirname "$output")/.heap-owner.XXXXXX")
trap 'rm -rf "$d"' EXIT
# This small library is deliberately compiled directly, not ore.sh: the
# ordinary compiler refresh and assembler builders themselves need it.
python3 tools/ore_limit.py --rss-mb 4096 --cpu-secs 900 -- \
    seed/obecir --lib --noopt --backend reg stdlib/region_host.ore >"$d/policy.s"
[ -s "$d/policy.s" ] || exit 1
# Optimization can otherwise remove functions not reachable from main.
# A library must expose all public ABI entries in its generated assembly.
for sym in arena_magic arena_create arena_live arena_alloc arena_destroy_blocks arena_destroy slab_magic slab_slot_magic slab_ctl_valid slab_grow slab_ctl_create slab_ctl_alloc slab_ctl_free slab_ctl_owns slab_ctl_destroy heap_realloc heap_memalign heap_usable_size heap_nfail heap_census_print; do
    grep -Fxq ".globl _$sym" "$d/policy.s" || { echo "make_host_heap: missing native library export $sym" >&2; exit 1; }
done
if grep -Fxq '.globl _start' "$d/policy.s"; then echo 'make_host_heap: library defines program entry' >&2; exit 1; fi
# Shared local assembler names in policy and primitive fragment are disjoint.
# Native assembler encodes the policy and the mechanical leaves together.
cat "$d/policy.s" tools/heap_primitives_host.s >"$d/combined.s"
tools/ore_assemble_with.sh "$assembler" "$d/combined.s" "$d/heap.o"
[ -s "$d/heap.o" ] || exit 1
[ "$(identity)" = "$before" ] || { echo "make_host_heap: inputs changed" >&2; exit 1; }
mv -f "$d/heap.o" "$output"
