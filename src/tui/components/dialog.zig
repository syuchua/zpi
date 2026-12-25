//! Dismissible inline dialog box component for `/help` and `/hotkeys`.
//! Renders inside the main screen viewport and retracts cleanly on dismiss.
const std = @import("std");
const agent = @import("agent");
const InputQueue = @import("../terminal.zig").InputQueue;
const mouse = @import("../mouse.zig");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const DialogSpec = struct {
    title: []const u8,
    lines: []const []const u8,
    hint: []const u8 = "↑/↓ scroll · PgUp/PgDn page · Esc close",
};

pub const Range = struct { start: usize, end: usize };

pub fn visibleRange(total: usize, page_size_raw: usize, offset: usize) Range {
    const page_size = @max(@as(usize, 1), page_size_raw);
    const start = @min(offset, total -| page_size);
    return .{ .start = start, .end = @min(total, start + page_size) };
}

pub fn isScrollKey(key: u8) bool {
    return key == 'j' or key == 'k' or key == ' ' or key == '[' or key == ']';
}

pub fn scrollKeyForEscape(sequence: []const u8) ?u8 {
    if (std.mem.eql(u8, sequence, "[A") or std.mem.eql(u8, sequence, "OA")) return 'k';
    if (std.mem.eql(u8, sequence, "[B") or std.mem.eql(u8, sequence, "OB")) return 'j';
    if (std.mem.eql(u8, sequence, "[5~")) return '[';
    if (std.mem.eql(u8, sequence, "[6~")) return ']';
    return null;
}

pub fn scrollOffset(current: usize, total: usize, page_size_raw: usize, key: u8) usize {
    const page_size = @max(@as(usize, 1), page_size_raw);
    const max_offset = total -| page_size;
    return switch (key) {
        'j' => @min(max_offset, current + 1),
        ']', ' ' => @min(max_offset, current + page_size),
        'k' => current -| 1,
        '[' => current -| page_size,
        else => current,
    };
}

pub const InputAction = enum { stay_open, dismiss };

/// Consume one dialog key, including the escape sequence that follows arrows
/// and page keys. The caller owns redraw and dialog lifetime.
pub fn handleInput(
    input_fd: std.Io.File.Handle,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    key: u8,
    total: usize,
    page_size: usize,
    offset: *usize,
) !InputAction {
    if (key == 0x1b) {
        const introducer = try queue.readByteTimeout(input_fd, cancel, 25) orelse return .dismiss;
        if (introducer == '[') {
            var params: [32]u8 = undefined;
            var plen: usize = 0;
            var overflow = false;
            var final_byte: ?u8 = null;
            var consumed: usize = 0;
            while (consumed < 64) : (consumed += 1) {
                const c = try queue.readByteTimeout(input_fd, cancel, 25) orelse break;
                if (c >= 0x40 and c <= 0x7e) {
                    final_byte = c;
                    break;
                }
                if (plen < params.len) {
                    params[plen] = c;
                    plen += 1;
                } else {
                    overflow = true;
                }
            }
            if (overflow) return .stay_open;
            const fin = final_byte orelse return .dismiss;
            const p = params[0..plen];
            if (mouse.EnhancedKey.parse(fin, p)) |ek| {
                return switch (ek) {
                    .escape => .dismiss,
                    .byte => |mapped| if (isScrollKey(mapped)) blk: {
                        offset.* = scrollOffset(offset.*, total, page_size, mapped);
                        break :blk .stay_open;
                    } else .dismiss,
                    .ignore => .stay_open,
                    .alt_byte, .newline, .shift_tab => .dismiss,
                };
            }
            const scroll_key: ?u8 = switch (fin) {
                'A' => 'k',
                'B' => 'j',
                '~' => if (std.mem.eql(u8, p, "5")) '[' else if (std.mem.eql(u8, p, "6")) ']' else null,
                else => null,
            };
            if (scroll_key) |scroll_key_value| {
                offset.* = scrollOffset(offset.*, total, page_size, scroll_key_value);
                return .stay_open;
            }
            return .dismiss;
        }
        if (introducer == 'O') {
            const first = try queue.readByteTimeout(input_fd, cancel, 25) orelse return .dismiss;
            const sequence = [_]u8{ 'O', first };
            if (scrollKeyForEscape(&sequence)) |scroll_key_value| {
                offset.* = scrollOffset(offset.*, total, page_size, scroll_key_value);
                return .stay_open;
            }
            return .dismiss;
        }
        if (queue.start > 0) queue.start -= 1;
        return .dismiss;
    }
    if (isScrollKey(key)) {
        offset.* = scrollOffset(offset.*, total, page_size, key);
        return .stay_open;
    }
    return .dismiss;
}

pub const help_lines = [_][]const u8{
    "Enter a task to stream a response and run tools. /exit leaves.",
    "Use --session PATH to reopen; --branch ENTRY-ID switches branches.",
    "Type / to browse commands; Tab/Enter accepts; Tab completes @paths.",
    "Up/Down navigate; Shift+Enter or Alt+Enter inserts a newline.",
    "Fullscreen: Ctrl-F or /search searches the transcript;",
    "Ctrl-P/Ctrl-N or Alt+Up/Alt+Down jump between your messages.",
};

pub const hotkeys_lines = [_][]const u8{
    "Enter       Submit prompt (or queue follow-up while busy)",
    "Ctrl-C      Cancel current turn or clear prompt",
    "Ctrl-D      Exit on empty line / delete char",
    "Ctrl-O      Toggle compact/expanded thinking and tool output",
    "Ctrl-L      Force clear and redraw terminal screen",
    "Ctrl-B      Detach running bash tool to background (on empty prompt)",
    "Ctrl-S      Steer active turn mid-execution (while busy)",
    "Ctrl-F      Search transcript (/search)",
    "Ctrl-P/N    Previous/next user message (Alt+Up/Alt+Down)",
    "Up/Down     Navigate history or lines",
    "Left/Right  Move cursor (Ctrl-A/E home/end, Ctrl-W/U/K delete)",
    "Tab         Complete /command or @path",
    "Shift+Tab   Cycle thinking level (off -> minimal -> ... -> max)",
    "Shift+Enter Insert newline (also Alt+Enter or trailing \\)",
    "Alt+V       Attach an image from the clipboard (or Ctrl-V)",
    "Alt+Up      Edit queued follow-up messages",
    "Esc         Cancel active turn / dismiss popup (keeps draft intact)",
    "/model      Fuzzy model picker (/model [ref] | --list)",
    "/login      OAuth/provider login  ·  /logout  Remove  ·  /auth  Status",
    "/thinking   Set thinking level (/thinking [level])",
    "/tree       Branch picker (/ filter, p prefill, s summary, Enter)",
    "/compact    Summarize older context (/compact [focus])",
    "/goal       Autonomous goal loop (/goal [--verify CMD] <objective> | status)",
    "/rewind     Undo file edits from recent turns (/rewind [last|N|list] [--branch])",
    "/plan       Toggle read-only Plan Mode (/plan [on|off|status])",
    "/todo       Show current session task list",
    "/diff       Show workspace git diff (/diff [--staged|--stat])",
    "/export     Export full session history to Markdown (/export [path.md])",
    "/history    Show full uncompacted session history (/history [N|full|compact])",
    "/jobs       Manage background jobs (/jobs [run|logs|kill|clear])",
    "/theme      Switch TUI palette (/theme [amber|default|nord|catppuccin] [--save])",
    "/rename     Name current session for /resume (/rename <title>)",
    "/plugins    Show loaded plugins & hooks  ·  /mcp  MCP status (/mcp ping)",
    "/sandbox    Toggle or manage sandbox (/sandbox [off|on|mode|allow|remove] [--save])",
    "/security   Security status, policy guidance, sandbox menu, and Full Access",
    "/full-access  Enable compatibility security, sandbox off, and inherited child environment",
    "!cmd / !!   Run shell command (! adds output to context; !sudo runs interactively)",
    "/settings   Show active settings.json configuration",
    "/changelog  Show release notes for this version  ·  /help  Help",
    "/resume     Resume a previous session (/resume [path] | --list)",
    "/new        Start a fresh session without leaving Zpi",
    "/cost       Token, cache hit rate & cost (/stats alias)  ·  /context  Context Mode & breakdown",
    "/session    Session summary  ·  /help  Help  ·  /exit  Exit",
};

pub fn renderLinesAlloc(
    allocator: std.mem.Allocator,
    th: theme.Theme,
    spec: DialogSpec,
    cols_raw: usize,
) ![][]u8 {
    const max_cols = @max(12, cols_raw -| 1);

    var content_w = terminal.visibleWidth(spec.title) + 4;
    if (spec.hint.len > 0) {
        content_w = @max(content_w, terminal.visibleWidth(spec.hint) + 4);
    }
    for (spec.lines) |line| {
        content_w = @max(content_w, terminal.visibleWidth(line));
    }
    const inner_w = @min(content_w, @min(max_cols -| 4, 72));
    const box_w = inner_w + 4;

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| allocator.free(l);
        out.deinit(allocator);
    }

    // Top border: ╭─ Title ───╮
    {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(allocator);
        try th.paint(&row, allocator, theme.Theme.border, "╭─ ");
        try th.appendOpen(&row, allocator, theme.Theme.panel_title);
        const title_w = try terminal.appendClippedText(&row, allocator, spec.title, inner_w);
        try th.appendClose(&row, allocator);
        const rem = box_w -| (3 + title_w + 1);
        if (rem > 0) {
            try th.appendOpen(&row, allocator, theme.Theme.border);
            try row.append(allocator, ' ');
            var i: usize = 1;
            while (i < rem) : (i += 1) try row.appendSlice(allocator, "─");
            try row.appendSlice(allocator, "╮");
            try th.appendClose(&row, allocator);
        }
        try out.append(allocator, try row.toOwnedSlice(allocator));
    }

    // Body lines: │ <text>    │
    for (spec.lines) |line| {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(allocator);
        try th.paint(&row, allocator, theme.Theme.border, "│ ");
        const used: usize = if (th.mode != .none) blk: {
            if (std.mem.indexOf(u8, line, "  ")) |gap_idx| {
                if (gap_idx > 0 and gap_idx <= 16) {
                    var desc_start = gap_idx;
                    while (desc_start < line.len and line[desc_start] == ' ') : (desc_start += 1) {}
                    try th.appendOpen(&row, allocator, theme.Theme.accent);
                    const key_w = try terminal.appendClippedText(&row, allocator, line[0..gap_idx], inner_w);
                    try th.appendClose(&row, allocator);
                    const gap_w = try terminal.appendClippedText(&row, allocator, line[gap_idx..desc_start], inner_w -| key_w);
                    try th.appendOpen(&row, allocator, theme.Theme.panel_value);
                    const desc_w = try terminal.appendClippedText(&row, allocator, line[desc_start..], inner_w -| (key_w + gap_w));
                    try th.appendClose(&row, allocator);
                    break :blk key_w + gap_w + desc_w;
                }
            }
            try th.appendOpen(&row, allocator, theme.Theme.panel_value);
            const w = try terminal.appendClippedText(&row, allocator, line, inner_w);
            try th.appendClose(&row, allocator);
            break :blk w;
        } else try terminal.appendClippedText(&row, allocator, line, inner_w);
        if (used < inner_w) {
            for (0..inner_w - used) |_| try row.append(allocator, ' ');
        }
        try th.paint(&row, allocator, theme.Theme.border, " │");
        try out.append(allocator, try row.toOwnedSlice(allocator));
    }

    // Bottom border: ╰─── hint ─╯
    {
        var row: std.ArrayList(u8) = .empty;
        errdefer row.deinit(allocator);
        const hint_w = @min(terminal.visibleWidth(spec.hint), inner_w -| 1);
        const overhead: usize = if (hint_w > 0) 5 else 2;
        const dashes = box_w -| (hint_w + overhead);
        try th.appendOpen(&row, allocator, theme.Theme.border);
        try row.appendSlice(allocator, "╰");
        for (0..dashes) |_| try row.appendSlice(allocator, "─");
        try th.appendClose(&row, allocator);
        if (hint_w > 0) {
            try row.append(allocator, ' ');
            try th.appendOpen(&row, allocator, theme.Theme.muted);
            const actual_hint_w = try terminal.appendClippedText(&row, allocator, spec.hint, hint_w);
            try th.appendClose(&row, allocator);
            if (actual_hint_w < hint_w) {
                try th.appendOpen(&row, allocator, theme.Theme.border);
                for (0..hint_w - actual_hint_w) |_| try row.appendSlice(allocator, "─");
                try th.appendClose(&row, allocator);
            }
            try th.paint(&row, allocator, theme.Theme.border, " ─╯");
        } else {
            try th.paint(&row, allocator, theme.Theme.border, "╯");
        }
        try out.append(allocator, try row.toOwnedSlice(allocator));
    }

    return try out.toOwnedSlice(allocator);
}

test "PopupDialog renders width-bounded bordered cards and honors NO_COLOR" {
    const a = std.testing.allocator;
    const lines = try renderLinesAlloc(
        a,
        theme.Theme.init(.none),
        .{ .title = "Keyboard shortcuts", .lines = &hotkeys_lines },
        80,
    );
    defer {
        for (lines) |l| a.free(l);
        a.free(lines);
    }
    try std.testing.expectEqual(hotkeys_lines.len + 2, lines.len);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "Keyboard shortcuts") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[1], "Submit prompt") != null);
    for (lines) |l| {
        try std.testing.expect(std.mem.indexOf(u8, l, "\x1b[") == null);
        try std.testing.expect(terminal.visibleWidth(l) <= 79);
    }

    const narrow = try renderLinesAlloc(
        a,
        theme.Theme.init(.ansi16),
        .{ .title = "Help", .lines = &help_lines },
        24,
    );
    defer {
        for (narrow) |l| a.free(l);
        a.free(narrow);
    }
    for (narrow) |l| {
        try std.testing.expect(terminal.visibleWidth(l) <= 23);
    }

    for ([_]theme.Preset{ .default, .amber, .nord, .catppuccin }) |preset| {
        const th = theme.Theme.initWithPreset(.truecolor, preset);
        const themed = try renderLinesAlloc(
            a,
            th,
            .{ .title = "Keyboard shortcuts", .lines = &hotkeys_lines },
            60,
        );
        defer {
            for (themed) |l| a.free(l);
            a.free(themed);
        }
        const expected_w = terminal.visibleWidth(themed[0]);
        try std.testing.expect(expected_w <= 59);
        for (themed) |l| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(l));
            try std.testing.expectEqual(expected_w, terminal.visibleWidth(l));
        }
    }
}

test "dialog pages stay in bounds and support line and page navigation" {
    try std.testing.expectEqual(Range{ .start = 10, .end = 20 }, visibleRange(39, 10, 10));
    try std.testing.expectEqual(Range{ .start = 29, .end = 39 }, visibleRange(39, 10, 99));
    try std.testing.expectEqual(Range{ .start = 0, .end = 3 }, visibleRange(3, 10, 5));
    try std.testing.expectEqual(@as(usize, 11), scrollOffset(10, 39, 10, 'j'));
    try std.testing.expectEqual(@as(usize, 20), scrollOffset(10, 39, 10, ']'));
    try std.testing.expectEqual(@as(usize, 0), scrollOffset(4, 39, 10, '['));
    try std.testing.expect(isScrollKey(' '));
    try std.testing.expect(!isScrollKey('x'));
    try std.testing.expectEqual(@as(?u8, 'k'), scrollKeyForEscape("[A"));
    try std.testing.expectEqual(@as(?u8, ']'), scrollKeyForEscape("[6~"));
    try std.testing.expectEqual(@as(?u8, null), scrollKeyForEscape("[C"));
}
