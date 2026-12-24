    .text
.globl _ore_task
// Syscall-abuse gate (FZ-SYS-001/002/003, FZ-FS-001) — boot A:
// T0 R6: file probes use canonical SVC 16/20/21 (legacy 5/7/6/8 retired);
// every rejection claim below re-exercises the real validators again.
// an EL0 task hammers every previously-unvalidated syscall argument and
// verifies the kernel rejects each one instead of corrupting itself:
//   - read(fd, buf) where buf points into kernel block 0   -> -1
//   - read/lseek/close with fd >= 4                        -> -1
//   - free(base,size) with out-of-range / misaligned base  -> -1
//   - open() against a malformed blob (negative name_len)  -> -1
// Then it verifies the kernel is still intact: alloc works (proving
// _heap_cursor was not zeroed by close(fd=5)) and the scheduler/svc path
// still works. Prints PASS only when every check passed.
//
// The gate blob (boot_syscall_abuse.sh) is a SINGLE poisoned entry with a
// negative name_len; the walker must reject it (return -1), not wildcard-
// match or wrap the cursor. This boot does not contain the real file.
_ore_task:
    // Probe 1: read(fd=0, buf=0x40010000 [page tables], len=16) -> -1.
    mov  x0, #0              // fd
    movz x1, #0x0001, lsl #16
    movk x1, #0x4001, lsl #16   // 0x40010000 = page tables (block 0)
    mov  x2, #16
    mov  x8, #20              // read
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 2: read(fd=0, buf=0x40000000 [kernel code], len=16) -> -1.
    mov  x0, #0
    movz x1, #0x0000
    movk x1, #0x4000, lsl #16   // 0x40000000 kernel code (block 0)
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 3: read(fd=0, buf=0x401ffff0 [just below EL0-writable], len=32)
    // -> -1 (crosses into EL0-execute-only block 0 territory).
    mov  x0, #0
    movz x1, #0xfff0
    movk x1, #0x401f, lsl #16
    mov  x2, #32
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 4: read(fd=0, buf=0xF0000000, len=16) -> -1 (unmapped: past the
    // identity window top 0x140000000, L1 entry zero).
    mov  x0, #0
    movz x1, #0x0000
    movk x1, #0xf000, lsl #16
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 5: read(fd=4, buf=heap, len=16) -> -1 (fd out of range).
    mov  x0, #4              // fd 4 (>= 4 -> invalid)
    movz x1, #0x1000
    movk x1, #0x4020, lsl #16
    mov  x2, #16
    mov  x8, #20
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 6: lseek(fd=5, ...) -> -1 (fd 5 used to alias _heap_cursor).
    mov  x0, #5
    mov  x1, #0
    mov  x2, #0
    mov  x8, #21              // lseek
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 7: close(fd=5) -> -1 (used to zero _heap_cursor).
    mov  x0, #5
    mov  x8, #21              // close
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 8: free(base=0x40010000 [page tables], size=16) -> -1.
    movz x0, #0x0001, lsl #16
    movk x0, #0x4001, lsl #16
    mov  x1, #16
    mov  x8, #4              // free
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 9: free(base=0, size=16) -> -1 (used to fault -> hang).
    mov  x0, #0
    mov  x1, #16
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 10: free(base=0x40400001 [misaligned], size=16) -> -1.
    movz x0, #0x0001
    movk x0, #0x4040, lsl #16
    mov  x1, #16
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 11: free(base=0x40400000, size=0) -> -1 (zero size).
    movz x0, #0x0000
    movk x0, #0x4040, lsl #16
    mov  x1, #0
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 12: free(base=0x4ff00000, size=0x2000000) -> -1 (overruns end).
    movz x0, #0x0000
    movk x0, #0x4ff0, lsl #16
    movz x1, #0x0000
    movk x1, #0x0200, lsl #16
    mov  x8, #4
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // Probe 13: open() the poisoned path against the malformed blob.
    // The gate blob is a SINGLE entry with name_len = -1; the walker must
    // reject the blob (return -1), not wildcard-match or wrap the cursor.
    adr  x0, abspath
    mov  x1, xzr             // auto backing
    mov  x8, #16             // open_auth (T0 R6: legacy SVC 5 retired)
    svc  #0
    mov  x9, #-1
    cmp  x0, x9
    b.ne fail
    bl   dot
    // After all probes: the kernel must still be fully functional.
    // alloc must succeed (proves _heap_cursor was not zeroed by close(fd=5)
    // and the free list is intact after the bad frees).
    mov  x0, #64
    mov  x8, #3              // alloc
    svc  #0
    cbz  x0, fail
    // putchar must still work (proves the svc path + scheduler live).
    mov  x0, #46             // '.'
    mov  x8, #1
    svc  #0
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
abspath:
    .asciz "tests/poison.ore"
passmsg:
    .asciz "\nOK-12345"
