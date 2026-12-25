//! Pure-Zig Limine v6 Multiprocessor (`limine_mp_response` + `limine_mp_info[]`)
//! response builder matching the layout verified against Duke's `Smp.java`.
//!
//! Guest memory layout written at `cfg.base_addr` (8-byte aligned):
//!   - `base_addr + 0`                    : `LimineMpResponse` (32 bytes)
//!   - `base_addr + 32`                   : `u64[cpu_count]` array of HHDM virt ptrs
//!   - `base_addr + 32 + 8 * cpu_count`   : `LimineMpInfo[cpu_count]` (32 bytes each)
//!
//! To release an AP, the guest writes `extra_argument` first and then writes
//! `goto_address` to the CPU's `limine_mp_info` struct.

const std = @import("std");
const builtin = @import("builtin");

pub const DEFAULT_HHDM_OFFSET: u64 = 0xFFFF_8000_0000_0000;
/// Default placement inside bootloader-reclaimable RAM (clear of `src/limine.zig`'s
/// `RESPONSE_AREA_ADDR` at `0x0003_0000`).
pub const DEFAULT_MP_RESP_BASE: u64 = 0x0003_2000;

/// Maximum CPUs supported with 8-bit LAPIC IDs (0..254).
pub const MAX_CPUS: usize = 255;

/// Response flag indicating x2APIC mode is enabled.
pub const MP_FLAG_X2APIC: u32 = 1 << 0;

/// Limine v6 `limine_mp_response` (32 bytes).
pub const LimineMpResponse = extern struct {
    revision: u64 align(1) = 0,
    flags: u32 align(1) = 0,
    bsp_lapic_id: u32 align(1) = 0,
    cpu_count: u64 align(1),
    /// HHDM-mapped virtual pointer to `u64[cpu_count]` of HHDM-mapped `LimineMpInfo` pointers.
    cpus: u64 align(1),
};

/// Limine v6 `limine_mp_info` (32 bytes).
pub const LimineMpInfo = extern struct {
    processor_id: u32 align(1),
    lapic_id: u32 align(1),
    reserved: u64 align(1) = 0,
    goto_address: u64 align(1) = 0,
    extra_argument: u64 align(1) = 0,
};

comptime {
    if (@sizeOf(LimineMpResponse) != 32) @compileError("LimineMpResponse must be 32 bytes");
    if (@sizeOf(LimineMpInfo) != 32) @compileError("LimineMpInfo must be 32 bytes");

    if (@offsetOf(LimineMpResponse, "revision") != 0) @compileError("LimineMpResponse.revision offset mismatch");
    if (@offsetOf(LimineMpResponse, "flags") != 8) @compileError("LimineMpResponse.flags offset mismatch");
    if (@offsetOf(LimineMpResponse, "bsp_lapic_id") != 12) @compileError("LimineMpResponse.bsp_lapic_id offset mismatch");
    if (@offsetOf(LimineMpResponse, "cpu_count") != 16) @compileError("LimineMpResponse.cpu_count offset mismatch");
    if (@offsetOf(LimineMpResponse, "cpus") != 24) @compileError("LimineMpResponse.cpus offset mismatch");

    if (@offsetOf(LimineMpInfo, "processor_id") != 0) @compileError("LimineMpInfo.processor_id offset mismatch");
    if (@offsetOf(LimineMpInfo, "lapic_id") != 4) @compileError("LimineMpInfo.lapic_id offset mismatch");
    if (@offsetOf(LimineMpInfo, "reserved") != 8) @compileError("LimineMpInfo.reserved offset mismatch");
    if (@offsetOf(LimineMpInfo, "goto_address") != 16) @compileError("LimineMpInfo.goto_address offset mismatch");
    if (@offsetOf(LimineMpInfo, "extra_argument") != 24) @compileError("LimineMpInfo.extra_argument offset mismatch");
}

pub const MpRespConfig = struct {
    /// Guest physical address where `LimineMpResponse` is written (must be 8-byte aligned).
    base_addr: u64 = DEFAULT_MP_RESP_BASE,
    /// Higher Half Direct Map offset added to physical pointers exposed to the guest.
    hhdm_offset: u64 = DEFAULT_HHDM_OFFSET,
    /// Number of vCPUs to expose (1..255).
    cpu_count: u64 = 1,
    /// Local APIC ID of the bootstrap processor (must be `< cpu_count`).
    bsp_lapic_id: u32 = 0,
    /// Response flags (bit 0 = `MP_FLAG_X2APIC`).
    flags: u32 = 0,
};

pub const MpRespError = error{
    InvalidCpuCount,
    InvalidBspLapicId,
    InvalidCpuIndex,
    UnalignedBase,
    BufferTooSmall,
    AddressOverflow,
};

pub const MpRespLayout = struct {
    response_phys: u64,
    response_virt: u64,
    cpu_count: u64,
    hhdm_offset: u64,
    /// Physical guest addresses of each `LimineMpInfo` struct (`info_addrs[0..cpu_count]`).
    info_addrs: [MAX_CPUS]u64 = @splat(0),

    /// Returns the physical guest address of `LimineMpInfo` for `cpu_idx`.
    pub fn infoPhysAddr(self: *const MpRespLayout, cpu_idx: usize) MpRespError!u64 {
        if (cpu_idx >= self.cpu_count) return error.InvalidCpuIndex;
        return self.info_addrs[cpu_idx];
    }

    /// Returns the HHDM-mapped virtual address of `LimineMpInfo` for `cpu_idx`.
    pub fn infoVirtAddr(self: *const MpRespLayout, cpu_idx: usize) MpRespError!u64 {
        const phys = try self.infoPhysAddr(cpu_idx);
        return std.math.add(u64, self.hhdm_offset, phys) catch error.AddressOverflow;
    }

    /// Reads the guest-written `goto_address` field for `cpu_idx` (acquire load when aligned).
    pub fn readGotoAddress(self: *const MpRespLayout, guest_mem: []const u8, cpu_idx: usize) MpRespError!u64 {
        const phys = try self.infoPhysAddr(cpu_idx);
        return readGuestU64Acquire(guest_mem, phys + @offsetOf(LimineMpInfo, "goto_address"));
    }

    /// Reads the guest-written `extra_argument` field for `cpu_idx` (acquire load when aligned).
    pub fn readExtraArg(self: *const MpRespLayout, guest_mem: []const u8, cpu_idx: usize) MpRespError!u64 {
        const phys = try self.infoPhysAddr(cpu_idx);
        return readGuestU64Acquire(guest_mem, phys + @offsetOf(LimineMpInfo, "extra_argument"));
    }
};

/// Returns the total byte size occupied by `LimineMpResponse`, the pointer array,
/// and `cpu_count` `LimineMpInfo` entries.
pub fn totalSize(cpu_count: u64) MpRespError!usize {
    if (cpu_count == 0 or cpu_count > MAX_CPUS) return error.InvalidCpuCount;
    const count: usize = @intCast(cpu_count);
    return @sizeOf(LimineMpResponse) + count * (@sizeOf(u64) + @sizeOf(LimineMpInfo));
}

fn readGuestU64Acquire(guest_mem: []const u8, phys: u64) MpRespError!u64 {
    const off = std.math.cast(usize, phys) orelse return error.AddressOverflow;
    const end = std.math.add(usize, off, @sizeOf(u64)) catch return error.AddressOverflow;
    if (end > guest_mem.len) return error.BufferTooSmall;

    const bytes = guest_mem[off..][0..8];
    if (builtin.cpu.arch.endian() == .little and (@intFromPtr(bytes.ptr) & 7) == 0) {
        const ptr: *const u64 = @ptrCast(@alignCast(bytes.ptr));
        return @atomicLoad(u64, ptr, .acquire);
    }
    return std.mem.readInt(u64, bytes, .little);
}

/// Writes `LimineMpResponse`, the HHDM-mapped pointer array, and zero-initialized
/// `LimineMpInfo` entries into `guest_mem` at `cfg.base_addr`.
pub fn writeMpResponse(guest_mem: []u8, cfg: MpRespConfig) MpRespError!MpRespLayout {
    if (cfg.cpu_count == 0 or cfg.cpu_count > MAX_CPUS) {
        return error.InvalidCpuCount;
    }
    if (cfg.bsp_lapic_id >= cfg.cpu_count) {
        return error.InvalidBspLapicId;
    }
    if (cfg.base_addr & 7 != 0) {
        return error.UnalignedBase;
    }

    const count: usize = @intCast(cfg.cpu_count);
    const total = try totalSize(cfg.cpu_count);
    const start = std.math.cast(usize, cfg.base_addr) orelse return error.AddressOverflow;
    const end = std.math.add(usize, start, total) catch return error.AddressOverflow;
    if (end > guest_mem.len) return error.BufferTooSmall;

    const response_phys = cfg.base_addr;
    const cpus_array_phys = std.math.add(u64, response_phys, @sizeOf(LimineMpResponse)) catch return error.AddressOverflow;
    const infos_phys = std.math.add(u64, cpus_array_phys, cfg.cpu_count * @sizeOf(u64)) catch return error.AddressOverflow;

    const response_virt = std.math.add(u64, cfg.hhdm_offset, response_phys) catch return error.AddressOverflow;
    const cpus_array_virt = std.math.add(u64, cfg.hhdm_offset, cpus_array_phys) catch return error.AddressOverflow;
    // Validate the highest HHDM-mapped address too so no entry pointer overflows.
    const last_info_phys = infos_phys + (cfg.cpu_count - 1) * @sizeOf(LimineMpInfo);
    _ = std.math.add(u64, cfg.hhdm_offset, last_info_phys) catch return error.AddressOverflow;

    @memset(guest_mem[start..end], 0);

    const resp: LimineMpResponse = .{
        .revision = 0,
        .flags = cfg.flags,
        .bsp_lapic_id = cfg.bsp_lapic_id,
        .cpu_count = cfg.cpu_count,
        .cpus = cpus_array_virt,
    };
    @memcpy(guest_mem[start..][0..@sizeOf(LimineMpResponse)], std.mem.asBytes(&resp));

    var layout: MpRespLayout = .{
        .response_phys = response_phys,
        .response_virt = response_virt,
        .cpu_count = cfg.cpu_count,
        .hhdm_offset = cfg.hhdm_offset,
    };

    const array_start: usize = @intCast(cpus_array_phys);
    const infos_start: usize = @intCast(infos_phys);

    for (0..count) |i| {
        const info_phys = infos_phys + @as(u64, @intCast(i)) * @sizeOf(LimineMpInfo);
        const info_virt = cfg.hhdm_offset + info_phys;
        layout.info_addrs[i] = info_phys;

        std.mem.writeInt(u64, guest_mem[array_start + i * 8 ..][0..8], info_virt, .little);

        const info: LimineMpInfo = .{
            .processor_id = @intCast(i),
            .lapic_id = @intCast(i),
            .reserved = 0,
            .goto_address = 0,
            .extra_argument = 0,
        };
        const info_off = infos_start + i * @sizeOf(LimineMpInfo);
        @memcpy(guest_mem[info_off..][0..@sizeOf(LimineMpInfo)], std.mem.asBytes(&info));
    }

    return layout;
}

test "Limine MP struct sizes and offsets match Smp.java specification" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(LimineMpResponse));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(LimineMpInfo));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LimineMpResponse, "revision"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(LimineMpResponse, "flags"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(LimineMpResponse, "bsp_lapic_id"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(LimineMpResponse, "cpu_count"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(LimineMpResponse, "cpus"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LimineMpInfo, "processor_id"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(LimineMpInfo, "lapic_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(LimineMpInfo, "reserved"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(LimineMpInfo, "goto_address"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(LimineMpInfo, "extra_argument"));
}

test "writeMpResponse builds valid HHDM pointer chain and reads guest-written AP wakeup args" {
    const mem_size = 512 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0xEE);

    const cpu_count: u64 = 4;
    const base_addr: u64 = DEFAULT_MP_RESP_BASE;
    const layout = try writeMpResponse(mem, .{
        .base_addr = base_addr,
        .hhdm_offset = DEFAULT_HHDM_OFFSET,
        .cpu_count = cpu_count,
        .bsp_lapic_id = 0,
        .flags = MP_FLAG_X2APIC,
    });

    try std.testing.expectEqual(base_addr, layout.response_phys);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET + base_addr, layout.response_virt);
    try std.testing.expectEqual(cpu_count, layout.cpu_count);

    // Inspect raw limine_mp_response bytes at exact offsets.
    const resp = mem[@intCast(layout.response_phys)..][0..32];
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, resp[0..8], .little));
    try std.testing.expectEqual(MP_FLAG_X2APIC, std.mem.readInt(u32, resp[8..12], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, resp[12..16], .little));
    try std.testing.expectEqual(cpu_count, std.mem.readInt(u64, resp[16..24], .little));

    const cpus_virt = std.mem.readInt(u64, resp[24..32], .little);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET + base_addr + 32, cpus_virt);
    const cpus_phys: usize = @intCast(cpus_virt - DEFAULT_HHDM_OFFSET);

    // Walk HHDM pointer chain for every CPU.
    for (0..@as(usize, @intCast(cpu_count))) |i| {
        const info_virt = std.mem.readInt(u64, mem[cpus_phys + i * 8 ..][0..8], .little);
        try std.testing.expectEqual(try layout.infoVirtAddr(i), info_virt);
        const info_phys = info_virt - DEFAULT_HHDM_OFFSET;
        try std.testing.expectEqual(try layout.infoPhysAddr(i), info_phys);

        const info = mem[@intCast(info_phys)..][0..32];
        try std.testing.expectEqual(@as(u32, @intCast(i)), std.mem.readInt(u32, info[0..4], .little));
        try std.testing.expectEqual(@as(u32, @intCast(i)), std.mem.readInt(u32, info[4..8], .little));
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, info[8..16], .little));
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, info[16..24], .little));
        try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, info[24..32], .little));

        try std.testing.expectEqual(@as(u64, 0), try layout.readGotoAddress(mem, i));
        try std.testing.expectEqual(@as(u64, 0), try layout.readExtraArg(mem, i));
    }

    // Simulate guest (Duke `Smp.java`) waking AP #2:
    // write `extra_argument` first, then `goto_address`.
    const ap_idx: usize = 2;
    const ap_phys: usize = @intCast(try layout.infoPhysAddr(ap_idx));
    const expected_extra: u64 = 0xFFFF_8000_0040_1234;
    const expected_goto: u64 = 0xFFFF_FFFF_8001_ABCD;
    std.mem.writeInt(u64, mem[ap_phys + 24 ..][0..8], expected_extra, .little);
    std.mem.writeInt(u64, mem[ap_phys + 16 ..][0..8], expected_goto, .little);

    try std.testing.expectEqual(expected_extra, try layout.readExtraArg(mem, ap_idx));
    try std.testing.expectEqual(expected_goto, try layout.readGotoAddress(mem, ap_idx));
    // Other CPUs remain untouched.
    try std.testing.expectEqual(@as(u64, 0), try layout.readGotoAddress(mem, 0));
    try std.testing.expectEqual(@as(u64, 0), try layout.readExtraArg(mem, 1));
    try std.testing.expectEqual(@as(u64, 0), try layout.readGotoAddress(mem, 3));
}

test "writeMpResponse validates cpu_count, bsp_lapic_id, alignment, overflow, and bounds" {
    var mem: [512]u8 = undefined;

    try std.testing.expectError(error.InvalidCpuCount, writeMpResponse(&mem, .{ .base_addr = 0, .cpu_count = 0 }));
    try std.testing.expectError(error.InvalidCpuCount, writeMpResponse(&mem, .{ .base_addr = 0, .cpu_count = 256 }));
    try std.testing.expectError(error.InvalidBspLapicId, writeMpResponse(&mem, .{ .base_addr = 0, .cpu_count = 2, .bsp_lapic_id = 2 }));
    try std.testing.expectError(error.UnalignedBase, writeMpResponse(&mem, .{ .base_addr = 4, .cpu_count = 1 }));
    try std.testing.expectError(error.AddressOverflow, writeMpResponse(&mem, .{
        .base_addr = 0,
        .hhdm_offset = std.math.maxInt(u64) - 16,
        .cpu_count = 2,
    }));

    // 2 CPUs need 32 + 2 * (8 + 32) = 112 bytes.
    try std.testing.expectEqual(@as(usize, 112), try totalSize(2));
    var tiny: [111]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, writeMpResponse(&tiny, .{ .base_addr = 0, .cpu_count = 2 }));

    var exact: [112]u8 = undefined;
    const layout = try writeMpResponse(&exact, .{ .base_addr = 0, .cpu_count = 2, .bsp_lapic_id = 1 });
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, exact[12..16], .little));
    try std.testing.expectError(error.InvalidCpuIndex, layout.infoPhysAddr(2));
    try std.testing.expectError(error.InvalidCpuIndex, layout.readGotoAddress(&exact, 2));
    try std.testing.expectError(error.InvalidCpuIndex, layout.readExtraArg(&exact, 2));
}
