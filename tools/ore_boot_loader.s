    .text
.globl _start
# Runs from the flash at 0x0 (where -bios loads the raw image). Copies the
# whole image (4096 bytes; the image is far smaller) from flash into RAM at
# 0x40000000, then jumps to the RAM copy of _ore_entry. After this, ALL code
# and data run from writable RAM, so the mutable globals (_heap_cursor,
# _ore_argc_data/argv_data) are no longer in read-only flash.
_start:
    mov  x1, xzr            // src = flash 0x0
    movz x2, #0x0000
    movk x2, #0x4000, lsl #16   // dst = 0x40000000
    movz x3, #0x4000        // copy 16 KiB (image + vectors + handlers fit well inside)
    mov  x4, xzr
copy_loop:
    cmp  x4, x3
    b.ge copy_done
    ldrb w5, [x1, x4]
    strb w5, [x2, x4]
    add  x4, x4, #1
    b    copy_loop
copy_done:
    // second region: copy the ORE user program from flash offset 0x8000
    // (kernel image padded to 32KB by the boot script) to 0x40800000.
    // Header at 0x8000: [size:8][bytes...]. The task entry is patched into
    // the kernel's _task_entry slot at build time by the boot script.
    movz x5, #0x8000
    movk x5, #0x0000, lsl #16   // src = flash 0x8000
    ldr  x7, [x5]               // task size
    cbz  x7, no_task
    movz x3, #0x0000
    movk x3, #0x4080, lsl #16   // dst = 0x40800000
    add  x5, x5, #8             // src = 0x8008
    mov  x8, xzr
copy_task_loop:
    cmp  x8, x7
    b.ge no_task
    ldrb w9, [x5, x8]
    strb w9, [x3, x8]
    add  x8, x8, #1
    b    copy_task_loop
no_task:
    movz x0, #0x1000
    movk x0, #0x4000, lsl #16
    mov  sp, x0             // sp = 0x40001000 (RAM stack)
    mov  x0, xzr            // argc = 0
    mov  x1, xzr            // argv = 0
    adr  x7, _entry
    movz x8, #0x0000
    movk x8, #0x4000, lsl #16
    add  x7, x7, x8
    br   x7
