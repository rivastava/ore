#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# check_graph_authority.sh — M12.3R.2 architectural lock
# Ensures construction emitters are Graph-authoritative, not Machine-authoritative.
# Forbidden: m.iv[ in emit_*_graph functions, except explicitly approved metadata.
set -u
cd "$(dirname "$0")/.." || exit 1
FILE="stdlib/machine.ore"
# Approved metadata fields that may still read from Machine (realization, not construction semantics)
ALLOWED="K_TASK_AB|K_TASK_ARGC|build_qemu|task_name|task_entry|task_argv|ramdisk|build_compiler|build_backend|build_kernel|build_runtime|build_loader|build_assembler|boot_order"
# Extract emit_*_graph functions and check for m.iv[
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
# Find lines in emit_*_graph functions that contain m.iv[
awk '
/fn emit_pagetables_graph|fn emit_task_bindings_graph|fn emit_plan_graph/ {in_graph=1}
in_graph && /m\.iv\[/ {print NR": "$0}
in_graph && /^}/ {if (NR>0) in_graph=0}
' "$FILE" > "$TMP"
if [ -s "$TMP" ]; then
    echo "GRAPH-AUTHORITY-CHECK: found forbidden m.iv[ in Graph emitters:" >&2
    cat "$TMP" >&2
    echo "Allowed metadata fields: $ALLOWED" >&2
    # Check if any forbidden line is not in allowed list
    if grep -vE "$ALLOWED" "$TMP" | grep -q "m\.iv\["; then
        echo "FAIL: construction functions still read Machine.iv for semantic facts" >&2
        exit 1
    else
        echo "PASS: only allowed metadata reads remain" >&2
    fi
else
    echo "GRAPH-AUTHORITY-CHECK: PASS — no m.iv[ in Graph emitters"
fi
# complete artifact path — image.ore must not read Machine dump for semantic fields
# It must only consume ConstructionPlan (plan.*) + artifact content inputs
if grep -q 'get_key(plan, "memory_' stdlib/image.ore; then
    echo "FAIL: image.ore still reads Machine dump memory_* via ConstructionPlan" >&2
    grep -n 'get_key(plan, "memory_' stdlib/image.ore >&2
    exit 1
fi
if grep -q 'get_key(plan, "device_uart_base"' stdlib/image.ore; then
    echo "FAIL: image.ore still reads dump device_uart_base (use plan.device.uart_base)" >&2
    exit 1
fi
if grep -q 'get_key(plan, "task_argc"' stdlib/image.ore; then
    echo "FAIL: image.ore still reads dump task_argc (use plan.task.argc)" >&2
    exit 1
fi
echo "GRAPH-AUTHORITY-CHECK: PASS — image.ore consumes only ConstructionPlan for semantic fields"
exit 0
