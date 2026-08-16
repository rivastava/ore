// ORE kernel — hardened EL0<->EL1 boundary.
//
// EL1 kernel -> three EL0 user tasks (task2 = an ORE-compiled program).
// Each task runs at EL0 with its own user stack and its own kernel stack.
// SVC syscalls are handled with FULL task context save/restore (x0-x30,
// SP_EL0, ELR_EL1, SPSR_EL1) so registers survive the cross-task switch.
// The EL1 physical timer (PPI 30, verified empirically via GICD_ISPENDR0
// bit 30) preempts the running task and the round-robin is preemptive.
// File syscalls (open/lseek/read/close) serve a ramdisk that lives in
// the kernel image; task2 is the ORE program.
//
// CRITICAL: the exception entry MUST branch (b), not bl, to save_frame.
// A bl would overwrite X30 with the kernel's return address BEFORE the frame
// is pushed, so the frame's x30 slot would hold a kernel address — and when
// the task resumes, its `ret` would jump into the kernel at EL0. The return
// address travels in x16 (caller-saved scratch, untouched by save_frame).
//
// Address-space decision (FZ-ISOL-001): PER-TASK identity
// address spaces. Each task has its OWN TTBR0 (L0/L1/L2/L3 tables built at
// boot, all in block 0 so EL0 can never write them) and EL0 sees ONLY its
// own memory:
//   task0: block 0 pages 0-1 exec-only (its code is in the kernel image),
//          page 8 (0x40008000) = its private RW page, UART, GIC, and the
//          kernel allocator range [0x40400000,0x40800000) as EL1-only.
//   task1: same with page 10 (0x4000A000) private.
//   task2: block 0 as EL1-only AP=0b00 + UXN (EL0 fetch AND data denied),
//          UART, GIC, and [0x40200000,0xC0000000) as its writable universe
//          (image block 4, stack block 5, bump heap + kalloc range, and the
//          self-host compiler's multi-GB working set under -m 3G).
// Every context switch writes TTBR0_EL1 to the next task's tables and flushes
// the TLB (vmalle1) — ASIDs are unnecessary at 3 tasks and a 16ms timer;
// a full flush per switch is cheaper than ASID bookkeeping errors. The kernel
// code/data/stacks live in block 0, which is mapped EL1-accessible in every
// task's tables. EL0 faults are contained: the kernel reports
// "ISOL-KILL EC=.. W=.. FAR=.." and kills the faulting task instead of
// hanging the system.
//
// Syscalls (x8 = number, x0 = arg):
//   1 = putchar(x0)   2 = exit   3 = alloc(x0)   4 = free(x0, x1)
//   5 = open(x0=path) 6 = lseek(x0=fd, x1=off, x2=whence)
//   7 = read(x0=fd, x1=buf, x2=len)   8 = close(x0=fd)
//
// Memory map (QEMU virt RAM, -m 256M):
//   0x40000000  image base (flash loader copies here; code + data). The
//               loader copies the first 16KB; the image must stay < 16KB.
//   0x40000800  exception vector table (VBAR_EL1)
//   0x40010000  page tables (block 0, kernel-only):
//                 PT_LO 0x40010000  L0_0 0x40011000  L1_0 0x40012000
//                 L2M_0 0x40013000  L3_0 0x40014000
//                 L0_1  0x40015000  L1_1 0x40016000  L2M_1 0x40017000
//                 L3_1  0x40018000
//                 L0_2  0x40019000  L1_2 0x4001a000  L2M_2 0x4001b000
//                 L2H_2 0x4001c000  (tables end 0x4001d000)
//   0x40006000  task0 kernel stack (grows down)
//   0x40006800  task1 kernel stack (grows down)
//   0x40007000  task2 kernel stack (grows down)
//   0x40008000  task0 private RW page (page 8 of block 0, its user stack)
//   0x4000A000  task1 private RW page (page 10 of block 0, its user stack)
//   0x40800000  task2 = the ORE program (block 4, EL0 RW + exec)
//   0x40a00000  task2 user stack (SP_EL0, block 5, EL0 RW)
//   0x40200000  heap (runtime _malloc bump)
//
// TCB layout (per task, 56 bytes; _tcb0 / _tcb1 / _tcb2 in .data):
//   0x00  spsr_el1   (fresh switch: SPSR = EL0t)
//   0x08  entry      (fresh switch: ELR = task entry; 0 = dead/unconfigured)
//   0x10  user_stack_top (fresh switch: SP_EL0)
//   0x18  kernel_stack_top
//   0x20  frame      (saved context-frame base; 0 = task never ran)
//   0x28  ttbr0      (the task's L0 table base; loaded on every switch)
//   0x30  stack_floor (FZ-STACK-001: lowest legal SP_EL0; an EL0 entry with
//                      SP below it kills the task — see save_frame)
//
// Context frame (pushed on the CURRENT task's kernel stack, 272 bytes):
//   [fp+0x00..0x1E8]  x0..x30
//   [fp+0x1F0]        sp_el0
//   [fp+0x1F8]        elr_el1
//   [fp+0x200]        spsr_el1
//   fp is the base; kernel_stack_top = fp + 272

    .text
.globl _start
_entry:
    movz x0, #0x1000
    movk x0, #0x4000, lsl #16
    mov  sp, x0  // early EL1 stack (replaced before the first task runs)
    // FZ-KERN-002: pin SPSel=1 explicitly so EL0 exceptions route to the
    // EL1h vectors with SP_EL1 regardless of the reset value (QEMU boots
    // with SPSel=1; this removes the architecture-behavior dependency).
    msr  spsel, #1
    isb
    adr  x0, _vectors
    msr  vbar_el1, x0  // install exception vectors
    isb

    // ---- init TCBs ----
    adr  x0, _tcb0
    movz x1, #0
    str  x1, [x0, #0x00]  // spsr = EL0t
    adr  x1, task_a
    str  x1, [x0, #0x08]  // entry
    movz x1, #0x9000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x10]  // user_stack_top = 0x40009000 (private page 8)
    movz x1, #0x6000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x18]  // kernel_stack_top = 0x40006000
    str  xzr, [x0, #0x20] // frame = 0 (never ran)
    movz x1, #0x1000
    movk x1, #0x4001, lsl #16
    str  x1, [x0, #0x28]  // ttbr0 = L0_0
    movz x1, #0x8000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x30]  // stack_floor = private page base (1 page)

    adr  x0, _tcb1
    movz x1, #0
    str  x1, [x0, #0x00]
    adr  x1, task_b
    str  x1, [x0, #0x08]
    movz x1, #0xb000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x10]  // user_stack_top = 0x4000B000 (private page 10)
    movz x1, #0x6800
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x18]  // kernel_stack_top = 0x40006800
    str  xzr, [x0, #0x20]
    movz x1, #0x5000
    movk x1, #0x4001, lsl #16
    str  x1, [x0, #0x28]  // ttbr0 = L0_1
    movz x1, #0xa000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x30]  // stack_floor = private page base (1 page)

    // task2 = the ORE-compiled program. It is assembled at 0x40800000
    // (block 4, mapped AP=0b01 EL0+EL1 RW + executable) so the EL0 task can
    // read/write its own code+data (the WnE rule forbids EL0-writable memory
    // being EL1-executed, but the kernel never fetches task code). The boot
    // script patches _task_entry to the program's address.
    // task2's user stack must be in an EL0-WRITABLE block (block 4/5, AP=0b01).
    // block 0 is EL0-execute-only so a stack there faults on push. The stack
    // TOP comes from the patched _task_stack_top slot (default 0x40a00000;
    // the self-host compiler raises it to 0x41e00000 for ~22MB of stack —
    // its recursion overflows 1.5MB and would clobber its own image).
    adr  x0, _tcb2
    movz x1, #0
    str  x1, [x0, #0x00]
    adr  x1, _task_entry
    ldr  x2, [x1]
    // if the slot still holds the build marker, task2 is not configured:
    // zero the entry so the scheduler skips it (never switches to task2)
    movz x3, #0x534b
    movk x3, #0x5441, lsl #16
    movk x3, #0x455f, lsl #32
    movk x3, #0x4f52, lsl #48   // 0x4F52455F5441534B "ORE_TASK"
    cmp  x2, x3
    csel x2, xzr, x2, eq
    str  x2, [x0, #0x08]
    adr  x1, _task_stack_top
    ldr  x1, [x1]
    str  x1, [x0, #0x10]  // user_stack_top (patched; default 0x40a00000)
    movz x1, #0x7000
    movk x1, #0x4000, lsl #16
    str  x1, [x0, #0x18]  // kernel_stack_top = 0x40007000
    str  xzr, [x0, #0x20]
    movz x1, #0x9000
    movk x1, #0x4001, lsl #16
    str  x1, [x0, #0x28]  // ttbr0 = L0_2
    // FZ-STACK-001: task2's stack floor comes from the patched slot (default
    // 0x40900000 = 1MB of stack below the 0x40a00000 default top; the
    // self-host boot patches floor 0x40a00000 and top 0x41e00000 for ~20MB).
    adr  x1, _task_stack_floor
    ldr  x1, [x1]
    str  x1, [x0, #0x30]  // stack_floor

    // ---- init the physical allocator free list ----
    // one free block covering [_kalloc_start, _kalloc_end):
    //   [0x40400000, 0x40800000)  size = 0x400000
    // FZ-ABI-011: the range ends at the task image base, so the allocator
    // can never hand out the running task's image/stack/heap memory.
    adr  x0, _kfree_head
    movz x1, #0x0000
    movk x1, #0x4040, lsl #16
    str  x1, [x0]           // head = 0x40400000
    movz x2, #0x0000
    movk x2, #0x0040, lsl #16   // size = 0x00400000 (= 0x40800000 - 0x40400000)
    str  x2, [x1]           // block.size
    str  xzr, [x1, #8]      // block.next = null

    // ---- MMU setup (FZ-ISOL-001): PER-TASK address spaces ----
    // Every task gets its own L0/L1/L2(+L3) tables so EL0 sees ONLY its own
    // memory. All tables live in block 0 (kernel-only): EL0 cannot modify
    // translation tables. Table addresses (13 tables, 4KB each):
    //   PT_LO 0x40010000  (L2 for VA 0..1GB: UART + GIC, shared by all)
    //   L0_0  0x40011000  L1_0 0x40012000  L2M_0 0x40013000  L3_0 0x40014000
    //   L0_1  0x40015000  L1_1 0x40016000  L2M_1 0x40017000  L3_1 0x40018000
    //   L0_2  0x40019000  L1_2 0x4001a000  L2M_2 0x4001b000  L2H_2 0x4001c000
    //   (end 0x4001d000)
    // Zero all 13 tables (52KB).
    movz x0, #0x0000
    movk x0, #0x4001, lsl #16
    mov  x1, #6656
    mov  x2, xzr
_pt_zero:
    str  xzr, [x0, x2]
    add  x2, x2, #8
    sub  x1, x1, #1
    cbnz x1, _pt_zero
    // PT_LO: UART 0x09000000 (idx 0x48, EL0+EL1 RW device — the ORE runtime
    //   writes the UART directly at EL0) and GIC 0x08000000 (idx 0x40, AP=0b00
    //   EL1-only — the ONE forbidden device for EL0).
    movz x0, #0x0741
    movk x0, #0x0900, lsl #16
    movz x1, #0x0000
    movk x1, #0x4001, lsl #16
    add  x1, x1, #0x240     // 0x48*8
    str  x0, [x1]
    movz x0, #0x0701
    movk x0, #0x0800, lsl #16
    movz x1, #0x0000
    movk x1, #0x4001, lsl #16
    add  x1, x1, #0x200     // 0x40*8
    str  x0, [x1]
    // L0_i[0] = L1_i | 0b11 ; L1_i[0] = PT_LO | 0b11 ; L1_i[1] = L2M_i | 0b11
    // task0: L0_0[0] = L1_0
    movz x0, #0x2000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x1000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L0_0[0]
    movz x0, #0x0000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x2000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_0[0] = PT_LO
    movz x0, #0x3000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x2008
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_0[1] = L2M_0
    // task1: L0_1[0] = L1_1
    movz x0, #0x6000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x5000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L0_1[0]
    movz x0, #0x0000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x6000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_1[0] = PT_LO
    movz x0, #0x7000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x6008
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_1[1] = L2M_1
    // task2: L0_2[0] = L1_2 ; L1_2[2] = L2H_2 (2-3GB compiler heap)
    movz x0, #0xa000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x9000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L0_2[0]
    movz x0, #0x0000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0xa000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_2[0] = PT_LO
    movz x0, #0xb000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0xa008
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_2[1] = L2M_2
    movz x0, #0xc000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0xa010
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L1_2[2] = L2H_2
    // L2M_0/L2M_1[0] = L3_i (block 0 as 4KB pages)
    movz x0, #0x4000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x3000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L2M_0[0]
    movz x0, #0x8000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    movz x1, #0x7000
    movk x1, #0x4001, lsl #16
    str  x0, [x1]           // L2M_1[0]
    // L3_0: block 0 pages. Default: EL0 fully denied (AP=0b00 + UXN) —
    //   kernel code/data/stacks are EL1-only. Then pages 0-1 (the demo
    //   tasks' own code, which lives in the kernel image) become EL0
    //   execute-only (UXN cleared), and page 8 = task0's private RW page.
    movz x0, #0x4000
    movk x0, #0x4001, lsl #16       // L3_0
    movz x1, #0x0000
    movk x1, #0x4000, lsl #16       // phys base 0x40000000
    mov  x2, #512
    movz x3, #0x040f
    movk x3, #0x2000, lsl #48       // page flags: AP=0b00 + UXN(bit53)
    bl   _pt_fill_pages
    // page 0, 1: EL0 execute-only (UXN=0) — the demo task fetches its code
    movz x3, #0x040f
    orr  x4, x1, x3
    str  x4, [x0]
    add  x4, x1, #0x1000
    orr  x4, x4, x3
    str  x4, [x0, #8]
    // page 8 (0x40008000): task0's private RW page
    movz x3, #0x044f
    movk x3, #0x2000, lsl #48       // AP=0b01 + UXN
    add  x4, x1, #0x8000
    orr  x4, x4, x3
    str  x4, [x0, #64]              // L3_0[8]
    // L3_1: same for task1; page 10 (0x4000A000) private
    movz x0, #0x8000
    movk x0, #0x4001, lsl #16       // L3_1
    movz x1, #0x0000
    movk x1, #0x4000, lsl #16
    mov  x2, #512
    movz x3, #0x040f
    movk x3, #0x2000, lsl #48
    bl   _pt_fill_pages
    movz x3, #0x040f
    orr  x4, x1, x3
    str  x4, [x0]
    add  x4, x1, #0x1000
    orr  x4, x4, x3
    str  x4, [x0, #8]
    movz x3, #0x044f
    movk x3, #0x2000, lsl #48
    add  x4, x1, #0xa000
    orr  x4, x4, x3
    str  x4, [x0, #80]              // L3_1[10]
    // L2M_0/L2M_1 indices 2..3: the kernel allocator range
    // [0x40400000,0x40800000) as EL1-only blocks (AP=0b00 + UXN) so a demo
    // task calling alloc/free can never fault the kernel, and the blocks are
    // invisible to EL0. FZ-ABI-011: bounded at the task image base (block 4)
    // so allocator memory is structurally disjoint from the image/stack/heap.
    // Nothing else in the demo tasks' spaces.
    movz x0, #0x3000
    movk x0, #0x4001, lsl #16       // L2M_0
    bl   _pt_kpriv_fill
    movz x0, #0x7000
    movk x0, #0x4001, lsl #16       // L2M_1
    bl   _pt_kpriv_fill
    // L2M_2[0] = block 0, AP=0b00 + UXN (EL0 cannot read/write/fetch kernel)
    movz x0, #0x0705
    movk x0, #0x4000, lsl #16
    movk x0, #0x2000, lsl #48
    movz x1, #0xb000
    movk x1, #0x4001, lsl #16       // L2M_2
    str  x0, [x1]
    // L2M_2[1..511] = identity blocks 0x40200000..0x80000000 (AP=0b01):
    //   the task's writable universe — image (block 4), stack (block 5),
    //   bump heap (block 1), kalloc-served buffers. IDENTITY: entry i maps
    //   VA 0x40000000 + i*2MB to the same PA.
    movz x0, #0x0000
    movk x0, #0x4000, lsl #16
    mov  x2, #1
    movz x3, #0x0745
_pt_user_2:
    lsl  x5, x2, #21
    add  x5, x0, x5
    orr  x5, x5, x3
    str  x5, [x1, x2, lsl #3]
    add  x2, x2, #1
    cmp  x2, #512
    b.lo _pt_user_2
    // L2H_2[0..511] = identity blocks 0x80000000..0xC0000000 (AP=0b01):
    //   the self-host compiler's working set under -m 3G.
    movz x0, #0x0000
    movk x0, #0x8000, lsl #16
    movz x1, #0xc000
    movk x1, #0x4001, lsl #16       // L2H_2
    mov  x2, xzr
    movz x3, #0x0745
_pt_hi_2:
    lsl  x5, x2, #21
    add  x5, x0, x5
    orr  x5, x5, x3
    str  x5, [x1, x2, lsl #3]
    add  x2, x2, #1
    cmp  x2, #512
    b.lo _pt_hi_2
    // FZ-STACK-001: an UNMAPPED guard page below the task's stack floor.
    // The block containing (floor - 0x1000) is re-mapped as 4KB pages in
    // L3G_2 with the guard page itself left unmapped, so an overflowing
    // stack faults (EL0 data abort -> ISOL-KILL) instead of corrupting the
    // task image below it. A single generated frame can never skip the page:
    // the largest frame in the whole corpus is < 512 bytes (measured), and
    // the save_frame SP-floor check catches even that impossible case at
    // the next exception entry. 0 = no guard configured.
    adr  x9, _task_stack_floor
    ldr  x9, [x9]
    cbz  x9, Lguard_none
    sub  x10, x9, #0x1000       // guard page address
    movz x11, #0x0000
    movk x11, #0x4000, lsl #16
    cmp  x10, x11
    b.lo Lguard_none            // below the identity window: skip
    movz x11, #0x0000
    movk x11, #0x8000, lsl #16
    cmp  x10, x11
    b.hs Lguard_none            // above the identity window: skip
    mov  x13, x10               // guard VA (identity PA)
    movz x14, #0x0000
    movk x14, #0x4000, lsl #16
    sub  x13, x13, x14          // guard - 0x40000000
    lsr  x13, x13, #21          // x13 = L2M_2 block index
    lsr  x14, x10, #12
    and  x14, x14, #0x1FF       // x14 = page index within the block
    movz x15, #0xd000
    movk x15, #0x4001, lsl #16  // x15 = L3G_2
    movz x17, #0x0000
    movk x17, #0x4000, lsl #16  // x17 = 0x40000000
    lsl  x16, x13, #21          // block base = 0x40000000 + idx*2MB
    add  x16, x16, x17
    mov  x5, xzr                // page counter
    movz x4, #0x0747            // page descriptor: valid + 0b11 type + AP=0b01 + attr1
Lguard_fill:
    cmp  x5, x14
    b.eq Lguard_skip_page
    lsl  x6, x5, #12
    add  x6, x16, x6
    orr  x6, x6, x4
    str  x6, [x15, x5, lsl #3]
    b    Lguard_next
Lguard_skip_page:
    str  xzr, [x15, x5, lsl #3]
Lguard_next:
    add  x5, x5, #1
    cmp  x5, #512
    b.lo Lguard_fill
    // point L2M_2[block] at the L3 page table
    movz x1, #0xb000
    movk x1, #0x4001, lsl #16   // L2M_2
    movz x0, #0xd000
    movk x0, #0x4001, lsl #16
    orr  x0, x0, #3
    str  x0, [x1, x13, lsl #3]
Lguard_none:
    // MAIR_EL1: attr0=0x00 (Device-nGnRnE), attr1=0xff (Normal WBWA)
    movz x0, #0xff00
    movk x0, #0x0000, lsl #16
    msr  mair_el1, x0
    // TCR_EL1: T0SZ=16 (48-bit VA), TG0=4KB(00), IRGN0/ORGN0=01(WBWA),
    // SH0=11(IS), IPS=010 (40-bit phys), HA=1(bit39) HD=1(bit40) so the
    // hardware maintains the access flag instead of faulting on it.
    // Field at lsl#32: IPS(0b010 bits1:0)=0x2 | HA(bit7)=0x80 | HD(bit8)=0x100
    movz x0, #0x3510
    movk x0, #0x0000, lsl #16
    movk x0, #0x0182, lsl #32
    movk x0, #0x0000, lsl #48
    msr  tcr_el1, x0
    // TTBR0_EL1 = L0_0 (task0's tables). The boot code runs at EL1 from
    // block 0, which task0's tables map EL1-accessible.
    movz x0, #0x1000
    movk x0, #0x4001, lsl #16
    msr  ttbr0_el1, x0
    // Full cache/TLB maintenance: ensure the table writes are visible, then
    // invalidate TLB + I-cache (the kernel's own code lives inside the block
    // being remapped, so a stale I-cache line after MMU-enable corrupts the
    // fetch).
    dsb  sy
    tlbi vmalle1
    dsb  sy
    ic   iallu
    dsb  sy
    isb
    // enable MMU + I-cache only (D-cache OFF: C=0) so the page-table walk
    // reads fresh RAM, not stale D-cache lines
    movz x0, #0x1001
    movk x0, #0x0000, lsl #16
    movk x0, #0x0000, lsl #32
    movk x0, #0x0000, lsl #48
    msr  sctlr_el1, x0
    isb
    tlbi vmalle1
    dsb  sy
    ic   iallu
    dsb  sy
    isb

    // ---- timer + GIC init: EL1 physical timer -> IRQ 46 -> preemption
    // GICv2: distributor 0x08000000, CPU interface 0x08010000.
    // The EL1 physical timer (CNTP_*) maps to SPI 14 -> global IRQ 46.
    // GICD_CTLR = 0x08000000 (enable group0+group1)
    movz x0, #0x0003
    movz x1, #0x0000
    movk x1, #0x0800, lsl #16
    str  w0, [x1]
    // GICD_ISENABLER0 = 0x08000100: enable PPI 30 (the EL1 physical timer).
    //   Verified empirically: when the timer fires, GICD_ISPENDR0 bit 30 is
    //   set (intid 30 = PPI 30), not SPI 46 as previously assumed.
    movz x0, #0x0000
    movk x0, #0x4000, lsl #16
    movz x1, #0x0100
    movk x1, #0x0800, lsl #16
    str  w0, [x1]
    // GICC_CTLR = 0x08010000 (enable group0+group1)
    movz x0, #0x0003
    movz x1, #0x0000
    movk x1, #0x0801, lsl #16
    str  w0, [x1]
    // GICC_PMR = 0x08010004 (priority mask: accept all)
    movz x0, #0x00f0
    movz x1, #0x0004
    movk x1, #0x0801, lsl #16
    str  w0, [x1]
    // Timer: CNTP_TVAL_EL0 = countdown (~1000000 ticks at 62.5MHz = 16ms)
    movz x0, #0x4240
    movk x0, #0x000f, lsl #16
    msr  cntp_tval_el0, x0
    // CNTP_CTL_EL0: enable (bit0=1), unmask (bit1=0)
    movz x0, #1
    msr  cntp_ctl_el0, x0
    // unmask IRQs (PSTATE.I=0 via daifclr #2)
    msr  daifclr, #2

    // current = 0; switch into task0 (first switch: fresh-entry path)
    adr  x0, _current
    str  xzr, [x0]
    adr  x0, _tcb0
    bl   switch_first
    // switch_first does not return (eret into the task)

// First switch into a fresh task: load ELR/SPSR/SP_EL0/SP_EL1/TTBR0 from its
// TCB (x0 = tcb base) and eret. Called once per task via bl from boot.
switch_first:
    ldr  x1, [x0, #0x10]
    msr  sp_el0, x1
    ldr  x1, [x0, #0x08]
    msr  elr_el1, x1
    ldr  x1, [x0, #0x00]
    msr  spsr_el1, x1
    ldr  x1, [x0, #0x28]
    msr  ttbr0_el1, x1
    tlbi vmalle1
    dsb  sy
    isb
    ldr  x1, [x0, #0x18]
    mov  sp, x1
    eret

// ---------------- EL0 user tasks ----------------
// Each task prints its letter ONCE, then busy-loops forever (a counting loop
// with NO syscalls). The only thing that switches tasks is the TIMER IRQ
// preempting the running task — so the ABABAB... interleave is produced
// purely by preemptive scheduling.
// Each task keeps a live marker in x19 and checks it after every wake to
// prove the preempted context is fully restored.

task_a:
    movz x19, #0x1111       // live marker (must survive every preemption)
    movz x20, #0x1111       // expected value
    movz x21, #0            // busy counter
    // FZ-ISOL-001 positive control: task0's private page (0x40008000) is
    // mapped ONLY in this task's address space. Stamp it once; every busy
    // iteration re-reads it and faults-free only because the L3 page exists.
    movz x22, #0xabcd
    movz x23, #0x8000
    movk x23, #0x4000, lsl #16   // 0x40008000 = task0's private page
    str  x22, [x23]
task_a_loop:
    // print 'A', then busy-loop ~1M iterations, repeat
    ldr  x24, [x23]             // private page must survive (and be readable)
    cmp  x24, x22
    b.ne trap_bad
    movz x0, #65
    movz x8, #1
    svc  #0
    movz x21, #0xffff
task_a_busy:
    cmp  x19, x20           // marker must survive every preemption
    b.ne trap_bad
    sub  x21, x21, #1
    cbnz x21, task_a_busy   // busy work — preempted by the timer
    b    task_a_loop

task_b:
    movz x19, #0x2222
    movz x20, #0x2222
    movz x21, #0
    movz x22, #0xbeef
    movz x23, #0xa000
    movk x23, #0x4000, lsl #16   // 0x4000A000 = task1's private page
    str  x22, [x23]
task_b_loop:
    ldr  x24, [x23]
    cmp  x24, x22
    b.ne trap_bad
    movz x0, #66
    movz x8, #1
    svc  #0
    movz x21, #0xffff
task_b_busy:
    cmp  x19, x20
    b.ne trap_bad
    sub  x21, x21, #1
    cbnz x21, task_b_busy
    b    task_b_loop

trap_bad:
    movz x0, #33            // '!'
    movz x8, #1
    svc  #0
    b    trap_bad

// Default task2 stub: if the boot script links an ORE-compiled program
// its renamed _ore_task overrides this (last definition wins in ore_asm.py).
// When present, the ORE program runs here as task2 with the ramdisk syscalls.
_ore_task:
    movz x0, #95            // '_'
    movz x8, #1
    svc  #0
    b    _ore_task

    .align 11
_vectors:
    b _el1t_sync
    .space 0x7c
    b _el1t_irq
    .space 0x7c
    b _el1t_fiq
    .space 0x7c
    b _el1t_serror
    .space 0x7c
    b _el0t_sync
    .space 0x7c
    b _el0t_irq
    .space 0x7c
    b _el0t_fiq
    .space 0x7c
    b _el0t_serror
    .space 0x7c
    b _el1h_sync
    .space 0x7c
    b _el1h_irq
    .space 0x7c
    b _el1h_fiq
    .space 0x7c
    b _el1h_serror
    .space 0x7c
    b _el0h_sync
    .space 0x7c
    b _el0h_irq
    .space 0x7c
    b _el0h_fiq
    .space 0x7c
    b _el0h_serror
    .space 0x7c

_el1t_sync:   b _unhandled
_el1t_irq:    b _unhandled
_el1t_fiq:    b _unhandled
_el1t_serror: b _unhandled

// Shared sync handler for EL0t (+0x200) and EL1h (+0x400) vectors — QEMU
// takes an EL0 svc at the EL1h slot using SP_EL1. Entry: SP_EL1 is the
// CURRENT task's kernel stack; push a 272-byte context frame, dispatch on the
// saved x8, then round-robin to the OTHER task by restoring ITS frame (or
// first-switching into it).
_el0t_sync:
_el1h_sync:
    // EC check: must be SVC (EC=0x15); anything else is a trap, not a syscall.
    // The check's scratch (x9) is the TASK's live register — push it out of
    // the way first; ldr does not touch the flags, so the b.eq below still
    // reads the comparison.
    str  x9, [sp, #-8]!
    mrs  x9, esr_el1
    lsr  x9, x9, #26
    cmp  x9, #0x15
    ldr  x9, [sp], #8
    b.eq _svc_entry
    // EL0/EL1 fault: distinguish the source by SPSR.M. A fault from
    // EL0 is contained (reported + task killed); a fault from EL1 is a kernel
    // bug (reported + halt).
    stp  x9, x10, [sp, #-16]!
    mrs  x9, spsr_el1
    and  x9, x9, #0xF
    cmp  x9, #0
    ldp  x9, x10, [sp], #16
    b.eq _el0_fault
    b    _kernel_fault
_svc_entry:
    // Stash the TASK's x16 on the stack ABOVE the frame the push is about
    // to cover, then use x16 as the return-address carrier. The restore pops
    // it after the frame. (A frame-slot pre-write is unencodable: a negative
    // offset store needs pre-index, which would also move SP.) Branch (not
    // bl) to save_frame: the task's X30 must be preserved too (a bl would
    // overwrite it before the frame is pushed, so the frame's x30 slot would
    // hold a kernel address — and when the task resumes, its `ret` would jump
    // into the kernel at EL0).
    str  x16, [sp, #-8]!
    adr  x16, _sync_after_save
    b    save_frame
_sync_after_save:
    // ---- dispatch on saved x8 (COMPLETE table: 1-8) ----
    ldr  x8, [sp, #64]
    cmp  x8, #1
    b.eq _sys_putchar
    cmp  x8, #2
    b.eq _sys_exit
    cmp  x8, #3
    b.eq _sys_alloc
    cmp  x8, #4
    b.eq _sys_free
    cmp  x8, #5
    b.eq _sys_open
    cmp  x8, #6
    b.eq _sys_lseek
    cmp  x8, #7
    b.eq _sys_read
    cmp  x8, #8
    b.eq _sys_close
    b    _sys_unknown

// ---- save full context of the current task (shared: sync + IRQ) ----
// Push a 272-byte frame on SP_EL1 (the current task's kernel stack), record
// the frame base in the current TCB, then branch to the dispatch (sync) or
// the round-robin (IRQ) via _after_save.
save_frame:
    stp  x0, x1, [sp, #-272]!
    stp  x2, x3, [sp, #16]
    stp  x4, x5, [sp, #32]
    stp  x6, x7, [sp, #48]
    stp  x8, x9, [sp, #64]
    stp  x10, x11, [sp, #80]
    stp  x12, x13, [sp, #96]
    stp  x14, x15, [sp, #112]
    stp  x16, x17, [sp, #128]
    stp  x18, x19, [sp, #144]
    stp  x20, x21, [sp, #160]
    stp  x22, x23, [sp, #176]
    stp  x24, x25, [sp, #192]
    stp  x26, x27, [sp, #208]
    stp  x28, x29, [sp, #224]
    str  x30, [sp, #240]
    mrs  x9, sp_el0
    str  x9, [sp, #248]
    mrs  x9, elr_el1
    str  x9, [sp, #256]
    mrs  x9, spsr_el1
    str  x9, [sp, #264]

    // ---- record frame base into the CURRENT task's TCB ----
    // tcb = &_tcb0[current];  tcb.frame = sp
    // (str sp would assemble to str xzr — Rt=31 means XZR for stores, so
    // move sp through a scratch register first)
    adr  x9, _current
    ldr  x10, [x9]
    movz x11, #0x38         // 56-byte TCB stride
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10
    mov  x9, sp
    str  x9, [x11, #0x20]

    // ---- FZ-STACK-001: EL0 stack-floor check ----
    // Every EL0 entry (svc, IRQ, fault) carries SP_EL0 in the frame; if it
    // has sunk below the task's stack floor the stack overflowed. The
    // unmapped guard page makes the overflow fault synchronously; this check
    // is the backstop that also catches a frame large enough to skip the
    // guard entirely. A violation kills the task (report + continue).
    ldr  x9, [sp, #248]     // saved SP_EL0
    ldr  x12, [x11, #0x30]  // stack_floor
    cbz  x12, Lstack_ok     // 0 = no floor configured
    cmp  x9, x12
    b.lo _stack_kill
Lstack_ok:
    mov  x30, x16           // return to the caller (b, not bl, was used)
    ret

// ---- FZ-STACK-001: stack overflow — deterministic task termination ----
// The task's EL0 stack went below its floor: report the violating SP and
// kill the task (entry = 0). The scheduler skips dead tasks and the system
// keeps running — a stack overflow is never an unexplained hang.
_stack_kill:
    adr  x0, stackkill_msg
    bl   _uart_str
    mov  x0, x9             // the violating SP_EL0
    bl   _uart_hex8
    mov  x0, #10
    bl   _putchar
    adr  x9, _current
    ldr  x10, [x9]
    movz x11, #0x38
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10
    str  xzr, [x11, #0x08]  // entry = 0 -> dead
    b    _switch_after

_sys_putchar:
    ldr  x0, [sp, #0]       // saved x0 = char
    // _task_ab == 0 (patched for the self-host boot): suppress the demo
    // tasks' UART chatter so the compiler task's own output is the only
    // thing on the wire. The round-robin still runs (scheduler stress).
    adr  x1, _task_ab
    ldr  w1, [x1]
    cbz  w1, _sys_putchar_done
    bl   _putchar
_sys_putchar_done:
    b    _switch_after
_sys_exit:
    // Per-task termination (FZ-SYS-004): kill THIS task (clear its entry so
    // the scheduler skips it) and continue with the other tasks — exit() no
    // longer hangs the whole system.
    adr  x9, _current
    ldr  x10, [x9]
    movz x11, #0x38
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10
    str  xzr, [x11, #0x08]  // entry = 0 -> dead
    b    _switch_after
_sys_alloc:
    ldr  x0, [sp, #0]       // saved x0 = size
    bl   _kalloc
    str  x0, [sp, #0]       // return the block base in the saved x0
    b    _switch_after
_sys_free:
    ldr  x0, [sp, #0]       // saved x0 = block base
    ldr  x1, [sp, #8]       // saved x1 = size
    bl   _kfree
    str  x0, [sp, #0]       // return 0 (accepted) or -1 (rejected)
    b    _switch_after
// ---- ramdisk file syscalls ----
// Ramdisk layout: [nfiles:8] then per file [name_len:8][name bytes][data_len:8][data]
// fd table: each fd (0-3) = {base_ptr, data_len, pos}
_sys_open:
    // x0 = path ptr; find the file in the ramdisk; return fd or -1
    ldr  x14, [sp, #0]      // path (x14: _pt_check_el0_rw clobbers x0-x13)
    // FZ-ABI-013: validate the path pointer against the CURRENT task's page
    // tables before _fs_open walks it at EL1 — a wild/NULL pointer used to
    // be dereferenced by _fs_cmpname at EL1 and could fault the kernel into
    // a halt. NULL and unmapped/denied pointers are rejected with -1.
    cbz  x14, _sys_open_bad
    mov  x0, x14
    bl   _pt_check_el0_rw
    cbnz x0, _sys_open_bad
    mov  x0, x14
    bl   _fs_open
    str  x0, [sp, #0]
    b    _switch_after
_sys_open_bad:
    movn x0, #0             // -1
    str  x0, [sp, #0]
    b    _switch_after
_sys_lseek:
    ldr  x0, [sp, #0]       // fd
    ldr  x1, [sp, #8]       // offset
    ldr  x2, [sp, #16]      // whence
    bl   _fs_lseek
    str  x0, [sp, #0]
    b    _switch_after
_sys_read:
    ldr  x0, [sp, #0]       // fd
    ldr  x1, [sp, #8]       // buf
    ldr  x2, [sp, #16]      // len
    bl   _fs_read
    str  x0, [sp, #0]
    b    _switch_after
_sys_close:
    ldr  x0, [sp, #0]       // fd
    bl   _fs_close
    str  x0, [sp, #0]
    b    _switch_after
_sys_unknown:
    movz x0, #63            // '?'
    bl   _putchar
    movn x0, #0             // -1: a bad syscall number is REJECTED
    str  x0, [sp, #0]
    b    _switch_after

// ---- EL0 fault containment (FZ-ISOL-001) ----
// A faulting EL0 task is deterministic containment: report the fault class
// and address, kill the task, and keep the system running. The report is the
// gate evidence: "ISOL-KILL EC=<hex2> W=<0|1> FAR=0x<hex8>".
_el0_fault:
    // save the faulting task's frame first (the registers below are scratch)
    str  x16, [sp, #-8]!
    adr  x16, _fault_after_save
    b    save_frame
_fault_after_save:
    adr  x0, isolkill_msg
    bl   _uart_str
    mrs  x9, esr_el1
    lsr  x10, x9, #26           // EC
    mov  x0, x10
    bl   _uart_hex2
    adr  x0, isol_w_msg
    bl   _uart_str
    mrs  x9, esr_el1            // re-read: the prints clobbered x9
    lsr  x10, x9, #6
    and  x10, x10, #1           // WnR
    add  x0, x10, #48
    bl   _putchar
    adr  x0, isol_va_msg
    bl   _uart_str
    mrs  x0, far_el1
    bl   _uart_hex8
    mov  x0, #10
    bl   _putchar
    // kill the faulting task: entry = 0 (the scheduler skips dead tasks)
    adr  x9, _current
    ldr  x10, [x9]
    movz x11, #0x38
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10
    str  xzr, [x11, #0x08]
    b    _switch_after

// ---- EL1 fault = kernel bug: report and halt ----
_kernel_fault:
    adr  x0, kernfault_msg
    bl   _uart_str
    mrs  x9, esr_el1
    lsr  x0, x9, #26
    bl   _uart_hex2
    adr  x0, kernfault_far
    bl   _uart_str
    mrs  x0, far_el1
    bl   _uart_hex8
    adr  x0, kernfault_elr
    bl   _uart_str
    mrs  x9, elr_el1
    mov  x0, x9
    bl   _uart_hex8
    mov  x0, #10
    bl   _putchar
_unhandled:
    b    _unhandled

// ---- UART report helpers (kernel-side; _putchar is in the kernel image) ----
// _uart_str(x0 = NUL-terminated string). Clobbers x1, x2..x5 via _putchar.
_uart_str:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    mov  x1, x0
_uart_str_loop:
    ldrb w0, [x1]
    cbz  w0, _uart_str_done
    bl   _putchar
    add  x1, x1, #1
    b    _uart_str_loop
_uart_str_done:
    ldp  x29, x30, [sp], #16
    ret
// _uart_hex2(x0): prints the low byte as 2 hex digits.
_uart_hex2:
    stp  x29, x30, [sp, #-16]!
    mov  x9, x0
    mov  x10, #2
_uh2_loop:
    lsr  x11, x9, #4
    and  x11, x11, #0xF
    cmp  x11, #9
    b.le _uh2_digit
    add  x11, x11, #55         // 'A'-10
    b    _uh2_out
_uh2_digit:
    add  x11, x11, #48         // '0'
_uh2_out:
    mov  x0, x11
    bl   _putchar
    lsl  x9, x9, #4
    sub  x10, x10, #1
    cbnz x10, _uh2_loop
    ldp  x29, x30, [sp], #16
    ret
// _uart_hex8(x0): prints the low 32 bits as 8 hex digits.
_uart_hex8:
    stp  x29, x30, [sp, #-16]!
    mov  x9, x0
    mov  x10, #8
_uh8_loop:
    lsr  x11, x9, #28
    and  x11, x11, #0xF
    cmp  x11, #9
    b.le _uh8_digit
    add  x11, x11, #55
    b    _uh8_out
_uh8_digit:
    add  x11, x11, #48
_uh8_out:
    mov  x0, x11
    bl   _putchar
    lsl  x9, x9, #4
    sub  x10, x10, #1
    cbnz x10, _uh8_loop
    ldp  x29, x30, [sp], #16
    ret

_switch_after:
    // ---- round-robin: current = (current + 1) mod 3 ----
    adr  x9, _current
    ldr  x10, [x9]
    add  x10, x10, #1
    cmp  x10, #3
    csel x10, xzr, x10, eq
    str  x10, [x9]

    // ---- load the NEXT task's TCB ----
    movz x11, #0x38
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10      // tcb = &_tcb0[next]

    // entry == 0 (dead or unconfigured): skip to the following task.
    // (Killed tasks are skipped by entry, never restored from their
    // stale frame.)
    ldr  x12, [x11, #0x08]
    cbz  x12, _skip_next

    // ---- switch to the next task's address space (FZ-ISOL-001) ----
    // Load TTBR0_EL1 with the task's L0 base and flush the TLB. A full
    // vmalle1 flush per switch is the simplest correct choice at 3 tasks:
    // no ASID bookkeeping, no stale-aliasing between the per-task tables.
    ldr  x13, [x11, #0x28]
    msr  ttbr0_el1, x13
    tlbi vmalle1
    dsb  sy
    isb

    // if tcb.frame != 0, restore from it; else first-switch into the task
    ldr  x12, [x11, #0x20]
    cbnz x12, _restore_frame
    b    _fresh_task
_skip_next:
    adr  x9, _current
    ldr  x10, [x9]
    add  x10, x10, #1
    cmp  x10, #3
    csel x10, xzr, x10, eq
    str  x10, [x9]
    movz x11, #0x38
    mul  x10, x10, x11
    adr  x11, _tcb0
    add  x11, x11, x10
    ldr  x12, [x11, #0x08]
    cbz  x12, _skip_unhandled   // wrapped around: no schedulable task remains
    ldr  x13, [x11, #0x28]
    msr  ttbr0_el1, x13
    tlbi vmalle1
    dsb  sy
    isb
    ldr  x12, [x11, #0x20]
    cbnz x12, _restore_frame
    b    _fresh_task
_fresh_task:
    // Load ELR/SPSR/SP_EL0 from the TCB (x11 = tcb base) FIRST, using x1 as
    // scratch — then initialize the fresh task's registers. Zeroing x0-x28
    // before the loads would clobber x11 (the TCB base) and fault.
    ldr  x1, [x11, #0x10]
    msr  sp_el0, x1
    ldr  x1, [x11, #0x08]
    msr  elr_el1, x1
    ldr  x1, [x11, #0x00]
    msr  spsr_el1, x1
    ldr  x1, [x11, #0x18]
    mov  sp, x1
    // fresh task: x0 = argc, x1 = argv from the patched slots (the ORE
    // program's _start stores them and expects x0=argc, x1=argv; other tasks
    // ignore them). Defaults: argc=1, argv=0.
    adr  x12, _task_argc
    ldr  x0, [x12]
    adr  x12, _task_argv_ptr
    ldr  x1, [x12]
    // Zero the remaining registers so no garbage (e.g. a previous task's
    // markers) contaminates the new task's state.
    mov  x2, xzr
    mov  x3, xzr
    mov  x4, xzr
    mov  x5, xzr
    mov  x6, xzr
    mov  x7, xzr
    mov  x8, xzr
    mov  x9, xzr
    mov  x10, xzr
    mov  x11, xzr
    mov  x12, xzr
    mov  x13, xzr
    mov  x14, xzr
    mov  x15, xzr
    mov  x16, xzr
    mov  x17, xzr
    mov  x18, xzr
    mov  x19, xzr
    mov  x20, xzr
    mov  x21, xzr
    mov  x22, xzr
    mov  x23, xzr
    mov  x24, xzr
    mov  x25, xzr
    mov  x26, xzr
    mov  x27, xzr
    mov  x28, xzr
    mov  x29, xzr
    mov  x30, xzr
    eret
_skip_unhandled:
    b    _unhandled

_restore_frame:
    mov  sp, x12            // SP_EL1 = the other task's frame base
    ldp  x0, x1, [sp, #0]
    ldp  x2, x3, [sp, #16]
    ldp  x4, x5, [sp, #32]
    ldp  x6, x7, [sp, #48]
    ldp  x8, x9, [sp, #64]
    ldp  x10, x11, [sp, #80]
    ldp  x12, x13, [sp, #96]
    ldp  x14, x15, [sp, #112]
    ldp  x16, x17, [sp, #128]
    ldp  x18, x19, [sp, #144]
    ldp  x20, x21, [sp, #160]
    ldp  x22, x23, [sp, #176]
    ldp  x24, x25, [sp, #192]
    ldp  x26, x27, [sp, #208]
    ldp  x28, x29, [sp, #224]
    ldr  x30, [sp, #240]
    ldr  x9, [sp, #248]
    msr  sp_el0, x9
    ldr  x9, [sp, #256]
    msr  elr_el1, x9
    ldr  x9, [sp, #264]
    msr  spsr_el1, x9
    // x9 was the temp for the three msr loads and now holds the SPSR —
    // RELOAD the task's x9 from the frame or the restored task runs with
    // x9 = its own PSTATE (observed as silent corruption of the ORE
    // compiler, which keeps live values in x9 across syscalls).
    ldr  x9, [sp, #72]
    add  sp, sp, #272       // pop the frame
    ldr  x16, [sp], #8      // pop the task's x16 (pushed by the exception entry)
    eret

_el0t_irq:
_el1h_irq:
    // IRQ handler. QEMU routes exceptions from EL0 to the EL1h vectors using
    // SP_EL1, so BOTH an EL0t and an EL1h IRQ land here — distinguish by the
    // pre-exception EL (SPSR_EL1.M). The check MUST preserve x9/x10 (the
    // interrupted context may be the kernel mid-handler with live values in
    // them — clobbering them here was observed corrupting the scheduler).
    // ldp/ldr do not touch the flags, so the b.eq below still works.
    stp  x9, x10, [sp, #-16]!
    mrs  x9, spsr_el1
    and  x9, x9, #0xF
    cmp  x9, #0
    ldp  x9, x10, [sp], #16
    b.eq _el0_preempt
    // IRQ while in EL1 (the kernel, e.g. mid-svc-handler): return untouched
    // (no EOI, no re-arm). The IRQ stays pending; it fires the moment the
    // CPU erets to EL0, where the preempt path EOI + re-arms it. Preempting
    // here would orphan the svc frame — the task's user registers live in
    // it, and a later restore from the IRQ frame would give the task KERNEL
    // register values (observed as silent corruption of the ORE compiler).
    eret
_el0_preempt:
    // IRQ while the task ran at EL0: preemptive context switch — save the
    // preempted task, re-arm the timer, round-robin to the other task,
    // restore, eret. Stash the TASK's x16 on the stack above the future
    // frame, then use x16 as the return-address carrier; branch (not bl) to
    // save_frame so the task's X30 survives in the frame.
    str  x16, [sp, #-8]!
    adr  x16, _irq_after_save
    b    save_frame
_irq_after_save:
    // re-arm the timer (CNTP_TVAL_EL0) for the next preemption
    movz x0, #0x4240
    movk x0, #0x000f, lsl #16
    msr  cntp_tval_el0, x0
    // EOI the GIC interrupt: read GICC_IAR (ack), write GICC_EOIR
    movz x9, #0x000c
    movk x9, #0x0801, lsl #16
    ldr  w10, [x9]           // GICC_IAR = ack (returns intid)
    movz x9, #0x0010
    movk x9, #0x0801, lsl #16
    str  w10, [x9]           // GICC_EOIR = end
    b    _switch_after
_el0t_fiq:    b _unhandled
_el0t_serror: b _unhandled
_el1h_fiq:    b _unhandled
_el1h_serror: b _unhandled
_el0h_sync:   b _unhandled
 _el0h_irq:    b _unhandled
 _el0h_fiq:    b _unhandled
 _el0h_serror: b _unhandled

 _unhandled:
    b    _unhandled

// ================= ramdisk filesystem =================
// Layout: [nfiles:8] then per file [name_len:8][name][data_len:8][data].
// fds are indices into _rd_fds (24 bytes each: base, size, pos).

// _fs_open(path=x0) -> fd or -1
// Registers: x19=path, x20=blob base, x21=blob end (exclusive),
// x22=nfiles remaining, x23=cursor.
_fs_open:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    stp  x19, x20, [sp, #-16]!
    stp  x21, x22, [sp, #-16]!
    stp  x23, x24, [sp, #-16]!
    mov  x19, x0             // path
    adr  x20, _rd_base
    ldr  x20, [x20]          // ramdisk base
    adr  x21, _rd_size
    ldr  x21, [x21]          // blob size
    add  x21, x20, x21       // blob end (exclusive) — FZ-FS-001 bound
    cbz  x20, _fs_open_fail
    cmp  x21, x20            // size <= 0: no blob
    b.le _fs_open_fail
    ldr  x22, [x20]          // nfiles (loop counter)
    // FZ-FS-001: cap nfiles (a bogus huge count walks past the blob).
    cmp  x22, #64
    b.hi _fs_open_fail
    add  x23, x20, #8        // cursor: abs addr of the first name_len
_fs_open_next:
    cbz  x22, _fs_open_fail  // no entries left
    // FZ-FS-001: the name_len field must be inside the blob.
    add  x24, x23, #8
    cmp  x24, x21
    b.hi _fs_open_fail
    ldr  x3, [x23]           // name_len
    cbz  x3, _fs_open_fail   // name_len == 0 would wildcard-match any path
    cmp  x3, #0
    b.lt _fs_open_fail       // FZ-FS-001: negative name_len
    add  x4, x23, #8         // name ptr
    add  x5, x4, x3          // name end (== data_len field addr)
    cmp  x5, x21
    b.hi _fs_open_fail       // FZ-FS-001: name must fit in the blob
    // FZ-ABI-013 (adversarial review): _fs_cmpname reads name_len bytes of
    // the task's path at EL1, so the FIRST byte (validated in _sys_open) is
    // not enough — a path ending just below the guard page would EL1-fault
    // the kernel into a halt. Validate the LAST byte too: the guard page is
    // the only unmapped page in task2's window, so endpoint checks cover any
    // contiguous path. (The walker clobbers x1-x13, so reload name_len/name.)
    mov  x0, x19
    add  x0, x0, x3
    sub  x0, x0, #1
    bl   _pt_check_el0_rw
    cbnz x0, _fs_open_fail
    ldr  x3, [x23]           // reload name_len
    add  x4, x23, #8         // reload name ptr
    mov  x0, x19
    mov  x1, x3
    mov  x2, x4
    bl   _fs_cmpname         // x0 = 0 if match (clobbers x1,x2,x5,x6,x7)
    add  x5, x4, x3          // abs addr of data_len (recompute; x5 clobbered)
    add  x6, x5, #8          // FZ-FS-001: data_len field must fit
    cmp  x6, x21
    b.hi _fs_open_fail
    ldr  x5, [x5]            // data_len  (fd table size field)
    cmp  x5, #0
    b.lt _fs_open_fail       // FZ-FS-001: negative data_len moves cursor back
    add  x6, x4, x3
    add  x6, x6, #8          // data ptr (fd table base field)
    add  x7, x6, x5          // FZ-FS-001: data must fit in the blob
    cmp  x7, x21
    b.hi _fs_open_fail
    add  x23, x6, x5         // cursor after data
    cbnz x0, _fs_open_no
    // match: find free fd
    mov  x7, #0
_fs_open_fd:
    adr  x8, _rd_fds
    movz x9, #0x18
    mul  x9, x7, x9
    ldr  x10, [x8, x9]       // base field
    cbnz x10, _fs_open_fd_next
    str  x6, [x8, x9]        // base = data ptr
    add  x10, x9, #8
    str  x5, [x8, x10]       // size
    add  x10, x9, #16
    str  xzr, [x8, x10]      // pos = 0
    mov  x0, x7
    b    _fs_open_done
_fs_open_fd_next:
    add  x7, x7, #1
    cmp  x7, #4
    b.lo _fs_open_fd
    b    _fs_open_fail
_fs_open_no:
    sub  x22, x22, #1
    b    _fs_open_next
_fs_open_fail:
    mov  x0, #-1
_fs_open_done:
    ldp  x23, x24, [sp], #16
    ldp  x21, x22, [sp], #16
    ldp  x19, x20, [sp], #16
    ldp  x29, x30, [sp], #16
    ret

// _fs_cmpname(name=x0, len=x1, candidate=x2) -> 0 if equal, nonzero otherwise
// MUST NOT clobber x3 (the caller _fs_open keeps name_len in x3 across the
// call and reuses it afterwards). Scratch: x5,x6,x7 only.
_fs_cmpname:
    mov  x6, #0
_fs_cmp_loop:
    cbz  x1, _fs_cmp_end
    ldrb w5, [x0, x6]
    ldrb w7, [x2, x6]
    cmp  w5, w7
    b.ne _fs_cmp_ne
    add  x6, x6, #1
    sub  x1, x1, #1
    b    _fs_cmp_loop
_fs_cmp_end:
    mov  x0, #0
    ret
_fs_cmp_ne:
    mov  x0, #1
    ret

// _fs_lseek(fd=x0, off=x1, whence=x2) -> new pos or -1
_fs_lseek:
    // FZ-SYS-003: fd must be a table index (0-3); fd >= 4 aliases kernel
    // .data (_rd_nfiles, _heap_cursor, ...) via the x0*24 stride.
    cmp  x0, #4
    b.hs _fs_lseek_bad
    adr  x3, _rd_fds
    movz x4, #0x18
    mul  x4, x0, x4
    add  x4, x3, x4          // x4 = fd entry base
    ldr  x5, [x4]            // base
    cbz  x5, _fs_lseek_bad
    ldr  x6, [x4, #8]        // size
    ldr  x7, [x4, #16]       // pos
    // whence: 0 = set, 1 = cur, 2 = end
    cbz  x2, _fs_lseek_set
    cmp  x2, #1
    b.eq _fs_lseek_cur
    // end
    add  x7, x6, x1
    b    _fs_lseek_store
_fs_lseek_set:
    mov  x7, x1
    b    _fs_lseek_store
_fs_lseek_cur:
    add  x7, x7, x1
_fs_lseek_store:
    cmp  x7, #0
    b.lt _fs_lseek_bad
    cmp  x7, x6
    b.gt _fs_lseek_bad
    str  x7, [x4, #16]
    mov  x0, x7
    ret
_fs_lseek_bad:
    mov  x0, #-1
    ret

// _fs_read(fd=x0, buf=x1, len=x2) -> bytes read or -1
_fs_read:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    // FZ-SYS-003: fd must be a table index (0-3).
    cmp  x0, #4
    b.hs _fs_read_bad
    adr  x3, _rd_fds
    movz x4, #0x18
    mul  x4, x0, x4
    add  x4, x3, x4          // x4 = fd entry base
    ldr  x5, [x4]            // base
    cbz  x5, _fs_read_bad
    ldr  x6, [x4, #8]        // size
    ldr  x7, [x4, #16]       // pos
    sub  x8, x6, x7          // remaining
    cmp  x2, x8
    csel x2, x2, x8, lo      // len = min(len, remaining)
    // FZ-SYS-001 (FZ-ISOL-001): validate [buf, buf+len) against the
    // CURRENT task's page tables. Every 2MB block covered must be a valid
    // EL0-writable Normal-memory block (AP=0b01, attr index != 0 = not a
    // device) in the current task's own address space. This rejects kernel
    // block 0, the page tables, device ranges, unmapped regions, and any
    // mapping the task does not own. The buffer must also fit inside the
    // boot-provided RAM (_ram_top) so a descriptor-mapped-but-unbacked
    // address cannot reach the copy loop and abort the kernel.
    // NOTE: a table descriptor's low 12 bits are the type/attr field — the
    // table base is bits [47:12] (mask 0x0000FFFFFFFFF000), NOT the TTBR
    // mask. Using the TTBR mask left bits [11:0] (incl. the 0b11 type) in
    // the "base" and read the L1/L2 tables misaligned (observed as garbage
    // descriptors and a rejected valid read).
    cbz  x2, _fs_read_done     // len 0: nothing to validate
    add  x14, x1, x2           // buf+len
    cmp  x14, x1
    b.lo _fs_read_bad          // unsigned wrap: buf+len overflowed
    adr  x13, _ram_top
    ldr  x13, [x13]
    cmp  x14, x13
    b.hi _fs_read_bad          // crosses the RAM-backed window
    sub  x14, x14, #1
    lsr  x13, x1, #21          // first 2MB block index
    lsr  x14, x14, #21         // last 2MB block index
    mrs  x9, ttbr0_el1
    movz x10, #0xffff
    movk x10, #0xffff, lsl #16
    movk x10, #0xffff, lsl #32
    and  x9, x9, x10           // x9 = L0 base (mask off ASID/CnP bits)
_fs_read_walk:
    // L0 index = block >> 18 (each L0 entry covers 512GB; 0 for all VAs in
    // the mapped 0..3GB window).
    lsr  x10, x13, #18
    and  x10, x10, #0x1FF
    ldr  x11, [x9, x10, lsl #3]   // L0 entry
    and  x11, x11, #3
    cmp  x11, #3
    b.ne _fs_read_bad              // not a table descriptor
    lsr  x10, x13, #18
    and  x10, x10, #0x1FF
    ldr  x11, [x9, x10, lsl #3]
    movz x12, #0xf000
    movk x12, #0xffff, lsl #16
    movk x12, #0xffff, lsl #32
    and  x11, x11, x12             // L1 base = descriptor bits [47:12]
    lsr  x10, x13, #9
    and  x10, x10, #0x1FF
    ldr  x12, [x11, x10, lsl #3]   // L1 entry
    and  x10, x12, #3
    cmp  x10, #3
    b.ne _fs_read_bad              // not a table descriptor
    lsr  x10, x13, #9
    and  x10, x10, #0x1FF
    ldr  x12, [x11, x10, lsl #3]
    movz x11, #0xf000
    movk x11, #0xffff, lsl #16
    movk x11, #0xffff, lsl #32
    and  x12, x12, x11             // L2 base = descriptor bits [47:12]
    and  x10, x13, #0x1FF
    ldr  x12, [x12, x10, lsl #3]   // L2 entry
    and  x10, x12, #3
    cmp  x10, #1
    b.ne _fs_read_bad              // not a 2MB block descriptor
    lsr  x10, x12, #6
    and  x10, x10, #3
    cmp  x10, #1
    b.ne _fs_read_bad              // AP != 0b01 (not EL0-writable)
    lsr  x10, x12, #2
    and  x10, x10, #7
    cbz  x10, _fs_read_bad         // device memory (attr index 0)
    add  x13, x13, #1
    cmp  x13, x14
    b.ls _fs_read_walk
    // copy len bytes from base+pos to buf
    mov  x9, #0
_fs_read_loop:
    cbz  x2, _fs_read_done
    ldrb w10, [x5, x7]
    strb w10, [x1, x9]
    add  x7, x7, #1
    add  x9, x9, #1
    sub  x2, x2, #1
    b    _fs_read_loop
_fs_read_done:
    str  x7, [x4, #16]       // update pos
    mov  x0, x9
    b    _fs_read_exit
_fs_read_bad:
    mov  x0, #-1
_fs_read_exit:
    ldp  x29, x30, [sp], #16
    ret

// _fs_close(fd=x0) -> 0, or -1 for fd >= 4 (FZ-SYS-003: fd=5 aliased
// _heap_cursor and close() zeroed it, hanging the next malloc).
_fs_close:
    cmp  x0, #4
    b.hs _fs_close_bad
    adr  x1, _rd_fds
    movz x2, #0x18
    mul  x2, x0, x2
    str  xzr, [x1, x2]       // clear base -> fd free
    mov  x0, #0
    ret
_fs_close_bad:
    mov  x0, #-1
    ret


//
// First-fit free-list over kernel-managed RAM. A free block is a node:
//   [size: 8 bytes][next: 8 bytes]   (16-byte header, block aligned to 16)
// Allocated blocks carry no header (the size is consumed at alloc time), so
// kfree must be called with the exact base returned by kalloc.
//
// Managed range: [_kalloc_start, _kalloc_end). The runtime bump _malloc owns
// [0x40200000, 0x40400000), so the kernel allocator starts after it.
// FZ-ABI-011: _kalloc_end = 0x40800000 (the task2 image base), so
// allocator-owned physical memory is STRUCTURALLY DISJOINT from the task
// image (block 4 at 0x40800000), the task stack (block 5, 0x40a00000..),
// and the self-host compiler heap (0x42000000..). An EL0 alloc() can never
// hand out the running task's own image/stack/heap memory.
// _kalloc_start = 0x40400000, _kalloc_end = 0x40800000.

_kalloc:
    // x0 = size; returns base (16-aligned) or 0 on failure.
    // A free block is [size][next] at its base. We hand out the block BASE
    // (so kfree rebuilds the node at the same address), and on split the
    // remainder starts at base + size.
    // FZ-ALLOC-001/002: every successful allocation records {base, size} in
    // the ownership table. A full table fails the allocation BEFORE the free
    // list is touched, so no untracked memory is ever handed out and no
    // restore path is needed.
    // clobbers x0-x4 + x15 (slot addr); caller keeps what it needs.
    add  x1, x0, #15
    and  x1, x1, #-16       // round size up to 16
    cbz  x1, _kalloc_fail   // zero/negative size: nothing to allocate
    // find a free ownership slot first (x15 = slot base address)
    adr  x15, _alloc_tab
_kalloc_slot_loop:
    ldr  x5, [x15]          // slot.base (0 = free slot)
    cbz  x5, _kalloc_slot_found
    add  x15, x15, #16
    adr  x5, _alloc_tab_end
    cmp  x15, x5
    b.lo _kalloc_slot_loop
    b    _kalloc_fail       // table full: fail (no untracked allocs)
_kalloc_slot_found:
    adr  x3, _kfree_head
    ldr  x2, [x3]           // head block
    cbz  x2, _kalloc_fail
_kalloc_scan:
    ldr  x4, [x2]           // block.size
    cmp  x4, x1
    b.lo _kalloc_next
    // fit: split if block.size >= size + 16 (need room for a new header)
    add  x5, x1, #16
    cmp  x4, x5
    b.lo _kalloc_take
    // split: hand out [block, block+size); new free block at block+size
    ldr  x6, [x2, #8]       // block.next
    add  x8, x2, x1         // new free block base = block + size
    sub  x9, x4, x1         // new block size
    str  x9, [x8]
    str  x6, [x8, #8]       // new.next = old.next
    str  x8, [x3]           // head = new block
    mov  x0, x2             // return the original block base
    b    _kalloc_record
_kalloc_take:
    // take whole block: head = block.next
    ldr  x6, [x2, #8]
    str  x6, [x3]
    mov  x0, x2
_kalloc_record:
    // FZ-ALLOC-001/002: record {base, rounded size} in the pre-reserved slot.
    str  x0, [x15]          // slot.base
    str  x1, [x15, #8]      // slot.size
    ret
_kalloc_fail:
    mov  x0, xzr
    ret
_kalloc_next:
    add  x3, x2, #8         // &block.next (so we can relink)
    ldr  x2, [x2, #8]
    cbnz x2, _kalloc_scan
    b    _kalloc_fail

_kfree:
    // x0 = base returned by kalloc, x1 = size. The allocator consumed the
    // header at alloc time, so we rebuild a [size][next] node at [x0] and
    // splice it into the free list in address order, coalescing neighbors.
    // FZ-SYS-002: base must be inside the managed range, 16-aligned, and
    // base+size must not overrun the range — otherwise the two header
    // stores below are a write-anywhere primitive (free(0x40010000) used
    // to corrupt the page tables; free(0) faulted and hung the kernel).
    movz x9, #0x0000
    movk x9, #0x4040, lsl #16   // _kalloc_start = 0x40400000
    cmp  x0, x9
    b.lo _kfree_bad
    movz x10, #0x0000
    movk x10, #0x4080, lsl #16  // _kalloc_end = 0x40800000 (task image base)
    cmp  x0, x10
    b.hs _kfree_bad
    and  x9, x0, #15
    cbnz x9, _kfree_bad         // base not 16-aligned
    cbz  x1, _kfree_bad         // size must be positive
    add  x2, x1, #15
    and  x2, x2, #-16           // size (rounded)
    cbz  x2, _kfree_bad         // size rounded to 0 (or negative)
    add  x9, x0, x2             // base + size
    cmp  x9, x10
    b.hi _kfree_bad             // would overrun the managed range
    // FZ-ALLOC-001/002: the freed base must be a LIVE allocation whose
    // recorded size matches. This rejects double frees (the slot was cleared
    // on the first free), mid-block frees (the base was never handed out),
    // foreign frees (base not in the table), and size-mismatched (huge)
    // frees — all of which used to corrupt the free list.
    adr  x11, _alloc_tab
_kfree_own:
    ldr  x12, [x11]         // slot.base
    cbz  x12, _kfree_own_next
    cmp  x12, x0
    b.eq _kfree_own_check
_kfree_own_next:
    add  x11, x11, #16
    adr  x12, _alloc_tab_end
    cmp  x11, x12
    b.lo _kfree_own
    b    _kfree_bad         // no live allocation matches -> reject
_kfree_own_check:
    ldr  x12, [x11, #8]     // slot.size
    cmp  x12, x2
    b.ne _kfree_bad         // size mismatch (huge/foreign) -> reject
    // match: clear the slot (the block is now free)
    str  xzr, [x11]
    str  xzr, [x11, #8]
    str  x2, [x0]           // freed.size
    // prevp = &_kfree_head (address of the link that points at cur)
    adr  x3, _kfree_head
    mov  x4, x3             // prevp (pointer to link)
    ldr  x5, [x3]           // cur = head
_kfree_walk:
    cbz  x5, _kfree_insert  // end of list
    cmp  x5, x0
    b.hi _kfree_insert      // cur > freed: insert before cur
    add  x4, x5, #8         // prevp = &cur.next
    ldr  x5, [x5, #8]       // cur = cur.next
    b    _kfree_walk
_kfree_insert:
    // *prevp = x0;  x0.next = cur
    str  x5, [x0, #8]
    str  x0, [x4]
_kfree_coalesce_after:
    // if x0 + size == x0.next, merge
    ldr  x6, [x0, #8]
    cbz  x6, _kfree_coalesce_before
    add  x7, x0, x2
    cmp  x7, x6
    b.ne _kfree_coalesce_before
    ldr  x8, [x6]           // successor.size
    add  x2, x2, x8
    add  x2, x2, #16
    str  x2, [x0]
    ldr  x8, [x6, #8]
    str  x8, [x0, #8]
_kfree_coalesce_before:
    // if prev + prev.size == x0, merge: walk the list for the predecessor
    adr  x3, _kfree_head
    ldr  x5, [x3]           // cur = head
    cbz  x5, _kfree_done
    mov  x4, x3             // prevp (address of link to cur)
_kfree_cb_walk:
    ldr  x8, [x5]           // cur.size
    add  x9, x5, x8         // cur end
    cmp  x9, x0
    b.eq _kfree_merge_prev
    add  x4, x5, #8
    ldr  x5, [x5, #8]
    cbnz x5, _kfree_cb_walk
    b    _kfree_done
_kfree_merge_prev:
    // cur.end == x0: cur absorbs x0. cur.size += 16 + x0.size;
    // cur.next = x0.next (x0's node is thereby unlinked — the predecessor's
    // next pointer now skips x0; x0's stale node is inert).
    ldr  x9, [x0]           // x0.size
    add  x8, x8, x9
    add  x8, x8, #16
    str  x8, [x5]
    ldr  x9, [x0, #8]
    str  x9, [x5, #8]
_kfree_done:
    mov  x0, xzr             // success
    ret
_kfree_bad:
    mov  x0, #-1             // rejected: nothing was written
    ret

// ---- table-build helpers (called from the boot MMU setup; placed here so
// the boot path never falls into them) ----
// _pt_fill_pages(x0=table base, x1=phys base, x2=count, x3=page flags):
//   writes count identity 4KB page descriptors. Clobbers x4,x5 only.
_pt_fill_pages:
    mov  x4, #0
_pt_fill_pages_loop:
    lsl  x5, x4, #12
    add  x5, x1, x5
    orr  x5, x5, x3
    str  x5, [x0, x4, lsl #3]
    add  x4, x4, #1
    cmp  x4, x2
    b.lo _pt_fill_pages_loop
    ret
// _pt_kpriv_fill(x0=L2M base): fills indices 2..3 with EL1-only block
//   descriptors (AP=0b00 + UXN) covering the kernel allocator range
//   [0x40400000,0x40800000) (FZ-ABI-011: bounded at the task image base so
//   allocator-owned and image-owned memory are structurally disjoint).
//   Clobbers x1,x2,x3,x4,x5.
_pt_kpriv_fill:
    movz x1, #0x0000
    movk x1, #0x4000, lsl #16       // phys base 0x40000000
    movz x2, #0x0705
    movk x2, #0x2000, lsl #48       // AP=0b00 + UXN
    mov  x3, #2
    mov  x4, #4                     // indices 2..3
_pt_kpriv_loop:
    lsl  x5, x3, #21
    add  x5, x1, x5
    orr  x5, x5, x2
    str  x5, [x0, x3, lsl #3]
    add  x3, x3, #1
    cmp  x3, x4
    b.lo _pt_kpriv_loop
    ret

// _pt_check_el0_rw(x0 = VA) -> x0: 0 = the byte is EL0-readable+writable
//   in the CURRENT task's tables, 1 = invalid (unmapped / not EL0-writable /
//   device / outside the RAM window). FZ-ABI-013: syscall pointer validation
//   at EL1 must never walk a caller-chosen address into a fault. Handles BOTH
//   block descriptors and L3 page descriptors (the stack-guard conversion
//   makes task2's image block an L3 table). Clobbers x1..x13.
_pt_check_el0_rw:
    adr  x1, _ram_top
    ldr  x1, [x1]
    cmp  x0, x1
    b.hs _pt_check_bad          // outside the RAM-backed window
    lsr  x2, x0, #21            // 2MB block index of the VA
    mrs  x9, ttbr0_el1
    movz x10, #0xffff
    movk x10, #0xffff, lsl #16
    movk x10, #0xffff, lsl #32
    and  x9, x9, x10            // L0 base (mask ASID/CnP bits)
    lsr  x10, x2, #18
    and  x10, x10, #0x1FF
    ldr  x11, [x9, x10, lsl #3]
    and  x12, x11, #3
    cmp  x12, #3
    b.ne _pt_check_bad          // L0 entry not a table
    lsr  x10, x2, #9
    and  x10, x10, #0x1FF
    movz x12, #0xf000
    movk x12, #0xffff, lsl #16
    movk x12, #0xffff, lsl #32
    and  x11, x11, x12          // L1 base
    ldr  x13, [x11, x10, lsl #3]
    and  x11, x13, #3
    cmp  x11, #3
    b.ne _pt_check_bad          // L1 entry not a table
    and  x13, x13, x12          // L2 base
    and  x10, x2, #0x1FF
    ldr  x11, [x13, x10, lsl #3]
    and  x10, x11, #3
    cmp  x10, #1
    b.eq _pt_check_block        // 2MB block descriptor
    cmp  x10, #3
    b.ne _pt_check_bad          // neither block nor table
    and  x11, x11, x12          // L3 base
    lsr  x10, x0, #12
    and  x10, x10, #0x1FF
    ldr  x11, [x11, x10, lsl #3]
    and  x10, x11, #3
    cmp  x10, #3
    b.ne _pt_check_bad          // page entry not valid
_pt_check_block:
    lsr  x10, x11, #6
    and  x10, x10, #3
    cmp  x10, #1
    b.ne _pt_check_bad          // AP != 0b01 (not EL0-writable)
    lsr  x10, x11, #2
    and  x10, x10, #7
    cbz  x10, _pt_check_bad     // device memory (attr index 0)
    mov  x0, xzr
    ret
_pt_check_bad:
    mov  x0, #1
    ret

// ---------------- data ----------------
// NOTE: this .data section is followed (in the boot image) by the runtime's
// code; the explicit .text re-entry below is REQUIRED so the assembler does
// not swallow the runtime's instructions into the data section.
    .section __DATA,__data
    .align 4
_current: .quad 0
_tcb0:
    .space 0x38             // 56 bytes (incl. stack_floor at 0x30)
_tcb1:
    .space 0x38
_tcb2:
    .space 0x38
// Fault-report strings (grep evidence for the isolation gate; no A/B
// letters so the gate can strip the demo chatter).
isolkill_msg: .asciz "ISOL-KILL EC="
isol_w_msg: .asciz " W="
isol_va_msg: .asciz " VA=0x"
// FZ-STACK-001: stack-overflow report (SP hex follows, then newline).
stackkill_msg: .asciz "STACK-KILL SP=0x"
kernfault_msg: .asciz "KERNEL-FAULT EC="
kernfault_far: .asciz " FAR=0x"
kernfault_elr: .asciz " ELR=0x"
_kfree_head: .quad 0        // head of the free list
// FZ-ALLOC-001/002: ownership table — every live allocation is recorded as
// {base, size} (16 bytes/entry) so kfree can reject double frees, mid-block
// frees, foreign frees, and size-mismatched (huge) frees. 256 entries is
// more than any kernel-allocator workload uses (the ORE runtime uses its own
// bump _malloc; the kernel allocator serves test tasks). If the table is
// full, kalloc FAILS rather than handing out untracked memory.
_alloc_tab:
    .space 4096             // 256 entries * 16 bytes
_alloc_tab_end:
// task2 entry: patched by boot_kernel_ore.sh to the ORE program address.
// The marker value 0x4F52455F5441534B ("ORE_TASK") lets the script find and
// patch this slot in the assembled kernel image.
_task_entry: .quad 0x4F52455F5441534B
// task2 user stack top: patched by boot_selfhost.sh (the compiler's
// recursion needs ~20MB; the default is the block-5 stack).
_task_stack_top: .quad 0x40a00000
// task2 user stack floor (FZ-STACK-001): the lowest legal SP_EL0. The guard
// page just below it is unmapped, and save_frame kills the task if SP goes
// under it. Default 0x40900000 (1MB stack); boot_selfhost.sh patches it to
// 0x40a00000 so the compiler keeps ~20MB between the image and the stack top.
_task_stack_floor: .quad 0x40900000
// task2 argc/argv: patched by boot_selfhost.sh by symbol address (from
// the kernel symbol dump). The argv array lives in the TASK image
// (EL0-readable); the fresh-task path passes both to the new task's x0/x1.
// Defaults keep the normal kernel boots working (argc=1, argv=0).
_task_argc: .quad 1
_task_argv_ptr: .quad 0
// _task_ab: 0 = suppress the demo tasks' putchar output (self-host boot).
_task_ab: .quad 1
// ramdisk fd table: 4 fds x 24 bytes = {base, size, pos}
_rd_fds:
    .space 0x60
_rd_nfiles: .quad 0
// The ramdisk payload is appended by the boot script (boot_kernel_ore.sh)
// as a label _ramdisk before the runtime; _rd_base resolves to it.
_rd_base: .quad _ramdisk
// Ramdisk blob size in bytes (FZ-FS-001: the open() walker bounds every
// read against this). Patched by the boot scripts (boot_kernel_ore.sh and
// boot_selfhost.sh both know the generated blob byte count). 0 = no ramdisk.
_rd_size: .quad 0
// RAM-backed window top: the boot scripts patch this to the QEMU
// RAM end (-m 256M -> 0x50000000, -m 3G -> 0xD0000000). The read() buffer
// walker requires buf+len <= _ram_top so descriptor-mapped-but-unbacked
// addresses cannot reach the copy loop.
_ram_top: .quad 0x50000000

    .text
