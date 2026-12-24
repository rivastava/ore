#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# make_image.sh — build (or reuse) the cached ORE image-plan emitter binary
# and print its path on stdout (M10.5B).
#
# The image construction layer (stdlib/image.ore) decides every layout and
# placement fact of the boot image: the kernel image (core + page-table
# embed + geometry slots), the task image (bindings), and the final image
# (task-wiring slots + flash container). It consumes the machine plan emitted
# by machine.ore and emits a fully lowered IMAGEPLAN stream that
# tools/ore_mkimage.py executes mechanically.
#
# Usage: make_image.sh  ->  prints the path to the cached image emitter.
# Cache identity is owned by tools/ore_cache_key.sh (live transitive closure
# + this script + shims + seed); never the SHA256SUMS custody file.
set -u
cd "$(dirname "$0")/.." || exit 1

IMGBIN=build/machine_ore_image
if [ -n "${FAIL_IMAGE_LAYER:-}" ]; then
    echo "make_image: image layer disabled by FAIL_IMAGE_LAYER" >&2
    exit 1
fi
SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || exit 1
ASV=$(as -v </dev/null 2>&1 | head -1) || exit 1
LDV=$(ld -v 2>&1 | head -1) || exit 1
if [ -z "$SDKV" ] || [ -z "$ASV" ] || [ -z "$LDV" ]; then
    echo "make_image: toolchain version query failed" >&2; exit 1
fi
KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_image.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
if [ -x "$IMGBIN" ] && ./tools/ore_cache_key.sh --check build/machine_ore_image.key "$IMGBIN" "$KEY"; then
    echo "$IMGBIN"
    exit 0
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-img.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/ore.sh stdlib/image.ore "$SCRATCH/image.s" 2> "$SCRATCH/image.err"; then
    echo "make_image: image.ore build failed" >&2
    cat "$SCRATCH/image.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "make_image: no macOS SDK (xcrun)" >&2; exit 1; }
if ! tools/make_host_vfs.sh "$SCRATCH/vfs_host.o" 2> "$SCRATCH/vfs_host-as.err"; then
    echo "make: vfs host shim as failed" >&2
    exit 1
fi
if ! tools/make_host_heap.sh "$SCRATCH/free_raw_host.o" 2> "$SCRATCH/frh-as.err"; then
    echo "make: free_raw host shim as failed" >&2
    exit 1
fi
if ! ./tools/obj_ore.sh "$SCRATCH/image.s" "$SCRATCH/image.o" 2> "$SCRATCH/as.err"; then
    echo "make_image: ORE object path failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    exit 1
fi
if ! ./tools/ore_link.sh -e start -s "$SCRATCH/vfs_host.o" -s "$SCRATCH/free_raw_host.o" -o "$SCRATCH/image_ore" "$SCRATCH/image.o" 2> "$SCRATCH/ld.err"; then
    echo "make_image: ore_link failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    head -5 "$SCRATCH/ld.err" >&2
    exit 1
fi
mkdir -p build
cp "$SCRATCH/image_ore" build/.machine_ore_image.new || exit 1
mv build/.machine_ore_image.new "$IMGBIN" || exit 1
# Post-build key: the ore.sh compile above may have rebuilt the seed, so the
# stored key must describe the actual (post-build) inputs. Recompute live
# and record against the installed binary (hash binds installed bytes).
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_image.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
./tools/ore_cache_key.sh --record build/machine_ore_image.key "$IMGBIN" "$KEY" || exit 1
echo "$IMGBIN"