use crate::lexer::Span;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Space {
    Heap = 0,
    TaskImage = 1,
    DYN = 2,
    Device = 3,
    PageTable = 4,
    AllocArena = 5,
    GuardPage = 6,
}

impl Space {
    pub fn from_str(s: &str) -> Option<Self> {
        match s {
            "Heap" => Some(Space::Heap),
            "TaskImage" => Some(Space::TaskImage),
            "DYN" => Some(Space::DYN),
            "Device" => Some(Space::Device),
            "PageTable" => Some(Space::PageTable),
            "AllocArena" => Some(Space::AllocArena),
            "GuardPage" => Some(Space::GuardPage),
            _ => None,
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            Space::Heap => "Heap",
            Space::TaskImage => "TaskImage",
            Space::DYN => "DYN",
            Space::Device => "Device",
            Space::PageTable => "PageTable",
            Space::AllocArena => "AllocArena",
            Space::GuardPage => "GuardPage",
        }
    }
}

// S3-A canonical declaration identity: (file, index) dense, not address.
// Struct ids 5+i and enum 100+i already positional stable whole parse+check
// (front.ore:2299 horizon 96→100→200). FnDecl uses same file+index scheme.
// GenericSpecId = DeclId + canonical Vec<Ty> args for deterministic monomorph
// cache key, not string spelling or hash-map iteration order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct DeclId(pub u32, pub u32);
impl DeclId {
    pub fn new(file: u32, index: u32) -> Self {
        Self(file, index)
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct GenericSpecId {
    pub decl: DeclId,
    pub args: Vec<Ty>,
}
impl GenericSpecId {
    // deterministic symbol: base__Ty1_Ty2... via canonical Ty spelling, not hash order or param names
    pub fn canonical_symbol(&self, base: &str) -> String {
        if self.args.is_empty() {
            return base.to_string();
        }
        let mut s = String::new();
        s.push_str(base);
        s.push_str("__");
        for (i, ty) in self.args.iter().enumerate() {
            if i > 0 {
                s.push('_');
            }
            s.push_str(&ty_canonical_spelling(*ty));
        }
        s
    }
}
fn ty_canonical_spelling(ty: Ty) -> String {
    match ty {
        Ty::Int => "int".to_string(),
        Ty::I8 => "i8".to_string(),
        Ty::I16 => "i16".to_string(),
        Ty::I32 => "i32".to_string(),
        Ty::I64 => "i64".to_string(),
        Ty::U8 => "u8".to_string(),
        Ty::U16 => "u16".to_string(),
        Ty::U32 => "u32".to_string(),
        Ty::U64 => "u64".to_string(),
        Ty::Isize => "isize".to_string(),
        Ty::Usize => "usize".to_string(),
        Ty::Char => "char".to_string(),
        Ty::F32 => "f32".to_string(),
        Ty::F64 => "f64".to_string(),
        Ty::Float => "float".to_string(),
        Ty::Bool => "bool".to_string(),
        Ty::Str => "str".to_string(),
        Ty::Ptr => "ptr".to_string(),
        Ty::PtrStruct(id) => format!("S{}", id),
        Ty::PtrF => "ptrf".to_string(),
        Ty::PtrT(idx) => format!("T{}", idx),
        Ty::Struct(id) => format!("S{}", id),
        Ty::Closure(id) => format!("C{}", id),
        Ty::Enum(id) => format!("E{}", id),
        Ty::TypeParam(idx) => format!("P{}", idx),
        Ty::Array(id) => format!("A{}", id),
        Ty::Ref(id) => format!("R{}", id),
        Ty::RefMut(id) => format!("RM{}", id),
        Ty::Slice(id) => format!("Slice{}", id),
        Ty::PtrSpace(id) => format!("PS{}", id),
        Ty::Atomic(id) => format!("Atomic{}", id),
        Ty::Arena => "Arena".to_string(),
        Ty::Cap => "Cap".to_string(),
        Ty::Volatile => "Volatile".to_string(),
        Ty::Void => "void".to_string(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Ordering {
    Relaxed,
    Acquire,
    Release,
    AcqRel,
    SeqCst,
}

impl Ordering {
    pub fn from_str(s: &str) -> Option<Self> {
        match s {
            "Relaxed" => Some(Ordering::Relaxed),
            "Acquire" => Some(Ordering::Acquire),
            "Release" => Some(Ordering::Release),
            "AcqRel" => Some(Ordering::AcqRel),
            "SeqCst" => Some(Ordering::SeqCst),
            _ => None,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            Ordering::Relaxed => "Relaxed",
            Ordering::Acquire => "Acquire",
            Ordering::Release => "Release",
            Ordering::AcqRel => "AcqRel",
            Ordering::SeqCst => "SeqCst",
        }
    }
    pub fn is_valid_for_load(self) -> bool {
        matches!(self, Ordering::Relaxed | Ordering::Acquire | Ordering::SeqCst)
    }
    pub fn is_valid_for_store(self) -> bool {
        matches!(self, Ordering::Relaxed | Ordering::Release | Ordering::SeqCst)
    }
    pub fn is_valid_for_rmw(self) -> bool {
        matches!(self, Ordering::Relaxed | Ordering::Acquire | Ordering::Release | Ordering::AcqRel | Ordering::SeqCst)
    }
    pub fn is_valid_for_fence(self) -> bool {
        matches!(self, Ordering::Acquire | Ordering::Release | Ordering::AcqRel | Ordering::SeqCst)
    }
    pub fn is_valid_for_cmpxchg_failure(self) -> bool {
        matches!(self, Ordering::Relaxed | Ordering::Acquire | Ordering::SeqCst)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Default)]
pub enum Ty {
    #[default]
    Int,
    I8,
    I16,
    I32,
    I64,
    U8,
    U16,
    U32,
    U64,
    Isize,
    Usize,
    Char,
    F32,
    F64,
    Float,
    Bool,
    Str,
    Ptr,     // pointer/array (heap): held in GP registers (default Heap)
    PtrStruct(u32), // array of struct type id (Heap)
    PtrF,     // array of float (Heap)
    PtrT(u32), // array of generic type parameter (Heap)
    Struct(u32), // struct type id
    Closure(u32), // closure type id (indexes program.closure_types)
    Enum(u32), // enum type id
    TypeParam(u32), // generic type parameter (index into fn tparams)
    Array(u32), // fixed-size array id (interned)
    Ref(u32),    // &T shared borrow (interned)
    RefMut(u32), // &mut T exclusive borrow (interned)
    Slice(u32), // Slice<T> fat {ptr,len} 16B (interned)
    PtrSpace(u32), // ptr<T,Space> with explicit Space (interned)
    Atomic(u32), // Atomic<T> (interned)
    Arena,   // Arena handle for region alloc (move-only, size 8)
    Cap,     // Cap handle for authority (opaque move-only, size 8)
    Volatile, // marker for volatile access (not a standalone type, used via intrinsics)
    Void,
}

impl Ty {
    pub fn is_float(&self) -> bool {
        matches!(self, Ty::Float | Ty::F32 | Ty::F64)
    }
    pub fn is_integer(&self) -> bool {
        matches!(
            self,
            Ty::Int | Ty::I8 | Ty::I16 | Ty::I32 | Ty::I64 | Ty::U8 | Ty::U16 | Ty::U32 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::Char
        )
    }
    pub fn is_signed(&self) -> bool {
        matches!(self, Ty::Int | Ty::I8 | Ty::I16 | Ty::I32 | Ty::I64 | Ty::Isize)
    }
    pub fn is_unsigned(&self) -> bool {
        matches!(self, Ty::U8 | Ty::U16 | Ty::U32 | Ty::U64 | Ty::Usize | Ty::Char)
    }
    pub fn width(&self) -> u32 {
        match self {
            Ty::I8 | Ty::U8 => 8,
            Ty::I16 | Ty::U16 => 16,
            Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 32,
            Ty::Int | Ty::I64 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::F64 | Ty::Float => 64,
            _ => 64,
        }
    }
    pub fn name(&self) -> &'static str {
        match self {
            Ty::Int => "int",
            Ty::I8 => "i8",
            Ty::I16 => "i16",
            Ty::I32 => "i32",
            Ty::I64 => "i64",
            Ty::U8 => "u8",
            Ty::U16 => "u16",
            Ty::U32 => "u32",
            Ty::U64 => "u64",
            Ty::Isize => "isize",
            Ty::Usize => "usize",
            Ty::Char => "char",
            Ty::F32 => "f32",
            Ty::F64 => "f64",
            Ty::Float => "float",
            Ty::Bool => "bool",
            Ty::Str => "str",
            Ty::Ptr => "ptr",
            Ty::PtrStruct(_) => "ptr<struct>",
            Ty::PtrF => "ptr<float>",
            Ty::PtrT(_) => "ptr<T>",
            Ty::Struct(_) => "struct",
            Ty::Closure(_) => "closure",
            Ty::Enum(_) => "enum",
            Ty::TypeParam(_) => "type parameter",
            Ty::Array(_) => "array",
            Ty::Ref(_) => "&T",
            Ty::RefMut(_) => "&mut T",
            Ty::Slice(_) => "Slice",
            Ty::PtrSpace(_) => "ptr<T,Space>",
            Ty::Atomic(_) => "Atomic",
            Ty::Arena => "Arena",
            Ty::Cap => "Cap",
            Ty::Volatile => "volatile",
            Ty::Void => "void",
        }
    }
    pub fn is_ptr(&self) -> bool {
        matches!(
            self,
            Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Enum(_) | Ty::Struct(_) | Ty::Array(_)
        )
    }
    pub fn is_array(&self) -> bool {
        matches!(self, Ty::Array(_))
    }
    pub fn is_slice(&self) -> bool {
        matches!(self, Ty::Slice(_))
    }
    pub fn is_ptr_space(&self) -> bool {
        matches!(self, Ty::PtrSpace(_))
    }
    pub fn is_arena(&self) -> bool {
        matches!(self, Ty::Arena)
    }
    pub fn is_cap(&self) -> bool {
        matches!(self, Ty::Cap)
    }
    pub fn is_volatile(&self) -> bool {
        matches!(self, Ty::Volatile)
    }
    pub fn is_atomic(&self) -> bool {
        matches!(self, Ty::Atomic(_))
    }
    pub fn is_resource(&self, prog: &Program) -> bool {
        match self {
            Ty::Struct(sid) => {
                if let Some(sd) = prog.structs.get(*sid as usize) {
                    if sd.fields.is_empty() { return true; }
                    if sd.name == "Handle" { return true; }
                }
                false
            }
            Ty::Arena => true,
            Ty::Cap => true,
            _ => false,
        }
    }
    pub fn is_copyable(&self, prog: &Program) -> bool {
        let mut visiting = Vec::new();
        self.is_copyable_inner(prog, &mut visiting)
    }

    fn is_copyable_inner(&self, prog: &Program, visiting: &mut Vec<Ty>) -> bool {
        match self {
            Ty::Int | Ty::I8 | Ty::I16 | Ty::I32 | Ty::I64 | Ty::U8 | Ty::U16 | Ty::U32 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::Char | Ty::Bool | Ty::F32 | Ty::F64 | Ty::Float | Ty::Str | Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::Ref(_) | Ty::Slice(_) | Ty::PtrSpace(_) => true,
            Ty::Arena => false,
            Ty::Cap => false,
            Ty::Volatile => false,
            Ty::RefMut(_) => false,
            Ty::Atomic(_) => false,
            Ty::Array(id) => {
                if visiting.contains(self) { return true; }
                let elem = array_table().lock().unwrap().get(*id as usize).map(|(_, elem)| elem.clone());
                let Some(elem) = elem else { return true; };
                visiting.push(self.clone());
                let result = elem.is_copyable_inner(prog, visiting);
                visiting.pop();
                result
            }
            Ty::Struct(sid) => {
                if visiting.contains(self) { return true; }
                if let Some(sd) = prog.structs.get(*sid as usize) {
                    if sd.name == "Handle" { return false; }
                    if sd.fields.is_empty() { return false; }
                    visiting.push(self.clone());
                    for (_, ty) in &sd.fields {
                        if !ty.is_copyable_inner(prog, visiting) {
                            visiting.pop();
                            return false;
                        }
                    }
                    visiting.pop();
                    true
                } else { false }
            }
            Ty::Enum(eid) => {
                if visiting.contains(self) { return true; }
                if let Some(ed) = prog.enums.get(*eid as usize) {
                    visiting.push(self.clone());
                    for (_, tys) in &ed.variants {
                        for ty in tys {
                            if !ty.is_copyable_inner(prog, visiting) {
                                visiting.pop();
                                return false;
                            }
                        }
                    }
                    visiting.pop();
                    true
                } else { true }
            }
            _ => false,
        }
    }
}

// Fixed-size array interning: canonical identity is (len, elem Ty). Kept Copy via id.
use std::sync::{Mutex, OnceLock};
static ARRAY_TABLE: OnceLock<Mutex<Vec<(i64, Ty)>>> = OnceLock::new();
fn array_table() -> &'static Mutex<Vec<(i64, Ty)>> {
    ARRAY_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
pub fn array_intern(len: i64, elem: Ty) -> Ty {
    let tbl = array_table();
    let mut g = tbl.lock().unwrap();
    for (idx, (l, e)) in g.iter().enumerate() {
        if *l == len && *e == elem {
            return Ty::Array(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push((len, elem));
    Ty::Array(id)
}
pub fn is_array_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Array(_))
}
pub fn array_len(ty: Ty) -> Option<i64> {
    if let Ty::Array(id) = ty {
        let g = array_table().lock().unwrap();
        g.get(id as usize).map(|(l, _)| *l)
    } else {
        None
    }
}
pub fn array_elem(ty: Ty) -> Option<Ty> {
    if let Ty::Array(id) = ty {
        let g = array_table().lock().unwrap();
        g.get(id as usize).map(|(_, e)| *e)
    } else {
        None
    }
}

// Borrow type interning: &T and &mut T
static REF_TABLE: OnceLock<Mutex<Vec<Ty>>> = OnceLock::new();
fn ref_table() -> &'static Mutex<Vec<Ty>> {
    REF_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
static REFMUT_TABLE: OnceLock<Mutex<Vec<Ty>>> = OnceLock::new();
fn refmut_table() -> &'static Mutex<Vec<Ty>> {
    REFMUT_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
pub fn ref_intern(elem: Ty) -> Ty {
    let tbl = ref_table();
    let mut g = tbl.lock().unwrap();
    for (idx, e) in g.iter().enumerate() {
        if *e == elem {
            return Ty::Ref(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push(elem);
    Ty::Ref(id)
}
pub fn ref_mut_intern(elem: Ty) -> Ty {
    let tbl = refmut_table();
    let mut g = tbl.lock().unwrap();
    for (idx, e) in g.iter().enumerate() {
        if *e == elem {
            return Ty::RefMut(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push(elem);
    Ty::RefMut(id)
}
pub fn ref_inner(ty: Ty) -> Option<Ty> {
    match ty {
        Ty::Ref(id) => ref_table().lock().unwrap().get(id as usize).copied(),
        Ty::RefMut(id) => refmut_table().lock().unwrap().get(id as usize).copied(),
        _ => None,
    }
}
pub fn is_ref_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Ref(_))
}
pub fn is_ref_mut_ty(ty: Ty) -> bool {
    matches!(ty, Ty::RefMut(_))
}
pub fn is_borrow_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Ref(_) | Ty::RefMut(_))
}

// Slice interning: Slice<T> fat {ptr,len} 16B
static SLICE_TABLE: OnceLock<Mutex<Vec<Ty>>> = OnceLock::new();
fn slice_table() -> &'static Mutex<Vec<Ty>> {
    SLICE_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
pub fn slice_intern(elem: Ty) -> Ty {
    let tbl = slice_table();
    let mut g = tbl.lock().unwrap();
    for (idx, e) in g.iter().enumerate() {
        if *e == elem {
            return Ty::Slice(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push(elem);
    Ty::Slice(id)
}
pub fn is_slice_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Slice(_))
}
pub fn slice_elem(ty: Ty) -> Option<Ty> {
    if let Ty::Slice(id) = ty {
        slice_table().lock().unwrap().get(id as usize).copied()
    } else { None }
}

// PtrSpace interning: ptr<T,Space> with explicit Space
static PTRSPACE_TABLE: OnceLock<Mutex<Vec<(Ty, Space)>>> = OnceLock::new();
fn ptrspace_table() -> &'static Mutex<Vec<(Ty, Space)>> {
    PTRSPACE_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
pub fn ptr_space_intern(elem: Ty, space: Space) -> Ty {
    let tbl = ptrspace_table();
    let mut g = tbl.lock().unwrap();
    for (idx, (e, s)) in g.iter().enumerate() {
        if *e == elem && *s == space {
            return Ty::PtrSpace(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push((elem, space));
    Ty::PtrSpace(id)
}
pub fn is_ptr_space_ty(ty: Ty) -> bool {
    matches!(ty, Ty::PtrSpace(_))
}
pub fn ptr_space_elem(ty: Ty) -> Option<Ty> {
    if let Ty::PtrSpace(id) = ty {
        ptrspace_table().lock().unwrap().get(id as usize).map(|(e, _)| *e)
    } else { None }
}
pub fn ptr_space_space(ty: Ty) -> Option<Space> {
    if let Ty::PtrSpace(id) = ty {
        ptrspace_table().lock().unwrap().get(id as usize).map(|(_, s)| *s)
    } else { None }
}
pub fn ty_space(ty: Ty) -> Option<Space> {
    match ty {
        Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) => Some(Space::Heap),
        Ty::PtrSpace(id) => ptrspace_table().lock().unwrap().get(id as usize).map(|(_, s)| *s),
        // &T / &mut T are non-null borrows but they also carry Heap space by default
        Ty::Ref(_) | Ty::RefMut(_) => Some(Space::Heap),
        // Slice space is derived from its ptr's provenance, default Heap for type level
        Ty::Slice(_) => Some(Space::Heap),
        _ => None,
    }
}
pub fn is_space_compatible(expected: Space, actual: Space) -> bool {
    expected == actual
}
pub fn is_space_compatible_ty(expected: Ty, actual: Ty) -> bool {
    // null (Ty::Ptr) is compatible with any Space (nullable)
    if expected == Ty::Ptr || actual == Ty::Ptr {
        return true;
    }
    match (ty_space(expected), ty_space(actual)) {
        (Some(e), Some(a)) => e == a,
        // if either is not a pointer-like with space, treat as compatible for non-pointer types
        _ => true,
    }
}
pub fn ptr_elem_generic(ty: Ty) -> Option<Ty> {
    match ty {
        Ty::Ptr => Some(Ty::Int),
        Ty::PtrStruct(id) => Some(Ty::Struct(id)),
        Ty::PtrF => Some(Ty::Float),
        Ty::PtrT(idx) => Some(Ty::TypeParam(idx)),
        Ty::PtrSpace(_) => ptr_space_elem(ty),
        // Slice's ptr elem is its slice_elem
        Ty::Slice(_) => slice_elem(ty),
        _ => None,
    }
}
pub fn is_arena_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Arena)
}
pub fn is_cap_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Cap)
}
pub fn is_volatile_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Volatile)
}
pub fn is_resource_ty(ty: Ty, prog: &Program) -> bool {
    ty.is_resource(prog)
}

// Atomic interning: Atomic<T>
static ATOMIC_TABLE: OnceLock<Mutex<Vec<Ty>>> = OnceLock::new();
fn atomic_table() -> &'static Mutex<Vec<Ty>> {
    ATOMIC_TABLE.get_or_init(|| Mutex::new(Vec::new()))
}
pub fn atomic_intern(elem: Ty) -> Ty {
    let tbl = atomic_table();
    let mut g = tbl.lock().unwrap();
    for (idx, e) in g.iter().enumerate() {
        if *e == elem {
            return Ty::Atomic(idx as u32);
        }
    }
    let id = g.len() as u32;
    g.push(elem);
    Ty::Atomic(id)
}
pub fn is_atomic_ty(ty: Ty) -> bool {
    matches!(ty, Ty::Atomic(_))
}
pub fn atomic_elem(ty: Ty) -> Option<Ty> {
    if let Ty::Atomic(id) = ty {
        atomic_table().lock().unwrap().get(id as usize).copied()
    } else {
        None
    }
}
pub fn is_atomic_type(ty: Ty) -> bool {
    is_atomic_ty(ty)
}

pub fn ty_size(ty: Ty, prog: &Program) -> usize {
    match ty {
        Ty::I8 | Ty::U8 | Ty::Bool => 1,
        Ty::I16 | Ty::U16 => 2,
        Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 4,
        Ty::Int | Ty::I64 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::F64 | Ty::Float => 8,
        Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Ref(_) | Ty::RefMut(_) => 8,
        Ty::Slice(_) => 16,
        Ty::Array(id) => {
            if let Some((len, elem)) = array_table().lock().unwrap().get(id as usize).copied() {
                let esz = ty_size(elem, prog);
                (len as usize) * esz
            } else { 0 }
        },
        Ty::Struct(sid) => {
            if let Some(sd) = prog.structs.get(sid as usize) {
                let mut off = 0usize;
                let mut max_align = 1usize;
                for (_, fty) in &sd.fields {
                    let a = ty_align(*fty, prog);
                    max_align = max_align.max(a);
                    off = (off + a - 1) / a * a;
                    off += ty_size(*fty, prog);
                }
                (off + max_align - 1) / max_align * max_align
            } else { 0 }
        },
        Ty::Atomic(id) => {
            if let Some(inner) = atomic_elem(Ty::Atomic(id)) {
                ty_size(inner, prog)
            } else { 0 }
        },
        Ty::Enum(_) => 16, // enum heap tag (as per S1)
        Ty::Closure(_) => 16,
        Ty::Arena | Ty::Cap => 8,
        Ty::Void | Ty::Volatile | Ty::Str | Ty::TypeParam(_) => 8,
    }
}

pub fn ty_align(ty: Ty, prog: &Program) -> usize {
    match ty {
        Ty::I8 | Ty::U8 | Ty::Bool => 1,
        Ty::I16 | Ty::U16 => 2,
        Ty::I32 | Ty::U32 | Ty::F32 | Ty::Char => 4,
        Ty::Int | Ty::I64 | Ty::U64 | Ty::Isize | Ty::Usize | Ty::F64 | Ty::Float => 8,
        Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::PtrSpace(_) | Ty::Ref(_) | Ty::RefMut(_) => 8,
        Ty::Slice(_) => 8,
        Ty::Array(id) => {
            if let Some((_, elem)) = array_table().lock().unwrap().get(id as usize).copied() {
                ty_align(elem, prog)
            } else { 1 }
        },
        Ty::Struct(sid) => {
            if let Some(sd) = prog.structs.get(sid as usize) {
                let mut max_align = 1usize;
                for (_, fty) in &sd.fields {
                    max_align = max_align.max(ty_align(*fty, prog));
                }
                max_align
            } else { 1 }
        },
        Ty::Atomic(id) => {
            if let Some(inner) = atomic_elem(Ty::Atomic(id)) {
                ty_align(inner, prog)
            } else { 1 }
        },
        Ty::Enum(_) => 8,
        Ty::Closure(_) => 8,
        Ty::Arena | Ty::Cap => 8,
        Ty::Void | Ty::Volatile | Ty::Str | Ty::TypeParam(_) => 1,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BinOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    And,
    Or,
    BitAnd,
    BitOr,
    BitXor,
    Shl,
    Shr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum UnOp {
    Neg,
    Not,
    BitNot,
}

#[derive(Debug, Clone)]
pub enum Expr {
    Int(i64, Span),
    Float(f64, Span),
    Bool(bool, Span),
    Str(String, Span),
    Null(Span),
    Var(String, Span),
    Un(UnOp, Box<Expr>, Span),
    Bin(BinOp, Box<Expr>, Box<Expr>, Span),
    Call(String, Vec<Ty>, Vec<Expr>, Span), // name, type args, value args
    Cast(Ty, Box<Expr>, Span),
    Assign(String, Box<Expr>, Span),
    Arr(Vec<Expr>, Span),
    // new Arr(size): heap array of size elements (8 bytes each)
    NewArr(Box<Expr>, Span),
    Index(Box<Expr>, Box<Expr>, Span), // base[index] -> load
    Field(Box<Expr>, String, Span),    // base.field -> load
    Ref { mutable: bool, expr: Box<Expr>, span: Span }, // &x / &mut x
    Deref(Box<Expr>, Span),             // *x
    CallExpr(Box<Expr>, Vec<Expr>, Span), // call an expression (closure)
    Closure {
        params: Vec<Param>,
        ret: Ty,
        body: Vec<Stmt>,
        span: Span,
    },
    ArenaAlloc { arena: String, ty: Ty, val: Box<Expr>, span: Span }, // arena.alloc<T>(val)
    Destroy(String, Span), // destroy(arena) consumes arena
}

impl Expr {
    pub fn span(&self) -> Span {
        match self {
            Expr::Int(_, s)
            | Expr::Float(_, s)
            | Expr::Bool(_, s)
            | Expr::Str(_, s)
            | Expr::Null(s)
            | Expr::Var(_, s)
            | Expr::Un(_, _, s)
            | Expr::Bin(_, _, _, s)
            | Expr::Call(_, _, _, s)
            | Expr::Cast(_, _, s)
            | Expr::Assign(_, _, s)
            | Expr::Arr(_, s)
            | Expr::NewArr(_, s)
            | Expr::Index(_, _, s)
            | Expr::Field(_, _, s)
            | Expr::Ref { span: s, .. }
            | Expr::Deref(_, s)
            | Expr::CallExpr(_, _, s)
            | Expr::ArenaAlloc { span: s, .. }
            | Expr::Destroy(_, s)
            | Expr::Closure { span: s, .. } => *s,
        }
    }
}

#[derive(Debug, Clone)]
pub enum Stmt {
    Let {
        name: String,
        ty: Option<Ty>,
        init: Expr,
        mutable: bool,
        #[allow(dead_code)] // source position, reserved for diagnostics
        span: Span,
    },
    Assign {
        name: String,
        expr: Expr,
        #[allow(dead_code)] // source position, reserved for diagnostics
        span: Span,
    },
    Set {
        base: Box<Expr>,
        index: Box<Expr>,
        value: Expr,
        span: Span,
    },
    FieldSet {
        base: Box<Expr>,
        field: String,
        value: Expr,
        span: Span,
    },
    Expr(Expr),
    If {
        cond: Expr,
        then_body: Vec<Stmt>,
        else_body: Option<Vec<Stmt>>,
        span: Span,
    },
    While {
        cond: Expr,
        body: Vec<Stmt>,
        span: Span,
    },
    For {
        init: Option<Box<Stmt>>,
        cond: Option<Expr>,
        step: Option<Expr>,
        body: Vec<Stmt>,
        span: Span,
    },
    Return(Option<Expr>, Span),
    Break(Span),
    Continue(Span),
    #[allow(dead_code)] // source position, reserved for diagnostics
    Block(Vec<Stmt>, Span),
    Match {
        expr: Expr,
        arms: Vec<MatchArm>,
        span: Span,
    },
    Region {
        arena: String,
        body: Vec<Stmt>,
        span: Span,
    },
    Destroy {
        arena: String,
        span: Span,
    },
    // capability-authorized unsafe block: unsafe(cap) { ... }
    Unsafe {
        cap: String,
        body: Vec<Stmt>,
        span: Span,
    },
}

impl Stmt {
    pub fn span(&self) -> crate::lexer::Span {
        match self {
            Stmt::Let { span, .. }
            | Stmt::Assign { span, .. }
            | Stmt::Set { span, .. }
            | Stmt::FieldSet { span, .. }
            | Stmt::If { span, .. }
            | Stmt::While { span, .. }
            | Stmt::For { span, .. }
            | Stmt::Return(_, span)
            | Stmt::Break(span)
            | Stmt::Continue(span)
            | Stmt::Block(_, span)
            | Stmt::Region { span, .. }
            | Stmt::Destroy { span, .. }
            | Stmt::Unsafe { span, .. }
            | Stmt::Match { span, .. } => *span,
            Stmt::Expr(e) => e.span(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Param {
    pub name: String,
    pub ty: Ty,
    #[allow(dead_code)] // source position, reserved for diagnostics
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct FnDecl {
    pub name: String,
    pub tparams: Vec<String>,
    pub params: Vec<Param>,
    pub ret: Ty,
    pub body: Vec<Stmt>,
    pub span: Span,
    pub is_extern: bool, // extern fn: declared, body comes from the C library
    pub decl_id: DeclId, // S3-A canonical id (file, index) dense, not address
}

#[derive(Debug, Clone)]
pub struct StructDecl {
    pub name: String,
    pub fields: Vec<(String, Ty)>,
    pub span: Span,
    pub decl_id: DeclId,
}

#[derive(Debug, Clone)]
pub struct EnumDecl {
    pub name: String,
    // variant name -> field types (0..=2 fields supported)
    pub variants: Vec<(String, Vec<Ty>)>,
    pub span: Span,
    pub decl_id: DeclId,
}

#[derive(Debug, Clone)]
pub struct MatchArm {
    pub variant: String,      // "_" is the wildcard arm
    pub bindings: Vec<String>,
    pub body: Vec<Stmt>,
}

#[derive(Debug, Clone, Default)]
pub struct Program {
    pub fns: Vec<FnDecl>,
    pub structs: Vec<StructDecl>,
    pub enums: Vec<EnumDecl>,
    pub closure_types: Vec<(Vec<Ty>, Ty)>, // closure sig table
}
