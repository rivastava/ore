#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_r5_gate.sh -- T1 R5 HashMap/iterator/determinism family proof owner.
#
# Owns: ordinary-library open-addressing HashMaps (IntMap scalar,
# IntStrMap owning) over the R1 allocator (stdlib/map.ore) with FNV
# hash, tombstones, doubling growth+repack, Heap/Arena policy, and the
# general iterator model (borrowed/mutable/consuming/range/
# error-aware/zero-alloc cursors over the R4 cursor doctrine) plus the
# borrow-storage loud-boundary rule (stdlib/iter.ore, front.ore rule).
#   hosted: r5_map (15) + r5_iter (12) via ore.sh --run (portable only)
#   QEMU:   r5_map + r5_iter (differential: identical OK lines),
#           r5_prov (ownership/census/zero-alloc, freestanding-only, 11),
#           r5_pressure (pressure/stress/churn, freestanding-only),
#           r5_oob (capacity-overflow trap: PRE + bounds diag, no POST).
#   compile: r5n_* negatives must fail with the recorded marker.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1-r5}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="r5_map r5_iter r5_prov r5_pressure r5_oob"
for n in $LISTED_POS; do
    [ -f "tests/t1/$n.ore" ] || { bad "missing tests/t1/$n.ore"; }
done
disk_pos=$(ls tests/t1/r5_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^r5n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="r5_iter r5_map r5_oob r5_pressure r5_prov"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi
# negative manifest with required markers (structural diagnostic custody).
NEG="r5n_borrow_field|borrows cannot be stored in nominals
r5n_borrow_payload|borrows cannot be stored in nominals
r5n_map_moved|borrow of moved
r5n_map_double_destroy|use of moved value
r5n_drain_reuse|borrow of moved
r5n_str_drain_reuse|borrow of moved
r5n_iter_mut_alias|cannot borrow
r5n_arena_escape|region value escapes through return"
nneg=$(printf '%s\n' "$NEG" | grep -c '|')
ndisk=$(ls tests/t1/r5n_*.ore 2>/dev/null | wc -l | tr -d ' ')
if [ "$ndisk" != "$nneg" ]; then bad "negative manifest drift (disk=$ndisk listed=$nneg)"; else ok "negative manifest disk==listed==$nneg"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}

run_hosted() { # $1 = name, $2 = file, $3 = OK marker, $4 = count
    if ./tools/ore.sh --run "tests/t1/$2.ore" > "$WORK/$1_host.out" 2>&1; then
        if grep -q "$3" "$WORK/$1_host.out" && ! grep -q "FAIL" "$WORK/$1_host.out"; then
            N=$(grep -A1 "$3" "$WORK/$1_host.out" | tail -1 | tr -d ' \r')
            if [ "$N" = "$4" ]; then
                ok "hosted $2: $3 passes= $4"
            else
                bad "hosted $2 count drift (want $4, got $N)"
            fi
        else
            bad "hosted $2 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
        fi
    else
        bad "hosted $2 run failed"
    fi
}

run_qemu_diff() { # $1 = name, $2 = file, $3 = OK marker, $4 = count
    if ./tools/boot_kernel_ore.sh "tests/t1/$2.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
        if grep -q "$3" "$WORK/$1_qemu.out" && ! grep -q "FAIL" "$WORK/$1_qemu.out"; then
            N=$(grep -A1 "$3" "$WORK/$1_qemu.out" | tail -1 | tr -d ' \r')
            if [ "$N" = "$4" ]; then
                ok "qemu $2: $3 passes= $4"
            else
                bad "qemu $2 count drift (want $4, got $N)"
            fi
            H=$(grep -A1 "$3" "$WORK/$1_host.out" | tail -1 | tr -d ' \r')
            if [ "$H" = "$N" ]; then
                ok "hosted==qemu differential $2 ($N)"
            else
                bad "hosted!=qemu differential $2 (host=$H qemu=$N)"
            fi
        else
            bad "qemu $2 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
    else
        bad "qemu $2 boot failed"
    fi
}

run_qemu_only() { # $1 = name, $2 = file, $3 = OK marker, $4 = count
    if ./tools/boot_kernel_ore.sh "tests/t1/$2.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
        if grep -q "$3" "$WORK/$1_qemu.out" && ! grep -q "FAIL" "$WORK/$1_qemu.out"; then
            N=$(grep -A1 "$3" "$WORK/$1_qemu.out" | tail -1 | tr -d ' \r')
            if [ "$N" = "$4" ]; then
                ok "qemu $2: $3 passes= $4"
            else
                bad "qemu $2 count drift (want $4, got $N)"
            fi
        else
            bad "qemu $2 output: $(tail -4 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
    else
        bad "qemu $2 boot failed"
    fi
}

# 1-2. hosted functional (program self-asserts + runner requires count).
run_hosted map r5_map R5-MAP-OK 15
run_hosted iter r5_iter R5-ITER-OK 12

# 3-4. QEMU differential (same semantics both worlds).
run_qemu_diff map r5_map R5-MAP-OK 15
run_qemu_diff iter r5_iter R5-ITER-OK 12

# 5. QEMU ownership/census/zero-alloc (manifest count 11).
run_qemu_only prov r5_prov R5-PROV-OK 11

# 6. QEMU pressure/stress/churn (manifest count 7).
run_qemu_only pressure r5_pressure R5-PRESSURE-OK 7

# 7. QEMU capacity-overflow trap: PRE + bounds diagnostic present, POST absent.
# The 022-B checked lane prints "index out of range" and exits 134 instead
# of the retired null-store/data-abort idiom.
if ./tools/boot_kernel_ore.sh tests/t1/r5_oob.ore > "$WORK/oob_qemu.log" 2>&1; then
    uart_of "$WORK/oob_qemu.log" > "$WORK/oob_qemu.out"
    if grep -q "R5-OOB-PRE" "$WORK/oob_qemu.out" \
       && grep -q "index out of range" "$WORK/oob_qemu.out" \
       && ! grep -q "R5-OOB-POST" "$WORK/oob_qemu.out"; then
        ok "qemu r5_oob: loud capacity trap, no continuation"
    else
        bad "qemu r5_oob output: $(tail -4 "$WORK/oob_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r5_oob boot failed"
fi

# 8. structural negatives: each must fail with its recorded marker.
while IFS= read -r spec; do
    [ -z "$spec" ] && continue
    n="${spec%%|*}"; marker="${spec#*|}"
    if ./seed/obecir --backend reg "tests/t1/$n.ore" -o "$WORK/$n.s" > "$WORK/$n.err" 2>&1; then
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
    echo "gate=t1-r5"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
