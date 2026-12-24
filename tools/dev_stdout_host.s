// SPDX-License-Identifier: Apache-2.0
// Mechanical stdout write for ORE-owned formatter spans (Darwin AArch64).
// x0=text, x1=byte offset, x2=count. The ORE caller owns span validation,
// error propagation and partial-write completion. No layout decision here.
.text
.p2align 2
.globl _ore_stdout_span
_ore_stdout_span:
    add x1, x0, x1
    mov x0, #1
    b _write
