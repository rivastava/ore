use crate::lexer::Span;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum Ty {
    #[default]
    Int,
    Float,
    Bool,
    Str,
    Ptr,     // pointer/array (heap): held in GP registers
    PtrStruct(u32), // array of struct type id
    PtrF,     // array of float
    PtrT(u32), // array of generic type parameter
    Struct(u32), // struct type id
    Closure(u32), // closure type id (indexes program.closure_types)
    Enum(u32), // enum type id
    TypeParam(u32), // generic type parameter (index into fn tparams)
    Void,
}

impl Ty {
    pub fn is_float(&self) -> bool {
        matches!(self, Ty::Float)
    }
    pub fn name(&self) -> &'static str {
        match self {
            Ty::Int => "int",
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
            Ty::Void => "void",
        }
    }
    pub fn is_ptr(&self) -> bool {
        matches!(
            self,
            Ty::Ptr | Ty::PtrStruct(_) | Ty::PtrF | Ty::PtrT(_) | Ty::Enum(_)
        )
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
    CallExpr(Box<Expr>, Vec<Expr>, Span), // call an expression (closure)
    Closure {
        params: Vec<Param>,
        ret: Ty,
        body: Vec<Stmt>,
        span: Span,
    },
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
            | Expr::CallExpr(_, _, s)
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
}

#[derive(Debug, Clone)]
pub struct StructDecl {
    pub name: String,
    pub fields: Vec<(String, Ty)>,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub struct EnumDecl {
    pub name: String,
    // variant name -> field types (0..=2 fields supported)
    pub variants: Vec<(String, Vec<Ty>)>,
    pub span: Span,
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
