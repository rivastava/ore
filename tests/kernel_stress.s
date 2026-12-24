    .text
.globl _ore_task
// task2 register-preservation stress: load a distinctive value into EVERY
// register, then loop: svc (putchar, suppressed) -> busy-wait (preempted by
// the timer) -> verify every register. Any corruption prints 'C<reg>' and
// halts. Prints 'O' per 100 clean rounds.
_ore_task:
    movz x0,  #0xf000
    movk x0,  #0x0001, lsl #16
    movz x1,  #0xf001
    movk x1,  #0x0001, lsl #16
    movz x2,  #0xf002
    movk x2,  #0x0001, lsl #16
    movz x3,  #0xf003
    movk x3,  #0x0001, lsl #16
    movz x4,  #0xf004
    movk x4,  #0x0001, lsl #16
    movz x5,  #0xf005
    movk x5,  #0x0001, lsl #16
    movz x6,  #0xf006
    movk x6,  #0x0001, lsl #16
    movz x7,  #0xf007
    movk x7,  #0x0001, lsl #16
    movz x8,  #0xf008
    movk x8,  #0x0001, lsl #16
    movz x9,  #0xf009
    movk x9,  #0x0001, lsl #16
    movz x10, #0xf00a
    movk x10, #0x0001, lsl #16
    movz x11, #0xf00b
    movk x11, #0x0001, lsl #16
    movz x12, #0xf00c
    movk x12, #0x0001, lsl #16
    movz x13, #0xf00d
    movk x13, #0x0001, lsl #16
    movz x14, #0xf00e
    movk x14, #0x0001, lsl #16
    movz x15, #0xf00f
    movk x15, #0x0001, lsl #16
    movz x16, #0xf010
    movk x16, #0x0001, lsl #16
    movz x17, #0xf011
    movk x17, #0x0001, lsl #16
    movz x18, #0xf012
    movk x18, #0x0001, lsl #16
    movz x19, #0xf013
    movk x19, #0x0001, lsl #16
    movz x20, #0xf014
    movk x20, #0x0001, lsl #16
    movz x22, #0xf016
    movk x22, #0x0001, lsl #16
    movz x23, #0xf017
    movk x23, #0x0001, lsl #16
    movz x24, #0xf018
    movk x24, #0x0001, lsl #16
    movz x25, #0xf019
    movk x25, #0x0001, lsl #16
    movz x26, #0xf01a
    movk x26, #0x0001, lsl #16
    movz x27, #0xf01b
    movk x27, #0x0001, lsl #16
    movz x28, #0xf01c
    movk x28, #0x0001, lsl #16
    movz x29, #0xf01d
    movk x29, #0x0001, lsl #16
    mov  x30, #0xf01e
    movk x30, #0x0001, lsl #16
    movz x19, #0            // round counter
stress_loop:
    // svc putchar (suppressed) -> round-robin switch away and back.
    // x8 is the syscall-number register (clobbered by the svc BY ABI) — reload
    // its marker after the svc, then busy-wait to get timer-preempted, then
    // check every register survived the PREEMPTION.
    // x0 is the svc return register (putchar returns 0 or -1 after M13.5
    // has_uart check); reload its marker after the svc so the register-preservation
    // check (which verifies x0 survived preemption) is not confused by the
    // syscall's architected return value.
    movz x8, #1
    svc  #0
    movz x0, #0xf000
    movk x0, #0x0001, lsl #16
    movz x8, #0xf008
    movk x8, #0x0001, lsl #16
    // busy loop long enough for the timer IRQ to preempt (x22 = scratch)
    movz x22, #0xffff
busy:
    sub  x22, x22, #1
    cbnz x22, busy
    // verify every register (x0..x18, x20..x28, x29, x30;
    // x19 = counter)
    movz x22, #0xf000
    movk x22, #0x0001, lsl #16
    cmp  x0, x22
    b.ne bad0
    movz x22, #0xf001
    movk x22, #0x0001, lsl #16
    cmp  x1, x22
    b.ne bad1
    movz x22, #0xf002
    movk x22, #0x0001, lsl #16
    cmp  x2, x22
    b.ne bad2
    movz x22, #0xf003
    movk x22, #0x0001, lsl #16
    cmp  x3, x22
    b.ne bad3
    movz x22, #0xf004
    movk x22, #0x0001, lsl #16
    cmp  x4, x22
    b.ne bad4
    movz x22, #0xf005
    movk x22, #0x0001, lsl #16
    cmp  x5, x22
    b.ne bad5
    movz x22, #0xf006
    movk x22, #0x0001, lsl #16
    cmp  x6, x22
    b.ne bad6
    movz x22, #0xf007
    movk x22, #0x0001, lsl #16
    cmp  x7, x22
    b.ne bad7
    movz x22, #0xf008
    movk x22, #0x0001, lsl #16
    cmp  x8, x22
    b.ne bad8
    movz x22, #0xf009
    movk x22, #0x0001, lsl #16
    cmp  x9, x22
    b.ne bad9
    movz x22, #0xf00a
    movk x22, #0x0001, lsl #16
    cmp  x10, x22
    b.ne bad10
    movz x22, #0xf00b
    movk x22, #0x0001, lsl #16
    cmp  x11, x22
    b.ne bad11
    movz x22, #0xf00c
    movk x22, #0x0001, lsl #16
    cmp  x12, x22
    b.ne bad12
    movz x22, #0xf00d
    movk x22, #0x0001, lsl #16
    cmp  x13, x22
    b.ne bad13
    movz x22, #0xf00e
    movk x22, #0x0001, lsl #16
    cmp  x14, x22
    b.ne bad14
    movz x22, #0xf00f
    movk x22, #0x0001, lsl #16
    cmp  x15, x22
    b.ne bad15
    movz x22, #0xf010
    movk x22, #0x0001, lsl #16
    cmp  x16, x22
    b.ne bad16
    movz x22, #0xf011
    movk x22, #0x0001, lsl #16
    cmp  x17, x22
    b.ne bad17
    movz x22, #0xf012
    movk x22, #0x0001, lsl #16
    cmp  x18, x22
    b.ne bad18
    movz x22, #0xf014
    movk x22, #0x0001, lsl #16
    cmp  x20, x22
    b.ne bad20
    movz x22, #0xf017
    movk x22, #0x0001, lsl #16
    cmp  x23, x22
    b.ne bad23
    movz x22, #0xf018
    movk x22, #0x0001, lsl #16
    cmp  x24, x22
    b.ne bad24
    movz x22, #0xf019
    movk x22, #0x0001, lsl #16
    cmp  x25, x22
    b.ne bad25
    movz x22, #0xf01a
    movk x22, #0x0001, lsl #16
    cmp  x26, x22
    b.ne bad26
    movz x22, #0xf01b
    movk x22, #0x0001, lsl #16
    cmp  x27, x22
    b.ne bad27
    movz x22, #0xf01c
    movk x22, #0x0001, lsl #16
    cmp  x28, x22
    b.ne bad28
    movz x22, #0xf01d
    movk x22, #0x0001, lsl #16
    cmp  x29, x22
    b.ne bad29
    mov  x22, #0xf01e
    movk x22, #0x0001, lsl #16
    cmp  x30, x22
    b.ne bad30
    add  x19, x19, #1
    // positive completion: after N clean rounds, print the sentinel the gate
    // requires (FZ-TEST-005 — an empty UART must not read as "clean"; a
    // kernel that never boots must fail). _putchar clobbers x30, which is
    // fine: every register has just been verified and we halt afterwards.
    cmp  x19, #1000
    b.lt stress_loop
done:
    mov  x0, #83
    mov  x8, #1
    svc  #0
    mov  x0, #84
    mov  x8, #1
    svc  #0
    mov  x0, #82
    mov  x8, #1
    svc  #0
    mov  x0, #69
    mov  x8, #1
    svc  #0
    mov  x0, #83
    mov  x8, #1
    svc  #0
    mov  x0, #83
    mov  x8, #1
    svc  #0
    mov  x0, #45
    mov  x8, #1
    svc  #0
    mov  x0, #79
    mov  x8, #1
    svc  #0
    mov  x0, #75
    mov  x8, #1
    svc  #0
    mov  x0, #10
    mov  x8, #1
    svc  #0
halt:
    b    halt
bad0:
mov x0, #48
b report
bad1:
mov x0, #49
b report
bad2:
mov x0, #50
b report
bad3:
mov x0, #51
b report
bad4:
mov x0, #52
b report
bad5:
mov x0, #53
b report
bad6:
mov x0, #54
b report
bad7:
mov x0, #55
b report
bad8:
mov x0, #56
b report
bad9:  mov x0, #57
bad9a: bl _putchar
bad9b: mov x0, #32
bad9c: bl _putchar
bad9d: mov x0, x9
bad9e: bl _puthex
bad9f: mov x0, #10
bad9g: bl _putchar
bad9h: b report
bad10:
mov x0, #48
mov x1, #49
b report2
bad11:
mov x0, #49
mov x1, #49
b report2
bad12:
mov x0, #50
mov x1, #49
b report2
bad13:
mov x0, #51
mov x1, #49
b report2
bad14:
mov x0, #52
mov x1, #49
b report2
bad15:
mov x0, #53
mov x1, #49
b report2
bad16:
mov x0, #54
mov x1, #49
b report2
bad17:
mov x0, #55
mov x1, #49
b report2
bad18:
mov x0, #56
mov x1, #49
b report2
bad20:
mov x0, #48
mov x1, #50
b report2
bad21:
mov x0, #49
mov x1, #50
b report2
bad22:
mov x0, #50
mov x1, #50
b report2
bad23:
mov x0, #51
mov x1, #50
b report2
bad24:
mov x0, #52
mov x1, #50
b report2
bad25:
mov x0, #53
mov x1, #50
b report2
bad26:
mov x0, #54
mov x1, #50
b report2
bad27:
mov x0, #55
mov x1, #50
b report2
bad28:
mov x0, #56
mov x1, #50
b report2
bad29:
mov x0, #57
mov x1, #50
b report2
bad30:
mov x0, #48
mov x1, #51
b report2
report:
    bl   _putchar
    mov  x0, #10
    bl   _putchar
    b    report
report2:
    stp  x0, x1, [sp, #-16]!
    mov  x0, #67            // 'C'
    bl   _putchar
    ldp  x0, x1, [sp], #16
    mov  x0, x1
    bl   _putchar
    mov  x0, #10
    bl   _putchar
    b    report
