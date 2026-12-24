#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_asm_families.sh — SOV-061 differential: every backend-emitted family
# the T1 assembler work adds (blr, ldrh/strh, FP arithmetic/convert/compare/
# neg, narrow extends) must byte-match host `as` on fixed snippets, and
# malformed forms must be rejected loudly by the production assembler.
#
# Builds the assembler from current stdlib/assembler.ore with the installed
# seed (single-file build, no full-seed rebuild needed).
set -u
cd "$(dirname "$0")/.." || exit 1

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/t1asmf.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
fail=0

if ! ./seed/obecir --stack stdlib/assembler.ore > "$SCRATCH/asm.s" 2>"$SCRATCH/asm.err"; then
    echo "ASM-FAMILIES FAIL: assembler.ore does not compile"; exit 1
fi
as -arch arm64 -o "$SCRATCH/asm.o" "$SCRATCH/asm.s" 2>/dev/null || { echo "ASM-FAMILIES FAIL: assembler as"; exit 1; }
as -arch arm64 -o "$SCRATCH/vfs.o" tools/vfs_host.s 2>/dev/null || exit 1
as -arch arm64 -o "$SCRATCH/fr.o" tools/free_raw_host.s 2>/dev/null || exit 1
ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/ore_asm" \
    "$SCRATCH/asm.o" "$SCRATCH/vfs.o" "$SCRATCH/fr.o" -lSystem -syslibroot "$SDKS" 2>/dev/null || { echo "ASM-FAMILIES FAIL: assembler ld"; exit 1; }

# one instruction per line; expected words verified against host `as`
cat > "$SCRATCH/case.s" <<'EOF'
    blr x16
    ldrh w0, [x1, #8]
    strh w2, [x3, #10]
    fadd d0, d1, d2
    fadd s0, s1, s2
    fsub d0, d1, d2
    fsub s20, s21, s22
    fmul d0, d1, d2
    fmul s23, s24, s25
    fdiv d0, d1, d2
    fdiv s0, s1, s2
    fcmp d0, d1
    fcmp s0, s1
    fneg d0, d1
    fneg s0, s1
    fcvt d0, s0
    fcvt s0, d0
    fmov s0, s1
    fmov d0, #0.0
    fmov s0, #0.0
    fcvtzs x0, d0
    fcvtzs w0, s0
    fcvtzs x6, s7
    fcvtzs w8, d9
    fcvtzu x0, d0
    fcvtzu w0, s0
    fcvtzu x10, s11
    fcvtzu w12, d13
    scvtf d0, x1
    scvtf d0, w1
    scvtf s0, x1
    scvtf s2, w3
    ucvtf d0, x1
    ucvtf d0, w1
    ucvtf s0, w1
    ucvtf s4, x5
    sxtb x0, w1
    sxtb w0, w1
    sxth x0, w1
    sxth w14, w15
    uxtb w18, w19
    uxth w16, w17
EOF
if ! "$SCRATCH/ore_asm" "$SCRATCH/case.s" 0x40000000 > "$SCRATCH/records" 2>"$SCRATCH/ore.err"; then
    echo "ASM-FAMILIES FAIL: production assembler rejected the corpus:"
    head -n 5 "$SCRATCH/ore.err"; exit 1
fi
if ! python3 tools/orebin.py "$SCRATCH/records" "$SCRATCH/out.bin" --syms "$SCRATCH/out.syms" 2>/dev/null; then
    echo "ASM-FAMILIES FAIL: orebin materialization"; exit 1
fi
# reference bytes from host `as` on the identical text
as -arch arm64 -o "$SCRATCH/ref.o" "$SCRATCH/case.s" 2>/dev/null || { echo "ASM-FAMILIES FAIL: host as"; exit 1; }
python3 - "$SCRATCH/out.bin" "$SCRATCH/ref.o" <<'PYEOF'
import subprocess, sys
body = open(sys.argv[1], 'rb').read()
ref = subprocess.run(['otool', '-t', sys.argv[2]], capture_output=True, text=True).stdout
words = []
for line in ref.splitlines():
    t = line.split()
    if len(t) < 2 or t[0] == 't.o:' or t[0].startswith('('):
        continue
    words.extend(t[1:])
refbytes = b''
for g in words:
    # otool prints each word MSB-first; memory order is little-endian.
    wb = bytes.fromhex(g)
    if len(wb) != 4:
        print("ASM-FAMILIES FAIL: bad otool group %r" % g)
        sys.exit(1)
    refbytes += wb[::-1]
n = len(body)
if refbytes[:n] != body:
    print(f"ASM-FAMILIES FAIL: byte mismatch ore={len(body)} ref={len(refbytes)}")
    for i, (a, b) in enumerate(zip(body, refbytes)):
        if a != b:
            print(f"  first diff at byte {i}: ore=0x{a:02x} ref=0x{b:02x}")
            break
    sys.exit(1)
print(f"ASM-FAMILIES PASS: {n} bytes byte-identical to host as")
PYEOF
[ $? -eq 0 ] || exit 1

# negatives: malformed forms must be rejected loudly (rc != 0)
neg() { # $1 = label, $2 = line
    echo "    $2" > "$SCRATCH/neg.s"
    if "$SCRATCH/ore_asm" "$SCRATCH/neg.s" 0x40000000 > /dev/null 2>&1; then
        echo "ASM-FAMILIES FAIL: negative accepted: $1 ($2)"; fail=1
    else
        echo "ASM-FAMILIES PASS (reject): $1"
    fi
}
neg "ldrh-odd" "ldrh w0, [x1, #7]"
neg "ldrh-huge" "ldrh w0, [x1, #8192]"
neg "strh-xdest" "strh x0, [x1, #8]"
neg "blr-sp" "blr sp"
neg "fadd-mixed" "fadd d0, s1, d2"
neg "fcmp-mixed" "fcmp d0, s1"
neg "fcvt-same" "fcvt d0, d0"
neg "fmov-badimm" "fmov d0, #1.0"
neg "sxtb-xsrc" "sxtb x0, x1"
neg "uxtb-xsrc" "uxtb x0, x1"

if [ "$fail" -ne 0 ]; then echo "ASM-FAMILIES FAIL"; exit 1; fi
echo "ASM-FAMILIES ALL PASS"

# Stage 2: real compiler output (closures, FP arithmetic/converts, narrow
# structs) must assemble through the production assembler with no
# "unsupported op" rejections. Byte-parity for PC-relative instructions
# (adrp/bl) is owned by layout self-consistency + the freestanding boot,
# not by host comparison (different image formats place data differently);
# per-instruction byte-parity is proven by stage 1 above.
if ! ./seed/obecir --backend reg tests/t1/asm_consumer.ore > "$SCRATCH/consumer.s" 2>"$SCRATCH/consumer.err"; then
    echo "ASM-FAMILIES FAIL: consumer does not compile"; exit 1
fi
cat "$SCRATCH/consumer.s" > "$SCRATCH/cons_full.s"
cat >> "$SCRATCH/cons_full.s" <<'EOF'
.globl _printf
_printf:
    ret
.globl _exit
_exit:
    ret
.globl _malloc
_malloc:
    ret
.globl _strlen
_strlen:
    ret
EOF
if ! "$SCRATCH/ore_asm" "$SCRATCH/cons_full.s" 0x40000000 > "$SCRATCH/records2" 2>"$SCRATCH/asm2.err"; then
    echo "ASM-FAMILIES FAIL: real compiler output rejected:"
    head -n 5 "$SCRATCH/asm2.err"; exit 1
fi
echo "ASM-FAMILIES PASS: real compiler output (closures/FP/narrow) assembles"
