//! Pure-Zig Linux `seccomp-bpf` syscall allowlist jailer (`--jail`).
//! Constants verified against host `<linux/seccomp.h>`, `<linux/filter.h>`,
//! `<linux/audit.h>`, and `<linux/prctl.h>`.

const std = @import("std");
const linux = std.os.linux;

pub const PR_SET_NO_NEW_PRIVS: i32 = 38;
pub const PR_SET_SECCOMP: i32 = 22;
pub const SECCOMP_MODE_FILTER: usize = 2;
pub const AUDIT_ARCH_X86_64: u32 = 0xC000_003E;

pub const BPF_LD: u16 = 0x00;
pub const BPF_W: u16 = 0x00;
pub const BPF_ABS: u16 = 0x20;
pub const BPF_JMP: u16 = 0x05;
pub const BPF_JEQ: u16 = 0x10;
pub const BPF_K: u16 = 0x00;
pub const BPF_RET: u16 = 0x06;

pub const SECCOMP_RET_ALLOW: u32 = 0x7FFF_0000;
pub const SECCOMP_RET_KILL_PROCESS: u32 = 0x8000_0000;
pub const SECCOMP_RET_ERRNO: u32 = 0x0005_0000;

pub const OFF_SECCOMP_DATA_NR: u32 = 0;
pub const OFF_SECCOMP_DATA_ARCH: u32 = 4;

pub const SockFilter = extern struct {
    code: u16,
    jt: u8,
    jf: u8,
    k: u32,
};

pub const SockFprog = extern struct {
    len: u16,
    filter: [*]const SockFilter,
};

comptime {
    if (@sizeOf(SockFilter) != 8) @compileError("sock_filter must be 8 bytes");
    if (@sizeOf(SockFprog) != 16) @compileError("sock_fprog must be 16 bytes");
}

fn stmt(code: u16, k: u32) SockFilter {
    return .{ .code = code, .jt = 0, .jf = 0, .k = k };
}

fn jump(code: u16, k: u32, jt: u8, jf: u8) SockFilter {
    return .{ .code = code, .jt = jt, .jf = jf, .k = k };
}

/// Strict syscall allowlist required once guest execution begins in `KVM_RUN`.
pub const allowed_syscalls = [_]linux.SYS{
    .read,
    .write,
    .open,
    .openat,
    .close,
    .lseek,
    .mmap,
    .mprotect,
    .munmap,
    .brk,
    .rt_sigaction,
    .rt_sigreturn,
    .sigaltstack,
    .ioctl,
    .pread64,
    .pwrite64,
    .poll,
    .madvise,
    .accept4,
    .fsync,
    .unlink,
    .exit,
    .exit_group,
    .futex,
    .getpid,
    .gettid,
    .tgkill,
    .writev,
    .clock_gettime,
    .getrandom,
    .eventfd2,
    .clone,
    .clone3,
    .set_tid_address,
    .rseq,
};

pub const FILTER_LEN: usize = 4 + allowed_syscalls.len + 2;

/// Builds the complete classic BPF program validating x86_64 arch and checking
/// each allowed syscall number. Unknown syscalls return `EPERM`.
pub fn buildFilter() [FILTER_LEN]SockFilter {
    var prog: [FILTER_LEN]SockFilter = undefined;
    var i: usize = 0;

    // 0: load seccomp_data.arch
    prog[i] = stmt(BPF_LD | BPF_W | BPF_ABS, OFF_SECCOMP_DATA_ARCH);
    i += 1;
    // 1: if arch == AUDIT_ARCH_X86_64 skip kill
    prog[i] = jump(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH_X86_64, 1, 0);
    i += 1;
    // 2: kill process on arch mismatch
    prog[i] = stmt(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS);
    i += 1;
    // 3: load seccomp_data.nr
    prog[i] = stmt(BPF_LD | BPF_W | BPF_ABS, OFF_SECCOMP_DATA_NR);
    i += 1;

    // 4..: check each allowed syscall; match jumps to ALLOW at FILTER_LEN - 1.
    for (allowed_syscalls, 0..) |sys, idx| {
        const allow_idx = FILTER_LEN - 1;
        const cur_idx = 4 + idx;
        const jt: u8 = @intCast(allow_idx - (cur_idx + 1));
        prog[i] = jump(BPF_JMP | BPF_JEQ | BPF_K, @intCast(@backingInt(sys)), jt, 0);
        i += 1;
    }

    // Default deny: return EPERM (1) so accidental host syscalls fail cleanly.
    prog[i] = stmt(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | 1);
    i += 1;
    // Allow target.
    prog[i] = stmt(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
    i += 1;

    return prog;
}

pub const SeccompError = error{
    NoNewPrivsFailed,
    InstallFilterFailed,
};

/// Installs the seccomp-bpf allowlist on the calling thread.
pub fn install() SeccompError!void {
    const nnp = linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0);
    if (linux.errno(nnp) != .SUCCESS) return error.NoNewPrivsFailed;

    const filter = buildFilter();
    const prog: SockFprog = .{
        .len = @intCast(filter.len),
        .filter = &filter,
    };
    const rc = linux.prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, @intFromPtr(&prog), 0, 0);
    if (linux.errno(rc) != .SUCCESS) return error.InstallFilterFailed;
}

test "buildFilter jumps every allowed syscall straight to SECCOMP_RET_ALLOW" {
    const filter = buildFilter();
    try std.testing.expectEqual(FILTER_LEN, filter.len);
    try std.testing.expectEqual(SECCOMP_RET_KILL_PROCESS, filter[2].k);
    try std.testing.expectEqual(SECCOMP_RET_ERRNO | 1, filter[FILTER_LEN - 2].k);
    try std.testing.expectEqual(SECCOMP_RET_ALLOW, filter[FILTER_LEN - 1].k);

    for (allowed_syscalls, 0..) |sys, idx| {
        const insn = filter[4 + idx];
        try std.testing.expectEqual(@as(u32, @intCast(@backingInt(sys))), insn.k);
        const target = (4 + idx + 1) + insn.jt;
        try std.testing.expectEqual(FILTER_LEN - 1, target);
    }
}
