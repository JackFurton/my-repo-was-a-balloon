//! `balloon` — a Firecracker-style microVM runner on `/dev/kvm` in pure Zig (zero libc).

const std = @import("std");
const kvm = @import("kvm.zig");
const vm_mod = @import("vm.zig");

const DEFAULT_MEM_MIB: usize = 16;

fn printUsage() void {
    std.debug.print(
        \\balloon — Firecracker-style /dev/kvm microVM runner in pure Zig
        \\
        \\Usage:
        \\  balloon                  Boot the M0 64-bit long-mode guest
        \\  balloon --mode long64    Boot the M0 64-bit long-mode guest
        \\  balloon --mode real16    Boot the M0 16-bit real-mode guest
        \\  balloon --check          Probe /dev/kvm API version and capabilities
        \\  balloon --help           Show this message
        \\
    , .{});
}

fn printKvmHelp(err: kvm.KvmError) void {
    switch (err) {
        error.PermissionDenied => std.debug.print(
            \\error: permission denied opening /dev/kvm.
            \\hint:  run `sudo usermod -aG kvm $USER` (then re-login or `newgrp kvm`),
            \\       or run once with `sudo ./zig-out/bin/balloon`.
            \\
        , .{}),
        error.DeviceNotFound => std.debug.print(
            \\error: /dev/kvm not found. Is KVM / nested virtualization enabled?
            \\
        , .{}),
        error.UnsupportedApiVersion => std.debug.print(
            \\error: unsupported KVM API version (expected {d}).
            \\
        , .{kvm.API_VERSION}),
        else => std.debug.print("error: KVM failed: {s}\n", .{@errorName(err)}),
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var mode: vm_mod.BootMode = .long64;
    var check_only = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, arg, "--mode")) {
            if (i + 1 >= args.len) {
                std.debug.print("error: --mode requires `long64` or `real16`\n", .{});
                std.process.exit(1);
            }
            i += 1;
            if (std.mem.eql(u8, args[i], "long64")) {
                mode = .long64;
            } else if (std.mem.eql(u8, args[i], "real16")) {
                mode = .real16;
            } else {
                std.debug.print("error: unknown mode `{s}` (expected `long64` or `real16`)\n", .{args[i]});
                std.process.exit(1);
            }
        } else {
            std.debug.print("error: unknown argument `{s}`\n", .{arg});
            printUsage();
            std.process.exit(1);
        }
    }

    if (check_only) {
        const k = kvm.Kvm.open() catch |err| {
            printKvmHelp(err);
            std.process.exit(1);
        };
        defer k.close();

        std.debug.print(
            \\kvm: api_version={d} vcpu_mmap_size={d} irqchip={d} user_memory={d} pit2={d} set_tss_addr={d}
            \\
        , .{
            try k.getApiVersion(),
            try k.getVcpuMmapSize(),
            try k.checkExtension(.irqchip),
            try k.checkExtension(.user_memory),
            try k.checkExtension(.pit2),
            try k.checkExtension(.set_tss_addr),
        });
        return;
    }

    var microvm = vm_mod.MicroVm.init(DEFAULT_MEM_MIB * 1024 * 1024) catch |err| {
        printKvmHelp(err);
        std.process.exit(1);
    };
    defer microvm.deinit();

    const stats = microvm.bootDemo(mode) catch |err| {
        printKvmHelp(err);
        std.process.exit(1);
    };

    std.debug.print(
        \\[balloon] mode={s} exit={s} io_exits={d} serial_bytes={d} rip=0x{x} rax=0x{x}
        \\
    , .{
        @tagName(mode),
        @tagName(stats.exit_reason),
        stats.io_exits,
        stats.serial_bytes,
        stats.final_rip,
        stats.final_rax,
    });
}

test {
    _ = @import("kvm.zig");
    _ = @import("serial.zig");
    _ = @import("x86_64.zig");
}
