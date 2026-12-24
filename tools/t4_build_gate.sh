#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t4_build_gate.sh — cumulative canonical-construction gate.
#
# Grows per subtranche; frozen membership is recorded here, not in t4_gate.sh
# (that orchestrator owns S4 async/channel/executor proofs y1+y2+y3 only and
# is NEVER extended with S5 developer-surface checks).
#
# Section A (T4.3a1/a2): cache provenance + artifact integrity — every cached
# construction binary is keyed by tools/ore_cache_key.sh over live behavior
# inputs (stdlib closure, key mechanism, builder, shims/conf/seed-file,
# live seed, ambient toolchain versions), installed atomically
# binary-before-provenance, and verified by content on every hit. Proves:
# convergence, recorded-vs-live custody, determinism, missing-input
# loudness, no SHA256SUMS custody authority, stale-reuse rejection via a
# macho.ore mutation ablation with byte-identical restore, tamper rejection
# with verified reconstruction, and the seed byte-identical fixed point.
# Section B (T4.3a2): sovereign hosted construction + bootstrap closure.
# Proves: cold-cache sovereign reconstruction with host assembly denied for
# ORE-generated code; ORE-owner-disabled fails loudly with no fallback;
# missing encoder family fails with the exact diagnostic; seed-change
# transitions publish only post-build provenance; compiler/assembler
# reconstruction reaches a deterministic fixed point (modulo host-container
# UUID nondeterminism, which is explained, not ignored).
# Section C (T4.3a3): link-boundary enforcement (ore_link verification
# load-bearing with exact diagnostics, frozen flag shape single-owner,
# valid sets link; tiny host-as fixtures only, no ORE assembler needed).
# Section D (DEV-01): runtime resource budgets — ore_limit.py kills
# stub hogs loudly (D0/D1), passes clean exits through (D2), budgets pinned
# (D3); stub-only, no ORE assembler needed.
#
# Usage: tools/t4_build_gate.sh
# Exit 0 iff ALL checks pass. No retries. Ablations restore byte-identically.
# The B-section rebuilds the assembler several times; this is the load-bearing
# bootstrap-closure proof, not repetition.
set -u
cd "$(dirname "$0")/.." || exit 1

PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-BUILD-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-BUILD-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-t4build.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

KEYHELPER=./tools/ore_cache_key.sh

# ---- A0. convergence + custody: every builder converges to the LIVE key ----
# Run each builder twice; the RECORDED key must equal a FRESH live helper
# computation (not merely the previous key — a constant-but-wrong key would
# pass stability yet reuse stale binaries indefinitely), and the recorded
# binary hash must match the installed artifact. A first run after a
# KEY-scheme change rebuilds once (one-time migration); the second is a hit.
# The per-builder helper invocations below MUST mirror the builders'
# KEY lines exactly; if they drift, the recorded-vs-live comparison fails
# loudly (fail-safe, never silent).
sdk_setup() {
    SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || return 1
    ASV=$(as -v -o /dev/null </dev/null 2>&1 | head -1) || return 1
    LDV=$(ld -v 2>&1 | head -1) || return 1
    [ -n "$SDKV" ] && [ -n "$ASV" ] && [ -n "$LDV" ] || return 1
    KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
}
live_key() { # $1 = builder tag; prints the live key
    case "$1" in
        assembler) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_assembler.sh seed/oreasm seed/oreasm.receipt tools/check_boot_anchors.sh tools/check_assembler_seed.sh tools/ore_assemble_with.sh tools/macho_pack.py tools/free_raw_host.s tools/vfs_host.s;;
        driver) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_machine_driver.sh machine/authority.seed tools/free_raw_host.s tools/vfs_host.s;;
        image) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_image.sh tools/free_raw_host.s tools/vfs_host.s;;
        ramdisk) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_ramdisk.sh tools/free_raw_host.s tools/vfs_host.s;;
        orear) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_ore_ar.sh tools/free_raw_host.s tools/vfs_host.s;;
        taskrt) ORE_CACHE_EXTRA="$KEYEXTRA" $KEYHELPER tools/make_task_runtime.sh stdlib/arch_aarch64.s machine/machine-demo.conf machine/authority.seed;;
        *) return 1;;
    esac
}
check_builder() { # $1 = tag, $2 = script, $3 = keyfile, $4 = artifact, rest = builder args
    local tag="$1" script="$2" keyfile="$3" artifact="$4"; shift 4
    local live rec1
    if ! ./"$script" "$@" > "$SCRATCH/$(basename "$script").out" 2> "$SCRATCH/$(basename "$script").err"; then
        fail "converge-$tag-build"; head -3 "$SCRATCH/$(basename "$script").err"; return
    fi
    live=$(live_key "$tag") || { fail "converge-$tag-livekey"; return; }
    rec1=$(sed -n '1p' "$keyfile" 2>/dev/null || true)
    if [ -z "$live" ]; then
        fail "converge-$tag-livekey-empty"; return
    fi
    if [ "$rec1" != "$live" ]; then
        fail "converge-$tag-recorded-vs-live (builder/gate extras disagree?)"; return
    fi
    if ! ./tools/ore_cache_key.sh --check "$keyfile" "$artifact" "$live" >/dev/null 2>&1; then
        fail "converge-$tag-artifact-integrity"; return
    fi
    if ! ./"$script" "$@" > /dev/null 2>&1; then
        fail "converge-$tag-rebuild"; return
    fi
    if [ "$(sed -n '1p' "$keyfile" 2>/dev/null || true)" != "$live" ]; then
        fail "converge-$tag-unstable"; return
    fi
    pass "converge-$tag"
}
if ! sdk_setup; then
    fail "toolchain-versions-unavailable"; echo "T4-BUILD: PASS=$PASS FAIL=$FAIL"; exit 1
fi
check_builder assembler tools/make_assembler.sh build/machine_ore_asm.key build/machine_ore_asm
check_builder driver tools/make_machine_driver.sh build/machine_ore.key build/machine_ore
check_builder image tools/make_image.sh build/machine_ore_image.key build/machine_ore_image
check_builder ramdisk tools/make_ramdisk.sh build/machine_ore_ramdisk.key build/machine_ore_ramdisk
check_builder orear tools/make_ore_ar.sh build/machine_ore_ar.key build/machine_ore_ar
check_builder taskrt tools/make_task_runtime.sh build/task_rt.key build/task_rt.s

# ---- A1. helper determinism: same inputs, same key ----
K1=$(ORE_CACHE_EXTRA="test" $KEYHELPER tools/make_assembler.sh tools/free_raw_host.s tools/vfs_host.s) || { fail "helper-runs"; K1=""; }
K2=$(ORE_CACHE_EXTRA="test" $KEYHELPER tools/make_assembler.sh tools/free_raw_host.s tools/vfs_host.s) || { fail "helper-runs2"; K2=""; }
if [ -n "${K1:-}" ] && [ "$K1" = "$K2" ]; then pass "helper-deterministic"; else fail "helper-nondeterministic"; fi

# ---- A1b. helper self-versioning: its own bytes are keyed ----
if ORE_CACHE_EXTRA="test" $KEYHELPER tools/ore_cache_key.sh 2>/dev/null | grep -q .; then
    pass "helper-self-hashed"
else
    fail "helper-self-hash"
fi

# ---- A2. missing input fails loudly and names the file ----
if ORE_CACHE_EXTRA="test" $KEYHELPER tools/make_assembler.sh /tmp/t4build-definitely-missing-$$.x > /dev/null 2> "$SCRATCH/missing.err"; then
    fail "helper-missing-accepted"
else
    if grep -q "missing input: /tmp/t4build-definitely-missing-$$.x" "$SCRATCH/missing.err" || grep -q "missing/unreadable input: /tmp/t4build-definitely-missing-$$.x" "$SCRATCH/missing.err"; then
        pass "helper-missing-loud"
    else
        fail "helper-missing-reason"; head -2 "$SCRATCH/missing.err"
    fi
fi

# ---- A2b. empty toolchain extra is refused (ambient inputs never silent) ----
if ORE_CACHE_EXTRA="" $KEYHELPER tools/make_assembler.sh tools/free_raw_host.s tools/vfs_host.s >/dev/null 2>&1; then
    fail "helper-empty-extra-accepted"
else
    pass "helper-empty-extra-loud"
fi

# ---- A3. no custody authority: no make_* cache computes from SHA256SUMS ----
# (Comments may name the custody file to document its demotion; what is
# forbidden is READING it into a key: the old `cat ... seed/SHA256SUMS` form.)
if grep -l "cat .*SHA256SUMS" tools/make_assembler.sh tools/make_machine_driver.sh tools/make_image.sh \
        tools/make_ramdisk.sh tools/make_ore_ar.sh tools/make_task_runtime.sh tools/ore_cache_key.sh \
        > "$SCRATCH/custody.txt" 2>/dev/null; then
    fail "custody-authority-still-read"; cat "$SCRATCH/custody.txt"
else
    pass "no-custody-authority"
fi

# ---- A4. stale-reuse rejection: mutate the Mach-O writer, cache must MISS ----
# Expected: key file changes (rebuild, exit 0); rebuilt binary still assembles.
# Restore: sources byte-identical, key converges back to the pre-ablation value.
SHA0=$(shasum -a 256 stdlib/macho.ore | awk '{print $1}')
SEED0=$(shasum -a 256 seed/obecir | awk '{print $1}')
SRCFP0=$(shasum -a 256 seed/.srcfp | awk '{print $1}')
KEY0=$(sed -n '1p' build/machine_ore_asm.key 2>/dev/null || true)
LIVE0=$(live_key assembler) || LIVE0=""
if [ -z "$LIVE0" ] || [ "$KEY0" != "$LIVE0" ]; then
    fail "ablate-precond-cache-invalid"; echo "run the builders once before ablating"
else
    pass "ablate-precond-valid"
    cp stdlib/macho.ore "$SCRATCH/macho.ore.bak"
    printf '// T4-BUILD-ABLATE probe: stale-cache rejection (comment only, no semantics).\n' >> stdlib/macho.ore
    if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/ablate-rebuild.err"; then
        fail "ablate-rebuild-failed"; head -3 "$SCRATCH/ablate-rebuild.err"
        cp "$SCRATCH/macho.ore.bak" stdlib/macho.ore
    else
        KEY1=$(sed -n '1p' build/machine_ore_asm.key 2>/dev/null || true)
        if [ -n "$KEY1" ] && [ "$KEY1" != "$KEY0" ]; then
            pass "ablate-RED (macho.ore change forces rebuild, stale cache rejected)"
        else
            fail "ablate-stale-reused"
        fi
        ASMBIN=$(./tools/make_assembler.sh) || ASMBIN=""
        printf '.globl _smoke\n_smoke:\n    ret\n' > "$SCRATCH/smoke.s"
        if [ -n "$ASMBIN" ] && "$ASMBIN" "$SCRATCH/smoke.s" 0x40000000 > "$SCRATCH/smoke.proto" 2>/dev/null && [ -s "$SCRATCH/smoke.proto" ]; then
            pass "ablate-rebuilt-binary-works"
        else
            fail "ablate-rebuilt-binary-broken"
        fi
        cp "$SCRATCH/macho.ore.bak" stdlib/macho.ore
        if [ "$(shasum -a 256 stdlib/macho.ore | awk '{print $1}')" = "$SHA0" ]; then
            pass "ablate-source-restored"
        else
            fail "ablate-source-dirty"
        fi
        if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/ablate-restore.err"; then
            fail "ablate-restore-build-failed"; head -3 "$SCRATCH/ablate-restore.err"
        else
            KEY2=$(sed -n '1p' build/machine_ore_asm.key 2>/dev/null || true)
            if [ "$KEY2" = "$KEY0" ]; then
                pass "ablate-restore-GREEN (key converges back)"
            else
                fail "ablate-restore-diverged"
            fi
        fi
    fi
    if [ -z "$(git diff --stat -- stdlib/macho.ore 2>/dev/null)" ] && \
       [ "$(shasum -a 256 stdlib/macho.ore | awk '{print $1}')" = "$SHA0" ]; then
        pass "tree-restored"
    else
        fail "tree-dirty"
    fi
    # The assembler constructor consumes the predecessor without rewriting it.
    # Verify custody; this is not a compiler fixed-point execution.
    if [ "$(shasum -a 256 seed/obecir | awk '{print $1}')" = "$SEED0" ] && \
       [ "$(shasum -a 256 seed/.srcfp | awk '{print $1}')" = "$SRCFP0" ] && \
       [ -z "$(git diff --stat -- seed/ 2>/dev/null)" ]; then
        pass "seed-predecessor-unchanged (constructor consumed rather than rewrote)"
    else
        fail "seed-predecessor-diverged"
    fi
fi

# ---- A5. tampered cache: a corrupted installed binary must NOT hit ----
# Expected: the content check fails (RED on the hit path), the builder
# rebuilds, the fresh binary re-records and executes. No backup is needed:
# the rebuild restores a working binary; identity is the recorded hash,
# not byte-equality across links (Mach-O UUIDs differ per link).
LIVEA=$(live_key assembler) || LIVEA=""
if [ -z "$LIVEA" ]; then
    fail "tamper-precond-no-livekey"
else
    python3 - build/machine_ore_asm <<'PYEOF' 2>/dev/null
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[100] = (b[100] + 1) % 256
open(p, "wb").write(bytes(b))
PYEOF
    if ./tools/ore_cache_key.sh --check build/machine_ore_asm.key build/machine_ore_asm "$LIVEA" >/dev/null 2>&1; then
        fail "tamper-hit-accepted"
    else
        pass "tamper-hit-rejected (content check RED)"
    fi
    if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/tamper-rebuild.err"; then
        # Rejection branch: the tampered binary cannot assemble -> loud
        # failure naming the cause, no silent fallback, no bad provenance.
        if grep -q "stale assembler binary unusable" "$SCRATCH/tamper-rebuild.err"; then
            pass "tamper-rejected-loud (corrupt binary named, no fallback)"
        else
            fail "tamper-reject-wrong-reason"; head -3 "$SCRATCH/tamper-rebuild.err"
        fi
        if [ "$(sed -n '1p' build/machine_ore_asm.key 2>/dev/null || true)" = "$(live_key assembler)" ]; then
            pass "tamper-no-bad-provenance (failed build records nothing)"
        else
            fail "tamper-provenance-dirty"
        fi
        # Restore service through the receipted cold bootstrap (no harness
        # here: scaffolding is allowed once, loudly, on empty caches).
        rm -f build/machine_ore_asm build/machine_ore_asm.key
        if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/tamper-restore.err"; then
            fail "tamper-restore-failed"; head -3 "$SCRATCH/tamper-restore.err"
        else
            if tools/check_boot_anchors.sh --with-assembler && tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt; then
                pass "tamper-restored-via-receipted-predecessor"
            else
                fail "tamper-restore-unreceipted"; head -3 "$SCRATCH/tamper-restore.err"
            fi
            if ./tools/ore_cache_key.sh --check build/machine_ore_asm.key build/machine_ore_asm "$(live_key assembler)" >/dev/null 2>&1; then
                pass "tamper-restored-key-valid (recorded == live)"
            else
                fail "tamper-restored-key-invalid"
            fi
            ASMBIN2=$(./tools/make_assembler.sh) || ASMBIN2=""
            printf '.globl _smoke\n_smoke:\n    ret\n' > "$SCRATCH/smoke2.s"
            if [ -n "$ASMBIN2" ] && "$ASMBIN2" "$SCRATCH/smoke2.s" 0x40000000 > "$SCRATCH/smoke2.proto" 2>/dev/null && [ -s "$SCRATCH/smoke2.proto" ]; then
                pass "tamper-restored-binary-works"
            else
                fail "tamper-restored-binary-broken"
            fi
        fi
    else
        # Reconstruction branch: the tamper did not break execution; the
        # build re-recorded key + binary hash against the fresh binary.
        if ./tools/ore_cache_key.sh --check build/machine_ore_asm.key build/machine_ore_asm "$(live_key assembler)" >/dev/null 2>&1; then
            pass "tamper-re-recorded (key + binary hash verify)"
        else
            fail "tamper-re-record-broken"
        fi
        ASMBIN2=$(./tools/make_assembler.sh) || ASMBIN2=""
        printf '.globl _smoke\n_smoke:\n    ret\n' > "$SCRATCH/smoke2.s"
        if [ -n "$ASMBIN2" ] && "$ASMBIN2" "$SCRATCH/smoke2.s" 0x40000000 > "$SCRATCH/smoke2.proto" 2>/dev/null && [ -s "$SCRATCH/smoke2.proto" ]; then
            pass "tamper-rebuilt-binary-works"
        else
            fail "tamper-rebuilt-binary-broken"
        fi
    fi
fi

# ---- B. sovereign hosted construction + bootstrap closure ----
# B0. as-denied harness: a fake `as` earlier in PATH that fails loudly (rc 99)
# for any ORE-generated .s, without a host-encoded
# host shims through to the real assembler. Production must succeed under it.
REAL_AS_BIN=$(command -v as) || { fail "no-real-as"; REAL_AS_BIN=""; }
if [ -z "$REAL_AS_BIN" ]; then
    fail "as-denied-harness-missing-as"
else
    mkdir -p "$SCRATCH/fakebin"
    cat > "$SCRATCH/fakebin/as" <<'FAKEEOF'
#!/bin/sh
# T4-BUILD as-denied harness: host `as` is an oracle, not a production tool.
# No host shims may pass; every .s
# (all ORE-generated code) is denied loudly.
if [ -z "$REAL_AS_BIN" ]; then echo "FAKE-AS: no real as bound" >&2; exit 99; fi
for a in "$@"; do
    case "$a" in
        *.s) echo "FAKE-AS-DENY: ORE-generated code presented to host as: $a" >&2; exit 99;;
    esac
done
exec "$REAL_AS_BIN" "$@"
FAKEEOF
    chmod +x "$SCRATCH/fakebin/as"
    # B-owner-disabled: with the ORE object owner removed, production must
    # fail loudly naming the owner — never silently fall back to host `as`.
    # The probe must force a warm miss first (drop the key, keep the binary,
    # exactly like B1): on a hot cache the builder correctly reuses the
    # valid artifact without invoking any owner, which would make this probe
    # pass or fail on ambient cache state instead of testing the disabled
    # owner path. With the key gone the rebuild attempt must hit FAIL_ORE_OBJ.
    rm -f build/machine_ore_asm.key
    if FAIL_ORE_OBJ=1 ./tools/make_assembler.sh >/dev/null 2> "$SCRATCH/owner-dis.err"; then
        fail "owner-disabled-accepted"
    else
        if grep -q "FAIL_ORE_OBJ" "$SCRATCH/owner-dis.err"; then
            pass "owner-disabled-RED (loud, names owner, no fallback)"
        else
            fail "owner-disabled-wrong-reason"; head -3 "$SCRATCH/owner-dis.err"
        fi
    fi
    # B-missing-family: an unowned encoding fails with the exact assembler
    # diagnostic at the ORE owner — no silent host fallback exists to take it.
    printf '.text\n_L:\n    wfi\n    ret\n' > "$SCRATCH/missing.s"
    if ./tools/obj_ore.sh "$SCRATCH/missing.s" "$SCRATCH/missing.o" 2> "$SCRATCH/missing.err"; then
        fail "missing-family-accepted"
    else
        if grep -q "unsupported op" "$SCRATCH/missing.err"; then
            pass "missing-family-RED (exact diagnostic, no fallback)"
        else
            fail "missing-family-wrong-reason"; head -3 "$SCRATCH/missing.err"
        fi
    fi
    # B1 warm-miss under as-denial: key gone, binary present. The rebuild
    # must travel the sovereign self-host path only (shims pass the real
    # `as`; every ORE-generated .s travels obj_ore.sh + ore_link.sh).
    rm -f build/machine_ore_asm.key
    if ! PATH="$SCRATCH/fakebin:$PATH" REAL_AS_BIN="$REAL_AS_BIN" ./tools/make_assembler.sh > "$SCRATCH/b1.out" 2> "$SCRATCH/b1.err"; then
        fail "B1-warm-miss-failed"; head -5 "$SCRATCH/b1.err"
    elif grep -q "FAKE-AS-DENY" "$SCRATCH/b1.err"; then
        fail "B1-leaked-to-host-as"
    else
        pass "B1-warm-miss-GREEN (sovereign path, no ORE-generated code reached host as)"
    fi
    GEN1_TEXT=$(python3 - build/machine_ore_asm <<'PYEOF' 2>/dev/null
import hashlib, struct, sys
d = open(sys.argv[1], "rb").read()
magic, _, _, _, ncmds, _ = struct.unpack("<6I", d[:24])
off = 32
for _ in range(ncmds):
    cmd, size = struct.unpack("<2I", d[off:off + 8])
    if cmd == 0x19:
        n = struct.unpack("<I", d[off + 64:off + 68])[0]
        so = off + 72
        for _ in range(n):
            e = d[so:so + 80]
            if e[16:32].rstrip(b"\0") == b"__TEXT" and e[:16].rstrip(b"\0") == b"__text":
                saddr, ssize, soffset = struct.unpack("<QQI", e[32:52])
                print(hashlib.sha256(d[soffset:soffset + ssize]).hexdigest())
            so += 80
    off += size
PYEOF
)
    if [ -z "${GEN1_TEXT:-}" ]; then
        fail "B1-text-hash-failed"
    else
        pass "B1-text-hashed"
    fi
    # B2 fixed-point: rebuild again from the same inputs (warm miss again:
    # key only); __TEXT must be byte-identical (deterministic ORE path).
    # Mach-O UUIDs legitimately differ per link — recorded, not ignored.
    rm -f build/machine_ore_asm.key
    if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/b2.err"; then
        fail "B2-fixed-point-rebuild-failed"; head -3 "$SCRATCH/b2.err"
    else
        GEN2_TEXT=$(python3 - build/machine_ore_asm <<'PYEOF' 2>/dev/null
import hashlib, struct, sys
d = open(sys.argv[1], "rb").read()
magic, _, _, _, ncmds, _ = struct.unpack("<6I", d[:24])
off = 32
for _ in range(ncmds):
    cmd, size = struct.unpack("<2I", d[off:off + 8])
    if cmd == 0x19:
        n = struct.unpack("<I", d[off + 64:off + 68])[0]
        so = off + 72
        for _ in range(n):
            e = d[so:so + 80]
            if e[16:32].rstrip(b"\0") == b"__TEXT" and e[:16].rstrip(b"\0") == b"__text":
                saddr, ssize, soffset = struct.unpack("<QQI", e[32:52])
                print(hashlib.sha256(d[soffset:soffset + ssize]).hexdigest())
            so += 80
    off += size
PYEOF
)
        if [ -n "${GEN1_TEXT:-}" ] && [ "${GEN2_TEXT:-}" = "$GEN1_TEXT" ]; then
            pass "B2-fixed-point-GREEN (__TEXT byte-identical across reconstructions)"
        else
            fail "B2-fixed-point-diverged"
        fi
        if ./tools/ore_cache_key.sh --check build/machine_ore_asm.key build/machine_ore_asm "$(live_key assembler)" >/dev/null 2>&1; then
            pass "B2-post-reconstruction-key-valid (recorded == live)"
        else
            fail "B2-post-reconstruction-key-invalid"
        fi
    fi
    # The cold constructor has an enrolled predecessor now. No host-as
    # exception for compiler-generated assembly is expected on a cache miss.
    rm -f build/machine_ore_asm build/machine_ore_asm.key
    if ! tools/check_boot_anchors.sh --with-assembler ||
       ! tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt; then
        fail "B3-no-enrolled-predecessor"
    elif ! PATH="$SCRATCH/fakebin:$PATH" REAL_AS_BIN="$REAL_AS_BIN" ./tools/make_assembler.sh >/dev/null 2>"$SCRATCH/b3.err"; then
        fail "B3-enrolled-cold-construction-failed"; head -5 "$SCRATCH/b3.err"
    elif grep -q 'FAKE-AS-DENY' "$SCRATCH/b3.err"; then
        fail "B3-host-generated-assembly-leak"
    else
        pass "B3-enrolled-cold-construction"
        # The wrapper is a distinct measured input. Its cached key MUST NOT
        # certify reconstruction performed with the original tool identity.
        if tools/ore_cache_key.sh --check build/machine_ore_asm.key build/machine_ore_asm "$(live_key assembler)"; then
            fail "B3-wrapper-identity-ignored"
        else
            pass "B3-wrapper-identity-bound"
        fi
        # Exercise the actual ORE object command for both native-encoded ABI
        # leaves with host-as denied on their input names.
        if PATH="$SCRATCH/fakebin:$PATH" REAL_AS_BIN="$REAL_AS_BIN" tools/make_host_vfs.sh "$SCRATCH/owned_vfs.o" && [ -s "$SCRATCH/owned_vfs.o" ]; then
            pass "B3-native-vfs-shim"
        else
            fail "B3-native-vfs-shim"
        fi
        for leaf in clock dev_stdout; do
            if PATH="$SCRATCH/fakebin:$PATH" REAL_AS_BIN="$REAL_AS_BIN" ./tools/obj_ore.sh "tools/${leaf}_host.s" "$SCRATCH/$leaf.o" &&
               [ -s "$SCRATCH/$leaf.o" ]; then
                pass "B3-native-shim-$leaf"
            else
                fail "B3-native-shim-$leaf"
            fi
        done
    fi
    rm -f build/machine_ore_asm build/machine_ore_asm.key
    if FAIL_ORE_OBJ=1 PATH="$SCRATCH/fakebin:$PATH" REAL_AS_BIN="$REAL_AS_BIN" ./tools/make_assembler.sh >/dev/null 2> "$SCRATCH/b4.err"; then
        fail "B4-cold-disabled-accepted"
    else
        if grep -q 'FAIL_ORE_OBJ' "$SCRATCH/b4.err"; then
            pass "B4-cold-disabled-RED"
        else
            fail "B4-cold-disabled-wrong-reason"; head -3 "$SCRATCH/b4.err"
        fi
        if [ -f build/machine_ore_asm ] || [ -f build/machine_ore_asm.key ]; then
            fail "B4-partial-install"
        else
            pass "B4-no-partial-install"
        fi
    fi
    if ! ./tools/make_assembler.sh > /dev/null 2> "$SCRATCH/b4-restore.err"; then
        fail "B4-restore-failed"; head -3 "$SCRATCH/b4-restore.err"
    else
        pass "B4-service-restored"
    fi
fi

# ---- C. link-boundary enforcement (T4.3a3): ore_link.sh decides, ld binds.
# Uses host-`as` tiny fixtures only (no ORE assembler, no seed rebuild):
# safe under load. Proves the verification is load-bearing with the exact
# diagnostics, the frozen flag shape has a single owner, and a valid set
# links. B4 §2.3 ablation: raw `ld` DOES link the shadow set (silent
# alteration of a consequential binding, expected GREEN and asserted) and
# --verify-final catches the altered output RED — proving the ORE-side
# check is load-bearing and fails first and loudly, never silent.
printf '.globl _cgood\n_cgood:\n    ret\n' > "$SCRATCH/cgood.s"
printf '.globl _cdup\n_cdup:\n    ret\n' > "$SCRATCH/cdup1.s"
printf '.globl _cdup\n_cdup:\n    ret\n' > "$SCRATCH/cdup2.s"
if as -arch arm64 -o "$SCRATCH/cgood.o" "$SCRATCH/cgood.s" 2>/dev/null && \
   as -arch arm64 -o "$SCRATCH/cdup1.o" "$SCRATCH/cdup1.s" 2>/dev/null && \
   as -arch arm64 -o "$SCRATCH/cdup2.o" "$SCRATCH/cdup2.s" 2>/dev/null; then
    if sh tools/ore_link.sh -e cdup -o "$SCRATCH/cdup_out" "$SCRATCH/cdup1.o" "$SCRATCH/cdup2.o" 2>"$SCRATCH/cdup.err"; then
        fail "C-dup-accepted"
    else
        if grep -q "duplicate-defined" "$SCRATCH/cdup.err"; then pass "C-dup-reject (single-prelude-owner rule)"; else fail "C-dup-wrong-reason"; head -3 "$SCRATCH/cdup.err"; fi
    fi
    if sh tools/ore_link.sh -e no_such_entry_xyz -o "$SCRATCH/cnoe_out" "$SCRATCH/cgood.o" 2>"$SCRATCH/cnoe.err"; then
        fail "C-noentry-accepted"
    else
        if grep -q "entry _no_such_entry_xyz" "$SCRATCH/cnoe.err"; then pass "C-noentry-reject"; else fail "C-noentry-wrong-reason"; head -3 "$SCRATCH/cnoe.err"; fi
    fi
    printf 'not a mach-o object\n' > "$SCRATCH/cnot.o"
    if sh tools/ore_link.sh -e cgood -o "$SCRATCH/cnot_out" "$SCRATCH/cnot.o" 2>"$SCRATCH/cnot.err"; then
        fail "C-notobj-accepted"
    else
        if grep -q "not a 64-bit Mach-O object" "$SCRATCH/cnot.err"; then pass "C-notobj-reject"; else fail "C-notobj-wrong-reason"; head -3 "$SCRATCH/cnot.err"; fi
    fi
    if sh tools/ore_link.sh -e cgood -o "$SCRATCH/cgood_out" "$SCRATCH/cgood.o" 2>"$SCRATCH/cgood.err"; then
        pass "C-valid-set-links (verification accepts good sets)"
    else
        fail "C-valid-set-rejected"; head -3 "$SCRATCH/cgood.err"
    fi
    # C-shadow-reject (§2.3 ablation): an ORE object defining a host extern
    # the shims import must be rejected before ld (consequential binding
    # change caught by the ORE side, never silently linked).
    printf '.globl _start\n_start:\n    ret\n' > "$SCRATCH/cprog.s"
    printf '.globl _free\n_free:\n    ret\n' > "$SCRATCH/cshadow.s"
    if as -arch arm64 -o "$SCRATCH/cprog.o" "$SCRATCH/cprog.s" 2>/dev/null && \
       as -arch arm64 -o "$SCRATCH/cshadow.o" "$SCRATCH/cshadow.s" 2>/dev/null && \
       as -arch arm64 -o "$SCRATCH/cshim_free.o" tools/free_raw_host.s 2>/dev/null && \
       as -arch arm64 -o "$SCRATCH/cshim_vfs.o" tools/vfs_host.s 2>/dev/null && \
       as -arch arm64 -o "$SCRATCH/cshim_clock.o" tools/clock_host.s 2>/dev/null; then
        SHIMOBJS="$SCRATCH/cshim_free.o $SCRATCH/cshim_vfs.o $SCRATCH/cshim_clock.o"
        if sh tools/ore_link.sh -e start -s "$SCRATCH/cshim_free.o" -s "$SCRATCH/cshim_vfs.o" -s "$SCRATCH/cshim_clock.o" -o "$SCRATCH/cshadow_out" "$SCRATCH/cprog.o" "$SCRATCH/cshadow.o" 2>"$SCRATCH/cshadow.err"; then
            fail "C-shadow-accepted"
        else
            if grep -q "host-extern shadow" "$SCRATCH/cshadow.err"; then pass "C-shadow-reject (ORE object must not define shim-imported host extern)"; else fail "C-shadow-wrong-reason"; head -3 "$SCRATCH/cshadow.err"; fi
        fi
        # Ablation half: raw ld DOES link the shadow set (the silent
        # alteration, expected GREEN here and stated before running), then
        # --verify-final catches the altered output RED. Proves the ORE
        # check is load-bearing: without it the altered binding ships.
        SDKS_C="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
        if [ -z "$SDKS_C" ]; then
            fail "C-shadow-ablation-no-sdk"
        elif ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/cshadow_raw" "$SCRATCH/cprog.o" "$SCRATCH/cshadow.o" $SHIMOBJS -lSystem -syslibroot "$SDKS_C" 2>"$SCRATCH/cshadow_raw.err"; then
            if nm -m "$SCRATCH/cshadow_raw" 2>/dev/null | grep -q "(__TEXT,__text) external _free"; then
                pass "C-shadow-raw-links-silent (ld alters binding without complaint)"
            else
                fail "C-shadow-raw-unexpected (ld did not bind shadow as predicted)"; head -3 "$SCRATCH/cshadow_raw.err"
            fi
            if sh tools/ore_link.sh --verify-final -e start -s "$SCRATCH/cshim_free.o" -s "$SCRATCH/cshim_vfs.o" -s "$SCRATCH/cshim_clock.o" -o "$SCRATCH/cshadow_raw" "$SCRATCH/cprog.o" "$SCRATCH/cshadow.o" 2>"$SCRATCH/cshadow_vf.err"; then
                fail "C-shadow-verify-accepted"
            else
                if grep -q "final bindings diverge" "$SCRATCH/cshadow_vf.err"; then pass "C-shadow-verify-RED (altered output caught post-ld)"; else fail "C-shadow-verify-wrong-reason"; head -3 "$SCRATCH/cshadow_vf.err"; fi
            fi
        else
            fail "C-shadow-raw-ld-failed"; head -3 "$SCRATCH/cshadow_raw.err"
        fi
    else
        fail "C-shadow-fixture-assemble"
    fi
else
    fail "C-fixture-assemble"
fi
# Frozen-shape single owner (file-level, no build): only ore_link.sh may
# link in production; the frozen flags occur exactly once, there.
if grep -q "ld -arch arm64 -platform_version macos" tools/ore_ld_transport.sh && \
   [ "$(grep -c "ld -arch" tools/ore_ld_transport.sh)" = "1" ] && \
   ! grep -l "ld -arch" tools/ore.sh tools/make_assembler.sh tools/make_image.sh tools/make_task_runtime.sh tools/make_machine_driver.sh tools/make_ore_ar.sh tools/make_ramdisk.sh 2>/dev/null | grep -q .; then
    pass "C-frozen-shape-single-owner"
else
    fail "C-frozen-shape-scattered"
fi

# ---- D. runtime resource budgets (DEV-01): entry preflights refuse
# before starting, the supervisor (ore_limit.py) kills mid-flight hogs with
# measured values. Stub hogs prove the mechanism; budget constants are
# pinned; every B-section assembler run travels the supervised path by
# construction (obj_ore.sh owns the only invocation).
# A denied process table must fail closed even with a live child.
mkdir "$SCRATCH/deny-ps" || exit 1
printf '#!/bin/sh\nexit 1\n' > "$SCRATCH/deny-ps/ps"
chmod +x "$SCRATCH/deny-ps/ps" || exit 1
PATH="$SCRATCH/deny-ps:$PATH" python3 tools/ore_limit.py --rss-mb 100 --cpu-secs 5 -- sleep 2 2>"$SCRATCH/denied.err"
if [ "$?" = 126 ] && grep -q SAMPLING-FAILED "$SCRATCH/denied.err"; then
    pass "D-sampling-denied"
else
    fail "D-missing-samples-treated-as-zero"
fi
python3 tools/ore_limit.py --rss-mb 100 --cpu-secs 5 -- sh -c 'kill -KILL $$'
if [ "$?" = 137 ]; then pass "D-signal-status"; else fail "D-signal-status"; fi
# D0. CPU hog: killed loudly with the exact reason and rc 124, no orphans.
python3 tools/ore_limit.py --rss-mb 4096 --cpu-secs 2 --poll 1 -- sh -c 'echo "$$" > "$1"; while true; do :; done' sh "$SCRATCH/dcpu.pid" >"$SCRATCH/dcpu.out" 2>"$SCRATCH/dcpu.err"
if [ "$?" = "124" ] && grep -q "BUDGET-EXCEEDED" "$SCRATCH/dcpu.err" && grep -q "over budget" "$SCRATCH/dcpu.err"; then
    if [ ! -s "$SCRATCH/dcpu.pid" ] || kill -0 "$(cat "$SCRATCH/dcpu.pid")" 2>/dev/null; then
        fail "D-cpu-orphan-left"
    else
        pass "D-cpu-hog-killed-loud-rc124-no-orphans"
    fi
else
    fail "D-cpu-hog-survived"; head -3 "$SCRATCH/dcpu.err"
fi
# D1. RSS hog: killed loudly with the measured value and rc 125.
python3 tools/ore_limit.py --rss-mb 100 --cpu-secs 60 --poll 1 -- python3 -c "import time; a=[0]*20000000; time.sleep(20)" >"$SCRATCH/dmem.out" 2>"$SCRATCH/dmem.err"
if [ "$?" = "125" ] && grep -q "RSS .* over budget 100 MiB" "$SCRATCH/dmem.err"; then
    pass "D-rss-hog-killed-loud-rc125-with-measured-value"
else
    fail "D-rss-hog-survived"; head -3 "$SCRATCH/dmem.err"
fi
# D2. Clean steps pass through untouched with their exit codes.
python3 tools/ore_limit.py --rss-mb 4096 --cpu-secs 60 --poll 1 -- sh -c 'exit 7' >/dev/null 2>&1
if [ "$?" = "7" ]; then
    pass "D-clean-passthrough (exit codes preserved)"
else
    fail "D-clean-mangled"
fi
# D3. Production budgets pinned (measured floors, not guesses): assembler
# RSS 8192/CPU 1800 in obj_ore.sh, seed compile RSS 4096/CPU 900 in ore.sh,
# both enforced at runtime by the supervisor (loud kill with measured
# values on breach, no orphans). Admission is never refused on forecast:
# entry checks only warn and proceed under supervision.
if grep -q "ore_limit.py --rss-mb 8192 --cpu-secs 1800" tools/ore_assemble_with.sh && \
   grep -q "ore_limit.py --rss-mb 4096 --cpu-secs 900" tools/ore.sh && \
   ! grep -q "free RAM and retry" tools/obj_ore.sh tools/ore.sh tools/make_assembler.sh; then
    pass "D-budgets-pinned (assembler 8GB/1800s, seed-compile 4GB/900s, supervisors load-bearing, no admission refusals)"
else
    fail "D-budgets-drifted"
fi

echo "T4-BUILD: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
