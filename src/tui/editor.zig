//! Prompt editor state, UTF-8 cursor movement, paste folding, completion, and editor rendering.
const std = @import("std");
const terminal = @import("terminal.zig");
const renderer = @import("renderer.zig");
const theme = @import("theme.zig");
const components = struct {
    pub const autocomplete = @import("components/autocomplete.zig");
};

pub const max_prompt_bytes: usize = 64 * 1024;

pub const CompletionContext = struct {
    commands: []const []const u8,
    cwd: ?[]const u8,
};

pub const History = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *History) void {
        for (self.items.items) |entry| self.allocator.free(entry);
        self.items.deinit(self.allocator);
    }

    pub fn push(self: *History, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.items.items.len > 0 and std.mem.eql(u8, self.items.items[self.items.items.len - 1], text)) return;
        if (self.items.items.len >= 200) self.allocator.free(self.items.orderedRemove(0));
        try self.items.append(self.allocator, try self.allocator.dupe(u8, text));
    }
};

pub const PasteFold = struct {
    start: usize,
    end: usize,
    lines: usize,

    pub fn label(self: PasteFold, buffer: *[64]u8, width: usize) []const u8 {
        const summary = std.fmt.bufPrint(buffer, "[pasted {d} lines]", .{self.lines}) catch unreachable;
        return summary[0..@min(summary.len, width -| 2)];
    }
};

pub const PromptDisplay = struct {
    text: []const u8,
    cursor: usize,
    folds: []const PasteFold = &.{},
    width: usize = 0,

    pub fn deinit(self: PromptDisplay, allocator: std.mem.Allocator) void {
        if (self.folds.len != 0) allocator.free(self.text);
    }

    pub fn sourceOffset(self: PromptDisplay, offset: usize) usize {
        var source_end: usize = 0;
        var display_end: usize = 0;
        for (self.folds) |fold| {
            const start = display_end + fold.start - source_end;
            if (offset <= start) return source_end + offset - display_end;
            var buffer: [64]u8 = undefined;
            const len = fold.label(&buffer, self.width).len;
            display_end = start + len;
            if (offset < display_end) return if (offset - start < len / 2) fold.start else fold.end;
            source_end = fold.end;
        }
        return source_end + @min(offset, self.text.len) - display_end;
    }
};

pub const EditorState = struct {
    allocator: std.mem.Allocator,
    paste_folds: std.ArrayList(PasteFold) = .empty,
    paste_start: ?usize = null,
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    selection_anchor: ?usize = null,
    mouse_selecting: bool = false,
    history_idx: ?usize = null,
    draft: ?[]u8 = null,
    rendered_cursor_row: usize = 0,
    last_tab_prefix: ?[]u8 = null,
    completion_hint: ?[]u8 = null,

    pub fn deinit(self: *EditorState) void {
        self.buf.deinit(self.allocator);
        self.paste_folds.deinit(self.allocator);
        if (self.draft) |d| self.allocator.free(d);
        if (self.last_tab_prefix) |p| self.allocator.free(p);
        if (self.completion_hint) |h| self.allocator.free(h);
    }

    pub fn displayText(self: *const EditorState, width: usize) !PromptDisplay {
        const folds = self.paste_folds.items;
        if (folds.len == 0) return .{ .text = self.buf.items, .cursor = self.cursor };

        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(self.allocator);
        var cursor: ?usize = null;
        var source_end: usize = 0;
        for (folds) |fold| {
            if (cursor == null and self.cursor <= fold.start) cursor = text.items.len + self.cursor - source_end;
            try text.appendSlice(self.allocator, self.buf.items[source_end..fold.start]);
            var buffer: [64]u8 = undefined;
            try text.appendSlice(self.allocator, fold.label(&buffer, width));
            if (cursor == null and self.cursor <= fold.end) cursor = text.items.len;
            source_end = fold.end;
        }
        const display_cursor = cursor orelse text.items.len + self.cursor - source_end;
        try text.appendSlice(self.allocator, self.buf.items[source_end..]);
        return .{ .text = try text.toOwnedSlice(self.allocator), .cursor = display_cursor, .folds = folds, .width = width };
    }

    pub fn finishPaste(self: *EditorState) !void {
        const start = self.paste_start orelse return;
        self.paste_start = null;
        if (start >= self.cursor) return;
        const pasted = self.buf.items[start..self.cursor];
        const breaks = std.mem.countScalar(u8, pasted, '\n');
        if (breaks == 0) return;
        const lines = breaks + @intFromBool(pasted[pasted.len - 1] != '\n');
        var index: usize = 0;
        while (index < self.paste_folds.items.len and self.paste_folds.items[index].end <= start) : (index += 1) {}
        try self.paste_folds.insert(self.allocator, index, .{ .start = start, .end = self.cursor, .lines = lines });
    }

    pub fn revealPasteOnEdit(self: *EditorState) void {
        self.paste_folds.clearRetainingCapacity();
    }

    pub fn refreshAutocomplete(self: *const EditorState, popup: *components.autocomplete.Popup, io: std.Io, context: CompletionContext) !void {
        // A recalled /command is still a history entry. Keep Up/Down available
        // for history until the draft is edited or completion is invoked.
        if (self.paste_folds.items.len != 0 or self.history_idx != null) {
            popup.clear();
        } else {
            try popup.refresh(io, self.buf.items, self.cursor, context.commands, context.cwd);
        }
    }

    pub fn hasTrailingContinuation(self: *const EditorState) bool {
        const end = self.buf.items.len;
        if (self.cursor != end or end == 0 or self.buf.items[end - 1] != '\\') return false;
        const folds = self.paste_folds.items;
        return folds.len == 0 or folds[folds.len - 1].end != end;
    }

    pub fn detachHistory(self: *EditorState) void {
        self.history_idx = null;
        if (self.draft) |draft| self.allocator.free(draft);
        self.draft = null;
    }

    pub fn resetCompletionTrack(self: *EditorState) void {
        if (self.last_tab_prefix) |p| {
            self.allocator.free(p);
            self.last_tab_prefix = null;
        }
        if (self.completion_hint) |h| {
            self.allocator.free(h);
            self.completion_hint = null;
        }
    }

    pub const Selection = struct { start: usize, end: usize };

    pub fn selectedRange(self: *const EditorState) ?Selection {
        const anchor = self.selection_anchor orelse return null;
        const a = @min(anchor, self.buf.items.len);
        const b = @min(self.cursor, self.buf.items.len);
        if (a == b) return null;
        return .{ .start = @min(a, b), .end = @max(a, b) };
    }

    pub fn selectedText(self: *const EditorState) ?[]const u8 {
        const sel = self.selectedRange() orelse return null;
        return self.buf.items[sel.start..sel.end];
    }

    pub fn clearSelection(self: *EditorState) void {
        self.selection_anchor = null;
        self.mouse_selecting = false;
    }

    pub fn deleteSelection(self: *EditorState) bool {
        const sel = self.selectedRange() orelse {
            self.clearSelection();
            return false;
        };
        self.revealPasteOnEdit();
        self.detachHistory();
        self.resetCompletionTrack();
        self.buf.replaceRange(self.allocator, sel.start, sel.end - sel.start, &.{}) catch unreachable;
        self.cursor = sel.start;
        self.clearSelection();
        return true;
    }

    pub fn insertSlice(self: *EditorState, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        _ = self.deleteSelection();
        if (self.buf.items.len + bytes.len > max_prompt_bytes) return error.StreamTooLong;
        try self.buf.insertSlice(self.allocator, self.cursor, bytes);
        var index: usize = 0;
        while (index < self.paste_folds.items.len) {
            const fold = &self.paste_folds.items[index];
            if (self.cursor > fold.start and self.cursor < fold.end) {
                _ = self.paste_folds.orderedRemove(index);
                continue;
            }
            if (self.cursor <= fold.start) {
                fold.start += bytes.len;
                fold.end += bytes.len;
            }
            index += 1;
        }
        self.detachHistory();
        self.resetCompletionTrack();
        self.cursor += bytes.len;
    }

    pub fn moveLeft(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor == 0) return;
        self.cursor -= 1;
        while (self.cursor > 0 and (self.buf.items[self.cursor] & 0xc0) == 0x80) : (self.cursor -= 1) {}
    }

    pub fn moveRight(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor >= self.buf.items.len) return;
        const seq_len = std.unicode.utf8ByteSequenceLength(self.buf.items[self.cursor]) catch 1;
        self.cursor = @min(self.buf.items.len, self.cursor + seq_len);
    }

    pub fn moveHome(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |nl| nl + 1 else 0;
        self.cursor = line_start;
    }

    pub fn moveEnd(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |nl| nl else self.buf.items.len;
        self.cursor = line_end;
    }

    pub fn moveWordLeft(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        while (self.cursor > 0 and std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) : (self.cursor -= 1) {}
        while (self.cursor > 0 and !std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) {
            self.moveLeft();
            if (self.cursor > 0 and std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) break;
        }
    }

    pub fn moveWordRight(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        while (self.cursor < self.buf.items.len and std.ascii.isWhitespace(self.buf.items[self.cursor])) : (self.cursor += 1) {}
        while (self.cursor < self.buf.items.len and !std.ascii.isWhitespace(self.buf.items[self.cursor])) {
            self.moveRight();
        }
    }

    pub fn backspace(self: *EditorState) void {
        if (self.deleteSelection()) return;
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor == 0) return;
        self.detachHistory();
        const prev = self.cursor;
        self.moveLeft();
        const count = prev - self.cursor;
        self.buf.replaceRange(self.allocator, self.cursor, count, &.{}) catch unreachable;
    }

    pub fn deleteAtCursor(self: *EditorState) void {
        if (self.deleteSelection()) return;
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor >= self.buf.items.len) return;
        self.detachHistory();
        const seq_len = @min(self.buf.items.len - self.cursor, std.unicode.utf8ByteSequenceLength(self.buf.items[self.cursor]) catch 1);
        self.buf.replaceRange(self.allocator, self.cursor, seq_len, &.{}) catch unreachable;
    }

    pub fn killToLineStart(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |nl| nl + 1 else 0;
        if (self.cursor > line_start) {
            self.detachHistory();
            self.buf.replaceRange(self.allocator, line_start, self.cursor - line_start, &.{}) catch unreachable;
            self.cursor = line_start;
        }
    }

    pub fn killToLineEnd(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |nl| nl else self.buf.items.len;
        if (line_end > self.cursor) {
            self.detachHistory();
            self.buf.replaceRange(self.allocator, self.cursor, line_end - self.cursor, &.{}) catch unreachable;
        }
    }

    pub fn killWordBack(self: *EditorState) void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const orig = self.cursor;
        while (self.cursor > 0 and std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) : (self.cursor -= 1) {}
        while (self.cursor > 0 and !std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) : (self.cursor -= 1) {}
        while (self.cursor > 0 and (self.buf.items[self.cursor] & 0xc0) == 0x80) : (self.cursor -= 1) {}
        if (orig > self.cursor) {
            self.detachHistory();
            self.buf.replaceRange(self.allocator, self.cursor, orig - self.cursor, &.{}) catch unreachable;
        }
    }

    pub fn moveUpLineOrHistory(self: *EditorState, history: anytype) !void {
        self.clearSelection();
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |cur_nl| {
            const col = terminal.utf8Columns(self.buf.items[cur_nl + 1 .. self.cursor]);
            const prev_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..cur_nl], '\n')) |p| p + 1 else 0;
            self.cursor = terminal.advanceByColumns(self.buf.items[prev_start..cur_nl], col) + prev_start;
            return;
        }
        if (history.items.items.len == 0) return;
        const next_idx = if (self.history_idx) |idx| (if (idx > 0) idx - 1 else return) else blk: {
            if (self.draft) |d| self.allocator.free(d);
            self.draft = try self.allocator.dupe(u8, self.buf.items);
            break :blk history.items.items.len - 1;
        };
        try self.replaceBuffer(history.items.items[next_idx]);
        self.history_idx = next_idx;
    }

    pub fn moveDownLineOrHistory(self: *EditorState, history: anytype) !void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |next_nl| {
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |p| p + 1 else 0;
            const col = terminal.utf8Columns(self.buf.items[line_start..self.cursor]);
            const next_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, next_nl + 1, '\n')) |e| e else self.buf.items.len;
            self.cursor = terminal.advanceByColumns(self.buf.items[next_nl + 1 .. next_end], col) + next_nl + 1;
            return;
        }
        const idx = self.history_idx orelse return;
        if (idx + 1 < history.items.items.len) {
            try self.replaceBuffer(history.items.items[idx + 1]);
            self.history_idx = idx + 1;
        } else {
            const saved = self.draft orelse "";
            try self.replaceBuffer(saved);
            if (self.draft) |d| {
                self.allocator.free(d);
                self.draft = null;
            }
            self.history_idx = null;
        }
    }

    pub fn replaceBuffer(self: *EditorState, text: []const u8) !void {
        self.revealPasteOnEdit();
        self.paste_start = null;
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.allocator, text);
        self.cursor = self.buf.items.len;
    }

    pub fn render(self: *EditorState, io: std.Io, output: std.Io.File, cols: usize, color: bool) !void {
        return self.renderWithFooter(io, output, cols, color, null);
    }

    pub fn renderWithFooter(self: *EditorState, io: std.Io, output: std.Io.File, cols: usize, color: bool, footer_line: ?[]const u8) !void {
        const lines: []const []const u8 = if (footer_line) |fl| &.{fl} else &.{};
        return self.renderWithOverlay(io, output, cols, color, theme.Theme.init(if (color) .ansi16 else .none), &.{}, &.{}, lines, false, false);
    }

    pub fn appendRuleLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, cols: usize, editing_bang: bool) !usize {
        const rule_w = @max(@as(usize, 4), cols -| 1);
        try th.appendOpen(out, allocator, if (editing_bang) theme.Theme.tool_ok else theme.Theme.border);
        var i: usize = 0;
        while (i < rule_w) : (i += 1) try out.appendSlice(allocator, "─");
        try th.appendClose(out, allocator);
        return rule_w;
    }

    pub fn clearAll(self: *EditorState, io: std.Io, output: std.Io.File, th: theme.Theme) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        if (th.mode != .none) try out.appendSlice(self.allocator, renderer.sync_begin);
        if (self.rendered_cursor_row > 0) {
            try out.print(self.allocator, "\x1b[{d}A", .{self.rendered_cursor_row});
        }
        try out.appendSlice(self.allocator, "\r\x1b[J");
        if (th.mode != .none) try out.appendSlice(self.allocator, renderer.sync_end);
        self.rendered_cursor_row = 0;
        try output.writeStreamingAll(io, out.items);
    }

    pub fn renderWithOverlay(
        self: *EditorState,
        io: std.Io,
        output: std.Io.File,
        cols: usize,
        use_sgr: bool,
        th: theme.Theme,
        dialog_lines: []const []const u8,
        popup_lines: []const []const u8,
        footer_lines: []const []const u8,
        show_rules: bool,
        shell_mode: bool,
    ) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        if (use_sgr or th.mode != .none) try out.appendSlice(self.allocator, renderer.sync_begin);
        if (self.rendered_cursor_row > 0) {
            try out.print(self.allocator, "\x1b[{d}A", .{self.rendered_cursor_row});
        }
        try out.appendSlice(self.allocator, "\r\x1b[J");

        for (dialog_lines) |dline| {
            try out.appendSlice(self.allocator, dline);
            try out.appendSlice(self.allocator, "\r\n");
        }
        var rows_above = dialog_lines.len;

        if (show_rules) {
            _ = try appendRuleLine(&out, self.allocator, th, cols, shell_mode);
            try out.appendSlice(self.allocator, "\r\n");
            rows_above += 1;
        }

        if (shell_mode) {
            try th.paint(&out, self.allocator, theme.Theme.tool_ok, "! ");
        } else {
            try out.appendSlice(self.allocator, if (use_sgr) "\x1b[36m>\x1b[0m " else "> ");
        }

        // Compute visual coordinates (prompt width = 2 on line 0) across newlines and soft wraps.
        const display = try self.displayText(cols -| 1);
        defer display.deinit(self.allocator);
        const layout = terminal.computeLayout(display.text, display.cursor, cols, 2);
        try terminal.appendSafeTerminalBytes(&out, self.allocator, display.text);

        var total_end_row = layout.end_row;
        var total_end_col = layout.end_col;
        if (show_rules and footer_lines.len != 4) {
            try out.appendSlice(self.allocator, "\r\n");
            const rule_w = try appendRuleLine(&out, self.allocator, th, cols, shell_mode);
            total_end_row += 1;
            total_end_col = rule_w;
        }
        if (popup_lines.len > 0) {
            for (popup_lines) |pl| {
                try out.appendSlice(self.allocator, "\r\n");
                try out.appendSlice(self.allocator, pl);
                total_end_row += 1;
                total_end_col = terminal.visibleWidth(pl);
            }
        } else if (self.completion_hint) |hint| {
            if (hint.len > 0) {
                try out.appendSlice(self.allocator, "\r\n");
                var styled_hint: std.ArrayList(u8) = .empty;
                defer styled_hint.deinit(self.allocator);
                try th.paint(&styled_hint, self.allocator, theme.Theme.muted, hint);
                try out.appendSlice(self.allocator, styled_hint.items);
                total_end_row += 1;
                total_end_col = terminal.visibleWidth(hint);
            }
        }
        for (footer_lines) |fl| {
            if (fl.len > 0) {
                try out.appendSlice(self.allocator, "\r\n");
                try out.appendSlice(self.allocator, fl);
                total_end_row += 1;
                total_end_col = terminal.visibleWidth(fl);
            }
        }

        // Move from bottom rendered row back to cursor_row/cursor_col.
        if (total_end_row > layout.cursor_row) {
            try out.print(self.allocator, "\x1b[{d}A", .{total_end_row - layout.cursor_row});
        }
        if (total_end_col != layout.cursor_col or total_end_row != layout.cursor_row) {
            try out.append(self.allocator, '\r');
            if (layout.cursor_col > 0) {
                try out.print(self.allocator, "\x1b[{d}C", .{layout.cursor_col});
            }
        }
        if (use_sgr or th.mode != .none) try out.appendSlice(self.allocator, renderer.sync_end);
        self.rendered_cursor_row = rows_above + layout.cursor_row;
        try output.writeStreamingAll(io, out.items);
    }
};

pub fn handleTab(editor: *EditorState, io: std.Io, context: CompletionContext, cols: usize, color: bool, allow_list: bool) !bool {
    if (editor.paste_folds.items.len != 0) return false;
    // Identify token immediately before cursor (bounded by whitespace).
    var token_start = editor.cursor;
    while (token_start > 0 and !std.ascii.isWhitespace(editor.buf.items[token_start - 1])) : (token_start -= 1) {}
    const token = editor.buf.items[token_start..editor.cursor];
    if (token.len == 0) return false;

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| editor.allocator.free(m);
        matches.deinit(editor.allocator);
    }

    var is_command = false;
    if (token_start == 0 and token[0] == '/') {
        is_command = true;
        for (components.autocomplete.builtin_commands) |cmd| {
            if (std.mem.startsWith(u8, cmd.name, token)) try appendUnique(&matches, editor.allocator, cmd.name);
        }
        for (context.commands) |cmd| {
            if (std.mem.startsWith(u8, cmd, token)) try appendUnique(&matches, editor.allocator, cmd);
        }
    } else if (token[0] == '@') {
        const raw_prefix = token[1..];
        const base_dir = context.cwd orelse ".";
        const slash_pos = std.mem.lastIndexOfScalar(u8, raw_prefix, '/');
        const dir_part = if (slash_pos) |idx| raw_prefix[0 .. idx + 1] else "";
        const leaf_part = if (slash_pos) |idx| raw_prefix[idx + 1 ..] else raw_prefix;
        const scan_dir = if (dir_part.len == 0) try editor.allocator.dupe(u8, base_dir) else try std.fs.path.resolveAlloc(editor.allocator, &.{ base_dir, dir_part });
        defer editor.allocator.free(scan_dir);

        if (std.Io.Dir.cwd().openDir(io, scan_dir, .{ .iterate = true })) |dir_handle| {
            var dir = dir_handle;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (std.mem.eql(u8, entry.name, ".git")) continue;
                if (leaf_part.len == 0 and entry.name.len > 0 and entry.name[0] == '.') continue;
                if (!std.mem.startsWith(u8, entry.name, leaf_part)) continue;
                const candidate = if (entry.kind == .directory)
                    try std.fmt.allocPrint(editor.allocator, "@{s}{s}/", .{ dir_part, entry.name })
                else
                    try std.fmt.allocPrint(editor.allocator, "@{s}{s}", .{ dir_part, entry.name });
                errdefer editor.allocator.free(candidate);
                try appendUnique(&matches, editor.allocator, candidate);
                editor.allocator.free(candidate);
                if (matches.items.len >= 64) break;
            }
        } else |_| {}
    } else return false;

    if (matches.items.len == 0) return false;
    std.mem.sort([]u8, matches.items, {}, struct {
        pub fn less(_: void, l: []u8, r: []u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.less);

    if (matches.items.len == 1) {
        const chosen = matches.items[0];
        const suffix = chosen[token.len..];
        if (suffix.len > 0) try editor.insertSlice(suffix);
        if (is_command and editor.cursor == editor.buf.items.len) try editor.insertSlice(" ");
        return true;
    }

    const lcp_len = commonPrefixLen(matches.items);
    if (lcp_len > token.len) {
        try editor.insertSlice(matches.items[0][token.len..lcp_len]);
        return true;
    }

    // Multiple matches: insert any shared prefix and display a transient hint below the prompt.
    if (!allow_list or !color) return false;
    var list_out: std.ArrayList(u8) = .empty;
    defer list_out.deinit(editor.allocator);
    const max_cols = @max(12, cols -| 1);
    const shown = @min(matches.items.len, 12);
    for (matches.items[0..shown], 0..) |m, idx| {
        if (idx > 0) try list_out.appendSlice(editor.allocator, "  ");
        try list_out.appendSlice(editor.allocator, m);
    }
    if (matches.items.len > shown) {
        try list_out.print(editor.allocator, "  (+{d} more)", .{matches.items.len - shown});
    }
    var clipped: std.ArrayList(u8) = .empty;
    defer clipped.deinit(editor.allocator);
    _ = try terminal.appendTruncatedAnsi(&clipped, editor.allocator, list_out.items, max_cols, "...");
    if (editor.completion_hint) |old| editor.allocator.free(old);
    editor.completion_hint = try clipped.toOwnedSlice(editor.allocator);
    return true;
}

fn appendUnique(list: *std.ArrayList([]u8), a: std.mem.Allocator, text: []const u8) !void {
    for (list.items) |item| {
        if (std.mem.eql(u8, item, text)) return;
    }
    try list.append(a, try a.dupe(u8, text));
}

fn commonPrefixLen(items: []const []u8) usize {
    if (items.len == 0) return 0;
    var len = items[0].len;
    for (items[1..]) |item| {
        len = @min(len, item.len);
        var i: usize = 0;
        while (i < len and items[0][i] == item[i]) : (i += 1) {}
        len = i;
    }
    return len;
}

pub fn applyAutocomplete(
    editor: *EditorState,
    popup: *components.autocomplete.Popup,
    io: std.Io,
    context: CompletionContext,
    cand: components.autocomplete.Candidate,
) !void {
    editor.resetCompletionTrack();
    const start = @min(popup.token_start, editor.buf.items.len);
    const end = @min(popup.token_end, editor.buf.items.len);
    if (end < start) return;
    const label = try editor.allocator.dupe(u8, cand.label);
    defer editor.allocator.free(label);
    const is_cmd = popup.kind == .command;
    const is_dir = cand.is_dir;

    try editor.buf.replaceRange(editor.allocator, start, end - start, label);
    editor.revealPasteOnEdit();
    editor.detachHistory();
    editor.cursor = start + label.len;
    if (is_cmd and editor.cursor == editor.buf.items.len) {
        try editor.insertSlice(" ");
        popup.clear();
    } else if (!is_cmd and is_dir) {
        try popup.refresh(io, editor.buf.items, editor.cursor, context.commands, context.cwd);
    } else {
        popup.clear();
    }
}

pub fn completeWithTab(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, context: CompletionContext) !bool {
    if (editor.paste_folds.items.len != 0) return false;
    try popup.refresh(io, editor.buf.items, editor.cursor, context.commands, context.cwd);
    if (popup.items.items.len == 0) return false;
    popup.dismissed = false;
    if (popup.user_navigated or popup.items.items.len == 1) {
        try applyAutocomplete(editor, popup, io, context, popup.selectedItem().?);
    } else {
        const prefix_len = popup.commonPrefixLen();
        const token_len = popup.token_end - popup.token_start;
        if (prefix_len > token_len) {
            const start = popup.token_start;
            try editor.buf.replaceRange(editor.allocator, start, token_len, popup.items.items[0].label[0..prefix_len]);
            editor.detachHistory();
            editor.cursor = start + prefix_len;
            try popup.refresh(io, editor.buf.items, editor.cursor, context.commands, context.cwd);
        } else {
            popup.moveDown();
        }
    }
    return true;
}

pub fn completeWithEnter(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, context: CompletionContext) !bool {
    if (popup.selectedItem()) |candidate| {
        if (popup.kind == .command and editor.cursor == editor.buf.items.len) {
            const exact_match = std.mem.eql(u8, candidate.label, editor.buf.items);
            try applyAutocomplete(editor, popup, io, context, candidate);
            // First Enter accepts a suggested command into the prompt. A second
            // Enter runs it once the prompt exactly matches that command.
            return !exact_match;
        }
        if (popup.kind == .path and popup.user_navigated) {
            try applyAutocomplete(editor, popup, io, context, candidate);
            return true;
        }
    }
    return false;
}

test "Enter accepts a partial slash-command suggestion before running it" {
    const allocator = std.testing.allocator;
    var editor = EditorState{ .allocator = allocator };
    defer editor.deinit();
    try editor.insertSlice("/thi");

    var popup = components.autocomplete.Popup.init(allocator);
    defer popup.deinit();
    const context = CompletionContext{ .commands = &.{}, .cwd = "." };
    try editor.refreshAutocomplete(&popup, std.testing.io, context);
    try std.testing.expectEqualStrings("/thinking", popup.selectedItem().?.label);

    try std.testing.expect(try completeWithEnter(&editor, &popup, std.testing.io, context));
    try std.testing.expectEqualStrings("/thinking ", editor.buf.items);
    try std.testing.expect(!try completeWithEnter(&editor, &popup, std.testing.io, context));
}

pub fn moveCompletionOrHistory(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, context: CompletionContext, history: anytype, direction: enum { up, down }) !void {
    try editor.refreshAutocomplete(popup, io, context);
    switch (direction) {
        .up => if (popup.isOpen()) popup.moveUp() else try editor.moveUpLineOrHistory(history),
        .down => if (popup.isOpen()) popup.moveDown() else try editor.moveDownLineOrHistory(history),
    }
}
