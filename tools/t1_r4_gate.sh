#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_r4_gate.sh -- T1 R4 String/text/format/parse/cursor family proof owner.
#
# Owns: ordinary-library validated String over the R3 ByteBuf substrate
# (stdlib/string.ore), UTF-8 validation/boundary/scalar contracts,
# doubling builders, tiny-core format/parse, explicit endian puts and
# checked cursor reads, frame-record fixtures, and the general
# nested-ownership regression family (Solo + VWrap across scope, pass,
# return, move-through-return, reassignment).
#   hosted: r4_string (20) via ore.sh --run (portable only)
#   QEMU:   r4_string (differential: identical OK line as hosted),
#           r4_prov (census/balance/shape, freestanding-only),
#           r4_nested (nested-ownership census, freestanding-only),
#           r4_oob (checked index trap: PRE + bounds diag, no POST).
#   compile: r4n_* negatives must fail with the recorded marker.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1-r4}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="r4_string r4_prov r4_nested r4_oob"
for n in $LISTED_POS; do
    [ -f "tests/t1/$n.ore" ] || { bad "missing tests/t1/$n.ore"; }
done
disk_pos=$(ls tests/t1/r4_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^r4n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="r4_nested r4_oob r4_prov r4_string"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi
# negative manifest with required markers (structural diagnostic custody).
NEG="r4n_string_moved|borrow of moved
r4n_string_double_destroy|use of moved value
r4n_nested_moved|use of moved value"
nneg=$(printf '%s\n' "$NEG" | grep -c '|')
ndisk=$(ls tests/t1/r4n_*.ore 2>/dev/null | wc -l | tr -d ' ')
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

# 1. hosted functional (program self-asserts + runner requires count).
run_hosted string r4_string R4-STRING-OK 20

# 2. QEMU differential (same semantics both worlds).
run_qemu_diff string r4_string R4-STRING-OK 20

# 3. QEMU census/balance/shape (manifest count 7, freestanding-only).
if ./tools/boot_kernel_ore.sh tests/t1/r4_prov.ore > "$WORK/prov_qemu.log" 2>&1; then
    uart_of "$WORK/prov_qemu.log" > "$WORK/prov_qemu.out"
    if grep -q "R4-PROV-OK" "$WORK/prov_qemu.out" && ! grep -q "FAIL" "$WORK/prov_qemu.out"; then
        PROV_N=$(grep -A1 'R4-PROV-OK' "$WORK/prov_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$PROV_N" = "7" ]; then
            ok "qemu r4_prov: R4-PROV-OK passes= 7"
        else
            bad "qemu r4_prov count drift (want 7, got $PROV_N)"
        fi
    else
        bad "qemu r4_prov output: $(tail -4 "$WORK/prov_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r4_prov boot failed"
fi

# 4. QEMU nested-ownership census (manifest count 7, freestanding-only).
if ./tools/boot_kernel_ore.sh tests/t1/r4_nested.ore > "$WORK/nested_qemu.log" 2>&1; then
    uart_of "$WORK/nested_qemu.log" > "$WORK/nested_qemu.out"
    if grep -q "R4-NESTED-OK" "$WORK/nested_qemu.out" && ! grep -q "FAIL" "$WORK/nested_qemu.out"; then
        NESTED_N=$(grep -A1 'R4-NESTED-OK' "$WORK/nested_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$NESTED_N" = "7" ]; then
            ok "qemu r4_nested: R4-NESTED-OK passes= 7"
        else
            bad "qemu r4_nested count drift (want 7, got $NESTED_N)"
        fi
    else
        bad "qemu r4_nested output: $(tail -4 "$WORK/nested_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r4_nested boot failed"
fi

# 5. QEMU checked index trap: PRE + bounds diagnostic present, POST absent.
# The 022-B checked lane prints "index out of range" and exits 134 instead
# of the retired null-store/data-abort idiom.
if ./tools/boot_kernel_ore.sh tests/t1/r4_oob.ore > "$WORK/oob_qemu.log" 2>&1; then
    uart_of "$WORK/oob_qemu.log" > "$WORK/oob_qemu.out"
    if grep -q "R4-OOB-PRE" "$WORK/oob_qemu.out" \
       && grep -q "index out of range" "$WORK/oob_qemu.out" \
       && ! grep -q "R4-OOB-POST" "$WORK/oob_qemu.out"; then
        ok "qemu r4_oob: loud index trap, no continuation"
    else
        bad "qemu r4_oob output: $(tail -4 "$WORK/oob_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r4_oob boot failed"
fi

# 6. structural negatives: each must fail with its recorded marker.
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
    echo "gate=t1-r4"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
