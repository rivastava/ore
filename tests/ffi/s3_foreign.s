.text
.globl _ore_apply
_ore_apply:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x16, x0
    mov x0, x1
    blr x16
    ldp x29, x30, [sp], #16
    ret

.globl _ore_pair_sum
_ore_pair_sum:
    ldr x1, [x0, #8]
    ldr x0, [x0]
    add x0, x0, x1
    ret
