use crate::ast::*;
use crate::lexer::{lex, Span, TokKind, Token, token_name};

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
            });
            self.pos = save;
        }
        for i in struct_pos {
            let save = self.pos;
            self.pos = i;
            let sd = self.parse_struct()?;
            // replace the placeholder with the fully parsed decl
            let idx = self.struct_ids[&sd.name] as usize;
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
            let ed = self.parse_enum()?;
            let idx = self.enum_ids[&ed.name] as usize;
            prog.enums[idx] = ed;
            self.pos = save;
        }
        // phase 2: functions
        while !self.at(&TokKind::Eof) {
            if self.at(&TokKind::Struct) {
                self.parse_struct()?; // skip, already collected
                continue;
            }
            if self.at(&TokKind::Enum) {
                self.parse_enum()?; // skip, already collected
                continue;
            }
            match self.parse_fn() {
                Ok(f) => prog.fns.push(f),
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
        Ok(crate::ast::StructDecl { name, fields, span })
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
        Ok(crate::ast::EnumDecl { name, variants, span })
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
            });
        }
        self.expect(&TokKind::LBrace, "'{'")?;
        let body = self.parse_block_body()?;
        self.cur_tparams = save_tp;
        Ok(FnDecl { name, tparams, params, ret, body, span, is_extern: false })
    }

    fn parse_type(&mut self) -> PResult<Ty> {
        let t = match self.cur().kind {
            TokKind::IntTy => Ty::Int,
            TokKind::FloatTy => Ty::Float,
            TokKind::BoolTy => Ty::Bool,
            TokKind::StrTy => Ty::Str,
            TokKind::PtrTy => {
                // ptr<TypeName> or ptr
                if let Some(TokKind::Lt) = self.toks.get(self.pos + 1).map(|t| &t.kind) {
                    let n = match &self.toks.get(self.pos + 2).map(|t| t.kind.clone()) {
                        Some(TokKind::Ident(n)) => n.clone(),
                        _ => return Err("expected type name after 'ptr<'".to_string()),
                    };
                    self.bump(); // ptr
                    self.bump(); // <
                    self.bump(); // ident
                    self.expect(&TokKind::Gt, "'>'")?;
                    if let Some(&id) = self.struct_ids.get(&n) {
                        return Ok(Ty::PtrStruct(id));
                    }
                    if let Some(pos) = self.cur_tparams.iter().position(|t| *t == n) {
                        return Ok(Ty::PtrT(pos as u32));
                    }
                    return Err(format!("unknown type '{}' in ptr<>", n));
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

    fn parse_unary(&mut self) -> PResult<Expr> {
        let span = self.cur().span;
        match &self.cur().kind {
            TokKind::Minus => {
                self.bump();
                let e = self.parse_unary()?;
                Ok(Expr::Un(UnOp::Neg, Box::new(e), span))
            }
            TokKind::Bang => {
                self.bump();
                let e = self.parse_unary()?;
                Ok(Expr::Un(UnOp::Not, Box::new(e), span))
            }
            TokKind::Tilde => {
                self.bump();
                let e = self.parse_unary()?;
                Ok(Expr::Un(UnOp::BitNot, Box::new(e), span))
            }
            _ => {
                let mut e = self.parse_primary()?;
                // postfix indexing: base[index], field access base.name, call base(args)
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
                    } else if self.at(&TokKind::LParen) {
                        // call on an expression (closure stored in a var/field)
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
                    } else {
                        break;
                    }
                }
                Ok(e)
            }
        }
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
