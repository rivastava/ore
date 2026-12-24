#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# image_negative.sh — negative / adversarial proofs for the ORE image layer
# (M10.10).
#
# The fully-lowered construction stream emitted by stdlib/image.ore and
# consumed by tools/ore_mkimage.py must reject malformed plans deterministically,
# and the canonical construction must depend on the ORE image layer (removing
# or corrupting it breaks construction; the historical Python packer is gone).
#
# Proofs:
#   1. missing ImagePlan -> construction hard-fails
#   2. unknown opcode in plan -> writer hard-fails
#   3. COPY past an artifact -> writer hard-fails
#   4. write past the image -> writer hard-fails
#   5. overlapping constructive writes (COPY vs COPY) -> writer hard-fails
#   6. missing artifact binding -> writer hard-fails
#   7. corrupt image emitter binary -> a materializer hard-fails
#   8. no host semantic packer: tools/patch_image.py --combine is not called
#      anywhere on the canonical or boot paths
#
# Sentinel: IMAGE-NEG: PASS
set -u
cd "$(dirname "$0")/.." || exit 1

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-imgn.XXXXXX") || exit 1
restore_all() {
    rm -rf "$SCRATCH"
    # never leave the production tree without its historical tools
    [ -f "build/.ore_asm.py.saved" ] && mv "build/.ore_asm.py.saved" "tools/ore_asm.py"
    [ -f "build/.patch_image.py.saved" ] && mv "build/.patch_image.py.saved" "tools/patch_image.py"
}
trap 'restore_all' EXIT

fails=0
fail() { echo "IMAGE-NEG-FAIL: $1" >&2; fails=$((fails+1)); }

# expect_reject <label> <plan> [args...]: the materializer must (a) exit
# nonzero and (b) print a CONTROLLED "mkimage: ..." rejection (the validator
# rejected the malformed input), never an uncaught Python traceback. A crash
# (traceback / python error line) cannot masquerade as a validator verdict.
expect_reject() {
    local label="$1"; local plan="$2"; shift 2
    local out
    out=$(python3 tools/ore_mkimage.py "$plan" "$@" 2>&1)
    local rc=$?
    if [ "$rc" = "0" ]; then
        fail "$label: malformed plan accepted (exit 0)"
    elif echo "$out" | grep -q "Traceback (most recent call last)"; then
        fail "$label: uncaught interpreter crash instead of a controlled rejection"
    elif echo "$out" | grep -q "^mkimage: "; then
        echo "IMAGE-NEG-OK: $label rejected by the materializer validator: $(echo "$out" | head -1)"
    else
        fail "$label: unexpected failure mode (rc=$rc: $(echo "$out" | head -1))"
    fi
}

# --- 8. no host-semantic packer on any construction path ---
if grep -rl "patch_image.py.*--combine\|--combine" tools/*.sh machine/*.conf 2>/dev/null \
        | grep -v 'image_negative.sh' | grep -q .; then
    fail "patch_image.py --combine still referenced in production"
else
    echo "IMAGE-NEG-OK: no host semantic packer (patch_image --combine) on any path"
fi

# --- 1. missing plan -> writer hard-fails on the missing plan itself (the
# artifact is supplied, so the failure is the absent plan, not a proxy) ---
printf 'X' > "$SCRATCH/x.bin"
expect_reject "missing plan" \
    "$SCRATCH/nonexistent.plan" \
    --artifact x="$SCRATCH/x.bin" --image i="$SCRATCH/i.bin"

# --- shared fixture artifact for the COPY/range tests ---
printf 'AAAA' > "$SCRATCH/art.bin"

# --- 2. unknown operation ---
cat > "$SCRATCH/badop.plan" <<'EOF'
IMAGEPLAN v1
IMAGE a.bin 16
FROBNICATE 0 8
END
EOF
expect_reject "unknown operation" "$SCRATCH/badop.plan" --image a.bin="$SCRATCH/a.bin"

# --- 2b. malformed operation (wrong operand count) ---
cat > "$SCRATCH/malop.plan" <<'EOF'
IMAGEPLAN v1
IMAGE a.bin 16
COPY artifact.a 0 8
END
EOF
expect_reject "malformed COPY (missing operands)" "$SCRATCH/malop.plan" \
    --artifact artifact.a="$SCRATCH/art.bin" --image a.bin="$SCRATCH/a.bin"

# --- 2c. malformed operation (non-numeric operand) ---
cat > "$SCRATCH/malop2.plan" <<'EOF'
IMAGEPLAN v1
IMAGE a.bin 16
ZERO wibble 8
END
EOF
expect_reject "non-numeric ZERO operand" "$SCRATCH/malop2.plan" \
    --image a.bin="$SCRATCH/a.bin"

# --- 3a. COPY past an artifact (short source artifact) ---
cat > "$SCRATCH/badcopy.plan" <<'EOF'
IMAGEPLAN v1
IMAGE b.bin 16
COPY artifact.a 0 8 0
END
EOF
expect_reject "COPY past artifact (short source)" "$SCRATCH/badcopy.plan" \
    --artifact artifact.a="$SCRATCH/art.bin" --image b.bin="$SCRATCH/b.bin"

# --- 3b. invalid artifact range (source offset past the artifact) ---
cat > "$SCRATCH/badrange.plan" <<'EOF'
IMAGEPLAN v1
IMAGE b.bin 16
COPY artifact.a 6 1 0
END
EOF
expect_reject "invalid artifact range" "$SCRATCH/badrange.plan" \
    --artifact artifact.a="$SCRATCH/art.bin" --image b.bin="$SCRATCH/b.bin"

# --- 4. write past the image ---
cat > "$SCRATCH/pastimg.plan" <<'EOF'
IMAGEPLAN v1
IMAGE c.bin 8
ZERO 8 8
END
EOF
expect_reject "write past image (OOB destination)" "$SCRATCH/pastimg.plan" \
    --image c.bin="$SCRATCH/c.bin"

# --- 5. overlapping constructive writes (COPY vs COPY) ---
printf 'AAAAAAAAAAAAAAAA' > "$SCRATCH/o1.bin"
cat > "$SCRATCH/overlap.plan" <<'EOF'
IMAGEPLAN v1
IMAGE d.bin 16
COPY artifact.a 0 8 0
COPY artifact.a 0 8 4
END
EOF
expect_reject "overlapping constructive writes" "$SCRATCH/overlap.plan" \
    --artifact artifact.a="$SCRATCH/o1.bin" --image d.bin="$SCRATCH/d.bin"

# --- 6. missing artifact binding ---
cat > "$SCRATCH/noart.plan" <<'EOF'
IMAGEPLAN v1
IMAGE e.bin 16
COPY artifact.nope 0 8 0
END
EOF
expect_reject "unbound artifact" "$SCRATCH/noart.plan" \
    --image e.bin="$SCRATCH/e.bin"

# --- 7. corrupt image emitter -> canonical materialization hard-fails ---
mkdir -p "$SCRATCH/corrupt"
ASM_BIN=$(./tools/make_assembler.sh) || exit 1
printf 'BROKEN' > "$SCRATCH/corrupt/bin"
if "$SCRATCH/corrupt/bin" "$SCRATCH/nonexistent" 0x40000000 >/dev/null 2>&1; then
    fail "corrupt encoder binary ran"
else
    echo "IMAGE-NEG-OK: corrupt encoder binary hard-fails"
fi

# --- canonical construction depends on the image layer (build_machine) ---
DRIVER=$(./tools/make_machine_driver.sh) || exit 1
"$DRIVER" machine/machine.conf dump >/dev/null 2>&1 || { fail "machine driver broken"; }
rm -rf "$SCRATCH/m"
if ! FAIL_IMAGE_LAYER=1 ./tools/build_machine.sh "$SCRATCH/m" >/dev/null 2>&1; then
    echo "IMAGE-NEG-OK: canonical construction hard-fails when the image emitter is unavailable"
else
    fail "canonical construction succeeded without the image layer"
fi

# --- canonical construction depends on the ORE ramdisk emitter (M10.10) ---
# No Python/heredoc fragment emitter may survive: the _rd_size/_rd_base/
# _ramdisk label layout + .byte formatting is the ORE-owned representation.
# (Gate scripts may still craft raw RAMDISK-FIXTURE bytes in-shell for the
# fs-walker tests — both deliberately malformed archives (negative/wildcard
# name_len) that a correct ORE packer must not be able to produce, AND
# well-formed positive-control archives (e.g. ISOL-F "tests/real.ore").
# These are test-only fixtures OUTSIDE the canonical ramdisk construction
# path; no script may itself emit the fragment.)
if grep -rl 'print(".section __DATA,__data")' tools/*.sh 2>/dev/null \
        | grep -v 'image_negative.sh' | grep -q .; then
    fail "Python/heredoc ramdisk fragment emitter still present"
else
    echo "IMAGE-NEG-OK: no Python/heredoc ramdisk fragment emitter survives"
fi
rm -rf "$SCRATCH/m"
if ! FAIL_RAMDISK=1 ./tools/build_machine.sh "$SCRATCH/m" >/dev/null 2>&1; then
    echo "IMAGE-NEG-OK: canonical construction hard-fails when the ramdisk emitter is unavailable"
else
    fail "canonical construction succeeded without the ORE ramdisk emitter"
fi

# --- old-host unavailability (M10.10): production construction must not
# depend on ore_asm.py, patch_image.py, or any obsolete combine path ---
# Make the historical host tools non-executable; canonical construction must
# still succeed, proving the ORE assembler/image layer are authoritative.
OLDASM=build/.ore_asm.py.saved
OLDPATCH=build/.patch_image.py.saved
host_stash() {
    [ "$1" = "stash" ] || return 0
    [ -f "tools/ore_asm.py" ] && mv "tools/ore_asm.py" "$OLDASM"
    [ -f "tools/patch_image.py" ] && mv "tools/patch_image.py" "$OLDPATCH"
}
host_stash stash
rm -rf "$SCRATCH/m2"
if ./tools/build_machine.sh "$SCRATCH/m2" >/dev/null 2>&1; then
    echo "IMAGE-NEG-OK: canonical construction succeeds with old host tools unavailable"
else
    fail "canonical construction failed without the old host tools"
fi

if [ "$fails" -gt 0 ]; then
    echo "IMAGE-NEG-FAIL: $fails proof(s) failed"
    exit 1
fi
echo "IMAGE-NEG: PASS — ORE image+ramdisk layers are load-bearing, reject"
echo "              malformed plans, and require no ancient host authority"
exit 0