//! Cell ranges shared by fullscreen highlighting and clipboard extraction.
const std = @import("std");
const terminal = @import("terminal.zig");

pub const Point = struct { row: usize, col: usize }; // 1-based terminal cells
pub const Row = struct {
    id: ?usize,
    visual: usize = 0, // one-based wrapped row in the retained transcript
    wrap_from_end: usize = 0,
    prefix: usize = 0,
    width: usize = 0,
    selectable: bool = false,
    fingerprint: u64 = 0,
};
pub const Columns = struct { start: usize, end: usize }; // zero-based, half-open

/// The press stays fixed even when the pointer crosses it.
pub const Gesture = struct {
    anchor: Point,
    focus: Point,
    selectable: bool,
    moved: bool = false,
    anchor_visual: usize = 0,
    next_scroll_ms: i64 = 0,
    scrolling: bool = false,

    /// Map the physical pointer into transcript coordinates. Clamp drags into
    /// the header/footer to the nearest selectable edge of the body.
    pub fn visualRange(self: Gesture, hits: []const ?Row) ?Range {
        if (!self.selectable or self.anchor_visual == 0) return null;
        var focus: ?Point = null;
        for (hits, 1..) |maybe_hit, row| {
            const hit = maybe_hit orelse continue;
            focus = .{ .row = hit.visual, .col = if (self.focus.row < row) 1 else if (self.focus.row > row) hit.width + 1 else self.focus.col };
            if (row >= self.focus.row) break;
        }
        return Range.init(.{ .row = self.anchor_visual, .col = self.anchor.col }, focus orelse return null);
    }

    pub fn move(self: *Gesture, focus: Point) void {
        self.moved = self.moved or !std.meta.eql(self.anchor, focus);
        self.focus = focus;
    }

    pub fn sameRows(previous: []const ?Row, current: []const ?Row) bool {
        if (previous.len != current.len) return false;
        for (previous, current) |old, new| {
            if (old == null or new == null) {
                if (old != null or new != null) return false;
                continue;
            }
            const a = old.?;
            const b = new.?;
            if (a.id != b.id or a.wrap_from_end != b.wrap_from_end or a.prefix != b.prefix or
                a.width != b.width or a.selectable != b.selectable or a.fingerprint != b.fingerprint) return false;
        }
        return true;
    }
};

pub const Range = struct {
    first: Point,
    last: Point,

    pub fn init(anchor: Point, focus: Point) ?Range {
        if (std.meta.eql(anchor, focus)) return null;
        if (anchor.row < focus.row or (anchor.row == focus.row and anchor.col < focus.col)) {
            return .{ .first = anchor, .last = focus };
        }
        return .{ .first = focus, .last = anchor };
    }

    pub fn columns(self: Range, row: usize, hit: Row) ?Columns {
        if (!hit.selectable or row < self.first.row or row > self.last.row) return null;
        const start = if (row == self.first.row) @max(self.first.col - 1, hit.prefix) else hit.prefix;
        const end = if (row == self.last.row) @min(self.last.col, hit.width) else hit.width;
        return if (start < end) .{ .start = start, .end = end } else null;
    }
};

pub fn appendCells(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8, cols: Columns) !void {
    var cells: Cells = .{ .text = text };
    while (cells.next()) |chunk| {
        if (!chunk.escape and chunk.intersects(cols)) try out.appendSlice(allocator, chunk.bytes);
    }
}

pub fn highlightAlloc(allocator: std.mem.Allocator, text: []const u8, selected: Columns) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var cells: Cells = .{ .text = text };
    var active = false;
    while (cells.next()) |chunk| {
        if (chunk.escape) {
            try out.appendSlice(allocator, chunk.bytes);
            // SGR resets within styled content can turn reverse video off.
            if (active and std.mem.startsWith(u8, chunk.bytes, "\x1b[") and std.mem.endsWith(u8, chunk.bytes, "m")) {
                try out.appendSlice(allocator, "\x1b[7m");
            }
            continue;
        }
        const selected_cell = chunk.intersects(selected);
        if (active != selected_cell) {
            try out.appendSlice(allocator, if (selected_cell) "\x1b[7m" else "\x1b[27m");
            active = selected_cell;
        }
        try out.appendSlice(allocator, chunk.bytes);
    }
    if (active) try out.appendSlice(allocator, "\x1b[27m");
    return out.toOwnedSlice(allocator);
}

const Cells = struct {
    text: []const u8,
    offset: usize = 0,
    col: usize = 0,
    glyph_start: usize = 0,

    const Chunk = struct {
        bytes: []const u8,
        start: usize,
        end: usize,
        escape: bool = false,

        fn intersects(self: Chunk, columns: Columns) bool {
            return self.start < columns.end and self.end > columns.start;
        }
    };

    fn next(self: *Cells) ?Chunk {
        if (self.offset == self.text.len) return null;
        const start = self.offset;
        if (self.text[start] == '\x1b') {
            self.offset = terminal.skipEscapeSequence(self.text, start);
            return .{ .bytes = self.text[start..self.offset], .start = self.col, .end = self.col, .escape = true };
        }
        const len = std.unicode.utf8ByteSequenceLength(self.text[start]) catch 1;
        self.offset = @min(self.text.len, start + len);
        const bytes = self.text[start..self.offset];
        const cp = std.unicode.utf8Decode(bytes) catch 0xfffd;
        const width: usize = if (cp == '\t') 4 else terminal.codepointWidth(cp);
        if (width > 0) self.glyph_start = self.col;
        self.col += width;
        return .{ .bytes = bytes, .start = self.glyph_start, .end = self.col };
    }
};

test "reverse drag includes wide and combining characters without ANSI or tool gutter" {
    const allocator = std.testing.allocator;
    const painted = [_][]const u8{ "│ abc\x1b[31m中\x1b[0m", "fold toggle", "│ e\xcc\x81xy  " };
    const hits = [_]?Row{
        .{ .id = 1, .prefix = 2, .width = 7, .selectable = true },
        .{ .id = 2 },
        .{ .id = 3, .prefix = 2, .width = 5, .selectable = true },
    };
    const range = Range.init(.{ .row = 3, .col = 3 }, .{ .row = 1, .col = 7 }).?;
    var copied: std.ArrayList(u8) = .empty;
    defer copied.deinit(allocator);
    for (hits, painted, 1..) |hit, text, row| {
        const cols = range.columns(row, hit.?) orelse continue;
        try appendCells(&copied, allocator, text, cols);
    }
    try std.testing.expectEqualStrings("中e\xcc\x81", copied.items);
    const styled = try highlightAlloc(allocator, painted[0], range.columns(1, hits[0].?).?);
    defer allocator.free(styled);
    try std.testing.expect(std.mem.indexOf(u8, styled, "\x1b[7m中") != null);
}

test "frame changes cancel gestures even when the text width stays the same" {
    const previous = [_]?Row{.{ .id = 1, .width = 5, .selectable = true, .fingerprint = 1 }};
    var current = previous;
    try std.testing.expect(Gesture.sameRows(&previous, &current));
    current[0].?.fingerprint = 2;
    try std.testing.expect(!Gesture.sameRows(&previous, &current));
    current = previous;
    current[0].?.wrap_from_end = 1;
    try std.testing.expect(!Gesture.sameRows(&previous, &current));
}

test "copy preserves content spaces while excluding panel fill" {
    const allocator = std.testing.allocator;
    const painted = [_][]const u8{"│ a b    "};
    const hits = [_]?Row{.{ .id = 1, .prefix = 2, .width = 5, .selectable = true }};
    const range = Range.init(.{ .row = 1, .col = 3 }, .{ .row = 1, .col = 9 }).?;
    var copied: std.ArrayList(u8) = .empty;
    defer copied.deinit(allocator);
    try appendCells(&copied, allocator, painted[0], range.columns(1, hits[0].?).?);
    try std.testing.expectEqualStrings("a b", copied.items);
}

test "crossing and returning to the press keeps the original anchor" {
    const anchor: Point = .{ .row = 2, .col = 5 };
    const hits = [_]?Row{ null, .{ .id = 1, .visual = 2 }, .{ .id = 2, .visual = 3 } };
    var gesture: Gesture = .{ .anchor = anchor, .anchor_visual = 2, .focus = anchor, .selectable = true };
    gesture.move(.{ .row = 2, .col = 2 });
    try std.testing.expectEqual(anchor, gesture.visualRange(&hits).?.last);
    gesture.move(.{ .row = 3, .col = 2 });
    try std.testing.expectEqual(anchor, gesture.visualRange(&hits).?.first);
    gesture.move(anchor);
    try std.testing.expect(gesture.visualRange(&hits) == null and gesture.moved);
}
