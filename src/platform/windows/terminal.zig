//! Native console handles. Mintty pipes need a separate input backend.
const std = @import("std");
const terminal = @import("../terminal.zig");
const Handle = std.os.windows.HANDLE;
const Coord = std.os.windows.COORD;
const Info = extern struct {
    buffer: Coord,
    cursor: Coord,
    attributes: u16,
    window: extern struct { left: i16, top: i16, right: i16, bottom: i16 },
    maximum: Coord,
};

extern "kernel32" fn GetConsoleScreenBufferInfo(Handle, *Info) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleMode(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;

pub const Mode = u32;
const line_input = 0x0002;
const echo_input = 0x0004;
const quick_edit = 0x0040;
const extended_flags = 0x0080;
const virtual_terminal_input = 0x0200;

fn change(fd: Handle, disable: u32, enable: u32) !Mode {
    var saved: Mode = undefined;
    if (GetConsoleMode(fd, &saved) == 0) return error.NotATerminal;
    try restore(fd, (saved & ~disable) | enable);
    return saved;
}

pub fn hideEcho(fd: Handle) !Mode {
    return change(fd, echo_input, 0);
}

pub fn enterRawMode(fd: Handle) !Mode {
    return change(fd, line_input | echo_input | quick_edit, extended_flags | virtual_terminal_input);
}

pub fn restore(fd: Handle, mode: Mode) !void {
    if (SetConsoleMode(fd, mode) == 0) return error.SetConsoleModeFailed;
}

pub fn size(file: std.Io.File) terminal.Size {
    var info: Info = undefined;
    if (GetConsoleScreenBufferInfo(file.handle, &info) == 0) return .{};
    const window = info.window;
    if (window.right < window.left or window.bottom < window.top) return .{};
    return .{
        .row = @intCast(@as(i32, window.bottom) - window.top + 1),
        .col = @intCast(@as(i32, window.right) - window.left + 1),
    };
}

pub fn wait(sources: terminal.Sources, timeout_ms: i32) !terminal.Ready {
    var handles: [3]Handle = undefined;
    var ready: [3]terminal.Ready = undefined;
    var n: u32 = 0;
    inline for (.{ .cancel, .wake, .input }) |kind| {
        if (@field(sources, @tagName(kind))) |fd| {
            handles[n] = fd;
            ready[n] = kind;
            n += 1;
        }
    }
    if (n == 0) return .timeout;
    const index = WaitForMultipleObjects(n, &handles, 0, if (timeout_ms < 0) std.math.maxInt(u32) else @intCast(timeout_ms));
    if (index == 258) return .timeout;
    if (index >= n) return error.ConsoleWaitFailed;
    return ready[index];
}

pub fn read(fd: Handle, buf: []u8) !?usize {
    var count: u32 = 0;
    if (ReadFile(fd, buf.ptr, @intCast(buf.len), &count, null) == 0) return error.ConsoleReadFailed;
    return count;
}
