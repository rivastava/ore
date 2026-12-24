#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t5_axis4_gate.sh — T5 Axis 4 proof owner: whole-machine selfhost pressure.
#
# Owns, per the T5 directive §§30-35 (integration + observability only;
# no new compiler, no recursive battery during development):
#   store pressure (40-row txn workload: splits, read-back, integrity,
#     reopen; growth engine-observable via page_count)
#   codec pressure (10KB round-trip; growth via cap doubling, pinned)
#   dag pressure (6-op mixed graph over real tasks/channels with op count)
#   compiler unity (all three surfaces build; determinism twice-identical;
#     construction graph-authority check green)
#   ablations A-D (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (p1 + p2 twice -> identical, fresh files each run)
#   custody greps (no host semantics, no externs, per-surface honesty)
#
# Axis 4 findings:
# F-A4-1 (S5 language debt, NOT a T5/S4 blocker): the T2 store world and
#   the T3/T4 task world cannot co-include in one ORE binary (generic
#   Result/SyncErr inference collides at definition sites — same class as
#   T4 F1/F3). Each axis pressures its own surface genuinely; unity lives
#   at compiler/build level (p4), never as a cross-world binary. No
#   S4 clause requires a single store+task binary; no foundation was
#   changed to fake one.
# F-A4-2: hosted test binaries do not link the freestanding census
#   leaves (heap_nalloc et al. are QEMU-only); pressure is observed
#   through ORE-level resources (page_count, caps, op counts), which the
#   T0/T1 gates already tie to the real allocator.
#
# Usage: tools/t5_axis4_gate.sh [workdir]   (default build/sov-t5-axis4)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t5-axis4}"
rm -rf "$WORK"
mkdir -p "$WORK" build/t5
HEAD=$(git rev-parse HEAD)
A4=tests/t5/axis4
VEC=stdlib/vec.ore
RT=stdlib/rt.ore
STO=stdlib/store.ore
MAC=stdlib/machine.ore
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t5_axis4_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
RESIDUE=0
grep -q "if (0 == 1)" $VEC $RT $STO $MAC $A4/p1_store_pressure.ore $A4/p2_codec_pressure.ore $A4/p3_dag_pressure.ore && RESIDUE=1
grep -q "ABL-B4\|ABL-D4" $STO && RESIDUE=1
grep -q "m.iv\[COUNT\]" $MAC && RESIDUE=1
if [ "$RESIDUE" = 1 ]; then
    echo "[FAIL] pre-flight: possible ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- manifest: exact corpus, no silent add/remove -----------------------------
LISTED="p1_store_pressure p2_codec_pressure p3_dag_pressure"
for n in $LISTED; do
    if [ ! -f "$A4/$n.ore" ]; then bad "missing $A4/$n.ore"; fi
done
disk=$(ls $A4/p*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want=$(printf '%s\n' $LISTED | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk" = "$want" ]; then
    ok "manifest disk==listed==[$want]"
else
    bad "manifest drift (disk=[$disk] want=[$want])"
fi

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$A4/p1_store_pressure.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build p1_store_pressure.ore"; head -5 "$WORK/fresh.err"; }

# ============================ corpus: exact runs =============================
canon() { grep -v "^ore.sh:" "$1" | tr '\n' ' ' | sed 's/ *$//'; }
fresh_db() { rm -f "build/t5/$1.db" "build/t5/$1.wal"; }
accept_run() { # file, dbtag-or-empty, expected-stdout, label
    local src="$1" tag="$2" want="$3" label="$4"
    if [ -n "$tag" ]; then fresh_db "$tag"; fi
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
accept_run "$A4/p1_store_pressure.ore" p1_press "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 40 8 0 0 0 0 40 0 0" "p1_store_pressure"
accept_run "$A4/p2_codec_pressure.ore" "" "1 10028 1 10000 16384 0" "p2_codec_pressure"
accept_run "$A4/p3_dag_pressure.ore" "" "101 0 100 0 100 0 101 0 151 100 0 100 0 101 0 152 0 100 0 3 52 1 0" "p3_dag_pressure"

# pressure honesty: p1 footprint is real growth (page_count 8, not 2).
case "$(canon "$WORK/run_p1_store_pressure.out")" in
    *" 40 8 "*) ok "pressure honesty (splits observed, not assumed)" ;;
    *) bad "pressure honesty (no split growth)" ;;
esac

# ============================ p4: compiler unity =============================
for f in p1_store_pressure p2_codec_pressure p3_dag_pressure; do
    if ! ./tools/ore.sh --asm "$A4/$f.ore" > "$WORK/asm_$f.s" 2> "$WORK/asm_$f.err"; then
        bad "unity build $f"; head -3 "$WORK/asm_$f.err"
    else
        ok "unity build $f (surface compiles)"
    fi
done
./tools/ore.sh --asm "$A4/p2_codec_pressure.ore" > "$WORK/asm_rep1.s" 2>/dev/null
./tools/ore.sh --asm "$A4/p2_codec_pressure.ore" > "$WORK/asm_rep2.s" 2>/dev/null
if cmp -s "$WORK/asm_rep1.s" "$WORK/asm_rep2.s"; then
    ok "unity determinism (same source, identical assembly)"
else
    bad "unity determinism (assembly diverged)"
fi
if ./tools/check_graph_authority.sh > "$WORK/graph_auth.out" 2>&1; then
    ok "construction graph-authority check"
else
    bad "construction graph-authority check"; tail -3 "$WORK/graph_auth.out"
fi
wc -c "$WORK"/asm_p*.s | tr '\n' ' ' > "$WORK/sizes.out"
echo ""
ok "unity assembly sizes recorded ($(cat "$WORK/sizes.out"))"

# ============================ replay determinism =============================
fresh_db "p1_press"
./tools/ore.sh --run "$A4/p1_store_pressure.ore" > "$WORK/replay1.out" 2>/dev/null
fresh_db "p1_press"
./tools/ore.sh --run "$A4/p1_store_pressure.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (store pressure, fresh files)"
else
    bad "replay determinism (store pressure diverged)"
fi
./tools/ore.sh --run "$A4/p2_codec_pressure.ore" > "$WORK/replay3.out" 2>/dev/null
./tools/ore.sh --run "$A4/p2_codec_pressure.ore" > "$WORK/replay4.out" 2>/dev/null
if cmp -s "$WORK/replay3.out" "$WORK/replay4.out"; then
    ok "replay determinism (codec pressure)"
else
    bad "replay determinism (codec pressure diverged)"
fi

# ============================ custody greps ==================================
if grep -q "extern fn" "$A4"/p*.ore; then
    bad "custody pressure tests declare no externs (found)"
else
    ok "custody pressure tests declare no externs"
fi
if grep -qiE "socket|network|http|process_|thread|zlib|sqlite|popen|shell_exec" "$A4"/p*.ore; then
    bad "custody no host/network/process/oracle authority (found)"
else
    ok "custody no host/network/process/oracle authority"
fi

# ============================ ablations A-D ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
for f in vec rt sto mac; do
    case $f in
        vec) cp "$VEC" "$WORK/backup/vec.ore" ;;
        rt) cp "$RT" "$WORK/backup/rt.ore" ;;
        sto) cp "$STO" "$WORK/backup/store.ore" ;;
        mac) cp "$MAC" "$WORK/backup/machine.ore" ;;
    esac
done
sha_vec=$(sha_of $VEC)
sha_rt=$(sha_of $RT)
sha_sto=$(sha_of $STO)
sha_mac=$(sha_of $MAC)
mt_vec=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$VEC")
mt_rt=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$RT")
mt_sto=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$STO")
mt_mac=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$MAC")
restore_all() { # label
    cp "$WORK/backup/vec.ore" "$VEC"
    cp "$WORK/backup/rt.ore" "$RT"
    cp "$WORK/backup/store.ore" "$STO"
    cp "$WORK/backup/machine.ore" "$MAC"
    touch -t "$mt_vec" "$VEC"
    touch -t "$mt_rt" "$RT"
    touch -t "$mt_sto" "$STO"
    touch -t "$mt_mac" "$MAC"
    if [ "$(sha_of "$VEC")" = "$sha_vec" ] && [ "$(sha_of "$RT")" = "$sha_rt" ] \
        && [ "$(sha_of "$STO")" = "$sha_sto" ] && [ "$(sha_of "$MAC")" = "$sha_mac" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: allocator growth off (ByteBuf never grows). Expected RED: p2 (which
# needs 16384-cap growth) fails; tiny pushes still fit.
echo "[note] ablation A declares RED: growthless allocator starves pressure"
python3 - "$VEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    if (b.len == b.cap) {"
assert old in s, "ablation A anchor"
open(p, 'w').write(s.replace(old, "    if (0 == 1) {", 1))
PY
./tools/ore.sh --run "$A4/p2_codec_pressure.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "1 10028 1 10000 16384 0" ]; then
    ok "ablation A growth-removal RED (got '$(canon "$WORK/ablA.out" | head -c 60)')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: page allocation off (engine cannot grow). Expected RED: p1 inserts
# fail loudly once the initial pages fill.
echo "[note] ablation B declares RED: storageless engine refuses growth"
python3 - "$STO" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "fn sto_alloc_page(db: &mut StoDb, txid: int) -> StoResult {"
assert old in s, "ablation B anchor"
open(p, 'w').write(s.replace(old, old + "\n    return sto_err(TdbNoSlot); // ABL-B4", 1))
PY
fresh_db "p1_press"
./tools/ore.sh --run "$A4/p1_store_pressure.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 40 8 0 0 0 0 40 0 0" ]; then
    ok "ablation B alloc-removal RED (got '$(canon "$WORK/ablB.out" | head -c 60)')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: construction authority bypass (Machine read inside a Graph emitter).
# Expected RED: the authority lock fails loudly.
echo "[note] ablation C declares RED: graph authority violated"
python3 - "$MAC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "fn emit_plan_graph(g: MachineGraph, m: Machine) {"
assert old in s, "ablation C anchor"
new = old + "\n    var planted = m.iv[COUNT];"
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/check_graph_authority.sh > "$WORK/ablC.out" 2>&1
if [ $? != 0 ]; then
    ok "ablation C authority-bypass RED"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: btree split off (no structural growth). Expected RED: p1 page_count
# stays flat (no 8) although inserts claim success.
echo "[note] ablation D declares RED: growth guard blinded"
python3 - "$STO" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "fn sto_bt_split(db: &mut StoDb, txid: int, cs: int, cpid: int, pos: int, key: int, val: int, rkid: int) -> StoResult {"
assert old in s, "ablation D anchor"
open(p, 'w').write(s.replace(old, old + "\n    return sto_err(TdbNoSlot); // ABL-D4", 1))
PY
fresh_db "p1_press"
./tools/ore.sh --run "$A4/p1_store_pressure.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 40 8 0 0 0 0 40 0 0" ]; then
    ok "ablation D split-removal RED (got '$(canon "$WORK/ablD.out" | head -c 60)')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# ================================ receipt ====================================
echo "t5_axis4_gate: pass=$pass fail=$fail"
# SR7 seed hygiene: content-based provenance governs; no mtime touch.
cat > "$WORK/receipt.txt" <<EOF
gate=t5-axis4
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T5-AXIS4 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T5-AXIS4 GATE: PASS"
