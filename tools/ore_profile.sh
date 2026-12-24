#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Mechanical capture of compiler stdout and hash observations. ORE parses
# the compiler's actual PERF block and checks schema, provenance and replay.
set -eu
cd "$(dirname "$0")/.."
seed=./seed/obecir
usage(){ echo "usage: ore_profile.sh capture SOURCE OUT | check PROFILE [SOURCE]" >&2; exit 2; }
need(){ [ -f "$1" ] || { echo "ore_profile: no such file: $1" >&2; exit 2; }; }
hash(){ rec=$(shasum -a 256 < "$1") || return 1; printf '%s\n' "${rec%% *}"; }
case "${1:-}" in
capture) [ "$#" -eq 3 ] || usage; src=$2; out=$3; need "$src";;
check) [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage; need "$2"; src=${3:-}; if [ "$#" -eq 3 ];then need "$3";fi;;
*) usage;;
esac
owner=$(./tools/make_dev_owner.sh metrics)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ore-prof.XXXXXX")
part=
trap 'rm -rf "$tmp"; if [ -n "$part" ];then rm -f "$part";fi' EXIT
cp seed/.srcfp "$tmp/fp"
bin=$(hash "$seed")
if [ -n "$src" ]; then
  sig=$(hash "$src")
  "$seed" --backend reg --dump-perf "$src" >"$tmp/dump"
  [ "$(hash "$src")" = "$sig" ] || { echo "ore_profile: source changed during capture" >&2;exit 1; }
fi
if [ "$1" = capture ];then
  part=$(mktemp "$out.tmp.XXXXXX")
  "$owner" capture "$tmp/fp" "$bin" "$sig" "$tmp/dump" >"$part"
else
  if [ -n "$src" ];then "$owner" check "$tmp/fp" "$bin" "$2" "$sig" "$tmp/dump"
  else "$owner" check "$tmp/fp" "$bin" "$2";fi
fi
[ "$(hash "$seed")" = "$bin" ] && cmp -s seed/.srcfp "$tmp/fp" || { echo "ore_profile: STALE seed during capture/check" >&2; exit 1; }
if [ "$1" = capture ];then mv -f "$part" "$out";part=;echo "profile: captured $out"
else echo "profile: OK $2";fi
