#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# r6_vfs.sh — S4 T0 R6 VFS/resource-policy gate.
#
# Proves ONE file/resource policy across hosted and freestanding:
# every equivalence case runs the SAME ORE source in both environments
# (hosted via ore.sh --run against the host fs; freestanding as an EL0
# task against the ramdisk) and must produce byte-identical UART.
#
# Part 1 — equivalence (tests/r6/*.ore vs .expected, both sides + diff):
#   filetest/filetest2  canonical positives (whole-file + granular flow)
#   p2  open/read/close, reopen/read_at/close, open/close status
#   n1  missing -> NotFound (open + whole-file); empty file -> Ok("")
#   n2  null/model token -> Denied; wrong-kind cap -> Denied
#   n3  forged Handle(99) -> Stale; stale key after close -> Stale;
#       slot reuse across 16 cycles, then a later open still succeeds
# Part 2 — freestanding-only retirement probe:
#   legacy_dead  direct SVC 5-8 calls all fail closed (-1)
# Part 3 — production-front statics (Handle linearity + forge wall).
# Part 4 — alias-retirement path-use: no production caller of the legacy
#   surface may exist (stdlib, backends, runtime, arch decls, shims).
#
# Usage: tools/r6_vfs.sh
# Exit 0 iff every check passes. Serial (QEMU timing determinism).
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-r6vfs.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# name:extra-files-for-ramdisk
EQUIV="filetest: r6_p2_handles: r6_n1_missing:tests/r6/empty.txt r6_n2_denied: r6_n3_stale: r6_n4_badpos: filetest2:"

for entry in $EQUIV; do
    name="${entry%%:*}"
    extra="${entry##*:}"
    case "$name" in
        filetest|filetest2) src="tests/$name.ore"; exp="tests/$name.expected" ;;
        *) src="tests/r6/$name.ore"; exp="tests/r6/$name.expected" ;;
    esac
    # hosted side
    if ! ./tools/ore.sh --run "$src" > "$SCRATCH/$name.host" 2> "$SCRATCH/$name.hosterr"; then
        bad "$name hosted run"
        continue
    fi
    if [ ! -f "$exp" ]; then
        bad "$name missing $exp"
        continue
    fi
    if cmp -s "$SCRATCH/$name.host" "$exp"; then
        ok "$name hosted-exact"
    else
        bad "$name hosted (got: $(tr '\n' ' ' < "$SCRATCH/$name.host"))"
    fi
    # freestanding side
    if [ -n "$extra" ]; then
        ./tools/boot_kernel_ore.sh "$src" "$extra" > "$SCRATCH/$name.boot" 2>&1
    else
        ./tools/boot_kernel_ore.sh "$src" > "$SCRATCH/$name.boot" 2>&1
    fi
    if [ $? -ne 0 ]; then
        bad "$name boot flow"
        continue
    fi
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/$name.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/$name.free"
    if cmp -s "$SCRATCH/$name.free" "$exp"; then
        ok "$name freestanding-exact"
    else
        bad "$name freestanding (got: $(tr '\n' ' ' < "$SCRATCH/$name.free"))"
    fi
    if cmp -s "$SCRATCH/$name.host" "$SCRATCH/$name.free"; then
        ok "$name hosted==freestanding"
    else
        bad "$name POLICY FORK (hosted != freestanding)"
    fi
done

# Part 2: legacy aliases dead (freestanding only; hosted cannot link them).
if ! ./tools/boot_kernel_ore.sh tests/r6/r6_legacy_dead.ore > "$SCRATCH/legacy.boot" 2>&1; then
    bad "legacy_dead boot flow"
else
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/legacy.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/legacy.uart"
    if cmp -s "$SCRATCH/legacy.uart" tests/r6/r6_legacy_dead.expected; then
        ok "legacy SVC5-8 fail closed"
    else
        bad "legacy SVC5-8 NOT dead (got: $(tr '\n' ' ' < "$SCRATCH/legacy.uart"))"
    fi
fi

# Part 3: statics.
while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    name="${entry%%:*}"
    want="${entry##*:}"
    if ./seed/obecir --backend reg "tests/r6/$name.ore" > /dev/null 2> "$SCRATCH/rej.err"; then
        bad "static $name accepted (want reject: $want)"
    elif grep -q "$want" "$SCRATCH/rej.err"; then
        ok "static $name rejects ($want)"
    else
        bad "static $name wrong diagnostic (want: $want; got: $(head -1 "$SCRATCH/rej.err"))"
    fi
done <<'REJECTS'
r6_s1a_move_reject:borrow of moved
r6_s1b_double_close_reject:use of moved value
r6_s1c_copy_reject:use of moved value
r6_s2_forge_reject:Handle
REJECTS

# Part 4: no production legacy path.
if grep -rn 'arch_svc_open(\|arch_svc_read(\|arch_svc_lseek(\|arch_svc_close(' stdlib/ | grep -v '_auth\|// ' | head -3 | grep -q .; then
    bad "legacy leaf callers remain in stdlib"
else
    ok "no legacy leaf callers in stdlib"
fi
if grep -rn 'bl _open$\|bl _read$\|bl _close$\|bl _lseek$' stdlib/*.ore | head -3 | grep -q .; then
    bad "legacy bl targets remain in backend emission"
else
    ok "no legacy bl targets in emission"
fi
if grep -rn 'fn open(\|fn read(\|fn lseek(\|fn close(' stdlib/rt.ore | head -3 | grep -q .; then
    bad "legacy int wrappers remain in rt.ore"
else
    ok "legacy int wrappers gone from rt.ore"
fi
if grep -q 'R6-RETIRED' stdlib/kern.ore; then
    ok "SVC5-8 dispatch retired marker present"
else
    bad "SVC5-8 retirement marker missing"
fi
if grep -q '_ore_read_file:' stdlib/backend.ore stdlib/backend_ir.ore; then
    bad "old _ore_read_file emission remains"
else
    ok "old whole-file emission retired"
fi

# Part 5: T0 composition (§17).
# c1 resource-owning program: same source both environments, identical.
if ! ./tools/ore.sh --run tests/r6/r6_c1_compose.ore > "$SCRATCH/c1.host" 2>&1; then
    bad "c1 hosted run"
elif ! cmp -s "$SCRATCH/c1.host" tests/r6/r6_c1_compose.expected; then
    bad "c1 hosted (got: $(tr '\n' ' ' < "$SCRATCH/c1.host"))"
elif ! ./tools/boot_kernel_ore.sh tests/r6/r6_c1_compose.ore > "$SCRATCH/c1.boot" 2>&1; then
    bad "c1 boot flow"
else
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/c1.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/c1.free"
    if cmp -s "$SCRATCH/c1.free" tests/r6/r6_c1_compose.expected \
        && cmp -s "$SCRATCH/c1.host" "$SCRATCH/c1.free"; then
        ok "c1 composition identical both environments"
    else
        bad "c1 composition (free got: $(tr '\n' ' ' < "$SCRATCH/c1.free"))"
    fi
fi
# c2 fatal-path program (freestanding only): live kalloc + live Handle at
# a slice-OOB kill; the R1 owner reclaims; output ends at the trap.
if ! ./tools/boot_kernel_ore.sh tests/r6/r6_c2_fatal.ore > "$SCRATCH/c2.boot" 2>&1; then
    bad "c2 boot flow"
else
    sed -n '/guest UART output/,/--- end/p' "$SCRATCH/c2.boot" \
        | grep -v -E 'guest UART|--- end|terminating on signal' > "$SCRATCH/c2.free"
    if cmp -s "$SCRATCH/c2.free" tests/r6/r6_c2_fatal.expected; then
        ok "c2 fatal composition reclaimed cleanly"
    else
        bad "c2 fatal composition (got: $(tr '\n' ' ' < "$SCRATCH/c2.free"))"
    fi
fi

echo "r6_vfs: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
