//! MicroVM orchestration: guest memory mapping, vCPU setup, and KVM_RUN loop.

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const serial_mod = @import("serial.zig");
const x86_64 = @import("x86_64.zig");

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

    pub fn init(mem_size_bytes: usize) kvm.KvmError!MicroVm {
        const k = try kvm.Kvm.open();
        errdefer k.close();

        const vm = try k.createVm();
        errdefer vm.close();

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

        return .{
            .kvm_handle = k,
            .vm = vm,
            .vcpu = vcpu,
            .mem = mem,
        };
    }

    pub fn deinit(self: *MicroVm) void {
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

    fn runLoop(self: *MicroVm) kvm.KvmError!RunStats {
        var stats: RunStats = .{ .exit_reason = .unknown };
        var sink: StdoutSink = .{};

        while (true) {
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
                    } else if (io.direction == .in) {
                        @memset(data, 0xFF);
                    }
                },
                .mmio => {
                    stats.mmio_exits += 1;
                },
                .hlt, .shutdown => {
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
};
