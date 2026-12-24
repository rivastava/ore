#!/bin/sh
# archive gate: ORE-owned static archives (TOOL-02).
# Positive: library unit MATCHES; driver create/verify/list/resolve/extract;
# two-member consumer links and runs with exit 42.
# Negative: dup member/symbol, bad hex/name, tamper, truncate, bad magic,
# member-not-found all rejected with cause. Exit 0 iff ALL green.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-AR-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-AR-FAIL $1"; }

# 1. Library unit (round-trip + all rejects).
if tools/ore.sh --run tests/t4_macho/orear_unit.ore >/tmp/t4ar_unit.out 2>/tmp/t4ar_unit.err; then
  if grep -q "T4-OREAR-OK" /tmp/t4ar_unit.out && grep -q "T4-OREAR-EMIT-OK" /tmp/t4ar_unit.out; then
    pass "unit"
  else
    fail "unit-no-sentinel"; head -5 /tmp/t4ar_unit.out
  fi
else
  fail "unit-rc"; head -5 /tmp/t4ar_unit.err
fi

# 2. Driver binary present.
ARBIN=$(./tools/make_ore_ar.sh) || { fail "driver-build"; ARBIN=""; }
[ -n "$ARBIN" ] && pass "driver-build"

# 3. Two-member consumer: main (ORE program, undef _kdata) + data member
# (defines _kdata = 35). 35 + 7 = 42 exercises member extraction and
# cross-member binding through the archive index.
if tools/ore.sh --asm tests/t4_macho/ar_main.ore > /tmp/t4ar_main.s 2>/dev/null; then
  pass "consumer-asm"
else
  fail "consumer-asm"
fi
ASMBIN=$(./tools/make_assembler.sh)
if "$ASMBIN" /tmp/t4ar_main.s --obj > /tmp/t4ar_main.proto 2>/dev/null && \
   "$ASMBIN" tests/t4_macho/ar_data.s --obj > /tmp/t4ar_data.proto 2>/dev/null; then
  pass "consumer-obj"
else
  fail "consumer-obj"
fi

# 4. Create + verify + list + resolve.
if "$ARBIN" create main=/tmp/t4ar_main.proto data=/tmp/t4ar_data.proto >/tmp/t4ar_lib.out 2>/tmp/t4ar_lib.err; then
  if grep -q "^OREAR " /tmp/t4ar_lib.out && grep -q "^OREAMEM 2" /tmp/t4ar_lib.out; then
    pass "create"
  else
    fail "create-proto"; head -3 /tmp/t4ar_lib.out
  fi
else
  fail "create-rc"; head -3 /tmp/t4ar_lib.err
fi
if python3 tools/orear_pack.py /tmp/t4ar_lib.out /tmp/t4ar_lib.a 2>/dev/null && \
   python3 tools/orear_unpack.py /tmp/t4ar_lib.a /tmp/t4ar_lib2.proto 2>/dev/null; then
  pass "pack-unpack"
else
  fail "pack-unpack"
fi
if "$ARBIN" verify /tmp/t4ar_lib2.proto > /tmp/t4ar_verify.out 2>&1; then
  if grep -q "OREAR-VERIFY-OK members=2" /tmp/t4ar_verify.out; then pass "verify"; else fail "verify-no-OK"; fi
else
  fail "verify-rc"; head -3 /tmp/t4ar_verify.out
fi
if "$ARBIN" list /tmp/t4ar_lib2.proto > /tmp/t4ar_list.out 2>&1; then
  if grep -q "^main$" /tmp/t4ar_list.out && grep -q "^data$" /tmp/t4ar_list.out; then pass "list"; else fail "list-content"; fi
else
  fail "list-rc"
fi
# _kdata lives in the data member; _main lives in main.
if "$ARBIN" resolve /tmp/t4ar_lib2.proto _kdata > /tmp/t4ar_resolve.out 2>&1; then
  if grep -q "^data$" /tmp/t4ar_resolve.out; then pass "resolve-kdata"; else fail "resolve-content"; fi
else
  fail "resolve-rc"
fi
if "$ARBIN" resolve /tmp/t4ar_lib2.proto _main > /tmp/t4ar_resolve2.out 2>&1; then
  if grep -q "^main$" /tmp/t4ar_resolve2.out; then pass "resolve-main"; else fail "resolve-main-content"; fi
else
  fail "resolve-main-rc"
fi

# 5. Extract both members, link, run: 35 + 7 = 42.
if "$ARBIN" extract /tmp/t4ar_lib2.proto main > /tmp/t4ar_ext_main.proto 2>/dev/null && \
   "$ARBIN" extract /tmp/t4ar_lib2.proto data > /tmp/t4ar_ext_data.proto 2>/dev/null && \
   python3 tools/macho_pack.py /tmp/t4ar_ext_main.proto /tmp/t4ar_ext_main.o 2>/dev/null && \
   python3 tools/macho_pack.py /tmp/t4ar_ext_data.proto /tmp/t4ar_ext_data.o 2>/dev/null; then
  pass "extract"
else
  fail "extract"
fi
as -arch arm64 -o /tmp/t4ar_prov.o tests/t4_macho/obj_provider.s 2>/dev/null
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o /tmp/t4ar_prog /tmp/t4ar_ext_main.o /tmp/t4ar_ext_data.o /tmp/t4ar_prov.o -lSystem -syslibroot "$SDKS" 2>/tmp/t4ar_ld.err; then
  /tmp/t4ar_prog >/dev/null 2>&1; rc=$?
  if [ "$rc" = "42" ]; then pass "linkrun-42"; else fail "linkrun-exit=$rc"; fi
else
  fail "link"; head -4 /tmp/t4ar_ld.err
fi

# 6. Driver negatives.
if "$ARBIN" create main=/tmp/t4ar_main.proto main=/tmp/t4ar_main.proto >/dev/null 2>/tmp/t4ar_dup.err; then
  fail "neg-dup-accepted"
else
  if grep -q "duplicate member" /tmp/t4ar_dup.err; then pass "neg-dup-member"; else fail "neg-dup-reason"; fi
fi
if "$ARBIN" extract /tmp/t4ar_lib2.proto nosuch >/dev/null 2>/tmp/t4ar_nf.err; then
  fail "neg-missing-accepted"
else
  if grep -q "member not found" /tmp/t4ar_nf.err; then pass "neg-missing-member"; else fail "neg-missing-reason"; fi
fi
if "$ARBIN" resolve /tmp/t4ar_lib2.proto _nope >/dev/null 2>/tmp/t4ar_nsym.err; then
  fail "neg-sym-accepted"
else
  if grep -q "symbol not found" /tmp/t4ar_nsym.err; then pass "neg-missing-symbol"; else fail "neg-sym-reason"; fi
fi
# Tamper: flip one archive byte, verify must fail.
python3 -c "
d = bytearray(open('/tmp/t4ar_lib.a','rb').read())
d[100] ^= 1
open('/tmp/t4ar_tamper.a','wb').write(d)
" && python3 tools/orear_unpack.py /tmp/t4ar_tamper.a /tmp/t4ar_tamper.proto 2>/dev/null
if "$ARBIN" verify /tmp/t4ar_tamper.proto >/dev/null 2>/tmp/t4ar_tamper.err; then
  fail "neg-tamper-accepted"
else
  pass "neg-tamper-reject"
fi
# Truncate: verify must fail.
python3 -c "open('/tmp/t4ar_trunc.a','wb').write(open('/tmp/t4ar_lib.a','rb').read()[:-8])" && \
  python3 tools/orear_unpack.py /tmp/t4ar_trunc.a /tmp/t4ar_trunc.proto 2>/dev/null
if "$ARBIN" verify /tmp/t4ar_trunc.proto >/dev/null 2>&1; then
  fail "neg-trunc-accepted"
else
  pass "neg-trunc-reject"
fi

# 6. Link-time duplicate policy: disjoint link set passes; an overlapping
# member (same file twice) is rejected loudly, never silently picked.
if "$ARBIN" linkcheck /tmp/t4ar_main.proto /tmp/t4ar_data.proto > /tmp/t4ar_linkcheck.out 2>&1; then
  if grep -q "LINKCHECK-OK members=2" /tmp/t4ar_linkcheck.out; then pass "linkcheck-disjoint"; else fail "linkcheck-no-OK"; fi
else
  fail "linkcheck-disjoint-rc"
fi
cp /tmp/t4ar_main.proto /tmp/t4ar_main_dup.proto
if "$ARBIN" linkcheck /tmp/t4ar_main.proto /tmp/t4ar_main_dup.proto >/dev/null 2>/tmp/t4ar_linkcheck2.err; then
  fail "linkcheck-dup-accepted"
else
  if grep -q "duplicate defined symbol in link set" /tmp/t4ar_linkcheck2.err; then pass "linkcheck-dup-reject"; else fail "linkcheck-dup-reason"; fi
fi

# 7. Determinism: identical bytes across runs.
if "$ARBIN" create main=/tmp/t4ar_main.proto data=/tmp/t4ar_data.proto > /tmp/t4ar_lib_b.out 2>/dev/null && \
   python3 tools/orear_pack.py /tmp/t4ar_lib_b.out /tmp/t4ar_lib_b.a 2>/dev/null && \
   cmp -s /tmp/t4ar_lib.a /tmp/t4ar_lib_b.a; then
  pass "deterministic-bytes"
else
  fail "deterministic-bytes"
fi

echo "T4-AR: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
