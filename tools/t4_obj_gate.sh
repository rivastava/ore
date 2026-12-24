#!/bin/sh
# object gate: ORE-owned Mach-O writer proofs (TOOL-01).
# Positive: writer unit (layout pins + rejects) MATCHES.
# Oracle: packed .o parses under otool/nm exactly like a host-as object
# (reloc families 2/3/4/0, symbol classes, section flags).
# Production: the sovereign link step binds the ORE object (ore_link.sh
# verifies the link set with ORE-decided facts, host `ld` only binds bytes).
# Raw `ld` remains as an explicit oracle parity check, never production.
# Negative: malformed protocol is rejected by the packer; determinism holds.
# T4.3a3: link-boundary enforcement (duplicate/entry/non-object rejects +
# single-prelude-owner rule) with the exact ore_link diagnostics.
# Exit 0 iff ALL checks pass. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-OBJ-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-OBJ-FAIL $1"; }
RED=0

# 1. Writer unit (layout pins + in-ORE reject paths).
if tools/ore.sh --run tests/t4_macho/macho_writer_unit.ore >/tmp/t4obj_unit.out 2>/tmp/t4obj_unit.err; then
  if grep -q "T4-MACHO-UNIT-OK" /tmp/t4obj_unit.out; then pass "writer-unit"; else fail "writer-unit-no-OK"; fi
else
  fail "writer-unit-rc"; head -5 /tmp/t4obj_unit.out
fi

# 2. Pack to bytes (declared total enforced).
if python3 tools/macho_pack.py /tmp/t4obj_unit.out /tmp/t4obj_ore.o 2>/tmp/t4obj_pack.err; then
  if python3 - /tmp/t4obj_ore.o <<'PYDATA'
import struct, sys
with open(sys.argv[1], "rb") as obj:
    obj.seek(392)
    sys.exit(0 if obj.read(16) == struct.pack("<QQ", 4, 0x1122334455667788) else 1)
PYDATA
  then pass "pack"; else fail "writer-addend-or-payload"; fi
else
  fail "pack"; head -3 /tmp/t4obj_pack.err
fi

# 3. Oracle shape: 3 text relocs (types 2,3,4) + 1 data UNSIGNED.
if otool -r /tmp/t4obj_ore.o 2>/dev/null | grep -q "00000004.*2" && \
   otool -r /tmp/t4obj_ore.o 2>/dev/null | grep -q "00000008.*3" && \
   otool -r /tmp/t4obj_ore.o 2>/dev/null | grep -q "0000000c.*4" && \
   otool -r /tmp/t4obj_ore.o 2>/dev/null | grep -q "Relocation information (__DATA"; then
  pass "oracle-reloc-shape"
else
  fail "oracle-reloc-shape"; otool -r /tmp/t4obj_ore.o 2>&1 | head -12
fi

# 4. Oracle symbols: extdef _foo/_mydata, undef _bar.
if nm -m /tmp/t4obj_ore.o 2>/dev/null | grep -q "(__TEXT,__text) external _foo" && \
   nm -m /tmp/t4obj_ore.o 2>/dev/null | grep -q "(__DATA,__data) external _mydata" && \
   nm -m /tmp/t4obj_ore.o 2>/dev/null | grep -q "(undefined) external _bar"; then
  pass "oracle-symbols"
else
  fail "oracle-symbols"; nm -m /tmp/t4obj_ore.o 2>&1 | head -5
fi

# 5. Sovereign link binds the ORE object (undef _bar resolved from oracle bar.o).
# Raw `ld` is the oracle parity check on the same set (both must agree).
printf '.globl _bar\n_bar:\n    ret\n' > /tmp/t4obj_bar.s
if as -arch arm64 -o /tmp/t4obj_bar.o /tmp/t4obj_bar.s 2>/dev/null; then
  SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if sh tools/ore_link.sh -e foo -o /tmp/t4obj_prog /tmp/t4obj_ore.o /tmp/t4obj_bar.o 2>/tmp/t4obj_ld.err; then
    pass "ore-link-binds-ore-object"
  else
    fail "ore-link-binds-ore-object"; head -4 /tmp/t4obj_ld.err
  fi
  if ld -arch arm64 -platform_version macos 26.0 26.1 -e _foo -o /tmp/t4obj_prog_oracle /tmp/t4obj_ore.o /tmp/t4obj_bar.o -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    pass "oracle-ld-parity"
  else
    fail "oracle-ld-parity"
  fi
else
  fail "oracle-bar-assemble"
fi

# 6. Packer rejects malformed protocol (mechanical boundary is loud).
printf 'MACHO 4\nzzzz\n' > /tmp/t4obj_bad.proto
if python3 tools/macho_pack.py /tmp/t4obj_bad.proto /tmp/t4obj_bad.o 2>/dev/null; then
  fail "packer-accepted-garbage"
else
  pass "packer-rejects-garbage"
fi
printf 'MACHO 2\n00\n' > /tmp/t4obj_short.proto
if python3 tools/macho_pack.py /tmp/t4obj_short.proto /tmp/t4obj_short.o 2>/dev/null; then
  fail "packer-accepted-short"
else
  pass "packer-rejects-short-count"
fi

# 8. T4.1b real-program proof: ORE object from a real compiler-emitted
# program vs host-as object, link, and run.
if tools/ore.sh --asm tests/t4_macho/obj_prog.ore > /tmp/t4obj_prog.s 2>/tmp/t4obj_prog.err; then
  pass "corpus-asm"
else
  fail "corpus-asm"; head -3 /tmp/t4obj_prog.err
fi
if sh tools/obj_ore.sh /tmp/t4obj_prog.s /tmp/t4obj_prog_ore.o 2>/tmp/t4obj_ore.err; then
  pass "corpus-obj"
else
  fail "corpus-obj"; head -3 /tmp/t4obj_ore.err
fi
if as -arch arm64 -o /tmp/t4obj_prog_host.o /tmp/t4obj_prog.s 2>/dev/null; then
  pass "corpus-host-asm"
else
  fail "corpus-host-asm"
fi
if python3 tools/t4_obj_diff.py /tmp/t4obj_prog_ore.o /tmp/t4obj_prog_host.o >/tmp/t4obj_diff.out 2>&1; then
  pass "corpus-diff-$(head -1 /tmp/t4obj_diff.out)"
else
  fail "corpus-diff"; head -6 /tmp/t4obj_diff.out
fi
as -arch arm64 -o /tmp/t4obj_prov.o tests/t4_macho/obj_provider.s 2>/dev/null
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
if sh tools/ore_link.sh -e start -o /tmp/t4obj_run_ore /tmp/t4obj_prog_ore.o /tmp/t4obj_prov.o 2>/tmp/t4obj_ld.err && \
   ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o /tmp/t4obj_run_host /tmp/t4obj_prog_host.o /tmp/t4obj_prov.o -lSystem -syslibroot "$SDKS" 2>/dev/null; then
  /tmp/t4obj_run_ore >/dev/null 2>&1; orc=$?
  /tmp/t4obj_run_host >/dev/null 2>&1; hrc=$?
  if [ "$orc" = "42" ] && [ "$hrc" = "42" ]; then
    pass "corpus-linkrun-42"
  else
    fail "corpus-linkrun (ore=$orc host=$hrc want 42)"
  fi
else
  fail "corpus-link"; head -3 /tmp/t4obj_ld.err
fi

# 9. Object-mode negatives: unsupported families fail loudly with cause.
if ./build/machine_ore_asm tests/t4_macho/cbnz_undef_neg.s --obj >/dev/null 2>/tmp/t4obj_neg1.err; then
  fail "neg-cbnz-accepted"
else
  if grep -q "object mode: cbz to undefined symbol unsupported\|object mode: cbnz to undefined symbol unsupported" /tmp/t4obj_neg1.err; then pass "neg-cbnz-reject"; else fail "neg-cbnz-wrong-reason"; head -2 /tmp/t4obj_neg1.err; fi
fi
if ./build/machine_ore_asm tests/t4_macho/adr_cross_neg.s --obj >/dev/null 2>/tmp/t4obj_neg2.err; then
  fail "neg-adr-accepted"
else
  if grep -q "object mode: adr across sections unsupported" /tmp/t4obj_neg2.err; then pass "neg-adr-reject"; else fail "neg-adr-wrong-reason"; head -2 /tmp/t4obj_neg2.err; fi
fi
if ./build/machine_ore_asm tests/t4_macho/bcond_undef_neg.s --obj >/dev/null 2>/tmp/t4obj_neg3.err; then
  fail "neg-bcond-accepted"
else
  if grep -q "object mode: b.cond to undefined symbol unsupported" /tmp/t4obj_neg3.err; then pass "neg-bcond-reject"; else fail "neg-bcond-wrong-reason"; head -2 /tmp/t4obj_neg3.err; fi
fi

# 10. FPCR encoder pin (T3 startup contract needs it on every path):
# msr/mrs fpcr assemble to the oracle bytes on the absolute path.
printf 'msr fpcr, x2\nmrs x3, fpcr\nret\n' > /tmp/t4obj_fpcr.s
if ./build/machine_ore_asm /tmp/t4obj_fpcr.s 0x40000000 > /tmp/t4obj_fpcr.proto 2>/dev/null && \
   grep -q "02441bd5" /tmp/t4obj_fpcr.proto && grep -q "03443bd5" /tmp/t4obj_fpcr.proto; then
  pass "fpcr-oracle-bytes"
else
  fail "fpcr-oracle-bytes"
fi

# 11b. Link-boundary enforcement (T4.3a3): ore_link.sh decides, ld binds.
# Duplicate-defined external -> loud reject naming the symbol (single-
# prelude-owner rule: two whole-program objects never link silently).
printf '.globl _dup\n_dup:\n    ret\n' > /tmp/t4obj_dup1.s
printf '.globl _dup\n_dup:\n    ret\n' > /tmp/t4obj_dup2.s
if as -arch arm64 -o /tmp/t4obj_dup1.o /tmp/t4obj_dup1.s 2>/dev/null && \
   as -arch arm64 -o /tmp/t4obj_dup2.o /tmp/t4obj_dup2.s 2>/dev/null; then
  if sh tools/ore_link.sh -e dup -o /tmp/t4obj_dup_out /tmp/t4obj_dup1.o /tmp/t4obj_dup2.o 2>/tmp/t4obj_dup.err; then
    fail "link-dup-accepted"
  else
    if grep -q "duplicate-defined" /tmp/t4obj_dup.err; then pass "link-dup-reject"; else fail "link-dup-wrong-reason"; head -3 /tmp/t4obj_dup.err; fi
  fi
else
  fail "link-dup-oracle-assemble"
fi
# Missing entry -> loud reject naming the entry (never a silent default).
if sh tools/ore_link.sh -e no_such_entry_xyz -o /tmp/t4obj_noentry_out /tmp/t4obj_bar.o 2>/tmp/t4obj_noentry.err; then
  fail "link-noentry-accepted"
else
  if grep -q "entry _no_such_entry_xyz" /tmp/t4obj_noentry.err; then pass "link-noentry-reject"; else fail "link-noentry-wrong-reason"; head -3 /tmp/t4obj_noentry.err; fi
fi
# Non-object input -> loud reject (magic-checked, never passed to ld).
printf 'not a mach-o object\n' > /tmp/t4obj_notobj.o
if sh tools/ore_link.sh -e bar -o /tmp/t4obj_notobj_out /tmp/t4obj_notobj.o 2>/tmp/t4obj_notobj.err; then
  fail "link-notobj-accepted"
else
  if grep -q "not a 64-bit Mach-O object" /tmp/t4obj_notobj.err; then pass "link-notobj-reject"; else fail "link-notobj-wrong-reason"; head -3 /tmp/t4obj_notobj.err; fi
fi

# 11. Determinism: identical bytes across runs.
if tools/ore.sh --run tests/t4_macho/macho_writer_unit.ore >/tmp/t4obj_unit2.out 2>/tmp/t4obj_unit2.err && \
   python3 tools/macho_pack.py /tmp/t4obj_unit2.out /tmp/t4obj_ore2.o 2>/dev/null && \
   cmp -s /tmp/t4obj_ore.o /tmp/t4obj_ore2.o; then
  pass "deterministic-bytes"
else
  fail "deterministic-bytes"
fi

echo "T4-OBJ: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ] || [ "$RED" != "0" ]; then exit 1; fi
exit 0
