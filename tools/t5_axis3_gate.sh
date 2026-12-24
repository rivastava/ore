#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t5_axis3_gate.sh — T5 Axis 3 proof owner: structured DAG/job executor.
#
# Owns, per the T5 directive §§22-29 over T3/T4 (both unchanged):
#   application-level dependency scheduler (nodes/deps/ready/results/
#     failure/cancel/determinism) with T3 Scope/Task/Cancel/Chan and the
#     T4 executor/wake/runtime as the ONLY runtime owners
#   fan-out/fan-in/diamond/chain/wide/deep graphs, failure propagation
#     with scope isolation, cancel-while-blocked, move-only results
#     (channel take-once + dag_take once), channel backpressure with
#     Pending/wake, timer mix, ready-queue-driven stepping
#   failure policy (frozen): failed/cancelled prereq -> dependents
#     skipped; independent branches survive only in separate scopes;
#     scope drains; final outcome explicit; no retries
#   pipeline note (frozen): result deps gate admission; streaming overlap
#     rides bounded channels whose backpressure IS the gate (done-gating
#     a consumer on its producer would deadlock a Full-park)
#   ablations A-G (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (d9 twice -> identical)
#   custody greps (DAG layer never spawns, single executor, no host pool)
#
# Axis 3 findings:
# F-A3-1: join requires prior join-completion per task (finish adjudicates
#   unjoined terminal tasks loudly); all drivers join before finish.
# F-A3-2: pipeline admission (above). Done-gating is for results.
#
# Usage: tools/t5_axis3_gate.sh [workdir]   (default build/sov-t5-axis3)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t5-axis3}"
rm -rf "$WORK"
mkdir -p "$WORK" build/t5
HEAD=$(git rev-parse HEAD)
A3=tests/t5/axis3
DAG=$A3/dag.ore
T=stdlib/task.ore
E=stdlib/exec.ore
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t5_axis3_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
# Anchors are shapes absent from production (bare `return SyncOk(0);`
# occurs in production and must not trip).
RESIDUE=0
grep -q "if (0 == 1)" $DAG $T $E && RESIDUE=1
grep -q -A1 "EX_POLLS = EX_POLLS + 1;" $E | grep -q "return SyncOk(0);" && RESIDUE=1
grep -q "var i = 7;" $E && RESIDUE=1
if [ "$RESIDUE" = 1 ]; then
    echo "[FAIL] pre-flight: possible ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- manifest: exact corpus, no silent add/remove -----------------------------
LISTED="d1_sanity d2_wide d3_deep d4_diamond d5_failure d6_cancel d7_move d8_pressure d9_replay d10_detached"
for n in $LISTED; do
    if [ ! -f "$A3/$n.ore" ]; then bad "missing $A3/$n.ore"; fi
done
disk=$(ls $A3/d[0-9]*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want=$(printf '%s\n' $LISTED | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk" = "$want" ]; then
    ok "manifest disk==listed==[$want]"
else
    bad "manifest drift (disk=[$disk] want=[$want])"
fi

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$A3/d1_sanity.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build d1_sanity.ore"; head -5 "$WORK/fresh.err"; }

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
accept_run "$A3/d1_sanity.ore"   "0 1 2 2 101 0 100 0 100 101 100 600 101 200 0 100 0 100 101 300 0 0 100 100 200 300 1 0 0 0 0" "d1_sanity"
accept_run "$A3/d2_wide.ore"     "0 1 2 3 4 101 0 100 0 100 110 0 101 0 100 0 100 0 101 0 100 0 100 0 101 0 100 0 100 0 101 0 100 0 100 0 11 12 13 14 1 0" "d2_wide"
accept_run "$A3/d3_deep.ore"     "0 1 2 3 4 101 0 100 0 100 0 101 150 0 100 0 100 0 101 151 0 100 0 100 0 101 152 0 100 0 100 0 101 153 0 100 0 100 0 101 154 100 0 54 1 0" "d3_deep"
accept_run "$A3/d4_diamond.ore"  "0 1 2 3 101 0 100 100 0 100 0 101 0 161 100 0 100 0 101 0 162 100 0 100 0 101 100 101 0 1161 2162 0 100 0 63 1 0" "d4_diamond"
accept_run "$A3/d5_failure.ore"  "0 1 2 0 101 0 0 100 0 101 0 0 100 1 5 1 1 1 1 101 0 0 100 0 80 1 0" "d5_failure"
accept_run "$A3/d6_cancel.ore"   "0 1 101 0 100 1 100 101 0 0 101 100 1 5 1 1 2 100 2" "d6_cancel"
accept_run "$A3/d7_move.ore"     "0 101 0 100 171 0 100 1 100 101 100 71 -2 1 1 2 2" "d7_move"
accept_run "$A3/d8_pressure.ore" "0 1 2 101 101 101 1 2 3 0 101 0 100 100 1 101 0 181 101 100 0 100 182 0 100 101 0 100 800 101 0 100 81 82 83 1 102 0 0 0 0" "d8_pressure"
accept_run "$A3/d9_replay.ore"   "0 1 2 101 0 100 0 100 0 101 100 400 101 191 0 100 0 100 0 101 0 192 0 100 0 91 92 93 1 -1 0" "d9_replay"
accept_run "$A3/d10_detached.ore" "0 1 1 2" "d10_detached"

# ============================ replay determinism =============================
./tools/ore.sh --run "$A3/d9_replay.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$A3/d9_replay.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (fixed order, same record)"
else
    bad "replay determinism (d9 diverged)"
fi

# ============================ custody greps ==================================
if grep -q '#include "../../../stdlib/exec.ore"' "$DAG"; then
    ok "custody single runtime import (exec.ore)"
else
    bad "custody runtime import"
fi
if grep -q "task_spawn" "$DAG"; then
    bad "custody DAG layer never spawns (found)"
else
    ok "custody DAG layer never spawns (drivers own Scope)"
fi
if grep -q "fn exec_" "$DAG"; then
    bad "custody no second executor (found)"
else
    ok "custody no second executor (T4 owns execution)"
fi
if grep -qiE "thread|pthread|posix_spawn|process_spawn|thread_create|pthread_create|process_|host_pool|thread_pool|popen|shell_exec" "$DAG" "$A3"/d[0-9]*.ore; then
    bad "custody no host scheduler/thread authority (found)"
else
    ok "custody no host scheduler/thread authority"
fi
if grep -q "extern fn" "$DAG" "$A3"/d[0-9]*.ore; then
    bad "custody tests declare no externs (found)"
else
    ok "custody tests declare no externs"
fi
if [ -f "$A3/dag.ore" ]; then
    ok "manifest harness present (dag.ore)"
else
    bad "manifest harness missing (dag.ore)"
fi
shasum -a 256 "$A3"/dag.ore | awk '{print "harness dag.ore " $1}' > "$WORK/harness.sha"
# F8/RC7: harness SHA pinned, not merely logged.
PIN_DAG_SHA="d47ca67df2e4d13435b55d9ca58269e72f5d321af6f9d79ceb50e1963dc3f41f"
if [ "$(shasum -a 256 "$A3/dag.ore" | awk '{print $1}')" = "$PIN_DAG_SHA" ]; then
    ok "harness sha pinned"
else
    bad "harness sha MISMATCH (want dag $PIN_DAG_SHA)"
fi

# ============================ ablations A-G ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$DAG" "$WORK/backup/dag.ore"
cp "$T" "$WORK/backup/task.ore"
cp "$E" "$WORK/backup/exec.ore"
sha_dag=$(sha_of $DAG)
sha_task=$(sha_of $T)
sha_exec=$(sha_of $E)
mt_dag=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$DAG")
mt_task=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$T")
mt_exec=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$E")
restore_all() { # label
    cp "$WORK/backup/dag.ore" "$DAG"
    cp "$WORK/backup/task.ore" "$T"
    cp "$WORK/backup/exec.ore" "$E"
    touch -t "$mt_dag" "$DAG"
    touch -t "$mt_task" "$T"
    touch -t "$mt_exec" "$E"
    if [ "$(sha_of "$DAG")" = "$sha_dag" ] && [ "$(sha_of "$T")" = "$sha_task" ] \
        && [ "$(sha_of "$E")" = "$sha_exec" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: ignore one dependency (dep check never blocks). Expected RED: d1
# premature probe admits (0, not 2) and the chain mis-records.
echo "[note] ablation A declares RED: premature execution admitted"
python3 - "$DAG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "            if (dag_st(&*g, j) != 3) { return 0; }"
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, "            if (0 == 1) { return 0; }", 1))
PY
./tools/ore.sh --run "$A3/d1_sanity.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "0 1 2 2 101 0 100 0 100 101 100 600 101 200 0 100 0 100 101 300 0 0 100 100 200 300 1 0 0 0 0" ]; then
    ok "ablation A dependency-ignorance RED (got '$(canon "$WORK/ablA.out" | head -c 60)')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: allow detached spawn (scope guards removed). Expected RED: d10
# detached tasks accepted (900, not NoScope).
echo "[note] ablation B declares RED: detached spawn accepted"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn task_spawn<S>(scope_id: int, st: S) -> SyncResult<Task<S>, TaskError> {
    if (scope_id < 1) { return SyncErr(NoScope); }
    if (scope_id > 4) { return SyncErr(NoScope); }
    if (scope_at(0, scope_id - 1) != 1) { return SyncErr(ScopeClosed); }"""
assert old in s, "ablation B anchor"
new = """fn task_spawn<S>(scope_id: int, st: S) -> SyncResult<Task<S>, TaskError> {
    if (0 == 1) { return SyncErr(NoScope); }
    if (0 == 1) { return SyncErr(NoScope); }
    if (0 == 1) { return SyncErr(ScopeClosed); }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$A3/d10_detached.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "0 1 1 2" ]; then
    ok "ablation B scope-bypass RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# B1/B2/B3: neuter exactly one spawn guard. Each must flip d10 RED on its
# own case (B1: scope 0 accepted; B2: scope 99 accepted; B3: closed scope
# accepted). Proves every guard individually load-bearing (RC10/F10).
echo "[note] ablation B1 declares RED: low-bound guard removed"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (scope_id < 1) { return SyncErr(NoScope); }"
assert old in s, "ablation B1 anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(NoScope); } // ABL-B1", 1))
PY
./tools/ore.sh --run "$A3/d10_detached.ore" > "$WORK/ablB1.out" 2> "$WORK/ablB1.err"
if [ "$(canon "$WORK/ablB1.out")" != "0 1 1 2" ]; then
    ok "ablation B1 low-guard RED (got '$(canon "$WORK/ablB1.out")')"
else
    bad "ablation B1 did not flip RED"
fi
restore_all "B1"

echo "[note] ablation B2 declares RED: high-bound guard removed"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (scope_id > 4) { return SyncErr(NoScope); }"
assert old in s, "ablation B2 anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(NoScope); } // ABL-B2", 1))
PY
./tools/ore.sh --run "$A3/d10_detached.ore" > "$WORK/ablB2.out" 2> "$WORK/ablB2.err"
if [ "$(canon "$WORK/ablB2.out")" != "0 1 1 2" ]; then
    ok "ablation B2 high-guard RED (got '$(canon "$WORK/ablB2.out")')"
else
    bad "ablation B2 did not flip RED"
fi
restore_all "B2"

echo "[note] ablation B3 declares RED: closed-scope guard removed"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (scope_at(0, scope_id - 1) != 1) { return SyncErr(ScopeClosed); }"
assert old in s, "ablation B3 anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(ScopeClosed); } // ABL-B3", 1))
PY
./tools/ore.sh --run "$A3/d10_detached.ore" > "$WORK/ablB3.out" 2> "$WORK/ablB3.err"
if [ "$(canon "$WORK/ablB3.out")" != "0 1 1 2" ]; then
    ok "ablation B3 closed-guard RED (got '$(canon "$WORK/ablB3.out")')"
else
    bad "ablation B3 did not flip RED"
fi
restore_all "B3"

# C: swallow child failure (fail marks nothing). Expected RED: d5 shows
# no skip, no first-failure, wrong terminal accounting.
echo "[note] ablation C declares RED: failure swallowed as success"
python3 - "$DAG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    dag_st_set(&mut *g, i, 4);
    dag_propagate(&mut *g);"""
assert old in s, "ablation C anchor"
open(p, 'w').write(s.replace(old, "    dag_st_set(&mut *g, i, 4);\n    if (0 == 1) { dag_propagate(&mut *g); }", 1))
PY
./tools/ore.sh --run "$A3/d5_failure.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if [ "$(canon "$WORK/ablC.out")" != "0 1 2 0 101 0 0 100 0 101 0 0 100 1 5 1 1 1 1 101 0 0 100 0 80 1 0" ]; then
    ok "ablation C failure-swallow RED (got '$(canon "$WORK/ablC.out" | head -c 60)')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: cancel without propagation (dependents never skipped). Expected RED:
# d6 dependent stays pending, terminal accounting flips.
echo "[note] ablation D declares RED: cancelled dependents keep running"
python3 - "$DAG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    dag_st_set(&mut *g, i, 6);
    dag_propagate(&mut *g);"""
assert old in s, "ablation D anchor"
open(p, 'w').write(s.replace(old, "    dag_st_set(&mut *g, i, 6);\n    if (0 == 1) { dag_propagate(&mut *g); }", 1))
PY
./tools/ore.sh --run "$A3/d6_cancel.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "0 1 101 0 100 1 100 101 0 0 101 100 1 5 1 1 2 100 2" ]; then
    ok "ablation D cancel-blindness RED (got '$(canon "$WORK/ablD.out")')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: bypass bounded channel (Full never reports). Expected RED: d8 sender
# never parks (pend 0, wake sequence collapses, counts corrupt).
echo "[note] ablation E declares RED: unbounded channel accepted"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "            } else if (chan_at(4, c - 1) >= chan_at(1, c - 1)) {"
assert old in s, "ablation E anchor"
open(p, 'w').write(s.replace(old, "            } else if (0 == 1) {", 1))
PY
./tools/ore.sh --run "$A3/d8_pressure.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "0 1 2 101 101 101 1 2 3 0 101 0 100 100 1 101 0 181 101 100 0 100 182 0 100 101 0 100 800 101 0 100 81 82 83 1 102 0 0 0 0" ]; then
    ok "ablation E bound-bypass RED (got '$(canon "$WORK/ablE.out" | head -c 60)')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# F: executor bypass (polls never dispatch: nothing runnable, ever).
# Expected RED: d8 progress verdicts all collapse to Blocked.
echo "[note] ablation F declares RED: executor bypassed, nothing dispatches"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    EX_POLLS = EX_POLLS + 1;
    var r = sched_poll(sid, id);"""
assert old in s, "ablation F anchor"
new = """    EX_POLLS = EX_POLLS + 1;
    return SyncOk(0);
    var r = sched_poll(sid, id);"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$A3/d8_pressure.ore" > "$WORK/ablF.out" 2> "$WORK/ablF.err"
if [ "$(canon "$WORK/ablF.out")" != "0 1 2 101 101 101 1 2 3 0 101 0 100 100 1 101 0 181 101 100 0 100 182 0 100 101 0 100 800 101 0 100 81 82 83 1 102 0 0 0 0" ]; then
    ok "ablation F executor-bypass RED (got '$(canon "$WORK/ablF.out" | head -c 60)')"
else
    bad "ablation F did not flip RED"
fi
restore_all "F"

# G: deterministic stream bypass (LIFO ready queue). Expected RED: d8
# pop order flips 1,2,3 -> 3,2,1.
echo "[note] ablation G declares RED: ready order violates the stream"
python3 - "$E" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
head, sep, tail = s.partition("fn exec_ready_pop() -> int {")
assert sep, "ablation G anchor"
fn, rest = tail.split("\n}\n", 1)
fn = fn.replace("var i = 0;", "var i = 7;")
fn = fn.replace("while (i < 8) {", "while (i >= 0) {")
assert "i = i + 1;" in fn
fn = fn.replace("i = i + 1;", "i = i - 1;")
open(p, 'w').write(head + sep + fn + "\n}\n" + rest)
PY
./tools/ore.sh --run "$A3/d8_pressure.ore" > "$WORK/ablG.out" 2> "$WORK/ablG.err"
if [ "$(canon "$WORK/ablG.out")" != "0 1 2 101 101 101 1 2 3 0 101 0 100 100 1 101 0 181 101 100 0 100 182 0 100 101 0 100 800 101 0 100 81 82 83 1 102 0 0 0 0" ]; then
    ok "ablation G stream-bypass RED (got '$(canon "$WORK/ablG.out" | head -c 60)')"
else
    bad "ablation G did not flip RED"
fi
restore_all "G"

# ================================ receipt ====================================
echo "t5_axis3_gate: pass=$pass fail=$fail"
# SR7 seed hygiene: content-based provenance governs; no mtime touch.
cat > "$WORK/receipt.txt" <<EOF
gate=t5-axis3
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T5-AXIS3 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T5-AXIS3 GATE: PASS"
