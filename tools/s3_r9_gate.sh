#!/bin/bash
# Focused R9 sovereignty gate. This is intentionally below the heavyweight
# closure level: it proves the module identity consumer through both ORE
# frontends and exercises the required positive/metamorphic/negative paths.
set -u
set -o pipefail

cd "$(dirname "$0")/.." || exit 1
SEED=./seed/obecir
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-s3-r9.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
SDK=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
passes=0
fails=0
ok() { passes=$((passes + 1)); printf '[OK]   %s\n' "$1"; }
bad() { fails=$((fails + 1)); printf '[FAIL] %s\n' "$1"; }

build_ir() {
    "$SEED" --backend reg stdlib/obec-ir.ore >"$SCRATCH/obec-ir.s" 2>"$SCRATCH/obec-ir.err" || return 1
    as -arch arm64 -o "$SCRATCH/obec-ir.o" "$SCRATCH/obec-ir.s" 2>>"$SCRATCH/obec-ir.err" || return 1
    as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$SCRATCH/obec-ir.err" || return 1
    as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>>"$SCRATCH/obec-ir.err" || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/obec-ir.bin" "$SCRATCH/obec-ir.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDK" \
        2>>"$SCRATCH/obec-ir.err" || return 1
    chmod +x "$SCRATCH/obec-ir.bin"
}

build_legacy() {
    "$SEED" --stack stdlib/obec.ore >"$SCRATCH/obec.s" 2>"$SCRATCH/obec.err" || return 1
    as -arch arm64 -o "$SCRATCH/obec.o" "$SCRATCH/obec.s" 2>>"$SCRATCH/obec.err" || return 1
    as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s 2>>"$SCRATCH/obec.err" || return 1
    as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s 2>>"$SCRATCH/obec.err" || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/obec.bin" "$SCRATCH/obec.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDK" \
        2>>"$SCRATCH/obec.err" || return 1
    chmod +x "$SCRATCH/obec.bin"
}

run_ir() {
    local name="$1" src="$2"
    "$SCRATCH/obec-ir.bin" --backend reg "$src" >"$SCRATCH/$name.s" 2>"$SCRATCH/$name.err" || return 1
    as -arch arm64 -o "$SCRATCH/$name.o" "$SCRATCH/$name.s" 2>>"$SCRATCH/$name.err" || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/$name.bin" "$SCRATCH/$name.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDK" \
        2>>"$SCRATCH/$name.err" || return 1
    "$SCRATCH/$name.bin" >"$SCRATCH/$name.out" 2>>"$SCRATCH/$name.err"
}

run_legacy() {
    local name="$1" src="$2"
    "$SCRATCH/obec.bin" "$src" >"$SCRATCH/$name.s" 2>"$SCRATCH/$name.err" || return 1
    as -arch arm64 -o "$SCRATCH/$name.o" "$SCRATCH/$name.s" 2>>"$SCRATCH/$name.err" || return 1
    ld -arch arm64 -platform_version macos 26.0 26.1 -e _start \
        -o "$SCRATCH/$name.bin" "$SCRATCH/$name.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDK" \
        2>>"$SCRATCH/$name.err" || return 1
    "$SCRATCH/$name.bin" >"$SCRATCH/$name.out" 2>>"$SCRATCH/$name.err"
}

if [ -z "$SDK" ] || ! build_ir || ! build_legacy; then
    echo "S3 R9: compiler consumer build failed" >&2
    exit 1
fi

# A/J: two modules may share a local spelling, and old Module__ concatenation
# would collide for this pair. The real consumers must preserve both identities.
if run_ir r9-collision-ir tests/cases/s3-r9-collision.ore \
   && diff -q "$SCRATCH/r9-collision-ir.out" tests/cases/s3-r9-collision.expected >/dev/null 2>&1; then
    ok "same local spelling and linkage-collision resistance (IR)"
else
    bad "same local spelling and linkage-collision resistance (IR)"
fi
if run_legacy r9-collision-legacy tests/cases/s3-r9-collision.ore \
   && diff -q "$SCRATCH/r9-collision-legacy.out" tests/cases/s3-r9-collision.expected >/dev/null 2>&1; then
    ok "same local spelling reaches legacy consumer"
else
    bad "same local spelling reaches legacy consumer"
fi

# Namespace declaration coverage: struct, newtype, enum, static/const, type
# alias, and trait declarations share the same module identity transport, while
# the exported functions consume those declarations through real codegen.
if run_ir r9-namespaces tests/cases/s3-r9-namespaces.ore \
   && diff -q "$SCRATCH/r9-namespaces.out" tests/cases/s3-r9-namespaces.expected >/dev/null 2>&1; then
    ok "struct/enum/newtype/static/const/type namespace consumer"
else
    bad "struct/enum/newtype/static/const/type namespace consumer"
fi
if run_ir r9-trait-identity tests/r9/s3-r9-trait-identity.ore \
   && diff -q "$SCRATCH/r9-trait-identity.out" tests/r9/s3-r9-trait-identity.expected >/dev/null 2>&1; then
    ok "qualified trait identity reaches generic-bound consumer"
else
    bad "qualified trait identity reaches generic-bound consumer"
fi
if run_legacy r9-namespaces-legacy tests/cases/s3-r9-namespaces-legacy.ore \
   && diff -q "$SCRATCH/r9-namespaces-legacy.out" tests/cases/s3-r9-namespaces-legacy.expected >/dev/null 2>&1; then
    ok "namespace values and types reach legacy backend consumer"
else
    bad "namespace values and types reach legacy backend consumer"
fi

# B: alias spelling is syntax only; changing it must preserve the identity and
# behavior. The altered source lives only in the scratch directory.
mkdir -p "$SCRATCH/tests/cases"
cp -R tests/cases/modules "$SCRATCH/tests/cases/"
sed 's/as math;/as renamed;/; s/math::/renamed::/g' \
    tests/cases/s3-r9-modules.ore >"$SCRATCH/tests/cases/r9-alias-renamed.ore"
if run_ir r9-alias-original tests/cases/s3-r9-modules.ore \
   && run_ir r9-alias-renamed "$SCRATCH/tests/cases/r9-alias-renamed.ore" \
   && cmp -s "$SCRATCH/r9-alias-original.out" "$SCRATCH/r9-alias-renamed.out" \
   && cmp -s "$SCRATCH/r9-alias-original.s" "$SCRATCH/r9-alias-renamed.s"; then
    ok "alias rename preserves identity and emitted behavior"
else
    bad "alias rename preserves identity and emitted behavior"
fi

# C/I: relocating the same explicit module identity changes neither IR nor
# runtime result, even though the import path and source filename differ.
"$SCRATCH/obec-ir.bin" --dump-ir --noopt tests/cases/s3-r9-relocated-a.ore >"$SCRATCH/reloc-a.ir" 2>"$SCRATCH/reloc-a.err"
"$SCRATCH/obec-ir.bin" --dump-ir --noopt tests/cases/s3-r9-relocated-b.ore >"$SCRATCH/reloc-b.ir" 2>"$SCRATCH/reloc-b.err"
if cmp -s "$SCRATCH/reloc-a.ir" "$SCRATCH/reloc-b.ir" \
   && run_ir r9-reloc-a tests/cases/s3-r9-relocated-a.ore \
   && run_ir r9-reloc-b tests/cases/s3-r9-relocated-b.ore \
   && cmp -s "$SCRATCH/r9-reloc-a.out" "$SCRATCH/r9-reloc-b.out"; then
    ok "explicit ModuleId survives file relocation/path spelling"
else
    bad "explicit ModuleId survives file relocation/path spelling"
fi

# H/J: the semantic dump contains two distinct identity-derived call targets;
# the old human-readable Module__foo namespace is absent from the implementation.
"$SCRATCH/obec-ir.bin" --dump-ir --noopt tests/cases/s3-r9-collision.ore >"$SCRATCH/collision.ir" 2>"$SCRATCH/collision.ir.err"
identity_count=$(grep 'call __ore_fn_m' "$SCRATCH/collision.ir" | sed 's/.*call \([^ (]*\).*/\1/' | sort -u | wc -l | tr -d ' ')
if [ "$identity_count" -ge 2 ]; then
    ok "qualified calls carry distinct ModuleId/local DeclId identities"
else
    bad "qualified calls carry distinct ModuleId/local DeclId identities"
fi
if rg -n 'Module__' stdlib/front.ore stdlib/module.ore stdlib/lower.ore stdlib/ir.ore >/dev/null 2>&1; then
    bad "legacy Module__ spelling remains in semantic implementation"
else
    ok "no Module__ spelling is a semantic authority"
fi
if rg -q 'b_module_identity_fail' stdlib/lower.ore \
   && rg -q 'backend_module_identity_fail' stdlib/backend.ore \
   && rg -q 'backend_module_identity_type_fail' stdlib/backend.ore \
   && rg -q 'g_backend_identity_type_error' stdlib/backend.ore; then
    ok "impossible module identity reaches hard-failure sentinels"
else
    bad "impossible module identity reaches hard-failure sentinels"
fi

# D/E/F/G: the exact identity path still rejects private, duplicate, cyclic,
# and unknown qualified declarations.
for item in \
    "private tests/errors/s3-r9-private-module.ore" \
    "duplicate tests/errors/s3-r9-duplicate-identity.ore" \
    "cycle tests/errors/s3-r9-cycle.ore" \
    "unknown tests/errors/s3-r9-unknown-qualified.ore" \
    "private-type tests/errors/s3-r9-private-type.ore" \
    "private-value tests/errors/s3-r9-private-value.ore" \
    "impossible tests/errors/s3-r9-impossible-identity.ore"; do
    set -- $item
    if "$SCRATCH/obec-ir.bin" --backend reg "$2" >"$SCRATCH/negative-$1.out" 2>"$SCRATCH/negative-$1.err"; then
        bad "R9 $1 rejection"
    else
        ok "R9 $1 rejection"
    fi
done

if [ "$fails" -eq 0 ]; then
    printf 'S3 R9: PASS (%d checks)\n' "$passes"
    exit 0
fi
printf 'S3 R9: FAIL (%d failed, %d passed)\n' "$fails" "$passes"
exit 1
