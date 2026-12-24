# SPDX-License-Identifier: Apache-2.0
# Hosted heap ABI leaves. Region/Slab policy is compiled from region_host.ore.
# libc and the counter-word address are mechanical ABI leaves only.
# No region, R1 request validation, or failure-accounting decision lives here.
    .text
    .globl _free_raw
_free_raw:
    b _free

    // Mechanical C ABI leaves only. ORE decides when these may be called.
    .globl _host_heap_realloc_raw
_host_heap_realloc_raw:
    b _realloc

    // POSIX pointer-out convention: map successful status to the returned
    // pointer, nonzero status to null. Size/alignment policy belongs to ORE.
    .globl _host_heap_memalign_raw
_host_heap_memalign_raw:
    stp x29, x30, [sp, #-16]!
    sub sp, sp, #16
    str xzr, [sp]
    mov x2, x1
    mov x1, x0
    mov x0, sp
    bl _posix_memalign
    cbnz w0, Lhost_heap_memalign_error
    ldr x0, [sp]
    b Lhost_heap_memalign_return
Lhost_heap_memalign_error:
    mov x0, #0
Lhost_heap_memalign_return:
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    ret

    .globl _host_heap_size_raw
_host_heap_size_raw:
    b _malloc_size

    // Expose the private writable word. Reading, counting and returning a
    // failed request are defined by the native heap owner.
    .globl _host_heap_counter_addr
_host_heap_counter_addr:
    adrp x0, _host_heap_failure_word@PAGE
    add x0, x0, _host_heap_failure_word@PAGEOFF
    ret

    .text
    .globl _region_load_word
_region_load_word:
    ldr x0, [x0]
    ret
    .globl _region_store_word
_region_store_word:
    str x1, [x0]
    ret

    .data
    .p2align 3
_host_heap_failure_word:
    .quad 0
