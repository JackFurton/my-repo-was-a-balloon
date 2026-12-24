//! Pure-Zig Limine v6 protocol scanner & response writer.
//! Built specifically to boot Limine-based x86_64 kernels — like Jack Furton's
//! Java kernel **Duke** (`who-would-build-a-kernel-in-java`) — inside `balloon`.

const std = @import("std");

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

    // Build 3-entry memmap: bootloader reclaimable [0, kernel_phys), kernel, usable RAM above.
    const k_end = (cfg.kernel_phys_base + cfg.kernel_size + 0xFFF) & ~@as(u64, 0xFFF);
    const e0 = arena.allocAligned(24);
    arena.writeU64(e0 + 0, 0x1000);
    arena.writeU64(e0 + 8, cfg.kernel_phys_base - 0x1000);
    arena.writeU64(e0 + 16, MEMMAP_BOOTLOADER_RECLAIMABLE);

    const e1 = arena.allocAligned(24);
    arena.writeU64(e1 + 0, cfg.kernel_phys_base);
    arena.writeU64(e1 + 8, @max(k_end - cfg.kernel_phys_base, 0x1000));
    arena.writeU64(e1 + 16, MEMMAP_EXECUTABLE_AND_MODULES);

    const e2 = arena.allocAligned(24);
    const usable_base = @max(k_end, cfg.kernel_phys_base + 0x1000);
    arena.writeU64(e2 + 0, usable_base);
    arena.writeU64(e2 + 8, if (cfg.mem_size > usable_base) cfg.mem_size - usable_base else 0);
    arena.writeU64(e2 + 16, MEMMAP_USABLE);

    const ptr_array = arena.allocAligned(24);
    arena.writeU64(ptr_array + 0, to_virt(cfg.hhdm_offset, e0));
    arena.writeU64(ptr_array + 8, to_virt(cfg.hhdm_offset, e1));
    arena.writeU64(ptr_array + 16, to_virt(cfg.hhdm_offset, e2));

    const memmap_resp = arena.allocAligned(24);
    arena.writeU64(memmap_resp + 0, 0);
    arena.writeU64(memmap_resp + 8, 3);
    arena.writeU64(memmap_resp + 16, to_virt(cfg.hhdm_offset, ptr_array));

    const rsdp_resp = arena.allocAligned(16);
    arena.writeU64(rsdp_resp + 0, 0);
    arena.writeU64(rsdp_resp + 8, cfg.rsdp_addr);

    const mp_resp = arena.allocAligned(32);
    arena.writeU64(mp_resp + 0, 0); // revision
    arena.writeU64(mp_resp + 8, 0); // flags
    arena.writeU64(mp_resp + 16, 0); // bsp_lapic_id
    arena.writeU64(mp_resp + 24, cfg.cpu_count);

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
            writeU64At(guest_mem, off + 40, to_virt(cfg.hhdm_offset, mp_resp));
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

    @memcpy(mem[base..][0..24], std.mem.sliceAsBytes(&base_rev));
    @memcpy(mem[base + 32 ..][0..48], std.mem.sliceAsBytes(&hhdm));
    @memcpy(mem[base + 80 ..][0..48], std.mem.sliceAsBytes(&memmap));
    @memcpy(mem[base + 128 ..][0..48], std.mem.sliceAsBytes(&exec_addr));

    const rep = patchRequests(mem, base, base + 256, .{
        .mem_size = mem_size,
        .kernel_phys_base = base,
        .kernel_size = 0x10000,
    });

    try std.testing.expect(rep.found_base_revision);
    try std.testing.expect(rep.found_hhdm);
    try std.testing.expect(rep.found_memmap);
    try std.testing.expect(rep.found_exec_addr);

    // BASE_REVISION[2] must be zeroed to signal support.
    try std.testing.expectEqual(@as(u64, 0), readU64(mem, base + 16));
    // HHDM response pointer must live under DEFAULT_HHDM_OFFSET.
    const hhdm_resp_virt = readU64(mem, base + 32 + 40);
    try std.testing.expect(hhdm_resp_virt >= DEFAULT_HHDM_OFFSET);
    const hhdm_resp_phys: usize = @intCast(hhdm_resp_virt - DEFAULT_HHDM_OFFSET);
    try std.testing.expectEqual(DEFAULT_HHDM_OFFSET, readU64(mem, hhdm_resp_phys + 8));
}
