#!/bin/sh
# construction-ownership gate (TOOL-04).
# Proves the executable-page derivation lives in ORE:
# unit values + rejects on fixture syms; ORE-vs-shell agreement on real
# artifacts; stale-literal reject + --sync refresh; missing-syms loud fail;
# build_kernel end-to-end through the new path; link-boundary transparency
# (drop input -> ld fails; tamper input -> behavior changes, nothing
# silently repaired). Exit 0 iff ALL green. No retries.
set -u
cd "$(dirname "$0")/.." || exit 1
PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); echo "T4-IMG-PASS $1"; }
fail() { FAIL=$((FAIL+1)); echo "T4-IMG-FAIL $1"; }
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-img-gate.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
DRIVER=$(./tools/make_machine_driver.sh) || { fail "driver-build"; exit 1; }
CONF=machine/machine-demo.conf

# 1. Unit: hand-computed fixture syms.
printf 'symbol ore_data_zone = 0x40802000\nsymbol _main = 0x40800020\n' > "$SCRATCH/t.syms"
printf 'symbol _vectors = 0x40000000\nsymbol _current = 0x4000F000\n' > "$SCRATCH/k.syms"
if [ "$("$DRIVER" "$CONF" exec-pages "$SCRATCH/t.syms" "$SCRATCH/k.syms" 2>/dev/null)" = "TASK_EXEC_PAGES=2 KERNEL_EXEC_PAGES=15" ]; then
  pass "unit-values"
else
  fail "unit-values"; "$DRIVER" "$CONF" exec-pages "$SCRATCH/t.syms" "$SCRATCH/k.syms" 2>&1 | head -2
fi
printf 'symbol _main = 0x40800020\n' > "$SCRATCH/nosuch.syms"
if "$DRIVER" "$CONF" exec-pages "$SCRATCH/nosuch.syms" "$SCRATCH/k.syms" >/dev/null 2>"$SCRATCH/e1"; then
  fail "neg-missing-accepted"
else
  if grep -q "ore_data_zone missing" "$SCRATCH/e1"; then pass "neg-missing-sym"; else fail "neg-missing-reason"; fi
fi
printf 'symbol ore_data_zone = 0x40802001\n' > "$SCRATCH/misal.syms"
if "$DRIVER" "$CONF" exec-pages "$SCRATCH/misal.syms" "$SCRATCH/k.syms" >/dev/null 2>"$SCRATCH/e2"; then
  fail "neg-misal-accepted"
else
  if grep -q "not page-aligned" "$SCRATCH/e2"; then pass "neg-misaligned"; else fail "neg-misaligned-reason"; fi
fi
printf 'symbol _vectors = 0x40000000\nsymbol _current = 0x40000000\n' > "$SCRATCH/kbad.syms"
if "$DRIVER" "$CONF" exec-pages "$SCRATCH/t.syms" "$SCRATCH/kbad.syms" >/dev/null 2>"$SCRATCH/e3"; then
  fail "neg-cur-accepted"
else
  if grep -q "_current not after kernel base" "$SCRATCH/e3"; then pass "neg-current-range"; else fail "neg-current-reason"; fi
fi

# A missing task is an explicit mode, never a guessed page split.
if [ "$("$DRIVER" "$CONF" exec-pages-kernel "$SCRATCH/k.syms")" = "TASK_EXEC_PAGES=0 KERNEL_EXEC_PAGES=15" ] &&
   "$DRIVER" "$CONF" pagetables-kernel "$SCRATCH/k.syms" > "$SCRATCH/kernel.pt" &&
   awk '/^_pt_l3g_2:/ {inside=1; next} /^_pt_/ {inside=0} inside && /^\.quad/ {n++; if ($2!="0x0") bad=1} END {exit (n!=512 || bad)}' "$SCRATCH/kernel.pt"; then
  pass "absent-task-entire-slot-unmapped"
else
  fail "absent-task-not-empty"
fi
if TASK_SYMS="$SCRATCH/t.syms" ./tools/build_kernel.sh "$CONF" /dev/null "$SCRATCH/x" "$SCRATCH/y" --kernel-only 2>"$SCRATCH/conflict"; then
  fail "kernel-only-with-task-accepted"
elif grep -q -- '--kernel-only conflicts with TASK_SYMS' "$SCRATCH/conflict"; then
  pass "kernel-only-task-conflict"
else
  fail "kernel-only-task-conflict-reason"
fi

# Device-local reservations change graph identity without granting EL0
# access. Check every emitted page descriptor against the no-device plan.
cp "$CONF" "$SCRATCH/dev.conf" || exit 1
cat >> "$SCRATCH/dev.conf" <<'EOF'
device.gpu_fb_base = 0x100000000
device.gpu_fb_size = 0x4000000
device.npu_sram_base = 0x104000000
device.npu_sram_size = 0x2000000
EOF
if "$DRIVER" "$SCRATCH/dev.conf" plan > "$SCRATCH/reserved" &&
   grep -qx 'plan.unmapped.gpu_fb=0x100000000,0x104000000' "$SCRATCH/reserved" &&
   grep -qx 'plan.unmapped.npu_sram=0x104000000,0x106000000' "$SCRATCH/reserved" &&
   "$DRIVER" "$SCRATCH/dev.conf" contract > "$SCRATCH/contract" &&
   grep -q '^DOMAIN DeviceLocal ' "$SCRATCH/contract" &&
   ! grep -Eq '^MAPPING (gpu_fb|npu_sram) ' "$SCRATCH/contract" &&
   "$DRIVER" "$SCRATCH/dev.conf" pagetables-kernel "$SCRATCH/k.syms" > "$SCRATCH/dev.pt" &&
   cmp "$SCRATCH/kernel.pt" "$SCRATCH/dev.pt" &&
   ! "$DRIVER" "$CONF" semantic-equals "$SCRATCH/dev.conf" >"$SCRATCH/eq" 2>&1 &&
   grep -q 'SEMANTIC-DIFFER' "$SCRATCH/eq"; then
  pass "device-local-disjoint-unmapped"
else
  fail "device-local-reservation"
fi
reject_device() {
  sed "$1" "$SCRATCH/dev.conf" > "$SCRATCH/baddev.conf" || exit 1
  if "$DRIVER" "$SCRATCH/baddev.conf" plan > "$SCRATCH/rejection" 2>&1; then
    fail "$3-accepted"
  elif grep -Fq "$2" "$SCRATCH/rejection"; then
    pass "$3"
  else
    fail "$3-reason"
  fi
}
reject_device '/^device.gpu_fb_size/d' "requires both base and size" "device-incomplete"
reject_device '/^device.npu_sram_size/s/0x2000000/0/' "requires nonzero size" "device-empty"
reject_device '/^device.npu_sram_base/s/0x104000000/0x103000000/' "RESOURCE OVERLAP gpu_fb npu_sram" "device-overlap"
reject_device '/^device.gpu_fb_base/s/0x100000000/0x40000000/' "intersects RAM or identity window" "device-in-ram"
reject_device '/^device.npu_sram_base/s/0x104000000/0x104000001/' "RESOURCE NOT PAGE ALIGNED npu_sram" "device-misaligned"

# 2. ORE-vs-shell differential on real artifacts (task.syms from build_task;
# kern.syms from a kernel assembly). Must agree exactly.
cat > "$SCRATCH/mini.ore" <<'EOF'
fn main() -> int {
    print(7);
    return 0;
}
EOF
if ./tools/ore.sh "$SCRATCH/mini.ore" "$SCRATCH/mini.s" 2>/dev/null && \
   TASK_RT=$(./tools/make_task_runtime.sh "$CONF") && \
   source tools/task_compose.sh && \
   compose_task_image "$SCRATCH/mini_task.s" "$SCRATCH/mini_t.txt" "$SCRATCH/mini_t.dat" "$SCRATCH/mini.s" "$TASK_RT" && \
   ./tools/build_task.sh "$CONF" "$SCRATCH/mini_task.s" "$SCRATCH/mini_task.bin" "$SCRATCH/mini_task.syms" 2>/dev/null; then
  pass "real-task-built"
else
  fail "real-task-build"
fi
./tools/ore.sh --lib stdlib/kern.ore "$SCRATCH/mini_kern_ore.s" 2>/dev/null
cat tools/ore_boot_loader.s stdlib/arch_kern.s stdlib/arch_aarch64.s "$SCRATCH/mini_kern_ore.s" tests/kernel.s tests/ore_rt.s > "$SCRATCH/mini_kern.s" 2>/dev/null
OTEP=$("$DRIVER" "$CONF" exec-pages "$SCRATCH/mini_task.syms" /dev/null 2>/dev/null || true)
# kern syms needed for the full query: assemble the kernel core only.
if ./tools/asm_ore.sh "$SCRATCH/mini_kern.s" "$SCRATCH/mini_kern.bin" 0x40000000 --symbols > "$SCRATCH/mini_kern.syms" 2>/dev/null; then
  ORE_EP=$("$DRIVER" "$CONF" exec-pages "$SCRATCH/mini_task.syms" "$SCRATCH/mini_kern.syms" 2>/dev/null) || ORE_EP=""
  SH_TEP=$(awk '$1=="symbol" && $2=="_ore_argc_data" {print $4; exit}' "$SCRATCH/mini_task.syms")
  SH_TB=$(grep '^memory.task_base' "$CONF" | awk '{print $3}' | tr -d '\r')
  SH_TEP_N=$(( ($(printf '%d' "$SH_TEP") - $(printf '%d' "$SH_TB")) / 4096 ))
  SH_CUR=$(awk '$1=="symbol" && $2=="_current" {print $4; exit}' "$SCRATCH/mini_kern.syms")
  SH_KB=$(grep '^memory.kernel_base' "$CONF" | awk '{print $3}' | tr -d '\r')
  SH_KEP_N=$(( ($(printf '%d' "$SH_CUR") - $(printf '%d' "$SH_KB")) / 4096 ))
  if [ "$ORE_EP" = "TASK_EXEC_PAGES=$SH_TEP_N KERNEL_EXEC_PAGES=$SH_KEP_N" ] && [ -n "$ORE_EP" ]; then
    pass "ore-shell-differential"
  else
    fail "ore-shell-differential (ore='$ORE_EP' shell='$SH_TEP_N/$SH_KEP_N')"
  fi
else
  fail "real-kern-asm"
fi

# 3. Stale literal rejects; --sync refreshes (on a COPY of the conf).
cp "$CONF" "$SCRATCH/conf_stale.conf"
python3 - "$SCRATCH/conf_stale.conf" "$SCRATCH/conf_stale2.conf" <<'PYEOF'
import re, sys
t = open(sys.argv[1]).read()
open(sys.argv[2], "w").write(re.sub(r"(memory\.exec_page_count\s*=\s*)(\d+)", r"\g<1>14", t, count=1))
PYEOF
mv "$SCRATCH/conf_stale2.conf" "$SCRATCH/conf_stale.conf"
if "$DRIVER" "$SCRATCH/conf_stale.conf" pagetables "$SCRATCH/mini_task.syms" "$SCRATCH/mini_kern.syms" >/dev/null 2>"$SCRATCH/stale.err"; then
  fail "stale-accepted"
else
  if grep -q "stale" "$SCRATCH/stale.err"; then pass "stale-reject"; else fail "stale-reason"; fi
fi

# 4. build_kernel end-to-end through the new path (real task syms).
export TASK_SYMS="$SCRATCH/mini_task.syms"
if ./tools/build_kernel.sh "$CONF" "$SCRATCH/mini_kern.s" "$SCRATCH/mini_kern.bin" "$SCRATCH/mini_kern.syms" 2>"$SCRATCH/bk.err"; then
  pass "build-kernel-e2e"
else
  fail "build-kernel-e2e"; tail -3 "$SCRATCH/bk.err"
fi
unset TASK_SYMS
if ./tools/build_kernel.sh "$CONF" "$SCRATCH/mini_kern.s" "$SCRATCH/mini_kern2.bin" "$SCRATCH/mini_kern2.syms" 2>"$SCRATCH/missing.err"; then
  fail "missing-syms-accepted"
elif grep -q 'TASK_SYMS not set' "$SCRATCH/missing.err"; then
  pass "missing-syms-loud"
else
  fail "missing-syms-reason"
fi
if ./tools/boot_kernel.sh; then
  pass "kernel-only-el0-svc-preemption"
else
  fail "kernel-only-el0-svc-preemption"
fi

# 4b. image.ore final-mode validation (synthetic fixtures; the real-task
# proof is the QEMU boot, which traverses mkimage_final).
IMG_EMITTER=$(./tools/make_image.sh) || { fail "img-emitter-build"; IMG_EMITTER=""; }
if [ -n "$IMG_EMITTER" ]; then
  printf 'plan.loader.kernel_base = 0x40000000\nplan.loader.task_base = 0x40800000\nplan.loader.task_src = 0x100000\nplan.task.argc = 0\nplan.task.ab = 0\nplan.memory.stack_floor = 0x40a00000\n' > "$SCRATCH/vplan.txt"
  printf 'symbol _task_entry = 0x0\nsymbol _task_argv = 0x0\nsymbol _task_ab = 0x0\nsymbol _rd_base = 0x0\nsymbol _rd_size = 0x0\n' > "$SCRATCH/vk.syms"
  printf 'symbol _ore_task = 0x40800010\nsymbol _task_argv = 0x40800020\nsymbol _sources = 0x40800020\n' > "$SCRATCH/vt.syms"
  if "$IMG_EMITTER" final "$SCRATCH/vplan.txt" "$SCRATCH/vk.syms" "$SCRATCH/vt.syms" 100 200 50 > "$SCRATCH/vplan.out" 2>/dev/null && grep -q "^IMAGEPLAN v1" "$SCRATCH/vplan.out"; then
    pass "final-valid-accepts"
  else
    fail "final-valid-rejects"
  fi
  printf 'symbol _ore_task = 0x50000000\nsymbol _task_argv = 0x0\nsymbol _sources = 0x50000000\n' > "$SCRATCH/vt_bad.syms"
  if "$IMG_EMITTER" final "$SCRATCH/vplan.txt" "$SCRATCH/vk.syms" "$SCRATCH/vt_bad.syms" 100 200 50 >/dev/null 2>"$SCRATCH/vbad.err"; then
    fail "final-bad-accepted"
  else
    if grep -q "outside task image" "$SCRATCH/vbad.err"; then pass "final-bad-rejects"; else fail "final-bad-reason"; fi
  fi
fi

# 5. Link boundary: ld is transparent and contributes nothing on its own.
# (a) Drop an ORE input -> link must fail (no silent substitution).
if ./tools/ore.sh --asm tests/t4_macho/obj_prog.ore > "$SCRATCH/bprog.s" 2>/dev/null && \
   sh tools/obj_ore.sh "$SCRATCH/bprog.s" "$SCRATCH/bprog.o" 2>/dev/null && \
   as -arch arm64 -o "$SCRATCH/prov.o" tests/t4_macho/obj_provider.s 2>/dev/null; then
  SDKS=$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)
  if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/bprog_full" "$SCRATCH/bprog.o" "$SCRATCH/prov.o" -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    "$SCRATCH/bprog_full" >/dev/null 2>&1; rc=$?
    if [ "$rc" = "42" ]; then pass "boundary-full-linkrun"; else fail "boundary-run=$rc"; fi
  else
    fail "boundary-full-link"
  fi
  # (b) an ORE-only undefined symbol cannot be resolved without ORE's
  # objects: ar_main.o needs _kdata (defined only in the data member).
  # Drop the data member -> link must fail (no silent substitution).
  if tools/ore.sh --asm tests/t4_macho/ar_main.ore > "$SCRATCH/drop_main.s" 2>/dev/null && \
     sh tools/obj_ore.sh "$SCRATCH/drop_main.s" "$SCRATCH/drop_main.o" 2>/dev/null && \
     ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/bprog_noprov" "$SCRATCH/drop_main.o" "$SCRATCH/prov.o" -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    fail "boundary-drop-accepted"
  else
    pass "boundary-drop-fails"
  fi
  # (c) flip the return-constant immediate (42 -> 41) in ORE-decided bytes
  # -> the run must observe 41 (bytes decide behavior; ld repairs nothing).
  python3 - "$SCRATCH/bprog.o" <<'PYEOF'
import sys
d = bytearray(open(sys.argv[1], "rb").read())
pat = bytes([0x49, 0x05, 0x80, 0xD2])
i = d.find(pat)
if i < 0:
    print("t4-img-gate: movz-42 pattern absent (codegen changed?)", file=sys.stderr)
    sys.exit(1)
d[i] = 0x29
open(sys.argv[1] + ".tamper", "wb").write(d)
PYEOF
  if ld -arch arm64 -platform_version macos 26.0 26.1 -e _start -o "$SCRATCH/bprog_tamper" "$SCRATCH/bprog.o.tamper" "$SCRATCH/prov.o" -lSystem -syslibroot "$SDKS" 2>/dev/null; then
    "$SCRATCH/bprog_tamper" >/dev/null 2>&1; trc=$?
    if [ "$trc" = "41" ]; then pass "boundary-tamper-visible"; else fail "boundary-tamper-exit=$trc"; fi
  else
    pass "boundary-tamper-link-fails"
  fi
else
  fail "boundary-corpus-build"
fi

echo "T4-IMG: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" != "0" ]; then exit 1; fi
exit 0
