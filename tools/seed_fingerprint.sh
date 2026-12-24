#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Construction/genesis inputs. The seed compiler must be bound SEPARATELY:
# including its output in its own source identity would never reach a fixed point.
set -eu
cd "$(dirname "$0")/.."
export LC_ALL=C
case "${1:-compile}" in compile|enroll) mode=${1:-compile};; *) exit 2;; esac
tmp=$(mktemp "${TMPDIR:-/tmp}/ore-fingerprint.XXXXXX"); trap 'rm -f "$tmp"' EXIT
record(){ [ -r "$2" ] || { echo "ore fingerprint: missing $2" >&2; return 1; }
    printf '%s\000%s\000' "$1" "$2" >> "$tmp"; }
for f in stdlib/*.ore tools/ore.sh tools/seed_fingerprint.sh tools/ore_link.sh tools/ore_link_bound.sh \
    tools/ore_ld_transport.sh tools/bootstrap_link_owner.sh tools/rebuild_orelink.sh tools/make_assembler.sh \
    tools/obj_ore.sh tools/ore_assemble_with.sh tools/macho_pack.py tools/ore_limit.py tools/ore_cache_key.sh \
    tools/enroll_assembler_seed.sh tools/install_assembler_seed.sh tools/check_assembler_seed.sh tools/check_boot_anchors.sh \
    tools/free_raw_host.s tools/heap_primitives_host.s tools/make_host_heap.sh tools/vfs_host.s tools/vfs_host_primitives.s tools/make_host_vfs.sh tools/clock_host.s tools/dev_stdout_host.s seed/orelink; do record "$f" "$f"; done
if [ "$mode" = compile ]; then
    record seed/oreasm seed/oreasm; record seed/oreasm.receipt seed/oreasm.receipt
fi
sdk=$(xcrun --sdk macosx --show-sdk-path)
version=$(xcrun --sdk macosx --show-sdk-version)
printf 'sdk-version\000%s\000' "$version" >> "$tmp"
for tool in as ld clang; do
    path=$(xcrun --sdk macosx --find "$tool");record "xcode:$tool" "$path"
done
for tool in as ld python3 xcrun; do path=$(command -v "$tool");record "invoked:$tool" "$path";done
for f in "$sdk"/usr/lib/libSystem.tbd "$sdk"/usr/lib/system/*.tbd; do
    record "sdk:${f#"$sdk"/}" "$f"
done
# Batch reads without changing the ordered name/NUL/digest/NUL protocol.
# Only the SDK version is a literal. Every other value is read afresh.
python3 - "$tmp" "$mode" <<'PYHASH'
import hashlib
import sys
from pathlib import Path
fields = Path(sys.argv[1]).read_bytes().split(b'\0')
if fields.pop() or len(fields) % 2:
    sys.exit("malformed fingerprint input")
result = hashlib.sha256(b'ORE-CONSTRUCTION-3\0' + sys.argv[2].encode() + b'\0')
for name, value in zip(fields[::2], fields[1::2]):
    if name != b'sdk-version':
        digest = hashlib.sha256()
        with open(value, 'rb') as source:
            for chunk in iter(lambda: source.read(1024 * 1024), b''):
                digest.update(chunk)
        value = digest.hexdigest().encode()
    result.update(name + b'\0' + value + b'\0')
print(result.hexdigest())
PYHASH
