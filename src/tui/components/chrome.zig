//! Animated Loader spinner and compact single-line Status Footer components.
const std = @import("std");
const terminal = @import("../terminal.zig");
const theme = @import("../theme.zig");

pub const Phase = enum {
    thinking,
    streaming,
    tool,
    retrying,
    compacting,
};

pub const Loader = struct {
    pub const frame_ms = 80;
    phase: Phase = .streaming,
    detail: [64]u8 = undefined,
    detail_len: usize = 0,
    progress_pct: ?u8 = null,
    progress_msg: [48]u8 = undefined,
    progress_msg_len: usize = 0,
    elapsed_ms: u64 = 0,
    phase_started_ms: u64 = 0,

    const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const ascii_frames = [_][]const u8{ "|", "/", "-", "\\" };

    pub fn setPhase(self: *Loader, phase: Phase, detail: []const u8, elapsed_ms: u64) bool {
        const n = @min(detail.len, self.detail.len);
        if (phase == self.phase and std.mem.eql(u8, self.detail[0..self.detail_len], detail[0..n])) return false;
        if (phase != self.phase) self.phase_started_ms = elapsed_ms;
        self.phase = phase;
        @memcpy(self.detail[0..n], detail[0..n]);
        self.detail_len = n;
        self.progress_pct = null;
        self.progress_msg_len = 0;
        return true;
    }

    pub fn setProgress(self: *Loader, pct: ?u8, message: []const u8) bool {
        const clamped: ?u8 = if (pct) |p| @min(@as(u8, 100), p) else null;
        const n = @min(message.len, self.progress_msg.len);
        if (self.progress_pct == clamped and std.mem.eql(u8, self.progress_msg[0..self.progress_msg_len], message[0..n])) {
            return false;
        }
        self.progress_pct = clamped;
        @memcpy(self.progress_msg[0..n], message[0..n]);
        self.progress_msg_len = n;
        return true;
    }

    pub fn appendProgressRule(self: Loader, out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, width: usize) !void {
        if (width == 0) return;
        const base = if (th.mode == .none) "-" else "─";
        const active = if (th.mode == .none) "=" else "━";
        if (self.progress_pct) |pct| {
            const filled: usize = @min(width, (@as(usize, pct) * width + 50) / 100);
            try appendRule(out, allocator, th, theme.Theme.tool_ok, active, filled);
            try appendRule(out, allocator, th, theme.Theme.border, base, width - filled);
            return;
        }
        const span = @min(width, @max(1, width / 8));
        const travel = width - span;
        const step = ((self.elapsed_ms -| self.phase_started_ms) / frame_ms * 3) % @max(1, 2 * travel);
        const start: usize = @intCast(@min(step, 2 * travel - step));
        const role = switch (self.phase) {
            .thinking => theme.Theme.user_badge,
            .streaming => theme.Theme.accent,
            .tool => theme.Theme.tool_ok,
            .retrying, .compacting => theme.Theme.warn,
        };
        try appendRule(out, allocator, th, theme.Theme.border, base, start);
        try appendRule(out, allocator, th, role, active, span);
        try appendRule(out, allocator, th, theme.Theme.border, base, width - start - span);
    }

    fn appendRule(out: *std.ArrayList(u8), allocator: std.mem.Allocator, th: theme.Theme, role: theme.ColorSpec, glyph: []const u8, count: usize) !void {
        if (count == 0) return;
        try th.appendOpen(out, allocator, role);
        for (0..count) |_| try out.appendSlice(allocator, glyph);
        try th.appendClose(out, allocator);
    }

    pub fn renderLineAlloc(self: *const Loader, allocator: std.mem.Allocator, th: theme.Theme, max_cols: usize) ![]u8 {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);

        const frame = self.elapsed_ms / frame_ms;
        const icon = if (th.mode == .none)
            ascii_frames[frame % ascii_frames.len]
        else
            spinner_frames[frame % spinner_frames.len];

        try th.paint(&raw, allocator, theme.Theme.accent, icon);
        try raw.append(allocator, ' ');

        try th.appendOpen(&raw, allocator, theme.Theme.muted);
        switch (self.phase) {
            .thinking => try raw.appendSlice(allocator, "Thinking..."),
            .streaming => try raw.appendSlice(allocator, "Working..."),
            .tool => {
                try raw.appendSlice(allocator, "Running ");
                if (self.detail_len > 0) _ = try terminal.appendClippedText(&raw, allocator, self.detail[0..self.detail_len], 24);
                if (self.progress_pct != null or self.progress_msg_len > 0) {
                    try raw.appendSlice(allocator, " ·");
                    if (self.progress_pct) |pct| try raw.print(allocator, " {d}%", .{pct});
                    if (self.progress_msg_len > 0) {
                        try raw.append(allocator, ' ');
                        _ = try terminal.appendClippedText(&raw, allocator, self.progress_msg[0..self.progress_msg_len], 24);
                    }
                } else {
                    try raw.appendSlice(allocator, "...");
                }
            },
            .retrying => {
                try raw.appendSlice(allocator, "Retrying");
                if (self.detail_len > 0) {
                    try raw.append(allocator, ' ');
                    _ = try terminal.appendClippedText(&raw, allocator, self.detail[0..self.detail_len], 24);
                }
                try raw.appendSlice(allocator, "...");
            },
            .compacting => try raw.appendSlice(allocator, "Compacting context..."),
        }
        const tenths = self.elapsed_ms / 100;
        if (tenths > 0) {
            try raw.print(allocator, " ({d}.{d}s)", .{ tenths / 10, tenths % 10 });
        }
        try th.appendClose(&raw, allocator);

        var clipped: std.ArrayList(u8) = .empty;
        errdefer clipped.deinit(allocator);
        _ = try terminal.appendTruncatedAnsi(&clipped, allocator, raw.items, max_cols, "...");
        return try clipped.toOwnedSlice(allocator);
    }
};

pub const FooterInfo = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    thinking_level: []const u8 = "off",
    cwd: []const u8 = "",
    git_branch: []const u8 = "",
    git_branch_buf: [96]u8 = undefined,
    git_branch_len: usize = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_hit_pct: ?u8 = null,
    estimated_cost_usd: ?f64 = null,
    context_saved_tokens: u64 = 0,
    context_tokens: u64 = 0,
    context_window: u32 = 0,
    queued_count: usize = 0,
    steering_count: usize = 0,
    bg_running_count: usize = 0,
    mcp_count: usize = 0,
    secure_mode: bool = false,
    sandbox_active: bool = false,
    sandbox_degraded: bool = false,
    sandbox_off: bool = false,
    plan_mode: bool = false,
    expanded: bool = false,
    todo_buf: [96]u8 = undefined,
    todo_len: usize = 0,
    /// At very narrow widths keep only provider/model and context occupancy.
    responsive_min_cols: usize = 46,

    pub fn todoSummary(self: *const FooterInfo) []const u8 {
        return self.todo_buf[0..self.todo_len];
    }

    pub fn setTodoSummary(self: *FooterInfo, summary: []const u8) void {
        const take = @min(summary.len, self.todo_buf.len);
        @memcpy(self.todo_buf[0..take], summary[0..take]);
        self.todo_len = take;
    }

    pub fn branch(self: *const FooterInfo) []const u8 {
        if (self.git_branch.len > 0) return self.git_branch;
        return self.git_branch_buf[0..self.git_branch_len];
    }

    pub fn setGitBranch(self: *FooterInfo, name: []const u8) void {
        const take = @min(name.len, self.git_branch_buf.len);
        @memcpy(self.git_branch_buf[0..take], name[0..take]);
        self.git_branch_len = take;
    }
};

pub fn detectGitBranch(io: std.Io, cwd: []const u8, out_buf: []u8) usize {
    if (cwd.len == 0 or out_buf.len == 0) return 0;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var head_buf: [512]u8 = undefined;
    var cur: []const u8 = cwd;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        const dot_git = std.fmt.bufPrint(&path_buf, "{s}/.git", .{cur}) catch break;
        const st = std.Io.Dir.cwd().statFile(io, dot_git, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                cur = std.fs.path.dirname(cur) orelse break;
                if (cur.len == 0) break;
                continue;
            },
            else => break,
        };
        var head_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const head_path: []const u8 = if (st.kind == .directory)
            (std.fmt.bufPrint(&head_path_buf, "{s}/HEAD", .{dot_git}) catch break)
        else if (st.kind == .file) blk: {
            const f = std.Io.Dir.cwd().openFile(io, dot_git, .{}) catch break;
            defer f.close(io);
            const n = f.readPositionalAll(io, &head_buf, 0) catch break;
            const line = std.mem.trim(u8, head_buf[0..n], " \t\r\n");
            if (!std.mem.startsWith(u8, line, "gitdir:")) break;
            const raw_gd = std.mem.trim(u8, line["gitdir:".len..], " \t");
            if (raw_gd.len == 0) break;
            if (std.fs.path.isAbsolute(raw_gd)) {
                break :blk std.fmt.bufPrint(&head_path_buf, "{s}/HEAD", .{raw_gd}) catch break;
            }
            break :blk std.fmt.bufPrint(&head_path_buf, "{s}/{s}/HEAD", .{ cur, raw_gd }) catch break;
        } else break;

        const hf = std.Io.Dir.cwd().openFile(io, head_path, .{}) catch break;
        defer hf.close(io);
        const hn = hf.readPositionalAll(io, &head_buf, 0) catch break;
        const trimmed = std.mem.trim(u8, head_buf[0..hn], " \t\r\n");
        const parsed: []const u8 = if (std.mem.startsWith(u8, trimmed, "ref: refs/heads/"))
            trimmed["ref: refs/heads/".len..]
        else if (std.mem.startsWith(u8, trimmed, "ref: "))
            trimmed["ref: ".len..]
        else if (trimmed.len >= 7)
            trimmed[0..7]
        else
            trimmed;
        if (parsed.len == 0) return 0;
        var take = @min(parsed.len, out_buf.len);
        while (take > 0 and take < parsed.len and (parsed[take] & 0xc0) == 0x80) : (take -= 1) {}
        @memcpy(out_buf[0..take], parsed[0..take]);
        return take;
    }
    return 0;
}

fn formatTokensBuf(buf: []u8, count: u64) []const u8 {
    if (count < 1000) return std.fmt.bufPrint(buf, "{d}", .{count}) catch "";
    if (count < 10000) {
        const tenths = (count % 1000) / 100;
        if (tenths == 0) return std.fmt.bufPrint(buf, "{d}k", .{count / 1000}) catch "";
        return std.fmt.bufPrint(buf, "{d}.{d}k", .{ count / 1000, tenths }) catch "";
    }
    if (count < 1_000_000) return std.fmt.bufPrint(buf, "{d}k", .{count / 1000}) catch "";
    const tenths = (count % 1_000_000) / 100_000;
    if (tenths == 0) return std.fmt.bufPrint(buf, "{d}M", .{count / 1_000_000}) catch "";
    return std.fmt.bufPrint(buf, "{d}.{d}M", .{ count / 1_000_000, tenths }) catch "";
}

pub const Footer = struct {
    pub fn renderLinesAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![2][]u8 {
        const line1 = try renderTopLineAlloc(allocator, th, info, max_cols);
        errdefer allocator.free(line1);
        return .{ line1, try renderBottomLineAlloc(allocator, th, info, max_cols) };
    }

    pub fn renderFramedLinesAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize, loader: ?Loader) ![4][]u8 {
        var top: std.ArrayList(u8) = .empty;
        defer top.deinit(allocator);
        const glyph = if (th.mode == .none) "-" else "─";
        if (loader) |activity| {
            try activity.appendProgressRule(&top, allocator, th, max_cols);
        } else {
            try Loader.appendRule(&top, allocator, th, theme.Theme.border, glyph, max_cols);
        }
        const top_rule = try top.toOwnedSlice(allocator);
        errdefer allocator.free(top_rule);
        const lines = try renderLinesAlloc(allocator, th, info, max_cols);
        errdefer {
            allocator.free(lines[0]);
            allocator.free(lines[1]);
        }
        var bottom: std.ArrayList(u8) = .empty;
        defer bottom.deinit(allocator);
        try Loader.appendRule(&bottom, allocator, th, theme.Theme.border, glyph, max_cols);
        return .{ top_rule, lines[0], lines[1], try bottom.toOwnedSlice(allocator) };
    }

    pub fn renderLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![]u8 {
        const lines = try renderLinesAlloc(allocator, th, info, max_cols);
        defer for (lines) |line| allocator.free(line);
        return try allocator.print("{s}\r\n{s}", .{ lines[0], lines[1] });
    }

    fn renderTopLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![]u8 {
        if (max_cols < info.responsive_min_cols) {
            return try renderNarrowModelLineAlloc(allocator, th, info, max_cols);
        }
        var left: std.ArrayList(u8) = .empty;
        defer left.deinit(allocator);
        if (info.cwd.len > 0) {
            try th.appendOpen(&left, allocator, theme.Theme.muted);
            _ = try terminal.appendClippedText(&left, allocator, shortenCwd(info.cwd), 36);
            const br = info.branch();
            if (br.len > 0) {
                try left.appendSlice(allocator, " (");
                _ = try terminal.appendClippedText(&left, allocator, br, 28);
                try left.append(allocator, ')');
            }
            try th.appendClose(&left, allocator);
        }

        var right: std.ArrayList(u8) = .empty;
        defer right.deinit(allocator);
        var has_badge = false;
        if (info.plan_mode) {
            try th.paint(&right, allocator, theme.Theme.warn, "PLAN");
            has_badge = true;
        }
        const todo_text = info.todoSummary();
        if (todo_text.len > 0) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.accent);
            _ = try terminal.appendClippedText(&right, allocator, todo_text, 40);
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.queued_count > 0) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.accent);
            try right.print(allocator, "{d} queued", .{info.queued_count});
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.steering_count > 0) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.warn);
            try right.print(allocator, "{d} steer", .{info.steering_count});
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.bg_running_count > 0) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.accent);
            try right.print(allocator, "{d} bg", .{info.bg_running_count});
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.secure_mode) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.paint(&right, allocator, theme.Theme.badge_secure, if (th.mode == .none) "secure" else "● secure");
            has_badge = true;
        } else if (info.sandbox_degraded) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.paint(&right, allocator, theme.Theme.warn, if (th.mode == .none) "! unconfined" else "▲ unconfined");
            has_badge = true;
        } else if (info.sandbox_active) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.paint(&right, allocator, theme.Theme.tool_ok, if (th.mode == .none) "sandbox" else "● sandbox");
            has_badge = true;
        } else if (info.sandbox_off) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.paint(&right, allocator, theme.Theme.tool_err, if (th.mode == .none) "! sandbox:off" else "▲ sandbox:off");
            has_badge = true;
        }
        if (info.mcp_count > 0) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.accent);
            try right.print(allocator, "{d} mcp", .{info.mcp_count});
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.context_saved_tokens > 0) {
            var saved_buf: [24]u8 = undefined;
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&right, allocator, theme.Theme.tool_ok);
            try right.print(allocator, "ctx -{s}", .{formatTokensBuf(&saved_buf, info.context_saved_tokens)});
            try th.appendClose(&right, allocator);
            has_badge = true;
        }
        if (info.expanded) {
            if (has_badge) try th.paint(&right, allocator, theme.Theme.muted, " · ");
            try th.paint(&right, allocator, theme.Theme.muted, "expanded");
        }

        return try joinAlignedLineAlloc(allocator, th, left.items, right.items, max_cols);
    }

    fn renderNarrowModelLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        if (info.provider.len > 0 or info.model.len > 0) {
            const owned_label = if (info.provider.len > 0 and info.model.len > 0)
                try allocator.print("{s}/{s}", .{ info.provider, info.model })
            else
                null;
            defer if (owned_label) |label| allocator.free(label);
            const label = owned_label orelse if (info.model.len > 0) info.model else info.provider;
            try th.appendOpen(&line, allocator, theme.Theme.muted);
            _ = try terminal.appendClippedText(&line, allocator, label, max_cols);
            try th.appendClose(&line, allocator);
        }
        return try clippedOwned(allocator, line.items, max_cols);
    }

    fn renderNarrowContextLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![]u8 {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        if (info.context_window > 0) {
            var used_buf: [24]u8 = undefined;
            var win_buf: [24]u8 = undefined;
            const pct = @min(@as(u64, 100), (info.context_tokens *| 100) / info.context_window);
            const role = if (pct >= 90) theme.Theme.tool_err else if (pct >= 70) theme.Theme.warn else theme.Theme.muted;
            try th.appendOpen(&line, allocator, role);
            try line.print(allocator, "{s}/{s} ({d}%)", .{
                formatTokensBuf(&used_buf, info.context_tokens),
                formatTokensBuf(&win_buf, info.context_window),
                pct,
            });
            try th.appendClose(&line, allocator);
        } else if (info.context_tokens > 0) {
            var used_buf: [24]u8 = undefined;
            try th.appendOpen(&line, allocator, theme.Theme.muted);
            try line.print(allocator, "~{s} tok", .{formatTokensBuf(&used_buf, info.context_tokens)});
            try th.appendClose(&line, allocator);
        }
        return try clippedOwned(allocator, line.items, max_cols);
    }

    fn clippedOwned(allocator: std.mem.Allocator, text: []const u8, max_cols: usize) ![]u8 {
        var clipped: std.ArrayList(u8) = .empty;
        errdefer clipped.deinit(allocator);
        _ = try terminal.appendTruncatedAnsi(&clipped, allocator, text, max_cols, "…");
        return try clipped.toOwnedSlice(allocator);
    }

    fn renderBottomLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, info: FooterInfo, max_cols: usize) ![]u8 {
        if (max_cols < info.responsive_min_cols) return try renderNarrowContextLineAlloc(allocator, th, info, max_cols);
        var left: std.ArrayList(u8) = .empty;
        defer left.deinit(allocator);
        var has_left = false;
        if (info.input_tokens > 0 or info.output_tokens > 0) {
            var in_buf: [24]u8 = undefined;
            var out_buf: [24]u8 = undefined;
            try th.appendOpen(&left, allocator, theme.Theme.muted);
            try left.print(allocator, "↑{s} ↓{s}", .{
                formatTokensBuf(&in_buf, info.input_tokens),
                formatTokensBuf(&out_buf, info.output_tokens),
            });
            if (info.cache_hit_pct) |hit| {
                if (hit > 0 and max_cols >= 76) {
                    try left.print(allocator, " ({d}% cache)", .{hit});
                }
            }
            if (info.estimated_cost_usd) |usd| {
                if (usd >= 0.0001 and max_cols >= 92) {
                    if (usd < 0.01) {
                        try left.print(allocator, " · ${d:.4}", .{usd});
                    } else {
                        try left.print(allocator, " · ${d:.3}", .{usd});
                    }
                }
            }
            try th.appendClose(&left, allocator);
            has_left = true;
        }
        if (info.context_window > 0) {
            var used_buf: [24]u8 = undefined;
            var win_buf: [24]u8 = undefined;
            const pct = @min(@as(u64, 100), (info.context_tokens *| 100) / info.context_window);
            if (has_left) try th.paint(&left, allocator, theme.Theme.muted, " · ");
            const role = if (pct >= 90) theme.Theme.tool_err else if (pct >= 70) theme.Theme.warn else theme.Theme.muted;
            try th.appendOpen(&left, allocator, role);
            if (th.mode != .none and max_cols >= 68) {
                const filled: usize = @intCast(@min(@as(u64, 5), (pct + 10) / 20));
                for (0..filled) |_| try left.appendSlice(allocator, "▓");
                for (filled..5) |_| try left.appendSlice(allocator, "░");
                try left.append(allocator, ' ');
            }
            try left.print(allocator, "{s}/{s} ({d}%)", .{
                formatTokensBuf(&used_buf, info.context_tokens),
                formatTokensBuf(&win_buf, info.context_window),
                pct,
            });
            try th.appendClose(&left, allocator);
            has_left = true;
        } else if (info.context_tokens > 0) {
            var used_buf: [24]u8 = undefined;
            if (has_left) try th.paint(&left, allocator, theme.Theme.muted, " · ");
            try th.appendOpen(&left, allocator, theme.Theme.muted);
            try left.print(allocator, "~{s} tok", .{formatTokensBuf(&used_buf, info.context_tokens)});
            try th.appendClose(&left, allocator);
            has_left = true;
        }

        var right: std.ArrayList(u8) = .empty;
        defer right.deinit(allocator);
        if (info.provider.len > 0 or info.model.len > 0) {
            try th.appendOpen(&right, allocator, theme.Theme.muted);
            if (info.provider.len > 0 and info.model.len > 0) {
                _ = try terminal.appendClippedText(&right, allocator, info.provider, 24);
                try right.append(allocator, '/');
                _ = try terminal.appendClippedText(&right, allocator, info.model, 32);
            } else {
                _ = try terminal.appendClippedText(&right, allocator, info.model, 32);
            }
            if (info.thinking_level.len > 0 and !std.mem.eql(u8, info.thinking_level, "off")) {
                try right.appendSlice(allocator, " (");
                _ = try terminal.appendClippedText(&right, allocator, info.thinking_level, 12);
                try right.append(allocator, ')');
            }
            try th.appendClose(&right, allocator);
        }

        return try joinAlignedLineAlloc(allocator, th, left.items, right.items, max_cols);
    }

    fn joinAlignedLineAlloc(allocator: std.mem.Allocator, th: theme.Theme, left: []const u8, right: []const u8, max_cols: usize) ![]u8 {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        const lw = terminal.visibleWidth(left);
        const rw = terminal.visibleWidth(right);
        if (lw > 0 and rw > 0) {
            if (lw + 2 + rw <= max_cols) {
                try raw.appendSlice(allocator, left);
                try raw.appendNTimes(allocator, ' ', max_cols - lw - rw);
                try raw.appendSlice(allocator, right);
            } else {
                try raw.appendSlice(allocator, left);
                try th.paint(&raw, allocator, theme.Theme.muted, " · ");
                try raw.appendSlice(allocator, right);
            }
        } else if (lw > 0) {
            try raw.appendSlice(allocator, left);
        } else if (rw > 0) {
            try raw.appendSlice(allocator, right);
        }

        var clipped: std.ArrayList(u8) = .empty;
        errdefer clipped.deinit(allocator);
        _ = try terminal.appendTruncatedAnsi(&clipped, allocator, raw.items, max_cols, "...");
        return try clipped.toOwnedSlice(allocator);
    }
};

fn shortenCwd(cwd: []const u8) []const u8 {
    if (cwd.len <= 24) return cwd;
    if (std.mem.lastIndexOfScalar(u8, cwd, '/')) |last| {
        if (last > 0) {
            if (std.mem.lastIndexOfScalar(u8, cwd[0..last], '/')) |prev| {
                return cwd[prev + 1 ..];
            }
        }
    }
    return cwd;
}

test "Loader and Footer clip to width and format model, thinking, git branch, usage, and context" {
    const a = std.testing.allocator;
    const th = theme.Theme.init(.ansi16);

    var loader = Loader{};
    _ = loader.setPhase(.tool, "bash", 0);
    loader.elapsed_ms = 400;
    const l_line = try loader.renderLineAlloc(a, th, 40);
    defer a.free(l_line);
    try std.testing.expect(std.mem.indexOf(u8, l_line, "Running bash...") != null);
    try std.testing.expect(std.mem.indexOf(u8, l_line, "0.4s") != null);
    try std.testing.expect(terminal.visibleWidth(l_line) <= 40);

    try std.testing.expect(loader.setProgress(50, "indexing"));
    const p_line = try loader.renderLineAlloc(a, th, 60);
    defer a.free(p_line);
    try std.testing.expect(std.mem.indexOf(u8, p_line, "50%") != null);
    try std.testing.expect(std.mem.indexOf(u8, p_line, "indexing") != null);
    var p_rule: std.ArrayList(u8) = .empty;
    defer p_rule.deinit(a);
    try loader.appendProgressRule(&p_rule, a, theme.Theme.init(.none), 10);
    try std.testing.expectEqualStrings("=====-----", p_rule.items);

    const lines = try Footer.renderLinesAlloc(a, th, .{
        .provider = "openai",
        .model = "gpt-5",
        .thinking_level = "high",
        .cwd = "/Users/dev/workspace/zpi",
        .git_branch = "feat/tui",
        .input_tokens = 1500,
        .output_tokens = 420,
        .context_tokens = 25000,
        .context_window = 100000,
        .queued_count = 2,
        .steering_count = 1,
        .bg_running_count = 1,
        .expanded = true,
    }, 80);
    defer for (lines) |line| a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "workspace/zpi (feat/tui)") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "2 queued") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "1 steer") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "1 bg") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0], "expanded") != null);
    try std.testing.expect(terminal.visibleWidth(lines[0]) <= 80);
    try std.testing.expect(std.mem.indexOf(u8, lines[1], "↑1.5k ↓420") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[1], "25k/100k (25%)") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[1], "openai/gpt-5 (high)") != null);
    try std.testing.expect(terminal.visibleWidth(lines[1]) <= 80);

    const f_narrow = try Footer.renderLinesAlloc(a, th, .{
        .provider = "openai",
        .model = "gpt-5",
        .cwd = "/Users/dev/workspace/zpi",
        .git_branch = "main",
    }, 18);
    defer for (f_narrow) |line| a.free(line);
    try std.testing.expect(terminal.visibleWidth(f_narrow[0]) <= 18);
    try std.testing.expect(terminal.visibleWidth(f_narrow[1]) <= 18);

    const f_phone = try Footer.renderLinesAlloc(a, th, .{
        .provider = "openai",
        .model = "gpt-5-mobile-preview",
        .cwd = "/Users/dev/workspace/zpi",
        .git_branch = "feat/long-branch",
        .input_tokens = 10000,
        .output_tokens = 2000,
        .context_tokens = 10000,
        .context_window = 1_000_000,
        .secure_mode = true,
        .queued_count = 2,
    }, 32);
    defer for (f_phone) |line| a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, f_phone[0], "openai/") != null);
    try std.testing.expect(std.mem.indexOf(u8, f_phone[0], "cwd") == null);
    try std.testing.expect(std.mem.indexOf(u8, f_phone[1], "10k/1M (1%)") != null);
    try std.testing.expect(std.mem.indexOf(u8, f_phone[1], "↑") == null);
    try std.testing.expect(terminal.visibleWidth(f_phone[0]) <= 32);
    try std.testing.expect(terminal.visibleWidth(f_phone[1]) <= 32);

    const f_warn = try Footer.renderLinesAlloc(a, theme.Theme.init(.truecolor), .{
        .provider = "openai",
        .model = "gpt-5",
        .context_tokens = 75000,
        .context_window = 100000,
    }, 80);
    defer for (f_warn) |line| a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, f_warn[1], "\x1b[38;2;229;192;123m▓▓▓▓░ 75k/100k (75%)\x1b[0m") != null);

    const f_crit = try Footer.renderLinesAlloc(a, theme.Theme.init(.truecolor), .{
        .provider = "openai",
        .model = "gpt-5",
        .context_tokens = 95000,
        .context_window = 100000,
    }, 80);
    defer for (f_crit) |line| a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, f_crit[1], "\x1b[38;2;224;108;117m▓▓▓▓▓ 95k/100k (95%)\x1b[0m") != null);

    // Hermetic Git branch detection works inside parent directories without depending on repo .git.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/.git");
    try tmp.dir.createDirPath(std.testing.io, "repo/nested/sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/feat/hermetic-branch\n" });

    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const nested = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "repo/nested/sub" });
    defer a.free(nested);
    var br_buf: [96]u8 = undefined;
    const blen = detectGitBranch(std.testing.io, nested, &br_buf);
    try std.testing.expectEqualStrings("feat/hermetic-branch", br_buf[0..blen]);
}
