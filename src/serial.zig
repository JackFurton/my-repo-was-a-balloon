//! Minimal 16550-compatible UART emulator for COM1 (0x3F8..0x3FF).

const std = @import("std");

pub const COM1_BASE: u16 = 0x3F8;
pub const COM1_END: u16 = 0x3FF;

const REG_DATA: u16 = 0; // RBR (read) / THR (write) / DLL (DLAB=1)
const REG_IER: u16 = 1; // IER / DLM (DLAB=1)
const REG_IIR_FCR: u16 = 2; // IIR (read) / FCR (write)
const REG_LCR: u16 = 3;
const REG_MCR: u16 = 4;
const REG_LSR: u16 = 5;
const REG_MSR: u16 = 6;
const REG_SCR: u16 = 7;

const LCR_DLAB: u8 = 0x80;
const LSR_THRE: u8 = 0x20; // Transmit Holding Register Empty
const LSR_TEMT: u8 = 0x40; // Transmitter Empty

pub const Serial = struct {
    ier: u8 = 0,
    lcr: u8 = 0,
    mcr: u8 = 0,
    scr: u8 = 0,
    dll: u8 = 0,
    dlm: u8 = 0,
    bytes_written: usize = 0,

    pub fn ownsPort(port: u16) bool {
        return port >= COM1_BASE and port <= COM1_END;
    }

    pub fn handleIn(self: *Serial, port: u16, out: []u8) void {
        if (out.len == 0) return;
        const offset = port - COM1_BASE;
        out[0] = switch (offset) {
            REG_DATA => if (self.lcr & LCR_DLAB != 0) self.dll else 0,
            REG_IER => if (self.lcr & LCR_DLAB != 0) self.dlm else self.ier,
            REG_IIR_FCR => 0x01, // no interrupt pending
            REG_LCR => self.lcr,
            REG_MCR => self.mcr,
            REG_LSR => LSR_THRE | LSR_TEMT,
            REG_MSR => 0xB0, // DCD | DSR | CTS
            REG_SCR => self.scr,
            else => 0,
        };
        for (out[1..]) |*b| b.* = 0;
    }

    pub fn handleOut(self: *Serial, port: u16, data: []const u8, sink: anytype) void {
        const offset = port - COM1_BASE;
        for (data) |byte| {
            switch (offset) {
                REG_DATA => {
                    if (self.lcr & LCR_DLAB != 0) {
                        self.dll = byte;
                    } else {
                        sink.writeByte(byte);
                        self.bytes_written += 1;
                    }
                },
                REG_IER => {
                    if (self.lcr & LCR_DLAB != 0) {
                        self.dlm = byte;
                    } else {
                        self.ier = byte;
                    }
                },
                REG_IIR_FCR => {}, // FIFO control (accepted & ignored for M0)
                REG_LCR => self.lcr = byte,
                REG_MCR => self.mcr = byte,
                REG_SCR => self.scr = byte,
                else => {},
            }
        }
    }
};

test "COM1 emits bytes and reports transmitter ready" {
    const CaptureSink = struct {
        buf: [32]u8 = undefined,
        len: usize = 0,
        pub fn writeByte(self: *@This(), b: u8) void {
            self.buf[self.len] = b;
            self.len += 1;
        }
    };

    var serial: Serial = .{};
    var sink: CaptureSink = .{};

    var lsr: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expectEqual(@as(u8, LSR_THRE | LSR_TEMT), lsr[0]);

    serial.handleOut(COM1_BASE, "balloon!", &sink);
    try std.testing.expectEqualStrings("balloon!", sink.buf[0..sink.len]);
    try std.testing.expectEqual(@as(usize, 8), serial.bytes_written);
}

test "COM1 respects DLAB divisor latch writes" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {
            unreachable;
        }
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    serial.handleOut(COM1_BASE + REG_LCR, &.{LCR_DLAB}, &sink);
    serial.handleOut(COM1_BASE + REG_DATA, &.{0x0C}, &sink);
    serial.handleOut(COM1_BASE + REG_IER, &.{0x00}, &sink);

    var dll: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_DATA, &dll);
    try std.testing.expectEqual(@as(u8, 0x0C), dll[0]);
    try std.testing.expectEqual(@as(usize, 0), serial.bytes_written);
}
