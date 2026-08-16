    .text
.globl _ore_task
// Allocator-ownership gate (FZ-ALLOC-001/002):
// an EL0 task drives the kernel allocator through every abuse class:
//   - mid-block free (base inside a live block)  -> -1
//   - double free (after a legit free)           -> -1
//   - foreign free (base never allocated)        -> -1
//   - size-mismatched free (correct base, wrong size) -> -1
//   - huge free (correct base, size past range)  -> -1 (FZ-SYS-002 too)
// Then it verifies the allocator still works: legit frees return 0, a
// coalesced re-alloc succeeds, and repeated allocation succeeds.
// Prints PASS sentinel OK-45678 only when every check passed.
_ore_task:
    // ---- alloc two blocks ----
    mov  x0, #64
    mov  x8, #3              // alloc(64)
    svc  #0
    cbz  x0, fail
    mov  x19, x0             // A (live)
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    mov  x20, x0             // B (live)

    // ---- probe 1: mid-block free (A+16) must be rejected ----
    add  x0, x19, #16        // base inside the live block A
    mov  x1, #48
    mov  x8, #4              // free
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot

    // ---- free A for real ----
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cmp  x0, #0
    b.ne fail

    // ---- probe 2: double-free A must be rejected (slot already cleared) ----
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot

    // ---- probe 3: foreign free (never-allocated aligned base) ----
    movz x0, #0x0000
    movk x0, #0x4041, lsl #16   // 0x40410000 (in managed range, never alloc'd)
    mov  x1, #64
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot

    // ---- probe 4: size-mismatched free (B is live with size 64) ----
    mov  x0, x20
    mov  x1, #128
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot

    // ---- probe 5: huge free (correct base B, size overruns the range) ----
    mov  x0, x20
    movz x1, #0x0000
    movk x1, #0x0100, lsl #16   // 0x1000000 (16MB) -> base+size past end
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot

    // ---- free B for real ----
    mov  x0, x20
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cmp  x0, #0
    b.ne fail

    // ---- after both legit frees, a coalesced re-alloc must succeed ----
    mov  x0, #128
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    bl   dot

    // ---- the allocator must still allocate repeatedly ----
    mov  x21, #8
alloc_many:
    mov  x0, #32
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    sub  x21, x21, #1
    cbnz x21, alloc_many
    bl   dot

    // ---- PASS ----
    adr  x0, passmsg
    bl   printstr
done:
    b    done
fail:
    mov  x0, #33             // '!'
    mov  x8, #1
    svc  #0
    b    fail

dot:
    stp  x29, x30, [sp, #-16]!
    mov  x0, #46             // '.'
    mov  x8, #1
    svc  #0
    ldp  x29, x30, [sp], #16
    ret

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
passmsg:
    .asciz "\nOK-45678"
