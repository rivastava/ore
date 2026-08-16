#!/bin/bash
# ore vs clang benchmark suite
# Compares ore against clang -O0 and -O2 on identical source. Keeps hard
# workloads; results are recorded in bench/HISTORY.md. All scratch files live
# in a per-run temp dir that is removed on exit.
# Uses the self-hosted seed (tools/ore.sh) — no Rust, no cargo.
set -e
cd "$(dirname "$0")/.."
ORE=./tools/ore.sh
SDKS=$(xcrun --sdk macosx --show-sdk-path)

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-bench.XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT

build() {
    "$ORE" bench/$1.ore "$SCRATCH/${1}_ore.s"
    as -arch arm64 -o "$SCRATCH/${1}_ore.o" "$SCRATCH/${1}_ore.s"
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/${1}_ore.bin" "$SCRATCH/${1}_ore.o" -lSystem -syslibroot "$SDKS"
    clang -O0 -o "$SCRATCH/${1}_c_O0" bench/$1.c
    clang -O2 -o "$SCRATCH/${1}_c_O2" bench/$1.c
}

run3() {
    local best=999
    for i in 1 2 3; do
        local t=$( { /usr/bin/time -p "$2" > /dev/null; } 2>&1 | grep real | sed 's/.* //')
        best=$(echo "$best $t" | awk '{print ($2<$1)?$2:$1}')
    done
    echo "$best"
}

echo "compiling..."
for b in fib primes loop qsort matmul; do build $b; done

echo ""
echo "benchmark (best of 3, seconds):"
printf "%-22s %-10s %-10s %-10s\n" "workload" "ore" "clang -O0" "clang -O2"
for b in fib primes loop qsort matmul; do
    o=$(run3 $b "$SCRATCH/${b}_ore.bin")
    c0=$(run3 $b "$SCRATCH/${b}_c_O0")
    c2=$(run3 $b "$SCRATCH/${b}_c_O2")
    printf "%-22s %-10s %-10s %-10s\n" "$b" "$o" "$c0" "$c2"
done

echo ""
echo "compile time (ore, seconds):"
for b in fib primes loop qsort matmul; do
    t=$( { /usr/bin/time -p "$ORE" bench/$b.ore "$SCRATCH/${b}_ct.s"; } 2>&1 | grep real | sed 's/.* //')
    printf "%-22s %-10s\n" "$b" "$t"
done
