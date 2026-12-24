use crate::ast::*;
use crate::lexer::{lex, Span, TokKind, Token, token_name};
// parser supports Handle as move-only via is_copyable (see ast.rs)

pub struct Parser {
    toks: Vec<Token>,
    pos: usize,
    struct_ids: std::collections::HashMap<String, u32>,
    enum_ids: std::collections::HashMap<String, u32>,
    closure_sig_ids: std::collections::HashMap<(Vec<Ty>, Ty), u32>,
    closure_sigs: Vec<(Vec<Ty>, Ty)>,
    cur_tparams: Vec<String>, // type parameters of the function being parsed
    errors: Vec<(String, Span)>, // recovered errors (reported together)
}

type PResult<T> = Result<T, String>;

pub fn parse(src: &str) -> Result<Program, Vec<(String, Span)>> {
    let toks = lex(src).map_err(|e| vec![e])?;
    let mut p = Parser {
        toks,
        pos: 0,
        struct_ids: std::collections::HashMap::new(),
        enum_ids: std::collections::HashMap::new(),
        closure_sig_ids: std::collections::HashMap::new(),
        closure_sigs: Vec::new(),
        cur_tparams: Vec::new(),
        errors: Vec::new(),
    };
    let prog = p.parse_program().map_err(|e| vec![(e, p.cur().span)])?;
    // recovered statement-level errors are reported together
    if !p.errors.is_empty() {
        return Err(p.errors);
    }
    Ok(prog)
}

impl Parser {
    fn cur(&self) -> &Token {
        &self.toks[self.pos]
    }

    fn bump(&mut self) -> Token {
        let t = self.toks[self.pos].clone();
        if self.pos + 1 < self.toks.len() {
            self.pos += 1;
        }
        t
    }

    fn at(&self, k: &TokKind) -> bool {
        std::mem::discriminant(self.cur().kind()) == std::mem::discriminant(k)
    }

    fn at_ident(&self, s: &str) -> bool {
        matches!(&self.cur().kind, TokKind::Ident(n) if n == s)
    }

    fn eat_ident(&mut self, s: &str) -> bool {
        if self.at_ident(s) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn eat(&mut self, k: &TokKind) -> bool {
        if self.at(k) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn expect(&mut self, k: &TokKind, what: &str) -> PResult<()> {
        if self.at(k) {
            self.bump();
            Ok(())
        } else {
            Err(format!(
                "expected {} but found {}",
                what,
                token_name(&self.cur().kind)
            ))
        }
    }

    fn parse_program(&mut self) -> PResult<Program> {
        let mut prog = Program::default();

        // phase 0: register enum names so struct fields may reference them
        let mut depth = 0usize;
        let mut enum_pos: Vec<usize> = Vec::new();
        for (i, t) in self.toks.iter().enumerate() {
            match t.kind() {
                TokKind::LBrace => depth += 1,
                TokKind::RBrace => depth = depth.saturating_sub(1),
                TokKind::Enum if depth == 0 => enum_pos.push(i),
                _ => {}
            }
        }
        for i in &enum_pos {
            let save = self.pos;
            self.pos = *i;
            self.expect(&TokKind::Enum, "'enum'")?;
            let name = match &self.cur().kind {
                TokKind::Ident(n) => n.clone(),
                _ => return Err(format!("expected enum name, found {}", token_name(&self.cur().kind))),
            };
            if self.enum_ids.contains_key(&name) {
                return Err(format!("duplicate enum '{}'", name));
            }
            self.enum_ids.insert(name.clone(), prog.enums.len() as u32);
            prog.enums.push(crate::ast::EnumDecl {
                name,
                variants: vec![],
                span: self.cur().span,
                decl_id: crate::ast::DeclId::new(0, prog.enums.len() as u32),
            });
            self.pos = save;
        }

        // phase 1: collect struct declarations so types can be resolved
        // We scan top-level tokens (brace depth 0) for the 'struct' keyword.
        let mut depth = 0usize;
        let mut struct_pos: Vec<usize> = Vec::new();
        for (i, t) in self.toks.iter().enumerate() {
            match t.kind() {
                TokKind::LBrace => depth += 1,
                TokKind::RBrace => depth = depth.saturating_sub(1),
                TokKind::Struct if depth == 0 => struct_pos.push(i),
                _ => {}
            }
        }
        for i in struct_pos.clone() {
            // pre-register the struct name so self-referential ptr<Node> works
            let save = self.pos;
            self.pos = i;
            self.expect(&TokKind::Struct, "'struct'")?;
            let name = match &self.cur().kind {
                TokKind::Ident(n) => n.clone(),
                _ => return Err(format!("expected struct name, found {}", token_name(&self.cur().kind))),
            };
            if self.struct_ids.contains_key(&name) {
                return Err(format!("duplicate struct '{}'", name));
            }
            self.struct_ids.insert(name.clone(), prog.structs.len() as u32);
            prog.structs.push(crate::ast::StructDecl {
                name,
                fields: vec![],
                span: self.cur().span,
                decl_id: crate::ast::DeclId::new(0, prog.structs.len() as u32),
            });
            self.pos = save;
        }
        for i in struct_pos {
            let save = self.pos;
            self.pos = i;
            let mut sd = self.parse_struct()?;
            // replace the placeholder with the fully parsed decl, preserving canonical DeclId
            let idx = self.struct_ids[&sd.name] as usize;
            sd.decl_id = crate::ast::DeclId::new(0, idx as u32);
            prog.structs[idx] = sd;
            self.pos = save;
        }
        // phase 1.5: parse enum bodies (names already registered in phase 0)
        let mut depth = 0usize;
        let mut enum_pos: Vec<usize> = Vec::new();
        for (i, t) in self.toks.iter().enumerate() {
            match t.kind() {
                TokKind::LBrace => depth += 1,
                TokKind::RBrace => depth = depth.saturating_sub(1),
                TokKind::Enum if depth == 0 => enum_pos.push(i),
                _ => {}
            }
        }
        for i in enum_pos {
            let save = self.pos;
            self.pos = i;
            let mut ed = self.parse_enum()?;
            let idx = self.enum_ids[&ed.name] as usize;
            ed.decl_id = crate::ast::DeclId::new(0, idx as u32);
            prog.enums[idx] = ed;
            self.pos = save;
        }
        // phase 2: functions — also skip `static` decls (ignored at Rust layer; layout.ore handles them via layout)
        while !self.at(&TokKind::Eof) {
            if self.at_ident("static") {
                // static NAME: Ty [= init];
                self.bump();
                if let TokKind::Ident(_) = &self.cur().kind { self.bump(); }
                if self.at(&TokKind::Colon) {
                    self.bump();
                    let _ = self.parse_type();
                    if self.at(&TokKind::Eq) {
                        self.bump();
                        let _ = self.parse_expr();
                    }
                    let _ = self.eat(&TokKind::Semicolon);
                }
                continue;
            }
            if self.at_ident("extern") {
                let nxt = self.toks.get(self.pos + 1).map(|t| t.kind.clone());
                if matches!(nxt, Some(TokKind::Ident(ref n)) if n == "static") || matches!(nxt, Some(_)) && false {
                    // extern static NAME: Ty;
                    self.bump(); // extern
                    if self.at_ident("static") { self.bump(); }
                    if let TokKind::Ident(_) = &self.cur().kind { self.bump(); }
                    if self.at(&TokKind::Colon) {
                        self.bump();
                        let _ = self.parse_type();
                        let _ = self.eat(&TokKind::Semicolon);
                    }
                    continue;
                }
                // otherwise extern fn — let parse_fn handle extern
            }
            if self.at(&TokKind::Struct) {
                self.parse_struct()?; // skip, already collected
                continue;
            }
            if self.at(&TokKind::Enum) {
                self.parse_enum()?; // skip, already collected
                continue;
            }
            if self.at(&TokKind::Trait) {
                // trait Eq<T> { fn eq(...); } — minimal witness, not chalk/SLG
                self.bump();
                if let TokKind::Ident(_) = &self.cur().kind { self.bump(); }
                if self.at(&TokKind::Lt) {
                    self.bump();
                    while !self.at(&TokKind::Gt) && !self.at(&TokKind::Eof) { self.bump(); }
                    self.eat(&TokKind::Gt);
                }
                if self.at(&TokKind::LBrace) {
                    self.bump();
                    let mut depth: i32 = 1;
                    while depth > 0 && !self.at(&TokKind::Eof) {
                        if self.at(&TokKind::LBrace) { depth += 1; }
                        if self.at(&TokKind::RBrace) { depth -= 1; }
                        self.bump();
                    }
                }
                continue;
            }
            if self.at(&TokKind::Impl) {
                self.bump();
                while !self.at(&TokKind::LBrace) && !self.at(&TokKind::Eof) { self.bump(); }
                if self.at(&TokKind::LBrace) {
                    self.bump();
                    let mut depth: i32 = 1;
                    while depth > 0 && !self.at(&TokKind::Eof) {
                        if self.at(&TokKind::LBrace) { depth += 1; }
                        if self.at(&TokKind::RBrace) { depth -= 1; }
                        self.bump();
                    }
                }
                continue;
            }

            match self.parse_fn() {
                Ok(mut f) => {
                    // S3-A canonical DeclId: dense index at parse time, not address
                    f.decl_id = crate::ast::DeclId::new(0, prog.fns.len() as u32);
                    prog.fns.push(f);
                },
                Err(e) => {
                    let sp = self.cur().span;
                    self.errors.push((e, sp));
                    // resynchronize to the next top-level keyword
                    let before = self.pos;
                    self.sync_to_stmt_end();
                    // Guarantee progress: a stray top-level '}' (or any token
                    // the sync leaves in place) would otherwise re-parse the
                    // same failing construct forever.
                    if self.pos == before {
                        self.bump();
                    }
                }
            }
        }
        prog.closure_types = std::mem::take(&mut self.closure_sigs);
        Ok(prog)
    }

    fn parse_struct(&mut self) -> PResult<crate::ast::StructDecl> {
        let span = self.cur().span;
        self.expect(&TokKind::Struct, "'struct'")?;
        let name = match &self.cur().kind {
            TokKind::Ident(n) => n.clone(),
            _ => return Err(format!("expected struct name, found {}", token_name(&self.cur().kind))),
        };
        self.bump();
        self.expect(&TokKind::LBrace, "'{'")?;
        let mut fields = Vec::new();
        while !self.at(&TokKind::RBrace) && !self.at(&TokKind::Eof) {
            let fname = match &self.cur().kind {
                TokKind::Ident(n) => n.clone(),
                _ => return Err(format!("expected field name, found {}", token_name(&self.cur().kind))),
            };
            self.bump();
            self.expect(&TokKind::Colon, "':'")?;
            let ty = self.parse_type()?;
            fields.push((fname, ty));
            if !self.eat(&TokKind::Comma) {
                break;
            }
        }
        self.expect(&TokKind::RBrace, "'}'")?;
        Ok(crate::ast::StructDecl { name, fields, span, decl_id: crate::ast::DeclId::new(0, 0) })
    }

    fn parse_enum(&mut self) -> PResult<crate::ast::EnumDecl> {
        let span = self.cur().span;
        self.expect(&TokKind::Enum, "'enum'")?;
        let name = match &self.cur().kind {
            TokKind::Ident(n) => n.clone(),
            _ => return Err(format!("expected enum name, found {}", token_name(&self.cur().kind))),
        };
        self.bump();
        self.expect(&TokKind::LBrace, "'{'")?;
        let mut variants = Vec::new();
        while !self.at(&TokKind::RBrace) && !self.at(&TokKind::Eof) {
            let vname = match &self.cur().kind {
                TokKind::Ident(n) => n.clone(),
                _ => return Err(format!(
                    "expected variant name, found {}",
                    token_name(&self.cur().kind)
                )),
            };
            self.bump();
            let mut fields = Vec::new();
            if self.at(&TokKind::LParen) {
                self.bump();
                if !self.at(&TokKind::RParen) {
                    loop {
                        // skip the field name (we only need the types)
                        match &self.cur().kind {
                            TokKind::Ident(_) => {}
                            _ => {
                                return Err(format!(
                                    "expected field name, found {}",
                                    token_name(&self.cur().kind)
                                ))
                            }
                        }
                        self.bump();
                        self.expect(&TokKind::Colon, "':'")?;
                        let ty = self.parse_type()?;
                        fields.push(ty);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RParen, "')'")?;
            }
            if fields.len() > 8 {
                return Err(format!(
                    "variant '{}' has {} fields; enums support at most 8 payload fields",
                    vname,
                    fields.len()
                ));
            }
            variants.push((vname, fields));
            if !self.eat(&TokKind::Comma) {
                break;
            }
        }
        self.expect(&TokKind::RBrace, "'}'")?;
        Ok(crate::ast::EnumDecl { name, variants, span, decl_id: crate::ast::DeclId::new(0, 0) })
    }

    // match (expr) { Variant(a, b) => { ... }, _ => { ... } }
    fn parse_match_stmt(&mut self, span: crate::lexer::Span) -> PResult<Stmt> {
        self.expect(&TokKind::Match, "'match'")?;
        self.expect(&TokKind::LParen, "'('")?;
        let expr = self.parse_expr()?;
        self.expect(&TokKind::RParen, "')'")?;
        self.expect(&TokKind::LBrace, "'{'")?;
        let mut arms = Vec::new();
        while !self.at(&TokKind::RBrace) && !self.at(&TokKind::Eof) {
            let vname = match &self.cur().kind {
                TokKind::Ident(n) => n.clone(),
                _ => {
                    return Err(format!(
                        "expected variant name or '_' in match arm, found {}",
                        token_name(&self.cur().kind)
                    ))
                }
            };
            self.bump();
            let mut bindings = Vec::new();
            if self.at(&TokKind::LParen) {
                self.bump();
                if !self.at(&TokKind::RParen) {
                    loop {
                        let b = match &self.cur().kind {
                            TokKind::Ident(n) => n.clone(),
                            _ => {
                                return Err(format!(
                                    "expected binding name in match arm, found {}",
                                    token_name(&self.cur().kind)
                                ))
                            }
                        };
                        self.bump();
                        bindings.push(b);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RParen, "')'")?;
            }
            self.expect(&TokKind::FatArrow, "'=>'")?;
            self.expect(&TokKind::LBrace, "'{'")?;
            let body = self.parse_block_body()?;
            arms.push(crate::ast::MatchArm {
                variant: vname,
                bindings,
                body,
            });
            // arms may be comma- or newline-separated
            self.eat(&TokKind::Comma);
        }
        self.expect(&TokKind::RBrace, "'}'")?;
        Ok(Stmt::Match { expr, arms, span })
    }

    // Heuristic: is the token at `pos` the start of a type argument list?
    // Used to distinguish `name<T>` (generic call) from `name < expr`.
    fn looks_like_type_arg(&self, pos: usize) -> bool {
        match self.toks.get(pos).map(|t| t.kind()) {
            Some(TokKind::IntTy)
            | Some(TokKind::FloatTy)
            | Some(TokKind::BoolTy)
            | Some(TokKind::StrTy)
            | Some(TokKind::PtrTy)
            | Some(TokKind::Fn) => true,
            Some(TokKind::Ident(n)) => {
                self.struct_ids.contains_key(n) || self.cur_tparams.contains(n)
            }
            _ => false,
        }
    }

    fn parse_fn(&mut self) -> PResult<FnDecl> {
        let span = self.cur().span;
        let is_extern = self.eat(&TokKind::Extern);
        self.expect(&TokKind::Fn, "'fn'")?;
        let name = match &self.cur().kind {
            TokKind::Ident(n) => n.clone(),
            _ => return Err(format!("expected function name, found {}", token_name(&self.cur().kind))),
        };
        self.bump();
        // optional generic type parameters: fn name<T, U>(...)
        let mut tparams = Vec::new();
        if self.at(&TokKind::Lt) {
            self.bump();
            loop {
                let tp = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!(
                        "expected type parameter name, found {}",
                        token_name(&self.cur().kind)
                    )),
                };
                self.bump();
                // S3-D bound `T:Eq` – consume `:Trait` if present
                if self.at(&TokKind::Colon) {
                    self.bump();
                    if let TokKind::Ident(_) = &self.cur().kind { self.bump(); }
                    else if self.at(&TokKind::Trait) || self.at(&TokKind::Impl) { self.bump(); }
                }
                tparams.push(tp);
                if !self.eat(&TokKind::Comma) {
                    break;
                }
            }
            self.expect(&TokKind::Gt, "'>'")?;
        }
        let save_tp = std::mem::take(&mut self.cur_tparams);
        self.cur_tparams = tparams.clone();
        self.expect(&TokKind::LParen, "'('")?;
        let mut params = Vec::new();
        if !self.at(&TokKind::RParen) {
            loop {
                let pspan = self.cur().span;
                let pname = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected parameter name, found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                self.expect(&TokKind::Colon, "':'")?;
                let ty = self.parse_type()?;
                params.push(Param { name: pname, ty, span: pspan });
                if !self.eat(&TokKind::Comma) {
                    break;
                }
            }
        }
        self.expect(&TokKind::RParen, "')'")?;
        let ret = if self.eat(&TokKind::Arrow) {
            self.parse_type()?
        } else {
            Ty::Void
        };
        if is_extern {
            // extern fn foo(...) -> T ;  — no body, provided by the C library
            self.eat(&TokKind::Semicolon);
            self.cur_tparams = save_tp;
            return Ok(FnDecl {
                name,
                tparams,
                params,
                ret,
                body: Vec::new(),
                span,
                is_extern: true,
                decl_id: crate::ast::DeclId::new(0, 0),
            });
        }
        self.expect(&TokKind::LBrace, "'{'")?;
        let body = self.parse_block_body()?;
        self.cur_tparams = save_tp;
        Ok(FnDecl { name, tparams, params, ret, body, span, is_extern: false, decl_id: crate::ast::DeclId::new(0, 0) })
    }

    fn parse_type(&mut self) -> PResult<Ty> {
        // Borrow type: &T / &mut T
        if self.at(&TokKind::Amp) {
            self.bump(); // &
            let is_mut = if self.at(&TokKind::Mut) {
                self.bump();
                true
            } else if self.at_ident("mut") {
                self.bump();
                true
            } else { false };
            let inner = self.parse_type()?;
            return Ok(if is_mut { crate::ast::ref_mut_intern(inner) } else { crate::ast::ref_intern(inner) });
        }
        // Fixed-size array type: [N]T  recursive, N in 1..1_048_576
        if self.at(&TokKind::LBracket) {
            self.bump(); // '['
            let len = match &self.cur().kind {
                TokKind::Int(v) => *v,
                _ => return Err(format!("expected array length, found {}", token_name(&self.cur().kind))),
            };
            self.bump();
            self.expect(&TokKind::RBracket, "']'")?;
            if len < 1 || len > 1_048_576 {
                return Err(format!("array size {} out of range (1..1048576)", len));
            }
            let elem = self.parse_type()?;
            return Ok(crate::ast::array_intern(len, elem));
        }
        // Slice<T>  — fat {ptr,len} 16B, distinct Ty
        if self.at_ident("Slice") {
            if let Some(TokKind::Lt) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                self.bump(); // Slice
                self.bump(); // <
                let inner = self.parse_type()?;
                // optional Space param for wrong-space slice tests: Slice<T, Space>
                if self.eat(&TokKind::Comma) {
                    let space_name = match &self.cur().kind {
                        TokKind::Ident(n) => n.clone(),
                        _ => return Err(format!("expected Space name after ',' in Slice<>, found {}", token_name(&self.cur().kind))),
                    };
                    self.bump();
                    let space = crate::ast::Space::from_str(&space_name).ok_or_else(|| format!("unknown Space '{}' in Slice<>, expected one of Heap,TaskImage,DYN,Device,PageTable,AllocArena,GuardPage", space_name))?;
                    self.expect(&TokKind::Gt, "'>'")?;
                    // Space for Slice is tracked via provenance, but type still Slice<T>
                    // We could encode Space via Slice table extension, but for now keep elem-only
                    let _ = space;
                    return Ok(crate::ast::slice_intern(inner));
                }
                self.expect(&TokKind::Gt, "'>'")?;
                return Ok(crate::ast::slice_intern(inner));
            }
        }
        // Arena type
        if self.at(&TokKind::Arena) {
            self.bump();
            return Ok(Ty::Arena);
        }
        // Cap type (S2.5: opaque move-only authority handle)
        if self.at(&TokKind::Cap) {
            self.bump();
            return Ok(Ty::Cap);
        }
        // Atomic<T> type (S2.6)
        if self.at_ident("Atomic") {
            if let Some(TokKind::Lt) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                self.bump(); // Atomic
                self.bump(); // <
                let inner = self.parse_type()?;
                self.expect(&TokKind::Gt, "'>'")?;
                return Ok(crate::ast::atomic_intern(inner));
            }
        }
        let t = match self.cur().kind {
            TokKind::IntTy => Ty::Int,
            TokKind::FloatTy => Ty::Float,
            TokKind::BoolTy => Ty::Bool,
            TokKind::StrTy => Ty::Str,
            TokKind::PtrTy => {
                // ptr<T> or ptr<T,Space>  (default Heap)
                if let Some(TokKind::Lt) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                    self.bump(); // ptr
                    self.bump(); // <
                    let inner = self.parse_type()?;
                    if self.at(&TokKind::Comma) {
                        self.bump(); // ,
                        let space_name = match &self.cur().kind {
                            TokKind::Ident(n) => n.clone(),
                            _ => return Err(format!("expected Space name after ',' in ptr<>, found {}", token_name(&self.cur().kind))),
                        };
                        self.bump();
                        let space = crate::ast::Space::from_str(&space_name).ok_or_else(|| format!("unknown Space '{}' in ptr<>, expected one of Heap,TaskImage,DYN,Device,PageTable,AllocArena,GuardPage", space_name))?;
                        self.expect(&TokKind::Gt, "'>'")?;
                        return Ok(crate::ast::ptr_space_intern(inner, space));
                    }
                    self.expect(&TokKind::Gt, "'>'")?;
                    // legacy mapping for backward compat
                    match inner {
                        Ty::Struct(id) => return Ok(Ty::PtrStruct(id)),
                        Ty::TypeParam(idx) => return Ok(Ty::PtrT(idx)),
                        Ty::Float | Ty::F32 | Ty::F64 => return Ok(Ty::PtrF),
                        _ => {
                            // generic ptr<T> where T is primitive or Slice etc. -> encode as PtrSpace<T,Heap>
                            return Ok(crate::ast::ptr_space_intern(inner, crate::ast::Space::Heap));
                        }
                    }
                }
                Ty::Ptr
            }
            TokKind::Fn => {
                // closure type: fn(param: T, ...) -> R
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let mut ptypes = Vec::new();
                if !self.at(&TokKind::RParen) {
                    loop {
                        // parameter may have a name (ignored) or just a type
                        if let TokKind::Ident(_) = &self.cur().kind {
                            if let Some(TokKind::Colon) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                                self.bump();
                                self.bump();
                            }
                        }
                        ptypes.push(self.parse_type()?);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RParen, "')'")?;
                let ret = if self.eat(&TokKind::Arrow) {
                    self.parse_type()?
                } else {
                    Ty::Void
                };
                let sig = (ptypes, ret);
                let id = match self.closure_sig_ids.get(&sig) {
                    Some(&id) => id,
                    None => {
                        let id = self.closure_sigs.len() as u32;
                        self.closure_sig_ids.insert(sig.clone(), id);
                        self.closure_sigs.push(sig);
                        id
                    }
                };
                return Ok(Ty::Closure(id));
            }
            _ => {
                // primitive width types as Ident (i8..f64)
                if let TokKind::Ident(n) = &self.cur().kind {
                    match n.as_str() {
                        "i8" => {
                            self.bump();
                            return Ok(Ty::I8);
                        }
                        "i16" => {
                            self.bump();
                            return Ok(Ty::I16);
                        }
                        "i32" => {
                            self.bump();
                            return Ok(Ty::I32);
                        }
                        "i64" => {
                            self.bump();
                            return Ok(Ty::I64);
                        }
                        "u8" => {
                            self.bump();
                            return Ok(Ty::U8);
                        }
                        "u16" => {
                            self.bump();
                            return Ok(Ty::U16);
                        }
                        "u32" => {
                            self.bump();
                            return Ok(Ty::U32);
                        }
                        "u64" => {
                            self.bump();
                            return Ok(Ty::U64);
                        }
                        "isize" => {
                            self.bump();
                            return Ok(Ty::Isize);
                        }
                        "usize" => {
                            self.bump();
                            return Ok(Ty::Usize);
                        }
                        "char" => {
                            self.bump();
                            return Ok(Ty::Char);
                        }
                        "f32" => {
                            self.bump();
                            return Ok(Ty::F32);
                        }
                        "f64" => {
                            self.bump();
                            return Ok(Ty::F64);
                        }
                        _ => {}
                    }
                }
                // struct/enum type name or generic type parameter
                if let TokKind::Ident(n) = &self.cur().kind {
                    if let Some(&id) = self.struct_ids.get(n) {
                        self.bump();
                        return Ok(Ty::Struct(id));
                    }
                    if let Some(&id) = self.enum_ids.get(n) {
                        self.bump();
                        return Ok(Ty::Enum(id));
                    }
                    if let Some(pos) = self.cur_tparams.iter().position(|t| t == n) {
                        self.bump();
                        return Ok(Ty::TypeParam(pos as u32));
                    }
                    return Err(format!(
                        "unknown type '{}'",
                        token_name(&self.cur().kind)
                    ));
                }
                return Err(format!("expected type, found {}", token_name(&self.cur().kind)));
            }
        };
        self.bump();
        Ok(t)
    }

    fn parse_block_body(&mut self) -> PResult<Vec<Stmt>> {
        let mut stmts = Vec::new();
        while !self.at(&TokKind::RBrace) && !self.at(&TokKind::Eof) {
            match self.parse_stmt() {
                Ok(s) => stmts.push(s),
                Err(e) => {
                    // record the error and resynchronize to the next ';' or '}'
                    let sp = self.cur().span;
                    self.errors.push((e, sp));
                    self.sync_to_stmt_end();
                }
            }
        }
        let _ = self.expect(&TokKind::RBrace, "'}'")?;
        Ok(stmts)
    }

    // Skip tokens until the end of the current statement (a ';' or a '}' at
    // the enclosing brace depth) so parsing can continue after an error.
    fn sync_to_stmt_end(&mut self) {
        let mut depth = 0usize;
        while !self.at(&TokKind::Eof) {
            match self.cur().kind {
                TokKind::LBrace => depth += 1,
                TokKind::RBrace => {
                    if depth == 0 {
                        return; // leave the '}' for the block parser
                    }
                    depth -= 1;
                }
                TokKind::Semicolon if depth == 0 => {
                    self.bump();
                    return;
                }
                _ => {}
            }
            self.bump();
        }
    }

    fn parse_stmt(&mut self) -> PResult<Stmt> {
        let span = self.cur().span;
        match &self.cur().kind {
            TokKind::Unsafe => {
                self.bump(); // unsafe
                // unsafe(cap) { ... }  or  unsafe { ... } (missing cap -> error later in s2)
                let cap = if self.eat(&TokKind::LParen) {
                    let name = match &self.cur().kind {
                        TokKind::Ident(n) => n.clone(),
                        TokKind::Cap => "Cap".to_string(),
                        _ => return Err(format!("expected cap variable in unsafe(), found {}", token_name(&self.cur().kind))),
                    };
                    self.bump();
                    self.expect(&TokKind::RParen, "')'")?;
                    name
                } else if self.at(&TokKind::Cap) {
                    self.bump();
                    // unsafe Cap { ... } syntax - no named cap, use placeholder
                    "".to_string()
                } else {
                    // bare unsafe { ... } - missing cap, will be flagged by s2
                    "".to_string()
                };
                self.expect(&TokKind::LBrace, "'{'")?;
                let body = self.parse_block_body()?;
                return Ok(Stmt::Unsafe { cap, body, span });
            }
            TokKind::Region => {
                self.bump();
                let arena_name = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected arena name after 'region', found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                self.expect(&TokKind::LBrace, "'{'")?;
                let body = self.parse_block_body()?;
                return Ok(Stmt::Region { arena: arena_name, body, span });
            }
            TokKind::Destroy => {
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let arena_name = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected arena variable in destroy(), found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                self.expect(&TokKind::RParen, "')'")?;
                self.expect(&TokKind::Semicolon, "';'")?;
                return Ok(Stmt::Destroy { arena: arena_name, span });
            }
            TokKind::Let | TokKind::Var => {
                let mutable = matches!(self.cur().kind, TokKind::Var);
                self.bump();
                let name = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected variable name, found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                let ty = if self.eat(&TokKind::Colon) {
                    Some(self.parse_type()?)
                } else {
                    None
                };
                // `let a: [4]u8;` or `var s: S;` without initializer is allowed for stack-allocated types
                // (front.ore handles via slot; Rust allocates heap of sizeof(ty) and ignores init)
                if self.at(&TokKind::Semicolon) {
                    self.bump();
                    let dummy = Expr::Null(span);
                    return Ok(Stmt::Let { name, ty, init: dummy, mutable, span });
                }
                self.expect(&TokKind::Eq, "'='")?;
                let init = self.parse_expr()?;
                self.expect(&TokKind::Semicolon, "';'")?;
                Ok(Stmt::Let { name, ty, init, mutable, span })
            }
            TokKind::If => {
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let cond = self.parse_expr()?;
                self.expect(&TokKind::RParen, "')'")?;
                self.expect(&TokKind::LBrace, "'{'")?;
                let then_body = self.parse_block_body()?;
                let else_body = if self.eat(&TokKind::Else) {
                    if self.at(&TokKind::If) {
                        let inner = self.parse_stmt()?;
                        Some(vec![inner])
                    } else {
                        self.expect(&TokKind::LBrace, "'{'")?;
                        Some(self.parse_block_body()?)
                    }
                } else {
                    None
                };
                Ok(Stmt::If { cond, then_body, else_body, span })
            }
            TokKind::Match => self.parse_match_stmt(span),
            TokKind::While => {
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let cond = self.parse_expr()?;
                self.expect(&TokKind::RParen, "')'")?;
                self.expect(&TokKind::LBrace, "'{'")?;
                let body = self.parse_block_body()?;
                Ok(Stmt::While { cond, body, span })
            }
            TokKind::For => {
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let init = if self.at(&TokKind::Semicolon) {
                    self.bump();
                    None
                } else {
                    Some(Box::new(self.parse_stmt()?))
                };
                let cond = if self.at(&TokKind::Semicolon) {
                    self.bump();
                    None
                } else {
                    let c = Some(self.parse_expr()?);
                    self.expect(&TokKind::Semicolon, "';'")?;
                    c
                };
                let step = if self.at(&TokKind::RParen) {
                    None
                } else {
                    Some(self.parse_for_step()?)
                };
                self.expect(&TokKind::RParen, "')'")?;
                self.expect(&TokKind::LBrace, "'{'")?;
                let body = self.parse_block_body()?;
                Ok(Stmt::For { init, cond, step, body, span })
            }
            TokKind::Return => {
                self.bump();
                let val = if self.at(&TokKind::Semicolon) {
                    None
                } else {
                    Some(self.parse_expr()?)
                };
                self.expect(&TokKind::Semicolon, "';'")?;
                Ok(Stmt::Return(val, span))
            }
            TokKind::Break => {
                self.bump();
                self.expect(&TokKind::Semicolon, "';'")?;
                Ok(Stmt::Break(span))
            }
            TokKind::Continue => {
                self.bump();
                self.expect(&TokKind::Semicolon, "';'")?;
                Ok(Stmt::Continue(span))
            }
            TokKind::LBrace => {
                self.bump();
                let body = self.parse_block_body()?;
                Ok(Stmt::Block(body, span))
            }
            _ => {
                // assignment statement: ident '=' expr, or expr (possibly a[i] = v)
                if let TokKind::Ident(name) = &self.cur().kind {
                    if let Some(TokKind::Eq) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                        let name = name.clone();
                        self.bump();
                        self.bump();
                        let expr = self.parse_expr()?;
                        self.expect(&TokKind::Semicolon, "';'")?;
                        return Ok(Stmt::Assign { name, expr, span });
                    }
                }
                let e = self.parse_expr()?;
                // array element assignment: base[index] = value
                if let TokKind::Eq = self.cur().kind {
                    if let Expr::Index(base, index, _) = &e {
                        let base = base.clone();
                        let index = index.clone();
                        self.bump();
                        let value = self.parse_expr()?;
                        self.expect(&TokKind::Semicolon, "';'")?;
                        return Ok(Stmt::Set {
                            base,
                            index,
                            value,
                            span,
                        });
                    }
                    // struct field assignment: base.field = value
                    if let Expr::Field(base, field, _) = &e {
                        let base = base.clone();
                        let field = field.clone();
                        self.bump();
                        let value = self.parse_expr()?;
                        self.expect(&TokKind::Semicolon, "';'")?;
                        return Ok(Stmt::FieldSet {
                            base,
                            field,
                            value,
                            span,
                        });
                    }
                }
                self.expect(&TokKind::Semicolon, "';'")?;
                Ok(Stmt::Expr(e))
            }
        }
    }

    fn parse_expr(&mut self) -> PResult<Expr> {
        self.parse_bin(0)
    }

    fn binop_prec(k: &TokKind) -> Option<(u8, BinOp)> {
        let p = match k {
            TokKind::PipePipe => (1, BinOp::Or),
            TokKind::AmpAmp => (2, BinOp::And),
            TokKind::Pipe => (3, BinOp::BitOr),
            TokKind::Caret => (4, BinOp::BitXor),
            TokKind::Amp => (5, BinOp::BitAnd),
            TokKind::EqEq => (6, BinOp::Eq),
            TokKind::Ne => (6, BinOp::Ne),
            TokKind::Lt => (7, BinOp::Lt),
            TokKind::Le => (7, BinOp::Le),
            TokKind::Gt => (7, BinOp::Gt),
            TokKind::Ge => (7, BinOp::Ge),
            TokKind::Shl => (8, BinOp::Shl),
            TokKind::Shr => (8, BinOp::Shr),
            TokKind::Plus => (9, BinOp::Add),
            TokKind::Minus => (9, BinOp::Sub),
            TokKind::Star => (10, BinOp::Mul),
            TokKind::Slash => (10, BinOp::Div),
            TokKind::Percent => (10, BinOp::Mod),
            _ => return None,
        };
        Some(p)
    }

    fn parse_bin(&mut self, min_prec: u8) -> PResult<Expr> {
        let mut lhs = self.parse_unary()?;
        loop {
            let k = self.cur().kind.clone();
            match Self::binop_prec(&k) {
                Some((prec, op)) if prec >= min_prec => {
                    self.bump();
                    let rhs = self.parse_bin(prec + 1)?;
                    let span = lhs.span();
                    lhs = Expr::Bin(op, Box::new(lhs), Box::new(rhs), span);
                }
                _ => break,
            }
        }
        Ok(lhs)
    }

    fn parse_for_step(&mut self) -> PResult<Expr> {
        // allow 'name = expr' as a for-step (lowered as assignment)
        if let TokKind::Ident(name) = &self.cur().kind {
            if let Some(TokKind::Eq) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                let name = name.clone();
                let span = self.cur().span;
                self.bump();
                self.bump();
                let expr = self.parse_expr()?;
                return Ok(Expr::Assign(name, Box::new(expr), span));
            }
        }
        if self.at(&TokKind::RParen) {
            return Err("expected expression but found ')'".to_string());
        }
        self.parse_expr()
    }

    fn parse_unary_no_as(&mut self) -> PResult<Expr> {
        let span = self.cur().span;
        match &self.cur().kind {
            TokKind::Minus => {
                self.bump();
                let e = self.parse_unary_no_as()?;
                Ok(Expr::Un(UnOp::Neg, Box::new(e), span))
            }
            TokKind::Bang => {
                self.bump();
                let e = self.parse_unary_no_as()?;
                Ok(Expr::Un(UnOp::Not, Box::new(e), span))
            }
            TokKind::Tilde => {
                self.bump();
                let e = self.parse_unary_no_as()?;
                Ok(Expr::Un(UnOp::BitNot, Box::new(e), span))
            }
            TokKind::Amp => {
                self.bump();
                let is_mut = if self.at(&TokKind::Mut) {
                    self.bump();
                    true
                } else if self.at_ident("mut") {
                    self.bump();
                    true
                } else { false };
                let inner = self.parse_unary_no_as()?;
                Ok(Expr::Ref { mutable: is_mut, expr: Box::new(inner), span })
            }
            TokKind::Star => {
                self.bump();
                let inner = self.parse_unary_no_as()?;
                Ok(Expr::Deref(Box::new(inner), span))
            }
            _ => {
                let mut e = self.parse_primary()?;
                loop {
                    if self.at(&TokKind::LBracket) {
                        self.bump();
                        let idx = self.parse_expr()?;
                        self.expect(&TokKind::RBracket, "']'")?;
                        let s = e.span();
                        e = Expr::Index(Box::new(e), Box::new(idx), s);
                    } else if self.at(&TokKind::Dot) {
                        self.bump();
                        let fname = match &self.cur().kind {
                            TokKind::Ident(n) => n.clone(),
                            _ => return Err(format!("expected field name, found {}", token_name(&self.cur().kind))),
                        };
                        self.bump();
                        let s = e.span();
                        e = Expr::Field(Box::new(e), fname, s);
                    } else if self.at(&TokKind::Lt) && matches!(&e, Expr::Field(_, fname, _) if fname == "alloc") && self.looks_like_type_arg(self.pos + 1) {
                        // arena.alloc<T>(val)
                        self.bump(); // <
                        let ty = self.parse_type()?;
                        self.expect(&TokKind::Gt, "'>'")?;
                        self.expect(&TokKind::LParen, "'('")?;
                        let val = self.parse_expr()?;
                        self.expect(&TokKind::RParen, "')'")?;
                        let arena_name = if let Expr::Field(base, _, _) = &e {
                            if let Expr::Var(n, _) = &**base {
                                n.clone()
                            } else {
                                return Err("arena alloc base must be variable".to_string());
                            }
                        } else {
                            return Err("invalid arena alloc".to_string());
                        };
                        let sp = e.span();
                        e = Expr::ArenaAlloc { arena: arena_name, ty, val: Box::new(val), span: sp };
                    } else if self.at(&TokKind::LParen) {
                        let base = e;
                        self.bump();
                        let mut args = Vec::new();
                        if !self.at(&TokKind::RParen) {
                            loop {
                                args.push(self.parse_expr()?);
                                if !self.eat(&TokKind::Comma) {
                                    break;
                                }
                            }
                        }
                        self.expect(&TokKind::RParen, "')'")?;
                        let s = base.span();
                        e = Expr::CallExpr(Box::new(base), args, s);
                    } else { break; }
                }
                Ok(e)
            }
        }
    }

    fn parse_unary(&mut self) -> PResult<Expr> {
        let mut e = self.parse_unary_no_as()?;
        loop {
            if self.at_ident("as") {
                self.bump();
                let ty = self.parse_type()?;
                let s = e.span();
                e = Expr::Cast(ty, Box::new(e), s);
            } else { break; }
        }
        // also handle postfix Index/Field/Call that may follow a cast? e.g., (x as ptr)[0]
        // The inner parse_unary_no_as already handled Index/Field/Call for primary, but after a Cast we may have further Index
        loop {
            if self.at(&TokKind::LBracket) {
                self.bump();
                let idx = self.parse_expr()?;
                self.expect(&TokKind::RBracket, "']'")?;
                let s = e.span();
                e = Expr::Index(Box::new(e), Box::new(idx), s);
            } else if self.at(&TokKind::Dot) {
                self.bump();
                let fname = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected field name, found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                let s = e.span();
                e = Expr::Field(Box::new(e), fname, s);
            } else if self.at(&TokKind::Lt) && matches!(&e, Expr::Field(_, fname, _) if fname == "alloc") && self.looks_like_type_arg(self.pos + 1) {
                self.bump(); // <
                let ty = self.parse_type()?;
                self.expect(&TokKind::Gt, "'>'")?;
                self.expect(&TokKind::LParen, "'('")?;
                let val = self.parse_expr()?;
                self.expect(&TokKind::RParen, "')'")?;
                let arena_name = if let Expr::Field(base, _, _) = &e {
                    if let Expr::Var(n, _) = &**base {
                        n.clone()
                    } else {
                        return Err("arena alloc base must be variable".to_string());
                    }
                } else {
                    return Err("invalid arena alloc".to_string());
                };
                let sp = e.span();
                e = Expr::ArenaAlloc { arena: arena_name, ty, val: Box::new(val), span: sp };
            } else if self.at(&TokKind::LParen) {
                let base = e;
                self.bump();
                let mut args = Vec::new();
                if !self.at(&TokKind::RParen) {
                    loop {
                        args.push(self.parse_expr()?);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RParen, "')'")?;
                let s = base.span();
                e = Expr::CallExpr(Box::new(base), args, s);
            } else { break; }
        }
        Ok(e)
    }

    fn parse_primary(&mut self) -> PResult<Expr> {
        let span = self.cur().span;
        let t = self.cur().kind.clone();
        match t {
            TokKind::Int(v) => {
                self.bump();
                Ok(Expr::Int(v, span))
            }
            TokKind::Float(v) => {
                self.bump();
                // float suffix f32/f64 as part of literal: 1.0f32 -> Cast to that type
                if let TokKind::Ident(n) = &self.cur().kind {
                    if n == "f32" || n == "f64" {
                        let ty = if n == "f32" { Ty::F32 } else { Ty::F64 };
                        self.bump();
                        return Ok(Expr::Cast(ty, Box::new(Expr::Float(v, span)), span));
                    }
                }
                Ok(Expr::Float(v, span))
            }
            TokKind::True => {
                self.bump();
                Ok(Expr::Bool(true, span))
            }
            TokKind::False => {
                self.bump();
                Ok(Expr::Bool(false, span))
            }
            TokKind::Str(s) => {
                self.bump();
                Ok(Expr::Str(s, span))
            }
            TokKind::Null => {
                self.bump();
                Ok(Expr::Null(span))
            }
            TokKind::Fn => {
                // closure literal: fn(params) -> T { body }
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let mut params = Vec::new();
                if !self.at(&TokKind::RParen) {
                    loop {
                        let pspan = self.cur().span;
                        let pname = match &self.cur().kind {
                            TokKind::Ident(n) => n.clone(),
                            _ => return Err(format!(
                                "expected parameter name, found {}",
                                token_name(&self.cur().kind)
                            )),
                        };
                        self.bump();
                        self.expect(&TokKind::Colon, "':'")?;
                        let ty = self.parse_type()?;
                        params.push(Param { name: pname, ty, span: pspan });
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RParen, "')'")?;
                let ret = if self.eat(&TokKind::Arrow) {
                    self.parse_type()?
                } else {
                    Ty::Void
                };
                // optional explicit captures list: captures[cap1, cap2] — S3-C explicit, ignored for inference
                if self.at_ident("captures") {
                    self.bump(); // captures
                    self.expect(&TokKind::LBracket, "'['")?;
                    while !self.at(&TokKind::RBracket) && !self.at(&TokKind::Eof) {
                        match &self.cur().kind {
                            TokKind::Ident(_) => { self.bump(); }
                            _ => return Err(format!("expected capture name, found {}", token_name(&self.cur().kind))),
                        }
                        if !self.eat(&TokKind::Comma) { break; }
                    }
                    self.expect(&TokKind::RBracket, "']'")?;
                }
                self.expect(&TokKind::LBrace, "'{'")?;
                let body = self.parse_block_body()?;
                Ok(Expr::Closure { params, ret, body, span })
            }
            TokKind::LParen => {
                self.bump();
                let e = self.parse_expr()?;
                self.expect(&TokKind::RParen, "')'")?;
                Ok(e)
            }
            TokKind::IntTy | TokKind::FloatTy | TokKind::BoolTy | TokKind::StrTy | TokKind::PtrTy => {
                // cast: int(x), float(x), bool(x), str(x)
                let ty = self.parse_type()?;
                self.expect(&TokKind::LParen, "'('")?;
                let e = self.parse_expr()?;
                self.expect(&TokKind::RParen, "')'")?;
                Ok(Expr::Cast(ty, Box::new(e), span))
            }
            TokKind::LBracket => {
                self.bump();
                let mut elems = Vec::new();
                if !self.at(&TokKind::RBracket) {
                    loop {
                        elems.push(self.parse_expr()?);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                }
                self.expect(&TokKind::RBracket, "']'")?;
                Ok(Expr::Arr(elems, span))
            }
            TokKind::New => {
                self.bump();
                let tname = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => {
                        return Err(format!(
                            "expected type name after 'new', found {}",
                            token_name(&self.cur().kind)
                        ))
                    }
                };
                self.bump();
                if tname == "Arr" {
                    self.expect(&TokKind::LParen, "'('")?;
                    let size = self.parse_expr()?;
                    self.expect(&TokKind::RParen, "')'")?;
                    Ok(Expr::NewArr(Box::new(size), span))
                } else {
                    Err(format!(
                        "unknown type for 'new': '{}' (only 'new Arr(n)' is supported)",
                        tname
                    ))
                }
            }
            TokKind::Destroy => {
                self.bump();
                self.expect(&TokKind::LParen, "'('")?;
                let arena_name = match &self.cur().kind {
                    TokKind::Ident(n) => n.clone(),
                    _ => return Err(format!("expected arena variable in destroy(), found {}", token_name(&self.cur().kind))),
                };
                self.bump();
                self.expect(&TokKind::RParen, "')'")?;
                Ok(Expr::Destroy(arena_name, span))
            }
            TokKind::Ident(name) => {
                self.bump();
                if self.at(&TokKind::LParen) {
                    self.bump();
                    let mut args = Vec::new();
                    if !self.at(&TokKind::RParen) {
                        loop {
                            args.push(self.parse_expr()?);
                            if !self.eat(&TokKind::Comma) {
                                break;
                            }
                        }
                    }
                    self.expect(&TokKind::RParen, "')'")?;
                    Ok(Expr::Call(name, vec![], args, span))
                } else if self.at(&TokKind::Lt) && self.looks_like_type_arg(self.pos + 1) {
                    // generic call: name<T, U>(args)
                    self.bump();
                    let mut targs = Vec::new();
                    loop {
                        targs.push(self.parse_type()?);
                        if !self.eat(&TokKind::Comma) {
                            break;
                        }
                    }
                    self.expect(&TokKind::Gt, "'>'")?;
                    self.expect(&TokKind::LParen, "'('")?;
                    let mut args = Vec::new();
                    if !self.at(&TokKind::RParen) {
                        loop {
                            args.push(self.parse_expr()?);
                            if !self.eat(&TokKind::Comma) {
                                break;
                            }
                        }
                    }
                    self.expect(&TokKind::RParen, "')'")?;
                    Ok(Expr::Call(name, targs, args, span))
                } else {
                    Ok(Expr::Var(name, span))
                }
            }
            _ => Err(format!(
                "expected expression, found {}",
                token_name(&self.cur().kind)
            )),
        }
    }
}
