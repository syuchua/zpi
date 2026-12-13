//! Fullscreen conversation layout, row painting, and pinned-header rendering.
const std = @import("std");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");
const renderer = @import("renderer.zig");
const text_selection = @import("text_selection.zig");
const markdown = @import("components/markdown.zig");
const diff_view = @import("components/diff_view.zig");
const search = @import("components/search.zig");
const conversation_view = @import("components/conversation_view.zig");

const ConversationView = conversation_view.ConversationView;

pub const DialogPlacement = enum {
    centered,
    bottom_sheet,
};

pub fn isBangMode(text: []const u8) bool {
    return text.len > 0 and text[0] == '!';
}

pub fn appendRuleLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, cols: usize, editing_bang: bool) !usize {
    const rule_w = @max(@as(usize, 4), cols -| 1);
    try th.appendOpen(out, allocator, if (editing_bang) theme.Theme.tool_ok else theme.Theme.border);
    var i: usize = 0;
    while (i < rule_w) : (i += 1) try out.appendSlice(allocator, "─");
    try th.appendClose(out, allocator);
    return rule_w;
}

pub fn fullscreenChromeLayout(
    rows: usize,
    width: usize,
    header_rows: usize,
    dialog_len: usize,
    footer_len: usize,
    popup_len: usize,
    queued_len: usize,
    has_search: bool,
    show_jump_latest: bool,
    prompt_rows: usize,
) struct {
    search_rows: usize,
    jump_latest_rows: usize,
    chrome_rows: usize,
    loader_rows: usize,
    rule_rows: usize,
    popup_rows: usize,
    queued_rows: usize,
    input_rows: usize,
    body_rows: usize,
} {
    const available_editor_rows = rows -| (header_rows + 1);
    const input_rows = @min(prompt_rows, available_editor_rows);
    const chrome_budget = available_editor_rows - input_rows;
    const search_rows: usize = @intFromBool(has_search and chrome_budget > 0 and width > 0 and dialog_len == 0);
    const jump_latest_rows: usize = @intFromBool(search_rows == 0 and show_jump_latest and chrome_budget > 0 and popup_len == 0 and width > 0 and dialog_len == 0);
    const reserved_below_body = jump_latest_rows + search_rows;
    const chrome_available = chrome_budget - reserved_below_body;
    const footer_limit: usize = if (rows < 12) 2 else 4;
    const chrome_rows = @min(footer_len, @min(chrome_available, footer_limit));
    const loader_rows: usize = @intFromBool(rows >= 5 and chrome_available > chrome_rows);
    const extra_rows = chrome_available - chrome_rows - loader_rows;
    const rule_rows: usize = @intFromBool(rows >= 12 and width >= 4 and extra_rows > 0);
    const popup_budget = extra_rows - rule_rows;
    const popup_rows = @min(popup_len, popup_budget / 2);
    const queued_rows = @min(@min(queued_len, 4), popup_budget - popup_rows);
    const body_rows = rows -| (header_rows + input_rows + chrome_rows + loader_rows + popup_rows + queued_rows + rule_rows + reserved_below_body);
    return .{
        .search_rows = search_rows,
        .jump_latest_rows = jump_latest_rows,
        .chrome_rows = chrome_rows,
        .loader_rows = loader_rows,
        .rule_rows = rule_rows,
        .popup_rows = popup_rows,
        .queued_rows = queued_rows,
        .input_rows = input_rows,
        .body_rows = body_rows,
    };
}

/// Returns the oldest absolute line ID whose complete wrapped text fits within
/// `body_rows` ending at `view.pageEnd()`, or null when the body is empty.
pub fn topVisibleLineId(a: std.mem.Allocator, view: *const ConversationView, width: usize, body_rows: usize) !?usize {
    var used_rows: usize = 0;
    var top_id: ?usize = null;
    var id = view.pageEnd();
    var pending = view.isFollowing() and view.pending.items.len > 0;
    while (used_rows < body_rows and (pending or id > view.first_id)) {
        const line_id = if (pending) null else blk: {
            id -= 1;
            break :blk id;
        };
        pending = false;
        const text = if (line_id) |line| view.lineAt(line) orelse continue else view.pending.items;
        if (line_id) |line| if (view.diffAt(line)) |diff| {
            const height = diff.height(width);
            if (used_rows + height > body_rows) break;
            used_rows += height;
            top_id = line;
            continue;
        };
        if (line_id) |line| if (view.tableSourceAt(line)) |table_src| {
            const rendered = try markdown.MarkdownStyler.renderTableAlloc(a, theme.Theme.init(.none), table_src, width);
            defer a.free(rendered);
            const height = 1 + std.mem.countScalar(u8, rendered, '\n');
            if (used_rows + height > body_rows) break;
            used_rows += height;
            top_id = line;
            continue;
        };
        const row_limit = if (line_id) |line| view.toolBodyRowLimit(line) else null;
        const wrap_width = if (row_limit != null) ConversationView.toolBodyWidth(width) else @max(1, width);
        const wrapped_full = try terminal.wrapAnsiAlloc(a, text, wrap_width);
        defer a.free(wrapped_full);
        var wrapped: []const u8 = wrapped_full;
        if (row_limit) |limit| {
            if (limit != std.math.maxInt(usize)) {
                var prefix = std.mem.splitScalar(u8, wrapped, '\n');
                for (0..limit) |_| _ = prefix.next();
                if (prefix.index) |next| wrapped = wrapped[0 .. next - 1];
            }
        }
        const wrapped_rows = 1 + std.mem.count(u8, wrapped, "\n");
        if (used_rows + wrapped_rows > body_rows) break;
        used_rows += wrapped_rows;
        if (line_id) |lid| top_id = lid;
    }
    return top_id;
}

pub fn renderFullscreenConversation(
    allocator: std.mem.Allocator,
    io: std.Io,
    output: std.Io.File,
    painter: *renderer.FullscreenRenderer,
    view: *ConversationView,
    editor: anytype,
    loader: []const u8,
    dialog: []const []const u8,
    popup: []const []const u8,
    footer: []const []const u8,
    queued: []const []const u8,
    th: theme.Theme,
    search_line: ?[]const u8,
    search_query: ?[]const u8,
    dialog_placement: DialogPlacement,
) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const size = terminal.terminalSize(output);
    const rows = @max(1, @as(usize, size.row));
    const width = @as(usize, size.col) -| 1;
    if (size.row != view.frame_size.row or size.col != view.frame_size.col) view.clearCopiedNotice();
    if (view.copy_notice_until_ms != null) _ = view.expireCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds());
    try view.layoutTools(width);
    var paste_label: [64]u8 = undefined;
    const editor_text = editor.displayText(&paste_label, width);
    const display_cursor = if (editor.collapsed_paste) editor_text.len else editor.cursor;
    const prompt_rows = if (editor.collapsed_paste) 1 else terminal.computeLayout(editor_text, display_cursor, width, 2).end_row + 1;

    const base_header_rows: usize = @intFromBool(rows >= 3);
    const base_layout = fullscreenChromeLayout(rows, width, base_header_rows, dialog.len, footer.len, popup.len, queued.len, search_line != null, !view.isFollowing(), prompt_rows);
    const pinned_user: ?ConversationView.PinnedUser = if (dialog.len == 0) blk: {
        const candidate = view.pinnedUserForPage() orelse break :blk null;
        const top_id = (try topVisibleLineId(a, view, width, base_layout.body_rows)) orelse break :blk null;
        break :blk if (candidate.row < top_id) candidate else null;
    } else null;
    const header_rows: usize = if (rows >= 6 and pinned_user != null) 3 else base_header_rows;
    const layout = if (header_rows == base_header_rows)
        base_layout
    else
        fullscreenChromeLayout(rows, width, header_rows, dialog.len, footer.len, popup.len, queued.len, search_line != null, !view.isFollowing(), prompt_rows);

    const search_rows = layout.search_rows;
    const jump_latest_rows = layout.jump_latest_rows;
    const chrome_rows = layout.chrome_rows;
    const loader_rows = layout.loader_rows;
    const rule_rows = layout.rule_rows;
    const popup_rows = layout.popup_rows;
    const queued_rows = layout.queued_rows;
    const body_rows = layout.body_rows;
    const input_rows = layout.input_rows;
    const notice_label = "Copied";
    const prefix_width: usize = if (width >= 3) 2 else 0;
    const show_notice = view.copy_notice_until_ms != null and width >= notice_label.len and dialog.len == 0;
    const notice_on_footer = show_notice and chrome_rows >= 3;
    const notice_on_rule = show_notice and !notice_on_footer and rule_rows > 0;
    const notice_on_editor = show_notice and !notice_on_footer and !notice_on_rule and prompt_rows == 1 and width >= prefix_width + notice_label.len + 2;

    view.body_height = @max(1, body_rows);
    view.pinned_hit_row = if (pinned_user) |user| user.row else null;
    view.pinned_header_rows = if (dialog.len == 0 and width > 0 and pinned_user != null) header_rows else 0;
    view.jump_latest_row = if (dialog.len == 0 and jump_latest_rows > 0 and width > 0) header_rows + body_rows + 1 else 0;
    const hit_rows = try a.alloc(?text_selection.Row, rows);
    @memset(hit_rows, null);

    var rows_out: std.ArrayList([]const u8) = .empty;
    try rows_out.ensureTotalCapacity(a, rows);
    if (header_rows > 0) {
        if (pinned_user) |pinned| {
            var header: std.ArrayList(u8) = .empty;
            if (width >= 2) try header.appendSlice(a, "> ");
            _ = try terminal.appendClippedText(&header, a, pinned.text, width -| 2);
            if (header_rows == 3) try appendPinnedUserRow(&rows_out, a, th, "", width);
            try appendPinnedUserRow(&rows_out, a, th, header.items, width);
            if (header_rows == 3) try appendPinnedUserRow(&rows_out, a, th, "", width);
        } else try appendFullscreenRow(&rows_out, a, "Conversation · PgUp / PgDn / End", width);
    }

    var body: std.ArrayList(struct {
        text: []const u8,
        hit: text_selection.Row,
        kind: ?ConversationView.ToolRowKind,
    }) = .empty;
    const body_start_row = rows_out.items.len;
    {
        var id = view.pageEnd();
        var pending = view.isFollowing() and view.pending.items.len > 0;
        while (body.items.len < body_rows and (pending or id > view.first_id)) {
            const line_id = if (pending) null else blk: {
                id -= 1;
                break :blk id;
            };
            pending = false;
            const text = if (line_id) |line| view.lineAt(line) orelse continue else view.pending.items;
            const tool_kind = if (line_id) |line| view.toolRowKind(line) else null;
            if (line_id) |line| if (view.diffAt(line)) |diff| {
                const formatted = try diff_view.formatRow(a, th, diff, width);
                var parts = std.mem.splitBackwardsScalar(u8, formatted, '\n');
                var wrap_from_end: usize = 0;
                while (body.items.len < body_rows) : (wrap_from_end += 1) {
                    var part = parts.next() orelse break;
                    if (search_query) |query| if (view.search_hit_row == line) {
                        part = try search.highlightAlloc(a, th, part, query);
                    };
                    try body.append(a, .{
                        .text = part,
                        .hit = .{ .id = line, .wrap_from_end = wrap_from_end, .prefix = if (width >= 3) 2 else 0, .selectable = diff.kind != .columns },
                        .kind = .text,
                    });
                }
                continue;
            };
            if (line_id) |line| if (view.tableSourceAt(line)) |table_src| {
                const formatted = try markdown.MarkdownStyler.renderTableAlloc(a, th, table_src, width);
                var parts = std.mem.splitBackwardsScalar(u8, formatted, '\n');
                var wrap_from_end: usize = 0;
                while (body.items.len < body_rows) : (wrap_from_end += 1) {
                    var part = parts.next() orelse break;
                    if (search_query) |query| if (view.search_hit_row == line) {
                        part = try search.highlightAlloc(a, th, part, query);
                    };
                    try body.append(a, .{
                        .text = part,
                        .hit = .{ .id = line, .wrap_from_end = wrap_from_end, .prefix = 0, .selectable = true },
                        .kind = null,
                    });
                }
                continue;
            };
            const row_limit = if (line_id) |line| view.toolBodyRowLimit(line) else null;
            const wrap_width = if (row_limit != null) ConversationView.toolBodyWidth(width) else @max(1, width);
            var wrapped = try terminal.wrapAnsiAlloc(a, text, wrap_width);
            if (row_limit) |limit| {
                if (limit != std.math.maxInt(usize)) {
                    var prefix = std.mem.splitScalar(u8, wrapped, '\n');
                    for (0..limit) |_| _ = prefix.next();
                    if (prefix.index) |next| wrapped = wrapped[0 .. next - 1];
                }
            }
            var lines = std.mem.splitBackwardsScalar(u8, wrapped, '\n');
            const tool_gutter = row_limit != null and width >= 3;
            var wrap_from_end: usize = 0;
            while (body.items.len < body_rows) : (wrap_from_end += 1) {
                const wrapped_line = lines.next() orelse break;
                var rendered = if (tool_gutter) blk: {
                    var tool_line: std.ArrayList(u8) = .empty;
                    try th.paint(&tool_line, a, theme.Theme.border, "│ ");
                    try tool_line.appendSlice(a, wrapped_line);
                    break :blk tool_line.items;
                } else wrapped_line;
                if (search_query) |query| if (query.len > 0 and line_id != null) {
                    if (view.search_hit_row == line_id.?) rendered = try search.highlightAlloc(a, th, rendered, query);
                };
                try body.append(a, .{
                    .text = rendered,
                    .hit = .{
                        .id = line_id,
                        .wrap_from_end = wrap_from_end,
                        .prefix = if (tool_gutter) 2 else 0,
                        .selectable = tool_kind != .hint,
                    },
                    .kind = tool_kind,
                });
            }
        }
        var index = body.items.len;
        while (index > 0) {
            index -= 1;
            var line = body.items[index];
            const row = rows_out.items.len;
            if (line.kind) |kind| {
                line.hit.width = try appendToolPanelRow(&rows_out, a, th, line.text, width, kind);
            } else {
                try appendFullscreenRow(&rows_out, a, line.text, width);
                line.hit.width = terminal.visibleWidth(rows_out.items[row]);
            }
            line.hit.fingerprint = std.hash.Wyhash.hash(0, rows_out.items[row]);
            if (dialog.len == 0) hit_rows[row] = line.hit;
        }
        for (body.items.len..body_rows) |_| try rows_out.append(a, "");
    }
    if (dialog.len > 0 and body_rows > 0) {
        const shown_dialog_rows = @min(dialog.len, body_rows);
        var modal_w: usize = 0;
        for (dialog[0..shown_dialog_rows]) |line| {
            modal_w = @max(modal_w, terminal.visibleWidth(line));
        }
        modal_w = @min(modal_w, width);
        const top_offset: usize = switch (dialog_placement) {
            .centered => (body_rows -| shown_dialog_rows) / 2,
            .bottom_sheet => body_rows -| shown_dialog_rows,
        };
        const left_col: usize = (width -| modal_w) / 2;
        for (0..body_rows) |r| {
            const row_idx = body_start_row + r;
            if (r >= top_offset and r < top_offset + shown_dialog_rows) {
                rows_out.items[row_idx] = try compositeOverlayRowAlloc(
                    a,
                    th,
                    rows_out.items[row_idx],
                    dialog[r - top_offset],
                    left_col,
                    modal_w,
                    width,
                );
            } else if (dialog_placement == .centered) {
                rows_out.items[row_idx] = try dimRowAlloc(a, th, rows_out.items[row_idx], width);
            }
        }
    }
    if (view.mouse_gesture) |gesture| {
        if (size.row != view.frame_size.row or size.col != view.frame_size.col or
            !text_selection.Gesture.sameRows(view.hit_rows.items, hit_rows))
        {
            view.mouse_gesture = null;
        } else if (gesture.range()) |selection| {
            for (selection.first.row..selection.last.row + 1) |row| {
                const hit = hit_rows[row - 1] orelse continue;
                if (selection.columns(row, hit)) |cols| {
                    rows_out.items[row - 1] = try text_selection.highlightAlloc(a, rows_out.items[row - 1], cols);
                }
            }
        }
    }
    if (search_rows > 0) try appendFullscreenRow(&rows_out, a, search_line.?, width);
    if (search_rows == 0 and jump_latest_rows > 0 and width > 0) {
        var button: std.ArrayList(u8) = .empty;
        try th.paint(&button, a, theme.Theme.accent, "[↓ Jump to latest (End)]");
        try appendFullscreenRow(&rows_out, a, button.items, width);
    }
    if (loader_rows > 0) try appendFullscreenRow(&rows_out, a, loader, width);
    for (queued[0..queued_rows], 1..) |text, index| {
        var preview: std.ArrayList(u8) = .empty;
        try preview.print(a, "[queued {d}] ", .{index});
        _ = try terminal.appendClippedText(&preview, a, text, width -| preview.items.len);
        try appendFullscreenRow(&rows_out, a, preview.items, width);
    }
    view.popup_row = rows_out.items.len + 1;
    view.popup_rows = popup_rows;
    for (popup[0..popup_rows]) |line| try appendFullscreenRow(&rows_out, a, line, width);
    if (rule_rows > 0) {
        var rule: std.ArrayList(u8) = .empty;
        _ = try appendRuleLine(&rule, a, th, size.col, isBangMode(editor.buf.items));
        try rows_out.append(a, if (notice_on_rule) try copiedNoticeRow(a, th, rule.items, width, notice_label) else rule.items);
    }
    const editor_row = rows_out.items.len;

    const editor_content_width = @max(1, width -| prefix_width);
    var cursor_row: usize = 0;
    var cursor_col: usize = prefix_width;
    var row_offset: usize = 0;
    var line_start: usize = 0;
    while (line_start <= editor_text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, editor_text, line_start, '\n') orelse editor_text.len;
        const line = editor_text[line_start..line_end];
        const is_first = line_start == 0;
        const is_cursor_line = display_cursor >= line_start and display_cursor <= line_end;
        const logical_cursor = if (is_cursor_line) display_cursor - line_start else 0;
        const line_cursor = terminal.computeLayout(line, logical_cursor, width, if (is_first) prefix_width else 2);
        if (is_cursor_line) {
            cursor_row = row_offset + line_cursor.cursor_row;
            cursor_col = line_cursor.cursor_col;
        }

        var current_row: std.ArrayList(u8) = .empty;
        defer current_row.deinit(a);
        if (is_first and prefix_width > 0) {
            if (isBangMode(editor.buf.items)) {
                try th.paint(&current_row, a, theme.Theme.tool_ok, "! ");
            } else try th.paint(&current_row, a, theme.Theme.accent, "> ");
        } else if (!is_first) {
            try current_row.appendSlice(a, "  ");
        }
        const active_prompt_width = if (is_first) prefix_width else 2;
        var segment_start = line_start;
        while (segment_start < line_end or (segment_start == line_end and line_start == editor_text.len)) {
            const available_width = @max(1, editor_content_width);
            const remaining = editor_text[segment_start..line_end];
            const take = terminal.advanceByColumns(remaining, available_width);
            const segment_end = if (take == 0 and remaining.len > 0) segment_start + (std.unicode.utf8ByteSequenceLength(editor_text[segment_start]) catch 1) else segment_start + take;
            _ = try terminal.appendClippedText(&current_row, a, editor_text[segment_start..@min(segment_end, line_end)], available_width);
            if (display_cursor >= segment_start and display_cursor <= segment_end and is_cursor_line) {
                cursor_row = row_offset;
                cursor_col = active_prompt_width + terminal.visibleWidth(editor_text[segment_start..display_cursor]);
            }
            const row = if (is_first and row_offset == 0 and notice_on_editor)
                try copiedNoticeRow(a, th, current_row.items, width, notice_label)
            else
                current_row.items;
            try appendFullscreenRow(&rows_out, a, row, width);
            current_row.clearRetainingCapacity();
            row_offset += 1;
            if (segment_end >= line_end) break;
            segment_start = segment_end;
            try current_row.appendSlice(a, "  ");
        }
        if (row_offset >= input_rows or line_end == editor_text.len) break;
        line_start = line_end + 1;
    }
    while (row_offset < input_rows) : (row_offset += 1) try rows_out.append(a, "");
    cursor_row = @min(cursor_row, input_rows -| 1);
    if (footer.len > 0) {
        const indices: []const usize = switch (chrome_rows) {
            4 => &.{ 0, 1, 2, 3 },
            3 => &.{ 1, 2, 3 },
            2 => &.{ 1, 2 },
            1 => &.{2},
            else => &.{},
        };
        for (indices) |index| {
            if (notice_on_footer and index == 3) {
                try rows_out.append(a, try copiedNoticeRow(a, th, footer[index], width, notice_label));
            } else try appendFullscreenRow(&rows_out, a, footer[index], width);
        }
    }
    try view.hit_rows.ensureTotalCapacity(view.allocator, hit_rows.len);
    try painter.render(io, output, rows_out.items, .{ .row = editor_row + cursor_row, .col = cursor_col }, size.col);
    view.hit_rows.clearRetainingCapacity();
    view.hit_rows.appendSliceAssumeCapacity(hit_rows);
    view.frame_size = size;
}

pub fn copiedNoticeRow(a: std.mem.Allocator, th: theme.Theme, base: []const u8, width: usize, label: []const u8) ![]const u8 {
    var row: std.ArrayList(u8) = .empty;
    const label_col = width - label.len;
    const used = try terminal.appendTruncatedAnsi(&row, a, base, label_col -| 1, "");
    try row.appendNTimes(a, ' ', label_col - used);
    try th.paint(&row, a, theme.Theme.tool_output, label);
    return row.items;
}

pub fn appendPinnedUserRow(rows_out: *std.ArrayList([]const u8), a: std.mem.Allocator, th: theme.Theme, text: []const u8, width: usize) !void {
    var row: std.ArrayList(u8) = .empty;
    try th.appendOpen(&row, a, theme.Theme.user_panel);
    try row.appendSlice(a, text);
    try row.appendNTimes(a, ' ', width -| terminal.visibleWidth(text));
    try th.appendClose(&row, a);
    try rows_out.append(a, row.items);
}

pub fn appendFullscreenRow(rows_out: *std.ArrayList([]const u8), a: std.mem.Allocator, line: []const u8, width: usize) !void {
    var row: std.ArrayList(u8) = .empty;
    _ = try terminal.appendTruncatedAnsi(&row, a, line, width, "");
    try rows_out.append(a, row.items);
}

pub fn appendToolPanelRow(rows_out: *std.ArrayList([]const u8), a: std.mem.Allocator, th: theme.Theme, text: []const u8, width: usize, kind: ConversationView.ToolRowKind) !usize {
    var clipped: std.ArrayList(u8) = .empty;
    defer clipped.deinit(a);
    _ = try terminal.appendTruncatedAnsi(&clipped, a, text, width, "");
    var row: std.ArrayList(u8) = .empty;
    try th.appendOpen(&row, a, theme.Theme.tool_panel);
    if (kind == .hint) try th.appendOpen(&row, a, theme.Theme.tool_hint);
    if (kind == .output_title) try th.appendOpen(&row, a, theme.Theme.tool_output);
    var pos: usize = 0;
    while (pos < clipped.items.len) {
        if (clipped.items[pos] == '\x1b') {
            const end = terminal.skipEscapeSequence(clipped.items, pos);
            const seq = clipped.items[pos..end];
            try row.appendSlice(a, seq);
            if (std.mem.eql(u8, seq, "\x1b[0m") or std.mem.eql(u8, seq, "\x1b[m")) {
                try th.appendOpen(&row, a, theme.Theme.tool_panel);
            }
            pos = end;
        } else {
            try row.append(a, clipped.items[pos]);
            pos += 1;
        }
    }
    const content_width = terminal.visibleWidth(clipped.items);
    try row.appendNTimes(a, ' ', width -| content_width);
    try th.appendClose(&row, a);
    try rows_out.append(a, row.items);
    return content_width;
}

/// Renders a background row in muted/dim styling without ANSI bleed.
pub fn dimRowAlloc(a: std.mem.Allocator, th: theme.Theme, bg_row: []const u8, width: usize) ![]const u8 {
    if (width == 0 or bg_row.len == 0) return "";
    const plain = try terminal.stripAnsi(a, bg_row);
    var out: std.ArrayList(u8) = .empty;
    try th.appendOpen(&out, a, theme.Theme.muted);
    _ = try terminal.appendClippedText(&out, a, plain, width);
    try th.appendClose(&out, a);
    return out.items;
}

/// Appends plain UTF-8 characters from `plain` whose visible column range falls
/// within `[start_col, end_col)`, padding with spaces to preserve alignment across
/// wide CJK glyphs.
fn appendPlainColumnSlice(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    plain: []const u8,
    start_col: usize,
    end_col: usize,
) !usize {
    if (end_col <= start_col) return 0;
    const target_w = end_col - start_col;
    var col: usize = 0;
    var emitted: usize = 0;
    var i: usize = 0;
    while (i < plain.len and col < end_col) {
        const len = std.unicode.utf8ByteSequenceLength(plain[i]) catch 1;
        const next_i = @min(i + len, plain.len);
        const cp = std.unicode.utf8Decode(plain[i..next_i]) catch 0xFFFD;
        const w = terminal.codepointWidth(cp);
        const next_col = col + w;
        if (w == 0) {
            if (col > start_col and col <= end_col) try out.appendSlice(a, plain[i..next_i]);
        } else if (next_col <= start_col) {
            // Strictly before slice.
        } else if (col < start_col and next_col > start_col) {
            // A wide character straddles start_col: emit space for its visible right half.
            const overlap = @min(next_col, end_col) - start_col;
            try out.appendNTimes(a, ' ', overlap);
            emitted += overlap;
        } else if (next_col > end_col) {
            // A wide character straddles end_col: stop and let caller pad if needed.
            break;
        } else {
            try out.appendSlice(a, plain[i..next_i]);
            emitted += w;
        }
        col = next_col;
        i = next_i;
    }
    if (emitted < target_w) {
        // Only pad when caller needs exact left-margin alignment (handled by caller).
    }
    return emitted;
}

/// Composites a floating dialog/sheet row (`fg_row`) at `[left_col, left_col + modal_w)`
/// over a dimmed version of `bg_row`, keeping total visible width <= `width`.
pub fn compositeOverlayRowAlloc(
    a: std.mem.Allocator,
    th: theme.Theme,
    bg_row: []const u8,
    fg_row: []const u8,
    left_col: usize,
    modal_w: usize,
    width: usize,
) ![]const u8 {
    if (width == 0) return "";
    const plain_bg = try terminal.stripAnsi(a, bg_row);
    var out: std.ArrayList(u8) = .empty;

    const clamped_left = @min(left_col, width);
    if (clamped_left > 0) {
        try th.appendOpen(&out, a, theme.Theme.muted);
        const used_left = try appendPlainColumnSlice(&out, a, plain_bg, 0, clamped_left);
        if (used_left < clamped_left) try out.appendNTimes(a, ' ', clamped_left - used_left);
        try th.appendClose(&out, a);
    }

    const avail_modal = @min(modal_w, width -| clamped_left);
    const used_modal = try terminal.appendTruncatedAnsi(&out, a, fg_row, avail_modal, "");
    if (th.mode != .none) try out.appendSlice(a, "\x1b[0m");
    if (used_modal < avail_modal) try out.appendNTimes(a, ' ', avail_modal - used_modal);

    const right_start = clamped_left + avail_modal;
    if (right_start < width and plain_bg.len > 0) {
        var right_tmp: std.ArrayList(u8) = .empty;
        const used_right = try appendPlainColumnSlice(&right_tmp, a, plain_bg, right_start, width);
        if (used_right > 0) {
            try th.appendOpen(&out, a, theme.Theme.muted);
            try out.appendSlice(a, right_tmp.items);
            try th.appendClose(&out, a);
        }
    }
    return out.items;
}

test "compositeOverlayRowAlloc centers modal over dimmed ASCII and CJK background without width overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bg = "Hello 世界 this is background conversation content on screen";
    const fg = "╭─ Modal ─╮";
    const modal_w = terminal.visibleWidth(fg);
    const width: usize = 40;
    const left_col = (width - modal_w) / 2;

    const plain_comp = try compositeOverlayRowAlloc(a, theme.Theme.init(.none), bg, fg, left_col, modal_w, width);
    try std.testing.expect(std.mem.indexOf(u8, plain_comp, fg) != null);
    try std.testing.expect(std.mem.startsWith(u8, plain_comp, "Hello 世界"));
    try std.testing.expect(terminal.visibleWidth(plain_comp) <= width);
    try std.testing.expect(std.mem.indexOf(u8, plain_comp, "\x1b[") == null);

    const styled_comp = try compositeOverlayRowAlloc(a, theme.Theme.init(.ansi16), "\x1b[32mGreen bg text\x1b[0m more words here", fg, left_col, modal_w, width);
    try std.testing.expect(std.mem.indexOf(u8, styled_comp, fg) != null);
    try std.testing.expect(terminal.visibleWidth(styled_comp) <= width);

    const dimmed = try dimRowAlloc(a, theme.Theme.init(.none), "\x1b[31mRed line\x1b[0m", 20);
    try std.testing.expectEqualStrings("Red line", dimmed);
}
