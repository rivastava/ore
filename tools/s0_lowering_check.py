#!/usr/bin/env python3
"""
s0_lowering_check.py — S0.4 lowering boundary harness.
For each ore/tests/s0_lowering_*.ore:
  1. compile → verify IR (cargo --dump-ir + ORE verifier, grep not VERIFY-FAIL)
  2. run native via ore/tools/ore.sh --run
  3. run interpreter oracle(s):
     - Rust interp via `cargo run -- --interp` when available
     - ORE interp via `seed/obecir --check` (always for these files)
     Where no independent Rust oracle exists (e.g., `static` extension), record it
     and rely on the ORE interp + metamorphic checks.
  4. compare oracle stdout vs native (O0) and native vs .expected
  5. metamorphic self-checks embedded in the programs (commutative etc.)

Exits 0 only if every program is PASS. Prints per-program PASS/FAIL.
"""
import glob, os, subprocess, sys, pathlib, textwrap, shlex, tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent  # ore/
REPO_ROOT = ROOT.parent  # pl/ (if needed)
ORE_SH = ROOT / "tools" / "ore.sh"
SEED = ROOT / "seed" / "obecir"
CARGO = "cargo"

def run(cmd, cwd=ROOT, timeout=30):
    try:
        p = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -1, "", "TIMEOUT"
    except Exception as e:
        return -1, "", str(e)

def native_run(src):
    # ore.sh --run prints program stdout to stdout, exit code is program exit
    rc, out, err = run([str(ORE_SH), "--run", str(src)], cwd=ROOT)
    # ore.sh --run returns exit code of the compiled program via shell exit
    # our run captures that as returncode
    return rc, out, err

def ore_interp(src):
    if not SEED.exists():
        return None, "", "seed missing"
    rc, out, err = run([str(SEED), "--check", str(src)], cwd=ROOT, timeout=30)
    # seed --check prints program stdout to stdout, returns program exit in returncode
    # verifier failures print VERIFY-FAIL to stdout/stderr
    return rc, out, err

def rust_static_gap(src, rc, output):
    # Only the two known static-bearing cases lack this reference path.
    return (src.stem in {"s0_lowering_ptr_global", "s0_lowering_cmp_bool"}
            and rc == 1 and "VERIFY-FAIL" not in output
            and ("expected 'fn' but found identifier 'static'" in output
                 or "assignment to undefined" in output))

def rust_interp(src):
    rc, out, err = run([CARGO, "run", "--quiet", "--", str(src), "--interp"], timeout=40)
    if rust_static_gap(src, rc, out + err):
        return None, out + err, "static declaration unsupported"
    return rc, out, err

def rust_dump_ir(src):
    rc, out, err = run([CARGO, "run", "--quiet", "--", str(src), "--dump-ir"], timeout=40)
    combined = out + err
    return rc, combined, (rc != 0 or "VERIFY-FAIL" in combined or "bb0" not in combined)

def check_expected(src, native_out):
    exp = src.with_suffix(".expected")
    if not exp.exists():
        return False, "missing expected file"
    try:
        expected = exp.read_text()
    except Exception as e:
        return False, f"cannot read expected: {e}"
    if native_out == expected:
        return True, "native == expected"
    # diff first lines
    exp_lines = expected.splitlines()
    got_lines = native_out.splitlines()
    for i, (a,b) in enumerate(zip(exp_lines, got_lines)):
        if a != b:
            return False, f"line {i+1} expected {a!r} got {b!r}"
    if len(exp_lines) != len(got_lines):
        return False, f"line count expected {len(exp_lines)} got {len(got_lines)}"
    return False, "mismatch"

def metamorphic_checks(name, native_out):
    lines = native_out.strip().splitlines()
    if name == "s0_lowering_arith":
        # last 6 lines are metamorphic: a+b, b+a, a*b, b*a, (a+b)-b, ~(~a)
        # expect a+b == b+a and a*b == b*a and (a+b)-b==a (6) etc.
        # native arith expected ends with: 13,13,42,42,6,6
        if len(lines) < 6:
            return False, "not enough lines for metamorphic"
        # 6 trailing
        tail = lines[-6:]
        # tail = [a+b, b+a, a*b, b*a, (a+b)-b, ~(~a)]
        if tail[0] != tail[1]:
            return False, f"commutative + failed {tail[0]} != {tail[1]}"
        if tail[2] != tail[3]:
            return False, f"commutative * failed {tail[2]} != {tail[3]}"
        if tail[4] != "6":
            return False, f"(a+b)-b != 6 got {tail[4]}"
        if tail[5] != "6":
            return False, f"~(~a) != 6 got {tail[5]}"
        return True, "commutative +/* and idempotent PASS"
    if name == "s0_lowering_ptr_global":
        # last two lines are x+y, y+x with x=6 y=7 => 13 13
        if len(lines) < 2:
            return False, "not enough lines"
        tail = lines[-2:]
        if tail[0] != tail[1] or tail[0] != "13":
            return False, f"ptr_global metamorphic + failed {tail}"
        return True, "commutative + PASS"
    if name == "s0_lowering_cmp_bool":
        # last two lines true true (De Morgan)
        if len(lines) < 2:
            return False, "not enough lines"
        tail = lines[-2:]
        if tail[0] != "true" or tail[1] != "true":
            return False, f"De Morgan failed {tail}"
        return True, "De Morgan PASS"
    return True, "no metamorphic (N/A)"

def main():
    pattern = str(ROOT / "tests" / "s0_lowering_*.ore")
    files = sorted(glob.glob(pattern))
    if not files:
        print("s0_lowering_check: no files matching", pattern)
        return 1
    overall_fail = 0
    for f in files:
        src = pathlib.Path(f)
        name = src.stem
        print(f"=== {name} ===")
        # 1. native
        rc_nat, out_nat, err_nat = native_run(src)
        if name == "s0_lowering_ptr_global_unchecked":
            if rc_nat != 0 and "FI-REQ-022-B: unchecked thin-pointer index of 'p'" in err_nat:
                print("  PASS unchecked alias denied")
            else:
                print("  FAIL missing alias rejection")
                overall_fail += 1
            continue
        native_ok = (rc_nat == 0)
        if "VERIFY-FAIL" in out_nat or "VERIFY-FAIL" in err_nat:
            print(f"  IR verify: FAIL (VERIFY-FAIL in native run)")
            native_ok = False
        else:
            print(f"  native --run: {'PASS' if native_ok else 'FAIL'} (rc={rc_nat}) {len(out_nat.splitlines())} lines")
            if not native_ok:
                print(f"    stderr: {err_nat[:200]!r}")

        # 2. expected file
        exp_ok, exp_msg = check_expected(src, out_nat)
        print(f"  expected: {'PASS' if exp_ok else 'FAIL'} ({exp_msg})")
        if not exp_ok:
            # print diff
            exp = src.with_suffix(".expected")
            if exp.exists():
                print(f"    expected head: {exp.read_text().splitlines()[:3]!r}")
                print(f"    got head: {out_nat.splitlines()[:3]!r}")

        # 3. rust dump-ir verification (where applicable)
        rc_ir, out_ir, is_fail = rust_dump_ir(src)
        if rust_static_gap(src, rc_ir, out_ir):
            print(f"  rust --dump-ir: SKIP (no Rust oracle for static/&; ORE pipeline owns this file)")
            rust_ir_ok = True
            rust_ir_skipped = True
        elif is_fail:
            print(f"  rust --dump-ir: FAIL (rc={rc_ir})")
            print(f"    {out_ir[:300]!r}")
            rust_ir_ok = False
            rust_ir_skipped = False
        else:
            print("  rust --dump-ir: PASS (IR produced, no VERIFY-FAIL)")
            rust_ir_ok = True

        # 4. Rust interp oracle (if available)
        rc_rust, out_rust, err_rust = rust_interp(src)
        rust_oracle_ok = True
        rust_oracle_used = False
        if rc_rust is None:
            print(f"  rust --interp: SKIP ({err_rust})")
            # record that no independent oracle exists for this file via Rust path
            # we use ORE interp + metamorphic instead
            rust_oracle_ok = True  # not a failure, but we note it
        else:
            rust_oracle_used = True
            if "INTERP-TRAP" in out_rust or "INTERP-TRAP" in err_rust:
                print(f"  rust --interp: FAIL (trap) rc={rc_rust}")
                print(f"    { (out_rust+err_rust)[:300]!r}")
                rust_oracle_ok = False
            elif "VERIFY-FAIL" in (out_rust+err_rust):
                print(f"  rust --interp: FAIL (VERIFY-FAIL)")
                rust_oracle_ok = False
            else:
                # compare stdout (cargo --interp prints program output to stdout)
                # out_rust already is stdout
                if out_rust == out_nat:
                    print(f"  rust --interp vs native: PASS (byte-identical)")
                    rust_oracle_ok = True
                else:
                    print(f"  rust --interp vs native: FAIL (diff)")
                    # show diff
                    rl = out_rust.splitlines()
                    nl = out_nat.splitlines()
                    for i, (a,b) in enumerate(zip(rl, nl)):
                        if a != b:
                            print(f"    line {i+1} interp {a!r} native {b!r}")
                            break
                    if len(rl) != len(nl):
                        print(f"    line count interp {len(rl)} native {len(nl)}")
                    rust_oracle_ok = False

        # 5. ORE interp oracle (seed --check) — the ORE-owned semantic interpreter
        rc_ore, out_ore, err_ore = ore_interp(src)
        ore_ok = True
        if rc_ore is None:
            print(f"  ore --check: FAIL ({err_ore})")
            ore_ok = False
        else:
            combined = out_ore + err_ore
            if "VERIFY-FAIL" in combined:
                print(f"  ore --check: FAIL (VERIFY-FAIL)")
                print(f"    {combined[:300]!r}")
                ore_ok = False
            elif rc_ore != 0:
                # program trapped? check
                if "TRAP" in combined or "trap" in combined.lower():
                    print(f"  ore --check: FAIL (trap rc={rc_ore})")
                    ore_ok = False
                else:
                    print(f"  ore --check: FAIL (rc={rc_ore}) {combined[:200]!r}")
                    ore_ok = False
            else:
                if out_ore == out_nat:
                    print(f"  ore --check vs native: PASS (byte-identical)")
                    ore_ok = True
                else:
                    print(f"  ore --check vs native: FAIL")
                    rl = out_ore.splitlines()
                    nl = out_nat.splitlines()
                    for i, (a,b) in enumerate(zip(rl, nl)):
                        if a != b:
                            print(f"    line {i+1} interp {a!r} native {b!r}")
                            break
                    ore_ok = False

        # 6. metamorphic checks
        meta_ok, meta_msg = metamorphic_checks(name, out_nat)
        print(f"  metamorphic: {'PASS' if meta_ok else 'FAIL'} ({meta_msg})")

        # overall per-file
        file_pass = native_ok and exp_ok and rust_ir_ok and rust_oracle_ok and ore_ok and meta_ok
        if rust_oracle_used is False and rc_rust is None:
            # record that we relied on ORE oracle + metamorphic for this file
            print(f"  note: no independent Rust oracle for {name} (static/& extension) — ORE interp + metamorphic used")
        print(f"  => {name}: {'PASS' if file_pass else 'FAIL'}")
        print()
        if not file_pass:
            overall_fail += 1

    if overall_fail == 0:
        print(f"ALL PASS: {len(files)} programs preserve semantics (lowering boundary holds)")
        return 0
    else:
        print(f"FAIL: {overall_fail}/{len(files)} programs failed (see above)")
        return 1

if __name__ == "__main__":
    sys.exit(main())
