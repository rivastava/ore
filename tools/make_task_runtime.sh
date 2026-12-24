#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# make_task_runtime.sh — build (or reuse) the ORE-native TASK runtime assembly,
# and print its path on stdout.
#
# The single materializer for the M11.3 task runtime. Output = one .s file
# containing:
#   1. stdlib/rt.ore compiled by the seed to assembly (the ORE-owned runtime:
#      malloc policy, printf/itoa/puthex, write/string helpers, noreturn exit,
#      file-syscall client wrappers). Its collision symbols — the backend's
#      always-emitted `_start`/_main/_ore_*/Lfmt_*/Lstr_*/Rf*/Lr* scaffolding,
#      which would collide with every task program's own .s (duplicate-symbol
#      hard error) — are renamed to a `_rt_*`/`Rt*` namespace so each image
#      carries exactly one copy of the scaffolding.
#   2. stdlib/arch_aarch64.s (the M11.2 irreducible leaves).
#   3. the machine-generated task binding fragment (plan -> extern-static slots
#      _uart_base/_heap_cursor/_heap_end), from the ORE machine driver.
#
# The runtime keeps ONLY the public symbols the task callers need:
# _putchar _exit _strlen _strcmp _malloc _free _write _printf _open _read
# _lseek _close. Assembly below them is limited to the arch leaves and the
# allocator ABI bridge.
set -u
cd "$(dirname "$0")/.." || exit 1

CONF="${1:-machine/machine-demo.conf}"
mkdir -p build
OUT=build/task_rt.s
RT_SRC=stdlib/rt.ore

# cache key: live behavior inputs via tools/ore_cache_key.sh (the whole
# stdlib closure — covering rt.ore, arch.ore, and the machine-driver closure
# behind taskbindings — plus the arch leaf, the conf, machine/authority.seed
# (the driver reads it at runtime and embeds the bindings), this script,
# ore.sh, the seed, and ambient toolchain versions). A key mismatch forces a
# rebuild; nothing ever reuses a runtime against different inputs.
# task_runtime_free.s was the legacy _free->free_raw bridge; S3 uses the single
# internal API free_raw(p:int) directly, so the bridge is not part of the task
# image (exactly one _free_raw from rt.ore, no public _free).
SDKV=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null) || exit 1
ASV=$(as -v </dev/null 2>&1 | head -1) || exit 1
LDV=$(ld -v 2>&1 | head -1) || exit 1
if [ -z "$SDKV" ] || [ -z "$ASV" ] || [ -z "$LDV" ]; then
    echo "make_task_runtime: toolchain version query failed" >&2; exit 1
fi
KEYEXTRA="sdk=$SDKV as=$ASV ld=$LDV"
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_task_runtime.sh stdlib/arch_aarch64.s "$CONF" machine/authority.seed) || exit 1
if [ -f "$OUT" ] && ./tools/ore_cache_key.sh --check build/task_rt.key "$OUT" "$KEY"; then
    echo "$OUT"
    exit 0
fi

SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/ore-taskrt.XXXXXX") || exit 1
trap 'rm -rf "$SCRATCH"' EXIT

# 1. compile the ORE runtime
# The runtime exports symbols consumed by task images even when the runtime's
# own stub `main` does not call them. Keep all declared runtime functions in
# the object; whole-program dead-code elimination would otherwise discard the
# public syscall/formatting ABI before the image composer links it.
if ! ./tools/ore.sh --noopt "$RT_SRC" "$SCRATCH/rt.s" 2> "$SCRATCH/rt.err"; then
    echo "make_task_runtime: rt.ore compile failed" >&2
    cat "$SCRATCH/rt.err" >&2
    exit 1
fi

# 2. rename the backend-scaffolding symbols into the rt namespace. Order
#    matters: the more specific names first (an `_ore_arg` replace must not
#    fire before `_ore_argc`/`_ore_argv` are renamed), and label prefixes
#    (`Rf`, `Lr`, `Lslice_`...) are unique to generated scaffolding.
sed \
    -e 's/_ore_argc_data/_rt_argc_data/g' \
    -e 's/_ore_argv_data/_rt_argv_data/g' \
    -e 's/_ore_argc/_rt_argc/g' \
    -e 's/_ore_argv/_rt_argv/g' \
    -e 's/_ore_arg/_rt_arg/g' \
    -e 's/_vfs_read_file_raw/_rt_vfs_read_file_raw/g' \
    -e 's/_ore_slice/_rt_slice/g' \
    -e 's/_ore_cat/_rt_cat/g' \
    -e 's/_ore_itoa/_rt_itoa/g' \
    -e 's/_malloc_or_die/_rt_malloc_or_die/g' \
    -e 's/_bounds_trap/_rt_bounds_trap/g' \
    -e 's/Lbounds_err/RtLbounds_err/g' \
    -e 's/Lmod_/RtLmod_/g' \
    -e 's/_start/_rt_start/g' \
    -e 's/_main/_rt_main/g' \
    -e 's/Lslice_/RtLslice_/g' \
    -e 's/Lcat_/RtLcat_/g' \
    -e 's/Litoa_/RtLitoa_/g' \
    -e 's/Larg_/RtLarg_/g' \
    -e 's/Lvr_/RtLvr_/g' \
    -e 's/Lfmt_/RtLfmt_/g' \
    -e 's/Lstr_/RtLstr_/g' \
    -e 's/Rf\([0-9]\)/RtRf\1/g' \
    -e 's/Lr\([0-9]\)/RtLr\1/g' \
    "$SCRATCH/rt.s" > "$SCRATCH/rt.ren.s"

# self-check: no bare generated-scaffolding token may survive (it would
# collide with the task program's own .s). The renamed forms carry an R
# prefix, so test that each label token is NOT preceded by a letter.
if grep -qE '(^|[^A-Za-z])L(slice|cat|itoa|arg|fmt|str|mod|vr|bounds)_|_ore_\b|(^|[^A-Za-z_])_vfs_read_file_raw\b|(^|[^A-Za-z_])_malloc_or_die|(^|[^A-Za-z_])_bounds_trap' "$SCRATCH/rt.ren.s"; then
    echo "make_task_runtime: rename leaked a scaffolding symbol" >&2
    grep -nE '(^|[^A-Za-z])L(slice|cat|itoa|arg|fmt|str|mod|vr|bounds)_|_ore_|(^|[^A-Za-z_])_vfs_read_file_raw|([^A-Za-z_])_malloc_or_die|([^A-Za-z_])_bounds_trap' "$SCRATCH/rt.ren.s" >&2
    exit 1
fi

# self-check: the public ABI symbols must all still be present.
for sym in _putchar _exit _strlen _strcmp _malloc _write_bytes _printf _vfs_open_raw _vfs_read_raw _vfs_seek_raw _vfs_close_raw _heap_realloc _heap_memalign _heap_usable_size _heap_nfail _heap_live_bytes _heap_peak_bytes _heap_base_of _heap_end_of _heap_cursor_of _alloc_base_of _clock_raw_ticks _clock_base_num _clock_base_den; do
    grep -q "$sym:\|_$sym" "$SCRATCH/rt.ren.s" || { echo "make_task_runtime: missing public symbol $sym" >&2; exit 1; }
done

# 3. the model-generated binding fragment (plan -> slots).
DRIVER=$(./tools/make_machine_driver.sh) || exit 1
"$DRIVER" "$CONF" taskbindings > "$SCRATCH/bindings.s" 2> "$SCRATCH/bindings.err" || {
    echo "make_task_runtime: taskbindings emission failed" >&2
    cat "$SCRATCH/bindings.err" >&2
    exit 1
}

# 4. compose: [rt text][arch leaves][ore_data_zone: marker][rt data][bindings].
# W^X task-image separation (I1): the backend emits every writable byte
# below the `ore_data_zone:` marker on page-aligned trailing pages.
# The hand-written arch leaves are text and must remain in the executable
# prefix, so rt.ren.s is split at the marker and recomposed around them.
MARK='ore_data_zone:'
CNT=$(grep -c -F -x "$MARK" "$SCRATCH/rt.ren.s")
if [ "$CNT" != "1" ]; then
    echo "make_task_runtime: expected exactly one `ore_data_zone:` marker, found ${CNT:-0}" >&2
    exit 1
fi
MRL=$(grep -n -F -x "$MARK" "$SCRATCH/rt.ren.s" | head -1 | cut -d: -f1)
head -n $((MRL-1)) "$SCRATCH/rt.ren.s" > "$SCRATCH/rt.txt"
tail -n +"$((MRL+1))" "$SCRATCH/rt.ren.s" > "$SCRATCH/rt.dat"
# M13.5 code/data classification: the backend sometimes emits stray ".text"
# directives after the zone (e.g. between the mutable header and the const
# pool, and again between const and the binding fragment). Those directives
# would place const/data bytes back into the executable section while still
# lying AFTER the W^X boundary (so the bytes land in writable XN pages but
# the assembler thinks they're code). Strip bare ".text" lines from the
# data bucket so no instruction-looking section switch survives past the
# marker; const stays as __TEXT,__const data (XN, not exec) which is safe,
# and no bare .text hides a future W^X violation.
grep -v -E '^[[:space:]]*\.text[[:space:]]*$' "$SCRATCH/rt.dat" > "$SCRATCH/rt.dat.clean" || true
mv "$SCRATCH/rt.dat.clean" "$SCRATCH/rt.dat"
# Compose in scratch, then install atomically: a kill mid-compose must never
# leave a partial build/task_rt.s behind a valid key.
cat "$SCRATCH/rt.txt" stdlib/arch_aarch64.s > "$SCRATCH/task_rt.s"
echo "$MARK" >> "$SCRATCH/task_rt.s"
cat "$SCRATCH/rt.dat" "$SCRATCH/bindings.s" >> "$SCRATCH/task_rt.s"
# The allocator bridge is supplied by the architecture leaf bundle rather
# than rt.ore's public ORE function list; verify it after composition.
grep -q '^_free_raw:' "$SCRATCH/task_rt.s" || { echo "make_task_runtime: missing allocator API _free_raw" >&2; exit 1; }
mv "$SCRATCH/task_rt.s" "$OUT" || exit 1
# Post-build key: the ore.sh compile and driver run above may have rebuilt
# the seed or driver, so the stored key must describe the actual
# (post-build) inputs. Recompute live and record against the installed file.
KEY=$(ORE_CACHE_EXTRA="$KEYEXTRA" ./tools/ore_cache_key.sh tools/make_task_runtime.sh stdlib/arch_aarch64.s "$CONF" machine/authority.seed) || exit 1
./tools/ore_cache_key.sh --record build/task_rt.key "$OUT" "$KEY" || exit 1
echo "$OUT"
