#!/bin/sh
# destructive ablation: proves the verifier index rule, the GVN
# VStore clobber, the SLP store-base check, the T3.5 stride rule, the
# SLP cost decision, the FPCR startup pin, the NEON compare emission,
# the crossing-vector spill rule, the V128 element check, the v0 return
# homing, the int vector add emission, and the reduction lane order are
# load-bearing by neutering each and showing RED, then restoring
# byte-identically and showing GREEN.
# Usage: sh ore/tools/t3_ablate.sh
# Exit 0 iff all ablations turn RED as expected and the tree is GREEN.
set -u
cd "$(dirname "$0")/.." || exit 1
# Tree identity: the ablation must restore byte-identically. Snapshot the
# three files it neuters (the tree may carry other uncommitted work; only
# these three must round-trip).
sha_ir_before=$(shasum -a 256 stdlib/ir.ore | awk '{print $1}')
sha_opt_before=$(shasum -a 256 stdlib/opt.ore | awk '{print $1}')
sha_bereg_before=$(shasum -a 256 stdlib/backend_reg.ore | awk '{print $1}')
sha_regalloc_before=$(shasum -a 256 stdlib/regalloc.ore | awk '{print $1}')
sha_front_before=$(shasum -a 256 stdlib/front.ore | awk '{print $1}')
RED=0
pass() { echo "T3-ABLATE-PASS $1"; }
fail() { echo "T3-ABLATE-FAIL $1"; RED=1; }

# --- Phase 1: neuter verifier index rule (vf_vec_idx_is_zero always true).
cp stdlib/ir.ore /tmp/t3ab_ir.ore
python3 - <<'PYEOF'
t = open('stdlib/ir.ore').read()
old = '''fn vf_vec_idx_is_zero(f: ptr<IFn>, v: int) -> int {
    if (v < 0 || v >= f.nvregs) { return 0; }'''
assert t.count(old) == 1
t = t.replace(old, '''fn vf_vec_idx_is_zero(f: ptr<IFn>, v: int) -> int {
    if (1 == 1) { return 1; }
    if (v < 0 || v >= f.nvregs) { return 0; }''', 1)
open('stdlib/ir.ore','w').write(t)
print('neutered vf_vec_idx_is_zero')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify2.ore >/tmp/t3ab_v2.out 2>&1; then
  fail "ablate-verify-stayed-green"
else
  if grep -q "T3-IR-VERIFY2-FAIL" /tmp/t3ab_v2.out; then pass "ablate-verify-RED"; else fail "ablate-verify-wrong-red"; fi
fi
cp /tmp/t3ab_ir.ore stdlib/ir.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_ir_verify2.ore >/tmp/t3ab_v2g.out 2>&1; then
  if grep -q "T3-IR-VERIFY2-OK" /tmp/t3ab_v2g.out; then pass "restore-verify-GREEN"; else fail "restore-verify-no-OK"; fi
else
  fail "restore-verify-rc"
fi

# --- Phase 2: neuter GVN VStore clobber (drop the arm only).
# Load-bearing proof is the IR-level unit (t3_v128_gvn_unit.ore): source
# lowering recomputes address vregs per access, so no source test can
# distinguish the clobber; the unit asserts the node shape after gvn_fn.
cp stdlib/opt.ore /tmp/t3ab_opt.ore
python3 - <<'PYEOF'
t = open('stdlib/opt.ore').read()
old = '''        // a vector store writes 16 bytes of memory; scalar ILoad
        // GVN must treat it as a clobber (same conservative posture as
        // IStore; precise alias legality is SIMD-11 follow-on work).
        VStore(_, _, _) => { return 1; }'''
assert t.count(old) == 1
t = t.replace(old, '', 1)
open('stdlib/opt.ore','w').write(t)
print('neutered gvn vstore clobber')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_gvn_unit.ore >/tmp/t3ab_gvn.out 2>&1; then
  fail "ablate-gvn-stayed-green"
else
  if grep -q "GVN-CLOBBER-FAIL forwarded-across-vstore" /tmp/t3ab_gvn.out; then pass "ablate-gvn-RED"; else fail "ablate-gvn-wrong-red"; fi
fi
cp /tmp/t3ab_opt.ore stdlib/opt.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_gvn_unit.ore >/tmp/t3ab_gvng.out 2>&1; then
  if grep -q "GVN-CLOBBER-OK" /tmp/t3ab_gvng.out; then pass "restore-gvn-GREEN"; else fail "restore-gvn-no-OK"; fi
else
  fail "restore-gvn-rc"
fi

# --- Phase 3: neuter the SLP validator's store-base check (accept a
# cross-base pack it must reject). The fixture is the committed decline
# test (finder-admissible: paired off-0/off-8 loads, same op,
# lane-consistent) but stores lane1 to a DIFFERENT array; the intact
# validator rejects it (slp-store-base-mismatch) and scalar code runs
# correctly. With the check neutered SLP fuses into one VStore: lane1
# lands in c[1] instead of e[1] — a SILENT miscompile (no
# verifier/build failure), proving the validator is load-bearing, not
# advisory. Restore after.
cp stdlib/opt.ore /tmp/t3ab_opt2.ore
python3 - <<'PYEOF'
t = open('stdlib/opt.ore').read()
old = '''    if (vsb0 != vsb1) {
        opt_reject_log("slp", fname, vsite, "slp-store-base-mismatch");
        return 0;
    }'''
assert t.count(old) == 1
t = t.replace(old, '', 1)
open('stdlib/opt.ore','w').write(t)
print('neutered slp store-base check')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_slp_xbase_decline.ore >/tmp/t3ab_slp.out 2>&1; then
  fail "ablate-slp-stayed-green"
else
  if grep -q "T3-SLP-XBASE-MISMATCH" /tmp/t3ab_slp.out; then pass "ablate-slp-RED"; else fail "ablate-slp-wrong-red"; head -5 /tmp/t3ab_slp.out; fi
fi
cp /tmp/t3ab_opt2.ore stdlib/opt.ore
if tools/ore.sh --run tests/t3_vec/t3_slp_xbase_decline.ore >/tmp/t3ab_slpg.out 2>&1; then
  if grep -q "T3-SLP-XBASE-MATCH" /tmp/t3ab_slpg.out; then pass "restore-slp-GREEN"; else fail "restore-slp-no-MATCH"; fi
else
  fail "restore-slp-rc"
fi

# --- Phase 4: neuter the T3.5 stride validator (vf_vec_pat_stride_ok
# always true). The misaligned-pattern negative must then COMPILE
# (guard gone; the byte macro happily shuffles byte soup into lanes) —
# proving stride alignment is load-bearing, not advisory. Restore after.
cp stdlib/ir.ore /tmp/t3ab_ir2.ore
python3 - <<'PYEOF'
t = open('stdlib/ir.ore').read()
old = '''fn vf_vec_pat_stride_ok(head: ptr<IBlock>, nvregs: int, v: int, w: int) -> int {
    if (v < 0 || v >= nvregs) { return 0; }'''
assert t.count(old) == 1
t = t.replace(old, '''fn vf_vec_pat_stride_ok(head: ptr<IBlock>, nvregs: int, v: int, w: int) -> int {
    if (1 == 1) { return 1; }
    if (v < 0 || v >= nvregs) { return 0; }''', 1)
open('stdlib/ir.ore','w').write(t)
print('neutered vf_vec_pat_stride_ok')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_tbl_stride_neg.ore >/tmp/t3ab_stride.out 2>&1; then
  pass "ablate-stride-RED (misaligned compiles with guard gone)"
else
  fail "ablate-stride-still-rejects"; head -2 /tmp/t3ab_stride.out
fi
cp /tmp/t3ab_ir2.ore stdlib/ir.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_tbl_stride_neg.ore >/dev/null 2>/tmp/t3ab_strideg.out; then
  fail "restore-stride-stayed-compiling"
else
  if grep -q "element-stride alignment" /tmp/t3ab_strideg.out; then pass "restore-stride-GREEN"; else fail "restore-stride-wrong-reason"; fi
fi

# --- Phase 5: neuter the SLP cost decision (always fire). The cost
# unit's tie/decline pins must go RED (selection is cost-driven, not
# advisory); the fire pin stays green. Restore after.
cp stdlib/opt.ore /tmp/t3ab_opt3.ore
python3 - <<'PYEOF'
t = open('stdlib/opt.ore').read()
old = '''fn slp_cost_decide(scalar_cost: int, vector_cost: int) -> int {
    if (vector_cost < scalar_cost) { return 1; }
    return 0;
}'''
assert t.count(old) == 1
t = t.replace(old, '''fn slp_cost_decide(scalar_cost: int, vector_cost: int) -> int {
    if (1 == 1) { return 1; }
    if (vector_cost < scalar_cost) { return 1; }
    return 0;
}''', 1)
open('stdlib/opt.ore','w').write(t)
print('neutered slp_cost_decide')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_slp_cost_unit.ore >/tmp/t3ab_cost.out 2>&1; then
  fail "ablate-cost-stayed-green"
else
  if grep -q "MISMATCH cost-tie" /tmp/t3ab_cost.out; then pass "ablate-cost-RED (unprofitable selected with decide neutered)"; else fail "ablate-cost-wrong-red"; head -5 /tmp/t3ab_cost.out; fi
fi
cp /tmp/t3ab_opt3.ore stdlib/opt.ore
if tools/ore.sh --run tests/t3_vec/t3_slp_cost_unit.ore >/tmp/t3ab_costg.out 2>&1; then
  if grep -q "T3-SLP-COST-OK" /tmp/t3ab_costg.out; then pass "restore-cost-GREEN"; else fail "restore-cost-no-OK"; fi
else
  fail "restore-cost-rc"
fi

# --- Phase 6: neuter the FPCR startup pin (drop the msr). The artifact
# must lose the pin (the gate's fpcr-pin-present check would go RED);
# semantics still pass on ambient macOS precisely because the pin is
# what makes them ambient-independent. Restore after.
cp stdlib/backend_reg.ore /tmp/t3ab_bereg.ore
python3 - <<'PYEOF'
t = open('stdlib/backend_reg.ore').read()
old = '        c = reg_emit(c, "    msr fpcr, x2\\n");'
assert t.count(old) == 1, t.count(old)
t = t.replace(old, '', 1)
open('stdlib/backend_reg.ore','w').write(t)
print('neutered fpcr pin')
PYEOF
if tools/ore.sh --asm tests/t3_vec/t3_v128_fp_env_exec.ore 2>/dev/null | grep -q "msr fpcr"; then
  fail "ablate-fpcr-still-pinned"
else
  pass "ablate-fpcr-RED (pin absent with emission neutered)"
fi
cp /tmp/t3ab_bereg.ore stdlib/backend_reg.ore
if tools/ore.sh --asm tests/t3_vec/t3_v128_fp_env_exec.ore 2>/dev/null | grep -q "msr fpcr"; then
  pass "restore-fpcr-GREEN"
else
  fail "restore-fpcr-still-absent"
fi

# --- Phase 7: swap the unsigned-compare emission (cmhi <-> cmhs). The
# cmp equality-edge pins must go RED (mnemonic choice is load-bearing,
# not spelling); nothing else changes. Restore after.
cp stdlib/backend_reg.ore /tmp/t3ab_bereg2.ore
python3 - <<'PYEOF'
t = open('stdlib/backend_reg.ore').read()
old_hi = '        if (op == 22) { mn = "    cmhi "; }'
old_hs = '        if (op == 24) { mn = "    cmhs "; }'
assert t.count(old_hi) == 1 and t.count(old_hs) == 1
t = t.replace(old_hi, '        if (op == 22) { mn = "    cmhs "; }', 1)
t = t.replace(old_hs, '        if (op == 24) { mn = "    cmhi "; }', 1)
open('stdlib/backend_reg.ore','w').write(t)
print('swapped cmhi/cmhs emission')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_cmp_exec.ore >/tmp/t3ab_cmpswap.out 2>&1; then
  fail "ablate-cmpswap-stayed-green"
else
  if grep -q "cmpgt-u-eq" /tmp/t3ab_cmpswap.out; then pass "ablate-cmpswap-RED (equality edge flips)"; else fail "ablate-cmpswap-wrong-red"; head -5 /tmp/t3ab_cmpswap.out; fi
fi
cp /tmp/t3ab_bereg2.ore stdlib/backend_reg.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_cmp_exec.ore >/tmp/t3ab_cmpswapg.out 2>&1; then
  if grep -q "T3-VEC-CMP-MATCH" /tmp/t3ab_cmpswapg.out; then pass "restore-cmpswap-GREEN"; else fail "restore-cmpswap-no-MATCH"; fi
else
  fail "restore-cmpswap-rc"
fi

# --- Phase 8: neuter the crossing-vector spill rule (pool-allocate
# instead of forcing spills). The build must fail: either silent lane
# corruption (caller-saved Q dies across the call) or the loud
# ra_verify crossing-check abort (same rule enforced twice). The pressure test's post-call lanes must corrupt (silent). Restore.
cp stdlib/regalloc.ore /tmp/t3ab_regalloc.ore
python3 - <<'PYEOF'
t = open('stdlib/regalloc.ore').read()
old = '''        if (is_vec == 1) {
            if (x == 1) {
                lo = -2;
                hi = -3;
            } else {'''
assert t.count(old) == 1
t = t.replace(old, '''        if (is_vec == 1) {
            if (x == 1) {
                lo = target_vec_caller_lo();
                hi = target_vec_caller_hi();
            } else {''', 1)
open('stdlib/regalloc.ore','w').write(t)
print('neutered crossing-vector spill rule')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_pressure_exec.ore >/tmp/t3ab_spill.out 2>&1; then
  fail "ablate-spill-stayed-green"
else
  if grep -q "MISMATCH\|RA-INTERNAL" /tmp/t3ab_spill.out; then pass "ablate-spill-RED (spill rule load-bearing)"; else fail "ablate-spill-wrong-red"; head -5 /tmp/t3ab_spill.out; fi
fi
cp /tmp/t3ab_regalloc.ore stdlib/regalloc.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_pressure_exec.ore >/tmp/t3ab_spillg.out 2>&1; then
  if grep -q "T3-VEC-PRESSURE-MATCH" /tmp/t3ab_spillg.out; then pass "restore-spill-GREEN"; else fail "restore-spill-no-MATCH"; fi
else
  fail "restore-spill-rc"
fi

# --- Phase 9: neuter V128 element legality (front_vec128_intern
# accepts any element as u8). The elem_neg confusion probe (V128<int>)
# must then compile (gate would accept a bogus element); restore must
# reject with the element reason.
cp stdlib/front.ore /tmp/t3ab_front.ore
python3 - <<'PYEOF'
t = open('stdlib/front.ore').read()
old1 = '    if (elem < 210) { return -1; }'
old2 = '            if (elem != 222) { return -1; }'
assert t.count(old1) == 1 and t.count(old2) == 1
t = t.replace(old1, '    if (elem < 210) { elem = 214; }', 1)
t = t.replace(old2, '            if (elem != 222) { elem = 214; }', 1)
open('stdlib/front.ore','w').write(t)
print('neutered front_vec128_intern reject')
PYEOF
if tools/ore.sh --asm tests/t3_vec/t3_v128_elem_neg.ore >/dev/null 2>/tmp/t3ab_elem.out; then
  pass "ablate-elem-RED (bogus element accepted with check neutered)"
else
  fail "ablate-elem-still-rejects"; head -2 /tmp/t3ab_elem.out
fi
cp /tmp/t3ab_front.ore stdlib/front.ore
if tools/ore.sh --asm tests/t3_vec/t3_v128_elem_neg.ore >/dev/null 2>/tmp/t3ab_elemg.out; then
  fail "restore-elem-stayed-compiling"
else
  if grep -q "V128 element must be" /tmp/t3ab_elemg.out; then pass "restore-elem-GREEN"; else fail "restore-elem-wrong-reason"; fi
fi


# --- Phase 10: neuter the v0 vector-return homing (caller reads v1).
# Every vector-returning call yields stale values; the ABI call tests
# must go RED (return convention is load-bearing). Restore after.
cp stdlib/backend_reg.ore /tmp/t3ab_bereg3.ore
python3 - <<'PYEOF'
t = open('stdlib/backend_reg.ore').read()
old = '''                    if (is_vec_vreg(f, d) == 1) {
                        c2 = reg_store_dst(c2, f, d, "v0");'''
assert t.count(old) == 2
t = t.replace(old, '''                    if (is_vec_vreg(f, d) == 1) {
                        c2 = reg_store_dst(c2, f, d, "v1");''')
open('stdlib/backend_reg.ore','w').write(t)
print('neutered v0 return homing')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_abi_exec.ore >/tmp/t3ab_v0.out 2>&1; then
  fail "ablate-v0-stayed-green"
else
  if grep -q "MISMATCH" /tmp/t3ab_v0.out; then pass "ablate-v0-RED (vector returns mis-homed)"; else fail "ablate-v0-wrong-red"; head -5 /tmp/t3ab_v0.out; fi
fi
cp /tmp/t3ab_bereg3.ore stdlib/backend_reg.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_abi_exec.ore >/tmp/t3ab_v0g.out 2>&1; then
  if grep -q "T3-VEC-ABI-MATCH" /tmp/t3ab_v0g.out; then pass "restore-v0-GREEN"; else fail "restore-v0-no-MATCH"; fi
else
  fail "restore-v0-rc"
fi

# --- Phase 11: swap int vector add emission (add -> sub). The arith
# wrap pins must go RED (emission choice is load-bearing, proving the
# differentials catch semantic swaps beyond the P7 family). Restore.
cp stdlib/backend_reg.ore /tmp/t3ab_bereg4.ore
python3 - <<'PYEOF'
t = open('stdlib/backend_reg.ore').read()
old = '        if (op == 0) { mn = "    add "; }'
assert t.count(old) == 1
t = t.replace(old, '        if (op == 0) { mn = "    sub "; }', 1)
open('stdlib/backend_reg.ore','w').write(t)
print('swapped int vadd emission')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_arith_exec.ore >/tmp/t3ab_addswap.out 2>&1; then
  fail "ablate-addswap-stayed-green"
else
  if grep -q "MISMATCH" /tmp/t3ab_addswap.out; then pass "ablate-addswap-RED (wrap pins flip)"; else fail "ablate-addswap-wrong-red"; head -5 /tmp/t3ab_addswap.out; fi
fi
cp /tmp/t3ab_bereg4.ore stdlib/backend_reg.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_arith_exec.ore >/tmp/t3ab_addswapg.out 2>&1; then
  if grep -q "T3-VEC-ARITH-MATCH" /tmp/t3ab_addswapg.out; then pass "restore-addswap-GREEN"; else fail "restore-addswap-no-MATCH"; fi
else
  fail "restore-addswap-rc"
fi

# --- Phase 12: reverse the VRed lane visit order (accumulate
# last-to-first, init on first visit). The non-palindromic fadd order
# pin must go RED (lane-sequential order is load-bearing; there is no
# reassociating primitive to mutate — chains are the only lowering).
# Restore after.
cp stdlib/backend_reg.ore /tmp/t3ab_bereg5.ore
python3 - <<'PYEOF'
t = open('stdlib/backend_reg.ore').read()
old1 = '''        var lane = 0;
        while (lane < nlane) {'''
old2 = '                if (lane == 0) {'
old3 = '            lane = lane + 1;'
assert t.count(old1) == 1 and t.count(old2) == 2 and t.count(old3) == 1
t = t.replace(old1, '''        var lane = nlane - 1;
        while (lane >= 0) {''', 1)
t = t.replace(old2, '                if (lane == nlane - 1) {')
t = t.replace(old3, '            lane = lane - 1;', 1)
open('stdlib/backend_reg.ore','w').write(t)
print('reversed VRed lane order')
PYEOF
if tools/ore.sh --run tests/t3_vec/t3_v128_red_exec.ore >/tmp/t3ab_order.out 2>&1; then
  fail "ablate-order-stayed-green"
else
  if grep -q "fadd-order2" /tmp/t3ab_order.out; then pass "ablate-order-RED (sequence pin flips)"; else fail "ablate-order-wrong-red"; head -5 /tmp/t3ab_order.out; fi
fi
cp /tmp/t3ab_bereg5.ore stdlib/backend_reg.ore
if tools/ore.sh --run tests/t3_vec/t3_v128_red_exec.ore >/tmp/t3ab_orderg.out 2>&1; then
  if grep -q "T3-VEC-RED-MATCH" /tmp/t3ab_orderg.out; then pass "restore-order-GREEN"; else fail "restore-order-no-MATCH"; fi
else
  fail "restore-order-rc"
fi

# --- Tree must be byte-identical to the pre-ablation state.
if [ "$(shasum -a 256 stdlib/ir.ore | awk '{print $1}')" = "$sha_ir_before" ] && [ "$(shasum -a 256 stdlib/opt.ore | awk '{print $1}')" = "$sha_opt_before" ] && [ "$(shasum -a 256 stdlib/backend_reg.ore | awk '{print $1}')" = "$sha_bereg_before" ] && [ "$(shasum -a 256 stdlib/regalloc.ore | awk '{print $1}')" = "$sha_regalloc_before" ] && [ "$(shasum -a 256 stdlib/front.ore | awk '{print $1}')" = "$sha_front_before" ]; then
  pass "tree-restored"
else
  fail "tree-dirty"
fi
echo "T3-ABLATE: RED=$RED"
if [ "$RED" != "0" ]; then exit 1; fi
exit 0
