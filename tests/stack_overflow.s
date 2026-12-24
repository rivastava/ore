# FZ-STACK-001 gate task A: DELIBERATE stack overflow.
#
# The machine description (machine-demo.conf) gives task2 the 2 MiB stack
# [0x40a00000, 0x40c00000) and leaves the page just below the floor
# ([0x409ff000, 0x40a00000)) UNMAPPED in the generated L3G_2 table. This
# loop pushes 16 bytes per iteration until it walks SP down through the
# whole stack into the unmapped guard page and faults (EL0 data abort) ->
# ISOL-KILL report + task termination. The system must keep running (the
# ABAB demo chatter continues after the kill).
_ore_task:
    movz x19, #0xaaaa
stk_over:
    stp  x19, x19, [sp, #-16]!
    b    stk_over
