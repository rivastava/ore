#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t3_x3_gate.sh — T3 X3 proof owner: structured concurrency (Scope, Task,
# join, cancel, deterministic scheduler protocol, bounded channels,
# wait-for deadlock detection, task-death adjudication).
#
# Checks the following concurrency invariants:
#   task lifecycle positives/negatives (N1/N3/N4/N5/N6/N8/N10/N15 + shapes)
#   scope discipline (N2 leak, N7 copy reject, N9 cancel, exhaust, closed)
#   channel discipline (N11/N12/N13 cap-1/close/double, N14 alien/bounds)
#   deadlock model (N16 pair + 3-cycle + mixed lock/chan; starvation both sides)
#   perturbation matrix (one explicit stream + exact outcome each; see map below)
#   failure injection (scope-cancel, child-fail, stream-cancel, kill)
#   five consumers (C1 + C1-fail + C2 + C2-cancel + C3)
#   X3-0 closure family = directive slot A (invoked, not duplicated)
#   ablations B–M per directive §38 slots (declared RED first, worktree-only,
#   byte-identical restore); K/L/M are extra load-bearing checks beyond J
#   real-consumer evidence (consumers ARE the chain rows)
#
# Matrix map (§33 bullets → witness):
#   child runs immediately / parent runs first → m_order_ab vs m_order_ba
#   producer fills first → m_fill_first; consumer blocks first → m_block_first
#   lock owner preempted / waiter runs repeatedly → m_preempt_waiter
#   cancel before work → m_cancel_shapes M7; cancel after completion → M8
#   cancel after acquisition (non-cancellable release) → t_cancel_holdrelease
#   fail before sibling starts / join before run → m_fail_order
#   close while receiver blocked → m_close_blocked
#
# Documented §14-consequence deviation (§15 letter): join adjudicates terminal
# states (Completed/Failed/Cancelled/Dead→code, live→NotReady, second→REJECT,
# alien→REJECT) but does not auto-pump live children — no dynamic dispatch
# exists, so pumping is the consumer's explicit tick loop (demonstrated in
# all five consumers and every matrix row).
#
# Usage: tools/t3_x3_gate.sh [workdir]   (default build/sov-t3-x3)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t3-x3}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
TASK=tests/t3/x3/task
SCOPE=tests/t3/x3/scope
CHAN=tests/t3/x3/chan
SCHED=tests/t3/x3/sched
ROOTC=tests/t3/x3
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t3_x3_gate: head=$HEAD work=$WORK"

# ---- production freshness (the gate consumes the production path) ------------
./tools/ore.sh "$TASK/t_p0_join.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build t_p0_join.ore"; head -5 "$WORK/fresh.err"; }

# ============================ corpus: exact runs =============================
accept_run() { # file, expected-stdout, label
    local src="$1" want="$2" label="$3"
    if ! ./tools/ore.sh --run "$src" > "$WORK/run_$label.out" 2> "$WORK/run_$label.err"; then
        bad "accept-run $label (compile/run failed)"; head -3 "$WORK/run_$label.err"
        return
    fi
    if [ "$(tr '\n' ' ' < "$WORK/run_$label.out" | sed 's/ *$//')" = "$want" ]; then
        ok "accept-run $label"
    else
        bad "accept-run $label (got '$(tr '\n' ' ' < "$WORK/run_$label.out" | sed 's/ *$//')' want '$want')"
    fi
}
# task lifecycle
accept_run "$TASK/t_p0_join.ore"        "101 1 103 6 100"                "t_p0_join"
accept_run "$TASK/t_n1_detached.ore"    "1 1"                            "t_n1_detached"
accept_run "$TASK/t_n3_double_join.ore" "101 100 0 6"                    "t_n3_double_join"
accept_run "$TASK/t_n4_alien.ore"       "101 100 9 0"                    "t_n4_alien"
accept_run "$TASK/t_n5_n6_forge.ore"    "9 9 0 9 6 11"                   "t_n5_n6_forge"
accept_run "$TASK/t_exhaust.ore"        "8 23"                           "t_exhaust"
accept_run "$TASK/t_outcome_repoll.ore" "101 10 1 103 1"                 "t_outcome_repoll"
accept_run "$TASK/t_cancel_shapes.ore"  "100 8 102 7 2 7"                "t_cancel_shapes"
accept_run "$TASK/t_cancel_override.ore" "101 100 1 2 1"                 "t_cancel_override"
accept_run "$TASK/t_n10_cleanup.ore"    "0 4 100 3 7 2 1"                "t_n10_cleanup"
accept_run "$TASK/t_cancel_lockblocked.ore" "101 300 0 4 100 0 100 3 2 1" "t_cancel_lockblocked"
accept_run "$TASK/t_cancel_holdrelease.ore" "101 300 100 301 302 303 304 2" "t_cancel_holdrelease"
accept_run "$TASK/t_n15_poison.ore"     "101 300 101 1 100 100 1 104 6 4 3" "t_n15_poison"
# scope discipline
accept_run "$SCOPE/s_ok.ore"            "1 1 6 8 100 -1"                 "s_ok"
accept_run "$SCOPE/s_n2_leak.ore"       "101 100 3 0 100"                "s_n2_leak"
accept_run "$SCOPE/s_cancel_fail.ore"   "100 12 12 3 2 2 102 2"          "s_cancel_fail"
accept_run "$SCOPE/s_closed.ore"        "100 2"                          "s_closed"
accept_run "$SCOPE/s_exhaust.ore"       "101 102 103 104 23"             "s_exhaust"
# channel discipline
accept_run "$CHAN/c_ok.ore"             "100 100 2 211 212 0 100 15 100" "c_ok"
accept_run "$CHAN/c_n11_close.ore"      "100 13 211 100 100 15 16 233 15 100" "c_n11_close"
accept_run "$CHAN/c_n14_bounds.ore"     "17 100 18 19 100 100 20 20"     "c_n14_bounds"
# scheduler: adjudication + perturbation matrix
accept_run "$SCHED/d_n16_cycle.ore"     "101 101 300 301 1 100 1 100 21" "d_n16_cycle"
accept_run "$SCHED/d_3cycle.ore"        "101 101 101 300 301 302 1 100 1 100 1 100 21" "d_3cycle"
accept_run "$SCHED/d_mixed.ore"         "101 101 300 301 13 100 1 100 21" "d_mixed"
accept_run "$SCHED/d_starved.ore"       "101 100 101 14 100 22"          "d_starved"
accept_run "$SCHED/d_send_starved.ore"  "101 300 13 100 101 100 22"      "d_send_starved"
accept_run "$SCHED/m_order_ab.ore"      "1 0 1 2"                        "m_order_ab"
accept_run "$SCHED/m_order_ba.ore"      "2 0 2 2"                        "m_order_ba"
accept_run "$SCHED/m_fill_first.ore"    "0 0 0 0 1 1 13 3 2"              "m_fill_first"
accept_run "$SCHED/m_block_first.ore"   "0 0 0 0 1 0 1 3 2"              "m_block_first"
accept_run "$SCHED/m_preempt_waiter.ore" "1 1 1 0 10 10 200 1"            "m_preempt_waiter"
accept_run "$SCHED/m_cancel_shapes.ore" "100 12 2 0 1 7 0 1"             "m_cancel_shapes"
accept_run "$SCHED/m_fail_order.ore"    "2 12 1 2 1 5 1 0 100"            "m_fail_order"
accept_run "$SCHED/m_close_blocked.ore" "0 0 1 100 2 12 102 5 1 2"        "m_close_blocked"
# consumers (real-consumer evidence; each is a chain row)
accept_run "$ROOTC/c1_qsort.ore"        "1 1 1 1 2 3 4 5 6 7 8 9 100"     "c1_qsort"
accept_run "$ROOTC/c1_qsort_fail.ore"   "1 2 12 13 13 0 1 2 101 1"        "c1_qsort_fail"
accept_run "$ROOTC/c2_prodcons.ore"     "1 0 0 21 6 100 100"              "c2_prodcons"
accept_run "$ROOTC/c2_cancel.ore"       "1 2 2 10 4 100 102"              "c2_cancel"
accept_run "$ROOTC/c3_checkpoint.ore"   "0 0 100 3 3 2 11 2 11 2 102"     "c3_checkpoint"

# N7: copying a Scope rejects (would duplicate child ownership).
if ./tools/ore.sh "$SCOPE/s_n7_copy.ore" "$WORK/rej_n7.s" > "$WORK/rej_n7.out" 2> "$WORK/rej_n7.err"; then
    bad "reject s_n7_copy (accepted)"
else
    if grep -qF "use of moved value" "$WORK/rej_n7.err" \
        || grep -qF "use of moved value" "$WORK/rej_n7.out"; then
        ok "reject s_n7_copy"
    else
        bad "reject s_n7_copy (wrong diagnostic: $(head -1 "$WORK/rej_n7.err"))"
    fi
fi

# ============================ X3-0 family (invoked) ============================
echo "--- component x3-0 family: tools/t3_x30_closure_gate.sh"
if ! ./tools/t3_x30_closure_gate.sh "$WORK/x30" > "$WORK/x30.log" 2>&1; then
    bad "x30 family gate"; tail -5 "$WORK/x30.log"
else
    ok "x30 family gate (17-check closure repair)"
fi

# ============================ replay determinism =============================
# Same stream twice -> same record (replay); swapped stream -> swapped record
# (sensitivity: the scheduler cannot ignore its input).
./tools/ore.sh --run "$SCHED/m_order_ab.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$SCHED/m_order_ab.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (same stream, same record)"
else
    bad "replay determinism (same stream diverged)"
fi
if [ "$(tr '\n' ' ' < "$WORK/replay1.out" | sed 's/ *$//')" != \
     "$(tr '\n' ' ' < "$WORK/run_m_order_ba.out" | sed 's/ *$//')" ]; then
    ok "decision sensitivity (swapped stream, swapped record)"
else
    bad "decision sensitivity (swapped stream ignored)"
fi

# ============================ custody greps ==================================
# Move-only handles (SyncSeal membership), no hidden authority.
T=stdlib/task.ore
if grep -q "seal: SyncSeal" "$T" && grep -q "struct Task<S>" "$T" \
    && grep -q "struct Scope" "$T" && grep -q "struct Chan" "$T"; then
    ok "custody handles move-only (SyncSeal in Task/Scope/Chan)"
else
    bad "custody handles move-only"
fi
# T4 Y1 amendment: exactly three clock mechanism-leaf externs are allowed
# (raw-tick timer edges). Any other
# extern is still a hidden-authority failure.
ext=$(grep -c "extern fn" "$T")
if [ "$ext" = 3 ] && grep -q "extern fn clock_raw_ticks" "$T" \
    && grep -q "extern fn clock_base_num" "$T" \
    && grep -q "extern fn clock_base_den" "$T"; then
    ok "custody extern allowlist (3 clock mechanism leaves, T4 Y1)"
else
    bad "custody extern allowlist (found $ext)"
fi
if grep -qE "sleep|gettime|clock_get|rand\\(" "$T"; then bad "custody no timing/randomness (found)"; else ok "custody no timing/randomness"; fi
if grep -q "while (t <= 8)" "$T" && grep -q "while (i < 4)" "$T"; then
    ok "custody static bounds (8 tasks / 4 scopes+channels)"
else
    bad "custody static bounds"
fi

# ============================ ablations A-J ==================================
# Mutations touch ONLY stdlib/task.ore (the X3 production surface, read as
# user source, not seed-embedded), run through the existing seed + host
# link, and are restored byte-identically (content + mtime). Expected RED is
# declared BEFORE each mutation.
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$T" "$WORK/backup/task.ore"
sha_task=$(sha_of $T)
mt_task=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$T")
restore_file() { # original-sha, label, original-mtime
    cp "$WORK/backup/task.ore" "$T"
    touch -t "$3" "$T"
    if [ "$(sha_of "$T")" = "$1" ]; then
        ok "ablation $2 restore byte-identical"
    else
        bad "ablation $2 restore mismatch"
    fi
}
# Direct seed+link runner (bypasses ore.sh's seed-freshness rebuild: the
# mutation is user source, not compiler source, so no rebuild is needed).
# NOTE: single positional input with asm on stdout (the ore.sh shape); a
# second positional reads that (missing) file and yields vacuous results.
x3_run() { # src, out-label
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

# ================== ablations B–M (directive §38 slots) =====================
# Slot A (closure capture) is owned by the invoked X3-0 family (X0-A/X0-B).
# Slots K/L/M are extra load-bearing checks beyond J (directive minimum).
# Every mutation: worktree-only, RED declared first, restored byte-identical
# (content + mtime; direct seed+link runner, no seed rebuild).

# B: scope escape — finish leak-check removal. RED: leak silently accepted.
echo "[note] ablation B declares RED: scope leak accepted without check"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (scope_at(2, sid - 1) != scope_at(1, sid - 1)) { return SyncErr(ScopeLeak); }"""
assert old in s, "ablation B anchor"
s = s.replace(old, """    if (0 == 1) { return SyncErr(ScopeLeak); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$SCOPE/s_n2_leak.ore" "ablB" > "$WORK/ablB.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablB.out" | sed 's/ *$//')" != "101 100 3 0 100" ]; then
    ok "ablation B leak-check removal RED (got '$(tr '\n' ' ' < "$WORK/ablB.out" | sed 's/ *$//')')"
else
    bad "ablation B did not flip RED"
fi
restore_file "$sha_task" "B" "$mt_task"

# C: detached task — structured-ownership requirement removal. RED: detached
# spawns (scope 0 / scope 99) accepted instead of NoScope.
echo "[note] ablation C declares RED: detached spawn accepted without scope"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
for old in ["    if (scope_id < 1) { return SyncErr(NoScope); }",
            "    if (scope_id > 4) { return SyncErr(NoScope); }",
            "    if (scope_at(0, scope_id - 1) != 1) { return SyncErr(ScopeClosed); }"]:
    assert old in s, "ablation C anchor"
    s = s.replace(old, "    if (0 == 1) { return SyncErr(NoScope); }", 1)
open(p, 'w').write(s)
PY
x3_run "$TASK/t_n1_detached.ore" "ablC" > "$WORK/ablC.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablC.out" | sed 's/ *$//')" != "1 1" ]; then
    ok "ablation C scope-requirement removal RED (got '$(tr '\n' ' ' < "$WORK/ablC.out" | sed 's/ *$//')')"
else
    bad "ablation C did not flip RED"
fi
restore_file "$sha_task" "C" "$mt_task"

# D: RuntimeTaskId confusion — channel close-authority reads a constant
# identity (every caller judged as task 1). RED: alien close accepted.
echo "[note] ablation D declares RED: alien close accepted under conflation"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (task_at(1, me - 1) != chan_at(6, c - 1)) { return SyncErr(AlienClose); }"""
assert old in s, "ablation D anchor"
s = s.replace(old, """    if (task_at(1, 0) != chan_at(6, c - 1)) { return SyncErr(AlienClose); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$CHAN/c_n14_bounds.ore" "ablD" > "$WORK/ablD.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablD.out" | sed 's/ *$//')" != "17 100 18 19 100 100 20 20" ]; then
    ok "ablation D identity-conflation RED (got '$(tr '\n' ' ' < "$WORK/ablD.out" | sed 's/ *$//')')"
else
    bad "ablation D did not flip RED"
fi
restore_file "$sha_task" "D" "$mt_task"

# E: cancellation propagation — scope-cancel fan-out removal. RED: cancelled
# scope's children run to completion instead of observing cancel.
echo "[note] ablation E declares RED: cancel no longer reaches live children"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    scope_set(5, sid - 1, 1);
    var t = 1;
    while (t <= 8) {
        if (task_row_live(t) == 1 && task_at(1, t - 1) == sid) {
            var st = task_at(0, t - 1);
            if (st == 1 || st == 2 || st == 3 || st == 4) {
                task_set(3, t - 1, 1);
            }
        }
        t = t + 1;
    }"""
assert old in s, "ablation E anchor"
s = s.replace(old, old.replace("task_set(3, t - 1, 1);", "if (0 == 1) { task_set(3, t - 1, 1); }"), 1)
open(p, 'w').write(s)
PY
x3_run "$SCOPE/s_cancel_fail.ore" "ablE" > "$WORK/ablE.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablE.out" | sed 's/ *$//')" != "100 12 12 3 2 2 102 2" ]; then
    ok "ablation E cancel-propagation removal RED (got '$(tr '\n' ' ' < "$WORK/ablE.out" | sed 's/ *$//')')"
else
    bad "ablation E did not flip RED"
fi
restore_file "$sha_task" "E" "$mt_task"

# E2: first-failure sibling-cancel removal (second half of propagation: a
# failing child no longer cancels siblings). RED: sibling runs on.
echo "[note] ablation E2 declares RED: failing child no longer cancels siblings"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (scope_at(4, sid - 1) < 0) {
        scope_set(4, sid - 1, outcome);
    }
    var t = 1;
    while (t <= 8) {
        if (task_row_live(t) == 1 && task_at(1, t - 1) == sid) {
            var st = task_at(0, t - 1);
            if (st == 1 || st == 2 || st == 3 || st == 4) {
                task_set(3, t - 1, 1);
            }
        }
        t = t + 1;
    }"""
assert old in s, "ablation E2 anchor"
s = s.replace(old, old.replace("task_set(3, t - 1, 1);", "if (0 == 1) { task_set(3, t - 1, 1); }"), 1)
open(p, 'w').write(s)
PY
x3_run "$ROOTC/c1_qsort_fail.ore" "ablE2" > "$WORK/ablE2.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablE2.out" | sed 's/ *$//')" != "1 2 12 13 13 0 1 2 101 1" ]; then
    ok "ablation E2 first-failure removal RED (got '$(tr '\n' ' ' < "$WORK/ablE2.out" | sed 's/ *$//')')"
else
    bad "ablation E2 did not flip RED"
fi
restore_file "$sha_task" "E2" "$mt_task"

# F: join ownership — exactly-once removal. RED: double join succeeds.
echo "[note] ablation F declares RED: double join accepted without Joined state"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (st == 8) { return SyncErr(AlreadyJoined); }"""
assert old in s, "ablation F anchor"
s = s.replace(old, """    if (0 == 1) { return SyncErr(AlreadyJoined); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$TASK/t_n3_double_join.ore" "ablF" > "$WORK/ablF.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablF.out" | sed 's/ *$//')" != "101 100 0 6" ]; then
    ok "ablation F join-once removal RED (got '$(tr '\n' ' ' < "$WORK/ablF.out" | sed 's/ *$//')')"
else
    bad "ablation F did not flip RED"
fi
restore_file "$sha_task" "F" "$mt_task"

# G: channel capacity — Full-check removal. RED: bounded buffer overwritten.
echo "[note] ablation G declares RED: full channel overwritten"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            } else if (chan_at(4, c - 1) >= chan_at(1, c - 1)) {
                code = 12;"""
assert old in s, "ablation G anchor"
s = s.replace(old, """            } else if (0 == 1) {
                code = 12;""", 1)
open(p, 'w').write(s)
PY
x3_run "$CHAN/c_n11_close.ore" "ablG" > "$WORK/ablG.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablG.out" | sed 's/ *$//')" != "100 13 211 100 100 15 16 233 15 100" ]; then
    ok "ablation G full-check removal RED (got '$(tr '\n' ' ' < "$WORK/ablG.out" | sed 's/ *$//')')"
else
    bad "ablation G did not flip RED"
fi
restore_file "$sha_task" "G" "$mt_task"

# H: scheduler determinism — no-progress adjudication disabled (the wait-edge
# records and fixpoint that replay/sensitivity rest on report perpetual
# progress). RED: cycle and starvation proofs collapse to progress.
echo "[note] ablation H declares RED: deadlock/starvation proofs report progress"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (stuck == 0) { return SyncOk(1); }"""
assert old in s, "ablation H anchor"
s = s.replace(old, """    if (1 == 1) { return SyncOk(1); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$SCHED/d_n16_cycle.ore" "ablH" > "$WORK/ablH.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablH.out" | sed 's/ *$//')" != "101 101 300 301 1 100 1 100 21" ]; then
    ok "ablation H adjudication removal RED (got '$(tr '\n' ' ' < "$WORK/ablH.out" | sed 's/ *$//')')"
else
    bad "ablation H did not flip RED"
fi
restore_file "$sha_task" "H" "$mt_task"

# I: deadlock detector — wait-for cycle walk removal (Starved remains).
# RED: two-task cycle misreported as Starved.
echo "[note] ablation I declares RED: wait-for cycle misreported as Starved"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """                if (dead_walk(c, c, sid, 0) == 1) { return SyncErr(TaskDeadlock); }"""
assert old in s, "ablation I anchor"
s = s.replace(old, """                if (0 == 1) { return SyncErr(TaskDeadlock); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$SCHED/d_n16_cycle.ore" "ablI" > "$WORK/ablI.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablI.out" | sed 's/ *$//')" != "101 101 300 301 1 100 1 100 21" ]; then
    ok "ablation I deadlock-check removal RED (got '$(tr '\n' ' ' < "$WORK/ablI.out" | sed 's/ *$//')')"
else
    bad "ablation I did not flip RED"
fi
restore_file "$sha_task" "I" "$mt_task"

# J: dead-owner adjudication — kill poison removal. RED: waiter stranded.
echo "[note] ablation J declares RED: dead-owner poison never recorded"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        if (sync_lock_state(s) == id) {
            poison_set(s, id);
        }"""
assert old in s, "ablation J anchor"
s = s.replace(old, """        if (0 == 1) {
            poison_set(s, id);
        }""", 1)
open(p, 'w').write(s)
PY
x3_run "$TASK/t_n15_poison.ore" "ablJ" > "$WORK/ablJ.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablJ.out" | sed 's/ *$//')" != "101 300 101 1 100 100 1 104 6 4 3" ]; then
    ok "ablation J poison removal RED (got '$(tr '\n' ' ' < "$WORK/ablJ.out" | sed 's/ *$//')')"
else
    bad "ablation J did not flip RED"
fi
restore_file "$sha_task" "J" "$mt_task"

# K (extra): note_done cancel-override removal. RED: ignored cancel is lost.
echo "[note] ablation K declares RED: completion swallows pending cancel"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (task_at(3, id - 1) == 1 && outcome == 0) {
        final_out = 2;
    }"""
assert old in s, "ablation K anchor"
s = s.replace(old, """    if (0 == 1 && outcome == 0) {
        final_out = 2;
    }""", 1)
open(p, 'w').write(s)
PY
x3_run "$TASK/t_cancel_override.ore" "ablK" > "$WORK/ablK.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablK.out" | sed 's/ *$//')" != "101 100 1 2 1" ]; then
    ok "ablation K cancel-override removal RED (got '$(tr '\n' ' ' < "$WORK/ablK.out" | sed 's/ *$//')')"
else
    bad "ablation K did not flip RED"
fi
restore_file "$sha_task" "K" "$mt_task"

# L (extra): never-started cancel observation removal. RED: cancelled task runs.
echo "[note] ablation L declares RED: cancel-before-start executes the body"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (task_at(3, id - 1) == 1) {
        if (st == 1) {"""
assert old in s, "ablation L anchor"
s = s.replace(old, """    if (0 == 1) {
        if (st == 1) {""", 1)
open(p, 'w').write(s)
PY
x3_run "$SCHED/m_cancel_shapes.ore" "ablL" > "$WORK/ablL.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablL.out" | sed 's/ *$//')" != "100 12 2 0 1 7 0 1" ]; then
    ok "ablation L cancel-observation removal RED (got '$(tr '\n' ' ' < "$WORK/ablL.out" | sed 's/ *$//')')"
else
    bad "ablation L did not flip RED"
fi
restore_file "$sha_task" "L" "$mt_task"

# M (extra): channel close-authority removal. RED: cross-scope close accepted.
echo "[note] ablation M declares RED: cross-scope close accepted"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (task_at(1, me - 1) != chan_at(6, c - 1)) { return SyncErr(AlienClose); }"""
assert old in s, "ablation M anchor"
s = s.replace(old, """    if (0 == 1) { return SyncErr(AlienClose); }""", 1)
open(p, 'w').write(s)
PY
x3_run "$CHAN/c_n14_bounds.ore" "ablM" > "$WORK/ablM.out" 2>&1
if [ "$(tr '\n' ' ' < "$WORK/ablM.out" | sed 's/ *$//')" != "17 100 18 19 100 100 20 20" ]; then
    ok "ablation M close-authority removal RED (got '$(tr '\n' ' ' < "$WORK/ablM.out" | sed 's/ *$//')')"
else
    bad "ablation M did not flip RED"
fi
restore_file "$sha_task" "M" "$mt_task"

# ================================ receipt ====================================
echo "t3_x3_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t3-x3
status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
cat "$WORK/receipt.txt"
if [ "$fail" -ne 0 ]; then
    echo "T3-X3 GATE: FAIL"
    exit 1
fi
echo "T3-X3 GATE: PASS"
