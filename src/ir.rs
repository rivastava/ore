use crate::ast::{BinOp, Ty, UnOp};
use std::collections::HashMap;

pub type VReg = u32;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CmpOp {
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
}

#[derive(Debug, Clone)]
pub enum Inst {
    // dst = src
    Move { dst: VReg, src: VReg },
    // dst = constant
    LoadConst { dst: VReg, ty: Ty, val: ConstVal },
    // int arithmetic
    Bin { op: BinOp, dst: VReg, a: VReg, b: VReg },
    // float arithmetic (sub/mul/div only; add handled by Bin too)
    FBin { op: BinOp, dst: VReg, a: VReg, b: VReg },
    // comparison producing bool (1/0)
    Cmp { op: CmpOp, dst: VReg, a: VReg, b: VReg },
    // type conversion
    I2F { dst: VReg, src: VReg },
    F2I { dst: VReg, src: VReg },
    // unary
    Un { op: UnOp, dst: VReg, src: VReg },
    // heap allocation: dst = malloc(nbytes)
    Alloc { dst: VReg, nbytes: VReg },
    // memory: dst = [ptr + 8*idx]  (element load, 8 bytes)
    ArrGet { dst: VReg, base: VReg, idx: VReg },
    // [ptr + 8*idx] = val
    ArrSet { base: VReg, idx: VReg, val: VReg },
    // struct field: dst = [base + off] (byte offset, 8-byte load)
    FieldGet { dst: VReg, base: VReg, off: i64 },
    // [base + off] = val
    FieldSet { base: VReg, off: i64, val: VReg },
    // closure machinery
    // box: dst = malloc(8); [dst] = val
    MkBox { dst: VReg, val: VReg },
    // dst = [box]
    BoxLoad { dst: VReg, bptr: VReg },
    // [box] = val
    BoxStore { bptr: VReg, val: VReg },
    // closure object: dst = malloc(16); [dst] = label(fn); [dst+8] = env
    MkClosure { dst: VReg, fn_name: String, env: VReg },
    // call a closure: fn = [clos]; env = [clos+8]; result in dst
    ClosureCall {
        dst: Option<VReg>,
        clos: VReg,
        args: Vec<VReg>,
        ret: Ty,
    },
    // function call: result in dst (or none)
    Call { dst: Option<VReg>, name: String, args: Vec<VReg> },
    // void builtin call (print)
    Print { arg: VReg, ty: Ty },
    // string builtins
    StrLen { dst: VReg, s: VReg },            // dst = strlen(s)
    StrCode { dst: VReg, s: VReg, idx: VReg }, // dst = s[idx]
    StrEq { dst: VReg, a: VReg, b: VReg },    // dst = (a == b) by content
    StrSlice { dst: VReg, s: VReg, a: VReg, b: VReg }, // dst = heap copy of s[a..b]
    StrCat { dst: VReg, a: VReg, b: VReg },   // dst = heap copy of a + b
    ItoA { dst: VReg, v: VReg },              // dst = decimal string of v
    // return [val]
    Ret { val: Option<VReg>, ty: Ty },
    // control flow
    BrZero { cond: VReg, target: u32 },
    BrNotZero { cond: VReg, target: u32 },
    Jump { target: u32 },
    // fused compare-and-branch: branch to target when (a op b) == invert?false:true
    BrCmp {
        op: CmpOp,
        a: VReg,
        b: VReg,
        target: u32,
        invert: bool,
    },
    Nop,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ConstVal {
    Int(i64),
    Float(u64), // f64 bits
    Str(String),
    Bool(bool),
}

#[derive(Debug, Clone, Default)]
pub struct Block {
    pub insts: Vec<Inst>,
}

#[derive(Debug, Clone, Default)]
pub struct Function {
    pub name: String,
    pub ret: Ty,
    pub params: Vec<(String, Ty, VReg)>,
    pub blocks: Vec<Block>,
    pub vreg_ty: HashMap<VReg, Ty>,
    pub str_pool: Vec<String>, // string constants referenced via LoadConst Str(id)
    pub n_vregs: u32,
    // S0.2 provenance: function declaration site and per-instruction spans.
    // Unknown sentinel is Span{0,0} (line 0 never valid) — verifier must render as "<unknown>", never "0:0".
    pub span: crate::lexer::Span,
    pub inst_spans: Vec<Vec<crate::lexer::Span>>, // parallel to blocks[bi].insts, unknown if missing
}

impl Function {
    pub fn new_vreg(&mut self, ty: Ty) -> VReg {
        let r = self.n_vregs;
        self.n_vregs += 1;
        self.vreg_ty.insert(r, ty);
        r
    }
    pub fn span_of(&self, bi: usize, ii: usize) -> crate::lexer::Span {
        self.inst_spans
            .get(bi)
            .and_then(|v| v.get(ii))
            .copied()
            .unwrap_or_default()
    }
}

#[derive(Debug, Clone, Default)]
pub struct Program {
    pub functions: Vec<Function>,
    pub strings: Vec<String>,
    // extern C declarations: (name, param types, return type)
    pub externs: Vec<(String, Vec<Ty>, Ty)>,
}

// register classification for allocation
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhysReg {
    Gp(u8),  // x0..x28
    Fp(u8),  // d0..d31
}

impl PhysReg {
    pub fn is_float(&self) -> bool {
        matches!(self, PhysReg::Fp(_))
    }
    pub fn name(&self) -> String {
        match self {
            PhysReg::Gp(n) => format!("x{}", n),
            PhysReg::Fp(n) => format!("d{}", n),
        }
    }
    pub fn fp_name(&self, is_f32: bool) -> String {
        match self {
            PhysReg::Gp(n) => format!("x{}", n),
            PhysReg::Fp(n) => {
                if is_f32 { format!("s{}", n) } else { format!("d{}", n) }
            }
        }
    }
    pub fn is_callee_saved(&self) -> bool {
        match self {
            PhysReg::Gp(n) => (19..=28).contains(n),
            PhysReg::Fp(n) => (8..=15).contains(n),
        }
    }
}

// ORACLE MIRROR: pool facts are owned by ore/stdlib/target_aarch64.ore
// (target_gp/fp_caller/callee bounds). This Rust copy is oracle-only and
// cannot decide production truth; it must match the target file.
pub const GP_CALLEE: [u8; 10] = [19, 20, 21, 22, 23, 24, 25, 26, 27, 28];
pub const GP_CALLER: [u8; 7] = [9, 10, 11, 12, 13, 14, 15];
pub const FP_CALLEE: [u8; 8] = [8, 9, 10, 11, 12, 13, 14, 15];
pub const FP_CALLER: [u8; 8] = [0, 1, 2, 3, 4, 5, 6, 7];

// Canonical location helpers (S1.4) — compact int codec
// Dead = -100, Gp -17..-1 (enc 0..16), Fp -33..-18 (enc 17..32), Slot >=0
// ORACLE MIRROR: codec bounds owned by ore/stdlib/target_aarch64.ore.
pub fn loc_dead() -> i32 { -100 }
pub fn loc_slot(off: i32, space: i32) -> i32 { if space != 0 { -101 } else { off } }
pub fn loc_spill(off: i32) -> i32 { off }
pub fn loc_gpreg(enc: i32) -> i32 { -(enc + 1) }
pub fn loc_fpreg(enc: i32) -> i32 { -(enc + 1) }
pub fn loc_kind(v: i32) -> i32 {
    if v == -100 { 0 } else if v == -101 { -1 } else if v >= 0 { 1 } else if v >= -17 { 2 } else if v >= -33 { 3 } else { -1 }
}
pub fn loc_index(v: i32) -> i32 { if v == -100 { 0 } else if v >= 0 { v } else { -v - 1 } }
pub fn loc_valid(v: i32, nspills: i32) -> bool {
    if v == -100 { true } else if v == -101 { false } else if v >= 0 { if nspills == 0 { true } else { v < nspills } } else { v >= -33 && v <= -1 }
}

pub fn inst_def_vreg(i: &Inst) -> Option<VReg> {
    match i {
        Inst::Move { dst, .. }
        | Inst::LoadConst { dst, .. }
        | Inst::Bin { dst, .. }
        | Inst::FBin { dst, .. }
        | Inst::Cmp { dst, .. }
        | Inst::I2F { dst, .. }
        | Inst::F2I { dst, .. }
        | Inst::Un { dst, .. }
        | Inst::Alloc { dst, .. }
        | Inst::ArrGet { dst, .. }
        | Inst::FieldGet { dst, .. }
        | Inst::MkBox { dst, .. }
        | Inst::BoxLoad { dst, .. }
        | Inst::MkClosure { dst, .. }
        | Inst::StrLen { dst, .. }
        | Inst::StrCode { dst, .. }
        | Inst::StrEq { dst, .. }
        | Inst::StrSlice { dst, .. }
        | Inst::StrCat { dst, .. }
        | Inst::ItoA { dst, .. } => Some(*dst),
        Inst::Call { dst, .. } | Inst::ClosureCall { dst, .. } => *dst,
        _ => None,
    }
}
