    .text
.globl _ore_task
// ISOL-E (FZ-ISOL-001): an EL0 task attempts to READ a privileged
// device — the GIC distributor at VA 0x08000000 (AP=0b00, EL1-only). The
// read must fault; the kernel reports ISOL-KILL (FAR=0x08000000, W=0).
_ore_task:
    movz x0, #0x0000
    movk x0, #0x0800, lsl #16   // 0x08000000 = GIC distributor
    ldr  x1, [x0]               // forbidden read (must fault)
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    _ore_task
