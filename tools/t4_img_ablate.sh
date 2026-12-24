#!/bin/sh
# destructive ablation: the ORE page-count derivation is load-bearing.
# Phase 1 (input-dependence): two different task syms yield different pt.s
# (the split follows the artifact, not a constant).
# Phase 2 (neuter): force TEP=KEP=1 in derive_exec_pages -> pt.s changes
# (gate RED), proving the tables consume the derivation.
# Restore byte-identically (pt.s identical) -> GREEN.
# Exit 0 iff RED-then-GREEN and the tree is restored.
set -u
cd "$(dirname "$0")/.." || exit 1
sha_before=$(shasum -a 256 stdlib/machine.ore | awk '{print $1}')
RED=0
pass() { echo "T4-IMG-ABLATE-PASS $1"; }
fail() { echo "T4-IMG-ABLATE-FAIL $1"; RED=1; }
SCRATCH=/tmp/t4img_ab
rm -rf "$SCRATCH"; mkdir -p "$SCRATCH"
DRIVER=$(./tools/make_machine_driver.sh) || { fail "driver-build"; exit 1; }
CONF=machine/machine-demo.conf

# Fixture syms: hand-written .s assembled by the production assembler.
cat > "$SCRATCH/t1.s" <<'EOF'
.section __TEXT,__text
.globl _f
_f:
    ret
.p2align 12
ore_data_zone:
.section __DATA,__data
.globl _ore_argc_data
_ore_argc_data: .quad 0
EOF
cat > "$SCRATCH/t2.s" <<'EOF'
.section __TEXT,__text
.globl _f
_f:
    ret
.p2align 13
ore_data_zone:
.section __DATA,__data
.globl _ore_argc_data
_ore_argc_data: .quad 0
EOF
cat > "$SCRATCH/k.s" <<'EOF'
.section __TEXT,__text
.globl _vectors
_vectors:
    ret
.p2align 12
.section __DATA,__data
.globl _current
_current: .quad 0
EOF
cp "$CONF" "$SCRATCH/fixture.conf"
python3 - "$SCRATCH/fixture.conf" <<'PYEOF'
import re, sys
p = sys.argv[1]
t = open(p).read()
open(p, "w").write(re.sub(r"(memory\.exec_page_count\s*=\s*)(\d+)", r"\g<1>1", t, count=1))
PYEOF
CONF_FIX="$SCRATCH/fixture.conf"
if ! ./tools/asm_ore.sh "$SCRATCH/t1.s" "$SCRATCH/t1.bin" 0x40800000 --symbols > "$SCRATCH/t1.syms" 2>/dev/null; then fail "fixture-asm"; exit 1; fi
if ! ./tools/asm_ore.sh "$SCRATCH/t2.s" "$SCRATCH/t2.bin" 0x40800000 --symbols > "$SCRATCH/t2.syms" 2>/dev/null; then fail "fixture-asm"; exit 1; fi
if ! ./tools/asm_ore.sh "$SCRATCH/k.s" "$SCRATCH/k.bin" 0x40000000 --symbols > "$SCRATCH/k.syms" 2>/dev/null; then fail "fixture-asm"; exit 1; fi

# Phase 1: different task artifacts -> different splits.
if ! "$DRIVER" "$CONF_FIX" exec-pages "$SCRATCH/t1.syms" "$SCRATCH/k.syms" > "$SCRATCH/ep1.txt" 2>/dev/null; then fail "phase1-query"; exit 1; fi
if ! "$DRIVER" "$CONF_FIX" exec-pages "$SCRATCH/t2.syms" "$SCRATCH/k.syms" > "$SCRATCH/ep2.txt" 2>/dev/null; then fail "phase1-query"; exit 1; fi
if [ "$(cat "$SCRATCH/ep1.txt")" != "$(cat "$SCRATCH/ep2.txt")" ]; then
  pass "ablate-input-dependence ($(cat "$SCRATCH/ep1.txt") vs $(cat "$SCRATCH/ep2.txt"))"
else
  fail "ablate-input-independent"
fi

# Phase 2: neuter the derivation (constant 1,1) -> pt.s must change.
if ! "$DRIVER" "$CONF_FIX" pagetables "$SCRATCH/t1.syms" "$SCRATCH/k.syms" > "$SCRATCH/pt_base.s" 2>/dev/null; then fail "phase2-baseline"; exit 1; fi
cp stdlib/machine.ore /tmp/t4ab_machine.ore
python3 - <<'PYEOF'
t = open('stdlib/machine.ore').read()
old = '''fn derive_exec_pages(m: Machine, tpath: str, kpath: str, out: ptr) -> int {'''
assert t.count(old) == 1
t = t.replace(old, '''fn derive_exec_pages(m: Machine, tpath: str, kpath: str, out: ptr) -> int {
    // ABLATION: fixed split, distinct from the derived (1,1) (restored below).
    checked_write(out, 2, 0, 7);
    checked_write(out, 2, 1, 7);
    return 0;
    var _dead = tpath;''', 1)
open('stdlib/machine.ore','w').write(t)
print('neutered derive_exec_pages')
PYEOF
DRIVER2=$(./tools/make_machine_driver.sh) || { fail "ablate-rebuild"; cp /tmp/t4ab_machine.ore stdlib/machine.ore; exit 1; }
if "$DRIVER2" "$CONF_FIX" pagetables "$SCRATCH/t1.syms" "$SCRATCH/k.syms" > "$SCRATCH/pt_neut.s" 2>"$SCRATCH/neut.err"; then
  fail "ablate-should-have-failed-stale-check"
else
  if grep -q "stale" "$SCRATCH/neut.err"; then
    pass "ablate-RED (cross-check rejects neutered constants)"
  else
    fail "ablate-neutered-wrong-reason"; head -2 "$SCRATCH/neut.err"
  fi
fi
# With the scratch literal patched to the neutered value, tables must differ.
python3 - "$SCRATCH/fixture.conf" "$SCRATCH/conf_fix2.conf" <<'PYEOF'
import re, sys
t = open(sys.argv[1]).read()
open(sys.argv[2], "w").write(re.sub(r"(memory\.exec_page_count\s*=\s*)(\d+)", r"\g<1>7", t, count=1))
PYEOF
if "$DRIVER2" "$SCRATCH/conf_fix2.conf" pagetables "$SCRATCH/t1.syms" "$SCRATCH/k.syms" > "$SCRATCH/pt_neut.s" 2>/dev/null && ! cmp -s "$SCRATCH/pt_base.s" "$SCRATCH/pt_neut.s"; then
  pass "ablate-RED (pt.s changes with derivation neutered)"
else
  fail "ablate-stayed-identical"
fi
cp /tmp/t4ab_machine.ore stdlib/machine.ore
DRIVER3=$(./tools/make_machine_driver.sh) || { fail "restore-rebuild"; exit 1; }
if ! "$DRIVER3" "$CONF_FIX" pagetables "$SCRATCH/t1.syms" "$SCRATCH/k.syms" > "$SCRATCH/pt_rest.s" 2>/dev/null; then fail "restore-run"; exit 1; fi
if cmp -s "$SCRATCH/pt_base.s" "$SCRATCH/pt_rest.s"; then
  pass "restore-GREEN (pt.s byte-identical)"
else
  fail "restore-differs"
fi
# --- Phase 3: link-time duplicate check neutered (always pass) ---
# Overlapping members must then link-check clean (RED below), proving the
# no-silent-duplicate policy is enforced by this check and nothing else.
if [ ! -f /tmp/t4ar_main.proto ]; then
  echo "T4-IMG-SKIP linkcheck-ablation (run t4_ar_gate first for fixtures)"
else
cp /tmp/t4ar_main.proto /tmp/t4ab_dup.proto
ARBIN_LC=$(./tools/make_ore_ar.sh) || { fail "ablate-lc-rebuild"; exit 1; }
if "$ARBIN_LC" linkcheck /tmp/t4ar_main.proto /tmp/t4ab_dup.proto >/dev/null 2>&1; then
  fail "ablate-lc-precond-broken"
else
  pass "ablate-precond (duplicate rejected before neuter)"
fi
cp stdlib/ore_ar_main.ore /tmp/t4ab_orear.ore
sha_ar_before=$(shasum -a 256 stdlib/ore_ar_main.ore | awk '{print $1}')
python3 - <<'PYEOF'
lines = open('stdlib/ore_ar_main.ore').read().split('\n')
n = sum(1 for l in lines if l.strip() == 'if (dup == 1) {')
assert n == 1, n
lines = [l.replace('if (dup == 1) {', 'if (0 == 1) {', 1) if l.strip() == 'if (dup == 1) {' else l for l in lines]
open('stdlib/ore_ar_main.ore','w').write('\n'.join(lines))
print('neutered linkcheck dup reject')
PYEOF
ARBIN_LC2=$(./tools/make_ore_ar.sh) || { fail "ablate-lc-rebuild"; cp /tmp/t4ab_orear.ore stdlib/ore_ar_main.ore; exit 1; }
if "$ARBIN_LC2" linkcheck /tmp/t4ar_main.proto /tmp/t4ab_dup.proto >/dev/null 2>&1; then
  pass "ablate-RED (duplicate accepted with check neutered)"
else
  fail "ablate-still-rejects"
fi
cp /tmp/t4ab_orear.ore stdlib/ore_ar_main.ore
ARBIN_LC3=$(./tools/make_ore_ar.sh) || { fail "restore-lc-rebuild"; exit 1; }
if "$ARBIN_LC3" linkcheck /tmp/t4ar_main.proto /tmp/t4ab_dup.proto >/dev/null 2>&1; then
  fail "restore-still-accepts"
else
  pass "restore-GREEN (duplicate rejected again)"
fi
if [ "$(shasum -a 256 stdlib/ore_ar_main.ore | awk '{print $1}')" = "$sha_ar_before" ]; then
  pass "tree-restored-ar"
else
  fail "tree-dirty-ar"
fi
fi
if [ "$(shasum -a 256 stdlib/machine.ore | awk '{print $1}')" = "$sha_before" ]; then
  pass "tree-restored"
else
  fail "tree-dirty"
fi
echo "T4-IMG-ABLATE: RED=$RED"
if [ "$RED" != "0" ]; then exit 1; fi
exit 0
