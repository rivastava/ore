#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# ore_cache_key.sh — the single owner of construction cache identity.
#
# Modes (always run with the ore/ root as cwd; every make_*.sh cds there first):
#   KEY=$(ORE_CACHE_EXTRA=... ./tools/ore_cache_key.sh <builder> [extras...])
#       prints the live behavior key over:
#       - every stdlib/*.ore, sorted byte-wise (LC_ALL=C): the transitive
#         #include closure of each construction source is a subset, so the
#         glob is a future-proof superset. Explicit per-file lists were
#         rejected: adding an #include without updating a KEY line reopens
#         the exact stale hole this helper closes.
#       - tools/ore.sh (compilation driver logic for the .s inputs),
#       - this helper itself (key-mechanism self-versioning: a helper edit
#         that narrows the input set forces one fail-safe mass rebuild,
#         never silent hits),
#       - the builder script itself (its rename/flag/link logic shapes outputs),
#       - the given extras (host shims linked into the binary, conf,
#         machine/authority.seed),
#       - seed/obecir (the live compiler binary whose behavior emits the .s),
#       - $ORE_CACHE_EXTRA (ambient toolchain facts the scripts cannot see:
#         macOS SDK version, `as`/`ld` versions — required, never empty).
#       Fails loudly (nonzero + names the file) on any missing/unreadable
#       input, hash failure, or empty key. seed/SHA256SUMS is deliberately
#       NEVER consulted: it is a custody artifact rewritten mid-build by
#       ore.sh rebuild_seed, so keying on it binds a stale read on the exact
#       invocation that changes it.
#   ./tools/ore_cache_key.sh --check <keyfile> <artifact> <livekey>
#       exit 0 iff the keyfile's recorded KEY equals <livekey> AND its
#       recorded BIN_SHA equals the live artifact hash (a tampered or
#       truncated cache never hits). Any mismatch, missing, or malformed
#       keyfile is a miss (nonzero), never an error.
#   ./tools/ore_cache_key.sh --record <keyfile> <artifact> <key>
#       atomically installs "KEY\nBIN_SHA\n" (temp file + same-dir rename).
#       Call AFTER installing the artifact: the recorded hash then binds the
#       installed bytes, and install order is always binary-before-provenance
#       (a kill window is consistent-or-stale, never falsely fresh).
set -u
export LC_ALL=C
mode="key"
if [ "${1:-}" = "--check" ] || [ "${1:-}" = "--record" ]; then
    mode="$1"
    shift
fi
if [ "$mode" = "--check" ]; then
    # $1 = keyfile, $2 = artifact, $3 = live key.
    [ $# -eq 3 ] || exit 1
    [ -f "$1" ] || exit 1
    [ -f "$2" ] || exit 1
    [ "$(sed -n '1p' "$1")" = "$3" ] || exit 1
    [ -n "$3" ] || exit 1
    live=$(shasum -a 256 < "$2") || exit 1; live=${live%% *}
    [ -n "$live" ] || exit 1
    [ "$(sed -n '2p' "$1")" = "$live" ] || exit 1
    exit 0
fi
if [ "$mode" = "--record" ]; then
    # $1 = keyfile, $2 = artifact, $3 = key.
    [ $# -eq 3 ] || { echo "ore_cache_key: usage: ore_cache_key.sh --record <keyfile> <artifact> <key>" >&2; exit 1; }
    [ -f "$2" ] || { echo "ore_cache_key: missing artifact: $2" >&2; exit 1; }
    [ -n "$3" ] || { echo "ore_cache_key: refusing to record empty key" >&2; exit 1; }
    h=$(shasum -a 256 < "$2") || { echo "ore_cache_key: hash failed: $2" >&2; exit 1; }
    h=${h%% *}
    [ -n "$h" ] || { echo "ore_cache_key: hash failed: $2" >&2; exit 1; }
    t=$(mktemp "$1.XXXXXX") || exit 1
    trap 'rm -f "$t"' EXIT
    { echo "$3"; echo "$h"; } > "$t" || { echo "ore_cache_key: keyfile write failed: $1" >&2; exit 1; }
    mv -f "$t" "$1" || { echo "ore_cache_key: keyfile install failed: $1" >&2; exit 1; }
    exit 0
fi
# default mode: compute the live key. $1 = builder script, rest = extras.
[ $# -ge 1 ] || { echo "ore_cache_key: usage: ORE_CACHE_EXTRA=... ore_cache_key.sh <builder-script> [extras...]" >&2; exit 1; }
[ -n "${ORE_CACHE_EXTRA:-}" ] || { echo "ore_cache_key: ORE_CACHE_EXTRA unset (must name toolchain inputs)" >&2; exit 1; }
# The constructor cannot use a tool it is in the process of building to
# decide that tool's freshness. This narrowly scoped genesis check is host-side.
manifest=$(mktemp "${TMPDIR:-/tmp}/ore-key.XXXXXX") || exit 1
trap 'rm -f "$manifest"' EXIT
fp=$(tools/seed_fingerprint.sh) || exit 1
printf 'ORE-OWNER-3\000%s\000%s\000' "$fp" "$ORE_CACHE_EXTRA" > "$manifest" || exit 1
for f in tools/ore_cache_key.sh "$@" seed/obecir; do
    [ -r "$f" ] || { echo "ore_cache_key: missing/unreadable input: $f" >&2; exit 1; }
    h=$(shasum -a 256 < "$f") || exit 1
    printf '%s\000%s\000' "$f" "${h%% *}" >> "$manifest" || exit 1
done
h=$(shasum -a 256 < "$manifest") || exit 1
printf '%s' "${h%% *}"
