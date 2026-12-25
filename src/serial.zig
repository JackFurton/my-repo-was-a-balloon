//! 16550-compatible UART emulator for COM1 (0x3F8..0x3FF) with RX FIFO and IRQ4.

const std = @import("std");

pub const COM1_BASE: u16 = 0x3F8;
pub const COM1_END: u16 = 0x3FF;
pub const COM1_IRQ: u32 = 4;

const REG_DATA: u16 = 0; // RBR (read) / THR (write) / DLL (DLAB=1)
const REG_IER: u16 = 1; // IER / DLM (DLAB=1)
const REG_IIR_FCR: u16 = 2; // IIR (read) / FCR (write)
const REG_LCR: u16 = 3;
const REG_MCR: u16 = 4;
const REG_LSR: u16 = 5;
const REG_MSR: u16 = 6;
const REG_SCR: u16 = 7;

const LCR_DLAB: u8 = 0x80;
const IER_RX_READY: u8 = 0x01;
const IER_TX_EMPTY: u8 = 0x02;
const LSR_DR: u8 = 0x01; // Data Ready (RX byte available)
const LSR_THRE: u8 = 0x20; // Transmit Holding Register Empty
const LSR_TEMT: u8 = 0x40; // Transmitter Empty

const RX_FIFO_CAP: usize = 256;

pub const Serial = struct {
    ier: u8 = 0,
    lcr: u8 = 0,
    mcr: u8 = 0,
    scr: u8 = 0,
    dll: u8 = 0,
    dlm: u8 = 0,
    thre_pending: bool = false,
    bytes_written: usize = 0,
    bytes_read: usize = 0,

    rx_buf: [RX_FIFO_CAP]u8 = @splat(0),
    rx_head: usize = 0,
    rx_tail: usize = 0,
    rx_len: usize = 0,

    pub fn ownsPort(port: u16) bool {
        return port >= COM1_BASE and port <= COM1_END;
    }

    pub fn isRxFull(self: *const Serial) bool {
        return self.rx_len >= RX_FIFO_CAP;
    }

    /// Enqueues an incoming byte from host stdin into the RX FIFO.
    /// Returns false if the FIFO is full.
    pub fn enqueueRx(self: *Serial, byte: u8) bool {
        if (self.rx_len >= RX_FIFO_CAP) return false;
        self.rx_buf[self.rx_tail] = byte;
        self.rx_tail = (self.rx_tail + 1) % RX_FIFO_CAP;
        self.rx_len += 1;
        return true;
    }

    fn dequeueRx(self: *Serial) u8 {
        if (self.rx_len == 0) return 0;
        const b = self.rx_buf[self.rx_head];
        self.rx_head = (self.rx_head + 1) % RX_FIFO_CAP;
        self.rx_len -= 1;
        self.bytes_read += 1;
        return b;
    }

    /// Returns true if the guest should observe an asserted COM1 interrupt (IRQ 4).
    pub fn needsIrq(self: *const Serial) bool {
        const rx_irq = (self.ier & IER_RX_READY != 0) and (self.rx_len > 0);
        const tx_irq = (self.ier & IER_TX_EMPTY != 0) and self.thre_pending;
        return rx_irq or tx_irq;
    }

    fn iirValue(self: *const Serial) u8 {
        if ((self.ier & IER_RX_READY != 0) and (self.rx_len > 0)) {
            return 0x04; // Received Data Available
        }
        if ((self.ier & IER_TX_EMPTY != 0) and self.thre_pending) {
            return 0x02; // Transmitter Holding Register Empty
        }
        return 0x01; // No interrupt pending
    }

    pub fn handleIn(self: *Serial, port: u16, out: []u8) void {
        if (out.len == 0) return;
        const offset = port - COM1_BASE;
        out[0] = switch (offset) {
            REG_DATA => if (self.lcr & LCR_DLAB != 0) self.dll else self.dequeueRx(),
            REG_IER => if (self.lcr & LCR_DLAB != 0) self.dlm else self.ier,
            REG_IIR_FCR => blk: {
                const v = self.iirValue();
                if (v == 0x02) self.thre_pending = false;
                break :blk v;
            },
            REG_LCR => self.lcr,
            REG_MCR => self.mcr,
            REG_LSR => (LSR_THRE | LSR_TEMT) | @as(u8, if (self.rx_len > 0) LSR_DR else 0),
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
                        self.thre_pending = true;
                    }
                },
                REG_IER => {
                    if (self.lcr & LCR_DLAB != 0) {
                        self.dlm = byte;
                    } else {
                        const prev = self.ier;
                        self.ier = byte;
                        if ((prev & IER_TX_EMPTY == 0) and (byte & IER_TX_EMPTY != 0)) {
                            self.thre_pending = true;
                        }
                    }
                },
                REG_IIR_FCR => {}, // FIFO control (accepted)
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

test "COM1 RX FIFO sets LSR_DR and prioritizes RX IRQ in IIR" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY | IER_TX_EMPTY}, &sink);
    try std.testing.expect(serial.enqueueRx('h'));
    try std.testing.expect(serial.enqueueRx('i'));
    try std.testing.expect(serial.needsIrq());

    var lsr: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expect(lsr[0] & LSR_DR != 0);

    var iir: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x04), iir[0]);

    var ch: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_DATA, &ch);
    try std.testing.expectEqual(@as(u8, 'h'), ch[0]);
    serial.handleIn(COM1_BASE + REG_DATA, &ch);
    try std.testing.expectEqual(@as(u8, 'i'), ch[0]);

    // Reading IIR again clears THRE interrupt.
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x02), iir[0]);
    try std.testing.expect(!serial.needsIrq());
}
