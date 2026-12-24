#!/bin/bash
# S2.5 ablation for Cap and volatile
set -u
cd "$(dirname "$0")/.."
echo "=== CAP ablation (forged) ==="
echo "Correct should REJECT:"
if python3 tools/s2_check.py tests/s2/cap-forged-int.ore 2> /tmp/cap_green.txt; then
  echo "FAIL"
else
  echo "PASS: correctly rejected (GREEN)"
  cat /tmp/cap_green.txt
fi
echo "Ablated S2_DISABLE_CAP=1 should ACCEPT:"
if S2_DISABLE_CAP=1 python3 tools/s2_check.py tests/s2/cap-forged-int.ore 2> /tmp/cap_red.txt; then
  echo "PASS: incorrectly accepted (RED)"
else
  echo "FAIL"
  cat /tmp/cap_red.txt
fi
echo "Rust correct should REJECT:"
if ./target/debug/ore tests/s2/cap-forged-int.ore 2> /tmp/cap_rust_green.txt; then
  echo "FAIL Rust incorrectly accepted"
else
  echo "PASS Rust correctly rejected"
fi
echo "Rust ablated should ACCEPT:"
if S2_DISABLE_CAP=1 ./target/debug/ore tests/s2/cap-forged-int.ore 2> /tmp/cap_rust_red.txt; then
  echo "PASS Rust ablated incorrectly accepted (RED)"
else
  echo "FAIL Rust still rejected"
fi

echo ""
echo "=== CAP amplification ablation ==="
echo "Correct should REJECT:"
python3 tools/s2_check.py tests/s2/cap-amplification.ore 2> /tmp/cap_amp_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_CAP=1 python3 tools/s2_check.py tests/s2/cap-amplification.ore 2> /tmp/cap_amp_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"

echo ""
echo "=== CAP volatile ablation ==="
echo "Correct should REJECT (volatile without cap):"
python3 tools/s2_check.py tests/s2/cap-missing.ore 2> /tmp/cap_vol_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated S2_DISABLE_CAP=1 should ACCEPT:"
S2_DISABLE_CAP=1 python3 tools/s2_check.py tests/s2/cap-missing.ore 2> /tmp/cap_vol_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"
echo "Ablated S2_DISABLE_VOLATILE=1 correctly still REJECTS (cap still required):"
S2_DISABLE_VOLATILE=1 python3 tools/s2_check.py tests/s2/cap-missing.ore 2> /tmp/cap_vol2_red.txt && echo "FAIL should still reject" || echo "PASS correctly still rejected (cap still required)"
