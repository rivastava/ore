    .text
.globl _start
# Runs from the flash at 0x0 (where -bios loads the raw image). Copies the
# kernel image (kernel_max bytes) from flash into RAM at kernel_base, then the
# task image from flash kernel_pad (a [size:8][bytes...] header) into RAM at
# task_base, then jumps to the RAM copy of _ore_entry. After this, ALL code
# and data run from writable RAM.
#
# The copy constants (kernel_base, kernel_max, kernel_pad, task_base) come
# from the _ld_* data slots in this file, which the construction pipeline
# patches from the ORE machine plan. The loader runs before RAM is set up, so
# it reads the slots PC-relative from flash (their assembled addresses minus
# the image base equal their flash offsets, which is what the adr at flash PC
# computes). A single declared source drives the loader, the kernel patch
# slots, and the combine step — the copy contract can no longer diverge.
_start:
    // ---- copy the kernel image: [flash 0x0, +kernel_max) -> kernel_base ----
    mov  x1, xzr            // src = flash 0x0
    adr  x2, _ld_kernel_base
    ldr  x2, [x2]           // dst = kernel_base
    adr  x3, _ld_kernel_max
    ldr  x3, [x3]           // copy kernel_max bytes
    mov  x4, xzr
copy_loop:
    cmp  x4, x3
    b.ge copy_done
    ldrb w5, [x1, x4]
    strb w5, [x2, x4]
    add  x4, x4, #1
    b    copy_loop
copy_done:
    // ---- copy the task image: [flash kernel_pad, +size) -> task_base ----
    // Header at flash kernel_pad: [size:8][bytes...]. The task entry is
    // patched into the kernel's _task_entry slot at build time.
    adr  x5, _ld_task_src
    ldr  x5, [x5]           // src = flash kernel_pad
    ldr  x7, [x5]           // task size
    cbz  x7, no_task
    adr  x3, _ld_task_base
    ldr  x3, [x3]           // dst = task_base
    add  x5, x5, #8         // src += 8 (skip the size header)
    mov  x8, xzr
copy_task_loop:
    cmp  x8, x7
    b.ge no_task
    ldrb w9, [x5, x8]
    strb w9, [x3, x8]
    add  x8, x8, #1
    b    copy_task_loop
no_task:
    movz x0, #0xf000
    movk x0, #0x4003, lsl #16
    mov  sp, x0             // sp = 0x4003f000 (dedicated EL1 bootstrap stack; old 0x40001000 overlapped low text)
    // Enable FP/SIMD at EL1 (CPACR_EL1.FPEN=0b11, bits 20:21) before running
    // ORE code. Compiler-generated _entry zeroes FPCR (msr fpcr, x2), which
    // traps as an Undefined Instruction while FP is disabled at EL1: without
    // this the freestanding and non-machine boot paths vector to VBAR_EL1+0x200
    // and execute image bytes as code. The kernel path enables EL0 FP later in
    // tests/kernel.s; this makes the EL1 bootstrap contract self-contained.
    movz x0, #0x30, lsl #16
    msr  cpacr_el1, x0
    isb
    mov  x0, xzr            // argc = 0
    mov  x1, xzr            // argv = 0
    adr  x7, _entry
    adr  x8, _ld_kernel_base
    ldr  x8, [x8]           // RAM base (same slot the kernel was copied to)
    add  x7, x7, x8
    br   x7

    .section __DATA,__data
# Loader copy constants. These are MANDATORY GENERATED BINDINGS: the values
# are zero here and every construction path (tools/build_kernel.sh) patches
# them from the ORE machine plan before an image can boot. Zero is poison —
# an unpatched loader copies nothing and jumps nowhere useful. kernel_max is
# the image copy bound (the image must stay below it); task_src is the flash
# offset of the [size:8][task] header; task_base is where the task lands in
# RAM. The freestanding (no-kernel) boot path is outside the machine model
# and patches these explicitly in its own scripts.
_ld_kernel_base: .quad 0
_ld_kernel_max: .quad 0
_ld_task_src: .quad 0
_ld_task_base: .quad 0
    .text
