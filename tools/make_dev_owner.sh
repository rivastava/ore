#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Materialize a native developer-tool owner. Host shims supply I/O only.
set -eu
cd "$(dirname "$0")/.."
dir="$PWD/build"
mkdir -p "$dir"
case "${1:-}" in
    build) owner=ore_build_policy; entry=tools/build_rules_main.ore
        set -- tools/build_rules.ore "$entry";;
    lint) owner=ore_lint_policy; entry=tools/lint_main.ore
        set -- tools/dev_lex.ore tools/lint_rules.ore "$entry";;
    fmt) owner=ore_fmt_policy; entry=tools/fmt_main.ore
        set -- tools/dev_lex.ore tools/fmt_rules.ore tools/dev_stdout_host.s "$entry";;
    pkg) owner=ore_pkg_policy; entry=tools/pkg_main.ore
        set -- tools/dev_lex.ore tools/pkg_rules.ore tools/pkg_graph.ore "$entry";;
    boot) owner=ore_boot_proof; entry=tools/boot_proof_main.ore
        set -- tools/dev_lex.ore tools/boot_rules.ore tools/dev_stdout_host.s "$entry";;
    metrics) owner=ore_metrics_policy; entry=tools/metrics_main.ore
        set -- tools/dev_lex.ore tools/metrics_rules.ore tools/dev_stdout_host.s "$entry";;
    doc) owner=ore_doc_policy; entry=tools/doc_main.ore
        set -- tools/dev_lex.ore tools/doc_rules.ore "$entry";;
    manifest) owner=ore_manifest_policy; entry=tools/manifest_main.ore
        set -- tools/dev_lex.ore tools/pkg_rules.ore "$entry";;
    debug) owner=ore_debug_policy; entry=tools/debug_main.ore
        set -- tools/dev_lex.ore tools/doc_rules.ore tools/debug_rules.ore "$entry";;
    test) owner=ore_test_policy; entry=tools/test_main.ore
        set -- tools/dev_lex.ore tools/metrics_rules.ore tools/test_rules.ore "$entry";;
    *) echo "usage: make_dev_owner.sh build|lint|fmt|pkg|boot|metrics|doc|manifest|debug|test" >&2; exit 2;;
esac
bin="$dir/$owner"
keyfile="$bin.key"
sdk=$(xcrun --sdk macosx --show-sdk-version)
asv=$(as -v -o /dev/null </dev/null 2>&1 | head -n 1)
ldv=$(ld -v 2>&1 | head -n 1)
[ -n "$sdk" ] && [ -n "$asv" ] && [ -n "$ldv" ] || exit 1
export ORE_CACHE_EXTRA="sdk=$sdk as=$asv ld=$ldv"
get_key() {
    ./tools/ore_cache_key.sh tools/make_dev_owner.sh "$@" \
        tools/ore_link.sh tools/ore_ld_transport.sh tools/ore_link_bound.sh tools/check_boot_anchors.sh \
        tools/obj_ore.sh tools/make_assembler.sh \
        tools/macho_pack.py tools/free_raw_host.s tools/vfs_host.s
}
key=$(get_key "$@")
if [ -x "$bin" ] && ./tools/ore_cache_key.sh --check "$keyfile" "$bin" "$key"; then
    printf '%s\n' "$bin"
    exit 0
fi
tmp=$(mktemp -d "$dir/.$owner.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
./tools/ore.sh "$entry" "$tmp/main.s"
./tools/obj_ore.sh "$tmp/main.s" "$tmp/main.o"
tools/make_host_heap.sh "$tmp/free_raw.o"
tools/make_host_vfs.sh "$tmp/vfs.o"
if [ "$owner" = ore_fmt_policy ] || [ "$owner" = ore_boot_proof ] || [ "$owner" = ore_metrics_policy ]; then
    ./tools/obj_ore.sh tools/dev_stdout_host.s "$tmp/stdout.o"
    ./tools/ore_link.sh -e start -s "$tmp/free_raw.o" -s "$tmp/vfs.o" \
        -s "$tmp/stdout.o" -o "$tmp/product" "$tmp/main.o"
else
    ./tools/ore_link.sh -e start -s "$tmp/free_raw.o" -s "$tmp/vfs.o" \
        -o "$tmp/product" "$tmp/main.o"
fi
# Do not install the product of a changing source/toolchain snapshot.
# A legitimate seed rebuild warrants a new invocation, not a relabel.
after=$(get_key "$@")
[ "$key" = "$after" ] || { echo "make_dev_owner: inputs changed during build" >&2; exit 1; }
mv -f "$tmp/product" "$bin"
./tools/ore_cache_key.sh --record "$keyfile" "$bin" "$key"
printf '%s\n' "$bin"
