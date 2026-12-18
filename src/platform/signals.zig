//! Install process-wide CLI handlers only while the interrupt source is alive.
const std = @import("std");

pub const Options = struct { shutdown: bool, ignore_broken_pipe: bool };

pub fn Handlers(comptime interrupt: fn () void, comptime shutdown: fn () void) type {
    if (@import("builtin").target.os.tag == .windows) return struct {
        const Self = @This();
        extern "kernel32" fn SetConsoleCtrlHandler(*const fn (u32) callconv(.winapi) i32, i32) callconv(.winapi) i32;

        fn control(event: u32) callconv(.winapi) i32 {
            if (event > 1) return 0; // CTRL_C_EVENT or CTRL_BREAK_EVENT
            interrupt();
            return 1;
        }

        pub fn install(_: Options) !Self {
            if (SetConsoleCtrlHandler(control, 1) == 0) return error.ConsoleHandlerFailed;
            return .{};
        }

        pub fn restore(_: *Self) void {
            _ = SetConsoleCtrlHandler(control, 0);
        }
    };
    return struct {
        const Self = @This();
        const posix = std.posix;
        int: posix.Sigaction,
        term: ?posix.Sigaction = null,
        pipe: ?posix.Sigaction = null,

        fn onInt(_: posix.SIG) callconv(.c) void {
            interrupt();
        }

        fn onTerm(_: posix.SIG) callconv(.c) void {
            shutdown();
        }

        fn set(signal: posix.SIG, handler: @FieldType(posix.Sigaction, "handler")) posix.Sigaction {
            var old: posix.Sigaction = undefined;
            posix.sigaction(signal, &.{ .handler = handler, .mask = posix.sigemptyset(), .flags = if (signal == .PIPE) 0 else posix.SA.RESTART }, &old);
            return old;
        }

        pub fn install(options: Options) !Self {
            var saved: Self = .{ .int = set(.INT, .{ .handler = onInt }) };
            if (options.shutdown) saved.term = set(.TERM, .{ .handler = onTerm });
            if (options.ignore_broken_pipe) saved.pipe = set(.PIPE, .{ .handler = posix.SIG.IGN });
            return saved;
        }

        pub fn restore(self: *Self) void {
            if (self.pipe) |*old| posix.sigaction(.PIPE, old, null);
            if (self.term) |*old| posix.sigaction(.TERM, old, null);
            posix.sigaction(.INT, &self.int, null);
        }
    };
}

test "handler installation can be scoped to a CLI invocation" {
    const Callbacks = struct {
        fn noop() void {}
    };
    const Guard = Handlers(Callbacks.noop, Callbacks.noop);
    var guard = try Guard.install(.{ .shutdown = true, .ignore_broken_pipe = true });
    defer guard.restore();
}
