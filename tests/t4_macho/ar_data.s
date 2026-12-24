// archive consumer: data member (hand-written data fragment,
// scaffolding in the manner of tests/ffi/s3_foreign.s: the archive moves
// bytes, it does not care which tool emitted them). Defines _kdata = 35
// in __DATA,__data for the main member to import.
.section __DATA,__data
.globl _kdata
_kdata:
    .quad 35
