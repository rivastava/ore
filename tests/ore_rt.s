# ore_rt.s — ORE freestanding runtime shim: replaces the libc calls the ORE
# backends emit (_printf, _malloc, _strlen, _exit, mem helpers) with bare-metal
# implementations that talk to the QEMU virt PL011 UART. Assembled by
# tools/ore_asm.py (the ORE assembler) into the raw guest image.
#
# PL011 at 0x09000000: DR=+0x00, FR=+0x18 (bit5 TXFF). We wait on TXFF before
# each byte.
#
# Registers used: x0/x1 args, x2..x8 scratch. No callee-saved clobbering
# beyond what the callers expect (these are leaf-ish helpers).

# _puthex(x0) -> prints x0 as 16 hex digits to the UART (debug helper)
# Preserves x30 (LR): each _putchar clobbers it, so save/restore around calls.
_puthex:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x9, #16            // 16 digits
    mov  x10, x0
_puthex_loop:
    lsr  x11, x10, #60      // top nibble (bits 63:60 -> bits 3:0)
    cmp  x11, #9
    b.le _puthex_digit
    add  x11, x11, #55      // 'A'-10
    b    _puthex_out
_puthex_digit:
    add  x11, x11, #48      // '0'
_puthex_out:
    mov  x0, x11
    stp  x9, x10, [sp, #-16]!
    bl   _putchar
    ldp  x9, x10, [sp], #16
    lsl  x10, x10, #4       // expose the next nibble at the top
    sub  x9, x9, #1
    cbnz x9, _puthex_loop
    mov  x0, #10
    bl   _putchar
    ldp  x29, x30, [sp], #16
    ret

# _putchar(c) -> writes one byte to UART
_putchar:
    adrp x2, _uart_base@PAGE
    ldr  x2, [x2, _uart_base@PAGEOFF]
    // wait for TX not full: FR bit5
_putchar_wait:
    ldrb w3, [x2, #0x18]
    mov  w4, #0x20
    and  w5, w3, w4
    cbnz w5, _putchar_wait
    strb w0, [x2, #0x00]
    ret

# _exit(code) -> halt
_exit:
_exit_loop:
    b _exit_loop

# file I/O leaves retired (T0 R6): SVC 5-8 now fail closed and the only
# file paths are the authority-mediated SVC 16/19/20/21 (reached through
# rt.ore's vfs_*_raw wrappers in task images). No stubs here.
# Dead-code linkage stubs (T0 R6): every compiled binary unconditionally
# carries the backend's _vfs_read_file_raw emission, including kern_ore.s,
# which never calls it. The ORE assembler requires every bl target to
# resolve in-image, so these fail-closed stubs exist purely for linkage.
# _vfs_open_raw/_read_raw/_seek_raw/_close_raw return -1 (the emission maps
# them to Denied/Io); _free_raw is a no-op. If any of these ever executes,
# that is a kernel bug (the kernel never reads files through VFS).
_vfs_open_raw:
    mvn  x0, xzr
    ret
_vfs_read_raw:
    mvn  x0, xzr
    ret
_vfs_seek_raw:
    mvn  x0, xzr
    ret
_vfs_close_raw:
    mvn  x0, xzr
    ret
_free_raw:
    ret
# _strlen(s) -> len
_strlen:
    mov  x2, #0
_strlen_loop:
    ldrb w3, [x0, x2]
    cbz  w3, _strlen_done
    add  x2, x2, #1
    b    _strlen_loop
 _strlen_done:
    mov  x0, x2
    ret

# _strcmp(a, b) -> <0/0/>0 (lexicographic). x2/x3 scratch, leaf (no frame).
_strcmp:
    mov  x2, #0
_strcmp_loop:
    ldrb w3, [x0, x2]
    ldrb w4, [x1, x2]
    cmp  w3, w4
    b.ne _strcmp_diff
    cbz  w3, _strcmp_eq
    add  x2, x2, #1
    b    _strcmp_loop
_strcmp_diff:
    sub  w3, w3, w4
    sxtw x0, w3
    ret
_strcmp_eq:
    mov  x0, xzr
    ret

# _malloc(n) -> ptr (bump allocator from _heap_start)
#   align 16, bump a heap cursor.
#   FZ-ABI-007: the bump is BOUNDED — the allocation must fit in
#   [_heap_cursor, _heap_end) with no wraparound, otherwise _malloc returns
#   NULL (0) WITHOUT advancing the cursor (exhaustion is deterministic and
#   never hands out invalid memory). NULL matches the runtime's failure
#   contract (kernel alloc() returns 0 on exhaustion, FZ-SYS-005); a program
#   that dereferences it faults deterministically (EL0 contained kill under
#   the kernel, FZ-ISOL-001).
_malloc:
    adrp x2, _heap_cursor@PAGE
    ldr  x3, [x2, _heap_cursor@PAGEOFF]
    add  x4, x3, #15
    and  x4, x4, #-16          // aligned cursor
    adrp x6, _heap_end@PAGE
    ldr  x6, [x6, _heap_end@PAGEOFF]
    cmp  x4, x6
    b.hi _malloc_fail          // cursor already past the heap end
    sub  x5, x6, x4            // remaining = heap_end - aligned
    cmp  x0, x5                // n > remaining (also catches huge n: the
    b.hi _malloc_fail          //  unsigned compare fails, no cursor wrap)
    add  x5, x4, x0            // new cursor (can't overflow: n <= remaining)
    str  x5, [x2, _heap_cursor@PAGEOFF]
    mov  x0, x4
    ret
_malloc_fail:
    mov  x0, xzr
    ret

# _write_bytes(s, n) -> n  (stderr diagnostics shim, T0 R6).
# The ORE frontend's diag() calls write_bytes(s, n); under the freestanding
# runtime the UART is the only output channel, so write the buffer bytes to
# the UART and return n. The old fd-ignored _write shape is retired.
_write_bytes:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    stp  x19, x20, [sp, #-16]!
    mov  x19, x0          // s
    mov  x20, xzr         // i
_write_bytes_loop:
    cmp  x20, x1          // i < n?
    b.ge _write_bytes_done
    ldrb w0, [x19, x20]
    bl   _putchar
    add  x20, x20, #1
    b    _write_bytes_loop
_write_bytes_done:
    mov  x0, x20          // return n
    ldp  x19, x20, [sp], #16
    ldp  x29, x30, [sp], #16
    ret

# _printf(fmt, ...) — supports "%s\n", "%lld\n", "%.10g\n" (ints only for now).
#   x0 = fmt, x1 = first arg.
#   ABI-clean: keeps state in caller-saved x9-x15 (callees _putchar uses x0-x5,
#   _itoa_uart uses x0,x1,x6,x7,x8), so no callee-saved GENERAL register is
#   clobbered. A minimal x29/x30 frame preserves LR across the _putchar/_itoa
#   calls (required so `ret` returns to the caller, not to post-bl).
_printf:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x9, x0         // fmt
    mov  x10, x1        // arg
    mov  x11, xzr       // fmt index
_printf_loop:
    ldrb w12, [x9, x11]
    cbz  w12, _printf_done
    cmp  w12, #37       // '%'
    b.eq _printf_pct
    // plain char
    mov  x0, x12
    bl   _putchar
    add  x11, x11, #1
    b    _printf_loop
_printf_pct:
    add  x11, x11, #1
    ldrb w13, [x9, x11]
    cmp  w13, #115      // 's'
    b.eq _printf_s
    cmp  w13, #108      // 'l' (lld)
    b.eq _printf_ll
    cmp  w13, #46       // '.' (%.10g)
    b.eq _printf_g
    // unknown: print '%'
    mov  x0, #37
    bl   _putchar
    add  x11, x11, #1
    b    _printf_loop
_printf_s:
    // x10 is the string pointer (arg in x1).
    // FZ-ABI-009: NULL is treated as the empty string (the codegen's
    // print-empty path passes an empty literal, so NULL only reaches this
    // loop from a direct caller; dereferencing 0 would fault).
    cbz  x10, _printf_s_done
_printf_s_loop:
    ldrb w14, [x10]
    cbz  w14, _printf_s_done
    mov  x0, x14
    bl   _putchar
    add  x10, x10, #1
    b    _printf_s_loop
_printf_s_done:
    add  x11, x11, #1
    b    _printf_loop
_printf_ll:
    // %lld: print x10 as decimal
    mov  x0, x10
    bl   _itoa_uart
    add  x11, x11, #3   // skip 'ld'? 'l' 'l' 'd' = 3 chars
    b    _printf_loop
_printf_g:
    // %.10g: treat as integer for now (no float in freestanding v1)
    mov  x0, x10
    bl   _itoa_uart
    // x11 points at '.', so 5 chars follow the '%': '.','1','0','g','\n'
    add  x11, x11, #5
    b    _printf_loop
_printf_done:
    // NOTE: the backend always emits Lfmt_* formats that end in "\n"
    // ("%lld\n", "%.10g\n", "%s\n"), so we must NOT emit a trailing newline
    // here — doing so produced double-newline output vs hosted libc printf.
    ldp  x29, x30, [sp], #16
    ret

# _itoa_uart(v) -> print decimal digits to UART
#   ABI-clean: scratch = caller-saved x6,x7,x8 (which _putchar's x2-x5 leaves
#   untouched); never clobbers x9-x28. A minimal x29/x30 frame preserves LR
#   across the _putchar calls.
#   FZ-ABI-001/006: handles INT64_MIN structurally (after neg the value is
#   treated as an unsigned magnitude via udiv, so the extreme negative never
#   re-enters signed arithmetic) and the digit buffer is 24 bytes —
#   provably large enough for 19 digits + '-' + NUL (21 max).
_itoa_uart:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x6, x0         // value
    mov  x8, xzr        // digit count
    cmp  x6, xzr
    b.ge _itoa_pos
    mov  x0, #45
    bl   _putchar
    neg  x6, x6         // INT64_MIN wraps to itself; udiv below treats the
_itoa_pos:              //  magnitude as unsigned 2^63 (correct)
    // build digits in a 24-byte stack buffer (19 digits + sign + NUL)
    sub  sp, sp, #24
    mov  x8, xzr
_itoa_loop:
    mov  x0, x6
    mov  x1, #10
    udiv x7, x0, x1     // unsigned: magnitude digits for negative values
    msub x0, x7, x1, x6
    add  x0, x0, #48
    add  x1, sp, x8
    strb w0, [x1]
    add  x8, x8, #1
    mov  x6, x7
    cmp  x6, xzr
    b.ne _itoa_loop
_itoa_rev:
    cmp  x8, xzr
    b.eq _itoa_done
    sub  x8, x8, #1
    add  x1, sp, x8
    ldrb w0, [x1]
    bl   _putchar
    b    _itoa_rev
_itoa_done:
    add  sp, sp, #24
    ldp  x29, x30, [sp], #16
    ret

# data
.section __DATA,__data
_uart_base: .quad 0x09000000
# heap grows up from 0x40200000, well inside the QEMU virt RAM window
# (0x40000000..0x50000000 with -m 256M); the image itself runs from the flash
# at 0x0, and the stack sits at 0x40001000 growing down, so no collision.
_heap_cursor: .quad 0x0000000040200000
# FZ-ABI-007: _malloc's owned-heap limit. Default 0x40400000 (the kernel's
# kalloc managed range starts there, so the bump can never hand out memory
# the kernel allocator may serve). The self-host boot patches this to
# 0xC0000000 (the end of task2's mapped identity window under -m 3G).
_heap_end: .quad 0x0000000040400000
