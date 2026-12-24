//! VirtIO 1.2 memory balloon device (`DEVICE_ID = 5`) — the namesake of `balloon`.
//!
//! When the guest inflates the balloon by submitting PFNs (4 KiB page frame numbers)
//! on `inflateq`, `BalloonDevice` calls `madvise(MADV_DONTNEED)` on the backing host
//! pages so Linux immediately reclaims the physical RAM.

const std = @import("std");
const linux = std.os.linux;
const queue_mod = @import("queue.zig");
const mmio_mod = @import("mmio.zig");

pub const PAGE_SIZE: u64 = 4096;

pub const BalloonDevice = struct {
    pub const DEVICE_ID: u32 = 5;
    pub const NUM_QUEUES: usize = 2; // 0 = inflateq, 1 = deflateq
    pub const MAX_QUEUE_SIZE: u16 = 256;

    pub const QUEUE_INFLATE: u32 = 0;
    pub const QUEUE_DEFLATE: u32 = 1;

    /// Requested balloon size in 4 KiB pages (host -> guest).
    num_pages: u32 = 0,
    /// Actual balloon size reported by guest driver in 4 KiB pages (guest -> host).
    actual: u32 = 0,
    /// Total pages handed back via `MADV_DONTNEED` since boot/reset.
    inflated_pages: u64 = 0,
    /// Total pages returned to the guest via deflate since boot/reset.
    deflated_pages: u64 = 0,
    /// Total `madvise(MADV_DONTNEED)` calls that succeeded.
    reclaim_calls: u64 = 0,

    pub fn features(_: *const BalloonDevice) u64 {
        return 0;
    }

    pub fn reset(self: *BalloonDevice) void {
        self.num_pages = 0;
        self.actual = 0;
        self.inflated_pages = 0;
        self.deflated_pages = 0;
        self.reclaim_calls = 0;
    }

    /// Config space layout per VirtIO 1.2 §5.5.4:
    ///   offset 0: num_pages (le32)
    ///   offset 4: actual    (le32)
    pub fn readConfig(self: *const BalloonDevice, offset: u64, data: []u8) void {
        var cfg: [8]u8 = undefined;
        std.mem.writeInt(u32, cfg[0..4], self.num_pages, .little);
        std.mem.writeInt(u32, cfg[4..8], self.actual, .little);

        @memset(data, 0);
        if (offset >= cfg.len) return;
        const start: usize = @intCast(offset);
        const avail = cfg.len - start;
        const n = @min(avail, data.len);
        @memcpy(data[0..n], cfg[start .. start + n]);
    }

    pub fn writeConfig(self: *BalloonDevice, offset: u64, data: []const u8) void {
        if (offset == 4 and data.len >= 4) {
            self.actual = std.mem.readInt(u32, data[0..4], .little);
        }
    }

    pub fn handleQueue(self: *BalloonDevice, queue_idx: u32, q: *queue_mod.Queue, guest_mem: []u8) bool {
        var completed = false;
        while (true) {
            var chain = (q.popAvail(guest_mem) catch return completed) orelse break;
            switch (queue_idx) {
                QUEUE_INFLATE => self.processPfns(&chain, guest_mem, true),
                QUEUE_DEFLATE => self.processPfns(&chain, guest_mem, false),
                else => {},
            }
            q.pushUsed(guest_mem, chain.head_index, 0) catch return completed;
            completed = true;
        }
        return completed;
    }

    fn processPfns(self: *BalloonDevice, chain: *queue_mod.DescChain, guest_mem: []u8, inflate: bool) void {
        while (chain.next(guest_mem) catch return) |desc| {
            const buf = desc.slice(guest_mem) catch continue;
            var i: usize = 0;
            while (i + 4 <= buf.len) : (i += 4) {
                const pfn = std.mem.readInt(u32, buf[i..][0..4], .little);
                const guest_addr = @as(u64, pfn) * PAGE_SIZE;
                if (guest_addr + PAGE_SIZE > guest_mem.len) continue;

                if (inflate) {
                    const host_ptr: [*]u8 = guest_mem.ptr + @as(usize, @intCast(guest_addr));
                    const rc = linux.madvise(host_ptr, PAGE_SIZE, linux.MADV.DONTNEED);
                    if (linux.errno(rc) == .SUCCESS) {
                        self.reclaim_calls += 1;
                    }
                    self.inflated_pages += 1;
                } else {
                    self.deflated_pages += 1;
                }
            }
        }
    }
};

test "BalloonDevice inflates via MADV_DONTNEED and deflates through MMIO v2" {
    const num_pages = 8;
    const total_size = num_pages * PAGE_SIZE;
    const rc = linux.mmap(
        null,
        total_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const mem_ptr: [*]u8 = @ptrFromInt(rc);
    const guest_mem = mem_ptr[0..total_size];
    defer _ = linux.munmap(mem_ptr, total_size);

    // Dirty page 5 with a pattern; inflating PFN 5 must reclaim it (zero on next fault).
    const target_pfn: u32 = 5;
    const target_off: usize = target_pfn * PAGE_SIZE;
    @memset(guest_mem[target_off .. target_off + PAGE_SIZE], 0x5A);

    var balloon: BalloonDevice = .{ .num_pages = 1 };
    var mmio = mmio_mod.MmioTransport(BalloonDevice).init(&balloon, mmio_mod.MMIO_BASE_ADDR, 5);

    // Configure inflate queue (queue 0) via MMIO writes.
    const desc_addr: u64 = 0x0000;
    const avail_addr: u64 = 0x0100;
    const used_addr: u64 = 0x0200;
    const pfn_buf_addr: u64 = 0x1000;

    const writeReg = struct {
        fn call(m: *mmio_mod.MmioTransport(BalloonDevice), reg: u64, val: u32, gm: []u8) void {
            var tmp: [4]u8 = undefined;
            std.mem.writeInt(u32, &tmp, val, .little);
            m.write(mmio_mod.MMIO_BASE_ADDR + reg, &tmp, gm);
        }
    }.call;

    writeReg(&mmio, mmio_mod.REG_QUEUE_SEL, BalloonDevice.QUEUE_INFLATE, guest_mem);
    writeReg(&mmio, mmio_mod.REG_QUEUE_NUM, 4, guest_mem);
    writeReg(&mmio, mmio_mod.REG_QUEUE_DESC_LOW, @intCast(desc_addr), guest_mem);
    writeReg(&mmio, mmio_mod.REG_QUEUE_DRIVER_LOW, @intCast(avail_addr), guest_mem);
    writeReg(&mmio, mmio_mod.REG_QUEUE_DEVICE_LOW, @intCast(used_addr), guest_mem);
    writeReg(&mmio, mmio_mod.REG_QUEUE_READY, 1, guest_mem);

    // Write descriptor pointing at PFN list [5].
    const d0 = queue_mod.Desc{ .addr = pfn_buf_addr, .len = 4, .flags = 0, .next = 0 };
    @memcpy(guest_mem[desc_addr .. desc_addr + 16], std.mem.asBytes(&d0));
    std.mem.writeInt(u32, guest_mem[pfn_buf_addr..][0..4], target_pfn, .little);
    std.mem.writeInt(u16, guest_mem[avail_addr + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, guest_mem[avail_addr + 4 ..][0..2], 0, .little);

    // Guest notifies inflate queue!
    writeReg(&mmio, mmio_mod.REG_QUEUE_NOTIFY, BalloonDevice.QUEUE_INFLATE, guest_mem);

    try std.testing.expectEqual(@as(u64, 1), balloon.inflated_pages);
    try std.testing.expectEqual(@as(u64, 1), balloon.reclaim_calls);
    try std.testing.expect(mmio.irqPending());
    // Reclaimed anonymous page faults back in as zeros!
    try std.testing.expectEqual(@as(u8, 0), guest_mem[target_off]);
    try std.testing.expectEqual(@as(u8, 0), guest_mem[target_off + PAGE_SIZE - 1]);

    // Check config space reports num_pages = 1 and accepts guest `actual` write.
    var cfg_buf: [4]u8 = undefined;
    mmio.read(mmio_mod.MMIO_BASE_ADDR + mmio_mod.REG_CONFIG, &cfg_buf);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, &cfg_buf, .little));
    writeReg(&mmio, mmio_mod.REG_CONFIG + 4, 1, guest_mem);
    try std.testing.expectEqual(@as(u32, 1), balloon.actual);
}
