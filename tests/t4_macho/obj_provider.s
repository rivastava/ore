// link provider: the hosted _exit trap leaf for object-corpus
// programs. _main and the data image come from the ORE object under test;
// _malloc comes from libSystem. Assembled by host `as` as oracle input
// (the provider is scaffolding, never the unit under test).
.globl _exit
_exit:
    mov x16, #1
    svc #0x80
    ret
