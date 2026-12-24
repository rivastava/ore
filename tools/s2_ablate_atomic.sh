#!/bin/bash
# S2.6 ablation for Atomics and safe-sharing
set -u
cd "$(dirname "$0")/.."
echo "=== ATOMIC ordering ablation (Release load should be rejected, ablation accepts) ==="
echo "Correct (no ablation) should REJECT (GREEN):"
if python3 tools/s2_check.py tests/s2/atomic-release-load.ore 2> /tmp/atomic_rl_green.txt; then
  echo "FAIL: incorrectly accepted without ablation"
  cat /tmp/atomic_rl_green.txt
else
  echo "PASS: correctly rejected (GREEN)"
  cat /tmp/atomic_rl_green.txt
fi
echo "---"
echo "Ablated S2_DISABLE_ATOMIC=1 should ACCEPT (RED):"
if S2_DISABLE_ATOMIC=1 python3 tools/s2_check.py tests/s2/atomic-release-load.ore 2> /tmp/atomic_rl_red.txt; then
  echo "PASS: incorrectly accepted (RED, ablation works)"
else
  echo "FAIL: still rejected (ablation didn't work)"
  cat /tmp/atomic_rl_red.txt
fi
echo "Rust correct should REJECT:"
if ./target/debug/ore tests/s2/atomic-release-load.ore 2> /tmp/atomic_rl_rust_green.txt; then
  echo "FAIL Rust incorrectly accepted"
else
  echo "PASS Rust correctly rejected"
fi
echo "Rust ablated S2_DISABLE_ATOMIC=1 should ACCEPT:"
if S2_DISABLE_ATOMIC=1 ./target/debug/ore tests/s2/atomic-release-load.ore 2> /tmp/atomic_rl_rust_red.txt; then
  echo "PASS Rust ablated incorrectly accepted (RED)"
else
  echo "FAIL Rust still rejected"
fi

echo ""
echo "=== ATOMIC width ablation (unsupported width) ==="
echo "Correct should REJECT:"
if python3 tools/s2_check.py tests/s2/atomic-unsupported-width.ore 2> /tmp/atomic_uw_green.txt; then echo "FAIL"; else echo "PASS: correctly rejected (GREEN)"; cat /tmp/atomic_uw_green.txt; fi
echo "Ablated should ACCEPT:"
if S2_DISABLE_ATOMIC=1 python3 tools/s2_check.py tests/s2/atomic-unsupported-width.ore 2> /tmp/atomic_uw_red.txt; then echo "PASS: incorrectly accepted (RED)"; else echo "FAIL"; cat /tmp/atomic_uw_red.txt; fi

echo ""
echo "=== ATOMIC misaligned ablation ==="
echo "Correct should REJECT:"
python3 tools/s2_check.py tests/s2/atomic-misaligned.ore 2> /tmp/atomic_mis_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_ATOMIC=1 python3 tools/s2_check.py tests/s2/atomic-misaligned.ore 2> /tmp/atomic_mis_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"

echo ""
echo "=== ATOMIC shared-mut ablation ==="
echo "Correct should REJECT:"
python3 tools/s2_check.py tests/s2/atomic-shared-mut.ore 2> /tmp/atomic_sm_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_ATOMIC=1 python3 tools/s2_check.py tests/s2/atomic-shared-mut.ore 2> /tmp/atomic_sm_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"

echo ""
echo "=== ATOMIC fence Relaxed ablation (invalid fence) ==="
cat > /tmp/atomic_fence_bad.ore << 'EOF'
fn main() -> int {
    atomic_fence(Relaxed);
    return 0;
}
EOF
echo "Correct should REJECT (Relaxed fence invalid):"
python3 tools/s2_check.py /tmp/atomic_fence_bad.ore 2> /tmp/atomic_fence_green.txt && echo "FAIL" || echo "PASS correctly rejected"
echo "Ablated should ACCEPT:"
S2_DISABLE_ATOMIC=1 python3 tools/s2_check.py /tmp/atomic_fence_bad.ore 2> /tmp/atomic_fence_red.txt && echo "PASS ablated accepted (RED)" || echo "FAIL"
