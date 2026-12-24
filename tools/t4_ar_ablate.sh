#!/bin/sh
# destructive ablation: archive integrity is load-bearing.
# Phase 1: neuter the member-hash check in orear_parse — a tampered archive
# must then verify OK, turning the gate's tamper negative RED.
# Phase 2: neuter the symbol lookup (always member 0) — resolve must then
# mis-resolve, turning the gate's resolve check RED.
# Restore byte-identically after each phase and show GREEN.
# Exit 0 iff RED-then-GREEN and the tree is restored.
set -u
cd "$(dirname "$0")/.." || exit 1
sha_before=$(shasum -a 256 stdlib/orear.ore | awk '{print $1}')
RED=0
pass() { echo "T4-AR-ABLATE-PASS $1"; }
fail() { echo "T4-AR-ABLATE-FAIL $1"; RED=1; }

# --- Phase 1: hash check neutered.
cp stdlib/orear.ore /tmp/t4ab_orear.ore
python3 - <<'PYEOF'
t = open('stdlib/orear.ore').read()
old = '''        if (orear_streq(orear_member_hash(m, idx), 0, 64, want, 0, 64) == 0) { orear_diag(m, "member hash mismatch"); return m; }'''
assert t.count(old) == 1
t = t.replace(old, '''        if (0 == 1) { orear_diag(m, "member hash mismatch"); return m; }''', 1)
open('stdlib/orear.ore','w').write(t)
print('neutered hash check')
PYEOF
ARBIN=$(./tools/make_ore_ar.sh) || { fail "ablate-rebuild"; }
python3 -c "
d = bytearray(open('/tmp/t4ar_lib.a','rb').read())
d[100] ^= 1
open('/tmp/t4ab_tamper.a','wb').write(d)
" && python3 tools/orear_unpack.py /tmp/t4ab_tamper.a /tmp/t4ab_tamper.proto 2>/dev/null
if "$ARBIN" verify /tmp/t4ab_tamper.proto >/dev/null 2>&1; then
  pass "ablate-hash-RED (tamper verifies with check neutered)"
else
  fail "ablate-hash-stayed-green"
fi
cp /tmp/t4ab_orear.ore stdlib/orear.ore
ARBIN=$(./tools/make_ore_ar.sh) || { fail "restore-rebuild"; }
if "$ARBIN" verify /tmp/t4ab_tamper.proto >/dev/null 2>&1; then
  fail "restore-hash-still-accepts"
else
  pass "restore-hash-GREEN"
fi

# --- Phase 2: lookup neutered (always member 0).
cp stdlib/orear.ore /tmp/t4ab_orear2.ore
python3 - <<'PYEOF'
t = open('stdlib/orear.ore').read()
old = '''fn orear_lookup(m: OreAr, s: str, na: int, nb: int) -> int {
    var si = orear_find_sym(m, s, na, nb);
    if (si < 0) { return 0 - 1; }
    return checked_read(m.s_mem, m.symcap, si);
}'''
assert t.count(old) == 1
t = t.replace(old, '''fn orear_lookup(m: OreAr, s: str, na: int, nb: int) -> int {
    var si = orear_find_sym(m, s, na, nb);
    if (si < 0) { return 0 - 1; }
    return 0;
}''', 1)
open('stdlib/orear.ore','w').write(t)
print('neutered lookup')
PYEOF
ARBIN=$(./tools/make_ore_ar.sh) || { fail "ablate2-rebuild"; }
if "$ARBIN" resolve /tmp/t4ar_lib2.proto _kdata > /tmp/t4ab_resolve.out 2>&1; then
  if grep -q "^data$" /tmp/t4ab_resolve.out; then
    fail "ablate-lookup-stayed-green"
  else
    pass "ablate-lookup-RED (resolve mis-resolves with lookup neutered)"
  fi
else
  fail "ablate-lookup-wrong-red"
fi
cp /tmp/t4ab_orear2.ore stdlib/orear.ore
ARBIN=$(./tools/make_ore_ar.sh) || { fail "restore2-rebuild"; }
if "$ARBIN" resolve /tmp/t4ar_lib2.proto _kdata > /tmp/t4ab_resolve2.out 2>&1; then
  if grep -q "^data$" /tmp/t4ab_resolve2.out; then pass "restore-lookup-GREEN"; else fail "restore-lookup-wrong"; fi
else
  fail "restore-lookup-rc"
fi

if [ "$(shasum -a 256 stdlib/orear.ore | awk '{print $1}')" = "$sha_before" ]; then
  pass "tree-restored"
else
  fail "tree-dirty"
fi
echo "T4-AR-ABLATE: RED=$RED"
if [ "$RED" != "0" ]; then exit 1; fi
exit 0
