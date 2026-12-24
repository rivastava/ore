#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_r3_gate.sh — T1 R3 Vec/ByteBuf family proof owner.
#
# Owns: ordinary-library generic Vec<T> + ByteBuf (stdlib/vec.ore),
# structural move-only token, stride-truthful addressing, growth/OOM/
# destruction contracts, Slice views, ByteBuf byte truth.
#   hosted: r3_func (20), r3_narrow (6) via ore.sh --run (portable only)
#   QEMU:   r3_func (differential: identical OK line as hosted),
#           r3_narrow (differential), r3_prov (census/provenance/reclaim,
#           freestanding-only), r3_fatal (checked-fatal OOM: PRE + OOM
#           census, no POST), r3_oob (checked index trap: PRE + bounds diag,
#           no POST).
#   Repair additions: r3_generic (8, generic sovereignty), r3_drop (6,
#           final-owner destruction, QEMU-only), r3_arena (6, allocator
#           policy), r3_float (3, f32 store-stride regression, hosted-only:
#           the backend lowering is world-identical; the ORE assembler's
#           s-reg surface (str/ldr s, fcvt s, fcmp s) was never owned and
#           fails loud at build, so QEMU cannot assemble f32 yet).
#   compile: r3n_* negatives must fail with the recorded marker.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t1-r3}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="r3_func r3_prov r3_fatal r3_oob r3_narrow r3_generic r3_drop r3_arena r3_float"
for n in $LISTED_POS; do
    [ -f "tests/t1/$n.ore" ] || { bad "missing tests/t1/$n.ore"; }
done
disk_pos=$(ls tests/t1/r3_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^r3n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos="r3_arena r3_drop r3_fatal r3_float r3_func r3_generic r3_narrow r3_oob r3_prov"
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi
# negative manifest with required markers (structural diagnostic custody).
NEG="r3n_vec_moved|use of moved value
r3n_push_moved|use of moved value
r3n_bytebuf_moved|borrow of moved
r3n_borrow_escape|cannot return reference to local
r3n_mut_conflict|cannot borrow
r3n_generic_moved|use of moved value
r3n_slice_escape|cannot return Slice borrowing local
r3n_slice_store|cannot store Slice borrowing local
r3n_arena_escape|region value escapes through return
r3n_arena_store|region value escapes into longer-lived owner
r3n_arena_double_destroy|double destroy"
nneg=$(printf '%s\n' "$NEG" | grep -c '|')
ndisk=$(ls tests/t1/r3n_*.ore 2>/dev/null | wc -l | tr -d ' ')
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

# 1-2. hosted functionals (program self-asserts + runner requires count).
run_hosted func r3_func R3-FUNC-OK 20
run_hosted narrow r3_narrow R3-NARROW-OK 6
run_hosted generic r3_generic R3-GENERIC-OK 8
run_hosted arena r3_arena R3-ARENA-OK 6
run_hosted float r3_float R3-FLOAT-OK 3

# 3-4. QEMU differentials (same semantics both worlds).
run_qemu_diff func r3_func R3-FUNC-OK 20
run_qemu_diff narrow r3_narrow R3-NARROW-OK 6
run_qemu_diff generic r3_generic R3-GENERIC-OK 8
run_qemu_diff arena r3_arena R3-ARENA-OK 6

# r3_float is hosted-only (see header): no QEMU differential exists.

# 5. QEMU provenance/census (manifest count 8, freestanding-only).
if ./tools/boot_kernel_ore.sh tests/t1/r3_prov.ore > "$WORK/prov_qemu.log" 2>&1; then
    uart_of "$WORK/prov_qemu.log" > "$WORK/prov_qemu.out"
    if grep -q "R3-PROV-OK" "$WORK/prov_qemu.out" && ! grep -q "FAIL" "$WORK/prov_qemu.out"; then
        PROV_N=$(grep -A1 'R3-PROV-OK' "$WORK/prov_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$PROV_N" = "8" ]; then
            ok "qemu r3_prov: R3-PROV-OK passes= 8"
        else
            bad "qemu r3_prov count drift (want 8, got $PROV_N)"
        fi
    else
        bad "qemu r3_prov output: $(tail -4 "$WORK/prov_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r3_prov boot failed"
fi

# 5b. QEMU final-owner destruction (manifest count 6, freestanding-only).
if ./tools/boot_kernel_ore.sh tests/t1/r3_drop.ore > "$WORK/drop_qemu.log" 2>&1; then
    uart_of "$WORK/drop_qemu.log" > "$WORK/drop_qemu.out"
    if grep -q "R3-DROP-OK" "$WORK/drop_qemu.out" && ! grep -q "FAIL" "$WORK/drop_qemu.out"; then
        DROP_N=$(grep -A1 'R3-DROP-OK' "$WORK/drop_qemu.out" | tail -1 | tr -d ' \r')
        if [ "$DROP_N" = "6" ]; then
            ok "qemu r3_drop: R3-DROP-OK passes= 6"
        else
            bad "qemu r3_drop count drift (want 6, got $DROP_N)"
        fi
    else
        bad "qemu r3_drop output: $(tail -4 "$WORK/drop_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r3_drop boot failed"
fi

# 6. QEMU checked-fatal OOM: PRE + OOM census present, POST absent.
if ./tools/boot_kernel_ore.sh tests/t1/r3_fatal.ore > "$WORK/fatal_qemu.log" 2>&1; then
    uart_of "$WORK/fatal_qemu.log" > "$WORK/fatal_qemu.out"
    if grep -q "R3-FATAL-PRE" "$WORK/fatal_qemu.out" \
       && grep -q "OOM:" "$WORK/fatal_qemu.out" \
       && ! grep -q "R3-FATAL-POST" "$WORK/fatal_qemu.out"; then
        ok "qemu r3_fatal: loud OOM death, no continuation"
    else
        bad "qemu r3_fatal output: $(tail -4 "$WORK/fatal_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r3_fatal boot failed"
fi

# 7. QEMU checked index trap: PRE + bounds diagnostic present, POST absent.
# The 022-B checked lane prints "index out of range" and exits 134 instead
# of the retired null-store/data-abort idiom.
if ./tools/boot_kernel_ore.sh tests/t1/r3_oob.ore > "$WORK/oob_qemu.log" 2>&1; then
    uart_of "$WORK/oob_qemu.log" > "$WORK/oob_qemu.out"
    if grep -q "R3-OOB-PRE" "$WORK/oob_qemu.out" \
       && grep -q "index out of range" "$WORK/oob_qemu.out" \
       && ! grep -q "R3-OOB-POST" "$WORK/oob_qemu.out"; then
        ok "qemu r3_oob: loud index trap, no continuation"
    else
        bad "qemu r3_oob output: $(tail -4 "$WORK/oob_qemu.out" | tr '\n' ' ')"
    fi
else
    bad "qemu r3_oob boot failed"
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
    echo "gate=t1-r3"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
