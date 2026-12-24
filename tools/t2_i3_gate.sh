#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t2_i3_gate.sh -- T2 I3 durable storage engine family proof owner.
#
# Owns: the redo-WAL storage engine (stdlib/store.ore) over stdlib/vfs.ore —
# page images/lanes/checksums, the bounded page cache with deterministic
# replacement and pinned uncommitted pages, the transaction state machine
# (begin/stage/commit/checkpoint/abort), the file backend (real files +
# real fsync) and the volatile ram backend, recovery/torn-tail
# adjudication, integrity_check, and the transactional btree consumer.
# Proof classes:
#   hosted==QEMU byte-identical: i3_cache (31), i3_txn (15), i3_ram (19) —
#     the same engine source over the volatile backend in both worlds.
#   hosted-only durability: i3_lanes (23), i3_commit (16), i3_kv (13),
#     i3_cache2 (12), i3_torn (13), i3_syncfail (28), i3_corrupt (13),
#     i3_bytes (18, hosted==QEMU: embedded NUL / 0xff / invalid-UTF-8 /
#     post-NUL checksum coverage / arbitrary WAL payload round-trip),
#     i3_text (12: the text boundary rejects embedded-NUL files loudly),
#     i3_auth (13), i3_api (7), i3_half (1+1, harness surgery).
#   QEMU-only truthfulness: i3_prov (9) — read-only medium denies every
#     durability leaf; volatile commit is TdbVolatile, never an ACK.
#   crash matrix: process A to a failpoint (hard exit, no cleanup),
#     process B reopens/re-recovers in a fresh process; ACKed state must
#     survive, unacked state may survive but never corrupts.
#   independent oracle: a Python parser re-derives the header checksum,
#     every page CRC, the btree reachability/ordering, and the key/value
#     map from the persisted home file bytes (never trusting ORE's own
#     verdicts).
#   structural guards: the engine cannot claim durability without the sync
#     leaf; the ram backend has no path that returns an ACK.
# Serial (QEMU timing determinism). Receipt binds exact HEAD.
set -u
cd "$(dirname "$0")/.." || exit 1
WORK="${1:-build/sov-t2-i3}"
HEAD=$(git rev-parse HEAD)
mkdir -p "$WORK" build/t2
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# positive manifest: exactly these, no silent additions/removals/renames.
LISTED_POS="i3_api i3_auth i3_bytes i3_cache i3_cache2 i3_commit i3_corrupt i3_crash_a i3_crash_b i3_half i3_kv i3_lanes i3_prov i3_ram i3_syncfail i3_text i3_torn i3_txn"
for n in $LISTED_POS; do
    [ -f "tests/t2/$n.ore" ] || { bad "missing tests/t2/$n.ore"; }
done
disk_pos=$(ls tests/t2/i3_*.ore 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.ore$//' | grep -v '^i3n_' | sort | tr '\n' ' ' | sed 's/ *$//')
want_pos=$(printf '%s\n' $LISTED_POS | sort | tr '\n' ' ' | sed 's/ *$//')
if [ "$disk_pos" != "$want_pos" ]; then bad "positive manifest drift (disk=[$disk_pos] want=[$want_pos])"; else ok "positive manifest disk==listed==[$want_pos]"; fi

uart_of() { # $1 = boot log; prints lines between UART markers
    sed -n '/guest UART output/,/--- end/p' "$1" | grep -v -E 'guest UART|--- end|terminating on signal' | tr -d '\0'
}
check_marker() { # $1 = out file, $2 = marker, $3 = count
    if grep -q "$2" "$1" && ! grep -q "FAIL" "$1"; then
        N=$(grep -A1 "$2" "$1" | tail -1 | tr -d ' \r')
        if [ "$N" = "$3" ]; then
            return 0
        fi
        return 2
    fi
    return 1
}
# Warm-up: if stdlib is newer than the seed, the first ore.sh invocation
# self-rebuilds it and prints a notice on stderr; hosted outputs captured
# with 2>&1 would then differ from UART. Trigger any pending rebuild once
# up front so every comparison below sees clean program output.
./tools/ore.sh --asm tests/t2/i3_cache.ore > /dev/null 2>&1 || true

rm_test_db() { # deterministic fresh file-backed scenarios
    rm -f build/t2/$1.db build/t2/$1.wal
}
run_hosted() { # $1 = name; writes $WORK/$1_host.out
    ./tools/ore.sh --run "tests/t2/$1.ore" > "$WORK/$1_host.out" 2>&1
}
run_qemu() { # $1 = name; writes $WORK/$1_qemu.out
    if ./tools/boot_kernel_ore.sh "tests/t2/$1.ore" > "$WORK/$1_qemu.log" 2>&1; then
        uart_of "$WORK/$1_qemu.log" > "$WORK/$1_qemu.out"
        return 0
    fi
    return 1
}
run_equiv() { # $1 = name, $2 = marker, $3 = count, $4 = pre-clean name (optional)
    [ -n "${4:-}" ] && rm_test_db "$4"
    if ! run_hosted "$1"; then bad "hosted $1 run failed"; return; fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
    if run_qemu "$1"; then
        if check_marker "$WORK/$1_qemu.out" "$2" "$3"; then
            ok "qemu $1: $2 passes= $3"
        else
            bad "qemu $1 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
        if cmp -s "$WORK/$1_host.out" "$WORK/$1_qemu.out"; then
            ok "hosted==qemu differential $1 ($3)"
        else
            bad "hosted!=qemu differential $1"
        fi
    else
        bad "qemu $1 boot failed"
    fi
}
run_hosted_only() { # $1 = name, $2 = marker, $3 = count, $4 = pre-clean name (optional)
    [ -n "${4:-}" ] && rm_test_db "$4"
    if ! run_hosted "$1"; then bad "hosted $1 run failed"; return; fi
    if check_marker "$WORK/$1_host.out" "$2" "$3"; then
        ok "hosted $1: $2 passes= $3"
    else
        bad "hosted $1 output: $(tail -3 "$WORK/$1_host.out" | tr '\n' ' ')"
    fi
}
run_qemu_only() { # $1 = name, $2 = marker, $3 = count
    if run_qemu "$1"; then
        if check_marker "$WORK/$1_qemu.out" "$2" "$3"; then
            ok "qemu $1: $2 passes= $3"
        else
            bad "qemu $1 output: $(tail -3 "$WORK/$1_qemu.out" | tr '\n' ' ')"
        fi
    else
        bad "qemu $1 boot failed"
    fi
}

# ---- 1. hosted==QEMU engine equivalence (volatile backend, same policy) ----
run_equiv i3_cache I3-CACHE-OK 31
run_equiv i3_txn I3-TXN-OK 15
run_equiv i3_ram I3-RAM-OK 20
run_equiv i3_bytes I3-BYTES-OK 18

# ---- 2. hosted durability engine suites (real files + real fsync) ----
run_hosted_only i3_lanes I3-LANES-OK 23 i3_lanes
run_hosted_only i3_auth I3-AUTH-OK 13
run_hosted_only i3_api I3-API-OK 7 i3_api
run_hosted_only i3_commit I3-COMMIT-OK 16 i3_commit
run_hosted_only i3_kv I3-KV-OK 13 i3_kv
run_hosted_only i3_cache2 I3-CACHE2-OK 12 i3_evict
run_hosted_only i3_torn I3-TORN-OK 13 i3_torn
run_hosted_only i3_syncfail I3-NOACK-OK 28 i3_sf
run_hosted_only i3_corrupt I3-CORRUPT-OK 13 i3_corrupt
run_hosted_only i3_text I3-TEXT-OK 12

# ---- 3. QEMU-only D13-A truthfulness on the read-only medium ----
run_qemu_only i3_prov I3-PROV-OK 11

# ---- 4. half-present pair adjudication (harness surgery, engine verdict) ----
rm_test_db i3_half
if run_hosted i3_api; then :; else bad "half setup run failed"; fi
cp build/t2/i3_api.db build/t2/i3_half.db 2>/dev/null
if run_hosted i3_half && check_marker "$WORK/i3_half_host.out" I3-HALF-OK 1; then
    ok "db-without-wal is Corrupt (no silent format)"
else
    bad "db-without-wal verdict: $(tail -2 "$WORK/i3_half_host.out" | tr '\n' ' ')"
fi
rm_test_db i3_half
printf 'x' > build/t2/i3_half.wal
if run_hosted i3_half && check_marker "$WORK/i3_half_host.out" I3-HALF-OK 1; then
    ok "wal-without-db is Corrupt (no silent format)"
else
    bad "wal-without-db verdict: $(tail -2 "$WORK/i3_half_host.out" | tr '\n' ' ')"
fi

# ---- 5. crash matrix: fresh processes, engine-side recovery ----
# Scenario expectations: A exit code, then the B readout (applied, count,
# seven kernel keys, integrity code). Unacked scenarios may incidentally
# survive (S2) or be absent (S3); none may corrupt.
crash_b_block() { # $1 = name; writes the B readout for assertions
    ./tools/ore.sh --run tests/t2/i3_crash_b.ore > "$WORK/crash_$1_b.out" 2>&1
}
run_crash() { # $1 = scenario, $2 = want exit, $3 = expected applied, $4..$10 = 7 finds, $11 = integ
    printf '%s' "$1" > build/t2/crash_scen
    rm_test_db crash
    ./tools/ore.sh --run tests/t2/i3_crash_a.ore > "$WORK/crash_a_$1.out" 2>&1
    local rc=$?
    if [ "$rc" != "$2" ]; then
        bad "crash $1: A exit=$rc want=$2 ($(tail -2 "$WORK/crash_a_$1.out" | tr '\n' ' '))"
        return
    fi
    crash_b_block "$1"
    local got
    got=$(tr '\n' ' ' < "$WORK/crash_$1_b.out" | tr -s ' ')
    local want="B-APPLIED $3 B-COUNT 1 B-FIND ${4} ${5} ${6} ${7} ${8} ${9} ${10} B-INTEG ${11} B-DONE "
    if [ "$got" = "$want" ]; then
        ok "crash $1: A exit=$rc, B adjudicated (applied=$3 integ=${11})"
    else
        bad "crash $1: B got [$got] want [$want]"
    fi
}
#        scen  Aex  app  k1   k2   k3   k4   k5   k6   k7  integ
run_crash 1    77   2    100  200  300  400  500  -1   -1   0
run_crash 2    77   2    100  200  300  400  500  600  -1   0
run_crash 3    77   0    -1   -1   -1   -1   -1   -1   -1   0
run_crash 4    77   2    100  200  300  400  500  -1   -1   0
run_crash 5    77   2    100  200  300  400  500  -1   -1   0
run_crash 6    77   0    100  200  300  400  500  -1   -1   0
# scenario 7 chains three processes: committed+checkpointed, then a second
# committed txn, then a crash during recovery's redo; B must recover it.
printf '7a' > build/t2/crash_scen
rm_test_db crash
./tools/ore.sh --run tests/t2/i3_crash_a.ore > "$WORK/crash_a_7a.out" 2>&1
printf '7b' > build/t2/crash_scen
./tools/ore.sh --run tests/t2/i3_crash_a.ore > "$WORK/crash_a_7b.out" 2>&1
printf '7c' > build/t2/crash_scen
./tools/ore.sh --run tests/t2/i3_crash_a.ore > "$WORK/crash_a_7c.out" 2>&1
rc7=$?
crash_b_block 7
got7=$(tr '\n' ' ' < "$WORK/crash_7_b.out" | tr -s ' ')
want7="B-APPLIED 2 B-COUNT 1 B-FIND 100 200 300 400 500 600 -1 B-INTEG 0 B-DONE "
if [ "$rc7" = "77" ] && [ "$got7" = "$want7" ]; then
    ok "crash 7: crash during recovery, second recovery complete"
else
    bad "crash 7: rc=$rc7 B [$got7] want [$want7]"
fi

# ---- 6. independent Python oracle over the persisted home bytes ----
# The engine's own verdicts are not trusted: this parser re-derives the
# header checksum, every page CRC, the btree walk (reachability, ordering,
# ownership) and the key/value map straight from build/t2/i3_kv.db.
python3 - "$WORK" <<'PY'
import struct, sys
WORK = sys.argv[1]
PATH = 'build/t2/i3_kv.db'
PAGE = 4096
FMAGIC = 0x4445524F
FMAGIC2 = 0x334B5349
NODEMAGIC = 0x45444F4E
MASK = (1 << 64) - 1

def fnv(buf):
    h = 1469598103934665603
    for b in buf:
        h = (h ^ b) * 1099511628211 & MASK
    return h

blob = open(PATH, 'rb').read()
assert len(blob) % PAGE == 0, ('size-not-page-aligned', len(blob))
pages = len(blob) // PAGE
hdr = blob[0:PAGE]
assert struct.unpack_from('<Q', hdr, 0)[0] == FMAGIC, 'magic-lo'
assert struct.unpack_from('<Q', hdr, 8)[0] == FMAGIC2, 'magic-hi'
assert struct.unpack_from('<Q', hdr, 16)[0] == 1, 'version'
assert struct.unpack_from('<Q', hdr, 24)[0] == PAGE, 'page-size'
assert (fnv(hdr[0:64]) & MASK) == struct.unpack_from('<Q', hdr, 64)[0], 'hdr-crc'
root = struct.unpack_from('<Q', hdr, 32)[0]
count = struct.unpack_from('<Q', hdr, 56)[0]
ckpt = struct.unpack_from('<Q', hdr, 48)[0]
assert 1 <= root <= count, ('root-bounds', root, count)
assert count == pages - 1, ('count-vs-file', count, pages)
wal = open('build/t2/i3_kv.wal', 'rb').read()
assert len(wal) == 0, ('checkpointed-wal-not-empty', len(wal))

def node(pid):
    pg = blob[pid * PAGE:(pid + 1) * PAGE]
    assert struct.unpack_from('<Q', pg, 0)[0] == NODEMAGIC, ('node-magic', pid)
    assert struct.unpack_from('<Q', pg, 8)[0] == pid, ('node-id', pid)
    n = struct.unpack_from('<Q', pg, 24)[0]
    leaf = struct.unpack_from('<Q', pg, 32)[0]
    assert 0 <= n <= 10, ('node-count', pid, n)
    assert leaf in (0, 1), ('node-leaf', pid, leaf)
    assert (fnv(pg[0:40] + pg[48:]) & MASK) == struct.unpack_from('<Q', pg, 40)[0], ('page-crc', pid)
    keys = [struct.unpack_from('<Q', pg, 48 + k * 8)[0] for k in range(n)]
    vals = [struct.unpack_from('<Q', pg, 136 + k * 8)[0] for k in range(n)]
    kids = [struct.unpack_from('<Q', pg, 224 + k * 8)[0] for k in range(n + 1)]
    signed = lambda v: v - (1 << 64) if v >= (1 << 63) else v
    keys = [signed(k) for k in keys]
    vals = [signed(v) for v in vals]
    assert keys == sorted(keys), ('key-order', pid, keys)
    assert len(set(keys)) == len(keys), ('key-dup', pid)
    return n, leaf, keys, vals, kids

seen = set()
kv = {}
stack = [(root, None, None)]
while stack:
    pid, lo, hi = stack.pop()
    assert 1 <= pid <= count, ('kid-bounds', pid)
    assert pid not in seen, ('dup-page', pid)
    seen.add(pid)
    n, leaf, keys, vals, kids = node(pid)
    for k in keys:
        assert (lo is None or k > lo) and (hi is None or k < hi), ('key-bounds', pid, k, lo, hi)
    for k, v in zip(keys, vals):
        kv[k] = v
    if leaf:
        assert all(c == 0 for c in kids), ('leaf-kids', pid)
    else:
        assert n > 0, ('internal-empty', pid)
        for i in range(n + 1):
            clo = lo if i == 0 else keys[i - 1]
            chi = hi if i == n else keys[i]
            stack.append((kids[i], clo, chi))
assert seen == set(range(1, count + 1)), ('orphan-pages', sorted(set(range(1, count + 1)) - seen))
want = {k: k * 100 for k in range(1, 41)}
want[7] = 7777
assert kv == want, ('kv-map', sorted(kv.items())[:5], len(kv))
print('[OK]   oracle: %d pages, header+page CRCs re-derived, tree ordered/owned, %d keys exact, wal retired' % (count, len(kv)))
PY
if [ "$?" -eq 0 ]; then
    ok "independent storage-format oracle"
else
    bad "independent storage-format oracle"
fi

# ---- 7. structural guards: durability claims route through the sync leaf ----
CODE=$(sed 's://.*::' stdlib/store.ore)
if printf '%s\n' "$CODE" | grep -q 'vfs_sync'; then
    ok "engine sync path names vfs_sync"
else
    bad "engine has no vfs_sync path (durability claim without the boundary)"
fi
# timing independence (N15): storage correctness never depends on the clock;
# crash injection is event/failpoint-based, never millisecond-based.
if printf '%s\n' "$CODE" | grep -qE 'clock_|deadline_|sleep\(|arch_read_timer'; then
    bad "engine names a time source (correctness must not depend on timing)"
else
    ok "engine is timing-independent (no clock/deadline/sleep/timer use)"
fi
# no assumed-full I/O: every engine transfer goes through a completion
# helper; a bare vfs_read/vfs_write outside them would assume a full
# transfer (the I1 partial-transfer contract makes that a lie).
if printf '%s\n' "$CODE" | grep -qE '[^_a-z](vfs_read|vfs_write)\('; then
    bad "engine calls a non-completing read/write leaf directly"
else
    ok "engine I/O goes through completion helpers (no assumed-full transfers)"
fi
if printf '%s\n' "$CODE" | grep -qE 'TdbVolatile'; then
    ok "engine has an explicit volatile outcome"
else
    bad "engine has no volatile outcome"
fi
# the volatile outcome is unreachable as an Ok: sto_commit_volatile returns
# StErr(TdbVolatile) on its success path only
if python3 - "$PWD" <<'PY'
import re, sys
src = open('stdlib/store.ore').read()
m = re.search(r'fn sto_commit_volatile\(.*?\n\}\n', src, re.S)
body = m.group(0)
assert 'sto_err(TdbVolatile)' in body, 'no volatile error'
assert not re.search(r'return sto_ok\(', body), 'volatile path can return Ok'
PY
then
    ok "volatile commit cannot return Ok (no fake ACK)"
else
    bad "volatile commit can return Ok"
fi
# binary-path representation guards (BLK-T2-01): the storage engine and the
# VFS payload layer must not reach for text semantics or the retired
# NUL-carrier leaves. Text combinators remain valid in text owners
# (textio.ore, front.ore, tools); this guard is precise to the binary path.
if python3 - "$PWD" <<'GUARDPY'
import re, sys
root = sys.argv[1]
def strip_comments(path):
    out = []
    for line in open(path):
        i = line.find('//')
        if i >= 0:
            line = line[:i]
        out.append(line)
    return '\n'.join(out)
store = strip_comments(root + '/stdlib/store.ore')
vfs = strip_comments(root + '/stdlib/vfs.ore')
pat = re.compile(r'(^|[^A-Za-z0-9_])(len|cat|code|slice)\s*\(')
for name, src in (('store.ore', store), ('vfs.ore', vfs)):
    bad = [m.group(2) for m in pat.finditer(src)]
    assert not bad, (name, 'text combinator in binary path', bad[:5])
    for leaf in ('buf_poke8', 'buf_ptr', 'arch_str_term', 'vfs_buf_alloc'):
        assert leaf not in src, (name, 'retired carrier leaf', leaf)
assert 'buf: str' not in vfs, 'str payload parameter in vfs.ore'
assert 'buf: Slice<u8>' in vfs, 'vfs.ore has no byte-range payload parameter'
assert 'Slice<u8>' in store, 'store.ore does not use byte ranges'
assert 'db.mem' in store, 'store.ore has no owning byte arena'
assert 'bytebuf_zeroed' in store, 'store.ore does not allocate owning bytes'
assert 'as u8' in store, 'store.ore does not store bytes via the byte abstraction'
if re.search(r'\b(img|buf|payload|fh|hs|payload): str', store):
    raise AssertionError('store.ore has a str payload parameter')
text = strip_comments(root + '/stdlib/textio.ore')
assert 'NotText' in text, 'text boundary does not reject non-text bytes'
print('binary-path representation guards ok')
GUARDPY
then
    ok "binary path: no text combinators / retired carriers (store+vfs)"
else
    bad "binary path reached for text semantics or a retired carrier"
fi

# the ram backend must have no vfs_* call: a RAM flush cannot touch the
# durability boundary at all
if python3 - "$PWD" <<'PY'
import re, sys
src = open('stdlib/store.ore').read()
m = re.search(r'fn sto_ram_\w+\(.*?\n\}\n', src, re.S)
# collect the ram function bodies
bodies = []
for mm in re.finditer(r'fn (sto_ram_\w+)\(.*?\n\}\n', src, re.S):
    bodies.append((mm.group(1), mm.group(0)))
assert bodies, 'no ram functions found'
for name, body in bodies:
    assert 'vfs_sync' not in body, ('ram sync leaf', name)
    assert 'vfs_create' not in body, ('ram create leaf', name)
print('ram functions checked:', len(bodies))
PY
then
    ok "ram backend has no durability-leaf path"
else
    bad "ram backend reaches a durability leaf"
fi

if [ "$FAIL" -eq 0 ]; then STATUS=PASS; else STATUS=FAIL; fi
{
    echo "gate=t2-i3"
    echo "status=$STATUS"
    echo "head=$HEAD"
    echo "pass=$PASS"
    echo "fail=$FAIL"
} > "$WORK/receipt.txt"
[ "$FAIL" -eq 0 ]
