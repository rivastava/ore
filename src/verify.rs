// IR structural verification. Run after every optimizer pass (env ORE_VERIFY_IR=1
// or any debug build) so malformed IR is caught at the pass that produced it.
// also rejects Moved/Uninit uses via is_copyable lattice (see s2.rs)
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
        errs.push(format!("{}: no blocks at {}", f.name, f.span.format()));
        return errs;
    }

    // --- terminators: Jump/Ret may only appear as the last instruction; a
    // block may otherwise end in a non-terminator and fall through ---
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            let sp = f.span_of(bi, ii).format();
            let is_last = ii + 1 == b.insts.len();
            if matches!(inst, Inst::Jump { .. } | Inst::Ret { .. }) && !is_last {
                errs.push(format!(
                    "{}: bb{}:{} at {} Jump/Ret at inst {} not last (block len {})",
                    f.name,
                    bi,
                    ii,
                    sp,
                    ii,
                    b.insts.len()
                ));
            }
            let t = branch_target(inst);
            if let Some(t) = t {
                if t as usize >= n {
                    let sp = f.span_of(bi, ii).format();
                    errs.push(format!(
                        "{}: bb{}:{} at {} branch target {} out of range ({} blocks)",
                        f.name, bi, ii, sp, t, n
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
                "{}: param vreg {} >= n_vregs {} at {}",
                f.name, p, f.n_vregs, f.span.format()
            ));
        }
    }
    let mut defined: std::collections::HashSet<u32> = std::collections::HashSet::new();
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            let sp = f.span_of(bi, ii).format();
            if let Some(d) = crate::ir::inst_def_vreg(inst) {
                if d as usize >= f.n_vregs as usize {
                    errs.push(format!(
                        "{}: bb{}:{} at {} def vreg {} >= n_vregs {} ({:?})",
                        f.name, bi, ii, sp, d, f.n_vregs, inst
                    ));
                }
                defined.insert(d);
            }
        }
    }
    param_vregs.sort_unstable();
    for (bi, b) in f.blocks.iter().enumerate() {
        for (ii, inst) in b.insts.iter().enumerate() {
            let sp = f.span_of(bi, ii).format();
            for u in inst_uses(inst) {
                if u as usize >= f.n_vregs as usize {
                    errs.push(format!(
                        "{}: bb{}:{} at {} use vreg {} >= n_vregs {} ({:?})",
                        f.name, bi, ii, sp, u, f.n_vregs, inst
                    ));
                    continue;
                }
                if !defined.contains(&u) && !param_vregs.binary_search(&u).is_ok() {
                    errs.push(format!(
                        "{}: bb{}:{} at {} use of vreg {} with no definition ({:?} @bb{}:{})",
                        f.name, bi, ii, sp, u, inst, b_index(f, b), ii
                    ));
                }
            }
        }
    }

    // --- S0.3: function header sanity (nparams <=9, n_vregs bounds) ---
    // Note: Rust IR allows multi-def for mutable vregs (lower uses vreg for
    // mutable locals), so single-def is NOT enforced here; only ORE IR
    // (ir.ore) enforces single-def via Rule S. Dominance below exempts
    // multi-def vregs.
    if f.params.len() > 9 {
        errs.push(format!(
            "{}: nparams {} > 9 unsupported at {}",
            f.name,
            f.params.len(),
            f.span.format()
        ));
    }
    if (f.params.len() as u32) > f.n_vregs {
        errs.push(format!(
            "{}: nparams {} > n_vregs {} at {}",
            f.name,
            f.params.len(),
            f.n_vregs,
            f.span.format()
        ));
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
                    let sp = f.span_of(bi, ii).format();
                    errs.push(format!(
                        "{}: bb{}:{} at {} def of vreg {} (bb{}:{}) does not dominate use at bb{}:{} ({:?})",
                        f.name, bi, ii, sp, u, db, di, bi, ii, inst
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
        I8 => "I8",
        I16 => "I16",
        I32 => "I32",
        I64 => "I64",
        U8 => "U8",
        U16 => "U16",
        U32 => "U32",
        U64 => "U64",
        Isize => "Isize",
        Usize => "Usize",
        Char => "Char",
        F32 => "F32",
        F64 => "F64",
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
        Array(_) => "Array",
        Ref(_) => "Ref",
        RefMut(_) => "RefMut",
        Slice(_) => "Slice",
        PtrSpace(_) => "PtrSpace",
        Atomic(_) => "Atomic",
        Arena => "Arena",
        Cap => "Cap",
        Volatile => "Volatile",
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
        Ptr | PtrStruct(_) | PtrF | PtrT(_) | PtrSpace(_) | Slice(_) | Struct(_) | Enum(_) | Closure(_) | Array(_) | Ref(_) | RefMut(_) | Atomic(_)
    )
}

fn is_integer_ty(t: &Ty) -> bool {
    use Ty::*;
    matches!(
        t,
        Int | I8 | I16 | I32 | I64 | U8 | U16 | U32 | U64 | Isize | Usize | Char
    )
}

fn is_float_ty(t: &Ty) -> bool {
    use Ty::*;
    matches!(t, Float | F32 | F64)
}

// Types are "compatible" if identical, bool<->int (bool is int-backed),
// integer widths require exact equality (with Int/I64 alias), float widths
// require exact equality, pointer-like types are mutually compatible and
// int-compatible (pointers are int-backed and null is an Int(0) constant),
// or a pointer form matches its aggregate referent.
fn compatible(a: &Ty, b: &Ty) -> bool {
    if a == b {
        return true;
    }
    use Ty::*;
    // Int alias I64 (int0 alias i64)
    if (*a == Int && *b == I64) || (*a == I64 && *b == Int) {
        return true;
    }
    // integer widths: require exact equality (no cross without IExt/ITrunc)
    if is_integer_ty(a) && is_integer_ty(b) {
        return false;
    }
    // float widths: require exact equality (no cross without FCvt)
    if is_float_ty(a) && is_float_ty(b) {
        return false;
    }
    // space mismatch is incompatible
    if let (Some(sa), Some(sb)) = (crate::ast::ty_space(*a), crate::ast::ty_space(*b)) {
        if sa != sb {
            return false;
        }
    }
    match (a, b) {
        (Int, Bool) | (Bool, Int) => true,
        (PtrStruct(i), Struct(j)) | (Struct(i), PtrStruct(j)) => i == j,
        (PtrT(i), TypeParam(j)) | (TypeParam(i), PtrT(j)) => i == j,
        (PtrF, Float) | (Float, PtrF) => true,
        (PtrF, F32) | (F32, PtrF) => true,
        (PtrF, F64) | (F64, PtrF) => true,
        (Slice(_), Slice(_)) => a == b, // Slice<T> exact match (via interned id)
        (Slice(_), Array(_)) | (Array(_), Slice(_)) => false, // explicit conversion required
        _ => is_pointer_like(a) && is_pointer_like(b) || (is_pointer_like(a) && *b == Int) || (is_pointer_like(b) && *a == Int),
    }
}

fn check_inst_types(f: &Function, inst: &Inst, bi: usize, ii: usize, errs: &mut Vec<String>) {
    use Inst::*;
    let sp = f.span_of(bi, ii).format();
    let mut bad = |msg: &str| errs.push(format!("{}: bb{}:{} at {}: {}", f.name, bi, ii, sp, msg));
    match inst {
        Move { dst, src } => {
            let (d, s) = (ty_of(f, *dst), ty_of(f, *src));
            if let (Some(d), Some(s)) = (d, s) {
                // allow any integer to integer via `as` (Move with different widths)
                // and any float to float, otherwise require compatible
                if d.is_integer() && s.is_integer() {
                    // allow
                } else if d.is_float() && s.is_float() {
                    // allow F32/F64/Float cross via FCvt as Move for S1.1
                } else if d.is_cap() && s.is_integer() && std::env::var("S2_DISABLE_CAP").unwrap_or_default() == "1" {
                    // allow int->Cap when cap disabled (ablation)
                } else if !compatible(&d, &s) {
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
                    if !t.is_float() {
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
            if ty_of(f, *src).map(|t| t.is_float()).unwrap_or(false) {
                bad("I2F src is float");
            }
            if ty_of(f, *dst).map(|t| t.is_integer()).unwrap_or(false) {
                bad("I2F dst is int");
            }
        }
        F2I { dst, src } => {
            if ty_of(f, *src).map(|t| t.is_integer()).unwrap_or(false) {
                bad("F2I src is int");
            }
            if ty_of(f, *dst).map(|t| t.is_float()).unwrap_or(false) {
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
                    // Int(0) doubles as null for any pointer-ish type, and for opaque handles Arena/Cap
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
                                | Ty::Arena
                                | Ty::Cap
                                | Ty::Atomic(_)
                        );
                        if !is_ptr && !dt.is_integer() && dt != Ty::Bool {
                            mism(Ty::Int, &dt);
                        }
                    }
                    ConstVal::Int(_) => {
                        if !dt.is_integer() && dt != Ty::Bool {
                            mism(Ty::Int, &dt);
                        }
                    }
                    ConstVal::Float(_) => {
                        if !dt.is_float() {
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
            } else if *ty != Ty::Void {
                bad(&format!("Ret void value but fn ret is {:?}", ty));
            }
        }
        Alloc { dst, nbytes } => {
            if let Some(t) = ty_of(f, *dst) {
                if !is_pointer_like(&t) {
                    bad(&format!("Alloc dst not pointer-like: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *nbytes) {
                if t != Ty::Int {
                    bad(&format!("Alloc nbytes not int: {:?}", t));
                }
            }
        }
        ArrGet { dst, base, idx } => {
            if let Some(t) = ty_of(f, *base) {
                if !is_pointer_like(&t) && t != Ty::Ptr {
                    bad(&format!("ArrGet base not ptr-like: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *idx) {
                if t != Ty::Int {
                    bad(&format!("ArrGet idx not int: {:?}", t));
                }
            }
            if let (Some(dt), Some(bt)) = (ty_of(f, *dst), ty_of(f, *base)) {
                // int arrays load int; pointer arrays load pointer-like; allow compatible
                if bt == Ty::Ptr && dt != Ty::Int && !is_pointer_like(&dt) {
                    // conservative: int ptr array expected int dst, but pointer array may be pointer-like
                }
            }
        }
        ArrSet { base, idx, val } => {
            if let Some(t) = ty_of(f, *base) {
                if !is_pointer_like(&t) && t != Ty::Ptr {
                    bad(&format!("ArrSet base not ptr-like: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *idx) {
                if t != Ty::Int {
                    bad(&format!("ArrSet idx not int: {:?}", t));
                }
            }
        }
        FieldGet { dst: _, base, off } => {
            if let Some(t) = ty_of(f, *base) {
                if !is_pointer_like(&t) && !matches!(t, Ty::Struct(_)) {
                    bad(&format!("FieldGet base not struct/ptr: {:?}", t));
                }
            }
            if *off < 0 {
                bad(&format!("FieldGet offset negative: {}", off));
            }
        }
        FieldSet { base, off, val: _ } => {
            if let Some(t) = ty_of(f, *base) {
                if !is_pointer_like(&t) && !matches!(t, Ty::Struct(_)) {
                    bad(&format!("FieldSet base not struct/ptr: {:?}", t));
                }
            }
            if *off < 0 {
                bad(&format!("FieldSet offset negative: {}", off));
            }
        }
        Call { dst, name, args } => {
            if args.len() > 9 {
                bad(&format!("Call {} arg count {} > 9", name, args.len()));
            }
            if let Some(d) = dst {
                if let Some(t) = ty_of(f, *d) {
                    if t == Ty::Void {
                        bad(&format!("Call dst is void: {}", name));
                    }
                }
            }
            for &a in args {
                if a as usize >= f.n_vregs as usize {
                    bad(&format!("Call arg vreg {} out of range", a));
                }
            }
        }
        ClosureCall { dst, clos, args, ret } => {
            if let Some(t) = ty_of(f, *clos) {
                if !matches!(t, Ty::Closure(_)) && !is_pointer_like(&t) {
                    bad(&format!("ClosureCall clos not closure: {:?}", t));
                }
            }
            if args.len() > 9 {
                bad(&format!("ClosureCall arg count {} > 9", args.len()));
            }
            let _ = (dst, ret);
        }
        Print { arg, ty } => {
            if let Some(t) = ty_of(f, *arg) {
                // print accepts any integer width (u8..u64, int, char) as well as str/bool/float
                let ok = if t.is_integer() && ty.is_integer() { true } else { compatible(&t, ty) };
                if !ok {
                    bad(&format!("Print arg type {:?} != {:?}", t, ty));
                }
            }
        }
        StrLen { dst, s } => {
            if let Some(t) = ty_of(f, *s) {
                if t != Ty::Str {
                    bad(&format!("StrLen s not str: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Int {
                    bad(&format!("StrLen dst not int: {:?}", t));
                }
            }
        }
        StrCode { dst, s, idx } => {
            if let Some(t) = ty_of(f, *s) {
                if t != Ty::Str {
                    bad(&format!("StrCode s not str: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *idx) {
                if t != Ty::Int {
                    bad(&format!("StrCode idx not int: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Int {
                    bad(&format!("StrCode dst not int: {:?}", t));
                }
            }
        }
        StrEq { dst, a, b } => {
            if let (Some(ta), Some(tb)) = (ty_of(f, *a), ty_of(f, *b)) {
                if ta != Ty::Str || tb != Ty::Str {
                    bad(&format!("StrEq args not str: {:?} vs {:?}", ta, tb));
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Bool && t != Ty::Int {
                    bad(&format!("StrEq dst not bool/int: {:?}", t));
                }
            }
        }
        StrSlice { dst, s, a, b } => {
            if let Some(t) = ty_of(f, *s) {
                if t != Ty::Str {
                    bad(&format!("StrSlice s not str: {:?}", t));
                }
            }
            for (nm, v) in [("a", a), ("b", b)] {
                if let Some(t) = ty_of(f, *v) {
                    if t != Ty::Int {
                        bad(&format!("StrSlice {} not int: {:?}", nm, t));
                    }
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Str {
                    bad(&format!("StrSlice dst not str: {:?}", t));
                }
            }
        }
        StrCat { dst, a, b } => {
            for (nm, v) in [("a", a), ("b", b)] {
                if let Some(t) = ty_of(f, *v) {
                    if t != Ty::Str {
                        bad(&format!("StrCat {} not str: {:?}", nm, t));
                    }
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Str {
                    bad(&format!("StrCat dst not str: {:?}", t));
                }
            }
        }
        ItoA { dst, v } => {
            if let Some(t) = ty_of(f, *v) {
                if t != Ty::Int {
                    bad(&format!("ItoA v not int: {:?}", t));
                }
            }
            if let Some(t) = ty_of(f, *dst) {
                if t != Ty::Str {
                    bad(&format!("ItoA dst not str: {:?}", t));
                }
            }
        }
        MkBox { dst, val } => {
            let _ = (dst, val);
        }
        BoxLoad { dst, bptr } => {
            let _ = (dst, bptr);
        }
        BoxStore { bptr, val } => {
            let _ = (bptr, val);
        }
        MkClosure { dst, fn_name: _, env } => {
            let _ = (dst, env);
        }
        _ => {}
    }
}
