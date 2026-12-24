# ORE on AArch64

The [target description](../stdlib/target_aarch64.ore) defines register
classes, argument limits, frame layout and immediate ranges. The default
backend is [backend_reg.ore](../stdlib/backend_reg.ore). The stack backend
is a comparison path for the subset it implements.

## Values and calls

- Machine words and pointers are 64 bits. Booleans use zero and one.
  Strings are NUL-terminated byte sequences. Use byte buffers for binary data.
- The compiler distinguishes signed and unsigned integer widths and supports
  floating-point operations on `f32` and `f64`. The NEON backend implements
  128-bit vector operations.
- The internal calling convention provides nine general-purpose argument
  registers, with additional arguments on the stack. The target description
  limits internal calls to 64 arguments. This is a compiler convention.
- For external C calls, the verifier admits at most eight arguments. General
  arguments use x0–x7 and floating-point arguments use the FP register bank.
  Integer and pointer results use x0, floating-point results use s0 or d0.
  Keep the stack pointer aligned to 16 bytes. See the [foreign call
  fixtures](../tests/ffi/) for the supported layouts and callbacks.
- A closure carries code and a captured environment. Use the explicit C
  callback interface for external calls. Internal closure and vector
  representations are outside the supported C boundary.

## Source rules that affect generated code

A `let` binding is immutable. A `var` binding is mutable. A nested scope can
shadow an outer name. Redeclaration in the same block is an error.

Both operands of `&&` and `||` evaluate eagerly. Check an index in a separate
`if` before reading a slice. A raw pointer by itself carries no length.

Compiler builtins lower directly to IR or runtime operations. Internal
functions use ORE's calling convention. An external declaration refers to
a symbol that must be supplied by a linked object or a supported host library.
The compiler resolves a relative include beside its containing file first,
then tries the working directory.

## Hosted construction

[The driver](../tools/ore.sh) builds Mach-O objects and invokes the ORE link
driver. The link policy checks symbol ownership and verifies the final
executable. Apple's linker produces the executable against libSystem.
[Region management](../stdlib/region_host.ore) and
[file policy](../stdlib/vfs_host_policy.ore) use small platform adapters.

## Freestanding construction

The machine description supplies addresses and resources to the image
builder. [The task runtime](../stdlib/rt.ore) uses architecture leaves in
[arch_aarch64.s](../stdlib/arch_aarch64.s). The kernel handles exceptions
and dispatches system calls. A task places the service number in x8 and
passes arguments in x0–x2. A returning call delivers its result in x0.
The kernel checks the task's authority and can reschedule it across a trap.

### Selected architecture leaves

Consult [the declarations](../stdlib/arch.ore) and [kernel](../stdlib/kern.ore)
for the complete interfaces. EL1 operations require a privileged caller.
Memory-mapped device access also requires the appropriate page attributes.

| ORE signature | asm symbol | priv | args (regs) | ret | clobbers | side effects |
|---|---|---|---|---|---|---|
| `arch_svc3(a0,a1,a2,n) -> int` | `_arch_svc3` | EL0 | x0,x1,x2,x3(n→x8) | x0 (kernel-written) | x8 (caller-saved) | traps EL0→EL1; kernel may reschedule the caller |
| `arch_svc_putchar(c) -> int` | `_arch_svc_putchar` | EL0 | x0 | x0 | — | svc #1 (putchar syscall) |
| `arch_svc_exit(code)` | `_arch_svc_exit` | EL0 | x0 | noreturn | — | svc #2 (kill task; never returns) |
| `arch_svc_alloc(size) -> int` | `_arch_svc_alloc` | EL0 | x0 | x0 | — | svc #3 (kernel allocator) |
| `arch_svc_free(base,size) -> int` | `_arch_svc_free` | EL0 | x0,x1 | x0 | — | svc #4 |
| `arch_svc_open/lseek/read/close` | `_arch_svc_*` | EL0 | — | — | — | RETIRED aliases (svc #5–#8); the kernel fails them closed |
| `arch_svc_auth_derive(parent,holder,base,end,rights,canDelegate) -> int` | `_arch_svc_auth_derive` | EL0 | x0–x5 | x0 (new id or -1) | — | svc #9 (authority derivation; kernel validates against AuthorityState) |
| `arch_svc_auth_revoke(target) -> int` | `_arch_svc_auth_revoke` | EL0 | x0 | x0 | — | svc #10 (revoke authority + descendants) |
| `arch_svc_auth_destroy(target) -> int` | `_arch_svc_auth_destroy` | EL0 | x0 | x0 | — | svc #11 (destroy authority + descendants) |
| `arch_svc_auth_state_hash() -> int` | `_arch_svc_auth_state_hash` | EL0 | — | x0 | — | svc #12 (canonical AuthorityState hash low 64 bits) |
| `arch_svc_dyn_alloc(parent,holder,size,rights,canDelegate) -> int` | `_arch_svc_dyn_alloc` | EL0 | x0–x4 | x0 (id or -1) | — | svc #13 (dynamic-memory authority lifecycle) |
| `arch_svc_dyn_map(authId,vaddr,size,rights) -> int` | `_arch_svc_dyn_map` | EL0 | x0–x3 | x0 | — | svc #14 (map a dyn authority into the caller's space) |
| `arch_svc_dyn_free(authId) -> int` | `_arch_svc_dyn_free` | EL0 | x0 | x0 | — | svc #15 (unmap + reclaim + destroy) |
| `arch_svc_open_auth(path: str, authId) -> int` | `_arch_svc_open_auth` | EL0 | x0,x1 | x0 (fd or wire error) | — | svc #16 (file open under the presented authority) |
| `arch_svc_mbox_send(target,cmd,arg) -> int` | `_arch_svc_mbox_send` | EL0 | x0,x1,x2 | x0 | — | svc #17 |
| `arch_svc_mbox_recv() -> int` | `_arch_svc_mbox_recv` | EL0 | — | x0 | — | svc #18 |
| `arch_svc_lseek_auth(handle,off,whence) -> int` | `_arch_svc_lseek_auth` | EL0 | x0,x1,x2 | x0 | — | svc #19 |
| `arch_svc_read_auth(handle,buf: str,len) -> int` | `_arch_svc_read_auth` | EL0 | x0,x1,x2 | x0 | — | svc #20 |
| `arch_svc_read_auth_off(handle,buf: str,off,len) -> int` | `_arch_svc_read_auth_off` | EL0 | x0,x1,x2,x3 | x0 | — | svc #20 with `buf+off` applied by the leaf (exact completion) |
| `arch_svc_close_auth(handle) -> int` | `_arch_svc_close_auth` | EL0 | x0 | x0 | — | svc #21 |
| `arch_svc_auth_root(kind) -> int` | `_arch_svc_auth_root` | EL0 | x0 | x0 (id or -1) | — | svc #23 (present a root authority token) |
| `arch_svc_auth_query(id,sel) -> int` | `_arch_svc_auth_query` | EL0 | x0,x1 | x0 | — | svc #24 |
| `arch_svc_mmio_load_auth(id,addr) -> int` | `_arch_svc_mmio_load_auth` | EL0 | x0,x1 | x0 | — | svc #25 (authority-checked word load) |
| `arch_svc_mmio_store_auth(id,addr,val) -> int` | `_arch_svc_mmio_store_auth` | EL0 | x0,x1,x2 | x0 | — | svc #26 (authority-checked word store) |
| `arch_svc_time() -> int` | `_arch_svc_time` | EL0 | — | x0 | — | svc #27 (raw CNTPCT_EL0 ticks; read-only machine fact) |
| `arch_svc_time_freq() -> int` | `_arch_svc_time_freq` | EL0 | — | x0 | — | svc #28 (CNTFRQ_EL0 frequency in Hz) |
| `arch_mmio_read8(addr) -> int` | `_arch_mmio_read8` | EL0/EL1 | x0 | x0 | — | byte load (device or normal memory) |
| `arch_mmio_write8(addr,v)` | `_arch_mmio_write8` | EL0/EL1 | x0,x1 | — | — | byte store |
| `arch_mmio_read32(addr) -> int` | `_arch_mmio_read32` | EL0/EL1 | x0 | x0 | — | word load |
| `arch_mmio_write32(addr,v)` | `_arch_mmio_write32` | EL0/EL1 | x0,x1 | — | — | word store |
| `arch_read_timer() -> int` | `_arch_read_timer` | EL1 | — | x0 | — | reads CNTPCT_EL0 |
| `arch_read_timer_freq() -> int` | `_arch_read_timer_freq` | EL1 | — | x0 | — | reads CNTFRQ_EL0 (Hz); SVC 28 source |
| `arch_set_timer(ticks)` | `_arch_set_timer` | EL1 | x0 | — | x9 (caller-saved) | writes CNTP_TVAL_EL0, CNTP_CTL_EL0 enable |
| `arch_tlbi_all()` | `_arch_tlbi_all` | EL1 | — | — | x0–x17 | tlbi vmalle1; dsb sy; isb |
| `arch_set_vbar(addr)` | `_arch_set_vbar` | EL1 | x0 | — | — | writes VBAR_EL1; isb |
| `arch_pipeline_sync()` | `_arch_pipeline_sync` | EL1 | — | — | — | isb |
| `arch_data_barrier()` | `_arch_data_barrier` | EL1 | — | — | — | dsb sy |
| `arch_read_esr() -> int` | `_arch_read_esr` | EL1 | — | x0 | — | reads ESR_EL1 |
| `arch_read_far() -> int` | `_arch_read_far` | EL1 | — | x0 | — | reads FAR_EL1 |
| `arch_enter_user(sp,elr,spsr,ttbr0)` | `_arch_enter_user` | EL1 | x0,x1,x2,x3 | noreturn (eret) | — | writes SP_EL0/ELR_EL1/SPSR_EL1/TTBR0_EL1, tlbi+dsb+isb, eret into the user task |
