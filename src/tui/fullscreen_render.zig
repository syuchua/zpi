//! Fullscreen conversation layout, row painting, and pinned-header rendering.
const std = @import("std");
const terminal = @import("terminal.zig");
const prompt_layout = @import("prompt_layout.zig");
const task_drawer = @import("task_drawer.zig");
const pending_message = @import("pending_message.zig");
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
    requested_task_rows: usize,
) struct {
    search_rows: usize,
    jump_latest_rows: usize,
    chrome_rows: usize,
    task_rows: usize,
    max_task_rows: usize,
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
    const queued_rows = @min(@min(queued_len, pending_message.max_visible), popup_budget - popup_rows);
    const available_body_rows = rows -| (header_rows + input_rows + chrome_rows + loader_rows + popup_rows + queued_rows + rule_rows + reserved_below_body);
    const max_task_rows = available_body_rows -| 1;
    const task_rows = @min(requested_task_rows, max_task_rows);
    const body_rows = available_body_rows - task_rows;
    return .{
        .search_rows = search_rows,
        .jump_latest_rows = jump_latest_rows,
        .chrome_rows = chrome_rows,
        .task_rows = task_rows,
        .max_task_rows = max_task_rows,
        .loader_rows = loader_rows,
        .rule_rows = rule_rows,
        .popup_rows = popup_rows,
        .queued_rows = queued_rows,
        .input_rows = input_rows,
        .body_rows = body_rows,
    };
}

fn wrapTranscriptLine(a: std.mem.Allocator, text: []const u8, width: usize, row_limit: ?usize) ![]u8 {
    const wrap_width = if (row_limit != null) ConversationView.toolBodyWidth(width) else @max(1, width);
    return terminal.wrapAnsiAlloc(a, text, wrap_width);
}

fn skipWrappedRows(parts: *std.mem.SplitBackwardsIterator(u8, .scalar), wrapped: []const u8, skip: usize) usize {
    if (skip == 0) return 0;
    const count = @min(skip, std.mem.countScalar(u8, wrapped, '\n'));
    for (0..count) |_| _ = parts.next();
    return count;
}

fn limitWrappedRows(wrapped: []const u8, row_limit: ?usize) []const u8 {
    if (row_limit) |limit| {
        if (limit != std.math.maxInt(usize)) {
            var prefix = std.mem.splitScalar(u8, wrapped, '\n');
            for (0..limit) |_| _ = prefix.next();
            if (prefix.index) |next| return wrapped[0 .. next - 1];
        }
    }
    return wrapped;
}

fn transcriptLineHeight(a: std.mem.Allocator, view: *const ConversationView, id: ?usize, text: []const u8, width: usize, limit: ?usize) !usize {
    if (id) |line| {
        if (view.diffAt(line)) |diff| return diff.height(width);
        if (view.tableSourceAt(line)) |source| {
            const rendered = try markdown.MarkdownStyler.renderTableAlloc(a, theme.Theme.init(.none), source, width);
            defer a.free(rendered);
            return 1 + std.mem.countScalar(u8, rendered, '\n');
        }
    }
    const wrapped = try wrapTranscriptLine(a, text, width, limit);
    defer a.free(wrapped);
    return 1 + std.mem.countScalar(u8, limitWrappedRows(wrapped, limit), '\n');
}

fn layoutScrollbar(view: *ConversationView, width: usize, body_start: usize, body_rows: usize) !?ConversationView.Scrollbar {
    view.scroll_rows.clearRetainingCapacity();
    if (width == 0 or body_rows < 2) return null;
    var total: usize = 0;
    var visible_end: usize = 0;
    const page_end = view.pageEnd();
    for (view.first_id..view.end()) |id| {
        const text = view.lineAt(id) orelse continue;
        const limit = view.toolBodyRowLimit(id);
        const height = view.cachedRowHeight(id, width, limit) orelse blk: {
            const measured = try transcriptLineHeight(view.allocator, view, id, text, width, limit);
            view.cacheRowHeight(id, width, limit, measured);
            break :blk measured;
        };
        total += height;
        try view.scroll_rows.append(view.allocator, .{ .id = id, .end = total });
        if (id < page_end) visible_end = total - if (id + 1 == page_end) @min(view.anchor_skip, height - 1) else 0;
    }
    if (view.pending.items.len > 0) total += try transcriptLineHeight(view.allocator, view, null, view.pending.items, width, null);
    return ConversationView.Scrollbar.init(body_start + 1, width + 1, body_rows, total, if (view.isFollowing()) total else visible_end);
}

fn paintScrollbarRow(a: std.mem.Allocator, th: theme.Theme, text: []const u8, bar: ConversationView.Scrollbar, offset: usize) ![]const u8 {
    const on_thumb = offset >= bar.thumb and offset < bar.thumb + bar.thumb_height;
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(a);
    try row.appendSlice(a, text);
    try row.appendNTimes(a, ' ', (bar.col - 1) -| terminal.visibleWidth(text));
    try th.paint(&row, a, if (on_thumb) theme.Theme.accent else theme.Theme.border, if (on_thumb) "┃" else "│");
    return row.toOwnedSlice(a);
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
        const limit = if (line_id) |line| view.toolBodyRowLimit(line) else null;
        const height = try transcriptLineHeight(a, view, line_id, text, width, limit);
        const skip = if (line_id != null and line_id.? + 1 == view.pageEnd()) @min(view.anchor_skip, height - 1) else 0;
        if (used_rows + height - skip > body_rows) break;
        used_rows += height - skip;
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
    queued: []const pending_message.Preview,
    th: theme.Theme,
    search_line: ?[]const u8,
    search_query: ?[]const u8,
    dialog_placement: DialogPlacement,
    tasks: []const task_drawer.Item,
) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const size = terminal.terminalSize(output);
    const rows = @max(1, @as(usize, size.row));
    const width = @as(usize, size.col) -| 1;
    if (size.row != view.frame_size.row or size.col != view.frame_size.col) {
        view.clearCopiedNotice();
        view.clearMouseGesture();
    }
    if (view.copy_notice_until_ms != null) _ = view.expireCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds());
    try view.layoutTools(width);
    const display = try editor.displayText(width);
    defer display.deinit(allocator);
    const editor_text = display.text;
    const display_cursor = display.cursor;
    const prompt = try prompt_layout.build(a, editor_text, display_cursor, width);
    const prompt_rows = prompt.rows.items.len;

    const requested_task_rows = if (tasks.len > 0 and width > 0 and dialog.len == 0) view.tasks.preferred_rows else 0;
    const base_header_rows: usize = @intFromBool(rows >= 3);
    const base_layout = fullscreenChromeLayout(rows, width, base_header_rows, dialog.len, footer.len, popup.len, queued.len, search_line != null, !view.isFollowing(), prompt_rows, requested_task_rows);
    const pinned_user: ?ConversationView.PinnedUser = if (dialog.len == 0) blk: {
        const candidate = view.pinnedUserForPage() orelse break :blk null;
        const top_id = (try topVisibleLineId(a, view, width, base_layout.body_rows)) orelse break :blk null;
        break :blk if (candidate.row < top_id) candidate else null;
    } else null;
    const header_rows: usize = if (rows >= 6 and pinned_user != null) 3 else base_header_rows;
    const layout = if (header_rows == base_header_rows)
        base_layout
    else
        fullscreenChromeLayout(rows, width, header_rows, dialog.len, footer.len, popup.len, queued.len, search_line != null, !view.isFollowing(), prompt_rows, requested_task_rows);

    const search_rows = layout.search_rows;
    const jump_latest_rows = layout.jump_latest_rows;
    const chrome_rows = layout.chrome_rows;
    const loader_rows = layout.loader_rows;
    const rule_rows = layout.rule_rows;
    const popup_rows = layout.popup_rows;
    const queued_rows = layout.queued_rows;
    const body_rows = layout.body_rows;
    const input_rows = layout.input_rows;
    const notice_label = view.noticeText();
    const prefix_width = prompt_layout.prefixWidth(width);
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
    const scrollbar = if (dialog.len == 0) try layoutScrollbar(view, width, body_start_row, body_rows) else null;
    if (scrollbar == null) view.scrollbar_grab = null;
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
            const skip = if (line_id != null and line_id.? + 1 == view.pageEnd()) view.anchor_skip else 0;
            if (line_id) |line| if (view.diffAt(line)) |diff| {
                const formatted = try diff_view.formatRow(a, th, diff, width);
                var parts = std.mem.splitBackwardsScalar(u8, formatted, '\n');
                var wrap_from_end = skipWrappedRows(&parts, formatted, skip);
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
                var wrap_from_end = skipWrappedRows(&parts, formatted, skip);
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
            const wrapped = limitWrappedRows(try wrapTranscriptLine(a, text, width, row_limit), row_limit);
            var lines = std.mem.splitBackwardsScalar(u8, wrapped, '\n');
            const tool_gutter = row_limit != null and width >= 3;
            var wrap_from_end = skipWrappedRows(&lines, wrapped, skip);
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
    var dialog_frame: ?ConversationView.DialogFrame = null;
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
        if (shown_dialog_rows == dialog.len) {
            dialog_frame = .{ .row = body_start_row + top_offset + 1, .col = left_col + 1, .width = modal_w };
        }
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
    if (scrollbar) |bar| {
        for (rows_out.items[body_start_row..][0..body_rows], 0..) |*row, offset| {
            row.* = try paintScrollbarRow(a, th, row.*, bar, offset);
        }
    }
    if (search_rows > 0) try appendFullscreenRow(&rows_out, a, search_line.?, width);
    if (search_rows == 0 and jump_latest_rows > 0 and width > 0) {
        var button: std.ArrayList(u8) = .empty;
        try th.paint(&button, a, theme.Theme.accent, "[↓ Jump to latest (End)]");
        try appendFullscreenRow(&rows_out, a, button.items, width);
    }
    if (loader_rows > 0) try appendFullscreenRow(&rows_out, a, loader, width);
    var pending_frame: pending_message.Frame = .{ .top = rows_out.items.len + 1, .len = queued_rows };
    for (queued[0..queued_rows], 0..) |item, index| {
        var preview: std.ArrayList(u8) = .empty;
        try pending_message.appendPreview(&preview, a, item, width);
        try rows_out.append(a, preview.items);
        pending_frame.keys[index] = item.key;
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

    const first_visible = prompt.firstVisible(view.prompt_frame.first_visible, input_rows);
    const visible_prompt = prompt.rows.items[first_visible .. first_visible + input_rows];
    for (visible_prompt, first_visible..) |row, index| {
        var line: std.ArrayList(u8) = .empty;
        if (prefix_width > 0) {
            if (index != 0) {
                try line.appendSlice(a, "  ");
            } else if (isBangMode(editor.buf.items)) {
                try th.paint(&line, a, theme.Theme.tool_ok, "! ");
            } else {
                try th.paint(&line, a, theme.Theme.accent, "> ");
            }
        }
        try row.appendText(&line, a, editor_text, width);
        try appendFullscreenRow(&rows_out, a, if (index == 0 and notice_on_editor)
            try copiedNoticeRow(a, th, line.items, width, notice_label)
        else
            line.items, width);
    }
    const tasks_frame: ?task_drawer.Drawer.Frame = if (layout.task_rows > 0) .{
        .top = rows_out.items.len + 1,
        .rows = layout.task_rows,
        .max_rows = layout.max_task_rows,
        .item_count = tasks.len,
    } else null;
    try task_drawer.appendRows(&rows_out, a, th, tasks, layout.task_rows, view.tasks.scroll, width);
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
    const clickable_prompt = dialog.len == 0 and search_line == null;
    if (clickable_prompt) {
        try view.prompt_frame.rows.ensureTotalCapacity(view.allocator, visible_prompt.len);
        try view.prompt_frame.text.ensureTotalCapacity(view.allocator, editor_text.len);
    }
    try painter.render(io, output, rows_out.items, .{ .row = editor_row + prompt.cursor_row - first_visible, .col = prompt.cursor_col }, size.col);
    view.hit_rows.clearRetainingCapacity();
    view.hit_rows.appendSliceAssumeCapacity(hit_rows);
    view.pending_frame = pending_frame;
    view.frame_size = size;
    view.scrollbar = scrollbar;
    view.dialog_frame = dialog_frame;
    view.tasks.paintFrame(tasks_frame, tasks.len);
    view.prompt_frame.clear();
    view.prompt_frame.first_visible = first_visible;
    if (clickable_prompt) {
        view.prompt_frame.screen_row = editor_row + 1;
        view.prompt_frame.rows.appendSliceAssumeCapacity(visible_prompt);
        view.prompt_frame.text.appendSliceAssumeCapacity(editor_text);
    }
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
