#!/usr/bin/env python3
"""ore_asm.py — minimal two-pass AArch64 assembler for the instruction subset
the ORE register backend emits. Produces a raw freestanding image that boots
under QEMU virt. Reference implementation in Python (the ORE port is
stdlib/asm.ore); validation: assemble the reg-backend output of an ORE program
and boot the image under QEMU, plus tests/asm_diff.py differential vs `as`.

Usage: ore_asm.py <in.s> <out.bin> [base_addr]
  base_addr defaults to 0x40000000 (QEMU virt RAM).
"""
import sys, re, struct

# ---- encoders (all sf/width aware; every constrained immediate validated) ----
def _chk16(v, op):
    if not (0 <= v <= 0xFFFF):
        raise ValueError("%s imm16 out of range [0, 0xFFFF]: %d" % (op, v))
def _chkhw(hw, sf, op):
    mx = 3 if sf else 1
    if not (0 <= hw <= mx):
        raise ValueError("%s hw shift out of range [0, %d]: %d" % (op, mx, hw))
def movz(sf, hw, imm16, rd):
    _chk16(imm16, "movz"); _chkhw(hw, sf, "movz")
    return (0xD2800000 if sf else 0x52800000) | ((hw & 3) << 21) | (imm16 << 5) | (rd & 0x1F)
def movk(sf, hw, imm16, rd):
    _chk16(imm16, "movk"); _chkhw(hw, sf, "movk")
    return (0xF2800000 if sf else 0x72800000) | ((hw & 3) << 21) | (imm16 << 5) | (rd & 0x1F)
def movn(sf, hw, imm16, rd):
    _chk16(imm16, "movn"); _chkhw(hw, sf, "movn")
    return (0x92800000 if sf else 0x12800000) | ((hw & 3) << 21) | (imm16 << 5) | (rd & 0x1F)
def add_imm(sf, rn, rd, imm12):
    if not (0 <= imm12 <= 0xFFF):
        raise ValueError("add imm12 out of range [0, 0xFFF]: %d" % imm12)
    return (0x91000000 if sf else 0x11000000) | (imm12 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def sub_imm(sf, rn, rd, imm12):
    if not (0 <= imm12 <= 0xFFF):
        raise ValueError("sub imm12 out of range [0, 0xFFF]: %d" % imm12)
    return (0xD1000000 if sf else 0x51000000) | (imm12 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def add_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0x8B000000 if sf else 0x0B000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def sub_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0xCB000000 if sf else 0x4B000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def adds_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0xAB000000 if sf else 0x2B000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def subs_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0xEB000000 if sf else 0x6B000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def ldr_imm(rt, rn, imm12): return 0xF9400000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def str_imm(rt, rn, imm12): return 0xF9000000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldrw_imm(rt, rn, imm12): return 0xB9400000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def strw_imm(rt, rn, imm12): return 0xB9000000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldrsw_imm(rt, rn, imm12): return 0xB9800000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldrb_imm(rt, rn, imm12): return 0x39400000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def strb_imm(rt, rn, imm12): return 0x39000000 | ((imm12 & 0xFFF) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldp_off(sf, rt, rt2, rn, off): return (0xA9400000 if sf else 0x29400000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldp_pre(sf, rt, rt2, rn, off): return (0xA9C00000 if sf else 0x29C00000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def ldp_post(sf, rt, rt2, rn, off): return (0xA8C00000 if sf else 0x28C00000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def stp_off(sf, rt, rt2, rn, off): return (0xA9000000 if sf else 0x29000000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def stp_pre(sf, rt, rt2, rn, off): return (0xA9800000 if sf else 0x29800000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def stp_post(sf, rt, rt2, rn, off): return (0xA8800000 if sf else 0x28800000) | ((off & 0x7F) << 15) | ((rt2 & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rt & 0x1F)
def b_uncond(off26):
    if not (-(1 << 25) <= off26 < (1 << 25)):
        raise ValueError("b/bl offset out of range (words): %d" % off26)
    return 0x14000000 | (off26 & 0x3FFFFFF)
def bl_uncond(off26):
    if not (-(1 << 25) <= off26 < (1 << 25)):
        raise ValueError("b/bl offset out of range (words): %d" % off26)
    return 0x94000000 | (off26 & 0x3FFFFFF)
def bcond(cond, off19):
    if not (-(1 << 18) <= off19 < (1 << 18)):
        raise ValueError("b.cond offset out of range (words): %d" % off19)
    return 0x54000000 | ((off19 & 0x7FFFF) << 5) | (cond & 0xF)
def cbnz(sf, rt, off19):
    if not (-(1 << 18) <= off19 < (1 << 18)):
        raise ValueError("cbnz offset out of range (words): %d" % off19)
    return (0xB5000000 if sf else 0x35000000) | ((off19 & 0x7FFFF) << 5) | (rt & 0x1F)
def cbz(sf, rt, off19):
    if not (-(1 << 18) <= off19 < (1 << 18)):
        raise ValueError("cbz offset out of range (words): %d" % off19)
    return (0xB4000000 if sf else 0x34000000) | ((off19 & 0x7FFFF) << 5) | (rt & 0x1F)
def ret(): return 0xD65F03C0
def nop(): return 0xD503201F
def cset(sf, rd, cond):
    if not (0 <= cond <= 13):
        raise ValueError("cset condition must not be al/nv")
    return (0x9A9F07E0 if sf else 0x1A9F07E0) | ((((cond ^ 1) & 0xF) << 12)) | (rd & 0x1F)
def csel(sf, rd, rn, rm, cond):
    if not (0 <= cond <= 14):
        raise ValueError("csel condition out of range: %d" % cond)
    return (0x9A800000 if sf else 0x1A800000) | ((rm & 0x1F) << 16) | ((cond & 0xF) << 12) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def and_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0x8A000000 if sf else 0x0A000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def orr_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0xAA000000 if sf else 0x2A000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def eor_reg(sf, rd, rn, rm, shift_kind=0, shift_amt=0):
    return (0xCA000000 if sf else 0x4A000000) | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def mvn(sf, rd, rm): return (0xAA2003E0 if sf else 0x2A2003E0) | ((rm & 0x1F) << 16) | (rd & 0x1F)
def sdiv(sf, rd, rn, rm): return (0x9AC00C00 if sf else 0x1AC00C00) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def udiv(sf, rd, rn, rm): return (0x9AC00800 if sf else 0x1AC00800) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def mul(sf, rd, rn, rm): return (0x9B007C00 if sf else 0x1B007C00) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def msub(sf, rd, rn, rm, ra): return (0x9B008000 if sf else 0x1B008000) | ((rm & 0x1F) << 16) | ((ra & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def madd(sf, rd, rn, rm, ra): return (0x9B000000 if sf else 0x1B000000) | ((rm & 0x1F) << 16) | ((ra & 0x1F) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def neg(sf, rd, rm): return (0xCB0003E0 if sf else 0x4B0003E0) | ((rm & 0x1F) << 16) | (rd & 0x1F)
def lslv(sf, rd, rn, rm): return (0x9AC02000 if sf else 0x1AC02000) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def lsrv(sf, rd, rn, rm): return (0x9AC02400 if sf else 0x1AC02400) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def asrv(sf, rd, rn, rm): return (0x9AC02800 if sf else 0x1AC02800) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def lsl_imm(sf, rd, rn, shift):
    if not (0 <= shift <= (63 if sf else 31)):
        raise ValueError("lsl shift out of range: %d" % shift)
    if sf:
        return 0xD3400000 | (((64 - shift) & 63) << 16) | ((63 - shift) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
    return 0x53000000 | (((32 - shift) & 31) << 16) | ((31 - shift) << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def lsr_imm(sf, rd, rn, shift):
    if not (0 <= shift <= (63 if sf else 31)):
        raise ValueError("lsr shift out of range: %d" % shift)
    if sf:
        return 0xD3400000 | (shift << 16) | (63 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
    return 0x53000000 | (shift << 16) | (31 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def asr_imm(sf, rd, rn, shift):
    if not (0 <= shift <= (63 if sf else 31)):
        raise ValueError("asr shift out of range: %d" % shift)
    if sf:
        return 0x93400000 | (shift << 16) | (63 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
    return 0x13000000 | (shift << 16) | (31 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def adrp(rd, imm_page):
    if not (-(1 << 20) <= imm_page < (1 << 20)):
        raise ValueError("adrp page delta out of range: %d" % imm_page)
    # imm21 = imm_page & 0x1FFFFF first (two's complement), THEN split:
    # splitting a raw negative page delta with floor-division loses the
    # borrow for pages < -(2^17) that are not multiples of 4 (FZ-ASM-006).
    imm21 = imm_page & 0x1FFFFF
    lo = imm21 & 0x3
    hi = (imm21 >> 2) & 0x7FFFF
    return 0x90000000 | (hi << 5) | (lo << 29) | (rd & 0x1F)
def mov_reg(rd, rm): return 0xAA0003E0 | ((rm & 0x1F) << 16) | (rd & 0x1F)
def mov_w(rd, rm): return 0x2A0003E0 | ((rm & 0x1F) << 16) | (rd & 0x1F)
def sxtw(rd, rm): return 0x93407C00 | ((rm & 0x1F) << 5) | (rd & 0x1F)
def uxtw(rd, rm): return 0xD3407C00 | ((rm & 0x1F) << 5) | (rd & 0x1F)

def _decode_bitmask(n, imms, immr):
    """Decode an AArch64 N:immr:imms bitmask immediate to its 64-bit value
    using the ARM ARM DecodeBitMasks algorithm (C5.1.5). Returns None for
    UNDEFINED encodings (x == 0). Verified against real hardware on arm64
    macOS for the valid (N, immr, imms) space."""
    x = (n << 6) | ((~imms) & 0x3F)
    if x == 0:
        return None
    length = x.bit_length() - 1
    esize = 1 << length
    S = imms & (esize - 1)
    R = immr & (esize - 1)
    ones = (1 << (S + 1)) - 1
    elem = ((ones >> R) | (ones << (esize - R))) & ((1 << esize) - 1)
    val = 0
    for i in range(0, 64, esize):
        val |= elem << i
    return val & ((1 << 64) - 1)


def bitmask_field(mask, sf=1):
    """Encode an AArch64 logical immediate as N:immr:imms (the bitmask
    immediate of AND/ORR/EOR/BIC). Returns the 13-bit field or None.

    Correct-by-construction: brute-force every (N, immr, imms), decode each
    with the authoritative DecodeBitMasks algorithm, and keep the first whose
    64-bit value equals the mask (restricted to 32 bits for the W-form).
    Only 2*64*64 = 8192 candidates — negligible for an assembler. The chosen
    field matches the host `as` for every mask in tests/asm_diff.py."""
    w = 64 if sf else 32
    m = mask & ((1 << w) - 1)
    if sf and mask != m:
        raise ValueError("logical immediate mask out of 64-bit range: %d" % mask)
    if not sf and not (-(1 << 31) <= mask < (1 << 32)):
        raise ValueError("logical immediate mask out of 32-bit range: %d" % mask)
    if m == 0 or m == ((1 << w) - 1):
        return None          # all-0s / all-1s are not bitmask immediates
    for n in (0, 1):
        for immr in range(64):
            for imms in range(64):
                v = _decode_bitmask(n, imms, immr)
                if v is None:
                    continue
                if sf:
                    if v == m:
                        return (n << 22) | ((immr & 0x3F) << 16) | ((imms & 0x3F) << 10)
                else:
                    if (v & 0xFFFFFFFF) == m:
                        return (n << 22) | ((immr & 0x3F) << 16) | ((imms & 0x3F) << 10)
    return None


def _logical_imm(base, sf, rd, rn, mask):
    f = bitmask_field(mask, sf)
    if f is None:
        raise ValueError("not a logical-immediate-encodable mask: %d" % mask)
    return base | f | ((rn & 0x1F) << 5) | (rd & 0x1F)
def and_imm(sf, rd, rn, mask): return _logical_imm(0x92000000 if sf else 0x12000000, sf, rd, rn, mask)
def orr_imm(sf, rd, rn, mask): return _logical_imm(0xB2000000 if sf else 0x32000000, sf, rd, rn, mask)
def eor_imm(sf, rd, rn, mask): return _logical_imm(0xD2000000 if sf else 0x52000000, sf, rd, rn, mask)
def tst_imm(sf, rn, mask):     return _logical_imm(0xF2000000 if sf else 0x72000000, sf, 31, rn, mask)
def tst_reg(sf, rn, rm, shift_kind=0, shift_amt=0):
    base = 0xEA000000 if sf else 0x6A000000
    return base | ((shift_kind & 3) << 22) | ((rm & 0x1F) << 16) | ((shift_amt & 0x3F) << 10) | ((rn & 0x1F) << 5) | 31


def mov_reg_pair(rd, v):
    """mov rd, #imm — matches `as` for single-instruction literal movs:
    1) MOVZ when the value is one clean 16-bit halfword (any hw);
    2) MOVN when ~value is one clean halfword;
    3) ORR rd, zr, #bitmask when the value is a logical immediate;
    else a deterministic error. Values outside the register width are
    rejected (never silently truncated)."""
    sf = rd[1]
    w = 64 if sf else 32
    lo = -(1 << (w - 1))
    hi = 1 << w
    if not (lo <= v < hi):
        raise ValueError("mov literal out of %d-bit range: %d" % (w, v))
    v &= (1 << w) - 1
    maxhw = 3 if sf else 1
    for hw in range(maxhw + 1):
        f = (v >> (16 * hw)) & 0xFFFF
        if v == (f << (16 * hw)):
            return movz(sf, hw, f, rd[0])
    t = (~v) & ((1 << w) - 1)
    for hw in range(maxhw + 1):
        f = (t >> (16 * hw)) & 0xFFFF
        if t == (f << (16 * hw)):
            return movn(sf, hw, f, rd[0])
    bf = bitmask_field(v, sf)
    if bf is not None:
        return (0xB2000000 if sf else 0x32000000) | bf | (31 << 5) | (rd[0] & 0x1F)
    raise ValueError("mov imm not encodable in a single movz/movn/orr: %d" % v)


def imm12_shift(v):
    """Split a value into (imm12, sh) for add/sub/cmp immediate encoding,
    where the value is either 0..4095 (sh=0) or a multiple of 4096 up to
    0xFFF000 (sh=1). Raises ValueError otherwise (matches clang's rejection
    of non-encodable immediates)."""
    if 0 <= v <= 0xFFF:
        return (v, 0)
    if 0 < v <= 0xFFF000 and (v & 0xFFF) == 0:
        return (v >> 12, 1)
    raise ValueError("imm12 out of encodable range: %d" % v)
def add_imm_sf(sf, rn, rd, v):
    (imm12, sh) = imm12_shift(v)
    return add_imm(sf, rn, rd, imm12) | (sh << 22)
def sub_imm_sf(sf, rn, rd, v):
    (imm12, sh) = imm12_shift(v)
    return sub_imm(sf, rn, rd, imm12) | (sh << 22)
def subs_imm(sf, rn, rd, imm12):
    if not (0 <= imm12 <= 0xFFF):
        raise ValueError("subs imm12 out of range [0, 0xFFF]: %d" % imm12)
    return (0xF1000000 if sf else 0x71000000) | (imm12 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def adds_imm(sf, rn, rd, imm12):
    if not (0 <= imm12 <= 0xFFF):
        raise ValueError("adds imm12 out of range [0, 0xFFF]: %d" % imm12)
    return (0xB1000000 if sf else 0x31000000) | (imm12 << 10) | ((rn & 0x1F) << 5) | (rd & 0x1F)
def cmp_imm_sf(sf, rn, v):
    (imm12, sh) = imm12_shift(v)
    return subs_imm(sf, rn, 31, imm12) | (sh << 22)
def cmn_imm_sf(sf, rn, v):
    (imm12, sh) = imm12_shift(v)
    return adds_imm(sf, rn, 31, imm12) | (sh << 22)

COND = {"eq": 0, "ne": 1, "cs": 2, "hs": 2, "cc": 3, "lo": 3, "mi": 4, "pl": 5,
        "vs": 6, "vc": 7, "hi": 8, "ls": 9, "ge": 10, "lt": 11, "gt": 12, "le": 13, "al": 14, "nv": 15}
REGS = {}
for i in range(31):
    REGS["x%d" % i] = (i, 1); REGS["w%d" % i] = (i, 0)
REGS["xzr"] = (31, 1); REGS["wzr"] = (31, 0); REGS["sp"] = (31, 1)


class Insn:
    """A resolved instruction at a given file offset."""
    def __init__(self, op, toks):
        self.op = op
        self.toks = toks
        self.off = 0      # absolute image offset
        self.size = 4


def parse_src(path):
    lines = []
    with open(path) as f:
        for raw in f:
            line = raw.split("//")[0].strip()
            if not line:
                continue
            if line in ("pos", "srcpos"):
                lines.append(("@skip", line))
                continue
            lines.append(line)
    return lines


symbols = {}


def assemble(path, base):
    global symbols
    lines = parse_src(path)
    # pass 1: labels and section layout (text then data)
    symbols = {}
    data_labels = {}
    symrefs = []       # (data_off, symbol) for .quad <symbol> — patched later
    data_off = 0       # running byte offset within the data section
    cur = 0
    in_data = False
    idx = 0
    insns = []        # list of Insn in order (text only)
    data = []         # (offset, bytes) for data section
    while idx < len(lines):
        line = lines[idx].strip()
        if isinstance(line, tuple) and line[0] == "@skip":
            idx += 2  # skip the pos/srcpos directive and its numeric argument
            continue
        if line.startswith(".section") or line == ".text" or line.startswith(".data"):
            in_data = ("__data" in line.lower() or "DATA" in line.upper()
                       or line.startswith(".data"))
            idx += 1
            continue
        if line.startswith(".globl") or line.startswith(".p2align") or line.startswith(".extern"):
            idx += 1
            continue
        if line.startswith(".align"):
            # alignment: text pads with nop words; data pads with zero bytes
            n = int(line.split()[1], 0)
            if in_data:
                pad = (1 << n) - (data_off % (1 << n))
                if pad < (1 << n):
                    data.append((data_off, b"\x00" * pad))
                    data_off += pad
            else:
                while cur % (1 << n) != 0:
                    insns.append(Insn("nop", ""))
                    insns[-1].off = cur
                    cur += 4
            idx += 1
            continue
        if line.startswith(".space"):
            n = int(line.split()[1], 0)
            if in_data:
                # data-section zero fill (TCB/frame/stack regions)
                data.append((data_off, b"\x00" * n))
                data_off += n
            else:
                # text-section padding: emit n bytes as nop words
                while n >= 4:
                    insns.append(Insn("nop", ""))
                    insns[-1].off = cur
                    cur += 4
                    n -= 4
            idx += 1
            continue
        # data directives are data regardless of which __TEXT,__const section
        # header they follow; code labels/instructions always go to text.
        is_data_line = line.startswith(".asciz") or line.startswith(".quad") \
            or line.startswith(".byte")
        # label may be on its own line OR prefix a directive on the same line
        lm = re.match(r"^([A-Za-z_][A-Za-z0-9_]*):(?:\s*(.*))?$", line)
        if lm and (lm.group(2) is None or line == lm.group(1) + ":"):
            lab = lm.group(1)
            if in_data or is_data_line:
                # A bare label followed by .quad must point at the ALIGNED
                # offset (the .quad handler 8-aligns data_off) — otherwise the
                # label lands in the alignment padding and reading through it
                # sees the value shifted by the pad bytes.
                nxt = idx + 1
                while nxt < len(lines) and (
                        isinstance(lines[nxt], tuple)
                        or lines[nxt].strip() == ""
                        or lines[nxt].strip().startswith("@")):
                    nxt += 1
                nxt_is_quad = nxt < len(lines) and lines[nxt].strip().startswith(".quad")
                if nxt_is_quad and data_off % 8 != 0:
                    data_labels[lab] = data_off + (8 - (data_off % 8))
                else:
                    data_labels[lab] = data_off
            else:
                symbols[lab] = base + cur
            idx += 1
            continue
        if lm and lm.group(2):
            # label + directive on one line: record label, then reprocess directive
            lab = lm.group(1)
            dirline = lm.group(2).strip()
            dir_is_data = dirline.startswith(".asciz") or dirline.startswith(".quad") \
                or dirline.startswith(".byte")
            if in_data or dir_is_data:
                if dirline.startswith(".quad") and data_off % 8 != 0:
                    data_labels[lab] = data_off + (8 - (data_off % 8))
                else:
                    data_labels[lab] = data_off
            else:
                symbols[lab] = base + cur
            line = dirline
            is_data_line = line.startswith(".asciz") or line.startswith(".quad") \
                or line.startswith(".byte")
            # fall through to directive handling below
        if in_data or is_data_line:
            if line.startswith(".quad"):
                # align to 8 bytes
                if data_off % 8 != 0:
                    pad = 8 - (data_off % 8)
                    data.append((data_off, b"\x00" * pad))
                    data_off += pad
                # A number must be an immediate after the directive — a bare
                # digit scan would match the "0" inside "_argv0" and silently
                # emit the wrong constant for a .quad <symbol>.
                m = re.search(r"\.quad\s+([-]?(?:0[xX][0-9a-fA-F]+|[0-9]+))", line)
                if m:
                    v = int(m.group(1), 0)
                    data.append((data_off, struct.pack("<Q", v & 0xFFFFFFFFFFFFFFFF)))
                else:
                    # .quad <symbol>: emit 8 zero bytes, patch after data layout.
                    # Match the symbol AFTER the directive keyword (a naive
                    # identifier scan matches "quad" itself on ".quad _ramdisk").
                    sm = re.search(r"\.quad\s+([A-Za-z_][A-Za-z0-9_]*)", line) \
                        or re.search(r"([A-Za-z_][A-Za-z0-9_]*)$", line)
                    symrefs.append((data_off, sm.group(1)))
                    data.append((data_off, b"\x00" * 8))
                data_off += 8
            elif line.startswith(".asciz"):
                m = re.search(r'"(.*)"', line)
                s = m.group(1).encode().decode('unicode_escape').encode('latin-1')
                data.append((data_off, s + b"\x00"))
                data_off += len(s) + 1
            elif line.startswith(".byte"):
                # .byte v0 v1 v2 ... : emit each listed value as a byte.
                vals = []
                for part in line[len(".byte"):].replace(",", " ").split():
                    vals.append(int(part, 0) & 0xFF)
                if vals:
                    data.append((data_off, bytes(vals)))
                    data_off += len(vals)
            idx += 1
            continue
        m = re.match(r"^([a-z.]+)(?:\s+(.*))?$", line)
        if not m:
            idx += 1; continue
        insn = Insn(m.group(1), m.group(2) or "")
        insn.off = cur
        insns.append(insn)
        cur += 4
        idx += 1
    # data section absolute start (align to 8 so .quad offsets are exact)
    while cur % 8 != 0:
        cur += 4   # pad with a nop word
    data_start = base + cur
    # resolve data labels to absolute addresses
    for lab, off in data_labels.items():
        symbols[lab] = data_start + off
    # patch .quad <symbol> references now that all symbols are known
    for doff, sym in symrefs:
        if sym in symbols:
            v = symbols[sym]
            patched = struct.pack("<Q", v & 0xFFFFFFFFFFFFFFFF)
            for i, (off, b) in enumerate(data):
                if off == doff:
                    data[i] = (off, patched)
                    break
    # pass 2: encode
    out = bytearray(cur)
    errors = []
    for insn in insns:
        try:
            w = encode(insn, symbols, base)
            struct.pack_into("<I", out, insn.off, w & 0xFFFFFFFF)
        except Exception as e:
            errors.append("  @0x%x: %s %s: %s" % (insn.off, insn.op, insn.toks, e))
    if errors:
        for e in errors:
            print(e)
        return None
    # build the image: text (0..cur) then data at their data_off positions.
    # data_off is relative to data_start; the image places data right after
    # the text, so a data entry at data_off goes to image offset cur + data_off.
    data_img = bytearray(data_off if data else 0)
    for off, b in data:
        data_img[off:off + len(b)] = b
    image = bytes(out) + bytes(data_img)
    return image


def split_operands(s):
    """Split on commas that are not inside brackets."""
    parts = []
    depth = 0
    cur = ""
    for ch in s:
        if ch == '[':
            depth += 1
        elif ch == ']':
            depth -= 1
        if ch == ',' and depth == 0:
            if cur.rstrip().endswith("]"):
                cur += ch
            else:
                parts.append(cur.strip())
                cur = ""
        else:
            cur += ch
    if cur.strip():
        parts.append(cur.strip())
    return parts


def imm(t):
    t = t.strip().lstrip("#")
    if re.match(r"^0[0-9]+$", t):
        return int(t, 8)          # leading-zero octal (matches `as`)
    return int(t, 0)


def reg(t):
    return REGS.get(t.lower())


def shift(t):
    t = t.strip().lstrip("#")
    m = re.match(r"^(?:lsl|asr|lsr|ror)\s*#?(0[xX][0-9a-fA-F]+|\d+)$", t, re.I)
    if m:
        return int(m.group(1), 0)
    return int(t, 0)


_SHIFT_KIND = {"lsl": 0, "lsr": 1, "asr": 2, "ror": 3}


def _nosp(tok, ctx):
    """Reject the `sp` spelling where register 31 means xzr (not sp)."""
    if tok.lower() == "sp":
        raise ValueError("sp is not allowed as %s (use xzr)" % ctx)


def _chk_shift_amt(op, amt, sf):
    mx = 63 if sf else 31
    if not (0 <= amt <= mx):
        raise ValueError("%s shift amount out of range [0, %d]: %d" % (op, mx, amt))


def _parse_reg_shift(t):
    """Parse a 'lsl #4' style shift/extend operand token.
    Returns (kind, amount) or None if not a shift token."""
    m = re.match(r"^(lsl|lsr|asr|ror|uxtw|sxtw|sxtx)\s*#?(0[xX][0-9a-fA-F]+|\d+)$", t.strip(), re.I)
    if not m:
        return None
    return (m.group(1).lower(), int(m.group(2), 0))


def mem_off(t):
    """Parse memory operands. Returns:
       ("off", rn, off) for immediate (unsigned or unscaled selected later);
       ("pre", rn, off) / ("post", rn, off) for pre/post index;
       ("pageoff", rn, sym);
       ("reg", rn, rm, rm_is_x, opt, amt) for register-indexed forms."""
    t = t.strip()
    if "@PAGEOFF" in t:
        m = re.match(r"^\[(sp|x\d+)\s*,\s*([A-Za-z_][A-Za-z0-9_]*)@PAGEOFF\]\s*$", t)
        if m:
            return ("pageoff", reg(m.group(1))[0], m.group(2))
    # [reg, reg] register-indexed (must precede the immediate regex)
    m = re.match(r"^\[(sp|x\d+)\s*,\s*(x\d+|w\d+)\s*(?:,\s*(lsl|lsr|asr|uxtw|sxtw|sxtx)\s*#?(0[xX][0-9a-fA-F]+|\d+))?\]\s*$", t)
    if m:
        rm = reg(m.group(2))
        opt = m.group(3).lower() if m.group(3) else "lsl"
        amt = int(m.group(4) or "0", 10)
        if opt in ("lsr", "asr"):
            raise ValueError("register-indexed offset shift must be lsl/uxtw/sxtw/sxtx, not %s" % opt)
        if opt in ("uxtw", "sxtw") and rm[1]:
            raise ValueError("%s requires a W index register (got %s)" % (opt, m.group(2)))
        if opt in ("lsl", "sxtx") and not rm[1]:
            raise ValueError("%s requires an X index register (got %s)" % (opt, m.group(2)))
        return ("reg", reg(m.group(1))[0], rm[0], rm[1], opt, amt)
    m = re.match(r"^\[(sp|x\d+)(?:,\s*#?([-0-9xXa-fA-F]+))?\]\s*(!)?$", t)
    if m:
        rn = reg(m.group(1))
        if m.group(3) and not m.group(2):
            raise ValueError("pre-index writeback requires an explicit offset (e.g. [x1, #8]!)")
        off = int(m.group(2) or "0", 0)
        return ("pre" if m.group(3) else "off"), rn[0], off
    m = re.match(r"^\[(sp|x\d+)\]\s*,\s*#?([-0-9xXa-fA-F]+)$", t)
    if m:
        rn = reg(m.group(1))
        off = int(m.group(2), 0)
        return "post", rn[0], off
    return None


def _ldst_reg_word(is_load, sf, rt, rn, rm, opt, amt):
    """Encode a register-indexed load/store. is_load selects ldr/str;
    sf is the Rt width (1 = X). amt must already be validated to
    {0, size_shift} by the caller. Option/S bits match `as` bytes."""
    option = {"lsl": 3, "uxtw": 2, "sxtw": 6, "sxtx": 7}[opt]
    # S bit: scaled (1) only when the shift amount is nonzero; the plain
    # [Xn, Xm] and lsl #0 forms are unscaled (S=0). Verified against `as`
    # for every option/amount combination (FZ-ASM-004 family).
    sbit = 1 if amt != 0 else 0
    if is_load:
        base = 0xF8600800 if sf else 0xB8600800
    else:
        base = 0xF8200800 if sf else 0xB8200800
    return base | (option << 13) | (sbit << 12) | ((rm & 0x1F) << 16) | ((rn & 0x1F) << 5) | (rt & 0x1F)


def _ldst_imm(is_load, sf, rt, rn, off, size):
    """Two-tier immediate offset selection matching `as`:
       unsigned scaled form first, then unscaled simm9, else error."""
    if off >= 0 and off % size == 0 and off // size <= 0xFFF:
        if is_load:
            return (ldr_imm if sf else ldrw_imm)(rt, rn, off // size)
        return (str_imm if sf else strw_imm)(rt, rn, off // size)
    if -256 <= off <= 255:
        bases = {True: 0xF8400000, False: 0xB8400000} if is_load else {True: 0xF8000000, False: 0xB8000000}
        return bases[sf] | ((off & 0x1FF) << 12) | ((rn & 0x1F) << 5) | (rt & 0x1F)
    raise ValueError("load/store offset out of range for %s size %d: %d" % ("X" if sf else "W", size, off))


_ARITY = {
    "ret": 0, "eret": 0, "isb": 0, "nop": 0, "tlbi": 1, "ic": 1, "dsb": 1,
    "dmb": 1, "svc": 1, "br": 1, "daifclr": 1, "daifset": 1, "mrs": 2, "msr": 2,
    "adr": 2, "adrp": 2, "mov": 2, "movz": (2, 3), "movk": (2, 3), "movn": (2, 3),
    "add": (3, 4), "sub": (3, 4), "cmp": (2, 3), "cmn": (2, 3),
    "ldr": 2, "str": 2, "ldrb": 2, "strb": 2, "ldrs": 2, "ldrsw": 2, "strs": 2,
    "ldp": 3, "stp": 3, "b": 1, "bl": 1, "cbz": 2, "cbnz": 2, "cset": 2,
    "csel": 4, "and": (3, 4), "orr": (3, 4), "eor": (3, 4), "mvn": 2,
    "tst": (2, 3), "sdiv": 3, "udiv": 3, "mul": 3, "msub": 4, "madd": 4,
    "neg": 2, "lsl": 3, "lsr": 3, "asr": 3, "sxtw": 2, "uxtw": 2,
}


def encode(insn, sym, base):
    op = insn.op
    t = split_operands(insn.toks) if insn.toks else []
    allowed = _ARITY.get(op, 1) if not op.startswith("b.") else 1
    if op.startswith("b."):
        allowed = 1
    elif allowed is None:
        allowed = 1
    ok = (allowed == len(t)) if not isinstance(allowed, tuple) else (len(t) in allowed)
    if not ok:
        want = "%d" % allowed if not isinstance(allowed, tuple) else " or ".join(map(str, allowed))
        raise ValueError("%s takes %s operand(s), got %d" % (op, want, len(t)))
    def r(i):
        x = reg(t[i])
        if x is None:
            raise ValueError("expected a register, got: %s" % t[i])
        return x[0]
    def w(i):
        x = reg(t[i])
        if x is None:
            raise ValueError("expected a register, got: %s" % t[i])
        return x[1]
    if op == "ret": return ret()
    if op == "eret": return 0xD69F03E0
    if op == "isb": return 0xD5033FDF
    if op == "svc":
        v = imm(t[0])
        if not (0 <= v <= 0xFFFF):
            raise ValueError("svc immediate out of range [0, 0xFFFF]: %d" % v)
        return 0xD4000001 | (v << 5)
    if op == "msr":
        _nosp(t[1], "msr value");
        bases = {"vbar_el1": 0xD518C000, "sp_el0": 0xD5184100,
                 "elr_el1": 0xD5184020, "spsr_el1": 0xD5184000,
                 "mair_el1": 0xD518A200, "tcr_el1": 0xD5182040,
                 "ttbr0_el1": 0xD5182000, "sctlr_el1": 0xD5181000,
                 "daif": 0xD51B4200, "cntp_ctl_el0": 0xD51BE220,
                 "cntp_tval_el0": 0xD51BE200, "cntv_ctl_el0": 0xD51BE320}
        if t[0].lower() == "daifclr":
            v = imm(t[1])
            if not (0 <= v <= 0xF):
                raise ValueError("msr daifclr immediate out of range [0, 15]: %d" % v)
            return 0xD50340FF | (v << 8)
        if t[0].lower() == "daifset":
            v = imm(t[1])
            if not (0 <= v <= 0xF):
                raise ValueError("msr daifset immediate out of range [0, 15]: %d" % v)
            return 0xD50340DF | (v << 8)
        if t[0].lower() == "spsel":
            # FZ-KERN-002: MSR SPSel, #imm (op0=0b00 op1=0b000 sysreg=SPsel)
            # encoding 0xD5000000 | (0x1F << 16) | (imm & 1) — verified vs
            # `as`: msr spsel,#1 -> 0xD50041BF, msr spsel,#0 -> 0xD50040BF.
            v = imm(t[1])
            if v not in (0, 1):
                raise ValueError("msr spsel immediate must be 0 or 1: %d" % v)
            return 0xD50041BF if v else 0xD50040BF
        if not reg(t[1])[1]:
            raise ValueError("msr system register value must be an X register")
        key = t[0].lower()
        if key not in bases:
            raise ValueError("msr system register unsupported: %s" % t[0])
        return bases[key] | (reg(t[1])[0] & 0x1F)
    if op == "daifclr":
        v = imm(t[0])
        if not (0 <= v <= 0xF):
            raise ValueError("daifclr immediate out of range [0, 15]: %d" % v)
        return 0xD50340FF | (v << 8)
    if op == "daifset":
        v = imm(t[0])
        if not (0 <= v <= 0xF):
            raise ValueError("daifset immediate out of range [0, 15]: %d" % v)
        return 0xD50340DF | (v << 8)
    if op == "mrs":
        _nosp(t[0], "mrs destination");
        bases = {"vbar_el1": 0xD538C000, "sp_el0": 0xD5384100,
                 "elr_el1": 0xD5384020, "spsr_el1": 0xD5384000,
                 "esr_el1": 0xD5385200, "mair_el1": 0xD538A200,
                 "tcr_el1": 0xD5382040, "ttbr0_el1": 0xD5382000,
                 "sctlr_el1": 0xD5381000, "currentel": 0xD5384240,
                 "midr_el1": 0xD5380000, "far_el1": 0xD5386000,
                 "sp_el1": 0xD53C4100, "tpidr_el0": 0xD53BD040,
                 "cntp_ctl_el0": 0xD53BE220, "cntp_tval_el0": 0xD53BE200,
                 "cntfrq_el0": 0xD53BE000, "cntpct_el0": 0xD53BE020}
        if not reg(t[0])[1]:
            raise ValueError("mrs destination must be an X register")
        key = t[1].lower()
        if key not in bases:
            raise ValueError("mrs system register unsupported: %s" % t[1])
        return bases[key] | (reg(t[0])[0] & 0x1F)
    if op == "br":
        _nosp(t[0], "br")
        if not reg(t[0])[1]:
            raise ValueError("br requires an X register")
        return 0xD61F0000 | ((reg(t[0])[0] & 0x1F) << 5)
    if op == "tlbi":
        if t[0].lower() == "vmalle1":
            return 0xD508871F
        raise ValueError("tlbi form unsupported: %s" % t[0])
    if op == "ic":
        if t[0].lower() == "iallu":
            return 0xD508751F
        raise ValueError("ic form unsupported: %s" % t[0])
    if op == "dsb":
        opts = {"sy": 0xD5033F9F, "ish": 0xD5033B9F, "ishst": 0xD5033A9F,
                "nsh": 0xD503379F, "osh": 0xD5033B9F}
        key = t[0].lower()
        if key not in opts:
            raise ValueError("dsb option unsupported: %s" % t[0])
        return opts[key]
    if op == "dmb":
        opts = {"sy": 0xD5033FBF, "ish": 0xD5033BBF, "ishst": 0xD5033ABF}
        key = t[0].lower()
        if key not in opts:
            raise ValueError("dmb option unsupported: %s" % t[0])
        return opts[key]
    if op == "nop": return nop()
    if op == "adr":
        _nosp(t[0], "adr")
        rd = reg(t[0])
        if not rd[1]:
            raise ValueError("adr requires an X destination")
        tgt = t[1]
        # ADR's imm21 is the BYTE offset (PC + sign_extend(immhi:immlo)); unlike
        # branches it is NOT scaled by 4.
        off21 = (sym[tgt] - (base + insn.off)) if tgt in sym else imm(tgt)
        if off21 < -(1 << 20) or off21 >= (1 << 20):
            raise ValueError("adr out of range: %s off=%d" % (tgt, off21))
        imm21 = off21 & 0x1FFFFF
        lo = imm21 & 3
        hi = (imm21 >> 2) & 0x7FFFF
        return 0x10000000 | (rd[0] & 0x1F) | (hi << 5) | (lo << 29)
    if op == "mov":
        rd = reg(t[0]); src = t[1]
        if len(t) > 2:
            raise ValueError("mov takes exactly 2 operands")
        rm = reg(src)
        if rm:
            if rd[1] != rm[1]:
                raise ValueError("mov register width mismatch: %s vs %s" % (t[0], src))
            if rd[0] == 31 and rd[1]:
                if t[0].lower() != "sp":
                    raise ValueError("mov destination 31 must be sp or xzr")
                if src.lower() == "xzr":
                    raise ValueError("mov sp, xzr is invalid (mov sp, sp = add sp, sp, #0)")
                return add_imm(1, rm[0], 31, 0)   # mov sp, rn = add sp, rn, #0
            if rm[0] == 31 and rm[1]:
                if src.lower() == "sp":
                    return add_imm(1, 31, rd[0], 0)   # mov rd, sp = add rd, sp, #0
                # xzr source is the ORR alias (mov xd, xzr = orr xd, xzr, xzr)
                if t[0].lower() == "sp":
                    raise ValueError("mov sp, xzr is invalid")
                return mov_reg(rd[0], rm[0]) if rd[1] else mov_w(rd[0], rm[0])
            return mov_reg(rd[0], rm[0]) if rd[1] else mov_w(rd[0], rm[0])
        v = imm(src)
        if rd[0] == 31 and rd[1]:
            raise ValueError("mov sp, #imm is unsupported (as rejects it; use add/sub)")
        return mov_reg_pair(rd, v)
    if op == "movz":
        rd = reg(t[0]); v = imm(t[1])
        if len(t) > 2:
            st = _parse_reg_shift(t[2])
            if st is None or st[0] != "lsl" or st[1] % 16 != 0:
                raise ValueError("movz shift must be `, lsl #16|#32|#48`")
            hw = st[1] // 16
        else:
            hw = 0
        return movz(rd[1], hw, v, rd[0])
    if op == "movk":
        rd = reg(t[0]); v = imm(t[1])
        if len(t) > 2:
            st = _parse_reg_shift(t[2])
            if st is None or st[0] != "lsl" or st[1] % 16 != 0:
                raise ValueError("movk shift must be `, lsl #16|#32|#48`")
            hw = st[1] // 16
        else:
            hw = 0
        return movk(rd[1], hw, v, rd[0])
    if op == "movn":
        rd = reg(t[0]); v = imm(t[1])
        if len(t) > 2:
            st = _parse_reg_shift(t[2])
            if st is None or st[0] != "lsl" or st[1] % 16 != 0:
                raise ValueError("movn shift must be `, lsl #16|#32|#48`")
            hw = st[1] // 16
        else:
            hw = 0
        return movn(rd[1], hw, v, rd[0])
    if op == "add":
        rd = reg(t[0]); rn = reg(t[1]); src = t[2]
        if rd[1] != rn[1]:
            raise ValueError("add register width mismatch: %s vs %s" % (t[0], t[1]))
        if not rd[1] and (t[0].lower() == "sp" or t[1].lower() == "sp"):
            raise ValueError("sp cannot be used with W registers in add")
        if src.endswith("@PAGEOFF"):
            tgt = sym[src[:-8]]
            return add_imm(rd[1], rn[0], rd[0], tgt & 0xFFF)
        rm = reg(src)
        if rm:
            if rm[1] != rd[1]:
                raise ValueError("add register width mismatch: %s" % src)
            if rm[0] == 31 and rm[1] and src.lower() == "sp":
                raise ValueError("sp not allowed as the add/sub Rm operand")
            if rd[1] and (t[0].lower() == "sp" or t[1].lower() == "sp"):
                # SP-context register form (0x8B2063E0 family, Rn field live);
                # matches `as` for add x,sp,xm / add sp,xn,xm / add sp,sp,xm.
                # The sp spelling is required: xzr must take the plain form.
                # Only lsl #0..#4 is accepted (imm6 = 24+shift), like `as`.
                if t[0].lower() == "xzr" or t[1].lower() == "xzr":
                    raise ValueError("xzr cannot be mixed with the sp context")
                base = 0x8B2063E0
                if len(t) > 3:
                    st = _parse_reg_shift(t[3])
                    if st is None or st[0] != "lsl":
                        raise ValueError("sp-context add only allows lsl shifts")
                    if not (0 <= st[1] <= 4):
                        raise ValueError("sp-context add lsl amount must be #0..#4")
                    base |= (st[1] << 10)
                return (base & ~0x3E0) | ((rn[0] & 0x1F) << 5) | ((rm[0] & 0x1F) << 16) | (rd[0] & 0x1F)
            if len(t) > 3:
                st = _parse_reg_shift(t[3])
                if st is None:
                    raise ValueError("unsupported add register operand: %s" % t[3])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register add is unsupported: %s" % t[3])
                if kind == "ror":
                    raise ValueError("%s shifted-operand shift must be lsl/lsr/asr (ror is logical-only)" % op)
                _chk_shift_amt("add", amt, rd[1])
                return add_reg(rd[1], rd[0], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return add_reg(rd[1], rd[0], rn[0], rm[0])
        v = imm(src)
        if v >= (1 << 63):
            v -= 1 << 64
        if len(t) > 3:
            st = _parse_reg_shift(t[3])
            if st != ("lsl", 12):
                raise ValueError("add immediate only allows `, lsl #12`")
            v <<= 12
        if v < 0:
            return sub_imm_sf(rd[1], rn[0], rd[0], -v)
        return add_imm_sf(rd[1], rn[0], rd[0], v)
    if op == "sub":
        rd = reg(t[0]); rn = reg(t[1]); src = t[2]
        if rd[1] != rn[1]:
            raise ValueError("sub register width mismatch: %s vs %s" % (t[0], t[1]))
        if not rd[1] and (t[0].lower() == "sp" or t[1].lower() == "sp"):
            raise ValueError("sp cannot be used with W registers in sub")
        rm = reg(src)
        if rm:
            if rm[1] != rd[1]:
                raise ValueError("sub register width mismatch: %s" % src)
            if rm[0] == 31 and rm[1] and src.lower() == "sp":
                raise ValueError("sp not allowed as the add/sub Rm operand")
            if rd[1] and (t[0].lower() == "sp" or t[1].lower() == "sp"):
                if t[0].lower() == "xzr" or t[1].lower() == "xzr":
                    raise ValueError("xzr cannot be mixed with the sp context")
                base = 0xCB2063E0
                if len(t) > 3:
                    st = _parse_reg_shift(t[3])
                    if st is None or st[0] != "lsl":
                        raise ValueError("sp-context sub only allows lsl shifts")
                    if not (0 <= st[1] <= 4):
                        raise ValueError("sp-context sub lsl amount must be #0..#4")
                    base |= (st[1] << 10)
                return (base & ~0x3E0) | ((rn[0] & 0x1F) << 5) | ((rm[0] & 0x1F) << 16) | (rd[0] & 0x1F)
            if len(t) > 3:
                st = _parse_reg_shift(t[3])
                if st is None:
                    raise ValueError("unsupported sub register operand: %s" % t[3])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register sub is unsupported: %s" % t[3])
                if kind == "ror":
                    raise ValueError("%s shifted-operand shift must be lsl/lsr/asr (ror is logical-only)" % op)
                _chk_shift_amt("sub", amt, rd[1])
                return sub_reg(rd[1], rd[0], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return sub_reg(rd[1], rd[0], rn[0], rm[0])
        v = imm(src)
        if v >= (1 << 63):
            v -= 1 << 64
        if len(t) > 3:
            st = _parse_reg_shift(t[3])
            if st != ("lsl", 12):
                raise ValueError("sub immediate only allows `, lsl #12`")
            v <<= 12
        if v < 0:
            return add_imm_sf(rd[1], rn[0], rd[0], -v)
        return sub_imm_sf(rd[1], rn[0], rd[0], v)
    if op == "cmp":
        rn = reg(t[0]); src = t[1]
        if src in sym:
            raise ValueError("cmp with a symbol is unsupported")
        if not rn[1] and t[0].lower() == "sp":
            raise ValueError("sp cannot be used with W registers in cmp")
        if reg(src):
            rm = reg(src)
            if rm[1] != rn[1]:
                raise ValueError("cmp register width mismatch: %s vs %s" % (t[0], src))
            if rm[0] == 31 and rm[1] and src.lower() == "sp":
                raise ValueError("cmp with sp as Rm is unsupported")
            if rn[1] and t[0].lower() == "sp":
                base = 0xEB2063E0
                if len(t) > 2:
                    st = _parse_reg_shift(t[2])
                    if st is None or st[0] != "lsl":
                        raise ValueError("sp-context cmp only allows lsl shifts")
                    if not (0 <= st[1] <= 4):
                        raise ValueError("sp-context cmp lsl amount must be #0..#4")
                    base |= (st[1] << 10)
                return (base & ~0x3E0) | (31 << 5) | ((rm[0] & 0x1F) << 16) | 31
            if len(t) > 2:
                st = _parse_reg_shift(t[2])
                if st is None:
                    raise ValueError("unsupported cmp register operand: %s" % t[2])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register cmp is unsupported: %s" % t[2])
                if kind == "ror":
                    raise ValueError("%s shifted-operand shift must be lsl/lsr/asr (ror is logical-only)" % op)
                _chk_shift_amt("cmp", amt, rn[1])
                return subs_reg(rn[1], 31, rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return subs_reg(rn[1], 31, rn[0], rm[0])
        v = imm(src)
        if v >= (1 << 63):
            v -= 1 << 64
        if len(t) > 2:
            st = _parse_reg_shift(t[2])
            if st != ("lsl", 12):
                raise ValueError("cmp immediate only allows `, lsl #12`")
            v <<= 12
        if v < 0:
            return cmn_imm_sf(rn[1], rn[0], -v)
        return cmp_imm_sf(rn[1], rn[0], v)
    if op == "cmn":
        rn = reg(t[0]); src = t[1]
        if not rn[1] and t[0].lower() == "sp":
            raise ValueError("sp cannot be used with W registers in cmn")
        if reg(src):
            rm = reg(src)
            if rm[1] != rn[1]:
                raise ValueError("cmn register width mismatch: %s vs %s" % (t[0], src))
            if rm[0] == 31 and rm[1] and src.lower() == "sp":
                raise ValueError("cmn with sp as Rm is unsupported")
            if rn[1] and t[0].lower() == "sp":
                base = 0xAB2063E0
                if len(t) > 2:
                    st = _parse_reg_shift(t[2])
                    if st is None or st[0] != "lsl":
                        raise ValueError("sp-context cmn only allows lsl shifts")
                    if not (0 <= st[1] <= 4):
                        raise ValueError("sp-context cmn lsl amount must be #0..#4")
                    base |= (st[1] << 10)
                return (base & ~0x3E0) | (31 << 5) | ((rm[0] & 0x1F) << 16) | 31
            if len(t) > 2:
                st = _parse_reg_shift(t[2])
                if st is None:
                    raise ValueError("unsupported cmn register operand: %s" % t[2])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register cmn is unsupported: %s" % t[2])
                if kind == "ror":
                    raise ValueError("%s shifted-operand shift must be lsl/lsr/asr (ror is logical-only)" % op)
                _chk_shift_amt("cmn", amt, rn[1])
                return adds_reg(rn[1], 31, rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return adds_reg(rn[1], 31, rn[0], rm[0])
        v = imm(src)
        if v >= (1 << 63):
            v -= 1 << 64
        if len(t) > 2:
            st = _parse_reg_shift(t[2])
            if st != ("lsl", 12):
                raise ValueError("cmn immediate only allows `, lsl #12`")
            v <<= 12
        if v < 0:
            return cmp_imm_sf(rn[1], rn[0], -v)
        return cmn_imm_sf(rn[1], rn[0], v)
    if op == "ldr":
        _nosp(t[0], "ldr destination")
        rt = reg(t[0]); mm = mem_off(t[1])
        if mm:
            if mm[0] == "reg":
                slog = 3 if rt[1] else 2
                if mm[5] not in (0, slog):
                    raise ValueError("ldr register-indexed shift must be #0 or #%d, got #%d" % (slog, mm[5]))
                return _ldst_reg_word(True, rt[1], rt[0], mm[1], mm[2], mm[4], mm[5])
            if mm[0] == "pageoff":
                tgt = sym[mm[2]]
                if (tgt & 0xFFF) % (8 if rt[1] else 4) != 0:
                    raise ValueError("ldr @PAGEOFF target not aligned: %s" % mm[2])
                return (ldr_imm if rt[1] else ldrw_imm)(rt[0], mm[1], (tgt & 0xFFF) // (8 if rt[1] else 4))
            if mm[0] == "pre":
                if not rt[1]:
                    raise ValueError("ldr pre-index on a W register is unsupported")
                if not (-256 <= mm[2] <= 255):
                    raise ValueError("ldr pre-index offset out of range [-256, 255]: %d" % mm[2])
                if rt[0] == mm[1]:
                    raise ValueError("ldr pre-index: Rt must not equal the base register")
                return 0xF8400C00 | ((mm[2] & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
            if mm[0] == "post":
                if not rt[1]:
                    raise ValueError("ldr post-index on a W register is unsupported")
                if not (-256 <= mm[2] <= 255):
                    raise ValueError("ldr post-index offset out of range [-256, 255]: %d" % mm[2])
                if rt[0] == mm[1]:
                    raise ValueError("ldr post-index: Rt must not equal the base register")
                return 0xF8400400 | ((mm[2] & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
            return _ldst_imm(True, rt[1], rt[0], mm[1], mm[2], 8 if rt[1] else 4)
        if t[1].startswith("="):
            raise ValueError("ldr=imm needs 2 words; use movz/movk in source")
        raise ValueError("ldr symbolic unsupported: %s" % t[1])
    if op == "str":
        _nosp(t[0], "str source")
        rt = reg(t[0]); mm = mem_off(t[1])
        if mm:
            if mm[0] == "reg":
                slog = 3 if rt[1] else 2
                if mm[5] not in (0, slog):
                    raise ValueError("str register-indexed shift must be #0 or #%d, got #%d" % (slog, mm[5]))
                return _ldst_reg_word(False, rt[1], rt[0], mm[1], mm[2], mm[4], mm[5])
            if mm[0] == "pageoff":
                tgt = sym[mm[2]]
                if (tgt & 0xFFF) % (8 if rt[1] else 4) != 0:
                    raise ValueError("str @PAGEOFF target not aligned: %s" % mm[2])
                return (str_imm if rt[1] else strw_imm)(rt[0], mm[1], (tgt & 0xFFF) // (8 if rt[1] else 4))
            if mm[0] == "pre":
                if not rt[1]:
                    raise ValueError("str pre-index on a W register is unsupported")
                if not (-256 <= mm[2] <= 255):
                    raise ValueError("str pre-index offset out of range [-256, 255]: %d" % mm[2])
                if rt[0] == mm[1]:
                    raise ValueError("str pre-index: Rt must not equal the base register")
                return 0xF8000C00 | ((mm[2] & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
            if mm[0] == "post":
                if not rt[1]:
                    raise ValueError("str post-index on a W register is unsupported")
                if not (-256 <= mm[2] <= 255):
                    raise ValueError("str post-index offset out of range [-256, 255]: %d" % mm[2])
                if rt[0] == mm[1]:
                    raise ValueError("str post-index: Rt must not equal the base register")
                return 0xF8000400 | ((mm[2] & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
            return _ldst_imm(False, rt[1], rt[0], mm[1], mm[2], 8 if rt[1] else 4)
        raise ValueError("str symbolic unsupported: %s" % t[1])
    if op in ("ldrb", "strb"):
        _nosp(t[0], "%s register" % op)
        rt = reg(t[0]); mm = mem_off(t[1])
        if mm is None:
            raise ValueError("%s bad mem: %s" % (op, t[1]))
        if rt[1]:
            raise ValueError("%s requires a W register" % op)
        if mm[0] == "reg":
            if mm[5] != 0:
                raise ValueError("%s register-indexed shift must be #0" % op)
            option = {"lsl": 3, "uxtw": 2, "sxtw": 6, "sxtx": 7}[mm[4]]
            sbit = 1 if mm[4] != "lsl" else 0
            base = 0x38600800 if op == "ldrb" else 0x38200800
            return base | (option << 13) | (sbit << 12) | ((mm[2] & 0x1F) << 16) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
        if mm[0] in ("pre", "post", "pageoff"):
            raise ValueError("%s %s form is unsupported" % (op, mm[0]))
        off = mm[2]
        if 0 <= off <= 0xFFF:
            return (ldrb_imm if op == "ldrb" else strb_imm)(rt[0], mm[1], off)
        if -256 <= off < 0:
            base = 0x38400000 if op == "ldrb" else 0x38000000
            return base | ((off & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
        raise ValueError("%s offset out of range [-256, 4095]: %d" % (op, off))
    if op in ("ldrs", "ldrsw"):
        _nosp(t[0], "ldrsw destination")
        rt = reg(t[0]); mm = mem_off(t[1])
        if not rt[1]:
            raise ValueError("ldrsw/ldrs requires an X destination register")
        if mm is None:
            raise ValueError("%s bad mem: %s" % (op, t[1]))
        if mm[0] == "reg":
            raise ValueError("%s register-indexed form is unsupported" % op)
        if mm[0] in ("pre", "post", "pageoff"):
            raise ValueError("%s %s form is unsupported" % (op, mm[0]))
        off = mm[2]
        if off >= 0 and off % 4 == 0 and off // 4 <= 0xFFF:
            return ldrsw_imm(rt[0], mm[1], off // 4)
        if -256 <= off <= 255:
            return 0xB8800000 | ((off & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
        raise ValueError("ldrsw offset out of range: %d" % off)
    if op == "strs":
        _nosp(t[0], "strs source")
        rt = reg(t[0]); mm = mem_off(t[1])
        if rt[1]:
            raise ValueError("strs requires a W source register")
        if mm is None:
            raise ValueError("strs bad mem: %s" % t[1])
        if mm[0] == "reg":
            raise ValueError("strs register-indexed form is unsupported")
        if mm[0] in ("pre", "post", "pageoff"):
            raise ValueError("strs %s form is unsupported" % mm[0])
        off = mm[2]
        if off >= 0 and off % 4 == 0 and off // 4 <= 0xFFF:
            return strw_imm(rt[0], mm[1], off // 4)
        if -256 <= off <= 255:
            return 0xB8000000 | ((off & 0x1FF) << 12) | ((mm[1] & 0x1F) << 5) | (rt[0] & 0x1F)
        raise ValueError("strs offset out of range: %d" % off)
    if op in ("ldp", "stp"):
        rt = reg(t[0]); rt2 = reg(t[1]); mm = mem_off(t[2])
        _nosp(t[0], "%s first register" % op)
        _nosp(t[1], "%s second register" % op)
        if mm is None:
            raise ValueError("%s bad mem: %s" % (op, t[2]))
        if rt[1] != rt2[1]:
            raise ValueError("%s register width mismatch: %s vs %s" % (op, t[0], t[1]))
        if mm[0] in ("pageoff", "reg"):
            raise ValueError("%s %s form is unsupported" % (op, mm[0]))
        mode, rn, off = mm
        if mode != "off":
            if rt[0] == rn or rt2[0] == rn:
                raise ValueError("%s writeback: registers must not equal the base" % op)
        if op == "ldp" and rt[0] == rt2[0]:
            raise ValueError("ldp requires two distinct registers")
        size = 8 if rt[1] else 4
        mx = 512 if rt[1] else 256
        if off % size != 0 or not (-mx <= off <= 63 * size):
            raise ValueError("%s offset must be a multiple of %d in [-%d, %d]: %d" % (op, size, mx, 63 * size, off))
        off7 = off // size
        if op == "stp":
            if mode == "pre": return stp_pre(rt[1], rt[0], rt2[0], rn, off7)
            if mode == "post": return stp_post(rt[1], rt[0], rt2[0], rn, off7)
            return stp_off(rt[1], rt[0], rt2[0], rn, off7)
        else:
            if mode == "pre": return ldp_pre(rt[1], rt[0], rt2[0], rn, off7)
            if mode == "post": return ldp_post(rt[1], rt[0], rt2[0], rn, off7)
            return ldp_off(rt[1], rt[0], rt2[0], rn, off7)
    if op in ("b", "bl"):
        tgt = t[0]
        if tgt in sym:
            off26 = (sym[tgt] - (base + insn.off)) // 4
            return (b_uncond if op == "b" else bl_uncond)(off26)
        # literal targets are BYTE offsets (matches `as`); must be 4-aligned
        offb = imm(tgt)
        if offb % 4 != 0:
            raise ValueError("%s literal target must be a multiple of 4 bytes: %d" % (op, offb))
        return (b_uncond if op == "b" else bl_uncond)(offb // 4)
    if op.startswith("b."):
        cond = COND[op[2:]]
        tgt = t[0]
        if tgt in sym:
            off19 = (sym[tgt] - (base + insn.off)) // 4
        else:
            offb = imm(tgt)
            if offb % 4 != 0:
                raise ValueError("%s literal target must be a multiple of 4 bytes: %d" % (op, offb))
            off19 = offb // 4
        return bcond(cond, off19)
    if op in ("cbz", "cbnz"):
        _nosp(t[0], "cbz/cbnz")
    if op in ("cbz", "cbnz"):
        rt = reg(t[0]); tgt = t[1]
        if tgt in sym:
            off19 = (sym[tgt] - (base + insn.off)) // 4
        else:
            offb = imm(tgt)
            if offb % 4 != 0:
                raise ValueError("%s literal target must be a multiple of 4 bytes: %d" % (op, offb))
            off19 = offb // 4
        return (cbnz if op == "cbnz" else cbz)(rt[1], rt[0], off19)
    if op == "cset":
        _nosp(t[0], "cset")
    if op == "cset":
        if t[1] not in COND:
            raise ValueError("unknown condition: %s" % t[1])
        if COND[t[1]] in (14, 15):
            raise ValueError("cset condition must not be al/nv")
        return cset(reg(t[0])[1], reg(t[0])[0], COND[t[1]])
    if op == "csel":
        for tok in t[:3]:
            _nosp(tok, "csel")
    if op == "csel":
        rd = reg(t[0]); rn = reg(t[1]); rm = reg(t[2]); cond = t[3]
        if cond not in COND:
            raise ValueError("unknown condition: %s" % cond)
        if not (rd[1] == rn[1] == rm[1]):
            raise ValueError("csel register width mismatch")
        return csel(rd[1], rd[0], rn[0], rm[0], COND[cond])
    if op == "and":
        rd = reg(t[0]); rn = reg(t[1]); src = t[2]
        for tok in (t[0], t[1]):
            _nosp(tok, "and operand")
        if rd[1] != rn[1]:
            raise ValueError("and register width mismatch: %s vs %s" % (t[0], t[1]))
        if reg(src):
            rm = reg(src)
            if rm[1] != rd[1]:
                raise ValueError("and register width mismatch: %s" % src)
            if len(t) > 3:
                st = _parse_reg_shift(t[3])
                if st is None:
                    raise ValueError("unsupported and register operand: %s" % t[3])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register and is unsupported: %s" % t[3])
                _chk_shift_amt("and", amt, rd[1])
                return and_reg(rd[1], rd[0], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return and_reg(rd[1], rd[0], rn[0], rm[0])
        if len(t) > 3:
            raise ValueError("and immediate does not take a shift operand")
        m = imm(src)
        if m < 0:
            m = m & 0xFFFFFFFFFFFFFFFF
        return and_imm(rd[1], rd[0], rn[0], m)
    if op == "orr":
        rd = reg(t[0]); rn = reg(t[1]); src = t[2]
        for tok in (t[0], t[1]):
            _nosp(tok, "orr operand")
        if rd[1] != rn[1]:
            raise ValueError("orr register width mismatch: %s vs %s" % (t[0], t[1]))
        if reg(src):
            rm = reg(src)
            if rm[1] != rd[1]:
                raise ValueError("orr register width mismatch: %s" % src)
            if len(t) > 3:
                st = _parse_reg_shift(t[3])
                if st is None:
                    raise ValueError("unsupported orr register operand: %s" % t[3])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register orr is unsupported: %s" % t[3])
                _chk_shift_amt("orr", amt, rd[1])
                return orr_reg(rd[1], rd[0], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return orr_reg(rd[1], rd[0], rn[0], rm[0])
        if len(t) > 3:
            raise ValueError("orr immediate does not take a shift operand")
        m = imm(src)
        if m < 0:
            m = m & 0xFFFFFFFFFFFFFFFF
        return orr_imm(rd[1], rd[0], rn[0], m)
    if op == "eor":
        rd = reg(t[0]); rn = reg(t[1]); src = t[2]
        for tok in (t[0], t[1]):
            _nosp(tok, "eor operand")
        if rd[1] != rn[1]:
            raise ValueError("eor register width mismatch: %s vs %s" % (t[0], t[1]))
        if reg(src):
            rm = reg(src)
            if rm[1] != rd[1]:
                raise ValueError("eor register width mismatch: %s" % src)
            if len(t) > 3:
                st = _parse_reg_shift(t[3])
                if st is None:
                    raise ValueError("unsupported eor register operand: %s" % t[3])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register eor is unsupported: %s" % t[3])
                _chk_shift_amt("eor", amt, rd[1])
                return eor_reg(rd[1], rd[0], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return eor_reg(rd[1], rd[0], rn[0], rm[0])
        if len(t) > 3:
            raise ValueError("eor immediate does not take a shift operand")
        m = imm(src)
        if m < 0:
            m = m & 0xFFFFFFFFFFFFFFFF
        return eor_imm(rd[1], rd[0], rn[0], m)
    if op == "mvn":
        rd = reg(t[0]); rm = reg(t[1])
        for tok in (t[0], t[1]):
            _nosp(tok, "mvn operand")
        if rd[1] != rm[1]:
            raise ValueError("mvn register width mismatch: %s vs %s" % (t[0], t[1]))
        if len(t) > 2:
            raise ValueError("mvn shifted-operand form is unsupported")
        return mvn(rd[1], rd[0], rm[0])
    if op == "tst":
        rn = reg(t[0]); src = t[1]
        _nosp(t[0], "tst operand")
        if reg(src):
            rm = reg(src)
            if rm[1] != rn[1]:
                raise ValueError("tst register width mismatch: %s vs %s" % (t[0], src))
            if len(t) > 2:
                st = _parse_reg_shift(t[2])
                if st is None:
                    raise ValueError("unsupported tst register operand: %s" % t[2])
                kind, amt = st
                if kind in ("uxtw", "sxtw", "sxtx"):
                    raise ValueError("extended-register tst is unsupported: %s" % t[2])
                _chk_shift_amt("tst", amt, rn[1])
                return tst_reg(rn[1], rn[0], rm[0], _SHIFT_KIND[kind], amt)
            return tst_reg(rn[1], rn[0], rm[0])
        return tst_imm(rn[1], rn[0], imm(src))
    if op == "sdiv":
        for tok in t:
            _nosp(tok, "sdiv/udiv/mul")
        if not (w(0) == w(1) == w(2)):
            raise ValueError("sdiv register width mismatch")
        return sdiv(w(0), r(0), r(1), r(2))
    if op == "udiv":
        for tok in t:
            _nosp(tok, "sdiv/udiv/mul")
        if not (w(0) == w(1) == w(2)):
            raise ValueError("udiv register width mismatch")
        return udiv(w(0), r(0), r(1), r(2))
    if op == "mul":
        for tok in t:
            _nosp(tok, "sdiv/udiv/mul")
        if not (w(0) == w(1) == w(2)):
            raise ValueError("mul register width mismatch")
        return mul(w(0), r(0), r(1), r(2))
    if op == "msub":
        for tok in t:
            _nosp(tok, "msub/madd")
        if not (w(0) == w(1) == w(2) == w(3)):
            raise ValueError("msub register width mismatch")
        return msub(w(0), r(0), r(1), r(2), r(3))
    if op == "madd":
        for tok in t:
            _nosp(tok, "msub/madd")
        if not (w(0) == w(1) == w(2) == w(3)):
            raise ValueError("madd register width mismatch")
        return madd(w(0), r(0), r(1), r(2), r(3))
    if op == "neg":
        for tok in (t[0], t[1]):
            _nosp(tok, "neg operand")
        if w(0) != w(1):
            raise ValueError("neg register width mismatch")
        return neg(w(0), r(0), r(1))
    if op == "lsl":
        for tok in (t[0], t[1]):
            _nosp(tok, "lsl operand")
        if reg(t[2]):
            _nosp(t[2], "lsl shift register")
        if w(0) != w(1):
            raise ValueError("lsl register width mismatch")
        if reg(t[2]):
            if not reg(t[2])[1] == w(0):
                raise ValueError("lsl register width mismatch")
            if len(t) > 3:
                raise ValueError("lsl takes exactly 3 operands")
            return lslv(w(0), r(0), r(1), r(2))
        if len(t) > 3:
            raise ValueError("lsl takes exactly 3 operands")
        if _parse_reg_shift(t[2]) is not None:
            raise ValueError("lsl immediate shift must be written as `#N`")
        return lsl_imm(w(0), r(0), r(1), shift(t[2]))
    if op == "lsr":
        for tok in (t[0], t[1]):
            _nosp(tok, "lsr operand")
        if reg(t[2]):
            _nosp(t[2], "lsr shift register")
        if w(0) != w(1):
            raise ValueError("lsr register width mismatch")
        if reg(t[2]):
            if not reg(t[2])[1] == w(0):
                raise ValueError("lsr register width mismatch")
            if len(t) > 3:
                raise ValueError("lsr takes exactly 3 operands")
            return lsrv(w(0), r(0), r(1), r(2))
        if len(t) > 3:
            raise ValueError("lsr takes exactly 3 operands")
        if _parse_reg_shift(t[2]) is not None:
            raise ValueError("lsr immediate shift must be written as `#N`")
        return lsr_imm(w(0), r(0), r(1), shift(t[2]))
    if op == "asr":
        for tok in (t[0], t[1]):
            _nosp(tok, "asr operand")
        if reg(t[2]):
            _nosp(t[2], "asr shift register")
        if w(0) != w(1):
            raise ValueError("asr register width mismatch")
        if reg(t[2]):
            if not reg(t[2])[1] == w(0):
                raise ValueError("asr register width mismatch")
            if len(t) > 3:
                raise ValueError("asr takes exactly 3 operands")
            return asrv(w(0), r(0), r(1), r(2))
        if len(t) > 3:
            raise ValueError("asr takes exactly 3 operands")
        if _parse_reg_shift(t[2]) is not None:
            raise ValueError("asr immediate shift must be written as `#N`")
        return asr_imm(w(0), r(0), r(1), shift(t[2]))
    if op == "sxtw":
        for tok in (t[0], t[1]):
            _nosp(tok, "sxtw operand")
        if not (reg(t[0])[1] and not reg(t[1])[1]):
            raise ValueError("sxtw requires an X destination and a W source")
        return sxtw(r(0), r(1))
    if op == "uxtw":
        for tok in (t[0], t[1]):
            _nosp(tok, "uxtw operand")
        if not (reg(t[0])[1] and not reg(t[1])[1]):
            raise ValueError("uxtw requires an X destination and a W source")
        return uxtw(r(0), r(1))
    if op == "adrp":
        _nosp(t[0], "adrp destination")
        rd = reg(t[0])
        if not rd[1]:
            raise ValueError("adrp requires an X destination")
        src = t[1]
        if src.endswith("@PAGE"):
            tgt = sym[src[:-5]]
            # ADRP is PC-relative: the 21-bit page delta is between the adrp
            # instruction's own page and the target page, NOT between the
            # image base and the target page.
            pc_page = (base + insn.off) >> 12
            page = (tgt >> 12) - pc_page
            return adrp(rd[0], page)
        v = imm(src)
        if v % 4096 != 0:
            raise ValueError("adrp literal must be a multiple of 4096 (page offset): %d" % v)
        return adrp(rd[0], v >> 12)
    raise ValueError("unsupported op %s" % op)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("usage: ore_asm.py <in.s> <out.bin> [base_addr] [--symbols]")
        sys.exit(1)
    base = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0x40000000
    img = assemble(sys.argv[1], base)
    if img is None:
        print("assemble failed")
        sys.exit(1)
    with open(sys.argv[2], "wb") as f:
        f.write(img)
    print("assembled %d bytes, base=0x%x" % (len(img), base))
    if "--symbols" in sys.argv:
        syms = sorted((k, v) for k, v in symbols.items())
        for name, addr in syms:
            print("symbol %s = 0x%x" % (name, addr))
