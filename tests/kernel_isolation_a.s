    .text
.globl _ore_task
// ISOL-A (FZ-ISOL-001): an EL0 task attempts to READ another task's
// memory — task0's private page at VA 0x40008000. In THIS task's address
// space that VA is kernel block 0 (AP=0b00 + UXN): the read must fault, and
// the kernel must report ISOL-KILL (FAR=0x40008000, W=0) and kill the task
// instead of hanging the system. If the read somehow succeeds, print '!'.
_ore_task:
    movz x0, #0x8000
    movk x0, #0x4000, lsl #16   // 0x40008000 = task0's private page
    ldr  x1, [x0]               // forbidden read (must fault)
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    _ore_task
