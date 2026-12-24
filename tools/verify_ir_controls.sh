#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Isolate the driver's verifier mode from runtime return values; fail if the
# corpus reader accepts missing inputs, a silent parser, or the wrong receipt.
set -eu
driver=$1
# Some front-end include policies require explicit CWD-relative input paths.
d=$(mktemp -d .ore-ir-controls.XXXXXX)
trap 'rm -rf "$d"' EXIT
mkdir "$d/valid" "$d/invalid" "$d/empty"
echo 'fn main()->int { return 19; }' > "$d/valid/one.ore"
echo 'fn main()->int { return 23; }' > "$d/valid/two.ore"
sh tools/verify_ir_corpus.sh "$driver" "$d/valid"
echo 'fn main()->int { return not_a_defined_value; }' > "$d/invalid/bad.ore"
if sh tools/verify_ir_corpus.sh "$driver" "$d/invalid"; then exit 1; fi
if sh tools/verify_ir_corpus.sh "$driver" "$d/empty"; then exit 1; fi
for mode in silent wrong-path nonzero duplicate; do
    cat > "$d/fake" <<'STUB'
#!/bin/sh
case "$ORE_RECEIPT_MODE" in
  silent) :;;
  wrong-path) printf 'ORE-IR-VERIFIED other.ore\n';;
  nonzero) printf 'ORE-IR-VERIFIED %s\n' "$2"; exit 1;;
  duplicate) printf 'ORE-IR-VERIFIED %s\n' "$2" "$2";;
esac
STUB
    chmod +x "$d/fake"
    if ORE_RECEIPT_MODE=$mode sh tools/verify_ir_corpus.sh "$d/fake" "$d/valid"; then exit 1; fi
done
printf '%s\n' 'ORE-IR-CONTROLS-VERIFIED'
