//! Pure-Zig Snapshots v2 (`"BLNSNAP2"`) format, dirty-page bitmap helpers,
//! and KVM device/dirty-log ABI definitions (zero libc).
//!
//! All KVM ioctl numbers, struct sizes, alignments, and offsets are verified
//! against the host `/usr/include/linux/kvm.h`.
//!
//! File layout:
//!   Header (64 bytes):
//!     magic[8]           = "BLNSNAP2"
//!     version: u32       = 2
//!     flags: u32         = bitmask of FLAG_HAS_*
//!     mem_size: u64      = guest RAM size in bytes (multiple of PAGE_SIZE)
//!     page_size: u32     = 4096
//!     num_dirty_pages: u32
//!     msr_count: u32
//!     irqchip_count: u32
//!     balloon_num_pages: u32
//!     balloon_actual: u32
//!     serial[8]          = optional SerialState (valid == 1 when populated)
//!     reserved[8]
//!   kvm.Regs (144 bytes)
//!   kvm.Sregs (312 bytes)
//!   Optional kvm.MsrEntry[msr_count]        (when FLAG_HAS_MSRS is set)
//!   Optional IrqchipState[irqchip_count]    (when FLAG_HAS_IRQCHIP is set)
//!   Optional LapicState                     (when FLAG_HAS_LAPIC is set)
//!   Optional PitState2                      (when FLAG_HAS_PIT2 is set)
//!   Optional ClockData                      (when FLAG_HAS_CLOCK is set)
//!   Sparse page records[num_dirty_pages]:
//!     page_index: u64
//!     data[page_size]

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const serial_mod = @import("serial.zig");

pub const MAGIC = "BLNSNAP2";
pub const VERSION: u32 = 2;
pub const PAGE_SIZE: usize = 4096;

pub const FLAG_HAS_MSRS: u32 = 1 << 0;
pub const FLAG_HAS_IRQCHIP: u32 = 1 << 1;
pub const FLAG_HAS_LAPIC: u32 = 1 << 2;
pub const FLAG_HAS_PIT2: u32 = 1 << 3;
pub const FLAG_HAS_CLOCK: u32 = 1 << 4;
pub const KNOWN_FLAGS: u32 =
    FLAG_HAS_MSRS | FLAG_HAS_IRQCHIP | FLAG_HAS_LAPIC | FLAG_HAS_PIT2 | FLAG_HAS_CLOCK;

pub const MAX_IRQCHIPS: usize = 3;

// KVM memory slot and device constants from host linux/kvm.h.
pub const KVM_MEM_LOG_DIRTY_PAGES: u32 = 0x1;
pub const KVM_IRQCHIP_PIC_MASTER: u32 = 0;
pub const KVM_IRQCHIP_PIC_SLAVE: u32 = 1;
pub const KVM_IRQCHIP_IOAPIC: u32 = 2;
pub const KVM_APIC_REG_SIZE: usize = 1024;

/// ABI-matched `struct kvm_irqchip` (520 bytes, align 8).
pub const IrqchipState = extern struct {
    chip_id: u32 = 0,
    pad: u32 = 0,
    chip: [512]u8 align(8) = @splat(0),
};

/// ABI-matched `struct kvm_lapic_state` (1024 bytes, align 1).
pub const LapicState = extern struct {
    regs: [KVM_APIC_REG_SIZE]u8 = @splat(0),
};

/// ABI-matched `struct kvm_pit_channel_state` (24 bytes, align 8).
pub const PitChannelState = extern struct {
    count: u32 = 0,
    latched_count: u16 = 0,
    count_latched: u8 = 0,
    status_latched: u8 = 0,
    status: u8 = 0,
    read_state: u8 = 0,
    write_state: u8 = 0,
    write_latch: u8 = 0,
    rw_mode: u8 = 0,
    mode: u8 = 0,
    bcd: u8 = 0,
    gate: u8 = 0,
    count_load_time: i64 = 0,
};

/// ABI-matched `struct kvm_pit_state2` (112 bytes, align 8).
pub const PitState2 = extern struct {
    channels: [3]PitChannelState = @splat(.{}),
    flags: u32 = 0,
    reserved: [9]u32 = @splat(0),
};

/// ABI-matched `struct kvm_clock_data` (48 bytes, align 8).
pub const ClockData = extern struct {
    clock: u64 = 0,
    flags: u32 = 0,
    pad: [9]u32 = @splat(0),
};

/// ABI-matched `struct kvm_dirty_log` (16 bytes, align 8).
pub const DirtyLog = extern struct {
    slot: u32 = 0,
    padding1: u32 = 0,
    dirty_bitmap: u64 = 0,

    pub fn init(slot: u32, bitmap: []u64) DirtyLog {
        return .{
            .slot = slot,
            .padding1 = 0,
            .dirty_bitmap = @intFromPtr(bitmap.ptr),
        };
    }
};

// KVM ioctl numbers probed from host /usr/include/linux/kvm.h.
// Note: KVM_SET_IRQCHIP is historically encoded with _IOR (0x8208ae63) in Linux KVM.
pub const KVM_GET_IRQCHIP: u32 = kvm.IOWR(0x62, IrqchipState);
pub const KVM_SET_IRQCHIP: u32 = kvm.IOR(0x63, IrqchipState);
pub const KVM_GET_LAPIC: u32 = kvm.IOR(0x8e, LapicState);
pub const KVM_SET_LAPIC: u32 = kvm.IOW(0x8f, LapicState);
pub const KVM_GET_PIT2: u32 = kvm.IOR(0x9f, PitState2);
pub const KVM_SET_PIT2: u32 = kvm.IOW(0xa0, PitState2);
pub const KVM_SET_CLOCK: u32 = kvm.IOW(0x7b, ClockData);
pub const KVM_GET_CLOCK: u32 = kvm.IOR(0x7c, ClockData);
pub const KVM_GET_DIRTY_LOG: u32 = kvm.IOW(0x42, DirtyLog);

pub const Header = extern struct {
    magic: [8]u8 = MAGIC.*,
    version: u32 = VERSION,
    flags: u32 = 0,
    mem_size: u64 = 0,
    page_size: u32 = PAGE_SIZE,
    num_dirty_pages: u32 = 0,
    msr_count: u32 = 0,
    irqchip_count: u32 = 0,
    balloon_num_pages: u32 = 0,
    balloon_actual: u32 = 0,
    serial: [8]u8 = @splat(0),
    reserved: [8]u8 = @splat(0),
};

comptime {
    if (@sizeOf(IrqchipState) != 520) @compileError("IrqchipState must be 520 bytes");
    if (@alignOf(IrqchipState) != 8) @compileError("IrqchipState must be 8-byte aligned");
    if (@offsetOf(IrqchipState, "chip_id") != 0) @compileError("IrqchipState.chip_id offset mismatch");
    if (@offsetOf(IrqchipState, "pad") != 4) @compileError("IrqchipState.pad offset mismatch");
    if (@offsetOf(IrqchipState, "chip") != 8) @compileError("IrqchipState.chip offset mismatch");

    if (@sizeOf(LapicState) != 1024) @compileError("LapicState must be 1024 bytes");
    if (@alignOf(LapicState) != 1) @compileError("LapicState must be 1-byte aligned");

    if (@sizeOf(PitChannelState) != 24) @compileError("PitChannelState must be 24 bytes");
    if (@offsetOf(PitChannelState, "count_load_time") != 16) {
        @compileError("PitChannelState.count_load_time offset mismatch");
    }

    if (@sizeOf(PitState2) != 112) @compileError("PitState2 must be 112 bytes");
    if (@alignOf(PitState2) != 8) @compileError("PitState2 must be 8-byte aligned");
    if (@offsetOf(PitState2, "channels") != 0) @compileError("PitState2.channels offset mismatch");
    if (@offsetOf(PitState2, "flags") != 72) @compileError("PitState2.flags offset mismatch");
    if (@offsetOf(PitState2, "reserved") != 76) @compileError("PitState2.reserved offset mismatch");

    if (@sizeOf(ClockData) != 48) @compileError("ClockData must be 48 bytes");
    if (@alignOf(ClockData) != 8) @compileError("ClockData must be 8-byte aligned");
    if (@offsetOf(ClockData, "clock") != 0) @compileError("ClockData.clock offset mismatch");
    if (@offsetOf(ClockData, "flags") != 8) @compileError("ClockData.flags offset mismatch");
    if (@offsetOf(ClockData, "pad") != 12) @compileError("ClockData.pad offset mismatch");

    if (@sizeOf(DirtyLog) != 16) @compileError("DirtyLog must be 16 bytes");
    if (@alignOf(DirtyLog) != 8) @compileError("DirtyLog must be 8-byte aligned");
    if (@offsetOf(DirtyLog, "slot") != 0) @compileError("DirtyLog.slot offset mismatch");
    if (@offsetOf(DirtyLog, "padding1") != 4) @compileError("DirtyLog.padding1 offset mismatch");
    if (@offsetOf(DirtyLog, "dirty_bitmap") != 8) @compileError("DirtyLog.dirty_bitmap offset mismatch");

    if (KVM_GET_IRQCHIP != 0xc208ae62) @compileError("KVM_GET_IRQCHIP mismatch");
    if (KVM_SET_IRQCHIP != 0x8208ae63) @compileError("KVM_SET_IRQCHIP mismatch");
    if (KVM_GET_LAPIC != 0x8400ae8e) @compileError("KVM_GET_LAPIC mismatch");
    if (KVM_SET_LAPIC != 0x4400ae8f) @compileError("KVM_SET_LAPIC mismatch");
    if (KVM_GET_PIT2 != 0x8070ae9f) @compileError("KVM_GET_PIT2 mismatch");
    if (KVM_SET_PIT2 != 0x4070aea0) @compileError("KVM_SET_PIT2 mismatch");
    if (KVM_SET_CLOCK != 0x4030ae7b) @compileError("KVM_SET_CLOCK mismatch");
    if (KVM_GET_CLOCK != 0x8030ae7c) @compileError("KVM_GET_CLOCK mismatch");
    if (KVM_GET_DIRTY_LOG != 0x4010ae42) @compileError("KVM_GET_DIRTY_LOG mismatch");

    if (@sizeOf(Header) != 64) @compileError("snapshot v2 Header must be 64 bytes");
    if (@offsetOf(Header, "serial") != 48) @compileError("snapshot v2 Header.serial offset mismatch");
    if (@offsetOf(Header, "reserved") != 56) @compileError("snapshot v2 Header.reserved offset mismatch");
}

pub const SnapshotError = error{
    OpenFailed,
    WriteFailed,
    ReadFailed,
    SeekFailed,
    BadMagic,
    UnsupportedVersion,
    UnsupportedFlags,
    UnsupportedPageSize,
    SizeMismatch,
    UnalignedMemorySize,
    BitmapTooSmall,
    TooManyPages,
    TooManyIrqchips,
    BufferTooSmall,
    InvalidPageIndex,
    NameTooLong,
};

pub const SnapshotState = struct {
    regs: kvm.Regs,
    sregs: kvm.Sregs,
    mem_size: u64,
    balloon_num_pages: u32 = 0,
    balloon_actual: u32 = 0,
    serial_state: ?serial_mod.SerialState = null,
    msrs: ?[]const kvm.MsrEntry = null,
    irqchips: ?[]const IrqchipState = null,
    lapic: ?*const LapicState = null,
    pit2: ?*const PitState2 = null,
    clock: ?ClockData = null,
};

pub const LoadBuffers = struct {
    msrs: ?[]kvm.MsrEntry = null,
    irqchips: ?[]IrqchipState = null,
    lapic: ?*LapicState = null,
    pit2: ?*PitState2 = null,
};

pub const LoadedSnapshot = struct {
    header: Header,
    regs: kvm.Regs,
    sregs: kvm.Sregs,
    msr_count: u32,
    irqchip_count: u32,
    has_lapic: bool,
    has_pit2: bool,
    clock: ?ClockData = null,
    serial_state: ?serial_mod.SerialState = null,
};

pub const SaveStats = struct {
    pages_saved: u32,
    total_pages: usize,
    bytes_written: u64,
};

/// Returns the number of 4 KiB pages required to cover `mem_size` bytes.
pub fn pageCount(mem_size: usize) usize {
    return (mem_size / PAGE_SIZE) + @intFromBool((mem_size % PAGE_SIZE) != 0);
}

/// Returns the dirty-bitmap size in bytes for `mem_size` bytes of guest RAM,
/// rounded up to an 8-byte (`u64`) boundary to match KVM's `KVM_GET_DIRTY_LOG`.
pub fn dirtyBitmapBytes(mem_size: usize) usize {
    const pages = pageCount(mem_size);
    const words = (pages / 64) + @intFromBool((pages % 64) != 0);
    return words * 8;
}

/// Returns whether `page_idx` is marked dirty in the little-endian KVM bitmap.
pub fn isPageDirty(bitmap: []const u8, page_idx: usize) bool {
    const byte_idx = page_idx / 8;
    if (byte_idx >= bitmap.len) return false;
    const mask: u8 = @as(u8, 1) << @intCast(page_idx % 8);
    return (bitmap[byte_idx] & mask) != 0;
}

/// Marks `page_idx` dirty in the little-endian KVM bitmap (no-op if out of bounds).
pub fn setPageDirty(bitmap: []u8, page_idx: usize) void {
    const byte_idx = page_idx / 8;
    if (byte_idx >= bitmap.len) return;
    const mask: u8 = @as(u8, 1) << @intCast(page_idx % 8);
    bitmap[byte_idx] |= mask;
}

/// Clears the dirty bit for `page_idx` in the little-endian KVM bitmap.
pub fn clearPageDirty(bitmap: []u8, page_idx: usize) void {
    const byte_idx = page_idx / 8;
    if (byte_idx >= bitmap.len) return;
    const mask: u8 = @as(u8, 1) << @intCast(page_idx % 8);
    bitmap[byte_idx] &= ~mask;
}

/// Counts dirty bits for page indices in `0..num_pages`.
pub fn countDirtyPages(bitmap: []const u8, num_pages: usize) usize {
    var count: usize = 0;
    const full_bytes = @min(bitmap.len, num_pages / 8);
    for (bitmap[0..full_bytes]) |b| {
        count += @popCount(b);
    }
    const rem = num_pages % 8;
    if (rem != 0 and full_bytes < bitmap.len) {
        const mask: u8 = (@as(u8, 1) << @intCast(rem)) - 1;
        count += @popCount(bitmap[full_bytes] & mask);
    }
    return count;
}

/// Returns true if every byte in `page` is zero.
pub fn isZeroPage(page: []const u8) bool {
    var i: usize = 0;
    while (i + 8 <= page.len) : (i += 8) {
        if (std.mem.readInt(u64, page[i..][0..8], .little) != 0) return false;
    }
    for (page[i..]) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn writeAll(fd: linux.fd_t, data: []const u8) SnapshotError!void {
    var done: usize = 0;
    while (done < data.len) {
        const rc = linux.write(fd, data.ptr + done, data.len - done);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return error.WriteFailed;
        done += rc;
    }
}

fn readAll(fd: linux.fd_t, dst: []u8) SnapshotError!void {
    var done: usize = 0;
    while (done < dst.len) {
        const rc = linux.read(fd, dst.ptr + done, dst.len - done);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return error.ReadFailed;
        done += rc;
    }
}

fn discardBytes(fd: linux.fd_t, total: usize) SnapshotError!void {
    var scratch: [1024]u8 = undefined;
    var rem = total;
    while (rem > 0) {
        const chunk = @min(rem, scratch.len);
        try readAll(fd, scratch[0..chunk]);
        rem -= chunk;
    }
}

fn toCPath(path: []const u8, buf: *[4096]u8) SnapshotError![*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

/// Saves a sparse `BLNSNAP2` snapshot.
///
/// When `dirty_bitmap` is non-null, only pages with their bit set are stored.
/// When `dirty_bitmap` is null, only non-zero 4 KiB pages are stored.
pub fn save(
    path: []const u8,
    state: SnapshotState,
    guest_mem: []const u8,
    dirty_bitmap: ?[]const u8,
) SnapshotError!SaveStats {
    if (state.mem_size != guest_mem.len) return error.SizeMismatch;
    if ((guest_mem.len % PAGE_SIZE) != 0) return error.UnalignedMemorySize;

    const total_pages = guest_mem.len / PAGE_SIZE;
    if (total_pages > std.math.maxInt(u32)) return error.TooManyPages;

    if (dirty_bitmap) |bm| {
        if (bm.len < dirtyBitmapBytes(guest_mem.len)) return error.BitmapTooSmall;
    }
    if (state.irqchips) |chips| {
        if (chips.len > MAX_IRQCHIPS) return error.TooManyIrqchips;
    }

    var flags: u32 = 0;
    var msr_count: u32 = 0;
    if (state.msrs) |msrs| {
        if (msrs.len > std.math.maxInt(u32)) return error.BufferTooSmall;
        flags |= FLAG_HAS_MSRS;
        msr_count = @intCast(msrs.len);
    }
    var irqchip_count: u32 = 0;
    if (state.irqchips) |chips| {
        flags |= FLAG_HAS_IRQCHIP;
        irqchip_count = @intCast(chips.len);
    }
    if (state.lapic != null) flags |= FLAG_HAS_LAPIC;
    if (state.pit2 != null) flags |= FLAG_HAS_PIT2;
    if (state.clock != null) flags |= FLAG_HAS_CLOCK;

    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(
        path_z,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o644,
    );
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    var serial_bytes: [8]u8 = @splat(0);
    if (state.serial_state) |ss| {
        serial_bytes = std.mem.toBytes(ss);
    }

    var hdr: Header = .{
        .flags = flags,
        .mem_size = state.mem_size,
        .page_size = PAGE_SIZE,
        .num_dirty_pages = 0,
        .msr_count = msr_count,
        .irqchip_count = irqchip_count,
        .balloon_num_pages = state.balloon_num_pages,
        .balloon_actual = state.balloon_actual,
        .serial = serial_bytes,
    };

    var written: u64 = 0;
    try writeAll(fd, std.mem.asBytes(&hdr));
    written += @sizeOf(Header);

    try writeAll(fd, std.mem.asBytes(&state.regs));
    written += @sizeOf(kvm.Regs);

    try writeAll(fd, std.mem.asBytes(&state.sregs));
    written += @sizeOf(kvm.Sregs);

    if (state.msrs) |msrs| {
        if (msrs.len > 0) {
            const bytes = std.mem.sliceAsBytes(msrs);
            try writeAll(fd, bytes);
            written += bytes.len;
        }
    }
    if (state.irqchips) |chips| {
        if (chips.len > 0) {
            const bytes = std.mem.sliceAsBytes(chips);
            try writeAll(fd, bytes);
            written += bytes.len;
        }
    }
    if (state.lapic) |lapic| {
        try writeAll(fd, std.mem.asBytes(lapic));
        written += @sizeOf(LapicState);
    }
    if (state.pit2) |pit2| {
        try writeAll(fd, std.mem.asBytes(pit2));
        written += @sizeOf(PitState2);
    }
    if (state.clock) |clock| {
        try writeAll(fd, std.mem.asBytes(&clock));
        written += @sizeOf(ClockData);
    }

    var saved: u32 = 0;
    var page_idx: usize = 0;
    while (page_idx < total_pages) : (page_idx += 1) {
        const start = page_idx * PAGE_SIZE;
        const page = guest_mem[start .. start + PAGE_SIZE];
        const include = if (dirty_bitmap) |bm|
            isPageDirty(bm, page_idx)
        else
            !isZeroPage(page);
        if (!include) continue;

        const idx_u64: u64 = @intCast(page_idx);
        try writeAll(fd, std.mem.asBytes(&idx_u64));
        try writeAll(fd, page);
        written += @sizeOf(u64) + PAGE_SIZE;
        saved += 1;
    }

    // Rewrite header with the finalized sparse page count.
    hdr.num_dirty_pages = saved;
    const seek_rc = linux.lseek(fd, 0, linux.SEEK.SET);
    if (linux.errno(seek_rc) != .SUCCESS) return error.SeekFailed;
    try writeAll(fd, std.mem.asBytes(&hdr));

    return .{
        .pages_saved = saved,
        .total_pages = total_pages,
        .bytes_written = written,
    };
}

/// Reads and validates a `BLNSNAP2` header from an open file descriptor.
pub fn loadHeader(fd: linux.fd_t) SnapshotError!Header {
    var hdr: Header = undefined;
    try readAll(fd, std.mem.asBytes(&hdr));
    if (!std.mem.eql(u8, &hdr.magic, MAGIC)) return error.BadMagic;
    if (hdr.version != VERSION) return error.UnsupportedVersion;
    if ((hdr.flags & ~KNOWN_FLAGS) != 0) return error.UnsupportedFlags;
    if (hdr.page_size != PAGE_SIZE) return error.UnsupportedPageSize;
    if ((hdr.mem_size % PAGE_SIZE) != 0) return error.UnalignedMemorySize;
    if (hdr.irqchip_count > MAX_IRQCHIPS) return error.TooManyIrqchips;
    if ((hdr.flags & FLAG_HAS_IRQCHIP) == 0 and hdr.irqchip_count != 0) return error.TooManyIrqchips;
    if ((hdr.flags & FLAG_HAS_MSRS) == 0 and hdr.msr_count != 0) return error.UnsupportedFlags;
    return hdr;
}

/// Loads a `BLNSNAP2` snapshot into `guest_mem` and optional device state buffers.
/// `guest_mem` is zeroed before sparse dirty/nonzero pages are restored.
pub fn load(
    path: []const u8,
    guest_mem: []u8,
    out: LoadBuffers,
) SnapshotError!LoadedSnapshot {
    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    const hdr = try loadHeader(fd);
    if (hdr.mem_size != guest_mem.len) return error.SizeMismatch;

    const total_pages = guest_mem.len / PAGE_SIZE;
    if (hdr.num_dirty_pages > total_pages) return error.TooManyPages;

    var regs: kvm.Regs = undefined;
    var sregs: kvm.Sregs = undefined;
    try readAll(fd, std.mem.asBytes(&regs));
    try readAll(fd, std.mem.asBytes(&sregs));

    var loaded_msrs: u32 = 0;
    if ((hdr.flags & FLAG_HAS_MSRS) != 0) {
        const byte_len = std.math.mul(usize, hdr.msr_count, @sizeOf(kvm.MsrEntry)) catch
            return error.BufferTooSmall;
        if (out.msrs) |dst| {
            if (dst.len < hdr.msr_count) return error.BufferTooSmall;
            if (hdr.msr_count > 0) {
                try readAll(fd, std.mem.sliceAsBytes(dst[0..hdr.msr_count]));
            }
            loaded_msrs = hdr.msr_count;
        } else {
            try discardBytes(fd, byte_len);
        }
    }

    var loaded_irqchips: u32 = 0;
    if ((hdr.flags & FLAG_HAS_IRQCHIP) != 0) {
        const byte_len = @as(usize, hdr.irqchip_count) * @sizeOf(IrqchipState);
        if (out.irqchips) |dst| {
            if (dst.len < hdr.irqchip_count) return error.BufferTooSmall;
            if (hdr.irqchip_count > 0) {
                try readAll(fd, std.mem.sliceAsBytes(dst[0..hdr.irqchip_count]));
            }
            loaded_irqchips = hdr.irqchip_count;
        } else {
            try discardBytes(fd, byte_len);
        }
    }

    var has_lapic = false;
    if ((hdr.flags & FLAG_HAS_LAPIC) != 0) {
        if (out.lapic) |dst| {
            try readAll(fd, std.mem.asBytes(dst));
            has_lapic = true;
        } else {
            try discardBytes(fd, @sizeOf(LapicState));
        }
    }

    var has_pit2 = false;
    if ((hdr.flags & FLAG_HAS_PIT2) != 0) {
        if (out.pit2) |dst| {
            try readAll(fd, std.mem.asBytes(dst));
            has_pit2 = true;
        } else {
            try discardBytes(fd, @sizeOf(PitState2));
        }
    }

    var clock: ?ClockData = null;
    if ((hdr.flags & FLAG_HAS_CLOCK) != 0) {
        var clk: ClockData = undefined;
        try readAll(fd, std.mem.asBytes(&clk));
        clock = clk;
    }

    @memset(guest_mem, 0);

    var i: u32 = 0;
    while (i < hdr.num_dirty_pages) : (i += 1) {
        var idx_u64: u64 = 0;
        try readAll(fd, std.mem.asBytes(&idx_u64));
        if (idx_u64 >= total_pages) return error.InvalidPageIndex;
        const page_idx: usize = @intCast(idx_u64);
        const start = page_idx * PAGE_SIZE;
        try readAll(fd, guest_mem[start .. start + PAGE_SIZE]);
    }

    const raw_serial = std.mem.bytesToValue(serial_mod.SerialState, &hdr.serial);
    const serial_state: ?serial_mod.SerialState = if (raw_serial.valid == 1) raw_serial else null;

    return .{
        .header = hdr,
        .regs = regs,
        .sregs = sregs,
        .msr_count = loaded_msrs,
        .irqchip_count = loaded_irqchips,
        .has_lapic = has_lapic,
        .has_pit2 = has_pit2,
        .clock = clock,
        .serial_state = serial_state,
    };
}

/// Reads only the `BLNSNAP2` header from `path`.
pub fn peekHeader(path: []const u8) SnapshotError!Header {
    var pbuf: [4096]u8 = undefined;
    const path_z = try toCPath(path, &pbuf);
    const rc = linux.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    return loadHeader(fd);
}

/// Returns the guest RAM size recorded in the snapshot header.
pub fn peekMemSize(path: []const u8) SnapshotError!u64 {
    return (try peekHeader(path)).mem_size;
}

test "KVM snapshot v2 ioctl numbers match host linux/kvm.h" {
    try std.testing.expectEqual(@as(u32, 0xc208ae62), KVM_GET_IRQCHIP);
    try std.testing.expectEqual(@as(u32, 0x8208ae63), KVM_SET_IRQCHIP);
    try std.testing.expectEqual(@as(u32, 0x8400ae8e), KVM_GET_LAPIC);
    try std.testing.expectEqual(@as(u32, 0x4400ae8f), KVM_SET_LAPIC);
    try std.testing.expectEqual(@as(u32, 0x8070ae9f), KVM_GET_PIT2);
    try std.testing.expectEqual(@as(u32, 0x4070aea0), KVM_SET_PIT2);
    try std.testing.expectEqual(@as(u32, 0x4030ae7b), KVM_SET_CLOCK);
    try std.testing.expectEqual(@as(u32, 0x8030ae7c), KVM_GET_CLOCK);
    try std.testing.expectEqual(@as(u32, 0x4010ae42), KVM_GET_DIRTY_LOG);
    try std.testing.expectEqual(@as(u32, 0x1), KVM_MEM_LOG_DIRTY_PAGES);
    try std.testing.expectEqual(@as(u32, 0), KVM_IRQCHIP_PIC_MASTER);
    try std.testing.expectEqual(@as(u32, 1), KVM_IRQCHIP_PIC_SLAVE);
    try std.testing.expectEqual(@as(u32, 2), KVM_IRQCHIP_IOAPIC);
}

test "KVM snapshot v2 struct sizes, alignments, and offsets match host linux/kvm.h" {
    try std.testing.expectEqual(@as(usize, 520), @sizeOf(IrqchipState));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(IrqchipState));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(IrqchipState, "chip_id"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(IrqchipState, "pad"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(IrqchipState, "chip"));

    try std.testing.expectEqual(@as(usize, 1024), @sizeOf(LapicState));
    try std.testing.expectEqual(@as(usize, 1), @alignOf(LapicState));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(LapicState, "regs"));

    try std.testing.expectEqual(@as(usize, 24), @sizeOf(PitChannelState));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(PitState2));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(PitState2));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(PitState2, "channels"));
    try std.testing.expectEqual(@as(usize, 72), @offsetOf(PitState2, "flags"));
    try std.testing.expectEqual(@as(usize, 76), @offsetOf(PitState2, "reserved"));

    try std.testing.expectEqual(@as(usize, 48), @sizeOf(ClockData));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(ClockData));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ClockData, "clock"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ClockData, "flags"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(ClockData, "pad"));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(DirtyLog));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(DirtyLog));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(DirtyLog, "slot"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(DirtyLog, "padding1"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(DirtyLog, "dirty_bitmap"));

    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Header));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(Header, "serial"));
    try std.testing.expectEqual(@as(usize, 56), @offsetOf(Header, "reserved"));
}

test "dirty bitmap helpers follow KVM 64-bit little-endian layout" {
    try std.testing.expectEqual(@as(usize, 0), dirtyBitmapBytes(0));
    try std.testing.expectEqual(@as(usize, 8), dirtyBitmapBytes(PAGE_SIZE));
    try std.testing.expectEqual(@as(usize, 8), dirtyBitmapBytes(64 * PAGE_SIZE));
    try std.testing.expectEqual(@as(usize, 16), dirtyBitmapBytes(65 * PAGE_SIZE));
    try std.testing.expectEqual(@as(usize, 32), dirtyBitmapBytes(1024 * 1024));

    const mem_size = 256 * PAGE_SIZE; // 1 MiB
    var bitmap: [32]u8 align(8) = @splat(0);
    setPageDirty(&bitmap, 0);
    setPageDirty(&bitmap, 63);
    setPageDirty(&bitmap, 64);
    setPageDirty(&bitmap, 255);

    try std.testing.expect(isPageDirty(&bitmap, 0));
    try std.testing.expect(!isPageDirty(&bitmap, 1));
    try std.testing.expect(isPageDirty(&bitmap, 63));
    try std.testing.expect(isPageDirty(&bitmap, 64));
    try std.testing.expect(isPageDirty(&bitmap, 255));
    try std.testing.expect(!isPageDirty(&bitmap, 256)); // out of bounds
    try std.testing.expectEqual(@as(usize, 4), countDirtyPages(&bitmap, mem_size / PAGE_SIZE));

    const words = std.mem.bytesAsSlice(u64, &bitmap);
    try std.testing.expectEqual((@as(u64, 1) << 0) | (@as(u64, 1) << 63), words[0]);
    try std.testing.expectEqual(@as(u64, 1) << 0, words[1]);
    try std.testing.expectEqual(@as(u64, 1) << 63, words[3]);

    clearPageDirty(&bitmap, 63);
    try std.testing.expect(!isPageDirty(&bitmap, 63));
    try std.testing.expectEqual(@as(usize, 3), countDirtyPages(&bitmap, mem_size / PAGE_SIZE));
}

test "sparse BLNSNAP2 save and load round-trip on 1 MiB RAM with 3 dirty pages" {
    const snap_path = "/tmp/balloon-snap-v2-test.bin";
    defer _ = linux.unlink(snap_path);

    const mem_size = 1024 * 1024; // 1 MiB (256 pages)
    const src_mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(src_mem);
    @memset(src_mem, 0);

    // Dirty exactly 3 pages: 0, 42, and 255.
    src_mem[0] = 0xDE;
    src_mem[1] = 0xAD;
    src_mem[42 * PAGE_SIZE + 123] = 0xBE;
    src_mem[42 * PAGE_SIZE + 4095] = 0xEF;
    src_mem[255 * PAGE_SIZE + 7] = 0x42;

    var bitmap: [dirtyBitmapBytes(mem_size)]u8 = @splat(0);
    setPageDirty(&bitmap, 0);
    setPageDirty(&bitmap, 42);
    setPageDirty(&bitmap, 255);

    const msrs_in = [_]kvm.MsrEntry{
        .{ .index = 0xC000_0080, .data = 0x500 }, // IA32_EFER
        .{ .index = 0xC000_0082, .data = 0xFFFF_8000_0010_0000 }, // LSTAR
    };
    var irqchips_in: [2]IrqchipState = .{ .{}, .{} };
    irqchips_in[0].chip_id = KVM_IRQCHIP_PIC_MASTER;
    irqchips_in[0].chip[0] = 0xA5;
    irqchips_in[1].chip_id = KVM_IRQCHIP_IOAPIC;
    irqchips_in[1].chip[511] = 0x5A;

    var lapic_in: LapicState = .{};
    lapic_in.regs[0x20] = 0x01;
    lapic_in.regs[0xF0] = 0xFF;

    var pit2_in: PitState2 = .{};
    pit2_in.channels[0].count = 11932;
    pit2_in.channels[0].count_load_time = 987654321;
    pit2_in.flags = 0x01;

    const state: SnapshotState = .{
        .regs = .{ .rip = 0x20_0010, .rax = 0xCAFE_BABE, .rsp = 0x8_0000 },
        .sregs = .{ .cr0 = 0x8000_0031, .cr3 = 0xA000, .efer = 0x500 },
        .mem_size = mem_size,
        .balloon_num_pages = 64,
        .balloon_actual = 32,
        .msrs = &msrs_in,
        .irqchips = &irqchips_in,
        .lapic = &lapic_in,
        .pit2 = &pit2_in,
    };

    const stats = try save(snap_path, state, src_mem, &bitmap);
    try std.testing.expectEqual(@as(u32, 3), stats.pages_saved);
    try std.testing.expectEqual(@as(usize, 256), stats.total_pages);
    // Huge size win over 1 MiB raw RAM: header + regs + sregs + optional + 3*(8+4096) < 20 KiB.
    try std.testing.expect(stats.bytes_written < 20 * 1024);
    try std.testing.expectEqual(@as(u64, mem_size), try peekMemSize(snap_path));

    const dst_mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(dst_mem);
    @memset(dst_mem, 0xCC); // verify loader clears omitted pages

    var msrs_out: [4]kvm.MsrEntry = @splat(.{});
    var irqchips_out: [3]IrqchipState = @splat(.{});
    var lapic_out: LapicState = .{};
    var pit2_out: PitState2 = .{};

    const loaded = try load(snap_path, dst_mem, .{
        .msrs = &msrs_out,
        .irqchips = &irqchips_out,
        .lapic = &lapic_out,
        .pit2 = &pit2_out,
    });

    try std.testing.expectEqual(@as(u32, 3), loaded.header.num_dirty_pages);
    try std.testing.expectEqual(@as(u32, 64), loaded.header.balloon_num_pages);
    try std.testing.expectEqual(@as(u32, 32), loaded.header.balloon_actual);
    try std.testing.expectEqual(state.regs.rip, loaded.regs.rip);
    try std.testing.expectEqual(state.regs.rax, loaded.regs.rax);
    try std.testing.expectEqual(state.sregs.cr3, loaded.sregs.cr3);
    try std.testing.expectEqual(@as(u32, 2), loaded.msr_count);
    try std.testing.expectEqual(msrs_in[0].index, msrs_out[0].index);
    try std.testing.expectEqual(msrs_in[1].data, msrs_out[1].data);
    try std.testing.expectEqual(@as(u32, 2), loaded.irqchip_count);
    try std.testing.expectEqual(@as(u8, 0xA5), irqchips_out[0].chip[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), irqchips_out[1].chip[511]);
    try std.testing.expect(loaded.has_lapic);
    try std.testing.expectEqual(@as(u8, 0xFF), lapic_out.regs[0xF0]);
    try std.testing.expect(loaded.has_pit2);
    try std.testing.expectEqual(@as(u32, 11932), pit2_out.channels[0].count);
    try std.testing.expectEqual(@as(i64, 987654321), pit2_out.channels[0].count_load_time);
    try std.testing.expectEqualSlices(u8, src_mem, dst_mem);
}

test "BLNSNAP2 auto-sparse mode skips zero pages when bitmap is null" {
    const snap_path = "/tmp/balloon-snap-v2-auto-sparse.bin";
    defer _ = linux.unlink(snap_path);

    const mem_size = 64 * PAGE_SIZE; // 256 KiB
    const src_mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(src_mem);
    @memset(src_mem, 0);
    src_mem[10 * PAGE_SIZE + 5] = 0x77;
    src_mem[63 * PAGE_SIZE + 4095] = 0x99;

    const stats = try save(snap_path, .{
        .regs = .{ .rip = 0x1000 },
        .sregs = .{},
        .mem_size = mem_size,
    }, src_mem, null);
    try std.testing.expectEqual(@as(u32, 2), stats.pages_saved);

    const dst_mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(dst_mem);
    @memset(dst_mem, 0xFF);
    const loaded = try load(snap_path, dst_mem, .{});
    try std.testing.expectEqual(@as(u32, 0), loaded.msr_count);
    try std.testing.expectEqual(@as(u32, 0), loaded.irqchip_count);
    try std.testing.expect(!loaded.has_lapic);
    try std.testing.expect(!loaded.has_pit2);
    try std.testing.expect(loaded.clock == null);
    try std.testing.expect(loaded.serial_state == null);
    try std.testing.expectEqualSlices(u8, src_mem, dst_mem);
}

test "BLNSNAP2 preserves ClockData when FLAG_HAS_CLOCK is set" {
    const snap_path = "/tmp/balloon-snap-v2-clock.bin";
    defer _ = linux.unlink(snap_path);

    const mem_size = 4 * PAGE_SIZE;
    var src_mem: [mem_size]u8 = @splat(0);
    src_mem[PAGE_SIZE] = 0xAB;

    const clock_in: ClockData = .{
        .clock = 8_643_123_456,
        .flags = 2, // KVM_CLOCK_TSC_STABLE
    };
    _ = try save(snap_path, .{
        .regs = .{ .rip = 0xffffffff815a69a2 },
        .sregs = .{},
        .mem_size = mem_size,
        .clock = clock_in,
    }, &src_mem, null);

    var dst_mem: [mem_size]u8 = @splat(0);
    const loaded = try load(snap_path, &dst_mem, .{});
    try std.testing.expect((loaded.header.flags & FLAG_HAS_CLOCK) != 0);
    const clock_out = loaded.clock orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(clock_in.clock, clock_out.clock);
    try std.testing.expectEqual(clock_in.flags, clock_out.flags);
    try std.testing.expectEqualSlices(u8, &src_mem, &dst_mem);
}

test "BLNSNAP2 preserves SerialState and raises IRQ4 edge on first RX after restore" {
    const snap_path = "/tmp/balloon-snap-v2-serial.bin";
    defer _ = linux.unlink(snap_path);

    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var src_serial: serial_mod.Serial = .{};
    var sink: NoopSink = .{};
    src_serial.handleOut(serial_mod.COM1_BASE + 3, &.{0x83}, &sink); // LCR: DLAB | 8N1
    src_serial.handleOut(serial_mod.COM1_BASE + 0, &.{0x01}, &sink); // DLL
    src_serial.handleOut(serial_mod.COM1_BASE + 1, &.{0x00}, &sink); // DLM
    src_serial.handleOut(serial_mod.COM1_BASE + 3, &.{0x03}, &sink); // LCR: 8N1
    src_serial.handleOut(serial_mod.COM1_BASE + 2, &.{0xC7}, &sink); // FCR: enable FIFO
    src_serial.handleOut(serial_mod.COM1_BASE + 4, &.{0x0B}, &sink); // MCR: DTR | RTS | OUT2
    src_serial.handleOut(serial_mod.COM1_BASE + 7, &.{0x42}, &sink); // SCR
    src_serial.handleOut(serial_mod.COM1_BASE + 1, &.{0x01}, &sink); // IER: RX ready

    const mem_size = 4 * PAGE_SIZE;
    var src_mem: [mem_size]u8 = @splat(0);
    _ = try save(snap_path, .{
        .regs = .{ .rip = 0xffffffff815a69a2 },
        .sregs = .{},
        .mem_size = mem_size,
        .serial_state = src_serial.getState(),
    }, &src_mem, null);

    var dst_mem: [mem_size]u8 = @splat(0);
    const loaded = try load(snap_path, &dst_mem, .{});
    const serial_state = loaded.serial_state orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), serial_state.valid);
    try std.testing.expectEqual(@as(u8, 0x01), serial_state.ier);
    try std.testing.expectEqual(@as(u8, 0x03), serial_state.lcr);
    try std.testing.expectEqual(@as(u8, 0x0B), serial_state.mcr);
    try std.testing.expectEqual(@as(u8, 0x01), serial_state.fcr);
    try std.testing.expectEqual(@as(u8, 0x42), serial_state.scr);
    try std.testing.expectEqual(@as(u8, 0x01), serial_state.dll);
    try std.testing.expectEqual(@as(u8, 0x00), serial_state.dlm);

    var dst_serial: serial_mod.Serial = .{};
    dst_serial.setState(serial_state);
    try std.testing.expect(dst_serial.enqueueRx('\r'));
    try std.testing.expect(dst_serial.takeIrqEdge());
}
