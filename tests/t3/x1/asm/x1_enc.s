# T3 X1 encoder corpus: every new ordered/exclusive/hvc/mrs form.
    .text
.globl _start
_start:
    ldar w0, [x1]
    ldar x0, [x1]
    ldarb w0, [x1]
    ldarh w0, [x1]
    stlr w0, [x1]
    stlr x0, [x1]
    stlrb w0, [x1]
    stlrh w0, [x1]
    ldxr w0, [x1]
    ldxr x0, [x1]
    ldxrb w0, [x1]
    ldxrh w0, [x1]
    stxr w2, w0, [x1]
    stxr w2, x0, [x1]
    stxrb w2, w0, [x1]
    stxrh w2, w0, [x1]
    ldaxr w0, [x1]
    ldaxr x0, [x1]
    ldaxrb w0, [x1]
    ldaxrh w0, [x1]
    stlxr w2, w0, [x1]
    stlxr w2, x0, [x1]
    stlxrb w2, w0, [x1]
    stlxrh w2, w0, [x1]
    dmb ish
    hvc #0
    mrs x0, mpidr_el1
    ret
