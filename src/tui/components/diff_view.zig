//! Bounded, display-only layout for edit diffs.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

/// Eight change rows plus one hunk header fit in the default preview budget.
pub const compact_rows = 9;
pub const min_split_width = 70;
pub const max_rows = 512;
pub const Kind = enum { text, hunk, columns, change };

pub const Row = struct {
    left: []const u8,
    right: ?[]const u8 = null,
    kind: Kind = .text,
    emphasize: bool = false,

    pub fn height(self: Row, width: usize) usize {
        return if (self.kind == .change and width < min_split_width and self.left.len > 0 and self.right != null) 2 else 1;
    }
};

/// Parse bounded unified diffs, preserving context and hunk order. Adjacent
/// delete/add runs become paired rows; Zpi numbered edits are paired likewise.
pub fn parse(a: std.mem.Allocator, text: []const u8, limit: usize) !struct { rows: []Row, truncated: bool } {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(a);
    var truncated = false;
    if (std.mem.startsWith(u8, lines.peek() orelse "", "--- ")) {
        var headers = lines;
        _ = headers.next();
        const second = headers.next() orelse "";
        if (std.mem.startsWith(u8, second, "+++ ") and std.mem.startsWith(u8, headers.peek() orelse "", "@@ ")) lines = headers;
    }
    while (trimmed.len > 0) {
        const line = std.mem.trimEnd(u8, lines.next() orelse break, "\r");
        if (rows.items.len == limit or std.mem.eql(u8, line, "... (diff truncated)")) {
            truncated = true;
            break;
        }
        if (std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ ")) {
            try rows.append(a, .{ .left = line, .kind = .hunk });
        } else if (std.mem.startsWith(u8, line, "index ") or std.mem.startsWith(u8, line, "new file mode ") or std.mem.startsWith(u8, line, "deleted file mode ")) {
            try rows.append(a, .{ .left = line, .kind = .text });
        } else if (line.len > 0 and line[0] == '-') {
            var removed = lines;
            const old_count = 1 + advanceRun(&lines, '-');
            var added = lines;
            const new_count = advanceRun(&lines, '+');
            const group_rows = @max(old_count, new_count);
            const take = @min(group_rows, limit - rows.items.len);
            for (0..take) |index| {
                try rows.append(a, .{
                    .left = if (index == 0) line else if (index < old_count) std.mem.trimEnd(u8, removed.next().?, "\r") else "",
                    .right = if (index < new_count) std.mem.trimEnd(u8, added.next().?, "\r") else null,
                    .kind = .change,
                    .emphasize = old_count == 1 and new_count == 1,
                });
            }
            if (take < group_rows) {
                truncated = true;
                break;
            }
        } else if (line.len > 0 and line[0] == '+') {
            try rows.append(a, .{ .left = "", .right = line, .kind = .change });
        } else {
            const kind: Kind = if (std.mem.startsWith(u8, line, "@@") or std.mem.eql(u8, line, " ...")) .hunk else .text;
            try rows.append(a, .{ .left = line, .kind = kind });
        }
    }
    return .{ .rows = try rows.toOwnedSlice(a), .truncated = truncated };
}

fn advanceRun(lines: *std.mem.SplitIterator(u8, .scalar), marker: u8) usize {
    var count: usize = 0;
    while (lines.peek()) |line| {
        if (line.len == 0 or line[0] != marker) break;
        if (marker == '-' and std.mem.startsWith(u8, line, "--- ")) break;
        if (marker == '+' and std.mem.startsWith(u8, line, "+++ ")) break;
        _ = lines.next();
        count += 1;
    }
    return count;
}

fn contentOffset(line: []const u8) usize {
    if (line.len == 0) return 0;
    var i: usize = 1;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    const digits = i;
    while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
    return if (i > digits and i < line.len and line[i] == ' ') i + 1 else 1;
}

const Span = struct { start: usize, end: usize };

fn changedSpans(old: []const u8, new: []const u8) struct { old: Span, new: Span } {
    const old_start = contentOffset(old);
    const new_start = contentOffset(new);
    const left = old[old_start..];
    const right = new[new_start..];
    var prefix: usize = 0;
    while (prefix < @min(left.len, right.len) and left[prefix] == right[prefix]) : (prefix += 1) {}
    while (prefix > 0 and prefix < left.len and (left[prefix] & 0xc0) == 0x80) : (prefix -= 1) {}
    var suffix: usize = 0;
    while (suffix < @min(left.len, right.len) - prefix and left[left.len - 1 - suffix] == right[right.len - 1 - suffix]) : (suffix += 1) {}
    while (suffix > 0 and (left[left.len - suffix] & 0xc0) == 0x80) : (suffix -= 1) {}
    return .{ .old = .{ .start = old_start + prefix, .end = old.len - suffix }, .new = .{ .start = new_start + prefix, .end = new.len - suffix } };
}

fn appendCell(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, text: []const u8, role: theme.ColorSpec, emph_role: ?theme.ColorSpec, span: ?Span, width: usize, pad: bool) !void {
    var styled: std.ArrayList(u8) = .empty;
    defer styled.deinit(a);
    try th.appendOpen(&styled, a, role);
    if (span) |change| {
        if (change.start < change.end and th.mode != .none) {
            try styled.appendSlice(a, text[0..change.start]);
            if (emph_role != null and (th.mode == .truecolor or th.mode == .ansi256)) {
                try th.appendClose(&styled, a);
                try th.appendOpen(&styled, a, emph_role.?);
                try styled.appendSlice(a, text[change.start..change.end]);
                try th.appendClose(&styled, a);
                try th.appendOpen(&styled, a, role);
            } else {
                try styled.appendSlice(a, "\x1b[7m");
                try styled.appendSlice(a, text[change.start..change.end]);
                try styled.appendSlice(a, "\x1b[27m");
            }
            try styled.appendSlice(a, text[change.end..]);
        } else try styled.appendSlice(a, text);
    } else try styled.appendSlice(a, text);
    try th.appendClose(&styled, a);
    const used = try terminal.appendTruncatedAnsi(out, a, styled.items, width, "…");
    if (pad) try out.appendNTimes(a, ' ', width -| used);
}

pub fn formatRow(a: std.mem.Allocator, th: theme.Theme, row: Row, width: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const spans = if (row.emphasize and row.right != null) changedSpans(row.left, row.right.?) else null;
    const gutter: usize = if (width >= 3) 2 else 0;
    const use_tint = row.kind == .change and (th.mode == .truecolor or th.mode == .ansi256);
    if (width >= min_split_width and (row.kind == .columns or row.kind == .change)) {
        const left_width = (width - 5) / 2;
        const right_width = width - 5 - left_width;
        const right = row.right orelse "";
        var red = if (use_tint and row.left.len > 0) theme.Theme.diff_del_tinted else theme.Theme.diff_del;
        var green = if (use_tint and right.len > 0) theme.Theme.diff_add_tinted else theme.Theme.diff_add;
        red.bold = row.kind == .columns;
        green.bold = row.kind == .columns;
        try th.paint(&out, a, theme.Theme.border, "│ ");
        try appendCell(&out, a, th, row.left, red, if (use_tint) theme.Theme.diff_del_emph else null, if (spans) |value| value.old else null, left_width, true);
        try th.paint(&out, a, theme.Theme.border, " │ ");
        try appendCell(&out, a, th, right, green, if (use_tint) theme.Theme.diff_add_emph else null, if (spans) |value| value.new else null, right_width, false);
    } else if (row.kind == .change) {
        if (row.left.len > 0) {
            if (width >= 3) try th.paint(&out, a, theme.Theme.border, "│ ");
            try appendCell(&out, a, th, row.left, if (use_tint) theme.Theme.diff_del_tinted else theme.Theme.diff_del, if (use_tint) theme.Theme.diff_del_emph else null, if (spans) |s| s.old else null, width - gutter, false);
        }
        if (row.right) |right| {
            if (row.left.len > 0) try out.append(a, '\n');
            if (width >= 3) try th.paint(&out, a, theme.Theme.border, "│ ");
            try appendCell(&out, a, th, right, if (use_tint) theme.Theme.diff_add_tinted else theme.Theme.diff_add, if (use_tint) theme.Theme.diff_add_emph else null, if (spans) |s| s.new else null, width - gutter, false);
        }
    } else {
        if (width >= 3) try th.paint(&out, a, theme.Theme.border, "│ ");
        try appendCell(&out, a, th, row.left, if (row.kind == .hunk) theme.Theme.diff_hunk else theme.Theme.muted, null, null, width - gutter, false);
    }
    return out.toOwnedSlice(a);
}

pub const columns = Row{ .left = "− Before", .right = "+ After", .kind = .columns };

pub fn safeLine(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var end = @min(text.len, 8192);
    while (end > 0 and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    const clean = try terminal.safeUtf8Alloc(a, text[0..end]);
    if (end == text.len) return clean;
    defer a.free(clean);
    return a.print("{s}…", .{clean});
}

pub fn formatPreview(a: std.mem.Allocator, th: theme.Theme, text: []const u8, width: usize, limit: usize, expanded: bool) ![]u8 {
    const parsed = try parse(a, text, max_rows);
    defer a.free(parsed.rows);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (parsed.rows.len == 0 and !parsed.truncated) return out.toOwnedSlice(a);
    try appendCell(&out, a, th, "Diff", theme.Theme.tool_output, null, null, width, false);
    try out.append(a, '\n');
    if (width >= min_split_width) {
        const header = try formatRow(a, th, columns, width);
        defer a.free(header);
        try out.appendSlice(a, header);
        try out.append(a, '\n');
    }
    var remaining = limit;
    for (parsed.rows) |row| {
        if (row.height(width) > remaining) {
            try appendCell(&out, a, th, if (expanded) "│ … diff preview limit reached" else "│ … Ctrl+O to expand future diffs", theme.Theme.tool_hint, null, null, width, false);
            try out.append(a, '\n');
            return out.toOwnedSlice(a);
        }
        remaining -= row.height(width);
        const left = try safeLine(a, row.left);
        defer a.free(left);
        const right = if (row.right) |r| try safeLine(a, r) else null;
        defer if (right) |r| a.free(r);
        var safe = row;
        safe.left = left;
        safe.right = right;
        const formatted = try formatRow(a, th, safe, width);
        defer a.free(formatted);
        try out.appendSlice(a, formatted);
        try out.append(a, '\n');
    }
    if (parsed.truncated) {
        try appendCell(&out, a, th, "│ … diff truncated", theme.Theme.tool_hint, null, null, width, false);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

test "paired diffs preserve hunk headers, colors, emphasis and narrow layout" {
    const a = std.testing.allocator;
    const parsed = try parse(a, "@@ -1 +1 @@\n-12 value = alpha;\n+12 value = BETA;\n 13 context", max_rows);
    defer a.free(parsed.rows);
    try std.testing.expectEqual(@as(usize, 3), parsed.rows.len);
    try std.testing.expectEqualStrings("@@ -1 +1 @@", parsed.rows[0].left);
    const pair = parsed.rows[1];
    const wide = try formatRow(a, theme.Theme.init(.ansi16), pair, 80);
    defer a.free(wide);
    try std.testing.expect(std.mem.indexOf(u8, wide, "\x1b[31m-12 value = \x1b[7malpha\x1b[27m") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide, "\x1b[32m+12 value = \x1b[7mBETA\x1b[27m") != null);
    try std.testing.expect(terminal.visibleWidth(wide) <= 80);
    const narrow = try formatRow(a, theme.Theme.init(.none), pair, 40);
    defer a.free(narrow);
    try std.testing.expectEqualStrings("│ -12 value = alpha;\n│ +12 value = BETA;", narrow);
}
