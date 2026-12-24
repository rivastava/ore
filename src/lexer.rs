#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Span {
    pub line: u32,
    pub col: u32,
}

impl Span {
    pub fn new(line: u32, col: u32) -> Self {
        Span { line, col }
    }
    /// UNKNOWN sentinel: line 0 never a valid source location (lexer starts at 1,1).
    /// Must be rendered as "<unknown>", never "0:0".
    pub fn is_unknown(self) -> bool {
        self.line == 0
    }
    pub fn format(self) -> String {
        if self.is_unknown() {
            "<unknown>".to_string()
        } else {
            format!("{}:{}", self.line, self.col)
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum TokKind {
    Ident(String),
    Int(i64),
    Float(f64),
    Str(String),
    // punctuation / operators
    LParen,
    RParen,
    LBrace,
    RBrace,
    LBracket,
    RBracket,
    Comma,
    Semicolon,
    Colon,
    Plus,
    Minus,
    Star,
    Slash,
    Percent,
    Bang,
    Tilde,
    Amp,
    Pipe,
    Caret,
    Shl,
    Shr,
    AmpAmp,
    PipePipe,
    Eq,
    EqEq,
    FatArrow,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    Arrow,
    // keywords
    Fn,
    Let,
    Var,
    If,
    Else,
    While,
    For,
    Return,
    Break,
    Continue,
    True,
    False,
    IntTy,
    FloatTy,
    BoolTy,
    StrTy,
    PtrTy,
    Struct,
    Null,
    New,
    Extern,
    Enum,
    Match,
    Mut,
    Dot,
    Region,
    Arena,
    Cap,
    Unsafe,
    Destroy,
    Trait,
    Impl,
    Dyn,
    Eof,
}

#[derive(Debug, Clone)]
pub struct Token {
    pub kind: TokKind,
    pub span: Span,
}

impl Token {
    pub fn kind(&self) -> &TokKind {
        &self.kind
    }
}

pub fn lex(src: &str) -> Result<Vec<Token>, (String, Span)> {
    let bytes: Vec<char> = src.chars().collect();
    let mut toks = Vec::new();
    let mut i = 0usize;
    let mut line = 1u32;
    let mut col = 1u32;

    let advance = |i: &mut usize, line: &mut u32, col: &mut u32| {
        if *i < bytes.len() {
            if bytes[*i] == '\n' {
                *line += 1;
                *col = 1;
            } else {
                *col += 1;
            }
            *i += 1;
        }
    };

    let peek = |i: usize, offset: usize| -> Option<char> { bytes.get(i + offset).copied() };

    while i < bytes.len() {
        let c = bytes[i];
        let sp = Span::new(line, col);

        // whitespace
        if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
            advance(&mut i, &mut line, &mut col);
            continue;
        }
        // comments
        if c == '/' && peek(i, 1) == Some('/') {
            while i < bytes.len() && bytes[i] != '\n' {
                advance(&mut i, &mut line, &mut col);
            }
            continue;
        }
        if c == '/' && peek(i, 1) == Some('*') {
            advance(&mut i, &mut line, &mut col);
            advance(&mut i, &mut line, &mut col);
            loop {
                if i >= bytes.len() {
                    return Err(("unterminated block comment".to_string(), sp));
                }
                if bytes[i] == '*' && peek(i, 1) == Some('/') {
                    advance(&mut i, &mut line, &mut col);
                    advance(&mut i, &mut line, &mut col);
                    break;
                }
                advance(&mut i, &mut line, &mut col);
            }
            continue;
        }

        // string literal
        if c == '"' {
            advance(&mut i, &mut line, &mut col);
            let mut s = String::new();
            loop {
                if i >= bytes.len() {
                    return Err(("unterminated string literal".to_string(), sp));
                }
                let ch = bytes[i];
                if ch == '"' {
                    advance(&mut i, &mut line, &mut col);
                    break;
                }
                if ch == '\\' {
                    advance(&mut i, &mut line, &mut col);
                    if i >= bytes.len() {
                        return Err(("unterminated string literal".to_string(), sp));
                    }
                    let esc = bytes[i];
                    match esc {
                        'n' => s.push('\n'),
                        't' => s.push('\t'),
                        'r' => s.push('\r'),
                        '0' => s.push('\0'),
                        '\\' => s.push('\\'),
                        '"' => s.push('"'),
                        '\'' => s.push('\''),
                        other => {
                            return Err((format!("invalid escape \\{}", other), Span::new(line, col)))
                        }
                    }
                    advance(&mut i, &mut line, &mut col);
                } else {
                    s.push(ch);
                    advance(&mut i, &mut line, &mut col);
                }
            }
            toks.push(Token {
                kind: TokKind::Str(s),
                span: sp,
            });
            continue;
        }

        // number literal
        if c.is_ascii_digit() {
            let mut is_float = false;
            // hex
            if c == '0' && (peek(i, 1) == Some('x') || peek(i, 1) == Some('X')) {
                advance(&mut i, &mut line, &mut col);
                advance(&mut i, &mut line, &mut col);
                // hex literals are bit patterns: allow up to u64::MAX, stored
                // as the two's-complement i64 interpretation
                let mut val: u64 = 0;
                let start = sp;
                let mut hex_digits = 0;
                while let Some(h) = peek(i, 0) {
                    let d = h.to_digit(16);
                    match d {
                        Some(d) => {
                            val = val
                                .checked_mul(16)
                                .and_then(|v| v.checked_add(d as u64))
                                .ok_or_else(|| ("integer literal out of range".to_string(), start))?;
                            advance(&mut i, &mut line, &mut col);
                            hex_digits += 1;
                        }
                        None => break,
                    }
                }
                if hex_digits == 0 {
                    return Err(("empty hex literal".to_string(), start));
                }
                toks.push(Token {
                    kind: TokKind::Int(val as i64),
                    span: sp,
                });
                continue;
            }
            // decimal (int or float)
            // allow 9223372036854775808 as INT64_MIN edge
            let mut int_part_u: u64 = 0;
            while let Some(d) = peek(i, 0) {
                if let Some(v) = d.to_digit(10) {
                    int_part_u = int_part_u
                        .checked_mul(10)
                        .and_then(|x| x.checked_add(v as u64))
                        .ok_or_else(|| ("integer literal out of range".to_string(), sp))?;
                    advance(&mut i, &mut line, &mut col);
                } else {
                    break;
                }
            }
            let int_part: i64 = if int_part_u <= i64::MAX as u64 {
                int_part_u as i64
            } else if int_part_u == 9223372036854775808u64 {
                i64::MIN
            } else {
                return Err(("integer literal out of range".to_string(), sp));
            };
            // fraction
            let mut frac = 0.0f64;
            if peek(i, 0) == Some('.') && peek(i, 1).map(|c| c.is_ascii_digit()).unwrap_or(false) {
                is_float = true;
                advance(&mut i, &mut line, &mut col);
                let mut scale = 0.1f64;
                while let Some(d) = peek(i, 0) {
                    if let Some(v) = d.to_digit(10) {
                        frac += (v as f64) * scale;
                        scale *= 0.1;
                        advance(&mut i, &mut line, &mut col);
                    } else {
                        break;
                    }
                }
            }
            // exponent (e/E) even without a fraction
            if peek(i, 0) == Some('e') || peek(i, 0) == Some('E') {
                let mut v = int_part as f64 + frac;
                advance(&mut i, &mut line, &mut col);
                let neg = if peek(i, 0) == Some('-') {
                    advance(&mut i, &mut line, &mut col);
                    true
                } else if peek(i, 0) == Some('+') {
                    advance(&mut i, &mut line, &mut col);
                    false
                } else {
                    false
                };
                let mut e: i64 = 0;
                let mut any = false;
                while let Some(d) = peek(i, 0) {
                    if let Some(v) = d.to_digit(10) {
                        e = e * 10 + v as i64;
                        any = true;
                        advance(&mut i, &mut line, &mut col);
                    } else {
                        break;
                    }
                }
                if !any {
                    return Err(("malformed exponent".to_string(), sp));
                }
                let p = if neg { -(e as f64) } else { e as f64 };
                v *= 10f64.powf(p);
                toks.push(Token {
                    kind: TokKind::Float(v),
                    span: sp,
                });
            } else if is_float {
                toks.push(Token {
                    kind: TokKind::Float(int_part as f64 + frac),
                    span: sp,
                });
            } else {
                toks.push(Token {
                    kind: TokKind::Int(int_part),
                    span: sp,
                });
            }
            continue;
        }

        // identifiers / keywords
        if c.is_ascii_alphabetic() || c == '_' {
            let mut name = String::new();
            while let Some(ch) = peek(i, 0) {
                if ch.is_ascii_alphanumeric() || ch == '_' {
                    name.push(ch);
                    advance(&mut i, &mut line, &mut col);
                } else {
                    break;
                }
            }
            let kind = match name.as_str() {
                "fn" => TokKind::Fn,
                "let" => TokKind::Let,
                "var" => TokKind::Var,
                "if" => TokKind::If,
                "else" => TokKind::Else,
                "while" => TokKind::While,
                "for" => TokKind::For,
                "return" => TokKind::Return,
                "break" => TokKind::Break,
                "continue" => TokKind::Continue,
                "true" => TokKind::True,
                "false" => TokKind::False,
                "int" => TokKind::IntTy,
                "float" => TokKind::FloatTy,
                "bool" => TokKind::BoolTy,
                "str" => TokKind::StrTy,
                "ptr" => TokKind::PtrTy,
                "struct" => TokKind::Struct,
                "null" => TokKind::Null,
                "new" => TokKind::New,
                "extern" => TokKind::Extern,
                "enum" => TokKind::Enum,
                "match" => TokKind::Match,
                "mut" => TokKind::Mut,
                "region" => TokKind::Region,
                "Arena" => TokKind::Arena,
                "Cap" => TokKind::Cap,
                "unsafe" => TokKind::Unsafe,
                "destroy" => TokKind::Destroy,
                "trait" => TokKind::Trait,
                "impl" => TokKind::Impl,
                "dyn" => TokKind::Dyn,
                _ => TokKind::Ident(name),
            };
            toks.push(Token { kind, span: sp });
            continue;
        }

        // operators / punctuation
        let two = |b: char| peek(i, 1) == Some(b);
        let kind = match c {
            '(' => TokKind::LParen,
            ')' => TokKind::RParen,
            '{' => TokKind::LBrace,
            '}' => TokKind::RBrace,
            '[' => TokKind::LBracket,
            ']' => TokKind::RBracket,
            '.' => TokKind::Dot,
            ',' => TokKind::Comma,
            ';' => TokKind::Semicolon,
            ':' => TokKind::Colon,
            '+' => TokKind::Plus,
            '-' => {
                if two('>') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Arrow
                } else {
                    TokKind::Minus
                }
            }
            '*' => TokKind::Star,
            '/' => TokKind::Slash,
            '%' => TokKind::Percent,
            '!' => {
                if two('=') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Ne
                } else {
                    TokKind::Bang
                }
            }
            '~' => TokKind::Tilde,
            '&' => {
                if two('&') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::AmpAmp
                } else {
                    TokKind::Amp
                }
            }
            '|' => {
                if two('|') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::PipePipe
                } else {
                    TokKind::Pipe
                }
            }
            '^' => TokKind::Caret,
            '=' => {
                if two('=') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::EqEq
                } else if two('>') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::FatArrow
                } else {
                    TokKind::Eq
                }
            }
            '<' => {
                if two('<') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Shl
                } else if two('=') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Le
                } else {
                    TokKind::Lt
                }
            }
            '>' => {
                if two('>') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Shr
                } else if two('=') {
                    advance(&mut i, &mut line, &mut col);
                    TokKind::Ge
                } else {
                    TokKind::Gt
                }
            }
            _ => {
                return Err((format!("unexpected character '{}'", c), sp));
            }
        };
        advance(&mut i, &mut line, &mut col);
        toks.push(Token { kind, span: sp });
    }

    toks.push(Token {
        kind: TokKind::Eof,
        span: Span::new(line, col),
    });
    Ok(toks)
}

pub fn token_name(k: &TokKind) -> String {
    match k {
        TokKind::Ident(s) => format!("identifier '{}'", s),
        TokKind::Int(i) => format!("integer '{}'", i),
        TokKind::Float(f) => format!("float '{}'", f),
        TokKind::Str(_) => "string literal".to_string(),
        TokKind::LParen => "'('".into(),
        TokKind::RParen => "')'".into(),
        TokKind::LBrace => "'{'".into(),
        TokKind::RBrace => "'}'".into(),
        TokKind::LBracket => "'['".into(),
        TokKind::RBracket => "']'".into(),
        TokKind::Comma => "','".into(),
        TokKind::Semicolon => "';'".into(),
        TokKind::Colon => "':'".into(),
        TokKind::Plus => "'+'".into(),
        TokKind::Minus => "'-'".into(),
        TokKind::Star => "'*'".into(),
        TokKind::Slash => "'/'".into(),
        TokKind::Percent => "'%'".into(),
        TokKind::Bang => "'!'".into(),
        TokKind::Tilde => "'~'".into(),
        TokKind::Amp => "'&'".into(),
        TokKind::Pipe => "'|'".into(),
        TokKind::Caret => "'^'".into(),
        TokKind::Shl => "'<<'".into(),
        TokKind::Shr => "'>>'".into(),
        TokKind::AmpAmp => "'&&'".into(),
        TokKind::PipePipe => "'||'".into(),
        TokKind::Eq => "'='".into(),
        TokKind::FatArrow => "'=>'".into(),
        TokKind::EqEq => "'=='".into(),
        TokKind::Ne => "'!='".into(),
        TokKind::Lt => "'<'".into(),
        TokKind::Le => "'<='".into(),
        TokKind::Gt => "'>'".into(),
        TokKind::Ge => "'>='".into(),
        TokKind::Arrow => "'->'".into(),
        TokKind::Fn => "'fn'".into(),
        TokKind::Let => "'let'".into(),
        TokKind::Var => "'var'".into(),
        TokKind::If => "'if'".into(),
        TokKind::Else => "'else'".into(),
        TokKind::While => "'while'".into(),
        TokKind::For => "'for'".into(),
        TokKind::Return => "'return'".into(),
        TokKind::Break => "'break'".into(),
        TokKind::Continue => "'continue'".into(),
        TokKind::True => "'true'".into(),
        TokKind::False => "'false'".into(),
        TokKind::IntTy => "'int'".into(),
        TokKind::FloatTy => "'float'".into(),
        TokKind::BoolTy => "'bool'".into(),
        TokKind::StrTy => "'str'".into(),
        TokKind::PtrTy => "'ptr'".into(),
        TokKind::Struct => "'struct'".into(),
        TokKind::Null => "'null'".into(),
        TokKind::New => "'new'".into(),
        TokKind::Extern => "'extern'".into(),
        TokKind::Enum => "'enum'".into(),
        TokKind::Match => "'match'".into(),
        TokKind::Mut => "'mut'".into(),
        TokKind::Dot => "'.'".into(),
        TokKind::Region => "'region'".into(),
        TokKind::Arena => "'Arena'".into(),
        TokKind::Cap => "'Cap'".into(),
        TokKind::Unsafe => "'unsafe'".into(),
        TokKind::Destroy => "'destroy'".into(),
        TokKind::Trait => "'trait'".into(),
        TokKind::Impl => "'impl'".into(),
        TokKind::Dyn => "'dyn'".into(),
        TokKind::Eof => "end of file".into(),
    }
}
