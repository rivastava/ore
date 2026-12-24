#!/bin/sh
# FFI conformance gate (TOOL-03/TOOL-05).
# Positive: FP/bool round-trips through real clang-compiled foreign code;
# aggregate layout byte-identical to the clang oracle (offsets + stride).
# Negative: closure-capture, Slice, >8 args, V128 arg/ret, bad CC all
# rejected with the owning diagnostic. Link: unresolved extern function
# fails loudly; link lines use only the closed shared-lib set.
# Exit 0 iff ALL green. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-FFI-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-FFI-FAIL $1"; }
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
ORE=./tools/ore.sh
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-ffi.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# 1. FP/bool runtime through clang-compiled foreign providers.
if clang -arch arm64 -c -o "$SCRATCH/foreign_fp.o" tests/ffi/s3_foreign_fp.c 2>"$SCRATCH/clang.err" && \
   $ORE --asm tests/ffi/s3-r12-ffi-fp.ore > "$SCRATCH/fp.s" 2>"$SCRATCH/fp.err" && \
   as -arch arm64 -o "$SCRATCH/fp.o" "$SCRATCH/fp.s" 2>>"$SCRATCH/fp.err" && \
   as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$SCRATCH/fp.err" && \
   as -arch arm64 -o "$SCRATCH/vfs.o" tools/vfs_host.s 2>>"$SCRATCH/fp.err" && \
   ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/fp.bin" \
     "$SCRATCH/fp.o" "$SCRATCH/foreign_fp.o" "$SCRATCH/shim.o" "$SCRATCH/vfs.o" \
     -lSystem -syslibroot "$SDKS" 2>>"$SCRATCH/fp.err"; then
  if "$SCRATCH/fp.bin" > "$SCRATCH/fp.out" 2>&1; then
    if grep -q "^T4-FFI-FP-OK$" "$SCRATCH/fp.out"; then pass "fp-bool-roundtrip"; else fail "fp-no-sentinel"; head -3 "$SCRATCH/fp.out"; fi
  else
    fail "fp-run-rc=$?"; head -3 "$SCRATCH/fp.out"
  fi
else
  fail "fp-build"; head -5 "$SCRATCH/fp.err" "$SCRATCH/clang.err" 2>/dev/null
fi

# Repeat the real C interoperability path through the production ORE object
# owner and the snapshot/plan/verify link driver. Keep the original clang
# oracle above; optional C exception/unwind metadata is outside the frozen
# scalar/FP/callback ABI, and must not be mistaken for an ORE data section.
if tools/make_host_heap.sh "$SCRATCH/owned_heap.o" 2>"$SCRATCH/owned.err" && \
   tools/make_host_vfs.sh "$SCRATCH/owned_vfs.o" 2>>"$SCRATCH/owned.err" && \
   clang -arch arm64 -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-stack-protector \
     -c tests/ffi/s3_foreign_fp.c -o "$SCRATCH/foreign_owned.o" 2>"$SCRATCH/owned.err" && \
   tools/obj_ore.sh "$SCRATCH/fp.s" "$SCRATCH/fp_owned.o" 2>>"$SCRATCH/owned.err" && \
   tools/ore_link.sh -e start -s "$SCRATCH/owned_heap.o" -s "$SCRATCH/owned_vfs.o" -o "$SCRATCH/fp_owned" \
     "$SCRATCH/fp_owned.o" "$SCRATCH/foreign_owned.o" 2>>"$SCRATCH/owned.err" && \
   "$SCRATCH/fp_owned" >"$SCRATCH/owned.out" 2>>"$SCRATCH/owned.err" && \
   grep -qx 'T4-FFI-FP-OK' "$SCRATCH/owned.out"; then
  pass "fp-bool-through-ore-link-plan"
else
  fail "fp-bool-through-ore-link-plan";head -4 "$SCRATCH/owned.err"
fi

# 2. Aggregate layout differential (ORE vs clang oracle, byte-identical).
if $ORE --run tests/ffi/s3-r12-layout.ore > "$SCRATCH/lay_ore.out" 2>"$SCRATCH/lay.err" && \
   clang -o "$SCRATCH/lay_c" tests/ffi/s3-r12-layout.c 2>>"$SCRATCH/lay.err" && \
   "$SCRATCH/lay_c" > "$SCRATCH/lay_c.out" 2>>"$SCRATCH/lay.err"; then
  if cmp -s "$SCRATCH/lay_ore.out" "$SCRATCH/lay_c.out"; then
    pass "layout-identical"
  else
    fail "layout-diff"; diff "$SCRATCH/lay_ore.out" "$SCRATCH/lay_c.out" | head -6
  fi
else
  fail "layout-build"; head -5 "$SCRATCH/lay.err"
fi

# 3. Negatives with owning diagnostics.
neg() { # $1 = file, $2 = expected substring, $3 = label
  if $ORE --asm "tests/errors/$1" >/dev/null 2>"$SCRATCH/neg.err"; then
    fail "$3-accepted"
  else
    if grep -q "$2" "$SCRATCH/neg.err"; then pass "$3"; else fail "$3-wrong-reason"; head -2 "$SCRATCH/neg.err"; fi
  fi
}
neg "s3-r11-closure-capture-neg.ore" "expects fnptr, got closure" "neg-closure-capture"
neg "s3-r11-slice-extern-neg.ore" "call arg type mismatch" "neg-slice-extern"
neg "s3-r11-many-args-neg.ore" "extern call/params > 8 args unsupported" "neg-many-args"
neg "s3-r11-v128arg-neg.ore" "extern call with V128 argument unsupported" "neg-v128arg"
neg "s3-r11-v128ret-neg.ore" "extern call returning V128 unsupported" "neg-v128ret"
neg "s3-r11-badcc-neg.ore" "unsupported foreign calling convention" "neg-badcc"

# 4. Require the native owner to diagnose this function specifically. Assembly
# errors, a broken linker or a failure to build the provider cannot pass.
if $ORE --asm tests/ffi/t4-unresolved-call.ore >"$SCRATCH/unres.s" 2>"$SCRATCH/unres.err" && \
   tools/obj_ore.sh "$SCRATCH/unres.s" "$SCRATCH/unres.o" 2>>"$SCRATCH/unres.err" && \
   clang -arch arm64 -fno-unwind-tables -fno-asynchronous-unwind-tables -fno-stack-protector \
     -c tests/ffi/t4-unresolved-provider.c -o "$SCRATCH/provider.o" 2>>"$SCRATCH/unres.err" && \
   [ -s "$SCRATCH/unres.o" ] && [ -s "$SCRATCH/provider.o" ]; then
    if tools/ore_link.sh -e start -s "$SCRATCH/owned_heap.o" -s "$SCRATCH/owned_vfs.o" \
        -o "$SCRATCH/missing" "$SCRATCH/unres.o" >"$SCRATCH/missing.log" 2>&1; then
        fail "unresolved-function-accepted"
    elif [ -e "$SCRATCH/missing" ] || ! grep -Fxq 'ore_link: import outside frozen libSystem ABI: _ore_fixture_transform' "$SCRATCH/missing.log"; then
        fail "unresolved-function-wrong-reason"; head -5 "$SCRATCH/missing.log"
    elif tools/ore_link.sh -e start -s "$SCRATCH/owned_heap.o" -s "$SCRATCH/owned_vfs.o" \
        -o "$SCRATCH/resolved" "$SCRATCH/unres.o" "$SCRATCH/provider.o" 2>>"$SCRATCH/unres.err" && \
        "$SCRATCH/resolved" >"$SCRATCH/resolved.log" 2>>"$SCRATCH/unres.err" && \
        grep -Fxq 'T4-FFI-RESOLVED' "$SCRATCH/resolved.log"; then
        pass "named-unresolved-function-and-real-provider"
    else
        fail "resolved-function-control"; head -5 "$SCRATCH/unres.err"
    fi
else
    fail "unresolved-function-object-build"; head -5 "$SCRATCH/unres.err"
fi

# 5. Closed shared-lib census: link invocations use only as/ld, entry
# _start, -lSystem, the macOS SDK, and local .o/shim inputs. No dlopen,
# -framework, -rpath, -dylib, or non-libSystem -l anywhere in production
# link paths.
if grep -rn "dlopen\|dlsym\|-framework\|-rpath\|\-dylib" tools/ore_ld_transport.sh tools/bootstrap_link_owner.sh tools/ore_link_bound.sh tools/ore_link.sh tools/ore.sh tools/make_*.sh tools/extern_static*.sh tools/s3_gate.sh 2>/dev/null | grep -v "^Binary" | head -3 | grep -q .; then
  fail "link-census-forbidden"; grep -rn "dlopen\|dlsym\|-framework\|-rpath\|\-dylib" tools/ore.sh tools/make_*.sh 2>/dev/null | head -3
else
  pass "link-census-clean"
fi
# Every production link path must name -lSystem (file-level: ld invocations
# span lines), and no non-libSystem -l flag may appear anywhere.
# T4.3a3: production links through tools/ore_link.sh (frozen shape owner);
# the census covers its pinned driver and the single mechanical ld transport, and asserts no other production script links with raw
# `ld -arch` outside it (oracle-labeled gate comparisons excluded by list).
badlink=0
for f in tools/ore_ld_transport.sh tools/bootstrap_link_owner.sh tools/ore_link_bound.sh tools/ore_link.sh tools/ore.sh tools/make_assembler.sh tools/make_image.sh tools/make_task_runtime.sh tools/make_machine_driver.sh tools/make_ore_ar.sh tools/extern_static_hosted.sh; do
  if [ -f "$f" ] && grep -q "ld -arch" "$f" && ! grep -q "\-lSystem" "$f"; then
    echo "T4-FFI link without -lSystem: $f"; badlink=1
  fi
done
# Frozen-shape ownership: only the dedicated transport invoked by the ORE policy may pass objects to ld in
# production (make_*/ore.sh link_ore/rebuild_seed route through it).
for f in tools/ore_link.sh tools/ore_link_bound.sh tools/bootstrap_link_owner.sh tools/ore.sh tools/make_assembler.sh tools/make_image.sh tools/make_task_runtime.sh tools/make_machine_driver.sh tools/make_ore_ar.sh tools/make_ramdisk.sh; do
  if [ -f "$f" ] && grep -q "ld -arch" "$f"; then
    echo "T4-FFI raw-ld outside the mechanical transport: $f"; badlink=1
  fi
done
# Linker -l flags proper (capitalized lib names only, so --lib, -ld.err
# paths and comments cannot false-positive): every one must be -lSystem.
if grep -rho "\-l[A-Z][A-Za-z0-9_]*" tools/ore_ld_transport.sh tools/bootstrap_link_owner.sh tools/ore_link_bound.sh tools/ore_link.sh tools/ore.sh tools/make_*.sh tools/extern_static_hosted.sh 2>/dev/null | grep -v "^\-lSystem$" | grep -q .; then
  fail "link-census-nonlibsystem"; grep -rho "\-l[A-Z][A-Za-z0-9_]*" tools/ore_ld_transport.sh tools/bootstrap_link_owner.sh tools/ore_link_bound.sh tools/ore_link.sh tools/make_*.sh 2>/dev/null | grep -v "^\-lSystem$" | head -3
else
  if [ "$badlink" = "1" ]; then fail "link-census-nolibsystem"; else pass "link-census-libsystem-only"; fi
fi
# Frozen flags live exactly once, in ore_ld_transport.sh (arch/entry/platform/
# syslibroot/-lSystem): production cannot smuggle link semantics.
if grep -q "ld -arch arm64 -platform_version macos" tools/ore_ld_transport.sh && \
   grep -q '\-lSystem' tools/ore_ld_transport.sh && \
   [ "$(grep -c 'ld -arch' tools/ore_ld_transport.sh)" = 1 ] && \
   grep -q 'tools/ore_ld_transport.sh ' tools/ore_link_bound.sh && \
   grep -q 'tools/ore_ld_transport.sh ' tools/bootstrap_link_owner.sh; then
  pass "link-frozen-shape-single-owner"
else
  fail "link-frozen-shape-scattered"
fi

echo "T4-FFI: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
