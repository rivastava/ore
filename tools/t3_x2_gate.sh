#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t3_x2_gate.sh — T3 X2 proof owner: justified synchronization.
#
# Owns, per the X2 directive:
#   identity (RuntimeTaskId alloc/enter/current, distinct from PrincipalId)
#   Lock/Guard positives P0-P12
#   negatives N1-N13 (alien/double/stale/wrong/forged/self-deadlock/
#     identity/suspension/destroy/dropped/dead-token)
#   compile rejects R1-R6 (linearity/type enforcement)
#   same-domain confusion (binding D6)
#   hosted + machine mutual exclusion (overlap witnesses)
#   contention progress (hosted bounded + machine 2-vCPU)
#   self-deadlock adjudication (both acquire paths)
#   suspension rule (task_enter SuspendHeld)
#   X1 atomic-path custody (B preservation, C mapping, source greps)
#   ablations A-F with byte-identical restoration
#   real consumers (hosted x2_consumer + machine L5)
#
# Usage: tools/t3_x2_gate.sh [workdir]   (default build/sov-t3-x2)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t3-x2}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
LANGSRC=tests/t3/x2/lang
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t3_x2_gate: head=$HEAD work=$WORK"

# ---- production freshness (the gate consumes the production path) ------------
./tools/ore.sh tests/t3/x2/lang/p1_acquire.ore "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build p1_acquire.ore"; head -5 "$WORK/fresh.err"; }

# ============================ A: language positives ==========================
accept_run() { # file, expected-stdout, label
    local src="$LANGSRC/$1" want="$2" label="$3"
    if ! ./tools/ore.sh --run "$src" > "$WORK/run_$label.out" 2> "$WORK/run_$label.err"; then
        bad "A accept-run $label (compile/run failed)"; head -3 "$WORK/run_$label.err"
        return
    fi
    if [ "$(tr '\n' ' ' < "$WORK/run_$label.out" | sed 's/ *$//')" = "$want" ]; then
        ok "A accept-run $label"
    else
        bad "A accept-run $label (got '$(tr '\n' ' ' < "$WORK/run_$label.out" | sed 's/ *$//')' want '$want')"
    fi
}
accept_run p0_identity.ore   "0 1 2 100 1 100 100 2" "p0_identity"
accept_run p1_acquire.ore    "1 1 0"     "p1_acquire"
accept_run p2_release.ore    "0 0"       "p2_release"
accept_run p3_reacquire.ore  "1"         "p3_reacquire"
accept_run p4_contend.ore    "1 2"       "p4_contend"
accept_run p5_mutex.ore      "20 0"      "p5_mutex"
accept_run p6_owner.ore      "1 1 1"     "p6_owner"
accept_run p7_visibility.ore "2"         "p7_visibility"
accept_run p8_transfer.ore   "20 0"      "p8_transfer"
accept_run p9_distinct.ore   "1"         "p9_distinct"
accept_run p10_move.ore      "1 0"       "p10_move"
accept_run p11_cleanup.ore   "80 7 0 80 9 0" "p11_cleanup"
accept_run p12_progress.ore  "60"        "p12_progress"

# rejects: compile must fail with the owning diagnostic marker
reject() { # file, marker, label
    local src="$LANGSRC/$1" marker="$2" label="$3"
    if ./tools/ore.sh "$src" "$WORK/rej_$label.s" > "$WORK/rej_$label.out" 2> "$WORK/rej_$label.err"; then
        bad "A reject $label (accepted)"
        return
    fi
    if grep -qF "$marker" "$WORK/rej_$label.err" \
       || grep -qF "$marker" "$WORK/rej_$label.out" \
       || grep -qF "$marker" "$WORK/rej_$label.s"; then
        ok "A reject $label"
    else
        bad "A reject $label (wrong diagnostic: $(head -1 "$WORK/rej_$label.err") / $(head -1 "$WORK/rej_$label.out"))"
    fi
}
reject r1_copy_guard.ore       "use of moved value"              "r1_copy_guard"
reject r2_use_after_release.ore "borrow of moved"                "r2_use_after_release"
reject r3_borrow_field.ore     "borrows cannot be stored in nominals" "r3_borrow_field"
reject r4_move_lock.ore        "borrow of moved"                 "r4_move_lock"
reject r5_int_lock.ore         "expects &T, got int"             "r5_int_lock"
reject r6_borrow_release.ore   "expects struct, got &T"          "r6_borrow_release"

# ============================ N: runtime negatives ===========================
accept_run n1_alien.ore         "2 1"       "n1_alien"
accept_run n2_same_principal.ore "1 2 10"   "n2_same_principal"
accept_run n3_double.ore        "100 3"     "n3_double"
accept_run n4_stale.ore         "100 104 3" "n4_stale"
accept_run n5_wronglock.ore     "8 104"     "n5_wronglock"
accept_run n6_forged.ore        "6 6 1"     "n6_forged"
accept_run n7_deadtoken.ore     "4 104"     "n7_deadtoken"
accept_run n8_useafter.ore      "3"         "n8_useafter"
accept_run n9_selfdeadlock.ore  "5 5"       "n9_selfdeadlock"
accept_run n10_badidentity.ore  "6 6"       "n10_badidentity"
accept_run n11_suspend.ore      "100 9 100 100" "n11_suspend"
accept_run n12_destroyheld.ore  "10 104 3"  "n12_destroyheld"
accept_run n13_dropped.ore      "0 1 5"     "n13_dropped"

# ============================ consumer (hosted) ==============================
if ./tools/ore.sh --run tests/t3/x2/x2_consumer.ore > "$WORK/consumer.out" 2> "$WORK/consumer.err"; then
    got=$(tr '\n' ' ' < "$WORK/consumer.out" | sed 's/ *$//')
    if [ "$got" = "50 0 0" ]; then ok "consumer hosted (50/0/0)"; else bad "consumer hosted (got '$got')"; fi
else
    bad "consumer hosted (compile/run failed)"
fi

# ================== B: IR event preservation across opt ======================
bcheck() { # file label
    local src="$1" label="$2"
    if ! ./seed/obecir "$src" --noopt --dump-ir > "$WORK/b_${label}_noopt.ir" 2>/dev/null; then
        bad "B $label (noopt dump failed)"; return
    fi
    if ! ./seed/obecir "$src" --dump-ir > "$WORK/b_${label}_opt.ir" 2>/dev/null; then
        bad "B $label (opt dump failed)"; return
    fi
    grep -oE 'atomic\.(load|store|rmw|cas)<[^>]*>|fence<[0-9]+>' "$WORK/b_${label}_noopt.ir" > "$WORK/b_${label}_noopt.ev" || true
    grep -oE 'atomic\.(load|store|rmw|cas)<[^>]*>|fence<[0-9]+>' "$WORK/b_${label}_opt.ir" > "$WORK/b_${label}_opt.ev" || true
    local n_noopt
    n_noopt=$(wc -l < "$WORK/b_${label}_noopt.ev" | tr -d ' ')
    if [ "$n_noopt" -eq 0 ]; then
        bad "B $label (no atomic events before opt; vacuous)"
        return
    fi
    if cmp -s "$WORK/b_${label}_noopt.ev" "$WORK/b_${label}_opt.ev"; then
        ok "B $label (events preserved: $n_noopt)"
    else
        bad "B $label (event sequence changed)"
    fi
}
bcheck "$LANGSRC/p4_contend.ore" "p4_contend"
bcheck "tests/t3/x2/machine/mutex.ore" "mutex"

# ============ C: backend mapping custody (exclusive ops, no shadow) ==========
if ! ./seed/obecir "$LANGSRC/p4_contend.ore" --backend reg > "$WORK/c_p4.s" 2> "$WORK/c_p4.err"; then
    bad "C lock asm (compile failed)"
else
    if grep -qE "ldaxr |ldxr " "$WORK/c_p4.s"; then
        ok "C acquire uses exclusive load (ldxr/ldaxr)"
    else
        bad "C acquire uses exclusive load (no ldxr/ldaxr)"
    fi
    if grep -qE "stlxr |stxr " "$WORK/c_p4.s"; then
        ok "C release uses exclusive store (stxr/stlxr)"
    else
        bad "C release uses exclusive store (no stxr/stlxr)"
    fi
fi
# Acquire-only snippet: its exclusives belong to acquisition alone (no
# release/acquire call appears in the unit, so unreferenced paths are
# dropped). Production must show acquire-ordered exclusives (ldaxr).
if ! ./seed/obecir "$LANGSRC/d_acqonly.ore" --backend reg > "$WORK/c_dacq.s" 2> "$WORK/c_dacq.err"; then
    bad "C acquire-only asm (compile failed)"
else
    if grep -qE "ldaxr " "$WORK/c_dacq.s"; then
        ok "C acquire-only path emits acquire exclusives (ldaxr)"
    else
        bad "C acquire-only path emits acquire exclusives (no ldaxr)"
    fi
fi

# ---- X1 atomic-path custody: sync.ore owns no other state mechanism --------
SYNC=stdlib/sync.ore
if grep -q "atomic_compare_exchange" "$SYNC" && grep -q "atomic_load" "$SYNC" \
   && grep -q "atomic_store" "$SYNC" && grep -q "atomic_fetch_add" "$SYNC"; then
    ok "custody X1 atomic ops present (cas/load/store/fetch_add)"
else
    bad "custody X1 atomic ops present"
fi
if grep -q "volatile_" "$SYNC"; then bad "custody no volatile (found)"; else ok "custody no volatile"; fi
if grep -q "spawn" "$SYNC"; then bad "custody no spawn surface (found)"; else ok "custody no spawn surface"; fi
if grep -q "impl Drop" "$SYNC"; then bad "custody no Drop (found)"; else ok "custody no Drop"; fi
if grep -q "extern fn" "$SYNC"; then bad "custody no extern leaves (found)"; else ok "custody no extern leaves"; fi

# ============================ E: 2-vCPU execution ============================
# Phase A: aligned exactly-once census. Phase B: free-run progress census.
if ./tools/t3_x2_litmus.sh mutex 150 > "$WORK/e_mutex.log" 2> "$WORK/e_mutex.err"; then
    linea=$(grep -E "^L5a:" "$WORK/e_mutex.log" | head -1)
    lineb=$(grep -E "^L5b:" "$WORK/e_mutex.log" | head -1)
    if [ "$linea" = "L5a: 64/0" ]; then
        ok "E mutex phase A ($linea)"
    else
        bad "E mutex phase A (got '$linea' want 'L5a: 64/0')"
    fi
    if [ "$lineb" = "L5b: 400/0" ]; then
        ok "E mutex phase B ($lineb)"
    else
        bad "E mutex phase B (got '$lineb' want 'L5b: 400/0')"
    fi
else
    bad "E mutex (harness failed)"; head -2 "$WORK/e_mutex.err"
fi

# ============================ ablations A-F ==================================
# Mutations touch ONLY stdlib/sync.ore (the X2 production surface, read as
# user source, not seed-embedded), run through the existing seed + host
# link, and are restored byte-identically (content + mtime). Expected RED is
# declared BEFORE each mutation.
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$SYNC" "$WORK/backup/sync.ore"
sha_sync=$(sha_of $SYNC)
mt_sync=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$SYNC")
restore_file() { # original-sha, label, original-mtime
    cp "$WORK/backup/sync.ore" "$SYNC"
    touch -t "$3" "$SYNC"
    if [ "$(sha_of "$SYNC")" = "$1" ]; then
        ok "ablation $2 restore byte-identical"
    else
        bad "ablation $2 restore mismatch"
    fi
}
# Direct seed+link runner (bypasses ore.sh's seed-freshness rebuild: the
# mutation is user source, not compiler source, so no rebuild is needed).
x2_run() { # src, out-label
    local src="$1" label="$2"
    local sdks
    sdks="$(xcrun --sdk macosx --show-sdk-path)"
    ./seed/obecir --backend reg "$src" > "$WORK/xr_$label.s" 2> "$WORK/xr_$label.err" || return 1
    as -arch arm64 -o "$WORK/xr_$label.o" "$WORK/xr_$label.s" 2>/dev/null || return 1
    as -arch arm64 -o "$WORK/xr_fr_$label.o" tools/free_raw_host.s 2>/dev/null || return 1
    as -arch arm64 -o "$WORK/xr_vfs_$label.o" tools/vfs_host.s 2>/dev/null || return 1
    as -arch arm64 -o "$WORK/xr_clk_$label.o" tools/clock_host.s 2>/dev/null || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$WORK/xr_$label.bin" \
        "$WORK/xr_$label.o" "$WORK/xr_fr_$label.o" "$WORK/xr_vfs_$label.o" "$WORK/xr_clk_$label.o" \
        -lSystem -syslibroot "$sdks" 2>/dev/null || return 1
    "$WORK/xr_$label.bin"
    return "$?"
}

# A: owner conflation (every LIVE identity compares equal, unlocked stays
# distinct: the faithful shared-principal shape). Expected RED: the contender
# observes Deadlock (conflated with the owner) and the same-domain alien
# release is accepted.
echo "[note] ablation A declares RED: n2 alien accepted under conflation"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn sync_same_owner(a: int, b: int) -> int {
    if (a == b) { return 1; }
    return 0;
}"""
assert old in s, "ablation A anchor"
s = s.replace(old, """fn sync_same_owner(a: int, b: int) -> int {
    if (a == 0) {
        if (b == 0) { return 1; }
        return 0;
    }
    if (b == 0) { return 0; }
    return 1;
}""", 1)
open(p, 'w').write(s)
PY
x2_run "$LANGSRC/n2_same_principal.ore" "ablA" > "$WORK/ablA.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablA.out" | sed 's/ *$//')" = "5 101 102" ]; then
    ok "ablation A conflation RED (alien accepted: 5 101 102)"
else
    bad "ablation A did not flip RED (got '$(tr '\n' ' ' < "$WORK/ablA.out" | sed 's/ *$//')')"
fi
restore_file "$sha_sync" "A" "$mt_sync"

# B: owner-validation removal in release. Expected RED: alien release accepted.
echo "[note] ablation B declares RED: n1 alien accepted without validation"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (sync_same_owner(g.owner, me.id) == 0) { return SyncErr(Alien); }"""
assert old in s, "ablation B anchor"
s = s.replace(old, """    if (0 == 1) { return SyncErr(Alien); }""", 1)
open(p, 'w').write(s)
PY
x2_run "$LANGSRC/n1_alien.ore" "ablB" > "$WORK/ablB.out" 2>&1
if [ "$(head -1 "$WORK/ablB.out")" = "100" ]; then
    ok "ablation B owner-check removal RED (alien accepted)"
else
    bad "ablation B did not flip RED (got '$(tr '\n' ' ' < "$WORK/ablB.out" | sed 's/ *$//')')"
fi
restore_file "$sha_sync" "B" "$mt_sync"

# C: live-token check removal. Expected RED: a dead token releases the lock.
echo "[note] ablation C declares RED: n7 dead token accepted without live check"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (g.live != 1) { return SyncErr(AlreadyReleased); }"""
assert old in s, "ablation C anchor"
s = s.replace(old, """    if (0 == 1) { return SyncErr(AlreadyReleased); }""", 1)
open(p, 'w').write(s)
PY
x2_run "$LANGSRC/n7_deadtoken.ore" "ablC" > "$WORK/ablC.out" 2>&1
if [ "$(head -1 "$WORK/ablC.out")" = "100" ]; then
    ok "ablation C live-check removal RED (dead token accepted)"
else
    bad "ablation C did not flip RED (got '$(tr '\n' ' ' < "$WORK/ablC.out" | sed 's/ *$//')')"
fi
restore_file "$sha_sync" "C" "$mt_sync"

# D: X1 atomic-path bypass (CAS -> load/store pair on BOTH acquire paths:
# try and blocking; the release CAS stays, as does the cursor fetch_add).
# Expected RED, X1-D-shaped: the acquire-only snippet's mapping loses every
# acquire-ordered exclusive (ldaxr/stlxr vanish; only the cursor's relaxed
# ldxr/stxr residue remains). A machine census is deliberately NOT the
# headline: single-threaded TCG serializes free-run episodes, so even the
# bypassed protocol cannot be forced to overlap there (recorded platform
# finding); exclusion authority is the X1 CAS chain plus this use-evidence.
echo "[note] ablation D declares RED: acquire path loses exclusives"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old_try = """    if (sync_state_cas_acq(s, 0, me.id) == 1) {
        sync_held_set(me.id - 1, sync_held_at(me.id - 1) + 1);
        sync_wait_set(me.id - 1, 0);
        return SyncOk(Guard(s, me.id, 1, SyncSeal(atomic_new(0))));
    }
    sync_wait_set(me.id - 1, s + 1);
    return SyncErr(Busy);
}"""
assert old_try in s, "ablation D try anchor"
new_try = """    var obsD = sync_state_load_acq(s);
    if (obsD != 0) {
        sync_wait_set(me.id - 1, s + 1);
        return SyncErr(Busy);
    }
    sync_state_store_rel(s, me.id);
    sync_held_set(me.id - 1, sync_held_at(me.id - 1) + 1);
    sync_wait_set(me.id - 1, 0);
    return SyncOk(Guard(s, me.id, 1, SyncSeal(atomic_new(0))));
}"""
s = s.replace(old_try, new_try, 1)
old_blk = """    var done = 0;
    while (done == 0) {
        if (sync_state_cas_acq(s, 0, me.id) == 1) {
            done = 1;
        } else {
            sync_wait_set(me.id - 1, s + 1);
            while (sync_state_load_acq(s) != 0) { }
        }
    }"""
assert old_blk in s, "ablation D blocking anchor"
new_blk = """    var done = 0;
    while (done == 0) {
        var obsB = sync_state_load_acq(s);
        if (obsB == 0) {
            sync_state_store_rel(s, me.id);
            done = 1;
        } else {
            sync_wait_set(me.id - 1, s + 1);
            while (sync_state_load_acq(s) != 0) { }
        }
    }"""
s = s.replace(old_blk, new_blk, 1)
open(p, 'w').write(s)
PY
if ./seed/obecir "$LANGSRC/d_acqonly.ore" --backend reg > "$WORK/ablD.s" 2> "$WORK/ablD.err"; then
    if grep -qE "ldaxr |stlxr " "$WORK/ablD.s"; then
        bad "ablation D did not flip RED (acquire exclusives still emitted)"
    else
        ok "ablation D atomic bypass RED (ldaxr/stlxr gone from acquire path)"
    fi
else
    bad "ablation D (compile failed)"
fi
restore_file "$sha_sync" "D" "$mt_sync"

# E: self-deadlock detection removal in try_acquire. Expected RED: the
# self-acquire reports Busy instead of Deadlock. (The blocking path keeps
# its check: without it a self-acquire could never terminate, which is why
# the check is adjudication rather than optimization.)
echo "[note] ablation E declares RED: n9 self-acquire loses Deadlock"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (sync_same_owner(st, me.id) == 1) { return SyncErr(Deadlock); }
    if (st != 0) {
        sync_wait_set(me.id - 1, s + 1);
        return SyncErr(Busy);
    }"""
assert old in s, "ablation E anchor"
s = s.replace(old, """    if (st != 0) {
        sync_wait_set(me.id - 1, s + 1);
        return SyncErr(Busy);
    }""", 1)
open(p, 'w').write(s)
PY
x2_run "$LANGSRC/n9_selfdeadlock.ore" "ablE" > "$WORK/ablE.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablE.out" | sed 's/ *$//')" = "1 5" ]; then
    ok "ablation E self-check removal RED (Busy instead of Deadlock)"
else
    bad "ablation E did not flip RED (got '$(tr '\n' ' ' < "$WORK/ablE.out" | sed 's/ *$//')')"
fi
restore_file "$sha_sync" "E" "$mt_sync"

# F: suspension-guard removal in task_enter. Expected RED: switching away
# while holding a Guard is accepted.
echo "[note] ablation F declares RED: n11 hold-across-suspend accepted"
python3 - "$SYNC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            if (sync_held_at(out - 1) != 0) { return SyncErr(SuspendHeld); }"""
assert old in s, "ablation F anchor"
s = s.replace(old, """            if (0 == 1) { return SyncErr(SuspendHeld); }""", 1)
open(p, 'w').write(s)
PY
x2_run "$LANGSRC/n11_suspend.ore" "ablF" > "$WORK/ablF.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablF.out" | sed 's/ *$//')" = "100 100 100 100" ]; then
    ok "ablation F suspend-guard removal RED (switch accepted)"
else
    bad "ablation F did not flip RED (got '$(tr '\n' ' ' < "$WORK/ablF.out" | sed 's/ *$//')')"
fi
restore_file "$sha_sync" "F" "$mt_sync"

# ================================ receipt ====================================
echo "t3_x2_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t3-x2
status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
cat "$WORK/receipt.txt"
if [ "$fail" -ne 0 ]; then
    echo "T3-X2 GATE: FAIL"
    exit 1
fi
echo "T3-X2 GATE: PASS"
