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

const FCR_ENABLE: u8 = 0x01;
const FCR_CLEAR_RX: u8 = 0x02;
const FCR_CLEAR_TX: u8 = 0x04;

const IIR_NO_INT: u8 = 0x01;
const IIR_THRE: u8 = 0x02;
const IIR_RDA: u8 = 0x04;
const IIR_FIFO_ENABLED: u8 = 0xC0;

const RX_FIFO_CAP: usize = 256;

/// Compact 8-byte snapshot of 16550 UART register state for `BLNSNAP2`.
pub const SerialState = extern struct {
    ier: u8 = 0,
    lcr: u8 = 0,
    mcr: u8 = 0,
    fcr: u8 = 0,
    scr: u8 = 0,
    dll: u8 = 0,
    dlm: u8 = 0,
    valid: u8 = 0,
};

comptime {
    if (@sizeOf(SerialState) != 8) @compileError("SerialState must be 8 bytes");
}

pub const Serial = struct {
    ier: u8 = 0,
    fcr: u8 = 0,
    lcr: u8 = 0,
    mcr: u8 = 0,
    scr: u8 = 0,
    dll: u8 = 0,
    dlm: u8 = 0,
    thre_pending: bool = false,
    irq_asserted: bool = false,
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

    /// Captures the guest-configured UART register state with `valid = 1`.
    pub fn getState(self: *const Serial) SerialState {
        return .{
            .ier = self.ier,
            .lcr = self.lcr,
            .mcr = self.mcr,
            .fcr = self.fcr,
            .scr = self.scr,
            .dll = self.dll,
            .dlm = self.dlm,
            .valid = 1,
        };
    }

    /// Restores UART register state from a snapshot and clears edge/TX latches
    /// so the very first RX byte after restore raises a clean IRQ4 edge.
    pub fn setState(self: *Serial, state: SerialState) void {
        if (state.valid == 0) return;
        self.ier = state.ier & 0x0F;
        self.lcr = state.lcr;
        self.mcr = state.mcr;
        self.fcr = state.fcr & FCR_ENABLE;
        self.scr = state.scr;
        self.dll = state.dll;
        self.dlm = state.dlm;
        self.irq_asserted = false;
        self.thre_pending = false;
    }

    /// Returns true if the guest should observe an asserted COM1 interrupt (IRQ 4).
    pub fn needsIrq(self: *const Serial) bool {
        const rx_irq = (self.ier & IER_RX_READY != 0) and (self.rx_len > 0);
        const tx_irq = (self.ier & IER_TX_EMPTY != 0) and self.thre_pending;
        return rx_irq or tx_irq;
    }

    /// Returns true only on a false -> true transition of `needsIrq()`, latching the
    /// asserted state so callers do not pulse IRQ4 redundantly on every COM1 I/O exit.
    pub fn takeIrqEdge(self: *Serial) bool {
        const pending = self.needsIrq();
        const rising = pending and !self.irq_asserted;
        self.irq_asserted = pending;
        return rising;
    }

    fn iirValue(self: *const Serial) u8 {
        const fifo_bits: u8 = if (self.fcr & FCR_ENABLE != 0) IIR_FIFO_ENABLED else 0;
        if ((self.ier & IER_RX_READY != 0) and (self.rx_len > 0)) {
            return fifo_bits | IIR_RDA; // Received Data Available
        }
        if ((self.ier & IER_TX_EMPTY != 0) and self.thre_pending) {
            return fifo_bits | IIR_THRE; // Transmitter Holding Register Empty
        }
        return fifo_bits | IIR_NO_INT; // No interrupt pending
    }

    pub fn handleIn(self: *Serial, port: u16, out: []u8) void {
        if (out.len == 0) return;
        const offset = port - COM1_BASE;
        out[0] = switch (offset) {
            REG_DATA => if (self.lcr & LCR_DLAB != 0) self.dll else self.dequeueRx(),
            REG_IER => if (self.lcr & LCR_DLAB != 0) self.dlm else self.ier,
            REG_IIR_FCR => blk: {
                const v = self.iirValue();
                if ((v & 0x0F) == IIR_THRE) self.thre_pending = false;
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
        if (!self.needsIrq()) self.irq_asserted = false;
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
                        const masked = byte & 0x0F;
                        self.ier = masked;
                        if ((prev & IER_TX_EMPTY == 0) and (masked & IER_TX_EMPTY != 0)) {
                            self.thre_pending = true;
                        } else if (masked & IER_TX_EMPTY == 0) {
                            self.thre_pending = false;
                        }
                    }
                },
                REG_IIR_FCR => {
                    self.fcr = byte & FCR_ENABLE;
                    if (byte & FCR_CLEAR_RX != 0) {
                        self.rx_head = 0;
                        self.rx_tail = 0;
                        self.rx_len = 0;
                    }
                    if (byte & FCR_CLEAR_TX != 0) {
                        self.thre_pending = false;
                    }
                },
                REG_LCR => self.lcr = byte,
                REG_MCR => self.mcr = byte,
                REG_SCR => self.scr = byte,
                else => {},
            }
        }
        if (!self.needsIrq()) self.irq_asserted = false;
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

test "COM1 FCR resets RX FIFO and TX pending state" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY | IER_TX_EMPTY}, &sink);
    try std.testing.expect(serial.enqueueRx('a'));
    try std.testing.expect(serial.enqueueRx('b'));
    try std.testing.expect(serial.needsIrq());

    // Advance rx_head to verify FCR bit 1 resets all ring indices.
    var ch: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_DATA, &ch);
    try std.testing.expectEqual(@as(u8, 'a'), ch[0]);
    try std.testing.expectEqual(@as(usize, 1), serial.rx_head);

    serial.handleOut(COM1_BASE + REG_IIR_FCR, &.{FCR_CLEAR_RX}, &sink);
    try std.testing.expectEqual(@as(usize, 0), serial.rx_head);
    try std.testing.expectEqual(@as(usize, 0), serial.rx_tail);
    try std.testing.expectEqual(@as(usize, 0), serial.rx_len);

    var lsr: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expectEqual(@as(u8, 0), lsr[0] & LSR_DR);

    // THRE IRQ is still pending until FCR bit 2 clears TX state.
    try std.testing.expect(serial.needsIrq());
    serial.handleOut(COM1_BASE + REG_IIR_FCR, &.{FCR_CLEAR_TX}, &sink);
    try std.testing.expect(!serial.thre_pending);
    try std.testing.expect(!serial.needsIrq());

    var iir: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x01), iir[0]);
}

test "COM1 FCR enable reports 16550A FIFO bits in IIR and still clears THRE" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    // Linux writes FCR_ENABLE (or 0xC7) so autoconfig detects PORT_16550A (tx_loadsz=16).
    serial.handleOut(COM1_BASE + REG_IIR_FCR, &.{0xC7}, &sink);
    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY | IER_TX_EMPTY}, &sink);
    try std.testing.expect(serial.enqueueRx('x'));

    var iir: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0xC4), iir[0]);

    var ch: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_DATA, &ch);
    try std.testing.expectEqual(@as(u8, 'x'), ch[0]);

    // Reading 0xC2 must clear thre_pending, leaving 0xC1.
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0xC2), iir[0]);
    try std.testing.expect(!serial.needsIrq());
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0xC1), iir[0]);

    // Disabling FIFO clears the upper 0xC0 bits.
    serial.handleOut(COM1_BASE + REG_IIR_FCR, &.{0x00}, &sink);
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x01), iir[0]);
}

test "COM1 IER_TX_EMPTY transitions and IIR read clears 0x02 leaving 0x01" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};
    var iir: [1]u8 = undefined;

    // 0 -> 1 raises THRE IRQ.
    serial.handleOut(COM1_BASE + REG_IER, &.{IER_TX_EMPTY}, &sink);
    try std.testing.expect(serial.thre_pending);
    try std.testing.expect(serial.needsIrq());

    // Reading IIR clears 0x02 leaving 0x01.
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x02), iir[0]);
    try std.testing.expect(!serial.needsIrq());
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x01), iir[0]);

    // 1 -> 1 must not re-arm an acknowledged THRE interrupt.
    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY | IER_TX_EMPTY}, &sink);
    try std.testing.expect(!serial.thre_pending);
    try std.testing.expect(!serial.needsIrq());

    // 1 -> 0 clears a pending THRE interrupt.
    serial.handleOut(COM1_BASE + REG_DATA, &.{'!'}, &sink);
    try std.testing.expect(serial.thre_pending);
    try std.testing.expect(serial.needsIrq());
    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY}, &sink);
    try std.testing.expect(!serial.thre_pending);
    try std.testing.expect(!serial.needsIrq());
}

test "COM1 RX drain clears LSR_DR and needsIrq" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    serial.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY}, &sink);
    try std.testing.expect(serial.enqueueRx('z'));
    try std.testing.expect(serial.needsIrq());

    var lsr: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expect(lsr[0] & LSR_DR != 0);

    var ch: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_DATA, &ch);
    try std.testing.expectEqual(@as(u8, 'z'), ch[0]);

    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expectEqual(@as(u8, 0), lsr[0] & LSR_DR);
    try std.testing.expect(!serial.needsIrq());
}

test "COM1 takeIrqEdge latches rising edge and re-arms after clear" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};

    try std.testing.expect(!serial.takeIrqEdge());

    serial.handleOut(COM1_BASE + REG_IER, &.{IER_TX_EMPTY}, &sink);
    try std.testing.expect(serial.takeIrqEdge());
    // Polling LSR or writing more THR bytes while asserted must not re-fire edge.
    var lsr: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_LSR, &lsr);
    try std.testing.expect(!serial.takeIrqEdge());
    serial.handleOut(COM1_BASE + REG_DATA, "abc", &sink);
    try std.testing.expect(!serial.takeIrqEdge());

    // Ack via IIR then write THR without an intervening takeIrqEdge(): edge must re-arm.
    var iir: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_IIR_FCR, &iir);
    try std.testing.expectEqual(@as(u8, 0x02), iir[0]);
    try std.testing.expect(!serial.irq_asserted);
    serial.handleOut(COM1_BASE + REG_DATA, &.{'d'}, &sink);
    try std.testing.expect(serial.takeIrqEdge());
    try std.testing.expect(!serial.takeIrqEdge());

    // Clearing via FCR resets the latch as well.
    serial.handleOut(COM1_BASE + REG_IIR_FCR, &.{FCR_CLEAR_TX}, &sink);
    try std.testing.expect(!serial.takeIrqEdge());
    try std.testing.expect(!serial.irq_asserted);
}

test "COM1 SerialState getState/setState round-trip re-arms IRQ4 edge" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var src: Serial = .{};
    var sink: NoopSink = .{};

    src.handleOut(COM1_BASE + REG_LCR, &.{LCR_DLAB | 0x03}, &sink);
    src.handleOut(COM1_BASE + REG_DATA, &.{0x0C}, &sink);
    src.handleOut(COM1_BASE + REG_IER, &.{0x01}, &sink);
    src.handleOut(COM1_BASE + REG_LCR, &.{0x03}, &sink);
    src.handleOut(COM1_BASE + REG_MCR, &.{0x0B}, &sink);
    src.handleOut(COM1_BASE + REG_IIR_FCR, &.{0xC7}, &sink);
    src.handleOut(COM1_BASE + REG_SCR, &.{0x5A}, &sink);
    src.handleOut(COM1_BASE + REG_IER, &.{IER_RX_READY}, &sink);

    const saved = src.getState();
    try std.testing.expectEqual(@as(u8, 1), saved.valid);
    try std.testing.expectEqual(@as(u8, IER_RX_READY), saved.ier);
    try std.testing.expectEqual(@as(u8, 0x03), saved.lcr);
    try std.testing.expectEqual(@as(u8, 0x0B), saved.mcr);
    try std.testing.expectEqual(@as(u8, FCR_ENABLE), saved.fcr);
    try std.testing.expectEqual(@as(u8, 0x5A), saved.scr);
    try std.testing.expectEqual(@as(u8, 0x0C), saved.dll);
    try std.testing.expectEqual(@as(u8, 0x01), saved.dlm);

    // Invalid state (e.g. from older snapshots) must be ignored.
    var untouched: Serial = .{ .ier = 0x02 };
    untouched.setState(.{ .ier = 0x0F, .valid = 0 });
    try std.testing.expectEqual(@as(u8, 0x02), untouched.ier);

    // Restoring clears irq_asserted and thre_pending so first RX byte fires IRQ4.
    var dst: Serial = .{ .irq_asserted = true, .thre_pending = true };
    dst.setState(.{
        .ier = saved.ier,
        .lcr = saved.lcr,
        .mcr = saved.mcr,
        .fcr = 0xC7, // masked down to FCR_ENABLE
        .scr = saved.scr,
        .dll = saved.dll,
        .dlm = saved.dlm,
        .valid = saved.valid,
    });
    try std.testing.expect(!dst.irq_asserted);
    try std.testing.expect(!dst.thre_pending);
    try std.testing.expectEqual(@as(u8, FCR_ENABLE), dst.fcr);
    try std.testing.expect(!dst.needsIrq());

    try std.testing.expect(dst.enqueueRx('\r'));
    try std.testing.expect(dst.needsIrq());
    try std.testing.expect(dst.takeIrqEdge());
    try std.testing.expect(!dst.takeIrqEdge());
}

test "COM1 IER masks upper bits 4..7 to stay 16550A compliant" {
    const NoopSink = struct {
        pub fn writeByte(_: *@This(), _: u8) void {}
    };

    var serial: Serial = .{};
    var sink: NoopSink = .{};
    serial.handleOut(COM1_BASE + REG_IER, &.{0x55}, &sink);
    var ier: [1]u8 = undefined;
    serial.handleIn(COM1_BASE + REG_IER, &ier);
    try std.testing.expectEqual(@as(u8, 0x05), ier[0]);
    serial.setState(.{ .ier = 0x55, .valid = 1 });
    try std.testing.expectEqual(@as(u8, 0x05), serial.ier);
}
