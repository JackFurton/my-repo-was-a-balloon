//! Non-blocking UNIX domain socket control API (Firecracker-style live VM control).
//!
//! Protocol: single-line text commands over AF_UNIX stream socket:
//!   `status`          -> JSON snapshot of memory, balloon, block, rng, serial counters
//!   `inflate <MiB>`   -> increase virtio-balloon target by <MiB>
//!   `deflate <MiB>`   -> decrease virtio-balloon target by <MiB> (saturating at 0)
//!   `set <MiB>`           -> set exact virtio-balloon target in MiB
//!   `snapshot <path>`     -> save VM snapshot (BLNSNAP1) to <path>
//!   `snapshot-v2 <path>`  -> save sparse VM snapshot (BLNSNAP2) to <path>
//!   `quit`                -> request clean VM shutdown

const std = @import("std");
const linux = std.os.linux;

pub const Command = union(enum) {
    status: void,
    inflate_mib: u32,
    deflate_mib: u32,
    set_mib: u32,
    snapshot: []const u8,
    snapshot_v2: []const u8,
    quit: void,
};

pub const ParseError = error{
    Empty,
    UnknownCommand,
    InvalidNumber,
};

pub fn parseCommand(raw: []const u8) ParseError!Command {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.Empty;

    if (std.mem.eql(u8, trimmed, "status")) return .status;
    if (std.mem.eql(u8, trimmed, "quit")) return .quit;

    if (std.mem.indexOfScalar(u8, trimmed, ' ')) |sp| {
        const verb = trimmed[0..sp];
        const arg = std.mem.trim(u8, trimmed[sp + 1 ..], " \t");
        if (std.mem.eql(u8, verb, "snapshot")) {
            if (arg.len == 0) return error.UnknownCommand;
            return .{ .snapshot = arg };
        }
        if (std.mem.eql(u8, verb, "snapshot-v2")) {
            if (arg.len == 0) return error.UnknownCommand;
            return .{ .snapshot_v2 = arg };
        }
        const val = std.fmt.parseInt(u32, arg, 10) catch return error.InvalidNumber;
        if (std.mem.eql(u8, verb, "inflate")) return .{ .inflate_mib = val };
        if (std.mem.eql(u8, verb, "deflate")) return .{ .deflate_mib = val };
        if (std.mem.eql(u8, verb, "set")) return .{ .set_mib = val };
    }
    return error.UnknownCommand;
}

pub const StatusSnapshot = struct {
    mem_mib: usize,
    balloon_target_pages: u32,
    balloon_actual_pages: u32,
    inflated_pages: u64,
    deflated_pages: u64,
    reclaim_calls: u64,
    blk_requests: u64,
    blk_bytes_read: u64,
    blk_bytes_written: u64,
    rng_bytes: u64,
    net_rx_packets: u64,
    net_tx_packets: u64,
    net_rx_dropped: u64,
    net_tx_dropped: u64,
    serial_tx: usize,
    serial_rx: usize,
};

pub fn formatStatusJson(buf: []u8, s: StatusSnapshot) ![]const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"mem_mib\":{d},\"balloon_target_pages\":{d},\"balloon_actual_pages\":{d},\"inflated_pages\":{d},\"deflated_pages\":{d},\"reclaim_calls\":{d},\"blk_requests\":{d},\"blk_bytes_read\":{d},\"blk_bytes_written\":{d},\"rng_bytes\":{d},\"net_rx_packets\":{d},\"net_tx_packets\":{d},\"net_rx_dropped\":{d},\"net_tx_dropped\":{d},\"serial_tx\":{d},\"serial_rx\":{d}}}\n",
        .{
            s.mem_mib,
            s.balloon_target_pages,
            s.balloon_actual_pages,
            s.inflated_pages,
            s.deflated_pages,
            s.reclaim_calls,
            s.blk_requests,
            s.blk_bytes_read,
            s.blk_bytes_written,
            s.rng_bytes,
            s.net_rx_packets,
            s.net_tx_packets,
            s.net_rx_dropped,
            s.net_tx_dropped,
            s.serial_tx,
            s.serial_rx,
        },
    );
}

pub const SocketError = error{
    PathTooLong,
    SocketFailed,
    BindFailed,
    ListenFailed,
};

pub const ControlServer = struct {
    fd: linux.fd_t,
    path_buf: [108]u8 = @splat(0),
    path_len: usize = 0,

    pub fn bind(path: []const u8) SocketError!ControlServer {
        if (path.len == 0 or path.len >= 108) return error.PathTooLong;

        var self: ControlServer = .{ .fd = -1 };
        @memcpy(self.path_buf[0..path.len], path);
        self.path_buf[path.len] = 0;
        self.path_len = path.len;

        const path_z: [*:0]const u8 = @ptrCast(&self.path_buf);
        // Remove any stale socket file at the same path.
        _ = linux.unlink(path_z);

        const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return error.SocketFailed;
        self.fd = @intCast(fd_rc);
        errdefer self.close();

        var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        @memcpy(addr.path[0..path.len], path);

        const bind_rc = linux.bind(self.fd, @ptrCast(&addr), @intCast(@sizeOf(linux.sockaddr.un)));
        if (linux.errno(bind_rc) != .SUCCESS) return error.BindFailed;

        const listen_rc = linux.listen(self.fd, 8);
        if (linux.errno(listen_rc) != .SUCCESS) return error.ListenFailed;

        return self;
    }

    pub fn close(self: *ControlServer) void {
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
        if (self.path_len > 0) {
            const path_z: [*:0]const u8 = @ptrCast(&self.path_buf);
            _ = linux.unlink(path_z);
            self.path_len = 0;
        }
    }

    /// Non-blocking accept of one client connection, invokes `handler(cmd, reply_buf)`.
    pub fn pollOnce(self: *ControlServer, handler: anytype) void {
        const client_rc = linux.accept4(self.fd, null, null, linux.SOCK.CLOEXEC);
        if (linux.errno(client_rc) != .SUCCESS) return;
        const client_fd: linux.fd_t = @intCast(client_rc);
        defer _ = linux.close(client_fd);

        var req_buf: [256]u8 = undefined;
        const n_rc = linux.read(client_fd, &req_buf, req_buf.len);
        if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) return;

        var reply_buf: [512]u8 = undefined;
        const cmd = parseCommand(req_buf[0..n_rc]) catch |err| {
            const msg = std.fmt.bufPrint(&reply_buf, "{{\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch return;
            _ = linux.write(client_fd, msg.ptr, msg.len);
            return;
        };

        const reply = handler.handleControl(cmd, &reply_buf);
        if (reply.len > 0) {
            _ = linux.write(client_fd, reply.ptr, reply.len);
        }
    }
};

test "parseCommand parses valid and rejects invalid control commands" {
    try std.testing.expectEqual(Command.status, try parseCommand("status\n"));
    try std.testing.expectEqual(Command.quit, try parseCommand("  quit  \r\n"));
    try std.testing.expectEqual(Command{ .inflate_mib = 64 }, try parseCommand("inflate 64\n"));
    try std.testing.expectEqual(Command{ .deflate_mib = 16 }, try parseCommand("deflate 16"));
    try std.testing.expectEqual(Command{ .set_mib = 128 }, try parseCommand("set 128\n"));
    const snap_cmd = try parseCommand("snapshot /tmp/vm.snap\n");
    try std.testing.expectEqualStrings("/tmp/vm.snap", snap_cmd.snapshot);
    const snap2_cmd = try parseCommand("snapshot-v2 /tmp/vm.snap2\n");
    try std.testing.expectEqualStrings("/tmp/vm.snap2", snap2_cmd.snapshot_v2);
    try std.testing.expectError(error.UnknownCommand, parseCommand("snapshot-v2   \n"));
    try std.testing.expectError(error.Empty, parseCommand("  \n"));
    try std.testing.expectError(error.InvalidNumber, parseCommand("inflate nope"));
    try std.testing.expectError(error.UnknownCommand, parseCommand("explode 99"));
}

test "ControlServer handles live UNIX socket command round-trip" {
    const sock_path = "/tmp/balloon-ctrl-test.sock";
    var server = try ControlServer.bind(sock_path);
    defer server.close();

    // Connect a client socket and send "inflate 32\n".
    const c_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(c_rc));
    const client_fd: linux.fd_t = @intCast(c_rc);
    defer _ = linux.close(client_fd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..sock_path.len], sock_path);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.connect(client_fd, @ptrCast(&addr), @intCast(@sizeOf(linux.sockaddr.un)))));
    const req = "inflate 32\n";
    _ = linux.write(client_fd, req.ptr, req.len);

    const Handler = struct {
        target_mib: u32 = 0,
        pub fn handleControl(self: *@This(), cmd: Command, buf: []u8) []const u8 {
            switch (cmd) {
                .inflate_mib => |m| self.target_mib += m,
                else => {},
            }
            return std.fmt.bufPrint(buf, "{{\"target_mib\":{d}}}\n", .{self.target_mib}) catch "";
        }
    };
    var handler: Handler = .{};
    server.pollOnce(&handler);

    try std.testing.expectEqual(@as(u32, 32), handler.target_mib);
    var resp: [128]u8 = undefined;
    const rn = linux.read(client_fd, &resp, resp.len);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rn));
    try std.testing.expectEqualStrings("{\"target_mib\":32}\n", resp[0..rn]);
}

test "formatStatusJson includes net drop counters" {
    var buf: [512]u8 = undefined;
    const json = try formatStatusJson(&buf, .{
        .mem_mib = 64,
        .balloon_target_pages = 0,
        .balloon_actual_pages = 0,
        .inflated_pages = 0,
        .deflated_pages = 0,
        .reclaim_calls = 0,
        .blk_requests = 0,
        .blk_bytes_read = 0,
        .blk_bytes_written = 0,
        .rng_bytes = 0,
        .net_rx_packets = 10,
        .net_tx_packets = 20,
        .net_rx_dropped = 3,
        .net_tx_dropped = 4,
        .serial_tx = 5,
        .serial_rx = 6,
    });
    try std.testing.expect(std.mem.indexOf(u8, json, "\"net_rx_dropped\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"net_tx_dropped\":4") != null);
}
