#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# machine_diff.sh — ORE vs Python machine-semantic differential (M8).
#
# ORE owns the machine semantics (stdlib/machine.ore). During migration the
# Python validator (tools/machine_desc.py) runs as a comparison oracle. This
# gate proves OREParse(D) == PythonParse(D): the ORE machine driver and the
# Python parser/validator must agree on the canonical description AND on a
# focused set of malformed/invariant-violating descriptions.
#
# This is a differential TEST ONLY. The authoritative construction path
# (tools/build_machine.sh) consumes the ORE driver, not Python.
#
# Usage: tools/machine_diff.sh
set -u
cd "$(dirname "$0")/.." || exit 1

CONF=machine/machine.conf
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-mdiff.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# ---- build the ORE machine driver ----
if ! ./tools/ore.sh stdlib/machine.ore "$SCRATCH/machine.s" 2> "$SCRATCH/machine.err"; then
    echo "MACHINE-DIFF-FAIL: machine.ore build failed" >&2
    cat "$SCRATCH/machine.err" >&2
    exit 1
fi
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
[ -n "$SDKS" ] || { echo "MACHINE-DIFF-FAIL: no macOS SDK" >&2; exit 1; }
as -arch arm64 -o "$SCRATCH/machine.o" "$SCRATCH/machine.s" 2>/dev/null \
    && as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>/dev/null \
    && as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>/dev/null \
    && ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
       -o "$SCRATCH/machine_ore" "$SCRATCH/machine.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDKS" 2>/dev/null \
    || { echo "MACHINE-DIFF-FAIL: machine driver as/ld" >&2; exit 1; }
MORE="$SCRATCH/machine_ore"

# ---- canonical dump equivalence ----
"$MORE" "$CONF" dump > "$SCRATCH/ore.dump" 2>/dev/null
python3 tools/machine_desc.py dump "$CONF" > "$SCRATCH/py.dump" 2>/dev/null
if ! cmp -s "$SCRATCH/ore.dump" "$SCRATCH/py.dump"; then
    echo "MACHINE-DIFF-FAIL: ORE dump != Python dump for the canonical description" >&2
    diff "$SCRATCH/ore.dump" "$SCRATCH/py.dump" | head -10 >&2
    exit 1
fi
echo "MACHINE-DIFF-OK: canonical dump ORE == Python"

# ---- accept/reject equivalence on malformed + invariant-violating cases ----
# Each case is a sed/awk transform of the canonical description. Cases must
# be accepted or rejected identically by both implementations.
mkcase() { # $1 = name, $2 = awk transform
    awk "$2" "$CONF" > "$SCRATCH/$1.conf"
}
mkcase unknown      '{ if ($0 ~ /^machine\.name =/) { sub("machine.name", "machine.nm"); } print }'
mkcase dup          '{ if (NR==1) { print "machine.name = ore-dup"; } print }'
mkcase badint       '{ if ($0 ~ /^memory.task_base =/) { print "memory.task_base = 0xZZ"; next; } print }'
mkcase missing      '{ if ($0 ~ /^machine.cpu =/) { next; } print }'
mkcase emptyval     '{ if ($0 ~ /^machine.cpu =/) { print "machine.cpu ="; next; } print }'
mkcase overflow     '{ if ($0 ~ /^memory.kernel_base =/) { print "memory.kernel_base = 0xFFFFFFFFFFFFFFC0"; next; } print }'
mkcase argc         '{ if ($0 ~ /^task.argc =/) { print "task.argc = 5"; next; } print }'
mkcase heapend      '{ if ($0 ~ /^memory.heap_end =/) { print "memory.heap_end = 0xD0000000"; next; } print }'
mkcase identity     '{ if ($0 ~ /^memory.identity_top =/) { print "memory.identity_top = 0xE0000000"; next; } print }'
mkcase stacktop     '{ if ($0 ~ /^memory.stack_top =/) { print "memory.stack_top = 0x43000000"; next; } print }'
mkcase taskbase     '{ if ($0 ~ /^memory.task_base =/) { print "memory.task_base = 0x41000000"; next; } print }'
mkcase badorder     '{ if ($0 ~ /^boot.order =/) { print "boot.order = loader"; next; } print }'
mkcase allocdiv     '{ if ($0 ~ /^memory.allocator_base =/) { print "memory.allocator_base = 0x40500000"; next; } if ($0 ~ /^memory.allocator_size =/) { print "memory.allocator_size = 0x00200000"; next; } print }'
mkcase ptoverlap   '{ if ($0 ~ /^memory.pt_base =/) { print "memory.pt_base = 0x40008000"; next; } if ($0 ~ /^memory.pt_size =/) { print "memory.pt_size = 0x00014000"; next; } print }'
mkcase ptoveralloc '{ if ($0 ~ /^memory.pt_base =/) { print "memory.pt_base = 0x40400000"; next; } print }'
mkcase ptmisalign  '{ if ($0 ~ /^memory.pt_base =/) { print "memory.pt_base = 0x40001001"; next; } print }'
mkcase idlow       '{ if ($0 ~ /^memory.identity_low =/) { print "memory.identity_low = 0x40400000"; next; } print }'
mkcase scaffpriv   '{ if ($0 ~ /^memory.priv0 =/) { print "memory.priv0 = 0x40001111"; next; } print }'
# variant-machine acceptance: a single-token argv list (argc=1) and a
# non-compiler task name must be ACCEPTED identically by both implementations
# (the demo kernel boots describe such machines).
mkcase argvsingle  '{ if ($0 ~ /^task.argc =/) { print "task.argc = 1"; next; } if ($0 ~ /^task.argv =/) { print "task.argv = demo"; next; } print }'
mkcase taskname    '{ if ($0 ~ /^task.name =/) { print "task.name = demo"; next; } print }'
mkcase emptyname   '{ if ($0 ~ /^task.name =/) { print "task.name ="; next; } print }'
# ram_top beyond physical RAM must be rejected: the read() walker would pass
# descriptor-mapped-but-unbacked addresses into the EL1 copy loop.
mkcase unbacked    '{ if ($0 ~ /^memory.ram_top =/) { print "memory.ram_top = 0x200000000"; next; } print }'
# the generator and plan both assume the fixed 15-table layout: a pt_size
# that disagrees must be rejected at validation time, not late in the builder.
mkcase ptsize      '{ if ($0 ~ /^memory.pt_size =/) { print "memory.pt_size = 0x0000D000"; next; } print }'

fails=0
ncase=0
for f in unknown dup badint missing emptyval overflow argc heapend identity stacktop taskbase badorder allocdiv ptoverlap ptoveralloc ptmisalign idlow scaffpriv argvsingle taskname emptyname unbacked ptsize; do
    ncase=$((ncase+1))
    "$MORE" "$SCRATCH/$f.conf" validate >/dev/null 2>&1; o=$?
    python3 tools/machine_desc.py validate "$SCRATCH/$f.conf" >/dev/null 2>&1; p=$?
    if [ "$o" != "$p" ]; then
        echo "MACHINE-DIFF-FAIL: case $f ORE=$o Python=$p" >&2
        fails=$((fails+1))
    fi
done
if [ "$fails" -gt 0 ]; then
    echo "MACHINE-DIFF-FAIL: $fails of $ncase case(s) disagree between ORE and Python" >&2
    exit 1
fi
echo "MACHINE-DIFF-OK: $ncase malformed/invariant cases agree (ORE == Python)"
echo "machine-diff: 2 gates passed, 0 failed"
exit 0
