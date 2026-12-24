#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t5_axis2_gate.sh — T5 Axis 2 proof owner: zstd-class binary/codec evidence.
#
# Owns, per the T5 directive §§15-21 (frozen gzip/deflate slice):
#   credible slice: gzip container + stored(00)/fixed(01) deflate blocks,
#     bitwise IEEE CRC32, ISIZE, multi-member, streaming carry, output bound;
#     dynamic blocks loudly unsupported (documented subset boundary)
#   round-trip PASS (empty/1B/text/binary-ramp/10KB multi-block)
#   reference->ORE (stored + fixed frames from zlib oracle -> byte-identical)
#   ORE->reference (ORE frames -> zlib.decompress -> byte-identical)
#   streaming PASS (1-byte/header-split/odd/empty chunks, multi-member)
#   malformed corpus PASS (15 cases, all loud, none empty-success)
#   OOM/failure PASS (bound -20, growth cap observed)
#   ablations A-E (declared RED first, worktree-only, byte-identical restore)
#   replay determinism (b1 + b5 twice -> identical)
#   custody greps (single codec owner, no host codec, vec-only core)
#
# Axis 2 findings:
# F-A2-1 (format truth): zlib byte-aligns (bi_windup) after the final EOB
#   before the trailer. The decoder skips pad bits on final-EOB (stored
#   blocks are already aligned; the drop is 0 there).
# F-A2-2 (length table): RFC 1951 extras from code 273 up are 3/4/5/5
#   (not 2/3/4/4); short reads desync long matches (found at byte 3972
#   of the fixed reference frame).
# F-A2-3 (member handoff): the bit buffer is next-member state and must
#   survive the member transition (clearing it eats the next header).
# F-A2-4 (language): `-` on struct-field-derived values fails IR verify
#   (route through pure-local helpers); `as` binds looser than `<<`
#   (parenthesize conversions); same-file local struct field touch
#   miscompiles (constructors/params/&mut only; tests stay cross-file).
#
# Usage: tools/t5_axis2_gate.sh [workdir]   (default build/sov-t5-axis2)
set -u
cd "$(dirname "$0")/.." || exit 1

WORK="${1:-build/sov-t5-axis2}"
rm -rf "$WORK"
mkdir -p "$WORK" build/t5
HEAD=$(git rev-parse HEAD)
A2=tests/t5/axis2
CODEC=$A2/codec.ore
pass=0
fail=0
ok()   { pass=$((pass+1)); echo "[OK]   $1"; }
bad()  { fail=$((fail+1)); echo "[FAIL] $1"; }

echo "t5_axis2_gate: head=$HEAD work=$WORK"

# ---- pre-flight: no ablation residue from a killed run -----------------------
# Anchors are shapes absent from production (bare `return 1;` occurs in
# production and must not trip).
RESIDUE=0
grep -q -B1 "var st = gz_dec_new(bound);" $CODEC | grep -q "return 1;" && RESIDUE=1
grep -q "if (0 == 1)" $CODEC && RESIDUE=1
grep -q "st.bits = 0; st.nbits = 0;" $CODEC && RESIDUE=1
grep -q "ABL-B" $CODEC && RESIDUE=1
grep -q "ABL-D" $CODEC && RESIDUE=1
if [ "$RESIDUE" = 1 ]; then
    echo "[FAIL] pre-flight: possible ablation residue (restore manually)"; exit 1
fi
ok "pre-flight pristine (no ablation residue)"

# ---- manifest: exact corpus, no silent add/remove -----------------------------
LISTED="b1_roundtrip b2_ref_decode b3_ore_encode b4_stream b5_malformed b6_growth"
for n in $LISTED; do
    if [ ! -f "$A2/$n.ore" ]; then bad "missing $A2/$n.ore"; fi
done
for n in codec filehelp; do
    if [ ! -f "$A2/$n.ore" ]; then bad "missing $A2/$n.ore"; fi
done
disk=$(ls $A2/b*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | sort | tr '\n' ' ' | sed 's/ *$//')
want=$(printf '%s\n' $LISTED | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk" = "$want" ]; then
    ok "manifest disk==listed==[$want]"
else
    bad "manifest drift (disk=[$disk] want=[$want])"
fi
for h in codec filehelp; do
    if [ -f "$A2/$h.ore" ]; then
        ok "manifest harness present ($h.ore)"
    else
        bad "manifest harness missing ($h.ore)"
    fi
done
shasum -a 256 "$A2"/codec.ore "$A2"/filehelp.ore | awk '{print "harness " $2 " " $1}' > "$WORK/harness.sha"
# F8/RC7: harness SHAs pinned, not merely logged.
PIN_CODEC_SHA="f5b40654a88e50b014cadff1b45e29eef3a1082fad70e914f6bf3e2064112cd1"
PIN_FILEHELP_SHA="851ae793be393e5f02ce42494333b064f607a7ce7f8fb6bb3d24084f4b774bd9"
if [ "$(shasum -a 256 "$A2/codec.ore" | awk '{print $1}')" = "$PIN_CODEC_SHA" ] && [ "$(shasum -a 256 "$A2/filehelp.ore" | awk '{print $1}')" = "$PIN_FILEHELP_SHA" ]; then
    ok "harness sha pinned"
else
    bad "harness sha MISMATCH (want codec $PIN_CODEC_SHA filehelp $PIN_FILEHELP_SHA)"
fi

# ---- production freshness ----------------------------------------------------
./tools/ore.sh "$A2/b1_roundtrip.ore" "$WORK/fresh.s" > /dev/null 2> "$WORK/fresh.err" || {
    echo "[FAIL] production compiler cannot build b1_roundtrip.ore"; head -5 "$WORK/fresh.err"; }

# ---- oracle frame generation (deterministic, no repo blobs) ------------------
if ! command -v python3 > /dev/null 2>&1; then
    echo "[FAIL] python3 missing (required reference oracle)"; exit 1
fi
python3 - "$WORK" <<'PY'
import sys, zlib
work = sys.argv[1]
raw = (b'ORE axis2 reference payload: binary framing pressure with tables, matches, literals 0123456789abcdef.' * 40)
assert len(raw) == 4040, len(raw)
open('build/t5/b2_raw.bin','wb').write(raw)
o0 = zlib.compressobj(0, zlib.DEFLATED, 31); open('build/t5/b2_stored.gz','wb').write(o0.compress(raw) + o0.flush())
of = zlib.compressobj(9, zlib.DEFLATED, 31, 9, zlib.Z_FIXED); open('build/t5/b2_fixed.gz','wb').write(of.compress(raw) + of.flush())
open('build/t5/b2_empty.bin','wb').write(b'')
oe = zlib.compressobj(0, zlib.DEFLATED, 31); open('build/t5/b2_empty.gz','wb').write(oe.compress(b'') + oe.flush())
print("oracle frames generated")
PY
ok "oracle frames generated (stored + fixed + empty, raw 4040)"
shasum -a 256 build/t5/b2_raw.bin build/t5/b2_stored.gz build/t5/b2_fixed.gz build/t5/b2_empty.gz > "$WORK/oracle.sha"
# F8/RC7: oracle frame hashes pinned (toolchain drift goes loud, B10).
PIN_ORACLE="68818a39064a9bf8445defd9cb7dc4abc7fffaf5c8ae3c9de735d4e0c69170f9 5ba435934de96ef3bc22ca2bf423d1e0ef2ad30a2859d665c492f0c4131d1213 762173e6ecc14d18452abed154cb68a7bf96de9d9eee02495f9f50ec6fce5343 c3e97038a90ea8bb0a14a863fdbbca60f08be5f4bebbf7d9946431592e76f387"
if [ "$(shasum -a 256 build/t5/b2_raw.bin build/t5/b2_stored.gz build/t5/b2_fixed.gz build/t5/b2_empty.gz | awk '{print $1}' | tr '\n' ' ' | sed 's/ *$//')" = "$PIN_ORACLE" ]; then
    ok "oracle hashes pinned"
else
    bad "oracle hashes MISMATCH (toolchain drift?)"
fi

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
accept_run "$A2/b1_roundtrip.ore" "23 0 24 0 77 0 1047 0 10028 0" "b1_roundtrip"
accept_run "$A2/b2_ref_decode.ore" "0 4040 0 4040 0 0" "b2_ref_decode"
accept_run "$A2/b4_stream.ore" "0 1 0 1 0 1 0 1 2 0" "b4_stream"
accept_run "$A2/b5_malformed.ore" "-24 0 -11 0 -12 0 -13 0 -15 0 -14 0 -16 0 -10 2 -17 1 -18 1 -19 0 -21 3 -22 3 -11 0 1 -20 0" "b5_malformed"
accept_run "$A2/b6_growth.ore" "1 1 1000 1024 -20 0" "b6_growth"

# b3: ORE encodes -> files; the REFERENCE verifies (not ORE trusting itself).
rm -f build/t5/b3_one.gz build/t5/b3_two.gz build/t5/b3_empty.gz
if ! ./tools/ore.sh --run "$A2/b3_ore_encode.ore" > "$WORK/run_b3.out" 2> "$WORK/run_b3.err"; then
    bad "b3 encode failed"; head -3 "$WORK/run_b3.err"
elif [ "$(canon "$WORK/run_b3.out")" = "90 0 5023 0 23 0" ]; then
    ok "accept-run b3_ore_encode"
else
    bad "accept-run b3_ore_encode (got '$(canon "$WORK/run_b3.out")')"
fi
python3 - "$WORK" <<'PY'
import sys, zlib
p1 = b'ORE encoder frame one: the quick brown fox jumps over gzip framing.'
ok = True
for name, want in [('b3_one', p1), ('b3_two', None), ('b3_empty', b'')]:
    d = open('build/t5/%s.gz' % name, 'rb').read()
    got = zlib.decompress(d, 31)
    if want is None:
        want = bytes([(i * 29 + 3) & 255 for i in range(5000)])
    if got != want:
        print("MISMATCH " + name); ok = False
if not ok:
    sys.exit(1)
print("reference verifies ORE frames")
PY
if [ $? = 0 ]; then
    ok "reference verifies ORE frames (both directions genuine)"
else
    bad "reference rejects ORE frames"
fi

# ============================ replay determinism =============================
./tools/ore.sh --run "$A2/b1_roundtrip.ore" > "$WORK/replay1.out" 2>/dev/null
./tools/ore.sh --run "$A2/b1_roundtrip.ore" > "$WORK/replay2.out" 2>/dev/null
if cmp -s "$WORK/replay1.out" "$WORK/replay2.out"; then
    ok "replay determinism (round-trip, same record)"
else
    bad "replay determinism (round-trip diverged)"
fi
./tools/ore.sh --run "$A2/b5_malformed.ore" > "$WORK/replay3.out" 2>/dev/null
./tools/ore.sh --run "$A2/b5_malformed.ore" > "$WORK/replay4.out" 2>/dev/null
if cmp -s "$WORK/replay3.out" "$WORK/replay4.out"; then
    ok "replay determinism (malformed corpus, same record)"
else
    bad "replay determinism (malformed diverged)"
fi

# ============================ custody greps ==================================
if grep -q "^#include" "$CODEC" "$A2"/filehelp.ore; then
    bad "custody codec/filehelp are pure leaves (found include)"
else
    ok "custody codec/filehelp are pure leaves (includer provides deps once)"
fi
if grep -q "extern fn" "$CODEC"; then
    bad "custody codec declares no externs (found)"
else
    ok "custody codec declares no externs"
fi
if grep -q "extern fn" "$A2"/b*.ore; then
    bad "custody tests declare no externs (found)"
else
    ok "custody tests declare no externs"
fi
if [ "$(grep -c "fn gz_decode_all\|fn gz_encode" "$CODEC")" = 2 ]; then
    ok "custody single encode/decode owner"
else
    bad "custody encode/decode owner count"
fi
if grep -qiE "zlib|gzip -|gunzip|popen|system\(|shell_exec" "$CODEC" "$A2"/b*.ore "$A2"/filehelp.ore; then
    bad "custody no host codec/process authority (found)"
else
    ok "custody no host codec/process authority"
fi

# ============================ ablations A-E ==================================
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
mkdir -p "$WORK/backup"
cp "$CODEC" "$WORK/backup/codec.ore"
sha_codec=$(sha_of $CODEC)
mt_codec=$(stat -f "%Sm" -t "%Y%m%d%H%M.%S" "$CODEC")
restore_all() { # label
    cp "$WORK/backup/codec.ore" "$CODEC"
    touch -t "$mt_codec" "$CODEC"
    if [ "$(sha_of "$CODEC")" = "$sha_codec" ]; then
        ok "ablation $1 restore byte-identical"
    else
        bad "ablation $1 restore mismatch"
    fi
}

# A: disable bounds check. Expected RED: b5 case-15 completes (1, not -20).
echo "[note] ablation A declares RED: unbounded output accepted"
python3 - "$CODEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
for old in ["    if (st.mout >= st.bound) { return -20; }",
              "            if (st.mout + len > st.bound) { st.err = 20; return -20; }",
              "            if (st.mout + mlen > st.bound) { st.err = 20; return -20; }"]:
    assert old in s, "ablation A anchor: " + old[:40]
    s = s.replace(old, "    if (0 == 1) { return -20; }", 1)
open(p, 'w').write(s)
PY
./tools/ore.sh --run "$A2/b5_malformed.ore" > "$WORK/ablA.out" 2> "$WORK/ablA.err"
if [ "$(canon "$WORK/ablA.out")" != "-24 0 -11 0 -12 0 -13 0 -15 0 -14 0 -16 0 -10 2 -17 1 -18 1 -19 0 -21 3 -22 3 -11 0 1 -20 0" ]; then
    ok "ablation A bounds-removal RED (got '$(canon "$WORK/ablA.out" | tail -c 60)')"
else
    bad "ablation A did not flip RED"
fi
restore_all "A"

# B: corrupt bit-order (MSB take becomes LSB take). Expected RED: fixed
# reference frame no longer decodes.
echo "[note] ablation B declares RED: bit-order corruption breaks fixed codes"
python3 - "$CODEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = "    var v9 = gz_take_msb(&mut *st, 9);"
assert old in s, "ablation B anchor"
open(p, 'w').write(s.replace(old, "    var v9 = gz_take(&mut *st, 9); // ABL-B", 1))
PY
./tools/ore.sh --run "$A2/b2_ref_decode.ore" > "$WORK/ablB.out" 2> "$WORK/ablB.err"
if [ "$(canon "$WORK/ablB.out")" != "0 4040 0 4040 0 0" ]; then
    ok "ablation B bit-order RED (got '$(canon "$WORK/ablB.out")')"
else
    bad "ablation B did not flip RED"
fi
restore_all "B"

# C: remove streaming carry (fresh buffer per feed). Expected RED: b4
# chunked streams die at the first chunk boundary.
echo "[note] ablation C declares RED: chunk boundaries strand the stream"
python3 - "$CODEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (st.err != 0) { return gz_sub(0, st.err); }"""
assert old in s, "ablation C anchor"
new = """    if (st.err != 0) { return gz_sub(0, st.err); }
    st.bits = 0; st.nbits = 0;"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$A2/b4_stream.ore" > "$WORK/ablC.out" 2> "$WORK/ablC.err"
if [ "$(canon "$WORK/ablC.out")" != "0 1 0 1 0 1 0 1 2 0" ]; then
    ok "ablation C carry-removal RED (got '$(canon "$WORK/ablC.out")')"
else
    bad "ablation C did not flip RED"
fi
restore_all "C"

# D: error -> empty success (truncation claims done). Expected RED: b5
# case-8 reports 1 instead of loud -10.
echo "[note] ablation D declares RED: truncation sold as success"
python3 - "$CODEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """    if (st.stage == 0) {
        if (st.hneed == 0) {
            if (st.members > 0) { return 1; }
            return -24;
        }
    }
    return -10;"""
assert old in s, "ablation D anchor"
new = """    if (st.stage == 0) {
        if (st.hneed == 0) {
            if (st.members > 0) { return 1; }
            return -24;
        }
    }
    return 1; // ABL-D"""
open(p, 'w').write(s.replace(old, new, 1))
PY
./tools/ore.sh --run "$A2/b5_malformed.ore" > "$WORK/ablD.out" 2> "$WORK/ablD.err"
if [ "$(canon "$WORK/ablD.out")" != "-24 0 -11 0 -12 0 -13 0 -15 0 -14 0 -16 0 -10 2 -17 1 -18 1 -19 0 -21 3 -22 3 -11 0 1 -20 0" ]; then
    ok "ablation D error-swallow RED (got '$(canon "$WORK/ablD.out" | tail -c 60)')"
else
    bad "ablation D did not flip RED"
fi
restore_all "D"

# E: bypass production codec (answer without mechanism). Expected RED:
# every decode claims success with empty output.
echo "[note] ablation E declares RED: mechanism bypass answers vacuously"
python3 - "$CODEC" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
old = """fn gz_decode_all(d: Slice<u8>, n: int, bound: int, out: &mut ByteBuf) -> int {
    var st = gz_dec_new(bound);"""
assert old in s, "ablation E anchor"
open(p, 'w').write(s.replace(old, """fn gz_decode_all(d: Slice<u8>, n: int, bound: int, out: &mut ByteBuf) -> int {
    return 1;
    var st = gz_dec_new(bound);""", 1))
PY
./tools/ore.sh --run "$A2/b5_malformed.ore" > "$WORK/ablE.out" 2> "$WORK/ablE.err"
if [ "$(canon "$WORK/ablE.out")" != "-24 0 -11 0 -12 0 -13 0 -15 0 -14 0 -16 0 -10 2 -17 1 -18 1 -19 0 -21 3 -22 3 -11 0 1 -20 0" ]; then
    ok "ablation E bypass RED (got '$(canon "$WORK/ablE.out" | head -c 60)')"
else
    bad "ablation E did not flip RED"
fi
restore_all "E"

# ================================ receipt ====================================
echo "t5_axis2_gate: pass=$pass fail=$fail"
cat > "$WORK/receipt.txt" <<EOF
gate=t5-axis2
status=PASS
head=$HEAD
checks_pass=$pass
checks_fail=$fail
EOF
if [ "$fail" -ne 0 ]; then
    sed -i '' 's/^status=PASS/status=FAIL/' "$WORK/receipt.txt"
    echo "T5-AXIS2 GATE: FAIL"
    exit 1
fi
cat "$WORK/receipt.txt"
echo "T5-AXIS2 GATE: PASS"
