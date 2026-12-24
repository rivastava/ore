# kern_state.s — kernel software-state address bindings (M11.4-C).
# These are NOT architecture leaves: they expose the addresses of EL1
# software-owned kernel state (free-list head, TCBs, fd table, alloc
# table) that ORE service policy needs. Previously they masqueraded as
# `arch_get_*` in arch.ore/arch_aarch64.s; now they are honest kernel
# bindings declared as `extern fn get_*() -> int` in kern.ore and
# provided here via `adr`. The only true arch leaves remain in
# arch_aarch64.s (mrs/msr/svc/tlbi/etc.).
    .text
    .globl _get_alloc_tab
_get_alloc_tab:
    adr  x0, _alloc_tab
    ret
    .globl _get_rd_fds
_get_rd_fds:
    adr  x0, _rd_fds
    ret
    .globl _get_tcb
_get_tcb:
    cmp  x0, #1
    b.eq Lget_tcb1
    cmp  x0, #2
    b.eq Lget_tcb2
    adr  x0, _tcb0
    ret
Lget_tcb1:
    adr  x0, _tcb1
    ret
Lget_tcb2:
    adr  x0, _tcb2
    ret
    .globl _get_kfree_head
_get_kfree_head:
    adr  x0, _kfree_head
    ret
    .globl _get_authority_tab
_get_authority_tab:
    adr  x0, _authority_tab
    ret
    .globl _get_dyn_region
_get_dyn_region:
    adr  x0, _dyn_region
    ret

    .globl _get_authority_next_id
_get_authority_next_id:
    adr  x0, _authority_next_id
    ret
    .globl _get_authority_count
_get_authority_count:
    adr  x0, _authority_count
    ret
    .globl _get_fd_next_handle
_get_fd_next_handle:
    adr  x0, _fd_next_handle
    ret
    .globl _get_mbox
_get_mbox:
    adr  x0, _mbox
    ret
    .globl _get_fd_table
_get_fd_table:
    adr  x0, _fd_table
    ret
    .globl _get_kalloc_owner_tab
_get_kalloc_owner_tab:
    adr  x0, _kalloc_owner_tab
    ret
