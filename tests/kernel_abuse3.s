    .text
.globl _ore_task
// FZ-FS-001 positive control: with a WELL-FORMED ramdisk the walker
// must still open the real file and read back its bytes ("GOOD5").
_ore_task:
    adr  x0, realpath
    mov  x8, #5              // open
    svc  #0
    cmp  x0, #0              // must be fd 0
    b.ne fail
    // read 5 bytes into 0x40202000
    mov  x0, #0
    movz x1, #0x2000
    movk x1, #0x4020, lsl #16
    mov  x2, #5
    mov  x8, #7              // read
    svc  #0
    cmp  x0, #5
    b.ne fail
    // verify the bytes spell "GOOD5"
    adr  x19, got
    movz x20, #0x2000
    movk x20, #0x4020, lsl #16
    mov  x21, #5             // counter
cmp_loop:
    cbz  x21, cmp_done
    ldrb w22, [x19]
    ldrb w23, [x20]
    cmp  w22, w23
    b.ne fail
    add  x19, x19, #1
    add  x20, x20, #1
    sub  x21, x21, #1
    b    cmp_loop
cmp_done:
    // PASS
    adr  x0, passmsg
    bl   printstr
done:
    b    done
fail:
    mov  x0, #33             // '!'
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
got:
    .asciz "GOOD5"
passmsg:
    .asciz "\nOK-34567"
