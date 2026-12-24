#!/bin/bash
# sr7_seed_gate.sh — SR7-P1 seed-provenance interruption gate.
#
# Proves the v2 provenance protocol (source hash + binary hash, binary
# installed FIRST, provenance LAST) admits no falsely-fresh state.
# Every kill window and every single-component tamper resolves to
# consistent-or-stale, never to a foreign binary accepted as fresh.
#
# Method: construct each exact on-disk state, invoke ore.sh, and assert on
# the rebuild signal (stderr carries "self-rebuild" iff stale).
# Kill-point coverage by on-disk signature:
#   K0 (killed before build; nothing installed) == SRC case below.
#   K1 (seed.new built but uninstalled; scratch is trap-cleaned and never
#       read by any invocation) == SRC case below.
#   K2 (binary replaced, provenance pending) == K2 case below.
#   K3 (same signature as K2) == K2 case below.
#   K4 (matching new pair installed) == K4 case below.
# Source files (versioned inputs) must restore byte-identical in every
# case (sha-checked). Seed files churn legitimately across rebuilds, so
# intermediate seed state is unrestored-by-design; the FINAL heal asserts
# a consistent green pair instead.
#
# Usage: tools/sr7_seed_gate.sh [workdir]   (default build/sov-sr7)
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-sr7}"
rm -rf "$WORK"; mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "[OK]   $1"; }
bad() { fail=$((fail+1)); echo "[FAIL] $1"; }
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
ByteIdentical() { # file expected-sha label
    if [ "$(sha_of "$1")" = "$2" ]; then ok "$3 byte-identical"; else bad "$3 MISMATCH"; fi
}

probe() { # $1=label, $2=expected signal (REBUILD|FRESH), rest=ore.sh args
    local label="$1" want="$2"; shift 2
    if ./tools/ore.sh "$@" > "$WORK/probe_$label.out" 2> "$WORK/probe_$label.err"; then
        local rc=0
    else
        local rc=1
    fi
    local sig=FRESH
    grep -q "self-rebuild" "$WORK/probe_$label.err" && sig=REBUILD
    if [ "$sig" = "$want" ]; then
        ok "probe $label signal=$sig rc=$rc"
    else
        bad "probe $label signal=$sig want=$want rc=$rc"
    fi
}

echo "sr7_seed_gate: head=$HEAD work=$WORK"

# ---- source backups (sha-pinned; these must never drift) -------------------------
cp stdlib/clock.ore "$WORK/clock.bak"; CLOCK_SHA=$(sha_of stdlib/clock.ore)
cp stdlib/lower.ore "$WORK/lower.bak"; LOWER_SHA=$(sha_of stdlib/lower.ore)

# ---- heal to a consistent pair first (fatal: cases build on it) --------------------
./tools/ore.sh --run tests/s4comp/c_pos.ore > "$WORK/heal.out" 2> "$WORK/heal.err" || {
    bad "heal: clean build failed"; head -5 "$WORK/heal.err"
    echo "SR7-SEED GATE: FAIL (no consistent baseline)"; exit 1; }
cp seed/obecir "$WORK/seed.bak";      SEED_SHA=$(sha_of seed/obecir)
cp seed/.srcfp "$WORK/srcfp.bak";     SRCFP_SHA=$(sha_of seed/.srcfp)
grep -q "^source=" seed/.srcfp && grep -q "^seed=" seed/.srcfp \
    && ok "provenance binds source+binary" || bad "provenance format"

# ---- CLEAN: consistent pair accepted without rebuild ----------------------------------
probe clean FRESH --run tests/s4comp/c_pos.ore

# ---- MTIME: mtime-only change must NOT force rebuild -----------------------------------
# (Runs on the untouched heal-consistent state, so FRESH is the valid expectation.)
touch -t 202001010000 stdlib/clock.ore
touch seed/obecir
probe mtime FRESH --run tests/s4comp/c_pos.ore
touch stdlib/clock.ore
ByteIdentical stdlib/clock.ore "$CLOCK_SHA" "mtime sources untouched"

# ---- SRC (=K0/K1): sources changed, nothing installed: must rebuild --------------------
printf '\n// SR7-GATE-SRC\n' >> stdlib/clock.ore
probe src REBUILD --run tests/s4comp/c_pos.ore
cp "$WORK/clock.bak" stdlib/clock.ore
ByteIdentical stdlib/clock.ore "$CLOCK_SHA" "restore src"

# ---- BIN: binary-only corruption: stale must be detected -------------------------------
# (Rebuild message proves detection; final rc may be 0 or loud-fail. Both
# are rejections of the foreign binary — never a silent fresh-accept.
# .srcfp is saved/restored here too so later probes isolate exactly one
# variable at a time.)
cp seed/obecir "$WORK/seed.binbak"
cp seed/.srcfp "$WORK/srcfp.binbak"
printf '\x01' | dd of=seed/obecir bs=1 seek=1000 conv=notrunc 2>/dev/null
probe bin REBUILD --run tests/s4comp/c_pos.ore
cp "$WORK/seed.binbak" seed/obecir
cp "$WORK/srcfp.binbak" seed/.srcfp

# ---- PROVSRC: provenance source-hash corruption: must rebuild ---------------------------
cp seed/.srcfp "$WORK/srcfp.pbak"
sed 's/^source=.*/source=0000000000000000000000000000000000000000000000000000000000000000/' seed/.srcfp > "$WORK/t" && mv "$WORK/t" seed/.srcfp
probe provsrc REBUILD --run tests/s4comp/c_pos.ore
cp "$WORK/srcfp.pbak" seed/.srcfp

# ---- PROVSEED: provenance seed-hash corruption: must rebuild ----------------------------
sed 's/^seed=.*/seed=0000000000000000000000000000000000000000000000000000000000000000/' seed/.srcfp > "$WORK/t" && mv "$WORK/t" seed/.srcfp
probe provseed REBUILD --run tests/s4comp/c_pos.ore
cp "$WORK/srcfp.pbak" seed/.srcfp

# ---- K2/K3: new binary + OLD provenance: must detect stale --------------------------------
# The mutation MUST change emitted binary bytes (a comment would not):
# exactly one diagnostic string gains a period (behavior-neutral, bytes-distinct).
python3 - stdlib/lower.ore <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "' (front context lost)" + '"));'
assert old in s, "sr7 k2 anchor"
new = "' (front context lost.)" + '"));'
open(p, 'w').write(s.replace(old, new, 1))
print("k2 semantic-neutral mutation applied")
PY
./tools/ore.sh --run tests/s4comp/c_pos.ore > /dev/null 2> "$WORK/k2build.err" || bad "k2 setup build failed"
K2BIN=$(sha_of seed/obecir)
if [ "$K2BIN" = "$SEED_SHA" ]; then
    bad "k2 setup: binary bytes unchanged (mutation inert?)"
else
    ok "k2 setup: distinct binary installed"
fi
cp "$WORK/lower.bak" stdlib/lower.ore
cp "$WORK/srcfp.bak" seed/.srcfp
probe k2 REBUILD --run tests/s4comp/c_pos.ore
ByteIdentical stdlib/lower.ore "$LOWER_SHA" "restore k2 sources"

# ---- K4: consistent NEW pair (mutated tree + its own build): correctly fresh --------------
# Acceptance of a matching pair is correct even for non-clean sources; the
# assertion is absence-of-rebuild (consistency), never output pins.
printf '\n// SR7-GATE-K4\n' >> stdlib/clock.ore
./tools/ore.sh --run tests/s4comp/c_pos.ore > /dev/null 2> "$WORK/k4build.err" || bad "k4 setup build failed"
probe k4 FRESH --asm tests/s4comp/c_pos.ore
cp "$WORK/clock.bak" stdlib/clock.ore
ByteIdentical stdlib/clock.ore "$CLOCK_SHA" "restore k4 sources"

# ---- final: consistent green pair ----------------------------------------------------------
ByteIdentical stdlib/lower.ore "$LOWER_SHA" "final lower.ore"
./tools/ore.sh --run tests/s4comp/c_pos.ore > "$WORK/final.out" 2> "$WORK/final.err" \
    && [ "$(grep -v '^ore.sh:' "$WORK/final.out" | tr '\n' ' ' | sed 's/ *$//')" = "1 11 2 301 401" ] \
    && ok "final heal green" || bad "final heal"
probe finalfresh FRESH --run tests/s4comp/c_pos.ore

echo "sr7_seed_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=sr7-seed
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "SR7-SEED GATE: FAIL"; exit 1
fi
cat "$WORK/receipt.txt"
echo "SR7-SEED GATE: PASS"
