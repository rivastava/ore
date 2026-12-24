.text
movz x0, #0x10000
add x0, x1, #5000
ldr x0, [x1, #32768]
stp x0, x1, [x2, #512]
svc #0x10000
