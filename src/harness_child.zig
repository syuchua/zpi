//! Subagent child execution engine and in-memory child compactor for Harness.
const std = @import("std");
const zpi = @import("zpi");
const config = @import("config");
const agent = zpi.agent;
const subagent = @import("subagent.zig");
const worktree = @import("worktree");

pub const ChildCompactor = struct {
    allocator: std.mem.Allocator,
    child: *agent.Agent,
    defs: []const zpi.model.ToolDefinition,
    context_window: u32,
    settings: zpi.compaction.Settings,

    pub fn beforeTurn(context: *anyopaque) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.context_window == 0 or !self.settings.enabled) return;
        if (!try zpi.compaction.shouldCompact(self.allocator, self.child.messages.items, self.defs, self.context_window, self.settings)) return;
        _ = try self.compactInMemory();
    }

    pub fn recoverOverflow(context: *anyopaque) anyerror!bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.compactInMemory();
    }

    fn compactInMemory(self: *@This()) !bool {
        const msgs = self.child.messages.items;
        var first_non_sys: usize = 0;
        while (first_non_sys < msgs.len and msgs[first_non_sys].role == .system) : (first_non_sys += 1) {}
        if (msgs.len <= first_non_sys + 4) return false;
        const target = first_non_sys + 1 + (msgs.len - first_non_sys - 1) / 2;
        var cut = target;
        while (cut < msgs.len and msgs[cut].role == .tool_result) : (cut += 1) {}
        if (cut <= first_non_sys + 1 or cut >= msgs.len) return false;

        const dropped = cut - (first_non_sys + 1);
        const summary = try std.fmt.allocPrint(
            self.allocator,
            "[Subagent auto-compaction: summarized {d} earlier intermediate messages to stay within context window. Continue from the remaining recent results.]",
            .{dropped},
        );
        var kept: std.ArrayList(zpi.model.Message) = .empty;
        defer kept.deinit(self.allocator);
        for (msgs[0 .. first_non_sys + 1]) |m| try kept.append(self.allocator, m);
        try kept.append(self.allocator, .{ .role = .user, .content = &.{.{ .text = summary }} });
        for (msgs[cut..]) |m| try kept.append(self.allocator, m);
        self.child.messages.clearRetainingCapacity();
        for (kept.items) |m| try self.child.append(m);
        return true;
    }
};

pub fn runChild(
    self: anytype,
    ctx: agent.ToolContext,
    request: subagent.Request,
    sink: agent.Sink,
    loadStoredMessagesFn: anytype,
) anyerror!subagent.ChildOutput {
    var active_wt: ?worktree.Worktree = null;
    var child_cwd = ctx.cwd;
    var extra_reads_storage: [1][]const u8 = undefined;
    var extra_reads: []const []const u8 = &.{};

    const want_worktree = switch (self.subagent_isolation) {
        .worktree => true,
        .shared => request.isolation == .worktree,
        .auto => request.isolation == .worktree or (request.isolation == .inherit and request.parallel_count > 1),
    };
    const require_worktree = self.subagent_isolation == .worktree or request.isolation == .worktree;

    if (want_worktree) {
        self.worktree_mutex.lockUncancelable(ctx.io);
        defer self.worktree_mutex.unlock(ctx.io);
        const repo_opt: ?worktree.RepoInfo = worktree.verifyGitRepo(ctx.allocator, ctx.io, ctx.cwd) catch |err| blk: {
            if (require_worktree) return err;
            break :blk null;
        };
        if (repo_opt) |repo| {
            const wt_base = try std.fs.path.join(ctx.allocator, &.{ self.tool_set.temp_dir, "zpi-worktrees" });
            const wt = try worktree.create(ctx.allocator, ctx.io, repo, wt_base, request.name);
            active_wt = wt;
            child_cwd = wt.path;
            extra_reads_storage[0] = wt.git_common_dir;
            extra_reads = extra_reads_storage[0..1];
        }
    }
    var wt_cleaned = false;
    defer if (active_wt) |wt| {
        if (!wt_cleaned) {
            self.worktree_mutex.lockUncancelable(ctx.io);
            defer self.worktree_mutex.unlock(ctx.io);
            worktree.remove(ctx.allocator, ctx.io, wt);
        }
    };

    var child_sandbox = self.sandbox;
    child_sandbox.workspace = zpi.sandbox.canonicalizePath(ctx.allocator, ctx.io, child_cwd, child_cwd, false) catch child_cwd;
    if (extra_reads.len > 0) {
        var merged: std.ArrayList([]const u8) = .empty;
        for (self.sandbox.extra_read_paths) |p| try merged.append(ctx.allocator, p);
        for (extra_reads) |p| try merged.append(ctx.allocator, p);
        child_sandbox.extra_read_paths = merged.items;
    }
    var tools = try zpi.tools.ToolSet.initWithOptions(ctx.allocator, .{
        .temp_dir = self.tool_set.temp_dir,
        .allow_loopback_web_fetch = self.tool_set.web_fetch_store.allow_loopback,
        .web_search_config = self.tool_set.web_search_config,
        .cwd = child_cwd,
        .sandbox = child_sandbox,
    });
    defer tools.deinit();
    var enabled: std.ArrayList(agent.Tool) = .empty;
    defer enabled.deinit(ctx.allocator);
    const tool_filter = request.toolFilter();
    for (tools.tools) |tool| {
        if (request.read_only and !subagent.isReadOnlyTool(tool.definition.name)) continue;
        if (tool_filter) |allowed| {
            var listed = false;
            for (allowed) |name| {
                if (std.mem.eql(u8, name, tool.definition.name)) {
                    listed = true;
                    break;
                }
            }
            if (!listed) continue;
        }
        for (self.all_enabled_tools) |parent_tool| {
            if (parent_tool.execute == tool.execute and std.mem.eql(u8, parent_tool.definition.name, tool.definition.name)) {
                try enabled.append(ctx.allocator, tool);
                break;
            }
        }
    }
    if (!request.read_only and (request.include_mcp or request.include_skills)) {
        for (self.all_enabled_tools) |parent_tool| {
            const is_mcp = parent_tool.source == .mcp;
            const is_skill = std.mem.startsWith(u8, parent_tool.definition.name, "skill__");
            if (!((is_mcp and request.include_mcp) or (is_skill and request.include_skills))) continue;
            if (tool_filter) |allowed| {
                var listed = false;
                for (allowed) |name| {
                    if (std.mem.eql(u8, name, parent_tool.definition.name)) {
                        listed = true;
                        break;
                    }
                }
                if (!listed) continue;
            }
            try enabled.append(ctx.allocator, parent_tool);
        }
    }

    const child_selection: config.Selection = if (request.model) |req_model| blk: {
        break :blk config.load(ctx.allocator, ctx.io, self.environ, .{
            .model = req_model,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
            .default_provider = self.selection.provider,
        }) catch return error.InvalidSubagentModel;
    } else self.selection;
    const child_thinking: zpi.model.ThinkingLevel = request.thinking_level orelse
        (if (request.model != null) child_selection.thinking_suffix else null) orelse
        self.thinking_level;

    var chat = self.openai_client;
    var responses = self.responses_client;
    var anthropic = self.anthropic_client;
    var gemini = self.gemini_client;
    if (request.model != null or request.thinking_level != null) {
        chat.config.endpoint = child_selection.endpoint;
        chat.config.model_id = child_selection.model;
        chat.config.api_key = child_selection.api_key;
        chat.config.headers = child_selection.headers;
        chat.config.max_tokens = child_selection.max_tokens;
        chat.config.context_window = child_selection.context_window;
        chat.config.thinking_level = child_thinking;
        chat.config.compat = child_selection.openai_compat;

        responses.config.endpoint = child_selection.endpoint;
        responses.config.model_id = child_selection.model;
        responses.config.api_key = child_selection.api_key;
        responses.config.headers = child_selection.headers;
        responses.config.max_tokens = child_selection.max_tokens;
        responses.config.context_window = child_selection.context_window;
        responses.config.thinking_level = child_thinking;
        responses.config.codex_backend = std.mem.eql(u8, child_selection.provider, "openai-codex");

        anthropic.config.endpoint = child_selection.endpoint;
        anthropic.config.model_id = child_selection.model;
        anthropic.config.api_key = child_selection.api_key;
        anthropic.config.use_oauth_bearer = child_selection.use_oauth_bearer;
        anthropic.config.headers = child_selection.headers;
        anthropic.config.max_tokens = child_selection.max_tokens;
        anthropic.config.context_window = child_selection.context_window;
        anthropic.config.thinking_level = child_thinking;

        gemini.config.endpoint = child_selection.endpoint;
        gemini.config.model_id = child_selection.model;
        gemini.config.api_key = child_selection.api_key;
        gemini.config.use_oauth_bearer = child_selection.use_oauth_bearer;
        gemini.config.headers = child_selection.headers;
        gemini.config.max_tokens = child_selection.max_tokens;
        gemini.config.context_window = child_selection.context_window;
        gemini.config.thinking_level = child_thinking;
    }
    chat.cancel = ctx.cancel;
    responses.cancel = ctx.cancel;
    anthropic.cancel = ctx.cancel;
    gemini.cancel = ctx.cancel;
    const provider = switch (child_selection.api) {
        .openai_completions => chat.provider(),
        .openai_responses => responses.provider(),
        .anthropic_messages => anthropic.provider(),
        .gemini_generate_content => gemini.provider(),
    };
    var child = agent.Agent.init(ctx.allocator, ctx.io, provider, enabled.items, child_cwd);
    defer child.deinit();
    const child_defs = try ctx.allocator.alloc(zpi.model.ToolDefinition, enabled.items.len);
    for (enabled.items, child_defs) |tool, *dst| dst.* = tool.definition;
    var child_compactor: ChildCompactor = .{
        .allocator = ctx.allocator,
        .child = &child,
        .defs = child_defs,
        .context_window = child_selection.context_window,
        .settings = self.compaction_settings,
    };
    child.compaction_hook = .{
        .context = &child_compactor,
        .before_turn = ChildCompactor.beforeTurn,
        .recover_overflow = ChildCompactor.recoverOverflow,
    };
    self.configureSecurity(&child);
    if (active_wt) |wt| child.policy_root_override = wt.repo_root;
    child.cancel = ctx.cancel;
    child.retry = self.runtime.retry;
    child.observation_masking = self.runtime.observation_masking;
    child.max_turns = request.max_turns;
    var child_store: ?zpi.session.Store = null;
    defer if (child_store) |*cs| cs.deinit();
    var persisted_session_id: ?[]const u8 = null;
    var resumed_child = false;

    if (request.persist_session or request.session_id != null) {
        const sid = if (request.session_id) |s|
            try ctx.allocator.dupe(u8, s)
        else blk: {
            const seq = self.subagent_session_seq.fetchAdd(1, .monotonic);
            break :blk try std.fmt.allocPrint(ctx.allocator, "sa_sess_{d}", .{seq});
        };
        persisted_session_id = sid;
        const base_dir: []const u8 = if (self.store.file_path) |sp|
            std.fs.path.dirname(sp) orelse self.tool_set.temp_dir
        else
            self.tool_set.temp_dir;
        const sa_dir = try std.fs.path.join(ctx.allocator, &.{ base_dir, "subagents" });
        std.Io.Dir.cwd().createDirPath(ctx.io, sa_dir) catch {};
        const fname = try std.fmt.allocPrint(ctx.allocator, "{s}.jsonl", .{sid});
        const child_path = try std.fs.path.join(ctx.allocator, &.{ sa_dir, fname });
        var cs = zpi.session.Store.openForWorkspace(ctx.allocator, ctx.io, child_path, child_cwd) catch |err| switch (err) {
            error.FileNotFound => try zpi.session.Store.create(ctx.allocator, ctx.io, child_path, child_cwd),
            else => return err,
        };
        if (cs.entries.items.len > 0) {
            const prior = try cs.projectedActivePath(ctx.allocator);
            defer ctx.allocator.free(prior);
            try loadStoredMessagesFn(&child, prior);
            resumed_child = true;
        }
        child_store = cs;
    }

    if (!resumed_child) {
        for (self.runtime.messages.items) |message| {
            if (message.role == .system) {
                try child.append(message);
                if (child_store) |*cs| _ = try cs.appendMessage(message);
            }
        }
        if (request.system_prompt) |extra_sys| {
            const sys_msg: zpi.model.Message = .{ .role = .system, .content = &.{.{ .text = extra_sys }} };
            try child.append(sys_msg);
            if (child_store) |*cs| _ = try cs.appendMessage(sys_msg);
        }
    }
    const child_prompt: []const u8 = if (request.context) |handoff|
        try ctx.allocator.print("Context:\n{s}\n\nTask:\n{s}", .{ handoff, request.task })
    else
        request.task;

    const ChildSinkBridge = struct {
        inner: agent.Sink,
        store: ?*zpi.session.Store,
        fn emit(raw: *anyopaque, event: agent.Event) anyerror!void {
            const bridge: *@This() = @ptrCast(@alignCast(raw));
            if (event == .message_appended) {
                if (bridge.store) |cs| _ = try cs.appendMessage(event.message_appended);
            }
            try bridge.inner.emit(bridge.inner.context, event);
        }
    };
    var bridge: ChildSinkBridge = .{
        .inner = sink,
        .store = if (child_store != null) &child_store.? else null,
    };
    try child.prompt(child_prompt, .{ .context = &bridge, .emit = ChildSinkBridge.emit });
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ctx.allocator);
    var idx = child.messages.items.len;
    while (idx > 0) {
        idx -= 1;
        const msg = child.messages.items[idx];
        if (msg.role != .assistant) continue;
        for (msg.content) |part| switch (part) {
            .text => |value| try text.appendSlice(ctx.allocator, value),
            else => {},
        };
        if (text.items.len > 0) break;
    }

    var wt_info: ?subagent.WorktreeInfo = null;
    if (active_wt) |wt| {
        self.worktree_mutex.lockUncancelable(ctx.io);
        defer self.worktree_mutex.unlock(ctx.io);
        const summary = try worktree.inspect(ctx.allocator, ctx.io, wt, request.keep_worktree);
        wt_info = .{
            .isolated = summary.isolated,
            .head = summary.head,
            .changedFiles = summary.changed_files,
            .diff = summary.diff,
            .diffTruncated = summary.diff_truncated,
            .preserved = summary.preserved,
            .path = summary.path,
        };
        if (!request.keep_worktree) {
            worktree.remove(ctx.allocator, ctx.io, wt);
        }
        wt_cleaned = true;
    }
    const model_label = if (request.model != null)
        try ctx.allocator.print("{s}/{s}", .{ child_selection.provider, child_selection.model })
    else
        null;
    return .{
        .text = try ctx.allocator.dupe(u8, text.items),
        .worktree = wt_info,
        .model = model_label,
        .session_id = persisted_session_id,
    };
}
