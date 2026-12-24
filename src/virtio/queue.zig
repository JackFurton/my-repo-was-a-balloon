//! VirtIO 1.2 split virtqueue implementation (pure Zig, zero allocations).

const std = @import("std");

pub const VRING_DESC_F_NEXT: u16 = 1 << 0;
pub const VRING_DESC_F_WRITE: u16 = 1 << 1;
pub const VRING_DESC_F_INDIRECT: u16 = 1 << 2;

pub const Desc = extern struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,
};

pub const UsedElem = extern struct {
    id: u32,
    len: u32,
};

comptime {
    if (@sizeOf(Desc) != 16) @compileError("vring_desc must be 16 bytes");
    if (@sizeOf(UsedElem) != 8) @compileError("vring_used_elem must be 8 bytes");
}

pub const QueueError = error{
    NotReady,
    OutOfBounds,
    DescriptorLoop,
};

pub const Descriptor = struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,

    pub fn isWriteOnly(self: Descriptor) bool {
        return self.flags & VRING_DESC_F_WRITE != 0;
    }

    pub fn hasNext(self: Descriptor) bool {
        return self.flags & VRING_DESC_F_NEXT != 0;
    }

    pub fn slice(self: Descriptor, guest_mem: []u8) QueueError![]u8 {
        const end = std.math.add(u64, self.addr, self.len) catch return error.OutOfBounds;
        if (end > guest_mem.len) return error.OutOfBounds;
        const start: usize = @intCast(self.addr);
        const len: usize = @intCast(self.len);
        return guest_mem[start .. start + len];
    }
};

pub const DescChain = struct {
    queue: *const Queue,
    head_index: u16,
    current_index: ?u16,
    steps: u16 = 0,

    pub fn next(self: *DescChain, guest_mem: []const u8) QueueError!?Descriptor {
        const idx = self.current_index orelse return null;
        if (idx >= self.queue.size) return error.OutOfBounds;
        if (self.steps >= self.queue.size) return error.DescriptorLoop;

        const desc = try self.queue.readDesc(guest_mem, idx);
        self.steps += 1;
        self.current_index = if (desc.hasNext()) desc.next else null;
        return desc;
    }
};

pub const Queue = struct {
    max_size: u16,
    size: u16 = 0,
    ready: bool = false,
    desc_addr: u64 = 0,
    avail_addr: u64 = 0,
    used_addr: u64 = 0,
    next_avail: u16 = 0,

    pub fn init(max_size: u16) Queue {
        return .{ .max_size = max_size };
    }

    pub fn reset(self: *Queue) void {
        self.* = init(self.max_size);
    }

    pub fn readDesc(self: *const Queue, guest_mem: []const u8, index: u16) QueueError!Descriptor {
        const off_u64 = self.desc_addr + @as(u64, index) * @sizeOf(Desc);
        const end_u64 = std.math.add(u64, off_u64, @sizeOf(Desc)) catch return error.OutOfBounds;
        if (end_u64 > guest_mem.len) return error.OutOfBounds;
        const off: usize = @intCast(off_u64);
        var raw: Desc = undefined;
        @memcpy(std.mem.asBytes(&raw), guest_mem[off .. off + @sizeOf(Desc)]);
        return .{
            .addr = raw.addr,
            .len = raw.len,
            .flags = raw.flags,
            .next = raw.next,
        };
    }

    fn readU16(guest_mem: []const u8, addr: u64) QueueError!u16 {
        const end = std.math.add(u64, addr, 2) catch return error.OutOfBounds;
        if (end > guest_mem.len) return error.OutOfBounds;
        const off: usize = @intCast(addr);
        return std.mem.readInt(u16, guest_mem[off..][0..2], .little);
    }

    fn writeU32(guest_mem: []u8, addr: u64, val: u32) QueueError!void {
        const end = std.math.add(u64, addr, 4) catch return error.OutOfBounds;
        if (end > guest_mem.len) return error.OutOfBounds;
        const off: usize = @intCast(addr);
        std.mem.writeInt(u32, guest_mem[off..][0..4], val, .little);
    }

    /// Pops the next available descriptor chain from the driver's avail ring.
    pub fn popAvail(self: *Queue, guest_mem: []const u8) QueueError!?DescChain {
        if (!self.ready or self.size == 0) return error.NotReady;

        // struct vring_avail { u16 flags; u16 idx; u16 ring[size]; };
        const avail_idx = try readU16(guest_mem, self.avail_addr + 2);
        if (avail_idx == self.next_avail) return null;

        const slot: u64 = self.next_avail % self.size;
        const head = try readU16(guest_mem, self.avail_addr + 4 + slot * 2);
        if (head >= self.size) return error.OutOfBounds;

        self.next_avail +%= 1;
        return .{
            .queue = self,
            .head_index = head,
            .current_index = head,
        };
    }

    /// Publishes a completed descriptor chain head onto the used ring.
    pub fn pushUsed(self: *Queue, guest_mem: []u8, head_index: u16, bytes_written: u32) QueueError!void {
        if (!self.ready or self.size == 0) return error.NotReady;

        // struct vring_used { u16 flags; u16 idx; vring_used_elem ring[size]; };
        const used_idx = try readU16(guest_mem, self.used_addr + 2);
        const slot: u64 = used_idx % self.size;
        const elem_addr = self.used_addr + 4 + slot * @sizeOf(UsedElem);

        try writeU32(guest_mem, elem_addr, head_index);
        try writeU32(guest_mem, elem_addr + 4, bytes_written);
        // Ensure element write is visible before advancing used.idx.
        const idx_addr = std.math.add(u64, self.used_addr, 2) catch return error.OutOfBounds;
        const idx_end = std.math.add(u64, idx_addr, 2) catch return error.OutOfBounds;
        if (idx_end > guest_mem.len or (idx_addr & 1) != 0) return error.OutOfBounds;
        const idx_ptr: *u16 = @ptrCast(@alignCast(guest_mem.ptr + @as(usize, @intCast(idx_addr))));
        @atomicStore(u16, idx_ptr, used_idx +% 1, .release);
    }
};

test "Queue pops chained descriptors and publishes used element" {
    var mem: [4096]u8 = @splat(0);

    var q = Queue.init(16);
    q.size = 4;
    q.ready = true;
    q.desc_addr = 0x000;
    q.avail_addr = 0x100;
    q.used_addr = 0x200;

    // Desc 0 -> Desc 1
    const d0 = Desc{ .addr = 0x400, .len = 8, .flags = VRING_DESC_F_NEXT, .next = 1 };
    const d1 = Desc{ .addr = 0x500, .len = 4, .flags = VRING_DESC_F_WRITE, .next = 0 };
    @memcpy(mem[0..16], std.mem.asBytes(&d0));
    @memcpy(mem[16..32], std.mem.asBytes(&d1));

    // Avail ring: idx=1, ring[0]=0
    std.mem.writeInt(u16, mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, mem[0x104..][0..2], 0, .little);

    var chain = (try q.popAvail(&mem)).?;
    const first = (try chain.next(&mem)).?;
    try std.testing.expectEqual(@as(u64, 0x400), first.addr);
    try std.testing.expect(!first.isWriteOnly());

    const second = (try chain.next(&mem)).?;
    try std.testing.expectEqual(@as(u64, 0x500), second.addr);
    try std.testing.expect(second.isWriteOnly());
    try std.testing.expectEqual(@as(?Descriptor, null), try chain.next(&mem));

    try q.pushUsed(&mem, chain.head_index, 4);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, mem[0x202..][0..2], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, mem[0x204..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, mem[0x208..][0..4], .little));
    try std.testing.expectEqual(@as(?DescChain, null), try q.popAvail(&mem));
}

test "Queue detects cyclic descriptor chains" {
    var mem: [1024]u8 = @splat(0);
    var q = Queue.init(4);
    q.size = 2;
    q.ready = true;
    q.desc_addr = 0;
    q.avail_addr = 0x100;
    q.used_addr = 0x200;

    // Desc 0 points back to itself.
    const d0 = Desc{ .addr = 0x300, .len = 4, .flags = VRING_DESC_F_NEXT, .next = 0 };
    @memcpy(mem[0..16], std.mem.asBytes(&d0));
    std.mem.writeInt(u16, mem[0x102..][0..2], 1, .little);
    std.mem.writeInt(u16, mem[0x104..][0..2], 0, .little);

    var chain = (try q.popAvail(&mem)).?;
    _ = try chain.next(&mem);
    _ = try chain.next(&mem);
    try std.testing.expectError(error.DescriptorLoop, chain.next(&mem));
}
