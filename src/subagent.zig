//! Bounded native delegation. Each worker owns its Agent, clients and arena.
//! Parent callbacks are serialized because their allocator and TUI are shared.
const std = @import("std");
const agent = @import("zpi").agent;

pub const max_tasks = 8;
pub const max_output_bytes = 8 * 1024;
const max_stream_bytes = 128 * 1024;
const max_progress_bytes = 48 * 1024;
const max_tool_filters = 16;
const max_system_prompt_bytes = 32 * 1024;
const max_context_bytes = 32 * 1024;
const max_model_bytes = 160;
const default_max_turns = 16;
const max_allowed_turns = 64;

pub const Isolation = enum { inherit, shared, worktree };

pub const Usage = struct {
    inputTokens: u64 = 0,
    outputTokens: u64 = 0,
    cacheReadTokens: u64 = 0,
    cacheWriteTokens: u64 = 0,
    totalTokens: u64 = 0,
};

pub const WorktreeInfo = struct {
    isolated: bool = true,
    head: []const u8,
    changedFiles: []const []const u8,
    diff: []const u8 = "",
    diffTruncated: bool = false,
    preserved: bool = false,
    path: ?[]const u8 = null,
};

pub const ChildOutput = struct {
    text: []const u8,
    worktree: ?WorktreeInfo = null,
    model: ?[]const u8 = null,
};

pub const Request = struct {
    name: []const u8,
    task: []const u8,
    max_turns: usize = default_max_turns,
    isolation: Isolation = .inherit,
    keep_worktree: bool = false,
    parallel_count: usize = 1,
    read_only: bool = false,
    has_tools_filter: bool = false,
    tools_buf: [max_tool_filters][]const u8 = undefined,
    tools_len: usize = 0,
    model: ?[]const u8 = null,
    thinking_level: ?agent.model.ThinkingLevel = null,
    system_prompt: ?[]const u8 = null,
    context: ?[]const u8 = null,

    pub fn toolFilter(self: *const Request) ?[]const []const u8 {
        if (!self.has_tools_filter) return null;
        return self.tools_buf[0..self.tools_len];
    }
};

pub const Context = struct {
    parent: *anyopaque,
    run_child: *const fn (*anyopaque, agent.ToolContext, Request, agent.Sink) anyerror!ChildOutput,
    record_usage: ?*const fn (*anyopaque, Usage, usize) void = null,
    fail_stop: bool = false,
};

pub fn definition(a: std.mem.Allocator, context: *Context) !agent.Tool {
    const schema =
        \\{"type":"object","properties":{"task":{"type":"string","description":"Self-contained task for one child"},"name":{"type":"string"},"tasks":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"name":{"type":"string"},"task":{"type":"string"},"isolation":{"type":"string","enum":["shared","worktree"]},"keepWorktree":{"type":"boolean"},"readOnly":{"type":"boolean"},"tools":{"type":"array","maxItems":16,"items":{"type":"string"}},"model":{"type":"string"},"thinkingLevel":{"type":"string","enum":["off","minimal","low","medium","high","xhigh","max"]},"systemPrompt":{"type":"string"},"context":{"type":"string"},"maxTurns":{"type":"integer","minimum":1,"maximum":64}},"required":["task"],"additionalProperties":false}},"isolation":{"type":"string","enum":["shared","worktree"]},"keepWorktree":{"type":"boolean"},"readOnly":{"type":"boolean","description":"Restrict child(ren) to read-only native tools (read/grep/find/ls/web)"},"tools":{"type":"array","maxItems":16,"items":{"type":"string"},"description":"Subset of parent-enabled native tools exposed to child(ren)"},"model":{"type":"string","description":"Optional model override (provider/id or id) for child(ren)"},"thinkingLevel":{"type":"string","enum":["off","minimal","low","medium","high","xhigh","max"],"description":"Optional thinking level override for child(ren)"},"systemPrompt":{"type":"string","description":"Optional role or instructions appended to child system prompt"},"context":{"type":"string","description":"Optional handoff context prepended to child task"},"timeoutSeconds":{"type":"integer","minimum":1,"maximum":3600},"maxTurns":{"type":"integer","minimum":1,"maximum":64}},"additionalProperties":false}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, schema, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .builtin = true,
        .capability = .process_exec,
        .context = context,
        .definition = .{
            .name = "subagent",
            .description = "Run a self-contained task, or up to 8 independent tasks concurrently, in native child agents. Children inherit current model and system instructions by default, start fresh in-memory conversations, and use eligible parent-enabled native tools. Supports per-child or batch readOnly mode, tool subset filtering (tools), model/thinkingLevel overrides, custom systemPrompt/context, per-task maxTurns, and detached git worktree isolation (isolation=\"worktree\" or --subagent-isolation worktree) returning changedFiles and unified diff (including newly created files) without modifying the parent working tree. By default (isolation=\"shared\") children share the parent working directory and process permissions. Provide task or tasks. Returns bounded named results with turns, toolCalls, durationMs, usage, and live progress. timeoutSeconds applies to the whole batch.",
            .parameters = parsed.value,
        },
        .execute = execute,
    };
}

const Result = struct {
    name: []const u8,
    status: enum { completed, failed } = .failed,
    text: []const u8 = "",
    error_code: ?[]const u8 = null,
    truncated: bool = false,
    model: ?[]const u8 = null,
    turns: usize = 0,
    toolCalls: usize = 0,
    durationMs: u64 = 0,
    usage: ?Usage = null,
    worktree: ?WorktreeInfo = null,
};

const Summary = struct {
    completed: usize = 0,
    failed: usize = 0,
    total: usize = 0,
};

const Worker = struct {
    batch: *Batch,
    request: Request,
    cancel: *agent.model.Interrupt,
    arena: std.heap.ArenaAllocator,
    result: Result,
    output: [max_output_bytes]u8 = undefined,
    streamed: usize = 0,
    fail_stop_err: ?anyerror = null,
    turns: usize = 0,
    tool_calls: usize = 0,
    committed_usage: Usage = .{},
    req_usage: Usage = .{},
    has_usage: bool = false,

    fn commitRequestUsage(self: *Worker) void {
        if (self.req_usage.totalTokens == 0 and self.req_usage.inputTokens == 0 and self.req_usage.outputTokens == 0) return;
        self.committed_usage.inputTokens +|= self.req_usage.inputTokens;
        self.committed_usage.outputTokens +|= self.req_usage.outputTokens;
        self.committed_usage.cacheReadTokens +|= self.req_usage.cacheReadTokens;
        self.committed_usage.cacheWriteTokens +|= self.req_usage.cacheWriteTokens;
        const req_total = if (self.req_usage.totalTokens > 0)
            self.req_usage.totalTokens
        else
            self.req_usage.inputTokens +| self.req_usage.outputTokens;
        self.committed_usage.totalTokens +|= req_total;
        self.req_usage = .{};
        self.has_usage = true;
    }

    fn finalizeTelemetry(self: *Worker, started_ms: i64) void {
        self.commitRequestUsage();
        const now_ms = std.Io.Timestamp.now(self.batch.ctx.io, .awake).toMilliseconds();
        self.result.durationMs = if (now_ms > started_ms) @intCast(now_ms - started_ms) else 0;
        self.result.turns = self.turns;
        self.result.toolCalls = self.tool_calls;
        if (self.has_usage and self.committed_usage.totalTokens > 0) {
            self.result.usage = self.committed_usage;
        }
        if (self.batch.context.record_usage) |rec| {
            if (self.turns > 0 or self.has_usage) {
                rec(self.batch.context.parent, self.committed_usage, self.turns);
            }
        }
    }

    fn run(self: *Worker) void {
        const started_ms = std.Io.Timestamp.now(self.batch.ctx.io, .awake).toMilliseconds();
        var ctx = self.batch.ctx;
        ctx.allocator = self.arena.allocator();
        ctx.cancel = self.cancel.cancel();
        ctx.on_update = null;
        ctx.update_context = null;
        const child_out = self.batch.context.run_child(self.batch.context.parent, ctx, self.request, .{
            .context = self,
            .emit = emit,
        }) catch |err| {
            self.finalizeTelemetry(started_ms);
            self.result.error_code = @errorName(err);
            self.batch.noteCompletion(self.request.name, false, @errorName(err), self.turns, self.result.durationMs);
            if (self.batch.context.fail_stop and (err == error.CapabilityDenied or err == error.PathOutsideWorkspace or err == error.SandboxWriteDenied)) {
                self.fail_stop_err = err;
                self.batch.stop();
            }
            return;
        };
        self.finalizeTelemetry(started_ms);
        const len = clippedLength(child_out.text, self.output.len);
        @memcpy(self.output[0..len], child_out.text[0..len]);
        self.result.text = self.output[0..len];
        self.result.truncated = len < child_out.text.len;
        self.result.model = child_out.model;
        self.result.worktree = child_out.worktree;
        self.result.status = .completed;
        self.batch.noteCompletion(self.request.name, true, null, self.turns, self.result.durationMs);
    }

    fn emit(context: *anyopaque, event: agent.Event) anyerror!void {
        const self: *Worker = @ptrCast(@alignCast(context));
        if (self.batch.cancel.isCanceled()) return error.Canceled;
        switch (event) {
            .provider => |ev| switch (ev) {
                .start => {
                    self.commitRequestUsage();
                    self.turns += 1;
                },
                .usage => |u| {
                    self.req_usage = .{
                        .inputTokens = u.input_tokens,
                        .outputTokens = u.output_tokens,
                        .cacheReadTokens = u.cache_read_tokens,
                        .cacheWriteTokens = u.cache_write_tokens,
                        .totalTokens = u.total_tokens,
                    };
                },
                .text_delta => |text| {
                    if (text.len > max_stream_bytes -| self.streamed) return error.SubagentOutputTooLarge;
                    self.streamed += text.len;
                    try self.batch.progress(self.request.name, text);
                },
                else => {},
            },
            .tool_start => |call| {
                self.tool_calls += 1;
                var summary_buf: [160]u8 = undefined;
                const summary = formatToolProgress(&summary_buf, call);
                try self.batch.progressMilestone(self.request.name, "tool", call.name, summary);
            },
            else => {},
        }
    }
};

fn formatToolProgress(buf: []u8, call: agent.model.ToolCall) []const u8 {
    const arg = extractArgHint(call);
    if (arg.len == 0) {
        return std.fmt.bufPrint(buf, "tool: {s}", .{call.name}) catch call.name;
    }
    const max_arg: usize = 80;
    const clipped = arg[0..clippedLength(arg, max_arg)];
    const suffix: []const u8 = if (clipped.len < arg.len) "..." else "";
    return std.fmt.bufPrint(buf, "tool: {s} {s}{s}", .{ call.name, clipped, suffix }) catch call.name;
}

fn extractArgHint(call: agent.model.ToolCall) []const u8 {
    if (call.arguments != .object) return "";
    const obj = call.arguments.object;
    const keys_list = if (std.mem.eql(u8, call.name, "bash"))
        &[_][]const u8{"command"}
    else if (std.mem.eql(u8, call.name, "grep") or std.mem.eql(u8, call.name, "find"))
        &[_][]const u8{ "pattern", "path" }
    else
        &[_][]const u8{ "path", "url", "query", "command", "pattern" };
    for (keys_list) |k| {
        if (obj.get(k)) |v| {
            if (v == .string) {
                const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
                if (trimmed.len > 0) {
                    const nl = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
                    return trimmed[0..nl];
                }
            }
        }
    }
    return "";
}

const Batch = struct {
    context: *Context,
    ctx: agent.ToolContext,
    cancel: agent.model.Interrupt,
    done: agent.model.Interrupt,
    child_interrupts: []agent.model.Interrupt,
    timeout_seconds: usize,
    total_count: usize,
    completed_count: usize = 0,
    timed_out: bool = false,
    monitor_error: ?anyerror = null,
    progress_error: ?anyerror = null,
    progress_mutex: std.Io.Mutex = .init,
    progress_bytes: usize = 0,

    fn progress(self: *Batch, name: []const u8, text: []const u8) !void {
        const update = self.ctx.on_update orelse return;
        self.progress_mutex.lockUncancelable(self.ctx.io);
        defer self.progress_mutex.unlock(self.ctx.io);
        if (self.progress_error) |err| return err;
        const prefix_bytes = name.len + 3;
        const remaining = max_progress_bytes - self.progress_bytes;
        if (remaining <= prefix_bytes) return;
        const len = clippedLength(text, @min(1024, remaining - prefix_bytes));
        self.progress_bytes += prefix_bytes + len;
        const message = try self.ctx.allocator.print("[{s}] {s}", .{ name, text[0..len] });
        defer self.ctx.allocator.free(message);
        update(self.ctx.update_context, .{ .text = message }) catch |err| {
            self.progress_error = err;
            self.stop();
            return err;
        };
    }

    fn progressMilestone(self: *Batch, name: []const u8, phase: []const u8, tool_name: ?[]const u8, text: []const u8) !void {
        const update = self.ctx.on_update orelse return;
        self.progress_mutex.lockUncancelable(self.ctx.io);
        defer self.progress_mutex.unlock(self.ctx.io);
        if (self.progress_error) |err| return err;
        const prefix_bytes = name.len + 3;
        const remaining = max_progress_bytes - self.progress_bytes;
        if (remaining <= prefix_bytes) return;
        const len = clippedLength(text, @min(1024, remaining - prefix_bytes));
        self.progress_bytes += prefix_bytes + len;
        const message = try self.ctx.allocator.print("[{s}] {s}", .{ name, text[0..len] });
        defer self.ctx.allocator.free(message);

        var scratch = std.heap.ArenaAllocator.init(self.ctx.allocator);
        defer scratch.deinit();
        const details_json = try std.json.Stringify.valueAlloc(scratch.allocator(), .{
            .subagentProgress = .{
                .name = name,
                .phase = phase,
                .tool = tool_name,
                .completed = self.completed_count,
                .total = self.total_count,
            },
        }, .{ .emit_null_optional_fields = false });
        const details_val = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), details_json, .{}) catch null;

        update(self.ctx.update_context, .{ .text = message, .details = details_val }) catch |err| {
            self.progress_error = err;
            self.stop();
            return err;
        };
    }

    fn noteCompletion(self: *Batch, name: []const u8, ok: bool, err_code: ?[]const u8, turns: usize, duration_ms: u64) void {
        const update = self.ctx.on_update orelse return;
        self.progress_mutex.lockUncancelable(self.ctx.io);
        defer self.progress_mutex.unlock(self.ctx.io);
        self.completed_count += 1;
        if (self.progress_error != null) return;
        var summary_buf: [160]u8 = undefined;
        const summary = if (ok) blk: {
            const tenths = duration_ms / 100;
            break :blk std.fmt.bufPrint(&summary_buf, "completed ({d} turns, {d}.{d}s)", .{ turns, tenths / 10, tenths % 10 }) catch "completed";
        } else blk: {
            break :blk std.fmt.bufPrint(&summary_buf, "failed: {s}", .{err_code orelse "Failed"}) catch "failed";
        };
        const prefix_bytes = name.len + 3;
        const remaining = max_progress_bytes - self.progress_bytes;
        if (remaining <= prefix_bytes) return;
        const len = clippedLength(summary, @min(1024, remaining - prefix_bytes));
        self.progress_bytes += prefix_bytes + len;
        const message = self.ctx.allocator.print("[{s}] {s}", .{ name, summary[0..len] }) catch return;
        defer self.ctx.allocator.free(message);

        var scratch = std.heap.ArenaAllocator.init(self.ctx.allocator);
        defer scratch.deinit();
        const details_val: ?std.json.Value = blk: {
            const details_json = std.json.Stringify.valueAlloc(scratch.allocator(), .{
                .subagentProgress = .{
                    .name = name,
                    .phase = if (ok) "completed" else "failed",
                    .completed = self.completed_count,
                    .total = self.total_count,
                },
            }, .{ .emit_null_optional_fields = false }) catch break :blk null;
            break :blk std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), details_json, .{}) catch null;
        };

        update(self.ctx.update_context, .{ .text = message, .details = details_val }) catch |err| {
            self.progress_error = err;
            self.stop();
        };
    }

    fn stop(self: *Batch) void {
        self.cancel.trigger();
        for (self.child_interrupts) |*interrupt| interrupt.trigger();
    }

    fn monitor(self: *Batch) void {
        self.watch() catch |err| {
            self.monitor_error = err;
            self.stop();
        };
    }

    fn watch(self: *Batch) !void {
        const Completion = union(enum) { done: std.Io.Cancelable!void, parent: std.Io.Cancelable!void, timer: std.Io.Cancelable!void };
        var storage: [3]Completion = undefined;
        var select = std.Io.Select(Completion).init(self.ctx.io, &storage);
        defer select.cancelDiscard();
        try select.concurrent(.done, wait, .{ self.done.cancel(), self.ctx.io });
        if (self.ctx.cancel) |parent| try select.concurrent(.parent, wait, .{ parent, self.ctx.io });
        try select.concurrent(.timer, timer, .{ self.ctx.io, self.timeout_seconds });
        switch (try select.await()) {
            .done => |result| try result,
            .parent => |result| {
                try result;
                self.stop();
            },
            .timer => |result| {
                try result;
                self.timed_out = true;
                self.stop();
            },
        }
    }
};

fn wait(cancel: agent.model.Cancel, io: std.Io) std.Io.Cancelable!void {
    try cancel.wait(io);
}

fn timer(io: std.Io, seconds: usize) std.Io.Cancelable!void {
    try io.sleep(.fromSeconds(@intCast(seconds)), .awake);
}

fn execute(raw: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    try keys(args, &.{
        "task",
        "tasks",
        "name",
        "isolation",
        "keepWorktree",
        "readOnly",
        "tools",
        "model",
        "thinkingLevel",
        "systemPrompt",
        "context",
        "timeoutSeconds",
        "maxTurns",
    });
    const default_max_turns_val = try number(args, "maxTurns", default_max_turns, max_allowed_turns);
    const timeout_seconds = try number(args, "timeoutSeconds", 300, 3600);
    const default_isolation = try parseIsolation(args);
    const default_keep_worktree = try parseBool(args, "keepWorktree", false);
    const default_read_only = try parseBool(args, "readOnly", false);
    const default_model = try parseOptionalString(args, "model", max_model_bytes, error.InvalidSubagentModel);
    const default_thinking = try parseThinkingLevel(args);
    const default_system_prompt = try parseOptionalString(args, "systemPrompt", max_system_prompt_bytes, error.InvalidSubagentTask);
    const default_context = try parseOptionalString(args, "context", max_context_bytes, error.InvalidSubagentTask);
    var default_tools_buf: [max_tool_filters][]const u8 = undefined;
    const default_tools = try parseToolList(args, &default_tools_buf);

    var requests: [max_tasks]Request = undefined;
    var count: usize = 0;
    if (args.object.get("tasks")) |tasks| {
        if (args.object.get("task") != null or args.object.get("name") != null) return error.ConflictingSubagentTasks;
        if (tasks != .array or tasks.array.items.len == 0 or tasks.array.items.len > max_tasks) return error.InvalidSubagentTasks;
        for (tasks.array.items) |item| {
            try keys(item, &.{
                "name",
                "task",
                "isolation",
                "keepWorktree",
                "readOnly",
                "tools",
                "model",
                "thinkingLevel",
                "systemPrompt",
                "context",
                "maxTurns",
            });
            const item_max_turns = try number(item, "maxTurns", default_max_turns_val, max_allowed_turns);
            var req = try request(item, item_max_turns);
            const item_iso = try parseIsolation(item);
            req.isolation = if (item_iso != .inherit) item_iso else default_isolation;
            req.keep_worktree = try parseBool(item, "keepWorktree", default_keep_worktree);
            req.read_only = try parseBool(item, "readOnly", default_read_only);
            req.model = (try parseOptionalString(item, "model", max_model_bytes, error.InvalidSubagentModel)) orelse default_model;
            req.thinking_level = (try parseThinkingLevel(item)) orelse default_thinking;
            req.system_prompt = (try parseOptionalString(item, "systemPrompt", max_system_prompt_bytes, error.InvalidSubagentTask)) orelse default_system_prompt;
            req.context = (try parseOptionalString(item, "context", max_context_bytes, error.InvalidSubagentTask)) orelse default_context;
            const item_tools = try parseToolList(item, &req.tools_buf);
            if (item_tools.present) {
                req.has_tools_filter = true;
                req.tools_len = item_tools.len;
            } else if (default_tools.present) {
                req.has_tools_filter = true;
                req.tools_len = default_tools.len;
                @memcpy(req.tools_buf[0..default_tools.len], default_tools_buf[0..default_tools.len]);
            }
            req.parallel_count = tasks.array.items.len;
            requests[count] = req;
            count += 1;
        }
    } else {
        var req = try request(args, default_max_turns_val);
        req.isolation = default_isolation;
        req.keep_worktree = default_keep_worktree;
        req.read_only = default_read_only;
        req.model = default_model;
        req.thinking_level = default_thinking;
        req.system_prompt = default_system_prompt;
        req.context = default_context;
        if (default_tools.present) {
            req.has_tools_filter = true;
            req.tools_len = default_tools.len;
            @memcpy(req.tools_buf[0..default_tools.len], default_tools_buf[0..default_tools.len]);
        }
        req.parallel_count = 1;
        requests[0] = req;
        count = 1;
    }
    if (ctx.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
    // Each child owns a wake pipe so concurrent provider waiters cannot
    // consume another child's cancellation byte.
    var child_interrupts: [max_tasks]agent.model.Interrupt = undefined;
    var initialized: usize = 0;
    defer for (child_interrupts[0..initialized]) |*interrupt| interrupt.deinit(ctx.io);
    for (child_interrupts[0..count]) |*interrupt| {
        interrupt.* = try agent.model.Interrupt.init();
        initialized += 1;
    }
    var batch: Batch = .{
        .context = context,
        .ctx = ctx,
        .cancel = try agent.model.Interrupt.init(),
        .done = undefined,
        .child_interrupts = child_interrupts[0..count],
        .timeout_seconds = timeout_seconds,
        .total_count = count,
    };
    defer batch.cancel.deinit(ctx.io);
    batch.done = try agent.model.Interrupt.init();
    defer batch.done.deinit(ctx.io);
    const watchdog = try std.Thread.spawn(.{}, Batch.monitor, .{&batch});
    var workers: [max_tasks]Worker = undefined;
    var threads: [max_tasks]std.Thread = undefined;
    var started: usize = 0;
    var joined = false;
    defer {
        if (!joined) {
            batch.stop();
            for (threads[0..started]) |thread| thread.join();
            batch.done.trigger();
            watchdog.join();
        }
        for (workers[0..started]) |*worker| worker.arena.deinit();
    }
    for (requests[0..count], 0..) |req, i| {
        workers[i] = .{
            .batch = &batch,
            .request = req,
            .cancel = &child_interrupts[i],
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            .result = .{ .name = req.name },
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
        started += 1;
    }
    for (threads[0..started]) |thread| thread.join();
    batch.done.trigger();
    watchdog.join();
    joined = true;
    if (ctx.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
    if (batch.progress_error) |err| return err;
    if (batch.monitor_error) |err| return err;
    for (workers[0..count]) |*worker| {
        if (worker.fail_stop_err) |err| return err;
    }
    var results: [max_tasks]Result = undefined;
    var failed = batch.timed_out;
    var summary: Summary = .{ .total = count };
    for (workers[0..count], results[0..count]) |*worker, *result| {
        result.* = worker.result;
        if (batch.timed_out and result.status == .failed and result.error_code != null and std.mem.eql(u8, result.error_code.?, "Canceled")) result.error_code = "SubagentTimeout";
        if (result.status == .completed) {
            summary.completed += 1;
        } else {
            summary.failed += 1;
            failed = true;
        }
    }
    const text = try std.json.Stringify.valueAlloc(ctx.allocator, .{
        .results = results[0..count],
        .summary = summary,
        .timedOut = batch.timed_out,
    }, .{ .emit_null_optional_fields = false });
    return .{ .text = text, .is_error = failed, .details = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, text, .{ .allocate = .alloc_always }) };
}

fn parseIsolation(args: std.json.Value) !Isolation {
    const val = args.object.get("isolation") orelse return .inherit;
    if (val != .string) return error.InvalidSubagentIsolation;
    if (std.mem.eql(u8, val.string, "shared")) return .shared;
    if (std.mem.eql(u8, val.string, "worktree")) return .worktree;
    return error.InvalidSubagentIsolation;
}

fn parseBool(args: std.json.Value, key: []const u8, fallback: bool) !bool {
    const val = args.object.get(key) orelse return fallback;
    if (val != .bool) return error.ExpectedBoolean;
    return val.bool;
}

fn parseOptionalString(args: std.json.Value, key: []const u8, max_len: usize, err_val: anyerror) !?[]const u8 {
    const val = args.object.get(key) orelse return null;
    if (val != .string) return err_val;
    const trimmed = std.mem.trim(u8, val.string, " \t\r\n");
    if (trimmed.len == 0 or val.string.len > max_len) return err_val;
    if (!std.unicode.utf8ValidateSlice(val.string) or std.mem.indexOfScalar(u8, val.string, 0) != null) return err_val;
    return trimmed;
}

fn parseThinkingLevel(args: std.json.Value) !?agent.model.ThinkingLevel {
    const val = args.object.get("thinkingLevel") orelse return null;
    if (val != .string) return error.InvalidSubagentThinkingLevel;
    return agent.model.ThinkingLevel.parse(val.string) orelse return error.InvalidSubagentThinkingLevel;
}

const ParsedTools = struct { present: bool = false, len: usize = 0 };

fn parseToolList(args: std.json.Value, out: *[max_tool_filters][]const u8) !ParsedTools {
    const val = args.object.get("tools") orelse return .{};
    if (val != .array or val.array.items.len > max_tool_filters) return error.InvalidSubagentTools;
    var len: usize = 0;
    for (val.array.items) |item| {
        if (item != .string) return error.InvalidSubagentTools;
        const name = std.mem.trim(u8, item.string, " \t");
        if (name.len == 0 or name.len > 64 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidSubagentTools;
        out[len] = name;
        len += 1;
    }
    return .{ .present = true, .len = len };
}

pub fn isReadOnlyTool(name: []const u8) bool {
    inline for (.{ "read", "grep", "find", "ls", "web_fetch", "get_content", "web_search" }) |ro| {
        if (std.mem.eql(u8, name, ro)) return true;
    }
    return false;
}

fn clippedLength(text: []const u8, limit: usize) usize {
    var len = @min(text.len, limit);
    while (len > 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
    return len;
}

fn keys(value: std.json.Value, allowed: []const []const u8) !void {
    if (value != .object) return error.ExpectedObject;
    for (value.object.keys()) |key| {
        for (allowed) |known| {
            if (std.mem.eql(u8, key, known)) break;
        } else return error.UnknownArgument;
    }
}

fn request(value: std.json.Value, max_turns: usize) !Request {
    const task = value.object.get("task") orelse return error.MissingSubagentTask;
    if (task != .string or std.mem.trim(u8, task.string, " \t\r\n").len == 0 or task.string.len > 64 * 1024) return error.InvalidSubagentTask;
    if (!std.unicode.utf8ValidateSlice(task.string)) return error.InvalidSubagentTask;
    var name: []const u8 = "child";
    if (value.object.get("name")) |v| {
        if (v != .string or v.string.len == 0 or v.string.len > 80) return error.InvalidSubagentName;
        if (!std.unicode.utf8ValidateSlice(v.string)) return error.InvalidSubagentName;
        name = v.string;
    }
    return .{ .name = name, .task = task.string, .max_turns = max_turns };
}

fn number(args: std.json.Value, key: []const u8, fallback: usize, maximum: usize) !usize {
    const value = args.object.get(key) orelse return fallback;
    const num = switch (value) {
        .integer => value.integer,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidSubagentLimit,
        else => return error.InvalidSubagentLimit,
    };
    if (num <= 0 or num > maximum) return error.InvalidSubagentLimit;
    return @intCast(num);
}

test "subagent bounded requests, filters, schema, and UTF-8 output" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var dummy_ctx: Context = .{
        .parent = undefined,
        .run_child = struct {
            fn f(_: *anyopaque, _: agent.ToolContext, _: Request, _: agent.Sink) anyerror!ChildOutput {
                return .{ .text = "" };
            }
        }.f,
    };
    const def = try definition(arena.allocator(), &dummy_ctx);
    try std.testing.expectEqualStrings("subagent", def.definition.name);

    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"task\":\"Inspect the project\",\"maxTurns\":4,\"readOnly\":true,\"tools\":[\"read\",\"grep\"],\"thinkingLevel\":\"low\",\"model\":\"openai/gpt-4o-mini\"}", .{});
    defer parsed.deinit();
    const req = try request(parsed.value, try number(parsed.value, "maxTurns", default_max_turns, max_allowed_turns));
    try std.testing.expectEqual(@as(usize, 4), req.max_turns);
    try std.testing.expectEqual(@as(usize, 1), clippedLength("a中文", 3));
    try std.testing.expect(try parseBool(parsed.value, "readOnly", false));
    try std.testing.expectEqual(agent.model.ThinkingLevel.low, (try parseThinkingLevel(parsed.value)).?);
    try std.testing.expectEqualStrings("openai/gpt-4o-mini", (try parseOptionalString(parsed.value, "model", max_model_bytes, error.InvalidSubagentModel)).?);
    var tool_buf: [max_tool_filters][]const u8 = undefined;
    const parsed_tools = try parseToolList(parsed.value, &tool_buf);
    try std.testing.expect(parsed_tools.present);
    try std.testing.expectEqual(@as(usize, 2), parsed_tools.len);
    try std.testing.expectEqualStrings("read", tool_buf[0]);
    try std.testing.expectEqualStrings("grep", tool_buf[1]);
    try std.testing.expect(isReadOnlyTool("read"));
    try std.testing.expect(isReadOnlyTool("grep"));
    try std.testing.expect(!isReadOnlyTool("write"));
    try std.testing.expect(!isReadOnlyTool("bash"));
}
