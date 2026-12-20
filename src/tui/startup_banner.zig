//! Interactive startup banner and upgrade What's New changelog rendering.
const std = @import("std");
const root = @import("root.zig");
const terminal = @import("terminal.zig");
const terminalSize = terminal.terminalSize;
const theme = @import("theme.zig");
const components = root.components;
const ConversationView = root.ConversationView;
const Submit = root.Submit;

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

pub fn renderStartupBanner(io: std.Io, output: std.Io.File, submit: Submit, th: theme.Theme, view: ?*ConversationView) !usize {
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

pub fn renderChangelogBlock(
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
