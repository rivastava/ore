# litmus_boot.s — T3 X1 minimal 2-vCPU litmus bootstrap.
#
# Loaded by tools/ore_boot_loader.s (flash -> RAM copy, then jump to _entry).
# This file owns ONLY machine scaffolding:
#   _entry                  identity MMU (Normal WB RAM, Device UART) + main
#   _x1_secondary_tramp     CPU1 entry: own stack, same page tables, secondary
#   _litmus_putc            PL011 polled byte output
#   _litmus_entry_addr      physical address of the CPU1 entry (PSCI CPU_ON)
#   _litmus_cpu_on          PSCI CPU_ON via HVC (QEMU virt, EL1)
#
# The litmus body itself (shared statics, atomic operations, round handshakes)
# is ORE source compiled by the production pipeline; every atomic instruction
# in the evidence stream comes from the ORE compiler and the ORE assembler.

    .text
.globl _entry
_entry:
    bl  _x1_mmu_enable
    bl  _main
    b   _x1_halt

.globl _x1_secondary_tramp
_x1_secondary_tramp:
    adr x0, _x1_cpu1_stack_top
    mov sp, x0
    bl  _x1_mmu_enable
    bl  _x1_secondary
    b   _x1_halt

_x1_halt:
    b   _x1_halt

# Identity map 0..2GiB with 2MiB blocks; RAM is Normal WB, the UART block is
# Device-nGnRnE. Exclusive/ordered accesses require Normal memory, so the
# harness must not run MMU-off (Device default attributes would make the
# evidence architecturally invalid even where QEMU accepts it).
_x1_mmu_enable:
    adr x0, _x1_pt_l1
    adr x1, _x1_pt_l2_0
    add x1, x1, #3
    str x1, [x0]
    adr x1, _x1_pt_l2_1
    add x1, x1, #3
    str x1, [x0, #8]
    # L2_0: [0, 1GiB) Normal WB
    adr x1, _x1_pt_l2_0
    movz x2, #0x0701
    movz x6, #0x20, lsl #16
    mov  x3, xzr
    mov  x4, xzr
fill0:
    orr  x5, x2, x3
    str  x5, [x1, x4, lsl #3]
    add  x3, x3, x6
    add  x4, x4, #1
    cmp  x4, #512
    b.lo fill0
    # UART 2MiB block (index 72) Device-nGnRnE
    movz x2, #0x0705
    movz x3, #0x0900, lsl #16
    orr  x5, x2, x3
    movz x4, #72
    str  x5, [x1, x4, lsl #3]
    # L2_1: [1GiB, 2GiB) Normal WB
    adr x1, _x1_pt_l2_1
    movz x2, #0x0701
    movz x6, #0x20, lsl #16
    movz x3, #0x4000, lsl #16
    mov  x4, xzr
fill1:
    orr  x5, x2, x3
    str  x5, [x1, x4, lsl #3]
    add  x3, x3, x6
    add  x4, x4, #1
    cmp  x4, #512
    b.lo fill1
    movz x0, #0x00ff
    msr  mair_el1, x0
    movz x0, #0x3519
    movk x0, #0xb519, lsl #16
    movk x0, #0x0002, lsl #32
    msr  tcr_el1, x0
    adr  x0, _x1_pt_l1
    msr  ttbr0_el1, x0
    dsb  sy
    tlbi vmalle1
    dsb  sy
    isb
    movz x0, #0x1805
    movk x0, #0x30d0, lsl #16
    msr  sctlr_el1, x0
    isb
    ret

.globl _litmus_putc
_litmus_putc:
    movz x1, #0x0900, lsl #16
lp_wait:
    ldrb w2, [x1, #0x18]
    movz w3, #0x20
    and  w4, w2, w3
    cbnz w4, lp_wait
    strb w0, [x1]
    ret

.globl _litmus_entry_addr
_litmus_entry_addr:
    adr x0, _x1_secondary_tramp
    ret

.globl _litmus_cpu_on
_litmus_cpu_on:
    mov  x3, x2
    mov  x2, x1
    mov  x1, x0
    movz x0, #3
    movk x0, #0xc400, lsl #16
    hvc  #0
    ret

    # The data section's absolute address is base + text size, so the text
    # must end on a 4 KiB boundary for the page tables to be TTBR0-aligned.
    .align 12
    .section __DATA,__data
    .p2align 12
_x1_pt_l1:
    .space 4096
_x1_pt_l2_0:
    .space 4096
_x1_pt_l2_1:
    .space 4096
    .p2align 4
_x1_cpu1_stack:
    .space 16384
_x1_cpu1_stack_top:
