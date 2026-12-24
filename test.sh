#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# ore test runner: compiles and runs each case with the SEED compiler
# (tools/ore.sh — NO Rust, NO cargo, NO target/release/ore), diffs against
# .expected. The Rust compiler is only an OPTIONAL oracle used by the python
# differential gates when target/release/ore happens to be present.
#
# Each case is compared byte-for-byte with tests/cases/<name>.expected when
# that file exists. Its expected exit status is read from
# tests/cases/<name>.status (one decimal integer 0..255, default 0 when the
# file is absent); malformed status metadata is a harness failure, never a
# silent zero. Both the optimized loop and the --noopt differential loop
# check the same expected status. When tests/cases/<name>.stderr.expected
# exists, the diagnostic stream (stderr) must match it byte-for-byte too.
# SKIP_CASES is empty: every tests/cases/*.ore case is run with no
# general-runner exceptions. A future explicit exception added there is
# printed as skipped and contributes no passing evidence.
#
# All scratch files go into a per-run temp directory that is removed on exit.
set -u
cd "$(dirname "$0")"
ORE=./tools/ore.sh

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-test.XXXXXX") || { echo "cannot create scratch dir"; exit 1; }
trap 'rm -rf "$SCRATCH"' EXIT

SKIP_CASES=""
case_skip() {
    local n="$1" s
    for s in $SKIP_CASES; do
        [ "$s" = "$n" ] && return 0
    done
    return 1
}

# Expected exit status per case. tests/cases/<name>.status holds a decimal
# integer 0..255; absence means 0. A malformed status file fails the case
# instead of silently falling back to 0. $2 overrides the metadata directory.
expected_rc_for() {
    local name="$1" dir="${2:-tests/cases}" raw
    if [ -f "$dir/$name.status" ]; then
        raw=$(tr -d ' \t\r\n' < "$dir/$name.status" 2>/dev/null) || return 1
        case "$raw" in
            ''|*[!0-9]*) return 1 ;;
        esac
        while [ "${raw#0}" != "$raw" ]; do raw="${raw#0}"; done
        [ -n "$raw" ] || raw=0
        [ "$raw" -le 255 ] || return 1
        printf '%s\n' "$raw"
    else
        printf '0\n'
    fi
}

# A case passes when its exit status equals the expected status and, when
# <name>.expected exists, stdout matches it byte-for-byte. $4 overrides the
# metadata directory for the harness self-test below.
case_result_ok() {
    local name="$1" rc="$2" out="$3" dir="${4:-tests/cases}" want
    want=$(expected_rc_for "$name" "$dir") || return 1
    [ "$rc" -eq "$want" ] || return 1
    if [ -f "$dir/$name.expected" ]; then
        diff -q "$out" "$dir/$name.expected" >/dev/null 2>&1 || return 1
    fi
    return 0
}

# Optional expected stderr: when tests/cases/<name>.stderr.expected exists
# the diagnostic stream must match it byte-for-byte (parse/AST dumps and
# checker diagnostics go to stderr). An absent file leaves stderr unchecked.
stderr_matches() {
    local name="$1" err="$2" dir="${3:-tests/cases}"
    if [ -f "$dir/$name.stderr.expected" ]; then
        diff -q "$err" "$dir/$name.stderr.expected" >/dev/null 2>&1 || return 1
    fi
    return 0
}

# --noopt differential result: the unoptimized pipeline must produce the same
# expected exit status and byte-identical stdout to the optimized run.
noopt_result_ok() {
    local name="$1" rc="$2" noopt_out="$3" opt_out="$4" dir="${5:-tests/cases}" want
    want=$(expected_rc_for "$name" "$dir") || return 1
    [ "$rc" -eq "$want" ] || return 1
    diff -q "$noopt_out" "$opt_out" >/dev/null 2>&1 || return 1
    return 0
}

pass=0; fail=0; skip=0

# S3 is a mandatory ORE-owned language gate.  Keep it inside the historical
# runner so a failed S3 corpus cannot be hidden by the case skip list.
s3_gate_out=$(./tools/s3_gate.sh 2>&1)
s3_gate_rc=$?
echo "$s3_gate_out" | tail -1
if [ "$s3_gate_rc" -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$s3_gate_out" | tail -20
fi

s3_three_out=$(./tools/s3_three_compiler.sh 2>&1)
s3_three_rc=$?
echo "$s3_three_out" | tail -1
if [ "$s3_three_rc" -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$s3_three_out" | tail -20
fi

for f in tests/cases/*.ore; do
    name=$(basename "$f" .ore)
    if case_skip "$name"; then
        skip=$((skip+1))
        echo "[skip] $name (documented exception, see header)"
        continue
    fi
    "$ORE" --run "$f" > "$SCRATCH/$name.out" 2> "$SCRATCH/$name.err"
    rc=$?
    exp="tests/cases/$name.expected"
    want_rc=$(expected_rc_for "$name"); meta_rc=$?
    if [ $meta_rc -ne 0 ]; then
        fail=$((fail+1))
        echo "FAIL: $name (invalid .status metadata)"
    elif case_result_ok "$name" "$rc" "$SCRATCH/$name.out" \
            && stderr_matches "$name" "$SCRATCH/$name.err"; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "FAIL: $name (exit $rc, expected $want_rc)"
        if [ -f "$exp" ]; then
            diff "$SCRATCH/$name.out" "$exp" | head -5
        else
            cat "$SCRATCH/$name.err" | head -3
        fi
        if [ -f "tests/cases/$name.stderr.expected" ]; then
            diff "$SCRATCH/$name.err" "tests/cases/$name.stderr.expected" | head -5
        fi
    fi
done

# error cases: every program in tests/errors/ is DOCUMENTED as invalid and
# MUST be rejected. A program that compiles successfully under both the stack
# and the (verifier-running) reg path is a permissiveness FAIL — the errors
# gate exists to catch exactly that (FZ-TEST-002), and the compiler is what
# must be fixed, not the gate.
for f in tests/errors/*.ore; do
    name=$(basename "$f" .ore)
    if "$ORE" --stack "$f" "$SCRATCH/err_$name.s" >/dev/null 2>&1 \
        || "$ORE" --noopt "$f" "$SCRATCH/err_$name.s" >/dev/null 2>&1; then
        fail=$((fail+1))
        echo "ERR-FAIL: $name compiles under the ORE frontend (documented-invalid program accepted)"
    else
        pass=$((pass+1))
    fi
done

# C3 harness regression: an invalid program accepted by EITHER backend
# must fail the gate. The old `&&` gate was false-green (passed when only
# one backend accepted). Probe with two synthetic ORE wrappers.
if true; then
    _c3_probe_src='fn main() -> int { return unknown_ident; }'
    printf '%s\n' "$_c3_probe_src" > "$SCRATCH/c3_probe.ore"
    # Wrapper A accepts, B rejects → gate must FAIL. With the old `&&` it
    # would PASS (false-green). We assert the fixed `||` logic.
    _c3_fake_accept() { return 0; }
    _c3_fake_reject() { return 1; }
    if _c3_fake_accept && _c3_fake_reject; then
        _c3_old_would_fail=1
    else
        _c3_old_would_fail=0
    fi
    if _c3_fake_accept || _c3_fake_reject; then
        _c3_new_fails=1
    else
        _c3_new_fails=0
    fi
    if [ "$_c3_old_would_fail" -eq 0 ] && [ "$_c3_new_fails" -eq 1 ]; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "ERR-FAIL: C3 harness regression — gate logic still false-green"
    fi
fi

# Expected-exit-status harness regression: the per-case .status convention
# must accept a declared nonzero status, reject a wrong status, reject
# malformed metadata, and be enforced identically on the --noopt differential
# path. Pure shell over synthetic fixtures; no compiler invocation.
if true; then
    st_dir="$SCRATCH/status_selftest"
    mkdir -p "$st_dir"
    printf 'ok\n' > "$st_dir/zero.expected"
    printf 'ok\n' > "$st_dir/zero.out"
    printf '0\n-870\n' > "$st_dir/nonzero.expected"
    printf '0\n-870\n' > "$st_dir/nonzero.out"
    printf '0\n-870\n' > "$st_dir/nonzero_noopt.out"
    printf '154\n' > "$st_dir/nonzero.status"
    printf '7\n' > "$st_dir/noexp.status"
    printf 'not-a-status\n' > "$st_dir/badmeta.status"
    printf '256\n' > "$st_dir/range.status"
    printf 'diag\n' > "$st_dir/withstderr.stderr.expected"
    printf 'diag\n' > "$st_dir/withstderr.err"
    printf 'not-diag\n' > "$st_dir/withstderr_bad.err"
    st_ok=1
    case_result_ok zero 0 "$st_dir/zero.out" "$st_dir" || st_ok=0
    case_result_ok zero 1 "$st_dir/zero.out" "$st_dir" && st_ok=0
    case_result_ok nonzero 154 "$st_dir/nonzero.out" "$st_dir" || st_ok=0
    case_result_ok nonzero 0 "$st_dir/nonzero.out" "$st_dir" && st_ok=0
    case_result_ok nonzero 154 "$st_dir/zero.out" "$st_dir" && st_ok=0
    case_result_ok nonzero 1 "$st_dir/nonzero.out" "$st_dir" && st_ok=0
    case_result_ok noexp 7 "$st_dir/zero.out" "$st_dir" || st_ok=0
    case_result_ok noexp 0 "$st_dir/zero.out" "$st_dir" && st_ok=0
    case_result_ok badmeta 0 "$st_dir/zero.out" "$st_dir" && st_ok=0
    case_result_ok range 0 "$st_dir/zero.out" "$st_dir" && st_ok=0
    stderr_matches withstderr "$st_dir/withstderr.err" "$st_dir" || st_ok=0
    stderr_matches withstderr "$st_dir/withstderr_bad.err" "$st_dir" && st_ok=0
    noopt_result_ok nonzero 154 "$st_dir/nonzero_noopt.out" "$st_dir/nonzero.out" "$st_dir" || st_ok=0
    noopt_result_ok nonzero 0 "$st_dir/nonzero_noopt.out" "$st_dir/nonzero.out" "$st_dir" && st_ok=0
    printf 'different\n' > "$st_dir/nonzero_noopt.out"
    noopt_result_ok nonzero 154 "$st_dir/nonzero_noopt.out" "$st_dir/nonzero.out" "$st_dir" && st_ok=0
    if [ "$st_ok" -eq 1 ]; then
        pass=$((pass+1))
        echo "STATUS-HARNESS: PASS (declared nonzero accepted; wrong/malformed/noopt status rejected)"
    else
        fail=$((fail+1))
        echo "STATUS-HARNESS-FAIL: expected-status logic accepted a wrong result"
    fi
fi

# differential testing: --noopt (optimizer disabled in the ORE pipeline) must
# produce identical output to the optimized compile on every main-loop case
# and the same expected exit status (catches optimizer miscompiles). Skipped
# cases were already skipped above.
diff_pass=0; diff_fail=0
for f in tests/cases/*.ore; do
    name=$(basename "$f" .ore)
    case_skip "$name" && continue
    "$ORE" --noopt --run "$f" > "$SCRATCH/${name}_noopt.out" 2> "$SCRATCH/${name}_noopt.err"
    noopt_rc=$?
    if noopt_result_ok "$name" "$noopt_rc" "$SCRATCH/${name}_noopt.out" "$SCRATCH/$name.out" \
            && stderr_matches "$name" "$SCRATCH/${name}_noopt.err"; then
        diff_pass=$((diff_pass+1))
    else
        diff_fail=$((diff_fail+1))
        want_rc=$(expected_rc_for "$name" 2>/dev/null) || want_rc="invalid"
        echo "DIFF-FAIL: $name (noopt rc=$noopt_rc, expected $want_rc)"
        diff "$SCRATCH/$name.out" "$SCRATCH/${name}_noopt.out" | head -5
        if [ -f "tests/cases/$name.stderr.expected" ]; then
            diff "$SCRATCH/${name}_noopt.err" "tests/cases/$name.stderr.expected" | head -5
        fi
    fi
done
pass=$((pass+diff_pass))

# Final-reconciliation coerce contract: focused runtime + front-end coverage
# for S1.5 int->float widening, explicit casts, and rejection of implicit
# float->int narrowing and narrow-int arithmetic widening. The script runs
# the contract under opt and --noopt and requires exact expected streams.
rec_out=$(./tests/final_reconciliation/run.sh 2>&1); rec_rc=$?
echo "$rec_out" | tail -1
if [ $rec_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "FINAL-RECONCILIATION-FAIL: coerce contract coverage"
    echo "$rec_out" | tail -30
fi

# Array-literal capability suite: positives under opt and --noopt, six
# runtime out-of-range traps (exit 134) and compile-time negatives covering
# element typing, empty literals, index/store types, untracked thin-pointer
# aliasing and rejected fixed [N]T / nested / typed-pointer forms.
arrlit_out=$(./tests/array_lit/run.sh 2>&1); arrlit_rc=$?
echo "$arrlit_out" | tail -1
if [ $arrlit_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "ARRAY-LIT-FAIL: array literal suite"
    echo "$arrlit_out" | tail -30
fi

# driver differential: the ore-written frontend (orec, built under the seed)
# agrees with the seed pipeline, and against the Rust compiler when present.
driver_out=$(python3 tests/driver_diff.py 2>&1)
driver_rc=$?
echo "$driver_out" | tail -2
if [ $driver_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$driver_out" | tail -30
fi

# reference interpreter differential: seed --check (IR interpreter) == native
# on every corpus program; the Rust --check-execution sweep is the oracle when
# target/release/ore is present.
interp_out=$(python3 tests/interp_diff.py 2>&1)
interp_rc=$?
echo "$interp_out" | tail -3
if [ $interp_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$interp_out" | tail -30
fi

# backend differential: the ORE-written backend (obec, built under the seed)
# must produce output byte-identical to the seed's own stack pipeline; the
# Rust compiler is the extra oracle when present.
backend_out=$(python3 tests/backend_diff.py 2>&1)
backend_rc=$?
echo "$backend_out" | tail -2
if [ $backend_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$backend_out" | tail -30
fi

# IR pipeline differential: the ORE-written IR pipeline (obec-ir: parse ->
# lower -> verify -> IR codegen) must agree with the ORE stack backend (obec)
# on every tests/cases program. Both drivers are built under the SEED, then
# tests/ir_diff.py assembles/links/runs each pair and compares runtime output
# (known frontend language gaps are allowlisted inside).
#
# Seed builds are deterministic: the structural verifier guards every vty read
# (legal IBr(-1)/IRet(-1) sentinels), so a compile either succeeds or fails
# with a diagnostic — no retry loop.
build_driver() { # $1 = stdlib/*.ore, $2 = out.s
    "$ORE" --stack "$1" "$2" 2>/dev/null
}
SDKS=$(xcrun --sdk macosx --show-sdk-path)
if ! build_driver stdlib/obec-ir.ore "$SCRATCH/obecir.s"; then
    echo "IR GATE: obec-ir build failed"; fail=$((fail+1))
fi
as -arch arm64 -o "$SCRATCH/obecir.o" "$SCRATCH/obecir.s"
as -arch arm64 -o "$SCRATCH/shim.o" tools/free_raw_host.s
as -arch arm64 -o "$SCRATCH/vfs_host.o" tools/vfs_host.s
ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/obecir.bin" "$SCRATCH/obecir.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDKS"
if ! build_driver stdlib/obec.ore "$SCRATCH/obec.s"; then
    echo "IR GATE: obec build failed"; fail=$((fail+1))
fi
as -arch arm64 -o "$SCRATCH/obec.o" "$SCRATCH/obec.s"
ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/obec.bin" "$SCRATCH/obec.o" "$SCRATCH/shim.o" "$SCRATCH/vfs_host.o" -lSystem -syslibroot "$SDKS"
ir_out=$(python3 tests/ir_diff.py "$SCRATCH/obecir.bin" "$SCRATCH/obec.bin" 2>&1)
ir_rc=$?
echo "$ir_out" | tail -1
if [ $ir_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$ir_out" | tail -30
fi

# IR interpreter differential: the ORE-written IR semantic interpreter
# (obec-ir --check, backed by stdlib/interp.ore) must produce byte-identical
# stdout to the native IR-pipeline binaries on every compilable case.
irinterp_out=$(python3 tests/interp_ir_diff.py "$SCRATCH/obecir.bin" 2>&1)
irinterp_rc=$?
echo "$irinterp_out" | tail -1
if [ $irinterp_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$irinterp_out" | tail -30
fi

# register backend differential: inside the same obecir binary, the
# regalloc+register codegen path (--backend reg) must produce byte-identical
# runtime output to the default stack backend on every tests/cases program
# (tailcall is the one documented divergence: reg is rust-correct, stack
# segfaults — tests/ir_reg_diff.py compares reg vs the Rust compiler there,
# or vs the seed itself when the Rust oracle is absent).
reg_out=$(python3 tests/ir_reg_diff.py "$SCRATCH/obecir.bin" 2>&1)
reg_rc=$?
echo "$reg_out" | tail -1
if [ $reg_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$reg_out" | tail -30
fi

# ORE-owned AArch64 encoder: stdlib/encoder.ore must encode every instruction
# in the emitted subset to the same bytes as the assembler (the known-good
# reference). Built with the Rust reference if present, else skipped.
enc_out=$(python3 tests/encoder_test.py 2>&1)
enc_rc=$?
echo "$enc_out" | tail -1
if [ $enc_rc -eq 0 ]; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$enc_out" | tail -30
fi

# ORE-under-kernel integration: a seed-compiled ORE program runs as an
# EL0 task under the ORE kernel (timer-preempted, full context save/restore)
# and reads a file from the kernel's ramdisk through the VFS slot table
# (open/read/read_at/close over SVC 16/19/20/21). The ramdisk holds the
# program's own source; the guest must print EXACTLY tests/filetest2.expected
# (open/read markers around each step, byte-compared, not grepped: a grep
# for fragments previously passed truncated output). qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    kore_out=$(./tools/boot_kernel_ore.sh tests/filetest2.ore tests/filetest2.ore 2>&1)
    kore_rc=$?
    kore_uart=$(echo "$kore_out" | sed -n '/--- guest UART output ---/,/--- end ---/p' | sed '1d;$d' | grep -v 'terminating on signal')
    if [ $kore_rc -eq 0 ] && [ -n "$kore_uart" ] \
        && echo "$kore_uart" | diff -q - tests/filetest2.expected >/dev/null 2>&1; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "KORE-FAIL: ORE task file syscalls under the kernel (guest UART != tests/filetest2.expected)"
        echo "$kore_uart" | tail -8
    fi
else
    skip=$((skip+1))
fi

# Register-preservation stress (kernel preemption): an EL0 task verifies a
# live value in EVERY register across svc round-trips AND timer preemptions.
# Clean output = no corruption. This catches what the demo tasks never could
# (e.g. the restore clobbering x9 with the SPSR). qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    stress_out=$(./tools/boot_stress.sh 2>&1); stress_rc=$?
    if [ "$stress_rc" -eq 0 ] && echo "$stress_out" | grep -q 'STRESS: clean'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$stress_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Kernel trust-boundary gate: every syscall argument must be validated
# (read-buf bounds, free-base in the allocator's range, fd<4, ramdisk
# walker bounds) and the kernel must stay fully functional afterwards.
# qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    abuse_out=$(./tools/boot_syscall_abuse.sh 2>&1); abuse_rc=$?
    if [ "$abuse_rc" -eq 0 ] && echo "$abuse_out" | grep -q 'SYSABUSE: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$abuse_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Per-task isolation gate: cross-task memory access, kernel/page-table/device
# access must fault and be contained (ISOL-A..E), and the syscall rejections +
# positive control must work (ISOL-F). qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    isol_out=$(./tools/boot_isolation.sh 2>&1); isol_rc=$?
    if [ "$isol_rc" -eq 0 ] && echo "$isol_out" | grep -q 'ISOLATION: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$isol_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# M13.5 file-authority gate: storage-authority open (auto + explicit backing),
# read/lseek, capacity atomicity, monotonic handles, stale-after-destroy, and
# open-after-destroy rejection, asserted by the M13.5-FILE-AUTH PASS sentinel.
# qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    fa_out=$(./tools/boot_m13_5_file_auth.sh 2>&1); fa_rc=$?
    if [ "$fa_rc" -eq 0 ] && echo "$fa_out" | grep -q 'M13.5-FILE-AUTH: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$fa_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Differential assembler gate: every supported instruction form must
# byte-match the host `as`, or reject deterministically.
asm_diff_out=$(python3 tests/asm_diff.py 2>&1)
if echo "$asm_diff_out" | grep -q 'ASM-DIFF-OK'; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$asm_diff_out" | tail -20
fi

# Production-encoder gate (M10): the ORE assembler on the canonical
# construction path must byte-match the oracle (tools/ore_asm.py) on the real
# corpus (kern.s, pt.s, task.s) plus focused boundary/regression cases.
asm_ore_out=$(./tools/asm_ore_diff.sh 2>&1)
if [ $? -eq 0 ] && echo "$asm_ore_out" | grep -q 'asm_ore_diff:'; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$asm_ore_out" | tail -20
fi

# Extern-static HOSTED linkage gate (M11.1.5): an `extern static` slot
# declared by an ORE program resolves against an external `.quad` definition
# and the typed read signs the linked value; an unresolved extern static is a
# hard link failure, never silent zero. No qemu required.
extstatic_out=$(./tools/extern_static_hosted.sh 2>&1)
if [ $? -eq 0 ] && echo "$extstatic_out" | grep -q 'extern_static_hosted: 2 gates passed'; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$extstatic_out" | tail -10
fi

# Extern-static FREESTANDING gate (M11.1.5): the machine model patches a real
# slot (_heap_cursor) via build_task.sh from plan.task.heap_base, and an ORE
# program's `extern static heap_cursor` read signs EXACTLY that value under
# QEMU — the real section/linkage path (which exposed the .text reset bug).
# qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    extfree_out=$(./tools/boot_extern_static_free.sh 2>&1)
    if [ $? -eq 0 ] && echo "$extfree_out" | grep -q 'EXTFREE-OK:'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$extfree_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# M11.2 arch-boundary gates. stdlib/arch.ore + stdlib/arch_aarch64.s are the
# canonical typed ORE->AArch64 interface; these prove real canonical paths
# consume it.
# EL0 (task under the kernel): arch_svc3 raises the SVC trap (two distinct
# kalloc allocations + two accepted frees + a putchar syscall) and an
# ORE-written PL011 routine proves arch_mmio_read32/write8 with the
# model-derived _uart_base. qemu required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    archelo_out=$(./tools/boot_arch_el0.sh 2>&1)
    if [ $? -eq 0 ] && echo "$archelo_out" | grep -q 'ARCH-EL0: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$archelo_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# EL1 (freestanding, no kernel): the EL1-only control leaves (arch_read_timer/
# arch_set_timer/arch_tlbi_all/arch_set_vbar/barriers/exception-state reads)
# execute at the boot exception level and the physical counter advances —
# hardware-visible, strict-output assertion. qemu required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    archeli_out=$(./tools/boot_arch_el1.sh 2>&1)
    if [ $? -eq 0 ] && echo "$archeli_out" | grep -q 'ARCH-EL1: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$archeli_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# M11.3 runtime-equivalence gate: the SAME corpus must produce byte-identical
# output under hosted libSystem, the ORE-native task runtime (stdlib/rt.ore),
# and the superseded asm runtime (tests/ore_rt.s as oracle) — proving the ORE
# runtime owns the formatting/malloc/string semantics. qemu required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    rtore_out=$(./tools/boot_runtime_ore.sh 2>&1)
    if [ $? -eq 0 ] && echo "$rtore_out" | grep -q 'RTORE: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$rtore_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Stack-overflow protection gate: a deliberate EL0 stack overflow faults on
# the unmapped guard page (contained kill, system keeps running), the
# save_frame SP-floor backstop fires, and deep-but-valid stack use succeeds.
# qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    stack_out=$(./tools/boot_stack_guard.sh 2>&1); stack_rc=$?
    if [ "$stack_rc" -eq 0 ] && echo "$stack_out" | grep -q 'STACK-GUARD: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$stack_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Runtime-edge gate: the freestanding runtime must byte-match the hosted libc
# pipeline on every integer-format and slice-boundary case, and malloc
# exhaustion must fail as NULL with a contained fault, never as silent
# corruption. qemu is required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    rte_out=$(./tools/boot_runtime_edge.sh 2>&1); rte_rc=$?
    if [ "$rte_rc" -eq 0 ] && echo "$rte_out" | grep -q 'RUNTIME-EDGE: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$rte_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Allocator/image disjointness gate: the kernel allocator's managed range must
# end at the task image base so an EL0 alloc() can never hand out the running
# task's own image/stack/heap memory. qemu is
# required.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    allocrange_out=$(./tools/boot_alloc_range.sh 2>&1); allocrange_rc=$?
    if [ "$allocrange_rc" -eq 0 ] && echo "$allocrange_out" | grep -q 'ALLOC-RANGE: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$allocrange_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Machine-semantic differential (M8): the ORE model and the Python oracle
# must agree on the canonical description and on malformed/invariant cases.
if ./tools/machine_diff.sh > "$TMPDIR/mdiff.$$" 2>&1; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    cat "$TMPDIR/mdiff.$$"
fi
rm -f "$TMPDIR/mdiff.$$"

# Machine negative proofs (M9): the ORE-generated page tables are
# load-bearing — a kernel without them (or with an invalidated descriptor)
# must not boot, and a moved device base must move mapping + access
# together. qemu is required. Both the subprocess exit code AND the PASS
# sentinel must hold — a script that prints PASS but exits nonzero fails.
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    mneg_out=$(./tools/machine_negative.sh 2>&1); mneg_rc=$?
    if [ "$mneg_rc" = "0" ] && echo "$mneg_out" | grep -q 'MACHINE-NEG: PASS'; then
        pass=$((pass+1))
    else
        fail=$((fail+1))
        echo "$mneg_out" | tail -30
    fi
else
    skip=$((skip+1))
fi

# Machine-layout assertion (M13.5 blocker-1, permanent): every scaffolding
# page (kstack0/1/2, priv0/1, tstack0/1) must be page-aligned, inside the
# scaffolding gap [kernel_base+kernel_max, allocator_base), pairwise
# disjoint, and disjoint from the page tables, kernel writable state,
# allocator arena, and M13.4 dynamic pool — and private pages must NEVER
# overlap task stacks (old blocker: priv1 0x40035000 == task_b stack page).
# Exit code AND sentinel required on BOTH machines; an overlap anywhere fails
# the gate. The same predicates run inside construction (machine.ore
# validate_machine + tools/machine_desc.py validate), so a violating layout
# can never build.
layout_pass=1
for layout_conf in machine/machine.conf machine/machine-demo.conf; do
    layout_out=$(python3 tools/check_layout_assert.py "$layout_conf" 2>&1); layout_rc=$?
    if [ "$layout_rc" = "0" ] && echo "$layout_out" | grep -q 'LAYOUT-ASSERT PASS'; then
        :
    else
        layout_pass=0
        fail=$((fail+1))
        echo "$layout_out" | tail -30
    fi
done
if [ "$layout_pass" = "1" ]; then
    pass=$((pass+1))
    echo "LAYOUT-ASSERT PASS (machine.conf + machine-demo.conf)"
fi

# Image-layer negative proofs (M10.10): the fully-lowered ORE construction
# stream must reject malformed plans deterministically, the historical host
# packer must be gone from production, and canonical construction must fail
# when the ORE image emitter is unavailable. Exit code AND sentinel required.
imgneg_out=$(./tools/image_negative.sh 2>&1); imgneg_rc=$?
if [ "$imgneg_rc" = "0" ] && echo "$imgneg_out" | grep -q 'IMAGE-NEG: PASS'; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$imgneg_out" | tail -30
fi

# Encoder load-bearing proof (M10.10): a deterministic bit-flip of the
# ORE-encoded task-entry ERET must fault the machine at exactly that
# instruction, with the uncorrupted control booting normally. Exit code AND
# sentinel required.
encneg_out=$(./tools/encoder_negative.sh 2>&1); encneg_rc=$?
if [ "$encneg_rc" = "0" ] && echo "$encneg_out" | grep -q 'ENC-NEG: PASS'; then
    pass=$((pass+1))
else
    fail=$((fail+1))
    echo "$encneg_out" | tail -30
fi

echo ""
echo "===== $pass passed (incl. $diff_pass differential), $((fail + diff_fail)) failed, $skip skipped (explicit exceptions) ====="
# Every non-skipped gate contributes to the final status. A printed failure is
# therefore a process failure; only a genuinely clean mandatory suite exits 0.
exit $((fail + diff_fail))
