# Legacy ABI fixture for independent historical compiler/host-as oracles.
# Normal native owner builds use make_host_heap.sh; this file is not the production region policy.
# free_raw_host.s — host-only ABI shim for ORE heap management.
#
# The freestanding task image defines _free_raw/_heap_* in rt.ore (ORE-owned
# heap). Hosted images (seed/obecir, machine_ore driver, ore.sh --run) link
# against libSystem, which provides _free/_realloc but not the ORE names.
# This shim makes the same ORE source link in both worlds (D11: same source
# and observable contract, mechanical host adapter).
#
# CONTRACT SPLIT (explicit, not hidden):
#   Functional (both worlds, differential-tested): heap_realloc is C
#     realloc (NULL->malloc, failure preserves old, both guaranteed by C);
#     heap_memalign is posix_memalign (invalid align -> 0 via EINVAL);
#     heap_usable_size is malloc_size (NULL -> 0).
#   Freestanding-only (rt.ore, QEMU-falsified): heap_live_bytes,
#     heap_peak_bytes, heap_base_of/end_of/cursor_of, alloc_base_of, and
#     rejection of invalid-nonnull pointers. Hosted malloc_size on a
#     foreign pointer is undefined, so hosted tests never probe it; the
#     freestanding gate owns invalid-pointer behavior. Likewise hosted
#     realloc-of-memalign is avoided (C leaves it undefined); rt.ore
#     resolves it structurally and the QEMU gate proves it.
#   heap_nfail hosted counts shim-observed failures only (realloc/memalign
#     returning 0); whole-heap census is freestanding truth.
    .text
    .globl _free_raw
_free_raw:
    b _free

    .globl _heap_realloc
_heap_realloc:
    stp x29, x30, [sp, #-16]!
    bl _realloc
    cbnz x0, 1f
    adrp x1, _heap_nfail_count@PAGE
    add x1, x1, _heap_nfail_count@PAGEOFF
    ldr x2, [x1]
    add x2, x2, #1
    str x2, [x1]
1:
    ldp x29, x30, [sp], #16
    ret

    .globl _heap_memalign
_heap_memalign:
    stp x29, x30, [sp, #-16]!
    sub sp, sp, #16
    cbnz x1, 1f
    mov x1, #1
1:
    mov x2, x1
    mov x1, x0
    mov x0, sp
    bl _posix_memalign
    cbnz w0, 2f
    ldr x0, [sp]
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    ret
2:
    adrp x1, _heap_nfail_count@PAGE
    add x1, x1, _heap_nfail_count@PAGEOFF
    ldr x2, [x1]
    add x2, x2, #1
    str x2, [x1]
    mov x0, #0
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    ret

    .globl _heap_usable_size
_heap_usable_size:
    b _malloc_size

    .globl _heap_nfail
_heap_nfail:
    adrp x0, _heap_nfail_count@PAGE
    add x0, x0, _heap_nfail_count@PAGEOFF
    ldr x0, [x0]
    ret


# ---- T1 R2 Arena/Slab mechanical adapter ----
#
# Same contract as rt.ore's Arena/Slab section, over libSystem
# malloc/free: control/block/chunk/slot layouts and magic values are
# identical so behavior (not just API) matches; whole-heap census stays
# freestanding-only per the CONTRACT SPLIT above (hosted tests never
# probe live bytes, exactly like R1).
#
# Magic values (must equal rt.ore):
#   ARENA 0x4152454E41313233, SLAB 0x534C414231323334,
#   SLOT  0x534C4F54534C5401.
    .globl _arena_create
_arena_create:
    stp x29, x30, [sp, #-16]!
    mov x0, #32
    bl _malloc
    cbz x0, 1f
    mov x1, #0x3233
    movk x1, #0x4131, lsl #16
    movk x1, #0x454e, lsl #32
    movk x1, #0x4152, lsl #48
    str x1, [x0]
    mov x1, #1
    str x1, [x0, #8]
    str xzr, [x0, #16]
    str xzr, [x0, #24]
1:
    ldp x29, x30, [sp], #16
    ret

    .globl _arena_alloc
_arena_alloc:
    stp x29, x30, [sp, #-16]!
    cbz x0, 9f
    ldr x2, [x0]
    mov x3, #0x3233
    movk x3, #0x4131, lsl #16
    movk x3, #0x454e, lsl #32
    movk x3, #0x4152, lsl #48
    cmp x2, x3
    b.ne 9f
    ldr x2, [x0, #8]
    cbz x2, 9f
    cmp x1, #0
    b.lt 9f
    str x0, [sp, #-16]!
    add x0, x1, #16
    bl _malloc
    cbz x0, 8f
    ldr x1, [sp], #16
    ldr x2, [x1, #16]
    str x1, [x0]
    str x2, [x0, #8]
    str x0, [x1, #16]
    add x0, x0, #16
    ldp x29, x30, [sp], #16
    ret
8:
    add sp, sp, #16
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
9:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

    .globl _arena_destroy_blocks
_arena_destroy_blocks:
    stp x29, x30, [sp, #-16]!
    cbz x0, 1f
    ldr x1, [x0]
    mov x2, #0x3233
    movk x2, #0x4131, lsl #16
    movk x2, #0x454e, lsl #32
    movk x2, #0x4152, lsl #48
    cmp x1, x2
    b.ne 1f
    ldr x1, [x0, #8]
    cbz x1, 1f
    ldr x1, [x0, #16]
    str xzr, [x0, #16]
    str xzr, [x0, #8]
    str x0, [sp, #-16]!
2:
    cbz x1, 3f
    ldr x2, [x1]
    ldr x3, [sp]
    cmp x2, x3
    b.ne 3f
    ldr x4, [x1, #8]
    str x4, [sp, #-16]!
    mov x0, x1
    bl _free
    ldr x1, [sp], #16
    b 2b
3:
    add sp, sp, #16
1:
    ldp x29, x30, [sp], #16
    ret

    .globl _arena_destroy
_arena_destroy:
    stp x29, x30, [sp, #-16]!
    str x0, [sp, #-16]!
    bl _arena_destroy_blocks
    ldr x0, [sp], #16
    cbz x0, 1f
    ldr x1, [x0]
    mov x2, #0x3233
    movk x2, #0x4131, lsl #16
    movk x2, #0x454e, lsl #32
    movk x2, #0x4152, lsl #48
    cmp x1, x2
    b.ne 1f
    bl _free
1:
    ldp x29, x30, [sp], #16
    ret

    .globl _slab_ctl_create
_slab_ctl_create:
    stp x29, x30, [sp, #-16]!
    cmp x0, #0
    b.le 9f
    tst x0, #7
    b.ne 9f
    cmp x1, #0
    b.le 9f
    stp x0, x1, [sp, #-16]!
    mov x0, #56
    bl _malloc
    cbz x0, 8f
    mov x1, #0x3334
    movk x1, #0x3132, lsl #16
    movk x1, #0x4142, lsl #32
    movk x1, #0x534c, lsl #48
    str x1, [x0]
    ldr x1, [sp]
    str x1, [x0, #8]
    ldr x1, [sp, #8]
    str x1, [x0, #16]
    str xzr, [x0, #24]
    str xzr, [x0, #32]
    str xzr, [x0, #40]
    str xzr, [x0, #48]
    str x0, [sp, #-16]!
    bl _slab_grow_in
    ldr x1, [sp], #16
    cbnz x0, 1f
    mov x0, x1
    add sp, sp, #16
    bl _free
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
1:
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    ret
8:
    add sp, sp, #16
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
9:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

# internal: grow slab in x0; returns slab in x0, 0 on failure.
_slab_grow_in:
    stp x29, x30, [sp, #-16]!
    ldr x1, [x0, #8]
    ldr x2, [x0, #16]
    cbz x2, 9f
    add x3, x1, #16
    mul x4, x2, x3
    udiv x5, x4, x2
    cmp x5, x3
    b.ne 9f
    adds x4, x4, #16
    b.cs 9f
    str x0, [sp, #-16]!
    mov x0, x4
    bl _malloc
    cbz x0, 8f
    ldr x1, [sp], #16
    ldr x2, [x1, #32]
    str x2, [x0]
    ldr x2, [x1, #16]
    str x2, [x0, #8]
    str x0, [x1, #32]
    str x0, [x1, #40]
    str xzr, [x1, #48]
    mov x0, x1
    ldp x29, x30, [sp], #16
    ret
8:
    add sp, sp, #16
9:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

    .globl _slab_ctl_alloc
_slab_ctl_alloc:
    stp x29, x30, [sp, #-16]!
    cbz x0, 9f
    cmp x1, #0
    b.lt 9f
    str x1, [sp, #-16]!
    ldr x1, [x0]
    mov x2, #0x3334
    movk x2, #0x3132, lsl #16
    movk x2, #0x4142, lsl #32
    movk x2, #0x534c, lsl #48
    cmp x1, x2
    b.ne 8f
    ldr x1, [x0, #8]
    ldr x2, [sp]
    cmp x2, x1
    b.hi 8f
    str x0, [sp, #-16]!
    ldr x1, [x0, #24]
    cbnz x1, 6f
    ldr x2, [x0, #40]
    cbz x2, 7f
    ldr x3, [x0, #48]
    ldr x4, [x0, #16]
    cmp x3, x4
    b.lo 5f
7:
    bl _slab_grow_in
    cbz x0, 4f
5:
    ldr x1, [x0, #8]
    ldr x2, [x0, #40]
    ldr x3, [x0, #48]
    add x4, x1, #16
    mul x5, x3, x4
    add x6, x2, #16
    add x5, x6, x5
    add x3, x3, #1
    str x3, [x0, #48]
    mov x1, #0x5401
    movk x1, #0x534c, lsl #16
    movk x1, #0x4f54, lsl #32
    movk x1, #0x534c, lsl #48
    str x1, [x5]
    str x0, [x5, #8]
    add x0, x5, #16
    add sp, sp, #32
    ldp x29, x30, [sp], #16
    ret
6:
    ldr x2, [x1]
    str x2, [x0, #24]
    mov x2, #0x5401
    movk x2, #0x534c, lsl #16
    movk x2, #0x4f54, lsl #32
    movk x2, #0x534c, lsl #48
    str x2, [x1]
    str x0, [x1, #8]
    add x0, x1, #16
    add sp, sp, #32
    ldp x29, x30, [sp], #16
    ret
8:
    add sp, sp, #16
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
4:
    add sp, sp, #32
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
9:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

    .globl _slab_ctl_free
_slab_ctl_free:
    stp x29, x30, [sp, #-16]!
    cbz x0, 9f
    cbz x1, 8f
    ldr x2, [x0]
    mov x3, #0x3334
    movk x3, #0x3132, lsl #16
    movk x3, #0x4142, lsl #32
    movk x3, #0x534c, lsl #48
    cmp x2, x3
    b.ne 9f
    sub x1, x1, #16
    ldr x2, [x0, #8]
    add x2, x2, #16
    ldr x3, [x0, #32]
2:
    cbz x3, 9f
    ldr x4, [x3, #8]
    add x5, x3, #16
    mul x6, x4, x2
    add x6, x5, x6
    cmp x1, x5
    b.lo 3f
    cmp x1, x6
    b.hs 3f
    sub x4, x1, x5
    udiv x5, x4, x2
    msub x4, x5, x2, x4
    cbnz x4, 9f
    ldr x4, [x1]
    mov x5, #0x5401
    movk x5, #0x534c, lsl #16
    movk x5, #0x4f54, lsl #32
    movk x5, #0x534c, lsl #48
    cmp x4, x5
    b.ne 9f
    ldr x4, [x1, #8]
    cmp x4, x0
    b.ne 9f
    ldr x4, [x0, #24]
    str x4, [x1]
    str x1, [x0, #24]
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
3:
    ldr x3, [x3]
    b 2b
8:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
9:
    mov x0, #-1
    ldp x29, x30, [sp], #16
    ret

    .globl _slab_ctl_owns
_slab_ctl_owns:
    cbz x0, 9f
    cbz x1, 9f
    ldr x2, [x0]
    mov x3, #0x3334
    movk x3, #0x3132, lsl #16
    movk x3, #0x4142, lsl #32
    movk x3, #0x534c, lsl #48
    cmp x2, x3
    b.ne 9f
    sub x1, x1, #16
    ldr x2, [x0, #8]
    add x2, x2, #16
    ldr x3, [x0, #32]
2:
    cbz x3, 9f
    ldr x4, [x3, #8]
    add x5, x3, #16
    mul x6, x4, x2
    add x6, x5, x6
    cmp x1, x5
    b.lo 3f
    cmp x1, x6
    b.hs 3f
    sub x4, x1, x5
    udiv x5, x4, x2
    msub x4, x5, x2, x4
    cbnz x4, 9f
    mov x0, #1
    ret
3:
    ldr x3, [x3]
    b 2b
9:
    mov x0, #0
    ret

    .globl _slab_ctl_destroy
_slab_ctl_destroy:
    stp x29, x30, [sp, #-16]!
    cbz x0, 1f
    ldr x1, [x0]
    mov x2, #0x3334
    movk x2, #0x3132, lsl #16
    movk x2, #0x4142, lsl #32
    movk x2, #0x534c, lsl #48
    cmp x1, x2
    b.ne 1f
    ldr x1, [x0, #32]
    str xzr, [x0, #32]
    str xzr, [x0, #24]
    str x0, [sp, #-16]!
2:
    cbz x1, 3f
    ldr x3, [x1]
    str x3, [sp, #-16]!
    mov x0, x1
    bl _free
    ldr x1, [sp], #16
    b 2b
3:
    ldr x0, [sp], #16
    bl _free
1:
    ldp x29, x30, [sp], #16
    ret

    .data
    .align 3
_heap_nfail_count:
    .quad 0

    // capacity repair: hosted no-op for the freestanding success-path
    // census. Hosted builds never pass --heap-census; if called, report
    // nothing and return 0. Real allocator truth lives in rt.ore (QEMU).
    .text
    .globl _heap_census_print
_heap_census_print:
    mov x0, #0
    ret
