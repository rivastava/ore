#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Mandatory ORE-native S3 corpus gate. Whole-machine construction is a final
# frozen-head proof and is intentionally outside this script.
set -u
set -o pipefail

cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
ORE_USE_S2_CHECK=0
export ORE_USE_S2_CHECK
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-s3-gate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf '[OK]   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '[FAIL] %s\n' "$1"; }

run_positive() {
    local file="$1"
    local name
    name=$(basename "$file" .ore)
    local out="$SCRATCH/$name.out"
    local err="$SCRATCH/$name.err"
    local rc=0
    "$ORE" --run "$file" >"$out" 2>"$err" || rc=$?
    local expected="${file%.ore}.expected"
    if [ "$rc" -eq 0 ] && [ -f "$expected" ] && diff -q "$out" "$expected" >/dev/null 2>&1; then
        ok "$name"
    else
        bad "$name (rc=$rc)"
        sed -n '1,8p' "$err"
        if [ -f "$expected" ]; then diff "$out" "$expected" | sed -n '1,8p'; fi
    fi
}

run_stack_positive() {
    local file="$1"
    local name
    name=$(basename "$file" .ore)
    local asm="$SCRATCH/stack-$name.s"
    local obj="$SCRATCH/stack-$name.o"
    local bin="$SCRATCH/stack-$name.bin"
    local out="$SCRATCH/stack-$name.out"
    local err="$SCRATCH/stack-$name.err"
    local rc=0
    "$ORE" --stack "$file" "$asm" >"$SCRATCH/stack-$name.compile" 2>"$err" || rc=$?
    if [ "$rc" -eq 0 ]; then as -arch arm64 -o "$obj" "$asm" 2>>"$err" || rc=$?; fi
    if [ "$rc" -eq 0 ]; then as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$err" || rc=$?; fi
    if [ "$rc" -eq 0 ]; then as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>>"$err" || rc=$?; fi
    if [ "$rc" -eq 0 ]; then
        local sdk
        sdk=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
        ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
            -o "$bin" "$obj" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$sdk" 2>>"$err" || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then chmod +x "$bin"; "$bin" >"$out" 2>>"$err" || rc=$?; fi
    local expected="${file%.ore}.expected"
    if [ "$rc" -eq 0 ] && diff -q "$out" "$expected" >/dev/null 2>&1; then
        ok "$name stack large-offset native call"
    else
        bad "$name stack large-offset native call (rc=$rc)"
        sed -n '1,8p' "$err"
        if [ -f "$expected" ]; then diff "$out" "$expected" | sed -n '1,8p'; fi
    fi
}

run_negative() {
    local file="$1"
    local name
    name=$(basename "$file" .ore)
    local out="$SCRATCH/negative-$name.s"
    local err="$SCRATCH/negative-$name.err"
    local rc=0
    "$ORE" --stack "$file" "$out" >"$SCRATCH/negative-$name.stack" 2>"$err" || rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "$name accepted by stack path"
        return
    fi
    rc=0
    "$ORE" --noopt "$file" "$out" >"$SCRATCH/negative-$name.reg" 2>>"$err" || rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "$name accepted by noopt path"
    else
        ok "$name rejects"
    fi
}

run_ffi() {
    local name=s3-r11-ffi
    local asm="$SCRATCH/$name.s"
    local out="$SCRATCH/$name.out"
    local err="$SCRATCH/$name.err"
    local rc=0
    "$ORE" --asm tests/ffi/$name.ore >"$asm" 2>"$err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        bad "$name compile (rc=$rc)"
        sed -n '1,12p' "$err"
        return
    fi
    if ! as -arch arm64 -o "$SCRATCH/$name.o" "$asm" 2>"$err"; then
        bad "$name assemble"
        sed -n '1,12p' "$err"
        return
    fi
    if ! as -arch arm64 -o "$SCRATCH/s3-foreign.o" tests/ffi/s3_foreign.s 2>"$err"; then
        bad "$name foreign helper assemble"
        sed -n '1,12p' "$err"
        return
    fi
    local sdk
    sdk=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
    if ! as -arch arm64 -o "$SCRATCH/shim2.o" tools/free_raw_host.s 2>"$err"; then
        bad "$name link"
        return
    fi
    if ! as -arch arm64 -o "$SCRATCH/vfs_host2.o" tools/vfs_host.s 2>"$err"; then
        bad "$name link"
        return
    fi
    if [ -z "$sdk" ] || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/$name.bin" "$SCRATCH/$name.o" "$SCRATCH/s3-foreign.o" "$SCRATCH/shim2.o" "$SCRATCH/vfs_host2.o" \
        -lSystem -syslibroot "$sdk" 2>"$err"; then
        bad "$name link"
        sed -n '1,12p' "$err"
        return
    fi
    if "$SCRATCH/$name.bin" >"$out" 2>"$err" && diff -q "$out" tests/ffi/$name.expected >/dev/null 2>&1; then
        ok "$name native foreign callback/aggregate"
    else
        bad "$name native execution"
        sed -n '1,12p' "$err"
        diff "$out" tests/ffi/$name.expected | sed -n '1,8p'
    fi
}

positives=(
    tests/cases/s3-r2-generics.ore
    tests/cases/s3-r2-generic-pointer.ore
    tests/cases/s3-r2-nominal.ore
    tests/cases/s3-r2-value-generic.ore
    tests/cases/s3-r2-generic-renamed.ore
    tests/cases/s3-r3-nonint.ore
    tests/cases/s3-r3-mutable-capture.ore
    tests/cases/s3-r3-shared-capture.ore
    tests/cases/s3-r3-aggregate-capture.ore
    tests/cases/s3-r3-closure-call.ore
    tests/cases/s3-r3-large-closure-call.ore
    tests/cases/s3-r3-direct-fnptr.ore
    tests/cases/s3-r4-bound.ore
    tests/cases/s3-r4-generated-witness.ore
    tests/cases/s3-r4-dynamic.ore
    tests/cases/s3-r5-method-identity.ore
    tests/cases/s3-r5-receivers.ore
    tests/cases/s3-r5-visibility.ore
    tests/cases/s3-r5-destroy.ore
    tests/cases/s3-r6-generic-layout.ore
    tests/cases/s3-r6-generic-option.ore
    tests/cases/s3-r6-alias-newtype.ore
    tests/cases/s3-r6-tuple.ore
    tests/cases/s3-r7-generic-slice.ore
    tests/cases/s3-r7-slice-iteration.ore
    tests/cases/s3-r7-range-mutable.ore
    tests/cases/s3-r7-iteration-control.ore
    tests/cases/s3-r8-try.ore
    tests/cases/s3-r8-generic-result.ore
    tests/cases/s3-r8-cleanup-error.ore
    tests/cases/s3-r9-modules.ore
    tests/cases/s3-r9-modules-order.ore
    tests/cases/s3-r9-module-alias.ore
    tests/cases/s3-r9-relocated-a.ore
    tests/cases/s3-r9-relocated-b.ore
    tests/cases/s3-r9-internal.ore
    tests/cases/s3-r9-collision.ore
    tests/cases/s3-r9-function-value.ore
    tests/cases/s3-r9-namespaces.ore
    tests/cases/s3-r9-namespaces-legacy.ore
    tests/cases/s3-r10-const.ore
    tests/cases/generics.ore
    tests/cases/closures.ore
    tests/cases/closure-loop.ore
    tests/cases/closure-state.ore
    tests/cases/identity-rename.ore
    tests/cases/identity-rename2.ore
    tests/cases/identity-reorder.ore
    tests/cases/identity-reorder2.ore
    tests/cases/functions.ore
    tests/cases/ffi.ore
    tests/cases/ffi2.ore
    tests/cases/linked-list.ore
    tests/s3_composition.ore
)

for file in "${positives[@]}"; do
    run_positive "$file"
done
run_stack_positive tests/cases/s3-r3-large-closure-call.ore

identity_cases=(
    tests/cases/identity-rename.ore
    tests/cases/identity-rename2.ore
    tests/cases/identity-reorder.ore
    tests/cases/identity-reorder2.ore
)
identity_ok=1
for file in "${identity_cases[@]}"; do
    name=$(basename "$file" .ore)
    if ! diff -q "$SCRATCH/$name.out" "$SCRATCH/identity-rename.out" >/dev/null 2>&1; then
        identity_ok=0
    fi
done
if [ "$identity_ok" -eq 1 ]; then
    ok "identity metamorphic: generic-parameter rename and unrelated declaration reorder"
else
    bad "identity metamorphic: generic-parameter rename and unrelated declaration reorder"
fi
run_ffi

negatives=(
    tests/errors/s3-r2-runaway.ore
    tests/errors/s3-r3-overlapping-capture.ore
    tests/errors/s3-r3-closure-escape.ore
    tests/errors/s3-r4-bound-missing.ore
    tests/errors/s3-r4-duplicate-impl.ore
    tests/errors/s3-r4-wrong-witness.ore
    tests/errors/s3-r5-private-field.ore
    tests/errors/s3-r5-private-method.ore
    tests/errors/s3-r5-immutable-receiver.ore
    tests/errors/s3-r5-shared-mutation.ore
    tests/errors/s3-r5-double-destroy.ore
    tests/errors/s3-r7-invalid-iterator-borrow.ore
    tests/errors/s3-r6-non-exhaustive.ore
    tests/errors/s3-r6-alias-unknown.ore
    tests/errors/s3-r6-tuple-field.ore
    tests/errors/s3-r8-wrong-return.ore
    tests/errors/s3-r9-private-module.ore
    tests/errors/s3-r9-missing-module.ore
    tests/errors/s3-r9-cycle.ore
    tests/errors/s3-r9-duplicate-identity.ore
    tests/errors/s3-r9-unknown-qualified.ore
    tests/errors/s3-r9-private-type.ore
    tests/errors/s3-r9-private-value.ore
    tests/errors/s3-r9-impossible-identity.ore
    tests/errors/s3-r10-ambient.ore
    tests/errors/s3-r10-const-assign.ore
    tests/errors/s3-r10-const-divzero.ore
    tests/errors/s3-r11-wrong-callback.ore
    tests/errors/s3-r11-wrong-layout.ore
    tests/errors/s3-r11-foreign-unwind.ore
)

for file in "${negatives[@]}"; do
    run_negative "$file"
done

if ./tools/s3_r9_gate.sh >"$SCRATCH/r9.out" 2>&1; then
    ok "R9 semantic ModuleId/local DeclId boundary"
else
    bad "R9 semantic ModuleId/local DeclId boundary"
    tail -24 "$SCRATCH/r9.out"
fi

if ./tools/s3_ablation.sh >"$SCRATCH/ablation.out" 2>&1; then
    ok "load-bearing S3 ablations"
else
    bad "load-bearing S3 ablations"
    tail -20 "$SCRATCH/ablation.out"
fi

for name in closures generics ffi ffi2 functions linked-list closure-loop closure-state identity-rename identity-rename2 identity-reorder identity-reorder2; do
    if grep -Eq "^SKIP_CASES=.*(^| )$name( |\")" test.sh; then
        bad "S3-owned skip remains: $name"
    fi
done

ok "mandatory S3 gate is seed/ORE-only"

if [ "$fail" -eq 0 ]; then
    printf 'S3 GATE: PASS (%d checks)\n' "$pass"
    exit 0
fi
printf 'S3 GATE: FAIL (%d failed, %d passed)\n' "$fail" "$pass"
exit 1
