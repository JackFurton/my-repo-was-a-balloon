//! Firecracker-style JSON VM configuration loader (`--config vm.json`).

const std = @import("std");

pub const VmConfig = struct {
    kernel: ?[]const u8 = null,
    initrd: ?[]const u8 = null,
    cmdline: ?[]const u8 = null,
    memory_mib: ?usize = null,
    cpus: ?u32 = null,
    balloon_mib: ?usize = null,
    disk: ?[]const u8 = null,
    disk_ro: ?bool = null,
    tap: ?[]const u8 = null,
    mac: ?[]const u8 = null,
    api_sock: ?[]const u8 = null,
    jail: ?bool = null,
    save_snapshot_v2: ?[]const u8 = null,
    load_snapshot_v2: ?[]const u8 = null,
    limine: ?[]const u8 = null,
    elf: ?[]const u8 = null,
    trace_resume: ?bool = null,
    async_virtio: ?bool = null,
};

/// Parses a JSON VM configuration document into `VmConfig`.
/// Unknown fields are ignored so users can embed comments or metadata.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(VmConfig) {
    return std.json.parseFromSlice(VmConfig, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

test "parse full VmConfig" {
    const json =
        \\{
        \\  "kernel": ".balloon-demo/vmlinux",
        \\  "initrd": ".balloon-demo/initramfs.cpio.gz",
        \\  "cmdline": "console=ttyS0 reboot=k panic=1 pci=off",
        \\  "memory_mib": 256,
        \\  "cpus": 4,
        \\  "balloon_mib": 64,
        \\  "disk": ".balloon-demo/alpine-rootfs.ext4",
        \\  "disk_ro": true,
        \\  "tap": "tap0",
        \\  "mac": "52:54:00:ba:11:01",
        \\  "api_sock": "/tmp/balloon.sock",
        \\  "jail": true,
        \\  "save_snapshot_v2": "/tmp/save.blnsnap2",
        \\  "load_snapshot_v2": "/tmp/load.blnsnap2",
        \\  "limine": "/tmp/duke.elf",
        \\  "elf": "zig-out/bin/guest-hello.elf",
        \\  "trace_resume": true,
        \\  "async_virtio": true
        \\}
    ;

    const parsed = try parse(std.testing.allocator, json);
    defer parsed.deinit();
    const cfg = parsed.value;

    try std.testing.expectEqualStrings(".balloon-demo/vmlinux", cfg.kernel.?);
    try std.testing.expectEqualStrings(".balloon-demo/initramfs.cpio.gz", cfg.initrd.?);
    try std.testing.expectEqualStrings("console=ttyS0 reboot=k panic=1 pci=off", cfg.cmdline.?);
    try std.testing.expectEqual(@as(?usize, 256), cfg.memory_mib);
    try std.testing.expectEqual(@as(?u32, 4), cfg.cpus);
    try std.testing.expectEqual(@as(?usize, 64), cfg.balloon_mib);
    try std.testing.expectEqualStrings(".balloon-demo/alpine-rootfs.ext4", cfg.disk.?);
    try std.testing.expectEqual(@as(?bool, true), cfg.disk_ro);
    try std.testing.expectEqualStrings("tap0", cfg.tap.?);
    try std.testing.expectEqualStrings("52:54:00:ba:11:01", cfg.mac.?);
    try std.testing.expectEqualStrings("/tmp/balloon.sock", cfg.api_sock.?);
    try std.testing.expectEqual(@as(?bool, true), cfg.jail);
    try std.testing.expectEqualStrings("/tmp/save.blnsnap2", cfg.save_snapshot_v2.?);
    try std.testing.expectEqualStrings("/tmp/load.blnsnap2", cfg.load_snapshot_v2.?);
    try std.testing.expectEqualStrings("/tmp/duke.elf", cfg.limine.?);
    try std.testing.expectEqualStrings("zig-out/bin/guest-hello.elf", cfg.elf.?);
    try std.testing.expectEqual(@as(?bool, true), cfg.trace_resume);
    try std.testing.expectEqual(@as(?bool, true), cfg.async_virtio);
}

test "parse empty and partial VmConfig defaults to null" {
    {
        const parsed = try parse(std.testing.allocator, "{}");
        defer parsed.deinit();
        const cfg = parsed.value;
        try std.testing.expect(cfg.kernel == null);
        try std.testing.expect(cfg.initrd == null);
        try std.testing.expect(cfg.cmdline == null);
        try std.testing.expect(cfg.memory_mib == null);
        try std.testing.expect(cfg.cpus == null);
        try std.testing.expect(cfg.balloon_mib == null);
        try std.testing.expect(cfg.disk == null);
        try std.testing.expect(cfg.disk_ro == null);
        try std.testing.expect(cfg.tap == null);
        try std.testing.expect(cfg.mac == null);
        try std.testing.expect(cfg.api_sock == null);
        try std.testing.expect(cfg.jail == null);
        try std.testing.expect(cfg.save_snapshot_v2 == null);
        try std.testing.expect(cfg.load_snapshot_v2 == null);
        try std.testing.expect(cfg.limine == null);
        try std.testing.expect(cfg.elf == null);
        try std.testing.expect(cfg.trace_resume == null);
        try std.testing.expect(cfg.async_virtio == null);
    }

    {
        const parsed = try parse(std.testing.allocator, "{\"memory_mib\": 128, \"jail\": false}");
        defer parsed.deinit();
        const cfg = parsed.value;
        try std.testing.expectEqual(@as(?usize, 128), cfg.memory_mib);
        try std.testing.expectEqual(@as(?bool, false), cfg.jail);
        try std.testing.expect(cfg.kernel == null);
        try std.testing.expect(cfg.cpus == null);
    }
}

test "parse ignores unknown fields and metadata" {
    const json =
        \\{
        \\  "_comment": "human note",
        \\  "metadata": { "owner": "dev", "tags": ["microvm", "kvm"] },
        \\  "kernel": ".balloon-demo/vmlinux",
        \\  "cpus": 2,
        \\  "future_flag": true
        \\}
    ;

    const parsed = try parse(std.testing.allocator, json);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(".balloon-demo/vmlinux", parsed.value.kernel.?);
    try std.testing.expectEqual(@as(?u32, 2), parsed.value.cpus);
    try std.testing.expect(parsed.value.tap == null);
}

test "parse rejects invalid JSON and wrong field types" {
    try std.testing.expectError(error.SyntaxError, parse(std.testing.allocator, "{invalid"));
    try std.testing.expectError(error.UnexpectedEndOfInput, parse(std.testing.allocator, "{\"cpus\": 2"));
    try std.testing.expectError(error.InvalidCharacter, parse(std.testing.allocator, "{\"cpus\": \"two\"}"));
    try std.testing.expectError(error.UnexpectedToken, parse(std.testing.allocator, "{\"jail\": \"yes\"}"));
    try std.testing.expectError(error.Overflow, parse(std.testing.allocator, "{\"memory_mib\": -4}"));
}
