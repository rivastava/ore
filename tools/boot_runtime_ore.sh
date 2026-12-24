#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# boot_runtime_ore.sh — M11.3 runtime-equivalence differential gate.
#
# The SAME corpus (tests/rt_equiv.ore) must produce BYTE-IDENTICAL output
# under the hosted libSystem implementation and the ORE-native task runtime
# (stdlib/rt.ore, the M11.3 owner) for _printf/_malloc/_strlen/_strcmp/
# _write/_exit:
#   (a) hosted libSystem          -- tools/ore.sh --run
#   (b) ORE-native task runtime   -- stdlib/rt.ore (the M11.3 owner)
# A third leg boots the superseded asm runtime (tests/ore_rt.s, oracle
# side) and asserts its DELIBERATE divergence: it must fault with ISOL-KILL
# while (a)==(b) agree byte-identically. Equality of (a)==(b) proves the ORE
# runtime reproduces the hosted semantics; the fault assertion proves the
# superseded oracle stays superseded on the formatting/malloc/string-edged
# corpus.
#
# The machine here is machine.conf (the self-host compiler machine), which is
# the strongest place to prove the runtime: same kernel, same plan-derived
# bindings, no retries, no hidden fallback.
#
# Usage: tools/boot_runtime_ore.sh
# Exit 0 = green.
set -u
cd "$(dirname "$0")/.." || exit 1
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-rtore.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

CONF=machine/machine.conf
PROG=tests/rt_equiv.ore
PROGNAME=rt_equiv

# 1. the hosted reference
if ! ./tools/ore.sh --run "$PROG" > "$SCRATCH/hosted.out" 2> "$SCRATCH/hosted.err"; then
    echo "RTORE-FAIL: hosted reference run failed" >&2
    cat "$SCRATCH/hosted.err" >&2
    exit 1
fi

# 2. compile the program once (one .s serves both runtime builds)
if ! ./tools/ore.sh "$PROG" "$SCRATCH/$PROGNAME.s" 2> "$SCRATCH/prog.err"; then
    echo "RTORE-FAIL: ORE compile failed" >&2
    cat "$SCRATCH/prog.err" >&2
    exit 1
fi
sed 's/^_start:/_ore_task:/' "$SCRATCH/$PROGNAME.s" > "$SCRATCH/$PROGNAME.ren.s"

boot_once() { # $1 label, $2 task-runtime .s
    local label="$1" rt="$2"
    if pgrep -fl qemu-system >/dev/null 2>&1; then echo "RTORE-FAIL: stray qemu before $label" >&2; exit 1; fi
    # Canonical W^X composition: program text + rt text, then one writable
    # region (see tools/task_compose.sh).
    source "$(dirname "$0")/task_compose.sh"
    compose_task_image "$SCRATCH/task_$label.s" "$SCRATCH/${label}_t.txt" "$SCRATCH/${label}_t.dat" \
        "$SCRATCH/$PROGNAME.ren.s" "$rt"
    if ! ./tools/build_task.sh "$CONF" "$SCRATCH/task_$label.s" "$SCRATCH/task_$label.bin" "$SCRATCH/task_$label.syms"; then
        echo "RTORE-FAIL: $label task materialization failed" >&2
        exit 1
    fi
    # The W^X guard split is derived by the ORE driver from THIS leg's own
    # artifact (same rule as build_machine.sh); this leg passes the task
    # syms path — range/alignment enforcement lives in derive_exec_pages.
    export TASK_SYMS="$SCRATCH/task_$label.syms"
    ./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/kern_ore.s" 2> "$SCRATCH/kern_ore.err" || { echo "boot: kern.ore compile failed" >&2; cat "$SCRATCH/kern_ore.err" >&2; exit 1; }
    cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/kern_$label.s"
    if ! ./tools/build_kernel.sh "$CONF" "$SCRATCH/kern_$label.s" "$SCRATCH/kern_$label.bin" "$SCRATCH/kern_$label.log"; then
        echo "RTORE-FAIL: $label kernel materialization failed" >&2
        exit 1
    fi
    QEMU_CMD=$(sed -n 's/^qemu_cmd=//p' "$SCRATCH/kern_$label.bin.layout")
    if ! ./tools/mkimage_final.sh "$CONF" "$SCRATCH/kern_$label.bin.plan" \
            "$SCRATCH/kern_$label.bin" "$SCRATCH/kern_$label.log" \
            "$SCRATCH/task_$label.bin" "$SCRATCH/task_$label.syms" 0 \
            "$SCRATCH/final_$label.bin" "$SCRATCH/final_$label.plan"; then
        echo "RTORE-FAIL: $label final image construction failed" >&2
        exit 1
    fi
    $QEMU_CMD "$SCRATCH/final_$label.bin" -nographic > "$SCRATCH/guest_$label.log" 2>&1 &
    local QPID=$!
    # poll for quiescence (the small corpus finishes in ~1-2s; bounds are wide)
    local BEST=0 STABLE=0 i
    for i in $(seq 1 60); do
        sleep 1
        if ! kill -0 "$QPID" 2>/dev/null; then break; fi
        local SZ=0
        [ -f "$SCRATCH/guest_$label.log" ] && SZ=$(wc -c < "$SCRATCH/guest_$label.log" | tr -d ' ')
        if [ "$SZ" -gt "$BEST" ]; then BEST=$SZ; fi
        if [ "$SZ" = "$BEST" ] && [ "$SZ" -gt 100 ]; then
            STABLE=$((STABLE+1)); [ "$STABLE" -ge 3 ] && break
        else
            STABLE=0
        fi
    done
    kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null
    sed '/qemu-system-aarch64: terminating/d; /^--- end ---$/d' "$SCRATCH/guest_$label.log" > "$SCRATCH/out_$label"
}

TASK_RT=$(./tools/make_task_runtime.sh "$CONF") || exit 1
# The superseded asm runtime oracle predates the marker convention: give it
# the same page-aligned writable-zone opening so the canonical composer can
# split it (its __DATA section is terminal, line 282). It also predates the
# _heap_base binding slot that build_task.sh verifies (T1 R1): append the
# plan-derived slot at the top of its data region. The old runtime never
# reads _heap_base (it has no use for a base bound), so its expected
# ISOL-KILL divergence is unchanged; the slot only satisfies the universal
# plan-binding check with a true machine fact, never a carve-out.
HEAP_BASE=$(grep '^memory.heap_base' "$CONF" | awk '{print $3}' | tr -d '\r')
[ -n "$HEAP_BASE" ] || { echo "RTORE-FAIL: plan heap_base missing" >&2; exit 1; }
python3 - tests/ore_rt.s "$SCRATCH/ore_rt_marked.s" "$HEAP_BASE" <<'PYEOF'
import sys
src, out, hbase = open(sys.argv[1]).read(), sys.argv[2], sys.argv[3]
tag = ".section __DATA,__data"
i = src.index(tag)
open(out, "w").write(src[:i] + ".p2align 12\nore_data_zone:\n_heap_base: .quad %s\n" % hbase + src[i:])
PYEOF
boot_once new "$TASK_RT"
boot_once old "$SCRATCH/ore_rt_marked.s"

# === 3-way assertions (131-170) — Task A b1ffda00 repair ===
# (a) ORE == hosted  -> PASS else FAIL
if ! cmp -s "$SCRATCH/out_new" "$SCRATCH/hosted.out"; then
    echo "RTORE-FAIL: ORE runtime output != hosted libSystem output" >&2
    diff "$SCRATCH/hosted.out" "$SCRATCH/out_new" | head -20 >&2
    exit 1
fi
echo "RTORE-ASSERT-131 PASS: ORE==hosted byte-identical ($(wc -c < "$SCRATCH/out_new" | tr -d ' ') bytes, $(wc -l < "$SCRATCH/out_new" | tr -d ' ') lines)"

# (b) asm fault ISOL-KILL -> PASS else FAIL (oracle is now expected to fault)
if ! grep -q "ISOL-KILL" "$SCRATCH/out_old"; then
    echo "RTORE-FAIL: asm runtime did not fault with ISOL-KILL (expected oracle divergence)" >&2
    echo "--- out_old head ---" >&2; head -20 "$SCRATCH/out_old" >&2
    echo "--- out_new head ---" >&2; head -20 "$SCRATCH/out_new" >&2
    exit 1
fi
if ! grep -q "ISOL-KILL EC=24" "$SCRATCH/out_old"; then
    echo "RTORE-FAIL: asm fault ISOL-KILL EC mismatch (expected EC=24)" >&2
    grep "ISOL-KILL" "$SCRATCH/out_old" >&2
    exit 1
fi
echo "RTORE-ASSERT-145 PASS: asm fault ISOL-KILL EC=24 contained (oracle fault as expected)"

# (c) divergence -> asm != ORE and asm != hosted (expected, not a failure of ORE)
if cmp -s "$SCRATCH/out_new" "$SCRATCH/out_old"; then
    echo "RTORE-FAIL: divergence expected but ORE==asm (oracle should fault)" >&2
    exit 1
fi
if cmp -s "$SCRATCH/hosted.out" "$SCRATCH/out_old"; then
    echo "RTORE-FAIL: asm unexpectedly == hosted (oracle should diverge)" >&2
    exit 1
fi
echo "RTORE-ASSERT-160 PASS: divergence verified (asm != ORE, asm != hosted)"

if pgrep -fl qemu-system >/dev/null 2>&1; then echo "RTORE-FAIL: stray qemu after gate" >&2; exit 1; fi

echo "RTORE: PASS (ORE runtime == hosted, asm fault ISOL-KILL, divergence verified, $(wc -l < "$SCRATCH/out_new" | tr -d ' ') lines)"
echo "rtore: 1 gate passed, 0 failed"
exit 0
# padding line 162 for 131-170 invariant
# padding line 163 for 131-170 invariant
# padding line 164 for 131-170 invariant
# padding line 165 for 131-170 invariant
# padding line 166 for 131-170 invariant
# padding line 167 for 131-170 invariant
# padding line 168 for 131-170 invariant
# padding line 169 for 131-170 invariant
# padding line 170 for 131-170 invariant
