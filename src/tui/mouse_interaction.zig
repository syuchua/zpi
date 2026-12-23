//! Fullscreen mouse interaction with the prompt, transcript, and task drawer.
const std = @import("std");
const terminal = @import("terminal.zig");
const conversation_view = @import("components/conversation_view.zig");
const text_selection = @import("text_selection.zig");
const ConversationView = conversation_view.ConversationView;
const EditorState = @import("editor.zig").EditorState;
const FullscreenRenderer = @import("renderer.zig").FullscreenRenderer;
const mouse = @import("mouse.zig");

pub const TranscriptMouse = union(enum) { other, handled, copy: []u8 };

pub fn mouseMatchesFrame(view: *const ConversationView, current: terminal.Size, event: mouse.Event) bool {
    return current.row == view.frame_size.row and current.col == view.frame_size.col and
        event.row <= current.row and event.col <= current.col;
}

pub fn placePromptCursor(editor: *EditorState, view: *ConversationView, size: terminal.Size, event: mouse.Event) !bool {
    if (!mouseMatchesFrame(view, size, event)) {
        if (event.kind == .left_release) editor.mouse_selecting = false;
        return false;
    }
    const width = @as(usize, size.col) -| 1;
    switch (event.kind) {
        .left => {
            const row = view.prompt_frame.rowAt(event.row) orelse {
                editor.clearSelection();
                return false;
            };
            const display = try editor.displayText(width);
            defer display.deinit(editor.allocator);
            if (!std.mem.eql(u8, display.text, view.prompt_frame.text.items)) return false;
            const offset = row.offsetAt(display.text, width, event.col -| 1);
            const src_off = display.sourceOffset(offset);
            editor.revealPasteOnEdit();
            editor.cursor = @min(src_off, editor.buf.items.len);
            editor.selection_anchor = editor.cursor;
            editor.mouse_selecting = true;
            editor.resetCompletionTrack();
            view.clearMouseGesture();
            view.clearCopiedNotice();
            return true;
        },
        .left_motion => {
            if (!editor.mouse_selecting or view.prompt_frame.rows.items.len == 0) return false;
            const clamped_row = if (event.row < view.prompt_frame.screen_row)
                view.prompt_frame.rows.items[0]
            else if (view.prompt_frame.rowAt(event.row)) |r|
                r
            else
                view.prompt_frame.rows.items[view.prompt_frame.rows.items.len - 1];
            const display = try editor.displayText(width);
            defer display.deinit(editor.allocator);
            if (!std.mem.eql(u8, display.text, view.prompt_frame.text.items)) return true;
            const col_for_row: usize = if (event.row < view.prompt_frame.screen_row)
                0
            else if (event.row >= view.prompt_frame.screen_row + view.prompt_frame.rows.items.len)
                width
            else
                event.col -| 1;
            const offset = clamped_row.offsetAt(display.text, width, col_for_row);
            editor.cursor = @min(display.sourceOffset(offset), editor.buf.items.len);
            return true;
        },
        .left_release => {
            if (!editor.mouse_selecting) return false;
            editor.mouse_selecting = false;
            if (editor.selection_anchor == editor.cursor) editor.selection_anchor = null;
            return true;
        },
        else => return false,
    }
}

pub fn handleDrawerMouse(view: *ConversationView, painter: *const FullscreenRenderer, size: terminal.Size, event: mouse.Event) bool {
    if (painter.needsFullPaint() or !mouseMatchesFrame(view, size, event)) {
        view.tasks.drag_bottom = null;
        return false;
    }
    if (!view.tasks.handleMouse(event)) return false;
    view.clearMouseGesture();
    return true;
}

/// Handle scrollbar and selection gestures against the last painted frame.
/// Return owned bytes so the caller can copy outside the live screen mutex.
pub fn handleTranscriptMouse(
    view: *ConversationView,
    painter: *FullscreenRenderer,
    size: terminal.Size,
    event: mouse.Event,
    allocator: std.mem.Allocator,
) !TranscriptMouse {
    if (painter.paintedRows() != view.hit_rows.items.len or painter.needsFullPaint() or !mouseMatchesFrame(view, size, event)) {
        view.clearMouseGesture();
        return .handled;
    }
    switch (event.kind) {
        .left => if (view.pressScrollbar(event.row, event.col)) return .handled,
        .left_motion, .left_release => if (view.scrollbar_grab != null) {
            _ = view.dragScrollbar(event.row);
            if (event.kind == .left_release) view.scrollbar_grab = null;
            return .handled;
        },
        .wheel_up, .wheel_down => view.clearMouseGesture(),
        .ignored => {},
    }
    const point: text_selection.Point = .{ .row = event.row, .col = event.col };
    switch (event.kind) {
        .left => {
            view.clearCopiedNotice();
            if (event.row == 0 or event.row > view.hit_rows.items.len) return .other;
            view.mouse_gesture = null;
            const hit = view.hit_rows.items[event.row - 1] orelse return .other;
            const on_text = hit.selectable and event.col > hit.prefix and event.col <= hit.width;
            if (!on_text and view.toolAtRow(event.row) == null) return .other;
            view.mouse_gesture = .{ .anchor = point, .anchor_visual = hit.visual, .focus = point, .selectable = on_text };
        },
        .left_motion => {
            if (view.mouse_gesture) |*gesture| {
                gesture.move(point);
            } else return .other;
        },
        .left_release => {
            var gesture = view.mouse_gesture orelse return .handled;
            view.mouse_gesture = null;
            gesture.move(point);
            if (!gesture.moved) {
                if (view.toolAtRow(event.row)) |id| try view.toggleToolExpanded(id);
            } else if (gesture.visualRange(view.hit_rows.items)) |selection| {
                if (try @import("transcript_copy.zig").copyAlloc(allocator, view, selection)) |text| return .{ .copy = text };
            }
        },
        .wheel_up, .wheel_down => return .other,
        .ignored => {},
    }
    return .handled;
}

/// Return whether canceling a gesture requires repainting its highlight.
pub fn cancelTranscriptGesture(view: ?*ConversationView) bool {
    const conversation = view orelse return false;
    if (conversation.mouse_gesture == null) return false;
    conversation.clearMouseGesture();
    return true;
}

pub fn navigateWithMouse(view: *ConversationView, event: mouse.Event) bool {
    switch (event.kind) {
        .wheel_up => view.scrollUp(3),
        .wheel_down => view.scrollDown(3),
        .left_motion, .left_release => return false,
        .left => {
            if (view.jump_latest_row > 0 and event.row == view.jump_latest_row) {
                view.followLatest();
            } else if (view.pinned_header_rows > 0 and event.row <= view.pinned_header_rows) {
                view.jumpToUserRow(view.pinned_hit_row orelse return false);
            } else return false;
        },
        .ignored => return false,
    }
    return true;
}

test "mouse hit testing rejects stale terminal frames and out-of-bounds events" {
    var view = ConversationView.init(std.testing.allocator);
    defer view.deinit();
    view.frame_size = .{ .row = 30, .col = 90 };
    const inside: mouse.Event = .{ .kind = .left, .row = 30, .col = 90 };
    try std.testing.expect(mouseMatchesFrame(&view, view.frame_size, inside));
    try std.testing.expect(!mouseMatchesFrame(&view, view.frame_size, .{ .kind = .left, .row = 31, .col = 90 }));
    try std.testing.expect(!mouseMatchesFrame(&view, .{ .row = 30, .col = 89 }, inside));
}
