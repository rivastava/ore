# FZ-STACK-001 gate task C: DEEP-BUT-VALID stack use (positive control).
#
# Uses ~3KB of the 4KB legal stack (top 0x40901000, floor 0x40900000),
# then reports "OK" and spins. Must run without any kill report.
_ore_task:
    movz x19, #0x1234
    movz x20, #128                // 128 * 24 bytes = 3072 bytes
stk_fill:
    stp  x19, x19, [sp, #-24]!
    sub  x20, x20, #1
    cbnz x20, stk_fill
    movz x0, #79                  // 'O'
    movz x8, #1
    svc  #0
    movz x0, #75                  // 'K'
    movz x8, #1
    svc  #0
stk_c:
    b    stk_c
