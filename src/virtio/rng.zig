//! VirtIO 1.2 entropy device (`DEVICE_ID = 4`) backed by Linux `getrandom(2)`.

const std = @import("std");
const linux = std.os.linux;
const queue_mod = @import("queue.zig");

pub const RngDevice = struct {
    pub const DEVICE_ID: u32 = 4;
    pub const NUM_QUEUES: usize = 1;
    pub const MAX_QUEUE_SIZE: u16 = 64;

    bytes_served: u64 = 0,

    pub fn features(_: *const RngDevice) u64 {
        return 0;
    }

    pub fn reset(self: *RngDevice) void {
        self.bytes_served = 0;
    }

    pub fn readConfig(_: *const RngDevice, _: u64, data: []u8) void {
        @memset(data, 0);
    }

    pub fn writeConfig(_: *RngDevice, _: u64, _: []const u8) void {}

    pub fn handleQueue(self: *RngDevice, queue_idx: u32, q: *queue_mod.Queue, guest_mem: []u8) bool {
        if (queue_idx != 0) return false;
        var completed = false;
        while (true) {
            var chain = (q.popAvail(guest_mem) catch return completed) orelse break;
            var written: u32 = 0;
            while (chain.next(guest_mem) catch return completed) |desc| {
                if (!desc.isWriteOnly()) continue;
                const dst = desc.slice(guest_mem) catch continue;
                var done: usize = 0;
                while (done < dst.len) {
                    const rc = linux.getrandom(dst.ptr + done, dst.len - done, 0);
                    if (linux.errno(rc) != .SUCCESS) break;
                    done += rc;
                }
                written += @intCast(done);
                self.bytes_served += done;
            }
            q.pushUsed(guest_mem, chain.head_index, written) catch return completed;
            completed = true;
        }
        return completed;
    }
};

test "RngDevice fills write-only descriptor via getrandom(2)" {
    var mem: [2048]u8 = @splat(0);
    var q = queue_mod.Queue.init(8);
    q.size = 4;
    q.ready = true;
    q.desc_addr = 0x000;
    q.avail_addr = 0x100;
    q.used_addr = 0x200;

    const d0 = queue_mod.Desc{ .addr = 0x400, .len = 32, .flags = queue_mod.VRING_DESC_F_WRITE, .next = 0 };
    @memcpy(mem[0..16], std.mem.asBytes(&d0));
    std.mem.writeInt(u16, mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, mem[0x104..][0..2], 0, .little);

    var rng: RngDevice = .{};
    try std.testing.expect(rng.handleQueue(0, &q, &mem));
    try std.testing.expectEqual(@as(u64, 32), rng.bytes_served);
    try std.testing.expectEqual(@as(u32, 32), std.mem.readInt(u32, mem[0x208..][0..4], .little));

    var any_nonzero = false;
    for (mem[0x400..0x420]) |b| {
        if (b != 0) any_nonzero = true;
    }
    try std.testing.expect(any_nonzero);
}
