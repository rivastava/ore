#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d);trap 'rm -rf "$d"' EXIT
sh tools/ore_conformance.sh run >"$d/run"
printf 'CONFORMANCE-PASS branch\nCONFORMANCE-PASS call\nCONFORMANCE-PASS loop\n' >"$d/want";cmp "$d/run" "$d/want"
sh tools/ore_conformance.sh replay call >"$d/one"
printf 'CONFORMANCE-PASS call\n' >"$d/want";cmp "$d/one" "$d/want"
if sh tools/ore_conformance.sh replay unknown >"$d/no" 2>&1;then exit 1;fi
if sh tools/ore_conformance.sh replay "$(printf 'branch\ncall')" >"$d/no" 2>&1;then exit 1;fi
sh tools/ore_conformance.sh plan 7 3 >"$d/plan"
sh tools/ore_conformance.sh plan 7 3 >"$d/again";cmp "$d/plan" "$d/again"
printf 'gen:7:0:8\ngen:7:1:1\ngen:7:2:2\n' >"$d/want";cmp "$d/plan" "$d/want"
sh tools/ore_conformance.sh generated 7 3 >"$d/generated"
sed 's/^/CONFORMANCE-PASS /' "$d/plan" >"$d/want";cmp "$d/generated" "$d/want"
sh tools/ore_conformance.sh replay gen:7:1:1 >"$d/one"
printf 'CONFORMANCE-PASS gen:7:1:1\n' >"$d/want";cmp "$d/one" "$d/want"
sh tools/ore_conformance.sh reduce gen:7:2:2 >"$d/reduced"
printf 'CONFORMANCE-PASS gen:7:2:2\nCONFORMANCE-PASS gen:7:2:0\nCONFORMANCE-REDUCTION-PASS gen:7:2:2 -> gen:7:2:0\n' >"$d/want";cmp "$d/reduced" "$d/want"
if sh tools/ore_conformance.sh plan 7 33 >"$d/no" 2>&1;then exit 1;fi
if sh tools/ore_conformance.sh reduce gen:7:0:0 >"$d/no" 2>&1;then exit 1;fi
owner=$(./tools/make_dev_owner.sh test)
"$owner" conform-source gen:7:0:8 >"$d/source"
"$owner" conform-source gen:7:0:8 >"$d/source2";cmp "$d/source" "$d/source2"
"$owner" conform-source gen:8:0:1 >"$d/different"
if cmp -s "$d/source" "$d/different";then exit 1;fi
printf '99999\n' >"$d/wrong"
if "$owner" conform-result gen:7:0:8 0 "$d/wrong" >"$d/no" 2>&1;then exit 1;fi
if "$owner" conform-build gen:7:0:8 1 >"$d/no" 2>&1;then exit 1;fi
if "$owner" conform-finish "$d/plan" "$d/one" >"$d/no" 2>&1;then exit 1;fi
echo 'T4-CONFORMANCE: fixed suite, deterministic generated suite, named replay and positive reduction passed'
