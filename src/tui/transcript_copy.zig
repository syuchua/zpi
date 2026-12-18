//! Clipboard extraction from the retained transcript, including rows that
//! scrolled out of the viewport during a drag.
const std = @import("std");
const terminal = @import("terminal.zig");
const layout = @import("fullscreen_render.zig");
const markdown = @import("components/markdown.zig");
const selection = @import("text_selection.zig");
const View = @import("components/conversation_view.zig").ConversationView;

pub fn copyAlloc(a: std.mem.Allocator, view: *const View, range: selection.Range) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const rows = view.scroll_rows.items;
    const first = view.scrollIndex(range.first.row);
    var start: usize = if (first == 0) 1 else rows[first - 1].end + 1;
    var have_line = false;
    for (rows[first..]) |row| {
        if (start > range.last.row) break;
        defer start = row.end + 1;
        if (row.id < view.first_id or row.id >= view.end()) return null;
        const text = view.lineAt(row.id) orelse return null;
        _ = scratch.reset(.retain_capacity);
        const line = try copyLine(scratch.allocator(), view, row.id, text, range, start, row.end) orelse continue;
        if (have_line) try out.append(a, '\n');
        try out.appendSlice(a, line);
        have_line = true;
    }
    if (start <= range.last.row and view.pending.items.len != 0) {
        if (try copyLine(scratch.allocator(), view, null, view.pending.items, range, start, view.visual_end)) |line| {
            if (have_line) try out.append(a, '\n');
            try out.appendSlice(a, line);
        }
    }
    if (std.mem.trim(u8, out.items, "\n").len == 0) return null;
    return try out.toOwnedSlice(a);
}

// The scratch allocator is reset after every logical line. Only the two
// endpoints need column clipping. Keep all intermediate Markdown verbatim.
fn copyLine(a: std.mem.Allocator, view: *const View, id: ?usize, text: []const u8, range: selection.Range, start: usize, end: usize) !?[]const u8 {
    const width = @as(usize, view.frame_size.col) -| 1;
    const source = if (id) |line| view.markdownAt(line) else null;
    if (source != null and start > range.first.row and end < range.last.row) return source;
    const formatted = try layout.formatTranscriptLine(a, view, id, text, width);
    if (!formatted.selectable) return null;
    const wrapped = formatted.wrapped;
    const gutter = formatted.prefix;
    const offset = formatted.added_gutter;
    var parts = std.mem.splitScalar(u8, wrapped, '\n');
    var row = start;
    var full = range.first.row <= start and range.last.row >= end;
    var selected: std.ArrayList(u8) = .empty;
    var first = true;
    while (parts.next()) |part| : (row += 1) {
        if (row < range.first.row or row > range.last.row) continue;
        const last = @min(width, terminal.visibleWidth(part) + offset);
        const hit: selection.Row = .{ .id = id, .prefix = gutter, .width = last, .selectable = true };
        if (!first) try selected.append(a, '\n');
        first = false;
        if (range.columns(row, hit)) |cols| {
            if (cols.start != gutter or cols.end != last) full = false;
            try selection.appendCells(&selected, a, part, .{ .start = cols.start - offset, .end = cols.end - offset });
        } else if (last > gutter) full = false;
    }
    if (source) |raw| {
        if (full) return raw;
        if (start == end and selected.items.len != 0) {
            const plain = try terminal.stripAnsi(a, wrapped);
            const from = if (range.first.row == start) range.first.col - 1 else 0;
            return markdown.selectedSource(raw, plain, from, selected.items);
        }
    }
    return selected.items;
}

test "reverse drag restores headings, soft wraps, code fences and a reflowed table" {
    const a = std.testing.allocator;
    var view = View.init(a);
    defer view.deinit();
    view.frame_theme = @import("theme.zig").Theme.init(.ansi16);
    view.frame_size.col = 21;
    const body = "## Heading\n- [x] **done**\nordinary text over twenty columns\n```zig\nconst very_long_name = 123456;\n```";
    var md: markdown.MarkdownStyler = .{};
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const styled = (try md.pushLine(a, view.frame_theme, raw, 20, false)).?;
        defer a.free(styled);
        try view.appendMarkdownLine(styled, raw);
    }
    const table = "| Name | 值 |\n| --- | --- |\n| **a** | 中文 |";
    try view.appendMarkdownTable(table);
    _ = try layout.layoutScrollbar(&view, 20, 0, 5);
    const range = selection.Range.init(.{ .row = view.visual_end, .col = 20 }, .{ .row = 1, .col = 1 }).?;
    const copied = (try copyAlloc(a, &view, range)).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings(body ++ "\n" ++ table, copied);
}

test "partial selection restores complete inline spans and clips wide characters" {
    const a = std.testing.allocator;
    var view = View.init(a);
    defer view.deinit();
    view.frame_size.col = 80;
    try view.appendMarkdownLine("  ☑ 中文 \x1b[1mbold\x1b[0m end", "  - [x] 中文 **bold** end");
    _ = try layout.layoutScrollbar(&view, 79, 0, 5);
    for ([_]struct { from: usize, to: usize, expected: []const u8 }{
        .{ .from = 10, .to = 13, .expected = "**bold**" },
        .{ .from = 10, .to = 12, .expected = "bol" },
        .{ .from = 6, .to = 7, .expected = "中文" },
        .{ .from = 1, .to = 13, .expected = "  - [x] 中文 **bold**" },
    }) |case| {
        const range = selection.Range.init(.{ .row = 1, .col = case.from }, .{ .row = 1, .col = case.to }).?;
        const copied = (try copyAlloc(a, &view, range)).?;
        defer a.free(copied);
        try std.testing.expectEqualStrings(case.expected, copied);
    }
}

test "offscreen copy skips folded tool content, hints and decorative gutters" {
    const a = std.testing.allocator;
    var view = View.init(a);
    defer view.deinit();
    view.frame_size.col = 80;
    try view.appendText("before\n");
    try view.appendToolBodyFolded("中\ne\xcc\x81xy\nhidden", "call", 2, false);
    try view.appendText("after\n");
    try view.layoutTools(79);
    _ = try layout.layoutScrollbar(&view, 79, 0, 2);
    const range = selection.Range.init(.{ .row = view.visual_end, .col = 5 }, .{ .row = 2, .col = 4 }).?;
    const copied = (try copyAlloc(a, &view, range)).?;
    defer a.free(copied);
    try std.testing.expectEqualStrings("中\ne\xcc\x81xy\nafter", copied);
}
