    .text
.globl _ore_task
// ISOL-C (FZ-ISOL-001): an EL0 task attempts to WRITE KERNEL code
// (VA 0x40000000, block 0: AP=0b00 + UXN in this task's space). The store
// must fault; the kernel reports ISOL-KILL (FAR=0x40000000, W=1).
_ore_task:
    movz x0, #0x0000
    movk x0, #0x4000, lsl #16   // 0x40000000 = kernel code
    mov  x1, #0x55
    str  x1, [x0]               // forbidden write (must fault)
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    _ore_task
