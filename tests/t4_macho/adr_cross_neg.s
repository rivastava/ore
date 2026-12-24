.section __TEXT,__text
.globl _f
_f:
    adr x0, _d
    ret
.section __DATA,__data
_d:
    .quad 0
