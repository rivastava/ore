    .text
.globl _ore_task
// FZ-ABI-011 regression: the kernel allocator must NEVER hand out
// the running task's image/stack/heap memory.
//
// Old layout: the allocator free-list covered [0x40400000,0x50000000), which
// structurally overlapped this task's image (0x40800000) and stack. An EL0
// alloc() of enough cumulative size would return a base inside the task's own
// image — the task would then corrupt its own running code via the returned
// buffer.
//
// New layout (the fix): the allocator range ends at the task image base
// 0x40800000, so allocator-owned memory is STRUCTURALLY DISJOINT from
// image-owned memory. Probes:
//   A. drain the allocator: repeatedly alloc() the whole remaining range; the
//      LAST successful base+size must be <= 0x40800000 (never reach the image).
//   B. a single huge alloc (0x400000 = the whole fixed range) must either
//      succeed below the image OR fail with 0 — never a base >= 0x40800000.
//   C. after exhaustion, alloc(8) must return 0 (no silent wrap).
// PASS sentinel OK-RNG011 only when every probe holds.
_ore_task:
    // ---- probe B: a single 4MB alloc (the whole allocator range) ----
    movz x0, #0x0000
    movk x0, #0x0040, lsl #16   // 0x00400000 = 4MB = the whole fixed range
    mov  x8, #3                 // alloc(0x400000)
    svc  #0
    mov  x19, x0                // base (may be 0 = fail)
    // base must be < 0x40800000 if nonzero, and base+size <= 0x40800000
    movz x9, #0x0000
    movk x9, #0x4080, lsl #16   // image base
    cbz  x19, probeB_zero       // alloc failed cleanly -> OK
    cmp  x19, x9
    b.hs fail                   // base inside/above the image -> BUG
    add  x10, x19, #0x400000
    cmp  x10, x9
    b.hi fail                   // base+size crosses the image base -> BUG
    b    probeB_done
probeB_zero:
    // alloc(4MB) failed: acceptable only if the allocator is exhausted; but
    // at boot it has the whole 4MB free, so a 4MB alloc MUST succeed.
    b    fail
probeB_done:
    bl   dot
    // free the 4MB block so the drain below starts from a full range
    mov  x0, x19                 // block base (dot clobbers x0)
    mov  x1, #0x0000
    movk x1, #0x0040, lsl #16
    mov  x8, #4
    svc  #0
    cmp  x0, #0
    b.ne fail
    bl   dot

    // ---- probe A: drain the allocator in 64KB steps ----
    mov  x20, xzr               // accumulated bytes handed out
drain:
    mov  x0, #0x0000
    movk x0, #0x0001, lsl #16   // 0x10000 = 64KB
    mov  x8, #3
    svc  #0
    cbz  x0, drain_done         // exhausted
    add  x20, x20, #0x10000
    // the base handed out must never reach the image base
    movz x9, #0x0000
    movk x9, #0x4080, lsl #16
    cmp  x0, x9
    b.hs fail                   // allocated inside the task image -> BUG
    add  x10, x0, #0x10000
    cmp  x10, x9
    b.hi fail                   // this block crosses the image base -> BUG
    b    drain
drain_done:
    // probe A bound: we handed out the full 4MB (64 x 64KB) but never more
    mov  x9, #0x0000
    movk x9, #0x0040, lsl #16   // 4MB
    cmp  x20, x9
    b.lo fail                   // stopped early: allocator smaller than fixed
    b.hi fail                   // handed out more than the range -> BUG
    bl   dot

    // ---- probe C: exhausted allocator returns 0, never wraps ----
    mov  x0, #8
    mov  x8, #3
    svc  #0
    cbnz x0, fail               // must be 0 once exhausted
    bl   dot

    // ---- PASS ----
    adr  x0, passmsg
    bl   printstr
done:
    b    done
fail:
    mov  x0, #33                // '!'
    mov  x8, #1
    svc  #0
    b    fail

dot:
    stp  x29, x30, [sp, #-16]!
    mov  x0, #46                // '.'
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
    .asciz "\nOK-RNG011"
