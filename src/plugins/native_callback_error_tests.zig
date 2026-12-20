//! Callback-error matrix: each independently compiled fixture returns a nonzero
//! status from exactly one callback, so the host mapping is verified in
//! isolation. See `tests/fixtures/native-callback-error-plugin.c`.
const std = @import("std");
const runtime = @import("native_runtime");
const native = @import("native_plugin");
const fixtures = @import("callback_error_fixtures");

fn fixturePath(comptime index: usize) ![]u8 {
    const a = std.testing.allocator;
    const directory: ?[]const u8 = if (comptime @import("builtin").target.os.tag == .windows) null else std.process.Environ.getPosix(std.testing.environ, "ZPI_CALLBACK_ERROR_DIR");
    if (directory) |dir| return std.fs.path.join(a, &.{ dir, std.fmt.comptimePrint("libzpi-callback-error-{d}.so", .{index}) });
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    return std.fs.path.resolveAlloc(a, &.{ cwd, @field(fixtures, std.fmt.comptimePrint("case_{d}", .{index})) });
}

fn openCase(comptime index: usize) !runtime.Module {
    const path = try fixturePath(index);
    defer std.testing.allocator.free(path);
    return runtime.Module.open(path);
}

fn emptyArguments() native.Value {
    return .{ .tag = @backingInt(native.Tag.object), .flags = 0, .payload = .{ .object = .{ .ptr = null, .len = 0 } } };
}

const call = runtime.Call{
    .call_id = runtime.span("matrix-call"),
    .cwd = runtime.span("/tmp"),
    .arguments = emptyArguments(),
};

test "create failure reports PluginCreateFailed and installs no instance" {
    try std.testing.expectError(error.PluginCreateFailed, openCase(0));
}

test "metadata failure reports PluginMetadataFailed before dispatch" {
    var module = try openCase(2);
    defer module.close() catch {};
    try std.testing.expectEqual(@as(u32, 1), try module.toolCount());
    try std.testing.expectError(error.PluginMetadataFailed, module.toolAt(0));
}

test "start failure reports PluginStartFailed and transfers no handle" {
    var module = try openCase(3);
    defer module.close() catch {};
    try std.testing.expectError(error.PluginStartFailed, module.start(0, call));
    // A failed start left no live operation, so the module closes cleanly.
    try module.close();
}

test "poll failure reports PluginPollFailed and keeps the handle un-destroyable" {
    var module = try openCase(4);
    // A failed poll leaves the operation non-terminal, so the handle cannot be
    // destroyed and the module stays pinned. This is the documented fail-closed
    // behavior: the host must retain the module rather than unload live code.
    _ = &module;
    var operation = try module.start(0, call);
    try std.testing.expectError(error.PluginPollFailed, operation.poll());
    try std.testing.expectError(error.PluginBusy, operation.destroy());
    try std.testing.expectError(error.PluginBusy, module.close());
}

test "cancel failure reports PluginCancelFailed without releasing the operation" {
    var module = try openCase(5);
    defer module.close() catch {};
    var operation = try module.start(0, call);
    try std.testing.expectError(error.PluginCancelFailed, operation.cancel());
    // Cancellation never frees the handle; a terminal poll and destroy are still required.
    var result = try operation.poll();
    result.release();
    try operation.destroy();
}

test "terminal record with nonzero reserved field is rejected" {
    var module = try openCase(7);
    defer module.close() catch {};
    var operation = try module.start(0, call);
    var pending = try operation.poll();
    pending.release();
    try std.testing.expectError(error.InvalidPluginPoll, operation.poll());
    try operation.destroy();
}

test "null pointer with nonzero length is rejected as an invalid span" {
    var module = try openCase(8);
    defer module.close() catch {};
    var operation = try module.start(0, call);
    try std.testing.expectError(error.InvalidPointerLength, operation.poll());
    try operation.destroy();
}

test "shutdown rejection reports PluginShutdownRejected and keeps the module loaded" {
    var module = try openCase(1);
    try std.testing.expectError(error.PluginShutdownRejected, module.close());
}

test "a conforming fixture in the matrix completes normally" {
    var module = try openCase(6);
    defer module.close() catch {};
    try std.testing.expectEqual(@as(u32, 1), try module.toolCount());
    const tool = try module.toolAt(0);
    try std.testing.expectEqualStrings("error_case", try runtime.spanText(tool.name, 64));
    var operation = try module.start(0, call);
    var result = try operation.poll();
    try std.testing.expectEqual(runtime.canceled, result.state);
    result.release();
    try operation.destroy();
}
