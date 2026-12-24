# arch_aarch64.s — the irreducible AArch64 leaves behind stdlib/arch.ore (M11.2).
#
# Each symbol below is exactly one narrow architectural mechanism. A leaf:
#   - takes args in x0..x3 (AAPCS64 register args, the existing extern ABI)
#   - returns in x0 (or directly returns a syscall's kernel-written x0)
#   - preserves x19-x28 and x29/x30 (never touched)
#   - clobbers only caller-saved registers it names
#   - contains NO system policy and NO machine address constant (addresses/
#     values are supplied by the ORE caller, model-derived where applicable)
#
# Every leaf is a leaf function (no nested bl), so no x29/x30 frame is needed.
# The one exception is that after `svc` the kernel may reschedule the caller;
# the kernel's full-frame save/restore (kernel.s) preserves the caller's
# context across that, so a plain `ret` is still correct.
#
# Both the production ORE assembler (stdlib/assembler.ore via tools/asm_ore.sh)
# and the differential oracle (tools/ore_asm.py) encode these instructions —
# they are the same mnemonics kernel.s uses; stdlib/arch_aarch64.s is part of
# the asm_ore_diff corpus.

    .text

# ---- EL0 leaves ----

# _arch_svc3: x3 is already the syscall number; move it to x8 (the kernel's
# syscall-number register) and trap. a0..a2 already sit in x0..x2.
.globl _arch_svc3
_arch_svc3:
    mov  x8, x3
    svc  #0
    ret

# Typed SVC-trap leaves (kernel.s numbers 1-8): fix the number in x8, trap.
.globl _arch_svc_putchar
_arch_svc_putchar:
    mov  x8, #1
    svc  #0
    ret

.globl _arch_svc_exit
_arch_svc_exit:
    mov  x8, #2
    svc  #0
    ret

.globl _arch_svc_alloc
_arch_svc_alloc:
    mov  x8, #3
    svc  #0
    ret

.globl _arch_svc_free
_arch_svc_free:
    mov  x8, #4
    svc  #0
    ret

.globl _arch_svc_open
_arch_svc_open:
    mov  x8, #5
    svc  #0
    ret

.globl _arch_svc_lseek
_arch_svc_lseek:
    mov  x8, #6
    svc  #0
    ret

.globl _arch_svc_read
_arch_svc_read:
    mov  x8, #7
    svc  #0
    ret

.globl _arch_svc_close
_arch_svc_close:
    mov  x8, #8
    svc  #0
    ret

.globl _arch_svc_auth_derive
_arch_svc_auth_derive:
    mov  x8, #9
    svc  #0
    ret

.globl _arch_svc_auth_revoke
_arch_svc_auth_revoke:
    mov  x8, #10
    svc  #0
    ret

.globl _arch_svc_auth_destroy
_arch_svc_auth_destroy:
    mov  x8, #11
    svc  #0
    ret

# _cap_id: identity copy of a Cap word to int (T0 R6: observation, not
# manufacture — the forge wall and slot table still govern every use).
# Cap values are immediate words (R5 const lowering), so no dereference.
.globl _cap_id
_cap_id:
    mov  x0, x0
    ret
# _handle_slot: project field 0 (slot) from a Handle reference (T0 R6; T2
# I1 borrow form). Move-only one-field structs are boxed: a Handle value
# is a pointer to the {slot} object, and `&h` is the address of the word
# holding that pointer. Two loads therefore reach the slot. ORE-side
# opacity forbids field reads, so the word crosses here and all policy
# stays in ORE.
.globl _handle_slot
_handle_slot:
    ldr  x0, [x0]
    ldr  x0, [x0]
    ret
# _arch_str_term: wrap a malloc'd byte buffer as a NUL-terminated str.
# x0 = buffer, x1 = length; the caller (rt.ore vfs_buf_alloc) owns the
# OOM policy, so this leaf only terminates.
.globl _arch_str_term
_arch_str_term:
    strb wzr, [x0, x1]
    ret

.globl _arch_svc_auth_state_hash
_arch_svc_auth_state_hash:
    mov  x8, #12
    svc  #0
    ret

.globl _arch_svc_dyn_alloc
_arch_svc_dyn_alloc:
    mov  x8, #13
    svc  #0
    ret

.globl _arch_svc_dyn_map
_arch_svc_dyn_map:
    mov  x8, #14
    svc  #0
    ret

.globl _arch_svc_dyn_free
_arch_svc_dyn_free:
    mov  x8, #15
    svc  #0
    ret

.globl _arch_svc_open_auth
_arch_svc_open_auth:
    mov  x8, #16
    svc  #0
    ret

.globl _arch_svc_mbox_send
_arch_svc_mbox_send:
    mov  x8, #17
    svc  #0
    ret

.globl _arch_svc_mbox_recv
_arch_svc_mbox_recv:
    mov  x8, #18
    svc  #0
    ret

.globl _arch_svc_lseek_auth
_arch_svc_lseek_auth:
    mov  x8, #19
    svc  #0
    ret

.globl _arch_svc_read_auth
_arch_svc_read_auth:
    mov  x8, #20
    svc  #0
    ret

# _arch_svc_read_auth_off: SVC 20 with the buffer offset applied by the
# leaf (x1 = buf + x2), so ORE can complete short transfers into one
# buffer without untyped pointer arithmetic. The kernel validates every
# page of the resulting [buf+off, buf+off+len) range.
.globl _arch_svc_read_auth_off
_arch_svc_read_auth_off:
    add  x1, x1, x2
    mov  x2, x3
    mov  x8, #20
    svc  #0
    ret

# _arch_svc_read_bytes / _arch_svc_read_bytes_off: SVC 20 byte-range reads.
# x1 = Slice<u8> descriptor {base,len}; the leaf loads the base into the
# wire register. ORE policy has already validated the [0,len) window
# against the descriptor length, so the leaf performs no bounds work.
.globl _arch_svc_read_bytes
_arch_svc_read_bytes:
    ldr  x1, [x1]
    mov  x8, #20
    svc  #0
    ret

.globl _arch_svc_read_bytes_off
_arch_svc_read_bytes_off:
    ldr  x9, [x1]
    add  x1, x9, x2
    mov  x2, x3
    mov  x8, #20
    svc  #0
    ret

.globl _arch_svc_close_auth
_arch_svc_close_auth:
    mov  x8, #21
    svc  #0
    ret

.globl _arch_svc_auth_root
_arch_svc_auth_root:
    mov  x8, #23
    svc  #0
    ret

.globl _arch_svc_auth_query
_arch_svc_auth_query:
    mov  x8, #24
    svc  #0
    ret

.globl _arch_svc_mmio_load_auth
_arch_svc_mmio_load_auth:
    mov  x8, #25
    svc  #0
    ret

.globl _arch_svc_mmio_store_auth
_arch_svc_mmio_store_auth:
    mov  x8, #26
    svc  #0
    ret

# _arch_svc_time: SVC 27 — EL1 reads CNTPCT_EL0 and returns raw physical
# counter ticks. Read-only machine fact; there is no authority row.
.globl _arch_svc_time
_arch_svc_time:
    mov  x8, #27
    svc  #0
    ret

# _arch_svc_time_freq: SVC 28 — EL1 reads CNTFRQ_EL0 and returns the
# counter frequency in Hz.
.globl _arch_svc_time_freq
_arch_svc_time_freq:
    mov  x8, #28
    svc  #0
    ret

# _arch_mmio_write8: strb w1 -> [x0]
.globl _arch_mmio_write8
_arch_mmio_write8:
    strb w1, [x0]
    ret

# _arch_mmio_read8: ldrb w0 <- [x0]
.globl _arch_mmio_read8
_arch_mmio_read8:
    ldrb w0, [x0]
    ret

# _arch_mmio_write32: str w1 -> [x0]
.globl _arch_mmio_write32
_arch_mmio_write32:
    str  w1, [x0]
    ret

# _arch_mmio_read32: ldr w0 <- [x0]
.globl _arch_mmio_read32
_arch_mmio_read32:
    ldr  w0, [x0]
    ret

# ---- EL1 leaves ----

# _arch_read_timer: physical counter.
.globl _arch_read_timer
_arch_read_timer:
    mrs  x0, cntpct_el0
    ret

# _arch_read_timer_freq: CNTFRQ_EL0 (ticks per second). EL1 leaf: while
# CNTKCTL_EL1.EL0PCTEN is clear an EL0 read of the counter/frequency
# traps, so EL0 tasks reach both through SVC 27/28.
.globl _arch_read_timer_freq
_arch_read_timer_freq:
    mrs  x0, cntfrq_el0
    ret

# _arch_set_timer: CNTP_TVAL_EL0 = ticks (countdown), CNTP_CTL_EL0 = enable.
# The interrupt delivery policy (daif/vectors) belongs to the caller.
.globl _arch_set_timer
_arch_set_timer:
    msr  cntp_tval_el0, x0
    movz x9, #1
    msr  cntp_ctl_el0, x9
    ret

# _arch_tlbi_all: invalidate all stage-1 EL1/EL0 translations, ordered.
.globl _arch_tlbi_all
_arch_tlbi_all:
    tlbi vmalle1
    dsb  sy
    isb
    ret

# _arch_set_vbar: install the EL1 exception vectors.
.globl _arch_set_vbar
_arch_set_vbar:
    msr  vbar_el1, x0
    isb
    ret

# _arch_pipeline_sync
.globl _arch_pipeline_sync
_arch_pipeline_sync:
    isb
    ret

# _arch_data_barrier
.globl _arch_data_barrier
_arch_data_barrier:
    dsb  sy
    ret

# Exception-state reads.
.globl _arch_read_esr
_arch_read_esr:
    mrs  x0, esr_el1
    ret

.globl _arch_read_far
_arch_read_far:
    mrs  x0, far_el1
    ret

.globl _arch_read_ttbr0
_arch_read_ttbr0:
    mrs  x0, ttbr0_el1
    ret

.globl _arch_read_spsr
_arch_read_spsr:
    mrs  x0, spsr_el1
    ret

.globl _arch_mmio_read64
_arch_mmio_read64:
    ldr  x0, [x0]
    ret

.globl _arch_mmio_write64
_arch_mmio_write64:
    str  x1, [x0]
    ret

# ---- execution boundary (EL1, noreturn; consumer = M11.4 kernel migration) ----
# The exact context-install sequence of kernel.s _fresh_task/_restore_frame,
# packaged as a typed leaf: SP_EL0 x0, ELR_EL1 x1, SPSR_EL1 x2, TTBR0_EL1 x3,
# then full TLB flush and eret into the user task. The caller makes every
# choice (frame contents, which task); this leaf only installs and enters.
# Ordering: page-table writes → dsb ishst → msr ttbr0 → tlbi → dsb → isb
# (ARM DDI0487 B2.6.2). The dsb ishst before ttbr0 ensures prior table
# writes are visible before the translation regime switch.
.globl _arch_enter_user
_arch_enter_user:
    msr  sp_el0, x0
    msr  elr_el1, x1
    msr  spsr_el1, x2
    dsb  ishst
    msr  ttbr0_el1, x3
    tlbi vmalle1
    dsb  ish
    isb
    eret
