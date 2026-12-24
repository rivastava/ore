#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The installed policy links its successor, which must independently
# accept its own executable before replacing the bootstrap copy.
set -eu
cd "$(dirname "$0")/.."
dir=$(mktemp -d "$PWD/seed/.orelink.XXXXXX")
trap 'rm -rf "$dir"' EXIT
tools/check_boot_anchors.sh --with-assembler
tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt
seed/obecir --backend reg stdlib/ore_link_main.ore > "$dir/main.s"
tools/ore_assemble_with.sh seed/oreasm "$dir/main.s" "$dir/main.o"
tools/make_host_heap.sh "$dir/free_raw.o"
tools/make_host_vfs.sh "$dir/vfs.o"
tools/bootstrap_link_owner.sh orelink "$dir" bootstrap
[ "$("$dir/predecessor-output" --link-policy version)" = ORELINK-PLAN-2 ] || { echo 'candidate does not own layout plan v2' >&2; exit 1; }
tools/ore_link_bound.sh "$dir/predecessor-output" -e start -s "$dir/free_raw.o" -s "$dir/vfs.o" -o "$dir/orelink" "$dir/main.o"
[ "$("$dir/orelink" --link-policy version)" = ORELINK-PLAN-2 ] || exit 1
result=$("$dir/orelink" --link-policy verify start "$dir/orelink" "$dir/main.o" --shims "$dir/free_raw.o" "$dir/vfs.o")
[ "$result" = 'ORELINK VERIFIED' ] || exit 1
# Update only the successor linker row, leaving all other custody entries
# byte-for-byte untouched. Failure never signs the compiler or stdlib anew.
sum=$(shasum -a 256 < "$dir/orelink"); sum=${sum%% *}
awk -v h="$sum" '$2=="seed/orelink"{n++; print h "  seed/orelink";next} {print}
    END{if(n!=1)exit 1}' seed/SHA256SUMS > "$dir/custody"
mv "$dir/orelink" seed/orelink
mv "$dir/custody" seed/SHA256SUMS
tools/check_boot_anchors.sh --with-assembler
