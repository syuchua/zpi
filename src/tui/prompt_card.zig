//! Framed modal prompt cards for interactive approvals and `ask_user` dialogs.
const std = @import("std");
const agent = @import("agent");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");

pub const PromptCardSpec = struct {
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

pub fn firstCardOptionRow(body_len: usize) usize {
    return 1 + body_len + @intFromBool(body_len > 0);
}

pub fn approvalOption(index: usize) agent.security.ApprovalOutcome {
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

pub fn renderFramedPromptCardAlloc(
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
