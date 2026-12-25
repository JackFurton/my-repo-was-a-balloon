//! VirtIO 1.2 network device (`DEVICE_ID = 1`) with optional Linux TAP backend.

const std = @import("std");
const linux = std.os.linux;
const queue_mod = @import("queue.zig");

pub const TUNSETIFF: u32 = 0x4004_54CA;
pub const IFF_TAP: u16 = 0x0002;
pub const IFF_NO_PI: u16 = 0x1000;

pub const VIRTIO_NET_F_MAC: u64 = 1 << 5;
pub const VIRTIO_NET_F_STATUS: u64 = 1 << 16;
pub const VIRTIO_NET_S_LINK_UP: u16 = 1;

pub const NET_HDR_LEN: usize = 12; // struct virtio_net_hdr_v1
pub const MAX_FRAME_LEN: usize = 2048;
pub const LB_SLOTS: usize = 8;

pub const Ifreq = extern struct {
    name: [16]u8 = @splat(0),
    flags: u16 = 0,
    pad: [22]u8 = @splat(0),
};

comptime {
    if (@sizeOf(Ifreq) != 40) @compileError("struct ifreq must be 40 bytes");
}

pub const TapError = error{
    NameTooLong,
    OpenTunFailed,
    SetIffFailed,
};

/// Opens `/dev/net/tun` and attaches a non-blocking `IFF_TAP | IFF_NO_PI` interface.
pub fn openTap(ifname: []const u8) TapError!linux.fd_t {
    if (ifname.len == 0 or ifname.len >= 16) return error.NameTooLong;

    const rc = linux.open(
        "/dev/net/tun",
        .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true },
        0,
    );
    if (linux.errno(rc) != .SUCCESS) return error.OpenTunFailed;
    const fd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);

    var req: Ifreq = .{ .flags = IFF_TAP | IFF_NO_PI };
    @memcpy(req.name[0..ifname.len], ifname);

    const io_rc = linux.ioctl(fd, TUNSETIFF, @intFromPtr(&req));
    if (linux.errno(io_rc) != .SUCCESS) return error.SetIffFailed;
    return fd;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Parses a colon-separated MAC address string (`"52:54:00:ba:11:01"`).
pub fn parseMac(str: []const u8) ?[6]u8 {
    if (str.len != 17) return null;
    var mac: [6]u8 = undefined;
    for (0..6) |i| {
        const base = i * 3;
        if (i > 0 and str[base - 1] != ':') return null;
        const hi = hexNibble(str[base]) orelse return null;
        const lo = hexNibble(str[base + 1]) orelse return null;
        mac[i] = (hi << 4) | lo;
    }
    return mac;
}

const TapReadResult = union(enum) {
    frame: usize,
    empty,
    err,
};

fn readTapFrame(fd: linux.fd_t, buf: []u8) TapReadResult {
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) .empty else .{ .frame = rc },
            .INTR => continue,
            .AGAIN => return .empty,
            else => return .err,
        }
    }
}

fn writeTapFrame(fd: linux.fd_t, frame: []const u8) bool {
    while (true) {
        const rc = linux.write(fd, frame.ptr, frame.len);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc == frame.len,
            .INTR => continue,
            else => return false,
        }
    }
}

fn queueHasAvail(q: *const queue_mod.Queue, guest_mem: []const u8) bool {
    if (!q.ready or q.size == 0) return false;
    const addr = std.math.add(u64, q.avail_addr, 2) catch return false;
    const end = std.math.add(u64, addr, 2) catch return false;
    if (end > guest_mem.len) return false;
    const off: usize = @intCast(addr);
    const avail_idx = std.mem.readInt(u16, guest_mem[off..][0..2], .little);
    return avail_idx != q.next_avail;
}

pub const NetDevice = struct {
    pub const DEVICE_ID: u32 = 1;
    pub const NUM_QUEUES: usize = 2; // 0 = rxq, 1 = txq
    pub const MAX_QUEUE_SIZE: u16 = 256;

    pub const QUEUE_RX: u32 = 0;
    pub const QUEUE_TX: u32 = 1;

    mac: [6]u8 = .{ 0x52, 0x54, 0x00, 0xBA, 0x11, 0x01 },
    tap_fd: ?linux.fd_t = null,
    /// When true (or in tests), TX frames loop back into the RX queue!
    loopback: bool = false,
    rx_packets: u64 = 0,
    tx_packets: u64 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    rx_dropped: u64 = 0,
    tx_dropped: u64 = 0,

    // Multi-frame FIFO ring for loopback TX->RX and stashed TAP frames.
    lb_buf: [LB_SLOTS][MAX_FRAME_LEN]u8 = undefined,
    lb_lens: [LB_SLOTS]usize = @splat(0),
    lb_head: usize = 0,
    lb_tail: usize = 0,
    lb_count: usize = 0,
    /// Synced with the length of the next frame in the pending ring (0 if empty)
    /// for compatibility with callers checking `lb_len > 0`.
    lb_len: usize = 0,

    pub fn hasPendingRx(self: *const NetDevice) bool {
        return self.lb_count > 0 or self.tap_fd != null;
    }

    fn syncLbLen(self: *NetDevice) void {
        self.lb_len = if (self.lb_count > 0) self.lb_lens[self.lb_head] else 0;
    }

    fn enqueueRxFrame(self: *NetDevice, frame: []const u8) bool {
        if (frame.len == 0 or frame.len > MAX_FRAME_LEN or self.lb_count == LB_SLOTS) {
            return false;
        }
        @memcpy(self.lb_buf[self.lb_tail][0..frame.len], frame);
        self.lb_lens[self.lb_tail] = frame.len;
        self.lb_tail = (self.lb_tail + 1) % LB_SLOTS;
        self.lb_count += 1;
        self.syncLbLen();
        return true;
    }

    fn popRxFrame(self: *NetDevice) void {
        if (self.lb_count == 0) return;
        self.lb_lens[self.lb_head] = 0;
        self.lb_head = (self.lb_head + 1) % LB_SLOTS;
        self.lb_count -= 1;
        self.syncLbLen();
    }

    pub fn features(_: *const NetDevice) u64 {
        return VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS;
    }

    pub fn reset(self: *NetDevice) void {
        self.rx_packets = 0;
        self.tx_packets = 0;
        self.rx_bytes = 0;
        self.tx_bytes = 0;
        self.rx_dropped = 0;
        self.tx_dropped = 0;
        self.lb_lens = @splat(0);
        self.lb_head = 0;
        self.lb_tail = 0;
        self.lb_count = 0;
        self.lb_len = 0;
    }

    /// Config space layout per VirtIO 1.2 §5.1.4:
    ///   offset 0..6: mac[6]
    ///   offset 6..8: status (le16)
    pub fn readConfig(self: *const NetDevice, offset: u64, data: []u8) void {
        var cfg: [8]u8 = undefined;
        @memcpy(cfg[0..6], &self.mac);
        const link_up: u16 = if (self.tap_fd != null or self.loopback) VIRTIO_NET_S_LINK_UP else 0;
        std.mem.writeInt(u16, cfg[6..8], link_up, .little);

        @memset(data, 0);
        if (offset >= cfg.len) return;
        const start: usize = @intCast(offset);
        const n = @min(cfg.len - start, data.len);
        @memcpy(data[0..n], cfg[start .. start + n]);
    }

    pub fn writeConfig(_: *NetDevice, _: u64, _: []const u8) void {}

    pub fn handleQueue(self: *NetDevice, queue_idx: u32, q: *queue_mod.Queue, guest_mem: []u8) bool {
        return switch (queue_idx) {
            QUEUE_RX => self.drainRx(q, guest_mem),
            QUEUE_TX => self.drainTx(q, guest_mem),
            else => false,
        };
    }

    /// Attempts to deliver any pending RX packet (stashed/loopback or TAP) into guest RX descriptors.
    pub fn drainRx(self: *NetDevice, q: *queue_mod.Queue, guest_mem: []u8) bool {
        if (!q.ready or q.size == 0) return false;
        var delivered = false;

        while (true) {
            var tap_buf: [MAX_FRAME_LEN]u8 = undefined;
            const from_ring = self.lb_count > 0;
            const frame: []const u8 = if (from_ring)
                self.lb_buf[self.lb_head][0..self.lb_lens[self.lb_head]]
            else blk: {
                const fd = self.tap_fd orelse break;
                // Avoid draining frames from the kernel TAP buffer when the guest RX ring is empty.
                if (!queueHasAvail(q, guest_mem)) break;
                switch (readTapFrame(fd, &tap_buf)) {
                    .frame => |n| break :blk tap_buf[0..n],
                    .empty => break,
                    .err => {
                        self.rx_dropped += 1;
                        break;
                    },
                }
            };

            var chain = (q.popAvail(guest_mem) catch {
                if (!from_ring) {
                    if (!self.enqueueRxFrame(frame)) self.rx_dropped += 1;
                }
                break;
            }) orelse {
                if (!from_ring) {
                    if (!self.enqueueRxFrame(frame)) self.rx_dropped += 1;
                }
                break;
            };

            if (from_ring) self.popRxFrame();

            var hdr: [NET_HDR_LEN]u8 = @splat(0);
            var hdr_written: usize = 0;
            var payload_written: usize = 0;
            var chain_err = false;

            while (chain.next(guest_mem) catch blk: {
                chain_err = true;
                break :blk null;
            }) |desc| {
                if (!desc.isWriteOnly()) continue;
                const dst = desc.slice(guest_mem) catch {
                    chain_err = true;
                    break;
                };
                var off: usize = 0;
                if (hdr_written < hdr.len) {
                    const n = @min(hdr.len - hdr_written, dst.len);
                    @memcpy(dst[0..n], hdr[hdr_written .. hdr_written + n]);
                    hdr_written += n;
                    off += n;
                }
                if (off < dst.len and payload_written < frame.len) {
                    const n = @min(frame.len - payload_written, dst.len - off);
                    @memcpy(dst[off .. off + n], frame[payload_written .. payload_written + n]);
                    payload_written += n;
                }
            }

            if (chain_err or hdr_written < hdr.len or payload_written < frame.len) {
                self.rx_dropped += 1;
                q.pushUsed(guest_mem, chain.head_index, 0) catch break;
                delivered = true;
                continue;
            }

            const total_written: u32 = @intCast(hdr_written + payload_written);
            q.pushUsed(guest_mem, chain.head_index, total_written) catch break;
            self.rx_packets += 1;
            self.rx_bytes += payload_written;
            delivered = true;
        }
        return delivered;
    }

    fn drainTx(self: *NetDevice, q: *queue_mod.Queue, guest_mem: []u8) bool {
        var sent = false;
        while (true) {
            var chain = (q.popAvail(guest_mem) catch return sent) orelse break;

            var frame_buf: [MAX_FRAME_LEN]u8 = undefined;
            var hdr_skipped: usize = 0;
            var frame_len: usize = 0;
            var chain_err = false;
            var truncated = false;

            while (chain.next(guest_mem) catch blk: {
                chain_err = true;
                break :blk null;
            }) |desc| {
                if (desc.isWriteOnly()) continue;
                const src = desc.slice(guest_mem) catch {
                    chain_err = true;
                    break;
                };
                var off: usize = 0;
                if (hdr_skipped < NET_HDR_LEN) {
                    const skip = @min(NET_HDR_LEN - hdr_skipped, src.len);
                    hdr_skipped += skip;
                    off += skip;
                }
                if (off < src.len) {
                    const remaining = src.len - off;
                    const space = frame_buf.len - frame_len;
                    const n = @min(remaining, space);
                    if (n > 0) {
                        @memcpy(frame_buf[frame_len .. frame_len + n], src[off .. off + n]);
                        frame_len += n;
                    }
                    if (remaining > space) truncated = true;
                }
            }

            if (chain_err or truncated) {
                self.tx_dropped += 1;
            } else if (frame_len > 0) {
                if (self.tap_fd) |fd| {
                    if (writeTapFrame(fd, frame_buf[0..frame_len])) {
                        self.tx_packets += 1;
                        self.tx_bytes += frame_len;
                    } else {
                        self.tx_dropped += 1;
                    }
                } else if (self.loopback) {
                    if (self.enqueueRxFrame(frame_buf[0..frame_len])) {
                        self.tx_packets += 1;
                        self.tx_bytes += frame_len;
                    } else {
                        self.tx_dropped += 1;
                    }
                } else {
                    self.tx_packets += 1;
                    self.tx_bytes += frame_len;
                }
            }

            q.pushUsed(guest_mem, chain.head_index, 0) catch return sent;
            sent = true;
        }
        return sent;
    }
};

fn testInitQueue(size: u16, desc_addr: u64, avail_addr: u64, used_addr: u64) queue_mod.Queue {
    var q = queue_mod.Queue.init(size);
    q.size = size;
    q.ready = true;
    q.desc_addr = desc_addr;
    q.avail_addr = avail_addr;
    q.used_addr = used_addr;
    return q;
}

fn testWriteDesc(mem: []u8, q: *const queue_mod.Queue, idx: u16, desc: queue_mod.Desc) void {
    const off: usize = @intCast(q.desc_addr + @as(u64, idx) * @sizeOf(queue_mod.Desc));
    @memcpy(mem[off .. off + @sizeOf(queue_mod.Desc)], std.mem.asBytes(&desc));
}

fn testPushAvail(mem: []u8, q: *const queue_mod.Queue, head: u16) void {
    const idx_off: usize = @intCast(q.avail_addr + 2);
    const avail_idx = std.mem.readInt(u16, mem[idx_off..][0..2], .little);
    const slot: u64 = avail_idx % q.size;
    const entry_off: usize = @intCast(q.avail_addr + 4 + slot * 2);
    std.mem.writeInt(u16, mem[entry_off..][0..2], head, .little);
    std.mem.writeInt(u16, mem[idx_off..][0..2], avail_idx +% 1, .little);
}

fn testReadUsed(mem: []const u8, q: *const queue_mod.Queue, slot_idx: u16) queue_mod.UsedElem {
    const slot: u64 = slot_idx % q.size;
    const off: usize = @intCast(q.used_addr + 4 + slot * @sizeOf(queue_mod.UsedElem));
    return .{
        .id = std.mem.readInt(u32, mem[off..][0..4], .little),
        .len = std.mem.readInt(u32, mem[off + 4 ..][0..4], .little),
    };
}

test "NetDevice TX->RX loopback strips and prepends virtio_net_hdr_v1" {
    var net: NetDevice = .{ .loopback = true };
    var mem: [4096]u8 align(8) = @splat(0);

    var rxq = testInitQueue(4, 0x000, 0x100, 0x200);
    var txq = testInitQueue(4, 0x300, 0x400, 0x500);

    // Guest prepares TX buffer: 12-byte zero net hdr + Ethernet payload.
    const eth = "BALN-ETH-FRAME";
    @memset(mem[0x600 .. 0x600 + NET_HDR_LEN], 0);
    @memcpy(mem[0x600 + NET_HDR_LEN .. 0x600 + NET_HDR_LEN + eth.len], eth);
    testWriteDesc(&mem, &txq, 0, .{
        .addr = 0x600,
        .len = @intCast(NET_HDR_LEN + eth.len),
        .flags = 0,
        .next = 0,
    });
    testPushAvail(&mem, &txq, 0);

    // Guest posts RX buffer at 0x700.
    testWriteDesc(&mem, &rxq, 0, .{
        .addr = 0x700,
        .len = 64,
        .flags = queue_mod.VRING_DESC_F_WRITE,
        .next = 0,
    });
    testPushAvail(&mem, &rxq, 0);

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.tx_packets);
    try std.testing.expectEqual(@as(u64, eth.len), net.tx_bytes);
    try std.testing.expect(net.hasPendingRx());
    try std.testing.expectEqual(eth.len, net.lb_len);

    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.rx_packets);
    try std.testing.expectEqual(@as(u64, eth.len), net.rx_bytes);
    try std.testing.expectEqual(@as(usize, 0), net.lb_count);
    try std.testing.expectEqual(@as(usize, 0), net.lb_len);
    try std.testing.expect(!net.hasPendingRx());
    try std.testing.expectEqualStrings(eth, mem[0x700 + NET_HDR_LEN .. 0x700 + NET_HDR_LEN + eth.len]);

    // Check MAC + link-up status in config space.
    var cfg: [8]u8 = undefined;
    net.readConfig(0, &cfg);
    try std.testing.expectEqualSlices(u8, &net.mac, cfg[0..6]);
    try std.testing.expectEqual(VIRTIO_NET_S_LINK_UP, std.mem.readInt(u16, cfg[6..8], .little));
}

test "NetDevice multi-frame loopback preserves FIFO ordering and handles full ring" {
    var net: NetDevice = .{ .loopback = true };
    var mem: [8192]u8 align(8) = @splat(0);

    var rxq = testInitQueue(4, 0x000, 0x100, 0x200);
    var txq = testInitQueue(4, 0x300, 0x400, 0x500);

    const frames = [_][]const u8{ "FRAME-ONE", "FRAME-2", "FRAME-THREE-LONGER" };
    var total_bytes: u64 = 0;

    // Enqueue 3 frames before draining RX.
    for (frames, 0..) |f, i| {
        const buf_addr: usize = 0x600 + i * 0x100;
        @memset(mem[buf_addr .. buf_addr + NET_HDR_LEN], 0xAA);
        @memcpy(mem[buf_addr + NET_HDR_LEN .. buf_addr + NET_HDR_LEN + f.len], f);
        const idx: u16 = @intCast(i);
        testWriteDesc(&mem, &txq, idx, .{
            .addr = buf_addr,
            .len = @intCast(NET_HDR_LEN + f.len),
            .flags = 0,
            .next = 0,
        });
        testPushAvail(&mem, &txq, idx);
        total_bytes += f.len;
    }

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    try std.testing.expectEqual(@as(usize, 3), net.lb_count);
    try std.testing.expectEqual(frames[0].len, net.lb_len);
    try std.testing.expectEqual(@as(u64, 3), net.tx_packets);
    try std.testing.expectEqual(total_bytes, net.tx_bytes);

    // Post 3 RX buffers and verify FIFO delivery.
    for (0..3) |i| {
        const buf_addr: usize = 0xA00 + i * 0x100;
        const idx: u16 = @intCast(i);
        testWriteDesc(&mem, &rxq, idx, .{
            .addr = buf_addr,
            .len = 64,
            .flags = queue_mod.VRING_DESC_F_WRITE,
            .next = 0,
        });
        testPushAvail(&mem, &rxq, idx);
    }

    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(usize, 0), net.lb_count);
    try std.testing.expectEqual(@as(usize, 0), net.lb_len);
    try std.testing.expectEqual(@as(u64, 3), net.rx_packets);
    try std.testing.expectEqual(total_bytes, net.rx_bytes);
    try std.testing.expectEqual(@as(u64, 0), net.rx_dropped);
    try std.testing.expectEqual(@as(u64, 0), net.tx_dropped);

    for (frames, 0..) |f, i| {
        const buf_addr: usize = 0xA00 + i * 0x100;
        const used = testReadUsed(&mem, &rxq, @intCast(i));
        try std.testing.expectEqual(@as(u32, @intCast(i)), used.id);
        try std.testing.expectEqual(@as(u32, @intCast(NET_HDR_LEN + f.len)), used.len);
        try std.testing.expectEqualStrings(f, mem[buf_addr + NET_HDR_LEN .. buf_addr + NET_HDR_LEN + f.len]);
    }

    // Now wrap around and fill past LB_SLOTS (8) to verify wraparound + tx_dropped accounting.
    var send_i: usize = 0;
    while (send_i < LB_SLOTS + 1) : (send_i += 1) {
        const buf_addr: usize = 0x600;
        @memset(mem[buf_addr .. buf_addr + NET_HDR_LEN], 0);
        mem[buf_addr + NET_HDR_LEN] = @intCast(send_i);
        const idx: u16 = @intCast(send_i % txq.size);
        testWriteDesc(&mem, &txq, idx, .{
            .addr = buf_addr,
            .len = NET_HDR_LEN + 1,
            .flags = 0,
            .next = 0,
        });
        testPushAvail(&mem, &txq, idx);
        try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    }

    try std.testing.expectEqual(LB_SLOTS, net.lb_count);
    try std.testing.expectEqual(@as(u64, 3 + LB_SLOTS), net.tx_packets);
    try std.testing.expectEqual(@as(u64, 1), net.tx_dropped);

    // Drain all 8 slots and confirm exact order 0..7.
    for (0..LB_SLOTS) |i| {
        const buf_addr: usize = 0xA00;
        const idx: u16 = @intCast(i % rxq.size);
        testWriteDesc(&mem, &rxq, idx, .{
            .addr = buf_addr,
            .len = 32,
            .flags = queue_mod.VRING_DESC_F_WRITE,
            .next = 0,
        });
        testPushAvail(&mem, &rxq, idx);
        try std.testing.expect(net.drainRx(&rxq, &mem));
        try std.testing.expectEqual(@as(u8, @intCast(i)), mem[buf_addr + NET_HDR_LEN]);
    }
    try std.testing.expectEqual(@as(usize, 0), net.lb_count);
    try std.testing.expectEqual(@as(usize, 0), net.lb_len);
}

test "NetDevice preserves pending frame when no RX descriptor is available" {
    var net: NetDevice = .{ .loopback = true };
    var mem: [4096]u8 align(8) = @splat(0);

    var rxq = testInitQueue(4, 0x000, 0x100, 0x200);
    var txq = testInitQueue(4, 0x300, 0x400, 0x500);

    const payload = "STASHED-FRAME";
    @memset(mem[0x600 .. 0x600 + NET_HDR_LEN], 0);
    @memcpy(mem[0x600 + NET_HDR_LEN .. 0x600 + NET_HDR_LEN + payload.len], payload);
    testWriteDesc(&mem, &txq, 0, .{
        .addr = 0x600,
        .len = @intCast(NET_HDR_LEN + payload.len),
        .flags = 0,
        .next = 0,
    });
    testPushAvail(&mem, &txq, 0);

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    // No RX descriptor posted yet: drainRx must return false and preserve the frame.
    try std.testing.expect(!net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(usize, 1), net.lb_count);
    try std.testing.expectEqual(payload.len, net.lb_len);
    try std.testing.expectEqual(@as(u64, 0), net.rx_packets);
    try std.testing.expectEqual(@as(u64, 0), net.rx_dropped);

    // Guest now posts an RX descriptor; frame must be delivered intact.
    testWriteDesc(&mem, &rxq, 0, .{
        .addr = 0x700,
        .len = 64,
        .flags = queue_mod.VRING_DESC_F_WRITE,
        .next = 0,
    });
    testPushAvail(&mem, &rxq, 0);

    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(usize, 0), net.lb_count);
    try std.testing.expectEqual(@as(u64, 1), net.rx_packets);
    try std.testing.expectEqualStrings(payload, mem[0x700 + NET_HDR_LEN .. 0x700 + NET_HDR_LEN + payload.len]);
}

test "NetDevice split-descriptor TX and RX" {
    var net: NetDevice = .{ .loopback = true };
    var mem: [4096]u8 align(8) = @splat(0);

    var rxq = testInitQueue(4, 0x000, 0x100, 0x200);
    var txq = testInitQueue(4, 0x300, 0x400, 0x500);

    // TX chain: desc 0 holds 12-byte virtio_net_hdr_v1, desc 1 holds payload.
    const eth = "SPLIT-DESC-ETH-PAYLOAD";
    @memset(mem[0x600 .. 0x600 + NET_HDR_LEN], 0x55);
    @memcpy(mem[0x640 .. 0x640 + eth.len], eth);
    testWriteDesc(&mem, &txq, 0, .{
        .addr = 0x600,
        .len = NET_HDR_LEN,
        .flags = queue_mod.VRING_DESC_F_NEXT,
        .next = 1,
    });
    testWriteDesc(&mem, &txq, 1, .{
        .addr = 0x640,
        .len = @intCast(eth.len),
        .flags = 0,
        .next = 0,
    });
    testPushAvail(&mem, &txq, 0);

    // RX chain: desc 0 receives 12-byte zeroed virtio_net_hdr_v1, desc 1 receives payload.
    @memset(mem[0x700 .. 0x700 + NET_HDR_LEN], 0xFF);
    @memset(mem[0x740 .. 0x740 + eth.len], 0x00);
    testWriteDesc(&mem, &rxq, 0, .{
        .addr = 0x700,
        .len = NET_HDR_LEN,
        .flags = queue_mod.VRING_DESC_F_WRITE | queue_mod.VRING_DESC_F_NEXT,
        .next = 1,
    });
    testWriteDesc(&mem, &rxq, 1, .{
        .addr = 0x740,
        .len = 64,
        .flags = queue_mod.VRING_DESC_F_WRITE,
        .next = 0,
    });
    testPushAvail(&mem, &rxq, 0);

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.tx_packets);
    try std.testing.expectEqual(@as(u64, eth.len), net.tx_bytes);

    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.rx_packets);
    try std.testing.expectEqual(@as(u64, eth.len), net.rx_bytes);

    // Desc 0 must be zeroed virtio_net_hdr_v1; desc 1 must be exact Ethernet payload.
    const expected_hdr: [NET_HDR_LEN]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &expected_hdr, mem[0x700 .. 0x700 + NET_HDR_LEN]);
    try std.testing.expectEqualStrings(eth, mem[0x740 .. 0x740 + eth.len]);

    const used = testReadUsed(&mem, &rxq, 0);
    try std.testing.expectEqual(@as(u32, 0), used.id);
    try std.testing.expectEqual(@as(u32, @intCast(NET_HDR_LEN + eth.len)), used.len);
}

test "NetDevice non-blocking tap_fd handles EAGAIN and preserves frames until RX avail" {
    var fds: [2]linux.fd_t = undefined;
    const rc = linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    var net: NetDevice = .{ .tap_fd = fds[0] };
    var mem: [4096]u8 align(8) = @splat(0);
    var rxq = testInitQueue(4, 0x000, 0x100, 0x200);
    var txq = testInitQueue(4, 0x300, 0x400, 0x500);

    // Empty non-blocking read with an RX descriptor available returns false with zero drops.
    testWriteDesc(&mem, &rxq, 0, .{
        .addr = 0x700,
        .len = 64,
        .flags = queue_mod.VRING_DESC_F_WRITE,
        .next = 0,
    });
    testPushAvail(&mem, &rxq, 0);
    try std.testing.expect(!net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(u64, 0), net.rx_dropped);
    // Descriptor must NOT have been consumed on EAGAIN.
    try std.testing.expectEqual(@as(u16, 0), rxq.next_avail);

    // Consume that RX descriptor via a normal frame delivery check later:
    // First remove it by bumping next_avail temporarily? Better: use a fresh queue with 0 avail.
    var empty_rxq = testInitQueue(4, 0x000, 0x800, 0x900);
    const frame = "TAP-NONBLOCK-PKT";
    const wrc = linux.write(fds[1], frame.ptr, frame.len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(wrc));
    try std.testing.expectEqual(frame.len, wrc);

    // No RX descriptors available: drainRx must not drop or consume the frame.
    try std.testing.expect(!net.drainRx(&empty_rxq, &mem));
    try std.testing.expectEqual(@as(u64, 0), net.rx_packets);
    try std.testing.expectEqual(@as(u64, 0), net.rx_dropped);

    // Deliver using rxq (which already has descriptor 0 posted).
    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.rx_packets);
    try std.testing.expectEqual(@as(u64, frame.len), net.rx_bytes);
    try std.testing.expectEqualStrings(frame, mem[0x700 + NET_HDR_LEN .. 0x700 + NET_HDR_LEN + frame.len]);

    // Test TX EAGAIN accounting by filling the non-blocking pipe write end.
    net.tap_fd = fds[1];
    const fill: [1024]u8 = @splat(0x42);
    while (true) {
        const frc = linux.write(fds[1], &fill, fill.len);
        if (linux.errno(frc) != .SUCCESS) break;
    }

    const tx_payload = "DROPPED-ON-EAGAIN";
    @memset(mem[0x600 .. 0x600 + NET_HDR_LEN], 0);
    @memcpy(mem[0x600 + NET_HDR_LEN .. 0x600 + NET_HDR_LEN + tx_payload.len], tx_payload);
    testWriteDesc(&mem, &txq, 0, .{
        .addr = 0x600,
        .len = @intCast(NET_HDR_LEN + tx_payload.len),
        .flags = 0,
        .next = 0,
    });
    testPushAvail(&mem, &txq, 0);

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    try std.testing.expectEqual(@as(u64, 0), net.tx_packets);
    try std.testing.expectEqual(@as(u64, 0), net.tx_bytes);
    try std.testing.expectEqual(@as(u64, 1), net.tx_dropped);
}

test "parseMac validates well-formed and malformed strings" {
    try std.testing.expectEqual(
        [6]u8{ 0x52, 0x54, 0x00, 0xBA, 0x11, 0x01 },
        parseMac("52:54:00:ba:11:01").?,
    );
    try std.testing.expectEqual(
        [6]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0xFF },
        parseMac("DE:AD:BE:EF:00:FF").?,
    );
    try std.testing.expectEqual(
        [6]u8{ 0x0A, 0x1b, 0x2C, 0x3d, 0x4E, 0x5f },
        parseMac("0A:1b:2C:3d:4E:5f").?,
    );

    try std.testing.expectEqual(@as(?[6]u8, null), parseMac(""));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac("52:54:00:ba:11"));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac("52:54:00:ba:11:01:02"));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac("52-54-00-ba-11-01"));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac("52:54:00:zz:11:01"));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac("52:54:00:ba:11:0g"));
    try std.testing.expectEqual(@as(?[6]u8, null), parseMac(" 52:54:00:ba:11:01"));
}

test "NetDevice reset clears counters and loopback ring while preserving mac and tap_fd" {
    const custom_mac = parseMac("aa:bb:cc:dd:ee:ff").?;
    var net: NetDevice = .{
        .mac = custom_mac,
        .tap_fd = 42,
        .loopback = true,
        .rx_packets = 10,
        .tx_packets = 11,
        .rx_bytes = 1200,
        .tx_bytes = 1300,
        .rx_dropped = 2,
        .tx_dropped = 3,
    };
    try std.testing.expect(net.enqueueRxFrame("ABC"));
    try std.testing.expectEqual(@as(usize, 1), net.lb_count);
    try std.testing.expectEqual(@as(usize, 3), net.lb_len);

    net.reset();

    try std.testing.expectEqual(@as(u64, 0), net.rx_packets);
    try std.testing.expectEqual(@as(u64, 0), net.tx_packets);
    try std.testing.expectEqual(@as(u64, 0), net.rx_bytes);
    try std.testing.expectEqual(@as(u64, 0), net.tx_bytes);
    try std.testing.expectEqual(@as(u64, 0), net.rx_dropped);
    try std.testing.expectEqual(@as(u64, 0), net.tx_dropped);
    try std.testing.expectEqual(@as(usize, 0), net.lb_count);
    try std.testing.expectEqual(@as(usize, 0), net.lb_len);
    try std.testing.expectEqual(@as(usize, 0), net.lb_head);
    try std.testing.expectEqual(@as(usize, 0), net.lb_tail);
    try std.testing.expectEqualSlices(u8, &custom_mac, &net.mac);
    try std.testing.expectEqual(@as(?linux.fd_t, 42), net.tap_fd);
    try std.testing.expect(net.loopback);
    try std.testing.expectEqual(VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS, net.features());
}

test "NetDevice readConfig handles partial reads, out-of-range offsets, and link status" {
    var net: NetDevice = .{};
    var status: [2]u8 = undefined;
    net.readConfig(6, &status);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, &status, .little));

    var tail: [4]u8 = @splat(0xFF);
    net.readConfig(8, &tail);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &tail);

    net.loopback = true;
    var slice: [4]u8 = undefined;
    net.readConfig(4, &slice);
    try std.testing.expectEqualSlices(u8, net.mac[4..6], slice[0..2]);
    try std.testing.expectEqual(VIRTIO_NET_S_LINK_UP, std.mem.readInt(u16, slice[2..4], .little));
}
