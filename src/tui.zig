//! Regular terminal UI with Zig-native raw-mode line editing, UTF-8 cursor
//! navigation, in-session history, multi-line input, and /command / @path Tab
//! completion. Preserves terminal scrollback (never enters alternate screen)
//! and restores termios attributes before every command turn or exit.
const std = @import("std");
const agent = @import("agent");
pub const program_status = @import("tui/program_status.zig");
pub const approval_util = @import("tui/approval.zig");
pub const commands_util = @import("tui/commands.zig");
const fullscreen_render = @import("tui/fullscreen_render.zig");
const pickers = @import("tui/pickers.zig");
pub const terminal = @import("tui/terminal.zig");
pub const theme = @import("tui/theme.zig");
pub const renderer = @import("tui/renderer.zig");
pub const components = struct {
    pub const text_selection = @import("tui/text_selection.zig");
    pub const markdown = @import("tui/components/markdown.zig");
    pub const diff_view = @import("tui/components/diff_view.zig");
    pub const message = @import("tui/components/message.zig");
    pub const tool_card = @import("tui/components/tool_card.zig");
    pub const chrome = @import("tui/components/chrome.zig");
    pub const select_list = @import("tui/components/select_list.zig");
    pub const dialog = @import("tui/components/dialog.zig");
    pub const autocomplete = @import("tui/components/autocomplete.zig");
    pub const search = @import("tui/components/search.zig");
    pub const conversation_view = @import("tui/components/conversation_view.zig");
};

const DialogKind = enum { help, hotkeys };

/// Terminal output for the prompt loop. In fullscreen mode every direct write
/// invalidates the retained row diff first, because the renderer can no longer
/// assume the screen still matches its last painted frame.
const ScreenIo = struct {
    io: std.Io,
    file: std.Io.File,
    painter: ?*renderer.FullscreenRenderer = null,

    fn invalidate(self: ScreenIo) void {
        if (self.painter) |painter| painter.invalidate();
    }

    fn write(self: ScreenIo, bytes: []const u8) !void {
        self.invalidate();
        try self.file.writeStreamingAll(self.io, bytes);
    }

    fn eraseSubmittedPromptLine(self: ScreenIo) !void {
        if (self.painter != null) return;
        try self.write("\x1b[1A\r\x1b[J");
    }

    fn writeStderr(self: ScreenIo, bytes: []const u8) !void {
        self.invalidate();
        try std.Io.File.stderr().writeStreamingAll(self.io, bytes);
    }
};

const InputQueue = terminal.InputQueue;
const mouse = @import("tui/mouse.zig");
const pending_message = @import("tui/pending_message.zig");
pub const PendingPreview = pending_message.Preview;
pub const TaskItem = @import("tui/task_drawer.zig").Item;

fn writeTuiError(io: std.Io, text: []const u8, colored: bool) !void {
    const stderr = std.Io.File.stderr();
    if (colored and (stderr.isTty(io) catch false)) {
        var styled: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&styled, "\x1b[31m{s}\x1b[0m\n", .{text});
        try stderr.writeStreamingAll(io, line);
    } else {
        try stderr.writeStreamingAll(io, text);
        try stderr.writeStreamingAll(io, "\n");
    }
}

fn writeConversationText(io: std.Io, output: std.Io.File, view: ?*ConversationView, text: []const u8) !void {
    if (view) |conversation| return conversation.appendText(text);
    try output.writeStreamingAll(io, text);
}

fn reportTurnError(io: std.Io, view: ?*ConversationView, colored: bool, err: anyerror, hint: ?[]const u8) !void {
    if (view) |conversation| {
        try conversation.appendText("\n");
        if (colored) try conversation.appendText("\x1b[31m");
        try conversation.appendText("zpi: ");
        try conversation.appendText(@errorName(err));
        if (hint) |text| {
            try conversation.appendText(" — ");
            try conversation.appendText(text);
        }
        if (colored) try conversation.appendText("\x1b[0m");
        try conversation.appendText("\n");
        return;
    }
    var line: [128]u8 = undefined;
    try writeTuiError(io, try std.fmt.bufPrint(&line, "zpi: {s}", .{@errorName(err)}), colored);
    if (hint) |text| try writeTuiError(io, text, colored);
}

test {
    _ = mouse;
    _ = components.text_selection;
}

const fullscreenChromeLayout = fullscreen_render.fullscreenChromeLayout;
const topVisibleLineId = fullscreen_render.topVisibleLineId;
const renderFullscreenConversation = fullscreen_render.renderFullscreenConversation;
const copiedNoticeRow = fullscreen_render.copiedNoticeRow;
const appendPinnedUserRow = fullscreen_render.appendPinnedUserRow;
const appendFullscreenRow = fullscreen_render.appendFullscreenRow;
const appendToolPanelRow = fullscreen_render.appendToolPanelRow;

fn mouseMatchesFrame(view: *const ConversationView, current: std.posix.winsize, event: mouse.Event) bool {
    return current.row == view.frame_size.row and current.col == view.frame_size.col and
        event.row <= current.row and event.col <= current.col;
}

fn placePromptCursor(editor: *EditorState, view: *ConversationView, size: std.posix.winsize, event: mouse.Event) !bool {
    if (event.kind != .left or !mouseMatchesFrame(view, size, event)) return false;
    const row = view.prompt_frame.rowAt(event.row) orelse return false;
    const width = @as(usize, size.col) -| 1;
    const display = try editor.displayText(width);
    defer display.deinit(editor.allocator);
    if (!std.mem.eql(u8, display.text, view.prompt_frame.text.items)) return false;
    const offset = row.offsetAt(display.text, width, event.col -| 1);
    editor.cursor = display.sourceOffset(offset);
    editor.resetCompletionTrack();
    view.clearMouseGesture();
    view.clearCopiedNotice();
    return true;
}

fn handleDrawerMouse(view: *ConversationView, painter: *const renderer.FullscreenRenderer, size: std.posix.winsize, event: mouse.Event) bool {
    if (painter.needsFullPaint() or !mouseMatchesFrame(view, size, event)) {
        view.tasks.drag_bottom = null;
        return false;
    }
    if (!view.tasks.handleMouse(event)) return false;
    view.clearMouseGesture();
    return true;
}

const TranscriptMouse = union(enum) { other, handled, copy: []u8 };

/// Handle scrollbar and selection gestures against the last painted frame.
/// Return owned bytes so the caller can copy outside the live screen mutex.
fn handleTranscriptMouse(view: *ConversationView, painter: *renderer.FullscreenRenderer, size: std.posix.winsize, event: mouse.Event, allocator: std.mem.Allocator) !TranscriptMouse {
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
    const point: components.text_selection.Point = .{ .row = event.row, .col = event.col };
    switch (event.kind) {
        .left => {
            view.clearCopiedNotice();
            if (event.row == 0 or event.row > view.hit_rows.items.len) return .other;
            view.mouse_gesture = null;
            const hit = view.hit_rows.items[event.row - 1] orelse return .other;
            const on_text = hit.selectable and event.col > hit.prefix and event.col <= hit.width;
            if (!on_text and view.toolAtRow(event.row) == null) return .other;
            view.mouse_gesture = .{ .anchor = point, .focus = point, .selectable = on_text };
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
            } else if (gesture.range()) |selection| {
                if (try selection.copyAlloc(allocator, view.hit_rows.items, painter.rows.items)) |text| return .{ .copy = text };
            }
        },
        .wheel_up, .wheel_down => return .other,
        .ignored => {},
    }
    return .handled;
}

fn copyTextSelection(submit: Submit, screen: ScreenIo, text: []u8) !bool {
    defer submit.allocator.free(text);
    const copy = submit.copy_selection orelse {
        try screen.writeStderr("zpi: clipboard is unavailable\n");
        return false;
    };
    copy(submit.context, text) catch |err| {
        try screen.writeStderr(switch (err) {
            error.ClipboardUnavailable => "zpi: clipboard unavailable. Check pbcopy (macOS) or wl-copy / xclip (Linux).\n",
            error.ClipboardTimeout => "zpi: clipboard helper timed out\n",
            error.InvalidClipboardPayload => "zpi: selected text is too large or is not valid UTF-8\n",
            else => "zpi: failed to copy selection to clipboard\n",
        });
        return false;
    };
    return true;
}

/// Return whether canceling a gesture requires repainting its highlight.
fn cancelTranscriptGesture(view: ?*ConversationView) bool {
    const conversation = view orelse return false;
    if (conversation.mouse_gesture == null) return false;
    conversation.clearMouseGesture();
    return true;
}

fn navigateWithMouse(view: *ConversationView, event: mouse.Event) bool {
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

const enterRawMode = terminal.enterRawMode;
const terminalSize = terminal.terminalSize;
const terminalColumns = terminal.terminalColumns;
const appendSafeTerminalBytes = terminal.appendSafeTerminalBytes;
const utf8Columns = terminal.utf8Columns;
const codepointWidth = terminal.codepointWidth;
const advanceByColumns = terminal.advanceByColumns;
const computeLayout = terminal.computeLayout;
const pendingLineRows = terminal.pendingLineRows;
const appendSanitizedText = terminal.appendSanitizedText;
const appendTreeText = terminal.appendClippedText;
pub const ConversationView = components.conversation_view.ConversationView;

test {
    _ = components.conversation_view;
}
pub const writeText = terminal.writeSafeText;

pub const max_prompt_bytes: usize = 64 * 1024;
const max_history_entries: usize = 200;
const max_queued_followups: usize = 32;

fn isBangMode(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "!");
}

pub const InteractiveShellCheck = struct {
    interactive: bool,
    exec_cmd: []const u8,
};

/// Detects commands that require direct access to the user's controlling TTY
/// (such as `sudo` password/Touch ID prompts, `ssh`, editors, or explicit `!tty <cmd>`).
pub fn detectInteractiveTtyShell(command: []const u8) InteractiveShellCheck {
    const trimmed = std.mem.trim(u8, command, " \t");
    if (std.mem.startsWith(u8, trimmed, "tty ")) {
        const rest = std.mem.trim(u8, trimmed["tty ".len..], " \t");
        if (rest.len > 0) return .{ .interactive = true, .exec_cmd = rest };
    }
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    var first_cmd: []const u8 = "";
    while (it.next()) |tok| {
        // Skip leading POSIX env assignments like `FOO=bar sudo ...`.
        if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
            if (eq > 0 and !std.mem.startsWith(u8, tok, "-")) continue;
        }
        first_cmd = tok;
        break;
    }
    if (first_cmd.len == 0) return .{ .interactive = false, .exec_cmd = trimmed };
    const base = std.fs.path.basename(first_cmd);
    const tty_cmds = [_][]const u8{ "sudo", "doas", "su", "ssh", "vim", "nvim", "vi", "nano", "less", "man", "top", "htop", "btop", "lazygit" };
    for (tty_cmds) |name| {
        if (std.mem.eql(u8, base, name)) return .{ .interactive = true, .exec_cmd = trimmed };
    }
    return .{ .interactive = false, .exec_cmd = trimmed };
}

pub const AskPrompt = struct {
    title: ?[]const u8 = null,
    question: []const u8,
    options: []const []const u8 = &.{},
    allow_other: bool = true,
    is_permission: bool = false,
};

pub const LiveWriter = struct {
    context: *anyopaque,
    write_segment: *const fn (*anyopaque, []const u8, []const u8, []const u8) anyerror!void,
    write_markdown: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    write_thinking: ?*const fn (*anyopaque, []const u8, bool) anyerror!void = null,
    finish_markdown: ?*const fn (*anyopaque) anyerror!void = null,
    set_phase: ?*const fn (*anyopaque, components.chrome.Phase, []const u8) void = null,
    set_progress: ?*const fn (*anyopaque, ?u8, []const u8) void = null,
    write_tool_text: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    update_tool_header: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    write_tool_body: ?*const fn (*anyopaque, []const u8, []const u8, usize) anyerror!void = null,
    write_tool_diff: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
    write_notice: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    approve_once: ?*const fn (*anyopaque, agent.security.Request, ?agent.model.Cancel) anyerror!agent.security.ApprovalOutcome = null,
    ask_user: ?*const fn (*anyopaque, AskPrompt, std.mem.Allocator, ?agent.model.Cancel) anyerror!?[]u8 = null,
};

pub const TreeItem = struct {
    id: []const u8,
    role: []const u8,
    preview: []const u8,
    depth: usize,
    is_user_message: bool = false,
    parent_id: ?[]const u8 = null,
    full_text: []const u8 = "",
};

pub const TreeSource = struct {
    context: *const anyopaque,
    len: usize,
    active: ?usize,
    item: *const fn (*const anyopaque, usize) TreeItem,
};

pub const ModelItem = struct {
    ref: []const u8,
    api: []const u8,
    is_active: bool = false,
};

pub const ModelSource = struct {
    context: *anyopaque,
    len: usize,
    active: ?usize,
    item: *const fn (*anyopaque, usize) ModelItem,
    deinit: *const fn (*anyopaque) void,
};

pub const SessionItem = struct {
    path: []const u8,
    label: []const u8,
    preview: []const u8,
    is_active: bool = false,
};

pub const SessionSource = struct {
    context: *anyopaque,
    len: usize,
    active: ?usize,
    item: *const fn (*anyopaque, usize) SessionItem,
    deinit: *const fn (*anyopaque) void,
};

const TreeSelection = struct {
    id: []const u8,
    summarize: bool = false,
    prefill: ?[]const u8 = null,
    branch_to_parent: bool = false,
};

pub const BgNotification = struct {
    task_name: []u8,
    status: []const u8,
    text: []u8,
    trigger: bool,
};

pub const StartupInfo = struct {
    version: []const u8 = "",
    skills: []const []const u8 = &.{},
    templates: []const []const u8 = &.{},
    plugins: []const []const u8 = &.{},
    extensions: []const []const u8 = &.{},
    mcp_servers: []const []const u8 = &.{},
    tools: []const []const u8 = &.{},
    sandbox_summary: []const u8 = "",
    sandbox_degraded: bool = false,
    untrusted_project_context_count: usize = 0,
    whats_new_markdown: []const u8 = "",
    whats_new_from: []const u8 = "",
};

pub const Submit = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, []const u8) anyerror!void,
    new_session: ?*const fn (*anyopaque) anyerror!void = null,
    session_info: ?*const fn (*anyopaque) anyerror!void = null,
    cost_info: ?*const fn (*anyopaque) anyerror!void = null,
    context_info: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    auth_info: ?*const fn (*anyopaque) anyerror!void = null,
    security_info: ?*const fn (*anyopaque) anyerror!void = null,
    /// The clipboard callback transfers ownership of image.bytes to the TUI.
    paste_image: ?*const fn (*anyopaque) anyerror!agent.model.Image = null,
    run_with_images: ?*const fn (*anyopaque, []const u8, []const agent.model.Image) anyerror!void = null,
    auth_login: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    auth_logout: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    copy_last_reply: ?*const fn (*anyopaque) anyerror!void = null,
    copy_selection: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    render_initial_history: ?*const fn (*anyopaque) anyerror!bool = null,
    render_fullscreen_history: ?*const fn (*anyopaque, *ConversationView) anyerror!bool = null,
    jobs_info: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    detach_bash: ?*const fn (*anyopaque) bool = null,
    set_theme: ?*const fn (*anyopaque, theme.Preset, bool) anyerror!?[]u8 = null,
    rename_session: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    plugins_info: ?*const fn (*anyopaque) anyerror!void = null,
    mcp_info: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    sandbox_cmd: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    full_access_cmd: ?*const fn (*anyopaque) anyerror!void = null,
    settings_info: ?*const fn (*anyopaque) anyerror!void = null,
    goal_info: ?*const fn (*anyopaque) anyerror!void = null,
    rewind: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    plan_cmd: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    todo_cmd: ?*const fn (*anyopaque) anyerror!void = null,
    /// Returns a snapshot owned by the supplied frame arena.
    task_items: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]const TaskItem = null,
    diff_cmd: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    export_cmd: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    history_cmd: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    cancel: ?agent.model.Cancel = null,
    reset_cancel: ?*const fn (*anyopaque) void = null,
    trigger_cancel: ?*const fn (*anyopaque) void = null,
    set_live_writer: ?*const fn (*anyopaque, ?LiveWriter) void = null,
    conversation_view: ?*ConversationView = null,
    allocator: std.mem.Allocator = std.heap.page_allocator,
    fullscreen: bool = false,
    transcript_max_lines: usize = ConversationView.default_max_lines,
    render_saved_session_on_exit: ?*const fn (*anyopaque) anyerror!void = null,
    cwd: ?[]const u8 = null,
    commands: []const []const u8 = &.{},
    compact: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    tree: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    tree_source: ?*const fn (*anyopaque) TreeSource = null,
    switch_model: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    apply_pending_model: ?*const fn (*anyopaque) void = null,
    model_source: ?*const fn (*anyopaque) anyerror!?ModelSource = null,
    set_thinking: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    cycle_thinking: ?*const fn (*anyopaque) anyerror!void = null,
    resume_session: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    session_source: ?*const fn (*anyopaque) anyerror!?SessionSource = null,
    status_info: ?*const fn (*anyopaque) components.chrome.FooterInfo = null,
    error_hint: ?*const fn (anyerror) ?[]const u8 = null,
    toggle_expand: ?*const fn (*anyopaque) bool = null,
    tool_outputs_expanded: bool = false,
    thinking_expanded: ?bool = null,
    run_user_shell: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, ?agent.model.Cancel) anyerror!agent.ToolResult = null,
    run_plugin_command: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, ?agent.model.Cancel) anyerror!agent.ToolResult = null,
    plugin_epoch: ?*const fn (*anyopaque) u64 = null,
    show_plugin_command: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    record_user_shell: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    push_steering: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    write_notice: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    turn_active: ?*const fn (*anyopaque) bool = null,
    set_turn_active: ?*const fn (*anyopaque, bool) void = null,
    drain_steering: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![][]u8 = null,
    steering_previews: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]const PendingPreview = null,
    take_steering: ?*const fn (*anyopaque, u64, usize, std.mem.Allocator) anyerror!?[]u8 = null,
    bg_wake: ?agent.model.Cancel = null,
    reset_bg_wake: ?*const fn (*anyopaque) void = null,
    pop_bg_notifications: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]BgNotification = null,
    color_mode: ?theme.ColorMode = null,
    theme_preset: theme.Preset = .amber,
    block_renderer: ?components.markdown.BlockRenderer = null,
    quiet_startup: bool = false,
    startup_info: StartupInfo = .{},
    changelog_markdown: []const u8 = "",
    status_transport: program_status.Transport = .disabled,

    fn hintFor(self: Submit, err: anyerror) ?[]const u8 {
        return if (self.error_hint) |hint| hint(err) else null;
    }
};

fn copyLastReply(submit: Submit, screen: ScreenIo) !void {
    const copy_reply = submit.copy_last_reply orelse return screen.writeStderr("zpi: clipboard is unavailable\n");
    copy_reply(submit.context) catch |err| return screen.writeStderr(switch (err) {
        error.NoAssistantReply => "zpi: no assistant reply to copy yet\n",
        error.ClipboardUnavailable => "zpi: clipboard unavailable. Check pbcopy (macOS) or install wl-copy / xclip and check your display session (Linux).\n",
        error.ClipboardTimeout => "zpi: clipboard helper timed out. Check your display session and try again.\n",
        error.InvalidClipboardPayload => "zpi: reply is too large or is not valid UTF-8\n",
        else => "zpi: copy failed. Check your clipboard helper and display session.\n",
    });
    try screen.writeStderr("Copied last assistant reply to clipboard.\n");
}

const History = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList([]u8) = .empty,

    fn deinit(self: *History) void {
        for (self.items.items) |entry| self.allocator.free(entry);
        self.items.deinit(self.allocator);
    }

    fn push(self: *History, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.items.items.len > 0 and std.mem.eql(u8, self.items.items[self.items.items.len - 1], text)) return;
        if (self.items.items.len >= max_history_entries) {
            self.allocator.free(self.items.orderedRemove(0));
        }
        try self.items.append(self.allocator, try self.allocator.dupe(u8, text));
    }
};

fn containsToolName(items: []const []const u8, target: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}

fn writeStartupSection(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    th: theme.Theme,
    title: []const u8,
    items: []const []const u8,
    max_cols: usize,
) !usize {
    if (items.len == 0) return 0;
    var hdr_buf: [64]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "[{s}]", .{title}) catch title;
    try th.paint(out, a, theme.Theme.accent, hdr);
    try out.append(a, '\n');

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    try joined.appendSlice(a, "  ");
    for (items, 0..) |item, idx| {
        if (idx > 0) try joined.appendSlice(a, ", ");
        try joined.appendSlice(a, item);
    }
    const wrapped = try terminal.wrapAnsiAlloc(a, joined.items, max_cols);
    defer a.free(wrapped);
    var row_count: usize = 1;
    var lines_it = std.mem.splitScalar(u8, wrapped, '\n');
    while (lines_it.next()) |line| {
        try th.paint(out, a, theme.Theme.muted, line);
        try out.append(a, '\n');
        row_count += 1;
    }
    try out.append(a, '\n');
    return row_count + 1;
}

fn renderStartupBanner(io: std.Io, output: std.Io.File, submit: Submit, th: theme.Theme, view: ?*ConversationView) !usize {
    const a = submit.allocator;
    const sz = terminalSize(output);
    const max_cols = @max(@as(usize, 24), @as(usize, sz.col) -| 1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var lines: usize = 0;

    try out.append(a, '\n');
    lines += 1;

    const logo = [_][]const u8{
        "▀▀▀▀▀█  █████▄  ▀█▀",
        "   ▄█▀  ██  ██   █ ",
        " ▄█▀    █████▀   █ ",
        "█▄▄▄▄▄  ██      ▄█▄",
    };
    const logo_width = 19;
    if (sz.col > logo_width and sz.row >= 20) {
        for (logo) |row| {
            try th.paint(&out, a, theme.Theme.accent, row);
            try out.append(a, '\n');
        }
        lines += logo.len;
    }

    try th.appendOpen(&out, a, theme.Theme.accent);
    try out.appendSlice(a, "zpi");
    try th.appendClose(&out, a);
    if (submit.startup_info.version.len > 0) {
        var ver_buf: [64]u8 = undefined;
        const ver_str = std.fmt.bufPrint(&ver_buf, " v{s}", .{submit.startup_info.version}) catch submit.startup_info.version;
        try th.paint(&out, a, theme.Theme.muted, ver_str);
    }
    try out.append(a, '\n');
    lines += 1;

    const hints = "Ctrl-C interrupt · Ctrl-D exits · / commands · @ files · Shift+Tab thinking · Ctrl-O expand · /help · /hotkeys";
    const wrapped_hints = try terminal.wrapAnsiAlloc(a, hints, max_cols);
    defer a.free(wrapped_hints);
    var hints_it = std.mem.splitScalar(u8, wrapped_hints, '\n');
    while (hints_it.next()) |hline| {
        try th.paint(&out, a, theme.Theme.muted, hline);
        try out.append(a, '\n');
        lines += 1;
    }
    try out.append(a, '\n');
    lines += 1;

    lines += try writeStartupSection(&out, a, th, "Skills", submit.startup_info.skills, max_cols);
    lines += try writeStartupSection(&out, a, th, "Prompts", submit.startup_info.templates, max_cols);
    lines += try writeStartupSection(&out, a, th, "Plugins", submit.startup_info.plugins, max_cols);
    lines += try writeStartupSection(&out, a, th, "Extensions", submit.startup_info.extensions, max_cols);
    lines += try writeStartupSection(&out, a, th, "MCP", submit.startup_info.mcp_servers, max_cols);
    lines += try writeStartupSection(&out, a, th, "Tools", submit.startup_info.tools, max_cols);
    if (submit.startup_info.tools.len > 0 and !containsToolName(submit.startup_info.tools, "subagent")) {
        const wrapped_sub = try terminal.wrapAnsiAlloc(a, "  subagent: disabled (re-enable with --tools +subagent)", max_cols);
        defer a.free(wrapped_sub);
        var sub_it = std.mem.splitScalar(u8, wrapped_sub, '\n');
        while (sub_it.next()) |sline| {
            try th.paint(&out, a, theme.Theme.muted, sline);
            try out.append(a, '\n');
            lines += 1;
        }
        try out.append(a, '\n');
        lines += 1;
    }
    if (submit.startup_info.sandbox_degraded) {
        const warn_msg = "[!] Sandbox unavailable on this host — running UNCONFINED (install bwrap on Linux or pass --require-sandbox to fail closed)";
        const wrapped_sb = try terminal.wrapAnsiAlloc(a, warn_msg, max_cols);
        defer a.free(wrapped_sb);
        var sb_it = std.mem.splitScalar(u8, wrapped_sb, '\n');
        while (sb_it.next()) |sline| {
            try th.paint(&out, a, theme.Theme.warn, sline);
            try out.append(a, '\n');
            lines += 1;
        }
        try out.append(a, '\n');
        lines += 1;
    } else if (submit.startup_info.sandbox_summary.len > 0) {
        var sb_buf: [160]u8 = undefined;
        const sb_line = std.fmt.bufPrint(&sb_buf, "  sandbox: {s}", .{submit.startup_info.sandbox_summary}) catch submit.startup_info.sandbox_summary;
        const wrapped_sb = try terminal.wrapAnsiAlloc(a, sb_line, max_cols);
        defer a.free(wrapped_sb);
        var sb_it = std.mem.splitScalar(u8, wrapped_sb, '\n');
        while (sb_it.next()) |sline| {
            try th.paint(&out, a, theme.Theme.muted, sline);
            try out.append(a, '\n');
            lines += 1;
        }
        try out.append(a, '\n');
        lines += 1;
    }
    if (submit.startup_info.untrusted_project_context_count > 0) {
        var ctx_buf: [160]u8 = undefined;
        const ctx_msg = std.fmt.bufPrint(&ctx_buf, "[Context] detected {d} project context file(s) (AGENTS.md/CLAUDE.md) — run /context trust to load", .{submit.startup_info.untrusted_project_context_count}) catch "[Context] detected project context file(s) — run /context trust to load";
        const wrapped_ctx = try terminal.wrapAnsiAlloc(a, ctx_msg, max_cols);
        defer a.free(wrapped_ctx);
        var ctx_it = std.mem.splitScalar(u8, wrapped_ctx, '\n');
        while (ctx_it.next()) |cline| {
            try th.paint(&out, a, theme.Theme.muted, cline);
            try out.append(a, '\n');
            lines += 1;
        }
        try out.append(a, '\n');
        lines += 1;
    }

    if (view) |conversation| {
        try conversation.appendText(out.items);
    } else {
        try output.writeStreamingAll(io, out.items);
    }
    return lines;
}

fn renderChangelogBlock(
    io: std.Io,
    output: std.Io.File,
    a: std.mem.Allocator,
    th: theme.Theme,
    view: ?*ConversationView,
    heading: ?[]const u8,
    markdown_text: []const u8,
) !usize {
    if (markdown_text.len == 0) return 0;
    const sz = terminalSize(output);
    const max_cols = @max(@as(usize, 24), @as(usize, sz.col) -| 2);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var lines: usize = 0;

    const rule_len = @min(max_cols, 60);
    try th.appendOpen(&out, a, theme.Theme.border);
    var r: usize = 0;
    while (r < rule_len) : (r += 1) try out.appendSlice(a, "─");
    try th.appendClose(&out, a);
    try out.append(a, '\n');
    lines += 1;

    if (heading) |hdr| {
        try th.paint(&out, a, theme.Theme.accent, hdr);
        try out.appendSlice(a, "\n\n");
        lines += 2;
    }

    var md: components.markdown.MarkdownStyler = .{};
    var it = std.mem.splitScalar(u8, markdown_text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (try md.pushLine(a, th, line, max_cols, true)) |styled| {
            defer a.free(styled);
            try out.appendSlice(a, styled);
            try out.append(a, '\n');
            lines += std.mem.countScalar(u8, styled, '\n') + 1;
        }
    }
    if (try md.finish(a, th, max_cols, true)) |tail| {
        defer a.free(tail);
        try out.appendSlice(a, tail);
        try out.append(a, '\n');
        lines += std.mem.countScalar(u8, tail, '\n') + 1;
    }

    try th.appendOpen(&out, a, theme.Theme.border);
    r = 0;
    while (r < rule_len) : (r += 1) try out.appendSlice(a, "─");
    try th.appendClose(&out, a);
    try out.appendSlice(a, "\n\n");
    lines += 2;

    if (view) |conversation| {
        try conversation.appendText(out.items);
    } else {
        try output.writeStreamingAll(io, out.items);
    }
    return lines;
}

fn runLocalCommand(io: std.Io, input_fd: std.posix.fd_t, queue: *InputQueue, submit: Submit, allocator: std.mem.Allocator, plugin_name: ?[]const u8, command: []const u8) !agent.ToolResult {
    const original = try enterRawMode(input_fd);
    defer terminal.setTermiosNow(input_fd, original) catch {};
    var done = try agent.model.Interrupt.init();
    defer done.deinit(io);
    const Worker = struct {
        submit: Submit,
        allocator: std.mem.Allocator,
        command: []const u8,
        plugin_name: ?[]const u8,
        done: *agent.model.Interrupt,
        result: anyerror!agent.ToolResult = error.Canceled,

        fn run(self: *@This()) void {
            self.result = if (self.plugin_name) |name|
                self.submit.run_plugin_command.?(self.submit.context, self.allocator, name, self.command, self.submit.cancel)
            else
                self.submit.run_user_shell.?(self.submit.context, self.allocator, self.command, self.submit.cancel);
            self.done.trigger();
        }
    };
    var worker: Worker = .{ .submit = submit, .allocator = allocator, .command = command, .plugin_name = plugin_name, .done = &done };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    errdefer {
        if (submit.trigger_cancel) |trigger| trigger(submit.context);
        thread.join();
    }
    const wake = done.cancel();
    while (!done.isCanceled()) {
        const key = try queue.readByteWithWake(input_fd, wake, 100);
        if (done.isCanceled()) break;
        if (queue.eof or key == 0x03 or key == 0x1b) {
            if (submit.trigger_cancel) |trigger| trigger(submit.context);
        }
    }
    thread.join();
    return worker.result;
}

pub fn run(io: std.Io, options: Submit) !void {
    var submit = options;
    const input = std.Io.File.stdin();
    const output = std.Io.File.stdout();
    if (!try input.isTty(io) or !try output.isTty(io)) return error.InteractiveTtyRequired;
    const color = try output.supportsAnsiEscapeCodes(io);
    var th = theme.Theme.initWithPreset(submit.color_mode orelse if (color) .ansi16 else .none, submit.theme_preset);
    const use_sgr = color and th.mode != .none;
    if (!color or submit.set_live_writer == null) submit.fullscreen = false;
    var fullscreen_view = ConversationView.init(submit.allocator);
    defer fullscreen_view.deinit();
    fullscreen_view.setMaxLines(submit.transcript_max_lines);
    if (submit.fullscreen) submit.conversation_view = &fullscreen_view;
    var alternate_screen = false;
    defer if (alternate_screen) output.writeStreamingAll(io, mouse.disable ++ "\x1b[?2004l\x1b[?1049l") catch {};
    submit.status_transport.report(io, output, .idle);
    defer submit.status_transport.report(io, output, .clear);
    const project_name = titleProjectName(submit.cwd);
    reportWindowTitle(submit.status_transport, io, output, .idle, project_name);
    defer submit.status_transport.setTitle(io, output, "");
    var painter = renderer.FullscreenRenderer.init(submit.allocator, use_sgr);
    defer painter.deinit();
    if (submit.fullscreen) {
        fullscreen_view.tools_expanded = submit.tool_outputs_expanded;
        fullscreen_view.thinking_expanded = submit.thinking_expanded;
        alternate_screen = true;
        try output.writeStreamingAll(io, "\x1b[?1049h");
    }
    // In fullscreen the retained row diff owns stdout. Every direct terminal
    // write below goes through `tc` so it invalidates the retained frame first.
    const tc = ScreenIo{ .io = io, .file = output, .painter = if (submit.fullscreen) &painter else null };
    var header_lines: usize = 0;
    const had_initial_history = if (submit.fullscreen) blk: {
        if (submit.render_fullscreen_history) |render_history| break :blk try render_history(submit.context, &fullscreen_view);
        break :blk false;
    } else if (submit.render_initial_history) |render_init| try render_init(submit.context) else false;
    if (!submit.quiet_startup and !had_initial_history) {
        header_lines = try renderStartupBanner(io, output, submit, th, if (submit.fullscreen) &fullscreen_view else null);
    }
    if (!submit.quiet_startup and submit.startup_info.whats_new_markdown.len > 0) {
        var hdr_buf: [128]u8 = undefined;
        const hdr = if (submit.startup_info.whats_new_from.len > 0 and !std.mem.eql(u8, submit.startup_info.whats_new_from, "previous"))
            std.fmt.bufPrint(&hdr_buf, "What's New (v{s} -> v{s})", .{ submit.startup_info.whats_new_from, submit.startup_info.version }) catch "What's New"
        else if (submit.startup_info.version.len > 0)
            std.fmt.bufPrint(&hdr_buf, "What's New in v{s}", .{submit.startup_info.version}) catch "What's New"
        else
            "What's New";
        header_lines += try renderChangelogBlock(
            io,
            output,
            submit.allocator,
            th,
            if (submit.fullscreen) &fullscreen_view else null,
            hdr,
            submit.startup_info.whats_new_markdown,
        );
    }
    if (!submit.fullscreen and !had_initial_history and !submit.quiet_startup and th.mode != .none) {
        const sz = terminalSize(output);
        const editor_chrome_rows: usize = 6;
        if (sz.row > header_lines + editor_chrome_rows) {
            const pad = @min(@as(usize, sz.row) - header_lines - editor_chrome_rows, 80);
            var pad_buf: [80]u8 = undefined;
            @memset(pad_buf[0..pad], '\n');
            try tc.write(pad_buf[0..pad]);
        }
    }

    var queue = InputQueue{};
    var history = History{ .allocator = submit.allocator };
    defer history.deinit();
    var followups: Followups = .empty;
    defer {
        for (followups.items(.text)) |item| submit.allocator.free(item);
        followups.deinit(submit.allocator);
    }
    var bg_queue: std.ArrayList([]u8) = .empty;
    defer {
        for (bg_queue.items) |item| submit.allocator.free(item);
        bg_queue.deinit(submit.allocator);
    }
    var carried_draft: ?[]u8 = null;
    defer if (carried_draft) |draft| submit.allocator.free(draft);
    var pending_dialog: ?DialogKind = null;
    // `/search` arms the next prompt read to start in transcript search mode.
    var pending_search = false;
    var pasted_images: PastedImages = .{};
    defer pasted_images.deinit(submit.allocator);

    while (true) {
        if (submit.cancel) |token| if (token.isShutdown()) return;
        pasted_images.prune(submit.allocator, carried_draft orelse "", followups.items(.text));
        if (submit.reset_cancel) |reset| reset(submit.context);
        if (followups.len == 0 and bg_queue.items.len == 0) {
            try collectBgNotifications(submit, io, tc.file, &bg_queue, false);
        }
        var is_bg_wakeup = false;
        const raw = if (followups.len > 0) blk: {
            pending_dialog = null;
            const entry = followups.get(0);
            followups.orderedRemove(0);
            const next = entry.text;
            errdefer submit.allocator.free(next);
            if (entry.plugin_epoch) |epoch| {
                if (epoch != currentPluginEpoch(submit)) {
                    try reportTurnError(io, submit.conversation_view, use_sgr, error.PluginSessionClosed, null);
                    submit.allocator.free(next);
                    continue;
                }
            }
            const command = next[0 .. std.mem.indexOfAny(u8, next, " \t\r\n") orelse next.len];
            if (components.autocomplete.isBuiltin(command) or entry.plugin_epoch != null) {
                if (!submit.fullscreen) {
                    const safe = try terminal.safeUtf8Alloc(submit.allocator, next);
                    defer submit.allocator.free(safe);
                    try tc.write(safe);
                    try tc.write("\n");
                }
            } else if (!pasted_images.containsAttachment(next)) {
                const echo = try components.message.formatUserEchoAlloc(submit.allocator, th, next, terminalColumns(tc.file));
                defer submit.allocator.free(echo);
                if (submit.conversation_view) |view| {
                    try view.appendUserMessage(next, echo, if (th.mode == .none or terminalColumns(tc.file) < 5) 0 else 1);
                    try view.appendText("\n");
                } else {
                    try tc.write(echo);
                    try tc.write("\n");
                }
            }
            break :blk next;
        } else if (bg_queue.items.len > 0) blk: {
            pending_dialog = null;
            is_bg_wakeup = true;
            break :blk bg_queue.orderedRemove(0);
        } else blk: {
            const initial = carried_draft;
            carried_draft = null;
            defer if (initial) |draft| submit.allocator.free(draft);
            const dlg = pending_dialog;
            pending_dialog = null;
            if (dlg == null and !submit.fullscreen) {
                const prompt_prefix = if (use_sgr) "\x1b[36m>\x1b[0m " else "> ";
                try tc.write(prompt_prefix);
            }
            const start_search = pending_search;
            pending_search = false;
            const res = readPromptLine(submit.allocator, io, input.handle, tc.file, &queue, &history, submit, &bg_queue, &pasted_images, use_sgr, color, th, initial, dlg, tc.painter, start_search) catch |err| switch (err) {
                error.Canceled => {
                    try tc.write("\n");
                    continue;
                },
                error.StreamTooLong => {
                    try tc.writeStderr("zpi: prompt exceeds 64 KiB; discarded\n");
                    continue;
                },
                else => return err,
            } orelse return;
            is_bg_wakeup = res.is_bg_wakeup;
            break :blk res.text;
        };
        defer submit.allocator.free(raw);
        if (submit.cancel) |token| if (token.isShutdown()) return;

        const text = std.mem.trim(u8, raw, " \t\r\n");
        if (text.len == 0) continue;
        var image_prompt = ImagePrompt{ .text = text };
        defer image_prompt.deinit(submit.allocator);
        if (!is_bg_wakeup and pasted_images.containsAttachment(text)) {
            const command = text[0 .. std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len];
            if (components.autocomplete.isBuiltin(command) or isBangMode(text) or isPluginCommand(text)) {
                try writeConversationText(io, output, submit.conversation_view, "zpi: remove image attachments before running a local command\n");
                continue;
            }
            image_prompt = pasted_images.extract(submit.allocator, text) catch |err| switch (err) {
                error.TooManyImages, error.ImageAttachmentsTooLarge => {
                    try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                    if (carried_draft == null) carried_draft = try submit.allocator.dupe(u8, text);
                    continue;
                },
                else => return err,
            };
            const display = try image_prompt.displayAlloc(submit.allocator);
            defer submit.allocator.free(display);
            const cols = terminalColumns(tc.file);
            const echo = try components.message.formatUserEchoAlloc(submit.allocator, th, display, cols);
            defer submit.allocator.free(echo);
            if (submit.conversation_view) |view| {
                try view.appendUserMessage(display, echo, if (th.mode == .none or cols < 5) 0 else 1);
                try view.appendText("\n");
            } else {
                try tc.write(echo);
                try tc.write("\n");
            }
        }
        // Bare `!` enters a visibly distinct shell-editing state; execution is
        // only triggered after the user enters a non-empty command.
        if (!is_bg_wakeup and (std.mem.eql(u8, text, "!") or std.mem.eql(u8, text, "!!"))) {
            if (carried_draft) |old| submit.allocator.free(old);
            carried_draft = try submit.allocator.dupe(u8, text);
            continue;
        }
        if (!is_bg_wakeup and isPluginCommand(text)) {
            const command = splitPluginCommand(raw);
            if (submit.run_plugin_command == null) {
                try reportTurnError(io, submit.conversation_view, use_sgr, error.UnknownPluginCommand, null);
            } else if (color and submit.set_live_writer != null and submit.show_plugin_command != null) {
                try runTurnWithLiveEditor(io, input.handle, tc.file, &queue, &history, submit, submit.show_plugin_command.?, raw, &.{}, .tool, &followups, &bg_queue, &pasted_images, &carried_draft, use_sgr, th, tc.painter);
            } else {
                var scratch = std.heap.ArenaAllocator.init(submit.allocator);
                defer scratch.deinit();
                const result = runLocalCommand(io, input.handle, &queue, submit, scratch.allocator(), command.name, command.arguments) catch |err| {
                    try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                    continue;
                };
                const safe = try terminal.safeUtf8Alloc(scratch.allocator(), result.text);
                try tc.write(safe);
                if (!std.mem.endsWith(u8, safe, "\n")) try tc.write("\n");
            }
            continue;
        }
        if (!is_bg_wakeup) {
            if (std.mem.eql(u8, text, "/new")) {
                try tc.eraseSubmittedPromptLine();
                if (submit.new_session) |new_session| {
                    new_session(submit.context) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                } else try tc.writeStderr("zpi: /new unavailable\n");
                continue;
            }
            if (std.mem.eql(u8, text, "/exit") or std.mem.eql(u8, text, "/quit")) {
                const saved_output = alternate_screen and submit.render_saved_session_on_exit != null;
                if (saved_output) {
                    try tc.write(mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
                    alternate_screen = false;
                }
                if (submit.render_saved_session_on_exit) |render| try render(submit.context);
                return;
            }
            if (image_prompt.text.len > 0) try history.push(image_prompt.text);
        }
        if (!is_bg_wakeup and isBangMode(text) and submit.run_user_shell != null) {
            const excluded = std.mem.startsWith(u8, text, "!!");
            const prefix_len: usize = if (excluded) 2 else 1;
            const command = std.mem.trim(u8, text[prefix_len..], " \t");
            if (command.len == 0) {
                try tc.write("Usage: !<command> runs with context; !!<command> runs without context (!sudo / !tty runs on host TTY).\n");
                continue;
            }
            const tty_check = detectInteractiveTtyShell(command);
            const is_secure = if (submit.status_info) |gi| gi(submit.context).secure_mode else false;
            if (tty_check.interactive and !is_secure) {
                var shell_prompt: std.ArrayList(u8) = .empty;
                defer shell_prompt.deinit(submit.allocator);
                try shell_prompt.appendSlice(submit.allocator, if (excluded) "!! " else "! ");
                try shell_prompt.appendSlice(submit.allocator, command);
                const panel = try components.message.formatUserEchoAlloc(submit.allocator, th, shell_prompt.items, terminalColumns(tc.file));
                defer submit.allocator.free(panel);
                const view = submit.conversation_view;
                if (view) |conversation| {
                    try conversation.appendUserMessage(shell_prompt.items, panel, if (th.mode == .none or terminalColumns(tc.file) < 5) 0 else 1);
                } else try writeConversationText(tc.io, tc.file, view, panel);
                try writeConversationText(tc.io, tc.file, view, "\n");

                if (alternate_screen) {
                    try output.writeStreamingAll(io, mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
                    painter.invalidate();
                }
                const header = try std.fmt.allocPrint(submit.allocator, "\r\n[zpi interactive shell] $ {s}\r\n", .{tty_check.exec_cmd});
                defer submit.allocator.free(header);
                try output.writeStreamingAll(io, header);

                var exit_code: ?u32 = null;
                var spawn_failed = false;
                if (std.process.spawn(io, .{
                    .argv = &.{ "/bin/sh", "-c", tty_check.exec_cmd },
                    .cwd = if (submit.cwd) |c| .{ .path = c } else .inherit,
                    .stdin = .inherit,
                    .stdout = .inherit,
                    .stderr = .inherit,
                })) |child_val| {
                    var child = child_val;
                    const term = child.wait(io) catch |err| blk: {
                        var err_buf: [128]u8 = undefined;
                        const emsg = std.fmt.bufPrint(&err_buf, "\r\n[zpi] wait failed: {s}\r\n", .{@errorName(err)}) catch "\r\n[zpi] wait failed\r\n";
                        output.writeStreamingAll(io, emsg) catch {};
                        spawn_failed = true;
                        break :blk std.process.Child.Term{ .unknown = 1 };
                    };
                    if (!spawn_failed) {
                        exit_code = switch (term) {
                            .exited => |code| code,
                            .signal => |sig| 128 + @as(u32, @intCast(@backingInt(sig))),
                            .stopped, .unknown => null,
                        };
                    }
                } else |err| {
                    spawn_failed = true;
                    var err_buf: [128]u8 = undefined;
                    const emsg = std.fmt.bufPrint(&err_buf, "\r\n[zpi] failed to launch shell: {s}\r\n", .{@errorName(err)}) catch "\r\n[zpi] failed to launch shell\r\n";
                    output.writeStreamingAll(io, emsg) catch {};
                }

                if (alternate_screen) {
                    var pause_buf: [128]u8 = undefined;
                    const pause_msg = if (exit_code) |code|
                        std.fmt.bufPrint(&pause_buf, "\r\n[zpi] Exited with code {d}. Press Enter to return to Zpi...", .{code}) catch "\r\n[zpi] Press Enter to return to Zpi..."
                    else
                        "\r\n[zpi] Press Enter to return to Zpi...";
                    output.writeStreamingAll(io, pause_msg) catch {};
                    var line_byte: [1]u8 = undefined;
                    while (true) {
                        const n = std.posix.read(input.handle, &line_byte) catch break;
                        if (n == 0 or line_byte[0] == '\n' or line_byte[0] == '\r') break;
                    }
                    try output.writeStreamingAll(io, "\x1b[?1049h");
                    painter.invalidate();
                }

                var summary_buf: [160]u8 = undefined;
                const summary = if (exit_code) |code|
                    std.fmt.bufPrint(&summary_buf, "[interactive shell exited with code {d}]\n", .{code}) catch "[interactive shell finished]\n"
                else
                    "[interactive shell finished]\n";
                try writeConversationText(tc.io, tc.file, view, summary);
                if (!excluded) {
                    const context_text = if (exit_code) |code|
                        try submit.allocator.print("User ran interactive host shell command: {s}\nExit code: {d} (interactive TTY output was shown directly to the user).", .{ tty_check.exec_cmd, code })
                    else
                        try submit.allocator.print("User ran interactive host shell command: {s}\n(completed on host TTY).", .{tty_check.exec_cmd});
                    defer submit.allocator.free(context_text);
                    if (submit.record_user_shell) |record| try record(submit.context, context_text);
                    try writeConversationText(tc.io, tc.file, view, "[command summary added to conversation context]\n");
                } else {
                    try writeConversationText(tc.io, tc.file, view, "[command excluded from agent context]\n");
                }
                continue;
            }
            var shell_prompt: std.ArrayList(u8) = .empty;
            defer shell_prompt.deinit(submit.allocator);
            try shell_prompt.appendSlice(submit.allocator, if (excluded) "!! " else "! ");
            try shell_prompt.appendSlice(submit.allocator, command);
            const panel = try components.message.formatUserEchoAlloc(submit.allocator, th, shell_prompt.items, terminalColumns(tc.file));
            defer submit.allocator.free(panel);
            const view = submit.conversation_view;
            if (view) |conversation| {
                try conversation.appendUserMessage(shell_prompt.items, panel, if (th.mode == .none or terminalColumns(tc.file) < 5) 0 else 1);
            } else try writeConversationText(tc.io, tc.file, view, panel);
            try writeConversationText(tc.io, tc.file, view, "\n");
            var scratch = std.heap.ArenaAllocator.init(submit.allocator);
            defer scratch.deinit();
            const result = runLocalCommand(io, input.handle, &queue, submit, scratch.allocator(), null, command) catch |err| {
                var error_buf: [160]u8 = undefined;
                const line = std.fmt.bufPrint(&error_buf, "Shell command failed: {s}\n", .{@errorName(err)}) catch "Shell command failed.\n";
                try writeConversationText(io, .stderr(), view, line);
                continue;
            };
            const safe_output = try terminal.safeUtf8Alloc(scratch.allocator(), result.text);
            const preview = try components.tool_card.formatBodyPreviewAlloc(submit.allocator, th, safe_output, ConversationView.compact_tool_rows, terminalColumns(tc.file));
            defer submit.allocator.free(preview.text);
            try writeConversationText(tc.io, tc.file, view, preview.text);
            if (preview.truncated) try writeConversationText(tc.io, tc.file, view, "│ ... (local preview truncated)\n");
            try writeConversationText(tc.io, tc.file, view, if (result.is_error) "[command failed]\n" else "[command complete]\n");
            if (excluded) {
                try writeConversationText(tc.io, tc.file, view, "[command output excluded from agent context]\n");
                continue;
            }
            const context_text = try submit.allocator.print("User ran shell command: {s}\nExit outcome and output:\n{s}", .{ command, safe_output });
            defer submit.allocator.free(context_text);
            if (submit.record_user_shell) |record| try record(submit.context, context_text);
            try writeConversationText(tc.io, tc.file, view, "[output added to conversation context]\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/search")) {
            if (!submit.fullscreen or submit.conversation_view == null) {
                try output.writeStreamingAll(io, "/search needs the fullscreen interface (--tui-mode fullscreen).\n");
                continue;
            }
            try tc.eraseSubmittedPromptLine();
            pending_search = true;
            continue;
        }
        if (std.mem.eql(u8, text, "/help")) {
            if (color) {
                try tc.eraseSubmittedPromptLine();
                pending_dialog = .help;
            } else {
                try tc.write("Enter a task to stream a response and run tools. /exit leaves the session.\nUse --session PATH to reopen; add --branch ENTRY-ID to continue from an earlier point.\nTab completes /commands and @paths; Up/Down navigates history; Alt+Enter or trailing \\ adds a newline.\nFullscreen: Ctrl-F or Esc on an empty prompt searches the transcript (/search).\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/hotkeys")) {
            if (color) {
                try tc.eraseSubmittedPromptLine();
                pending_dialog = .hotkeys;
            } else {
                try tc.write(commands_util.plain_hotkeys_text);
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/model") or std.mem.startsWith(u8, text, "/model ")) {
            const raw_arg = if (text.len > "/model".len) std.mem.trim(u8, text["/model".len..], " \t") else "";
            if (submit.switch_model) |run_switch| {
                var model_arg: ?[]u8 = null;
                defer if (model_arg) |a| submit.allocator.free(a);
                const arg = if (std.mem.eql(u8, raw_arg, "--list"))
                    ""
                else if (raw_arg.len == 0 and color and submit.model_source != null) blk: {
                    tc.invalidate();
                    try tc.eraseSubmittedPromptLine();
                    var src = (submit.model_source.?(submit.context) catch |err| {
                        var msg: [256]u8 = undefined;
                        const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                        try tc.writeStderr(line);
                        continue;
                    }) orelse break :blk "";
                    defer src.deinit(src.context);
                    const picked = selectModel(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, src, th) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const ref = picked orelse continue;
                    model_arg = try submit.allocator.dupe(u8, ref);
                    break :blk model_arg.?;
                } else raw_arg;
                run_switch(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /model unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/thinking") or std.mem.startsWith(u8, text, "/thinking ")) {
            const arg = if (text.len > "/thinking".len) std.mem.trim(u8, text["/thinking".len..], " \t") else "";
            if (submit.set_thinking) |run_thinking| {
                run_thinking(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /thinking unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/tree") or std.mem.startsWith(u8, text, "/tree ")) {
            const target = if (text.len > "/tree".len) std.mem.trim(u8, text["/tree".len..], " \t") else "";
            if (submit.tree) |run_tree| {
                var summary_arg: ?[]u8 = null;
                defer if (summary_arg) |arg| submit.allocator.free(arg);
                var prefill_text: ?[]const u8 = null;
                var skip_tree_cmd = false;
                const argument = if (target.len == 0 and color and submit.tree_source != null) blk: {
                    tc.invalidate();
                    try tc.eraseSubmittedPromptLine();
                    const tree = submit.tree_source.?(submit.context);
                    const choice = selectTree(io, input.handle, tc.file, &queue, submit, tree, th) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            const prev_draft = carried_draft;
                            carried_draft = null;
                            defer if (prev_draft) |d| submit.allocator.free(d);
                            carried_draft = try buildCarriedDraft(submit.allocator, &followups, prev_draft orelse "");
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const selected = choice orelse continue;
                    if (selected.prefill) |pf| {
                        prefill_text = pf;
                        if (!selected.branch_to_parent) skip_tree_cmd = true;
                        break :blk selected.id;
                    }
                    if (!selected.summarize) break :blk selected.id;
                    summary_arg = try submit.allocator.print("--summary {s}", .{selected.id});
                    break :blk summary_arg.?;
                } else target;
                if (!skip_tree_cmd) {
                    run_tree(submit.context, argument) catch |err| {
                        var msg: [256]u8 = undefined;
                        const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                        try tc.writeStderr(line);
                        continue;
                    };
                }
                if (prefill_text) |pf| {
                    if (carried_draft) |old| submit.allocator.free(old);
                    carried_draft = try submit.allocator.dupe(u8, pf);
                }
            } else {
                try tc.writeStderr("zpi: /tree unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/compact") or std.mem.startsWith(u8, text, "/compact ")) {
            const focus = if (text.len > "/compact".len) std.mem.trim(u8, text["/compact".len..], " \t") else "";
            if (submit.compact) |run_compact| {
                if (color and submit.set_live_writer != null) {
                    try runTurnWithLiveEditor(io, input.handle, tc.file, &queue, &history, submit, run_compact, focus, &.{}, .compacting, &followups, &bg_queue, &pasted_images, &carried_draft, use_sgr, th, tc.painter);
                    continue;
                }
                run_compact(submit.context, focus) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: compaction unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/copy")) {
            try copyLastReply(submit, tc);
            continue;
        }
        if (std.mem.eql(u8, text, "/session")) {
            if (submit.session_info) |show| {
                tc.invalidate();
                try show(submit.context);
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/cost") or std.mem.eql(u8, text, "/stats")) {
            if (submit.cost_info) |show| {
                tc.invalidate();
                try show(submit.context);
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/plan") or std.mem.startsWith(u8, text, "/plan ")) {
            const arg = if (text.len > "/plan".len) std.mem.trim(u8, text["/plan".len..], " \t") else "";
            if (submit.plan_cmd) |run_plan| {
                tc.invalidate();
                run_plan(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else try tc.writeStderr("zpi: /plan unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/todo")) {
            if (submit.todo_cmd) |show_todo| {
                tc.invalidate();
                try show_todo(submit.context);
            } else try tc.writeStderr("zpi: /todo unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/diff") or std.mem.startsWith(u8, text, "/diff ")) {
            const arg = if (text.len > "/diff".len) std.mem.trim(u8, text["/diff".len..], " \t") else "";
            if (submit.diff_cmd) |run_diff| {
                tc.invalidate();
                run_diff(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else try tc.writeStderr("zpi: /diff unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/export") or std.mem.startsWith(u8, text, "/export ")) {
            const arg = if (text.len > "/export".len) std.mem.trim(u8, text["/export".len..], " \t") else "";
            if (submit.export_cmd) |run_export| {
                tc.invalidate();
                run_export(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else try tc.writeStderr("zpi: /export unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/history") or std.mem.startsWith(u8, text, "/history ")) {
            const arg = if (text.len > "/history".len) std.mem.trim(u8, text["/history".len..], " \t") else "";
            if (submit.history_cmd) |run_history| {
                tc.invalidate();
                run_history(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else try tc.writeStderr("zpi: /history unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/context") or std.mem.startsWith(u8, text, "/context ")) {
            const arg = if (text.len > "/context".len) std.mem.trim(u8, text["/context".len..], " \t") else "";
            if (submit.context_info) |show| {
                tc.invalidate();
                show(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/security") or std.mem.startsWith(u8, text, "/security ")) {
            if (!std.mem.eql(u8, text, "/security") and !std.mem.eql(u8, text, "/security status")) {
                try writeConversationText(io, output, submit.conversation_view, "Usage: /security [status]. Change settings or CLI flags and restart Zpi to change the policy.\n");
                continue;
            }
            if (submit.security_info) |show| {
                tc.invalidate();
                try show(submit.context);
            } else try tc.writeStderr("zpi: /security unavailable\n");
            continue;
        }
        if (std.mem.eql(u8, text, "/auth") or std.mem.eql(u8, text, "/auth status")) {
            if (submit.auth_info) |show| {
                tc.invalidate();
                show(submit.context) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /auth unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/login") or std.mem.startsWith(u8, text, "/login ")) {
            const raw_arg = if (text.len > "/login".len) std.mem.trim(u8, text["/login".len..], " \t") else "";
            if (submit.auth_login) |run_login| {
                var picked_buf: ?[]u8 = null;
                defer if (picked_buf) |b| submit.allocator.free(b);
                const arg = if (raw_arg.len == 0 and color) blk: {
                    tc.invalidate();
                    try tc.eraseSubmittedPromptLine();
                    submit.status_transport.report(io, output, .auth);
                    defer submit.status_transport.report(io, output, .idle);
                    const picked = selectAuthProvider(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Login Provider", th) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const chosen = picked orelse continue;
                    picked_buf = try submit.allocator.dupe(u8, chosen);
                    break :blk picked_buf.?;
                } else raw_arg;
                if (arg.len == 0) {
                    try tc.write("Usage: /login <provider> [--manual] [--no-browser] [--code CODE]\n");
                    continue;
                }
                submit.status_transport.report(io, output, .auth);
                defer submit.status_transport.report(io, output, .idle);
                tc.invalidate();
                const was_alt = alternate_screen;
                if (was_alt) {
                    try output.writeStreamingAll(io, mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
                    alternate_screen = false;
                }
                run_login(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    if (was_alt) {
                        if (submit.conversation_view) |view| {
                            view.appendText(line) catch {};
                        }
                    } else {
                        try tc.writeStderr(line);
                    }
                };
                if (was_alt) {
                    try output.writeStreamingAll(io, "\x1b[?1049h");
                    alternate_screen = true;
                    tc.invalidate();
                }
            } else {
                try tc.writeStderr("zpi: /login unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/logout") or std.mem.startsWith(u8, text, "/logout ")) {
            const raw_arg = if (text.len > "/logout".len) std.mem.trim(u8, text["/logout".len..], " \t") else "";
            if (submit.auth_logout) |run_logout| {
                var picked_buf: ?[]u8 = null;
                defer if (picked_buf) |b| submit.allocator.free(b);
                const arg = if (raw_arg.len == 0 and color) blk: {
                    tc.invalidate();
                    try tc.eraseSubmittedPromptLine();
                    submit.status_transport.report(io, output, .auth);
                    defer submit.status_transport.report(io, output, .idle);
                    const picked = selectAuthProvider(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Logout Provider", th) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const chosen = picked orelse continue;
                    picked_buf = try submit.allocator.dupe(u8, chosen);
                    break :blk picked_buf.?;
                } else raw_arg;
                if (arg.len == 0) {
                    try tc.write("Usage: /logout <provider>\n");
                    continue;
                }
                tc.invalidate();
                run_logout(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /logout unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/jobs") or std.mem.startsWith(u8, text, "/jobs ")) {
            const arg = if (text.len > "/jobs".len) std.mem.trim(u8, text["/jobs".len..], " \t") else "";
            if (submit.jobs_info) |show_jobs| {
                tc.invalidate();
                show_jobs(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /jobs unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/theme") or std.mem.startsWith(u8, text, "/theme ")) {
            const raw_arg = if (text.len > "/theme".len) std.mem.trim(u8, text["/theme".len..], " \t") else "";
            if (raw_arg.len == 0 or std.mem.eql(u8, raw_arg, "list") or std.mem.eql(u8, raw_arg, "--list")) {
                const presets = [_]struct { p: theme.Preset, desc: []const u8 }{
                    .{ .p = .amber, .desc = "Obsidian × Zig Amber (default)" },
                    .{ .p = .default, .desc = "Classic Dark Cyan" },
                    .{ .p = .nord, .desc = "Arctic Nord" },
                    .{ .p = .catppuccin, .desc = "Catppuccin Mocha" },
                };
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(submit.allocator);
                try buf.appendSlice(submit.allocator, "Themes:\n");
                for (presets) |item| {
                    const mark: []const u8 = if (th.preset == item.p) "*" else " ";
                    try buf.print(submit.allocator, "  {s} {s:<12} {s}\n", .{ mark, item.p.name(), item.desc });
                }
                try buf.appendSlice(submit.allocator, "Usage: /theme <amber|default|nord|catppuccin> [--save]\n");
                try writeConversationText(io, output, submit.conversation_view, buf.items);
                continue;
            }
            var tok = std.mem.tokenizeAny(u8, raw_arg, " \t");
            var target_preset: ?theme.Preset = null;
            var save_flag = false;
            var invalid = false;
            while (tok.next()) |part| {
                if (std.mem.eql(u8, part, "--save")) {
                    save_flag = true;
                } else if (theme.Preset.parse(part)) |parsed_p| {
                    target_preset = parsed_p;
                } else {
                    invalid = true;
                    break;
                }
            }
            if (invalid or target_preset == null) {
                try writeConversationText(io, output, submit.conversation_view, "Usage: /theme <amber|default|nord|catppuccin> [--save]\n");
                continue;
            }
            const next_preset = target_preset.?;
            th.preset = next_preset;
            submit.theme_preset = next_preset;
            var saved_path: ?[]u8 = null;
            defer if (saved_path) |sp| submit.allocator.free(sp);
            if (submit.set_theme) |apply_theme| {
                tc.invalidate();
                saved_path = apply_theme(submit.context, next_preset, save_flag) catch |err| blk: {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                    break :blk null;
                };
            }
            if (submit.fullscreen) {
                if (submit.conversation_view) |view| {
                    if (submit.render_fullscreen_history) |rerender| {
                        view.clear();
                        _ = rerender(submit.context, view) catch false;
                    }
                }
            }
            var notice_buf: [256]u8 = undefined;
            const msg = if (saved_path) |sp|
                try std.fmt.bufPrint(&notice_buf, "[theme: {s} (saved to {s})]\n", .{ next_preset.name(), sp })
            else
                try std.fmt.bufPrint(&notice_buf, "[theme: {s}]\n", .{next_preset.name()});
            try writeConversationText(io, output, submit.conversation_view, msg);
            continue;
        }
        if (std.mem.eql(u8, text, "/rename") or std.mem.startsWith(u8, text, "/rename ")) {
            const arg = if (text.len > "/rename".len) std.mem.trim(u8, text["/rename".len..], " \t") else "";
            if (arg.len == 0) {
                try writeConversationText(io, output, submit.conversation_view, "Usage: /rename <session title>\n");
                continue;
            }
            if (submit.rename_session) |do_rename| {
                tc.invalidate();
                do_rename(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /rename unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/changelog") or std.mem.startsWith(u8, text, "/changelog ")) {
            const md_notes = if (submit.changelog_markdown.len > 0) submit.changelog_markdown else submit.startup_info.whats_new_markdown;
            if (md_notes.len == 0) {
                try writeConversationText(io, output, submit.conversation_view, "No embedded release notes available for this build.\n");
            } else {
                tc.invalidate();
                _ = try renderChangelogBlock(io, output, submit.allocator, th, submit.conversation_view, null, md_notes);
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/full-access") or std.mem.startsWith(u8, text, "/full-access ")) {
            if (!std.mem.eql(u8, text, "/full-access")) {
                try writeConversationText(io, output, submit.conversation_view, "Usage: /full-access\n");
            } else if (submit.full_access_cmd) |enable| {
                tc.invalidate();
                enable(submit.context) catch |err| {
                    const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                    defer submit.allocator.free(message);
                    try writeConversationText(io, output, submit.conversation_view, message);
                };
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/sandbox") or std.mem.startsWith(u8, text, "/sandbox ")) {
            const arg = if (text.len > "/sandbox".len) std.mem.trim(u8, text["/sandbox".len..], " \t") else "";
            if (submit.sandbox_cmd) |run_sandbox| {
                tc.invalidate();
                run_sandbox(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /sandbox unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/settings") or std.mem.startsWith(u8, text, "/settings ")) {
            if (submit.settings_info) |show_settings| {
                tc.invalidate();
                show_settings(submit.context) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /settings unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/plugins") or std.mem.startsWith(u8, text, "/plugins ")) {
            if (submit.plugins_info) |show_plugins| {
                tc.invalidate();
                show_plugins(submit.context) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /plugins unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/mcp") or std.mem.startsWith(u8, text, "/mcp ")) {
            const arg = if (text.len > "/mcp".len) std.mem.trim(u8, text["/mcp".len..], " \t") else "";
            if (submit.mcp_info) |show_mcp| {
                tc.invalidate();
                show_mcp(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /mcp unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/goal") or std.mem.startsWith(u8, text, "/goal ")) {
            const arg = if (text.len > "/goal".len) std.mem.trim(u8, text["/goal".len..], " \t") else "";
            if (arg.len == 0 or std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                try writeConversationText(io, output, submit.conversation_view, "Usage: /goal [--max-iterations N] [--verify \"<cmd>\"] <objective>\n       /goal status\nRuns an autonomous multi-iteration loop until the agent emits <goal-complete/> (and optional --verify passes) or reaches max iterations (default 5, max 20).\n");
                continue;
            }
            if (std.mem.eql(u8, arg, "status") or std.mem.eql(u8, arg, "--status")) {
                if (submit.goal_info) |show_goal| {
                    tc.invalidate();
                    show_goal(submit.context) catch |err| {
                        var msg: [256]u8 = undefined;
                        const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                        try tc.writeStderr(line);
                    };
                } else {
                    try tc.writeStderr("zpi: /goal unavailable\n");
                }
                continue;
            }
            // `/goal <objective>` falls through to the live turn runner below.
        }
        if (std.mem.eql(u8, text, "/rewind") or std.mem.startsWith(u8, text, "/rewind ")) {
            const arg = if (text.len > "/rewind".len) std.mem.trim(u8, text["/rewind".len..], " \t") else "";
            if (submit.rewind) |run_rewind| {
                tc.invalidate();
                run_rewind(submit.context, arg) catch |err| {
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
            } else {
                try tc.writeStderr("zpi: /rewind unavailable\n");
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/resume") or std.mem.startsWith(u8, text, "/resume ")) {
            const raw_arg = if (text.len > "/resume".len) std.mem.trim(u8, text["/resume".len..], " \t") else "";
            if (submit.resume_session) |run_resume| {
                var path_arg: ?[]u8 = null;
                defer if (path_arg) |a| submit.allocator.free(a);
                const arg = if (std.mem.eql(u8, raw_arg, "--list"))
                    ""
                else if (raw_arg.len == 0 and color and submit.session_source != null) blk: {
                    tc.invalidate();
                    try tc.eraseSubmittedPromptLine();
                    var src = (submit.session_source.?(submit.context) catch |err| {
                        var msg: [256]u8 = undefined;
                        const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                        try tc.writeStderr(line);
                        continue;
                    }) orelse break :blk "";
                    defer src.deinit(src.context);
                    const picked = selectSession(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, src, th) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const chosen_path = picked orelse continue;
                    path_arg = try submit.allocator.dupe(u8, chosen_path);
                    break :blk path_arg.?;
                } else raw_arg;
                run_resume(submit.context, arg) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
            } else {
                try tc.writeStderr("zpi: /resume unavailable\n");
            }
            continue;
        }
        if (color and submit.set_live_writer != null) {
            try runTurnWithLiveEditor(io, input.handle, tc.file, &queue, &history, submit, submit.run, image_prompt.text, image_prompt.images(), .streaming, &followups, &bg_queue, &pasted_images, &carried_draft, use_sgr, th, tc.painter);
        } else {
            submit.status_transport.report(io, output, .working);
            defer submit.status_transport.report(io, output, .idle);
            runPrompt(submit, submit.run, image_prompt.text, image_prompt.images()) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
        }
    }
}

fn selectTree(
    io: std.Io,
    input_fd: std.posix.fd_t,
    output: std.Io.File,
    queue: *InputQueue,
    submit: Submit,
    source: TreeSource,
    th: theme.Theme,
) !?TreeSelection {
    return pickers.selectTree(io, input_fd, output, queue, submit, source, TreeSelection, th);
}

const selectAuthProvider = pickers.selectAuthProvider;
const selectModel = pickers.selectModel;
const selectSession = pickers.selectSession;
const summary_confirmation = pickers.summary_confirmation;

const PasteFold = struct {
    start: usize,
    end: usize,
    lines: usize,

    fn label(self: PasteFold, buffer: *[64]u8, width: usize) []const u8 {
        const summary = std.fmt.bufPrint(buffer, "[pasted {d} lines]", .{self.lines}) catch unreachable;
        return summary[0..@min(summary.len, width -| 2)];
    }
};

const PromptDisplay = struct {
    text: []const u8,
    cursor: usize,
    folds: []const PasteFold = &.{},
    width: usize = 0,

    pub fn deinit(self: PromptDisplay, allocator: std.mem.Allocator) void {
        if (self.folds.len != 0) allocator.free(self.text);
    }

    fn sourceOffset(self: PromptDisplay, offset: usize) usize {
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

const EditorState = struct {
    allocator: std.mem.Allocator,
    paste_folds: std.ArrayList(PasteFold) = .empty,
    paste_start: ?usize = null,
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    history_idx: ?usize = null,
    draft: ?[]u8 = null,
    rendered_cursor_row: usize = 0,
    last_tab_prefix: ?[]u8 = null,
    completion_hint: ?[]u8 = null,

    fn deinit(self: *EditorState) void {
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

    fn finishPaste(self: *EditorState) !void {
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

    fn revealPasteOnEdit(self: *EditorState) void {
        self.paste_folds.clearRetainingCapacity();
    }

    fn refreshAutocomplete(self: *const EditorState, popup: *components.autocomplete.Popup, io: std.Io, submit: Submit) !void {
        // A recalled /command is still a history entry. Keep Up/Down available
        // for history until the draft is edited or completion is invoked.
        if (self.paste_folds.items.len != 0 or self.history_idx != null) {
            popup.clear();
        } else {
            try popup.refresh(io, self.buf.items, self.cursor, submit.commands, submit.cwd);
        }
    }

    fn hasTrailingContinuation(self: *const EditorState) bool {
        const end = self.buf.items.len;
        if (self.cursor != end or end == 0 or self.buf.items[end - 1] != '\\') return false;
        const folds = self.paste_folds.items;
        return folds.len == 0 or folds[folds.len - 1].end != end;
    }

    fn detachHistory(self: *EditorState) void {
        self.history_idx = null;
        if (self.draft) |draft| self.allocator.free(draft);
        self.draft = null;
    }

    fn resetCompletionTrack(self: *EditorState) void {
        if (self.last_tab_prefix) |p| {
            self.allocator.free(p);
            self.last_tab_prefix = null;
        }
        if (self.completion_hint) |h| {
            self.allocator.free(h);
            self.completion_hint = null;
        }
    }

    fn insertSlice(self: *EditorState, bytes: []const u8) !void {
        if (bytes.len == 0) return;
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

    fn moveLeft(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor == 0) return;
        self.cursor -= 1;
        while (self.cursor > 0 and (self.buf.items[self.cursor] & 0xc0) == 0x80) : (self.cursor -= 1) {}
    }

    fn moveRight(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor >= self.buf.items.len) return;
        const seq_len = std.unicode.utf8ByteSequenceLength(self.buf.items[self.cursor]) catch 1;
        self.cursor = @min(self.buf.items.len, self.cursor + seq_len);
    }

    fn moveHome(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |nl| nl + 1 else 0;
        self.cursor = line_start;
    }

    fn moveEnd(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |nl| nl else self.buf.items.len;
        self.cursor = line_end;
    }

    fn moveWordLeft(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        while (self.cursor > 0 and std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) : (self.cursor -= 1) {}
        while (self.cursor > 0 and !std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) {
            self.moveLeft();
            if (self.cursor > 0 and std.ascii.isWhitespace(self.buf.items[self.cursor - 1])) break;
        }
    }

    fn moveWordRight(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        while (self.cursor < self.buf.items.len and std.ascii.isWhitespace(self.buf.items[self.cursor])) : (self.cursor += 1) {}
        while (self.cursor < self.buf.items.len and !std.ascii.isWhitespace(self.buf.items[self.cursor])) {
            self.moveRight();
        }
    }

    fn backspace(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor == 0) return;
        self.detachHistory();
        const prev = self.cursor;
        self.moveLeft();
        const count = prev - self.cursor;
        self.buf.replaceRange(self.allocator, self.cursor, count, &.{}) catch unreachable;
    }

    fn deleteAtCursor(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (self.cursor >= self.buf.items.len) return;
        self.detachHistory();
        const seq_len = @min(self.buf.items.len - self.cursor, std.unicode.utf8ByteSequenceLength(self.buf.items[self.cursor]) catch 1);
        self.buf.replaceRange(self.allocator, self.cursor, seq_len, &.{}) catch unreachable;
    }

    fn killToLineStart(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |nl| nl + 1 else 0;
        if (self.cursor > line_start) {
            self.detachHistory();
            self.buf.replaceRange(self.allocator, line_start, self.cursor - line_start, &.{}) catch unreachable;
            self.cursor = line_start;
        }
    }

    fn killToLineEnd(self: *EditorState) void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        const line_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |nl| nl else self.buf.items.len;
        if (line_end > self.cursor) {
            self.detachHistory();
            self.buf.replaceRange(self.allocator, self.cursor, line_end - self.cursor, &.{}) catch unreachable;
        }
    }

    fn killWordBack(self: *EditorState) void {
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

    fn moveUpLineOrHistory(self: *EditorState, history: *const History) !void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |cur_nl| {
            const col = utf8Columns(self.buf.items[cur_nl + 1 .. self.cursor]);
            const prev_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..cur_nl], '\n')) |p| p + 1 else 0;
            self.cursor = advanceByColumns(self.buf.items[prev_start..cur_nl], col) + prev_start;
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

    fn moveDownLineOrHistory(self: *EditorState, history: *const History) !void {
        self.revealPasteOnEdit();
        self.resetCompletionTrack();
        if (std.mem.indexOfScalarPos(u8, self.buf.items, self.cursor, '\n')) |next_nl| {
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.buf.items[0..self.cursor], '\n')) |p| p + 1 else 0;
            const col = utf8Columns(self.buf.items[line_start..self.cursor]);
            const next_end = if (std.mem.indexOfScalarPos(u8, self.buf.items, next_nl + 1, '\n')) |e| e else self.buf.items.len;
            self.cursor = advanceByColumns(self.buf.items[next_nl + 1 .. next_end], col) + next_nl + 1;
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

    fn replaceBuffer(self: *EditorState, text: []const u8) !void {
        self.revealPasteOnEdit();
        self.paste_start = null;
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.allocator, text);
        self.cursor = self.buf.items.len;
    }

    fn render(self: *EditorState, io: std.Io, output: std.Io.File, cols: usize, color: bool) !void {
        return self.renderWithFooter(io, output, cols, color, null);
    }

    fn renderWithFooter(self: *EditorState, io: std.Io, output: std.Io.File, cols: usize, color: bool, footer_line: ?[]const u8) !void {
        const lines: []const []const u8 = if (footer_line) |fl| &.{fl} else &.{};
        return self.renderWithOverlay(io, output, cols, color, theme.Theme.init(if (color) .ansi16 else .none), &.{}, &.{}, lines, false, false);
    }

    fn appendRuleLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, cols: usize, editing_bang: bool) !usize {
        const rule_w = @max(@as(usize, 4), cols -| 1);
        try th.appendOpen(out, allocator, if (editing_bang) theme.Theme.tool_ok else theme.Theme.border);
        var i: usize = 0;
        while (i < rule_w) : (i += 1) try out.appendSlice(allocator, "─");
        try th.appendClose(out, allocator);
        return rule_w;
    }

    fn clearAll(self: *EditorState, io: std.Io, output: std.Io.File, th: theme.Theme) !void {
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

    fn renderWithOverlay(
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
        const layout = computeLayout(display.text, display.cursor, cols, 2);
        try appendSafeTerminalBytes(&out, self.allocator, display.text);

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

fn handleTab(editor: *EditorState, io: std.Io, submit: Submit, cols: usize, color: bool, allow_list: bool) !bool {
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
        for (submit.commands) |cmd| {
            if (std.mem.startsWith(u8, cmd, token)) try appendUnique(&matches, editor.allocator, cmd);
        }
    } else if (token[0] == '@') {
        const raw_prefix = token[1..];
        const base_dir = submit.cwd orelse ".";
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
        fn less(_: void, l: []u8, r: []u8) bool {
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

fn applyAutocomplete(
    editor: *EditorState,
    popup: *components.autocomplete.Popup,
    io: std.Io,
    submit: Submit,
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
        try popup.refresh(io, editor.buf.items, editor.cursor, submit.commands, submit.cwd);
    } else {
        popup.clear();
    }
}

fn completeWithTab(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, submit: Submit) !bool {
    if (editor.paste_folds.items.len != 0) return false;
    try popup.refresh(io, editor.buf.items, editor.cursor, submit.commands, submit.cwd);
    if (popup.items.items.len == 0) return false;
    popup.dismissed = false;
    if (popup.user_navigated or popup.items.items.len == 1) {
        try applyAutocomplete(editor, popup, io, submit, popup.selectedItem().?);
    } else {
        const prefix_len = popup.commonPrefixLen();
        const token_len = popup.token_end - popup.token_start;
        if (prefix_len > token_len) {
            const start = popup.token_start;
            try editor.buf.replaceRange(editor.allocator, start, token_len, popup.items.items[0].label[0..prefix_len]);
            editor.detachHistory();
            editor.cursor = start + prefix_len;
            try popup.refresh(io, editor.buf.items, editor.cursor, submit.commands, submit.cwd);
        } else {
            popup.moveDown();
        }
    }
    return true;
}

fn completeWithEnter(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, submit: Submit) !bool {
    if (popup.selectedItem()) |candidate| {
        if (popup.kind == .command and editor.cursor == editor.buf.items.len) {
            const submit_now = components.autocomplete.isBuiltin(candidate.label) or std.mem.eql(u8, candidate.label, editor.buf.items);
            try applyAutocomplete(editor, popup, io, submit, candidate);
            return !submit_now;
        }
        if (popup.kind == .path and popup.user_navigated) {
            try applyAutocomplete(editor, popup, io, submit, candidate);
            return true;
        }
    }
    return false;
}

fn moveCompletionOrHistory(editor: *EditorState, popup: *components.autocomplete.Popup, io: std.Io, submit: Submit, history: *const History, direction: enum { up, down }) !void {
    try editor.refreshAutocomplete(popup, io, submit);
    switch (direction) {
        .up => if (popup.isOpen()) popup.moveUp() else try editor.moveUpLineOrHistory(history),
        .down => if (popup.isOpen()) popup.moveDown() else try editor.moveDownLineOrHistory(history),
    }
}

/// Fullscreen-only prompt navigation: walk marked user messages backward or
/// forward without touching the draft, queue, steering or active turn.
fn navigatePromptHistory(view: *ConversationView, forward: bool) bool {
    return if (forward) view.jumpToNextUserMessage() else view.jumpToPreviousUserMessage();
}

/// Prompt navigation only takes over an empty, unmodified draft so typed text,
/// shell mode and completion hints keep their normal editing keys.
fn promptHistoryIdle(editor: *const EditorState) bool {
    return editor.buf.items.len == 0 and editor.completion_hint == null and editor.history_idx == null;
}

const SearchKeyResult = enum { none, refresh, cancel, submit };

/// Capture the current page so Esc can restore exactly the same viewport, then
/// return to the live tail so the first match search starts from new output too.
fn beginSearch(state: *components.search.SearchState, view: *ConversationView, popup: *components.autocomplete.Popup) !void {
    state.clear();
    state.capturePage(view);
    view.search_hit_row = null;
    popup.clear();
}

fn searchRefresh(state: *components.search.SearchState, view: *ConversationView) !void {
    try view.collectMatches(state.query.items, &state.matches);
    if (state.matches.items.len == 0) {
        state.cursor = 0;
        view.search_hit_row = null;
        return;
    }
    // Keep the previous focused row when it is still a match.
    if (view.search_hit_row) |hit| {
        for (state.matches.items, 0..) |row, index| {
            if (row == hit) {
                state.cursor = index;
                _ = view.jumpToSearchRow(row);
                return;
            }
        }
    }
    state.cursor = state.matches.items.len - 1;
    _ = view.jumpToSearchRow(state.matches.items[state.cursor]);
}

/// Focus the next (delta > 0) or previous match, wrapping at both ends.
fn searchStep(state: *components.search.SearchState, view: *ConversationView, forward: bool) void {
    const total = state.matches.items.len;
    if (total == 0) return;
    state.cursor = if (forward) (state.cursor + 1) % total else if (state.cursor == 0) total - 1 else state.cursor - 1;
    if (!view.jumpToSearchRow(state.matches.items[state.cursor])) {
        // The focused row was evicted between frames; rebuild from scratch.
        view.collectMatches(state.query.items, &state.matches) catch return;
        if (state.matches.items.len == 0) return;
        if (state.cursor >= state.matches.items.len) state.cursor = state.matches.items.len - 1;
        _ = view.jumpToSearchRow(state.matches.items[state.cursor]);
    }
}

/// Bounded incremental search input. Returns the loop action so the caller can
/// restore the viewport and exit search mode.
fn handleSearchKey(
    state: *components.search.SearchState,
    view: *ConversationView,
    io: std.Io,
    input_fd: std.posix.fd_t,
    output: std.Io.File,
    queue: *InputQueue,
    submit: Submit,
    first: u8,
    painter: *renderer.FullscreenRenderer,
) !SearchKeyResult {
    var bytes: [4]u8 = undefined;
    var len: usize = 1;
    bytes[0] = first;
    switch (first) {
        0x03 => return .cancel,
        0x07 => return .cancel,
        '\r', '\n' => return .submit,
        0x7f, 0x08 => {
            if (state.popByte()) try searchRefresh(state, view);
            return .refresh;
        },
        0x0e => { // Ctrl-N and Down: next match
            searchStep(state, view, true);
            return .refresh;
        },
        0x10 => { // Ctrl-P and Up: previous match
            searchStep(state, view, false);
            return .refresh;
        },
        0x1b => {},
        else => {},
    }
    if (first == 0x1b) {
        const next = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .cancel;
        if (next != '[') view.clearMouseGesture();
        switch (next) {
            // Esc Esc also cancels; the first Esc already restored the page.
            '\x1b' => return .cancel,
            'A' => {
                searchStep(state, view, false);
                return .refresh;
            },
            'B' => {
                searchStep(state, view, true);
                return .refresh;
            },
            'O' => {
                const code = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .none;
                switch (code) {
                    'A' => searchStep(state, view, false),
                    'B' => searchStep(state, view, true),
                    else => return .none,
                }
                return .refresh;
            },
            '[' => {
                var seq: [32]u8 = undefined;
                var slen: usize = 0;
                var final_byte: ?u8 = null;
                while (slen < seq.len) {
                    const c = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse break;
                    if (c >= 0x40 and c <= 0x7e) {
                        final_byte = c;
                        break;
                    }
                    seq[slen] = c;
                    slen += 1;
                }
                if (final_byte) |fin| {
                    if (mouse.Event.parse(fin, seq[0..slen])) |event| {
                        const size = terminalSize(output);
                        if (handleDrawerMouse(view, painter, size, event)) return .refresh;
                        switch (try handleTranscriptMouse(view, painter, size, event, submit.allocator)) {
                            .other => _ = navigateWithMouse(view, event),
                            .handled => {},
                            .copy => |text| if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, text)) view.showCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds()),
                        }
                        return .refresh;
                    }
                    switch (fin) {
                        'A' => searchStep(state, view, false),
                        'B' => searchStep(state, view, true),
                        else => {},
                    }
                }
                view.clearMouseGesture();
                return .refresh;
            },
            // Alt+<printable> and Alt+Enter are not part of the query.
            else => return .none,
        }
    }
    if (first >= 0x20 and first < 0x7f) {
        if (!state.pushByte(first)) return .none;
    } else if (first >= 0xc2 and first <= 0xf4) {
        const expected_len = std.unicode.utf8ByteSequenceLength(first) catch return .none;
        for (1..expected_len) |idx| {
            const follow = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .none;
            if ((follow & 0xc0) != 0x80) return .none;
            bytes[idx] = follow;
        }
        len = expected_len;
        if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return .none;
        if (!state.pushSlice(bytes[0..len])) return .none;
    } else return .none;
    try searchRefresh(state, view);
    return .refresh;
}

const PromptInput = struct {
    text: []u8,
    is_bg_wakeup: bool = false,
};

const ImagePrompt = struct {
    text: []const u8,
    owned_text: ?[]u8 = null,
    attachments: [agent.model.Image.max_message_images]agent.model.Image = undefined,
    count: usize = 0,

    fn images(self: *const ImagePrompt) []const agent.model.Image {
        return self.attachments[0..self.count];
    }

    fn displayAlloc(self: *const ImagePrompt, allocator: std.mem.Allocator) ![]u8 {
        var display: std.ArrayList(u8) = .empty;
        defer display.deinit(allocator);
        try display.appendSlice(allocator, self.text);
        for (self.images()) |image| {
            if (display.items.len != 0) try display.append(allocator, '\n');
            try display.print(allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
        }
        return display.toOwnedSlice(allocator);
    }

    fn deinit(self: ImagePrompt, allocator: std.mem.Allocator) void {
        if (self.owned_text) |text| allocator.free(text);
    }
};

test "image-only and text-and-image prompts have a visible transcript label" {
    const a = std.testing.allocator;
    var attachments = PastedImages{};
    defer attachments.deinit(a);
    try attachments.entries.append(a, .{
        .id = .{ 0, 0, 0, 0, 0, 0, 0, 1 },
        .image = .{ .mime_type = "image/png", .bytes = try a.dupe(u8, "data") },
    });
    for ([_][2][]const u8{
        .{ "[Image 0000000000000001]", "[image image/png, 4 bytes]" },
        .{ "Describe it [Image 0000000000000001]", "Describe it\n[image image/png, 4 bytes]" },
    }) |fixture| {
        var prompt = try attachments.extract(a, fixture[0]);
        defer prompt.deinit(a);
        const display = try prompt.displayAlloc(a);
        defer a.free(display);
        try std.testing.expectEqualStrings(fixture[1], display);
        try std.testing.expectEqualStrings("data", prompt.images()[0].bytes);
    }
}

// The editor and its queue carry attachment markers across turns and edits.
// Release the image bytes when the marker is no longer referenced.
const PastedImages = struct {
    const Image = agent.model.Image;
    const Entry = struct {
        id: [8]u8,
        image: Image,

        fn marker(self: Entry, buffer: *[32]u8) []const u8 {
            return std.fmt.bufPrint(buffer, "[Image {s}]", .{&std.fmt.bytesToHex(&self.id, .lower)}) catch unreachable;
        }

        fn inText(self: Entry, text: []const u8) bool {
            var buffer: [32]u8 = undefined;
            return std.mem.indexOf(u8, text, self.marker(&buffer)) != null;
        }
    };

    entries: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,

    fn deinit(self: *PastedImages, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.image.bytes);
        self.entries.deinit(allocator);
    }

    fn prune(self: *PastedImages, allocator: std.mem.Allocator, draft: []const u8, queued: []const []const u8) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = self.entries.items[index];
            const referenced = blk: {
                if (entry.inText(draft)) break :blk true;
                for (queued) |text| if (entry.inText(text)) break :blk true;
                break :blk false;
            };
            if (referenced) {
                index += 1;
            } else {
                _ = self.entries.swapRemove(index);
                self.bytes -= entry.image.bytes.len;
                allocator.free(entry.image.bytes);
            }
        }
    }

    fn containsAttachment(self: *const PastedImages, text: []const u8) bool {
        for (self.entries.items) |entry| if (entry.inText(text)) return true;
        return false;
    }

    fn extract(self: *const PastedImages, allocator: std.mem.Allocator, text: []const u8) !ImagePrompt {
        var result = ImagePrompt{ .text = text };
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(allocator);
        var rest = text;
        var total: usize = 0;
        while (rest.len > 0) {
            var first: ?struct { pos: usize, len: usize, image: Image } = null;
            for (self.entries.items) |entry| {
                var buffer: [32]u8 = undefined;
                const marker = entry.marker(&buffer);
                const pos = std.mem.indexOf(u8, rest, marker) orelse continue;
                if (first == null or pos < first.?.pos) first = .{ .pos = pos, .len = marker.len, .image = entry.image };
            }
            const match = first orelse break;
            if (result.count == result.attachments.len) return error.TooManyImages;
            total += match.image.bytes.len;
            if (total > Image.max_message_bytes) return error.ImageAttachmentsTooLarge;
            result.attachments[result.count] = match.image;
            result.count += 1;
            try plain.appendSlice(allocator, rest[0..match.pos]);
            rest = rest[match.pos + match.len ..];
        }
        if (result.count == 0) return result;
        try plain.appendSlice(allocator, rest);
        const owned = try plain.toOwnedSlice(allocator);
        result.owned_text = owned;
        result.text = std.mem.trim(u8, owned, " \t\r\n");
        return result;
    }

    fn paste(self: *PastedImages, io: std.Io, submit: Submit, editor: *EditorState) !void {
        const read = submit.paste_image orelse return error.ClipboardImageUnavailable;
        if (submit.run_with_images == null) return error.ClipboardImageUnavailable;
        var image_count: usize = 0;
        var image_bytes: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.inText(editor.buf.items)) {
                image_count += 1;
                image_bytes += entry.image.bytes.len;
            }
        }
        if (image_count >= Image.max_message_images) return error.TooManyImages;
        const image = try read(submit.context);
        errdefer submit.allocator.free(image.bytes);
        try image.validate();
        if (image_bytes + image.bytes.len > Image.max_message_bytes or self.bytes + image.bytes.len > Image.max_request_bytes) return error.ImageAttachmentsTooLarge;
        if (self.entries.items.len >= max_queued_followups * Image.max_message_images) return error.TooManyImages;
        try self.entries.ensureUnusedCapacity(submit.allocator, 1);
        // Attachment IDs are local to this editor. The process RNG still
        // provides them on hosts without a fresh system entropy source.
        var entry = Entry{ .id = undefined, .image = image };
        io.random(&entry.id);
        var buffer: [32]u8 = undefined;
        try editor.insertSlice(entry.marker(&buffer));
        self.entries.appendAssumeCapacity(entry);
        self.bytes += image.bytes.len;
    }
};

fn runPrompt(submit: Submit, callback: *const fn (*anyopaque, []const u8) anyerror!void, text: []const u8, images: []const agent.model.Image) !void {
    if (images.len == 0) return callback(submit.context, text);
    const send = submit.run_with_images orelse return error.ClipboardImageUnavailable;
    try send(submit.context, text, images);
}

fn collectBgNotifications(
    submit: Submit,
    io: std.Io,
    output: std.Io.File,
    bg_queue: *std.ArrayList([]u8),
    silent: bool,
) !void {
    if (submit.reset_bg_wake) |reset| reset(submit.context);
    const pop_fn = submit.pop_bg_notifications orelse return;
    const notes = try pop_fn(submit.context, submit.allocator);
    defer {
        for (notes) |n| {
            submit.allocator.free(n.task_name);
            submit.allocator.free(n.text);
        }
        submit.allocator.free(notes);
    }
    for (notes) |n| {
        if (!silent or submit.conversation_view != null) {
            var line_buf: [256]u8 = undefined;
            const notice = std.fmt.bufPrint(&line_buf, "[bg {s}: {s}]\n", .{ n.status, n.task_name }) catch "[bg task updated]\n";
            const safe = try terminal.safeUtf8Alloc(submit.allocator, notice);
            defer submit.allocator.free(safe);
            try writeConversationText(io, output, submit.conversation_view, safe);
        }
        if (n.trigger) {
            try bg_queue.append(submit.allocator, try submit.allocator.dupe(u8, n.text));
        }
    }
}

fn readPromptLine(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.posix.fd_t,
    output: std.Io.File,
    queue: *InputQueue,
    history: *const History,
    submit: Submit,
    bg_queue: *std.ArrayList([]u8),
    pasted_images: *PastedImages,
    use_sgr: bool,
    term_ansi: bool,
    th: theme.Theme,
    initial: ?[]const u8,
    initial_dialog: ?DialogKind,
    painter: ?*renderer.FullscreenRenderer,
    start_search: bool,
) anyerror!?PromptInput {
    if (submit.cancel) |token| {
        if (token.isCanceled()) return error.Canceled;
    }
    const orig_term = try enterRawMode(input_fd);
    defer terminal.setTermiosNow(input_fd, orig_term) catch {};

    defer output.writeStreamingAll(io, if (submit.fullscreen) mouse.disable ++ "\x1b[?2004l" else "\x1b[?2004l") catch {};
    try output.writeStreamingAll(io, if (submit.fullscreen) "\x1b[?2004h" ++ mouse.enable else "\x1b[?2004h");

    var editor = EditorState{ .allocator = allocator };
    defer editor.deinit();
    var popup = components.autocomplete.Popup.init(allocator);
    defer popup.deinit();
    var search = components.search.SearchState.init(allocator);
    defer search.deinit();
    var search_active = false;
    defer if (submit.conversation_view) |view| {
        view.mouse_gesture = null;
    };

    const has_footer = (submit.fullscreen or th.mode != .none) and submit.status_info != null;
    var dialog = initial_dialog;
    var dialog_on_screen = false;
    var in_paste = false;
    var skip_popup_refresh = false;
    var cols = terminalColumns(output);
    var last_size = terminalSize(output);
    var dirty = has_footer or dialog != null or submit.fullscreen;
    if (initial) |text| {
        if (text.len > 0) {
            try editor.insertSlice(text);
            dirty = true;
        }
    }
    // `/search` enters search on the next prompt read without redrawing first.
    if (start_search and submit.fullscreen and submit.conversation_view != null and editor.buf.items.len == 0 and dialog == null) {
        try beginSearch(&search, submit.conversation_view.?, &popup);
        popup.clear();
        search_active = true;
        dirty = true;
    }

    while (true) {
        if (!in_paste and ((dirty and !queue.hasBuffered()) or (dialog != null and !dialog_on_screen))) {
            cols = terminalColumns(output);
            if (th.mode != .none and !in_paste) {
                if (!skip_popup_refresh) try editor.refreshAutocomplete(&popup, io, submit);
            } else {
                popup.clear();
            }
            skip_popup_refresh = false;

            const popup_lines: [][]u8 = if (popup.isOpen())
                try popup.renderLinesAlloc(allocator, th, cols)
            else
                &.{};
            defer {
                for (popup_lines) |pl| allocator.free(pl);
                if (popup_lines.len > 0) allocator.free(popup_lines);
            }
            const popup_slices = try allocator.alloc([]const u8, popup_lines.len);
            defer allocator.free(popup_slices);
            for (popup_lines, popup_slices) |pl, *s| s.* = pl;

            var footer_buf: ?[4][]u8 = null;
            if (has_footer) {
                var info = submit.status_info.?(submit.context);
                info.queued_count = 0;
                footer_buf = try components.chrome.Footer.renderFramedLinesAlloc(allocator, th, info, @max(1, cols -| 1), null);
            }
            defer if (footer_buf) |fb| {
                for (fb) |line| allocator.free(line);
            };
            const footer_slices: []const []const u8 = if (footer_buf) |*fb| fb else &.{};

            const dialog_lines: [][]u8 = if (dialog) |dk| blk: {
                const spec: components.dialog.DialogSpec = switch (dk) {
                    .help => .{ .title = "Help", .lines = &components.dialog.help_lines },
                    .hotkeys => .{ .title = "Keyboard shortcuts", .lines = &components.dialog.hotkeys_lines },
                };
                break :blk try components.dialog.renderLinesAlloc(allocator, th, spec, cols);
            } else &.{};
            defer {
                for (dialog_lines) |dl| allocator.free(dl);
                if (dialog_lines.len > 0) allocator.free(dialog_lines);
            }
            const dialog_slices = try allocator.alloc([]const u8, dialog_lines.len);
            defer allocator.free(dialog_slices);
            for (dialog_lines, dialog_slices) |dl, *s| s.* = dl;

            if (submit.fullscreen and submit.conversation_view != null) {
                const search_line: ?[]u8 = if (search_active) try components.search.promptLineAlloc(allocator, th, &search, cols) else null;
                defer if (search_line) |line| allocator.free(line);
                var task_arena = std.heap.ArenaAllocator.init(allocator);
                defer task_arena.deinit();
                const tasks = if (submit.task_items) |items| try items(submit.context, task_arena.allocator()) else &.{};
                try renderFullscreenConversation(allocator, io, output, painter.?, submit.conversation_view.?, &editor, "", dialog_slices, popup_slices, footer_slices, &.{}, th, search_line, if (search_active and search.query.items.len > 0) search.query.items else null, .centered, tasks);
            } else {
                try editor.renderWithOverlay(io, output, cols, use_sgr, th, dialog_slices, popup_slices, footer_slices, th.mode != .none, isBangMode(editor.buf.items));
            }
            dialog_on_screen = dialog_slices.len > 0;
            dirty = false;
        }
        const b_opt = try queue.readByteWithCancelAndWake(input_fd, submit.cancel, submit.bg_wake, if (submit.fullscreen) 100 else -1);
        const b = b_opt orelse {
            if (!queue.eof) {
                if (submit.fullscreen) {
                    const new_size = terminalSize(output);
                    if (new_size.row != last_size.row or new_size.col != last_size.col) {
                        last_size = new_size;
                        _ = cancelTranscriptGesture(submit.conversation_view);
                        dirty = true;
                    }
                    const bg_ready = if (submit.bg_wake) |wake| wake.isCanceled() else false;
                    if (submit.conversation_view) |view| {
                        if (view.expireCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds())) dirty = true;
                    }
                    if (!bg_ready) continue;
                }
                try collectBgNotifications(submit, io, output, bg_queue, true);
                if (bg_queue.items.len > 0 and editor.buf.items.len == 0 and dialog == null and !popup.isOpen()) {
                    if (!submit.fullscreen) try editor.clearAll(io, output, th);
                    try writeConversationText(io, output, submit.conversation_view, "[bg task completed]\n");
                    return .{ .text = bg_queue.orderedRemove(0), .is_bg_wakeup = true };
                }
                dirty = true;
                continue;
            }
            popup.clear();
            if (!submit.fullscreen and (dialog_on_screen or editor.completion_hint != null or th.mode != .none)) {
                editor.resetCompletionTrack();
                editor.renderWithOverlay(io, output, cols, use_sgr, th, &.{}, &.{}, &.{}, false, isBangMode(editor.buf.items)) catch {};
                dialog_on_screen = false;
            }
            if (editor.buf.items.len == 0) {
                try output.writeStreamingAll(io, "\n");
                return null;
            }
            return .{ .text = try editor.buf.toOwnedSlice(allocator) };
        };

        if (b != 0x1b) dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
        skip_popup_refresh = false;
        if (search_active) {
            const result = try handleSearchKey(
                &search,
                submit.conversation_view orelse return error.SearchRequiresFullscreen,
                io,
                input_fd,
                output,
                @constCast(queue),
                submit,
                b,
                painter.?,
            );
            switch (result) {
                .cancel => {
                    submit.conversation_view.?.mouse_gesture = null;
                    search.restorePage(submit.conversation_view.?);
                    search.clear();
                    search_active = false;
                },
                .submit => {
                    // Keep the focused match and query visible, but return to
                    // the normal editor so the draft can be submitted.
                    if (search.count() == 0) search.restorePage(submit.conversation_view.?);
                    search_active = false;
                },
                .refresh, .none => {},
            }
            dirty = true;
            continue;
        }
        if (dialog != null) {
            dialog = null;
            dirty = true;
            if (b == 0x03) continue;
            if ((b == '\r' or b == '\n' or b == 'q' or b == 'Q' or b == '?') and editor.buf.items.len == 0) continue;
            if (b == 0x1b) {
                const next = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse continue;
                if (next == 0x1b) continue;
                if (queue.start > 0) queue.start -= 1;
            }
        }

        switch (b) {
            0x03 => {
                popup.clear();
                if (!submit.fullscreen and (dialog_on_screen or editor.completion_hint != null or th.mode != .none)) {
                    editor.resetCompletionTrack();
                    editor.renderWithOverlay(io, output, cols, use_sgr, th, &.{}, &.{}, &.{}, false, false) catch {};
                    dialog_on_screen = false;
                }
                return error.Canceled;
            },
            0x16 => {
                if (!in_paste) {
                    pasted_images.paste(io, submit, &editor) catch |err| {
                        try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                    };
                    dirty = true;
                }
            },
            0x04 => {
                if (editor.buf.items.len == 0) {
                    popup.clear();
                    if (!submit.fullscreen and (dialog_on_screen or editor.completion_hint != null or th.mode != .none)) {
                        editor.resetCompletionTrack();
                        editor.renderWithOverlay(io, output, cols, use_sgr, th, &.{}, &.{}, &.{}, false, isBangMode(editor.buf.items)) catch {};
                        dialog_on_screen = false;
                    }
                    try output.writeStreamingAll(io, "\n");
                    return null;
                }
                editor.deleteAtCursor();
                dirty = true;
            },
            '\r', '\n' => {
                if (in_paste) {
                    try editor.insertSlice("\n");
                    dirty = true;
                    continue;
                }
                if (th.mode != .none and dirty) {
                    try editor.refreshAutocomplete(&popup, io, submit);
                }
                const had_popup = popup.isOpen();
                if (try completeWithEnter(&editor, &popup, io, submit)) {
                    dirty = true;
                    continue;
                }
                if (had_popup) dirty = true;
                if (editor.hasTrailingContinuation()) {
                    editor.buf.items.len -= 1;
                    editor.cursor -= 1;
                    try editor.insertSlice("\n");
                    dirty = true;
                    continue;
                }
                const submitted = std.mem.trim(u8, editor.buf.items, " \t\r\n");
                if (pasted_images.containsAttachment(submitted)) {
                    if (!submit.fullscreen) try editor.clearAll(io, output, th);
                    return .{ .text = try editor.buf.toOwnedSlice(allocator) };
                }
                if ((use_sgr or submit.fullscreen) and submitted.len > 0 and submitted[0] != '/' and !isBangMode(submitted)) {
                    if (!submit.fullscreen) try editor.clearAll(io, output, th);
                    const echo = try components.message.formatUserEchoAlloc(allocator, th, submitted, terminalColumns(output));
                    defer allocator.free(echo);
                    if (submit.conversation_view) |view| {
                        try view.appendUserMessage(submitted, echo, if (th.mode == .none or terminalColumns(output) < 5) 0 else 1);
                        try view.appendText("\n");
                    } else {
                        try output.writeStreamingAll(io, echo);
                        try output.writeStreamingAll(io, "\n");
                    }
                    return .{ .text = try editor.buf.toOwnedSlice(allocator) };
                }
                // The retained renderer owns the fullscreen editor and its footer.
                if (submit.fullscreen) return .{ .text = try editor.buf.toOwnedSlice(allocator) };
                const had_hint = editor.completion_hint != null or popup.isOpen();
                popup.clear();
                editor.resetCompletionTrack();
                if (dirty or had_hint or has_footer or th.mode != .none) {
                    cols = terminalColumns(output);
                    try editor.renderWithOverlay(io, output, cols, use_sgr, th, &.{}, &.{}, &.{}, false, isBangMode(editor.buf.items));
                }
                try output.writeStreamingAll(io, "\n");
                return .{ .text = try editor.buf.toOwnedSlice(allocator) };
            },
            0x7f, 0x08 => {
                editor.backspace();
                dirty = true;
            },
            0x01 => {
                editor.moveHome();
                dirty = true;
            },
            0x05 => {
                editor.moveEnd();
                dirty = true;
            },
            0x02 => {
                editor.moveLeft();
                dirty = true;
            },
            0x18 => {
                if (!in_paste) {
                    try copyLastReply(submit, .{ .io = io, .file = output, .painter = painter });
                    dirty = true;
                }
            },
            0x06 => {
                if (submit.fullscreen and submit.conversation_view != null and !in_paste and
                    editor.buf.items.len == 0 and dialog == null and !popup.isOpen() and !search_active)
                {
                    try beginSearch(&search, submit.conversation_view.?, &popup);
                    popup.clear();
                    search_active = true;
                    dirty = true;
                    continue;
                }
                editor.moveRight();
                dirty = true;
            },
            0x10 => {
                if (th.mode != .none and !in_paste and dirty) {
                    try editor.refreshAutocomplete(&popup, io, submit);
                }
                if (popup.isOpen()) {
                    popup.moveUp();
                } else if (submit.fullscreen and promptHistoryIdle(&editor) and if (submit.conversation_view) |view| navigatePromptHistory(view, false) else false) {
                    // Ctrl-P on an empty prompt jumps to the previous user message.
                } else {
                    try editor.moveUpLineOrHistory(history);
                }
                dirty = true;
            },
            0x0e => {
                if (th.mode != .none and !in_paste and dirty) {
                    try editor.refreshAutocomplete(&popup, io, submit);
                }
                if (popup.isOpen()) {
                    popup.moveDown();
                } else if (submit.fullscreen and promptHistoryIdle(&editor) and if (submit.conversation_view) |view| navigatePromptHistory(view, true) else false) {
                    // Ctrl-N on an empty prompt jumps to the next user message.
                } else {
                    try editor.moveDownLineOrHistory(history);
                }
                dirty = true;
            },
            0x0c => {
                if (painter) |p| {
                    p.invalidate();
                } else {
                    try output.writeStreamingAll(io, "\x1b[2J\x1b[H");
                    editor.rendered_cursor_row = 0;
                }
                dirty = true;
            },
            0x0f => {
                if (submit.toggle_expand) |toggle| {
                    const expanded = toggle(submit.context);
                    if (submit.conversation_view) |view| view.setToolsExpanded(expanded);
                    skip_popup_refresh = !dirty;
                    dirty = true;
                }
            },
            0x15 => {
                editor.killToLineStart();
                dirty = true;
            },
            0x0b => {
                editor.killToLineEnd();
                dirty = true;
            },
            0x17 => {
                editor.killWordBack();
                dirty = true;
            },
            '\t' => {
                if (!in_paste) {
                    cols = terminalColumns(output);
                    if (th.mode == .none) {
                        if (try handleTab(&editor, io, submit, cols, term_ansi, false)) dirty = true;
                    } else {
                        if (try completeWithTab(&editor, &popup, io, submit)) dirty = true;
                    }
                } else {
                    try editor.insertSlice("\t");
                    dirty = true;
                }
            },
            0x1b => {
                const next = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse {
                    dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
                    // Esc opens search on an empty prompt. A draft, dialog,
                    // popup or completion hint keeps its usual Escape behavior.
                    if (submit.fullscreen and submit.conversation_view != null and !in_paste and
                        editor.buf.items.len == 0 and dialog == null and !popup.isOpen() and
                        editor.completion_hint == null)
                    {
                        try beginSearch(&search, submit.conversation_view.?, &popup);
                        popup.clear();
                        search_active = true;
                        dirty = true;
                        continue;
                    }
                    if (th.mode != .none and !in_paste and dirty) {
                        try editor.refreshAutocomplete(&popup, io, submit);
                    }
                    if (popup.isOpen()) {
                        popup.dismiss();
                        dirty = true;
                    } else if (editor.completion_hint != null) {
                        editor.resetCompletionTrack();
                        dirty = true;
                    }
                    continue;
                };
                if (next != '[') dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
                switch (next) {
                    '\r', '\n' => {
                        try editor.insertSlice("\n");
                        dirty = true;
                    },
                    'b' => {
                        editor.moveWordLeft();
                        dirty = true;
                    },
                    'f' => {
                        editor.moveWordRight();
                        dirty = true;
                    },
                    'O' => {
                        const code = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse continue;
                        switch (code) {
                            'H' => {
                                editor.moveHome();
                                dirty = true;
                            },
                            'F' => {
                                editor.moveEnd();
                                dirty = true;
                            },
                            'A' => {
                                if (th.mode != .none and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, submit);
                                }
                                if (popup.isOpen()) {
                                    popup.moveUp();
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (th.mode != .none and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, submit);
                                }
                                if (popup.isOpen()) {
                                    popup.moveDown();
                                } else {
                                    try editor.moveDownLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'C' => {
                                editor.moveRight();
                                dirty = true;
                            },
                            'D' => {
                                editor.moveLeft();
                                dirty = true;
                            },
                            else => {},
                        }
                    },
                    '[' => {
                        var seq: [32]u8 = undefined;
                        var slen: usize = 0;
                        var final_byte: ?u8 = null;
                        while (slen < seq.len) {
                            const c = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse break;
                            if (c >= 0x40 and c <= 0x7e) {
                                final_byte = c;
                                break;
                            }
                            seq[slen] = c;
                            slen += 1;
                        }
                        const params = seq[0..slen];
                        if (!in_paste) if (submit.conversation_view) |view| if (final_byte) |fin| {
                            if (mouse.Event.parse(fin, params)) |event| {
                                const size = terminalSize(output);
                                if (dialog == null and !search_active and try placePromptCursor(&editor, view, size, event)) {
                                    dirty = true;
                                    continue;
                                }
                                if (handleDrawerMouse(view, painter.?, size, event)) {
                                    dirty = true;
                                    continue;
                                }
                                switch (try handleTranscriptMouse(view, painter.?, size, event, submit.allocator)) {
                                    .handled => {},
                                    .copy => |text| if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, text)) view.showCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds()),
                                    .other => if (!navigateWithMouse(view, event) and event.kind == .left and !dirty) {
                                        const index = event.row -| view.popup_row;
                                        if (event.row >= view.popup_row and index < view.popup_rows and popup.isOpen() and popup.kind == .command) {
                                            const item = popup.scroll + index;
                                            if (index < components.autocomplete.Popup.max_visible and item < popup.items.items.len) {
                                                try applyAutocomplete(&editor, &popup, io, submit, popup.items.items[item]);
                                            }
                                        }
                                    },
                                }
                                dirty = true;
                                continue;
                            }
                            if (view.handleScrollKey(fin, params)) {
                                dirty = true;
                                continue;
                            }
                        };
                        dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
                        if (final_byte) |fin| switch (fin) {
                            'A' => {
                                // Alt+Up (CSI 1;3A / 1;5A) walks earlier user
                                // messages; plain Up keeps history/line editing.
                                if (submit.fullscreen and promptHistoryIdle(&editor) and th.mode != .none and
                                    submit.conversation_view != null and !popup.isOpen() and
                                    (std.mem.eql(u8, params, "1;3") or std.mem.eql(u8, params, "1;5")) and
                                    navigatePromptHistory(submit.conversation_view.?, false))
                                {
                                    dirty = true;
                                    continue;
                                }
                                if (th.mode != .none and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, submit);
                                }
                                if (popup.isOpen()) {
                                    popup.moveUp();
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (submit.fullscreen and promptHistoryIdle(&editor) and th.mode != .none and
                                    submit.conversation_view != null and !popup.isOpen() and
                                    (std.mem.eql(u8, params, "1;3") or std.mem.eql(u8, params, "1;5")) and
                                    navigatePromptHistory(submit.conversation_view.?, true))
                                {
                                    dirty = true;
                                    continue;
                                }
                                if (th.mode != .none and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, submit);
                                }
                                if (popup.isOpen()) {
                                    popup.moveDown();
                                } else {
                                    try editor.moveDownLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'C' => {
                                if (std.mem.eql(u8, params, "1;5") or std.mem.eql(u8, params, "1;3")) editor.moveWordRight() else editor.moveRight();
                                dirty = true;
                            },
                            'D' => {
                                if (std.mem.eql(u8, params, "1;5") or std.mem.eql(u8, params, "1;3")) editor.moveWordLeft() else editor.moveLeft();
                                dirty = true;
                            },
                            'H' => {
                                editor.moveHome();
                                dirty = true;
                            },
                            'F' => {
                                editor.moveEnd();
                                dirty = true;
                            },
                            'Z' => {
                                if (submit.cycle_thinking) |cycle| {
                                    cycle(submit.context) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                                    dirty = true;
                                }
                            },
                            'u' => {
                                // Kitty CSI-u encodes Shift+Enter and Alt+Enter separately.
                                if (std.mem.eql(u8, params, "13;2") or std.mem.eql(u8, params, "13;3")) {
                                    try editor.insertSlice("\n");
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "9;2")) {
                                    if (submit.cycle_thinking) |cycle| {
                                        cycle(submit.context) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                                        dirty = true;
                                    }
                                }
                            },
                            '~' => {
                                if (std.mem.eql(u8, params, "200")) {
                                    in_paste = true;
                                    editor.paste_start = editor.cursor;
                                } else if (std.mem.eql(u8, params, "201")) {
                                    in_paste = false;
                                    try editor.finishPaste();
                                    popup.clear();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "3")) {
                                    editor.deleteAtCursor();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) {
                                    editor.moveHome();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) {
                                    editor.moveEnd();
                                    dirty = true;
                                }
                            },
                            else => {},
                        };
                    },
                    else => {},
                }
            },
            else => {
                if (b >= 0x20 and b < 0x7f) {
                    try editor.insertSlice(&.{b});
                    dirty = true;
                } else if (b >= 0xc2 and b <= 0xf4) {
                    const expected_len = std.unicode.utf8ByteSequenceLength(b) catch continue;
                    var utf8_buf: [4]u8 = undefined;
                    utf8_buf[0] = b;
                    var ok = true;
                    for (1..expected_len) |idx| {
                        const cb = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse {
                            ok = false;
                            break;
                        };
                        if ((cb & 0xc0) != 0x80) {
                            ok = false;
                            break;
                        }
                        utf8_buf[idx] = cb;
                    }
                    if (ok and std.unicode.utf8ValidateSlice(utf8_buf[0..expected_len])) {
                        try editor.insertSlice(utf8_buf[0..expected_len]);
                        dirty = true;
                    }
                }
            },
        }
    }
}

test {
    _ = terminal;
    _ = theme;
    _ = renderer;
    _ = components.markdown;
    _ = components.diff_view;
    _ = components.message;
    _ = components.tool_card;
    _ = components.chrome;
    _ = components.select_list;
    _ = components.dialog;
    _ = components.autocomplete;
}

test "editor UTF-8 insertion cursor movement deletion and history navigation" {
    const a = std.testing.allocator;
    var history = History{ .allocator = a };
    defer history.deinit();
    try history.push("first command");
    try history.push("second");

    var editor = EditorState{ .allocator = a };
    defer editor.deinit();

    try editor.insertSlice("你好");
    try editor.insertSlice("!");
    try std.testing.expectEqual(@as(usize, 7), editor.cursor);
    editor.moveLeft(); // before '!'
    editor.moveLeft(); // before '好'
    try std.testing.expectEqual(@as(usize, 3), editor.cursor);
    editor.backspace(); // removes '你'
    try std.testing.expectEqualStrings("好!", editor.buf.items);
    editor.deleteAtCursor(); // removes '好'
    try std.testing.expectEqualStrings("!", editor.buf.items);

    try editor.moveUpLineOrHistory(&history);
    try std.testing.expectEqualStrings("second", editor.buf.items);
    try editor.moveUpLineOrHistory(&history);
    try std.testing.expectEqualStrings("first command", editor.buf.items);
    try editor.moveDownLineOrHistory(&history);
    try std.testing.expectEqualStrings("second", editor.buf.items);
    try editor.moveDownLineOrHistory(&history);
    try std.testing.expectEqualStrings("!", editor.buf.items);
}

test "multiline paste stays folded when adding a newline and more text" {
    const a = std.testing.allocator;
    var editor = EditorState{ .allocator = a };
    defer editor.deinit();
    try editor.insertSlice("prefix ");
    editor.paste_start = editor.cursor;
    try editor.insertSlice("line one\nline two\nline three");
    try editor.finishPaste();
    const pasted_end = editor.cursor;
    try editor.insertSlice("\n");
    try editor.insertSlice("界");
    editor.paste_start = editor.cursor;
    try editor.insertSlice("one\ntwo");
    try editor.finishPaste();

    const display = try editor.displayText(80);
    defer display.deinit(a);
    try std.testing.expectEqualStrings("prefix [pasted 3 lines]\n界[pasted 2 lines]", display.text);
    try std.testing.expectEqualStrings("prefix line one\nline two\nline three\n界one\ntwo", editor.buf.items);
    try std.testing.expectEqual(display.text.len, display.cursor);
    try std.testing.expectEqual(pasted_end + "\n界".len, display.sourceOffset("prefix [pasted 3 lines]\n界".len));
    try std.testing.expectEqual(editor.buf.items.len, display.sourceOffset(display.text.len));
}

test "recalled slash commands leave arrow keys available for history" {
    const a = std.testing.allocator;
    const submit: Submit = .{
        .context = undefined,
        .run = struct {
            fn run(_: *anyopaque, _: []const u8) !void {}
        }.run,
        .commands = &.{ "/help", "/history" },
    };
    var history = History{ .allocator = a };
    defer history.deinit();
    try history.push("earlier prompt");
    try history.push("/help");
    var editor = EditorState{ .allocator = a };
    defer editor.deinit();
    var popup = components.autocomplete.Popup.init(a);
    defer popup.deinit();
    for ([_][]const u8{ "/help", "earlier prompt" }) |expected| {
        try moveCompletionOrHistory(&editor, &popup, std.testing.io, submit, &history, .up);
        try std.testing.expectEqualStrings(expected, editor.buf.items);
        try editor.refreshAutocomplete(&popup, std.testing.io, submit);
        try std.testing.expect(!popup.isOpen());
    }
    for ([_][]const u8{ "/help", "" }) |expected| {
        try moveCompletionOrHistory(&editor, &popup, std.testing.io, submit, &history, .down);
        try std.testing.expectEqualStrings(expected, editor.buf.items);
        try editor.refreshAutocomplete(&popup, std.testing.io, submit);
        try std.testing.expect(!popup.isOpen());
    }
    try editor.insertSlice("/h");
    try editor.refreshAutocomplete(&popup, std.testing.io, submit);
    try std.testing.expect(popup.isOpen());
}

test "clicking a fullscreen prompt positions the caret in the painted row" {
    const a = std.testing.allocator;
    var editor = EditorState{ .allocator = a };
    defer editor.deinit();
    try editor.insertSlice("abc界\nnext");
    const size: std.posix.winsize = .{ .row = 24, .col = 7, .xpixel = 0, .ypixel = 0 };
    const prompt_layout = @import("tui/prompt_layout.zig");
    var layout = try prompt_layout.build(a, editor.buf.items, editor.cursor, size.col - 1);
    defer layout.deinit(a);
    var view = ConversationView.init(a);
    defer view.deinit();
    view.frame_size = size;
    view.prompt_frame.screen_row = 18;
    try view.prompt_frame.rows.appendSlice(a, layout.rows.items);
    try view.prompt_frame.text.appendSlice(a, editor.buf.items);

    try std.testing.expect(try placePromptCursor(&editor, &view, size, .{ .kind = .left, .row = 19, .col = 4 }));
    try editor.insertSlice("!");
    try std.testing.expectEqualStrings("abc!界\nnext", editor.buf.items);
    try std.testing.expect(!try placePromptCursor(&editor, &view, size, .{ .kind = .left, .row = 19, .col = 4 }));
}

const LiveScreen = struct {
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

    fn elapsedMs(self: *const LiveScreen) u64 {
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        return @intCast(@max(0, now - self.started_ms));
    }

    // Called with the screen mutex held, including when the consumer resets it.
    fn notifyLocked(self: *LiveScreen) void {
        if (self.event_wake) |wake| if (!wake.isCanceled()) wake.trigger();
    }

    const max_pending_line_bytes: usize = 4096;

    fn init(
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

    fn deinit(self: *LiveScreen) void {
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

    fn writer(self: *LiveScreen) LiveWriter {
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

    fn handleModalMouse(self: *LiveScreen, event: mouse.Event) bool {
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

    fn askUserErased(context: *anyopaque, prompt: AskPrompt, a: std.mem.Allocator, cancel: ?agent.model.Cancel) anyerror!?[]u8 {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.askUser(prompt, a, cancel);
    }

    fn askUser(self: *LiveScreen, prompt: AskPrompt, a: std.mem.Allocator, cancel: ?agent.model.Cancel) !?[]u8 {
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

    fn approveOnceErased(context: *anyopaque, request: agent.security.Request, cancel: ?agent.model.Cancel) anyerror!agent.security.ApprovalOutcome {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.approveOnce(request, cancel);
    }

    fn approveOnce(self: *LiveScreen, request: agent.security.Request, cancel: ?agent.model.Cancel) !agent.security.ApprovalOutcome {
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

    fn writeSegmentErased(context: *anyopaque, prefix: []const u8, safe: []const u8, suffix: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.writeSegment(prefix, safe, suffix);
    }

    fn writeMarkdownErased(context: *anyopaque, delta: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        return self.writeMarkdown(delta);
    }

    fn writeThinkingErased(context: *anyopaque, text: []const u8, truncated: bool) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendThinking(self.th, text, truncated);
        self.notifyLocked();
    }

    fn updateToolHeaderErased(context: *anyopaque, id: []const u8, new_text: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (try self.conversation_view.?.updateToolHeader(id, new_text)) self.notifyLocked();
    }

    fn finishMarkdownErased(context: *anyopaque) anyerror!void {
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

    fn writeNoticeErased(context: *anyopaque, text: []const u8) anyerror!void {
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

    fn setPhaseErased(context: *anyopaque, phase: components.chrome.Phase, detail: []const u8) void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.loader.setPhase(phase, detail, self.elapsedMs())) self.notifyLocked();
    }

    fn setProgressErased(context: *anyopaque, pct: ?u8, message: []const u8) void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.loader.setProgress(pct, message)) self.notifyLocked();
    }

    fn setRecallNotice(self: *LiveScreen, err: anyerror) void {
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

    fn reportRecallError(self: *LiveScreen, err: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.setRecallNotice(err);
    }

    fn handleScrollKey(self: *LiveScreen, final: u8, params: []const u8, submit: Submit, editor: *EditorState, popup: *components.autocomplete.Popup, popup_current: bool, followups: *Followups) !bool {
        const view = self.conversation_view orelse return false;
        const selected_text: ?[]u8 = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const event = mouse.Event.parse(final, params) orelse {
                view.clearMouseGesture();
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
                            try applyAutocomplete(editor, popup, self.io, submit, popup.items.items[item]);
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

    fn writeSegment(self: *LiveScreen, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.writeSegmentLocked(prefix, safe, suffix);
    }

    fn writeSegmentLocked(self: *LiveScreen, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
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

    fn writeMarkdown(self: *LiveScreen, delta: []const u8) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.writeMarkdownLocked(delta);
    }

    fn markdownWidth(self: *const LiveScreen) usize {
        const cols = if (self.conversation_view != null) terminalColumns(self.output) else self.overlay_cols;
        return @max(1, cols -| 1);
    }

    fn flushPendingRawTableLocked(self: *LiveScreen, view: *ConversationView, cols: usize) !void {
        if (self.in_raw_table) {
            if (self.raw_table_buf.items.len > 0) {
                try view.appendMarkdownTable(self.raw_table_buf.items);
            }
            self.raw_table_buf.clearRetainingCapacity();
            self.in_raw_table = false;
        }
        if (self.raw_table_header.items.len > 0) {
            const styled = try self.md.pushLine(self.allocator, self.th, self.raw_table_header.items, cols, false);
            self.raw_table_header.clearRetainingCapacity();
            if (styled) |text| {
                defer self.allocator.free(text);
                try view.appendText(text);
                try view.flush();
            }
        }
    }

    fn writeMarkdownLocked(self: *LiveScreen, delta: []const u8) !void {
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

                    const styled = try self.block_filter.pushLine(&self.md, self.allocator, self.th, line_owned, cols, false);
                    if (styled) |text| {
                        defer self.allocator.free(text);
                        try view.appendText(text);
                        try view.flush();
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

    fn renderLive(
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

    fn updateOverlay(self: *LiveScreen, new_bytes: []const u8, new_cursor_row: usize, cols: usize) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.updateOverlayLocked(new_bytes, new_cursor_row, cols);
    }

    fn updateOverlayLocked(self: *LiveScreen, new_bytes: []const u8, new_cursor_row: usize, cols: usize) !void {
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

    fn writeToolTextErased(context: *anyopaque, text: []const u8, id: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolText(text, id);
        self.notifyLocked();
    }

    fn writeToolBodyErased(context: *anyopaque, text: []const u8, id: []const u8, preview_rows: usize) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolBodyFolded(text, id, preview_rows, false);
        self.notifyLocked();
    }

    fn writeToolDiffErased(context: *anyopaque, text: []const u8, id: []const u8) anyerror!void {
        const self: *LiveScreen = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.conversation_view.?.appendToolDiff(text, id);
        self.notifyLocked();
    }

    fn setToolsExpanded(self: *LiveScreen, expanded: bool) void {
        const view = self.conversation_view orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        view.setToolsExpanded(expanded);
    }

    fn clearOverlay(self: *LiveScreen) !void {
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

const LiveOverlayFrame = struct { bytes: []u8, cursor_row: usize };

fn renderLiveOverlayFrame(
    allocator: std.mem.Allocator,
    editor: *const EditorState,
    followups: []const []const u8,
    cols_raw: usize,
    color: bool,
) !LiveOverlayFrame {
    const previews = try allocator.alloc(PendingPreview, followups.len);
    defer allocator.free(previews);
    for (followups, previews, 0..) |text, *preview, i| {
        preview.* = .{ .key = .{ .kind = .queued, .id = i }, .text = text, .number = i + 1 };
    }
    return renderLiveOverlayFrameWithChrome(allocator, editor, previews, cols_raw, color, theme.Theme.init(if (color) .ansi16 else .none), null, &.{}, &.{});
}

fn renderLiveOverlayFrameWithChrome(
    allocator: std.mem.Allocator,
    editor: *const EditorState,
    followups: []const PendingPreview,
    cols_raw: usize,
    color: bool,
    th: theme.Theme,
    loader_line: ?[]const u8,
    footer_lines: []const []const u8,
    popup_lines: []const []const u8,
) !LiveOverlayFrame {
    const show_editor = loader_line != null or editor.buf.items.len > 0;
    if (followups.len == 0 and !show_editor) {
        return .{ .bytes = try allocator.alloc(u8, 0), .cursor_row = 0 };
    }
    const cols = @max(cols_raw, 4);
    const max_preview_cols = @max(1, cols -| 1);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var rows_above: usize = 0;
    if (loader_line) |line| {
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, "\r\n");
        rows_above += 1;
    }
    if (followups.len > 0) {
        const shown = @min(followups.len, pending_message.max_visible);
        for (followups[0..shown]) |item| {
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            try pending_message.appendPreview(&out, allocator, item, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (followups.len > shown) {
            var more_buf: [48]u8 = undefined;
            const has_steering = for (followups) |item| {
                if (item.key.kind == .steer) break true;
            } else false;
            const more = try std.fmt.bufPrint(&more_buf, "  (+{d} more {s})", .{ followups.len - shown, if (has_steering) "pending" else "queued" });
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            _ = try appendTreeText(&out, allocator, more, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (editor.buf.items.len == 0) {
            if (color) try out.appendSlice(allocator, "\x1b[2m");
            var has_steer = false;
            var has_queued = false;
            for (followups) |item| switch (item.key.kind) {
                .steer => has_steer = true,
                .queued => has_queued = true,
            };
            const hint = if (has_steer and has_queued) "  Alt+Up edit queued · Alt+Down edit steer" else if (has_steer) "  Alt+Down edit steer" else "  Alt+Up edit queued";
            _ = try appendTreeText(&out, allocator, hint, max_preview_cols);
            if (color) try out.appendSlice(allocator, "\x1b[0m");
            if (!show_editor) return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = rows_above };
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
    }

    if (show_editor) {
        const shell_mode = isBangMode(editor.buf.items);
        const display = try editor.displayText(cols -| 1);
        defer display.deinit(editor.allocator);
        if (th.mode != .none) {
            _ = try EditorState.appendRuleLine(&out, allocator, th, cols, shell_mode);
            try out.appendSlice(allocator, "\r\n");
            rows_above += 1;
        }
        if (shell_mode) {
            try th.paint(&out, allocator, theme.Theme.tool_ok, "! ");
        } else {
            try out.appendSlice(allocator, if (color) "\x1b[36m>\x1b[0m " else "> ");
        }
        const layout = computeLayout(display.text, display.cursor, cols, 2);
        try appendSafeTerminalBytes(&out, allocator, display.text);
        var bottom_row = layout.end_row;
        var bottom_col = layout.end_col;
        if (th.mode != .none and footer_lines.len != 4) {
            try out.appendSlice(allocator, "\r\n");
            bottom_col = try EditorState.appendRuleLine(&out, allocator, th, cols, shell_mode);
            bottom_row += 1;
        }
        for (popup_lines) |line| {
            try out.appendSlice(allocator, "\r\n");
            try out.appendSlice(allocator, line);
            bottom_row += 1;
            bottom_col = terminal.visibleWidth(line);
        }
        for (footer_lines) |line| {
            if (line.len == 0) continue;
            try out.appendSlice(allocator, "\r\n");
            try out.appendSlice(allocator, line);
            bottom_row += 1;
            bottom_col = terminal.visibleWidth(line);
        }
        if (bottom_row > layout.cursor_row) {
            try out.print(allocator, "\x1b[{d}A", .{bottom_row - layout.cursor_row});
        }
        if (bottom_col != layout.cursor_col or bottom_row != layout.cursor_row) {
            try out.append(allocator, '\r');
            if (layout.cursor_col > 0) try out.print(allocator, "\x1b[{d}C", .{layout.cursor_col});
        }
        return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = rows_above + layout.cursor_row };
    }

    return .{ .bytes = try out.toOwnedSlice(allocator), .cursor_row = 0 };
}

const Followups = std.MultiArrayList(struct { id: u64 = 0, text: []u8, plugin_epoch: ?u64 = null });

fn nextFollowupId(followups: Followups) u64 {
    var next: u64 = 0;
    for (followups.items(.id)) |id| next = @max(next, id + 1);
    return next;
}

fn pendingPreviews(a: std.mem.Allocator, submit: Submit, followups: Followups) ![]const PendingPreview {
    const steering = if (submit.steering_previews) |get| try get(submit.context, a) else &.{};
    const previews = try a.alloc(PendingPreview, steering.len + followups.len);
    // Show the oldest of both kinds when both are pending, even on a short screen.
    var count: usize = 0;
    for (0..@max(steering.len, followups.len)) |i| {
        if (i < steering.len) {
            previews[count] = steering[i];
            previews[count].number = i + 1;
            count += 1;
        }
        if (i < followups.len) {
            const item = followups.get(i);
            previews[count] = .{ .key = .{ .kind = .queued, .id = item.id }, .text = item.text, .number = i + 1 };
            count += 1;
        }
    }
    return previews;
}

fn recallPrepend(editor: *EditorState, text: []const u8) !void {
    if (text.len == 0) return;
    const separator: []const u8 = if (editor.buf.items.len > 0) "\n\n" else "";
    if (text.len + separator.len > max_prompt_bytes -| editor.buf.items.len) return error.StreamTooLong;
    try editor.buf.ensureUnusedCapacity(editor.allocator, text.len + separator.len);
    editor.cursor = 0;
    // Inserting at the front keeps existing paste folds and image markers intact.
    try editor.insertSlice(text);
    if (separator.len > 0) try editor.insertSlice(separator);
    editor.cursor = text.len;
}

fn recallPending(editor: *EditorState, followups: *Followups, submit: Submit, key: pending_message.Key) !bool {
    switch (key.kind) {
        .steer => {
            const take = submit.take_steering orelse return false;
            const separator: usize = if (editor.buf.items.len > 0) 2 else 0;
            const available = max_prompt_bytes -| editor.buf.items.len -| separator;
            // Reserve space before claiming a message from the worker's queue.
            try editor.buf.ensureTotalCapacity(editor.allocator, max_prompt_bytes);
            const text = (try take(submit.context, key.id, available, editor.allocator)) orelse return false;
            defer editor.allocator.free(text);
            try recallPrepend(editor, text);
        },
        .queued => {
            const index = std.mem.indexOfScalar(u64, followups.items(.id), key.id) orelse return false;
            const item = followups.get(index);
            if (item.plugin_epoch) |epoch| {
                if (epoch != currentPluginEpoch(submit)) return error.StalePluginCommand;
                if (editor.buf.items.len != 0) return error.RecallPluginWithDraft;
            }
            try recallPrepend(editor, item.text);
            followups.orderedRemove(index);
            submit.allocator.free(item.text);
        },
    }
    return true;
}

fn recallOldestSteering(editor: *EditorState, followups: *Followups, submit: Submit) !void {
    const get = submit.steering_previews orelse return;
    var scratch = std.heap.ArenaAllocator.init(editor.allocator);
    defer scratch.deinit();
    const steering = try get(submit.context, scratch.allocator());
    if (steering.len > 0) _ = try recallPending(editor, followups, submit, steering[0].key);
}

fn isPluginCommand(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "/plugin:");
}

pub fn splitPluginCommand(raw: []const u8) struct { name: []const u8, arguments: []const u8 } {
    const text = std.mem.trimStart(u8, raw, " \t\r\n");
    const end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
    return .{ .name = text[0..end], .arguments = std.mem.trimStart(u8, text[end..], " \t\r\n") };
}

test "splitPluginCommand keeps raw argument tail and never shell-splits" {
    const parsed = splitPluginCommand("/plugin:example:about  hello world; $(echo no)");
    try std.testing.expectEqualStrings("/plugin:example:about", parsed.name);
    try std.testing.expectEqualStrings("hello world; $(echo no)", parsed.arguments);
    const empty = splitPluginCommand("/plugin:example:about");
    try std.testing.expectEqualStrings("", empty.arguments);
}

fn currentPluginEpoch(submit: Submit) u64 {
    return if (submit.plugin_epoch) |get| get(submit.context) else 0;
}

fn collectFollowupDraft(allocator: std.mem.Allocator, followups: Followups, draft: []const u8) !std.ArrayList(u8) {
    var combined: std.ArrayList(u8) = .empty;
    errdefer combined.deinit(allocator);
    for (followups.items(.text), followups.items(.plugin_epoch)) |item, epoch| {
        // Queued local commands retain their session stamp and cannot become model input.
        if (epoch != null) continue;
        if (combined.items.len > 0) try combined.appendSlice(allocator, "\n\n");
        try combined.appendSlice(allocator, item);
    }
    if (draft.len > 0) {
        if (combined.items.len > 0) try combined.appendSlice(allocator, "\n\n");
        try combined.appendSlice(allocator, draft);
    }
    return combined;
}

fn clearPromptFollowups(allocator: std.mem.Allocator, followups: *Followups) void {
    var keep: usize = 0;
    for (0..followups.len) |i| {
        const item = followups.get(i);
        if (item.plugin_epoch != null) {
            if (keep != i) followups.set(keep, item);
            keep += 1;
        } else allocator.free(item.text);
    }
    followups.len = keep;
}

fn restoreFollowupsToEditor(editor: *EditorState, followups: *Followups, submit: Submit) !void {
    if (followups.len == 0) return;
    var combined = try collectFollowupDraft(submit.allocator, followups.*, "");
    defer combined.deinit(submit.allocator);
    if (combined.items.len == 0) {
        _ = try recallPending(editor, followups, submit, .{ .kind = .queued, .id = followups.items(.id)[0] });
        return;
    }
    try recallPrepend(editor, combined.items);
    editor.cursor = editor.buf.items.len;
    clearPromptFollowups(submit.allocator, followups);
}

fn buildCarriedDraft(allocator: std.mem.Allocator, followups: *Followups, draft: []const u8) !?[]u8 {
    var combined = try collectFollowupDraft(allocator, followups.*, draft);
    defer combined.deinit(allocator);
    clearPromptFollowups(allocator, followups);
    if (combined.items.len == 0) return null;
    if (combined.items.len > max_prompt_bytes) combined.items.len = max_prompt_bytes;
    return try combined.toOwnedSlice(allocator);
}

fn runBusyCommand(submit: Submit, screen: *LiveScreen, text: []const u8) !bool {
    if (std.mem.eql(u8, text, "/help") or std.mem.eql(u8, text, "/hotkeys")) {
        const lines: []const []const u8 = if (std.mem.eql(u8, text, "/help")) &components.dialog.help_lines else &components.dialog.hotkeys_lines;
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(submit.allocator);
        for (lines) |line| try block.print(submit.allocator, "{s}\n", .{line});
        try screen.writeSegment("", block.items, "");
        return true;
    }
    if (std.mem.eql(u8, text, "/todo")) {
        const show = submit.todo_cmd orelse return false;
        try show(submit.context);
        return true;
    }
    if (std.mem.eql(u8, text, "/model") or std.mem.startsWith(u8, text, "/model ")) {
        const switch_model = submit.switch_model orelse return false;
        try switch_model(submit.context, std.mem.trim(u8, text["/model".len..], " \t"));
        return true;
    }
    return false;
}

fn runTurnWithLiveEditor(
    io: std.Io,
    input_fd: std.posix.fd_t,
    output: std.Io.File,
    queue: *InputQueue,
    history: *History,
    submit: Submit,
    run_worker: *const fn (*anyopaque, []const u8) anyerror!void,
    text: []const u8,
    images: []const agent.model.Image,
    initial_phase: components.chrome.Phase,
    followups: *Followups,
    bg_queue: *std.ArrayList([]u8),
    pasted_images: *PastedImages,
    carried_draft: *?[]u8,
    use_sgr: bool,
    th: theme.Theme,
    painter: ?*renderer.FullscreenRenderer,
) !void {
    const orig_term = try enterRawMode(input_fd);
    defer terminal.setTermiosNow(input_fd, orig_term) catch {};

    if (painter) |p| p.invalidate();
    defer output.writeStreamingAll(io, if (submit.fullscreen) mouse.disable ++ "\x1b[?2004l" else "\x1b[?2004l") catch {};
    try output.writeStreamingAll(io, if (submit.fullscreen) "\x1b[?2004h" ++ mouse.enable else "\x1b[?2004h");

    var done = try agent.model.Interrupt.init();
    defer done.deinit(io);
    var cols = terminalColumns(output);
    var last_size = terminalSize(output);
    var screen = LiveScreen.init(submit.allocator, io, output, use_sgr, th, submit.conversation_view, painter, submit.status_transport);
    screen.title_project = titleProjectName(submit.cwd);
    screen.block_filter.renderer = submit.block_renderer;
    reportWindowTitle(submit.status_transport, io, output, .working, screen.title_project);
    defer reportWindowTitle(submit.status_transport, io, output, .idle, screen.title_project);
    defer if (submit.conversation_view) |view| {
        view.mouse_gesture = null;
    };
    var event_wake = try agent.model.Interrupt.init();
    defer event_wake.deinit(io);
    screen.event_wake = &event_wake;
    screen.started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    _ = screen.loader.setPhase(initial_phase, if (initial_phase == .tool) "plugin command" else "", 0);
    screen.overlay_cols = cols;
    defer screen.deinit();

    submit.set_live_writer.?(submit.context, screen.writer());
    defer submit.set_live_writer.?(submit.context, null);

    var editor = EditorState{ .allocator = submit.allocator };
    defer editor.deinit();
    var popup = components.autocomplete.Popup.init(submit.allocator);
    defer popup.deinit();
    if (carried_draft.*) |draft| {
        if (draft.len > 0) try editor.insertSlice(draft);
        submit.allocator.free(draft);
        carried_draft.* = null;
    }

    const WorkerState = struct {
        submit: Submit,
        callback: *const fn (*anyopaque, []const u8) anyerror!void,
        text: []const u8,
        images: []const agent.model.Image,
        done: *agent.model.Interrupt,
        err: ?anyerror = null,
        fn run(state: *@This()) void {
            runPrompt(state.submit, state.callback, state.text, state.images) catch |e| {
                state.err = e;
            };
            state.done.trigger();
        }
    };
    errdefer screen.clearOverlay() catch {};
    if (th.mode != .none) try editor.refreshAutocomplete(&popup, io, submit);
    try screen.renderLive(&editor, followups.*, submit, cols, &popup);
    submit.status_transport.report(io, output, .working);
    if (initial_phase != .tool) if (submit.set_turn_active) |set_active| set_active(submit.context, true);
    defer {
        if (initial_phase != .tool) if (submit.set_turn_active) |set_active| set_active(submit.context, false);
        if (submit.write_notice) |write_notice| write_notice(submit.context, "") catch {};
    }
    var worker = WorkerState{ .submit = submit, .callback = run_worker, .text = text, .images = images, .done = &done };
    const thread = try std.Thread.spawn(.{}, WorkerState.run, .{&worker});
    var joined = false;
    errdefer if (!joined) {
        if (submit.trigger_cancel) |trig| trig(submit.context);
        thread.join();
    };

    var in_paste = false;
    var dirty = false;
    var next_followup_id = nextFollowupId(followups.*);
    const wake = done.cancel();
    const update_interval_ms = 16;
    const animation_interval_ms = components.chrome.Loader.frame_ms;
    var last_paint_ms = screen.elapsedMs();

    while (!done.isCanceled()) {
        if (submit.cancel) |token| if (token.isShutdown()) break;
        const now = screen.elapsedMs();
        const transient_notice_expired = blk: {
            screen.mutex.lockUncancelable(io);
            defer screen.mutex.unlock(io);
            if (screen.notice_len == 0 or std.Io.Timestamp.now(io, .awake).toMilliseconds() < screen.notice_until_ms) break :blk false;
            screen.notice_len = 0;
            screen.notice_until_ms = 0;
            break :blk true;
        };
        const notice_expired = if (submit.conversation_view) |view| blk: {
            screen.mutex.lockUncancelable(io);
            defer screen.mutex.unlock(io);
            break :blk view.expireCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds());
        } else false;
        const update_pending = event_wake.isCanceled();
        const animation_deadline = (now / animation_interval_ms + 1) * animation_interval_ms;
        const update_deadline = last_paint_ms + update_interval_ms;
        const buffered = queue.hasBuffered();
        if (!buffered) {
            const current_size = terminalSize(output);
            const resized = !std.meta.eql(current_size, last_size);
            const animate = now / animation_interval_ms != last_paint_ms / animation_interval_ms;
            if (dirty or resized or animate or notice_expired or transient_notice_expired or (update_pending and now >= update_deadline)) {
                cols = current_size.col;
                last_size = current_size;
                if (th.mode != .none and !in_paste and dirty) try editor.refreshAutocomplete(&popup, io, submit);
                try screen.renderLive(&editor, followups.*, submit, cols, &popup);
                last_paint_ms = now;
                dirty = false;
                continue;
            }
        }
        // Leave throttled updates latched until paint. Exclude their pipe from
        // the wait so keystrokes and completion can still interrupt the delay.
        const deadline = if (update_pending) @min(update_deadline, animation_deadline) else animation_deadline;
        const update_wake = if (update_pending or buffered) null else event_wake.cancel();
        if (queue.eof) {
            if (submit.trigger_cancel) |trigger| trigger(submit.context);
            _ = try queue.readByteWithWake(input_fd, wake, @intCast(deadline -| now));
            continue;
        }
        const b = (queue.readByteWithCancelAndWake(input_fd, wake, update_wake, @intCast(deadline -| now)) catch |err| switch (err) {
            error.Canceled => break,
            else => return err,
        }) orelse continue;
        if (done.isCanceled()) break;
        const modal_state: enum { none, approval, ask } = blk: {
            screen.mutex.lockUncancelable(io);
            defer screen.mutex.unlock(io);
            if (screen.authorization_waiting) break :blk .approval;
            if (screen.ask_waiting) break :blk .ask;
            break :blk .none;
        };
        if (modal_state != .none) {
            if (b == 0x03) {
                if (submit.trigger_cancel) |trig| trig(submit.context);
                continue;
            }
            if (b == 0x0c) {
                if (painter) |p| p.invalidate();
                dirty = true;
                continue;
            }
            if (b == 0x1b) {
                const next = try queue.readByteTimeout(input_fd, submit.cancel, 25);
                if (next == null) {
                    // Genuine lone Esc key.
                    screen.mutex.lockUncancelable(io);
                    defer screen.mutex.unlock(io);
                    if (modal_state == .approval and screen.authorization_waiting and screen.authorization_decision == null) {
                        screen.authorization_decision = .denied;
                        dirty = true;
                        screen.authorization_condition.signal(io);
                    } else if (modal_state == .ask and screen.ask_waiting and !screen.ask_done) {
                        if (screen.ask_typing_other and screen.ask_options.items.len > 0) {
                            screen.ask_typing_other = false;
                            dirty = true;
                        } else {
                            screen.ask_answer = null;
                            screen.ask_done = true;
                            dirty = true;
                            screen.ask_condition.signal(io);
                        }
                    }
                    continue;
                }
                if (next.? == '[') {
                    var csi_buf: [32]u8 = undefined;
                    var csi_len: usize = 0;
                    var final_byte: u8 = 0;
                    while (csi_len < csi_buf.len) {
                        const cb = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse break;
                        if (cb >= 0x40 and cb <= 0x7e) {
                            final_byte = cb;
                            break;
                        }
                        csi_buf[csi_len] = cb;
                        csi_len += 1;
                    }
                    const params = csi_buf[0..csi_len];
                    if (final_byte == '~' and std.mem.eql(u8, params, "200")) {
                        in_paste = true;
                        continue;
                    }
                    if (final_byte == '~' and std.mem.eql(u8, params, "201")) {
                        in_paste = false;
                        continue;
                    }
                    screen.mutex.lockUncancelable(io);
                    defer screen.mutex.unlock(io);
                    if (mouse.Event.parse(final_byte, params)) |event| {
                        if (!in_paste) dirty = screen.handleModalMouse(event) or dirty;
                        continue;
                    }
                    if (modal_state == .approval and screen.authorization_waiting and screen.authorization_decision == null) {
                        if (final_byte == 'A') {
                            screen.auth_selected = if (screen.auth_selected == 0) 3 else screen.auth_selected - 1;
                            dirty = true;
                        } else if (final_byte == 'B') {
                            screen.auth_selected = (screen.auth_selected + 1) % 4;
                            dirty = true;
                        }
                    } else if (modal_state == .ask and screen.ask_waiting and !screen.ask_done) {
                        if (!screen.ask_typing_other) {
                            const total_choices = screen.ask_options.items.len + @intFromBool(screen.ask_allow_other and screen.ask_options.items.len > 0);
                            if (total_choices > 0) {
                                if (final_byte == 'A') {
                                    screen.ask_selected = if (screen.ask_selected == 0) total_choices - 1 else screen.ask_selected - 1;
                                    dirty = true;
                                } else if (final_byte == 'B') {
                                    screen.ask_selected = (screen.ask_selected + 1) % total_choices;
                                    dirty = true;
                                }
                            }
                        } else {
                            switch (final_byte) {
                                'D' => { // Left
                                    if (screen.ask_cursor > 0) {
                                        var pos = screen.ask_cursor - 1;
                                        while (pos > 0 and (screen.ask_input.items[pos] & 0xc0) == 0x80) : (pos -= 1) {}
                                        screen.ask_cursor = pos;
                                        dirty = true;
                                    }
                                },
                                'C' => { // Right
                                    if (screen.ask_cursor < screen.ask_input.items.len) {
                                        var pos = screen.ask_cursor + 1;
                                        while (pos < screen.ask_input.items.len and (screen.ask_input.items[pos] & 0xc0) == 0x80) : (pos += 1) {}
                                        screen.ask_cursor = pos;
                                        dirty = true;
                                    }
                                },
                                'H' => {
                                    screen.ask_cursor = 0;
                                    dirty = true;
                                },
                                'F' => {
                                    screen.ask_cursor = screen.ask_input.items.len;
                                    dirty = true;
                                },
                                '~' => if (std.mem.eql(u8, params, "3") and screen.ask_cursor < screen.ask_input.items.len) {
                                    var end_pos = screen.ask_cursor + 1;
                                    while (end_pos < screen.ask_input.items.len and (screen.ask_input.items[end_pos] & 0xc0) == 0x80) : (end_pos += 1) {}
                                    const rem = screen.ask_input.items.len - end_pos;
                                    if (rem > 0) std.mem.copyForwards(u8, screen.ask_input.items[screen.ask_cursor .. screen.ask_cursor + rem], screen.ask_input.items[end_pos..]);
                                    screen.ask_input.items.len -= (end_pos - screen.ask_cursor);
                                    dirty = true;
                                },
                                else => {},
                            }
                        }
                    }
                    continue;
                } else if (next.? == 'O') {
                    const ss3 = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse continue;
                    screen.mutex.lockUncancelable(io);
                    defer screen.mutex.unlock(io);
                    if (modal_state == .approval and screen.authorization_waiting and screen.authorization_decision == null) {
                        if (ss3 == 'A') {
                            screen.auth_selected = if (screen.auth_selected == 0) 3 else screen.auth_selected - 1;
                            dirty = true;
                        } else if (ss3 == 'B') {
                            screen.auth_selected = (screen.auth_selected + 1) % 4;
                            dirty = true;
                        }
                    } else if (modal_state == .ask and screen.ask_waiting and !screen.ask_done and !screen.ask_typing_other) {
                        const total_choices = screen.ask_options.items.len + @intFromBool(screen.ask_allow_other and screen.ask_options.items.len > 0);
                        if (total_choices > 0) {
                            if (ss3 == 'A') {
                                screen.ask_selected = if (screen.ask_selected == 0) total_choices - 1 else screen.ask_selected - 1;
                                dirty = true;
                            } else if (ss3 == 'B') {
                                screen.ask_selected = (screen.ask_selected + 1) % total_choices;
                                dirty = true;
                            }
                        }
                    }
                    continue;
                }
                continue;
            }
            screen.mutex.lockUncancelable(io);
            defer screen.mutex.unlock(io);
            if (modal_state == .approval and screen.authorization_waiting and screen.authorization_decision == null and !in_paste) {
                switch (b) {
                    'y', 'Y' => if (screen.authorization_visible) {
                        screen.authorization_decision = .approved;
                    },
                    's', 'S' => if (screen.authorization_visible) {
                        screen.authorization_decision = .approved_session;
                    },
                    'a', 'A' => if (screen.authorization_visible) {
                        screen.authorization_decision = .approved_always;
                    },
                    'n', 'N' => screen.authorization_decision = .denied,
                    'k' => {
                        screen.auth_selected = if (screen.auth_selected == 0) 3 else screen.auth_selected - 1;
                        dirty = true;
                    },
                    'j' => {
                        screen.auth_selected = (screen.auth_selected + 1) % 4;
                        dirty = true;
                    },
                    '\r', '\n' => {
                        if (!screen.authorization_visible) {
                            screen.authorization_decision = .denied;
                        } else {
                            screen.authorization_decision = approvalOption(screen.auth_selected);
                        }
                    },
                    else => {},
                }
                if (screen.authorization_decision != null) {
                    dirty = true;
                    screen.authorization_condition.signal(io);
                }
                continue;
            }
            if (modal_state == .ask and screen.ask_waiting and !screen.ask_done) {
                if (!screen.ask_typing_other) {
                    if (!in_paste) {
                        const total_choices = screen.ask_options.items.len + @intFromBool(screen.ask_allow_other and screen.ask_options.items.len > 0);
                        if (b >= '1' and b <= '9') {
                            const idx = b - '1';
                            if (idx < screen.ask_options.items.len) {
                                screen.ask_answer = screen.allocator.dupe(u8, screen.ask_options.items[idx]) catch null;
                                screen.ask_done = true;
                                dirty = true;
                                screen.ask_condition.signal(io);
                            }
                        } else if ((b == '0' or b == 'o' or b == 'O') and screen.ask_allow_other) {
                            screen.ask_typing_other = true;
                            screen.ask_cursor = screen.ask_input.items.len;
                            dirty = true;
                        } else if (b == 'k' and total_choices > 0) {
                            screen.ask_selected = if (screen.ask_selected == 0) total_choices - 1 else screen.ask_selected - 1;
                            dirty = true;
                        } else if (b == 'j' and total_choices > 0) {
                            screen.ask_selected = (screen.ask_selected + 1) % total_choices;
                            dirty = true;
                        } else if (b == '\r' or b == '\n') {
                            if (screen.ask_selected < screen.ask_options.items.len) {
                                screen.ask_answer = screen.allocator.dupe(u8, screen.ask_options.items[screen.ask_selected]) catch null;
                                screen.ask_done = true;
                                dirty = true;
                                screen.ask_condition.signal(io);
                            } else if (screen.ask_allow_other) {
                                screen.ask_typing_other = true;
                                screen.ask_cursor = screen.ask_input.items.len;
                                dirty = true;
                            }
                        }
                    }
                } else {
                    if ((b == '\r' or b == '\n') and !in_paste) {
                        const trimmed_ans = std.mem.trim(u8, screen.ask_input.items, " \t\r\n");
                        if (trimmed_ans.len > 0) {
                            screen.ask_answer = screen.allocator.dupe(u8, trimmed_ans) catch null;
                            screen.ask_done = true;
                            dirty = true;
                            screen.ask_condition.signal(io);
                        }
                    } else if ((b == '\r' or b == '\n') and in_paste) {
                        if (screen.ask_input.items.len < 1024) {
                            screen.ask_input.insert(screen.allocator, screen.ask_cursor, ' ') catch {};
                            screen.ask_cursor += 1;
                            dirty = true;
                        }
                    } else if ((b == 0x7f or b == 0x08) and !in_paste) {
                        if (screen.ask_cursor > 0) {
                            var start_pos = screen.ask_cursor - 1;
                            while (start_pos > 0 and (screen.ask_input.items[start_pos] & 0xc0) == 0x80) : (start_pos -= 1) {}
                            const rem = screen.ask_input.items.len - screen.ask_cursor;
                            if (rem > 0) std.mem.copyForwards(u8, screen.ask_input.items[start_pos .. start_pos + rem], screen.ask_input.items[screen.ask_cursor..]);
                            screen.ask_input.items.len -= (screen.ask_cursor - start_pos);
                            screen.ask_cursor = start_pos;
                            dirty = true;
                        }
                    } else if (b == 0x01 and !in_paste) { // Ctrl-A
                        screen.ask_cursor = 0;
                        dirty = true;
                    } else if (b == 0x05 and !in_paste) { // Ctrl-E
                        screen.ask_cursor = screen.ask_input.items.len;
                        dirty = true;
                    } else if (b == 0x15 and !in_paste) { // Ctrl-U
                        screen.ask_input.clearRetainingCapacity();
                        screen.ask_cursor = 0;
                        dirty = true;
                    } else if (b == 0x17 and !in_paste) { // Ctrl-W delete prev word
                        var pos = screen.ask_cursor;
                        while (pos > 0 and screen.ask_input.items[pos - 1] == ' ') : (pos -= 1) {}
                        while (pos > 0 and screen.ask_input.items[pos - 1] != ' ') : (pos -= 1) {}
                        if (pos < screen.ask_cursor) {
                            const rem = screen.ask_input.items.len - screen.ask_cursor;
                            if (rem > 0) std.mem.copyForwards(u8, screen.ask_input.items[pos .. pos + rem], screen.ask_input.items[screen.ask_cursor..]);
                            screen.ask_input.items.len -= (screen.ask_cursor - pos);
                            screen.ask_cursor = pos;
                            dirty = true;
                        }
                    } else if (b >= 0x20 and screen.ask_input.items.len < 1024) {
                        screen.ask_input.insert(screen.allocator, screen.ask_cursor, b) catch {};
                        screen.ask_cursor += 1;
                        dirty = true;
                    }
                }
            }
            continue;
        }
        if (b != 0x1b) if (submit.conversation_view) |view| view.clearMouseGesture();
        if (submit.conversation_view) |view| view.clearCopiedNotice();

        switch (b) {
            0x03 => {
                if (submit.trigger_cancel) |trig| trig(submit.context);
            },
            0x16 => {
                if (!in_paste and submit.paste_image != null) {
                    pasted_images.paste(io, submit, &editor) catch |err| {
                        if (submit.write_notice) |write| {
                            const message = try submit.allocator.print("zpi: paste image failed: {s}\n", .{@errorName(err)});
                            defer submit.allocator.free(message);
                            try write(submit.context, message);
                        }
                    };
                    dirty = true;
                }
            },
            0x04 => {
                if (editor.buf.items.len > 0) {
                    editor.deleteAtCursor();
                    dirty = true;
                }
            },
            '\r', '\n' => {
                if (in_paste) {
                    try editor.insertSlice("\n");
                    dirty = true;
                    continue;
                }
                if (editor.hasTrailingContinuation()) {
                    editor.buf.items.len -= 1;
                    editor.cursor -= 1;
                    try editor.insertSlice("\n");
                    dirty = true;
                    continue;
                }
                if (th.mode != .none) {
                    try editor.refreshAutocomplete(&popup, io, submit);
                    if (popup.isOpen()) dirty = true;
                    if (try completeWithEnter(&editor, &popup, io, submit)) continue;
                }
                const trimmed = std.mem.trim(u8, editor.buf.items, " \t\r\n");
                if (runBusyCommand(submit, &screen, trimmed) catch |err| blk: {
                    screen.reportRecallError(err);
                    break :blk true;
                }) {
                    try history.push(trimmed);
                    try editor.replaceBuffer("");
                    editor.history_idx = null;
                    popup.clear();
                    dirty = true;
                    continue;
                }
                if (trimmed.len > 0 and followups.len < max_queued_followups) {
                    const plugin = isPluginCommand(trimmed);
                    if (plugin and pasted_images.containsAttachment(trimmed)) {
                        try LiveScreen.writeNoticeErased(&screen, "Remove images before running a plugin command");
                        dirty = true;
                        continue;
                    }
                    if (!plugin and !pasted_images.containsAttachment(trimmed)) try history.push(trimmed);
                    try followups.ensureUnusedCapacity(submit.allocator, 1);
                    followups.appendAssumeCapacity(.{
                        .id = next_followup_id,
                        .text = try submit.allocator.dupe(u8, if (plugin) editor.buf.items else trimmed),
                        .plugin_epoch = if (plugin) currentPluginEpoch(submit) else null,
                    });
                    next_followup_id += 1;
                    try editor.replaceBuffer("");
                    editor.history_idx = null;
                    if (editor.draft) |d| {
                        submit.allocator.free(d);
                        editor.draft = null;
                    }
                    dirty = true;
                } else if (trimmed.len == 0 and editor.buf.items.len > 0) {
                    try editor.replaceBuffer("");
                    dirty = true;
                }
            },
            0x7f, 0x08 => {
                editor.backspace();
                dirty = true;
            },
            0x01 => {
                editor.moveHome();
                dirty = true;
            },
            0x05 => {
                editor.moveEnd();
                dirty = true;
            },
            0x02 => {
                if (editor.buf.items.len == 0) {
                    if (submit.detach_bash) |detach| {
                        if (detach(submit.context)) {
                            try LiveScreen.writeNoticeErased(&screen, "Detaching bash to background...");
                        } else {
                            try LiveScreen.writeNoticeErased(&screen, "No foreground bash running");
                        }
                        dirty = true;
                        continue;
                    }
                }
                editor.moveLeft();
                dirty = true;
            },
            0x06 => {
                editor.moveRight();
                dirty = true;
            },
            0x10 => {
                try editor.moveUpLineOrHistory(history);
                dirty = true;
            },
            0x0e => {
                try editor.moveDownLineOrHistory(history);
                dirty = true;
            },
            0x0c => {
                if (painter) |p| p.invalidate();
                dirty = true;
            },
            0x0f => {
                if (submit.toggle_expand) |toggle| {
                    screen.setToolsExpanded(toggle(submit.context));
                    dirty = true;
                }
            },
            0x13 => {
                const trimmed = std.mem.trim(u8, editor.buf.items, " \t\r\n");
                if (isPluginCommand(trimmed)) {
                    try LiveScreen.writeNoticeErased(&screen, "Use Enter to queue a plugin command");
                    dirty = true;
                    continue;
                }
                if (pasted_images.containsAttachment(trimmed)) {
                    try LiveScreen.writeNoticeErased(&screen, "Use Enter to queue the prompt with images");
                    dirty = true;
                    continue;
                }
                if (trimmed.len > 0) {
                    const active = if (submit.turn_active) |is_active| is_active(submit.context) else false;
                    if (active) {
                        if (submit.push_steering) |steer| {
                            steer(submit.context, trimmed) catch |err| {
                                const message = try std.fmt.allocPrint(submit.allocator, "zpi: steer failed: {s}\n", .{@errorName(err)});
                                defer submit.allocator.free(message);
                                if (submit.write_notice) |write_notice| try write_notice(submit.context, message);
                                dirty = true;
                                continue;
                            };
                            try history.push(trimmed);
                            if (submit.write_notice) |write_notice| try write_notice(submit.context, "Steer queued");
                            try editor.replaceBuffer("");
                            editor.history_idx = null;
                            if (editor.draft) |d| {
                                submit.allocator.free(d);
                                editor.draft = null;
                            }
                            dirty = true;
                        }
                    } else {
                        if (submit.write_notice) |write_notice| try write_notice(submit.context, "zpi: no active turn to steer; use Enter to queue a follow-up\n");
                        dirty = true;
                    }
                }
            },
            0x15 => {
                editor.killToLineStart();
                dirty = true;
            },
            0x0b => {
                editor.killToLineEnd();
                dirty = true;
            },
            0x17 => {
                editor.killWordBack();
                dirty = true;
            },
            '\t' => {
                if (!in_paste) {
                    cols = terminalColumns(output);
                    const completed = if (th.mode == .none)
                        try handleTab(&editor, io, submit, cols, use_sgr, false)
                    else
                        try completeWithTab(&editor, &popup, io, submit);
                    dirty = dirty or completed;
                } else {
                    try editor.insertSlice("\t");
                    dirty = true;
                }
            },
            0x1b => {
                const next = try queue.readByteWithWake(input_fd, wake, 25) orelse {
                    if (submit.conversation_view) |view| view.clearMouseGesture();
                    if (done.isCanceled()) break;
                    if (th.mode != .none and dirty and !in_paste) try editor.refreshAutocomplete(&popup, io, submit);
                    if (popup.isOpen()) {
                        popup.dismiss();
                        dirty = true;
                    } else if (editor.buf.items.len > 0) {
                        try editor.replaceBuffer("");
                        editor.history_idx = null;
                        dirty = true;
                    } else if (submit.trigger_cancel) |trigger| {
                        trigger(submit.context);
                    }
                    continue;
                };
                if (next != '[' and next != 'O') if (submit.conversation_view) |view| view.clearMouseGesture();
                switch (next) {
                    '\r', '\n' => {
                        try editor.insertSlice("\n");
                        dirty = true;
                    },
                    'b' => {
                        editor.moveWordLeft();
                        dirty = true;
                    },
                    'f' => {
                        editor.moveWordRight();
                        dirty = true;
                    },
                    0x1b => {
                        if (submit.conversation_view) |view| view.mouse_gesture = null;
                        const third = try queue.readByteWithWake(input_fd, wake, 25) orelse continue;
                        if (third == '[' or third == 'O') {
                            const fourth = try queue.readByteWithWake(input_fd, wake, 25) orelse continue;
                            if (fourth == 'A') {
                                restoreFollowupsToEditor(&editor, followups, submit) catch |err| screen.reportRecallError(err);
                                dirty = true;
                            }
                        }
                    },
                    'O' => {
                        if (submit.conversation_view) |view| view.mouse_gesture = null;
                        const code = try queue.readByteWithWake(input_fd, wake, 25) orelse continue;
                        switch (code) {
                            'H' => {
                                editor.moveHome();
                                dirty = true;
                            },
                            'F' => {
                                editor.moveEnd();
                                dirty = true;
                            },
                            'A' => {
                                if (th.mode != .none and !in_paste) {
                                    try moveCompletionOrHistory(&editor, &popup, io, submit, history, .up);
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (th.mode != .none and !in_paste) {
                                    try moveCompletionOrHistory(&editor, &popup, io, submit, history, .down);
                                } else {
                                    try editor.moveDownLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'C' => {
                                editor.moveRight();
                                dirty = true;
                            },
                            'D' => {
                                editor.moveLeft();
                                dirty = true;
                            },
                            else => {},
                        }
                    },
                    '[' => {
                        var seq: [32]u8 = undefined;
                        var slen: usize = 0;
                        var final_byte: ?u8 = null;
                        while (slen < seq.len) {
                            const c = try queue.readByteWithWake(input_fd, wake, 25) orelse break;
                            if (c >= 0x40 and c <= 0x7e) {
                                final_byte = c;
                                break;
                            }
                            seq[slen] = c;
                            slen += 1;
                        }
                        const params = seq[0..slen];
                        if (!in_paste) if (final_byte) |fin| {
                            if (try screen.handleScrollKey(fin, params, submit, &editor, &popup, !dirty, followups)) {
                                dirty = true;
                                continue;
                            }
                        };
                        if (submit.conversation_view) |view| view.clearMouseGesture();
                        if (final_byte) |fin| switch (fin) {
                            'A' => {
                                if (std.mem.eql(u8, params, "1;3")) {
                                    restoreFollowupsToEditor(&editor, followups, submit) catch |err| screen.reportRecallError(err);
                                } else {
                                    if (th.mode != .none and !in_paste) {
                                        try moveCompletionOrHistory(&editor, &popup, io, submit, history, .up);
                                    } else {
                                        try editor.moveUpLineOrHistory(history);
                                    }
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (std.mem.eql(u8, params, "1;3")) {
                                    recallOldestSteering(&editor, followups, submit) catch |err| screen.reportRecallError(err);
                                } else if (th.mode != .none and !in_paste) {
                                    try moveCompletionOrHistory(&editor, &popup, io, submit, history, .down);
                                } else {
                                    try editor.moveDownLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'C' => {
                                if (std.mem.eql(u8, params, "1;5") or std.mem.eql(u8, params, "1;3")) editor.moveWordRight() else editor.moveRight();
                                dirty = true;
                            },
                            'D' => {
                                if (std.mem.eql(u8, params, "1;5") or std.mem.eql(u8, params, "1;3")) editor.moveWordLeft() else editor.moveLeft();
                                dirty = true;
                            },
                            'H' => {
                                editor.moveHome();
                                dirty = true;
                            },
                            'F' => {
                                editor.moveEnd();
                                dirty = true;
                            },
                            'u' => {
                                if (std.mem.eql(u8, params, "13;2") or std.mem.eql(u8, params, "13;3")) {
                                    try editor.insertSlice("\n");
                                    dirty = true;
                                }
                            },
                            '~' => {
                                if (std.mem.eql(u8, params, "200")) {
                                    in_paste = true;
                                    editor.paste_start = editor.cursor;
                                    popup.clear();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "201")) {
                                    in_paste = false;
                                    try editor.finishPaste();
                                    popup.clear();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "3")) {
                                    editor.deleteAtCursor();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "1") or std.mem.eql(u8, params, "7")) {
                                    editor.moveHome();
                                    dirty = true;
                                } else if (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8")) {
                                    editor.moveEnd();
                                    dirty = true;
                                }
                            },
                            else => {},
                        };
                    },
                    else => {},
                }
            },
            else => {
                if (b >= 0x20 and b < 0x7f) {
                    editor.insertSlice(&.{b}) catch {};
                    dirty = true;
                } else if (b >= 0xc2 and b <= 0xf4) {
                    const expected_len = std.unicode.utf8ByteSequenceLength(b) catch continue;
                    var utf8_buf: [4]u8 = undefined;
                    utf8_buf[0] = b;
                    var ok = true;
                    for (1..expected_len) |idx| {
                        const cb = try queue.readByteWithWake(input_fd, wake, 25) orelse {
                            ok = false;
                            break;
                        };
                        if ((cb & 0xc0) != 0x80) {
                            ok = false;
                            break;
                        }
                        utf8_buf[idx] = cb;
                    }
                    if (ok and std.unicode.utf8ValidateSlice(utf8_buf[0..expected_len])) {
                        editor.insertSlice(utf8_buf[0..expected_len]) catch {};
                        dirty = true;
                    }
                }
            },
        }
    }

    thread.join();
    joined = true;
    submit.status_transport.report(io, output, .idle);
    try screen.clearOverlay();
    if (submit.cancel) |token| if (token.isShutdown()) return;
    if (submit.apply_pending_model) |apply| apply(submit.context);

    if (submit.drain_steering) |drain| {
        const leftover = drain(submit.context, submit.allocator) catch &.{};
        if (leftover.len > 0) {
            errdefer {
                for (leftover) |item| submit.allocator.free(item);
                submit.allocator.free(leftover);
            }
            try followups.ensureUnusedCapacity(submit.allocator, leftover.len);
            for (leftover, 0..) |item, i| {
                followups.insertAssumeCapacity(i, .{ .id = next_followup_id, .text = item });
                next_followup_id += 1;
            }
            submit.allocator.free(leftover);
        }
    }

    if (worker.err) |err| {
        try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
        carried_draft.* = if (initial_phase == .tool)
            (if (editor.buf.items.len > 0) try submit.allocator.dupe(u8, editor.buf.items) else null)
        else
            try buildCarriedDraft(submit.allocator, followups, editor.buf.items);
    } else {
        try collectBgNotifications(submit, io, output, bg_queue, false);
        if (editor.buf.items.len > 0) {
            carried_draft.* = try submit.allocator.dupe(u8, editor.buf.items);
        }
    }
}

test "pendingLineRows tracks wrapped text and ignores CSI SGR sequences" {
    try std.testing.expectEqual(@as(usize, 0), pendingLineRows("0123456789", 10));
    try std.testing.expectEqual(@as(usize, 1), pendingLineRows("0123456789a", 10));
    try std.testing.expectEqual(@as(usize, 0), pendingLineRows("\x1b[2m0123456789\x1b[0m", 10));
    try std.testing.expectEqual(@as(usize, 1), pendingLineRows("\x1b[2m中文中文中文\x1b[0m", 10));
}

test "restoreFollowupsToEditor and buildCarriedDraft preserve queued items and draft" {
    const a = std.testing.allocator;
    var followups: Followups = .empty;
    defer {
        for (followups.items(.text)) |item| a.free(item);
        followups.deinit(a);
    }
    try followups.append(a, .{ .text = try a.dupe(u8, "first") });
    try followups.append(a, .{ .text = try a.dupe(u8, "second") });

    var editor = EditorState{ .allocator = a };
    defer editor.deinit();
    try editor.insertSlice("draft");

    try restoreFollowupsToEditor(&editor, &followups, .{ .allocator = a, .context = undefined, .run = undefined });
    try std.testing.expectEqual(@as(usize, 0), followups.len);
    try std.testing.expectEqualStrings("first\n\nsecond\n\ndraft", editor.buf.items);

    try followups.append(a, .{ .text = try a.dupe(u8, "queued") });
    const carried = (try buildCarriedDraft(a, &followups, "wip")).?;
    defer a.free(carried);
    try std.testing.expectEqual(@as(usize, 0), followups.len);
    try std.testing.expectEqualStrings("queued\n\nwip", carried);
}

test "renderLiveOverlayFrame clips queued previews and tracks multiline draft cursor" {
    const a = std.testing.allocator;
    var editor = EditorState{ .allocator = a };
    defer editor.deinit();

    const empty = try renderLiveOverlayFrame(a, &editor, &.{}, 80, false);
    defer a.free(empty.bytes);
    try std.testing.expectEqual(@as(usize, 0), empty.bytes.len);

    const queued = [_][]const u8{
        "first 中文日本語",
        "second",
        "third",
        "fourth",
        "fifth",
    };
    const q_only = try renderLiveOverlayFrame(a, &editor, &queued, 24, false);
    defer a.free(q_only.bytes);
    try std.testing.expect(std.mem.indexOf(u8, q_only.bytes, "[queued 1] first 中文") != null);
    try std.testing.expect(std.mem.indexOf(u8, q_only.bytes, "(+1 more queued)") != null);
    try std.testing.expect(std.mem.indexOf(u8, q_only.bytes, "Alt+Up edit queued") != null);
    try std.testing.expectEqual(@as(usize, 5), q_only.cursor_row);

    try editor.insertSlice("line1\nline2");
    editor.moveLeft();
    const with_draft = try renderLiveOverlayFrame(a, &editor, &queued, 40, false);
    defer a.free(with_draft.bytes);
    try std.testing.expect(std.mem.indexOf(u8, with_draft.bytes, "> line1\n  line2") != null);
    try std.testing.expectEqual(@as(usize, 6), with_draft.cursor_row);

    const with_rules = try renderLiveOverlayFrame(a, &editor, &.{}, 20, true);
    defer a.free(with_rules.bytes);
    try std.testing.expect(std.mem.indexOf(u8, with_rules.bytes, "───────────────────") != null);
    try std.testing.expectEqual(@as(usize, 2), with_rules.cursor_row);

    try editor.replaceBuffer("");
    const loader = "Working...";
    const status = [_][]const u8{ "cwd/status", "provider/model" };
    const busy = try renderLiveOverlayFrameWithChrome(a, &editor, &.{}, 20, true, theme.Theme.init(.ansi16), loader, &status, &.{});
    defer a.free(busy.bytes);
    try std.testing.expect(std.mem.indexOf(u8, busy.bytes, "Working...\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy.bytes, "\x1b[36m>\x1b[0m ") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy.bytes, "cwd/status\r\nprovider/model") != null);
    try std.testing.expectEqual(@as(usize, 2), busy.cursor_row);
    try std.testing.expect(std.mem.endsWith(u8, busy.bytes, "\x1b[3A\r\x1b[2C"));

    const plain = try renderLiveOverlayFrameWithChrome(a, &editor, &.{}, 20, false, theme.Theme.init(.none), loader, &.{}, &.{});
    defer a.free(plain.bytes);
    try std.testing.expectEqualStrings("Working...\r\n> ", plain.bytes);
    try std.testing.expectEqual(@as(usize, 1), plain.cursor_row);
}

test "topVisibleLineId hides pinned user prompt when transcript fits within viewport" {
    const a = std.testing.allocator;
    var view = ConversationView.init(a);
    defer view.deinit();

    try view.appendUserMessage("short prompt", "pad\n> short prompt\npad\n", 1);
    try view.appendText("assistant line 1\nassistant line 2\n");
    try view.layoutTools(60);

    const candidate = view.pinnedUserForPage().?;
    try std.testing.expectEqualStrings("short prompt", candidate.text);

    // Fits comfortably in 20 rows: candidate is already visible (not strictly above top_id).
    const top_large = (try topVisibleLineId(a, &view, 60, 20)).?;
    try std.testing.expect(candidate.row >= top_large);

    // Push enough output so candidate scrolls off a 4-row body: candidate is now strictly above top_id.
    try view.appendText("line 3\nline 4\nline 5\nline 6\nline 7\n");
    const top_small = (try topVisibleLineId(a, &view, 60, 4)).?;
    try std.testing.expect(candidate.row < top_small);
}

fn titleProjectName(cwd_opt: ?[]const u8) []const u8 {
    const cwd = cwd_opt orelse return "";
    const trimmed = std.mem.trimEnd(u8, cwd, "/");
    if (trimmed.len == 0) return "";
    return std.fs.path.basename(trimmed);
}

fn reportWindowTitle(
    transport: program_status.Transport,
    io: std.Io,
    output: std.Io.File,
    state: program_status.State,
    project: []const u8,
) void {
    if (transport == .disabled) return;
    var buf: [128]u8 = undefined;
    const prefix = switch (state) {
        .idle => "",
        .working => "⠋ ",
        .permission, .question, .auth => "! ",
        .clear => {
            transport.setTitle(io, output, "");
            return;
        },
    };
    const title = if (project.len > 0)
        std.fmt.bufPrint(&buf, "{s}zpi · {s}", .{ prefix, project }) catch "zpi"
    else
        std.fmt.bufPrint(&buf, "{s}zpi", .{prefix}) catch "zpi";
    transport.setTitle(io, output, title);
}

const PromptCardSpec = struct {
    title: []const u8,
    is_permission: bool = false,
    body_lines: []const []const u8,
    options: []const []const u8,
    selected: usize = 0,
    show_other: bool = false,
    typing_other: bool = false,
    input_text: []const u8 = "",
    input_cursor: usize = 0,
    footer: []const u8 = "",
};

fn firstCardOptionRow(body_len: usize) usize {
    return 1 + body_len + @intFromBool(body_len > 0);
}

fn approvalOption(index: usize) agent.security.ApprovalOutcome {
    return switch (index) {
        0 => .approved,
        1 => .approved_session,
        2 => .approved_always,
        else => .denied,
    };
}

fn appendBoxRowAlloc(
    a: std.mem.Allocator,
    th: theme.Theme,
    inner_width: usize,
    content_ansi: []const u8,
    content_cols: usize,
    border_role: theme.ColorSpec,
) ![]u8 {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(a);
    const vbar = if (th.mode == .none) "|" else "│";
    try th.paint(&row, a, border_role, vbar);
    try row.append(a, ' ');
    try row.appendSlice(a, content_ansi);
    const pad = inner_width -| content_cols;
    var i: usize = 0;
    while (i < pad) : (i += 1) try row.append(a, ' ');
    try row.append(a, ' ');
    try th.paint(&row, a, border_role, vbar);
    return row.toOwnedSlice(a);
}

fn renderFramedPromptCardAlloc(
    a: std.mem.Allocator,
    th: theme.Theme,
    max_cols_raw: usize,
    spec: PromptCardSpec,
) ![][]u8 {
    const box_cols = @max(@as(usize, 28), @min(max_cols_raw, 76));
    const inner_width = box_cols -| 4;
    const border_role = if (spec.is_permission) theme.Theme.warn else theme.Theme.accent;
    const hbar = if (th.mode == .none) "-" else "─";
    const tl = if (th.mode == .none) "+" else "╭";
    const tr = if (th.mode == .none) "+" else "╮";
    const bl = if (th.mode == .none) "+" else "╰";
    const br = if (th.mode == .none) "+" else "╯";

    var rows: std.ArrayList([]u8) = .empty;

    // Top border with title: ╭─ ? Question ─────────╮
    {
        var top: std.ArrayList(u8) = .empty;
        try th.appendOpen(&top, a, border_role);
        try top.appendSlice(a, tl);
        try top.appendSlice(a, hbar);
        try th.appendClose(&top, a);
        try top.append(a, ' ');
        try th.paint(&top, a, border_role, spec.title);
        try top.append(a, ' ');
        const title_cols = terminal.visibleWidth(spec.title);
        const used = 4 + title_cols;
        const fill = (box_cols -| 1) -| used;
        try th.appendOpen(&top, a, border_role);
        var i: usize = 0;
        while (i < fill) : (i += 1) try top.appendSlice(a, hbar);
        try top.appendSlice(a, tr);
        try th.appendClose(&top, a);
        try rows.append(a, try top.toOwnedSlice(a));
    }

    // Body lines (question / target summary)
    for (spec.body_lines) |raw_ln| {
        const safe_ln = try terminal.safeUtf8Alloc(a, raw_ln);
        defer a.free(safe_ln);
        var clipped: std.ArrayList(u8) = .empty;
        defer clipped.deinit(a);
        const w = try terminal.appendTruncatedAnsi(&clipped, a, safe_ln, inner_width, "...");
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, clipped.items, w, border_role));
    }

    // Blank spacer before options/input
    if (spec.body_lines.len > 0 and (spec.options.len > 0 or spec.typing_other)) {
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, "", 0, border_role));
    }

    // Options list
    const marker_active = if (th.mode == .none) "> " else "▸ ";
    const marker_idle = "  ";
    for (spec.options, 0..) |opt, idx| {
        const active = !spec.typing_other and spec.selected == idx;
        var opt_line: std.ArrayList(u8) = .empty;
        defer opt_line.deinit(a);
        if (active) {
            try th.paint(&opt_line, a, border_role, marker_active);
        } else {
            try opt_line.appendSlice(a, marker_idle);
        }
        const raw_label = if (opt.len > 0 and opt[0] == '[')
            try a.dupe(u8, opt)
        else
            try std.fmt.allocPrint(a, "{d}) {s}", .{ idx + 1, opt });
        defer a.free(raw_label);
        const avail = inner_width -| 2;
        var clipped_lbl: std.ArrayList(u8) = .empty;
        defer clipped_lbl.deinit(a);
        _ = try terminal.appendTruncatedAnsi(&clipped_lbl, a, raw_label, avail, "...");
        if (active) {
            try th.paint(&opt_line, a, theme.Theme.tool_header, clipped_lbl.items);
        } else {
            try opt_line.appendSlice(a, clipped_lbl.items);
        }
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, opt_line.items, terminal.visibleWidth(opt_line.items), border_role));
    }

    // "Other (type custom answer)" option when allowed alongside preset choices
    if (spec.show_other) {
        const active = !spec.typing_other and spec.selected == spec.options.len;
        var opt_line: std.ArrayList(u8) = .empty;
        defer opt_line.deinit(a);
        if (active) {
            try th.paint(&opt_line, a, border_role, marker_active);
            try th.paint(&opt_line, a, theme.Theme.tool_header, "0) Other (type custom answer)");
        } else {
            try opt_line.appendSlice(a, marker_idle);
            try th.paint(&opt_line, a, theme.Theme.muted, "0) Other (type custom answer)");
        }
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, opt_line.items, terminal.visibleWidth(opt_line.items), border_role));
    }

    // Custom answer input row
    if (spec.typing_other) {
        var inp: std.ArrayList(u8) = .empty;
        defer inp.deinit(a);
        try th.paint(&inp, a, border_role, "Answer> ");
        const safe_in = try terminal.safeUtf8Alloc(a, spec.input_text);
        defer a.free(safe_in);
        const cur = @min(spec.input_cursor, safe_in.len);
        const before = safe_in[0..cur];
        const after = safe_in[cur..];
        const max_in_cols = inner_width -| 9;
        var displayed: std.ArrayList(u8) = .empty;
        defer displayed.deinit(a);
        // Keep the cursor visible when input exceeds inner width.
        var before_slice = before;
        while (terminal.visibleWidth(before_slice) > max_in_cols and before_slice.len > 0) {
            const step = std.unicode.utf8ByteSequenceLength(before_slice[0]) catch 1;
            before_slice = before_slice[@min(step, before_slice.len)..];
        }
        try displayed.appendSlice(a, before_slice);
        if (th.mode != .none) {
            if (after.len > 0) {
                const step = std.unicode.utf8ByteSequenceLength(after[0]) catch 1;
                const ch = after[0..@min(step, after.len)];
                try displayed.appendSlice(a, "\x1b[7m");
                try displayed.appendSlice(a, ch);
                try displayed.appendSlice(a, "\x1b[0m");
                const rem_cols = max_in_cols -| (terminal.visibleWidth(before_slice) + terminal.visibleWidth(ch));
                _ = try terminal.appendTruncatedAnsi(&displayed, a, after[@min(step, after.len)..], rem_cols, "");
            } else {
                try displayed.appendSlice(a, "\x1b[7m \x1b[0m");
            }
        } else {
            try displayed.append(a, '_');
            const rem_cols = max_in_cols -| (terminal.visibleWidth(before_slice) + 1);
            _ = try terminal.appendTruncatedAnsi(&displayed, a, after, rem_cols, "");
        }
        try inp.appendSlice(a, displayed.items);
        var inp_clipped: std.ArrayList(u8) = .empty;
        defer inp_clipped.deinit(a);
        const iw = try terminal.appendTruncatedAnsi(&inp_clipped, a, inp.items, inner_width, "");
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, inp_clipped.items, iw, border_role));
    }

    // Footer hint line
    if (spec.footer.len > 0) {
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, "", 0, border_role));
        var clipped_footer: std.ArrayList(u8) = .empty;
        defer clipped_footer.deinit(a);
        _ = try terminal.appendTruncatedAnsi(&clipped_footer, a, spec.footer, inner_width, "...");
        var fbuf: std.ArrayList(u8) = .empty;
        defer fbuf.deinit(a);
        try th.paint(&fbuf, a, theme.Theme.muted, clipped_footer.items);
        try rows.append(a, try appendBoxRowAlloc(a, th, inner_width, fbuf.items, terminal.visibleWidth(fbuf.items), border_role));
    }

    // Bottom border
    {
        var bot: std.ArrayList(u8) = .empty;
        try th.appendOpen(&bot, a, border_role);
        try bot.appendSlice(a, bl);
        var i: usize = 0;
        while (i < box_cols -| 2) : (i += 1) try bot.appendSlice(a, hbar);
        try bot.appendSlice(a, br);
        try th.appendClose(&bot, a);
        try rows.append(a, try bot.toOwnedSlice(a));
    }

    return rows.toOwnedSlice(a);
}

test "detectInteractiveTtyShell identifies sudo, editors, and explicit tty prefix" {
    const s1 = detectInteractiveTtyShell("sudo apt update");
    try std.testing.expect(s1.interactive);
    try std.testing.expectEqualStrings("sudo apt update", s1.exec_cmd);

    const s2 = detectInteractiveTtyShell("LANG=C sudo -v");
    try std.testing.expect(s2.interactive);

    const s3 = detectInteractiveTtyShell("tty bash");
    try std.testing.expect(s3.interactive);
    try std.testing.expectEqualStrings("bash", s3.exec_cmd);

    const s4 = detectInteractiveTtyShell("git status");
    try std.testing.expect(!s4.interactive);
    try std.testing.expectEqualStrings("git status", s4.exec_cmd);
}

test "renderFramedPromptCardAlloc renders highlighted options and custom input cursor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const opts = [_][]const u8{ "Allow for session", "Allow & save to settings.json", "Deny" };
    const body = [_][]const u8{"Tool `read` requested access to /outside/data.txt"};
    const lines = try renderFramedPromptCardAlloc(a, theme.Theme.init(.truecolor), 80, .{
        .title = "! External Path Access",
        .is_permission = true,
        .body_lines = &body,
        .options = &opts,
        .selected = 1,
        .show_other = false,
        .typing_other = false,
        .footer = "↑↓ move · Enter select · Esc cancel",
    });
    try std.testing.expect(lines.len >= 7);
    const joined = try std.mem.join(a, "\n", lines);
    const plain = try terminal.stripAnsi(a, joined);
    try std.testing.expect(std.mem.indexOf(u8, plain, "╭─ ! External Path Access ") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "▸ 2) Allow & save to settings.json") != null);
}

test {
    _ = approval_util;
    _ = commands_util;
}
