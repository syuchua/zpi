//! Native Windows console handles (Windows Terminal, VS Code integrated
//! terminal, and ConPTY). Enables VT input/output and UTF-8 code pages on
//! enter, drains non-key console records so live resizes never block ReadFile,
//! and restores every saved console attribute on exit.
const std = @import("std");
const terminal = @import("../terminal.zig");
const Handle = std.os.windows.HANDLE;
const Coord = std.os.windows.COORD;
const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));
const CP_UTF8: u32 = 65001;

const Info = extern struct {
    buffer: Coord,
    cursor: Coord,
    attributes: u16,
    window: extern struct { left: i16, top: i16, right: i16, bottom: i16 },
    maximum: Coord,
};

const INPUT_RECORD = extern struct {
    EventType: u16,
    _pad: u16 = 0,
    Event: [16]u8 = @splat(0),
};

const KEY_EVENT: u16 = 0x0001;

extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) Handle;
extern "kernel32" fn GetConsoleScreenBufferInfo(Handle, *Info) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleMode(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn SetConsoleMode(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
extern "kernel32" fn SetConsoleOutputCP(u32) callconv(.winapi) i32;
extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
extern "kernel32" fn SetConsoleCP(u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
extern "kernel32" fn PeekConsoleInputW(Handle, [*]INPUT_RECORD, u32, *u32) callconv(.winapi) i32;
extern "kernel32" fn ReadConsoleInputW(Handle, [*]INPUT_RECORD, u32, *u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;

pub const Mode = struct {
    input_mode: u32,
    output_handle: ?Handle = null,
    output_mode: u32 = 0,
    output_cp: u32 = 0,
    input_cp: u32 = 0,
    has_output: bool = false,
    has_cp: bool = false,
};

// Input mode flags
const processed_input: u32 = 0x0001;
const line_input: u32 = 0x0002;
const echo_input: u32 = 0x0004;
const window_input: u32 = 0x0008;
const quick_edit: u32 = 0x0040;
const extended_flags: u32 = 0x0080;
const virtual_terminal_input: u32 = 0x0200;

// Output mode flags
const processed_output: u32 = 0x0001;
const virtual_terminal_processing: u32 = 0x0004;
const disable_newline_auto_return: u32 = 0x0008;

pub fn hideEcho(fd: Handle) !Mode {
    var saved_in: u32 = 0;
    if (GetConsoleMode(fd, &saved_in) == 0) return error.NotATerminal;
    if (SetConsoleMode(fd, saved_in & ~echo_input) == 0) return error.SetConsoleModeFailed;
    return .{ .input_mode = saved_in };
}

pub fn enterRawMode(fd: Handle) !Mode {
    var saved_in: u32 = 0;
    if (GetConsoleMode(fd, &saved_in) == 0) return error.NotATerminal;
    const raw_in = (saved_in & ~(processed_input | line_input | echo_input | quick_edit)) |
        (extended_flags | window_input | virtual_terminal_input);
    if (SetConsoleMode(fd, raw_in) == 0) return error.SetConsoleModeFailed;

    var state: Mode = .{ .input_mode = saved_in };

    // Enable VT processing on stdout if stdout is also a console handle.
    const out_h = GetStdHandle(STD_OUTPUT_HANDLE);
    if (out_h != invalid_handle) {
        var saved_out: u32 = 0;
        if (GetConsoleMode(out_h, &saved_out) != 0) {
            state.output_handle = out_h;
            state.output_mode = saved_out;
            state.has_output = true;
            _ = SetConsoleMode(out_h, saved_out | processed_output | virtual_terminal_processing | disable_newline_auto_return);
        }
    }

    // Switch console input/output code pages to UTF-8 (65001) and save originals.
    const prev_out_cp = GetConsoleOutputCP();
    const prev_in_cp = GetConsoleCP();
    if (prev_out_cp != 0 or prev_in_cp != 0) {
        state.output_cp = prev_out_cp;
        state.input_cp = prev_in_cp;
        state.has_cp = true;
        _ = SetConsoleOutputCP(CP_UTF8);
        _ = SetConsoleCP(CP_UTF8);
    }

    return state;
}

pub fn restore(fd: Handle, mode: Mode) !void {
    if (mode.has_cp) {
        if (mode.output_cp != 0) _ = SetConsoleOutputCP(mode.output_cp);
        if (mode.input_cp != 0) _ = SetConsoleCP(mode.input_cp);
    }
    if (mode.has_output) {
        if (mode.output_handle) |out_h| {
            _ = SetConsoleMode(out_h, mode.output_mode);
        }
    }
    if (SetConsoleMode(fd, mode.input_mode) == 0) return error.SetConsoleModeFailed;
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
    // Drain non-key console events (e.g. WINDOW_BUFFER_SIZE_EVENT / FOCUS_EVENT)
    // so WaitForMultipleObjects wakes for resizes without blocking ReadFile.
    var rec: [1]INPUT_RECORD = undefined;
    var peeked: u32 = 0;
    while (PeekConsoleInputW(fd, &rec, 1, &peeked) != 0) {
        if (peeked == 0) return null;
        if (rec[0].EventType == KEY_EVENT) break;
        var discarded: u32 = 0;
        _ = ReadConsoleInputW(fd, &rec, 1, &discarded);
        return null;
    }

    var count: u32 = 0;
    if (ReadFile(fd, buf.ptr, @intCast(buf.len), &count, null) == 0) return error.ConsoleReadFailed;
    return count;
}
