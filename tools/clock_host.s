# clock_host.s — hosted mechanism adapter for the ORE monotonic time policy.
#
# The ORE time policy (stdlib/clock.ore) is shared verbatim by hosted and
# freestanding binaries; only these leaves differ. Freestanding definitions
# live in stdlib/rt.ore over SVC 27/28.
#
# Contract (identical observable shape both worlds):
#   clock_raw_ticks(): raw monotonic ticks from mach_absolute_time(). The
#     source is infallible, nondecreasing, and does not advance while the
#     system is asleep (documented platform fact, the CLOCK_UPTIME_RAW
#     family). It is not a wall clock and is never adjusted.
#   clock_base_num()/clock_base_den(): the mach timebase as the rational
#     numer/denom such that nanoseconds = ticks * numer / denom (125/3 on
#     Apple silicon, a 24 MHz timebase). The timebase is fixed for the
#     boot. ORE owns the ticks -> nanoseconds conversion and its checked
#     arithmetic; these leaves expose only the native rational base.
    .text

    .globl _clock_raw_ticks
_clock_raw_ticks:
    b    _mach_absolute_time

    .globl _clock_base_num
_clock_base_num:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    sub  sp, sp, #16
    mov  x0, sp
    bl   _mach_timebase_info
    cbnz w0, Lnum_unavailable
    ldr  w0, [sp]                // numer (u32, zero-extended)
    b    Lnum_done
Lnum_unavailable:
    mov  x0, #0                  // invalid native base is Unavailable in ORE
Lnum_done:
    add  sp, sp, #16
    ldp  x29, x30, [sp], #16
    ret

    .globl _clock_base_den
_clock_base_den:
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    sub  sp, sp, #16
    mov  x0, sp
    bl   _mach_timebase_info
    cbnz w0, Lden_unavailable
    ldr  w0, [sp, #4]            // denom (u32, zero-extended)
    b    Lden_done
Lden_unavailable:
    mov  x0, #0
Lden_done:
    add  sp, sp, #16
    ldp  x29, x30, [sp], #16
    ret
