//! Pure-Zig ELF64 loader for guest kernels and bare-metal payloads.

const std = @import("std");

pub const ElfError = error{
    TooSmall,
    BadMagic,
    UnsupportedClass,
    UnsupportedEndian,
    UnsupportedType,
    UnsupportedMachine,
    BadProgramHeader,
    SegmentOutOfBounds,
    InvalidSegmentSize,
    NoLoadableSegments,
};

pub const LoadResult = struct {
    entry_addr: u64,
    load_start: u64,
    load_end: u64,
    segment_count: usize,
};

const ELF_MAGIC = [4]u8{ 0x7F, 'E', 'L', 'F' };
const ELFCLASS64: u8 = 2;
const ELFDATA2LSB: u8 = 1;
const ET_EXEC: u16 = 2;
const ET_DYN: u16 = 3;
const EM_X86_64: u16 = 62;
const PT_LOAD: u32 = 1;

pub const Elf64Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

pub const Elf64Phdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

comptime {
    if (@sizeOf(Elf64Ehdr) != 64) @compileError("Elf64Ehdr must be 64 bytes");
    if (@sizeOf(Elf64Phdr) != 56) @compileError("Elf64Phdr must be 56 bytes");
}

/// Loads an ELF64 image with optional virtual-to-physical rebase for higher-half
/// kernels (e.g. Limine kernels linked at `0xFFFF_FFFF_8000_0000`).
pub fn loadElf64WithBase(
    image: []const u8,
    guest_mem: []u8,
    virt_base: u64,
    phys_base: u64,
) ElfError!LoadResult {
    if (image.len < @sizeOf(Elf64Ehdr)) return error.TooSmall;

    var ehdr: Elf64Ehdr = undefined;
    @memcpy(std.mem.asBytes(&ehdr), image[0..@sizeOf(Elf64Ehdr)]);

    if (!std.mem.eql(u8, ehdr.e_ident[0..4], &ELF_MAGIC)) return error.BadMagic;
    if (ehdr.e_ident[4] != ELFCLASS64) return error.UnsupportedClass;
    if (ehdr.e_ident[5] != ELFDATA2LSB) return error.UnsupportedEndian;
    if (ehdr.e_type != ET_EXEC and ehdr.e_type != ET_DYN) return error.UnsupportedType;
    if (ehdr.e_machine != EM_X86_64) return error.UnsupportedMachine;
    if (ehdr.e_phentsize < @sizeOf(Elf64Phdr)) return error.BadProgramHeader;

    var load_start: u64 = std.math.maxInt(u64);
    var load_end: u64 = 0;
    var segment_count: usize = 0;

    var i: usize = 0;
    while (i < ehdr.e_phnum) : (i += 1) {
        const ph_off_u64 = ehdr.e_phoff + @as(u64, i) * @as(u64, ehdr.e_phentsize);
        const ph_end_u64 = std.math.add(u64, ph_off_u64, @sizeOf(Elf64Phdr)) catch return error.BadProgramHeader;
        if (ph_end_u64 > image.len) return error.BadProgramHeader;

        const ph_off: usize = @intCast(ph_off_u64);
        var phdr: Elf64Phdr = undefined;
        @memcpy(std.mem.asBytes(&phdr), image[ph_off .. ph_off + @sizeOf(Elf64Phdr)]);

        if (phdr.p_type != PT_LOAD or phdr.p_memsz == 0) continue;
        if (phdr.p_filesz > phdr.p_memsz) return error.InvalidSegmentSize;

        const file_end_u64 = std.math.add(u64, phdr.p_offset, phdr.p_filesz) catch return error.InvalidSegmentSize;
        if (file_end_u64 > image.len) return error.InvalidSegmentSize;

        const dest_addr = if (virt_base != 0 and phdr.p_vaddr >= virt_base)
            phys_base + (phdr.p_vaddr - virt_base)
        else if (phdr.p_paddr != 0)
            phdr.p_paddr
        else
            phdr.p_vaddr;

        const dest_end_u64 = std.math.add(u64, dest_addr, phdr.p_memsz) catch return error.SegmentOutOfBounds;
        if (dest_end_u64 > guest_mem.len) return error.SegmentOutOfBounds;

        const dest_start: usize = @intCast(dest_addr);
        const file_sz: usize = @intCast(phdr.p_filesz);
        const mem_sz: usize = @intCast(phdr.p_memsz);
        const src_start: usize = @intCast(phdr.p_offset);

        if (file_sz > 0) {
            @memcpy(guest_mem[dest_start .. dest_start + file_sz], image[src_start .. src_start + file_sz]);
        }
        if (mem_sz > file_sz) {
            @memset(guest_mem[dest_start + file_sz .. dest_start + mem_sz], 0);
        }

        if (dest_addr < load_start) load_start = dest_addr;
        if (dest_end_u64 > load_end) load_end = dest_end_u64;
        segment_count += 1;
    }

    if (segment_count == 0) return error.NoLoadableSegments;

    return .{
        .entry_addr = ehdr.e_entry,
        .load_start = load_start,
        .load_end = load_end,
        .segment_count = segment_count,
    };
}

/// Loads all `PT_LOAD` segments of an x86_64 little-endian ELF64 image into
/// `guest_mem`, zeroing any BSS tail (`p_memsz - p_filesz`).
pub fn loadElf64(image: []const u8, guest_mem: []u8) ElfError!LoadResult {
    return loadElf64WithBase(image, guest_mem, 0, 0);
}

fn buildSyntheticElf(buf: []u8, paddr: u64, payload: []const u8, memsz: u64, entry: u64) []const u8 {
    @memset(buf, 0);
    const ehdr = Elf64Ehdr{
        .e_ident = .{ 0x7F, 'E', 'L', 'F', ELFCLASS64, ELFDATA2LSB, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .e_type = ET_EXEC,
        .e_machine = EM_X86_64,
        .e_version = 1,
        .e_entry = entry,
        .e_phoff = @sizeOf(Elf64Ehdr),
        .e_shoff = 0,
        .e_flags = 0,
        .e_ehsize = @sizeOf(Elf64Ehdr),
        .e_phentsize = @sizeOf(Elf64Phdr),
        .e_phnum = 1,
        .e_shentsize = 0,
        .e_shnum = 0,
        .e_shstrndx = 0,
    };
    const data_off: usize = @sizeOf(Elf64Ehdr) + @sizeOf(Elf64Phdr);
    const phdr = Elf64Phdr{
        .p_type = PT_LOAD,
        .p_flags = 5, // PF_R | PF_X
        .p_offset = data_off,
        .p_vaddr = paddr,
        .p_paddr = paddr,
        .p_filesz = payload.len,
        .p_memsz = memsz,
        .p_align = 0x1000,
    };
    @memcpy(buf[0..@sizeOf(Elf64Ehdr)], std.mem.asBytes(&ehdr));
    @memcpy(buf[@sizeOf(Elf64Ehdr)..data_off], std.mem.asBytes(&phdr));
    @memcpy(buf[data_off .. data_off + payload.len], payload);
    return buf[0 .. data_off + payload.len];
}

test "loadElf64 copies PT_LOAD and zeroes BSS tail" {
    var elf_buf: [256]u8 = undefined;
    const payload = "balloon-elf";
    const image = buildSyntheticElf(&elf_buf, 0x1000, payload, payload.len + 16, 0x1000);

    var guest_mem: [8192]u8 = undefined;
    @memset(&guest_mem, 0xCC);

    const res = try loadElf64(image, &guest_mem);
    try std.testing.expectEqual(@as(u64, 0x1000), res.entry_addr);
    try std.testing.expectEqual(@as(u64, 0x1000), res.load_start);
    try std.testing.expectEqual(@as(u64, 0x1000 + payload.len + 16), res.load_end);
    try std.testing.expectEqual(@as(usize, 1), res.segment_count);

    try std.testing.expectEqualStrings(payload, guest_mem[0x1000 .. 0x1000 + payload.len]);
    for (guest_mem[0x1000 + payload.len .. 0x1000 + payload.len + 16]) |b| {
        try std.testing.expectEqual(@as(u8, 0), b);
    }
    try std.testing.expectEqual(@as(u8, 0xCC), guest_mem[0x0FFF]);
}

test "loadElf64 rejects bad magic and out-of-bounds segment" {
    var guest_mem: [4096]u8 = undefined;
    var bad: [64]u8 = @splat(0);
    try std.testing.expectError(error.BadMagic, loadElf64(&bad, &guest_mem));

    var elf_buf: [256]u8 = undefined;
    const too_high = buildSyntheticElf(&elf_buf, 0x2000, "hi", 2, 0x2000);
    try std.testing.expectError(error.SegmentOutOfBounds, loadElf64(too_high, &guest_mem));
}
