#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t3_x30_closure_gate.sh — T3 X3-0 focused proof owner: closure move-capture
# ownership repair (internal X3 prerequisite; not a cumulative component).
#
# Owns: P1-P7 positives (exact stdout), N1-N3/N5-N6 compile rejects with
# owning diagnostics, N4 runtime second-lifecycle proof, and ablations
# X0-A (unconditional env drop) + X0-B (re-entrant consuming call) with
# byte-identical restoration.
#
# Usage: tools/t3_x30_closure_gate.sh [workdir]   (default build/sov-t3-x30)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t3-x30}"
rm -rf "$WORK"
mkdir -p "$WORK"
HEAD=$(git rev-parse HEAD)
CORPUS=tests/t3/x30
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t3_x30_closure_gate: head=$HEAD work=$WORK"

./tools/ore.sh "$CORPUS/p1_readonly.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build p1_readonly.ore"; head -5 "$WORK/fresh.err"; }

accept_run() { # file, expected-stdout, label
    local src="$CORPUS/$1" want="$2" label="$3"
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
accept_run p1_readonly.ore    "11 12 7 7 13" "p1_readonly"
accept_run p2_consume_once.ore "7 1"         "p2_consume_once"
accept_run p3_returned.ore    "65 66"       "p3_returned"
accept_run p4_never_called.ore "0 1"        "p4_never_called"
accept_run p5_transfer.ore    "7 1"         "p5_transfer"
accept_run p6_generic.ore     "7"           "p6_generic"
accept_run p7_ordinary.ore    "1 21 33"     "p7_ordinary"
accept_run n4_second_life.ore "7 8 2"       "n4_second_life"

reject() { # file, marker, label
    local src="$CORPUS/$1" marker="$2" label="$3"
    if ./tools/ore.sh "$src" "$WORK/rej_$label.s" > "$WORK/rej_$label.out" 2> "$WORK/rej_$label.err"; then
        bad "reject $label (accepted)"
        return
    fi
    if grep -qF "$marker" "$WORK/rej_$label.err" \
       || grep -qF "$marker" "$WORK/rej_$label.out" \
       || grep -qF "$marker" "$WORK/rej_$label.s"; then
        ok "reject $label"
    else
        bad "reject $label (wrong diagnostic: $(head -1 "$WORK/rej_$label.err") / $(head -1 "$WORK/rej_$label.out"))"
    fi
}
reject n1_double_call.ore      "use of moved value 'f'"      "n1_double_call"
reject n2_use_after_consume.ore "borrow of moved"             "n2_use_after_consume"
reject n3_copy.ore             "use of moved value 'f'"      "n3_copy"
reject n5_nested.ore           "borrow of moved"             "n5_nested"
reject n6_partial.ore          "cannot partially move out of closure capture" "n6_partial"

# ============================ ablations X0-A/B ===============================
# Mutations touch ONLY stdlib/lower.ore + stdlib/front.ore (read as compiler
# source, rebuilt via scratch compilers like the X1 discipline), run, and
# are restored byte-identically (content + mtime). Expected RED declared
# BEFORE each mutation.
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
FRONT=stdlib/front.ore
LOWER=stdlib/lower.ore
mkdir -p "$WORK/backup"
cp "$FRONT" "$WORK/backup/front.ore"
cp "$LOWER" "$WORK/backup/lower.ore"
sha_front=$(sha_of $FRONT); sha_lower=$(sha_of $LOWER)
mt_front=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$FRONT")
mt_lower=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$LOWER")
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

# X0 runner: compile+link+run a test with a scratch compiler binary. NOTE:
# the driver takes a SINGLE positional input with asm on stdout (the ore.sh
# shape); passing a second positional makes it read that (missing) file.
# A `src out.s` form silently compiles an empty program and yields vacuous
# REDs — never use it.
x30_run() { # compiler, src, label
    local C="$1" src="$2" label="$3"
    local sdks
    sdks="$(xcrun --sdk macosx --show-sdk-path)"
    "$C" --backend reg "$src" > "$WORK/xr_$label.s" 2> "$WORK/xr_$label.err" || return 1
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

# X0-A: restore the old unconditional env drop (remove the tombstone skip).
# Expected RED: the consume-once census double-releases (outcome != 7 1).
echo "[note] ablation X0-A declares RED: p2 census breaks without skip"
python3 - "$LOWER" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """                    var czn = b_vreg(c);
                    b_setty(c, czn, 2, 0);
                    b_emit(c, ICmp(13, czn, cv, b_const(c, 0, 0)));
                    var cdropB = b_new_block(c);
                    var cnextB = b_new_block(c);
                    b_emit(c, IBr(czn, cdropB, cnextB));
                    b_set_cur(c, cdropB);
                    b_emit_drop_val(c, cv, cty, 0, 0);
                    // Explicit join: never rely on fallthrough (the backend
                    // is free to lay blocks out in any order).
                    if (b_closed(c.cur) == 0) {
                        b_emit(c, IBr(-1, cnextB, cnextB));
                    }
                    b_set_cur(c, cnextB);"""
assert old in s, "ablation X0-A anchor"
s = s.replace(old, """                    b_emit_drop_val(c, cv, cty, 0, 0);""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablA"; then
    x30_run "$WORK/ablA" "$CORPUS/p2_consume_once.ore" "ablA" > "$WORK/ablA.out" 2>&1
    if [ "$(tr '\n' ' ' < "$WORK/ablA.out" | sed 's/ *$//')" != "7 1" ]; then
        ok "ablation X0-A RED (census broke: '$(tr '\n' ' ' < "$WORK/ablA.out" | sed 's/ *$//')')"
    else
        bad "ablation X0-A did not flip RED (still 7 1)"
    fi
fi
restore_file "$LOWER" "$WORK/backup/lower.ore" "$sha_lower" "X0-A" "$mt_lower"

# X0-B: allow a second consuming invocation (remove call-moves-callee).
# Expected RED: n1 compiles (the re-entry negative is accepted).
echo "[note] ablation X0-B declares RED: n1 accepted without callee linearity"
python3 - "$FRONT" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """                if (closure_is_consuming(vt) == 1) {
                    if (handle_move_source(EVar(name), env) != 0) { return -1; }
                }"""
assert old in s, "ablation X0-B anchor"
s = s.replace(old, """                if (0 == 1) {
                    if (handle_move_source(EVar(name), env) != 0) { return -1; }
                }""", 1)
open(p, 'w').write(s)
PY
if scratch_compiler "$WORK/ablB"; then
    if "$WORK/ablB" --backend reg "$CORPUS/n1_double_call.ore" > "$WORK/ablB.s" 2> "$WORK/ablB.err"; then
        ok "ablation X0-B RED (double call accepted without linearity)"
    else
        bad "ablation X0-B did not flip RED (still rejected: $(head -1 "$WORK/ablB.err"))"
    fi
fi
restore_file "$FRONT" "$WORK/backup/front.ore" "$sha_front" "X0-B" "$mt_front"

# ================================ receipt ====================================
echo "t3_x30_closure_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t3-x30
status=$([ "$fail" -eq 0 ] && echo PASS || echo FAIL)
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
cat "$WORK/receipt.txt"
if [ "$fail" -ne 0 ]; then
    echo "T3-X30 GATE: FAIL"
    exit 1
fi
echo "T3-X30 GATE: PASS"
