#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Challenge both the final Mach-O reader and the production install path.
# Host tools construct deliberately inconsistent artifacts only.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/ore-link-test.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "T4-LINK-FAIL $*" >&2; exit 1; }
reject() {
    expected=$1
    shift
    if "$@" >"$work/out" 2>"$work/err"; then fail "accepted $expected"; fi
    grep -Fq "$expected" "$work/err" || { cat "$work/err" >&2; fail "expected $expected"; }
    echo "T4-LINK-PASS $expected"
}
run_code() {
    rc=0
    "$1" || rc=$?
    [ "$rc" -eq "$2" ] || fail "$1 returned $rc (expected $2)"
}

obj="$work/two entries.o"
cat >"$work/in.s" <<'ASM'
.globl _chosen
.globl _other
_chosen:
    mov x0, #42
    ret
_other:
    mov x0, #23
    ret
ASM
as -arch arm64 -o "$obj" "$work/in.s"
tools/ore_link.sh -e chosen -o "$work/good" "$obj"
tools/ore_link.sh --verify-final -e chosen -o "$work/good" "$obj"
run_code "$work/good" 42
echo "T4-LINK-PASS valid executable"

# Both symbols are still in __text. A test that checks symbol existence
# alone will accept this binary even though the loader executes _other.
SDK=$(xcrun --sdk macosx --show-sdk-path)
ld -arch arm64 -platform_version macos 26.0 26.1 -e _other -o "$work/wrong" "$obj" -lSystem -syslibroot "$SDK"
run_code "$work/wrong" 23
reject 'final LC_MAIN does not select entry _chosen' tools/ore_link.sh --verify-final -e chosen -o "$work/wrong" "$obj"
run_code "$work/wrong" 23

python3 - "$work" <<'PY'
import pathlib, struct, sys
root = pathlib.Path(sys.argv[1])
original = (root / "good").read_bytes()
def mutate(name, offset, value):
    data = bytearray(original)
    data[offset:offset+len(value)] = value
    assert data != original and len(data) == len(original)
    (root / name).write_bytes(data)
pos = 32
for _ in range(struct.unpack_from("<I", original, 16)[0]):
    cmd, size = struct.unpack_from("<II", original, pos)
    if cmd == 50:
        mutate("os", pos+12, struct.pack("<I", 25 << 16))
    if cmd == 12:
        mutate("missing", pos, struct.pack("<I", 0))
        start = original.index(b"libSystem.B.dylib", pos, pos+size)
        mutate("foreign", start, b"libOtherX")
    if cmd == 2:
        mutate("bounds", pos+12, struct.pack("<I", 0xffffffff))
    pos += size
PY
reject 'frozen-plan drift' tools/ore_link.sh --verify-final -e chosen -o "$work/os" "$obj"
reject 'missing or duplicate final link metadata' tools/ore_link.sh --verify-final -e chosen -o "$work/missing" "$obj"
reject 'final binary dylib closure diverged' tools/ore_link.sh --verify-final -e chosen -o "$work/foreign" "$obj"
reject 'invalid symbol or string table extent' tools/ore_link.sh --verify-final -e chosen -o "$work/bounds" "$obj"

mkdir "$work/bin" "$work/tools" "$work/seed"
cp tools/ore_link.sh "$work/tools/"
reject 'missing ORE link policy owner' "$work/tools/ore_link.sh" -e chosen -o "$work/absent" "$obj"
[ ! -e "$work/absent" ] || fail "installed output without policy owner"
cat >"$work/bin/ld" <<'SH'
#!/bin/sh
while [ "$#" -gt 1 ]; do
    if [ "$1" = -o ]; then exec cp "$ALTERED" "$2"; fi
    shift
done
exit 1
SH
chmod +x "$work/bin/ld"
cp "$work/good" "$work/stable"
reject 'final LC_MAIN does not select entry _chosen' env ALTERED="$work/wrong" PATH="$work/bin:$PATH" tools/ore_link.sh -e chosen -o "$work/stable" "$obj"
cmp "$work/good" "$work/stable" || fail "rejected binary replaced existing output"
echo 'T4-LINK-PASS rejected output never installed'
