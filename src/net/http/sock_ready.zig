const std = @import("std");
const builtin = @import("builtin");

// Whether a socket has something to read, or was closed or reset, within `ms` (0 asks without
// waiting). Null when the question itself failed.
pub fn readable(fd: std.posix.fd_t, ms: u31) ?bool {
    if (builtin.os.tag == .windows) return afd_readable(fd, ms);
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, ms) catch return null;
    return n > 0;
}

// On Windows std's socket is a bare \Device\Afd handle that ws2_32 keeps no record of, so
// WSAPoll and select refuse it (WSAENOTSOCK). The driver's own poll is asked instead, the
// call those two are built on.
const windows = std.os.windows;

const AFD_POLL_RECEIVE = 0x0001;
const AFD_POLL_DISCONNECT = 0x0008;
const AFD_POLL_ABORT = 0x0010;
const AFD_POLL_LOCAL_CLOSE = 0x0020;
const IOCTL_AFD_POLL: u32 = 0x00012024;
const EVENT_ALL_ACCESS: u32 = 0x001F0003;

const AfdPollHandle = extern struct { handle: windows.HANDLE, events: u32, status: windows.NTSTATUS };
const AfdPollInfo = extern struct { timeout: i64, count: u32, exclusive: u32, handles: [1]AfdPollHandle };

fn afd_readable(fd: windows.HANDLE, ms: u31) ?bool {
    const ntdll = windows.ntdll;
    // The handle is opened for overlapped use, so the call may come back pending: an event of
    // its own says when it is done.
    var event: windows.HANDLE = undefined;
    if (ntdll.NtCreateEvent(&event, @bitCast(EVENT_ALL_ACCESS), null, .Notification, .FALSE) != .SUCCESS) return null;
    defer _ = ntdll.NtClose(event);
    var info: AfdPollInfo = .{
        // Relative, in 100 ns units.
        .timeout = -@as(i64, ms) * 10_000,
        .count = 1,
        .exclusive = 0,
        .handles = .{.{
            .handle = fd,
            .events = AFD_POLL_RECEIVE | AFD_POLL_DISCONNECT | AFD_POLL_ABORT | AFD_POLL_LOCAL_CLOSE,
            .status = .SUCCESS,
        }},
    };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var status = ntdll.NtDeviceIoControlFile(fd, event, null, null, &iosb, @bitCast(IOCTL_AFD_POLL), &info, @sizeOf(AfdPollInfo), &info, @sizeOf(AfdPollInfo));
    if (status == .PENDING) {
        // `info` and `iosb` belong to the driver until the event is set: never leave before.
        while (ntdll.NtWaitForSingleObject(event, .FALSE, null) != .SUCCESS) {}
        status = iosb.u.Status;
    }
    return switch (status) {
        .SUCCESS => info.count > 0,
        .TIMEOUT => false,
        else => null,
    };
}

comptime {
    std.debug.assert(@sizeOf(AfdPollInfo) == 8 + 4 + 4 + @sizeOf(AfdPollHandle));
    std.debug.assert(@sizeOf(AfdPollHandle) == @sizeOf(usize) + 8);
}

test "a socket reads as quiet until its peer writes, and as readable once the peer is gone" {
    const io = std.testing.io;
    const any = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    const to = try std.Io.net.IpAddress.parseIp4("127.0.0.1", server.socket.address.getPort());
    const client = try to.connect(io, .{ .mode = .stream });
    var client_open = true;
    defer if (client_open) client.close(io);
    const peer = try server.accept(io);
    defer peer.close(io);

    try std.testing.expectEqual(@as(?bool, false), readable(peer.socket.handle, 0));
    try std.testing.expectEqual(@as(?bool, false), readable(peer.socket.handle, 50));
    var wbuf: [16]u8 = undefined;
    var w = client.writer(io, &wbuf);
    try w.interface.writeAll("x");
    try w.interface.flush();
    try std.testing.expectEqual(@as(?bool, true), readable(peer.socket.handle, 2000));
    var rbuf: [16]u8 = undefined;
    var r = peer.reader(io, &rbuf);
    _ = try r.interface.take(1);
    try std.testing.expectEqual(@as(?bool, false), readable(peer.socket.handle, 0));
    client.close(io);
    client_open = false;
    try std.testing.expectEqual(@as(?bool, true), readable(peer.socket.handle, 2000));
}
