<p align="center">
  <img src="assets/ore-logo.png" alt="ORE" width="380">
</p>

# ORE

ORE is a self-hosted systems language for AArch64. Its compiler, assembler,
link policy, runtime and kernel are written in ORE, with assembly for
architecture-specific operations. The compiler builds native programs for
Apple Silicon and freestanding code for a virtual ARM machine.

## The AArch64 toolchain

- [Compiler](stdlib/obec-ir.ore) — type checking, checked array literals,
  scalar and floating-point optimization, and NEON vector code generation.
- [Object files](stdlib/macho.ore) and [static archives](stdlib/orear.ore) —
  ORE emits Mach-O objects and builds indexed archives in its own format.
- [Machine construction](stdlib/machine.ore) — a machine description drives
  memory layout, page tables and the construction of a bootable image.

Earlier ORE builds reproduced the compiler inside the guest and booted the
rebuilt image. The [self-hosting script](tools/boot_selfhost.sh) compares
the guest’s assembly with the host compiler’s output, checks the rebuilt
task image byte for byte and boots it again.

## Run a program

Use an Apple Silicon Mac, Xcode Command Line Tools with the macOS SDK, and
Python 3. The hosted link command targets macOS 26.0. Rust is optional.
The checked-in compiler, assembler and link driver are native executables.
Review their provenance before running them. The included checksums detect
changes relative to this checkout.

From the repository root, run

```sh
./tools/check_boot_anchors.sh --with-assembler
./tools/check_assembler_seed.sh seed/oreasm seed/oreasm.receipt
./tools/ore.sh --run tests/cases/fib.ore
```

Alternatively, run `make build` followed by `./build/fib`.
The example prints 15 Fibonacci numbers, ending in 377. The first build
can take several minutes if the compiler inputs or local toolchain differ
from the recorded seed. Use a writable checkout and run one build at a time.

For a smaller example, save this as `answer.ore`.

```ore
fn twice(n: int) -> int {
    return n + n;
}

fn main() -> int {
    print(twice(21));
    return 0;
}
```

```sh
./tools/ore.sh --exe answer.ore answer
./answer
./tools/ore.sh --asm answer.ore
```

The executable prints `42`. The last command shows the generated assembly.

## Arrays and numeric conversions

An array literal creates a checked sequence. Elements are evaluated from
left to right and must have the same copyable type. Assigning the sequence
to another variable shares its storage.

```ore
fn main() -> int {
    var numbers = [1, 2, 3];
    var alias = numbers;
    alias[1] = 42;
    print(numbers[1]);
    return 0;
}
```

This prints `42`. Out-of-range indexing traps. Use an inferred binding
for literals. Empty and nested literals, typed pointer elements and
literal initializers for fixed-size `[N]T` bindings are unsupported.

Mixed arithmetic can widen an `int` to a floating-point value. Convert
narrow integers explicitly before mixed arithmetic. See the
[numeric examples](tests/cases/coerce.ore).

## How a build works

1. [The compiler driver](stdlib/obec-ir.ore) resolves source files, checks
   types, lowers to an intermediate representation and verifies it.
2. [The optimizer](stdlib/opt.ore) transforms the IR. The register allocator
   and [AArch64 backend](stdlib/backend_reg.ore) emit assembly. Use
   `--noopt` to compare unoptimized code.
3. [The assembler](stdlib/assembler.ore) encodes instructions. Hosted builds
   use Mach-O objects, Apple ABI shims and the system linker.
   [The link policy](stdlib/link_policy.ore) checks the result before install.
4. Freestanding builds use [machine descriptions](machine/),
   [image construction](stdlib/image.ore) and an ORE runtime. QEMU runs the
   resulting ARM machine independently of the hosted program loader.

The bootstrap starts from `seed/obecir`, `seed/oreasm` and `seed/orelink`.
The compiler can rebuild itself from the sources in [stdlib](stdlib/).
Host scripts manage processes, files, resource limits and bootstrap identity.
See [dependencies and attribution](docs/ATTRIBUTION.md) and the
[ABI reference](docs/ABI.md).

## Verify a checkout

| Command | What it checks |
| --- | --- |
| `sh tools/ore_conformance.sh run` | Small branch, call and loop programs |
| `sh tools/t4_dev_build_gate.sh` | Build dependencies and invalidation |
| `sh tools/t4_link_layout_gate.sh` | Hosted link layout |
| `./test.sh` | Language, runtime and machine tests |
| `./tools/bootstrap` | Compiler reconstruction and whole-machine reproduction |
| `./tools/boot_selfhost.sh` | Compiler execution inside the guest |

Install `qemu-system-aarch64` for the machine tests. Use a dedicated host
with no other QEMU sessions running. Run long checks
sequentially in a disposable checkout. They can take hours. Inspect the
reported failures, skips and deferred steps separately. A successful hosted
build alone establishes no whole-machine result.

For deterministic replay, use `sh tools/ore_conformance.sh replay call`.
The command `sh tools/ore_conformance.sh generated 7 3` runs three generated
programs with a fixed seed. The native benchmark tool separates build time
from execution time. For example, run
`sh tools/ore_bench.sh --runs 5 --ledger build/fib.tsv bench/fib.ore`
after creating the build directory.

## Scope

The general [test runner](test.sh) has no excluded cases. It checks
expected exit statuses in both optimized and unoptimized runs. A case can
declare a nonzero status in a companion `.status` file. Individual
differential tools have separate coverage limits. For example, the IR
interpreter comparison excludes `self-typecheck`.

This tree targets AArch64. Vector code uses NEON. Native conformance covers
a bounded set of templates. Separate fuzz and differential tools exercise
other inputs. Debug spans identify source declarations by file, line and
column. They do not provide linked-address debugging.

The [Rust reference](src/) supports a different subset of the language.
Use `make reference` to build it for optional comparisons. Historical
[benchmark measurements](bench/HISTORY.md) describe older builds.

## License

[Apache License 2.0](LICENSE)
