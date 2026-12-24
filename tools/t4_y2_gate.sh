#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t4_y2_gate.sh — T4 Y2 proof owner: bounded typed async-channel integration.
#
# Owns, per the T4 directive §§26-34 over the frozen T3 channel owner:
#   async send/receive Pending (full/empty) + wake via the Y1 discipline
#     (level-triggered re-evaluation; NO second wake protocol)
#   typed move-only payload handoff (caller-owned slots, compiler-checked
#     moves; the int ring is sync + ledger — no parallel channel storage)
#   cancel-safe waiter registration (uncommitted stays sender-owned,
#     committed stays channel-owned; edges retired on every exit)
#   authority (RuntimeTaskId liveness + scope close authority; alien REJECT)
#   select/fan-in (dual edge + production try step; positional priority;
#     exactly one winner; cancel; no strand)
#   negatives N11-N15/N17 (+N12/N13 close discipline in async context)
#   ablations A-G (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (select matrix twice -> identical)
#   custody greps (dual edge owned, select API owned, single Chan struct,
#     extern allowlist, no host authority, bounds intact)
#
# Y2 finding: scope blast radius is frozen first-failure semantics, not a
# channel bug — a cancelled producer fails its scope and auto-cancels
# siblings (s6/c2_cancelb pin it); isolation needs separate scopes (s5/n15).
#
# Usage: tools/t4_y2_gate.sh [workdir]   (default build/sov-t4-y2)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t4-y2}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
Y2=tests/t4/y2
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t4_y2_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
if grep -qE "if \(0 == 1\)|if \(1 == 1\)|target = 0;|kind2 = 0" stdlib/task.ore stdlib/async.ore; then
    echo "[FAIL] pre-flight: ablation residue in production (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$Y2/s1_send_pending.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build s1_send_pending.ore"; head -5 "$WORK/fresh.err"; }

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
# async send/receive Pending + wake
accept_run "$Y2/s1_send_pending.ore"   "101 100 100 1 100 101 107 101 100 100 108 100 0 0" "s1_send_pending"
accept_run "$Y2/s2_recv_pending.ore"   "101 100 1 100 101 100 100 100 101 121 122 100 0 0" "s2_recv_pending"
# typed move-only handoff
accept_run "$Y2/s3_move_payload.ore"   "101 100 41 100 142 101 101 41 101 100 100 102 42 0 100 0 0" "s3_move_payload"
# cancel-safe waiter registration
accept_run "$Y2/s4_cancel_sender.ore"  "101 100 100 1 100 101 0 100 1 0 1 2" "s4_cancel_sender"
accept_run "$Y2/s5_cancel_receiver.ore" "101 100 1 100 101 0 100 2 101 100 131 100 0" "s5_cancel_receiver"
# close adjudication
accept_run "$Y2/s6_close_waiter.ore"   "101 100 100 101 151 100 5 15 101 15 100 100 1 2" "s6_close_waiter"
# select matrix
accept_run "$Y2/s7_select_a.ore"       "101 100 1105 100 100 100 101 2109 100 0" "s7_select_a"
accept_run "$Y2/s8_select_b.ore"       "101 100 100 100 100 101 1106 2107 100 0" "s8_select_b"
accept_run "$Y2/s9_select_tie.ore"     "101 100 100 1103 104 100 0" "s9_select_tie"
accept_run "$Y2/s10_select_cancel.ore" "101 100 1 100 101 0 100 1 2" "s10_select_cancel"
accept_run "$Y2/s11_drain_order.ore"   "101 100 100 100 101 101 102 101 100 100 103 100 0 0" "s11_drain_order"
# consumers (§33 + cancel variant)
accept_run "$Y2/c2_prodcons.ore"       "101 100 100 1 101 100 101 101 101 100 101 100 102 100 100 103 101 100 100 104 100 101 100 100 101 105 100 450 2 1 33 101 100 2121 100 0 0 0 0" "c2_prodcons"
accept_run "$Y2/c2_cancelb.ore"        "101 100 100 100 1 100 101 100 1 102 101 102 100 15 100 2 2" "c2_cancelb"
# negatives
accept_run "$Y2/n11_overwrite.ore"     "101 100 13 161 100 0" "n11_overwrite"
accept_run "$Y2/n12_close.ore"         "101 100 15 16 100 1" "n12_close"
accept_run "$Y2/n14_alien.ore"         "101 17 100 0" "n14_alien"
accept_run "$Y2/n15_ghost.ore"         "101 100 100 100 101 100 2 101 181 100 183 100 0" "n15_ghost"

# N17: use-after-commit REJECTs with the owning diagnostic.
if ./tools/ore.sh "$Y2/n17_committed_use.ore" "$WORK/rej_n17.s" > "$WORK/rej_n17.out" 2> "$WORK/rej_n17.err"; then
    bad "reject n17_committed_use (accepted)"
else
    if grep -qF "use of moved value" "$WORK/rej_n17.err" \
        || grep -qF "use of moved value" "$WORK/rej_n17.out"; then
        ok "reject n17_committed_use"
    else
        bad "reject n17_committed_use (wrong diagnostic: $(head -1 "$WORK/rej_n17.err"))"
    fi
fi

# ============================ replay determinism =============================
./tools/ore.sh --run "$Y2/s9_select_tie.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$Y2/s9_select_tie.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (select matrix, same record)"
else
    bad "replay determinism (select matrix diverged)"
fi

# ============================ custody greps ==================================
T=stdlib/task.ore
A=stdlib/async.ore
if grep -q "fn task_note_yield2" "$T" && grep -q "fn task_edge_ready" "$T" \
    && grep -q "fn task_edge_clear" "$T" && grep -q "fn unblocker_edge" "$T"; then
    ok "custody dual-edge registry owned"
else
    bad "custody dual-edge registry"
fi
if grep -q "fn async_chan_send" "$A" && grep -q "fn async_chan_recv" "$A" \
    && grep -q "fn async_select2" "$A" && grep -q "fn async_select_try" "$A"; then
    ok "custody async channel + select API owned"
else
    bad "custody async channel API"
fi
if [ "$(grep -c "struct Chan {" "$T")" = 1 ]; then
    ok "custody single Chan struct (no parallel channel owner)"
else
    bad "custody single Chan struct"
fi
ext=$(grep -c "extern fn" "$T")
if [ "$ext" = 3 ]; then
    ok "custody extern allowlist (3 clock mechanism leaves)"
else
    bad "custody extern allowlist (found $ext)"
fi
if grep -qE "gettime|clock_gettime|nanosleep|pthread|rand\\(" "$A" "$T"; then
    bad "custody no host scheduler/thread/sleep authority (found)"
else
    ok "custody no host scheduler/thread/sleep authority"
fi
if grep -q "T_WAITK2_0" "$T" && grep -q "T_WAITT2_0" "$T"; then
    ok "custody second-edge tables present"
else
    bad "custody second-edge tables"
fi

# ============================ ablations A-G ==================================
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

# A: capacity guard removal. Expected RED: n11 buffer overwritten (62 read).
echo "[note] ablation A declares RED: full channel overwritten"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            } else if (chan_at(4, c - 1) >= chan_at(1, c - 1)) {
                code = 12;"""
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, """            } else if (0 == 1) {
                code = 12;""", 1))
PY
./tools/ore.sh --run "$Y2/n11_overwrite.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "101 100 13 161 100 0" ]; then
    ok "ablation A cap removal RED (got '$(canon "$WORK/ablA.out")')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: ownership-transfer removal (cell commit skipped). Expected RED: s1
# receives stale 0 instead of 7.
echo "[note] ablation B declares RED: committed payload never stored"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "                chan_cell_set(c, ti, item);"
assert old in s, "ablation B anchor"
open(p, 'w').write(s.replace(old, "                if (0 == 1) { chan_cell_set(c, ti, item); }", 1))
PY
./tools/ore.sh --run "$Y2/s1_send_pending.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "101 100 100 1 100 101 107 101 100 100 108 100 0 0" ]; then
    ok "ablation B transfer removal RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: blocked-receiver wake removal. Expected RED: s2 receiver never wakes.
echo "[note] ablation C declares RED: receiver stranded on empty"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (kind == 3) {
        if (chan_count(target) > 0) { return 1; }
        if (chan_closed(target) == 1) { return 1; }
        return 0;
    }"""
assert old in s, "ablation C anchor"
new = """    if (kind == 3) {
        if (0 == 1) { return 1; }
        return 0;
    }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y2/s2_recv_pending.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if [ "$(canon "$WORK/ablC.out")" != "101 100 1 100 101 100 100 100 101 121 122 100 0 0" ]; then
    ok "ablation C receiver-wake removal RED (got '$(canon "$WORK/ablC.out")')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: blocked-sender wake removal. Expected RED: s1 sender never wakes.
echo "[note] ablation D declares RED: sender stranded on full"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (kind == 2) {
        if (chan_closed(target) == 1) { return 1; }
        if (chan_count(target) < chan_bound(target)) { return 1; }
        return 0;
    }"""
assert old in s, "ablation D anchor"
new = """    if (kind == 2) {
        if (0 == 1) { return 1; }
        return 0;
    }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y2/s1_send_pending.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "101 100 100 1 100 101 107 101 100 100 108 100 0 0" ]; then
    ok "ablation D sender-wake removal RED (got '$(canon "$WORK/ablD.out")')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: cancel without unregister (note_done stops clearing edges).
# Expected RED: s4 observes a stale edge after cleanup (pending 1, not 0).
echo "[note] ablation E declares RED: ghost edge survives completion"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    task_set(2, id - 1, final_out);
    task_edge_clear(id);"""
assert old in s, "ablation E anchor"
new = """    task_set(2, id - 1, final_out);
    if (0 == 1) { task_edge_clear(id); }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y2/s4_cancel_sender.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "101 100 100 1 100 101 0 100 1 0 1 2" ]; then
    ok "ablation E unregister removal RED (got '$(canon "$WORK/ablE.out")')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# F: RuntimeTaskId collapse on close authority. Expected RED: n14 alien
# close accepted.
echo "[note] ablation F declares RED: alien close accepted"
python3 - "$T" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (task_at(1, me - 1) != chan_at(6, c - 1)) { return SyncErr(AlienClose); }"
assert old in s, "ablation F anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) { return SyncErr(AlienClose); }", 1))
PY
./tools/ore.sh --run "$Y2/n14_alien.ore" > "$WORK/ablF.out" 2> "$WORK/ablF.err"
if [ "$(canon "$WORK/ablF.out")" != "101 17 100 0" ]; then
    ok "ablation F authority collapse RED (got '$(canon "$WORK/ablF.out")')"
else
    bad "ablation F did not flip RED"
fi
restore_all "F"

# G: select permits two winners (consume both, combined code).
# Expected RED: s9 tie reports a double-win, not exactly one.
echo "[note] ablation G declares RED: select double completion"
python3 - "$A" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    var ra = chan_recv(ca, me);
    match (ra) {
        SyncOk(v) => { return SyncOk(1000 + v); }"""
assert old in s, "ablation G anchor"
new = """    var ra = chan_recv(ca, me);
    match (ra) {
        SyncOk(v) => {
            var rb2 = chan_recv(cb, me);
            match (rb2) {
                SyncOk(w) => { return SyncOk(3000 + v + w); }
                SyncErr(q) => { return SyncOk(1000 + v); }
            }
        }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$Y2/s9_select_tie.ore" > "$WORK/ablG.out" 2> "$WORK/ablG.err"
if [ "$(canon "$WORK/ablG.out")" != "101 100 100 1103 104 100 0" ]; then
    ok "ablation G select multi-winner RED (got '$(canon "$WORK/ablG.out")')"
else
    bad "ablation G did not flip RED"
fi
restore_all "G"

# ================================ receipt ====================================
echo "t4_y2_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t4-y2
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T4-Y2 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T4-Y2 GATE: PASS"
