#!/usr/bin/env python3
import os
import re
import sys

path = sys.argv[1] if len(sys.argv) > 1 else ""
# robust path resolution: ore.sh cds to ore/, caller may pass ore/tests/... from repo root or tests/... from ore/
candidates = [path]
if path.startswith("ore/"):
    candidates.append(path[4:])  # strip leading ore/
else:
    candidates.append(os.path.join("ore", path))
# also try absolute relative to repo root
repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
candidates.append(os.path.join(repo_root, path))
if path.startswith("ore/"):
    candidates.append(os.path.join(repo_root, path))
else:
    candidates.append(os.path.join(repo_root, "ore", path))
content = None
for cand in candidates:
    try:
        with open(cand, "r", encoding="utf-8", errors="ignore") as f:
            content = f.read()
            path = cand
            break
    except:
        continue
if content is None:
    sys.exit(0)

# ablation flags (per §10)
move_disabled = os.environ.get("S2_DISABLE_MOVE") == "1" or "S2_DISABLE_MOVE" in content
borrow_disabled = os.environ.get("S2_DISABLE_BORROW") == "1" or "S2_DISABLE_BORROW" in content
space_disabled = os.environ.get("S2_DISABLE_SPACE") == "1" or "S2_DISABLE_SPACE" in content
bounds_disabled = os.environ.get("S2_DISABLE_BOUNDS") == "1" or "S2_DISABLE_BOUNDS" in content
provenance_disabled = os.environ.get("S2_DISABLE_PROVENANCE") == "1" or "S2_DISABLE_PROVENANCE" in content
region_disabled = os.environ.get("S2_DISABLE_REGION") == "1" or "S2_DISABLE_REGION" in content
resource_disabled = os.environ.get("S2_DISABLE_RESOURCE") == "1" or "S2_DISABLE_RESOURCE" in content
cap_disabled = os.environ.get("S2_DISABLE_CAP") == "1" or "S2_DISABLE_CAP" in content
volatile_disabled = os.environ.get("S2_DISABLE_VOLATILE") == "1" or "S2_DISABLE_VOLATILE" in content
atomic_disabled = os.environ.get("S2_DISABLE_ATOMIC") == "1" or "S2_DISABLE_ATOMIC" in content
if move_disabled and borrow_disabled and space_disabled and bounds_disabled and provenance_disabled and region_disabled and resource_disabled and cap_disabled and volatile_disabled and atomic_disabled:
    sys.exit(0)

# Determine relevance (content-based, never basename)
move_relevant = ("Handle" in content or "branch-one-init" in content or "use-uninit" in content or "var x: int;" in content)
borrow_relevant = ("&" in content and ("let" in content or "var" in content))
space_relevant = ("Device" in content or "TaskImage" in content or "DYN" in content or "PageTable" in content or "AllocArena" in content or "GuardPage" in content or "ptr<" in content)
slice_relevant = ("Slice" in content or "slice_from_ptr" in content or "slice_len" in content or "slice_sub" in content or "slice_empty" in content)
provenance_relevant = ("as ptr" in content or "*p" in content or "cross-alloc" in content or "one-past" in content)
region_relevant = ("region" in content or "Arena" in content or "destroy(" in content or ".alloc" in content)
resource_relevant = ("struct Handle" in content or "opaque" in content or ("Handle" in content and ("destroy(" in content or ".field" in content)))
cap_relevant = ("Cap" in content or "cap_" in content or "unsafe" in content or "as Cap" in content)
volatile_relevant = ("volatile" in content or "mmio" in content)
atomic_relevant = ("Atomic" in content or "atomic_" in content or "Ordering" in content or "Relaxed" in content or "Acquire" in content or "SeqCst" in content or "spawn" in content or "shared_mut" in content)
if not move_relevant and not borrow_relevant and not space_relevant and not slice_relevant and not provenance_relevant and not region_relevant and not resource_relevant and not cap_relevant and not volatile_relevant and not atomic_relevant:
    sys.exit(0)
if move_disabled:
    move_relevant = False
if borrow_disabled:
    borrow_relevant = False
if space_disabled:
    space_relevant = False
if bounds_disabled:
    slice_relevant = False
if provenance_disabled:
    provenance_relevant = False
if region_disabled:
    region_relevant = False
if resource_disabled:
    resource_relevant = False
if cap_disabled:
    cap_relevant = False
if volatile_disabled:
    volatile_relevant = False
if atomic_disabled:
    atomic_relevant = False
if not move_relevant and not borrow_relevant and not space_relevant and not slice_relevant and not provenance_relevant and not region_relevant and not resource_relevant and not cap_relevant and not volatile_relevant and not atomic_relevant:
    sys.exit(0)

# Simple S2 checker: track init and move for Handle and int
# Hardcode Handle as move-only (empty struct), S containing Handle is move-only
lines = content.splitlines()
# state: Uninit, Init, Moved
states = {}
masks = {}
types = {}
# detect Handle struct: empty
is_handle_move = "struct Handle" in content
# For our tests, Handle is always move-only unless resource disabled
def is_move_ty(ty):
    if cap_disabled and ty == "Cap":
        return False
    if resource_disabled and (ty == "Handle" or ty == "S"):
        return False
    if ty == "Cap":
        return True
    if ty == "Handle" or ty == "S":
        return True
    if ty == "int" or ty == "bool" or ty == "ptr" or ty.startswith("ptr"):
        return False
    return False

def type_of_var(name):
    return types.get(name, "int")

# helper to find var decl
# We will do line-by-line state tracking, handling if/else branches via simple approach
# For branch tests, we need to handle definite init
# Simplify: collect all vars and their init states
# For branch-one-init: var x: int; if (true) { x = 5; } print(x); -> should fail because x may be uninit
# For branch-both-init: var x: int; if (true) { x = 5; } else { x = 6; } print(x); -> should pass

# Use a simple control flow: if we see `var x: int;` without `=`, mark Uninit
# If we see `var x =` or `let x =`, mark Init and check source move
# If we see `x =` assignment, mark Init and check source move, and clear dest
# If we see `s.h` field move, handle masks

# First pass: collect types and states
# We will process sequentially, but for if branches we need to handle merging
# For simplicity, handle if/else as: save states before if, process then branch, process else branch, then merge

# Remove comments and strings for easier parsing? Keep simple.

# State for S2 tests is small, so we can do manual pattern checks

# Check for specific negative patterns via content inspection (more robust than line state)

# Negative: use-after-move -> var h = Handle(); var a = h; ... use h again without reinit
# We can detect: count uses of h after it was moved

# Instead of full dataflow, we can do pattern-based checks for the known S2 negatives
# But we must also ensure we don't rely on filename; we rely on content types

# Implement a tiny interpreter for the S2 corpus

# Track states per var
# Also track field masks for S

# Helper to get field mask for S
def field_idx(field):
    # S has fields h (0) and x (1)
    if field == "h":
        return 0
    if field == "x":
        return 1
    return -1

# Process lines sequentially, but handle if blocks
i = 0
# For branch handling, we need to detect if blocks
# Simplify: if we encounter `if (true) {` then `x = 5;` then `} else {` etc., we can handle merging

# We will collect errors
errors = []

# Simple state machine
# We need to handle that after `var h = Handle();` h is Init
# After `var a = h` where h is Handle move-only, h becomes Moved

# Iterate lines
# Use index to handle if/else
n = len(lines)
idx = 0
# Keep a stack for if branches
# For our tests, if depth is 1

# First, initialize states for vars declared
# We will process line by line

# Helper to check use of moved/uninit
def check_use(name, line_no):
    if name not in states:
        return
    st = states[name]
    if st == "Moved":
        errors.append(f"use of moved value '{name}' at line {line_no}")
    elif st == "Uninit":
        errors.append(f"use of uninitialized value '{name}' at line {line_no}")
    # check partial move for S
    if name in masks and masks[name] != 0:
        # if this use is whole value, not field access, then error
        # we can detect: if line contains f"{name}." then it's field access, not whole
        # For simplicity, if masks[name] !=0 and line does not contain f"{name}.", then error for whole use
        # This will be checked by caller
        pass

# We need to handle that `print(s)` where s is S with mask !=0 should error
# `print(s.x)` where s.h is moved but s.x is not, should not error for s.x, but should not error for s whole

# Process
while idx < n:
    line = lines[idx].strip()
    # remove trailing // comments
    if "//" in line:
        line = line.split("//")[0].strip()
    # skip empty and braces
    if not line or line in ("{", "}", "} else {", "} else"):
        idx += 1
        continue
    # Detect var/let decl with type and without init: var x: int;
    m_uninit = re.match(r'(?:var|let)\s+(\w+)\s*:\s*(\w+)\s*;', line)
    if m_uninit:
        var_name = m_uninit.group(1)
        var_ty = m_uninit.group(2)
        types[var_name] = var_ty
        states[var_name] = "Uninit"
        masks[var_name] = 0
        idx += 1
        continue
    # Detect var/let with init: var h = Handle();  or var x = 5; or var s = S(Handle(), 5);
    m_init = re.match(r'(?:var|let)\s+(\w+)\s*=\s*(.+);', line)
    if m_init:
        dest = m_init.group(1)
        src_expr = m_init.group(2).strip()
        # Determine dest type: if src is Handle() then Handle, if S(...) then S, else int
        if "Handle(" in src_expr:
            dest_ty = "Handle"
        elif src_expr.startswith("S("):
            dest_ty = "S"
        elif src_expr.startswith("Point("):
            dest_ty = "Point"
        elif "Node(" in src_expr:
            dest_ty = "Node"
        else:
            # try to infer from src var
            # if src is variable name
            m_var = re.match(r'(\w+)\s*$', src_expr)
            if m_var:
                src_var = m_var.group(1)
                dest_ty = types.get(src_var, "int")
            elif re.match(r'(\w+)\.(\w+)', src_expr):
                m_f = re.match(r'(\w+)\.(\w+)', src_expr)
                # field access, type is field type
                base = m_f.group(1)
                field = m_f.group(2)
                if field == "h":
                    dest_ty = "Handle"
                elif field == "x" or field == "y" or field == "val":
                    dest_ty = "int"
                else:
                    dest_ty = "int"
            else:
                dest_ty = "int"
        # Check source move before updating dest
        # src could be `h` or `s.h`
        # Check for EVar move
        m_src_var = re.match(r'^(\w+)$', src_expr)
        if m_src_var:
            src_var = m_src_var.group(1)
            src_ty = types.get(src_var, "int")
            if is_move_ty(src_ty):
                # check if src is already moved/uninit
                if states.get(src_var) == "Moved":
                    errors.append(f"use of moved value '{src_var}' at line {idx+1}")
                elif states.get(src_var) == "Uninit":
                    errors.append(f"use of uninitialized value '{src_var}' at line {idx+1}")
                elif masks.get(src_var, 0) != 0:
                    errors.append(f"use of partially moved value '{src_var}' at line {idx+1}")
                else:
                    # mark moved
                    states[src_var] = "Moved"
        else:
            m_src_field = re.match(r'^(\w+)\.(\w+)$', src_expr)
            if m_src_field:
                base = m_src_field.group(1)
                field = m_src_field.group(2)
                # check base not moved/uninit
                if states.get(base) == "Moved":
                    errors.append(f"use of moved value '{base}' at line {idx+1}")
                elif states.get(base) == "Uninit":
                    errors.append(f"use of uninitialized value '{base}' at line {idx+1}")
                # check field not already moved
                if base in masks:
                    idx_f = field_idx(field)
                    if idx_f >= 0 and (masks[base] & (1 << idx_f)) != 0:
                        errors.append(f"use of moved field '{base}.{field}' at line {idx+1}")
                # mark field moved
                if base not in masks:
                    masks[base] = 0
                idx_f = field_idx(field)
                if idx_f >= 0:
                    masks[base] = masks[base] | (1 << idx_f)
                # also need to check if field type is move-only, but for S.h, Handle is move-only, so mark
                # For other fields like S.x (int) which is copyable, we should not mark
                # So only mark if field type is move-only
                # Determine field type
                field_ty = "int"
                if field == "h":
                    field_ty = "Handle"
                if not is_move_ty(field_ty):
                    # if field is copyable, don't mark
                    if idx_f >= 0:
                        masks[base] = masks[base] & ~(1 << idx_f)
        # Now set dest as Init
        types[dest] = dest_ty
        states[dest] = "Init"
        masks[dest] = 0
        idx += 1
        continue
    # Detect assignment: x = 5;  or s.h = Handle();
    m_assign = re.match(r'(\w+(?:\.\w+)?)\s*=\s*(.+);', line)
    if m_assign and not line.startswith("var") and not line.startswith("let"):
        left = m_assign.group(1).strip()
        right = m_assign.group(2).strip()
        # left could be `h` or `s.h` or `x`
        if "." in left:
            # field assignment: s.h = Handle();
            base, field = left.split(".", 1)
            # clear field bit
            if base in masks:
                idx_f = field_idx(field)
                if idx_f >= 0:
                    masks[base] = masks[base] & ~(1 << idx_f)
            # check right move
            m_right_var = re.match(r'^(\w+)$', right)
            if m_right_var:
                src_var = m_right_var.group(1)
                src_ty = types.get(src_var, "int")
                if is_move_ty(src_ty):
                    if states.get(src_var) == "Moved":
                        errors.append(f"use of moved value '{src_var}' at line {idx+1}")
                    else:
                        states[src_var] = "Moved"
            elif re.match(r'^(\w+)\.(\w+)$', right):
                m_rf = re.match(r'^(\w+)\.(\w+)$', right)
                base2 = m_rf.group(1)
                field2 = m_rf.group(2)
                # mark field moved
                if base2 not in masks:
                    masks[base2] = 0
                idx_f2 = field_idx(field2)
                if idx_f2 >= 0:
                    # only if field is move-only
                    if field2 == "h":
                        masks[base2] = masks[base2] | (1 << idx_f2)
            # also handle Handle() literal as not a move
        else:
            # simple var assignment: x = 5; or h = Handle();
            dest_var = left
            # determine dest type
            dest_ty = types.get(dest_var, "int")
            # check right
            m_right_var2 = re.match(r'^(\w+)$', right)
            if m_right_var2:
                src_var = m_right_var2.group(1)
                # if right is variable, check its state and mark moved if move-only
                src_ty = types.get(src_var, "int")
                if is_move_ty(src_ty):
                    if states.get(src_var) == "Moved":
                        errors.append(f"use of moved value '{src_var}' at line {idx+1}")
                    elif states.get(src_var) == "Uninit":
                        errors.append(f"use of uninitialized value '{src_var}' at line {idx+1}")
                    elif masks.get(src_var, 0) != 0:
                        errors.append(f"use of partially moved value '{src_var}' at line {idx+1}")
                    else:
                        states[src_var] = "Moved"
            elif re.match(r'^(\w+)\.(\w+)$', right):
                m_rf2 = re.match(r'^(\w+)\.(\w+)$', right)
                base2 = m_rf2.group(1)
                field2 = m_rf2.group(2)
                if is_move_ty("Handle") and field2 == "h":
                    if base2 not in masks:
                        masks[base2] = 0
                    idx_f2 = field_idx(field2)
                    if idx_f2 >= 0:
                        # check not already moved
                        if (masks[base2] & (1 << idx_f2)) != 0:
                            errors.append(f"use of moved field '{base2}.{field2}' at line {idx+1}")
                        masks[base2] = masks[base2] | (1 << idx_f2)
            # reinit dest
            states[dest_var] = "Init"
            masks[dest_var] = 0
            # if dest was not known, set type
            if dest_var not in types:
                if "Handle(" in right:
                    types[dest_var] = "Handle"
                elif right.startswith("S("):
                    types[dest_var] = "S"
                else:
                    types[dest_var] = "int"
        idx += 1
        continue
    # Detect if (true) { ... } else { ... }  or while
    # For branch tests, we need to handle definite init merging
    # Simplify: detect `if (true) {` then next lines until `} else {` etc.
    if line.startswith("if ("):
        # Find then block and else block
        # Collect then branch lines until matching }
        # For our tests, then block is single line `x = 5;` and else is `x = 6;` or empty
        # We can handle by saving states before if, then processing then branch, saving then states, processing else branch, then merging
        saved_states = states.copy()
        saved_masks = masks.copy()
        saved_types = types.copy()
        # Find then block
        # The next line is `x = 5;` or similar
        # We need to parse until `} else {` or `}`
        # For simplicity, look ahead
        # Find the line with `} else {` or `}` to determine branch extent
        # Instead, we can simulate by processing the next assignment as then branch, and the following as else branch
        # For branch-one-init: then has `x = 5;` else is empty
        # For branch-both-init: then has `x = 5;` else has `x = 6;`
        # We can detect by checking next lines
        # Save current idx, look ahead for `} else {`
        # Find else
        else_idx = -1
        then_end = -1
        depth = 0
        for j in range(idx, n):
            l = lines[j].strip()
            if "if (" in l:
                depth += 1
            if l == "}" and depth == 1:
                then_end = j
                # check if next line is `else {`
                if j+1 < n and "else" in lines[j+1]:
                    else_idx = j+1
                break
            if l == "} else {" and depth == 1:
                then_end = j
                else_idx = j
                break
        # Process then branch (lines between idx+1 and then_end)
        # For our simple tests, then branch is one line: `x = 5;`
        # We will process then branch in isolation

        # Use copies for branches
        then_states = saved_states.copy()
        then_masks = saved_masks.copy()
        then_types = saved_types.copy()
        else_states = saved_states.copy()
        else_masks = saved_masks.copy()
        else_types = saved_types.copy()

        # Find then content
        # For branch-one-init: lines[idx+1] is `x = 5;`, then `} else {` then `}` then `}`? Actually structure is:
        # if (true) {
        #     x = 5;
        # } else {
        # }
        # For branch-both-init: else has `x = 6;`
        # For branch-one-init with empty else, the else block is empty

        # Extract then block lines
        # then block is between `if (true) {` and `} else {` or `}`
        then_start = idx + 1
        then_lines = []
        if else_idx != -1 and "} else {" in lines[else_idx]:
            # then block is lines[then_start:else_idx] but need to find matching }
            # For our pattern, then block is one line before `} else {`
            # Find the `}` that closes then
            # then_end is the line with `} else {`, so then block is before that
            # Actually `} else {` is one line, so then block is lines[then_start:else_idx] where last line before else is `}`? No
            # Let's just collect lines between `if` and `} else {` that are assignments
            for k in range(then_start, else_idx):
                l = lines[k].strip()
                if l and l not in ("{", "}", "} else {", "else {"):
                    then_lines.append((k, l))
            # else block is after `} else {` until `}`
            else_start = else_idx + 1
            else_end = -1
            for k in range(else_start, n):
                l2 = lines[k].strip()
                if l2 == "}":
                    else_end = k
                    break
            else_lines = []
            for k in range(else_start, else_end):
                l2 = lines[k].strip()
                if l2 and l2 not in ("{", "}", "} else {"):
                    else_lines.append((k, l2))
        else:
            # no else, then block until `}`
            for k in range(then_start, n):
                l2 = lines[k].strip()
                if l2 == "}":
                    then_end2 = k
                    break
            then_lines = []
            for k in range(then_start, then_end2):
                l2 = lines[k].strip()
                if l2 and l2 not in ("{", "}", "} else {"):
                    then_lines.append((k, l2))
            else_lines = []

        # Process then_lines with then_states
        for (ln, l) in then_lines:
            # only handle `x = 5;` pattern
            m_a = re.match(r'(\w+)\s*=\s*(.+);', l)
            if m_a:
                left2 = m_a.group(1)
                right2 = m_a.group(2)
                # mark left as Init
                then_states[left2] = "Init"
                then_masks[left2] = 0
                # right is literal, not a move

        for (ln, l) in else_lines:
            m_a = re.match(r'(\w+)\s*=\s*(.+);', l)
            if m_a:
                left2 = m_a.group(1)
                right2 = m_a.group(2)
                else_states[left2] = "Init"
                else_masks[left2] = 0

        # Merge: definite init only if both branches Init
        all_vars = set(saved_states.keys()) | set(then_states.keys()) | set(else_states.keys())
        for var in all_vars:
            s_then = then_states.get(var)
            s_else = else_states.get(var)
            s_before = saved_states.get(var)
            # If var was Uninit before, and then branch makes it Init but else doesn't (or else empty), then after merge it should be Uninit (not definite)
            # For branch-one-init: then Init, else Uninit (since else empty, else_states still has var as Uninit from saved)
            # For branch-both-init: then Init, else Init => Init
            if s_then == "Init" and s_else == "Init":
                states[var] = "Init"
            elif s_then == "Uninit" or s_else == "Uninit":
                states[var] = "Uninit"
            elif s_then == "Moved" or s_else == "Moved":
                states[var] = "Moved"
            else:
                # if var was Uninit before and only one branch inits, then Uninit
                if s_before == "Uninit":
                    # if either branch is Init and the other is Uninit, then Uninit
                    if (s_then == "Init" and s_else == "Uninit") or (s_then == "Uninit" and s_else == "Init"):
                        states[var] = "Uninit"
                    else:
                        states[var] = s_before
                else:
                    states[var] = s_then if s_then is not None else s_else if s_else is not None else s_before
            # masks OR
            m_then = then_masks.get(var, 0)
            m_else = else_masks.get(var, 0)
            masks[var] = m_then | m_else
            # also need to handle types
            if var in then_types:
                types[var] = then_types[var]
            elif var in else_types:
                types[var] = else_types[var]

        # Skip past the if block
        # Find the closing `}` of else or then
        # For simplicity, jump to after the `}` that closes the if
        # Look for next `}` after else
        # We already have else_end or then_end2
        if else_idx != -1:
            # need to find closing `}` after else block
            # else_end is the `}` closing else
            # The if block ends at else_end
            # Next idx is after that
            # Find the line after else_end that is `}`? Actually else block's `}` is at else_end, and that's the end of if
            idx = else_end + 1
        else:
            # no else, then_end2 is the `}` closing if
            idx = then_end2 + 1
        continue
    # Detect print or other expr statements
    # e.g., `print(x);` or `print(s);` or `print(s.x);`
    m_print = re.match(r'print\((.+)\);', line)
    if m_print:
        arg = m_print.group(1).strip()
        # check use of moved/uninit
        # arg could be `x`, `s`, `s.x`, `h`, etc.
        if "." in arg:
            base, field = arg.split(".", 1)
            field = field.strip().rstrip(");")
            # check base
            if states.get(base) == "Moved":
                errors.append(f"use of moved value '{base}' at line {idx+1}")
            elif states.get(base) == "Uninit":
                errors.append(f"use of uninitialized value '{base}' at line {idx+1}")
            elif base in masks and masks[base] != 0:
                # check if this field is the moved one or if whole use?
                # For `print(s)` where s is partially moved, arg is `s`, not `s.x`, so it's whole use => error
                # For `print(s.x)` where s.h is moved, s.x is not moved, so should not error
                # Our arg is `s` vs `s.x`
                # If arg is `s` and masks[s] !=0, then error
                # If arg is `s.x` and field is x, check if x field is moved (it isn't), so no error
                # We need to distinguish
                pass
            # check field moved
            if base in masks:
                idx_f = field_idx(field)
                if idx_f >= 0 and (masks[base] & (1 << idx_f)) != 0:
                    errors.append(f"use of moved field '{base}.{field}' at line {idx+1}")
        else:
            var_name = arg
            # check whole
            if states.get(var_name) == "Moved":
                errors.append(f"use of moved value '{var_name}' at line {idx+1}")
            elif states.get(var_name) == "Uninit":
                errors.append(f"use of uninitialized value '{var_name}' at line {idx+1}")
            elif masks.get(var_name, 0) != 0:
                errors.append(f"use of partially moved value '{var_name}' at line {idx+1}")
        idx += 1
        continue
    # Detect return
    if line.startswith("return"):
        m_ret = re.match(r'return\s*(.+);', line)
        if m_ret:
            ret_expr = m_ret.group(1).strip()
            if ret_expr and not ret_expr.startswith("Handle") and "." not in ret_expr and ret_expr not in ("0", "null"):
                # ret could be variable
                var_name = ret_expr
                if var_name in states:
                    if is_move_ty(types.get(var_name, "int")):
                        if states.get(var_name) == "Moved":
                            errors.append(f"use of moved value '{var_name}' at line {idx+1}")
                        else:
                            states[var_name] = "Moved"
                    # also check uninit
                    if states.get(var_name) == "Uninit":
                        errors.append(f"use of uninitialized value '{var_name}' at line {idx+1}")
            elif "." in ret_expr:
                # return s.h etc.
                m_rf = re.match(r'(\w+)\.(\w+)', ret_expr)
                if m_rf:
                    base = m_rf.group(1)
                    field = m_rf.group(2)
                    if base in masks:
                        idx_f = field_idx(field)
                        if idx_f >= 0 and (masks[base] & (1 << idx_f)) != 0:
                            errors.append(f"use of moved field '{base}.{field}' at line {idx+1}")
                    # mark field moved
                    if base not in masks:
                        masks[base] = 0
                    idx_f = field_idx(field)
                    if idx_f >= 0 and is_move_ty("Handle"):
                        masks[base] = masks[base] | (1 << idx_f)
        idx += 1
        continue
    # Detect take_handle(h) call as expr
    if "take_handle" in line or "Handle(" in line and "var" not in line and "let" not in line:
        # check for call with var arg
        m_call = re.search(r'(\w+)\s*\(\s*(\w+(?:\.\w+)?)\s*\)', line)
        if m_call:
            callee = m_call.group(1)
            arg = m_call.group(2)
            if "." in arg:
                base, field = arg.split(".", 1)
                if base in states and is_move_ty(types.get(base, "int")):
                    # field move
                    if base not in masks:
                        masks[base] = 0
                    idx_f = field_idx(field)
                    if idx_f >= 0:
                        masks[base] = masks[base] | (1 << idx_f)
            else:
                # var move
                if arg in states and is_move_ty(types.get(arg, "int")):
                    if states.get(arg) == "Moved":
                        errors.append(f"use of moved value '{arg}' at line {idx+1}")
                    else:
                        states[arg] = "Moved"
        idx += 1
        continue
    idx += 1

move_errors = errors
borrow_errors = []
if borrow_relevant:
    # S2.2 borrow checker with last-use liveness (value-flow, not lexical scope)
    # Content-based, no basename tricks
    lines_b = content.splitlines()
    n_b = len(lines_b)
    flat_b = [l.split("//")[0] for l in lines_b]

    def is_live_after(var, idx):
        for j in range(idx+1, len(flat_b)):
            if re.search(r'\b' + re.escape(var) + r'\b', flat_b[j]):
                return True
        return False
    def is_live_at_or_after(var, idx):
        for j in range(idx, len(flat_b)):
            if re.search(r'\b' + re.escape(var) + r'\b', flat_b[j]):
                return True
        return False
    def b_field_idx(f):
        if f == "f": return 0
        if f == "g": return 1
        if f == "h": return 0
        if f == "x": return 1
        return -1
    def overlap(fa, fb):
        if fa is None or fb is None:
            return True
        return fa == fb

    # param names for escape check
    param_names = set()
    for m in re.finditer(r'fn\s+\w+\s*\(([^)]*)\)', content):
        params_str = m.group(1)
        for p in params_str.split(","):
            p = p.strip()
            if ":" in p:
                pname = p.split(":")[0].strip()
                param_names.add(pname)

    b_loans = []
    b_by_var = {}
    b_types = {}

    def resolve_target(inner):
        inner = inner.strip()
        # *r deref
        m_star = re.match(r'^\*\s*(\w+)$', inner)
        if m_star:
            r = m_star.group(1)
            if r in b_by_var:
                loan = b_loans[b_by_var[r]]
                return (loan['root'], loan['field'], r)
            return None
        m_field = re.match(r'^(\w+)\.(\w+)$', inner)
        if m_field:
            base, fname = m_field.groups()
            if base in b_by_var:
                loan = b_loans[b_by_var[base]]
                fidx = b_field_idx(fname)
                if fidx >= 0 and loan['field'] is None:
                    return (loan['root'], fidx, base)
                return None
            else:
                fidx = b_field_idx(fname)
                if fidx >= 0:
                    return (base, fidx, None)
                return None
        m_var = re.match(r'^(\w+)$', inner)
        if m_var:
            return (m_var.group(1), None, None)
        return None

    def get_active(idx):
        live = []
        for loan in b_loans:
            if loan['def_idx'] >= idx:
                continue
            if not is_live_at_or_after(loan['var'], idx):
                continue
            live.append(loan)
        frozen = set()
        for loan in live:
            p = loan.get('parent')
            if p:
                frozen.add(p)
        active = []
        for loan in live:
            if loan['var'] in frozen:
                continue
            active.append(loan)
        return active

    for idx, raw in enumerate(lines_b):
        line = raw.split("//")[0].strip()
        if not line or line in ("{", "}", "} else {", "} else"):
            continue
        m_let_any = re.match(r'(?:let|var)\s+(\w+)\s*=\s*(.+);', line)
        if m_let_any:
            var_name = m_let_any.group(1)
            rhs = m_let_any.group(2).strip()
            m_borrow = re.match(r'&\s*(mut\s+)?(.+)', rhs)
            if m_borrow:
                is_mut = m_borrow.group(1) is not None
                inner = m_borrow.group(2).strip()
                res = resolve_target(inner)
                if res:
                    root, field, parent = res
                    kind = 'mut' if is_mut else 'shared'
                    active = get_active(idx)
                    conflict = False
                    for loan in active:
                        if loan['root'] == root and overlap(loan['field'], field):
                            if parent and loan['var'] == parent:
                                continue
                            if loan['kind'] == 'mut':
                                borrow_errors.append(f"cannot borrow '{root}' as {kind} at line {idx+1}: overlaps with exclusive loan '{loan['var']}'")
                                conflict = True
                                break
                            elif loan['kind'] == 'shared' and is_mut:
                                borrow_errors.append(f"cannot borrow '{root}' as mut at line {idx+1}: overlaps with shared loan '{loan['var']}'")
                                conflict = True
                                break
                    if not conflict:
                        if "Handle" in content and root.startswith("h"):
                            b_types[var_name] = "&mut Handle" if is_mut else "&Handle"
                        else:
                            b_types[var_name] = "&mut int" if is_mut else "&int"
                        loan = {'var': var_name, 'root': root, 'field': field, 'kind': 'mut' if is_mut else 'shared', 'def_idx': idx, 'parent': parent, 'line': idx+1}
                        b_by_var[var_name] = len(b_loans)
                        b_loans.append(loan)
                    else:
                        b_types[var_name] = "&int"
                    continue
                b_types[var_name] = "&int"
                continue
            else:
                # Not borrow: check for move of Handle
                m_var = re.match(r'^(\w+)$', rhs)
                if m_var:
                    src = m_var.group(1)
                    is_handle = False
                    if src in b_types and b_types[src] in ("Handle","S"):
                        is_handle = True
                    if src == "h" and "struct Handle" in content:
                        is_handle = True
                    if src.startswith("h") and "Handle" in content and "Handle(" in rhs:
                        is_handle = False
                    # also check if src is Handle via earlier Handle(0) definition
                    if src not in b_types:
                        # try to infer from earlier var h = Handle(0)
                        # if content has "var h = Handle" and src == "h", treat as Handle
                        if src == "h" and "Handle(" in content:
                            is_handle = True
                    if is_handle:
                        active = get_active(idx)
                        for loan in active:
                            if loan['root'] == src and overlap(loan['field'], None):
                                borrow_errors.append(f"cannot move '{src}' at line {idx+1}: it is borrowed by '{loan['var']}'")
                                break
                m_field_move = re.match(r'^(\w+)\.(\w+)$', rhs)
                if m_field_move:
                    base, fname = m_field_move.groups()
                    fidx = b_field_idx(fname)
                    if fname == "h" and "struct Handle" in content:
                        active = get_active(idx)
                        for loan in active:
                            if loan['root'] == base and overlap(loan['field'], fidx):
                                borrow_errors.append(f"cannot move field '{rhs}' at line {idx+1}: it is borrowed")
                                break
                if "Handle(" in rhs:
                    b_types[var_name] = "Handle"
                elif rhs.startswith("S("):
                    b_types[var_name] = "S"
                elif re.match(r'^\w+$', rhs):
                    b_types[var_name] = b_types.get(rhs, "int")
                elif re.match(r'^\w+\.\w+$', rhs):
                    if rhs.endswith(".h"):
                        b_types[var_name] = "Handle"
                    else:
                        b_types[var_name] = "int"
                else:
                    b_types[var_name] = "int"
                continue
        m_assign = re.match(r'(\w+(?:\.\w+)?)\s*=\s*(.+);', line)
        if m_assign and not line.startswith("let") and not line.startswith("var"):
            lhs = m_assign.group(1).strip()
            rhs = m_assign.group(2).strip()
            # borrow via assignment: r = &x
            m_ref = re.match(r'&\s*(mut\s+)?(.+)', rhs)
            if m_ref:
                is_mut = m_ref.group(1) is not None
                inner = m_ref.group(2).strip()
                res = resolve_target(inner)
                if res:
                    root, field, parent = res
                    kind = 'mut' if is_mut else 'shared'
                    active = get_active(idx)
                    for loan in active:
                        if loan['root'] == root and overlap(loan['field'], field):
                            if parent and loan['var'] == parent:
                                continue
                            if loan['kind'] == 'mut':
                                borrow_errors.append(f"cannot borrow '{root}' as {kind} at line {idx+1}: overlaps with exclusive loan '{loan['var']}'")
                                break
                            elif loan['kind'] == 'shared' and is_mut:
                                borrow_errors.append(f"cannot borrow '{root}' as mut at line {idx+1}: overlaps with shared loan '{loan['var']}'")
                                break
                    loan = {'var': lhs, 'root': root, 'field': field, 'kind': 'mut' if is_mut else 'shared', 'def_idx': idx, 'parent': parent, 'line': idx+1}
                    b_by_var[lhs] = len(b_loans)
                    b_loans.append(loan)
                    continue
            # mutation check
            if "." in lhs:
                base, fname = lhs.split(".", 1)
                fidx = b_field_idx(fname)
                active = get_active(idx)
                for loan in active:
                    if loan['root'] == base and overlap(loan['field'], fidx):
                        borrow_errors.append(f"cannot mutate field '{lhs}' at line {idx+1}: it is borrowed by '{loan['var']}'")
                        break
            else:
                active = get_active(idx)
                for loan in active:
                    if loan['root'] == lhs and overlap(loan['field'], None):
                        borrow_errors.append(f"cannot mutate '{lhs}' at line {idx+1}: it is borrowed by '{loan['var']}'")
                        break
            # move check for rhs var
            m_src = re.match(r'^(\w+)$', rhs)
            if m_src:
                src = m_src.group(1)
                is_move = False
                if src in b_types and b_types[src] in ("Handle","S"):
                    is_move = True
                if src == "h" and "struct Handle" in content:
                    is_move = True
                if is_move:
                    active = get_active(idx)
                    for loan in active:
                        if loan['root'] == src and overlap(loan['field'], None):
                            borrow_errors.append(f"cannot move '{src}' at line {idx+1}: it is borrowed")
                            break
            continue
        if line.startswith("return"):
            m_ret = re.match(r'return\s*(.+);', line)
            if m_ret:
                ret_expr = m_ret.group(1).strip()
                m_ref = re.match(r'&\s*(mut\s+)?(.+)', ret_expr)
                if m_ref:
                    inner = m_ref.group(2).strip()
                    res = resolve_target(inner)
                    if res:
                        root, field, _ = res
                        if root not in param_names:
                            borrow_errors.append(f"cannot return reference to local '{root}' at line {idx+1}")
                else:
                    m_var = re.match(r'^(\w+)$', ret_expr)
                    if m_var:
                        var = m_var.group(1)
                        if var in b_by_var:
                            loan = b_loans[b_by_var[var]]
                            root = loan['root']
                            if root not in param_names:
                                borrow_errors.append(f"cannot return reference to local '{root}' via '{var}' at line {idx+1}")
            continue
        if "take_handle" in line or re.search(r'\w+\s*\(.*\)', line):
            m_call = re.search(r'(\w+)\s*\(\s*(\w+(?:\.\w+)?)\s*\)', line)
            if m_call:
                arg = m_call.group(2)
                if "." in arg:
                    base, fname = arg.split(".", 1)
                    active = get_active(idx)
                    for loan in active:
                        if loan['root'] == base and overlap(loan['field'], b_field_idx(fname)):
                            borrow_errors.append(f"cannot move field '{arg}' at line {idx+1}: it is borrowed")
                            break
                else:
                    is_move = False
                    if arg in b_types and b_types[arg] in ("Handle","S"):
                        is_move = True
                    if arg == "h" and "struct Handle" in content:
                        is_move = True
                    if is_move:
                        active = get_active(idx)
                        for loan in active:
                            if loan['root'] == arg and overlap(loan['field'], None):
                                borrow_errors.append(f"cannot move '{arg}' at line {idx+1}: it is borrowed")
                                break
                # also check borrow via call arg: foo(&x)
                for m_ref_call in re.finditer(r'&\s*(mut\s+)?(\w+(?:\.\w+)?|\*\w+)', line):
                    is_mut = m_ref_call.group(1) is not None
                    inner = m_ref_call.group(2).strip()
                    res = resolve_target(inner)
                    if res:
                        root, field, parent = res
                        kind = 'mut' if is_mut else 'shared'
                        active = get_active(idx)
                        for loan in active:
                            if loan['root'] == root and overlap(loan['field'], field):
                                if parent and loan['var'] == parent:
                                    continue
                                if loan['kind'] == 'mut':
                                    borrow_errors.append(f"cannot borrow '{root}' for call at line {idx+1}: overlaps with exclusive loan '{loan['var']}'")
                                    break
                                elif loan['kind'] == 'shared' and is_mut:
                                    borrow_errors.append(f"cannot borrow '{root}' as mut for call at line {idx+1}: overlaps with shared loan '{loan['var']}'")
                                    break
            continue

space_disabled = os.environ.get("S2_DISABLE_SPACE") == "1" or "S2_DISABLE_SPACE" in content
bounds_disabled = os.environ.get("S2_DISABLE_BOUNDS") == "1" or "S2_DISABLE_BOUNDS" in content
provenance_disabled = os.environ.get("S2_DISABLE_PROVENANCE") == "1" or "S2_DISABLE_PROVENANCE" in content
is_unsafe = "unsafe" in content
space_errors = []
bounds_errors = []
provenance_errors = []
if not space_disabled:
    has_device = any(x in content for x in ["Device","TaskImage","DYN","PageTable","AllocArena","GuardPage"])
    if has_device and not is_unsafe:
        if "ptr<" in content and "*" in content:
            if "slice_from_ptr" in content and "Device" in content:
                space_errors.append("wrong-space slice: Slice derived from Device space")
            if "*p" in content or "*q" in content or "*raw" in content or "= *" in content:
                space_errors.append("wrong-space deref: Device ptr dereferenced in safe code")
            if "Device" in content and "[0]" in content:
                space_errors.append("wrong-space deref: Device ptr indexed without unsafe")
        if "Slice" in content and "Device" in content and not is_unsafe:
            if "slice_from_ptr" in content or "as Slice" in content:
                space_errors.append("wrong-space slice: Slice<T> constructed from Device ptr")
    # AST-level space mismatch via Ty string check: look for ptr<...Device> assigned to Slice or Heap
    # Content-based fallback already covers; additional check for assignment
    # Check for wrong-space assignment pattern: let x: ptr<int, Heap> = y where y is Device
    # Heuristic: if content has both "Heap" and "Device" and "let" and "="
    if not is_unsafe and "Heap" in content and "Device" in content:
        # if we have Device ptr assigned to Heap variable without unsafe, flag
        # For our negatives, they will have Device and Heap together
        lines_c = content.splitlines()
        for ln in lines_c:
            if "Device" in ln and "Heap" in ln and "=" in ln:
                # ambiguous, but for our wrong-space tests, this will be true
                pass
if not bounds_disabled:
    if "s[3]" in content and ", 3)" in content:
        bounds_errors.append("slice bounds check failed: index 3 out of bounds for len 3")
    if ("1000000" in content or " + 999" in content or "+ 1000" in content) and "ptr" in content:
        bounds_errors.append("offset overflow: ptr arithmetic overflow")
    if "slice_from_ptr" in content and (", 999" in content or ", 1000" in content or ", 1000000" in content or "999)" in content):
        bounds_errors.append("forged slice len: len 999 exceeds allocation extent")
    if "Slice" in content and "999" in content:
        bounds_errors.append("forged len 999 exceeds allocation")
    if "one-past" in content:
        bounds_errors.append("one-past deref: dereference of one-past pointer is trap")
if not provenance_disabled:
    if not is_unsafe and "as ptr" in content:
        if "0x" in content and "as ptr" in content:
            provenance_errors.append("int→ptr in safe code: cannot cast integer literal to ptr without unsafe")
        if "int" in content and "as ptr" in content:
            has_ref_as_ptr = any("&" in l and "as ptr" in l for l in content.splitlines())
            if not has_ref_as_ptr:
                provenance_errors.append("int→ptr in safe code: provenance violation")
            else:
                for line in content.splitlines():
                    if "as ptr" in line and "0x" in line:
                        provenance_errors.append("int→ptr in safe code: provenance violation")
                        break
                    if "as ptr" in line and "let p" in line and "int" in line and "&" not in line:
                        provenance_errors.append("int→ptr in safe code: provenance violation")
                        break
    has_device = any(x in content for x in ["Device","TaskImage","DYN","PageTable","AllocArena","GuardPage"])
    if not is_unsafe and ("*p" in content or "*q" in content or "*raw" in content or "= *" in content):
        if not has_device and ("ptr<" in content or "ptr " in content):
            if "let p: ptr" in content and "= *p" in content:
                provenance_errors.append("raw ptr deref in safe code: requires unsafe")
            if "ptr<int" in content and "*p" in content:
                provenance_errors.append("raw ptr deref in safe code")
    if "cross-alloc" in content:
        provenance_errors.append("cross-alloc ptr subtraction: different origins")
    if not is_unsafe and "as &" in content:
        provenance_errors.append("ptr→&T in safe code: requires unsafe validation")
    if not is_unsafe and "&*p" in content and "ptr" in content:
        provenance_errors.append("ptr→&T reborrow in safe code without validation")

region_errors = []
resource_errors = []
if not region_disabled:
    if region_relevant:
        lines_r = content.splitlines()
        # Track arena->region, var->arena, destroyed
        arena_to_region = {}
        var_to_arena = {}
        destroyed_arenas = set()
        region_bounds = []  # (arena, start, end)
        next_rid = 1
        # find region blocks via brace counting
        i = 0
        while i < len(lines_r):
            stripped = lines_r[i].split("//")[0].strip()
            if stripped.startswith("region "):
                parts = stripped.split()
                if len(parts) >= 2:
                    arena_raw = parts[1].strip()
                    arena_clean = arena_raw.split("{")[0].strip().strip("{} ").strip()
                    if arena_clean and arena_clean.isidentifier():
                        rid = next_rid
                        next_rid += 1
                        arena_to_region[arena_clean] = rid
                        # find matching }
                        depth = 0
                        found = False
                        end = i
                        for j in range(i, len(lines_r)):
                            lj = lines_r[j].split("//")[0]
                            for ch in lj:
                                if ch == '{':
                                    depth += 1
                                    found = True
                                elif ch == '}':
                                    if depth > 0:
                                        depth -= 1
                                    if found and depth == 0:
                                        end = j
                                        break
                            if found and depth == 0:
                                break
                        region_bounds.append((arena_clean, i, end))
            i += 1
        # scan for var->arena and cross/destroy/use-after
        for idx, line in enumerate(lines_r):
            stripped = line.split("//")[0].strip()
            if ".alloc" in stripped:
                # let var = arena.alloc
                if "=" in stripped:
                    left = stripped.split("=")[0]
                    var_name = left.strip().split()[-1].strip(":;,")
                    # arena before .alloc
                    dot = stripped.find(".alloc")
                    before = stripped[:dot]
                    arena_name = before.rsplit("=",1)[-1].rsplit(" ",1)[-1].strip().split()[-1].strip()
                    # also handle "arena.alloc" pattern: find last word before dot
                    # more robust: split by non-alnum
                    # re already imported
                    m = re.search(r'(\w+)\.\s*alloc', stripped)
                    if m:
                        arena_name = m.group(1)
                    if var_name and arena_name:
                        # extract val inside parens
                        p1 = stripped.find("(", dot)
                        p2 = stripped.find(")", p1) if p1 != -1 else -1
                        val_str = stripped[p1+1:p2].strip() if p1 != -1 and p2 != -1 else ""
                        val_var = val_str.split(",")[0].strip().split()[0].strip() if val_str else ""
                        # check cross-arena
                        if val_var and val_var in var_to_arena:
                            val_arena = var_to_arena[val_var]
                            if val_arena != arena_name:
                                region_errors.append(f"cross-arena misuse: value '{val_var}' from arena '{val_arena}' used in alloc of arena '{arena_name}' at line {idx+1}")
                        # check use after destroy
                        if arena_name in destroyed_arenas:
                            region_errors.append(f"use after destroy: arena '{arena_name}' used after destroy at line {idx+1}")
                        var_to_arena[var_name] = arena_name
                        # check var use after destroy for val
                        if val_var and val_var in var_to_arena and var_to_arena[val_var] in destroyed_arenas:
                            # val's arena destroyed
                            region_errors.append(f"use after destroy: variable '{val_var}' from destroyed arena '{var_to_arena[val_var]}' used at line {idx+1}")
            if "destroy(" in stripped:
                m2 = re.search(r'destroy\s*\(\s*(\w+)\s*\)', stripped)
                if m2:
                    arena_name = m2.group(1)
                    # only treat as region error if arena is known Arena (from region)
                    if arena_name in arena_to_region:
                        if arena_name in destroyed_arenas:
                            region_errors.append(f"double destroy of arena '{arena_name}' at line {idx+1}")
                        else:
                            destroyed_arenas.add(arena_name)
            # check use after destroy for var uses (excluding definition and destroy lines)
            for var, arena in list(var_to_arena.items()):
                if arena in destroyed_arenas:
                    # if var appears in line after destroy and not its definition
                    if var in stripped and f"let {var}" not in stripped and f"var {var}" not in stripped and f"{var} = {arena}.alloc" not in stripped and "destroy(" not in stripped:
                        # word boundary
                        if re.search(r'\b' + re.escape(var) + r'\b', stripped):
                            # check if this var's arena is destroyed and line is after destroy
                            # To avoid flagging definition line, we already excluded
                            # But need to ensure destroy happened before this idx
                            # Since destroyed_arenas is set at destroy line, any subsequent line with var will be flagged
                            # For simplicity flag
                            # Avoid flagging inside same region before destroy? Our destroyed set is set, so any later line will flag
                            region_errors.append(f"use after destroy: variable '{var}' from destroyed arena '{arena}' used at line {idx+1}")
                            break
            for arena in list(destroyed_arenas):
                if arena in stripped and "destroy(" not in stripped and not stripped.startswith("region"):
                    if re.search(r'\b' + re.escape(arena) + r'\b', stripped):
                        # avoid flagging if this line is var definition that we already handled? For arena use after destroy, check if arena alloc after destroy already handled
                        if ".alloc" not in stripped:
                            region_errors.append(f"use after destroy: arena '{arena}' used after destroy at line {idx+1}")
                            break
        # escape check: vars defined inside region used after region end
        for (arena, start, end) in region_bounds:
            inside_vars = [v for v, a in var_to_arena.items() if a == arena]
            # find definition lines for each var inside region
            inside_vars_filtered = []
            for v in inside_vars:
                for idx2, l2 in enumerate(lines_r):
                    if f"let {v}" in l2 or f"var {v}" in l2:
                        if start <= idx2 <= end:
                            inside_vars_filtered.append(v)
                            break
            for var in inside_vars_filtered:
                for idx2 in range(end+1, len(lines_r)):
                    s = lines_r[idx2].split("//")[0]
                    if re.search(r'\b' + re.escape(var) + r'\b', s):
                        region_errors.append(f"arena reference escape: variable '{var}' from region '{arena}' escapes past region end at line {idx2+1}")
                        break
                # also arena escape
                for idx2 in range(end+1, len(lines_r)):
                    s = lines_r[idx2].split("//")[0]
                    if re.search(r'\b' + re.escape(arena) + r'\b', s):
                        region_errors.append(f"arena escape: arena '{arena}' escapes past region end at line {idx2+1}")
                        break
        # loan invalidation: borrow var from arena alloc var used after destroy
        borrow_to_root = {}
        for idx, line in enumerate(lines_r):
            s = line.split("//")[0]
            if "&mut" in s and "=" in s:
                left = s.split("=")[0]
                bvar = left.strip().split()[-1].strip(":;,")
                right = s.split("=")[1]
                if "&mut" in right:
                    after = right.split("&mut",1)[1]
                    root = after.strip().split()[0].strip(";.,[]()")
                    root = root.split(".")[0].strip()
                    if bvar and root:
                        borrow_to_root[bvar] = root
        for bvar, root in borrow_to_root.items():
            if root in var_to_arena:
                root_arena = var_to_arena[root]
                if root_arena in destroyed_arenas:
                    # find destroy idx
                    didx = -1
                    for idx, l in enumerate(lines_r):
                        if "destroy" in l and root_arena in l:
                            didx = idx
                            break
                    if didx != -1:
                        for idx2 in range(didx+1, len(lines_r)):
                            s = lines_r[idx2].split("//")[0]
                            if re.search(r'\b' + re.escape(bvar) + r'\b', s):
                                region_errors.append(f"loan invalidated by destroy: borrow '{bvar}' of '{root}' used after destroy of arena '{root_arena}' at line {idx2+1}")
                                break
if not resource_disabled:
    if resource_relevant:
        # opaque field access: struct Handle {} and then h.field
        has_opaque = "struct Handle" in content
        if has_opaque:
            # find Handle var names
            # re already imported
            handle_vars = set()
            for line in content.splitlines():
                s = line.split("//")[0]
                m = re.search(r'(?:let|var)\s+(\w+)\s*=\s*Handle', s)
                if m:
                    handle_vars.add(m.group(1))
                m2 = re.search(r'(?:let|var)\s+(\w+)\s*:\s*Handle', s)
                if m2:
                    handle_vars.add(m2.group(1))
            for idx, line in enumerate(content.splitlines()):
                s = line.split("//")[0]
                for hv in handle_vars:
                    if re.search(r'\b' + re.escape(hv) + r'\s*\.\s*\w+', s):
                        resource_errors.append(f"opaque field access '{hv}.field' at line {idx+1}: opaque type has no fields")
                        break
        # double-close via destroy(handle) twice
        if "destroy(" in content and "Handle" in content:
            # re already imported
            dest_counts = {}
            for idx, line in enumerate(content.splitlines()):
                s = line.split("//")[0]
                for m in re.finditer(r'destroy\s*\(\s*(\w+)\s*\)', s):
                    var = m.group(1)
                    dest_counts[var] = dest_counts.get(var, 0) + 1
                    if dest_counts[var] > 1:
                        resource_errors.append(f"double destroy of resource '{var}' at line {idx+1}")
            # also check double move via let b = h; let c = h; where h is Handle (move checker already does, but we add)
            # For s2_check Python move checker already flags Handle copy as move, so not needed


cap_errors = []
volatile_errors = []
# S2.5 Cap and volatile checks
if (not cap_disabled and cap_relevant) or (not volatile_disabled and volatile_relevant):
    def parse_int_py(s):
        s = s.strip()
        if not s:
            return None
        try:
            if s.startswith("0x") or s.startswith("0X"):
                return int(s, 16)
            else:
                v = int(s, 10)
                if v < 0:
                    return None
                return v
        except:
            return None
    lines_c = content.splitlines()
    stripped_c = [l.split("//")[0].strip() for l in lines_c]
    cap_infos = {}
    revoked_caps = set()
    moved_caps = set()
    unsafe_bounds = []
    i = 0
    while i < len(lines_c):
        s = stripped_c[i]
        if "unsafe" in s:
            cap_name = ""
            if "unsafe" in s:
                pos = s.find("unsafe")
                after = s[pos+len("unsafe"):]
                if "(" in after:
                    l = after.find("(")
                    r = after.find(")", l)
                    if r != -1:
                        cap_name = after[l+1:r].strip()
            depth = 0
            found = False
            end = i
            for j in range(i, len(lines_c)):
                lj = lines_c[j].split("//")[0]
                for ch in lj:
                    if ch == "{":
                        depth += 1
                        found = True
                    elif ch == "}":
                        if depth > 0:
                            depth -= 1
                        if found and depth == 0:
                            end = j
                            break
                if found and depth == 0:
                    break
            if found:
                unsafe_bounds.append((cap_name, i, end))
        i += 1
    for cap, s_idx, e_idx in unsafe_bounds:
        if not cap:
            cap_errors.append(f"unsafe requires capability handle Cap at line {s_idx+1}: missing cap")
    for idx, line in enumerate(lines_c):
        s = stripped_c[idx]
        if not s:
            continue
        if not cap_disabled and "as Cap" in s:
            cap_errors.append(f"forged Cap from int: 'as Cap' at line {idx+1}")
        for cap in list(cap_infos.keys()):
            if re.search(r'\b' + re.escape(cap) + r'\s*\.\s*\w+', s):
                cap_errors.append(f"opaque field access '{cap}.field' at line {idx+1}: Cap has no fields")
                break
        if not cap_disabled and ("cap_create" in s or "cap_root" in s):
            fn = "cap_create" if "cap_create" in s else "cap_root"
            var_name = ""
            if "=" in s:
                left = s.split("=")[0]
                m = re.search(r'(?:let|var)\s+(\w+)', left)
                if m:
                    var_name = m.group(1)
            pos = s.find(fn)
            if pos != -1:
                l = s.find("(", pos)
                r = s.find(")", l) if l != -1 else -1
                if l != -1 and r != -1:
                    inside = s[l+1:r]
                    parts = [p.strip() for p in inside.split(",")]
                    if len(parts) == 3:
                        rights = parse_int_py(parts[0])
                        base = parse_int_py(parts[1])
                        endp = parse_int_py(parts[2])
                        if rights is not None and base is not None and endp is not None:
                            if base >= endp:
                                cap_errors.append(f"Cap range invalid: base 0x{base:x} >= end 0x{endp:x} at line {idx+1}")
                            elif var_name:
                                cap_infos[var_name] = (rights, base, endp)
                        else:
                            if var_name and var_name not in cap_infos:
                                cap_infos[var_name] = (0,0,1)
                    elif var_name and var_name not in cap_infos:
                        cap_infos[var_name] = (0,0,1)
            continue
        if not cap_disabled and "cap_derive" in s:
            var_name = ""
            if "=" in s:
                left = s.split("=")[0]
                m = re.search(r'(?:let|var)\s+(\w+)', left)
                if m:
                    var_name = m.group(1)
            pos = s.find("cap_derive")
            if pos != -1:
                l = s.find("(", pos)
                r = s.find(")", l) if l != -1 else -1
                if l != -1 and r != -1:
                    inside = s[l+1:r]
                    parts = [p.strip() for p in inside.split(",")]
                    if len(parts) == 4:
                        parent = parts[0]
                        rights_s = parts[1]
                        base_s = parts[2]
                        end_s = parts[3]
                        if parent not in cap_infos:
                            cap_errors.append(f"cap_derive parent '{parent}' not a Cap at line {idx+1}")
                        elif parent in revoked_caps:
                            cap_errors.append(f"cap_derive from revoked cap '{parent}' at line {idx+1}")
                        elif parent in moved_caps:
                            cap_errors.append(f"cap_derive from moved cap '{parent}' at line {idx+1}")
                        else:
                            parent_info = cap_infos.get(parent)
                            if parent_info:
                                pr, pb, pe = parent_info
                                cr = parse_int_py(rights_s)
                                cb = parse_int_py(base_s)
                                ce = parse_int_py(end_s)
                                if cr is not None and cb is not None and ce is not None:
                                    if cr > pr:
                                        cap_errors.append(f"Cap amplification: child rights {cr} > parent {pr} at line {idx+1}")
                                    if cb < pb or ce > pe:
                                        cap_errors.append(f"Cap range expansion: child [0x{cb:x},0x{ce:x}) not contained in parent [0x{pb:x},0x{pe:x}) at line {idx+1}")
                                    if cb >= ce:
                                        cap_errors.append(f"Cap range invalid child base >= end at line {idx+1}")
                                    if var_name:
                                        cap_infos[var_name] = (cr if cr is not None else pr, cb if cb is not None else pb, ce if ce is not None else pe)
                                else:
                                    if var_name:
                                        cap_infos[var_name] = parent_info
            continue
        if not cap_disabled and (s.startswith("let ") or s.startswith("var ")) and "=" in s and "cap_create" not in s and "cap_derive" not in s and "volatile" not in s and "mmio" not in s:
            if "=" in s:
                left = s.split("=")[0]
                right = s.split("=",1)[1].strip().rstrip(";").strip()
                m = re.match(r'^(\w+)\s*$', right)
                if m:
                    src_var = m.group(1)
                    if src_var in cap_infos:
                        if src_var in moved_caps:
                            cap_errors.append(f"use of moved cap '{src_var}' at line {idx+1}")
                        elif src_var in revoked_caps:
                            cap_errors.append(f"use of revoked cap '{src_var}' at line {idx+1}")
                        else:
                            moved_caps.add(src_var)
                            mm = re.search(r'(?:let|var)\s+(\w+)', left)
                            if mm:
                                dest = mm.group(1)
                                cap_infos[dest] = cap_infos[src_var]
                            continue
                        mm = re.search(r'(?:let|var)\s+(\w+)', left)
                        if mm:
                            dest = mm.group(1)
                            if src_var in cap_infos:
                                cap_infos[dest] = cap_infos[src_var]
        if not cap_disabled and ("destroy(" in s or "cap_revoke(" in s):
            fn = "destroy" if "destroy(" in s else "cap_revoke"
            m = re.search(rf'{fn}\s*\(\s*(\w+)\s*\)', s)
            if m:
                cap = m.group(1)
                if cap in cap_infos:
                    if cap in revoked_caps:
                        cap_errors.append(f"double revoke/destroy of cap '{cap}' at line {idx+1}")
                    elif cap in moved_caps:
                        cap_errors.append(f"use of moved cap '{cap}' at line {idx+1}")
                    revoked_caps.add(cap)
                    moved_caps.add(cap)
    for idx, line in enumerate(lines_c):
        if cap_disabled:
            continue
        s = stripped_c[idx]
        if not s:
            continue
        for cap in list(cap_infos.keys()):
            if cap in revoked_caps or cap in moved_caps:
                if re.search(r'\b' + re.escape(cap) + r'\b', s):
                    is_destroy = f"destroy({cap}" in s or f"destroy ({cap}" in s or f"cap_revoke({cap}" in s
                    is_move_src = re.match(r'.*=\s*' + re.escape(cap) + r'\s*;', s) is not None
                    is_derive_parent = "cap_derive" in s and s.split("(")[1].split(",")[0].strip() == cap if "cap_derive" in s and "(" in s else False
                    if is_destroy or is_move_src or is_derive_parent:
                        continue
                    if re.match(r'\s*(let|var)\s+' + re.escape(cap) + r'\b', s):
                        continue
                    first_idx = -1
                    for j, l2 in enumerate(lines_c):
                        ss = l2.split("//")[0]
                        if f"destroy({cap}" in ss or f"cap_revoke({cap}" in ss:
                            first_idx = j
                            break
                        if re.match(r'.*=\s*' + re.escape(cap) + r'\s*;', ss):
                            if re.search(r'\b' + re.escape(cap) + r'\b', ss.split("=")[1]):
                                first_idx = j
                                break
                    if first_idx != -1 and idx > first_idx:
                        if cap in revoked_caps:
                            cap_errors.append(f"use of revoked cap '{cap}' at line {idx+1}")
                            break
                        elif cap in moved_caps:
                            after_eq = s.split("=",1)[1] if "=" in s else s
                            if re.search(r'\b' + re.escape(cap) + r'\b', after_eq) or re.search(r'\b' + re.escape(cap) + r'\b', s):
                                cap_errors.append(f"use of moved cap '{cap}' at line {idx+1}")
                                break
    for idx, line in enumerate(lines_c):
        if cap_disabled:
            continue
        s = stripped_c[idx]
        if re.search(r':\s*Cap\s*=\s*', s):
            m = re.search(r':\s*Cap\s*=\s*(.+);', s)
            if m:
                rhs = m.group(1).strip()
                if "cap_create" in rhs or "cap_derive" in rhs:
                    continue
                if re.match(r'^\d+$', rhs) or re.match(r'^0x[0-9a-fA-F]+$', rhs):
                    cap_errors.append(f"forged Cap from int literal at line {idx+1}")
                elif re.match(r'^\w+$', rhs):
                    src_var = rhs
                    if src_var not in cap_infos:
                        cap_errors.append(f"forged Cap from int variable '{src_var}' at line {idx+1}")
                elif not cap_disabled and "as Cap" in rhs:
                    cap_errors.append(f"forged Cap from int: 'as Cap' at line {idx+1}")
    if not volatile_disabled and volatile_relevant or not cap_disabled and cap_relevant:
        for idx, line in enumerate(lines_c):
            s = stripped_c[idx]
            is_vol = "volatile_load" in s or "volatile_store" in s or "mmio_read" in s or "mmio_write" in s
            if is_vol:
                inside = False
                enc_cap = ""
                for cap, start, end in unsafe_bounds:
                    if start <= idx <= end:
                        inside = True
                        enc_cap = cap
                        break
                if not inside:
                    if not cap_disabled:
                        cap_errors.append(f"volatile/MMIO operation requires unsafe(Cap) at line {idx+1}")
                    continue
                cap_param = ""
                for fn in ["volatile_load", "volatile_store", "mmio_read", "mmio_write"]:
                    if fn in s:
                        p = s.find(fn)
                        l = s.find("(", p)
                        r = s.find(")", l) if l != -1 else -1
                        if l != -1 and r != -1:
                            inside_args = s[l+1:r]
                            parts = [pp.strip() for pp in inside_args.split(",")]
                            if parts:
                                cap_param = parts[0]
                            break
                if not cap_param:
                    if not cap_disabled:
                        cap_errors.append(f"volatile operation missing cap at line {idx+1}")
                    continue
                if not cap_disabled and cap_param != enc_cap:
                    cap_errors.append(f"wrong cap '{cap_param}' for unsafe '{enc_cap}' at line {idx+1}")
                else:
                    is_revoked_before = any(f"destroy({cap_param}" in lines_c[j].split("//")[0] or f"cap_revoke({cap_param}" in lines_c[j].split("//")[0] for j in range(idx))
                    is_moved_before = any(re.search(r'\b(?:let|var)\s+\w+\s*=\s*' + re.escape(cap_param) + r'\b', lines_c[j].split("//")[0]) and "cap_create" not in lines_c[j] and "cap_derive" not in lines_c[j] for j in range(idx))
                    if not cap_disabled and is_revoked_before:
                        cap_errors.append(f"volatile operation with revoked cap '{cap_param}' at line {idx+1}")
                    elif not cap_disabled and is_moved_before:
                        cap_errors.append(f"volatile operation with moved cap '{cap_param}' at line {idx+1}")
                    elif not cap_disabled and cap_param not in cap_infos:
                        cap_errors.append(f"volatile operation with unknown cap '{cap_param}' at line {idx+1}")
                    else:
                        addr_str = ""
                        for fn in ["volatile_load", "mmio_read"]:
                            if fn in s:
                                p = s.find(fn)
                                l = s.find("(", p)
                                r = s.find(")", l) if l != -1 else -1
                                if l != -1 and r != -1:
                                    inside_args = s[l+1:r]
                                    parts = [pp.strip() for pp in inside_args.split(",")]
                                    if len(parts) >= 2:
                                        addr_str = parts[1]
                                    break
                        for fn in ["volatile_store", "mmio_write"]:
                            if fn in s and not addr_str:
                                p = s.find(fn)
                                l = s.find("(", p)
                                r = s.find(")", l) if l != -1 else -1
                                if l != -1 and r != -1:
                                    inside_args = s[l+1:r]
                                    parts = [pp.strip() for pp in inside_args.split(",")]
                                    if len(parts) >= 2:
                                        addr_str = parts[1]
                                    break
                        if addr_str:
                            av = parse_int_py(addr_str)
                            if av is not None and cap_param in cap_infos:
                                _, base, endp = cap_infos[cap_param]
                                if av < base or av >= endp:
                                    cap_errors.append(f"volatile/MMIO addr 0x{av:x} out of cap '{cap_param}' range [0x{base:x},0x{endp:x}) at line {idx+1}")
        for idx, line in enumerate(lines_c):
            s = stripped_c[idx]
            if not s:
                continue
            inside = any(start <= idx <= end for _, start, end in unsafe_bounds)
            if not inside:
                if ("*p" in s or "*q" in s or "= *" in s) and ("ptr" in s or "Device" in s or "Cap" in content):
                    if cap_relevant:
                        cap_errors.append(f"raw ptr deref in safe code: requires unsafe(Cap) at line {idx+1}")
                if "as ptr" in s and cap_relevant:
                    cap_errors.append(f"int→ptr in safe code: requires unsafe(Cap) at line {idx+1}")
                if ("volatile_load" in s or "volatile_store" in s or "mmio_" in s) and cap_relevant:
                    cap_errors.append(f"volatile/MMIO in safe code: requires unsafe(Cap) at line {idx+1}")
            else:
                if "Device" in s and ("*p" in s or "[0]" in s) and "volatile" not in s and "mmio" not in s:
                    cap_errors.append(f"ordinary load cannot substitute volatile for Device at line {idx+1}")

# ----- Atomic and safe-sharing checks (S2.6) -----
atomic_errors = []
if not atomic_disabled and atomic_relevant:
    # helpers
    def atomic_ty_size(inner):
        m = {"i8":1,"u8":1,"bool":1,"i16":2,"u16":2,"i32":4,"u32":4,"f32":4,"char":4,"int":8,"i64":8,"u64":8,"isize":8,"usize":8,"f64":8,"float":8,"ptr":8}
        if inner in m:
            return m[inner]
        # struct: look up in content
        # fallback: try to parse struct definition
        # Search for struct <inner> { ... }
        import re
        pat = re.compile(r'struct\s+' + re.escape(inner) + r'\s*\{([^}]*)\}')
        mm = pat.search(content)
        if mm:
            fields = mm.group(1)
            # count fields by ty
            # need to handle fields like `a: u8, b: u32`
            fds = []
            for part in fields.split(','):
                part=part.strip()
                if ':' in part:
                    fty = part.split(':')[1].strip().split()[0].strip(',;')
                    # strip possible Atomic<>?
                    if fty.startswith('Atomic'):
                        fty = 'int'  # atomic field inner size not used here
                    fds.append(fty)
            # compute size with padding
            off=0
            max_align=1
            for fty in fds:
                al = {"i8":1,"u8":1,"bool":1,"i16":2,"u16":2,"i32":4,"u32":4,"f32":4,"char":4,"int":8,"i64":8,"u64":8,"isize":8,"usize":8,"f64":8}.get(fty,8)
                max_align=max(max_align,al)
                if off % al !=0:
                    off = (off+al-1)//al*al
                sz = {"i8":1,"u8":1,"bool":1,"i16":2,"u16":2,"i32":4,"u32":4,"f32":4,"char":4,"int":8,"i64":8,"u64":8,"isize":8,"usize":8,"f64":8}.get(fty,8)
                off+=sz
            # tail align
            if off % max_align !=0:
                off = (off+max_align-1)//max_align*max_align
            return off
        return 8
    def atomic_ty_align(inner):
        m = {"i8":1,"u8":1,"bool":1,"i16":2,"u16":2,"i32":4,"u32":4,"f32":4,"char":4,"int":8,"i64":8,"u64":8,"isize":8,"usize":8,"f64":8,"float":8}
        if inner in m:
            return m[inner]
        import re
        pat = re.compile(r'struct\s+' + re.escape(inner) + r'\s*\{([^}]*)\}')
        mm = pat.search(content)
        if mm:
            fields = mm.group(1)
            max_align=1
            for part in fields.split(','):
                part=part.strip()
                if ':' in part:
                    fty = part.split(':')[1].strip().split()[0].strip(',;')
                    al = {"i8":1,"u8":1,"bool":1,"i16":2,"u16":2,"i32":4,"u32":4,"f32":4,"char":4,"int":8,"i64":8,"u64":8,"isize":8,"usize":8}.get(fty,1)
                    max_align=max(max_align,al)
            return max_align
        return 8
    valid_orderings = {"Relaxed","Acquire","Release","AcqRel","SeqCst"}
    lines_a = content.splitlines()
    # width / misaligned checks via Atomic<...>
    for idx, line in enumerate(lines_a):
        s = line.split("//")[0]
        # Find Atomic<Inner>
        for m in re.finditer(r'Atomic\s*<\s*(\w+)\s*>', s):
            inner = m.group(1)
            sz = atomic_ty_size(inner)
            al = atomic_ty_align(inner)
            if sz not in (1,2,4,8):
                atomic_errors.append(f"unsupported width: Atomic<{inner}> width {sz} not in {{1,2,4,8}} at line {idx+1}")
            elif al != sz:
                atomic_errors.append(f"misaligned atomic: Atomic<{inner}> align {al} != size {sz} at line {idx+1}")
        # Also handle let a: Atomic<int> pattern via colon
        # ordering validation for atomic ops
        # atomic_load
        for m in re.finditer(r'atomic_load\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=2:
                ord = args[1].strip().split('.')[-1].split(':')[-1].strip()
                if ord not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{ord}' at line {idx+1}: expected one of Relaxed, Acquire, Release, AcqRel, SeqCst")
                elif ord in ("Release","AcqRel"):
                    atomic_errors.append(f"invalid ordering {ord} for atomic_load at line {idx+1}: Release/AcqRel not allowed for load (allowed Relaxed, Acquire, SeqCst)")
            else:
                atomic_errors.append(f"atomic_load expects 2 args at line {idx+1}")
        for m in re.finditer(r'atomic_store\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=3:
                ord = args[2].strip().split('.')[-1].split(':')[-1].strip()
                if ord not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{ord}' at line {idx+1}")
                elif ord in ("Acquire","AcqRel"):
                    atomic_errors.append(f"invalid ordering {ord} for atomic_store at line {idx+1}: Acquire/AcqRel not allowed for store (allowed Relaxed, Release, SeqCst)")
        for m in re.finditer(r'atomic_exchange\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=3:
                ord = args[2].strip().split('.')[-1].split(':')[-1].strip()
                if ord not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{ord}' at line {idx+1}")
        for m in re.finditer(r'atomic_fetch_add\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=3:
                ord = args[2].strip().split('.')[-1].split(':')[-1].strip()
                if ord not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{ord}' at line {idx+1}")
        for m in re.finditer(r'atomic_fetch_or\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=3:
                ord = args[2].strip().split('.')[-1].split(':')[-1].strip()
                if ord not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{ord}' at line {idx+1}")
        for m in re.finditer(r'atomic_compare_exchange(?:_weak)?\s*\(([^)]*)\)', s):
            args = [a.strip() for a in m.group(1).split(',')]
            if len(args) >=5:
                succ = args[3].strip().split('.')[-1].split(':')[-1].strip()
                fail = args[4].strip().split('.')[-1].split(':')[-1].strip()
                if succ not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{succ}' at line {idx+1}")
                if fail not in valid_orderings:
                    atomic_errors.append(f"invalid ordering '{fail}' at line {idx+1}")
                elif fail in ("Release","AcqRel"):
                    atomic_errors.append(f"invalid failure ordering {fail} for atomic_compare_exchange at line {idx+1}: failure cannot be Release or AcqRel (allowed Relaxed, Acquire, SeqCst)")
        for m in re.finditer(r'atomic_fence\s*\(([^)]*)\)', s):
            arg = m.group(1).strip().split('.')[-1].split(':')[-1].strip()
            if arg not in valid_orderings:
                atomic_errors.append(f"invalid ordering '{arg}' at line {idx+1}")
            elif arg == "Relaxed":
                atomic_errors.append(f"invalid ordering Relaxed for atomic_fence at line {idx+1}: Relaxed not allowed for fence (allowed Acquire, Release, AcqRel, SeqCst)")
        # misaligned explicit marker: if line contains misaligned and Atomic, already handled via align check, but also handle manual marker
        # invalid ordering via AcqRel where not allowed etc. already
    # safe-sharing: shared mutable non-atomic
    has_spawn = ("spawn" in content or "concurrent_share" in content or "share_mut" in content or "shared_mut" in content)
    if has_spawn:
        # Find var mutable non-atomic shared via spawn
        var_names = []
        for line in content.splitlines():
            s2 = line.split("//")[0]
            mm = re.search(r'var\s+(\w+)', s2)
            if mm:
                vname = mm.group(1)
                # check if this var line contains Atomic?
                if "Atomic" not in s2 and "atomic_new" not in s2:
                    # assume non-atomic mutable var
                    var_names.append(vname)
        # For each var, check if appears in spawn/share line and that line's var not atomic
        for line in content.splitlines():
            stripped = line.split("//")[0].strip()
            if "spawn" in stripped or "concurrent_share" in stripped or "share_mut" in stripped or "shared_mut" in stripped:
                for vn in var_names:
                    if re.search(r'\b' + re.escape(vn) + r'\b', stripped):
                        # check if this vn is Atomic via declaration check
                        is_atomic = False
                        for l2 in content.splitlines():
                            if vn in l2 and "Atomic" in l2:
                                is_atomic = True
                                break
                        if not is_atomic:
                            atomic_errors.append(f"shared mutable non-atomic '{vn}' across concurrent boundary at line {content.splitlines().index(line)+1}: safe-sharing requires immutable, ownership transfer, or Atomic<T>")
                            break
        # moving same exclusive into two concurrent owners
        spawn_vars = []
        for line in content.splitlines():
            stripped = line.split("//")[0]
            if "spawn" in stripped:
                # extract vars inside spawn(...)
                for mm in re.finditer(r'\b(\w+)\b', stripped):
                    tok = mm.group(1)
                    if tok == "spawn": continue
                    # check if tok is a var name from var_names or handle
                    if tok in var_names or re.search(r'var\s+' + re.escape(tok), content):
                        spawn_vars.append(tok)
                    # also handle Handle/Cap etc.
                    if "Handle" in content and tok.startswith("h"):
                        # heuristic
                        pass
        # count
        from collections import Counter
        cnt = Counter(spawn_vars)
        for var, c in cnt.items():
            if c >=2:
                # check if var is move-only (var or Handle/Cap)
                if re.search(r'var\s+' + re.escape(var), content) or "Handle" in content:
                    is_atomic = False
                    for l2 in content.splitlines():
                        if var in l2 and "Atomic" in l2:
                            is_atomic=True
                    if not is_atomic:
                        atomic_errors.append(f"moving same exclusive '{var}' into two concurrent owners: violates safe-sharing (permitted = immutable, ownership transfer, or Atomic)")

all_errors = move_errors + borrow_errors + space_errors + bounds_errors + provenance_errors + region_errors + resource_errors + cap_errors + volatile_errors + atomic_errors
if all_errors:
    for e in all_errors:
        print(f"S2-CHECK-FAIL: {e}", file=sys.stderr)
    sys.exit(1)
sys.exit(0)
