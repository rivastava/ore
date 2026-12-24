// SPDX-License-Identifier: Apache-2.0
mod ast;
mod cfg;
mod codegen;
mod interp;
mod ir;
mod lexer;
mod loops;
mod lower;
mod opt;
mod parser;
mod regalloc;
mod s2;
mod verify;

use std::path::{Path, PathBuf};
use std::process::Command;

const USAGE: &str = "ore - a systems compiler targeting AArch64
usage: ore <file.ore> [options]
  -S          emit assembly only (default)
  -o <path>   output file (default: <input>.s)
  --run       assemble, link and run
  #include \"path\"  top-level text splice (recursive; relative to the
                  including file, then the current directory)
  --dump-tokens   print the token stream and exit
  --dump-ast      print the parsed AST and exit
  --dump-ir       print lowered IR (after optimization) and exit
  --dump-ir0      print lowered IR before optimization and exit
  --dump-cfg      print the CFG with successors/predecessors and exit
  --check-cfg     validate CFG invariants, report errors
  --help      show this help
";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut src_file: Option<String> = None;
    let mut out_file: Option<String> = None;
    let mut do_run = false;
    let mut dump_tokens = false;
    let mut dump_ast = false;
    let mut dump_ir = false;
    let mut dump_ir0 = false;
    let mut dump_cfg = false;
    let mut check_cfg = false;
    let mut do_interp = false;
    let mut check_execution = false;
    let mut check_class: Option<String> = None;
    let mut verify_passes = false;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-S" => {}
            "--run" => do_run = true,
            "--dump-tokens" => dump_tokens = true,
            "--dump-ast" => dump_ast = true,
            "--dump-ir" => dump_ir = true,
            "--dump-ir0" => dump_ir0 = true,
            "--dump-cfg" => dump_cfg = true,
            "--check-cfg" => check_cfg = true,
            "--interp" => do_interp = true,
            "--check-execution" => check_execution = true,
            "--check-class" => {
                i += 1;
                if i >= args.len() {
                    eprintln!("ore: --check-class requires an argument (optimizer-semantic|backend|any)");
                    std::process::exit(1);
                }
                check_class = Some(args[i].clone());
            }
            "--verify-passes" => verify_passes = true,
            "-o" => {
                i += 1;
                if i >= args.len() {
                    eprintln!("ore: -o requires an argument");
                    std::process::exit(1);
                }
                out_file = Some(args[i].clone());
            }
            "--help" | "-h" => {
                print!("{}", USAGE);
                std::process::exit(0);
            }
            s if s.starts_with('-') => {
                eprintln!("ore: unknown option '{}'", s);
                std::process::exit(1);
            }
            s => {
                if src_file.is_some() {
                    eprintln!("ore: multiple input files");
                    std::process::exit(1);
                }
                src_file = Some(s.to_string());
            }
        }
        i += 1;
    }

    let src_file = match src_file {
        Some(f) => f,
        None => {
            eprintln!("{}", USAGE);
            std::process::exit(1);
        }
    };

    let src = match std::fs::read_to_string(&src_file) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("ore: cannot read '{}': {}", src_file, e);
            std::process::exit(1);
        }
    };

    let src = match expand_includes(&src_file, &src) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("ore: {}", e);
            std::process::exit(1);
        }
    };

    if dump_tokens {
        match lexer::lex(&src) {
            Ok(toks) => {
                for (n, t) in toks.iter().enumerate() {
                    println!("{:>4} {:>12} {:?}", n, lexer::token_name(&t.kind), t.kind);
                }
            }
            Err((msg, span)) => {
                eprintln!("ore: {}:{}:{}: error: {}", src_file, span.line, span.col, msg);
                std::process::exit(1);
            }
        }
        return;
    }

    let prog = match parser::parse(&src) {
        Ok(p) => p,
        Err(errs) => {
            for (msg, span) in &errs {
                eprintln!(
                    "ore: {}:{}:{}: error: {}",
                    src_file, span.line, span.col, msg
                );
                print_source_line(&src, span.line);
            }
            std::process::exit(1);
        }
    };

    if let Err(e) = s2::check_s2(&prog, &src) {
        eprintln!("ore: {}: error: {}", src_file, e);
        std::process::exit(1);
    }

    if dump_ast {
        println!("{:#?}", prog);
        return;
    }

    let mut ir = match lower::lower(&prog) {
        Ok(ir) => ir,
        Err(e) => {
            eprintln!("ore: {}:{}: error: {}", src_file, e.line, e.msg);
            print_source_line(&src, e.line);
            std::process::exit(1);
        }
    };

    if dump_ir0 {
        for f in &ir.functions {
            println!("=== {} ===", f.name);
            println!("{}", cfg::dump(f));
        }
        return;
    }

    if check_execution {
        // Differential execution: interp(O0) == interp(O2) == native(O0) == native(O2)
        std::process::exit(check_execution_mode(&src_file, &prog));
    }

    if let Some(class) = check_class {
        std::process::exit(check_class_mode(&src_file, &prog, &class));
    }

    if verify_passes {
        // Per-pass semantic verification with first-bad-pass localization.
        std::process::exit(verify_passes_mode(&src_file, &prog));
    }

    if std::env::var("ORE_NOOPT").is_err() {
        opt::optimize(&mut ir);
    }

    if do_interp {
        let (out, output) = interp::interpret_full(&ir);
        print!("{}", output);
        match &out {
            interp::InterpOutcome::Trap(msg) => {
                eprintln!("ore: INTERP-TRAP: {}", msg);
                std::process::exit(101);
            }
            interp::InterpOutcome::Timeout => {
                eprintln!("ore: INTERP-TIMEOUT");
                std::process::exit(101);
            }
            interp::InterpOutcome::Invalid(msg) => {
                eprintln!("ore: INTERP-INVALID: {}", msg);
                std::process::exit(101);
            }
            _ => {}
        }
        std::process::exit(interp::outcome_exit_code(&out));
    }

    if dump_ir {
        for f in &ir.functions {
            println!("=== {} ===", f.name);
            println!("{}", cfg::dump(f));
        }
        return;
    }

    if dump_cfg {
        for f in &ir.functions {
            println!("{}", cfg::dump(f));
        }
        return;
    }

    if check_cfg {
        let mut any = false;
        for f in &ir.functions {
            let errs = cfg::validate(f);
            if errs.is_empty() {
                println!("{}: ok ({} blocks)", f.name, f.blocks.len());
            } else {
                any = true;
                for e in &errs {
                    println!("{}: {}", f.name, e);
                }
            }
        }
        std::process::exit(if any { 1 } else { 0 });
    }

    let mut asm = codegen::codegen(&ir);
    asm.push_str(&codegen::emit_sections(&ir.strings));

    let out_path = out_file.unwrap_or_else(|| {
        if src_file.ends_with(".ore") {
            src_file[..src_file.len() - 4].to_string() + ".s"
        } else {
            src_file.clone() + ".s"
        }
    });

    if let Err(e) = std::fs::write(&out_path, &asm) {
        eprintln!("ore: cannot write '{}': {}", out_path, e);
        std::process::exit(1);
    }

    if do_run {
        if let Err(code) = build_and_run(&out_path) {
            std::process::exit(code);
        }
    }
}

/// Expand `#include "path"` directives (a line whose trimmed text starts with
/// `#include `). Included files are spliced textually, recursively. The path is
/// resolved relative to the directory of the including file, then the current
/// working directory. Circular includes are reported as errors.
fn expand_includes(path: &str, src: &str) -> Result<String, String> {
    fn rec(path: &Path, src: &str, stack: &mut Vec<PathBuf>) -> Result<String, String> {
        let canon = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        if stack.contains(&canon) {
            return Err(format!("circular #include involving '{}'", path.display()));
        }
        stack.push(canon);
        let parent = path.parent().map(|p| p.to_path_buf()).unwrap_or_default();
        let mut out = String::new();
        for line in src.lines() {
            let trimmed = line.trim_start();
            if let Some(rest) = trimmed.strip_prefix("#include ") {
                let inc = rest.trim();
                if inc.len() < 2 || !inc.starts_with('"') || !inc.ends_with('"') {
                    return Err(format!("malformed #include line in '{}'", path.display()));
                }
                let inc = &inc[1..inc.len() - 1];
                let inc_path = PathBuf::from(inc);
                let mut found = parent.join(&inc_path);
                if !found.exists() {
                    found = inc_path;
                }
                if !found.exists() {
                    return Err(format!(
                        "cannot find '{}' included from '{}'",
                        inc,
                        path.display()
                    ));
                }
                let body = std::fs::read_to_string(&found)
                    .map_err(|e| format!("cannot read '{}': {}", found.display(), e))?;
                out.push_str(&rec(&found, &body, stack)?);
                out.push('\n');
            } else {
                out.push_str(line);
                out.push('\n');
            }
        }
        stack.pop();
        Ok(out)
    }
    rec(Path::new(path), src, &mut Vec::new())
}

// Differential execution: the reference IR interpreter and the native
// binaries must all agree. Failures are classified:
//   interp(O0) != interp(O2)  -> optimizer semantic bug
//   interp(O2) != native(O2)  -> backend / RA / codegen bug
fn check_execution_mode(src_file: &str, prog: &ast::Program) -> i32 {
    use std::process::Command;

    let ir0 = match lower::lower(prog) {
        Ok(ir) => ir,
        Err(e) => {
            eprintln!("ore: {}:{}: error: {}", src_file, e.line, e.msg);
            return 1;
        }
    };
    let mut ir2 = ir0.clone();
    opt::optimize(&mut ir2);

    let (o0, out0) = interp::interpret_full(&ir0);
    let (o2, out2) = interp::interpret_full(&ir2);
    let e0 = interp::outcome_exit_code(&o0);
    let e2 = interp::outcome_exit_code(&o2);
    for (tag, o) in [("O0", &o0), ("O2", &o2)] {
        if matches!(o, interp::InterpOutcome::Trap(_)) {
            eprintln!("ore: INTERP-TRAP({}): {:?}", tag, o);
            return 101;
        }
        if matches!(o, interp::InterpOutcome::Timeout) {
            eprintln!("ore: INTERP-TIMEOUT({}): {:?}", tag, o);
            return 101;
        }
        if matches!(o, interp::InterpOutcome::Invalid(_)) {
            eprintln!("ore: INTERP-INVALID({}): {:?}", tag, o);
            return 101;
        }
    }

    // native runs
    let scratch = match temp_dir() {
        Some(p) => p,
        None => {
            eprintln!("ore: cannot make scratch dir");
            return 1;
        }
    };
    let nat = |tag: &str, irm: &crate::ir::Program| -> Result<(String, i32), ()> {
        let asm = codegen::codegen(irm) + &codegen::emit_sections(&irm.strings);
        let s_path = format!("{}/{}.s", scratch, tag);
        if std::fs::write(&s_path, &asm).is_err() {
            return Err(());
        }
        build_and_run_capture(&s_path).map_err(|code| ())
    };

    let (n0, ne0) = match nat("native0", &ir0) {
        Ok(r) => r,
        Err(_) => return 1,
    };
    let (n2, ne2) = match nat("native2", &ir2) {
        Ok(r) => r,
        Err(_) => return 1,
    };

    let _ = Command::new("rm")
        .args(["-rf", scratch.as_str()])
        .status();

    let mut ok = true;
    if out0 != out2 || e0 != e2 {
        eprintln!("CLASS: case-1 optimizer-semantic (interp O0 != interp O2)");
        ok = false;
    }
    if out2 != n2 || e2 != ne2 {
        eprintln!("CLASS: case-2 backend (interp O2 != native O2)");
        ok = false;
    }
    if out0 != n0 || e0 != ne0 {
        eprintln!("CLASS: case-3 backend (interp O0 != native O0)");
        ok = false;
    }
    if ok {
        println!("execution check: interp O0 == interp O2 == native O0 == native O2 (case-4 pass)");
        return 0;
    }
    eprintln!(
        "  interp O0: {:?}/{}  interp O2: {:?}/{}\n  native O0: {:?}/{}  native O2: {:?}/{}",
        out0, e0, out2, e2, n0, ne0, n2, ne2
    );
    1
}

// Fast failure-class predicate (used by tools/reduce). Builds only the O2
// native binary and reports whether the requested failure class fired:
//   optimizer-semantic : interp(O0) != interp(O2)   (no native build needed)
//   backend            : interp != native           (one native build)
//   any                : any divergence
// Exit 0 when the class fired (predicate true), 1 otherwise. This mirrors the
// full --check-execution classification but is ~3x cheaper per call, which is
// what the reducer needs (hundreds of candidate checks).
fn check_class_mode(src_file: &str, prog: &ast::Program, class: &str) -> i32 {
    let ir0 = match lower::lower(prog) {
        Ok(ir) => ir,
        Err(e) => {
            eprintln!("ore: {}:{}: error: {}", src_file, e.line, e.msg);
            return 1;
        }
    };
    let mut ir2 = ir0.clone();
    opt::optimize(&mut ir2);

    let (o0, out0) = interp::interpret_full(&ir0);
    let (o2, out2) = interp::interpret_full(&ir2);
    let e0 = interp::outcome_exit_code(&o0);
    let e2 = interp::outcome_exit_code(&o2);

    // A non-terminating program (interp timeout) cannot be differentially
    // compared against native: skip the native build and report no failure,
    // otherwise the native binary would hang the predicate for a long time.
    if matches!(o0, interp::InterpOutcome::Timeout)
        || matches!(o2, interp::InterpOutcome::Timeout)
    {
        return 1;
    }

    // interpreter-only comparison (optimizer-semantic)
    if class == "optimizer-semantic" || class == "any" {
        if out0 != out2 || e0 != e2 {
            if class == "optimizer-semantic" {
                eprintln!("CLASS: case-1 optimizer-semantic");
            }
            return 0;
        }
        if class == "optimizer-semantic" {
            return 1;
        }
    }

    // backend comparison: interp(O0) vs native(O0). The O0 path is where
    // backend/codegen bugs surface (optimization often masks them), so the
    // fast predicate builds the unoptimized binary.
    let scratch = match temp_dir() {
        Some(p) => p,
        None => return 1,
    };
    let asm = codegen::codegen(&ir0) + &codegen::emit_sections(&ir0.strings);
    let s_path = format!("{}/n.s", scratch);
    if std::fs::write(&s_path, &asm).is_err() {
        return 1;
    }
    let n0 = build_and_run_capture(&s_path);
    let _ = std::process::Command::new("rm").args(["-rf", scratch.as_str()]).status();
    let (n0, ne0) = match n0 {
        Ok(r) => r,
        Err(_) => return 1,
    };
    if out0 != n0 || e0 != ne0 {
        if class == "backend" || class == "any" {
            eprintln!("CLASS: case-3 backend");
            return 0;
        }
    }
    1
}

fn temp_dir() -> Option<String> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static N: AtomicU64 = AtomicU64::new(0);
    let base = std::env::temp_dir();
    let d = base.join(format!("ore-checkexec-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
    std::fs::create_dir_all(&d).ok()?;
    Some(d.to_string_lossy().into_owned())
}

// --verify-passes: run the optimizer pass-by-pass, interpreting the whole
// program before and after every phase. On the first semantic divergence,
// report the exact pass, the offending function (via isolation with generated
// inputs) and dump the IR before/after. Exit 0 when all phases preserved the
// program meaning, 1 on divergence.
fn verify_passes_mode(src_file: &str, prog: &ast::Program) -> i32 {
    let ir0 = match lower::lower(prog) {
        Ok(ir) => ir,
        Err(e) => {
            eprintln!("ore: {}:{}: error: {}", src_file, e.line, e.msg);
            return 1;
        }
    };
    let mut bisect = opt::PassBisect::new(&ir0);
    let mut ir = ir0.clone();
    opt::optimize_with(&mut ir, &mut |cur: &crate::ir::Program, pass: &str| {
        bisect.observe(cur, pass);
    });
    if !bisect.diverged {
        println!("verify-passes: all phases preserved program semantics");
        return 0;
    }
    eprintln!("SEMANTIC-DIVERGENCE");
    eprintln!("first_bad_pass={}", bisect.first_bad_pass);
    eprintln!("function={}", bisect.function);
    if !bisect.input.is_empty() {
        eprintln!("input={}", bisect.input);
    }
    eprintln!("O0_result={}", bisect.o0);
    eprintln!("O2_result={}", bisect.o2);
    if let (Some(b), Some(a)) = (&bisect.ir_before, &bisect.ir_after) {
        let dir = format!("fuzz/failures/bisect-{}", bisect.first_bad_pass);
        let _ = std::fs::create_dir_all(&dir);
        let mut before = String::new();
        for f in &b.functions {
            before.push_str(&format!("=== {} ===\n", f.name));
            before.push_str(&crate::cfg::dump(f));
        }
        let mut after = String::new();
        for f in &a.functions {
            after.push_str(&format!("=== {} ===\n", f.name));
            after.push_str(&crate::cfg::dump(f));
        }
        let _ = std::fs::write(format!("{}/before.ir", dir), &before);
        let _ = std::fs::write(format!("{}/after.ir", dir), &after);
        let _ = std::fs::write(format!("{}/original.ore", dir), &std::fs::read_to_string(src_file).unwrap_or_default());
        eprintln!("IR-before: {}/before.ir", dir);
        eprintln!("IR-after: {}/after.ir", dir);
    }
    1
}

fn print_source_line(src: &str, line: u32) {
    for (i, l) in src.lines().enumerate() {
        if i + 1 == line as usize {
            eprintln!("  {}", l.trim());
            let pad = l.len() - l.trim_start().len();
            eprintln!("  {}^", " ".repeat(pad));
        }
    }
}

fn build_and_run(s_path: &str) -> Result<(), i32> {
    // inherit stdio so `--run` prints the program's output to the terminal
    let sdk = match sdk_path() {
        Some(p) => p,
        None => {
            eprintln!("ore: cannot find macOS SDK");
            return Err(1);
        }
    };

    let obj = s_path.to_string() + ".o";
    let bin = s_path.to_string() + ".bin";

    let as_res = Command::new("as")
        .args(["-arch", "arm64", "-o", &obj, s_path])
        .status();
    match as_res {
        Ok(s) if s.success() => {}
        Ok(_) => {
            eprintln!("ore: assembler failed");
            return Err(1);
        }
        Err(e) => {
            eprintln!("ore: cannot run 'as': {}", e);
            return Err(1);
        }
    }

    let ld_res = Command::new("ld")
        .args([
            "-arch",
            "arm64",
            "-platform_version",
            "macos",
            "26.0",
            "26.1",
            "-e",
            "_start",
            "-o",
            &bin,
            &obj,
            "-lSystem",
            "-syslibroot",
            &sdk,
        ])
        .status();
    match ld_res {
        Ok(s) if s.success() => {}
        Ok(_) => {
            eprintln!("ore: linker failed");
            return Err(1);
        }
        Err(e) => {
            eprintln!("ore: cannot run 'ld': {}", e);
            return Err(1);
        }
    }

    let run_res = Command::new(&bin).status();
    match run_res {
        Ok(s) => {
            if s.code().is_some() {
                Ok(())
            } else {
                eprintln!("ore: program terminated by signal");
                Err(1)
            }
        }
        Err(e) => {
            eprintln!("ore: cannot run '{}': {}", bin, e);
            Err(1)
        }
    }
}

// assemble, link and run, capturing stdout. Returns (stdout, exit code).
fn build_and_run_capture(s_path: &str) -> Result<(String, i32), i32> {
    let sdk = match sdk_path() {
        Some(p) => p,
        None => {
            eprintln!("ore: cannot find macOS SDK");
            return Err(1);
        }
    };

    let obj = s_path.to_string() + ".o";
    let bin = s_path.to_string() + ".bin";

    let as_res = Command::new("as")
        .args(["-arch", "arm64", "-o", &obj, s_path])
        .output();
    match as_res {
        Ok(o) if o.status.success() => {}
        Ok(o) => {
            eprintln!("ore: assembler failed:\n{}", String::from_utf8_lossy(&o.stderr));
            return Err(1);
        }
        Err(e) => {
            eprintln!("ore: cannot run 'as': {}", e);
            return Err(1);
        }
    }

    let ld_res = Command::new("ld")
        .args([
            "-arch",
            "arm64",
            "-platform_version",
            "macos",
            "26.0",
            "26.1",
            "-e",
            "_start",
            "-o",
            &bin,
            &obj,
            "-lSystem",
            "-syslibroot",
            &sdk,
        ])
        .output();
    match ld_res {
        Ok(o) if o.status.success() => {}
        Ok(o) => {
            eprintln!("ore: linker failed:\n{}", String::from_utf8_lossy(&o.stderr));
            return Err(1);
        }
        Err(e) => {
            eprintln!("ore: cannot run 'ld': {}", e);
            return Err(1);
        }
    }

    let run_res = Command::new(&bin).output();
    match run_res {
        Ok(o) => {
            let code = o.status.code().unwrap_or(1);
            Ok((String::from_utf8_lossy(&o.stdout).into_owned(), code))
        }
        Err(e) => {
            eprintln!("ore: cannot run '{}': {}", bin, e);
            Err(1)
        }
    }
}

fn sdk_path() -> Option<String> {
    let out = Command::new("xcrun")
        .args(["--sdk", "macosx", "--show-sdk-path"])
        .output()
        .ok()?;
    if out.status.success() {
        Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        None
    }
}
