# SPDX-License-Identifier: Apache-2.0
# 1. Type positives (must compile, RC=0).
if tools/ore.sh --run tests/t3_vec/t3_v128_types_pos.ore >/tmp/t3g_types.out 2>&1; then pass "types-pos"; else fail "types-pos"; cat /tmp/t3g_types.out | head -5; fi

# 1b. Direct vector call positive (was FAIL-closed in T3.2a; executes now).
if tools/ore.sh --run tests/t3_vec/t3_v128_call_pos.ore >/tmp/t3g_callpos.out 2>&1; then pass "call-pos"; else fail "call-pos"; cat /tmp/t3g_callpos.out | head -5; fi

# 2. Confusion/element negatives (must FAIL closed, RC!=0, with the
# expected diagnostic — a crash/ICE exit without the reason does NOT
# pass; hostile review).
for t in "t3_v128_confuse_neg:assigning unknown to unknown" "t3_v128_elem_neg:V128 element must be" "t3_v128_closure_neg:cannot borrow a V128"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_neg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_neg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_neg.err; fi
  fi
done

# 3. Hand-built IR verifier probes (must print OK and exit 0).
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify.ore >/tmp/t3g_verify.out 2>&1; then
  if grep -q "T3-IR-VERIFY-OK" /tmp/t3g_verify.out; then pass "ir-verify-ok"; else fail "ir-verify-no-OK-sentinel"; fi
else
  fail "ir-verify-rc"; cat /tmp/t3g_verify.out | head -5
fi
# 3b. Verifier harness must be capable of RED: flip one accept probe's
# expectation in a /tmp copy (nothing else changes); the harness must
# report the failure and exit nonzero. (S5 reconciliation: the old
# wiring-check copied the file but never executed the mutant.)
cp tests/t3_vec/t3_v128_ir_verify7.ore /tmp/t3g_mut.ore
sed -e "s|../../stdlib/|$PWD/stdlib/|g" -e 's/check("vtblshape-ident", verify_fn(f1), 0)/check("vtblshape-ident", verify_fn(f1), 1)/' /tmp/t3g_mut.ore > /tmp/t3g_mut2.ore
mv /tmp/t3g_mut2.ore /tmp/t3g_mut.ore
if tools/ore.sh --run /tmp/t3g_mut.ore >/tmp/t3g_mut.out 2>&1; then
  fail "mut-accepted (harness cannot go RED)"
else
  if grep -q "vtblshape-ident VERIFY-FAIL got=0" /tmp/t3g_mut.out; then pass "harness-RED-capable"; else fail "mut-wrong-reason"; head -5 /tmp/t3g_mut.out; fi
fi
# Direct negative: compile the call-neg through --run must also fail.
if tools/ore.sh --run tests/t3_vec/t3_v128_extern_neg.ore >/dev/null 2>&1; then fail "extern-neg-accepted-via-run"; else pass "extern-neg-reject-via-run"; fi

# 4. Executable differential (scalar oracle, odd-lane + wrap pins).
if tools/ore.sh --run tests/t3_vec/t3_v128_add_exec.ore >/tmp/t3g_exec.out 2>&1; then
  if grep -q "T3-VEC-ADD-MATCH" /tmp/t3g_exec.out; then pass "vec-add-match"; else fail "vec-add-no-MATCH"; cat /tmp/t3g_exec.out | head -10; fi
else
  fail "vec-add-rc"; cat /tmp/t3g_exec.out | head -10
fi

# 4b. T3.2b arithmetic matrix (all int widths, f32/f64, VConst, FP specials).
if tools/ore.sh --run tests/t3_vec/t3_v128_arith_exec.ore >/tmp/t3g_arith.out 2>&1; then
  if grep -q "T3-VEC-ARITH-MATCH" /tmp/t3g_arith.out; then pass "vec-arith-match"; else fail "vec-arith-no-MATCH"; cat /tmp/t3g_arith.out | head -10; fi
else
  fail "vec-arith-rc"; cat /tmp/t3g_arith.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify2.ore >/tmp/t3g_verify2.out 2>&1; then
  if grep -q "T3-IR-VERIFY2-OK" /tmp/t3g_verify2.out; then pass "ir-verify2-ok"; else fail "ir-verify2-no-OK-sentinel"; fi
else
  fail "ir-verify2-rc"; cat /tmp/t3g_verify2.out | head -5
fi

# 4d. GVN clobber unit (IR level; also executed by t3_ablate.sh).
if tools/ore.sh --run tests/t3_vec/t3_v128_gvn_unit.ore >/tmp/t3g_gvn.out 2>&1; then
  if grep -q "GVN-CLOBBER-OK" /tmp/t3g_gvn.out; then pass "gvn-clobber-ok"; else fail "gvn-clobber-no-OK"; fi
else
  fail "gvn-clobber-rc"; cat /tmp/t3g_gvn.out | head -5
fi

# 4e. ABI execution: direct calls (NSRN, v0 return, stack
# overflow, live-across-call) and closure calls + value captures.
if tools/ore.sh --run tests/t3_vec/t3_v128_abi_exec.ore >/tmp/t3g_abi.out 2>&1; then
  if grep -q "T3-VEC-ABI-MATCH" /tmp/t3g_abi.out; then pass "vec-abi-match"; else fail "vec-abi-no-MATCH"; cat /tmp/t3g_abi.out | head -10; fi
else
  fail "vec-abi-rc"; cat /tmp/t3g_abi.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_closure_exec.ore >/tmp/t3g_clo.out 2>&1; then
  if grep -q "T3-VEC-CLO-MATCH" /tmp/t3g_clo.out; then pass "vec-clo-match"; else fail "vec-clo-no-MATCH"; cat /tmp/t3g_clo.out | head -10; fi
else
  fail "vec-clo-rc"; cat /tmp/t3g_clo.out | head -10
fi
# The closure test must exercise the real ClosureCall path (blr), not a
# devirtualized direct call.
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_closure_exec.ore 2>/dev/null | grep -q "blr x16"; then
  pass "clo-blr-present"
else
  fail "clo-blr-missing (closure calls devirtualized?)"
fi
# ABI negatives: borrow capture, mutated capture, rebind, main param, extern.
for t in "t3_v128_closure_neg:borrow a V128" "t3_v128_closure_mut_neg:mutate a moved V128" "t3_v128_rebind_neg:ILoad of V128" "t3_v128_main_neg:main with V128" "t3_v128_extern_neg:extern call with V128"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_abineg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_abineg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_abineg.err; fi
  fi
done

# 4f. Executable indirect vector call (hand-built IR driver: IAddr +
# ICallIndirect through blr, v0/v1 args, v0 return, lane-exact check).
if tools/ore.sh --run tests/t3_vec/t3_v128_indirect_gen.ore > /tmp/t3g_ind.s 2>/tmp/t3g_ind.err; then
  if grep -q "blr x16" /tmp/t3g_ind.s; then pass "ind-blr-present"; else fail "ind-blr-missing"; fi
  T3SDKS=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)
  if as -arch arm64 -o /tmp/t3g_ind.o /tmp/t3g_ind.s 2>/dev/null; then
    T3SHIM=""
    for sh in tools/free_raw_host.s tools/vfs_host.s tools/clock_host.s; do
      if [ -f "$sh" ]; then
        as -arch arm64 -o /tmp/t3g_$(basename $sh .s).o "$sh" 2>/dev/null && T3SHIM="$T3SHIM /tmp/t3g_$(basename $sh .s).o"
      fi
    done
    if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o /tmp/t3g_ind.bin /tmp/t3g_ind.o $T3SHIM -lSystem -syslibroot "$T3SDKS" 2>/dev/null; then
      T3GOT=$(/tmp/t3g_ind.bin 2>/dev/null)
      if [ "$T3GOT" = "$(printf '94489280523\n188978561057')" ]; then
        pass "vec-indirect-match"
      else
        fail "vec-indirect-mismatch"; echo "$T3GOT" | head -4
      fi
    else
      fail "vec-indirect-ld"
    fi
  else
    fail "vec-indirect-as"; head -3 /tmp/t3g_ind.s
  fi
else
  fail "vec-indirect-gen-rc"; head -5 /tmp/t3g_ind.err
fi

# 4c. Stack backend must fail closed on vector IR (BLOCKER-1: it has no
# V-node lowering arms; a silent tag-99 drop would miscompile).
if ./seed/obecir --asm tests/t3_vec/t3_v128_add_exec.ore >/dev/null 2>/tmp/t3g_stack.err; then
  fail "stack-accepted-vec (want loud reject)"
else
  if grep -q "vector" /tmp/t3g_stack.err; then pass "stack-vec-reject"; else fail "stack-vec-wrong-reason"; cat /tmp/t3g_stack.err | head -3; fi
fi

# 4g. shifts/comparisons/selection: execution + verifier + negs.
if tools/ore.sh --run tests/t3_vec/t3_v128_shift_exec.ore >/tmp/t3g_shift.out 2>&1; then
  if grep -q "T3-VEC-SHIFT-MATCH" /tmp/t3g_shift.out; then pass "vec-shift-match"; else fail "vec-shift-no-MATCH"; cat /tmp/t3g_shift.out | head -10; fi
else
  fail "vec-shift-rc"; cat /tmp/t3g_shift.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_cmp_exec.ore >/tmp/t3g_cmp.out 2>&1; then
  if grep -q "T3-VEC-CMP-MATCH" /tmp/t3g_cmp.out; then pass "vec-cmp-match"; else fail "vec-cmp-no-MATCH"; cat /tmp/t3g_cmp.out | head -10; fi
else
  fail "vec-cmp-rc"; cat /tmp/t3g_cmp.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify3.ore >/tmp/t3g_verify3.out 2>&1; then
  if grep -q "T3-IR-VERIFY3-OK" /tmp/t3g_verify3.out; then pass "ir-verify3-ok"; else fail "ir-verify3-no-OK-sentinel"; fi
else
  fail "ir-verify3-rc"; cat /tmp/t3g_verify3.out | head -5
fi

# 4h. T3.3c-2 shuffle + lane execution, verifier, and pattern negs.
if tools/ore.sh --run tests/t3_vec/t3_v128_shuf_exec.ore >/tmp/t3g_shuf.out 2>&1; then
  if grep -q "T3-VEC-SHUF-MATCH" /tmp/t3g_shuf.out; then pass "vec-shuf-match"; else fail "vec-shuf-no-MATCH"; cat /tmp/t3g_shuf.out | head -10; fi
else
  fail "vec-shuf-rc"; cat /tmp/t3g_shuf.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify4.ore >/tmp/t3g_verify4.out 2>&1; then
  if grep -q "T3-IR-VERIFY4-OK" /tmp/t3g_verify4.out; then pass "ir-verify4-ok"; else fail "ir-verify4-no-OK-sentinel"; fi
else
  fail "ir-verify4-rc"; cat /tmp/t3g_verify4.out | head -5
fi
for t in "t3_v128_shift_oob_neg:shift amount out of range" "t3_v128_shift_fp_neg:needs an integer element" "t3_v128_shift_dyn_neg:must be an integer literal"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_shiftneg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_shiftneg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_shiftneg.err; fi
  fi
done

# 4i. T3.3c-3 conversions + reductions: execution + verifier + negatives.
if tools/ore.sh --run tests/t3_vec/t3_v128_cvt_exec.ore >/tmp/t3g_cvt.out 2>&1; then
  if grep -q "T3-VEC-CVT-MATCH" /tmp/t3g_cvt.out; then pass "vec-cvt-match"; else fail "vec-cvt-no-MATCH"; cat /tmp/t3g_cvt.out | head -10; fi
else
  fail "vec-cvt-rc"; cat /tmp/t3g_cvt.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_red_exec.ore >/tmp/t3g_red.out 2>&1; then
  if grep -q "T3-VEC-RED-MATCH" /tmp/t3g_red.out; then pass "vec-red-match"; else fail "vec-red-no-MATCH"; cat /tmp/t3g_red.out | head -10; fi
else
  fail "vec-red-rc"; cat /tmp/t3g_red.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify5.ore >/tmp/t3g_verify5.out 2>&1; then
  if grep -q "T3-IR-VERIFY5-OK" /tmp/t3g_verify5.out; then pass "ir-verify5-ok"; else fail "ir-verify5-no-OK-sentinel"; fi
else
  fail "ir-verify5-rc"; cat /tmp/t3g_verify5.out | head -5
fi
for t in "t3_v128_cvt_sign_neg:needs i32/i64" "t3_v128_cvt_width_neg:needs i32/i64" "t3_v128_cvt_fam_neg:same width" "t3_v128_red_sign_neg:must be the suffixed V128" "t3_v128_red_fam_neg:must be the suffixed V128"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_cvtneg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_cvtneg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_cvtneg.err; fi
  fi
done
for t in "t3_v128_shuf_pat_neg:inline VConst with all byte indices" "t3_v128_shuf_dyn_neg:inline VConst" "t3_v128_lane_oob_neg:lane index out of range" "t3_v128_lane_dyn_neg:must be an integer literal"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_shufneg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_shufneg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_shufneg.err; fi
  fi
done

# 4j. T3.4 SLP: kernel fires (execution + vector asm present), decline
# shapes stay scalar (execution + no vector asm), cost unit both ways,
# mul has no 2d encoding (front reject).
if tools/ore.sh --run tests/t3_vec/t3_slp_kernel_exec.ore >/tmp/t3g_slp.out 2>&1; then
  if grep -q "T3-SLP-MATCH" /tmp/t3g_slp.out; then pass "vec-slp-match"; else fail "vec-slp-no-MATCH"; cat /tmp/t3g_slp.out | head -10; fi
else
  fail "vec-slp-rc"; cat /tmp/t3g_slp.out | head -10
fi
# The production path must really vectorize: two VLoads + VBin + VStore
# per pack (two-pair add + broadcast sub), not scalar code that happens
# to match. ld1/st1/add/sub/dup are backend-asm spellings asserted on
# the artifact, never in the semantic model (census-exempt test dir).
SLPVEC=$(./seed/obecir --backend reg --asm tests/t3_vec/t3_slp_kernel_exec.ore 2>/dev/null | grep -c "ld1 {\|st1 {\|add v\|sub v\|dup v")
if [ "$SLPVEC" -ge 6 ]; then pass "vec-slp-fired"; else fail "vec-slp-no-vector-asm ($SLPVEC)"; fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_slp_kernel_exec.ore 2>/dev/null | grep -q "mul v"; then
  fail "vec-slp-unexpected-mulv"
else
  pass "vec-slp-no-mulv"
fi
if tools/ore.sh --run tests/t3_vec/t3_slp_decline_exec.ore >/tmp/t3g_slpdec.out 2>&1; then
  if grep -q "T3-SLP-ROLLBACK-MATCH" /tmp/t3g_slpdec.out; then pass "vec-slp-rollback-match"; else fail "vec-slp-rollback-no-MATCH"; cat /tmp/t3g_slpdec.out | head -10; fi
else
  fail "vec-slp-rollback-rc"; cat /tmp/t3g_slpdec.out | head -10
fi
# Declined shapes must stay scalar: no vector memory/convert emission.
SLPSCAL=$(./seed/obecir --backend reg --asm tests/t3_vec/t3_slp_decline_exec.ore 2>/dev/null | grep -c "ld1 {\|st1 {\|dup v\|add v\|sub v\|mul v")
if [ "$SLPSCAL" = "0" ]; then pass "vec-slp-rollback-scalar"; else fail "vec-slp-rollback-fired ($SLPSCAL)"; fi
if tools/ore.sh --run tests/t3_vec/t3_slp_cost_unit.ore >/tmp/t3g_slpcost.out 2>&1; then
  if grep -q "T3-SLP-COST-OK" /tmp/t3g_slpcost.out; then pass "slp-cost-ok"; else fail "slp-cost-no-OK"; fi
else
  fail "slp-cost-rc"; cat /tmp/t3g_slpcost.out | head -5
fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_mul_i64_neg.ore >/dev/null 2>/tmp/t3g_mulneg.err; then
  fail "mul-i64-accepted (want reject)"
else
  if grep -q "no i64/u64 vector multiply" /tmp/t3g_mulneg.err; then pass "mul-i64-reject"; else fail "mul-i64-wrong-reason"; head -2 /tmp/t3g_mulneg.err; fi
fi

# 4j. T3.5 wider-element shuffles: execution + verifier + negatives.
if tools/ore.sh --run tests/t3_vec/t3_v128_shuf_wide_exec.ore >/tmp/t3g_shufwide.out 2>&1; then
  if grep -q "T3-VEC-SHUF-WIDE-MATCH" /tmp/t3g_shufwide.out; then pass "vec-shuf-wide-match"; else fail "vec-shuf-wide-no-MATCH"; cat /tmp/t3g_shufwide.out | head -10; fi
else
  fail "vec-shuf-wide-rc"; cat /tmp/t3g_shufwide.out | head -10
fi
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify6.ore >/tmp/t3g_verify6.out 2>&1; then
  if grep -q "T3-IR-VERIFY6-OK" /tmp/t3g_verify6.out; then pass "ir-verify6-ok"; else fail "ir-verify6-no-OK-sentinel"; fi
else
  fail "ir-verify6-rc"; cat /tmp/t3g_verify6.out | head -5
fi
# hostile-review probes: VTbl1 pattern-shape rule (direct const
# accept; splat/OOB/misaligned/sub-8/sub-OOB/double-derived reject;
# macro-derived sub-16 accept).
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify7.ore >/tmp/t3g_verify7.out 2>&1; then
  if grep -q "T3-IR-VERIFY7-OK" /tmp/t3g_verify7.out; then pass "ir-verify7-ok"; else fail "ir-verify7-no-OK-sentinel"; cat /tmp/t3g_verify7.out | head -12; fi
else
  fail "ir-verify7-rc"; cat /tmp/t3g_verify7.out | head -5
fi
# hostile-review probe: inlined vector return lowers through the
# IMov vector arm (16-byte Q copy), never a GP mov.
if tools/ore.sh --run tests/t3_vec/t3_v128_inline_exec.ore >/tmp/t3g_inline.out 2>&1; then
  if grep -q "T3-VEC-INLINE-MATCH" /tmp/t3g_inline.out; then pass "vec-inline-match"; else fail "vec-inline-no-MATCH"; cat /tmp/t3g_inline.out | head -10; fi
else
  fail "vec-inline-rc"; cat /tmp/t3g_inline.out | head -10
fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_inline_exec.ore 2>/dev/null | grep -q "orr v"; then
  if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_inline_exec.ore 2>/dev/null | grep -q "mov x[0-9]*, v"; then
    fail "vec-inline-gp-mov (want Q copy only)"
  else
    pass "vec-inline-qcopy"
  fi
else
  fail "vec-inline-no-qcopy (inliner IMov path not exercised)"
fi
# S5 reconciliation finding A (FPCR startup contract): FP-environment
# witness (subnormal preservation + RNE rounding) and the pin itself.
if tools/ore.sh --run tests/t3_vec/t3_v128_fp_env_exec.ore >/tmp/t3g_fpenv.out 2>&1; then
  if grep -q "T3-VEC-FPENV-MATCH" /tmp/t3g_fpenv.out; then pass "vec-fpenv-match"; else fail "vec-fpenv-no-MATCH"; cat /tmp/t3g_fpenv.out | head -10; fi
else
  fail "vec-fpenv-rc"; cat /tmp/t3g_fpenv.out | head -10
fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_fp_env_exec.ore 2>/dev/null | grep -q "msr fpcr"; then
  pass "fpcr-pin-present"
else
  fail "fpcr-pin-absent (startup must pin FPCR to zero)"
fi
# S5 reconciliation SIMD-03: Q-pool exhaustion pressure (13 live vectors
# across a real call) + artifact proof the boundary is a call, not inline.
if tools/ore.sh --run tests/t3_vec/t3_v128_pressure_exec.ore >/tmp/t3g_pressure.out 2>&1; then
  if grep -q "T3-VEC-PRESSURE-MATCH" /tmp/t3g_pressure.out; then pass "vec-pressure-match"; else fail "vec-pressure-no-MATCH"; cat /tmp/t3g_pressure.out | head -10; fi
else
  fail "vec-pressure-rc"; cat /tmp/t3g_pressure.out | head -10
fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_pressure_exec.ore 2>/dev/null | grep -q "bl _passthru"; then
  pass "pressure-real-call"
else
  fail "pressure-inlined (no call boundary, pool pressure unproven)"
fi
for t in "t3_v128_tbl_stride_neg:element-stride alignment" "t3_v128_tbl_patty_neg:must be a V128<u8>"; do
  f="${t%%:*}"; want="${t#*:}";
  if ./seed/obecir --backend reg --asm tests/t3_vec/$f.ore >/dev/null 2>/tmp/t3g_wideneg.err; then
    fail "$f-accepted (want reject)"
  else
    if grep -q "$want" /tmp/t3g_wideneg.err; then pass "$f-reject"; else fail "$f-wrong-reason"; head -2 /tmp/t3g_wideneg.err; fi
  fi
done
# SLP cross-base decline stays scalar (validator owns the bar).
if tools/ore.sh --run tests/t3_vec/t3_slp_xbase_decline.ore >/tmp/t3g_xbase.out 2>&1; then
  if grep -q "T3-SLP-XBASE-MATCH" /tmp/t3g_xbase.out; then pass "vec-slp-xbase-match"; else fail "vec-slp-xbase-no-MATCH"; cat /tmp/t3g_xbase.out | head -10; fi
else
  fail "vec-slp-xbase-rc"; cat /tmp/t3g_xbase.out | head -10
fi
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_slp_xbase_decline.ore 2>/dev/null | grep -q "ld1 {\|st1 {\|dup v"; then
  fail "vec-slp-xbase-fired (want scalar)"
else
  pass "vec-slp-xbase-scalar"
fi
# T3.5 real-consumer pressure: dot product (mul + sequential reduction)
# against a scalar oracle.
if tools/ore.sh --run tests/t3_vec/t3_v128_dot_exec.ore >/tmp/t3g_dot.out 2>&1; then
  if grep -q "T3-VEC-DOT-MATCH" /tmp/t3g_dot.out; then pass "vec-dot-match"; else fail "vec-dot-no-MATCH"; cat /tmp/t3g_dot.out | head -10; fi
else
  fail "vec-dot-rc"; cat /tmp/t3g_dot.out | head -10
fi

# 5. Bounds enforcement: undersized allocations trap at runtime (RC=134).
# (16-byte window vs 8-byte allocation; exact-16 passes in mem_exec.)
for t in t3_v128_mem_small_load t3_v128_mem_small_store; do
  tools/ore.sh --run tests/t3_vec/$t.ore >/dev/null 2>&1
  if [ "$?" = "134" ]; then pass "$t-trap134"; else fail "$t-want-134"; fi
done
# Untracked base without unsafe authority fails closed at compile time.
if ./seed/obecir --backend reg --asm tests/t3_vec/t3_v128_mem_untracked_neg.ore >/dev/null 2>/tmp/t3g_untr.err; then
  fail "untracked-accepted (want LOWER-FAIL)"
else
  if grep -q "untracked" /tmp/t3g_untr.err; then pass "untracked-reject"; else fail "untracked-wrong-reason"; cat /tmp/t3g_untr.err | head -3; fi
fi
# 5b. Memory/or overlap/unsafe corpus, default tier AND GVN tier
# (the GVN tier is where VStore-as-clobber is load-bearing).
if tools/ore.sh --run tests/t3_vec/t3_v128_mem_exec.ore >/tmp/t3g_mem.out 2>&1; then
  if grep -q "T3-VEC-MEM-MATCH" /tmp/t3g_mem.out; then pass "vec-mem-match"; else fail "vec-mem-no-MATCH"; cat /tmp/t3g_mem.out | head -10; fi
else
  fail "vec-mem-rc"; cat /tmp/t3g_mem.out | head -10
fi
if tools/ore.sh --opt-enable=gvn --run tests/t3_vec/t3_v128_mem_exec.ore >/tmp/t3g_memgvn.out 2>&1; then
  if grep -q "T3-VEC-MEM-MATCH" /tmp/t3g_memgvn.out; then pass "vec-mem-gvn-match"; else fail "vec-mem-gvn-no-MATCH"; cat /tmp/t3g_memgvn.out | head -10; fi
else
  fail "vec-mem-gvn-rc"; cat /tmp/t3g_memgvn.out | head -10
fi
# 5c. Provenance forgery (int->ptr round-trip) is rejected at the front,
# before any vector lowering. Honest naming: this never reached the
# alignment trap (T3.2's "misalign" label was a false pass: safe ORE code
# cannot forge pointers, and ORE allocations are 8-aligned, so the
# stride-alignment trap is defense-in-depth for future foreign pointers).
cat > /tmp/t3g_forge.ore << 'EOF'
fn main() -> int {
    var a = new Arr(4);
    var p = a as ptr;
    var q = (p as int + 1) as ptr;
    var v = v128_load_i32(q);
    print(0);
    return 0;
}
EOF
if tools/ore.sh --run /tmp/t3g_forge.ore >/dev/null 2>/tmp/t3g_forge.err; then
  fail "forge-accepted (want provenance reject)"
else
  if grep -q "provenance violation" /tmp/t3g_forge.err; then pass "provenance-forgery-reject"; else fail "forge-wrong-reason"; cat /tmp/t3g_forge.err | head -3; fi
fi

# 6. Target-neutrality census: no NEON spelling outside realization files.
# Realization files: backend_reg.ore, target_aarch64.ore (+ vector tests
# asserting behavior). Semantic owners scanned: front.ore (types),
# ir.ore (IR/verifier), lower.ore (lowering), opt.ore (optimizer/purity/
# SLP), regalloc.ore (location model), vec.ore (ordinary library: must
# stay free of vector realizations like every other semantic file).
# Mnemonic spellings must not appear in semantic files. Comment lines
# are stripped (prose may NAME an encoding to forbid it); every other
# line is scanned. S5 reconciliation: missing files fail (a silently
# skipped file is a silently skipped owner), the pattern set covers
# arrangements + mem + all mnemonic families (not a mnemonic subset),
# and the detector proves itself on fixtures (clean passes, injected
# leak fails) so the census cannot be vacuously green.
t3_census() {
  if [ ! -f "$1" ]; then echo "census-MISSING $1"; return 1; fi
  # Strip comments (prose may name an encoding to forbid it), diag()
  # user-facing strings (they name source builtins; never emitted to any
  # artifact), and the source-language v128_* builtin vocabulary (the
  # semantic model's own names, not ISA spellings); what remains must
  # be NEON-free.
  if grep -v '//' "$1" | grep -v 'diag(' | sed 's/v128_[a-z0-9_/]*//g' | grep -Eq '\.16b|\.8b|\.4s|\.2s|\.2d|\.8h|\.4h|\.1d|\.1q|ld[1234] \{|st[1234] \{|[^A-Za-z0-9_](movi v|dup v|ins v|tbl v|tbx v|smov |umov |fadd v|fsub v|fmul v|fdiv v|fcmeq|fcmgt|fcmge|fminnm|fmaxnm|scvtf|ucvtf|fcvtzs|fcvtzu|fmov v|add v|sub v|mul v|and v|orr v|eor v|shl v|ushr|sshr|ushl|sshl|urshl|srshl|cmeq|cmgt |cmhi|cmhs|cmge|uzp |zip |ld[1234] \{|st[1234] \{|blr )| v[0-9][0-9]*\.'; then
    echo "census-LEAK $1"; return 1;
  fi
  return 0;
}
t3_census_ok=0
for f in stdlib/front.ore stdlib/ir.ore stdlib/lower.ore stdlib/opt.ore stdlib/regalloc.ore stdlib/vec.ore; do
  if ! t3_census "$f"; then t3_census_ok=1; fi
done
# Detector self-test: clean fixture must pass, injected leak must fail.
printf 'fn x() -> int { return 0; }\n' > /tmp/t3c_clean.ore
printf 'c2 = reg_emit(c2, "    add v0.4s, v1.4s, v2.4s\\n");\n' > /tmp/t3c_dirty.ore
if t3_census /tmp/t3c_clean.ore >/dev/null 2>&1; then pass "census-clean-fixture"; else fail "census-clean-fixture"; t3_census_ok=1; fi
if t3_census /tmp/t3c_dirty.ore >/dev/null 2>&1; then fail "census-missed-injection"; t3_census_ok=1; else pass "census-catches-injection"; fi
if [ "$t3_census_ok" = "0" ]; then
  pass "target-neutral-census"
else
  fail "neon-leak-above-realization"
fi

echo "T3-GATE: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
