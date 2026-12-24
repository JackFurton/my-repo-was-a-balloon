//! Raw-mode terminal guard for interactive guest serial consoles (pure Zig, zero libc).

const std = @import("std");
const linux = std.os.linux;

/// Returns a copy of `orig` configured for raw serial console I/O
/// (matching POSIX `cfmakeraw`, plus disabling XON/XOFF in both directions).
pub fn applyRawFlags(orig: linux.termios) linux.termios {
    var raw = orig;

    // Input: disable break handling, parity marking, 8th-bit stripping,
    // CR/NL translation, and software flow control (pass Ctrl-S/Ctrl-Q through).
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.iflag.IXOFF = false;
    raw.iflag.IXANY = false;

    // Output: disable post-processing so guest CR/LF and ANSI escapes pass verbatim.
    raw.oflag.OPOST = false;

    // Control: 8-bit characters, no parity.
    raw.cflag.PARENB = false;
    raw.cflag.CSIZE = .CS8;

    // Local: disable echo, canonical line buffering, signal keys (Ctrl-C/Z/\), and extensions.
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;

    // Return each byte immediately as it arrives.
    raw.cc[@backingInt(linux.V.MIN)] = 1;
    raw.cc[@backingInt(linux.V.TIME)] = 0;

    return raw;
}

pub const ESCAPE_BYTE: u8 = 0x01; // Ctrl-A
pub const ESCAPE_HELP: []const u8 = "\r\n[balloon] Ctrl-A x: quit, Ctrl-A a: send Ctrl-A, Ctrl-A h: help\r\n";

pub const EscapeAction = union(enum) {
    none,
    quit,
    help,
    forward_one: u8,
    forward_two: [2]u8,
};

/// Minimal QEMU-style `Ctrl-A` escape parser for interactive raw serial consoles.
pub const EscapeState = struct {
    escaped: bool = false,

    pub fn feed(self: *EscapeState, byte: u8) EscapeAction {
        if (!self.escaped) {
            if (byte == ESCAPE_BYTE) {
                self.escaped = true;
                return .none;
            }
            return .{ .forward_one = byte };
        }

        self.escaped = false;
        return switch (byte) {
            'x', 'X' => .quit,
            'h' => .help,
            'a', ESCAPE_BYTE => .{ .forward_one = ESCAPE_BYTE },
            else => .{ .forward_two = .{ ESCAPE_BYTE, byte } },
        };
    }
};

/// RAII-style guard that restores saved terminal attributes on `restore()`.
pub const RawGuard = struct {
    fd: linux.fd_t,
    orig: linux.termios,
    active: bool = true,

    /// Restores the original terminal attributes. Safe to call more than once.
    pub fn restore(self: *RawGuard) void {
        if (!self.active) return;
        _ = linux.tcsetattr(self.fd, .NOW, &self.orig);
        self.active = false;
    }
};

/// Switches `fd` into raw mode and returns a guard to restore it later.
/// Returns `null` if `fd` is invalid, not a TTY (e.g. a pipe or redirected file),
/// or if updating terminal attributes fails.
pub fn enableRawMode(fd: linux.fd_t) ?RawGuard {
    if (fd < 0) return null;

    var orig: linux.termios = undefined;
    if (linux.errno(linux.tcgetattr(fd, &orig)) != .SUCCESS) return null;

    const raw = applyRawFlags(orig);
    if (linux.errno(linux.tcsetattr(fd, .NOW, &raw)) != .SUCCESS) return null;

    return .{
        .fd = fd,
        .orig = orig,
        .active = true,
    };
}

test "applyRawFlags clears cooked flags, enables 8-bit raw mode, and preserves unrelated fields" {
    var orig = std.mem.zeroes(linux.termios);
    orig.iflag.IGNBRK = true;
    orig.iflag.BRKINT = true;
    orig.iflag.PARMRK = true;
    orig.iflag.ISTRIP = true;
    orig.iflag.INLCR = true;
    orig.iflag.IGNCR = true;
    orig.iflag.ICRNL = true;
    orig.iflag.IXON = true;
    orig.iflag.IXOFF = true;
    orig.iflag.IXANY = true;
    orig.iflag.IUTF8 = true;

    orig.oflag.OPOST = true;
    orig.oflag.ONLCR = true;

    orig.cflag.PARENB = true;
    orig.cflag.CSIZE = .CS7;
    orig.cflag.CREAD = true;
    orig.cflag.CLOCAL = true;
    orig.cflag.CSTOPB = true;

    orig.lflag.ECHO = true;
    orig.lflag.ECHONL = true;
    orig.lflag.ICANON = true;
    orig.lflag.ISIG = true;
    orig.lflag.IEXTEN = true;

    orig.line = 3;
    orig.cc[@backingInt(linux.V.INTR)] = 0x03;
    orig.cc[@backingInt(linux.V.EOF)] = 0x04;
    orig.cc[@backingInt(linux.V.MIN)] = 5;
    orig.cc[@backingInt(linux.V.TIME)] = 10;
    orig.ispeed = .B115200;
    orig.ospeed = .B115200;

    const raw = applyRawFlags(orig);

    // Cleared input flags
    try std.testing.expect(!raw.iflag.IGNBRK);
    try std.testing.expect(!raw.iflag.BRKINT);
    try std.testing.expect(!raw.iflag.PARMRK);
    try std.testing.expect(!raw.iflag.ISTRIP);
    try std.testing.expect(!raw.iflag.INLCR);
    try std.testing.expect(!raw.iflag.IGNCR);
    try std.testing.expect(!raw.iflag.ICRNL);
    try std.testing.expect(!raw.iflag.IXON);
    try std.testing.expect(!raw.iflag.IXOFF);
    try std.testing.expect(!raw.iflag.IXANY);
    // Preserved input flag
    try std.testing.expect(raw.iflag.IUTF8);

    // Cleared output post-processing
    try std.testing.expect(!raw.oflag.OPOST);
    try std.testing.expect(raw.oflag.ONLCR);

    // Control flags
    try std.testing.expect(!raw.cflag.PARENB);
    try std.testing.expectEqual(linux.CSIZE.CS8, raw.cflag.CSIZE);
    try std.testing.expect(raw.cflag.CREAD);
    try std.testing.expect(raw.cflag.CLOCAL);
    try std.testing.expect(raw.cflag.CSTOPB);

    // Cleared local flags
    try std.testing.expect(!raw.lflag.ECHO);
    try std.testing.expect(!raw.lflag.ECHONL);
    try std.testing.expect(!raw.lflag.ICANON);
    try std.testing.expect(!raw.lflag.ISIG);
    try std.testing.expect(!raw.lflag.IEXTEN);

    // Control characters and preserved metadata
    try std.testing.expectEqual(@as(linux.cc_t, 1), raw.cc[@backingInt(linux.V.MIN)]);
    try std.testing.expectEqual(@as(linux.cc_t, 0), raw.cc[@backingInt(linux.V.TIME)]);
    try std.testing.expectEqual(@as(linux.cc_t, 0x03), raw.cc[@backingInt(linux.V.INTR)]);
    try std.testing.expectEqual(@as(linux.cc_t, 0x04), raw.cc[@backingInt(linux.V.EOF)]);
    try std.testing.expectEqual(@as(linux.cc_t, 3), raw.line);
    try std.testing.expectEqual(linux.speed_t.B115200, raw.ispeed);
    try std.testing.expectEqual(linux.speed_t.B115200, raw.ospeed);

    // Idempotent
    try std.testing.expectEqual(raw, applyRawFlags(raw));
}

test "enableRawMode returns null gracefully for non-TTY and invalid fds" {
    try std.testing.expectEqual(@as(?RawGuard, null), enableRawMode(-1));

    var fds: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[0]);
    defer _ = linux.close(fds[1]);

    try std.testing.expectEqual(@as(?RawGuard, null), enableRawMode(fds[0]));
    try std.testing.expectEqual(@as(?RawGuard, null), enableRawMode(fds[1]));
}

test "RawGuard.restore is a safe no-op when inactive" {
    var guard: RawGuard = .{
        .fd = -1,
        .orig = std.mem.zeroes(linux.termios),
        .active = false,
    };
    guard.restore();
    try std.testing.expect(!guard.active);
    guard.restore();
    try std.testing.expect(!guard.active);
}

test "EscapeState handles normal passthrough, quit, literal Ctrl-A, help, and unknown bytes" {
    var esc: EscapeState = .{};

    // Normal passthrough
    try std.testing.expectEqual(EscapeAction{ .forward_one = 'l' }, esc.feed('l'));
    try std.testing.expectEqual(EscapeAction{ .forward_one = 's' }, esc.feed('s'));
    try std.testing.expectEqual(EscapeAction{ .forward_one = 0x03 }, esc.feed(0x03));
    try std.testing.expectEqual(EscapeAction{ .forward_one = '\r' }, esc.feed('\r'));
    try std.testing.expect(!esc.escaped);

    // Ctrl-A x / Ctrl-A X -> quit
    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expect(esc.escaped);
    try std.testing.expectEqual(EscapeAction.quit, esc.feed('x'));
    try std.testing.expect(!esc.escaped);

    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expectEqual(EscapeAction.quit, esc.feed('X'));
    try std.testing.expect(!esc.escaped);

    // Ctrl-A a / Ctrl-A Ctrl-A -> single literal 0x01
    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expectEqual(EscapeAction{ .forward_one = ESCAPE_BYTE }, esc.feed('a'));
    try std.testing.expect(!esc.escaped);

    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expectEqual(EscapeAction{ .forward_one = ESCAPE_BYTE }, esc.feed(ESCAPE_BYTE));
    try std.testing.expect(!esc.escaped);

    // Ctrl-A h -> help
    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expectEqual(EscapeAction.help, esc.feed('h'));
    try std.testing.expect(!esc.escaped);

    // Ctrl-A z -> forward 0x01 followed by 'z'
    try std.testing.expectEqual(EscapeAction.none, esc.feed(ESCAPE_BYTE));
    try std.testing.expectEqual(EscapeAction{ .forward_two = .{ ESCAPE_BYTE, 'z' } }, esc.feed('z'));
    try std.testing.expect(!esc.escaped);

    // Byte after unknown escape passes through normally
    try std.testing.expectEqual(EscapeAction{ .forward_one = 'q' }, esc.feed('q'));
}
