# Dependencies and attribution

## Hosted tools

- Apple Silicon macOS with Xcode Command Line Tools, the macOS SDK,
  `xcrun`, Apple assembly tools and `ld`. The compiler uses ORE's
  assembler for generated code. Some differential tests use Apple tools
  independently.
- Bash, standard macOS command-line utilities and Python 3 for file and
  process management, object packing, resource supervision and tests.
- The checked-in native compiler, assembler and link driver are bootstrap
  inputs. See [the seed checksums](../seed/SHA256SUMS).

## Optional oracle / reference

- The normal hosted build uses the ORE compiler in `seed/obecir`.
  Cargo and rustc build the optional reference compiler in `src/`.
  Some differential checks use `target/release/ore` when present.
  Others explicitly invoke Cargo to run the reference.

## Emulation / test tooling

- QEMU (`qemu-system-aarch64`), only for the kernel, freestanding, isolation,
  and stack-guard gates in `test.sh` and `tools/boot_*.sh`.

## Code included in this repository

- `stdlib/*.ore` — the self-hosted compiler (lexer, parser, type checker, IR,
  optimizer, register allocator, backends, encoder, interpreter), written in
  ORE.
- `src/*.rs` — the Rust reference implementation of the same compiler,
  retained as an oracle for differential testing and as bootstrap history.
  Rust is not required by the normal ORE compile path.
- `tests/`, `fuzz/`, `bench/`, `tools/`, `docs/`, `seed/` — the project's own
  test, fuzzing, benchmark, tooling, documentation, and bootstrap material.

## Host system libraries

Hosted programs link against libSystem. The freestanding machine uses
the ORE task runtime and architecture-specific assembly. The build and
emulation steps run on the host.
