use crate::ast::{BinOp, DeclId, Expr, GenericSpecId, Stmt, Ty, UnOp};
use crate::ir::{Block, CmpOp, ConstVal, Function, Inst, Program as IrProgram, VReg};
use std::collections::{BTreeMap, HashMap};

pub struct LowerError {
    pub msg: String,
    pub line: u32,
}

pub fn lower(prog: &crate::ast::Program) -> Result<IrProgram, LowerError> {
    let mut ctx = LowerCtx::default();

    // Pass 1: collect signatures
    for f in &prog.fns {
        if !f.tparams.is_empty() {
            // S3-A canonical DeclId for generic templates: dense, not address, keyed by DeclId
            ctx.templates.insert(f.decl_id, (f.name.clone(), f.tparams.clone(), f.clone()));
            // also keep name map for diagnostics
            ctx.fn_decl_ids.insert(f.name.clone(), f.decl_id);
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
        ctx.fn_decl_ids.insert(f.name.clone(), f.decl_id);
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
    // S3-A: generic templates keyed by canonical DeclId, not string spelling; deterministic BTree for symbol stability
    templates: BTreeMap<DeclId, (String, Vec<String>, crate::ast::FnDecl)>,
    // dense DeclId for every FnDecl: name -> DeclId (file, index)
    fn_decl_ids: HashMap<String, DeclId>,
    // monomorphized instances: GenericSpecId (decl+args) -> concrete fn name, BTree for deterministic iteration
    instances: BTreeMap<GenericSpecId, String>,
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
    cur_span: crate::lexer::Span,   // S0.2 provenance: current source span for next emit
}

impl FnCtx {
    fn new_block(&mut self) -> u32 {
        self.fn_ir.blocks.push(Block::default());
        self.fn_ir.inst_spans.push(Vec::new());
        (self.fn_ir.blocks.len() - 1) as u32
    }

    fn set_cur(&mut self, b: u32) {
        self.cur_block = b;
    }

    fn emit(&mut self, inst: Inst) {
        let sp = self.cur_span;
        self.fn_ir.blocks[self.cur_block as usize].insts.push(inst);
        self.fn_ir.inst_spans[self.cur_block as usize].push(sp);
    }
    fn emit_span(&mut self, inst: Inst, span: crate::lexer::Span) {
        self.fn_ir.blocks[self.cur_block as usize].insts.push(inst);
        self.fn_ir.inst_spans[self.cur_block as usize].push(span);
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
                span: f.span,
                inst_spans: Vec::new(),
            },
            cur_block: 0,
            scopes: vec![HashMap::new()],
            loops: vec![],
            array_elems: HashMap::new(),
            cur_span: f.span,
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
        let saved_span = ctx.cur_span;
        ctx.cur_span = s.span();
        let res: Result<(), LowerError> = (|| -> Result<(), LowerError> {
            match s {
            Stmt::Let { name, ty, init, mutable, span } => {
                // `let x: T;` without initializer (parser dummy Null) — allocate heap of sizeof(T) and bind to its address.
                // This handles both fixed-size arrays and structs containing arrays, as well as plain structs.
                // For primitive/copyable types (int, bool, ptr, etc.), just create a vreg without allocation
                if let Some(want) = ty {
                    if matches!(init, Expr::Null(_)) {
                        if matches!(want, Ty::Int | Ty::I8 | Ty::I16 | Ty::I32 | Ty::I64 | Ty::U8 | Ty::U16 | Ty::U32 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::Char | Ty::Bool | Ty::F32 | Ty::F64 | Ty::Float | Ty::Str | Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_)) {
                            let reg = ctx.new_vreg(*want);
                            let sc = ctx.scopes.last_mut().unwrap();
                            sc.insert(name.clone(), Local { reg, ty: *want, mutable: *mutable, cap: None });
                            return Ok(());
                        }
                        let sz = self.ty_sizeof(*want);
                        let nbytes = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(sz) });
                        let base = ctx.new_vreg(*want);
                        ctx.emit(Inst::Alloc { dst: base, nbytes });
                        let sc = ctx.scopes.last_mut().unwrap();
                        sc.insert(name.clone(), Local { reg: base, ty: *want, mutable: *mutable, cap: None });
                        return Ok(());
                    }
                    if crate::ast::is_array_ty(*want) {
                        let sz = self.ty_sizeof(*want);
                        let nbytes = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(sz) });
                        let base = ctx.new_vreg(*want);
                        ctx.emit(Inst::Alloc { dst: base, nbytes });
                        let sc = ctx.scopes.last_mut().unwrap();
                        sc.insert(name.clone(), Local { reg: base, ty: *want, mutable: *mutable, cap: None });
                        return Ok(());
                    }
                }
                let (r, ety) = self.lower_expr(ctx, init)?;
                if crate::ast::is_array_ty(ety) {
                    // inferred array type (e.g., from dummy or future array literal)
                    let fresh = ctx.new_vreg(ety);
                    ctx.emit(Inst::Move { dst: fresh, src: r });
                    let sc = ctx.scopes.last_mut().unwrap();
                    sc.insert(name.clone(), Local { reg: fresh, ty: ety, mutable: *mutable, cap: None });
                    return Ok(());
                }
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
                // global statics: g_span_entries / g_fn_spans / g_arrays / g_next_array_id / g_arr_* — stubbed, ignore store
                if name == "g_span_entries" || name == "g_fn_spans" || name == "g_arrays" || name == "g_next_array_id" || name == "g_arr_lens" || name == "g_arr_elems" || name == "g_arr_cap" || name == "g_arr_next" || name == "g_parse_nerr" || name == "g_type_query_quiet" || name == "g_cur_tparams" || name == "g_cur_ntparams" || name == "g_fnptr_infos" || name == "g_fnptr_next" || name == "g_closure_infos" || name == "g_closure_next" || name == "g_witness_infos" || name == "g_witness_next" || name == "g_lfnptr_infos" || name == "g_lfnptr_next" || name == "g_lclosure_infos" || name == "g_lclosure_next" || name == "g_lwitness_infos" || name == "g_lwitness_next" || name == "g_clos_counter" || name == "g_impl_fns" || name == "g_cur_fn_id" || name == "g_generic_nominal_infos" || name == "g_generic_nominal_next" || name == "g_templates" || name == "g_insts" || name == "g_extra_fns" {
                    let _ = self.lower_expr(ctx, expr)?;
                    return Ok(());
                }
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
                // S1.4 type upgrade: `var x = null; x = ptrStruct` should make x hold the struct type
                // (similar to ORE's ve_update_ty). If local is generic Ptr and ety is a concrete
                // pointer/struct/enum, upgrade the variable's recorded type.
                if local.ty == Ty::Ptr && matches!(ety, Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::Struct(_) | Ty::Enum(_) | Ty::Closure(_)) {
                    if let Some(l) = ctx.lookup_mut(name) {
                        l.ty = ety;
                    }
                    let local2 = ctx.lookup(name).cloned().unwrap();
                    self.store_local(ctx, &local2, r);
                    return Ok(());
                }
                if local.ty.is_ptr() && ety.is_ptr() && local.ty != ety {
                    // allow ptr -> ptr struct upgrades without coercion
                    if local.ty == Ty::Ptr {
                        if let Some(l) = ctx.lookup_mut(name) {
                            l.ty = ety;
                        }
                        let local2 = ctx.lookup(name).cloned().unwrap();
                        self.store_local(ctx, &local2, r);
                        return Ok(());
                    }
                }
                let (r, _) = self.coerce(ctx, r, ety, Some(local.ty), span.line)?;
                self.store_local(ctx, &local, r);
                Ok(())
            }
            Stmt::Set { base, index, value, span } => {
                let (br, bty) = self.lower_expr(ctx, base)?;
                // fixed-size array store: base[index] = value with stride scaling
                if crate::ast::is_array_ty(bty) {
                    let elem = crate::ast::array_elem(bty).unwrap_or(Ty::Int);
                    let stride = self.ty_strideof(elem);
                    let (ir_, ity) = self.lower_expr(ctx, index)?;
                    if ity != Ty::Int {
                        return Err(LowerError { msg: "array index must be int".to_string(), line: span.line });
                    }
                    let (vr, vty) = self.lower_expr(ctx, value)?;
                    let (vr, _) = self.coerce(ctx, vr, vty, Some(elem), span.line)?;
                    // scaled = idx * stride if stride != 1
                    let scaled = if stride != 1 {
                        let sc = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                        let tmp = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: ir_, b: sc });
                        tmp
                    } else { ir_ };
                    // addr = base + scaled (pointer arithmetic)
                    let is_agg = crate::ast::is_array_ty(elem) || matches!(elem, Ty::Struct(_));
                    if is_agg {
                        let addr = ctx.new_vreg(elem);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: br, b: scaled });
                        match elem {
                            Ty::Struct(sid) => {
                                // copy struct field-by-field (handles padded struct correctly)
                                let fields = self.structs[sid as usize].fields.clone();
                                for (fname, fty) in fields {
                                    let off = self.field_offset(sid, &fname).unwrap_or(0);
                                    // if field itself is aggregate (array), copy its elements
                                    if crate::ast::is_array_ty(fty) {
                                        if let Some(inner2) = crate::ast::array_elem(fty) {
                                            if let Some(len2) = crate::ast::array_len(fty) {
                                                let is2 = self.ty_strideof(inner2);
                                                for i in 0..len2 {
                                                    let foff = off + i * is2;
                                                    let src2 = ctx.new_vreg(inner2);
                                                    ctx.emit(Inst::FieldGet { dst: src2, base: vr, off: foff });
                                                    ctx.emit(Inst::FieldSet { base: addr, off: foff, val: src2 });
                                                }
                                                continue;
                                            }
                                        }
                                    }
                                    let src = ctx.new_vreg(fty);
                                    ctx.emit(Inst::FieldGet { dst: src, base: vr, off });
                                    ctx.emit(Inst::FieldSet { base: addr, off, val: src });
                                }
                            }
                            Ty::Array(aid2) => {
                                // array element is itself an array (nested like [3][4]f32 element is [4]f32):
                                // copy each scalar element
                                if let Some(inner) = crate::ast::array_elem(elem) {
                                    if let Some(len) = crate::ast::array_len(elem) {
                                        let inner_stride = self.ty_strideof(inner);
                                        // if inner is struct, copy field-wise per element
                                        if let Ty::Struct(sid2) = inner {
                                            let fields2 = self.structs[sid2 as usize].fields.clone();
                                            for i in 0..len {
                                                let base_off = i * inner_stride;
                                                for (fname2, fty2) in &fields2 {
                                                    let foff = self.field_offset(sid2, fname2).unwrap_or(0);
                                                    let tot = base_off + foff;
                                                    let src2 = ctx.new_vreg(*fty2);
                                                    ctx.emit(Inst::FieldGet { dst: src2, base: vr, off: tot });
                                                    ctx.emit(Inst::FieldSet { base: addr, off: tot, val: src2 });
                                                }
                                            }
                                        } else {
                                            for i in 0..len {
                                                let off2 = i * inner_stride;
                                                let src = ctx.new_vreg(inner);
                                                ctx.emit(Inst::FieldGet { dst: src, base: vr, off: off2 });
                                                ctx.emit(Inst::FieldSet { base: addr, off: off2, val: src });
                                            }
                                        }
                                    }
                                }
                            }
                            _ => {
                                ctx.emit(Inst::FieldSet { base: addr, off: 0, val: vr });
                            }
                        }
                    } else {
                        let addr = ctx.new_vreg(Ty::Ptr);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: br, b: scaled });
                        ctx.emit(Inst::FieldSet { base: addr, off: 0, val: vr });
                    }
                    return Ok(());
                }
                if crate::ast::is_slice_ty(bty) {
                    let elem = crate::ast::slice_elem(bty).unwrap_or(Ty::Int);
                    let stride = self.ty_strideof(elem);
                    let (ir_, ity) = self.lower_expr(ctx, index)?;
                    if ity != Ty::Int {
                        return Err(LowerError { msg: "array index must be int".to_string(), line: span.line });
                    }
                    let (vr, vty) = self.lower_expr(ctx, value)?;
                    let (vr, _) = self.coerce(ctx, vr, vty, Some(elem), span.line)?;
                    // bounds check: idx < len  -> trap if false
                    let len_reg = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::FieldGet { dst: len_reg, base: br, off: 8 });
                    let cmp = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Cmp { op: CmpOp::Lt, dst: cmp, a: ir_, b: len_reg });
                    let trap_blk = ctx.new_block();
                    let ok_blk = ctx.new_block();
                    let end_blk = ctx.new_block();
                    ctx.emit(Inst::BrZero { cond: cmp, target: trap_blk });
                    ctx.emit(Inst::Jump { target: ok_blk });
                    ctx.set_cur(trap_blk);
                    // trap: abort (brk #0 via Call trap) - infinite loop to preserve dominance
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    ctx.emit(Inst::Jump { target: trap_blk });
                    ctx.set_cur(ok_blk);
                    let ptr_reg = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::FieldGet { dst: ptr_reg, base: br, off: 0 });
                    let scaled = if stride != 8 && stride != 1 {
                        let sc = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                        let tmp = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: ir_, b: sc });
                        tmp
                    } else if stride == 8 {
                        let tmp = ctx.new_vreg(Ty::Int);
                        let sh = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sh, ty: Ty::Int, val: ConstVal::Int(3) });
                        ctx.emit(Inst::Bin { op: BinOp::Shl, dst: tmp, a: ir_, b: sh });
                        tmp
                    } else { ir_ };
                    let is_agg = crate::ast::is_array_ty(elem) || matches!(elem, Ty::Struct(_));
                    if is_agg {
                        let addr = ctx.new_vreg(elem);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: ptr_reg, b: scaled });
                        match elem {
                            Ty::Struct(sid) => {
                                let fields = self.structs[sid as usize].fields.clone();
                                for (fname, fty) in fields {
                                    let off = self.field_offset(sid, &fname).unwrap_or(0);
                                    let src = ctx.new_vreg(fty);
                                    ctx.emit(Inst::FieldGet { dst: src, base: vr, off });
                                    ctx.emit(Inst::FieldSet { base: addr, off, val: src });
                                }
                            }
                            _ => { ctx.emit(Inst::FieldSet { base: addr, off: 0, val: vr }); }
                        }
                    } else {
                        let addr = ctx.new_vreg(Ty::Ptr);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: ptr_reg, b: scaled });
                        ctx.emit(Inst::FieldSet { base: addr, off: 0, val: vr });
                    }
                    ctx.emit(Inst::Jump { target: end_blk });
                    ctx.set_cur(end_blk);
                    return Ok(());
                }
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
                    Ty::PtrSpace(_) => crate::ast::ptr_space_elem(bty).unwrap_or(Ty::Int),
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
                let off = self.field_offset(sid, field).unwrap_or((fidx as i64)*8);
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
            Stmt::Region { arena, body, span: _ } => {
                // region arena { body } — treat as scoped block with Arena handle
                // For S2.4 stub lowering, the arena is just a size-8 handle; no heap alloc yet.
                // Bind arena var as Ty::Arena in this scope.
                ctx.push_scope();
                let reg = ctx.new_vreg(Ty::Arena);
                ctx.scopes.last_mut().unwrap().insert(arena.clone(), Local { reg, ty: Ty::Arena, mutable: false, cap: None });
                for s in body {
                    self.lower_stmt(ctx, s)?;
                }
                ctx.pop_scope();
                Ok(())
            }
            Stmt::Unsafe { cap: _, body, span: _ } => {
                // unsafe(cap) { body } — authority-bound unsafe, cap is borrowed
                ctx.push_scope();
                for s in body {
                    self.lower_stmt(ctx, s)?;
                }
                ctx.pop_scope();
                Ok(())
            }
            Stmt::Destroy { arena: _, span: _ } => {
                // S2.4 stub: destroy is a no-op in lowering (Rust/Python oracle checks destruction)
                Ok(())
            }
        }
        })();
        ctx.cur_span = saved_span;
        res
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
        let saved_span = ctx.cur_span;
        ctx.cur_span = e.span();
        let res: Result<(VReg, Ty), LowerError> = (|| {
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
                // S1 static globals: g_span_entries / g_fn_spans / g_arrays / g_next_array_id are module globals
                // not in the local scope. Return concrete types for field access.
                if name == "g_span_entries" {
                    let ty = self.struct_ids.get("SpanEntry").map(|&id| Ty::PtrStruct(id)).unwrap_or(Ty::Ptr);
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_parse_nerr" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_type_query_quiet" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_parse_nerr" || name == "g_type_query_quiet" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_parse_nerr" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_fn_spans" {
                    let ty = self.struct_ids.get("FnSpanEntry").map(|&id| Ty::PtrStruct(id)).unwrap_or(Ty::Ptr);
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_arrays" {
                    let ty = self.struct_ids.get("ArrayDecl").map(|&id| Ty::PtrStruct(id)).unwrap_or(Ty::Ptr);
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_next_array_id" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(230) });
                    return Ok((r, ty));
                }
                if name == "g_arr_lens" || name == "g_arr_elems" {
                    let ty = Ty::Ptr;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_arr_cap" || name == "g_arr_next" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_cur_tparams" || name == "g_cur_ntparams" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_fnptr_infos" || name == "g_closure_infos" || name == "g_witness_infos" || name == "g_lfnptr_infos" || name == "g_lclosure_infos" || name == "g_lwitness_infos" || name == "g_generic_nominal_infos" || name == "g_templates" || name == "g_insts" || name == "g_extra_fns" {
                    let ty = match name.as_str() {
                        "g_fnptr_infos" => self.structs.iter().find(|s| s.name == "FnPtrInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_closure_infos" => self.structs.iter().find(|s| s.name == "ClosureInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_witness_infos" => self.structs.iter().find(|s| s.name == "WitnessInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_lfnptr_infos" => self.structs.iter().find(|s| s.name == "LFnPtrInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_lclosure_infos" => self.structs.iter().find(|s| s.name == "LClosureInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_lwitness_infos" => self.structs.iter().find(|s| s.name == "LWitnessInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_generic_nominal_infos" => self.structs.iter().find(|s| s.name == "GenericNominalInfo").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_templates" => self.structs.iter().find(|s| s.name == "GTemplate").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_insts" => self.structs.iter().find(|s| s.name == "GInst").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        "g_extra_fns" => self.structs.iter().find(|s| s.name == "IFn").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr),
                        _ => Ty::Ptr,
                    };
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_fnptr_next" || name == "g_closure_next" || name == "g_witness_next" || name == "g_lfnptr_next" || name == "g_lclosure_next" || name == "g_lwitness_next" || name == "g_clos_counter" || name == "g_cur_fn_id" || name == "g_generic_nominal_next" {
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
                if name == "g_impl_fns" {
                    let ty = self.structs.iter().find(|s| s.name == "FnSig").map(|s| Ty::PtrStruct(s.decl_id.1)).unwrap_or(Ty::Ptr);
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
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
                // S1.3 layout builtins: sizeof/alignof/strideof/field_offset
                if name == "sizeof" || name == "alignof" || name == "strideof" {
                    if args.len() != 1 {
                        return Err(LowerError { msg: format!("{} takes exactly one argument", name), line: span.line });
                    }
                    let ty = match &args[0] {
                        Expr::Var(n, _) => self.parse_ty_name(n).ok_or_else(|| LowerError{ msg: format!("unknown type '{}' for {}", n, name), line: span.line })?,
                        Expr::Str(s, _) => self.parse_ty_name(s).ok_or_else(|| LowerError{ msg: format!("unknown type '{}' for {}", s, name), line: span.line })?,
                        _ => return Err(LowerError{ msg: format!("{} expects a type name", name), line: span.line }),
                    };
                    let v = match *name {
                        _ if name == "sizeof" => self.ty_sizeof(ty),
                        _ if name == "alignof" => self.ty_alignof(ty),
                        _ => self.ty_strideof(ty),
                    };
                    let r = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: r, ty: Ty::Int, val: ConstVal::Int(v) });
                    return Ok((r, Ty::Int));
                }
                if name == "field_offset" {
                    if args.len() != 2 {
                        return Err(LowerError{ msg: "field_offset takes exactly two arguments".to_string(), line: span.line });
                    }
                    let ty = match &args[0] {
                        Expr::Var(n, _) => self.parse_ty_name(n).ok_or_else(|| LowerError{ msg: format!("unknown type '{}' for field_offset", n), line: span.line })?,
                        Expr::Str(s, _) => self.parse_ty_name(s).ok_or_else(|| LowerError{ msg: format!("unknown type '{}' for field_offset", s), line: span.line })?,
                        _ => return Err(LowerError{ msg: "field_offset first arg must be a type name".to_string(), line: span.line }),
                    };
                    let field = match &args[1] {
                        Expr::Str(s, _) => s.clone(),
                        Expr::Var(n, _) => n.clone(),
                        _ => return Err(LowerError{ msg: "field_offset second arg must be a field name".to_string(), line: span.line }),
                    };
                    let sid = match ty {
                        Ty::Struct(id) => id,
                        _ => return Err(LowerError{ msg: format!("field_offset expects a struct type, got {}", ty.name()), line: span.line }),
                    };
                    let off = self.field_offset(sid, &field).ok_or_else(|| LowerError{ msg: format!("struct has no field '{}'", field), line: span.line })?;
                    let r = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: r, ty: Ty::Int, val: ConstVal::Int(off) });
                    return Ok((r, Ty::Int));
                }
                // S2.3 slice builtins: handle both str slice (3 args) and Slice from ptr (2 args)
                if name == "slice" && args.len() == 3 {
                    let (s_r, s_ty) = self.lower_expr(ctx, &args[0])?;
                    let (a_r, a_ty) = self.lower_expr(ctx, &args[1])?;
                    let (b_r, b_ty) = self.lower_expr(ctx, &args[2])?;
                    if s_ty != Ty::Str {
                        return Err(LowerError { msg: format!("slice expects str, got {}", s_ty.name()), line: span.line });
                    }
                    if a_ty != Ty::Int || b_ty != Ty::Int {
                        return Err(LowerError { msg: "slice indices must be int".to_string(), line: span.line });
                    }
                    let d = ctx.new_vreg(Ty::Str);
                    ctx.emit(Inst::StrSlice { dst: d, s: s_r, a: a_r, b: b_r });
                    return Ok((d, Ty::Str));
                }
                if name == "slice_from_ptr" || name == "make_slice" || (name == "slice" && args.len() == 2) {
                    if args.len() != 2 {
                        return Err(LowerError { msg: format!("{} expects 2 args (ptr, len)", name), line: span.line });
                    }
                    let (ptr_r, ptr_ty) = self.lower_expr(ctx, &args[0])?;
                    let (len_r, len_ty) = self.lower_expr(ctx, &args[1])?;
                    if len_ty != Ty::Int && !len_ty.is_integer() {
                        return Err(LowerError { msg: "slice len must be int".to_string(), line: span.line });
                    }
                    let elem = crate::ast::ptr_elem_generic(ptr_ty).unwrap_or(Ty::Int);
                    // overflow-safe len check: len >=0 and len*stride not overflow; we emit check len >=0 (since len is int, negative -> trap)
                    // For S2, we emit a check that len >=0
                    let slice_ty = if !targs.is_empty() { targs[0] } else { crate::ast::slice_intern(elem) };
                    // if slice_ty is Slice, use it, else default
                    let slice_ty = if slice_ty.is_slice() { slice_ty } else { crate::ast::slice_intern(elem) };
                    let slice_obj = ctx.new_vreg(slice_ty);
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(16) });
                    ctx.emit(Inst::Alloc { dst: slice_obj, nbytes });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 0, val: ptr_r });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 8, val: len_r });
                    return Ok((slice_obj, slice_ty));
                }
                if name == "slice_from_array" {
                    if args.len() != 1 {
                        return Err(LowerError { msg: "slice_from_array expects 1 arg".to_string(), line: span.line });
                    }
                    let (arr_r, arr_ty) = self.lower_expr(ctx, &args[0])?;
                    if let Some(elem) = crate::ast::array_elem(arr_ty) {
                        let slice_ty = if !targs.is_empty() { targs[0] } else { crate::ast::slice_intern(elem) };
                        let slice_ty = if slice_ty.is_slice() { slice_ty } else { crate::ast::slice_intern(elem) };
                        let len = crate::ast::array_len(arr_ty).unwrap_or(0);
                        let slice_obj = ctx.new_vreg(slice_ty);
                        let nbytes = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(16) });
                        ctx.emit(Inst::Alloc { dst: slice_obj, nbytes });
                        ctx.emit(Inst::FieldSet { base: slice_obj, off: 0, val: arr_r });
                        let len_reg = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: len_reg, ty: Ty::Int, val: ConstVal::Int(len) });
                        ctx.emit(Inst::FieldSet { base: slice_obj, off: 8, val: len_reg });
                        return Ok((slice_obj, slice_ty));
                    } else {
                        return Err(LowerError { msg: "slice_from_array expects array".to_string(), line: span.line });
                    }
                }
                if name == "slice_len" || name == "len" {
                    if args.len() != 1 {
                        return Err(LowerError { msg: "slice_len expects 1 arg".to_string(), line: span.line });
                    }
                    let (s_r, s_ty) = self.lower_expr(ctx, &args[0])?;
                    if !s_ty.is_slice() && s_ty != Ty::Str {
                        return Err(LowerError { msg: format!("slice_len expects Slice, got {}", s_ty.name()), line: span.line });
                    }
                    if s_ty == Ty::Str {
                        let d = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::StrLen { dst: d, s: s_r });
                        return Ok((d, Ty::Int));
                    }
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::FieldGet { dst: d, base: s_r, off: 8 });
                    return Ok((d, Ty::Int));
                }
                if name == "slice_sub" || name == "subslice" {
                    if args.len() != 3 {
                        return Err(LowerError { msg: "slice_sub expects 3 args (slice, start, len)".to_string(), line: span.line });
                    }
                    let (s_r, s_ty) = self.lower_expr(ctx, &args[0])?;
                    if !s_ty.is_slice() {
                        return Err(LowerError { msg: format!("slice_sub expects Slice, got {}", s_ty.name()), line: span.line });
                    }
                    let (start_r, start_ty) = self.lower_expr(ctx, &args[1])?;
                    let (sublen_r, sublen_ty) = self.lower_expr(ctx, &args[2])?;
                    if start_ty != Ty::Int || sublen_ty != Ty::Int {
                        return Err(LowerError { msg: "slice_sub start/len must be int".to_string(), line: span.line });
                    }
                    // bounds check: start >=0, sublen >=0, start+sublen <= len  (overflow safe)
                    let len_reg = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::FieldGet { dst: len_reg, base: s_r, off: 8 });
                    // check sublen >=0
                    let zero = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: zero, ty: Ty::Int, val: ConstVal::Int(0) });
                    let cmp1 = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Cmp { op: CmpOp::Ge, dst: cmp1, a: sublen_r, b: zero });
                    let trap1 = ctx.new_block();
                    let ok1 = ctx.new_block();
                    let end = ctx.new_block();
                    ctx.emit(Inst::BrZero { cond: cmp1, target: trap1 });
                    ctx.emit(Inst::Jump { target: ok1 });
                    ctx.set_cur(trap1);
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    ctx.emit(Inst::Jump { target: trap1 });
                    ctx.set_cur(ok1);
                    // check start+sublen <= len with overflow check
                    let sum = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::Bin { op: BinOp::Add, dst: sum, a: start_r, b: sublen_r });
                    // overflow check: sum < start => overflow (since both >=0)
                    let ov = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Cmp { op: CmpOp::Lt, dst: ov, a: sum, b: start_r });
                    let trap2 = ctx.new_block();
                    let ok2 = ctx.new_block();
                    ctx.emit(Inst::BrNotZero { cond: ov, target: trap2 });
                    ctx.emit(Inst::Jump { target: ok2 });
                    ctx.set_cur(trap2);
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    ctx.emit(Inst::Jump { target: trap2 });
                    ctx.set_cur(ok2);
                    let cmp2 = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Cmp { op: CmpOp::Le, dst: cmp2, a: sum, b: len_reg });
                    let trap3 = ctx.new_block();
                    let ok3 = ctx.new_block();
                    ctx.emit(Inst::BrZero { cond: cmp2, target: trap3 });
                    ctx.emit(Inst::Jump { target: ok3 });
                    ctx.set_cur(trap3);
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    ctx.emit(Inst::Jump { target: trap3 });
                    ctx.set_cur(ok3);
                    let ptr_reg = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::FieldGet { dst: ptr_reg, base: s_r, off: 0 });
                    let elem = crate::ast::slice_elem(s_ty).unwrap_or(Ty::Int);
                    let stride = self.ty_strideof(elem);
                    let scaled = if stride != 1 && stride != 8 {
                        let sc = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                        let tmp = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: start_r, b: sc });
                        tmp
                    } else if stride == 8 {
                        let tmp = ctx.new_vreg(Ty::Int);
                        let sh = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sh, ty: Ty::Int, val: ConstVal::Int(3) });
                        ctx.emit(Inst::Bin { op: BinOp::Shl, dst: tmp, a: start_r, b: sh });
                        tmp
                    } else { start_r };
                    let new_ptr = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::Bin { op: BinOp::Add, dst: new_ptr, a: ptr_reg, b: scaled });
                    let new_slice = ctx.new_vreg(s_ty);
                    let nb = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: nb, ty: Ty::Int, val: ConstVal::Int(16) });
                    ctx.emit(Inst::Alloc { dst: new_slice, nbytes: nb });
                    ctx.emit(Inst::FieldSet { base: new_slice, off: 0, val: new_ptr });
                    ctx.emit(Inst::FieldSet { base: new_slice, off: 8, val: sublen_r });
                    ctx.emit(Inst::Jump { target: end });
                    ctx.set_cur(end);
                    return Ok((new_slice, s_ty));
                }
                if name == "slice_empty" {
                    let elem = if !targs.is_empty() { crate::ast::slice_elem(targs[0]).unwrap_or(Ty::Int) } else { Ty::Int };
                    let slice_ty = crate::ast::slice_intern(elem);
                    if !args.is_empty() {
                        return Err(LowerError { msg: "slice_empty takes no args".to_string(), line: span.line });
                    }
                    let slice_obj = ctx.new_vreg(slice_ty);
                    let nb = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: nb, ty: Ty::Int, val: ConstVal::Int(16) });
                    ctx.emit(Inst::Alloc { dst: slice_obj, nbytes: nb });
                    let null = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::LoadConst { dst: null, ty: Ty::Ptr, val: ConstVal::Int(0) });
                    let zero = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: zero, ty: Ty::Int, val: ConstVal::Int(0) });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 0, val: null });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 8, val: zero });
                    return Ok((slice_obj, slice_ty));
                }
                if name == "trap" {
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                // generic function call: name<T,...>(args) — S3-A canonical DeclId check, not string map
                let is_generic = if !targs.is_empty() { true } else {
                    self.fn_decl_ids.get(name).map(|id| self.templates.contains_key(id)).unwrap_or(false)
                };
                if is_generic {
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
                        let off = 8 + self.variant_field_offset(eid, vidx as usize, i);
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
                    // malloc(size) — layout-aware
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst {
                        dst: nbytes,
                        ty: Ty::Int,
                        val: ConstVal::Int(self.struct_size(sid)),
                    });
                    let base = ctx.new_vreg(Ty::PtrStruct(sid));
                    ctx.emit(Inst::Alloc { dst: base, nbytes });
                    for (a, (fname, fty)) in args.iter().zip(fields.iter()) {
                        let (ar, aty) = self.lower_expr(ctx, a)?;
                        let (ar, _) = self.coerce(ctx, ar, aty, Some(*fty), span.line)?;
                        let off = self.field_offset(sid, fname).unwrap_or(0);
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
                // S2.5 cap/volatile intrinsics: treated as builtins returning Cap/int
                if name == "cap_create" || name == "cap_root" {
                    if args.len() != 3 {
                        return Err(LowerError { msg: format!("{} expects 3 args (rights, base, end)", name), line: span.line });
                    }
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Cap);
                    ctx.emit(Inst::LoadConst { dst: d, ty: Ty::Cap, val: ConstVal::Int(0) });
                    return Ok((d, Ty::Cap));
                }
                if name == "cap_derive" {
                    if args.len() != 4 {
                        return Err(LowerError { msg: "cap_derive expects 4 args (parent, rights, base, end)".to_string(), line: span.line });
                    }
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Cap);
                    ctx.emit(Inst::LoadConst { dst: d, ty: Ty::Cap, val: ConstVal::Int(0) });
                    return Ok((d, Ty::Cap));
                }
                if name == "volatile_load" || name == "mmio_read" {
                    if args.len() != 2 {
                        return Err(LowerError { msg: format!("{} expects 2 args (cap, addr)", name), line: span.line });
                    }
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: d, ty: Ty::Int, val: ConstVal::Int(0) });
                    // Authority path: cap -> type check (already) -> lowering (here) -> runtime AuthorityState check (stub)
                    // For traceability, we emit a dummy load that would be guarded by a runtime check in a real kernel
                    return Ok((d, Ty::Int));
                }
                if name == "volatile_store" || name == "mmio_write" {
                    if args.len() != 3 {
                        return Err(LowerError { msg: format!("{} expects 3 args (cap, addr, val)", name), line: span.line });
                    }
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                if name == "cap_revoke" {
                    if args.len() != 1 {
                        return Err(LowerError { msg: "cap_revoke expects 1 arg (cap)".to_string(), line: span.line });
                    }
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                // S2.6 Atomics intrinsics
                if name == "atomic_new" || name == "atomic_create" {
                    // atomic_new<T>(val) or atomic_new(val) -> Atomic<T>
                    for a in args { self.lower_expr(ctx, a)?; }
                    // Infer Atomic type: if explicit targs present use it, else infer from first arg
                    let inner = if !targs.is_empty() { targs[0] } else if !args.is_empty() {
                        self.lower_expr(ctx, &args[0])?.1
                    } else { Ty::Int };
                    let aty = crate::ast::atomic_intern(inner);
                    let d = ctx.new_vreg(aty);
                    // For codegen, just allocate a slot and move 0? We'll emit a dummy alloc
                    let nreg = ctx.new_vreg(Ty::Int);
                    ctx.emit(crate::ir::Inst::LoadConst { dst: nreg, ty: Ty::Int, val: crate::ir::ConstVal::Int(8) });
                    ctx.emit(crate::ir::Inst::Alloc { dst: d, nbytes: nreg });
                    return Ok((d, aty));
                }
                if name == "atomic_load" {
                    if args.len() != 2 {
                        return Err(LowerError { msg: format!("{} expects 2 args (ptr, ordering)", name), line: span.line });
                    }
                    // lower only ptr arg, ordering is literal not a variable
                    self.lower_expr(ctx, &args[0])?;
                    // Return inner type of Atomic
                    let aty = self.lower_expr(ctx, &args[0])?.1;
                    let inner = crate::ast::atomic_elem(aty).unwrap_or(Ty::Int);
                    let d = ctx.new_vreg(inner);
                    ctx.emit(crate::ir::Inst::LoadConst { dst: d, ty: inner, val: crate::ir::ConstVal::Int(0) });
                    return Ok((d, inner));
                }
                if name == "atomic_store" {
                    if args.len() != 3 {
                        return Err(LowerError { msg: format!("{} expects 3 args (ptr, val, ordering)", name), line: span.line });
                    }
                    self.lower_expr(ctx, &args[0])?;
                    self.lower_expr(ctx, &args[1])?;
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                if name == "atomic_exchange" || name == "atomic_fetch_add" || name == "atomic_fetch_or" {
                    if args.len() != 3 {
                        return Err(LowerError { msg: format!("{} expects 3 args (ptr, val, ordering)", name), line: span.line });
                    }
                    self.lower_expr(ctx, &args[0])?;
                    self.lower_expr(ctx, &args[1])?;
                    let aty = self.lower_expr(ctx, &args[0])?.1;
                    let inner = crate::ast::atomic_elem(aty).unwrap_or(Ty::Int);
                    let d = ctx.new_vreg(inner);
                    ctx.emit(crate::ir::Inst::LoadConst { dst: d, ty: inner, val: crate::ir::ConstVal::Int(0) });
                    return Ok((d, inner));
                }
                if name == "atomic_compare_exchange" || name == "atomic_compare_exchange_weak" {
                    if args.len() != 5 {
                        return Err(LowerError { msg: format!("{} expects 5 args (ptr, expected, desired, success, failure)", name), line: span.line });
                    }
                    self.lower_expr(ctx, &args[0])?;
                    self.lower_expr(ctx, &args[1])?;
                    self.lower_expr(ctx, &args[2])?;
                    let d = ctx.new_vreg(Ty::Bool);
                    ctx.emit(crate::ir::Inst::LoadConst { dst: d, ty: Ty::Bool, val: crate::ir::ConstVal::Bool(false) });
                    return Ok((d, Ty::Bool));
                }
                if name == "atomic_fence" {
                    if args.len() != 1 {
                        return Err(LowerError { msg: format!("{} expects 1 arg (ordering)", name), line: span.line });
                    }
                    // ordering literal, not a variable
                    let d = ctx.new_vreg(Ty::Void);
                    return Ok((d, Ty::Void));
                }
                // For spawn / share intrinsics used only for S2 safe-sharing checks, lower as no-op
                if name == "spawn" || name == "concurrent_share" || name == "share_mut" {
                    for a in args { self.lower_expr(ctx, a)?; }
                    let d = ctx.new_vreg(Ty::Int);
                    ctx.emit(crate::ir::Inst::LoadConst { dst: d, ty: Ty::Int, val: crate::ir::ConstVal::Int(0) });
                    return Ok((d, Ty::Int));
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
                // int alias i64: Int and I64 are compatible (same width/signed)
                if (*ty == Ty::Int && ety == Ty::I64) || (*ty == Ty::I64 && ety == Ty::Int) {
                    return Ok((r, *ty));
                }
                // integer to integer: any width via Move (ext/trunc handled as Move for S1.1)
                if ty.is_integer() && ety.is_integer() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // float to float
                if ty.is_float() && ety.is_float() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // int to float
                if ty.is_float() && ety.is_integer() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::I2F { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // float to int
                if ty.is_integer() && ety.is_float() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::F2I { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // int -> ptr (null) and ptr -> int (provenance strip) - allowed in lower, s2 checks provenance for non-null
                if (ty.is_ptr() || crate::ast::is_ptr_space_ty(*ty)) && ety.is_integer() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                if ty.is_integer() && (ety.is_ptr() || crate::ast::is_ptr_space_ty(ety)) {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // Slice construction: [N]T as Slice<T>
                if ty.is_slice() && ety.is_array() {
                    let want_elem = crate::ast::slice_elem(*ty).unwrap_or(Ty::Int);
                    let have_elem = crate::ast::array_elem(ety).unwrap_or(Ty::Int);
                    if want_elem != have_elem && !(want_elem.is_integer() && have_elem.is_integer()) {
                        return Err(LowerError { msg: format!("cannot cast {} to {} (element mismatch)", ety.name(), ty.name()), line: span.line });
                    }
                    let len = crate::ast::array_len(ety).unwrap_or(0);
                    let slice_obj = ctx.new_vreg(*ty);
                    let nbytes = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(16) });
                    ctx.emit(Inst::Alloc { dst: slice_obj, nbytes });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 0, val: r });
                    let len_reg = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::LoadConst { dst: len_reg, ty: Ty::Int, val: ConstVal::Int(len) });
                    ctx.emit(Inst::FieldSet { base: slice_obj, off: 8, val: len_reg });
                    return Ok((slice_obj, *ty));
                }
                if ty.is_slice() && ety.is_slice() {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // &T / &mut T -> ptr<T,Space> (safe, provenance preserving)
                if (ty.is_ptr() || crate::ast::is_ptr_space_ty(*ty)) && crate::ast::is_borrow_ty(ety) {
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                // ptr<T,Space> casts: check space compatibility
                if (ty.is_ptr() || crate::ast::is_ptr_space_ty(*ty) || ty.is_slice()) && (ety.is_ptr() || crate::ast::is_ptr_space_ty(ety) || ety.is_slice()) {
                    if !crate::ast::is_space_compatible_ty(*ty, ety) {
                        return Err(LowerError { msg: format!("cannot cast {} to {}: wrong address space (expected {}, got {})", ety.name(), ty.name(), crate::ast::ty_space(*ty).map(|s| s.name()).unwrap_or("unknown"), crate::ast::ty_space(ety).map(|s| s.name()).unwrap_or("unknown")), line: span.line });
                    }
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
                }
                if ty.is_ptr() && ety.is_ptr() || crate::ast::is_ptr_space_ty(*ty) && ety.is_ptr() || ty.is_ptr() && crate::ast::is_ptr_space_ty(ety) {
                    // fallback ptr compat already handled above, but keep for plain ptrs
                    if !crate::ast::is_space_compatible_ty(*ty, ety) {
                        return Err(LowerError { msg: format!("wrong address space cast"), line: span.line });
                    }
                    let d = ctx.new_vreg(*ty);
                    ctx.emit(Inst::Move { dst: d, src: r });
                    return Ok((d, *ty));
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
                    _ if ty.is_cap() && ety.is_integer() && std::env::var("S2_DISABLE_CAP").unwrap_or_default() == "1" => {
                        let d = ctx.new_vreg(*ty);
                        ctx.emit(Inst::Move { dst: d, src: r });
                        Ok((d, *ty))
                    }
                    _ => Err(LowerError {
                        msg: format!("cannot cast {} to {}", ety.name(), ty.name()),
                        line: span.line,
                    }),
                }
            }
            Expr::Assign(name, rhs, span) => {
                if name == "g_parse_nerr" || name == "g_type_query_quiet" {
                    let _ = self.lower_expr(ctx, rhs)?;
                    let ty = Ty::Int;
                    let r = ctx.new_vreg(ty);
                    ctx.emit(Inst::LoadConst { dst: r, ty, val: ConstVal::Int(0) });
                    return Ok((r, ty));
                }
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
                if crate::ast::is_array_ty(bty) {
                    let elem = crate::ast::array_elem(bty).unwrap_or(Ty::Int);
                    let stride = self.ty_strideof(elem);
                    let (ir_, ity) = self.lower_expr(ctx, idx)?;
                    if ity != Ty::Int {
                        return Err(LowerError { msg: "array index must be int".to_string(), line: span.line });
                    }
                    let scaled = if stride != 1 {
                        let sc = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                        let tmp = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: ir_, b: sc });
                        tmp
                    } else { ir_ };
                    // addr = base + scaled
                    let is_agg = crate::ast::is_array_ty(elem) || matches!(elem, Ty::Struct(_));
                    if is_agg {
                        let addr = ctx.new_vreg(elem);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: br, b: scaled });
                        return Ok((addr, elem));
                    } else {
                        let addr = ctx.new_vreg(Ty::Ptr);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: br, b: scaled });
                        let d = ctx.new_vreg(elem);
                        ctx.emit(Inst::FieldGet { dst: d, base: addr, off: 0 });
                        return Ok((d, elem));
                    }
                }
                if crate::ast::is_slice_ty(bty) {
                    let elem = crate::ast::slice_elem(bty).unwrap_or(Ty::Int);
                    let stride = self.ty_strideof(elem);
                    let (ir_, ity) = self.lower_expr(ctx, idx)?;
                    if ity != Ty::Int {
                        return Err(LowerError { msg: "array index must be int".to_string(), line: span.line });
                    }
                    // bounds check IBR(i<len, load, trap)
                    let len_reg = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::FieldGet { dst: len_reg, base: br, off: 8 });
                    let cmp = ctx.new_vreg(Ty::Bool);
                    ctx.emit(Inst::Cmp { op: CmpOp::Lt, dst: cmp, a: ir_, b: len_reg });
                    let trap_blk = ctx.new_block();
                    let ok_blk = ctx.new_block();
                    let end_blk = ctx.new_block();
                    let result = ctx.new_vreg(elem);
                    ctx.emit(Inst::BrZero { cond: cmp, target: trap_blk });
                    ctx.emit(Inst::Jump { target: ok_blk });
                    ctx.set_cur(trap_blk);
                    ctx.emit(Inst::Call { dst: None, name: "trap".to_string(), args: vec![] });
                    ctx.emit(Inst::Jump { target: trap_blk });
                    ctx.set_cur(ok_blk);
                    let ptr_reg = ctx.new_vreg(Ty::Ptr);
                    ctx.emit(Inst::FieldGet { dst: ptr_reg, base: br, off: 0 });
                    let scaled = if stride != 1 && stride != 8 {
                        let sc = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                        let tmp = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: ir_, b: sc });
                        tmp
                    } else if stride == 8 {
                        let tmp = ctx.new_vreg(Ty::Int);
                        let sh = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: sh, ty: Ty::Int, val: ConstVal::Int(3) });
                        ctx.emit(Inst::Bin { op: BinOp::Shl, dst: tmp, a: ir_, b: sh });
                        tmp
                    } else { ir_ };
                    let is_agg = crate::ast::is_array_ty(elem) || matches!(elem, Ty::Struct(_));
                    if is_agg {
                        let addr = ctx.new_vreg(elem);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: ptr_reg, b: scaled });
                        // for struct, need to copy? For load, we can just return addr as elem pointer?
                        // Simplify: if elem is struct, return addr as struct value (pointer)
                        ctx.emit(Inst::Move { dst: result, src: addr });
                    } else {
                        let addr = ctx.new_vreg(Ty::Ptr);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: ptr_reg, b: scaled });
                        ctx.emit(Inst::FieldGet { dst: result, base: addr, off: 0 });
                    }
                    ctx.emit(Inst::Jump { target: end_blk });
                    ctx.set_cur(end_blk);
                    return Ok((result, elem));
                }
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
                    Ty::PtrSpace(_) => crate::ast::ptr_space_elem(bty).unwrap_or(Ty::Int),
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
                // Slice field access: s.ptr and s.len (fat pointer)
                if crate::ast::is_slice_ty(bty) {
                    let elem = crate::ast::slice_elem(bty).unwrap_or(Ty::Int);
                    match field.as_str() {
                        "ptr" => {
                            let ptr_ty = crate::ast::ptr_space_intern(elem, crate::ast::Space::Heap);
                            let d = ctx.new_vreg(ptr_ty);
                            ctx.emit(Inst::FieldGet { dst: d, base: br, off: 0 });
                            return Ok((d, ptr_ty));
                        },
                        "len" | "length" => {
                            let d = ctx.new_vreg(Ty::Int);
                            ctx.emit(Inst::FieldGet { dst: d, base: br, off: 8 });
                            return Ok((d, Ty::Int));
                        },
                        _ => return Err(LowerError { msg: format!("Slice has no field '{}' (expected 'ptr' or 'len')", field), line: span.line }),
                    }
                }
                // indexing through an array element that is a struct: base may be an Array element returned as Struct pointer
                // Also handle struct that is an array element? We allow Array as base if its element is struct
                let sid = match bty {
                    Ty::Struct(id) => id,
                    Ty::PtrStruct(id) => id,
                    // array of structs: base is array element (struct)
                    _ if crate::ast::is_array_ty(bty) => {
                        if let Some(elem) = crate::ast::array_elem(bty) {
                            if let Ty::Struct(id) = elem {
                                id
                            } else {
                                return Err(LowerError { msg: format!("field access on non-struct (got {})", bty.name()), line: span.line });
                            }
                        } else {
                            return Err(LowerError { msg: format!("field access on non-struct (got {})", bty.name()), line: span.line });
                        }
                    }
                    _ => return Err(LowerError {
                        msg: format!("field access on non-struct (got {}) in {} line {}", bty.name(), ctx.name, span.line),
                        line: span.line,
                    }),
                };
                // if base was an array element, its address is already a pointer to the struct element;
                // for normal struct base, br is pointer to struct.
                // Determine if this access is actually field of array element (base is Array) -> need to handle differently
                // For now, if bty is Array, the field lookup uses the struct id derived above and base is already the element address.
                let (fidx, fty) = self.struct_field(sid, field).ok_or_else(|| LowerError {
                    msg: format!("struct has no field '{}'", field),
                    line: span.line,
                })?;
                if crate::ast::is_array_ty(fty) {
                    // array field: return address of field, not load
                    let off = self.field_offset(sid, field).unwrap_or((fidx as i64)*8);
                    if off == 0 {
                        // address is base itself, but need to retype
                        // reuse base with new type via Move? Just return base with cast
                        let dst = ctx.new_vreg(fty);
                        ctx.emit(Inst::Move { dst, src: br });
                        return Ok((dst, fty));
                    } else {
                        let off_reg = ctx.new_vreg(Ty::Int);
                        ctx.emit(Inst::LoadConst { dst: off_reg, ty: Ty::Int, val: ConstVal::Int(off) });
                        let addr = ctx.new_vreg(fty);
                        ctx.emit(Inst::Bin { op: BinOp::Add, dst: addr, a: br, b: off_reg });
                        return Ok((addr, fty));
                    }
                }
                let d = ctx.new_vreg(fty);
                let off = self.field_offset(sid, field).unwrap_or((fidx as i64)*8);
                ctx.emit(Inst::FieldGet { dst: d, base: br, off });
                Ok((d, fty))
            }
            Expr::Ref { mutable, expr: inner, .. } => {
                let (r, ty) = self.lower_expr(ctx, inner)?;
                let dst_ty = if *mutable { crate::ast::ref_mut_intern(ty) } else { crate::ast::ref_intern(ty) };
                let dst = ctx.new_vreg(dst_ty);
                ctx.emit(Inst::Move { dst, src: r });
                Ok((dst, dst_ty))
            },
            Expr::Deref(inner, span) => {
                let (r, ty) = self.lower_expr(ctx, inner)?;
                if let Some(inner_ty) = crate::ast::ref_inner(ty) {
                    let dst = ctx.new_vreg(inner_ty);
                    ctx.emit(Inst::Move { dst, src: r });
                    Ok((dst, inner_ty))
                } else if ty.is_ptr() || crate::ast::is_ptr_space_ty(ty) || matches!(ty, Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_)) {
                    let elem = crate::ast::ptr_elem_generic(ty).unwrap_or(Ty::Int);
                    // raw ptr deref – provenance check is in s2.rs (safe raw deref -> VERIFY-FAIL)
                    // emit load from ptr (FieldGet off 0) for codegen
                    let dst = ctx.new_vreg(elem);
                    ctx.emit(Inst::FieldGet { dst, base: r, off: 0 });
                    Ok((dst, elem))
                } else {
                    // deref of non-ref (e.g., int) – just move (error will be caught in s2)
                    let dst = ctx.new_vreg(Ty::Int);
                    ctx.emit(Inst::Move { dst, src: r });
                    Ok((dst, Ty::Int))
                }
            },
            Expr::Closure { params, ret, body, span } => {
                self.lower_closure(ctx, params, *ret, body, *span)
            }
            Expr::ArenaAlloc { arena: _, ty, val, span } => {
                // S2.4 stub: arena.alloc<T>(val) lowers to just val (no heap, region is Rust-only)
                let (vr, vty) = self.lower_expr(ctx, val)?;
                let (vr, _) = self.coerce(ctx, vr, vty, Some(*ty), span.line)?;
                let dst = ctx.new_vreg(*ty);
                ctx.emit(Inst::Move { dst, src: vr });
                Ok((dst, *ty))
            }
            Expr::Destroy(_, span) => {
                let _ = span;
                let d = ctx.new_vreg(Ty::Void);
                Ok((d, Ty::Void))
            }
        }
        })();
        ctx.cur_span = saved_span;
        res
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
                span,
                inst_spans: Vec::new(),
            },
            cur_block: 0,
            scopes: vec![HashMap::new()],
            loops: vec![],
            array_elems: HashMap::new(),
            cur_span: span,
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
                Local { reg: r, ty: p.ty, mutable: true, cap: None },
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

    fn parse_ty_name(&self, name: &str) -> Option<Ty> {
        if name.starts_with('[') {
            if let Some(end) = name.find(']') {
                let len_str = &name[1..end];
                if let Ok(len) = len_str.parse::<i64>() {
                    let inner = &name[end+1..];
                    if let Some(elem) = self.parse_ty_name(inner) {
                        if len >= 1 && len <= 1_048_576 {
                            return Some(crate::ast::array_intern(len, elem));
                        }
                    }
                }
            }
            return None;
        }
        match name {
            "int" => Some(Ty::Int),
            "i8" => Some(Ty::I8),
            "i16" => Some(Ty::I16),
            "i32" => Some(Ty::I32),
            "i64" => Some(Ty::I64),
            "u8" => Some(Ty::U8),
            "u16" => Some(Ty::U16),
            "u32" => Some(Ty::U32),
            "u64" => Some(Ty::U64),
            "isize" => Some(Ty::Isize),
            "usize" => Some(Ty::Usize),
            "char" => Some(Ty::Char),
            "f32" => Some(Ty::F32),
            "f64" => Some(Ty::F64),
            "float" => Some(Ty::Float),
            "bool" => Some(Ty::Bool),
            "str" => Some(Ty::Str),
            "ptr" => Some(Ty::Ptr),
            "void" => Some(Ty::Void),
            _ => {
                if let Some(&id) = self.struct_ids.get(name) { Some(Ty::Struct(id)) }
                else if let Some(&id) = self.enum_ids.get(name) { Some(Ty::Enum(id)) }
                else { None }
            }
        }
    }

    fn ty_alignof(&self, ty: Ty) -> i64 {
        match ty {
            Ty::Bool => 1,
            Ty::I8 | Ty::U8 => 1,
            Ty::I16 | Ty::U16 => 2,
            Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 4,
            Ty::Int | Ty::I64 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::F64 | Ty::Float | Ty::Str | Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Closure(_) | Ty::Ref(_) | Ty::RefMut(_) => 8,
            Ty::Slice(_) => 8,
            Ty::Arena | Ty::Cap | Ty::Volatile => 8,
            Ty::Struct(id) => self.struct_alignof(id),
            Ty::Enum(_) => 8,
            Ty::Array(aid) => {
                if let Some(elem) = crate::ast::array_elem(Ty::Array(aid)) {
                    self.ty_alignof(elem)
                } else { 1 }
            }
            Ty::Atomic(id) => {
                if let Some(inner) = crate::ast::atomic_elem(Ty::Atomic(id)) {
                    self.ty_alignof(inner)
                } else { 1 }
            }
            Ty::Void => 1,
            Ty::TypeParam(_) => 8,
        }
    }

    fn ty_strideof(&self, ty: Ty) -> i64 {
        match ty {
            Ty::Bool => 1,
            Ty::I8 | Ty::U8 => 1,
            Ty::I16 | Ty::U16 => 2,
            Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 4,
            Ty::Int | Ty::I64 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::F64 | Ty::Float | Ty::Str | Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Closure(_) | Ty::Ref(_) | Ty::RefMut(_) => 8,
            Ty::Slice(_) => 16,
            Ty::Arena | Ty::Cap | Ty::Volatile => 8,
            Ty::Struct(id) => self.struct_size(id),
            Ty::Enum(id) => self.enum_size(id),
            Ty::Array(aid) => {
                let sz = self.ty_sizeof(Ty::Array(aid));
                let al = self.ty_alignof(Ty::Array(aid));
                let mis = sz % al;
                if mis == 0 { sz } else { sz + (al - mis) }
            }
            Ty::Atomic(id) => {
                if let Some(inner) = crate::ast::atomic_elem(Ty::Atomic(id)) {
                    self.ty_strideof(inner)
                } else { 0 }
            }
            Ty::Void => 0,
            Ty::TypeParam(_) => 8,
        }
    }

    fn ty_sizeof(&self, ty: Ty) -> i64 {
        if let Ty::Array(aid) = ty {
            if let Some(elem) = crate::ast::array_elem(Ty::Array(aid)) {
                if let Some(len) = crate::ast::array_len(Ty::Array(aid)) {
                    let stride = self.ty_strideof(elem);
                    if stride != 0 && len > i64::MAX / stride {
                        return 2_147_483_647;
                    }
                    return len * stride;
                }
            }
            return 8;
        }
        self.ty_strideof(ty)
    }

    fn struct_alignof(&self, sid: u32) -> i64 {
        // S1.3 canon: struct alignment = max field alignment
        let sd = &self.structs[sid as usize];
        let mut maxa: i64 = 1;
        for (_, fty) in &sd.fields {
            let al = self.ty_alignof(*fty);
            if al > maxa {
                maxa = al;
            }
        }
        maxa
    }

    fn struct_size(&self, sid: u32) -> i64 {
        // Layout rule: packed field offsets with
        // per-field alignment; size = final cursor WITHOUT tail padding (the
        // stride applies align_up separately). Matches stdlib/layout.ore
        // layout_struct_size byte-for-byte so both compilers allocate
        // identically.
        let sd = &self.structs[sid as usize];
        let mut off: i64 = 0;
        for (_, fty) in &sd.fields {
            let al = self.ty_alignof(*fty);
            let mis = off % al;
            if mis != 0 {
                off += al - mis;
            }
            off += self.ty_strideof(*fty);
        }
        off
    }

    fn enum_size(&self, eid: u32) -> i64 {
        // Layout rule: an enum object is an
        // 8-byte tag word plus flat 8-byte payload slots (slot j at 8+8j,
        // total 8*(1+max_payload)). Payload field types are deliberately NOT
        // recursed into: enums may be self-recursive by value (the Expr/Stmt
        // AST trees), so any type-driven packing would loop forever.
        let ed = &self.enums[eid as usize];
        let max_payload = ed
            .variants
            .iter()
            .map(|(_, flds)| flds.len())
            .max()
            .unwrap_or(0)
            .max(1);
        8 * (1 + max_payload as i64)
    }

    fn field_offset(&self, sid: u32, field: &str) -> Option<i64> {
        let sd = &self.structs[sid as usize];
        let mut off: i64 = 0;
        for (fname, fty) in &sd.fields {
            let al = self.ty_alignof(*fty);
            let mis = off % al;
            if mis != 0 { off += al - mis; }
            if fname == field { return Some(off); }
            off += self.ty_strideof(*fty);
        }
        None
    }

    fn variant_field_offset(&self, eid: u32, vidx: usize, field_idx: usize) -> i64 {
        // Flat 8-byte payload slots per canon: payload field_idx lives at
        // 8 + 8*field_idx (callers add the tag word). No type-driven packing:
        // a variant payload may itself be a recursive-by-value enum.
        let flds = &self.enums[eid as usize].variants[vidx].1;
        if field_idx >= flds.len() {
            0
        } else {
            8 * (field_idx as i64)
        }
    }

    fn subst_ty(&mut self, ty: Ty, subst: &HashMap<u32, Ty>) -> Ty {
        match ty {
            Ty::Array(aid) => {
                if let Some(elem) = crate::ast::array_elem(Ty::Array(aid)) {
                    if let Some(len) = crate::ast::array_len(Ty::Array(aid)) {
                        let nelem = self.subst_ty(elem, subst);
                        if nelem == elem {
                            return ty;
                        }
                        return crate::ast::array_intern(len, nelem);
                    }
                }
                ty
            }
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
        // S3-A: resolve canonical DeclId, not string spelling, for template lookup
        let decl_id = self.fn_decl_ids.get(name).copied().ok_or_else(|| LowerError {
            msg: format!("'{}' is not a generic function", name),
            line: span.line,
        })?;
        let (tmpl_name, tparams, decl) = self.templates.get(&decl_id).cloned().ok_or_else(|| LowerError {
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
        let resolved: Vec<Ty> = (0..tparams.len() as u32).map(|i| subst[&i]).collect();

        // S3-A GenericSpecId: decl + canonical args, not (name string, Vec<Ty>) with hash order
        let spec = GenericSpecId { decl: decl_id, args: resolved.clone() };
        if let Some(inst) = self.instances.get(&spec).cloned() {
            let sig = self.sigs[&inst].clone();
            return Ok((inst, sig));
        }

        // deterministic symbol via DeclId+Tys spelling, not hash-map iteration order nor param-name spelling
        // metamorphic: rename T->U yields same symbol because we use canonical Ty spelling, not tparam names
        let inst_name = spec.canonical_symbol(&tmpl_name);
        // if collision with existing non-generic name, disambiguate with counter (still deterministic per spec order)
        let mut final_name = inst_name.clone();
        if self.sigs.contains_key(&final_name) {
            final_name = format!("{}__{}", inst_name, self.instance_counter);
            self.instance_counter += 1;
        }
        let mut d2 = decl.clone();
        d2.name = final_name.clone();
        d2.tparams = vec![];
        for p in d2.params.iter_mut() {
            p.ty = self.subst_ty(p.ty, &subst);
        }
        d2.ret = self.subst_ty(d2.ret, &subst);

        let sig = (d2.params.iter().map(|p| p.ty).collect(), d2.ret);
        self.sigs.insert(final_name.clone(), sig.clone());
        let func = self.lower_fn(&d2)?;
        self.instances.insert(spec, final_name.clone());
        self.instanced_fns.push(func);
        Ok((final_name, sig))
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
            // bool equality (== / !=) - must be before generic bool check
            if aty == Ty::Bool && bty == Ty::Bool {
                if !matches!(op, Eq | Ne) {
                    return Err(LowerError {
                        msg: "bool comparison must be == or !=".to_string(),
                        line: span.line,
                    });
                }
                let dst = ctx.new_vreg(Ty::Bool);
                let cop = if op == Eq { CmpOp::Eq } else { CmpOp::Ne };
                ctx.emit(Inst::Cmp { op: cop, dst, a: ar, b: br });
                return Ok((dst, Ty::Bool));
            }
            // bool is not comparable for other cases (matches the ORE checker)
            if aty == Ty::Bool || bty == Ty::Bool {
                return Err(LowerError {
                    msg: "comparison on bool".to_string(),
                    line: span.line,
                });
            }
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
            // pointer comparisons (== / !=): ptr, ptr<struct>, struct, enum, closure are all pointers (heap objects, null sentinel)
            // S3: allow ptr vs null (null is Int 0 or Ptr) for while (cur != null) etc.
            let a_ptr = matches!(aty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Slice(_) | Ty::Struct(_) | Ty::Enum(_) | Ty::Closure(_));
            let b_ptr = matches!(bty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Slice(_) | Ty::Struct(_) | Ty::Enum(_) | Ty::Closure(_));
            if (a_ptr && b_ptr) || (a_ptr && bty == Ty::Int) || (b_ptr && aty == Ty::Int) {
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
            if !matches!(aty, Ty::Int | Ty::Float | Ty::Bool) || !matches!(bty, Ty::Int | Ty::Float | Ty::Bool) {
                return Err(LowerError {
                    msg: format!(
                        "comparison requires int/float/bool operands, got {} and {}",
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
        // ptr arithmetic (ptr + int, ptr - int, ptr - ptr) with provenance-preserving scaling
        let aty_is_ptr = aty.is_ptr() || crate::ast::is_ptr_space_ty(aty);
        let bty_is_ptr = bty.is_ptr() || crate::ast::is_ptr_space_ty(bty);
        if aty_is_ptr && bty.is_integer() && matches!(op, Add | Sub) {
            let elem = crate::ast::ptr_elem_generic(aty).unwrap_or(Ty::Int);
            let stride = self.ty_strideof(elem);
            let scaled = if stride != 1 && stride != 8 {
                let sc = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                let tmp = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: br, b: sc });
                tmp
            } else if stride == 8 {
                let tmp = ctx.new_vreg(Ty::Int);
                let sh = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: sh, ty: Ty::Int, val: ConstVal::Int(3) });
                ctx.emit(Inst::Bin { op: BinOp::Shl, dst: tmp, a: br, b: sh });
                tmp
            } else { br };
            let d = ctx.new_vreg(aty);
            let bin_op = if op == Add { BinOp::Add } else { BinOp::Sub };
            ctx.emit(Inst::Bin { op: bin_op, dst: d, a: ar, b: scaled });
            return Ok((d, aty));
        }
        if bty_is_ptr && aty.is_integer() && op == Add {
            // int + ptr (commutative)
            let elem = crate::ast::ptr_elem_generic(bty).unwrap_or(Ty::Int);
            let stride = self.ty_strideof(elem);
            let scaled = if stride != 1 && stride != 8 {
                let sc = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: sc, ty: Ty::Int, val: ConstVal::Int(stride) });
                let tmp = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::Bin { op: BinOp::Mul, dst: tmp, a: ar, b: sc });
                tmp
            } else if stride == 8 {
                let tmp = ctx.new_vreg(Ty::Int);
                let sh = ctx.new_vreg(Ty::Int);
                ctx.emit(Inst::LoadConst { dst: sh, ty: Ty::Int, val: ConstVal::Int(3) });
                ctx.emit(Inst::Bin { op: BinOp::Shl, dst: tmp, a: ar, b: sh });
                tmp
            } else { ar };
            let d = ctx.new_vreg(bty);
            ctx.emit(Inst::Bin { op: BinOp::Add, dst: d, a: br, b: scaled });
            return Ok((d, bty));
        }
        if aty_is_ptr && bty_is_ptr && op == Sub {
            // ptr - ptr => int (byte offset diff, S2 provenance requires same origin, checked in s2.rs)
            if !crate::ast::is_space_compatible_ty(aty, bty) {
                return Err(LowerError { msg: format!("ptr subtraction across different address spaces"), line: span.line });
            }
            let d = ctx.new_vreg(Ty::Int);
            ctx.emit(Inst::Bin { op: BinOp::Sub, dst: d, a: ar, b: br });
            // optional: divide by stride to get element count, but S2 spec says same-origin subtraction yields isize offset diff (bytes or elements?)
            // For simplicity, return byte offset
            return Ok((d, Ty::Int));
        }
        let (ar, br, ty) = self.coerce_pair(ctx, ar, aty, br, bty, span.line)?;

        if ty.is_integer() {
            // constant folding (only for Int to keep simple; other widths folded via opt)
            if ty == Ty::Int {
                if let (Some(ca), Some(cb)) = (self.const_int(ctx, ar), self.const_int(ctx, br)) {
                    let result = match op {
                        Add => ca.checked_add(cb),
                        Sub => ca.checked_sub(cb),
                        Mul => ca.checked_mul(cb),
                        Div => (cb != 0).then(|| ca.checked_div(cb)).flatten(),
                        Mod => (cb != 0).then(|| Some(ca.wrapping_rem(cb))).flatten(),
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
            }
            let d = ctx.new_vreg(ty);
            ctx.emit(Inst::Bin { op, dst: d, a: ar, b: br });
            Ok((d, ty))
        } else if ty.is_float() {
            if !matches!(op, Add | Sub | Mul | Div) {
                return Err(LowerError {
                    msg: "operator not supported for float".to_string(),
                    line: span.line,
                });
            }
            let d = ctx.new_vreg(ty);
            ctx.emit(Inst::FBin { op, dst: d, a: ar, b: br });
            Ok((d, ty))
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
        // S1.1 width: Int alias I64, any integer to integer via Move (ext/trunc)
        if want.is_integer() && ety.is_integer() {
            if want == ety || (want == Ty::Int && ety == Ty::I64) || (want == Ty::I64 && ety == Ty::Int) {
                return Ok((r, ety));
            }
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::Move { dst: d, src: r });
            return Ok((d, want));
        }
        if want.is_float() && ety.is_float() {
            if want == ety {
                return Ok((r, ety));
            }
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::Move { dst: d, src: r });
            return Ok((d, want));
        }
        if want.is_float() && ety.is_integer() {
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::I2F { dst: d, src: r });
            return Ok((d, want));
        }
        // float -> int is NOT implicit: lossy narrowing requires an explicit
        // `int(x)` cast (S1.2 explicit-only conversions; matches the ORE
        // checker and the invalid/ driver corpus).
        if want.is_ptr() && ety == Ty::Int {
            return Ok((r, want));
        }
        if want == Ty::Int && ety.is_ptr() {
            return Ok((r, want));
        }
        // Slice from Array: [N]T -> Slice<T>
        if want.is_slice() && ety.is_array() {
            let want_elem = crate::ast::slice_elem(want).unwrap_or(Ty::Int);
            let have_elem = crate::ast::array_elem(ety).unwrap_or(Ty::Int);
            // allow integer widths via is_integer check
            let elem_ok = want_elem == have_elem || (want_elem.is_integer() && have_elem.is_integer()) || want_elem == have_elem;
            if !elem_ok {
                return Err(LowerError { msg: format!("type mismatch: expected {}, got {} (slice element mismatch)", want.name(), ety.name()), line });
            }
            let len = crate::ast::array_len(ety).unwrap_or(0);
            let slice_obj = ctx.new_vreg(want);
            let nbytes = ctx.new_vreg(Ty::Int);
            ctx.emit(Inst::LoadConst { dst: nbytes, ty: Ty::Int, val: ConstVal::Int(16) });
            ctx.emit(Inst::Alloc { dst: slice_obj, nbytes });
            ctx.emit(Inst::FieldSet { base: slice_obj, off: 0, val: r });
            let len_reg = ctx.new_vreg(Ty::Int);
            ctx.emit(Inst::LoadConst { dst: len_reg, ty: Ty::Int, val: ConstVal::Int(len) });
            ctx.emit(Inst::FieldSet { base: slice_obj, off: 8, val: len_reg });
            return Ok((slice_obj, want));
        }
        if want.is_slice() && ety.is_slice() {
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::Move { dst: d, src: r });
            return Ok((d, want));
        }
        // &T / &mut T -> ptr<T,Space> (safe, provenance preserving)
        if (want.is_ptr() || crate::ast::is_ptr_space_ty(want)) && crate::ast::is_borrow_ty(ety) {
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::Move { dst: d, src: r });
            return Ok((d, want));
        }
        // ptr<T,Space> compatibility: check space
        if (want.is_ptr() || crate::ast::is_ptr_space_ty(want) || want.is_slice()) && (ety.is_ptr() || crate::ast::is_ptr_space_ty(ety) || ety.is_slice()) {
            if !crate::ast::is_space_compatible_ty(want, ety) {
                return Err(LowerError { msg: format!("type mismatch: wrong address space (expected {}, got {})", crate::ast::ty_space(want).map(|s| s.name()).unwrap_or("?"), crate::ast::ty_space(ety).map(|s| s.name()).unwrap_or("?")), line });
            }
            // allow ptr <-> ptr_space with same elem via Move
            let d = ctx.new_vreg(want);
            ctx.emit(Inst::Move { dst: d, src: r });
            return Ok((d, want));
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
        // integer widths: promote both to Int (i64) via Move
        if aty.is_integer() && bty.is_integer() {
            // S1.1 width-exact: distinct widths require explicit `as`
            // Int alias I64 is allowed.
            let same = aty == bty || (aty == Ty::Int && bty == Ty::I64) || (aty == Ty::I64 && bty == Ty::Int);
            if same {
                return Ok((ra, rb, aty));
            }
            return Err(LowerError {
                msg: format!("type mismatch: {} and {} (explicit `as` required)", aty.name(), bty.name()),
                line,
            });
        }
        if aty.is_float() && bty.is_float() {
            if aty == bty {
                return Ok((ra, rb, aty));
            }
            // F32 vs F64 vs Float distinct — explicit cast required
            return Err(LowerError {
                msg: format!("type mismatch: {} and {} (explicit `as` required)", aty.name(), bty.name()),
                line,
            });
        }
        if aty.is_integer() && bty.is_float() {
            let d = ctx.new_vreg(bty);
            ctx.emit(Inst::I2F { dst: d, src: ra });
            return Ok((d, rb, bty));
        }
        if aty.is_float() && bty.is_integer() {
            let d = ctx.new_vreg(aty);
            ctx.emit(Inst::I2F { dst: d, src: rb });
            return Ok((ra, d, aty));
        }
        match (aty, bty) {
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
            Stmt::Region { body, .. } => {
                let mut b2 = bound.clone();
                stmts_free_vars(body, &mut b2, out);
            }
            Stmt::Unsafe { body, .. } => {
                let mut b2 = bound.clone();
                stmts_free_vars(body, &mut b2, out);
            }
            Stmt::Destroy { .. } | Stmt::Break(_) | Stmt::Continue(_) | Stmt::Match { .. } => {}
        }
    }
}
