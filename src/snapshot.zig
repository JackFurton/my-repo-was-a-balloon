//! Pure-Zig microVM snapshot save/restore (`"BLNSNAP1"` format).
//!
//! Layout:
//!   Header (64 bytes): magic[8], version u32, flags u32, mem_size u64,
//!                      balloon_num_pages u32, balloon_actual u32,
//!                      reserved[32]
//!   kvm.Regs (144 bytes)
//!   kvm.Sregs (312 bytes)
//!   guest RAM (mem_size bytes)

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");

pub const MAGIC = "BLNSNAP1";
pub const VERSION: u32 = 1;

pub const Header = extern struct {
    magic: [8]u8 = MAGIC.*,
    version: u32 = VERSION,
    flags: u32 = 0,
    mem_size: u64 = 0,
    balloon_num_pages: u32 = 0,
    balloon_actual: u32 = 0,
    reserved: [32]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Header) != 64) @compileError("snapshot Header must be 64 bytes");
}

pub const SnapshotError = error{
    OpenFailed,
    WriteFailed,
    ReadFailed,
    BadMagic,
    UnsupportedVersion,
    SizeMismatch,
    NameTooLong,
};

pub const SnapshotMeta = struct {
    regs: kvm.Regs,
    sregs: kvm.Sregs,
    mem_size: u64,
    balloon_num_pages: u32,
    balloon_actual: u32,
};

fn writeAll(fd: linux.fd_t, data: []const u8) SnapshotError!void {
    var done: usize = 0;
    while (done < data.len) {
        const rc = linux.write(fd, data.ptr + done, data.len - done);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.WriteFailed;
        done += rc;
    }
}

fn readAll(fd: linux.fd_t, dst: []u8) SnapshotError!void {
    var done: usize = 0;
    while (done < dst.len) {
        const rc = linux.read(fd, dst.ptr + done, dst.len - done);
        if (linux.errno(rc) != .SUCCESS or rc == 0) return error.ReadFailed;
        done += rc;
    }
}

fn toCPath(path: []const u8, buf: *[4096]u8) SnapshotError![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

pub fn save(path: []const u8, meta: SnapshotMeta, guest_mem: []const u8) SnapshotError!void {
    if (meta.mem_size != guest_mem.len) return error.SizeMismatch;

    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(
        path_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    const hdr: Header = .{
        .mem_size = meta.mem_size,
        .balloon_num_pages = meta.balloon_num_pages,
        .balloon_actual = meta.balloon_actual,
    };
    try writeAll(fd, std.mem.asBytes(&hdr));
    try writeAll(fd, std.mem.asBytes(&meta.regs));
    try writeAll(fd, std.mem.asBytes(&meta.sregs));
    try writeAll(fd, guest_mem);
}

pub fn loadHeader(fd: linux.fd_t) SnapshotError!Header {
    var hdr: Header = undefined;
    try readAll(fd, std.mem.asBytes(&hdr));
    if (!std.mem.eql(u8, &hdr.magic, MAGIC)) return error.BadMagic;
    if (hdr.version != VERSION) return error.UnsupportedVersion;
    return hdr;
}

pub fn load(path: []const u8, guest_mem: []u8) SnapshotError!SnapshotMeta {
    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    const hdr = try loadHeader(fd);
    if (hdr.mem_size != guest_mem.len) return error.SizeMismatch;

    var regs: kvm.Regs = undefined;
    var sregs: kvm.Sregs = undefined;
    try readAll(fd, std.mem.asBytes(&regs));
    try readAll(fd, std.mem.asBytes(&sregs));
    try readAll(fd, guest_mem);

    return .{
        .regs = regs,
        .sregs = sregs,
        .mem_size = hdr.mem_size,
        .balloon_num_pages = hdr.balloon_num_pages,
        .balloon_actual = hdr.balloon_actual,
    };
}

pub fn peekMemSize(path: []const u8) SnapshotError!u64 {
    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    const hdr = try loadHeader(fd);
    return hdr.mem_size;
}

test "snapshot save and load round-trip preserves regs, sregs, balloon state, and RAM" {
    const snap_path = "/tmp/balloon-snap-test.bin";
    defer _ = linux.unlink(snap_path);

    var src_mem: [4096]u8 = @splat(0x33);
    src_mem[123] = 0xAB;
    src_mem[4095] = 0xEF;

    const meta: SnapshotMeta = .{
        .regs = .{ .rip = 0x10_0042, .rax = 0xBA11_0000_0000_0001, .rsp = 0x9_0000 },
        .sregs = .{ .cr0 = 0x8000_0031, .cr3 = 0x9000, .cr4 = 0x20, .efer = 0x500 },
        .mem_size = src_mem.len,
        .balloon_num_pages = 1024,
        .balloon_actual = 512,
    };

    try save(snap_path, meta, &src_mem);
    try std.testing.expectEqual(@as(u64, src_mem.len), try peekMemSize(snap_path));

    var dst_mem: [4096]u8 = @splat(0);
    const loaded = try load(snap_path, &dst_mem);

    try std.testing.expectEqual(meta.regs.rip, loaded.regs.rip);
    try std.testing.expectEqual(meta.regs.rax, loaded.regs.rax);
    try std.testing.expectEqual(meta.sregs.cr3, loaded.sregs.cr3);
    try std.testing.expectEqual(meta.sregs.efer, loaded.sregs.efer);
    try std.testing.expectEqual(@as(u32, 1024), loaded.balloon_num_pages);
    try std.testing.expectEqual(@as(u32, 512), loaded.balloon_actual);
    try std.testing.expectEqualSlices(u8, &src_mem, &dst_mem);
}
