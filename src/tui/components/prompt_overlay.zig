//! Rendering for the prompt and pending-message area while a turn is active.
const std = @import("std");
const editor = @import("../editor.zig");
const pending_message = @import("../pending_message.zig");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const Frame = struct { bytes: []u8, cursor_row: usize };
pub const Preview = pending_message.Preview;

pub fn render(
    allocator: std.mem.Allocator,
    editor_state: *const editor.EditorState,
    followups: []const []const u8,
    cols_raw: usize,
    color: bool,
) !Frame {
    const previews = try allocator.alloc(Preview, followups.len);
    defer allocator.free(previews);
    for (followups, previews, 0..) |text, *preview, i| {
        preview.* = .{ .key = .{ .kind = .queued, .id = i }, .text = text, .number = i + 1 };
    }
    return renderWithChrome(allocator, editor_state, previews, cols_raw, color, theme.Theme.init(if (color) .ansi16 else .none), null, &.{}, &.{});
}

pub fn renderWithChrome(
    allocator: std.mem.Allocator,
    editor_state: *const editor.EditorState,
    followups: []const Preview,
    cols_raw: usize,
    color: bool,
    th: theme.Theme,
    loader_line: ?[]const u8,
    footer_lines: []const []const u8,
    popup_lines: []const []const u8,
) !Frame {
    const show_editor = loader_line != null or editor_state.buf.items.len > 0;
    if (followups.len == 0 and !show_editor) {
        return .{ .bytes = try allocator.alloc(u8, 0), .cursor_row = 0 };
    }
    const cols = @max(cols_raw, 4);
    const max_preview_cols = @max(1, cols -| 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var rows_above: usize = 0;
    if (loader_line) |line| {
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, "\r\n");
        rows_above += 1;
    }
    if (followups.len > 0) {
        const shown = @min(followups.len, pending_message.max_visible);
        for (followups[0..shown]) |item| {
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            try pending_message.appendPreview(&out, allocator, item, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (followups.len > shown) {
            var more_buf: [48]u8 = undefined;
            const has_steering = for (followups) |item| {
                if (item.key.kind == .steer) break true;
            } else false;
            const more = try std.fmt.bufPrint(&more_buf, "  (+{d} more {s})", .{ followups.len - shown, if (has_steering) "pending" else "queued" });
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            _ = try terminal.appendClippedText(&out, allocator, more, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (editor_state.buf.items.len == 0) {
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            var has_steer = false;
            var has_queued = false;
            for (followups) |item| switch (item.key.kind) {
                .steer => has_steer = true,
                .queued => has_queued = true,
            };
            const hint = if (has_steer and has_queued) "  Alt+Up edit queued · Alt+Down edit steer" else if (has_steer) "  Alt+Down edit steer" else "  Alt+Up edit queued";
            _ = try terminal.appendClippedText(&out, allocator, hint, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            if (!show_editor) return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = rows_above };
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
    }

    if (show_editor) {
        const shell_mode = std.mem.startsWith(u8, editor_state.buf.items, "!");
        const display = try editor_state.displayText(cols -| 1);
        defer display.deinit(editor_state.allocator);
        if (th.mode != .none) {
            _ = try editor.EditorState.appendRuleLine(&out, allocator, th, cols, shell_mode);
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (shell_mode) {
            try th.paint(&out, allocator, theme.Theme.tool_ok, "! ");
        } else {
            try out.appendSlice(allocator, if (color) "\x1b[36m>\x1b[0m " else "> ");
        }
        const layout = terminal.computeLayout(display.text, display.cursor, cols, 2);
        try terminal.appendSafeTerminalBytes(&out, allocator, display.text);
        var bottom_row = layout.end_row;
        var bottom_col = layout.end_col;
        if (th.mode != .none and footer_lines.len != 4) {
            try out.appendSlice(allocator, "\r\n");
            bottom_col = try editor.EditorState.appendRuleLine(&out, allocator, th, cols, shell_mode);
            bottom_row += 1;
        }
        for (popup_lines) |line| {
            try out.appendSlice(allocator, "\r\n");
            try out.appendSlice(allocator, line);
            bottom_row += 1;
            bottom_col = terminal.visibleWidth(line);
        }
        for (footer_lines) |line| {
            if (line.len == 0) continue;
            try out.appendSlice(allocator, "\r\n");
            try out.appendSlice(allocator, line);
            bottom_row += 1;
            bottom_col = terminal.visibleWidth(line);
        }
        if (bottom_row > layout.cursor_row) try out.print(allocator, "\x1b[{d}A", .{bottom_row - layout.cursor_row});
        if (bottom_col != layout.cursor_col or bottom_row != layout.cursor_row) {
            try out.append(allocator, '\r');
            if (layout.cursor_col > 0) try out.print(allocator, "\x1b[{d}C", .{layout.cursor_col});
        }
        return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = rows_above + layout.cursor_row };
    }

    return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = 0 };
}
