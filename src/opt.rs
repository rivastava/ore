use crate::ast::{BinOp, Ty, UnOp};
use crate::cfg::Cfg;
use crate::ir::{ConstVal, Function, Inst, Program as IrProgram, VReg};
use std::collections::HashMap;

// Forward constant/copy propagation + dead code elimination per function.
// Within a basic block we track what each vreg currently holds (a constant or
// a copy of another vreg). Uses are rewritten; dead definitions are removed.
// After the block-local passes, CFG simplification removes unreachable
// blocks, merges trivial jump-through blocks and drops redundant jumps.

// Optimization statistics (ORE_OPT_STATS=1). Counters accumulate across the
// whole pipeline and are printed at the end of optimize.
use std::sync::atomic::{AtomicU64, Ordering};
static STAT_LICM_HOISTS: AtomicU64 = AtomicU64::new(0);
static STAT_IV_DETECTED: AtomicU64 = AtomicU64::new(0);
static STAT_IV_DEAD_ELIM: AtomicU64 = AtomicU64::new(0);
static STAT_TRIP_EXACT: AtomicU64 = AtomicU64::new(0);
static STAT_GVN_ELIMS: AtomicU64 = AtomicU64::new(0);
static STAT_SR: AtomicU64 = AtomicU64::new(0);

fn opt_stats_enabled() -> bool {
    std::env::var("ORE_OPT_STATS").is_ok()
}

fn stat_report() {
    if !opt_stats_enabled() {
        return;
    }
    eprintln!(
        "ore opt stats: licm_hoists={} iv_detected={} iv_dead_eliminated={} \
         trip_counts_exact={} strength_reductions={} gvn_eliminations={}",
        STAT_LICM_HOISTS.load(Ordering::Relaxed),
        STAT_IV_DETECTED.load(Ordering::Relaxed),
        STAT_IV_DEAD_ELIM.load(Ordering::Relaxed),
        STAT_TRIP_EXACT.load(Ordering::Relaxed),
        STAT_SR.load(Ordering::Relaxed),
        STAT_GVN_ELIMS.load(Ordering::Relaxed),
    );
}

// Loop sub-pass tracking for pass bisect. The loop passes run inside
// per-function fixpoint loops where the whole-program observer cannot be
// invoked directly; each sub-pass stamps this global so the pass-bisect
// verifier can name the exact offender (licm / lsr / iv / trip_count).
pub static CURRENT_LOOP_SUBPASS: std::sync::atomic::AtomicU8 =
    std::sync::atomic::AtomicU8::new(0);
const LOOP_SUB_LICM: u8 = 1;
const LOOP_SUB_LSR: u8 = 2;
const LOOP_SUB_IV: u8 = 3;
const LOOP_SUB_TRIP: u8 = 4;

pub fn loop_subpass_name() -> &'static str {
    match CURRENT_LOOP_SUBPASS.load(std::sync::atomic::Ordering::Relaxed) {
        LOOP_SUB_LICM => "licm",
        LOOP_SUB_LSR => "lsr",
        LOOP_SUB_IV => "iv",
        LOOP_SUB_TRIP => "trip_count",
        _ => "loop_optimize",
    }
}

pub fn optimize(ir: &mut IrProgram) {
    optimize_with(ir, &mut |_: &IrProgram, _: &str| {});
    stat_report();
}

// Observable pass pipeline. `observe` is called after every optimizer phase
// with the phase name and the current (post-pass) IR. The default observer is
// a no-op; --verify-passes uses a semantic bisector here.
// Pass-boundary IR verification: verify(before) -> pass -> verify(after).
// verify_program is a no-op unless ORE_VERIFY_IR=1 or debug build, but when
// enabled it must catch the pass that produced malformed IR immediately.
pub fn optimize_with(ir: &mut IrProgram, observe: &mut dyn FnMut(&IrProgram, &str)) {
    verify_program(ir, "entry");
    let mut sem = SemanticCheck::new(ir);
    inline_functions(ir);
    verify_program(ir, "inline");
    observe(ir, "inline");
    sem.checkpoint(ir, "inline");
    // block-local + CFG passes, swept function-by-function until no change
    for _ in 0..3 {
        let before = inst_count(ir);
        for f in &mut ir.functions {
            opt_fn(f);
        }
        verify_program(ir, "opt_fn");
        observe(ir, "opt_fn");
        for f in &mut ir.functions {
            simplify_cfg(f);
        }
        verify_program(ir, "simplify_cfg");
        observe(ir, "simplify_cfg");
        if inst_count(ir) == before {
            break;
        }
    }
    sem.checkpoint(ir, "opt_fn+simplify_cfg");
    if std::env::var("ORE_NOLOOPS").is_err() {
        // Loop fixpoint, observed per sub-pass. Each sub-pass is idempotent
        // at a fixed point, so sweeping all functions per sub-pass converges
        // to the same result as the per-function fixpoint loop.
        let mut guard = 0;
        loop {
            guard += 1;
            if guard > 8 {
                break;
            }
            let before = inst_count(ir);
            CURRENT_LOOP_SUBPASS.store(LOOP_SUB_LICM, std::sync::atomic::Ordering::Relaxed);
            for f in &mut ir.functions {
                if f.blocks.len() >= 3 {
                    let loops = crate::loops::analyze(f);
                    licm(f, &loops);
                }
            }
            verify_program(ir, "licm");
            observe(ir, "licm");
            sem.checkpoint(ir, "licm");
            CURRENT_LOOP_SUBPASS.store(LOOP_SUB_LSR, std::sync::atomic::Ordering::Relaxed);
            for f in &mut ir.functions {
                if f.blocks.len() >= 3 {
                    let loops = crate::loops::analyze(f);
                    lsr(f, &loops);
                }
            }
            verify_program(ir, "lsr");
            observe(ir, "lsr");
            sem.checkpoint(ir, "lsr");
            CURRENT_LOOP_SUBPASS.store(LOOP_SUB_IV, std::sync::atomic::Ordering::Relaxed);
            for f in &mut ir.functions {
                if f.blocks.len() >= 3 {
                    let loops = crate::loops::analyze(f);
                    iv_pass(f, &loops);
                }
            }
            verify_program(ir, "iv");
            observe(ir, "iv");
            sem.checkpoint(ir, "iv");
            for f in &mut ir.functions {
                if f.blocks.len() >= 3 {
                    let loops = crate::loops::analyze(f);
                    trip_count_analyze(f, &loops);
                }
            }
            if inst_count(ir) == before {
                break;
            }
        }
    }
    sem.checkpoint(ir, "loop_optimize");
    observe(ir, "loop_optimize");
    if std::env::var("ORE_NOGVN").is_err() {
        for f in &mut ir.functions {
            gvn(f);
            verify_fn(f, "gvn");
        }
    }
    sem.checkpoint(ir, "gvn");
    observe(ir, "gvn");
    for f in &mut ir.functions {
        opt_fn(f);
        verify_fn(f, "opt_fn");
        simplify_cfg(f);
        verify_fn(f, "simplify_cfg");
        opt_fn(f);
        verify_fn(f, "opt_fn");
    }
    sem.checkpoint(ir, "gvn+opt_fn");
    observe(ir, "cleanup");
}

fn inst_count(ir: &IrProgram) -> usize {
    ir.functions
        .iter()
        .map(|f| f.blocks.iter().map(|b| b.insts.len()).sum::<usize>())
        .sum()
}

// Pass bisect (--verify-passes). Drives the observable pipeline and, after
// every optimizer phase, re-interprets the whole program and compares against
// the previous phase's result. The FIRST phase whose output diverges is the
// culprit (A1), then function-level isolation (A2) runs the changed functions
// under generated input vectors to pinpoint the exact function + input.
pub struct PassBisect {
    prev_ir: Option<IrProgram>,
    prev_result: Option<(String, String)>, // (formatted outcome, output)
    pub diverged: bool,
    pub first_bad_pass: String,
    pub function: String,
    pub input: String,
    pub o0: String,
    pub o2: String,
    pub ir_before: Option<IrProgram>,
    pub ir_after: Option<IrProgram>,
}

fn interp_sig(ir: &IrProgram) -> (String, String) {
    let (o, out) = crate::interp::interpret_full(ir);
    (format!("{:?}", o), out)
}

impl PassBisect {
    pub fn new(ir0: &IrProgram) -> Self {
        let (sig, out) = interp_sig(ir0);
        PassBisect {
            prev_ir: Some(ir0.clone()),
            prev_result: Some((sig, out)),
            diverged: false,
            first_bad_pass: String::new(),
            function: String::new(),
            input: String::new(),
            o0: String::new(),
            o2: String::new(),
            ir_before: None,
            ir_after: None,
        }
    }

    // Called after each pass with the current IR. Returns false once a
    // divergence has been recorded (subsequent phases are not verified).
    pub fn observe(&mut self, ir: &IrProgram, pass: &str) -> bool {
        if self.diverged {
            return false;
        }
        let (sig, out) = interp_sig(ir);
        let prev = self.prev_result.clone().unwrap_or_default();
        if sig == prev.0 && out == prev.1 {
            self.prev_ir = Some(ir.clone());
            self.prev_result = Some((sig, out));
            return true;
        }
        // divergence!
        self.diverged = true;
        self.first_bad_pass = if pass == "loop_optimize" {
            loop_subpass_name().to_string()
        } else {
            pass.to_string()
        };
        self.ir_before = self.prev_ir.clone();
        self.ir_after = Some(ir.clone());
        self.o0 = prev.0;
        self.o2 = sig;
        self.isolate(ir);
        false
    }

    // Function-level isolation: find functions whose IR changed in the bad
    // phase and run each under generated input vectors on the before/after
    // snapshots. The first (function, input) whose result differs is reported.
    fn isolate(&mut self, after: &IrProgram) {
        let before = match &self.ir_before {
            Some(b) => b,
            None => return,
        };
        let dump = |ir: &IrProgram, name: &str| -> String {
            for f in &ir.functions {
                if f.name == name {
                    return crate::cfg::dump(f);
                }
            }
            String::new()
        };
        let mut changed: Vec<String> = Vec::new();
        for f in &after.functions {
            if dump(before, &f.name) != dump(after, &f.name) {
                changed.push(f.name.clone());
            }
        }
        if changed.is_empty() {
            self.function = "*".to_string();
            return;
        }
        for name in &changed {
            let f = after.functions.iter().find(|f| &f.name == name).unwrap();
            let vectors = crate::interp::input_vectors_for(f);
            for v in vectors {
                let fmt: Vec<String> = v.iter().map(|x| format!("{:?}", x)).collect();
                let (ob, outb) = crate::interp::interpret_fn(before, name, &v);
                let (oa, outa) = crate::interp::interpret_fn(after, name, &v);
                if format!("{:?}", ob) != format!("{:?}", oa) || outb != outa {
                    self.function = name.clone();
                    self.input = format!("({})", fmt.join(", "));
                    return;
                }
            }
        }
        self.function = changed.join(",");
    }
}

// Randomised translation validation around each pass phase (ORE_VERIFY_SEMANTICS=1):
// the reference interpreter runs on the whole program before and after, and the
// observable result (stdout + exit code) must be identical. A change means the
// pass changed what the program means — a semantic bug inside that pass.
struct SemanticCheck {
    enabled: bool,
    baseline: Option<(String, i32)>,
}

impl SemanticCheck {
    fn new(ir: &IrProgram) -> Self {
        if std::env::var("ORE_VERIFY_SEMANTICS").is_err() {
            return SemanticCheck { enabled: false, baseline: None };
        }
        let (o, out) = crate::interp::interpret_full(ir);
        let code = crate::interp::outcome_exit_code(&o);
        if matches!(o, crate::interp::InterpOutcome::Invalid(_) | crate::interp::InterpOutcome::Trap(_)) {
            eprintln!("ORE_VERIFY_SEMANTICS: baseline interp failure: {:?}", o);
        }
        SemanticCheck { enabled: true, baseline: Some((out, code)) }
    }

    fn checkpoint(&mut self, ir: &IrProgram, pass: &str) {
        if !self.enabled {
            return;
        }
        let (o, out) = crate::interp::interpret_full(ir);
        let code = crate::interp::outcome_exit_code(&o);
        match &self.baseline {
            Some((bout, bcode)) if *bout == out && *bcode == code => {}
            _ => {
                eprintln!(
                    "ORE_VERIFY_SEMANTICS: program result changed after pass '{}'\n  baseline: {:?}/{:?}\n  current:  {:?}/{}",
                    pass, self.baseline.as_ref().map(|(o, _)| o.clone()), self.baseline.as_ref().map(|(_, c)| *c),
                    out, code
                );
                for f in &ir.functions {
                    eprintln!("{}", crate::cfg::dump(f));
                }
                std::process::exit(102);
            }
        }
        self.baseline = Some((out, code));
    }
}

// Run the IR verifier over every function after each pass. Enabled by
// ORE_VERIFY_IR=1 or any debug build; a violation aborts compilation so the
// pass that produced it cannot be mistaken for healthy.
fn verify_program(ir: &IrProgram, pass: &str) {
    if !verify_enabled() {
        return;
    }
    for f in &ir.functions {
        verify_fn(f, pass);
    }
}

fn verify_fn(f: &Function, pass: &str) {
    if !verify_enabled() {
        return;
    }
    let errs = crate::verify::verify(f);
    if !errs.is_empty() {
        eprintln!(
            "VERIFY-FAIL after pass '{}' in function '{}': {}",
            pass,
            f.name,
            errs.join("; ")
        );
        eprintln!("{}", crate::cfg::dump(f));
        std::process::exit(101);
    }
}

fn verify_enabled() -> bool {
    std::env::var("ORE_VERIFY_IR").is_ok() || cfg!(debug_assertions)
}

// Global value numbering / common-subexpression elimination.
//
// Pure instructions (no side effects, no memory, no traps) are canonicalized
// by (opcode, operand value numbers); a repeated computation reuses the first
// result instead of recomputing. Redefinitions invalidate dependent values, so
// the pass is correct on the non-SSA IR within each block.
fn gvn(f: &mut Function) {
    use std::collections::HashMap;

    #[derive(Clone, PartialEq, Eq, Hash, Debug)]
    enum Key {
        Const(ConstVal),
        Bin(BinOp, u32, u32),
        Cmp(crate::ir::CmpOp, u32, u32),
        Un(UnOp, u32),
        I2F(u32),
        F2I(u32),
        Move(u32),
        Identity(VReg), // a raw vreg's own value (params, live-in values)
    }

    let mut vn: HashMap<VReg, u32> = HashMap::new(); // vreg -> value number
    let mut values: HashMap<u32, (Key, VReg)> = HashMap::new(); // vn -> (key, rep)
    let mut uses_vn: HashMap<u32, Vec<u32>> = HashMap::new(); // value -> operand vns
    let mut next_vn: u32 = 0;

    // give an operand its identity value number if it does not have one yet
    fn ensure_vn(
        v: VReg,
        vn: &mut HashMap<VReg, u32>,
        values: &mut HashMap<u32, (Key, VReg)>,
        uses_vn: &mut HashMap<u32, Vec<u32>>,
        next: &mut u32,
    ) -> u32 {
        if let Some(id) = vn.get(&v) {
            return *id;
        }
        let id = *next;
        *next += 1;
        values.insert(id, (Key::Identity(v), v));
        uses_vn.insert(id, vec![]);
        vn.insert(v, id);
        id
    }

    fn vn_of(v: VReg, vn: &HashMap<VReg, u32>) -> Option<u32> {
        vn.get(&v).copied()
    }

    // invalidate value `id` and everything transitively depending on it
    fn invalidate(
        id: u32,
        values: &mut HashMap<u32, (Key, VReg)>,
        uses_vn: &mut HashMap<u32, Vec<u32>>,
    ) {
        let mut stack = vec![id];
        let mut seen = std::collections::HashSet::new();
        while let Some(cur) = stack.pop() {
            if !seen.insert(cur) {
                continue;
            }
            if !values.contains_key(&cur) {
                continue;
            }
            let dependents: Vec<u32> = uses_vn
                .iter()
                .filter(|(_, deps)| deps.contains(&cur))
                .map(|(id2, _)| *id2)
                .collect();
            values.remove(&cur);
            uses_vn.remove(&cur);
            for d in dependents {
                if !seen.contains(&d) {
                    stack.push(d);
                }
            }
        }
    }

    for block in &mut f.blocks {
        // value numbers are block-local: cross-block reuse requires dominance
        // analysis and is not yet sound on this non-SSA IR
        vn.clear();
        values.clear();
        uses_vn.clear();
        let mut out: Vec<Inst> = Vec::with_capacity(block.insts.len());
        for inst in &block.insts {
            let is_pure =
                inst_is_pure(inst) && !matches!(inst, Inst::Bin { op: BinOp::Div | BinOp::Mod, .. });
            if is_pure {
                let d = crate::ir::inst_def_vreg(inst).unwrap();
                // build the key from operand vns (always Some: operands get
                // identity value numbers on first use)
                let mut mkkey = |inst: &Inst| -> Option<Key> {
                    let mut av = |v: VReg| ensure_vn(v, &mut vn, &mut values, &mut uses_vn, &mut next_vn);
                    match inst {
                        Inst::LoadConst { val, .. } => Some(Key::Const(val.clone())),
                        Inst::Bin { op, a: x, b: y, .. } => Some(Key::Bin(*op, av(*x), av(*y))),
                        Inst::Cmp { op, a: x, b: y, .. } => Some(Key::Cmp(*op, av(*x), av(*y))),
                        Inst::Un { op, src, .. } => Some(Key::Un(*op, av(*src))),
                        Inst::I2F { src, .. } => Some(Key::I2F(av(*src))),
                        Inst::F2I { src, .. } => Some(Key::F2I(av(*src))),
                        Inst::Move { src, .. } => Some(Key::Move(av(*src))),
                        _ => None,
                    }
                };
                let key = mkkey(inst);
                match key {
                    Some(key) => {
                        let rep = values.iter().find(|(_, (k, _))| *k == key).map(|(_, (_, r))| *r);
                        if let Some(rep) = rep {
                            if rep != d {
                                if std::env::var("ORE_DEBUG_GVN").is_ok() {
                                    eprintln!("GVN reuse: {:?} -> move {} <- {} (rep)", inst, d, rep);
                                }
                                // reuse: d = rep (same value number)
                                out.push(Inst::Move { dst: d, src: rep });
                                if let Some(rv) = vn_of(rep, &vn) {
                                    vn.insert(d, rv);
                                }
                                continue;
                            }
                        }
                        // record a fresh value number
                        let id = next_vn;
                        next_vn += 1;
                        let mut deps: Vec<u32> = Vec::new();
                        match &key {
                            Key::Bin(_, a, b) | Key::Cmp(_, a, b) => {
                                deps.push(*a);
                                deps.push(*b);
                            }
                            Key::Un(_, a) | Key::I2F(a) | Key::F2I(a) | Key::Move(a) => {
                                deps.push(*a)
                            }
                            Key::Const(_) | Key::Identity(_) => {}
                        }
                        values.insert(id, (key, d));
                        uses_vn.insert(id, deps);
                        vn.insert(d, id);
                        out.push(inst.clone());
                    }
                    None => {
                        // operand without a value number: fresh, non-reusable vn
                        let id = next_vn;
                        next_vn += 1;
                        vn.insert(d, id);
                        out.push(inst.clone());
                    }
                }
            } else {
                if let Some(d) = crate::ir::inst_def_vreg(inst) {
                    if let Some(old) = vn.remove(&d) {
                        invalidate(old, &mut values, &mut uses_vn);
                    }
                    // side-effecting defs are never reusable; just renumber
                    let id = next_vn;
                    next_vn += 1;
                    vn.insert(d, id);
                }
                out.push(inst.clone());
            }
        }
        block.insts = out;
    }
}

// is_loop_invariant checks whether v's definitions all live outside `loop`.
fn defs_in_loop(f: &Function, loop_set: &[usize], v: VReg) -> bool {
    for &b in loop_set {
        for inst in &f.blocks[b].insts {
            if crate::ir::inst_def_vreg(inst) == Some(v) {
                return true;
            }
        }
    }
    false
}

fn inst_is_pure(inst: &Inst) -> bool {
    match inst {
        Inst::LoadConst { .. }
        | Inst::Bin { .. }
        | Inst::FBin { .. }
        | Inst::Cmp { .. }
        | Inst::I2F { .. }
        | Inst::F2I { .. }
        | Inst::Un { .. }
        | Inst::Move { .. } => true,
        _ => false,
    }
}

// Hoist loop-invariant pure instructions to the loop preheader. Traps (Div,
// Mod) and memory instructions are never hoisted.
fn licm(f: &mut Function, loops: &crate::loops::Loops) -> bool {
    let mut changed = false;
    // A vreg defined more than once in the whole function is a mutable
    // variable: its defs are position-sensitive (which assignment is
    // "current"), so hoisting any of them out of the loop would change
    // semantics. Only single-def computations may be moved.
    let mut fn_def_count: std::collections::HashMap<VReg, usize> = std::collections::HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            if let Some(d) = crate::ir::inst_def_vreg(inst) {
                *fn_def_count.entry(d).or_insert(0) += 1;
            }
        }
    }
    for hidx in 0..loops.headers.len() {
        let pre = match loops.preheaders[hidx] {
            Some(p) => p,
            None => continue,
        };
        let loop_set = &loops.blocks[hidx];
        if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
            eprintln!(
                "  licm loop hdr {} pre {} blocks {:?}",
                loops.headers[hidx], pre, loop_set
            );
        }
        // invariant vregs: no defs inside the loop
        let mut inv: std::collections::HashSet<VReg> = std::collections::HashSet::new();
        for v in 0..f.n_vregs {
            if !defs_in_loop(f, loop_set, v) {
                inv.insert(v);
            }
        }
        if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
            eprintln!("    v8 in inv: {}", inv.contains(&8));
            for b in loop_set {
                for inst in &f.blocks[*b].insts {
                    if crate::ir::inst_def_vreg(inst) == Some(8) {
                        eprintln!("    def of 8 in bb{}: {:?}", b, inst);
                    }
                }
            }
        }
        // fixpoint: pure instructions whose operands are all invariant
        let mut hoist: Vec<(usize, usize, usize)> = Vec::new(); // (block, index, ord)
        let mut ord = 0usize;
        loop {
            let mut progressed = false;
            for &b in loop_set {
                let block = &f.blocks[b];
                for (ii, inst) in block.insts.iter().enumerate() {
                    if let Some(d) = crate::ir::inst_def_vreg(inst) {
                        if inv.contains(&d) {
                            continue;
                        }
                        if !inst_is_pure(inst) {
                            continue;
                        }
                        if matches!(inst, Inst::Bin { op: BinOp::Div | BinOp::Mod, .. }) {
                            continue; // may trap
                        }
                        let mut ok = true;
                        for u in inst_uses(inst) {
                            if !inv.contains(&u) {
                                ok = false;
                                break;
                            }
                        }
                        if ok {
                            // d must not be a mutable variable: if it is
                            // defined more than once anywhere in the function,
                            // hoisting this def changes which assignment is
                            // live at its uses.
                            if fn_def_count.get(&d).copied().unwrap_or(0) != 1 {
                                continue;
                            }
                            // d must not be redefined elsewhere in the loop:
                            // otherwise d's value here is not the loop-entry value
                            let mut redefs = false;
                            for &blk in loop_set {
                                for inst2 in &f.blocks[blk].insts {
                                    if crate::ir::inst_def_vreg(inst2) == Some(d)
                                        && !std::ptr::eq(inst2, inst)
                                    {
                                        redefs = true;
                                    }
                                }
                            }
                            if redefs {
                                continue;
                            }
                            if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
                                eprintln!(
                                    "    licm fixpoint: marking {:?} invariant ({:?})",
                                    d, inst
                                );
                            }
                            inv.insert(d);
                            hoist.push((b, ii, ord));
                            ord += 1;
                            progressed = true;
                        }
                    }
                }
            }
            if !progressed {
                break;
            }
        }
        // hoist in program order; remove from loop blocks, insert into preheader
        hoist.sort_by_key(|x| x.2);
        // filter: don't hoist LoadConst (trivial) — actually do hoist them (fine)
        if hoist.is_empty() {
            continue;
        }
        // dedupe by (block, index) — same inst may be marked once only
        let mut moved: Vec<Inst> = Vec::new();
        for &(b, ii, _) in &hoist {
            let inst = f.blocks[b].insts[ii].clone();
            // mark removal: replace with Nop
            f.blocks[b].insts[ii] = Inst::Nop;
            moved.push(inst);
        }
        if !moved.is_empty() {
            if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
                eprintln!("  licm hoisting {} insts from loop hdr {} to pre {}:", moved.len(), loops.headers[hidx], pre);
                for m in &moved {
                    eprintln!("    {:?}", m);
                }
            }
            let pblock = &mut f.blocks[pre];
            // insert before the trailing Jump (if any)
            let pos = match pblock.insts.last() {
                Some(Inst::Jump { .. }) => pblock.insts.len() - 1,
                _ => pblock.insts.len(),
            };
            for (k, inst) in moved.into_iter().enumerate() {
                pblock.insts.insert(pos + k, inst);
            }
            changed = true;
        }
    }
    changed
}

// Induction-variable strength reduction: for `v = v + k` in the latch, replace
// every in-loop use `v * C` (C constant) with an additive IV w = v*C updated
// by k*C per iteration. The original v stays alive for comparisons.
fn lsr(f: &mut Function, loops: &crate::loops::Loops) -> bool {
    let mut changed = false;
    for hidx in 0..loops.headers.len() {
        let pre = match loops.preheaders[hidx] {
            Some(p) => p,
            None => continue,
        };
        if loops.latches[hidx].len() != 1 {
            continue;
        }
        let latch = loops.latches[hidx][0];
        let loop_set = &loops.blocks[hidx];

        // find the IV: v = v + k / v = v - k in the latch
        let mut iv: Option<(VReg, VReg, bool)> = None; // (v, k, is_sub)
        for inst in &f.blocks[latch].insts {
            if let Inst::Bin { op, dst, a, b } = inst {
                if (*op == BinOp::Add || *op == BinOp::Sub) && *dst == *a {
                    // k must have no defs in the loop
                    if !defs_in_loop(f, loop_set, *b) {
                        // v must not be redefined anywhere else in the loop
                        let mut vonly = true;
                        for &blk in loop_set {
                            for inst2 in &f.blocks[blk].insts {
                                if crate::ir::inst_def_vreg(inst2) == Some(*dst)
                                    && !std::ptr::eq(inst2, inst)
                                {
                                    vonly = false;
                                }
                            }
                        }
                        if vonly {
                            iv = Some((*dst, *b, *op == BinOp::Sub));
                        }
                    }
                    break;
                }
            }
        }
        let (v, k, is_sub) = match iv {
            Some(x) => x,
            None => continue,
        };

        // entry value of v: must be a param, or its single outside def is in `pre`
        let entry_vreg: Option<VReg> = {
            let mut outs: Vec<VReg> = Vec::new();
            for blk in 0..f.blocks.len() {
                if loop_set.contains(&blk) {
                    continue;
                }
                for inst in &f.blocks[blk].insts {
                    if crate::ir::inst_def_vreg(inst) == Some(v) {
                        outs.push(v);
                    }
                }
            }
            for (_, _, preg) in &f.params {
                if *preg == v {
                    outs.push(v);
                }
            }
            if outs.len() == 1 {
                // the single def must be in `pre`
                let in_pre = f.blocks[pre]
                    .insts
                    .iter()
                    .any(|i| crate::ir::inst_def_vreg(i) == Some(v));
                if in_pre {
                    Some(v)
                } else {
                    None
                }
            } else {
                None
            }
        };
        let entry_v = match entry_vreg {
            Some(x) => x,
            None => continue,
        };

        // find mul uses of v*C in the loop
        let mut uses: Vec<(usize, usize, VReg)> = Vec::new(); // (block, idx, C)
        for &blk in loop_set {
            for (ii, inst) in f.blocks[blk].insts.iter().enumerate() {
                if let Inst::Bin { op: BinOp::Mul, dst: _, a, b } = inst {
                    let c = if *a == v && !defs_in_loop(f, loop_set, *b) {
                        Some(*b)
                    } else if *b == v && !defs_in_loop(f, loop_set, *a) {
                        Some(*a)
                    } else {
                        None
                    };
                    if let Some(c) = c {
                        uses.push((blk, ii, c));
                    }
                }
            }
        }
        if uses.is_empty() {
            continue;
        }
        // dedupe by C
        let mut seen_c: Vec<VReg> = Vec::new();
        let mut per_c: Vec<(VReg, Vec<(usize, usize)>)> = Vec::new();
        for (blk, ii, c) in &uses {
            match seen_c.iter().position(|x| x == c) {
                Some(ci) => per_c[ci].1.push((*blk, *ii)),
                None => {
                    seen_c.push(*c);
                    per_c.push((*c, vec![(*blk, *ii)]));
                }
            }
        }
        // v must be int-typed
        if f.vreg_ty.get(&v).map(|t| *t != crate::ast::Ty::Int).unwrap_or(false) {
            continue;
        }
        let kty = f.vreg_ty.get(&k).copied().unwrap_or(crate::ast::Ty::Int);

        // insert the w-init into the preheader right after v's def
        let v_def_idx = f.blocks[pre]
            .insts
            .iter()
            .position(|i| crate::ir::inst_def_vreg(i) == Some(entry_v))
            .unwrap_or(0);
        let mut insert_at = v_def_idx + 1;

        let mut rewrites: Vec<(usize, usize, VReg)> = Vec::new(); // (block, idx, w)
        // position of the v-update in the latch (w-updates go right after it)
        let latch_v_idx = f.blocks[latch]
            .insts
            .iter()
            .position(|i| crate::ir::inst_def_vreg(i) == Some(v))
            .unwrap_or(0);
        let mut latch_insert_at = latch_v_idx + 1;
        for (c, locs) in &per_c {
            let w = f.new_vreg(crate::ast::Ty::Int);
            // init: w = entry_v * C
            f.blocks[pre].insts.insert(
                insert_at,
                Inst::Bin {
                    op: BinOp::Mul,
                    dst: w,
                    a: entry_v,
                    b: *c,
                },
            );
            insert_at += 1;
            // latch update (right after v += k): w = w +/- (k * C)
            let kc = f.new_vreg(kty);
            let kc_val = const_prod(f, k, *c);
            f.blocks[latch].insts.insert(
                latch_insert_at,
                Inst::LoadConst {
                    dst: kc,
                    ty: kty,
                    val: kc_val,
                },
            );
            let upd = if is_sub { BinOp::Sub } else { BinOp::Add };
            f.blocks[latch].insts.insert(
                latch_insert_at + 1,
                Inst::Bin {
                    op: upd,
                    dst: w,
                    a: w,
                    b: kc,
                },
            );
            latch_insert_at += 2;
            for &(blk, ii) in locs {
                rewrites.push((blk, ii, w));
            }
        }
        // replace the muls with moves
        for (blk, ii, w) in rewrites {
            if let Inst::Bin { dst, .. } = &f.blocks[blk].insts[ii] {
                let d = *dst;
                f.blocks[blk].insts[ii] = Inst::Move { dst: d, src: w };
            }
        }
        changed = true;
    }
    changed
}

// constant value of vreg v, if it is a LoadConst
fn const_of(f: &Function, v: VReg) -> Option<ConstVal> {
    for b in &f.blocks {
        for inst in &b.insts {
            if let Inst::LoadConst { dst, val, .. } = inst {
                if *dst == v {
                    return Some(val.clone());
                }
            }
        }
    }
    None
}

// Induction-variable pass. B2/B3:
//  - detect canonical IVs `v = v ± k` (k loop-invariant) in each latch;
//  - eliminate a *dead* counter IV: if v has no uses in the loop except its
//    own update and no uses outside the loop, its latch update is removed
//    (the loop must terminate through a different variable). Safe first IV
//    elimination.
fn iv_pass(f: &mut Function, loops: &crate::loops::Loops) -> bool {
    let mut changed = false;
    if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
        eprintln!("    iv_pass: {} loops in {}", loops.headers.len(), f.name);
    }
    for hidx in 0..loops.headers.len() {
        if loops.latches[hidx].len() != 1 {
            continue;
        }
        let latch = loops.latches[hidx][0];
        let loop_set = &loops.blocks[hidx];
        // find canonical IVs. Two IR forms:
        //   direct:   v = v + k            (Bin dst=v a=v)
        //   two-step: t = v + k ; v = t    (Bin dst=t a=v + Move v=t)
        // k must be loop-invariant; v must not be redefined elsewhere in the loop.
        let mut ivs: Vec<(usize, VReg)> = Vec::new(); // (index of the update inst in latch, v)
        let mut moves: Vec<(usize, VReg, VReg)> = Vec::new(); // (idx, dst, src)
        for (ii, inst) in f.blocks[latch].insts.iter().enumerate() {
            match inst {
                Inst::Bin { op: BinOp::Add | BinOp::Sub, dst, a, b } => {
                    if *dst == *a && !defs_in_loop(f, loop_set, *b) && iv_sole_def(f, loop_set, *dst) {
                        if opt_stats_enabled() {
                            STAT_IV_DETECTED.fetch_add(1, Ordering::Relaxed);
                        }
                        if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
                            eprintln!("    iv_pass: detected direct IV vreg {} in bb{}", *dst, latch);
                        }
                        ivs.push((ii, *dst));
                    }
                }
                Inst::Move { dst, src } => {
                    moves.push((ii, *dst, *src));
                }
                _ => {}
            }
        }
        for (mii, v, t) in moves {
            // find `t = v + k` (a Bin defining t from v) to pair with Move v=t
            for (bii, inst) in f.blocks[latch].insts.iter().enumerate() {
                if let Inst::Bin { op: BinOp::Add | BinOp::Sub, dst, a, b } = inst {
                    if *dst == t && *a == v && !defs_in_loop(f, loop_set, *b) && iv_sole_def(f, loop_set, v) {
                        if opt_stats_enabled() {
                            STAT_IV_DETECTED.fetch_add(1, Ordering::Relaxed);
                        }
                        if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
                            eprintln!("    iv_pass: detected two-step IV vreg {} in bb{}", v, latch);
                        }
                        ivs.push((bii, v));
                        ivs.push((mii, v));
                        break;
                    }
                }
            }
        }
        // dedupe by instruction index
        let mut seen_idx = std::collections::HashSet::new();
        let mut uniq = Vec::new();
        for (i, v) in ivs {
            if seen_idx.insert(i) {
                uniq.push((i, v));
            }
        }
        for (ii, v) in uniq {
            // dead if: v is never read in the loop (except by its own update
            // instruction) and never read outside the loop
            if !iv_dead(f, &loop_set, latch, ii, v) {
                continue;
            }
            f.blocks[latch].insts[ii] = Inst::Nop;
            if opt_stats_enabled() {
                STAT_IV_DEAD_ELIM.fetch_add(1, Ordering::Relaxed);
            }
            changed = true;
            if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
                eprintln!("    iv_pass: eliminated dead counter vreg {}", v);
            }
        }
    }
    changed
}

// true if v is defined at most once inside the loop
fn iv_sole_def(f: &Function, loop_set: &[usize], v: VReg) -> bool {
    let mut n = 0;
    for &blk in loop_set {
        for inst in &f.blocks[blk].insts {
            if crate::ir::inst_def_vreg(inst) == Some(v) {
                n += 1;
            }
        }
    }
    n <= 1
}

// true if v is never used except by its own latch update at (latch, own_idx)
// and never used outside the loop
fn iv_dead(f: &Function, loop_set: &[usize], latch: usize, own_idx: usize, v: VReg) -> bool {
    for (bi, b) in f.blocks.iter().enumerate() {
        for (j, inst) in b.insts.iter().enumerate() {
            if crate::ir::inst_def_vreg(inst) == Some(v) {
                continue;
            }
            for u in inst_uses(inst) {
                if u == v {
                    let in_loop = loop_set.contains(&bi);
                    let is_own = bi == latch && j == own_idx;
                    if !in_loop || !is_own {
                        return false;
                    }
                }
            }
        }
    }
    true
}

// Trip-count analysis (B4). Conservative: exact count only for the canonical
// `i = const; i += C; while (i <op> N)` pattern with C == +1 or -1 and no
// overflow risk. Recorded in stats for now (later unrolling/vectorization).
fn trip_count_analyze(f: &mut Function, loops: &crate::loops::Loops) {
    if !opt_stats_enabled() {
        return;
    }
    for hidx in 0..loops.headers.len() {
        if loops.latches[hidx].len() != 1 {
            continue;
        }
        let h = loops.headers[hidx];
        let latch = loops.latches[hidx][0];
        let loop_set = &loops.blocks[hidx];
        // find the IV and its constant step: direct `v = v + k` or two-step
        // `t = v + k; v = t` in the latch
        let mut step: Option<(VReg, i64)> = None;
        for inst in &f.blocks[latch].insts {
            if let Inst::Bin { op, dst, a, b } = inst {
                if (*op == BinOp::Add || *op == BinOp::Sub) && *dst == *a && !defs_in_loop(f, loop_set, *b) {
                    if let Some(ConstVal::Int(k)) = const_of(f, *b) {
                        let k = if *op == BinOp::Sub { -k } else { k };
                        step = Some((*dst, k));
                        break;
                    }
                }
            }
        }
        if step.is_none() {
            for inst in &f.blocks[latch].insts {
                if let Inst::Move { dst: v, src: t } = inst {
                    for inst2 in &f.blocks[latch].insts {
                        if let Inst::Bin { op, dst, a, b } = inst2 {
                            if *dst == *t && *a == *v && !defs_in_loop(f, loop_set, *b) {
                                if let Some(ConstVal::Int(k)) = const_of(f, *b) {
                                    let k = if *op == BinOp::Sub { -k } else { k };
                                    step = Some((*v, k));
                                    break;
                                }
                            }
                        }
                    }
                    if step.is_some() {
                        break;
                    }
                }
            }
        }
        let (iv, step) = match step {
            Some((v, s)) if s == 1 || s == -1 => (v, s),
            _ => {
                if std::env::var("ORE_DEBUG_LOOPS").is_ok() { eprintln!("    trip: step not +/-1"); }
                continue;
            }
        };
        // header terminator condition on the IV: either a fused BrCmp or the
        // two-instruction `Cmp` + `BrZero`/`BrNotZero` pair
        let h_insts = &f.blocks[h].insts;
        let mut cond: Option<(crate::ir::CmpOp, VReg, bool)> = None; // (op, end, continue_when_true)
        if let Some(Inst::BrCmp { op, a, b, invert, .. }) = h_insts.last() {
            if *a == iv {
                cond = Some((*op, *b, !*invert));
            }
        }
        // two-instruction `Cmp` + `BrZero`/`BrNotZero` (the BrZero may be the
        // last instruction or followed by a Jump to the body)
        for (i, inst) in h_insts.iter().enumerate() {
            if let Inst::Cmp { op, dst, a, b } = inst {
                if *a != iv {
                    continue;
                }
                for j in i + 1..h_insts.len() {
                    match &h_insts[j] {
                        Inst::BrZero { cond: cc, target } if *cc == *dst => {
                            if !loop_set.contains(&(*target as usize)) {
                                cond = Some((*op, *b, true));
                            }
                        }
                        Inst::BrNotZero { cond: cc, target } if *cc == *dst => {
                            if !loop_set.contains(&(*target as usize)) {
                                cond = Some((*op, *b, false));
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        let (cop, end, continue_true) = match cond {
            Some(c) => c,
            None => {
                if std::env::var("ORE_DEBUG_LOOPS").is_ok() { eprintln!("    trip: no header condition on IV (iv={})", iv); }
                continue;
            }
        };
        let _ = continue_true;
        // initial value must be constant (in the preheader / entry)
        let start = match const_of(f, iv) {
            Some(ConstVal::Int(s)) => s,
            _ => {
                if std::env::var("ORE_DEBUG_LOOPS").is_ok() { eprintln!("    trip: start not const"); }
                continue;
            }
        };
        let end = match const_of(f, end) {
            Some(ConstVal::Int(e)) => e,
            _ => {
                if std::env::var("ORE_DEBUG_LOOPS").is_ok() { eprintln!("    trip: end not const"); }
                continue;
            }
        };
        let trips = match (step, cop, continue_true) {
            (1, crate::ir::CmpOp::Lt, true) => {
                if end <= start { 0 } else { (end - start) as u64 }
            }
            (1, crate::ir::CmpOp::Le, true) => {
                if end < start { 0 } else { (end - start) as u64 + 1 }
            }
            (-1, crate::ir::CmpOp::Gt, true) => {
                if start <= end { 0 } else { (start - end) as u64 }
            }
            (-1, crate::ir::CmpOp::Ge, true) => {
                if start < end { 0 } else { (start - end) as u64 + 1 }
            }
            _ => continue,
        };
        if opt_stats_enabled() {
            STAT_TRIP_EXACT.fetch_add(1, Ordering::Relaxed);
        }
        if std::env::var("ORE_DEBUG_LOOPS").is_ok() {
            eprintln!("    trip_count: loop {} exact {} iterations (start {}, step {})",
                      h, trips, start, step);
        }
    }
}

// find the IV v in a loop whose latch updates it by `step`; handles both the
// direct `v = v + k` and the two-step `t = v + k; v = t` forms.
fn find_iv(f: &Function, loop_set: &[usize], latch: &usize, _h: usize, step: i64) -> VReg {
    // direct form
    for inst in &f.blocks[*latch].insts {
        if let Inst::Bin { op, dst, a, b } = inst {
            if (*op == BinOp::Add || *op == BinOp::Sub) && *dst == *a {
                if let Some(ConstVal::Int(k)) = const_of(f, *b) {
                    let k = if *op == BinOp::Sub { -k } else { k };
                    if k == step && iv_sole_def(f, loop_set, *dst) {
                        return *dst;
                    }
                }
            }
        }
    }
    // two-step form: Move v = t, with Bin t = v + k
    for inst in &f.blocks[*latch].insts {
        if let Inst::Move { dst: v, src: t } = inst {
            for inst2 in &f.blocks[*latch].insts {
                if let Inst::Bin { op, dst, a, b } = inst2 {
                    if *dst == *t && *a == *v {
                        if let Some(ConstVal::Int(k)) = const_of(f, *b) {
                            let k = if *op == BinOp::Sub { -k } else { k };
                            if k == step && iv_sole_def(f, loop_set, *v) {
                                return *v;
                            }
                        }
                    }
                }
            }
        }
    }
    u32::MAX
}

fn const_prod(f: &Function, a: VReg, b: VReg) -> ConstVal {
    let va = const_of(f, a);
    let vb = const_of(f, b);
    match (va, vb) {
        (Some(ConstVal::Int(x)), Some(ConstVal::Int(y))) => {
            ConstVal::Int(x.wrapping_mul(y))
        }
        _ => ConstVal::Int(0),
    }
}

const INLINE_MAX_CALLEE_INSTS: usize = 16;
const INLINE_MAX_CALLER_INSTS: usize = 600;

// Inline small leaf functions into their call sites. A candidate must be a
// single straight-line block (no branches, no calls, no allocation) so the
// expansion is a pure instruction sequence — this makes recursion impossible
// and bounds code growth.
fn inline_functions(ir: &mut IrProgram) {
    // call graph for recursion detection: name -> called names
    let mut calls: std::collections::HashMap<String, Vec<String>> = std::collections::HashMap::new();
    for f in &ir.functions {
        let mut v = Vec::new();
        for b in &f.blocks {
            for inst in &b.insts {
                match inst {
                    Inst::Call { name, .. } => v.push(name.clone()),
                    Inst::MkClosure { fn_name, .. } => v.push(fn_name.clone()),
                    _ => {}
                }
            }
        }
        calls.insert(f.name.clone(), v);
    }
    // can `start` reach `target` transitively (start's own callees, not start itself)?
    fn reaches(
        calls: &std::collections::HashMap<String, Vec<String>>,
        start: &str,
        target: &str,
    ) -> bool {
        let mut stack: Vec<String> = Vec::new();
        if let Some(cs) = calls.get(start) {
            stack.extend(cs.iter().cloned());
        }
        let mut seen: Vec<String> = Vec::new();
        while let Some(n) = stack.pop() {
            if n == target {
                return true;
            }
            if seen.contains(&n) {
                continue;
            }
            seen.push(n.clone());
            if let Some(cs) = calls.get(&n) {
                stack.extend(cs.iter().cloned());
            }
        }
        false
    }

    // collect inlineable candidates
    let mut inlineable: Vec<usize> = Vec::new();
    for (i, f) in ir.functions.iter().enumerate() {
        if f.name == "main" {
            continue;
        }
        let n: usize = f.blocks.iter().map(|b| b.insts.len()).sum();
        if n > INLINE_MAX_CALLEE_INSTS {
            continue;
        }
        let mut ok = f.blocks.len() == 1;
        // recursive functions are never inlined (would expand forever)
        let rec = reaches(&calls, &f.name, &f.name);
        if rec {
            ok = false;
        }
        if std::env::var("ORE_DEBUG_INLINE").is_ok() {
            eprintln!(
                "inline eval: {} n={} blocks={} rec={} ok={}",
                f.name,
                n,
                f.blocks.len(),
                rec,
                ok
            );
        }
        if ok {
            for inst in &f.blocks[0].insts {
                match inst {
                    Inst::Call { .. } | Inst::ClosureCall { .. } => {
                        // calls are fine as long as the callee is not recursive
                        // (the single-pass inlining can't cascade into itself)
                    }
                    Inst::Jump { .. }
                    | Inst::BrZero { .. }
                    | Inst::BrNotZero { .. }
                    | Inst::BrCmp { .. }
                    | Inst::Alloc { .. }
                    | Inst::MkBox { .. }
                    | Inst::MkClosure { .. } => {
                        ok = false;
                        break;
                    }
                    _ => {}
                }
            }
        }
        if ok {
            if std::env::var("ORE_DEBUG_INLINE").is_ok() {
                eprintln!("inline candidate: {}", f.name);
            }
            inlineable.push(i);
        }
    }
    if inlineable.is_empty() {
        return;
    }
    // snapshot the callee bodies (they are only read; callers are rewritten)
    let callee_snap: Vec<Function> = inlineable.iter().map(|&i| ir.functions[i].clone()).collect();

    // inline into every function
    for f in &mut ir.functions {
        let vreg_ty = &mut f.vreg_ty;
        let n_vregs = &mut f.n_vregs;
        let mut total = f.blocks.iter().map(|b| b.insts.len()).sum::<usize>();
        for block in &mut f.blocks {
            let mut out: Vec<Inst> = Vec::with_capacity(block.insts.len());
            for inst in &block.insts {
                if let Inst::Call {
                    dst: Some(d),
                    name,
                    args,
                } = inst
                {
                    if let Some(cal) = callee_snap
                        .iter()
                        .find(|c| &c.name == name)
                    {
                        if total <= INLINE_MAX_CALLER_INSTS {
                            inline_call(vreg_ty, n_vregs, &mut out, *d, cal, args);
                            total += cal.blocks[0].insts.len();
                            continue;
                        }
                    }
                }
                out.push(inst.clone());
            }
            block.insts = out;
        }
    }

    // drop functions that are no longer referenced (nothing calls them and no
    // closure refers to them)
    let mut referenced: Vec<String> = Vec::new();
    for f in &ir.functions {
        for b in &f.blocks {
            for inst in &b.insts {
                match inst {
                    Inst::Call { name, .. } => referenced.push(name.clone()),
                    Inst::MkClosure { fn_name, .. } => referenced.push(fn_name.clone()),
                    _ => {}
                }
            }
        }
    }
    ir.functions.retain(|f| f.name == "main" || referenced.contains(&f.name));
}

// Expand one call into `out`: param moves, the callee body with a final
// move-to-dst replacing its Ret.
fn inline_call(
    vreg_ty: &mut HashMap<VReg, Ty>,
    n_vregs: &mut u32,
    out: &mut Vec<Inst>,
    dst: VReg,
    cal: &Function,
    args: &[VReg],
) {
    let off = *n_vregs;
    let body = &cal.blocks[0].insts;
    // param moves: callee params are vregs p.2, in order
    for (i, (_, pty, preg)) in cal.params.iter().enumerate() {
        let arg = args.get(i).copied().unwrap_or_else(|| {
            // missing arg (shouldn't happen): use a zero const
            let z = *n_vregs;
            *n_vregs += 1;
            out.push(Inst::LoadConst {
                dst: z,
                ty: *pty,
                val: ConstVal::Int(0),
            });
            z
        });
        let p = *preg + off;
        out.push(Inst::Move { dst: p, src: arg });
        if let Some(ty) = cal.vreg_ty.get(preg) {
            vreg_ty.insert(p, *ty);
        }
    }
    // callee body, vregs remapped, Ret replaced by move to dst. Anything after
    // the first Ret is unreachable dead code — truncated.
    for inst in body {
        match inst {
            Inst::Ret { val: Some(v), ty } => {
                let _ = ty;
                out.push(Inst::Move { dst, src: *v + off });
                break;
            }
            Inst::Ret { val: None, .. } => {
                break;
            }
            other => {
                out.push(remap_inst(other, off));
            }
        }
    }
    // register the remapped vregs and grow the caller's vreg count
    for (v, ty) in &cal.vreg_ty {
        vreg_ty.insert(*v + off, *ty);
    }
    *n_vregs += cal.n_vregs;
}

fn remap_inst(inst: &Inst, off: VReg) -> Inst {
    match inst {
        Inst::Move { dst, src } => Inst::Move { dst: dst + off, src: src + off },
        Inst::LoadConst { dst, ty, val } => Inst::LoadConst { dst: dst + off, ty: *ty, val: val.clone() },
        Inst::Bin { op, dst, a, b } => Inst::Bin { op: *op, dst: dst + off, a: a + off, b: b + off },
        Inst::FBin { op, dst, a, b } => Inst::FBin { op: *op, dst: dst + off, a: a + off, b: b + off },
        Inst::Cmp { op, dst, a, b } => Inst::Cmp { op: *op, dst: dst + off, a: a + off, b: b + off },
        Inst::I2F { dst, src } => Inst::I2F { dst: dst + off, src: src + off },
        Inst::F2I { dst, src } => Inst::F2I { dst: dst + off, src: src + off },
        Inst::Un { op, dst, src } => Inst::Un { op: *op, dst: dst + off, src: src + off },
        Inst::ArrGet { dst, base, idx } => Inst::ArrGet { dst: dst + off, base: base + off, idx: idx + off },
        Inst::ArrSet { base, idx, val } => Inst::ArrSet { base: base + off, idx: idx + off, val: val + off },
        Inst::FieldGet { dst, base, off: o } => Inst::FieldGet { dst: dst + off, base: base + off, off: *o },
        Inst::FieldSet { base, off: o, val } => Inst::FieldSet { base: base + off, off: *o, val: val + off },
        Inst::BoxLoad { dst, bptr } => Inst::BoxLoad { dst: dst + off, bptr: bptr + off },
        Inst::BoxStore { bptr, val } => Inst::BoxStore { bptr: bptr + off, val: val + off },
        Inst::StrLen { dst, s } => Inst::StrLen { dst: dst + off, s: s + off },
        Inst::StrCode { dst, s, idx } => Inst::StrCode { dst: dst + off, s: s + off, idx: idx + off },
        Inst::StrEq { dst, a, b } => Inst::StrEq { dst: dst + off, a: a + off, b: b + off },
        Inst::StrSlice { dst, s, a, b } => Inst::StrSlice { dst: dst + off, s: s + off, a: a + off, b: b + off },
        Inst::StrCat { dst, a, b } => Inst::StrCat { dst: dst + off, a: a + off, b: b + off },
        Inst::ItoA { dst, v } => Inst::ItoA { dst: dst + off, v: v + off },
        Inst::Print { arg, ty } => Inst::Print { arg: arg + off, ty: *ty },
        Inst::Call { dst, name, args } => Inst::Call {
            dst: dst.map(|d| d + off),
            name: name.clone(),
            args: args.iter().map(|a| a + off).collect(),
        },
        Inst::ClosureCall { dst, clos, args, ret } => Inst::ClosureCall {
            dst: dst.map(|d| d + off),
            clos: clos + off,
            args: args.iter().map(|a| a + off).collect(),
            ret: *ret,
        },
        Inst::Ret { val, ty } => Inst::Ret { val: val.map(|v| v + off), ty: *ty },
        Inst::BrZero { cond, target } => Inst::BrZero { cond: cond + off, target: *target },
        Inst::BrNotZero { cond, target } => Inst::BrNotZero { cond: cond + off, target: *target },
        Inst::Jump { target } => Inst::Jump { target: *target },
        Inst::BrCmp { op, a, b, target, invert } => Inst::BrCmp {
            op: *op,
            a: a + off,
            b: b + off,
            target: *target,
            invert: *invert,
        },
        Inst::Nop => Inst::Nop,
        Inst::MkBox { dst, val } => Inst::MkBox { dst: dst + off, val: val + off },
        Inst::MkClosure { dst, fn_name, env } => Inst::MkClosure {
            dst: dst + off,
            fn_name: fn_name.clone(),
            env: env + off,
        },
        Inst::Alloc { dst, nbytes } => Inst::Alloc { dst: dst + off, nbytes: nbytes + off },
    }
}

// Structural simplification of the CFG. Each iteration removes at least one
// block until a fixpoint.
fn simplify_cfg(f: &mut Function) {
    loop {
        let cfg = Cfg::build(f);
        let reach = cfg.reachable();
        if std::env::var("ORE_DEBUG_CFG").is_ok() {
            eprintln!(
                "simplify: {} blocks reach={:?}",
                f.blocks.len(),
                reach
            );
        }
        // 1. merge the first trivial bridge block
        let mut merged = false;
        for b in 1..f.blocks.len() {
            if !reach[b] {
                continue;
            }
            if cfg.is_trivial_bridge(f, b) {
                if std::env::var("ORE_DEBUG_CFG").is_ok() {
                    eprintln!("  merge bridge {} into {}", b, cfg.pred[b][0]);
                    eprintln!("    pred insts: {:?}", f.blocks[cfg.pred[b][0]].insts);
                    eprintln!("    bridge insts: {:?}", f.blocks[b].insts);
                }
                merge_bridge(f, b);
                merged = true;
                break;
            }
        }
        if merged {
            continue;
        }
        // 2. remove the first unreachable block
        let mut removed = false;
        for b in 1..f.blocks.len() {
            if !reach[b] {
                remove_block(f, b);
                removed = true;
                break;
            }
        }
        if removed {
            continue;
        }
        break;
    }
    // 3. drop Nops and redundant `jump next-block` terminators
    for (bi, b) in f.blocks.iter_mut().enumerate() {
        b.insts.retain(|inst| !matches!(inst, Inst::Nop));
        if let Some(Inst::Jump { target }) = b.insts.last() {
            if *target as usize == bi + 1 {
                b.insts.pop();
            }
        }
    }
}

// Merge bridge block `b` (only entered via an unconditional Jump from its sole
// predecessor) into that predecessor. Every branch that targets `b` is
// redirected to the merged block, then b is removed and indices remapped.
fn merge_bridge(f: &mut Function, b: usize) {
    let cfg = Cfg::build(f);
    let p = cfg.pred[b][0];
    // drop the predecessor's unconditional Jump into b
    f.blocks[p].insts.pop();
    // redirect all other branches that target b (a conditional branch from some
    // other block would have made b non-trivial, but be safe anyway)
    for block in &mut f.blocks {
        for inst in &mut block.insts {
            match inst {
                Inst::Jump { target }
                | Inst::BrZero { target, .. }
                | Inst::BrNotZero { target, .. }
                | Inst::BrCmp { target, .. } => {
                    if *target as usize == b {
                        *target = p as u32;
                    }
                }
                _ => {}
            }
        }
    }
    // append b's instructions
    let insts = std::mem::take(&mut f.blocks[b].insts);
    f.blocks[p].insts.extend(insts);
    remove_block(f, b);
}

// Remove block `b` and shift all indices above it down by one. Any Jump
// targeting the removed block must live in an unreachable block (both the
// bridge case and the unreachable case guarantee this), so such targets are
// left stale at 0 until their own block is removed in a later iteration.
fn remove_block(f: &mut Function, b: usize) {
    f.blocks.remove(b);
    for block in &mut f.blocks {
        for inst in &mut block.insts {
            match inst {
                Inst::Jump { target } | Inst::BrZero { target, .. }
                | Inst::BrNotZero { target, .. } | Inst::BrCmp { target, .. } => {
                    if *target as usize > b {
                        *target -= 1;
                    }
                }
                _ => {}
            }
        }
    }
}

fn opt_fn(f: &mut Function) {
    // count uses of every vreg (post-rewrite approximations: recompute after)
    for block in &mut f.blocks {
        let mut known: HashMap<VReg, Known> = HashMap::new();
        let mut out: Vec<Inst> = Vec::with_capacity(block.insts.len());
        for inst in std::mem::take(&mut block.insts) {
            // width-changing moves (int U8->Int, float F32<->Float) are not pure copies;
            // rewriting them via const/copy propagation would lose the conversion and break
            // width-exact verification and float bit patterns
            if let Inst::Move { dst, src } = &inst {
                if f.vreg_ty.get(dst) != f.vreg_ty.get(src) {
                    record_defs(&inst, &mut known);
                    out.push(inst);
                    continue;
                }
            }
            // rewrite operands via known copies/consts
            let rw = rewrite_inst(&inst, &known);
            match rw {
                Some(Inst::Move { dst, src }) => {
                    // record copy: dst holds whatever src holds (same type, checked above)
                    let k = known.get(&src).cloned().unwrap_or(Known::Copy(src));
                    known.insert(dst, k);
                    out.push(Inst::Move { dst, src });
                }
                Some(Inst::LoadConst { dst, ty, val }) => {
                    known.insert(dst, Known::Const(val.clone()));
                    out.push(Inst::LoadConst { dst, ty, val });
                }
                Some(inst) => {
                    record_defs(&inst, &mut known);
                    out.push(inst);
                }
                None => {
                    // dead instruction (dst unused): drop
                    record_defs(&inst, &mut known);
                }
            }
        }
        block.insts = out;
    }

    // second pass: drop pure instructions whose dst is never used anywhere
    let uses = count_uses(f);
    for block in &mut f.blocks {
        block.insts.retain(|inst| {
            let is_pure = matches!(
                inst,
                Inst::LoadConst { .. }
                    | Inst::Bin { .. }
                    | Inst::FBin { .. }
                    | Inst::Cmp { .. }
                    | Inst::I2F { .. }
                    | Inst::F2I { .. }
                    | Inst::Un { .. }
                    | Inst::Move { .. }
                    | Inst::BoxLoad { .. }
                    | Inst::FieldGet { .. }
            );
            if is_pure {
                if let Some(d) = inst_def(inst) {
                    if uses.get(&d).copied().unwrap_or(0) == 0 {
                        return false;
                    }
                }
            }
            true
        });
    }
}

#[derive(Clone, Debug)]
enum Known {
    Const(ConstVal),
    Copy(VReg),
}

fn count_uses(f: &Function) -> HashMap<VReg, u32> {
    let mut uses = HashMap::new();
    for b in &f.blocks {
        for inst in &b.insts {
            for v in inst_uses(inst) {
                *uses.entry(v).or_insert(0) += 1;
            }
        }
    }
    uses
}

fn record_defs(inst: &Inst, known: &mut HashMap<VReg, Known>) {
    if let Some(d) = inst_def(inst) {
        known.remove(&d);
    }
}

fn inst_def(i: &Inst) -> Option<VReg> {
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

fn inst_uses(i: &Inst) -> Vec<VReg> {
    match i {
        Inst::Move { src, .. }
        | Inst::I2F { src, .. }
        | Inst::F2I { src, .. }
        | Inst::Un { src, .. } => vec![*src],
        Inst::Bin { a, b, .. }
        | Inst::FBin { a, b, .. }
        | Inst::Cmp { a, b, .. }
        | Inst::BrCmp { a, b, .. } => vec![*a, *b],
        Inst::Alloc { nbytes, .. } => vec![*nbytes],
        Inst::ArrGet { base, idx, .. } => vec![*base, *idx],
        Inst::ArrSet { base, idx, val } => vec![*base, *idx, *val],
        Inst::FieldGet { base, .. } => vec![*base],
        Inst::FieldSet { base, val, .. } => vec![*base, *val],
        Inst::MkBox { val, .. } => vec![*val],
        Inst::BoxLoad { bptr, .. } => vec![*bptr],
        Inst::BoxStore { bptr, val } => vec![*bptr, *val],
        Inst::MkClosure { env, .. } => vec![*env],
        Inst::Call { args, .. } => args.clone(),
        Inst::ClosureCall { clos, args, .. } => {
            let mut v = vec![*clos];
            v.extend(args.iter().copied());
            v
        }
        Inst::Print { arg, .. } => vec![*arg],
        Inst::StrLen { s, .. } => vec![*s],
        Inst::StrCode { s, idx, .. } => vec![*s, *idx],
        Inst::StrEq { a, b, .. } => vec![*a, *b],
        Inst::StrSlice { s, a, b, .. } => vec![*s, *a, *b],
        Inst::StrCat { a, b, .. } => vec![*a, *b],
        Inst::ItoA { v, .. } => vec![*v],
        Inst::Ret { val: Some(v), .. } => vec![*v],
        Inst::BrZero { cond, .. } | Inst::BrNotZero { cond, .. } => vec![*cond],
        _ => vec![],
    }
}

fn resolve(known: &HashMap<VReg, Known>, v: VReg) -> Known {
    // chase copy chains (bounded)
    let mut cur = v;
    let mut steps = 0;
    loop {
        match known.get(&cur) {
            Some(Known::Const(c)) => return Known::Const(c.clone()),
            Some(Known::Copy(n)) => {
                cur = *n;
                steps += 1;
                if steps > 64 {
                    return Known::Copy(cur);
                }
            }
            None => return Known::Copy(cur),
        }
    }
}

// rewrite instruction operands based on `known`; returns None if the
// instruction's result is provably dead (its dst becomes unused after
// constant folding) — we currently only drop pure instructions.
fn rewrite_inst(inst: &Inst, known: &HashMap<VReg, Known>) -> Option<Inst> {
    // resolve a vreg operand into either a const or the canonical copy target
    let resolve_op = |known: &HashMap<VReg, Known>, v: VReg| -> Option<(VReg, ConstVal)> {
        match resolve(known, v) {
            Known::Const(c) => Some((v, c)),
            Known::Copy(_) => None,
        }
    };

    match inst {
        Inst::Move { dst, src } => {
            // if src is a known constant, rewrite to LoadConst
            if let Known::Const(c) = resolve(known, *src) {
                let ty = match &c {
                    ConstVal::Int(_) => Ty::Int,
                    ConstVal::Float(_) => Ty::Float,
                    ConstVal::Bool(_) => Ty::Bool,
                    ConstVal::Str(_) => Ty::Str,
                };
                return Some(Inst::LoadConst { dst: *dst, ty, val: c });
            }
            // if src is a copy of another vreg, point directly at it
            if let Known::Copy(n) = resolve(known, *src) {
                if n != *src {
                    return Some(Inst::Move { dst: *dst, src: n });
                }
            }
            Some(inst.clone())
        }
        Inst::Bin { op, dst, a, b } => {
            let ca = resolve_op(known, *a).map(|x| x.1);
            let cb = resolve_op(known, *b).map(|x| x.1);
            if let (Some(ConstVal::Int(x)), Some(ConstVal::Int(y))) = (&ca, &cb) {
                let folded = fold_int(*op, *x, *y);
                if let Some(v) = folded {
                    return Some(Inst::LoadConst {
                        dst: *dst,
                        ty: Ty::Int,
                        val: ConstVal::Int(v),
                    });
                }
            }
            if let (Some(ConstVal::Float(x)), Some(ConstVal::Float(y))) = (&ca, &cb) {
                let ax = f64::from_bits(*x);
                let ay = f64::from_bits(*y);
                let folded = fold_float(*op, ax, ay);
                if let Some(v) = folded {
                    return Some(Inst::LoadConst {
                        dst: *dst,
                        ty: Ty::Float,
                        val: ConstVal::Float(v.to_bits()),
                    });
                }
            }
            // copy propagation on operands
            let mut ni = inst.clone();
            if let Inst::Bin { a: na, b: nb, .. } = &mut ni {
                if let Known::Copy(n) = resolve(known, *a) {
                    *na = n;
                }
                if let Known::Copy(n) = resolve(known, *b) {
                    *nb = n;
                }
            }
            Some(ni)
        }
        Inst::Cmp { op, dst, a, b } => {
            let ca = resolve_op(known, *a).map(|x| x.1);
            let cb = resolve_op(known, *b).map(|x| x.1);
            if let (Some(ConstVal::Int(x)), Some(ConstVal::Int(y))) = (&ca, &cb) {
                let v = cmp_int(*op, *x, *y);
                return Some(Inst::LoadConst {
                    dst: *dst,
                    ty: Ty::Bool,
                    val: ConstVal::Bool(v),
                });
            }
            let mut ni = inst.clone();
            if let Inst::Cmp { a: na, b: nb, .. } = &mut ni {
                if let Known::Copy(n) = resolve(known, *a) {
                    *na = n;
                }
                if let Known::Copy(n) = resolve(known, *b) {
                    *nb = n;
                }
            }
            Some(ni)
        }
        Inst::BrCmp { a, b, target, invert, op } => {
            let ca = resolve_op(known, *a).map(|x| x.1);
            let cb = resolve_op(known, *b).map(|x| x.1);
            if let (Some(ConstVal::Int(x)), Some(ConstVal::Int(y))) = (&ca, &cb) {
                let t = cmp_int(*op, *x, *y);
                let taken = if *invert { !t } else { t };
                if taken {
                    return Some(Inst::Jump { target: *target });
                }
                // never taken: keep a dead branch (fallthrough is the next block)
                return Some(Inst::Nop);
            }
            let mut ni = inst.clone();
            if let Inst::BrCmp { a: na, b: nb, .. } = &mut ni {
                if let Known::Copy(n) = resolve(known, *a) {
                    *na = n;
                }
                if let Known::Copy(n) = resolve(known, *b) {
                    *nb = n;
                }
            }
            Some(ni)
        }
        _ => {
            // generic copy propagation on operands
            let mut ni = inst.clone();
            match &mut ni {
                Inst::Call { args, .. } | Inst::ClosureCall { args, .. } => {
                    for a in args.iter_mut() {
                        if let Known::Copy(n) = resolve(known, *a) {
                            *a = n;
                        }
                    }
                }
                Inst::Move { src, .. } => {
                    if let Known::Copy(n) = resolve(known, *src) {
                        *src = n;
                    }
                }
                Inst::I2F { src, .. } | Inst::F2I { src, .. } | Inst::Un { src, .. } => {
                    if let Known::Copy(n) = resolve(known, *src) {
                        *src = n;
                    }
                }
                Inst::Bin { a, b, .. }
                | Inst::FBin { a, b, .. }
                | Inst::Cmp { a, b, .. }
                | Inst::BrCmp { a, b, .. } => {
                    if let Known::Copy(n) = resolve(known, *a) {
                        *a = n;
                    }
                    if let Known::Copy(n) = resolve(known, *b) {
                        *b = n;
                    }
                }
                Inst::ArrGet { base, idx, .. } | Inst::ArrSet { base, idx, .. } => {
                    if let Known::Copy(n) = resolve(known, *base) {
                        *base = n;
                    }
                    if let Known::Copy(n) = resolve(known, *idx) {
                        *idx = n;
                    }
                }
                Inst::BoxStore { val, .. } | Inst::FieldSet { val, .. } => {
                    if let Known::Copy(n) = resolve(known, *val) {
                        *val = n;
                    }
                }
                Inst::Print { arg, .. } | Inst::Ret { val: Some(arg), .. } => {
                    if let Known::Copy(n) = resolve(known, *arg) {
                        *arg = n;
                    }
                }
                _ => {}
            }
            Some(ni)
        }
    }
}

fn fold_int(op: BinOp, a: i64, b: i64) -> Option<i64> {
    match op {
        BinOp::Add => a.checked_add(b),
        BinOp::Sub => a.checked_sub(b),
        BinOp::Mul => a.checked_mul(b),
        BinOp::Div => (b != 0).then(|| a.checked_div(b)).flatten(),
        BinOp::Mod => (b != 0).then(|| Some(a % b)).flatten(),
        BinOp::BitAnd => Some(a & b),
        BinOp::BitOr => Some(a | b),
        BinOp::BitXor => Some(a ^ b),
        BinOp::Shl => Some(a.wrapping_shl(b as u32)),
        BinOp::Shr => Some(a.wrapping_shr(b as u32)),
        _ => None,
    }
}

fn fold_float(op: BinOp, a: f64, b: f64) -> Option<f64> {
    match op {
        BinOp::Add => Some(a + b),
        BinOp::Sub => Some(a - b),
        BinOp::Mul => Some(a * b),
        BinOp::Div => Some(a / b),
        _ => None,
    }
}

fn cmp_int(op: crate::ir::CmpOp, a: i64, b: i64) -> bool {
    match op {
        crate::ir::CmpOp::Eq => a == b,
        crate::ir::CmpOp::Ne => a != b,
        crate::ir::CmpOp::Lt => a < b,
        crate::ir::CmpOp::Le => a <= b,
        crate::ir::CmpOp::Gt => a > b,
        crate::ir::CmpOp::Ge => a >= b,
    }
}
