#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t5_axis1_gate.sh — T5 Axis 1 proof owner: durable state + SQL adapter.
#
# Owns, per the T5 directive §§7-14 over the unchanged T2 engine:
#   thin SQL adapter (frozen subset) over the SOLE storage owner
#     (store.ore: VFS/pager/cache/redo-WAL/txn/B-tree/D13-A/recovery/integrity)
#   multi-row txn + indexed point lookup + scan planner path + upsert
#     mutation + rollback/abort + acked crash/reopen + unacked adjudication
#     + malformed queries + storage error propagation + syncfail (no ACK
#     without fsync) + corruption-loud integrity
#   sqlite3 oracle differential on the overlapping subset (oracle only;
#     ablation F proves ORE enforces without it)
#   ablations A-F (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (corrupt + oracle twice -> identical)
#   custody greps (single engine owner, no host DB, no new storage fns)
#
# Axis 1 findings:
# F-A1-1 (F1-class): string.ore and vfs.ore both define generic Result, so
#   the adapter cannot co-include string.ore with store.ore. It works on
#   builtin str via len()/code()/strcmp with manual ASCII validation.
# F-A1-2: page cache is pid-keyed globals (no db tag): one open DB at a
#   time per process. The adapter holds a single StoDb; reopen means a
#   fresh handle on the same paths (recovery-tested, never two live DBs).
# F-A1-3: I3 has no delete; DELETE parses but is loudly unsupported (3).
#   Mutation pressure is upsert + update + rollback. The adapter invents
#   no storage semantics.
#
# Usage: tools/t5_axis1_gate.sh [workdir]   (default build/sov-t5-axis1)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t5-axis1}"
rm -rf "$WORK"
mkdir -p "$WORK" build/t5
HEAD=$(git rev-parse HEAD)
A1=tests/t5/axis1
SQL=$A1/sql.ore
ENG=stdlib/store.ore
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t5_axis1_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
# Anchors are multi-line shapes absent from production (single-line
# patterns like sto_ok(0) occur in production and must not trip).
RESIDUE=0
grep -q "StOk(sql_pack(7, 7))" $SQL && RESIDUE=1
grep -q "var f = sto_err(TdbNotFound);" $SQL && RESIDUE=1
grep -q -A1 "fn sql_sto_code(e: StoreError) -> int {" $SQL | grep -q "return 0;" && RESIDUE=1
grep -q -A1 "fn sto_commit_append(db: &mut StoDb, txid: int) -> StoResult {" $ENG | grep -q "return sto_ok(0);" && RESIDUE=1
grep -q -A1 "fn sto_integrity(db: &mut StoDb) -> StoResult {" $ENG | grep -q "return sto_ok(0);" && RESIDUE=1
if [ "$(grep -c "return sto_commit_mark" $ENG)" != 1 ]; then RESIDUE=1; fi
if [ "$RESIDUE" = 1 ]; then
    echo "[FAIL] pre-flight: possible ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- manifest: exact corpus, no silent add/remove -----------------------------
LISTED="a1_basic a1_txn a1_persist a1_crash_writer a1_crash_reader a1_malformed a1_corrupt a1_syncfail a1_oracle a1_text a1_textkv a1_commit_abort"
for n in $LISTED; do
    if [ ! -f "$A1/$n.ore" ]; then bad "missing $A1/$n.ore"; fi
done
disk=$(ls $A1/a1_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want=$(printf '%s\n' $LISTED | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk" = "$want" ]; then
    ok "manifest disk==listed==[$want]"
else
    bad "manifest drift (disk=[$disk] want=[$want])"
fi
if [ -f "$A1/sql.ore" ]; then
    ok "manifest harness present (sql.ore)"
else
    bad "manifest harness missing (sql.ore)"
fi
shasum -a 256 "$A1/sql.ore" | awk '{print "harness sql.ore " $1}' > "$WORK/harness.sha"
# F8/RC7: harness SHA is pinned, not merely logged. A narrower substitute
# harness emitting the same pins trips here (different bytes, same output).
PIN_SQL_SHA="a0d8cd81b986e667355a8fd67b2bd0e2a53d5c333a21b75f42dd8a4be21dad28"
if [ "$(shasum -a 256 "$A1/sql.ore" | awk '{print $1}')" = "$PIN_SQL_SHA" ]; then
    ok "harness sha pinned ($(cat "$WORK/harness.sha"))"
else
    bad "harness sha MISMATCH (got $(cat "$WORK/harness.sha"), want harness sql.ore $PIN_SQL_SHA)"
fi

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$A1/a1_basic.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build a1_basic.ore"; head -5 "$WORK/fresh.err"; }

# ============================ corpus: exact runs =============================
canon() { grep -v "^ore.sh:" "$1" | tr '\n' ' ' | sed 's/ *$//'; }
fresh_db() { rm -f "build/t5/$1.db" "build/t5/$1.wal"; }
accept_run() { # file, dbtag, expected-stdout, label
    local src="$1" tag="$2" want="$3" label="$4"
    fresh_db "$tag"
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
accept_run "$A1/a1_basic.ore"     a1_basic     "0 0 0 0 1000 10 30 0 2000 1 10 20 2 10 30 2 0 0 2000 2 10 30 1 0 1000 51 0 0" "a1_basic"
accept_run "$A1/a1_txn.ore"       a1_txn       "0 0 0 0 0 1000 51 0 0 0 1000 1 2 0 6 0 6 0" "a1_txn"
accept_run "$A1/a1_persist.ore"   a1_persist   "0 0 0 0 2 1000 7 8 0 2000 2 9 10 1 0 0 0" "a1_persist"
accept_run "$A1/a1_malformed.ore" a1_mal       "0 0 3 1 1 2 4 4 3 3 1 1 1000 5 6 0" "a1_malformed"
accept_run "$A1/a1_corrupt.ore"   a1_corrupt   "0 0 0 0 0 0 58 58 1000 58 58" "a1_corrupt"
accept_run "$A1/a1_syncfail.ore"  a1_syncfail  "0 50 1000 51 0 1000 1 2 0 0 0" "a1_syncfail"
accept_run "$A1/a1_oracle.ore"    a1_oracle    "10 30 1 10 20 2 10 30 11 20" "a1_oracle"
accept_run "$A1/a1_text.ore"      a1_text      "0 abc 0 a b 0 7 7 1 1" "a1_text"
accept_run "$A1/a1_textkv.ore"    a1_textkv    "0 0 3000 3 97 98 99 0 51 0 3000 3 97 32 98 0 4 4 7 51 0 3000 3 97 98 99 0 3000 3 97 32 98 0 0 0 700 7 0 51 0 0 0 51" "a1_textkv"
accept_run "$A1/a1_commit_abort.ore" a1_cabort "0 0 0 50 6 1000 51 6" "a1_commit_abort"

# crash pair: two processes, one death between (WAL recovery + unacked).
fresh_db "a1_crash"
if ! ./tools/ore.sh --run "$A1/a1_crash_writer.ore" > "$WORK/run_writer.out" 2> "$WORK/run_writer.err"; then
    bad "crash writer failed"; head -3 "$WORK/run_writer.err"
elif [ "$(canon "$WORK/run_writer.out")" = "0 0 0 0 0 0 0" ]; then
    ok "crash writer (acked WAL-synced, unacked staged)"
else
    bad "crash writer (got '$(canon "$WORK/run_writer.out")')"
fi
if ! ./tools/ore.sh --run "$A1/a1_crash_reader.ore" > "$WORK/run_reader.out" 2> "$WORK/run_reader.err"; then
    bad "crash reader failed"; head -3 "$WORK/run_reader.err"
elif [ "$(canon "$WORK/run_reader.out")" = "0 1000 21 22 0 1000 23 24 0 1000 51 0 0" ]; then
    ok "crash reader (acked survive, unacked absent, integrity clean)"
else
    bad "crash reader (got '$(canon "$WORK/run_reader.out")')"
fi

# ============================ oracle differential ============================
if ! command -v sqlite3 > /dev/null 2>&1; then
    bad "oracle sqlite3 missing (required reference)"
else
    rm -f "$WORK/ref.db"
    sqlite3 -separator ' ' "$WORK/ref.db" "CREATE TABLE kv(id INTEGER PRIMARY KEY, a INTEGER, b INTEGER); INSERT INTO kv VALUES(1,10,20); INSERT INTO kv VALUES(2,10,30); INSERT INTO kv VALUES(3,99,40); SELECT a, b FROM kv WHERE id=2; SELECT id, a, b FROM kv WHERE a=10 ORDER BY id; UPDATE kv SET a=11 WHERE id=1; SELECT a, b FROM kv WHERE id=1;" > "$WORK/ref.out" 2> "$WORK/ref.err"
    if [ "$(canon "$WORK/ref.out")" = "$(canon "$WORK/run_a1_oracle.out")" ]; then
        ok "oracle differential (sqlite3 agrees value-for-value)"
    else
        bad "oracle differential (ref='$(canon "$WORK/ref.out")' ore='$(canon "$WORK/run_a1_oracle.out")')"
    fi
fi

# ============================ replay determinism =============================
fresh_db "a1_oracle"
./tools/ore.sh --run "$A1/a1_oracle.ore" > "$WORK/replay1.out" 2>/dev/null
fresh_db "a1_oracle"
./tools/ore.sh --run "$A1/a1_oracle.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (oracle workload, same record)"
else
    bad "replay determinism (oracle workload diverged)"
fi
fresh_db "a1_corrupt"
./tools/ore.sh --run "$A1/a1_corrupt.ore" > "$WORK/replay3.out" 2>/dev/null
fresh_db "a1_corrupt"
./tools/ore.sh --run "$A1/a1_corrupt.ore" > "$WORK/replay4.out" 2>/dev/null
if cmp -s "$WORK/replay3.out" "$WORK/replay4.out"; then
    ok "replay determinism (corrupt flip offset stable)"
else
    bad "replay determinism (corrupt diverged)"
fi

# ============================ custody greps ==================================
if grep -q '#include "../../../stdlib/store.ore"' "$SQL"; then
    ok "custody single engine import (store.ore)"
else
    bad "custody engine import"
fi
if grep -q "^fn sto_" "$SQL"; then
    bad "custody adapter defines engine fns (found)"
else
    ok "custody adapter defines no engine fns"
fi
if grep -q "extern fn" "$SQL"; then
    bad "custody adapter declares no externs (found)"
else
    ok "custody adapter declares no externs"
fi
if grep -q "extern fn" "$A1"/a1_*.ore; then
    bad "custody tests declare no externs (found)"
else
    ok "custody tests declare no externs"
fi
if grep -qiE "sqlite|popen|system\(|shell_exec|process_spawn|host_query" "$SQL" "$A1"/a1_*.ore; then
    bad "custody no host DB/process authority (found)"
else
    ok "custody no host DB/process authority"
fi
if grep -q "sql_" "$ENG"; then
    bad "custody adapter leaked into engine (found)"
else
    ok "custody engine free of adapter symbols"
fi

# ============================ ablations A-F ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$SQL" "$WORK/backup/sql.ore"
cp "$ENG" "$WORK/backup/store.ore"
sha_sql=$(sha_of $SQL)
sha_eng=$(sha_of $ENG)
mt_sql=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$SQL")
mt_eng=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$ENG")
restore_all() { # label
    cp "$WORK/backup/sql.ore" "$SQL"
    cp "$WORK/backup/store.ore" "$ENG"
    touch -t "$mt_sql" "$SQL"
    touch -t "$mt_eng" "$ENG"
    if [ "$(sha_of "$SQL")" = "$sha_sql" ] && [ "$(sha_of "$ENG")" = "$sha_eng" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: bypass transaction engine (commit appends nothing). Expected RED: crash
# reader loses ACKed rows (WAL has no committed frames to replay).
echo "[note] ablation A declares RED: commit persists nothing"
python3 - "$ENG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn sto_commit_append(db: &mut StoDb, txid: int) -> StoResult {
    var fh = sto_frame_head(&mut *db);"""
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, """fn sto_commit_append(db: &mut StoDb, txid: int) -> StoResult {
    return sto_ok(0);
    var fh = sto_frame_head(&mut *db);""", 1))
PY
fresh_db "a1_crash"
./tools/ore.sh --run "$A1/a1_crash_writer.ore" > "$WORK/ablA_w.out" 2>/dev/null
./tools/ore.sh --run "$A1/a1_crash_reader.ore" > "$WORK/ablA.out" 2>/dev/null
if [ "$(canon "$WORK/ablA.out")" != "0 1000 21 22 0 1000 23 24 0 1000 51 0 0" ]; then
    ok "ablation A engine-bypass RED (got '$(canon "$WORK/ablA.out")')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: bypass index/planner path (point find always misses). Expected RED:
# basic point lookups go NotFound.
echo "[note] ablation B declares RED: primary index path dead"
python3 - "$SQL" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "        var f = sto_btree_find(&mut *db, rn.v);"
assert old in s, "ablation B anchor"
open(p, 'w').write(s.replace(old, "        var f = sto_err(TdbNotFound);", 1))
PY
fresh_db "a1_basic"
./tools/ore.sh --run "$A1/a1_basic.ore" > "$WORK/ablB.out" 2>/dev/null
if [ "$(canon "$WORK/ablB.out")" != "0 0 0 0 1000 10 30 0 2000 1 10 20 2 10 30 2 0 0 2000 2 10 30 1 0 1000 51 0 0" ]; then
    ok "ablation B index-bypass RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: error -> empty success (all storage errors map to ok). Expected RED:
# basic missing-key 51 becomes 0; corrupt 58 becomes 0.
echo "[note] ablation C declares RED: errors become empty success"
python3 - "$SQL" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn sql_sto_code(e: StoreError) -> int {
    match (e) {"""
assert old in s, "ablation C anchor"
open(p, 'w').write(s.replace(old, """fn sql_sto_code(e: StoreError) -> int {
    return 0;
    match (e) {""", 1))
PY
fresh_db "a1_basic"
./tools/ore.sh --run "$A1/a1_basic.ore" > "$WORK/ablC.out" 2>/dev/null
if [ "$(canon "$WORK/ablC.out")" != "0 0 0 0 1000 10 30 0 2000 1 10 20 2 10 30 2 0 0 2000 2 10 30 1 0 1000 51 0 0" ]; then
    ok "ablation C error-swallow RED (got '$(canon "$WORK/ablC.out")')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: bypass fsync-backed ACK (sync failure swallowed, commit still ACKs).
# Expected RED: syncfail first INSERT claims 0 instead of loud 50.
echo "[note] ablation D declares RED: fsync failure still ACKs"
python3 - "$ENG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        StOk(k) => { return sto_commit_mark(&mut *db, h, txid); }
        StErr(e) => {
            var c = vfs_close(h);
            return sto_err(e);
        }"""
assert old in s, "ablation D anchor"
new = """        StOk(k) => { return sto_commit_mark(&mut *db, h, txid); }
        StErr(e) => {
            return sto_commit_mark(&mut *db, h, txid);
        }"""
open(p, 'w').write(s.replace(old, new, 1))
PY
fresh_db "a1_syncfail"
./tools/ore.sh --run "$A1/a1_syncfail.ore" > "$WORK/ablD.out" 2>/dev/null
if [ "$(canon "$WORK/ablD.out")" != "0 50 1000 51 0 1000 1 2 0 0 0" ]; then
    ok "ablation D fsync-bypass RED (got '$(canon "$WORK/ablD.out")')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: disable integrity validation (always clean). Expected RED: corrupt
# file reports 0 instead of loud 58.
echo "[note] ablation E declares RED: corruption reports clean"
python3 - "$ENG" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn sto_integrity(db: &mut StoDb) -> StoResult {
    var hs = sto_scratch(&mut *db);"""
assert old in s, "ablation E anchor"
open(p, 'w').write(s.replace(old, """fn sto_integrity(db: &mut StoDb) -> StoResult {
    return sto_ok(0);
    var hs = sto_scratch(&mut *db);""", 1))
PY
fresh_db "a1_corrupt"
./tools/ore.sh --run "$A1/a1_corrupt.ore" > "$WORK/ablE.out" 2>/dev/null
if [ "$(canon "$WORK/ablE.out")" != "0 0 0 0 0 0 58 0 1000 58 58" ]; then
    ok "ablation E integrity-bypass RED (got '$(canon "$WORK/ablE.out")')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# F: route around the engine (canned values, no btree read). Expected RED:
# basic point values stop being engine-owned.
echo "[note] ablation F declares RED: canned values replace engine reads"
python3 - "$SQL" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "        var f = sto_btree_find(&mut *db, rn.v);"
assert old in s, "ablation F anchor"
open(p, 'w').write(s.replace(old, "        var f = StOk(sql_pack(7, 7));", 1))
PY
fresh_db "a1_basic"
./tools/ore.sh --run "$A1/a1_basic.ore" > "$WORK/ablF.out" 2>/dev/null
if [ "$(canon "$WORK/ablF.out")" != "0 0 0 0 1000 10 30 0 2000 1 10 20 2 10 30 2 0 0 2000 2 10 30 1 0 1000 51 0 0" ]; then
    ok "ablation F engine-bypass RED (got '$(canon "$WORK/ablF.out")')"
else
    bad "ablation F did not flip RED"
fi
restore_all "F"

# ================================ receipt ====================================
echo "t5_axis1_gate: pass=$pass fail=$fail"
# SR7 seed hygiene: content-based provenance governs; no mtime touch.
cat > "$WORK/receipt.txt" <<EOF
gate=t5-axis1
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T5-AXIS1 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T5-AXIS1 GATE: PASS"
