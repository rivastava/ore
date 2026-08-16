// IR structural verification. Run after every optimizer pass (env ORE_VERIFY_IR=1
// or any debug build) so malformed IR is caught at the pass that produced it.
//
// Checks: block terminators, branch targets, CFG predecessor consistency,
// every used vreg is defined-or-parameter, type consistency per instruction,
// and linear use-before-def within a block.

use crate::ast::Ty;
use crate::cfg::Cfg;
use crate::ir::{ConstVal, Function, Inst};
use std::collections::HashMap;

// Iterative dominator computation (same fixpoint used by the loop analysis).
// dom[i] = set of block indices that dominate block i (dom[i] includes i).
fn dominators(f: &Function) -> Vec<Vec<usize>> {
    let cfg = Cfg::build(f);
    let n = f.blocks.len();
    let mut dom: Vec<Vec<usize>> = vec![vec![0]; n];
    for b in 1..n {
        dom[b] = (0..n).collect();
    }
    loop {
        let mut changed = false;
        for b in 1..n {
            if cfg.pred[b].is_empty() {
                continue;
            }
            let mut newd: Vec<usize> = dom[cfg.pred[b][0]].clone();
            for &p in cfg.pred[b].iter().skip(1) {
                newd.retain(|x| dom[p].contains(x));
            }
            newd.push(b);
            newd.sort_unstable();
            newd.dedup();
            if newd != dom[b] {
                dom[b] = newd;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    dom
}

pub fn verify(f: &Function) -> Vec<String> {
    let mut errs = Vec::new();
    let n = f.blocks.len();
    if n == 0 {
        errs.push(format!("{}: no blocks", f.name));
        return errs;
    }

    // --- terminators: Jump/Ret may only appear as the last instruction; a
    // block may otherwise end in a non-terminator and fall through ---
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            let is_last = ii + 1 == b.insts.len();
            if matches!(inst, Inst::Jump { .. } | Inst::Ret { .. }) && !is_last {
                errs.push(format!(
                    "{}: bb{} Jump/Ret at inst {} not last (block len {})",
                    f.name,
                    bi,
                    ii,
                    b.insts.len()
                ));
            }
            let t = branch_target(inst);
            if let Some(t) = t {
                if t as usize >= n {
                    errs.push(format!(
                        "{}: bb{} branch target {} out of range ({} blocks)",
                        f.name, bi, t, n
                    ));
                }
            }
        }
    }

    // --- CFG predecessor consistency (Cfg::build is ground truth; check the
    // derived pred/succ arrays are self-consistent and complete) ---
    let cfg = Cfg::build(f);
    for (bi, _b) in f.blocks.iter().enumerate() {
        for &p in &cfg.pred[bi] {
            if !cfg.succ[p].contains(&bi) {
                errs.push(format!(
                    "{}: pred/succ mismatch: bb{} lists pred bb{} without edge",
                    f.name, bi, p
                ));
            }
        }
    }

    // --- definitions: every used vreg is a parameter or has a def ---
    let mut param_vregs: Vec<u32> = f.params.iter().map(|p| p.2).collect();
    // parameters may be renumbered if a pass renames; if a param vreg is >=
    // n_vregs that is itself a corruption signal
    for &p in &param_vregs {
        if p as usize >= f.n_vregs as usize {
            errs.push(format!(
                "{}: param vreg {} >= n_vregs {}",
                f.name, p, f.n_vregs
            ));
        }
    }
    let mut defined: std::collections::HashSet<u32> = std::collections::HashSet::new();
    for b in &f.blocks {
        for inst in &b.insts {
            if let Some(d) = crate::ir::inst_def_vreg(inst) {
                if d as usize >= f.n_vregs as usize {
                    errs.push(format!(
                        "{}: def vreg {} >= n_vregs {} ({:?})",
                        f.name, d, f.n_vregs, inst
                    ));
                }
                defined.insert(d);
            }
        }
    }
    param_vregs.sort_unstable();
    for b in &f.blocks {
        for (ii, inst) in b.insts.iter().enumerate() {
            for u in inst_uses(inst) {
                if u as usize >= f.n_vregs as usize {
                    errs.push(format!(
                        "{}: use vreg {} >= n_vregs {} ({:?})",
                        f.name, u, f.n_vregs, inst
                    ));
                    continue;
                }
                if !defined.contains(&u) && !param_vregs.binary_search(&u).is_ok() {
                    errs.push(format!(
                        "{}: use of vreg {} with no definition ({:?} @bb{}:{})",
                        f.name, u, inst, b_index(f, b), ii
                    ));
                }
            }
        }
    }

    // --- dominance: for a vreg with a single definition, that definition must
    // dominate every use (same block, def before use). Multi-def vregs (mutable
    // variables) are position-sensitive and exempt. ---
    let dom = dominators(f);
    let mut def_count: HashMap<u32, usize> = HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            if let Some(d) = crate::ir::inst_def_vreg(inst) {
                *def_count.entry(d).or_insert(0) += 1;
            }
        }
    }
    // for vregs with exactly one def, record its (block, inst)
    let mut single_def: HashMap<u32, (usize, usize)> = HashMap::new();
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            if let Some(d) = crate::ir::inst_def_vreg(inst) {
                if def_count.get(&d).copied().unwrap_or(0) == 1 {
                    single_def.insert(d, (bi, ii));
                }
            }
        }
    }
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            for u in inst_uses(inst) {
                if def_count.get(&u).copied().unwrap_or(0) != 1 {
                    continue; // multi-def (mutable) vreg: exempt
                }
                if param_vregs.binary_search(&u).is_ok() {
                    continue;
                }
                let (db, di) = match single_def.get(&u) {
                    Some(&x) => x,
                    None => continue,
                };
                let ok = if db == bi {
                    di < ii
                } else {
                    dom[bi].contains(&db)
                };
                if !ok {
                    errs.push(format!(
                        "{}: def of vreg {} (bb{}:{}) does not dominate use at bb{}:{} ({:?})",
                        f.name, u, db, di, bi, ii, inst
                    ));
                }
            }
        }
    }

    // --- type consistency ---
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            check_inst_types(f, inst, bi, ii, &mut errs);
        }
    }

    errs
}

fn b_index<'a>(f: &'a Function, target: &'a crate::ir::Block) -> usize {
    f.blocks
        .iter()
        .position(|b| std::ptr::eq(b, target))
        .unwrap_or(usize::MAX)
}

fn branch_target(inst: &Inst) -> Option<u32> {
    match inst {
        Inst::Jump { target } => Some(*target),
        Inst::BrZero { target, .. }
        | Inst::BrNotZero { target, .. }
        | Inst::BrCmp { target, .. } => Some(*target),
        _ => None,
    }
}

pub fn inst_uses(i: &Inst) -> Vec<u32> {
    use Inst::*;
    match i {
        Move { src, .. } => vec![*src],
        LoadConst { .. } => Vec::new(),
        Bin { a, b, .. } => vec![*a, *b],
        FBin { a, b, .. } => vec![*a, *b],
        Cmp { a, b, .. } => vec![*a, *b],
        I2F { src, .. } | F2I { src, .. } | Un { src, .. } => vec![*src],
        Alloc { nbytes, .. } => vec![*nbytes],
        ArrGet { base, idx, .. } => vec![*base, *idx],
        ArrSet { base, idx, val } => vec![*base, *idx, *val],
        FieldGet { base, .. } => vec![*base],
        FieldSet { base, val, .. } => vec![*base, *val],
        MkBox { val, .. } => vec![*val],
        BoxLoad { bptr, .. } => vec![*bptr],
        BoxStore { bptr, val } => vec![*bptr, *val],
        MkClosure { env, .. } => vec![*env],
        ClosureCall { clos, args, .. } => {
            let mut v = vec![*clos];
            v.extend(args.iter().copied());
            v
        }
        Call { args, .. } => args.clone(),
        Print { arg, .. } => vec![*arg],
        StrLen { s, .. } => vec![*s],
        StrCode { s, idx, .. } => vec![*s, *idx],
        StrEq { a, b, .. } => vec![*a, *b],
        StrSlice { s, a, b, .. } => vec![*s, *a, *b],
        StrCat { a, b, .. } => vec![*a, *b],
        ItoA { v, .. } => vec![*v],
        Ret { val, .. } => val.iter().copied().collect(),
        BrZero { cond, .. } | BrNotZero { cond, .. } => vec![*cond],
        BrCmp { a, b, .. } => vec![*a, *b],
        Jump { .. } => Vec::new(),
        Nop => Vec::new(),
    }
}

fn ty_of(f: &Function, v: u32) -> Option<Ty> {
    f.vreg_ty.get(&v).cloned()
}

fn ty_name(t: &Ty) -> &'static str {
    use Ty::*;
    match t {
        Int => "Int",
        Float => "Float",
        Bool => "Bool",
        Str => "Str",
        Ptr => "Ptr",
        PtrStruct(_) => "PtrStruct",
        PtrF => "PtrF",
        PtrT(_) => "PtrT",
        Struct(_) => "Struct",
        Closure(_) => "Closure",
        Enum(_) => "Enum",
        TypeParam(_) => "TypeParam",
        Void => "Void",
    }
}

// Types are "compatible" if identical, bool<->int (bool is int-backed), or a
// pointer form matches its aggregate referent (structs/enums/closures/arrays
// are passed by pointer; the value vreg then holds the pointer form).
fn is_pointer_like(t: &Ty) -> bool {
    use Ty::*;
    matches!(
        t,
        Ptr | PtrStruct(_) | PtrF | PtrT(_) | Struct(_) | Enum(_) | Closure(_)
    )
}

// Types are "compatible" if identical, bool<->int (bool is int-backed),
// pointer-like types are mutually compatible and int-compatible (pointers are
// int-backed and null is an Int(0) constant), or a pointer form matches its
// aggregate referent.
fn compatible(a: &Ty, b: &Ty) -> bool {
    if a == b {
        return true;
    }
    use Ty::*;
    match (a, b) {
        (Int, Bool) | (Bool, Int) => true,
        (PtrStruct(i), Struct(j)) | (Struct(i), PtrStruct(j)) => i == j,
        (PtrT(i), TypeParam(j)) | (TypeParam(i), PtrT(j)) => i == j,
        (PtrF, Float) | (Float, PtrF) => true,
        _ => is_pointer_like(a) && is_pointer_like(b) || (is_pointer_like(a) && *b == Int) || (is_pointer_like(b) && *a == Int),
    }
}

fn check_inst_types(f: &Function, inst: &Inst, bi: usize, ii: usize, errs: &mut Vec<String>) {
    use Inst::*;
    let mut bad = |msg: &str| errs.push(format!("{}: bb{}:{}: {}", f.name, bi, ii, msg));
    match inst {
        Move { dst, src } => {
            let (d, s) = (ty_of(f, *dst), ty_of(f, *src));
            if let (Some(d), Some(s)) = (d, s) {
                if !compatible(&d, &s) {
                    bad(&format!("Move type mismatch: dst {:?} src {:?}", d, s));
                }
            }
        }
        Bin { dst, a, b, .. } => {
            let (d, ta, tb) = (ty_of(f, *dst), ty_of(f, *a), ty_of(f, *b));
            if let (Some(x), Some(y)) = (ta.clone(), tb.clone()) {
                if !compatible(&x, &y) {
                    bad(&format!("Bin operand type mismatch: {:?} vs {:?}", x, y));
                }
            }
            if let (Some(d), Some(t)) = (d, ta) {
                if !compatible(&d, &t) {
                    bad(&format!("Bin dst type {:?} != operand {:?}", d, t));
                }
            }
        }
        FBin { dst, a, b, .. } => {
            for (name, v) in [("a", a), ("b", b), ("dst", dst)] {
                if let Some(t) = ty_of(f, *v) {
                    if t != Ty::Float {
                        bad(&format!("FBin {} not float: {:?}", name, t));
                    }
                }
            }
        }
        Cmp { dst, a, b, .. } => {
            let (da, db) = (ty_of(f, *a), ty_of(f, *b));
            if let (Some(x), Some(y)) = (da, db) {
                if !compatible(&x, &y) {
                    bad(&format!("Cmp operand type mismatch: {:?} vs {:?}", x, y));
                }
            }
            if let Some(d) = ty_of(f, *dst) {
                if d != Ty::Bool {
                    bad(&format!("Cmp dst not bool: {:?}", d));
                }
            }
        }
        I2F { dst, src } => {
            if ty_of(f, *src).as_ref() == Some(&Ty::Float) {
                bad("I2F src is float");
            }
            if ty_of(f, *dst).as_ref() == Some(&Ty::Int) {
                bad("I2F dst is int");
            }
        }
        F2I { dst, src } => {
            if ty_of(f, *src).as_ref() == Some(&Ty::Int) {
                bad("F2I src is int");
            }
            if ty_of(f, *dst).as_ref() == Some(&Ty::Float) {
                bad("F2I dst is float");
            }
        }
        Un { dst, src, .. } => {
            let (d, s) = (ty_of(f, *dst), ty_of(f, *src));
            if let (Some(d), Some(s)) = (d, s) {
                if !compatible(&d, &s) {
                    bad(&format!("Un type mismatch: dst {:?} src {:?}", d, s));
                }
            }
        }
        LoadConst { dst, val, .. } => {
            let mut mism = |v: Ty, dt: &Ty| errs.push(format!(
                "{}: bb{}:{}: LoadConst {} but dst typed {:?}",
                f.name, bi, ii, ty_name(&v), dt
            ));
            if let Some(dt) = ty_of(f, *dst) {
                match val {
                    // Int(0) doubles as null for any pointer-ish type
                    ConstVal::Int(0) => {
                        let is_ptr = matches!(
                            dt,
                            Ty::Ptr
                                | Ty::PtrStruct(_)
                                | Ty::PtrF
                                | Ty::PtrT(_)
                                | Ty::Struct(_)
                                | Ty::Enum(_)
                                | Ty::Closure(_)
                        );
                        if !is_ptr && dt != Ty::Int && dt != Ty::Bool {
                            mism(Ty::Int, &dt);
                        }
                    }
                    ConstVal::Int(_) => {
                        if dt != Ty::Int && dt != Ty::Bool {
                            mism(Ty::Int, &dt);
                        }
                    }
                    ConstVal::Float(_) => {
                        if dt != Ty::Float {
                            mism(Ty::Float, &dt);
                        }
                    }
                    ConstVal::Bool(_) => {
                        if dt != Ty::Bool && dt != Ty::Int {
                            mism(Ty::Bool, &dt);
                        }
                    }
                    ConstVal::Str(_) => {
                        if dt != Ty::Str {
                            mism(Ty::Str, &dt);
                        }
                    }
                }
            }
        }
        BrZero { cond, .. } | BrNotZero { cond, .. } => {
            if let Some(t) = ty_of(f, *cond) {
                if t != Ty::Int && t != Ty::Bool {
                    bad(&format!("branch cond not int/bool: {:?}", t));
                }
            }
        }
        BrCmp { a, b, .. } => {
            let (da, db) = (ty_of(f, *a), ty_of(f, *b));
            if let (Some(x), Some(y)) = (da, db) {
                if !compatible(&x, &y) {
                    bad(&format!("BrCmp operand type mismatch: {:?} vs {:?}", x, y));
                }
            }
        }
        Ret { val, ty } => {
            if let Some(v) = val {
                if let Some(t) = ty_of(f, *v) {
                    if *ty != Ty::Void && !compatible(&t, ty) {
                        bad(&format!(
                            "Ret value type {:?} != fn ret {:?}",
                            t, ty
                        ));
                    }
                }
            }
        }
        _ => {}
    }
}
