# ORE benchmark history

Best-of-3 wall seconds on ARM64 macOS (M-series), `clang -O0/-O2` compiled
from identical source. Run via `./bench/bench.sh` (self-hosted seed — no Rust,
no cargo). Numbers are environment-dependent (load, clocks); treat them as
relative trends, not absolutes. The compiler currently does not perform
GVN/CSE; the measurements below reflect the passes described in the README
(folding, inlining, LICM, induction-variable strength reduction, CFG
simplification).

## 2026-08-15

| workload        | ore    | clang -O0 | clang -O2 |
|-----------------|--------|-----------|-----------|
| fib(40)         | 0.58   | 0.58      | 0.33      |
| primes <300k    | 0.03   | 0.02      | 0.01      |
| loop 100M       | 0.23   | 0.10      | 0.00      |
| qsort 1M        | 0.13   | 0.10      | 0.06      |
| matmul 300^3    | 0.07   | 0.04      | 0.01      |

## 2026-08-11 (clean machine)

| workload        | ore    | clang -O0 | clang -O2 |
|-----------------|--------|-----------|-----------|
| fib(40)         | 0.52   | 0.56      | 0.32      |
| primes <300k    | 0.01   | 0.02      | 0.01      |
| loop 100M       | 0.03   | 0.10      | 0.00      |
| qsort 1M        | 0.06   | 0.10      | 0.06      |
| matmul 300^3    | 0.02   | 0.06      | 0.01      |

The `loop` gap to -O2 is a fully eliminated induction sum, and `matmul`'s -O2
gap is SIMD vectorization — neither is implemented.

## 2026-08-11 (under load)

Measured while the machine was under sustained heavy load; absolute numbers
are inflated across the board but the relative ranking held.

| workload        | ore    | clang -O0 | clang -O2 |
|-----------------|--------|-----------|-----------|
| fib(40)         | ~2.2   | ~1.8      | ~0.6      |
| primes <300k    | 0.02   | 0.02      | 0.01      |
| loop 100M       | 0.04   | 0.13      | 0.00      |
| qsort 1M        | 0.11   | 0.14      | 0.09      |
| matmul 300^3    | 0.02   | 0.06      | 0.01      |

## 2026-08-10

| workload        | ore    | clang -O0 | clang -O2 |
|-----------------|--------|-----------|-----------|
| fib(40)         | 0.53   | 0.59      | 0.34      |
| primes <300k    | 0.01   | 0.02      | 0.01      |
| loop 100M       | 0.03   | 0.10      | 0.00      |
| qsort 1M        | 0.07   | 0.10      | 0.06      |
| matmul 300^3    | 0.02   | 0.05      | 0.01      |

## Baseline

| workload        | ore    | clang -O0 | clang -O2 |
|-----------------|--------|-----------|-----------|
| fib(40)         | ~0.7   | ~0.7      | ~0.37     |
| primes <300k    | ~0.02  | ~0.02     | ~0.01     |
| loop 100M       | ~0.04  | ~0.10     | ~0.00     |
