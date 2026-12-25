//! Pure-Zig AF_UNIX client for balloon's live `--api-sock` control protocol (zero libc).
//!
//! Protocol (matches `src/control.zig`):
//!   `status`          -> JSON status snapshot
//!   `inflate <MiB>`   -> increase virtio-balloon target by <MiB>
//!   `deflate <MiB>`   -> decrease virtio-balloon target by <MiB>
//!   `set <MiB>`       -> set exact virtio-balloon target in MiB
//!   `snapshot <path>`     -> save VM snapshot (BLNSNAP1) to <path>
//!   `snapshot-v2 <path>`  -> save sparse VM snapshot (BLNSNAP2) to <path>
//!   `quit`                -> request clean VM shutdown

const std = @import("std");
const linux = std.os.linux;

const MAX_SOCK_PATH_LEN: usize = @typeInfo(@FieldType(linux.sockaddr.un, "path")).array.len;
const MAX_CMD_LEN: usize = 256;

pub const ClientError = error{
    PathTooLong,
    EmptyCommand,
    InvalidArgument,
    CommandTooLong,
    SocketFailed,
    ConnectFailed,
    WriteFailed,
    ReadFailed,
    ReplyTooLarge,
};

fn writeAll(fd: linux.fd_t, data: []const u8) ClientError!void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = linux.write(fd, data[written..].ptr, data.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                written += rc;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn readAll(fd: linux.fd_t, buf: []u8) ClientError![]const u8 {
    var total: usize = 0;
    while (total < buf.len) {
        const rc = linux.read(fd, buf[total..].ptr, buf.len - total);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return buf[0..total];
                total += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }

    // Buffer is full; probe for EOF so we never silently truncate a reply.
    var extra: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &extra, 1);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return buf[0..total];
                return error.ReplyTooLarge;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
}

/// Connects to the AF_UNIX control socket at `sock_path`, sends a single-line
/// command `cmd` (appending `\n`), and reads the full reply into `reply_buf`.
pub fn sendCommand(sock_path: []const u8, cmd: []const u8, reply_buf: []u8) ClientError![]const u8 {
    if (sock_path.len == 0 or sock_path.len >= MAX_SOCK_PATH_LEN) return error.PathTooLong;

    const line = std.mem.trimEnd(u8, cmd, "\r\n");
    if (std.mem.trim(u8, line, " \t").len == 0) return error.EmptyCommand;
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.InvalidArgument;

    const fd_rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
    @memcpy(addr.path[0..sock_path.len], sock_path);

    while (true) {
        const rc = linux.connect(fd, @ptrCast(&addr), @intCast(@sizeOf(linux.sockaddr.un)));
        switch (linux.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.ConnectFailed,
        }
    }

    try writeAll(fd, line);
    try writeAll(fd, "\n");
    return readAll(fd, reply_buf);
}

pub fn status(sock_path: []const u8, reply_buf: []u8) ClientError![]const u8 {
    return sendCommand(sock_path, "status", reply_buf);
}

pub fn inflate(sock_path: []const u8, mib: u32, reply_buf: []u8) ClientError![]const u8 {
    var cmd_buf: [MAX_CMD_LEN]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "inflate {d}", .{mib}) catch return error.CommandTooLong;
    return sendCommand(sock_path, cmd, reply_buf);
}

pub fn deflate(sock_path: []const u8, mib: u32, reply_buf: []u8) ClientError![]const u8 {
    var cmd_buf: [MAX_CMD_LEN]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "deflate {d}", .{mib}) catch return error.CommandTooLong;
    return sendCommand(sock_path, cmd, reply_buf);
}

pub fn set(sock_path: []const u8, mib: u32, reply_buf: []u8) ClientError![]const u8 {
    var cmd_buf: [MAX_CMD_LEN]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "set {d}", .{mib}) catch return error.CommandTooLong;
    return sendCommand(sock_path, cmd, reply_buf);
}

pub fn snapshot(sock_path: []const u8, snap_path: []const u8, reply_buf: []u8) ClientError![]const u8 {
    if (std.mem.trim(u8, snap_path, " \t\r\n").len == 0) return error.InvalidArgument;
    if (std.mem.indexOfAny(u8, snap_path, "\r\n") != null) return error.InvalidArgument;
    var cmd_buf: [MAX_CMD_LEN]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "snapshot {s}", .{snap_path}) catch return error.CommandTooLong;
    return sendCommand(sock_path, cmd, reply_buf);
}

pub fn snapshotV2(sock_path: []const u8, snap_path: []const u8, reply_buf: []u8) ClientError![]const u8 {
    if (std.mem.trim(u8, snap_path, " \t\r\n").len == 0) return error.InvalidArgument;
    if (std.mem.indexOfAny(u8, snap_path, "\r\n") != null) return error.InvalidArgument;
    var cmd_buf: [MAX_CMD_LEN]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "snapshot-v2 {s}", .{snap_path}) catch return error.CommandTooLong;
    return sendCommand(sock_path, cmd, reply_buf);
}

pub fn quit(sock_path: []const u8, reply_buf: []u8) ClientError![]const u8 {
    return sendCommand(sock_path, "quit", reply_buf);
}

test "sendCommand rejects invalid socket paths and commands" {
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.PathTooLong, sendCommand("", "status", &buf));
    const long_path: [MAX_SOCK_PATH_LEN]u8 = @splat('a');
    try std.testing.expectError(error.PathTooLong, sendCommand(&long_path, "status", &buf));
    try std.testing.expectError(error.EmptyCommand, sendCommand("/tmp/missing.sock", "", &buf));
    try std.testing.expectError(error.EmptyCommand, sendCommand("/tmp/missing.sock", "  \t\r\n", &buf));
    try std.testing.expectError(error.InvalidArgument, sendCommand("/tmp/missing.sock", "status\nquit", &buf));
    try std.testing.expectError(error.InvalidArgument, snapshot("/tmp/missing.sock", "  ", &buf));
    try std.testing.expectError(error.InvalidArgument, snapshot("/tmp/missing.sock", "/tmp/a\nb", &buf));
    try std.testing.expectError(error.InvalidArgument, snapshotV2("/tmp/missing.sock", "  ", &buf));
    try std.testing.expectError(error.InvalidArgument, snapshotV2("/tmp/missing.sock", "/tmp/a\nb", &buf));
    try std.testing.expectError(error.ConnectFailed, sendCommand("/tmp/balloon-does-not-exist-987654.sock", "status", &buf));
}

test "ctl_client live round-trip against ControlServer for all commands" {
    const control = @import("control.zig");

    var path_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&path_buf, "/tmp/balloon-ctl-client-{d}.sock", .{linux.getpid()});

    var server = try control.ControlServer.bind(sock_path);
    defer server.close();

    const MockHandler = struct {
        target_mib: u32 = 0,
        last_snapshot: [64]u8 = @splat(0),
        last_snapshot_len: usize = 0,
        last_snapshot_v2: [64]u8 = @splat(0),
        last_snapshot_v2_len: usize = 0,
        quit_requested: bool = false,

        pub fn handleControl(self: *@This(), cmd: control.Command, reply_buf: []u8) []const u8 {
            switch (cmd) {
                .status => {
                    return control.formatStatusJson(reply_buf, .{
                        .mem_mib = 128,
                        .balloon_target_pages = self.target_mib * 256,
                        .balloon_actual_pages = self.target_mib * 256,
                        .inflated_pages = 0,
                        .deflated_pages = 0,
                        .reclaim_calls = 0,
                        .blk_requests = 0,
                        .blk_bytes_read = 0,
                        .blk_bytes_written = 0,
                        .rng_bytes = 0,
                        .net_rx_packets = 0,
                        .net_tx_packets = 0,
                        .net_rx_dropped = 0,
                        .net_tx_dropped = 0,
                        .serial_tx = 42,
                        .serial_rx = 7,
                    }) catch "";
                },
                .inflate_mib => |m| {
                    self.target_mib += m;
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.target_mib * 256}) catch "";
                },
                .deflate_mib => |m| {
                    self.target_mib -|= m;
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.target_mib * 256}) catch "";
                },
                .set_mib => |m| {
                    self.target_mib = m;
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"balloon_target_pages\":{d}}}\n", .{self.target_mib * 256}) catch "";
                },
                .snapshot => |p| {
                    const n = @min(p.len, self.last_snapshot.len);
                    @memcpy(self.last_snapshot[0..n], p[0..n]);
                    self.last_snapshot_len = n;
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"snapshot\":\"{s}\"}}\n", .{p}) catch "";
                },
                .snapshot_v2 => |p| {
                    const n = @min(p.len, self.last_snapshot_v2.len);
                    @memcpy(self.last_snapshot_v2[0..n], p[0..n]);
                    self.last_snapshot_v2_len = n;
                    return std.fmt.bufPrint(reply_buf, "{{\"ok\":true,\"format\":\"BLNSNAP2\",\"snapshot\":\"{s}\"}}\n", .{p}) catch "";
                },
                .quit => {
                    self.quit_requested = true;
                    return "{\"ok\":true,\"quitting\":true}\n";
                },
            }
        }
    };

    const ClientState = struct {
        sock: []const u8,
        err: ?anyerror = null,
        inflate_reply: [128]u8 = undefined,
        inflate_len: usize = 0,
        deflate_reply: [128]u8 = undefined,
        deflate_len: usize = 0,
        set_reply: [128]u8 = undefined,
        set_len: usize = 0,
        snap_reply: [128]u8 = undefined,
        snap_len: usize = 0,
        snap2_reply: [128]u8 = undefined,
        snap2_len: usize = 0,
        status_reply: [512]u8 = undefined,
        status_len: usize = 0,
        bad_reply: [128]u8 = undefined,
        bad_len: usize = 0,
        quit_reply: [128]u8 = undefined,
        quit_len: usize = 0,

        fn run(self: *@This()) void {
            self.inflate_len = (inflate(self.sock, 32, &self.inflate_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.deflate_len = (deflate(self.sock, 8, &self.deflate_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.set_len = (set(self.sock, 64, &self.set_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.snap_len = (snapshot(self.sock, "/tmp/test.snap", &self.snap_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.snap2_len = (snapshotV2(self.sock, "/tmp/test.snap2", &self.snap2_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.status_len = (status(self.sock, &self.status_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            // Verify trailing newline is handled cleanly and server errors propagate verbatim.
            self.bad_len = (sendCommand(self.sock, "bogus 1\n", &self.bad_reply) catch |e| {
                self.err = e;
                return;
            }).len;
            self.quit_len = (quit(self.sock, &self.quit_reply) catch |e| {
                self.err = e;
                return;
            }).len;
        }
    };

    var handler: MockHandler = .{};
    var client: ClientState = .{ .sock = sock_path };
    const thread = try std.Thread.spawn(.{}, ClientState.run, .{&client});

    var pfd = [1]linux.pollfd{.{
        .fd = server.fd,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    var handled: usize = 0;
    while (handled < 8) : (handled += 1) {
        pfd[0].revents = 0;
        const prc = linux.poll(&pfd, 1, 2000);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(prc));
        try std.testing.expect(prc > 0);
        server.pollOnce(&handler);
    }

    thread.join();
    if (client.err) |e| return e;

    try std.testing.expectEqualStrings("{\"ok\":true,\"balloon_target_pages\":8192}\n", client.inflate_reply[0..client.inflate_len]);
    try std.testing.expectEqualStrings("{\"ok\":true,\"balloon_target_pages\":6144}\n", client.deflate_reply[0..client.deflate_len]);
    try std.testing.expectEqualStrings("{\"ok\":true,\"balloon_target_pages\":16384}\n", client.set_reply[0..client.set_len]);
    try std.testing.expectEqualStrings("{\"ok\":true,\"snapshot\":\"/tmp/test.snap\"}\n", client.snap_reply[0..client.snap_len]);
    try std.testing.expectEqualStrings("{\"ok\":true,\"format\":\"BLNSNAP2\",\"snapshot\":\"/tmp/test.snap2\"}\n", client.snap2_reply[0..client.snap2_len]);
    try std.testing.expect(std.mem.indexOf(u8, client.status_reply[0..client.status_len], "\"mem_mib\":128") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.status_reply[0..client.status_len], "\"balloon_target_pages\":16384") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.status_reply[0..client.status_len], "\"serial_tx\":42") != null);
    try std.testing.expectEqualStrings("{\"error\":\"UnknownCommand\"}\n", client.bad_reply[0..client.bad_len]);
    try std.testing.expectEqualStrings("{\"ok\":true,\"quitting\":true}\n", client.quit_reply[0..client.quit_len]);

    try std.testing.expectEqual(@as(u32, 64), handler.target_mib);
    try std.testing.expectEqualStrings("/tmp/test.snap", handler.last_snapshot[0..handler.last_snapshot_len]);
    try std.testing.expectEqualStrings("/tmp/test.snap2", handler.last_snapshot_v2[0..handler.last_snapshot_v2_len]);
    try std.testing.expect(handler.quit_requested);
}

test "sendCommand returns ReplyTooLarge when reply buffer is too small" {
    const control = @import("control.zig");

    var path_buf: [64]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&path_buf, "/tmp/balloon-ctl-small-{d}.sock", .{linux.getpid()});

    var server = try control.ControlServer.bind(sock_path);
    defer server.close();

    const TinyHandler = struct {
        pub fn handleControl(_: *@This(), _: control.Command, _: []u8) []const u8 {
            return "{\"ok\":true,\"balloon_target_pages\":256}\n";
        }
    };

    const ClientState = struct {
        sock: []const u8,
        result: ?ClientError = null,
        fn run(self: *@This()) void {
            var tiny: [8]u8 = undefined;
            _ = sendCommand(self.sock, "status", &tiny) catch |e| {
                self.result = e;
            };
        }
    };

    var handler: TinyHandler = .{};
    var client: ClientState = .{ .sock = sock_path };
    const thread = try std.Thread.spawn(.{}, ClientState.run, .{&client});

    var pfd = [1]linux.pollfd{.{
        .fd = server.fd,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    const prc = linux.poll(&pfd, 1, 2000);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(prc));
    try std.testing.expect(prc > 0);
    server.pollOnce(&handler);

    thread.join();
    try std.testing.expectEqual(@as(?ClientError, error.ReplyTooLarge), client.result);
}
