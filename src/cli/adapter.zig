//! Interactive/headless CLI adapter bridging `Harness` events, slash commands,
//! approvals, streaming metrics, and TUI callbacks.
const std = @import("std");
const build_options = @import("build_options");
const zpi = @import("zpi");
const perf_trace = zpi.perf_trace;
const harness = @import("harness");
const args_module = @import("args.zig");
const tool_summary = @import("tool_summary.zig");
const herdr_integration = @import("herdr_integration.zig");
const output_schema_mod = @import("output_schema.zig");
const manage = @import("manage");
const error_hint = @import("error_hint");
const context_files = @import("context_files");
const tui = if (build_options.enable_tui) @import("tui") else struct {};
const agent = zpi.agent;

pub var shutdown_requested = std.atomic.Value(bool).init(false);

const latestAssistantText = tool_summary.latestAssistantText;

pub fn saveProjectContextTrust(io: std.Io, a: std.mem.Allocator, project_dir: []const u8) !void {
    const dir_path = try std.fs.path.join(a, &.{ project_dir, ".zpi", "agent" });
    const file_path = try std.fs.path.join(a, &.{ dir_path, "settings.json" });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    var obj: std.json.ObjectMap = .empty;
    const existing = std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |bytes| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch return error.InvalidSettings;
        if (parsed != .object) return error.InvalidSettings;
        obj = parsed.object;
    }
    try obj.put(a, "loadProjectContext", .{ .bool = true });
    const encoded = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
    const with_nl = try a.print("{s}\n", .{encoded});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = with_nl });
}

pub const CliAdapter = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    trace_perf: bool = false,
    mode: args_module.OutputMode,
    show_thinking: bool = false,
    output_schema: ?output_schema_mod.Loaded = null,
    fullscreen_view: if (build_options.enable_tui) ?*tui.ConversationView else ?void = null,
    interrupt: ?*zpi.model.Interrupt = null,
    stderr_is_tty: bool = false,
    stderr_color: bool = false,
    live_writer: if (build_options.enable_tui) ?tui.LiveWriter else ?void = null,
    tui_theme: if (build_options.enable_tui) tui.theme.Theme else void = if (build_options.enable_tui) .{} else {},
    in_thinking: bool = false,
    turn_user_committed: bool = false,
    herdr_seq: std.atomic.Value(u64) = .init(0),
    diff_seq: u64 = 0,
    live_thinking: std.ArrayList(u8) = .empty,
    live_thinking_truncated: bool = false,
    live_tool_lines: usize = 0,
    live_tool_truncated: bool = false,
    tool_started_ms: i64 = 0,
    expanded_details: bool = false,
    thinking_expanded: ?bool = null,
    active_turn: bool = false,
    pending_model: ?[]u8 = null,
    in_goal: bool = false,
    show_full_history: bool = true,
    history_pagination_initialized: bool = false,
    history_source_full: bool = true,
    history_render_start: usize = 0,
    history_page_size: usize = 8,
    history_render_end: usize = 0,
    history_total_count: usize = 0,
    status_mutex: std.Io.Mutex = .init,
    path_prompt_mutex: std.Io.Mutex = .init,
    cached_tokens: u64 = 0,
    stream_rate: StreamRate = .{},
    committed_in_tokens: u64 = 0,
    committed_out_tokens: u64 = 0,
    committed_cache_read_tokens: u64 = 0,
    committed_cache_write_tokens: u64 = 0,
    req_in_tokens: u64 = 0,
    req_out_tokens: u64 = 0,
    req_cache_read_tokens: u64 = 0,
    req_cache_write_tokens: u64 = 0,
    usage_requests: usize = 0,
    harness: ?*harness.Harness = null,

    const writeSafe = tool_summary.writeSafe;
    const writeSafeText = tool_summary.writeSafeText;

    pub fn approveOnceErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return .unavailable;
            const approve = writer.approve_once orelse return .unavailable;
            return approve(writer.context, request, if (self.interrupt) |token| token.cancel() else null);
        }
        return .unavailable;
    }

    pub fn askUserErased(context: ?*anyopaque, prompt: harness.plan_tools.AskQuestion, a: std.mem.Allocator, cancel: ?zpi.model.Cancel) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return null;
            const ask = writer.ask_user orelse return null;
            return ask(writer.context, .{
                .question = prompt.question,
                .options = prompt.options,
                .allow_other = prompt.allow_other,
            }, a, cancel);
        }
        return null;
    }

    pub fn requestUnsandboxedBashErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        cancel: ?zpi.model.Cancel,
    ) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime !build_options.enable_tui) return false;
        const h = self.harness orelse return false;
        const writer = self.live_writer orelse return false;
        const ask = writer.ask_user orelse return false;
        if (h.security_policy.mode == .secure or h.require_sandbox or h.unattended) return false;
        if (!h.sandbox.isConfined()) return true;

        self.path_prompt_mutex.lockUncancelable(io);
        defer self.path_prompt_mutex.unlock(io);

        const preview_max: usize = 360;
        const cmd_preview = if (command.len > preview_max) command[0..preview_max] else command;
        const suffix = if (command.len > preview_max) "..." else "";
        const question = try std.fmt.allocPrint(
            a,
            "Tool `bash` requested ONE-SHOT execution outside the OS sandbox:\n  Command: {s}{s}\n  Scope: single command only (sandbox remains active afterwards)",
            .{ cmd_preview, suffix },
        );
        defer a.free(question);

        const options = [_][]const u8{
            "Allow ONCE outside sandbox",
            "Deny (default)",
        };
        const answer_opt = try ask(writer.context, .{
            .title = "! Unsandboxed Command",
            .question = question,
            .options = &options,
            .allow_other = false,
            .is_permission = true,
        }, a, cancel);
        const answer = answer_opt orelse return false;
        defer a.free(answer);
        return std.mem.eql(u8, answer, options[0]);
    }

    pub fn requestPathAccessErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        tool_name: []const u8,
        target_path: []const u8,
        write_access: bool,
        cancel: ?zpi.model.Cancel,
    ) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime !build_options.enable_tui) return false;
        const h = self.harness orelse return false;
        const writer = self.live_writer orelse return false;
        const ask = writer.ask_user orelse return false;
        if (write_access and h.sandbox.mode == .read_only) return false;

        self.path_prompt_mutex.lockUncancelable(io);
        defer self.path_prompt_mutex.unlock(io);

        // Re-check after acquiring lock in case a concurrent tool already granted this subtree.
        if (zpi.sandbox.resolveToolPath(a, io, h.sandbox, h.cwd, target_path, write_access)) |already| {
            a.free(already);
            return true;
        } else |_| {}

        const canonical_dir = h.resolveGrantDirectory(a, target_path, write_access) catch return false;
        defer a.free(canonical_dir);
        if (std.mem.eql(u8, canonical_dir, "/")) return false;

        const can_persist = zpi.sandbox.isSafeUserGrantDir(canonical_dir, @import("platform").env.homeDir(h.environ));
        const access_kind = if (write_access) "write" else "read";
        const question = try std.fmt.allocPrint(
            a,
            "Tool `{s}` requested {s} access outside workspace & /tmp:\n  Target: {s}\n  Directory: {s}",
            .{ tool_name, access_kind, target_path, canonical_dir },
        );
        defer a.free(question);

        const write_opts_persist = [_][]const u8{
            "Allow write for this session",
            "Allow & save to settings.json (sandboxExtraWritePaths)",
            "Deny",
        };
        const write_opts_sensitive = [_][]const u8{
            "Allow write for this session only (sensitive path, not saved)",
            "Deny",
        };
        const read_opts_persist = [_][]const u8{
            "Allow read for this session",
            "Allow read & save to settings.json (sandboxExtraReadPaths)",
            "Allow read + write & save to settings.json (sandboxExtraWritePaths)",
            "Deny",
        };
        const read_opts_sensitive = [_][]const u8{
            "Allow read for this session only (sensitive path, not saved)",
            "Deny",
        };
        const options: []const []const u8 = if (write_access)
            (if (can_persist) &write_opts_persist else &write_opts_sensitive)
        else
            (if (can_persist) &read_opts_persist else &read_opts_sensitive);

        const answer_opt = try ask(writer.context, .{
            .question = question,
            .options = options,
            .allow_other = false,
            .is_permission = true,
        }, a, cancel);
        const answer = answer_opt orelse return false;
        defer a.free(answer);
        if (std.mem.eql(u8, answer, "Deny")) return false;

        const grant_write = write_access or std.mem.indexOf(u8, answer, "read + write") != null;
        const persist = can_persist and std.mem.indexOf(u8, answer, "settings.json") != null;
        const granted = try h.grantSandboxPath(a, canonical_dir, grant_write);
        defer a.free(granted);

        if (persist) {
            if (manage.saveSandboxExtraPath(a, io, h.host_cwd, h.environ, grant_write, granted)) |saved_path| {
                defer a.free(saved_path);
                if (writer.write_notice) |write_n| {
                    const note = std.fmt.allocPrint(a, "Saved {s} to settings.json", .{granted}) catch null;
                    defer if (note) |n| a.free(n);
                    if (note) |n| write_n(writer.context, n) catch {};
                }
            } else |_| {}
        }
        return true;
    }

    pub fn resetCancelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.interrupt) |int| {
            int.reset();
            if (shutdown_requested.load(.acquire)) int.trigger();
        }
    }

    pub fn triggerCancelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.interrupt) |int| int.trigger();
    }

    pub fn writeNoticeErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return;
            if (writer.write_notice) |write| try write(writer.context, text);
        }
    }

    pub fn setLiveWriterErased(context: *anyopaque, writer: if (build_options.enable_tui) ?tui.LiveWriter else ?void) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.live_writer = writer;
    }

    pub fn outSegment(self: *CliAdapter, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                return writer.write_segment(writer.context, prefix, safe, suffix);
            }
        }
        const stdout = std.Io.File.stdout();
        if (prefix.len > 0) try stdout.writeStreamingAll(self.io, prefix);
        if (safe.len > 0) try writeSafe(self.io, stdout, safe);
        if (suffix.len > 0) try stdout.writeStreamingAll(self.io, suffix);
    }

    pub fn errSegment(self: *CliAdapter, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (self.stderr_is_tty) return writer.write_segment(writer.context, prefix, safe, suffix);
            }
        }
        const stderr = std.Io.File.stderr();
        if (prefix.len > 0) try stderr.writeStreamingAll(self.io, prefix);
        if (safe.len > 0) try writeSafe(self.io, stderr, safe);
        if (suffix.len > 0) try stderr.writeStreamingAll(self.io, suffix);
    }

    pub fn toolSegment(self: *CliAdapter, text: []const u8, id: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (writer.write_tool_text) |write_tool| return write_tool(writer.context, text, id);
            }
        }
        try self.errSegment(text, "", "");
    }

    pub fn refreshCachedStats(self: *CliAdapter) void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        const stats = h.sessionStats() catch return;
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.cached_tokens = stats.context_tokens_estimate;
    }

    const StreamRate = struct {
        started_ms: ?i64 = null,
        bytes: u64 = 0,

        fn add(self: *StreamRate, now: i64, text: []const u8) void {
            if (text.len == 0) return;
            if (self.started_ms == null) self.started_ms = now;
            self.bytes +|= text.len;
        }

        fn tokensPerSecond(self: StreamRate, now: i64) ?u64 {
            const elapsed = now -| (self.started_ms orelse return null);
            if (elapsed < 250) return null;
            // Live sampling has no provider tokenizer. Estimate one token per four bytes.
            return (self.bytes *| 250) / @as(u64, @intCast(elapsed));
        }
    };

    pub fn recordStreamDelta(self: *CliAdapter, text: []const u8) void {
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.stream_rate.add(now, text);
    }

    pub fn clearStreamRate(self: *CliAdapter) void {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.stream_rate = .{};
    }

    pub fn updateRequestUsage(self: *CliAdapter, usage: zpi.model.Usage) void {
        self.status_mutex.lockUncancelable(self.io);
        self.req_in_tokens = usage.input_tokens;
        self.req_out_tokens = usage.output_tokens;
        self.req_cache_read_tokens = usage.cache_read_tokens;
        self.req_cache_write_tokens = usage.cache_write_tokens;
        self.status_mutex.unlock(self.io);

        // total_tokens is per-request input + output, not session context occupancy.
        self.refreshCachedStats();
    }

    pub fn resetLiveUsageAndRefresh(self: *CliAdapter) void {
        self.status_mutex.lockUncancelable(self.io);
        self.committed_in_tokens = 0;
        self.committed_out_tokens = 0;
        self.committed_cache_read_tokens = 0;
        self.committed_cache_write_tokens = 0;
        self.req_in_tokens = 0;
        self.req_out_tokens = 0;
        self.req_cache_read_tokens = 0;
        self.req_cache_write_tokens = 0;
        self.usage_requests = 0;
        self.status_mutex.unlock(self.io);
        self.refreshCachedStats();
    }

    pub fn cycleThinkingErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| {
            _ = try h.cycleThinking();
        }
    }

    pub fn isExpanded(self: *CliAdapter) bool {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.expanded_details;
    }

    pub fn isThinkingExpanded(self: *CliAdapter) bool {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.thinking_expanded orelse self.expanded_details;
    }

    pub fn toggleExpandErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        self.expanded_details = !self.expanded_details;
        const expanded = self.expanded_details;
        self.thinking_expanded = expanded;
        self.status_mutex.unlock(self.io);
        return expanded;
    }

    pub fn pushSteeringErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| try h.pushSteering(text);
    }

    pub fn turnActiveErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.active_turn;
    }

    pub fn setTurnActiveErased(context: *anyopaque, active: bool) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        self.active_turn = active;
        if (!active) self.stream_rate = .{};
        self.status_mutex.unlock(self.io);
    }

    pub fn steeringPreviewsErased(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const tui.PendingPreview {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return &.{};
        const snapshots = try h.steeringPreviews(arena);
        const previews = try arena.alloc(tui.PendingPreview, snapshots.len);
        for (snapshots, previews) |snapshot, *preview| {
            preview.* = .{ .key = .{ .kind = .steer, .id = snapshot.id }, .text = snapshot.text };
        }
        return previews;
    }

    pub fn takeSteeringErased(context: *anyopaque, id: u64, max_bytes: usize, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return null;
        return h.takeSteering(id, max_bytes, allocator);
    }

    pub fn drainSteeringErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror![][]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| return try h.drainSteering(allocator);
        return try allocator.alloc([]u8, 0);
    }

    pub fn errorHintErased(err: anyerror) ?[]const u8 {
        return if (error_hint.hintFor(@errorName(err))) |hint| hint.text else null;
    }

    pub fn renderBlockErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        kind: []const u8,
        lang: []const u8,
        content: []const u8,
        width: usize,
        color_mode: []const u8,
        theme_name: []const u8,
    ) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return null;
        return h.renderBlock(a, kind, lang, content, width, color_mode, theme_name);
    }

    pub fn statusInfoErased(context: *anyopaque) tui.components.chrome.FooterInfo {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return .{};
        const status = h.statusSummary();
        const cost_cfg = status.cost;
        self.status_mutex.lockUncancelable(self.io);
        const tokens = self.cached_tokens;
        const in_tok = self.committed_in_tokens +| self.req_in_tokens;
        const out_tok = self.committed_out_tokens +| self.req_out_tokens;
        const cr_tok = self.committed_cache_read_tokens +| self.req_cache_read_tokens;
        const cw_tok = self.committed_cache_write_tokens +| self.req_cache_write_tokens;
        const expanded = self.expanded_details;
        const rate = self.stream_rate;
        self.status_mutex.unlock(self.io);
        const sub = h.subagentUsageSummary();
        const comp = h.compactionUsageSummary();
        const all_in = in_tok +| sub.usage.input_tokens +| comp.usage.input_tokens;
        const all_out = out_tok +| sub.usage.output_tokens +| comp.usage.output_tokens;
        const all_cr = cr_tok +| sub.usage.cache_read_tokens +| comp.usage.cache_read_tokens;
        const all_cw = cw_tok +| sub.usage.cache_write_tokens +| comp.usage.cache_write_tokens;
        const hit_pct: ?u8 = if (harness.ModelCost.cacheHitPercent(status.api, all_in, all_cr, all_cw)) |pct|
            @intFromFloat(@min(100.0, @max(0.0, @round(pct))))
        else
            null;
        const est_usd: ?f64 = if (cost_cfg) |pricing|
            if (!pricing.isZero()) pricing.estimateUsdForApi(status.api, all_in, all_out, all_cr, all_cw) else null
        else
            null;
        var info = tui.components.chrome.FooterInfo{
            .provider = status.provider,
            .model = status.model,
            .thinking_level = @tagName(status.thinking_level),
            .cwd = status.cwd,
            .input_tokens = all_in,
            .output_tokens = all_out,
            .cache_hit_pct = hit_pct,
            .estimated_cost_usd = est_usd,
            .stream_tokens_per_second = rate.tokensPerSecond(std.Io.Timestamp.now(self.io, .awake).toMilliseconds()),
            .context_tokens = tokens,
            .context_window = status.context_window,
            .steering_count = h.steeringCount(),
            .bg_running_count = h.bgRunningCount(),
            .mcp_count = h.mcp_server_names.len,
            .secure_mode = h.security_policy.mode == .secure,
            .full_access = h.full_access,
            .sandbox_active = h.sandbox.isConfined(),
            .sandbox_degraded = h.sandbox_degraded,
            .sandbox_off = !h.sandbox.isConfined() and !h.sandbox_degraded,
            .plan_mode = h.plan_mode,
            .expanded = expanded,
        };
        var todo_buf: [96]u8 = undefined;
        const todo_summary = h.formatTodoFooter(&todo_buf);
        if (todo_summary.len > 0) info.setTodoSummary(todo_summary);
        info.git_branch_len = tui.components.chrome.detectGitBranch(self.io, status.cwd, &info.git_branch_buf);
        return info;
    }

    const formatToolArgSummary = tool_summary.formatToolArgSummary;
    const formatSubagentSummaryAlloc = tool_summary.formatSubagentSummaryAlloc;
    const extractToolArgSummary = tool_summary.extractToolArgSummary;

    pub fn pasteImageErased(context: *anyopaque) anyerror!zpi.model.Image {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return error.SessionUnavailable;
        const process = try h.authorizeWithoutPrompt(.{ .capability = .process_exec, .source = .system, .target = .{ .kind = .command } }, null);
        if (!process.result.allowed()) return error.CapabilityDenied;
        const clipboard = try h.authorizeWithoutPrompt(.{ .capability = .clipboard_read, .source = .system }, process.event_id);
        if (!clipboard.result.allowed()) return error.CapabilityDenied;
        const image = @import("clipboard_image").paste(self.io, self.allocator, h.environ, h.settings.image_paste_max_bytes) catch |err| {
            const outcome: zpi.security.Outcome = switch (@as(anyerror, err)) {
                error.ClipboardImageTimeout => .unknown,
                error.Canceled => .cancelled,
                else => .failed,
            };
            try h.auditOutcome(outcome, process);
            try h.auditOutcome(outcome, clipboard);
            return err;
        };
        errdefer self.allocator.free(image.bytes);
        try h.auditOutcome(.allowed, process);
        try h.auditOutcome(.allowed, clipboard);
        return image;
    }

    pub fn submit(self: *CliAdapter, prompt: []const u8) !void {
        return self.submitWithImages(prompt, &.{});
    }

    pub fn submitImagesErased(context: *anyopaque, prompt: []const u8, images: []const zpi.model.Image) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.submitWithImages(prompt, images);
    }

    pub fn reportHerdrState(self: *CliAdapter, state: []const u8) !void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        return herdr_integration.reportState(self.io, h, &self.herdr_seq, state);
    }

    pub fn releaseHerdrAgent(self: *CliAdapter) !void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        return herdr_integration.releaseAgent(self.io, h, &self.herdr_seq);
    }

    pub fn finishMarkdown(self: *CliAdapter) !void {
        if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
            if (writer.finish_markdown) |finish| try finish(writer.context);
        };
    }

    pub fn finishThinking(self: *CliAdapter) !void {
        if (self.in_thinking) {
            self.in_thinking = false;
            try self.errSegment("\n", "", "");
        }
        if (comptime build_options.enable_tui) {
            if (self.live_thinking.items.len == 0 and !self.live_thinking_truncated) return;
            defer self.live_thinking.clearRetainingCapacity();
            defer self.live_thinking_truncated = false;
            const text = std.mem.trim(u8, self.live_thinking.items, " \t\r\n");
            if (text.len == 0 and !self.live_thinking_truncated) return;
            try self.finishMarkdown();
            if (self.live_writer) |writer| {
                if (writer.write_thinking) |write| return write(writer.context, text, self.live_thinking_truncated);
            }
            const rendered = try tui.components.message.formatThinkingBlockAlloc(self.allocator, self.tui_theme, text, self.live_thinking_truncated, self.isThinkingExpanded());
            defer self.allocator.free(rendered);
            try self.errSegment(rendered, "", "");
        }
    }

    pub fn submitWithImages(self: *CliAdapter, prompt: []const u8, images: []const zpi.model.Image) !void {
        self.turn_user_committed = false;
        self.in_goal = false;
        defer self.in_goal = false;
        const result = try self.harness.?.submitWithImages(prompt, images);
        if (result.handled) return;
        try self.finishThinking();
        if (self.output_schema) |loaded_schema| {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();
            var current_text = result.final_text;
            var attempt: usize = 0;
            const max_repairs: usize = 2;
            const validated_json: []const u8 = while (true) {
                switch (try output_schema_mod.validateResponse(sa, loaded_schema.schema_value, current_text)) {
                    .valid => |clean| break clean,
                    .invalid => |reason| {
                        if (attempt >= max_repairs) return error.OutputSchemaValidationFailed;
                        attempt += 1;
                        const repair_prompt = try std.fmt.allocPrint(
                            sa,
                            "Your previous response did not conform to the required JSON Schema ({s}). Reply with ONLY a valid JSON value matching the schema, with no surrounding prose or markdown fences.",
                            .{reason},
                        );
                        const repair_res = try self.harness.?.submit(repair_prompt);
                        current_text = repair_res.final_text;
                    },
                }
            };
            if (self.mode == .json) {
                try self.json(.{ .type = "structured_output", .valid = true, .text = validated_json });
            } else if (self.mode == .print) {
                try std.Io.File.stdout().writeStreamingAll(self.io, validated_json);
                try self.outSegment("\n", "", "");
            } else {
                try self.outSegment("\n", "", "");
            }
            self.refreshCachedStats();
            return;
        }
        if (self.mode == .print and result.final_text.len > 0) {
            try std.Io.File.stdout().writeStreamingAll(self.io, result.final_text);
        }
        if (self.mode != .json) try self.outSegment("\n", "", "");
        self.refreshCachedStats();
    }

    pub fn submitErased(context: *anyopaque, prompt: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.submit(prompt);
    }

    pub fn runUserShellErased(context: *anyopaque, allocator: std.mem.Allocator, command: []const u8, cancel: ?zpi.model.Cancel) anyerror!zpi.agent.ToolResult {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.executeUserShell(allocator, command, cancel);
    }

    pub fn runPluginCommandErased(context: *anyopaque, allocator: std.mem.Allocator, name: []const u8, arguments: []const u8, cancel: ?zpi.model.Cancel) anyerror!zpi.agent.ToolResult {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.runPluginCommand(allocator, name, arguments, cancel, null);
    }

    pub fn pluginEpochErased(context: *anyopaque) u64 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.plugin_epoch;
    }

    pub fn showPluginCommandErased(context: *anyopaque, raw: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const command = tui.splitPluginCommand(raw);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const cancel = self.harness.?.runtime.cancel;
        const result = try self.harness.?.runPluginCommand(scratch.allocator(), command.name, command.arguments, cancel, .{ .context = self, .emit = pluginCommandProgress });
        const safe = try tui.terminal.safeUtf8Alloc(scratch.allocator(), result.text);
        try self.outSegment("", safe, if (std.mem.endsWith(u8, safe, "\n")) "" else "\n");
    }

    pub fn pluginCommandProgress(context: ?*anyopaque, update: zpi.agent.ToolResult) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        self.showPluginProgress(update.text);
    }

    pub fn showPluginProgress(self: *CliAdapter, text: []const u8) void {
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return;
            const set_progress = writer.set_progress orelse return;
            set_progress(writer.context, null, text);
        }
    }

    pub fn recordUserShellResultErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.recordUserShellResult(text);
    }

    pub fn modelSourceErased(context: *anyopaque) anyerror!?tui.ModelSource {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const outcome = try self.harness.?.switchModel("");
        var listed = switch (outcome) {
            .listed => |l| l,
            .switched => unreachable,
        };
        errdefer listed.deinit();

        const State = struct {
            allocator: std.mem.Allocator,
            listed: harness.ModelList,
            items: []tui.ModelItem,
            active: ?usize,
            fn item(ctx: *anyopaque, idx: usize) tui.ModelItem {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                return st.items[idx];
            }
            fn deinit(ctx: *anyopaque) void {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                const alloc = st.allocator;
                st.listed.deinit();
                alloc.destroy(st);
            }
        };
        const list_alloc = listed.arena.allocator();
        const items = try list_alloc.alloc(tui.ModelItem, listed.choices.len);
        var active: ?usize = null;
        for (listed.choices, items, 0..) |choice, *dst, idx| {
            const is_active = std.mem.eql(u8, choice.provider, listed.active_provider) and std.mem.eql(u8, choice.id, listed.active_model);
            if (is_active) active = idx;
            dst.* = .{
                .ref = try std.fmt.allocPrint(list_alloc, "{s}/{s}", .{ choice.provider, choice.id }),
                .api = @tagName(choice.api),
                .is_active = is_active,
            };
        }
        const st = try self.allocator.create(State);
        st.* = .{
            .allocator = self.allocator,
            .listed = listed,
            .items = items,
            .active = active,
        };
        return .{
            .context = st,
            .len = items.len,
            .active = active,
            .item = State.item,
            .deinit = State.deinit,
        };
    }

    pub fn switchModelErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (arg.len > 0 and turnActiveErased(context)) {
            const pending = try self.allocator.dupe(u8, arg);
            self.status_mutex.lockUncancelable(self.io);
            const previous = self.pending_model;
            self.pending_model = pending;
            self.status_mutex.unlock(self.io);
            if (previous) |model| self.allocator.free(model);
            try writeNoticeErased(context, "Model switch scheduled for the next request");
            return;
        }
        try self.switchModelNow(arg);
    }

    pub fn applyPendingModelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        const pending = self.pending_model;
        self.pending_model = null;
        self.status_mutex.unlock(self.io);
        if (pending) |model| {
            defer self.allocator.free(model);
            self.switchModelNow(model) catch |err| {
                self.outSegment("zpi: model switch failed: ", @errorName(err), "\n") catch {};
            };
        }
    }

    pub fn switchModelNow(self: *CliAdapter, arg: []const u8) !void {
        var outcome = try self.harness.?.switchModel(arg);
        switch (outcome) {
            .listed => |*listed| {
                defer listed.deinit();
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.allocator);
                try out.print(self.allocator, "Active: {s}/{s} ({s}, thinking: {s})\n", .{
                    listed.active_provider,
                    listed.active_model,
                    @tagName(listed.active_api),
                    @tagName(listed.thinking_level),
                });
                for (listed.choices) |choice| {
                    const active = std.mem.eql(u8, choice.provider, listed.active_provider) and std.mem.eql(u8, choice.id, listed.active_model);
                    try out.print(self.allocator, "{s} {s}/{s} ({s})\n", .{ if (active) "*" else " ", choice.provider, choice.id, @tagName(choice.api) });
                }
                try self.commandReportOrLive(out.items);
            },
            .switched => |status| {
                self.refreshCachedStats();
                const notice = try self.allocator.print("[model: {s}/{s} ({s}), thinking: {s}]\n", .{
                    status.provider,
                    status.model,
                    @tagName(status.api),
                    @tagName(status.thinking_level),
                });
                defer self.allocator.free(notice);
                try self.commandReportOrLive(notice);
            },
        }
    }

    pub fn setThinkingErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const level = try self.harness.?.setThinking(arg);
        self.refreshCachedStats();
        const msg = if (arg.len == 0)
            try self.allocator.print("Thinking: {s} (off, minimal, low, medium, high, xhigh, max)\n", .{@tagName(level)})
        else
            try self.allocator.print("[thinking: {s}]\n", .{@tagName(level)});
        defer self.allocator.free(msg);
        try self.commandReportText(msg);
    }

    pub fn compactErased(context: *anyopaque, focus: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        _ = try self.harness.?.compact(focus);
        self.resetLiveUsageAndRefresh();
    }

    pub fn treeSourceErased(context: *anyopaque) tui.TreeSource {
        const self: *const CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        return .{
            .context = self,
            .len = h.treeCount(),
            .active = h.treeActiveIndex(),
            .item = treeItemErased,
        };
    }

    pub fn treeItemErased(context: *const anyopaque, index: usize) tui.TreeItem {
        const self: *const CliAdapter = @ptrCast(@alignCast(context));
        const view = self.harness.?.treeEntryAt(index);
        return .{
            .id = view.id,
            .role = view.role,
            .preview = view.preview,
            .depth = view.depth,
            .is_user_message = view.is_user_message,
            .parent_id = view.parent_id,
            .full_text = view.full_text,
        };
    }

    pub fn treeErased(context: *anyopaque, args: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        var res = try self.harness.?.runTreeCommand(args);
        switch (res) {
            .list => |*page| {
                defer page.deinit();
                var output: std.ArrayList(u8) = .empty;
                defer output.deinit(self.allocator);
                try output.print(self.allocator, "Session tree (active: {s})\n", .{page.active});
                for (page.entries) |entry| {
                    try output.print(self.allocator, "{s} {s} <- {s}  {s}  {s}{s}\n", .{
                        if (entry.is_active) "*" else " ",
                        entry.id,
                        entry.parent_id orelse "root",
                        entry.label,
                        entry.preview,
                        if (entry.preview.len == 72) "..." else "",
                    });
                }
                if (page.earlier_id) |id| try output.print(self.allocator, "Earlier entries: /tree --older {s}\n", .{id});
                try output.appendSlice(self.allocator, "Use /tree ENTRY-ID or /tree --summary ENTRY-ID.\n");
                try self.commandReportText(output.items);
            },
            .already_active => try self.commandReportText("[already at this entry]\n"),
            .branched => |b| {
                self.resetLiveUsageAndRefresh();
                self.resetHistoryPagination();
                if (self.fullscreen_view != null) _ = try self.renderSessionHistory();
                const line = try self.allocator.print("[branched to {s}{s}]\n", .{ b.target, if (b.summarized) " with summary" else "" });
                defer self.allocator.free(line);
                try self.commandReportText(line);
            },
        }
    }

    pub fn setThemeErased(context: *anyopaque, preset: tui.theme.Preset, save: bool) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime build_options.enable_tui) {
            self.tui_theme.preset = preset;
        }
        if (save) {
            const h = self.harness orelse return null;
            return try manage.saveTheme(self.allocator, self.io, h.host_cwd, h.environ, preset.name());
        }
        return null;
    }

    pub fn renameSessionErased(context: *anyopaque, title: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const saved = try h.renameSession(title);
        const msg = try self.allocator.print("[session renamed: {s}]\n", .{saved});
        defer self.allocator.free(msg);
        try self.commandReportText(msg);
    }

    pub fn pluginsInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.formatPluginsStatusAlloc(self.allocator);
        defer self.allocator.free(text);
        try self.commandReportText(text);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    pub fn mcpInfoErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const probe = std.mem.eql(u8, arg, "ping") or std.mem.eql(u8, arg, "probe") or std.mem.eql(u8, arg, "reconnect");
        const text = try h.formatMcpStatusAlloc(self.allocator, probe);
        defer self.allocator.free(text);
        try self.commandReportText(text);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    pub fn settingsInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.formatSettingsStatusAlloc(self.allocator);
        defer self.allocator.free(text);
        try self.commandReportText(text);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    pub fn sandboxCmdErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "status") or std.mem.eql(u8, trimmed, "list")) {
            const text = try h.formatSandboxStatusAlloc(self.allocator);
            defer self.allocator.free(text);
            try self.commandReportText(text);
            return;
        }
        if (std.mem.startsWith(u8, trimmed, "allow ")) {
            const rest = std.mem.trim(u8, trimmed["allow ".len..], " \t");
            const sp = std.mem.indexOfAny(u8, rest, " \t") orelse {
                try self.commandReportText("Usage: /sandbox allow <read|write> <path> [--save]\n");
                return;
            };
            const mode_tok = rest[0..sp];
            const write_access = if (std.mem.eql(u8, mode_tok, "write") or std.mem.eql(u8, mode_tok, "rw"))
                true
            else if (std.mem.eql(u8, mode_tok, "read") or std.mem.eql(u8, mode_tok, "ro"))
                false
            else {
                try self.commandReportText("Usage: /sandbox allow <read|write> <path> [--save]\n");
                return;
            };
            var path_part = std.mem.trim(u8, rest[sp + 1 ..], " \t");
            var save = false;
            if (std.mem.endsWith(u8, path_part, " --save")) {
                save = true;
                path_part = std.mem.trimEnd(u8, path_part[0 .. path_part.len - " --save".len], " \t");
            } else if (std.mem.startsWith(u8, path_part, "--save ")) {
                save = true;
                path_part = std.mem.trimStart(u8, path_part["--save ".len..], " \t");
            }
            if (path_part.len == 0) {
                try self.commandReportText("Usage: /sandbox allow <read|write> <path> [--save]\n");
                return;
            }
            const canonical_dir = h.resolveGrantDirectory(self.allocator, path_part, write_access) catch |err| {
                const msg = try self.allocator.print("zpi: cannot resolve path `{s}`: {s}\n", .{ path_part, @errorName(err) });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
                return;
            };
            defer self.allocator.free(canonical_dir);
            if (std.mem.eql(u8, canonical_dir, "/")) {
                try self.commandReportText("zpi: refusing to grant `/` (too broad).\n");
                return;
            }
            if (save and !zpi.sandbox.isSafeUserGrantDir(canonical_dir, @import("platform").env.homeDir(h.environ))) {
                const msg = try self.allocator.print("zpi: refusing to persist sensitive or broad root `{s}` to settings.json (use without --save for session-only access).\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
                return;
            }
            const granted = try h.grantSandboxPath(self.allocator, canonical_dir, write_access);
            defer self.allocator.free(granted);
            if (save) {
                const saved_path = try manage.saveSandboxExtraPath(self.allocator, self.io, h.host_cwd, h.environ, write_access, granted);
                defer self.allocator.free(saved_path);
                const msg = try self.allocator.print("Granted {s} access to `{s}` and saved to {s}.\n", .{
                    if (write_access) "read+write" else "read",
                    granted,
                    saved_path,
                });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            } else {
                const msg = try self.allocator.print("Granted {s} access to `{s}` for this session.\n", .{
                    if (write_access) "read+write" else "read",
                    granted,
                });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            }
            return;
        }
        if (std.mem.startsWith(u8, trimmed, "remove ")) {
            var path_part = std.mem.trim(u8, trimmed["remove ".len..], " \t");
            var save = false;
            if (std.mem.endsWith(u8, path_part, " --save")) {
                save = true;
                path_part = std.mem.trimEnd(u8, path_part[0 .. path_part.len - " --save".len], " \t");
            } else if (std.mem.startsWith(u8, path_part, "--save ")) {
                save = true;
                path_part = std.mem.trimStart(u8, path_part["--save ".len..], " \t");
            }
            if (path_part.len == 0) {
                try self.commandReportText("Usage: /sandbox remove <path> [--save]\n");
                return;
            }
            const canonical_dir = h.resolveGrantDirectory(self.allocator, path_part, true) catch try self.allocator.dupe(u8, path_part);
            defer self.allocator.free(canonical_dir);
            const removed_live = try h.revokeSandboxPath(canonical_dir);
            if (save) {
                const res = try manage.removeSandboxExtraPath(self.allocator, self.io, h.host_cwd, h.environ, canonical_dir);
                defer self.allocator.free(res.settings_path);
                const msg = if (removed_live or res.removed)
                    try self.allocator.print("Removed `{s}` from sandbox paths (updated {s}).\n", .{ canonical_dir, res.settings_path })
                else
                    try self.allocator.print("Path `{s}` was not in extra sandbox paths.\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            } else {
                const msg = if (removed_live)
                    try self.allocator.print("Removed `{s}` from this session's extra sandbox paths.\n", .{canonical_dir})
                else
                    try self.allocator.print("Path `{s}` was not in this session's extra sandbox paths.\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            }
            return;
        }
        if (std.mem.eql(u8, trimmed, "off") or std.mem.startsWith(u8, trimmed, "off ") or
            std.mem.eql(u8, trimmed, "on") or std.mem.startsWith(u8, trimmed, "on ") or
            std.mem.startsWith(u8, trimmed, "mode "))
        {
            var save = false;
            var mode_str: []const u8 = "";
            if (std.mem.eql(u8, trimmed, "off") or std.mem.startsWith(u8, trimmed, "off ")) {
                mode_str = "off";
                const rest = std.mem.trim(u8, trimmed["off".len..], " \t");
                if (std.mem.eql(u8, rest, "--save")) {
                    save = true;
                } else if (rest.len > 0) {
                    try self.commandReportText("Usage: /sandbox off [--save]\n");
                    return;
                }
            } else if (std.mem.eql(u8, trimmed, "on") or std.mem.startsWith(u8, trimmed, "on ")) {
                mode_str = "workspace-write";
                const rest = std.mem.trim(u8, trimmed["on".len..], " \t");
                if (std.mem.eql(u8, rest, "--save")) {
                    save = true;
                } else if (rest.len > 0) {
                    try self.commandReportText("Usage: /sandbox on [--save]\n");
                    return;
                }
            } else {
                var rest = std.mem.trim(u8, trimmed["mode ".len..], " \t");
                if (std.mem.endsWith(u8, rest, " --save")) {
                    save = true;
                    rest = std.mem.trimEnd(u8, rest[0 .. rest.len - " --save".len], " \t");
                } else if (std.mem.startsWith(u8, rest, "--save ")) {
                    save = true;
                    rest = std.mem.trimStart(u8, rest["--save ".len..], " \t");
                }
                mode_str = rest;
            }
            const target_mode = zpi.sandbox.Mode.parse(mode_str) orelse {
                try self.commandReportText("Usage: /sandbox mode <off|workspace-write|read-only> [--save]\n");
                return;
            };
            h.setSandboxMode(target_mode) catch |err| switch (err) {
                error.SandboxRequired => {
                    try self.commandReportText("zpi: cannot disable sandbox while --require-sandbox, --security secure, or --unattended is active.\n");
                    return;
                },
                error.SandboxUnavailable => {
                    try self.commandReportText("zpi: no OS sandbox backend (Seatbelt/Landlock/bwrap) is available on this host.\n");
                    return;
                },
                else => return err,
            };
            if (save) {
                const saved_path = try manage.saveSandboxMode(self.allocator, self.io, h.host_cwd, h.environ, target_mode);
                defer self.allocator.free(saved_path);
                const msg = try self.allocator.print("Sandbox mode set to `{s}` ({s}) and saved to {s}.\n", .{
                    target_mode.name(),
                    h.sandbox_summary,
                    saved_path,
                });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            } else {
                const msg = try self.allocator.print("Sandbox mode set to `{s}` ({s}) for this session.\n", .{
                    target_mode.name(),
                    h.sandbox_summary,
                });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
            }
            return;
        }
        try self.commandReportText("Usage: /sandbox [status|off|on|mode <off|workspace-write|read-only>] [--save]\n       /sandbox allow <read|write> <path> [--save]\n       /sandbox remove <path> [--save]\n");
    }

    pub fn detachBashErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return false;
        return h.requestBashDetach();
    }

    pub fn jobsErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.runJobsCommand(self.allocator, arg);
        defer self.allocator.free(text);
        try self.commandReportText(text);
        try self.historyText("\n", false);
    }

    pub fn goalInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.goalStatusText(self.allocator);
        defer self.allocator.free(text);
        try self.commandReportText(text);
    }

    pub fn rewindErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.rewind(self.allocator, arg);
        defer self.allocator.free(text);
        if (std.mem.indexOf(u8, text, "branched conversation") != null) {
            self.resetLiveUsageAndRefresh();
            self.resetHistoryPagination();
            if (self.fullscreen_view != null) _ = try self.renderSessionHistory();
        }
        try self.commandReportText(text);
    }

    pub fn planErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, arg, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "status")) {
            try self.commandReportText(if (h.plan_mode) "[plan: active (read-only mode) — run `/plan off` to resume editing]\n" else "[plan: inactive — run `/plan` or `/plan on` to enter read-only planning mode]\n");
            return;
        }
        const next_state = if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "toggle"))
            !h.plan_mode
        else if (std.mem.eql(u8, trimmed, "on") or std.mem.eql(u8, trimmed, "enable"))
            true
        else if (std.mem.eql(u8, trimmed, "off") or std.mem.eql(u8, trimmed, "disable"))
            false
        else {
            try self.commandReportText("Usage: /plan [on|off|toggle|status]\n");
            return;
        };
        h.setPlanMode(next_state);
        try self.commandReportText(if (next_state)
            "[plan: enabled (read-only tools only: read/grep/find/ls/web/todo/ask_user). Run `/plan off` when ready to execute.]\n"
        else
            "[plan: disabled — full tool set restored.]\n");
    }

    pub fn taskItemsErased(context: *anyopaque, a: std.mem.Allocator) anyerror![]const tui.TaskItem {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return &.{};
        const snapshots = try h.todoSnapshots(a);
        const items = try a.alloc(tui.TaskItem, snapshots.len);
        for (snapshots, items) |snapshot, *item| {
            item.* = .{
                .text = snapshot.content,
                .status = std.meta.stringToEnum(@FieldType(tui.TaskItem, "status"), snapshot.status) orelse .pending,
            };
        }
        return items;
    }

    pub fn todoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const list = try h.formatTodoList(self.allocator);
        defer self.allocator.free(list);
        try self.commandReportOrLive(list);
        if (!std.mem.endsWith(u8, list, "\n")) try self.historyTextOrLive("\n");
    }

    pub fn diffErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const diff_text = try h.gitDiff(self.allocator, arg);
        defer self.allocator.free(diff_text);
        if (comptime build_options.enable_tui) {
            const is_unified = std.mem.indexOf(u8, diff_text, "@@") != null or std.mem.startsWith(u8, diff_text, "diff --git");
            if (is_unified) {
                const cols = tui.terminal.terminalColumns(.stdout());
                if (self.fullscreen_view) |view| {
                    self.diff_seq += 1;
                    var id_buf: [32]u8 = undefined;
                    const diff_id = std.fmt.bufPrint(&id_buf, "cmd_git_diff_{d}", .{self.diff_seq}) catch "cmd_git_diff";
                    const header = try tui.components.tool_card.formatHeaderStatusAlloc(
                        self.allocator,
                        self.tui_theme,
                        "Diff",
                        if (arg.len > 0) arg else "git diff",
                        cols,
                        .ok,
                    );
                    defer self.allocator.free(header);
                    try view.appendToolText(std.mem.trim(u8, header, "\r\n"), diff_id);
                    try view.appendToolDiff(diff_text, diff_id);
                    try view.appendText("\n");
                    return;
                }
                const formatted = try tui.components.diff_view.formatPreview(
                    self.allocator,
                    self.tui_theme,
                    diff_text,
                    cols,
                    tui.components.diff_view.max_rows,
                    true,
                );
                defer self.allocator.free(formatted);
                if (formatted.len > 0) {
                    try self.historyText(formatted, true);
                    return;
                }
            }
        }
        try self.historyText(diff_text, false);
        if (!std.mem.endsWith(u8, diff_text, "\n")) try self.historyText("\n", false);
    }

    pub fn exportErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const written = try h.exportMarkdown(self.allocator, arg);
        defer self.allocator.free(written);
        const msg = try self.allocator.print("[export: saved full active branch to {s}]\n", .{written});
        defer self.allocator.free(msg);
        try self.commandReportText(msg);
    }

    pub fn historyErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, arg, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "full")) {
            self.show_full_history = true;
            _ = try self.renderSessionHistory();
            try self.commandReportText("[history: showing full active branch including pre-compaction turns]\n");
            return;
        }
        if (std.mem.eql(u8, trimmed, "compact")) {
            self.show_full_history = false;
            _ = try self.renderSessionHistory();
            try self.commandReportText("[history: showing compacted active context only]\n");
            return;
        }
        const summary = try h.formatHistorySummary(self.allocator, trimmed);
        defer self.allocator.free(summary);
        try self.commandReportText(summary);
    }

    pub fn resetBgWakeErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| h.resetBgWake();
    }

    pub fn popBgNotificationsErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]tui.BgNotification {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return try allocator.alloc(tui.BgNotification, 0);
        const raw = try h.popBgNotifications(allocator);
        defer {
            for (raw) |*n| @constCast(n).deinit(allocator);
            allocator.free(raw);
        }
        const out = try allocator.alloc(tui.BgNotification, raw.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |item| {
                allocator.free(item.task_name);
                allocator.free(item.text);
            }
            allocator.free(out);
        }
        for (raw) |n| {
            out[built] = .{
                .task_name = try allocator.dupe(u8, n.task_name),
                .status = @tagName(n.status),
                .text = try allocator.dupe(u8, n.text),
                .trigger = n.trigger,
            };
            built += 1;
        }
        return out;
    }

    pub fn sessionInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const stats = try h.sessionStats();
        const title_line = if (h.sessionTitle()) |t|
            try std.fmt.allocPrint(self.allocator, "Title: {s}\n", .{t})
        else
            try self.allocator.dupe(u8, "");
        defer self.allocator.free(title_line);
        const info = try std.fmt.allocPrint(
            self.allocator,
            "Session Info\n\n{s}File: {s}\nModel: {s}/{s} ({s}, thinking: {s})\nMessages: {d} total ({d} user, {d} assistant)\nTools: {d} calls, {d} results\nActive entry: {s}\n",
            .{ title_line, stats.file_path orelse "In-memory", stats.provider, stats.model, @tagName(stats.api), @tagName(stats.thinking_level), stats.total_messages, stats.user_messages, stats.assistant_messages, stats.tool_calls, stats.tool_results, stats.active_leaf orelse "root" },
        );
        defer self.allocator.free(info);
        try self.commandReportText(info);
    }

    pub fn costInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const summary = h.statusSummary();
        const cost_cfg = h.modelCost();
        self.status_mutex.lockUncancelable(self.io);
        const main_in = self.committed_in_tokens +| self.req_in_tokens;
        const main_out = self.committed_out_tokens +| self.req_out_tokens;
        const main_cr = self.committed_cache_read_tokens +| self.req_cache_read_tokens;
        const main_cw = self.committed_cache_write_tokens +| self.req_cache_write_tokens;
        const main_reqs = self.usage_requests;
        self.status_mutex.unlock(self.io);
        const sub = h.subagentUsageSummary();
        const comp = h.compactionUsageSummary();
        const in_tok = main_in +| sub.usage.input_tokens +| comp.usage.input_tokens;
        const out_tok = main_out +| sub.usage.output_tokens +| comp.usage.output_tokens;
        const cache_r = main_cr +| sub.usage.cache_read_tokens +| comp.usage.cache_read_tokens;
        const cache_w = main_cw +| sub.usage.cache_write_tokens +| comp.usage.cache_write_tokens;
        const reqs = main_reqs +| sub.requests +| comp.requests;
        const total_tok: u64 = switch (summary.api) {
            .anthropic_messages => in_tok +| out_tok +| cache_r +| cache_w,
            .openai_completions, .openai_responses, .gemini_generate_content => in_tok +| out_tok,
        };
        const hit_pct = harness.ModelCost.cacheHitPercent(summary.api, in_tok, cache_r, cache_w);
        const cm_stats = h.contextModeStats();

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.print(self.allocator, "Usage, Cache & Cost\n\nModel: {s}/{s} ({s})\nRequests: {d}\nInput tokens: {d}\nOutput tokens: {d}\n", .{ summary.provider, summary.model, summary.api.label(), reqs, in_tok, out_tok });
        if (cache_r > 0 or cache_w > 0) {
            if (hit_pct) |pct| {
                try buf.print(self.allocator, "Prompt cache: {d:.1}% hit rate (read {d}, write {d})\n", .{ pct, cache_r, cache_w });
            } else {
                try buf.print(self.allocator, "Cache read: {d}\nCache write: {d}\n", .{ cache_r, cache_w });
            }
        }
        if (sub.requests > 0) {
            try buf.print(self.allocator, "Subagents: {d} request(s) ({d} in / {d} out tokens)\n", .{ sub.requests, sub.usage.input_tokens, sub.usage.output_tokens });
        }
        if (comp.requests > 0) {
            try buf.print(self.allocator, "Compaction: {d} request(s) ({d} in / {d} out tokens)\n", .{ comp.requests, comp.usage.input_tokens, comp.usage.output_tokens });
        }
        try buf.print(self.allocator, "Total tokens: {d}\n", .{total_tok});
        if (cost_cfg) |pricing| {
            const usd = pricing.estimateUsdForApi(summary.api, in_tok, out_tok, cache_r, cache_w);
            try buf.print(self.allocator, "Estimated cost: ${d:.6} (rates/1M: in=${d:.3}, out=${d:.3}", .{ usd, pricing.input, pricing.output });
            if (pricing.cache_read > 0) try buf.print(self.allocator, ", cache_r=${d:.3}", .{pricing.cache_read});
            if (pricing.cache_write > 0) try buf.print(self.allocator, ", cache_w=${d:.3}", .{pricing.cache_write});
            try buf.appendSlice(self.allocator, ")\n");
            if (cache_r > 0) {
                const sav = pricing.estimateCacheSavingsUsd(cache_r, cache_w);
                if (sav.gross_usd > 0) {
                    try buf.print(self.allocator, "Cache savings: ~${d:.6} net (gross read savings ${d:.6})\n", .{ sav.net_usd, sav.gross_usd });
                }
            }
        } else {
            try buf.appendSlice(self.allocator, "Estimated cost: pricing not configured in models.json\n");
        }
        try buf.print(
            self.allocator,
            "\nContext Mode ({s}, threshold {d} KiB): {d} indexed ({d} active), saved ~{d} tok ({d}B -> {d}B)",
            .{ cm_stats.mode.name(), cm_stats.threshold_bytes / 1024, cm_stats.indexed_count, cm_stats.active_entries, cm_stats.tokens_saved_estimate, cm_stats.raw_bytes_total, cm_stats.digest_bytes_total },
        );
        if (cost_cfg) |pricing| {
            const cm_usd = pricing.estimateInputSavingsUsd(cm_stats.tokens_saved_estimate);
            if (cm_usd > 0) try buf.print(self.allocator, " (~${d:.5} input saved)", .{cm_usd});
        }
        if (cm_stats.search_calls > 0 or cm_stats.read_calls > 0) {
            try buf.print(self.allocator, " · {d} searches, {d} reads", .{ cm_stats.search_calls, cm_stats.read_calls });
        }
        try buf.append(self.allocator, '\n');

        const tool_buckets = h.toolContextBreakdownAlloc(self.allocator) catch &.{};
        defer if (tool_buckets.len > 0) self.allocator.free(tool_buckets);
        if (tool_buckets.len > 0) {
            try buf.appendSlice(self.allocator, "\nTop tool outputs in active context:\n");
            const show_n = @min(tool_buckets.len, 6);
            for (tool_buckets[0..show_n]) |tb| {
                try buf.print(self.allocator, "  {s}: ~{d} tok ({d} call(s))\n", .{ tb.name, tb.tokens, tb.calls });
            }
        }
        try self.commandReportText(buf.items);
    }

    pub fn contextInfoErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        if (std.mem.eql(u8, arg, "trust") or std.mem.eql(u8, arg, "trust --save")) {
            const save = std.mem.eql(u8, arg, "trust --save");
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const doc = try context_files.load(self.io, h.arena.allocator(), scratch.allocator(), h.cwd, .{ .flag = true });
            if (doc.files.len == 0) {
                try self.commandReportText("No project context files (AGENTS.md/CLAUDE.md) found in workspace.\n");
                return;
            }
            const formatted = try context_files.formatPrompt(h.arena.allocator(), doc);
            h.setProjectContext(formatted);
            try h.applyProjectContext();
            if (save) {
                try saveProjectContextTrust(self.io, scratch.allocator(), h.cwd);
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.print(self.allocator, "[context: loaded {d} project context file(s):", .{doc.files.len});
            for (doc.files) |f| try out.print(self.allocator, " {s}", .{f.name});
            if (save) try out.appendSlice(self.allocator, " (saved to .zpi/agent/settings.json)");
            try out.appendSlice(self.allocator, "]\n");
            try self.commandReportText(out.items);
            return;
        }
        if (std.mem.startsWith(u8, arg, "mode")) {
            const val = std.mem.trim(u8, arg["mode".len..], " \t");
            if (val.len == 0) {
                const st = h.contextModeStats();
                const msg = try self.allocator.print("Context Mode: {s} (threshold {d} KiB, {d} indexed, ~{d} tok saved)\nUsage: /context mode <auto|on|off>\n", .{ st.mode.name(), st.threshold_bytes / 1024, st.indexed_count, st.tokens_saved_estimate });
                defer self.allocator.free(msg);
                try self.commandReportText(msg);
                return;
            }
            const parsed_mode = zpi.context_store.Mode.parse(val) orelse {
                try self.commandReportText("Invalid Context Mode. Use: /context mode <auto|on|off>\n");
                return;
            };
            h.setContextMode(parsed_mode);
            const st = h.contextModeStats();
            const msg = try self.allocator.print("[context: mode set to {s} (threshold {d} KiB)]\n", .{ st.mode.name(), st.threshold_bytes / 1024 });
            defer self.allocator.free(msg);
            try self.commandReportText(msg);
            return;
        }
        if (std.mem.eql(u8, arg, "list")) {
            const entries = try h.listContextEntriesAlloc(self.allocator);
            defer harness.Harness.freeContextEntries(self.allocator, entries);
            if (entries.len == 0) {
                try self.commandReportText("Context Mode index is empty.\n");
                return;
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            const st = h.contextModeStats();
            try out.print(self.allocator, "Context Mode Indexed Outputs ({d} active, ~{d} tok saved):\n", .{ entries.len, st.tokens_saved_estimate });
            for (entries) |entry| {
                try out.print(self.allocator, "  {s}  [{s}{s}]  {d} lines · {d}B -> {d}B", .{ entry.id, entry.tool_name, if (entry.is_error) " ERR" else "", entry.line_count, entry.raw_bytes, entry.digest_bytes });
                if (entry.hint.len > 0) try out.print(self.allocator, " · {s}", .{entry.hint});
                try out.append(self.allocator, '\n');
            }
            try self.commandReportText(out.items);
            return;
        }
        if (std.mem.eql(u8, arg, "clear")) {
            h.clearContextStore();
            try self.commandReportText("[context: cleared Context Mode index]\n");
            return;
        }
        if (arg.len > 0) {
            try self.commandReportText("Usage: /context | /context mode <auto|on|off> | /context list | /context clear | /context trust [--save]\n");
            return;
        }
        const ctx = try h.contextSummary();
        const b = ctx.breakdown;
        const used_tokens = if (ctx.effective_tokens > 0) ctx.effective_tokens else b.total_tokens;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.print(self.allocator, "Context Breakdown\n\nModel: {s}/{s}\n", .{ ctx.provider, ctx.model });
        if (ctx.context_window > 0) {
            const pct = @min(@as(u64, 100), (used_tokens *| 100) / @as(u64, ctx.context_window));
            if (ctx.anchored) {
                try buf.print(self.allocator, "Context usage: {d} / {d} tokens ({d}%) [provider-anchored at {d} msgs + estimated delta]\n", .{ used_tokens, ctx.context_window, pct, ctx.anchored_messages });
            } else {
                try buf.print(self.allocator, "Estimated usage: ~{d} / {d} tokens ({d}%) [UTF-16 char estimate; calibrates after first turn]\n", .{ used_tokens, ctx.context_window, pct });
            }
        } else if (ctx.anchored) {
            try buf.print(self.allocator, "Context usage: {d} tokens [provider-anchored at {d} msgs; context window not configured]\n", .{ used_tokens, ctx.anchored_messages });
        } else {
            try buf.print(self.allocator, "Estimated usage: ~{d} tokens [UTF-16 char estimate; context window not configured]\n", .{used_tokens});
        }
        try buf.print(self.allocator, "\n  System prompt:    ~{d} tok", .{b.system_tokens});
        if (ctx.project_context_tokens > 0 or ctx.skills_tokens > 0) {
            try buf.print(self.allocator, " (project context ~{d}, skills ~{d})", .{ ctx.project_context_tokens, ctx.skills_tokens });
        }
        try buf.print(
            self.allocator,
            "\n  User messages:    ~{d} tok ({d})\n  Assistant msgs:   ~{d} tok ({d})\n  Tool results:     ~{d} tok ({d})\n  Tool definitions: ~{d} tok ({d} enabled)\n",
            .{ b.user_tokens, b.user_messages, b.assistant_tokens, b.assistant_messages, b.tool_result_tokens, b.tool_result_messages, b.tool_definition_tokens, b.tool_count },
        );
        const cm_stats = h.contextModeStats();
        const om_stats = h.observationMaskingStats();
        try buf.print(
            self.allocator,
            "\n  Context Mode:     {s} (threshold {d} KiB; {d} indexed, ~{d} tok saved)\n",
            .{ cm_stats.mode.name(), cm_stats.threshold_bytes / 1024, cm_stats.indexed_count, cm_stats.tokens_saved_estimate },
        );
        if (om_stats.enabled) {
            if (om_stats.images_pruned > 0) {
                try buf.print(
                    self.allocator,
                    "  Obs. masking:     on (last turn folded {d} result(s), {d} image(s), {d}B saved)\n",
                    .{ om_stats.masked_count, om_stats.images_pruned, om_stats.bytes_saved },
                );
            } else {
                try buf.print(
                    self.allocator,
                    "  Obs. masking:     on (last turn folded {d} result(s), {d}B saved)\n",
                    .{ om_stats.masked_count, om_stats.bytes_saved },
                );
            }
        }
        const tool_buckets = h.toolContextBreakdownAlloc(self.allocator) catch &.{};
        defer if (tool_buckets.len > 0) self.allocator.free(tool_buckets);
        if (tool_buckets.len > 0) {
            try buf.appendSlice(self.allocator, "  By tool:         ");
            const show_n = @min(tool_buckets.len, 5);
            for (tool_buckets[0..show_n], 0..) |tb, i| {
                if (i > 0) try buf.appendSlice(self.allocator, ", ");
                try buf.print(self.allocator, "{s} ~{d} tok ({d})", .{ tb.name, tb.tokens, tb.calls });
            }
            try buf.append(self.allocator, '\n');
        }
        if (h.project_context == null) {
            const probe_rep = context_files.probe(self.io, self.allocator, h.cwd) catch null;
            if (probe_rep) |rep| {
                if (rep.present > 0) {
                    try buf.print(self.allocator, "\n  Project context:  {d} file(s) detected (not loaded; run `/context trust` or `/context trust --save`)\n", .{rep.present});
                }
            }
        }
        try self.commandReportText(buf.items);
    }

    pub fn fullAccessErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        try self.harness.?.enableFullAccess();
        try self.commandReportText("FULL ACCESS enabled for this process. Sandbox off. Child environment inherited.\n");
    }

    pub fn securityInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var buffer: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &buffer,
            "Security mode: {s}\nSandbox: {s} (network {s})\nChild environment: {s}\nAudit log: {s}\nPersistent policy: {s}\nChange startup settings with --security or settings.json, then restart Zpi.\n",
            .{ @tagName(h.security_policy.mode), h.sandbox.mode.name(), @tagName(h.sandbox.network), @tagName(h.sandbox.env_isolation), if (h.audit_sink.enabled()) "enabled" else "disabled", if (h.security_policy.active_scopes.persistent) "loaded" else "not loaded" },
        );
        try self.commandReportText(text);
    }

    pub fn authInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var args_list: std.ArrayList([:0]const u8) = .empty;
        try args_list.append(a, "status");
        if (h.models_file) |mf| {
            try args_list.append(a, "--models-file");
            try args_list.append(a, try a.dupeSentinel(u8, mf, 0));
        }

        var out: std.Io.Writer.Allocating = .init(a);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, args_list.items, null, &out.writer);
        try self.commandReportText(out.written());
    }

    pub fn authLoginErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var args_list: std.ArrayList([:0]const u8) = .empty;
        try args_list.append(a, "login");
        var it = std.mem.tokenizeAny(u8, raw_arg, " \t");
        while (it.next()) |tok| {
            try args_list.append(a, try a.dupeSentinel(u8, tok, 0));
        }
        if (args_list.items.len < 2) return error.InvalidAuthArguments;

        var buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(self.io, &buf);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, args_list.items, null, &stdout.interface);
        try stdout.interface.flush();

        h.reloadAuth() catch {};
        const notice = try a.print("Authenticated provider '{s}' (saved to auth.json, mode 0600).\n", .{args_list.items[1]});
        try self.commandReportText(notice);
    }

    pub fn authLogoutErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        const provider = std.mem.trim(u8, raw_arg, " \t");
        if (provider.len == 0) return error.InvalidAuthArguments;
        const prov_z = try a.dupeSentinel(u8, provider, 0);

        var out: std.Io.Writer.Allocating = .init(a);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, &.{ "logout", prov_z }, null, &out.writer);
        h.reloadAuth() catch {};
        try self.commandReportText(out.written());
    }

    pub fn sessionSourceErased(context: *anyopaque) anyerror!?tui.SessionSource {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const listing_started = perf_trace.now(self.io);
        const candidates = try h.listSessions(self.allocator);
        perf_trace.report(self.io, self.trace_perf, "resume.list_sessions", listing_started);
        errdefer harness.freeSessionList(self.allocator, candidates);

        const State = struct {
            allocator: std.mem.Allocator,
            candidates: []harness.SessionCandidate,
            items: []tui.SessionItem,
            labels: [][]u8,
            active: ?usize,
            fn item(ctx: *anyopaque, idx: usize) tui.SessionItem {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                return st.items[idx];
            }
            fn deinit(ctx: *anyopaque) void {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                const alloc = st.allocator;
                for (st.labels) |lbl| alloc.free(lbl);
                alloc.free(st.labels);
                alloc.free(st.items);
                harness.freeSessionList(alloc, st.candidates);
                alloc.destroy(st);
            }
        };

        const items = try self.allocator.alloc(tui.SessionItem, candidates.len);
        errdefer self.allocator.free(items);
        const labels = try self.allocator.alloc([]u8, candidates.len);
        errdefer self.allocator.free(labels);

        var built_labels: usize = 0;
        errdefer for (labels[0..built_labels]) |lbl| self.allocator.free(lbl);

        const active_path = h.store.file_path;
        var active: ?usize = null;
        for (candidates, items, labels, 0..) |cand, *dst, *lbl, idx| {
            const is_active = if (active_path) |ap| std.mem.eql(u8, ap, cand.path) else false;
            if (is_active) active = idx;
            lbl.* = try std.fmt.allocPrint(self.allocator, "{s} ({d} msgs)", .{ cand.basename, cand.message_count });
            built_labels += 1;
            dst.* = .{
                .path = cand.path,
                .label = lbl.*,
                .preview = cand.preview,
                .is_active = is_active,
            };
        }
        const st = try self.allocator.create(State);
        st.* = .{
            .allocator = self.allocator,
            .candidates = candidates,
            .items = items,
            .labels = labels,
            .active = active,
        };
        return .{
            .context = st,
            .len = items.len,
            .active = active,
            .item = State.item,
            .deinit = State.deinit,
        };
    }

    pub fn renderInitialHistoryErased(context: *anyopaque) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return try self.renderSessionHistory();
    }

    pub fn renderFullscreenHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.fullscreen_view = view;
        return self.renderSessionHistory();
    }

    pub fn loadOlderHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const load_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.load_older", load_started);
        if (!self.history_pagination_initialized or self.history_render_start == 0) return false;
        self.history_render_end = self.history_render_start;
        self.history_render_start = self.history_render_end -| self.history_page_size;
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    pub fn loadNewerHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const load_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.load_newer", load_started);
        if (!self.history_pagination_initialized or self.history_render_end >= self.history_total_count) return false;
        self.history_total_count = try self.currentHistoryCount();
        if (self.history_render_end >= self.history_total_count) return false;
        self.history_render_start = self.history_render_end;
        self.history_render_end = @min(self.history_total_count, self.history_render_start +| self.history_page_size);
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    pub fn renderLatestHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        // Live turns append to the visible tail after the last history render.
        if (self.history_render_end >= self.history_total_count) return false;
        const total = try self.currentHistoryCount();
        self.history_total_count = total;
        self.history_render_end = self.history_total_count;
        self.history_render_start = self.history_render_end -| self.history_page_size;
        self.history_pagination_initialized = true;
        self.history_source_full = self.show_full_history;
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    pub fn renderAllHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.history_render_start == 0 and self.history_render_end >= self.history_total_count) return false;
        self.history_total_count = try self.currentHistoryCount();
        self.history_render_start = 0;
        self.history_render_end = self.history_total_count;
        self.history_pagination_initialized = true;
        self.history_source_full = self.show_full_history;
        self.fullscreen_view = view;
        return self.renderSessionHistory();
    }

    pub fn currentHistoryCount(self: *CliAdapter) !usize {
        const h = self.harness orelse return 0;
        const projected = if (self.show_full_history)
            try h.store.activePath(self.allocator)
        else
            try h.store.projectedActivePath(self.allocator);
        defer self.allocator.free(projected);
        return projected.len;
    }

    pub fn renderSavedSessionOnExitErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        if (h.store.pending_create) return;
        const session_path = h.store.file_path orelse return;
        try std.Io.File.stdout().writeStreamingAll(self.io, "Saved session: ");
        try writeSafe(self.io, .stdout(), std.fs.path.basename(session_path));
        try std.Io.File.stdout().writeStreamingAll(self.io, "\n");
    }

    pub fn resetHistoryPagination(self: *CliAdapter) void {
        self.history_pagination_initialized = false;
        self.history_render_start = 0;
        self.history_render_end = 0;
        self.history_total_count = 0;
        self.history_page_size = self.defaultHistoryPageSize();
    }

    pub fn defaultHistoryPageSize(self: *const CliAdapter) usize {
        _ = self;
        if (comptime build_options.enable_tui) {
            const rows = tui.terminal.terminalSize(std.Io.File.stdout()).row;
            // Projected entries average a few transcript rows. Keep initial
            // work near one usable screen and cap redraw cost on tall terms.
            return @min(24, @max(4, @as(usize, rows) / 3));
        } else return 8;
    }

    /// Formats a local slash-command report or status notice with the active
    /// TUI theme and writes it either through the active live writer or directly
    /// to the transcript. Non-command text should use `historyTextOrLive`.
    pub fn commandReportOrLive(self: *CliAdapter, text: []const u8) !void {
        if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
            if (self.tui_theme.mode != .none) {
                const styled = try tui.components.command_card.formatStructuredOutputAlloc(self.allocator, self.tui_theme, text);
                defer self.allocator.free(styled);
                return writer.write_segment(writer.context, styled, "", "");
            }
            return writer.write_segment(writer.context, "", text, "");
        };
        return self.commandReportText(text);
    }

    /// Formats a local slash-command report or status notice with the active
    /// TUI theme. Arbitrary transcript or fallback text must call `historyText`.
    pub fn commandReportText(self: *CliAdapter, text: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.tui_theme.mode != .none) {
                const formatted = try tui.components.command_card.formatStructuredOutputAlloc(self.allocator, self.tui_theme, text);
                defer self.allocator.free(formatted);
                return self.historyText(formatted, true);
            }
        }
        return self.historyText(text, false);
    }

    pub fn historyTextOrLive(self: *CliAdapter, text: []const u8) !void {
        if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
            return writer.write_segment(writer.context, "", text, "");
        };
        return self.historyText(text, false);
    }

    pub fn historyText(self: *CliAdapter, text: []const u8, styled: bool) !void {
        if (comptime build_options.enable_tui) {
            if (self.fullscreen_view) |view| {
                if (styled) return view.appendText(text);
                const safe = try tui.terminal.safeUtf8Alloc(self.allocator, text);
                defer self.allocator.free(safe);
                return view.appendText(safe);
            }
        }
        if (styled) return std.Io.File.stdout().writeStreamingAll(self.io, text);
        return writeSafe(self.io, .stdout(), text);
    }

    const HistoryOutput = struct {
        cli: *CliAdapter,
        writer: *std.Io.Writer,

        fn text(self: HistoryOutput, bytes: []const u8, styled: bool) !void {
            if (comptime build_options.enable_tui) {
                if (self.cli.fullscreen_view != null) return self.cli.historyText(bytes, styled);
            }
            if (styled) return self.writer.writeAll(bytes);
            return writeSafeText(self.writer, bytes);
        }
    };

    pub fn renderSessionHistory(self: *CliAdapter) anyerror!bool {
        const render_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.render", render_started);
        const h = self.harness orelse return false;
        const projected = if (self.show_full_history)
            try h.store.activePath(self.allocator)
        else
            try h.store.projectedActivePath(self.allocator);
        defer self.allocator.free(projected);

        // Keep one bounded history window in the transcript. Older and newer
        // pages are swapped in at the scroll boundaries, so a long session
        // does not grow into a full-history render as the user browses it.
        const history_source_changed = self.history_pagination_initialized and self.history_source_full != self.show_full_history;
        if (!self.history_pagination_initialized or history_source_changed) {
            self.history_pagination_initialized = true;
            self.history_source_full = self.show_full_history;
            self.history_page_size = self.defaultHistoryPageSize();
            self.history_total_count = projected.len;
            self.history_render_end = projected.len;
            self.history_render_start = if (comptime build_options.enable_tui)
                if (self.fullscreen_view != null) projected.len -| self.history_page_size else 0
            else
                0;
        } else if (self.history_total_count != projected.len) {
            const was_following_tail = self.history_render_end >= self.history_total_count;
            self.history_total_count = projected.len;
            if (was_following_tail) {
                self.history_render_end = projected.len;
                self.history_render_start = if (comptime build_options.enable_tui)
                    if (self.fullscreen_view != null) projected.len -| self.history_page_size else 0
                else
                    0;
            } else {
                self.history_render_end = @min(self.history_render_end, projected.len);
                self.history_render_start = @min(self.history_render_start, self.history_render_end);
            }
        }
        const render_start = @min(self.history_render_start, projected.len);
        const render_end = @min(@max(self.history_render_end, render_start), projected.len);

        if (comptime build_options.enable_tui) if (self.fullscreen_view) |view| view.clear();
        var has_visible = false;
        for (projected) |entry| {
            if (entry.message.role != .system) {
                has_visible = true;
                break;
            }
        }

        const stdout = std.Io.File.stdout();
        // Keep a fixed-size output buffer and flush the final chunk before the editor paints.
        var storage: [32 * 1024]u8 = undefined;
        var writer = stdout.writerStreaming(self.io, &storage);
        const output = HistoryOutput{ .cli = self, .writer = &writer.interface };
        const cols = if (comptime build_options.enable_tui) tui.terminal.terminalColumns(stdout) else 80;
        const wrap_cols = @max(@as(usize, 1), cols -| 1);
        const hide_thinking = h.settings.hide_thinking_block;
        const expanded = if (comptime build_options.enable_tui) self.isExpanded() else false;

        var tool_outcome: std.StringHashMapUnmanaged(bool) = .empty;
        defer tool_outcome.deinit(self.allocator);
        // Tool calls and outcomes can straddle a page boundary. Build status
        // from the complete path while formatting only the current window.
        for (projected) |entry| {
            if (entry.message.role != .tool_result) continue;
            if (entry.message.tool_call_id) |tid| {
                try tool_outcome.put(self.allocator, tid, entry.message.is_error);
            }
        }

        for (projected[render_start..render_end]) |entry| {
            if (entry.message.role == .system) continue;
            if (entry.compaction) |comp| {
                const line = try std.fmt.allocPrint(self.allocator, "[compacted history]\n{s}\n\n", .{comp.summary});
                defer self.allocator.free(line);
                try output.text(line, false);
                continue;
            }
            if (entry.branch_summary) |bs| {
                const line = try std.fmt.allocPrint(self.allocator, "[branch summary]\n{s}\n\n", .{bs.summary});
                defer self.allocator.free(line);
                try output.text(line, false);
                continue;
            }
            switch (entry.message.role) {
                .user => {
                    for (entry.message.content) |part| switch (part) {
                        .image => |image| {
                            const label = try std.fmt.allocPrint(self.allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
                            defer self.allocator.free(label);
                            if (comptime build_options.enable_tui) {
                                const styled = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, label, cols);
                                defer self.allocator.free(styled);
                                if (self.fullscreen_view) |view| {
                                    try view.appendUserMessage(label, styled, if (self.tui_theme.mode == .none or cols < 5) 0 else 1);
                                } else try output.text(styled, true);
                                try output.text("\n\n", true);
                            } else {
                                try output.text("> ", true);
                                try output.text(label, false);
                                try output.text("\n\n", true);
                            }
                        },
                        .text => |txt| {
                            if (comptime build_options.enable_tui) {
                                const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, txt, cols);
                                defer self.allocator.free(echo);
                                if (self.fullscreen_view) |view| {
                                    try view.appendUserMessage(txt, echo, if (self.tui_theme.mode == .none or cols < 5) 0 else 1);
                                } else try output.text(echo, true);
                                try output.text("\n\n", true);
                            } else {
                                try output.text("> ", true);
                                try output.text(txt, false);
                                try output.text("\n\n", true);
                            }
                        },
                        else => {},
                    };
                },
                .assistant => {
                    for (entry.message.content) |part| switch (part) {
                        .thinking => |thk| if (!hide_thinking and thk.text.len > 0) {
                            if (comptime build_options.enable_tui) {
                                const text = std.mem.trim(u8, thk.text, " \t\r\n");
                                const limit = tui.components.message.thinkingPrefix(text, tui.components.message.thinking_preview_bytes);
                                if (text.len > 0) {
                                    if (self.fullscreen_view) |view| {
                                        try view.appendThinking(self.tui_theme, text[0..limit], limit < text.len);
                                    } else {
                                        const rendered = try tui.components.message.formatThinkingBlockAlloc(self.allocator, self.tui_theme, text[0..limit], limit < text.len, self.isThinkingExpanded());
                                        defer self.allocator.free(rendered);
                                        try output.text(rendered, true);
                                    }
                                }
                            }
                        },
                        .text => |txt| if (txt.len > 0) {
                            if (comptime build_options.enable_tui) {
                                var md: tui.components.markdown.MarkdownStyler = .{};
                                var block_filter: tui.components.markdown.PluginBlockFilter = .{
                                    .renderer = if (self.harness != null and self.harness.?.hasBlockRenderer()) .{
                                        .context = self,
                                        .render = CliAdapter.renderBlockErased,
                                    } else null,
                                };
                                defer block_filter.deinit(self.allocator);
                                const wrap_prose = self.fullscreen_view == null;
                                var tbl_hdr: std.ArrayList(u8) = .empty;
                                defer tbl_hdr.deinit(self.allocator);
                                var tbl_buf: std.ArrayList(u8) = .empty;
                                defer tbl_buf.deinit(self.allocator);
                                var in_tbl = false;
                                var lines = std.mem.splitScalar(u8, txt, '\n');
                                while (lines.next()) |line| {
                                    if (line.len == 0 and lines.index == null) break;
                                    if (self.fullscreen_view) |view| {
                                        if (md.fence == null and !block_filter.isCapturing()) {
                                            if (in_tbl) {
                                                if (tui.components.markdown.MarkdownStyler.isPipeTableCandidate(line) and tbl_buf.items.len + line.len + 1 <= 64 * 1024) {
                                                    try tbl_buf.append(self.allocator, '\n');
                                                    try tbl_buf.appendSlice(self.allocator, line);
                                                    continue;
                                                }
                                                try view.appendMarkdownTable(tbl_buf.items);
                                                tbl_buf.clearRetainingCapacity();
                                                in_tbl = false;
                                            } else if (tbl_hdr.items.len > 0) {
                                                if (tui.components.markdown.MarkdownStyler.isPipeTableSeparator(tbl_hdr.items, line)) {
                                                    tbl_buf.clearRetainingCapacity();
                                                    try tbl_buf.appendSlice(self.allocator, tbl_hdr.items);
                                                    try tbl_buf.append(self.allocator, '\n');
                                                    try tbl_buf.appendSlice(self.allocator, line);
                                                    tbl_hdr.clearRetainingCapacity();
                                                    in_tbl = true;
                                                    continue;
                                                }
                                                if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, tbl_hdr.items, wrap_cols, wrap_prose)) |styled| {
                                                    defer self.allocator.free(styled);
                                                    try view.appendMarkdownLine(styled, tbl_hdr.items);
                                                }
                                                tbl_hdr.clearRetainingCapacity();
                                            } else if (tui.components.markdown.MarkdownStyler.isPipeTableCandidate(line)) {
                                                try tbl_hdr.appendSlice(self.allocator, line);
                                                continue;
                                            }
                                        }
                                    }
                                    const captured = block_filter.isCapturing() or md.header_len != 0;
                                    if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, line, wrap_cols, wrap_prose)) |styled| {
                                        defer self.allocator.free(styled);
                                        if (self.fullscreen_view != null and !captured) {
                                            try self.fullscreen_view.?.appendMarkdownLine(styled, line);
                                        } else {
                                            try output.text(styled, true);
                                            try output.text("\n", true);
                                        }
                                    }
                                }
                                if (self.fullscreen_view) |view| {
                                    if (in_tbl and tbl_buf.items.len > 0) {
                                        try view.appendMarkdownTable(tbl_buf.items);
                                    } else if (tbl_hdr.items.len > 0) {
                                        if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, tbl_hdr.items, wrap_cols, wrap_prose)) |styled| {
                                            defer self.allocator.free(styled);
                                            try view.appendMarkdownLine(styled, tbl_hdr.items);
                                        }
                                    }
                                }
                                if (try block_filter.finish(&md, self.allocator, self.tui_theme, wrap_cols, wrap_prose)) |styled| {
                                    defer self.allocator.free(styled);
                                    try output.text(styled, true);
                                    try output.text("\n", true);
                                }
                            } else {
                                try output.text(txt, false);
                                try output.text("\n", true);
                            }
                        },
                        .tool_call => |call| {
                            if (comptime build_options.enable_tui) {
                                var arg_buf: [160]u8 = undefined;
                                const arg_summary = formatToolArgSummary(&arg_buf, call);
                                const status: tui.components.tool_card.HeaderStatus = if (tool_outcome.get(call.id)) |is_err|
                                    (if (is_err) .err else .ok)
                                else
                                    .running;
                                if (self.fullscreen_view) |view| {
                                    const input = try tui.components.tool_card.formatHeaderStatusAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols, status);
                                    defer self.allocator.free(input);
                                    const line = std.mem.trim(u8, input, "\r\n");
                                    if (line.len > 0) try view.appendToolText(line, call.id);
                                } else {
                                    const header = try tui.components.tool_card.formatHeaderStatusAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols, status);
                                    defer self.allocator.free(header);
                                    try output.text(header, true);
                                }
                            } else {
                                try output.text("[tool: ", true);
                                try output.text(call.name, false);
                                try output.text("]\n", true);
                            }
                        },
                        else => {},
                    };
                    try output.text("\n", true);
                },
                .tool_result => {
                    if (comptime build_options.enable_tui) {
                        var result_text: std.ArrayList(u8) = .empty;
                        defer result_text.deinit(self.allocator);
                        for (entry.message.content, 0..) |part, index| switch (part) {
                            .text => |txt| {
                                if (index > 0) try result_text.append(self.allocator, '\n');
                                try result_text.appendSlice(self.allocator, txt);
                            },
                            else => {},
                        };
                        const diff: ?[]const u8 = if (entry.message.details) |details|
                            if (details == .object) if (details.object.get("diff")) |value|
                                if (value == .string and value.string.len > 0) value.string else null
                            else
                                null else null
                        else
                            null;
                        const tool_name = entry.message.tool_name orelse "";
                        const id = entry.message.tool_call_id orelse "";
                        const failure = if (entry.message.is_error)
                            tui.components.tool_card.splitFailure(tool_name, result_text.items)
                        else
                            null;
                        const subagent_pretty = if (std.mem.eql(u8, tool_name, "subagent"))
                            try formatSubagentSummaryAlloc(self.allocator, entry.message.details)
                        else
                            null;
                        defer if (subagent_pretty) |s| self.allocator.free(s);
                        const has_diff = diff != null and failure == null;
                        const body_text = if (has_diff) "" else if (subagent_pretty) |s| s else if (failure) |parts| parts.body else result_text.items;
                        const preview_rows: usize = if (failure != null or subagent_pretty != null) 6 else 0;
                        if (body_text.len > 0) {
                            if (self.fullscreen_view) |view| {
                                try view.appendToolBodyFolded(body_text, id, preview_rows, false);
                            } else if (self.isExpanded() or preview_rows > 0) {
                                const body = try tui.components.tool_card.formatBodyPreviewAlloc(
                                    self.allocator,
                                    self.tui_theme,
                                    body_text,
                                    if (self.isExpanded()) 20 else preview_rows,
                                    cols,
                                );
                                defer self.allocator.free(body.text);
                                try output.text(body.text, true);
                                if (body.truncated) {
                                    const hint = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, if (self.isExpanded()) "... (Ctrl+O to collapse)" else "... (Ctrl+O to expand)");
                                    defer self.allocator.free(hint);
                                    try output.text(hint, true);
                                }
                            }
                        }
                        if (diff) |text| {
                            if (self.fullscreen_view) |view| {
                                try view.appendToolDiff(text, id);
                            } else {
                                const preview = try tui.components.diff_view.formatPreview(
                                    self.allocator,
                                    self.tui_theme,
                                    text,
                                    cols -| 1,
                                    if (expanded) 20 else tui.components.diff_view.compact_rows,
                                    expanded,
                                );
                                defer self.allocator.free(preview);
                                try output.text(preview, true);
                            }
                        }
                        if (failure) |parts| {
                            const err_line = try tui.components.tool_card.formatEndErrorAlloc(self.allocator, self.tui_theme, parts.status);
                            defer self.allocator.free(err_line);
                            if (self.fullscreen_view) |view| {
                                try view.appendToolText(std.mem.trim(u8, err_line, "\r\n"), id);
                            } else try output.text(err_line, true);
                        } else {
                            const summary_str = try tui.components.tool_card.summarizeResultAlloc(self.allocator, tool_name, result_text.items, entry.message.details, false);
                            defer self.allocator.free(summary_str);
                            const ok_line = try tui.components.tool_card.formatEndOkWithSummaryAlloc(self.allocator, self.tui_theme, summary_str, 0);
                            defer self.allocator.free(ok_line);
                            if (self.fullscreen_view) |view| {
                                try view.appendToolText(std.mem.trim(u8, ok_line, "\r\n"), id);
                            } else try output.text(ok_line, true);
                        }
                    }
                },
                .system => unreachable,
            }
        }
        try writer.interface.flush();
        return has_visible;
    }

    pub fn newSessionErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        _ = try self.harness.?.newSession();
        self.resetHistoryPagination();
        self.resetLiveUsageAndRefresh();
        if (self.fullscreen_view) |view| {
            view.clear();
            _ = try self.renderSessionHistory();
        }
        try self.commandReportText("[new session]\n");
    }

    pub fn resumeErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const resume_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "resume.total", resume_started);
        const h = self.harness.?;
        if (arg.len == 0) {
            const candidates = try h.listSessions(self.allocator);
            defer harness.freeSessionList(self.allocator, candidates);
            if (candidates.len == 0) {
                try self.commandReportText("No matching sessions found.\n");
                return;
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.appendSlice(self.allocator, "Sessions\n");
            for (candidates) |cand| {
                const is_active = if (h.store.file_path) |ap| std.mem.eql(u8, ap, cand.path) else false;
                try out.print(self.allocator, "{s} {s} ({d} msgs)  {s}\n", .{
                    if (is_active) "*" else " ",
                    cand.basename,
                    cand.message_count,
                    cand.preview,
                });
            }
            try self.commandReportText(out.items);
            return;
        }
        _ = try h.resumeSession(arg);
        self.resetHistoryPagination();
        self.status_mutex.lockUncancelable(self.io);
        self.expanded_details = h.settings.tool_outputs_expanded;
        const tools_expanded = self.expanded_details;
        const thinking_expanded: ?bool = if (h.settings.collapse_thinking) |collapse| !collapse else null;
        self.thinking_expanded = thinking_expanded;
        self.status_mutex.unlock(self.io);
        if (self.fullscreen_view) |view| {
            view.setToolsExpanded(tools_expanded);
            view.thinking_expanded = thinking_expanded;
        }
        self.resetLiveUsageAndRefresh();
        const notice = try self.allocator.print("[resumed: {s}]\n", .{std.fs.path.basename(arg)});
        defer self.allocator.free(notice);
        if (self.fullscreen_view != null) {
            _ = try self.renderSessionHistory();
            try self.commandReportText(notice);
        } else {
            try self.commandReportText(notice);
            if (self.mode == .interactive) {
                try self.historyText("\n", false);
                _ = try self.renderSessionHistory();
            }
        }
    }

    pub fn emit(context: *anyopaque, event: harness.Event) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        switch (event) {
            .performance => {},
            .turn_started => {
                self.status_mutex.lockUncancelable(self.io);
                self.active_turn = true;
                self.status_mutex.unlock(self.io);
                self.reportHerdrState("working") catch {};
                if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
                    if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                };
            },
            .turn_error => |err| {
                self.finishThinking() catch {};
                self.finishMarkdown() catch {};
                if (self.mode == .interactive) self.outSegment("\n", "", "") catch {};
                if (self.mode == .json) try self.json(.{ .type = "error", .error_code = @errorName(err) });
            },
            .compaction_empty => {
                if (self.mode == .interactive) {
                    if (comptime build_options.enable_tui) {
                        if (self.live_writer) |writer| if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                    }
                    try self.errSegment("[nothing to compact]\n", "", "");
                }
            },
            .plugin_diagnostic => |diagnostic| {
                if (self.mode == .json) {
                    try self.json(.{ .type = "plugin_diagnostic", .pluginId = diagnostic.id, .phase = diagnostic.phase, .code = diagnostic.code });
                } else {
                    try self.errSegment("zpi: plugin ", diagnostic.id, " ");
                    try self.errSegment("", diagnostic.phase, " ");
                    try self.errSegment("", diagnostic.code, "\n");
                }
            },
            .goal_update => |g| {
                const is_terminal = switch (g.phase) {
                    .achieved, .blocked, .incomplete, .canceled, .failed => true,
                    else => false,
                };
                if (g.phase == .started) self.in_goal = true;
                if (is_terminal) self.in_goal = false;
                if (self.mode == .json) {
                    try self.json(.{
                        .type = "goal_update",
                        .phase = @tagName(g.phase),
                        .iteration = g.iteration,
                        .maxIterations = g.max_iterations,
                        .detail = if (g.detail.len > 0) g.detail else null,
                    });
                    if (is_terminal) try self.json(.{ .type = "agent_settled" });
                } else if (self.mode == .interactive) {
                    try self.finishThinking();
                    try self.finishMarkdown();
                    if (comptime build_options.enable_tui) {
                        if (self.live_writer) |writer| {
                            var prog_buf: [64]u8 = undefined;
                            switch (g.phase) {
                                .iteration_start => {
                                    if (writer.set_phase) |set_phase| {
                                        const d = std.fmt.bufPrint(&prog_buf, "goal {d}/{d}", .{ g.iteration, g.max_iterations }) catch "";
                                        set_phase(writer.context, .streaming, d);
                                    }
                                    if (writer.set_progress) |set_progress| {
                                        const pct: u8 = if (g.max_iterations > 0) @intCast(@min(@as(usize, 99), (g.iteration -| 1) * 100 / g.max_iterations)) else 0;
                                        const msg = std.fmt.bufPrint(&prog_buf, "goal {d}/{d}", .{ g.iteration, g.max_iterations }) catch "";
                                        set_progress(writer.context, pct, msg);
                                    }
                                },
                                .verifying => {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .tool, "goal verify");
                                },
                                .achieved => {
                                    if (writer.set_progress) |set_progress| set_progress(writer.context, 100, "goal achieved");
                                },
                                else => {},
                            }
                        }
                    }
                    var msg_buf: [256]u8 = undefined;
                    const notice: ?[]const u8 = switch (g.phase) {
                        .started => std.fmt.bufPrint(&msg_buf, "\n[goal: started (max {d} iterations)]\n", .{g.max_iterations}) catch null,
                        .iteration_start => if (g.iteration > 1) std.fmt.bufPrint(&msg_buf, "\n[goal: iteration {d}/{d}]\n", .{ g.iteration, g.max_iterations }) catch null else null,
                        .verifying => std.fmt.bufPrint(&msg_buf, "\n[goal: verifying `{s}`...]\n", .{g.detail[0..@min(g.detail.len, 120)]}) catch null,
                        .verify_passed => "[goal: verification passed]\n",
                        .verify_failed => std.fmt.bufPrint(&msg_buf, "[goal: verification failed ({d}/{d})]\n", .{ g.iteration, g.max_iterations }) catch null,
                        .continuing => std.fmt.bufPrint(&msg_buf, "\n[goal: continuing to iteration {d}/{d}...]\n", .{ g.iteration + 1, g.max_iterations }) catch null,
                        .achieved => std.fmt.bufPrint(&msg_buf, "\n[goal: achieved in {d}/{d} iterations]\n", .{ g.iteration, g.max_iterations }) catch null,
                        .blocked => std.fmt.bufPrint(&msg_buf, "\n[goal: blocked ({d}/{d}) — {s}]\n", .{ g.iteration, g.max_iterations, g.detail[0..@min(g.detail.len, 140)] }) catch null,
                        .incomplete => std.fmt.bufPrint(&msg_buf, "\n[goal: incomplete ({d}/{d}) — {s}]\n", .{ g.iteration, g.max_iterations, g.detail[0..@min(g.detail.len, 140)] }) catch null,
                        .canceled => "\n[goal: canceled]\n",
                        .failed => std.fmt.bufPrint(&msg_buf, "\n[goal: failed — {s}]\n", .{g.detail[0..@min(g.detail.len, 120)]}) catch null,
                    };
                    if (notice) |line| try self.errSegment(line, "", "");
                    if (is_terminal) {
                        self.status_mutex.lockUncancelable(self.io);
                        self.active_turn = false;
                        self.status_mutex.unlock(self.io);
                        self.reportHerdrState("idle") catch {};
                    }
                }
            },
            .extension_event => |ext| {
                if (self.mode == .json) {
                    try self.json(.{ .type = "extension_event", .event = ext });
                } else if (ext.object.get("type")) |kind| {
                    if (kind == .string and std.mem.eql(u8, kind.string, "extension_error"))
                        try self.errSegment("zpi: extension handler failed\n", "", "");
                }
            },
            .agent => |agent_event| switch (agent_event) {
                .message_appended => |message| {
                    if (self.mode == .json) try self.json(.{ .type = "message_end", .message = message });
                    if (self.mode == .interactive and message.role == .user) {
                        if (!self.turn_user_committed or self.in_goal) {
                            self.turn_user_committed = true;
                        } else if (comptime build_options.enable_tui) {
                            for (message.content) |part| switch (part) {
                                .image => |image| {
                                    const label = try std.fmt.allocPrint(self.allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
                                    defer self.allocator.free(label);
                                    const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, label, tui.terminal.terminalColumns(.stdout()));
                                    defer self.allocator.free(echo);
                                    try self.outSegment("\n", "", "");
                                    try self.outSegment(echo, "", "\n");
                                },
                                .text => |txt| {
                                    const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, txt, tui.terminal.terminalColumns(.stdout()));
                                    defer self.allocator.free(echo);
                                    try self.outSegment("\n", "", "");
                                    try self.outSegment(echo, "", "\n");
                                    break;
                                },
                                else => {},
                            };
                        }
                    }
                    self.refreshCachedStats();
                },
                .provider => |provider_event| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "provider_event", .event = provider_event });
                    } else if (self.mode == .print) switch (provider_event) {
                        .thinking_delta => |text| if (self.show_thinking and text.len > 0 and !(if (self.harness) |h| h.settings.hide_thinking_block else false)) {
                            if (!self.in_thinking) {
                                self.in_thinking = true;
                                try self.errSegment("[reasoning]\n", "", "");
                            }
                            try self.errSegment("", text, "");
                        },
                        .text_delta, .done, .start => try self.finishThinking(),
                        else => {},
                    } else if (self.mode == .interactive) switch (provider_event) {
                        .text_delta => |text| {
                            self.recordStreamDelta(text);
                            try self.finishThinking();
                            if (comptime build_options.enable_tui) {
                                if (self.live_writer) |writer| {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                                    if (writer.write_markdown) |write_md| {
                                        try write_md(writer.context, text);
                                        return;
                                    }
                                }
                            }
                            try self.outSegment("", text, "");
                        },
                        .thinking_delta => |text| {
                            self.recordStreamDelta(text);
                            if (comptime build_options.enable_tui) {
                                if (text.len == 0) return;
                                if (self.live_writer) |writer| {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .thinking, "");
                                }
                                if (self.harness) |h| if (h.settings.hide_thinking_block) return;
                                if (self.live_thinking_truncated) return;
                                const remaining = tui.components.message.thinking_preview_bytes - self.live_thinking.items.len;
                                const take = tui.components.message.thinkingPrefix(text, remaining);
                                try self.live_thinking.appendSlice(self.allocator, text[0..take]);
                                self.live_thinking_truncated = take < text.len;
                            }
                        },
                        .done => {
                            self.clearStreamRate();
                            try self.finishThinking();
                            try self.finishMarkdown();
                        },
                        .start => {
                            self.status_mutex.lockUncancelable(self.io);
                            self.stream_rate = .{};
                            self.committed_in_tokens +|= self.req_in_tokens;
                            self.committed_out_tokens +|= self.req_out_tokens;
                            self.committed_cache_read_tokens +|= self.req_cache_read_tokens;
                            self.committed_cache_write_tokens +|= self.req_cache_write_tokens;
                            self.req_in_tokens = 0;
                            self.req_out_tokens = 0;
                            self.req_cache_read_tokens = 0;
                            self.req_cache_write_tokens = 0;
                            self.usage_requests += 1;
                            self.status_mutex.unlock(self.io);
                        },
                        .usage => |u| self.updateRequestUsage(u),
                        else => {},
                    };
                },
                .tool_start => |call| {
                    if (self.mode == .json) try self.json(.{ .type = "tool_execution_start", .id = call.id, .name = call.name });
                    if (self.mode == .interactive) {
                        try self.finishThinking();
                        try self.finishMarkdown();
                        if (comptime build_options.enable_tui) {
                            self.live_tool_lines = 0;
                            self.live_tool_truncated = false;
                            self.tool_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .tool, call.name);
                            }
                            const cols = tui.terminal.terminalColumns(.stdout());
                            var arg_buf: [160]u8 = undefined;
                            const arg_summary = formatToolArgSummary(&arg_buf, call);
                            const header = if (self.fullscreen_view != null)
                                try tui.components.tool_card.formatInputAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols)
                            else
                                try tui.components.tool_card.formatStartWithArgAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols);
                            defer self.allocator.free(header);
                            try self.toolSegment(header, call.id);
                        } else {
                            try self.errSegment("\n[tool: ", call.name, "]\n");
                        }
                    }
                },
                .tool_update => |update| {
                    if (self.mode == .json) {
                        if (update.plugin_id) |plugin_id| if (update.result.details == null) {
                            try self.json(.{ .type = "plugin_progress", .pluginId = plugin_id, .callId = update.call.id, .text = update.result.text });
                            return;
                        };
                        try self.json(.{ .type = "tool_execution_update", .id = update.call.id, .name = update.call.name, .result = update.result });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (update.plugin_id != null and update.result.details == null) {
                                if (self.live_writer) |writer| if (writer.set_progress) |set_progress| set_progress(writer.context, null, update.result.text);
                                return;
                            }
                            if (update.result.details) |details_val| {
                                if (details_val == .object) {
                                    if (details_val.object.get("mcpProgress")) |prog_val| {
                                        if (prog_val == .object) {
                                            if (self.live_writer) |writer| {
                                                if (writer.set_progress) |set_progress| {
                                                    const pct: ?u8 = if (prog_val.object.get("percent")) |pv|
                                                        (if (pv == .integer and pv.integer >= 0 and pv.integer <= 100) @intCast(pv.integer) else null)
                                                    else
                                                        null;
                                                    const msg: []const u8 = if (prog_val.object.get("message")) |mv|
                                                        (if (mv == .string) mv.string else "")
                                                    else
                                                        "";
                                                    set_progress(writer.context, pct, msg);
                                                }
                                            }
                                        }
                                    }
                                    if (details_val.object.get("subagentProgress")) |sub_val| {
                                        if (sub_val == .object) {
                                            if (self.live_writer) |writer| {
                                                if (writer.set_progress) |set_progress| {
                                                    const completed: usize = if (sub_val.object.get("completed")) |cv| (if (cv == .integer and cv.integer >= 0) @intCast(cv.integer) else 0) else 0;
                                                    const total: usize = if (sub_val.object.get("total")) |tv| (if (tv == .integer and tv.integer > 0) @intCast(tv.integer) else 1) else 1;
                                                    const name = if (sub_val.object.get("name")) |nv| (if (nv == .string) nv.string else "child") else "child";
                                                    const phase_str = if (sub_val.object.get("tool")) |tlv| (if (tlv == .string) tlv.string else "") else if (sub_val.object.get("phase")) |pv| (if (pv == .string) pv.string else "") else "";
                                                    const pct: u8 = @intCast(@min(@as(usize, 100), completed * 100 / total));
                                                    var pbuf: [48]u8 = undefined;
                                                    const pmsg = if (phase_str.len > 0)
                                                        std.fmt.bufPrint(&pbuf, "{d}/{d} · {s}: {s}", .{ completed, total, name, phase_str }) catch name
                                                    else
                                                        std.fmt.bufPrint(&pbuf, "{d}/{d} · {s}", .{ completed, total, name }) catch name;
                                                    set_progress(writer.context, pct, pmsg);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            // Fullscreen stores the final result as one foldable preview.
                            if (self.fullscreen_view != null or update.result.text.len == 0) return;
                            const expanded = self.isExpanded();
                            const max_lines: usize = if (expanded) 512 else tui.ConversationView.compact_tool_rows;
                            const block = try tui.components.tool_card.formatBodyPreviewAlloc(
                                self.allocator,
                                self.tui_theme,
                                update.result.text,
                                max_lines -| self.live_tool_lines,
                                tui.terminal.terminalColumns(.stdout()),
                            );
                            defer self.allocator.free(block.text);
                            if (block.text.len > 0) try self.toolSegment(block.text, update.call.id);
                            self.live_tool_lines += block.lines_written;
                            if (block.truncated and !self.live_tool_truncated) {
                                self.live_tool_truncated = true;
                                const hint = if (expanded) "... (preview truncated)" else "... (Ctrl+O to expand)";
                                const note = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, hint);
                                defer self.allocator.free(note);
                                try self.toolSegment(note, update.call.id);
                            }
                        } else {
                            try self.errSegment("", update.result.text, "\n");
                        }
                    }
                },
                .tool_end => |ended| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "tool_execution_end", .id = ended.call.id, .result = ended.result });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                                if (writer.update_tool_header) |update_hdr| {
                                    const cols = tui.terminal.terminalColumns(.stdout());
                                    var arg_buf: [160]u8 = undefined;
                                    const arg_summary = formatToolArgSummary(&arg_buf, ended.call);
                                    const updated_hdr = try tui.components.tool_card.formatHeaderStatusAlloc(
                                        self.allocator,
                                        self.tui_theme,
                                        ended.call.name,
                                        arg_summary,
                                        cols,
                                        if (ended.result.is_error) .err else .ok,
                                    );
                                    defer self.allocator.free(updated_hdr);
                                    try update_hdr(writer.context, ended.call.id, updated_hdr);
                                }
                            }
                            const failure = if (ended.result.is_error)
                                tui.components.tool_card.splitFailure(ended.call.name, ended.result.text)
                            else
                                null;
                            const subagent_pretty = if (std.mem.eql(u8, ended.call.name, "subagent"))
                                try formatSubagentSummaryAlloc(self.allocator, ended.result.details)
                            else
                                null;
                            defer if (subagent_pretty) |s| self.allocator.free(s);
                            const edit_diff: ?[]const u8 = if (std.mem.eql(u8, ended.call.name, "edit") and failure == null) blk: {
                                if (ended.result.details) |details| {
                                    if (details == .object) if (details.object.get("diff")) |diff| {
                                        if (diff == .string and diff.string.len > 0) break :blk diff.string;
                                    };
                                }
                                break :blk null;
                            } else null;
                            const body_text = if (edit_diff != null) "" else if (subagent_pretty) |s| s else if (failure) |parts| parts.body else ended.result.text;
                            const preview_rows: usize = if (failure != null or subagent_pretty != null) 6 else 0;
                            const write_body = if (self.live_writer) |writer| writer.write_tool_body else null;
                            if (write_body) |write| {
                                if (body_text.len > 0) try write(self.live_writer.?.context, body_text, ended.call.id, preview_rows);
                            } else if ((failure != null or subagent_pretty != null or self.isExpanded()) and body_text.len > 0 and self.live_tool_lines == 0) {
                                const expanded = self.isExpanded();
                                const preview = try tui.components.tool_card.formatBodyPreviewAlloc(
                                    self.allocator,
                                    self.tui_theme,
                                    body_text,
                                    if (expanded) 20 else @max(@as(usize, 1), preview_rows),
                                    tui.terminal.terminalColumns(.stdout()),
                                );
                                defer self.allocator.free(preview.text);
                                try self.toolSegment(preview.text, ended.call.id);
                                if (preview.truncated) {
                                    const hint = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, if (expanded) "... (preview truncated)" else "... (Ctrl+O to expand)");
                                    defer self.allocator.free(hint);
                                    try self.toolSegment(hint, ended.call.id);
                                }
                            }
                            if (edit_diff) |diff_str| {
                                try self.writeDiffPreview(diff_str, ended.call.id);
                            } else if (ended.result.details) |details| {
                                if (details == .object and std.mem.eql(u8, ended.call.name, "bash")) {
                                    if (details.object.get("fullOutputPath")) |path| {
                                        if (path == .string and path.string.len > 0) {
                                            const spill = try tui.components.tool_card.formatSpillLineAlloc(self.allocator, self.tui_theme, path.string);
                                            defer self.allocator.free(spill);
                                            try self.toolSegment(spill, ended.call.id);
                                        }
                                    }
                                }
                            }
                            const elapsed_ms: u64 = if (self.tool_started_ms > 0) blk: {
                                const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
                                break :blk if (now_ms > self.tool_started_ms) @intCast(now_ms - self.tool_started_ms) else 0;
                            } else 0;
                            if (failure) |parts| {
                                const line = try tui.components.tool_card.formatEndErrorWithDurationAlloc(self.allocator, self.tui_theme, parts.status, elapsed_ms);
                                defer self.allocator.free(line);
                                try self.toolSegment(line, ended.call.id);
                            } else {
                                const summary_str = try tui.components.tool_card.summarizeResultAlloc(self.allocator, ended.call.name, ended.result.text, ended.result.details, false);
                                defer self.allocator.free(summary_str);
                                const ok_line = try tui.components.tool_card.formatEndOkWithSummaryAlloc(self.allocator, self.tui_theme, summary_str, elapsed_ms);
                                defer self.allocator.free(ok_line);
                                try self.toolSegment(ok_line, ended.call.id);
                            }
                        } else {
                            if (ended.result.is_error) {
                                try self.errSegment("", ended.result.text, "\n");
                            } else if (ended.result.details) |details_val| {
                                if (details_val == .object) {
                                    if (std.mem.eql(u8, ended.call.name, "edit")) {
                                        if (details_val.object.get("diff")) |diff_val| {
                                            if (diff_val == .string and diff_val.string.len > 0) {
                                                try self.writeDiffPreview(diff_val.string, ended.call.id);
                                            }
                                        }
                                    } else if (std.mem.eql(u8, ended.call.name, "bash")) {
                                        if (details_val.object.get("fullOutputPath")) |path_val| {
                                            if (path_val == .string and path_val.string.len > 0) {
                                                try self.errSegment("[full output: ", path_val.string, "]\n");
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                .retry_scheduled => |r| {
                    self.live_thinking.clearRetainingCapacity();
                    self.live_thinking_truncated = false;
                    try self.finishThinking();
                    if (self.mode == .json) {
                        try self.json(.{ .type = "auto_retry_start", .attempt = r.attempt, .max_attempts = r.max_attempts, .delay_ms = r.delay_ms, .error_code = r.error_code });
                    } else if (self.mode == .interactive) {
                        var msg: [160]u8 = undefined;
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| {
                                    const detail = std.fmt.bufPrint(&msg, "{d}/{d} in {d}ms", .{ r.attempt, r.max_attempts, r.delay_ms }) catch "";
                                    set_phase(writer.context, .retrying, detail);
                                }
                            }
                        }
                        const line = try std.fmt.bufPrint(&msg, "\n[retrying {d}/{d} in {d}ms: {s}]\n", .{ r.attempt, r.max_attempts, r.delay_ms, r.error_code });
                        try self.errSegment(line, "", "");
                    }
                },
                .retry_finished => |r| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "auto_retry_end", .success = r.success, .attempt = r.attempt, .error_code = r.error_code });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                            }
                        }
                    }
                },
                .compacted => |c| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "compaction", .tokens_before = c.tokens_before, .first_kept_id = c.first_kept_id, .automatic = c.automatic });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                        }
                        var msg: [220]u8 = undefined;
                        const line = if (c.tokens_after > 0)
                            try std.fmt.bufPrint(&msg, "\n[compacted: {d} -> ~{d} tokens ({d} msg(s) summarized; full history preserved in session)]\n", .{ c.tokens_before, c.tokens_after, c.summarized_messages })
                        else
                            try std.fmt.bufPrint(&msg, "\n[compacted: {d} tokens before compaction]\n", .{c.tokens_before});
                        try self.errSegment(line, "", "");
                    }
                    self.refreshCachedStats();
                },
                .settled => {
                    if (!self.in_goal) {
                        self.status_mutex.lockUncancelable(self.io);
                        self.active_turn = false;
                        self.status_mutex.unlock(self.io);
                        if (self.mode == .json) try self.json(.{ .type = "agent_settled" });
                        if (self.mode == .interactive) self.reportHerdrState("idle") catch {};
                    }
                },
            },
        }
    }

    pub fn writeDiffPreview(self: *CliAdapter, diff: []const u8, id: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (writer.write_tool_diff) |write| return write(writer.context, diff, id);
            }
            const expanded = self.isExpanded();
            const preview = try tui.components.diff_view.formatPreview(
                self.allocator,
                self.tui_theme,
                diff,
                tui.terminal.terminalColumns(.stdout()) -| 1,
                if (expanded) 20 else tui.components.diff_view.compact_rows,
                expanded,
            );
            defer self.allocator.free(preview);
            try self.toolSegment(preview, id);
        } else {
            var lines = std.mem.splitScalar(u8, diff, '\n');
            for (0..40) |_| {
                const line = lines.next() orelse return;
                try self.errSegment("", line, "\n");
            }
            if (lines.next() != null) try self.errSegment("… diff preview limit reached\n", "", "");
        }
    }

    pub fn copySelectionErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.copySelectionWithRunner(@import("clipboard").spawnRunner, text);
    }

    pub fn copySelectionWithRunner(self: *CliAdapter, runner: @import("clipboard").Runner, text: []const u8) anyerror!void {
        const h = self.harness orelse return error.SessionUnavailable;
        const clipboard = @import("clipboard");
        const command = clipboard.systemCommandFromEnv(clipboard.nativePlatform(), clipboard.Env.fromProcess(h.environ)) orelse return error.ClipboardUnavailable;
        clipboard.validatePayload(text) catch return error.InvalidClipboardPayload;
        const process_authorization = try h.authorize(.process_exec, .system, .command, null);
        if (!process_authorization.result.allowed()) return error.CapabilityDenied;
        const clipboard_authorization = try h.authorize(.clipboard_write, .system, .request, process_authorization.event_id);
        if (!clipboard_authorization.result.allowed()) return error.CapabilityDenied;
        const result = clipboard.copyWithRunner(self.io, runner, command, text, .{});
        const outcome: zpi.security.Outcome = if (result) |_| .allowed else |err| if (err == error.Timeout) .unknown else .failed;
        try h.auditOutcome(outcome, process_authorization);
        try h.auditOutcome(outcome, clipboard_authorization);
        return result catch |err| switch (err) {
            error.Unavailable => error.ClipboardUnavailable,
            error.Failed => error.ClipboardFailed,
            error.Timeout => error.ClipboardTimeout,
            error.InvalidPayload => error.InvalidClipboardPayload,
        };
    }

    pub fn copyLastReplyErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return error.SessionUnavailable;
        const text = try latestAssistantText(self.allocator, &h.store);
        defer self.allocator.free(text);
        return copySelectionErased(context, text);
    }

    pub fn json(self: *CliAdapter, value: anytype) !void {
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        defer self.allocator.free(encoded);
        try std.Io.File.stdout().writeStreamingAll(self.io, encoded);
        try std.Io.File.stdout().writeStreamingAll(self.io, "\n");
    }
};
