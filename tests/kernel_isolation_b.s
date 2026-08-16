    .text
.globl _ore_task
// ISOL-B (FZ-ISOL-001): an EL0 task attempts to WRITE another task's
// memory — task0's private page at VA 0x40008000 (kernel block 0 in this
// task's space, AP=0b00 + UXN). The store must fault; the kernel reports
// ISOL-KILL (FAR=0x40008000, W=1) and kills the task.
_ore_task:
    movz x0, #0x8000
    movk x0, #0x4000, lsl #16   // 0x40008000 = task0's private page
    mov  x1, #0x55
    str  x1, [x0]               // forbidden write (must fault)
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    _ore_task
