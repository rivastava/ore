// Reference IR interpreter.
//
// A deliberately boring, explicit-stack executor for ORE's IR. Its purpose is
// to be an independent semantic oracle: it must agree with the native binaries
// on what a program *means*, so that a disagreement pins the fault on either
// the optimizer (interp O0 vs interp O2 differ) or the backend (interp O2 vs
// native O2 differ).
//
// Correctness over speed. No host recursion for calls (explicit frame stack),
// an execution step budget, and an instruction-level failure taxonomy.

use crate::ast::{BinOp, Ty, UnOp};
use crate::ir::{ConstVal, Function, Inst, Program as IrProgram};
use std::collections::HashMap;

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Int(i64),
    Float(f64),
    Bool(bool),
    Str(String),
    Ptr(u64), // heap slot index; 0 = null
    Closure { name: String, env: u64 },
}

impl Value {
    fn is_truthy(&self) -> bool {
        match self {
            Value::Int(v) => *v != 0,
            Value::Bool(v) => *v,
            Value::Ptr(v) => *v != 0,
            Value::Float(v) => *v != 0.0,
            _ => false,
        }
    }
    // int-backed values (bool/ptr/closure/int) compare as i64; this mirrors
    // the register-level semantics where these all live in GP registers.
    fn as_int_backed(&self) -> Option<i64> {
        match self {
            Value::Int(v) => Some(*v),
            Value::Bool(v) => Some(if *v { 1 } else { 0 }),
            Value::Ptr(v) => Some(*v as i64),
            Value::Closure { .. } => Some(0),
            _ => None,
        }
    }
    fn type_name(&self) -> &'static str {
        match self {
            Value::Int(_) => "int",
            Value::Float(_) => "float",
            Value::Bool(_) => "bool",
            Value::Str(_) => "str",
            Value::Ptr(_) => "ptr",
            Value::Closure { .. } => "closure",
        }
    }
}

fn ty_bytes(ty: Ty) -> usize {
    match ty {
        Ty::I8 | Ty::U8 => 1,
        Ty::I16 | Ty::U16 => 2,
        Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 4,
        Ty::Bool => 1,
        _ => 8,
    }
}
fn write_value_at(heap: &mut Vec<u8>, off: usize, val: &Value, ty: Ty) {
    let n = ty_bytes(ty);
    if heap.len() < off + n {
        heap.resize(off + n, 0);
    }
    // zero the region first for partial writes
    for i in 0..n { heap[off+i] = 0; }
    match (val, ty) {
        (Value::Int(v), Ty::I8) => { heap[off] = *v as i8 as u8; },
        (Value::Int(v), Ty::U8) => { heap[off] = *v as u8; },
        (Value::Int(v), Ty::I16) => { let b = (*v as i16).to_le_bytes(); heap[off..off+2].copy_from_slice(&b); },
        (Value::Int(v), Ty::U16) => { let b = (*v as u16).to_le_bytes(); heap[off..off+2].copy_from_slice(&b); },
        (Value::Int(v), Ty::I32) => { let b = (*v as i32).to_le_bytes(); heap[off..off+4].copy_from_slice(&b); },
        (Value::Int(v), Ty::U32) | (Value::Int(v), Ty::Char) => { let b = (*v as u32).to_le_bytes(); heap[off..off+4].copy_from_slice(&b); },
        (Value::Int(v), _) => { let b = v.to_le_bytes(); heap[off..off+8].copy_from_slice(&b); },
        (Value::Float(f), Ty::F32) => { let b = (*f as f32).to_bits().to_le_bytes(); heap[off..off+4].copy_from_slice(&b); },
        (Value::Float(f), _) => { let b = f.to_bits().to_le_bytes(); heap[off..off+8].copy_from_slice(&b); },
        (Value::Bool(b), _) => { heap[off] = if *b {1} else {0}; },
        (Value::Ptr(p), _) => { let b = (*p as i64).to_le_bytes(); heap[off..off+8].copy_from_slice(&b); },
        (Value::Closure { .. }, _) => { let b = 0i64.to_le_bytes(); heap[off..off+8].copy_from_slice(&b); },
        (Value::Str(s), _) => { let b = s.len() as i64; let bb = b.to_le_bytes(); heap[off..off+8].copy_from_slice(&bb); },
        _ => {}
    }
}
fn read_value_at(heap: &[u8], off: usize, ty: Ty) -> Value {
    if off >= heap.len() { return Value::Int(0); }
    let n = ty_bytes(ty);
    if off + n > heap.len() { return Value::Int(0); }
    match ty {
        Ty::I8 => { let v = heap[off] as i8 as i64; Value::Int(v) },
        Ty::U8 => { Value::Int(heap[off] as i64) },
        Ty::I16 => { let v = i16::from_le_bytes([heap[off], heap[off+1]]) as i64; Value::Int(v) },
        Ty::U16 => { let v = u16::from_le_bytes([heap[off], heap[off+1]]) as i64; Value::Int(v as i64) },
        Ty::I32 => { let v = i32::from_le_bytes([heap[off], heap[off+1], heap[off+2], heap[off+3]]) as i64; Value::Int(v as i64) },
        Ty::U32 | Ty::Char => { let v = u32::from_le_bytes([heap[off], heap[off+1], heap[off+2], heap[off+3]]) as i64; Value::Int(v) },
        Ty::F32 => { let bits = u32::from_le_bytes([heap[off], heap[off+1], heap[off+2], heap[off+3]]); Value::Float(f32::from_bits(bits) as f64) },
        Ty::F64 | Ty::Float => { let bits = u64::from_le_bytes([heap[off], heap[off+1], heap[off+2], heap[off+3], heap[off+4], heap[off+5], heap[off+6], heap[off+7]]); Value::Float(f64::from_bits(bits)) },
        Ty::Bool => { Value::Bool(heap[off] != 0) },
        _ => {
            if off + 8 > heap.len() { return Value::Int(0); }
            let v = i64::from_le_bytes([heap[off], heap[off+1], heap[off+2], heap[off+3], heap[off+4], heap[off+5], heap[off+6], heap[off+7]]);
            // try to preserve Ptr vs Int distinction: if ty is pointer-like, return Ptr
            if matches!(ty, Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::Struct(_) | Ty::Enum(_) | Ty::Closure(_) | Ty::Array(_)) {
                Value::Ptr(v as u64)
            } else {
                Value::Int(v)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum InterpOutcome {
    // normal return of `main`
    Returned(Option<Value>),
    // a trap (div by zero, index out of bounds, ...) with a message
    Trap(String),
    // the step budget was exhausted (likely an infinite loop)
    Timeout,
    // the IR could not be executed (unsupported construct, internal error)
    Invalid(String),
}

struct Frame {
    fi: usize,
    block: usize,
    pc: usize,
    vregs: Vec<Value>,
}

pub struct Interp<'a> {
    prog: &'a IrProgram,
    frames: Vec<Frame>,
    // for each active call, the (caller frame idx, dst vreg) to resume on return
    rets: Vec<(usize, Option<u32>)>,
    heap: Vec<u8>,
    steps: u64,
    max_steps: u64,
    pub output: String,
    fn_index: HashMap<String, usize>,
}

pub fn interpret(prog: &IrProgram) -> InterpOutcome {
    interpret_with_budget(prog, default_budget())
}

// Run the interpreter and return both the outcome and the captured stdout.
pub fn interpret_full(prog: &IrProgram) -> (InterpOutcome, String) {
    let mut fn_index = HashMap::new();
    for (i, f) in prog.functions.iter().enumerate() {
        fn_index.insert(f.name.clone(), i);
    }
    let entry = match fn_index.get("main") {
        Some(&i) => i,
        None => return (InterpOutcome::Invalid("no main function".into()), String::new()),
    };
    let mut interp = Interp {
        prog,
        frames: Vec::new(),
        rets: Vec::new(),
        heap: Vec::new(),
        steps: 0,
        max_steps: default_budget(),
        output: String::new(),
        fn_index,
    };
    interp.push_frame(entry, &[]);
    let out = interp.run();
    (out, interp.output)
}

pub fn default_budget() -> u64 {
    std::env::var("ORE_INTERP_MAX_STEPS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(50_000_000)
}

pub fn interpret_with_budget(prog: &IrProgram, max_steps: u64) -> InterpOutcome {
    let mut fn_index = HashMap::new();
    for (i, f) in prog.functions.iter().enumerate() {
        fn_index.insert(f.name.clone(), i);
    }
    let entry = match fn_index.get("main") {
        Some(&i) => i,
        None => return InterpOutcome::Invalid("no main function".into()),
    };
    let mut interp = Interp {
        prog,
        frames: Vec::new(),
        rets: Vec::new(),
        heap: Vec::new(),
        steps: 0,
        max_steps,
        output: String::new(),
        fn_index,
    };
    interp.push_frame(entry, &[]);
    interp.run()
}

impl<'a> Interp<'a> {
    fn push_frame(&mut self, fi: usize, args: &[Value]) {
        let f = &self.prog.functions[fi];
        let mut vregs = vec![Value::Ptr(0); f.n_vregs as usize];
        for (p, a) in f.params.iter().zip(args.iter()) {
            let idx = p.2 as usize;
            if idx < vregs.len() {
                vregs[idx] = a.clone();
            }
        }
        self.frames.push(Frame { fi, block: 0, pc: 0, vregs });
    }

    fn step_fail(&self, msg: String) -> InterpOutcome {
        let f = &self.prog.functions[self.frames.last().unwrap().fi];
        InterpOutcome::Trap(format!("{} @{} bb{}:{}", msg, f.name,
                                    self.frames.last().unwrap().block, self.frames.last().unwrap().pc))
    }

    fn run(&mut self) -> InterpOutcome {
        while let Some(fi) = self.frames.len().checked_sub(1) {
            // borrow the frame immutably for the instruction
            let inst;
            let cur_fi;
            let block;
            let pc;
            {
                let fr = &self.frames[fi];
                cur_fi = fr.fi;
                block = fr.block;
                pc = fr.pc;
                let blk = &self.prog.functions[cur_fi].blocks[block];
                if pc >= blk.insts.len() {
                    // fall through to next block
                    if block + 1 < self.prog.functions[cur_fi].blocks.len() {
                        self.frames[fi].block += 1;
                        self.frames[fi].pc = 0;
                        continue;
                    }
                    return InterpOutcome::Invalid(format!(
                        "{}: fell off the end of the function", self.prog.functions[cur_fi].name));
                }
                inst = blk.insts[pc].clone();
            }
            self.steps += 1;
            if self.steps > self.max_steps {
                return InterpOutcome::Timeout;
            }
            let _ = (cur_fi, block);
            // ---- execute ----
            match &inst {
                Inst::Nop => self.frames[fi].pc += 1,
                Inst::Move { dst, src } => {
                    let v = self.frames[fi].vregs[*src as usize].clone();
                    self.frames[fi].vregs[*dst as usize] = v;
                    self.frames[fi].pc += 1;
                }
                Inst::LoadConst { dst, val, .. } => {
                    let v = match val {
                        ConstVal::Int(v) => Value::Int(*v),
                        ConstVal::Float(v) => Value::Float(f64::from_bits(*v)),
                        ConstVal::Bool(v) => Value::Bool(*v),
                        ConstVal::Str(s) => Value::Str(s.clone()),
                    };
                    self.frames[fi].vregs[*dst as usize] = v;
                    self.frames[fi].pc += 1;
                }
                Inst::Bin { op, dst, a, b } => {
                    let mut va = self.frames[fi].vregs[*a as usize].clone();
                    let mut vb = self.frames[fi].vregs[*b as usize].clone();
                    // Native binops run on raw GP registers, where bools are
                    // 0/1 ints (e.g. `(x == y) & 3`). Normalize so the
                    // interpreter agrees with the backend.
                    if let Value::Bool(x) = va {
                        va = Value::Int(if x { 1 } else { 0 });
                    }
                    if let Value::Bool(y) = vb {
                        vb = Value::Int(if y { 1 } else { 0 });
                    }
                    let (ta, tb) = (va.type_name(), vb.type_name());
                    // pointer arithmetic for fixed arrays / struct field addresses (byte offset) must be handled before int cases
                    let is_ptr_add = matches!(&va, Value::Ptr(_)) && matches!(&vb, Value::Int(_)) && *op == BinOp::Add;
                    let is_ptr_add_rev = matches!(&va, Value::Int(_)) && matches!(&vb, Value::Ptr(_)) && *op == BinOp::Add;
                    let is_ptr_sub = matches!(&va, Value::Ptr(_)) && matches!(&vb, Value::Int(_)) && *op == BinOp::Sub;
                    if is_ptr_add || is_ptr_add_rev || is_ptr_sub {
                        let res = match (&va, &vb) {
                            (Value::Ptr(p), Value::Int(off)) if *op == BinOp::Add => (*p as i64).wrapping_add(*off) as u64,
                            (Value::Int(off), Value::Ptr(p)) if *op == BinOp::Add => (*p as i64).wrapping_add(*off) as u64,
                            (Value::Ptr(p), Value::Int(off)) if *op == BinOp::Sub => (*p as i64).wrapping_sub(*off) as u64,
                            _ => 0,
                        };
                        self.frames[fi].vregs[*dst as usize] = Value::Ptr(res);
                        self.frames[fi].pc += 1;
                    } else {
                    match (va, vb) {
                        (Value::Int(x), Value::Int(y)) => {
                            let r = match op {
                                BinOp::Add => Value::Int(x.wrapping_add(y)),
                                BinOp::Sub => Value::Int(x.wrapping_sub(y)),
                                BinOp::Mul => Value::Int(x.wrapping_mul(y)),
                                BinOp::Div => {
                                    // ORE semantics (interp.ore + s0_semantics.ore, S0-gated):
                                    // integer division is branch-free sdiv: x/0 == 0,
                                    // INT64_MIN/-1 == INT64_MIN. Never a trap.
                                    if y == 0 {
                                        Value::Int(0)
                                    } else {
                                        Value::Int(x.wrapping_div(y))
                                    }
                                }
                                BinOp::Mod => {
                                    // Truncation identity a-(a/b)*b with a/0==0
                                    // gives a%0 == a. Never a trap.
                                    if y == 0 {
                                        Value::Int(x)
                                    } else {
                                        Value::Int(x.wrapping_rem(y))
                                    }
                                }
                                BinOp::BitAnd => Value::Int(x & y),
                                BinOp::BitOr => Value::Int(x | y),
                                BinOp::BitXor => Value::Int(x ^ y),
                                BinOp::Shl => Value::Int(x.wrapping_shl(y as u32)),
                                BinOp::Shr => Value::Int(x.wrapping_shr(y as u32)),
                                BinOp::And => Value::Bool(x != 0 && y != 0),
                                BinOp::Or => Value::Bool(x != 0 || y != 0),
                                BinOp::Eq => Value::Bool(x == y),
                                BinOp::Ne => Value::Bool(x != y),
                                BinOp::Lt => Value::Bool(x < y),
                                BinOp::Le => Value::Bool(x <= y),
                                BinOp::Gt => Value::Bool(x > y),
                                BinOp::Ge => Value::Bool(x >= y),
                            };
                            self.frames[fi].vregs[*dst as usize] = r;
                            self.frames[fi].pc += 1;
                        }
                        (Value::Float(x), Value::Float(y)) => {
                            let r = match op {
                                BinOp::Add => Value::Float(x + y),
                                BinOp::Sub => Value::Float(x - y),
                                BinOp::Mul => Value::Float(x * y),
                                BinOp::Div => {
                                    // ORE float semantics are IEEE non-trapping
                                    // (interp.ore ip_f64_div_bits; AArch64 fdiv
                                    // never traps): x/0 -> +/-Inf, 0/0 -> NaN.
                                    Value::Float(x / y)
                                }
                                BinOp::Eq => Value::Bool(x == y),
                                BinOp::Ne => Value::Bool(x != y),
                                BinOp::Lt => Value::Bool(x < y),
                                BinOp::Le => Value::Bool(x <= y),
                                BinOp::Gt => Value::Bool(x > y),
                                BinOp::Ge => Value::Bool(x >= y),
                                _ => return self.step_fail(format!("invalid float op {:?}", op)),
                            };
                            self.frames[fi].vregs[*dst as usize] = r;
                            self.frames[fi].pc += 1;
                        }
                        _ => {
                            return self.step_fail(format!(
                                "Bin on incompatible operands {} and {}",
                                ta, tb))
                        }
                    }
                    } // close else
                }
                Inst::FBin { op, dst, a, b } => {
                    let (va, vb) = (self.frames[fi].vregs[*a as usize].clone(),
                                    self.frames[fi].vregs[*b as usize].clone());
                    match (va, vb) {
                        (Value::Float(x), Value::Float(y)) => {
                            let r = match op {
                                BinOp::Add => Value::Float(x + y),
                                BinOp::Sub => Value::Float(x - y),
                                BinOp::Mul => Value::Float(x * y),
                                BinOp::Div => {
                                    // ORE float semantics are IEEE non-trapping
                                    // (interp.ore ip_f32_div_bits; AArch64 fdiv
                                    // never traps): x/0 -> +/-Inf, 0/0 -> NaN.
                                    Value::Float(x / y)
                                }
                                _ => return self.step_fail(format!("invalid FBin op {:?}", op)),
                            };
                            self.frames[fi].vregs[*dst as usize] = r;
                            self.frames[fi].pc += 1;
                        }
                        _ => return self.step_fail("FBin on non-float operands".into()),
                    }
                }
                Inst::Cmp { op, dst, a, b } => {
                    let va = self.frames[fi].vregs[*a as usize].clone();
                    let vb = self.frames[fi].vregs[*b as usize].clone();
                    let r = match (&va, &vb) {
                        (Value::Int(x), Value::Int(y)) => match op {
                            crate::ir::CmpOp::Eq => x == y,
                            crate::ir::CmpOp::Ne => x != y,
                            crate::ir::CmpOp::Lt => x < y,
                            crate::ir::CmpOp::Le => x <= y,
                            crate::ir::CmpOp::Gt => x > y,
                            crate::ir::CmpOp::Ge => x >= y,
                        },
                        (Value::Float(x), Value::Float(y)) => match op {
                            crate::ir::CmpOp::Eq => x == y,
                            crate::ir::CmpOp::Ne => x != y,
                            crate::ir::CmpOp::Lt => x < y,
                            crate::ir::CmpOp::Le => x <= y,
                            crate::ir::CmpOp::Gt => x > y,
                            crate::ir::CmpOp::Ge => x >= y,
                        },
                        (Value::Str(x), Value::Str(y)) => match op {
                            crate::ir::CmpOp::Eq => x == y,
                            crate::ir::CmpOp::Ne => x != y,
                            _ => return self.step_fail("str ordering comparison".into()),
                        },
                        _ => {
                            // int-backed cross-comparison (bool/ptr/closure vs int)
                            let (ix, iy) = match (va.as_int_backed(), vb.as_int_backed()) {
                                (Some(x), Some(y)) => (x, y),
                                _ => {
                                    return self.step_fail(format!(
                                        "Cmp on incompatible operands {} and {}",
                                        va.type_name(), vb.type_name()))
                                }
                            };
                            match op {
                                crate::ir::CmpOp::Eq => ix == iy,
                                crate::ir::CmpOp::Ne => ix != iy,
                                crate::ir::CmpOp::Lt => ix < iy,
                                crate::ir::CmpOp::Le => ix <= iy,
                                crate::ir::CmpOp::Gt => ix > iy,
                                crate::ir::CmpOp::Ge => ix >= iy,
                            }
                        }
                    };
                    self.frames[fi].vregs[*dst as usize] = Value::Bool(r);
                    self.frames[fi].pc += 1;
                }
                Inst::I2F { dst, src } => {
                    let v = self.frames[fi].vregs[*src as usize].clone();
                    match v {
                        Value::Int(x) => { self.frames[fi].vregs[*dst as usize] = Value::Float(x as f64); }
                        _ => return self.step_fail("I2F on non-int".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::F2I { dst, src } => {
                    let v = self.frames[fi].vregs[*src as usize].clone();
                    match v {
                        Value::Float(x) => { self.frames[fi].vregs[*dst as usize] = Value::Int(x as i64); }
                        _ => return self.step_fail("F2I on non-float".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::Un { op, dst, src } => {
                    let v = self.frames[fi].vregs[*src as usize].clone();
                    let r = match (op, &v) {
                        (UnOp::Neg, Value::Int(x)) => Value::Int(x.wrapping_neg()),
                        (UnOp::Neg, Value::Float(x)) => Value::Float(-x),
                        (UnOp::Not, Value::Bool(x)) => Value::Bool(!x),
                        (UnOp::BitNot, Value::Int(x)) => Value::Int(!x),
                        _ => return self.step_fail(format!("Un {:?} on {}", op, v.type_name())),
                    };
                    self.frames[fi].vregs[*dst as usize] = r;
                    self.frames[fi].pc += 1;
                }
                Inst::Alloc { dst, nbytes } => {
                    let n = self.frames[fi].vregs[*nbytes as usize].clone();
                    let nb = match n {
                        Value::Int(b) => {
                            if b < 0 {
                                return self.step_fail("Alloc with negative size".into());
                            }
                            if (b as u64) > self.max_steps / 2 {
                                return self.step_fail(format!("Alloc size {} exceeds interpreter heap budget", b));
                            }
                            b as usize
                        }
                        _ => return self.step_fail("Alloc with non-int size".into()),
                    };
                    let base = self.heap.len();
                    self.heap.resize(base + nb, 0);
                    self.frames[fi].vregs[*dst as usize] = Value::Ptr(base as u64);
                    self.frames[fi].pc += 1;
                }
                Inst::ArrGet { dst, base, idx } => {
                    let b = self.frames[fi].vregs[*base as usize].clone();
                    let i = self.frames[fi].vregs[*idx as usize].clone();
                    match (b, i) {
                        (Value::Ptr(bp), Value::Int(ix)) => {
                            let off = bp as usize + (ix as usize)*8;
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(dst).copied().unwrap_or(Ty::Int);
                            if off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail(format!("array index {} out of bounds", ix));
                            }
                            let v = read_value_at(&self.heap, off, ty);
                            self.frames[fi].vregs[*dst as usize] = v;
                        }
                        _ => return self.step_fail("ArrGet with bad operands".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::ArrSet { base, idx, val } => {
                    let b = self.frames[fi].vregs[*base as usize].clone();
                    let i = self.frames[fi].vregs[*idx as usize].clone();
                    let v = self.frames[fi].vregs[*val as usize].clone();
                    match (b, i) {
                        (Value::Ptr(bp), Value::Int(ix)) => {
                            let off = bp as usize + (ix as usize)*8;
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(val).copied().unwrap_or(Ty::Int);
                            if off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail(format!("array index {} out of bounds", ix));
                            }
                            write_value_at(&mut self.heap, off, &v, ty);
                        }
                        _ => return self.step_fail("ArrSet with bad operands".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::FieldGet { dst, base, off } => {
                    let b = self.frames[fi].vregs[*base as usize].clone();
                    match b {
                        Value::Ptr(bp) => {
                            let byte_off = bp as usize + *off as usize;
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(dst).copied().unwrap_or(Ty::Int);
                            if byte_off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail(format!("field read out of bounds off {}", off));
                            }
                            let v = read_value_at(&self.heap, byte_off, ty);
                            self.frames[fi].vregs[*dst as usize] = v;
                        }
                        _ => return self.step_fail("FieldGet on non-ptr".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::FieldSet { base, off, val } => {
                    let b = self.frames[fi].vregs[*base as usize].clone();
                    let v = self.frames[fi].vregs[*val as usize].clone();
                    match b {
                        Value::Ptr(bp) => {
                            let byte_off = bp as usize + *off as usize;
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(val).copied().unwrap_or(Ty::Int);
                            if byte_off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail(format!("field write out of bounds off {}", off));
                            }
                            write_value_at(&mut self.heap, byte_off, &v, ty);
                        }
                        _ => return self.step_fail("FieldSet on non-ptr".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::MkBox { dst, val } => {
                    let v = self.frames[fi].vregs[*val as usize].clone();
                    let ty = self.prog.functions[cur_fi].vreg_ty.get(val).copied().unwrap_or(Ty::Int);
                    let base = self.heap.len();
                    let need = ty_bytes(ty).max(8);
                    self.heap.resize(base + need, 0);
                    write_value_at(&mut self.heap, base, &v, ty);
                    self.frames[fi].vregs[*dst as usize] = Value::Ptr(base as u64);
                    self.frames[fi].pc += 1;
                }
                Inst::BoxLoad { dst, bptr } => {
                    let b = self.frames[fi].vregs[*bptr as usize].clone();
                    match b {
                        Value::Ptr(bp) => {
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(dst).copied().unwrap_or(Ty::Int);
                            let off = bp as usize;
                            if off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail("box read out of bounds".into());
                            }
                            let v = read_value_at(&self.heap, off, ty);
                            self.frames[fi].vregs[*dst as usize] = v;
                        }
                        _ => return self.step_fail("BoxLoad on non-ptr".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::BoxStore { bptr, val } => {
                    let b = self.frames[fi].vregs[*bptr as usize].clone();
                    let v = self.frames[fi].vregs[*val as usize].clone();
                    match b {
                        Value::Ptr(bp) => {
                            let ty = self.prog.functions[cur_fi].vreg_ty.get(val).copied().unwrap_or(Ty::Int);
                            let off = bp as usize;
                            if off + ty_bytes(ty) > self.heap.len() {
                                return self.step_fail("box write out of bounds".into());
                            }
                            write_value_at(&mut self.heap, off, &v, ty);
                        }
                        _ => return self.step_fail("BoxStore on non-ptr".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::MkClosure { dst, fn_name, env } => {
                    let e = self.frames[fi].vregs[*env as usize].clone();
                    let envp = match e {
                        Value::Ptr(p) => p,
                        _ => return self.step_fail("MkClosure env not a ptr".into()),
                    };
                    self.frames[fi].vregs[*dst as usize] =
                        Value::Closure { name: fn_name.clone(), env: envp };
                    self.frames[fi].pc += 1;
                }
                Inst::Call { dst, name, args } => {
                    let argvs = args.iter()
                        .map(|a| self.frames[fi].vregs[*a as usize].clone())
                        .collect::<Vec<_>>();
                    // extern C builtins the corpus uses (via extern fn)
                    if let Some(result) = self.extern_call(name, &argvs) {
                        if let Some(d) = dst {
                            self.frames[fi].vregs[*d as usize] = result;
                        }
                        self.frames[fi].pc += 1;
                        continue;
                    }
                    let callee = match self.fn_index.get(name) {
                        Some(&i) => i,
                        None => return self.step_fail(format!("call to unknown function '{}'", name)),
                    };
                    let parent = fi;
                    self.rets.push((parent, *dst));
                    self.push_frame(callee, &argvs);
                }
                Inst::ClosureCall { dst, clos, args, .. } => {
                    let c = self.frames[fi].vregs[*clos as usize].clone();
                    let (name, env) = match c {
                        Value::Closure { name, env } => (name, env),
                        _ => return self.step_fail("ClosureCall on non-closure".into()),
                    };
                    let callee = match self.fn_index.get(&name) {
                        Some(&i) => i,
                        None => return self.step_fail(format!("call to unknown closure fn '{}'", name)),
                    };
                    let mut argvs = args.iter()
                        .map(|a| self.frames[fi].vregs[*a as usize].clone())
                        .collect::<Vec<_>>();
                    argvs.insert(0, Value::Ptr(env)); // env is the hidden first param
                    let parent = fi;
                    self.rets.push((parent, *dst));
                    self.push_frame(callee, &argvs);
                }
                Inst::Print { arg, ty } => {
                    let v = self.frames[fi].vregs[*arg as usize].clone();
                    self.emit_print(&v, *ty);
                    self.frames[fi].pc += 1;
                }
                Inst::StrLen { dst, s } => {
                    let v = self.frames[fi].vregs[*s as usize].clone();
                    match v {
                        Value::Str(x) => { self.frames[fi].vregs[*dst as usize] = Value::Int(x.len() as i64); }
                        _ => return self.step_fail("StrLen on non-str".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::StrCode { dst, s, idx } => {
                    let v = self.frames[fi].vregs[*s as usize].clone();
                    let i = self.frames[fi].vregs[*idx as usize].clone();
                    match (v, i) {
                        (Value::Str(x), Value::Int(ix)) => {
                            // native is an unchecked ldrb: index == len reads the
                            // NUL terminator (0); beyond that is undefined, so trap
                            if ix < 0 || ix as usize > x.len() {
                                return self.step_fail(format!("str index {} out of bounds", ix));
                            }
                            let byte = if ix as usize == x.len() {
                                0
                            } else {
                                x.as_bytes()[ix as usize]
                            };
                            self.frames[fi].vregs[*dst as usize] = Value::Int(byte as i64);
                        }
                        _ => return self.step_fail("StrCode with bad operands".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::StrEq { dst, a, b } => {
                    let va = self.frames[fi].vregs[*a as usize].clone();
                    let vb = self.frames[fi].vregs[*b as usize].clone();
                    match (va, vb) {
                        (Value::Str(x), Value::Str(y)) => {
                            self.frames[fi].vregs[*dst as usize] = Value::Bool(x == y);
                        }
                        _ => return self.step_fail("StrEq on non-str".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::StrSlice { dst, s, a, b } => {
                    let vs = self.frames[fi].vregs[*s as usize].clone();
                    let va = self.frames[fi].vregs[*a as usize].clone();
                    let vb = self.frames[fi].vregs[*b as usize].clone();
                    match (vs, va, vb) {
                        (Value::Str(x), Value::Int(ia), Value::Int(ib)) => {
                            if ia < 0 || ib < ia || ib as usize > x.len() {
                                return self.step_fail(format!("slice {}..{} out of bounds", ia, ib));
                            }
                            self.frames[fi].vregs[*dst as usize] =
                                Value::Str(x[ia as usize..ib as usize].to_string());
                        }
                        _ => return self.step_fail("StrSlice with bad operands".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::StrCat { dst, a, b } => {
                    let va = self.frames[fi].vregs[*a as usize].clone();
                    let vb = self.frames[fi].vregs[*b as usize].clone();
                    match (va, vb) {
                        (Value::Str(x), Value::Str(y)) => {
                            self.frames[fi].vregs[*dst as usize] = Value::Str(format!("{x}{y}"));
                        }
                        _ => return self.step_fail("StrCat on non-str".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::ItoA { dst, v } => {
                    let vv = self.frames[fi].vregs[*v as usize].clone();
                    match vv {
                        Value::Int(x) => {
                            self.frames[fi].vregs[*dst as usize] = Value::Str(x.to_string());
                        }
                        _ => return self.step_fail("ItoA on non-int".into()),
                    }
                    self.frames[fi].pc += 1;
                }
                Inst::Ret { val, .. } => {
                    let v = val.map(|v| self.frames[fi].vregs[v as usize].clone());
                    self.frames.pop();
                    if let Some((parent, dst)) = self.rets.pop() {
                        if let Some(d) = dst {
                            self.frames[parent].vregs[d as usize] = v.unwrap_or(Value::Ptr(0));
                        }
                        self.frames[parent].pc += 1; // resume after the call
                    } else {
                        return InterpOutcome::Returned(v);
                    }
                }
                Inst::Jump { target } => {
                    self.frames[fi].block = *target as usize;
                    self.frames[fi].pc = 0;
                }
                Inst::BrZero { cond, target } => {
                    let c = self.frames[fi].vregs[*cond as usize].clone();
                    if !c.is_truthy() {
                        self.frames[fi].block = *target as usize;
                        self.frames[fi].pc = 0;
                    } else {
                        self.frames[fi].pc += 1;
                    }
                }
                Inst::BrNotZero { cond, target } => {
                    let c = self.frames[fi].vregs[*cond as usize].clone();
                    if c.is_truthy() {
                        self.frames[fi].block = *target as usize;
                        self.frames[fi].pc = 0;
                    } else {
                        self.frames[fi].pc += 1;
                    }
                }
                Inst::BrCmp { op, a, b, target, invert } => {
                    let va = self.frames[fi].vregs[*a as usize].clone();
                    let vb = self.frames[fi].vregs[*b as usize].clone();
                    let cond = match (&va, &vb) {
                        (Value::Int(x), Value::Int(y)) => match op {
                            crate::ir::CmpOp::Eq => x == y,
                            crate::ir::CmpOp::Ne => x != y,
                            crate::ir::CmpOp::Lt => x < y,
                            crate::ir::CmpOp::Le => x <= y,
                            crate::ir::CmpOp::Gt => x > y,
                            crate::ir::CmpOp::Ge => x >= y,
                        },
                        (Value::Float(x), Value::Float(y)) => match op {
                            crate::ir::CmpOp::Eq => x == y,
                            crate::ir::CmpOp::Ne => x != y,
                            crate::ir::CmpOp::Lt => x < y,
                            crate::ir::CmpOp::Le => x <= y,
                            crate::ir::CmpOp::Gt => x > y,
                            crate::ir::CmpOp::Ge => x >= y,
                        },
                        _ => return self.step_fail("BrCmp on bad operands".into()),
                    };
                    let take = if *invert { !cond } else { cond };
                    if take {
                        self.frames[fi].block = *target as usize;
                        self.frames[fi].pc = 0;
                    } else {
                        self.frames[fi].pc += 1;
                    }
                }
            }
        }
        InterpOutcome::Invalid("main returned without a value".into())
    }

    // Handle calls to extern C functions the corpus uses. Returns None if the
    // name is not a known builtin (in which case the call must resolve to an
    // ore function).
    fn extern_call(&mut self, name: &str, args: &[Value]) -> Option<Value> {
        match name {
            "strcmp" => {
                if let (Some(Value::Str(a)), Some(Value::Str(b))) = (args.get(0), args.get(1)) {
                    Some(Value::Int(match a.cmp(b) {
                        std::cmp::Ordering::Less => -1,
                        std::cmp::Ordering::Equal => 0,
                        std::cmp::Ordering::Greater => 1,
                    }))
                } else {
                    Some(Value::Int(0))
                }
            }
            "putchar" => {
                if let Some(Value::Int(c)) = args.get(0) {
                    let ch = (*c & 0xff) as u8;
                    self.output.push(ch as char);
                    return Some(Value::Int(0));
                }
                Some(Value::Int(0))
            }
            "sqrt" => {
                if let Some(Value::Float(x)) = args.get(0) {
                    Some(Value::Float(x.sqrt()))
                } else {
                    Some(Value::Float(f64::NAN))
                }
            }
            "pow" => {
                if let (Some(Value::Float(a)), Some(Value::Float(b))) = (args.get(0), args.get(1)) {
                    Some(Value::Float(a.powf(*b)))
                } else {
                    Some(Value::Float(f64::NAN))
                }
            }
            "abs" => {
                if let Some(Value::Int(x)) = args.get(0) {
                    Some(Value::Int(x.wrapping_abs()))
                } else {
                    Some(Value::Int(0))
                }
            }
            _ => None,
        }
    }

    fn emit_print(&mut self, v: &Value, ty: Ty) {
        let out = match (ty, v) {
            (_, Value::Int(x)) => format!("{}\n", x),
            (_, Value::Float(x)) => format!("{}\n", format_g10(*x)),
            (_, Value::Bool(b)) => format!("{}\n", if *b { "true" } else { "false" }),
            (_, Value::Str(s)) => format!("{}\n", s),
            (_, Value::Ptr(_)) | (_, Value::Closure { .. }) => "0\n".to_string(),
            _ => "?\n".to_string(),
        };
        self.output.push_str(&out);
    }
}

// C `printf("%.10g")`-compatible float formatting, so interpreter output is
// byte-identical to the native binaries' `%.10g` output.
pub fn format_g10(x: f64) -> String {
    if x.is_nan() {
        return "nan".into();
    }
    if x.is_infinite() {
        return if x.is_sign_negative() { "-inf" } else { "inf" }.into();
    }
    if x == 0.0 {
        return if x.is_sign_negative() { "-0" } else { "0" }.into();
    }
    let neg = x < 0.0;
    let ax = x.abs();
    // shortest roundtrip scientific: "1.2345e6"
    let s = format!("{:e}", ax);
    let (mant, exp) = s.split_once('e').unwrap();
    let exp: i32 = exp.parse().unwrap();
    let orig_len = mant.chars().filter(|c| c.is_ascii_digit()).count();
    let mut digits: Vec<u8> = mant
        .chars()
        .filter(|c| c.is_ascii_digit())
        .map(|c| c as u8 - b'0')
        .collect();
    let prec = 10usize;
    // round to `prec` significant digits
    let mut se = exp; // scientific exponent; only bumps on an all-9s carry
    if digits.len() > prec {
        let mut d: Vec<u8> = digits[..prec].to_vec();
        let mut carry = digits[prec] >= 5;
        let mut i = prec;
        while carry && i > 0 {
            i -= 1;
            if d[i] == 9 {
                d[i] = 0;
            } else {
                d[i] += 1;
                carry = false;
            }
        }
        if carry {
            d = vec![1];
            d.extend(std::iter::repeat(0).take(prec - 1));
            se += 1;
        }
        digits = d;
    }
    while digits.len() > 1 && digits.last() == Some(&0) {
        digits.pop();
    }
    let out = if se >= -4 && se < prec as i32 {
        // %f fixed notation with (se+1) integer digits
        let ip = se + 1;
        let mut r = String::new();
        if ip <= 0 {
            r.push_str("0.");
            for _ in 0..(-ip) {
                r.push('0');
            }
            for d in &digits {
                r.push((b'0' + d) as char);
            }
        } else if ip as usize >= digits.len() {
            for d in &digits {
                r.push((b'0' + d) as char);
            }
            for _ in 0..(ip as usize - digits.len()) {
                r.push('0');
            }
        } else {
            for (i, d) in digits.iter().enumerate() {
                if i == ip as usize {
                    r.push('.');
                }
                r.push((b'0' + d) as char);
            }
        }
        r
    } else {
        // %e scientific with at least two exponent digits
        let mut r = String::new();
        r.push((b'0' + digits[0]) as char);
        if digits.len() > 1 {
            r.push('.');
            for d in digits.iter().skip(1) {
                r.push((b'0' + d) as char);
            }
        }
        r.push('e');
        if se >= 0 {
            r.push('+');
        } else {
            r.push('-');
        }
        r.push_str(&format!("{:02}", se.abs()));
        r
    };
    if neg {
        format!("-{}", out)
    } else {
        out
    }
}

// Interpret a single function (not just main) with explicit argument values,
// returning its outcome and captured stdout. Used by pass-bisect isolation and
// per-function semantic verification. The function index is looked up by name.
pub fn interpret_fn(prog: &IrProgram, name: &str, args: &[Value]) -> (InterpOutcome, String) {
    let mut fn_index = HashMap::new();
    for (i, f) in prog.functions.iter().enumerate() {
        fn_index.insert(f.name.clone(), i);
    }
    let entry = match fn_index.get(name) {
        Some(&i) => i,
        None => return (InterpOutcome::Invalid(format!("no function '{}'", name)), String::new()),
    };
    let mut interp = Interp {
        prog,
        frames: Vec::new(),
        rets: Vec::new(),
        heap: Vec::new(),
        steps: 0,
        max_steps: default_budget(),
        output: String::new(),
        fn_index,
    };
    interp.push_frame(entry, args);
    let out = interp.run();
    (out, interp.output)
}

// Deterministic input vectors for a function's parameters (int/float/bool
// only; str/ptr/closure params are skipped). Small seed set per the spec:
// 0, 1, -1, 2, -2, INT_MAX, INT_MIN plus a few small pseudorandom values.
// For multiple parameters, generates bounded combinations (diagonal + a few
// mixed rows) rather than the full cartesian product.
pub fn input_vectors_for(f: &Function) -> Vec<Vec<Value>> {
    use crate::ast::Ty;
    let mut per_param: Vec<Vec<Value>> = Vec::new();
    for (_, ty, _) in &f.params {
        let row: Vec<Value> = match ty {
            Ty::Int => vec![
                Value::Int(0),
                Value::Int(1),
                Value::Int(-1),
                Value::Int(2),
                Value::Int(-2),
                Value::Int(i64::MAX),
                Value::Int(i64::MIN),
                Value::Int(9182374),
                Value::Int(-9182374),
            ],
            Ty::Float => vec![
                Value::Float(0.0),
                Value::Float(1.0),
                Value::Float(-1.0),
                Value::Float(2.5),
                Value::Float(-2.5),
            ],
            Ty::Bool => vec![Value::Bool(false), Value::Bool(true)],
            _ => vec![], // str/ptr/closure params: no synthesized inputs
        };
        if row.is_empty() {
            return vec![]; // cannot synthesize this signature
        }
        per_param.push(row);
    }
    let mut out: Vec<Vec<Value>> = Vec::new();
    if per_param.is_empty() {
        out.push(vec![]);
        return out;
    }
    let n = per_param.len();
    // diagonal rows: all params take the i-th value of their own list
    let rows = per_param.iter().map(|r| r.len()).max().unwrap_or(1);
    for i in 0..rows {
        let mut v = Vec::with_capacity(n);
        for p in &per_param {
            v.push(p[i.min(p.len() - 1)].clone());
        }
        out.push(v);
    }
    // a few mixed rows: (0,1,0,1,...) style variation
    for j in 0..4 {
        let mut v = Vec::with_capacity(n);
        for (k, p) in per_param.iter().enumerate() {
            let pick = match (j + k) % 4 {
                0 => 0,
                1 => 1,
                2 => 2,
                _ => p.len() - 2,
            };
            v.push(p[pick.min(p.len() - 1)].clone());
        }
        out.push(v);
    }
    out
}

// Return the process exit code implied by an interpreter outcome (mirrors the
// native _start convention: main's return value is the exit status). The
// operating system truncates exit statuses to 8 bits, so the interpreter
// masks to match — otherwise programs returning values > 255 would always
// "differ" between interp and native.
pub fn outcome_exit_code(out: &InterpOutcome) -> i32 {
    match out {
        InterpOutcome::Returned(Some(Value::Int(v))) => (*v & 0xff) as i32,
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn g10_basic() {
        // expected values verified against macOS printf("%.10g")
        assert_eq!(format_g10(3.75), "3.75");
        assert_eq!(format_g10(1.0), "1");
        assert_eq!(format_g10(0.1), "0.1");
        assert_eq!(format_g10(100.0), "100");
        assert_eq!(format_g10(0.0), "0");
        assert_eq!(format_g10(1e15), "1e+15");
        assert_eq!(format_g10(1e-7), "1e-07");
        assert_eq!(format_g10(-2.5), "-2.5");
        assert_eq!(format_g10(123456789.0), "123456789");
        assert_eq!(format_g10(1234567890123.0), "1.23456789e+12");
        assert_eq!(format_g10(1.5e10), "1.5e+10");
        assert_eq!(format_g10(99999999999.0), "1e+11");
    }
}
