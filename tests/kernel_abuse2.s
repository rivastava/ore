    .text
.globl _ore_task
// FZ-FS-001 probe B: the ramdisk's name_len=0 entry must NOT
// wildcard-match. open("tests/real.ore") against a blob whose ONLY entry
// has name_len=0 must return -1 (the walker rejects the blob), not fd 0.
_ore_task:
    adr  x0, realpath
    mov  x1, xzr             // auto backing
    mov  x8, #16             // open_auth (T0 R6: legacy SVC 5 retired)
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    // also: an arbitrary path must not match either
    adr  x0, boguspath
    mov  x1, xzr             // auto backing
    mov  x8, #16             // open_auth (T0 R6: legacy SVC 5 retired)
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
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
boguspath:
    .asciz "tests/nosuch.ore"
passmsg:
    .asciz "\nOK-23456"
