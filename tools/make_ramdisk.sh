#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# make_ramdisk.sh — build (or reuse) the cached ORE ramdisk emitter binary
# and print its path on stdout (M10.5D).
#
# The ramdisk representation (ore-ramdisk-v1 archive layout, #include closure
# walk, _sources/_task_argv/_argvN label layout) is ORE-owned: it is defined
# in stdlib/ramdisk.ore. Every construction path (tools/build_machine.sh,
# tools/boot_selfhost.sh) emits the blob assembly fragment through this single
# emitter and only writes the ORE-emitted bytes to a file.
#
# Usage: make_ramdisk.sh  ->  prints the path to the cached ramdisk emitter.
# Cache identity is owned by tools/ore_cache_key.sh (live transitive closure
# + this script + shims + seed); never the SHA256SUMS custody file.
set -u
cd "$(dirname "$0")/.." || exit 1

# FAIL_RAMDISK=1 (test hook): make the ORE ramdisk emitter unavailable so the
# no-fallback proof can assert canonical construction hard-fails without it.
if [ -n "${FAIL_RAMDISK:-}" ]; then
    echo "make_ramdisk: ramdisk layer disabled by FAIL_RAMDISK" >&2
    exit 1
fi

RDBIN=build/machine_ore_ramdisk
SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || exit 1
ASV=$(as -v </dev/null 2>&1 | head -1) || exit 1
LDV=$(ld -v 2>&1 | head -1) || exit 1
if [ -z "$SDKV" ] || [ -z "$ASV" ] || [ -z "$LDV" ]; then
    echo "make_ramdisk: toolchain version query failed" >&2; exit 1
fi
KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_ramdisk.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
if [ -x "$RDBIN" ] && ./tools/ore_cache_key.sh --check build/machine_ore_ramdisk.key "$RDBIN" "$KEY"; then
    echo "$RDBIN"
    exit 0
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-rd.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/ore.sh stdlib/ramdisk.ore "$SCRATCH/ramdisk.s" 2> "$SCRATCH/ramdisk.err"; then
    echo "make_ramdisk: ramdisk.ore build failed" >&2
    cat "$SCRATCH/ramdisk.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "make_ramdisk: no macOS SDK (xcrun)" >&2; exit 1; }
if ! tools/make_host_vfs.sh "$SCRATCH/vfs_host.o" 2> "$SCRATCH/vfs_host-as.err"; then
    echo "make: vfs host shim as failed" >&2
    exit 1
fi
if ! tools/make_host_heap.sh "$SCRATCH/free_raw_host.o" 2> "$SCRATCH/frh-as.err"; then
    echo "make: free_raw host shim as failed" >&2
    exit 1
fi
if ! ./tools/obj_ore.sh "$SCRATCH/ramdisk.s" "$SCRATCH/ramdisk.o" 2> "$SCRATCH/as.err"; then
    echo "make_ramdisk: ORE object path failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    exit 1
fi
if ! ./tools/ore_link.sh -e start -s "$SCRATCH/vfs_host.o" -s "$SCRATCH/free_raw_host.o" -o "$SCRATCH/ramdisk_ore" "$SCRATCH/ramdisk.o" 2> "$SCRATCH/ld.err"; then
    echo "make_ramdisk: ore_link failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    head -5 "$SCRATCH/ld.err" >&2
    exit 1
fi
mkdir -p build
cp "$SCRATCH/ramdisk_ore" build/.machine_ore_ramdisk.new || exit 1
mv build/.machine_ore_ramdisk.new "$RDBIN" || exit 1
# Post-build key: the ore.sh compile above may have rebuilt the seed, so the
# stored key must describe the actual (post-build) inputs. Recompute live
# and record against the installed binary (hash binds installed bytes).
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_ramdisk.sh tools/free_raw_host.s tools/vfs_host.s) || exit 1
./tools/ore_cache_key.sh --record build/machine_ore_ramdisk.key "$RDBIN" "$KEY" || exit 1
echo "$RDBIN"