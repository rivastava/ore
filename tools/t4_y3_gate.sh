#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t4_y3_gate.sh — T4 Y3 proof owner: integrated executor/runtime.
#
# Owns, per the T4 directive §§36-49 over the Y1/Y2 registry:
#   ready queue (bounded 8, FIFO, dup-coalesced, stale-skipping, explicit
#     exhaustion — overflow unreachable under the 8-row bound, still fallible)
#   poll/step contract (registry verdicts + orphan rejection + accounting)
#   quiescence adjudication (progress / PARKED-one-pass / deadlock /
#     starved / all-terminal — never a timeout, never a spin)
#   cancel+event race (exactly one terminal, retire-once)
#   scope teardown fan-out (no async child outlives Scope)
#   blocking-I/O policy fact (BLOCKING=1; async completion = NO)
#   deterministic replay (id-order stream; file run twice -> identical)
#   timer+channel mixed dual edge
#   integration consumer (§46) + focused stress (§47, informational measures
#     + structural gates)
#   negatives N1-N12 (orphan/dup/stale/lost/race/escape/guard/file-honesty/
#     cleanup/overflow/hidden-scheduler/dead-as-sleep mapped to files below)
#   ablations A-I (declared RED first, worktree-only, byte-identical restore)
#   custody greps (executor surface owned, no host authority, allowlists)
#
# Y3 finding F3: vfs.ore cannot join the async closure (F1-class variant
# collision), so file-from-async runs as documented blocking steps; the
# async-file-completion claim stays NO and VFS truth stays with T2's gates.
#
# Usage: tools/t4_y3_gate.sh [workdir]   (default build/sov-t4-y3)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t4-y3}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
Y3=tests/t4/y3
Y1=tests/t4/y1
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t4_y3_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
if grep -qE "if \(0 == 1\)|if \(1 == 1\)|target = 0;|kind2 = 0|target2 = 0" stdlib/task.ore stdlib/async.ore stdlib/exec.ore; then
    echo "[FAIL] pre-flight: possible ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$Y3/e1_ready_queue.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build e1_ready_queue.ore"; head -5 "$WORK/fresh.err"; }

# ============================ corpus: exact runs =============================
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
accept_run "$Y3/e1_ready_queue.ore"     "101 101 101 101 101 101 101 101 100 100 2 8 1 2 3 4 5 6 7 8 0 0" "e1_ready_queue"
accept_run "$Y3/e2_poll_contract.ore"   "101 5 100 101 100 103 4 101 100 100 26 100 3 0" "e2_poll_contract"
accept_run "$Y3/e3_quiesce.ore"         "101 100 102 101 100 101 1 101 101 300 301 1 100 1 100 21 101 100 22" "e3_quiesce"
accept_run "$Y3/e4_cancel_wake.ore"     "101 100 100 700 101 101 100 1 100 1 2" "e4_cancel_wake"
accept_run "$Y3/e5_scope_drain.ore"     "101 100 101 100 101 103 101 101 100 101 101 100 101 100 2 2 2 2 2" "e5_scope_drain"
accept_run "$Y3/e6_file_policy.ore"     "1 101 3 101 100 0" "e6_file_policy"
accept_run "$Y3/e7_replay.ore"          "101 100 100 100 800 101 1104 105 100 0" "e7_replay"
accept_run "$Y3/e8_timer_channel_mix.ore" "101 100 700 101 0 100 5 101 100 100 101 131 100 101 100 101 100 100 101 141 100 0 0 0 0" "e8_timer_channel_mix"
accept_run "$Y3/x1_detached.ore"        "1 1" "x1_detached"
accept_run "$Y3/c3_integration.ore"     "101 100 101 100 600 101 100 101 100 101 177 2 1 100 900 101 101 100 0 0 101 100 101 101 101 100 1 2 2" "c3_integration"
accept_run "$Y3/t_stress.ore"           "20 101 10 5 101 100 1 1 0 5 101 100 101 100 0 52 100 0 0" "t_stress"

# ============================ replay determinism =============================
./tools/ore.sh --run "$Y3/e7_replay.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$Y3/e7_replay.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (id-order stream, same record)"
else
    bad "replay determinism (id-order stream diverged)"
fi
./tools/ore.sh --run "$Y3/c3_integration.ore" > "$WORK/replay3.out" 2>/dev/null
./tools/ore.sh --run "$Y3/c3_integration.ore" > "$WORK/replay4.out" 2>/dev/null
if cmp -s "$WORK/replay3.out" "$WORK/replay4.out"; then
    ok "replay determinism (integration consumer, same record)"
else
    bad "replay determinism (integration consumer diverged)"
fi

# ============================ custody greps ==================================
T=stdlib/task.ore
A=stdlib/async.ore
E=stdlib/exec.ore
if grep -q "fn exec_ready_push" "$E" && grep -q "fn exec_ready_pop" "$E" \
    && grep -q "fn exec_poll" "$E" && grep -q "fn exec_quiesce" "$E" \
    && grep -q "fn exec_local_retire" "$E" && grep -q "fn exec_scope_drain" "$E" \
    && grep -q "fn exec_file_policy" "$E"; then
    ok "custody executor surface owned"
else
    bad "custody executor surface"
fi
if grep -qE "gettime|clock_gettime|nanosleep|pthread|rand\\(|sleep\\(" "$E"; then
    bad "custody no host scheduler/thread/sleep authority (found)"
else
    ok "custody no host scheduler/thread/sleep authority"
fi
ext=$(grep -c "extern fn" "$T")
if [ "$ext" = 3 ]; then
    ok "custody extern allowlist (3 clock mechanism leaves)"
else
    bad "custody extern allowlist (found $ext)"
fi
if grep -q "extern fn" "$E"; then
    bad "custody exec declares no externs (found)"
else
    ok "custody exec declares no externs"
fi
if grep -qw "Pin" "$E" || grep -qw "Pin" "$T" || grep -qw "Pin" "$A"; then
    bad "custody no Pin (found)"
else
    ok "custody no Pin"
fi

# ============================ ablations A-I ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$T" "$WORK/backup/task.ore"
cp "$A" "$WORK/backup/async.ore"
cp "$E" "$WORK/backup/exec.ore"
sha_task=$(sha_of $T)
sha_async=$(sha_of $A)
sha_exec=$(sha_of $E)
mt_task=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$T")
mt_async=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$A")
mt_exec=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$E")
restore_all() { # label
    cp "$WORK/backup/task.ore" "$T"
    cp "$WORK/backup/async.ore" "$A"
    cp "$WORK/backup/exec.ore" "$E"
    touch -t "$mt_task" "$T"
    touch -t "$mt_async" "$A"
    touch -t "$mt_exec" "$E"
    if [ "$(sha_of "$T")" = "$sha_task" ] && [ "$(sha_of "$A")" = "$sha_async" ] \
        && [ "$(sha_of "$E")" = "$sha_exec" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: ready dedupe removal. Expected RED: e1 double-queues (exhaustion 23s).
echo "[note] ablation A declares RED: duplicate readiness double-executes"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        if (exq_at(i) == id) {
            EX_WAKE_DUP = EX_WAKE_DUP + 1;
            return SyncOk(0);
        }"""
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, """        if (0 == 1) {
            EX_WAKE_DUP = EX_WAKE_DUP + 1;
            return SyncOk(0);
        }""", 1))
PY
./tools/ore.sh --run "$Y3/e1_ready_queue.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "101 101 101 101 101 101 101 101 100 100 2 8 1 2 3 4 5 6 7 8 0 0" ]; then
    ok "ablation A dedupe removal RED (got '$(canon "$WORK/ablA.out")')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: dual-registration second-edge drop. Expected RED: e8 chan-side strand.
echo "[note] ablation B declares RED: select second source never wakes"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    task_set(4, id - 1, kind1);
    task_set(5, id - 1, target1);
    task_set(6, id - 1, kind2);
    task_set(7, id - 1, target2);"""
assert old in s, "ablation B anchor"
new = """    task_set(4, id - 1, kind1);
    task_set(5, id - 1, target1);
    task_set(6, id - 1, 0);
    task_set(7, id - 1, 0);"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y3/e8_timer_channel_mix.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "101 100 700 101 0 100 5 101 100 100 101 131 100 101 100 101 100 100 101 141 100 0 0 0 0" ]; then
    ok "ablation B second-edge drop RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: Scope ownership bypass (spawn accepts scope 0). Expected RED: detached.
echo "[note] ablation C declares RED: detached spawn accepted"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (scope_id < 1) { return SyncErr(NoScope); }"
assert old in s, "ablation C anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(NoScope); }", 1))
PY
./tools/ore.sh --run "$Y3/x1_detached.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if [ "$(canon "$WORK/ablC.out")" != "1 1" ]; then
    ok "ablation C scope-bypass RED (got '$(canon "$WORK/ablC.out")')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: cancel observation removal (Blocked+flag stays Blocked).
# Expected RED: e4 never observes (cleanup never runs).
echo "[note] ablation D declares RED: pending cancel never observed"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        task_set(0, id - 1, 3);
        return SyncOk(1);
    }
    if (st == 4) {"""
assert old in s, "ablation D anchor"
new = """        task_set(0, id - 1, 3);
        return SyncOk(0);
    }
    if (st == 4) {"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y3/e4_cancel_wake.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "101 100 100 700 101 101 100 1 100 1 2" ]; then
    ok "ablation D cancel-observation removal RED (got '$(canon "$WORK/ablD.out")')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: timer-event handoff removal. Expected RED: genuine timer never wakes.
# (Witness is the Y1 genuine consumer: the event path is shared production.)
echo "[note] ablation E declares RED: real-timer event never fires"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (kind == 4) {
        var raw = clock_raw_ticks();
        if (raw < 0) { return 0; }
        if (raw >= target) { return 1; }
        return 0;
    }"""
assert old in s, "ablation E anchor"
new = """    if (kind == 4) {
        if (0 == 1) { return 1; }
        return 0;
    }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y1/c1_timer.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "101 100 1 1 100 100 0 1 1 1 2 0 0 0" ]; then
    ok "ablation E timer-handoff removal RED (got '$(canon "$WORK/ablE.out")')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# F: task-local retire skip. Expected RED: c3 retire claims done (100s).
echo "[note] ablation F declares RED: task-local cleanup never retires"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (exr_at(id - 1) == 1) { return SyncOk(0); }
    exr_set(id - 1, 1);
    return SyncOk(1);"""
assert old in s, "ablation F anchor"
new = """    if (exr_at(id - 1) == 1) { return SyncOk(0); }
    return SyncOk(0);"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y3/c3_integration.ore" > "$WORK/ablF.out" 2> "$WORK/ablF.err"
if [ "$(canon "$WORK/ablF.out")" != "101 100 101 100 600 101 100 101 100 101 177 2 1 100 900 101 101 100 0 0 101 100 101 101 101 100 1 2 2" ]; then
    ok "ablation F retire-skip RED (got '$(canon "$WORK/ablF.out")')"
else
    bad "ablation F did not flip RED"
fi
restore_all "F"

# G: park reported as progress. Expected RED: e3 parked shape claims work.
echo "[note] ablation G declares RED: parked pump spins as progress"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        SyncOk(v) => {
            if (v == 0) { return SyncOk(2); }
            return SyncOk(1);
        }"""
assert old in s, "ablation G anchor"
new = """        SyncOk(v) => {
            if (v == 0) { return SyncOk(2); }
            return SyncOk(0);
        }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y3/e3_quiesce.ore" > "$WORK/ablG.out" 2> "$WORK/ablG.err"
if [ "$(canon "$WORK/ablG.out")" != "101 100 102 101 100 101 1 101 101 300 301 1 100 1 100 21 101 100 22" ]; then
    ok "ablation G park-honesty removal RED (got '$(canon "$WORK/ablG.out")')"
else
    bad "ablation G did not flip RED"
fi
restore_all "G"

# H: deterministic stream bypass (LIFO pop). Expected RED: e1 order flips.
echo "[note] ablation H declares RED: ready order violates the stream"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
head, sep, tail = s.partition("fn exec_ready_pop() -> int {")
assert sep, "ablation H anchor"
fn, rest = tail.split("\n}\n", 1)
fn = fn.replace("var i = 0;", "var i = 7;")
fn = fn.replace("while (i < 8) {", "while (i >= 0) {")
assert "i = i + 1;" in fn
fn = fn.replace("i = i + 1;", "i = i - 1;")
open(p, 'w').write(head + sep + fn + "\n}\n" + rest)
PY
./tools/ore.sh --run "$Y3/e1_ready_queue.ore" > "$WORK/ablH.out" 2> "$WORK/ablH.err"
if [ "$(canon "$WORK/ablH.out")" != "101 101 101 101 101 101 101 101 100 100 2 8 1 2 3 4 5 6 7 8 0 0" ]; then
    ok "ablation H stream-bypass RED (got '$(canon "$WORK/ablH.out")')"
else
    bad "ablation H did not flip RED"
fi
restore_all "H"

# I: file-policy dishonesty (blocking labeled async). Expected RED: e6.
echo "[note] ablation I declares RED: sync file path sold as async"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn exec_file_policy() -> int {
    return 1;
}"""
assert old in s, "ablation I anchor"
open(p, 'w').write(s.replace(old, """fn exec_file_policy() -> int {
    return 0;
}""", 1))
PY
./tools/ore.sh --run "$Y3/e6_file_policy.ore" > "$WORK/ablI.out" 2> "$WORK/ablI.err"
if [ "$(canon "$WORK/ablI.out")" != "1 101 3 101 100 0" ]; then
    ok "ablation I file-honesty removal RED (got '$(canon "$WORK/ablI.out")')"
else
    bad "ablation I did not flip RED"
fi
restore_all "I"

# ================================ receipt ====================================
echo "t4_y3_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t4-y3
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T4-Y3 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T4-Y3 GATE: PASS"
