//! x86_64 guest layout, packed control/paging structs, and M0 boot payloads.

const std = @import("std");
const kvm = @import("kvm.zig");

// Guest physical memory layout (shared starting layout for M0 & M1).
pub const BOOT_GDT_ADDR: u64 = 0x0000_0500;
pub const PML4_ADDR: u64 = 0x0000_9000;
pub const PDPT_ADDR: u64 = 0x0000_A000;
pub const PD_ADDR: u64 = 0x0000_B000;
pub const HIGH_PDPT_ADDR: u64 = 0x0000_C000;
pub const HIGH_PD_ADDR: u64 = 0x0000_D000;
pub const GUEST_CODE_ADDR: u64 = 0x0001_0000;
pub const GUEST_STACK_TOP: u64 = 0x0009_0000;

pub const PageTableEntry = packed struct(u64) {
    present: bool = false,
    writable: bool = false,
    user: bool = false,
    write_through: bool = false,
    cache_disable: bool = false,
    accessed: bool = false,
    dirty: bool = false,
    huge_page: bool = false,
    global: bool = false,
    avail_low: u3 = 0,
    phys_addr_shifted: u40 = 0,
    avail_high: u11 = 0,
    no_execute: bool = false,

    pub fn fromAddr(phys_addr: u64) PageTableEntry {
        std.debug.assert(phys_addr & 0xFFF == 0);
        return .{
            .present = true,
            .writable = true,
            .phys_addr_shifted = @intCast(phys_addr >> 12),
        };
    }

    pub fn toU64(self: PageTableEntry) u64 {
        return @bitCast(self);
    }
};

pub const Cr0 = packed struct(u64) {
    pe: bool = false, // Protection Enable
    mp: bool = false,
    em: bool = false,
    ts: bool = false,
    et: bool = false,
    ne: bool = false,
    _6: u10 = 0,
    wp: bool = false,
    _17: u1 = 0,
    am: bool = false,
    _19: u10 = 0,
    nw: bool = false,
    cd: bool = false,
    pg: bool = false, // Paging
    _32: u32 = 0,

    pub fn toU64(self: Cr0) u64 {
        return @bitCast(self);
    }
};

pub const Cr4 = packed struct(u64) {
    vme: bool = false,
    pvi: bool = false,
    tsd: bool = false,
    de: bool = false,
    pse: bool = false,
    pae: bool = false, // Physical Address Extension
    mce: bool = false,
    pge: bool = false,
    _8: u56 = 0,

    pub fn toU64(self: Cr4) u64 {
        return @bitCast(self);
    }
};

pub const Efer = packed struct(u64) {
    sce: bool = false,
    _1: u7 = 0,
    lme: bool = false, // Long Mode Enable
    _9: u1 = 0,
    lma: bool = false, // Long Mode Active
    nxe: bool = false,
    _12: u52 = 0,

    pub fn toU64(self: Efer) u64 {
        return @bitCast(self);
    }
};

pub const GdtEntry = packed struct(u64) {
    limit_low: u16 = 0,
    base_low: u24 = 0,
    type: u4 = 0,
    s: bool = false, // 1 = code/data segment
    dpl: u2 = 0,
    present: bool = false,
    limit_high: u4 = 0,
    avl: bool = false,
    long_mode: bool = false,
    db: bool = false,
    granularity: bool = false,
    base_high: u8 = 0,

    pub const null_entry: GdtEntry = .{};

    pub const code64: GdtEntry = .{
        .limit_low = 0xFFFF,
        .limit_high = 0xF,
        .type = 0xB, // exec/read/accessed
        .s = true,
        .present = true,
        .long_mode = true,
        .granularity = true,
    };

    pub const data64: GdtEntry = .{
        .limit_low = 0xFFFF,
        .limit_high = 0xF,
        .type = 0x3, // read/write/accessed
        .s = true,
        .present = true,
        .db = true,
        .granularity = true,
    };
};

fn writeU64(mem: []u8, guest_addr: u64, value: u64) void {
    const off: usize = @intCast(guest_addr);
    std.mem.writeInt(u64, mem[off..][0..8], value, .little);
}

/// Configures identity-mapped 2 MiB pages covering the first 1 GiB, writes a
/// minimal 64-bit GDT, and prepares `sregs` to enter 64-bit long mode directly.
pub fn setupLongMode(mem: []u8, sregs: *kvm.Sregs) void {
    // 1. Minimal 3-entry GDT: null (0x00), code64 (0x08), data64 (0x10).
    writeU64(mem, BOOT_GDT_ADDR + 0, @bitCast(GdtEntry.null_entry));
    writeU64(mem, BOOT_GDT_ADDR + 8, @bitCast(GdtEntry.code64));
    writeU64(mem, BOOT_GDT_ADDR + 16, @bitCast(GdtEntry.data64));

    // 2. Identity-map [0, 1 GiB) with 512 x 2 MiB huge pages.
    writeU64(mem, PML4_ADDR, PageTableEntry.fromAddr(PDPT_ADDR).toU64());
    writeU64(mem, PDPT_ADDR, PageTableEntry.fromAddr(PD_ADDR).toU64());

    var i: u64 = 0;
    while (i < 512) : (i += 1) {
        var entry = PageTableEntry.fromAddr(i * (2 * 1024 * 1024));
        entry.huge_page = true;
        writeU64(mem, PD_ADDR + i * 8, entry.toU64());
    }

    // 3. Configure control registers and GDT pointer.
    sregs.gdt = .{
        .base = BOOT_GDT_ADDR,
        .limit = 3 * @sizeOf(u64) - 1,
    };
    sregs.cr3 = PML4_ADDR;
    sregs.cr4 = (Cr4{ .pae = true }).toU64();
    sregs.cr0 = (Cr0{ .pe = true, .pg = true, .ne = true, .et = true }).toU64();
    sregs.efer = (Efer{ .lme = true, .lma = true }).toU64();

    // 4. Configure 64-bit code and data segment caches.
    const code_seg: kvm.Segment = .{
        .base = 0,
        .limit = 0xFFFF_FFFF,
        .selector = 0x08,
        .type = 11,
        .present = 1,
        .dpl = 0,
        .db = 0,
        .s = 1,
        .l = 1,
        .g = 1,
    };
    const data_seg: kvm.Segment = .{
        .base = 0,
        .limit = 0xFFFF_FFFF,
        .selector = 0x10,
        .type = 3,
        .present = 1,
        .dpl = 0,
        .db = 1,
        .s = 1,
        .l = 0,
        .g = 1,
    };

    sregs.cs = code_seg;
    sregs.ds = data_seg;
    sregs.es = data_seg;
    sregs.fs = data_seg;
    sregs.gs = data_seg;
    sregs.ss = data_seg;
}

/// Extends long-mode paging with Limine's higher-half direct map (HHDM at
/// `0xFFFF_8000_0000_0000`) and higher-half kernel text mapping
/// (`0xFFFF_FFFF_8000_0000` -> `kernel_phys_base`).
pub fn setupLimineLongMode(mem: []u8, sregs: *kvm.Sregs, kernel_phys_base: u64) void {
    setupLongMode(mem, sregs);

    // Match Limine's baseline control registers:
    // - CR0.WP enforces write protection for supervisor writes to read-only pages.
    // - EFER.NXE enables PTE bit 63 (no-execute) so kernels checking CPUID
    //   0x80000001 EDX bit 20 do not fault with #PF RSVD on CR3 switch.
    sregs.cr0 = (Cr0{ .pe = true, .pg = true, .ne = true, .et = true, .wp = true }).toU64();
    sregs.efer = (Efer{ .lme = true, .lma = true, .nxe = true }).toU64();

    // PML4[256] -> PDPT_ADDR maps HHDM (0xFFFF_8000_0000_0000 -> phys 0x0, 1 GiB).
    writeU64(mem, PML4_ADDR + 256 * 8, PageTableEntry.fromAddr(PDPT_ADDR).toU64());

    // PML4[511] -> HIGH_PDPT_ADDR, PDPT[510] -> HIGH_PD_ADDR maps
    // 0xFFFF_FFFF_8000_0000 -> kernel_phys_base (first 1 GiB via 2 MiB pages).
    writeU64(mem, PML4_ADDR + 511 * 8, PageTableEntry.fromAddr(HIGH_PDPT_ADDR).toU64());
    writeU64(mem, HIGH_PDPT_ADDR + 510 * 8, PageTableEntry.fromAddr(HIGH_PD_ADDR).toU64());

    var i: u64 = 0;
    while (i < 512) : (i += 1) {
        var entry = PageTableEntry.fromAddr(kernel_phys_base + i * (2 * 1024 * 1024));
        entry.huge_page = true;
        writeU64(mem, HIGH_PD_ADDR + i * 8, entry.toU64());
    }
}

/// Configures `sregs` for classic 16-bit real mode starting at physical 0x0000.
pub fn setupRealMode(sregs: *kvm.Sregs) void {
    sregs.cs.base = 0;
    sregs.cs.selector = 0;
}

/// Hand-encoded 64-bit x86_64 guest payload:
///   mov dx, 0x3f8
///   lea rsi, [rip + msg]
/// loop:
///   lodsb
///   test al, al
///   jz done
///   out dx, al
///   jmp loop
/// done:
///   mov rax, 0xBA11_0000_0000_0001   ; signature left in RAX on halt
///   hlt
/// msg:
///   "balloon! hello from ring 0 in 64-bit long mode!\n\0"
pub const hello_long_mode = [_]u8{
    0x66, 0xBA, 0xF8, 0x03, // mov dx, 0x3f8
    0x48, 0x8D, 0x35, 0x13, 0x00, 0x00, 0x00, // lea rsi, [rip + 0x13] -> offset 0x1e (30)
    0xAC, // lodsb
    0x84, 0xC0, // test al, al
    0x74, 0x03, // jz done (+3 -> offset 0x13 = 19)
    0xEE, // out dx, al
    0xEB, 0xF8, // jmp loop (-8 -> offset 0x0b = 11)
    0x48, 0xB8, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x11, 0xBA, // mov rax, 0xBA11000000000001
    0xF4, // hlt
} ++ "balloon! hello from ring 0 in 64-bit long mode!\n\x00".*;

/// Hand-encoded 16-bit real-mode guest payload (writes "balloon! (16-bit)\n" + hlt).
/// Loaded at physical address 0x1000 (cs=0, rip=0x1000).
pub const hello_real_mode = [_]u8{
    0xBA, 0xF8, 0x03, // mov dx, 0x3f8
    0xBE, 0x11, 0x10, // mov si, 0x1011
    0xAC, // lodsb
    0x84, 0xC0, // test al, al
    0x74, 0x03, // jz done
    0xEE, // out dx, al
    0xEB, 0xF8, // jmp loop
    0xB0, 0x2A, // mov al, 42
    0xF4, // hlt
} ++ "balloon! hello from 16-bit real mode!\n\x00".*;

test "long mode guest jump and RIP-relative offsets are exact" {
    // Verify `lea rsi, [rip + 0x13]` lands on 'b' in the message string.
    const lea_end = 11;
    const target = lea_end + 0x13;
    try std.testing.expectEqual(@as(u8, 'b'), hello_long_mode[target]);
    try std.testing.expectEqual(@as(u8, 0xF4), hello_long_mode[target - 1]);

    // Verify `real mode` msg address matches load base 0x1000 + code len.
    try std.testing.expectEqual(@as(u8, 'b'), hello_real_mode[0x11]);
    try std.testing.expectEqual(@as(u8, 0xF4), hello_real_mode[0x10]);
}

test "x86_64 paging and control structs match bit widths" {
    const pte = PageTableEntry.fromAddr(0xA000);
    try std.testing.expectEqual(@as(u64, 0xA003), pte.toU64());

    var huge = PageTableEntry.fromAddr(0x20_0000);
    huge.huge_page = true;
    try std.testing.expectEqual(@as(u64, 0x20_0083), huge.toU64());

    const cr0: Cr0 = .{ .pe = true, .pg = true, .ne = true, .et = true };
    try std.testing.expectEqual(@as(u64, 0x8000_0031), cr0.toU64());

    const cr4: Cr4 = .{ .pae = true };
    try std.testing.expectEqual(@as(u64, 0x20), cr4.toU64());

    const efer: Efer = .{ .lme = true, .lma = true };
    try std.testing.expectEqual(@as(u64, 0x500), efer.toU64());
}

test "setupLimineLongMode enables EFER.NXE, CR0.WP, HHDM, and higher-half mappings" {
    const allocator = std.testing.allocator;
    const mem = try allocator.alloc(u8, 0x10000);
    defer allocator.free(mem);
    @memset(mem, 0);

    var sregs = std.mem.zeroes(kvm.Sregs);
    const kernel_phys_base: u64 = 0x20_0000;
    setupLimineLongMode(mem, &sregs, kernel_phys_base);

    // Control registers: EFER.LME | EFER.LMA | EFER.NXE (0xD00) and CR0.WP (0x8001_0031).
    try std.testing.expectEqual(@as(u64, 0xD00), sregs.efer);
    try std.testing.expect((sregs.efer & (1 << 8)) != 0); // LME
    try std.testing.expect((sregs.efer & (1 << 10)) != 0); // LMA
    try std.testing.expect((sregs.efer & (1 << 11)) != 0); // NXE
    try std.testing.expectEqual(@as(u64, 0x8001_0031), sregs.cr0);
    try std.testing.expect((sregs.cr0 & (1 << 16)) != 0); // WP

    // HHDM: PML4[256] -> PDPT_ADDR.
    const pml4_256 = std.mem.readInt(u64, mem[PML4_ADDR + 256 * 8 ..][0..8], .little);
    try std.testing.expectEqual(PageTableEntry.fromAddr(PDPT_ADDR).toU64(), pml4_256);

    // Higher-half kernel: PML4[511] -> HIGH_PDPT_ADDR -> PDPT[510] -> HIGH_PD_ADDR -> kernel_phys_base.
    const pml4_511 = std.mem.readInt(u64, mem[PML4_ADDR + 511 * 8 ..][0..8], .little);
    try std.testing.expectEqual(PageTableEntry.fromAddr(HIGH_PDPT_ADDR).toU64(), pml4_511);

    const high_pdpt_510 = std.mem.readInt(u64, mem[HIGH_PDPT_ADDR + 510 * 8 ..][0..8], .little);
    try std.testing.expectEqual(PageTableEntry.fromAddr(HIGH_PD_ADDR).toU64(), high_pdpt_510);

    var expected_first = PageTableEntry.fromAddr(kernel_phys_base);
    expected_first.huge_page = true;
    const high_pd_0 = std.mem.readInt(u64, mem[HIGH_PD_ADDR..][0..8], .little);
    try std.testing.expectEqual(expected_first.toU64(), high_pd_0);

    var expected_last = PageTableEntry.fromAddr(kernel_phys_base + 511 * (2 * 1024 * 1024));
    expected_last.huge_page = true;
    const high_pd_511 = std.mem.readInt(u64, mem[HIGH_PD_ADDR + 511 * 8 ..][0..8], .little);
    try std.testing.expectEqual(expected_last.toU64(), high_pd_511);
}
