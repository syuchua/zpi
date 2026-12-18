//! Children that can be cancelled must have an independently stoppable tree.
//! A Win32 process handle alone cannot satisfy that contract.
const std = @import("std");
const os = @import("builtin").target.os.tag;
pub const Id = std.process.Child.Id;
pub const Action = enum { terminate, kill };

pub const SpawnError = std.process.SpawnError || error{ProcessTreeUnavailable};

pub fn spawnGroup(io: std.Io, options: std.process.SpawnOptions) SpawnError!std.process.Child {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    var opts = options;
    opts.pgid = 0;
    return std.process.spawn(io, opts);
}

/// Only use for a child spawned by spawnGroup, before reaping the leader.
pub fn stopGroup(id: Id, action: Action) void {
    if (comptime os == .windows) unreachable; // spawnGroup fails before spawning.
    if (id <= 0) return;
    std.posix.kill(-id, if (action == .terminate) .TERM else .KILL) catch {};
}

pub fn readable(pipe: std.Io.File, timeout_ms: i32) !bool {
    return waitPipe(pipe.handle, .read, timeout_ms);
}

pub const Direction = enum { read, write };
const Handle = std.Io.File.Handle;

pub fn nonblocking(fd: Handle) !void {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.posix.F.SETFL, flags) < 0) return error.PipeSetupFailed;
}

pub fn waitPipe(fd: Handle, direction: Direction, timeout_ms: i32) !bool {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    const events: i16 = if (direction == .read) std.posix.POLL.IN else std.posix.POLL.OUT;
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    if (try std.posix.poll(&fds, timeout_ms) == 0) return false;
    if (fds[0].revents & std.posix.POLL.NVAL != 0) return error.InvalidHandle;
    return fds[0].revents & (events | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0;
}

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetProcessId(Id) callconv(.winapi) u32;

pub fn currentPid() u32 {
    return switch (os) {
        .windows => GetCurrentProcessId(),
        .linux => @intCast(std.os.linux.getpid()),
        else => @intCast(std.c.getpid()),
    };
}

pub fn pid(id: Id) u32 {
    return if (os == .windows) GetProcessId(id) else @intCast(id);
}

test "unavailable process tree control never silently launches a child" {
    if (comptime os == .windows) {
        try std.testing.expectError(error.ProcessTreeUnavailable, spawnGroup(std.testing.io, .{ .argv = &.{"unavailable.exe"} }));
    }
    try std.testing.expect(currentPid() != 0);
}

/// A null result means retry after checking the caller's deadline.
pub fn writePipe(fd: Handle, bytes: []const u8) !?usize {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    return pipeResult(std.c.write(fd, bytes.ptr, bytes.len));
}

pub fn readPipe(fd: Handle, buf: []u8) !?usize {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    return pipeResult(std.c.read(fd, buf.ptr, buf.len));
}

fn pipeResult(n: isize) !?usize {
    return switch (std.posix.errno(n)) {
        .SUCCESS => @intCast(n),
        .AGAIN, .INTR => null,
        else => error.PipeIoFailed,
    };
}

/// Also signal the leader directly in case it moved to another group.
pub fn killAndReap(io: std.Io, id: Id, timeout_ms: i64) !void {
    if (comptime os == .windows) return error.ProcessTreeUnavailable;
    stopGroup(id, .kill);
    std.posix.kill(id, .KILL) catch {};
    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms;
    while (std.Io.Timestamp.now(io, .awake).toMilliseconds() < deadline) {
        const result = std.c.waitpid(id, null, std.posix.W.NOHANG);
        if (result == id) return;
        if (result < 0 and std.posix.errno(result) != .INTR) return error.ReapFailed;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.ReapTimeout;
}
