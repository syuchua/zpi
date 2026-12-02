//! Incremental Markdown line styler for streaming terminal output.
//! Provides framed code fences, lightweight token-level syntax highlighting,
//! diff fence coloring, inline code/bold/italic/links, ordered lists, and tables
//! while never dropping or corrupting user-visible characters.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const CodeLang = enum {
    plain,
    zig,
    rust,
    c_like,
    js_ts,
    python,
    shell,
    json,
    diff,
};

pub const MarkdownStyler = struct {
    in_code_fence: bool = false,
    code_lang: CodeLang = .plain,

    pub fn hasSyntax(line: []const u8) bool {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) return false;
        if (std.mem.startsWith(u8, trimmed, "```")) return true;
        if (trimmed[0] == '#' and headingLevel(trimmed) != null) return true;
        if (std.mem.startsWith(u8, trimmed, "> ")) return true;
        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) return true;
        if (orderedListPrefixLen(trimmed) != null) return true;
        if (trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null) return true;
        if (isHorizontalRule(trimmed)) return true;
        if (std.mem.indexOfScalar(u8, line, '`') != null) return true;
        if (std.mem.indexOf(u8, line, "~~") != null) return true;
        if (std.mem.indexOf(u8, line, "**") != null) return true;
        if (std.mem.indexOfScalar(u8, line, '*') != null) return true;
        if (std.mem.indexOf(u8, line, "](") != null) return true;
        return false;
    }

    pub fn styleLine(self: *MarkdownStyler, allocator: std.mem.Allocator, th: theme.Theme, raw_line: []const u8) ![]u8 {
        var sanitized: std.ArrayList(u8) = .empty;
        defer sanitized.deinit(allocator);
        try terminal.appendSanitizedText(&sanitized, allocator, std.mem.trimEnd(u8, raw_line, "\r"));
        const line = sanitized.items;

        if (th.mode == .none) {
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "```")) {
                self.in_code_fence = !self.in_code_fence;
                self.code_lang = if (self.in_code_fence) parseCodeLang(trimmed[3..]) else .plain;
            }
            return try allocator.dupe(u8, line);
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            const indent_len = line.len - trimmed.len;
            try out.appendSlice(allocator, line[0..indent_len]);
            if (!self.in_code_fence) {
                const raw_lang = std.mem.trim(u8, trimmed[3..], " \t");
                self.in_code_fence = true;
                self.code_lang = parseCodeLang(raw_lang);
                try th.paint(&out, allocator, theme.Theme.border, "╭─");
                if (raw_lang.len > 0) {
                    try out.append(allocator, ' ');
                    try th.paint(&out, allocator, theme.Theme.md_fence, raw_lang[0..@min(raw_lang.len, 24)]);
                    try out.append(allocator, ' ');
                }
                try th.paint(&out, allocator, theme.Theme.border, "────────────────────────");
            } else {
                self.in_code_fence = false;
                self.code_lang = .plain;
                try th.paint(&out, allocator, theme.Theme.border, "╰──────────────────────────────");
            }
            return try out.toOwnedSlice(allocator);
        }

        if (self.in_code_fence) {
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            try appendHighlightedCode(&out, allocator, th, self.code_lang, line);
            return try out.toOwnedSlice(allocator);
        }

        if (isHorizontalRule(std.mem.trim(u8, line, " \t"))) {
            try th.paint(&out, allocator, theme.Theme.border, "────────────────────────────────");
            return try out.toOwnedSlice(allocator);
        }

        if (headingLevel(trimmed)) |level| {
            const heading = std.mem.trim(u8, trimmed[level..], " \t");
            const end = std.mem.trimEnd(u8, heading, "#").len;
            const content = if (end > 0 and end < heading.len and (heading[end - 1] == ' ' or heading[end - 1] == '\t'))
                std.mem.trimEnd(u8, heading[0..end], " \t")
            else
                heading;
            try th.paint(&out, allocator, theme.Theme.md_heading, content);
            return try out.toOwnedSlice(allocator);
        }

        if (std.mem.startsWith(u8, trimmed, "> ")) {
            const indent_len = line.len - trimmed.len;
            try out.appendSlice(allocator, line[0..indent_len]);
            try th.paint(&out, allocator, theme.Theme.border, "│ ");
            try th.paint(&out, allocator, theme.Theme.md_quote, trimmed[2..]);
            return try out.toOwnedSlice(allocator);
        }

        if (std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* ")) {
            const indent_len = line.len - trimmed.len;
            try out.appendSlice(allocator, line[0..indent_len]);
            const item = trimmed[2..];
            if (item.len >= 4 and item[0] == '[' and (item[1] == ' ' or item[1] == 'x' or item[1] == 'X') and item[2] == ']' and item[3] == ' ') {
                try th.paint(&out, allocator, theme.Theme.accent, if (item[1] == 'x' or item[1] == 'X') "☑ " else "☐ ");
                try appendInlineStyled(&out, allocator, th, item[4..]);
            } else {
                try th.paint(&out, allocator, theme.Theme.accent, "• ");
                try appendInlineStyled(&out, allocator, th, item);
            }
            return try out.toOwnedSlice(allocator);
        }

        if (orderedListPrefixLen(trimmed)) |plen| {
            const indent_len = line.len - trimmed.len;
            try out.appendSlice(allocator, line[0..indent_len]);
            try th.paint(&out, allocator, theme.Theme.accent, trimmed[0..plen]);
            try appendInlineStyled(&out, allocator, th, trimmed[plen..]);
            return try out.toOwnedSlice(allocator);
        }

        if (trimmed.len >= 3 and trimmed[0] == '|' and std.mem.indexOfScalarPos(u8, trimmed, 1, '|') != null) {
            const indent_len = line.len - trimmed.len;
            try out.appendSlice(allocator, line[0..indent_len]);
            if (isTableSeparatorRow(trimmed)) {
                try th.paint(&out, allocator, theme.Theme.border, trimmed);
            } else {
                try appendTableRowStyled(&out, allocator, th, trimmed);
            }
            return try out.toOwnedSlice(allocator);
        }

        try appendInlineStyled(&out, allocator, th, line);
        return try out.toOwnedSlice(allocator);
    }

    pub fn styleWrappedLineAlloc(
        self: *MarkdownStyler,
        allocator: std.mem.Allocator,
        th: theme.Theme,
        raw_line: []const u8,
        max_cols: usize,
    ) ![]u8 {
        const styled = try self.styleLine(allocator, th, raw_line);
        defer allocator.free(styled);
        return try terminal.wrapAnsiAlloc(allocator, styled, max_cols);
    }
};

fn parseCodeLang(raw: []const u8) CodeLang {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .plain;
    var end: usize = 0;
    while (end < trimmed.len and !std.ascii.isWhitespace(trimmed[end])) : (end += 1) {}
    const lang = trimmed[0..end];
    if (std.ascii.eqlIgnoreCase(lang, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(lang, "rust") or std.ascii.eqlIgnoreCase(lang, "rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(lang, "c") or std.ascii.eqlIgnoreCase(lang, "cpp") or std.ascii.eqlIgnoreCase(lang, "c++") or std.ascii.eqlIgnoreCase(lang, "h") or std.ascii.eqlIgnoreCase(lang, "go") or std.ascii.eqlIgnoreCase(lang, "java")) return .c_like;
    if (std.ascii.eqlIgnoreCase(lang, "js") or std.ascii.eqlIgnoreCase(lang, "ts") or std.ascii.eqlIgnoreCase(lang, "jsx") or std.ascii.eqlIgnoreCase(lang, "tsx") or std.ascii.eqlIgnoreCase(lang, "javascript") or std.ascii.eqlIgnoreCase(lang, "typescript")) return .js_ts;
    if (std.ascii.eqlIgnoreCase(lang, "py") or std.ascii.eqlIgnoreCase(lang, "python")) return .python;
    if (std.ascii.eqlIgnoreCase(lang, "sh") or std.ascii.eqlIgnoreCase(lang, "bash") or std.ascii.eqlIgnoreCase(lang, "zsh") or std.ascii.eqlIgnoreCase(lang, "shell")) return .shell;
    if (std.ascii.eqlIgnoreCase(lang, "json") or std.ascii.eqlIgnoreCase(lang, "jsonc") or std.ascii.eqlIgnoreCase(lang, "context")) return .json;
    if (std.ascii.eqlIgnoreCase(lang, "diff") or std.ascii.eqlIgnoreCase(lang, "patch")) return .diff;
    return .plain;
}

fn appendHighlightedCode(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, lang: CodeLang, line: []const u8) !void {
    if (line.len == 0) return;
    if (lang == .plain) {
        try th.paint(out, a, theme.Theme.md_code, line);
        return;
    }
    if (lang == .diff) {
        if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++")) {
            try th.paint(out, a, theme.Theme.diff_add, line);
        } else if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---")) {
            try th.paint(out, a, theme.Theme.diff_del, line);
        } else if (std.mem.startsWith(u8, line, "@@")) {
            try th.paint(out, a, theme.Theme.diff_hunk, line);
        } else {
            try th.paint(out, a, theme.Theme.muted, line);
        }
        return;
    }
    if (lang == .json) {
        try appendHighlightedJson(out, a, th, line);
        return;
    }

    const hash_comment = (lang == .python or lang == .shell);
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        // Line comments
        if (!hash_comment and i + 1 < line.len and c == '/' and line[i + 1] == '/') {
            try th.paint(out, a, theme.Theme.syn_comment, line[i..]);
            return;
        }
        if (hash_comment and c == '#') {
            try th.paint(out, a, theme.Theme.syn_comment, line[i..]);
            return;
        }
        // Quoted strings
        if (c == '"' or c == '\'') {
            const end = scanQuoted(line, i, c);
            try th.paint(out, a, theme.Theme.syn_string, line[i..end]);
            i = end;
            continue;
        }
        // Zig builtins like @import
        if (lang == .zig and c == '@' and i + 1 < line.len and std.ascii.isAlphabetic(line[i + 1])) {
            var end = i + 1;
            while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_type, line[i..end]);
            i = end;
            continue;
        }
        // Numbers
        if (std.ascii.isDigit(c) and (i == 0 or !isIdentChar(line[i - 1]))) {
            var end = i + 1;
            while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_' or line[end] == '.')) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_number, line[i..end]);
            i = end;
            continue;
        }
        // Identifiers / keywords / types
        if (std.ascii.isAlphabetic(c) or c == '_') {
            var end = i + 1;
            while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
            const word = line[i..end];
            if (isKeyword(lang, word)) {
                try th.paint(out, a, theme.Theme.syn_keyword, word);
            } else if (isPrimitiveType(lang, word) or (word.len >= 2 and std.ascii.isUpper(word[0]) and hasLower(word[1..]))) {
                try th.paint(out, a, theme.Theme.syn_type, word);
            } else {
                try out.appendSlice(a, word);
            }
            i = end;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
}

fn appendHighlightedJson(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '"') {
            const end = scanQuoted(line, i, '"');
            var look = end;
            while (look < line.len and (line[look] == ' ' or line[look] == '\t')) : (look += 1) {}
            const is_key = look < line.len and line[look] == ':';
            try th.paint(out, a, if (is_key) theme.Theme.accent else theme.Theme.syn_string, line[i..end]);
            i = end;
            continue;
        }
        if ((std.ascii.isDigit(c) or (c == '-' and i + 1 < line.len and std.ascii.isDigit(line[i + 1]))) and (i == 0 or !isIdentChar(line[i - 1]))) {
            var end = i + 1;
            while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == '.' or line[end] == 'e' or line[end] == 'E' or line[end] == '+' or line[end] == '-')) : (end += 1) {}
            try th.paint(out, a, theme.Theme.syn_number, line[i..end]);
            i = end;
            continue;
        }
        if (std.ascii.isAlphabetic(c)) {
            var end = i + 1;
            while (end < line.len and std.ascii.isAlphabetic(line[end])) : (end += 1) {}
            const word = line[i..end];
            if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null")) {
                try th.paint(out, a, theme.Theme.syn_keyword, word);
            } else {
                try out.appendSlice(a, word);
            }
            i = end;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
}

fn scanQuoted(line: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i + 1;
    }
    return line.len;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn hasLower(s: []const u8) bool {
    for (s) |c| if (std.ascii.isLower(c)) return true;
    return false;
}

fn isKeyword(lang: CodeLang, word: []const u8) bool {
    const common = [_][]const u8{
        "const", "var",      "let",       "fn",       "func",   "function", "def",    "pub",      "return",
        "if",    "else",     "for",       "while",    "switch", "match",    "break",  "continue", "struct",
        "enum",  "union",    "class",     "type",     "import", "from",     "export", "try",      "catch",
        "defer", "errdefer", "async",     "await",    "true",   "false",    "null",   "nil",      "None",
        "True",  "False",    "undefined", "comptime", "orelse",
    };
    for (common) |kw| if (std.mem.eql(u8, word, kw)) return true;
    return switch (lang) {
        .rust => std.mem.eql(u8, word, "mut") or std.mem.eql(u8, word, "impl") or std.mem.eql(u8, word, "trait") or std.mem.eql(u8, word, "use") or std.mem.eql(u8, word, "mod"),
        .shell => std.mem.eql(u8, word, "then") or std.mem.eql(u8, word, "fi") or std.mem.eql(u8, word, "do") or std.mem.eql(u8, word, "done") or std.mem.eql(u8, word, "esac") or std.mem.eql(u8, word, "case") or std.mem.eql(u8, word, "in") or std.mem.eql(u8, word, "local"),
        .python => std.mem.eql(u8, word, "with") or std.mem.eql(u8, word, "as") or std.mem.eql(u8, word, "yield") or std.mem.eql(u8, word, "lambda") or std.mem.eql(u8, word, "pass") or std.mem.eql(u8, word, "raise"),
        else => false,
    };
}

fn isPrimitiveType(lang: CodeLang, word: []const u8) bool {
    if (lang != .zig and lang != .rust and lang != .c_like and lang != .js_ts) return false;
    const types = [_][]const u8{
        "void", "bool", "u8",       "u16",       "u32",     "u64", "usize", "i8",    "i16",    "i32",    "i64",    "isize",
        "f32",  "f64",  "anyerror", "anyopaque", "anytype", "int", "char",  "float", "double", "string", "number",
    };
    for (types) |t| if (std.mem.eql(u8, word, t)) return true;
    return false;
}

fn headingLevel(trimmed: []const u8) ?usize {
    var count: usize = 0;
    while (count < trimmed.len and count < 6 and trimmed[count] == '#') : (count += 1) {}
    if (count == 0 or count >= trimmed.len) return null;
    if (trimmed[count] == ' ') return count;
    return null;
}

fn orderedListPrefixLen(trimmed: []const u8) ?usize {
    var i: usize = 0;
    while (i < trimmed.len and i < 4 and std.ascii.isDigit(trimmed[i])) : (i += 1) {}
    if (i == 0 or i + 1 >= trimmed.len) return null;
    if (trimmed[i] == '.' and trimmed[i + 1] == ' ') return i + 2;
    return null;
}

fn isTableSeparatorRow(trimmed: []const u8) bool {
    var saw_dash = false;
    for (trimmed) |c| {
        if (c == '-') {
            saw_dash = true;
        } else if (c != '|' and c != ':' and c != ' ' and c != '\t') {
            return false;
        }
    }
    return saw_dash;
}

fn appendTableRowStyled(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, trimmed: []const u8) !void {
    var start: usize = 0;
    for (trimmed, 0..) |c, idx| {
        if (c == '|') {
            if (idx > start) try appendInlineStyled(out, a, th, trimmed[start..idx]);
            try th.paint(out, a, theme.Theme.border, "│");
            start = idx + 1;
        }
    }
    if (start < trimmed.len) try appendInlineStyled(out, a, th, trimmed[start..]);
}

fn isHorizontalRule(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    const ch = trimmed[0];
    if (ch != '-' and ch != '*' and ch != '_') return false;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == ch) {
            count += 1;
        } else if (c != ' ') {
            return false;
        }
    }
    return count >= 3;
}

fn appendInlineStyled(out: *std.ArrayList(u8), a: std.mem.Allocator, th: theme.Theme, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                if (end > i + 1) {
                    try th.paint(out, a, theme.Theme.md_code, text[i + 1 .. end]);
                    i = end + 1;
                    continue;
                }
            }
        }
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                if (end > i + 2) {
                    try th.paint(out, a, theme.Theme.muted, text[i + 2 .. end]);
                    i = end + 2;
                    continue;
                }
            }
        }
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                if (end > i + 2) {
                    try th.paint(out, a, theme.Theme.bold_only, text[i + 2 .. end]);
                    i = end + 2;
                    continue;
                }
            }
        }
        if (text[i] == '*' and i + 1 < text.len and text[i + 1] != ' ' and text[i + 1] != '*') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '*')) |end| {
                if (end > i + 1 and text[end - 1] != ' ') {
                    try th.paint(out, a, theme.Theme.md_italic, text[i + 1 .. end]);
                    i = end + 1;
                    continue;
                }
            }
        }
        if (text[i] == '[') {
            if (std.mem.indexOfPos(u8, text, i + 1, "](")) |mid| {
                if (mid > i + 1) {
                    if (std.mem.indexOfScalarPos(u8, text, mid + 2, ')')) |close| {
                        if (close > mid + 2) {
                            try th.paint(out, a, theme.Theme.md_link, text[i + 1 .. mid]);
                            try out.append(a, ' ');
                            try th.paint(out, a, theme.Theme.muted, text[mid + 1 .. close + 1]);
                            i = close + 1;
                            continue;
                        }
                    }
                }
            }
        }
        try out.append(a, text[i]);
        i += 1;
    }
}

test "MarkdownStyler styles headings, framed syntax-highlighted code, diffs, links, lists, and tables" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);
    var styler = MarkdownStyler{};

    const h = try styler.styleLine(a, th, "## Overview ##");
    defer a.free(h);
    try std.testing.expect(std.mem.indexOf(u8, h, "\x1b[1;36mOverview\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "##") == null);

    const inline_line = try styler.styleLine(a, th, "- Use **Zig** *fast* `0.17.0` [docs](https://ziglang.org)");
    defer a.free(inline_line);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "• ") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "Zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "0.17.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "`0.17.0`") == null);
    try std.testing.expect(std.mem.indexOf(u8, inline_line, "\x1b[34mdocs\x1b[0m") != null);

    const task = try styler.styleLine(a, th, "- [x] Finished **work**");
    defer a.free(task);
    try std.testing.expect(std.mem.indexOf(u8, task, "☑ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, task, "Finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, task, "[x]") == null);

    const strike = try styler.styleLine(a, th, "Deprecated ~~syntax~~");
    defer a.free(strike);
    try std.testing.expect(std.mem.indexOf(u8, strike, "syntax") != null);
    try std.testing.expect(std.mem.indexOf(u8, strike, "~~") == null);

    const ordered = try styler.styleLine(a, th, "1. First step");
    defer a.free(ordered);
    try std.testing.expect(std.mem.indexOf(u8, ordered, "\x1b[36m1. \x1b[0m") != null);

    const f1 = try styler.styleLine(a, th, "```zig");
    defer a.free(f1);
    try std.testing.expect(styler.in_code_fence);
    try std.testing.expectEqual(CodeLang.zig, styler.code_lang);
    try std.testing.expect(std.mem.indexOf(u8, f1, "╭─") != null);
    try std.testing.expect(std.mem.indexOf(u8, f1, "zig") != null);

    const code = try styler.styleLine(a, th, "const x: u32 = 42; // hi");
    defer a.free(code);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[35mconst\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[36mu32\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\x1b[33m42\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "// hi") != null);

    const f2 = try styler.styleLine(a, th, "```");
    defer a.free(f2);
    try std.testing.expect(!styler.in_code_fence);
    try std.testing.expect(std.mem.indexOf(u8, f2, "╰─") != null);

    // Diff fence highlighting.
    const df1 = try styler.styleLine(a, th, "```diff");
    defer a.free(df1);
    const dadd = try styler.styleLine(a, th, "+added line");
    defer a.free(dadd);
    try std.testing.expect(std.mem.indexOf(u8, dadd, "\x1b[32m+added line\x1b[0m") != null);
    const df2 = try styler.styleLine(a, th, "```");
    defer a.free(df2);

    // ColorMode.none preserves plain text verbatim.
    const plain_styler_out = try styler.styleLine(a, theme.Theme.init(.none), "## Plain");
    defer a.free(plain_styler_out);
    try std.testing.expectEqualStrings("## Plain", plain_styler_out);

    const wrapped = try styler.styleWrappedLineAlloc(a, th, "- First item with **bold words** inside", 16);
    defer a.free(wrapped);
    var lines_it = std.mem.splitScalar(u8, wrapped, '\n');
    var count: usize = 0;
    while (lines_it.next()) |seg| {
        try std.testing.expect(terminal.visibleWidth(seg) <= 16);
        count += 1;
    }
    try std.testing.expect(count >= 2);
}
