#!/usr/bin/env python3
"""asm_diff.py — permanent differential gate for tools/ore_asm.py against the
host AArch64 assembler (`as -arch arm64`, Darwin). Compares FINAL instruction
bytes, not textual assembly.

FZ-ASM-008: every instruction form ORE claims to support
must emit the exact bytes the authoritative assembler emits, or reject
deterministically. The corpus covers X and W forms, many register numbers,
SP/ZR-sensitive forms, pre/post index, unsigned and unscaled offsets,
register-indexed forms with lsl/uxtw/sxtw/sxtx, branches, boundary immediates,
ADR/ADRP and system instructions.

Also verifies the FZ-ASM-010 regression (pre/post-index ldr/str with non-SP
bases must NOT alias SP) and the logical-immediate fields.

Negative corpus: forms that must be REJECTED by ore_asm.py. For most entries
the host `as` rejects too (both-reject); a few are ORE-only rejections where
`as` would silently emit wrong/truncated code — those are flagged and enforce
the "no silent truncation / no wrong bytes" rule.

Usage: python3 tests/asm_diff.py
Exit 0 = green, 1 = any mismatch/rejection failure.
"""
import os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ASM = os.path.join(ROOT, "tools", "ore_asm.py")

# --------------------------------------------------------------------------
# positive corpus: one instruction per line; labels allowed; branches use
# labels so both assemblers resolve identical word offsets. Literal branch
# operands (b N, in words) are ORE-specific and are range-tested in NEGATIVE.
# --------------------------------------------------------------------------
POSITIVE = [
    # mov family (X and W, many registers, hw selection, sp forms)
    "mov x0, x1", "mov w5, w7", "mov x17, x3", "mov x0, xzr", "mov w0, wzr",
    "mov x0, sp", "mov sp, x5", "mov x17, sp", "mov x0, #0", "mov w0, #0",
    "mov x0, #0xFFFF", "mov x0, #0x10000", "mov x0, #0x12340000", "mov x0, #0x100000000",
    "mov x0, #0xABCD000000000000", "mov w0, #0x8000", "mov w0, #0x12340000",
    "mov x0, #-1", "mov w0, #-1", "mov x0, #-65536", "mov x0, #-65537",
    "mov x5, #-0x100000000",     "movz x0, #0x1234, lsl #16", "movz w3, #5, lsl #16", "movz x17, #1, lsl #32",
    "movk x2, #0xABCD", "movk w5, #1, lsl #16", "movk x17, #0xFF, lsl #48",
    "movn x0, #1, lsl #32", "movn w7, #0", "movn x17, #0xFFFF",
    # add/sub immediate (shift bit, W/X, boundary values)
    "add x0, x1, #5", "add w0, w1, #5", "add x17, x3, #4095", "add x0, x1, #4096",
    "add x5, sp, #16", "sub sp, sp, #16", "add x0, sp, #0xFFF000", "sub sp, sp, #0xFFF000",
    "add w0, w1, #0xFFF", "sub w5, w3, #7", "add x17, x0, #0", "sub x17, x17, #2048",
    # add/sub register (sf, shifts, sp-context)
    "add x0, x1, x2", "add w0, w1, w2", "add x17, x5, x3", "add x0, x1, x2, lsl #4",
    "add x0, x1, x2, lsl #0", "add w0, w1, w2, asr #5", "add x17, x3, x5, lsr #31",
    "sub x0, x1, x2", "sub w0, w1, w2", "sub x0, x1, x2, asr #5", "sub sp, sp, x2",
    "add x0, sp, x1", "add sp, x0, x1", "add sp, x1, x2", "add sp, sp, x0",
    "add x0, x1, x2, lsr #63", "add w17, w5, w7, lsl #31",
    # cmp/cmn
    "cmp x0, #5", "cmp w0, #5", "cmp x0, #4096", "cmp w17, #0xFFF", "cmp x0, #-1",
    "cmp x0, x1", "cmp w0, w1", "cmp x17, x5", "cmp x0, x1, lsl #3", "cmp w5, w7, asr #1",
    "cmp sp, x1", "cmp sp, x0", "cmn x0, #5", "cmn w0, #5", "cmn x0, #-8", "cmn x0, x1",
    "cmn w0, w1", "cmn sp, x1", "cmn x0, x1, lsl #2",
    # logical register (sf, shifts incl ror)
    "and x0, x1, x2", "and w0, w1, w2", "and x17, x3, x5", "and x0, x1, x2, lsl #5",
    "and x0, x1, x2, lsr #3", "and x0, x1, x2, asr #7", "and x0, x1, x2, ror #2",
    "and w0, w1, w2, ror #31", "orr x0, x1, x2", "orr w0, w1, w2", "orr x0, xzr, x1",
    "orr w0, wzr, w1", "orr x0, x1, x2, lsl #0", "orr x17, x3, x5, ror #17",
    "eor x0, x1, x2", "eor w0, w1, w2", "eor x0, x1, x2, lsl #1", "eor w17, w5, w7, lsr #9",
    "mvn x0, x1", "mvn w0, w1", "mvn x17, x3", "tst x0, x1", "tst w0, w1",
    "tst x0, x1, asr #7", "tst w5, w7, lsl #3",
    # logical immediate (many masks incl ambiguous multi-encoding ones)
    "and x0, x1, #0xFF", "and x0, x1, #0x3", "and x0, x1, #0xFFFF", "and x0, x1, #0xFFFF0000",
    "and x0, x1, #0xFFFFFFFF", "and x0, x1, #0x100000000", "and x0, x1, #0xFF000000FF000000",
    "and x0, x1, #0xF0F0F0F0F0F0F0F0", "and x0, x1, #0x8000000000000000",
    "and x0, x1, #0xFFFFFFFF00000000", "and x0, x1, #0xFF000000000000FF",
    "and x0, x1, #0x5555555555555555", "and x0, x1, #0xFFFFFFFFFFFFFFF0",
    "and x0, x1, #0x3FFFFFFFFFFFFFF",     "and x0, x1, #0x00FF00FF00FF00FF", "and x0, x1, #0xFFFFFFFFFF000000",
    "and x0, x1, #0x1FFFFFFFFFFFFF", "and x0, x1, #0xFFFFFFFFFFFFFFFE",
    "and w0, w1, #0xFF", "and w0, w1, #0x80000000", "and w0, w1, #0x55555555",
    "and w0, w1, #0x0F0F0F0F", "and w0, w1, #0xFFFFFFFE", "and w0, w1, #0x7FFFFFFF",
    "and w0, w1, #0xFFFF0000", "orr x0, x1, #0xFFFF0000FFFF0000",
    "orr w0, w1, #0x80000000", "orr w0, w1, #0xF0F0F0F0", "eor x0, x1, #0xFFFF0000",
    "eor x0, x1, #0x8000000000000000", "eor w0, w1, #0xFF00FF00", "tst x0, #0xFF",
    "tst x0, #0x8000000000000000", "tst w0, #0x55555555",
    # multiply/divide/neg (W and X)
    "mul x0, x1, x2", "mul w0, w1, w2", "mul x17, x5, x3", "sdiv x0, x1, x2",
    "sdiv w0, w1, w2", "sdiv x17, x3, x5", "udiv x0, x1, x2", "udiv w5, w3, w7",
    "msub x0, x1, x2, x3", "msub w0, w1, w2, w3", "madd x17, x5, x3, x7",
    "madd w0, w1, w2, wzr", "neg x0, x1", "neg w0, w1", "neg x17, x3",
    # shifts (imm and variable, W/X)
    "lsl x0, x1, #5", "lsl w0, w1, #5", "lsl x0, x1, #0", "lsl w0, w1, #0",
    "lsl x0, x1, #63", "lsl w0, w1, #31", "lsl x17, x3, #1", "lsr x0, x1, #5",
    "lsr w0, w1, #5", "lsr x0, x1, #0", "lsr x0, x1, #63", "lsr w0, w1, #31",
    "asr x0, x1, #5", "asr w0, w1, #5", "asr x0, x1, #0", "asr x0, x1, #63",
    "asr w0, w1, #31", "lsl x0, x1, x2", "lsl w0, w1, w2", "lsr x0, x1, x2",
    "lsr w0, w1, w2", "asr x0, x1, x2", "asr w0, w1, w2", "lsl x17, x3, x5",
    # sxtw/uxtw
    "sxtw x0, w1", "sxtw x17, w5", "uxtw x0, w1", "uxtw x17, w3",
    # ldr/str unsigned, unscaled, pre/post, register-indexed, W/X, sp
    "ldr x0, [x1, #0]", "ldr x0, [x1, #16]", "ldr x0, [x1, #32760]", "ldr x0, [sp, #24]",
    "ldr w0, [x1, #4]", "ldr w5, [x17, #16380]", "ldr w0, [sp, #0]",
    "str x0, [x1, #8]", "str x17, [sp, #-8]", "str w0, [x1, #12]", "str w5, [sp, #4]",
    "ldr x0, [x1, #-8]", "ldr x0, [x1, #-1]", "ldr x0, [x1, #4]", "ldr w0, [x1, #2]",
    "ldr w0, [x1, #-4]", "str x0, [x1, #-8]", "str w0, [x1, #-1]", "ldr x0, [x1, #255]",
    "ldr x0, [x1, #-256]", "str x0, [sp, #-256]", "ldr x5, [x17, #-16]",
    "ldr x0, [x1], #8", "ldr x0, [x1], #-8", "ldr x0, [x1], #255", "str x0, [x1], #16",
    "str x17, [sp], #-16", "ldr x0, [x1, #8]!", "ldr x0, [x1, #-8]!", "ldr x5, [x17, #-256]!",
    "str x0, [x1, #-8]!", "str x17, [sp, #16]!", "ldr x0, [sp, #-8]!",
    "ldr x0, [x1, x2]", "ldr w0, [x1, x2]", "ldr x0, [x1, x2, lsl #3]",
    "ldr x0, [x1, x2, lsl #0]", "ldr w0, [x1, x2, lsl #2]", "ldr w0, [x1, x2, lsl #0]",
    "ldr x0, [x1, w2, uxtw #3]", "ldr x0, [x1, w2, uxtw #0]", "ldr w0, [x1, w2, uxtw #2]",
    "ldr x0, [x1, w2, sxtw #3]", "ldr x0, [x1, w2, sxtw #0]", "ldr x0, [x1, x2, sxtx #3]",
    "ldr x0, [x1, x2, sxtx #0]", "str x0, [x1, x2]", "str w0, [x1, x2]",
    "str x0, [x1, x2, lsl #3]", "str w0, [x1, x2, lsl #2]", "str x0, [x1, w2, uxtw #3]",
    "str w0, [x1, w2, uxtw #2]", "str x0, [x1, w2, sxtw #0]", "str x17, [sp, x5, lsl #3]",
    # byte loads/stores
    "ldrb w0, [x1, #0]", "ldrb w0, [x1, #4095]", "ldrb w5, [x17, #255]", "ldrb w0, [x1, #-1]",
    "ldrb w0, [x1, #-128]", "strb w0, [x1, #0]", "strb w0, [x1, #4095]", "strb w5, [sp, #-256]",
    "ldrb w0, [x1, x2]", "ldrb w0, [x1, w2, uxtw #0]", "ldrb w0, [x1, w2, sxtw #0]",
    "ldrb w0, [x1, x2, sxtx #0]", "strb w0, [x1, x2]", "strb w0, [x1, w2, uxtw #0]",
    "strb w0, [x1, x2, sxtx #0]", "strb w5, [x17, w3, sxtw #0]",
    # ldrsw
    "ldrsw x0, [x1, #4]", "ldrsw x0, [x1, #16380]", "ldrsw x0, [x1, #0]", "ldrsw x17, [x3, #-8]",
    "ldrsw x0, [x1, #-4]", "ldrsw x0, [x1, #2]", "ldrsw x0, [sp, #-256]",
    # pairs (X and W, off/pre/post, negative)
    "ldp x0, x1, [x2, #16]", "ldp x0, x1, [x2, #504]", "ldp x0, x1, [sp, #0]",
    "ldp x0, x1, [sp, #-16]", "ldp x17, x18, [x3, #-504]", "ldp x0, x1, [x2], #16",
    "ldp x0, x1, [sp], #-16", "ldp x0, x1, [x2, #16]!", "ldp x0, x1, [sp, #-16]!",
    "stp x0, x1, [x2, #16]", "stp x0, x1, [sp, #-16]!", "stp x29, x30, [sp, #-16]!",
    "stp x17, x18, [x3, #504]", "stp x0, x1, [x2], #16", "stp x0, x1, [sp], #-16",
    "ldp w0, w1, [x2, #16]", "ldp w0, w1, [x2], #16", "ldp w0, w1, [x2, #16]!",
    "ldp w0, w1, [x2, #-4]", "stp w0, w1, [x2, #16]", "stp w0, w1, [x2, #-8]!",
    "stp w5, w7, [x3, #252]", "stp w0, w1, [sp]", "ldp w17, w18, [x3, #-252]",
    # branches (labels resolve identically in both assemblers)
    "b Lb1", "Lb1: nop",
    "bl Lb2", "Lb2: ret",
    "b.eq Lb3", "Lb3: nop",
    "b.lt Lb4", "Lb4: nop",
    "b.al Lb5", "Lb5: nop",
    "cbz x0, Lb6", "Lb6: nop",
    "cbz w3, Lb7", "Lb7: nop",
    "cbnz x17, Lb8", "Lb8: nop",
    "cbnz w5, Lb9", "Lb9: nop",
    "b.ge Lb10", "Lb10: b Lb1",
    "cbz x5, Lb11", "Lb11: bl Lb2",
    "b.eq Lb12", "Lb12: b.eq Lb10",
    # cset/csel (W/X, conds)
    "cset x0, eq", "cset x0, ne", "cset w0, eq", "cset w5, gt", "cset x17, lt",
    "cset x0, ge", "cset w0, ls", "csel x0, x1, x2, eq", "csel w0, w1, w2, eq",
    "csel x17, x3, x5, lt", "csel w5, w3, w7, al", "csel x0, x1, x2, ne",
    "csel x0, x1, x2, vs",
    # system
    "nop", "ret", "br x1", "br x17", "svc #0", "svc #1", "svc #0xFFFF",
    "isb", "dsb sy", "dsb ish", "dsb ishst", "dsb nsh", "dmb sy", "dmb ish",
    "eret",
    # FZ-KERN-002: MSR SPSel immediate (0xD50041BF / 0xD50040BF vs `as`)
    "msr spsel, #1", "msr spsel, #0",
    # adr / adrp literals (page-aligned, ± pages; negative page via literal)
    "adr x0, Ladr", "Ladr: nop",
    "adr x17, Ladr2", "Ladr2: nop",
    "adrp x0, #0", "adrp x0, #4096", "adrp x0, #-4096", "adrp x0, #8192",
    "adrp x17, #-8192", "adrp x0, #0x3FF000", "adrp x5, #-0x3FF000",
    "adrp x0, #0x7FFFF000", "adrp x17, #-0x7FFFF000", "adrp x5, #0x1FFFF000",
    "adrp x0, #-0x1FFFF000", "adrp x5, #-0x100000000",
    # C1: xzr vs sp context (plain forms must NOT take the SP-context encoding)
    "add x0, xzr, x1", "add xzr, x0, x1", "cmp xzr, x1", "cmn xzr, x1",
    "sub x0, xzr, x1", "add xzr, xzr, xzr", "add x0, xzr, x1, lsl #4",
    "cmp x0, xzr", "cmn x0, xzr", "and x0, xzr, x1", "orr xzr, x0, x1",
    "add x0, x1, xzr", "sub x0, x1, xzr", "cmp x0, xzr, lsl #2",
    # C2/C3: shifted immediates and sp-context lsl shifts
    "add x0, x1, #2, lsl #12", "sub x0, x1, #2, lsl #12", "cmp x0, #2, lsl #12",
    "cmn x0, #2, lsl #12", "add sp, x1, #2, lsl #12", "cmp sp, #2, lsl #12",
    "add sp, x1, x2, lsl #4", "add sp, x1, x2, lsl #0", "add x0, sp, x1, lsl #4",
    "sub sp, x1, x2, lsl #3", "add sp, sp, x0, lsl #2", "cmp sp, x1, lsl #2",
    "cmn sp, x1, lsl #1", "sub sp, sp, x0, lsl #1",
    # literal branches are byte offsets (multiple of 4)
    "b 8", "b -8", "b 0x10", "bl 4", "b.eq 8", "cbz x0, 8", "cbz xzr, 8",
    "cbnz x0, -4", "b 1048576", "b.eq 1048572", "cbz x5, 1048572",
    # sp-context with immediate + shift via plain add imm
    "add x0, sp, #0x2000", "cmp sp, #4096",
    # T4.3a2: s-reg FP forms the backend emits (fmov s/w, w/s, s/s + s mem)
    "fmov s0, w1", "fmov s17, w16", "fmov w2, s3", "fmov w16, s16",
    "fmov s5, s7", "fmov s0, s0",
    "ldr s0, [sp]", "ldr s1, [sp, #4]", "str s2, [sp, #8]",
    "ldr s3, [x29, #16]", "str s4, [x29, #20]", "ldr s31, [sp, #16380]",
    "str s0, [x0]", "ldr s30, [x1, #0]",
    # T4.3a2: vector moves the backend emits (ld1/st1/movi/dup/ins/tbl/smov/umov)
    "ld1 {v0.16b}, [x0]", "st1 {v1.16b}, [x2]", "ld1 {v30.16b}, [x16]",
    "st1 {v30.16b}, [x17]",
    "movi v0.16b, #0", "movi v30.16b, #0",
    "dup v0.16b, w0", "dup v2.8h, w3", "dup v4.4s, w5", "dup v6.2d, x7",
    "dup v30.16b, w20",
    "dup v0.16b, v1.b[0]", "dup v0.16b, v1.b[15]",
    "dup v2.4s, v3.s[0]", "dup v2.4s, v3.s[3]",
    "dup v4.8h, v5.h[0]", "dup v4.8h, v5.h[7]",
    "dup v6.2d, v7.d[0]", "dup v6.2d, v7.d[1]",
    "ins v0.d[0], x1", "ins v0.d[1], x1",
    "ins v2.s[0], w3", "ins v2.s[3], w3",
    "ins v4.b[0], w5", "ins v4.b[15], w5",
    "ins v6.h[0], w7", "ins v6.h[7], w7",
    "tbl v0.16b, {v1.16b}, v2.16b",
    "tbl v22.16b, {v18.16b}, v30.16b",
    "smov x0, v1.b[0]", "smov x0, v1.b[15]",
    "smov x2, v3.h[0]", "smov x2, v3.h[7]",
    "smov x0, v1.s[0]", "smov x0, v1.s[3]",
    "umov w0, v1.b[0]", "umov w0, v1.b[15]",
    "umov w2, v3.h[0]", "umov w2, v3.h[7]",
    "umov w4, v5.s[0]", "umov w4, v5.s[3]",
    "umov x6, v7.d[0]", "umov x6, v7.d[1]",
    # T4.3a2: vector ALU the backend emits (int/FP arithmetic, compares, cvt)
    "add v0.16b, v1.16b, v2.16b", "add v0.8h, v1.8h, v2.8h",
    "add v0.4s, v1.4s, v2.4s", "add v0.2d, v1.2d, v2.2d",
    "sub v3.16b, v4.16b, v5.16b", "sub v3.2d, v4.2d, v5.2d",
    "sub v3.4s, v4.4s, v5.4s", "sub v3.8h, v4.8h, v5.8h",
    "mul v3.16b, v4.16b, v5.16b", "mul v3.8h, v4.8h, v5.8h",
    "mul v3.4s, v4.4s, v5.4s",
    "and v6.16b, v7.16b, v8.16b",
    "orr v6.16b, v7.16b, v8.16b",
    "eor v6.16b, v7.16b, v8.16b",
    "cmeq v0.16b, v1.16b, v2.16b", "cmeq v0.4s, v1.4s, v2.4s",
    "cmeq v0.8h, v1.8h, v2.8h", "cmeq v0.2d, v1.2d, v2.2d",
    "cmgt v0.16b, v1.16b, v2.16b", "cmgt v0.4s, v1.4s, v2.4s",
    "cmgt v0.8h, v1.8h, v2.8h", "cmgt v0.2d, v1.2d, v2.2d",
    "cmge v0.16b, v1.16b, v2.16b", "cmge v0.4s, v1.4s, v2.4s",
    "cmge v0.8h, v1.8h, v2.8h", "cmge v0.2d, v1.2d, v2.2d",
    "cmhi v0.16b, v1.16b, v2.16b", "cmhi v0.4s, v1.4s, v2.4s",
    "cmhi v0.8h, v1.8h, v2.8h", "cmhi v0.2d, v1.2d, v2.2d",
    "cmhs v0.16b, v1.16b, v2.16b", "cmhs v0.4s, v1.4s, v2.4s",
    "cmhs v0.8h, v1.8h, v2.8h", "cmhs v0.2d, v1.2d, v2.2d",
    "fcmeq v0.4s, v1.4s, v2.4s", "fcmeq v0.2d, v1.2d, v2.2d",
    "fcmgt v0.4s, v1.4s, v2.4s", "fcmgt v0.2d, v1.2d, v2.2d",
    "fcmge v0.4s, v1.4s, v2.4s", "fcmge v0.2d, v1.2d, v2.2d",
    "fadd v0.4s, v1.4s, v2.4s", "fadd v0.2d, v1.2d, v2.2d",
    "fsub v3.4s, v4.4s, v5.4s", "fmul v3.4s, v4.4s, v5.4s",
    "fdiv v3.4s, v4.4s, v5.4s", "fdiv v3.2d, v4.2d, v5.2d",
    "scvtf v0.4s, v1.4s", "scvtf v0.2d, v1.2d",
    "ucvtf v0.4s, v1.4s", "ucvtf v0.2d, v1.2d",
    "fcvtzs v3.4s, v4.4s", "fcvtzs v3.2d, v4.2d",
    "fcvtzu v3.4s, v4.4s", "fcvtzu v3.2d, v4.2d",
    # T4.3a2: vector shifts the backend emits (imm boundaries + reg forms)
    "shl v0.16b, v1.16b, #1", "shl v0.16b, v1.16b, #7",
    "shl v0.8h, v1.8h, #15", "shl v0.4s, v1.4s, #31",
    "shl v0.2d, v1.2d, #63",
    "sshr v2.16b, v3.16b, #1", "sshr v2.8h, v3.8h, #2",
    "sshr v2.4s, v3.4s, #1", "sshr v2.2d, v3.2d, #1",
    "ushr v4.16b, v5.16b, #1", "ushr v4.4s, v5.4s, #31",
    "ushr v4.8h, v5.8h, #1", "ushr v4.2d, v5.2d, #1",
    "sshl v0.16b, v1.16b, v2.16b", "sshl v0.8h, v1.8h, v2.8h",
    "sshl v0.4s, v1.4s, v2.4s", "sshl v0.2d, v1.2d, v2.2d",
    "ushl v0.16b, v1.16b, v2.16b", "ushl v0.8h, v1.8h, v2.8h",
    "ushl v0.4s, v1.4s, v2.4s", "ushl v0.2d, v1.2d, v2.2d",
    "urshl v0.16b, v1.16b, v2.16b", "urshl v0.8h, v1.8h, v2.8h",
    "urshl v0.4s, v1.4s, v2.4s", "urshl v0.2d, v1.2d, v2.2d",
    "srshl v0.16b, v1.16b, v2.16b", "srshl v0.8h, v1.8h, v2.8h",
    "srshl v0.4s, v1.4s, v2.4s", "srshl v0.2d, v1.2d, v2.2d",
]

# --------------------------------------------------------------------------
# negative corpus: (line, ore_only). ore_only=True means `as` may accept the
# form (possibly with silently wrong semantics); ORE must still reject with a
# deterministic error and nonzero exit.
# --------------------------------------------------------------------------
NEGATIVE = [
    # silent truncation sites (FZ-ASM-005 class)
    ("mov x0, #0x12345678", False),        # as rejects too (not 16-bit encodable)
    ("mov w0, #0x100000000", True),        # as silently truncates to #0
    ("movz x0, #0x10000", False),
    ("movz w0, #1, lsl #32", False),
    ("movk x0, #0x12345", False),
    ("movn x0, #0x10000", False),
    ("mov sp, #16", True),                 # as rejects literal mov sp
    ("mov sp, xzr", False),
    ("mov w0, sp", False),
    ("mov x0, wzr", False),
    ("mov w0, x1", False),
    ("mov x0, w1", False),
    ("add w0, x1, w2", False),
    ("add x0, x1, w2", False),
    ("add w0, w1, x2", False),
    ("add w0, sp, w1", False),
    ("add x0, x1, sp", False),
    ("add x0, x1, #4097", False),
    ("add x0, x1, #0x1000000", False),
    ("add w0, w1, #0x1000000", False),
    ("cmp x0, #4097", False),
    ("cmp w0, #0x1000000", False),
    ("cmp x1, sp", False),
    ("cmp sp, sp", False),
    ("cmp w0, x1", False),
    ("cmn w0, x1", False),
    ("and x0, x1, #0x5", False),           # 101 not a bitmask immediate
    ("and w0, w1, #0x100000001", True),    # as masks to 32 bits
    ("and x0, x1, #0", False),             # all-zeros not encodable
    ("and x0, x1, #-1", False),            # all-ones not encodable
    ("orr w0, w1, #0x123456789", True),
    ("tst x0, #0x0", False),
    ("ldr x0, [x1, #-257]", False),
    ("ldr x0, [x1, #32768]", False),
    ("ldr x0, [x1, #32759]", False),
    ("ldr w0, [x1, #32765]", False),
    ("ldr x0, [x1], #256", False),
    ("ldr x0, [x1, #-257]!", False),
    ("str x0, [x1, #-259]", False),
    ("ldrsw x0, [x1, #16384]", False),
    ("ldrb w0, [x1, #4096]", False),
    ("ldrb w0, [x1, #-257]", False),
    ("stp x0, x1, [x2, #512]", False),
    ("stp x0, x1, [x2, #-520]!", False),
    ("stp x0, x1, [x2, #-4]", False),
    ("stp w0, w1, [x2, #-6]", False),
    ("ldp x0, x1, [x2, #7]", False),
    ("stp w0, x1, [x2]", False),
    ("ldp x0, w1, [x2]", False),
    # width-substitution / wrong-form rejections (FZ-ASM-001/003 class)
    ("ldr w0, [x1], #8", True),           # W pre/post rejected by ORE (as OK) -> ore_only
    ("ldr w0, [x1, #8]!", True),
    ("str w0, [x1], #8", True),
    ("ldrsw w0, [x1, #4]", False),
    ("ldrs w0, [x1, #4]", False),
    ("strs x0, [x1, #4]", False),
    ("ldrb x0, [x1, #0]", False),
    ("strb x0, [x1, #0]", False),
    # T4.3a2: s-reg FP rejections mirror the d-reg closed surface
    ("fmov s0, x1", False),
    ("fmov w0, d1", False),
    ("fmov d0, w1", False),
    ("fmov x0, s1", False),
    ("fmov s32, w0", False),
    ("fmov s0, w31", True),            # as reads wzr; ORE closed at w30
    ("fmov s0, s32", False),
    ("ldr s0, [sp, #16384]", False),
    ("str s0, [sp, #-4]", True),         # as takes STUR; ORE scaled-only
    ("str s0, [x0, #1]", True),          # as takes LDUR; ORE scaled-only
    ("ldr s0, [x1], #4", True),          # as post-index; ORE plain-only
    ("str s0, [x1, #4]!", True),         # as pre-index; ORE plain-only
    ("ldr s0, [x1, x2]", True),          # as reg-indexed; ORE plain-only
    # T4.3a2: vector-move rejections (closed emitted surface)
    ("ld1 {v0.16b}, [x0, #16]", False),
    ("ld1 {v0.8h}, [x0]", True),          # valid ARM arrangement; ORE .16b-only
    ("st1 {v0.16b}, [sp]", True),        # as allows SP base; ORE X-only
    ("movi v0.16b, #1", True),           # as encodes cmode imm; ORE #0-only
    ("movi v0.8h, #0", True),              # valid ARM arrangement; ORE .16b-only
    ("dup v0.16b, x0", False),
    ("dup v0.2d, w0", False),
    ("dup v0.16b, v1.s[0]", False),
    ("dup v0.16b, v1.b[16]", False),
    ("ins v0.d[0], w1", False),
    ("ins v0.d[2], x1", False),
    ("ins v0.s[0], x1", False),
    ("smov w0, v1.b[0]", True),          # valid ARM; backend never emits it
    ("smov x0, v1.d[0]", False),
    ("umov x0, v1.b[0]", False),
    ("umov w0, v1.d[0]", False),
    ("umov w0, v1.s[4]", False),
    ("tbl v0.16b, {v1.16b, v2.16b}, v3.16b", True),  # valid 2-table ARM; ORE single-only
    ("tbl v0.8h, {v1.16b}, v2.16b", False),
    # T4.3a2: vector-ALU rejections (closed emitted surface)
    ("add v0.8h, v1.8h, v2.4s", False),
    ("mul v0.2d, v1.2d, v2.2d", False),
    ("and v0.4s, v1.4s, v2.4s", True),   # valid ARM; backend emits .16b only
    ("orr v0.4s, v1.4s, v2.4s", True),   # valid ARM; backend emits .16b only
    ("eor v0.4s, v1.4s, v2.4s", True),   # valid ARM; backend emits .16b only
    ("fadd v0.8h, v1.8h, v2.8h", True),  # valid FP16 ARM; backend emits .4s/.2d only
    ("fdiv v0.4s, v1.4s, v2.2d", False),
    ("fcvtzs v0.8h, v1.8h", True),       # valid FP16 ARM; backend emits .4s/.2d only
    ("scvtf v0.16b, v1.16b", False),
    ("shl v0.16b, v1.16b, #8", False),
    ("shl v0.16b, v1.16b, #-1", False),
    ("shl v0.4s, v1.16b, v2.4s", False),
    ("sshr v0.16b, v1.16b, #0", False),
    ("sshr v0.16b, v1.16b, #9", False),
    ("ldrb w0, [x1, #-4]!", True),         # byte pre/post unsupported by ORE
    ("sxtw w0, w1", False),
    ("sxtw x0, x1", True),
    ("uxtw w0, w1", False),
    ("uxtw x0, x1", True),
    ("adrp w0, #4096", False),
    ("adr w0, #0", False),
    ("br w1", False),
    ("msr ttbr0_el1, w0", False),
    ("mrs w0, tcr_el1", False),
    # register-indexed option/width mismatches (FZ-ASM-004 class)
    ("ldr x0, [x1, w2]", False),
    ("str x0, [x1, w2]", False),
    ("ldr x0, [x1, x2, uxtw #3]", False),
    ("ldr x0, [x1, w2, lsl #3]", False),
    ("ldr x0, [x1, x2, sxtw #3]", False),
    ("ldr x0, [x1, w2, sxtx #3]", False),
    ("ldr x0, [x1, x2, lsl #4]", False),
    ("ldr w0, [x1, x2, lsl #3]", False),
    ("ldr x0, [x1, x2, lsl #1]", False),
    ("ldr x0, [x1, x2, asr #3]", False),
    ("ldr x0, [x1, x2, lsr #2]", False),
    ("ldr x0, [x1, w2, uxtw #1]", False),
    ("ldr x0, [x1, w2, uxtw #2]", False),
    ("ldrb w0, [x1, x2, lsl #1]", False),
    ("ldrb w0, [x1, x2, uxtw #0]", False),
    ("ldrb w0, [x1, w2, lsl #0]", False),
    ("str x0, [x1, x2, lsr #3]", False),
    # shift range
    ("lsl x0, x1, #64", False),
    ("lsl w0, w1, #32", False),
    ("lsr x0, x1, #64", False),
    ("lsr w0, w1, #32", False),
    ("asr x0, x1, #64", False),
    ("asr w0, w1, #32", False),
    ("lsl x0, x1, #-1", True),
    ("add x0, x1, x2, lsl #64", False),
    ("add x0, x1, x2, ror #2", False),     # ror invalid for add-family
    ("and x0, x1, x2, ror #64", False),
    ("add x0, x1, w2, uxtw #3", True),    # extended-register unsupported by ORE
    # branch ranges (literal targets are BYTE offsets, multiple of 4)
    ("b 134217732", True),
    ("b -134217732", True),
    ("b.eq 1048580", True),
    ("cbz x0, 1048580", True),
    ("cbnz x0, -1048580", True),
    ("b.eq 3", False),
    ("cbz x0, 2", False),
    # C1: xzr must not take the sp-context encoding; sp must not appear in
    # xzr-context ops
    ("add w0, sp, w1", False),
    ("sub w0, sp, w1", False),
    ("csel x0, sp, x1, eq", False),
    ("csel x0, x1, sp, eq", False),
    ("cset sp, eq", False),
    ("cbz sp, 8", False),
    ("cbnz sp, 8", False),
    ("br sp", False),
    ("adrp sp, #4096", False),
    ("adr sp, 0", False),
    ("orr x0, sp, x1", False),
    ("and sp, x1, x2", False),
    ("mvn sp, x0", False),
    ("neg sp, x0", False),
    ("lsl x0, x1, sp", False),
    ("sdiv x0, x1, sp", False),
    ("mul sp, x1, x2", False),
    ("madd x0, x1, x2, sp", False),
    ("ldr sp, [x1, #8]", False),
    ("str sp, [x1, #8]", False),
    ("stp sp, x1, [x2]", False),
    ("ldp x0, sp, [x2]", False),
    ("add sp, xzr, x1", False),
    ("add xzr, sp, x1", False),
    # C2: shifted-immediate syntax errors
    ("add x0, x1, #2, lsl #6", False),
    ("add x0, x1, #2, asr #12", False),
    ("cmp x0, #2, lsl #4", False),
    # C3: sp-context shift rules
    ("add sp, x1, x2, lsl #5", False),
    ("add sp, x1, x2, lsl #63", False),
    ("add sp, x1, x2, asr #3", False),
    ("add sp, x1, x2, lsr #2", False),
    ("add sp, x1, x2, ror #2", False),
    ("cmp sp, x1, asr #3", False),
    ("cmp sp, x1, lsl #63", False),
    # C4: W pair offset range
    ("stp w0, w1, [x1, #-512]", False),
    ("stp w0, w1, [x1, #256]", False),
    ("ldp w0, w1, [x2, #-260]", False),
    ("stp w0, w1, [x2, #504]", False),
    # C6: trailing operand rejection
    ("add x0, x1, #2, junk", False),
    ("and x0, x1, #0xFF, lsl #8", False),
    ("orr x0, x1, #1, ror #2", False),
    ("ldr x0, [x1], #8, lsl #2", False),
    ("ldr x0, [x1, #8]!, #4", False),
    ("str x0, [x1], #8, junk", False),
    ("movz x0, #5, lsl #16, junk", False),
    ("add x0, x1, x2, lsl #2, junk", False),
    ("csel x0, x1, x2, eq, ne", False),
    ("msr vbar_el1, x0, x1", False),
    ("dsb sy, x0", False),
    ("isb x0", False),
    # C7: wrong shift mnemonics
    ("movz x0, #5, asr #16", False),
    ("movz x0, #5, ror #16", False),
    ("movk x0, #5, ror #32", False),
    ("movn w0, #5, asr #16", False),
    ("lsl x0, x1, lsl #3", False),
    ("lsr x0, x1, lsl #4", False),
    ("asr w0, w1, ror #2", False),
    # C8: W shift amounts beyond 31
    ("add w0, w1, w2, lsl #32", False),
    ("sub w0, w1, w2, lsl #32", False),
    ("cmp w0, w1, lsl #32", False),
    ("and w0, w1, w2, lsl #32", False),
    ("orr w0, w1, w2, ror #32", False),
    # C10: writeback aliasing + implicit pre-index
    ("ldr x0, [x0], #8", False),
    ("str x0, [x0], #8", False),
    ("ldr x0, [x1]!", False),
    ("stp x0, x1, [x0]!", False),
    ("stp x0, x0, [x0]!", False),
    ("ldp x0, x1, [x0]!", False),
    ("ldp x1, x0, [x0, #16]!", False),
    ("ldp x0, x0, [sp, #16]", False),
    # documented unsupported: register-indexed ldrsw (as accepts; ORE rejects)
    ("ldrsw x0, [x1, x2]", True),
    # W1: clean rejections
    ("mrs x0, nosuchreg", False),
    ("msr nosuchreg, x0", False),
    ("dsb foo", False),
    # misc
    ("svc #0x10000", False),
    ("daifset #16", True),
    ("msr daifset, #16", True),
    ("msr spsel, #2", True),   # FZ-KERN-002: SPSel accepts only 0/1
    ("cset x0, al", False),
    ("cset w0, nv", False),
    ("adrp x0, #4095", False),
    ("adrp x0, #0x100000000", False),
    ("tlbi vmalle1s", False),
    ("add x0, x1, x2, ror #1", False),
]


def run_as(text):
    """Assemble with the host `as`, return the list of __text words or None."""
    with tempfile.NamedTemporaryFile(suffix=".s", delete=False) as f:
        f.write(b".text\n" + text.encode())
        path = f.name
    try:
        out = path + ".o"
        r = subprocess.run(["as", "-arch", "arm64", "-o", out, path],
                           capture_output=True, text=True)
        if r.returncode != 0:
            return None
        o = subprocess.run(["otool", "-s", "__TEXT", "__text", out],
                           capture_output=True, text=True)
        words = []
        for ln in o.stdout.splitlines()[2:]:
            f = ln.split()
            if len(f) < 2:
                continue
            words += [w for w in f[1:] if len(w) == 8]
        return words
    finally:
        for p in (path, out):
            try:
                os.unlink(p)
            except OSError:
                pass


def run_ore(text, base=0x40000000):
    """Assemble with ore_asm.py, return the list of text words or None."""
    with tempfile.NamedTemporaryFile(suffix=".s", delete=False) as f:
        f.write(text.encode())
        path = f.name
    try:
        out = path + ".bin"
        r = subprocess.run([sys.executable, ASM, path, out, hex(base)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            return None
        data = open(out, "rb").read()
        words = ["%08x" % int.from_bytes(data[i:i + 4], "little")
                 for i in range(0, len(data), 4)]
        return words
    finally:
        for p in (path, path + ".bin"):
            try:
                os.unlink(p)
            except OSError:
                pass


def main():
    fails = []

    # --- positive differential ---
    text = "\n".join(POSITIVE)
    as_words = run_as(text)
    if as_words is None:
        print("ASM-DIFF-FAIL: host `as` rejected the positive corpus (bug in corpus)")
        return 1
    ore_words = run_ore(text)
    if ore_words is None:
        print("ASM-DIFF-FAIL: ore_asm.py rejected the positive corpus:")
        return 1
    # the corpus's .data section is not part of either __text word list, but
    # ore_asm emits .quad data after text; compare only the text words.
    # We know as_words length == number of instructions; ore may have extra
    # trailing data words after text; compare the first len(as_words).
    if len(ore_words) < len(as_words):
        print("ASM-DIFF-FAIL: ore emitted %d words, as emitted %d"
              % (len(ore_words), len(as_words)))
        return 1
    nbad = 0
    for i, (a, b) in enumerate(zip(as_words, ore_words)):
        if a != b:
            nbad += 1
            if nbad <= 20:
                print("  @%d ore=%s as=%s  (%s)" % (i, b, a, POSITIVE[i]))
    if nbad:
        print("ASM-DIFF-FAIL: %d/%d instruction words differ from `as`"
              % (nbad, len(as_words)))
        return 1
    print("asm differential: %d/%d instruction words identical to `as`"
          % (len(as_words), len(as_words)))

    # --- logical-immediate decode round-trip (multi-encoding masks) ---
    import importlib.util
    spec = importlib.util.spec_from_file_location("ore_asm", ASM)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    for mask in [0xFFFF0000, 0xFFFFFFFF00000000, 0xFF000000000000FF,
                 0x00FF00FF00FF00FF, 0xFFFFFFFFFF000000, 0x3FFFFFFFFFFFFFF,
                 0xFF000000FF000000, 0xFFFF0000FFFF0000]:
        f = mod.bitmask_field(mask, 1)
        if f is None:
            fails.append("logical imm 0x%x not encodable" % mask)
            continue
        n = (f >> 22) & 1
        immr = (f >> 16) & 0x3F
        imms = (f >> 10) & 0x3F
        v = mod._decode_bitmask(n, imms, immr)
        if v != mask:
            fails.append("logical imm 0x%x decoded back to 0x%x" % (mask, v))

    # --- @PAGE / @PAGEOFF semantic check (Mach-O `as` emits relocation
    # placeholders for these, so bytes can't be compared; verify the emitted
    # fields decode to the exact page delta and page offset instead) ---
    page_src = "adrp x3, _sym@PAGE\nadd x4, x3, _sym@PAGEOFF\n.data\n_sym: .quad 0\n"
    with tempfile.NamedTemporaryFile(suffix=".s", delete=False) as f:
        f.write(page_src.encode())
        ppath = f.name
    try:
        r = subprocess.run([sys.executable, ASM, ppath, ppath + ".bin", "0x40000000", "--symbols"],
                           capture_output=True, text=True)
        if r.returncode != 0:
            fails.append("@PAGE semantic: ore rejected the program")
        else:
            bin = open(ppath + ".bin", "rb").read()
            adrp_w = int.from_bytes(bin[0:4], "little")
            add_w = int.from_bytes(bin[4:8], "little")
            sym_addr = 0x40000000 + (len(bin) - 8)
            lo = (adrp_w >> 29) & 3
            hi = (adrp_w >> 5) & 0x7FFFF
            page = (hi << 2) | lo
            if page >= (1 << 20):
                page -= 1 << 21
            pc_page = 0x40000000 >> 12
            if page != (sym_addr >> 12) - pc_page:
                fails.append("@PAGE semantic: adrp page delta %d != %d" % (page, (sym_addr >> 12) - pc_page))
            if ((add_w >> 10) & 0xFFF) != (sym_addr & 0xFFF):
                fails.append("@PAGEOFF semantic: add offset %d != %d" % ((add_w >> 10) & 0xFFF, sym_addr & 0xFFF))
    finally:
        try:
            os.unlink(ppath)
        except OSError:
            pass

    # --- negative corpus: ore must reject; as must reject unless ore_only ---
    as_ok_but_ore_failed = 0
    for line, ore_only in NEGATIVE:
        ore_words = run_ore(line + "\n")
        if ore_words is not None:
            fails.append("ore ACCEPTED (must reject): %s" % line)
            continue
        if ore_only:
            continue
        as_words = run_as(line)
        if as_words is not None:
            fails.append("both must reject, but `as` accepted: %s" % line)
            as_ok_but_ore_failed += 1
    if as_ok_but_ore_failed:
        fails.append("%d negative cases accepted by `as` but rejected by ORE"
                     % as_ok_but_ore_failed)
    print("negative: %d cases rejected deterministically"
          % len(NEGATIVE))

    if fails:
        print("ASM-DIFF-FAIL:")
        for f in fails[:20]:
            print("  " + f)
        print("... (%d total)" % len(fails))
        return 1
    print("ASM-DIFF-OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
