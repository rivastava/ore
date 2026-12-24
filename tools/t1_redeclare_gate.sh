#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_redeclare_gate.sh — redeclare gate (DEV-11).
#
# Within one lexical block an
# identifier may be declared once (let/var); a nested block may shadow; the
# outer binding is restored on exit. Params are not redesigned.
#
# Uses the installed seed binary directly (never ore.sh: this gate must not
# trigger a seed rebuild). Manifest-guarded: exactly the listed corpus.
# Exit 0 with REDECLARE-GATE PASS sentinel, else 1.
set -u
cd "$(dirname "$0")/.." || exit 1

SEED=./seed/obecir
NEG="redecl_n_let_let redecl_n_var_var redecl_n_let_var"
IMM_NEG="imm_let_straight_neg imm_let_nested_neg imm_let_shadowlet_neg"
POS_RUN="shadow_nested_ok redecl_param_ok"
IMM_POS="imm_shadow_var_ok imm_shadow_for_ok imm_param_ok"
fail=0
report() { echo "REDECLARE-GATE FAIL: $1"; fail=1; }

# manifest: no silent additions/removals/renames
disk_neg=$(ls tests/t1/redecl_n_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want_neg="redecl_n_let_let redecl_n_let_var redecl_n_var_var"
if [ "$disk_neg" != "$want_neg" ]; then report "negative manifest drift (disk=[$disk_neg] want=[$want_neg])"; fi
disk_imm=$(ls tests/t1/imm_*_neg.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want_imm="imm_let_nested_neg imm_let_shadowlet_neg imm_let_straight_neg"
if [ "$disk_imm" != "$want_imm" ]; then report "imm-negative manifest drift (disk=[$disk_imm] want=[$want_imm])"; fi
for p in $POS_RUN $IMM_POS; do
    [ -f "tests/t1/$p.ore" ] || report "missing tests/t1/$p.ore"
done

[ -x "$SEED" ] || { report "seed binary missing ($SEED)"; exit 1; }
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { report "no macOS SDK (xcrun)"; exit 1; }
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/t1redecl.XXXXXX")" || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# negatives: must FAIL with a "redeclared" diagnostic (loud, exact reason)
for n in $NEG; do
    if "$SEED" --backend reg "tests/t1/$n.ore" > "$SCRATCH/$n.s" 2> "$SCRATCH/$n.err"; then
        report "$n compiled (must be rejected)"
    else
        if grep -q "redeclared" "$SCRATCH/$n.err"; then
            echo "REDECLARE-GATE PASS (reject): $n"
        else
            report "$n failed without the redeclared marker:"
            head -n 3 "$SCRATCH/$n.err"
        fi
    fi
done

# immutability negatives: must FAIL with an "immutable" diagnostic
for n in $IMM_NEG; do
    if "$SEED" --backend reg "tests/t1/$n.ore" > "$SCRATCH/$n.s" 2> "$SCRATCH/$n.err"; then
        report "$n compiled (mutating a let must be rejected)"
    else
        if grep -q "immutable" "$SCRATCH/$n.err"; then
            echo "REDECLARE-GATE PASS (reject-imm): $n"
        else
            report "$n failed without the immutable marker:"
            head -n 3 "$SCRATCH/$n.err"
        fi
    fi
done

# positives: must compile, link, run with byte-exact output
run_pos() { # $1 = name, $2 = expected stdout
    name="$1"; want="$2"
    if ! "$SEED" --backend reg "tests/t1/$name.ore" > "$SCRATCH/$name.s" 2> "$SCRATCH/$name.err"; then
        report "$name does not compile:"; head -n 3 "$SCRATCH/$name.err"; return
    fi
    as -arch arm64 -o "$SCRATCH/$name.o" "$SCRATCH/$name.s" 2>/dev/null || { report "$name as failed"; return; }
    as -arch arm64 -o "$SCRATCH/$name.fr.o" tools/free_raw_host.s 2>/dev/null || { report "$name shim as failed"; return; }
    as -arch arm64 -o "$SCRATCH/$name.vfs.o" tools/vfs_host.s 2>/dev/null || { report "$name vfs as failed"; return; }
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/$name" \
        "$SCRATCH/$name.o" "$SCRATCH/$name.fr.o" "$SCRATCH/$name.vfs.o" \
        -lSystem -syslibroot "$SDKS" 2>/dev/null || { report "$name ld failed"; return; }
    got=$("$SCRATCH/$name" 2>/dev/null | tr '\n' ',' )
    if [ "$got" = "$want" ]; then
        echo "REDECLARE-GATE PASS (run): $name -> $got"
    else
        report "$name output [$got] want [$want]"
    fi
}
run_pos shadow_nested_ok "2,1,20,30,"
run_pos redecl_param_ok "3,"
run_pos imm_shadow_var_ok "1,77,"
run_pos imm_shadow_for_ok "3,77,"
run_pos imm_param_ok "2,"

if [ "$fail" -ne 0 ]; then echo "REDECLARE-GATE FAIL"; exit 1; fi
echo "REDECLARE-GATE PASS"
