#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_span_snapshot.sh — T1 source-span snapshot gate (DEV-11/SOV-085).
#
# Pins the DEV-11 spine: every lowered function carries its definition-site
# span (file:line:col), zero instructions are unknown, multi-file identity
# resolves to real files, and representative frontend errors carry the
# enclosing function site. Goldens live beside the corpus in tests/t1/.
#
#   --dump-spans goldens: tests/t1/<name>.spansnap
#   frontend-error goldens: tests/t1/<name>.stderr (exact bytes, rc != 0)
#
# Exit 0 = green, 1 = red with first mismatch.
set -u
cd "$(dirname "$0")/.." || exit 1

SEED=./seed/obecir
fail=0
snap() { # $1 = test path (no ext), runs --dump-spans vs golden
    out=$("$SEED" --backend reg --noopt "tests/t1/$1.ore" --dump-spans 2>&1)
    if [ "$out" != "$(cat "tests/t1/$1.spansnap")" ]; then
        echo "SPAN-SNAPSHOT FAIL: $1 (--dump-spans differs from golden)"
        fail=1
    else
        echo "SPAN-SNAPSHOT PASS: $1"
    fi
}
errcase() { # $1 = test path: must fail with golden stderr
    out=$("$SEED" --backend reg "tests/t1/$1.ore" 2>&1 >/dev/null)
    rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "SPAN-SNAPSHOT FAIL: $1 accepted (must reject)"
        fail=1
        return
    fi
    if [ "$out" != "$(cat "tests/t1/$1.stderr")" ]; then
        echo "SPAN-SNAPSHOT FAIL: $1 (stderr differs from golden)"
        fail=1
    else
        echo "SPAN-SNAPSHOT PASS: $1 (rejects with located diagnostic)"
    fi
}

snap span_ok
snap span_multi
errcase span_err_undef
errcase span_err_init
errcase span_err_staticassert

# no unknown spans anywhere in the positive corpus (nonzero unknown count;
# the rendering always contains the literal word in `unknown=0`)
if "$SEED" --backend reg --noopt tests/t1/span_ok.ore --dump-spans 2>/dev/null | grep -q 'unknown=[1-9]'; then
    echo "SPAN-SNAPSHOT FAIL: unknown spans in span_ok"
    fail=1
fi
if "$SEED" --backend reg --noopt tests/t1/span_multi.ore --dump-spans 2>/dev/null | grep -q 'unknown=[1-9]'; then
    echo "SPAN-SNAPSHOT FAIL: unknown spans in span_multi"
    fail=1
fi

# multi-file identity: the included file must appear with its real path
if ! "$SEED" --backend reg --noopt tests/t1/span_multi.ore --dump-spans 2>/dev/null | grep -q 'tests/t1/span_inc.ore'; then
    echo "SPAN-SNAPSHOT FAIL: include file identity missing"
    fail=1
fi

if [ "$fail" -eq 0 ]; then echo "SPAN-SNAPSHOT ALL PASS"; fi
exit "$fail"
