use crate::ir::{Function, Inst};

pub struct Cfg {
    pub succ: Vec<Vec<usize>>,
    pub pred: Vec<Vec<usize>>,
}

impl Cfg {
    pub fn build(f: &Function) -> Cfg {
        let n = f.blocks.len();
        let mut succ: Vec<Vec<usize>> = vec![Vec::new(); n];
        let mut pred: Vec<Vec<usize>> = vec![Vec::new(); n];
        let mut add_edge = |from: usize, to: usize| {
            if !succ[from].contains(&to) {
                succ[from].push(to);
                pred[to].push(from);
            }
        };
        for (bi, b) in f.blocks.iter().enumerate() {
            for inst in &b.insts {
                match inst {
                    Inst::Jump { target } => add_edge(bi, *target as usize),
                    Inst::BrZero { target, .. }
                    | Inst::BrNotZero { target, .. }
                    | Inst::BrCmp { target, .. } => add_edge(bi, *target as usize),
                    _ => {}
                }
            }
            match b.insts.last() {
                Some(Inst::Jump { .. }) | Some(Inst::Ret { .. }) => {}
                _ => {
                    // implicit fallthrough to the next block
                    if bi + 1 < n {
                        add_edge(bi, bi + 1);
                    }
                }
            }
        }
        Cfg { succ, pred }
    }

    pub fn reachable(&self) -> Vec<bool> {
        let mut seen = vec![false; self.succ.len()];
        let mut stack = vec![0usize];
        while let Some(b) = stack.pop() {
            if seen[b] {
                continue;
            }
            seen[b] = true;
            stack.extend(self.succ[b].iter().copied());
        }
        seen
    }

    // A block is a "trivial" bridge: exactly one predecessor, that predecessor
    // enters it only via a terminal unconditional Jump (no mid-block branches),
    // and it is not the entry block. Merging such a block into its predecessor
    // is always expressible in a linear block model.
    pub fn is_trivial_bridge(&self, f: &Function, b: usize) -> bool {
        if b == 0 || self.pred[b].len() != 1 {
            return false;
        }
        let p = self.pred[b][0];
        // the block must be reachable only through an unconditional terminal Jump
        match f.blocks[p].insts.last() {
            Some(Inst::Jump { target }) => {
                if *target as usize != b {
                    return false;
                }
            }
            _ => return false,
        }
        // no mid-block instruction may branch to b either
        for inst in &f.blocks[p].insts {
            let t = match inst {
                Inst::BrZero { target, .. }
                | Inst::BrNotZero { target, .. }
                | Inst::BrCmp { target, .. } => Some(*target as usize),
                _ => None,
            };
            if t == Some(b) {
                return false;
            }
        }
        true
    }
}

// Validate structural invariants of a function's CFG. Returns a list of errors.
pub fn validate(f: &Function) -> Vec<String> {
    let mut errs = Vec::new();
    let n = f.blocks.len();
    if n == 0 {
        errs.push("function has no blocks".to_string());
        return errs;
    }
    for (bi, b) in f.blocks.iter().enumerate() {
        for inst in &b.insts {
            let targets = match inst {
                Inst::Jump { target } => vec![*target as usize],
                Inst::BrZero { target, .. }
                | Inst::BrNotZero { target, .. }
                | Inst::BrCmp { target, .. } => vec![*target as usize],
                _ => Vec::new(),
            };
            for t in targets {
                if t >= n {
                    errs.push(format!("block {}: branch target {} out of range", bi, t));
                }
            }
            // a terminator may not be in the middle of a block: instructions
            // after Jump/Ret are unreachable
            match inst {
                Inst::Jump { .. } | Inst::Ret { .. } => {
                    // find index of this inst
                    let idx = b
                        .insts
                        .iter()
                        .position(|x| std::ptr::eq(x, inst))
                        .unwrap_or(0);
                    if idx + 1 < b.insts.len() {
                        errs.push(format!(
                            "block {}: unreachable code after terminator (inst {})",
                            bi, idx
                        ));
                        break;
                    }
                }
                _ => {}
            }
        }
        // an unconditional terminator (Jump/Ret) must be the last instruction
        match b.insts.last() {
            Some(Inst::Jump { .. }) | Some(Inst::Ret { .. }) => {}
            _ => {
                for inst in &b.insts {
                    if matches!(inst, Inst::Jump { .. } | Inst::Ret { .. }) {
                        errs.push(format!(
                            "block {}: terminator not at end of block",
                            bi
                        ));
                        break;
                    }
                }
            }
        }
    }
    let cfg = Cfg::build(f);
    let reach = cfg.reachable();
    for (bi, r) in reach.iter().enumerate() {
        if !r && bi != 0 {
            errs.push(format!("block {}: unreachable", bi));
        }
    }
    errs
}

pub fn dump(f: &Function) -> String {
    let mut out = String::new();
    let cfg = Cfg::build(f);
    out.push_str(&format!("function {} ({} blocks)\n", f.name, f.blocks.len()));
    for (bi, b) in f.blocks.iter().enumerate() {
        out.push_str(&format!(
            "  bb{}  preds=[{}] succs=[{}]\n",
            bi,
            cfg.pred[bi]
                .iter()
                .map(|p| format!("bb{}", p))
                .collect::<Vec<_>>()
                .join(","),
            cfg.succ[bi]
                .iter()
                .map(|s| format!("bb{}", s))
                .collect::<Vec<_>>()
                .join(",")
        ));
        for inst in &b.insts {
            out.push_str(&format!("    {:?}\n", inst));
        }
    }
    out
}
