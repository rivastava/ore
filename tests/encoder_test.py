#!/usr/bin/env python3
"""encoder_test.py — validate the ORE AArch64 encoder (stdlib/encoder.ore)
against the macOS assembler (`as`), the known-good tooling.

Builds a driver from tests/enc_test.ore (which includes stdlib/encoder.ore)
under the SEED compiler (tools/ore.sh --stack, NO RUST REQUIRED), runs it,
and compares every encoded instruction word to the reference bytes produced
by `as` for the same instruction.

A missing prerequisite (seed build failure, as/ld absent) is a FAIL, never a
silent pass (FZ-TEST-003: skip must not count as PASS).

Usage: python3 tests/encoder_test.py
"""
import subprocess, sys, os, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ORE_SH = os.path.join(ROOT, "tools", "ore.sh")

# (label, bytes) — reference encodings verified against `as` (see enc_ref).
REF = {
    "movz x0,#0x41": 0xD2800820,
    "movk x1,#0x0": 0xF2800001,
    "add x2,x1,x0": 0x8B000022,
    "sub x3,x0,#1": 0xD1000403,
    "sub_reg x3,x0,x1": 0xCB010003,
    "ldr x4,[x1]": 0xF9400024,
    "str x4,[x1]": 0xF9000024,
    "ret": 0xD65F03C0,
    "movz w0,#5": 0x528000A0,
    "movz x1,#5,lsl#16": 0xD2A000A1,
    "movk w2,#0x1234": 0x72824682,
    "movn w3,#0": 0x12800003,
    "add w4,w5,#1": 0x110004A4,
    "sub w6,w7,#8": 0x510020E6,
    "ldrsw-ref x0,[x1,#8]": 0xF9400420,
    "cmp x0,#1": 0xF100041F,
    "cset x5,eq": 0x9A9F17E5,
    "and x6,x7,x8": 0x8A0800E6,
    "orr x9,x10,x11": 0xAA0B0149,
    "eor x12,x13,x14": 0xCA0E01AC,
    "sdiv x15,x16,x17": 0x9AD10E0F,
    "mul x18,x19,x20": 0x9B147E72,
    "neg x21,x22": 0xCB1603F5,
    "ldrb w27,[x1]": 0x3940003B,
    "strb w27,[x1]": 0x3900003B,
    "lsl x23,x24,#2": 0xD37EF717,
    "asr x25,x26,#3": 0x9343FF59,
    "stp x28,x29,[sp,#-16]!": 0xA9BF77FC,
    "ldp x28,x29,[sp]": 0xA94077FC,
    "ldp x28,x29,[sp],#16": 0xA8C177FC,
    "adrp x1, 0": 0x90000001,
    "adrp x2, 1": 0xB0000002,
    "adrp x3, -1": 0xF0FFFFE3,
    "adrp x4, 0x7FFFF": 0xF03FFFE4,
    "adrp x5, -0x7FFFF": 0xB0C00005,
    "cbnz x0": 0xB5000000,
    "b.eq": 0x54000000,
    "msub": 0x9B07A0C5,
    "blr x16": 0xD63F0200,
    "ldrh w0,[x1,#8]": 0x79401020,
    "strh w2,[x3,#10]": 0x79001462,
    "sxtb x0,w1": 0x93401C20,
    "sxtb w0,w1": 0x13001C20,
    "sxth x0,w1": 0x93403C20,
    "sxth w14,w15": 0x13003DEE,
    "uxtb w18,w19": 0x53001E72,
    "uxth w16,w17": 0x53003E30,
    "fadd d0,d1,d2": 0x1E622820,
    "fadd s0,s1,s2": 0x1E222820,
    "fsub d0,d1,d2": 0x1E623820,
    "fsub s20,s21,s22": 0x1E363AB4,
    "fmul d0,d1,d2": 0x1E620820,
    "fmul s23,s24,s25": 0x1E390B17,
    "fdiv d0,d1,d2": 0x1E621820,
    "fdiv s0,s1,s2": 0x1E221820,
    "fcmp d0,d1": 0x1E612000,
    "fcmp s0,s1": 0x1E212000,
    "fneg d0,d1": 0x1E614020,
    "fneg s0,s1": 0x1E214020,
    "fcvt d0,s0": 0x1E22C000,
    "fcvt s0,d0": 0x1E624000,
    "fcvtzs x0,d0": 0x9E780000,
    "fcvtzs w0,s0": 0x1E380000,
    "fcvtzs x6,s7": 0x9E3800E6,
    "fcvtzs w8,d9": 0x1E780128,
    "fcvtzu x0,d0": 0x9E790000,
    "fcvtzu w0,s0": 0x1E390000,
    "fcvtzu x10,s11": 0x9E39016A,
    "fcvtzu w12,d13": 0x1E7901AC,
    "scvtf d0,x1": 0x9E620020,
    "scvtf d0,w1": 0x1E620020,
    "scvtf s0,x1": 0x9E220020,
    "scvtf s2,w3": 0x1E220062,
    "ucvtf d0,x1": 0x9E630020,
    "ucvtf d0,w1": 0x1E630020,
    "ucvtf s0,w1": 0x1E230020,
    "ucvtf s4,x5": 0x9E2300A4,
}


def main():
    with tempfile.TemporaryDirectory() as d:
        s = os.path.join(d, "enc_test.s")
        # seed-driven build: no Rust oracle required. A failed build is a
        # gate FAIL (missing prerequisite), never a skip.
        r = subprocess.run([ORE_SH, "--stack",
                            os.path.join(ROOT, "tests", "enc_test.ore"), s],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: seed build of enc_test.ore FAILED (prerequisite missing?)\n{r.stderr[:400]}")
            return 1
        o = os.path.join(d, "enc_test.o")
        r = subprocess.run(["as", "-arch", "arm64", "-o", o, s], capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: as failed\n{r.stderr[:400]}")
            return 1
        b = os.path.join(d, "enc_test.bin")
        sdks = subprocess.run(["xcrun", "--sdk", "macosx", "--show-sdk-path"],
                              capture_output=True, text=True).stdout.strip()
        r = subprocess.run(["as", "-arch", "arm64", "-o", os.path.join(d, "shim.o"),
                                    os.path.join(ROOT, "tools", "free_raw_host.s")],
                                   capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: shim as failed\n{r.stderr[:200]}")
            return 1
        r = subprocess.run(["as", "-arch", "arm64", "-o", os.path.join(d, "vfs_host.o"),
                                    os.path.join(ROOT, "tools", "vfs_host.s")],
                                   capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: shim as failed\n{r.stderr[:200]}")
            return 1
        r = subprocess.run(["ld", "-arch", "arm64", "-platform_version", "macos", "26.0", "26.1",
                            "-e", "_start", "-o", b, o,
                            os.path.join(d, "shim.o"), os.path.join(d, "vfs_host.o"),
                            "-lSystem", "-syslibroot", sdks],
                           capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: ld failed\n{r.stderr[:400]}")
            return 1
        r = subprocess.run([b], capture_output=True, text=True)
        if r.returncode != 0:
            print(f"ENCODER-TEST: driver run failed rc={r.returncode}")
            return 1
        vals = {}
        cur = None
        for line in r.stdout.split("\n"):
            if line.startswith("ENC "):
                cur = line[4:].strip()
            elif cur and line.strip():
                vals[cur] = int(line.strip())
                cur = None
        ok = fail = 0
        for k, rv in REF.items():
            ev = vals.get(k)
            if ev is None:
                print(f"  MISSING {k}"); fail += 1; continue
            if ev == rv:
                ok += 1
            else:
                print(f"  FAIL {k}: enc=0x{ev:08x} ref=0x{rv:08x}"); fail += 1
        print(f"ENCODER-TEST: {ok} ok, {fail} fail")
        return 0 if fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
