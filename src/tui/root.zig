//! Regular terminal UI with Zig-native raw-mode line editing, UTF-8 cursor
//! navigation, in-session history, multi-line input, and /command / @path Tab
//! completion. Preserves terminal scrollback (never enters alternate screen)
//! and restores termios attributes before every command turn or exit.
const std = @import("std");
const agent = @import("agent");
pub const program_status = @import("program_status.zig");
pub const approval_util = @import("approval.zig");
pub const commands_util = @import("commands.zig");
const fullscreen_render = @import("fullscreen_render.zig");
const pickers = @import("pickers.zig");
const command_palette = @import("command_palette.zig");
const prompt_overlay = @import("components/prompt_overlay.zig");
pub const terminal = @import("terminal.zig");
pub const theme = @import("theme.zig");
pub const renderer = @import("renderer.zig");
pub const components = struct {
    pub const text_selection = @import("text_selection.zig");
    pub const markdown = @import("components/markdown.zig");
    pub const diff_view = @import("components/diff_view.zig");
    pub const message = @import("components/message.zig");
    pub const tool_card = @import("components/tool_card.zig");
    pub const command_card = @import("components/command_card.zig");
    pub const chrome = @import("components/chrome.zig");
    pub const select_list = @import("components/select_list.zig");
    pub const dialog = @import("components/dialog.zig");
    pub const autocomplete = @import("components/autocomplete.zig");
    pub const search = @import("components/search.zig");
    pub const conversation_view = @import("components/conversation_view.zig");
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
const mouse = @import("mouse.zig");
const pending_message = @import("pending_message.zig");
pub const PendingPreview = pending_message.Preview;
pub const TaskItem = @import("task_drawer.zig").Item;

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

fn writeThemedCommandText(
    allocator: std.mem.Allocator,
    io: std.Io,
    output: std.Io.File,
    view: ?*ConversationView,
    th: theme.Theme,
    text: []const u8,
) !void {
    if (th.mode == .none) return writeConversationText(io, output, view, text);
    const styled = try components.command_card.formatStructuredOutputAlloc(allocator, th, text);
    defer allocator.free(styled);
    try writeConversationText(io, output, view, styled);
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
    _ = mouse_interaction;
    _ = components.text_selection;
    _ = @import("transcript_copy.zig");
    _ = prompt_card;
    _ = approval_util;
    _ = commands_util;
    _ = pasted_images_mod;
    _ = startup_banner;
    _ = live_screen;
}

const fullscreenChromeLayout = fullscreen_render.fullscreenChromeLayout;
const topVisibleLineId = fullscreen_render.topVisibleLineId;
const renderFullscreenConversation = fullscreen_render.renderFullscreenConversation;
const copiedNoticeRow = fullscreen_render.copiedNoticeRow;
const appendPinnedUserRow = fullscreen_render.appendPinnedUserRow;
const appendFullscreenRow = fullscreen_render.appendFullscreenRow;
const appendToolPanelRow = fullscreen_render.appendToolPanelRow;

const mouse_interaction = @import("mouse_interaction.zig");
const TranscriptMouse = mouse_interaction.TranscriptMouse;
const mouseMatchesFrame = mouse_interaction.mouseMatchesFrame;
const placePromptCursor = mouse_interaction.placePromptCursor;
const handleDrawerMouse = mouse_interaction.handleDrawerMouse;
const handleTranscriptMouse = mouse_interaction.handleTranscriptMouse;
const cancelTranscriptGesture = mouse_interaction.cancelTranscriptGesture;
const navigateWithMouse = mouse_interaction.navigateWithMouse;

pub const max_osc52_bytes: usize = 100 * 1024;

/// Fallback clipboard write via OSC 52 (`ESC ] 52 ; c ; <base64> BEL`), which
/// works natively over WSLg / Windows Terminal, Ghostty, iTerm2, Kitty, WezTerm,
/// and SSH without requiring `wl-copy` or `xclip`.
pub fn writeOsc52Clipboard(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, text: []const u8) !bool {
    if (text.len == 0 or text.len > max_osc52_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    if (!(file.isTty(io) catch false)) return false;
    const encoded_len = std.base64.standard.Encoder.calcSize(text.len);
    const buf = try allocator.alloc(u8, 7 + encoded_len + 1);
    defer allocator.free(buf);
    @memcpy(buf[0..7], "\x1b]52;c;");
    _ = std.base64.standard.Encoder.encode(buf[7 .. 7 + encoded_len], text);
    buf[7 + encoded_len] = 0x07;
    file.writeStreamingAll(io, buf) catch return false;
    return true;
}

pub fn copyTextSelection(submit: Submit, screen: ScreenIo, text: []u8) !bool {
    defer submit.allocator.free(text);
    const failed_err: ?anyerror = blk: {
        if (submit.copy_selection) |copy| {
            copy(submit.context, text) catch |err| break :blk err;
            return true;
        }
        break :blk error.ClipboardUnavailable;
    };
    if (failed_err) |err| {
        if (err != error.InvalidClipboardPayload) {
            if (writeOsc52Clipboard(submit.allocator, screen.io, screen.file, text) catch false) {
                return true;
            }
        }
        if (submit.conversation_view) |view| {
            if (!view.clipboard_warned) {
                view.clipboard_warned = true;
                const msg = switch (err) {
                    error.ClipboardUnavailable => "Clipboard unavailable (install wl-copy / xclip)",
                    error.ClipboardTimeout => "Clipboard helper timed out",
                    error.InvalidClipboardPayload => "Selection too large or invalid UTF-8",
                    else => "Failed to copy selection to clipboard",
                };
                view.showNotice(msg, std.Io.Timestamp.now(screen.io, .awake).toMilliseconds());
            }
            return false;
        }
        try screen.writeStderr(switch (err) {
            error.ClipboardUnavailable => "zpi: clipboard unavailable. Check Win32 clipboard (Windows), pbcopy (macOS), or wl-copy / xclip (Linux).\n",
            error.ClipboardTimeout => "zpi: clipboard helper timed out\n",
            error.InvalidClipboardPayload => "zpi: selected text is too large or is not valid UTF-8\n",
            else => "zpi: failed to copy selection to clipboard\n",
        });
        return false;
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

const max_prompt_bytes = editor_module.max_prompt_bytes;
pub const max_queued_followups: usize = 32;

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

const startup_banner = @import("startup_banner.zig");
pub const StartupInfo = startup_banner.StartupInfo;
const renderStartupBanner = startup_banner.renderStartupBanner;
const renderChangelogBlock = startup_banner.renderChangelogBlock;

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
    load_older_history: ?*const fn (*anyopaque, *ConversationView) anyerror!bool = null,
    load_newer_history: ?*const fn (*anyopaque, *ConversationView) anyerror!bool = null,
    render_latest_history: ?*const fn (*anyopaque, *ConversationView) anyerror!bool = null,
    render_all_history: ?*const fn (*anyopaque, *ConversationView) anyerror!bool = null,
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
    plan_mode_active: bool = false,
    thinking_level: []const u8 = "off",
    context_mode: []const u8 = "auto",
    sandbox_mode: []const u8 = "off",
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
        error.ClipboardUnavailable => "zpi: clipboard unavailable. Check Win32 clipboard (Windows), pbcopy (macOS), or install wl-copy / xclip and check your display session (Linux).\n",
        error.ClipboardTimeout => "zpi: clipboard helper timed out. Check your display session and try again.\n",
        error.InvalidClipboardPayload => "zpi: reply is too large or is not valid UTF-8\n",
        else => "zpi: copy failed. Check your clipboard helper and display session.\n",
    });
    try screen.writeStderr("Copied last assistant reply to clipboard.\n");
}

fn runLocalCommand(io: std.Io, input_fd: std.Io.File.Handle, output: std.Io.File, queue: *InputQueue, submit: Submit, allocator: std.mem.Allocator, plugin_name: ?[]const u8, command: []const u8) !agent.ToolResult {
    const original = try enterRawMode(input_fd);
    defer terminal.restore(input_fd, original) catch {};
    // Disable SGR mouse reporting while a local `!` or plugin command runs so
    // mouse motion/wheel sequences never send `0x1b` into the cancel watcher.
    if (submit.fullscreen) output.writeStreamingAll(io, mouse.disable) catch {};
    defer if (submit.fullscreen) output.writeStreamingAll(io, mouse.enable) catch {};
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
        if (queue.eof or key == 0x03) {
            if (submit.trigger_cancel) |trigger| trigger(submit.context);
        } else if (key == 0x1b) {
            // Only treat a standalone Esc (no trailing escape-sequence bytes
            // within 25 ms) as cancel; discard any in-flight CSI/SS3/mouse
            // sequence completely so trailing bytes never pollute the prompt.
            if (try queue.readByteTimeout(input_fd, wake, 25)) |next| {
                if (next == '[') {
                    var seq: [32]u8 = undefined;
                    var slen: usize = 0;
                    var final_byte: ?u8 = null;
                    var consumed: usize = 0;
                    while (consumed < 64) : (consumed += 1) {
                        const c = try queue.readByteTimeout(input_fd, wake, 25) orelse break;
                        if (c >= 0x40 and c <= 0x7e) {
                            final_byte = c;
                            break;
                        }
                        if (slen < seq.len) {
                            seq[slen] = c;
                            slen += 1;
                        }
                    }
                    if (final_byte) |fin| {
                        if (mouse.EnhancedKey.parse(fin, seq[0..slen])) |ek| {
                            if (ek == .escape or (ek == .byte and ek.byte == 0x03)) {
                                if (submit.trigger_cancel) |trigger| trigger(submit.context);
                            }
                        }
                    }
                } else if (next == 'O') {
                    _ = try queue.readByteTimeout(input_fd, wake, 25);
                }
            } else if (!done.isCanceled()) {
                if (submit.trigger_cancel) |trigger| trigger(submit.context);
            }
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
    defer if (alternate_screen) output.writeStreamingAll(io, mouse.enhanced_keys_disable ++ mouse.disable ++ "\x1b[?2004l\x1b[?1049l") catch {};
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
        const transient_output_start: ?usize = if (submit.fullscreen and submit.conversation_view != null and commands_util.clearsLocalCommandOutput(text)) blk: {
            _ = submit.conversation_view.?.clearTransientOutput(std.Io.Timestamp.now(io, .awake).toMilliseconds());
            try submit.conversation_view.?.flush();
            break :blk submit.conversation_view.?.end();
        } else null;
        defer if (transient_output_start) |start| {
            const view = submit.conversation_view.?;
            if (view.end() > start or view.pending.items.len > 0) {
                var command_failed = std.mem.startsWith(u8, view.pending.items, "zpi:");
                var row = start;
                while (!command_failed and row < view.end()) : (row += 1) {
                    if (view.lineAt(row)) |line| command_failed = std.mem.startsWith(u8, line, "zpi:");
                }
                if (command_failed) {
                    view.showNotice("Command failed", std.Io.Timestamp.now(io, .awake).toMilliseconds());
                } else {
                    view.flush() catch {};
                    const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
                    view.armTransientOutput(start, now, 4500);
                    view.showNotice("Command output clears in 4s", now);
                }
            }
        };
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
                const result = runLocalCommand(io, input.handle, output, &queue, submit, scratch.allocator(), command.name, command.arguments) catch |err| {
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
                    try tc.write(mouse.enhanced_keys_disable ++ mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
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
                const shell = try @import("platform").shell.Shell.native();
                const invocation = try shell.command(submit.allocator, tty_check.exec_cmd, null);
                defer invocation.deinit(submit.allocator);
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
                    try output.writeStreamingAll(io, mouse.enhanced_keys_disable ++ mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
                    painter.invalidate();
                }
                const header = try std.fmt.allocPrint(submit.allocator, "\r\n[zpi interactive shell] $ {s}\r\n", .{tty_check.exec_cmd});
                defer submit.allocator.free(header);
                try output.writeStreamingAll(io, header);

                var exit_code: ?u32 = null;
                var spawn_failed = false;
                if (std.process.spawn(io, .{
                    .argv = invocation.argv(),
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
                        const n = input.readStreaming(io, &.{&line_byte}) catch break;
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
                try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, summary);
                if (!excluded) {
                    const context_text = if (exit_code) |code|
                        try submit.allocator.print("User ran interactive host shell command: {s}\nExit code: {d} (interactive TTY output was shown directly to the user).", .{ tty_check.exec_cmd, code })
                    else
                        try submit.allocator.print("User ran interactive host shell command: {s}\n(completed on host TTY).", .{tty_check.exec_cmd});
                    defer submit.allocator.free(context_text);
                    if (submit.record_user_shell) |record| try record(submit.context, context_text);
                    try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, "[command summary added to conversation context]\n");
                } else {
                    try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, "[command excluded from agent context]\n");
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
            const result = runLocalCommand(io, input.handle, output, &queue, submit, scratch.allocator(), null, command) catch |err| {
                var error_buf: [160]u8 = undefined;
                const line = std.fmt.bufPrint(&error_buf, "Shell command failed: {s}\n", .{@errorName(err)}) catch "Shell command failed.\n";
                try writeThemedCommandText(submit.allocator, io, .stderr(), view, th, line);
                continue;
            };
            const safe_output = try terminal.safeUtf8Alloc(scratch.allocator(), result.text);
            const preview = try components.tool_card.formatBodyPreviewAlloc(submit.allocator, th, safe_output, ConversationView.compact_tool_rows, terminalColumns(tc.file));
            defer submit.allocator.free(preview.text);
            try writeConversationText(tc.io, tc.file, view, preview.text);
            if (preview.truncated) {
                var trunc_line: std.ArrayList(u8) = .empty;
                defer trunc_line.deinit(submit.allocator);
                try th.paint(&trunc_line, submit.allocator, theme.Theme.border, "│ ");
                try th.paint(&trunc_line, submit.allocator, theme.Theme.muted, "... (local preview truncated)");
                try trunc_line.append(submit.allocator, '\n');
                try writeConversationText(tc.io, tc.file, view, trunc_line.items);
            }
            try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, if (result.is_error) "[command failed]\n" else "[command complete]\n");
            if (excluded) {
                try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, "[command output excluded from agent context]\n");
                continue;
            }
            const context_text = try submit.allocator.print("User ran shell command: {s}\nExit outcome and output:\n{s}", .{ command, safe_output });
            defer submit.allocator.free(context_text);
            if (submit.record_user_shell) |record| try record(submit.context, context_text);
            try writeThemedCommandText(submit.allocator, tc.io, tc.file, view, th, "[output added to conversation context]\n");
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
                else if (std.mem.eql(u8, raw_arg, "--all"))
                    "--all"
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
                    const picked = selectModel(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, src, th, submit.fullscreen) catch |err| switch (err) {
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
            var arg = if (text.len > "/thinking".len) std.mem.trim(u8, text["/thinking".len..], " \t") else "";
            if (submit.set_thinking) |run_thinking| {
                if (arg.len == 0 and color) {
                    tc.invalidate();
                    const picked = command_palette.selectMenuActive(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Thinking level", &command_palette.thinking, th, command_palette.indexForId(&command_palette.thinking, submit.thinking_level), submit.fullscreen) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    } orelse continue;
                    if (queue.eof) return;
                    arg = picked;
                }
                var applied = true;
                run_thinking(submit.context, arg) catch |err| {
                    applied = false;
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
                if (applied and arg.len > 0) submit.thinking_level = arg;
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
            var arg = if (text.len > "/plan".len) std.mem.trim(u8, text["/plan".len..], " \t") else "";
            if (submit.plan_cmd) |run_plan| {
                if (arg.len == 0 and color) {
                    tc.invalidate();
                    const active_id = if (submit.plan_mode_active) "on" else "off";
                    const picked = command_palette.selectMenuActive(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Plan Mode", &command_palette.plan, th, command_palette.indexForId(&command_palette.plan, active_id), submit.fullscreen) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    } orelse continue;
                    if (queue.eof) return;
                    arg = picked;
                }
                tc.invalidate();
                var applied = true;
                run_plan(submit.context, arg) catch |err| {
                    applied = false;
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
                if (applied) {
                    if (std.mem.eql(u8, arg, "on")) {
                        submit.plan_mode_active = true;
                    } else if (std.mem.eql(u8, arg, "off")) {
                        submit.plan_mode_active = false;
                    } else if (std.mem.eql(u8, arg, "toggle")) {
                        submit.plan_mode_active = !submit.plan_mode_active;
                    }
                }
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
            var arg = if (text.len > "/context".len) std.mem.trim(u8, text["/context".len..], " \t") else "";
            if (submit.context_info) |show| {
                if (arg.len == 0 and color) {
                    tc.invalidate();
                    const mode_id = try std.fmt.allocPrint(submit.allocator, "mode {s}", .{submit.context_mode});
                    defer submit.allocator.free(mode_id);
                    const picked = command_palette.selectMenuActive(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Context", &command_palette.context, th, command_palette.indexForId(&command_palette.context, mode_id), submit.fullscreen) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    } orelse continue;
                    if (queue.eof) return;
                    arg = if (std.mem.eql(u8, picked, "view")) "" else picked;
                }
                tc.invalidate();
                var applied = true;
                show(submit.context, arg) catch |err| {
                    applied = false;
                    var msg: [256]u8 = undefined;
                    const line = try std.fmt.bufPrint(&msg, "zpi: {s}\n", .{@errorName(err)});
                    try tc.writeStderr(line);
                };
                if (applied and std.mem.startsWith(u8, arg, "mode ")) {
                    submit.context_mode = std.mem.trim(u8, arg["mode ".len..], " \t");
                }
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/security") or std.mem.startsWith(u8, text, "/security ")) {
            if (std.mem.eql(u8, text, "/security") and color and submit.security_info != null) {
                tc.invalidate();
                const action = command_palette.chooseSecurityAction(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, submit.sandbox_mode, th, submit.fullscreen) catch |err| switch (err) {
                    error.Canceled => {
                        queue.start = queue.end;
                        continue;
                    },
                    else => return err,
                } orelse continue;
                if (queue.eof) return;
                switch (action) {
                    .status => {
                        tc.invalidate();
                        try submit.security_info.?(submit.context);
                    },
                    .full_access => if (submit.full_access_cmd) |enable| enable(submit.context) catch |err| {
                        const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                        defer submit.allocator.free(message);
                        try writeConversationText(io, output, submit.conversation_view, message);
                    },
                    .sandbox => |sandbox_action| if (submit.sandbox_cmd) |run_sandbox| run_sandbox(submit.context, sandbox_action) catch |err| {
                        const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                        defer submit.allocator.free(message);
                        try writeConversationText(io, output, submit.conversation_view, message);
                    },
                    .startup_secure => if (submit.conversation_view) |view| view.showNotice("Secure mode needs restart + audit log", std.Io.Timestamp.now(io, .awake).toMilliseconds()),
                    .startup_compatibility => if (submit.conversation_view) |view| view.showNotice("Compatibility mode takes effect after restart", std.Io.Timestamp.now(io, .awake).toMilliseconds()),
                }
                continue;
            }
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
        if (std.mem.eql(u8, text, "/auth") and color) {
            tc.invalidate();
            const action = command_palette.selectMenu(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Provider authentication", &command_palette.auth, th, submit.fullscreen) catch |err| switch (err) {
                error.Canceled => {
                    queue.start = queue.end;
                    continue;
                },
                else => return err,
            } orelse continue;
            if (queue.eof) return;
            if (std.mem.eql(u8, action, "status")) {
                if (submit.auth_info) |show| {
                    tc.invalidate();
                    show(submit.context) catch |err| {
                        const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                        defer submit.allocator.free(message);
                        try writeConversationText(io, output, submit.conversation_view, message);
                    };
                } else try tc.writeStderr("zpi: /auth unavailable\n");
            } else {
                const login = std.mem.eql(u8, action, "login");
                const callback = if (login) submit.auth_login else submit.auth_logout;
                if (callback) |run_auth_action| {
                    tc.invalidate();
                    const title = if (login) "Login Provider" else "Logout Provider";
                    if (login) submit.status_transport.report(io, output, .auth);
                    defer if (login) submit.status_transport.report(io, output, .idle);
                    const provider = selectAuthProvider(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, title, th, submit.fullscreen) catch |err| switch (err) {
                        error.Canceled => {
                            queue.start = queue.end;
                            continue;
                        },
                        else => return err,
                    };
                    if (queue.eof) return;
                    const chosen = provider orelse continue;
                    const was_alt = alternate_screen and login;
                    if (was_alt) {
                        try output.writeStreamingAll(io, mouse.disable ++ "\x1b[?2004l\x1b[?1049l");
                        alternate_screen = false;
                    }
                    run_auth_action(submit.context, chosen) catch |err| {
                        const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                        defer submit.allocator.free(message);
                        if (was_alt) {
                            if (submit.conversation_view) |view| view.appendText(message) catch {};
                        } else try writeConversationText(io, output, submit.conversation_view, message);
                    };
                    if (was_alt) {
                        try output.writeStreamingAll(io, "\x1b[?1049h");
                        alternate_screen = true;
                        tc.invalidate();
                    }
                } else try tc.writeStderr(if (login) "zpi: /login unavailable\n" else "zpi: /logout unavailable\n");
            }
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
                    const picked = selectAuthProvider(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Login Provider", th, submit.fullscreen) catch |err| switch (err) {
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
                    const picked = selectAuthProvider(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Logout Provider", th, submit.fullscreen) catch |err| switch (err) {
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
            var raw_arg = if (text.len > "/theme".len) std.mem.trim(u8, text["/theme".len..], " \t") else "";
            var selected_theme_arg: [64]u8 = undefined;
            if (raw_arg.len == 0 and color) {
                tc.invalidate();
                const picked = command_palette.selectMenuActive(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Theme", &command_palette.themes, th, command_palette.indexForId(&command_palette.themes, th.preset.name()), submit.fullscreen) catch |err| switch (err) {
                    error.Canceled => {
                        queue.start = queue.end;
                        continue;
                    },
                    else => return err,
                } orelse continue;
                if (queue.eof) return;
                raw_arg = try std.fmt.bufPrint(&selected_theme_arg, "{s}", .{picked});
            }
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
                try writeThemedCommandText(submit.allocator, io, output, submit.conversation_view, th, buf.items);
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
                try writeThemedCommandText(submit.allocator, io, output, submit.conversation_view, th, "Usage: /theme <amber|default|nord|catppuccin> [--save]\n");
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
            try writeThemedCommandText(submit.allocator, io, output, submit.conversation_view, th, msg);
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
                const confirm = command_palette.selectMenu(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Confirm Full Access", &command_palette.full_access_confirmation, th, submit.fullscreen) catch |err| switch (err) {
                    error.Canceled => {
                        queue.start = queue.end;
                        continue;
                    },
                    else => return err,
                } orelse continue;
                if (queue.eof) return;
                if (std.mem.eql(u8, confirm, "enable")) enable(submit.context) catch |err| {
                    const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                    defer submit.allocator.free(message);
                    try writeConversationText(io, output, submit.conversation_view, message);
                };
            }
            continue;
        }
        if (std.mem.eql(u8, text, "/sandbox") or std.mem.startsWith(u8, text, "/sandbox ")) {
            var arg = if (text.len > "/sandbox".len) std.mem.trim(u8, text["/sandbox".len..], " \t") else "";
            var selected_arg: ?[]const u8 = null;
            defer if (selected_arg) |selected| submit.allocator.free(@constCast(selected));
            if (arg.len == 0 and color and submit.sandbox_cmd != null) {
                tc.invalidate();
                const action = command_palette.chooseSandboxAction(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, submit.sandbox_mode, th, submit.fullscreen) catch |err| switch (err) {
                    error.Canceled => {
                        queue.start = queue.end;
                        continue;
                    },
                    else => return err,
                } orelse continue;
                if (queue.eof) return;
                selected_arg = try submit.allocator.dupe(u8, action);
                arg = selected_arg.?;
            }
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
            const arg = if (text.len > "/settings".len) std.mem.trim(u8, text["/settings".len..], " \t") else "";
            const action = if (arg.len > 0) arg else if (color) blk: {
                tc.invalidate();
                const selected = command_palette.selectMenu(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, "Settings", &command_palette.settings, th, submit.fullscreen) catch |err| switch (err) {
                    error.Canceled => {
                        queue.start = queue.end;
                        continue;
                    },
                    else => return err,
                } orelse continue;
                if (queue.eof) return;
                break :blk selected;
            } else "general";
            const callback = if (std.mem.eql(u8, action, "general")) submit.settings_info else if (std.mem.eql(u8, action, "auth")) submit.auth_info else if (std.mem.eql(u8, action, "plugins")) submit.plugins_info else if (std.mem.eql(u8, action, "security")) submit.security_info else null;
            if (callback) |show| {
                tc.invalidate();
                show(submit.context) catch |err| {
                    const message = try submit.allocator.print("zpi: {s}\n", .{@errorName(err)});
                    defer submit.allocator.free(message);
                    try writeConversationText(io, output, submit.conversation_view, message);
                };
            } else {
                try tc.writeStderr("zpi: settings action unavailable\n");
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
                    const picked = selectSession(submit.allocator, io, input.handle, tc.file, &queue, submit.cancel, src, th, submit.fullscreen) catch |err| switch (err) {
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
    input_fd: std.Io.File.Handle,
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

const editor_module = @import("editor.zig");
const PasteFold = editor_module.PasteFold;
const PromptDisplay = editor_module.PromptDisplay;
const EditorState = editor_module.EditorState;
const History = editor_module.History;

pub fn completionContext(submit: Submit) editor_module.CompletionContext {
    return .{ .commands = submit.commands, .cwd = submit.cwd };
}
const handleTab = editor_module.handleTab;
pub const applyAutocomplete = editor_module.applyAutocomplete;
const completeWithTab = editor_module.completeWithTab;
const completeWithEnter = editor_module.completeWithEnter;
const moveCompletionOrHistory = editor_module.moveCompletionOrHistory;

fn navigatePromptHistory(view: *ConversationView, forward: bool) bool {
    return if (forward) view.jumpToNextUserMessage() else view.jumpToPreviousUserMessage();
}

/// Prompt navigation only takes over an empty, unmodified draft so typed text,
/// shell mode and completion hints keep their normal editing keys.
fn promptHistoryIdle(editor: *const EditorState) bool {
    return editor.buf.items.len == 0 and editor.completion_hint == null and editor.history_idx == null;
}

const SearchKeyResult = enum { none, refresh, cancel, submit };

/// Bounded incremental search input. Returns the loop action so the caller can
/// restore the viewport and exit search mode.
fn handleSearchKey(
    state: *components.search.SearchState,
    view: *ConversationView,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    submit: Submit,
    first: u8,
    painter: *renderer.FullscreenRenderer,
) !SearchKeyResult {
    var bytes: [4]u8 = undefined;
    var len: usize = 1;
    var cur = first;
    while (true) {
        bytes[0] = cur;
        switch (cur) {
            0x03 => return .cancel,
            0x07 => return .cancel,
            '\r', '\n' => return .submit,
            0x7f, 0x08 => {
                if (state.popByte()) try state.refresh(view);
                return .refresh;
            },
            0x0e => { // Ctrl-N and Down: next match
                state.step(view, true);
                return .refresh;
            },
            0x10 => { // Ctrl-P and Up: previous match
                state.step(view, false);
                return .refresh;
            },
            0x1b => {
                const next = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .cancel;
                if (next != '[') view.clearMouseGesture();
                switch (next) {
                    // Esc Esc also cancels; the first Esc already restored the page.
                    '\x1b' => return .cancel,
                    'A' => {
                        state.step(view, false);
                        return .refresh;
                    },
                    'B' => {
                        state.step(view, true);
                        return .refresh;
                    },
                    'O' => {
                        const code = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .none;
                        switch (code) {
                            'A' => state.step(view, false),
                            'B' => state.step(view, true),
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
                            if (mouse.EnhancedKey.parse(fin, seq[0..slen])) |ek| {
                                switch (ek) {
                                    .escape => return .cancel,
                                    .byte => |mapped| {
                                        view.clearMouseGesture();
                                        cur = mapped;
                                        continue;
                                    },
                                    .ignore, .alt_byte, .newline, .shift_tab => return .none,
                                }
                            }
                            switch (fin) {
                                'A' => state.step(view, false),
                                'B' => state.step(view, true),
                                else => {},
                            }
                        }
                        view.clearMouseGesture();
                        return .refresh;
                    },
                    // Alt+<printable> and Alt+Enter are not part of the query.
                    else => return .none,
                }
            },
            else => break,
        }
    }
    if (cur >= 0x20 and cur < 0x7f) {
        if (!state.pushByte(cur)) return .none;
    } else if (cur >= 0xc2 and cur <= 0xf4) {
        const expected_len = std.unicode.utf8ByteSequenceLength(cur) catch return .none;
        for (1..expected_len) |idx| {
            const follow = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse return .none;
            if ((follow & 0xc0) != 0x80) return .none;
            bytes[idx] = follow;
        }
        len = expected_len;
        if (!std.unicode.utf8ValidateSlice(bytes[0..len])) return .none;
        if (!state.pushSlice(bytes[0..len])) return .none;
    } else return .none;
    try state.refresh(view);
    return .refresh;
}

const pasted_images_mod = @import("pasted_images.zig");
const PromptInput = pasted_images_mod.PromptInput;
const ImagePrompt = pasted_images_mod.ImagePrompt;
const PastedImages = pasted_images_mod.PastedImages;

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
    input_fd: std.Io.File.Handle,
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
    defer terminal.restore(input_fd, orig_term) catch {};

    defer output.writeStreamingAll(io, if (submit.fullscreen) mouse.enhanced_keys_disable ++ mouse.disable ++ "\x1b[?2004l" else mouse.enhanced_keys_disable ++ "\x1b[?2004l") catch {};
    try output.writeStreamingAll(io, if (submit.fullscreen) "\x1b[?2004h" ++ mouse.enable ++ mouse.enhanced_keys_enable else "\x1b[?2004h" ++ mouse.enhanced_keys_enable);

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
    var dialog_scroll: usize = 0;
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
        if (submit.render_all_history) |render_all| _ = try render_all(submit.context, submit.conversation_view.?);
        search.begin(submit.conversation_view.?);
        popup.clear();
        search_active = true;
        dirty = true;
    }

    while (true) {
        if (submit.conversation_view) |view| {
            const now = std.Io.Timestamp.now(io, .awake).toMilliseconds();
            if (view.expireCopiedNotice(now)) dirty = true;
            if (view.expireTransientOutput(now)) dirty = true;
            if (!queue.hasBuffered() and view.scrollSelection(now)) dirty = true;
        }
        if (!in_paste and ((dirty and !queue.hasBuffered()) or (dialog != null and !dialog_on_screen))) {
            cols = terminalColumns(output);
            if (term_ansi and !in_paste) {
                if (!skip_popup_refresh) try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
                const base: components.dialog.DialogSpec = switch (dk) {
                    .help => .{ .title = "Help", .lines = &components.dialog.help_lines },
                    .hotkeys => .{ .title = "Keyboard shortcuts", .lines = &components.dialog.hotkeys_lines },
                };
                const size = terminalSize(output);
                const page_size = @max(@as(usize, 1), @as(usize, size.row) -| 12);
                const range = components.dialog.visibleRange(base.lines.len, page_size, dialog_scroll);
                dialog_scroll = range.start;
                var title_buf: [96]u8 = undefined;
                const title = if (base.lines.len > page_size)
                    try std.fmt.bufPrint(&title_buf, "{s} ({d}-{d}/{d})", .{ base.title, range.start + 1, range.end, base.lines.len })
                else
                    base.title;
                const spec = components.dialog.DialogSpec{
                    .title = title,
                    .lines = base.lines[range.start..range.end],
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
            const size = terminalSize(output);
            const dialog_page_size = @max(@as(usize, 1), @as(usize, size.row) -| 12);
            const dialog_line_count = if (dialog.? == .help) components.dialog.help_lines.len else components.dialog.hotkeys_lines.len;
            const dialog_action = try components.dialog.handleInput(input_fd, queue, submit.cancel, b, dialog_line_count, dialog_page_size, &dialog_scroll);
            switch (dialog_action) {
                .stay_open => {
                    dirty = true;
                    continue;
                },
                .dismiss => {
                    dialog = null;
                    dialog_scroll = 0;
                    dirty = true;
                },
            }
            if (b == 0x03) continue;
            if (b == 0x1b) continue;
            if ((b == '\r' or b == '\n' or b == 'q' or b == 'Q' or b == '?') and editor.buf.items.len == 0) continue;
        }

        key_dispatch: switch (b) {
            0x03 => {
                if (editor.selectedText()) |sel| {
                    const owned = try submit.allocator.dupe(u8, sel);
                    if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, owned)) {
                        if (submit.conversation_view) |view| view.showCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds());
                    }
                    editor.clearSelection();
                    dirty = true;
                    continue;
                }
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
                if (term_ansi and dirty) {
                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                }
                const had_popup = popup.isOpen();
                if (try completeWithEnter(&editor, &popup, io, completionContext(submit))) {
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
                if (submitted.len > 0) if (submit.conversation_view) |view| {
                    _ = view.clearTransientOutput(std.Io.Timestamp.now(io, .awake).toMilliseconds());
                };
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
                    if (editor.selectedText()) |sel| {
                        const owned = try submit.allocator.dupe(u8, sel);
                        if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, owned)) {
                            _ = editor.deleteSelection();
                            if (submit.conversation_view) |view| view.showNotice("Cut", std.Io.Timestamp.now(io, .awake).toMilliseconds());
                        }
                        dirty = true;
                    } else {
                        try copyLastReply(submit, .{ .io = io, .file = output, .painter = painter });
                        dirty = true;
                    }
                }
            },
            0x06 => {
                if (submit.fullscreen and submit.conversation_view != null and !in_paste and
                    editor.buf.items.len == 0 and dialog == null and !popup.isOpen() and !search_active)
                {
                    if (submit.render_all_history) |render_all| _ = try render_all(submit.context, submit.conversation_view.?);
                    search.begin(submit.conversation_view.?);
                    popup.clear();
                    search_active = true;
                    dirty = true;
                    continue;
                }
                editor.moveRight();
                dirty = true;
            },
            0x10 => {
                if (term_ansi and !in_paste and dirty) {
                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
                if (term_ansi and !in_paste and dirty) {
                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
                    if (!term_ansi) {
                        if (try handleTab(&editor, io, completionContext(submit), cols, term_ansi, false)) dirty = true;
                    } else {
                        if (try completeWithTab(&editor, &popup, io, completionContext(submit))) dirty = true;
                    }
                } else {
                    try editor.insertSlice("\t");
                    dirty = true;
                }
            },
            0x1b => {
                const next = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse {
                    dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
                    if (editor.selectedRange() != null) {
                        editor.clearSelection();
                        dirty = true;
                        continue;
                    }
                    if (term_ansi and !in_paste and dirty) {
                        try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
                    'v', 'V' => {
                        if (!in_paste) {
                            pasted_images.paste(io, submit, &editor) catch |err| {
                                try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                            };
                            dirty = true;
                        }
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
                                if (term_ansi and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                                }
                                if (popup.isOpen()) {
                                    popup.moveUp();
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (term_ansi and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
                                const was_scrollbar_grab = view.scrollbar_grab != null;
                                const on_scrollbar = view.scrollbar != null and view.scrollbar.?.contains(event.row, event.col);
                                switch (try handleTranscriptMouse(view, painter.?, size, event, submit.allocator)) {
                                    .handled => {
                                        if ((was_scrollbar_grab or on_scrollbar) and view.isAtTop()) {
                                            if (submit.load_older_history) |load_older| {
                                                _ = load_older(submit.context, view) catch {};
                                            }
                                        }
                                    },
                                    .copy => |text| if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, text)) view.showCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds()),
                                    .other => {
                                        const nav_handled = navigateWithMouse(view, event);
                                        if (nav_handled) {
                                            if (event.kind == .wheel_up and view.isAtTop()) {
                                                if (submit.load_older_history) |load_older| {
                                                    _ = load_older(submit.context, view) catch {};
                                                }
                                            } else if (event.kind == .wheel_down and view.isFollowing()) {
                                                if (submit.load_newer_history) |load_newer| {
                                                    _ = load_newer(submit.context, view) catch {};
                                                }
                                            }
                                        } else if (event.kind == .left and !dirty) {
                                            const index = event.row -| view.popup_row;
                                            if (event.row >= view.popup_row and index < view.popup_rows and popup.isOpen() and popup.kind == .command) {
                                                const item = popup.scroll + index;
                                                if (index < components.autocomplete.Popup.max_visible and item < popup.items.items.len) {
                                                    try applyAutocomplete(&editor, &popup, io, completionContext(submit), popup.items.items[item]);
                                                }
                                            }
                                        }
                                    },
                                }
                                dirty = true;
                                continue;
                            }
                            if (handleIdleScrollKey(view, fin, params, submit, io)) {
                                dirty = true;
                                continue;
                            }
                        };
                        dirty = cancelTranscriptGesture(submit.conversation_view) or dirty;
                        if (!in_paste) if (final_byte) |fin| if (mouse.EnhancedKey.parse(fin, params)) |ek| {
                            switch (ek) {
                                .byte => |mapped| continue :key_dispatch mapped,
                                .alt_byte => |ch| switch (ch) {
                                    'b' => {
                                        editor.moveWordLeft();
                                        dirty = true;
                                    },
                                    'f' => {
                                        editor.moveWordRight();
                                        dirty = true;
                                    },
                                    'v', 'V' => {
                                        pasted_images.paste(io, submit, &editor) catch |err| {
                                            try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                                        };
                                        dirty = true;
                                    },
                                    else => {},
                                },
                                .escape => {
                                    if (editor.selectedRange() != null) {
                                        editor.clearSelection();
                                        dirty = true;
                                        continue;
                                    }
                                    if (term_ansi and !in_paste and dirty) {
                                        try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                                    }
                                    if (popup.isOpen()) {
                                        popup.dismiss();
                                        dirty = true;
                                    } else if (editor.completion_hint != null) {
                                        editor.resetCompletionTrack();
                                        dirty = true;
                                    }
                                },
                                .newline => {
                                    try editor.insertSlice("\n");
                                    dirty = true;
                                },
                                .shift_tab => {
                                    if (submit.cycle_thinking) |cycle| {
                                        cycle(submit.context) catch |err| try reportTurnError(io, submit.conversation_view, use_sgr, err, submit.hintFor(err));
                                        dirty = true;
                                    }
                                },
                                .ignore => {},
                            }
                            continue;
                        };
                        if (final_byte) |fin| switch (fin) {
                            'A' => {
                                // Alt+Up (CSI 1;3A / 1;5A) walks earlier user
                                // messages; plain Up keeps history/line editing.
                                if (submit.fullscreen and promptHistoryIdle(&editor) and term_ansi and
                                    submit.conversation_view != null and !popup.isOpen() and
                                    (std.mem.eql(u8, params, "1;3") or std.mem.eql(u8, params, "1;5")) and
                                    navigatePromptHistory(submit.conversation_view.?, false))
                                {
                                    dirty = true;
                                    continue;
                                }
                                if (term_ansi and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                                }
                                if (popup.isOpen()) {
                                    popup.moveUp();
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (submit.fullscreen and promptHistoryIdle(&editor) and term_ansi and
                                    submit.conversation_view != null and !popup.isOpen() and
                                    (std.mem.eql(u8, params, "1;3") or std.mem.eql(u8, params, "1;5")) and
                                    navigatePromptHistory(submit.conversation_view.?, true))
                                {
                                    dirty = true;
                                    continue;
                                }
                                if (term_ansi and !in_paste and dirty) {
                                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
        try moveCompletionOrHistory(&editor, &popup, std.testing.io, completionContext(submit), &history, .up);
        try std.testing.expectEqualStrings(expected, editor.buf.items);
        try editor.refreshAutocomplete(&popup, std.testing.io, completionContext(submit));
        try std.testing.expect(!popup.isOpen());
    }
    for ([_][]const u8{ "/help", "" }) |expected| {
        try moveCompletionOrHistory(&editor, &popup, std.testing.io, completionContext(submit), &history, .down);
        try std.testing.expectEqualStrings(expected, editor.buf.items);
        try editor.refreshAutocomplete(&popup, std.testing.io, completionContext(submit));
        try std.testing.expect(!popup.isOpen());
    }
    try editor.insertSlice("/h");
    try editor.refreshAutocomplete(&popup, std.testing.io, completionContext(submit));
    try std.testing.expect(popup.isOpen());
}

test "clicking a fullscreen prompt positions the caret in the painted row" {
    const a = std.testing.allocator;
    var editor = EditorState{ .allocator = a };
    defer editor.deinit();
    try editor.insertSlice("abc界\nnext");
    const size: terminal.Size = .{ .row = 24, .col = 7 };
    const prompt_layout = @import("prompt_layout.zig");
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

const live_screen = @import("live_screen.zig");
const LiveScreen = live_screen.LiveScreen;

fn handleIdleScrollKey(view: *ConversationView, final: u8, params: []const u8, submit: Submit, io: std.Io) bool {
    const previous_page_end = view.pageEnd();
    if (!view.handleScrollKey(final, params)) return false;
    const is_pgup = final == '~' and std.mem.eql(u8, params, "5");
    const load = if (is_pgup and (view.isAtTop() or shouldLoadOlderHistory(final, params, previous_page_end, view.pageEnd(), view.first_id, view.body_height)))
        submit.load_older_history
    else if (shouldLoadNewerHistory(final, params, view.isFollowing()))
        submit.load_newer_history
    else if (isLatestHistoryKey(final, params))
        submit.render_latest_history
    else
        null;
    if (load) |callback| {
        _ = callback(submit.context, view) catch {
            view.showNotice("Could not load conversation history", std.Io.Timestamp.now(io, .awake).toMilliseconds());
            return true;
        };
    }
    return true;
}

fn shouldLoadOlderHistory(
    final: u8,
    params: []const u8,
    previous_page_end: usize,
    page_end: usize,
    first_id: usize,
    body_height: usize,
) bool {
    if (final != '~' or !std.mem.eql(u8, params, "5")) return false;
    const oldest_visible_edge = first_id +| body_height +| 1;
    return page_end <= oldest_visible_edge or page_end == previous_page_end;
}

fn shouldLoadNewerHistory(final: u8, params: []const u8, is_following: bool) bool {
    return final == '~' and std.mem.eql(u8, params, "6") and is_following;
}

fn isLatestHistoryKey(final: u8, params: []const u8) bool {
    return final == 'F' and params.len == 0 or final == '~' and
        (std.mem.eql(u8, params, "4") or std.mem.eql(u8, params, "8"));
}

test "older history loads when page-up reaches or is pinned at loaded head" {
    try std.testing.expect(shouldLoadOlderHistory('~', "5", 40, 40, 0, 16));
    try std.testing.expect(shouldLoadOlderHistory('~', "5", 40, 17, 0, 16));
    try std.testing.expect(!shouldLoadOlderHistory('~', "5", 40, 24, 0, 16));
    try std.testing.expect(!shouldLoadOlderHistory('~', "6", 40, 40, 0, 16));
}

test "page-down at a history window tail loads newer entries and End selects latest" {
    try std.testing.expect(shouldLoadNewerHistory('~', "6", true));
    try std.testing.expect(!shouldLoadNewerHistory('~', "6", false));
    try std.testing.expect(!shouldLoadNewerHistory('~', "5", true));
    try std.testing.expect(isLatestHistoryKey('F', ""));
    try std.testing.expect(isLatestHistoryKey('~', "4"));
    try std.testing.expect(isLatestHistoryKey('~', "8"));
    try std.testing.expect(!isLatestHistoryKey('~', "6"));
}

test "page-up invokes older history loader after reaching the loaded head" {
    const CallbackState = struct {
        calls: usize = 0,

        fn run(context: *anyopaque, _: *ConversationView) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return true;
        }
    };
    const noop = struct {
        fn run(_: *anyopaque, _: []const u8) anyerror!void {}
    }.run;

    const a = std.testing.allocator;
    var view = ConversationView.init(a);
    defer view.deinit();
    view.body_height = 16;
    for (0..40) |_| try view.appendText("line\n");
    try view.flush();

    var screen = LiveScreen.init(a, std.testing.io, std.Io.File.stdout(), false, theme.Theme.init(.none), &view, null, .disabled);
    defer screen.deinit();
    var callback: CallbackState = .{};
    const submit: Submit = .{
        .context = &callback,
        .run = noop,
        .load_older_history = CallbackState.run,
        .render_latest_history = CallbackState.run,
    };
    var editor: EditorState = .{ .allocator = a };
    defer editor.deinit();
    var popup = components.autocomplete.Popup.init(a);
    defer popup.deinit();
    var followups: Followups = .{};
    defer followups.deinit(a);

    try std.testing.expect(try screen.handleScrollKey('~', "5", submit, &editor, &popup, false, &followups));
    try std.testing.expect(try screen.handleScrollKey('F', "", submit, &editor, &popup, false, &followups));
    try std.testing.expect(view.isFollowing());
    try std.testing.expectEqual(@as(usize, 0), callback.calls);
    for (0..5) |_| {
        try std.testing.expect(handleIdleScrollKey(&view, '~', "5", submit, std.testing.io));
        if (callback.calls != 0) break;
    }
    try std.testing.expectEqual(@as(usize, 1), callback.calls);
}

const LiveOverlayFrame = prompt_overlay.Frame;
const renderLiveOverlayFrame = prompt_overlay.render;
pub const renderLiveOverlayFrameWithChrome = prompt_overlay.renderWithChrome;

pub const Followups = std.MultiArrayList(struct { id: u64 = 0, text: []u8, plugin_epoch: ?u64 = null });

fn nextFollowupId(followups: Followups) u64 {
    var next: u64 = 0;
    for (followups.items(.id)) |id| next = @max(next, id + 1);
    return next;
}

pub fn pendingPreviews(a: std.mem.Allocator, submit: Submit, followups: Followups) ![]const PendingPreview {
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

pub fn recallPending(editor: *EditorState, followups: *Followups, submit: Submit, key: pending_message.Key) !bool {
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
    if (text.len == 0 or text[0] != '/') return false;
    if (std.mem.eql(u8, text, "/help") or std.mem.eql(u8, text, "/hotkeys")) {
        const lines: []const []const u8 = if (std.mem.eql(u8, text, "/help")) &components.dialog.help_lines else &components.dialog.hotkeys_lines;
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(submit.allocator);
        for (lines) |line| try block.print(submit.allocator, "{s}\n", .{line});
        try screen.writeSegment("", block.items, "");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/todo")) |_| {
        if (submit.todo_cmd) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /todo unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/session")) |_| {
        if (submit.session_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /session unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/cost") != null or commands_util.matchSlashCommand(text, "/stats") != null) {
        if (submit.cost_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /cost unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/context")) |arg| {
        if (submit.context_info) |show| try show(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /context unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/settings")) |arg| {
        const action = if (arg.len > 0) arg else "general";
        const cb = if (std.mem.eql(u8, action, "general")) submit.settings_info else if (std.mem.eql(u8, action, "auth")) submit.auth_info else if (std.mem.eql(u8, action, "plugins")) submit.plugins_info else if (std.mem.eql(u8, action, "security")) submit.security_info else null;
        if (cb) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "Usage: /settings [general|auth|plugins|security]");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/auth")) |_| {
        if (submit.auth_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /auth unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/security")) |_| {
        if (submit.security_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /security unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/plugins")) |_| {
        if (submit.plugins_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /plugins unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/mcp")) |arg| {
        if (submit.mcp_info) |show| try show(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /mcp unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/jobs")) |arg| {
        if (submit.jobs_info) |show| try show(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /jobs unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/diff")) |arg| {
        if (submit.diff_cmd) |show| try show(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /diff unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/export")) |arg| {
        if (submit.export_cmd) |run_export| try run_export(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /export unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/history")) |arg| {
        if (submit.history_cmd) |show| try show(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /history unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/rename")) |arg| {
        if (arg.len == 0) {
            try LiveScreen.writeNoticeErased(screen, "Usage: /rename <new session name>");
        } else if (submit.rename_session) |rename| {
            try rename(submit.context, arg);
            try LiveScreen.writeNoticeErased(screen, "Session renamed");
        } else {
            try LiveScreen.writeNoticeErased(screen, "zpi: /rename unavailable");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/plan")) |arg| {
        if (submit.plan_cmd) |run_plan| {
            try run_plan(submit.context, if (arg.len > 0) arg else "toggle");
        } else {
            try LiveScreen.writeNoticeErased(screen, "zpi: /plan unavailable");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/sandbox")) |arg| {
        if (submit.sandbox_cmd) |run_sandbox| {
            try run_sandbox(submit.context, if (arg.len > 0) arg else "status");
        } else {
            try LiveScreen.writeNoticeErased(screen, "zpi: /sandbox unavailable");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/thinking")) |arg| {
        if (arg.len == 0) {
            const msg = try std.fmt.allocPrint(submit.allocator, "Thinking level: {s} (use /thinking <off|minimal|low|medium|high|xhigh|max>)", .{submit.thinking_level});
            defer submit.allocator.free(msg);
            try LiveScreen.writeNoticeErased(screen, msg);
        } else if (submit.set_thinking) |set_t| {
            try set_t(submit.context, arg);
        } else {
            try LiveScreen.writeNoticeErased(screen, "zpi: /thinking unavailable");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/theme")) |arg| {
        if (arg.len == 0) {
            try LiveScreen.writeNoticeErased(screen, "Usage while running: /theme <amber|nord|mono|ocean|rose|forest> [--save] (or wait for turn to finish for picker)");
        } else if (submit.set_theme) |set_t| {
            var it = std.mem.tokenizeAny(u8, arg, " \t");
            const name = it.next() orelse "";
            const save = if (it.next()) |flag| std.mem.eql(u8, flag, "--save") else false;
            if (theme.Preset.parse(name)) |preset| {
                const notice = try set_t(submit.context, preset, save);
                defer if (notice) |n| submit.allocator.free(n);
                try LiveScreen.writeNoticeErased(screen, notice orelse "Theme updated");
            } else {
                try LiveScreen.writeNoticeErased(screen, "Unknown theme preset");
            }
        } else {
            try LiveScreen.writeNoticeErased(screen, "zpi: /theme unavailable");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/goal")) |arg| {
        if (arg.len == 0 or std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try screen.writeSegment("", "Usage: /goal [--max-iterations N] [--verify \"<cmd>\"] <objective>\n       /goal status\n", "");
        } else if (std.mem.eql(u8, arg, "status") or std.mem.eql(u8, arg, "--status")) {
            if (submit.goal_info) |show| try show(submit.context) else try LiveScreen.writeNoticeErased(screen, "zpi: /goal unavailable");
        } else {
            try LiveScreen.writeNoticeErased(screen, "Finish or Esc-cancel the current turn before starting a new /goal loop");
        }
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/model")) |arg| {
        if (arg.len == 0) {
            try LiveScreen.writeNoticeErased(screen, "Finish or Esc-cancel the current turn to open the /model picker (or use /model <provider/id>)");
            return true;
        }
        if (submit.switch_model) |switch_model| try switch_model(submit.context, arg) else try LiveScreen.writeNoticeErased(screen, "zpi: /model unavailable");
        return true;
    }
    if (commands_util.matchSlashCommand(text, "/exit") != null or
        commands_util.matchSlashCommand(text, "/quit") != null or
        commands_util.matchSlashCommand(text, "/compact") != null or
        commands_util.matchSlashCommand(text, "/new") != null)
    {
        // Executed locally by the outer prompt loop right after the active turn finishes.
        return false;
    }
    if (commands_util.matchSlashCommand(text, "/resume")) |arg| {
        if (arg.len > 0) return false;
    }
    if (commands_util.matchSlashCommand(text, "/rewind")) |arg| {
        if (arg.len > 0) return false;
    }
    if (commands_util.isBuiltinLocalSlashCommand(text)) {
        const still_active = if (submit.turn_active) |is_active| is_active(submit.context) else true;
        if (!still_active) return false;
        const cmd = text[0 .. std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len];
        const msg = try std.fmt.allocPrint(submit.allocator, "Cannot run {s} while a turn is active; wait for it to finish or press Esc to cancel", .{cmd});
        defer submit.allocator.free(msg);
        try LiveScreen.writeNoticeErased(screen, msg);
        return true;
    }
    return false;
}

fn runTurnWithLiveEditor(
    io: std.Io,
    input_fd: std.Io.File.Handle,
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
    defer terminal.restore(input_fd, orig_term) catch {};

    if (painter) |p| p.invalidate();
    defer output.writeStreamingAll(io, if (submit.fullscreen) mouse.enhanced_keys_disable ++ mouse.disable ++ "\x1b[?2004l" else mouse.enhanced_keys_disable ++ "\x1b[?2004l") catch {};
    try output.writeStreamingAll(io, if (submit.fullscreen) "\x1b[?2004h" ++ mouse.enable ++ mouse.enhanced_keys_enable else "\x1b[?2004h" ++ mouse.enhanced_keys_enable);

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
    if (th.mode != .none) try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
            const clock_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
            if (!queue.hasBuffered() and view.scrollSelection(clock_ms)) dirty = true;
            break :blk view.expireCopiedNotice(clock_ms);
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
                if (th.mode != .none and !in_paste and dirty) try editor.refreshAutocomplete(&popup, io, completionContext(submit));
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
            var modal_key: u8 = b;
            modal_loop: while (true) {
                if (modal_key == 0x03) {
                    if (submit.trigger_cancel) |trig| trig(submit.context);
                    break :modal_loop;
                }
                if (modal_key == 0x0c) {
                    if (painter) |p| p.invalidate();
                    dirty = true;
                    break :modal_loop;
                }
                if (modal_key == 0x1b) {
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
                        break :modal_loop;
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
                            break :modal_loop;
                        }
                        if (final_byte == '~' and std.mem.eql(u8, params, "201")) {
                            in_paste = false;
                            break :modal_loop;
                        }
                        if (!in_paste and final_byte != 0) if (mouse.EnhancedKey.parse(final_byte, params)) |ek| {
                            switch (ek) {
                                .byte => |mapped| {
                                    modal_key = mapped;
                                    continue :modal_loop;
                                },
                                .escape => {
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
                                    break :modal_loop;
                                },
                                .ignore, .alt_byte, .newline, .shift_tab => break :modal_loop,
                            }
                        };
                        screen.mutex.lockUncancelable(io);
                        defer screen.mutex.unlock(io);
                        if (mouse.Event.parse(final_byte, params)) |event| {
                            if (!in_paste) dirty = screen.handleModalMouse(event) or dirty;
                            break :modal_loop;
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
                        break :modal_loop;
                    } else if (next.? == 'O') {
                        const ss3 = try queue.readByteTimeout(input_fd, submit.cancel, 25) orelse break :modal_loop;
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
                        break :modal_loop;
                    }
                    break :modal_loop;
                }
                screen.mutex.lockUncancelable(io);
                defer screen.mutex.unlock(io);
                if (modal_state == .approval and screen.authorization_waiting and screen.authorization_decision == null and !in_paste) {
                    switch (modal_key) {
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
                    break :modal_loop;
                }
                if (modal_state == .ask and screen.ask_waiting and !screen.ask_done) {
                    if (!screen.ask_typing_other) {
                        if (!in_paste) {
                            const total_choices = screen.ask_options.items.len + @intFromBool(screen.ask_allow_other and screen.ask_options.items.len > 0);
                            if (modal_key >= '1' and modal_key <= '9') {
                                const idx = modal_key - '1';
                                if (idx < screen.ask_options.items.len) {
                                    screen.ask_answer = screen.allocator.dupe(u8, screen.ask_options.items[idx]) catch null;
                                    screen.ask_done = true;
                                    dirty = true;
                                    screen.ask_condition.signal(io);
                                }
                            } else if ((modal_key == '0' or modal_key == 'o' or modal_key == 'O') and screen.ask_allow_other) {
                                screen.ask_typing_other = true;
                                screen.ask_cursor = screen.ask_input.items.len;
                                dirty = true;
                            } else if (modal_key == 'k' and total_choices > 0) {
                                screen.ask_selected = if (screen.ask_selected == 0) total_choices - 1 else screen.ask_selected - 1;
                                dirty = true;
                            } else if (modal_key == 'j' and total_choices > 0) {
                                screen.ask_selected = (screen.ask_selected + 1) % total_choices;
                                dirty = true;
                            } else if (modal_key == '\r' or modal_key == '\n') {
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
                        if ((modal_key == '\r' or modal_key == '\n') and !in_paste) {
                            const trimmed_ans = std.mem.trim(u8, screen.ask_input.items, " \t\r\n");
                            if (trimmed_ans.len > 0) {
                                screen.ask_answer = screen.allocator.dupe(u8, trimmed_ans) catch null;
                                screen.ask_done = true;
                                dirty = true;
                                screen.ask_condition.signal(io);
                            }
                        } else if ((modal_key == '\r' or modal_key == '\n') and in_paste) {
                            if (screen.ask_input.items.len < 1024) {
                                screen.ask_input.insert(screen.allocator, screen.ask_cursor, ' ') catch {};
                                screen.ask_cursor += 1;
                                dirty = true;
                            }
                        } else if ((modal_key == 0x7f or modal_key == 0x08) and !in_paste) {
                            if (screen.ask_cursor > 0) {
                                var start_pos = screen.ask_cursor - 1;
                                while (start_pos > 0 and (screen.ask_input.items[start_pos] & 0xc0) == 0x80) : (start_pos -= 1) {}
                                const rem = screen.ask_input.items.len - screen.ask_cursor;
                                if (rem > 0) std.mem.copyForwards(u8, screen.ask_input.items[start_pos .. start_pos + rem], screen.ask_input.items[screen.ask_cursor..]);
                                screen.ask_input.items.len -= (screen.ask_cursor - start_pos);
                                screen.ask_cursor = start_pos;
                                dirty = true;
                            }
                        } else if (modal_key == 0x01 and !in_paste) { // Ctrl-A
                            screen.ask_cursor = 0;
                            dirty = true;
                        } else if (modal_key == 0x05 and !in_paste) { // Ctrl-E
                            screen.ask_cursor = screen.ask_input.items.len;
                            dirty = true;
                        } else if (modal_key == 0x15 and !in_paste) { // Ctrl-U
                            screen.ask_input.clearRetainingCapacity();
                            screen.ask_cursor = 0;
                            dirty = true;
                        } else if (modal_key == 0x17 and !in_paste) { // Ctrl-W delete prev word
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
                        } else if (modal_key >= 0x20 and screen.ask_input.items.len < 1024) {
                            screen.ask_input.insert(screen.allocator, screen.ask_cursor, modal_key) catch {};
                            screen.ask_cursor += 1;
                            dirty = true;
                        }
                    }
                }
                break :modal_loop;
            }
            continue;
        }
        if (b != 0x1b) if (submit.conversation_view) |view| view.clearMouseGesture();
        if (submit.conversation_view) |view| view.clearCopiedNotice();

        key_dispatch: switch (b) {
            0x03 => {
                if (editor.selectedText()) |sel| {
                    const owned = try submit.allocator.dupe(u8, sel);
                    if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, owned)) {
                        if (submit.conversation_view) |view| view.showCopiedNotice(std.Io.Timestamp.now(io, .awake).toMilliseconds());
                    }
                    editor.clearSelection();
                    dirty = true;
                    continue;
                }
                if (submit.trigger_cancel) |trig| trig(submit.context);
            },
            0x18 => {
                if (editor.selectedText()) |sel| {
                    const owned = try submit.allocator.dupe(u8, sel);
                    if (try copyTextSelection(submit, .{ .io = io, .file = output, .painter = painter }, owned)) {
                        _ = editor.deleteSelection();
                        if (submit.conversation_view) |view| view.showNotice("Cut", std.Io.Timestamp.now(io, .awake).toMilliseconds());
                    }
                    dirty = true;
                }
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
                    try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                    if (popup.isOpen()) dirty = true;
                    if (try completeWithEnter(&editor, &popup, io, completionContext(submit))) continue;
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
                if (commands_util.isBuiltinLocalSlashCommand(trimmed)) {
                    try LiveScreen.writeNoticeErased(&screen, "Use Enter (not Ctrl-S steer) for local slash commands");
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
                        try handleTab(&editor, io, completionContext(submit), cols, use_sgr, false)
                    else
                        try completeWithTab(&editor, &popup, io, completionContext(submit));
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
                    if (editor.selectedRange() != null) {
                        editor.clearSelection();
                        dirty = true;
                        continue;
                    }
                    if (th.mode != .none and dirty and !in_paste) try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                    if (popup.isOpen()) {
                        popup.dismiss();
                        dirty = true;
                    } else if (submit.trigger_cancel) |trigger| {
                        // Cancel active turn without wiping the user's draft.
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
                    'v', 'V' => {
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
                                    try moveCompletionOrHistory(&editor, &popup, io, completionContext(submit), history, .up);
                                } else {
                                    try editor.moveUpLineOrHistory(history);
                                }
                                dirty = true;
                            },
                            'B' => {
                                if (th.mode != .none and !in_paste) {
                                    try moveCompletionOrHistory(&editor, &popup, io, completionContext(submit), history, .down);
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
                        if (!in_paste) if (final_byte) |fin| if (mouse.EnhancedKey.parse(fin, params)) |ek| {
                            switch (ek) {
                                .byte => |mapped| continue :key_dispatch mapped,
                                .alt_byte => |ch| switch (ch) {
                                    'b' => {
                                        editor.moveWordLeft();
                                        dirty = true;
                                    },
                                    'f' => {
                                        editor.moveWordRight();
                                        dirty = true;
                                    },
                                    'v', 'V' => {
                                        if (submit.paste_image != null) {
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
                                    else => {},
                                },
                                .escape => {
                                    if (done.isCanceled()) break;
                                    if (editor.selectedRange() != null) {
                                        editor.clearSelection();
                                        dirty = true;
                                        continue;
                                    }
                                    if (th.mode != .none and dirty and !in_paste) try editor.refreshAutocomplete(&popup, io, completionContext(submit));
                                    if (popup.isOpen()) {
                                        popup.dismiss();
                                        dirty = true;
                                    } else if (submit.trigger_cancel) |trigger| {
                                        trigger(submit.context);
                                    }
                                },
                                .newline => {
                                    try editor.insertSlice("\n");
                                    dirty = true;
                                },
                                .shift_tab, .ignore => {},
                            }
                            continue;
                        };
                        if (final_byte) |fin| switch (fin) {
                            'A' => {
                                if (std.mem.eql(u8, params, "1;3")) {
                                    restoreFollowupsToEditor(&editor, followups, submit) catch |err| screen.reportRecallError(err);
                                } else {
                                    if (th.mode != .none and !in_paste) {
                                        try moveCompletionOrHistory(&editor, &popup, io, completionContext(submit), history, .up);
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
                                    try moveCompletionOrHistory(&editor, &popup, io, completionContext(submit), history, .down);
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

pub fn reportWindowTitle(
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

const prompt_card = @import("prompt_card.zig");
const PromptCardSpec = prompt_card.PromptCardSpec;
const firstCardOptionRow = prompt_card.firstCardOptionRow;
const approvalOption = prompt_card.approvalOption;
const renderFramedPromptCardAlloc = prompt_card.renderFramedPromptCardAlloc;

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

test {
    _ = components.command_card;
    _ = components.select_list;
    _ = components.dialog;
    _ = components.autocomplete;
}
