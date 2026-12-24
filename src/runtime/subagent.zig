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
    session_id: ?[]const u8 = null,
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
    include_mcp: bool = true,
    include_skills: bool = true,
    persist_session: bool = false,
    session_id: ?[]const u8 = null,

    pub fn toolFilter(self: *const Request) ?[]const []const u8 {
        if (!self.has_tools_filter) return null;
        return self.tools_buf[0..self.tools_len];
    }
};

pub const BgNotification = struct {
    name: []u8,
    status: []const u8,
    text: []u8,
};

pub const BgJobStatus = enum { running, completed, failed, canceled };

pub const AsyncManager = struct {
    pub const max_jobs = 16;

    mutex: std.Io.Mutex = .init,
    next_id: usize = 1,
    running_count: std.atomic.Value(usize) = .init(0),
    jobs: std.ArrayList(*BgJob) = .empty,
    notifications: std.ArrayList(BgNotification) = .empty,
    wake_ctx: ?*anyopaque = null,
    wake_fn: ?*const fn (?*anyopaque) void = null,

    pub const BgJob = struct {
        manager: *AsyncManager,
        context: *Context,
        io: std.Io,
        gpa: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        id: []u8,
        name: []u8,
        cwd: []u8,
        request: Request,
        cancel: agent.model.Interrupt,
        done: agent.model.Interrupt,
        thread: ?std.Thread = null,
        status: BgJobStatus = .running,
        turns: usize = 0,
        tool_calls: usize = 0,
        duration_ms: u64 = 0,
        committed_usage: Usage = .{},
        req_usage: Usage = .{},
        has_usage: bool = false,
        output_text: []u8 = &.{},
        truncated: bool = false,
        error_code: ?[]const u8 = null,
        model: ?[]u8 = null,
        session_id: ?[]u8 = null,
        worktree_json: ?[]u8 = null,

        fn commitReqUsage(self: *BgJob) void {
            if (self.req_usage.totalTokens == 0 and self.req_usage.inputTokens == 0 and self.req_usage.outputTokens == 0) return;
            self.committed_usage.inputTokens +|= self.req_usage.inputTokens;
            self.committed_usage.outputTokens +|= self.req_usage.outputTokens;
            self.committed_usage.cacheReadTokens +|= self.req_usage.cacheReadTokens;
            self.committed_usage.cacheWriteTokens +|= self.req_usage.cacheWriteTokens;
            const tot = if (self.req_usage.totalTokens > 0) self.req_usage.totalTokens else self.req_usage.inputTokens +| self.req_usage.outputTokens;
            self.committed_usage.totalTokens +|= tot;
            self.req_usage = .{};
            self.has_usage = true;
        }

        fn emit(raw: *anyopaque, event: agent.Event) anyerror!void {
            const self: *BgJob = @ptrCast(@alignCast(raw));
            if (self.cancel.isCanceled()) return error.Canceled;
            self.manager.mutex.lockUncancelable(self.io);
            defer self.manager.mutex.unlock(self.io);
            switch (event) {
                .provider => |ev| switch (ev) {
                    .start => {
                        self.commitReqUsage();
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
                    else => {},
                },
                .tool_start => self.tool_calls += 1,
                else => {},
            }
        }

        fn run(self: *BgJob) void {
            const started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const ctx = agent.ToolContext{
                .allocator = self.arena.allocator(),
                .io = self.io,
                .cwd = self.cwd,
                .cancel = self.cancel.cancel(),
            };
            const res = self.context.run_child(self.context.parent, ctx, self.request, .{
                .context = self,
                .emit = emit,
            });
            const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const elapsed: u64 = if (now_ms > started_ms) @intCast(now_ms - started_ms) else 0;

            self.manager.mutex.lockUncancelable(self.io);
            self.commitReqUsage();
            self.duration_ms = elapsed;
            var notify_status: []const u8 = "completed";
            var notify_text: ?[]u8 = null;
            if (res) |out| {
                const len = clippedLength(out.text, max_output_bytes);
                self.output_text = self.gpa.dupe(u8, out.text[0..len]) catch &.{};
                self.truncated = len < out.text.len;
                if (out.model) |m| self.model = self.gpa.dupe(u8, m) catch null;
                if (out.session_id) |sid| {
                    if (self.session_id) |old| self.gpa.free(old);
                    self.session_id = self.gpa.dupe(u8, sid) catch null;
                }
                if (out.worktree) |wt| {
                    self.worktree_json = std.json.Stringify.valueAlloc(self.gpa, wt, .{ .emit_null_optional_fields = false }) catch null;
                }
                self.status = .completed;
                notify_status = "completed";
                notify_text = std.fmt.allocPrint(self.gpa, "Background subagent {s} ({s}) completed ({d} turns)", .{ self.id, self.name, self.turns }) catch null;
            } else |err| {
                self.error_code = @errorName(err);
                self.status = if (err == error.Canceled and self.cancel.isCanceled()) .canceled else .failed;
                notify_status = @tagName(self.status);
                notify_text = std.fmt.allocPrint(self.gpa, "Background subagent {s} ({s}) {s}: {s}", .{ self.id, self.name, notify_status, @errorName(err) }) catch null;
            }
            if (self.context.record_usage) |rec| {
                if (self.turns > 0 or self.has_usage) rec(self.context.parent, self.committed_usage, self.turns);
            }
            if (notify_text) |nt| {
                const nname = self.gpa.dupe(u8, self.name) catch null;
                if (nname) |nn| {
                    self.manager.notifications.append(self.gpa, .{ .name = nn, .status = notify_status, .text = nt }) catch {
                        self.gpa.free(nn);
                        self.gpa.free(nt);
                    };
                } else self.gpa.free(nt);
            }
            const wake_fn = self.manager.wake_fn;
            const wake_ctx = self.manager.wake_ctx;
            _ = self.manager.running_count.fetchSub(1, .acq_rel);
            self.done.trigger();
            self.manager.mutex.unlock(self.io);
            if (wake_fn) |w| w(wake_ctx);
        }

        fn deinit(self: *BgJob) void {
            self.cancel.trigger();
            if (self.thread) |t| t.join();
            self.cancel.deinit(self.io);
            self.done.deinit(self.io);
            self.arena.deinit();
            self.gpa.free(self.id);
            self.gpa.free(self.name);
            self.gpa.free(self.cwd);
            if (self.output_text.len > 0) self.gpa.free(self.output_text);
            if (self.model) |m| self.gpa.free(m);
            if (self.session_id) |s| self.gpa.free(s);
            if (self.worktree_json) |w| self.gpa.free(w);
            self.gpa.destroy(self);
        }
    };

    pub const JobSnapshot = struct {
        id: []u8,
        name: []u8,
        status: []const u8,
        turns: usize,
        toolCalls: usize,
        durationMs: u64,
        model: ?[]u8 = null,
        sessionId: ?[]u8 = null,
    };

    pub fn listSnapshotsAlloc(self: *AsyncManager, io: std.Io, a: std.mem.Allocator) ![]JobSnapshot {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = try a.alloc(JobSnapshot, self.jobs.items.len);
        var built: usize = 0;
        errdefer freeSnapshots(a, out[0..built]);
        for (self.jobs.items) |job| {
            const id_c = try a.dupe(u8, job.id);
            errdefer a.free(id_c);
            const name_c = try a.dupe(u8, job.name);
            errdefer a.free(name_c);
            const model_c = if (job.model) |m| try a.dupe(u8, m) else null;
            errdefer if (model_c) |m| a.free(m);
            const sid_c = if (job.session_id) |s| try a.dupe(u8, s) else null;
            out[built] = .{
                .id = id_c,
                .name = name_c,
                .status = @tagName(job.status),
                .turns = job.turns,
                .toolCalls = job.tool_calls,
                .durationMs = job.duration_ms,
                .model = model_c,
                .sessionId = sid_c,
            };
            built += 1;
        }
        return out;
    }

    pub fn freeSnapshots(a: std.mem.Allocator, list: []JobSnapshot) void {
        for (list) |item| {
            a.free(item.id);
            a.free(item.name);
            if (item.model) |m| a.free(m);
            if (item.sessionId) |s| a.free(s);
        }
        a.free(list);
    }

    /// Cancel and join all background subagent jobs, clearing queued notifications
    /// AFTER workers have exited while keeping the manager reusable.
    pub fn stopAll(self: *AsyncManager, gpa: std.mem.Allocator, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        var drained_jobs: std.ArrayList(*BgJob) = .empty;
        std.mem.swap(std.ArrayList(*BgJob), &drained_jobs, &self.jobs);
        for (drained_jobs.items) |job| job.cancel.trigger();
        self.mutex.unlock(io);

        for (drained_jobs.items) |job| job.deinit();
        drained_jobs.deinit(gpa);

        self.mutex.lockUncancelable(io);
        var drained_notes: std.ArrayList(BgNotification) = .empty;
        std.mem.swap(std.ArrayList(BgNotification), &drained_notes, &self.notifications);
        self.mutex.unlock(io);

        for (drained_notes.items) |n| {
            gpa.free(n.name);
            gpa.free(n.text);
        }
        drained_notes.deinit(gpa);
    }

    pub fn deinit(self: *AsyncManager, gpa: std.mem.Allocator, io: std.Io) void {
        self.stopAll(gpa, io);
    }

    pub fn runningCount(self: *const AsyncManager) usize {
        return self.running_count.load(.acquire);
    }

    pub fn popNotifications(self: *AsyncManager, gpa: std.mem.Allocator, io: std.Io) ![]BgNotification {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.notifications.items.len == 0) return gpa.alloc(BgNotification, 0);
        const out = try gpa.alloc(BgNotification, self.notifications.items.len);
        @memcpy(out, self.notifications.items);
        self.notifications.clearRetainingCapacity();
        return out;
    }

    pub fn spawn(self: *AsyncManager, gpa: std.mem.Allocator, context: *Context, io: std.Io, cwd: []const u8, req_in: Request) !*BgJob {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.jobs.items.len >= max_jobs) return error.TooManySubagentJobs;
        const job = try gpa.create(BgJob);
        errdefer gpa.destroy(job);
        const id_num = self.next_id;
        self.next_id += 1;
        const id_str = try std.fmt.allocPrint(gpa, "sa_{d}", .{id_num});
        errdefer gpa.free(id_str);
        const name_str = try gpa.dupe(u8, req_in.name);
        errdefer gpa.free(name_str);
        const cwd_str = try gpa.dupe(u8, cwd);
        errdefer gpa.free(cwd_str);

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var owned_req = req_in;
        owned_req.name = try aa.dupe(u8, req_in.name);
        owned_req.task = try aa.dupe(u8, req_in.task);
        if (req_in.model) |m| owned_req.model = try aa.dupe(u8, m);
        if (req_in.system_prompt) |s| owned_req.system_prompt = try aa.dupe(u8, s);
        if (req_in.context) |c| owned_req.context = try aa.dupe(u8, c);
        owned_req.persist_session = true;
        const sid = if (req_in.session_id) |s| try aa.dupe(u8, s) else try aa.dupe(u8, id_str);
        owned_req.session_id = sid;
        for (0..req_in.tools_len) |i| owned_req.tools_buf[i] = try aa.dupe(u8, req_in.tools_buf[i]);

        const cancel_int = try agent.model.Interrupt.init();
        errdefer {
            var c = cancel_int;
            c.deinit(io);
        }
        const done_int = try agent.model.Interrupt.init();
        errdefer {
            var d = done_int;
            d.deinit(io);
        }

        job.* = .{
            .manager = self,
            .context = context,
            .io = io,
            .gpa = gpa,
            .arena = arena,
            .id = id_str,
            .name = name_str,
            .cwd = cwd_str,
            .request = owned_req,
            .cancel = cancel_int,
            .done = done_int,
            .session_id = try gpa.dupe(u8, sid),
        };
        try self.jobs.append(gpa, job);
        _ = self.running_count.fetchAdd(1, .acq_rel);
        job.thread = std.Thread.spawn(.{}, BgJob.run, .{job}) catch |err| {
            _ = self.running_count.fetchSub(1, .acq_rel);
            _ = self.jobs.pop();
            return err;
        };
        return job;
    }

    fn findLocked(self: *AsyncManager, agent_id: []const u8) ?*BgJob {
        for (self.jobs.items) |job| {
            if (std.mem.eql(u8, job.id, agent_id)) return job;
        }
        return null;
    }

    fn formatJobJsonLocked(a: std.mem.Allocator, job: *const BgJob) ![]u8 {
        var wt_val: ?std.json.Value = null;
        if (job.worktree_json) |wj| {
            wt_val = std.json.parseFromSliceLeaky(std.json.Value, a, wj, .{}) catch null;
        }
        return std.json.Stringify.valueAlloc(a, .{
            .agentId = job.id,
            .name = job.name,
            .sessionId = job.session_id,
            .status = @tagName(job.status),
            .turns = job.turns,
            .toolCalls = job.tool_calls,
            .durationMs = job.duration_ms,
            .model = job.model,
            .text = if (job.status != .running) job.output_text else null,
            .truncated = if (job.status != .running and job.truncated) true else null,
            .error_code = job.error_code,
            .usage = if (job.has_usage and job.committed_usage.totalTokens > 0) job.committed_usage else null,
            .worktree = wt_val,
        }, .{ .emit_null_optional_fields = false });
    }

    pub fn formatStatus(self: *AsyncManager, a: std.mem.Allocator, io: std.Io, agent_id: []const u8) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const job = self.findLocked(agent_id) orelse return error.UnknownSubagentId;
        return formatJobJsonLocked(a, job);
    }

    pub fn formatList(self: *AsyncManager, a: std.mem.Allocator, io: std.Io) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const Entry = struct {
            agentId: []const u8,
            name: []const u8,
            sessionId: ?[]const u8,
            status: []const u8,
            turns: usize,
            toolCalls: usize,
            durationMs: u64,
        };
        const entries = try a.alloc(Entry, self.jobs.items.len);
        defer a.free(entries);
        for (self.jobs.items, entries) |job, *dst| {
            dst.* = .{
                .agentId = job.id,
                .name = job.name,
                .sessionId = job.session_id,
                .status = @tagName(job.status),
                .turns = job.turns,
                .toolCalls = job.tool_calls,
                .durationMs = job.duration_ms,
            };
        }
        return std.json.Stringify.valueAlloc(a, .{ .agents = entries }, .{ .emit_null_optional_fields = false });
    }

    pub fn cancelJob(self: *AsyncManager, a: std.mem.Allocator, io: std.Io, agent_id: []const u8) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const job = self.findLocked(agent_id) orelse return error.UnknownSubagentId;
        job.cancel.trigger();
        return std.json.Stringify.valueAlloc(a, .{
            .agentId = job.id,
            .name = job.name,
            .status = if (job.status == .running) "canceling" else @tagName(job.status),
        }, .{});
    }

    pub fn cancelAll(self: *AsyncManager, io: std.Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var count: usize = 0;
        for (self.jobs.items) |job| {
            if (job.status == .running) {
                job.cancel.trigger();
                count += 1;
            }
        }
        return count;
    }

    pub fn clearFinished(self: *AsyncManager, gpa: std.mem.Allocator, io: std.Io) usize {
        var finished: std.ArrayList(*BgJob) = .empty;
        defer finished.deinit(gpa);
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            var write_idx: usize = 0;
            for (self.jobs.items) |job| {
                if (job.status != .running) {
                    finished.append(gpa, job) catch {
                        self.jobs.items[write_idx] = job;
                        write_idx += 1;
                        continue;
                    };
                } else {
                    self.jobs.items[write_idx] = job;
                    write_idx += 1;
                }
            }
            self.jobs.items.len = write_idx;
        }
        for (finished.items) |job| job.deinit();
        return finished.items.len;
    }

    pub fn formatOutputText(self: *AsyncManager, a: std.mem.Allocator, io: std.Io, agent_id: []const u8) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const job = self.findLocked(agent_id) orelse return error.UnknownSubagentId;
        if (job.status == .running) {
            return std.fmt.allocPrint(a, "Subagent {s} ({s}) is still running ({d} turns, {d} tool calls).", .{ job.id, job.name, job.turns, job.tool_calls });
        }
        if (job.output_text.len > 0) return a.dupe(u8, job.output_text);
        if (job.error_code) |ec| return std.fmt.allocPrint(a, "Subagent {s} failed: {s}", .{ job.id, ec });
        return a.dupe(u8, "(no output)");
    }

    pub fn waitJob(self: *AsyncManager, a: std.mem.Allocator, io: std.Io, agent_id: []const u8, timeout_seconds: usize, parent_cancel: ?agent.model.Cancel) ![]u8 {
        self.mutex.lockUncancelable(io);
        const job = self.findLocked(agent_id) orelse {
            self.mutex.unlock(io);
            return error.UnknownSubagentId;
        };
        const done_cancel = job.done.cancel();
        if (job.status != .running) {
            const text = try formatJobJsonLocked(a, job);
            self.mutex.unlock(io);
            return text;
        }
        self.mutex.unlock(io);

        const Completion = union(enum) { done: std.Io.Cancelable!void, parent: std.Io.Cancelable!void, timer: std.Io.Cancelable!void };
        var storage: [3]Completion = undefined;
        var sel = std.Io.Select(Completion).init(io, &storage);
        defer sel.cancelDiscard();
        try sel.concurrent(.done, wait, .{ done_cancel, io });
        if (parent_cancel) |pc| try sel.concurrent(.parent, wait, .{ pc, io });
        try sel.concurrent(.timer, timer, .{ io, timeout_seconds });
        switch (try sel.await()) {
            .done => |r| try r,
            .parent => |r| {
                try r;
                return error.Canceled;
            },
            .timer => |r| try r,
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return formatJobJsonLocked(a, job);
    }
};

pub const Context = struct {
    parent: *anyopaque,
    run_child: *const fn (*anyopaque, agent.ToolContext, Request, agent.Sink) anyerror!ChildOutput,
    record_usage: ?*const fn (*anyopaque, Usage, usize) void = null,
    async_manager: ?*AsyncManager = null,
    gpa: std.mem.Allocator = std.heap.page_allocator,
    fail_stop: bool = false,
};

pub fn definition(a: std.mem.Allocator, context: *Context) !agent.Tool {
    const schema =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["run","status","wait","list","cancel"],"description":"Subagent operation (default: run)"},"agentId":{"type":"string","description":"Background subagent ID for status/wait/cancel"},"background":{"type":"boolean","description":"Run a single task asynchronously in the background and return agentId immediately"},"persistSession":{"type":"boolean","description":"Persist child conversation to disk and return sessionId for later resume"},"resume":{"type":"string","description":"Resume a persisted child session by sessionId"},"includeMcp":{"type":"boolean","description":"Inherit parent-enabled MCP tools when not readOnly (default true)"},"includeSkills":{"type":"boolean","description":"Inherit parent-enabled Skill tools when not readOnly (default true)"},"task":{"type":"string","description":"Self-contained task for one child"},"name":{"type":"string"},"tasks":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"name":{"type":"string"},"task":{"type":"string"},"isolation":{"type":"string","enum":["shared","worktree"]},"keepWorktree":{"type":"boolean"},"readOnly":{"type":"boolean"},"tools":{"type":"array","maxItems":16,"items":{"type":"string"}},"model":{"type":"string"},"thinkingLevel":{"type":"string","enum":["off","minimal","low","medium","high","xhigh","max"]},"systemPrompt":{"type":"string"},"context":{"type":"string"},"maxTurns":{"type":"integer","minimum":1,"maximum":64},"persistSession":{"type":"boolean"},"resume":{"type":"string"},"includeMcp":{"type":"boolean"},"includeSkills":{"type":"boolean"}},"required":["task"],"additionalProperties":false}},"isolation":{"type":"string","enum":["shared","worktree"]},"keepWorktree":{"type":"boolean"},"readOnly":{"type":"boolean","description":"Restrict child(ren) to read-only native tools (read/grep/find/ls/web)"},"tools":{"type":"array","maxItems":16,"items":{"type":"string"},"description":"Subset of parent-enabled tools exposed to child(ren)"},"model":{"type":"string","description":"Optional model override (provider/id or id) for child(ren)"},"thinkingLevel":{"type":"string","enum":["off","minimal","low","medium","high","xhigh","max"],"description":"Optional thinking level override for child(ren)"},"systemPrompt":{"type":"string","description":"Optional role or instructions appended to child system prompt"},"context":{"type":"string","description":"Optional handoff context prepended to child task"},"timeoutSeconds":{"type":"integer","minimum":1,"maximum":3600},"maxTurns":{"type":"integer","minimum":1,"maximum":64}},"additionalProperties":false}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, schema, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .builtin = true,
        .capability = .process_exec,
        .context = context,
        .definition = .{
            .name = "subagent",
            .description = "Run a self-contained task, up to 8 parallel tasks, or background async subagents (`background: true` + `action: status|wait|list|cancel`). Children inherit parent native, MCP, and Skill tools (narrowable via `readOnly` / `tools` / `includeMcp` / `includeSkills`), support `model`/`thinkingLevel`/`systemPrompt`/`context`/`maxTurns` overrides, detached git worktree isolation, and resumable child sessions (`persistSession: true` + `resume: sessionId`).",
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
    sessionId: ?[]const u8 = null,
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
        self.result.sessionId = child_out.session_id;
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
        "action",
        "agentId",
        "background",
        "persistSession",
        "resume",
        "includeMcp",
        "includeSkills",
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
    const action = (try parseOptionalString(args, "action", 16, error.InvalidSubagentAction)) orelse "run";
    const timeout_seconds = try number(args, "timeoutSeconds", 300, 3600);
    if (!std.mem.eql(u8, action, "run")) {
        const mgr = context.async_manager orelse return error.SubagentAsyncUnavailable;
        if (std.mem.eql(u8, action, "list")) {
            const text = try mgr.formatList(ctx.allocator, ctx.io);
            return .{ .text = text, .details = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, text, .{ .allocate = .alloc_always }) };
        }
        const agent_id = (try parseOptionalString(args, "agentId", 64, error.InvalidSubagentId)) orelse return error.MissingArgument;
        const text = if (std.mem.eql(u8, action, "status"))
            try mgr.formatStatus(ctx.allocator, ctx.io, agent_id)
        else if (std.mem.eql(u8, action, "wait"))
            try mgr.waitJob(ctx.allocator, ctx.io, agent_id, timeout_seconds, ctx.cancel)
        else if (std.mem.eql(u8, action, "cancel"))
            try mgr.cancelJob(ctx.allocator, ctx.io, agent_id)
        else
            return error.InvalidSubagentAction;
        return .{ .text = text, .details = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, text, .{ .allocate = .alloc_always }) };
    }

    const default_max_turns_val = try number(args, "maxTurns", default_max_turns, max_allowed_turns);
    const default_isolation = try parseIsolation(args);
    const default_keep_worktree = try parseBool(args, "keepWorktree", false);
    const default_read_only = try parseBool(args, "readOnly", false);
    const default_background = try parseBool(args, "background", false);
    const default_persist = try parseBool(args, "persistSession", false);
    const default_resume = try parseSessionId(args, "resume");
    const default_include_mcp = try parseBool(args, "includeMcp", true);
    const default_include_skills = try parseBool(args, "includeSkills", true);
    const default_model = try parseOptionalString(args, "model", max_model_bytes, error.InvalidSubagentModel);
    const default_thinking = try parseThinkingLevel(args);
    const default_system_prompt = try parseOptionalString(args, "systemPrompt", max_system_prompt_bytes, error.InvalidSubagentTask);
    const default_context = try parseOptionalString(args, "context", max_context_bytes, error.InvalidSubagentTask);
    var default_tools_buf: [max_tool_filters][]const u8 = undefined;
    const default_tools = try parseToolList(args, &default_tools_buf);

    var requests: [max_tasks]Request = undefined;
    var count: usize = 0;
    if (args.object.get("tasks")) |tasks| {
        if (default_background) return error.BackgroundRequiresSingleTask;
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
                "persistSession",
                "resume",
                "includeMcp",
                "includeSkills",
            });
            const item_max_turns = try number(item, "maxTurns", default_max_turns_val, max_allowed_turns);
            var req = try request(item, item_max_turns);
            const item_iso = try parseIsolation(item);
            req.isolation = if (item_iso != .inherit) item_iso else default_isolation;
            req.keep_worktree = try parseBool(item, "keepWorktree", default_keep_worktree);
            req.read_only = try parseBool(item, "readOnly", default_read_only);
            req.include_mcp = try parseBool(item, "includeMcp", default_include_mcp);
            req.include_skills = try parseBool(item, "includeSkills", default_include_skills);
            req.session_id = (try parseSessionId(item, "resume")) orelse default_resume;
            req.persist_session = (try parseBool(item, "persistSession", default_persist)) or req.session_id != null;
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
        req.include_mcp = default_include_mcp;
        req.include_skills = default_include_skills;
        req.session_id = default_resume;
        req.persist_session = default_persist or req.session_id != null;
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
        if (default_background) {
            const mgr = context.async_manager orelse return error.SubagentAsyncUnavailable;
            const job = try mgr.spawn(context.gpa, context, ctx.io, ctx.cwd, req);
            const text = try std.json.Stringify.valueAlloc(ctx.allocator, .{
                .agentId = job.id,
                .sessionId = job.session_id,
                .name = job.name,
                .status = "running",
            }, .{ .emit_null_optional_fields = false });
            return .{ .text = text, .details = try std.json.parseFromSliceLeaky(std.json.Value, ctx.allocator, text, .{ .allocate = .alloc_always }) };
        }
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

fn parseSessionId(args: std.json.Value, key: []const u8) !?[]const u8 {
    const val = (try parseOptionalString(args, key, 64, error.InvalidSubagentSessionId)) orelse return null;
    for (val) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return error.InvalidSubagentSessionId;
    }
    return val;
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
