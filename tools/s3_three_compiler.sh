#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Three-generation S3 proof: committed seed -> ORE-built M1 -> M1-built M2.
# This is a language/self-host proof only; the whole-machine loop is reserved
# for final frozen-head closure.
set -u
set -o pipefail

cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
ORE_USE_S2_CHECK=0
export ORE_USE_S2_CHECK
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-s3-three.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
fails=0
passes=0

ok() { passes=$((passes + 1)); printf '[OK]   %s\n' "$1"; }
bad() { fails=$((fails + 1)); printf '[FAIL] %s\n' "$1"; }

sdk=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
if [ -z "$sdk" ]; then
    echo "S3 THREE: missing macOS SDK" >&2
    exit 1
fi

if ./tools/ore.sh --asm stdlib/obec-ir.ore >"$SCRATCH/m1.s" 2>"$SCRATCH/build.err" \
   && as -arch arm64 -o "$SCRATCH/m1.o" "$SCRATCH/m1.s" 2>>"$SCRATCH/build.err" \
   && as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$SCRATCH/build.err" \
   && as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>>"$SCRATCH/build.err" \
   && ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
      -o "$SCRATCH/m1.bin" "$SCRATCH/m1.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$sdk" 2>>"$SCRATCH/build.err"; then
    chmod +x "$SCRATCH/m1.bin"
    ok "seed builds M1 driver"
else
    bad "seed builds M1 driver"
    sed -n '1,20p' "$SCRATCH/build.err"
    exit 1
fi

if "$SCRATCH/m1.bin" --backend reg stdlib/obec-ir.ore >"$SCRATCH/m2.s" 2>"$SCRATCH/m2.err" \
   && cmp -s "$SCRATCH/m1.s" "$SCRATCH/m2.s" \
   && as -arch arm64 -o "$SCRATCH/m2.o" "$SCRATCH/m2.s" 2>>"$SCRATCH/m2.err" \
   && ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
      -o "$SCRATCH/m2.bin" "$SCRATCH/m2.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$sdk" 2>>"$SCRATCH/m2.err"; then
    chmod +x "$SCRATCH/m2.bin"
    ok "M1 builds byte-identical M2"
else
    bad "M1 builds byte-identical M2"
    sed -n '1,20p' "$SCRATCH/m2.err"
    exit 1
fi

run_compiler() {
    local compiler="$1"
    local file="$2"
    local out="$3"
    local err="$4"
    if [ "$compiler" = "seed" ]; then
        "$SEED" --backend reg "$file" >"$out" 2>"$err"
    else
        "$SCRATCH/$compiler.bin" --backend reg "$file" >"$out" 2>"$err"
    fi
}

positive_cases=(
    tests/cases/s3-r2-generics.ore
    tests/cases/s3-r3-nonint.ore
    tests/cases/s3-r3-direct-fnptr.ore
    tests/cases/s3-r3-large-closure-call.ore
    tests/cases/s3-r4-generated-witness.ore
    tests/cases/s3-r4-dynamic.ore
    tests/cases/s3-r5-method-identity.ore
    tests/cases/s3-r6-generic-option.ore
    tests/cases/s3-r6-alias-newtype.ore
    tests/cases/s3-r6-tuple.ore
    tests/cases/s3-r7-range-mutable.ore
    tests/cases/s3-r8-cleanup-error.ore
    tests/cases/s3-r9-module-alias.ore
    tests/cases/s3-r9-relocated-a.ore
    tests/cases/s3-r9-relocated-b.ore
    tests/cases/s3-r9-internal.ore
    tests/cases/s3-r9-collision.ore
    tests/cases/s3-r9-function-value.ore
    tests/cases/s3-r9-namespaces.ore
    tests/cases/s3-r9-namespaces-legacy.ore
    tests/r9/s3-r9-trait-identity.ore
    tests/cases/s3-r10-const.ore
    tests/s3_composition.ore
)

for file in "${positive_cases[@]}"; do
    name=$(basename "$file" .ore)
    expected="${file%.ore}.expected"
    for compiler in seed m1 m2; do
        asm="$SCRATCH/$compiler-$name.s"
        obj="$SCRATCH/$compiler-$name.o"
        bin="$SCRATCH/$compiler-$name.bin"
        out="$SCRATCH/$compiler-$name.out"
        err="$SCRATCH/$compiler-$name.err"
        rc=0
        run_compiler "$compiler" "$file" "$asm" "$err" || rc=$?
        if [ "$rc" -eq 0 ]; then
            as -arch arm64 -o "$obj" "$asm" 2>>"$err" || rc=$?
        fi
        if [ "$rc" -eq 0 ]; then
            as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$err" || rc=$?
            as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>>"$err" || rc=$?
            ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
                -o "$bin" "$obj" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$sdk" 2>>"$err" || rc=$?
        fi
        if [ "$rc" -eq 0 ]; then
            chmod +x "$bin"
            "$bin" >"$out" 2>>"$err" || rc=$?
        fi
        if [ "$rc" -ne 0 ] || [ ! -f "$expected" ] || ! diff -q "$out" "$expected" >/dev/null 2>&1; then
            bad "$compiler $name"
            sed -n '1,8p' "$err"
            if [ -f "$expected" ]; then diff "$out" "$expected" | sed -n '1,8p'; fi
        else
            ok "$compiler $name"
        fi
    done
    if diff -q "$SCRATCH/seed-$name.out" "$SCRATCH/m1-$name.out" >/dev/null 2>&1 \
       && diff -q "$SCRATCH/m1-$name.out" "$SCRATCH/m2-$name.out" >/dev/null 2>&1; then
        ok "$name seed/M1/M2 output equality"
    else
        bad "$name seed/M1/M2 output equality"
    fi
done

# The foreign-boundary case uses the same three compiler generations, then
# links one committed AArch64 helper that preserves the callback ABI.
file=tests/ffi/s3-r11-ffi.ore
expected=tests/ffi/s3-r11-ffi.expected
for compiler in seed m1 m2; do
    asm="$SCRATCH/$compiler-s3-r11-ffi.s"
    obj="$SCRATCH/$compiler-s3-r11-ffi.o"
    bin="$SCRATCH/$compiler-s3-r11-ffi.bin"
    out="$SCRATCH/$compiler-s3-r11-ffi.out"
    err="$SCRATCH/$compiler-s3-r11-ffi.err"
    rc=0
    run_compiler "$compiler" "$file" "$asm" "$err" || rc=$?
    if [ "$rc" -eq 0 ]; then as -arch arm64 -o "$obj" "$asm" 2>>"$err" || rc=$?; fi
    if [ "$rc" -eq 0 ]; then as -arch arm64 -o "$SCRATCH/$compiler-ffi-helper.o" tests/ffi/s3_foreign.s 2>>"$err" || rc=$?; fi
    if [ "$rc" -eq 0 ]; then
        ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
            -o "$bin" "$obj" "$SCRATCH/$compiler-ffi-helper.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" \
            -lSystem -syslibroot "$sdk" 2>>"$err" || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then chmod +x "$bin"; "$bin" >"$out" 2>>"$err" || rc=$?; fi
    if [ "$rc" -ne 0 ] || ! diff -q "$out" "$expected" >/dev/null 2>&1; then
        bad "$compiler s3-r11-ffi"
        sed -n '1,8p' "$err"
    else
        ok "$compiler s3-r11-ffi"
    fi
done
if diff -q "$SCRATCH/seed-s3-r11-ffi.out" "$SCRATCH/m1-s3-r11-ffi.out" >/dev/null 2>&1 \
   && diff -q "$SCRATCH/m1-s3-r11-ffi.out" "$SCRATCH/m2-s3-r11-ffi.out" >/dev/null 2>&1; then
    ok "s3-r11-ffi seed/M1/M2 output equality"
else
    bad "s3-r11-ffi seed/M1/M2 output equality"
fi

negative_cases=(
    tests/errors/s3-r2-runaway.ore
    tests/errors/s3-r3-closure-escape.ore
    tests/errors/s3-r4-duplicate-impl.ore
    tests/errors/s3-r5-private-method.ore
    tests/errors/s3-r6-non-exhaustive.ore
    tests/errors/s3-r6-alias-unknown.ore
    tests/errors/s3-r6-tuple-field.ore
    tests/errors/s3-r7-invalid-iterator-borrow.ore
    tests/errors/s3-r9-private-module.ore
    tests/errors/s3-r9-private-type.ore
    tests/errors/s3-r9-private-value.ore
    tests/errors/s3-r9-impossible-identity.ore
    tests/errors/s3-r10-ambient.ore
    tests/errors/s3-r11-wrong-callback.ore
)

for file in "${negative_cases[@]}"; do
    name=$(basename "$file" .ore)
    for compiler in seed m1 m2; do
        err="$SCRATCH/$compiler-$name.err"
        asm="$SCRATCH/$compiler-$name.s"
        rc=0
        run_compiler "$compiler" "$file" "$asm" "$err" || rc=$?
        if [ "$rc" -eq 0 ]; then
            bad "$compiler $name accepted"
        else
            ok "$compiler $name rejects"
        fi
    done
done

if [ "$fails" -eq 0 ]; then
    printf 'S3 THREE: PASS (%d checks)\n' "$passes"
    exit 0
fi
printf 'S3 THREE: FAIL (%d failed, %d passed)\n' "$fails" "$passes"
exit 1
