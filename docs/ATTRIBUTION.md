# ORE — dependencies and attribution

This project is self-contained. It does not vendor or bundle any third-party
source code. The dependencies below are external tools referenced by the build
and test paths; none of them are required to *understand* the repository, and
the normal self-hosted compile path depends on none of them at build time.

## Required build tools

- An ARM64 (Apple Silicon) macOS host.
- Apple's command-line toolchain: `as`, `ld`, `xcrun`/SDK for hosted linking
  against libSystem. Used by `tools/ore.sh` and `test.sh` to assemble and link
  the compiler's emitted assembly.

## Optional oracle / reference

- `cargo`/`rustc` with the Rust toolchain, only to build `src/` (the Rust
  reference implementation). The reference is used by a few differential test
  harnesses when a prebuilt `target/release/ore` binary is present. It is not
  part of the normal build path; the self-hosted seed (`seed/obecir`) compiles
  every program.

## Emulation / test tooling

- QEMU (`qemu-system-aarch64`), only for the kernel, freestanding, isolation,
  and stack-guard gates in `test.sh` and `tools/boot_*.sh`.

## Code included in this repository

All source in this repository is ORE's own, unless noted otherwise:

- `stdlib/*.ore` — the self-hosted compiler (lexer, parser, type checker, IR,
  optimizer, register allocator, backends, encoder, interpreter), written in
  ORE.
- `src/*.rs` — the Rust reference implementation of the same compiler,
  retained as an oracle for differential testing and as bootstrap history.
  Rust is not required by the normal ORE compile path.
- `tests/`, `fuzz/`, `bench/`, `tools/`, `docs/`, `seed/` — the project's own
  test, fuzzing, benchmark, tooling, documentation, and bootstrap material.

## Host system libraries

Hosted ORE binaries link against macOS `libSystem` (including libc via
`printf`/`strlen`/`strcmp`/`malloc`). The freestanding/kernel targets replace
these with ORE's own runtime (`tests/ore_rt.s`) and have no host dependency.

No third-party source code is distributed inside this repository.
