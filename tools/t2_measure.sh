#!/bin/bash
# t2_measure.sh — T2.2 targeted performance measurements (preliminary).
#
# Compares legacy / new-T0 / T2 candidate tiers on loop-heavy workloads
# plus selfhost, recording runtime (best-of-3), compile wall (best-of-3),
# emitted sizes and binary sizes into ore/bench/T2_2_PRELIM.tsv.
# Provisional single-session numbers on a dev machine — NOT exit evidence
# (formal quiet-machine confirmation belongs to T2.3). Never auto-tunes
# thresholds to these numbers; the frozen 10%/5% bars stand.
set -u
cd "$(dirname "$0")/.." || exit 1
ORE=./tools/ore.sh
OUT=bench/T2_2_PRELIM.tsv
WORKLOADS="bench/fib.ore bench/primes.ore bench/loop.ore bench/qsort.ore bench/matmul.ore bench/collatz.ore"
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
fail=0

link_prog() { # $1 = .s, $2 = output binary (mirrors ore.sh link_ore)
    local extra=""
    [ -f tools/free_raw_host.s ] && { as -arch arm64 -o /tmp/t2m_shim1.o tools/free_raw_host.s 2>/dev/null || return 1; extra="$extra /tmp/t2m_shim1.o"; }
    [ -f tools/vfs_host.s ] && { as -arch arm64 -o /tmp/t2m_shim2.o tools/vfs_host.s 2>/dev/null || return 1; extra="$extra /tmp/t2m_shim2.o"; }
    [ -f tools/clock_host.s ] && { as -arch arm64 -o /tmp/t2m_shim3.o tools/clock_host.s 2>/dev/null || return 1; extra="$extra /tmp/t2m_shim3.o"; }
    # shellcheck disable=SC2086
    as -arch arm64 -o "$2.o" "$1" 2>/dev/null && ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$2" "$2.o" $extra -lSystem -syslibroot "$SDKS" 2>/dev/null
}

best3() { # $1 = command string; prints best-of-3 wall seconds
    local b1 b2 b3 t
    t=$(/usr/bin/time -p bash -c "$1" > /dev/null 2> /tmp/t2m_time.err; grep real /tmp/t2m_time.err | awk '{print $2}')
    b1=$t
    t=$(/usr/bin/time -p bash -c "$1" > /dev/null 2> /tmp/t2m_time.err; grep real /tmp/t2m_time.err | awk '{print $2}')
    b2=$t
    t=$(/usr/bin/time -p bash -c "$1" > /dev/null 2> /tmp/t2m_time.err; grep real /tmp/t2m_time.err | awk '{print $2}')
    b3=$t
    python3 -c "print(min(float('$b1'),float('$b2'),float('$b3')))"
}

{
echo "# T2.2 targeted preliminary measurements (NOT exit evidence)"
echo "# code_tree=$(git rev-parse HEAD) seed=$(grep '^seed=' seed/.srcfp | cut -d= -f2)"
echo "# measured=$(date -u +%Y-%m-%dT%H:%M:%SZ) (UTC, dev machine, backend=reg)"
echo "# method: per workload+tier best-of-3 runtime + best-of-3 compile + sizes"
echo "workload\ttier\tbuild\tsize_s_bytes\tsize_bin_bytes\truntime_best3_s\tcompile_best3_s\tstatus"
for prog in $WORKLOADS; do
    base=$(basename "$prog" .ore)
    for tier in legacy t0 t2; do
        s="/tmp/t2m_$base.$tier.s"
        b="/tmp/t2m_$base.$tier.bin"
        if ! $ORE --asm --opt-tier=$tier "$prog" > "$s" 2>/dev/null; then
            echo -e "$base\t$tier\tFAIL\t0\t0\t0\t0\tcompile-fail"
            touch /tmp/t2m_failed
            continue
        fi
        ss=$(wc -c < "$s" | tr -d ' ')
        cbt=$(best3 "$ORE --asm --opt-tier=$tier $prog > /tmp/t2m_c.s")
        if ! link_prog "$s" "$b"; then
            echo -e "$base\t$tier\tlink-fail\t$ss\t0\t0\t$cbt\tlink-fail"
            touch /tmp/t2m_failed
            continue
        fi
        bs=$(wc -c < "$b" | tr -d ' ')
        rt=$(best3 "$b")
        echo -e "$base\t$tier\tok\t$ss\t$bs\t$rt\t$cbt\tmeasured"
    done
done
} | tee "$OUT"
if [ -f /tmp/t2m_failed ]; then echo "T2-MEASURE FAIL"; exit 1; fi
rm -f /tmp/t2m_failed
nrows=$(grep -c -v "^#" "$OUT" || true)
if [ "$nrows" -ne 19 ]; then echo "T2-MEASURE FAIL: $nrows non-comment lines (expected 19: header + 18 rows)"; exit 1; fi
echo "T2-MEASURE PASS"
