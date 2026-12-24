#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Portable custody-unit tests only. No native seed or machine is fabricated.
set -eu
cd "$(dirname "$0")/.."; checker="$PWD/tools/check_assembler_seed.sh"
t=$(mktemp -d "${TMPDIR:-/tmp}/oreasm-custody.XXXXXX");trap 'rm -rf "$t"' EXIT
printf 'opaque custody fixture\n' > "$t/image"; chmod u+x "$t/image"
sum=$(shasum -a 256 < "$t/image"); sum=${sum%% *}
other=0000000000000000000000000000000000000000000000000000000000000000
{
  echo OREASM-SEED-V1; echo target=darwin-arm64
  for f in predecessor compiler linker source_tree assembly stage1_object stage2_object binary; do echo "$f=$sum"; done
} > "$t/receipt"
"$checker" "$t/image" "$t/receipt"
if "$checker" "$t/missing" "$t/receipt" 2>/dev/null;then exit 1;fi
sed "s/^stage2_object=.*/stage2_object=$other/" "$t/receipt" > "$t/diverge"
if "$checker" "$t/image" "$t/diverge" 2>/dev/null;then exit 1;fi
sed '/^source_tree=/d' "$t/receipt" > "$t/malformed"
if "$checker" "$t/image" "$t/malformed" 2>/dev/null;then exit 1;fi
cp "$t/receipt" "$t/extra";printf 'junk' >> "$t/extra"
if "$checker" "$t/image" "$t/extra" 2>/dev/null;then exit 1;fi
ln -s "$t/image" "$t/alias"
if "$checker" "$t/alias" "$t/receipt" 2>/dev/null;then exit 1;fi
printf 'changed\n' >> "$t/image"
if "$checker" "$t/image" "$t/receipt" 2>/dev/null;then exit 1;fi
echo 'assembler custody: 7 cases passed (no native execution)'
