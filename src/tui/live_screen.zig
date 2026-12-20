//! Thread-safe live streaming screen renderer and interactive modal controller.
const std = @import("std");
const agent = @import("agent");
const root = @import("root.zig");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");
const renderer = @import("renderer.zig");
const mouse = @import("mouse.zig");
const mouse_interaction = @import("mouse_interaction.zig");
const fullscreen_render = @import("fullscreen_render.zig");
const approval_util = @import("approval.zig");
const program_status = @import("program_status.zig");
const prompt_card = @import("prompt_card.zig");
const components = root.components;

const ConversationView = root.ConversationView;
const EditorState = @import("editor.zig").EditorState;
const Submit = root.Submit;
const AskPrompt = root.AskPrompt;
const LiveWriter = root.LiveWriter;
const Followups = root.Followups;

const terminalSize = terminal.terminalSize;
const terminalColumns = terminal.terminalColumns;
const pendingLineRows = terminal.pendingLineRows;
const appendSanitizedText = terminal.appendSanitizedText;
const renderFullscreenConversation = fullscreen_render.renderFullscreenConversation;
const mouseMatchesFrame = mouse_interaction.mouseMatchesFrame;
const placePromptCursor = mouse_interaction.placePromptCursor;
const handleDrawerMouse = mouse_interaction.handleDrawerMouse;
const handleTranscriptMouse = mouse_interaction.handleTranscriptMouse;
const navigateWithMouse = mouse_interaction.navigateWithMouse;
const firstCardOptionRow = prompt_card.firstCardOptionRow;
const approvalOption = prompt_card.approvalOption;
const renderFramedPromptCardAlloc = prompt_card.renderFramedPromptCardAlloc;

const copyTextSelection = root.copyTextSelection;
const completionContext = root.completionContext;
const applyAutocomplete = root.applyAutocomplete;
const pendingPreviews = root.pendingPreviews;
const recallPending = root.recallPending;
const renderLiveOverlayFrameWithChrome = root.renderLiveOverlayFrameWithChrome;
const reportWindowTitle = root.reportWindowTitle;

pub const LiveScreen = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    output: std.Io.File,
    color: bool,
    th: theme.Theme,
    conversation_view: ?*ConversationView = null,
    painter: ?*renderer.FullscreenRenderer = null,
    md: components.markdown.MarkdownStyler = .{},
    block_filter: components.markdown.PluginBlockFilter = .{},
    markdown_active: bool = false,
    markdown_open_line: bool = false,
    loader: components.chrome.Loader = .{},
    mutex: std.Io.Mutex = .init,
    pending_line: std.ArrayList(u8) = .empty,
    overlay_bytes: std.ArrayList(u8) = .empty,
    overlay_cursor_row: usize = 0,
    overlay_cols: usize = 80,
    overlay_active: bool = false,
    event_wake: ?*agent.model.Interrupt = null,
    authorization_condition: std.Io.Condition = .init,
    status_transport: program_status.Transport = .disabled,
    title_project: []const u8 = "",
    authorization_waiting: bool = false,
    authorization_visible: bool = false,
    authorization_decision: ?agent.security.ApprovalOutcome = null,
    auth_selected: usize = 3,
    modal_option_start: ?usize = null,
    modal_mouse_down: ?usize = null,
    authorization_label: std.ArrayList(u8) = .empty,
    ask_condition: std.Io.Condition = .init,
    ask_waiting: bool = false,
    ask_done: bool = false,
    ask_title: []const u8 = "",
    ask_is_permission: bool = false,
    ask_typing_other: bool = false,
    ask_allow_other: bool = true,
    ask_selected: usize = 0,
    ask_cursor: usize = 0,
    ask_question: std.ArrayList(u8) = .empty,
    ask_options: std.ArrayList([]u8) = .empty,
    ask_input: std.ArrayList(u8) = .empty,
    ask_answer: ?[]u8 = null,
    raw_table_header: std.ArrayList(u8) = .empty,
    raw_table_buf: std.ArrayList(u8) = .empty,
    in_raw_table: bool = false,
    notice: [128]u8 = undefined,
    notice_len: usize = 0,
    notice_until_ms: i64 = 0,
    started_ms: i64 = 0,

    pub fn elapsedMs(self: *const LiveScreen) u64 {
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        return @intCast(@max(0, now - self.started_ms));
    }

    // Called with the screen mutex held, including when the consumer resets it.
    pub fn notifyLocked(self: *LiveScreen) void {
        if (self.event_wake) |wake| if (!wake.isCanceled()) wake.trigger();
    }

    const max_pending_line_bytes: usize = 4096;

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        output: std.Io.File,
        color: bool,
        th: theme.Theme,
        conversation_view: ?*ConversationView,
        painter: ?*renderer.FullscreenRenderer,
        status_transport: program_status.Transport,
    ) LiveScreen {
        return .{
            .allocator = allocator,
            .io = io,
            .output = output,
            .color = color,
            .th = th,
            .conversation_view = conversation_view,
            .painter = painter,
            .status_transport = status_transport,
        };
    }

    pub fn deinit(self: *LiveScreen) void {
        self.block_filter.deinit(self.allocator);
        self.pending_line.deinit(self.allocator);
        self.overlay_bytes.deinit(self.allocator);
        self.authorization_label.deinit(self.allocator);
        self.ask_question.deinit(self.allocator);
        for (self.ask_options.items) |opt| self.allocator.free(opt);
        self.ask_options.deinit(self.allocator);
        self.ask_input.deinit(self.allocator);
        if (self.ask_answer) |ans| self.allocator.free(ans);
        self.raw_table_header.deinit(self.allocator);
        self.raw_table_buf.deinit(self.allocator);
    }

    pub fn writer(self: *LiveScreen) LiveWriter {
        return .{
            .context = self,
            .write_segment = writeSegmentErased,
            .write_markdown = writeMarkdownErased,
            .write_thinking = if (self.conversation_view != null) writeThinkingErased else null,
            .finish_markdown = finishMarkdownErased,
            .set_phase = setPhaseErased,
            .set_progress = setProgressErased,
            .write_tool_text = if (self.conversation_view != null) writeToolTextErased else null,
            .update_tool_header = if (self.conversation_view != null) updateToolHeaderErased else null,
            .write_tool_body = if (self.conversation_view != null) writeToolBodyErased else null,
            .write_tool_diff = if (self.conversation_view != null) writeToolDiffErased else null,
            .write_notice = writeNoticeErased,
            .approve_once = approveOnceErased,
            .ask_user = askUserErased,
        };
    }

    pub fn handleModalMouse(self: *LiveScreen, event: mouse.Event) bool {
        const pressed = self.modal_mouse_down;
        self.modal_mouse_down = null;
        const view = self.conversation_view orelse return false;
        const frame = view.dialog_frame orelse return false;
        const start = self.modal_option_start orelse return false;
        const approval = self.authorization_waiting and self.authorization_decision == null and self.authorization_visible;
        const question = self.ask_waiting and !self.ask_done and !self.ask_typing_other;
        const count: usize = if (approval) 4 else if (question) self.ask_options.items.len + @intFromBool(self.ask_allow_other and self.ask_options.items.len > 0) else 0;
        if (!mouseMatchesFrame(view, terminalSize(self.output), event)) return false;
        if (event.col <= frame.col or event.col >= frame.col + frame.width -| 1) return false;
        const first = frame.row + start;
        if (event.row < first or event.row - first >= count) return false;
        const index = event.row - first;
        if (event.kind == .left) {
            self.modal_mouse_down = index;
            return false;
        }
        if (event.kind != .left_release or pressed != index) return false;
        if (approval) {
            self.auth_selected = index;
            self.authorization_decision = approvalOption(index);
            self.authorization_condition.signal(self.io);
        } else if (index < self.ask_options.items.len) {
            self.ask_answer = self.allocator.dupe(u8, self.ask_options.items[index]) catch null;
            self.ask_done = true;
            self.ask_condition.signal(self.io);
        } else {
            self.ask_selected = index;
            self.ask_typing_other = true;
            self.ask_cursor = self.ask_input.items.len;
        }
        return true;
    }

    pub fn askUserErased(context: *anyopaque, prompt: AskPrompt, a: std.mem.Allocator, cancel: ?agent.model.Cancel) anyerror!?[]u8 {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.askUser(prompt, a, cancel);
    }

    pub fn askUser(self: *LiveScreen, prompt: AskPrompt, a: std.mem.Allocator, cancel: ?agent.model.Cancel) !?[]u8 {
        const token = cancel orelse return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ask_waiting or self.authorization_waiting or token.isCanceled()) return null;

        self.ask_question.clearRetainingCapacity();
        const safe_q = try terminal.safeUtf8Alloc(self.allocator, prompt.question);
        defer self.allocator.free(safe_q);
        try self.ask_question.appendSlice(self.allocator, safe_q);
        for (self.ask_options.items) |opt| self.allocator.free(opt);
        self.ask_options.clearRetainingCapacity();
        for (prompt.options) |opt| {
            const safe_opt = try terminal.safeUtf8Alloc(self.allocator, opt);
            try self.ask_options.append(self.allocator, safe_opt);
        }
        self.ask_title = prompt.title orelse "";
        self.ask_is_permission = prompt.is_permission;
        self.ask_allow_other = prompt.allow_other or self.ask_options.items.len == 0;
        self.ask_typing_other = self.ask_options.items.len == 0;
        self.ask_selected = 0;
        self.ask_cursor = 0;
        self.ask_input.clearRetainingCapacity();
        if (self.ask_answer) |old| self.allocator.free(old);
        self.ask_answer = null;
        self.ask_done = false;
        self.modal_option_start = null;
        self.modal_mouse_down = null;
        self.ask_waiting = true;
        const blocked_state: program_status.State = if (prompt.is_permission) .permission else .question;
        self.status_transport.report(self.io, self.output, blocked_state);
        reportWindowTitle(self.status_transport, self.io, self.output, blocked_state, self.title_project);
        self.status_transport.alert(self.io, self.output);
        defer {
            self.ask_waiting = false;
            self.ask_done = false;
            self.ask_title = "";
            self.ask_is_permission = false;
            self.ask_typing_other = false;
            self.ask_selected = 0;
            self.ask_cursor = 0;
            self.ask_question.clearRetainingCapacity();
            for (self.ask_options.items) |opt| self.allocator.free(opt);
            self.ask_options.clearRetainingCapacity();
            self.ask_input.clearRetainingCapacity();
            if (self.ask_answer) |old| {
                self.allocator.free(old);
                self.ask_answer = null;
            }
            if (!token.isCanceled()) {
                self.status_transport.report(self.io, self.output, .working);
                reportWindowTitle(self.status_transport, self.io, self.output, .working, self.title_project);
            }
            self.notifyLocked();
        }
        self.notifyLocked();
        while (!self.ask_done and !token.isCanceled()) {
            self.ask_condition.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return null,
            };
        }
        if (token.isCanceled()) return null;
        const ans = self.ask_answer orelse return null;
        return try a.dupe(u8, ans);
    }

    pub fn approveOnceErased(context: *anyopaque, request: agent.security.Request, cancel: ?agent.model.Cancel) anyerror!agent.security.ApprovalOutcome {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.approveOnce(request, cancel);
    }

    pub fn approveOnce(self: *LiveScreen, request: agent.security.Request, cancel: ?agent.model.Cancel) !agent.security.ApprovalOutcome {
        const target = request.target.value orelse @tagName(request.target.kind);
        if (!approval_util.isSafeApprovalTarget(target)) return .denied;
        const token = cancel orelse return .unavailable;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.authorization_waiting or token.isCanceled()) return .denied;
        try self.authorization_label.print(self.allocator, "{s}  {s}", .{ request.capability.name(), target });
        self.auth_selected = 3; // Default highlight on Deny so bare Enter stays fail-closed.
        self.modal_option_start = null;
        self.modal_mouse_down = null;
        self.authorization_waiting = true;
        self.status_transport.report(self.io, self.output, .permission);
        reportWindowTitle(self.status_transport, self.io, self.output, .permission, self.title_project);
        self.status_transport.alert(self.io, self.output);
        defer {
            self.authorization_decision = null;
            self.authorization_waiting = false;
            self.authorization_visible = false;
            self.auth_selected = 3;
            self.authorization_label.clearRetainingCapacity();
            if (!token.isCanceled()) {
                self.status_transport.report(self.io, self.output, .working);
                reportWindowTitle(self.status_transport, self.io, self.output, .working, self.title_project);
            }
            self.notifyLocked();
        }
        self.notifyLocked();
        while (self.authorization_decision == null and !token.isCanceled()) {
            self.authorization_condition.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return .denied,
            };
        }
        if (token.isCanceled()) return .denied;
        return self.authorization_decision orelse .denied;
    }

    pub fn writeSegmentErased(context: *anyopaque, prefix: []const u8, safe: []const u8, suffix: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.writeSegment(prefix, safe, suffix);
    }

    pub fn writeMarkdownErased(context: *anyopaque, delta: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.writeMarkdown(delta);
    }

    pub fn writeThinkingErased(context: *anyopaque, text: []const u8, truncated: bool) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendThinking(self.th, text, truncated);
        self.notifyLocked();
    }

    pub fn updateToolHeaderErased(context: *anyopaque, id: []const u8, new_text: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (try self.conversation_view.?.updateToolHeader(id, new_text)) self.notifyLocked();
    }

    pub fn finishMarkdownErased(context: *anyopaque) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.markdown_active) return;
        // Flush and style the last unterminated line, then reset fence state.
        const has_pending = if (self.conversation_view) |view| view.pending.items.len > 0 else self.pending_line.items.len > 0 or self.markdown_open_line;
        if (has_pending) try self.writeMarkdownLocked("\n");
        const cols = self.markdownWidth();
        if (self.conversation_view) |view| {
            try self.flushPendingRawTableLocked(view, cols);
        }
        if (try self.block_filter.finish(&self.md, self.allocator, self.th, cols, self.conversation_view == null)) |tail| {
            defer self.allocator.free(tail);
            if (self.conversation_view) |view| {
                try view.appendText(tail);
                try view.flush();
                self.notifyLocked();
            } else try self.writeSegmentLocked(tail, "", "\n");
        }
        self.markdown_active = false;
        self.markdown_open_line = false;
    }

    pub fn writeNoticeErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const safe = try terminal.safeUtf8Alloc(self.allocator, text);
        defer self.allocator.free(safe);
        const n = @min(safe.len, self.notice.len);
        @memcpy(self.notice[0..n], safe[0..n]);
        self.notice_len = n;
        self.notice_until_ms = if (n == 0) 0 else std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + 1800;
        self.notifyLocked();
    }

    pub fn setPhaseErased(context: *anyopaque, phase: components.chrome.Phase, detail: []const u8) void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.loader.setPhase(phase, detail, self.elapsedMs())) self.notifyLocked();
    }

    pub fn setProgressErased(context: *anyopaque, pct: ?u8, message: []const u8) void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.loader.setProgress(pct, message)) self.notifyLocked();
    }

    pub fn setRecallNotice(self: *LiveScreen, err: anyerror) void {
        const text = switch (err) {
            error.StreamTooLong => "Pending message does not fit in the draft",
            error.StalePluginCommand => "Queued plugin command belongs to an earlier session",
            error.RecallPluginWithDraft => "Clear or queue the draft before recalling a plugin command",
            else => "Could not recall pending message",
        };
        @memcpy(self.notice[0..text.len], text);
        self.notice_len = text.len;
        self.notice_until_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + 2500;
    }

    pub fn reportRecallError(self: *LiveScreen, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.setRecallNotice(err);
    }

    pub fn handleScrollKey(self: *LiveScreen, final: u8, params: []const u8, submit: Submit, editor: *EditorState, popup: *components.autocomplete.Popup, popup_current: bool, followups: *Followups) !bool {
        const view = self.conversation_view orelse return false;
        const selected_text: ?[]u8 = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const event = mouse.Event.parse(final, params) orelse {
                view.clearMouseGesture();
                // The worker owns the store while streaming. Replaying it here
                // would discard output that has not been persisted yet.
                return view.handleScrollKey(final, params);
            };
            const size = terminalSize(self.output);
            if (try placePromptCursor(editor, view, size, event)) return true;
            if (handleDrawerMouse(view, self.painter.?, size, event)) return true;
            if (event.kind == .left and !self.painter.?.needsFullPaint() and mouseMatchesFrame(view, size, event)) {
                if (view.pending_frame.keyAt(event.row)) |key| {
                    view.clearMouseGesture();
                    if (recallPending(editor, followups, submit, key)) |recalled| {
                        if (recalled) popup.clear();
                    } else |err| self.setRecallNotice(err);
                    return true;
                }
            }
            switch (try handleTranscriptMouse(view, self.painter.?, size, event, submit.allocator)) {
                .other => {
                    if (!navigateWithMouse(view, event) and popup_current and event.kind == .left and popup.isOpen() and popup.kind == .command) {
                        const index = event.row -| view.popup_row;
                        const item = popup.scroll + index;
                        if (event.row >= view.popup_row and index < view.popup_rows and index < components.autocomplete.Popup.max_visible and item < popup.items.items.len) {
                            try applyAutocomplete(editor, popup, self.io, completionContext(submit), popup.items.items[item]);
                        }
                    }
                },
                .handled => {},
                .copy => |text| break :blk text,
            }
            break :blk null;
        };
        if (selected_text) |text| {
            if (try copyTextSelection(submit, .{ .io = self.io, .file = self.output, .painter = self.painter }, text)) {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                view.showCopiedNotice(std.Io.Timestamp.now(self.io, .awake).toMilliseconds());
                self.notifyLocked();
            }
        }
        return true;
    }

    pub fn writeSegment(self: *LiveScreen, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.writeSegmentLocked(prefix, safe, suffix);
    }

    pub fn writeSegmentLocked(self: *LiveScreen, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        if (self.conversation_view) |view| {
            // Tool text never writes to the terminal directly in fullscreen; the
            // next retained-row paint shows it.
            try view.appendText(prefix);
            const clean = try terminal.safeUtf8Alloc(self.allocator, safe);
            defer self.allocator.free(clean);
            try view.appendText(clean);
            try view.appendText(suffix);
            self.notifyLocked();
            return;
        }

        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);
        if (self.color) try frame.appendSlice(self.allocator, renderer.sync_begin);
        const body_start = frame.items.len;

        if (self.overlay_active) {
            const p_rows = if (self.pending_line.items.len > 0) pendingLineRows(self.pending_line.items, self.overlay_cols) else 0;
            const move_up = self.overlay_cursor_row + (if (self.pending_line.items.len > 0) 1 + p_rows else 0);
            if (move_up > 0) try frame.print(self.allocator, "\x1b[{d}A", .{move_up});
            try frame.appendSlice(self.allocator, "\r\x1b[J");
            if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, self.pending_line.items);
            self.overlay_active = false;
        }

        const chunk_start = frame.items.len;
        if (prefix.len > 0) try frame.appendSlice(self.allocator, prefix);
        if (safe.len > 0) try appendSanitizedText(&frame, self.allocator, safe);
        if (suffix.len > 0) try frame.appendSlice(self.allocator, suffix);
        try updatePendingLine(&self.pending_line, self.allocator, frame.items[chunk_start..]);

        if (self.overlay_bytes.items.len > 0) {
            if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, "\r\n");
            try frame.appendSlice(self.allocator, self.overlay_bytes.items);
            self.overlay_active = true;
        }

        if (frame.items.len > body_start) {
            if (self.color) try frame.appendSlice(self.allocator, renderer.sync_end);
            try self.output.writeStreamingAll(self.io, frame.items);
        }
    }

    pub fn writeMarkdown(self: *LiveScreen, delta: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.writeMarkdownLocked(delta);
    }

    pub fn markdownWidth(self: *const LiveScreen) usize {
        const cols = if (self.conversation_view != null) terminalColumns(self.output) else self.overlay_cols;
        return @max(1, cols -| 1);
    }

    pub fn flushPendingRawTableLocked(self: *LiveScreen, view: *ConversationView, cols: usize) !void {
        if (self.in_raw_table) {
            if (self.raw_table_buf.items.len > 0) {
                try view.appendMarkdownTable(self.raw_table_buf.items);
            }
            self.raw_table_buf.clearRetainingCapacity();
            self.in_raw_table = false;
        }
        if (self.raw_table_header.items.len > 0) {
            const styled = try self.md.pushLine(self.allocator, self.th, self.raw_table_header.items, cols, false);
            defer self.raw_table_header.clearRetainingCapacity();
            if (styled) |text| {
                defer self.allocator.free(text);
                try view.appendMarkdownLine(text, self.raw_table_header.items);
            }
        }
    }

    pub fn writeMarkdownLocked(self: *LiveScreen, delta: []const u8) !void {
        if (delta.len == 0) return;
        self.markdown_active = true;
        self.markdown_open_line = delta[delta.len - 1] != '\n';
        if (self.conversation_view) |view| {
            const clean = try terminal.safeUtf8Alloc(self.allocator, delta);
            defer self.allocator.free(clean);
            const cols = self.markdownWidth();
            var rest = clean;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                try view.appendText(rest[0..nl]);
                if (view.pending_clipped and self.md.fence == null) {
                    try self.flushPendingRawTableLocked(view, cols);
                    // Keep the clipped preview out of table detection and emit it
                    // after any deferred header / table border.
                    const tail = try self.md.finish(self.allocator, self.th, cols, false);
                    if (tail) |text| {
                        defer self.allocator.free(text);
                        var pending: std.ArrayList(u8) = .empty;
                        std.mem.swap(std.ArrayList(u8), &pending, &view.pending);
                        defer pending.deinit(self.allocator);
                        view.pending_clipped = false;
                        try view.appendText(text);
                        try view.flush();
                        try view.appendText(pending.items);
                    }
                    try view.flush();
                } else {
                    const line_owned = try self.allocator.dupe(u8, view.pending.items);
                    defer self.allocator.free(line_owned);
                    view.pending.clearRetainingCapacity();
                    view.pending_clipped = false;

                    // Capture pipe tables raw in fullscreen mode so terminal resize reflows columns dynamically.
                    if (self.md.fence == null and !self.block_filter.isCapturing()) {
                        if (self.in_raw_table) {
                            if (components.markdown.MarkdownStyler.isPipeTableCandidate(line_owned) and self.raw_table_buf.items.len + line_owned.len + 1 <= 64 * 1024) {
                                try self.raw_table_buf.append(self.allocator, '\n');
                                try self.raw_table_buf.appendSlice(self.allocator, line_owned);
                                rest = rest[nl + 1 ..];
                                continue;
                            }
                            try self.flushPendingRawTableLocked(view, cols);
                        } else if (self.raw_table_header.items.len > 0) {
                            if (components.markdown.MarkdownStyler.isPipeTableSeparator(self.raw_table_header.items, line_owned)) {
                                self.raw_table_buf.clearRetainingCapacity();
                                try self.raw_table_buf.appendSlice(self.allocator, self.raw_table_header.items);
                                try self.raw_table_buf.append(self.allocator, '\n');
                                try self.raw_table_buf.appendSlice(self.allocator, line_owned);
                                self.raw_table_header.clearRetainingCapacity();
                                self.in_raw_table = true;
                                rest = rest[nl + 1 ..];
                                continue;
                            }
                            try self.flushPendingRawTableLocked(view, cols);
                        } else if (components.markdown.MarkdownStyler.isPipeTableCandidate(line_owned)) {
                            try self.raw_table_header.appendSlice(self.allocator, line_owned);
                            rest = rest[nl + 1 ..];
                            continue;
                        }
                    }

                    const captured = self.block_filter.isCapturing() or self.md.header_len != 0;
                    const styled = try self.block_filter.pushLine(&self.md, self.allocator, self.th, line_owned, cols, false);
                    if (styled) |text| {
                        defer self.allocator.free(text);
                        if (captured) {
                            try view.appendText(text);
                            try view.flush();
                        } else try view.appendMarkdownLine(text, line_owned);
                    }
                }
                rest = rest[nl + 1 ..];
            }
            try view.appendText(rest);
            self.notifyLocked();
            return;
        }

        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);
        if (self.color) try frame.appendSlice(self.allocator, renderer.sync_begin);
        const body_start = frame.items.len;

        if (self.overlay_active) {
            const p_rows = if (self.pending_line.items.len > 0) pendingLineRows(self.pending_line.items, self.overlay_cols) else 0;
            const move_up = self.overlay_cursor_row + (if (self.pending_line.items.len > 0) 1 + p_rows else 0);
            if (move_up > 0) try frame.print(self.allocator, "\x1b[{d}A", .{move_up});
            try frame.appendSlice(self.allocator, "\r\x1b[J");
            if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, self.pending_line.items);
            self.overlay_active = false;
        }

        var rest = delta;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            const seg = rest[0..nl];
            const had_pending = self.pending_line.items.len > 0;
            var full_line: std.ArrayList(u8) = .empty;
            defer full_line.deinit(self.allocator);
            if (had_pending) try full_line.appendSlice(self.allocator, self.pending_line.items);
            try full_line.appendSlice(self.allocator, seg);

            const wrap_cols = self.markdownWidth();
            const needs_style = self.th.mode != .none and self.block_filter.wantsLine(&self.md, full_line.items);
            const needs_wrap = self.color and terminal.visibleWidth(full_line.items) > wrap_cols;
            if (needs_style or needs_wrap) {
                const styled = try self.block_filter.pushLine(&self.md, self.allocator, self.th, full_line.items, wrap_cols, true);
                defer if (styled) |text| self.allocator.free(text);
                if (had_pending) {
                    const p_rows = pendingLineRows(self.pending_line.items, self.overlay_cols);
                    if (p_rows > 0) try frame.print(self.allocator, "\x1b[{d}A", .{p_rows});
                    try frame.appendSlice(self.allocator, "\r\x1b[J");
                }
                if (styled) |text| {
                    try frame.appendSlice(self.allocator, text);
                    try frame.append(self.allocator, '\n');
                }
            } else {
                if (seg.len > 0) try appendSanitizedText(&frame, self.allocator, seg);
                try frame.append(self.allocator, '\n');
            }
            self.pending_line.clearRetainingCapacity();
            rest = rest[nl + 1 ..];
        }

        if (rest.len > 0) {
            const chunk_start = frame.items.len;
            try appendSanitizedText(&frame, self.allocator, rest);
            try updatePendingLine(&self.pending_line, self.allocator, frame.items[chunk_start..]);
        }

        if (self.overlay_bytes.items.len > 0) {
            if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, "\r\n");
            try frame.appendSlice(self.allocator, self.overlay_bytes.items);
            self.overlay_active = true;
        }

        if (frame.items.len > body_start) {
            if (self.color) try frame.appendSlice(self.allocator, renderer.sync_end);
            try self.output.writeStreamingAll(self.io, frame.items);
        }
    }

    pub fn renderLive(
        self: *LiveScreen,
        editor: *const EditorState,
        followups: Followups,
        submit: Submit,
        cols: usize,
        popup: *const components.autocomplete.Popup,
    ) !void {
        const max_cols = @max(1, cols -| 1);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.event_wake) |wake| if (wake.isCanceled()) wake.reset();
        var activity = self.loader;
        activity.elapsed_ms = self.elapsedMs();
        const base_loader_line = try activity.renderLineAlloc(self.allocator, self.th, max_cols);
        defer self.allocator.free(base_loader_line);
        const loader_line = if (self.notice_len > 0) try std.fmt.allocPrint(self.allocator, "{s}  {s}", .{ base_loader_line, self.notice[0..self.notice_len] }) else base_loader_line;
        defer if (self.notice_len > 0) self.allocator.free(loader_line);

        var footer_lines: ?[4][]u8 = null;
        defer if (footer_lines) |lines| {
            for (lines) |line| self.allocator.free(line);
        };
        if (self.conversation_view != null or self.th.mode != .none) {
            if (submit.status_info) |get_info| {
                var info = get_info(submit.context);
                info.queued_count = followups.len;
                footer_lines = try components.chrome.Footer.renderFramedLinesAlloc(self.allocator, self.th, info, max_cols, activity);
            }
        }
        const active_footer: []const []const u8 = if (footer_lines) |*lines| lines else &.{};

        self.authorization_visible = false;
        self.modal_option_start = null;
        if (self.authorization_waiting and self.authorization_decision == null) {
            var auth_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer auth_arena.deinit();
            const aa = auth_arena.allocator();
            const label = self.authorization_label.items;
            const question = "Allow once? [y/N]  ([s] session · [a] always)";
            const size = terminalSize(self.output);
            const card_cols = @max(@as(usize, 28), @min(max_cols, 76));
            const inner_max: usize = if (card_cols > 6) card_cols - 4 else max_cols;
            const max_label_lines: usize = if (size.row >= 11) @min(@as(usize, 6), size.row - 8) else if (size.row >= 9) @min(@as(usize, 4), size.row - 6) else 0;
            var wrapped: std.ArrayList([]const u8) = .empty;
            var fits = question.len <= max_cols and max_label_lines > 0;
            if (fits) {
                fits = try approval_util.wrapUtf8Slices(aa, &wrapped, label, inner_max, max_label_lines);
            }
            if (!fits) {
                const fallback_lines: []const []const u8 = &.{"Resize to review, or press n to deny"};
                if (self.conversation_view) |view| {
                    try renderFullscreenConversation(self.allocator, self.io, self.output, self.painter.?, view, editor, "", fallback_lines, &.{}, active_footer, &.{}, self.th, null, null, .bottom_sheet, &.{});
                } else {
                    try self.updateOverlayLocked(fallback_lines[0], 0, cols);
                }
                self.authorization_visible = false;
                return;
            }
            const auth_opts = [_][]const u8{
                "[y] Allow once",
                "[s] Allow for this session",
                "[a] Always allow",
                "[n] Deny (default)",
            };
            const card_lines = try renderFramedPromptCardAlloc(aa, self.th, max_cols, .{
                .title = "! Permission Request",
                .is_permission = true,
                .body_lines = wrapped.items,
                .options = &auth_opts,
                .selected = self.auth_selected,
                .show_other = false,
                .typing_other = false,
                .input_text = "",
                .input_cursor = 0,
                .footer = "Allow once? [y/N] ([s] session · [a] always) · ↑↓ + Enter",
            });
            if (self.conversation_view) |view| {
                try renderFullscreenConversation(self.allocator, self.io, self.output, self.painter.?, view, editor, "", card_lines, &.{}, active_footer, &.{}, self.th, null, null, .bottom_sheet, &.{});
            } else {
                const frame = try std.mem.join(aa, "\r\n", card_lines);
                try self.updateOverlayLocked(frame, card_lines.len - 1, cols);
            }
            self.authorization_visible = true;
            self.modal_option_start = firstCardOptionRow(wrapped.items.len);
            return;
        }

        if (self.ask_waiting and !self.ask_done) {
            var ask_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer ask_arena.deinit();
            const aa = ask_arena.allocator();
            const card_cols = @max(@as(usize, 28), @min(max_cols, 76));
            const inner_max: usize = if (card_cols > 6) card_cols - 4 else max_cols;
            var q_lines: std.ArrayList([]const u8) = .empty;
            var raw_it = std.mem.splitScalar(u8, self.ask_question.items, '\n');
            while (raw_it.next()) |raw_ln| {
                const wrapped_ln = try terminal.wrapAnsiAlloc(aa, raw_ln, inner_max);
                var w_it = std.mem.splitScalar(u8, wrapped_ln, '\n');
                while (w_it.next()) |seg| {
                    try q_lines.append(aa, seg);
                }
            }
            const footer = if (self.ask_typing_other)
                (if (self.ask_options.items.len > 0) "Enter submit · Esc back to options · Ctrl-U clear · Ctrl-W del word" else "Enter submit · Esc cancel · Ctrl-U clear · Ctrl-W del word")
            else if (self.ask_allow_other)
                "↑↓ move · Enter select · 1-9 quick pick · 0 custom · Esc cancel"
            else
                "↑↓ move · Enter select · 1-9 quick pick · Esc cancel";
            const card_lines = try renderFramedPromptCardAlloc(aa, self.th, max_cols, .{
                .title = if (self.ask_title.len > 0) self.ask_title else if (self.ask_is_permission) "! External Path Access" else "? Question",
                .is_permission = self.ask_is_permission,
                .body_lines = q_lines.items,
                .options = self.ask_options.items,
                .selected = self.ask_selected,
                .show_other = self.ask_allow_other and self.ask_options.items.len > 0,
                .typing_other = self.ask_typing_other,
                .input_text = self.ask_input.items,
                .input_cursor = self.ask_cursor,
                .footer = footer,
            });
            if (!self.ask_typing_other) self.modal_option_start = firstCardOptionRow(q_lines.items.len);
            if (self.conversation_view) |view| {
                try renderFullscreenConversation(self.allocator, self.io, self.output, self.painter.?, view, editor, "", card_lines, &.{}, active_footer, &.{}, self.th, null, null, .bottom_sheet, &.{});
            } else {
                const frame = try std.mem.join(aa, "\r\n", card_lines);
                try self.updateOverlayLocked(frame, card_lines.len - 1, cols);
            }
            return;
        }

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const popup_lines = if (popup.isOpen()) try popup.renderLinesAlloc(scratch.allocator(), self.th, cols) else &.{};
        const previews = try pendingPreviews(scratch.allocator(), submit, followups);
        if (self.conversation_view) |view| {
            const tasks = if (submit.task_items) |items| try items(submit.context, scratch.allocator()) else &.{};
            try renderFullscreenConversation(self.allocator, self.io, self.output, self.painter.?, view, editor, loader_line, &.{}, popup_lines, active_footer, previews, self.th, null, null, .centered, tasks);
            return;
        }
        const rendered = try renderLiveOverlayFrameWithChrome(
            self.allocator,
            editor,
            previews,
            cols,
            self.color,
            self.th,
            loader_line,
            if (footer_lines) |*lines| lines else &.{},
            popup_lines,
        );
        defer self.allocator.free(rendered.bytes);
        try self.updateOverlayLocked(rendered.bytes, rendered.cursor_row, cols);
    }

    pub fn updateOverlay(self: *LiveScreen, new_bytes: []const u8, new_cursor_row: usize, cols: usize) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.updateOverlayLocked(new_bytes, new_cursor_row, cols);
    }

    pub fn updateOverlayLocked(self: *LiveScreen, new_bytes: []const u8, new_cursor_row: usize, cols: usize) !void {
        if (self.overlay_active and cols == self.overlay_cols and new_cursor_row == self.overlay_cursor_row and std.mem.eql(u8, self.overlay_bytes.items, new_bytes)) {
            return;
        }

        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(self.allocator);
        if (self.color) try frame.appendSlice(self.allocator, renderer.sync_begin);

        if (self.overlay_active) {
            if (new_bytes.len == 0) {
                const p_rows = if (self.pending_line.items.len > 0) pendingLineRows(self.pending_line.items, self.overlay_cols) else 0;
                const move_up = self.overlay_cursor_row + (if (self.pending_line.items.len > 0) 1 + p_rows else 0);
                if (move_up > 0) try frame.print(self.allocator, "\x1b[{d}A", .{move_up});
                try frame.appendSlice(self.allocator, "\r\x1b[J");
                if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, self.pending_line.items);
                self.overlay_active = false;
            } else if (cols != self.overlay_cols) {
                try frame.appendSlice(self.allocator, "\r\n");
                self.pending_line.clearRetainingCapacity();
                try frame.appendSlice(self.allocator, new_bytes);
                self.overlay_active = true;
            } else {
                if (self.overlay_cursor_row > 0) try frame.print(self.allocator, "\x1b[{d}A", .{self.overlay_cursor_row});
                try frame.appendSlice(self.allocator, "\r\x1b[J");
                try frame.appendSlice(self.allocator, new_bytes);
                self.overlay_active = true;
            }
        } else if (new_bytes.len > 0) {
            if (self.pending_line.items.len > 0) try frame.appendSlice(self.allocator, "\r\n");
            try frame.appendSlice(self.allocator, new_bytes);
            self.overlay_active = true;
        }

        self.overlay_bytes.clearRetainingCapacity();
        try self.overlay_bytes.appendSlice(self.allocator, new_bytes);
        self.overlay_cursor_row = new_cursor_row;
        self.overlay_cols = cols;

        if (frame.items.len > 0) {
            if (self.color) try frame.appendSlice(self.allocator, renderer.sync_end);
            try self.output.writeStreamingAll(self.io, frame.items);
        }
    }

    pub fn writeToolTextErased(context: *anyopaque, text: []const u8, id: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolText(text, id);
        self.notifyLocked();
    }

    pub fn writeToolBodyErased(context: *anyopaque, text: []const u8, id: []const u8, preview_rows: usize) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolBodyFolded(text, id, preview_rows, false);
        self.notifyLocked();
    }

    pub fn writeToolDiffErased(context: *anyopaque, text: []const u8, id: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolDiff(text, id);
        self.notifyLocked();
    }

    pub fn setToolsExpanded(self: *LiveScreen, expanded: bool) void {
        const view = self.conversation_view orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        view.setToolsExpanded(expanded);
    }

    pub fn clearOverlay(self: *LiveScreen) !void {
        try self.updateOverlay(&.{}, 0, self.overlay_cols);
    }
};

fn updatePendingLine(pending: *std.ArrayList(u8), a: std.mem.Allocator, chunk: []const u8) !void {
    if (chunk.len == 0) return;
    if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |nl| {
        pending.clearRetainingCapacity();
        const tail = chunk[nl + 1 ..];
        if (tail.len <= LiveScreen.max_pending_line_bytes) try pending.appendSlice(a, tail);
        return;
    }
    if (pending.items.len + chunk.len > LiveScreen.max_pending_line_bytes) {
        pending.clearRetainingCapacity();
        return;
    }
    try pending.appendSlice(a, chunk);
}
