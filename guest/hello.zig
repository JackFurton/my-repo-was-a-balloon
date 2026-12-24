//! Freestanding x86_64 Zig guest kernel booted via `balloon --elf`.
//! Proves ELF64 loading, BSS zeroing, CPUID, COM1 output, and clean HLT.

const COM1: u16 = 0x3F8;
const LSR_OFFSET: u16 = 5;
const LSR_THRE: u8 = 0x20;

// Placed in .bss — must be zeroed by balloon's ELF64 loader.
export var bss_sentinel: u64 = 0;

inline fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "{dx}" (port),
    );
}

inline fn inb(port: u16) u8 {
    return asm volatile ("inb %[port], %[result]"
        : [result] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}

fn writeByte(byte: u8) void {
    while (inb(COM1 + LSR_OFFSET) & LSR_THRE == 0) {}
    outb(COM1, byte);
}

fn writeStr(s: []const u8) void {
    for (s) |b| writeByte(b);
}

fn cpuidVendor(out: *[12]u8) void {
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_ebx] "={ebx}" (ebx),
          [_ecx] "={ecx}" (ecx),
          [_edx] "={edx}" (edx),
        : [_eax] "{eax}" (@as(u32, 0)),
        : .{ .eax = true });

    inline for (0..4) |i| {
        out[i] = @truncate(ebx >> @intCast(i * 8));
        out[i + 4] = @truncate(edx >> @intCast(i * 8));
        out[i + 8] = @truncate(ecx >> @intCast(i * 8));
    }
}

export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\call guestMain
        \\movabs $0xBA1100000000E1F6, %%rax
        \\1:
        \\hlt
        \\jmp 1b
    );
}

export fn guestMain() callconv(.c) void {
    writeStr("[guest.elf] booted freestanding Zig guest in ring 0!\n");

    const sentinel: *volatile u64 = &bss_sentinel;
    if (sentinel.* == 0) {
        sentinel.* = 0x1234;
        writeStr("[guest.elf] bss check: OK (zeroed)\n");
    } else {
        writeStr("[guest.elf] bss check: FAIL\n");
    }

    var vendor: [12]u8 = undefined;
    cpuidVendor(&vendor);
    writeStr("[guest.elf] cpuid vendor: ");
    writeStr(&vendor);
    writeStr("\n");
}
