    .text
.globl _ore_task
// ISOL-F (FZ-ISOL-001): syscall-level rejections must return -1
// (bad syscall number, foreign free, invalid fd, overflowing range, device
// buffer), and a task's access to ITS OWN memory plus valid syscalls must
// still work. Prints ISOL-OK only if every check passed (no A/B letters).
_ore_task:
    // 0: open the real file (positive control: file I/O still works)
    // handle is monotonic (1..), not 0; check -1
    // T0 R6: canonical open_auth (SVC 16) with auto backing (x1 = 0);
    // legacy SVC 5 is retired and would fail closed here.
    adr  x0, realpath
    mov  x1, xzr
    mov  x8, #16
    svc  #0
    cmp  x0, #-1
    b.eq fail
    mov  x20, x0
open_ok:
    // 1: bad syscall number -> -1
    mov  x8, #99
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 2: foreign free (aligned base in the kalloc range, never allocated)
    movz x0, #0x0000
    movk x0, #0x4041, lsl #16   // 0x40410000
    mov  x1, #64
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 3: invalid fd (read fd=4) -> -1
    mov  x0, #4
    movz x1, #0x1000
    movk x1, #0x4020, lsl #16
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 4: overflowing range: buf+len lies beyond the top of the task's
    //    writable universe -> rejected before any copy
    mov  x0, x20
    movz x1, #0xfff8
    movk x1, #0xbfff, lsl #16   // 0xBFFFFFF8
    mov  x2, #0x10              // crosses into 0xC0000000
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 5: device-range buffer (UART) -> -1
    mov  x0, x20
    movz x1, #0x0000
    movk x1, #0x0900, lsl #16   // 0x09000000
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 6: unmapped buffer: 0x60000000 is outside the declared identity
    //    window (and has no backing RAM under -m 256M) -> -1
    mov  x0, x20
    movz x1, #0x0000
    movk x1, #0x6000, lsl #16   // 0x60000000
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 7: buffer crossing from a valid user block into kernel block 0
    //    (0x401ff000 + 0x2000 spans 0x40200000's boundary) -> -1
    mov  x0, x20
    movz x1, #0xfff0
    movk x1, #0x401f, lsl #16   // 0x401ff000
    mov  x2, #0x2000
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // 8: free with a wrapping/huge signed-looking size -> -1 and the block
    //    stays owned (a subsequent exact free must succeed)
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    mov  x19, x0               // a live allocation
    mov  x1, #0x0000
    movk x1, #0x8000, lsl #16  // 0x8000000000000000 (huge/wrapping)
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cmp  x0, #0
    b.ne fail
    // 6: close the file -> 0 (canonical close_auth, SVC 21)
    mov  x0, x20
    mov  x8, #21
    svc  #0
    cbnz x0, fail
    // positive control: the task's OWN memory still works
    //   read its own image (block 4, EL0-RW): a valid load
    movz x0, #0x0000
    movk x0, #0x4080, lsl #16   // 0x40800000 (own code)
    ldr  x1, [x0]
    cbz  x1, fail               // must be a real instruction word
    //   write its own stack region: the stack spans [0x40a00000,0x40c00000)
    //   per machine-demo.conf — 0x40a00000 is the floor, the first legal word
    //   (the page just below it is the unmapped guard page)
    movz x0, #0x0000
    movk x0, #0x40a0, lsl #16
    movz x1, #0xbeef
    movk x1, #0xdead, lsl #16
    str  x1, [x0]
    ldr  x2, [x0]
    cmp  x2, x1
    b.ne fail
    //   alloc + free roundtrip via syscalls
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    mov  x19, x0
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cmp  x0, #0
    b.ne fail
    //   putchar via syscall (the svc path + scheduler live)
    mov  x0, #46                // '.'
    mov  x8, #1
    svc  #0
    // PASS
    adr  x0, passmsg
    bl   printstr
done:
    b    done
fail:
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    fail

printstr:
    stp  x29, x30, [sp, #-16]!
    mov  x19, x0
ps_loop:
    ldrb w0, [x19]
    cbz  w0, ps_done
    mov  x8, #1
    svc  #0
    add  x19, x19, #1
    b    ps_loop
ps_done:
    ldp  x29, x30, [sp], #16
    ret

    .section __DATA,__data
realpath:
    .asciz "tests/real.ore"
passmsg:
    .asciz "\nISOL-OK"
