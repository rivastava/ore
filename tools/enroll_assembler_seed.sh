#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Enroll an ORE-built ARM64 Darwin assembler without host as ever encoding
# the generated assembler. Only an explicit predecessor AND its independent
# custody digest are accepted. This writes a new candidate bundle, not the
# checkout seed and not any release/closure ledger.
set -eu
[ "$#" = 6 ] && [ "$1" = --from ] && [ "$3" = --expected-sha ] && [ "$5" = --out ] || {
    echo 'usage: enroll_assembler_seed.sh --from TRUSTED_BINARY --expected-sha REVIEWED_SHA256 --out NEW_BUNDLE' >&2; exit 2; }
case "$2" in /*) predecessor=$2;; *) predecessor="$PWD/$2";; esac
expected=$4
case "$6" in /*) dest=$6;; *) dest="$PWD/$6";; esac
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || { echo 'enrollment needs native Darwin arm64' >&2; exit 1; }
[ -x "$predecessor" ] && [ -f "$predecessor" ] && [ ! -L "$predecessor" ] || exit 1
[ "${#expected}" = 64 ] || exit 1; case "$expected" in *[!0123456789abcdef]*) exit 1;; esac
[ ! -e "$dest" ] && [ ! -L "$dest" ] || { echo 'refusing to overwrite existing bundle' >&2; exit 1; }
cd "$(dirname "$0")/.."
tools/check_boot_anchors.sh
hash(){ result=$(shasum -a 256 < "$1"); printf '%s\n' "${result%% *}"; }
sources(){
    tools/seed_fingerprint.sh enroll
}
parent=$(dirname "$dest"); [ -d "$parent" ] || exit 1
tmp=$(mktemp -d "$parent/.oreasm-enroll.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
cp "$predecessor" "$tmp/predecessor"; chmod u+x "$tmp/predecessor"
[ "$(hash "$tmp/predecessor")" = "$expected" ] || { echo 'predecessor custody mismatch' >&2; exit 1; }
compiler=$(hash seed/obecir); linker=$(hash seed/orelink); source=$(sources)
# Keep all compiled source and objects local until the two ORE generations
# agree. The same checked object materializer is used at every generation.
python3 tools/ore_limit.py --rss-mb 8192 --cpu-secs 1800 -- \
    seed/obecir --backend reg stdlib/assembler.ore > "$tmp/assembler.s"
[ -s "$tmp/assembler.s" ] || exit 1
asm=$(hash "$tmp/assembler.s")
tools/make_host_heap.sh "$tmp/free_raw.o" --with "$tmp/predecessor" "$expected"
tools/make_host_vfs.sh "$tmp/vfs.o" --with "$tmp/predecessor" "$expected"
tools/ore_assemble_with.sh "$tmp/predecessor" "$tmp/assembler.s" "$tmp/gen0.o"
tools/bootstrap_link_owner.sh oreasm "$tmp" gen1
tools/ore_assemble_with.sh "$tmp/gen1" "$tmp/assembler.s" "$tmp/gen1.o"
tools/bootstrap_link_owner.sh oreasm "$tmp" gen2
tools/ore_assemble_with.sh "$tmp/gen2" "$tmp/assembler.s" "$tmp/gen2.o"
tools/make_host_heap.sh "$tmp/heap-gen2.o" --with "$tmp/gen2" "$(hash "$tmp/gen2")"
tools/make_host_vfs.sh "$tmp/vfs-gen2.o" --with "$tmp/gen2" "$(hash "$tmp/gen2")"
cmp -s "$tmp/vfs.o" "$tmp/vfs-gen2.o" || { echo 'ORE VFS library object fixed point failed' >&2; exit 1; }
cmp -s "$tmp/free_raw.o" "$tmp/heap-gen2.o" || { echo 'ORE region-library object fixed point failed' >&2; exit 1; }
cmp -s "$tmp/gen1.o" "$tmp/gen2.o" || { echo 'ORE object fixed point failed; no seed produced' >&2; exit 1; }
[ "$(hash seed/obecir)" = "$compiler" ] && [ "$(hash seed/orelink)" = "$linker" ] && [ "$(sources)" = "$source" ] || {
    echo 'pinned seed or source changed during enrollment' >&2; exit 1; }
mkdir "$tmp/bundle"
cp "$tmp/gen2" "$tmp/bundle/oreasm"; chmod 755 "$tmp/bundle/oreasm"
{
    echo OREASM-SEED-V2; echo target=darwin-arm64
    echo "predecessor=$expected"; echo "compiler=$compiler"; echo "linker=$linker"
    echo "source_tree=$source"; echo "assembly=$asm"
    echo "stage0_object=$(hash "$tmp/gen0.o")"; echo "free_object=$(hash "$tmp/free_raw.o")"; echo "vfs_object=$(hash "$tmp/vfs.o")"
    echo "stage1_object=$(hash "$tmp/gen1.o")"; echo "stage2_object=$(hash "$tmp/gen2.o")"
    echo "binary=$(hash "$tmp/bundle/oreasm")"
} > "$tmp/bundle/oreasm.receipt"
tools/check_assembler_seed.sh "$tmp/bundle/oreasm" "$tmp/bundle/oreasm.receipt"
# Reserve destination atomically; a concurrent enrollment must not replace it.
mkdir "$dest" || exit 1
if ! mv "$tmp/bundle/oreasm" "$dest/oreasm" ||
   ! mv "$tmp/bundle/oreasm.receipt" "$dest/oreasm.receipt"; then
    rm -f "$dest/oreasm" "$dest/oreasm.receipt"; rmdir "$dest" || true; exit 1
fi
printf 'Enrolled candidate: %s\n' "$dest"
