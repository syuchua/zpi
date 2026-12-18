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
    var fds: [3]std.posix.pollfd = undefined;
    var ready: [3]terminal.Ready = undefined;
    var n: usize = 0;
    inline for (.{ .cancel, .wake, .input }) |kind| {
        if (@field(sources, @tagName(kind))) |fd| {
            fds[n] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            ready[n] = kind;
            n += 1;
        }
    }
    if (try std.posix.poll(fds[0..n], timeout_ms) == 0) return .timeout;
    for (fds[0..n], ready[0..n]) |fd, kind| {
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
