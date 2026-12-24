#!/bin/sh
# destructive ablation: the FFI verifier guards are load-bearing.
# Phase 1: neuter the V128-extern-argument reject — the v128arg negative
# must then compile (gate RED), proving the T3 vector ABI freeze holds
# the FFI boundary only through this check.
# Phase 2: neuter the >8-extern-args reject — the many-args negative must
# then compile (gate RED), proving the AAPCS64 arity rule is enforced.
# Restore byte-identically after each phase and show GREEN.
# Exit 0 iff RED-then-GREEN and the tree is restored.
set -u
cd "$(dirname "$0")/.." || exit 1
sha_before=$(shasum -a 256 stdlib/ir.ore | awk '{print $1}')
RED=0
pass() { echo "T4-FFI-ABLATE-PASS $1"; }
fail() { echo "T4-FFI-ABLATE-FAIL $1"; RED=1; }

# --- Phase 1: V128-extern reject neutered.
cp stdlib/ir.ore /tmp/t4ab_ir.ore
python3 - <<'PYEOF'
t = open('stdlib/ir.ore').read()
old = 'if (isextern == 1 && front_is_vec128_ty(f.vty[av]) == 1) {'
assert t.count(old) == 1
t = t.replace(old, 'if (isextern == 1 && front_is_vec128_ty(f.vty[av]) == 2) {', 1)
open('stdlib/ir.ore','w').write(t)
print('neutered v128-extern reject')
PYEOF
if tools/ore.sh --asm tests/errors/s3-r11-v128arg-neg.ore >/dev/null 2>&1; then
  pass "ablate-v128-RED (V128 extern accepted with check neutered)"
else
  fail "ablate-v128-stayed-rejecting"
fi
cp /tmp/t4ab_ir.ore stdlib/ir.ore
if tools/ore.sh --asm tests/errors/s3-r11-v128arg-neg.ore >/dev/null 2>&1; then
  fail "restore-v128-still-accepts"
else
  pass "restore-v128-GREEN"
fi

# --- Phase 2: arity reject neutered.
cp stdlib/ir.ore /tmp/t4ab_ir2.ore
python3 - <<'PYEOF'
t = open('stdlib/ir.ore').read()
old = 'if (np > target_abi_max_extern() || iarg_count(args) > target_abi_max_extern()) {'
assert t.count(old) == 1
t = t.replace(old, 'if (np > 64000 || iarg_count(args) > 64000) {', 1)
open('stdlib/ir.ore','w').write(t)
print('neutered arity reject')
PYEOF
if tools/ore.sh --asm tests/errors/s3-r11-many-args-neg.ore >/dev/null 2>&1; then
  pass "ablate-arity-RED (9-arg extern accepted with check neutered)"
else
  fail "ablate-arity-stayed-rejecting"
fi
cp /tmp/t4ab_ir2.ore stdlib/ir.ore
if tools/ore.sh --asm tests/errors/s3-r11-many-args-neg.ore >/dev/null 2>&1; then
  fail "restore-arity-still-accepts"
else
  pass "restore-arity-GREEN"
fi

if [ "$(shasum -a 256 stdlib/ir.ore | awk '{print $1}')" = "$sha_before" ]; then
  pass "tree-restored"
else
  fail "tree-dirty"
fi
echo "T4-FFI-ABLATE: RED=$RED"
if [ "$RED" != "0" ]; then exit 1; fi
exit 0
