#!/bin/sh
# destructive ablation: the relocation table is load-bearing.
# Neutering rl_push (records nothing) must turn the link+run proof RED
# (placeholders stay zero -> wrong behavior), then restore byte-identically
# and show GREEN. Exit 0 iff RED-then-GREEN and the tree is restored.
set -u
cd "$(dirname "$0")/.." || exit 1
sha_before=$(shasum -a 256 stdlib/assembler.ore | awk '{print $1}')
RED=0
pass() { echo "T4-OBJ-ABLATE-PASS $1"; }
fail() { echo "T4-OBJ-ABLATE-FAIL $1"; RED=1; }
cp stdlib/assembler.ore /tmp/t4ab_asm.ore
python3 - <<'PYEOF'
t = open('stdlib/assembler.ore').read()
old = '''fn rl_push(a: Asm, sect: int, off: int, sym: int, rtype: int, pcrel: int, rlen: int) {
    var n = a.nrl;'''
assert t.count(old) == 1
t = t.replace(old, '''fn rl_push(a: Asm, sect: int, off: int, sym: int, rtype: int, pcrel: int, rlen: int) {
    // ABLATION: records dropped (restored below).
    if (a.nrl < 0) { return; }
    return;
    var n = a.nrl;''', 1)
open('stdlib/assembler.ore','w').write(t)
print('neutered rl_push')
PYEOF
# Rebuild assembler through the normal cache path, then link+run the corpus:
# with no relocations the placeholders survive linking, so exit != 42.
ASMBIN=$(./tools/make_assembler.sh) || { fail "ablate-rebuild"; }
if tools/ore.sh --asm tests/t4_macho/obj_prog.ore > /tmp/t4ab_prog.s 2>/dev/null && \
   "$ASMBIN" /tmp/t4ab_prog.s --obj > /tmp/t4ab.proto 2>/dev/null && \
   python3 tools/macho_pack.py /tmp/t4ab.proto /tmp/t4ab.o 2>/dev/null; then
  SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  as -arch arm64 -o /tmp/t4ab_prov.o tests/t4_macho/obj_provider.s 2>/dev/null
  if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o /tmp/t4ab_prog /tmp/t4ab.o /tmp/t4ab_prov.o -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    /tmp/t4ab_prog >/dev/null 2>&1; rc=$?
    if [ "$rc" = "42" ]; then fail "ablate-stayed-green (exit 42 without relocs)"; else pass "ablate-RED (exit=$rc without relocs)"; fi
  else
    pass "ablate-RED (link fails without relocs)"
  fi
else
  fail "ablate-build"
fi
cp /tmp/t4ab_asm.ore stdlib/assembler.ore
ASMBIN=$(./tools/make_assembler.sh) || { fail "restore-rebuild"; }
if tools/ore.sh --asm tests/t4_macho/obj_prog.ore > /tmp/t4ab_prog2.s 2>/dev/null && \
   sh tools/obj_ore.sh /tmp/t4ab_prog2.s /tmp/t4ab2.o 2>/dev/null; then
  SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o /tmp/t4ab_prog2 /tmp/t4ab2.o /tmp/t4ab_prov.o -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    /tmp/t4ab_prog2 >/dev/null 2>&1; rc=$?
    if [ "$rc" = "42" ]; then pass "restore-GREEN (exit 42)"; else fail "restore-wrong-exit=$rc"; fi
  else
    fail "restore-link"
  fi
else
  fail "restore-build"
fi
if [ "$(shasum -a 256 stdlib/assembler.ore | awk '{print $1}')" = "$sha_before" ]; then
  pass "tree-restored"
else
  fail "tree-dirty"
fi
echo "T4-OBJ-ABLATE: RED=$RED"
if [ "$RED" != "0" ]; then exit 1; fi
exit 0
