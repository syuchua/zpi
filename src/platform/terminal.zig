//! Timed input and terminal state. Row and column counts are independent of
//! the platform's native ioctl or console buffer layout.
const std = @import("std");
const impl = if (@import("builtin").target.os.tag == .windows) @import("windows/terminal.zig") else @import("posix/terminal.zig");

pub const Size = struct { row: u16 = 24, col: u16 = 80 };
pub const Mode = impl.Mode;
pub const enterRawMode = impl.enterRawMode;
pub const hideEcho = impl.hideEcho;
pub const restore = impl.restore;
pub const size = impl.size;

pub const ResizeWatch = if (@import("builtin").target.os.tag != .windows) impl.ResizeWatch else struct {
    fd: ?std.Io.File.Handle = null,
    pub fn init(_: std.Io.File) @This() {
        return .{};
    }
    pub fn deinit(_: *@This()) void {}
};
pub const Sources = struct {
    resize: ?*ResizeWatch = null,
    input: ?std.Io.File.Handle = null,
    cancel: ?std.Io.File.Handle = null,
    wake: ?std.Io.File.Handle = null,
};
pub const Ready = enum { input, cancel, wake, resize, timeout };
pub const wait = impl.wait;
pub const read = impl.read;

test "wake and cancellation take priority without consuming an interrupt" {
    const Wake = @import("root.zig").Wake;
    var wake = try Wake.init();
    defer wake.deinit(std.testing.io);
    var cancel = try Wake.init();
    defer cancel.deinit(std.testing.io);
    const sources: Sources = .{ .wake = wake.handle(), .cancel = cancel.handle() };
    try std.testing.expectEqual(Ready.timeout, try wait(sources, 0));
    wake.trigger();
    try std.testing.expectEqual(Ready.wake, try wait(sources, 0));
    cancel.trigger();
    try std.testing.expectEqual(Ready.cancel, try wait(sources, 0));
    cancel.reset();
    try std.testing.expectEqual(Ready.wake, try wait(sources, 0));
}
