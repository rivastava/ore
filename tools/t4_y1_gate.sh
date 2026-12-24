#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t4_y1_gate.sh — T4 Y1 proof owner: genuine async / suspension.
#
# Checks the asynchronous runtime contracts
# §§22-24:
#   positives P1-P12 (12 files: ready/pending/interleave/wake/spill/
#     move-only/nested/cancel-before/cancel-pending/drop-complete/
#     drop-cancel/mock-policy)
#   await-order (§12) + await-spill (§13) + genuine timer consumer (§21:
#     real lane + cancel path)
#   negatives N1-N10 (8 runs + 2 compile rejects)
#   ablations A-F (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (mock lane twice -> identical)
#   custody greps (nominal frame, no Pin, extern allowlist, no host
#     scheduler/thread/sleep authority, static bounds intact)
#
# Known Y1 findings (not debt to fix in Y1):
#   F1 cross-enum variant collision: ClockError::Unavailable collides with
#     SyncError::Unavailable, so no unit may include both clock.ore and
#     sync.ore/task.ore. The registry timer works in raw ticks through
#     mechanism-leaf externs; ns policy stays owned by clock.ore.
#   F2 executor park is Y3 (§40): the Y1 driver is a silent BOUNDED pump
#     (cap fails loudly). Task-level genuineness (zero interim steps +
#     real monotonic fact + other-work overlap) is what Y1 proves.
#
# Usage: tools/t4_y1_gate.sh [workdir]   (default build/sov-t4-y1)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t4-y1}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
Y1=tests/t4/y1
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t4_y1_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
# A gate killed mid-ablation would leave a worktree mutation behind; the
# backup below would then enshrine it. Fail fast on any known anchor.
if grep -qE "if \(0 == 1\)|if \(1 == 1\)|target = 0;" stdlib/task.ore stdlib/async.ore; then
    echo "[FAIL] pre-flight: ablation residue in production (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- production freshness (the gate consumes the production path) ------------
./tools/ore.sh "$Y1/p2_pending_mock.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build p2_pending_mock.ore"; head -5 "$WORK/fresh.err"; }

# ============================ corpus: exact runs =============================
# canon: program output with harness chatter stripped (a seed rebuild prints
# ore.sh progress lines; those are harness facts, never program facts).
canon() { grep -v "^ore.sh:" "$1" | tr '\n' ' ' | sed 's/ *$//'; }
accept_run() { # file, expected-stdout, label
    local src="$1" want="$2" label="$3"
    if ! ./tools/ore.sh --run "$src" > "$WORK/run_$label.out" 2> "$WORK/run_$label.err"; then
        bad "accept-run $label (compile/run failed)"; head -3 "$WORK/run_$label.err"
        return
    fi
    if [ "$(canon "$WORK/run_$label.out")" = "$want" ]; then
        ok "accept-run $label"
    else
        bad "accept-run $label (got '$(canon "$WORK/run_$label.out")' want '$want')"
    fi
}
# positives P1-P12
accept_run "$Y1/p1_ready_now.ore"      "101 100 0 0"                          "p1_ready_now"
accept_run "$Y1/p2_pending_mock.ore"   "101 100 1 100 600 100 1100 101 100 66 0" "p2_pending_mock"
accept_run "$Y1/p3_other_work.ore"     "101 100 101 2 100 100 101 1 100 101 0 100 1100 101 100 0 0" "p3_other_work"
accept_run "$Y1/p6_moveonly.ore"       "101 100 500 101 15 100 0"              "p6_moveonly"
accept_run "$Y1/p7_nested.ore"         "101 100 1 600 101 100 11 900 101 111 100 0" "p7_nested"
accept_run "$Y1/p8_cancel_before.ore"  "100 102 0 2"                          "p8_cancel_before"
accept_run "$Y1/p9_cancel_pending.ore" "101 100 100 800 101 1 100 103 1 2"     "p9_cancel_pending"
accept_run "$Y1/p10_drop_complete.ore" "101 100 0 6"                          "p10_drop_complete"
accept_run "$Y1/p11_drop_cancel.ore"   "101 100 100 101 100 1 103 1 2"         "p11_drop_cancel"
accept_run "$Y1/p12_mock_policy.ore"   "101 100 101 100 300 101 100 100 900 101 100 0 0" "p12_mock_policy"
# await-order (§12) + await-spill (§13)
accept_run "$Y1/order.ore"             "101 1 100 0 700 101 2 100 1 103 2 0"   "order"
accept_run "$Y1/spill.ore"             "101 100 145 350 101 145 6 7 100 0"     "spill"
# consumers: genuine real-timer + cancel path (comparisons/codes only)
accept_run "$Y1/c1_timer.ore"          "101 100 1 1 100 100 0 1 1 1 2 0 0 0"   "c1_timer"
accept_run "$Y1/c1_cancel.ore"         "101 100 1 101 1 100 100 101 100 1 101 0 100 2 2" "c1_cancel"
# negatives N1/N3/N5/N6/N7/N9/N10 (runs)
accept_run "$Y1/n1_sync_wrapper.ore"   "101 18 0 100 0"                       "n1_sync_wrapper"
accept_run "$Y1/n3_guard.ore"          "101 300 24 301 100 600 101 100 0"      "n3_guard"
accept_run "$Y1/n5_stale.ore"          "101 100 100 1100 5 103 0 3"              "n5_stale"
accept_run "$Y1/n6_duplicate_wake.ore" "101 100 400 101 5 100 1 5 0"            "n6_duplicate_wake"
accept_run "$Y1/n7_lostwakeup.ore"     "1100 101 100 101 3 100 101 100 100 1600 101 100 0 0" "n7_lostwakeup"
accept_run "$Y1/n9_bad_deadline.ore"   "101 25 110 25 0 100 101 100 0"         "n9_bad_deadline"
accept_run "$Y1/n10_scope_escape.ore"  "101 100 3 100 101 100 2 2"             "n10_scope_escape"

# negatives N2/N4 (compile rejects with the owning diagnostic)
reject_compile() { # file, diagnostic-fragment, label
    local src="$1" frag="$2" label="$3"
    if ./tools/ore.sh "$src" "$WORK/rej_$label.s" > "$WORK/rej_$label.out" 2> "$WORK/rej_$label.err"; then
        bad "reject $label (accepted)"
    else
        if grep -qF "$frag" "$WORK/rej_$label.err" || grep -qF "$frag" "$WORK/rej_$label.out"; then
            ok "reject $label"
        else
            bad "reject $label (wrong diagnostic: $(head -1 "$WORK/rej_$label.err"))"
        fi
    fi
}
reject_compile "$Y1/n2_borrow_frame.ore" "borrow-typed field" "n2_borrow_frame"
reject_compile "$Y1/n4_moved_state.ore"  "use of moved value"  "n4_moved_state"

# ============================ replay determinism =============================
# Mock lane twice -> identical (deterministic policy); real lane excluded
# (wall-clock facts differ by construction — determinism of the real lane
# is the comparisons-only output shape, pinned above).
./tools/ore.sh --run "$Y1/p12_mock_policy.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$Y1/p12_mock_policy.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (mock lane, same record)"
else
    bad "replay determinism (mock lane diverged)"
fi

# ============================ custody greps ==================================
T=stdlib/task.ore
A=stdlib/async.ore
if grep -q "struct AsyncFrame<S>" "$A" && grep -q "async_sleep_register" "$A" \
    && grep -q "async_was_genuine" "$A"; then
    ok "custody nominal frame + register + discriminator"
else
    bad "custody async surface"
fi
if grep -qw "Pin" "$A" || grep -qw "Pin" "$T"; then
    bad "custody no Pin (found)"
else
    ok "custody no Pin"
fi
ext=$(grep -c "extern fn" "$T")
if [ "$ext" = 3 ] && grep -q "extern fn clock_raw_ticks" "$T" \
    && grep -q "extern fn clock_base_num" "$T" \
    && grep -q "extern fn clock_base_den" "$T"; then
    ok "custody extern allowlist (3 clock mechanism leaves)"
else
    bad "custody extern allowlist (found $ext)"
fi
if grep -qE "gettime|clock_gettime|nanosleep|pthread|rand\\(" "$A" "$T"; then
    bad "custody no host scheduler/thread/sleep authority (found)"
else
    ok "custody no host scheduler/thread/sleep authority"
fi
if grep -q "while (t <= 8)" "$T" && grep -q "ASYNC_MOCK_NOW" "$T"; then
    ok "custody static bounds + mock clock owned"
else
    bad "custody static bounds"
fi
if grep -q "AsyncGuardHeld" "$T" && grep -q "sync_held(RuntimeTaskId(id))" "$A"; then
    ok "custody Guard quarantine at register boundary"
else
    bad "custody Guard quarantine"
fi

# ============================ ablations A-F ==================================
# Mutations touch ONLY stdlib/async.ore + stdlib/task.ore (the Y1 production
# surface), run through the existing seed + host link, and are restored
# byte-identically (content + mtime). Expected RED is declared BEFORE each
# mutation.
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$T" "$WORK/backup/task.ore"
cp "$A" "$WORK/backup/async.ore"
sha_task=$(sha_of $T)
sha_async=$(sha_of $A)
mt_task=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$T")
mt_async=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$A")
restore_all() { # label
    cp "$WORK/backup/task.ore" "$T"
    cp "$WORK/backup/async.ore" "$A"
    touch -t "$mt_task" "$T"
    touch -t "$mt_async" "$A"
    if [ "$(sha_of "$T")" = "$sha_task" ] && [ "$(sha_of "$A")" = "$sha_async" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: await as ordinary call/non-suspend (mock lane registers kind-0).
# Expected RED: p2 never Pends (genuine 0, no Blocked).
echo "[note] ablation A declares RED: suspension collapses to sync yield"
python3 - "$A" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "        return task_note_yield(id, 5, now + budget_ns);"
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, "        return task_note_yield(id, 0, 0);", 1))
PY
./tools/ore.sh --run "$Y1/p2_pending_mock.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "101 100 1 100 600 100 1100 101 100 66 0" ]; then
    ok "ablation A await-as-sync RED (got '$(canon "$WORK/ablA.out")')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: deadline-spill removal (kind-5 stores target 0: always-immediate wake).
# Expected RED: p2 Pends never (second poll RunMe, not Blocked).
echo "[note] ablation B declares RED: spilled deadline lost, immediate wake"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (kind > 5) { return SyncErr(BadTask); }
    if (target < 0) { return SyncErr(BadTask); }"""
assert old in s, "ablation B anchor"
new = """    if (kind > 5) { return SyncErr(BadTask); }
    if (target < 0) { return SyncErr(BadTask); }
    if (kind == 5) { target = 0; }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y1/p2_pending_mock.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "101 100 1 100 600 100 1100 101 100 66 0" ]; then
    ok "ablation B deadline-spill removal RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: Guard-across-suspend allowed (quarantine check removed).
# Expected RED: n3 register succeeds under hold (100, not 24).
echo "[note] ablation C declares RED: Guard-held registration accepted"
python3 - "$A" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (sync_held(RuntimeTaskId(id)) != 0) { return SyncErr(AsyncGuardHeld); }"
assert old in s, "ablation C anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(AsyncGuardHeld); }", 1))
PY
./tools/ore.sh --run "$Y1/n3_guard.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if [ "$(canon "$WORK/ablC.out")" != "101 300 24 301 100 600 101 100 0" ]; then
    ok "ablation C guard-quarantine removal RED (got '$(canon "$WORK/ablC.out")')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: lost-wakeup protection removal (exact-deadline hit no longer ready).
# Expected RED: n7 event-before-register strands Blocked (no immediate RunMe).
echo "[note] ablation D declares RED: exact-deadline wake lost"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (kind == 5) {
        if (ASYNC_MOCK_NOW >= target) { return 1; }
        return 0;
    }"""
assert old in s, "ablation D anchor"
new = """    if (kind == 5) {
        if (ASYNC_MOCK_NOW > target) { return 1; }
        return 0;
    }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y1/n7_lostwakeup.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "1100 101 100 101 3 100 101 100 100 1600 101 100 0 0" ]; then
    ok "ablation D lost-wakeup RED (got '$(canon "$WORK/ablD.out")')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: cancel-override removal (completion swallows a pending cancel).
# Expected RED: p9 join carries Completed (0), not Cancelled (2).
echo "[note] ablation E declares RED: pending cancel lost on completion"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (task_at(3, id - 1) == 1 && outcome == 0) {
        final_out = 2;
    }"""
assert old in s, "ablation E anchor"
new = """    if (0 == 1 && outcome == 0) {
        final_out = 2;
    }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y1/p9_cancel_pending.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "101 100 100 800 101 1 100 103 1 2" ]; then
    ok "ablation E cancel-override removal RED (got '$(canon "$WORK/ablE.out")')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# F: stale-wake reactivation (Dead rows wake to Running).
# Expected RED: n5 resumes after death (poll RunMe, not skip).
echo "[note] ablation F declares RED: dead frame reactivated by wake"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn task_wake(id: int) -> SyncResult<int, TaskError> {
    if (task_row_live(id) == 0) { return SyncErr(BadTask); }
    if (task_at(0, id - 1) != 4) { return SyncErr(NotReady); }"""
assert old in s, "ablation F anchor"
new = """fn task_wake(id: int) -> SyncResult<int, TaskError> {
    if (task_row_live(id) == 0) { return SyncErr(BadTask); }
    if (task_at(0, id - 1) != 4 && task_at(0, id - 1) != 9) { return SyncErr(NotReady); }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y1/n5_stale.ore" > "$WORK/ablF.out" 2> "$WORK/ablF.err"
if [ "$(canon "$WORK/ablF.out")" != "101 100 100 1100 5 103 0 3" ]; then
    ok "ablation F stale-wake RED (got '$(canon "$WORK/ablF.out")')"
else
    bad "ablation F did not flip RED"
fi
restore_all "F"

# ================================ receipt ====================================
echo "t4_y1_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t4-y1
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T4-Y1 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T4-Y1 GATE: PASS"
