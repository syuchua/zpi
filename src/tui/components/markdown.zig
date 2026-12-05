//! Incremental Markdown rendering for the terminal, with bounded table
//! lookahead and lightweight syntax highlighting for fenced code.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const CodeLang = enum {
    plain,
    zig,
    rust,
    c_like,
    js_ts,
    python,
    shell,
    json,
    diff,
};

const max_block_width = 240;
const max_table_cols = 16;
const max_table_line_bytes = 4096;
const Align = enum { left, center, right };

const Fence = struct {
    marker: u8,
    count: usize,
    indent: usize,
    lang: CodeLang,

    const Run = struct { marker: u8, count: usize, indent: usize, info: []const u8 };

    fn scan(line: []const u8) ?Run {
        const body = std.mem.trimStart(u8, line, " ");
        const indent = line.len - body.len;
        if (indent > 3 or body.len < 3 or (body[0] != '`' and body[0] != '~')) return null;
        var count: usize = 1;
        while (count < body.len and body[count] == body[0]) : (count += 1) {}
        if (count < 3) return null;
        return .{ .marker = body[0], .count = count, .indent = indent, .info = std.mem.trim(u8, body[count..], " \t") };
    }
};

const Cells = struct {
    items: [max_table_cols][]const u8 = undefined,
    len: usize = 0,

    fn add(self: *Cells, cell: []const u8) bool {
        if (self.len == self.items.len) return false;
        self.items[self.len] = std.mem.trim(u8, cell, " \t");
        self.len += 1;
        return true;
    }

    fn parse(raw: []const u8) ?Cells {
        if (raw.len > max_table_line_bytes) return null;
        const line = std.mem.trim(u8, raw, " \t\r");
        var cells: Cells = .{};
        var start: usize = 0;
        var escaped = false;
        var saw_pipe = false;
        for (line, 0..) |byte, i| {
            if (byte == '\\') {
                escaped = !escaped;
                continue;
            }
            if (byte == '|' and !escaped) {
                saw_pipe = true;
                if (i != 0 and !cells.add(line[start..i])) return null;
                start = i + 1;
            }
            escaped = false;
        }
        if (start < line.len and !cells.add(line[start..])) return null;
        return if (saw_pipe and cells.len > 0) cells else null;
    }
};

const Table = struct {
    widths: [max_table_cols]usize = @splat(0),
    alignment_by_column: [max_table_cols]Align = @splat(.left),
    len: usize,
    // Keep an over-wide table literal through its last row, rather than dropping columns.
    fits: bool,

    fn init(a: std.mem.Allocator, header: Cells, separator: Cells, width: usize) !?Table {
        if (header.len != separator.len) return null;
        var table = Table{ .len = header.len, .fits = width >= 5 * header.len + 1 };
        var preferred: [max_table_cols]usize = @splat(2);
        for (separator.items[0..table.len], 0..) |cell, i| {
            table.alignment_by_column[i] = alignment(cell) orelse return null;
            if (table.fits) {
                const label = try styleCell(a, .init(.none), header.items[i]);
                defer a.free(label);
                preferred[i] = @max(2, terminal.visibleWidth(label));
            }
        }
        if (!table.fits) return table;
        // Reserve separators/padding and two columns per cell (one wide glyph).
        // Grow to the header's natural widths first, then share remaining space
        // across cells. Once printed, rows can stream without rewriting the header.
        var room = width - (5 * table.len + 1);
        @memset(table.widths[0..table.len], 2);
        while (room > 0) {
            var grew = false;
            for (table.widths[0..table.len], preferred[0..table.len]) |*w, want| {
                if (w.* >= want) continue;
                w.* += 1;
                room -= 1;
                grew = true;
                if (room == 0) break;
            }
            if (!grew) break;
        }
        for (table.widths[0..table.len], 0..) |*w, i| {
            w.* += room / table.len + @intFromBool(i < room % table.len);
        }
        return table;
    }

    fn alignment(cell: []const u8) ?Align {
        if (cell.len == 0 or std.mem.eql(u8, cell, ":")) return null;
        const left = cell[0] == ':';
        const right = cell[cell.len - 1] == ':';
        const dashes = cell[@intFromBool(left) .. cell.len - @intFromBool(right)];
        if (dashes.len == 0) return null;
        for (dashes) |c| if (c != '-') return null;
        return if (left and right) .center else if (right) .right else .left;
    }

    fn displayWidth(self: Table) usize {
        var width: usize = 3 * self.len + 1;
        for (self.widths[0..self.len]) |w| width += w;
        return width;
    }

    fn border(self: Table, out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, glyphs: [3][]const u8) !void {
        try th.appendOpen(out, a, theme.Theme.border);
        try out.appendSlice(a, glyphs[0]);
        for (self.widths[0..self.len], 0..) |w, i| {
            try repeatRule(out, a, w + 2);
            try out.appendSlice(a, if (i + 1 == self.len) glyphs[2] else glyphs[1]);
        }
        try th.appendClose(out, a);
    }

    fn row(self: Table, out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, cells: Cells, header: bool) !void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var lines: [max_table_cols]std.mem.SplitIterator(u8, .scalar) = undefined;
        for (0..self.len) |i| {
            const cell = if (i < cells.len) cells.items[i] else "";
            const styled = try styleCell(tmp, th, cell);
            lines[i] = std.mem.splitScalar(u8, try terminal.wrapAnsiAlloc(tmp, styled, self.widths[i]), '\n');
        }
        var more = true;
        while (more) {
            more = false;
            try th.paint(out, a, theme.Theme.border, "│");
            for (0..self.len) |i| {
                const part = lines[i].next() orelse "";
                more = more or lines[i].index != null;
                const pad = self.widths[i] -| terminal.visibleWidth(part);
                const left = switch (self.alignment_by_column[i]) {
                    .left => 0,
                    .center => pad / 2,
                    .right => pad,
                };
                try out.appendNTimes(a, ' ', left + 1);
                // Inline tokens own their own SGR; don't nest an SGR reset inside header styling.
                if (header and std.mem.indexOfScalar(u8, part, '\x1b') == null)
                    try th.paint(out, a, theme.Theme.md_table_header, part)
                else
                    try out.appendSlice(a, part);
                try out.appendNTimes(a, ' ', pad - left + 1);
                try th.paint(out, a, theme.Theme.border, "│");
            }
            if (more) try out.append(a, '\n');
        }
    }
};

/// Incremental Markdown block renderer. Only a possible table header is held
/// back (one bounded line); the next line either confirms it or releases it.
pub const MarkdownStyler = struct {
    fence: ?Fence = null,
    table: ?Table = null,
    header: [max_table_line_bytes]u8 = undefined,
    header_len: usize = 0,

    pub fn wantsLine(self: *const MarkdownStyler, line: []const u8) bool {
        if (self.fence != null or self.table != null or self.header_len != 0) return true;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        return Fence.scan(line) != null or headingLevel(trimmed) != null or orderedListPrefixLen(trimmed) != null or
            std.mem.startsWith(u8, trimmed, "> ") or std.mem.startsWith(u8, trimmed, "- ") or
            std.mem.startsWith(u8, trimmed, "* ") or isHorizontalRule(std.mem.trimEnd(u8, trimmed, " \t\r")) or
            std.mem.indexOfAny(u8, line, "|`*~[") != null;
    }

    /// The caller appends a newline after a non-null result. Null means the
    /// candidate header was deferred. `wrap_prose` is false for the retained
    /// transcript, which wraps ordinary lines when the viewport is painted.
    pub fn pushLine(self: *MarkdownStyler, a: std.mem.Allocator, th: theme.Theme, raw: []const u8, cols: usize, wrap_prose: bool) !?[]u8 {
        const width = @min(@max(1, cols), max_block_width);
        const line = try terminal.safeUtf8Alloc(a, std.mem.trimEnd(u8, raw, "\r"));
        defer a.free(line);
        if (th.mode == .none) return try wrapProse(a, line, cols, wrap_prose);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        if (self.fence) |fence| {
            if (Fence.scan(line)) |run| {
                if (run.marker == fence.marker and run.count >= fence.count and run.info.len == 0) {
                    self.fence = null;
                    return try codeBorder(a, th, width, null);
                }
            }
            var indent: usize = 0;
            while (indent < @min(fence.indent, line.len) and line[indent] == ' ') : (indent += 1) {}
            return try codeRow(a, th, fence.lang, line[indent..], width, cols, wrap_prose);
        }

        const trimmed = std.mem.trimStart(u8, line, " \t");
        const opening_fence = if (Fence.scan(line)) |run| blk: {
            if (run.marker == '`' and std.mem.indexOfScalar(u8, run.info, '`') != null) break :blk null;
            break :blk run;
        } else null;
        const other_block = opening_fence != null or headingLevel(trimmed) != null or orderedListPrefixLen(trimmed) != null or
            std.mem.startsWith(u8, trimmed, "> ") or std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ");
        const cells = if (other_block) null else Cells.parse(line);
        if (self.header_len != 0) {
            const header = self.header[0..self.header_len];
            self.header_len = 0;
            if (cells) |separator| {
                const header_cells = Cells.parse(header).?;
                if (try Table.init(a, header_cells, separator, width)) |table| {
                    self.table = table;
                    if (table.fits) {
                        try table.border(&out, a, th, .{ "┌", "┬", "┐" });
                        try out.append(a, '\n');
                        try table.row(&out, a, th, header_cells, true);
                        try out.append(a, '\n');
                        try table.border(&out, a, th, .{ "├", "┼", "┤" });
                    } else {
                        try appendProse(&out, a, th, header, cols, wrap_prose, true);
                        try out.append(a, '\n');
                        try appendProse(&out, a, th, line, cols, wrap_prose, true);
                    }
                    return try out.toOwnedSlice(a);
                }
            }
            try appendProse(&out, a, th, header, cols, wrap_prose, false);
            try out.append(a, '\n');
        }
        if (self.table) |table| {
            if (cells) |row| {
                if ((!table.fits or table.displayWidth() <= width) and row.len <= table.len) {
                    if (table.fits) try table.row(&out, a, th, row, false) else try appendProse(&out, a, th, line, cols, wrap_prose, true);
                    return try out.toOwnedSlice(a);
                }
                // A resize or malformed row must not make any cells disappear.
                try self.endTable(&out, a, th, cols);
                self.table = .{ .len = table.len, .fits = false };
                try appendProse(&out, a, th, line, cols, wrap_prose, true);
                return try out.toOwnedSlice(a);
            }
            try self.endTable(&out, a, th, cols);
        }
        if (opening_fence) |run| {
            self.fence = .{ .marker = run.marker, .count = run.count, .indent = run.indent, .lang = parseCodeLang(run.info) };
            const border = try codeBorder(a, th, width, run.info);
            defer a.free(border);
            try out.appendSlice(a, border);
            return try out.toOwnedSlice(a);
        }
        if (cells != null) {
            @memcpy(self.header[0..line.len], line);
            self.header_len = line.len;
            if (out.items.len == 0) return null;
            _ = out.pop(); // caller supplies the final newline
        } else try appendProse(&out, a, th, line, cols, wrap_prose, false);
        return try out.toOwnedSlice(a);
    }

    fn endTable(self: *MarkdownStyler, out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, cols: usize) !void {
        const table = self.table orelse return;
        self.table = null;
        if (!table.fits) return;
        if (table.displayWidth() > cols) {
            try appendRule(out, a, th, @max(1, cols));
        } else {
            try table.border(out, a, th, .{ "└", "┴", "┘" });
        }
        try out.append(a, '\n');
    }

    pub fn finish(self: *MarkdownStyler, a: std.mem.Allocator, th: theme.Theme, cols: usize, wrap_prose: bool) !?[]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try self.endTable(&out, a, th, cols);
        if (self.header_len != 0) {
            try appendProse(&out, a, th, self.header[0..self.header_len], cols, wrap_prose, false);
            self.header_len = 0;
        } else if (self.fence != null) {
            self.fence = null;
            return try codeBorder(a, th, @min(@max(1, cols), max_block_width), null);
        } else if (out.items.len > 0) {
            _ = out.pop();
        }
        return if (out.items.len == 0) null else try out.toOwnedSlice(a);
    }

    pub fn isPipeTableCandidate(line: []const u8) bool {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (Fence.scan(line) != null or headingLevel(trimmed) != null or orderedListPrefixLen(trimmed) != null or
            std.mem.startsWith(u8, trimmed, "> ") or std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* "))
        {
            return false;
        }
        return Cells.parse(line) != null;
    }

    pub fn isPipeTableSeparator(header_line: []const u8, sep_line: []const u8) bool {
        const h = Cells.parse(header_line) orelse return false;
        const s = Cells.parse(sep_line) orelse return false;
        if (h.len != s.len or h.len == 0) return false;
        for (s.items[0..s.len]) |cell| {
            if (Table.alignment(cell) == null) return false;
        }
        return true;
    }

    /// Re-render a captured raw Markdown pipe table block at an arbitrary column width.
    pub fn renderTableAlloc(a: std.mem.Allocator, th: theme.Theme, raw_source: []const u8, cols: usize) ![]u8 {
        var styler: MarkdownStyler = .{};
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var it = std.mem.splitScalar(u8, raw_source, '\n');
        while (it.next()) |line| {
            if (line.len == 0 and it.index == null) break;
            if (try styler.pushLine(a, th, line, cols, true)) |styled| {
                defer a.free(styled);
                if (out.items.len > 0) try out.append(a, '\n');
                try out.appendSlice(a, styled);
            }
        }
        if (try styler.finish(a, th, cols, true)) |tail| {
            defer a.free(tail);
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, tail);
        }
        return out.toOwnedSlice(a);
    }
};

fn wrapProse(a: std.mem.Allocator, text: []const u8, cols: usize, wrap: bool) ![]u8 {
    return if (wrap) terminal.wrapAnsiAlloc(a, text, cols) else a.dupe(u8, text);
}

fn appendProse(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, line: []const u8, cols: usize, wrap: bool, literal: bool) !void {
    const styled = if (literal) try a.dupe(u8, line) else try styleProse(a, th, line, @max(1, cols));
    defer a.free(styled);
    if (wrap and terminal.visibleWidth(styled) > @max(1, cols)) {
        const wrapped = try terminal.wrapAnsiAlloc(a, styled, cols);
        defer a.free(wrapped);
        try out.appendSlice(a, wrapped);
    } else try out.appendSlice(a, styled);
}

fn styleCell(a: std.mem.Allocator, th: theme.Theme, cell: []const u8) ![]u8 {
    // Tokenize runs of backslashes so only the escape actually protecting a
    // pipe is consumed. This also works inside inline code, as in GFM tables.
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(a);
    var slashes: usize = 0;
    for (cell) |byte| {
        if (byte == '\\') {
            slashes += 1;
            continue;
        }
        try plain.appendNTimes(a, '\\', slashes - @intFromBool(byte == '|' and slashes % 2 == 1));
        slashes = 0;
        if (byte == '\t') try plain.appendSlice(a, "    ") else try plain.append(a, byte);
    }
    try plain.appendNTimes(a, '\\', slashes);
    var styled: std.ArrayList(u8) = .empty;
    errdefer styled.deinit(a);
    try appendInlineStyled(&styled, a, th, plain.items);
    return styled.toOwnedSlice(a);
}

fn repeatRule(out: *std.ArrayList(u8), a: std.mem.Allocator, count: usize) !void {
    for (0..count) |_| try out.appendSlice(a, "─");
}

fn appendRule(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, count: usize) !void {
    try th.appendOpen(out, a, theme.Theme.border);
    try repeatRule(out, a, count);
    try th.appendClose(out, a);
}

fn codeBorder(a: std.mem.Allocator, th: theme.Theme, width: usize, info: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try th.appendOpen(&out, a, theme.Theme.border);
    try out.appendSlice(a, if (info != null) "╭" else "╰");
    if (width > 1) try repeatRule(&out, a, 1);
    try th.appendClose(&out, a);
    var used: usize = @min(width, 2);
    if (info) |label| {
        if (label.len > 0 and width >= 8) {
            var clipped: std.ArrayList(u8) = .empty;
            defer clipped.deinit(a);
            const label_width = try terminal.appendClippedText(&clipped, a, label, @min(32, width - 6));
            if (label_width > 0) {
                try out.append(a, ' ');
                try th.paint(&out, a, theme.Theme.md_fence, clipped.items);
                try out.append(a, ' ');
                used += label_width + 2;
            }
        }
    }
    if (width > used) {
        try th.appendOpen(&out, a, theme.Theme.border);
        try repeatRule(&out, a, width - used - 1);
        try out.appendSlice(a, if (info != null) "╮" else "╯");
        try th.appendClose(&out, a);
    }
    return out.toOwnedSlice(a);
}

fn codeRow(a: std.mem.Allocator, th: theme.Theme, lang: CodeLang, line: []const u8, width: usize, cols: usize, wrap_prose: bool) ![]u8 {
    const expanded = try std.mem.replaceOwned(u8, a, line, "\t", "    ");
    defer a.free(expanded);
    var styled: std.ArrayList(u8) = .empty;
    defer styled.deinit(a);
    try appendHighlightedCode(&styled, a, th, lang, expanded);
    if (width < 6) return wrapProse(a, styled.items, cols, wrap_prose);
    const inner = width - 4;
    // Hard wrapping keeps every space and highlights the original logical line
    // only once (e.g. a string or a diff line retains its color across wraps).
    const wrapped = try terminal.wrapAnsiColumnsAlloc(a, styled.items, inner);
    defer a.free(wrapped);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, wrapped, '\n');
    while (lines.next()) |part| {
        try th.paint(&out, a, theme.Theme.border, "│ ");
        try out.appendSlice(a, part);
        try out.appendNTimes(a, ' ', inner -| terminal.visibleWidth(part));
        try th.paint(&out, a, theme.Theme.border, " │");
        if (lines.index != null) try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

fn styleProse(allocator: std.mem.Allocator, th: theme.Theme, line: []const u8, width: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (isHorizontalRule(std.mem.trim(u8, line, " \t"))) {
        try appendRule(&out, allocator, th, @min(32, width));
        return try out.toOwnedSlice(allocator);
    }

    if (headingLevel(trimmed)) |level| {
        const heading = std.mem.trim(u8, trimmed[level..], " \t");
        const end = std.mem.trimEnd(u8, heading, "#").len;
        const content = if (end > 0 and end < heading.len and (heading[end - 1] == ' ' or heading[end - 1] == '\t'))
            std.mem.trimEnd(u8, heading[0..end], " \t")
        else
            heading;
        try th.paint(&out, allocator, theme.Theme.md_heading, content);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.startsWith(u8, trimmed, "> ")) {
        const indent_len = line.len - trimmed.len;
        try out.appendSlice(allocator, line[0..indent_len]);
        try th.paint(&out, allocator, theme.Theme.border, "│ ");
        try th.paint(&out, allocator, theme.Theme.md_quote, trimmed[2..]);
        return try out.toOwnedSlice(allocator);
    }

    if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
        const indent_len = line.len - trimmed.len;
        try out.appendSlice(allocator, line[0..indent_len]);
        const item = trimmed[2..];
        if (item.len >= 4 and item[0] == '[' and (item[1] == ' ' or item[1] == 'x' or item[1] == 'X') and item[2] == ']' and item[3] == ' ') {
            try th.paint(&out, allocator, theme.Theme.accent, if (item[1] == 'x' or item[1] == 'X') "☑ " else "☐ ");
            try appendInlineStyled(&out, allocator, th, item[4..]);
        } else {
            try th.paint(&out, allocator, theme.Theme.accent, "• ");
            try appendInlineStyled(&out, allocator, th, item);
        }
        return try out.toOwnedSlice(allocator);
    }

    if (orderedListPrefixLen(trimmed)) |plen| {
        const indent_len = line.len - trimmed.len;
        try out.appendSlice(allocator, line[0..indent_len]);
        try th.paint(&out, allocator, theme.Theme.accent, trimmed[0..plen]);
        try appendInlineStyled(&out, allocator, th, trimmed[plen..]);
        return try out.toOwnedSlice(allocator);
    }

    try appendInlineStyled(&out, allocator, th, line);
    return out.toOwnedSlice(allocator);
}

fn parseCodeLang(raw: []const u8) CodeLang {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .plain;
    var end: usize = 0;
    while (end < trimmed.len and !std.ascii.isWhitespace(trimmed[end])) : (end += 1) {}
    const lang = trimmed[0..end];
    if (std.ascii.eqlIgnoreCase(lang, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(lang, "rust") or std.ascii.eqlIgnoreCase(lang, "rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(lang, "c") or std.ascii.eqlIgnoreCase(lang, "cpp") or std.ascii.eqlIgnoreCase(lang, "c++") or std.ascii.eqlIgnoreCase(lang, "h") or std.ascii.eqlIgnoreCase(lang, "go") or std.ascii.eqlIgnoreCase(lang, "java")) return .c_like;
    if (std.ascii.eqlIgnoreCase(lang, "js") or std.ascii.eqlIgnoreCase(lang, "ts") or std.ascii.eqlIgnoreCase(lang, "jsx") or std.ascii.eqlIgnoreCase(lang, "tsx") or std.ascii.eqlIgnoreCase(lang, "javascript") or std.ascii.eqlIgnoreCase(lang, "typescript")) return .js_ts;
    if (std.ascii.eqlIgnoreCase(lang, "py") or std.ascii.eqlIgnoreCase(lang, "python")) return .python;
    if (std.ascii.eqlIgnoreCase(lang, "sh") or std.ascii.eqlIgnoreCase(lang, "bash") or std.ascii.eqlIgnoreCase(lang, "zsh") or std.ascii.eqlIgnoreCase(lang, "shell")) return .shell;
    if (std.ascii.eqlIgnoreCase(lang, "json") or std.ascii.eqlIgnoreCase(lang, "jsonc") or std.ascii.eqlIgnoreCase(lang, "context")) return .json;
    if (std.ascii.eqlIgnoreCase(lang, "diff") or std.ascii.eqlIgnoreCase(lang, "patch")) return .diff;
    return .plain;
}

fn appendHighlightedCode(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, lang: CodeLang, line: []const u8) !void {
    if (line.len == 0) return;
    if (lang == .plain) {
        try th.paint(out, a, theme.Theme.md_code, line);
        return;
    }
    if (lang == .diff) {
        if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++")) {
            try th.paint(out, a, theme.Theme.diff_add, line);
        } else if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---")) {
            try th.paint(out, a, theme.Theme.diff_del, line);
        } else if (std.mem.startsWith(u8, line, "@@")) {
            try th.paint(out, a, theme.Theme.diff_hunk, line);
        } else {
            try th.paint(out, a, theme.Theme.muted, line);
        }
        return;
    }
    if (lang == .json) {
        try appendHighlightedJson(out, a, th, line);
        return;
    }

    const hash_comment = (lang == .python or lang == .shell);
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        // Line comments
        if (!hash_comment and i + 1 < line.len and c == '/' and line[i + 1] == '/') {
            try th.paint(out, a, theme.Theme.syn_comment, line[i..]);
            return;
        }
        if (hash_comment and c == '#') {
            try th.paint(out, a, theme.Theme.syn_comment, line[i..]);
            return;
        }
        // Quoted strings
        if (c == '"' or c == '\'') {
            const end = scanQuoted(line, i, c);
            try th.paint(out, a, theme.Theme.syn_string, line[i..end]);
            i = end;
            continue;
        }
        // Zig builtins like @import
        if (lang == .zig and c == '@' and i + 1 < line.len and std.ascii.isAlphabetic(line[i + 1])) {
            var end = i + 1;
            while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_type, line[i..end]);
            i = end;
            continue;
        }
        // Numbers
        if (std.ascii.isDigit(c) and (i == 0 or !isIdentChar(line[i - 1]))) {
            var end = i + 1;
            while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_' or line[end] == '.')) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_number, line[i..end]);
            i = end;
            continue;
        }
        // Identifiers / keywords / types
        if (std.ascii.isAlphabetic(c) or c == '_') {
            var end = i + 1;
            while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
            const word = line[i..end];
            if (isKeyword(lang, word)) {
                try th.paint(out, a, theme.Theme.syn_keyword, word);
            } else if (isPrimitiveType(lang, word) or (word.len >= 2 and std.ascii.isUpper(word[0]) and hasLower(word[1..]))) {
                try th.paint(out, a, theme.Theme.syn_type, word);
            } else {
                try out.appendSlice(a, word);
            }
            i = end;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
}

fn appendHighlightedJson(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '"') {
            const end = scanQuoted(line, i, '"');
            var look = end;
            while (look < line.len and (line[look] == ' ' or line[look] == '\t')) : (look += 1) {}
            const is_key = look < line.len and line[look] == ':';
            try th.paint(out, a, if (is_key) theme.Theme.accent else theme.Theme.syn_string, line[i..end]);
            i = end;
            continue;
        }
        if ((std.ascii.isDigit(c) or (c == '-' and i + 1 < line.len and std.ascii.isDigit(line[i + 1]))) and (i == 0 or !isIdentChar(line[i - 1]))) {
            var end = i + 1;
            while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.' or line[end] == 'e' or line[end] == 'E' or line[end] == '+' or line[end] == '-')) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_number, line[i..end]);
            i = end;
            continue;
        }
        if (std.ascii.isAlphabetic(c)) {
            var end = i + 1;
            while (end < line.len and std.ascii.isAlphabetic(line[end])) : (end += 1) {}
            const word = line[i..end];
            if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null")) {
                try th.paint(out, a, theme.Theme.syn_keyword, word);
            } else {
                try out.appendSlice(a, word);
            }
            i = end;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
}

fn scanQuoted(line: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn hasLower(s: []const u8) bool {
    for (s) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

fn isKeyword(lang: CodeLang, word: []const u8) bool {
    const common = [_][]const u8{
        "const", "var",      "let",       "fn",       "func",   "function", "def",    "pub",      "return",
        "if",    "else",     "for",       "while",    "switch", "match",    "break",  "continue", "struct",
        "enum",  "union",    "class",     "type",     "import", "from",     "export", "try",      "catch",
        "defer", "errdefer", "async",     "await",    "true",   "false",    "null",   "nil",      "None",
        "True",  "False",    "undefined", "comptime", "orelse",
    };
    for (common) |kw| if (std.mem.eql(u8, word, kw)) return true;
    return switch (lang) {
        .rust => std.mem.eql(u8, word, "mut") or std.mem.eql(u8, word, "impl") or std.mem.eql(u8, word, "trait") or std.mem.eql(u8, word, "use") or std.mem.eql(u8, word, "mod"),
        .shell => std.mem.eql(u8, word, "then") or std.mem.eql(u8, word, "fi") or std.mem.eql(u8, word, "do") or std.mem.eql(u8, word, "done") or std.mem.eql(u8, word, "esac") or std.mem.eql(u8, word, "case") or std.mem.eql(u8, word, "in") or std.mem.eql(u8, word, "local"),
        .python => std.mem.eql(u8, word, "with") or std.mem.eql(u8, word, "as") or std.mem.eql(u8, word, "yield") or std.mem.eql(u8, word, "lambda") or std.mem.eql(u8, word, "pass") or std.mem.eql(u8, word, "raise"),
        else => false,
    };
}

fn isPrimitiveType(lang: CodeLang, word: []const u8) bool {
    if (lang != .zig and lang != .rust and lang != .c_like and lang != .js_ts) return false;
    const types = [_][]const u8{
        "void", "bool", "u8",       "u16",       "u32",     "u64", "usize", "i8",    "i16",    "i32",    "i64",    "isize",
        "f32",  "f64",  "anyerror", "anyopaque", "anytype", "int", "char",  "float", "double", "string", "number",
    };
    for (types) |t| if (std.mem.eql(u8, word, t)) return true;
    return false;
}

fn headingLevel(trimmed: []const u8) ?usize {
    var count: usize = 0;
    while (count < trimmed.len and count < 6 and trimmed[count] == '#') : (count += 1) {}
    if (count == 0 or count >= trimmed.len) return null;
    if (trimmed[count] == ' ') return count;
    return null;
}

fn orderedListPrefixLen(trimmed: []const u8) ?usize {
    var i: usize = 0;
    while (i < trimmed.len and i < 4 and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i == 0 or i + 1 >= trimmed.len) return null;
    if (trimmed[i] == '.' and trimmed[i + 1] == ' ') return i + 2;
    return null;
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == ch) {
            count += 1;
        } else if (c != ' ') {
            return false;
        }
    }
    return count >= 3;
}

fn appendInlineStyled(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                if (end > i + 1) {
                    try th.paint(out, a, theme.Theme.md_code, text[i + 1 .. end]);
                    i = end + 1;
                    continue;
                }
            }
        }
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                if (end > i + 2) {
                    try th.paint(out, a, theme.Theme.muted, text[i + 2 .. end]);
                    i = end + 2;
                    continue;
                }
            }
        }
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                if (end > i + 2) {
                    try th.paint(out, a, theme.Theme.bold_only, text[i + 2 .. end]);
                    i = end + 2;
                    continue;
                }
            }
        }
        if (text[i] == '*' and i + 1 < text.len and text[i + 1] != ' ' and text[i + 1] != '*') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '*')) |end| {
                if (end > i + 1 and text[end - 1] != ' ') {
                    try th.paint(out, a, theme.Theme.md_italic, text[i + 1 .. end]);
                    i = end + 1;
                    continue;
                }
            }
        }
        if (text[i] == '[') {
            if (std.mem.indexOfPos(u8, text, i + 1, "](")) |mid| {
                if (mid > i + 1) {
                    if (std.mem.indexOfScalarPos(u8, text, mid + 2, ')')) |close| {
                        if (close > mid + 2) {
                            try th.paint(out, a, theme.Theme.md_link, text[i + 1 .. mid]);
                            try out.append(a, ' ');
                            try th.paint(out, a, theme.Theme.muted, text[mid + 1 .. close + 1]);
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
}

test "MarkdownStyler styles headings, framed syntax-highlighted code, diffs, links and lists" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);
    var styler = MarkdownStyler{};

    const h = (try styler.pushLine(a, th, "## Overview ##", 80, true)).?;
    defer a.free(h);
    try std.testing.expect(std.mem.indexOf(u8, h, "\x1b[1;36mOverview\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "##") == null);

    const inline_line = (try styler.pushLine(a, th, "- Use **Zig** *fast* `0.17.0` [docs](https://ziglang.org)", 80, true)).?;
    defer a.free(inline_line);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "• ") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "Zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "0.17.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "`0.17.0`") == null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "\x1b[34mdocs\x1b[0m") != null);

    const task = (try styler.pushLine(a, th, "- [x] Finished **work**", 80, true)).?;
    defer a.free(task);
    try std.testing.expect(std.mem.indexOf(u8, task, "☑ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, task, "Finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, task, "[x]") == null);

    const strike = (try styler.pushLine(a, th, "Deprecated ~~syntax~~", 80, true)).?;
    defer a.free(strike);
    try std.testing.expect(std.mem.indexOf(u8, strike, "syntax") != null);
    try std.testing.expect(std.mem.indexOf(u8, strike, "~~") == null);

    const ordered = (try styler.pushLine(a, th, "1. First step", 80, true)).?;
    defer a.free(ordered);
    try std.testing.expect(std.mem.indexOf(u8, ordered, "\x1b[36m1. \x1b[0m") != null);

    const f1 = (try styler.pushLine(a, th, "```zig", 80, true)).?;
    defer a.free(f1);
    try std.testing.expect(styler.fence != null);
    try std.testing.expectEqual(CodeLang.zig, styler.fence.?.lang);
    try std.testing.expect(std.mem.indexOf(u8, f1, "╭─") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1, "zig") != null);

    const code = (try styler.pushLine(a, th, "const x: u32 = 42; // hi", 80, true)).?;
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[35mconst\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[36mu32\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[33m42\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "// hi") != null);

    const f2 = (try styler.pushLine(a, th, "```", 80, true)).?;
    defer a.free(f2);
    try std.testing.expect(styler.fence == null);
    try std.testing.expect(std.mem.indexOf(u8, f2, "╰") != null);

    // Diff fence highlighting.
    const df1 = (try styler.pushLine(a, th, "```diff", 80, true)).?;
    defer a.free(df1);
    const dadd = (try styler.pushLine(a, th, "+added line", 80, true)).?;
    defer a.free(dadd);
    try std.testing.expect(std.mem.indexOf(u8, dadd, "\x1b[32m+added line\x1b[0m") != null);
    const df2 = (try styler.pushLine(a, th, "```", 80, true)).?;
    defer a.free(df2);

    // ColorMode.none preserves plain text verbatim.
    const plain_styler_out = (try styler.pushLine(a, theme.Theme.init(.none), "## Plain", 80, true)).?;
    defer a.free(plain_styler_out);
    try std.testing.expectEqualStrings("## Plain", plain_styler_out);

    const wrapped = (try styler.pushLine(a, th, "- First item with **bold words** inside", 16, true)).?;
    defer a.free(wrapped);
    var lines_it = std.mem.splitScalar(u8, wrapped, '\n');
    var count: usize = 0;
    while (lines_it.next()) |seg| {
        try std.testing.expect(terminal.visibleWidth(seg) <= 16);
        count += 1;
    }
    try std.testing.expect(count >= 2);
}

fn expectPlain(a: std.mem.Allocator, expected: []const u8, rendered: []const u8) !void {
    const plain = try terminal.stripAnsi(a, rendered);
    defer a.free(plain);
    try std.testing.expectEqualStrings(expected, plain);
}

test "tables confirm the header before rendering and align by terminal cells" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.truecolor);
    var md: MarkdownStyler = .{};
    try std.testing.expect(try md.pushLine(a, th, "Name | Num | Tag", 21, true) == null);
    const header = (try md.pushLine(a, th, ":--- | ---: | :---:", 21, true)).?;
    defer a.free(header);
    try expectPlain(a, "┌───────┬─────┬─────┐\n│ Name  │ Num │ Tag │\n├───────┼─────┼─────┤", header);
    const row = (try md.pushLine(a, th, "| 中文 | 7 | x |", 21, true)).?;
    defer a.free(row);
    try expectPlain(a, "│ 中文  │   7 │  x  │", row);
    const wrapped = (try md.pushLine(a, th, "| `a\\|b` | 42 | **中文** |", 21, true)).?;
    defer a.free(wrapped);
    try expectPlain(a, "│ a|b   │  42 │ 中  │\n│       │     │ 文  │", wrapped);
    const next = (try md.pushLine(a, th, "## Next", 21, true)).?;
    defer a.free(next);
    try expectPlain(a, "└───────┴─────┴─────┘\nNext", next);
    try std.testing.expect(try md.finish(a, th, 21, true) == null);
}

test "invalid or over-wide tables preserve their source and a final candidate is flushed" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);
    var md: MarkdownStyler = .{};
    try std.testing.expect(try md.pushLine(a, th, "a | b", 60, false) == null);
    try std.testing.expect(md.wantsLine("plain"));
    const invalid = (try md.pushLine(a, th, ": | ---", 60, false)).?;
    defer a.free(invalid);
    try std.testing.expectEqualStrings("a | b", invalid);
    const tail = (try md.finish(a, th, 60, false)).?;
    defer a.free(tail);
    try std.testing.expectEqualStrings(": | ---", tail);

    try std.testing.expect(try md.pushLine(a, th, "a | b", 10, false) == null);
    const narrow = (try md.pushLine(a, th, "--- | ---", 10, false)).?;
    defer a.free(narrow);
    try std.testing.expectEqualStrings("a | b\n--- | ---", narrow);
    const long = (try md.pushLine(a, th, "x | y | z", 10, false)).?;
    defer a.free(long);
    try std.testing.expectEqualStrings("x | y | z", long);
    try std.testing.expect(try md.finish(a, th, 10, false) == null);
}

test "code fences match marker and length, preserve spaces and color on wrapped rows" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);
    var md: MarkdownStyler = .{};
    const top = (try md.pushLine(a, th, "  ~~~~diff 中文备注", 12, true)).?;
    defer a.free(top);
    try std.testing.expect(std.unicode.utf8ValidateSlice(top));
    try std.testing.expectEqual(@as(usize, 12), terminal.visibleWidth(top));
    const short_fence = (try md.pushLine(a, th, "  ~~~", 12, true)).?;
    defer a.free(short_fence);
    try std.testing.expect(md.fence != null);
    const row = (try md.pushLine(a, th, "  +123456  中x", 12, true)).?;
    defer a.free(row);
    try expectPlain(a, "│ +123456  │\n│  中x     │", row);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, row, "\x1b[32m"));
    const still_code = (try md.pushLine(a, th, "~~~~~info", 12, true)).?;
    defer a.free(still_code);
    try std.testing.expect(md.fence != null);
    const bottom = (try md.pushLine(a, th, "~~~~~ ", 12, true)).?;
    defer a.free(bottom);
    try expectPlain(a, "╰──────────╯", bottom);
    try std.testing.expect(md.fence == null);
}
