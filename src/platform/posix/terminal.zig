//! Terminal attributes shared by the TUI and first-run onboarding.
const std = @import("std");

// Zig 0.17 exposes Linux's kernel termios layout, which is smaller than
// libc's termios. Use the matching kernel calls on Linux.
fn get(fd: std.posix.fd_t) !std.posix.termios {
    if (@import("builtin").os.tag != .linux) return std.posix.tcgetattr(fd);
    const linux = std.os.linux;
    var term = std.mem.zeroes(linux.termios);
    while (true) {
        const result = linux.tcgetattr(fd, &term);
        switch (linux.errno(result)) {
            .SUCCESS => return term,
            .INTR => continue,
            .NOTTY => return error.NotATerminal,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub fn restore(fd: std.posix.fd_t, term: std.posix.termios) !void {
    if (@import("builtin").os.tag != .linux) return std.posix.tcsetattr(fd, .NOW, term);
    const linux = std.os.linux;
    while (true) switch (linux.errno(linux.tcsetattr(fd, .NOW, &term))) {
        .SUCCESS => return,
        .INTR => continue,
        .NOTTY => return error.NotATerminal,
        .IO => return error.ProcessOrphaned,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

const terminal = @import("../terminal.zig");
pub const Mode = std.posix.termios;

pub fn hideEcho(fd: std.Io.File.Handle) !Mode {
    const saved = try get(fd);
    var hidden = saved;
    hidden.lflag.ECHO = false;
    try restore(fd, hidden);
    return saved;
}

pub fn enterRawMode(fd: std.posix.fd_t) !std.posix.termios {
    const original = try get(fd);
    var raw = original;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.IEXTEN = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    try restore(fd, raw);
    return original;
}

pub fn size(file: std.Io.File) terminal.Size {
    const fallback: terminal.Size = .{};
    var ws: std.posix.winsize = undefined;
    // Pass the writable pointer directly to libc's variadic ioctl.
    while (true) switch (std.c.errno(std.c.ioctl(file.handle, @bitCast(@as(u32, std.posix.T.IOCGWINSZ)), &ws))) {
        .SUCCESS => {
            if (ws.col == 0) ws.col = fallback.col;
            if (ws.row == 0) ws.row = fallback.row;
            return .{ .row = ws.row, .col = ws.col };
        },
        .INTR => continue,
        else => return fallback,
    };
}

pub fn wait(sources: terminal.Sources, timeout_ms: i32) !terminal.Ready {
    var fds: [4]std.posix.pollfd = undefined;
    var ready: [4]terminal.Ready = undefined;
    var n: usize = 0;
    inline for (.{ .cancel, .wake, .resize, .input }) |kind| {
        const handle = if (kind == .resize)
            if (sources.resize) |watch| watch.fd else null
        else
            @field(sources, @tagName(kind));
        if (handle) |fd| {
            fds[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            ready[n] = kind;
            n += 1;
        }
    }
    if (try std.posix.poll(fds[0..n], timeout_ms) == 0) return .timeout;
    for (fds[0..n], ready[0..n]) |fd, kind| {
        if (@import("builtin").target.os.tag == .macos and kind == .resize and fd.revents != 0) {
            // On failure retire the listener and let the prompt resume polling.
            if (fd.revents & std.posix.POLL.IN == 0) {
                sources.resize.?.deinit();
                return .resize;
            }
            var ev: [1]std.c.Kevent = undefined;
            const zero: std.c.timespec = .{ .sec = 0, .nsec = 0 };
            const count = std.c.kevent(fd.fd, &.{}, 0, &ev, 1, &zero);
            if (count < 0 and std.c.errno(count) != .INTR) sources.resize.?.deinit();
            return .resize;
        }
        if (fd.revents & std.posix.POLL.NVAL != 0) return error.InvalidHandle;
        if (fd.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) return kind;
    }
    return .timeout;
}

pub fn read(fd: std.Io.File.Handle, buf: []u8) !?usize {
    return std.posix.read(fd, buf) catch |err| switch (err) {
        error.WouldBlock => null,
        else => return err,
    };
}

// The macOS kqueue is itself pollable. It queues window changes even if
// SIGWINCH arrives between measuring the viewport and entering poll.
pub const ResizeWatch = struct {
    fd: ?std.posix.fd_t = null,

    extern "c" fn tcgetpgrp(fd: c_int) c_int;
    extern "c" fn getpgrp() c_int;

    pub fn init(output: std.Io.File) ResizeWatch {
        if (@import("builtin").target.os.tag != .macos) return .{};
        if (tcgetpgrp(output.handle) != getpgrp()) return .{};
        return listen();
    }

    fn listen() ResizeWatch {
        const c = std.c;
        const fd = c.kqueue();
        if (fd < 0) return .{};
        const changes = [_]c.Kevent{.{
            .ident = @backingInt(c.SIG.WINCH),
            .filter = c.EVFILT.SIGNAL,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }};
        var ev: [1]c.Kevent = undefined;
        if (c.fcntl(fd, std.posix.F.SETFD, @as(u32, std.posix.FD_CLOEXEC)) == -1 or
            c.kevent(fd, &changes, 1, &ev, 0, null) < 0)
        {
            _ = std.posix.system.close(fd);
            return .{};
        }
        return .{ .fd = fd };
    }

    pub fn deinit(self: *ResizeWatch) void {
        if (self.fd) |fd| _ = std.posix.system.close(fd);
        self.fd = null;
    }
};

test "macOS resize queued before poll is consumed once and preserves wake priority" {
    if (@import("builtin").target.os.tag != .macos) return;
    var watch = ResizeWatch.listen();
    defer watch.deinit();
    try std.testing.expect(watch.fd != null);
    const Wake = @import("wake.zig").Wake;
    var wake = try Wake.init();
    defer wake.deinit(std.testing.io);
    const sources = terminal.Sources{ .resize = &watch, .wake = wake.handle() };
    try std.testing.expectEqual(terminal.Ready.timeout, try wait(sources, 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(std.c.getpid(), .WINCH));
    wake.trigger();
    try std.testing.expectEqual(terminal.Ready.wake, try wait(sources, 1000));
    wake.reset();
    try std.testing.expectEqual(terminal.Ready.resize, try wait(sources, 1000));
    try std.testing.expectEqual(terminal.Ready.timeout, try wait(sources, 0));
}
