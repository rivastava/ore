    .text
.globl _ore_task
// M11 CLOSURE BLOCKER REGRESSION: allocator invariant
// Tests the fix for EL0 alloc(-16) -> free-list corruption -> alloc(64) -> 0x403ffff0.
// Canonical path: EL0 -> SVC #3 -> ORE ore_kalloc (kern.ore) -> return.
// Invariants verified:
//   INVALID REQUEST -> 0, no metadata mutation, next valid in-range
//   SUCCESS -> start >= 0x40400000, end <= 0x40800000, no wrap, metadata in-range
//
// Probes:
//   1 alloc(-1) must fail (0)
//   2 alloc(-16) must fail (0)
//   3 alloc(0) must fail (0)
//   4 minimum valid alloc(1) must succeed at 0x40400000, then free(1) must succeed, then alloc(64) must again be 0x40400000 (proves metadata unchanged)
//   5 normal alloc(64) must succeed in-range
//   6 largest valid alloc(0x400000) must succeed at 0x40400000, then alloc(8) must fail (exhausted), then free(0x400000) must succeed
//   7 oversized alloc(0x500000) must fail, then alloc(64) must succeed at expected head
//   8 alignment-overflow alloc(0x7FFFFFFFFFFFFFFF) must fail, then alloc(64) must succeed
// For every rejected request, the next valid alloc returns the expected pristine address, proving no mutation.
// Sentinel: OK-ALLOC-REGRESS

_ore_task:
    // helper constants: allocator base/end
    // we will use 0x40400000 and 0x40800000 repeatedly via movk

    // ---- Probe 1: alloc(-1) must be 0, then alloc(64) must be 0x40400000 ----
    mov  x0, #-1
    mov  x8, #3
    svc  #0
    cbnz x0, fail          // -1 must return 0
    bl   dot
    // prove state unchanged: next valid must be pristine
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    // free to reset
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 2: alloc(-16) must be 0, then alloc(64) -> 0x40400000 ----
    mov  x0, #-16
    mov  x8, #3
    svc  #0
    cbnz x0, fail
    bl   dot
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 3: alloc(0) must be 0, then alloc(64) -> 0x40400000 ----
    mov  x0, #0
    mov  x8, #3
    svc  #0
    cbnz x0, fail
    bl   dot
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 4: minimum valid alloc(1) -> 0x40400000, free(1) -> 0, next alloc(64) -> 0x40400000 ----
    mov  x0, #1
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    // check alignment: base & 15 == 0
    and  x9, x0, #15
    cbnz x9, fail
    // check end <= 0x40800000: base+16 <= end
    add  x9, x0, #16
    movz x10, #0x0000
    movk x10, #0x4080, lsl #16
    cmp  x9, x10
    b.hi fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #1
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot
    // prove metadata unchanged: next valid
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 5: normal alloc(64) -> in-range, end <= 0x40800000, no wrap ----
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.lo fail
    movz x9, #0x0000
    movk x9, #0x4080, lsl #16
    cmp  x0, x9
    b.hs fail              // start must be < 0x40800000
    add  x9, x0, #64
    cmp  x9, x0
    b.lo fail              // wrap
    movz x10, #0x0000
    movk x10, #0x4080, lsl #16
    cmp  x9, x10
    b.hi fail              // end > 0x40800000
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 6: largest valid alloc(0x400000) -> 0x40400000, then exhausted, then free ----
    movz x0, #0x0000
    movk x0, #0x0040, lsl #16   // 0x400000
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    // end = base+0x400000 = 0x40800000 must be == 0x40800000
    movz x10, #0x0000
    movk x10, #0x0040, lsl #16
    add  x9, x0, x10
    movz x10, #0x0000
    movk x10, #0x4080, lsl #16
    cmp  x9, x10
    b.ne fail
    mov  x19, x0
    bl   dot
    // next alloc must fail (exhausted)
    mov  x0, #8
    mov  x8, #3
    svc  #0
    cbnz x0, fail
    bl   dot
    // free the large block
    mov  x0, x19
    movz x1, #0x0000
    movk x1, #0x0040, lsl #16
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot
    // next valid must be pristine again
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 7: oversized alloc(0x500000) must fail, then alloc(64) pristine ----
    movz x0, #0x0000
    movk x0, #0x0050, lsl #16   // 0x500000 = 5MB > 4MB
    mov  x8, #3
    svc  #0
    cbnz x0, fail
    bl   dot
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Probe 8: alignment-overflow alloc(0x7FFFFFFFFFFFFFFF) must fail, then alloc(64) pristine ----
    // Load 0x7FFFFFFFFFFFFFFF = max signed
    movz x0, #0xffff
    movk x0, #0xffff, lsl #16
    movk x0, #0xffff, lsl #32
    movk x0, #0x7fff, lsl #48
    mov  x8, #3
    svc  #0
    cbnz x0, fail
    bl   dot
    mov  x0, #64
    mov  x8, #3
    svc  #0
    cbz  x0, fail
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16
    cmp  x0, x9
    b.ne fail
    mov  x19, x0
    bl   dot
    mov  x0, x19
    mov  x1, #64
    mov  x8, #4
    svc  #0
    cbnz x0, fail
    bl   dot

    // ---- Additional: large positive near overflow 0x7FFFFFFFFFFFF0F0? already covered ----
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
    .asciz "\nOK-ALLOC-REGRESS"
