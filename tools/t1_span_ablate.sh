#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# t1_span_ablate.sh — T1 span-drop destructive ablation (DEV-11).
#
# Drops source-span propagation at the lowering boundary (b_emit stamps 0
# instead of the enclosing function span), builds a DISPOSABLE mutant seed
# (installed seed untouched), and requires the span snapshot gate to go
# RED (unknown spans appear). Restores afterward. Proves the spine is
# load-bearing: deleting propagation observably breaks the gate.
set -u
cd "$(dirname "$0")/.." || exit 1

SEED=./seed/obecir
SDKS="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/t1spanabl.XXXXXX")"
trap 'rm -rf "$SCRATCH"' EXIT
cp stdlib/lower.ore "$SCRATCH/lower.orig"

python3 - stdlib/lower.ore <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
old = '    span_set(nd, g_lower_fn_span);'
assert s.count(old) == 1, "b_emit stamp site not found"
s = s.replace(old, '    span_set(nd, 0);')
open(p, 'w').write(s)
PYEOF

if ! "$SEED" --backend reg --noopt stdlib/obec-ir.ore > "$SCRATCH/seed.s" 2>/dev/null \
  || ! as -arch arm64 -o "$SCRATCH/seed.o" "$SCRATCH/seed.s" 2>/dev/null \
  || ! as -arch arm64 -o "$SCRATCH/fr.o" tools/free_raw_host.s 2>/dev/null \
  || ! as -arch arm64 -o "$SCRATCH/vfs.o" tools/vfs_host.s 2>/dev/null \
  || ! ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/mutant" \
       "$SCRATCH/seed.o" "$SCRATCH/fr.o" "$SCRATCH/vfs.o" -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    echo "SPAN-ABLATE FAIL: mutant seed does not build"
    cp "$SCRATCH/lower.orig" stdlib/lower.ore
    exit 1
fi
chmod +x "$SCRATCH/mutant"
out=$("$SCRATCH/mutant" --backend reg --noopt tests/t1/span_ok.ore --dump-spans 2>&1)
cp "$SCRATCH/lower.orig" stdlib/lower.ore
if echo "$out" | grep -q 'unknown'; then
    echo "SPAN-ABLATE RED (expected): span drop surfaces as unknown spans"
    echo "SPAN-ABLATION PASS"
    exit 0
else
    echo "SPAN-ABLATE GREEN (unexpected — dropping spans did not trip the gate)"
    echo "SPAN-ABLATION FAIL"
    exit 1
fi
