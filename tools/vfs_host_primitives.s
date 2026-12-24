# SPDX-License-Identifier: Apache-2.0
# Mechanical Darwin ABI only. ORE vfs_host_policy.ore owns wire errors,
# flags/mode selection, token admission, ranges, offsets, and partial writes.
.text
.p2align 2
.globl _vh_open_fact
_vh_open_fact:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _open
    b Lvh_open_result
.globl _vh_create_fact
_vh_create_fact:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _creat
Lvh_open_result:
    sxtw x0, w0
    cmp x0, #0
    b.ge Lvh_open_done
    bl ___error
    ldr w0, [x0]
    add x0, x0, #1
    neg x0, x0
Lvh_open_done:
    ldp x29, x30, [sp], #16
    ret
.globl _vh_lseek_fact
_vh_lseek_fact:
    b _lseek
.globl _vh_read_fact
_vh_read_fact:
    ldr x9, [x1]
    add x1, x9, x2
    mov x2, x3
    b _read
.globl _vh_write_fact
_vh_write_fact:
    ldr x9, [x1]
    add x1, x9, x2
    mov x2, x3
    b _write
.globl _vh_close_fact
_vh_close_fact:
    stp x29, x30, [sp, #-16]!
    bl _close
    b Lvh_int_done
.globl _vh_sync_fact
_vh_sync_fact:
    stp x29, x30, [sp, #-16]!
    bl _fsync
    b Lvh_int_done
.globl _vh_trunc_fact
_vh_trunc_fact:
    stp x29, x30, [sp, #-16]!
    bl _ftruncate
Lvh_int_done:
    sxtw x0, w0
    ldp x29, x30, [sp], #16
    ret
.globl _cap_id
_cap_id:
    ret
.globl _handle_slot
_handle_slot:
    ldr x0, [x0]
    ldr x0, [x0]
    ret
.globl _write_bytes
_write_bytes:
    mov x2, x1
    mov x1, x0
    mov x0, #2
    b _write
.globl _arch_str_term
_arch_str_term:
    strb wzr, [x0, x1]
    ret
