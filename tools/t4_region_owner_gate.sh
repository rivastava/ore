#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Production host-region ownership, not a host-as mirror or closure signature.
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d "${TMPDIR:-/tmp}/ore-region-owner.XXXXXX")
trap 'rm -rf "$d"' EXIT
# Prove the actual production executable contains the required owned ABI;
# nm is an independent observation, not an object constructor.
tools/ore.sh --exe tests/t1/r2_func.ore "$d/program"
nm -gU "$d/program" >"$d/symbols"
for sym in arena_create arena_alloc arena_destroy arena_destroy_blocks slab_ctl_create slab_ctl_alloc slab_ctl_free slab_ctl_owns slab_ctl_destroy heap_realloc heap_memalign heap_usable_size heap_nfail heap_census_print; do
    awk -v name="_$sym" '$NF==name{n++}END{exit n!=1}' "$d/symbols"
done
"$d/program" >"$d/result"
[ "$(grep -c '^R2-FUNC-OK passes=$' "$d/result")" = 1 ]
count=$(grep -A1 '^R2-FUNC-OK passes=$' "$d/result" | tail -1 | tr -d ' \r')
[ "$count" = 18 ] && ! grep -q 'FAIL' "$d/result"
# Exact hosted R1 ownership and count/size semantics, separate from R2.
tools/ore.sh --run tests/t4_host/heap_policy.ore >"$d/heap-result"
grep -Fxq 'ORE-HOST-HEAP-POLICY-PASS' "$d/heap-result"
cp "$d/program" "$d/prior"
if FAIL_ORE_REGION=1 tools/ore.sh --exe tests/t1/r2_func.ore "$d/program" >"$d/negative" 2>&1; then
    echo 'region gate: disabling the production owner did not stop publication' >&2; exit 1
fi
grep -Fq 'make_host_heap: native region owner disabled by FAIL_ORE_REGION' "$d/negative"
cmp -s "$d/program" "$d/prior"
printf '%s\n' 'ORE-SHARED-REGION-OWNER-PASS'
