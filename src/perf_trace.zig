//! Opt-in wall-time trace for investigating slow interactive operations.
const std = @import("std");

pub fn isEnabled(environ: *const std.process.Environ.Map) bool {
    const value = environ.get("ZPI_TRACE_PERF") orelse return false;
    return value.len > 0 and !std.mem.eql(u8, value, "0");
}

pub fn now(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

pub fn report(io: std.Io, enabled: bool, label: []const u8, started_ms: i64) void {
    if (!enabled) return;
    var buffer: [256]u8 = undefined;
    const elapsed_ms = @max(0, now(io) - started_ms);
    const line = std.fmt.bufPrint(&buffer, "[perf] {s}: {d} ms\n", .{ label, elapsed_ms }) catch return;
    std.Io.File.stderr().writeStreamingAll(io, line) catch {};
}
