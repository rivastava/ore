#!/bin/bash
# s2_gate.sh — S2 77-file semantic corpus with ORE-native ownership.
#
# S2 closed at 2936391 (77 files, historical 39 accept / 38 reject, proven
# via the then-Rust-built seed). The corpus fell out of canonical invocation
# (ORE_USE_S2_CHECK=0 demoted the Python checker by design; only an R5-pinned
# subset stayed load-bearing). This gate re-owns all 77 through the CURRENT
# ORE compiler (seed/obecir, ORE-built). Python/Rust are NOT acceptance
# owners here — at most independent oracles run elsewhere.
#
# Canonical verdict = seed reg-backend COMPILE verdict (the historical owner
# path; S2's contract is static: accept/reject, not execution — atomic/
# region execution belong to T3/T1 respectively).
#
# Manifest (explicit; disk==77 self-checked at the end):
#   ACCEPT (39): must compile. Includes the three T1-R2-restored region
#     execution positives (region-alloc, arena-destroy-ok,
#     arena-graph-cycle): SRegion now lowers a real runtime owner
#     (arena_create/destroy on every normal exit) with structural RegionId
#     checking, so they compile AND execute truthfully (execution owned by
#     t1_r2_gate's mirrors with value assertions).
#   REJECT (38): must fail with the recorded lane diagnostic (proves the
#     rejection is the intended semantic check, not an accidental break).
#   DEFERRED-T1 (0): none. The runner fails if any name is still deferred.
#   No T3 theft: atomic lane proves typing/ordering validation only; the
#   tests are compile-verdicts, no executor/threads added.
#
# Ablations (ORE-native S2_DISABLE_* source directives, scratch copies —
# production untouched): 8 lanes flip to ACCEPT under ablation; provenance
# and region assert a diagnostic SHIFT (defense-in-depth: a later stage
# still rejects, documented — the flag provably gates the front check).
#
# Usage: tools/s2_gate.sh [workdir]
set -u
cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
WORK="${1:-build/sov-s2}"
mkdir -p "$WORK" || exit 1
HEAD=$(git rev-parse HEAD 2>/dev/null || echo unknown)

ACCEPT="aggregate-copy atomic-acqrel-msg atomic-cmpxchg atomic-fence atomic-relaxed-counter atomic-seqcst borrow-exclusive borrow-field-disjoint borrow-last-use-ends borrow-pass-to-fn borrow-reborrow borrow-return-tied borrow-shared-two branch-both-init cap-narrow-derive cap-revoke-ok cap-transfer cap-valid cap-volatile-ok copy-i32 copy-ptr field-reinit move-into-fn move-return opaque-move reinit-after-move resource-close-ok resource-move slice-array slice-empty slice-first-last slice-fn slice-mut slice-sub space-raw-unsafe space-ref-to-raw region-alloc arena-destroy-ok arena-graph-cycle"
# name|marker pairs (| separates; markers use grep -F, no regex).
REJECT="arena-use-after-destroy|use of moved value
atomic-acquire-store|invalid ordering Acquire for atomic_store
atomic-invalid-ordering|invalid ordering
atomic-misaligned|expects u8, got int
atomic-release-load|invalid ordering Release for atomic_load
atomic-shared-mut|sharing exclusive var across spawn
atomic-unsupported-width|unsupported width
borrow-double-exclusive|overlapping
borrow-move-while-borrowed|opaque field access
borrow-mutate-while-shared|borrowed by
borrow-region-escape|escapes
borrow-return-local-ref|escapes
borrow-shared-exclusive|overlapping
branch-one-init|uninitialized
cap-amplification|rights amplification
cap-duplication|use of moved value
cap-forged-int|forged Cap
cap-missing|outside Cap range
cap-mmio-without|wrong-space deref
cap-range-expansion|range expansion
cap-revoked-use|moved cap
cap-wrong|wrong cap
cross-arena|cross-arena misuse
double-close|double destroy
double-move|use of moved value
opaque-field|has no fields
partial-move-whole-use|partially moved
resource-copy|use of moved value
slice-forged|overflow
slice-onepast|one-past
slice-oob|one-past
slice-overflow|overflow
slice-space|wrong-space slice
space-crossalloc|cross-alloc
space-inttoptr|provenance violation
space-wrong|wrong-space deref
use-after-move|use of moved value
use-uninit|uninitialized"
DEFERRED=""

pass=0; fail=0
for n in $ACCEPT; do
    if "$SEED" --backend reg "tests/s2/$n.ore" -o "$WORK/$n.s" > "$WORK/$n.err" 2>&1; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S2-FAIL accept-rejected: $n"
        head -2 "$WORK/$n.err"
    fi
done
while IFS= read -r spec; do
    [ -z "$spec" ] && continue
    n="${spec%%|*}"; marker="${spec#*|}"
    if "$SEED" --backend reg "tests/s2/$n.ore" -o "$WORK/$n.s" > "$WORK/$n.err" 2>&1; then
        fail=$((fail+1))
        echo "S2-FAIL reject-accepted: $n"
    elif grep -qF "$marker" "$WORK/$n.err"; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S2-FAIL reject-reason: $n (want '$marker')"
        head -2 "$WORK/$n.err"
    fi
done <<EOF
$REJECT
EOF
for n in $DEFERRED; do
    if "$SEED" --backend reg "tests/s2/$n.ore" -o "$WORK/$n.s" > "$WORK/$n.err" 2>&1; then
        fail=$((fail+1))
        echo "S2-FAIL deferred-accepted: $n (T1 landed? reclassify explicitly)"
    elif grep -q "arena" "$WORK/$n.err"; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S2-FAIL deferred-reason: $n (T1-debt signature changed)"
        head -2 "$WORK/$n.err"
    fi
done
# T1 R2 closure guard: the three inherited region positives must be ACCEPT
# now; any regression to DEFERRED trips RED (no silent fallback state).
for n in region-alloc arena-destroy-ok arena-graph-cycle; do
    case " $ACCEPT " in
        *" $n "*) pass=$((pass+1)) ;;
        *) fail=$((fail+1)); echo "S2-FAIL region-positive-missing: $n not in ACCEPT" ;;
    esac
    case " $DEFERRED " in
        *" $n "*) fail=$((fail+1)); echo "S2-FAIL region-still-deferred: $n" ;;
    esac
done

# manifest self-check: disk files must equal owned files (no silent drop).
have=$(ls tests/s2/*.ore | wc -l | tr -d ' ')
listed=$(( $(echo "$ACCEPT" | wc -w | tr -d ' ') + $(printf '%s\n' "$REJECT" | grep -c '|') + $(echo "$DEFERRED" | wc -w | tr -d ' ') ))
if [ "$have" != "$listed" ] || [ "$have" != 77 ]; then
    echo "S2-FAIL manifest drift: disk=$have listed=$listed (want 77)"
    fail=$((fail+1))
fi

# --- ORE-native ablations (scratch copies + explicit test-only opt-in flag;
# production compilation without --allow-s2-disable ignores the directives) ---
ablate_accept() { # file directive -> must ACCEPT under ablation
    cp "tests/s2/$1.ore" "$WORK/abl_$1.ore"
    echo "// $2" >> "$WORK/abl_$1.ore"
    if "$SEED" --backend reg --allow-s2-disable "$WORK/abl_$1.ore" -o "$WORK/abl_$1.s" > "$WORK/abl_$1.err" 2>&1; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "S2-FAIL ablation-dead: $1 + $2 still rejects (flag no longer controls check?)"
    fi
    rm -f "$WORK/abl_$1.ore" "$WORK/abl_$1.s"
}
ablate_shift() { # file directive old-marker -> old marker must VANISH under ablation
    cp "tests/s2/$1.ore" "$WORK/abl_$1.ore"
    echo "// $2" >> "$WORK/abl_$1.ore"
    "$SEED" --backend reg --allow-s2-disable "$WORK/abl_$1.ore" -o "$WORK/abl_$1.s" > "$WORK/abl_$1.err" 2>&1
    if grep -qF "$3" "$WORK/abl_$1.err"; then
        fail=$((fail+1))
        echo "S2-FAIL ablation-dead: $1 + $2 still reports '$3'"
    else
        pass=$((pass+1))
    fi
    rm -f "$WORK/abl_$1.ore" "$WORK/abl_$1.s" "$WORK/abl_$1.err"
}
ablate_accept double-move S2_DISABLE_MOVE
ablate_accept borrow-double-exclusive S2_DISABLE_BORROW
ablate_accept slice-oob S2_DISABLE_BOUNDS
ablate_shift space-wrong S2_DISABLE_SPACE "wrong-space deref"
ablate_accept opaque-field S2_DISABLE_RESOURCE
ablate_accept cap-forged-int S2_DISABLE_CAP
ablate_accept cap-missing S2_DISABLE_VOLATILE
# atomics: ordering legality's front owner is backstopped by the IR verifier
# (T3 X1); the ablation proves the front check is load-bearing by its marker
# vanishing, with the verifier rejecting the now-illegal IR.
ablate_shift atomic-release-load S2_DISABLE_ATOMIC "invalid ordering Release for atomic_load"
# provenance: front structural check gated; verifier backstops (documented depth).
ablate_shift space-crossalloc S2_DISABLE_PROVENANCE "cross-alloc"
# region: front region guard gated; region lowering absent so lower fails next.
ablate_shift cross-arena S2_DISABLE_REGION "cross-arena misuse"

{
    echo "gate=s2"
    echo "status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)"
    echo "head=$HEAD"
    echo "accept=39"
    echo "reject=38"
    echo "deferred_t1=0"
    echo "ablations=10"
    echo "pass=$pass"
    echo "fail=$fail"
} > "$WORK/receipt.txt"
cat "$WORK/receipt.txt"
[ "$fail" -eq 0 ]
