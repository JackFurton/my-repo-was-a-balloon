//! MicroVM orchestration: guest memory, irqchip/PIT2, CPUID, ELF/Linux loaders, and KVM_RUN loop.

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const elf = @import("elf.zig");
const linux_boot = @import("linux_boot.zig");
const serial_mod = @import("serial.zig");
const x86_64 = @import("x86_64.zig");
const virtio_mmio = @import("virtio/mmio.zig");
const virtio_balloon = @import("virtio/balloon.zig");
const virtio_blk = @import("virtio/blk.zig");
const virtio_rng = @import("virtio/rng.zig");
const virtio_net = @import("virtio/net.zig");
const control_mod = @import("control.zig");
const snapshot_mod = @import("snapshot.zig");
const limine_mod = @import("limine.zig");
const seccomp_mod = @import("seccomp.zig");
const acpi_mod = @import("acpi.zig");
const hpet_mod = @import("hpet.zig");
const termios_mod = @import("termios.zig");

pub const BALLOON_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR;
pub const BALLOON_IRQ: u32 = 5;
pub const BLK_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + virtio_mmio.MMIO_STRIDE;
pub const BLK_IRQ: u32 = 6;
pub const RNG_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + 2 * virtio_mmio.MMIO_STRIDE;
pub const RNG_IRQ: u32 = 7;
pub const NET_MMIO_ADDR: u64 = virtio_mmio.MMIO_BASE_ADDR + 3 * virtio_mmio.MMIO_STRIDE;
pub const NET_IRQ: u32 = 8;

const PAGES_PER_MIB: u32 = (1024 * 1024) / 4096;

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

pub const VmError = kvm.KvmError || elf.ElfError || linux_boot.BootError || acpi_mod.AcpiError;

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
    has_irqchip: bool = false,
    interactive_serial: bool = false,
    escape_state: termios_mod.EscapeState = .{},
    enable_jail: bool = false,
    cpu_count: u32 = 1,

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

        // Populate guest CPUID from host-supported leaves.
        var cpuid = kvm.CpuidBuffer.init(kvm.MAX_CPUID_ENTRIES);
        if (k.getSupportedCpuid(&cpuid)) |_| {
            vcpu.setCpuid2(&cpuid) catch {};
        } else |_| {}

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
        try self.vcpu.setSregs(meta.sregs);
        try self.vcpu.setRegs(meta.regs);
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
            .quit => {
                self.quit_requested = true;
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

        try self.vcpu.setSregs(sregs);
        try self.vcpu.setRegs(regs);

        return self.runLoop();
    }

    /// Loads any x86_64 ELF64 binary into guest RAM and starts it in 64-bit long mode.
    pub fn bootElf(self: *MicroVm, elf_image: []const u8) VmError!RunStats {
        const loaded = try elf.loadElf64(elf_image, self.mem.bytes);

        var sregs = try self.vcpu.getSregs();
        x86_64.setupLongMode(self.mem.bytes, &sregs);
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

        var sregs = try self.vcpu.getSregs();
        x86_64.setupLongMode(self.mem.bytes, &sregs);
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
        const acpi_size = std.mem.alignForward(
            u64,
            acpi_layout.hpet_addr + @sizeOf(acpi_mod.HpetTable) - acpi_mod.DEFAULT_ACPI_BASE,
            0x1000,
        );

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
        var fds = [_]linux.pollfd{.{
            .fd = linux.STDIN_FILENO,
            .events = linux.POLL.IN,
            .revents = 0,
        }};
        const rc = linux.poll(&fds, 1, 0);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return;
        if (fds[0].revents & linux.POLL.IN == 0) return;

        var buf: [64]u8 = undefined;
        const n_rc = linux.read(linux.STDIN_FILENO, &buf, buf.len);
        if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) return;

        for (buf[0..n_rc]) |b| {
            switch (self.escape_state.feed(b)) {
                .none => {},
                .quit => {
                    self.quit_requested = true;
                    break;
                },
                .help => writeAll(linux.STDERR_FILENO, termios_mod.ESCAPE_HELP),
                .forward_one => |out| {
                    if (!self.serial.enqueueRx(out)) break;
                },
                .forward_two => |pair| {
                    if (!self.serial.enqueueRx(pair[0])) break;
                    if (!self.serial.enqueueRx(pair[1])) break;
                },
            }
        }
        self.syncSerialIrq();
    }

    fn syncSerialIrq(self: *MicroVm) void {
        if (!self.has_irqchip) return;
        if (self.serial.needsIrq()) {
            self.vm.setIrqLine(serial_mod.COM1_IRQ, 1) catch {};
            self.vm.setIrqLine(serial_mod.COM1_IRQ, 0) catch {};
        }
    }

    fn runLoop(self: *MicroVm) kvm.KvmError!RunStats {
        if (self.interactive_serial) {
            std.debug.print("[balloon] serial console active (Ctrl-A x to quit)\n", .{});
        }
        var raw_guard = if (self.interactive_serial) termios_mod.enableRawMode(linux.STDIN_FILENO) else null;
        defer if (raw_guard) |*g| g.restore();

        if (self.enable_jail) {
            seccomp_mod.install() catch return error.IoctlFailed;
        }

        // Spin up secondary AP vCPUs if --cpus > 1 (requires irqchip/LAPIC).
        var ap_threads: [15]?std.Thread = @splat(null);
        var ap_vcpus: [15]?kvm.Vcpu = @splat(null);
        defer {
            for (ap_threads) |maybe_t| {
                if (maybe_t) |t| t.join();
            }
            for (ap_vcpus) |maybe_v| {
                if (maybe_v) |v| v.close();
            }
        }
        if (self.has_irqchip and self.cpu_count > 1) {
            const extra = @min(self.cpu_count - 1, 15);
            var idx: u32 = 0;
            while (idx < extra) : (idx += 1) {
                const vcpu_id = idx + 1;
                const ap = self.vm.createVcpu(vcpu_id) catch continue;
                var cpuid = kvm.CpuidBuffer.init(kvm.MAX_CPUID_ENTRIES);
                if (self.kvm_handle.getSupportedCpuid(&cpuid)) |nent| {
                    var j: usize = 0;
                    while (j < nent) : (j += 1) {
                        if (cpuid.entries[j].function == 1) {
                            // Patch initial APIC ID into EBX[31:24].
                            cpuid.entries[j].ebx = (cpuid.entries[j].ebx & 0x00FF_FFFF) | (vcpu_id << 24);
                        }
                    }
                    ap.setCpuid2(&cpuid) catch {};
                } else |_| {}
                ap_vcpus[idx] = ap;
                ap_threads[idx] = std.Thread.spawn(.{}, apVcpuLoop, .{ self, ap }) catch null;
            }
        }

        var stats: RunStats = .{ .exit_reason = .unknown };
        var sink: StdoutSink = .{};
        var iter: usize = 0;

        while (true) : (iter += 1) {
            if ((iter & 0xFF) == 0) {
                if (self.interactive_serial) self.pollHostStdin();
                if (self.control) |*ctrl| ctrl.pollOnce(self);
                if (self.net.tap_fd != null or self.net.lb_len > 0) {
                    self.net_mmio.device = &self.net;
                    if (self.net.drainRx(&self.net_mmio.queues[virtio_net.NetDevice.QUEUE_RX], self.mem.bytes)) {
                        self.net_mmio.interrupt_status |= virtio_mmio.INT_VRING;
                        self.pulseIrq(NET_IRQ, true);
                    }
                }
                if (self.quit_requested) {
                    const final_regs = try self.vcpu.getRegs();
                    stats.serial_bytes = self.serial.bytes_written;
                    stats.final_rip = final_regs.rip;
                    stats.final_rax = final_regs.rax;
                    return stats;
                }
            }

            const run = try self.vcpu.run();
            stats.exit_reason = run.exit_reason;

            switch (run.exit_reason) {
                .io => {
                    stats.io_exits += 1;
                    const io = run.exit.io;
                    const data = self.vcpu.ioData(io);
                    if (serial_mod.Serial.ownsPort(io.port)) {
                        switch (io.direction) {
                            .in => self.serial.handleIn(io.port, data),
                            .out => self.serial.handleOut(io.port, data, &sink),
                            _ => {},
                        }
                        self.syncSerialIrq();
                    } else if (io.port == 0x64 and io.direction == .out and data.len > 0 and data[0] == 0xFE) {
                        // Keyboard controller reset pulse (used by `reboot=k`).
                        const final_regs = try self.vcpu.getRegs();
                        stats.serial_bytes = self.serial.bytes_written;
                        stats.final_rip = final_regs.rip;
                        stats.final_rax = final_regs.rax;
                        return stats;
                    } else if (io.port == 0x64 and io.direction == .in) {
                        // i8042 status port: report empty output buffer so PS/2 drain loops exit immediately.
                        @memset(data, 0x00);
                    } else if (io.direction == .in) {
                        @memset(data, 0xFF);
                    }
                },
                .mmio => {
                    stats.mmio_exits += 1;
                    const mmio = &run.exit.mmio;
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
                },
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

    fn apVcpuLoop(self: *MicroVm, ap: kvm.Vcpu) void {
        while (!self.quit_requested) {
            const run = ap.run() catch return;
            switch (run.exit_reason) {
                .hlt, .shutdown, .system_event, .fail_entry, .internal_error => return,
                else => {},
            }
        }
    }
};
