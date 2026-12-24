#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# t4_dev_fmt_gate.sh — DEV-05 formatter gate.
#
# Fast section (always runs): every stdlib file formats without rejection
# and is a fixed point (idempotence); negatives prove loud fail-closed
# rejects; --check mode lists dirty files with rc 2 and writes nothing.
# Oracle section (compiler as oracle): the whole formatted tree must
# produce byte-identical --dump-ir for every standalone main
# (obec-ir/assembler/machine/image/ore_ar_main/ore_link_main/ramdisk/rt/obec/orec) —
# formatting preserves meaning, trusted to no formatter claim.
# Ablation (t4_dev_fmt_ablate.sh) mutates one spacing rule and must RED.
# Exit 0 iff ALL checks pass. No retries. Compile-only: no assembler, no
# seed rebuild. Oracle section runs unconditionally, each seed invocation
# supervisor-bounded (loud kill with measured values on genuine breach);
# runs are strictly sequential.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-FMT-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-FMT-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-fmtgate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
SEED_ABS="$(pwd)/seed/obecir"
[ -x "$SEED_ABS" ] || { fail "no-seed"; echo "T4-FMT: PASS=$PASS FAIL=$FAIL"; exit 1; }
LIMITER="$(pwd)/tools/ore_limit.py"

# ---- fast: format + idempotence over the whole stdlib ----
# Reuse the exact native executable for this corpus pass. The public
# wrapper is still exercised by the check-mode command below.
FORMATTER=$(tools/make_dev_owner.sh fmt) || exit 1
nfiles=0
nidem=0
for f in stdlib/*.ore; do
    b=$(basename "$f")
    nfiles=$((nfiles+1))
    if ! "$FORMATTER" "$f" > "$SCRATCH/fmt_$b" 2>"$SCRATCH/fmt_$b.err"; then
        fail "fmt-reject-$b"; head -2 "$SCRATCH/fmt_$b.err"; continue
    fi
    if "$FORMATTER" "$SCRATCH/fmt_$b" 2>/dev/null | cmp -s - "$SCRATCH/fmt_$b"; then
        nidem=$((nidem+1))
    else
        fail "fmt-not-idempotent-$b"
    fi
done
pass "fmt-corpus-files=$nfiles (every file formats, none rejected)"
if [ "$nidem" = "$nfiles" ]; then pass "fmt-idempotent-all=$nidem"; else fail "fmt-idempotent-$nidem-of-$nfiles"; fi

# ---- --check mode ----
printf 'fn main() -> int {\n    print(1);\n    return 0;\n}\n' > "$SCRATCH/clean.ore"
printf 'fn main() -> int{print(1);return 0;}\n' > "$SCRATCH/dirty.ore"
if tools/ore_fmt.sh --check "$SCRATCH/clean.ore" >/dev/null 2>&1; then
    pass "check-clean-passes"
else
    fail "check-rejected-canonical"
fi
if tools/ore_fmt.sh --check "$SCRATCH/dirty.ore" > "$SCRATCH/check.out" 2>&1; then
    fail "check-missed-dirty"
else
    if [ "$?" = "2" ] && grep -q "fmt-dirty" "$SCRATCH/check.out"; then
        pass "check-dirty-listed-rc2"
    else
        fail "check-dirty-wrong-shape"
    fi
fi

# ---- negatives: loud fail-closed rejects ----
printf '/* block */\nfn main() -> int {\n    return 0;\n}\n' > "$SCRATCH/neg_block.ore"
if tools/ore_fmt.sh "$SCRATCH/neg_block.ore" >/dev/null 2>"$SCRATCH/neg_block.err"; then
    fail "neg-block-accepted"
else
    if grep -q "block comments are not ORE" "$SCRATCH/neg_block.err"; then pass "neg-block-loud"; else fail "neg-block-wrong-reason"; head -1 "$SCRATCH/neg_block.err"; fi
fi
printf 'fn main() -> int {\n    // use `ticks` here\n    return 0;\n}\n' > "$SCRATCH/neg_tick.ore"
if tools/ore_fmt.sh "$SCRATCH/neg_tick.ore" >/dev/null 2>"$SCRATCH/neg_tick.err"; then
    pass "neg-tick-in-comment-accepted (comments are verbatim)"
else
    fail "neg-tick-in-comment-rejected"; head -1 "$SCRATCH/neg_tick.err"
fi
printf 'fn main() -> int {\n    print("oops);\n    return 0;\n}\n' > "$SCRATCH/neg_str.ore"
if tools/ore_fmt.sh "$SCRATCH/neg_str.ore" >/dev/null 2>"$SCRATCH/neg_str.err"; then
    fail "neg-str-accepted"
else
    if grep -q "newline in string" "$SCRATCH/neg_str.err"; then pass "neg-str-loud"; else fail "neg-str-wrong-reason"; head -1 "$SCRATCH/neg_str.err"; fi
fi
printf 'fn main() -> int {\n    @@@\n    return 0;\n}\n' > "$SCRATCH/neg_chr.ore"
if tools/ore_fmt.sh "$SCRATCH/neg_chr.ore" >/dev/null 2>"$SCRATCH/neg_chr.err"; then
    fail "neg-char-accepted"
else
    if grep -q "unexpected character" "$SCRATCH/neg_chr.err"; then pass "neg-char-loud"; else fail "neg-char-wrong-reason"; head -1 "$SCRATCH/neg_chr.err"; fi
fi

# ---- oracle: whole formatted tree, per-main IR equality ----
# Fast section is prerequisite: never run expensive oracle compiles when the
# cheap properties already fail.
if [ "$FAIL" != "0" ]; then
    echo "T4-FMT: PASS=$PASS FAIL=$FAIL (fast section RED; oracle skipped)"
    exit 1
fi
# Keep both compiler invocations under the same budget. Preserve
# supervisor diagnostics and stop immediately on a resource failure.
dump_ir() {
    python3 "$LIMITER" --rss-mb 12288 --cpu-secs 600 -- "$SEED_ABS" --backend reg --dump-ir "$1" >"$2" 2>"$2.err"
}
check_dump() {
    head -5 "$3.err" >&2
    case "$1" in
        124|125|126|137) echo "T4-FMT-oracle-RESOURCE-RED: $2 rc=$1" >&2; exit 1;;
        *) fail "oracle-$2-rc$1";;
    esac
}
mkdir -p "$SCRATCH/mir" || exit 1
cp stdlib/*.ore "$SCRATCH/mir/" || exit 1
for f in stdlib/*.ore; do
    b=$(basename "$f")
    "$FORMATTER" "$f" > "$SCRATCH/mir/$b" 2>/dev/null || { fail "oracle-format-$b"; exit 1; }
done
nir=0
nmain=0
for m in obec-ir assembler machine image ore_ar_main ore_link_main ramdisk rt obec orec; do
    nmain=$((nmain+1))
    if dump_ir "stdlib/$m.ore" "$SCRATCH/ir_orig_$m"; then :; else
        check_dump "$?" "original-$m" "$SCRATCH/ir_orig_$m"
        continue
    fi
    if (cd "$SCRATCH/mir" && dump_ir "$m.ore" "$SCRATCH/ir_fmt_$m"); then :; else
        check_dump "$?" "formatted-$m" "$SCRATCH/ir_fmt_$m"
        continue
    fi
    if cmp -s "$SCRATCH/ir_orig_$m" "$SCRATCH/ir_fmt_$m"; then
        nir=$((nir+1))
    else
        fail "oracle-ir-diverged-$m"
    fi
done
if [ "$nir" = "$nmain" ]; then
    pass "oracle-ir-equal-all-mains=$nir (compiler oracle: meaning preserved)"
else
    fail "oracle-ir-$nir-of-$nmain"
fi

echo "T4-FMT: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
