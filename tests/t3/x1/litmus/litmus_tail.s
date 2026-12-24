# T3 X1 litmus tail: the assembler places the whole data section after the
# whole text, so the final text size must be 4 KiB aligned for the page
# tables (data offset 0) to be TTBR0-aligned.
    .text
    .align 12
