//! `balloon` — a Firecracker-style microVM runner on `/dev/kvm` in pure Zig (zero libc).

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const vm_mod = @import("vm.zig");
const snapshot_mod = @import("snapshot.zig");
const snapshot_v2 = @import("snapshot_v2.zig");
const ctl_client = @import("ctl_client.zig");
const config_mod = @import("config.zig");
const virtio_net = @import("virtio/net.zig");

const DEFAULT_MEM_MIB: usize = 64;
const MAX_IMAGE_BYTES: usize = 256 * 1024 * 1024;
const MAX_CONFIG_BYTES: usize = 1 * 1024 * 1024;
const DEFAULT_CMDLINE: []const u8 = "console=ttyS0 reboot=k panic=1 pci=off";

const Action = enum {
    demo,
    elf,
    linux,
    limine,
    restore,
    restore_v2,
    check,
};

fn printUsage() void {
    std.debug.print(
        \\balloon — Firecracker-style /dev/kvm microVM runner in pure Zig
        \\
        \\Usage:
        \\  balloon                              Boot the M0 64-bit long-mode guest
        \\  balloon --mode <long64|real16>       Boot an M0 built-in guest payload
        \\  balloon --elf <path>                 Boot a freestanding x86_64 ELF64 binary
        \\  balloon --kernel <vmlinux> [opts]    Boot an uncompressed Linux ELF64 kernel
        \\  balloon --config <vm.json> [opts]    Load Firecracker-style JSON config (later flags override)
        \\  balloon --limine <kernel.elf>        Boot a higher-half Limine v6 kernel (e.g. Duke!)
        \\  balloon ctl <sock> <command...>      Send a live command to --api-sock and print JSON reply
        \\  balloon --check                      Probe /dev/kvm API version and capabilities
        \\  balloon --help                       Show this message
        \\
        \\Options:
        \\  --config <path>      Load VM settings from a JSON file (flags after --config override)
        \\  --initrd <path>      Optional initramfs image (with --kernel)
        \\  --disk <path>        Attach a raw disk image as virtio-blk (0xd0001000, IRQ 6)
        \\  --disk-ro            Mount --disk read-only
        \\  --tap <ifname>       Attach a Linux TAP device as virtio-net (0xd0003000, IRQ 8)
        \\  --mac <addr>         Set virtio-net guest MAC (xx:xx:xx:xx:xx:xx)
        \\  --cpus <N>           Number of guest vCPUs (1..16, default: 1)
        \\  --jail               Enable seccomp-bpf syscall allowlist before KVM_RUN
        \\  --async-virtio       Use ioeventfd + irqfd fast path for virtio-blk/virtio-net
        \\  --save-snapshot <p>     Save VM snapshot on exit (BLNSNAP1 format)
        \\  --load-snapshot <p>     Restore and resume VM from a BLNSNAP1 snapshot file
        \\  --save-snapshot-v2 <p>  Save sparse VM snapshot on exit (BLNSNAP2 format)
        \\  --load-snapshot-v2 <p>  Restore and resume VM from a BLNSNAP2 snapshot file
        \\  --trace-resume          Print bounded serial/IRQ/MSR resume diagnostics to stderr
        \\  --cmdline <string>      Kernel command line (default: "{s}")
        \\  --memory <MiB>          Guest RAM size in MiB (default: {d})
        \\  --balloon <MiB>         Initial virtio-balloon inflate target in MiB (default: 0)
        \\  --api-sock <path>       UNIX control socket (status, inflate, deflate, set, snapshot, snapshot-v2, quit)
        \\
    , .{ DEFAULT_CMDLINE, DEFAULT_MEM_MIB });
}

fn printError(err: anyerror) void {
    switch (err) {
        error.PermissionDenied => std.debug.print(
            \\error: permission denied opening /dev/kvm.
            \\hint:  run `sudo usermod -aG kvm $USER` (then re-login or `newgrp kvm`),
            \\       or run once with `sudo ./zig-out/bin/balloon`.
            \\
        , .{}),
        error.DeviceNotFound => std.debug.print(
            "error: /dev/kvm not found. Is KVM / nested virtualization enabled?\n",
            .{},
        ),
        error.UnsupportedApiVersion => std.debug.print(
            "error: unsupported KVM API version (expected {d}).\n",
            .{kvm.API_VERSION},
        ),
        else => std.debug.print("error: {s}\n", .{@errorName(err)}),
    }
}

fn nextArg(args: []const []const u8, i: *usize, flag: []const u8) []const u8 {
    if (i.* + 1 >= args.len) {
        std.debug.print("error: {s} requires a value\n", .{flag});
        std.process.exit(1);
    }
    i.* += 1;
    return args[i.*];
}

fn writeStdout(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(linux.STDOUT_FILENO, bytes[written..].ptr, bytes.len - written);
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

fn runCtl(args: []const []const u8) noreturn {
    if (args.len < 4) {
        std.debug.print(
            "error: usage: balloon ctl <sock> <status|inflate|deflate|set|snapshot|snapshot-v2|quit> [arg]\n",
            .{},
        );
        std.process.exit(1);
    }

    const sock_path = args[2];
    var cmd_buf: [256]u8 = undefined;
    var cmd_len: usize = 0;
    for (args[3..], 0..) |part, idx| {
        if (idx > 0) {
            if (cmd_len + 1 > cmd_buf.len) {
                std.debug.print("error: CommandTooLong\n", .{});
                std.process.exit(1);
            }
            cmd_buf[cmd_len] = ' ';
            cmd_len += 1;
        }
        if (cmd_len + part.len > cmd_buf.len) {
            std.debug.print("error: CommandTooLong\n", .{});
            std.process.exit(1);
        }
        @memcpy(cmd_buf[cmd_len .. cmd_len + part.len], part);
        cmd_len += part.len;
    }

    var reply_buf: [4096]u8 = undefined;
    const reply = ctl_client.sendCommand(sock_path, cmd_buf[0..cmd_len], &reply_buf) catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    writeStdout(reply);
    if (reply.len > 0 and reply[reply.len - 1] != '\n') {
        writeStdout("\n");
    }
    std.process.exit(0);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len >= 2 and std.mem.eql(u8, args[1], "ctl")) {
        runCtl(args);
    }

    var action: Action = .demo;
    var mode: vm_mod.BootMode = .long64;
    var elf_path: ?[]const u8 = null;
    var kernel_path: ?[]const u8 = null;
    var initrd_path: ?[]const u8 = null;
    var disk_path: ?[]const u8 = null;
    var disk_ro = false;
    var tap_name: ?[]const u8 = null;
    var mac_addr: ?[6]u8 = null;
    var save_snap_path: ?[]const u8 = null;
    var load_snap_path: ?[]const u8 = null;
    var save_snap_v2_path: ?[]const u8 = null;
    var load_snap_v2_path: ?[]const u8 = null;
    var api_sock_path: ?[]const u8 = null;
    var cmdline: []const u8 = DEFAULT_CMDLINE;
    var mem_mib: usize = DEFAULT_MEM_MIB;
    var balloon_mib: usize = 0;
    var cpu_count: u32 = 1;
    var enable_jail = false;
    var async_virtio = false;
    var trace_resume = false;
    var limine_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--check")) {
            action = .check;
        } else if (std.mem.eql(u8, arg, "--config")) {
            const path = nextArg(args, &i, "--config");
            const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(MAX_CONFIG_BYTES)) catch |err| {
                std.debug.print("error: failed to read config `{s}`: {s}\n", .{ path, @errorName(err) });
                std.process.exit(1);
            };
            const parsed = config_mod.parse(arena, bytes) catch |err| {
                std.debug.print("error: failed to parse config `{s}`: {s}\n", .{ path, @errorName(err) });
                std.process.exit(1);
            };
            const cfg = parsed.value;
            if (cfg.elf) |v| {
                elf_path = v;
                action = .elf;
            }
            if (cfg.limine) |v| {
                limine_path = v;
                action = .limine;
            }
            if (cfg.kernel) |v| {
                kernel_path = v;
                action = .linux;
            }
            if (cfg.load_snapshot_v2) |v| {
                load_snap_v2_path = v;
                action = .restore_v2;
            }
            if (cfg.initrd) |v| initrd_path = v;
            if (cfg.cmdline) |v| cmdline = v;
            if (cfg.memory_mib) |v| {
                if (v < 2) {
                    std.debug.print("error: config memory_mib must be at least 2 MiB\n", .{});
                    std.process.exit(1);
                }
                mem_mib = v;
            }
            if (cfg.cpus) |v| {
                if (v == 0 or v > 16) {
                    std.debug.print("error: config cpus must be between 1 and 16\n", .{});
                    std.process.exit(1);
                }
                cpu_count = v;
            }
            if (cfg.balloon_mib) |v| balloon_mib = v;
            if (cfg.disk) |v| disk_path = v;
            if (cfg.disk_ro) |v| disk_ro = v;
            if (cfg.tap) |v| tap_name = v;
            if (cfg.mac) |v| {
                mac_addr = virtio_net.parseMac(v) orelse {
                    std.debug.print("error: invalid config mac value `{s}` (expected xx:xx:xx:xx:xx:xx)\n", .{v});
                    std.process.exit(1);
                };
            }
            if (cfg.api_sock) |v| api_sock_path = v;
            if (cfg.jail) |v| enable_jail = v;
            if (cfg.async_virtio) |v| async_virtio = v;
            if (cfg.save_snapshot_v2) |v| save_snap_v2_path = v;
            if (cfg.trace_resume) |v| trace_resume = v;
        } else if (std.mem.eql(u8, arg, "--mode")) {
            const val = nextArg(args, &i, "--mode");
            action = .demo;
            if (std.mem.eql(u8, val, "long64")) {
                mode = .long64;
            } else if (std.mem.eql(u8, val, "real16")) {
                mode = .real16;
            } else {
                std.debug.print("error: unknown mode `{s}` (expected `long64` or `real16`)\n", .{val});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--elf")) {
            elf_path = nextArg(args, &i, "--elf");
            action = .elf;
        } else if (std.mem.eql(u8, arg, "--limine")) {
            limine_path = nextArg(args, &i, "--limine");
            action = .limine;
        } else if (std.mem.eql(u8, arg, "--cpus")) {
            const val = nextArg(args, &i, "--cpus");
            cpu_count = std.fmt.parseInt(u32, val, 10) catch {
                std.debug.print("error: invalid --cpus value `{s}`\n", .{val});
                std.process.exit(1);
            };
            if (cpu_count == 0 or cpu_count > 16) {
                std.debug.print("error: --cpus must be between 1 and 16\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--jail")) {
            enable_jail = true;
        } else if (std.mem.eql(u8, arg, "--async-virtio")) {
            async_virtio = true;
        } else if (std.mem.eql(u8, arg, "--trace-resume")) {
            trace_resume = true;
        } else if (std.mem.eql(u8, arg, "--kernel")) {
            kernel_path = nextArg(args, &i, "--kernel");
            action = .linux;
        } else if (std.mem.eql(u8, arg, "--initrd")) {
            initrd_path = nextArg(args, &i, "--initrd");
        } else if (std.mem.eql(u8, arg, "--disk")) {
            disk_path = nextArg(args, &i, "--disk");
        } else if (std.mem.eql(u8, arg, "--disk-ro")) {
            disk_ro = true;
        } else if (std.mem.eql(u8, arg, "--tap")) {
            tap_name = nextArg(args, &i, "--tap");
        } else if (std.mem.eql(u8, arg, "--mac")) {
            const val = nextArg(args, &i, "--mac");
            mac_addr = virtio_net.parseMac(val) orelse {
                std.debug.print("error: invalid --mac value `{s}` (expected xx:xx:xx:xx:xx:xx)\n", .{val});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--save-snapshot")) {
            save_snap_path = nextArg(args, &i, "--save-snapshot");
        } else if (std.mem.eql(u8, arg, "--load-snapshot")) {
            load_snap_path = nextArg(args, &i, "--load-snapshot");
            action = .restore;
        } else if (std.mem.eql(u8, arg, "--save-snapshot-v2")) {
            save_snap_v2_path = nextArg(args, &i, "--save-snapshot-v2");
        } else if (std.mem.eql(u8, arg, "--load-snapshot-v2")) {
            load_snap_v2_path = nextArg(args, &i, "--load-snapshot-v2");
            action = .restore_v2;
        } else if (std.mem.eql(u8, arg, "--api-sock")) {
            api_sock_path = nextArg(args, &i, "--api-sock");
        } else if (std.mem.eql(u8, arg, "--cmdline")) {
            cmdline = nextArg(args, &i, "--cmdline");
        } else if (std.mem.eql(u8, arg, "--memory")) {
            const val = nextArg(args, &i, "--memory");
            mem_mib = std.fmt.parseInt(usize, val, 10) catch {
                std.debug.print("error: invalid --memory value `{s}`\n", .{val});
                std.process.exit(1);
            };
            if (mem_mib < 2) {
                std.debug.print("error: --memory must be at least 2 MiB\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--balloon")) {
            const val = nextArg(args, &i, "--balloon");
            balloon_mib = std.fmt.parseInt(usize, val, 10) catch {
                std.debug.print("error: invalid --balloon value `{s}`\n", .{val});
                std.process.exit(1);
            };
        } else {
            std.debug.print("error: unknown argument `{s}`\n", .{arg});
            printUsage();
            std.process.exit(1);
        }
    }

    if (action == .check) {
        const k = kvm.Kvm.open() catch |err| {
            printError(err);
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

    const enable_irqchip = (action == .linux or action == .limine or action == .restore or action == .restore_v2);
    const effective_mem_bytes: usize = if (action == .restore) blk: {
        const snap_size = snapshot_mod.peekMemSize(load_snap_path.?) catch |err| {
            std.debug.print("error: failed to read snapshot header `{s}`: {s}\n", .{ load_snap_path.?, @errorName(err) });
            std.process.exit(1);
        };
        break :blk @intCast(snap_size);
    } else if (action == .restore_v2) blk: {
        const snap_size = snapshot_v2.peekMemSize(load_snap_v2_path.?) catch |err| {
            std.debug.print("error: failed to read BLNSNAP2 snapshot header `{s}`: {s}\n", .{ load_snap_v2_path.?, @errorName(err) });
            std.process.exit(1);
        };
        break :blk @intCast(snap_size);
    } else mem_mib * 1024 * 1024;
    var microvm = vm_mod.MicroVm.init(effective_mem_bytes, enable_irqchip) catch |err| {
        printError(err);
        std.process.exit(1);
    };
    defer microvm.deinit();
    microvm.cpu_count = cpu_count;
    microvm.enable_jail = enable_jail;
    microvm.async_virtio = async_virtio;
    microvm.trace_resume = trace_resume;

    if (disk_path) |p| {
        microvm.attachDisk(p, disk_ro) catch |err| {
            std.debug.print("error: failed to attach disk `{s}`: {s}\n", .{ p, @errorName(err) });
            std.process.exit(1);
        };
    }

    if (tap_name) |t| {
        microvm.attachTap(t) catch |err| {
            std.debug.print("error: failed to attach tap `{s}`: {s}\n", .{ t, @errorName(err) });
            std.process.exit(1);
        };
    }

    if (mac_addr) |mac| {
        microvm.setMac(mac);
    }

    if (api_sock_path) |p| {
        microvm.attachControlSocket(p) catch |err| {
            std.debug.print("error: failed to bind control socket `{s}`: {s}\n", .{ p, @errorName(err) });
            std.process.exit(1);
        };
    }

    if (balloon_mib > 0) {
        const target_pages: u32 = @intCast((balloon_mib * 1024 * 1024) / 4096);
        microvm.balloon.num_pages = target_pages;
        microvm.balloon_mmio.notifyConfigChange();
    }

    const stats = switch (action) {
        .demo => microvm.bootDemo(mode),
        .elf => blk: {
            const image = std.Io.Dir.cwd().readFileAlloc(init.io, elf_path.?, arena, .limited(MAX_IMAGE_BYTES)) catch |err| {
                std.debug.print("error: failed to read `{s}`: {s}\n", .{ elf_path.?, @errorName(err) });
                std.process.exit(1);
            };
            break :blk microvm.bootElf(image);
        },
        .linux => blk: {
            const kernel = std.Io.Dir.cwd().readFileAlloc(init.io, kernel_path.?, arena, .limited(MAX_IMAGE_BYTES)) catch |err| {
                std.debug.print("error: failed to read kernel `{s}`: {s}\n", .{ kernel_path.?, @errorName(err) });
                std.process.exit(1);
            };
            const initrd: ?[]const u8 = if (initrd_path) |p|
                std.Io.Dir.cwd().readFileAlloc(init.io, p, arena, .limited(MAX_IMAGE_BYTES)) catch |err| {
                    std.debug.print("error: failed to read initrd `{s}`: {s}\n", .{ p, @errorName(err) });
                    std.process.exit(1);
                }
            else
                null;
            break :blk microvm.bootLinux(kernel, initrd, cmdline);
        },
        .limine => blk: {
            const image = std.Io.Dir.cwd().readFileAlloc(init.io, limine_path.?, arena, .limited(MAX_IMAGE_BYTES)) catch |err| {
                std.debug.print("error: failed to read Limine kernel `{s}`: {s}\n", .{ limine_path.?, @errorName(err) });
                std.process.exit(1);
            };
            break :blk microvm.bootLimine(image);
        },
        .restore => microvm.resumeSnapshot(load_snap_path.?),
        .restore_v2 => microvm.resumeSnapshotV2(load_snap_v2_path.?),
        .check => unreachable,
    } catch |err| {
        printError(err);
        std.process.exit(1);
    };

    if (save_snap_path) |p| {
        microvm.saveSnapshot(p) catch |err| {
            std.debug.print("error: failed to save snapshot `{s}`: {s}\n", .{ p, @errorName(err) });
            std.process.exit(1);
        };
    }

    if (save_snap_v2_path) |p| {
        _ = microvm.saveSnapshotV2(p) catch |err| {
            std.debug.print("error: failed to save BLNSNAP2 snapshot `{s}`: {s}\n", .{ p, @errorName(err) });
            std.process.exit(1);
        };
    }

    std.debug.print(
        \\[balloon] action={s} mem={d}MiB exit={s} io_exits={d} mmio_exits={d} serial_bytes={d} rip=0x{x} rax=0x{x}
        \\
    , .{
        @tagName(action),
        effective_mem_bytes / (1024 * 1024),
        @tagName(stats.exit_reason),
        stats.io_exits,
        stats.mmio_exits,
        stats.serial_bytes,
        stats.final_rip,
        stats.final_rax,
    });
}

test {
    _ = @import("kvm.zig");
    _ = @import("vm.zig");
    _ = @import("elf.zig");
    _ = @import("linux_boot.zig");
    _ = @import("serial.zig");
    _ = @import("x86_64.zig");
    _ = @import("control.zig");
    _ = @import("ctl_client.zig");
    _ = @import("config.zig");
    _ = @import("snapshot.zig");
    _ = @import("seccomp.zig");
    _ = @import("limine.zig");
    _ = @import("acpi.zig");
    _ = @import("hpet.zig");
    _ = @import("termios.zig");
    _ = @import("mptable.zig");
    _ = @import("limine_mp.zig");
    _ = @import("snapshot_v2.zig");
    _ = @import("irqfd.zig");
    _ = @import("virtio/queue.zig");
    _ = @import("virtio/mmio.zig");
    _ = @import("virtio/balloon.zig");
    _ = @import("virtio/blk.zig");
    _ = @import("virtio/rng.zig");
    _ = @import("virtio/net.zig");
}
