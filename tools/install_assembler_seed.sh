#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Explicit fresh installation only. No overwrite, network or automatic
# committing. An interrupted pair is unusable: the receipt is installed last.
set -eu
[ "$#" = 1 ] || { echo 'usage: install_assembler_seed.sh REVIEWED_BUNDLE' >&2; exit 2; }
case "$1" in /*) from=$1;; *) from="$PWD/$1";; esac
cd "$(dirname "$0")/.."
tools/check_boot_anchors.sh
tools/check_assembler_seed.sh "$from/oreasm" "$from/oreasm.receipt"
[ ! -e seed/oreasm ] && [ ! -L seed/oreasm ] && [ ! -e seed/oreasm.receipt ] && [ ! -L seed/oreasm.receipt ] || {
    echo 'seed path already occupied; refusing to replace it' >&2; exit 1; }
awk '$2=="seed/oreasm" || $2=="seed/oreasm.receipt" {exit 1}' seed/SHA256SUMS || {
    echo 'unexpected preexisting assembler custody rows; reconcile manually' >&2; exit 1; }
tmp=$(mktemp -d "$PWD/seed/.oreasm-install.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
cp "$from/oreasm" "$tmp/oreasm"; chmod 755 "$tmp/oreasm"
cp "$from/oreasm.receipt" "$tmp/oreasm.receipt"
tools/check_assembler_seed.sh "$tmp/oreasm" "$tmp/oreasm.receipt"
# A correctly formed bundle from a different source/anchor pair is not
# an installation candidate for this checkout.
hash(){ sum=$(shasum -a 256 <"$1");printf '%s\n' "${sum%% *}"; }
[ "$(head -n 1 "$tmp/oreasm.receipt")" = OREASM-SEED-V2 ] || { echo 'fresh installation requires V2 enrollment' >&2; exit 1; }
for key in compiler linker source_tree; do
    case "$key" in compiler) want=$(hash seed/obecir);; linker) want=$(hash seed/orelink);; source_tree) want=$(tools/seed_fingerprint.sh enroll);; esac
    grep -Fxq "$key=$want" "$tmp/oreasm.receipt" || { echo "enrollment provenance differs: $key" >&2;exit 1; }
done
tools/make_host_heap.sh "$tmp/free_raw.o" --with "$tmp/oreasm" "$(hash "$tmp/oreasm")"
tools/make_host_vfs.sh "$tmp/vfs.o" --with "$tmp/oreasm" "$(hash "$tmp/oreasm")"
for key in compiler linker source_tree free_object vfs_object; do
    case "$key" in compiler) want=$(hash seed/obecir);; linker) want=$(hash seed/orelink);; source_tree) want=$(tools/seed_fingerprint.sh enroll);; free_object) want=$(hash "$tmp/free_raw.o");; vfs_object) want=$(hash "$tmp/vfs.o");; esac
    grep -Fxq "$key=$want" "$tmp/oreasm.receipt" || { echo "enrollment provenance differs: $key" >&2;exit 1; }
done
# Hardlink creation is atomic and fails if someone concurrently installs.
ln "$tmp/oreasm" seed/oreasm || exit 1
if ! ln "$tmp/oreasm.receipt" seed/oreasm.receipt; then
    echo 'receipt installation failed; inspect the incomplete pair before retrying' >&2; exit 1
fi
tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt
# Append only this new pair; do not bless unrelated drift in the historical
# compiler/linker/stdlib custody manifest.
cat seed/SHA256SUMS > "$tmp/custody"
shasum -a 256 seed/oreasm seed/oreasm.receipt >> "$tmp/custody"
mv "$tmp/custody" seed/SHA256SUMS
tools/check_boot_anchors.sh --with-assembler
echo 'Installed local ORE assembler seed; no branch or release was changed.'
