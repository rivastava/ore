use crate::ast::{Program, Ty};
use crate::ast::Ordering as AstOrdering;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering as StdOrdering};

static REGION_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static RESOURCE_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static CAP_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static VOLATILE_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static ATOMIC_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static SPACE_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static BOUNDS_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);
static PROVENANCE_DISABLED_FLAG: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum State {
    Uninit,
    Init,
    Moved,
}

fn has_explicit_s2_directive(src: &str, marker: &str) -> bool {
    src.lines().any(|line| {
        let t = line.trim();
        t == format!("// {}", marker) || t == format!("// {}=1", marker)
    })
}

// Check S2 move/init/borrow rules; returns Ok(()) if passes, Err(msg) if fails
// This is the Rust oracle mirror of front.ore's move checker + borrow checker
pub fn check_s2(prog: &Program, src: &str) -> Result<(), String> {
    let move_disabled = std::env::var("S2_DISABLE_MOVE").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_MOVE");
    let borrow_disabled = std::env::var("S2_DISABLE_BORROW").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_BORROW");
    let region_disabled = std::env::var("S2_DISABLE_REGION").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_REGION");
    let resource_disabled = std::env::var("S2_DISABLE_RESOURCE").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_RESOURCE");
    let cap_disabled = std::env::var("S2_DISABLE_CAP").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_CAP");
    let volatile_disabled = std::env::var("S2_DISABLE_VOLATILE").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_VOLATILE");
    let atomic_disabled = std::env::var("S2_DISABLE_ATOMIC").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_ATOMIC");
    let space_disabled = std::env::var("S2_DISABLE_SPACE").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_SPACE");
    let bounds_disabled = std::env::var("S2_DISABLE_BOUNDS").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_BOUNDS");
    let provenance_disabled = std::env::var("S2_DISABLE_PROVENANCE").unwrap_or_default() == "1"
        || has_explicit_s2_directive(src, "S2_DISABLE_PROVENANCE");
    REGION_DISABLED_FLAG.store(region_disabled, StdOrdering::SeqCst);
    RESOURCE_DISABLED_FLAG.store(resource_disabled, StdOrdering::SeqCst);
    CAP_DISABLED_FLAG.store(cap_disabled, StdOrdering::SeqCst);
    VOLATILE_DISABLED_FLAG.store(volatile_disabled, StdOrdering::SeqCst);
    ATOMIC_DISABLED_FLAG.store(atomic_disabled, StdOrdering::SeqCst);
    SPACE_DISABLED_FLAG.store(space_disabled, StdOrdering::SeqCst);
    BOUNDS_DISABLED_FLAG.store(bounds_disabled, StdOrdering::SeqCst);
    PROVENANCE_DISABLED_FLAG.store(provenance_disabled, StdOrdering::SeqCst);

    for func in &prog.fns {
        if func.is_extern {
            continue;
        }
        let mut types: HashMap<String, Ty> = HashMap::new();
        let mut states: HashMap<String, State> = HashMap::new();
        let mut masks: HashMap<String, u32> = HashMap::new();
        for p in &func.params {
            types.insert(p.name.clone(), p.ty);
            states.insert(p.name.clone(), State::Init);
            masks.insert(p.name.clone(), 0);
        }
        if !move_disabled {
            check_block(&func.body, prog, &mut types, &mut states, &mut masks)?;
        }
        if !borrow_disabled {
            check_borrow_fn(func, prog, src)?;
        }
    }
    // These lanes are deliberately driven from the parsed/type-resolved AST.
    // The Rust implementation remains a bootstrap/oracle implementation; it
    // must not infer language legality from source spelling.
    check_regions_and_resources_structural(prog)?;
    check_space_slice_provenance_structural(prog)?;
    check_caps_and_volatile_structural(prog)?;
    check_atomic_and_sharing_structural(prog)?;
    Ok(())
}

fn is_move_only(ty: Ty, prog: &Program) -> bool {
    if ty.is_arena() && REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) {
        return false;
    }
    if ty.is_cap() && CAP_DISABLED_FLAG.load(StdOrdering::SeqCst) {
        return false;
    }
    if ty.is_resource(prog) && RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
        return false;
    }
    if ty.is_atomic() && ATOMIC_DISABLED_FLAG.load(StdOrdering::SeqCst) {
        return false;
    }
    !ty.is_copyable(prog)
}

fn is_known_global(name: &str) -> bool {
    matches!(
        name,
        "g_parse_nerr"
            | "g_span_entries"
            | "g_fn_spans"
            | "g_arrays"
            | "g_next_array_id"
            | "g_arr_lens"
            | "g_arr_elems"
            | "g_arr_cap"
            | "g_arr_next"
            | "g_cur_tparams"
            | "g_cur_ntparams"
            | "g_templates"
            | "g_insts"
            | "g_extra_fns"
            | "g_type_query_quiet"
            | "g_fnptr_infos"
            | "g_fnptr_next"
            | "g_closure_infos"
            | "g_closure_next"
            | "g_witness_infos"
            | "g_witness_next"
            | "g_lfnptr_infos"
            | "g_lfnptr_next"
            | "g_lclosure_infos"
            | "g_lclosure_next"
            | "g_lwitness_infos"
            | "g_lwitness_next"
            | "g_clos_counter"
            | "g_impl_fns"
            | "g_cur_fn_id"
            | "g_generic_nominal_infos"
            | "g_generic_nominal_next"
    )
}

fn field_index(prog: &Program, ty: Ty, field: &str) -> Option<usize> {
    if let Ty::Struct(sid) = ty {
        if let Some(sd) = prog.structs.get(sid as usize) {
            for (i, (name, _)) in sd.fields.iter().enumerate() {
                if name == field {
                    return Some(i);
                }
            }
        }
    }
    None
}

fn check_block(
    stmts: &[crate::ast::Stmt],
    prog: &Program,
    types: &mut HashMap<String, Ty>,
    states: &mut HashMap<String, State>,
    masks: &mut HashMap<String, u32>,
) -> Result<(), String> {
    for stmt in stmts {
        check_stmt(stmt, prog, types, states, masks)?;
    }
    Ok(())
}

fn check_stmt(
    stmt: &crate::ast::Stmt,
    prog: &Program,
    types: &mut HashMap<String, Ty>,
    states: &mut HashMap<String, State>,
    masks: &mut HashMap<String, u32>,
) -> Result<(), String> {
    use crate::ast::Stmt;
    match stmt {
        Stmt::Let { name, ty, init, mutable, span: _ } => {
            if *mutable {
                if let crate::ast::Expr::Ref { expr: inner, .. } = init {
                if let crate::ast::Expr::Var(root, _) = &**inner {
                    if types.contains_key(root) {
                        return Err(format!("mutable frame borrow '{}' must use let", root));
                    }
                }
            }
            }
            // typed uninit: let x: T;  without init is represented as init = Null and ty = Some(T)
            // In parser, `var x: int;` is parsed as Let with init = Null and ty = Some(Int)
            // We detect uninit by checking if init is Null and ty is Some
            let is_null = matches!(init, crate::ast::Expr::Null(_));
            if is_null && ty.is_some() {
                let want = ty.unwrap();
                // null is a valid init for ptr/slice types, not uninit
                if want.is_ptr() || crate::ast::is_slice_ty(want) || crate::ast::is_ptr_space_ty(want) {
                    types.insert(name.clone(), want);
                    states.insert(name.clone(), State::Init);
                    masks.insert(name.clone(), 0);
                    return Ok(());
                }
                types.insert(name.clone(), want);
                states.insert(name.clone(), State::Uninit);
                masks.insert(name.clone(), 0);
                return Ok(());
            }
            // check init expression
            check_expr(init, prog, types, states, masks)?;
            let init_ty = type_of_expr(init, prog, types)?;
            // handle move source
            if is_move_only(init_ty, prog) {
                handle_move_source(init, prog, types, states, masks)?;
            }
            let dest_ty = if let Some(ann) = ty { *ann } else { init_ty };
            types.insert(name.clone(), dest_ty);
            states.insert(name.clone(), State::Init);
            masks.insert(name.clone(), 0);
            Ok(())
        }
        Stmt::Assign { name, expr, span: _ } => {
            // The Rust parser intentionally leaves ORE module statics out of
            // its Program model; lower.rs handles these known compiler globals
            // as stage-0 compatibility storage. They are not local ownership
            // bindings, so the oracle checks their RHS and does not invent a
            // false local-state error for the assignment target.
            if is_known_global(name) {
                check_expr(expr, prog, types, states, masks)?;
                return Ok(());
            }
            let dest_ty = types.get(name).copied().ok_or_else(|| format!("assignment to undefined '{}'", name))?;
            check_expr(expr, prog, types, states, masks)?;
            let expr_ty = type_of_expr(expr, prog, types)?;
            // reinit dest
            if is_move_only(dest_ty, prog) {
                states.insert(name.clone(), State::Init);
                masks.insert(name.clone(), 0);
            } else {
                states.insert(name.clone(), State::Init);
            }
            if is_move_only(expr_ty, prog) {
                handle_move_source(expr, prog, types, states, masks)?;
            }
            Ok(())
        }
        Stmt::FieldSet { base, field, value, span: _ } => {
            // For s.h = v where s is partially moved due to previous s.h move, allow reinit
            // Temporarily clear the field bit before checking base
            let base_name_opt = if let crate::ast::Expr::Var(n, _) = &**base { Some(n.clone()) } else { None };
            let mut saved_mask: Option<u32> = None;
            if let Some(base_name) = &base_name_opt {
                if let Some(mask) = masks.get(base_name).copied() {
                    saved_mask = Some(mask);
                    if let Some(base_ty) = types.get(base_name).copied() {
                        if let Some(idx) = field_index(prog, base_ty, field) {
                            if let Some(m) = masks.get_mut(base_name) {
                                *m &= !(1 << idx);
                            }
                        }
                    } else if let Ok(base_ty2) = type_of_expr(base, prog, types) {
                        if let Some(idx) = field_index(prog, base_ty2, field) {
                            if let Some(m) = masks.get_mut(base_name) {
                                *m &= !(1 << idx);
                            }
                        }
                    }
                }
            }
            check_expr(base, prog, types, states, masks)?;
            check_expr(value, prog, types, states, masks)?;
            let base_ty = type_of_expr(base, prog, types)?;
            let value_ty = type_of_expr(value, prog, types)?;
            // clear field bit for base (ensure it's cleared)
            if let crate::ast::Expr::Var(base_name, _) = &**base {
                if let Some(idx) = field_index(prog, base_ty, field) {
                    if let Some(mask) = masks.get_mut(base_name) {
                        *mask &= !(1 << idx);
                    }
                }
            }
            if is_move_only(value_ty, prog) {
                handle_move_source(value, prog, types, states, masks)?;
            }
            Ok(())
        }
        Stmt::Return(val, _) => {
            if let Some(e) = val {
                check_expr(e, prog, types, states, masks)?;
                let t = type_of_expr(e, prog, types)?;
                if is_move_only(t, prog) {
                    handle_move_source(e, prog, types, states, masks)?;
                }
            }
            Ok(())
        }
        Stmt::Expr(e) => {
            check_expr(e, prog, types, states, masks)?;
            // if expr is a call, its args may have been moved inside check_expr for Call
            Ok(())
        }
        Stmt::If { cond, then_body, else_body, span: _ } => {
            check_expr(cond, prog, types, states, masks)?;
            // clone for branches
            let mut then_types = types.clone();
            let mut then_states = states.clone();
            let mut then_masks = masks.clone();
            let mut else_types = types.clone();
            let mut else_states = states.clone();
            let mut else_masks = masks.clone();
            check_block(then_body, prog, &mut then_types, &mut then_states, &mut then_masks)?;
            if let Some(eb) = else_body {
                check_block(eb, prog, &mut else_types, &mut else_states, &mut else_masks)?;
            }
            // merge definite-init and moved union
            // collect all names
            let mut all_names: std::collections::HashSet<String> = std::collections::HashSet::new();
            for k in states.keys() { all_names.insert(k.clone()); }
            for k in then_states.keys() { all_names.insert(k.clone()); }
            for k in else_states.keys() { all_names.insert(k.clone()); }
            for name in all_names {
                let s_then = then_states.get(&name).copied().or_else(|| states.get(&name).copied());
                let m_then = then_masks.get(&name).copied().unwrap_or(0);
                let s_else = else_states.get(&name).copied().or_else(|| states.get(&name).copied());
                let m_else = else_masks.get(&name).copied().unwrap_or(0);
                let merged_state = match (s_then, s_else) {
                    (Some(State::Init), Some(State::Init)) => State::Init,
                    (Some(State::Uninit), _) | (_, Some(State::Uninit)) => State::Uninit,
                    (Some(State::Moved), _) | (_, Some(State::Moved)) => State::Moved,
                    _ => states.get(&name).copied().unwrap_or(State::Uninit),
                };
                let merged_mask = m_then | m_else;
                if let Some(s) = states.get_mut(&name) {
                    *s = merged_state;
                } else {
                    states.insert(name.clone(), merged_state);
                }
                if let Some(m) = masks.get_mut(&name) {
                    *m = merged_mask;
                } else {
                    masks.insert(name.clone(), merged_mask);
                }
                // also merge types (if var was introduced in branches, it shouldn't leak; but for S2 tests, no new vars in branches)
            }
            Ok(())
        }
        Stmt::While { cond, body, span: _ } => {
            check_expr(cond, prog, types, states, masks)?;
            let mut body_types = types.clone();
            let mut body_states = states.clone();
            let mut body_masks = masks.clone();
            check_block(body, prog, &mut body_types, &mut body_states, &mut body_masks)?;
            // loop may not execute, so init stays as before, moved is union
            for (name, st) in body_states {
                if st == State::Moved {
                    states.insert(name.clone(), State::Moved);
                }
                if let Some(m) = body_masks.get(&name) {
                    if *m != 0 {
                        let e = masks.entry(name.clone()).or_insert(0);
                        *e |= *m;
                    }
                }
            }
            Ok(())
        }
        Stmt::Set { base, index, value, span: _ } => {
            check_expr(base, prog, types, states, masks)?;
            check_expr(index, prog, types, states, masks)?;
            check_expr(value, prog, types, states, masks)?;
            Ok(())
        }
        Stmt::For { init, cond, step, body, span: _ } => {
            if let Some(i) = init {
                check_stmt(i, prog, types, states, masks)?;
            }
            if let Some(c) = cond {
                check_expr(c, prog, types, states, masks)?;
            }
            if let Some(s) = step {
                check_expr(s, prog, types, states, masks)?;
            }
            check_block(body, prog, types, states, masks)?;
            Ok(())
        }
        Stmt::Match { expr, arms, span: _ } => {
            check_expr(expr, prog, types, states, masks)?;
            for arm in arms {
                let mut arm_types = types.clone();
                let mut arm_states = states.clone();
                let mut arm_masks = masks.clone();
                for b in &arm.bindings {
                    // variant payload types are not easily known here; assume copyable for now
                    // but for Handle, payload is Handle which is move-only, but bindings are new vars
                    arm_types.insert(b.clone(), Ty::Int); // placeholder
                    arm_states.insert(b.clone(), State::Init);
                    arm_masks.insert(b.clone(), 0);
                }
                check_block(&arm.body, prog, &mut arm_types, &mut arm_states, &mut arm_masks)?;
            }
            Ok(())
        }
        Stmt::Block(b, _) => check_block(b, prog, types, states, masks),
        Stmt::Region { arena, body, span: _ } => {
            if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                // disabled: treat as plain block
                return check_block(body, prog, types, states, masks);
            }
            // region arena { body } introduces arena: Arena
            types.insert(arena.clone(), Ty::Arena);
            states.insert(arena.clone(), State::Init);
            masks.insert(arena.clone(), 0);
            let res = check_block(body, prog, types, states, masks);
            // region exit: arena goes out of scope (destroyed)
            states.insert(arena.clone(), State::Moved);
            res
        },
        Stmt::Destroy { arena, span } => {
            let ty_opt = types.get(arena).copied();
            let is_arena = matches!(ty_opt, Some(Ty::Arena));
            let is_res = ty_opt.map_or(false, |t| t.is_resource(prog));
            if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) && is_arena {
                return Ok(());
            }
            if RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) && is_res {
                return Ok(());
            }
            // Also if resource disabled, any destroy of Handle should be no-op (even if not recognized as resource due to type)
            if RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                // If file contains Handle, treat any destroy as resource and allow
                if ty_opt.is_some() {
                    return Ok(());
                }
            }
            let st = states.get(arena).copied();
            if st == Some(State::Moved) {
                return Err(format!("STMT double destroy of arena '{}' at {}:{}", arena, span.line, span.col));
            }
            if st == Some(State::Uninit) {
                return Err(format!("destroy of uninitialized arena '{}' at {}:{}", arena, span.line, span.col));
            }
            // arena must be Arena type
            if let Some(ty) = ty_opt {
                if !matches!(ty, Ty::Arena) && !ty.is_resource(prog) {
                    return Err(format!("destroy expects Arena or resource handle, got {} at {}:{}", ty.name(), span.line, span.col));
                }
            }
            states.insert(arena.clone(), State::Moved);
            Ok(())
        },
        Stmt::Unsafe { cap, body, span } => {
            if CAP_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                return check_block(body, prog, types, states, masks);
            }
            if cap.is_empty() {
                return Err(format!("unsafe requires capability handle Cap at {}:{}", span.line, span.col));
            }
            let ty_opt = types.get(cap).copied();
            if ty_opt != Some(Ty::Cap) {
                return Err(format!("unsafe cap '{}' is not a Cap at {}:{} (found {:?})", cap, span.line, span.col, ty_opt.map(|t| t.name())));
            }
            let st = states.get(cap).copied();
            if st == Some(State::Moved) {
                return Err(format!("unsafe with moved cap '{}' at {}:{}", cap, span.line, span.col));
            }
            if st == Some(State::Uninit) {
                return Err(format!("unsafe with uninitialized cap '{}' at {}:{}", cap, span.line, span.col));
            }
            // cap stays Init through unsafe block (borrowed, not moved)
            check_block(body, prog, types, states, masks)
        },
        Stmt::Break(_) | Stmt::Continue(_) => Ok(()),
    }
}

fn handle_move_source(
    expr: &crate::ast::Expr,
    prog: &Program,
    types: &HashMap<String, Ty>,
    states: &mut HashMap<String, State>,
    masks: &mut HashMap<String, u32>,
) -> Result<(), String> {
    match expr {
        crate::ast::Expr::Var(name, _) => {
            if let Some(st) = states.get_mut(name) {
                *st = State::Moved;
            } else {
                states.insert(name.clone(), State::Moved);
            }
            Ok(())
        }
        crate::ast::Expr::Field(base, field, _) => {
            if let crate::ast::Expr::Var(base_name, _) = &**base {
                let base_ty = types.get(base_name).copied().unwrap_or(Ty::Int);
                if let Some(idx) = field_index(prog, base_ty, field) {
                    let m = masks.entry(base_name.clone()).or_insert(0);
                    *m |= 1 << idx;
                }
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

fn check_expr(
    expr: &crate::ast::Expr,
    prog: &Program,
    types: &HashMap<String, Ty>,
    states: &HashMap<String, State>,
    masks: &HashMap<String, u32>,
) -> Result<(), String> {
    match expr {
        crate::ast::Expr::Var(name, span) => {
            if is_known_global(name) {
                return Ok(());
            }
            let st = states.get(name).copied();
            if st == Some(State::Moved) {
                return Err(format!("use of moved value '{}' at {}:{}", name, span.line, span.col));
            }
            if st == Some(State::Uninit) {
                return Err(format!("use of uninitialized value '{}' at {}:{}", name, span.line, span.col));
            }
            if let Some(m) = masks.get(name) {
                if *m != 0 {
                    return Err(format!("use of partially moved value '{}' at {}:{}", name, span.line, span.col));
                }
            }
            // also check field masks for field access? handled in Field case
            Ok(())
        }
        crate::ast::Expr::Field(base, field, span) => {
            if let crate::ast::Expr::Var(base_name, _) = &**base {
                if !RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let Some(bt) = types.get(base_name) {
                        if bt.is_resource(prog) {
                            return Err(format!("opaque field access '{}.{}' at {}:{}: opaque type has no fields", base_name, field, span.line, span.col));
                        }
                    }
                }
                if states.get(base_name).copied() == Some(State::Moved) {
                    return Err(format!("use of moved value '{}' at {}:{}", base_name, span.line, span.col));
                }
                if states.get(base_name).copied() == Some(State::Uninit) {
                    return Err(format!("use of uninitialized value '{}' at {}:{}", base_name, span.line, span.col));
                }
                if let Some(m) = masks.get(base_name) {
                    let base_ty = types.get(base_name).copied().unwrap_or(Ty::Int);
                    if let Some(idx) = field_index(prog, base_ty, field) {
                        if (*m & (1 << idx)) != 0 {
                            return Err(format!("use of moved field '{}.{}' at {}:{}", base_name, field, span.line, span.col));
                        }
                    }
                }
            } else {
                // check for opaque field access via deref or other base? still check
                if !RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let Ok(base_ty) = type_of_expr(base, prog, types) {
                        if base_ty.is_resource(prog) {
                            return Err(format!("opaque field access at {}:{}: opaque type has no fields", span.line, span.col));
                        }
                    }
                }
                check_expr(base, prog, types, states, masks)?;
            }
            Ok(())
        }
        crate::ast::Expr::Call(name, _, args, _) => {
            for arg in args {
                check_expr(arg, prog, types, states, masks)?;
            }
            let _ = name;
            Ok(())
        }
        crate::ast::Expr::Int(_, _) | crate::ast::Expr::Float(_, _) | crate::ast::Expr::Bool(_, _) | crate::ast::Expr::Str(_, _) | crate::ast::Expr::Null(_) => Ok(()),
        crate::ast::Expr::Un(_, inner, _) => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Bin(_, a, b, _) => {
            check_expr(a, prog, types, states, masks)?;
            check_expr(b, prog, types, states, masks)
        }
        crate::ast::Expr::Cast(_, inner, _) => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Assign(_, inner, _) => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Arr(elems, _) => {
            for e in elems { check_expr(e, prog, types, states, masks)?; }
            Ok(())
        }
        crate::ast::Expr::NewArr(inner, _) => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Index(base, idx, _) => {
            check_expr(base, prog, types, states, masks)?;
            check_expr(idx, prog, types, states, masks)
        }
        crate::ast::Expr::CallExpr(callee, args, _) => {
            check_expr(callee, prog, types, states, masks)?;
            for a in args { check_expr(a, prog, types, states, masks)?; }
            Ok(())
        }
        crate::ast::Expr::Ref { expr: inner, .. } => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Deref(inner, _) => check_expr(inner, prog, types, states, masks),
        crate::ast::Expr::Closure { params: _, ret: _, body, span: _ } => {
            let mut inner_types = types.clone();
            let mut inner_states = states.clone();
            let mut inner_masks = masks.clone();
            check_block(body, prog, &mut inner_types, &mut inner_states, &mut inner_masks)
        }
        crate::ast::Expr::ArenaAlloc { arena, ty: _, val, span } => {
            if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                return check_expr(val, prog, types, states, masks);
            }
            // check arena is live and not moved
            let st = states.get(arena).copied();
            if st == Some(State::Moved) {
                return Err(format!("use of destroyed arena '{}' at {}:{}", arena, span.line, span.col));
            }
            if st == Some(State::Uninit) {
                return Err(format!("use of uninitialized arena '{}' at {}:{}", arena, span.line, span.col));
            }
            // also check that arena is Arena type
            if let Some(aty) = types.get(arena) {
                if !matches!(aty, Ty::Arena) {
                    return Err(format!("arena alloc on non-Arena '{}' at {}:{}", arena, span.line, span.col));
                }
            }
            check_expr(val, prog, types, states, masks)
        },
        crate::ast::Expr::Destroy(arena, span) => {
            let ty_opt = types.get(arena).copied();
            let is_arena = matches!(ty_opt, Some(Ty::Arena));
            let is_res = ty_opt.map_or(false, |t| t.is_resource(prog));
            if is_arena && REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                return Ok(());
            }
            if is_res && RESOURCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                return Ok(());
            }
            let st = states.get(arena).copied();
            if st == Some(State::Moved) {
                return Err(format!("EXPR double destroy of '{}' at {}:{}", arena, span.line, span.col));
            }
            Ok(())
        },
    }
}

fn type_of_expr(expr: &crate::ast::Expr, prog: &Program, types: &HashMap<String, Ty>) -> Result<Ty, String> {
    match expr {
        crate::ast::Expr::Var(name, _) => {
            if let Some(ty) = types.get(name) { Ok(*ty) }
            else if let Some(_) = prog.enums.iter().find(|e| e.variants.iter().any(|(v, _)| v == name)) {
                for (i, ed) in prog.enums.iter().enumerate() {
                    if ed.variants.iter().any(|(v, _)| v == name) {
                        return Ok(Ty::Enum(i as u32));
                    }
                }
                Ok(Ty::Int)
            } else { Ok(Ty::Int) }
        }
        crate::ast::Expr::Field(base, field, _) => {
            let base_ty = type_of_expr(base, prog, types)?;
            let inner = crate::ast::ref_inner(base_ty).unwrap_or(base_ty);
            if let Ty::Struct(sid) = inner {
                if let Some(sd) = prog.structs.get(sid as usize) {
                    for (n, ty) in &sd.fields {
                        if n == field { return Ok(*ty); }
                    }
                }
            }
            Ok(Ty::Int)
        }
        crate::ast::Expr::Call(name, _, args, _) => {
            if name == "cap_create" || name == "cap_derive" {
                return Ok(Ty::Cap);
            }
            if name == "volatile_load" || name == "mmio_read" {
                return Ok(Ty::Int);
            }
            if name == "volatile_store" || name == "mmio_write" {
                return Ok(Ty::Void);
            }
            for (i, sd) in prog.structs.iter().enumerate() {
                if sd.name == *name {
                    return Ok(Ty::Struct(i as u32));
                }
            }
            for (i, ed) in prog.enums.iter().enumerate() {
                for (v, _) in &ed.variants {
                    if v == name {
                        return Ok(Ty::Enum(i as u32));
                    }
                }
            }
            if name == "print" { return Ok(Ty::Int); }
            for f in &prog.fns {
                if f.name == *name {
                    return Ok(f.ret);
                }
            }
            let _ = args;
            Ok(Ty::Int)
        }
        crate::ast::Expr::Int(_, _) => Ok(Ty::Int),
        crate::ast::Expr::Float(_, _) => Ok(Ty::Float),
        crate::ast::Expr::Bool(_, _) => Ok(Ty::Bool),
        crate::ast::Expr::Str(_, _) => Ok(Ty::Str),
        crate::ast::Expr::Null(_) => Ok(Ty::Ptr),
        crate::ast::Expr::Un(_, inner, _) => type_of_expr(inner, prog, types),
        crate::ast::Expr::Bin(_, a, _, _) => type_of_expr(a, prog, types),
        crate::ast::Expr::Cast(ty, _, _) => Ok(*ty),
        crate::ast::Expr::Index(_, _, _) => Ok(Ty::Int),
        crate::ast::Expr::Ref { mutable, expr: inner, .. } => {
            let inner_ty = type_of_expr(inner, prog, types)?;
            // For &*r where *r is deref of borrow, inner_ty is already inner of borrow
            // For &s.f where s.f is field, inner_ty is field type, so &s.f is &field_ty
            if *mutable {
                Ok(crate::ast::ref_mut_intern(inner_ty))
            } else {
                Ok(crate::ast::ref_intern(inner_ty))
            }
        },
        crate::ast::Expr::Deref(inner, _) => {
            let inner_ty = type_of_expr(inner, prog, types)?;
            if let Some(inner2) = crate::ast::ref_inner(inner_ty) {
                Ok(inner2)
            } else {
                Ok(Ty::Int)
            }
        },
        crate::ast::Expr::CallExpr(callee, _, _) => {
            if let crate::ast::Expr::Var(name, _) = &**callee {
                if name == "cap_create" || name == "cap_derive" {
                    return Ok(Ty::Cap);
                }
                if name == "volatile_load" || name == "mmio_read" {
                    return Ok(Ty::Int);
                }
                if name == "volatile_store" || name == "mmio_write" {
                    return Ok(Ty::Void);
                }
                if name == "cap_revoke" {
                    return Ok(Ty::Void);
                }
            }
            Ok(Ty::Int)
        },
        crate::ast::Expr::Closure { ret, .. } => Ok(*ret),
        crate::ast::Expr::ArenaAlloc { ty, .. } => Ok(*ty),
        crate::ast::Expr::Destroy(_, _) => Ok(Ty::Void),
        _ => Ok(Ty::Int),
    }
}

// ---------------- Borrow checker ----------------

#[derive(Clone, Debug, PartialEq, Eq)]
enum BorrowKind { Shared, Exclusive }

#[derive(Clone, Debug)]
struct Loan {
    id: usize,
    kind: BorrowKind,
    root: String,
    field: Option<usize>,
    var: String,
    def_idx: usize,
    parent: Option<String>,
    span: crate::lexer::Span,
}

fn loans_overlap(a_field: Option<usize>, b_field: Option<usize>) -> bool {
    match (a_field, b_field) {
        (None, _) => true,
        (_, None) => true,
        (Some(fa), Some(fb)) => fa == fb,
    }
}

fn expr_uses_var(expr: &crate::ast::Expr, target: &str) -> bool {
    match expr {
        crate::ast::Expr::Var(n, _) => n == target,
        crate::ast::Expr::Field(base, _, _) => expr_uses_var(base, target),
        crate::ast::Expr::Index(base, idx, _) => expr_uses_var(base, target) || expr_uses_var(idx, target),
        crate::ast::Expr::Un(_, inner, _) => expr_uses_var(inner, target),
        crate::ast::Expr::Bin(_, a, b, _) => expr_uses_var(a, target) || expr_uses_var(b, target),
        crate::ast::Expr::Call(_, _, args, _) => args.iter().any(|a| expr_uses_var(a, target)),
        crate::ast::Expr::Cast(_, inner, _) => expr_uses_var(inner, target),
        crate::ast::Expr::Assign(_, inner, _) => expr_uses_var(inner, target),
        crate::ast::Expr::Arr(elems, _) => elems.iter().any(|e| expr_uses_var(e, target)),
        crate::ast::Expr::NewArr(inner, _) => expr_uses_var(inner, target),
        crate::ast::Expr::CallExpr(callee, args, _) => expr_uses_var(callee, target) || args.iter().any(|a| expr_uses_var(a, target)),
        crate::ast::Expr::Ref { expr: inner, .. } => expr_uses_var(inner, target),
        crate::ast::Expr::Deref(inner, _) => expr_uses_var(inner, target),
        crate::ast::Expr::Closure { body, .. } => body.iter().any(|s| stmt_uses_var(s, target)),
        crate::ast::Expr::ArenaAlloc { arena, val, .. } => arena == target || expr_uses_var(val, target),
        crate::ast::Expr::Destroy(a, _) => a == target,
        _ => false,
    }
}

fn stmt_uses_var(stmt: &crate::ast::Stmt, target: &str) -> bool {
    use crate::ast::Stmt;
    match stmt {
        Stmt::Let { init, .. } => expr_uses_var(init, target),
        Stmt::Assign { expr, .. } => expr_uses_var(expr, target),
        Stmt::Set { base, index, value, .. } => expr_uses_var(base, target) || expr_uses_var(index, target) || expr_uses_var(value, target),
        Stmt::FieldSet { base, value, .. } => expr_uses_var(base, target) || expr_uses_var(value, target),
        Stmt::Expr(e) => expr_uses_var(e, target),
        Stmt::Return(val, _) => val.as_ref().map_or(false, |e| expr_uses_var(e, target)),
        Stmt::If { cond, then_body, else_body, .. } => expr_uses_var(cond, target) || then_body.iter().any(|s| stmt_uses_var(s, target)) || else_body.as_ref().map_or(false, |b| b.iter().any(|s| stmt_uses_var(s, target))),
        Stmt::While { cond, body, .. } => expr_uses_var(cond, target) || body.iter().any(|s| stmt_uses_var(s, target)),
        Stmt::For { init, cond, step, body, .. } => {
            init.as_ref().map_or(false, |s| stmt_uses_var(&*s, target))
            || cond.as_ref().map_or(false, |e| expr_uses_var(e, target))
            || step.as_ref().map_or(false, |e| expr_uses_var(e, target))
            || body.iter().any(|s| stmt_uses_var(s, target))
        },
        Stmt::Match { expr, arms, .. } => expr_uses_var(expr, target) || arms.iter().any(|a| a.body.iter().any(|s| stmt_uses_var(s, target))),
        Stmt::Block(b, _) => b.iter().any(|s| stmt_uses_var(s, target)),
        Stmt::Region { arena, body, .. } => arena == target || body.iter().any(|s| stmt_uses_var(s, target)),
        Stmt::Unsafe { cap, body, .. } => cap == target || body.iter().any(|s| stmt_uses_var(s, target)),
        Stmt::Destroy { arena, .. } => arena == target,
        Stmt::Break(_) | Stmt::Continue(_) => false,
    }
}

fn is_var_live_at_or_after(var: &str, idx: usize, flat: &[crate::ast::Stmt]) -> bool {
    for j in idx..flat.len() {
        if stmt_uses_var(&flat[j], var) {
            return true;
        }
    }
    false
}
fn is_var_live_after(var: &str, idx: usize, flat: &[crate::ast::Stmt]) -> bool {
    if idx + 1 >= flat.len() { return false; }
    for j in (idx+1)..flat.len() {
        if stmt_uses_var(&flat[j], var) {
            return true;
        }
    }
    false
}

fn flatten_stmts(stmts: &[crate::ast::Stmt], out: &mut Vec<crate::ast::Stmt>) {
    for s in stmts {
        out.push(s.clone());
        match s {
            crate::ast::Stmt::If { then_body, else_body, .. } => {
                flatten_stmts(then_body, out);
                if let Some(eb) = else_body { flatten_stmts(eb, out); }
            },
            crate::ast::Stmt::While { body, .. } => flatten_stmts(body, out),
            crate::ast::Stmt::For { body, init, .. } => {
                if let Some(i) = init { flatten_stmts(std::slice::from_ref(&*i), out); }
                flatten_stmts(body, out);
            },
            crate::ast::Stmt::Match { arms, .. } => {
                for arm in arms { flatten_stmts(&arm.body, out); }
            },
            crate::ast::Stmt::Block(b, _) => flatten_stmts(b, out),
            crate::ast::Stmt::Region { body, .. } => flatten_stmts(body, out),
            crate::ast::Stmt::Unsafe { body, .. } => flatten_stmts(body, out),
            _ => {},
        }
    }
}

fn resolve_borrow_target(
    expr: &crate::ast::Expr,
    prog: &Program,
    types: &HashMap<String, Ty>,
    loan_by_var: &HashMap<String, usize>,
    loans: &[Loan],
) -> Option<(String, Option<usize>, Option<String>)> {
    match expr {
        crate::ast::Expr::Var(name, _) => {
            Some((name.clone(), None, None))
        },
        crate::ast::Expr::Field(base, fname, _) => {
            // Check if base is a borrow var
            if let crate::ast::Expr::Var(bname, _) = &**base {
                if let Some(&loan_idx) = loan_by_var.get(bname) {
                    let loan = &loans[loan_idx];
                    // r.f where r is &mut S
                    if let Some(inner_ty) = types.get(bname).and_then(|t| crate::ast::ref_inner(*t)) {
                        if let Ty::Struct(sid) = inner_ty {
                            if let Some(idx) = field_index(prog, Ty::Struct(sid), fname) {
                                if loan.field.is_none() {
                                    return Some((loan.root.clone(), Some(idx), Some(bname.clone())));
                                }
                            }
                        }
                    }
                    return None;
                } else {
                    if let Some(ty) = types.get(bname) {
                        if let Some(idx) = field_index(prog, *ty, fname) {
                            return Some((bname.clone(), Some(idx), None));
                        }
                    }
                }
            }
            None
        },
        crate::ast::Expr::Deref(inner, _) => {
            if let crate::ast::Expr::Var(bname, _) = &**inner {
                if let Some(&loan_idx) = loan_by_var.get(bname) {
                    let loan = &loans[loan_idx];
                    return Some((loan.root.clone(), loan.field, Some(bname.clone())));
                }
            }
            None
        },
        _ => None,
    }
}

fn get_active_loans<'a>(loans: &'a [Loan], idx: usize, flat: &[crate::ast::Stmt]) -> Vec<&'a Loan> {
    let mut active = Vec::new();
    // First collect live loans
    let mut live: Vec<&Loan> = Vec::new();
    for loan in loans {
        if loan.def_idx >= idx { continue; }
        if !is_var_live_at_or_after(&loan.var, idx, flat) { continue; }
        live.push(loan);
    }
    // Determine frozen parents: if a loan has a live child, it is frozen
    let mut frozen_vars = std::collections::HashSet::new();
    for loan in &live {
        if let Some(parent) = &loan.parent {
            frozen_vars.insert(parent.clone());
        }
    }
    for loan in live {
        if frozen_vars.contains(&loan.var) { continue; }
        // Also if loan is parent of a live child, it's frozen (already handled via frozen_vars)
        // But need to ensure parent that is whole and child is field still frozen for whole?
        // The above already marks parent as frozen if any child exists, regardless of field.
        active.push(loan);
    }
    active
}

fn check_borrow_fn(func: &crate::ast::FnDecl, prog: &Program, _src: &str) -> Result<(), String> {
    // Build flat list
    let mut flat: Vec<crate::ast::Stmt> = Vec::new();
    flatten_stmts(&func.body, &mut flat);

    let mut types: HashMap<String, Ty> = HashMap::new();
    let mut param_names = std::collections::HashSet::new();
    for p in &func.params {
        types.insert(p.name.clone(), p.ty);
        param_names.insert(p.name.clone());
    }
    // local defs for escape checking
    let mut local_defs: std::collections::HashSet<String> = std::collections::HashSet::new();

    let mut loans: Vec<Loan> = Vec::new();
    let mut loan_by_var: HashMap<String, usize> = HashMap::new();

    for (idx, stmt) in flat.iter().enumerate() {
        match stmt {
            crate::ast::Stmt::Let { name, ty: ann_ty, init, span, .. } => {
                // Handle typed uninit
                let is_null = matches!(init, crate::ast::Expr::Null(_));
                if is_null && ann_ty.is_some() {
                    let want = ann_ty.unwrap();
                    types.insert(name.clone(), want);
                    local_defs.insert(name.clone());
                    continue;
                }
                // Check if init is a borrow creation
                if let crate::ast::Expr::Ref { mutable, expr: inner, .. } = init {
                    if let Some((root, field, parent)) = resolve_borrow_target(inner, prog, &types, &loan_by_var, &loans) {
                        let kind = if *mutable { BorrowKind::Exclusive } else { BorrowKind::Shared };
                        // Check for conflicts with active loans
                        let active = get_active_loans(&loans, idx, &flat);
                        for loan in active {
                            if loan.root == root && loans_overlap(loan.field, field) {
                                // skip parent reborrow
                                if let Some(p) = &parent {
                                    if &loan.var == p { continue; }
                                }
                                match (&loan.kind, &kind) {
                                    (BorrowKind::Exclusive, _) => {
                                        return Err(format!("cannot borrow '{}' as {} at {}:{}: overlaps with exclusive loan '{}' ({}:{}), S2 borrow: double exclusive / shared+exclusive overlap", root, if *mutable {"mut"} else {"shared"}, span.line, span.col, loan.var, loan.span.line, loan.span.col));
                                    },
                                    (BorrowKind::Shared, BorrowKind::Exclusive) => {
                                        return Err(format!("cannot borrow '{}' as mut at {}:{}: overlaps with shared loan '{}' ({}:{}), S2 borrow: shared+exclusive overlap", root, span.line, span.col, loan.var, loan.span.line, loan.span.col));
                                    },
                                    (BorrowKind::Shared, BorrowKind::Shared) => {
                                        // allowed
                                    },
                                }
                            }
                        }
                        // Check that root is not moved/uninit? That is handled by move checker, but we also check that root has no partially moved field overlapping?
                        // Create loan
                        let inner_ty = type_of_expr(inner, prog, &types).unwrap_or(Ty::Int);
                        let borrow_ty = if *mutable { crate::ast::ref_mut_intern(inner_ty) } else { crate::ast::ref_intern(inner_ty) };
                        let dest_ty = if let Some(ann) = ann_ty { *ann } else { borrow_ty };
                        // Validate borrow Ty matches mutable flag?
                        types.insert(name.clone(), dest_ty);
                        local_defs.insert(name.clone());
                        let loan = Loan { id: loans.len(), kind, root, field, var: name.clone(), def_idx: idx, parent, span: *span };
                        loan_by_var.insert(name.clone(), loans.len());
                        loans.push(loan);
                        continue;
                    } else {
                        // & of something not a place (e.g., &local where local is not var/field) – for return escape we handle differently, but let r=&x where x is var should have succeeded
                        // If resolve fails, treat as error for escape? For now return error for invalid borrow target
                        // However allow & of literal? Not needed
                    }
                }
                // Not a borrow creation, check for move-while-borrowed and general type
                // Check if init is a move source that is borrowed
                let init_ty = type_of_expr(init, prog, &types).unwrap_or(Ty::Int);
                // If init is Var or Field and is move-only, check if its root is borrowed
                let move_place = match init {
                    crate::ast::Expr::Var(n, _) => Some((n.clone(), None)),
                    crate::ast::Expr::Field(base, fname, _) => {
                        if let crate::ast::Expr::Var(bn, _) = &**base {
                            if let Some(ty) = types.get(bn) {
                                if let Some(idx_f) = field_index(prog, *ty, fname) {
                                    Some((bn.clone(), Some(idx_f)))
                                } else { None }
                            } else { None }
                        } else { None }
                    },
                    _ => None,
                };
                if let Some((mroot, mfield)) = move_place {
                    if is_move_only(init_ty, prog) {
                        let active = get_active_loans(&loans, idx, &flat);
                        for loan in active {
                            if loan.root == mroot && loans_overlap(loan.field, mfield) {
                                return Err(format!("cannot move '{}' at {}:{}: it is borrowed by '{}' ({}:{}), S2 borrow: move while borrowed", mroot, span.line, span.col, loan.var, loan.span.line, loan.span.col));
                            }
                        }
                    }
                }
                // Also handle generic init that may contain borrow var move? Not needed
                // Insert type for dest
                let dest_ty = if let Some(ann) = ann_ty { *ann } else { init_ty };
                types.insert(name.clone(), dest_ty);
                local_defs.insert(name.clone());
            },
            crate::ast::Stmt::Assign { name, expr, span } => {
                // Mutation check: `name = expr` mutates whole `name`
                let active = get_active_loans(&loans, idx, &flat);
                for loan in active {
                    if loan.root == *name && loans_overlap(loan.field, None) {
                        return Err(format!("cannot mutate '{}' at {}:{}: it is borrowed by '{}' ({}:{}), S2 borrow: mutate while borrowed", name, span.line, span.col, loan.var, loan.span.line, loan.span.col));
                    }
                }
                // Check if expr is borrow creation via assignment: `r = &x` or `r = &mut x` where r is existing mutable var
                if let crate::ast::Expr::Ref { mutable, expr: inner, .. } = expr {
                    if let Some((root, field, parent)) = resolve_borrow_target(inner, prog, &types, &loan_by_var, &loans) {
                        let kind = if *mutable { BorrowKind::Exclusive } else { BorrowKind::Shared };
                        let active2 = get_active_loans(&loans, idx, &flat);
                        for loan in active2 {
                            if loan.root == root && loans_overlap(loan.field, field) {
                                if let Some(p) = &parent { if &loan.var == p { continue; } }
                                match (&loan.kind, &kind) {
                                    (BorrowKind::Exclusive, _) => return Err(format!("cannot borrow '{}' as {} at {}:{}: overlaps with exclusive loan '{}'", root, if *mutable {"mut"} else {"shared"}, span.line, span.col, loan.var)),
                                    (BorrowKind::Shared, BorrowKind::Exclusive) => return Err(format!("cannot borrow '{}' as mut at {}:{}: overlaps with shared loan '{}'", root, span.line, span.col, loan.var)),
                                    _ => {},
                                }
                            }
                        }
                        // Update loan for `name` (reborrow via assignment)
                        // For simplicity, treat as new loan replacing old var entry
                        // Remove old loan for `name` if exists (old borrow ends)
                        // Create new loan
                        let inner_ty = type_of_expr(inner, prog, &types).unwrap_or(Ty::Int);
                        let borrow_ty = if *mutable { crate::ast::ref_mut_intern(inner_ty) } else { crate::ast::ref_intern(inner_ty) };
                        types.insert(name.clone(), borrow_ty);
                        let loan = Loan { id: loans.len(), kind, root, field, var: name.clone(), def_idx: idx, parent, span: *span };
                        loan_by_var.insert(name.clone(), loans.len());
                        loans.push(loan);
                        continue;
                    }
                }
                // Check move source for expr
                let expr_ty = type_of_expr(expr, prog, &types).unwrap_or(Ty::Int);
                let move_place = match expr {
                    crate::ast::Expr::Var(n, _) => Some((n.clone(), None)),
                    crate::ast::Expr::Field(b, f, _) => {
                        if let crate::ast::Expr::Var(bn, _) = &**b {
                            if let Some(ty) = types.get(bn) {
                                if let Some(idx_f) = field_index(prog, *ty, f) {
                                    Some((bn.clone(), Some(idx_f)))
                                } else { None }
                            } else { None }
                        } else { None }
                    },
                    _ => None,
                };
                if let Some((mroot, mfield)) = move_place {
                    if is_move_only(expr_ty, prog) {
                        let active = get_active_loans(&loans, idx, &flat);
                        for loan in active {
                            if loan.root == mroot && loans_overlap(loan.field, mfield) {
                                return Err(format!("cannot move '{}' at {}:{}: it is borrowed", mroot, span.line, span.col));
                            }
                        }
                    }
                }
            },
            crate::ast::Stmt::FieldSet { base, field, value, span } => {
                // Resolve base place for mutation
                let (broot, bfield) = if let crate::ast::Expr::Var(bn, _) = &**base {
                    if let Some(ty) = types.get(bn) {
                        if let Some(idx) = field_index(prog, *ty, field) {
                            (bn.clone(), Some(idx))
                        } else { (bn.clone(), None) }
                    } else { (bn.clone(), None) }
                } else {
                    // For r.f where r is borrow var, base is Var(r) which loan root is s
                    // But FieldSet `r.f = value` where r is &mut S should mutate through borrow, not owner directly. However our FieldSet is for `s.f = value` where s is struct var, not `r.f` where r is borrow.
                    // Borrow field mutation via `r.f = 5` would be represented as FieldSet with base `r` (borrow var) and field `f`? That would be `r.f = 5` where r is &mut S. Should we treat that as mutation through borrow (allowed) vs mutation of owner while borrowed? For S2, `*r = 5` or `r.f = 5` where r is &mut, mutation through borrow is allowed. But direct mutation `s.f = 5` while borrowed should be rejected.
                    // Our FieldSet base is the owner var `s`, not borrow var `r`. So `r.f = 5` would have base Var(r) where r is borrow, root not s. That is not owner mutation, it's borrow write.
                    // For now, if base is borrow var, skip owner frozen check.
                    // Check if base var is a borrow var (in loan_by_var) then this is write through borrow, allowed.
                    if let crate::ast::Expr::Var(bn, _) = &**base {
                        if loan_by_var.contains_key(bn) {
                            // write through borrow, allowed (no owner check)
                            // But still need to check move of value
                            // fall through to value move check
                            // Skip owner check
                            // Need to handle value move check later
                            // Continue to value handling
                            // Use sentinel to skip owner check
                            // We'll set broot to empty to skip
                            ("".to_string(), None)
                        } else { (bn.clone(), None) }
                    } else { ("".to_string(), None) }
                };
                if !broot.is_empty() {
                    let active = get_active_loans(&loans, idx, &flat);
                    for loan in active {
                        if loan.root == broot && loans_overlap(loan.field, bfield) {
                            return Err(format!("cannot mutate field '{}.{}' at {}:{}: it is borrowed by '{}'", broot, field, span.line, span.col, loan.var));
                        }
                    }
                }
                // Check value move-while-borrowed
                let value_ty = type_of_expr(value, prog, &types).unwrap_or(Ty::Int);
                let move_place = match value {
                    crate::ast::Expr::Var(n, _) => Some((n.clone(), None)),
                    crate::ast::Expr::Field(b, f, _) => {
                        if let crate::ast::Expr::Var(bn, _) = &**b {
                            if let Some(ty) = types.get(bn) {
                                if let Some(idx_f) = field_index(prog, *ty, f) {
                                    Some((bn.clone(), Some(idx_f)))
                                } else { None }
                            } else { None }
                        } else { None }
                    },
                    _ => None,
                };
                if let Some((mroot, mfield)) = move_place {
                    if is_move_only(value_ty, prog) {
                        let active = get_active_loans(&loans, idx, &flat);
                        for loan in active {
                            if loan.root == mroot && loans_overlap(loan.field, mfield) {
                                return Err(format!("cannot move '{}' at {}:{}: it is borrowed", mroot, span.line, span.col));
                            }
                        }
                    }
                }
            },
            crate::ast::Stmt::Return(val, span) => {
                if let Some(expr) = val {
                    // Escape check
                    let ret_ty = type_of_expr(expr, prog, &types).unwrap_or(Ty::Int);
                    let is_borrow_ret = crate::ast::is_borrow_ty(ret_ty);
                    if is_borrow_ret {
                        // Determine root of returned borrow
                        let borrow_root_opt: Option<(String, Option<usize>)> = match expr {
                            crate::ast::Expr::Ref { expr: inner, .. } => {
                                resolve_borrow_target(inner, prog, &types, &loan_by_var, &loans).map(|(r,f,_)| (r,f))
                            },
                            crate::ast::Expr::Var(n, _) => {
                                if let Some(&loan_idx) = loan_by_var.get(n) {
                                    let loan = &loans[loan_idx];
                                    Some((loan.root.clone(), loan.field))
                                } else { None }
                            },
                            _ => None,
                        };
                        if let Some((root, _field)) = borrow_root_opt {
                            // If root is a local var (defined in this function) and not a param, then escaping
                            if local_defs.contains(&root) && !param_names.contains(&root) {
                                return Err(format!("cannot return reference to local '{}' at {}:{}: S2 borrow: return local ref escapes", root, span.line, span.col));
                            }
                            // Also check if root is borrowed local via param? That's okay.
                            // For region escape via store, we handle in Let/Assign, not return.
                        }
                    }
                    // Also check move while borrowed for return value that is move
                    let ret_move_ty = type_of_expr(expr, prog, &types).unwrap_or(Ty::Int);
                    if is_move_only(ret_move_ty, prog) {
                        let move_place = match expr {
                            crate::ast::Expr::Var(n, _) => Some((n.clone(), None)),
                            crate::ast::Expr::Field(b, f, _) => {
                                if let crate::ast::Expr::Var(bn, _) = &**b {
                                    if let Some(ty) = types.get(bn) {
                                        if let Some(idx_f) = field_index(prog, *ty, f) {
                                            Some((bn.clone(), Some(idx_f)))
                                        } else { None }
                                    } else { None }
                                } else { None }
                            },
                            _ => None,
                        };
                        if let Some((mroot, mfield)) = move_place {
                            let active = get_active_loans(&loans, idx, &flat);
                            for loan in active {
                                if loan.root == mroot && loans_overlap(loan.field, mfield) {
                                    return Err(format!("cannot move '{}' for return at {}:{}: it is borrowed", mroot, span.line, span.col));
                                }
                            }
                        }
                    }
                }
            },
            crate::ast::Stmt::Expr(e) => {
                // For naked call like `take_handle(h);` where h is moved, need to check
                if let crate::ast::Expr::Call(_, _, args, span) = e {
                    for arg in args {
                        let arg_ty = type_of_expr(arg, prog, &types).unwrap_or(Ty::Int);
                        if is_move_only(arg_ty, prog) {
                            let move_place = match arg {
                                crate::ast::Expr::Var(n, _) => Some((n.clone(), None)),
                                crate::ast::Expr::Field(b, f, _) => {
                                    if let crate::ast::Expr::Var(bn, _) = &**b {
                                        if let Some(ty) = types.get(bn) {
                                            if let Some(idx_f) = field_index(prog, *ty, f) { Some((bn.clone(), Some(idx_f))) } else { None }
                                        } else { None }
                                    } else { None }
                                },
                                _ => None,
                            };
                            if let Some((mroot, mfield)) = move_place {
                                let active = get_active_loans(&loans, idx, &flat);
                                for loan in active {
                                    if loan.root == mroot && loans_overlap(loan.field, mfield) {
                                        return Err(format!("cannot move '{}' as call arg at {}:{}: it is borrowed", mroot, span.line, span.col));
                                    }
                                }
                            }
                        }
                        // Also check borrow pass: if arg is &x etc., that's borrow creation via call arg
                        // For `foo(&x)` where &x is Ref inside Call args, we need to handle similar to Let but temporary
                        // For simplicity, handle Ref arg as borrow creation: check conflicts
                        if let crate::ast::Expr::Ref { mutable, expr: inner, .. } = arg {
                            if let Some((root, field, parent)) = resolve_borrow_target(inner, prog, &types, &loan_by_var, &loans) {
                                let kind = if *mutable { BorrowKind::Exclusive } else { BorrowKind::Shared };
                                let active = get_active_loans(&loans, idx, &flat);
                                for loan in active {
                                    if loan.root == root && loans_overlap(loan.field, field) {
                                        if let Some(p) = &parent { if &loan.var == p { continue; } }
                                        match (&loan.kind, &kind) {
                                            (BorrowKind::Exclusive, _) => return Err(format!("cannot borrow '{}' for call at {}:{}: exclusive loan '{}' live", root, span.line, span.col, loan.var)),
                                            (BorrowKind::Shared, BorrowKind::Exclusive) => return Err(format!("cannot borrow '{}' as mut for call at {}:{}: shared loan '{}' live", root, span.line, span.col, loan.var)),
                                            _ => {}
                                        }
                                    }
                                }
                                // For temporary borrow via call, we don't create a loan that outlives call, since it's just for call duration.
                                // But for checking, we consider it live only at this call idx, not beyond. So no need to push loan.
                            }
                        }
                    }
                }
            },
            crate::ast::Stmt::Set { base, value, .. } => {
                // Array mutation: base[index] = value  – treat like owner mutation if base is borrowed?
                // For `arr[0] = 5` where arr is borrowed via &mut?
                // For simplicity, skip
                let _ = (base, value);
            },
            crate::ast::Stmt::Region { arena, body: _, span: _ } => {
                // Region block: arena is introduced here, track type
                types.insert(arena.clone(), Ty::Arena);
                local_defs.insert(arena.clone());
            },
            crate::ast::Stmt::Unsafe { cap, body: _, span } => {
                // Unsafe block borrows cap, track as live use
                let _ = (cap, span);
            },
            crate::ast::Stmt::Destroy { arena, span: _ } => {
                // destroy consumes arena, treat as move
                let _ = arena;
            },
            crate::ast::Stmt::If { .. } | crate::ast::Stmt::While { .. } | crate::ast::Stmt::For { .. } | crate::ast::Stmt::Match { .. } | crate::ast::Stmt::Block(_, _) | crate::ast::Stmt::Break(_) | crate::ast::Stmt::Continue(_) => {
                // For these, we already flattened, but this match arm is for flat list which contains the outer If stmt itself plus its inner stmts as separate entries.
                // The outer If's condition may contain uses, but we don't need extra handling for borrow inside condition.
                // Field mutation via If etc. already handled as part of flat inner stmts.
            },
        }
        // After handling Let that was borrow, we already updated types/loans.
        // For Let that was not borrow, we need to still handle type insertion for future lookups
        // That was done in match arm for Let when not borrow creation? Actually we handled Let borrow creation with continue, but for non-borrow Let we still need to insert type.
        // The above Let handling for borrow creation already inserted type and continued, but for non-borrow Let we inserted after move check.
        // For Let where init is Ref but resolve failed (should not happen), we still need to insert type? We'll handle fallback.
        // To ensure types for subsequent statements are correct, we need to handle case where Let init is Ref but resolve failed: still insert type as Ref.
        // For Let where init is not Ref, we handled.
        // Need to ensure for Let where init is Ref and we did continue, types already inserted.
        // For Let where we did not continue (i.e., Ref resolve failed), we still need to handle type insertion as generic.
        // Simplify: if we are in Let and we did not already insert, do generic insertion now.
        // But our code above for Let with Ref does continue, so not needed.
        // For safety, handle remaining Let types outside match? Already done.
    }
    Ok(())
}


// The remaining S2 lanes intentionally consume only the parsed program. A
// source string is suitable for explicit test instrumentation above, but it
// is not a semantic input: names, literals, and nesting come from AST nodes.

fn expr_int_value(expr: &crate::ast::Expr) -> Option<i64> {
    match expr {
        crate::ast::Expr::Int(value, _) => Some(*value),
        crate::ast::Expr::Un(crate::ast::UnOp::Neg, inner, _) => expr_int_value(inner).map(|v| -v),
        _ => None,
    }
}

fn expr_var_name(expr: &crate::ast::Expr) -> Option<&str> {
    match expr {
        crate::ast::Expr::Var(name, _) => Some(name.as_str()),
        _ => None,
    }
}

fn is_integer_type(ty: Ty) -> bool { ty.is_integer() }

fn is_pointer_type(ty: Ty) -> bool {
    crate::ast::ty_space(ty).is_some()
        || matches!(ty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Slice(_) | Ty::Array(_) | Ty::Ref(_) | Ty::RefMut(_))
}

fn forbidden_space(space: crate::ast::Space) -> bool {
    matches!(
        space,
        crate::ast::Space::Device
            | crate::ast::Space::TaskImage
            | crate::ast::Space::DYN
            | crate::ast::Space::PageTable
            | crate::ast::Space::AllocArena
            | crate::ast::Space::GuardPage
    )
}

fn semantic_type_of_expr(expr: &crate::ast::Expr, prog: &Program, types: &HashMap<String, Ty>) -> Ty {
    use crate::ast::Expr;
    match expr {
        Expr::Var(name, _) => types.get(name).copied().unwrap_or_else(|| {
            for (id, en) in prog.enums.iter().enumerate() {
                if en.variants.iter().any(|(variant, _)| variant == name) {
                    return Ty::Enum(id as u32);
                }
            }
            Ty::Int
        }),
        Expr::Int(_, _) => Ty::Int,
        Expr::Float(_, _) => Ty::Float,
        Expr::Bool(_, _) => Ty::Bool,
        Expr::Str(_, _) => Ty::Str,
        Expr::Null(_) => Ty::Ptr,
        Expr::Un(_, inner, _) => semantic_type_of_expr(inner, prog, types),
        Expr::Bin(_, left, _, _) => semantic_type_of_expr(left, prog, types),
        Expr::Cast(ty, _, _) => *ty,
        Expr::Assign(_, inner, _) => semantic_type_of_expr(inner, prog, types),
        Expr::Arr(elements, _) => elements.first()
            .map(|first| crate::ast::array_intern(elements.len() as i64, semantic_type_of_expr(first, prog, types)))
            .unwrap_or_else(|| crate::ast::array_intern(0, Ty::Int)),
        Expr::NewArr(_, _) => Ty::Ptr,
        Expr::Index(base, _, _) => crate::ast::ptr_elem_generic(semantic_type_of_expr(base, prog, types)).unwrap_or(Ty::Int),
        Expr::Field(base, field, _) => {
            let base_ty = semantic_type_of_expr(base, prog, types);
            let base_ty = crate::ast::ref_inner(base_ty).unwrap_or(base_ty);
            if let Ty::Struct(id) = base_ty {
                if let Some(sd) = prog.structs.get(id as usize) {
                    if let Some((_, ty)) = sd.fields.iter().find(|(name, _)| name == field) {
                        return *ty;
                    }
                }
            }
            Ty::Int
        }
        Expr::Ref { mutable, expr: inner, .. } => {
            let inner_ty = semantic_type_of_expr(inner, prog, types);
            if *mutable { crate::ast::ref_mut_intern(inner_ty) } else { crate::ast::ref_intern(inner_ty) }
        }
        Expr::Deref(inner, _) => crate::ast::ref_inner(semantic_type_of_expr(inner, prog, types)).unwrap_or(Ty::Int),
        Expr::Call(name, targs, args, _) => match name.as_str() {
            "cap_create" | "cap_root" | "cap_derive" => Ty::Cap,
            "volatile_load" | "mmio_read" => Ty::Int,
            "volatile_store" | "mmio_write" | "cap_revoke" | "atomic_store" | "atomic_fence" => Ty::Void,
            "atomic_new" | "atomic_create" => {
                let inner = targs.first().copied().or_else(|| args.first().map(|arg| semantic_type_of_expr(arg, prog, types))).unwrap_or(Ty::Int);
                crate::ast::atomic_intern(inner)
            }
            "atomic_load" | "atomic_exchange" | "atomic_fetch_add" | "atomic_fetch_or" => args.first()
                .map(|arg| crate::ast::atomic_elem(semantic_type_of_expr(arg, prog, types)).unwrap_or(Ty::Int))
                .unwrap_or(Ty::Int),
            "atomic_compare_exchange" | "atomic_compare_exchange_weak" => Ty::Bool,
            "slice_from_ptr" | "make_slice" => {
                let elem = args.first()
                    .map(|arg| crate::ast::ptr_elem_generic(semantic_type_of_expr(arg, prog, types)).unwrap_or(Ty::Int))
                    .unwrap_or(Ty::Int);
                targs.first().copied().filter(|ty| ty.is_slice()).unwrap_or_else(|| crate::ast::slice_intern(elem))
            }
            "slice" if args.len() == 2 => {
                let elem = args.first()
                    .map(|arg| crate::ast::ptr_elem_generic(semantic_type_of_expr(arg, prog, types)).unwrap_or(Ty::Int))
                    .unwrap_or(Ty::Int);
                crate::ast::slice_intern(elem)
            }
            "slice_sub" | "subslice" => args.first().map(|arg| semantic_type_of_expr(arg, prog, types)).unwrap_or(Ty::Int),
            "slice_empty" => targs.first().copied().filter(|ty| ty.is_slice()).unwrap_or_else(|| crate::ast::slice_intern(Ty::Int)),
            "slice_from_array" => args.first().map(|arg| {
                let array_ty = semantic_type_of_expr(arg, prog, types);
                crate::ast::slice_intern(crate::ast::array_elem(array_ty).unwrap_or(Ty::Int))
            }).unwrap_or_else(|| crate::ast::slice_intern(Ty::Int)),
            "slice_len" | "len" => Ty::Int,
            _ => {
                if let Some((id, _)) = prog.structs.iter().enumerate().find(|(_, sd)| sd.name == *name) {
                    return Ty::Struct(id as u32);
                }
                if let Some((id, _)) = prog.enums.iter().enumerate().find(|(_, ed)| ed.variants.iter().any(|(variant, _)| variant == name)) {
                    return Ty::Enum(id as u32);
                }
                prog.fns.iter().find(|func| func.name == *name).map(|func| func.ret).unwrap_or(Ty::Int)
            }
        },
        Expr::CallExpr(callee, _, _) => {
            if let Ty::Closure(id) = semantic_type_of_expr(callee, prog, types) {
                prog.closure_types.get(id as usize).map(|(_, ret)| *ret).unwrap_or(Ty::Int)
            } else { Ty::Int }
        }
        Expr::Closure { ret, .. } => *ret,
        Expr::ArenaAlloc { ty, .. } => *ty,
        Expr::Destroy(_, _) => Ty::Void,
    }
}

#[derive(Clone, Default)]
struct RegionEnv {
    types: HashMap<String, Ty>,
    origins: HashMap<String, String>,
    destroyed: HashSet<String>,
}

fn region_expr(expr: &crate::ast::Expr, prog: &Program, env: &mut RegionEnv) -> Result<Option<String>, String> {
    use crate::ast::Expr;
    match expr {
        Expr::Var(name, span) => {
            if env.destroyed.contains(name) {
                return Err(format!("use of destroyed handle '{}' at {}:{}", name, span.line, span.col));
            }
            if let Some(origin) = env.origins.get(name) {
                if env.destroyed.contains(origin) {
                    return Err(format!("use after destroy: value '{}' belongs to destroyed arena '{}'", name, origin));
                }
                return Ok(Some(origin.clone()));
            }
            Ok(None)
        }
        Expr::Int(_, _) | Expr::Float(_, _) | Expr::Bool(_, _) | Expr::Str(_, _) | Expr::Null(_) => Ok(None),
        Expr::Un(_, inner, _) | Expr::Cast(_, inner, _) | Expr::Deref(inner, _) => region_expr(inner, prog, env),
        Expr::Bin(_, left, right, _) => {
            let left_origin = region_expr(left, prog, env)?;
            let right_origin = region_expr(right, prog, env)?;
            Ok(left_origin.or(right_origin))
        }
        Expr::Assign(name, inner, _) => {
            let origin = region_expr(inner, prog, env)?;
            if let Some(origin_name) = origin.clone() { env.origins.insert(name.clone(), origin_name); } else { env.origins.remove(name); }
            Ok(origin)
        }
        Expr::Arr(elements, _) => {
            for element in elements { region_expr(element, prog, env)?; }
            Ok(None)
        }
        Expr::NewArr(inner, _) => { region_expr(inner, prog, env)?; Ok(None) }
        Expr::Index(base, index, _) => {
            let origin = region_expr(base, prog, env)?;
            region_expr(index, prog, env)?;
            Ok(origin)
        }
        Expr::Field(base, _, _) | Expr::Ref { expr: base, .. } => region_expr(base, prog, env),
        Expr::CallExpr(callee, args, _) => {
            region_expr(callee, prog, env)?;
            for arg in args { region_expr(arg, prog, env)?; }
            Ok(None)
        }
        Expr::Call(name, _, args, _) => {
            for arg in args { region_expr(arg, prog, env)?; }
            let _ = name;
            Ok(None)
        }
        Expr::Closure { body, .. } => {
            let mut inner = env.clone();
            region_stmts(body, prog, &mut inner)?;
            Ok(None)
        }
        Expr::ArenaAlloc { arena, val, span, .. } => {
            if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) { return region_expr(val, prog, env); }
            match env.types.get(arena).copied() {
                Some(Ty::Arena) => {}
                Some(other) => return Err(format!("arena alloc on '{}' of type {} at {}:{}", arena, other.name(), span.line, span.col)),
                None => return Err(format!("arena '{}' is not live at {}:{}", arena, span.line, span.col)),
            }
            if env.destroyed.contains(arena) {
                return Err(format!("use after destroy: arena '{}' at {}:{}", arena, span.line, span.col));
            }
            let value_origin = region_expr(val, prog, env)?;
            if let Some(origin) = &value_origin {
                if origin != arena {
                    return Err(format!("cross-arena misuse: value from arena '{}' allocated in '{}', VERIFY-FAIL", origin, arena));
                }
            }
            Ok(Some(arena.clone()))
        }
        Expr::Destroy(name, span) => {
            if !env.destroyed.insert(name.clone()) {
                return Err(format!("double destroy of '{}' at {}:{}", name, span.line, span.col));
            }
            Ok(None)
        }
    }
}

fn region_stmts(stmts: &[crate::ast::Stmt], prog: &Program, env: &mut RegionEnv) -> Result<(), String> {
    use crate::ast::Stmt;
    for stmt in stmts {
        match stmt {
            Stmt::Let { name, ty, init, .. } => {
                let origin = region_expr(init, prog, env)?;
                let semantic_ty = (*ty).unwrap_or_else(|| semantic_type_of_expr(init, prog, &env.types));
                env.types.insert(name.clone(), semantic_ty);
                if let Some(origin) = origin { env.origins.insert(name.clone(), origin); } else { env.origins.remove(name); }
            }
            Stmt::Assign { name, expr, .. } => {
                let origin = region_expr(expr, prog, env)?;
                if !is_known_global(name) && env.types.contains_key(name) {
                    if let Some(origin) = origin { env.origins.insert(name.clone(), origin); } else { env.origins.remove(name); }
                }
            }
            Stmt::FieldSet { base, value, .. } => {
                region_expr(base, prog, env)?;
                region_expr(value, prog, env)?;
            }
            Stmt::Set { base, index, value, .. } => {
                region_expr(base, prog, env)?;
                region_expr(index, prog, env)?;
                region_expr(value, prog, env)?;
            }
            Stmt::Expr(expr) => { region_expr(expr, prog, env)?; }
            Stmt::If { cond, then_body, else_body, .. } => {
                region_expr(cond, prog, env)?;
                let mut then_env = env.clone();
                region_stmts(then_body, prog, &mut then_env)?;
                if let Some(else_body) = else_body {
                    let mut else_env = env.clone();
                    region_stmts(else_body, prog, &mut else_env)?;
                }
            }
            Stmt::While { cond, body, .. } => {
                region_expr(cond, prog, env)?;
                let mut body_env = env.clone();
                region_stmts(body, prog, &mut body_env)?;
            }
            Stmt::For { init, cond, step, body, .. } => {
                if let Some(init) = init { region_stmts(std::slice::from_ref(&**init), prog, env)?; }
                if let Some(cond) = cond { region_expr(cond, prog, env)?; }
                if let Some(step) = step { region_expr(step, prog, env)?; }
                let mut body_env = env.clone();
                region_stmts(body, prog, &mut body_env)?;
            }
            Stmt::Return(value, span) => {
                if let Some(value) = value {
                    if let Some(origin) = region_expr(value, prog, env)? {
                        return Err(format!("arena value from '{}' escapes in return at {}:{}", origin, span.line, span.col));
                    }
                }
            }
            Stmt::Block(body, _) => region_stmts(body, prog, env)?,
            Stmt::Match { expr, arms, .. } => {
                region_expr(expr, prog, env)?;
                for arm in arms {
                    let mut arm_env = env.clone();
                    region_stmts(&arm.body, prog, &mut arm_env)?;
                }
            }
            Stmt::Region { arena, body, .. } => {
                if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    region_stmts(body, prog, env)?;
                } else {
                    let mut inner = env.clone();
                    inner.types.insert(arena.clone(), Ty::Arena);
                    inner.origins.remove(arena);
                    region_stmts(body, prog, &mut inner)?;
                    inner.destroyed.insert(arena.clone());
                }
            }
            Stmt::Destroy { arena, span } => {
                if !REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) && env.types.get(arena) == Some(&Ty::Arena) && !env.destroyed.insert(arena.clone()) {
                    return Err(format!("REGION double destroy of '{}' at {}:{}", arena, span.line, span.col));
                }
            }
            Stmt::Unsafe { body, .. } => region_stmts(body, prog, env)?,
            Stmt::Break(_) | Stmt::Continue(_) => {}
        }
    }
    Ok(())
}

fn check_regions_and_resources_structural(prog: &Program) -> Result<(), String> {
    if REGION_DISABLED_FLAG.load(StdOrdering::SeqCst) { return Ok(()); }
    for func in &prog.fns {
        if func.is_extern { continue; }
        let mut env = RegionEnv::default();
        for param in &func.params { env.types.insert(param.name.clone(), param.ty); }
        region_stmts(&func.body, prog, &mut env)?;
    }
    Ok(())
}

#[derive(Clone, Debug)]
struct PointerFact {
    ty: Ty,
    origin: Option<String>,
    extent: Option<i64>,
    offset: Option<i64>,
}

#[derive(Clone, Default)]
struct SpaceEnv {
    types: HashMap<String, Ty>,
    pointers: HashMap<String, PointerFact>,
}

fn pointer_fact_for_type(ty: Ty, name: Option<&str>) -> Option<PointerFact> {
    if !is_pointer_type(ty) { return None; }
    Some(PointerFact { ty, origin: name.map(|n| format!("binding:{}", n)), extent: None, offset: Some(0) })
}

fn pointer_space(ty: Ty) -> Option<crate::ast::Space> {
    crate::ast::ty_space(ty)
}

fn space_expr(expr: &crate::ast::Expr, prog: &Program, env: &mut SpaceEnv, unsafe_context: bool) -> Result<Option<PointerFact>, String> {
    use crate::ast::Expr;
    match expr {
        Expr::Var(name, _) => Ok(env.pointers.get(name).cloned().or_else(|| pointer_fact_for_type(env.types.get(name).copied().unwrap_or(Ty::Int), Some(name)))),
        Expr::Int(_, _) | Expr::Float(_, _) | Expr::Bool(_, _) | Expr::Str(_, _) => Ok(None),
        Expr::Null(_) => Ok(Some(PointerFact { ty: Ty::Ptr, origin: None, extent: None, offset: None })),
        Expr::Un(_, inner, _) => space_expr(inner, prog, env, unsafe_context),
        Expr::Cast(target, inner, span) => {
            let inner_ty = semantic_type_of_expr(inner, prog, &env.types);
            let inner_fact = space_expr(inner, prog, env, unsafe_context)?;
            if is_pointer_type(*target) && is_integer_type(inner_ty) && !unsafe_context && !PROVENANCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                return Err(format!("int→ptr in safe code at {}:{}, VERIFY-FAIL", span.line, span.col));
            }
            if is_pointer_type(*target) {
                return Ok(Some(PointerFact {
                    ty: *target,
                    origin: inner_fact.as_ref().and_then(|f| f.origin.clone()),
                    extent: inner_fact.as_ref().and_then(|f| f.extent),
                    offset: inner_fact.as_ref().and_then(|f| f.offset),
                }));
            }
            Ok(None)
        }
        Expr::Assign(_, inner, _) => space_expr(inner, prog, env, unsafe_context),
        Expr::NewArr(size, span) => {
            let extent = expr_int_value(size);
            if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                if let Some(n) = extent {
                    if n < 0 { return Err(format!("negative allocation extent {} at {}:{}", n, span.line, span.col)); }
                }
            }
            Ok(Some(PointerFact { ty: Ty::Ptr, origin: Some(format!("allocation@{}:{}", span.line, span.col)), extent, offset: Some(0) }))
        }
        Expr::Arr(elements, _) => {
            for element in elements { space_expr(element, prog, env, unsafe_context)?; }
            Ok(None)
        }
        Expr::Bin(op, left, right, span) => {
            let left_fact = space_expr(left, prog, env, unsafe_context)?;
            let right_fact = space_expr(right, prog, env, unsafe_context)?;
            let left_ty = semantic_type_of_expr(left, prog, &env.types);
            let right_ty = semantic_type_of_expr(right, prog, &env.types);
            let left_ptr = left_fact.as_ref().filter(|fact| is_pointer_type(fact.ty));
            let right_ptr = right_fact.as_ref().filter(|fact| is_pointer_type(fact.ty));
            if *op == crate::ast::BinOp::Sub && left_ptr.is_some() && right_ptr.is_some() {
                if !PROVENANCE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let (Some(a), Some(b)) = (left_ptr.and_then(|fact| fact.origin.as_ref()), right_ptr.and_then(|fact| fact.origin.as_ref())) {
                        if a != b { return Err(format!("cross-alloc ptr subtraction at {}:{}, VERIFY-FAIL", span.line, span.col)); }
                    }
                }
                return Ok(None);
            }
            let left_is_ptr = left_ptr.is_some() || is_pointer_type(left_ty);
            let right_is_ptr = right_ptr.is_some() || is_pointer_type(right_ty);
            let int_left = expr_int_value(left);
            let int_right = expr_int_value(right);
            let (base, delta) = if left_is_ptr && int_right.is_some() {
                (left_fact.as_ref(), int_right)
            } else if right_is_ptr && int_left.is_some() {
                (right_fact.as_ref(), int_left)
            } else { (None, None) };
            if base.is_some() && delta.is_some() && matches!(*op, crate::ast::BinOp::Add | crate::ast::BinOp::Sub) {
                let base = base.unwrap();
                let delta = delta.unwrap();
                let signed_delta = if *op == crate::ast::BinOp::Sub { -delta } else { delta };
                let new_offset = base.offset.map(|offset| offset.saturating_add(signed_delta));
                if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let Some(offset) = new_offset {
                        if offset < 0 { return Err(format!("pointer offset {} is before allocation at {}:{}, VERIFY-FAIL", offset, span.line, span.col)); }
                        if let Some(extent) = base.extent {
                            if offset > extent { return Err(format!("pointer offset {} exceeds allocation extent {} at {}:{}, VERIFY-FAIL", offset, extent, span.line, span.col)); }
                        }
                    }
                }
                return Ok(Some(PointerFact { ty: base.ty, origin: base.origin.clone(), extent: base.extent, offset: new_offset }));
            }
            Ok(None)
        }
        Expr::Index(base, index, span) => {
            let base_fact = space_expr(base, prog, env, unsafe_context)?;
            if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                if let (Some(fact), Some(index)) = (&base_fact, expr_int_value(index)) {
                    if index < 0 { return Err(format!("negative index {} at {}:{}, VERIFY-FAIL", index, span.line, span.col)); }
                    if let Some(extent) = fact.extent {
                        let offset = fact.offset.unwrap_or(0).saturating_add(index);
                        if offset >= extent { return Err(format!("index {} is outside extent {} at {}:{}, VERIFY-FAIL", index, extent, span.line, span.col)); }
                    }
                }
            }
            space_expr(index, prog, env, unsafe_context)?;
            Ok(None)
        }
        Expr::Field(base, _, _) => space_expr(base, prog, env, unsafe_context),
        Expr::Ref { expr: inner, .. } => {
            let inner_fact = space_expr(inner, prog, env, unsafe_context)?;
            Ok(Some(PointerFact {
                ty: semantic_type_of_expr(expr, prog, &env.types),
                origin: inner_fact.and_then(|fact| fact.origin).or_else(|| Some(format!("place@{}", expr.span().line))),
                extent: None,
                offset: Some(0),
            }))
        }
        Expr::Deref(inner, span) => {
            let inner_fact = space_expr(inner, prog, env, unsafe_context)?;
            if let Some(fact) = &inner_fact {
                if !SPACE_DISABLED_FLAG.load(StdOrdering::SeqCst) && !unsafe_context {
                    if let Some(space) = pointer_space(fact.ty) {
                        if forbidden_space(space) { return Err(format!("wrong-space deref of {} in safe code at {}:{}, VERIFY-FAIL", space.name(), span.line, span.col)); }
                    }
                }
                if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let (Some(offset), Some(extent)) = (fact.offset, fact.extent) {
                        if offset >= extent { return Err(format!("dereference at offset {} is outside extent {} at {}:{}, VERIFY-FAIL", offset, extent, span.line, span.col)); }
                    }
                }
            }
            Ok(None)
        }
        Expr::CallExpr(callee, args, _) => {
            space_expr(callee, prog, env, unsafe_context)?;
            for arg in args { space_expr(arg, prog, env, unsafe_context)?; }
            Ok(None)
        }
        Expr::Closure { body, .. } => {
            let mut inner = env.clone();
            space_stmts(body, prog, &mut inner, unsafe_context)?;
            Ok(None)
        }
        Expr::ArenaAlloc { val, .. } => { space_expr(val, prog, env, unsafe_context)?; Ok(None) }
        Expr::Destroy(_, _) => Ok(None),
        Expr::Call(name, targs, args, span) => {
            let mut arg_facts = Vec::with_capacity(args.len());
            for arg in args { arg_facts.push(space_expr(arg, prog, env, unsafe_context)?); }
            match name.as_str() {
                "slice_from_ptr" | "make_slice" if args.len() == 2 => {
                    let base = arg_facts.first().and_then(|fact| fact.clone());
                    if !SPACE_DISABLED_FLAG.load(StdOrdering::SeqCst) && !unsafe_context {
                        if let Some(fact) = &base {
                            if let Some(space) = pointer_space(fact.ty) {
                                if forbidden_space(space) { return Err(format!("wrong-space slice from {} at {}:{}, VERIFY-FAIL", space.name(), span.line, span.col)); }
                            }
                        }
                    }
                    let length = expr_int_value(&args[1]);
                    if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                        if let Some(length) = length {
                            if length < 0 { return Err(format!("negative slice length {} at {}:{}, VERIFY-FAIL", length, span.line, span.col)); }
                            if let Some(fact) = &base {
                                if let Some(extent) = fact.extent {
                                    let available = extent.saturating_sub(fact.offset.unwrap_or(0));
                                    if length > available { return Err(format!("slice length {} exceeds available extent {} at {}:{}, VERIFY-FAIL", length, available, span.line, span.col)); }
                                }
                            }
                        }
                    }
                    let elem = args.first().map(|arg| crate::ast::ptr_elem_generic(semantic_type_of_expr(arg, prog, &env.types)).unwrap_or(Ty::Int)).unwrap_or(Ty::Int);
                    Ok(Some(PointerFact {
                        ty: targs.first().copied().filter(|ty| ty.is_slice()).unwrap_or_else(|| crate::ast::slice_intern(elem)),
                        origin: base.as_ref().and_then(|fact| fact.origin.clone()),
                        extent: length,
                        offset: base.as_ref().and_then(|fact| fact.offset),
                    }))
                }
                "slice" if args.len() == 2 => {
                    let base = arg_facts.first().and_then(|fact| fact.clone());
                    Ok(Some(PointerFact {
                        ty: crate::ast::slice_intern(crate::ast::ptr_elem_generic(semantic_type_of_expr(&args[0], prog, &env.types)).unwrap_or(Ty::Int)),
                        origin: base.as_ref().and_then(|fact| fact.origin.clone()),
                        extent: expr_int_value(&args[1]),
                        offset: base.as_ref().and_then(|fact| fact.offset),
                    }))
                }
                "slice_sub" | "subslice" if args.len() == 3 => {
                    let base = arg_facts.first().and_then(|fact| fact.clone());
                    let start = expr_int_value(&args[1]);
                    let length = expr_int_value(&args[2]);
                    if !BOUNDS_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                        if let (Some(start), Some(length)) = (start, length) {
                            if start < 0 || length < 0 { return Err(format!("negative slice range at {}:{}, VERIFY-FAIL", span.line, span.col)); }
                            if let Some(fact) = &base {
                                if let Some(extent) = fact.extent {
                                    if start > extent || length > extent - start { return Err(format!("slice subrange [{}, {}] exceeds extent {} at {}:{}, VERIFY-FAIL", start, length, extent, span.line, span.col)); }
                                }
                            }
                        }
                    }
                    Ok(Some(PointerFact {
                        ty: base.as_ref().map(|fact| fact.ty).unwrap_or_else(|| semantic_type_of_expr(expr, prog, &env.types)),
                        origin: base.as_ref().and_then(|fact| fact.origin.clone()),
                        extent: length,
                        offset: base.as_ref().and_then(|fact| fact.offset).and_then(|offset| start.map(|start| offset + start)),
                    }))
                }
                "slice_empty" => Ok(Some(PointerFact { ty: semantic_type_of_expr(expr, prog, &env.types), origin: None, extent: Some(0), offset: Some(0) })),
                "slice_from_array" => {
                    let array_ty = args.first().map(|arg| semantic_type_of_expr(arg, prog, &env.types)).unwrap_or(Ty::Int);
                    Ok(Some(PointerFact { ty: semantic_type_of_expr(expr, prog, &env.types), origin: None, extent: crate::ast::array_len(array_ty), offset: Some(0) }))
                }
                _ => Ok(None),
            }
        }
    }
}

fn space_stmts(stmts: &[crate::ast::Stmt], prog: &Program, env: &mut SpaceEnv, unsafe_context: bool) -> Result<(), String> {
    use crate::ast::Stmt;
    for stmt in stmts {
        match stmt {
            Stmt::Let { name, ty, init, .. } => {
                let init_fact = space_expr(init, prog, env, unsafe_context)?;
                let actual = semantic_type_of_expr(init, prog, &env.types);
                let dest = (*ty).unwrap_or(actual);
                if !SPACE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                    if let (Some(expected), Some(actual_space)) = (pointer_space(dest), pointer_space(actual)) {
                        if expected != actual_space && actual != Ty::Ptr && dest != Ty::Ptr {
                            return Err(format!("wrong-space assignment: expected {}, got {}, VERIFY-FAIL", expected.name(), actual_space.name()));
                        }
                    }
                }
                env.types.insert(name.clone(), dest);
                if is_pointer_type(dest) {
                    if let Some(mut fact) = init_fact {
                        fact.ty = dest;
                        env.pointers.insert(name.clone(), fact);
                    } else if let Some(fact) = pointer_fact_for_type(dest, Some(name)) {
                        env.pointers.insert(name.clone(), fact);
                    }
                } else { env.pointers.remove(name); }
            }
            Stmt::Assign { name, expr, .. } => {
                let fact = space_expr(expr, prog, env, unsafe_context)?;
                if let Some(dest) = env.types.get(name).copied() {
                    let actual = semantic_type_of_expr(expr, prog, &env.types);
                    if !SPACE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                        if let (Some(expected), Some(actual_space)) = (pointer_space(dest), pointer_space(actual)) {
                            if expected != actual_space && actual != Ty::Ptr && dest != Ty::Ptr {
                                return Err(format!("wrong-space assignment to '{}': expected {}, got {}, VERIFY-FAIL", name, expected.name(), actual_space.name()));
                            }
                        }
                    }
                    if is_pointer_type(dest) {
                        if let Some(mut fact) = fact { fact.ty = dest; env.pointers.insert(name.clone(), fact); }
                    }
                }
            }
            Stmt::FieldSet { base, value, .. } => { space_expr(base, prog, env, unsafe_context)?; space_expr(value, prog, env, unsafe_context)?; }
            Stmt::Set { base, index, value, .. } => {
                space_expr(base, prog, env, unsafe_context)?;
                space_expr(index, prog, env, unsafe_context)?;
                space_expr(value, prog, env, unsafe_context)?;
            }
            Stmt::Expr(expr) => {
                space_expr(expr, prog, env, unsafe_context)?;
                if let crate::ast::Expr::Call(name, _, args, span) = expr {
                    if let Some(func) = prog.fns.iter().find(|func| func.name == *name) {
                        for (index, arg) in args.iter().enumerate() {
                            if let Some(param) = func.params.get(index) {
                                let actual_ty = semantic_type_of_expr(arg, prog, &env.types);
                                if !SPACE_DISABLED_FLAG.load(StdOrdering::SeqCst) && !crate::ast::is_space_compatible_ty(param.ty, actual_ty) {
                                    return Err(format!("wrong-space call to '{}' argument {} at {}:{}, VERIFY-FAIL", name, index, span.line, span.col));
                                }
                            }
                        }
                    }
                }
            }
            Stmt::If { cond, then_body, else_body, .. } => {
                space_expr(cond, prog, env, unsafe_context)?;
                let mut then_env = env.clone();
                space_stmts(then_body, prog, &mut then_env, unsafe_context)?;
                if let Some(else_body) = else_body {
                    let mut else_env = env.clone();
                    space_stmts(else_body, prog, &mut else_env, unsafe_context)?;
                }
            }
            Stmt::While { cond, body, .. } => {
                space_expr(cond, prog, env, unsafe_context)?;
                let mut body_env = env.clone();
                space_stmts(body, prog, &mut body_env, unsafe_context)?;
            }
            Stmt::For { init, cond, step, body, .. } => {
                if let Some(init) = init { space_stmts(std::slice::from_ref(&**init), prog, env, unsafe_context)?; }
                if let Some(cond) = cond { space_expr(cond, prog, env, unsafe_context)?; }
                if let Some(step) = step { space_expr(step, prog, env, unsafe_context)?; }
                let mut body_env = env.clone();
                space_stmts(body, prog, &mut body_env, unsafe_context)?;
            }
            Stmt::Return(value, _) => { if let Some(value) = value { space_expr(value, prog, env, unsafe_context)?; } }
            Stmt::Block(body, _) => space_stmts(body, prog, env, unsafe_context)?,
            Stmt::Match { expr, arms, .. } => {
                space_expr(expr, prog, env, unsafe_context)?;
                for arm in arms {
                    let mut arm_env = env.clone();
                    space_stmts(&arm.body, prog, &mut arm_env, unsafe_context)?;
                }
            }
            Stmt::Region { body, .. } => space_stmts(body, prog, env, unsafe_context)?,
            Stmt::Unsafe { body, .. } => space_stmts(body, prog, env, true)?,
            Stmt::Destroy { .. } | Stmt::Break(_) | Stmt::Continue(_) => {}
        }
    }
    Ok(())
}

fn check_space_slice_provenance_structural(prog: &Program) -> Result<(), String> {
    for func in &prog.fns {
        if func.is_extern { continue; }
        let mut env = SpaceEnv::default();
        for param in &func.params {
            env.types.insert(param.name.clone(), param.ty);
            if let Some(fact) = pointer_fact_for_type(param.ty, Some(&param.name)) {
                env.pointers.insert(param.name.clone(), fact);
            }
        }
        space_stmts(&func.body, prog, &mut env, false)?;
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CapState { Live, Revoked }

#[derive(Clone, Debug)]
struct CapInfo {
    rights: Option<i64>,
    base: Option<i64>,
    end: Option<i64>,
    state: CapState,
}

fn cap_arg_name(expr: &crate::ast::Expr) -> Option<&str> { expr_var_name(expr) }

fn cap_info_for(types: &HashMap<String, Ty>, infos: &HashMap<String, CapInfo>, expr: &crate::ast::Expr) -> Option<CapInfo> {
    let name = cap_arg_name(expr)?;
    if types.get(name) != Some(&Ty::Cap) { return None; }
    infos.get(name).cloned().or_else(|| Some(CapInfo { rights: None, base: None, end: None, state: CapState::Live }))
}

fn check_cap_operation(
    name: &str,
    args: &[crate::ast::Expr],
    span: crate::lexer::Span,
    types: &HashMap<String, Ty>,
    infos: &mut HashMap<String, CapInfo>,
    unsafe_cap: Option<&str>,
) -> Result<(), String> {
    match name {
        "cap_create" | "cap_root" => {
            if args.len() != 3 { return Err(format!("{} expects 3 args at {}:{}", name, span.line, span.col)); }
        }
        "cap_derive" => {
            if args.len() != 4 { return Err(format!("cap_derive expects 4 args at {}:{}", span.line, span.col)); }
            let parent = cap_arg_name(&args[0]).ok_or_else(|| format!("cap_derive parent must be a Cap at {}:{}", span.line, span.col))?;
            let info = cap_info_for(types, infos, &args[0]).ok_or_else(|| format!("cap_derive parent '{}' is not a Cap at {}:{}", parent, span.line, span.col))?;
            if info.state != CapState::Live { return Err(format!("cap_derive uses revoked cap '{}' at {}:{}", parent, span.line, span.col)); }
            let child_rights = expr_int_value(&args[1]);
            let child_base = expr_int_value(&args[2]);
            let child_end = expr_int_value(&args[3]);
            if let (Some(parent_rights), Some(rights)) = (info.rights, child_rights) {
                if rights & !parent_rights != 0 { return Err(format!("capability amplification at {}:{}", span.line, span.col)); }
            }
            if let (Some(base), Some(end)) = (child_base, child_end) {
                if base >= end { return Err(format!("invalid capability range at {}:{}", span.line, span.col)); }
                if let (Some(parent_base), Some(parent_end)) = (info.base, info.end) {
                    if base < parent_base || end > parent_end { return Err(format!("capability range expansion at {}:{}", span.line, span.col)); }
                }
            }
        }
        "cap_revoke" => {
            if args.len() != 1 { return Err(format!("cap_revoke expects 1 arg at {}:{}", span.line, span.col)); }
            let cap = cap_arg_name(&args[0]).ok_or_else(|| format!("cap_revoke argument must be a Cap at {}:{}", span.line, span.col))?;
            let info = cap_info_for(types, infos, &args[0]).ok_or_else(|| format!("cap_revoke argument '{}' is not a Cap", cap))?;
            if info.state != CapState::Live { return Err(format!("double revoke of cap '{}' at {}:{}", cap, span.line, span.col)); }
            infos.insert(cap.to_string(), CapInfo { state: CapState::Revoked, ..info });
        }
        "volatile_load" | "mmio_read" | "volatile_store" | "mmio_write" => {
            let needed = if matches!(name, "volatile_load" | "mmio_read") { 2 } else { 3 };
            if args.len() != needed { return Err(format!("{} expects {} args at {}:{}", name, needed, span.line, span.col)); }
            let cap = cap_arg_name(&args[0]).ok_or_else(|| format!("{} first arg must be a Cap at {}:{}", name, span.line, span.col))?;
            if types.get(cap) != Some(&Ty::Cap) { return Err(format!("{} first arg '{}' is not a Cap at {}:{}", name, cap, span.line, span.col)); }
            let info = cap_info_for(types, infos, &args[0]).ok_or_else(|| format!("{} uses unknown Cap '{}' at {}:{}", name, cap, span.line, span.col))?;
            if info.state != CapState::Live { return Err(format!("{} uses revoked Cap '{}' at {}:{}", name, cap, span.line, span.col)); }
            if unsafe_cap != Some(cap) { return Err(format!("{} requires unsafe({}) authority, found {:?} at {}:{}", name, cap, unsafe_cap, span.line, span.col)); }
            if !VOLATILE_DISABLED_FLAG.load(StdOrdering::SeqCst) {
                if let Some(address) = expr_int_value(&args[1]) {
                    if let (Some(base), Some(end)) = (info.base, info.end) {
                        if address < base || address >= end { return Err(format!("{} address {} outside Cap '{}' range [{}, {}) at {}:{}", name, address, cap, base, end, span.line, span.col)); }
                    }
                }
            }
        }
        _ => {}
    }
    Ok(())
}

fn cap_expr(
    expr: &crate::ast::Expr,
    prog: &Program,
    types: &mut HashMap<String, Ty>,
    infos: &mut HashMap<String, CapInfo>,
    unsafe_cap: Option<&str>,
) -> Result<(), String> {
    use crate::ast::Expr;
    match expr {
        Expr::Cast(target, inner, span) => {
            if *target == Ty::Cap && is_integer_type(semantic_type_of_expr(inner, prog, types)) {
                return Err(format!("int→Cap forgery at {}:{}", span.line, span.col));
            }
            cap_expr(inner, prog, types, infos, unsafe_cap)
        }
        Expr::Call(name, _, args, span) => {
            for arg in args { cap_expr(arg, prog, types, infos, unsafe_cap)?; }
            check_cap_operation(name, args, *span, types, infos, unsafe_cap)
        }
        Expr::CallExpr(callee, args, _) => {
            cap_expr(callee, prog, types, infos, unsafe_cap)?;
            for arg in args { cap_expr(arg, prog, types, infos, unsafe_cap)?; }
            Ok(())
        }
        Expr::Un(_, inner, _) | Expr::Deref(inner, _) | Expr::Field(inner, _, _) | Expr::Ref { expr: inner, .. } | Expr::NewArr(inner, _) | Expr::Assign(_, inner, _) => {
            cap_expr(inner, prog, types, infos, unsafe_cap)
        }
        Expr::Bin(_, left, right, _) => {
            cap_expr(left, prog, types, infos, unsafe_cap)?;
            cap_expr(right, prog, types, infos, unsafe_cap)
        }
        Expr::Arr(elements, _) => {
            for element in elements { cap_expr(element, prog, types, infos, unsafe_cap)?; }
            Ok(())
        }
        Expr::Index(base, index, _) => {
            cap_expr(base, prog, types, infos, unsafe_cap)?;
            cap_expr(index, prog, types, infos, unsafe_cap)
        }
        Expr::Closure { body, .. } => {
            let mut inner_types = types.clone();
            let mut inner_infos = infos.clone();
            cap_stmts(body, prog, &mut inner_types, &mut inner_infos, unsafe_cap)
        }
        Expr::ArenaAlloc { val, .. } => cap_expr(val, prog, types, infos, unsafe_cap),
        Expr::Destroy(_, _) | Expr::Var(_, _) | Expr::Int(_, _) | Expr::Float(_, _) | Expr::Bool(_, _) | Expr::Str(_, _) | Expr::Null(_) => Ok(()),
    }
}

fn cap_stmts(
    stmts: &[crate::ast::Stmt],
    prog: &Program,
    types: &mut HashMap<String, Ty>,
    infos: &mut HashMap<String, CapInfo>,
    unsafe_cap: Option<&str>,
) -> Result<(), String> {
    use crate::ast::Stmt;
    for stmt in stmts {
        match stmt {
            Stmt::Let { name, ty, init, .. } => {
                cap_expr(init, prog, types, infos, unsafe_cap)?;
                let dest = (*ty).unwrap_or_else(|| semantic_type_of_expr(init, prog, types));
                if dest == Ty::Cap {
                    match init {
                        crate::ast::Expr::Call(call, _, args, span) if call == "cap_create" || call == "cap_root" => {
                            if args.len() != 3 { return Err(format!("{} expects 3 args at {}:{}", call, args.len(), span.line)); }
                            let info = CapInfo { rights: expr_int_value(&args[0]), base: expr_int_value(&args[1]), end: expr_int_value(&args[2]), state: CapState::Live };
                            if let (Some(base), Some(end)) = (info.base, info.end) {
                                if base >= end { return Err(format!("invalid capability range at {}:{}", span.line, span.col)); }
                            }
                            infos.insert(name.clone(), info);
                        }
                        crate::ast::Expr::Call(call, _, args, span) if call == "cap_derive" => {
                            let _ = check_cap_parent_for_binding(args, types, infos, *span)?;
                            infos.insert(name.clone(), CapInfo { rights: expr_int_value(&args[1]), base: expr_int_value(&args[2]), end: expr_int_value(&args[3]), state: CapState::Live });
                        }
                        crate::ast::Expr::Var(source, _) => {
                            if let Some(info) = infos.get(source).cloned() { infos.insert(name.clone(), info); }
                        }
                        _ => {}
                    }
                }
                types.insert(name.clone(), dest);
            }
            Stmt::Assign { name, expr, .. } => {
                cap_expr(expr, prog, types, infos, unsafe_cap)?;
                if types.get(name) == Some(&Ty::Cap) {
                    if let Some(source) = expr_var_name(expr) {
                        if let Some(info) = infos.get(source).cloned() { infos.insert(name.clone(), info); }
                    }
                }
            }
            Stmt::FieldSet { base, value, .. } => {
                cap_expr(base, prog, types, infos, unsafe_cap)?;
                cap_expr(value, prog, types, infos, unsafe_cap)?;
            }
            Stmt::Set { base, index, value, .. } => {
                cap_expr(base, prog, types, infos, unsafe_cap)?;
                cap_expr(index, prog, types, infos, unsafe_cap)?;
                cap_expr(value, prog, types, infos, unsafe_cap)?;
            }
            Stmt::Expr(expr) => cap_expr(expr, prog, types, infos, unsafe_cap)?,
            Stmt::If { cond, then_body, else_body, .. } => {
                cap_expr(cond, prog, types, infos, unsafe_cap)?;
                let mut then_types = types.clone();
                let mut then_infos = infos.clone();
                cap_stmts(then_body, prog, &mut then_types, &mut then_infos, unsafe_cap)?;
                if let Some(else_body) = else_body {
                    let mut else_types = types.clone();
                    let mut else_infos = infos.clone();
                    cap_stmts(else_body, prog, &mut else_types, &mut else_infos, unsafe_cap)?;
                }
            }
            Stmt::While { cond, body, .. } => {
                cap_expr(cond, prog, types, infos, unsafe_cap)?;
                let mut body_types = types.clone();
                let mut body_infos = infos.clone();
                cap_stmts(body, prog, &mut body_types, &mut body_infos, unsafe_cap)?;
            }
            Stmt::For { init, cond, step, body, .. } => {
                if let Some(init) = init { cap_stmts(std::slice::from_ref(&**init), prog, types, infos, unsafe_cap)?; }
                if let Some(cond) = cond { cap_expr(cond, prog, types, infos, unsafe_cap)?; }
                if let Some(step) = step { cap_expr(step, prog, types, infos, unsafe_cap)?; }
                let mut body_types = types.clone();
                let mut body_infos = infos.clone();
                cap_stmts(body, prog, &mut body_types, &mut body_infos, unsafe_cap)?;
            }
            Stmt::Return(value, _) => { if let Some(value) = value { cap_expr(value, prog, types, infos, unsafe_cap)?; } }
            Stmt::Block(body, _) => cap_stmts(body, prog, types, infos, unsafe_cap)?,
            Stmt::Match { expr, arms, .. } => {
                cap_expr(expr, prog, types, infos, unsafe_cap)?;
                for arm in arms {
                    let mut arm_types = types.clone();
                    let mut arm_infos = infos.clone();
                    cap_stmts(&arm.body, prog, &mut arm_types, &mut arm_infos, unsafe_cap)?;
                }
            }
            Stmt::Region { body, .. } => cap_stmts(body, prog, types, infos, unsafe_cap)?,
            Stmt::Unsafe { cap, body, span } => {
                if types.get(cap) != Some(&Ty::Cap) { return Err(format!("unsafe({}) requires a Cap at {}:{}", cap, span.line, span.col)); }
                let info = infos.get(cap).cloned().unwrap_or(CapInfo { rights: None, base: None, end: None, state: CapState::Live });
                if info.state != CapState::Live { return Err(format!("unsafe({}) uses revoked Cap at {}:{}", cap, span.line, span.col)); }
                cap_stmts(body, prog, types, infos, Some(cap))?;
            }
            Stmt::Destroy { arena, span } => {
                if types.get(arena) == Some(&Ty::Cap) {
                    let info = infos.get(arena).cloned().unwrap_or(CapInfo { rights: None, base: None, end: None, state: CapState::Live });
                    if info.state != CapState::Live { return Err(format!("double revoke/destroy of Cap '{}' at {}:{}", arena, span.line, span.col)); }
                    infos.insert(arena.clone(), CapInfo { state: CapState::Revoked, ..info });
                }
            }
            Stmt::Break(_) | Stmt::Continue(_) => {}
        }
    }
    Ok(())
}


fn check_caps_and_volatile_structural(prog: &Program) -> Result<(), String> {
    if CAP_DISABLED_FLAG.load(StdOrdering::SeqCst) { return Ok(()); }
    for func in &prog.fns {
        if func.is_extern { continue; }
        let mut types = HashMap::new();
        let mut infos = HashMap::new();
        for param in &func.params {
            types.insert(param.name.clone(), param.ty);
            if param.ty == Ty::Cap {
                infos.insert(param.name.clone(), CapInfo { rights: None, base: None, end: None, state: CapState::Live });
            }
        }
        cap_stmts(&func.body, prog, &mut types, &mut infos, None)?;
    }
    Ok(())
}

fn check_atomic_type(ty: Ty, prog: &Program, where_text: &str, span: crate::lexer::Span) -> Result<(), String> {
    if let Some(inner) = crate::ast::atomic_elem(ty) {
        let width = crate::ast::ty_size(inner, prog);
        if !matches!(width, 1 | 2 | 4 | 8) {
            return Err(format!("unsupported width: Atomic<{}> width {} at {}:{} ({})", inner.name(), width, span.line, span.col, where_text));
        }
        let align = crate::ast::ty_align(inner, prog);
        if align != width {
            return Err(format!("misaligned atomic: Atomic<{}> align {} != size {} at {}:{} ({})", inner.name(), align, width, span.line, span.col, where_text));
        }
    }
    Ok(())
}

fn ordering_from_expr_structural(expr: &crate::ast::Expr) -> Option<&str> {
    match expr {
        crate::ast::Expr::Var(name, _) => Some(name.as_str()),
        crate::ast::Expr::Field(_, field, _) => Some(field.as_str()),
        _ => None,
    }
}

fn check_atomic_expr_structural(expr: &crate::ast::Expr, prog: &Program, types: &HashMap<String, Ty>) -> Result<(), String> {
    use crate::ast::Expr;
    match expr {
        Expr::Call(name, _, args, span) => {
            match name.as_str() {
                "atomic_load" => {
                    if args.len() != 2 { return Err(format!("atomic_load expects 2 args at {}:{}", span.line, span.col)); }
                    check_atomic_type(semantic_type_of_expr(&args[0], prog, types), prog, "atomic_load", *span)?;
                    let order = ordering_from_expr_structural(&args[1]).ok_or_else(|| format!("atomic_load ordering must be an Ordering literal at {}:{}", span.line, span.col))?;
                    let order = AstOrdering::from_str(order).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", order, span.line, span.col))?;
                    if !order.is_valid_for_load() { return Err(format!("invalid ordering {} for atomic_load at {}:{}", order.as_str(), span.line, span.col)); }
                }
                "atomic_store" => {
                    if args.len() != 3 { return Err(format!("atomic_store expects 3 args at {}:{}", span.line, span.col)); }
                    check_atomic_type(semantic_type_of_expr(&args[0], prog, types), prog, "atomic_store", *span)?;
                    let order = ordering_from_expr_structural(&args[2]).ok_or_else(|| format!("atomic_store ordering must be an Ordering literal at {}:{}", span.line, span.col))?;
                    let order = AstOrdering::from_str(order).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", order, span.line, span.col))?;
                    if !order.is_valid_for_store() { return Err(format!("invalid ordering {} for atomic_store at {}:{}", order.as_str(), span.line, span.col)); }
                }
                "atomic_exchange" | "atomic_fetch_add" | "atomic_fetch_or" => {
                    if args.len() != 3 { return Err(format!("{} expects 3 args at {}:{}", name, span.line, span.col)); }
                    check_atomic_type(semantic_type_of_expr(&args[0], prog, types), prog, name, *span)?;
                    let order = ordering_from_expr_structural(&args[2]).ok_or_else(|| format!("{} ordering must be an Ordering literal at {}:{}", name, span.line, span.col))?;
                    let order = AstOrdering::from_str(order).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", order, span.line, span.col))?;
                    if !order.is_valid_for_rmw() { return Err(format!("invalid ordering {} for {} at {}:{}", order.as_str(), name, span.line, span.col)); }
                }
                "atomic_compare_exchange" | "atomic_compare_exchange_weak" => {
                    if args.len() != 5 { return Err(format!("{} expects 5 args at {}:{}", name, span.line, span.col)); }
                    check_atomic_type(semantic_type_of_expr(&args[0], prog, types), prog, name, *span)?;
                    let success = ordering_from_expr_structural(&args[3]).ok_or_else(|| format!("{} success ordering must be an Ordering literal at {}:{}", name, span.line, span.col))?;
                    let failure = ordering_from_expr_structural(&args[4]).ok_or_else(|| format!("{} failure ordering must be an Ordering literal at {}:{}", name, span.line, span.col))?;
                    let success = AstOrdering::from_str(success).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", success, span.line, span.col))?;
                    let failure = AstOrdering::from_str(failure).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", failure, span.line, span.col))?;
                    if !success.is_valid_for_rmw() || !failure.is_valid_for_cmpxchg_failure() { return Err(format!("invalid compare_exchange ordering at {}:{}", span.line, span.col)); }
                }
                "atomic_fence" => {
                    if args.len() != 1 { return Err(format!("atomic_fence expects 1 arg at {}:{}", span.line, span.col)); }
                    let order = ordering_from_expr_structural(&args[0]).ok_or_else(|| format!("atomic_fence ordering must be an Ordering literal at {}:{}", span.line, span.col))?;
                    let order = AstOrdering::from_str(order).ok_or_else(|| format!("invalid ordering '{}' at {}:{}", order, span.line, span.col))?;
                    if !order.is_valid_for_fence() { return Err(format!("invalid ordering {} for atomic_fence at {}:{}", order.as_str(), span.line, span.col)); }
                }
                _ => {}
            }
            for arg in args { check_atomic_expr_structural(arg, prog, types)?; }
            Ok(())
        }
        Expr::Un(_, inner, _) | Expr::Cast(_, inner, _) | Expr::Assign(_, inner, _) | Expr::NewArr(inner, _) | Expr::Deref(inner, _) | Expr::Field(inner, _, _) | Expr::Ref { expr: inner, .. } => check_atomic_expr_structural(inner, prog, types),
        Expr::Bin(_, left, right, _) => { check_atomic_expr_structural(left, prog, types)?; check_atomic_expr_structural(right, prog, types) }
        Expr::Arr(elements, _) => { for element in elements { check_atomic_expr_structural(element, prog, types)?; } Ok(()) }
        Expr::Index(base, index, _) => { check_atomic_expr_structural(base, prog, types)?; check_atomic_expr_structural(index, prog, types) }
        Expr::CallExpr(callee, args, _) => {
            check_atomic_expr_structural(callee, prog, types)?;
            for arg in args { check_atomic_expr_structural(arg, prog, types)?; }
            Ok(())
        }
        Expr::Closure { body, .. } => {
            let mut inner_types = types.clone();
            atomic_stmts(body, prog, &mut inner_types, &mut HashSet::new())
        }
        Expr::ArenaAlloc { val, .. } => check_atomic_expr_structural(val, prog, types),
        Expr::Destroy(_, _) | Expr::Var(_, _) | Expr::Int(_, _) | Expr::Float(_, _) | Expr::Bool(_, _) | Expr::Str(_, _) | Expr::Null(_) => Ok(()),
    }
}

fn atomic_stmts(stmts: &[crate::ast::Stmt], prog: &Program, types: &mut HashMap<String, Ty>, mutable_vars: &mut HashSet<String>) -> Result<(), String> {
    use crate::ast::Stmt;
    for stmt in stmts {
        match stmt {
            Stmt::Let { name, ty, init, mutable, span } => {
                check_atomic_expr_structural(init, prog, types)?;
                let inferred = semantic_type_of_expr(init, prog, types);
                let dest = (*ty).unwrap_or(inferred);
                if *mutable { mutable_vars.insert(name.clone()); }
                check_atomic_type(dest, prog, "binding", *span)?;
                types.insert(name.clone(), dest);
            }
            Stmt::Assign { name, expr, .. } => {
                check_atomic_expr_structural(expr, prog, types)?;
                if let Some(dest) = types.get(name).copied() { check_atomic_type(dest, prog, "assignment", expr.span())?; }
            }
            Stmt::FieldSet { base, value, .. } => { check_atomic_expr_structural(base, prog, types)?; check_atomic_expr_structural(value, prog, types)?; }
            Stmt::Set { base, index, value, .. } => {
                check_atomic_expr_structural(base, prog, types)?;
                check_atomic_expr_structural(index, prog, types)?;
                check_atomic_expr_structural(value, prog, types)?;
            }
            Stmt::Expr(expr) => {
                check_atomic_expr_structural(expr, prog, types)?;
                if let crate::ast::Expr::Call(name, _, args, span) = expr {
                    if matches!(name.as_str(), "spawn" | "concurrent_share" | "share_mut") {
                        for arg in args {
                            if let Some(var) = expr_var_name(arg) {
                                if mutable_vars.contains(var) && !semantic_type_of_expr(arg, prog, types).is_atomic() {
                                    return Err(format!("mutable non-Atomic '{}' shared through {} at {}:{}", var, name, span.line, span.col));
                                }
                            }
                        }
                    }
                }
            }
            Stmt::If { cond, then_body, else_body, .. } => {
                check_atomic_expr_structural(cond, prog, types)?;
                let mut then_types = types.clone();
                let mut then_mutable = mutable_vars.clone();
                atomic_stmts(then_body, prog, &mut then_types, &mut then_mutable)?;
                if let Some(else_body) = else_body {
                    let mut else_types = types.clone();
                    let mut else_mutable = mutable_vars.clone();
                    atomic_stmts(else_body, prog, &mut else_types, &mut else_mutable)?;
                }
            }
            Stmt::While { cond, body, .. } => {
                check_atomic_expr_structural(cond, prog, types)?;
                let mut body_types = types.clone();
                let mut body_mutable = mutable_vars.clone();
                atomic_stmts(body, prog, &mut body_types, &mut body_mutable)?;
            }
            Stmt::For { init, cond, step, body, .. } => {
                if let Some(init) = init { atomic_stmts(std::slice::from_ref(&**init), prog, types, mutable_vars)?; }
                if let Some(cond) = cond { check_atomic_expr_structural(cond, prog, types)?; }
                if let Some(step) = step { check_atomic_expr_structural(step, prog, types)?; }
                atomic_stmts(body, prog, types, mutable_vars)?;
            }
            Stmt::Return(value, _) => { if let Some(value) = value { check_atomic_expr_structural(value, prog, types)?; } }
            Stmt::Block(body, _) => atomic_stmts(body, prog, types, mutable_vars)?,
            Stmt::Match { expr, arms, .. } => {
                check_atomic_expr_structural(expr, prog, types)?;
                for arm in arms {
                    let mut arm_types = types.clone();
                    let mut arm_mutable = mutable_vars.clone();
                    atomic_stmts(&arm.body, prog, &mut arm_types, &mut arm_mutable)?;
                }
            }
            Stmt::Region { body, .. } | Stmt::Unsafe { body, .. } => atomic_stmts(body, prog, types, mutable_vars)?,
            Stmt::Destroy { .. } | Stmt::Break(_) | Stmt::Continue(_) => {}
        }
    }
    Ok(())
}

fn check_atomic_and_sharing_structural(prog: &Program) -> Result<(), String> {
    if ATOMIC_DISABLED_FLAG.load(StdOrdering::SeqCst) { return Ok(()); }
    for struct_decl in &prog.structs {
        for (field, ty) in &struct_decl.fields {
            check_atomic_type(*ty, prog, "struct field", struct_decl.span)?;
            let _ = field;
        }
    }
    for func in &prog.fns {
        if func.is_extern { continue; }
        let mut types = HashMap::new();
        let mut mutable_vars = HashSet::new();
        for param in &func.params {
            types.insert(param.name.clone(), param.ty);
            check_atomic_type(param.ty, prog, "parameter", param.span)?;
        }
        atomic_stmts(&func.body, prog, &mut types, &mut mutable_vars)?;
    }
    Ok(())
}

fn check_cap_parent_for_binding(
    args: &[crate::ast::Expr],
    types: &HashMap<String, Ty>,
    infos: &HashMap<String, CapInfo>,
    span: crate::lexer::Span,
) -> Result<CapInfo, String> {
    if args.len() != 4 { return Err(format!("cap_derive expects 4 args at {}:{}", span.line, span.col)); }
    let parent = cap_arg_name(&args[0]).ok_or_else(|| format!("cap_derive parent must be a Cap at {}:{}", span.line, span.col))?;
    let info = cap_info_for(types, infos, &args[0]).ok_or_else(|| format!("cap_derive parent '{}' is not a Cap at {}:{}", parent, span.line, span.col))?;
    if info.state != CapState::Live { return Err(format!("cap_derive uses revoked cap '{}' at {}:{}", parent, span.line, span.col)); }
    if let (Some(parent_rights), Some(rights)) = (info.rights, expr_int_value(&args[1])) {
        if rights & !parent_rights != 0 { return Err(format!("capability amplification at {}:{}", span.line, span.col)); }
    }
    if let (Some(base), Some(end)) = (expr_int_value(&args[2]), expr_int_value(&args[3])) {
        if base >= end { return Err(format!("invalid derived capability range at {}:{}", span.line, span.col)); }
        if let (Some(parent_base), Some(parent_end)) = (info.base, info.end) {
            if base < parent_base || end > parent_end { return Err(format!("capability range expansion at {}:{}", span.line, span.col)); }
        }
    }
    Ok(info)
}
