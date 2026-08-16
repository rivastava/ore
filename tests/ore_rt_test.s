# ore_rt_test.s — freestanding test program for the ORE runtime (ore_rt.s).
# Prints a message and an integer to the PL011 UART via the ORE _printf.
    .text
.globl _rt_test
_rt_test:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    adrp x0, Lmsg@PAGE
    add  x0, x0, Lmsg@PAGEOFF
    mov  x1, x0
    bl   _printf
    adrp x0, Lfmt@PAGE
    add  x0, x0, Lfmt@PAGEOFF
    mov  x1, #2026
    bl   _printf
    ldp  x29, x30, [sp], #16
    ret
.section __TEXT,__const
Lmsg: .asciz "ORE HAS THE MACHINE\n"
Lfmt: .asciz "n=%lld"
