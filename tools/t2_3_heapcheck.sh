#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_3_heapcheck.sh -- T2.3 exit-policy resource check (no QEMU).
#
# Additive T2.3 certification check (does NOT modify closed gates):
# enforces the 60% EXIT policy the 80%-only t2_1_heapcheck cannot --
#   peak_live <= 60% usable_heap AND bump_span (cursor-base) <= 60% usable
#   nfail == 0, live <= peak, M1/M2 peaks consistent.
# The 80% hard bound stays owned by t2_1_heapcheck.sh + the loop gates.
# Malformed/missing census or configuration fails closed.
#
# Usage: tools/t2_3_heapcheck.sh <m1census> <m2census> [conf]
#   Self-test: tools/t2_3_heapcheck.sh --selftest (1 GREEN + 4 RED cases).
set -u
cd "$(dirname "$0")/.." || exit 1
CONF="${3:-machine/machine.conf}"
fail() { echo "T2-EXITCHECK FAIL: $1"; return 1; }

parse_census() { # $1=file -> sets C_PEAK C_LIVE C_NFAIL C_CURSOR C_BASE C_END
    local line nc
    nc=$(grep -c "^HEAP-CENSUS " "$1" 2>/dev/null || echo 0)
    [ "$nc" = "1" ] || return 1
    line=$(grep -h "^HEAP-CENSUS " "$1" 2>/dev/null | head -n 1)
    echo "$line" | grep -q "^HEAP-CENSUS peak=[0-9][0-9]* live=[0-9][0-9]* nalloc=[0-9][0-9]* nfree=[0-9][0-9]* nfail=[0-9][0-9]* cursor=[0-9][0-9]* base=[0-9][0-9]* end=[0-9][0-9]*$" || return 1
    C_PEAK=$(echo "$line" | sed -n 's/^HEAP-CENSUS peak=\([0-9][0-9]*\) .*/\1/p')
    C_LIVE=$(echo "$line" | sed -n 's/.* live=\([0-9][0-9]*\) .*/\1/p')
    C_NFAIL=$(echo "$line" | sed -n 's/.* nfail=\([0-9][0-9]*\) .*/\1/p')
    C_CURSOR=$(echo "$line" | sed -n 's/.* cursor=\([0-9][0-9]*\) .*/\1/p')
    C_BASE=$(echo "$line" | sed -n 's/.* base=\([0-9][0-9]*\) .*/\1/p')
    C_END=$(echo "$line" | sed -n 's/.* end=\([0-9][0-9]*\)$/\1/p')
    for v in "$C_PEAK" "$C_LIVE" "$C_NFAIL" "$C_CURSOR" "$C_BASE" "$C_END"; do
        case "$v" in ''|*[!0-9]*) return 1 ;; esac
    done
    [ "$C_END" -gt "$C_BASE" ] || return 1
    [ "$C_CURSOR" -ge "$C_BASE" ] || return 1
    [ "$C_CURSOR" -le "$C_END" ] || return 1
    [ "$C_LIVE" -le "$C_PEAK" ] || return 1
    return 0
}

usable_of_conf() { # $1=conf -> prints usable or fails
    python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('$1') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))" 2>/dev/null || return 1
}

check_pair() { # $1=m1census $2=m2census $3=conf
    local usable bound span1 span2
    usable=$(usable_of_conf "$3") || { fail "unparseable configuration $3"; return 1; }
    [ "$usable" -gt 0 ] || { fail "degenerate usable heap $usable"; return 1; }
    parse_census "$1" || { fail "malformed/missing M1 census"; return 1; }
    local p1=$C_PEAK n1=$C_NFAIL c1=$C_CURSOR b1=$C_BASE
    parse_census "$2" || { fail "malformed/missing M2 census"; return 1; }
    bound=$((usable * 3 / 5))
    span1=$((c1 - b1)); span2=$((C_CURSOR - C_BASE))
    [ "$n1" = "0" ] || { fail "M1 allocator failures nfail=$n1"; return 1; }
    [ "$C_NFAIL" = "0" ] || { fail "M2 allocator failures nfail=$C_NFAIL"; return 1; }
    [ "$p1" -le "$bound" ] || { fail "M1 peak $p1 exceeds 60% exit bound $bound"; return 1; }
    [ "$C_PEAK" -le "$bound" ] || { fail "M2 peak $C_PEAK exceeds 60% exit bound $bound"; return 1; }
    [ "$span1" -le "$bound" ] || { fail "M1 span $span1 exceeds 60% exit bound $bound"; return 1; }
    [ "$span2" -le "$bound" ] || { fail "M2 span $span2 exceeds 60% exit bound $bound"; return 1; }
    [ "$p1" = "$C_PEAK" ] || { fail "M1/M2 peak mismatch $p1 vs $C_PEAK"; return 1; }
    echo "T2-EXITCHECK PASS usable=$usable peak=$p1 span1=$span1 span2=$span2 bound60=$bound"
    return 0
}

mkcensus() { # peak live nalloc nfree nfail cursor base end
    echo "HEAP-CENSUS peak=$1 live=$2 nalloc=$3 nfree=$4 nfail=$5 cursor=$6 base=$7 end=$8"
}

selftest() {
    local rc=0 t=0 usable bound mid
    usable=$(usable_of_conf "$CONF") || { echo "T2-EXITCHECK SELFTEST FAIL (conf)"; return 1; }
    bound=$((usable * 3 / 5))
    mid=$((usable * 7 / 10))
    # 1. peak ok + span ok -> GREEN
    t=$((t+1)); mkcensus 1000000000 900000000 10 5 0 2000000000 1126170624 5368709120 > /tmp/hc3_m1; cp /tmp/hc3_m1 /tmp/hc3_m2
    check_pair /tmp/hc3_m1 /tmp/hc3_m2 "$CONF" > /dev/null || { echo "T2-EXITCHECK SELFTEST $t FAIL (green case rejected)"; rc=1; }
    # 2. 60%-exit negative: peak legal under 80% but over 60% -> RED here
    t=$((t+1)); mkcensus "$mid" "$mid" 10 5 0 2000000000 1126170624 5368709120 > /tmp/hc3_m1; cp /tmp/hc3_m1 /tmp/hc3_m2
    check_pair /tmp/hc3_m1 /tmp/hc3_m2 "$CONF" > /dev/null && { echo "T2-EXITCHECK SELFTEST $t FAIL (60-80% peak accepted)"; rc=1; }
    # 3. span in (60%, 80%] with peak green -> RED here (span exit negative)
    t=$((t+1)); mkcensus 1000000000 900000000 10 5 0 $((1126170624 + mid)) 1126170624 5368709120 > /tmp/hc3_m1; cp /tmp/hc3_m1 /tmp/hc3_m2
    check_pair /tmp/hc3_m1 /tmp/hc3_m2 "$CONF" > /dev/null && { echo "T2-EXITCHECK SELFTEST $t FAIL (60-80% span accepted)"; rc=1; }
    # 4. span breach with peak green -> RED
    t=$((t+1)); mkcensus 1000000000 900000000 10 5 0 5000000000 1126170624 5368709120 > /tmp/hc3_m1; cp /tmp/hc3_m1 /tmp/hc3_m2
    check_pair /tmp/hc3_m1 /tmp/hc3_m2 "$CONF" > /dev/null && { echo "T2-EXITCHECK SELFTEST $t FAIL (span breach accepted)"; rc=1; }
    # 5. malformed census -> RED
    t=$((t+1)); echo "HEAP-CENSUS peak=abc live=1 nalloc=1 nfree=1 nfail=0 cursor=2 base=1 end=9" > /tmp/hc3_m1
    check_pair /tmp/hc3_m1 /tmp/hc3_m2 "$CONF" > /dev/null && { echo "T2-EXITCHECK SELFTEST $t FAIL (malformed accepted)"; rc=1; }
    if [ "$rc" -ne 0 ]; then echo "T2-EXITCHECK SELFTEST FAIL"; return 1; fi
    echo "T2-EXITCHECK SELFTEST PASS (1 green + 4 red cases) usable=$usable bound60=$bound"
    return 0
}

if [ "${1:-}" = "--selftest" ]; then selftest; exit "$?"; fi
[ $# -ge 2 ] || { echo "usage: tools/t2_3_heapcheck.sh <m1census> <m2census> [conf] | --selftest"; exit 1; }
check_pair "$1" "$2" "$CONF"
