#!/bin/bash
# fi_f2_trap.sh — runtime-trap lock-ins for FI-REQ-020/022 enforcement.
# Each ore/tests/fi_f2/*_trap.ore must COMPILE cleanly, then TRAP at
# runtime with `index out of range` and exit 134 (bounds_trap).
# Compile-verdict negatives live in the corpus itself; this runner owns
# the complementary runtime verdicts the contract requires ("fail safely").
set -u
cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
WORK="${1:-build/sov-trap}"
mkdir -p "$WORK" || exit 1
pass=0; fail=0
for f in tests/fi_f2/*_trap.ore; do
    [ -e "$f" ] || continue
    n=$(basename "$f")
    if ! "$SEED" --backend reg "$f" > "$WORK/$n.s" 2> "$WORK/$n.err"; then
        fail=$((fail+1)); echo "TRAP-FAIL $n: must compile (RC=0)"; head -2 "$WORK/$n.err"; continue
    fi
    SDK=$(xcrun --show-sdk-path 2>/dev/null || true)
    SHIM_O=""
    for shim in tools/free_raw_host.s tools/vfs_host.s tools/clock_host.s; do
        if [ -f "$shim" ]; then
            so="$WORK/$n.$(basename "$shim" .s).o"
            if ! as -arch arm64 -o "$so" "$shim" 2>/dev/null; then
                fail=$((fail+1)); echo "TRAP-FAIL $n: shim assemble failed ($shim)"; continue 2
            fi
            SHIM_O="$SHIM_O $so"
        fi
    done
    if ! as -arch arm64 -o "$WORK/$n.o" "$WORK/$n.s" 2>/dev/null || ! ld -arch arm64 -o "$WORK/$n" "$WORK/$n.o" $SHIM_O -lSystem -syslibroot "$SDK" 2>/dev/null; then
        fail=$((fail+1)); echo "TRAP-FAIL $n: link failed"; continue
    fi
    "$WORK/$n" > "$WORK/$n.out" 2> "$WORK/$n.runerr"; rc=$?
    if [ $rc -ne 134 ]; then fail=$((fail+1)); echo "TRAP-FAIL $n: want exit 134, got $rc"; continue; fi
    if ! grep -q "index out of range" "$WORK/$n.out"; then fail=$((fail+1)); echo "TRAP-FAIL $n: missing trap message"; continue; fi
    pass=$((pass+1)); echo "TRAP-PASS $n (RC=134)"
done
echo "trap: $pass pass, $fail fail"
[ "$fail" -eq 0 ]

# FI-REQ-022-B strict-rule witness: the reject rule is opt-in via
# --deny-unchecked-index (ORE's own driver modules enable it per-file once
# their residual conversion lands). Verify BOTH polarities here so the rule
# can never silently degrade to a no-op.
STRICT_NEG=tests/fi_f2/f2_022_ptrdyn_strict_neg.ore
"$SEED" --deny-unchecked-index --backend reg --asm "$STRICT_NEG" >/dev/null 2>"$WORK/strict.err"
if [ $? -eq 1 ] && grep -q "FI-REQ-022-B: unchecked thin-pointer index" "$WORK/strict.err"; then
    pass=$((pass+1)); echo "TRAP-PASS 022-B strict reject (RC=1)"
else
    fail=$((fail+1)); echo "TRAP-FAIL 022-B strict reject did not fire"
fi
"$SEED" --deny-unchecked-index --allow-022-unsafe --backend reg --asm "$STRICT_NEG" >/dev/null 2>&1
if [ $? -eq 0 ]; then
    pass=$((pass+1)); echo "TRAP-PASS 022-B ablation (protection removed -> RC=0)"
else
    fail=$((fail+1)); echo "TRAP-FAIL 022-B ablation did not flip"
fi
echo "022-B: $pass pass, $fail fail (cumulative includes traps)"
[ "$fail" -eq 0 ]
