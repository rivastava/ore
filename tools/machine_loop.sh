#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# machine_loop.sh — THE THIRD SELF-HOSTING / MACHINE-CONSTRUCTION LOOP (M7.4).
#
# Proof:
#     DECLARED MACHINE D (machine/machine.conf)
#       -> seed/obecir (committed seed compiler)
#       -> C1: the rebuilt ORE compiler (obec-ir.ore, reg backend)
#       -> M1: complete machine image constructed from D via build_machine.sh
#       -> boot M1 under QEMU
#       -> compiler inside M1 reads its declared sources from the ramdisk and
#          recompiles itself -> guest.s
#       -> guest.s must equal the seed's own output byte-for-byte
#       -> M2: the same declared machine reconstructed with the IN-MACHINE
#          rebuild (guest.s) as the compiler task
#       -> construction provenance agrees (deterministic manifest)
#       -> M1 == M2 for all machine artifacts
#       -> M2 boots and reproduces
#
# A deterministic-construction gate runs first (M7.7): two independent
# constructions of the SAME declared machine must produce byte-identical
# images, so a false positive image-equality cannot be hidden by a flaky
# capture path — byte identity holds before any boots happen.
#
# Usage: tools/machine_loop.sh <workdir>
#   workdir defaults to build/machine-loop (must be an empty/new path).
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${ORE_MACHINE_CONF:-machine/machine.conf}"
WORK="${1:-build/machine-loop}"
# Each boot is a direct child. Other proof runs may own other emulators.
QPID=
stop_machine_guest() {
    if [ -n "$QPID" ]; then
        kill "$QPID" 2>/dev/null || :
        wait "$QPID" 2>/dev/null || :
        QPID=
    fi
}
trap stop_machine_guest EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir -p "$WORK"

# Checkpoint discipline (tools/checkpoint.sh): completed stages sealed with
# exact-HEAD receipts are reused; anything else reruns. An externally killed
# run resumes here without losing proven stages.
CKPT_SCRIPTS="tools/machine_loop.sh tools/build_machine.sh tools/checkpoint.sh"
# shellcheck disable=SC1091
source "$(dirname "$0")/checkpoint.sh"
ckpt_begin || exit 1

# ---- reference (seed output for the same self-compile) ----
if ckpt_valid ML0-reference; then
    echo "ML0 reference: CACHED (byte-identical seed output)"
else
    rm -f "$WORK/ref.s"
    # T2.3: ORE_REF_TIER forwards e.g. --opt-tier=t2 for the T2 reference;
    # empty by default (canonical behavior).
    # shellcheck disable=SC2086
    ./tools/ore.sh ${ORE_REF_TIER:-} stdlib/obec-ir.ore "$WORK/ref.s" 2>/dev/null \
        || { echo "LOOP-FAIL: reference compile failed" >&2; exit 1; }
    ckpt_ok ML0-reference ref.s \
        || { echo "LOOP-FAIL: cannot seal ML0" >&2; exit 1; }
fi

# ---- M7.7: determinism gate — two independent identical constructions ----
echo "=== deterministic-construction gate (M7.7) ==="
if ckpt_valid ML1-determinism-a; then
    echo "ML1 determinism run 1: CACHED"
else
rm -rf "$WORK/det1"
tools/build_machine.sh "$WORK/det1" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: determinism run 1" >&2; exit 1; }
ckpt_ok ML1-determinism-a det1/final.bin det1/task.bin det1/kern.bin det1/construction.manifest \
    || { echo "LOOP-FAIL: cannot seal ML1" >&2; exit 1; }
fi
if ckpt_valid ML2-determinism-b; then
    echo "ML2 determinism run 2: CACHED"
else
rm -rf "$WORK/det2"
tools/build_machine.sh "$WORK/det2" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: determinism run 2" >&2; exit 1; }
ckpt_ok ML2-determinism-b det2/final.bin det2/task.bin det2/kern.bin det2/construction.manifest \
    || { echo "LOOP-FAIL: cannot seal ML2" >&2; exit 1; }
fi
# The det1==det2 comparison is cheap (instant cmps) and always re-runs: a
# cached build never implies a skipped comparison.
if cmp -s "$WORK/det1/final.bin" "$WORK/det2/final.bin" \
   && cmp -s "$WORK/det1/task.bin" "$WORK/det2/task.bin" \
   && cmp -s "$WORK/det1/kern.bin" "$WORK/det2/kern.bin" \
   && cmp -s "$WORK/det1/construction.manifest" "$WORK/det2/construction.manifest"; then
    echo "DETERMINISM-OK: two independent constructions of D are byte-identical"
else
    echo "LOOP-FAIL: nondeterministic construction" >&2
    exit 1
fi
# semantic fixed point — graph hash and plan hash must be identical
if ! cmp -s <(grep "^contract.graph.hash" "$WORK/det1/construction.manifest") <(grep "^contract.graph.hash" "$WORK/det2/construction.manifest"); then
    echo "LOOP-FAIL: graph hash differs between deterministic runs" >&2
    exit 1
fi
if ! cmp -s <(grep "^plan.hash" "$WORK/det1/construction.manifest") <(grep "^plan.hash" "$WORK/det2/construction.manifest"); then
    echo "LOOP-FAIL: plan hash differs between deterministic runs" >&2
    exit 1
fi
echo "SEMANTIC-DETERMINISM-OK: graph hash and plan hash identical across deterministic runs"

# ---- M1: construct the declared machine with compiler task from the seed ----
echo "=== M1 construction ==="
if ckpt_valid ML3-m1-build; then
    echo "ML3 M1 construction: CACHED"
else
rm -rf "$WORK/M1"
tools/build_machine.sh "$WORK/M1" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: M1 construction" >&2; exit 1; }
ckpt_ok ML3-m1-build M1/final.bin M1/task.bin M1/kern.bin M1/construction.manifest M1/compiler.s \
    || { echo "LOOP-FAIL: cannot seal ML3" >&2; exit 1; }
fi

# ---- boot M1; capture the in-machine self-recompile ----
echo "=== M1 boot (in-machine rebuild) ==="
REF_SIZE=$(wc -c < "$WORK/ref.s" | tr -d ' ')
if ckpt_valid ML4-m1-boot; then
    echo "ML4 M1 boot + reproduce: CACHED"
else
rm -f "$WORK/m1.log" "$WORK/guest.s"
$(sed -n 's/^qemu_cmd=//p' "$WORK/M1/kern.bin.layout") \
    "$WORK/M1/final.bin" -nographic > "$WORK/m1.log" 2>&1 &
QPID=$!
# FZ-BOOT-002: poll for quiescence. The in-machine compile BUFFERS its whole
# output and prints it in one burst at the end (it is a single `print(asm)`
# in the compiler driver), so the log stays tiny until the compile is done.
# The reference size is known before boot; wait for that complete payload size
# instead of treating a long mid-burst pause as quiescence. The later byte
# comparison remains authoritative, so extra or altered output cannot pass.
# Worst-case bound 2400x2s = 4800s; the loop has no shorter quiescence exit:
# measured clean completion for
# the ORE-native runtime self-recompile is ~484s under TCG (2026-08 I1
# machine) at M13, and S0 verifier adds ~80% overhead (490008 vs 466504 seed,
# ~1385k vs 389k truncated at 600/30, 542k at 900/45, 714k at 1200/60, 1.1M at
# 1800/90), and the burst itself stalls >90s mid-dump with S0 (vs 8s at M13),
# so both the old 300s bound and the old 8s stability window truncated the
# capture. S0 requires the full reference-size bound.
# S3 recalibration (measured 2026-09-03): the 484s number above is the small
# runtime-only recompile. The FULL compiler self-compile needs far longer in
# guest: phases through opt ~30min, emit functions + pairwise output joins
# several hours (observed mid-join-pass-2 at 3.5h with progress markers still
# advancing). Bound 10800x2s = 6h; the REF_SIZE byte comparison below remains
# the authoritative gate, so a larger bound cannot mask a difference.
# recalibration (measured 2026-10-06): the enlarged T1 tree (target
# descriptions, span spine, assembler families, diagnostic passes) burned a
# full 6h bound at ~98% CPU with zero fault markers and no completion burst
# (single-print design: silence until done). Same program + same input is
# deterministic and terminates hosted, so the guest terminates; it only
# needs longer. Bound 21600x2s = 12h; REF_SIZE compare unchanged.
# T2.3: ORE_BOOT_BOUND overrides the poll count for the slower T2 guest
# compile; default 21600 (canonical behavior).
BEST=0
for i in $(seq 1 "${ORE_BOOT_BOUND:-21600}"); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ "$((i % 1800))" = "0" ]; then echo "ML4 poll: $((i * 2))s elapsed, log $(wc -c < "$WORK/m1.log" 2>/dev/null || echo 0) bytes" >&2; fi
    SZ=$(wc -c < "$WORK/m1.log" 2>/dev/null || echo 0)
    if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
    if [ "$SZ" -ge "$REF_SIZE" ]; then
        # Artifact complete; the census marker follows on the same stream.
        # Give it a short bounded drain window (150x2s = 5min) so an early
        # kill cannot produce a census-less pass.
        for j in $(seq 1 150); do
            sleep 2
            grep -q "^HEAP-CENSUS " "$WORK/m1.log" 2>/dev/null && break
        done
        break
    fi
done
stop_machine_guest
# Raw transcript classification: fail on unexpected faults, allow only expected demo guard
if grep -q "ISOL-KILL" "$WORK/m1.log"; then echo "LOOP-FAIL: unexpected ISOL-KILL in M1 transcript" >&2; grep "ISOL-KILL" "$WORK/m1.log" >&2; exit 1; fi
if grep -q "KERNEL-FAULT" "$WORK/m1.log"; then echo "LOOP-FAIL: unexpected KERNEL-FAULT in M1" >&2; grep "KERNEL-FAULT" "$WORK/m1.log" >&2; exit 1; fi
if grep -q "TRAP-" "$WORK/m1.log"; then echo "LOOP-FAIL: unexpected TRAP in M1" >&2; grep "TRAP-" "$WORK/m1.log" >&2; exit 1; fi
if grep -q "panic" "$WORK/m1.log"; then echo "LOOP-FAIL: unexpected panic in M1" >&2; grep -i "panic" "$WORK/m1.log" >&2; exit 1; fi
# STACK-KILL: only the contained demo task_b guard (cur=1) is expected; any other STACK-KILL is unexpected and must FAIL
if grep -q "STACK-KILL" "$WORK/m1.log"; then
    if grep "STACK-KILL" "$WORK/m1.log" | grep -vq "STACK-KILL cur=1"; then echo "LOOP-FAIL: unexpected STACK-KILL (not demo guard) in M1" >&2; grep "STACK-KILL" "$WORK/m1.log" >&2; exit 1; fi
    echo "MACHINE-LOOP-NOTE: filtered expected STACK-KILL cur=1 demo guard (not BLOCKER)" >&2
fi
# Extract deterministic compiler payload after classification.
# capacity repair: the guest prints one HEAP-CENSUS marker line after
# the artifact (under --heap-census from machine.conf task.argv). The marker
# is stripped before byte comparison so the artifact prefix is compared
# exactly; the census line is checked against the frozen 80% headroom
# criterion below. A missing census line is a gate failure (no silent
# artifact-only pass).
sed '/qemu-system-aarch64: terminating/d; /STACK-KILL cur=1/d' "$WORK/m1.log" > "$WORK/m1stripped.log"
grep "^HEAP-CENSUS " "$WORK/m1stripped.log" > "$WORK/m1census.txt" || { echo "LOOP-FAIL: missing HEAP-CENSUS in M1 transcript" >&2; exit 1; }
if [ "$(wc -l < "$WORK/m1census.txt" | tr -d ' ')" != "1" ]; then echo "LOOP-FAIL: expected exactly one HEAP-CENSUS line in M1" >&2; exit 1; fi
grep -v "^HEAP-CENSUS " "$WORK/m1stripped.log" > "$WORK/guest.s"
GSZ=$(wc -c < "$WORK/guest.s" | tr -d ' ')
if [ "$GSZ" -lt 1000 ]; then
    echo "LOOP-FAIL: M1 capture too small ($GSZ bytes)" >&2
    head -c 400 "$WORK/m1.log"; exit 1
fi
if cmp -s "$WORK/guest.s" "$WORK/ref.s"; then
    echo "M1-PROVENANCE: in-machine rebuild == seed output (byte-identical, $GSZ bytes)"
else
    echo "LOOP-FAIL: M1 in-machine output differs from the seed reference" >&2
    exit 1
fi
# 80% headroom criterion (frozen): successful in-guest self-compilation
# must use no more than 80% of the declared usable compiler heap. Usable =
# heap_end - heap_base from the declared machine conf; peak from the guest
# allocator's own census (not host RSS). Integer math only.
M1CENSUS=$(cat "$WORK/m1census.txt")
M1PEAK=$(echo "$M1CENSUS" | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')
M1NFAIL=$(echo "$M1CENSUS" | sed -n 's/.*nfail=\([0-9-]*\).*/\1/p')
M1CURSOR=$(echo "$M1CENSUS" | sed -n 's/.*cursor=\([0-9-]*\).*/\1/p')
M1BASE=$(echo "$M1CENSUS" | sed -n 's/.*base=\([0-9-]*\).*/\1/p')
M1END=$(echo "$M1CENSUS" | sed -n 's/.*end=\([0-9-]*\).*/\1/p')
M1USABLE=$(python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('$CONF') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))")
if [ -z "$M1PEAK" ] || [ -z "$M1NFAIL" ]; then echo "LOOP-FAIL: unparseable HEAP-CENSUS in M1" >&2; exit 1; fi
if [ "$M1NFAIL" != "0" ]; then echo "LOOP-FAIL: M1 allocator failures nfail=$M1NFAIL" >&2; exit 1; fi
if grep -q "^OOM" "$WORK/m1.log"; then echo "LOOP-FAIL: OOM in M1 transcript" >&2; exit 1; fi
if [ "$M1PEAK" -gt $((M1USABLE * 4 / 5)) ]; then echo "LOOP-FAIL: M1 peak $M1PEAK exceeds 80% of usable $M1USABLE" >&2; exit 1; fi
M1HEADROOM=$((M1USABLE - M1PEAK))
M1UTIL=$((M1PEAK * 100 / M1USABLE))
echo "M1-HEAP-CENSUS: usable=$M1USABLE peak=$M1PEAK headroom=$M1HEADROOM utilization=${M1UTIL}% nfail=$M1NFAIL cursor=$M1CURSOR"
echo "$M1CENSUS" | grep -q " live=" || { echo "LOOP-FAIL: census missing live" >&2; exit 1; }
ckpt_ok ML4-m1-boot m1.log guest.s m1census.txt \
    || { echo "LOOP-FAIL: cannot seal ML4" >&2; exit 1; }
fi

# ---- M2: reconstruct the declared machine with the in-machine rebuild ----
echo "=== M2 construction (in-machine rebuild as the compiler task) ==="
if ckpt_valid ML5-m2-build; then
    echo "ML5 M2 construction: CACHED"
else
rm -rf "$WORK/M2"
tools/build_machine.sh "$WORK/M2" --compiler-s "$WORK/guest.s" >/dev/null 2>&1 \
    || { echo "LOOP-FAIL: M2 construction" >&2; exit 1; }
ckpt_ok ML5-m2-build M2/final.bin M2/task.bin M2/kern.bin M2/construction.manifest \
    || { echo "LOOP-FAIL: cannot seal ML5" >&2; exit 1; }
fi

# ---- M1 == M2 (all machine artifacts) ----
if cmp -s "$WORK/M1/final.bin" "$WORK/M2/final.bin" \
   && cmp -s "$WORK/M1/task.bin" "$WORK/M2/task.bin" \
   && cmp -s "$WORK/M1/kern.bin" "$WORK/M2/kern.bin"; then
    echo "M1==M2: machine reconstructed from the in-machine rebuild byte-identically"
else
    echo "LOOP-FAIL: M1 != M2" >&2; exit 1
fi
if cmp -s "$WORK/M1/construction.manifest" "$WORK/M2/construction.manifest"; then
    echo "M1==M2: construction manifest (provenance) identical"
else
    echo "LOOP-FAIL: provenance differs between M1 and M2" >&2; exit 1
fi
# Graph meaning -> verified realization chain
if ! cmp -s <(grep "^contract.graph.hash" "$WORK/M1/construction.manifest") <(grep "^contract.graph.hash" "$WORK/M2/construction.manifest"); then
    echo "LOOP-FAIL: M1/M2 graph hash differs (semantic drift)" >&2
    exit 1
fi
if ! cmp -s <(grep "^plan.hash" "$WORK/M1/construction.manifest") <(grep "^plan.hash" "$WORK/M2/construction.manifest"); then
    echo "LOOP-FAIL: M1/M2 plan hash differs (realization drift)" >&2
    exit 1
fi
echo "M12.5-SEMANTIC-FIXED-POINT-OK: graph hash and plan hash identical M1==M2"
ckpt_ok ML6-m1-m2-equal M1/final.bin M1/task.bin M1/kern.bin M1/construction.manifest M2/final.bin M2/task.bin M2/kern.bin M2/construction.manifest \
    || { echo "LOOP-FAIL: cannot seal ML6" >&2; exit 1; }

# The M2 task image is built from guest.s (the in-machine rebuild). Because
# the in-machine rebuild must equal the seed output byte-for-byte, M2's
# artifacts should equal M1's; if the capture were ever truncated or filtered
# to mask a difference, guest.s would not be byte-identical to ref.s and this
# comparison would already have failed above. The manifest records both the
# seed-derived and the in-machine compiler assembly hashes, so M1 == M2 is
# an artifact-level fixed point, not a length or prefix match.

# ---- boot M2; verify it reproduces too ----
echo "=== M2 boot ==="
if ckpt_valid ML7-m2-boot; then
    echo "ML7 M2 boot + reproduce: CACHED"
else
rm -f "$WORK/m2.log" "$WORK/m2guest.s"
$(sed -n 's/^qemu_cmd=//p' "$WORK/M2/kern.bin.layout") \
    "$WORK/M2/final.bin" -nographic > "$WORK/m2.log" 2>&1 &
QPID=$!
# same reference-size wait bound as the M1 phase (see FZ-BOOT-002 above:
# 12h maximum after recalibration; the size target avoids a false
# mid-burst quiescence).
BEST=0
for i in $(seq 1 "${ORE_BOOT_BOUND:-21600}"); do
    sleep 2
    if ! kill -0 "$QPID" 2>/dev/null; then break; fi
    if [ "$((i % 1800))" = "0" ]; then echo "ML7 poll: $((i * 2))s elapsed, log $(wc -c < "$WORK/m2.log" 2>/dev/null || echo 0) bytes" >&2; fi
    SZ=$(wc -c < "$WORK/m2.log" 2>/dev/null || echo 0)
    if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
    if [ "$SZ" -ge "$REF_SIZE" ]; then
        for j in $(seq 1 150); do
            sleep 2
            grep -q "^HEAP-CENSUS " "$WORK/m2.log" 2>/dev/null && break
        done
        break
    fi
done
stop_machine_guest
if grep -q "ISOL-KILL" "$WORK/m2.log"; then echo "LOOP-FAIL: unexpected ISOL-KILL in M2 transcript" >&2; grep "ISOL-KILL" "$WORK/m2.log" >&2; exit 1; fi
if grep -q "KERNEL-FAULT" "$WORK/m2.log"; then echo "LOOP-FAIL: unexpected KERNEL-FAULT in M2" >&2; grep "KERNEL-FAULT" "$WORK/m2.log" >&2; exit 1; fi
if grep -q "TRAP-" "$WORK/m2.log"; then echo "LOOP-FAIL: unexpected TRAP in M2" >&2; grep "TRAP-" "$WORK/m2.log" >&2; exit 1; fi
if grep -q "panic" "$WORK/m2.log"; then echo "LOOP-FAIL: unexpected panic in M2" >&2; grep -i "panic" "$WORK/m2.log" >&2; exit 1; fi
if grep -q "STACK-KILL" "$WORK/m2.log"; then
    if grep "STACK-KILL" "$WORK/m2.log" | grep -vq "STACK-KILL cur=1"; then echo "LOOP-FAIL: unexpected STACK-KILL (not demo guard) in M2" >&2; grep "STACK-KILL" "$WORK/m2.log" >&2; exit 1; fi
    echo "MACHINE-LOOP-NOTE: filtered expected STACK-KILL cur=1 in M2 (not BLOCKER)" >&2
fi
sed '/qemu-system-aarch64: terminating/d; /STACK-KILL cur=1/d' "$WORK/m2.log" > "$WORK/m2stripped.log"
grep "^HEAP-CENSUS " "$WORK/m2stripped.log" > "$WORK/m2census.txt" || { echo "LOOP-FAIL: missing HEAP-CENSUS in M2 transcript" >&2; exit 1; }
if [ "$(wc -l < "$WORK/m2census.txt" | tr -d ' ')" != "1" ]; then echo "LOOP-FAIL: expected exactly one HEAP-CENSUS line in M2" >&2; exit 1; fi
grep -v "^HEAP-CENSUS " "$WORK/m2stripped.log" > "$WORK/m2guest.s"
if cmp -s "$WORK/m2guest.s" "$WORK/ref.s"; then
    echo "M2-BOOT-PROVENANCE: M2 boots and reproduces the seed output"
else
    echo "LOOP-FAIL: M2 did not reproduce" >&2
    echo "M2 DEBUG: m2guest $(wc -c < "$WORK/m2guest.s" | tr -d ' ') vs ref $(wc -c < "$WORK/ref.s" | tr -d ' ')" >&2
    diff "$WORK/ref.s" "$WORK/m2guest.s" | head -100 >&2
    exit 1
fi
M2CENSUS=$(cat "$WORK/m2census.txt")
M2PEAK=$(echo "$M2CENSUS" | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')
M2NFAIL=$(echo "$M2CENSUS" | sed -n 's/.*nfail=\([0-9-]*\).*/\1/p')
M2USABLE=$(python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('$CONF') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))")
if [ -z "$M2PEAK" ] || [ -z "$M2NFAIL" ]; then echo "LOOP-FAIL: unparseable HEAP-CENSUS in M2" >&2; exit 1; fi
if [ "$M2NFAIL" != "0" ]; then echo "LOOP-FAIL: M2 allocator failures nfail=$M2NFAIL" >&2; exit 1; fi
if grep -q "^OOM" "$WORK/m2.log"; then echo "LOOP-FAIL: OOM in M2 transcript" >&2; exit 1; fi
if [ "$M2PEAK" -gt $((M2USABLE * 4 / 5)) ]; then echo "LOOP-FAIL: M2 peak $M2PEAK exceeds 80% of usable $M2USABLE" >&2; exit 1; fi
M2HEADROOM=$((M2USABLE - M2PEAK))
M2UTIL=$((M2PEAK * 100 / M2USABLE))
echo "M2-HEAP-CENSUS: usable=$M2USABLE peak=$M2PEAK headroom=$M2HEADROOM utilization=${M2UTIL}% nfail=$M2NFAIL"
ckpt_ok ML7-m2-boot m2.log m2guest.s m2census.txt \
    || { echo "LOOP-FAIL: cannot seal ML7" >&2; exit 1; }
fi

# ---- final evidence record ----
# Census variables are set by live ML4/ML7 phases above; when those stages are
# checkpoint-resumed as CACHED, derive the same numbers from the sealed census
# files + declared conf instead (identical values, no silent default).
if [ -z "${M1USABLE:-}" ]; then
    M1CENSUS_FB=$(cat "$WORK/m1census.txt")
    M1PEAK=${M1PEAK:-$(echo "$M1CENSUS_FB" | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')}
    M1USABLE=$(python3 -c "c={}; [c.update({l.split('=')[0].strip():l.split('=')[1].split('#')[0].strip()}) for l in open('$CONF') if '=' in l and not l.strip().startswith('#')]; print(int(c['memory.heap_end'],16)-int(c['memory.heap_base'],16))")
    M1HEADROOM=$((M1USABLE - M1PEAK))
    M1UTIL=$((M1PEAK * 100 / M1USABLE))
fi
if [ -z "${M2PEAK:-}" ]; then
    M2CENSUS_FB=$(cat "$WORK/m2census.txt")
    M2PEAK=${M2PEAK:-$(echo "$M2CENSUS_FB" | sed -n 's/.*peak=\([0-9-]*\).*/\1/p')}
fi
{
    echo "THIRD SELF-HOSTING / MACHINE-CONSTRUCTION LOOP"
    echo "status = COMPLETE"
    echo "machine.description = $(shasum -a 256 "$CONF" | awk '{print $1}')"
    echo "compiler.source = stdlib/obec-ir.ore ($(shasum -a 256 stdlib/obec-ir.ore | awk '{print $1}'))"
    echo "seed = seed/obecir ($(shasum -a 256 seed/obecir | awk '{print $1}'))"
    echo "compiler.assembly(M1) = $(shasum -a 256 "$WORK/M1/compiler.s" | awk '{print $1}')"
    echo "compiler.assembly(M2, in-machine) = $(shasum -a 256 "$WORK/guest.s" | awk '{print $1}')"
    echo "M1.final.bin = $(shasum -a 256 "$WORK/M1/final.bin" | awk '{print $1}')"
    echo "M2.final.bin = $(shasum -a 256 "$WORK/M2/final.bin" | awk '{print $1}')"
    echo "M1 == M2 (final/task/kern/manifest) = YES"
    echo "M1.boot = PASS"
    echo "M2.boot = PASS"
    echo "in-machine rebuild == seed output = YES"
    echo "M1.heap.census = $(cat "$WORK/m1census.txt")"
    echo "M2.heap.census = $(cat "$WORK/m2census.txt")"
    echo "heap.usable = $M1USABLE"
    echo "M1.heap.peak = $M1PEAK"
    echo "M1.heap.headroom = $M1HEADROOM"
    echo "M1.heap.utilization = ${M1UTIL}%"
} > "$WORK/evidence.txt"
cat "$WORK/evidence.txt"
ckpt_ok ML8-complete evidence.txt \
    || { echo "LOOP-FAIL: cannot seal ML8" >&2; exit 1; }
echo "===== THIRD LOOP COMPLETE: workdir=$WORK ====="
