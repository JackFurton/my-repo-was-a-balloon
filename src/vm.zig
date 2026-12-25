//! MicroVM orchestration: guest memory, irqchip/PIT2, CPUID, ELF/Linux loaders, and KVM_RUN loop.

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const elf = @import("elf.zig");
const linux_boot = @import("linux_boot.zig");
const serial_mod = @import("serial.zig");
const x86_64 = @import("x86_64.zig");
const virtio_queue = @import("virtio/queue.zig");
const virtio_mmio = @import("virtio/mmio.zig");
const virtio_balloon = @import("virtio/balloon.zig");
const virtio_blk = @import("virtio/blk.zig");
const virtio_rng = @import("virtio/rng.zig");
const virtio_net = @import("virtio/net.zig");
const control_mod = @import("control.zig");
const snapshot_mod = @import("snapshot.zig");
const snapshot_v2 = @import("snapshot_v2.zig");
const limine_mod = @import("limine.zig");
const seccomp_mod = @import("seccomp.zig");
const acpi_mod = @import("acpi.zig");
const hpet_mod = @import("hpet.zig");
const termios_mod = @import("termios.zig");
const mptable_mod = @import("mptable.zig");
const irqfd_mod = @import("irqfd.zig");

pub const BALLOON_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR;
pub const BALLOON_IRQ: u32 = 5;
pub const BLK_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + virtio_mmio.MMIO_STRIDE;
pub const BLK_IRQ: u32 = 6;
pub const RNG_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + 2 * virtio_mmio.MMIO_STRIDE;
pub const RNG_IRQ: u32 = 7;
pub const NET_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + 3 * virtio_mmio.MMIO_STRIDE;
pub const NET_IRQ: u32 = 8;

const PAGES_PER_MIB: u32 = (1024 * 1024) / 4096;

const MSR_IA32_TSC: u32 = 0x0000_0010;
const MSR_IA32_APIC_BASE: u32 = 0x0000_001b;
const MSR_IA32_TSC_DEADLINE: u32 = 0x0000_06e0;
const MSR_KVM_WALL_CLOCK_NEW: u32 = 0x4b56_4d00;
const MSR_KVM_SYSTEM_TIME_NEW: u32 = 0x4b56_4d01;

// Keep IA32_TSC before IA32_TSC_DEADLINE and MSR_KVM_SYSTEM_TIME_NEW.
const SAVED_MSR_INDICES = [_]u32{
    MSR_IA32_TSC,
    MSR_IA32_APIC_BASE,
    0x0000_0174, // IA32_SYSENTER_CS
    0x0000_0175, // IA32_SYSENTER_ESP
    0x0000_0176, // IA32_SYSENTER_EIP
    0x0000_01a0, // IA32_MISC_ENABLE
    0x0000_0277, // IA32_PAT
    MSR_IA32_TSC_DEADLINE,
    0xc000_0080, // IA32_EFER
    0xc000_0081, // IA32_STAR
    0xc000_0082, // IA32_LSTAR
    0xc000_0083, // IA32_CSTAR
    0xc000_0084, // IA32_FMASK
    0xc000_0102, // IA32_KERNEL_GS_BASE
    0xc000_0103, // IA32_TSC_AUX
    MSR_KVM_WALL_CLOCK_NEW,
    MSR_KVM_SYSTEM_TIME_NEW,
};
const MAX_LOAD_MSRS: usize = 64;

const SingleMsrBuf = extern struct {
    header: kvm.Msrs = .{ .nmsrs = 1, .pad = 0 },
    entry: kvm.MsrEntry = .{},
};

comptime {
    if (@sizeOf(SingleMsrBuf) != 24) @compileError("SingleMsrBuf must be 24 bytes");
    if (@offsetOf(SingleMsrBuf, "entry") != 8) @compileError("SingleMsrBuf.entry offset mismatch");
}

fn monotonicNs() u64 {
    var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    const sec: u64 = if (ts.sec > 0) @intCast(ts.sec) else 0;
    const nsec: u64 = if (ts.nsec > 0) @intCast(ts.nsec) else 0;
    return sec *| std.time.ns_per_s +| nsec;
}

fn captureGuestMsrs(vcpu: kvm.Vcpu, out: []kvm.MsrEntry) usize {
    var count: usize = 0;
    for (SAVED_MSR_INDICES) |idx| {
        if (count >= out.len) break;
        var buf: SingleMsrBuf = .{
            .header = .{ .nmsrs = 1, .pad = 0 },
            .entry = .{ .index = idx, .reserved = 0, .data = 0 },
        };
        const rc = linux.ioctl(vcpu.fd, kvm.ioctls.GET_MSRS, @intFromPtr(&buf));
        if (linux.errno(rc) == .SUCCESS and rc == 1) {
            out[count] = buf.entry;
            count += 1;
        }
    }
    return count;
}

const MsrRestoreStats = struct {
    set_ok: usize = 0,
    set_fail: usize = 0,
    skipped: usize = 0,
};

fn restoreGuestMsrs(vcpu: kvm.Vcpu, msrs: []const kvm.MsrEntry, trace: bool) MsrRestoreStats {
    var stats: MsrRestoreStats = .{};
    for (msrs) |entry| {
        // sregs.apic_base is restored before KVM_SET_LAPIC; avoid overwriting it afterwards.
        if (entry.index == MSR_IA32_APIC_BASE) {
            stats.skipped += 1;
            continue;
        }
        var buf: SingleMsrBuf = .{
            .header = .{ .nmsrs = 1, .pad = 0 },
            .entry = .{ .index = entry.index, .reserved = 0, .data = entry.data },
        };
        const rc = linux.ioctl(vcpu.fd, kvm.ioctls.SET_MSRS, @intFromPtr(&buf));
        const err = linux.errno(rc);
        if (err == .SUCCESS and rc == 1) {
            stats.set_ok += 1;
        } else {
            stats.set_fail += 1;
            if (trace) {
                std.debug.print(
                    "[trace-resume] msr set fail idx=0x{x} val=0x{x} rc={d} errno={s}\n",
                    .{ entry.index, entry.data, rc, @tagName(err) },
                );
            }
        }
    }
    return stats;
}

fn mpStateLabel(mp_state: u32) []const u8 {
    return switch (@as(kvm.MpStateValue, @fromBackingInt(@intCast(mp_state)))) {
        .runnable => "runnable",
        .uninitialized => "uninitialized",
        .init_received => "init_received",
        .halted => "halted",
        .sipi_received => "sipi_received",
        _ => "unknown",
    };
}

fn formatMpState(vcpu: kvm.Vcpu, buf: *[32]u8) []const u8 {
    const mp = vcpu.getMpState() catch |err| {
        return std.fmt.bufPrint(buf, "err({s})", .{@errorName(err)}) catch "err";
    };
    return std.fmt.bufPrint(buf, "{d}({s})", .{ mp.mp_state, mpStateLabel(mp.mp_state) }) catch "fmt_err";
}

pub const BootMode = enum {
    long64,
    real16,
};

pub const RunStats = struct {
    exit_reason: kvm.ExitReason,
    io_exits: usize = 0,
    mmio_exits: usize = 0,
    serial_bytes: usize = 0,
    final_rip: u64 = 0,
    final_rax: u64 = 0,
};

pub const VmError = kvm.KvmError || elf.ElfError || linux_boot.BootError || acpi_mod.AcpiError || mptable_mod.MpError;

pub const IoWakeState = struct {
    io_ready: bool = false,
    io_stop: bool = false,
    stdin_eof: bool = false,
    stdin_paused: bool = false,
    tap_closed: bool = false,
    tap_paused: bool = false,
    pid: linux.pid_t = 0,
    vcpu_tid: linux.pid_t = 0,

    pub fn reset(self: *IoWakeState, pid: linux.pid_t, vcpu_tid: linux.pid_t) void {
        @atomicStore(bool, &self.io_ready, false, .seq_cst);
        @atomicStore(bool, &self.io_stop, false, .seq_cst);
        @atomicStore(bool, &self.stdin_eof, false, .seq_cst);
        @atomicStore(bool, &self.stdin_paused, false, .seq_cst);
        @atomicStore(bool, &self.tap_closed, false, .seq_cst);
        @atomicStore(bool, &self.tap_paused, false, .seq_cst);
        @atomicStore(linux.pid_t, &self.pid, pid, .release);
        @atomicStore(linux.pid_t, &self.vcpu_tid, vcpu_tid, .release);
    }

    pub fn requestWake(self: *IoWakeState, immediate_exit: *u8) void {
        @atomicStore(bool, &self.io_ready, true, .seq_cst);
        @atomicStore(u8, immediate_exit, 1, .seq_cst);
        const pid = @atomicLoad(linux.pid_t, &self.pid, .acquire);
        const tid = @atomicLoad(linux.pid_t, &self.vcpu_tid, .acquire);
        if (pid > 0 and tid > 0) {
            _ = linux.tgkill(pid, tid, .USR1);
        }
    }

    pub fn consumeReady(self: *IoWakeState) bool {
        return @atomicRmw(bool, &self.io_ready, .Xchg, false, .seq_cst);
    }

    pub fn isReady(self: *IoWakeState) bool {
        return @atomicLoad(bool, &self.io_ready, .seq_cst);
    }
};

const PollerAction = enum {
    none,
    wake,
    stdin_closed,
};

fn classifyStdinRevents(revents: i16) PollerAction {
    if (revents & linux.POLL.IN != 0) return .wake;
    if (revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) return .stdin_closed;
    return .none;
}

fn rxQueueCanAccept(q: *const virtio_queue.Queue, guest_mem: []const u8) bool {
    if (!q.ready or q.size == 0) return false;
    const addr = std.math.add(u64, q.avail_addr, 2) catch return false;
    const end = std.math.add(u64, addr, 2) catch return false;
    if (end > guest_mem.len) return false;
    const off: usize = @intCast(addr);
    const avail_idx = std.mem.readInt(u16, guest_mem[off..][0..2], .little);
    return avail_idx != q.next_avail;
}

/// KVM_CPUID_FLAG_SIGNIFCANT_INDEX from `/usr/include/asm/kvm.h` (typo in UAPI name).
pub const KVM_CPUID_FLAG_SIGNIFCANT_INDEX: u32 = 1 << 0;

fn topologyShift(count: u32) u32 {
    if (count <= 1) return 0;
    return 32 - @clz(count - 1);
}

/// Patches x86 CPUID topology leaves (`0x1`, `0x4`, `0xB`, `0x1F`) for a guest vCPU.
/// Ensures both BSP (`vcpu_id = 0`) and APs (`vcpu_id = 1..cpu_count-1`) report
/// consistent logical CPU counts, cores per package, HTT flag, initial APIC ID,
/// and x2APIC ID.
pub fn patchCpuidTopology(entries: []kvm.CpuidEntry2, vcpu_id: u32, cpu_count: u32) void {
    const capped_count: u32 = @max(@min(cpu_count, 255), 1);
    const apic_id: u32 = vcpu_id & 0xFF;
    const next_shift = topologyShift(capped_count);
    const max_cores_m1: u32 = @min(capped_count - 1, 0x3F);

    for (entries) |*e| {
        switch (e.function) {
            0x1 => {
                // EBX[31:24] = initial APIC ID, EBX[23:16] = logical processor count.
                e.ebx = (e.ebx & 0x0000_FFFF) | (capped_count << 16) | (apic_id << 24);
                // EDX[28] = HTT (must be set when cpu_count > 1 so guests read EBX[23:16]).
                if (capped_count > 1) {
                    e.edx |= (@as(u32, 1) << 28);
                } else {
                    e.edx &= ~(@as(u32, 1) << 28);
                }
            },
            0x4 => {
                // For valid cache subleaves (EAX[4:0] != 0), EAX[31:26] = max cores per package - 1.
                if ((e.eax & 0x1F) != 0) {
                    e.eax = (e.eax & 0x03FF_FFFF) | (max_cores_m1 << 26);
                }
            },
            0xB, 0x1F => {
                // EDX = x2APIC ID of the current logical processor on every subleaf.
                e.edx = vcpu_id;
                const level_type = (e.ecx >> 8) & 0xFF;
                if (level_type == 0) {
                    // Invalid / terminator subleaf: zero shift and processor count.
                    e.eax = 0;
                    e.ebx = 0;
                } else if (level_type == 1) {
                    // SMT level: 1 thread per core.
                    e.eax = 0;
                    e.ebx = 1;
                } else {
                    // Core / higher level: report all guest logical CPUs.
                    e.eax = next_shift;
                    e.ebx = capped_count;
                }
            },
            else => {},
        }
    }
}

/// Guarantees that leaf `0xB` subleaves `0` (SMT), `1` (Core), and `2` (Invalid)
/// exist and are valid in `cpuid`, synthesizing missing entries up to
/// `kvm.MAX_CPUID_ENTRIES` and updating `cpuid.header.nent`. When `cpu_count > 1`,
/// also ensures leaf `0x0` `EAX >= 0xB` so guests enumerate extended topology
/// instead of falling back to legacy `detect_ht_early()`.
/// Returns `true` if any `0xB` subleaf was synthesized or repaired.
pub fn ensureCpuidLeaf0b(cpuid: *kvm.CpuidBuffer, vcpu_id: u32, cpu_count: u32) bool {
    const capped_count: u32 = @max(@min(cpu_count, 255), 1);
    const next_shift = topologyShift(capped_count);
    var nent: usize = @min(cpuid.header.nent, kvm.MAX_CPUID_ENTRIES);

    const desired = [3]kvm.CpuidEntry2{
        .{
            .function = 0xB,
            .index = 0,
            .flags = KVM_CPUID_FLAG_SIGNIFCANT_INDEX,
            .eax = 0,
            .ebx = 1,
            .ecx = 0x0100,
            .edx = vcpu_id,
        },
        .{
            .function = 0xB,
            .index = 1,
            .flags = KVM_CPUID_FLAG_SIGNIFCANT_INDEX,
            .eax = next_shift,
            .ebx = capped_count,
            .ecx = 0x0201,
            .edx = vcpu_id,
        },
        .{
            .function = 0xB,
            .index = 2,
            .flags = KVM_CPUID_FLAG_SIGNIFCANT_INDEX,
            .eax = 0,
            .ebx = 0,
            .ecx = 0x0002,
            .edx = vcpu_id,
        },
    };

    var present: [3]bool = .{ false, false, false };
    var synthesized = false;

    for (cpuid.entries[0..nent]) |*e| {
        if (e.function == 0xB and e.index < 3) {
            const idx: usize = @intCast(e.index);
            present[idx] = true;
            // Repair an invalid/terminator level_type on subleaf 0 or 1 so Linux
            // never falls back to detect_ht_early() and misclassifies APs as SMT siblings.
            if (idx < 2 and ((e.ecx >> 8) & 0xFF) == 0) {
                e.* = desired[idx];
                synthesized = true;
            }
        }
    }

    for (desired, 0..) |entry, idx| {
        if (!present[idx] and nent < kvm.MAX_CPUID_ENTRIES) {
            cpuid.entries[nent] = entry;
            nent += 1;
            synthesized = true;
        }
    }

    cpuid.header.nent = @intCast(nent);

    if (capped_count > 1) {
        for (cpuid.entries[0..nent]) |*e| {
            if (e.function == 0x0 and e.eax < 0xB) {
                e.eax = 0xB;
            }
        }
    }

    return synthesized;
}

const SpinLock = struct {
    state: u8 = 0,

    fn lock(self: *SpinLock) void {
        while (@cmpxchgWeak(u8, &self.state, 0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        @atomicStore(u8, &self.state, 0, .release);
    }
};

const AsyncVirtio = struct {
    blk_kick_fd: linux.fd_t = -1,
    blk_irq_fd: linux.fd_t = -1,
    net_rx_kick_fd: linux.fd_t = -1,
    net_tx_kick_fd: linux.fd_t = -1,
    net_irq_fd: linux.fd_t = -1,
    stop_fd: linux.fd_t = -1,

    fn blkIoEvent(self: AsyncVirtio) irqfd_mod.IoEventFd {
        return .{
            .datamatch = 0,
            .addr = BLK_MMIO_ADDR + virtio_mmio.REG_QUEUE_NOTIFY,
            .len = 4,
            .fd = self.blk_kick_fd,
            .flags = irqfd_mod.KVM_IOEVENTFD_FLAG_DATAMATCH,
        };
    }

    fn netRxIoEvent(self: AsyncVirtio) irqfd_mod.IoEventFd {
        return .{
            .datamatch = virtio_net.NetDevice.QUEUE_RX,
            .addr = NET_MMIO_ADDR + virtio_mmio.REG_QUEUE_NOTIFY,
            .len = 4,
            .fd = self.net_rx_kick_fd,
            .flags = irqfd_mod.KVM_IOEVENTFD_FLAG_DATAMATCH,
        };
    }

    fn netTxIoEvent(self: AsyncVirtio) irqfd_mod.IoEventFd {
        return .{
            .datamatch = virtio_net.NetDevice.QUEUE_TX,
            .addr = NET_MMIO_ADDR + virtio_mmio.REG_QUEUE_NOTIFY,
            .len = 4,
            .fd = self.net_tx_kick_fd,
            .flags = irqfd_mod.KVM_IOEVENTFD_FLAG_DATAMATCH,
        };
    }

    fn blkIrqFd(self: AsyncVirtio) irqfd_mod.IrqFd {
        return .{
            .fd = @intCast(self.blk_irq_fd),
            .gsi = BLK_IRQ,
            .flags = 0,
        };
    }

    fn netIrqFd(self: AsyncVirtio) irqfd_mod.IrqFd {
        return .{
            .fd = @intCast(self.net_irq_fd),
            .gsi = NET_IRQ,
            .flags = 0,
        };
    }

    fn setup(vm_fd: linux.fd_t) !AsyncVirtio {
        const flags = irqfd_mod.EFD_NONBLOCK | irqfd_mod.EFD_CLOEXEC;
        var self: AsyncVirtio = .{};

        self.blk_kick_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.blk_kick_fd);
        self.blk_irq_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.blk_irq_fd);
        self.net_rx_kick_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.net_rx_kick_fd);
        self.net_tx_kick_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.net_tx_kick_fd);
        self.net_irq_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.net_irq_fd);
        self.stop_fd = try irqfd_mod.eventfd2(0, flags);
        errdefer irqfd_mod.close(self.stop_fd);

        try irqfd_mod.registerIrqFd(vm_fd, self.blkIrqFd());
        errdefer irqfd_mod.unregisterIrqFd(vm_fd, self.blkIrqFd()) catch {};
        try irqfd_mod.registerIrqFd(vm_fd, self.netIrqFd());
        errdefer irqfd_mod.unregisterIrqFd(vm_fd, self.netIrqFd()) catch {};
        try irqfd_mod.registerIoEventFd(vm_fd, self.blkIoEvent());
        errdefer irqfd_mod.unregisterIoEventFd(vm_fd, self.blkIoEvent()) catch {};
        try irqfd_mod.registerIoEventFd(vm_fd, self.netRxIoEvent());
        errdefer irqfd_mod.unregisterIoEventFd(vm_fd, self.netRxIoEvent()) catch {};
        try irqfd_mod.registerIoEventFd(vm_fd, self.netTxIoEvent());
        errdefer irqfd_mod.unregisterIoEventFd(vm_fd, self.netTxIoEvent()) catch {};

        return self;
    }

    fn teardown(self: *AsyncVirtio, vm_fd: linux.fd_t) void {
        if (self.net_tx_kick_fd >= 0) irqfd_mod.unregisterIoEventFd(vm_fd, self.netTxIoEvent()) catch {};
        if (self.net_rx_kick_fd >= 0) irqfd_mod.unregisterIoEventFd(vm_fd, self.netRxIoEvent()) catch {};
        if (self.blk_kick_fd >= 0) irqfd_mod.unregisterIoEventFd(vm_fd, self.blkIoEvent()) catch {};
        if (self.net_irq_fd >= 0) irqfd_mod.unregisterIrqFd(vm_fd, self.netIrqFd()) catch {};
        if (self.blk_irq_fd >= 0) irqfd_mod.unregisterIrqFd(vm_fd, self.blkIrqFd()) catch {};

        inline for (.{
            &self.blk_kick_fd,
            &self.blk_irq_fd,
            &self.net_rx_kick_fd,
            &self.net_tx_kick_fd,
            &self.net_irq_fd,
            &self.stop_fd,
        }) |fd_ptr| {
            if (fd_ptr.* >= 0) {
                irqfd_mod.close(fd_ptr.*);
                fd_ptr.* = -1;
            }
        }
    }
};

fn serviceAsyncKick(
    comptime Device: type,
    mmio: *virtio_mmio.MmioTransport(Device),
    dev: *Device,
    queue_idx: u32,
    guest_mem: []u8,
    io_lock: *SpinLock,
    kick_fd: linux.fd_t,
    irq_fd: linux.fd_t,
    wake_tap_rx: ?*IoWakeState,
) bool {
    _ = irqfd_mod.drain(kick_fd) catch return false;

    io_lock.lock();
    mmio.device = dev;
    const completed = mmio.device.handleQueue(queue_idx, &mmio.queues[queue_idx], guest_mem);
    if (completed) {
        mmio.interrupt_status |= virtio_mmio.INT_VRING;
    }
    if (wake_tap_rx) |io_state| {
        if (@atomicLoad(bool, &io_state.tap_paused, .acquire) and
            rxQueueCanAccept(&mmio.queues[queue_idx], guest_mem))
        {
            @atomicStore(bool, &io_state.tap_paused, false, .release);
            @atomicStore(bool, &io_state.io_ready, true, .seq_cst);
        }
    }
    io_lock.unlock();

    if (completed) {
        irqfd_mod.signal(irq_fd, 1) catch {};
    }
    return completed;
}

const IoAction = enum {
    none,
    poweroff,
    reset,
};

fn sigusr1Handler(_: linux.SIG) callconv(.c) void {}

const StdoutSink = struct {
    pub fn writeByte(_: *@This(), byte: u8) void {
        var b = [1]u8{byte};
        _ = linux.write(linux.STDOUT_FILENO, &b, 1);
    }
};

pub const GuestMemory = struct {
    bytes: []align(std.heap.page_size_min) u8,

    pub fn init(size_bytes: usize) kvm.KvmError!GuestMemory {
        const mem = try kvm.mmapAnon(size_bytes);
        return .{ .bytes = mem };
    }

    pub fn deinit(self: GuestMemory) void {
        kvm.munmapRegion(self.bytes);
    }

    pub fn load(self: GuestMemory, guest_addr: u64, payload: []const u8) void {
        const start: usize = @intCast(guest_addr);
        @memcpy(self.bytes[start .. start + payload.len], payload);
    }
};

pub const MicroVm = struct {
    kvm_handle: kvm.Kvm,
    vm: kvm.Vm,
    vcpu: kvm.Vcpu,
    mem: GuestMemory,
    serial: serial_mod.Serial = .{},
    hpet: hpet_mod.Hpet = .{},
    balloon: virtio_balloon.BalloonDevice = .{},
    balloon_mmio: virtio_mmio.MmioTransport(virtio_balloon.BalloonDevice) = undefined,
    blk: virtio_blk.BlkDevice = .{},
    blk_mmio: virtio_mmio.MmioTransport(virtio_blk.BlkDevice) = undefined,
    rng: virtio_rng.RngDevice = .{},
    rng_mmio: virtio_mmio.MmioTransport(virtio_rng.RngDevice) = undefined,
    net: virtio_net.NetDevice = .{},
    net_mmio: virtio_mmio.MmioTransport(virtio_net.NetDevice) = undefined,
    disk_fd: ?linux.fd_t = null,
    control: ?control_mod.ControlServer = null,
    quit_requested: bool = false,
    io_state: IoWakeState = .{},
    has_irqchip: bool = false,
    interactive_serial: bool = false,
    trace_resume: bool = false,
    trace_active: bool = false,
    trace_stdin_count: usize = 0,
    trace_irq_count: usize = 0,
    trace_com1_count: usize = 0,
    trace_run_err_count: usize = 0,
    escape_state: termios_mod.EscapeState = .{},
    enable_jail: bool = false,
    async_virtio: bool = false,
    cpu_count: u32 = 1,
    bsp_cpuid_applied: bool = false,
    io_lock: SpinLock = .{},

    pub fn init(mem_size_bytes: usize, enable_irqchip: bool) kvm.KvmError!MicroVm {
        const k = try kvm.Kvm.open();
        errdefer k.close();

        const vm = try k.createVm();
        errdefer vm.close();

        if (enable_irqchip) {
            try vm.setTssAddr(linux_boot.TSS_ADDR);
            try vm.setIdentityMapAddr(linux_boot.IDENTITY_MAP_ADDR);
            try vm.createIrqchip();
            try vm.createPit2(.{ .flags = kvm.PIT_SPEAKER_DUMMY });
        }

        const mem = try GuestMemory.init(mem_size_bytes);
        errdefer mem.deinit();

        try vm.setUserMemoryRegion(.{
            .slot = 0,
            .flags = 0,
            .guest_phys_addr = 0,
            .memory_size = mem.bytes.len,
            .userspace_addr = @intFromPtr(mem.bytes.ptr),
        });

        const vcpu = try vm.createVcpu(0);
        errdefer vcpu.close();

        var self: MicroVm = .{
            .kvm_handle = k,
            .vm = vm,
            .vcpu = vcpu,
            .mem = mem,
            .has_irqchip = enable_irqchip,
        };
        self.balloon_mmio = virtio_mmio.MmioTransport(virtio_balloon.BalloonDevice).init(
            &self.balloon,
            BALLOON_MMIO_ADDR,
            BALLOON_IRQ,
        );
        self.blk_mmio = virtio_mmio.MmioTransport(virtio_blk.BlkDevice).init(
            &self.blk,
            BLK_MMIO_ADDR,
            BLK_IRQ,
        );
        self.rng_mmio = virtio_mmio.MmioTransport(virtio_rng.RngDevice).init(
            &self.rng,
            RNG_MMIO_ADDR,
            RNG_IRQ,
        );
        self.net_mmio = virtio_mmio.MmioTransport(virtio_net.NetDevice).init(
            &self.net,
            NET_MMIO_ADDR,
            NET_IRQ,
        );
        return self;
    }

    pub fn attachTap(self: *MicroVm, ifname: []const u8) virtio_net.TapError!void {
        const fd = try virtio_net.openTap(ifname);
        self.net.tap_fd = fd;
    }

    pub fn setMac(self: *MicroVm, mac: [6]u8) void {
        self.net.mac = mac;
    }

    pub fn saveSnapshot(self: *MicroVm, path: []const u8) (kvm.KvmError || snapshot_mod.SnapshotError)!void {
        const regs = try self.vcpu.getRegs();
        const sregs = try self.vcpu.getSregs();
        try snapshot_mod.save(path, .{
            .regs = regs,
            .sregs = sregs,
            .mem_size = self.mem.bytes.len,
            .balloon_num_pages = self.balloon.num_pages,
            .balloon_actual = self.balloon.actual,
        }, self.mem.bytes);
    }

    pub fn resumeSnapshot(self: *MicroVm, path: []const u8) (kvm.KvmError || snapshot_mod.SnapshotError)!RunStats {
        const meta = try snapshot_mod.load(path, self.mem.bytes);
        self.balloon.num_pages = meta.balloon_num_pages;
        self.balloon.actual = meta.balloon_actual;
        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(meta.sregs);
        try self.vcpu.setRegs(meta.regs);
        return self.runLoop();
    }

    pub fn saveSnapshotV2(
        self: *MicroVm,
        path: []const u8,
    ) (kvm.KvmError || snapshot_v2.SnapshotError)!snapshot_v2.SaveStats {
        const start_ns = monotonicNs();

        const regs = try self.vcpu.getRegs();
        const sregs = try self.vcpu.getSregs();

        var msrs_buf: [SAVED_MSR_INDICES.len]kvm.MsrEntry = @splat(.{});
        const msr_count = captureGuestMsrs(self.vcpu, &msrs_buf);

        var irqchips_buf: [snapshot_v2.MAX_IRQCHIPS]snapshot_v2.IrqchipState = @splat(.{});
        var lapic_buf: snapshot_v2.LapicState = .{};
        var pit2_buf: snapshot_v2.PitState2 = .{};

        var state: snapshot_v2.SnapshotState = .{
            .regs = regs,
            .sregs = sregs,
            .mem_size = self.mem.bytes.len,
            .balloon_num_pages = self.balloon.num_pages,
            .balloon_actual = self.balloon.actual,
            .serial_state = self.serial.getState(),
            .msrs = msrs_buf[0..msr_count],
        };

        if (self.has_irqchip) {
            const chip_ids = [snapshot_v2.MAX_IRQCHIPS]u32{
                snapshot_v2.KVM_IRQCHIP_PIC_MASTER,
                snapshot_v2.KVM_IRQCHIP_PIC_SLAVE,
                snapshot_v2.KVM_IRQCHIP_IOAPIC,
            };
            for (chip_ids, 0..) |chip_id, idx| {
                irqchips_buf[idx].chip_id = chip_id;
                _ = try kvm.ioctlChecked(
                    self.vm.fd,
                    snapshot_v2.KVM_GET_IRQCHIP,
                    @intFromPtr(&irqchips_buf[idx]),
                );
            }
            _ = try kvm.ioctlChecked(
                self.vcpu.fd,
                snapshot_v2.KVM_GET_LAPIC,
                @intFromPtr(&lapic_buf),
            );
            _ = try kvm.ioctlChecked(
                self.vm.fd,
                snapshot_v2.KVM_GET_PIT2,
                @intFromPtr(&pit2_buf),
            );
            state.irqchips = &irqchips_buf;
            state.lapic = &lapic_buf;
            state.pit2 = &pit2_buf;
        }

        var clock_buf: snapshot_v2.ClockData = .{};
        const clock_rc = linux.ioctl(
            self.vm.fd,
            snapshot_v2.KVM_GET_CLOCK,
            @intFromPtr(&clock_buf),
        );
        if (linux.errno(clock_rc) == .SUCCESS) {
            state.clock = clock_buf;
        } else {
            std.debug.print(
                "[balloon] warning: KVM_GET_CLOCK failed (errno={s})\n",
                .{@tagName(linux.errno(clock_rc))},
            );
        }

        const stats = try snapshot_v2.save(path, state, self.mem.bytes, null);
        const elapsed_ns = monotonicNs() -| start_ns;
        const elapsed_ms = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_ms);
        std.debug.print(
            "[balloon] saved BLNSNAP2 {s} ({d} KiB, {d:.2} ms)\n",
            .{ path, (stats.bytes_written + 1023) / 1024, elapsed_ms },
        );
        return stats;
    }

    pub fn resumeSnapshotV2(
        self: *MicroVm,
        path: []const u8,
    ) (kvm.KvmError || snapshot_v2.SnapshotError)!RunStats {
        const start_ns = monotonicNs();

        var msrs_buf: [MAX_LOAD_MSRS]kvm.MsrEntry = @splat(.{});
        var irqchips_buf: [snapshot_v2.MAX_IRQCHIPS]snapshot_v2.IrqchipState = @splat(.{});
        var lapic_buf: snapshot_v2.LapicState = .{};
        var pit2_buf: snapshot_v2.PitState2 = .{};

        const loaded = try snapshot_v2.load(path, self.mem.bytes, .{
            .msrs = &msrs_buf,
            .irqchips = &irqchips_buf,
            .lapic = &lapic_buf,
            .pit2 = &pit2_buf,
        });

        // KVM restore order: CPUID -> sregs (sets x2APIC bit in APIC_BASE) ->
        // irqchip -> pit2 -> lapic -> KVM_SET_CLOCK -> MSRs (IA32_TSC before
        // IA32_TSC_DEADLINE and MSR_KVM_SYSTEM_TIME_NEW) -> regs.
        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(loaded.sregs);

        if (self.has_irqchip) {
            var i: usize = 0;
            while (i < loaded.irqchip_count) : (i += 1) {
                _ = try kvm.ioctlChecked(
                    self.vm.fd,
                    snapshot_v2.KVM_SET_IRQCHIP,
                    @intFromPtr(&irqchips_buf[i]),
                );
            }
            if (loaded.has_pit2) {
                _ = try kvm.ioctlChecked(
                    self.vm.fd,
                    snapshot_v2.KVM_SET_PIT2,
                    @intFromPtr(&pit2_buf),
                );
            }
            if (loaded.has_lapic) {
                _ = try kvm.ioctlChecked(
                    self.vcpu.fd,
                    snapshot_v2.KVM_SET_LAPIC,
                    @intFromPtr(&lapic_buf),
                );
            }
        }

        var clock_set_ok: ?bool = null;
        var clock_val: u64 = 0;
        var clock_saved_flags: u32 = 0;
        if (loaded.clock) |clk| {
            clock_val = clk.clock;
            clock_saved_flags = clk.flags;
            // Clear output-only flags (e.g. KVM_CLOCK_TSC_STABLE) so KVM_SET_CLOCK accepts it.
            var set_clk: snapshot_v2.ClockData = .{
                .clock = clk.clock,
                .flags = 0,
                .pad = @splat(0),
            };
            const clk_rc = linux.ioctl(
                self.vm.fd,
                snapshot_v2.KVM_SET_CLOCK,
                @intFromPtr(&set_clk),
            );
            const ok = linux.errno(clk_rc) == .SUCCESS;
            clock_set_ok = ok;
            if (!ok) {
                std.debug.print(
                    "[balloon] warning: KVM_SET_CLOCK failed (errno={s})\n",
                    .{@tagName(linux.errno(clk_rc))},
                );
            }
        }

        const msr_stats: MsrRestoreStats = if (loaded.msr_count > 0)
            restoreGuestMsrs(self.vcpu, msrs_buf[0..loaded.msr_count], self.trace_resume)
        else
            .{};
        try self.vcpu.setRegs(loaded.regs);

        self.balloon.num_pages = loaded.header.balloon_num_pages;
        self.balloon.actual = loaded.header.balloon_actual;
        if (loaded.serial_state) |serial_state| {
            self.serial.setState(serial_state);
        }

        if (self.trace_resume) {
            self.trace_active = true;
            self.trace_stdin_count = 0;
            self.trace_irq_count = 0;
            self.trace_com1_count = 0;
            self.trace_run_err_count = 0;
            var mp_buf: [32]u8 = undefined;
            const mp_str = formatMpState(self.vcpu, &mp_buf);
            std.debug.print(
                "[trace-resume] serial valid={d} ier=0x{x:0>2} lcr=0x{x:0>2} fcr=0x{x:0>2} irq_asserted={} rx_len={d}\n",
                .{
                    @as(u8, if (loaded.serial_state != null) 1 else 0),
                    self.serial.ier,
                    self.serial.lcr,
                    self.serial.fcr,
                    self.serial.irq_asserted,
                    self.serial.rx_len,
                },
            );
            if (clock_set_ok) |ok| {
                std.debug.print(
                    "[trace-resume] clock={d} saved_flags=0x{x} set_ok={} msrs total={d} ok={d} fail={d} skip={d}\n",
                    .{
                        clock_val,
                        clock_saved_flags,
                        ok,
                        loaded.msr_count,
                        msr_stats.set_ok,
                        msr_stats.set_fail,
                        msr_stats.skipped,
                    },
                );
            } else {
                std.debug.print(
                    "[trace-resume] clock=none msrs total={d} ok={d} fail={d} skip={d}\n",
                    .{
                        loaded.msr_count,
                        msr_stats.set_ok,
                        msr_stats.set_fail,
                        msr_stats.skipped,
                    },
                );
            }
            std.debug.print(
                "[trace-resume] rip=0x{x} rflags=0x{x} apic_base=0x{x} mp_state={s}\n",
                .{
                    loaded.regs.rip,
                    loaded.regs.rflags,
                    loaded.sregs.apic_base,
                    mp_str,
                },
            );
        }

        const elapsed_ns = monotonicNs() -| start_ns;
        const elapsed_ms = @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_ms);
        std.debug.print(
            "[balloon] restored BLNSNAP2 {s} ({d} MiB RAM, {d:.2} ms)\n",
            .{ path, self.mem.bytes.len / (1024 * 1024), elapsed_ms },
        );

        if (self.has_irqchip) {
            self.interactive_serial = true;
        }
        return self.runLoop();
    }

    pub fn attachDisk(self: *MicroVm, path: []const u8, read_only: bool) !void {
        var path_buf: [4096]u8 = undefined;
        if (path.len == 0 or path.len >= path_buf.len) return error.NameTooLong;
        @memcpy(path_buf[0..path.len], path);
        path_buf[path.len] = 0;
        const path_z: [*:0]const u8 = @ptrCast(&path_buf);

        const flags: linux.O = if (read_only)
            .{ .ACCMODE = .RDONLY, .CLOEXEC = true }
        else
            .{ .ACCMODE = .RDWR, .CLOEXEC = true };
        const rc = linux.open(path_z, flags, 0);
        if (linux.errno(rc) != .SUCCESS) return error.FileNotFound;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);

        const end_size = linux.lseek(fd, 0, linux.SEEK.END);
        self.disk_fd = fd;
        self.blk.backing = .{ .fd = fd };
        self.blk.size_bytes = end_size;
        self.blk.read_only = read_only;
    }

    pub fn attachControlSocket(self: *MicroVm, path: []const u8) control_mod.SocketError!void {
        self.control = try control_mod.ControlServer.bind(path);
    }

    pub fn handleControl(self: *MicroVm, cmd: control_mod.Command, reply_buf: []u8) []const u8 {
        self.balloon_mmio.device = &self.balloon;
        switch (cmd) {
            .status => {
                return control_mod.formatStatusJson(reply_buf, .{
                    .mem_mib = self.mem.bytes.len / (1024 * 1024),
                    .balloon_target_pages = self.balloon.num_pages,
                    .balloon_actual_pages = self.balloon.actual,
                    .inflated_pages = self.balloon.inflated_pages,
                    .deflated_pages = self.balloon.deflated_pages,
                    .reclaim_calls = self.balloon.reclaim_calls,
                    .blk_requests = self.blk.requests_served,
                    .blk_bytes_read = self.blk.bytes_read,
                    .blk_bytes_written = self.blk.bytes_written,
                    .rng_bytes = self.rng.bytes_served,
                    .net_rx_packets = self.net.rx_packets,
                    .net_tx_packets = self.net.tx_packets,
                    .net_rx_dropped = self.net.rx_dropped,
                    .net_tx_dropped = self.net.tx_dropped,
                    .serial_tx = self.serial.bytes_written,
                    .serial_rx = self.serial.bytes_read,
                }) catch "";
            },
            .inflate_mib => |mib| {
                const delta = std.math.mul(u32, mib, PAGES_PER_MIB) catch std.math.maxInt(u32);
                self.balloon.num_pages +|= delta;
                self.balloon_mmio.notifyConfigChange();
                self.pulseIrq(BALLOON_IRQ, true);
                return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.balloon.num_pages}) catch "";
            },
            .deflate_mib => |mib| {
                const delta = std.math.mul(u32, mib, PAGES_PER_MIB) catch std.math.maxInt(u32);
                self.balloon.num_pages -|= delta;
                self.balloon_mmio.notifyConfigChange();
                self.pulseIrq(BALLOON_IRQ, true);
                return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.balloon.num_pages}) catch "";
            },
            .set_mib => |mib| {
                self.balloon.num_pages = std.math.mul(u32, mib, PAGES_PER_MIB) catch std.math.maxInt(u32);
                self.balloon_mmio.notifyConfigChange();
                self.pulseIrq(BALLOON_IRQ, true);
                return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.balloon.num_pages}) catch "";
            },
            .snapshot => |path| {
                self.saveSnapshot(path) catch |err| {
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch "";
                };
                return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"snapshot\":\"{s}\"}}\n", .{path}) catch "";
            },
            .snapshot_v2 => |path| {
                const stats = self.saveSnapshotV2(path) catch |err| {
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch "";
                };
                return std.fmt.bufPrint(
                    reply_buf,
                    "{{\"ok\":true,\"format\":\"BLNSNAP2\",\"snapshot\":\"{s}\",\"bytes\":{d},\"pages_saved\":{d},\"total_pages\":{d}}}\n",
                    .{ path, stats.bytes_written, stats.pages_saved, stats.total_pages },
                ) catch "";
            },
            .quit => {
                @atomicStore(bool, &self.quit_requested, true, .release);
                return "{\"ok\":true,\"quitting\":true}\n";
            },
        }
    }

    fn pulseIrq(self: *MicroVm, irq: u32, high: bool) void {
        if (!self.has_irqchip) return;
        self.vm.setIrqLine(irq, @intFromBool(high)) catch {};
    }

    pub fn deinit(self: *MicroVm) void {
        if (self.control) |*ctrl| ctrl.close();
        if (self.net.tap_fd) |fd| _ = linux.close(fd);
        if (self.disk_fd) |fd| _ = linux.close(fd);
        self.vcpu.close();
        self.mem.deinit();
        self.vm.close();
        self.kvm_handle.close();
    }

    pub fn bootDemo(self: *MicroVm, mode: BootMode) kvm.KvmError!RunStats {
        var sregs = try self.vcpu.getSregs();
        var regs: kvm.Regs = .{};

        switch (mode) {
            .long64 => {
                x86_64.setupLongMode(self.mem.bytes, &sregs);
                self.mem.load(x86_64.GUEST_CODE_ADDR, &x86_64.hello_long_mode);
                regs.rip = x86_64.GUEST_CODE_ADDR;
                regs.rsp = x86_64.GUEST_STACK_TOP;
            },
            .real16 => {
                x86_64.setupRealMode(&sregs);
                self.mem.load(0x1000, &x86_64.hello_real_mode);
                regs.rip = 0x1000;
            },
        }

        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(sregs);
        try self.vcpu.setRegs(regs);

        return self.runLoop();
    }

    /// Loads any x86_64 ELF64 binary into guest RAM and starts it in 64-bit long mode.
    pub fn bootElf(self: *MicroVm, elf_image: []const u8) VmError!RunStats {
        const loaded = try elf.loadElf64(elf_image, self.mem.bytes);

        var sregs = try self.vcpu.getSregs();
        x86_64.setupLongMode(self.mem.bytes, &sregs);
        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(sregs);

        const regs: kvm.Regs = .{
            .rip = loaded.entry_addr,
            .rsp = x86_64.GUEST_STACK_TOP,
        };
        try self.vcpu.setRegs(regs);

        return self.runLoop();
    }

    /// Loads an uncompressed Linux x86_64 `vmlinux` ELF64 kernel, writes `boot_params`
    /// with E820/cmdline/optional initrd, and jumps to the kernel entry with `RSI = zero_page`.
    pub fn bootLinux(
        self: *MicroVm,
        kernel_image: []const u8,
        initrd_image: ?[]const u8,
        cmdline: []const u8,
    ) VmError!RunStats {
        const loaded = try elf.loadElf64(kernel_image, self.mem.bytes);

        var initrd_addr: u64 = 0;
        var initrd_size: u64 = 0;
        if (initrd_image) |rd| {
            initrd_size = rd.len;
            initrd_addr = try linux_boot.chooseInitrdAddr(self.mem.bytes.len, initrd_size);
            self.mem.load(initrd_addr, rd);
        }

        try linux_boot.writeBootParams(self.mem.bytes, .{
            .mem_size = self.mem.bytes.len,
            .cmdline = cmdline,
            .initrd_addr = initrd_addr,
            .initrd_size = initrd_size,
        });

        if (self.has_irqchip and self.cpu_count >= 1) {
            _ = try mptable_mod.writeMpTable(self.mem.bytes, .{
                .base_addr = mptable_mod.DEFAULT_MP_BASE,
                .cpu_count = self.cpu_count,
            });
            _ = try acpi_mod.writeAcpiTables(self.mem.bytes, .{
                .base_addr = acpi_mod.DEFAULT_ACPI_BASE,
                .cpu_count = self.cpu_count,
            });
        }

        var sregs = try self.vcpu.getSregs();
        x86_64.setupLongMode(self.mem.bytes, &sregs);
        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(sregs);

        const regs: kvm.Regs = .{
            .rip = loaded.entry_addr,
            .rsi = linux_boot.ZERO_PAGE_ADDR,
            .rsp = x86_64.GUEST_STACK_TOP,
        };
        try self.vcpu.setRegs(regs);

        self.interactive_serial = true;
        return self.runLoop();
    }

    /// Loads a higher-half Limine v6 ELF64 kernel (such as **Duke**), patches its
    /// Limine request magic arrays in place, maps HHDM + higher-half text, and boots it.
    pub fn bootLimine(self: *MicroVm, kernel_image: []const u8) VmError!RunStats {
        const loaded = try elf.loadElf64WithBase(
            kernel_image,
            self.mem.bytes,
            limine_mod.DEFAULT_KERNEL_VIRT_BASE,
            limine_mod.DEFAULT_KERNEL_PHYS_BASE,
        );

        const acpi_layout = try acpi_mod.writeAcpiTables(self.mem.bytes, .{
            .base_addr = acpi_mod.DEFAULT_ACPI_BASE,
            .cpu_count = self.cpu_count,
        });
        const acpi_size = std.mem.alignForward(u64, acpi_layout.total_size, 0x1000);

        const kernel_size = loaded.load_end - loaded.load_start;
        const report = limine_mod.patchRequests(
            self.mem.bytes,
            @intCast(loaded.load_start),
            @intCast(loaded.load_end),
            .{
                .mem_size = self.mem.bytes.len,
                .kernel_phys_base = limine_mod.DEFAULT_KERNEL_PHYS_BASE,
                .kernel_virt_base = limine_mod.DEFAULT_KERNEL_VIRT_BASE,
                .kernel_size = kernel_size,
                .rsdp_addr = acpi_layout.rsdp_addr,
                .acpi_base = acpi_mod.DEFAULT_ACPI_BASE,
                .acpi_size = acpi_size,
                .cpu_count = self.cpu_count,
            },
        );
        std.debug.print(
            \\[balloon] limine scan: base_rev={} hhdm={} memmap={} exec_addr={} fb={} rsdp={} mp={}
            \\
        , .{
            report.found_base_revision,
            report.found_hhdm,
            report.found_memmap,
            report.found_exec_addr,
            report.found_framebuffer,
            report.found_rsdp,
            report.found_mp,
        });

        var sregs = try self.vcpu.getSregs();
        x86_64.setupLimineLongMode(self.mem.bytes, &sregs, limine_mod.DEFAULT_KERNEL_PHYS_BASE);
        self.applyVcpuCpuid(self.vcpu, 0);
        try self.vcpu.setSregs(sregs);

        const regs: kvm.Regs = .{
            .rip = loaded.entry_addr,
            .rsp = x86_64.GUEST_STACK_TOP,
        };
        try self.vcpu.setRegs(regs);

        self.interactive_serial = true;
        return self.runLoop();
    }

    fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
        var written: usize = 0;
        while (written < bytes.len) {
            const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return;
                    written += rc;
                },
                .INTR => continue,
                else => return,
            }
        }
    }

    fn pollHostStdin(self: *MicroVm) void {
        if (@atomicLoad(bool, &self.io_state.stdin_eof, .acquire)) return;
        if (@atomicLoad(bool, &self.io_state.stdin_paused, .acquire)) return;

        var drained: usize = 0;
        while (drained < 4) : (drained += 1) {
            if (self.serial.isRxFull()) {
                @atomicStore(bool, &self.io_state.stdin_paused, true, .release);
                break;
            }
            var fds = [_]linux.pollfd{.{
                .fd = linux.STDIN_FILENO,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const rc = linux.poll(&fds, 1, 0);
            const poll_err = linux.errno(rc);
            if (poll_err == .INTR) continue;
            if (poll_err != .SUCCESS or rc == 0) break;

            switch (classifyStdinRevents(fds[0].revents)) {
                .wake => {},
                .stdin_closed => {
                    @atomicStore(bool, &self.io_state.stdin_eof, true, .release);
                    break;
                },
                .none => break,
            }

            var buf: [64]u8 = undefined;
            const n_rc = linux.read(linux.STDIN_FILENO, &buf, buf.len);
            const read_err = linux.errno(n_rc);
            if (read_err == .INTR) continue;
            if (read_err == .AGAIN) break;
            if (read_err != .SUCCESS or n_rc == 0) {
                @atomicStore(bool, &self.io_state.stdin_eof, true, .release);
                break;
            }

            for (buf[0..n_rc]) |b| {
                const action = self.escape_state.feed(b);
                switch (action) {
                    .none => {},
                    .quit => {
                        @atomicStore(bool, &self.quit_requested, true, .release);
                        self.syncSerialIrq();
                        return;
                    },
                    .help => writeAll(linux.STDERR_FILENO, termios_mod.ESCAPE_HELP),
                    .forward_one => |out| {
                        if (!self.serial.enqueueRx(out)) {
                            @atomicStore(bool, &self.io_state.stdin_paused, true, .release);
                            break;
                        }
                    },
                    .forward_two => |pair| {
                        if (!self.serial.enqueueRx(pair[0]) or !self.serial.enqueueRx(pair[1])) {
                            @atomicStore(bool, &self.io_state.stdin_paused, true, .release);
                            break;
                        }
                    },
                }
                if (self.trace_active and self.trace_stdin_count < 10) {
                    self.trace_stdin_count += 1;
                    var mp_buf: [32]u8 = undefined;
                    const mp_str = formatMpState(self.vcpu, &mp_buf);
                    std.debug.print(
                        "[trace-resume] stdin[{d}] byte=0x{x:0>2} rx_len={d} ier=0x{x:0>2} needsIrq={} eof={} paused={} mp={s}\r\n",
                        .{
                            self.trace_stdin_count,
                            b,
                            self.serial.rx_len,
                            self.serial.ier,
                            self.serial.needsIrq(),
                            @atomicLoad(bool, &self.io_state.stdin_eof, .acquire),
                            @atomicLoad(bool, &self.io_state.stdin_paused, .acquire),
                            mp_str,
                        },
                    );
                }
            }
        }
        self.syncSerialIrq();
    }

    fn pollControl(self: *MicroVm, ctrl: *control_mod.ControlServer) void {
        var i: usize = 0;
        while (i < 16 and !@atomicLoad(bool, &self.quit_requested, .acquire)) : (i += 1) {
            var fds = [_]linux.pollfd{.{
                .fd = ctrl.fd,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const rc = linux.poll(&fds, 1, 0);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) break;
            if (fds[0].revents & linux.POLL.IN == 0) break;
            ctrl.pollOnce(self);
        }
    }

    fn drainNetRx(self: *MicroVm) void {
        self.net_mmio.device = &self.net;
        const rxq = &self.net_mmio.queues[virtio_net.NetDevice.QUEUE_RX];
        if (self.net.drainRx(rxq, self.mem.bytes)) {
            self.net_mmio.interrupt_status |= virtio_mmio.INT_VRING;
            self.pulseIrq(NET_IRQ, true);
        }
        if (self.net.tap_fd != null and !rxQueueCanAccept(rxq, self.mem.bytes)) {
            @atomicStore(bool, &self.io_state.tap_paused, true, .release);
        }
    }

    fn ioPollerLoop(self: *MicroVm) void {
        const ctrl_fd: linux.fd_t = if (self.control) |ctrl| ctrl.fd else -1;
        const tap_fd: linux.fd_t = self.net.tap_fd orelse -1;
        const watch_stdin = self.interactive_serial;

        while (!@atomicLoad(bool, &self.io_state.io_stop, .acquire)) {
            if (self.io_state.isReady()) {
                var dummy: [1]linux.pollfd = undefined;
                _ = linux.poll(&dummy, 0, 1);
                continue;
            }

            const stdin_active = watch_stdin and
                !@atomicLoad(bool, &self.io_state.stdin_eof, .acquire) and
                !@atomicLoad(bool, &self.io_state.stdin_paused, .acquire);
            const tap_active = tap_fd >= 0 and
                !@atomicLoad(bool, &self.io_state.tap_closed, .acquire) and
                !@atomicLoad(bool, &self.io_state.tap_paused, .acquire);

            var fds = [_]linux.pollfd{
                .{
                    .fd = if (stdin_active) linux.STDIN_FILENO else -1,
                    .events = linux.POLL.IN,
                    .revents = 0,
                },
                .{
                    .fd = ctrl_fd,
                    .events = linux.POLL.IN,
                    .revents = 0,
                },
                .{
                    .fd = if (tap_active) tap_fd else -1,
                    .events = linux.POLL.IN,
                    .revents = 0,
                },
            };

            if (fds[0].fd < 0 and fds[1].fd < 0 and fds[2].fd < 0) {
                _ = linux.poll(&fds, 0, 50);
                continue;
            }

            const rc = linux.poll(&fds, fds.len, 50);
            const err = linux.errno(rc);
            if (err != .SUCCESS or rc == 0) continue;

            var should_wake = false;
            if (fds[0].fd >= 0) {
                switch (classifyStdinRevents(fds[0].revents)) {
                    .wake => should_wake = true,
                    .stdin_closed => @atomicStore(bool, &self.io_state.stdin_eof, true, .release),
                    .none => {},
                }
            }
            if (fds[1].fd >= 0 and (fds[1].revents & linux.POLL.IN != 0)) {
                should_wake = true;
            }
            if (fds[2].fd >= 0) {
                switch (classifyStdinRevents(fds[2].revents)) {
                    .wake => should_wake = true,
                    .stdin_closed => @atomicStore(bool, &self.io_state.tap_closed, true, .release),
                    .none => {},
                }
            }

            if (should_wake) {
                self.io_state.requestWake(&self.vcpu.runState().immediate_exit);
            }
        }
    }

    fn syncSerialIrq(self: *MicroVm) void {
        if (!self.has_irqchip) return;
        const needs = self.serial.needsIrq();
        const was_asserted = self.serial.irq_asserted;
        const edge = self.serial.takeIrqEdge();
        const trace_this = self.trace_active and self.trace_irq_count < 10 and
            (edge or self.serial.rx_len > 0 or self.trace_stdin_count > 0);
        if (edge) {
            if (trace_this) {
                const req1: kvm.IrqLevel = .{ .irq = serial_mod.COM1_IRQ, .level = 1 };
                const req0: kvm.IrqLevel = .{ .irq = serial_mod.COM1_IRQ, .level = 0 };
                const rc1 = linux.ioctl(self.vm.fd, kvm.ioctls.IRQ_LINE, @intFromPtr(&req1));
                const rc0 = linux.ioctl(self.vm.fd, kvm.ioctls.IRQ_LINE, @intFromPtr(&req0));
                self.trace_irq_count += 1;
                std.debug.print(
                    "[trace-resume] irq[{d}] edge=true needs={} was={} rx_len={d} ier=0x{x:0>2} rc1={d}({s}) rc0={d}({s})\r\n",
                    .{
                        self.trace_irq_count,
                        needs,
                        was_asserted,
                        self.serial.rx_len,
                        self.serial.ier,
                        rc1,
                        @tagName(linux.errno(rc1)),
                        rc0,
                        @tagName(linux.errno(rc0)),
                    },
                );
            } else {
                self.vm.setIrqLine(serial_mod.COM1_IRQ, 1) catch {};
                self.vm.setIrqLine(serial_mod.COM1_IRQ, 0) catch {};
            }
        } else if (trace_this) {
            self.trace_irq_count += 1;
            std.debug.print(
                "[trace-resume] irq[{d}] edge=false needs={} was={} rx_len={d} ier=0x{x:0>2}\r\n",
                .{
                    self.trace_irq_count,
                    needs,
                    was_asserted,
                    self.serial.rx_len,
                    self.serial.ier,
                },
            );
        }
    }

    fn virtioWorkerLoop(self: *MicroVm, av: AsyncVirtio) void {
        var fds = [_]linux.pollfd{
            .{ .fd = av.blk_kick_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = av.net_rx_kick_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = av.net_tx_kick_fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = av.stop_fd, .events = linux.POLL.IN, .revents = 0 },
        };

        while (true) {
            for (&fds) |*pfd| pfd.revents = 0;
            const rc = linux.poll(&fds, fds.len, -1);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return;

            if (fds[3].revents & (linux.POLL.IN | linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
                _ = irqfd_mod.drain(av.stop_fd) catch {};
                return;
            }
            if (fds[0].revents & linux.POLL.IN != 0) {
                _ = serviceAsyncKick(
                    virtio_blk.BlkDevice,
                    &self.blk_mmio,
                    &self.blk,
                    0,
                    self.mem.bytes,
                    &self.io_lock,
                    av.blk_kick_fd,
                    av.blk_irq_fd,
                    null,
                );
            }
            if (fds[1].revents & linux.POLL.IN != 0) {
                _ = serviceAsyncKick(
                    virtio_net.NetDevice,
                    &self.net_mmio,
                    &self.net,
                    virtio_net.NetDevice.QUEUE_RX,
                    self.mem.bytes,
                    &self.io_lock,
                    av.net_rx_kick_fd,
                    av.net_irq_fd,
                    &self.io_state,
                );
            }
            if (fds[2].revents & linux.POLL.IN != 0) {
                _ = serviceAsyncKick(
                    virtio_net.NetDevice,
                    &self.net_mmio,
                    &self.net,
                    virtio_net.NetDevice.QUEUE_TX,
                    self.mem.bytes,
                    &self.io_lock,
                    av.net_tx_kick_fd,
                    av.net_irq_fd,
                    null,
                );
            }
        }
    }

    fn runLoop(self: *MicroVm) kvm.KvmError!RunStats {
        if (self.interactive_serial) {
            std.debug.print("[balloon] serial console active (Ctrl-A x to quit)\n", .{});
        }
        var raw_guard = if (self.interactive_serial) termios_mod.enableRawMode(linux.STDIN_FILENO) else null;
        defer if (raw_guard) |*g| g.restore();

        const pid = linux.getpid();
        const vcpu_tid = linux.gettid();
        self.io_state.reset(pid, vcpu_tid);
        if (self.trace_active) {
            std.debug.print(
                "[trace-resume] runLoop enter stdin_eof={} stdin_paused={} rx_len={d} interactive={}\r\n",
                .{
                    @atomicLoad(bool, &self.io_state.stdin_eof, .acquire),
                    @atomicLoad(bool, &self.io_state.stdin_paused, .acquire),
                    self.serial.rx_len,
                    self.interactive_serial,
                },
            );
        }
        const need_io_poller = self.interactive_serial or self.control != null or self.net.tap_fd != null;
        const has_aps = self.has_irqchip and self.cpu_count > 1;
        const need_sigusr1 = need_io_poller or has_aps;

        // Install a no-op SIGUSR1 handler (without SA_RESTART) so the host I/O poller
        // can interrupt an idle `hlt` inside KVM_RUN immediately, and so runLoop exit
        // can wake parked AP vCPU threads before joining them.
        var old_sigusr1: linux.Sigaction = undefined;
        var sigusr1_installed = false;
        if (need_sigusr1) {
            const act: linux.Sigaction = .{
                .handler = .{ .handler = sigusr1Handler },
                .mask = linux.sigemptyset(),
                .flags = 0,
            };
            sigusr1_installed = linux.errno(linux.sigaction(.USR1, &act, &old_sigusr1)) == .SUCCESS;
        }
        defer if (sigusr1_installed) {
            _ = linux.sigaction(.USR1, &old_sigusr1, null);
        };

        var async_virtio_state: ?AsyncVirtio = if (self.async_virtio and self.has_irqchip)
            AsyncVirtio.setup(self.vm.fd) catch |err| blk: {
                std.debug.print(
                    "[balloon] warning: async virtio setup failed ({s}), falling back to sync MMIO\n",
                    .{@errorName(err)},
                );
                break :blk null;
            }
        else
            null;
        defer if (async_virtio_state) |*av| av.teardown(self.vm.fd);

        var virtio_thread: ?std.Thread = null;
        if (async_virtio_state) |*av| {
            virtio_thread = std.Thread.spawn(.{}, virtioWorkerLoop, .{ self, av.* }) catch |err| blk: {
                std.debug.print(
                    "[balloon] warning: async virtio worker spawn failed ({s}), falling back to sync MMIO\n",
                    .{@errorName(err)},
                );
                av.teardown(self.vm.fd);
                async_virtio_state = null;
                break :blk null;
            };
            if (virtio_thread != null) {
                std.debug.print("[balloon] async virtio enabled (ioeventfd + irqfd for blk/net)\n", .{});
            }
        }
        defer if (virtio_thread) |t| {
            if (async_virtio_state) |*av| {
                irqfd_mod.signal(av.stop_fd, 1) catch {};
            }
            t.join();
        };

        if (self.enable_jail) {
            seccomp_mod.install() catch return error.IoctlFailed;
        }

        // Spin up secondary AP vCPUs if --cpus > 1 (requires irqchip/LAPIC).
        var ap_stop: bool = false;
        var ap_tids: [15]linux.pid_t = @splat(0);
        var ap_threads: [15]?std.Thread = @splat(null);
        var ap_vcpus: [15]?kvm.Vcpu = @splat(null);
        defer {
            @atomicStore(bool, &ap_stop, true, .seq_cst);
            for (ap_vcpus, 0..) |maybe_v, i| {
                if (maybe_v) |v| {
                    @atomicStore(u8, &v.runState().immediate_exit, 1, .seq_cst);
                    const tid = @atomicLoad(linux.pid_t, &ap_tids[i], .seq_cst);
                    if (tid > 0) _ = linux.tgkill(pid, tid, .USR1);
                }
            }
            for (ap_threads) |maybe_t| {
                if (maybe_t) |t| t.join();
            }
            for (ap_vcpus) |maybe_v| {
                if (maybe_v) |v| v.close();
            }
        }
        if (has_aps) {
            const extra = @min(self.cpu_count - 1, 15);
            var idx: u32 = 0;
            while (idx < extra) : (idx += 1) {
                const vcpu_id = idx + 1;
                const ap = self.vm.createVcpu(vcpu_id) catch continue;
                self.applyVcpuCpuid(ap, vcpu_id);
                // With KVM_CREATE_IRQCHIP, APs must start in KVM_MP_STATE_UNINITIALIZED (1)
                // so KVM keeps them waiting for INIT/SIPI from the BSP instead of executing
                // at reset vector 0xFFFF_FFF0.
                ap.setMpState(.{ .mp_state = @backingInt(kvm.MpStateValue.uninitialized) }) catch |err| {
                    std.debug.print(
                        "[balloon] warning: setMpState(uninitialized) failed for vcpu {d}: {s}\n",
                        .{ vcpu_id, @errorName(err) },
                    );
                    ap.close();
                    continue;
                };
                ap_vcpus[idx] = ap;
                ap_threads[idx] = std.Thread.spawn(
                    .{},
                    apVcpuLoop,
                    .{ self, ap, vcpu_id, &ap_stop, &ap_tids[idx] },
                ) catch null;
            }
        }

        const io_thread: ?std.Thread = if (need_io_poller)
            std.Thread.spawn(.{}, ioPollerLoop, .{self}) catch null
        else
            null;
        defer {
            @atomicStore(bool, &self.io_state.io_stop, true, .release);
            if (io_thread) |t| t.join();
        }

        var stats: RunStats = .{ .exit_reason = .unknown };
        var sink: StdoutSink = .{};
        var iter: usize = 0;

        while (true) : (iter += 1) {
            // Clear immediate_exit BEFORE checking io_ready so a concurrent poller wakeup
            // is never lost (either io_ready is observed below or KVM_RUN sees immediate_exit=1 / EINTR).
            @atomicStore(u8, &self.vcpu.runState().immediate_exit, 0, .seq_cst);

            const io_woke = iter == 0 or self.io_state.consumeReady();
            if (io_woke) {
                if (self.interactive_serial) {
                    self.io_lock.lock();
                    self.pollHostStdin();
                    self.io_lock.unlock();
                }
                if (self.control) |*ctrl| {
                    self.io_lock.lock();
                    self.pollControl(ctrl);
                    self.io_lock.unlock();
                }
            }
            if ((io_woke or (iter & 0xFF) == 0) and self.net.hasPendingRx()) {
                self.io_lock.lock();
                self.drainNetRx();
                self.io_lock.unlock();
            }
            if (@atomicLoad(bool, &self.quit_requested, .acquire)) {
                const final_regs = try self.vcpu.getRegs();
                stats.serial_bytes = self.serial.bytes_written;
                stats.final_rip = final_regs.rip;
                stats.final_rax = final_regs.rax;
                return stats;
            }
            if (self.io_state.isReady()) continue;

            const run = self.vcpu.run() catch |err| switch (err) {
                error.Interrupted, error.Again => {
                    if (self.trace_active and self.trace_run_err_count < 5) {
                        self.trace_run_err_count += 1;
                        std.debug.print(
                            "[trace-resume] kvm_run[{d}] err={s} iter={d}\r\n",
                            .{ self.trace_run_err_count, @errorName(err), iter },
                        );
                    }
                    continue;
                },
                else => return err,
            };
            stats.exit_reason = run.exit_reason;

            switch (run.exit_reason) {
                .io => {
                    switch (self.handleIoExit(self.vcpu, run.exit.io, &sink, &stats)) {
                        .none => {},
                        .poweroff => {
                            const final_regs = try self.vcpu.getRegs();
                            stats.exit_reason = .shutdown;
                            stats.serial_bytes = self.serial.bytes_written;
                            stats.final_rip = final_regs.rip;
                            stats.final_rax = final_regs.rax;
                            return stats;
                        },
                        .reset => {
                            const final_regs = try self.vcpu.getRegs();
                            stats.serial_bytes = self.serial.bytes_written;
                            stats.final_rip = final_regs.rip;
                            stats.final_rax = final_regs.rax;
                            return stats;
                        },
                    }
                },
                .mmio => self.handleMmioExit(&run.exit.mmio, &stats),
                .hlt, .shutdown, .system_event => {
                    const final_regs = try self.vcpu.getRegs();
                    stats.serial_bytes = self.serial.bytes_written;
                    stats.final_rip = final_regs.rip;
                    stats.final_rax = final_regs.rax;
                    return stats;
                },
                .fail_entry => {
                    std.debug.print(
                        "KVM_EXIT_FAIL_ENTRY: hw_reason=0x{x} cpu={d}\n",
                        .{
                            run.exit.fail_entry.hardware_entry_failure_reason,
                            run.exit.fail_entry.cpu,
                        },
                    );
                    const final_regs = try self.vcpu.getRegs();
                    stats.final_rip = final_regs.rip;
                    stats.final_rax = final_regs.rax;
                    return stats;
                },
                .internal_error => {
                    std.debug.print(
                        "KVM_EXIT_INTERNAL_ERROR: suberror=0x{x}\n",
                        .{run.exit.internal.suberror},
                    );
                    return stats;
                },
                else => {
                    const final_regs = try self.vcpu.getRegs();
                    stats.final_rip = final_regs.rip;
                    stats.final_rax = final_regs.rax;
                    return stats;
                },
            }
        }
    }

    fn applyVcpuCpuid(self: *MicroVm, vcpu: kvm.Vcpu, vcpu_id: u32) void {
        if (vcpu_id == 0 and self.bsp_cpuid_applied) return;
        var cpuid = kvm.CpuidBuffer.init(kvm.MAX_CPUID_ENTRIES);
        if (self.kvm_handle.getSupportedCpuid(&cpuid)) |nent| {
            cpuid.header.nent = @intCast(nent);
            patchCpuidTopology(cpuid.entries[0..nent], vcpu_id, self.cpu_count);
            const leaf0b_synthesized = ensureCpuidLeaf0b(&cpuid, vcpu_id, self.cpu_count);
            if (self.cpu_count > 1 and vcpu_id == 0) {
                std.debug.print(
                    "[balloon] cpuid topology: cpus={d} leaf0b={s}\n",
                    .{ self.cpu_count, if (leaf0b_synthesized) "synthesized" else "present" },
                );
            }
            if (vcpu.setCpuid2(&cpuid)) |_| {
                if (vcpu_id == 0) self.bsp_cpuid_applied = true;
            } else |_| {}
        } else |_| {}
    }

    fn handleIoExit(
        self: *MicroVm,
        vcpu: kvm.Vcpu,
        io: kvm.RunIo,
        sink: *StdoutSink,
        stats: ?*RunStats,
    ) IoAction {
        self.io_lock.lock();
        defer self.io_lock.unlock();

        if (stats) |s| s.io_exits += 1;
        const data = vcpu.ioData(io);
        if (serial_mod.Serial.ownsPort(io.port)) {
            switch (io.direction) {
                .in => {
                    self.serial.handleIn(io.port, data);
                    if (self.trace_active and self.trace_com1_count < 10) {
                        self.trace_com1_count += 1;
                        std.debug.print(
                            "[trace-resume] com1[{d}] port=0x{x:0>3} dir=in byte=0x{x:0>2} rx_len={d} ier=0x{x:0>2}\r\n",
                            .{
                                self.trace_com1_count,
                                io.port,
                                if (data.len > 0) data[0] else 0,
                                self.serial.rx_len,
                                self.serial.ier,
                            },
                        );
                    }
                    if (@atomicLoad(bool, &self.io_state.stdin_paused, .acquire) and !self.serial.isRxFull()) {
                        @atomicStore(bool, &self.io_state.stdin_paused, false, .release);
                        @atomicStore(bool, &self.io_state.io_ready, true, .seq_cst);
                    }
                },
                .out => {
                    if (self.trace_active and self.trace_com1_count < 10) {
                        self.trace_com1_count += 1;
                        std.debug.print(
                            "[trace-resume] com1[{d}] port=0x{x:0>3} dir=out byte=0x{x:0>2} rx_len={d} ier=0x{x:0>2}\r\n",
                            .{
                                self.trace_com1_count,
                                io.port,
                                if (data.len > 0) data[0] else 0,
                                self.serial.rx_len,
                                self.serial.ier,
                            },
                        );
                    }
                    self.serial.handleOut(io.port, data, sink);
                },
                _ => {},
            }
            self.syncSerialIrq();
        } else if (io.port == acpi_mod.PM1A_CNT_PORT and io.direction == .in) {
            // ACPI PM1a_CNT_BLK: report SCI_EN=0 / clean control register status.
            @memset(data, 0x00);
        } else if (io.port == acpi_mod.PM1A_CNT_PORT and io.direction == .out) {
            if (acpi_mod.isPowerOffWrite(io.port, data)) {
                return .poweroff;
            }
        } else if (io.port == 0x64 and io.direction == .out and data.len > 0 and data[0] == 0xFE) {
            // Keyboard controller reset pulse (used by `reboot=k`).
            return .reset;
        } else if (io.port == 0x64 and io.direction == .in) {
            // i8042 status port: report empty output buffer so PS/2 drain loops exit immediately.
            @memset(data, 0x00);
        } else if (io.direction == .in) {
            @memset(data, 0xFF);
        }
        return .none;
    }

    fn handleMmioExit(self: *MicroVm, mmio: *kvm.RunMmio, stats: ?*RunStats) void {
        self.io_lock.lock();
        defer self.io_lock.unlock();

        if (stats) |s| s.mmio_exits += 1;
        const len: usize = @intCast(@min(mmio.len, 8));
        const slice = mmio.data[0..len];

        // Rebind device pointers so moving MicroVm by value is always safe.
        self.balloon_mmio.device = &self.balloon;
        self.blk_mmio.device = &self.blk;
        self.rng_mmio.device = &self.rng;
        self.net_mmio.device = &self.net;

        if (self.balloon_mmio.ownsAddr(mmio.phys_addr)) {
            if (mmio.is_write != 0) {
                self.balloon_mmio.write(mmio.phys_addr, slice, self.mem.bytes);
            } else {
                self.balloon_mmio.read(mmio.phys_addr, slice);
            }
            self.pulseIrq(BALLOON_IRQ, self.balloon_mmio.irqPending());
        } else if (self.blk_mmio.ownsAddr(mmio.phys_addr)) {
            if (mmio.is_write != 0) {
                self.blk_mmio.write(mmio.phys_addr, slice, self.mem.bytes);
            } else {
                self.blk_mmio.read(mmio.phys_addr, slice);
            }
            self.pulseIrq(BLK_IRQ, self.blk_mmio.irqPending());
        } else if (self.rng_mmio.ownsAddr(mmio.phys_addr)) {
            if (mmio.is_write != 0) {
                self.rng_mmio.write(mmio.phys_addr, slice, self.mem.bytes);
            } else {
                self.rng_mmio.read(mmio.phys_addr, slice);
            }
            self.pulseIrq(RNG_IRQ, self.rng_mmio.irqPending());
        } else if (self.net_mmio.ownsAddr(mmio.phys_addr)) {
            if (mmio.is_write != 0) {
                self.net_mmio.write(mmio.phys_addr, slice, self.mem.bytes);
                if (@atomicLoad(bool, &self.io_state.tap_paused, .acquire) and
                    rxQueueCanAccept(&self.net_mmio.queues[virtio_net.NetDevice.QUEUE_RX], self.mem.bytes))
                {
                    @atomicStore(bool, &self.io_state.tap_paused, false, .release);
                    @atomicStore(bool, &self.io_state.io_ready, true, .seq_cst);
                }
            } else {
                self.net_mmio.read(mmio.phys_addr, slice);
            }
            self.pulseIrq(NET_IRQ, self.net_mmio.irqPending());
        } else if (self.hpet.ownsAddr(mmio.phys_addr)) {
            if (mmio.is_write != 0) {
                self.hpet.write(mmio.phys_addr, slice);
            } else {
                self.hpet.read(mmio.phys_addr, slice);
            }
        } else if (mmio.is_write == 0) {
            @memset(slice, 0);
        }
    }

    fn apVcpuLoop(
        self: *MicroVm,
        ap: kvm.Vcpu,
        vcpu_id: u32,
        ap_stop: *bool,
        tid_slot: *linux.pid_t,
    ) void {
        @atomicStore(linux.pid_t, tid_slot, linux.gettid(), .seq_cst);
        var sink: StdoutSink = .{};

        while (!@atomicLoad(bool, ap_stop, .seq_cst) and !@atomicLoad(bool, &self.quit_requested, .acquire)) {
            const run = ap.run() catch |err| switch (err) {
                error.Interrupted, error.Again => continue,
                else => {
                    std.debug.print(
                        "[balloon] vcpu {d} KVM_RUN failed: {s}\n",
                        .{ vcpu_id, @errorName(err) },
                    );
                    return;
                },
            };
            switch (run.exit_reason) {
                .io => {
                    switch (self.handleIoExit(ap, run.exit.io, &sink, null)) {
                        .none => {},
                        .poweroff, .reset => {
                            @atomicStore(bool, &self.quit_requested, true, .seq_cst);
                            self.io_state.requestWake(&self.vcpu.runState().immediate_exit);
                            return;
                        },
                    }
                },
                .mmio => self.handleMmioExit(&run.exit.mmio, null),
                .hlt => continue,
                .fail_entry => {
                    std.debug.print(
                        "KVM_EXIT_FAIL_ENTRY: vcpu={d} hw_reason=0x{x} cpu={d}\n",
                        .{
                            vcpu_id,
                            run.exit.fail_entry.hardware_entry_failure_reason,
                            run.exit.fail_entry.cpu,
                        },
                    );
                    return;
                },
                .internal_error => {
                    std.debug.print(
                        "KVM_EXIT_INTERNAL_ERROR: vcpu={d} suberror=0x{x}\n",
                        .{ vcpu_id, run.exit.internal.suberror },
                    );
                    return;
                },
                .shutdown, .system_event => {
                    std.debug.print(
                        "[balloon] vcpu {d} exit: {s}\n",
                        .{ vcpu_id, @tagName(run.exit_reason) },
                    );
                    return;
                },
                else => {},
            }
        }
    }
};

test "IoWakeState sets io_ready and immediate_exit atomically and consumes once" {
    var state: IoWakeState = .{};
    var immediate_exit: u8 = 0;

    state.reset(0, 0);
    try std.testing.expect(!state.isReady());
    try std.testing.expect(!state.consumeReady());

    state.requestWake(&immediate_exit);
    try std.testing.expectEqual(@as(u8, 1), immediate_exit);
    try std.testing.expect(state.isReady());
    try std.testing.expect(state.consumeReady());
    try std.testing.expect(!state.isReady());
    try std.testing.expect(!state.consumeReady());
}

test "classifyStdinRevents handles POLLIN, EOF/HUP, and combined flags" {
    try std.testing.expectEqual(PollerAction.wake, classifyStdinRevents(linux.POLL.IN));
    try std.testing.expectEqual(PollerAction.wake, classifyStdinRevents(linux.POLL.IN | linux.POLL.HUP));
    try std.testing.expectEqual(PollerAction.stdin_closed, classifyStdinRevents(linux.POLL.HUP));
    try std.testing.expectEqual(PollerAction.stdin_closed, classifyStdinRevents(linux.POLL.ERR));
    try std.testing.expectEqual(PollerAction.stdin_closed, classifyStdinRevents(linux.POLL.NVAL));
    try std.testing.expectEqual(PollerAction.none, classifyStdinRevents(0));
}

test "IoWakeState reset clears tap pause and close flags" {
    var state: IoWakeState = .{ .tap_closed = true, .tap_paused = true };
    state.reset(0, 0);
    try std.testing.expect(!state.tap_closed);
    try std.testing.expect(!state.tap_paused);
}

test "rxQueueCanAccept checks ready state, bounds, and avail index" {
    var mem: [256]u8 = @splat(0);
    var q = virtio_queue.Queue.init(4);
    q.size = 4;
    q.avail_addr = 16;

    try std.testing.expect(!rxQueueCanAccept(&q, &mem));
    q.ready = true;
    try std.testing.expect(!rxQueueCanAccept(&q, &mem));

    std.mem.writeInt(u16, mem[18..20], 1, .little);
    try std.testing.expect(rxQueueCanAccept(&q, &mem));

    q.avail_addr = 254;
    try std.testing.expect(!rxQueueCanAccept(&q, &mem));
}

test "patchCpuidTopology configures leaf 0x1, 0xB, and 0x1F for single and multi-vCPU" {
    const base_entries = [_]kvm.CpuidEntry2{
        .{ .function = 0x1, .ebx = 0x0720_0801, .edx = 0x178B_FBFF },
        .{ .function = 0xB, .index = 0, .eax = 1, .ebx = 2, .ecx = 0x0100, .edx = 0x99 },
        .{ .function = 0xB, .index = 1, .eax = 5, .ebx = 32, .ecx = 0x0201, .edx = 0x99 },
        .{ .function = 0xB, .index = 2, .eax = 0, .ebx = 0, .ecx = 0x0002, .edx = 0x99 },
        .{ .function = 0x1F, .index = 0, .eax = 1, .ebx = 2, .ecx = 0x0100, .edx = 0x77 },
        .{ .function = 0x1F, .index = 1, .eax = 5, .ebx = 32, .ecx = 0x0201, .edx = 0x77 },
        .{ .function = 0x1F, .index = 2, .eax = 0, .ebx = 0, .ecx = 0x0002, .edx = 0x77 },
    };

    // Single vCPU: HTT bit cleared, logical count = 1, APIC/x2APIC ID = 0.
    var single = base_entries;
    patchCpuidTopology(&single, 0, 1);
    try std.testing.expectEqual(@as(u32, 0x0001_0801), single[0].ebx);
    try std.testing.expectEqual(@as(u32, 0), single[0].edx & (1 << 28));
    try std.testing.expectEqual(@as(u32, 0), single[1].eax);
    try std.testing.expectEqual(@as(u32, 1), single[1].ebx);
    try std.testing.expectEqual(@as(u32, 0), single[1].edx);
    try std.testing.expectEqual(@as(u32, 0), single[2].eax);
    try std.testing.expectEqual(@as(u32, 1), single[2].ebx);
    try std.testing.expectEqual(@as(u32, 0), single[2].edx);
    try std.testing.expectEqual(@as(u32, 0), single[3].edx);
    try std.testing.expectEqual(@as(u32, 0), single[4].edx);
    try std.testing.expectEqual(@as(u32, 0), single[5].edx);
    try std.testing.expectEqual(@as(u32, 0), single[6].edx);

    // 4 vCPUs: HTT set, logical count = 4, APIC/x2APIC IDs = 0..3, shift = 2.
    var vcpu_id: u32 = 0;
    while (vcpu_id < 4) : (vcpu_id += 1) {
        var entries = base_entries;
        entries[0].edx &= ~(@as(u32, 1) << 28); // ensure patch sets HTT
        patchCpuidTopology(&entries, vcpu_id, 4);

        try std.testing.expectEqual(@as(u32, (vcpu_id << 24) | (4 << 16) | 0x0801), entries[0].ebx);
        try std.testing.expect(entries[0].edx & (1 << 28) != 0);

        // Leaf 0xB SMT / Core / Invalid
        try std.testing.expectEqual(@as(u32, 0), entries[1].eax);
        try std.testing.expectEqual(@as(u32, 1), entries[1].ebx);
        try std.testing.expectEqual(vcpu_id, entries[1].edx);
        try std.testing.expectEqual(@as(u32, 2), entries[2].eax);
        try std.testing.expectEqual(@as(u32, 4), entries[2].ebx);
        try std.testing.expectEqual(vcpu_id, entries[2].edx);
        try std.testing.expectEqual(@as(u32, 0), entries[3].eax);
        try std.testing.expectEqual(@as(u32, 0), entries[3].ebx);
        try std.testing.expectEqual(vcpu_id, entries[3].edx);

        // Leaf 0x1F SMT / Core / Invalid
        try std.testing.expectEqual(@as(u32, 0), entries[4].eax);
        try std.testing.expectEqual(@as(u32, 1), entries[4].ebx);
        try std.testing.expectEqual(vcpu_id, entries[4].edx);
        try std.testing.expectEqual(@as(u32, 2), entries[5].eax);
        try std.testing.expectEqual(@as(u32, 4), entries[5].ebx);
        try std.testing.expectEqual(vcpu_id, entries[5].edx);
        try std.testing.expectEqual(vcpu_id, entries[6].edx);
    }

    // Non-power-of-two count (3 CPUs) rounds shift up to 2.
    try std.testing.expectEqual(@as(u32, 0), topologyShift(1));
    try std.testing.expectEqual(@as(u32, 1), topologyShift(2));
    try std.testing.expectEqual(@as(u32, 2), topologyShift(3));
    try std.testing.expectEqual(@as(u32, 2), topologyShift(4));
    try std.testing.expectEqual(@as(u32, 4), topologyShift(16));
}

test "patchCpuidTopology patches leaf 0x4 cores per package and zeroes 0xB/0x1F terminators" {
    var entries = [_]kvm.CpuidEntry2{
        .{ .function = 0x4, .index = 0, .eax = 0x1C00_4121 },
        .{ .function = 0x4, .index = 1, .eax = 0x0000_0000 }, // null cache terminator
        .{ .function = 0xB, .index = 2, .eax = 99, .ebx = 88, .ecx = 0x0002, .edx = 0x55 },
        .{ .function = 0x1F, .index = 2, .eax = 77, .ebx = 66, .ecx = 0x0002, .edx = 0x44 },
    };

    patchCpuidTopology(&entries, 2, 4);

    // Leaf 0x4 subleaf 0: EAX[31:26] = 4 - 1 = 3, low bits preserved.
    try std.testing.expectEqual(@as(u32, (3 << 26) | 0x0000_4121), entries[0].eax);
    // Leaf 0x4 null terminator untouched.
    try std.testing.expectEqual(@as(u32, 0), entries[1].eax);
    // Leaf 0xB and 0x1F level_type == 0 terminators zero eax/ebx and set edx = vcpu_id.
    try std.testing.expectEqual(@as(u32, 0), entries[2].eax);
    try std.testing.expectEqual(@as(u32, 0), entries[2].ebx);
    try std.testing.expectEqual(@as(u32, 2), entries[2].edx);
    try std.testing.expectEqual(@as(u32, 0), entries[3].eax);
    try std.testing.expectEqual(@as(u32, 0), entries[3].ebx);
    try std.testing.expectEqual(@as(u32, 2), entries[3].edx);
}

test "ensureCpuidLeaf0b synthesizes missing 0xB subleaves and raises leaf 0x0 EAX" {
    try std.testing.expectEqual(@as(u32, 1), KVM_CPUID_FLAG_SIGNIFCANT_INDEX);

    var cpuid = kvm.CpuidBuffer.init(2);
    cpuid.entries[0] = .{ .function = 0x0, .eax = 0x7 };
    cpuid.entries[1] = .{ .function = 0x1, .ebx = 0x0004_0800, .edx = 1 << 28 };

    patchCpuidTopology(cpuid.entries[0..cpuid.header.nent], 3, 4);
    try std.testing.expect(ensureCpuidLeaf0b(&cpuid, 3, 4));
    try std.testing.expectEqual(@as(u32, 5), cpuid.header.nent);
    try std.testing.expectEqual(@as(u32, 0xB), cpuid.entries[0].eax);

    const smt = cpuid.entries[2];
    try std.testing.expectEqual(@as(u32, 0xB), smt.function);
    try std.testing.expectEqual(@as(u32, 0), smt.index);
    try std.testing.expectEqual(KVM_CPUID_FLAG_SIGNIFCANT_INDEX, smt.flags);
    try std.testing.expectEqual(@as(u32, 0), smt.eax);
    try std.testing.expectEqual(@as(u32, 1), smt.ebx);
    try std.testing.expectEqual(@as(u32, 0x0100), smt.ecx);
    try std.testing.expectEqual(@as(u32, 3), smt.edx);

    const core = cpuid.entries[3];
    try std.testing.expectEqual(@as(u32, 0xB), core.function);
    try std.testing.expectEqual(@as(u32, 1), core.index);
    try std.testing.expectEqual(KVM_CPUID_FLAG_SIGNIFCANT_INDEX, core.flags);
    try std.testing.expectEqual(@as(u32, 2), core.eax);
    try std.testing.expectEqual(@as(u32, 4), core.ebx);
    try std.testing.expectEqual(@as(u32, 0x0201), core.ecx);
    try std.testing.expectEqual(@as(u32, 3), core.edx);

    const invalid = cpuid.entries[4];
    try std.testing.expectEqual(@as(u32, 0xB), invalid.function);
    try std.testing.expectEqual(@as(u32, 2), invalid.index);
    try std.testing.expectEqual(KVM_CPUID_FLAG_SIGNIFCANT_INDEX, invalid.flags);
    try std.testing.expectEqual(@as(u32, 0), invalid.eax);
    try std.testing.expectEqual(@as(u32, 0), invalid.ebx);
    try std.testing.expectEqual(@as(u32, 0x0002), invalid.ecx);
    try std.testing.expectEqual(@as(u32, 3), invalid.edx);

    // Calling again when all 3 subleaves are valid returns false and adds nothing.
    try std.testing.expect(!ensureCpuidLeaf0b(&cpuid, 3, 4));
    try std.testing.expectEqual(@as(u32, 5), cpuid.header.nent);
}

test "ensureCpuidLeaf0b repairs invalid level_type=0 on subleaf 0 and respects single-vCPU leaf 0x0" {
    var cpuid = kvm.CpuidBuffer.init(2);
    cpuid.entries[0] = .{ .function = 0x0, .eax = 0x7 };
    cpuid.entries[1] = .{ .function = 0xB, .index = 0, .flags = 0, .eax = 9, .ebx = 9, .ecx = 0x0000, .edx = 9 };

    try std.testing.expect(ensureCpuidLeaf0b(&cpuid, 0, 1));
    try std.testing.expectEqual(@as(u32, 4), cpuid.header.nent);
    // Single vCPU does not bump leaf 0x0 EAX.
    try std.testing.expectEqual(@as(u32, 0x7), cpuid.entries[0].eax);
    // Subleaf 0 repaired to valid SMT level.
    try std.testing.expectEqual(@as(u32, 0x0100), cpuid.entries[1].ecx);
    try std.testing.expectEqual(@as(u32, 1), cpuid.entries[1].ebx);
    try std.testing.expectEqual(KVM_CPUID_FLAG_SIGNIFCANT_INDEX, cpuid.entries[1].flags);
}

test "SingleMsrBuf ABI and SAVED_MSR_INDICES list are valid" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(SingleMsrBuf));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(SingleMsrBuf, "entry"));
    try std.testing.expect(SAVED_MSR_INDICES.len <= MAX_LOAD_MSRS);

    var tsc_idx: ?usize = null;
    var tsc_deadline_idx: ?usize = null;
    var apic_base_idx: ?usize = null;
    var wall_clock_idx: ?usize = null;
    var system_time_idx: ?usize = null;
    for (SAVED_MSR_INDICES, 0..) |idx, i| {
        if (idx == MSR_IA32_TSC) tsc_idx = i;
        if (idx == MSR_IA32_TSC_DEADLINE) tsc_deadline_idx = i;
        if (idx == MSR_IA32_APIC_BASE) apic_base_idx = i;
        if (idx == MSR_KVM_WALL_CLOCK_NEW) wall_clock_idx = i;
        if (idx == MSR_KVM_SYSTEM_TIME_NEW) system_time_idx = i;
        for (SAVED_MSR_INDICES[i + 1 ..]) |other| {
            try std.testing.expect(idx != other);
        }
    }
    try std.testing.expect(tsc_idx != null);
    try std.testing.expect(tsc_deadline_idx != null);
    try std.testing.expect(apic_base_idx != null);
    try std.testing.expect(wall_clock_idx != null);
    try std.testing.expect(system_time_idx != null);
    try std.testing.expect(tsc_idx.? < tsc_deadline_idx.?);
    try std.testing.expect(tsc_idx.? < system_time_idx.?);
}

test "serviceAsyncKick drains kick eventfd, executes virtio-blk queue, and signals irq_fd" {
    const flags = irqfd_mod.EFD_NONBLOCK | irqfd_mod.EFD_CLOEXEC;
    const kick_fd = try irqfd_mod.eventfd2(0, flags);
    defer irqfd_mod.close(kick_fd);
    const irq_fd = try irqfd_mod.eventfd2(0, flags);
    defer irqfd_mod.close(irq_fd);

    var disk: [4096]u8 = @splat(0);
    var blk: virtio_blk.BlkDevice = .{
        .backing = .{ .memory = &disk },
        .size_bytes = disk.len,
    };
    var blk_mmio = virtio_mmio.MmioTransport(virtio_blk.BlkDevice).init(&blk, BLK_MMIO_ADDR, BLK_IRQ);
    var guest_mem: [8192]u8 = @splat(0);
    var io_lock: SpinLock = .{};

    var q = &blk_mmio.queues[0];
    q.size = 8;
    q.ready = true;
    q.desc_addr = 0x000;
    q.avail_addr = 0x100;
    q.used_addr = 0x200;

    // Empty kick: drains kick_fd, sets no interrupt status, does not signal irq_fd.
    try irqfd_mod.signal(kick_fd, 1);
    try std.testing.expect(!serviceAsyncKick(
        virtio_blk.BlkDevice,
        &blk_mmio,
        &blk,
        0,
        &guest_mem,
        &io_lock,
        kick_fd,
        irq_fd,
        null,
    ));
    try std.testing.expectEqual(@as(u32, 0), blk_mmio.interrupt_status);
    try std.testing.expectError(error.WouldBlock, irqfd_mod.drain(kick_fd));
    try std.testing.expectError(error.WouldBlock, irqfd_mod.drain(irq_fd));

    // Real write request through eventfd2 -> handleQueue -> interrupt_status -> irq_fd.
    const msg = "async-blk-ok!";
    const hdr_w = virtio_blk.ReqHeader{ .req_type = virtio_blk.VIRTIO_BLK_T_OUT, .reserved = 0, .sector = 1 };
    @memcpy(guest_mem[0x400..0x410], std.mem.asBytes(&hdr_w));
    @memcpy(guest_mem[0x500 .. 0x500 + msg.len], msg);
    guest_mem[0x600] = 0xFF;

    const d0 = virtio_queue.Desc{ .addr = 0x400, .len = 16, .flags = virtio_queue.VRING_DESC_F_NEXT, .next = 1 };
    const d1 = virtio_queue.Desc{ .addr = 0x500, .len = msg.len, .flags = virtio_queue.VRING_DESC_F_NEXT, .next = 2 };
    const d2 = virtio_queue.Desc{ .addr = 0x600, .len = 1, .flags = virtio_queue.VRING_DESC_F_WRITE, .next = 0 };
    @memcpy(guest_mem[0..16], std.mem.asBytes(&d0));
    @memcpy(guest_mem[16..32], std.mem.asBytes(&d1));
    @memcpy(guest_mem[32..48], std.mem.asBytes(&d2));

    std.mem.writeInt(u16, guest_mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, guest_mem[0x104..][0..2], 0, .little);

    try irqfd_mod.signal(kick_fd, 1);
    try std.testing.expect(serviceAsyncKick(
        virtio_blk.BlkDevice,
        &blk_mmio,
        &blk,
        0,
        &guest_mem,
        &io_lock,
        kick_fd,
        irq_fd,
        null,
    ));
    try std.testing.expectEqual(virtio_blk.VIRTIO_BLK_S_OK, guest_mem[0x600]);
    try std.testing.expectEqualStrings(msg, disk[512 .. 512 + msg.len]);
    try std.testing.expectEqual(virtio_mmio.INT_VRING, blk_mmio.interrupt_status);
    try std.testing.expectEqual(@as(u64, 1), blk.requests_served);
    try std.testing.expectEqual(@as(u64, 1), try irqfd_mod.drain(irq_fd));
    try std.testing.expectError(error.WouldBlock, irqfd_mod.drain(kick_fd));
}
