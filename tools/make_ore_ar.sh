#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# make_ore_ar.sh — build (or reuse) the cached ORE archive-driver binary from
# stdlib/ore_ar_main.ore and print its path on stdout.
#
# The single materializer for the archive driver: construction and gates
# consume this script's output. All archive semantics live in
# stdlib/orear.ore; tools/orear_pack.py / orear_unpack.py are mechanical
# hex codecs only. Cache identity is owned by tools/ore_cache_key.sh
# (live transitive closure + this script + shims + seed); never the
# SHA256SUMS custody file.
set -u
cd "$(dirname "$0")/.." || exit 1

ARBIN=build/machine_ore_ar
SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || exit 1
ASV=$(as -v </dev/null 2>&1 | head -1) || exit 1
LDV=$(ld -v 2>&1 | head -1) || exit 1
if [ -z "$SDKV" ] || [ -z "$ASV" ] || [ -z "$LDV" ]; then
    echo "make_ore_ar: toolchain version query failed" >&2; exit 1
fi
KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_ore_ar.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
if [ -x "$ARBIN" ] && ./tools/ore_cache_key.sh --check build/machine_ore_ar.key "$ARBIN" "$KEY"; then
    echo "$ARBIN"
    exit 0
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-ar.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/ore.sh stdlib/ore_ar_main.ore "$SCRATCH/ore_ar.s" 2> "$SCRATCH/ore_ar.err"; then
    echo "make_ore_ar: ORE archive driver build failed" >&2
    cat "$SCRATCH/ore_ar.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "make_ore_ar: no macOS SDK (xcrun)" >&2; exit 1; }
if ! tools/make_host_vfs.sh "$SCRATCH/vfs_host.o" 2> "$SCRATCH/vfs_host-as.err"; then
    echo "make: vfs host shim as failed" >&2
    exit 1
fi
if ! tools/make_host_heap.sh "$SCRATCH/free_raw_host.o" 2> "$SCRATCH/frh-as.err"; then
    echo "make: free_raw host shim as failed" >&2
    exit 1
fi
if ! ./tools/obj_ore.sh "$SCRATCH/ore_ar.s" "$SCRATCH/ore_ar.o" 2> "$SCRATCH/as.err"; then
    echo "make_ore_ar: ORE object path failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    exit 1
fi
if ! ./tools/ore_link.sh -e start -s "$SCRATCH/vfs_host.o" -s "$SCRATCH/free_raw_host.o" -o "$SCRATCH/ore_ar" "$SCRATCH/ore_ar.o" 2> "$SCRATCH/ld.err"; then
    echo "make_ore_ar: ore_link failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    head -5 "$SCRATCH/ld.err" >&2
    exit 1
fi
mkdir -p build
cp "$SCRATCH/ore_ar" build/.machine_ore_ar.new || exit 1
mv build/.machine_ore_ar.new "$ARBIN" || exit 1
# Post-build key: the ore.sh compile above may have rebuilt the seed, so the
# stored key must describe the actual (post-build) inputs. Recompute live
# and record against the installed binary (hash binds installed bytes).
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_ore_ar.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
./tools/ore_cache_key.sh --record build/machine_ore_ar.key "$ARBIN" "$KEY" || exit 1
echo "$ARBIN"
