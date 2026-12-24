# ore_boot_main.s — bare-metal entry for ORE-compiled programs: sets a stack
# and calls the ORE-compiled _main, then halts via _exit.
# Assembled by tools/ore_asm.py into a raw image booted via QEMU virt -bios.
    .text
.globl _start
_start:
    movz x0, #0x1000
    movk x0, #0x4000, lsl #16
    mov  sp, x0
    ldp  x29, x30, [sp, #-16]!
    mov  x29, sp
    bl   _main
    b    _exit
