.text
add x0, x32, x1
mov w0, x1
mrs w0, tcr_el1
br w1
ldr sp, [x1, #8]
cset sp, eq
