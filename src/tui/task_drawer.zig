//! Footer drawer for the session's todo checklist.
const std = @import("std");
const mouse = @import("mouse.zig");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");

pub const Item = struct {
    text: []const u8,
    status: enum { pending, in_progress, completed, cancelled },
};

pub const Drawer = struct {
    preferred_rows: usize = 4,
    scroll: usize = 0,
    frame: ?Frame = null,
    drag_bottom: ?usize = null,

    pub const Frame = struct {
        top: usize, // One-based terminal row of the drag handle.
        rows: usize,
        max_rows: usize,
        item_count: usize,

        fn maxScroll(self: Frame) usize {
            return self.item_count -| (self.rows - 1);
        }
    };

    pub fn paintFrame(self: *Drawer, frame: ?Frame, item_count: usize) void {
        self.frame = frame;
        if (frame) |hit| {
            self.scroll = @min(self.scroll, hit.maxScroll());
        } else {
            self.drag_bottom = null;
            if (item_count == 0) self.scroll = 0;
        }
    }

    pub fn handleMouse(self: *Drawer, event: mouse.Event) bool {
        const frame = self.frame orelse return false;
        const inside = event.row >= frame.top and event.row < frame.top + frame.rows;
        switch (event.kind) {
            .left => {
                self.drag_bottom = if (event.row == frame.top) frame.top + frame.rows - 1 else null;
                return inside;
            },
            .left_motion, .left_release => {
                const bottom = self.drag_bottom orelse return false;
                self.preferred_rows = std.math.clamp(bottom + 1 -| event.row, 1, frame.max_rows);
                if (event.kind == .left_release) self.drag_bottom = null;
                return true;
            },
            .wheel_up, .wheel_down => {
                self.drag_bottom = null;
                if (!inside) return false;
                self.scroll = if (event.kind == .wheel_up) self.scroll -| 1 else @min(self.scroll + 1, frame.maxScroll());
                return true;
            },
            .ignored => return inside,
        }
    }
};

pub fn appendRows(out: *std.ArrayList([]const u8), a: std.mem.Allocator, th: theme.Theme, items: []const Item, row_count: usize, scroll: usize, width: usize) !void {
    if (row_count == 0) return;
    var done: usize = 0;
    for (items) |item| if (item.status == .completed) {
        done += 1;
    };
    const start = @min(scroll, items.len -| (row_count - 1));
    const end = @min(items.len, start + row_count - 1);
    const title = if (end - start < items.len and start != end)
        try std.fmt.allocPrint(a, " Tasks ({d}/{d})  {d}–{d} of {d} ", .{ done, items.len, start + 1, end, items.len })
    else
        try std.fmt.allocPrint(a, " Tasks ({d}/{d}) ", .{ done, items.len });
    defer a.free(title);
    {
        var header: std.ArrayList(u8) = .empty;
        errdefer header.deinit(a);
        try th.appendOpen(&header, a, if (done == items.len) theme.Theme.tool_ok else theme.Theme.accent);
        const used = try terminal.appendClippedText(&header, a, title, width);
        try th.appendClose(&header, a);
        try th.appendOpen(&header, a, theme.Theme.border);
        for (used..width) |_| try header.appendSlice(a, "─");
        try th.appendClose(&header, a);
        try out.append(a, try header.toOwnedSlice(a));
    }
    for (items[start..end]) |item| {
        const glyph, const color = switch (item.status) {
            .pending => .{ "[ ] ", theme.Theme.muted },
            .in_progress => .{ "[~] ", theme.Theme.accent },
            .completed => .{ "[x] ", theme.Theme.tool_ok },
            .cancelled => .{ "[-] ", theme.Theme.muted },
        };
        var line: std.ArrayList(u8) = .empty;
        errdefer line.deinit(a);
        // Keep each task on one row and treat tool content as plain text.
        try th.appendOpen(&line, a, color);
        const used = try terminal.appendClippedText(&line, a, glyph, width);
        try th.appendClose(&line, a);
        _ = try terminal.appendClippedText(&line, a, item.text, width - used);
        try out.append(a, try line.toOwnedSlice(a));
    }
    try out.appendNTimes(a, "", row_count - 1 - (end - start));
}

test "task drawer captures its edge drag and clamps height" {
    var drawer: Drawer = .{};
    try std.testing.expectEqual(@as(usize, 4), drawer.preferred_rows);
    drawer.paintFrame(.{ .top = 16, .rows = 4, .max_rows = 10, .item_count = 8 }, 8);
    try std.testing.expect(!drawer.handleMouse(.{ .row = 15, .col = 1, .kind = .left }));
    try std.testing.expect(drawer.handleMouse(.{ .row = 16, .col = 1, .kind = .left }));
    try std.testing.expect(drawer.handleMouse(.{ .row = 13, .col = 1, .kind = .left_motion }));
    try std.testing.expectEqual(@as(usize, 7), drawer.preferred_rows);
    drawer.paintFrame(.{ .top = 13, .rows = 7, .max_rows = 10, .item_count = 8 }, 8);
    try std.testing.expect(drawer.handleMouse(.{ .row = 1, .col = 1, .kind = .left_release }));
    try std.testing.expectEqual(@as(usize, 10), drawer.preferred_rows);
    try std.testing.expect(!drawer.handleMouse(.{ .row = 12, .col = 1, .kind = .left_motion }));
    try std.testing.expect(drawer.handleMouse(.{ .row = 13, .col = 1, .kind = .left }));
    try std.testing.expect(drawer.handleMouse(.{ .row = 24, .col = 1, .kind = .left_release }));
    try std.testing.expectEqual(@as(usize, 1), drawer.preferred_rows);
    drawer.paintFrame(null, 0);
    try std.testing.expect(!drawer.handleMouse(.{ .row = 13, .col = 1, .kind = .left }));
}

test "task drawer renders the scrolled checklist and sanitizes task text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList([]const u8) = .empty;
    const items: []const Item = &.{
        .{ .text = "Plan", .status = .completed },
        .{ .text = "修正\x1b[2J\nignored", .status = .in_progress },
        .{ .text = "Verify", .status = .pending },
    };
    var drawer: Drawer = .{};
    drawer.paintFrame(.{ .top = 10, .rows = 3, .max_rows = 6, .item_count = items.len }, items.len);
    try std.testing.expect(drawer.handleMouse(.{ .row = 11, .col = 1, .kind = .wheel_down }));
    try appendRows(&rows, a, .{ .mode = .none }, items, 3, drawer.scroll, 30);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    try std.testing.expect(std.mem.startsWith(u8, rows.items[0], " Tasks (1/3)  2–3 of 3 "));
    try std.testing.expectEqualStrings("[~] 修正?[2J", rows.items[1]);
    try std.testing.expectEqualStrings("[ ] Verify", rows.items[2]);
    try appendRows(&rows, a, .{ .mode = .none }, &.{}, 0, 0, 12);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
}
