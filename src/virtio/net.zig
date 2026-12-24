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

    // Tiny single-frame loopback stash when loopback = true.
    lb_buf: [2048]u8 = undefined,
    lb_len: usize = 0,

    pub fn features(_: *const NetDevice) u64 {
        return VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS;
    }

    pub fn reset(self: *NetDevice) void {
        self.rx_packets = 0;
        self.tx_packets = 0;
        self.rx_bytes = 0;
        self.tx_bytes = 0;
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

    /// Attempts to deliver any pending RX packet (TAP or loopback) into guest RX descriptors.
    pub fn drainRx(self: *NetDevice, q: *queue_mod.Queue, guest_mem: []u8) bool {
        if (!q.ready or q.size == 0) return false;
        var delivered = false;

        while (true) {
            var frame_buf: [2048]u8 = undefined;
            const frame_len: usize = blk: {
                if (self.lb_len > 0) {
                    const n = @min(self.lb_len, frame_buf.len);
                    @memcpy(frame_buf[0..n], self.lb_buf[0..n]);
                    self.lb_len = 0;
                    break :blk n;
                }
                const fd = self.tap_fd orelse break;
                const rc = linux.read(fd, &frame_buf, frame_buf.len);
                if (linux.errno(rc) != .SUCCESS or rc == 0) break;
                break :blk rc;
            };

            var chain = (q.popAvail(guest_mem) catch {
                // Keep frame if loopback; TAP frames drop on queue error.
                break;
            }) orelse {
                if (self.loopback) {
                    @memcpy(self.lb_buf[0..frame_len], frame_buf[0..frame_len]);
                    self.lb_len = frame_len;
                }
                break;
            };

            var hdr: [NET_HDR_LEN]u8 = @splat(0);
            var hdr_written: usize = 0;
            var payload_written: usize = 0;

            while (chain.next(guest_mem) catch break) |desc| {
                if (!desc.isWriteOnly()) continue;
                const dst = desc.slice(guest_mem) catch continue;
                var off: usize = 0;
                if (hdr_written < hdr.len) {
                    const n = @min(hdr.len - hdr_written, dst.len);
                    @memcpy(dst[0..n], hdr[hdr_written .. hdr_written + n]);
                    hdr_written += n;
                    off += n;
                }
                if (off < dst.len and payload_written < frame_len) {
                    const n = @min(frame_len - payload_written, dst.len - off);
                    @memcpy(dst[off .. off + n], frame_buf[payload_written .. payload_written + n]);
                    payload_written += n;
                }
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

            var frame_buf: [2048]u8 = undefined;
            var hdr_skipped: usize = 0;
            var frame_len: usize = 0;

            while (chain.next(guest_mem) catch return sent) |desc| {
                if (desc.isWriteOnly()) continue;
                const src = desc.slice(guest_mem) catch continue;
                var off: usize = 0;
                if (hdr_skipped < NET_HDR_LEN) {
                    const skip = @min(NET_HDR_LEN - hdr_skipped, src.len);
                    hdr_skipped += skip;
                    off += skip;
                }
                if (off < src.len and frame_len < frame_buf.len) {
                    const n = @min(src.len - off, frame_buf.len - frame_len);
                    @memcpy(frame_buf[frame_len .. frame_len + n], src[off .. off + n]);
                    frame_len += n;
                }
            }

            if (frame_len > 0) {
                if (self.tap_fd) |fd| {
                    _ = linux.write(fd, &frame_buf, frame_len);
                } else if (self.loopback) {
                    @memcpy(self.lb_buf[0..frame_len], frame_buf[0..frame_len]);
                    self.lb_len = frame_len;
                }
                self.tx_packets += 1;
                self.tx_bytes += frame_len;
            }

            q.pushUsed(guest_mem, chain.head_index, 0) catch return sent;
            sent = true;
        }
        return sent;
    }
};

test "NetDevice TX->RX loopback strips and prepends virtio_net_hdr_v1" {
    var net: NetDevice = .{ .loopback = true };
    var mem: [4096]u8 = @splat(0);

    var rxq = queue_mod.Queue.init(8);
    rxq.size = 4;
    rxq.ready = true;
    rxq.desc_addr = 0x000;
    rxq.avail_addr = 0x100;
    rxq.used_addr = 0x200;

    var txq = queue_mod.Queue.init(8);
    txq.size = 4;
    txq.ready = true;
    txq.desc_addr = 0x300;
    txq.avail_addr = 0x400;
    txq.used_addr = 0x500;

    // Guest prepares TX buffer: 12-byte zero net hdr + Ethernet payload.
    const eth = "BALN-ETH-FRAME";
    @memset(mem[0x600 .. 0x600 + NET_HDR_LEN], 0);
    @memcpy(mem[0x600 + NET_HDR_LEN .. 0x600 + NET_HDR_LEN + eth.len], eth);
    const tx_desc = queue_mod.Desc{
        .addr = 0x600,
        .len = @intCast(NET_HDR_LEN + eth.len),
        .flags = 0,
        .next = 0,
    };
    @memcpy(mem[0x300..0x310], std.mem.asBytes(&tx_desc));
    std.mem.writeInt(u16, mem[0x402..][0..2], 1, .little);
    std.mem.writeInt(u16, mem[0x404..][0..2], 0, .little);

    // Guest posts RX buffer at 0x700.
    const rx_desc = queue_mod.Desc{
        .addr = 0x700,
        .len = 64,
        .flags = queue_mod.VRING_DESC_F_WRITE,
        .next = 0,
    };
    @memcpy(mem[0x000..0x010], std.mem.asBytes(&rx_desc));
    std.mem.writeInt(u16, mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, mem[0x104..][0..2], 0, .little);

    try std.testing.expect(net.handleQueue(NetDevice.QUEUE_TX, &txq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.tx_packets);
    try std.testing.expect(net.drainRx(&rxq, &mem));
    try std.testing.expectEqual(@as(u64, 1), net.rx_packets);
    try std.testing.expectEqualStrings(eth, mem[0x700 + NET_HDR_LEN .. 0x700 + NET_HDR_LEN + eth.len]);

    // Check MAC + link-up status in config space.
    var cfg: [8]u8 = undefined;
    net.readConfig(0, &cfg);
    try std.testing.expectEqualSlices(u8, &net.mac, cfg[0..6]);
    try std.testing.expectEqual(VIRTIO_NET_S_LINK_UP, std.mem.readInt(u16, cfg[6..8], .little));
}
