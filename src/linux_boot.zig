//! Minimal x86_64 Linux boot protocol (`boot_params` / zero page + E820).
//! Offsets verified directly against host `<asm/bootparam.h>`.

const std = @import("std");

pub const ZERO_PAGE_ADDR: u64 = 0x0000_7000;
pub const CMDLINE_ADDR: u64 = 0x0002_0000;
pub const CMDLINE_MAX_LEN: usize = 4096;

// High physical addresses reserved for Intel VMX unrestricted-guest structures.
pub const IDENTITY_MAP_ADDR: u64 = 0xFFFB_C000; // 1 page
pub const TSS_ADDR: u64 = 0xFFFB_D000; // 3 pages

// Conventional low-memory hole reserved for EBDA / VGA / ACPI ROMs.
pub const EBDA_START: u64 = 0x0009_FC00;
pub const HIMEM_START: u64 = 0x0010_0000;

pub const BOOT_PARAMS_SIZE: usize = 4096;
pub const E820_MAX_ENTRIES: usize = 128;

// Exact offsets inside `struct boot_params`.
pub const OFF_EXT_RAMDISK_IMAGE: usize = 0x0C0;
pub const OFF_EXT_RAMDISK_SIZE: usize = 0x0C4;
pub const OFF_EXT_CMD_LINE_PTR: usize = 0x0C8;
pub const OFF_E820_ENTRIES: usize = 0x1E8;
pub const OFF_TYPE_OF_LOADER: usize = 0x210;
pub const OFF_LOADFLAGS: usize = 0x211;
pub const OFF_RAMDISK_IMAGE: usize = 0x218;
pub const OFF_RAMDISK_SIZE: usize = 0x21C;
pub const OFF_CMD_LINE_PTR: usize = 0x228;
pub const OFF_CMDLINE_SIZE: usize = 0x238;
pub const OFF_E820_TABLE: usize = 0x2D0;

pub const LOADER_UNDEFINED: u8 = 0xFF;
pub const LOADFLAG_LOADED_HIGH: u8 = 1 << 0;
pub const LOADFLAG_CAN_USE_HEAP: u8 = 1 << 7;

pub const E820Type = enum(u32) {
    ram = 1,
    reserved = 2,
    acpi = 3,
    nvs = 4,
    unusable = 5,
};

pub const E820Entry = extern struct {
    addr: u64 align(1),
    size: u64 align(1),
    kind: E820Type align(1),
};

comptime {
    if (@sizeOf(E820Entry) != 20) @compileError("boot_e820_entry must be 20 bytes");
}

pub const BootConfig = struct {
    mem_size: u64,
    cmdline: []const u8 = "console=ttyS0 reboot=k panic=1 pci=off",
    initrd_addr: u64 = 0,
    initrd_size: u64 = 0,
};

pub const BootError = error{
    CmdlineTooLong,
    MemoryTooSmall,
    AddressOverflow32,
};

fn putU8(buf: []u8, offset: usize, val: u8) void {
    buf[offset] = val;
}

fn putU32(buf: []u8, offset: usize, val: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], val, .little);
}

fn putE820(buf: []u8, index: usize, entry: E820Entry) void {
    const off = OFF_E820_TABLE + index * @sizeOf(E820Entry);
    std.mem.writeInt(u64, buf[off..][0..8], entry.addr, .little);
    std.mem.writeInt(u64, buf[off + 8 ..][0..8], entry.size, .little);
    std.mem.writeInt(u32, buf[off + 16 ..][0..4], @backingInt(entry.kind), .little);
}

/// Writes the kernel command line to `CMDLINE_ADDR` and populates the Linux
/// zero page (`boot_params`) at `ZERO_PAGE_ADDR` with E820 entries, cmdline,
/// and optional initrd pointers.
pub fn writeBootParams(guest_mem: []u8, cfg: BootConfig) BootError!void {
    if (cfg.mem_size <= HIMEM_START or guest_mem.len < HIMEM_START) {
        return error.MemoryTooSmall;
    }
    if (cfg.cmdline.len >= CMDLINE_MAX_LEN) {
        return error.CmdlineTooLong;
    }

    // 1. Copy NUL-terminated kernel command line.
    const cmd_off: usize = @intCast(CMDLINE_ADDR);
    @memset(guest_mem[cmd_off .. cmd_off + CMDLINE_MAX_LEN], 0);
    @memcpy(guest_mem[cmd_off .. cmd_off + cfg.cmdline.len], cfg.cmdline);

    // 2. Zero the 4 KiB boot_params page.
    const zp_off: usize = @intCast(ZERO_PAGE_ADDR);
    const zp = guest_mem[zp_off .. zp_off + BOOT_PARAMS_SIZE];
    @memset(zp, 0);

    // 3. Populate setup_header fields.
    putU8(zp, OFF_TYPE_OF_LOADER, LOADER_UNDEFINED);
    putU8(zp, OFF_LOADFLAGS, LOADFLAG_LOADED_HIGH | LOADFLAG_CAN_USE_HEAP);

    putU32(zp, OFF_CMD_LINE_PTR, @intCast(CMDLINE_ADDR));
    putU32(zp, OFF_CMDLINE_SIZE, @intCast(cfg.cmdline.len));

    if (cfg.initrd_size > 0) {
        putU32(zp, OFF_RAMDISK_IMAGE, @truncate(cfg.initrd_addr));
        putU32(zp, OFF_EXT_RAMDISK_IMAGE, @truncate(cfg.initrd_addr >> 32));
        putU32(zp, OFF_RAMDISK_SIZE, @truncate(cfg.initrd_size));
        putU32(zp, OFF_EXT_RAMDISK_SIZE, @truncate(cfg.initrd_size >> 32));
    }

    // 4. Build E820 memory map:
    //    [0x00000000, 0x0009FC00)  RAM
    //    [0x0009FC00, 0x00100000)  RESERVED (EBDA / BIOS / ACPI)
    //    [0x00100000, mem_size)    RAM
    putE820(zp, 0, .{
        .addr = 0,
        .size = EBDA_START,
        .kind = .ram,
    });
    putE820(zp, 1, .{
        .addr = EBDA_START,
        .size = HIMEM_START - EBDA_START,
        .kind = .reserved,
    });
    putE820(zp, 2, .{
        .addr = HIMEM_START,
        .size = cfg.mem_size - HIMEM_START,
        .kind = .ram,
    });
    putU8(zp, OFF_E820_ENTRIES, 3);
}

/// Computes a page-aligned guest address for loading an initrd near the top
/// of guest RAM (leaving a 1 MiB safety margin and staying below 4 GiB).
pub fn chooseInitrdAddr(mem_size: u64, initrd_size: u64) BootError!u64 {
    if (initrd_size == 0) return 0;
    const cap = @min(mem_size, @as(u64, 0xFFFF_F000));
    const margin: u64 = 1024 * 1024;
    if (cap <= HIMEM_START + margin + initrd_size) return error.MemoryTooSmall;
    const raw = cap - margin - initrd_size;
    return raw & ~@as(u64, 0xFFF);
}

test "writeBootParams populates E820, cmdline, and initrd at exact offsets" {
    const size = 2 * 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0xAA);

    const cmdline = "console=ttyS0 nokaslr";
    try writeBootParams(mem, .{
        .mem_size = size,
        .cmdline = cmdline,
        .initrd_addr = 0x0018_0000,
        .initrd_size = 0x0001_2345,
    });

    const zp = mem[ZERO_PAGE_ADDR .. ZERO_PAGE_ADDR + BOOT_PARAMS_SIZE];
    try std.testing.expectEqual(@as(u8, LOADER_UNDEFINED), zp[OFF_TYPE_OF_LOADER]);
    try std.testing.expectEqual(@as(u8, 3), zp[OFF_E820_ENTRIES]);
    try std.testing.expectEqual(
        @as(u32, @intCast(CMDLINE_ADDR)),
        std.mem.readInt(u32, zp[OFF_CMD_LINE_PTR..][0..4], .little),
    );
    try std.testing.expectEqual(
        @as(u32, cmdline.len),
        std.mem.readInt(u32, zp[OFF_CMDLINE_SIZE..][0..4], .little),
    );
    try std.testing.expectEqual(
        @as(u32, 0x0018_0000),
        std.mem.readInt(u32, zp[OFF_RAMDISK_IMAGE..][0..4], .little),
    );
    try std.testing.expectEqual(
        @as(u32, 0x0001_2345),
        std.mem.readInt(u32, zp[OFF_RAMDISK_SIZE..][0..4], .little),
    );

    const e2 = zp[OFF_E820_TABLE + 2 * 20 ..][0..20];
    try std.testing.expectEqual(@as(u64, HIMEM_START), std.mem.readInt(u64, e2[0..8], .little));
    try std.testing.expectEqual(@as(u64, size - HIMEM_START), std.mem.readInt(u64, e2[8..16], .little));
    try std.testing.expectEqual(@as(u32, @backingInt(E820Type.ram)), std.mem.readInt(u32, e2[16..20], .little));

    try std.testing.expectEqualStrings(cmdline, mem[CMDLINE_ADDR .. CMDLINE_ADDR + cmdline.len]);
    try std.testing.expectEqual(@as(u8, 0), mem[CMDLINE_ADDR + cmdline.len]);
}
