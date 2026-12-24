#!/bin/bash
# s0_gate.sh — surviving S0 correctness-spine proof (thin orchestrator).
#
# Exercise the language and verifier invariants through the
# CURRENT production paths (seed/obecir + tools/ore.sh; no cargo/Rust owner):
#
#   lowering boundary .... 6 s0_lowering_*.ore --run vs .expected (S0.4)
#   optimizer equivalence . s0_opt_harness.py O0==Oopt incl. adversarial (S0.5)
#   verifier fail-closed .. 10 s0_verify_* probes, each rejects (or accepts
#                           for the positive) for the recorded reason (S0.3)
#   backend/regalloc ...... 5 s0_backend_* structural probes (S0.6)
#   encoder rejection ..... 5 s0_encoder_malformed_*.s refused by BOTH the
#                           production encoder and the oracle (S0.7; prod
#                           decides, oracle agrees — same shape as
#                           asm_ore_diff's reject_two, finer taxonomy)
#   deterministic fuzz .... s0_ir_fuzz.py 20/20 + s0_fuzz.py seed 42 (S0.8)
#   semantics + determinism  s0_semantics.ore vs .expected, run twice
#                           byte-identical (S0.1/S0.2: no fabricated truth)
#
# Explicitly NOT restored (see findings doc):
#   "float literal must reject" — RETIRED-EXPLICIT by S1 (s1_gate owns FP).
#   ra_verify duplicate-spill/forbidden-reg sub-probes — never green since
#     birth (ra_verify is crossing-only at f30bd5d too); spill-range lives
#     in Test 1/vf_locs, invalid-loc in s0_verify_corrupt_locs.
#   s0 field-OOB upper-bound probe — S1.3 narrowed idx to byte offsets with
#     negativity-only checking; probe migrated to the surviving invariant.
#   IFn 14-field / missing-array-include spellings — migrated to current
#     shapes (S3-A declId, array.ore); S0.6 backend probes re-expressed via
#     layout_field_offset*/15-field FnSig/11-field StructDecl.
#
# Destructive ablations (verifier/opt/backend/encoder disable -> RED) live in
# closure validation (they patch production); this gate is non-destructive.
#
# Usage: tools/s0_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
WORK="${1:-build/sov-s0}"
mkdir -p "$WORK" || exit 1
HEAD=$(git rev-parse HEAD 2>/dev/null || echo unknown)
# An interrupted invocation must never expose an earlier green receipt.
printf 'gate=s0\nstatus=RUNNING\nhead=%s\n' "$HEAD" > "$WORK/receipt.txt" || exit 1

pass=0; fail=0
ok() { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "S0-FAIL: $1"; }

# 1. lowering boundary + semantics exact outputs.
for n in s0_lowering_arith s0_lowering_calls s0_lowering_cmp_bool s0_lowering_control s0_lowering_ptr_global s0_lowering_struct s0_lowering_divzero; do
    if "$ORE" --run "tests/$n.ore" > "$WORK/$n.out" 2> "$WORK/$n.err" \
        && diff -q "$WORK/$n.out" "tests/$n.expected" > /dev/null; then ok
    else bad "lowering $n"; head -4 "$WORK/$n.err" 2>/dev/null; fi
done
# FI-REQ-022-B lock-in (Option A): the historical unchecked
# aliasing form must LOWER-FAIL loudly (it is the retained negative;
# the migrated checked lane above runs clean).
if "$ORE" --run tests/s0_lowering_ptr_global_unchecked.ore > "$WORK/ptr_global_unchecked.out" 2> "$WORK/ptr_global_unchecked.err"; then
    bad "022-B unchecked-alias accepted (must LOWER-FAIL)"
elif grep -q "FI-REQ-022-B: unchecked thin-pointer index of 'p'" "$WORK/ptr_global_unchecked.err"; then ok
else bad "022-B unchecked-alias wrong reason"; head -3 "$WORK/ptr_global_unchecked.err"; fi
# FI-REQ-022 runtime trap (Option A): the eager out-of-bounds read
# traps loudly instead of yielding silent garbage.
if "$ORE" --run tests/s0_eager_oob_trap.ore > "$WORK/eager_oob.out" 2>&1; then
    bad "eager-OOB-trap missing (ran clean)"
elif grep -q "index out of range" "$WORK/eager_oob.out"; then ok
else bad "eager-OOB-trap wrong reason"; head -3 "$WORK/eager_oob.out"; fi
if "$ORE" --run tests/s0_semantics.ore > "$WORK/s0_semantics.out" 2> "$WORK/s0_semantics.err" \
    && diff -q "$WORK/s0_semantics.out" tests/s0_semantics.expected > /dev/null; then ok
else bad "semantics"; fi
# determinism: same program twice -> byte-identical (no fabricated truth).
if "$ORE" --run tests/s0_semantics.ore > "$WORK/s0_semantics.again" 2>"$WORK/again.err" && cmp -s "$WORK/s0_semantics.out" "$WORK/s0_semantics.again"; then ok
else bad "semantics nondeterministic"; fi

# 2. optimizer equivalence (harness decides; ORE-only, no cargo).
if python3 tools/s0_opt_harness.py > "$WORK/opt_harness.log" 2>&1; then ok
else bad "opt-harness"; tail -4 "$WORK/opt_harness.log"; fi

# 3. verifier probes (self-checking: rc 0 means the probe's verdict held).
for n in s0_verify_corrupt_bin_op s0_verify_corrupt_br_outside s0_verify_corrupt_cmp_op s0_verify_corrupt_dup_def s0_verify_corrupt_field_oob s0_verify_corrupt_locs s0_verify_corrupt_slot_oob s0_verify_corrupt_un_op s0_verify_corrupt_vreg_oob s0_verify_positive; do
    if "$ORE" --run "tests/$n.ore" > "$WORK/$n.out" 2> "$WORK/$n.err"; then ok
    else bad "verifier $n"; head -3 "$WORK/$n.err"; fi
done

# 4. backend/regalloc structural probes.
for n in s0_backend_positive s0_backend_field_ambiguous s0_backend_large_frame s0_backend_many_args s0_backend_reg_owner; do
    if "$ORE" --run "tests/$n.ore" > "$WORK/$n.out" 2> "$WORK/$n.err"; then ok
    else bad "backend $n"; head -3 "$WORK/$n.err"; fi
done

# 5. encoder malformed taxonomy: prod AND oracle must both refuse.
for n in branch imm mem mnemonic reg; do
    f="tests/s0_encoder_malformed_$n.s"
    python3 tools/ore_asm.py "$f" "$WORK/enc_o.bin" 0x40000000 > /dev/null 2>&1; o=$?
    ./tools/asm_ore.sh "$f" "$WORK/enc_p.bin" 0x40000000 > /dev/null 2>&1; p=$?
    if [ "$o" != 0 ] && [ "$p" != 0 ]; then ok
    else bad "encoder-malformed-$n accepted (oracle=$o prod=$p)"; fi
done

# 6. deterministic fuzz (seeded; cargo-less).
if python3 -u tools/s0_ir_fuzz.py > "$WORK/ir_fuzz.log" 2>&1; then ok
else bad "ir-fuzz"; tail -3 "$WORK/ir_fuzz.log"; fi
if python3 tools/s0_fuzz.py --seed 42 --count 10 --domain all > "$WORK/fuzz.log" 2>&1; then ok
else bad "fuzz"; tail -3 "$WORK/fuzz.log"; fi

{
    echo "gate=s0"
    echo "status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)"
    echo "head=$HEAD"
    echo "families=lowering:7 checked:2 semantics:2 opt:1 verifier:10 backend:5 encoder:5 fuzz:2"
    echo "pass=$pass"
    echo "fail=$fail"
} > "$WORK/receipt.txt"
cat "$WORK/receipt.txt"
[ "$fail" -eq 0 ]
