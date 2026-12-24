    .text
.globl _ore_task
// FZ-FS-001 positive control: with a WELL-FORMED ramdisk the walker
// must still open the real file and read back its bytes ("GOOD5").
// T0 R6: canonical open_auth/read_auth (legacy SVC 5/7 retired); the claim
// (valid blob opens+reads) is unchanged, the path is the single mediated one.
_ore_task:
    adr  x0, realpath
    mov  x1, xzr             // auto backing (caller's storage authority)
    mov  x8, #16             // open_auth (T0 R6: legacy SVC 5 retired)
    svc  #0
    cmp  x0, #-1
    b.eq fail
    mov  x20, x0
    // read 5 bytes into 0x40202000
    mov  x0, x20
    movz x1, #0x2000
    movk x1, #0x4020, lsl #16
    mov  x2, #5
    mov  x8, #20             // read_auth (T0 R6: legacy SVC 7 retired)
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
