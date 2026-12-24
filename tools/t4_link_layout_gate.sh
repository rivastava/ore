#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Two ordinary link jobs, not a closure attestation. Check predictions
# against actual Mach-O output without executing either program.
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d "${TMPDIR:-/tmp}/ore-layout.XXXXXX");trap 'rm -rf "$d"' EXIT
cat > "$d/a.s" <<'ASM'
.text
.p2align 2
.globl _start
_start:
 bl _helper
 adrp x0, _stamp@PAGE
 add x0, x0, _stamp@PAGEOFF
 ret
.data
.p2align 3
.globl _word
_word:
 .quad _helper
ASM
cat > "$d/b.s" <<'ASM'
.text
.p2align 5
.globl _helper
_helper:
 bl _read
 b _write
.data
.p2align 4
.globl _stamp
_stamp:
 .quad 42
ASM
for n in a b; do as -arch arm64 -o "$d/$n.o" "$d/$n.s"; done
test "$(seed/orelink --link-policy version)" = ORELINK-PLAN-2
seed/orelink --link-policy plan-v2 start "$d/out" "$d/a.o" "$d/b.o" > "$d/plan"
grep -Fxq 'DEF 1 32 _helper' "$d/plan"
grep -Fxq 'DEF 2 16 _stamp' "$d/plan"
grep -Fxq 'LIBSYSTEM _read' "$d/plan"
tools/ore_link.sh -e start -o "$d/out" "$d/a.o" "$d/b.o"
tools/ore_link.sh --verify-final -e start -o "$d/out" "$d/a.o" "$d/b.o"
tools/ore_link.sh -e start -o "$d/other" "$d/b.o" "$d/a.o"
if tools/ore_link.sh --verify-final -e start -o "$d/other" "$d/a.o" "$d/b.o"; then
    echo 'incorrectly accepted valid image from a different layout plan' >&2; exit 1
fi
# Touch only the known unused byte between the two ordinary input
# contributions in our disposable fixture (never execute its modified copies).
for lane in text data; do
    python3 - "$d/out" "$d/fill-$lane" "$lane" <<'PYGAP'
import pathlib, struct, sys
src, dest, lane = sys.argv[1:]
b = bytearray(pathlib.Path(src).read_bytes())
def word(at): return struct.unpack_from("<I", b, at)[0]
assert word(0) == 0xfeedfacf
pos = 32
found = []
for _ in range(word(16)):
    cmd, size = word(pos), word(pos+4)
    assert size >= 8 and pos+size <= len(b)
    if cmd == 0x19:
        for i in range(word(pos+64)):
            q = pos+72+i*80
            assert q+80 <= pos+size
            if bytes(b[q:q+16]).rstrip(b"\0") == ("__"+lane).encode():
                end = struct.unpack_from("<Q",b,q+40)[0]
                rel = {"data":8,"text":16}[lane]
                assert rel < end and word(q+48)+rel < len(b)
                found.append(word(q+48)+rel)
    pos += size
assert len(found) == 1
b[found[0]] = 0x7f
pathlib.Path(dest).write_bytes(b)
PYGAP
    if tools/ore_link.sh --verify-final -e start -o "$d/fill-$lane" "$d/a.o" "$d/b.o" >"$d/gap.log" 2>&1; then
        echo "incorrectly accepted changed $lane fill" >&2; exit 1
    fi
    grep -Fxq "ore_link: invalid inter-object $lane padding" "$d/gap.log" || { cat "$d/gap.log" >&2; exit 1; }
done
# Build ordinary programs with the same exported symbols, offsets, and
# libSystem census, but a different target at a specific ordinary site.
# Each must verify against its own object files, not against the original.
for mode in branch page pointer imports literal; do
    case "$mode" in
      branch) sed 's/bl _helper/bl _start/' "$d/a.s" > "$d/x.s"; cp "$d/b.s" "$d/y.s";;
      page) sed 's/_stamp@PAGEOFF/_word@PAGEOFF/' "$d/a.s" > "$d/x.s"; cp "$d/b.s" "$d/y.s";;
      pointer) sed 's/\.quad _helper/.quad _start/' "$d/a.s" > "$d/x.s"; cp "$d/b.s" "$d/y.s";;
      imports) cp "$d/a.s" "$d/x.s"; sed -e 's/bl _read/bl _write/' -e 's/^ b _write/ b _read/' "$d/b.s" > "$d/y.s";;
      literal) cp "$d/a.s" "$d/x.s"; sed 's/\.quad 42/.quad 47/' "$d/b.s" > "$d/y.s";;
    esac
    as -arch arm64 -o "$d/x.o" "$d/x.s"; as -arch arm64 -o "$d/y.o" "$d/y.s"
    tools/ore_link.sh -e start -o "$d/$mode" "$d/x.o" "$d/y.o"
    if tools/ore_link.sh --verify-final -e start -o "$d/$mode" "$d/a.o" "$d/b.o"; then
        echo "accepted differently linked program: $mode" >&2;exit 1
    fi
done
echo 'ORELINK-LAYOUT-AND-BINDING-PASS'
