//! Minimal, spec-compliant x86_64 ACPI tables written into guest RAM.
//! Generates `RSDP` v2 -> `XSDT` -> `FADT` (+ `DSDT` with `\_S5_`) + `MADT` + `HPET`
//! so kernels such as Duke and Linux can discover LAPICs, I/O APIC, IRQ overrides,
//! HPET MMIO, and ACPI S5 soft-off (`poweroff -f`).

const std = @import("std");

/// Default physical placement inside the conventional BIOS/ACPI ROM area
/// `[0x000E_0000, 0x0010_0000)` (already marked reserved in E820).
pub const DEFAULT_ACPI_BASE: u64 = 0x000E_0000;
pub const DEFAULT_LAPIC_ADDR: u32 = 0xFEE0_0000;
pub const DEFAULT_IOAPIC_ADDR: u32 = 0xFEC0_0000;
pub const DEFAULT_HPET_ADDR: u64 = 0xFED0_0000;
pub const DEFAULT_HPET_MIN_TICK: u16 = 0x0080;

/// Default HPET event timer block ID:
/// - Hardware Rev ID: 0x01 (bits 7:0)
/// - Comparator count - 1: 2 => 3 comparators (bits 12:8)
/// - Counter size cap: 1 => 64-bit main counter (bit 13)
/// - Legacy replacement IRQ routing capable: 1 (bit 15)
/// - PCI Vendor ID: 0x8086 (bits 31:16)
pub const DEFAULT_HPET_BLOCK_ID: u32 = 0x8086_A201;

pub const MADT_FLAG_PCAT_COMPAT: u32 = 1 << 0;
pub const LAPIC_FLAG_ENABLED: u32 = 1 << 0;

pub const MADT_ENTRY_LAPIC: u8 = 0;
pub const MADT_ENTRY_IOAPIC: u8 = 1;
pub const MADT_ENTRY_INTERRUPT_OVERRIDE: u8 = 2;

pub const GAS_SPACE_SYSTEM_MEMORY: u8 = 0;
pub const GAS_SPACE_SYSTEM_IO: u8 = 1;

/// PM1a Control Register I/O port for ACPI S5 poweroff (`poweroff -f`).
pub const PM1A_CNT_PORT: u16 = 0x604;
/// PM1a_CNT SLP_EN bit (bit 13): triggers entry into the sleep state selected by SLP_TYP.
pub const PM1A_SLP_EN: u16 = 1 << 13;
/// S5 (soft-off) sleep type value encoded in the `\_S5_` DSDT package.
pub const PM1A_SLP_TYP_S5: u8 = 5;

/// Standard x86 ACPI System Control Interrupt (SCI) IRQ line.
pub const DEFAULT_SCI_INT: u16 = 9;

// FADT Fixed Feature Flags (ACPI 2.0 Table 5-35).
pub const FADT_FLAG_PWR_BUTTON: u32 = 1 << 4;
pub const FADT_FLAG_SLP_BUTTON: u32 = 1 << 5;
pub const FADT_FLAG_FIX_RTC: u32 = 1 << 6;
pub const DEFAULT_FADT_FLAGS: u32 = FADT_FLAG_PWR_BUTTON | FADT_FLAG_SLP_BUTTON | FADT_FLAG_FIX_RTC;

/// Minimal AML defining `\_S5_ = Package(4) { 5, 5, 0, 0 }` for ACPI S5 soft-off.
pub const DSDT_S5_AML = [_]u8{
    0x08, '_', 'S', '5', '_', // NameOp "\_S5_"
    0x12, // PackageOp
    0x0A, // PkgLength = 10 bytes (includes this length byte)
    0x04, // NumElements = 4
    0x0A, 0x05, // BytePrefix, SLP_TYPa = 5
    0x0A, 0x05, // BytePrefix, SLP_TYPb = 5
    0x0A, 0x00, // BytePrefix, reserved = 0
    0x0A, 0x00, // BytePrefix, reserved = 0
};

pub const DEFAULT_OEM_ID: [6]u8 = "BALLON".*;
pub const DEFAULT_OEM_TABLE_ID: [8]u8 = "BALLOON ".*;
pub const DEFAULT_CREATOR_ID: [4]u8 = "BLN ".*;

/// Root System Description Pointer (ACPI 2.0+ / RSDP v2), 36 bytes.
pub const Rsdp = extern struct {
    signature: [8]u8 = "RSD PTR ".*,
    checksum: u8 = 0,
    oem_id: [6]u8 = DEFAULT_OEM_ID,
    revision: u8 = 2,
    rsdt_address: u32 align(1) = 0,
    length: u32 align(1) = @sizeOf(Rsdp),
    xsdt_address: u64 align(1) = 0,
    extended_checksum: u8 = 0,
    reserved: [3]u8 = .{ 0, 0, 0 },
};

/// Standard ACPI System Description Table Header, 36 bytes.
pub const SdtHeader = extern struct {
    signature: [4]u8,
    length: u32 align(1),
    revision: u8,
    checksum: u8 = 0,
    oem_id: [6]u8 = DEFAULT_OEM_ID,
    oem_table_id: [8]u8 = DEFAULT_OEM_TABLE_ID,
    oem_revision: u32 align(1) = 1,
    creator_id: [4]u8 = DEFAULT_CREATOR_ID,
    creator_revision: u32 align(1) = 1,
};

/// MADT fixed header following `SdtHeader` (8 bytes).
pub const MadtHeader = extern struct {
    sdt: SdtHeader,
    local_apic_address: u32 align(1),
    flags: u32 align(1),
};

/// MADT Type 0: Processor Local APIC entry (8 bytes).
pub const MadtLocalApic = extern struct {
    entry_type: u8 = MADT_ENTRY_LAPIC,
    length: u8 = @sizeOf(MadtLocalApic),
    acpi_processor_uid: u8,
    apic_id: u8,
    flags: u32 align(1) = LAPIC_FLAG_ENABLED,
};

/// MADT Type 1: I/O APIC entry (12 bytes).
pub const MadtIoApic = extern struct {
    entry_type: u8 = MADT_ENTRY_IOAPIC,
    length: u8 = @sizeOf(MadtIoApic),
    io_apic_id: u8,
    reserved: u8 = 0,
    io_apic_address: u32 align(1),
    global_system_interrupt_base: u32 align(1) = 0,
};

/// MADT Type 2: Interrupt Source Override entry (10 bytes).
pub const MadtInterruptOverride = extern struct {
    entry_type: u8 = MADT_ENTRY_INTERRUPT_OVERRIDE,
    length: u8 = @sizeOf(MadtInterruptOverride),
    bus: u8 = 0, // 0 = ISA
    source: u8,
    global_system_interrupt: u32 align(1),
    flags: u16 align(1) = 0,
};

/// ACPI Generic Address Structure (12 bytes).
pub const GenericAddress = extern struct {
    address_space_id: u8 = GAS_SPACE_SYSTEM_MEMORY,
    register_bit_width: u8 = 64,
    register_bit_offset: u8 = 0,
    access_size: u8 = 0,
    address: u64 align(1),
};

/// IA-PC HPET ACPI Table (56 bytes).
pub const HpetTable = extern struct {
    sdt: SdtHeader,
    event_timer_block_id: u32 align(1),
    base_address: GenericAddress align(1),
    hpet_number: u8 = 0,
    minimum_tick: u16 align(1) = DEFAULT_HPET_MIN_TICK,
    page_protection: u8 = 0,
};

/// ACPI 2.0/3.0 Fixed ACPI Description Table (`"FACP"`, revision 3, 244 bytes).
pub const Fadt = extern struct {
    sdt: SdtHeader,
    firmware_ctrl: u32 align(1) = 0,
    dsdt: u32 align(1) = 0,
    reserved0: u8 = 0,
    preferred_pm_profile: u8 = 0,
    sci_int: u16 align(1) = DEFAULT_SCI_INT,
    smi_cmd: u32 align(1) = 0,
    acpi_enable: u8 = 0,
    acpi_disable: u8 = 0,
    s4bios_req: u8 = 0,
    pstate_cnt: u8 = 0,
    pm1a_evt_blk: u32 align(1) = 0,
    pm1b_evt_blk: u32 align(1) = 0,
    pm1a_cnt_blk: u32 align(1) = 0,
    pm1b_cnt_blk: u32 align(1) = 0,
    pm2_cnt_blk: u32 align(1) = 0,
    pm_tmr_blk: u32 align(1) = 0,
    gpe0_blk: u32 align(1) = 0,
    gpe1_blk: u32 align(1) = 0,
    pm1_evt_len: u8 = 0,
    pm1_cnt_len: u8 = 0,
    pm2_cnt_len: u8 = 0,
    pm_tmr_len: u8 = 0,
    gpe0_blk_len: u8 = 0,
    gpe1_blk_len: u8 = 0,
    gpe1_base: u8 = 0,
    cst_cnt: u8 = 0,
    p_lvl2_lat: u16 align(1) = 0,
    p_lvl3_lat: u16 align(1) = 0,
    flush_size: u16 align(1) = 0,
    flush_stride: u16 align(1) = 0,
    duty_offset: u8 = 0,
    duty_width: u8 = 0,
    day_alrm: u8 = 0,
    mon_alrm: u8 = 0,
    century: u8 = 0,
    iapc_boot_arch: u16 align(1) = 0,
    reserved1: u8 = 0,
    flags: u32 align(1) = 0,
    reset_reg: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    reset_value: u8 = 0,
    reserved2: [3]u8 = .{ 0, 0, 0 },
    x_firmware_ctrl: u64 align(1) = 0,
    x_dsdt: u64 align(1) = 0,
    x_pm1a_evt_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_pm1b_evt_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_pm1a_cnt_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_pm1b_cnt_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_pm2_cnt_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_pm_tmr_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_gpe0_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
    x_gpe1_blk: GenericAddress align(1) = .{ .address_space_id = 0, .register_bit_width = 0, .address = 0 },
};

comptime {
    if (@sizeOf(Rsdp) != 36) @compileError("Rsdp must be 36 bytes");
    if (@sizeOf(SdtHeader) != 36) @compileError("SdtHeader must be 36 bytes");
    if (@sizeOf(MadtHeader) != 44) @compileError("MadtHeader must be 44 bytes");
    if (@sizeOf(MadtLocalApic) != 8) @compileError("MadtLocalApic must be 8 bytes");
    if (@sizeOf(MadtIoApic) != 12) @compileError("MadtIoApic must be 12 bytes");
    if (@sizeOf(MadtInterruptOverride) != 10) @compileError("MadtInterruptOverride must be 10 bytes");
    if (@sizeOf(GenericAddress) != 12) @compileError("GenericAddress must be 12 bytes");
    if (@sizeOf(HpetTable) != 56) @compileError("HpetTable must be 56 bytes");
    if (@sizeOf(Fadt) != 244) @compileError("Fadt must be 244 bytes");

    if (@offsetOf(Rsdp, "checksum") != 8) @compileError("Rsdp.checksum offset mismatch");
    if (@offsetOf(Rsdp, "revision") != 15) @compileError("Rsdp.revision offset mismatch");
    if (@offsetOf(Rsdp, "length") != 20) @compileError("Rsdp.length offset mismatch");
    if (@offsetOf(Rsdp, "xsdt_address") != 24) @compileError("Rsdp.xsdt_address offset mismatch");
    if (@offsetOf(Rsdp, "extended_checksum") != 32) @compileError("Rsdp.extended_checksum offset mismatch");

    if (@offsetOf(SdtHeader, "length") != 4) @compileError("SdtHeader.length offset mismatch");
    if (@offsetOf(SdtHeader, "revision") != 8) @compileError("SdtHeader.revision offset mismatch");
    if (@offsetOf(SdtHeader, "checksum") != 9) @compileError("SdtHeader.checksum offset mismatch");

    if (@offsetOf(MadtHeader, "local_apic_address") != 36) @compileError("MadtHeader.local_apic_address offset mismatch");
    if (@offsetOf(MadtHeader, "flags") != 40) @compileError("MadtHeader.flags offset mismatch");

    if (@offsetOf(HpetTable, "event_timer_block_id") != 36) @compileError("HpetTable.event_timer_block_id offset mismatch");
    if (@offsetOf(HpetTable, "base_address") != 40) @compileError("HpetTable.base_address offset mismatch");
    if (@offsetOf(HpetTable, "hpet_number") != 52) @compileError("HpetTable.hpet_number offset mismatch");
    if (@offsetOf(HpetTable, "minimum_tick") != 53) @compileError("HpetTable.minimum_tick offset mismatch");
    if (@offsetOf(HpetTable, "page_protection") != 55) @compileError("HpetTable.page_protection offset mismatch");

    if (@offsetOf(Fadt, "firmware_ctrl") != 36) @compileError("Fadt.firmware_ctrl offset mismatch");
    if (@offsetOf(Fadt, "dsdt") != 40) @compileError("Fadt.dsdt offset mismatch");
    if (@offsetOf(Fadt, "sci_int") != 46) @compileError("Fadt.sci_int offset mismatch");
    if (@offsetOf(Fadt, "pm1a_cnt_blk") != 64) @compileError("Fadt.pm1a_cnt_blk offset mismatch");
    if (@offsetOf(Fadt, "pm1_cnt_len") != 89) @compileError("Fadt.pm1_cnt_len offset mismatch");
    if (@offsetOf(Fadt, "flags") != 112) @compileError("Fadt.flags offset mismatch");
    if (@offsetOf(Fadt, "x_firmware_ctrl") != 132) @compileError("Fadt.x_firmware_ctrl offset mismatch");
    if (@offsetOf(Fadt, "x_dsdt") != 140) @compileError("Fadt.x_dsdt offset mismatch");
    if (@offsetOf(Fadt, "x_pm1a_cnt_blk") != 172) @compileError("Fadt.x_pm1a_cnt_blk offset mismatch");
}

pub const IrqOverride = struct {
    bus: u8 = 0, // 0 = ISA
    source: u8,
    gsi: u32,
    flags: u16 = 0,
};

pub const DEFAULT_IRQ_OVERRIDES = [_]IrqOverride{
    .{ .bus = 0, .source = 0, .gsi = 2, .flags = 0 },
};

pub const AcpiConfig = struct {
    /// Guest physical address where `RSDP` is placed (subsequent tables follow 16-byte aligned).
    base_addr: u64 = DEFAULT_ACPI_BASE,
    /// Number of vCPUs to emit MADT Processor Local APIC entries for (1..255).
    cpu_count: u32 = 1,
    /// Local APIC MMIO base address.
    local_apic_addr: u32 = DEFAULT_LAPIC_ADDR,
    /// MADT flags (bit 0 = PCAT_COMPAT).
    madt_flags: u32 = MADT_FLAG_PCAT_COMPAT,
    /// I/O APIC MMIO base address.
    io_apic_addr: u32 = DEFAULT_IOAPIC_ADDR,
    /// I/O APIC ID.
    io_apic_id: u8 = 0,
    /// I/O APIC Global System Interrupt base.
    io_apic_gsi_base: u32 = 0,
    /// Optional MADT Interrupt Source Override entries (defaults to IRQ 0 -> GSI 2).
    irq_overrides: []const IrqOverride = &DEFAULT_IRQ_OVERRIDES,
    /// HPET MMIO base address.
    hpet_mmio_addr: u64 = DEFAULT_HPET_ADDR,
    /// HPET Event Timer Block ID (hardware rev, comparator count, 64-bit cap, legacy cap, vendor ID).
    hpet_block_id: u32 = DEFAULT_HPET_BLOCK_ID,
    /// HPET minimum clock tick in periodic mode.
    hpet_min_tick: u16 = DEFAULT_HPET_MIN_TICK,
    /// HPET sequence number.
    hpet_number: u8 = 0,
    /// HPET page protection and OEM attribute byte.
    hpet_page_protection: u8 = 0,
};

pub const AcpiLayout = struct {
    rsdp_addr: u64,
    xsdt_addr: u64,
    fadt_addr: u64,
    dsdt_addr: u64,
    madt_addr: u64,
    hpet_addr: u64,
    total_size: u64,
};

/// Returns true when a guest I/O write targets `PM1A_CNT_PORT` with `PM1A_SLP_EN` set.
pub fn isPowerOffWrite(port: u16, data: []const u8) bool {
    if (port != PM1A_CNT_PORT or data.len < 2) return false;
    const val = std.mem.readInt(u16, data[0..2], .little);
    return (val & PM1A_SLP_EN) != 0;
}

pub const AcpiError = error{
    InvalidCpuCount,
    BufferTooSmall,
    AddressOverflow,
    UnalignedBase,
};

/// Returns the ACPI checksum byte such that `sum(bytes) + checksum(bytes) == 0 (mod 256)`.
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

fn checkedSlice(guest_mem: []u8, addr: u64, len: usize) AcpiError![]u8 {
    const start = std.math.cast(usize, addr) orelse return error.AddressOverflow;
    const end = std.math.add(usize, start, len) catch return error.AddressOverflow;
    if (end > guest_mem.len) return error.BufferTooSmall;
    return guest_mem[start..end];
}

fn checkedAlignUp(addr: u64, alignment: u64) AcpiError!u64 {
    const mask = alignment - 1;
    const bumped = std.math.add(u64, addr, mask) catch return error.AddressOverflow;
    return bumped & ~mask;
}

/// Writes `RSDP` v2, `XSDT`, `FADT` (+ `DSDT` with `\_S5_`), `MADT`, and `HPET` tables
/// into `guest_mem` starting at `cfg.base_addr` (16-byte aligned between tables) and
/// computes all checksums.
pub fn writeAcpiTables(guest_mem: []u8, cfg: AcpiConfig) AcpiError!AcpiLayout {
    if (cfg.cpu_count == 0 or cfg.cpu_count > 255) {
        return error.InvalidCpuCount;
    }
    if (cfg.base_addr & 0xF != 0) {
        return error.UnalignedBase;
    }

    const rsdp_size: usize = @sizeOf(Rsdp);
    const xsdt_size: usize = @sizeOf(SdtHeader) + 3 * @sizeOf(u64);
    const fadt_size: usize = @sizeOf(Fadt);
    const dsdt_size: usize = @sizeOf(SdtHeader) + DSDT_S5_AML.len;
    const madt_size: usize = @sizeOf(MadtHeader) +
        @as(usize, @intCast(cfg.cpu_count)) * @sizeOf(MadtLocalApic) +
        @sizeOf(MadtIoApic) +
        cfg.irq_overrides.len * @sizeOf(MadtInterruptOverride);
    const hpet_size: usize = @sizeOf(HpetTable);

    const madt_len_u32 = std.math.cast(u32, madt_size) orelse return error.AddressOverflow;

    const rsdp_addr = cfg.base_addr;
    const xsdt_addr = try checkedAlignUp(
        std.math.add(u64, rsdp_addr, rsdp_size) catch return error.AddressOverflow,
        16,
    );
    const fadt_addr = try checkedAlignUp(
        std.math.add(u64, xsdt_addr, xsdt_size) catch return error.AddressOverflow,
        16,
    );
    const dsdt_addr = try checkedAlignUp(
        std.math.add(u64, fadt_addr, fadt_size) catch return error.AddressOverflow,
        16,
    );
    const madt_addr = try checkedAlignUp(
        std.math.add(u64, dsdt_addr, dsdt_size) catch return error.AddressOverflow,
        16,
    );
    const hpet_addr = try checkedAlignUp(
        std.math.add(u64, madt_addr, madt_size) catch return error.AddressOverflow,
        16,
    );
    const end_addr = std.math.add(u64, hpet_addr, hpet_size) catch return error.AddressOverflow;

    const rsdp_buf = try checkedSlice(guest_mem, rsdp_addr, rsdp_size);
    const xsdt_buf = try checkedSlice(guest_mem, xsdt_addr, xsdt_size);
    const fadt_buf = try checkedSlice(guest_mem, fadt_addr, fadt_size);
    const dsdt_buf = try checkedSlice(guest_mem, dsdt_addr, dsdt_size);
    const madt_buf = try checkedSlice(guest_mem, madt_addr, madt_size);
    const hpet_buf = try checkedSlice(guest_mem, hpet_addr, hpet_size);

    // 1. Write DSDT ("DSDT") with minimal `\_S5_` package AML.
    @memset(dsdt_buf, 0);
    const dsdt_hdr: SdtHeader = .{
        .signature = "DSDT".*,
        .length = @intCast(dsdt_size),
        .revision = 2,
    };
    @memcpy(dsdt_buf[0..@sizeOf(SdtHeader)], std.mem.asBytes(&dsdt_hdr));
    @memcpy(dsdt_buf[@sizeOf(SdtHeader)..][0..DSDT_S5_AML.len], &DSDT_S5_AML);
    dsdt_buf[@offsetOf(SdtHeader, "checksum")] = checksum(dsdt_buf);

    // 2. Write FADT ("FACP", rev 3, 244 bytes) pointing to DSDT and PM1a_CNT_BLK (0x604).
    @memset(fadt_buf, 0);
    const dsdt_addr32: u32 = if (dsdt_addr <= std.math.maxInt(u32)) @intCast(dsdt_addr) else 0;
    const fadt: Fadt = .{
        .sdt = .{
            .signature = "FACP".*,
            .length = @intCast(fadt_size),
            .revision = 3,
        },
        .firmware_ctrl = 0,
        .dsdt = dsdt_addr32,
        .sci_int = DEFAULT_SCI_INT,
        .pm1a_cnt_blk = PM1A_CNT_PORT,
        .pm1_cnt_len = 2,
        .flags = DEFAULT_FADT_FLAGS,
        .x_firmware_ctrl = 0,
        .x_dsdt = dsdt_addr,
        .x_pm1a_cnt_blk = .{
            .address_space_id = GAS_SPACE_SYSTEM_IO,
            .register_bit_width = 16,
            .register_bit_offset = 0,
            .access_size = 2,
            .address = PM1A_CNT_PORT,
        },
    };
    @memcpy(fadt_buf[0..@sizeOf(Fadt)], std.mem.asBytes(&fadt));
    fadt_buf[@offsetOf(SdtHeader, "checksum")] = checksum(fadt_buf);

    // 3. Write MADT ("APIC").
    @memset(madt_buf, 0);
    const madt_hdr: MadtHeader = .{
        .sdt = .{
            .signature = "APIC".*,
            .length = madt_len_u32,
            .revision = 3,
        },
        .local_apic_address = cfg.local_apic_addr,
        .flags = cfg.madt_flags,
    };
    @memcpy(madt_buf[0..@sizeOf(MadtHeader)], std.mem.asBytes(&madt_hdr));

    var cursor: usize = @sizeOf(MadtHeader);
    var cpu: u32 = 0;
    while (cpu < cfg.cpu_count) : (cpu += 1) {
        const lapic: MadtLocalApic = .{
            .acpi_processor_uid = @intCast(cpu),
            .apic_id = @intCast(cpu),
            .flags = LAPIC_FLAG_ENABLED,
        };
        @memcpy(madt_buf[cursor .. cursor + @sizeOf(MadtLocalApic)], std.mem.asBytes(&lapic));
        cursor += @sizeOf(MadtLocalApic);
    }

    const ioapic: MadtIoApic = .{
        .io_apic_id = cfg.io_apic_id,
        .io_apic_address = cfg.io_apic_addr,
        .global_system_interrupt_base = cfg.io_apic_gsi_base,
    };
    @memcpy(madt_buf[cursor .. cursor + @sizeOf(MadtIoApic)], std.mem.asBytes(&ioapic));
    cursor += @sizeOf(MadtIoApic);

    for (cfg.irq_overrides) |ov| {
        const iso: MadtInterruptOverride = .{
            .bus = ov.bus,
            .source = ov.source,
            .global_system_interrupt = ov.gsi,
            .flags = ov.flags,
        };
        @memcpy(madt_buf[cursor .. cursor + @sizeOf(MadtInterruptOverride)], std.mem.asBytes(&iso));
        cursor += @sizeOf(MadtInterruptOverride);
    }
    madt_buf[@offsetOf(SdtHeader, "checksum")] = checksum(madt_buf);

    // 4. Write HPET ("HPET").
    @memset(hpet_buf, 0);
    const hpet: HpetTable = .{
        .sdt = .{
            .signature = "HPET".*,
            .length = @intCast(hpet_size),
            .revision = 1,
        },
        .event_timer_block_id = cfg.hpet_block_id,
        .base_address = .{
            .address_space_id = GAS_SPACE_SYSTEM_MEMORY,
            .register_bit_width = 64,
            .register_bit_offset = 0,
            .access_size = 0,
            .address = cfg.hpet_mmio_addr,
        },
        .hpet_number = cfg.hpet_number,
        .minimum_tick = cfg.hpet_min_tick,
        .page_protection = cfg.hpet_page_protection,
    };
    @memcpy(hpet_buf[0..@sizeOf(HpetTable)], std.mem.asBytes(&hpet));
    hpet_buf[@offsetOf(SdtHeader, "checksum")] = checksum(hpet_buf);

    // 5. Write XSDT ("XSDT") pointing to FADT, MADT, and HPET.
    @memset(xsdt_buf, 0);
    const xsdt_hdr: SdtHeader = .{
        .signature = "XSDT".*,
        .length = @intCast(xsdt_size),
        .revision = 1,
    };
    @memcpy(xsdt_buf[0..@sizeOf(SdtHeader)], std.mem.asBytes(&xsdt_hdr));
    std.mem.writeInt(u64, xsdt_buf[@sizeOf(SdtHeader)..][0..8], fadt_addr, .little);
    std.mem.writeInt(u64, xsdt_buf[@sizeOf(SdtHeader) + 8 ..][0..8], madt_addr, .little);
    std.mem.writeInt(u64, xsdt_buf[@sizeOf(SdtHeader) + 16 ..][0..8], hpet_addr, .little);
    xsdt_buf[@offsetOf(SdtHeader, "checksum")] = checksum(xsdt_buf);

    // 6. Write RSDP v2 ("RSD PTR ") with both v1 (20-byte) and extended (36-byte) checksums.
    @memset(rsdp_buf, 0);
    const rsdp: Rsdp = .{
        .revision = 2,
        .rsdt_address = 0,
        .length = @sizeOf(Rsdp),
        .xsdt_address = xsdt_addr,
    };
    @memcpy(rsdp_buf[0..@sizeOf(Rsdp)], std.mem.asBytes(&rsdp));
    rsdp_buf[@offsetOf(Rsdp, "checksum")] = checksum(rsdp_buf[0..20]);
    rsdp_buf[@offsetOf(Rsdp, "extended_checksum")] = checksum(rsdp_buf[0..36]);

    return .{
        .rsdp_addr = rsdp_addr,
        .xsdt_addr = xsdt_addr,
        .fadt_addr = fadt_addr,
        .dsdt_addr = dsdt_addr,
        .madt_addr = madt_addr,
        .hpet_addr = hpet_addr,
        .total_size = end_addr - rsdp_addr,
    };
}

test "checksum produces zero sum mod 256" {
    var buf = [_]u8{ 'R', 'S', 'D', ' ', 'P', 'T', 'R', ' ', 0, 'T', 'E', 'S', 'T', '0', '1', 2, 0, 0, 0, 0 };
    buf[8] = checksum(&buf);
    try std.testing.expect(verifyChecksum(&buf));

    const zeros = [_]u8{ 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(u8, 0), checksum(&zeros));
    try std.testing.expect(verifyChecksum(&zeros));
}

test "ACPI struct sizes match specification" {
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(Rsdp));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(SdtHeader));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(MadtHeader));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(MadtLocalApic));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(MadtIoApic));
    try std.testing.expectEqual(@as(usize, 10), @sizeOf(MadtInterruptOverride));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(GenericAddress));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(HpetTable));
    try std.testing.expectEqual(@as(usize, 244), @sizeOf(Fadt));
}

test "writeAcpiTables writes valid RSDP v2 -> XSDT -> FADT/DSDT + MADT + HPET with valid checksums" {
    const mem_size = 1024 * 1024;
    const mem = try std.testing.allocator.alloc(u8, mem_size);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0xAA);

    const layout = try writeAcpiTables(mem, .{
        .cpu_count = 4,
    });

    try std.testing.expectEqual(DEFAULT_ACPI_BASE, layout.rsdp_addr);
    try std.testing.expectEqual(@as(u64, 0), layout.rsdp_addr & 0xF);
    try std.testing.expectEqual(@as(u64, 0), layout.xsdt_addr & 0xF);
    try std.testing.expectEqual(@as(u64, 0), layout.fadt_addr & 0xF);
    try std.testing.expectEqual(@as(u64, 0), layout.dsdt_addr & 0xF);
    try std.testing.expectEqual(@as(u64, 0), layout.madt_addr & 0xF);
    try std.testing.expectEqual(@as(u64, 0), layout.hpet_addr & 0xF);
    try std.testing.expectEqual(
        layout.hpet_addr + @sizeOf(HpetTable) - layout.rsdp_addr,
        layout.total_size,
    );

    // Verify RSDP v2.
    const rsdp_bytes = mem[@intCast(layout.rsdp_addr)..][0..36];
    try std.testing.expectEqualStrings("RSD PTR ", rsdp_bytes[0..8]);
    try std.testing.expectEqual(@as(u8, 2), rsdp_bytes[15]);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, rsdp_bytes[16..20], .little));
    try std.testing.expectEqual(@as(u32, 36), std.mem.readInt(u32, rsdp_bytes[20..24], .little));
    try std.testing.expectEqual(layout.xsdt_addr, std.mem.readInt(u64, rsdp_bytes[24..32], .little));
    try std.testing.expect(verifyChecksum(rsdp_bytes[0..20]));
    try std.testing.expect(verifyChecksum(rsdp_bytes[0..36]));

    // Verify XSDT (3 entries: FADT, MADT, HPET).
    const xsdt_off: usize = @intCast(layout.xsdt_addr);
    const xsdt_len = std.mem.readInt(u32, mem[xsdt_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 36 + 24), xsdt_len);
    const xsdt_bytes = mem[xsdt_off..][0..xsdt_len];
    try std.testing.expectEqualStrings("XSDT", xsdt_bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 1), xsdt_bytes[8]);
    try std.testing.expect(verifyChecksum(xsdt_bytes));
    try std.testing.expectEqual(layout.fadt_addr, std.mem.readInt(u64, xsdt_bytes[36..44], .little));
    try std.testing.expectEqual(layout.madt_addr, std.mem.readInt(u64, xsdt_bytes[44..52], .little));
    try std.testing.expectEqual(layout.hpet_addr, std.mem.readInt(u64, xsdt_bytes[52..60], .little));

    // Verify FADT ("FACP", rev 3, 244 bytes).
    const fadt_off: usize = @intCast(layout.fadt_addr);
    const fadt_len = std.mem.readInt(u32, mem[fadt_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 244), fadt_len);
    const fadt_bytes = mem[fadt_off..][0..244];
    try std.testing.expectEqualStrings("FACP", fadt_bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 3), fadt_bytes[8]);
    try std.testing.expect(verifyChecksum(fadt_bytes));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, fadt_bytes[36..40], .little));
    try std.testing.expectEqual(@as(u32, @intCast(layout.dsdt_addr)), std.mem.readInt(u32, fadt_bytes[40..44], .little));
    try std.testing.expectEqual(DEFAULT_SCI_INT, std.mem.readInt(u16, fadt_bytes[46..48], .little));
    try std.testing.expectEqual(@as(u32, PM1A_CNT_PORT), std.mem.readInt(u32, fadt_bytes[64..68], .little));
    try std.testing.expectEqual(@as(u8, 2), fadt_bytes[89]);
    try std.testing.expectEqual(DEFAULT_FADT_FLAGS, std.mem.readInt(u32, fadt_bytes[112..116], .little));
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, fadt_bytes[132..140], .little));
    try std.testing.expectEqual(layout.dsdt_addr, std.mem.readInt(u64, fadt_bytes[140..148], .little));
    // Verify X_PM1a_CNT_BLK GAS at offset +172.
    try std.testing.expectEqual(GAS_SPACE_SYSTEM_IO, fadt_bytes[172]);
    try std.testing.expectEqual(@as(u8, 16), fadt_bytes[173]);
    try std.testing.expectEqual(@as(u8, 0), fadt_bytes[174]);
    try std.testing.expectEqual(@as(u8, 2), fadt_bytes[175]);
    try std.testing.expectEqual(@as(u64, PM1A_CNT_PORT), std.mem.readInt(u64, fadt_bytes[176..184], .little));

    // Verify DSDT ("DSDT") and `\_S5_` PkgLength.
    const dsdt_off: usize = @intCast(layout.dsdt_addr);
    const dsdt_len = std.mem.readInt(u32, mem[dsdt_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 36 + DSDT_S5_AML.len), dsdt_len);
    const dsdt_bytes = mem[dsdt_off..][0..dsdt_len];
    try std.testing.expectEqualStrings("DSDT", dsdt_bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 2), dsdt_bytes[8]);
    try std.testing.expect(verifyChecksum(dsdt_bytes));
    const aml = dsdt_bytes[36..];
    try std.testing.expectEqual(@as(u8, 0x08), aml[0]); // NameOp
    try std.testing.expectEqualStrings("_S5_", aml[1..5]);
    try std.testing.expectEqual(@as(u8, 0x12), aml[5]); // PackageOp
    // PkgLength counts itself through the end of the package payload.
    try std.testing.expectEqual(@as(u8, @intCast(aml.len - 6)), aml[6]);
    try std.testing.expectEqual(@as(u8, 0x04), aml[7]); // NumElements
    try std.testing.expectEqual(PM1A_SLP_TYP_S5, aml[9]); // SLP_TYPa
    try std.testing.expectEqual(PM1A_SLP_TYP_S5, aml[11]); // SLP_TYPb
    try std.testing.expectEqual(@as(u8, 0), aml[13]);
    try std.testing.expectEqual(@as(u8, 0), aml[15]);

    // Verify MADT (4 LAPIC + 1 IOAPIC + 1 default IRQ0->2 override).
    const madt_off: usize = @intCast(layout.madt_addr);
    const madt_len = std.mem.readInt(u32, mem[madt_off + 4 ..][0..4], .little);
    const expected_madt_len: u32 = 44 + 4 * 8 + 12 + 10;
    try std.testing.expectEqual(expected_madt_len, madt_len);
    const madt_bytes = mem[madt_off..][0..madt_len];
    try std.testing.expectEqualStrings("APIC", madt_bytes[0..4]);
    try std.testing.expect(verifyChecksum(madt_bytes));
    try std.testing.expectEqual(DEFAULT_LAPIC_ADDR, std.mem.readInt(u32, madt_bytes[36..40], .little));
    try std.testing.expectEqual(MADT_FLAG_PCAT_COMPAT, std.mem.readInt(u32, madt_bytes[40..44], .little));

    var pos: usize = 44;
    var cpu: u8 = 0;
    while (cpu < 4) : (cpu += 1) {
        try std.testing.expectEqual(MADT_ENTRY_LAPIC, madt_bytes[pos]);
        try std.testing.expectEqual(@as(u8, 8), madt_bytes[pos + 1]);
        try std.testing.expectEqual(cpu, madt_bytes[pos + 2]);
        try std.testing.expectEqual(cpu, madt_bytes[pos + 3]);
        try std.testing.expectEqual(LAPIC_FLAG_ENABLED, std.mem.readInt(u32, madt_bytes[pos + 4 ..][0..4], .little));
        pos += 8;
    }

    // I/O APIC entry.
    try std.testing.expectEqual(MADT_ENTRY_IOAPIC, madt_bytes[pos]);
    try std.testing.expectEqual(@as(u8, 12), madt_bytes[pos + 1]);
    try std.testing.expectEqual(@as(u8, 0), madt_bytes[pos + 2]);
    try std.testing.expectEqual(@as(u8, 0), madt_bytes[pos + 3]);
    try std.testing.expectEqual(DEFAULT_IOAPIC_ADDR, std.mem.readInt(u32, madt_bytes[pos + 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, madt_bytes[pos + 8 ..][0..4], .little));
    pos += 12;

    // Interrupt Source Override (IRQ 0 -> GSI 2).
    try std.testing.expectEqual(MADT_ENTRY_INTERRUPT_OVERRIDE, madt_bytes[pos]);
    try std.testing.expectEqual(@as(u8, 10), madt_bytes[pos + 1]);
    try std.testing.expectEqual(@as(u8, 0), madt_bytes[pos + 2]);
    try std.testing.expectEqual(@as(u8, 0), madt_bytes[pos + 3]);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, madt_bytes[pos + 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, madt_bytes[pos + 8 ..][0..2], .little));
    pos += 10;
    try std.testing.expectEqual(madt_bytes.len, pos);

    // Verify HPET.
    const hpet_off: usize = @intCast(layout.hpet_addr);
    const hpet_len = std.mem.readInt(u32, mem[hpet_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 56), hpet_len);
    const hpet_bytes = mem[hpet_off..][0..56];
    try std.testing.expectEqualStrings("HPET", hpet_bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 1), hpet_bytes[8]);
    try std.testing.expect(verifyChecksum(hpet_bytes));
    try std.testing.expectEqual(DEFAULT_HPET_BLOCK_ID, std.mem.readInt(u32, hpet_bytes[36..40], .little));
    try std.testing.expectEqual(GAS_SPACE_SYSTEM_MEMORY, hpet_bytes[40]);
    try std.testing.expectEqual(@as(u8, 64), hpet_bytes[41]);
    try std.testing.expectEqual(@as(u8, 0), hpet_bytes[42]);
    try std.testing.expectEqual(@as(u8, 0), hpet_bytes[43]);
    try std.testing.expectEqual(DEFAULT_HPET_ADDR, std.mem.readInt(u64, hpet_bytes[44..52], .little));
    try std.testing.expectEqual(@as(u8, 0), hpet_bytes[52]);
    try std.testing.expectEqual(DEFAULT_HPET_MIN_TICK, std.mem.readInt(u16, hpet_bytes[53..55], .little));
    try std.testing.expectEqual(@as(u8, 0), hpet_bytes[55]);
}

test "isPowerOffWrite detects PM1a_CNT SLP_EN writes" {
    // ACPI S5 value: (SLP_TYP=5 << 10) | SLP_EN(1 << 13) = 0x3400.
    const s5 = [_]u8{ 0x00, 0x34 };
    try std.testing.expect(isPowerOffWrite(PM1A_CNT_PORT, &s5));

    // Any write with SLP_EN set matches sleep-off.
    const slp_en_only = [_]u8{ 0x00, 0x20 };
    try std.testing.expect(isPowerOffWrite(PM1A_CNT_PORT, &slp_en_only));

    // 4-byte outl write with SLP_EN in low 16 bits.
    const s5_u32 = [_]u8{ 0x00, 0x34, 0x00, 0x00 };
    try std.testing.expect(isPowerOffWrite(PM1A_CNT_PORT, &s5_u32));

    // Without SLP_EN, or wrong port, or too short.
    const no_slp_en = [_]u8{ 0x00, 0x14 };
    try std.testing.expect(!isPowerOffWrite(PM1A_CNT_PORT, &no_slp_en));
    try std.testing.expect(!isPowerOffWrite(0x600, &s5));
    try std.testing.expect(!isPowerOffWrite(PM1A_CNT_PORT, &[_]u8{0x00}));
    try std.testing.expect(!isPowerOffWrite(PM1A_CNT_PORT, &.{}));
}

test "writeAcpiTables without IRQ overrides and with custom base/MMIO" {
    var mem: [1024]u8 = undefined;
    @memset(&mem, 0);

    const layout = try writeAcpiTables(&mem, .{
        .base_addr = 0,
        .cpu_count = 1,
        .irq_overrides = &.{},
        .hpet_mmio_addr = 0xFED0_1000,
    });

    const fadt_off: usize = @intCast(layout.fadt_addr);
    try std.testing.expect(verifyChecksum(mem[fadt_off..][0..244]));
    const dsdt_off: usize = @intCast(layout.dsdt_addr);
    try std.testing.expect(verifyChecksum(mem[dsdt_off..][0 .. 36 + DSDT_S5_AML.len]));

    const madt_off: usize = @intCast(layout.madt_addr);
    const madt_len = std.mem.readInt(u32, mem[madt_off + 4 ..][0..4], .little);
    try std.testing.expectEqual(@as(u32, 44 + 8 + 12), madt_len);
    try std.testing.expect(verifyChecksum(mem[madt_off..][0..madt_len]));

    const hpet_off: usize = @intCast(layout.hpet_addr);
    try std.testing.expectEqual(@as(u64, 0xFED0_1000), std.mem.readInt(u64, mem[hpet_off + 44 ..][0..8], .little));
    try std.testing.expect(verifyChecksum(mem[hpet_off..][0..56]));
    try std.testing.expect(verifyChecksum(mem[0..20]));
    try std.testing.expect(verifyChecksum(mem[0..36]));
}

test "writeAcpiTables validates cpu_count, alignment, and buffer bounds" {
    var mem: [1024]u8 = undefined;
    try std.testing.expectError(error.InvalidCpuCount, writeAcpiTables(&mem, .{ .base_addr = 0, .cpu_count = 0 }));
    try std.testing.expectError(error.InvalidCpuCount, writeAcpiTables(&mem, .{ .base_addr = 0, .cpu_count = 256 }));
    try std.testing.expectError(error.UnalignedBase, writeAcpiTables(&mem, .{ .base_addr = 8, .cpu_count = 1 }));

    var tiny: [64]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, writeAcpiTables(&tiny, .{ .base_addr = 0, .cpu_count = 1 }));
    try std.testing.expectError(error.AddressOverflow, writeAcpiTables(&mem, .{
        .base_addr = std.math.maxInt(u64) - 15,
        .cpu_count = 1,
    }));
}
