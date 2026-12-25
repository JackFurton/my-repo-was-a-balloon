//! Intel MultiProcessor Specification v1.4 table generator.
//! Emits the `_MP_` floating pointer and `PCMP` configuration table into guest
//! RAM (defaulting to the EBDA at `0x0009_FC00`) so SMP-capable kernels can
//! discover vCPUs, the Local APIC, the I/O APIC, ISA IRQ mappings, and LINT0/1.

const std = @import("std");

/// Default physical placement in the Extended BIOS Data Area (EBDA), inside
/// Linux's standard MP floating pointer scan range `[0x0009_FC00, 0x000A_0000)`.
pub const DEFAULT_MP_BASE: u64 = 0x0009_FC00;
pub const DEFAULT_LAPIC_ADDR: u32 = 0xFEE0_0000;
pub const DEFAULT_IOAPIC_ADDR: u32 = 0xFEC0_0000;

/// Intel MP Specification v1.4 revision byte (`1.4` => `4`).
pub const MP_SPEC_REV_1_4: u8 = 4;

/// Integrated Local APIC version reported in processor entries.
pub const DEFAULT_LAPIC_VERSION: u8 = 0x14;
/// I/O APIC version matching KVM's in-kernel 82093AA emulation.
pub const DEFAULT_IOAPIC_VERSION: u8 = 0x20;
/// Generic x86 CPU family 6, model 0, stepping 0 signature.
pub const DEFAULT_CPU_SIGNATURE: u32 = 0x0000_0600;
/// Baseline CPUID feature flags (FPU + on-chip APIC).
pub const DEFAULT_CPU_FEATURES: u32 = 0x0000_0201;

pub const DEFAULT_OEM_ID: [8]u8 = "BALLOON ".*;
pub const DEFAULT_PRODUCT_ID: [12]u8 = "MICROVM     ".*;
pub const BUS_TYPE_ISA: [6]u8 = "ISA   ".*;

// MP Configuration Table entry types (Intel MP Spec v1.4, Section 4.3).
pub const MP_ENTRY_PROCESSOR: u8 = 0;
pub const MP_ENTRY_BUS: u8 = 1;
pub const MP_ENTRY_IOAPIC: u8 = 2;
pub const MP_ENTRY_IO_INT: u8 = 3;
pub const MP_ENTRY_LOCAL_INT: u8 = 4;

// Processor entry CPU flags.
pub const PROC_FLAG_ENABLED: u8 = 1 << 0;
pub const PROC_FLAG_BSP: u8 = 1 << 1;

// I/O APIC entry flags.
pub const IOAPIC_FLAG_ENABLED: u8 = 1 << 0;

// Interrupt types for I/O and Local interrupt assignment entries.
pub const MP_INT_TYPE_INT: u8 = 0;
pub const MP_INT_TYPE_NMI: u8 = 1;
pub const MP_INT_TYPE_SMI: u8 = 2;
pub const MP_INT_TYPE_EXTINT: u8 = 3;

// Broadcast destination Local APIC ID (all LAPICs).
pub const LAPIC_DEST_ALL: u8 = 0xFF;

// Maximum CPUs supported with 8-bit APIC IDs (0..254; 255 is broadcast).
pub const MAX_CPUS: u32 = 255;

// Notable device IRQs wired on balloon's I/O APIC (matches `src/serial.zig` & `src/vm.zig`).
pub const COM1_IRQ: u8 = 4;
pub const VIRTIO_BALLOON_IRQ: u8 = 5;
pub const VIRTIO_BLK_IRQ: u8 = 6;
pub const VIRTIO_RNG_IRQ: u8 = 7;
pub const VIRTIO_NET_IRQ: u8 = 8;

/// MP Floating Pointer Structure (16 bytes, must be 16-byte aligned in guest RAM).
pub const MpFloatingPointer = extern struct {
    signature: [4]u8 = "_MP_".*,
    phys_addr: u32 align(1),
    length: u8 = 1, // in 16-byte paragraphs
    spec_rev: u8 = MP_SPEC_REV_1_4,
    checksum: u8 = 0,
    mp_feature_1: u8 = 0, // 0 => MP configuration table is present
    mp_feature_2: u8 = 0, // bit 7 = 0 => symmetric I/O / virtual wire mode
    mp_feature_3_5: [3]u8 = .{ 0, 0, 0 },
};

/// MP Configuration Table Header (44 bytes).
pub const MpConfigHeader = extern struct {
    signature: [4]u8 = "PCMP".*,
    base_table_length: u16 align(1),
    spec_rev: u8 = MP_SPEC_REV_1_4,
    checksum: u8 = 0,
    oem_id: [8]u8 = DEFAULT_OEM_ID,
    product_id: [12]u8 = DEFAULT_PRODUCT_ID,
    oem_table_ptr: u32 align(1) = 0,
    oem_table_size: u16 align(1) = 0,
    entry_count: u16 align(1),
    lapic_addr: u32 align(1) = DEFAULT_LAPIC_ADDR,
    ext_table_length: u16 align(1) = 0,
    ext_table_checksum: u8 = 0,
    reserved: u8 = 0,
};

/// MP Configuration Table Type 0: Processor Entry (20 bytes).
pub const MpProcEntry = extern struct {
    entry_type: u8 = MP_ENTRY_PROCESSOR,
    lapic_id: u8,
    lapic_version: u8 = DEFAULT_LAPIC_VERSION,
    cpu_flags: u8,
    cpu_signature: u32 align(1) = DEFAULT_CPU_SIGNATURE,
    feature_flags: u32 align(1) = DEFAULT_CPU_FEATURES,
    reserved: [8]u8 = @splat(0),
};

/// MP Configuration Table Type 1: Bus Entry (8 bytes).
pub const MpBusEntry = extern struct {
    entry_type: u8 = MP_ENTRY_BUS,
    bus_id: u8 = 0,
    bus_type: [6]u8 = BUS_TYPE_ISA,
};

/// MP Configuration Table Type 2: I/O APIC Entry (8 bytes).
pub const MpIoApicEntry = extern struct {
    entry_type: u8 = MP_ENTRY_IOAPIC,
    ioapic_id: u8 = 0,
    ioapic_version: u8 = DEFAULT_IOAPIC_VERSION,
    ioapic_flags: u8 = IOAPIC_FLAG_ENABLED,
    ioapic_addr: u32 align(1) = DEFAULT_IOAPIC_ADDR,
};

/// MP Configuration Table Type 3: I/O Interrupt Assignment Entry (8 bytes).
pub const MpIoIntEntry = extern struct {
    entry_type: u8 = MP_ENTRY_IO_INT,
    int_type: u8 = MP_INT_TYPE_INT,
    po_el_flags: u16 align(1) = 0,
    source_bus_id: u8 = 0,
    source_bus_irq: u8,
    dest_ioapic_id: u8 = 0,
    dest_ioapic_intin: u8,
};

/// MP Configuration Table Type 4: Local Interrupt Assignment Entry (8 bytes).
pub const MpLocalIntEntry = extern struct {
    entry_type: u8 = MP_ENTRY_LOCAL_INT,
    int_type: u8,
    po_el_flags: u16 align(1) = 0,
    source_bus_id: u8 = 0,
    source_bus_irq: u8 = 0,
    dest_lapic_id: u8 = LAPIC_DEST_ALL,
    dest_lapic_lintin: u8,
};

comptime {
    if (@sizeOf(MpFloatingPointer) != 16) @compileError("MpFloatingPointer must be 16 bytes");
    if (@sizeOf(MpConfigHeader) != 44) @compileError("MpConfigHeader must be 44 bytes");
    if (@sizeOf(MpProcEntry) != 20) @compileError("MpProcEntry must be 20 bytes");
    if (@sizeOf(MpBusEntry) != 8) @compileError("MpBusEntry must be 8 bytes");
    if (@sizeOf(MpIoApicEntry) != 8) @compileError("MpIoApicEntry must be 8 bytes");
    if (@sizeOf(MpIoIntEntry) != 8) @compileError("MpIoIntEntry must be 8 bytes");
    if (@sizeOf(MpLocalIntEntry) != 8) @compileError("MpLocalIntEntry must be 8 bytes");

    if (@alignOf(MpFloatingPointer) != 1) @compileError("MpFloatingPointer must be align(1)");
    if (@alignOf(MpConfigHeader) != 1) @compileError("MpConfigHeader must be align(1)");
    if (@alignOf(MpProcEntry) != 1) @compileError("MpProcEntry must be align(1)");
    if (@alignOf(MpBusEntry) != 1) @compileError("MpBusEntry must be align(1)");
    if (@alignOf(MpIoApicEntry) != 1) @compileError("MpIoApicEntry must be align(1)");
    if (@alignOf(MpIoIntEntry) != 1) @compileError("MpIoIntEntry must be align(1)");
    if (@alignOf(MpLocalIntEntry) != 1) @compileError("MpLocalIntEntry must be align(1)");

    if (@offsetOf(MpFloatingPointer, "phys_addr") != 4) @compileError("MpFloatingPointer.phys_addr offset mismatch");
    if (@offsetOf(MpFloatingPointer, "length") != 8) @compileError("MpFloatingPointer.length offset mismatch");
    if (@offsetOf(MpFloatingPointer, "spec_rev") != 9) @compileError("MpFloatingPointer.spec_rev offset mismatch");
    if (@offsetOf(MpFloatingPointer, "checksum") != 10) @compileError("MpFloatingPointer.checksum offset mismatch");
    if (@offsetOf(MpFloatingPointer, "mp_feature_1") != 11) @compileError("MpFloatingPointer.mp_feature_1 offset mismatch");
    if (@offsetOf(MpFloatingPointer, "mp_feature_2") != 12) @compileError("MpFloatingPointer.mp_feature_2 offset mismatch");

    if (@offsetOf(MpConfigHeader, "base_table_length") != 4) @compileError("MpConfigHeader.base_table_length offset mismatch");
    if (@offsetOf(MpConfigHeader, "spec_rev") != 6) @compileError("MpConfigHeader.spec_rev offset mismatch");
    if (@offsetOf(MpConfigHeader, "checksum") != 7) @compileError("MpConfigHeader.checksum offset mismatch");
    if (@offsetOf(MpConfigHeader, "entry_count") != 34) @compileError("MpConfigHeader.entry_count offset mismatch");
    if (@offsetOf(MpConfigHeader, "lapic_addr") != 36) @compileError("MpConfigHeader.lapic_addr offset mismatch");
}

pub const IoIntConfig = struct {
    int_type: u8 = MP_INT_TYPE_INT,
    po_el_flags: u16 = 0,
    source_bus_id: u8 = 0,
    source_bus_irq: u8,
    dest_ioapic_intin: u8,
};

/// Default identity-mapped ISA IRQs 0..15, covering COM1 (IRQ 4) and
/// VirtIO MMIO devices (IRQ 5 balloon, IRQ 6 blk, IRQ 7 rng, IRQ 8 net).
pub const DEFAULT_IO_INT_ENTRIES = [_]IoIntConfig{
    .{ .source_bus_irq = 0, .dest_ioapic_intin = 0 },
    .{ .source_bus_irq = 1, .dest_ioapic_intin = 1 },
    .{ .source_bus_irq = 2, .dest_ioapic_intin = 2 },
    .{ .source_bus_irq = 3, .dest_ioapic_intin = 3 },
    .{ .source_bus_irq = COM1_IRQ, .dest_ioapic_intin = COM1_IRQ },
    .{ .source_bus_irq = VIRTIO_BALLOON_IRQ, .dest_ioapic_intin = VIRTIO_BALLOON_IRQ },
    .{ .source_bus_irq = VIRTIO_BLK_IRQ, .dest_ioapic_intin = VIRTIO_BLK_IRQ },
    .{ .source_bus_irq = VIRTIO_RNG_IRQ, .dest_ioapic_intin = VIRTIO_RNG_IRQ },
    .{ .source_bus_irq = VIRTIO_NET_IRQ, .dest_ioapic_intin = VIRTIO_NET_IRQ },
    .{ .source_bus_irq = 9, .dest_ioapic_intin = 9 },
    .{ .source_bus_irq = 10, .dest_ioapic_intin = 10 },
    .{ .source_bus_irq = 11, .dest_ioapic_intin = 11 },
    .{ .source_bus_irq = 12, .dest_ioapic_intin = 12 },
    .{ .source_bus_irq = 13, .dest_ioapic_intin = 13 },
    .{ .source_bus_irq = 14, .dest_ioapic_intin = 14 },
    .{ .source_bus_irq = 15, .dest_ioapic_intin = 15 },
};

pub const MpConfig = struct {
    /// Guest physical address for `_MP_` (must be 16-byte aligned and fit in u32).
    base_addr: u64 = DEFAULT_MP_BASE,
    /// Number of vCPUs (1..255). CPU 0 gets the BSP bit; APIC IDs are `0..cpu_count-1`.
    cpu_count: u32 = 1,
    /// Local APIC MMIO base address.
    lapic_addr: u32 = DEFAULT_LAPIC_ADDR,
    /// I/O APIC MMIO base address.
    ioapic_addr: u32 = DEFAULT_IOAPIC_ADDR,
    /// I/O APIC ID.
    ioapic_id: u8 = 0,
    /// I/O interrupt assignment entries (defaults to ISA IRQs 0..15 identity mapped).
    io_int_entries: []const IoIntConfig = &DEFAULT_IO_INT_ENTRIES,
};

pub const MpLayout = struct {
    floating_ptr_addr: u64,
    config_table_addr: u64,
    config_table_len: usize,
    entry_count: u16,
    /// Byte offsets relative to `config_table_addr`.
    proc_entries_offset: usize,
    bus_entry_offset: usize,
    ioapic_entry_offset: usize,
    io_int_entries_offset: usize,
    local_int_entries_offset: usize,
};

pub const MpError = error{
    InvalidCpuCount,
    UnalignedBase,
    BufferTooSmall,
    AddressOverflow,
};

/// Computes the 8-bit checksum byte such that `sum(bytes) + checksum(bytes) == 0 (mod 256)`.
/// The checksum field inside `bytes` must be 0 when computing it.
pub fn checksum(bytes: []const u8) u8 {
    var sum: u8 = 0;
    for (bytes) |b| {
        sum +%= b;
    }
    return 0 -% sum;
}

/// Returns true iff all bytes in `bytes` sum to 0 mod 256.
pub fn verifyChecksum(bytes: []const u8) bool {
    var sum: u8 = 0;
    for (bytes) |b| {
        sum +%= b;
    }
    return sum == 0;
}

fn checkedSlice(guest_mem: []u8, addr: u64, len: usize) MpError![]u8 {
    const start = std.math.cast(usize, addr) orelse return error.AddressOverflow;
    const end = std.math.add(usize, start, len) catch return error.AddressOverflow;
    if (end > guest_mem.len) return error.BufferTooSmall;
    return guest_mem[start..end];
}

/// Writes an Intel MP Spec v1.4 floating pointer (`_MP_`) followed immediately
/// (16-byte aligned) by the MP Configuration Table (`PCMP`) into `guest_mem`.
pub fn writeMpTable(guest_mem: []u8, cfg: MpConfig) MpError!MpLayout {
    if (cfg.cpu_count == 0 or cfg.cpu_count > MAX_CPUS) {
        return error.InvalidCpuCount;
    }
    if (cfg.base_addr & 0xF != 0) {
        return error.UnalignedBase;
    }

    const fp_size: usize = @sizeOf(MpFloatingPointer);
    const config_table_addr = std.math.add(u64, cfg.base_addr, fp_size) catch return error.AddressOverflow;
    const config_table_phys32 = std.math.cast(u32, config_table_addr) orelse return error.AddressOverflow;

    // Entry counts: cpu_count processors + 1 ISA bus + 1 I/O APIC + io_int_entries + 2 LINT.
    const total_entries = std.math.add(
        usize,
        @as(usize, @intCast(cfg.cpu_count)) + 4,
        cfg.io_int_entries.len,
    ) catch return error.AddressOverflow;
    const entry_count = std.math.cast(u16, total_entries) orelse return error.AddressOverflow;

    const proc_bytes = std.math.mul(usize, @intCast(cfg.cpu_count), @sizeOf(MpProcEntry)) catch return error.AddressOverflow;
    const io_int_bytes = std.math.mul(usize, cfg.io_int_entries.len, @sizeOf(MpIoIntEntry)) catch return error.AddressOverflow;
    const fixed_entries_bytes = @sizeOf(MpBusEntry) + @sizeOf(MpIoApicEntry) + 2 * @sizeOf(MpLocalIntEntry);
    const config_len = std.math.add(
        usize,
        @sizeOf(MpConfigHeader) + fixed_entries_bytes,
        std.math.add(usize, proc_bytes, io_int_bytes) catch return error.AddressOverflow,
    ) catch return error.AddressOverflow;
    const config_len_u16 = std.math.cast(u16, config_len) orelse return error.AddressOverflow;

    const fp_buf = try checkedSlice(guest_mem, cfg.base_addr, fp_size);
    const cfg_buf = try checkedSlice(guest_mem, config_table_addr, config_len);

    // 1. Write MP Configuration Table (`PCMP`).
    @memset(cfg_buf, 0);
    const hdr: MpConfigHeader = .{
        .base_table_length = config_len_u16,
        .entry_count = entry_count,
        .lapic_addr = cfg.lapic_addr,
    };
    @memcpy(cfg_buf[0..@sizeOf(MpConfigHeader)], std.mem.asBytes(&hdr));

    var cursor: usize = @sizeOf(MpConfigHeader);
    const proc_entries_offset = cursor;

    var cpu: u32 = 0;
    while (cpu < cfg.cpu_count) : (cpu += 1) {
        const flags: u8 = PROC_FLAG_ENABLED | (if (cpu == 0) PROC_FLAG_BSP else 0);
        const proc: MpProcEntry = .{
            .lapic_id = @intCast(cpu),
            .cpu_flags = flags,
        };
        @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpProcEntry)], std.mem.asBytes(&proc));
        cursor += @sizeOf(MpProcEntry);
    }

    const bus_entry_offset = cursor;
    const bus: MpBusEntry = .{
        .bus_id = 0,
        .bus_type = BUS_TYPE_ISA,
    };
    @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpBusEntry)], std.mem.asBytes(&bus));
    cursor += @sizeOf(MpBusEntry);

    const ioapic_entry_offset = cursor;
    const ioapic: MpIoApicEntry = .{
        .ioapic_id = cfg.ioapic_id,
        .ioapic_addr = cfg.ioapic_addr,
    };
    @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpIoApicEntry)], std.mem.asBytes(&ioapic));
    cursor += @sizeOf(MpIoApicEntry);

    const io_int_entries_offset = cursor;
    for (cfg.io_int_entries) |item| {
        const io_int: MpIoIntEntry = .{
            .int_type = item.int_type,
            .po_el_flags = item.po_el_flags,
            .source_bus_id = item.source_bus_id,
            .source_bus_irq = item.source_bus_irq,
            .dest_ioapic_id = cfg.ioapic_id,
            .dest_ioapic_intin = item.dest_ioapic_intin,
        };
        @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpIoIntEntry)], std.mem.asBytes(&io_int));
        cursor += @sizeOf(MpIoIntEntry);
    }

    const local_int_entries_offset = cursor;
    const lint0: MpLocalIntEntry = .{
        .int_type = MP_INT_TYPE_EXTINT,
        .dest_lapic_id = LAPIC_DEST_ALL,
        .dest_lapic_lintin = 0,
    };
    @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpLocalIntEntry)], std.mem.asBytes(&lint0));
    cursor += @sizeOf(MpLocalIntEntry);

    const lint1: MpLocalIntEntry = .{
        .int_type = MP_INT_TYPE_NMI,
        .dest_lapic_id = LAPIC_DEST_ALL,
        .dest_lapic_lintin = 1,
    };
    @memcpy(cfg_buf[cursor .. cursor + @sizeOf(MpLocalIntEntry)], std.mem.asBytes(&lint1));
    cursor += @sizeOf(MpLocalIntEntry);

    std.debug.assert(cursor == config_len);
    cfg_buf[@offsetOf(MpConfigHeader, "checksum")] = checksum(cfg_buf);

    // 2. Write MP Floating Pointer (`_MP_`).
    @memset(fp_buf, 0);
    const fp: MpFloatingPointer = .{
        .phys_addr = config_table_phys32,
    };
    @memcpy(fp_buf[0..fp_size], std.mem.asBytes(&fp));
    fp_buf[@offsetOf(MpFloatingPointer, "checksum")] = checksum(fp_buf);

    return .{
        .floating_ptr_addr = cfg.base_addr,
        .config_table_addr = config_table_addr,
        .config_table_len = config_len,
        .entry_count = entry_count,
        .proc_entries_offset = proc_entries_offset,
        .bus_entry_offset = bus_entry_offset,
        .ioapic_entry_offset = ioapic_entry_offset,
        .io_int_entries_offset = io_int_entries_offset,
        .local_int_entries_offset = local_int_entries_offset,
    };
}

test "MP struct sizes and field offsets match Intel MP Spec v1.4" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(MpFloatingPointer));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(MpConfigHeader));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(MpProcEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MpBusEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MpIoApicEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MpIoIntEntry));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MpLocalIntEntry));
}

test "writeMpTable writes valid _MP_ -> PCMP table with checksums and exact offsets" {
    const mem_size = 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0xCC);

    const cpu_count: u32 = 4;
    const layout = try writeMpTable(mem, .{
        .cpu_count = cpu_count,
    });

    try std.testing.expectEqual(DEFAULT_MP_BASE, layout.floating_ptr_addr);
    try std.testing.expectEqual(DEFAULT_MP_BASE + 16, layout.config_table_addr);

    // Expected: 4 CPUs + 1 bus + 1 I/O APIC + 16 ISA IRQs + 2 LINT = 24 entries.
    const expected_entries: u16 = 4 + 1 + 1 + 16 + 2;
    const expected_len: usize = 44 + 4 * 20 + 8 + 8 + 16 * 8 + 2 * 8;
    try std.testing.expectEqual(expected_entries, layout.entry_count);
    try std.testing.expectEqual(expected_len, layout.config_table_len);

    // Verify exact entry offsets relative to config table start.
    try std.testing.expectEqual(@as(usize, 44), layout.proc_entries_offset);
    try std.testing.expectEqual(@as(usize, 44 + 4 * 20), layout.bus_entry_offset);
    try std.testing.expectEqual(@as(usize, 44 + 4 * 20 + 8), layout.ioapic_entry_offset);
    try std.testing.expectEqual(@as(usize, 44 + 4 * 20 + 8 + 8), layout.io_int_entries_offset);
    try std.testing.expectEqual(@as(usize, 44 + 4 * 20 + 8 + 8 + 16 * 8), layout.local_int_entries_offset);

    // Verify floating pointer (`_MP_`).
    const fp = mem[@intCast(layout.floating_ptr_addr)..][0..16];
    try std.testing.expectEqualStrings("_MP_", fp[0..4]);
    try std.testing.expectEqual(
        @as(u32, @intCast(layout.config_table_addr)),
        std.mem.readInt(u32, fp[4..8], .little),
    );
    try std.testing.expectEqual(@as(u8, 1), fp[8]);
    try std.testing.expectEqual(MP_SPEC_REV_1_4, fp[9]);
    try std.testing.expectEqual(@as(u8, 0), fp[11]);
    try std.testing.expectEqual(@as(u8, 0), fp[12]);
    try std.testing.expect(verifyChecksum(fp));

    // Verify MP Configuration Table header (`PCMP`).
    const cfg = mem[@intCast(layout.config_table_addr)..][0..layout.config_table_len];
    try std.testing.expectEqualStrings("PCMP", cfg[0..4]);
    try std.testing.expectEqual(@as(u16, @intCast(expected_len)), std.mem.readInt(u16, cfg[4..6], .little));
    try std.testing.expectEqual(MP_SPEC_REV_1_4, cfg[6]);
    try std.testing.expectEqualStrings(&DEFAULT_OEM_ID, cfg[8..16]);
    try std.testing.expectEqualStrings(&DEFAULT_PRODUCT_ID, cfg[16..28]);
    try std.testing.expectEqual(expected_entries, std.mem.readInt(u16, cfg[34..36], .little));
    try std.testing.expectEqual(DEFAULT_LAPIC_ADDR, std.mem.readInt(u32, cfg[36..40], .little));
    try std.testing.expect(verifyChecksum(cfg));

    // Verify Processor entries (CPU 0 has BSP flag, others enabled only).
    var i: u8 = 0;
    while (i < cpu_count) : (i += 1) {
        const p = cfg[layout.proc_entries_offset + @as(usize, i) * 20 ..][0..20];
        try std.testing.expectEqual(MP_ENTRY_PROCESSOR, p[0]);
        try std.testing.expectEqual(i, p[1]);
        try std.testing.expectEqual(DEFAULT_LAPIC_VERSION, p[2]);
        const expected_flags: u8 = PROC_FLAG_ENABLED | (if (i == 0) PROC_FLAG_BSP else 0);
        try std.testing.expectEqual(expected_flags, p[3]);
    }

    // Verify ISA Bus 0 entry.
    const b = cfg[layout.bus_entry_offset..][0..8];
    try std.testing.expectEqual(MP_ENTRY_BUS, b[0]);
    try std.testing.expectEqual(@as(u8, 0), b[1]);
    try std.testing.expectEqualStrings("ISA   ", b[2..8]);

    // Verify I/O APIC entry.
    const ioa = cfg[layout.ioapic_entry_offset..][0..8];
    try std.testing.expectEqual(MP_ENTRY_IOAPIC, ioa[0]);
    try std.testing.expectEqual(@as(u8, 0), ioa[1]);
    try std.testing.expectEqual(DEFAULT_IOAPIC_VERSION, ioa[2]);
    try std.testing.expectEqual(IOAPIC_FLAG_ENABLED, ioa[3]);
    try std.testing.expectEqual(DEFAULT_IOAPIC_ADDR, std.mem.readInt(u32, ioa[4..8], .little));

    // Verify I/O interrupt entries (identity mapped, explicitly checking COM1 IRQ 4 & VirtIO IRQ 5..8).
    var irq: usize = 0;
    while (irq < 16) : (irq += 1) {
        const e = cfg[layout.io_int_entries_offset + irq * 8 ..][0..8];
        try std.testing.expectEqual(MP_ENTRY_IO_INT, e[0]);
        try std.testing.expectEqual(MP_INT_TYPE_INT, e[1]);
        try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, e[2..4], .little));
        try std.testing.expectEqual(@as(u8, 0), e[4]);
        try std.testing.expectEqual(@as(u8, @intCast(irq)), e[5]);
        try std.testing.expectEqual(@as(u8, 0), e[6]);
        try std.testing.expectEqual(@as(u8, @intCast(irq)), e[7]);
    }

    // Verify LINT0 (ExtINT) and LINT1 (NMI).
    const l0 = cfg[layout.local_int_entries_offset..][0..8];
    try std.testing.expectEqual(MP_ENTRY_LOCAL_INT, l0[0]);
    try std.testing.expectEqual(MP_INT_TYPE_EXTINT, l0[1]);
    try std.testing.expectEqual(LAPIC_DEST_ALL, l0[6]);
    try std.testing.expectEqual(@as(u8, 0), l0[7]);

    const l1 = cfg[layout.local_int_entries_offset + 8 ..][0..8];
    try std.testing.expectEqual(MP_ENTRY_LOCAL_INT, l1[0]);
    try std.testing.expectEqual(MP_INT_TYPE_NMI, l1[1]);
    try std.testing.expectEqual(LAPIC_DEST_ALL, l1[6]);
    try std.testing.expectEqual(@as(u8, 1), l1[7]);
}

test "writeMpTable validates cpu_count, alignment, overflow, and buffer bounds" {
    var mem: [1024]u8 = undefined;

    try std.testing.expectError(error.InvalidCpuCount, writeMpTable(&mem, .{ .base_addr = 0, .cpu_count = 0 }));
    try std.testing.expectError(error.InvalidCpuCount, writeMpTable(&mem, .{ .base_addr = 0, .cpu_count = 256 }));
    try std.testing.expectError(error.UnalignedBase, writeMpTable(&mem, .{ .base_addr = 8, .cpu_count = 1 }));
    try std.testing.expectError(error.AddressOverflow, writeMpTable(&mem, .{
        .base_addr = @as(u64, std.math.maxInt(u32)) + 1,
        .cpu_count = 1,
    }));

    // 1 CPU + defaults needs 16 + 44 + 20 + 8 + 8 + 128 + 16 = 240 bytes.
    var tiny: [239]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, writeMpTable(&tiny, .{ .base_addr = 0, .cpu_count = 1 }));

    var exact: [240]u8 = undefined;
    const layout = try writeMpTable(&exact, .{ .base_addr = 0, .cpu_count = 1 });
    try std.testing.expect(verifyChecksum(exact[0..16]));
    try std.testing.expect(verifyChecksum(exact[16..240]));
    try std.testing.expectEqual(@as(usize, 224), layout.config_table_len);
}

test "writeMpTable supports max 255 CPUs" {
    const needed = 16 + 44 + 255 * 20 + 8 + 8 + 16 * 8 + 2 * 8;
    const mem = try std.testing.allocator.alloc(u8, needed);
    defer std.testing.allocator.free(mem);

    const layout = try writeMpTable(mem, .{
        .base_addr = 0,
        .cpu_count = MAX_CPUS,
    });
    try std.testing.expectEqual(@as(u16, 255 + 1 + 1 + 16 + 2), layout.entry_count);
    try std.testing.expect(verifyChecksum(mem[0..16]));
    try std.testing.expect(verifyChecksum(mem[16..needed]));

    const last_proc = mem[16 + layout.proc_entries_offset + 254 * 20 ..][0..20];
    try std.testing.expectEqual(@as(u8, 254), last_proc[1]);
    try std.testing.expectEqual(PROC_FLAG_ENABLED, last_proc[3]);
}
