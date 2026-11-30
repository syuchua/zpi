//! Bordered, status-colored tool execution cards and unified diff formatting.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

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
    return formatHeaderAlloc(allocator, th, tool_name, arg_summary, cols_raw, false);
}

pub fn formatInputAlloc(allocator: std.mem.Allocator, th: theme.Theme, tool_name: []const u8, arg_summary: []const u8, cols: usize) ![]u8 {
    return formatHeaderAlloc(allocator, th, tool_name, arg_summary, cols, true);
}

fn formatHeaderAlloc(allocator: std.mem.Allocator, th: theme.Theme, tool_name: []const u8, arg_summary: []const u8, cols: usize, show_input_title: bool) ![]u8 {
    const max_cols = @max(cols, 4) -| 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.append(allocator, '\n');
    try th.paint(&out, allocator, theme.Theme.border, "╭─ ");
    if (show_input_title) {
        try th.paint(&out, allocator, theme.Theme.tool_input, "Input");
        try out.appendSlice(allocator, " · ");
    }
    try th.appendOpen(&out, allocator, theme.Theme.tool_header);
    try out.appendSlice(allocator, "[tool: ");
    const name_budget = max_cols -| (terminal.visibleWidth(out.items) + 4);
    _ = try terminal.appendClippedText(&out, allocator, tool_name, name_budget);
    try out.append(allocator, ']');
    try th.appendClose(&out, allocator);

    if (arg_summary.len > 0) {
        const arg_budget = max_cols -| (terminal.visibleWidth(out.items) + 4);
        if (arg_budget >= 4) {
            var safe_arg: std.ArrayList(u8) = .empty;
            defer safe_arg.deinit(allocator);
            _ = try terminal.appendClippedText(&safe_arg, allocator, arg_summary, arg_budget);
            if (safe_arg.items.len > 0) {
                try out.append(allocator, ' ');
                try th.appendOpen(&out, allocator, theme.Theme.accent);
                try out.appendSlice(allocator, safe_arg.items);
                try th.appendClose(&out, allocator);
            }
        }
    }
    try out.append(allocator, ' ');

    const fill = max_cols -| terminal.visibleWidth(out.items);
    if (fill > 0) {
        try th.appendOpen(&out, allocator, theme.Theme.border);
        for (0..fill) |_| try out.appendSlice(allocator, "─");
        try th.appendClose(&out, allocator);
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
    return formatEndOkWithDurationAlloc(allocator, th, 0);
}

pub fn formatEndOkWithDurationAlloc(allocator: std.mem.Allocator, th: theme.Theme, duration_ms: u64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "╰─ ");
    try th.paint(&out, allocator, theme.Theme.tool_ok, "✓");
    if (duration_ms >= 100) {
        const tenths = duration_ms / 100;
        try out.append(allocator, ' ');
        try th.appendOpen(&out, allocator, theme.Theme.muted);
        try out.print(allocator, "{d}.{d}s", .{ tenths / 10, tenths % 10 });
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
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try th.paint(&out, allocator, theme.Theme.border, "╰─ ");
    try th.appendOpen(&out, allocator, theme.Theme.tool_err);
    try out.appendSlice(allocator, "✗ ");
    try terminal.appendSanitizedText(&out, allocator, err_text);
    try th.appendClose(&out, allocator);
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

test "ToolCard and DiffView preserve tool markers and diff colors" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);

    const start = try formatStartAlloc(a, th, "bash", 60);
    defer a.free(start);
    try std.testing.expect(std.mem.indexOf(u8, start, "[tool: bash]") != null);
    try std.testing.expect(std.mem.indexOf(u8, start, "╭─") != null);

    const plus = try formatDiffLineAlloc(a, th, "+2 BETA");
    defer a.free(plus);
    try std.testing.expect(std.mem.indexOf(u8, plus, "\x1b[32m+2 BETA\x1b[0m") != null);

    const minus = try formatDiffLineAlloc(a, th, "-2 beta");
    defer a.free(minus);
    try std.testing.expect(std.mem.indexOf(u8, minus, "\x1b[31m-2 beta\x1b[0m") != null);

    const end_err = try formatEndErrorAlloc(a, th, "boom");
    defer a.free(end_err);
    try std.testing.expect(std.mem.indexOf(u8, end_err, "╰─") != null);
    try std.testing.expect(std.mem.indexOf(u8, end_err, "boom") != null);

    const with_arg = try formatStartWithArgAlloc(a, theme.Theme.init(.none), "edit", "src/main.zig", 60);
    defer a.free(with_arg);
    try std.testing.expect(std.mem.indexOf(u8, with_arg, "[tool: edit] src/main.zig") != null);

    const block = try formatBodyBlockAlloc(a, theme.Theme.init(.none), "one\ntwo\nthree", 2);
    defer a.free(block.text);
    try std.testing.expectEqual(@as(usize, 2), block.lines_written);
    try std.testing.expect(block.truncated);
    try std.testing.expectEqualStrings("│ one\n│ two\n", block.text);

    const preview = try formatBodyPreviewAlloc(a, theme.Theme.init(.none), "012345678901234567890", 2, 8);
    defer a.free(preview.text);
    try std.testing.expectEqual(@as(usize, 2), preview.lines_written);
    try std.testing.expect(preview.truncated);
    try std.testing.expectEqualStrings("│ 01234\n│ 56789\n", preview.text);
}
