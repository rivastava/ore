# Historical independent ABI comparator (not the production VFS constructor).
# vfs_host.s — hosted mechanism adapter for the ORE VFS policy (T0 R6, T2 I1).
#
# The ORE VFS policy (stdlib/vfs.ore) is shared verbatim by hosted and
# freestanding binaries; only these leaves differ. Freestanding definitions
# live in rt.ore over SVC 16/19/20/21. Hosted definitions live here over
# POSIX/libSystem with the SAME observable contract:
#   - unknown root token -> open fails -5 (Denied); only the storage token
#     (2) authorizes hosted opens (a host process has no UART/device rows).
#   - missing file -> open fails -2 (NotFound); the ORE layer maps it.
#   - authority/permission failures -> -5; other mechanism failures -> -1.
#   - read/seek/close are raw passthroughs; liveness, generation, and
#   - stale/forged rejection live in the shared ORE slot table.
#   - write_bytes(s, n) writes fd 2 (stderr), preserving the seed
#     diagnostic contract (never captured program stdout).
# Wire codes (shared with the freestanding kernel): -1 mechanism, -2
# NotFound, -5 Denied, -6 ReadOnly.
# _arch_svc_auth_root answers the storage kind with its own token and -1
# for anything else (fail-closed null Cap downstream).
    .text
    .globl _vfs_open_raw
_vfs_open_raw:
    // x0 = path, x1 = auth token. Only the storage token (2) authorizes;
    // anything else fails without touching the host. Missing files report
    // -2 (NotFound) via errno; all other failures report -1 (Denied) —
    // the same two-code contract as the freestanding kernel.
    cmp  x1, #2
    b.ne Lopen_deny
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x19, [sp, #-16]!
    mov  x19, x0
    mov  x1, xzr             // O_RDONLY
    bl   _open
    cmp  x0, #0
    b.ge Lopen_done
    bl   ___error
    ldr  w1, [x0]
    cmp  w1, #2              // ENOENT
    b.eq Lopen_missing
    cmp  w1, #13             // EACCES
    b.eq Lopen_denied
    cmp  w1, #1              // EPERM
    b.eq Lopen_denied
    mov  x0, #-1
    b    Lopen_done
Lopen_missing:
    mov  x0, #-2
    b    Lopen_done
Lopen_denied:
    mov  x0, #-5
Lopen_done:
    ldr  x19, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
Lopen_deny:
    mov  x0, #-5
    ret
    .globl _vfs_read_raw
_vfs_read_raw:
    // x0 = fd, x1 = Slice<u8> descriptor {base,len}, x2 = n. ORE policy has
    // already validated the [0,n) window against len; the leaf only needs
    // the base pointer.
    ldr  x1, [x1]
    b    _read
    .globl _vfs_read_off_raw
_vfs_read_off_raw:
    // x0 = fd, x1 = Slice<u8> descriptor {base,len}, x2 = off, x3 = n;
    // apply the range offset to the base, then read.
    ldr  x9, [x1]
    add  x1, x9, x2
    mov  x2, x3
    b    _read
    .globl _vfs_seek_raw
_vfs_seek_raw:
    // x0 = fd, x1 = off, x2 = whence. Mirrors the kernel rule exactly
    // (ore_fs_lseek_auth): npos = off/cur+off/end+off by whence (0/1/2,
    // else fail); fail if npos < 0 or npos > size; else position and
    // return npos. Same observable contract freestanding and hosted.
    // The SEEK_END probe itself moves the host offset to the end, so a
    // failed seek restores the saved current position before returning:
    // a rejected seek must leave the position unchanged (kernel contract).
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    stp  x19, x20, [sp, #-16]!
    stp  x21, x22, [sp, #-16]!
    stp  x23, x24, [sp, #-16]!
    mov  x19, x0
    mov  x20, x1
    mov  x21, x2
    mov  x0, x19
    mov  x1, xzr
    mov  x2, #1
    bl   _lseek                  // cur (offset 0: does not move)
    cmp  x0, xzr
    b.lt Lseek_fail_nocur
    mov  x22, x0
    mov  x24, x0                 // saved cur for restore-on-fail
    mov  x0, x19
    mov  x1, xzr
    mov  x2, #2
    bl   _lseek                  // end (moves offset to end)
    cmp  x0, xzr
    b.lt Lseek_fail_restore
    mov  x23, x0
    cmp  x21, #0
    b.eq Lseek_set
    cmp  x21, #1
    b.eq Lseek_cur
    cmp  x21, #2
    b.eq Lseek_end
    b    Lseek_fail_restore
Lseek_set:
    mov  x22, x20
    b    Lseek_check
Lseek_cur:
    add  x22, x24, x20
    b    Lseek_check
Lseek_end:
    add  x22, x23, x20
    b    Lseek_check
Lseek_check:
    cmp  x22, xzr
    b.lt Lseek_fail_restore
    cmp  x22, x23
    b.gt Lseek_fail_restore
    mov  x0, x19
    mov  x1, x22
    mov  x2, xzr
    bl   _lseek
    b    Lseek_done
Lseek_fail_restore:
    mov  x0, x19
    mov  x1, x24
    mov  x2, xzr
    bl   _lseek                  // restore the pre-probe position
Lseek_fail_nocur:
Lseek_fail:
    mov  x0, #-1
Lseek_done:
    ldp  x23, x24, [sp], #16
    ldp  x21, x22, [sp], #16
    ldp  x19, x20, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
    .globl _vfs_close_raw
_vfs_close_raw:
    // x0 = fd
    b    _close
    .globl _vfs_open_write_raw
_vfs_open_write_raw:
    // x0 = path, x1 = auth token. Write-mode open WITHOUT create or
    // truncate (I3 WAL append / home-page overwrite path): only the
    // storage token (2) authorizes; a missing file reports -2 (NotFound)
    // and the caller creates explicitly — never magic-create here.
    // Uses _open with O_WRONLY and no mode argument (the variadic-mode
    // hazard documented at _vfs_create_raw applies only when a mode is
    // passed; O_WRONLY reads no vararg).
    cmp  x1, #2
    b.ne Lopenw_deny
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x19, [sp, #-16]!
    mov  x19, x0
    mov  x1, #1               // O_WRONLY
    bl   _open
    cmp  x0, #0
    b.ge Lopenw_done
    bl   ___error
    ldr  w1, [x0]
    cmp  w1, #2              // ENOENT
    b.eq Lopenw_missing
    cmp  w1, #13             // EACCES
    b.eq Lopenw_denied
    cmp  w1, #1              // EPERM
    b.eq Lopenw_denied
    mov  x0, #-1
    b    Lopenw_done
Lopenw_missing:
    mov  x0, #-2
    b    Lopenw_done
Lopenw_denied:
    mov  x0, #-5
Lopenw_done:
    ldr  x19, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
Lopenw_deny:
    mov  x0, #-5
    ret
    .globl _vfs_create_raw
_vfs_create_raw:
    // x0 = path, x1 = auth. Only the storage token (2) authorizes.
    // Create-or-truncate in write mode: O_WRONLY|O_CREAT|O_TRUNC, 0644.
    cmp  x1, #2
    b.ne Lcreate_deny
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x19, [sp, #-16]!
    mov  x19, x0
    // creat(path, mode) == O_WRONLY|O_CREAT|O_TRUNC with a fixed
    // (non-variadic) mode argument. Raw asm callers cannot pass open(2)'s
    // variadic mode correctly on Apple arm64 (a direct _open yields a
    // zero/garbage mode), so the non-variadic entry is the mechanism.
    mov  x1, #438            // 0666; the process umask applies
    bl   _creat
    cmp  x0, #0
    b.ge Lcreate_done
    bl   ___error
    ldr  w1, [x0]
    cmp  w1, #2              // ENOENT
    b.eq Lcreate_missing
    cmp  w1, #13             // EACCES
    b.eq Lcreate_denied
    cmp  w1, #1              // EPERM
    b.eq Lcreate_denied
    mov  x0, #-1
    b    Lcreate_done
Lcreate_missing:
    mov  x0, #-2
    b    Lcreate_done
Lcreate_denied:
    mov  x0, #-5
Lcreate_done:
    ldr  x19, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
Lcreate_deny:
    mov  x0, #-5
    ret
    .globl _vfs_write_raw
_vfs_write_raw:
    // x0 = fd, x1 = Slice<u8> descriptor {base,len}, x2 = n. The adapter
    // transfers at most one 4 KiB unit per call and returns the real count
    // (short writes are part of the frozen contract; callers complete
    // transfers explicitly).
    ldr  x1, [x1]
    cmp  x2, #4096
    b.ls Lwrite_go
    mov  x2, #4096
Lwrite_go:
    b    _write
    .globl _vfs_write_off_raw
_vfs_write_off_raw:
    // x0 = fd, x1 = Slice<u8> descriptor {base,len}, x2 = off, x3 = n;
    // apply the range offset to the base, then write with the same 4 KiB
    // quantum. The write-side mirror of _vfs_read_off_raw.
    ldr  x9, [x1]
    add  x1, x9, x2
    mov  x2, x3
    cmp  x2, #4096
    b.ls Lwrite_off_go
    mov  x2, #4096
Lwrite_off_go:
    b    _write
    .globl _arch_svc_auth_root
_arch_svc_auth_root:
    // x0 = kind; storage root only on host
    cmp  x0, #2
    b.ne Lroot_deny
    mov  x0, #2
    ret
Lroot_deny:
    mov  x0, #-1
    ret
    .globl _cap_id
_cap_id:
    // identity copy (see arch_aarch64.s note)
    mov  x0, x0
    ret
    .globl _handle_slot
_handle_slot:
    // Handle values are boxed (a value is a pointer to the {slot} object)
    // and `&h` is the address of the word holding that pointer; field 0 is
    // reached by two loads. Pure projection, no policy (see the
    // arch_aarch64.s note).
    ldr  x0, [x0]
    ldr  x0, [x0]
    ret
    .globl _write_bytes
_write_bytes:
    // x0 = str, x1 = n -> write(2, s, n)
    mov  x2, x1
    mov  x1, x0
    mov  x0, #2
    b    _write
    .globl _vfs_sync_raw
_vfs_sync_raw:
    // x0 = fd -> fsync(2). The single durability primitive: on success the
    // kernel has accepted responsibility for the file's data. 0 on success;
    // -1 on any mechanism failure (the ORE layer reports Io; a failed sync
    // never becomes success). Called only for validated live handles, so
    // every errno is a mechanism fact, not an authority decision.
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x19, [sp, #-16]!
    mov  x19, x0
    bl   _fsync
    cmp  x0, #0
    b.eq Lsync_done
    mov  x0, #-1
Lsync_done:
    ldr  x19, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
    .globl _vfs_truncate_raw
_vfs_truncate_raw:
    // x0 = fd, x1 = len -> ftruncate(2). 0 on success; -1 on any failure.
    // Negative lengths are rejected in ORE policy (BadRange) before this
    // leaf, so every failure here is a mechanism fact.
    stp  x29, x30, [sp, #-16]!
    mov  x29, sp
    str  x19, [sp, #-16]!
    mov  x19, x0
    mov  x0, x19
    // x1 already holds len
    bl   _ftruncate
    cmp  x0, #0
    b.eq Ltrunc_done
    mov  x0, #-1
Ltrunc_done:
    ldr  x19, [sp], #16
    ldp  x29, x30, [sp], #16
    ret
    .globl _arch_str_term
_arch_str_term:
    // x0 = buffer, x1 = length -> store NUL at [x0+x1], return the buffer
    // as a str. Same contract as the freestanding arch_aarch64.s leaf.
    // TEXT BOUNDARY ONLY: stdlib/textio.ore calls this after validating a
    // byte range as NUL-free text; no binary path allocates through it.
    strb wzr, [x0, x1]
    ret
