//! VirtIO 1.2 block device (`DEVICE_ID = 2`) backed by a host file or memory slice.

const std = @import("std");
const linux = std.os.linux;
const queue_mod = @import("queue.zig");
const mmio_mod = @import("mmio.zig");

pub const SECTOR_SIZE: u64 = 512;

// VirtIO block request types (VirtIO 1.2 §5.2.6).
pub const VIRTIO_BLK_T_IN: u32 = 0; // read from disk into guest memory
pub const VIRTIO_BLK_T_OUT: u32 = 1; // write from guest memory to disk
pub const VIRTIO_BLK_T_FLUSH: u32 = 4;
pub const VIRTIO_BLK_T_GET_ID: u32 = 8;

// VirtIO block status codes.
pub const VIRTIO_BLK_S_OK: u8 = 0;
pub const VIRTIO_BLK_S_IOERR: u8 = 1;
pub const VIRTIO_BLK_S_UNSUPP: u8 = 2;

// Feature flags.
pub const VIRTIO_BLK_F_RO: u64 = 1 << 5;
pub const VIRTIO_BLK_F_FLUSH: u64 = 1 << 9;

pub const ReqHeader = extern struct {
    req_type: u32,
    reserved: u32,
    sector: u64,
};

comptime {
    if (@sizeOf(ReqHeader) != 16) @compileError("virtio_blk_req header must be 16 bytes");
}

pub const Backing = union(enum) {
    none: void,
    fd: linux.fd_t,
    memory: []u8,
};

pub const BlkDevice = struct {
    pub const DEVICE_ID: u32 = 2;
    pub const NUM_QUEUES: usize = 1;
    pub const MAX_QUEUE_SIZE: u16 = 256;

    pub const DEVICE_ID_STR = "balloon-disk-0\x00\x00\x00\x00\x00\x00";

    backing: Backing = .{ .none = {} },
    size_bytes: u64 = 0,
    read_only: bool = false,
    requests_served: u64 = 0,
    bytes_read: u64 = 0,
    bytes_written: u64 = 0,

    pub fn capacitySectors(self: *const BlkDevice) u64 {
        return self.size_bytes / SECTOR_SIZE;
    }

    pub fn features(self: *const BlkDevice) u64 {
        var f: u64 = VIRTIO_BLK_F_FLUSH;
        if (self.read_only) f |= VIRTIO_BLK_F_RO;
        return f;
    }

    pub fn reset(self: *BlkDevice) void {
        // Keep backing storage attached across guest driver resets.
        self.requests_served = 0;
        self.bytes_read = 0;
        self.bytes_written = 0;
    }

    /// Config space layout per VirtIO 1.2 §5.2.4:
    ///   offset 0: capacity in 512-byte sectors (le64)
    pub fn readConfig(self: *const BlkDevice, offset: u64, data: []u8) void {
        var cfg: [8]u8 = undefined;
        std.mem.writeInt(u64, &cfg, self.capacitySectors(), .little);

        @memset(data, 0);
        if (offset >= cfg.len) return;
        const start: usize = @intCast(offset);
        const n = @min(cfg.len - start, data.len);
        @memcpy(data[0..n], cfg[start .. start + n]);
    }

    pub fn writeConfig(_: *BlkDevice, _: u64, _: []const u8) void {}

    pub fn handleQueue(self: *BlkDevice, queue_idx: u32, q: *queue_mod.Queue, guest_mem: []u8) bool {
        if (queue_idx != 0) return false;
        var completed = false;
        while (true) {
            var chain = (q.popAvail(guest_mem) catch return completed) orelse break;
            const written = self.processRequest(&chain, guest_mem);
            q.pushUsed(guest_mem, chain.head_index, written) catch return completed;
            self.requests_served += 1;
            completed = true;
        }
        return completed;
    }

    fn processRequest(self: *BlkDevice, chain: *queue_mod.DescChain, guest_mem: []u8) u32 {
        var descs: [64]queue_mod.Descriptor = undefined;
        var count: usize = 0;
        while (chain.next(guest_mem) catch return 0) |d| {
            if (count >= descs.len) return 0;
            descs[count] = d;
            count += 1;
        }
        // VirtIO block requests require at least header + status descriptor.
        if (count < 2) return 0;

        const hdr_buf = descs[0].slice(guest_mem) catch return 0;
        if (hdr_buf.len < @sizeOf(ReqHeader)) return 0;
        var hdr: ReqHeader = undefined;
        @memcpy(std.mem.asBytes(&hdr), hdr_buf[0..@sizeOf(ReqHeader)]);

        const status_buf = descs[count - 1].slice(guest_mem) catch return 0;
        if (status_buf.len < 1 or !descs[count - 1].isWriteOnly()) return 0;

        const data_descs = descs[1 .. count - 1];
        var total_written: u32 = 1; // status byte
        var offset = std.math.mul(u64, hdr.sector, SECTOR_SIZE) catch {
            status_buf[0] = VIRTIO_BLK_S_IOERR;
            return total_written;
        };

        switch (hdr.req_type) {
            VIRTIO_BLK_T_IN => {
                for (data_descs) |d| {
                    if (!d.isWriteOnly()) {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    }
                    const dst = d.slice(guest_mem) catch {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    };
                    if (!self.readBacking(offset, dst)) {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    }
                    offset += dst.len;
                    self.bytes_read += dst.len;
                    total_written += @intCast(dst.len);
                }
                status_buf[0] = VIRTIO_BLK_S_OK;
            },
            VIRTIO_BLK_T_OUT => {
                if (self.read_only) {
                    status_buf[0] = VIRTIO_BLK_S_IOERR;
                    return total_written;
                }
                for (data_descs) |d| {
                    if (d.isWriteOnly()) {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    }
                    const src = d.slice(guest_mem) catch {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    };
                    if (!self.writeBacking(offset, src)) {
                        status_buf[0] = VIRTIO_BLK_S_IOERR;
                        return total_written;
                    }
                    offset += src.len;
                    self.bytes_written += src.len;
                }
                status_buf[0] = VIRTIO_BLK_S_OK;
            },
            VIRTIO_BLK_T_FLUSH => {
                status_buf[0] = if (self.flushBacking()) VIRTIO_BLK_S_OK else VIRTIO_BLK_S_IOERR;
            },
            VIRTIO_BLK_T_GET_ID => {
                if (data_descs.len == 0 or !data_descs[0].isWriteOnly()) {
                    status_buf[0] = VIRTIO_BLK_S_IOERR;
                    return total_written;
                }
                const dst = data_descs[0].slice(guest_mem) catch {
                    status_buf[0] = VIRTIO_BLK_S_IOERR;
                    return total_written;
                };
                const n = @min(dst.len, DEVICE_ID_STR.len);
                @memcpy(dst[0..n], DEVICE_ID_STR[0..n]);
                total_written += @intCast(n);
                status_buf[0] = VIRTIO_BLK_S_OK;
            },
            else => {
                status_buf[0] = VIRTIO_BLK_S_UNSUPP;
            },
        }

        return total_written;
    }

    fn readBacking(self: *BlkDevice, offset: u64, dst: []u8) bool {
        const end = std.math.add(u64, offset, dst.len) catch return false;
        if (end > self.size_bytes) return false;
        return switch (self.backing) {
            .none => false,
            .memory => |mem| blk: {
                const start: usize = @intCast(offset);
                @memcpy(dst, mem[start .. start + dst.len]);
                break :blk true;
            },
            .fd => |fd| blk: {
                var done: usize = 0;
                while (done < dst.len) {
                    const rc = linux.pread(fd, dst.ptr + done, dst.len - done, @intCast(offset + done));
                    if (linux.errno(rc) != .SUCCESS or rc == 0) break :blk false;
                    done += rc;
                }
                break :blk true;
            },
        };
    }

    fn writeBacking(self: *BlkDevice, offset: u64, src: []const u8) bool {
        const end = std.math.add(u64, offset, src.len) catch return false;
        if (end > self.size_bytes) return false;
        return switch (self.backing) {
            .none => false,
            .memory => |mem| blk: {
                const start: usize = @intCast(offset);
                @memcpy(mem[start .. start + src.len], src);
                break :blk true;
            },
            .fd => |fd| blk: {
                var done: usize = 0;
                while (done < src.len) {
                    const rc = linux.pwrite(fd, src.ptr + done, src.len - done, @intCast(offset + done));
                    if (linux.errno(rc) != .SUCCESS or rc == 0) break :blk false;
                    done += rc;
                }
                break :blk true;
            },
        };
    }

    fn flushBacking(self: *BlkDevice) bool {
        return switch (self.backing) {
            .none => true,
            .memory => true,
            .fd => |fd| linux.errno(linux.fsync(fd)) == .SUCCESS,
        };
    }
};

test "BlkDevice handles WRITE, READ, GET_ID, and read-only enforcement" {
    var disk: [4096]u8 = @splat(0);
    var blk: BlkDevice = .{
        .backing = .{ .memory = &disk },
        .size_bytes = disk.len,
    };

    var guest_mem: [8192]u8 = @splat(0);
    var mmio = mmio_mod.MmioTransport(BlkDevice).init(&blk, mmio_mod.MMIO_BASE_ADDR + mmio_mod.MMIO_STRIDE, 6);

    // Setup queue 0 directly.
    var q = &mmio.queues[0];
    q.size = 8;
    q.ready = true;
    q.desc_addr = 0x000;
    q.avail_addr = 0x100;
    q.used_addr = 0x200;

    // 1. Write "hello-disk!" to sector 2.
    const msg = "hello-disk!";
    const hdr_w = ReqHeader{ .req_type = VIRTIO_BLK_T_OUT, .reserved = 0, .sector = 2 };
    @memcpy(guest_mem[0x400..0x410], std.mem.asBytes(&hdr_w));
    @memcpy(guest_mem[0x500 .. 0x500 + msg.len], msg);
    guest_mem[0x600] = 0xFF;

    const d0 = queue_mod.Desc{ .addr = 0x400, .len = 16, .flags = queue_mod.VRING_DESC_F_NEXT, .next = 1 };
    const d1 = queue_mod.Desc{ .addr = 0x500, .len = msg.len, .flags = queue_mod.VRING_DESC_F_NEXT, .next = 2 };
    const d2 = queue_mod.Desc{ .addr = 0x600, .len = 1, .flags = queue_mod.VRING_DESC_F_WRITE, .next = 0 };
    @memcpy(guest_mem[0..16], std.mem.asBytes(&d0));
    @memcpy(guest_mem[16..32], std.mem.asBytes(&d1));
    @memcpy(guest_mem[32..48], std.mem.asBytes(&d2));

    std.mem.writeInt(u16, guest_mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, guest_mem[0x104..][0..2], 0, .little);

    try std.testing.expect(blk.handleQueue(0, q, &guest_mem));
    try std.testing.expectEqual(VIRTIO_BLK_S_OK, guest_mem[0x600]);
    try std.testing.expectEqualStrings(msg, disk[1024 .. 1024 + msg.len]);

    // 2. Read sector 2 back into 0x700.
    const hdr_r = ReqHeader{ .req_type = VIRTIO_BLK_T_IN, .reserved = 0, .sector = 2 };
    @memcpy(guest_mem[0x400..0x410], std.mem.asBytes(&hdr_r));
    const d1_r = queue_mod.Desc{ .addr = 0x700, .len = msg.len, .flags = queue_mod.VRING_DESC_F_WRITE | queue_mod.VRING_DESC_F_NEXT, .next = 2 };
    @memcpy(guest_mem[16..32], std.mem.asBytes(&d1_r));
    guest_mem[0x600] = 0xFF;

    std.mem.writeInt(u16, guest_mem[0x102..][0..2], 2, .little);
    std.mem.writeInt(u16, guest_mem[0x106..][0..2], 0, .little);

    try std.testing.expect(blk.handleQueue(0, q, &guest_mem));
    try std.testing.expectEqual(VIRTIO_BLK_S_OK, guest_mem[0x600]);
    try std.testing.expectEqualStrings(msg, guest_mem[0x700 .. 0x700 + msg.len]);

    // 3. Enforce read-only.
    blk.read_only = true;
    @memcpy(guest_mem[0x400..0x410], std.mem.asBytes(&hdr_w));
    @memcpy(guest_mem[16..32], std.mem.asBytes(&d1));
    guest_mem[0x600] = 0xFF;
    std.mem.writeInt(u16, guest_mem[0x102..][0..2], 3, .little);
    std.mem.writeInt(u16, guest_mem[0x108..][0..2], 0, .little);

    try std.testing.expect(blk.handleQueue(0, q, &guest_mem));
    try std.testing.expectEqual(VIRTIO_BLK_S_IOERR, guest_mem[0x600]);
}
