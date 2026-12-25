//! Pure-Zig Linux `/dev/kvm` ABI definitions and thin wrappers (zero libc).
//! Struct layouts and ioctl numbers are verified against host `/usr/include/linux/kvm.h`.

const std = @import("std");
const linux = std.os.linux;

pub const KVMIO: u32 = 0xAE;
pub const API_VERSION: usize = 12;

// Linux _IO / _IOR / _IOW / _IOWR encoding helpers computed at comptime.
const IOC_NRBITS = 8;
const IOC_TYPEBITS = 8;
const IOC_SIZEBITS = 14;
const IOC_NRSHIFT = 0;
const IOC_TYPESHIFT = IOC_NRSHIFT + IOC_NRBITS;
const IOC_SIZESHIFT = IOC_TYPESHIFT + IOC_TYPEBITS;
const IOC_DIRSHIFT = IOC_SIZESHIFT + IOC_SIZEBITS;

const IOC_NONE: u32 = 0;
const IOC_WRITE: u32 = 1;
const IOC_READ: u32 = 2;

fn ioc(dir: u32, ioc_type: u32, nr: u32, size: u32) u32 {
    return (dir << IOC_DIRSHIFT) |
        (ioc_type << IOC_TYPESHIFT) |
        (nr << IOC_NRSHIFT) |
        (size << IOC_SIZESHIFT);
}

pub fn IO(nr: u32) u32 {
    return ioc(IOC_NONE, KVMIO, nr, 0);
}

pub fn IOR(nr: u32, comptime T: type) u32 {
    return ioc(IOC_READ, KVMIO, nr, @sizeOf(T));
}

pub fn IOW(nr: u32, comptime T: type) u32 {
    return ioc(IOC_WRITE, KVMIO, nr, @sizeOf(T));
}

pub fn IOWR(nr: u32, comptime T: type) u32 {
    return ioc(IOC_READ | IOC_WRITE, KVMIO, nr, @sizeOf(T));
}

pub const ioctls = struct {
    // System ioctls
    pub const GET_API_VERSION = IO(0x00);
    pub const CREATE_VM = IO(0x01);
    pub const CHECK_EXTENSION = IO(0x03);
    pub const GET_VCPU_MMAP_SIZE = IO(0x04);
    pub const GET_SUPPORTED_CPUID = IOWR(0x05, Cpuid2);

    // VM ioctls
    pub const CREATE_VCPU = IO(0x41);
    pub const SET_USER_MEMORY_REGION = IOW(0x46, UserspaceMemoryRegion);
    pub const SET_TSS_ADDR = IO(0x47);
    pub const SET_IDENTITY_MAP_ADDR = IOW(0x48, u64);
    pub const CREATE_IRQCHIP = IO(0x60);
    pub const IRQ_LINE = IOW(0x61, IrqLevel);
    pub const CREATE_PIT2 = IOW(0x77, PitConfig);

    // vCPU ioctls
    pub const RUN = IO(0x80);
    pub const GET_REGS = IOR(0x81, Regs);
    pub const SET_REGS = IOW(0x82, Regs);
    pub const GET_SREGS = IOR(0x83, Sregs);
    pub const SET_SREGS = IOW(0x84, Sregs);
    pub const GET_MSRS = IOWR(0x88, Msrs);
    pub const SET_MSRS = IOW(0x89, Msrs);
    pub const SET_CPUID2 = IOW(0x90, Cpuid2);
    pub const GET_MP_STATE = IOR(0x98, MpState);
    pub const SET_MP_STATE = IOW(0x99, MpState);
};

pub const MpState = extern struct {
    mp_state: u32 = 0,
};

pub const MpStateValue = enum(u32) {
    runnable = 0,
    uninitialized = 1,
    init_received = 2,
    halted = 3,
    sipi_received = 4,
    _,
};

pub const Cap = enum(usize) {
    irqchip = 0,
    user_memory = 3,
    set_tss_addr = 4,
    mp_state = 14,
    pit2 = 33,
    _,
};

pub const ExitReason = enum(u32) {
    unknown = 0,
    exception = 1,
    io = 2,
    hypercall = 3,
    debug = 4,
    hlt = 5,
    mmio = 6,
    irq_window_open = 7,
    shutdown = 8,
    fail_entry = 9,
    internal_error = 17,
    system_event = 24,
    _,
};

pub const IoDirection = enum(u8) {
    in = 0,
    out = 1,
    _,
};

pub const UserspaceMemoryRegion = extern struct {
    slot: u32,
    flags: u32 = 0,
    guest_phys_addr: u64,
    memory_size: u64,
    userspace_addr: u64,
};

pub const IrqLevel = extern struct {
    irq: u32,
    level: u32,
};

pub const PIT_SPEAKER_DUMMY: u32 = 1;

pub const PitConfig = extern struct {
    flags: u32 = 0,
    pad: [15]u32 = @splat(0),
};

pub const CpuidEntry2 = extern struct {
    function: u32 = 0,
    index: u32 = 0,
    flags: u32 = 0,
    eax: u32 = 0,
    ebx: u32 = 0,
    ecx: u32 = 0,
    edx: u32 = 0,
    padding: [3]u32 = @splat(0),
};

pub const Cpuid2 = extern struct {
    nent: u32 = 0,
    padding: u32 = 0,
    entries: [0]CpuidEntry2 = .{},
};

pub const MAX_CPUID_ENTRIES: usize = 256;

pub const CpuidBuffer = extern struct {
    header: Cpuid2 = .{},
    entries: [MAX_CPUID_ENTRIES]CpuidEntry2 = @splat(.{}),

    pub fn init(nent: u32) CpuidBuffer {
        var buf: CpuidBuffer = .{};
        buf.header.nent = nent;
        return buf;
    }
};

pub const MsrEntry = extern struct {
    index: u32 = 0,
    reserved: u32 = 0,
    data: u64 = 0,
};

pub const Msrs = extern struct {
    nmsrs: u32 = 0,
    pad: u32 = 0,
    entries: [0]MsrEntry = .{},
};

pub const Regs = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rsp: u64 = 0,
    rbp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rip: u64 = 0,
    rflags: u64 = 0x2, // bit 1 is architecturally always 1
};

pub const Segment = extern struct {
    base: u64 = 0,
    limit: u32 = 0,
    selector: u16 = 0,
    type: u8 = 0,
    present: u8 = 0,
    dpl: u8 = 0,
    db: u8 = 0,
    s: u8 = 0,
    l: u8 = 0,
    g: u8 = 0,
    avl: u8 = 0,
    unusable: u8 = 0,
    padding: u8 = 0,
};

pub const Dtable = extern struct {
    base: u64 = 0,
    limit: u16 = 0,
    padding: [3]u16 = .{ 0, 0, 0 },
};

pub const Sregs = extern struct {
    cs: Segment = .{},
    ds: Segment = .{},
    es: Segment = .{},
    fs: Segment = .{},
    gs: Segment = .{},
    ss: Segment = .{},
    tr: Segment = .{},
    ldt: Segment = .{},
    gdt: Dtable = .{},
    idt: Dtable = .{},
    cr0: u64 = 0,
    cr2: u64 = 0,
    cr3: u64 = 0,
    cr4: u64 = 0,
    cr8: u64 = 0,
    efer: u64 = 0,
    apic_base: u64 = 0,
    interrupt_bitmap: [4]u64 = .{ 0, 0, 0, 0 },
};

pub const RunIo = extern struct {
    direction: IoDirection,
    size: u8,
    port: u16,
    count: u32,
    data_offset: u64,
};

pub const RunMmio = extern struct {
    phys_addr: u64,
    data: [8]u8,
    len: u32,
    is_write: u8,
    pad: [3]u8,
};

pub const RunFailEntry = extern struct {
    hardware_entry_failure_reason: u64,
    cpu: u32,
    pad: u32,
};

pub const RunInternal = extern struct {
    suberror: u32,
    ndata: u32,
    data: [16]u64,
};

pub const RunExitUnion = extern union {
    io: RunIo,
    mmio: RunMmio,
    fail_entry: RunFailEntry,
    internal: RunInternal,
    padding: [256]u8,
};

pub const Run = extern struct {
    request_interrupt_window: u8,
    immediate_exit: u8,
    padding1: [6]u8,
    exit_reason: ExitReason,
    ready_for_interrupt_injection: u8,
    if_flag: u8,
    flags: u16,
    cr8: u64,
    apic_base: u64,
    exit: RunExitUnion,
    // Remaining sync_regs / padding bytes follow in the kernel-mapped page.
};

pub const KvmError = error{
    PermissionDenied,
    DeviceNotFound,
    UnsupportedApiVersion,
    Interrupted,
    Again,
    IoctlFailed,
    MmapFailed,
    UnexpectedErrno,
};

fn checkSyscall(rc: usize) KvmError!usize {
    const err = linux.errno(rc);
    return switch (err) {
        .SUCCESS => rc,
        .ACCES, .PERM => error.PermissionDenied,
        .NOENT, .NODEV => error.DeviceNotFound,
        .INTR => error.Interrupted,
        .AGAIN => error.Again,
        .NOMEM => error.MmapFailed,
        else => error.IoctlFailed,
    };
}

pub fn ioctlChecked(fd: linux.fd_t, request: u32, arg: usize) KvmError!usize {
    const rc = linux.ioctl(fd, request, arg);
    const err = linux.errno(rc);
    if (err != .SUCCESS and err != .INTR and err != .AGAIN) {
        std.debug.print(
            "[kvm] ioctl 0x{x} failed: errno={s} ({d})\n",
            .{ request, @tagName(err), @backingInt(err) },
        );
    }
    return checkSyscall(rc);
}

pub fn mmapAnon(size: usize) KvmError![]align(std.heap.page_size_min) u8 {
    const rc = linux.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    const addr = checkSyscall(rc) catch return error.MmapFailed;
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
    return ptr[0..size];
}

pub fn mmapShared(fd: linux.fd_t, size: usize) KvmError![]align(std.heap.page_size_min) u8 {
    const rc = linux.mmap(
        null,
        size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        fd,
        0,
    );
    const addr = checkSyscall(rc) catch return error.MmapFailed;
    const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
    return ptr[0..size];
}

pub fn munmapRegion(region: []align(std.heap.page_size_min) u8) void {
    _ = linux.munmap(region.ptr, region.len);
}

pub const Kvm = struct {
    fd: linux.fd_t,

    pub fn open() KvmError!Kvm {
        const rc = linux.open("/dev/kvm", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        const fd_usize = try checkSyscall(rc);
        const kvm = Kvm{ .fd = @intCast(fd_usize) };
        errdefer kvm.close();

        const ver = try kvm.getApiVersion();
        if (ver != API_VERSION) return error.UnsupportedApiVersion;
        return kvm;
    }

    pub fn close(self: Kvm) void {
        _ = linux.close(self.fd);
    }

    pub fn getApiVersion(self: Kvm) KvmError!usize {
        return ioctlChecked(self.fd, ioctls.GET_API_VERSION, 0);
    }

    pub fn checkExtension(self: Kvm, cap: Cap) KvmError!usize {
        return ioctlChecked(self.fd, ioctls.CHECK_EXTENSION, @backingInt(cap));
    }

    pub fn getVcpuMmapSize(self: Kvm) KvmError!usize {
        return ioctlChecked(self.fd, ioctls.GET_VCPU_MMAP_SIZE, 0);
    }

    pub fn getSupportedCpuid(self: Kvm, buf: *CpuidBuffer) KvmError!usize {
        buf.header.nent = MAX_CPUID_ENTRIES;
        _ = try ioctlChecked(self.fd, ioctls.GET_SUPPORTED_CPUID, @intFromPtr(buf));
        return buf.header.nent;
    }

    pub fn createVm(self: Kvm) KvmError!Vm {
        const fd_usize = try ioctlChecked(self.fd, ioctls.CREATE_VM, 0);
        return .{
            .fd = @intCast(fd_usize),
            .kvm = self,
        };
    }
};

pub const Vm = struct {
    fd: linux.fd_t,
    kvm: Kvm,

    pub fn close(self: Vm) void {
        _ = linux.close(self.fd);
    }

    pub fn setUserMemoryRegion(self: Vm, region: UserspaceMemoryRegion) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_USER_MEMORY_REGION, @intFromPtr(&region));
    }

    pub fn setTssAddr(self: Vm, addr: u64) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_TSS_ADDR, @intCast(addr));
    }

    pub fn setIdentityMapAddr(self: Vm, addr: u64) KvmError!void {
        var val = addr;
        _ = try ioctlChecked(self.fd, ioctls.SET_IDENTITY_MAP_ADDR, @intFromPtr(&val));
    }

    pub fn createIrqchip(self: Vm) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.CREATE_IRQCHIP, 0);
    }

    pub fn createPit2(self: Vm, cfg: PitConfig) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.CREATE_PIT2, @intFromPtr(&cfg));
    }

    pub fn setIrqLine(self: Vm, irq: u32, level: u32) KvmError!void {
        const req: IrqLevel = .{ .irq = irq, .level = level };
        _ = try ioctlChecked(self.fd, ioctls.IRQ_LINE, @intFromPtr(&req));
    }

    pub fn createVcpu(self: Vm, id: u32) KvmError!Vcpu {
        const mmap_size = try self.kvm.getVcpuMmapSize();
        const fd_usize = try ioctlChecked(self.fd, ioctls.CREATE_VCPU, id);
        const fd: linux.fd_t = @intCast(fd_usize);
        errdefer _ = linux.close(fd);

        const mapped = try mmapShared(fd, mmap_size);
        return .{
            .fd = fd,
            .run_region = mapped,
        };
    }
};

pub const Vcpu = struct {
    fd: linux.fd_t,
    run_region: []align(std.heap.page_size_min) u8,

    pub fn close(self: Vcpu) void {
        munmapRegion(self.run_region);
        _ = linux.close(self.fd);
    }

    pub fn runState(self: Vcpu) *Run {
        return @ptrCast(@alignCast(self.run_region.ptr));
    }

    pub fn ioData(self: Vcpu, io: RunIo) []u8 {
        const start: usize = @intCast(io.data_offset);
        const len: usize = @as(usize, io.size) * @as(usize, io.count);
        return self.run_region[start .. start + len];
    }

    pub fn run(self: Vcpu) KvmError!*Run {
        _ = try ioctlChecked(self.fd, ioctls.RUN, 0);
        return self.runState();
    }

    pub fn getRegs(self: Vcpu) KvmError!Regs {
        var regs: Regs = .{};
        _ = try ioctlChecked(self.fd, ioctls.GET_REGS, @intFromPtr(&regs));
        return regs;
    }

    pub fn setRegs(self: Vcpu, regs: Regs) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_REGS, @intFromPtr(&regs));
    }

    pub fn getSregs(self: Vcpu) KvmError!Sregs {
        var sregs: Sregs = .{};
        _ = try ioctlChecked(self.fd, ioctls.GET_SREGS, @intFromPtr(&sregs));
        return sregs;
    }

    pub fn setSregs(self: Vcpu, sregs: Sregs) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_SREGS, @intFromPtr(&sregs));
    }

    pub fn setCpuid2(self: Vcpu, buf: *const CpuidBuffer) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_CPUID2, @intFromPtr(buf));
    }

    pub fn getMpState(self: Vcpu) KvmError!MpState {
        var state: MpState = .{};
        _ = try ioctlChecked(self.fd, ioctls.GET_MP_STATE, @intFromPtr(&state));
        return state;
    }

    pub fn setMpState(self: Vcpu, state: MpState) KvmError!void {
        _ = try ioctlChecked(self.fd, ioctls.SET_MP_STATE, @intFromPtr(&state));
    }
};

// Compile-time + test ABI verification against host /usr/include/linux/kvm.h.
test "KVM ioctl numbers match host linux/kvm.h" {
    try std.testing.expectEqual(@as(u32, 0x0000ae00), ioctls.GET_API_VERSION);
    try std.testing.expectEqual(@as(u32, 0x0000ae01), ioctls.CREATE_VM);
    try std.testing.expectEqual(@as(u32, 0x0000ae03), ioctls.CHECK_EXTENSION);
    try std.testing.expectEqual(@as(u32, 0x0000ae04), ioctls.GET_VCPU_MMAP_SIZE);
    try std.testing.expectEqual(@as(u32, 0x0000ae41), ioctls.CREATE_VCPU);
    try std.testing.expectEqual(@as(u32, 0x4020ae46), ioctls.SET_USER_MEMORY_REGION);
    try std.testing.expectEqual(@as(u32, 0x0000ae47), ioctls.SET_TSS_ADDR);
    try std.testing.expectEqual(@as(u32, 0x4008ae48), ioctls.SET_IDENTITY_MAP_ADDR);
    try std.testing.expectEqual(@as(u32, 0x0000ae60), ioctls.CREATE_IRQCHIP);
    try std.testing.expectEqual(@as(u32, 0x4008ae61), ioctls.IRQ_LINE);
    try std.testing.expectEqual(@as(u32, 0x4040ae77), ioctls.CREATE_PIT2);
    try std.testing.expectEqual(@as(u32, 0x0000ae80), ioctls.RUN);
    try std.testing.expectEqual(@as(u32, 0x8090ae81), ioctls.GET_REGS);
    try std.testing.expectEqual(@as(u32, 0x4090ae82), ioctls.SET_REGS);
    try std.testing.expectEqual(@as(u32, 0x8138ae83), ioctls.GET_SREGS);
    try std.testing.expectEqual(@as(u32, 0x4138ae84), ioctls.SET_SREGS);
    try std.testing.expectEqual(@as(u32, 0xc008ae05), ioctls.GET_SUPPORTED_CPUID);
    try std.testing.expectEqual(@as(u32, 0x4008ae90), ioctls.SET_CPUID2);
    try std.testing.expectEqual(@as(u32, 0xc008ae88), ioctls.GET_MSRS);
    try std.testing.expectEqual(@as(u32, 0x4008ae89), ioctls.SET_MSRS);
    try std.testing.expectEqual(@as(u32, 0x8004ae98), ioctls.GET_MP_STATE);
    try std.testing.expectEqual(@as(u32, 0x4004ae99), ioctls.SET_MP_STATE);
}

test "KVM struct sizes and offsets match host linux/kvm.h" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(UserspaceMemoryRegion));
    try std.testing.expectEqual(@as(usize, 144), @sizeOf(Regs));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Segment));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Dtable));
    try std.testing.expectEqual(@as(usize, 312), @sizeOf(Sregs));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(PitConfig));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(CpuidEntry2));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Cpuid2));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(MsrEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Msrs));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(IrqLevel));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(MpState));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(CpuidBuffer, "entries"));

    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Run, "exit_reason"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Run, "cr8"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Run, "apic_base"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Run, "exit"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(RunIo, "direction"));
    try std.testing.expectEqual(@as(usize, 1), @offsetOf(RunIo, "size"));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(RunIo, "port"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(RunIo, "count"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(RunIo, "data_offset"));

    try std.testing.expectEqual(@as(usize, 224), @offsetOf(Sregs, "cr0"));
    try std.testing.expectEqual(@as(usize, 240), @offsetOf(Sregs, "cr3"));
    try std.testing.expectEqual(@as(usize, 248), @offsetOf(Sregs, "cr4"));
    try std.testing.expectEqual(@as(usize, 264), @offsetOf(Sregs, "efer"));
    try std.testing.expectEqual(@as(usize, 280), @offsetOf(Sregs, "interrupt_bitmap"));
}

test "KVM MP state constants match host linux/kvm.h" {
    try std.testing.expectEqual(@as(u32, 0), @backingInt(MpStateValue.runnable));
    try std.testing.expectEqual(@as(u32, 1), @backingInt(MpStateValue.uninitialized));
    try std.testing.expectEqual(@as(u32, 2), @backingInt(MpStateValue.init_received));
    try std.testing.expectEqual(@as(u32, 3), @backingInt(MpStateValue.halted));
    try std.testing.expectEqual(@as(u32, 4), @backingInt(MpStateValue.sipi_received));
    try std.testing.expectEqual(@as(usize, 14), @backingInt(Cap.mp_state));
}

test "checkSyscall maps EINTR to error.Interrupted and EAGAIN to error.Again" {
    const eintr_rc: usize = @bitCast(-@as(isize, @intCast(@backingInt(linux.E.INTR))));
    try std.testing.expectError(error.Interrupted, checkSyscall(eintr_rc));

    const eagain_rc: usize = @bitCast(-@as(isize, @intCast(@backingInt(linux.E.AGAIN))));
    try std.testing.expectError(error.Again, checkSyscall(eagain_rc));

    const eacces_rc: usize = @bitCast(-@as(isize, @intCast(@backingInt(linux.E.ACCES))));
    try std.testing.expectError(error.PermissionDenied, checkSyscall(eacces_rc));

    try std.testing.expectEqual(@as(usize, 42), try checkSyscall(42));
}
