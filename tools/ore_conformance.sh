#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Native policy for ordinary conformance. Shell only invokes tools and carries
# exact status/output; it never generates, edits or classifies source.
set -eu
cd "$(dirname "$0")/.."
if [ "$#" -eq 0 ]; then set -- run; fi
case "$1:$#" in run:1|replay:2|plan:3|generated:3|reduce:2) ;; *) echo 'usage: ore_conformance.sh run | replay CASE | plan SEED COUNT | generated SEED COUNT | reduce GENERATED-CASE' >&2; exit 2;; esac
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
owner=$(./tools/make_dev_owner.sh test)
run_case(){
  "$owner" conform-source "$1" >"$d/case.ore" || return 1
  rc=0; ./tools/ore.sh --exe "$d/case.ore" "$d/product" || rc=$?
  "$owner" conform-build "$1" "$rc" || return 1
  rc=0; "$d/product" >"$d/output" || rc=$?
  "$owner" conform-result "$1" "$rc" "$d/output"
}
case "$1" in
  plan) "$owner" conform-gen "$2" "$3"; exit;;
  replay) run_case "$2"; exit;;
  run) "$owner" conform-plan >"$d/plan";;
  generated) "$owner" conform-gen "$2" "$3" >"$d/plan";;
  reduce)
    # Reduce only known valid, passing cases, and prove they still pass.
    reduced=$("$owner" conform-reduce "$2") || exit 2
    run_case "$2" || exit 1
    cp "$d/output" "$d/before"
    run_case "$reduced" || exit 1
    "$owner" conform-reduction "$2" "$reduced" "$d/before" "$d/output"
    exit;;
esac
[ -s "$d/plan" ] || exit 1
: >"$d/receipt"
while IFS= read -r name;do
  run_case "$name" >"$d/row" || { cat "$d/row";exit 1; }
  cat "$d/row" >>"$d/receipt"
done <"$d/plan"
"$owner" conform-finish "$d/plan" "$d/receipt"
cat "$d/receipt"
