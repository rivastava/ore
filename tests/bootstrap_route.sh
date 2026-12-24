#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Portable transport regression. The fake commands record who was selected,
# not whether they can compile or link a real AArch64 program.
set -eu
base=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/ore-bootstrap-route.XXXXXX")
trap 'rm -rf "$work"' EXIT
root="$work/project with spaces"
mkdir -p "$root/tools" "$root/seed" "$root/target/release" "$root/tests/cases" "$root/bin" "$work/tmp with spaces"
cp "$base/tools/bootstrap" "$root/tools/bootstrap"
export TRACE="$work/trace" TMPDIR="$work/tmp with spaces" PATH="$root/bin:$PATH"
cat > "$root/bin/xcrun" <<'STUB'
#!/bin/sh
printf '%s\n' '/fixture/sdk'
STUB
cat > "$root/bin/as" <<'STUB'
#!/bin/sh
case "$5" in tools/free_raw_host.s|tools/vfs_host.s) : > "$4" ;; *) echo HOST_AS_FOR_GENERATED >> "$TRACE"; exit 1 ;; esac
STUB
cat > "$root/bin/ld" <<'STUB'
#!/bin/sh
echo DIRECT_LD >> "$TRACE"; exit 1
STUB
cat > "$root/target/release/ore" <<'STUB'
#!/bin/sh
echo RUST_STAGE_ZERO >> "$TRACE"; exit 1
STUB
chmod +x "$root/target/release/ore" "$root/bin/as" "$root/bin/ld" "$root/bin/xcrun"
reject() { if "$@" >"$work/log" 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi; }
: > "$TRACE"
reject "$root/tools/bootstrap" --no-machine-loop
[ ! -s "$TRACE" ] && [ ! -e "$root/seed/obecir" ] || exit 1
grep -q 'no implicit reference compiler fallback' "$work/log"
reject "$root/tools/bootstrap" --recover-historical-seed
grep -Fxq RUST_STAGE_ZERO "$TRACE"
printf '#!/bin/sh\nexit 1\n' > "$root/seed/obecir"
chmod +x "$root/seed/obecir"
cp "$root/seed/obecir" "$work/expected"
: > "$TRACE"
reject "$root/tools/bootstrap" --recover-historical-seed
[ ! -s "$TRACE" ] && cmp "$root/seed/obecir" "$work/expected" || exit 1
[ ! -e "$root/seed/SHA256SUMS" ] || exit 1
# Successful seed front end, ORE object rejection. No generated assembly may
# reach host as/ld, the ORE link driver, or the historical reference compiler.
cat > "$root/seed/obecir" <<'STUB'
#!/bin/sh
echo assembly
STUB
cat > "$root/tools/ore.sh" <<'STUB'
#!/bin/sh
for out in "$@"; do :; done
echo assembly > "$out"
STUB
cat > "$root/tools/obj_ore.sh" <<'STUB'
#!/bin/sh
[ "$#" = 2 ] && [ -s "$1" ] || exit 1
printf 'ORE_OBJECT %s\n' "${1##*/}" >> "$TRACE"
[ "${ALLOW_OBJECT:-}" = 1 ] || exit 1
printf 'object\n' > "$2"
STUB
cat > "$root/tools/ore_link.sh" <<'STUB'
#!/bin/sh
[ "$#" = 9 ] && [ "$1:$2:$3:$5:$7" = "-e:start:-s:-s:-o" ] &&
    [ -f "$4" ] && [ -f "$6" ] && [ -s "$9" ] || { echo INVALID_LINK_ARGS >> "$TRACE"; exit 1; }
printf 'ORE_LINK %s\n' "${9##*/}" >> "$TRACE"
exit 1
STUB
chmod +x "$root/tools/ore.sh" "$root/tools/obj_ore.sh" "$root/tools/ore_link.sh"
: > "$TRACE"
reject "$root/tools/bootstrap" --no-machine-loop
grep -Fxq 'ORE_OBJECT orec.s' "$TRACE"
grep -Fxq 'ORE_OBJECT obecir1.s' "$TRACE"
grep -Fxq 'ORE_OBJECT verif.s' "$TRACE"
if grep -Ev '^ORE_OBJECT ' "$TRACE"; then exit 1; fi
: > "$TRACE"
export ALLOW_OBJECT=1
reject "$root/tools/bootstrap" --no-machine-loop
grep -Fxq 'ORE_LINK orec.o' "$TRACE"
grep -Fxq 'ORE_LINK obecir1.o' "$TRACE"
grep -Fxq 'ORE_LINK verif.o' "$TRACE"
if grep -Ev '^ORE_(LINK|OBJECT) ' "$TRACE"; then exit 1; fi
echo "Bootstrap dispatch: missing/failed seed and object/link rejection paths passed."
