    .text
.globl _ore_task
// ISOL-D (FZ-ISOL-001): an EL0 task attempts to WRITE the page
// tables (VA 0x40010000, block 0). The store must fault; the kernel reports
// ISOL-KILL (FAR=0x40010000, W=1). EL0 must never modify translation tables.
_ore_task:
    movz x0, #0x0000
    movk x0, #0x4001, lsl #16   // 0x40010000 = page tables
    mov  x1, #0x55
    str  x1, [x0]               // forbidden write (must fault)
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    _ore_task
