#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# asm_ore_diff.sh — production-encoder differential gate (M10).
#
# The ORE assembler (stdlib/assembler.ore, invoked via tools/asm_ore.sh on the
# canonical construction path) must byte-match the trusted oracle
# (tools/ore_asm.py) on the REAL canonical corpus, not a toy subset:
#
#   kern.s   = loader + kernel + runtime
#   pt.s     = ORE-generated page tables
#   task.s   = compiler assembly + ramdisk blob + runtime
#
# plus focused boundary/regression cases covering the two root-caused defect
# classes (mov-immediate 64-bit wrap, text->data alignment padding) and
# deterministic-rejection behavior.
#
# This is a differential TEST ONLY. The authoritative construction path never
# consults tools/ore_asm.py; it is the oracle side of this gate.
#
# Usage: tools/asm_ore_diff.sh
# Exit 0 = green (all byte comparisons match), 1 = any mismatch.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF=machine/machine.conf
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-asmdf.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

ORACLE="python3 tools/ore_asm.py"
PROD="./tools/asm_ore.sh"
fails=0
ncase=0

# Both assemblers emit the same records then orebin.py materializes the prod
# side. Compare BINARY output and SORTED symbol lines.
cmp_two() { # $1 = label, $2 = in.s, $3 = base
    local label="$1" in="$2" base="$3"
    ncase=$((ncase+1))
    if ! $ORACLE "$in" "$SCRATCH/o.bin" "$base" --symbols > "$SCRATCH/o.syms" 2> "$SCRATCH/o.err"; then
        echo "ASM-ORE-DIFF-FAIL: $label oracle rejected an input the production encoder accepts" >&2
        cat "$SCRATCH/o.err" >&2
        fails=$((fails+1)); return
    fi
    if ! $PROD "$in" "$SCRATCH/p.bin" "$base" --symbols > "$SCRATCH/p.syms" 2> "$SCRATCH/p.err"; then
        echo "ASM-ORE-DIFF-FAIL: $label production encoder rejected an input the oracle accepts" >&2
        cat "$SCRATCH/p.err" >&2
        fails=$((fails+1)); return
    fi
    if ! cmp -s "$SCRATCH/o.bin" "$SCRATCH/p.bin"; then
        echo "ASM-ORE-DIFF-FAIL: $label binary mismatch" >&2
        cmp -l "$SCRATCH/o.bin" "$SCRATCH/p.bin" | head -5 >&2
        fails=$((fails+1)); return
    fi
    if ! diff -q <(grep '^symbol' "$SCRATCH/o.syms") <(grep '^symbol' "$SCRATCH/p.syms") >/dev/null; then
        echo "ASM-ORE-DIFF-FAIL: $label symbol mismatch" >&2
        diff <(grep '^symbol' "$SCRATCH/o.syms") <(grep '^symbol' "$SCRATCH/p.syms") | head -5 >&2
        fails=$((fails+1)); return
    fi
    echo "ASM-ORE-DIFF-OK: $label ($(wc -c < "$SCRATCH/o.bin" | tr -d ' ') bytes)"
}

reject_two() { # $1 = label, $2 = in.s, $3 = base
    local label="$1" in="$2" base="$3"
    ncase=$((ncase+1))
    $ORACLE "$in" "$SCRATCH/o.bin" "$base" > /dev/null 2>&1; local o=$?
    $PROD  "$in" "$SCRATCH/p.bin" "$base" > /dev/null 2>&1; local p=$?
    if [ "$o" -eq 0 ] || [ "$p" -eq 0 ]; then
        echo "ASM-ORE-DIFF-FAIL: $label must be REJECTED by both (oracle=$o prod=$p)" >&2
        fails=$((fails+1))
        return
    fi
    echo "ASM-ORE-DIFF-OK: $label rejects deterministically (oracle=$o prod=$p)"
}

# ---- real corpus ----
# kernel path: loader + kernel (with ORE lib) + runtime assembled at kernel_base.
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "ASM-ORE-DIFF-FAIL: kern.ore compile failed" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
KBASE=$(grep '^memory.kernel_base' "$CONF" | awk '{print $3}' | tr -d '\r')
cmp_two "kern.s" "$SCRATCH/kern.s" "$KBASE"
./tools/asm_ore.sh "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$KBASE" --symbols > "$SCRATCH/kern.syms" 2> "$SCRATCH/kern.asmerr" || {
    echo "ASM-ORE-DIFF-FAIL: kernel symbol assembly failed" >&2
    cat "$SCRATCH/kern.asmerr" >&2; exit 1; }

# task path: compiler assembly + ramdisk blob + runtime at task_base.
if ! ./tools/ore.sh stdlib/obec-ir.ore "$SCRATCH/compiler.s" 2> "$SCRATCH/compiler.err"; then
    echo "ASM-ORE-DIFF-FAIL: compiler assembly build failed" >&2
    exit 1
fi
sed 's/^_start:/_ore_task:/' "$SCRATCH/compiler.s" > "$SCRATCH/compiler.ren.s"
RAMDISK_ROOT=$(grep '^ramdisk.root' "$CONF" | awk '{print $3}' | tr -d '\r')
# task.argv -> argv0.. for the blob generator
TASK_ARGV=$(grep '^task.argv' "$CONF" | sed 's/^task.argv = //' | tr -d '\r')
python3 - "$SCRATCH/blobs.s" "$RAMDISK_ROOT" ${TASK_ARGV//,/ } > "$SCRATCH/blobsize" <<'PYEOF'
import sys, struct
root = sys.argv[2]
seen, files, queue = set(), [], [root]
while queue:
    f = queue.pop(0)
    if f in seen:
        continue
    seen.add(f); files.append(f)
    for line in open(f):
        line = line.strip()
        if line.startswith('#include "') and line.endswith('"'):
            dep = "stdlib/" + line[len('#include "'):-1]
            if dep not in seen:
                queue.append(dep)
buf = bytearray(struct.pack("<Q", len(files)))
for f in files:
    data = open(f, "rb").read(); name = f.encode()
    buf += struct.pack("<Q", len(name)) + name + struct.pack("<Q", len(data)) + data
out = [".section __DATA,__data", "_sources:"]
for i in range(0, len(buf), 8):
    out.append("    .byte " + " ".join(str(b) for b in buf[i:i+8].ljust(8, b"\x00")))
out.append("_task_argv:")
argv = sys.argv[3:]
for i in range(len(argv)):
    out.append("    .quad _argv%d" % i)
for i, a in enumerate(argv):
    out.append("_argv%d: .asciz \"%s\"" % (i, a))
out.append(".text")
open(sys.argv[1], "w").write("\n".join(out) + "\n")
print(len(buf))
PYEOF
[ -s "$SCRATCH/blobsize" ] || exit 1
# the task path carries the ORE-native task runtime (rt.ore compiled +
# arch leaves + machine bindings) instead of tests/ore_rt.s — the differential
# must cover the REAL canonical task image.
TASK_RT=$(./tools/make_task_runtime.sh "$CONF") || exit 1
# Canonical W^X composition (see tools/task_compose.sh): text prefix then one
# page-aligned writable region; blobs continue the writable region.
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/aod_t.txt" "$SCRATCH/aod_t.dat" \
    "$SCRATCH/compiler.ren.s" "$TASK_RT"
cat "$SCRATCH/blobs.s" >> "$SCRATCH/task.s"
TBASE=$(grep '^memory.task_base' "$CONF" | awk '{print $3}' | tr -d '\r')
cmp_two "task.s" "$SCRATCH/task.s" "$TBASE"

# page tables: ORE-generated, assembled at pt_base. Both split points are
# derived by the ORE driver from the composed task + kernel symbol tables
# (same rule as build_machine.sh, never guessed).
DRIVER=$(./tools/make_machine_driver.sh) || exit 1
./tools/asm_ore.sh "$SCRATCH/task.s" "$SCRATCH/task.bin" "$TBASE" --symbols > "$SCRATCH/task.syms" 2> "$SCRATCH/task.asmerr" || {
    echo "ASM-ORE-DIFF-FAIL: task symbol assembly failed" >&2
    cat "$SCRATCH/task.asmerr" >&2; exit 1; }
"$DRIVER" "$CONF" pagetables "$SCRATCH/task.syms" "$SCRATCH/kern.syms" > "$SCRATCH/pt.s" 2> "$SCRATCH/pt.err" || {
    echo "ASM-ORE-DIFF-FAIL: page-table generation failed" >&2
    cat "$SCRATCH/pt.err" >&2; exit 1; }
PTBASE=$(grep '^memory.pt_base' "$CONF" | awk '{print $3}' | tr -d '\r')
cmp_two "pt.s" "$SCRATCH/pt.s" "$PTBASE"

# ---- focused regression corpora ----
# R1: mov-immediate 64-bit wrap — ORE shifts wrap at 64, so `mov xN, #-1`
# must still encode as MOVN (0x92800000), never MOVZ #0 via (1<<64)==1.
cat > "$SCRATCH/reg1.s" <<'S'
.text
_start:
    mov x0, #-1
    mov x1, #-65536
    mov x2, #-0x100000000
    mov w3, #-1
    mov w4, #-32768
    mov x5, #0xFFFF
    mov x6, #0x10000
    mov x7, #0x12340000
    mov x8, #0xABCD000000000000
    mov x9, #0xFFFFFFFFFFFFFFFF
    b _end
_end:
    ret
S
cmp_two "reg1 mov-immediate (64-bit wrap)" "$SCRATCH/reg1.s" "0x40000000"

# R2: text->data alignment padding — the 8-byte pad between the last text
# word and the first .quad must be ZERO words (oracle parity), not NOPs.
cat > "$SCRATCH/reg2.s" <<'S'
.text
_start:
    mov x0, #1
    mov x1, #2
    mov x2, #3
    mov x3, #4
    mov x4, #5
    ret
.data
_val: .quad 0x1020304050607080
S
cmp_two "reg2 text->data alignment pad" "$SCRATCH/reg2.s" "0x40000000"

# R4 (T4.3a2): s-reg FP forms the backend emits — production == oracle.
cat > "$SCRATCH/reg4.s" <<'S'
.text
_start:
    fmov s0, w1
    fmov s17, w16
    fmov w2, s3
    fmov w16, s16
    fmov s5, s7
    ldr s0, [sp]
    ldr s1, [sp, #4]
    str s2, [sp, #8]
    ldr s3, [x29, #16]
    str s4, [x29, #20]
    ret
S
cmp_two "reg4 s-reg FP (fmov s/w/w/s/s-s, ldr/str s)" "$SCRATCH/reg4.s" "0x40000000"

# R5 (T4.3a2): vector moves the backend emits — production == oracle.
cat > "$SCRATCH/reg5.s" <<'S'
.text
_start:
    ld1 {v0.16b}, [x0]
    st1 {v1.16b}, [x2]
    ld1 {v30.16b}, [x16]
    movi v0.16b, #0
    dup v0.16b, w0
    dup v2.8h, w3
    dup v4.4s, w5
    dup v6.2d, x7
    dup v0.16b, v1.b[15]
    dup v2.4s, v3.s[3]
    dup v4.8h, v5.h[7]
    dup v6.2d, v7.d[1]
    ins v0.d[1], x1
    ins v2.s[3], w3
    ins v4.b[15], w5
    ins v6.h[7], w7
    tbl v0.16b, {v1.16b}, v2.16b
    tbl v22.16b, {v18.16b}, v30.16b
    smov x0, v1.b[15]
    smov x2, v3.h[7]
    smov x0, v1.s[3]
    umov w0, v1.b[0]
    umov w2, v3.h[7]
    umov w4, v5.s[3]
    umov x6, v7.d[1]
    ret
S
cmp_two "reg5 vector moves (ld1/st1/movi/dup/ins/tbl/smov/umov)" "$SCRATCH/reg5.s" "0x40000000"

# R6 (T4.3a2): vector ALU the backend emits — production == oracle.
cat > "$SCRATCH/reg6.s" <<'S'
.text
_start:
    add v0.16b, v1.16b, v2.16b
    add v0.2d, v1.2d, v2.2d
    sub v3.16b, v4.16b, v5.16b
    sub v3.4s, v4.4s, v5.4s
    mul v3.4s, v4.4s, v5.4s
    and v6.16b, v7.16b, v8.16b
    orr v6.16b, v7.16b, v8.16b
    eor v6.16b, v7.16b, v8.16b
    cmeq v0.4s, v1.4s, v2.4s
    cmgt v0.16b, v1.16b, v2.16b
    cmge v0.4s, v1.4s, v2.4s
    cmhi v0.16b, v1.16b, v2.16b
    cmhs v0.4s, v1.4s, v2.4s
    fcmeq v0.2d, v1.2d, v2.2d
    fcmgt v0.4s, v1.4s, v2.4s
    fcmge v0.2d, v1.2d, v2.2d
    fadd v0.4s, v1.4s, v2.4s
    fsub v3.4s, v4.4s, v5.4s
    fmul v3.4s, v4.4s, v5.4s
    fdiv v3.2d, v4.2d, v5.2d
    scvtf v0.4s, v1.4s
    ucvtf v0.2d, v1.2d
    fcvtzs v3.4s, v4.4s
    fcvtzu v3.2d, v4.2d
    shl v0.16b, v1.16b, #7
    shl v0.2d, v1.2d, #63
    sshr v2.4s, v3.4s, #1
    ushr v4.4s, v5.4s, #31
    sshl v0.16b, v1.16b, v2.16b
    ushl v0.16b, v1.16b, v2.16b
    urshl v0.16b, v1.16b, v2.16b
    srshl v0.16b, v1.16b, v2.16b
    ret
S
cmp_two "reg6 vector ALU (arith/compare/FP/cvt/shift)" "$SCRATCH/reg6.s" "0x40000000"

# R3: deterministic rejections — unresolved branch target and out-of-range
# branch and mov literal must be rejected identically by both.
cat > "$SCRATCH/neg1.s" <<'S'
.text
_start:
    bl _nowhere_defined_symbol
S
reject_two "neg1 unresolved branch target" "$SCRATCH/neg1.s" "0x40000000"

cat > "$SCRATCH/neg2.s" <<'S'
.text
_start:
    b 0x80400000
S
reject_two "neg2 out-of-range branch" "$SCRATCH/neg2.s" "0x40000000"

cat > "$SCRATCH/neg3.s" <<'S'
.text
_start:
    mov x0, #0x123456789ABCDEF0
S
reject_two "neg3 non-encodable mov literal" "$SCRATCH/neg3.s" "0x40000000"

cat > "$SCRATCH/neg4.s" <<'S'
.text
_start:
    fmov s0, x1
S
reject_two "neg4 fmov s needs W source" "$SCRATCH/neg4.s" "0x40000000"

cat > "$SCRATCH/neg5.s" <<'S'
.text
_start:
    ldr s0, [sp, #16384]
S
reject_two "neg5 s-reg offset out of range" "$SCRATCH/neg5.s" "0x40000000"

cat > "$SCRATCH/neg6.s" <<'S'
.text
_start:
    dup v0.16b, x0
S
reject_two "neg6 dup .16b needs W source" "$SCRATCH/neg6.s" "0x40000000"

cat > "$SCRATCH/neg7.s" <<'S'
.text
_start:
    ins v0.d[2], x1
S
reject_two "neg7 ins lane index out of range" "$SCRATCH/neg7.s" "0x40000000"

cat > "$SCRATCH/neg8.s" <<'S'
.text
_start:
    smov x0, v1.d[0]
S
reject_two "neg8 smov rejects D lane" "$SCRATCH/neg8.s" "0x40000000"

cat > "$SCRATCH/neg9.s" <<'S'
.text
_start:
    add v0.8h, v1.8h, v2.4s
S
reject_two "neg9 vector arrangement mismatch" "$SCRATCH/neg9.s" "0x40000000"

cat > "$SCRATCH/neg10.s" <<'S'
.text
_start:
    shl v0.16b, v1.16b, #8
S
reject_two "neg10 shl amount out of range" "$SCRATCH/neg10.s" "0x40000000"

# ---- M11.1.5: duplicate symbol definitions must be HARD ERRORS ----
# With statics now real system state, silent last-definition-wins is too
# dangerous. Every collision class — statics-generated data symbol vs data
# (d1), function-label vs label (d2), runtime/kernel symbol vs assembly label
# (d3), and a data symbol vs a function label (d4c, the cross-section case) —
# must be a deterministic hard error, identically in the production encoder
# and the oracle (one symbol namespace for text and data).

# d1: the same data slot defined twice.
cat > "$SCRATCH/d1.s" <<'S'
.text
_start:
    ret
.data
_cnt: .quad 5
_cnt: .quad 7
S
reject_two "d1 duplicate data symbol" "$SCRATCH/d1.s" "0x40000000"

# d2: the same function/assembly label defined twice.
cat > "$SCRATCH/d2.s" <<'S'
.text
_start:
    bl _helper
_dup:
    ret
_dup:
    ret
S
reject_two "d2 duplicate function label" "$SCRATCH/d2.s" "0x40000000"

# d3: a runtime/kernel symbol reused — the runtime defines _putchar as a data
# slot, and a task/extension label redefines it (the concatenated-sources
# collision the old last-wins would silently absorb).
cat > "$SCRATCH/d3.s" <<'S'
.data
_putchar: .quad 0
.text
_start:
    b _putchar
_putchar:
    ret
S
reject_two "d3 collision with a runtime/kernel symbol" "$SCRATCH/d3.s" "0x40000000"

# d4: a data symbol colliding with a text function label (cross-section).
cat > "$SCRATCH/d4.s" <<'S'
.text
_start:
    b _state
_state:
    ret
.data
_state: .quad 1
S
reject_two "d4 data symbol vs text label" "$SCRATCH/d4.s" "0x40000000"

# d5: a statics-generated data symbol colliding with a function symbol — the
# exact mixed namespace a static slot (_flag) and a function (_flag) would
# create.
cat > "$SCRATCH/d5.s" <<'S'
.text
_start:
    bl _flag
.data
_flag: .quad 0
.text
_flag:
    ret
S
reject_two "d5 static-generated data symbol vs function symbol" "$SCRATCH/d5.s" "0x40000000"

# the architecture leaves (stdlib/arch_aarch64.s) must encode
# byte-identically in both assemblers — they are the production authority for
# every svc/sysreg/barrier/MMIO primitive the ORE runtime will call.
cmp_two "arch_aarch64.s" "stdlib/arch_aarch64.s" "0x40000000"

if [ "$fails" -gt 0 ]; then
    echo "ASM-ORE-DIFF-FAIL: $fails of $ncase case(s) differ between the production encoder and oracle" >&2
    exit 1
fi
echo "ASM-ORE-DIFF-OK: $ncase cases byte-identical (production encoder == oracle)"
echo "asm_ore_diff: $ncase gates passed, 0 failed"
exit 0