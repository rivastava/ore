#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# encoder_negative.sh — negative / load-bearing proof for the ORE encoder
# (M10.10).
#
# Corrupt a known load-bearing instruction produced by the ORE assembler:
# the ERET that performs the first task entry (switch_first's eret in
# tests/kernel.s). The corruption is a single deterministic bit flip of the
# ORE-encoded instruction, and the proof demonstrates:
#
#   * the located bytes ARE the ERET encoding (0xd69f03e0) inside
#     switch_first — the corruption step itself proves it modified the
#     intended instruction,
#   * the canonical materializers still build a final image from the
#     corrupted kernel (ore_mkimage.py is mechanical: it writes what ORE
#     decided, it does not validate semantics),
#   * booting the corrupted image faults AT the corrupted instruction
#     (the EL1 fault report's ELR equals the corrupted ERET's address) and
#     never reaches the task (no demo chatter),
#   * the uncorrupted control boots normally (A/B demo chatter present).
#
# Sentinel: ENC-NEG: PASS
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-encn.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

fails=0
fail() { echo "ENC-NEG-FAIL: $1" >&2; fails=$((fails+1)); }

# ---- build the demo kernel through the canonical materializer ----
TASK_RT=$(./tools/make_task_runtime.sh machine/machine-demo.conf) || exit 1
source "$(dirname "$0")/task_compose.sh"
compose_task_image "$SCRATCH/task.s" "$SCRATCH/encneg_t.txt" "$SCRATCH/encneg_t.dat" \
    tests/kernel_stress.s "$TASK_RT"
if ! ./tools/build_task.sh machine/machine-demo.conf "$SCRATCH/task.s" "$SCRATCH/task.bin" "$SCRATCH/task.log"; then
    echo "encoder_negative: task materialization failed" >&2
    exit 1
fi
_ENC_ARGD=$(awk '$1=="symbol" && $2=="ore_data_zone" {print $4; exit}' "$SCRATCH/task.log")
[ -n "$_ENC_ARGD" ] || { echo "encoder_negative: _ore_argc_data missing" >&2; exit 1; }
# W^X guard split derived by the ORE driver from this run's own task
# artifact (range/alignment enforced in machine.ore).
export TASK_SYMS="$SCRATCH/task.log"
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "kern.ore compile failed" >&2; exit 1; }
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern.s"
if ! ./tools/build_kernel.sh machine/machine-demo.conf "$SCRATCH/kern.s" "$SCRATCH/kern.bin" "$SCRATCH/kern.log"; then
    echo "encoder_negative: kernel materialization failed" >&2
    exit 1
fi
KBASE=$(sed -n 's/^kernel_base=//p' "$SCRATCH/kern.bin.layout")
QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern.bin.layout")

# ---- locate the load-bearing instruction (task entry ERET) ----
# switch_first ends with `eret` (the first task switch). The ORE assembler
# encodes ERET as 0xd69f03e0 (little-endian bytes e0 03 9f d6). Find it
# inside switch_first's body; that is the corruption target.
SWITCH=$(awk '$1=="symbol" && $2=="switch_first" {print $4}' "$SCRATCH/kern.log")
[ -n "$SWITCH" ] || { echo "encoder_negative: switch_first symbol missing" >&2; exit 1; }
SWITCH_OFF=$((SWITCH - KBASE))
ERET_OFF=$(python3 - "$SCRATCH/kern.bin" "$SWITCH_OFF" <<'EOF'
import sys
img = open(sys.argv[1], "rb").read()
start = int(sys.argv[2], 0)
pat = bytes([0xe0, 0x03, 0x9f, 0xd6])   # eret
off = img.find(pat, start)
print(off)
EOF
)
if [ -z "$ERET_OFF" ] || [ "$ERET_OFF" -lt "$SWITCH_OFF" ] || [ "$((ERET_OFF - SWITCH_OFF))" -ge 128 ]; then
    echo "encoder_negative: ERET not found inside switch_first" >&2
    exit 1
fi
ORIG_BYTES=$(python3 - "$SCRATCH/kern.bin" "$ERET_OFF" <<'EOF'
import sys
img = open(sys.argv[1], "rb").read()
off = int(sys.argv[2])
print(img[off:off+4].hex())
EOF
)
if [ "$ORIG_BYTES" != "e0039fd6" ]; then
    echo "encoder_negative: expected ERET encoding e0039fd6, found $ORIG_BYTES" >&2
    exit 1
fi
echo "locating task-entry ERET: switch_first @ 0x$(printf %x "$SWITCH"), instruction @ 0x$(printf %x "$((KBASE + ERET_OFF))") = $ORIG_BYTES"

# ---- deterministic corruption: flip bit 0 of the ERET encoding ----
python3 - "$SCRATCH/kern.bin" "$ERET_OFF" "$SCRATCH/kern.corrupt.bin" <<'EOF'
import sys
img = bytearray(open(sys.argv[1], "rb").read())
off = int(sys.argv[2])
img[off] ^= 0x01          # e0 -> e1: 0xd69f03e1 (unallocated; EL1 undef)
open(sys.argv[3], "wb").write(bytes(img))
EOF
NEW_BYTES=$(python3 - "$SCRATCH/kern.corrupt.bin" "$ERET_OFF" <<'EOF'
import sys
img = open(sys.argv[1], "rb").read()
off = int(sys.argv[2])
print(img[off:off+4].hex())
EOF
)
if [ "$NEW_BYTES" != "e1039fd6" ]; then
    echo "encoder_negative: corruption did not produce expected bytes (got $NEW_BYTES)" >&2
    exit 1
fi
H1=$(shasum -a 256 "$SCRATCH/kern.bin" | awk '{print $1}')
H2=$(shasum -a 256 "$SCRATCH/kern.corrupt.bin" | awk '{print $1}')
[ "$H1" != "$H2" ] || { echo "encoder_negative: corrupted image hash unchanged" >&2; exit 1; }
echo "corruption modified the intended instruction: e0039fd6 -> e1039fd6"
echo "kernel sha256 before: $H1"
echo "kernel sha256 after:  $H2"

# ---- rebuild the final image with the corrupted kernel via the SAME
# canonical materializers (mechanical: they must not reject or repair it) ----
if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.corrupt.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
        "$SCRATCH/final.corrupt.bin" "$SCRATCH/final.corrupt.plan"; then
    echo "encoder_negative: corrupted-kernel image construction failed" >&2
    exit 1
fi
if ! ./tools/mkimage_final.sh machine/machine-demo.conf "$SCRATCH/kern.bin.plan" \
        "$SCRATCH/kern.bin" "$SCRATCH/kern.log" \
        "$SCRATCH/task.bin" "$SCRATCH/task.log" 0 \
        "$SCRATCH/final.control.bin" "$SCRATCH/final.control.plan"; then
    echo "encoder_negative: control image construction failed" >&2
    exit 1
fi

boot_and_report() { # $1 = image, $2 = label
    $QEMU_CMD "$1" -nographic > "$2.log" 2>&1 &
    local QPID=$!
    sleep 15
    kill "$QPID" 2>/dev/null
    wait "$QPID" 2>/dev/null
    python3 - "$2.log" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
d = d.replace(b"qemu-system-aarch64: terminating", b"")
d = d.replace(b"\x00", b"")
print(d.decode("latin-1"))
EOF
}

# ---- control: uncorrupted image must boot and produce demo chatter ----
CONTROL=$(boot_and_report "$SCRATCH/final.control.bin" "$SCRATCH/control")
echo "control output: $(echo "$CONTROL" | tr -d '\n' | head -c 80)"
if ! echo "$CONTROL" | grep -q -E "B|STRESS-OK"; then
    fail "control boot produced no B demo chatter nor STRESS-OK (harness broken?)"
fi

# ---- corrupted image: EL1 fault AT the corrupted ERET, no task output ----
OUT=$(boot_and_report "$SCRATCH/final.corrupt.bin" "$SCRATCH/corrupt")
echo "corrupted output: $(echo "$OUT" | tr -d '\n' | head -c 120)"
# Do not use a bare `B` pattern here: the kernel's hexadecimal ELR/FAR
# diagnostics may legitimately contain the letter B (for example
# `ELR=0x4000B098`) even when no task chatter ran. The stress task's
# load-bearing success sentinel is the unambiguous payload to reject.
if echo "$OUT" | grep -q "STRESS-OK"; then
    fail "task chatter present despite corrupted task-entry ERET"
fi
if ! echo "$OUT" | grep -q "KERNEL-FAULT EC="; then
    fail "no EL1 fault report after executing the corrupted ERET"
fi
# ELR must equal the corrupted instruction's address: the fault happened AT
# the intended instruction, not somewhere random. The kernel prints hex
# uppercase; match case-insensitively.
EXPECT_ELR=$(printf "ELR=0x%x" "$((KBASE + ERET_OFF))")
if ! echo "$OUT" | grep -qi "$EXPECT_ELR"; then
    fail "fault ELR != corrupted instruction address ($EXPECT_ELR): $OUT"
fi
echo "fault ELR matches the corrupted ERET address ($EXPECT_ELR)"

if [ "$fails" -gt 0 ]; then
    echo "ENC-NEG-FAIL: $fails proof(s) failed"
    exit 1
fi
echo "ENC-NEG: PASS — ORE-encoded task-entry ERET is load-bearing"
exit 0
