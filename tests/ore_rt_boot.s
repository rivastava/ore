# ore_rt_boot.s — bare-metal entry for the ORE freestanding runtime demo.
# Sets a stack and jumps to the runtime test entry, then halts.
# Assembled by tools/ore_asm.py into a raw image booted via QEMU virt -bios.
    .text
.globl _start
_start:
    movz x0, #0x1000
    movk x0, #0x4000, lsl #16
    mov  sp, x0
    ldp  x29, x30, [sp, #-16]!
    mov  x29, sp
    bl   _rt_test
    b    _exit
