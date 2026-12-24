#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Command execution, monotonic clock and disk I/O only; ORE owns sample
# admission, provenance, the T2 median/spread convention and ledger format.
set -eu
cd "$(dirname "$0")/.."
runs=5;ledger=bench/LEDGER-v2.tsv;runner="";mode=native
usage(){ echo "usage: ore_bench.sh [--runs N] [--ledger FILE] [--runner COMMAND] WORKLOAD..." >&2;exit 2; }
while [ "$#" -gt 0 ];do case "$1" in
 --runs|--ledger|--runner) [ "$#" -ge 2 ] || usage;case "$1" in --runs)runs=$2;;--ledger)ledger=$2;;--runner)runner=$2;mode=custom;;esac;shift 2;;
 --)shift;break;;-*)usage;;*)break;;esac;done
[ "$#" -gt 0 ] || usage
hash(){ rec=$(shasum -a 256 < "$1") || return 1;printf '%s\n' "${rec%% *}"; }
owner=$(./tools/make_dev_owner.sh metrics)
"$owner" runs "$runs" || exit 2
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ore-bench.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cp seed/.srcfp "$tmp/fp";bin=$(hash seed/obecir)
"$owner" ledger-header-v2 >"$tmp/header"
mkdir -p "$(dirname "$ledger")"
# Never truncate a concurrently created ledger or append to a foreign schema.
if [ ! -f "$ledger" ];then (set -C;cat "$tmp/header" >"$ledger") || [ -f "$ledger" ];fi
IFS= read -r header <"$ledger";[ "$header" = "$(cat "$tmp/header")" ] || { echo "ore_bench: wrong ledger header" >&2;exit 1; }
for SRC in "$@";do
  [ -f "$SRC" ] || { echo "ore_bench: no such workload: $SRC" >&2;exit 1; }
  export SRC
  src=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$SRC")
  observe(){ python3 tools/bench_transport.py observe "$mode" "$runner" "$src"; }
  observe > "$tmp/pre" || exit 1
  { IFS= read -r sig && IFS= read -r paths && IFS= read -r protocol && IFS= read -r chain; } <"$tmp/pre" || exit 1
  measure(){ python3 tools/bench_transport.py measure "$runs" "$@" || { echo "ore_bench: workload failed (no retry): $SRC" >&2;return 1; }; }
  image=-
  if [ "$mode" = native ];then
    measure ./tools/ore.sh --exe "$src" "$tmp/product" >"$tmp/build"
    [ -f "$tmp/product" ] && [ -x "$tmp/product" ] && [ ! -L "$tmp/product" ] || exit 1
    image=$(hash "$tmp/product")
    measure "$tmp/product" >"$tmp/run"
    [ "$(hash "$tmp/product")" = "$image" ] || exit 1
    phases='build run'
  else
    measure /bin/sh -c "$runner" >"$tmp/custom"; phases=custom
  fi
  observe > "$tmp/post" || exit 1
  cmp -s "$tmp/pre" "$tmp/post" && [ "$(hash seed/obecir)" = "$bin" ] && cmp -s seed/.srcfp "$tmp/fp" || { echo "ore_bench: inputs changed during measurement" >&2;exit 1; }
  : > "$tmp/rows";epoch=$(date +%s)
  for phase in $phases;do
    "$owner" bench-row-v2 "$tmp/fp" "$bin" "$epoch" "$SRC" "$sig" "$runs" "$tmp/$phase" "$phase" "$paths" "$protocol" "$chain" "$image" >>"$tmp/rows"
  done
  cat "$tmp/rows" >>"$ledger";cat "$tmp/rows"
done
