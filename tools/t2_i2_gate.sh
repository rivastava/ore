#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_i2_gate.sh -- T2 I2 monotonic time + mock clock family proof owner.
#
# Owns: the ORE monotonic elapsed-time abstraction over stdlib/clock.ore —
# one public unit (nanoseconds), checked ticks -> ns conversion with an
# explicit overflow contract, the abstract real/mock clock boundary, and the
# deadline time-policy consumer. Proof classes:
#   hosted==QEMU byte-identical: i2_mock (19 deterministic mock/lifetime
#     checks), i2_conv (14 conversion checks), i2_deadline (9 bounded-search
#     consumer checks under both clocks).
#   marker+count both worlds: i2_real (8 directional monotonic/deadline
#     checks; raw timestamps intentionally not printed or byte-compared).
#   independent oracle: i2_cross raw->ns trace re-derived by exact integer
#     arithmetic in Python for both worlds; i2_conv's conversion table
#     likewise; a hosted cross-process scale check over a real sleep.
#   structural: clock.ore code carries no static/ambient state, no host
#     clock call, and no persistence path.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t2-i2}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK" build/t2
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="i2_conv i2_cross i2_deadline i2_mock i2_real"
for n in $LISTED_POS; do
    [ -f "tests/t2/$n.ore" ] || { bad "missing tests/t2/$n.ore"; }
done
disk_pos=$(ls tests/t2/i2_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^i2n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="i2_conv i2_cross i2_deadline i2_mock i2_real"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}
# Warm-up: if stdlib is newer than the seed, the first ore.sh invocation
# self-rebuilds it and prints a notice on stderr; hosted outputs captured
# with 2>&1 would then differ from UART. Trigger any pending rebuild once up
# front so every comparison below sees clean program output.
./tools/ore.sh --asm tests/t2/i2_mock.ore > /dev/null 2>&1 || true
check_marker() { # $1 = out file, $2 = marker, $3 = count
    if grep -q "$2" "$1" && ! grep -q "FAIL" "$1"; then
        N=$(grep -A1 "$2" "$1" | tail -1 | tr -d ' \r')
        if [ "$N" = "$3" ]; then
            return 0
        fi
        return 2
    fi
    return 1
}

run_hosted() { # $1 = name; writes $WORK/$1_host.out
    ./tools/ore.sh --run "tests/t2/$1.ore" > "$WORK/$1_host.out" 2>&1
}
run_qemu() { # $1 = name; writes $WORK/$1_qemu.out
    if ./tools/boot_kernel_ore.sh "tests/t2/$1.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
        return 0
    fi
    return 1
}

run_equiv() { # $1 = name, $2 = marker, $3 = count: hosted+QEMU byte-identical
    if ! run_hosted "$1"; then bad "hosted $1 run failed"; return; fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
    if run_qemu "$1"; then
        if check_marker "$WORK/$1_qemu.out" "$2" "$3"; then
            ok "qemu $1: $2 passes= $3"
        else
            bad "qemu $1 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
        if cmp -s "$WORK/$1_host.out" "$WORK/$1_qemu.out"; then
            ok "hosted==qemu differential $1 ($3)"
        else
            bad "hosted!=qemu differential $1"
        fi
    else
        bad "qemu $1 boot failed"
    fi
}

run_marker_both() { # $1 = name, $2 = marker, $3 = count: semantic parity only
    if ! run_hosted "$1"; then bad "hosted $1 run failed"; return; fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
    if run_qemu "$1"; then
        if check_marker "$WORK/$1_qemu.out" "$2" "$3"; then
            ok "qemu $1: $2 passes= $3"
        else
            bad "qemu $1 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
    else
        bad "qemu $1 boot failed"
    fi
}

# 1-3. deterministic suites: same source, both mechanisms, byte-identical.
run_equiv i2_mock I2-MOCK-OK 19
run_equiv i2_conv I2-CONV-OK 14
run_equiv i2_deadline I2-DEADLINE-OK 9

# 4. real clock: directional; values differ, semantics must not.
run_marker_both i2_real I2-REAL-OK 8

# 5. real-source trace: hosted twice (scale check) + QEMU once.
if run_hosted i2_cross; then
    if check_marker "$WORK/i2_cross_host.out" I2-CROSS-OK 6; then
        ok "hosted i2_cross: I2-CROSS-OK passes= 6"
    else
        bad "hosted i2_cross output: $(tail -3 "$WORK/i2_cross_host.out" | tr '\n' ' ')"
    fi
else
    bad "hosted i2_cross run failed"
fi
if run_qemu i2_cross; then
    if check_marker "$WORK/i2_cross_qemu.out" I2-CROSS-OK 6; then
        ok "qemu i2_cross: I2-CROSS-OK passes= 6"
    else
        bad "qemu i2_cross output: $(tail -3 "$WORK/i2_cross_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu i2_cross boot failed"
fi
# second hosted trace after a real sleep: cross-process scale/unit check
cp "$WORK/i2_cross_host.out" "$WORK/i2_cross_host1.out"
sleep 2
if run_hosted i2_cross; then
    ok "hosted i2_cross second trace (scale window)"
else
    bad "hosted i2_cross second run failed"
fi

# 6. independent oracle: Python re-derives every conversion and the raw->ns
# relation with arbitrary-precision integers (never trusts ORE arithmetic).
python3 - "$WORK" <<'PY'
import sys
WORK = sys.argv[1]
MAX = (1 << 63) - 1

def lines_of(path):
    with open(path) as f:
        return [l.strip() for l in f if l.strip() != '']

def check_conv_table(name):
    ls = lines_of(WORK + '/' + name + '_host.out')
    i = 0
    n = 0
    while i < len(ls):
        if ls[i] == 'C':
            ticks = int(ls[i + 1]); num = int(ls[i + 2]); den = int(ls[i + 3])
            v = ls[i + 4]; i += 5; n += 1
            if v == 'E':
                representable = num > 0 and den > 0 and ticks >= 0 and (ticks * num // den) <= MAX
                assert not representable, ('rejected-representable', name, ticks, num, den)
            else:
                val = int(v)
                assert num > 0 and den > 0 and ticks >= 0, ('bad-base-ok', name, ticks, num, den)
                assert val == ticks * num // den, ('convert', name, ticks, num, den, val)
                assert val <= MAX, ('horizon', name, ticks, num, den, val)
        else:
            i += 1
    assert n == 10, ('conv-table-count', name, n)
    print('[OK]   oracle i2_conv table: 10 exact conversions re-derived (%s)' % name)

def parse_cross(path):
    ls = lines_of(path)
    Rs = []; Ns = []; i = 0
    while i < len(ls):
        if ls[i] == 'R':
            Rs.append((int(ls[i + 1]), int(ls[i + 2]), int(ls[i + 3]), int(ls[i + 4]))); i += 5
        elif ls[i] == 'N':
            Ns.append(int(ls[i + 1])); i += 2
        else:
            i += 1
    return Rs, Ns

def check_cross(name):
    Rs, Ns = parse_cross(WORK + '/i2_cross_' + name + '.out')
    assert len(Rs) == 6, ('R-count', name, len(Rs))
    assert len(Ns) == 6, ('N-count', name, len(Ns))
    for (raw, num, den, ns) in Rs:
        assert num > 0 and den > 0 and raw >= 0, ('raw-domain', name, raw, num, den)
        assert ns == (raw * num) // den, ('raw-convert', name, raw, num, den, ns)
    raws = [r for r, _, _, _ in Rs]
    nss = [n for _, _, _, n in Rs]
    assert all(raws[i] <= raws[i + 1] for i in range(5)), ('raw-mono', name, raws)
    assert all(nss[i] <= nss[i + 1] for i in range(5)), ('ns-mono', name, nss)
    assert all(Ns[i] <= Ns[i + 1] for i in range(5)), ('now-mono', name, Ns)
    assert Ns[-1] > Ns[0], ('now-progress', name, Ns)
    for i in range(6):
        assert Ns[i] >= nss[i], ('now-before-raw', name, i, Ns[i], nss[i])
        if i < 5:
            assert Ns[i] <= nss[i + 1], ('now-after-next-raw', name, i, Ns[i], nss[i + 1])
    print('[OK]   oracle i2_cross trace: 6 raw->ns exact, monotonic, progressive (%s)' % name)
    return Ns[-1]

check_conv_table('i2_conv')
q0 = check_cross('qemu')
h_early = check_cross('host1')
h_late = check_cross('host')
# cross-process scale over the gate's 2 s sleep: catches any unit error
# (ticks/us/ms/s reported as ns) with a one-hour upper bound so machine load
# cannot flake the check; this is a unit check, not a latency threshold.
delta = h_late - h_early
assert 300000000 <= delta <= 3600000000000, ('scale', h_early, h_late, delta)
print('[OK]   oracle hosted scale: sleep-window delta %d ns in [0.3s, 1h]' % delta)
PY
if [ "$?" -eq 0 ]; then
    ok "independent conversion/scale oracle"
else
    bad "independent conversion/scale oracle"
fi

# 7. structural proof-contamination guards on the policy module: no ambient
# state, no host clock call in the policy, and no persistence path (monotonic
# timestamps are never written anywhere).
CODE=$(sed 's://.*::' stdlib/clock.ore)
if printf '%s\n' "$CODE" | grep -q '^static '; then
    bad "clock.ore declares static (ambient) state"
else
    ok "clock.ore has no static/ambient state"
fi
if printf '%s\n' "$CODE" | grep -qE 'mach_|clock_gettime|gettimeofday'; then
    bad "clock.ore names a host clock mechanism in policy code"
else
    ok "clock.ore policy code names no host clock mechanism"
fi
if printf '%s\n' "$CODE" | grep -qE 'vfs_|fsync|write\('; then
    bad "clock.ore has a persistence/write path"
else
    ok "clock.ore has no persistence path"
fi

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t2-i2"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
