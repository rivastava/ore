use crate::ast::{BinOp, Expr, Stmt, Ty, UnOp};
use crate::ir::{Block, CmpOp, ConstVal, Function, Inst, Program as IrProgram, VReg};
use std::collections::HashMap;

pub struct LowerError {
    pub msg: String,
    pub line: u32,
}

pub fn lower(prog: &crate::ast::Program) -> Result<IrProgram, LowerError> {
    let mut ctx = LowerCtx::default();

    // Pass 1: collect signatures
    for f in &prog.fns {
        if !f.tparams.is_empty() {
            // generic: store as template, no fixed signature
            ctx.templates.insert(f.name.clone(), (f.tparams.clone(), f.clone()));
            continue;
        }
        let sig = (
            f.params.iter().map(|p| p.ty).collect::<Vec<_>>(),
            f.ret,
        );
        if ctx.sigs.insert(f.name.clone(), sig).is_some() {
            return Err(LowerError {
                msg: format!("duplicate function '{}'", f.name),
                line: f.span.line,
            });
        }
    }
    // collect struct declarations
    for sd in &prog.structs {
        let id = ctx.structs.len() as u32;
        if ctx.struct_ids.insert(sd.name.clone(), id).is_some() {
            return Err(LowerError {
                msg: format!("duplicate struct '{}'", sd.name),
                line: sd.span.line,
            });
        }
        ctx.structs.push(sd.clone());
    }
    // collect enum declarations + variant names
    for ed in &prog.enums {
        let eid = ctx.enums.len() as u32;
        if ctx.enum_ids.insert(ed.name.clone(), eid).is_some() {
            return Err(LowerError {
                msg: format!("duplicate enum '{}'", ed.name),
                line: ed.span.line,
            });
        }
        for (vi, (vname, _)) in ed.variants.iter().enumerate() {
            if ctx.variant_ids.insert(vname.clone(), (eid, vi as u32)).is_some() {
                return Err(LowerError {
                    msg: format!("duplicate variant '{}'", vname),
                    line: ed.span.line,
                });
            }
        }
        ctx.enums.push(ed.clone());
    }
    // closure type signatures
    ctx.closure_sigs = prog.closure_types.clone();

    let mut ir = IrProgram::default();
    for f in &prog.fns {
        if !f.tparams.is_empty() {
            continue; // generic templates are lowered per-instantiation
        }
        if f.is_extern {
            // extern declarations: no body; the signature drives ABI at call sites
            ir.externs.push((
                f.name.clone(),
                f.params.iter().map(|p| p.ty).collect::<Vec<_>>(),
                f.ret,
            ));
            continue;
        }
        let func = ctx.lower_fn(f)?;
        ir.functions.push(func);
    }
    // append closure functions (created while lowering bodies)
    ir.functions.extend(ctx.pending_fns.drain(..));
    // append monomorphized generic instances
    ir.functions.extend(ctx.instanced_fns.drain(..));
    // hoist constants to function entry (pure, single-def): loop-invariant
    // constants are then materialized once instead of every iteration
    for f in &mut ir.functions {
        let mut hoisted = Vec::new();
        for bi in 1..f.blocks.len() {
            let mut kept = Vec::new();
            for inst in std::mem::take(&mut f.blocks[bi].insts) {
                if let Inst::LoadConst { .. } = inst {
                    hoisted.push(inst);
                } else {
                    kept.push(inst);
                }
            }
            f.blocks[bi].insts = kept;
        }
        let entry = &mut f.blocks[0].insts;
        let mut all = hoisted;
        all.extend(std::mem::take(entry));
        *entry = all;
    }
    // global deduped string pool
    for f in &ir.functions {
        for s in &f.str_pool {
            if !ir.strings.contains(s) {
                ir.strings.push(s.clone());
            }
        }
    }
    Ok(ir)
}

type Sig = (Vec<Ty>, Ty);

#[derive(Default)]
struct LowerCtx {
    sigs: HashMap<String, Sig>,
    structs: Vec<crate::ast::StructDecl>,
    struct_ids: HashMap<String, u32>,
    enums: Vec<crate::ast::EnumDecl>,
    enum_ids: HashMap<String, u32>,
    // variant name -> (enum id, variant index)
    variant_ids: HashMap<String, (u32, u32)>,
    closure_sigs: Vec<(Vec<Ty>, Ty)>,
    closure_counter: u32,
    pending_fns: Vec<Function>,
    // generic function templates: name -> (tparam names, decl)
    templates: HashMap<String, (Vec<String>, crate::ast::FnDecl)>,
    // monomorphized instances: (name, type args) -> concrete fn name
    instances: HashMap<(String, Vec<Ty>), String>,
    instance_counter: u32,
    instanced_fns: Vec<Function>,
}

// how a variable is accessed:
//  - None: plain vreg
//  - Box(b): value lives at [b]; b is a box pointer vreg
//  - EnvSlot(e, s): box pointer at [e + 8*s]
#[derive(Clone, Copy, Debug)]
enum Cap {
    Box(VReg),
    EnvSlot(VReg, usize),
}

#[derive(Clone)]
struct Local {
    reg: VReg,
    ty: Ty,
    mutable: bool,
    cap: Option<Cap>,
}

struct FnCtx {
    name: String,
    ret: Ty,
    fn_ir: Function,
    cur_block: u32,
    scopes: Vec<HashMap<String, Local>>,
    loops: Vec<(u32, u32)>,
    array_elems: HashMap<VReg, Ty>, // ptr vreg -> element type
}

impl FnCtx {
    fn new_block(&mut self) -> u32 {
        self.fn_ir.blocks.push(Block::default());
        (self.fn_ir.blocks.len() - 1) as u32
    }

    fn set_cur(&mut self, b: u32) {
        self.cur_block = b;
    }

    fn emit(&mut self, inst: Inst) {
        self.fn_ir.blocks[self.cur_block as usize].insts.push(inst);
    }

    fn new_vreg(&mut self, ty: Ty) -> VReg {
        self.fn_ir.new_vreg(ty)
    }

    fn lookup(&self, name: &str) -> Option<&Local> {
        for s in self.scopes.iter().rev() {
            if let Some(l) = s.get(name) {
                return Some(l);
            }
        }
        None
    }

    fn lookup_mut(&mut self, name: &str) -> Option<&mut Local> {
        for s in self.scopes.iter_mut().rev() {
            if let Some(l) = s.get_mut(name) {
                return Some(l);
            }
        }
        None
    }

    fn push_scope(&mut self) {
        self.scopes.push(HashMap::new());
    }

    fn pop_scope(&mut self) {
        self.scopes.pop();
    }
}

impl LowerCtx {
    // enum value object size: 8 (tag) + 8 * max variant field count, min 2 fields
    fn enum_size(&self, eid: u32) -> i64 {
        let maxf = self.enums[eid as usize]
            .variants
            .iter()
            .map(|(_, f)| f.len())
            .max()
            .unwrap_or(0)
            .max(2);
        8 + 8 * maxf as i64
    }

    fn lower_fn(&mut self, f: &crate::ast::FnDecl) -> Result<Function, LowerError> {
        let sig = self.sigs[&f.name].clone();
        let mut ctx = FnCtx {
            name: f.name.clone(),
            ret: sig.1,
            fn_ir: Function {
                name: f.name.clone(),
                ret: sig.1,
                params: vec![],
                blocks: vec![],
                vreg_ty: HashMap::new(),
                str_pool: vec![],
                n_vregs: 0,
            },
            cur_block: 0,
            scopes: vec![HashMap::new()],
            loops: vec![],
            array_elems: HashMap::new(),
        };
        ctx.new_block();
        ctx.set_cur(0);

        for p in &f.params {
            let r = ctx.new_vreg(p.ty);
            ctx.fn_ir.params.push((p.name.clone(), p.ty, r));
            ctx.scopes[0].insert(
                p.name.clone(),
                Local { reg: r, ty: p.ty, mutable: false, cap: None },
            );
        }

        ctx.push_scope();
        for s in &f.body {
            self.lower_stmt(&mut ctx, s)?;
        }
        ctx.pop_scope();

        let needs_ret = !matches!(sig.1, Ty::Void);
        let last = ctx.cur_block;
        let ends_with_ret = ctx.fn_ir.blocks[last as usize]
            .insts
            .last()
            .map(|i| matches!(i, Inst::Ret { .. }))
            .unwrap_or(false);
        if !ends_with_ret {
            if needs_ret {
                return Err(LowerError {
                    msg: format!("function '{}' does not return a value on all paths", f.name),
                    line: f.span.line,
                });
            }
            ctx.emit(Inst::Ret { val: None, ty: Ty::Void });
        }
        Ok(ctx.fn_ir)
    }

    fn lower_stmt(&mut self, ctx: &mut FnCtx, s: &Stmt) -> Result<(), LowerError> {
        match s {
            Stmt::Let { name, ty, init, mutable, span } => {
                let (r, ety) = self.lower_expr(ctx, init)?;
                let (r, ety) = self.coerce(ctx, r, ety, *ty, span.line)?;
                // always bind to a fresh vreg so reassignment of the source never
                // corrupts this variable (no aliasing)
                let fresh = ctx.new_vreg(ety);
                ctx.emit(Inst::Move { dst: fresh, src: r });
                // propagate array element type through the copy
                if let Some(&et) = ctx.array_elems.get(&r) {
                    ctx.array_elems.insert(fresh, et);
                }
                let sc = ctx.scopes.last_mut().unwrap();
                sc.insert(
                    name.clone(),
                    Local { reg: fresh, ty: ety, mutable: *mutable, cap: None },
                );
                Ok(())
            }
            Stmt::Assign { name, expr, span } => {
                let local = ctx
                    .lookup(name)
                    .cloned()
                    .ok_or_else(|| LowerError {
                        msg: format!("undefined variable '{}'", name),
                        line: span.line,
                    })?;
                if !local.mutable {
                    return Err(LowerError {
                        msg: format!("cannot assign to immutable variable '{}'", name),
                        line: span.line,
                    });
                }
                let (r, ety) = self.lower_expr(ctx, expr)?;
                let (r, _) = self.coerce(ctx, r, ety, Some(local.ty), span.line)?;
                self.store_local(ctx, &local, r);
                Ok(())
            }
            Stmt::Set { base, index, value, span } => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                if !bty.is_ptr() {
                    return Err(LowerError {
                        msg: format!("indexed value is not an array (got {})", bty.name()),
                        line: span.line,
                    });
                }
                let (ir_, ity) = self.lower_expr(ctx, index)?;
                if ity != Ty::Int {
                    return Err(LowerError {
                        msg: "array index must be int".to_string(),
                        line: span.line,
                    });
                }
                let elem_ty = match bty {
                    Ty::PtrStruct(id) => Ty::Struct(id),
                    Ty::PtrF => Ty::Float,
                    _ => ctx.array_elems.get(&br).copied().unwrap_or(Ty::Int),
                };
                let (vr, vty) = self.lower_expr(ctx, value)?;
                let (vr, _) = self.coerce(ctx, vr, vty, Some(elem_ty), span.line)?;
                ctx.emit(Inst::ArrSet { base: br, idx: ir_, val: vr });
                Ok(())
            }
            Stmt::FieldSet { base, field, value, span } => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                let sid = match bty {
                    Ty::Struct(id) => id,
                    Ty::PtrStruct(id) => id,
                    _ => return Err(LowerError {
                        msg: format!("field access on non-struct (got {})", bty.name()),
                        line: span.line,
                    }),
                };
                let (fidx, fty) = self.struct_field(sid, field).ok_or_else(|| LowerError {
                    msg: format!("struct has no field '{}'", field),
                    line: span.line,
                })?;
                let (vr, vty) = self.lower_expr(ctx, value)?;
                let (vr, _) = self.coerce(ctx, vr, vty, Some(fty), span.line)?;
                let off = fidx as i64 * 8;
                ctx.emit(Inst::FieldSet { base: br, off, val: vr });
                Ok(())
            }
            Stmt::Expr(e) => {
                self.lower_expr(ctx, e)?;
                Ok(())
            }
            Stmt::If { cond, then_body, else_body, span } => {
                let (cr, cty) = self.lower_expr(ctx, cond)?;
                if cty != Ty::Bool {
                    return Err(LowerError {
                        msg: format!("'if' condition must be bool, got {}", cty.name()),
                        line: span.line,
                    });
                }
                let l_else = ctx.new_block();
                let l_end = ctx.new_block();
                ctx.emit(Inst::BrZero { cond: cr, target: l_else });
                self.lower_body(ctx, then_body)?;
                if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                    ctx.emit(Inst::Jump { target: l_end });
                }
                ctx.set_cur(l_else);
                if let Some(eb) = else_body {
                    self.lower_body(ctx, eb)?;
                }
                if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                    ctx.emit(Inst::Jump { target: l_end });
                }
                ctx.set_cur(l_end);
                Ok(())
            }
            Stmt::Match { expr, arms, span } => {
                let (er, ety) = self.lower_expr(ctx, expr)?;
                let eid = match ety {
                    Ty::Enum(id) => id,
                    _ => {
                        return Err(LowerError {
                            msg: format!(
                                "'match' subject must be an enum value, got {}",
                                ety.name()
                            ),
                            line: span.line,
                        })
                    }
                };
                let variants = self.enums[eid as usize].variants.clone();
                let tag = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::FieldGet { dst: tag, base: er, off: 0 });
                let l_end = ctx.new_block();
                for arm in arms.iter() {
                    if arm.variant != "_" {
                        let (want_eid, vidx) = match self.variant_ids.get(&arm.variant) {
                            Some(x) => *x,
                            None => {
                                return Err(LowerError {
                                    msg: format!("unknown variant '{}' in match", arm.variant),
                                    line: span.line,
                                })
                            }
                        };
                        if want_eid != eid {
                            return Err(LowerError {
                                msg: format!(
                                    "variant '{}' belongs to a different enum",
                                    arm.variant
                                ),
                                line: span.line,
                            });
                        }
                        let l_next = ctx.new_block();
                        let ci = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst {
                            dst: ci,
                            ty: Ty::Int,
                            val: ConstVal::Int(vidx as i64),
                        });
                        let cmp = ctx.new_vreg(Ty::Bool);
                        ctx.emit(Inst::Cmp {
                            op: crate::ir::CmpOp::Eq,
                            dst: cmp,
                            a: tag,
                            b: ci,
                        });
                        ctx.emit(Inst::BrZero { cond: cmp, target: l_next });
                        // bind payload fields
                        let fty = variants[vidx as usize].1.clone();
                        if arm.bindings.len() != fty.len() {
                            return Err(LowerError {
                                msg: format!(
                                    "variant '{}' has {} field(s), arm binds {}",
                                    arm.variant,
                                    fty.len(),
                                    arm.bindings.len()
                                ),
                                line: span.line,
                            });
                        }
                        ctx.push_scope();
                        for (bi, bname) in arm.bindings.iter().enumerate() {
                            let fv = ctx.new_vreg(fty[bi]);
                            ctx.emit(Inst::FieldGet {
                                dst: fv,
                                base: er,
                                off: 8 + (bi as i64) * 8,
                            });
                            ctx.scopes.last_mut().unwrap().insert(
                                bname.clone(),
                                Local {
                                    reg: fv,
                                    ty: fty[bi],
                                    mutable: false,
                                    cap: None,
                                },
                            );
                        }
                        self.lower_body(ctx, &arm.body)?;
                        ctx.pop_scope();
                        if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                            ctx.emit(Inst::Jump { target: l_end });
                        }
                        ctx.set_cur(l_next);
                    } else {
                        // wildcard arm
                        if !arm.bindings.is_empty() {
                            return Err(LowerError {
                                msg: "wildcard '_' arm cannot bind values".to_string(),
                                line: span.line,
                            });
                        }
                        self.lower_body(ctx, &arm.body)?;
                        if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                            ctx.emit(Inst::Jump { target: l_end });
                        }
                    }
                }
                // non-exhaustive match (no wildcard): tags that matched nothing
                // fall through the final l_next into l_end; make it explicit
                if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                    ctx.emit(Inst::Jump { target: l_end });
                }
                ctx.set_cur(l_end);
                Ok(())
            }
            Stmt::While { cond, body, span } => {
                let l_cond = ctx.new_block();
                let l_body = ctx.new_block();
                let l_end = ctx.new_block();
                ctx.emit(Inst::Jump { target: l_cond });
                ctx.set_cur(l_cond);
                let (cr, cty) = self.lower_expr(ctx, cond)?;
                if cty != Ty::Bool {
                    return Err(LowerError {
                        msg: format!("'while' condition must be bool, got {}", cty.name()),
                        line: span.line,
                    });
                }
                ctx.emit(Inst::BrZero { cond: cr, target: l_end });
                // the condition may have created intermediate blocks (e.g. &&/||);
                // explicitly jump to the body from wherever the cond tail is
                ctx.emit(Inst::Jump { target: l_body });
                ctx.set_cur(l_body);
                ctx.loops.push((l_end, l_cond));
                self.lower_body(ctx, body)?;
                ctx.loops.pop();
                if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                    ctx.emit(Inst::Jump { target: l_cond });
                }
                ctx.set_cur(l_end);
                Ok(())
            }
            Stmt::For { init, cond, step, body, span } => {
                let l_cond = ctx.new_block();
                let l_body = ctx.new_block();
                let l_step = ctx.new_block();
                let l_end = ctx.new_block();
                if let Some(i) = init {
                    self.lower_stmt(ctx, i)?;
                }
                ctx.emit(Inst::Jump { target: l_cond });
                ctx.set_cur(l_cond);
                if let Some(c) = cond {
                    let (cr, cty) = self.lower_expr(ctx, c)?;
                    if cty != Ty::Bool {
                        return Err(LowerError {
                            msg: format!("'for' condition must be bool, got {}", cty.name()),
                            line: span.line,
                        });
                    }
                    ctx.emit(Inst::BrZero { cond: cr, target: l_end });
                }
                ctx.emit(Inst::Jump { target: l_body });
                ctx.set_cur(l_body);
                ctx.loops.push((l_end, l_step));
                self.lower_body(ctx, body)?;
                ctx.loops.pop();
                if !block_terminates(&ctx.fn_ir.blocks[ctx.cur_block as usize]) {
                    ctx.emit(Inst::Jump { target: l_step });
                }
                ctx.set_cur(l_step);
                if let Some(st) = step {
                    self.lower_expr(ctx, st)?;
                }
                ctx.emit(Inst::Jump { target: l_cond });
                ctx.set_cur(l_end);
                Ok(())
            }
            Stmt::Return(val, span) => {
                match val {
                    None => {
                        if ctx.ret != Ty::Void {
                            return Err(LowerError {
                                msg: format!(
                                    "function returns '{}' but 'return;' has no value",
                                    ctx.ret.name()
                                ),
                                line: span.line,
                            });
                        }
                        ctx.emit(Inst::Ret { val: None, ty: Ty::Void });
                    }
                    Some(e) => {
                        if ctx.ret == Ty::Void {
                            return Err(LowerError {
                                msg: "void function cannot return a value".to_string(),
                                line: span.line,
                            });
                        }
                        let (r, ety) = self.lower_expr(ctx, e)?;
                        let (r, _) = self.coerce(ctx, r, ety, Some(ctx.ret), span.line)?;
                        ctx.emit(Inst::Ret { val: Some(r), ty: ctx.ret });
                    }
                }
                Ok(())
            }
            Stmt::Break(span) => {
                let t = ctx.loops.last().map(|l| l.0).ok_or_else(|| LowerError {
                    msg: "'break' outside of loop".to_string(),
                    line: span.line,
                })?;
                ctx.emit(Inst::Jump { target: t });
                Ok(())
            }
            Stmt::Continue(span) => {
                let t = ctx.loops.last().map(|l| l.1).ok_or_else(|| LowerError {
                    msg: "'continue' outside of loop".to_string(),
                    line: span.line,
                })?;
                ctx.emit(Inst::Jump { target: t });
                Ok(())
            }
            Stmt::Block(body, _) => {
                ctx.push_scope();
                for s in body {
                    self.lower_stmt(ctx, s)?;
                }
                ctx.pop_scope();
                Ok(())
            }
        }
    }

    fn lower_body(&mut self, ctx: &mut FnCtx, body: &[Stmt]) -> Result<(), LowerError> {
        ctx.push_scope();
        for s in body {
            self.lower_stmt(ctx, s)?;
        }
        ctx.pop_scope();
        Ok(())
    }

    fn lower_expr(
        &mut self,
        ctx: &mut FnCtx,
        e: &Expr,
    ) -> Result<(VReg, Ty), LowerError> {
        match e {
            Expr::Int(v, _) => {
                let r = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: r, ty: Ty::Int, val: ConstVal::Int(*v) });
                Ok((r, Ty::Int))
            }
            Expr::Float(v, _) => {
                let r = ctx.new_vreg(Ty::Float);
                ctx.emit(Inst::LoadConst {
                    dst: r,
                    ty: Ty::Float,
                    val: ConstVal::Float(v.to_bits()),
                });
                Ok((r, Ty::Float))
            }
            Expr::Bool(v, _) => {
                let r = ctx.new_vreg(Ty::Bool);
                ctx.emit(Inst::LoadConst {
                    dst: r,
                    ty: Ty::Bool,
                    val: ConstVal::Bool(*v),
                });
                Ok((r, Ty::Bool))
            }
            Expr::Null(_) => {
                let r = ctx.new_vreg(Ty::Ptr);
                ctx.emit(Inst::LoadConst { dst: r, ty: Ty::Ptr, val: ConstVal::Int(0) });
                Ok((r, Ty::Ptr))
            }
            Expr::Str(s, _) => {
                let r = ctx.new_vreg(Ty::Str);
                if !ctx.fn_ir.str_pool.iter().any(|x| x == s) {
                    ctx.fn_ir.str_pool.push(s.clone());
                }
                ctx.emit(Inst::LoadConst { dst: r, ty: Ty::Str, val: ConstVal::Str(s.clone()) });
                Ok((r, Ty::Str))
            }
            Expr::Var(name, span) => {
                // zero-field variant constructor: Point
                if let Some(&(eid, vidx)) = self.variant_ids.get(name) {
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: nbytes,
                        ty: Ty::Int,
                        val: ConstVal::Int(self.enum_size(eid)),
                    });
                    let base = ctx.new_vreg(Ty::Enum(eid));
                    ctx.emit(Inst::Alloc { dst: base, nbytes });
                    let tag = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: tag,
                        ty: Ty::Int,
                        val: ConstVal::Int(vidx as i64),
                    });
                    ctx.emit(Inst::FieldSet { base, off: 0, val: tag });
                    return Ok((base, Ty::Enum(eid)));
                }
                let l = ctx.lookup(name).cloned().ok_or_else(|| LowerError {
                    msg: format!("undefined variable '{}'", name),
                    line: span.line,
                })?;
                let r = self.load_local(ctx, &l);
                Ok((r, l.ty))
            }
            Expr::Un(op, inner, span) => {
                let (r, ty) = self.lower_expr(ctx, inner)?;
                match op {
                    UnOp::Neg => {
                        if ty == Ty::Float {
                            let z = ctx.new_vreg(Ty::Float);
                            ctx.emit(Inst::LoadConst { dst: z, ty: Ty::Float, val: ConstVal::Float(0.0f64.to_bits()) });
                            let d = ctx.new_vreg(Ty::Float);
                            ctx.emit(Inst::FBin { op: BinOp::Sub, dst: d, a: z, b: r });
                            Ok((d, Ty::Float))
                        } else if ty == Ty::Int {
                            // constant-fold: -(const) 
                            if let Some(cv) = self.const_int(ctx, r) {
                                let d = ctx.new_vreg(Ty::Int);
                                ctx.emit(Inst::LoadConst { dst: d, ty: Ty::Int, val: ConstVal::Int(cv.wrapping_neg()) });
                                return Ok((d, Ty::Int));
                            }
                            let z = ctx.new_vreg(Ty::Int);
                            ctx.emit(Inst::LoadConst { dst: z, ty: Ty::Int, val: ConstVal::Int(0) });
                            let d = ctx.new_vreg(Ty::Int);
                            ctx.emit(Inst::Bin { op: BinOp::Sub, dst: d, a: z, b: r });
                            Ok((d, Ty::Int))
                        } else {
                            Err(LowerError {
                                msg: format!("unary '-' applied to {}", ty.name()),
                                line: span.line,
                            })
                        }
                    }
                    UnOp::Not => {
                        if ty != Ty::Bool {
                            return Err(LowerError {
                                msg: format!("'!' requires bool, got {}", ty.name()),
                                line: span.line,
                            });
                        }
                        let d = ctx.new_vreg(Ty::Bool);
                        ctx.emit(Inst::Un { op: UnOp::Not, dst: d, src: r });
                        Ok((d, Ty::Bool))
                    }
                    UnOp::BitNot => {
                        if ty != Ty::Int {
                            return Err(LowerError {
                                msg: format!("'~' requires int, got {}", ty.name()),
                                line: span.line,
                            });
                        }
                        let d = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Un { op: UnOp::BitNot, dst: d, src: r });
                        Ok((d, Ty::Int))
                    }
                }
            }
            Expr::Bin(op, a, b, span) => self.lower_bin(ctx, *op, a, b, span),
            Expr::Call(name, targs, args, span) => {
                // generic function call: name<T,...>(args)
                if !targs.is_empty() || self.templates.contains_key(name) {
                    // lower args first to get their types for inference
                    let mut arg_vs = Vec::new();
                    let mut arg_tys = Vec::new();
                    for a in args.iter() {
                        let (r, ty) = self.lower_expr(ctx, a)?;
                        arg_vs.push(r);
                        arg_tys.push(ty);
                    }
                    let (inst_name, sig) = self.instantiate_generic(name, targs, &arg_tys, *span)?;
                    if sig.0.len() != arg_vs.len() {
                        return Err(LowerError {
                            msg: format!(
                                "generic '{}' expects {} argument(s), got {}",
                                name,
                                sig.0.len(),
                                arg_vs.len()
                            ),
                            line: span.line,
                        });
                    }
                    let mut argv = Vec::new();
                    for (i, want) in sig.0.iter().enumerate() {
                        let (r, _) = self.coerce(ctx, arg_vs[i], arg_tys[i], Some(*want), span.line)?;
                        argv.push(r);
                    }
                    let ret = sig.1;
                    if matches!(ret, Ty::Void) {
                        ctx.emit(Inst::Call { dst: None, name: inst_name, args: argv });
                        let d = ctx.new_vreg(Ty::Void);
                        return Ok((d, Ty::Void));
                    } else {
                        let d = ctx.new_vreg(ret);
                        ctx.emit(Inst::Call { dst: Some(d), name: inst_name, args: argv });
                        return Ok((d, ret));
                    }
                }
                // closure call: name resolves to a closure-typed local
                if let Some(local) = ctx.lookup(name).cloned() {
                    if let Ty::Closure(sid) = local.ty {
                        let sig = self.closure_sigs.get(sid as usize).cloned().ok_or_else(|| {
                            LowerError {
                                msg: format!("unknown closure type id {}", sid),
                                line: span.line,
                            }
                        })?;
                        if sig.0.len() != args.len() {
                            return Err(LowerError {
                                msg: format!(
                                    "closure '{}' expects {} argument(s), got {}",
                                    name,
                                    sig.0.len(),
                                    args.len()
                                ),
                                line: span.line,
                            });
                        }
                        let mut argv = Vec::new();
                        for (a, want) in args.iter().zip(sig.0.iter()) {
                            let (r, ety) = self.lower_expr(ctx, a)?;
                            let (r, _) = self.coerce(ctx, r, ety, Some(*want), span.line)?;
                            argv.push(r);
                        }
                        let c = self.load_local(ctx, &local);
                        let ret = sig.1;
                        if matches!(ret, Ty::Void) {
                            ctx.emit(Inst::ClosureCall { dst: None, clos: c, args: argv, ret });
                            let d = ctx.new_vreg(Ty::Void);
                            return Ok((d, Ty::Void));
                        } else {
                            let d = ctx.new_vreg(ret);
                            ctx.emit(Inst::ClosureCall { dst: Some(d), clos: c, args: argv, ret });
                            return Ok((d, ret));
                        }
                    }
                }
                // enum variant constructor: Variant(args)
                if let Some(&(eid, vidx)) = self.variant_ids.get(name) {
                    let fty = self.enums[eid as usize].variants[vidx as usize].1.clone();
                    if fty.len() != args.len() {
                        return Err(LowerError {
                            msg: format!(
                                "variant '{}' expects {} field(s), got {}",
                                name,
                                fty.len(),
                                args.len()
                            ),
                            line: span.line,
                        });
                    }
                    // enum value = heap object {tag, f0, f1, ...}, size per enum
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: nbytes,
                        ty: Ty::Int,
                        val: ConstVal::Int(self.enum_size(eid)),
                    });
                    let base = ctx.new_vreg(Ty::Enum(eid));
                    ctx.emit(Inst::Alloc { dst: base, nbytes });
                    let tag = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: tag,
                        ty: Ty::Int,
                        val: ConstVal::Int(vidx as i64),
                    });
                    ctx.emit(Inst::FieldSet { base, off: 0, val: tag });
                    for (i, (a, want)) in args.iter().zip(fty.iter()).enumerate() {
                        let (ar, aty) = self.lower_expr(ctx, a)?;
                        let (ar, _) = self.coerce(ctx, ar, aty, Some(*want), span.line)?;
                        let off = 8 + (i as i64) * 8;
                        ctx.emit(Inst::FieldSet { base, off, val: ar });
                    }
                    return Ok((base, Ty::Enum(eid)));
                }
                // struct constructor: Name(args)
                if let Some(&sid) = self.struct_ids.get(name) {
                    let fields = self.structs[sid as usize].fields.clone();
                    if fields.len() != args.len() {
                        return Err(LowerError {
                            msg: format!(
                                "struct '{}' expects {} field(s), got {}",
                                name,
                                fields.len(),
                                args.len()
                            ),
                            line: span.line,
                        });
                    }
                    // malloc(size)
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: nbytes,
                        ty: Ty::Int,
                        val: ConstVal::Int((fields.len() * 8) as i64),
                    });
                    let base = ctx.new_vreg(Ty::PtrStruct(sid));
                    ctx.emit(Inst::Alloc { dst: base, nbytes });
                    for (i, (a, (_fname, fty))) in args.iter().zip(fields.iter()).enumerate() {
                        let (ar, aty) = self.lower_expr(ctx, a)?;
                        let (ar, _) = self.coerce(ctx, ar, aty, Some(*fty), span.line)?;
                        let off = (i as i64) * 8;
                        ctx.emit(Inst::FieldSet { base, off, val: ar });
                    }
                    return Ok((base, Ty::PtrStruct(sid)));
                }
                if name == "print" {
                    if args.len() != 1 {
                        return Err(LowerError {
                            msg: "print takes exactly one argument".to_string(),
                            line: span.line,
                        });
                    }
                    let (r, ty) = self.lower_expr(ctx, &args[0])?;
                    if matches!(ty, Ty::Void) {
                        return Err(LowerError {
                            msg: "cannot print void".to_string(),
                            line: span.line,
                        });
                    }
                    ctx.emit(Inst::Print { arg: r, ty });
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                // string builtins
                if name == "len" {
                    if args.len() != 1 {
                        return Err(LowerError {
                            msg: "len takes exactly one argument".to_string(),
                            line: span.line,
                        });
                    }
                    let (s, ty) = self.lower_expr(ctx, &args[0])?;
                    if ty != Ty::Str {
                        return Err(LowerError {
                            msg: "len requires a str".to_string(),
                            line: span.line,
                        });
                    }
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::StrLen { dst: d, s });
                    return Ok((d, Ty::Int));
                }
                if name == "code" {
                    if args.len() != 2 {
                        return Err(LowerError {
                            msg: "code takes exactly two arguments".to_string(),
                            line: span.line,
                        });
                    }
                    let (s, ty) = self.lower_expr(ctx, &args[0])?;
                    if ty != Ty::Str {
                        return Err(LowerError {
                            msg: "code requires a str".to_string(),
                            line: span.line,
                        });
                    }
                    let (i, ity) = self.lower_expr(ctx, &args[1])?;
                    if ity != Ty::Int {
                        return Err(LowerError {
                            msg: "code index must be int".to_string(),
                            line: span.line,
                        });
                    }
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::StrCode { dst: d, s, idx: i });
                    return Ok((d, Ty::Int));
                }
                if name == "slice" {
                    if args.len() != 3 {
                        return Err(LowerError {
                            msg: "slice takes exactly three arguments".to_string(),
                            line: span.line,
                        });
                    }
                    let (s, ty) = self.lower_expr(ctx, &args[0])?;
                    if ty != Ty::Str {
                        return Err(LowerError {
                            msg: "slice requires a str".to_string(),
                            line: span.line,
                        });
                    }
                    let (a, aty) = self.lower_expr(ctx, &args[1])?;
                    let (b, bty) = self.lower_expr(ctx, &args[2])?;
                    if aty != Ty::Int || bty != Ty::Int {
                        return Err(LowerError {
                            msg: "slice bounds must be int".to_string(),
                            line: span.line,
                        });
                    }
                    let d = ctx.new_vreg(Ty::Str);
                    ctx.emit(Inst::StrSlice { dst: d, s, a, b });
                    return Ok((d, Ty::Str));
                }
                if name == "cat" {
                    if args.len() != 2 {
                        return Err(LowerError {
                            msg: "cat takes exactly two arguments".to_string(),
                            line: span.line,
                        });
                    }
                    let (a, aty) = self.lower_expr(ctx, &args[0])?;
                    let (b, bty) = self.lower_expr(ctx, &args[1])?;
                    if aty != Ty::Str || bty != Ty::Str {
                        return Err(LowerError {
                            msg: "cat requires two str arguments".to_string(),
                            line: span.line,
                        });
                    }
                    let d = ctx.new_vreg(Ty::Str);
                    ctx.emit(Inst::StrCat { dst: d, a, b });
                    return Ok((d, Ty::Str));
                }
                if name == "itoa" {
                    if args.len() != 1 {
                        return Err(LowerError {
                            msg: "itoa takes exactly one argument".to_string(),
                            line: span.line,
                        });
                    }
                    let (v, vty) = self.lower_expr(ctx, &args[0])?;
                    if vty != Ty::Int {
                        return Err(LowerError {
                            msg: "itoa requires an int".to_string(),
                            line: span.line,
                        });
                    }
                    let d = ctx.new_vreg(Ty::Str);
                    ctx.emit(Inst::ItoA { dst: d, v });
                    return Ok((d, Ty::Str));
                }
                let sig = self.sigs.get(name).cloned().ok_or_else(|| LowerError {
                    msg: format!("call to undefined function '{}'", name),
                    line: span.line,
                })?;
                if sig.0.len() != args.len() {
                    return Err(LowerError {
                        msg: format!(
                            "function '{}' expects {} argument(s), got {}",
                            name,
                            sig.0.len(),
                            args.len()
                        ),
                        line: span.line,
                    });
                }
                let mut argv = Vec::new();
                for (a, want) in args.iter().zip(sig.0.iter()) {
                    let (r, ety) = self.lower_expr(ctx, a)?;
                    let (r, _) = self.coerce(ctx, r, ety, Some(*want), span.line)?;
                    argv.push(r);
                }
                let ret = sig.1;
                if matches!(ret, Ty::Void) {
                    ctx.emit(Inst::Call { dst: None, name: name.clone(), args: argv });
                    let d = ctx.new_vreg(Ty::Void);
                    Ok((d, Ty::Void))
                } else {
                    let d = ctx.new_vreg(ret);
                    ctx.emit(Inst::Call { dst: Some(d), name: name.clone(), args: argv });
                    Ok((d, ret))
                }
            }
            Expr::Cast(ty, inner, span) => {
                let (r, ety) = self.lower_expr(ctx, inner)?;
                if *ty == ety {
                    return Ok((r, ety));
                }
                match (*ty, ety) {
                    (Ty::Float, Ty::Int) => {
                        let d = ctx.new_vreg(Ty::Float);
                        ctx.emit(Inst::I2F { dst: d, src: r });
                        Ok((d, Ty::Float))
                    }
                    (Ty::Int, Ty::Float) => {
                        let d = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::F2I { dst: d, src: r });
                        Ok((d, Ty::Int))
                    }
                    _ => Err(LowerError {
                        msg: format!("cannot cast {} to {}", ety.name(), ty.name()),
                        line: span.line,
                    }),
                }
            }
            Expr::Assign(name, rhs, span) => {
                let local = ctx
                    .lookup(name)
                    .cloned()
                    .ok_or_else(|| LowerError {
                        msg: format!("undefined variable '{}'", name),
                        line: span.line,
                    })?;
                if !local.mutable {
                    return Err(LowerError {
                        msg: format!("cannot assign to immutable variable '{}'", name),
                        line: span.line,
                    });
                }
                let (r, ety) = self.lower_expr(ctx, rhs)?;
                let (r, _) = self.coerce(ctx, r, ety, Some(local.ty), span.line)?;
                if r != local.reg {
                    ctx.emit(Inst::Move { dst: local.reg, src: r });
                }
                Ok((local.reg, local.ty))
            }
            Expr::Arr(elems, span) => {
                // heap-allocated array: malloc(n*8), store each element.
                // Element type = common type of all elements (int/float/bool/str/ptr/struct).
                if elems.is_empty() {
                    return Err(LowerError {
                        msg: "empty arrays not supported".to_string(),
                        line: span.line,
                    });
                }
                // determine element type from first element
                let (_, ety0) = self.lower_expr(ctx, &elems[0])?;
                let mut elem_ty = ety0;
                for e in elems.iter().skip(1) {
                    let (_, ety) = self.lower_expr(ctx, e)?;
                    let (_, _, t) = self.coerce_pair_ty(ety0, ety).ok_or_else(|| LowerError {
                        msg: format!("array element type mismatch: {} and {}", ety0.name(), ety.name()),
                        line: span.line,
                    })?;
                    elem_ty = t;
                }
                // only allow homogeneous element types (int/float/bool/str/ptr/struct)
                if matches!(elem_ty, Ty::Void) {
                    return Err(LowerError {
                        msg: "cannot build array of void".to_string(),
                        line: span.line,
                    });
                }
                let n = elems.len() as i64;
                let nreg = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: nreg, ty: Ty::Int, val: ConstVal::Int(n * 8) });
                let nbytes = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::Move { dst: nbytes, src: nreg });
                let base_ty = match elem_ty {
                    Ty::Struct(id) => Ty::PtrStruct(id),
                    Ty::Float => Ty::PtrF,
                    _ => Ty::Ptr,
                };
                let base = ctx.new_vreg(base_ty);
                ctx.emit(Inst::Alloc { dst: base, nbytes });
                ctx.array_elems.insert(base, elem_ty);
                for (i, e) in elems.iter().enumerate() {
                    let (er, ety) = self.lower_expr(ctx, e)?;
                    let (er, _) = self.coerce(ctx, er, ety, Some(elem_ty), span.line)?;
                    let ireg = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: ireg, ty: Ty::Int, val: ConstVal::Int(i as i64) });
                    ctx.emit(Inst::ArrSet { base, idx: ireg, val: er });
                }
                Ok((base, base_ty))
            }
            Expr::NewArr(size, span) => {
                // new Arr(n): heap array of n ints (8 bytes each), element type int
                let (sreg, sty) = self.lower_expr(ctx, size)?;
                if sty != Ty::Int {
                    return Err(LowerError {
                        msg: "new Arr size must be int".to_string(),
                        line: span.line,
                    });
                }
                // nbytes = size * 8
                let nbytes = ctx.new_vreg(Ty::Int);
                let shift = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: shift, ty: Ty::Int, val: ConstVal::Int(3) });
                ctx.emit(Inst::Bin { op: BinOp::Shl, dst: nbytes, a: sreg, b: shift });
                let base = ctx.new_vreg(Ty::Ptr);
                ctx.emit(Inst::Alloc { dst: base, nbytes });
                ctx.array_elems.insert(base, Ty::Int);
                Ok((base, Ty::Ptr))
            }
            Expr::Index(base, idx, span) => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                if !bty.is_ptr() {
                    return Err(LowerError {
                        msg: format!("indexed value is not an array (got {})", bty.name()),
                        line: span.line,
                    });
                }
                let (ir_, ity) = self.lower_expr(ctx, idx)?;
                if ity != Ty::Int {
                    return Err(LowerError {
                        msg: "array index must be int".to_string(),
                        line: span.line,
                    });
                }
                // element type: from recorded array literal, or from ptr<Struct> type
                let elem_ty = match bty {
                    Ty::PtrStruct(id) => Ty::Struct(id),
                    Ty::PtrF => Ty::Float,
                    _ => ctx.array_elems.get(&br).copied().unwrap_or(Ty::Int),
                };
                let d = ctx.new_vreg(elem_ty);
                ctx.emit(Inst::ArrGet { dst: d, base: br, idx: ir_ });
                Ok((d, elem_ty))
            }
            Expr::CallExpr(base, args, span) => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                let sid = match bty {
                    Ty::Closure(id) => id,
                    _ => return Err(LowerError {
                        msg: format!("calling non-closure value (got {})", bty.name()),
                        line: span.line,
                    }),
                };
                let sig = self.closure_sigs.get(sid as usize).cloned().ok_or_else(|| LowerError {
                    msg: format!("unknown closure type id {}", sid),
                    line: span.line,
                })?;
                if sig.0.len() != args.len() {
                    return Err(LowerError {
                        msg: format!(
                            "closure expects {} argument(s), got {}",
                            sig.0.len(),
                            args.len()
                        ),
                        line: span.line,
                    });
                }
                let mut argv = Vec::new();
                for (a, want) in args.iter().zip(sig.0.iter()) {
                    let (r, ety) = self.lower_expr(ctx, a)?;
                    let (r, _) = self.coerce(ctx, r, ety, Some(*want), span.line)?;
                    argv.push(r);
                }
                let ret = sig.1;
                if matches!(ret, Ty::Void) {
                    ctx.emit(Inst::ClosureCall { dst: None, clos: br, args: argv, ret });
                    let d = ctx.new_vreg(Ty::Void);
                    Ok((d, Ty::Void))
                } else {
                    let d = ctx.new_vreg(ret);
                    ctx.emit(Inst::ClosureCall { dst: Some(d), clos: br, args: argv, ret });
                    Ok((d, ret))
                }
            }
            Expr::Field(base, field, span) => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                let sid = match bty {
                    Ty::Struct(id) => id,
                    Ty::PtrStruct(id) => id,
                    _ => return Err(LowerError {
                        msg: format!("field access on non-struct (got {})", bty.name()),
                        line: span.line,
                    }),
                };
                let (fidx, fty) = self.struct_field(sid, field).ok_or_else(|| LowerError {
                    msg: format!("struct has no field '{}'", field),
                    line: span.line,
                })?;
                let d = ctx.new_vreg(fty);
                let off = fidx as i64 * 8;
                ctx.emit(Inst::FieldGet { dst: d, base: br, off });
                Ok((d, fty))
            }
            Expr::Closure { params, ret, body, span } => {
                self.lower_closure(ctx, params, *ret, body, *span)
            }
        }
    }

    // Load a variable's current value (routing through its capture box if needed).
    fn load_local(&mut self, ctx: &mut FnCtx, l: &Local) -> VReg {
        match l.cap {
            Some(Cap::Box(b)) => {
                let d = ctx.new_vreg(l.ty);
                ctx.emit(Inst::BoxLoad { dst: d, bptr: b });
                d
            }
            Some(Cap::EnvSlot(e, slot)) => {
                let bp = ctx.new_vreg(Ty::Ptr);
                ctx.emit(Inst::FieldGet { dst: bp, base: e, off: (slot as i64) * 8 });
                let d = ctx.new_vreg(l.ty);
                ctx.emit(Inst::BoxLoad { dst: d, bptr: bp });
                d
            }
            None => l.reg,
        }
    }

    // Store a value into a variable (routing through its capture box if needed).
    fn store_local(&mut self, ctx: &mut FnCtx, l: &Local, val: VReg) {
        match l.cap {
            Some(Cap::Box(b)) => {
                ctx.emit(Inst::BoxStore { bptr: b, val });
            }
            Some(Cap::EnvSlot(e, slot)) => {
                let bp = ctx.new_vreg(Ty::Ptr);
                ctx.emit(Inst::FieldGet { dst: bp, base: e, off: (slot as i64) * 8 });
                ctx.emit(Inst::BoxStore { bptr: bp, val });
            }
            None => {
                if l.reg != val {
                    ctx.emit(Inst::Move { dst: l.reg, src: val });
                }
            }
        }
    }

    fn lower_closure(
        &mut self,
        ctx: &mut FnCtx,
        params: &[crate::ast::Param],
        ret: Ty,
        body: &[Stmt],
        span: crate::lexer::Span,
    ) -> Result<(VReg, Ty), LowerError> {
        // signature
        let ptypes: Vec<Ty> = params.iter().map(|p| p.ty).collect();
        let sig = (ptypes, ret);
        let sig_id = match self
            .closure_sigs
            .iter()
            .position(|s| *s == sig)
        {
            Some(i) => i as u32,
            None => {
                self.closure_sigs.push(sig);
                (self.closure_sigs.len() - 1) as u32
            }
        };

        // free variables
        let mut bound: std::collections::HashSet<String> = std::collections::HashSet::new();
        for p in params {
            bound.insert(p.name.clone());
        }
        let mut frees: Vec<String> = Vec::new();
        stmts_free_vars(body, &mut bound, &mut frees);

        // validate & box captures in the enclosing function
        let mut caps: Vec<(String, Ty, VReg, bool)> = Vec::new(); // (name, ty, boxvreg, mutable)
        for name in &frees {
            let local = ctx.lookup(name).cloned().ok_or_else(|| LowerError {
                msg: format!("undefined variable '{}' in closure", name),
                line: span.line,
            })?;
            let box_v = match local.cap {
                Some(Cap::Box(b)) => b,
                Some(Cap::EnvSlot(e, slot)) => {
                    let bp = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::FieldGet { dst: bp, base: e, off: (slot as i64) * 8 });
                    bp
                }
                None => {
                    // box the plain variable
                    let b = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::MkBox { dst: b, val: local.reg });
                    // redirect future accesses in this function through the box
                    if let Some(l) = ctx.lookup_mut(name) {
                        l.cap = Some(Cap::Box(b));
                    }
                    b
                }
            };
            caps.push((name.clone(), local.ty, box_v, local.mutable));
        }

        // env = malloc(8*ncaps); env[i] = box
        let ncaps = caps.len();
        let env = ctx.new_vreg(Ty::Ptr);
        let nreg = ctx.new_vreg(Ty::Int);
        ctx.emit(Inst::LoadConst { dst: nreg, ty: Ty::Int, val: ConstVal::Int((ncaps * 8) as i64) });
        ctx.emit(Inst::Alloc { dst: env, nbytes: nreg });
        for (i, (_n, _t, bv, _m)) in caps.iter().enumerate() {
            ctx.emit(Inst::FieldSet { base: env, off: (i as i64) * 8, val: *bv });
        }

        // create the closure IR function
        let fname = format!("{}__clos{}", ctx.name, self.closure_counter);
        self.closure_counter += 1;

        // env is hidden param 0
        let mut fctx = FnCtx {
            name: fname.clone(),
            ret,
            fn_ir: Function {
                name: fname.clone(),
                ret,
                params: vec![],
                blocks: vec![],
                vreg_ty: HashMap::new(),
                str_pool: vec![],
                n_vregs: 0,
            },
            cur_block: 0,
            scopes: vec![HashMap::new()],
            loops: vec![],
            array_elems: HashMap::new(),
        };
        fctx.new_block();
        fctx.set_cur(0);
        let envreg = fctx.new_vreg(Ty::Ptr);
        fctx.fn_ir.params.push(("__env".to_string(), Ty::Ptr, envreg));
        // real params
        for p in params {
            let r = fctx.new_vreg(p.ty);
            fctx.fn_ir.params.push((p.name.clone(), p.ty, r));
            fctx.scopes[0].insert(
                p.name.clone(),
                Local { reg: r, ty: p.ty, mutable: false, cap: None },
            );
        }
        // captured vars: access via env slots
        for (i, (name, ty, _bv, mutable)) in caps.iter().enumerate() {
            fctx.scopes[0].insert(
                name.clone(),
                Local {
                    reg: 0,
                    ty: *ty,
                    mutable: *mutable,
                    cap: Some(Cap::EnvSlot(envreg, i)),
                },
            );
        }

        // lower the body
        fctx.push_scope();
        for s in body {
            self.lower_stmt(&mut fctx, s)?;
        }
        fctx.pop_scope();

        // implicit return
        let needs_ret = !matches!(ret, Ty::Void);
        let last = fctx.cur_block;
        let ends_with_ret = fctx.fn_ir.blocks[last as usize]
            .insts
            .last()
            .map(|i| matches!(i, Inst::Ret { .. }))
            .unwrap_or(false);
        if !ends_with_ret {
            if needs_ret {
                return Err(LowerError {
                    msg: "closure does not return a value on all paths".to_string(),
                    line: span.line,
                });
            }
            fctx.emit(Inst::Ret { val: None, ty: Ty::Void });
        }
        self.pending_fns.push(fctx.fn_ir);

        // closure object
        let clos = ctx.new_vreg(Ty::Closure(sig_id));
        let cname = fname.clone();
        ctx.emit(Inst::MkClosure { dst: clos, fn_name: cname, env });        Ok((clos, Ty::Closure(sig_id)))
    }

    fn struct_field(&self, sid: u32, name: &str) -> Option<(usize, Ty)> {
        let sd = self.structs.get(sid as usize)?;
        for (i, (fname, fty)) in sd.fields.iter().enumerate() {
            if fname == name {
                return Some((i, *fty));
            }
        }
        None
    }

    fn subst_ty(&mut self, ty: Ty, subst: &HashMap<u32, Ty>) -> Ty {
        match ty {
            Ty::TypeParam(i) => subst.get(&i).copied().unwrap_or(ty),
            Ty::PtrT(i) => match subst.get(&i).copied().unwrap_or(Ty::Int) {
                Ty::Struct(id) => Ty::PtrStruct(id),
                Ty::Float => Ty::PtrF,
                _ => Ty::Ptr,
            },
            Ty::Closure(id) => {
                // substitute inside the closure signature
                let sig = self.closure_sigs.get(id as usize).cloned().unwrap_or((vec![], Ty::Void));
                let ps: Vec<Ty> = sig.0.iter().map(|t| self.subst_ty(*t, subst)).collect();
                let r = self.subst_ty(sig.1, subst);
                let nsig = (ps, r);
                match self.closure_sigs.iter().position(|s| *s == nsig) {
                    Some(i) => Ty::Closure(i as u32),
                    None => {
                        self.closure_sigs.push(nsig);
                        Ty::Closure((self.closure_sigs.len() - 1) as u32)
                    }
                }
            }
            other => other,
        }
    }

    fn infer_type_args(
        &self,
        tparams: &[String],
        params: &[crate::ast::Param],
        ret: Ty,
        arg_tys: &[Ty],
        line: u32,
    ) -> Result<HashMap<u32, Ty>, LowerError> {
        let mut subst: HashMap<u32, Ty> = HashMap::new();
        // bind type params from explicit positions in param types
        for (i, p) in params.iter().enumerate() {
            if i >= arg_tys.len() {
                break;
            }
            if let Ty::TypeParam(j) = p.ty {
                let want = arg_tys[i];
                if let Some(&prev) = subst.get(&j) {
                    if prev != want {
                        return Err(LowerError {
                            msg: format!(
                                "generic type argument mismatch: {} vs {}",
                                prev.name(),
                                want.name()
                            ),
                            line,
                        });
                    }
                } else {
                    subst.insert(j, want);
                }
            }
            // ptr<T> param: bind T from the argument's element type
            if let Ty::PtrT(j) = p.ty {
                let elem = match arg_tys[i] {
                    Ty::PtrF => Ty::Float,
                    Ty::PtrStruct(id) => Ty::Struct(id),
                    Ty::Ptr => Ty::Int,
                    other => other,
                };
                if let Some(&prev) = subst.get(&j) {
                    if prev != elem {
                        return Err(LowerError {
                            msg: format!(
                                "generic type argument mismatch: {} vs {}",
                                prev.name(),
                                elem.name()
                            ),
                            line,
                        });
                    }
                } else {
                    subst.insert(j, elem);
                }
            }
            // closure param fn(T..) -> T: unify signatures
            if let Ty::Closure(pid) = p.ty {
                if let Ty::Closure(aid) = arg_tys[i] {
                    let psig = self.closure_sigs.get(pid as usize).cloned().unwrap_or((vec![], Ty::Void));
                    let asig = self.closure_sigs.get(aid as usize).cloned().unwrap_or((vec![], Ty::Void));
                    if psig.0.len() == asig.0.len() {
                        for (pt, at) in psig.0.iter().zip(asig.0.iter()) {
                            if let Ty::TypeParam(j) = pt {
                                if let Some(&prev) = subst.get(&j) {
                                    if prev != *at {
                                        return Err(LowerError {
                                            msg: format!(
                                                "generic closure type mismatch: {} vs {}",
                                                prev.name(),
                                                at.name()
                                            ),
                                            line,
                                        });
                                    }
                                } else {
                                    subst.insert(*j, *at);
                                }
                            }
                        }
                        if let Ty::TypeParam(j) = psig.1 {
                            if let Some(&prev) = subst.get(&j) {
                                if prev != asig.1 {
                                    return Err(LowerError {
                                        msg: format!(
                                            "generic closure type mismatch: {} vs {}",
                                            prev.name(),
                                            asig.1.name()
                                        ),
                                        line,
                                    });
                                }
                            } else {
                                subst.insert(j, asig.1);
                            }
                        }
                    }
                }
            }
        }
        // all params must be bound
        for (_i, p) in params.iter().enumerate() {
            if let Ty::TypeParam(j) = p.ty {
                if !subst.contains_key(&j) {
                    return Err(LowerError {
                        msg: format!(
                            "cannot infer type argument for '{}' — specify it explicitly",
                            tparams.get(j as usize).map(|s| s.as_str()).unwrap_or("?")
                        ),
                        line,
                    });
                }
            }
        }
        // remaining unbound tparams (e.g. only in return type): default to int
        for j in 0..tparams.len() as u32 {
            subst.entry(j).or_insert(Ty::Int);
        }
        let _ = ret;
        Ok(subst)
    }

    fn instantiate_generic(
        &mut self,
        name: &str,
        targs: &[Ty],
        arg_tys: &[Ty],
        span: crate::lexer::Span,
    ) -> Result<(String, Sig), LowerError> {
        let (tparams, decl) = self.templates.get(name).cloned().ok_or_else(|| LowerError {
            msg: format!("'{}' is not a generic function", name),
            line: span.line,
        })?;

        let subst = if targs.is_empty() {
            self.infer_type_args(&tparams, &decl.params, decl.ret, arg_tys, span.line)?
        } else {
            if targs.len() != tparams.len() {
                return Err(LowerError {
                    msg: format!(
                        "generic '{}' expects {} type argument(s), got {}",
                        name,
                        tparams.len(),
                        targs.len()
                    ),
                    line: span.line,
                });
            }
            targs
                .iter()
                .enumerate()
                .map(|(i, t)| (i as u32, *t))
                .collect()
        };
        // resolved type args (in tparam order) — used as the memoization key
        let resolved: Vec<Ty> = (0..tparams.len() as u32)
            .map(|i| subst[&i])
            .collect();

        // find instance (memoized)
        let key = (name.to_string(), resolved);
        if let Some(inst) = self.instances.get(&key).cloned() {
            let sig = self.sigs[&inst].clone();
            return Ok((inst, sig));
        }

        // build concrete fn name and a substituted copy of the decl
        let inst_name = format!(
            "{}__m{}_{}",
            name,
            tparams
                .iter()
                .enumerate()
                .map(|(i, _)| {
                    let t = subst[&(i as u32)];
                    match t {
                        Ty::Int => "i".to_string(),
                        Ty::Float => "f".to_string(),
                        Ty::Bool => "b".to_string(),
                        Ty::Str => "s".to_string(),
                        Ty::Ptr => "p".to_string(),
                        Ty::Struct(id) => format!("S{}", id),
                        Ty::Closure(id) => format!("C{}", id),
                        Ty::PtrStruct(id) => format!("PS{}", id),
                        _ => format!("T{}", i),
                    }
                })
                .collect::<Vec<_>>()
                .join("_"),
            self.instance_counter
        );
        self.instance_counter += 1;
        let mut d2 = decl.clone();
        d2.name = inst_name.clone();
        d2.tparams = vec![];
        for p in d2.params.iter_mut() {
            p.ty = self.subst_ty(p.ty, &subst);
        }
        d2.ret = self.subst_ty(d2.ret, &subst);

        let sig = (d2.params.iter().map(|p| p.ty).collect(), d2.ret);
        self.sigs.insert(inst_name.clone(), sig.clone());
        let func = self.lower_fn(&d2)?;
        self.instances.insert(key, inst_name.clone());
        self.instanced_fns.push(func);
        Ok((inst_name, sig))
    }

    fn lower_bin(
        &mut self,
        ctx: &mut FnCtx,
        op: BinOp,
        a: &Expr,
        b: &Expr,
        span: &crate::lexer::Span,
    ) -> Result<(VReg, Ty), LowerError> {
        use BinOp::*;
        if matches!(op, And | Or) {
            let (ar, aty) = self.lower_expr(ctx, a)?;
            if aty != Ty::Bool {
                return Err(LowerError {
                    msg: format!("'&&'/'||' require bool operands, got {}", aty.name()),
                    line: span.line,
                });
            }
            let (br, bty) = self.lower_expr(ctx, b)?;
            if bty != Ty::Bool {
                return Err(LowerError {
                    msg: format!("'&&'/'||' require bool operands, got {}", bty.name()),
                    line: span.line,
                });
            }
            let l_short = ctx.new_block();
            let l_end = ctx.new_block();
            let dst = ctx.new_vreg(Ty::Bool);
            // fallthrough result: And -> 1, Or -> 0; short-circuit result: the opposite
            if op == And {
                ctx.emit(Inst::BrZero { cond: ar, target: l_short });
                ctx.emit(Inst::BrZero { cond: br, target: l_short });
            } else {
                ctx.emit(Inst::BrNotZero { cond: ar, target: l_short });
                ctx.emit(Inst::BrNotZero { cond: br, target: l_short });
            }
            let v = ctx.new_vreg(Ty::Bool);
            ctx.emit(Inst::LoadConst {
                dst: v,
                ty: Ty::Bool,
                val: ConstVal::Bool(op == And),
            });
            ctx.emit(Inst::Move { dst, src: v });
            ctx.emit(Inst::Jump { target: l_end });
            ctx.set_cur(l_short);
            let v2 = ctx.new_vreg(Ty::Bool);
            ctx.emit(Inst::LoadConst {
                dst: v2,
                ty: Ty::Bool,
                val: ConstVal::Bool(op == Or),
            });
            ctx.emit(Inst::Move { dst, src: v2 });
            ctx.set_cur(l_end);
            return Ok((dst, Ty::Bool));
        }

        if matches!(op, Eq | Ne | Lt | Le | Gt | Ge) {
            let (ar, aty) = self.lower_expr(ctx, a)?;
            let (br, bty) = self.lower_expr(ctx, b)?;
            // string equality by content
            if aty == Ty::Str && bty == Ty::Str {
                if !matches!(op, Eq | Ne) {
                    return Err(LowerError {
                        msg: "string comparison must be == or !=".to_string(),
                        line: span.line,
                    });
                }
                let dst = ctx.new_vreg(Ty::Bool);
                ctx.emit(Inst::StrEq { dst, a: ar, b: br });
                if op == Ne {
                    // invert
                    let d2 = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Un { op: UnOp::Not, dst: d2, src: dst });
                    return Ok((d2, Ty::Bool));
                }
                return Ok((dst, Ty::Bool));
            }
            // pointer comparisons (== / !=): ptr, ptr<struct>, struct are all pointers
            let a_ptr = matches!(aty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrT(_) | Ty::Struct(_));
            let b_ptr = matches!(bty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrT(_) | Ty::Struct(_));
            if a_ptr && b_ptr {
                if !matches!(op, Eq | Ne) {
                    return Err(LowerError {
                        msg: "pointer comparison must be == or !=".to_string(),
                        line: span.line,
                    });
                }
                let dst = ctx.new_vreg(Ty::Bool);
                let cop = if op == Eq { CmpOp::Eq } else { CmpOp::Ne };
                ctx.emit(Inst::Cmp { op: cop, dst, a: ar, b: br });
                return Ok((dst, Ty::Bool));
            }
            if !matches!(aty, Ty::Int | Ty::Float) || !matches!(bty, Ty::Int | Ty::Float) {
                return Err(LowerError {
                    msg: format!(
                        "comparison requires int/float operands, got {} and {}",
                        aty.name(),
                        bty.name()
                    ),
                    line: span.line,
                });
            }
            let (ar, br, _ty) = self.coerce_pair(ctx, ar, aty, br, bty, span.line)?;
            let dst = ctx.new_vreg(Ty::Bool);
            let cop = match op {
                Eq => CmpOp::Eq,
                Ne => CmpOp::Ne,
                Lt => CmpOp::Lt,
                Le => CmpOp::Le,
                Gt => CmpOp::Gt,
                Ge => CmpOp::Ge,
                _ => unreachable!(),
            };
            ctx.emit(Inst::Cmp { op: cop, dst, a: ar, b: br });
            return Ok((dst, Ty::Bool));
        }

        let (ar, aty) = self.lower_expr(ctx, a)?;
        let (br, bty) = self.lower_expr(ctx, b)?;
        let (ar, br, ty) = self.coerce_pair(ctx, ar, aty, br, bty, span.line)?;

        if ty == Ty::Int {
            // constant folding
            if let (Some(ca), Some(cb)) = (self.const_int(ctx, ar), self.const_int(ctx, br)) {
                let result = match op {
                    Add => ca.checked_add(cb),
                    Sub => ca.checked_sub(cb),
                    Mul => ca.checked_mul(cb),
                    Div => (cb != 0).then(|| ca.checked_div(cb)).flatten(),
                    Mod => (cb != 0).then(|| Some(ca % cb)).flatten(),
                    BitAnd => Some(ca & cb),
                    BitOr => Some(ca | cb),
                    BitXor => Some(ca ^ cb),
                    Shl => Some(ca.wrapping_shl(cb as u32)),
                    Shr => Some(ca.wrapping_shr(cb as u32)),
                    _ => None,
                };
                if let Some(v) = result {
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: d, ty: Ty::Int, val: ConstVal::Int(v) });
                    return Ok((d, Ty::Int));
                }
            }
            let d = ctx.new_vreg(Ty::Int);
            ctx.emit(Inst::Bin { op, dst: d, a: ar, b: br });
            Ok((d, Ty::Int))
        } else if ty == Ty::Float {
            if !matches!(op, Add | Sub | Mul | Div) {
                return Err(LowerError {
                    msg: "operator not supported for float".to_string(),
                    line: span.line,
                });
            }
            let d = ctx.new_vreg(Ty::Float);
            ctx.emit(Inst::FBin { op, dst: d, a: ar, b: br });
            Ok((d, Ty::Float))
        } else {
            Err(LowerError {
                msg: format!("operator not supported for {}", ty.name()),
                line: span.line,
            })
        }
    }

    fn const_int(&self, ctx: &FnCtx, r: VReg) -> Option<i64> {
        // look backwards in the current block for a constant def of r.
        // A swap (t = a; a = b; b = t) forms a Move cycle in the IR; follow
        // chains with a visited set so we terminate instead of recursing
        // forever (previously a stack overflow on valid programs).
        fn walk(ctx: &FnCtx, r: VReg, mut seen: std::collections::HashSet<VReg>) -> Option<i64> {
            if !seen.insert(r) {
                return None;
            }
            let b = &ctx.fn_ir.blocks[ctx.cur_block as usize];
            for inst in b.insts.iter().rev() {
                match inst {
                    Inst::LoadConst { dst, val: ConstVal::Int(v), .. } if *dst == r => {
                        return Some(*v)
                    }
                    Inst::Move { dst, src } if *dst == r => return walk(ctx, *src, seen),
                    _ => {}
                }
            }
            None
        }
        walk(ctx, r, std::collections::HashSet::new())
    }

    fn coerce(
        &mut self,
        ctx: &mut FnCtx,
        r: VReg,
        ety: Ty,
        want: Option<Ty>,
        line: u32,
    ) -> Result<(VReg, Ty), LowerError> {
        let want = match want {
            Some(w) => w,
            None => return Ok((r, ety)),
        };
        if want == ety {
            return Ok((r, ety));
        }
        match (want, ety) {
            (Ty::Float, Ty::Int) => {
                let d = ctx.new_vreg(Ty::Float);
                ctx.emit(Inst::I2F { dst: d, src: r });
                Ok((d, Ty::Float))
            }
            (Ty::Ptr, Ty::PtrStruct(_)) => Ok((r, Ty::Ptr)),
            (Ty::Ptr, Ty::PtrT(_)) => Ok((r, Ty::Ptr)),
            (Ty::Ptr, Ty::Struct(_)) => Ok((r, Ty::Ptr)),
            // null (plain ptr) fits any pointer-typed slot
            (Ty::PtrStruct(_), Ty::Ptr) => Ok((r, want)),
            (Ty::PtrT(_), Ty::Ptr) => Ok((r, want)),
            // structs are heap pointers: Struct(id) and PtrStruct(id) are interchangeable
            (Ty::Struct(a), Ty::PtrStruct(b)) if a == b => Ok((r, Ty::Struct(a))),
            (Ty::PtrStruct(b), Ty::Struct(a)) if a == b => Ok((r, Ty::PtrStruct(b))),
            (Ty::PtrStruct(a), Ty::PtrStruct(b)) if a == b => Ok((r, Ty::PtrStruct(a))),
            _ => Err(LowerError {
                msg: format!("type mismatch: expected {}, got {}", want.name(), ety.name()),
                line,
            }),
        }
    }

    // pure type unification: returns (ra, rb, ty) conceptually without emitting
    fn coerce_pair_ty(&self, aty: Ty, bty: Ty) -> Option<(Ty, Ty, Ty)> {
        if aty == bty {
            return Some((aty, bty, aty));
        }
        match (aty, bty) {
            (Ty::Int, Ty::Float) => Some((aty, bty, Ty::Float)),
            (Ty::Float, Ty::Int) => Some((aty, bty, Ty::Float)),
            (Ty::Int, Ty::Bool) => Some((aty, bty, Ty::Int)),
            (Ty::Bool, Ty::Int) => Some((aty, bty, Ty::Int)),
            _ => None,
        }
    }

    fn coerce_pair(
        &mut self,
        ctx: &mut FnCtx,
        ra: VReg,
        aty: Ty,
        rb: VReg,
        bty: Ty,
        line: u32,
    ) -> Result<(VReg, VReg, Ty), LowerError> {
        if aty == bty {
            return Ok((ra, rb, aty));
        }
        match (aty, bty) {
            (Ty::Int, Ty::Float) => {
                let d = ctx.new_vreg(Ty::Float);
                ctx.emit(Inst::I2F { dst: d, src: ra });
                Ok((d, rb, Ty::Float))
            }
            (Ty::Float, Ty::Int) => {
                let d = ctx.new_vreg(Ty::Float);
                ctx.emit(Inst::I2F { dst: d, src: rb });
                Ok((ra, d, Ty::Float))
            }
            (Ty::Int, Ty::Bool) => Ok((ra, rb, Ty::Int)),
            (Ty::Bool, Ty::Int) => Ok((ra, rb, Ty::Int)),
            _ => Err(LowerError {
                msg: format!("type mismatch: {} and {}", aty.name(), bty.name()),
                line,
            }),
        }
    }
}

fn block_terminates(b: &Block) -> bool {
    matches!(
        b.insts.last(),
        Some(Inst::Ret { .. })
            | Some(Inst::Jump { .. })
            | Some(Inst::BrZero { .. })
            | Some(Inst::BrNotZero { .. })
    )
}

// --- free variable analysis for closures ---

fn expr_free_vars(e: &Expr, bound: &mut std::collections::HashSet<String>, out: &mut Vec<String>) {
    match e {
        Expr::Null(_) => {}
        Expr::Var(n, _) => {
            if !bound.contains(n) {
                out.push(n.clone());
            }
        }
        Expr::Un(_, inner, _) => expr_free_vars(inner, bound, out),
        Expr::Bin(_, a, b, _) => {
            expr_free_vars(a, bound, out);
            expr_free_vars(b, bound, out);
        }
        Expr::Call(_, _, args, _) => {
            for a in args {
                expr_free_vars(a, bound, out);
            }
        }
        Expr::Cast(_, inner, _) => expr_free_vars(inner, bound, out),
        Expr::Assign(n, rhs, _) => {
            // assignment target counts as a use (must be captured/mutable)
            if !bound.contains(n) {
                out.push(n.clone());
            }
            expr_free_vars(rhs, bound, out);
        }
        Expr::Arr(elems, _) => {
            for e in elems {
                expr_free_vars(e, bound, out);
            }
        }
        Expr::Index(base, idx, _) => {
            expr_free_vars(base, bound, out);
            expr_free_vars(idx, bound, out);
        }
        Expr::Field(base, _, _) => expr_free_vars(base, bound, out),
        Expr::CallExpr(base, args, _) => {
            expr_free_vars(base, bound, out);
            for a in args {
                expr_free_vars(a, bound, out);
            }
        }
        Expr::Closure { params, body, .. } => {
            // nested closure: its params are bound, its body's free vars bubble up
            let mut inner_bound = bound.clone();
            for p in params {
                inner_bound.insert(p.name.clone());
            }
            stmts_free_vars(body, &mut inner_bound, out);
        }
        _ => {}
    }
}

fn stmts_free_vars(stmts: &[Stmt], bound: &mut std::collections::HashSet<String>, out: &mut Vec<String>) {
    for s in stmts {
        match s {
            Stmt::Let { name, init, .. } => {
                expr_free_vars(init, bound, out);
                bound.insert(name.clone());
            }
            Stmt::Assign { name, expr, .. } => {
                if !bound.contains(name) {
                    out.push(name.clone());
                }
                expr_free_vars(expr, bound, out);
            }
            Stmt::Expr(e) => expr_free_vars(e, bound, out),
            Stmt::If { cond, then_body, else_body, .. } => {
                expr_free_vars(cond, bound, out);
                let mut b2 = bound.clone();
                stmts_free_vars(then_body, &mut b2, out);
                if let Some(eb) = else_body {
                    stmts_free_vars(eb, &mut b2, out);
                }
            }
            Stmt::While { cond, body, .. } => {
                expr_free_vars(cond, bound, out);
                let mut b2 = bound.clone();
                stmts_free_vars(body, &mut b2, out);
            }
            Stmt::For { init, cond, step, body, .. } => {
                let mut b2 = bound.clone();
                if let Some(i) = init {
                    stmts_free_vars(std::slice::from_ref(i), &mut b2, out);
                }
                if let Some(c) = cond {
                    expr_free_vars(c, &mut b2, out);
                }
                if let Some(st) = step {
                    expr_free_vars(st, &mut b2, out);
                }
                stmts_free_vars(body, &mut b2, out);
            }
            Stmt::Return(v, _) => {
                if let Some(v) = v {
                    expr_free_vars(v, bound, out);
                }
            }
            Stmt::Block(body, _) => {
                let mut b2 = bound.clone();
                stmts_free_vars(body, &mut b2, out);
            }
            Stmt::Set { base, index, value, .. } => {
                expr_free_vars(base, bound, out);
                expr_free_vars(index, bound, out);
                expr_free_vars(value, bound, out);
            }
            Stmt::FieldSet { base, value, .. } => {
                expr_free_vars(base, bound, out);
                expr_free_vars(value, bound, out);
            }
            _ => {}
        }
    }
}
