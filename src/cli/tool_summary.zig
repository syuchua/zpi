//! Pure terminal-safe text sanitization and tool/subagent display summary helpers.
const std = @import("std");
const zpi = @import("zpi");

pub fn writeSafe(io: std.Io, file: std.Io.File, text: []const u8) !void {
    var writer = file.writerStreaming(io, &.{});
    try writeSafeText(&writer.interface, text);
}

pub fn writeSafeText(writer: *std.Io.Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        if ((byte < 0x20 and byte != '\n' and byte != '\t') or byte == 0x7f) {
            try writer.writeAll(text[start..i]);
            try writer.writeByte('?');
            start = i + 1;
        }
    }
    try writer.writeAll(text[start..]);
}

pub fn formatToolArgSummary(buf: []u8, call: zpi.model.ToolCall) []const u8 {
    if (std.mem.eql(u8, call.name, "subagent") and call.arguments == .object) {
        const obj = call.arguments.object;
        if (obj.get("tasks")) |tasks| {
            if (tasks == .array and tasks.array.items.len > 0) {
                var stream = std.Io.Writer.fixed(buf);
                stream.print("{d} tasks", .{tasks.array.items.len}) catch return "";
                var named: usize = 0;
                for (tasks.array.items) |item| {
                    if (item != .object) continue;
                    if (item.object.get("name")) |n| {
                        if (n == .string and n.string.len > 0) {
                            stream.writeAll(if (named == 0) ": " else ", ") catch break;
                            stream.writeAll(n.string) catch break;
                            named += 1;
                            if (named >= 4) break;
                        }
                    }
                }
                return stream.buffered();
            }
        }
        if (obj.get("name")) |n| {
            if (n == .string and n.string.len > 0) return n.string;
        }
        if (obj.get("task")) |t| {
            if (t == .string) {
                const trimmed = std.mem.trim(u8, t.string, " \t\r\n");
                const nl = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
                return trimmed[0..@min(nl, 80)];
            }
        }
    }
    if (std.mem.eql(u8, call.name, "code_exec") and call.arguments == .object) {
        const obj = call.arguments.object;
        const lang = if (obj.get("language")) |lv| (if (lv == .string and lv.string.len > 0) lv.string else "python") else "python";
        const lines: usize = if (obj.get("code")) |cv| (if (cv == .string) std.mem.countScalar(u8, cv.string, '\n') + 1 else 0) else 0;
        var stream = std.Io.Writer.fixed(buf);
        stream.print("{s} · {d} lines", .{ lang, lines }) catch return lang;
        return stream.buffered();
    }
    return extractToolArgSummary(call);
}

pub fn formatSubagentSummaryAlloc(allocator: std.mem.Allocator, details: ?std.json.Value) !?[]u8 {
    const d = details orelse return null;
    if (d != .object) return null;
    const results = d.object.get("results") orelse return null;
    if (results != .array or results.array.items.len == 0) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (results.array.items, 0..) |entry, idx| {
        if (entry != .object) continue;
        if (idx > 0) try out.append(allocator, '\n');
        const name = if (entry.object.get("name")) |v| (if (v == .string) v.string else "child") else "child";
        const status = if (entry.object.get("status")) |v| (if (v == .string) v.string else "failed") else "failed";
        const ok = std.mem.eql(u8, status, "completed");
        try out.print(allocator, "{s} {s}", .{ if (ok) "✓" else "✗", name });

        if (entry.object.get("model")) |m| {
            if (m == .string and m.string.len > 0) try out.print(allocator, " [{s}]", .{m.string});
        }
        const turns: i64 = if (entry.object.get("turns")) |v| (if (v == .integer) v.integer else 0) else 0;
        const tool_calls: i64 = if (entry.object.get("toolCalls")) |v| (if (v == .integer) v.integer else 0) else 0;
        const dur_ms: i64 = if (entry.object.get("durationMs")) |v| (if (v == .integer) v.integer else 0) else 0;
        if (turns > 0 or tool_calls > 0 or dur_ms >= 100) {
            try out.appendSlice(allocator, " (");
            var need_sep = false;
            if (turns > 0) {
                try out.print(allocator, "{d}t", .{turns});
                need_sep = true;
            }
            if (tool_calls > 0) {
                if (need_sep) try out.appendSlice(allocator, ", ");
                try out.print(allocator, "{d} tools", .{tool_calls});
                need_sep = true;
            }
            if (dur_ms >= 100) {
                if (need_sep) try out.appendSlice(allocator, ", ");
                const tenths: u64 = @intCast(@divTrunc(dur_ms, 100));
                try out.print(allocator, "{d}.{d}s", .{ tenths / 10, tenths % 10 });
            }
            try out.append(allocator, ')');
        }
        if (entry.object.get("worktree")) |wt| {
            if (wt == .object) {
                const changed_count: usize = if (wt.object.get("changedFiles")) |cf| (if (cf == .array) cf.array.items.len else 0) else 0;
                const kept_path: ?[]const u8 = if (wt.object.get("path")) |wp| (if (wp == .string and wp.string.len > 0) wp.string else null) else null;
                if (kept_path) |kp| {
                    try out.print(allocator, " [worktree: {d} file(s), kept at {s}]", .{ changed_count, kp });
                } else {
                    try out.print(allocator, " [worktree: {d} file(s), diff returned]", .{changed_count});
                }
            }
        } else {
            try out.appendSlice(allocator, " [shared workspace]");
        }
        if (!ok) {
            if (entry.object.get("error_code")) |ec| {
                if (ec == .string and ec.string.len > 0) try out.print(allocator, ": {s}", .{ec.string});
            }
        } else if (entry.object.get("text")) |tv| {
            if (tv == .string) {
                const trimmed = std.mem.trim(u8, tv.string, " \t\r\n");
                if (trimmed.len > 0) {
                    var preview_len = @min(trimmed.len, 240);
                    while (preview_len > 0 and preview_len < trimmed.len and (trimmed[preview_len] & 0xc0) == 0x80) preview_len -= 1;
                    try out.appendSlice(allocator, "\n  ");
                    var lines_it = std.mem.splitScalar(u8, trimmed[0..preview_len], '\n');
                    var line_count: usize = 0;
                    while (lines_it.next()) |line| {
                        if (line_count >= 3) {
                            try out.appendSlice(allocator, " ...");
                            break;
                        }
                        if (line_count > 0) try out.appendSlice(allocator, "\n  ");
                        try out.appendSlice(allocator, std.mem.trimEnd(u8, line, "\r"));
                        line_count += 1;
                    }
                    if (preview_len < trimmed.len and line_count < 3) try out.appendSlice(allocator, "...");
                }
            }
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn extractToolArgSummary(call: zpi.model.ToolCall) []const u8 {
    if (call.arguments != .object) return "";
    const obj = call.arguments.object;
    const keys = if (std.mem.eql(u8, call.name, "bash"))
        &[_][]const u8{"command"}
    else if (std.mem.eql(u8, call.name, "grep") or std.mem.eql(u8, call.name, "find"))
        &[_][]const u8{ "pattern", "path" }
    else
        &[_][]const u8{ "path", "uri", "command", "pattern", "query", "url", "name" };
    for (keys) |key| {
        if (obj.get(key)) |val| {
            if (val == .string and val.string.len > 0) return val.string;
        }
    }
    return "";
}

/// Return the newest nonempty assistant text on the active branch. Text
/// blocks are concatenated as stored, without terminal styling or wrapping.
pub fn latestAssistantText(allocator: std.mem.Allocator, store: *const zpi.session.Store) ![]u8 {
    var cursor = store.active_leaf;
    while (cursor) |id| {
        const entry = store.entries.items[store.entryIndex(id) orelse return error.UnknownSessionEntry];
        cursor = entry.parent_id;
        if (entry.message.role != .assistant) continue;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        for (entry.message.content) |part| if (part == .text) {
            try text.appendSlice(allocator, part.text);
        };
        if (text.items.len > 0) return text.toOwnedSlice(allocator);
    }
    return error.NoAssistantReply;
}
