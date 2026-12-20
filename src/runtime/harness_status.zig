//! Status and job/plugin/MCP formatting helpers for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const subagent = @import("subagent.zig");

pub fn formatPluginsStatusAlloc(self: anytype, a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (self.plugin_count == 0 and self.native_plugin_names.len == 0) {
        return a.dupe(u8, "No plugins loaded. Install official Zig plugins with `zpi plugin install syuchua/zpi-plugins/plugins/<lsp|memory|render>`.");
    }
    try out.print(a, "Loaded plugins ({d}):\n", .{self.plugin_count + self.native_plugin_names.len});
    for (self.plugin_workers[0..self.plugin_count]) |*worker| {
        const state: []const u8 = if (worker.faulted) "faulted" else if (worker.started) "active" else "lazy";
        const runtime_lbl: []const u8 = if (worker.lazy_config) |cfg| @tagName(cfg.manifest.runtime) else "worker";
        var tool_count: usize = 0;
        const prefix = try std.fmt.allocPrint(a, "zpi_{s}__", .{worker.id});
        defer a.free(prefix);
        for (self.all_enabled_tools) |t| {
            if (std.mem.startsWith(u8, t.definition.name, prefix)) tool_count += 1;
        }
        var cmd_count: usize = 0;
        for (self.plugin_commands.items) |cmd| {
            if (cmd.worker == worker) cmd_count += 1;
        }
        try out.print(a, "  • {s}  [{s}, {s}]  {d} tool(s), {d} command(s)", .{
            worker.id,
            state,
            runtime_lbl,
            tool_count,
            cmd_count,
        });
        var hooks_buf: std.ArrayList([]const u8) = .empty;
        defer hooks_buf.deinit(a);
        if (worker.hooks.session_open) try hooks_buf.append(a, "session_open");
        if (worker.hooks.tool_result) try hooks_buf.append(a, "tool_result");
        if (worker.hooks.context_snippet) try hooks_buf.append(a, "context_snippet");
        if (worker.hooks.render_block) try hooks_buf.append(a, "render_block");
        if (worker.hooks.turn_end) try hooks_buf.append(a, "turn_end");
        if (hooks_buf.items.len > 0) {
            try out.appendSlice(a, "  hooks=");
            for (hooks_buf.items, 0..) |hk, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, hk);
            }
        }
        try out.append(a, '\n');
    }
    for (self.native_plugin_names) |pname| {
        try out.print(a, "  • {s}  [native]\n", .{pname});
    }
    if (self.plugin_commands.items.len > 0) {
        try out.appendSlice(a, "Commands: ");
        for (self.plugin_commands.items, 0..) |cmd, i| {
            if (i > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, cmd.name);
        }
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

pub fn formatMcpStatusAlloc(self: anytype, a: std.mem.Allocator, probe: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (self.mcp_started == 0) {
        return a.dupe(u8, "No MCP servers connected. Configure servers with `zpi mcp add ...` or `--mcp`.");
    }
    try out.print(a, "MCP servers ({d}):\n", .{self.mcp_started});
    for (self.mcp_clients[0..self.mcp_started], 0..) |*client, idx| {
        const name = if (idx < self.mcp_server_names.len) self.mcp_server_names[idx] else "mcp";
        var tool_count: usize = 0;
        const prefix = try std.fmt.allocPrint(a, "mcp__{s}__", .{name});
        defer a.free(prefix);
        for (self.all_enabled_tools) |t| {
            if (std.mem.startsWith(u8, t.definition.name, prefix)) tool_count += 1;
        }
        const state: []const u8 = if (client.ready) "connected" else "disconnected";
        try out.print(a, "  • {s}  [{s}, {s}]  {d} tool(s)", .{ name, state, client.transport.label(), tool_count });
        if (client.supportsResources()) try out.appendSlice(a, " · resources");
        if (client.supportsPrompts()) try out.appendSlice(a, " · prompts");
        if (probe) {
            const t0 = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            if (client.listTools()) |reply| {
                reply.deinit();
                const dt = @max(@as(i64, 0), std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - t0);
                try out.print(a, "  (probe ok · {d}ms)", .{dt});
            } else |err| {
                try out.print(a, "  (probe failed: {s})", .{@errorName(err)});
            }
        }
        try out.append(a, '\n');
    }
    if (!probe) try out.appendSlice(a, "Tip: run `/mcp ping` to probe live server responsiveness.\n");
    return out.toOwnedSlice(a);
}

pub fn runJobsCommand(self: anytype, a: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
    const arg = std.mem.trim(u8, raw_arg, " \t\r\n");
    if (arg.len == 0 or std.mem.eql(u8, arg, "list")) {
        return formatAllJobsAlloc(self, a);
    }
    if (std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
        return a.dupe(u8,
            \\Usage:
            \\  /jobs                  List shell background tasks and async subagents
            \\  /jobs <id>             Inspect a specific task or subagent by ID
            \\  /jobs run <cmd>        Start a shell command in the background
            \\  /jobs logs <id> [N]    Show last N lines (default 40) of task logs or subagent output
            \\  /jobs kill <id|all>    Stop a running task/subagent or all running jobs
            \\  /jobs clear            Remove finished task and subagent entries
        );
    }
    if (std.mem.eql(u8, arg, "clear")) {
        const bg_cleared = if (self.tool_set.bg_manager) |mgr| mgr.clearFinished() else 0;
        const sa_cleared = self.subagent_manager.clearFinished(self.gpa, self.io);
        return std.fmt.allocPrint(a, "Cleared {d} finished job(s) ({d} shell, {d} subagent).", .{ bg_cleared + sa_cleared, bg_cleared, sa_cleared });
    }
    if (std.mem.startsWith(u8, arg, "run ")) {
        const cmd = std.mem.trim(u8, arg["run ".len..], " \t\r\n");
        if (cmd.len == 0) return a.dupe(u8, "Usage: /jobs run <command>");
        if (self.plan_mode) return a.dupe(u8, "Cannot start background shell command while Plan Mode is active (run `/plan off` first).");
        const mgr = self.tool_set.bg_manager orelse return a.dupe(u8, "Background tasks unavailable.");
        const first_nl = std.mem.indexOfScalar(u8, cmd, '\n') orelse cmd.len;
        const task_name = cmd[0..@min(first_nl, 64)];
        const task = mgr.startTask(self.cwd, task_name, cmd, null, zpi.bg_tasks.default_timeout_seconds, true, true) catch |err| {
            return std.fmt.allocPrint(a, "Failed to start background job: {s}", .{@errorName(err)});
        };
        return std.fmt.allocPrint(a, "Started background job {s} ({s})\n  output={s}", .{ task.id, task.name, task.output_path });
    }
    if (std.mem.eql(u8, arg, "run")) {
        return a.dupe(u8, "Usage: /jobs run <command>");
    }
    if (std.mem.startsWith(u8, arg, "logs ")) {
        const rest = std.mem.trim(u8, arg["logs ".len..], " \t");
        if (rest.len == 0) return a.dupe(u8, "Usage: /jobs logs <id> [lines]");
        var tok_it = std.mem.tokenizeAny(u8, rest, " \t");
        const id = tok_it.next() orelse return a.dupe(u8, "Usage: /jobs logs <id> [lines]");
        const line_limit: usize = if (tok_it.next()) |n_str|
            @min(@max(std.fmt.parseInt(usize, n_str, 10) catch 40, 1), 500)
        else
            40;
        if (self.tool_set.bg_manager) |mgr| {
            if (mgr.readLogsAlloc(a, id, true, zpi.bg_tasks.default_logs_read_bytes)) |raw_logs| {
                defer a.free(raw_logs);
                return tailLinesAlloc(a, raw_logs, line_limit);
            } else |err| switch (err) {
                error.UnknownTaskId => {},
                error.AmbiguousTaskId => return a.dupe(u8, "Ambiguous task ID prefix; specify more characters."),
                else => return std.fmt.allocPrint(a, "Failed to read logs for {s}: {s}", .{ id, @errorName(err) }),
            }
        }
        if (self.subagent_manager.formatOutputText(a, self.io, id)) |sa_out| {
            defer a.free(sa_out);
            return tailLinesAlloc(a, sa_out, line_limit);
        } else |_| {}
        return std.fmt.allocPrint(a, "Unknown job ID: {s}", .{id});
    }
    if (std.mem.eql(u8, arg, "logs")) {
        return a.dupe(u8, "Usage: /jobs logs <id> [lines]");
    }
    if (std.mem.startsWith(u8, arg, "kill ")) {
        const target = std.mem.trim(u8, arg["kill ".len..], " \t");
        if (target.len == 0) return a.dupe(u8, "Usage: /jobs kill <id|all>");
        if (std.mem.eql(u8, target, "all")) {
            const bg_k = if (self.tool_set.bg_manager) |mgr| mgr.killAll() else 0;
            const sa_k = self.subagent_manager.cancelAll(self.io);
            return std.fmt.allocPrint(a, "Requested stop for {d} running job(s) ({d} shell, {d} subagent).", .{ bg_k + sa_k, bg_k, sa_k });
        }
        if (self.tool_set.bg_manager) |mgr| {
            if (mgr.killTask(target)) |killed_id| {
                return std.fmt.allocPrint(a, "Sent SIGTERM to background job {s}.", .{killed_id});
            } else |err| switch (err) {
                error.UnknownTaskId => {},
                error.TaskAlreadyFinished => return std.fmt.allocPrint(a, "Background job {s} is already finished.", .{target}),
                error.AmbiguousTaskId => return a.dupe(u8, "Ambiguous task ID prefix; specify more characters."),
            }
        }
        if (self.subagent_manager.cancelJob(a, self.io, target)) |canceled_json| {
            defer a.free(canceled_json);
            return std.fmt.allocPrint(a, "Requested cancel for async subagent {s}.", .{target});
        } else |_| {}
        return std.fmt.allocPrint(a, "Unknown job ID: {s}", .{target});
    }
    if (std.mem.eql(u8, arg, "kill")) {
        return a.dupe(u8, "Usage: /jobs kill <id|all>");
    }
    // Single job ID lookup across both shell tasks and async subagents
    if (self.tool_set.bg_manager) |mgr| {
        if (mgr.formatStatusAlloc(a, arg)) |txt| return txt else |err| switch (err) {
            error.UnknownTaskId => {},
            error.AmbiguousTaskId => return a.dupe(u8, "Ambiguous task ID prefix; specify more characters."),
            else => return err,
        }
    }
    if (self.subagent_manager.formatStatus(a, self.io, arg)) |txt| return txt else |_| {}
    return std.fmt.allocPrint(a, "Unknown job or subcommand: {s} (try `/jobs help`)", .{arg});
}

pub fn formatAllJobsAlloc(self: anytype, a: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const bg_text = try self.bgStatusText(a, null);
    defer a.free(bg_text);
    const has_bg = !std.mem.eql(u8, bg_text, "No background tasks.") and !std.mem.eql(u8, bg_text, "Background tasks unavailable.");
    const sa_snaps = try self.subagent_manager.listSnapshotsAlloc(self.io, a);
    defer subagent.AsyncManager.freeSnapshots(a, sa_snaps);

    if (!has_bg and sa_snaps.len == 0) {
        return a.dupe(u8, "No background jobs. Use `/jobs run <cmd>` or press Ctrl-B during a bash command.");
    }
    if (has_bg) {
        try out.appendSlice(a, "Shell background jobs:\n");
        try out.appendSlice(a, bg_text);
    }
    if (sa_snaps.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, "Async subagents:\n");
        for (sa_snaps, 0..) |snap, idx| {
            if (idx > 0) try out.append(a, '\n');
            try out.print(a, "{s}  {s}  [{s}]  {d}t/{d} tools  {d}ms", .{
                snap.id,
                snap.name,
                snap.status,
                snap.turns,
                snap.toolCalls,
                snap.durationMs,
            });
        }
    }
    try out.appendSlice(a, "\n\nSubcommands: /jobs run <cmd> · /jobs logs <id> [N] · /jobs kill <id|all> · /jobs clear");
    return out.toOwnedSlice(a);
}

pub fn tailLinesAlloc(a: std.mem.Allocator, text: []const u8, max_lines: usize) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return a.dupe(u8, "(no output yet)");
    var count: usize = 1;
    var pos = trimmed.len;
    while (pos > 0) {
        pos -= 1;
        if (trimmed[pos] == '\n') {
            if (count >= max_lines) return a.dupe(u8, trimmed[pos + 1 ..]);
            count += 1;
        }
    }
    return a.dupe(u8, trimmed);
}
