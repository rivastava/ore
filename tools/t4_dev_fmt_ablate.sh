#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_fmt_ablate.sh — DEV-05 ablation: the fail-closed lexer is load-bearing.
# Mutates the block-comment reject into a silent skip, runs the gate (must
# RED on neg-block), restores byte-identically, and re-proves the fast
# section. Never committed; never leaves the tree dirty. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
F=tools/ore_fmt.py
SHA0=$(shasum -a 256 "$F" | awk '{print $1}')
cp "$F" /tmp/ore_fmt_ablation.bak || exit 1
# Neuter: block comments silently skipped instead of loudly rejected.
if ! python3 - "$F" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = 'raise ValueError("%s:%d: block comments are not ORE (fail-closed)" % (path, line))'
assert s.count(old) == 1, "ablation anchor drifted"
s = s.replace(old, 'i += 2; continue')
open(p, "w").write(s)
PYEOF
then
    echo "T4-FMT-ABLATE: setup failed"; exit 1
fi
if sh tools/t4_dev_fmt_gate.sh >/tmp/fmt_ablate_red.txt 2>&1; then
    echo "T4-FMT-ABLATE-FAIL: gate GREEN with neutered lexer (ablation vacuous)"
    cp /tmp/ore_fmt_ablation.bak "$F"
    exit 1
else
    if grep -q "neg-block-accepted\|neg-block-wrong-reason" /tmp/fmt_ablate_red.txt; then
        echo "T4-FMT-ABLATE-PASS: gate RED on neutered lexer (fail-closed is load-bearing)"
    else
        echo "T4-FMT-ABLATE-FAIL: gate RED for the wrong reason:"; head -5 /tmp/fmt_ablate_red.txt
        cp /tmp/ore_fmt_ablation.bak "$F"
        exit 1
    fi
fi
cp /tmp/ore_fmt_ablation.bak "$F"
rm -f /tmp/ore_fmt_ablation.bak /tmp/fmt_ablate_red.txt
# shellcheck disable=SC2086
if [ "$(shasum -a 256 $F | awk '{print $1}')" != "$SHA0" ]; then
    echo "T4-FMT-ABLATE-FAIL: restore diverged"; exit 1
fi
if [ -n "$(git diff --stat -- tools/ore_fmt.py)" ]; then
    echo "T4-FMT-ABLATE-FAIL: tree dirty after restore"; exit 1
fi
echo "T4-FMT-ABLATE: restored byte-identical, tree clean"
exit 0
