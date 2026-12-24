.text
stp x0, x1, [x2, #512]
ldp x0, x1, [x2, #7]
ldr x0, [x1, w2]
ldr x0, [x1, x2, lsl #4]
ldrb w0, [x1, x2, lsl #1]
str x0, [x1, x2, lsr #3]
