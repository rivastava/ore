#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Temporary, out-of-tree S3 ownership ablations.  No mutation is made to the
# working tree: every weakened compiler is built in a private scratch copy by
# the committed ORE seed and is discarded with the scratch directory.
set -u
set -o pipefail

cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
ORE_USE_S2_CHECK=0
export ORE_USE_S2_CHECK
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-s3-ablation.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
fails=0
passes=0

prepare() {
    local name="$1"
    local root="$SCRATCH/$name"
    mkdir -p "$root/stdlib"
    cp stdlib/*.ore "$root/stdlib/"
    printf '%s\n' "$root"
}

build_ablated() {
    local name="$1"
    local root="$SCRATCH/$name"
    local asm="$root/obec-ir.s"
    local obj="$root/obec-ir.o"
    local bin="$root/obec-ir.bin"
    local sdk
    "$SEED" --backend reg "$root/stdlib/obec-ir.ore" >"$asm" 2>"$root/build.err" || return 1
    as -arch arm64 -o "$obj" "$asm" 2>"$root/build.err" || return 1
    as -arch arm64 -o "$root/shim.o" tools/free_raw_host.s 2>"$root/build.err" || return 1
    as -arch arm64 -o "$root/vfs_host.o" tools/vfs_host.s 2>"$root/build.err" || return 1
    sdk=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
    [ -n "$sdk" ] || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$bin" "$obj" "$root/shim.o" "$root/vfs_host.o" -lSystem -syslibroot "$sdk" 2>"$root/build.err" || return 1
    chmod +x "$bin"
}

candidate_compile() {
    local name="$1"
    local probe="$2"
    local root="$SCRATCH/$name"
    "$root/obec-ir.bin" --backend reg "$probe" \
        >"$root/probe.s" 2>"$root/probe.err"
}

candidate_run() {
    local name="$1"
    local probe="$2"
    local root="$SCRATCH/$name"
    local sdk
    candidate_compile "$name" "$probe" || return 1
    as -arch arm64 -o "$root/probe.o" "$root/probe.s" 2>"$root/probe.err" || return 1
    sdk=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
    [ -n "$sdk" ] || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$root/probe.bin" "$root/probe.o" "$root/shim.o" "$root/vfs_host.o" -lSystem -syslibroot "$sdk" 2>"$root/probe.err" || return 1
    "$root/probe.bin" >"$root/probe.out" 2>"$root/probe.err"
}

expect_accept() {
    local label="$1"
    local name="$2"
    local probe="$3"
    if candidate_compile "$name" "$probe"; then
        printf '[OK]   ablation %s weakens the boundary\n' "$label"
        passes=$((passes + 1))
    else
        printf '[FAIL] ablation %s still rejects the probe\n' "$label"
        sed -n '1,5p' "$SCRATCH/$name/probe.err"
        fails=$((fails + 1))
    fi
}

expect_reject() {
    local label="$1"
    local name="$2"
    local probe="$3"
    if candidate_compile "$name" "$probe"; then
        printf '[FAIL] ablation %s did not disable the load-bearing mechanism\n' "$label"
        fails=$((fails + 1))
    else
        printf '[OK]   ablation %s disables the real consumer\n' "$label"
        passes=$((passes + 1))
    fi
}

expect_changed() {
    local label="$1"
    local name="$2"
    local probe="$3"
    local expected="$4"
    if candidate_run "$name" "$probe" && ! diff -q "$SCRATCH/$name/probe.out" "$expected" >/dev/null 2>&1; then
        printf '[OK]   ablation %s changes observable semantics\n' "$label"
        passes=$((passes + 1))
    else
        printf '[FAIL] ablation %s left observable semantics unchanged\n' "$label"
        sed -n '1,8p' "$SCRATCH/$name/probe.err"
        fails=$((fails + 1))
    fi
}

expect_break() {
    local label="$1"
    local name="$2"
    local probe="$3"
    local expected="$4"
    if ! candidate_compile "$name" "$probe"; then
        printf '[OK]   ablation %s breaks the collision boundary\n' "$label"
        passes=$((passes + 1))
    elif candidate_run "$name" "$probe" && ! diff -q "$SCRATCH/$name/probe.out" "$expected" >/dev/null 2>&1; then
        printf '[OK]   ablation %s changes observable semantics\n' "$label"
        passes=$((passes + 1))
    else
        printf '[FAIL] ablation %s left the collision proof intact\n' "$label"
        fails=$((fails + 1))
    fi
}

# Generic specialization: forcing the specialization guard to fire makes the
# real generic consumer fail, proving the consumer is not textual decoration.
name=generic-off
prepare "$name" >/dev/null
perl -0pi -e 's/g_specialize_depth >= 64 \|\| g_specialize_count >= 256/g_specialize_depth >= 0/' "$SCRATCH/$name/stdlib/lower.ore"
if build_ablated "$name"; then expect_reject generic-specialization "$name" tests/cases/s3-r2-generics.ore; else printf '[FAIL] build generic ablation\n'; fails=$((fails + 1)); fi

# Closure lifetime/escape check.
name=closure-escape-off
prepare "$name" >/dev/null
perl -0pi -e 's/expr_has_borrowed_capture\(e\) == 1/0 == 1/g' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept closure-escape "$name" tests/errors/s3-r3-closure-escape.ore; else printf '[FAIL] build closure ablation\n'; fails=$((fails + 1)); fi

# Trait conformance/coherence validator.
name=trait-off
prepare "$name" >/dev/null
perl -0pi -e 's/    return errors;\n}/    return 0;\n}/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept trait-coherence "$name" tests/errors/s3-r4-duplicate-impl.ore; else printf '[FAIL] build trait ablation\n'; fails=$((fails + 1)); fi

# Canonical owner identity: make method_find ignore owner type and compare the
# output of the same-name A/B metamorphic program with its golden output.
name=method-identity-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(cur\.ownerTy == ownerTy\) \{/if (1 == 1) {/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_break method-identity "$name" tests/cases/s3-r5-method-identity.ore tests/cases/s3-r5-method-identity.expected; else printf '[FAIL] build method ablation\n'; fails=$((fails + 1)); fi

# Exhaustiveness.
name=match-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(wildcard == 0 && ed != null\) \{/if (0 == 1) {/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept match-exhaustiveness "$name" tests/errors/s3-r6-non-exhaustive.ore; else printf '[FAIL] build match ablation\n'; fails=$((fails + 1)); fi

# Loop-borrow enforcement. The loop lane (tag==7) and the plain-assign lane
# (tag==0) are two layers over the same class: a body mutation of a value
# borrowed across the backedge. Neutralize BOTH so the probe isolates the
# loop lane; with only tag==7 off the assign lane still rejects and the
# ablation would prove nothing.
name=iteration-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(tag == 7\) \{\n        var body = SNop;/if (0 == 1) {\n        var body = SNop;/' "$SCRATCH/$name/stdlib/front.ore"
perl -0pi -e 's/if \(tag == 0\) \{\n        var n = "";\n        var assignRhs = ENull;/if (0 == 1) {\n        var n = "";\n        var assignRhs = ENull;/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept iteration-borrow "$name" tests/errors/s3-r7-loopmut-borrow.ore; else printf '[FAIL] build iteration ablation\n'; fails=$((fails + 1)); fi

# Result propagation: invert the lowering boundary so a real valid ? consumer
# becomes unlowerable.
name=result-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(c\.ret != inner_pair\.ty\) \{/if (c.ret == inner_pair.ty) {/' "$SCRATCH/$name/stdlib/lower.ore"
if build_ablated "$name"; then expect_reject result-propagation "$name" tests/cases/s3-r8-cleanup-error.ore; else printf '[FAIL] build result ablation\n'; fails=$((fails + 1)); fi

# Module visibility is enforced by the identity-bearing frontend call path.
name=module-visibility-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(forced_sig\.is_pub == 0\) \{/if (0 == 1) {/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept module-visibility "$name" tests/errors/s3-r9-private-module.ore; else printf '[FAIL] build module ablation\n'; fails=$((fails + 1)); fi

# Module identity is load-bearing: bypassing the exact ModuleId/local DeclId
# lookup must break a valid qualified consumer rather than falling back to a
# plausible name-based call.
name=module-identity-off
prepare "$name" >/dev/null
perl -0pi -e 's/(fn module_fn_by_identity\(fns: ptr<FnSig>, module_id: int, local_decl_id: int\) -> ptr<FnSig> \{)/$1\n    return null;/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_break module-identity "$name" tests/cases/s3-r9-collision.ore tests/cases/s3-r9-collision.expected; else printf '[FAIL] build module identity ablation\n'; fails=$((fails + 1)); fi

# Hermetic const restriction.
name=comptime-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(okv\[0\] == 0 \|\| kind_ok == 0\) \{/if (0 == 1) {/' "$SCRATCH/$name/stdlib/front.ore"
if build_ablated "$name"; then expect_accept comptime-hermetic "$name" tests/errors/s3-r10-ambient.ore; else printf '[FAIL] build comptime ablation\n'; fails=$((fails + 1)); fi

# Foreign signature/layout barrier: remove the source call mismatch and make
# the IR reference check permissive in the temporary compiler only.
name=ffi-boundary-off
prepare "$name" >/dev/null
perl -0pi -e 's/if \(!arg_ok\) \{/if (0 == 1) {/' "$SCRATCH/$name/stdlib/front.ore"
perl -0pi -e 's/(fn ref_type_compatible\(a: int, ae: int, b: int, be: int\) -> bool \{\n)/$1    return true;\n/' "$SCRATCH/$name/stdlib/ir.ore"
if build_ablated "$name"; then expect_accept ffi-boundary "$name" tests/errors/s3-r11-wrong-callback.ore; else printf '[FAIL] build ffi ablation\n'; fails=$((fails + 1)); fi

if [ "$fails" -eq 0 ]; then
    printf 'S3 ABLATION: PASS (%d checks)\n' "$passes"
    exit 0
fi
printf 'S3 ABLATION: FAIL (%d failed, %d passed)\n' "$fails" "$passes"
exit 1
