//! Message presentation helpers for user transcript panels and thinking blocks.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");
const markdown = @import("markdown.zig");

fn styleUserMarkdownAlloc(allocator: std.mem.Allocator, th: theme.Theme, text: []const u8, cols: usize) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var styler: markdown.MarkdownStyler = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (try styler.pushLine(allocator, th, line, cols, true)) |styled| {
            defer allocator.free(styled);
            try output.appendSlice(allocator, styled);
            try output.append(allocator, '\n');
        }
    }
    if (try styler.finish(allocator, th, cols, true)) |tail| {
        defer allocator.free(tail);
        try output.appendSlice(allocator, tail);
        try output.append(allocator, '\n');
    }
    _ = output.pop();
    return output.toOwnedSlice(allocator);
}

/// Render a user message in a full-width semantic panel that wraps to the
/// available terminal width. Colored panels include a padding row on each side
/// of the content. The caller can add a blank row after the panel.
pub fn formatUserEchoAlloc(allocator: std.mem.Allocator, th: theme.Theme, text: []const u8, terminal_cols: usize) ![]u8 {
    const safe = try terminal.safeUtf8Alloc(allocator, text);
    defer allocator.free(safe);
    const width = @max(@as(usize, 1), terminal_cols -| 1); // Leave a cell before the terminal's autowrap boundary.
    if (th.mode == .none or width < 4) {
        var plain: std.ArrayList(u8) = .empty;
        errdefer plain.deinit(allocator);
        try plain.appendSlice(allocator, "> ");
        try terminal.appendSafeTerminalBytes(&plain, allocator, safe);
        return plain.toOwnedSlice(allocator);
    }

    const expanded = try std.mem.replaceOwned(u8, allocator, safe, "\t", "    ");
    defer allocator.free(expanded);
    const wrapped = try styleUserMarkdownAlloc(allocator, th, expanded, width - 2);
    defer allocator.free(wrapped);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, wrapped, '\n');
    try appendPanelPadding(&out, allocator, th, width);
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        try th.appendOpen(&out, allocator, theme.Theme.user_panel);
        try th.appendOpen(&out, allocator, theme.Theme.user_badge);
        try out.appendSlice(allocator, "▌ ");
        try th.appendClose(&out, allocator);
        try th.appendOpen(&out, allocator, theme.Theme.user_panel);
        // Markdown closes its own style with SGR 0, which also clears the panel background.
        var rest = line;
        while (std.mem.indexOf(u8, rest, "\x1b[0m")) |index| {
            const end = index + "\x1b[0m".len;
            try out.appendSlice(allocator, rest[0..end]);
            try th.appendOpen(&out, allocator, theme.Theme.user_panel);
            rest = rest[end..];
        }
        try out.appendSlice(allocator, rest);
        try out.appendNTimes(allocator, ' ', width -| (terminal.visibleWidth(line) + 2));
        try th.appendClose(&out, allocator);
        first = false;
    }
    try out.append(allocator, '\n');
    try appendPanelPadding(&out, allocator, th, width);
    return out.toOwnedSlice(allocator);
}

fn appendPanelPadding(out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, width: usize) !void {
    try th.appendOpen(out, allocator, theme.Theme.user_panel);
    try th.appendOpen(out, allocator, theme.Theme.user_badge);
    try out.appendSlice(allocator, "▌");
    try th.appendClose(out, allocator);
    try th.appendOpen(out, allocator, theme.Theme.user_panel);
    try out.appendNTimes(allocator, ' ', width -| 1);
    try th.appendClose(out, allocator);
    try out.append(allocator, '\n');
}

pub const thinking_preview_bytes = 16 * 1024;
pub const folded_thinking_hint = "· reasoning folded (Ctrl+O to expand)";

pub fn isSingleLineThinking(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\r\n") == null;
}

pub fn thinkingPrefix(text: []const u8, limit: usize) usize {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

pub fn formatThinkingBlockAlloc(allocator: std.mem.Allocator, th: theme.Theme, raw_text: []const u8, truncated: bool, expanded: bool) ![]u8 {
    const text = std.mem.trim(u8, raw_text, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (!expanded and (truncated or !isSingleLineThinking(text))) {
        var hint_buf: [96]u8 = undefined;
        const est_tok = @max(@as(usize, 1), text.len / 4);
        const hint = std.fmt.bufPrint(&hint_buf, "▸ Thought (~{d} tok · Ctrl+O for future replies)", .{est_tok}) catch "· reasoning folded (Ctrl+O for future replies)";
        try th.paint(&out, allocator, theme.Theme.thinking, hint);
    } else {
        try th.paint(&out, allocator, theme.Theme.thinking, "· reasoning");
        try out.append(allocator, '\n');
        const body = try formatThinkingDeltaAlloc(allocator, th, text);
        defer allocator.free(body);
        try out.appendSlice(allocator, body);
        if (truncated) try out.appendSlice(allocator, "\n· reasoning preview limit reached");
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

pub fn formatThinkingDeltaAlloc(allocator: std.mem.Allocator, th: theme.Theme, delta: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const safe = try terminal.safeUtf8Alloc(allocator, delta);
    defer allocator.free(safe);
    var lines = std.mem.splitScalar(u8, safe, '\n');
    while (lines.next()) |line| {
        try markdown.appendInlineWithBase(&out, allocator, th, line, theme.Theme.thinking);
        if (lines.index != null) try out.append(allocator, '\n');
    }
    return try out.toOwnedSlice(allocator);
}

test "user panel wraps to terminal cells and closes its background on every row" {
    const allocator = std.testing.allocator;
    for ([_]usize{ 9, 40, 80 }) |cols| {
        const user = try formatUserEchoAlloc(allocator, theme.Theme.init(.truecolor), "较长的输入\twrap\nsecond", cols);
        defer allocator.free(user);
        const background = "\x1b[48;2;25;43;61m";
        const reset = "\x1b[0m";
        try std.testing.expect(std.mem.endsWith(u8, user, "\n"));
        var rows = std.mem.splitScalar(u8, user[0 .. user.len - 1], '\n');
        var count: usize = 0;
        while (rows.next()) |row| {
            try std.testing.expectEqual(cols - 1, terminal.visibleWidth(row));
            try std.testing.expect(std.mem.startsWith(u8, row, background));
            try std.testing.expect(std.mem.endsWith(u8, row, reset));
            try std.testing.expect(std.mem.indexOfScalar(u8, row, '\t') == null);
            try std.testing.expect(std.mem.indexOf(u8, row, "▌") != null);
            count += 1;
        }
        try std.testing.expect(count >= 3);
    }
}

test "UserMessage and ThinkingBlock honor NO_COLOR and sanitize control chars" {
    const allocator = std.testing.allocator;
    const user = try formatUserEchoAlloc(allocator, theme.Theme.init(.none), "hello\x07", 80);
    defer allocator.free(user);
    try std.testing.expectEqualStrings("> hello?", user);
    const plain = try formatThinkingDeltaAlloc(allocator, theme.Theme.init(.none), "step\x08");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("step?", plain);
}

test "a long single reasoning line renders its inline Markdown without folding" {
    const allocator = std.testing.allocator;
    const repeated: [280]u8 = @splat('x');
    const text = "**确认输入** " ++ repeated ++ "\n";
    const plain = try formatThinkingBlockAlloc(allocator, theme.Theme.init(.none), text, false, false);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.startsWith(u8, plain, "· reasoning\n确认输入 "));
    try std.testing.expect(std.mem.indexOf(u8, plain, "**") == null);

    const styled = try formatThinkingDeltaAlloc(allocator, theme.Theme.init(.ansi16), "start **确认输入** end");
    defer allocator.free(styled);
    var bold = theme.Theme.thinking;
    bold.bold = true;
    bold.dim = false;
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    try theme.Theme.init(.ansi16).paint(&expected, allocator, bold, "确认输入");
    try std.testing.expect(std.mem.indexOf(u8, styled, expected.items) != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "**") == null);
}
