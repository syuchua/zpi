const std = @import("std");

/// Query the connected socket. A pre-connect DNS result is insufficient.
pub fn connectedPeer(stream: std.Io.net.Stream) !std.Io.net.IpAddress {
    // Zig 0.17 opens AFD handles directly. Require a verified peer query
    // for these handles before enabling peer-checked requests on Windows.
    if (comptime @import("builtin").os.tag == .windows) return error.PeerUnavailable;
    var storage: std.posix.sockaddr.storage = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.storage);
    std.posix.getpeername(stream.socket.handle, @ptrCast(&storage), &len) catch return error.PeerUnavailable;
    switch (storage.family) {
        std.posix.AF.INET => {
            const in: *const std.posix.sockaddr.in = @ptrCast(@alignCast(&storage));
            const bytes: *const [4]u8 = @ptrCast(&in.addr);
            return .{ .ip4 = .{ .bytes = bytes.*, .port = std.mem.bigToNative(u16, in.port) } };
        },
        std.posix.AF.INET6 => {
            const in6: *const std.posix.sockaddr.in6 = @ptrCast(@alignCast(&storage));
            return .{ .ip6 = .{ .bytes = in6.addr, .port = std.mem.bigToNative(u16, in6.port) } };
        },
        else => return error.PeerUnavailable,
    }
}
