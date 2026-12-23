//! Bounded transcript and stable scroll anchor for the fullscreen TUI.
const std = @import("std");
const terminal = @import("../terminal.zig");
const message = @import("message.zig");
const theme = @import("../theme.zig");
const search = @import("search.zig");
const text_selection = @import("../text_selection.zig");
const prompt_layout = @import("../prompt_layout.zig");
const pending_message = @import("../pending_message.zig");
const task_drawer = @import("../task_drawer.zig");

const diff_view = @import("diff_view.zig");

pub const ConversationView = struct {
    allocator: std.mem.Allocator,
    lines: std.ArrayList(Line) = .empty,
    hit_rows: std.ArrayList(?text_selection.Row) = .empty,
    prompt_frame: prompt_layout.Frame = .{},
    pending_frame: pending_message.Frame = .{},
    tasks: task_drawer.Drawer = .{},
    dialog_frame: ?DialogFrame = null,
    mouse_gesture: ?text_selection.Gesture = null,
    scrollbar: ?Scrollbar = null,
    scrollbar_grab: ?usize = null,
    scroll_rows: std.ArrayList(ScrollRow) = .empty,
    copy_notice_until_ms: ?i64 = null,
    clipboard_warned: bool = false,
    notice_text: [96]u8 = undefined,
    notice_len: usize = 0,
    transient_output_start: ?usize = null,
    transient_output_deadline_ms: ?i64 = null,
    popup_row: usize = 0,
    popup_rows: usize = 0,
    jump_latest_row: usize = 0,
    pinned_hit_row: ?usize = null,
    pinned_header_rows: usize = 0,
    frame_size: terminal.Size = std.mem.zeroes(terminal.Size),
    first: usize = 0,
    pinned_users: std.Deque(PinnedUser) = .empty,
    // Absolute row of every user message in the ring, oldest first.
    user_rows: std.Deque(usize) = .empty,
    // User message last navigated/displayed by prompt navigation; keeps
    // forward navigation walking message by message even on a short page.
    user_nav_row: ?usize = null,
    // Absolute row of the focused search match, when it is visible.
    search_hit_row: ?usize = null,
    pending: std.ArrayList(u8) = .empty,
    pending_clipped: bool = false,
    expanded_tools: std.StringHashMapUnmanaged(bool) = .empty,
    tools_expanded: bool = false,
    thinking_expanded: ?bool = null,
    // Absolute exclusive end of the page being read. Null follows the live tail.
    anchor: ?usize = null,
    // Wrapped rows to omit from the newer edge of the anchored line.
    anchor_skip: usize = 0,
    first_id: usize = 0,
    body_height: usize = 1,
    visual_end: usize = 0,
    frame_theme: theme.Theme = theme.Theme.init(.none),
    tool_layout_width: usize = 0,
    tool_layout_end: usize = 0,
    max_lines_cap: usize = default_max_lines,

    pub const compact_tool_rows = 2;
    pub const default_max_lines: usize = 32_768;
    const max_tool_lines = 512;
    const FoldRow = enum { always, output_title, body, hint, expanded_limit, diff_row, diff_columns, diff_hint, thinking_body, thinking_hint, markdown, table_block };

    pub const PinnedUser = struct {
        text: []u8,
        row: usize,
    };

    pub const ScrollRow = struct {
        id: usize,
        end: usize, // Exclusive visual row offset in the retained transcript.
    };

    pub const Scrollbar = struct {
        row: usize, // First terminal row of the track, one-based.
        col: usize,
        height: usize,
        thumb: usize, // Zero-based offset into the track.
        thumb_height: usize,
        total: usize,
        page_end: usize,

        pub fn init(row: usize, col: usize, height: usize, total: usize, page_end: usize) ?Scrollbar {
            if (height < 2 or total <= height) return null;
            const thumb_height = @min(height - 1, @max(1, height * height / total));
            return .{
                .row = row,
                .col = col,
                .height = height,
                .thumb = scale(@min(page_end -| height, total - height), total - height, height - thumb_height),
                .thumb_height = thumb_height,
                .total = total,
                .page_end = page_end,
            };
        }

        fn scale(value: usize, from: usize, to: usize) usize {
            return @intCast((@as(u64, value) * to + from / 2) / from);
        }

        pub fn contains(self: Scrollbar, row: usize, col: usize) bool {
            return col == self.col and row >= self.row and row - self.row < self.height;
        }
    };

    const RowMeasure = struct {
        width: usize,
        limit: ?usize,
        height: usize,
    };

    const Line = struct {
        text: []u8,
        tool_id: ?[]u8 = null,
        fold: FoldRow = .always,
        compact_rows: usize = 0,
        preview_budget: u8 = compact_tool_rows,
        foldable: bool = false,
        diff_right: ?[]u8 = null,
        diff_kind: diff_view.Kind = .text,
        diff_emphasize: bool = false,
        markdown_source: ?[]u8 = null,
        row_measure: ?RowMeasure = null,

        fn diffRow(self: Line) diff_view.Row {
            return .{ .left = self.text, .right = self.diff_right, .kind = self.diff_kind, .emphasize = self.diff_emphasize };
        }

        fn deinit(self: Line, allocator: std.mem.Allocator) void {
            allocator.free(self.text);
            if (self.tool_id) |id| allocator.free(id);
            if (self.diff_right) |right| allocator.free(right);
            if (self.markdown_source) |src| allocator.free(src);
        }
    };

    pub const max_lines = default_max_lines;
    const max_line_bytes = 8192;

    pub fn init(allocator: std.mem.Allocator) ConversationView {
        return .{ .allocator = allocator };
    }

    pub fn setMaxLines(self: *ConversationView, cap: usize) void {
        const clamped = @max(@as(usize, 1024), @min(cap, 262_144));
        if (self.lines.items.len == 0) {
            self.max_lines_cap = clamped;
        }
    }

    pub fn deinit(self: *ConversationView) void {
        self.clear();
        self.lines.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.hit_rows.deinit(self.allocator);
        self.scroll_rows.deinit(self.allocator);
        self.prompt_frame.deinit(self.allocator);
        self.expanded_tools.deinit(self.allocator);
        self.pinned_users.deinit(self.allocator);
        self.user_rows.deinit(self.allocator);
    }

    pub fn clearMouseGesture(self: *ConversationView) void {
        self.mouse_gesture = null;
        self.scrollbar_grab = null;
    }

    pub fn pressScrollbar(self: *ConversationView, row: usize, col: usize) bool {
        self.scrollbar_grab = null;
        const bar = self.scrollbar orelse return false;
        if (!bar.contains(row, col)) return false;
        self.mouse_gesture = null;
        self.clearCopiedNotice();
        const offset = row - bar.row;
        if (offset >= bar.thumb and offset < bar.thumb + bar.thumb_height) {
            self.scrollbar_grab = offset - bar.thumb;
        } else {
            self.scrollbar_grab = bar.thumb_height / 2;
            _ = self.dragScrollbar(row);
        }
        return true;
    }

    pub fn dragScrollbar(self: *ConversationView, row: usize) bool {
        const grab = self.scrollbar_grab orelse return false;
        const bar = self.scrollbar orelse return false;
        const travel = bar.height - bar.thumb_height;
        const offset = row -| bar.row;
        const thumb = if (offset >= bar.height - 1) travel else @min(travel, offset -| @min(grab, bar.thumb_height - 1));
        if (thumb == bar.thumb and (thumb != travel or self.isFollowing())) return true;
        if (thumb == travel) {
            self.followLatest();
            self.scrollbar_grab = grab;
            return true;
        }
        const target_end = bar.height + Scrollbar.scale(thumb, travel, bar.total - bar.height);
        self.seekVisualEnd(target_end);
        return true;
    }

    /// Lower bound on the cumulative wrapped row count. Returns len for pending text.
    pub fn scrollIndex(self: *const ConversationView, target_end: usize) usize {
        var low: usize = 0;
        var high = self.scroll_rows.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.scroll_rows.items[mid].end < target_end) low = mid + 1 else high = mid;
        }
        return low;
    }

    fn seekVisualEnd(self: *ConversationView, target_end: usize) void {
        const low = self.scrollIndex(target_end);
        if (low < self.scroll_rows.items.len) {
            const target = self.scroll_rows.items[low];
            self.anchor = target.id + 1;
            self.anchor_skip = target.end - target_end;
            self.user_nav_row = null;
        }
    }

    /// Called on the normal idle/animation tick, even if the mouse stops moving.
    pub fn scrollSelection(self: *ConversationView, now: i64) bool {
        const bar = self.scrollbar orelse return false;
        const drag = if (self.mouse_gesture) |*gesture| gesture else return false;
        if (!drag.moved or !drag.selectable or drag.scrolling or now < drag.next_scroll_ms) return false;
        const bottom = bar.row + bar.height - 1;
        const row = drag.focus.row;
        // Selecting a few columns on the first or last row is not a scroll.
        const horizontal = row == drag.anchor.row and row > 0 and row <= self.hit_rows.items.len and
            (if (self.hit_rows.items[row - 1]) |hit| hit.visual == drag.anchor_visual else false);
        if (horizontal or (row > bar.row and row < bottom)) {
            drag.next_scroll_ms = 0;
            return false;
        }
        if (drag.next_scroll_ms == 0) {
            drag.next_scroll_ms = now + 150;
            return false;
        }
        const down = row >= bottom;
        const distance = if (down) row - bottom else bar.row - row;
        const step = @min(4, 1 + distance);
        const target = if (down) @min(bar.total, bar.page_end + step) else @max(bar.height, bar.page_end -| step);
        if (target == bar.page_end or (!down and bar.page_end <= bar.height)) return false;
        if (target == bar.total or self.scroll_rows.items.len == 0 or target > self.scroll_rows.items[self.scroll_rows.items.len - 1].end) {
            if (self.isFollowing()) return false;
            self.anchor = null;
            self.anchor_skip = 0;
            self.user_nav_row = null;
        } else self.seekVisualEnd(target);
        drag.next_scroll_ms = now + 75;
        drag.scrolling = true;
        return true;
    }

    pub fn cachedRowHeight(self: *const ConversationView, id: usize, width: usize, limit: ?usize) ?usize {
        const measure = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap].row_measure orelse return null;
        return if (measure.width == width and measure.limit == limit) measure.height else null;
    }

    pub fn cacheRowHeight(self: *ConversationView, id: usize, width: usize, limit: ?usize, height: usize) void {
        self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap].row_measure = .{ .width = width, .limit = limit, .height = height };
    }

    pub fn showCopiedNotice(self: *ConversationView, now_ms: i64) void {
        self.showNotice("Copied", now_ms);
    }

    pub fn showNotice(self: *ConversationView, text: []const u8, now_ms: i64) void {
        self.notice_len = @min(text.len, self.notice_text.len);
        @memcpy(self.notice_text[0..self.notice_len], text[0..self.notice_len]);
        self.copy_notice_until_ms = now_ms + 1400;
    }

    pub fn noticeText(self: *const ConversationView) []const u8 {
        return self.notice_text[0..self.notice_len];
    }

    pub fn armTransientOutput(self: *ConversationView, start: usize, now_ms: i64, duration_ms: i64) void {
        self.transient_output_start = start;
        self.transient_output_deadline_ms = now_ms + duration_ms;
    }

    pub fn clearTransientOutput(self: *ConversationView, now_ms: i64) bool {
        const start = self.transient_output_start orelse return false;
        self.transient_output_start = null;
        self.transient_output_deadline_ms = null;
        self.truncateFrom(start);
        self.showNotice("Command output cleared", now_ms);
        return true;
    }

    pub fn expireTransientOutput(self: *ConversationView, now_ms: i64) bool {
        const deadline = self.transient_output_deadline_ms orelse return false;
        if (now_ms < deadline) return false;
        return self.clearTransientOutput(now_ms);
    }

    pub fn clearCopiedNotice(self: *ConversationView) void {
        self.copy_notice_until_ms = null;
        self.notice_len = 0;
    }

    pub fn expireCopiedNotice(self: *ConversationView, now_ms: i64) bool {
        const deadline = self.copy_notice_until_ms orelse return false;
        if (now_ms < deadline) return false;
        self.copy_notice_until_ms = null;
        self.notice_len = 0;
        self.transient_output_start = null;
        self.transient_output_deadline_ms = null;
        return true;
    }

    pub const DialogFrame = struct {
        // One-based terminal coordinates of the fully visible card.
        row: usize,
        col: usize,
        width: usize,
    };

    pub fn clear(self: *ConversationView) void {
        for (self.lines.items) |line| line.deinit(self.allocator);
        self.hit_rows.clearRetainingCapacity();
        self.prompt_frame.clear();
        self.dialog_frame = null;
        self.mouse_gesture = null;
        self.copy_notice_until_ms = null;
        self.notice_len = 0;
        self.frame_size = std.mem.zeroes(terminal.Size);
        self.popup_rows = 0;
        self.jump_latest_row = 0;
        self.pinned_hit_row = null;
        self.pinned_header_rows = 0;
        self.lines.clearRetainingCapacity();
        self.first = 0;
        self.first_id = 0;
        self.tool_layout_end = 0;
        self.anchor = null;
        self.anchor_skip = 0;
        self.scrollbar = null;
        self.scrollbar_grab = null;
        self.scroll_rows.clearRetainingCapacity();
        self.search_hit_row = null;
        self.user_nav_row = null;
        self.pending.clearRetainingCapacity();
        self.pending_clipped = false;
        self.clearToolOverrides();
        while (self.pinned_users.popFront()) |user| self.allocator.free(user.text);
        while (self.user_rows.popFront()) |_| {}
    }

    fn recordPinnedUser(self: *ConversationView, text: []const u8, row: usize) !void {
        const first_line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        var clipped: std.ArrayList(u8) = .empty;
        defer clipped.deinit(self.allocator);
        _ = try terminal.appendClippedText(&clipped, self.allocator, first_line, 256);
        const preview = try terminal.safeUtf8Alloc(self.allocator, clipped.items);
        errdefer self.allocator.free(preview);
        try self.pinned_users.pushBack(self.allocator, .{ .text = preview, .row = row });
    }

    pub fn appendToolText(self: *ConversationView, text: []const u8, id: []const u8) !void {
        var rest = text;
        if (self.pending.items.len > 0 and (rest.len == 0 or rest[0] != '\n')) try self.flush();
        while (std.mem.indexOfScalar(u8, rest, '\n')) |newline| {
            const line = std.mem.trimEnd(u8, rest[0..newline], "\r");
            try self.appendPending(line);
            try self.flushLine(if (line.len == 0) null else id);
            rest = rest[newline + 1 ..];
        }
        if (rest.len > 0) {
            try self.appendPending(rest);
            try self.flushLine(id);
        }
    }

    /// Replace the first `.always` header line matching `id` in-place (e.g. to
    /// transition the tool status dot from running amber to green ok / red err).
    pub fn updateToolHeader(self: *ConversationView, id: []const u8, new_text: []const u8) !bool {
        const clean = std.mem.trim(u8, new_text, "\r\n");
        if (clean.len == 0 or id.len == 0) return false;
        const len = self.lines.items.len;
        if (len == 0) return false;
        var match_slot: ?usize = null;
        var offset: usize = len;
        while (offset > 0) {
            offset -= 1;
            const slot = (self.first + offset) % self.max_lines_cap;
            const line = &self.lines.items[slot];
            if (line.fold == .always) {
                if (line.tool_id) |tid| {
                    if (std.mem.eql(u8, tid, id)) {
                        // Keep walking backwards so if a tool has both header and end
                        // `.always` lines, we update the opening header line!
                        match_slot = slot;
                    }
                }
            }
        }
        const slot = match_slot orelse return false;
        const owned = try self.allocator.dupe(u8, clean);
        self.allocator.free(self.lines.items[slot].text);
        self.lines.items[slot].text = owned;
        self.lines.items[slot].row_measure = null;
        return true;
    }

    /// Keep logical lines so a resize can reflow results without changing row IDs.
    pub fn appendToolBody(self: *ConversationView, text: []const u8, id: []const u8) !void {
        return self.appendToolBodyFolded(text, id, compact_tool_rows, true);
    }

    pub fn appendToolBodyFolded(self: *ConversationView, text: []const u8, id: []const u8, preview_rows: usize, show_output_title: bool) !void {
        if (self.pending.items.len > 0) try self.flush();
        if (show_output_title) try self.appendLine("Output", id, .output_title);
        if (text.len == 0) return;
        const budget: u8 = @intCast(@min(preview_rows, 255));
        var rows = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
        var count: usize = 0;
        var truncated = false;
        while (rows.next()) |row| : (count += 1) {
            if (count == max_tool_lines) {
                truncated = true;
                break;
            }
            const line = std.mem.trimEnd(u8, row, "\r");
            const prefix = utf8Prefix(line, max_line_bytes);
            const safe = try terminal.safeUtf8Alloc(self.allocator, line[0..prefix]);
            defer self.allocator.free(safe);
            truncated = truncated or prefix < line.len;
            try self.appendLine(safe, id, .body);
            const appended = &self.lines.items[(self.first + self.lines.items.len - 1) % self.max_lines_cap];
            appended.preview_budget = budget;
        }
        if (truncated) try self.appendLine("│ … output preview limit reached", id, .expanded_limit);
        try self.appendLine("", id, .hint);
    }

    /// A single line remains visible in both expansion states.
    pub fn appendThinking(self: *ConversationView, th: theme.Theme, raw_text: []const u8, truncated: bool) !void {
        if (self.pending.items.len > 0) try self.flush();
        const text = std.mem.trim(u8, raw_text, " \t\r\n");
        const compact = !truncated and message.isSingleLineThinking(text);
        const fold: FoldRow = if (compact) .always else .thinking_body;
        if (compact) {
            const label = try message.formatThinkingDeltaAlloc(self.allocator, th, "· reasoning");
            defer self.allocator.free(label);
            try self.appendLine(label, null, .always);
        }
        var rows = std.mem.splitScalar(u8, text, '\n');
        var clipped = truncated;
        for (0..128) |_| {
            const line = std.mem.trimEnd(u8, rows.next() orelse break, "\r");
            const prefix = utf8Prefix(line, max_line_bytes - 64);
            const styled = try message.formatThinkingDeltaAlloc(self.allocator, th, line[0..prefix]);
            defer self.allocator.free(styled);
            try self.appendLine(styled, null, fold);
            clipped = clipped or prefix < line.len;
        }
        if (clipped or rows.next() != null) try self.appendLine("· reasoning preview limit reached", null, fold);
        if (!compact) {
            var hint_buf: [96]u8 = undefined;
            const est_tok = @max(@as(usize, 1), text.len / 4);
            const hint = std.fmt.bufPrint(&hint_buf, "▸ Thought (~{d} tok · Ctrl+O to expand)", .{est_tok}) catch message.folded_thinking_hint;
            const styled_hint = try message.formatThinkingDeltaAlloc(self.allocator, th, hint);
            defer self.allocator.free(styled_hint);
            try self.appendLine(styled_hint, null, .thinking_hint);
        }
    }

    pub fn appendToolDiff(self: *ConversationView, text: []const u8, id: []const u8) !void {
        if (text.len == 0) return;
        const parsed = try diff_view.parse(self.allocator, text, diff_view.max_rows);
        defer self.allocator.free(parsed.rows);
        if (parsed.rows.len == 0 and !parsed.truncated) return;
        if (self.pending.items.len > 0) try self.flush();
        try self.appendLine("Diff", id, .output_title);
        try self.appendLine("", id, .diff_columns);
        for (parsed.rows) |row| {
            const left = try diff_view.safeLine(self.allocator, row.left);
            defer self.allocator.free(left);
            const right = if (row.right) |value| try diff_view.safeLine(self.allocator, value) else null;
            errdefer if (right) |value| self.allocator.free(value);
            try self.appendLine(left, id, .diff_row);
            const line = &self.lines.items[(self.first + self.lines.items.len - 1) % self.max_lines_cap];
            line.diff_right = right;
            line.diff_kind = row.kind;
            line.diff_emphasize = row.emphasize;
        }
        if (parsed.truncated) try self.appendLine("… diff truncated", id, .diff_row);
        try self.appendLine("", id, .diff_hint);
    }

    /// Retain source only when styling changed the line. Folded/plugin output
    /// may represent multiple inputs, so never infer its source from one line.
    pub fn appendMarkdownLine(self: *ConversationView, styled: []const u8, raw: []const u8) !void {
        if (self.pending.items.len > 0) try self.flush();
        if (styled.len > max_line_bytes - 3 or raw.len > max_line_bytes) {
            try self.appendText(styled);
            return self.flush();
        }
        const source = if (std.mem.eql(u8, raw, styled)) null else try terminal.safeUtf8Alloc(self.allocator, std.mem.trimEnd(u8, raw, "\r"));
        errdefer if (source) |owned| self.allocator.free(owned);
        try self.appendLine(styled, null, .markdown);
        self.lines.items[(self.first + self.lines.items.len - 1) % self.max_lines_cap].markdown_source = source;
    }

    pub fn markdownAt(self: *const ConversationView, id: usize) ?[]const u8 {
        if (id < self.first_id or id >= self.end()) return null;
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        return line.markdown_source orelse if (line.fold == .markdown) line.text else null;
    }

    /// Store a raw Markdown pipe table block as a single logical row so terminal
    /// resize dynamically re-renders its columns at the new viewport width.
    pub fn appendMarkdownTable(self: *ConversationView, raw_source: []const u8) !void {
        if (self.pending.items.len > 0) try self.flush();
        const owned = try terminal.safeUtf8Alloc(self.allocator, raw_source);
        errdefer self.allocator.free(owned);
        try self.appendLine("", null, .table_block);
        const line = &self.lines.items[(self.first + self.lines.items.len - 1) % self.max_lines_cap];
        line.markdown_source = owned;
    }

    /// Recompute previews on resize. New results are appended as whole blocks.
    pub fn layoutTools(self: *ConversationView, width: usize) !void {
        const start = if (width == self.tool_layout_width) @max(self.first_id, self.tool_layout_end) else self.first_id;
        var in_body = false;
        var remaining: usize = compact_tool_rows;
        var overflow = false;
        var diff_remaining: usize = diff_view.compact_rows;
        var diff_overflow = false;
        for (start..self.end()) |id| {
            const line = &self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
            switch (line.fold) {
                .always, .output_title, .thinking_body, .thinking_hint, .markdown, .table_block => {},
                .body => {
                    if (!in_body) {
                        remaining = line.preview_budget;
                        overflow = false;
                        in_body = true;
                    }
                    line.compact_rows = 0;
                    if (remaining == 0) {
                        overflow = true;
                        continue;
                    }
                    const wrapped = try terminal.wrapAnsiAlloc(self.allocator, line.text, toolBodyWidth(width));
                    defer self.allocator.free(wrapped);
                    const row_count = std.mem.countScalar(u8, wrapped, '\n') + 1;
                    line.compact_rows = @min(remaining, row_count);
                    remaining -= line.compact_rows;
                    overflow = overflow or row_count > line.compact_rows;
                },
                .expanded_limit => overflow = true,
                .hint => {
                    line.foldable = overflow;
                    remaining = compact_tool_rows;
                    overflow = false;
                    in_body = false;
                },
                .diff_columns => {
                    diff_remaining = diff_view.compact_rows;
                    diff_overflow = false;
                },
                .diff_row => {
                    const height = line.diffRow().height(width);
                    line.compact_rows = 0;
                    if (!diff_overflow and height <= diff_remaining) {
                        line.compact_rows = height;
                        diff_remaining -= height;
                    } else diff_overflow = true;
                },
                .diff_hint => line.foldable = diff_overflow,
            }
        }
        self.tool_layout_width = width;
        self.tool_layout_end = self.end();
    }

    pub fn toolBodyWidth(width: usize) usize {
        return @max(1, width -| 2);
    }

    pub fn toggleToolExpanded(self: *ConversationView, id: []const u8) !void {
        self.mouse_gesture = null;
        if (self.expanded_tools.fetchRemove(id)) |old| {
            self.allocator.free(old.key);
            return;
        }
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);
        try self.expanded_tools.put(self.allocator, owned, !self.tools_expanded);
    }

    pub fn setToolsExpanded(self: *ConversationView, enabled: bool) void {
        self.mouse_gesture = null;
        self.tools_expanded = enabled;
        self.thinking_expanded = enabled;
        self.clearToolOverrides();
    }

    fn clearToolOverrides(self: *ConversationView) void {
        var keys = self.expanded_tools.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.expanded_tools.clearRetainingCapacity();
    }

    fn appendLine(self: *ConversationView, text: []const u8, tool_id: ?[]const u8, fold: FoldRow) !void {
        const owned = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned);
        const id = if (tool_id) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (id) |value| self.allocator.free(value);
        const line: Line = .{ .text = owned, .tool_id = id, .fold = fold };
        if (self.lines.items.len == self.max_lines_cap) {
            self.clearMouseGesture();
            self.lines.items[self.first].deinit(self.allocator);
            self.lines.items[self.first] = line;
            self.first = (self.first + 1) % self.max_lines_cap;
            self.first_id += 1;
            while (self.pinned_users.front()) |user| {
                if (user.row >= self.first_id) break;
                self.allocator.free(self.pinned_users.popFront().?.text);
            }
            while (self.user_rows.front()) |row| {
                if (row >= self.first_id) break;
                _ = self.user_rows.popFront();
            }
            if (self.search_hit_row) |row| {
                if (row < self.first_id) self.search_hit_row = null;
            }
            if (self.user_nav_row) |row| {
                if (row < self.first_id) self.user_nav_row = null;
            }
        } else try self.lines.append(self.allocator, line);
    }

    fn appendPending(self: *ConversationView, text: []const u8) !void {
        if (self.pending_clipped) return;
        const remaining = (max_line_bytes - 3) - self.pending.items.len;
        const count = utf8Prefix(text, remaining);
        try self.pending.appendSlice(self.allocator, text[0..count]);
        if (count < text.len) {
            try self.pending.appendSlice(self.allocator, "…");
            self.pending_clipped = true;
        }
    }

    /// `panel` begins at the first row of the formatted user message.
    pub fn appendUserMessage(self: *ConversationView, text: []const u8, panel: []const u8, content_row: usize) !void {
        if (self.pending.items.len > 0) try self.flush();
        const row = self.end() + content_row;
        try self.appendText(panel);
        if (self.pending.items.len > 0) try self.flush();
        if (row >= self.first_id and row < self.end()) {
            try self.recordPinnedUser(text, row);
            try self.user_rows.pushBack(self.allocator, row);
        }
    }

    /// The caller supplies display text and any trusted renderer SGR sequences.
    pub fn appendText(self: *ConversationView, text: []const u8) !void {
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |newline| {
            try self.appendPending(std.mem.trimEnd(u8, rest[0..newline], "\r"));
            try self.flush();
            rest = rest[newline + 1 ..];
        }
        try self.appendPending(rest);
    }

    pub fn flush(self: *ConversationView) !void {
        try self.flushLine(null);
    }

    fn flushLine(self: *ConversationView, tool_id: ?[]const u8) !void {
        try self.appendLine(self.pending.items, tool_id, .always);
        self.pending.clearRetainingCapacity();
        self.pending_clipped = false;
    }

    pub fn isFollowing(self: *const ConversationView) bool {
        return self.anchor == null;
    }

    pub fn followLatest(self: *ConversationView) void {
        self.clearMouseGesture();
        self.anchor = null;
        self.anchor_skip = 0;
        self.user_nav_row = null;
    }

    /// Keep the last user message until it falls beyond the page's newer edge.
    pub fn pinnedUserForPage(self: *const ConversationView) ?PinnedUser {
        const page_end = self.pageEnd();
        var first: usize = 0;
        var limit = self.pinned_users.len;
        while (first < limit) {
            const mid = first + (limit - first) / 2;
            if (self.pinned_users.at(mid).row < page_end) {
                first = mid + 1;
            } else {
                limit = mid;
            }
        }
        return if (first > 0) self.pinned_users.at(first - 1) else null;
    }

    pub fn jumpToUserRow(self: *ConversationView, row: usize) void {
        self.mouse_gesture = null;
        if (row < self.first_id or row >= self.end()) return;
        // The exclusive end includes the message's first text row even in a short pane.
        // When the target already ends the page, step one row further back so
        // repeated jumps to the same message still move the viewport.
        self.anchor = if (row + 1 == self.pageEnd() and row > self.first_id) row else row + 1;
        self.anchor_skip = 0;
    }

    /// Absolute row of the newest user message strictly older than `before`.
    /// Returns null when every user message starts at or after `before`.
    pub fn userRowBefore(self: *const ConversationView, before: usize) ?usize {
        if (self.user_rows.len == 0) return null;
        var first: usize = 0;
        var limit = self.user_rows.len;
        while (first < limit) {
            const mid = first + (limit - first) / 2;
            if (self.user_rows.at(mid) < before) first = mid + 1 else limit = mid;
        }
        return if (first > 0) self.user_rows.at(first - 1) else null;
    }

    /// Absolute row of the oldest user message at or after `after`, if any.
    pub fn userRowAtOrAfter(self: *const ConversationView, after: usize) ?usize {
        if (self.user_rows.len == 0) return null;
        var first: usize = 0;
        var limit = self.user_rows.len;
        while (first < limit) {
            const mid = first + (limit - first) / 2;
            if (self.user_rows.at(mid) < after) first = mid + 1 else limit = mid;
        }
        return if (first < self.user_rows.len) self.user_rows.at(first) else null;
    }

    /// Jump to the previous user message; false when none is reachable.
    /// A null anchor means the page is following the live tail, so the newest
    /// message is the first stop.
    pub fn jumpToPreviousUserMessage(self: *ConversationView) bool {
        const page = self.pageEnd();
        const reference = if (self.anchor != null) @min(self.user_nav_row orelse page, page) else page;
        const target = self.userRowBefore(reference) orelse return false;
        self.user_nav_row = target;
        self.jumpToUserRow(target);
        return true;
    }

    /// Jump to the next user message; false only when already following the
    /// newest message. The newest reachable message resumes following.
    pub fn jumpToNextUserMessage(self: *ConversationView) bool {
        if (self.user_rows.len == 0) return false;
        const newest = self.user_rows.at(self.user_rows.len - 1);
        if (self.anchor == null) return false;
        const current = self.user_nav_row orelse {
            // Page moved by scrolling/clicking rather than prompt navigation:
            // resume the next message after the page end.
            const target = self.userRowAtOrAfter(self.pageEnd()) orelse {
                self.followLatest();
                return true;
            };
            self.user_nav_row = target;
            if (target == newest) {
                self.followLatest();
                return true;
            }
            self.jumpToUserRow(target);
            return true;
        };
        const target = self.userRowAtOrAfter(current + 1) orelse {
            self.followLatest();
            return true;
        };
        if (target == newest) {
            self.followLatest();
            return true;
        }
        self.user_nav_row = target;
        self.jumpToUserRow(target);
        return true;
    }

    /// Searchable rows are exactly the rows `renderFullscreenConversation` can
    /// draw for the page at the current width: folded tool bodies and their
    /// hidden hints are skipped, individually expanded bodies are included.
    pub fn isRowVisible(self: *const ConversationView, id: usize) bool {
        return self.lineAt(id) != null;
    }

    /// Collect absolute rows whose visible text contains `query`. Results are
    /// ascending and bounded by `search.SearchState.max_matches`.
    pub fn collectMatches(self: *const ConversationView, query: []const u8, out: *std.ArrayList(usize)) !void {
        out.clearRetainingCapacity();
        if (query.len == 0) return;
        var id = self.first_id;
        while (id < self.end() and out.items.len < search.SearchState.max_matches) : (id += 1) {
            const text = self.lineAt(id) orelse continue;
            if (self.diffAt(id)) |row| {
                const formatted = try diff_view.formatRow(self.allocator, theme.Theme.init(.none), row, self.tool_layout_width);
                defer self.allocator.free(formatted);
                var lines = std.mem.splitScalar(u8, formatted, '\n');
                while (lines.next()) |line| {
                    if (search.findBytes(line, query) != null) {
                        try out.append(self.allocator, id);
                        break;
                    }
                }
            } else if (self.tableSourceAt(id)) |src| {
                var lines = std.mem.splitScalar(u8, src, '\n');
                while (lines.next()) |line| {
                    if (search.findBytes(line, query) != null) {
                        try out.append(self.allocator, id);
                        break;
                    }
                }
            } else if (search.findBytes(text, query) != null) try out.append(self.allocator, id);
        }
    }

    /// Focus a search row: reveal it and mark it so the renderer can highlight
    /// the focused match. Returns false when the row is no longer retained.
    /// Matches already inside the tail viewport keep following so streaming
    /// output does not move the viewport away from them.
    pub fn jumpToSearchRow(self: *ConversationView, row: usize) bool {
        self.mouse_gesture = null;
        if (row < self.first_id or row >= self.end()) {
            if (self.search_hit_row == row) self.search_hit_row = null;
            return false;
        }
        self.search_hit_row = row;
        // Exclusive end is row + 1, so the matched row is the last page row.
        self.anchor = @min(row + 1, self.end());
        self.anchor_skip = 0;
        // Measure the tail viewport from the live end, not from the new anchor,
        // and keep following when the match is already visible there.
        var visible: usize = 0;
        var id = self.end();
        while (id > self.first_id and visible < self.body_height) {
            id -= 1;
            if (self.lineAt(id) != null) visible += 1;
        }
        if (id <= row) self.followLatest();
        return true;
    }

    pub fn end(self: *const ConversationView) usize {
        return self.first_id + self.lines.items.len;
    }

    pub fn truncateFrom(self: *ConversationView, target_raw: usize) void {
        self.transient_output_start = null;
        self.transient_output_deadline_ms = null;
        self.pending.clearRetainingCapacity();
        self.pending_clipped = false;
        const target = @max(self.first_id, @min(target_raw, self.end()));
        while (self.end() > target) {
            const slot = (self.first + self.lines.items.len - 1) % self.max_lines_cap;
            self.lines.items[slot].deinit(self.allocator);
            self.lines.items.len -= 1;
        }
        self.tool_layout_end = @min(self.tool_layout_end, target);
        self.followLatest();
        self.hit_rows.clearRetainingCapacity();
        self.scroll_rows.clearRetainingCapacity();
        self.search_hit_row = null;
        self.clearMouseGesture();
    }

    pub fn pageEnd(self: *const ConversationView) usize {
        return @min(@max(self.anchor orelse self.end(), self.first_id), self.end());
    }

    fn expanded(self: *const ConversationView, line: Line) bool {
        return self.expanded_tools.get(line.tool_id.?) orelse self.tools_expanded;
    }

    pub fn lineAt(self: *const ConversationView, id: usize) ?[]const u8 {
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        return switch (line.fold) {
            .always, .output_title, .markdown, .table_block => line.text,
            .body => if (line.compact_rows > 0 or self.expanded(line)) line.text else null,
            .expanded_limit => if (self.expanded(line)) line.text else null,
            .thinking_body => if (self.thinking_expanded orelse self.tools_expanded) line.text else null,
            .thinking_hint => if (self.thinking_expanded orelse self.tools_expanded) null else line.text,
            .diff_row => if (line.compact_rows > 0 or self.expanded(line)) line.text else null,
            .diff_columns => if (self.tool_layout_width >= diff_view.min_split_width) line.text else null,
            .diff_hint => if (!line.foldable) null else if (self.expanded(line)) "│ (click to collapse diff)" else "│ … more diff (click or Ctrl+O)",
            .hint => if (!line.foldable) null else if (self.expanded(line)) "│ (click to collapse)" else "│ (click to show more)",
        };
    }

    pub fn tableSourceAt(self: *const ConversationView, id: usize) ?[]const u8 {
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        if (line.fold != .table_block) return null;
        return line.markdown_source;
    }

    /// Null for non-body rows. Expanded bodies have no per-line display limit.
    pub fn toolBodyRowLimit(self: *const ConversationView, id: usize) ?usize {
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        if (line.fold != .body) return null;
        return if (self.expanded(line)) std.math.maxInt(usize) else line.compact_rows;
    }

    pub const ToolRowKind = enum { text, output_title, hint };

    pub fn toolRowKind(self: *const ConversationView, id: usize) ?ToolRowKind {
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        if (line.tool_id == null) return null;
        return switch (line.fold) {
            .output_title => .output_title,
            .hint, .diff_hint => .hint,
            else => .text,
        };
    }

    pub fn diffAt(self: *const ConversationView, id: usize) ?diff_view.Row {
        const line = self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap];
        if (line.fold == .diff_columns) return diff_view.columns;
        if (line.fold != .diff_row or line.compact_rows == 0 and !self.expanded(line)) return null;
        return line.diffRow();
    }

    pub fn toolAtRow(self: *const ConversationView, row: usize) ?[]const u8 {
        if (row == 0 or row > self.hit_rows.items.len) return null;
        const hit = self.hit_rows.items[row - 1] orelse return null;
        const id = hit.id orelse return null;
        if (id < self.first_id or id >= self.end()) return null;
        return self.lines.items[(self.first + id - self.first_id) % self.max_lines_cap].tool_id;
    }

    pub fn isAtTop(self: *const ConversationView) bool {
        if (self.scroll_rows.items.len > 0) {
            const last_end = self.scroll_rows.items[self.scroll_rows.items.len - 1].end;
            const total = @max(self.visual_end, last_end);
            const current_end = if (self.isFollowing()) total else self.visual_end;
            return current_end <= @max(@as(usize, 1), self.body_height);
        }
        var oldest = self.first_id;
        var visible: usize = 0;
        while (oldest < self.end() and visible < self.body_height) : (oldest += 1) {
            if (self.lineAt(oldest) != null) visible += 1;
        }
        return self.pageEnd() <= oldest;
    }

    pub fn scrollUp(self: *ConversationView, amount: usize) void {
        self.clearMouseGesture();
        if (self.scroll_rows.items.len > 0) {
            const last_end = self.scroll_rows.items[self.scroll_rows.items.len - 1].end;
            const total = @max(self.visual_end, last_end);
            const current_end = if (self.isFollowing()) total else self.visual_end;
            const min_end = @min(total, @max(@as(usize, 1), self.body_height));
            const target = @max(min_end, current_end -| amount);
            if (target < current_end) {
                self.seekVisualEnd(target);
                self.visual_end = target;
            }
            return;
        }
        var oldest = self.first_id;
        var visible: usize = 0;
        while (oldest < self.end() and visible < self.body_height) : (oldest += 1) {
            if (self.lineAt(oldest) != null) visible += 1;
        }
        var next = self.pageEnd();
        var remaining = amount;
        while (next > oldest and remaining > 0) {
            next -= 1;
            if (self.lineAt(next) != null) remaining -= 1;
        }
        if (next < self.pageEnd()) {
            self.anchor = next;
            self.anchor_skip = 0;
        }
    }

    pub fn scrollDown(self: *ConversationView, amount: usize) void {
        self.clearMouseGesture();
        if (self.anchor == null) return;
        if (self.scroll_rows.items.len > 0) {
            const last_end = self.scroll_rows.items[self.scroll_rows.items.len - 1].end;
            const total = @max(self.visual_end, last_end);
            const target = self.visual_end +| amount;
            if (target >= total) {
                self.anchor = null;
                self.anchor_skip = 0;
                self.visual_end = total;
            } else {
                self.seekVisualEnd(target);
                self.visual_end = target;
            }
            return;
        }
        var next = self.pageEnd();
        var remaining = amount;
        while (next < self.end() and remaining > 0) : (next += 1) {
            if (self.lineAt(next) != null) remaining -= 1;
        }
        self.anchor = if (next >= self.end()) null else next;
        self.anchor_skip = 0;
    }

    pub fn handleScrollKey(self: *ConversationView, final: u8, params: []const u8) bool {
        if (final == 'F' and params.len == 0 or final == '~' and
            (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")))
        {
            self.followLatest();
        } else if (final == '~' and std.mem.eql(u8, params, "5")) {
            self.scrollUp(@max(1, self.body_height -| 1));
        } else if (final == '~' and std.mem.eql(u8, params, "6")) {
            self.scrollDown(@max(1, self.body_height -| 1));
        } else return false;
        return true;
    }
};

fn utf8Prefix(text: []const u8, limit: usize) usize {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
    return end;
}

test "single-line reasoning stays visible while multiline reasoning follows Ctrl+O folding" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    const th = theme.Theme.init(.none);
    const repeated: [280]u8 = @splat('x');
    const long_line = repeated ++ " end";
    try view.appendThinking(th, "**确认输入** " ++ long_line ++ "\n", false);
    try std.testing.expectEqualStrings("· reasoning", view.lineAt(view.first_id).?);
    try std.testing.expectEqualStrings("确认输入 " ++ long_line, view.lineAt(view.first_id + 1).?);

    const start = view.end();
    const long_reasoning = "First step.\nSecond step.";
    try view.appendThinking(th, long_reasoning, false);
    try std.testing.expect(view.lineAt(start) == null);
    try std.testing.expect(view.lineAt(start + 1) == null);
    try std.testing.expect(std.mem.indexOf(u8, view.lineAt(start + 2).?, "▸ Thought") != null);
    view.setToolsExpanded(true);
    try std.testing.expectEqualStrings("First step.", view.lineAt(start).?);
    try std.testing.expectEqualStrings("Second step.", view.lineAt(start + 1).?);
    try std.testing.expect(view.lineAt(start + 2) == null);
    view.setToolsExpanded(false);
    try std.testing.expect(view.lineAt(start) == null);
}

test "zero-preview folded tool body hides all rows until expanded" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendToolText("● Read foo.zig", "call-z");
    const first_body = view.end();
    try view.appendToolBodyFolded("line1\nline2\nline3\n", "call-z", 0, false);
    try view.layoutTools(80);
    const hint = view.end() - 1;
    try std.testing.expect(view.lineAt(first_body) == null);
    try std.testing.expect(view.lineAt(first_body + 1) == null);
    try std.testing.expectEqualStrings("│ (click to show more)", view.lineAt(hint).?);
    try view.toggleToolExpanded("call-z");
    try std.testing.expectEqualStrings("line1", view.lineAt(first_body).?);
    try std.testing.expectEqualStrings("line3", view.lineAt(first_body + 2).?);
    try std.testing.expectEqualStrings("│ (click to collapse)", view.lineAt(hint).?);
}

test "tool text rows retain hit targets and result preview stays folded with an affordance" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendText("assistant text");
    try std.testing.expectEqualStrings("assistant text", view.pending.items);
    try view.appendToolText("Input · [tool: read]\n", "call-1");
    const start = view.end() + 1;
    try view.appendToolBody("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\n", "call-1");
    try view.layoutTools(80);
    const hint = view.end() - 1;
    try view.appendToolText("╰─ ✓\n", "call-1");
    try view.hit_rows.append(view.allocator, .{ .id = hint });
    try std.testing.expectEqualStrings("call-1", view.toolAtRow(1).?);
    try std.testing.expectEqualStrings("one", view.lineAt(start).?);
    try std.testing.expectEqualStrings("two", view.lineAt(start + 1).?);
    try std.testing.expect(view.lineAt(start + 2) == null);
    try std.testing.expectEqualStrings("│ (click to show more)", view.lineAt(hint).?);
    try view.toggleToolExpanded(view.toolAtRow(1).?);
    try std.testing.expectEqualStrings("nine", view.lineAt(start + 8).?);
    try std.testing.expectEqualStrings("│ (click to collapse)", view.lineAt(hint).?);
    try view.toggleToolExpanded("call-1");
    try std.testing.expect(view.lineAt(start + 8) == null);
    try view.layoutTools(20);
    try std.testing.expect(view.lineAt(hint) != null);
    view.setToolsExpanded(true);
    try std.testing.expect(view.lineAt(start + 8) != null);
    try view.toggleToolExpanded("call-1");
    try std.testing.expect(view.lineAt(start + 8) == null);
}

test "tool preview follows terminal width and keeps its first two display rows" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    const start = view.end() + 1;
    try view.appendToolBody("abcdefghijklmnopqrstu", "long");
    const hint = view.end() - 1;
    try view.layoutTools(30);
    try std.testing.expect(view.lineAt(hint) == null);
    try std.testing.expectEqual(@as(?usize, 1), view.toolBodyRowLimit(start));
    try view.layoutTools(10);
    try std.testing.expectEqual(@as(?usize, 2), view.toolBodyRowLimit(start));
    try std.testing.expectEqualStrings("│ (click to show more)", view.lineAt(hint).?);
    try view.toggleToolExpanded("long");
    try std.testing.expectEqual(@as(?usize, std.math.maxInt(usize)), view.toolBodyRowLimit(start));
    try view.layoutTools(30);
    try std.testing.expect(view.lineAt(hint) == null);
}

test "pinned user jump uses the transcript row and ignores an evicted target" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendUserMessage("latest user", "padding\n> latest user\npadding\n", 1);
    try view.appendText("older assistant\n");
    try view.appendUserMessage("next user", "padding\n> next user\npadding\n", 1);
    const latest = view.pinnedUserForPage().?;
    try std.testing.expectEqualStrings("next user", latest.text);
    view.scrollUp(1);
    try std.testing.expectEqualStrings("next user", view.pinnedUserForPage().?.text);
    while (view.pageEnd() > latest.row) view.scrollUp(1);
    try std.testing.expectEqualStrings("latest user", view.pinnedUserForPage().?.text);
    view.followLatest();
    const target = view.pinnedUserForPage().?.row;
    view.jumpToUserRow(target);
    try std.testing.expect(!view.isFollowing());
    try std.testing.expectEqualStrings("> next user", view.lineAt(view.pageEnd() - 1).?);
    try view.appendText("more output\n");
    try std.testing.expectEqual(target + 1, view.pageEnd());
    view.followLatest();
    try view.appendUserMessage("overflow", "padding\n> overflow\npadding\n", 1);
    for (0..ConversationView.max_lines) |_| try view.appendText("\n");
    try std.testing.expect(view.pinned_users.len == 0);
    view.jumpToUserRow(target);
    try std.testing.expect(view.isFollowing());
}

test "paused page survives streamed lines and End resumes following" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.recordPinnedUser("最新消息\nsecond line", 0);
    try std.testing.expectEqualStrings("最新消息", view.pinned_users.at(0).text);
    view.body_height = 2;

    try view.appendText("first\nsecond\nthird\nfourth\npartial");
    try std.testing.expect(view.handleScrollKey('~', "5"));
    const before = view.pageEnd();
    try std.testing.expectEqual(@as(usize, 3), before);
    try view.appendText(" tail\nsixth\n");
    try std.testing.expect(!view.isFollowing());
    try std.testing.expectEqual(before, view.pageEnd());
    try std.testing.expectEqualStrings("third", view.lineAt(before - 1).?);
    try std.testing.expect(view.handleScrollKey('F', ""));
    try std.testing.expect(view.isFollowing());
    try std.testing.expectEqualStrings("sixth", view.lineAt(view.end() - 1).?);
}

test "search covers visible rows only and keeps absolute row IDs stable" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendUserMessage("alpha request", "> alpha request\n", 0);
    try view.appendToolText("Input · [tool: read]", "call-1");
    // Two rows show as the compact preview; the rest are hidden while folded.
    try view.appendToolBody("preview one\npreview two\nalpha folded line\n", "call-1");
    try view.layoutTools(80);
    try view.appendToolText("╰─ ok", "call-1");
    try view.appendText("alpha final answer\n");

    var matches: std.ArrayList(usize) = .empty;
    defer matches.deinit(view.allocator);

    // Folded tool body rows are not visible, so their "alpha" is not found.
    try view.collectMatches("alpha", &matches);
    try std.testing.expectEqualSlices(usize, &.{ 0, view.end() - 1 }, matches.items);

    // Expanded bodies become searchable without changing other row IDs.
    view.setToolsExpanded(true);
    try view.collectMatches("alpha", &matches);
    try std.testing.expectEqualSlices(usize, &.{ 0, 5, view.end() - 1 }, matches.items);

    // ASCII case-insensitive; empty query finds nothing.
    try view.collectMatches("ALPHA", &matches);
    try std.testing.expectEqual(@as(usize, 3), matches.items.len);
    try view.collectMatches("", &matches);
    try std.testing.expectEqual(@as(usize, 0), matches.items.len);

    // A match never spans a logical line boundary.
    try view.collectMatches("answer\n", &matches);
    try std.testing.expectEqual(@as(usize, 0), matches.items.len);
    try view.collectMatches("answer >", &matches);
    try std.testing.expectEqual(@as(usize, 0), matches.items.len);

    // Row IDs survive appended output and resize-driven relayout.
    try view.collectMatches("alpha final", &matches);
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    const target = matches.items[0];
    try view.appendText("more streamed output\n");
    try view.layoutTools(24);
    try std.testing.expect(view.jumpToSearchRow(target));
    try std.testing.expectEqual(target + 1, view.pageEnd());
    try std.testing.expectEqual(@as(?usize, target), view.search_hit_row);
}

test "prompt navigation walks marked user messages in both directions" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendUserMessage("one", "> one\n", 0);
    try view.appendText("reply one\nreply two\n");
    try view.appendUserMessage("two", "> two\n", 0);
    try view.appendText("reply three\n");
    try view.appendUserMessage("three", "> three\n", 0);
    try view.appendText("reply four\nreply five\npartial");
    view.body_height = 2;

    // Newest message is first, then progressively older ones.
    try std.testing.expect(view.jumpToPreviousUserMessage());
    try std.testing.expectEqualStrings("> three", view.lineAt(view.pageEnd() - 1).?);
    try std.testing.expect(view.jumpToPreviousUserMessage());
    try std.testing.expectEqualStrings("> two", view.lineAt(view.pageEnd() - 1).?);
    try std.testing.expect(view.jumpToPreviousUserMessage());
    try std.testing.expectEqualStrings("> one", view.lineAt(view.pageEnd() - 1).?);
    // No older message: the page stays put.
    try std.testing.expect(!view.jumpToPreviousUserMessage());
    try std.testing.expectEqualStrings("> one", view.lineAt(view.pageEnd() - 1).?);

    // Forward navigation mirrors the backward walk, and reaching the newest
    // message resumes following so live output stays visible.
    try std.testing.expect(view.jumpToNextUserMessage());
    try std.testing.expectEqualStrings("> two", view.lineAt(view.pageEnd() - 1).?);
    try std.testing.expect(!view.isFollowing());
    try std.testing.expect(view.jumpToNextUserMessage());
    try std.testing.expect(view.isFollowing());
    try std.testing.expectEqualStrings("partial", view.pending.items);
    // Following the newest message leaves no forward target.
    try std.testing.expect(!view.jumpToNextUserMessage());

    // Evicted user rows are forgotten so navigation never targets a dead row.
    for (0..ConversationView.max_lines) |_| try view.appendText("\n");
    try std.testing.expect(view.user_rows.len == 0);
    try std.testing.expect(!view.jumpToPreviousUserMessage());
    try std.testing.expectEqual(@as(?usize, null), view.userRowBefore(view.end()));
}

test "truncateFrom removes transient command output and notices expire" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendText("kept\n");
    const snapshot = view.end();
    try view.appendText("temporary output\n");
    try view.layoutTools(80);
    view.armTransientOutput(snapshot, 100, 1000);
    view.showNotice("Command output clears in 4s", 100);
    try std.testing.expectEqualStrings("Command output clears in 4s", view.noticeText());
    try std.testing.expect(!view.expireTransientOutput(1099));
    try std.testing.expect(view.expireTransientOutput(1100));
    try std.testing.expectEqual(snapshot, view.end());
    try view.layoutTools(80);
    try std.testing.expectEqualStrings("kept", view.lineAt(snapshot - 1).?);
    try std.testing.expect(view.expireCopiedNotice(2600));
    try std.testing.expectEqualStrings("", view.noticeText());
}

test "jumpToSearchRow keeps following when the match is inside the tail" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    view.body_height = 3;
    try view.appendText("old marker\n");
    for (0..10) |_| try view.appendText("filler\n");
    try view.appendText("fresh marker\n");
    try std.testing.expect(view.isFollowing());
    try std.testing.expect(view.jumpToSearchRow(view.end() - 1));
    try std.testing.expect(view.isFollowing());
    try std.testing.expect(view.jumpToSearchRow(0));
    try std.testing.expect(!view.isFollowing());
    try std.testing.expectEqual(@as(usize, 1), view.pageEnd());
    // An evicted window no longer accepts a stale row.
    try std.testing.expect(!view.jumpToSearchRow(view.end() + 5));
}

test "updateToolHeader replaces opening header line without touching closing status line" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    try view.appendToolText("● Read foo.zig", "call_1");
    try view.appendToolBodyFolded("line1\nline2", "call_1", 0, false);
    try view.appendToolText("╰─ ✓ 2 lines", "call_1");
    try std.testing.expect(try view.updateToolHeader("call_1", "● Read foo.zig [OK]"));
    try std.testing.expectEqualStrings("● Read foo.zig [OK]", view.lineAt(0).?);
    try std.testing.expectEqualStrings("╰─ ✓ 2 lines", view.lineAt(view.end() - 1).?);
    try std.testing.expect(!try view.updateToolHeader("missing_call", "nope"));
}

test "edge drag waits, scrolls both ways and never scrolls a horizontal selection" {
    const a = std.testing.allocator;
    var view = ConversationView.init(a);
    defer view.deinit();
    for (0..12) |id| {
        try view.appendText("row\n");
        try view.scroll_rows.append(a, .{ .id = id, .end = id + 1 });
    }
    view.anchor = 8;
    try view.hit_rows.appendSlice(a, &.{ null, .{ .id = 3, .visual = 4 } });
    view.scrollbar = ConversationView.Scrollbar.init(2, 80, 5, 12, 8);
    view.mouse_gesture = .{
        .anchor = .{ .row = 2, .col = 1 },
        .anchor_visual = 4,
        .focus = .{ .row = 2, .col = 3 },
        .selectable = true,
        .moved = true,
    };
    try std.testing.expect(!view.scrollSelection(1000));
    try std.testing.expect(!view.scrollSelection(1500));
    view.mouse_gesture.?.move(.{ .row = 6, .col = 3 });
    try std.testing.expect(!view.scrollSelection(1600));
    try std.testing.expect(view.scrollSelection(1750));
    try std.testing.expectEqual(9, view.anchor.?);
    view.mouse_gesture.?.scrolling = false;
    view.scrollbar.?.page_end = 9;
    view.mouse_gesture.?.move(.{ .row = 1, .col = 3 });
    try std.testing.expect(!view.scrollSelection(1760));
    try std.testing.expect(view.scrollSelection(1850));
    try std.testing.expectEqual(7, view.anchor.?);
    try std.testing.expectEqual(4, view.mouse_gesture.?.anchor_visual);
}

test "visual-row scroll steps smoothly inside tall single logical rows" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    view.body_height = 5;
    try view.appendText("header\n");
    try view.appendText("tall-table-block\n");
    try view.appendText("footer\n");
    try view.scroll_rows.appendSlice(std.testing.allocator, &.{
        .{ .id = 0, .end = 1 },
        .{ .id = 1, .end = 21 },
        .{ .id = 2, .end = 22 },
    });
    view.visual_end = 22;

    view.scrollUp(3);
    try std.testing.expectEqual(@as(usize, 19), view.visual_end);
    try std.testing.expectEqual(@as(?usize, 2), view.anchor);
    try std.testing.expectEqual(@as(usize, 2), view.anchor_skip);
    try std.testing.expect(!view.isAtTop());

    view.scrollUp(3);
    try std.testing.expectEqual(@as(usize, 16), view.visual_end);
    try std.testing.expectEqual(@as(?usize, 2), view.anchor);
    try std.testing.expectEqual(@as(usize, 5), view.anchor_skip);

    view.scrollDown(3);
    try std.testing.expectEqual(@as(usize, 19), view.visual_end);
    view.scrollDown(10);
    try std.testing.expect(view.isFollowing());

    view.scrollUp(100);
    try std.testing.expect(view.isAtTop());
}
