#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t3_x1_gate.sh — T3 X1 proof owner: atomics + ordering + race ownership.
#
# Owns the A-E conjunction required by the T3 directive:
#   A language legality (accept/reject, storage identity, race rule)
#   B IR event preservation across the optimizer
#   C backend instruction-class mapping (frozen table)
#   D trusted model oracle adjudication (herd7)
#   E minimal 2-vCPU execution (QEMU virt, cortex-a72, -smp 2)
# plus the ORE-assembler differential for every new encoding, the X1 consumer,
# and the required ablations (A-F) with byte-identical restoration.
#
# Usage: tools/t3_x1_gate.sh [workdir]   (default build/sov-t3-x1)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t3-x1}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
LANGSRC=tests/t3/x1/lang
ASM=tests/t3/x1/asm
LIT=tests/t3/x1/litmus
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }
note() { echo "[note] $1"; }

echo "t3_x1_gate: head=$HEAD work=$WORK"

# ---- production seed freshness (the gate consumes the production compiler) --
./tools/ore.sh tests/t3/x1/lang/a1_ops.ore "$WORK/a1.s" > /dev/null 2> "$WORK/seed.err" || {
    echo "[FAIL] production compiler cannot build a1_ops.ore"; head -5 "$WORK/seed.err"; }

# ============================ A: language legality ===========================
# accepts (compile + hosted run where the program prints)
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
accept_run a1_ops.ore      "true 7 7 9 10" "a1_ops"
accept_run a2_statics.ore  "3 5 true"   "a2_statics"
accept_run a3_field.ore    "true 4"     "a3_field"
accept_run a4_widths.ore   "1 2 3 4 false" "a4_widths"
accept_run a5_spawn.ore    "2"          "a5_spawn"

# rejects: compile must fail with the owning diagnostic marker
reject() { # file, marker, label
    local src="$LANGSRC/$1" marker="$2" label="$3"
    if ./tools/ore.sh "$src" "$WORK/rej_$label.s" > "$WORK/rej_$label.out" 2> "$WORK/rej_$label.err"; then
        bad "A reject $label (accepted)"
        return
    fi
    # diagnostics may land on stderr (front) or in the redirected compile
    # output (historical note: the driver's LOWER-FAIL used to go to stdout;
    # since F-205 it goes to stderr like every other diagnostic)
    if grep -qF "$marker" "$WORK/rej_$label.err" \
       || grep -qF "$marker" "$WORK/rej_$label.out" \
       || grep -qF "$marker" "$WORK/rej_$label.s"; then
        ok "A reject $label"
    else
        bad "A reject $label (wrong diagnostic: $(head -1 "$WORK/rej_$label.err") / $(head -1 "$WORK/rej_$label.out"))"
    fi
}
reject e1_temp.ore           "requires atomic storage"              "e1_temp"
reject e2_ordinary.ore       "first arg not Atomic"                 "e2_ordinary"
reject e3_release_load.ore   "invalid ordering Release for atomic_load" "e3_release_load"
reject e4_acquire_store.ore  "invalid ordering Acquire for atomic_store" "e4_acquire_store"
reject e5_fence_relaxed.ore  "invalid ordering Relaxed for atomic_fence" "e5_fence_relaxed"
reject e6_bad_width.ore      "unsupported width"                    "e6_bad_width"
reject e7_spawn_shared.ore   "sharing exclusive var across spawn"   "e7_spawn_shared"
reject e8_spawn_double.ore   "sharing exclusive var across spawn"   "e8_spawn_double"
reject e9_param.ore          "requires storage"                     "e9_param"
reject e10_cas_fail_release.ore "invalid failure ordering"          "e10_cas_fail_release"
reject e11_static_bad_elem.ore "unsupported atomic element type"    "e11_static_bad_elem"

# ======================= B: IR event preservation across opt =================
# The atomic event sequence (kind/width/ordering, order-preserving) must be
# identical before and after the optimizer; a dead atomic op must survive.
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
    local n_noopt n_opt
    n_noopt=$(wc -l < "$WORK/b_${label}_noopt.ev" | tr -d ' ')
    n_opt=$(wc -l < "$WORK/b_${label}_opt.ev" | tr -d ' ')
    if [ "$n_noopt" -eq 0 ]; then
        bad "B $label (no atomic events before opt; vacuous)"
        return
    fi
    if cmp -s "$WORK/b_${label}_noopt.ev" "$WORK/b_${label}_opt.ev"; then
        ok "B $label (events preserved: $n_noopt)"
    else
        bad "B $label (event sequence changed: $n_noopt -> $n_opt)"
    fi
}
for t in mp sb cas fence; do bcheck "$LIT/$t.ore" "$t"; done
bcheck "$ASM/c10_seqcst.ore" "c10_seqcst"
# dead atomic op witness: an unused acquire load must not be eliminated
cat > "$WORK/deadload.ore" <<'EOF'
static A: Atomic<int>;
fn main() -> int {
    atomic_load(A, Acquire);
    return 0;
}
EOF
bcheck "$WORK/deadload.ore" "deadload"

# ===================== C: backend instruction-class mapping ==================
c_check() { # file, required-regex, forbidden-regex, label
    local src="$ASM/$1" req="$2" forb="$3" label="$4"
    if ! ./seed/obecir "$src" --backend reg > "$WORK/c_$label.s" 2> "$WORK/c_$label.err"; then
        bad "C $label (compile failed)"; head -2 "$WORK/c_$label.err"; return
    fi
    if ! grep -qE "$req" "$WORK/c_$label.s"; then
        bad "C $label (missing: $req)"; return
    fi
    if [ -n "$forb" ]; then
        if grep -qE "$forb" "$WORK/c_$label.s"; then
            bad "C $label (forbidden present: $forb)"; return
        fi
    fi
    ok "C $label"
}
c_check c1_acquire_load.ore "ldar "                 "dmb "                 "c1_acquire_load"
c_check c2_release_store.ore "stlr "                "dmb "                 "c2_release_store"
c_check c3_relaxed.ore      "str .*\[x16\]|ldr .*\[x16\]" "ldar |stlr |dmb " "c3_relaxed"
c_check c4_cas_relaxed.ore  "ldxr "                 "ldaxr |stlxr "        "c4_cas_relaxed"
c_check c4_cas_relaxed.ore  "stxr "                 ""                     "c4_cas_stxr"
c_check c5_cas_acqrel.ore   "ldaxr "                "ldxr "                "c5_cas_acqrel"
c_check c5_cas_acqrel.ore   "stlxr "                "stxr w1, x0"          "c5_cas_stlxr"
c_check c6_fence.ore        "dmb ish"               ""                     "c6_fence"
c_check c7_narrow.ore       "stlrb "                ""                     "c7_stlrb"
c_check c7_narrow.ore       "stlrh "                ""                     "c7_stlrh"
c_check c7_narrow.ore       "ldarb "                ""                     "c7_ldarb"
c_check c7_narrow.ore       "ldarh "                ""                     "c7_ldarh"
c_check c8_rmw_relaxed.ore  "ldxr "                 "ldaxr "               "c8_rmw_relaxed"
c_check c9_rmw_acqrel.ore   "ldaxr "                "ldxr x17"             "c9_rmw_acqrel"
c_check c10_seqcst.ore      "stlr "                 ""                     "c10_seqcst_store"
c_check c10_seqcst.ore      "ldar "                 ""                     "c10_seqcst_load"

# ===================== assembler differential (production vs oracle) =========
# Fixture precondition: a missing ignored .s fixture must fail loudly instead of
# letting both assemblers 'reject' the same absent file and scoring as a pass.
for f in x1_enc.s x1_enc_bad1.s x1_enc_bad2.s x1_enc_bad3.s x1_enc_bad4.s x1_enc_bad5.s; do
    [ -f "$ASM/$f" ] || bad "ASM fixture missing: $f"
done
if ./tools/asm_ore.sh "$ASM/x1_enc.s" "$WORK/enc_prod.bin" 0x40000000 > /dev/null 2> "$WORK/enc_prod.err"; then
    if python3 tools/ore_asm.py "$ASM/x1_enc.s" "$WORK/enc_oracle.bin" 0x40000000 > /dev/null 2> "$WORK/enc_oracle.err"; then
        if cmp -s "$WORK/enc_prod.bin" "$WORK/enc_oracle.bin"; then
            ok "ASM differential x1_enc (byte-identical)"
        else
            bad "ASM differential x1_enc (byte mismatch)"
        fi
    else
        bad "ASM differential x1_enc (oracle rejected)"
    fi
else
    bad "ASM differential x1_enc (production rejected)"
fi
for b in 1 2 3 4 5; do
    prod_rc=0; oracle_rc=0
    ./tools/asm_ore.sh "$ASM/x1_enc_bad$b.s" "$WORK/bad$b.bin" 0x40000000 > /dev/null 2>&1 || prod_rc=1
    python3 tools/ore_asm.py "$ASM/x1_enc_bad$b.s" "$WORK/bad$b.o.bin" 0x40000000 > /dev/null 2>&1 || oracle_rc=1
    if [ "$prod_rc" -eq 1 ] && [ "$oracle_rc" -eq 1 ]; then
        ok "ASM invalid-operand rejection bad$b"
    else
        bad "ASM invalid-operand rejection bad$b (prod=$prod_rc oracle=$oracle_rc)"
    fi
done

# ================================ D: model oracle ============================
HERD=""
if command -v herd7 > /dev/null 2>&1; then HERD=$(command -v herd7); fi
if [ -z "$HERD" ] && [ -x "$HOME/.opam/default/bin/herd7" ]; then HERD="$HOME/.opam/default/bin/herd7"; fi
if [ -z "$HERD" ]; then
    bad "D model oracle (herd7 not found; install herdtools7 and re-run)"
else
    d_check() { # litmus, expected observation (Never|Sometimes), label
        local f="$LIT/$1" want="$2" label="$3"
        if "$HERD" "$f" > "$WORK/d_$label.txt" 2>&1; then
            if grep -q "Observation .* $want " "$WORK/d_$label.txt"; then
                ok "D oracle $label ($want)"
            else
                bad "D oracle $label (expected $want; got: $(grep Observation "$WORK/d_$label.txt" | head -1))"
            fi
        else
            bad "D oracle $label (herd7 failed)"
        fi
    }
    d_check mp.litmus    "Never"     "mp"
    d_check fence.litmus "Never"     "fence"
    d_check sb.litmus    "Sometimes" "sb"
    d_check tas.litmus   "Never"     "tas"
fi

# ============================ E: minimal 2-vCPU execution ====================
e_check() { # litmus, regex over the census line, label
    local name="$1" want="$2" label="$3"
    if ./tools/t3_x1_litmus.sh "$name" 90 > "$WORK/e_$label.log" 2> "$WORK/e_$label.err"; then
        local line
        line=$(grep -E "^(L[0-9]:|B0|BD|1/0/1/1)" "$WORK/e_$label.log" | head -1)
        if echo "$line" | grep -qE "$want"; then
            ok "E $label ($line)"
        else
            bad "E $label (got '$line' want /$want/)"
        fi
    else
        bad "E $label (harness failed)"; head -2 "$WORK/e_$label.err"
    fi
}
e_check bootcheck "B0"          "bootcheck"
e_check mp        "L1: 64/0"    "mp"
e_check fence     "L4: 64/0"    "fence"
e_check cas       "L3: 64/0"    "cas"
# SB has no forbidden outcome (documented); the census must be four counts
# summing to the fixed round count.
if ./tools/t3_x1_litmus.sh sb 90 > "$WORK/e_sb.log" 2>/dev/null; then
    sbline=$(grep -E "^L2:" "$WORK/e_sb.log" | head -1)
    sum=$(echo "$sbline" | sed 's/^L2: //' | awk -F/ '{print $1+$2+$3+$4}')
    if [ "$sum" = "64" ]; then
        ok "E sb ($sbline, total 64)"
    else
        bad "E sb (census '$sbline' does not sum to 64)"
    fi
else
    bad "E sb (harness failed)"
fi
# single-CPU CAS sanity in the machine image
e_check cassanity "1/0/1/1" "cassanity"

# ============================ X1 consumer ====================================
CELL_ABS="$(pwd)/tests/t3/x1/x1_cell.ore"
sed "s|CELL_INCLUDE_PATH|$CELL_ABS|" > "$WORK/consumer.ore" <<'EOF'
// X1 consumer: the real tests/t3/x1/x1_cell.ore state cell (the same module
// the L3 litmus uses), exercised hosted through the production path.
#include "CELL_INCLUDE_PATH"
fn main() -> int {
    let a = x1_cell_claim();
    let b = x1_cell_claim();
    x1_cell_release();
    let d = x1_cell_claim();
    print(a); print(b); print(d);
    return 0;
}
EOF
if ./tools/ore.sh --run "$WORK/consumer.ore" > "$WORK/consumer.out" 2> "$WORK/consumer.err"; then
    got=$(tr '\n' ' ' < "$WORK/consumer.out" | sed 's/ *$//')
    if [ "$got" = "1 0 1" ]; then ok "consumer cell (claim/CAS/release)"; else bad "consumer cell (got '$got')"; fi
else
    bad "consumer cell (compile/run failed)"
fi

# ============================ ablations A-F ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
FRONT=stdlib/front.ore
OPT=stdlib/opt.ore
BACKEND=stdlib/backend_reg.ore
ASMB=stdlib/assembler.ore
# Ablation restore discipline: every mutated file is backed up first and
# restored from that backup (byte-identical), never via git checkout, because
# the worktree may carry uncommitted work.
mkdir -p "$WORK/backup"
cp "$FRONT" "$WORK/backup/front.ore"
cp "$OPT" "$WORK/backup/opt.ore"
cp "$BACKEND" "$WORK/backup/backend_reg.ore"
cp "$ASMB" "$WORK/backup/assembler.ore"
sha_front=$(sha_of $FRONT); sha_opt=$(sha_of $OPT)
sha_backend=$(sha_of $BACKEND); sha_asm=$(sha_of $ASMB)
mt_front=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$FRONT")
mt_opt=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$OPT")
mt_backend=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$BACKEND")
mt_asm=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$ASMB")
restore_file() { # path, backup, original-sha, label, original-mtime
    cp "$2" "$1"
    touch -t "$5" "$1"
    if [ "$(sha_of "$1")" = "$3" ]; then
        ok "ablation $4 restore byte-identical"
    else
        bad "ablation $4 restore mismatch"
    fi
}

scratch_compiler() { # $1 = output path
    local out="$1"
    local sdks
    sdks="$(xcrun --sdk macosx --show-sdk-path)"
    ./seed/obecir --backend reg stdlib/obec-ir.ore > "$WORK/scratch.s" 2> "$WORK/scratch.err" || { bad "ablation: scratch compile failed"; return 1; }
    as -arch arm64 -o "$WORK/scratch.o" "$WORK/scratch.s" || { bad "ablation: scratch as failed"; return 1; }
    as -arch arm64 -o "$WORK/free.o" tools/free_raw_host.s || return 1
    as -arch arm64 -o "$WORK/vfs.o" tools/vfs_host.s || return 1
    as -arch arm64 -o "$WORK/clock.o" tools/clock_host.s || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$out" \
        "$WORK/scratch.o" "$WORK/free.o" "$WORK/vfs.o" "$WORK/clock.o" -lSystem -syslibroot "$sdks" || { bad "ablation: scratch ld failed"; return 1; }
    chmod +x "$out"
    return 0
}
expect_reject_red() { # compile a negative with the scratch compiler; RED = accepted
    local src="$1" label="$2" C="$3"
    if "$C" "$src" "$WORK/abl.s" > /dev/null 2>&1; then
        ok "ablation $label RED (negative accepted under mutation)"
    else
        bad "ablation $label did not flip RED"
    fi
}
expect_front_owner_red() { # RED = the frontend legality owner no longer rejects
    local src="$1" marker="$2" label="$3" C="$4"
    if "$C" "$src" "$WORK/abl.s" > "$WORK/abl.out" 2> "$WORK/abl.err"; then
        ok "ablation $label RED (frontend check gone; accepted end to end)"
        return
    fi
    if grep -qF "$marker" "$WORK/abl.err"; then
        bad "ablation $label did not flip RED (frontend still rejects)"
    else
        ok "ablation $label RED (frontend check gone; later owner still rejects: $(head -1 "$WORK/abl.err"))"
    fi
}
expect_c_missing() { # compile asm test with the scratch compiler; RED = required pattern absent
    local src="$1" req="$2" label="$3" C="$4"
    if "$C" "$src" --backend reg > "$WORK/abl.s" 2>/dev/null; then
        if grep -qE "$req" "$WORK/abl.s"; then
            bad "ablation $label did not flip RED"
        else
            ok "ablation $label RED (mapping changed)"
        fi
    else
        bad "ablation $label (compile failed)"
    fi
}

# A: allow ordinary storage through an atomic op
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """                if (expr_is_atomic_place(nth_arg(args, 0)) == 0) {
                    diag("type error: atomic operation requires atomic storage (a place)\\n");
                    return -1;
                }"""
assert old in s, "ablation A anchor"
s = s.replace(old, """                if (0 == 1) {
                    diag("type error: atomic operation requires atomic storage (a place)\\n");
                    return -1;
                }""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablA"; then
    expect_front_owner_red "$LANGSRC/e1_temp.ore" "type error: atomic operation requires atomic storage" "A atomic-storage" "$WORK/ablA"
fi
restore_file "$FRONT" "$WORK/backup/front.ore" "$sha_front" "A" "$mt_front"

# B: treat atomic nodes as pure (DCE removes a dead atomic load)
python3 - "$OPT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        IMov(_, _) => { return 1; }
        _ => {}
    }
    return 0;
}"""
assert old in s, "ablation B anchor"
s = s.replace(old, """        IMov(_, _) => { return 1; }
        IAtomicLoad(_, _, _, _, _) => { return 1; }
        IAtomicStore(_, _, _, _, _) => { return 1; }
        _ => {}
    }
    return 0;
}""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablB"; then
    "$WORK/ablB" "$WORK/deadload.ore" --dump-ir > "$WORK/ablB.ir" 2>/dev/null
    n=$(grep -oE 'atomic\.(load|store|rmw|cas)<[^>]*>|fence<[0-9]+>' "$WORK/ablB.ir" | wc -l | tr -d ' ')
    if [ "$n" -eq 0 ]; then ok "ablation B RED (dead atomic load eliminated)"; else bad "ablation B did not flip RED (events=$n)"; fi
fi
restore_file "$OPT" "$WORK/backup/opt.ore" "$sha_opt" "B" "$mt_opt"

# C: lower Acquire load as Relaxed
python3 - "$BACKEND" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            var mnL = "ldr";
            if (aord == 1 || aord == 4) { mnL = "ldar"; }"""
assert old in s, "ablation C anchor"
s = s.replace(old, """            var mnL = "ldr";
            if (0 == 1) { mnL = "ldar"; }""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablC"; then expect_c_missing "$ASM/c1_acquire_load.ore" "ldar " "C acquire-mapping" "$WORK/ablC"; fi
restore_file "$BACKEND" "$WORK/backup/backend_reg.ore" "$sha_backend" "C" "$mt_backend"

# D: replace the exclusive CAS pair with an ordinary load/store pair
python3 - "$BACKEND" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """            var ldxC = "ldxr";
            if (acqC == 1) { ldxC = "ldaxr"; }"""
assert old in s, "ablation D anchor1"
s = s.replace(old, """            var ldxC = "ldr";
            if (0 == 1) { ldxC = "ldaxr"; }""", 1)
old2 = """            var stxC = "stxr";
            if (relC == 1) { stxC = "stlxr"; }"""
assert old2 in s, "ablation D anchor2"
s = s.replace(old2, """            var stxC = "str";
            if (0 == 1) { stxC = "stlxr"; }""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablD"; then expect_c_missing "$ASM/c5_cas_acqrel.ore" "ldaxr " "D cas-atomicity" "$WORK/ablD"; fi
restore_file "$BACKEND" "$WORK/backup/backend_reg.ore" "$sha_backend" "D" "$mt_backend"

# E: delete the fence emission
python3 - "$BACKEND" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """        if (tag == 30) {
            c2 = reg_emit(c2, "    dmb ish\\n");
            return c2;
        }"""
assert old in s, "ablation E anchor"
s = s.replace(old, """        if (tag == 30) {
            return c2;
        }""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablE"; then expect_c_missing "$ASM/c6_fence.ore" "dmb ish" "E fence" "$WORK/ablE"; fi
restore_file "$BACKEND" "$WORK/backup/backend_reg.ore" "$sha_backend" "E" "$mt_backend"

# F: corrupt one new encoding (STLR opcode low bit)
python3 - "$ASMB" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn enc_stlr(sz: int, rt: int, rn: int) -> int {
    var b = 0x889FFC00;"""
assert old in s, "ablation F anchor"
s = s.replace(old, """fn enc_stlr(sz: int, rt: int, rn: int) -> int {
    var b = 0x889FFC01;""", 1)
open(p, 'w').write(s)
PY
if ./tools/make_assembler.sh > /dev/null 2>&1; then
    if ./tools/asm_ore.sh "$ASM/x1_enc.s" "$WORK/ablF_prod.bin" 0x40000000 > /dev/null 2>&1 \
       && python3 tools/ore_asm.py "$ASM/x1_enc.s" "$WORK/ablF_oracle.bin" 0x40000000 > /dev/null 2>&1; then
        if cmp -s "$WORK/ablF_prod.bin" "$WORK/ablF_oracle.bin"; then
            bad "ablation F did not flip RED (differential still matches)"
        else
            ok "ablation F RED (encoder differential mismatch)"
        fi
    else
        bad "ablation F (assembly failed unexpectedly)"
    fi
fi
restore_file "$ASMB" "$WORK/backup/assembler.ore" "$sha_asm" "F" "$mt_asm"
# rebuild the canonical assembler after restoration
./tools/make_assembler.sh > /dev/null 2>&1 && ok "assembler restored and rebuilt"

# ================================ receipt ====================================
cat > "$WORK/receipt.txt" <<EOF
gate=t3-x1
status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)
head=$HEAD
pass=$pass
fail=$fail
EOF
cat "$WORK/receipt.txt"
if [ "$fail" -ne 0 ]; then
    echo "T3 X1 GATE: FAIL ($pass pass / $fail fail)"
    exit 1
fi
echo "T3 X1 GATE: PASS ($pass checks)"
