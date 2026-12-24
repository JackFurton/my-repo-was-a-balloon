//! VirtIO 1.2 MMIO v2 transport (pure Zig, pluggable device backend).

const std = @import("std");
const queue_mod = @import("queue.zig");

pub const MMIO_BASE_ADDR: u64 = 0xD000_0000;
pub const MMIO_STRIDE: u64 = 0x1000;

pub const MAGIC_VALUE: u32 = 0x7472_6976; // "virt"
pub const VERSION_V2: u32 = 2;
pub const VENDOR_BALLOON: u32 = 0xBA11_0001;

// VirtIO MMIO register offsets (VirtIO 1.2 §4.2.2).
pub const REG_MAGIC_VALUE: u64 = 0x000;
pub const REG_VERSION: u64 = 0x004;
pub const REG_DEVICE_ID: u64 = 0x008;
pub const REG_VENDOR_ID: u64 = 0x00C;
pub const REG_DEVICE_FEATURES: u64 = 0x010;
pub const REG_DEVICE_FEATURES_SEL: u64 = 0x014;
pub const REG_DRIVER_FEATURES: u64 = 0x020;
pub const REG_DRIVER_FEATURES_SEL: u64 = 0x024;
pub const REG_QUEUE_SEL: u64 = 0x030;
pub const REG_QUEUE_NUM_MAX: u64 = 0x034;
pub const REG_QUEUE_NUM: u64 = 0x038;
pub const REG_QUEUE_READY: u64 = 0x044;
pub const REG_QUEUE_NOTIFY: u64 = 0x050;
pub const REG_INTERRUPT_STATUS: u64 = 0x060;
pub const REG_INTERRUPT_ACK: u64 = 0x064;
pub const REG_STATUS: u64 = 0x070;
pub const REG_QUEUE_DESC_LOW: u64 = 0x080;
pub const REG_QUEUE_DESC_HIGH: u64 = 0x084;
pub const REG_QUEUE_DRIVER_LOW: u64 = 0x090;
pub const REG_QUEUE_DRIVER_HIGH: u64 = 0x094;
pub const REG_QUEUE_DEVICE_LOW: u64 = 0x0A0;
pub const REG_QUEUE_DEVICE_HIGH: u64 = 0x0A4;
pub const REG_CONFIG_GENERATION: u64 = 0x0FC;
pub const REG_CONFIG: u64 = 0x100;

pub const INT_VRING: u32 = 1 << 0;
pub const INT_CONFIG: u32 = 1 << 1;

pub const VIRTIO_F_VERSION_1: u64 = 1 << 32;

pub fn MmioTransport(comptime Device: type) type {
    return struct {
        const Self = @This();

        device: *Device,
        queues: [Device.NUM_QUEUES]queue_mod.Queue,
        device_features_sel: u32 = 0,
        driver_features_sel: u32 = 0,
        driver_features: u64 = 0,
        queue_sel: u32 = 0,
        interrupt_status: u32 = 0,
        status: u32 = 0,
        config_generation: u32 = 0,
        irq: u32,
        base_addr: u64,

        pub fn init(device: *Device, base_addr: u64, irq: u32) Self {
            var queues: [Device.NUM_QUEUES]queue_mod.Queue = undefined;
            for (&queues) |*q| {
                q.* = queue_mod.Queue.init(Device.MAX_QUEUE_SIZE);
            }
            return .{
                .device = device,
                .queues = queues,
                .irq = irq,
                .base_addr = base_addr,
            };
        }

        pub fn ownsAddr(self: *const Self, phys_addr: u64) bool {
            return phys_addr >= self.base_addr and phys_addr < self.base_addr + MMIO_STRIDE;
        }

        pub fn irqPending(self: *const Self) bool {
            return self.interrupt_status != 0;
        }

        pub fn notifyConfigChange(self: *Self) void {
            self.config_generation +%= 1;
            self.interrupt_status |= INT_CONFIG;
        }

        fn reset(self: *Self) void {
            self.device_features_sel = 0;
            self.driver_features_sel = 0;
            self.driver_features = 0;
            self.queue_sel = 0;
            self.interrupt_status = 0;
            self.status = 0;
            for (&self.queues) |*q| q.reset();
            self.device.reset();
        }

        fn currentQueue(self: *Self) ?*queue_mod.Queue {
            if (self.queue_sel >= self.queues.len) return null;
            return &self.queues[self.queue_sel];
        }

        fn setAddrLow(addr: *u64, val: u32) void {
            addr.* = (addr.* & 0xFFFF_FFFF_0000_0000) | @as(u64, val);
        }

        fn setAddrHigh(addr: *u64, val: u32) void {
            addr.* = (addr.* & 0x0000_0000_FFFF_FFFF) | (@as(u64, val) << 32);
        }

        pub fn read(self: *Self, phys_addr: u64, data: []u8) void {
            const offset = phys_addr - self.base_addr;
            if (offset >= REG_CONFIG) {
                self.device.readConfig(offset - REG_CONFIG, data);
                return;
            }

            const val: u32 = switch (offset) {
                REG_MAGIC_VALUE => MAGIC_VALUE,
                REG_VERSION => VERSION_V2,
                REG_DEVICE_ID => Device.DEVICE_ID,
                REG_VENDOR_ID => VENDOR_BALLOON,
                REG_DEVICE_FEATURES => blk: {
                    const features = self.device.features() | VIRTIO_F_VERSION_1;
                    break :blk if (self.device_features_sel == 0)
                        @truncate(features)
                    else if (self.device_features_sel == 1)
                        @truncate(features >> 32)
                    else
                        0;
                },
                REG_QUEUE_NUM_MAX => if (self.queue_sel < self.queues.len)
                    self.queues[self.queue_sel].max_size
                else
                    0,
                REG_QUEUE_READY => if (self.currentQueue()) |q| @intFromBool(q.ready) else 0,
                REG_INTERRUPT_STATUS => self.interrupt_status,
                REG_STATUS => self.status,
                REG_CONFIG_GENERATION => self.config_generation,
                else => 0,
            };

            @memset(data, 0);
            if (data.len >= 4) {
                std.mem.writeInt(u32, data[0..4], val, .little);
            } else {
                var tmp: [4]u8 = undefined;
                std.mem.writeInt(u32, &tmp, val, .little);
                @memcpy(data, tmp[0..data.len]);
            }
        }

        pub fn write(self: *Self, phys_addr: u64, data: []const u8, guest_mem: []u8) void {
            const offset = phys_addr - self.base_addr;
            if (offset >= REG_CONFIG) {
                self.device.writeConfig(offset - REG_CONFIG, data);
                return;
            }

            var tmp: [4]u8 = @splat(0);
            const copy_len = @min(data.len, 4);
            @memcpy(tmp[0..copy_len], data[0..copy_len]);
            const val = std.mem.readInt(u32, &tmp, .little);

            switch (offset) {
                REG_DEVICE_FEATURES_SEL => self.device_features_sel = val,
                REG_DRIVER_FEATURES => {
                    if (self.driver_features_sel == 0) {
                        setAddrLow(&self.driver_features, val);
                    } else if (self.driver_features_sel == 1) {
                        setAddrHigh(&self.driver_features, val);
                    }
                },
                REG_DRIVER_FEATURES_SEL => self.driver_features_sel = val,
                REG_QUEUE_SEL => self.queue_sel = val,
                REG_QUEUE_NUM => if (self.currentQueue()) |q| {
                    if (val <= q.max_size) q.size = @intCast(val);
                },
                REG_QUEUE_READY => if (self.currentQueue()) |q| {
                    q.ready = (val == 1);
                },
                REG_QUEUE_NOTIFY => {
                    if (val < self.queues.len) {
                        const raised = self.device.handleQueue(val, &self.queues[val], guest_mem);
                        if (raised) {
                            self.interrupt_status |= INT_VRING;
                        }
                    }
                },
                REG_INTERRUPT_ACK => self.interrupt_status &= ~val,
                REG_STATUS => {
                    if (val == 0) {
                        self.reset();
                    } else {
                        self.status = val;
                    }
                },
                REG_QUEUE_DESC_LOW => if (self.currentQueue()) |q| setAddrLow(&q.desc_addr, val),
                REG_QUEUE_DESC_HIGH => if (self.currentQueue()) |q| setAddrHigh(&q.desc_addr, val),
                REG_QUEUE_DRIVER_LOW => if (self.currentQueue()) |q| setAddrLow(&q.avail_addr, val),
                REG_QUEUE_DRIVER_HIGH => if (self.currentQueue()) |q| setAddrHigh(&q.avail_addr, val),
                REG_QUEUE_DEVICE_LOW => if (self.currentQueue()) |q| setAddrLow(&q.used_addr, val),
                REG_QUEUE_DEVICE_HIGH => if (self.currentQueue()) |q| setAddrHigh(&q.used_addr, val),
                else => {},
            }
        }
    };
}

test "MmioTransport advertises v2 magic, features, and resets on STATUS=0" {
    const DummyDevice = struct {
        pub const DEVICE_ID: u32 = 99;
        pub const NUM_QUEUES: usize = 1;
        pub const MAX_QUEUE_SIZE: u16 = 32;
        reset_count: usize = 0,

        pub fn features(_: *const @This()) u64 {
            return 0x1;
        }
        pub fn reset(self: *@This()) void {
            self.reset_count += 1;
        }
        pub fn readConfig(_: *const @This(), _: u64, data: []u8) void {
            @memset(data, 0xAB);
        }
        pub fn writeConfig(_: *@This(), _: u64, _: []const u8) void {}
        pub fn handleQueue(_: *@This(), _: u32, _: *queue_mod.Queue, _: []u8) bool {
            return true;
        }
    };

    var dev: DummyDevice = .{};
    var mmio = MmioTransport(DummyDevice).init(&dev, MMIO_BASE_ADDR, 5);
    var dummy_mem: [64]u8 = @splat(0);

    var buf: [4]u8 = undefined;
    mmio.read(MMIO_BASE_ADDR + REG_MAGIC_VALUE, &buf);
    try std.testing.expectEqual(MAGIC_VALUE, std.mem.readInt(u32, &buf, .little));
    mmio.read(MMIO_BASE_ADDR + REG_VERSION, &buf);
    try std.testing.expectEqual(VERSION_V2, std.mem.readInt(u32, &buf, .little));
    mmio.read(MMIO_BASE_ADDR + REG_DEVICE_ID, &buf);
    try std.testing.expectEqual(@as(u32, 99), std.mem.readInt(u32, &buf, .little));

    // Check high feature word includes VIRTIO_F_VERSION_1 (bit 32 -> bit 0 of word 1).
    var one: [4]u8 = undefined;
    std.mem.writeInt(u32, &one, 1, .little);
    mmio.write(MMIO_BASE_ADDR + REG_DEVICE_FEATURES_SEL, &one, &dummy_mem);
    mmio.read(MMIO_BASE_ADDR + REG_DEVICE_FEATURES, &buf);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, &buf, .little));

    // STATUS = 0 resets device state.
    var zero: [4]u8 = @splat(0);
    mmio.write(MMIO_BASE_ADDR + REG_STATUS, &one, &dummy_mem);
    mmio.write(MMIO_BASE_ADDR + REG_STATUS, &zero, &dummy_mem);
    try std.testing.expectEqual(@as(usize, 1), dev.reset_count);
    try std.testing.expectEqual(@as(u32, 0), mmio.status);
}
