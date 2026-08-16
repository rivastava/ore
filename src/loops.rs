use crate::ir::{Function, Inst};

// Natural-loop analysis for the optimizer: dominators, loop membership, latch
// and preheader identification. Conservative: only handles single-latch
// natural loops with a unique preheader.

pub struct Loops {
    pub headers: Vec<usize>,
    pub blocks: Vec<Vec<usize>>,
    pub latches: Vec<Vec<usize>>,
    pub preheaders: Vec<Option<usize>>,
}

pub fn analyze(f: &Function) -> Loops {
    let n = f.blocks.len();
    let mut succ: Vec<Vec<usize>> = vec![Vec::new(); n];
    let mut pred: Vec<Vec<usize>> = vec![Vec::new(); n];
    for (bi, b) in f.blocks.iter().enumerate() {
        for inst in &b.insts {
            let t = match inst {
                Inst::Jump { target } => Some(*target as usize),
                Inst::BrZero { target, .. }
                | Inst::BrNotZero { target, .. }
                | Inst::BrCmp { target, .. } => Some(*target as usize),
                _ => None,
            };
            if let Some(t) = t {
                if !succ[bi].contains(&t) {
                    succ[bi].push(t);
                    pred[t].push(bi);
                }
            }
        }
        match b.insts.last() {
            Some(Inst::Jump { .. }) | Some(Inst::Ret { .. }) => {}
            _ => {
                if bi + 1 < n {
                    let t = bi + 1;
                    if !succ[bi].contains(&t) {
                        succ[bi].push(t);
                        pred[t].push(bi);
                    }
                }
            }
        }
    }

    // --- dominators: iterative fixpoint ---
    let mut dom: Vec<Vec<usize>> = vec![Vec::new(); n];
    dom[0] = vec![0];
    for b in 1..n {
        dom[b] = (0..n).collect();
    }
    loop {
        let mut changed = false;
        for b in 1..n {
            if pred[b].is_empty() {
                continue;
            }
            let mut newd: Vec<usize> = dom[pred[b][0]].clone();
            for &p in pred[b].iter().skip(1) {
                newd.retain(|x| dom[p].contains(x));
            }
            newd.push(b);
            newd.sort_unstable();
            newd.dedup();
            if newd != dom[b] {
                dom[b] = newd;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }

    // --- back edges: (p -> h) with h dominating p (including self-loops,
    // which arise when CFG simplification merges header/latch/body) ---
    let mut back_edges: Vec<(usize, usize)> = Vec::new();
    for (p, sl) in succ.iter().enumerate() {
        for &h in sl {
            if dom[p].contains(&h) {
                back_edges.push((p, h));
            }
        }
    }

    // --- natural loops per header ---
    let mut headers: Vec<usize> = Vec::new();
    let mut loop_blocks: Vec<Vec<usize>> = Vec::new();
    let mut latches: Vec<Vec<usize>> = Vec::new();
    for &(lp, h) in &back_edges {
        let hidx = match headers.iter().position(|&x| x == h) {
            Some(i) => i,
            None => {
                headers.push(h);
                loop_blocks.push(vec![h]);
                latches.push(Vec::new());
                loop_blocks.len() - 1
            }
        };
        if !latches[hidx].contains(&lp) {
            latches[hidx].push(lp);
        }
        // collect blocks that can reach lp without passing through h
        let mut stack = vec![lp];
        let mut visited = vec![false; n];
        while let Some(b) = stack.pop() {
            if visited[b] || b == h {
                continue;
            }
            visited[b] = true;
            if !loop_blocks[hidx].contains(&b) {
                loop_blocks[hidx].push(b);
            }
            stack.extend(pred[b].iter().copied());
        }
    }

    let mut preheaders: Vec<Option<usize>> = Vec::new();
    for hidx in 0..headers.len() {
        let h = headers[hidx];
        let outside: Vec<usize> = pred[h]
            .iter()
            .copied()
            .filter(|p| !loop_blocks[hidx].contains(p))
            .collect();
        if outside.len() == 1 {
            preheaders.push(Some(outside[0]));
        } else {
            preheaders.push(None);
        }
    }

    Loops {
        headers,
        blocks: loop_blocks,
        latches,
        preheaders,
    }
}
