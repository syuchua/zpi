//! Compact status-colored tool execution rows, result summaries, and diff formatting.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub fn displayName(tool_name: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_name, "read")) return "Read";
    if (std.mem.eql(u8, tool_name, "edit")) return "Edit";
    if (std.mem.eql(u8, tool_name, "write")) return "Write";
    if (std.mem.eql(u8, tool_name, "bash")) return "Bash";
    if (std.mem.eql(u8, tool_name, "grep")) return "Grep";
    if (std.mem.eql(u8, tool_name, "find")) return "Find";
    if (std.mem.eql(u8, tool_name, "ls")) return "List";
    if (std.mem.eql(u8, tool_name, "todo")) return "Todo";
    if (std.mem.eql(u8, tool_name, "subagent")) return "Subagent";
    if (std.mem.eql(u8, tool_name, "web_search")) return "Search";
    if (std.mem.eql(u8, tool_name, "web_fetch")) return "Fetch";
    if (std.mem.eql(u8, tool_name, "get_content")) return "Extract";
    if (std.mem.eql(u8, tool_name, "bg_run")) return "BgRun";
    if (std.mem.eql(u8, tool_name, "bg_status")) return "BgStatus";
    if (std.mem.eql(u8, tool_name, "bg_logs")) return "BgLogs";
    if (std.mem.eql(u8, tool_name, "bg_kill")) return "BgKill";
    if (std.mem.eql(u8, tool_name, "ask_user")) return "Ask";
    return tool_name;
}

pub fn formatDurationBuf(buf: []u8, duration_ms: u64) []const u8 {
    if (duration_ms == 0) return "";
    if (duration_ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{duration_ms}) catch "";
    const tenths = duration_ms / 100;
    return std.fmt.bufPrint(buf, "{d}.{d}s", .{ tenths / 10, tenths % 10 }) catch "";
}

pub fn countDiffStats(diff: []const u8) struct { added: usize, removed: usize } {
    var added: usize = 0;
    var removed: usize = 0;
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (line[0] == '+' and !std.mem.startsWith(u8, line, "+++ ")) {
            added += 1;
        } else if (line[0] == '-' and !std.mem.startsWith(u8, line, "--- ")) {
            removed += 1;
        }
    }
    return .{ .added = added, .removed = removed };
}

fn countNonEmptyLines(text: []const u8) usize {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return 0;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
    }
    return count;
}

fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return 0;
    return std.mem.countScalar(u8, trimmed, '\n') + 1;
}

/// Produce a concise one-line human summary for a completed tool call.
pub fn summarizeResultAlloc(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    result_text: []const u8,
    details: ?std.json.Value,
    is_error: bool,
) ![]u8 {
    if (is_error) {
        const parts = splitFailure(tool_name, result_text);
        return allocator.dupe(u8, parts.status);
    }
    if (std.mem.eql(u8, tool_name, "edit")) {
        if (details) |d| if (d == .object) if (d.object.get("diff")) |dv| if (dv == .string and dv.string.len > 0) {
            const st = countDiffStats(dv.string);
            return std.fmt.allocPrint(allocator, "+{d} -{d}", .{ st.added, st.removed });
        };
        return allocator.dupe(u8, "edited");
    }
    if (std.mem.eql(u8, tool_name, "read")) {
        const n = countLines(result_text);
        if (n == 0) return allocator.dupe(u8, "empty");
        return std.fmt.allocPrint(allocator, "{d} line{s}", .{ n, if (n == 1) "" else "s" });
    }
    if (std.mem.eql(u8, tool_name, "grep")) {
        const n = countNonEmptyLines(result_text);
        if (n == 0 or std.mem.indexOf(u8, result_text, "No matches") != null) return allocator.dupe(u8, "no matches");
        return std.fmt.allocPrint(allocator, "{d} match{s}", .{ n, if (n == 1) "" else "es" });
    }
    if (std.mem.eql(u8, tool_name, "find") or std.mem.eql(u8, tool_name, "ls")) {
        const n = countNonEmptyLines(result_text);
        if (n == 0) return allocator.dupe(u8, "empty");
        return std.fmt.allocPrint(allocator, "{d} item{s}", .{ n, if (n == 1) "" else "s" });
    }
    if (std.mem.eql(u8, tool_name, "subagent")) {
        if (details) |d| if (d == .object) if (d.object.get("results")) |rv| if (rv == .array) {
            var ok_count: usize = 0;
            for (rv.array.items) |item| {
                if (item == .object) if (item.object.get("status")) |sv| if (sv == .string and std.mem.eql(u8, sv.string, "completed")) {
                    ok_count += 1;
                };
            }
            return std.fmt.allocPrint(allocator, "{d}/{d} task{s}", .{ ok_count, rv.array.items.len, if (rv.array.items.len == 1) "" else "s" });
        };
    }
    const trimmed = std.mem.trim(u8, result_text, " \t\r\n");
    if (trimmed.len == 0) return allocator.dupe(u8, "ok");
    const lines = countLines(trimmed);
    if (lines == 1) {
        var clipped: std.ArrayList(u8) = .empty;
        errdefer clipped.deinit(allocator);
        _ = try terminal.appendClippedText(&clipped, allocator, trimmed, 56);
        return clipped.toOwnedSlice(allocator);
    }
    return std.fmt.allocPrint(allocator, "{d} lines", .{lines});
}

pub const HeaderStatus = enum { running, ok, err };

pub fn formatStartAlloc(allocator: std.mem.Allocator, th: theme.Theme, tool_name: []const u8, cols_raw: usize) ![]u8 {
    return formatStartWithArgAlloc(allocator, th, tool_name, "", cols_raw);
}

pub fn formatStartWithArgAlloc(
    allocator: std.mem.Allocator,
    th: theme.Theme,
    tool_name: []const u8,
    arg_summary: []const u8,
    cols_raw: usize,
) ![]u8 {
    return formatHeaderStatusAlloc(allocator, th, tool_name, arg_summary, cols_raw, .running);
}

pub fn formatInputAlloc(allocator: std.mem.Allocator, th: theme.Theme, tool_name: []const u8, arg_summary: []const u8, cols: usize) ![]u8 {
    return formatHeaderStatusAlloc(allocator, th, tool_name, arg_summary, cols, .running);
}

pub fn formatHeaderStatusAlloc(
    allocator: std.mem.Allocator,
    th: theme.Theme,
    tool_name: []const u8,
    arg_summary: []const u8,
    cols: usize,
    status: HeaderStatus,
) ![]u8 {
    const max_cols = @max(cols, 8) -| 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.append(allocator, '\n');
    const dot_spec = switch (status) {
        .running => theme.Theme.accent,
        .ok => theme.Theme.tool_ok,
        .err => theme.Theme.tool_err,
    };
    const dot_glyph: []const u8 = if (th.mode == .none) switch (status) {
        .running => "* ",
        .ok => "+ ",
        .err => "! ",
    } else "● ";
    try th.paint(&out, allocator, dot_spec, dot_glyph);
    try th.appendOpen(&out, allocator, theme.Theme.tool_header);
    const label = displayName(tool_name);
    const name_budget = max_cols -| (terminal.visibleWidth(out.items) + 2);
    _ = try terminal.appendClippedText(&out, allocator, label, name_budget);
    try th.appendClose(&out, allocator);

    if (arg_summary.len > 0) {
        const arg_budget = max_cols -| (terminal.visibleWidth(out.items) + 2);
        if (arg_budget >= 4) {
            var safe_arg: std.ArrayList(u8) = .empty;
            defer safe_arg.deinit(allocator);
            _ = try terminal.appendClippedText(&safe_arg, allocator, arg_summary, arg_budget);
            if (safe_arg.items.len > 0) {
                try out.append(allocator, ' ');
                try th.appendOpen(&out, allocator, theme.Theme.tool_hint);
                try out.appendSlice(allocator, safe_arg.items);
                try th.appendClose(&out, allocator);
            }
        }
    }
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

pub fn formatBodyLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "│ ");
    try terminal.appendSanitizedText(&out, allocator, text);
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

pub fn formatBodyBlockAlloc(
    allocator: std.mem.Allocator,
    th: theme.Theme,
    text: []const u8,
    max_lines: usize,
) !struct { text: []u8, lines_written: usize, truncated: bool } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    var truncated = false;
    while (it.next()) |raw_line| {
        if (count >= max_lines) {
            truncated = true;
            break;
        }
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        try th.paint(&out, allocator, theme.Theme.border, "│ ");
        try terminal.appendSanitizedText(&out, allocator, line);
        try out.append(allocator, '\n');
        count += 1;
    }
    return .{
        .text = try out.toOwnedSlice(allocator),
        .lines_written = count,
        .truncated = truncated,
    };
}

/// Format a bounded, terminal-width-aware preview. Truncation is based on
/// wrapped display rows so an unusually long single line cannot flood scrollback.
pub fn formatBodyPreviewAlloc(
    allocator: std.mem.Allocator,
    th: theme.Theme,
    text: []const u8,
    max_lines: usize,
    cols_raw: usize,
) !struct { text: []u8, lines_written: usize, truncated: bool } {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const cols = @max(cols_raw, 4) -| 3;
    var count: usize = 0;
    var truncated = false;
    var logical = std.mem.splitScalar(u8, text, '\n');
    while (logical.next()) |raw_line| {
        const clean = try terminal.safeUtf8Alloc(allocator, std.mem.trimEnd(u8, raw_line, "\r"));
        defer allocator.free(clean);
        const wrapped = try terminal.wrapAnsiAlloc(allocator, clean, cols);
        defer allocator.free(wrapped);
        var rows = std.mem.splitScalar(u8, wrapped, '\n');
        while (rows.next()) |row| {
            if (count >= max_lines) {
                truncated = true;
                break;
            }
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            try terminal.appendSanitizedText(&out, allocator, row);
            try out.append(allocator, '\n');
            count += 1;
        }
        if (truncated) break;
    }
    return .{ .text = try out.toOwnedSlice(allocator), .lines_written = count, .truncated = truncated };
}

pub fn formatSpillLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "│ ");
    try th.appendOpen(&out, allocator, theme.Theme.muted);
    try out.appendSlice(allocator, "[full output: ");
    try terminal.appendSanitizedText(&out, allocator, path);
    try out.append(allocator, ']');
    try th.appendClose(&out, allocator);
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

pub fn formatEndOkAlloc(allocator: std.mem.Allocator, th: theme.Theme) ![]u8 {
    return formatEndOkWithSummaryAlloc(allocator, th, "", 0);
}

pub fn formatEndOkWithDurationAlloc(allocator: std.mem.Allocator, th: theme.Theme, duration_ms: u64) ![]u8 {
    return formatEndOkWithSummaryAlloc(allocator, th, "", duration_ms);
}

pub fn formatEndOkWithSummaryAlloc(allocator: std.mem.Allocator, th: theme.Theme, summary: []const u8, duration_ms: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "╰─ ");
    try th.paint(&out, allocator, theme.Theme.tool_ok, "✓");
    if (summary.len > 0) {
        try out.append(allocator, ' ');
        try th.appendOpen(&out, allocator, theme.Theme.muted);
        try terminal.appendSanitizedText(&out, allocator, summary);
        try th.appendClose(&out, allocator);
    }
    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationBuf(&dur_buf, duration_ms);
    if (dur.len > 0) {
        try th.appendOpen(&out, allocator, theme.Theme.muted);
        try out.appendSlice(allocator, if (summary.len > 0) " · " else " ");
        try out.appendSlice(allocator, dur);
        try th.appendClose(&out, allocator);
    }
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

/// Keep diagnostic output in the foldable body. Bash appends a stable status
/// line to its result text; show that line even when its output is collapsed.
pub fn splitFailure(tool_name: []const u8, text: []const u8) struct { body: []const u8, status: []const u8 } {
    if (std.mem.eql(u8, tool_name, "bash")) {
        if (std.mem.lastIndexOf(u8, text, "\n\n")) |end| {
            const last = text[end + 2 ..];
            const prefix = "Command exited with code ";
            if (std.mem.eql(u8, last, "Command terminated without an exit code")) return .{ .body = text[0..end], .status = last };
            if (std.mem.startsWith(u8, last, prefix)) {
                const code = last[prefix.len..];
                if (code.len > 0 and code.len <= 3) {
                    var digits = true;
                    for (code) |byte| digits = digits and std.ascii.isDigit(byte);
                    if (digits) return .{ .body = text[0..end], .status = last };
                }
            }
        }
    }
    return .{ .body = text, .status = "Failed" };
}

pub fn formatEndErrorAlloc(allocator: std.mem.Allocator, th: theme.Theme, err_text: []const u8) ![]u8 {
    return formatEndErrorWithDurationAlloc(allocator, th, err_text, 0);
}

pub fn formatEndErrorWithDurationAlloc(allocator: std.mem.Allocator, th: theme.Theme, err_text: []const u8, duration_ms: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "╰─ ");
    try th.appendOpen(&out, allocator, theme.Theme.tool_err);
    try out.appendSlice(allocator, "✗ ");
    try terminal.appendSanitizedText(&out, allocator, err_text);
    try th.appendClose(&out, allocator);
    var dur_buf: [24]u8 = undefined;
    const dur = formatDurationBuf(&dur_buf, duration_ms);
    if (dur.len > 0) {
        try th.appendOpen(&out, allocator, theme.Theme.muted);
        try out.appendSlice(allocator, " · ");
        try out.appendSlice(allocator, dur);
        try th.appendClose(&out, allocator);
    }
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

pub fn formatDiffLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, line: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "│ ");
    const spec = if (std.mem.startsWith(u8, line, "+"))
        theme.Theme.diff_add
    else if (std.mem.startsWith(u8, line, "-"))
        theme.Theme.diff_del
    else if (std.mem.startsWith(u8, line, "@@"))
        theme.Theme.diff_hunk
    else
        theme.Theme.muted;
    try th.appendOpen(&out, allocator, spec);
    try terminal.appendSanitizedText(&out, allocator, line);
    try th.appendClose(&out, allocator);
    try out.append(allocator, '\n');
    return try out.toOwnedSlice(allocator);
}

test "ToolCard formats compact headers, summaries, durations, and diff colors" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);

    const start = try formatStartAlloc(a, th, "bash", 60);
    defer a.free(start);
    try std.testing.expect(std.mem.indexOf(u8, start, "Bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, start, "●") != null);

    const plus = try formatDiffLineAlloc(a, th, "+2 BETA");
    defer a.free(plus);
    try std.testing.expect(std.mem.indexOf(u8, plus, "\x1b[32m+2 BETA\x1b[0m") != null);

    const minus = try formatDiffLineAlloc(a, th, "-2 beta");
    defer a.free(minus);
    try std.testing.expect(std.mem.indexOf(u8, minus, "\x1b[31m-2 beta\x1b[0m") != null);

    const end_ok = try formatEndOkWithSummaryAlloc(a, th, "42 lines", 15);
    defer a.free(end_ok);
    try std.testing.expect(std.mem.indexOf(u8, end_ok, "42 lines") != null);
    try std.testing.expect(std.mem.indexOf(u8, end_ok, "15ms") != null);

    const end_err = try formatEndErrorAlloc(a, th, "CommandFailed");
    defer a.free(end_err);
    try std.testing.expect(std.mem.indexOf(u8, end_err, "╰─") != null);
    try std.testing.expect(std.mem.indexOf(u8, end_err, "CommandFailed") != null);

    const with_arg = try formatStartWithArgAlloc(a, th, "edit", "src/main.zig", 70);
    defer a.free(with_arg);
    try std.testing.expect(std.mem.indexOf(u8, with_arg, "Edit") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_arg, "src/main.zig") != null);

    const s_read = try summarizeResultAlloc(a, "read", "a\nb\nc\n", null, false);
    defer a.free(s_read);
    try std.testing.expectEqualStrings("3 lines", s_read);

    const plain = theme.Theme.init(.none);
    const block = try formatBodyBlockAlloc(a, plain, "one\ntwo\nthree", 2);
    defer a.free(block.text);
    try std.testing.expectEqual(@as(usize, 2), block.lines_written);
    try std.testing.expect(block.truncated);
    try std.testing.expectEqualStrings("│ one\n│ two\n", block.text);

    const preview = try formatBodyPreviewAlloc(a, plain, "0123456789abcdef", 2, 8);
    defer a.free(preview.text);
    try std.testing.expectEqual(@as(usize, 2), preview.lines_written);
    try std.testing.expect(preview.truncated);
    try std.testing.expectEqualStrings("│ 01234\n│ 56789\n", preview.text);

    // Status-colored header dots: amber running, green ok, red err.
    const tc_amber = theme.Theme.initWithPreset(.truecolor, .amber);
    const hdr_run = try formatHeaderStatusAlloc(a, tc_amber, "read", "a.zig", 60, .running);
    defer a.free(hdr_run);
    try std.testing.expect(std.mem.indexOf(u8, hdr_run, "\x1b[38;2;247;164;29m● \x1b[0m") != null);
    const hdr_ok = try formatHeaderStatusAlloc(a, tc_amber, "read", "a.zig", 60, .ok);
    defer a.free(hdr_ok);
    try std.testing.expect(std.mem.indexOf(u8, hdr_ok, "\x1b[38;2;152;195;121m● \x1b[0m") != null);
    const hdr_err = try formatHeaderStatusAlloc(a, tc_amber, "read", "a.zig", 60, .err);
    defer a.free(hdr_err);
    try std.testing.expect(std.mem.indexOf(u8, hdr_err, "\x1b[38;2;224;108;117m● \x1b[0m") != null);
}
