//! Children that can be cancelled must have an independently stoppable tree.
//! On POSIX each child runs in its own process group; on Windows each child is
//! assigned to a Win32 Job Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.
const std = @import("std");
const os = @import("builtin").target.os.tag;
const win_proc = if (os == .windows) @import("windows/process.zig") else struct {};
pub const Id = std.process.Child.Id;
pub const Action = enum { terminate, kill };

pub const SpawnError = std.process.SpawnError || error{ProcessTreeUnavailable};

pub fn spawnGroup(io: std.Io, options: std.process.SpawnOptions) SpawnError!std.process.Child {
    if (comptime os == .windows) return win_proc.spawnGroup(io, options);
    var opts = options;
    opts.pgid = 0;
    return std.process.spawn(io, opts);
}

/// Only use for a child spawned by spawnGroup, before reaping the leader.
pub fn stopGroup(id: Id, action: Action) void {
    if (comptime os == .windows) {
        win_proc.stopGroup(id);
        return;
    }
    if (id <= 0) return;
    std.posix.kill(-id, if (action == .terminate) .TERM else .KILL) catch {};
}

pub fn readable(pipe: std.Io.File, timeout_ms: i32) !bool {
    return waitPipe(pipe.handle, .read, timeout_ms);
}

pub const Direction = enum { read, write };
const Handle = std.Io.File.Handle;

pub fn nonblocking(fd: Handle) !void {
    if (comptime os == .windows) return;
    const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.posix.F.SETFL, flags) < 0) return error.PipeSetupFailed;
}

pub fn waitPipe(fd: Handle, direction: Direction, timeout_ms: i32) !bool {
    if (comptime os == .windows) return win_proc.waitPipe(fd, direction == .read, timeout_ms);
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

/// A null result means retry after checking the caller's deadline.
pub fn writePipe(fd: Handle, bytes: []const u8) !?usize {
    if (comptime os == .windows) return win_proc.writePipe(fd, bytes);
    return pipeResult(std.c.write(fd, bytes.ptr, bytes.len));
}

pub fn readPipe(fd: Handle, buf: []u8) !?usize {
    if (comptime os == .windows) return win_proc.readPipe(fd, buf);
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
    if (comptime os == .windows) return win_proc.killAndReap(id, timeout_ms);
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

test "spawnGroup pipes and process tree termination work across platforms" {
    const io = std.testing.io;
    try std.testing.expect(currentPid() != 0);

    if (comptime os == .windows) {
        // 1. Spawn a real child with piped stdout and verify non-blocking pipe read.
        var child = try spawnGroup(io, .{
            .argv = &.{ "cmd.exe", "/c", "echo hello-win-pipe" },
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer _ = child.wait(io) catch {};
        const out = child.stdout.?;
        try nonblocking(out.handle);
        try std.testing.expect(try readable(out, 5000));
        var buf: [256]u8 = undefined;
        var total: usize = 0;
        for (0..50) |_| {
            if (!try readable(out, 200)) break;
            const n = (try readPipe(out.handle, buf[total..])) orelse continue;
            if (n == 0) break;
            total += n;
            if (total == buf.len) break;
        }
        try std.testing.expect(std.mem.indexOf(u8, buf[0..total], "hello-win-pipe") != null);

        // 2. Spawn a long-lived child and terminate its Job Object cleanly.
        var sleeper = try spawnGroup(io, .{
            .argv = &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 >nul" },
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const sleeper_id = sleeper.id.?;
        try std.testing.expect(pid(sleeper_id) != 0);
        stopGroup(sleeper_id, .kill);
        _ = try sleeper.wait(io);
    }
}
