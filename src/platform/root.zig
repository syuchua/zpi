//! Native host services. Freestanding WASM has no dependency on this module.
const std = @import("std");
const windows = @import("builtin").target.os.tag == .windows;
pub const Wake = if (windows) @import("windows/wake.zig").Wake else @import("posix/wake.zig").Wake;
pub const terminal = @import("terminal.zig");
pub const signals = @import("signals.zig");
pub const filesystem = @import("filesystem.zig");
pub const network = @import("network.zig");
pub const process = @import("process.zig");
pub const shell = @import("shell.zig");
pub const env = @import("env.zig");

test "wake stays signaled until reset and can be reused" {
    var wake = try Wake.init();
    defer wake.deinit(std.testing.io);
    for (0..3) |_| {
        try std.testing.expect(!wake.isCanceled());
        wake.trigger();
        wake.trigger();
        try wake.wait(std.testing.io);
        try std.testing.expect(wake.isCanceled());
        wake.reset();
    }
}

test {
    _ = terminal;
    _ = signals;
    _ = filesystem;
    _ = network;
    _ = process;
    _ = shell;
    _ = env;
}
