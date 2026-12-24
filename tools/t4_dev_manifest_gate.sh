#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_manifest_gate.sh — DEV-13 manifest gate.
#
# Proves: emit is deterministic (byte-identical across runs); mtime-only
# changes, clock skew (TZ), and absolute-path moves leave the manifest
# identical (content-only, nothing ambient); any content change/tamper/
# addition/removal fails check loudly with the divergence; missing manifest
# is loud. No compiler. Exit 0 iff ALL pass.
set -u
cd "$(dirname "$0")/.." || exit 1
TOOLS_ABS="$(pwd)/tools"
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-MANIFEST-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-MANIFEST-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-manifestgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

mkdir -p "$SCRATCH/proj"
printf 'fn main() -> int {\n    return 0;\n}\n' > "$SCRATCH/proj/main.ore"
printf 'fn help() -> int {\n    return 1;\n}\n' > "$SCRATCH/proj/help.ore"
LC_ALL=C sh tools/ore_manifest.sh emit "$SCRATCH/proj" > "$SCRATCH/m1.txt" 2>"$SCRATCH/emit.err" || { fail "emit-rc"; head -3 "$SCRATCH/emit.err"; }
LC_ALL=en_US.UTF-8 sh tools/ore_manifest.sh emit "$SCRATCH/proj" > "$SCRATCH/m2.txt" 2>/dev/null
if cmp -s "$SCRATCH/m1.txt" "$SCRATCH/m2.txt"; then pass "emit-deterministic"; else fail "emit-nondeterministic"; fi
# mtime-only + ownership touch: identical.
touch -d "2001-01-01 00:00:00" "$SCRATCH/proj/main.ore"
touch "$SCRATCH/proj/help.ore"
sh tools/ore_manifest.sh emit "$SCRATCH/proj" > "$SCRATCH/m3.txt" 2>/dev/null
if cmp -s "$SCRATCH/m1.txt" "$SCRATCH/m3.txt"; then pass "mtime-drift-identical"; else fail "mtime-drift-moved"; fi
# TZ/clock skew: identical (no timestamps recorded).
TZ="Pacific/Kiritimati" sh tools/ore_manifest.sh emit "$SCRATCH/proj" > "$SCRATCH/m4.txt" 2>/dev/null
if cmp -s "$SCRATCH/m1.txt" "$SCRATCH/m4.txt"; then pass "tz-drift-identical"; else fail "tz-drift-moved"; fi
# Absolute-path move: identical (relative paths only).
cp -r "$SCRATCH/proj" "$SCRATCH/proj2"
sh "$TOOLS_ABS/ore_manifest.sh" emit "$SCRATCH/proj2" > "$SCRATCH/m5.txt" 2>/dev/null
if cmp -s "$SCRATCH/m1.txt" "$SCRATCH/m5.txt"; then pass "abspath-move-identical"; else fail "abspath-move-moved"; fi
# check mode: record then verify green.
cp "$SCRATCH/m1.txt" "$SCRATCH/proj/.oremanifest"
if sh tools/ore_manifest.sh check "$SCRATCH/proj" >/dev/null 2>&1; then
    pass "check-green"
else
    fail "check-green-rejected"
fi
# Tamper -> RED with divergence shown.
printf 'X' >> "$SCRATCH/proj/help.ore"
if sh tools/ore_manifest.sh check "$SCRATCH/proj" >"$SCRATCH/chk.out" 2>"$SCRATCH/chk.err"; then
    fail "tamper-accepted"
else
    if grep -q "DIVERGED" "$SCRATCH/chk.err"; then pass "tamper-loud"; else fail "tamper-wrong-reason"; head -3 "$SCRATCH/chk.err"; fi
fi
# Addition -> RED.
printf 'fn e() -> int {\n    return 0;\n}\n' > "$SCRATCH/proj/extra.ore"
if sh tools/ore_manifest.sh check "$SCRATCH/proj" >/dev/null 2>&1; then
    fail "addition-accepted"
else
    pass "addition-loud"
fi
rm "$SCRATCH/proj/extra.ore"
# Removal -> RED (restore tamper first to isolate removal).
printf 'fn help() -> int {\n    return 1;\n}\n' > "$SCRATCH/proj/help.ore"
rm "$SCRATCH/proj/help.ore"
if sh tools/ore_manifest.sh check "$SCRATCH/proj" >/dev/null 2>&1; then
    fail "removal-accepted"
else
    pass "removal-loud"
fi
# Missing manifest -> loud, not silent pass.
if sh tools/ore_manifest.sh check "$SCRATCH/proj2" >/dev/null 2>&1; then
    fail "missing-manifest-accepted"
else
    pass "missing-manifest-loud"
fi

echo "T4-MANIFEST: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
