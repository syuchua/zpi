//! Inline `/` command and `@` path autocomplete popup rendered below the editor.
//! Uses subsequence fuzzy matching, keeps scrollback intact, and clips to terminal width.
const std = @import("std");
const select_list = @import("select_list.zig");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const Kind = enum {
    command,
    path,
};

pub const Candidate = struct {
    label: []u8,
    description: []const u8 = "",
    score: i32 = 0,
    is_dir: bool = false,
};

pub const BuiltinCommandDesc = struct {
    name: []const u8,
    description: []const u8,
};

pub const builtin_commands = [_]BuiltinCommandDesc{
    .{ .name = "/help", .description = "Show help" },
    .{ .name = "/hotkeys", .description = "Show keyboard shortcuts" },
    .{ .name = "/changelog", .description = "Show release notes for this Zpi version" },
    .{ .name = "/search", .description = "Search transcript (Ctrl-F / Esc)" },
    .{ .name = "/session", .description = "Show session info" },
    .{ .name = "/rename", .description = "Rename current session (/rename <title>)" },
    .{ .name = "/cost", .description = "Show token usage, cache hit rate & cost" },
    .{ .name = "/stats", .description = "Show token, cache, cost & Context Mode analytics" },
    .{ .name = "/context", .description = "Context overview and Context Mode menu" },
    .{ .name = "/resume", .description = "Switch session" },
    .{ .name = "/new", .description = "Start a fresh session" },
    .{ .name = "/tree", .description = "Browse session branches" },
    .{ .name = "/model", .description = "Switch model" },
    .{ .name = "/login", .description = "Log in to an OAuth / subscription provider" },
    .{ .name = "/logout", .description = "Remove stored OAuth login" },
    .{ .name = "/auth", .description = "Provider status, login, and logout actions" },
    .{ .name = "/security", .description = "Security policy, sandbox options, and confirmed Full Access" },
    .{ .name = "/full-access", .description = "Enable Full Access after confirmation" },
    .{ .name = "/sandbox", .description = "Choose sandbox mode, save a default, or show status" },
    .{ .name = "/settings", .description = "Open settings, authentication, plugin, and security status" },
    .{ .name = "/thinking", .description = "Choose a thinking level" },
    .{ .name = "/theme", .description = "Choose a theme and optionally save it as default" },
    .{ .name = "/plugins", .description = "Show loaded plugins, hooks, and commands" },
    .{ .name = "/mcp", .description = "Show MCP servers and status (/mcp [ping])" },
    .{ .name = "/compact", .description = "Compact conversation context" },
    .{ .name = "/goal", .description = "Run autonomous goal loop until verified" },
    .{ .name = "/rewind", .description = "Undo file edits from recent turns" },
    .{ .name = "/plan", .description = "Open Plan Mode actions or use /plan [on|off|toggle|status]" },
    .{ .name = "/todo", .description = "Show current session task list" },
    .{ .name = "/diff", .description = "Show workspace git diff (/diff [--staged|--stat])" },
    .{ .name = "/export", .description = "Export full session history to Markdown" },
    .{ .name = "/history", .description = "Inspect full uncompacted session history" },
    .{ .name = "/copy", .description = "Copy last assistant reply to clipboard" },
    .{ .name = "/jobs", .description = "Manage background jobs (/jobs [run|logs|kill|clear])" },
    .{ .name = "/exit", .description = "Exit zpi" },
    .{ .name = "/quit", .description = "Quit zpi" },
};

pub fn isBuiltin(name: []const u8) bool {
    for (builtin_commands) |command| if (std.mem.eql(u8, command.name, name)) return true;
    return false;
}

pub const Popup = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Candidate) = .empty,
    kind: Kind = .command,
    token_start: usize = 0,
    token_end: usize = 0,
    selected: usize = 0,
    scroll: usize = 0,
    user_navigated: bool = false,
    dismissed: bool = false,
    last_token: []u8 = &.{},
    last_token_start: usize = 0,

    pub const max_visible: usize = 6;
    pub const max_dir_scan: usize = 256;
    pub const max_results: usize = 64;

    pub fn init(allocator: std.mem.Allocator) Popup {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Popup) void {
        self.clearItems();
        self.items.deinit(self.allocator);
        if (self.last_token.len > 0) self.allocator.free(self.last_token);
    }

    fn clearItems(self: *Popup) void {
        for (self.items.items) |item| self.allocator.free(item.label);
        self.items.clearRetainingCapacity();
        self.selected = 0;
        self.scroll = 0;
        self.user_navigated = false;
    }

    pub fn isOpen(self: *const Popup) bool {
        return !self.dismissed and self.items.items.len > 0;
    }

    pub fn dismiss(self: *Popup) void {
        self.dismissed = true;
        self.user_navigated = false;
    }

    pub fn clear(self: *Popup) void {
        self.clearItems();
        self.dismissed = false;
        if (self.last_token.len > 0) {
            self.allocator.free(self.last_token);
            self.last_token = &.{};
        }
        self.last_token_start = 0;
    }

    pub fn selectedItem(self: *const Popup) ?Candidate {
        if (!self.isOpen()) return null;
        if (self.selected >= self.items.items.len) return null;
        return self.items.items[self.selected];
    }

    pub fn moveUp(self: *Popup) void {
        if (!self.isOpen()) return;
        self.user_navigated = true;
        if (self.selected > 0) {
            self.selected -= 1;
        } else {
            self.selected = self.items.items.len - 1;
        }
        self.syncScroll();
    }

    pub fn moveDown(self: *Popup) void {
        if (!self.isOpen()) return;
        self.user_navigated = true;
        if (self.selected + 1 < self.items.items.len) {
            self.selected += 1;
        } else {
            self.selected = 0;
        }
        self.syncScroll();
    }

    fn syncScroll(self: *Popup) void {
        if (self.selected < self.scroll) {
            self.scroll = self.selected;
        } else if (self.selected >= self.scroll + max_visible) {
            self.scroll = self.selected + 1 - max_visible;
        }
    }

    pub fn commonPrefixLen(self: *const Popup) usize {
        if (self.items.items.len == 0) return 0;
        var len = self.items.items[0].label.len;
        for (self.items.items[1..]) |item| {
            len = @min(len, item.label.len);
            var i: usize = 0;
            while (i < len and self.items.items[0].label[i] == item.label[i]) : (i += 1) {}
            len = i;
        }
        return len;
    }

    pub fn refresh(
        self: *Popup,
        io: std.Io,
        buf: []const u8,
        cursor: usize,
        extra_commands: []const []const u8,
        cwd: ?[]const u8,
    ) !void {
        const clamped = @min(cursor, buf.len);
        var token_start = clamped;
        while (token_start > 0 and !std.ascii.isWhitespace(buf[token_start - 1])) : (token_start -= 1) {}
        const token = buf[token_start..clamped];

        const active_kind: ?Kind = if (token_start == 0 and token.len >= 1 and token[0] == '/')
            .command
        else if (token.len >= 1 and token[0] == '@')
            .path
        else
            null;

        if (active_kind == null) {
            self.clear();
            return;
        }

        const same_token = token_start == self.last_token_start and std.mem.eql(u8, token, self.last_token);
        if (same_token and self.dismissed) return;
        if (!same_token) {
            self.dismissed = false;
            if (self.last_token.len > 0) self.allocator.free(self.last_token);
            self.last_token = try self.allocator.dupe(u8, token);
            self.last_token_start = token_start;
        } else if (self.items.items.len > 0) {
            self.token_start = token_start;
            self.token_end = clamped;
            return;
        }

        self.clearItems();
        self.kind = active_kind.?;
        self.token_start = token_start;
        self.token_end = clamped;

        switch (active_kind.?) {
            .command => try self.populateCommands(token, extra_commands),
            .path => try self.populatePaths(io, token, cwd orelse "."),
        }
    }

    fn populateCommands(self: *Popup, token: []const u8, extra_commands: []const []const u8) !void {
        const query = token[1..];
        // Prefer prefix matches when any command starts with `query`; fall back to
        // subsequence fuzzy matching only when there are zero prefix matches.
        var has_prefix = false;
        if (query.len > 0) {
            for (builtin_commands) |cmd| {
                const body = if (cmd.name.len > 0 and cmd.name[0] == '/') cmd.name[1..] else cmd.name;
                if (body.len >= query.len and std.ascii.eqlIgnoreCase(body[0..query.len], query)) {
                    has_prefix = true;
                    break;
                }
            }
            if (!has_prefix) {
                for (extra_commands) |cmd| {
                    const body = if (cmd.len > 0 and cmd[0] == '/') cmd[1..] else cmd;
                    if (body.len >= query.len and std.ascii.eqlIgnoreCase(body[0..query.len], query)) {
                        has_prefix = true;
                        break;
                    }
                }
            }
        }

        for (builtin_commands) |cmd| {
            const score = rankCommand(query, cmd.name, has_prefix) orelse continue;
            try self.appendUniqueCommand(cmd.name, cmd.description, score);
        }
        for (extra_commands) |cmd| {
            const score = rankCommand(query, cmd, has_prefix) orelse continue;
            const desc: []const u8 = if (std.mem.startsWith(u8, cmd, "/plugin:")) "Plugin command" else if (std.mem.startsWith(u8, cmd, "/skill:")) "Skill" else "Template";
            try self.appendUniqueCommand(cmd, desc, score);
        }
        std.mem.sort(Candidate, self.items.items, {}, struct {
            fn less(_: void, l: Candidate, r: Candidate) bool {
                if (l.score != r.score) return l.score > r.score;
                return std.mem.order(u8, l.label, r.label) == .lt;
            }
        }.less);
    }

    fn rankCommand(query: []const u8, name: []const u8, prefix_only: bool) ?i32 {
        if (query.len == 0) return 0;
        const body = if (name.len > 0 and name[0] == '/') name[1..] else name;
        const is_prefix = body.len >= query.len and std.ascii.eqlIgnoreCase(body[0..query.len], query);
        if (prefix_only and !is_prefix) return null;
        const fuzzy = select_list.fuzzyMatch(query, body) orelse return null;
        return fuzzy + (if (is_prefix) @as(i32, 100) else 0);
    }

    fn appendUniqueCommand(self: *Popup, name: []const u8, desc: []const u8, score: i32) !void {
        for (self.items.items) |existing| {
            if (std.mem.eql(u8, existing.label, name)) return;
        }
        try self.items.append(self.allocator, .{
            .label = try self.allocator.dupe(u8, name),
            .description = desc,
            .score = score,
        });
    }

    const VirtualRef = struct {
        label: []const u8,
        match_key: []const u8,
        description: []const u8,
    };

    const virtual_refs = [_]VirtualRef{
        .{ .label = "@git:diff", .match_key = "git:diff", .description = "Unstaged workspace git diff" },
        .{ .label = "@git:staged", .match_key = "git:staged", .description = "Staged workspace git diff" },
    };

    fn populatePaths(self: *Popup, io: std.Io, token: []const u8, base_dir: []const u8) !void {
        const raw_prefix = token[1..];
        const slash_pos = std.mem.lastIndexOfScalar(u8, raw_prefix, '/');
        const dir_part = if (slash_pos) |idx| raw_prefix[0 .. idx + 1] else "";
        const leaf_part = if (slash_pos) |idx| raw_prefix[idx + 1 ..] else raw_prefix;

        if (dir_part.len == 0) {
            for (virtual_refs) |vref| {
                const score: i32 = if (leaf_part.len == 0)
                    -10
                else blk: {
                    const fuzzy = select_list.fuzzyMatch(leaf_part, vref.match_key) orelse continue;
                    const boost: i32 = if (vref.match_key.len >= leaf_part.len and std.ascii.eqlIgnoreCase(vref.match_key[0..leaf_part.len], leaf_part)) 120 else 0;
                    break :blk fuzzy + boost;
                };
                try self.items.append(self.allocator, .{
                    .label = try self.allocator.dupe(u8, vref.label),
                    .description = vref.description,
                    .score = score,
                });
            }
        }

        const scan_dir = if (dir_part.len == 0)
            try self.allocator.dupe(u8, base_dir)
        else
            try std.fs.path.resolveAlloc(self.allocator, &.{ base_dir, dir_part });
        defer self.allocator.free(scan_dir);

        var dir = std.Io.Dir.cwd().openDir(io, scan_dir, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        var scanned: usize = 0;
        while (it.next(io) catch null) |entry| {
            scanned += 1;
            if (scanned > max_dir_scan) break;
            if (std.mem.eql(u8, entry.name, ".git")) continue;
            if (leaf_part.len == 0 and entry.name.len > 0 and entry.name[0] == '.') continue;
            const fuzzy = if (leaf_part.len == 0)
                @as(i32, 0)
            else
                select_list.fuzzyMatch(leaf_part, entry.name) orelse continue;
            const prefix_boost: i32 = if (leaf_part.len > 0 and entry.name.len >= leaf_part.len and std.ascii.eqlIgnoreCase(entry.name[0..leaf_part.len], leaf_part)) 100 else 0;
            const is_dir = entry.kind == .directory;
            const label = if (is_dir)
                try std.fmt.allocPrint(self.allocator, "@{s}{s}/", .{ dir_part, entry.name })
            else
                try std.fmt.allocPrint(self.allocator, "@{s}{s}", .{ dir_part, entry.name });
            errdefer self.allocator.free(label);

            var dup = false;
            for (self.items.items) |existing| {
                if (std.mem.eql(u8, existing.label, label)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                self.allocator.free(label);
                continue;
            }
            try self.items.append(self.allocator, .{
                .label = label,
                .score = fuzzy + prefix_boost + (if (is_dir) @as(i32, 5) else 0),
                .is_dir = is_dir,
            });
            if (self.items.items.len >= max_results) break;
        }

        // When typing a workspace-wide fuzzy query (no `/`), enrich with `.gitignore`-aware
        // `fd` results if available, bounded by a short timeout.
        if (dir_part.len == 0 and leaf_part.len >= 2 and self.items.items.len < max_results) {
            self.appendFdMatches(io, scan_dir, leaf_part) catch {};
        }

        std.mem.sort(Candidate, self.items.items, {}, struct {
            fn less(_: void, l: Candidate, r: Candidate) bool {
                if (l.score != r.score) return l.score > r.score;
                return std.mem.order(u8, l.label, r.label) == .lt;
            }
        }.less);
    }

    fn appendFdMatches(self: *Popup, io: std.Io, base_dir: []const u8, query: []const u8) !void {
        const pattern = try fdSubsequencePattern(self.allocator, query);
        defer self.allocator.free(pattern);
        var options: std.process.RunOptions = .{
            .argv = undefined,
            .cwd = .{ .path = base_dir },
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(4096),
            .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(250), .clock = .awake }) },
        };
        var argv = [_][]const u8{ "fd", "--type", "f", "--max-results", "400", "--max-depth", "6", "--color", "never", "--exclude", ".git", "--exclude", ".zig-cache", "--exclude", "node_modules", "--full-path", "--ignore-case", "--print0", "--", pattern };
        options.argv = &argv;
        const res = std.process.run(self.allocator, io, options) catch |err| blk: {
            if (err != error.FileNotFound) return err;
            // Debian and Ubuntu package the executable as fdfind.
            argv[0] = "fdfind";
            break :blk try std.process.run(self.allocator, io, options);
        };
        defer {
            self.allocator.free(res.stdout);
            self.allocator.free(res.stderr);
        }
        if (res.term != .exited or res.term.exited != 0) return;
        var lines = std.mem.splitScalar(u8, res.stdout, 0);
        while (lines.next()) |line| {
            // Newlines cannot be represented as part of an inline reference.
            if (std.mem.indexOfAny(u8, line, "\r\n") != null) continue;
            if (line.len == 0) continue;
            const rel = if (std.mem.startsWith(u8, line, "./")) line[2..] else line;
            if (rel.len == 0) continue;
            const fuzzy = select_list.fuzzyMatch(query, rel) orelse continue;
            const base = std.fs.path.basename(rel);
            const base_boost: i32 = if (base.len >= query.len and std.ascii.eqlIgnoreCase(base[0..query.len], query)) 80 else 0;
            const label = try std.fmt.allocPrint(self.allocator, "@{s}", .{rel});
            errdefer self.allocator.free(label);
            var dup = false;
            for (self.items.items) |existing| {
                if (std.mem.eql(u8, existing.label, label)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                self.allocator.free(label);
                continue;
            }
            try self.items.append(self.allocator, .{
                .label = label,
                .score = fuzzy + base_boost,
                .is_dir = false,
            });
            if (self.items.items.len >= max_results) break;
        }
    }

    pub fn renderLinesAlloc(self: *const Popup, allocator: std.mem.Allocator, th: theme.Theme, cols_raw: usize) ![][]u8 {
        if (!self.isOpen()) return try allocator.alloc([]u8, 0);
        const max_cols = @max(@as(usize, 12), cols_raw -| 1);
        const total = self.items.items.len;
        const start = @min(self.scroll, total -| 1);
        const end = @min(total, start + max_visible);
        const count = end - start;
        const total_lines = count + 1;

        var out = try allocator.alloc([]u8, total_lines);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |l| allocator.free(l);
            allocator.free(out);
        }

        for (self.items.items[start..end], start..) |item, idx| {
            var raw: std.ArrayList(u8) = .empty;
            defer raw.deinit(allocator);
            const is_sel = idx == self.selected;
            if (is_sel) {
                try th.appendOpen(&raw, allocator, theme.Theme.selection_row);
                try raw.appendSlice(allocator, "▸ ");
                try raw.appendSlice(allocator, item.label);
                if (item.description.len > 0) {
                    const lw = terminal.visibleWidth(item.label);
                    const pad = if (lw < 18) 18 - lw else 2;
                    try raw.appendNTimes(allocator, ' ', pad);
                    try raw.appendSlice(allocator, item.description);
                }
                try raw.append(allocator, ' ');
                try th.appendClose(&raw, allocator);
            } else {
                try raw.appendSlice(allocator, "  ");
                try th.paint(&raw, allocator, theme.Theme.panel_value, item.label);
                if (item.description.len > 0) {
                    const lw = terminal.visibleWidth(item.label);
                    const pad = if (lw < 18) 18 - lw else 2;
                    try raw.appendNTimes(allocator, ' ', pad);
                    try th.paint(&raw, allocator, theme.Theme.muted, item.description);
                }
            }
            var clipped: std.ArrayList(u8) = .empty;
            errdefer clipped.deinit(allocator);
            _ = try terminal.appendTruncatedAnsi(&clipped, allocator, raw.items, max_cols, "...");
            out[built] = try clipped.toOwnedSlice(allocator);
            built += 1;
        }
        var info_buf: [96]u8 = undefined;
        const info = try std.fmt.bufPrint(&info_buf, "  {d}/{d} · ↑/↓ select · Tab/Enter accept · Esc close", .{ self.selected + 1, total });
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        try th.paint(&raw, allocator, theme.Theme.muted, info);
        var clipped: std.ArrayList(u8) = .empty;
        errdefer clipped.deinit(allocator);
        _ = try terminal.appendTruncatedAnsi(&clipped, allocator, raw.items, max_cols, "...");
        out[built] = try clipped.toOwnedSlice(allocator);
        built += 1;
        return out;
    }
};

fn fdSubsequencePattern(a: std.mem.Allocator, query: []const u8) ![]const u8 {
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(a);
    // Apply the subsequence before fd's result cap, then rank relative paths here.
    for (query, 0..) |byte, i| {
        if (i != 0 and byte & 0xc0 != 0x80) try pattern.appendSlice(a, ".*");
        if (std.mem.indexOfScalar(u8, "\\.^$|?*+()[]{}", byte) != null) try pattern.append(a, '\\');
        try pattern.append(a, byte);
    }
    return pattern.toOwnedSlice(a);
}

test "fd path query is a literal subsequence with intact UTF-8" {
    const a = std.testing.allocator;
    const pattern = try fdSubsequencePattern(a, "a.界[");
    defer a.free(pattern);
    try std.testing.expectEqualStrings("a.*\\..*界.*\\[", pattern);
}

test "AutocompletePopup filters /commands and @paths with fuzzy match and Up/Down/dismiss" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "alpha.txt", .data = "a" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "beta_note.md", .data = "b" });
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/inside.zig", .data = "c" });

    const cwd = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(cwd);

    var popup = Popup.init(a);
    defer popup.deinit();

    // `/` shows all commands + extras.
    try popup.refresh(std.testing.io, "/", 1, &.{"/skill:zig"}, cwd);
    for ([_]theme.Preset{ .default, .amber, .nord, .catppuccin }) |preset| {
        const th = theme.Theme.initWithPreset(.truecolor, preset);
        const rows = try popup.renderLinesAlloc(a, th, 44);
        defer {
            for (rows) |row| a.free(row);
            a.free(rows);
        }
        try std.testing.expect(rows.len >= 2);
        for (rows) |row| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(row));
            try std.testing.expect(terminal.visibleWidth(row) <= 43);
        }
    }
    try std.testing.expect(popup.isOpen());
    try std.testing.expect(popup.items.items.len >= 11);

    // `/h` narrows to /help, /hotkeys, and /history.
    try popup.refresh(std.testing.io, "/h", 2, &.{"/skill:zig"}, cwd);
    try std.testing.expectEqual(@as(usize, 3), popup.items.items.len);
    try std.testing.expectEqualStrings("/help", popup.selectedItem().?.label);
    popup.moveDown();
    try std.testing.expectEqualStrings("/history", popup.selectedItem().?.label);
    popup.dismiss();
    try std.testing.expect(!popup.isOpen());

    // Typing `e` changes token -> reopens narrowed to /help.
    try popup.refresh(std.testing.io, "/he", 3, &.{"/skill:zig"}, cwd);
    try std.testing.expect(popup.isOpen());
    try std.testing.expectEqual(@as(usize, 1), popup.items.items.len);
    try std.testing.expectEqualStrings("/help", popup.items.items[0].label);

    // `@` lists directory entries + virtual git refs; `@git:` filters git refs; `@sub/` drills into subdirectory.
    try popup.refresh(std.testing.io, "read @", 6, &.{}, cwd);
    try std.testing.expect(popup.isOpen());
    try std.testing.expectEqual(Kind.path, popup.kind);
    try std.testing.expectEqual(@as(usize, 5), popup.items.items.len);

    try popup.refresh(std.testing.io, "review @git:", 12, &.{}, cwd);
    try std.testing.expectEqual(@as(usize, 2), popup.items.items.len);
    try std.testing.expectEqualStrings("@git:diff", popup.items.items[0].label);
    try std.testing.expectEqualStrings("@git:staged", popup.items.items[1].label);

    try popup.refresh(std.testing.io, "read @sub/", 10, &.{}, cwd);
    try std.testing.expectEqual(@as(usize, 1), popup.items.items.len);
    try std.testing.expectEqualStrings("@sub/inside.zig", popup.items.items[0].label);

    const rendered = try popup.renderLinesAlloc(a, theme.Theme.init(.ansi16), 60);
    defer {
        for (rendered) |line| a.free(line);
        a.free(rendered);
    }
    try std.testing.expectEqual(@as(usize, 2), rendered.len);
    try std.testing.expect(std.mem.indexOf(u8, rendered[0], "@sub/inside.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered[1], "Tab/Enter accept") != null);
    try std.testing.expect(terminal.visibleWidth(rendered[0]) <= 60);

    const plain = try popup.renderLinesAlloc(a, theme.Theme.init(.none), 60);
    defer {
        for (plain) |line| a.free(line);
        a.free(plain);
    }
    for (plain) |line| try std.testing.expect(std.mem.indexOf(u8, line, "\x1b[") == null);
}
