#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# r5_authority.sh — S4 T0 R5 capability/privilege gate.
#
# Proves ONE authority truth from ORE Cap to kernel AuthorityState to
# machine effect, on real QEMU execution as an EL0 task under the ORE
# kernel:
#
# Part 1 — mediated traces (tests/r5/r5_*.ore vs .expected, UART-exact):
#   p1  positive: cap_root -> query -> derive -> MMIO load/store effect
#       (marker byte on the UART) -> destroy -> re-derive.fail closed.
#   n1  forged model token (cap_create, no kernel row) authorizes nothing.
#   n2  bogus/null ids fail closed at the SVC boundary (int level).
#   n3  wrong kind (heap id for MMIO) and wrong range fail closed.
#   n4  derivation/revocation/destruction lifecycle: no rights/range
#       amplification, revoke keeps target but kills descendants, stale
#       parent fails, foreign-held ids report invalid, destroyed ids dead.
#   n5  kalloc owner tags: owner-only free, double/foreign free refused,
#       drain/refill fixed point (no tag leak).
#   n6  death path executes reclaim with 100 live kalloc blocks (MARK only,
#       orderly exit, boot completes).
#   Absence assertions: n1 must not emit 'Z' (90), n2 must not emit 'Y'(89)
#   — a bypassed store would print its marker.
#
# Part 2 — static enforcement through the PRODUCTION front (seed/obecir):
#   r5_s1 destroyed-cap use rejected; r5_s2 cap_root arity rejected; the
#   existing S2 cap suite re-verified (rejects + accepts).
#
# Part 3 — mechanism shape: exact mediated-call site counts in guest asm
#   (a bypass that skips the kernel would remove sites; extra sites would
#   double-release authority).
#
# Usage: tools/r5_authority.sh
# Exit 0 iff every check passes. Serial (QEMU timing determinism).
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

UART="r5_p1_medtrace r5_n1_forged r5_n2_bogus r5_n3_kindrange r5_n4_lifecycle r5_n5_kalloc r5_n6_death"

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-r5auth.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

for name in $UART; do
    src="tests/r5/$name.ore"
    exp="tests/r5/$name.expected"
    if ! ./tools/boot_kernel_ore.sh "$src" > "$SCRATCH/$name.boot" 2>&1; then
        bad "$name boot flow"
        continue
    fi
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/$name.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/$name.uart"
    if [ ! -f "$exp" ]; then
        bad "$name missing $exp"
    elif cmp -s "$SCRATCH/$name.uart" "$exp"; then
        ok "$name uart-exact"
    else
        gotuart=$(tr '\n' ' ' < "$SCRATCH/$name.uart")
        bad "$name uart (got: $gotuart)"
    fi
done

# Absence: unauthorized stores must have no machine effect.
if grep -q 'Z' "$SCRATCH/r5_n1_forged.uart" 2>/dev/null; then
    bad "n1 forged store had effect (Z present)"
else
    ok "n1 forged store effect-absent"
fi
if grep -q 'Y' "$SCRATCH/r5_n2_bogus.uart" 2>/dev/null; then
    bad "n2 bogus store had effect (Y present)"
else
    ok "n2 bogus store effect-absent"
fi
# Presence: the authorized store transmitted its marker.
if grep -q 'Q' "$SCRATCH/r5_p1_medtrace.uart" 2>/dev/null; then
    ok "p1 authorized store transmitted marker"
else
    bad "p1 authorized store marker missing"
fi
# Death: only the MARK may appear; nothing after exit.
if grep -q '561' "$SCRATCH/r5_n6_death.uart" 2>/dev/null; then
    bad "n6 code after exit executed"
else
    ok "n6 death path clean"
fi

# Part 2: production-front statics.
REJECTS="r5_s1_destroyed_use:unsafe with moved cap
r5_s2_caproot_arity:cap_root expects 1 arg
cap-forged-int:forged Cap from int
cap-duplication:use of moved value
cap-amplification:Cap rights amplification
cap-range-expansion:Cap range expansion
cap-revoked-use:unsafe with moved cap
cap-wrong:wrong cap for unsafe
cap-missing:outside Cap range
cap-mmio-without:wrong-space deref"
while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    name="${entry%%:*}"
    want="${entry##*:}"
    case "$name" in
        r5_*) src="tests/r5/$name.ore" ;;
        *) src="tests/s2/$name.ore" ;;
    esac
    if ./seed/obecir --backend reg "$src" > /dev/null 2> "$SCRATCH/rej.err"; then
        bad "static $name accepted (want reject: $want)"
    elif grep -q "$want" "$SCRATCH/rej.err"; then
        ok "static $name rejects ($want)"
    else
        bad "static $name wrong diagnostic (want: $want; got: $(head -1 "$SCRATCH/rej.err"))"
    fi
done <<< "$REJECTS"
ACCEPTS="cap-narrow-derive cap-revoke-ok cap-transfer cap-valid cap-volatile-ok"
for name in $ACCEPTS; do
    if ./seed/obecir --backend reg "tests/s2/$name.ore" > /dev/null 2> "$SCRATCH/acc.err"; then
        ok "static $name accepts"
    else
        bad "static $name rejects (want accept; got: $(head -1 "$SCRATCH/acc.err"))"
    fi
done

# Part 3: mechanism shape — exact mediated-call sites in p1 assembly.
if ! ./tools/ore.sh tests/r5/r5_p1_medtrace.ore "$SCRATCH/p1.s" 2> "$SCRATCH/p1.err"; then
    bad "p1 recompile"
else
    check_site() {
        sym="$1"; want="$2"; label="$3"
        got=$(grep -c "bl _$sym" "$SCRATCH/p1.s")
        if [ "$got" = "$want" ]; then
            ok "p1 site $label == $want"
        else
            bad "p1 site $label: got $got want $want"
        fi
    }
    check_site arch_svc_auth_destroy 2 "destroy->revoke"
    check_site arch_svc_mmio_store_auth 1 "mediated store"
    check_site arch_svc_mmio_load_auth 1 "mediated load"
    check_site arch_svc_auth_root 2 "root acquisition"
    check_site arch_svc_auth_derive 2 "derivation"
    check_site arch_svc_auth_query 6 "introspection"
fi

echo "r5_authority: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
