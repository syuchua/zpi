//! Unified theme-aware formatter for local slash-command reports, status notices,
//! and bang-shell feedback. Degrades cleanly to plain UTF-8 text when `NO_COLOR`
//! is active and preserves contiguous substrings expected by interactive tests.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

/// Style a single-line status notice such as `[model: ...]`, `[theme: ...]`,
/// `[command complete]`, or `Usage: ...` using the active theme palette while
/// keeping the literal notice text contiguous.
pub fn formatNoticeAlloc(allocator: std.mem.Allocator, th: theme.Theme, raw: []const u8) ![]u8 {
    const safe = try terminal.safeUtf8Alloc(allocator, raw);
    defer allocator.free(safe);
    if (th.mode == .none) return allocator.dupe(u8, safe);

    const has_nl = std.mem.endsWith(u8, safe, "\n");
    const body = if (has_nl) safe[0 .. safe.len - 1] else safe;
    const trimmed = std.mem.trim(u8, body, " \t");
    if (trimmed.len == 0) return allocator.dupe(u8, safe);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (std.mem.startsWith(u8, trimmed, "zpi:") or
        std.mem.startsWith(u8, trimmed, "Shell command failed") or
        std.mem.startsWith(u8, trimmed, "Invalid ") or
        std.mem.eql(u8, trimmed, "[command failed]"))
    {
        try th.paint(&out, allocator, theme.Theme.tool_err, body);
    } else if (std.mem.startsWith(u8, trimmed, "Usage:")) {
        const prefix_offset = std.mem.indexOf(u8, body, "Usage:") orelse 0;
        if (prefix_offset > 0) try out.appendSlice(allocator, body[0..prefix_offset]);
        try th.paint(&out, allocator, theme.Theme.warn, "Usage:");
        try th.paint(&out, allocator, theme.Theme.muted, body[prefix_offset + "Usage:".len ..]);
    } else if (std.mem.startsWith(u8, trimmed, "[model:") or
        std.mem.startsWith(u8, trimmed, "[theme:") or
        std.mem.startsWith(u8, trimmed, "[thinking:") or
        std.mem.startsWith(u8, trimmed, "[branched ") or
        std.mem.startsWith(u8, trimmed, "[session renamed:") or
        std.mem.startsWith(u8, trimmed, "[new session]") or
        std.mem.startsWith(u8, trimmed, "[resumed:") or
        std.mem.startsWith(u8, trimmed, "[context:"))
    {
        try th.paint(&out, allocator, theme.Theme.panel_title, body);
    } else if (std.mem.eql(u8, trimmed, "[command complete]") or
        std.mem.startsWith(u8, trimmed, "[plan: enabled") or
        std.mem.startsWith(u8, trimmed, "[export:") or
        std.mem.startsWith(u8, trimmed, "Authenticated ") or
        std.mem.startsWith(u8, trimmed, "Granted ") or
        std.mem.startsWith(u8, trimmed, "Sandbox mode set "))
    {
        try th.paint(&out, allocator, theme.Theme.tool_ok, body);
    } else if (std.mem.startsWith(u8, trimmed, "FULL ACCESS ") or
        std.mem.startsWith(u8, trimmed, "[plan: disabled") or
        std.mem.startsWith(u8, trimmed, "[plan: inactive"))
    {
        try th.paint(&out, allocator, theme.Theme.warn, body);
    } else if (std.mem.startsWith(u8, trimmed, "[output added") or
        std.mem.startsWith(u8, trimmed, "[command output excluded") or
        std.mem.startsWith(u8, trimmed, "[command summary added") or
        std.mem.startsWith(u8, trimmed, "[command excluded") or
        std.mem.startsWith(u8, trimmed, "[already at this entry]") or
        std.mem.startsWith(u8, trimmed, "[interactive shell"))
    {
        try th.paint(&out, allocator, theme.Theme.muted, body);
    } else {
        try th.paint(&out, allocator, theme.Theme.panel_value, body);
    }

    if (has_nl) try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// Returns true iff `raw` is valid UTF-8 containing at least one CSI SGR
/// sequence (`\x1b[...m`) and no disallowed control or non-SGR escape sequences.
fn hasTrustedAnsiSgrOnly(raw: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(raw)) return false;
    var saw_sgr = false;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == 0x1b) {
            if (i + 2 >= raw.len or raw[i + 1] != '[') return false;
            var j = i + 2;
            while (j < raw.len and ((raw[j] >= '0' and raw[j] <= '9') or raw[j] == ';')) : (j += 1) {}
            if (j >= raw.len or raw[j] != 'm') return false;
            saw_sgr = true;
            i = j + 1;
            continue;
        }
        if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7f) return false;
        i += 1;
    }
    return saw_sgr;
}

/// Style structured local command output (`/cost`, `/session`, `/context`,
/// `/security`, `/plugins`, `/settings`, `/sandbox`, `/model --list`, `/theme list`,
/// etc.) with a cohesive left rail, themed section titles, key/value contrast,
/// and semantic status coloring.
/// Trusted pre-styled ANSI SGR output (valid UTF-8 with SGR-only escapes and no
/// control characters) is preserved verbatim; all other input is sanitized via
/// `terminal.safeUtf8Alloc` before styling.
pub fn formatStructuredOutputAlloc(allocator: std.mem.Allocator, th: theme.Theme, raw: []const u8) ![]u8 {
    if (th.mode != .none and hasTrustedAnsiSgrOnly(raw)) {
        return allocator.dupe(u8, raw);
    }
    const safe = try terminal.safeUtf8Alloc(allocator, raw);
    defer allocator.free(safe);
    if (th.mode == .none) return allocator.dupe(u8, safe);

    const has_trailing_nl = std.mem.endsWith(u8, safe, "\n");
    const content = if (has_trailing_nl) safe[0 .. safe.len - 1] else safe;

    // Single-line notices use the compact notice formatter.
    if (std.mem.indexOfScalar(u8, content, '\n') == null) {
        return formatNoticeAlloc(allocator, th, safe);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_idx: usize = 0;
    var first_line = true;
    while (lines.next()) |line| : (line_idx += 1) {
        if (!first_line) try out.append(allocator, '\n');
        first_line = false;

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) {
            try th.paint(&out, allocator, theme.Theme.border, "│");
            continue;
        }

        // First line header (e.g. "Usage, Cache & Cost", "Session Info", "Themes:", "Session tree (active: ...)")
        if (line_idx == 0 and isHeaderLine(trimmed)) {
            try th.paint(&out, allocator, theme.Theme.accent, "● ");
            try th.paint(&out, allocator, theme.Theme.panel_title, trimmed);
            continue;
        }

        // Sub-section heading (e.g. "Top tool outputs in active context:")
        if (line.len > 0 and line[0] != ' ' and std.mem.endsWith(u8, trimmed, ":") and std.mem.indexOf(u8, trimmed, ": ") == null) {
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            try th.paint(&out, allocator, theme.Theme.accent, trimmed);
            continue;
        }

        // Usage / hint lines
        if (std.mem.startsWith(u8, trimmed, "Usage:") or std.mem.startsWith(u8, trimmed, "Use ")) {
            try th.paint(&out, allocator, theme.Theme.border, "╰ ");
            if (std.mem.startsWith(u8, trimmed, "Usage:")) {
                try th.paint(&out, allocator, theme.Theme.warn, "Usage:");
                try th.paint(&out, allocator, theme.Theme.muted, trimmed["Usage:".len..]);
            } else {
                try th.paint(&out, allocator, theme.Theme.muted, trimmed);
            }
            continue;
        }

        // Error lines
        if (std.mem.startsWith(u8, trimmed, "zpi:")) {
            try th.paint(&out, allocator, theme.Theme.tool_err, line);
            continue;
        }

        // Bracketed notice line embedded in multi-line output
        if (trimmed.len >= 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
            const styled_notice = try formatNoticeAlloc(allocator, th, trimmed);
            defer allocator.free(styled_notice);
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            try out.appendSlice(allocator, styled_notice);
            continue;
        }

        // Active marker rows (`* provider/model` or `  * amber ...`)
        if (isActiveListRow(line)) |split| {
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            if (split.indent.len > 0) try out.appendSlice(allocator, split.indent);
            try th.paint(&out, allocator, theme.Theme.tool_ok, "*");
            try th.paint(&out, allocator, theme.Theme.panel_title, split.rest);
            continue;
        }

        // Key: Value rows
        if (findKeyValueSplit(line)) |kv| {
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            if (kv.indent.len > 0) try out.appendSlice(allocator, kv.indent);
            try th.paint(&out, allocator, theme.Theme.panel_key, kv.key_with_colon);
            try out.appendSlice(allocator, kv.gap);
            try paintSemanticValue(&out, allocator, th, kv.key_trimmed, kv.value);
            continue;
        }

        // Plain body line inside card
        try th.paint(&out, allocator, theme.Theme.border, "│ ");
        try th.paint(&out, allocator, theme.Theme.panel_value, line);
    }

    if (has_trailing_nl) try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

fn isHeaderLine(trimmed: []const u8) bool {
    if (std.mem.startsWith(u8, trimmed, "Usage:") or std.mem.startsWith(u8, trimmed, "zpi:")) return false;
    if (std.mem.endsWith(u8, trimmed, ":")) return true;
    if (std.mem.startsWith(u8, trimmed, "Session tree")) return true;
    // Short title without ": " (e.g. "Usage, Cache & Cost", "Session Info", "Context Breakdown")
    return std.mem.indexOf(u8, trimmed, ": ") == null and trimmed.len <= 64;
}

const ActiveRow = struct {
    indent: []const u8,
    rest: []const u8,
};

fn isActiveListRow(line: []const u8) ?ActiveRow {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    if (i + 1 < line.len and line[i] == '*' and line[i + 1] == ' ') {
        return .{ .indent = line[0..i], .rest = line[i + 1 ..] };
    }
    return null;
}

const KeyValue = struct {
    indent: []const u8,
    key_with_colon: []const u8,
    key_trimmed: []const u8,
    gap: []const u8,
    value: []const u8,
};

fn findKeyValueSplit(line: []const u8) ?KeyValue {
    var indent_end: usize = 0;
    while (indent_end < line.len and line[indent_end] == ' ') : (indent_end += 1) {}
    const rest = line[indent_end..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    if (colon == 0 or colon > 36) return null;
    // Require whitespace after colon so URLs like https:// or paths aren't split.
    if (colon + 1 >= rest.len or rest[colon + 1] != ' ') return null;
    var val_start = colon + 1;
    while (val_start < rest.len and rest[val_start] == ' ') : (val_start += 1) {}
    return .{
        .indent = line[0..indent_end],
        .key_with_colon = rest[0 .. colon + 1],
        .key_trimmed = rest[0..colon],
        .gap = rest[colon + 1 .. val_start],
        .value = rest[val_start..],
    };
}

fn paintSemanticValue(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    th: theme.Theme,
    key: []const u8,
    value: []const u8,
) !void {
    if (std.mem.eql(u8, key, "Model") or std.mem.eql(u8, key, "Active")) {
        try th.paint(out, allocator, theme.Theme.panel_title, value);
        return;
    }
    if (std.mem.eql(u8, key, "Prompt cache") or std.mem.eql(u8, key, "Cache savings")) {
        try th.paint(out, allocator, theme.Theme.tool_ok, value);
        return;
    }
    if (std.mem.eql(u8, key, "Estimated cost")) {
        const spec = if (std.mem.indexOfScalar(u8, value, '$') != null) theme.Theme.accent else theme.Theme.muted;
        try th.paint(out, allocator, spec, value);
        return;
    }
    if (std.mem.eql(u8, key, "Sandbox") or std.mem.eql(u8, key, "Security mode") or std.mem.eql(u8, key, "Audit log")) {
        const spec = if (std.mem.startsWith(u8, value, "off") or std.mem.startsWith(u8, value, "disabled"))
            theme.Theme.warn
        else if (std.mem.startsWith(u8, value, "workspace-write") or std.mem.startsWith(u8, value, "read-only") or std.mem.startsWith(u8, value, "secure") or std.mem.startsWith(u8, value, "enabled"))
            theme.Theme.tool_ok
        else
            theme.Theme.panel_value;
        try th.paint(out, allocator, spec, value);
        return;
    }
    try th.paint(out, allocator, theme.Theme.panel_value, value);
}

test "command_card preserves plain text in NO_COLOR mode" {
    const a = std.testing.allocator;
    const sample = "Usage, Cache & Cost\n\nModel: vibe/deepseek\n";
    const plain = try formatStructuredOutputAlloc(a, theme.Theme.init(.none), sample);
    defer a.free(plain);
    try std.testing.expectEqualStrings(sample, plain);

    const notice = try formatNoticeAlloc(a, theme.Theme.init(.none), "[model: a/b (openai_completions), thinking: high]\n");
    defer a.free(notice);
    try std.testing.expectEqualStrings("[model: a/b (openai_completions), thinking: high]\n", notice);
}

test "command_card styles structured reports and keeps literal substrings intact" {
    const a = std.testing.allocator;
    const th = theme.Theme.initWithPreset(.truecolor, .amber);

    const sample =
        "Usage, Cache & Cost\n" ++
        "\n" ++
        "Model: vibe/deepseek/deepseek-flash (openai-completions)\n" ++
        "Prompt cache: 85.3% hit rate (read 9000, write 0)\n" ++
        "Estimated cost: $0.000478\n";
    const styled = try formatStructuredOutputAlloc(a, th, sample);
    defer a.free(styled);
    try std.testing.expect(std.mem.indexOf(u8, styled, "Usage, Cache & Cost") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "● ") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "│ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, styled, "\x1b[") != null);

    const notice = try formatNoticeAlloc(a, th, "[model: settings-resp/gpt-5 (openai_responses), thinking: medium]\n");
    defer a.free(notice);
    try std.testing.expect(std.mem.indexOf(u8, notice, "[model: settings-resp/gpt-5 (openai_responses), thinking: medium]") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "\x1b[") != null);
}

test "command_card preserves indented Usage notices and extra whitespace" {
    const a = std.testing.allocator;
    const th = theme.Theme.initWithPreset(.truecolor, .amber);

    const raw = "  Usage:   /theme <amber|default|nord|catppuccin> [--save]\n";
    const styled = try formatNoticeAlloc(a, th, raw);
    defer a.free(styled);

    const stripped = try terminal.stripAnsi(a, styled);
    defer a.free(stripped);
    try std.testing.expectEqualStrings(raw, stripped);
}

test "command_card handles indented key/value, empty lines, CJK, and pre-styled ANSI" {
    const a = std.testing.allocator;
    const th = theme.Theme.initWithPreset(.truecolor, .nord);

    // Pre-styled ANSI SGR input passes through verbatim; non-SGR escape sequences are sanitized.
    const ansi_in = "\x1b[32mcustom\x1b[0m\n";
    const ansi_out = try formatStructuredOutputAlloc(a, th, ansi_in);
    defer a.free(ansi_out);
    try std.testing.expectEqualStrings(ansi_in, ansi_out);

    const osc_in = "\x1b]0;evil\x07line\n";
    const osc_out = try formatStructuredOutputAlloc(a, th, osc_in);
    defer a.free(osc_out);
    try std.testing.expect(std.mem.indexOf(u8, osc_out, "\x1b]0;") == null);

    // Empty lines, indented key/value, and multi-byte UTF-8 stay valid and uncorrupted.
    const report =
        "上下文统计\n" ++
        "\n" ++
        "  System prompt:    ~120 tok (中文项目规则)\n" ++
        "  * vibe/deepseek   已启用\n" ++
        "  Usage: /context mode <auto|on|off>\n";
    const styled = try formatStructuredOutputAlloc(a, th, report);
    defer a.free(styled);
    try std.testing.expect(std.unicode.utf8ValidateSlice(styled));

    const stripped = try terminal.stripAnsi(a, styled);
    defer a.free(stripped);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "● 上下文统计") != null);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "│   System prompt:    ~120 tok (中文项目规则)") != null);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "│   * vibe/deepseek   已启用") != null);
    try std.testing.expect(std.mem.indexOf(u8, stripped, "╰ Usage: /context mode <auto|on|off>") != null);

    // NO_COLOR keeps exact bytes verbatim.
    const plain = try formatStructuredOutputAlloc(a, theme.Theme.init(.none), report);
    defer a.free(plain);
    try std.testing.expectEqualStrings(report, plain);
}
