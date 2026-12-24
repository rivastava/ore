#!/bin/bash
# S2.4 ablation for region/arena and resource handles
# Each ablation weakens one guard and shows the gate goes RED (incorrectly accepts), then restores to GREEN.
set -u
cd "$(dirname "$0")/.."
echo "=== REGION ablation (arena-use-after-destroy) ==="
echo "Correct (no ablation) should REJECT (GREEN):"
if python3 tools/s2_check.py tests/s2/arena-use-after-destroy.ore 2> /tmp/region_green.txt; then
  echo "FAIL: incorrectly accepted without ablation"
  cat /tmp/region_green.txt
else
  echo "PASS: correctly rejected (GREEN)"
  cat /tmp/region_green.txt
fi
echo "---"
echo "Ablated S2_DISABLE_REGION=1 should ACCEPT (RED):"
if S2_DISABLE_REGION=1 python3 tools/s2_check.py tests/s2/arena-use-after-destroy.ore 2> /tmp/region_red.txt; then
  echo "PASS: incorrectly accepted (RED, ablation works)"
else
  echo "FAIL: still rejected (ablation didn't work)"
  cat /tmp/region_red.txt
fi
echo "Rust check (no ablation) should REJECT:"
if ./target/debug/ore tests/s2/arena-use-after-destroy.ore 2> /tmp/region_rust_green.txt; then
  echo "FAIL Rust incorrectly accepted"
else
  echo "PASS Rust correctly rejected"
fi
echo "Rust ablated S2_DISABLE_REGION=1 should ACCEPT:"
if S2_DISABLE_REGION=1 ./target/debug/ore tests/s2/arena-use-after-destroy.ore 2> /tmp/region_rust_red.txt; then
  echo "PASS Rust ablated incorrectly accepted (RED)"
else
  echo "FAIL Rust still rejected"
fi

echo ""
echo "=== RESOURCE ablation (opaque-field) ==="
echo "Correct should REJECT:"
if python3 tools/s2_check.py tests/s2/opaque-field.ore 2> /tmp/resource_green.txt; then
  echo "FAIL"
else
  echo "PASS: correctly rejected (GREEN)"
  cat /tmp/resource_green.txt
fi
echo "Ablated S2_DISABLE_RESOURCE=1 should ACCEPT:"
if S2_DISABLE_RESOURCE=1 python3 tools/s2_check.py tests/s2/opaque-field.ore 2> /tmp/resource_red.txt; then
  echo "PASS: incorrectly accepted (RED)"
else
  echo "FAIL"
  cat /tmp/resource_red.txt
fi
echo "Rust correct should REJECT:"
if ./target/debug/ore tests/s2/opaque-field.ore 2> /tmp/resource_rust_green.txt; then
  echo "FAIL Rust incorrectly accepted"
else
  echo "PASS Rust correctly rejected"
fi
echo "Rust ablated should ACCEPT:"
if S2_DISABLE_RESOURCE=1 ./target/debug/ore tests/s2/opaque-field.ore 2> /tmp/resource_rust_red.txt; then
  echo "PASS Rust ablated incorrectly accepted (RED)"
else
  echo "FAIL Rust still rejected"
fi

echo ""
echo "=== CROSS-ARENA ablation ==="
echo "Correct should REJECT:"
python3 tools/s2_check.py tests/s2/cross-arena.ore 2> /tmp/cross_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_REGION=1 python3 tools/s2_check.py tests/s2/cross-arena.ore 2> /tmp/cross_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"

echo ""
echo "=== DOUBLE-CLOSE ablation ==="
echo "Correct should REJECT:"
python3 tools/s2_check.py tests/s2/double-close.ore 2> /tmp/dc_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_RESOURCE=1 python3 tools/s2_check.py tests/s2/double-close.ore 2> /tmp/dc_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"
