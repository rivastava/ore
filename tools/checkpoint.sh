#!/bin/bash
# checkpoint.sh — exact-head stage receipts for heavyweight proof gates.
#
# Sourced by machine_loop.sh / boot_selfhost.sh (never executed directly).
# Caller sets WORK (persistent workdir) and CKPT_SCRIPTS (space-separated
# tool paths whose hashes bind the receipt) before sourcing, then:
#
#   ckpt_begin              # validate/invalidate previous receipts vs HEAD
#   ckpt_valid STAGE        # 0 iff STAGE.ok matches identity + artifacts
#   ckpt_ok STAGE art...    # record receipt (artifacts relative to $WORK)
#
# Stage states: NOT_STARTED (no receipt), COMPLETE (valid receipt),
# INTERRUPTED (artifacts without receipt — caller reruns the stage),
# RED (the stage's own semantic gate failed — exit, never cache).
# A receipt is trusted ONLY when every bound input and artifact hash matches.
# Kill -9 / external reaping leaves INTERRUPTED, never PASS.
#
# Identity binds: git HEAD, machine.conf, authority.seed, seed/obecir,
# stdlib/obec-ir.ore, and CKPT_SCRIPTS. No timestamps.
ckpt_identity() {
    echo "head=$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "machine_conf=$(shasum -a 256 "${ORE_MACHINE_CONF:-machine/machine.conf}" | awk '{print $1}')"
    echo "authority_seed=$(shasum -a 256 machine/authority.seed | awk '{print $1}')"
    echo "seed_bin=$(shasum -a 256 seed/obecir | awk '{print $1}')"
    echo "compiler_src=$(shasum -a 256 stdlib/obec-ir.ore | awk '{print $1}')"
    for s in $CKPT_SCRIPTS; do
        if [ -f "$s" ]; then echo "script:$s=$(shasum -a 256 "$s" | awk '{print $1}')"
        else echo "script:$s=MISSING"; fi
    done
}
ckpt_begin() {
    local cur="$WORK/run.id.new" old="$WORK/run.id"
    mkdir -p "$WORK" || return 1
    ckpt_identity > "$cur"
    if [ -f "$old" ]; then
        if cmp -s "$old" "$cur"; then
            rm -f "$cur"
            echo "CHECKPOINT: workdir $WORK bound to current HEAD (receipts eligible)"
        else
            echo "CHECKPOINT: identity changed — invalidating all stage receipts"
            rm -f "$WORK"/*.ok "$old"
            mv "$cur" "$old"
        fi
    else
        mv "$cur" "$old"
        echo "CHECKPOINT: fresh workdir $WORK bound to current HEAD"
    fi
}
ckpt_valid() { # $1 = stage
    local ok="$WORK/$1.ok" line key want got f
    [ -f "$ok" ] || return 1
    while IFS= read -r line; do
        case "$line" in
            art:*) f="${line#art:}"; f="${f#*  }"
            [ -f "$WORK/$f" ] || { echo "CHECKPOINT $1: artifact $f missing"; return 1; }
            want="${line#art:}"; want="${want%%  *}"
            got=$(shasum -a 256 "$WORK/$f" | awk '{print $1}')
            [ "$got" = "$want" ] || { echo "CHECKPOINT $1: artifact $f modified"; return 1; } ;;
            *) key="${line%%=*}"; want="${line#*=}"
            got=$(ckpt_identity | grep -F "${key}=" | head -1); got="${got#*=}"
            [ "$got" = "$want" ] || { echo "CHECKPOINT $1: input $key changed"; return 1; } ;;
        esac
    done < "$ok"
    return 0
}
ckpt_ok() { # $1 = stage, $2... = artifacts relative to $WORK
    local stage="$1"; shift
    local tmp="$WORK/$stage.ok.new"
    ckpt_identity > "$tmp"
    local a
    for a in "$@"; do
        [ -f "$WORK/$a" ] || { echo "CHECKPOINT $stage: cannot seal, $a missing" >&2; return 1; }
        echo "art:$(shasum -a 256 "$WORK/$a" | awk '{print $1}')  $a" >> "$tmp"
    done
    mv "$tmp" "$WORK/$stage.ok"
    echo "CHECKPOINT: stage $stage COMPLETE (sealed)"
}
