# ORE ABI specification

This document describes the application binary interface that the ORE
self-hosted compiler generates and consumes, for both backends:

- **reg** — the production register-allocating backend (`stdlib/backend_reg.ore`
  + `stdlib/regalloc.ore`), used by `tools/ore.sh` and the seed.
- **stack** — the oracle/reference backend (`stdlib/backend.ore`), used by the
  differential gates.

The ABI is exercised by `tests/cases/` and the differential assembler gate
(`tests/asm_diff.py` byte-compares every emitted instruction form against the
host `as`).

## Target

AArch64 (ARM64) on macOS / Apple Silicon. ORE binaries link against libSystem
via `ld` and run natively on the host; the same output also assembles into a
raw image booted under QEMU `virt` (see the freestanding runtime section).

## Primitive representations

| type  | representation                              |
|-------|---------------------------------------------|
| int   | 64-bit signed two's complement, x-register  |
| float | **not a distinct representation** — see below |
| bool  | 64-bit value, 0 = false, nonzero = true (normalized to 1 by `cset`) |
| str   | pointer to NUL-terminated bytes (`\0` guaranteed) |
| ptr   | 64-bit heap pointer                          |
| struct | passed/returned as a heap pointer (reference semantics) |
| enum   | heap object `{tag: int, field0, field1, ...}` |
| void   | no value                                    |

Closures (Rust-reference-only; see the Closures section) would be a 16-byte
heap pair `{fn_ptr, env_ptr}`. They are not reachable from current ORE source.

**Floats are not supported.** The language has a `float` type *name* and a
`float(x)` spelling, but both are integer-backed: `float(x)` is an identity
cast (the value stays an `int` in an x-register), and floating-point
*literals* are rejected by the lexer (`LEX ERROR: float literals are not
supported`). No d-register is ever emitted by either backend. Any ABI text
about f64/d0–d15/FP registers refers to the host C ABI that ORE does **not**
generate.

All pointers are 8-byte aligned. Heap allocations come from `malloc` and are
not collected (ORE has no GC; lifetimes are explicit).

## Register usage (reg backend)

| class       | registers        | role |
|-------------|------------------|------|
| argument    | x0–x7            | first 8 arguments (params arrive in x0..x7) |
| return      | x0               | scalar returns |
| caller-saved | x9–x15          | scratch; allocatable |
| callee-saved | x19–x28         | preserved across calls; allocatable (encodings 7..16) |
| platform    | x16, x17, x29, x30 | IP0/IP1, FP, LR — never allocated to vregs |
| scratch     | x16, x17, x0, x1 | operand/address scratch in emitted code |
| frame pointer | x29           | `stp x29, x30, [sp, #-16]!` at entry |

The register allocator allocates **17 GP registers**: x9–x15 (caller-saved)
and x19–x28 (callee-saved). There is no FP register class.

**Argument limits.** The two call kinds have different register conventions:

- **ORE-to-ORE calls**: the reg backend passes up to **9 arguments in
  x0–x8**. x8 is not in the allocatable pool (x9–x15, x19–x28), so it is free
  as the 9th argument register. Calls with more than 9 arguments are rejected
  by the IR verifier (`call/params > 9 args unsupported (AAPCS64 stack args
  unimplemented)`).
- **Extern (C) calls**: AAPCS64 register arguments cover **x0–x7 only** (8
  arguments). The x8 slot is the AAPCS64 indirect-result location, and stack
  arguments are unimplemented, so a 9+ argument extern call is rejected by the
  IR verifier (`extern call/params > 8 args unsupported`) rather than emitted
  as a non-AAPCS64 call.

## Stack frame layout (reg backend)

```
       higher addresses
  +---------------------+
  | variadic print area  |  [sp, #0..16)  printf stack args
  | saved callee regs    |  [sp, #16+8*k)      k in encoding order 7..16
  | spill slots          |  [sp, #16+8*ncallee+8*s)
  | IR frame slots       |  [sp, #16+8*ncallee+8*nspills+8*s)  mutable vars
  +---------------------+  <-- sp (16-byte aligned)
```

- `frame = align16(16 + 8*(ncallee + nspills + nslots))`.
- Prologue: `stp x29, x30, [sp, #-16]!`; `mov x29, sp`; the frame size is
  materialized into `x16` and `sub sp, sp, x16`. The size is emitted through a
  register for **every** frame (there is no 12-bit-immediate cutover), so the
  same code path handles arbitrarily large frames.
- Callee-saved registers are saved/restored as **single `str`/`ldr` with
  immediate offsets** at `[sp, #16+8*k]` — never `stp`/`ldp` pairs, and never
  the register-offset `[sp, xN]` form. All spill and frame-slot accesses are
  single str/ldr immediate.
- Epilogue: restore callee-saved registers, `mov x16, <frame>; add sp, sp,
  x16`, then `ldp x29, x30, [sp], #16; ret`.

## Stack backend

The stack backend (oracle) uses an always-constant stack and a different
addressing scheme; it is kept only for differential comparison. Its
prologue/epilogue pairs (`stp x29, x30`) and its tail-call elimination are not
part of the reg backend's behavior.

## Calling conventions

- ORE-to-ORE arguments in x0–x8 in order (up to 9). Aggregate (struct/enum)
  arguments are heap pointers (a single GP register). No floating-point
  arguments exist.
- Return: scalar in x0; structs/enums by heap pointer.
- Tail calls: the **stack** backend compiles `[Call{dst=d}, Ret{val=d}]` at
  block end to frame restore + `b callee`. The **reg** backend does not
  implement tail-call elimination — every call is `bl`; tail recursion is
  bounded by the physical stack.
- Extern (C) calls follow AAPCS64 for the registers ORE uses: **x0–x7**
  arguments (8 maximum), x0 return, caller/callee-saved split as above; ORE
  never passes FP arguments. The 8-argument extern limit is enforced by the
  IR verifier.

## Strings

- String literals live in `__TEXT,__const` (`LstrN: .asciz "..."`).
- `str` is the byte pointer; `len` calls `_strlen`, `code(s,i)` is an `ldrb`,
  `==`/`!=` call `_strcmp` (content equality), and `slice` calls the `_ore_slice`
  runtime helper (heap-allocated substring). `_ore_cat` concatenates, `_ore_itoa`
  formats integers.

## Closures (Rust reference only)

Closures are supported by the Rust reference implementation but not by the
self-hosted ORE frontend, which cannot declare or call them. The reference ABI
below is retained for the Rust oracle and for future frontend work; it is not
reachable from current ORE source.

- Closure object: 16 bytes `{fn_ptr, env_ptr}`, allocated with `malloc`.
- The environment is a heap cell array of captured variables (boxed); nested
  closures share boxes.
- Call: `ldr x16, [clos]`; `ldr x17, [clos+8]`; `mov x0, x17` (the env is the
  hidden first argument); further arguments follow in x1..x7; `blr x16`.
- Closure functions are named `<owner>__clos<N>` and emitted as normal
  functions with the env as their first parameter.

## Enums

- Heap object: tag (int) at offset 0, then payload fields at offsets 8.. The
  object is sized `8 + 8*max_variant_fields`, so all variants of one enum
  share one object size. `match` compares the tag and loads the fields; a `_`
  wildcard arm is optional (non-matching tags skip the whole match).
- Enum names are pre-registered before variant parsing (two-pass, like
  structs), so enums may reference themselves (`enum Expr { EBin(op, a: Expr,
  b: Expr) }`).

## Variadic calls (print path)

`print`/`println` lower to a single-conversion `_printf` call. The value is
stored at `[sp, #0]` before `bl _printf`, because Apple's `printf` reads stack
arguments from `[sp]`. The conversion format is chosen by the value's static
type (`%lld` for int, `%s` for str); there is no dynamic format string.

## Runtime entry helpers

`_start` stashes the process argc (x0) and argv (x1) into `_ore_argc_data` /
`_ore_argv_data` in `__DATA,__data` before calling `_main`. Three helper
functions are emitted only when referenced, and are callable from ORE as
`extern fn` declarations:

| ORE extern        | symbol            | returns                              |
|-------------------|-------------------|--------------------------------------|
| `ore_argc()`      | `_ore_argc`       | `int` — process argument count      |
| `ore_arg(i)`      | `_ore_arg`        | `str` — malloc'd copy of argv[i]    |
| `ore_read_file(p)`| `_ore_read_file`  | `str` — whole file as a string, `""` on failure |

All helpers save `x29/x30` plus the callee-saved registers they use before any
`bl` (their final `ret` would otherwise use a clobbered LR).

## Program composition

A top-level `#include "path"` line splices the referenced file textually,
recursively, before lexing. The path resolves relative to the including file's
directory, then the current directory; circular includes are an error. This is
how the self-hosting components (`stdlib/front.ore` — lexer, parser, AST, type
checker, all written in ORE) compose into the driver `stdlib/orec.ore`.

## Freestanding runtime (no host)

When reg-backend output is assembled into a raw image and booted under QEMU
`virt`, the libc calls the backend emits are satisfied by `tests/ore_rt.s`
instead of libSystem:

| call | implementation |
|------|----------------|
| `_printf` | `%s`, `%lld` (ints only); output via PL011 |
| `_putchar` | PL011 UART at 0x09000000 (TXFF polling) |
| `_malloc` | 16-aligned bump allocator from `_heap_cursor` |
| `_strlen`, `_strcmp`, `_itoa_uart` | bare-metal |
| `_open/_lseek/_read/_close` | `svc` to the kernel's ramdisk filesystem when running as an EL0 task |

The compiler's own emitted helpers (`_ore_slice`, `_ore_cat`, `_ore_itoa`,
`_ore_argc`, `_ore_arg`, `_ore_read_file`) are emitted per-program and use the
same runtime. Under the kernel, the EL0 task boundary adds a context frame and
TCB per task — layout is documented in `tests/kernel.s`.

## Alignment

- All heap allocations are 8-byte aligned (malloc guarantees >= 16).
- Frame and `sp` are 16-byte aligned at all call boundaries.
