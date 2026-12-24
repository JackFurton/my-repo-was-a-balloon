//! Minimal x86_64 HPET (High Precision Event Timer) MMIO emulator at 0xFED0_0000.

const std = @import("std");

pub const HPET_BASE_ADDR: u64 = 0xFED0_0000;
pub const HPET_SIZE: u64 = 0x1000;

pub const REG_CAPABILITIES: u64 = 0x000;
pub const REG_CONFIG: u64 = 0x010;
pub const REG_MAIN_COUNTER: u64 = 0x0F0;

/// 10 ns per tick (100 MHz), matching typical QEMU HPET (`0x0098_9680`).
pub const FEMTOSECONDS_PER_TICK: u32 = 10_000_000;
pub const NANOS_PER_TICK: u64 = 10;

/// Revision 1 (bits 7:0), 3 timers (NUM_TIM_CAP = 2, bits 12:8), 64-bit counter (bit 13).
pub const CAPABILITIES_LOW: u32 = 0x0000_2201;
pub const CAPABILITIES_VALUE: u64 = (@as(u64, FEMTOSECONDS_PER_TICK) << 32) | CAPABILITIES_LOW;

pub const CONFIG_ENABLE_CNF: u64 = 1 << 0;

pub const Hpet = struct {
    config: u64 = 0,
    counter_base: u64 = 0,
    enable_timestamp_ns: u64 = 0,
    clock_fn: *const fn () u64 = hostMonotonicNanos,

    pub fn initWithClock(clock_fn: *const fn () u64) Hpet {
        return .{ .clock_fn = clock_fn };
    }

    pub fn ownsAddr(self: *const Hpet, phys_addr: u64) bool {
        _ = self;
        return phys_addr >= HPET_BASE_ADDR and phys_addr < HPET_BASE_ADDR + HPET_SIZE;
    }

    pub fn isEnabled(self: *const Hpet) bool {
        return (self.config & CONFIG_ENABLE_CNF) != 0;
    }

    pub fn reset(self: *Hpet) void {
        self.config = 0;
        self.counter_base = 0;
        self.enable_timestamp_ns = 0;
    }

    fn currentCounterAt(self: *const Hpet, now_ns: u64) u64 {
        if (!self.isEnabled()) return self.counter_base;
        if (now_ns <= self.enable_timestamp_ns) return self.counter_base;
        const elapsed_ns = now_ns - self.enable_timestamp_ns;
        return self.counter_base +% (elapsed_ns / NANOS_PER_TICK);
    }

    fn currentCounter(self: *const Hpet) u64 {
        if (!self.isEnabled()) return self.counter_base;
        return self.currentCounterAt(self.clock_fn());
    }

    fn setConfig(self: *Hpet, new_config: u64) void {
        const masked = new_config & CONFIG_ENABLE_CNF;
        const was_enabled = self.isEnabled();
        const will_enable = (masked & CONFIG_ENABLE_CNF) != 0;
        if (!was_enabled and will_enable) {
            self.enable_timestamp_ns = self.clock_fn();
        } else if (was_enabled and !will_enable) {
            self.counter_base = self.currentCounterAt(self.clock_fn());
        }
        self.config = masked;
    }

    pub fn read(self: *const Hpet, phys_addr: u64, out: []u8) void {
        if (out.len == 0) return;
        @memset(out, 0);
        if (!self.ownsAddr(phys_addr)) return;

        const start_offset = phys_addr - HPET_BASE_ADDR;
        // Sample at most once per read so multi-byte counter reads are consistent.
        var sampled_counter: ?u64 = null;

        var i: usize = 0;
        while (i < out.len) : (i += 1) {
            const off = start_offset + i;
            if (off >= HPET_SIZE) break;
            const reg_base = off & ~@as(u64, 7);
            const bit_shift: u6 = @intCast((off & 7) * 8);
            const reg_val: u64 = switch (reg_base) {
                REG_CAPABILITIES => CAPABILITIES_VALUE,
                REG_CONFIG => self.config,
                REG_MAIN_COUNTER => blk: {
                    if (sampled_counter == null) {
                        sampled_counter = self.currentCounter();
                    }
                    break :blk sampled_counter.?;
                },
                else => 0,
            };
            out[i] = @truncate(reg_val >> bit_shift);
        }
    }

    pub fn write(self: *Hpet, phys_addr: u64, data: []const u8) void {
        if (data.len == 0 or !self.ownsAddr(phys_addr)) return;

        const start_offset = phys_addr - HPET_BASE_ADDR;
        const end_offset = @min(start_offset +| data.len, HPET_SIZE);

        if (overlapsReg(start_offset, end_offset, REG_CONFIG)) {
            var config_bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &config_bytes, self.config, .little);
            applyOverlap(&config_bytes, REG_CONFIG, start_offset, end_offset, data);
            const new_config = std.mem.readInt(u64, &config_bytes, .little);
            self.setConfig(new_config);
        }

        if (overlapsReg(start_offset, end_offset, REG_MAIN_COUNTER)) {
            const now_ns: ?u64 = if (self.isEnabled()) self.clock_fn() else null;
            var counter_val = if (now_ns) |t| self.currentCounterAt(t) else self.counter_base;

            var counter_bytes: [8]u8 = undefined;
            std.mem.writeInt(u64, &counter_bytes, counter_val, .little);
            applyOverlap(&counter_bytes, REG_MAIN_COUNTER, start_offset, end_offset, data);
            counter_val = std.mem.readInt(u64, &counter_bytes, .little);

            self.counter_base = counter_val;
            if (now_ns) |t| {
                self.enable_timestamp_ns = t;
            }
        }
    }
};

fn overlapsReg(start: u64, end: u64, reg: u64) bool {
    return start < reg + 8 and end > reg;
}

fn applyOverlap(reg_bytes: *[8]u8, reg: u64, start: u64, end: u64, data: []const u8) void {
    const overlap_start = @max(start, reg);
    const overlap_end = @min(end, reg + 8);
    var off = overlap_start;
    while (off < overlap_end) : (off += 1) {
        reg_bytes[@intCast(off - reg)] = data[@intCast(off - start)];
    }
}

fn hostMonotonicNanos() u64 {
    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
    const rc = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    if (std.os.linux.errno(rc) != .SUCCESS) return 0;
    const sec: i128 = ts.sec;
    const nsec: i128 = ts.nsec;
    const total: i128 = sec * std.time.ns_per_s + nsec;
    if (total <= 0) return 0;
    return @truncate(@as(u128, @intCast(total)));
}

var test_clock_ns: u64 = 0;

fn fakeClock() u64 {
    return test_clock_ns;
}

fn readU64(hpet: *const Hpet, offset: u64) u64 {
    var buf: [8]u8 = undefined;
    hpet.read(HPET_BASE_ADDR + offset, &buf);
    return std.mem.readInt(u64, &buf, .little);
}

fn readU32(hpet: *const Hpet, offset: u64) u32 {
    var buf: [4]u8 = undefined;
    hpet.read(HPET_BASE_ADDR + offset, &buf);
    return std.mem.readInt(u32, &buf, .little);
}

fn writeU64(hpet: *Hpet, offset: u64, val: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, val, .little);
    hpet.write(HPET_BASE_ADDR + offset, &buf);
}

test "ownsAddr checks 4 KiB window boundaries" {
    const hpet: Hpet = .{};
    try std.testing.expect(!hpet.ownsAddr(0));
    try std.testing.expect(!hpet.ownsAddr(HPET_BASE_ADDR - 1));
    try std.testing.expect(hpet.ownsAddr(HPET_BASE_ADDR));
    try std.testing.expect(hpet.ownsAddr(HPET_BASE_ADDR + REG_MAIN_COUNTER));
    try std.testing.expect(hpet.ownsAddr(HPET_BASE_ADDR + HPET_SIZE - 1));
    try std.testing.expect(!hpet.ownsAddr(HPET_BASE_ADDR + HPET_SIZE));
    try std.testing.expect(!hpet.ownsAddr(std.math.maxInt(u64)));
}

test "CAPABILITIES exposes 10ns period, rev 1, 3 timers, 64-bit counter, and is read-only" {
    var hpet: Hpet = .{};

    const cap = readU64(&hpet, REG_CAPABILITIES);
    try std.testing.expectEqual(@as(u32, FEMTOSECONDS_PER_TICK), @as(u32, @truncate(cap >> 32)));
    try std.testing.expectEqual(@as(u32, 0x0098_9680), readU32(&hpet, REG_CAPABILITIES + 4));
    try std.testing.expectEqual(@as(u32, 0x0000_2201), readU32(&hpet, REG_CAPABILITIES));
    try std.testing.expectEqual(@as(u64, 1), cap & 0xFF); // rev 1
    try std.testing.expectEqual(@as(u64, 2), (cap >> 8) & 0x1F); // NUM_TIM_CAP = 3 - 1
    try std.testing.expectEqual(@as(u64, 1), (cap >> 13) & 1); // COUNT_SIZE_CAP = 64-bit

    // Writes to CAPABILITIES must be ignored.
    writeU64(&hpet, REG_CAPABILITIES, 0xDEAD_BEEF_CAFE_BABE);
    try std.testing.expectEqual(CAPABILITIES_VALUE, readU64(&hpet, REG_CAPABILITIES));
}

test "CONFIG toggles enable_cnf and masks reserved bits" {
    test_clock_ns = 1_000;
    var hpet = Hpet.initWithClock(fakeClock);

    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_CONFIG));
    try std.testing.expect(!hpet.isEnabled());

    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    try std.testing.expectEqual(CONFIG_ENABLE_CNF, readU64(&hpet, REG_CONFIG));
    try std.testing.expect(hpet.isEnabled());

    // Reserved bits are ignored/masked; enable_cnf remains set.
    writeU64(&hpet, REG_CONFIG, std.math.maxInt(u64));
    try std.testing.expectEqual(CONFIG_ENABLE_CNF, readU64(&hpet, REG_CONFIG));

    // Single-byte write to offset +1 must preserve bit 0 at offset +0.
    hpet.write(HPET_BASE_ADDR + REG_CONFIG + 1, &[_]u8{0xFF});
    try std.testing.expectEqual(CONFIG_ENABLE_CNF, readU64(&hpet, REG_CONFIG));

    // Single-byte write to offset +0 clears enable_cnf.
    hpet.write(HPET_BASE_ADDR + REG_CONFIG, &[_]u8{0x00});
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_CONFIG));
    try std.testing.expect(!hpet.isEnabled());
}

test "counter stays paused when disabled and advances when enabled" {
    test_clock_ns = 10_000;
    var hpet = Hpet.initWithClock(fakeClock);

    // Disabled: advancing clock does not move counter.
    test_clock_ns = 50_000;
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_MAIN_COUNTER));

    // Writing while disabled stores value and keeps it frozen.
    writeU64(&hpet, REG_MAIN_COUNTER, 123);
    test_clock_ns = 90_000;
    try std.testing.expectEqual(@as(u64, 123), readU64(&hpet, REG_MAIN_COUNTER));

    // Enable at 90_000 ns; advance 255 ns -> +25 ticks (10 ns/tick).
    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    test_clock_ns = 90_255;
    try std.testing.expectEqual(@as(u64, 148), readU64(&hpet, REG_MAIN_COUNTER));

    // Redundant write leaving enable_cnf set preserves sub-tick progress (5 ns).
    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    test_clock_ns = 90_260;
    try std.testing.expectEqual(@as(u64, 149), readU64(&hpet, REG_MAIN_COUNTER));

    // Disable at 90_260 ns freezes counter at 149 despite clock jumping forward.
    writeU64(&hpet, REG_CONFIG, 0);
    test_clock_ns = 200_000;
    try std.testing.expectEqual(@as(u64, 149), readU64(&hpet, REG_MAIN_COUNTER));

    // Re-enable at 200_000 ns resumes cleanly from 149 without counting paused time.
    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    try std.testing.expectEqual(@as(u64, 149), readU64(&hpet, REG_MAIN_COUNTER));
    test_clock_ns = 200_100;
    try std.testing.expectEqual(@as(u64, 159), readU64(&hpet, REG_MAIN_COUNTER));

    // Writing counter while enabled re-anchors cleanly.
    writeU64(&hpet, REG_MAIN_COUNTER, 0x1_0000_0000);
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), readU64(&hpet, REG_MAIN_COUNTER));
    test_clock_ns = 200_150;
    try std.testing.expectEqual(@as(u64, 0x1_0000_0005), readU64(&hpet, REG_MAIN_COUNTER));

    // A non-monotonic clock sample must never underflow.
    test_clock_ns = 199_000;
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), readU64(&hpet, REG_MAIN_COUNTER));
}

test "sub-8-byte, offset, cross-register, and out-of-range accesses" {
    test_clock_ns = 0;
    var hpet = Hpet.initWithClock(fakeClock);

    // 1-byte and 2-byte reads from CAPABILITIES.
    var b1: [1]u8 = undefined;
    hpet.read(HPET_BASE_ADDR + REG_CAPABILITIES + 4, &b1);
    try std.testing.expectEqual(@as(u8, 0x80), b1[0]); // LSB of 0x0098_9680

    var b2: [2]u8 = undefined;
    hpet.read(HPET_BASE_ADDR + REG_CAPABILITIES, &b2);
    try std.testing.expectEqual(@as(u16, 0x2201), std.mem.readInt(u16, &b2, .little));

    // Partial write to high 32 bits of MAIN_COUNTER and split reads.
    var hi: [4]u8 = undefined;
    std.mem.writeInt(u32, &hi, 0x1234_5678, .little);
    hpet.write(HPET_BASE_ADDR + REG_MAIN_COUNTER + 4, &hi);
    var lo: [4]u8 = undefined;
    std.mem.writeInt(u32, &lo, 0x9ABC_DEF0, .little);
    hpet.write(HPET_BASE_ADDR + REG_MAIN_COUNTER, &lo);

    try std.testing.expectEqual(@as(u32, 0x9ABC_DEF0), readU32(&hpet, REG_MAIN_COUNTER));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), readU32(&hpet, REG_MAIN_COUNTER + 4));
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9ABC_DEF0), readU64(&hpet, REG_MAIN_COUNTER));

    // Cross-register 8-byte read spanning high counter word and reserved zero word at 0x0F8.
    try std.testing.expectEqual(@as(u64, 0x0000_0000_1234_5678), readU64(&hpet, REG_MAIN_COUNTER + 4));

    // Read crossing past HPET_SIZE fills trailing bytes with 0.
    var tail: [4]u8 = @splat(0xAA);
    hpet.read(HPET_BASE_ADDR + HPET_SIZE - 2, &tail);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &tail);

    // Out-of-range read fills buffer with 0 and out-of-range write is a no-op.
    var oor: [8]u8 = @splat(0xFF);
    hpet.read(HPET_BASE_ADDR + HPET_SIZE, &oor);
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, &oor, .little));
    hpet.write(HPET_BASE_ADDR - 8, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF });
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_CONFIG));
}

test "reset clears config and counter while preserving clock_fn" {
    test_clock_ns = 5_000;
    var hpet = Hpet.initWithClock(fakeClock);
    writeU64(&hpet, REG_MAIN_COUNTER, 42);
    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    test_clock_ns = 5_100;
    try std.testing.expectEqual(@as(u64, 52), readU64(&hpet, REG_MAIN_COUNTER));

    hpet.reset();
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_CONFIG));
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_MAIN_COUNTER));

    // Fake clock is still wired after reset.
    test_clock_ns = 10_000;
    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    test_clock_ns = 10_070;
    try std.testing.expectEqual(@as(u64, 7), readU64(&hpet, REG_MAIN_COUNTER));
}

test "real host MONOTONIC clock advances main counter" {
    var hpet: Hpet = .{};
    try std.testing.expectEqual(@as(u64, 0), readU64(&hpet, REG_MAIN_COUNTER));

    writeU64(&hpet, REG_CONFIG, CONFIG_ENABLE_CNF);
    const t0 = readU64(&hpet, REG_MAIN_COUNTER);

    const req: std.os.linux.timespec = .{ .sec = 0, .nsec = 1_000_000 }; // 1 ms
    _ = std.os.linux.nanosleep(&req, null);

    const t1 = readU64(&hpet, REG_MAIN_COUNTER);
    try std.testing.expect(t1 > t0);
    // 1 ms at 10 ns/tick is 100,000 ticks; assert a conservative lower bound to avoid flakiness.
    try std.testing.expect(t1 - t0 >= 1_000);
}
