# FZ-STACK-001 gate task B: SP-FLOOR BACKSTOP CHECK.
#
# Jumps SP_EL0 below the stack floor directly (0x40808000 < 0x40a00000)
# without touching the guard page, then syscalls. save_frame's per-task
# floor check must kill the task with a STACK-KILL report (the guard page
# alone cannot catch this class: an SP that is already below the floor).
_ore_task:
    movz x19, #0xbbbb
    movz x20, #0x8000
    movk x20, #0x4080, lsl #16   // 0x40808000 < floor 0x40a00000
    mov  sp, x20
    movz x0, #66                 // 'B'
    movz x8, #1
    svc  #0
stk_b:
    b    stk_b
