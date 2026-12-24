#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_i1_gate.sh -- T2 I1 native file API family proof owner.
#
# Owns: the truthful native file/resource boundary over stdlib/vfs.ore
# (open/create, read/read_exact, write, seek, read_at, close) with
# borrowed Handles, mode enforcement, explicit range rules, partial
# transfer, EOF, distinct errors (NotFound/Denied/Stale/Io/NoSlot/
# BadRange/Eof/ReadOnly), and hosted/freestanding mechanism equivalence.
#   equivalence: i1_func (20) + i1_neg (14) hosted == QEMU, byte-exact.
#   QEMU-only:   i1_prov (4) exact completion + read-only medium fact.
#   hosted-only: i1_write (5) create/partial-write/read-back + mode;
#                i1_copy (3) page-migration copy consumer, and the gate
#                byte-compares the produced copy with the source.
#   statics:     i1n_* compile negatives with exact markers.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t2-i1}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK" build/t2
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="i1_copy i1_func i1_neg i1_prov i1_write"
for n in $LISTED_POS; do
    [ -f "tests/t2/$n.ore" ] || { bad "missing tests/t2/$n.ore"; }
done
disk_pos=$(ls tests/t2/i1_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^i1n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="i1_copy i1_func i1_neg i1_prov i1_write"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi
# negative manifest with required markers (structural diagnostic custody).
NEG="i1n_forge_cast|Handle
i1n_use_after_close|borrow of moved
i1n_double_close|use of moved value
i1n_handle_copy|use of moved value"
nneg=$(printf '%s\n' "$NEG" | grep -c '|')
ndisk=$(ls tests/t2/i1n_*.ore 2>/dev/null | wc -l | tr -d ' ')
if [ "$ndisk" != "$nneg" ]; then bad "negative manifest drift (disk=$ndisk listed=$nneg)"; else ok "negative manifest disk==listed==$nneg"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}
# Warm-up: if stdlib is newer than the seed, the first ore.sh invocation
# self-rebuilds it and prints a notice on stderr; hosted outputs captured
# with 2>&1 would then differ from UART. Trigger any pending rebuild once
# up front so every comparison below sees clean program output.
./tools/ore.sh --asm tests/t2/i1_func.ore > /dev/null 2>&1 || true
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

run_equiv() { # $1 = name, $2 = marker, $3 = count
    if ! ./tools/ore.sh --run "tests/t2/$1.ore" > "$WORK/$1_host.out" 2>&1; then
        bad "hosted $1 run failed"; return
    fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
    if ./tools/boot_kernel_ore.sh "tests/t2/$1.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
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

run_qemu_only() { # $1 = name, $2 = marker, $3 = count
    if ./tools/boot_kernel_ore.sh "tests/t2/$1.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
        if check_marker "$WORK/$1_qemu.out" "$2" "$3"; then
            ok "qemu $1: $2 passes= $3"
        else
            bad "qemu $1 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
    else
        bad "qemu $1 boot failed"
    fi
}

run_hosted_only() { # $1 = name, $2 = marker, $3 = count
    if ! ./tools/ore.sh --run "tests/t2/$1.ore" > "$WORK/$1_host.out" 2>&1; then
        bad "hosted $1 run failed"; return
    fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
}

# 1-2. equivalence suites (same source, both mechanisms, byte-identical).
run_equiv i1_func I1-FUNC-OK 20
run_equiv i1_neg I1-NEG-OK 14

# 3. freestanding-only exact-completion + read-only medium fact.
run_qemu_only i1_prov I1-PROV-OK 4

# 4. hosted write path (create + partial writes + read-back + mode).
run_hosted_only i1_write I1-WRITE-OK 5
# 5. hosted page-migration copy consumer; produced copy must equal source.
run_hosted_only i1_copy I1-COPY-OK 3
if cmp -s build/t2/i1_copy.out tests/t2/i1_copy.ore; then
    ok "i1_copy produced copy byte-identical to source"
else
    bad "i1_copy produced copy differs from source"
fi

# 6. structural negatives: each must fail with its recorded marker.
while IFS= read -r spec; do
    [ -z "$spec" ] && continue
    n="${spec%%|*}"; marker="${spec#*|}"
    if ./seed/obecir --backend reg "tests/t2/$n.ore" > "$WORK/$n.err" 2>&1; then
        bad "negative accepted: $n"
    elif grep -qF "$marker" "$WORK/$n.err"; then
        ok "negative $n rejects ($marker)"
    else
        bad "negative $n wrong reason (want '$marker'): $(head -1 "$WORK/$n.err")"
    fi
done <<EOF
$NEG
EOF

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t2-i1"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
