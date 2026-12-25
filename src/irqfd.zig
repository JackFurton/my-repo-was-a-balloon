//! Pure-Zig Linux `eventfd2` wrapper plus `KVM_IOEVENTFD` / `KVM_IRQFD`
//! ABI definitions and registration helpers (zero libc).
//!
//! All KVM ioctl numbers, flag constants, struct sizes, alignments, and
//! field offsets are verified against host `/usr/include/linux/kvm.h`.

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");

// Linux eventfd2 flags from <sys/eventfd.h>.
pub const EFD_SEMAPHORE: u32 = 0x1;
pub const EFD_NONBLOCK: u32 = 0x800;
pub const EFD_CLOEXEC: u32 = 0x80000;

// KVM ioeventfd flags from <linux/kvm.h>.
pub const KVM_IOEVENTFD_FLAG_DATAMATCH: u32 = 1 << 0;
pub const KVM_IOEVENTFD_FLAG_PIO: u32 = 1 << 1;
pub const KVM_IOEVENTFD_FLAG_DEASSIGN: u32 = 1 << 2;
pub const KVM_IOEVENTFD_FLAG_VIRTIO_CCW_NOTIFY: u32 = 1 << 3;

// KVM irqfd flags from <linux/kvm.h>.
pub const KVM_IRQFD_FLAG_DEASSIGN: u32 = 1 << 0;
pub const KVM_IRQFD_FLAG_RESAMPLE: u32 = 1 << 1;

/// ABI-matched `struct kvm_ioeventfd` (64 bytes, align 8).
pub const IoEventFd = extern struct {
    datamatch: u64 = 0,
    addr: u64 = 0,
    len: u32 = 0,
    fd: i32 = -1,
    flags: u32 = 0,
    pad: [36]u8 = @splat(0),
};

/// ABI-matched `struct kvm_irqfd` (32 bytes, align 4).
pub const IrqFd = extern struct {
    fd: u32 = 0,
    gsi: u32 = 0,
    flags: u32 = 0,
    resamplefd: u32 = 0,
    pad: [16]u8 = @splat(0),
};

// KVM ioctl numbers probed from host /usr/include/linux/kvm.h.
pub const KVM_IOEVENTFD: u32 = kvm.IOW(0x79, IoEventFd);
pub const KVM_IRQFD: u32 = kvm.IOW(0x76, IrqFd);

comptime {
    if (@sizeOf(IoEventFd) != 64) @compileError("IoEventFd must be 64 bytes");
    if (@alignOf(IoEventFd) != 8) @compileError("IoEventFd must be 8-byte aligned");
    if (@offsetOf(IoEventFd, "datamatch") != 0) @compileError("IoEventFd.datamatch offset mismatch");
    if (@offsetOf(IoEventFd, "addr") != 8) @compileError("IoEventFd.addr offset mismatch");
    if (@offsetOf(IoEventFd, "len") != 16) @compileError("IoEventFd.len offset mismatch");
    if (@offsetOf(IoEventFd, "fd") != 20) @compileError("IoEventFd.fd offset mismatch");
    if (@offsetOf(IoEventFd, "flags") != 24) @compileError("IoEventFd.flags offset mismatch");
    if (@offsetOf(IoEventFd, "pad") != 28) @compileError("IoEventFd.pad offset mismatch");

    if (@sizeOf(IrqFd) != 32) @compileError("IrqFd must be 32 bytes");
    if (@alignOf(IrqFd) != 4) @compileError("IrqFd must be 4-byte aligned");
    if (@offsetOf(IrqFd, "fd") != 0) @compileError("IrqFd.fd offset mismatch");
    if (@offsetOf(IrqFd, "gsi") != 4) @compileError("IrqFd.gsi offset mismatch");
    if (@offsetOf(IrqFd, "flags") != 8) @compileError("IrqFd.flags offset mismatch");
    if (@offsetOf(IrqFd, "resamplefd") != 12) @compileError("IrqFd.resamplefd offset mismatch");
    if (@offsetOf(IrqFd, "pad") != 16) @compileError("IrqFd.pad offset mismatch");

    if (KVM_IOEVENTFD != 0x4040ae79) @compileError("KVM_IOEVENTFD mismatch");
    if (KVM_IRQFD != 0x4020ae76) @compileError("KVM_IRQFD mismatch");
}

pub const EventFdError = error{
    EventFdFailed,
    WriteFailed,
    ReadFailed,
    WouldBlock,
    Interrupted,
};

/// Creates a Linux `eventfd2` descriptor.
pub fn eventfd2(initval: u32, flags: u32) EventFdError!linux.fd_t {
    const rc = linux.eventfd(initval, flags);
    if (linux.errno(rc) != .SUCCESS) return error.EventFdFailed;
    return @intCast(rc);
}

/// Closes an `eventfd2` descriptor.
pub fn close(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

/// Adds `value` to the eventfd counter.
pub fn signal(fd: linux.fd_t, value: u64) EventFdError!void {
    const bytes = std.mem.asBytes(&value);
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + done, bytes.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.WriteFailed;
                done += rc;
            },
            .AGAIN => return error.WouldBlock,
            .INTR => return error.Interrupted,
            else => return error.WriteFailed,
        }
    }
}

/// Reads and resets (or decrements under `EFD_SEMAPHORE`) the eventfd counter.
pub fn drain(fd: linux.fd_t) EventFdError!u64 {
    var value: u64 = 0;
    const bytes = std.mem.asBytes(&value);
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.read(fd, bytes.ptr + done, bytes.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.ReadFailed;
                done += rc;
            },
            .AGAIN => return error.WouldBlock,
            .INTR => return error.Interrupted,
            else => return error.ReadFailed,
        }
    }
    return value;
}

/// Registers an ioeventfd binding on a KVM VM file descriptor.
pub fn registerIoEventFd(vm_fd: linux.fd_t, req: IoEventFd) kvm.KvmError!void {
    _ = try kvm.ioctlChecked(vm_fd, KVM_IOEVENTFD, @intFromPtr(&req));
}

/// Deassigns a previously registered ioeventfd binding on a KVM VM descriptor.
pub fn unregisterIoEventFd(vm_fd: linux.fd_t, req: IoEventFd) kvm.KvmError!void {
    var copy = req;
    copy.flags |= KVM_IOEVENTFD_FLAG_DEASSIGN;
    _ = try kvm.ioctlChecked(vm_fd, KVM_IOEVENTFD, @intFromPtr(&copy));
}

/// Registers an irqfd binding on a KVM VM file descriptor.
pub fn registerIrqFd(vm_fd: linux.fd_t, req: IrqFd) kvm.KvmError!void {
    _ = try kvm.ioctlChecked(vm_fd, KVM_IRQFD, @intFromPtr(&req));
}

/// Deassigns a previously registered irqfd binding on a KVM VM descriptor.
pub fn unregisterIrqFd(vm_fd: linux.fd_t, req: IrqFd) kvm.KvmError!void {
    var copy = req;
    copy.flags |= KVM_IRQFD_FLAG_DEASSIGN;
    _ = try kvm.ioctlChecked(vm_fd, KVM_IRQFD, @intFromPtr(&copy));
}

test "KVM ioeventfd and irqfd ioctls, flags, and struct layouts match host headers" {
    try std.testing.expectEqual(@as(u32, 0x4040ae79), KVM_IOEVENTFD);
    try std.testing.expectEqual(@as(u32, 0x4020ae76), KVM_IRQFD);

    try std.testing.expectEqual(@as(u32, 1), KVM_IOEVENTFD_FLAG_DATAMATCH);
    try std.testing.expectEqual(@as(u32, 2), KVM_IOEVENTFD_FLAG_PIO);
    try std.testing.expectEqual(@as(u32, 4), KVM_IOEVENTFD_FLAG_DEASSIGN);
    try std.testing.expectEqual(@as(u32, 8), KVM_IOEVENTFD_FLAG_VIRTIO_CCW_NOTIFY);
    try std.testing.expectEqual(@as(u32, 1), KVM_IRQFD_FLAG_DEASSIGN);
    try std.testing.expectEqual(@as(u32, 2), KVM_IRQFD_FLAG_RESAMPLE);

    try std.testing.expectEqual(@as(u32, 0x1), EFD_SEMAPHORE);
    try std.testing.expectEqual(@as(u32, 0x800), EFD_NONBLOCK);
    try std.testing.expectEqual(@as(u32, 0x80000), EFD_CLOEXEC);

    try std.testing.expectEqual(@as(usize, 64), @sizeOf(IoEventFd));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(IoEventFd));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(IoEventFd, "datamatch"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(IoEventFd, "addr"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(IoEventFd, "len"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(IoEventFd, "fd"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(IoEventFd, "flags"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(IoEventFd, "pad"));

    try std.testing.expectEqual(@as(usize, 32), @sizeOf(IrqFd));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(IrqFd));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(IrqFd, "fd"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(IrqFd, "gsi"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(IrqFd, "flags"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(IrqFd, "resamplefd"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(IrqFd, "pad"));
}

test "live eventfd2 signal and drain round-trip with EFD_NONBLOCK | EFD_CLOEXEC" {
    const fd = try eventfd2(0, EFD_NONBLOCK | EFD_CLOEXEC);
    defer close(fd);

    try std.testing.expectError(error.WouldBlock, drain(fd));

    try signal(fd, 3);
    try signal(fd, 4);
    try std.testing.expectEqual(@as(u64, 7), try drain(fd));
    try std.testing.expectError(error.WouldBlock, drain(fd));
}

test "live eventfd2 semaphore mode decrements by 1" {
    const fd = try eventfd2(0, EFD_NONBLOCK | EFD_CLOEXEC | EFD_SEMAPHORE);
    defer close(fd);

    try signal(fd, 2);
    try std.testing.expectEqual(@as(u64, 1), try drain(fd));
    try std.testing.expectEqual(@as(u64, 1), try drain(fd));
    try std.testing.expectError(error.WouldBlock, drain(fd));
}
