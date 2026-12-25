//! Pure-Zig Limine v6 protocol scanner & response writer.
//! Built specifically to boot Limine-based x86_64 kernels — like Jack Furton's
//! Java kernel **Duke** (`who-would-build-a-kernel-in-java`) — inside `balloon`.

const std = @import("std");
const limine_mp = @import("limine_mp.zig");

// Common Limine request magic words (Limine Protocol Specification).
pub const MAGIC_0: u64 = 0xc7b1dd30df4c8b88;
pub const MAGIC_1: u64 = 0x0a82e883a194f07b;

pub const BASE_REV_MAGIC_0: u64 = 0xf9562b2d5c95a6c8;
pub const BASE_REV_MAGIC_1: u64 = 0x6a7b384944536bdc;
pub const SUPPORTED_BASE_REVISION: u64 = 6;

// Request IDs used by Duke (`kernel/src/duke/boot/Limine.java`).
pub const ID_HHDM: [2]u64 = .{ 0x48dcf1cb8ad2b852, 0x63984e959a98244b };
pub const ID_MEMMAP: [2]u64 = .{ 0x67cf3d9d378a806f, 0xe304acdfc50c3c62 };
pub const ID_EXEC_ADDR: [2]u64 = .{ 0x71ba76863cc55f63, 0xb2644a48c516a487 };
pub const ID_FRAMEBUFFER: [2]u64 = .{ 0x9d5827dcd881dd75, 0xa3148604f6fab11b };
pub const ID_RSDP: [2]u64 = .{ 0xc5e77b6b397e7b43, 0x27637845accdcf3c };
pub const ID_MP: [2]u64 = .{ 0x95a67b819a1b857e, 0xa0b61b723b6a73e0 };

pub const MEMMAP_USABLE: u64 = 0;
pub const MEMMAP_RESERVED: u64 = 1;
pub const MEMMAP_ACPI_RECLAIMABLE: u64 = 2;
pub const MEMMAP_BOOTLOADER_RECLAIMABLE: u64 = 5;
pub const MEMMAP_EXECUTABLE_AND_MODULES: u64 = 6;

pub const DEFAULT_HHDM_OFFSET: u64 = 0xFFFF_8000_0000_0000;
pub const DEFAULT_KERNEL_PHYS_BASE: u64 = 0x0020_0000;
pub const DEFAULT_KERNEL_VIRT_BASE: u64 = 0xFFFF_FFFF_8000_0000;

/// Bootloader-reclaimable area inside guest RAM where Limine response structs live.
pub const RESPONSE_AREA_ADDR: u64 = 0x0003_0000;

pub const ScanReport = struct {
    found_base_revision: bool = false,
    found_hhdm: bool = false,
    found_memmap: bool = false,
    found_exec_addr: bool = false,
    found_framebuffer: bool = false,
    found_rsdp: bool = false,
    found_mp: bool = false,
};

pub const LimineConfig = struct {
    mem_size: u64,
    hhdm_offset: u64 = DEFAULT_HHDM_OFFSET,
    kernel_phys_base: u64 = DEFAULT_KERNEL_PHYS_BASE,
    kernel_virt_base: u64 = DEFAULT_KERNEL_VIRT_BASE,
    kernel_size: u64 = 0,
    rsdp_addr: u64 = 0,
    acpi_base: u64 = 0,
    acpi_size: u64 = 0,
    cpu_count: u64 = 1,
};

const ArenaWriter = struct {
    mem: []u8,
    cursor: u64,

    fn allocAligned(self: *ArenaWriter, size: u64) u64 {
        const aligned = (self.cursor + 7) & ~@as(u64, 7);
        self.cursor = aligned + size;
        const start: usize = @intCast(aligned);
        @memset(self.mem[start .. start + @as(usize, @intCast(size))], 0);
        return aligned;
    }

    fn writeU64(self: *ArenaWriter, addr: u64, val: u64) void {
        const off: usize = @intCast(addr);
        std.mem.writeInt(u64, self.mem[off..][0..8], val, .little);
    }
};

fn readU64(mem: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, mem[off..][0..8], .little);
}

fn writeU64At(mem: []u8, off: usize, val: u64) void {
    std.mem.writeInt(u64, mem[off..][0..8], val, .little);
}

/// Scans `guest_mem[scan_start..scan_end]` for Limine v6 request arrays,
/// writes valid response structures into `RESPONSE_AREA_ADDR`, and patches
/// each request's response slot (offset +40 = index 5) with the HHDM-mapped pointer.
pub fn patchRequests(
    guest_mem: []u8,
    scan_start: usize,
    scan_end: usize,
    cfg: LimineConfig,
) ScanReport {
    var report: ScanReport = .{};
    var arena: ArenaWriter = .{
        .mem = guest_mem,
        .cursor = RESPONSE_AREA_ADDR,
    };

    const to_virt = struct {
        fn call(hhdm: u64, phys: u64) u64 {
            return hhdm + phys;
        }
    }.call;

    // Pre-build shared responses once.
    const hhdm_resp = arena.allocAligned(16);
    arena.writeU64(hhdm_resp + 0, 0); // revision
    arena.writeU64(hhdm_resp + 8, cfg.hhdm_offset);

    const exec_resp = arena.allocAligned(24);
    arena.writeU64(exec_resp + 0, 0);
    arena.writeU64(exec_resp + 8, cfg.kernel_phys_base);
    arena.writeU64(exec_resp + 16, cfg.kernel_virt_base);

    // Build memmap: bootloader reclaimable [0x1000, kernel_phys), kernel, usable RAM above.
    // When `acpi_size > 0`, insert a page-aligned `MEMMAP_ACPI_RECLAIMABLE` (type 2) entry
    // and split any overlapping region so nothing overlaps the ACPI tables.
    const Entry = struct { base: u64, len: u64, kind: u64 };
    var entries: [8]Entry = undefined;
    var entry_count: usize = 0;

    const k_end = (cfg.kernel_phys_base + cfg.kernel_size + 0xFFF) & ~@as(u64, 0xFFF);
    const usable_base = @max(k_end, cfg.kernel_phys_base + 0x1000);
    const has_acpi = cfg.acpi_size > 0;
    const acpi_start = cfg.acpi_base & ~@as(u64, 0xFFF);
    const acpi_end = if (has_acpi)
        (cfg.acpi_base + cfg.acpi_size + 0xFFF) & ~@as(u64, 0xFFF)
    else
        0;
    var acpi_emitted = false;

    const appendRange = struct {
        fn call(
            list: *[8]Entry,
            count: *usize,
            emitted: *bool,
            range_start: u64,
            range_end: u64,
            kind: u64,
            a_valid: bool,
            a_start: u64,
            a_end: u64,
        ) void {
            if (range_end <= range_start) return;
            if (a_valid and a_start < range_end and a_end > range_start) {
                if (a_start > range_start) {
                    list[count.*] = .{ .base = range_start, .len = a_start - range_start, .kind = kind };
                    count.* += 1;
                }
                if (!emitted.*) {
                    list[count.*] = .{ .base = a_start, .len = a_end - a_start, .kind = MEMMAP_ACPI_RECLAIMABLE };
                    count.* += 1;
                    emitted.* = true;
                }
                if (a_end < range_end) {
                    list[count.*] = .{ .base = a_end, .len = range_end - a_end, .kind = kind };
                    count.* += 1;
                }
            } else {
                list[count.*] = .{ .base = range_start, .len = range_end - range_start, .kind = kind };
                count.* += 1;
            }
        }
    }.call;

    appendRange(
        &entries,
        &entry_count,
        &acpi_emitted,
        0x1000,
        cfg.kernel_phys_base,
        MEMMAP_BOOTLOADER_RECLAIMABLE,
        has_acpi,
        acpi_start,
        acpi_end,
    );

    entries[entry_count] = .{
        .base = cfg.kernel_phys_base,
        .len = @max(k_end - cfg.kernel_phys_base, 0x1000),
        .kind = MEMMAP_EXECUTABLE_AND_MODULES,
    };
    entry_count += 1;

    if (cfg.mem_size > usable_base) {
        appendRange(
            &entries,
            &entry_count,
            &acpi_emitted,
            usable_base,
            cfg.mem_size,
            MEMMAP_USABLE,
            has_acpi,
            acpi_start,
            acpi_end,
        );
    }

    if (has_acpi and !acpi_emitted and acpi_end > acpi_start) {
        entries[entry_count] = .{
            .base = acpi_start,
            .len = acpi_end - acpi_start,
            .kind = MEMMAP_ACPI_RECLAIMABLE,
        };
        entry_count += 1;
    }

    const ptr_array = arena.allocAligned(@intCast(entry_count * 8));
    for (entries[0..entry_count], 0..) |item, idx| {
        const e = arena.allocAligned(24);
        arena.writeU64(e + 0, item.base);
        arena.writeU64(e + 8, item.len);
        arena.writeU64(e + 16, item.kind);
        arena.writeU64(ptr_array + idx * 8, to_virt(cfg.hhdm_offset, e));
    }

    const memmap_resp = arena.allocAligned(24);
    arena.writeU64(memmap_resp + 0, 0);
    arena.writeU64(memmap_resp + 8, @intCast(entry_count));
    arena.writeU64(memmap_resp + 16, to_virt(cfg.hhdm_offset, ptr_array));

    const rsdp_resp = arena.allocAligned(16);
    arena.writeU64(rsdp_resp + 0, 0);
    arena.writeU64(rsdp_resp + 8, if (cfg.rsdp_addr != 0) to_virt(cfg.hhdm_offset, cfg.rsdp_addr) else 0);

    // Per Limine v6 spec / Duke `Smp.java`, `limine_mp_response` is emitted via
    // `limine_mp.writeMpResponse()` at `DEFAULT_MP_RESP_BASE` (clear of `RESPONSE_AREA_ADDR`)
    // when `cfg.cpu_count > 1`. Keep `MP[RESPONSE] = 0` for `cpu_count <= 1` so single-CPU
    // Duke bring-up skips AP startup cleanly.
    var mp_resp_virt: ?u64 = null;

    // Scan aligned 8-byte slots in the loaded kernel image.
    const start = (scan_start + 7) & ~@as(usize, 7);
    const end = @min(scan_end, guest_mem.len);
    var off = start;
    while (off + 24 <= end) : (off += 8) {
        const w0 = readU64(guest_mem, off);
        const w1 = readU64(guest_mem, off + 8);

        if (w0 == BASE_REV_MAGIC_0 and w1 == BASE_REV_MAGIC_1) {
            const requested = readU64(guest_mem, off + 16);
            writeU64At(guest_mem, off + 8, @min(requested, SUPPORTED_BASE_REVISION));
            writeU64At(guest_mem, off + 16, 0); // 0 = revision supported
            report.found_base_revision = true;
            continue;
        }

        if (w0 != MAGIC_0 or w1 != MAGIC_1 or off + 48 > end) continue;
        const id0 = readU64(guest_mem, off + 16);
        const id1 = readU64(guest_mem, off + 24);

        if (id0 == ID_HHDM[0] and id1 == ID_HHDM[1]) {
            writeU64At(guest_mem, off + 40, to_virt(cfg.hhdm_offset, hhdm_resp));
            report.found_hhdm = true;
        } else if (id0 == ID_MEMMAP[0] and id1 == ID_MEMMAP[1]) {
            writeU64At(guest_mem, off + 40, to_virt(cfg.hhdm_offset, memmap_resp));
            report.found_memmap = true;
        } else if (id0 == ID_EXEC_ADDR[0] and id1 == ID_EXEC_ADDR[1]) {
            writeU64At(guest_mem, off + 40, to_virt(cfg.hhdm_offset, exec_resp));
            report.found_exec_addr = true;
        } else if (id0 == ID_FRAMEBUFFER[0] and id1 == ID_FRAMEBUFFER[1]) {
            writeU64At(guest_mem, off + 40, 0); // headless serial mode
            report.found_framebuffer = true;
        } else if (id0 == ID_RSDP[0] and id1 == ID_RSDP[1]) {
            writeU64At(guest_mem, off + 40, if (cfg.rsdp_addr != 0) to_virt(cfg.hhdm_offset, rsdp_resp) else 0);
            report.found_rsdp = true;
        } else if (id0 == ID_MP[0] and id1 == ID_MP[1]) {
            const resp_ptr = mp_resp_virt orelse blk: {
                const ptr: u64 = if (cfg.cpu_count > 1) ptr_blk: {
                    std.debug.assert(arena.cursor <= limine_mp.DEFAULT_MP_RESP_BASE);
                    const layout = limine_mp.writeMpResponse(guest_mem, .{
                        .base_addr = limine_mp.DEFAULT_MP_RESP_BASE,
                        .hhdm_offset = cfg.hhdm_offset,
                        .cpu_count = cfg.cpu_count,
                    }) catch break :ptr_blk 0;
                    break :ptr_blk layout.response_virt;
                } else 0;
                mp_resp_virt = ptr;
                break :blk ptr;
            };
            writeU64At(guest_mem, off + 40, resp_ptr);
            report.found_mp = true;
        }
    }

    return report;
}

test "patchRequests recognizes Duke Limine v6 requests and writes valid responses" {
    const mem_size = 4 * 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    // Place Duke's exact request arrays at 0x200000.
    const base: usize = 0x200000;
    const base_rev = [_]u64{ BASE_REV_MAGIC_0, BASE_REV_MAGIC_1, 6 };
    const hhdm = [_]u64{ MAGIC_0, MAGIC_1, ID_HHDM[0], ID_HHDM[1], 0, 0 };
    const memmap = [_]u64{ MAGIC_0, MAGIC_1, ID_MEMMAP[0], ID_MEMMAP[1], 0, 0 };
    const exec_addr = [_]u64{ MAGIC_0, MAGIC_1, ID_EXEC_ADDR[0], ID_EXEC_ADDR[1], 0, 0 };
    const rsdp = [_]u64{ MAGIC_0, MAGIC_1, ID_RSDP[0], ID_RSDP[1], 0, 0 };
    const mp = [_]u64{ MAGIC_0, MAGIC_1, ID_MP[0], ID_MP[1], 0, 0xDEAD_BEEF };

    @memcpy(mem[base..][0..24], std.mem.sliceAsBytes(&base_rev));
    @memcpy(mem[base + 32 ..][0..48], std.mem.sliceAsBytes(&hhdm));
    @memcpy(mem[base + 80 ..][0..48], std.mem.sliceAsBytes(&memmap));
    @memcpy(mem[base + 128 ..][0..48], std.mem.sliceAsBytes(&exec_addr));
    @memcpy(mem[base + 176 ..][0..48], std.mem.sliceAsBytes(&rsdp));
    @memcpy(mem[base + 224 ..][0..48], std.mem.sliceAsBytes(&mp));

    const acpi_base: u64 = 0x000E_0000;
    const acpi_size: u64 = 0x0180; // unaligned size; must round up to 0x1000
    const rep = patchRequests(mem, base, base + 320, .{
        .mem_size = mem_size,
        .kernel_phys_base = base,
        .kernel_size = 0x10000,
        .rsdp_addr = acpi_base,
        .acpi_base = acpi_base,
        .acpi_size = acpi_size,
        .cpu_count = 1,
    });

    try std.testing.expect(rep.found_base_revision);
    try std.testing.expect(rep.found_hhdm);
    try std.testing.expect(rep.found_memmap);
    try std.testing.expect(rep.found_exec_addr);
    try std.testing.expect(rep.found_rsdp);
    try std.testing.expect(rep.found_mp);

    // BASE_REVISION[2] must be zeroed to signal support.
    try std.testing.expectEqual(@as(u64, 0), readU64(mem, base + 16));
    // HHDM response pointer must live under DEFAULT_HHDM_OFFSET.
    const hhdm_resp_virt = readU64(mem, base + 32 + 40);
    try std.testing.expect(hhdm_resp_virt >= DEFAULT_HHDM_OFFSET);
    const hhdm_resp_phys: usize = @intCast(hhdm_resp_virt - DEFAULT_HHDM_OFFSET);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET, readU64(mem, hhdm_resp_phys + 8));

    // RSDP address inside response must be HHDM-mapped.
    const rsdp_resp_virt = readU64(mem, base + 176 + 40);
    try std.testing.expect(rsdp_resp_virt >= DEFAULT_HHDM_OFFSET);
    const rsdp_resp_phys: usize = @intCast(rsdp_resp_virt - DEFAULT_HHDM_OFFSET);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET + acpi_base, readU64(mem, rsdp_resp_phys + 8));

    // MP[RESPONSE] must be 0 for single-CPU bring-up.
    try std.testing.expectEqual(@as(u64, 0), readU64(mem, base + 224 + 40));

    // Memmap must contain a page-aligned ACPI_RECLAIMABLE entry with no overlap.
    const memmap_resp_virt = readU64(mem, base + 80 + 40);
    const memmap_resp_phys: usize = @intCast(memmap_resp_virt - DEFAULT_HHDM_OFFSET);
    const entry_count = readU64(mem, memmap_resp_phys + 8);
    try std.testing.expectEqual(@as(u64, 5), entry_count);
    const ptr_array_phys: usize = @intCast(readU64(mem, memmap_resp_phys + 16) - DEFAULT_HHDM_OFFSET);

    var found_acpi = false;
    var prev_end: u64 = 0;
    var i: usize = 0;
    while (i < entry_count) : (i += 1) {
        const e_phys: usize = @intCast(readU64(mem, ptr_array_phys + i * 8) - DEFAULT_HHDM_OFFSET);
        const e_base = readU64(mem, e_phys + 0);
        const e_len = readU64(mem, e_phys + 8);
        const e_kind = readU64(mem, e_phys + 16);
        try std.testing.expect(e_base >= prev_end);
        if (e_kind == MEMMAP_ACPI_RECLAIMABLE) {
            try std.testing.expectEqual(acpi_base, e_base);
            try std.testing.expectEqual(@as(u64, 0x1000), e_len);
            found_acpi = true;
        }
        prev_end = e_base + e_len;
    }
    try std.testing.expect(found_acpi);
}

test "patchRequests without ACPI keeps 3-entry memmap and zeroes RSDP response" {
    const mem_size = 4 * 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    const base: usize = 0x200000;
    const memmap = [_]u64{ MAGIC_0, MAGIC_1, ID_MEMMAP[0], ID_MEMMAP[1], 0, 0 };
    const rsdp = [_]u64{ MAGIC_0, MAGIC_1, ID_RSDP[0], ID_RSDP[1], 0, 123 };
    @memcpy(mem[base..][0..48], std.mem.sliceAsBytes(&memmap));
    @memcpy(mem[base + 48 ..][0..48], std.mem.sliceAsBytes(&rsdp));

    const rep = patchRequests(mem, base, base + 128, .{
        .mem_size = mem_size,
        .kernel_phys_base = base,
        .kernel_size = 0x10000,
    });
    try std.testing.expect(rep.found_memmap);
    try std.testing.expect(rep.found_rsdp);

    const memmap_resp_phys: usize = @intCast(readU64(mem, base + 40) - DEFAULT_HHDM_OFFSET);
    try std.testing.expectEqual(@as(u64, 3), readU64(mem, memmap_resp_phys + 8));
    try std.testing.expectEqual(@as(u64, 0), readU64(mem, base + 48 + 40));
}

test "patchRequests emits limine_mp_response when cpu_count > 1" {
    const mem_size = 4 * 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);

    const base: usize = 0x200000;
    const mp = [_]u64{ MAGIC_0, MAGIC_1, ID_MP[0], ID_MP[1], 0, 0 };
    @memcpy(mem[base..][0..48], std.mem.sliceAsBytes(&mp));

    const rep = patchRequests(mem, base, base + 64, .{
        .mem_size = mem_size,
        .kernel_phys_base = base,
        .kernel_size = 0x10000,
        .cpu_count = 4,
    });
    try std.testing.expect(rep.found_mp);

    const mp_resp_virt = readU64(mem, base + 40);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET + limine_mp.DEFAULT_MP_RESP_BASE, mp_resp_virt);

    const mp_resp_phys: usize = @intCast(mp_resp_virt - DEFAULT_HHDM_OFFSET);
    try std.testing.expectEqual(@as(u64, 4), readU64(mem, mp_resp_phys + 16));
}
