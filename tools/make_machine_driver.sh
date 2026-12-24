#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# make_machine_driver.sh — build (or reuse) the cached ORE machine-semantic
# driver and print its path on stdout.
#
# The single materializer for the driver binary: every construction path
# (tools/build_machine.sh, tools/build_kernel.sh) consumes this script's
# output. machine_diff.sh deliberately rebuilds its own copy — it is the
# differential oracle harness and stays self-contained.
#
# The driver binary is not byte-reproducible (Mach-O UUID/codesign), so the
# cache key binds the live behavior inputs via tools/ore_cache_key.sh
# (transitive closure + this script + authority.seed + shims + seed).
# A key mismatch forces a rebuild; nothing ever reuses a driver against
# different inputs.
set -u
cd "$(dirname "$0")/.." || exit 1

DRIVER=build/machine_ore
SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || exit 1
ASV=$(as -v </dev/null 2>&1 | head -1) || exit 1
LDV=$(ld -v 2>&1 | head -1) || exit 1
if [ -z "$SDKV" ] || [ -z "$ASV" ] || [ -z "$LDV" ]; then
    echo "make_machine_driver: toolchain version query failed" >&2; exit 1
fi
KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
DRIVER_KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_machine_driver.sh machine/authority.seed tools/free_raw_host.s tools/vfs_host.s) || exit 1
if [ -x "$DRIVER" ] && ./tools/ore_cache_key.sh --check build/machine_ore.key "$DRIVER" "$DRIVER_KEY"; then
    echo "$DRIVER"
    exit 0
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-mkd.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

if ! ./tools/ore.sh stdlib/machine.ore "$SCRATCH/machine.s" 2> "$SCRATCH/machine.err"; then
    echo "make_machine_driver: machine-semantic driver build failed" >&2
    cat "$SCRATCH/machine.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "make_machine_driver: no macOS SDK (xcrun)" >&2; exit 1; }
if ! ./tools/obj_ore.sh "$SCRATCH/machine.s" "$SCRATCH/machine.o" 2> "$SCRATCH/as.err"; then
    echo "make_machine_driver: ORE object path failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    exit 1
fi
if ! tools/make_host_heap.sh "$SCRATCH/free_raw_host.o" 2>"$SCRATCH/free_raw_host-as.err"; then
    echo "make_machine_driver: native heap adapter failed" >&2
    head -5 "$SCRATCH/free_raw_host-as.err" >&2
    exit 1
fi
if ! tools/make_host_vfs.sh "$SCRATCH/vfs_host.o" 2>"$SCRATCH/vfs_host-as.err"; then
    echo "make_machine_driver: VFS adapter failed" >&2
    head -5 "$SCRATCH/vfs_host-as.err" >&2
    exit 1
fi
if ! ./tools/ore_link.sh -e start -o "$SCRATCH/machine_ore" -s "$SCRATCH/free_raw_host.o" -s "$SCRATCH/vfs_host.o" "$SCRATCH/machine.o" 2> "$SCRATCH/ld.err"; then
    echo "make_machine_driver: ore_link failed" >&2
    head -5 "$SCRATCH/as.err" >&2
    head -5 "$SCRATCH/ld.err" >&2
    exit 1
fi
mkdir -p build
cp "$SCRATCH/machine_ore" build/.machine_ore.new || exit 1
mv build/.machine_ore.new "$DRIVER" || exit 1
# Post-build key: the ore.sh compile above may have rebuilt the seed, so the
# stored key must describe the actual (post-build) inputs. Recompute live
# and record against the installed binary (hash binds installed bytes).
DRIVER_KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_machine_driver.sh machine/authority.seed tools/free_raw_host.s tools/vfs_host.s) || exit 1
./tools/ore_cache_key.sh --record build/machine_ore.key "$DRIVER" "$DRIVER_KEY" || exit 1
echo "$DRIVER"
