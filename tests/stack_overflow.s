# FZ-STACK-001 gate task A: DELIBERATE stack overflow.
#
# The kernel patches this task's stack top to 0x40901000 (4KB above the
# default stack floor 0x40900000) and leaves the 4KB page just below the
# floor ([0x408ff000, 0x40900000)) UNMAPPED. This loop pushes 16 bytes per
# iteration; push #257 writes into the unmapped guard page and faults (EL0
# data abort) -> ISOL-KILL report + task termination. The system must keep
# running (the ABAB demo chatter continues after the kill).
_ore_task:
    movz x19, #0xaaaa
stk_over:
    stp  x19, x19, [sp, #-16]!
    b    stk_over
