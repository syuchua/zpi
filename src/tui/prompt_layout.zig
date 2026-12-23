//! Visual rows of the fullscreen editor. Painting and hit testing use the
//! same cell widths and UTF-8 byte boundaries.
const std = @import("std");
const terminal = @import("terminal.zig");

pub fn prefixWidth(width: usize) usize {
    return if (width >= 3) 2 else 0;
}

const Cell = struct {
    len: usize,
    width: usize,
    replacement: bool,

    fn read(text: []const u8, available: usize) Cell {
        const sequence_len = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
        const decoded = if (sequence_len <= text.len) std.unicode.utf8Decode(text[0..sequence_len]) catch null else null;
        const len = if (decoded == null) 1 else sequence_len;
        const cp = decoded orelse '?';
        if (cp == '\t') return .{ .len = 1, .width = @min(4, available), .replacement = false };
        const width = terminal.codepointWidth(cp);
        if (decoded == null or cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or width > available) {
            return .{ .len = len, .width = @min(1, available), .replacement = true };
        }
        return .{ .len = len, .width = width, .replacement = false };
    }
};

pub const Row = struct {
    start: usize,
    end: usize,

    /// Screen columns are zero-based. The prompt and continuation indent
    /// snap to the row start. Empty space snaps to the row end.
    pub fn offsetAt(self: Row, text: []const u8, width: usize, col: usize) usize {
        const prefix = prefixWidth(width);
        if (col < prefix) return self.start;
        var cell_col = prefix;
        var offset = self.start;
        while (offset < self.end) {
            const cell = Cell.read(text[offset..self.end], width - prefix);
            if (col < cell_col + cell.width) return offset;
            cell_col += cell.width;
            offset += cell.len;
        }
        return self.end;
    }

    fn cursorCol(self: Row, text: []const u8, width: usize, cursor: usize) usize {
        const prefix = prefixWidth(width);
        var col = prefix;
        var offset = self.start;
        while (offset < cursor) {
            const cell = Cell.read(text[offset..self.end], width - prefix);
            col += cell.width;
            offset += cell.len;
        }
        return col;
    }

    pub fn appendText(self: Row, out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8, width: usize) !void {
        return self.appendTextSelected(out, a, text, width, 0, 0, false);
    }

    pub fn appendTextSelected(
        self: Row,
        out: *std.ArrayList(u8),
        a: std.mem.Allocator,
        text: []const u8,
        width: usize,
        sel_start: usize,
        sel_end: usize,
        use_sgr: bool,
    ) !void {
        const available = width - prefixWidth(width);
        if (available == 0) return;
        const has_sel = use_sgr and sel_end > sel_start;
        var in_sel = false;
        var offset = self.start;
        while (offset < self.end) {
            const want_sel = has_sel and offset >= sel_start and offset < sel_end;
            if (want_sel != in_sel) {
                try out.appendSlice(a, if (want_sel) "\x1b[7m" else "\x1b[27m");
                in_sel = want_sel;
            }
            const cell = Cell.read(text[offset..self.end], available);
            if (cell.replacement) {
                try out.append(a, '?');
            } else if (text[offset] == '\t') {
                try out.appendNTimes(a, ' ', cell.width);
            } else {
                try out.appendSlice(a, text[offset..][0..cell.len]);
            }
            offset += cell.len;
        }
        if (in_sel) try out.appendSlice(a, "\x1b[27m");
    }
};

pub const Layout = struct {
    rows: std.ArrayList(Row) = .empty,
    cursor_row: usize,
    cursor_col: usize,

    pub fn deinit(self: *Layout, a: std.mem.Allocator) void {
        self.rows.deinit(a);
    }

    /// Keep the previous top prompt row when it still shows the caret.
    pub fn firstVisible(self: Layout, previous: usize, count: usize) usize {
        return std.math.clamp(previous, self.cursor_row -| (count -| 1), @min(self.cursor_row, self.rows.items.len -| count));
    }
};

pub fn build(a: std.mem.Allocator, text: []const u8, cursor: usize, width: usize) !Layout {
    var layout: Layout = .{ .cursor_row = 0, .cursor_col = 0 };
    errdefer layout.deinit(a);
    const available = width - prefixWidth(width);
    var start: usize = 0;
    var offset: usize = 0;
    var used: usize = 0;
    while (offset < text.len) {
        if (text[offset] == '\n') {
            try layout.rows.append(a, .{ .start = start, .end = offset });
            offset += 1;
            start = offset;
            used = 0;
            continue;
        }
        const cell = Cell.read(text[offset..], available);
        if (used + cell.width > available) {
            try layout.rows.append(a, .{ .start = start, .end = offset });
            start = offset;
            used = 0;
        }
        used += cell.width;
        offset += cell.len;
    }
    try layout.rows.append(a, .{ .start = start, .end = text.len });
    // A shared soft-wrap boundary belongs to the continuation row. Hard
    // newlines occupy a byte between the preceding row and the next row.
    for (layout.rows.items, 0..) |row, index| {
        if (row.start > cursor) break;
        layout.cursor_row = index;
    }
    layout.cursor_col = layout.rows.items[layout.cursor_row].cursorCol(text, width, cursor);
    return layout;
}

pub const Frame = struct {
    rows: std.ArrayList(Row) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// One-based terminal row of the first visible prompt row.
    screen_row: usize = 0,
    first_visible: usize = 0,

    pub fn clear(self: *Frame) void {
        self.rows.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.screen_row = 0;
        self.first_visible = 0;
    }

    pub fn deinit(self: *Frame, a: std.mem.Allocator) void {
        self.rows.deinit(a);
        self.text.deinit(a);
    }

    pub fn rowAt(self: Frame, screen_row: usize) ?Row {
        if (screen_row < self.screen_row) return null;
        const index = screen_row - self.screen_row;
        return if (index < self.rows.items.len) self.rows.items[index] else null;
    }
};

test "prompt click offsets share UTF-8 cell boundaries with painting" {
    const a = std.testing.allocator;
    const text = "A界e\u{301}Z";
    var layout = try build(a, text, "A界e\u{301}".len, 10);
    defer layout.deinit(a);
    const row = layout.rows.items[0];
    try std.testing.expectEqual(@as(usize, 6), layout.cursor_col);
    const expected = [_]usize{ 0, 0, 0, 1, 1, 4, 7, 8, 8, 8, 8 };
    for (expected, 0..) |offset, col| try std.testing.expectEqual(offset, row.offsetAt(text, 10, col));
}

test "prompt wraps wide glyphs and preserves consecutive and trailing newlines" {
    const a = std.testing.allocator;
    const text = "abc界\n\nZ\n";
    var layout = try build(a, text, 3, 6);
    defer layout.deinit(a);
    try std.testing.expectEqualSlices(Row, &.{
        .{ .start = 0, .end = 3 },
        .{ .start = 3, .end = 6 },
        .{ .start = 7, .end = 7 },
        .{ .start = 8, .end = 9 },
        .{ .start = 10, .end = 10 },
    }, layout.rows.items);
    try std.testing.expectEqual(@as(usize, 1), layout.cursor_row);
    try std.testing.expectEqual(@as(usize, 2), layout.cursor_col);
    try std.testing.expectEqual(@as(usize, 7), layout.rows.items[2].offsetAt(text, 6, 5));
}

test "full prompt rows leave a caret cell even when followed by a newline" {
    const a = std.testing.allocator;
    var layout = try build(a, "abcd\n", 4, 6);
    defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), layout.rows.items.len);
    try std.testing.expectEqual(@as(usize, 0), layout.cursor_row);
    try std.testing.expectEqual(@as(usize, 6), layout.cursor_col);
}

test "prompt viewport keeps the caret visible and retains its top row when possible" {
    const a = std.testing.allocator;
    const text = "0\n1\n2\n3\n4\n5";
    var layout = try build(a, text, 8, 6);
    defer layout.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), layout.firstVisible(0, 3));
    try std.testing.expectEqual(@as(usize, 3), layout.firstVisible(4, 3));
    var frame: Frame = .{ .screen_row = 10 };
    defer frame.deinit(a);
    try frame.rows.appendSlice(a, layout.rows.items[2..5]);
    try std.testing.expectEqual(@as(usize, 4), frame.rowAt(10).?.start);
    try std.testing.expectEqual(@as(usize, 8), frame.rowAt(12).?.start);
    try std.testing.expect(frame.rowAt(9) == null);
    try std.testing.expect(frame.rowAt(13) == null);
}

test "tabs and narrow rows share the same painted and clickable widths" {
    const a = std.testing.allocator;
    const text = "\t界";
    var layout = try build(a, text, text.len, 3);
    defer layout.deinit(a);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try layout.rows.items[0].appendText(&out, a, text, 3);
    try layout.rows.items[1].appendText(&out, a, text, 3);
    try std.testing.expectEqualStrings(" ?", out.items);
    try std.testing.expectEqual(@as(usize, 0), layout.rows.items[0].offsetAt(text, 3, 2));
    try std.testing.expectEqual(@as(usize, 1), layout.rows.items[1].offsetAt(text, 3, 2));
}
