const std = @import("std");
const builtin = @import("builtin");

const AF_INET: u32 = 2;
const AF_INET6: u32 = 23;
const TCP_TABLE_OWNER_PID_CONNECTIONS: u32 = 4;
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;
const ERROR_IO_PENDING: u32 = 997;
const IOCTL_AFD_GET_ADDRESS: u32 = 0x0001202F;

const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?std.os.windows.HANDLE = null,
};

const WinSockAddrIn = extern struct {
    family: u16,
    port: u16,
    addr: [4]u8,
    zero: [8]u8,
};

const WinSockAddrIn6 = extern struct {
    family: u16,
    port: u16,
    flowinfo: u32,
    addr: [16]u8,
    scope_id: u32,
};

const MIB_TCPROW_OWNER_PID = extern struct {
    dwState: u32,
    dwLocalAddr: u32,
    dwLocalPort: u32,
    dwRemoteAddr: u32,
    dwRemotePort: u32,
    dwOwningPid: u32,
};

const MIB_TCP6ROW_OWNER_PID = extern struct {
    ucLocalAddr: [16]u8,
    dwLocalScopeId: u32,
    dwLocalPort: u32,
    ucRemoteAddr: [16]u8,
    dwRemoteScopeId: u32,
    dwRemotePort: u32,
    dwState: u32,
    dwOwningPid: u32,
};

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn CloseHandle(std.os.windows.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn DeviceIoControl(
    std.os.windows.HANDLE,
    u32,
    ?*const anyopaque,
    u32,
    ?*anyopaque,
    u32,
    ?*u32,
    ?*OVERLAPPED,
) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(std.os.windows.HANDLE, *OVERLAPPED, *u32, i32) callconv(.winapi) i32;
extern "iphlpapi" fn GetExtendedTcpTable(?*anyopaque, *u32, i32, u32, u32, u32) callconv(.winapi) u32;

fn queryLocalAddressAfd(handle: std.os.windows.HANDLE) !std.Io.net.IpAddress {
    const ev = CreateEventW(null, 1, 0, null) orelse return error.PeerUnavailable;
    defer _ = CloseHandle(ev);

    var out_buf: [128]u8 align(8) = @splat(0);
    var returned: u32 = 0;
    var ov: OVERLAPPED = .{ .hEvent = ev };
    if (DeviceIoControl(handle, IOCTL_AFD_GET_ADDRESS, null, 0, &out_buf, out_buf.len, &returned, &ov) == 0) {
        if (GetLastError() != ERROR_IO_PENDING) return error.PeerUnavailable;
        if (GetOverlappedResult(handle, &ov, &returned, 1) == 0) return error.PeerUnavailable;
    }
    if (returned < @sizeOf(u16)) return error.PeerUnavailable;
    const family = std.mem.readInt(u16, out_buf[0..2], .little);
    return switch (family) {
        2 => blk: {
            if (returned < @sizeOf(WinSockAddrIn)) return error.PeerUnavailable;
            const in: *const WinSockAddrIn = @ptrCast(@alignCast(&out_buf));
            break :blk .{ .ip4 = .{ .bytes = in.addr, .port = std.mem.bigToNative(u16, in.port) } };
        },
        23 => blk: {
            if (returned < @sizeOf(WinSockAddrIn6)) return error.PeerUnavailable;
            const in6: *const WinSockAddrIn6 = @ptrCast(@alignCast(&out_buf));
            break :blk .{ .ip6 = .{ .bytes = in6.addr, .port = std.mem.bigToNative(u16, in6.port) } };
        },
        else => error.PeerUnavailable,
    };
}

fn connectedPeerWindows(handle: std.os.windows.HANDLE) !std.Io.net.IpAddress {
    const local = try queryLocalAddressAfd(handle);
    const self_pid = GetCurrentProcessId();
    const af: u32 = switch (local) {
        .ip4 => AF_INET,
        .ip6 => AF_INET6,
    };

    var size: u32 = 0;
    const probe_rc = GetExtendedTcpTable(null, &size, 0, af, TCP_TABLE_OWNER_PID_CONNECTIONS, 0);
    if (probe_rc != ERROR_INSUFFICIENT_BUFFER or size < @sizeOf(u32)) return error.PeerUnavailable;

    const alloc = std.heap.page_allocator;
    // Pad slightly in case connections arrive between size probe and fill.
    const cap: u32 = size + 4096;
    const buf = alloc.alignedAlloc(u8, .@"4", cap) catch return error.PeerUnavailable;
    defer alloc.free(buf);

    var actual: u32 = cap;
    if (GetExtendedTcpTable(buf.ptr, &actual, 0, af, TCP_TABLE_OWNER_PID_CONNECTIONS, 0) != 0) {
        return error.PeerUnavailable;
    }
    if (actual < @sizeOf(u32)) return error.PeerUnavailable;
    const count = std.mem.readInt(u32, buf[0..4], .little);

    switch (local) {
        .ip4 => |loc4| {
            const rows_bytes = buf[4..@min(buf.len, actual)];
            const max_rows = rows_bytes.len / @sizeOf(MIB_TCPROW_OWNER_PID);
            const n = @min(@as(usize, count), max_rows);
            const rows: [*]const MIB_TCPROW_OWNER_PID = @ptrCast(@alignCast(rows_bytes.ptr));
            for (rows[0..n]) |row| {
                if (row.dwOwningPid != self_pid) continue;
                const row_local_port = std.mem.bigToNative(u16, @truncate(row.dwLocalPort));
                if (row_local_port != loc4.port) continue;
                const row_local_bytes: [4]u8 = @bitCast(row.dwLocalAddr);
                if (!std.mem.eql(u8, &row_local_bytes, &loc4.bytes) and !std.mem.eql(u8, &loc4.bytes, &.{ 0, 0, 0, 0 })) continue;
                const remote_bytes: [4]u8 = @bitCast(row.dwRemoteAddr);
                const remote_port = std.mem.bigToNative(u16, @truncate(row.dwRemotePort));
                return .{ .ip4 = .{ .bytes = remote_bytes, .port = remote_port } };
            }
        },
        .ip6 => |loc6| {
            const rows_bytes = buf[4..@min(buf.len, actual)];
            const max_rows = rows_bytes.len / @sizeOf(MIB_TCP6ROW_OWNER_PID);
            const n = @min(@as(usize, count), max_rows);
            const rows: [*]const MIB_TCP6ROW_OWNER_PID = @ptrCast(@alignCast(rows_bytes.ptr));
            for (rows[0..n]) |row| {
                if (row.dwOwningPid != self_pid) continue;
                const row_local_port = std.mem.bigToNative(u16, @truncate(row.dwLocalPort));
                if (row_local_port != loc6.port) continue;
                if (!std.mem.eql(u8, &row.ucLocalAddr, &loc6.bytes) and !std.mem.allEqual(u8, &loc6.bytes, 0)) continue;
                const remote_port = std.mem.bigToNative(u16, @truncate(row.dwRemotePort));
                return .{ .ip6 = .{ .bytes = row.ucRemoteAddr, .port = remote_port } };
            }
        },
    }
    return error.PeerUnavailable;
}

/// Query the connected socket. A pre-connect DNS result is insufficient.
pub fn connectedPeer(stream: std.Io.net.Stream) !std.Io.net.IpAddress {
    if (comptime builtin.os.tag == .windows) {
        return connectedPeerWindows(stream.socket.handle);
    }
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

test "connectedPeer returns exact remote IPv4 address and port" {
    const io = std.testing.io;
    const listen_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const AcceptCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        done: std.atomic.Value(bool) = .init(false),
        fn run(ctx: *@This()) void {
            if (ctx.srv.accept(ctx.io)) |s| {
                defer s.close(ctx.io);
                while (!ctx.done.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
            } else |_| {}
        }
    };
    var accept_ctx: AcceptCtx = .{ .srv = &server, .io = io };
    const t = try std.Thread.spawn(.{}, AcceptCtx.run, .{&accept_ctx});
    defer {
        accept_ctx.done.store(true, .release);
        t.join();
    }

    const connect_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    const client = try connect_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);

    const peer = try connectedPeer(client);
    try std.testing.expectEqual(@as(u16, port), peer.getPort());
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, peer.ip4.bytes);
}
