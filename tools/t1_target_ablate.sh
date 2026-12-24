#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_target_ablate.sh — T1 destructive ablations for the target boundary.
#
# A1 bypass: restore the arity fact as a literal in its old owner
#    (ir.ore verifier reads 99 instead of target_abi_max_extern) — the
#    negative corpus (extern-9-args must reject) must go RED, proving the
#    new owner is load-bearing. Restored afterward.
# A2 leak reintroduction: hard-code a DIFFERENT AArch64 bound above the
#    boundary (ra_verify uses enc>=8 instead of target_enc_callee) — the
#    allocation corpus must go RED, proving the leak gate's bite. Restored.
set -u
cd "$(dirname "$0")/.." || exit 1

SEED=./seed/obecir
red=0

# --- A1: bypass ---
cp stdlib/ir.ore /tmp/t1abl_ir.orig
python3 - stdlib/ir.ore <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = 'if (np > target_abi_max_extern() || iarg_count(args) > target_abi_max_extern()) {'
assert s.count(old) == 1
s = s.replace(old, 'if (np > 99 || iarg_count(args) > 99) {')
open(p, 'w').write(s)
PYEOF
# rebuild a disposable mutant seed (installed seed untouched)
SCR="$(mktemp -d "${TMPDIR:-/tmp}/t1abl.XXXXXX")"
"$SEED" --backend reg --noopt stdlib/obec-ir.ore > "$SCR/m.s" 2>/dev/null
SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)"
as -arch arm64 -o "$SCR/m.o" "$SCR/m.s" 2>/dev/null
as -arch arm64 -o "$SCR/fr.o" tools/free_raw_host.s 2>/dev/null
as -arch arm64 -o "$SCR/vfs.o" tools/vfs_host.s 2>/dev/null
ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCR/mutant" "$SCR/m.o" "$SCR/fr.o" "$SCR/vfs.o" -lSystem -syslibroot "$SDK" 2>/dev/null
if "$SCR/mutant" --backend reg tests/errors/extern-9-args.ore > /dev/null 2>&1; then
    echo "A1 BYPASS: RED (9-arg extern accepted under literal bypass, must reject)"
    red=$((red+1))
else
    echo "A1 BYPASS: GREEN (unexpected — bypass did not flip the negative)"
fi
cp /tmp/t1abl_ir.orig stdlib/ir.ore
rm -rf "$SCR"

# --- A2: leak reintroduction ---
cp stdlib/regalloc.ore /tmp/t1abl_ra.orig
python3 - stdlib/regalloc.ore <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = '                if (target_enc_callee(enc) == 1) { ok = 1; }'
assert s.count(old) == 1
s = s.replace(old, '                var enc8 = enc;\n                if (enc8 >= 8) { ok = 1; }')
open(p, 'w').write(s)
PYEOF
./tools/ore.sh --run tests/s0_semantics.ore > /tmp/t1abl_s0.out 2>&1
if [ $? -ne 0 ] || ! diff -q /tmp/t1abl_s0.out tests/s0_semantics.expected > /dev/null; then
    echo "A2 LEAK: RED (hard-coded enc>=8 broke the corpus, must use target)"
    red=$((red+1))
else
    echo "A2 LEAK: GREEN (unexpected — leak did not break the corpus)"
fi
cp /tmp/t1abl_ra.orig stdlib/regalloc.ore
./tools/ore.sh --run tests/s0_semantics.ore 2>/dev/null | diff - tests/s0_semantics.expected > /dev/null && echo "RESTORED-GREEN"

if [ "$red" -eq 2 ]; then echo "TARGET-ABLATION PASS (2/2 RED then restored)"; exit 0; fi
echo "TARGET-ABLATION FAIL"; exit 1
