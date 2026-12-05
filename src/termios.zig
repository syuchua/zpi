//! Terminal attributes shared by the TUI and first-run onboarding.
const std = @import("std");

// Zig 0.17 exposes Linux's kernel termios layout, which is smaller than
// libc's termios. Use the matching kernel calls on Linux.
pub fn get(fd: std.posix.fd_t) !std.posix.termios {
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

pub fn setNow(fd: std.posix.fd_t, term: std.posix.termios) !void {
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
