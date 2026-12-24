#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Cold AND warm builds derive solely from the enrolled, byte-pinned ORE
# assembler. libSystem shims remain hand-written assembly, not generated code.
set -eu
cd "$(dirname "$0")/.."
[ -z "${FAIL_ORE_OBJ:-}" ] || { echo 'make_assembler: ORE object owner disabled by FAIL_ORE_OBJ' >&2; exit 1; }
tools/check_boot_anchors.sh --with-assembler
SEED=seed/oreasm
RECEIPT=seed/oreasm.receipt
if ! tools/check_assembler_seed.sh "$SEED" "$RECEIPT"; then
    echo 'make_assembler: run the explicit native seed enrollment from a trusted predecessor; no host-as fallback' >&2
    exit 1
fi
ASMBIN=build/machine_ore_asm
SDKV=$(xcrun --sdk macosx --show-sdk-version)
ASV=$(as -v -o /dev/null </dev/null 2>&1 | head -1)
LDV=$(ld -v 2>&1 | head -1)
[ -n "$SDKV" ] && [ -n "$ASV" ] && [ -n "$LDV" ] || exit 1
export ORE_CACHE_EXTRA="sdk=$SDKV as=$ASV ld=$LDV"
key(){ tools/ore_cache_key.sh tools/make_assembler.sh "$SEED" "$RECEIPT" \
    tools/check_boot_anchors.sh tools/check_assembler_seed.sh tools/ore_assemble_with.sh tools/macho_pack.py \
    tools/free_raw_host.s tools/vfs_host.s; }
KEY=$(key)
if [ -x "$ASMBIN" ] && tools/ore_cache_key.sh --check build/machine_ore_asm.key "$ASMBIN" "$KEY"; then
    printf '%s\n' "$ASMBIN"; exit 0
fi
mkdir -p build
tmp=$(mktemp -d "$PWD/build/.ore-assembler.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
# Direct predecessor compilation is intentional: the ordinary compiler
# driver can need an assembler to refresh itself. No recursive builder.
python3 tools/ore_limit.py --rss-mb 8192 --cpu-secs 1800 -- \
    seed/obecir --backend reg stdlib/assembler.ore > "$tmp/assembler.s"
[ -s "$tmp/assembler.s" ] || exit 1
tools/ore_assemble_with.sh "$SEED" "$tmp/assembler.s" "$tmp/assembler.o"
tools/make_host_heap.sh "$tmp/free_raw.o"
tools/make_host_vfs.sh "$tmp/vfs.o"
tools/ore_link.sh -e start -s "$tmp/free_raw.o" -s "$tmp/vfs.o" -o "$tmp/assembler" "$tmp/assembler.o"
tools/check_assembler_seed.sh "$SEED" "$RECEIPT"
[ "$(key)" = "$KEY" ] || { echo 'make_assembler: inputs changed during build' >&2; exit 1; }
mv -f "$tmp/assembler" "$ASMBIN"
tools/ore_cache_key.sh --record build/machine_ore_asm.key "$ASMBIN" "$KEY"
printf '%s\n' "$ASMBIN"
