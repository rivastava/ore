#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_leak_census.sh — T1 target-boundary census (TGT-01 exit proof).
#
# Every AArch64 spelling above the realization boundary is an illegal leak.
# Mnemonic spellings and raw encodings are legitimate ONLY inside the
# realization allowlist (emitters, assembler/encoder, arch leaves, kernel,
# table generator). Bare architectural LIMITS must appear only in
# target_aarch64.ore (owner), vm_desc.ore (owner) or the documented
# realization files whose values are cross-checked against the target at
# entry (machine.ore conf cross-check, kernel.s patched slots).
#
# Exit 0 with ILLEGAL=0/AMBIGUOUS=0/DUPLICATE=0, else exit 1 listing hits.
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
report() { echo "LEAK-CENSUS FAIL: $1"; fail=1; }

# 1. Mnemonic/arch-spelling patterns must not occur in shared pipeline files.
SHARED="stdlib/front.ore stdlib/ir.ore stdlib/lower.ore stdlib/opt.ore stdlib/loops.ore stdlib/interp.ore stdlib/layout.ore stdlib/module.ore stdlib/span.ore stdlib/regalloc.ore"
MNEM='stp x29|mov x29|x16, sp|sxtw|uxtw|sxtb|uxtb|sxth|uxth|movz |movk |, lsl #|lsr #|svc #0|CNTPCT|CNTFRQ|adrp |, xzr|, wzr|fmov |fcvt|scvtf|ucvtf|fcvtzs|fcvtzu|fneg |cset |ldaxr|stlxr|dmb |dsb |tlbi | mrs | msr |eret|bl _ore|bl _malloc|bl _strlen|bl _strcmp|bl _printf|\[sp, #|\[x29'
for f in $SHARED; do
    if grep -nE "$MNEM" "$f" | grep -v '^.*://' | grep -q .; then
        report "arch spelling in shared file $f:"
        grep -nE "$MNEM" "$f" | grep -v '^.*://' | head -n 5
    fi
done

# 2. Bare architectural limits must not decide in shared/consumer files.
#    Owners: target_aarch64.ore, vm_desc.ore. Realization with entry
#    cross-check: machine.ore (conf validated vs target), kernel.s (patched
#    slots), tests/kernel-adjacent .s. Forbidden everywhere else in ore/.
LIMITED="stdlib/ir.ore stdlib/lower.ore stdlib/regalloc.ore stdlib/backend_reg.ore stdlib/ircodegen.ore stdlib/backend.ore stdlib/opt.ore stdlib/front.ore stdlib/interp.ore stdlib/layout.ore stdlib/arch.ore stdlib/clock.ore stdlib/vfs.ore"
for f in $LIMITED; do
    # strip comment lines; look for the exact immediate facts
    code=$(grep -v '^\s*//' "$f" | grep -v '^\s*\*')
    for lit in 32760 16380 134217728; do
        if echo "$code" | grep -qw "$lit"; then
            report "bare limit $lit in $f (must come from target_aarch64.ore)"
        fi
    done
done

# 3. Positive check: known decision sites must call the target boundary.
need() {
    if ! grep -q "$2" "$1"; then report "missing target call $2 in $1"; fi
}
need stdlib/ir.ore target_loc_gp_min
need stdlib/ir.ore target_abi_max_extern
need stdlib/ir.ore target_width_is_w
need stdlib/regalloc.ore target_gp_callee_lo
need stdlib/regalloc.ore target_enc_callee
need stdlib/backend_reg.ore target_gp_phys
need stdlib/backend_reg.ore target_ext_op
need stdlib/backend_reg.ore target_fcvt_op
need stdlib/backend_reg.ore target_mem_ldr_ok
need stdlib/backend_reg.ore target_frame_size
need stdlib/backend_reg.ore target_abi_max_internal
need stdlib/backend_reg.ore target_branch_b_max
need stdlib/ircodegen.ore target_mem_ldr_ok_w
need stdlib/ircodegen.ore target_word_bytes
need stdlib/backend.ore target_mem_ldr_ok_w
need stdlib/machine.ore target_page_size
need stdlib/machine.ore K_DYN_POOL_BASE
need stdlib/kern.ore task_img_base
need stdlib/kern.ore dyn_pool_base
need stdlib/obec-ir.ore target_validate
# 4. Duplicate-truth scan: pool/task addresses single-sourced.
#    The addresses may appear ONLY in: machine.conf* (owner), plan-derived
#    text (comments ok), and kernel.s slot docs. Code literals forbidden.
for f in stdlib/kern.ore stdlib/machine.ore tools/check_layout_assert.py tools/machine_desc.py; do
    code=$(grep -v '^\s*//' "$f" | grep -v '^\s*\*' | grep -v '^\s*#')
    if echo "$code" | grep -q '0x43000000\|0x43100000'; then
        report "pool literal in code of $f (owner is machine.conf)"
    fi
done
for f in stdlib/kern.ore; do
    code=$(grep -v '^\s*//' "$f" | grep -v '^\s*\*' | grep -v '^\s*#')
    if echo "$code" | grep -q '0x40800000\|0x40c00000'; then
        report "task-image literal in code of $f (owner is machine.conf via plan slots)"
    fi
done

if [ "$fail" -eq 0 ]; then
    echo "LEAK-CENSUS PASS: illegal=0 ambiguous=0 duplicate=0"
fi
exit "$fail"
