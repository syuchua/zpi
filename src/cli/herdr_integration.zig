//! Optional Herdr terminal multiplexer lifecycle reporting over Unix socket.
const std = @import("std");
const harness = @import("harness");

pub fn reportState(
    io: std.Io,
    h: *harness.Harness,
    seq: *std.atomic.Value(u64),
    state: []const u8,
) !void {
    const pane_id = h.environ.get("HERDR_PANE_ID") orelse return;
    if (!std.mem.eql(u8, h.environ.get("HERDR_ENV") orelse "", "1")) return;
    const socket_path = h.environ.get("HERDR_SOCKET_PATH") orelse return;
    if (pane_id.len == 0 or socket_path.len == 0) return;

    const session_path = h.store.file_path;
    const session_id = if (session_path) |path|
        std.fs.path.basename(path)
    else
        "zpi-memory";
    var request_arena = std.heap.ArenaAllocator.init(h.gpa);
    defer request_arena.deinit();
    var request: std.Io.Writer.Allocating = .init(request_arena.allocator());
    try std.json.Stringify.value(.{
        .id = "zpi:lifecycle",
        .method = "pane.report_agent",
        .params = .{
            .pane_id = pane_id,
            .source = "zpi:cli",
            .agent = "zpi",
            .state = state,
            .seq = seq.fetchAdd(1, .monotonic) + 1,
            .agent_session_path = session_path,
            .agent_session_id = if (session_path == null) session_id else null,
            .resume_argv = if (h.session_enabled and session_path != null) &.{ "zpi", "--session", session_path.? } else null,
        },
    }, .{}, &request.writer);
    try request.writer.writeByte('\n');
    const address = std.Io.net.UnixAddress.init(socket_path) catch return;
    var stream = address.connect(io) catch return;
    defer stream.close(io);
    var output_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &output_buffer);
    try writer.interface.writeAll(request.written());
    try writer.interface.flush();
}

pub fn releaseAgent(
    io: std.Io,
    h: *harness.Harness,
    seq: *std.atomic.Value(u64),
) !void {
    const pane_id = h.environ.get("HERDR_PANE_ID") orelse return;
    if (!std.mem.eql(u8, h.environ.get("HERDR_ENV") orelse "", "1")) return;
    const socket_path = h.environ.get("HERDR_SOCKET_PATH") orelse return;
    var scratch = std.heap.ArenaAllocator.init(h.gpa);
    defer scratch.deinit();
    var request: std.Io.Writer.Allocating = .init(scratch.allocator());
    try std.json.Stringify.value(.{
        .id = "zpi:release",
        .method = "pane.release_agent",
        .params = .{ .pane_id = pane_id, .source = "zpi:cli", .agent = "zpi", .seq = seq.fetchAdd(1, .monotonic) + 1 },
    }, .{}, &request.writer);
    try request.writer.writeByte('\n');
    const address = std.Io.net.UnixAddress.init(socket_path) catch return;
    var stream = address.connect(io) catch return;
    defer stream.close(io);
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(request.written());
    try writer.interface.flush();
}
