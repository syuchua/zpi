//! Agent loop independent of terminal, HTTP and storage. Conversation data is
//! owned by this instance. Tools execute only after a successful whole response.
const std = @import("std");
pub const model = @import("model");
pub const security = @import("security");
pub const schema = @import("schema");
pub const observation_mask = @import("observation_mask");

pub const ToolContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    call_id: []const u8 = "",
    cancel: ?model.Cancel = null,
    authorize_url: ?*const fn (?*anyopaque, []const u8, *?security.Authorization) anyerror!void = null,
    authorization_context: ?*anyopaque = null,
    authorize_rewritten: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value, *?security.Authorization) anyerror!void = null,
    rewritten_authorization: ?*?security.Authorization = null,
    policy_root_override: ?[]const u8 = null,
    update_context: ?*anyopaque = null,
    on_update: ?*const fn (?*anyopaque, ToolResult) anyerror!void = null,
};
pub const ToolResult = struct {
    text: []const u8,
    is_error: bool = false,
    details: ?std.json.Value = null,
    images: []const model.Image = &.{},
};
pub const Tool = struct {
    definition: model.ToolDefinition,
    capability: ?security.Capability = null,
    source: security.Source = .builtin_tool,
    builtin: bool = false,
    /// True when the tool is pure read-only and thread-safe, allowing `Agent`
    /// to execute contiguous runs of such calls concurrently within one batch.
    read_only_concurrent: bool = false,
    defer_authorization: bool = false,
    plugin_id: ?[]const u8 = null,
    context: ?*anyopaque = null,
    /// A faulted runtime keeps its routing entry for stale calls, but is no
    /// longer advertised to the provider.
    is_available: ?*const fn (?*anyopaque) bool = null,
    /// Optional diagnostic formatter called when `execute` returns a tool error
    /// (e.g. `edit` closest-match line hints), while preserving raw Zig errors for direct callers.
    format_error: ?*const fn (?*anyopaque, ToolContext, std.json.Value, anyerror) anyerror!?[]const u8 = null,
    execute: *const fn (?*anyopaque, ToolContext, std.json.Value) anyerror!ToolResult,

    pub fn available(self: Tool) bool {
        return if (self.is_available) |check| check(self.context) else true;
    }
};
pub const RetryPolicy = struct {
    enabled: bool = true,
    max_retries: u8 = 5,
    base_delay_ms: u64 = 1000,
    max_delay_ms: u64 = 60_000,
};

pub const CompactionHook = struct {
    context: *anyopaque,
    before_turn: ?*const fn (*anyopaque) anyerror!void = null,
    recover_overflow: ?*const fn (*anyopaque) anyerror!bool = null,
};

pub const SteeringHook = struct {
    context: *anyopaque,
    pop_steering: *const fn (*anyopaque, std.mem.Allocator) anyerror!?[]u8,
};

pub const FallbackRequest = struct {
    attempt_index: usize,
    error_code: []const u8,
};

pub const FallbackTarget = struct {
    provider: model.Provider,
    label: []const u8,
};

pub const FallbackHook = struct {
    context: *anyopaque,
    next: *const fn (*anyopaque, FallbackRequest) anyerror!?FallbackTarget,
    release: *const fn (*anyopaque) void,
};

pub const Event = union(enum) {
    provider: model.Event,
    tool_start: model.ToolCall,
    tool_update: struct { call: model.ToolCall, result: ToolResult, plugin_id: ?[]const u8 = null },
    tool_end: struct { call: model.ToolCall, result: ToolResult },
    retry_scheduled: struct { attempt: u8, max_attempts: u8, delay_ms: u64, error_code: []const u8 },
    retry_finished: struct { success: bool, attempt: u8, error_code: ?[]const u8 = null },
    compacted: struct { tokens_before: u64, tokens_after: u64 = 0, summarized_messages: usize = 0, summary: []const u8, first_kept_id: ?[]const u8 = null, automatic: bool = false },
    /// A complete message has entered the conversation. The message is
    /// borrowed for this callback; persist or copy it synchronously.
    message_appended: model.Message,
    settled,
};
pub const Sink = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, Event) anyerror!void,
};

pub const Agent = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    messages: std.ArrayList(model.Message) = .empty,
    tools: []const Tool,
    provider: model.Provider,
    timing: ?model.Timing = null,
    io: std.Io,
    cwd: []const u8,
    cancel: ?model.Cancel = null,
    retry: RetryPolicy = .{},
    observation_masking: observation_mask.Policy = .{},
    last_masked_tool_results: usize = 0,
    last_masked_images: usize = 0,
    last_masked_bytes_saved: usize = 0,
    compaction_hook: ?CompactionHook = null,
    steering_hook: ?SteeringHook = null,
    fallback_hook: ?FallbackHook = null,
    security_context: ?*anyopaque = null,
    authorize_tool: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value, *?security.Authorization) anyerror!void = null,
    authorize_url: ?*const fn (?*anyopaque, []const u8, *?security.Authorization) anyerror!void = null,
    audit_tool_outcome: ?*const fn (?*anyopaque, Tool, ?security.Authorization, security.Outcome) anyerror!void = null,
    before_tool_context: ?*anyopaque = null,
    before_tool_execute: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value) anyerror!void = null,
    /// Optional pre-tool hook gate (e.g. shell hooks). Returning a ToolResult blocks execution and returns it to the model.
    before_tool_gate: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value) anyerror!?ToolResult = null,
    /// Optional post-tool hook (e.g. shell hooks). Returning non-null text appends feedback to the tool result.
    after_tool_execute: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value, ToolResult) anyerror!?[]const u8 = null,
    /// Optional post-tool result filter (e.g. Context Mode indexing). Returning non-null replaces the tool result text/metadata.
    tool_result_filter: ?*const fn (?*anyopaque, Tool, ToolContext, std.json.Value, ToolResult) anyerror!?ToolResult = null,
    /// Optional turn-stop hook invoked when a prompt finishes without pending tool calls.
    on_turn_stop: ?*const fn (?*anyopaque) anyerror!void = null,
    /// Optional stop-validation hook invoked on normal `.stop` after user
    /// steering is drained and before final `on_turn_stop` / `.settled`.
    /// Returning an owned non-null string injects one internal follow-up turn
    /// (bypassing slash/skill/template expansion) while respecting `max_turns`
    /// and cancellation. `attempt` is 0-indexed per top-level `runMessage`.
    on_stop_validate: ?*const fn (?*anyopaque, std.mem.Allocator, usize) anyerror!?[]u8 = null,
    /// Optional execution budget check (e.g. --max-cost / --timeout) invoked
    /// before each turn and before executing tool calls.
    budget_context: ?*anyopaque = null,
    check_budget: ?*const fn (?*anyopaque) anyerror!void = null,
    fail_stop_on_denial: bool = false,
    policy_root_override: ?[]const u8 = null,
    max_turns: ?usize = null,
    running: bool = false,
    /// An interrupted tool batch requires reconciliation before another prompt.
    unresolved_tools: bool = false,
    /// A sink may fail after committing data. Stop this instance rather than
    /// guessing whether durable history and in-memory state still agree.
    commit_failed: bool = false,

    /// Provider, tools and cwd are borrowed and must outlive this Agent.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, provider: model.Provider, tools: []const Tool, cwd: []const u8) Agent {
        return .{ .allocator = allocator, .arena = .init(allocator), .io = io, .provider = provider, .tools = tools, .cwd = cwd };
    }
    pub fn deinit(self: *Agent) void {
        std.debug.assert(!self.running);
        self.messages.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn append(self: *Agent, message: model.Message) !void {
        try model.validateSystemCheckpoint(message);
        const owned = try cloneMessage(self.arena.allocator(), message);
        try self.messages.append(self.allocator, owned);
    }
    /// Repair incomplete tool batches without executing them again. A crash can
    /// occur after an external effect but before its result was recorded: the
    /// outcome is unknown and must be inspected rather than replayed blindly.
    pub fn reconcile(self: *Agent, sink: Sink) !void {
        if (self.running) return error.AgentBusy;
        if (self.commit_failed) return error.SessionCommitFailed;
        var pending: std.ArrayList(model.ToolCall) = .empty;
        defer pending.deinit(self.allocator);
        for (self.messages.items) |message| {
            for (message.content) |part| switch (part) {
                .tool_call => |call| {
                    if (message.role != .assistant) return error.InvalidToolCallRole;
                    try pending.append(self.allocator, call);
                },
                else => {},
            };
            if (message.role == .tool_result) {
                const id = message.tool_call_id orelse return error.MissingToolCallId;
                var matched = false;
                for (pending.items, 0..) |call, index| {
                    if (!std.mem.eql(u8, call.id, id)) continue;
                    _ = pending.orderedRemove(index);
                    matched = true;
                    break;
                }
                if (!matched) return error.OrphanToolResult;
            }
        }
        self.unresolved_tools = pending.items.len > 0;
        for (pending.items) |call| {
            try self.append(.{
                .role = .tool_result,
                .content = &.{.{ .text = "Interrupted tool call: execution outcome is unknown. This tool was not replayed. Inspect the affected state before retrying any external effect." }},
                .tool_call_id = call.id,
                .tool_name = call.name,
                .is_error = true,
            });
            try self.notifyCommit(sink);
        }
        self.unresolved_tools = false;
    }
    pub fn prompt(self: *Agent, text: []const u8, sink: Sink) !void {
        return self.promptMessage(.{ .role = .user, .content = &.{.{ .text = text }} }, sink);
    }
    pub fn promptMessage(self: *Agent, message: model.Message, sink: Sink) !void {
        if (message.role != .user) return error.InvalidPromptRole;
        _ = try model.validateMessageImages(message);
        if (self.running) return error.AgentBusy;
        if (self.max_turns) |limit| if (limit == 0) return error.InvalidTurnLimit;
        if (self.commit_failed) return error.SessionCommitFailed;
        if (self.unresolved_tools) return error.UnresolvedToolCalls;
        self.running = true;
        defer self.running = false;
        try self.append(message);
        try self.notifyCommit(sink);
        var overflow_recovered = false;
        var midstream_recovered = false;
        var length_recoveries: u8 = 0;
        const max_length_recoveries: u8 = 4;
        var pending_steering: ?[]u8 = null;
        defer if (pending_steering) |s| self.allocator.free(s);
        var stop_validation_attempts: usize = 0;
        var turn: usize = 0;
        while (self.max_turns == null or turn < self.max_turns.?) : (turn += 1) {
            if (self.check_budget) |check| try check(self.budget_context);
            if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
            // Tools can change mid-turn (for example leaving Plan Mode through
            // exit_plan approval), so size the buffer from the current tool list.
            const definition_buffer = try self.allocator.alloc(model.ToolDefinition, self.tools.len);
            defer self.allocator.free(definition_buffer);
            if (pending_steering) |steering| {
                defer {
                    self.allocator.free(steering);
                    pending_steering = null;
                }
                try self.append(.{ .role = .user, .content = &.{.{ .text = steering }} });
                try self.notifyCommit(sink);
            }
            if (self.compaction_hook) |hook| {
                if (hook.before_turn) |prepare| {
                    try prepare(hook.context);
                    if (self.check_budget) |check| try check(self.budget_context);
                }
            }
            var turn_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer turn_arena.deinit();
            const turn_alloc = turn_arena.allocator();
            // Snapshot the mode's enabled tools for this batch. Keep tools that
            // are temporarily unavailable (e.g. a faulted plugin) in the
            // snapshot so stale calls hit their own error path instead of
            // "Unknown tool", but only advertise available tools to the provider.
            // Tools outside the enabled set stay absent, so mid-turn mode
            // switches (exit_plan) still require a fresh model request and
            // schema check.
            const request_tools = try turn_alloc.dupe(Tool, self.tools);
            var definition_count: usize = 0;
            for (request_tools) |tool| {
                if (!tool.available()) continue;
                definition_buffer[definition_count] = tool.definition;
                definition_count += 1;
            }
            const definitions = definition_buffer[0..definition_count];
            // Sort tool definitions deterministically by name so provider KV
            // prefix caches (`tools -> system -> messages`) stay stable across
            // plugin/MCP reconnects and session resumes.
            std.mem.sort(model.ToolDefinition, definitions, {}, struct {
                fn lessThan(_: void, lhs: model.ToolDefinition, rhs: model.ToolDefinition) bool {
                    return std.mem.lessThan(u8, lhs.name, rhs.name);
                }
            }.lessThan);
            var collected = Collector{ .allocator = turn_alloc, .sink = sink };
            var continue_midstream = false;
            var last_retry_hint: ?model.RetryHint = null;
            self.callProviderWithRetry(turn_alloc, definitions, &collected, sink, &last_retry_hint) catch |err| {
                const hint = last_retry_hint orelse self.provider.retryHint(err);
                if (!overflow_recovered and hint != null and hint.?.context_overflow and self.compaction_hook != null and self.compaction_hook.?.recover_overflow != null) {
                    if (try self.compaction_hook.?.recover_overflow.?(self.compaction_hook.?.context)) {
                        if (self.check_budget) |check| try check(self.budget_context);
                        overflow_recovered = true;
                        collected = .{ .allocator = turn_alloc, .sink = sink };
                        last_retry_hint = null;
                        try self.callProviderWithRetry(turn_alloc, definitions, &collected, sink, &last_retry_hint);
                    } else return err;
                } else if (self.retry.enabled and !midstream_recovered and collected.text.items.len > 0 and collected.calls.items.len == 0 and isMidStreamTruncatedError(err)) {
                    midstream_recovered = true;
                    continue_midstream = true;
                    try sink.emit(sink.context, .{ .retry_scheduled = .{
                        .attempt = 1,
                        .max_attempts = 1,
                        .delay_ms = 0,
                        .error_code = @errorName(err),
                    } });
                } else return err;
            };
            if (continue_midstream) {
                var partial_content: std.ArrayList(model.Content) = .empty;
                for (collected.thinking_blocks.items) |tb| try partial_content.append(turn_alloc, .{ .thinking = .{
                    .text = tb.text,
                    .signature = tb.signature,
                    .redacted_data = tb.redacted_data,
                    .item_id = tb.item_id,
                    .encrypted_content = tb.encrypted_content,
                } });
                try partial_content.append(turn_alloc, .{ .text = collected.text.items });
                try self.append(.{ .role = .assistant, .content = partial_content.items });
                try self.notifyCommit(sink);
                try self.append(.{ .role = .user, .content = &.{.{ .text = "Your previous response was interrupted mid-stream by a connection drop. Continue seamlessly from where you stopped without repeating." }} });
                try self.notifyCommit(sink);
                try sink.emit(sink.context, .{ .retry_finished = .{ .success = true, .attempt = 1 } });
                continue;
            }
            var reason = collected.reason orelse return error.MissingProviderCompletion;
            // Tool schemas are validated at registration, but a provider can
            // still emit arguments that violate them. Reject the whole batch
            // before any side effect and answer every call, so history stays paired.
            const rejected_batch = try self.validateCallBatch(turn_alloc, collected.calls.items, request_tools);
            if (reason == .length and collected.text.items.len == 0 and collected.calls.items.len == 0 and collected.thinking_blocks.items.len == 0 and !overflow_recovered) {
                if (self.compaction_hook) |hook| {
                    if (hook.recover_overflow) |recover| {
                        if (try recover(hook.context)) {
                            if (self.check_budget) |check| try check(self.budget_context);
                            overflow_recovered = true;
                            collected = .{ .allocator = turn_alloc, .sink = sink };
                            last_retry_hint = null;
                            try self.callProviderWithRetry(turn_alloc, definitions, &collected, sink, &last_retry_hint);
                            reason = collected.reason orelse return error.MissingProviderCompletion;
                        }
                    }
                }
            }
            if (reason == .aborted) return error.Canceled;
            if (reason == .error_response) return error.ProviderFailed;
            if (reason == .deferred) return error.DeferredResponseUnsupported;
            if (reason == .length) {
                if (length_recoveries >= max_length_recoveries) return error.OutputLimitExceeded;
                length_recoveries += 1;
                var partial_content: std.ArrayList(model.Content) = .empty;
                for (collected.thinking_blocks.items) |tb| try partial_content.append(turn_alloc, .{ .thinking = .{
                    .text = tb.text,
                    .signature = tb.signature,
                    .redacted_data = tb.redacted_data,
                    .item_id = tb.item_id,
                    .encrypted_content = tb.encrypted_content,
                } });
                const had_calls = collected.calls.items.len > 0;
                if (collected.text.items.len > 0) {
                    try partial_content.append(turn_alloc, .{ .text = collected.text.items });
                } else if (had_calls) {
                    try partial_content.append(turn_alloc, .{ .text = "[Tool call truncated at output token limit]" });
                } else {
                    try partial_content.append(turn_alloc, .{ .text = "[Response truncated at output token limit]" });
                }
                try self.append(.{ .role = .assistant, .content = partial_content.items });
                try self.notifyCommit(sink);
                const continuation_prompt = if (had_calls)
                    "Your previous tool call was truncated because the response hit the single-turn output token limit (max_tokens), so it was NOT executed. Break the operation into smaller chunks or write/append large scripts and intermediate data to files in the workspace incrementally, then continue."
                else if (collected.text.items.len > 0)
                    "Your previous response hit the single-turn output token limit (max_tokens) and was truncated. Continue seamlessly from where you stopped without repeating. If you need to produce large scripts or intermediate data, write or append them incrementally to a file in the workspace instead of printing everything inline."
                else
                    "Your previous turn exhausted the single-turn output token limit (max_tokens) before emitting a complete response or tool call. Proceed concisely with the next concrete tool call or answer; write large intermediate calculations or data to a workspace file using bash/write.";
                try self.append(.{ .role = .user, .content = &.{.{ .text = continuation_prompt }} });
                try self.notifyCommit(sink);
                continue;
            }
            length_recoveries = 0;
            if (collected.calls.items.len > 0 and reason != .tool_use) return error.InvalidProviderCompletion;
            if (reason == .tool_use and collected.calls.items.len == 0) return error.MissingToolCalls;
            var content: std.ArrayList(model.Content) = .empty;
            for (collected.thinking_blocks.items) |tb| try content.append(turn_alloc, .{ .thinking = .{
                .text = tb.text,
                .signature = tb.signature,
                .redacted_data = tb.redacted_data,
                .item_id = tb.item_id,
                .encrypted_content = tb.encrypted_content,
            } });
            if (collected.text.items.len > 0) try content.append(turn_alloc, .{ .text = collected.text.items });
            for (collected.calls.items) |call| try content.append(turn_alloc, .{ .tool_call = call });
            try self.append(.{ .role = .assistant, .content = content.items });
            if (reason == .tool_use) self.unresolved_tools = true;
            try self.notifyCommit(sink);
            if (self.check_budget) |check| try check(self.budget_context);
            if (reason == .stop) {
                if (pending_steering == null) {
                    if (self.steering_hook) |hook| {
                        pending_steering = try hook.pop_steering(hook.context, self.allocator);
                    }
                }
                if (pending_steering != null) continue;
                if (self.on_stop_validate) |validate_hook| {
                    if (try validate_hook(self.before_tool_context, self.allocator, stop_validation_attempts)) |feedback| {
                        stop_validation_attempts += 1;
                        pending_steering = feedback;
                        continue;
                    }
                }
                if (self.on_turn_stop) |stop_hook| {
                    stop_hook(self.before_tool_context) catch |err| {
                        if (err == error.Canceled or err == error.OutOfMemory or isBudgetAbortError(err)) return err;
                        if (self.fail_stop_on_denial and isSecurityBoundaryError(err)) return err;
                    };
                }
                try sink.emit(sink.context, .settled);
                return;
            }
            var steered = false;
            var call_idx: usize = 0;
            const calls = collected.calls.items;
            while (call_idx < calls.len) {
                if (self.check_budget) |check| try check(self.budget_context);
                if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
                if (!steered) {
                    if (self.steering_hook) |hook| {
                        pending_steering = try hook.pop_steering(hook.context, self.allocator);
                        if (pending_steering != null) steered = true;
                    }
                }
                if (!steered and rejected_batch == null and !self.fail_stop_on_denial) {
                    const max_parallel: usize = 8;
                    var run_end = call_idx;
                    while (run_end < calls.len and run_end - call_idx < max_parallel and self.isConcurrentReadOnly(calls[run_end], request_tools)) : (run_end += 1) {}
                    if (run_end - call_idx >= 2) {
                        const batch_res = try self.executeParallelBatch(calls[call_idx..run_end], sink, request_tools);
                        call_idx = run_end;
                        if (batch_res.deferred_error) |err| {
                            if (batch_res.all_committed and call_idx == calls.len) self.unresolved_tools = false;
                            return err;
                        }
                        continue;
                    }
                }
                const call = calls[call_idx];
                call_idx += 1;
                try sink.emit(sink.context, .{ .tool_start = call });
                const tool_started = model.Timing.start(self.timing, self.io);
                const exec: ToolExecOutcome = if (steered)
                    .{ .result = .{ .text = "Skipped due to queued user message.", .is_error = true } }
                else if (rejected_batch) |reason_text|
                    .{ .result = .{ .text = try std.fmt.allocPrint(turn_alloc, "{s} No calls in this batch were executed. Re-issue the corrected tool calls.", .{reason_text}), .is_error = true } }
                else
                    try self.executeTool(call, turn_alloc, sink, null, request_tools);
                model.Timing.finish(self.timing, self.io, tool_started, "tool_execute_only");
                try self.appendToolResult(turn_alloc, call, exec.result);
                try self.notifyCommit(sink);
                try sink.emit(sink.context, .{ .tool_end = .{ .call = call, .result = exec.result } });
                if (exec.post_error) |err| {
                    if (call_idx == calls.len) self.unresolved_tools = false;
                    return err;
                }
            }
            self.unresolved_tools = false;
            if (pending_steering == null) {
                if (self.steering_hook) |hook| {
                    pending_steering = try hook.pop_steering(hook.context, self.allocator);
                }
            }
        }
        if (self.check_budget) |check| try check(self.budget_context);
        return error.TurnLimitExceeded;
    }

    fn isMidStreamTruncatedError(err: anyerror) bool {
        return switch (err) {
            error.TruncatedStream,
            error.IncompleteStream,
            error.StreamTruncated,
            error.EndOfStream,
            error.UnexpectedEndOfStream,
            error.ResponseReadFailed,
            error.TlsConnectionTruncated,
            error.ConnectionResetByPeer,
            error.ConnectionTimedOut,
            error.BrokenPipe,
            error.HttpConnectionClosing,
            error.HttpChunkInvalid,
            error.ReadFailed,
            error.Timeout,
            error.RequestTimeout,
            => true,
            else => false,
        };
    }

    fn isFallbackEligibleError(err: anyerror) bool {
        return switch (err) {
            error.ProviderRateLimited,
            error.ProviderOverloaded,
            error.ProviderUnavailable,
            error.ProviderServerError,
            error.HttpStatusError,
            error.ConnectionResetByPeer,
            error.ConnectionRefused,
            error.ConnectionTimedOut,
            error.BrokenPipe,
            error.HttpConnectionClosing,
            error.HttpChunkInvalid,
            error.ReadFailed,
            error.Timeout,
            error.RequestTimeout,
            error.EndOfStream,
            => true,
            else => false,
        };
    }

    fn reportedRetryAttempt(attempt: u8, fallback_idx: usize) u8 {
        if (attempt > 0) return attempt;
        return @intCast(@max(@as(usize, 1), @min(fallback_idx, 255)));
    }

    fn callProviderWithRetry(
        self: *Agent,
        turn_alloc: std.mem.Allocator,
        definitions: []const model.ToolDefinition,
        collected: *Collector,
        sink: Sink,
        last_retry_hint: *?model.RetryHint,
    ) !void {
        var attempt: u8 = 0;
        var active_provider = self.provider;
        var fallback_idx: usize = 0;
        var used_fallback = false;
        last_retry_hint.* = null;
        defer if (self.fallback_hook) |fb| fb.release(fb.context);

        while (true) {
            if (self.cancel) |cancel| if (cancel.isCanceled()) {
                if (attempt > 0 or used_fallback) sink.emit(sink.context, .{ .retry_finished = .{ .success = false, .attempt = reportedRetryAttempt(attempt, fallback_idx), .error_code = "Canceled" } }) catch {};
                return error.Canceled;
            };
            const provider_started = model.Timing.start(self.timing, self.io);
            const masked = try observation_mask.apply(turn_alloc, self.messages.items, self.observation_masking);
            self.last_masked_tool_results = masked.masked_count;
            self.last_masked_images = masked.images_pruned;
            self.last_masked_bytes_saved = masked.bytes_saved;
            active_provider.run(self.allocator, masked.messages, definitions, .{ .context = collected, .emit = Collector.emit }) catch |err| {
                model.Timing.finish(self.timing, self.io, provider_started, "provider_call_including_decode_and_delivery");
                if (err == error.Canceled or err == error.OutOfMemory) {
                    if (attempt > 0 or used_fallback) sink.emit(sink.context, .{ .retry_finished = .{ .success = false, .attempt = reportedRetryAttempt(attempt, fallback_idx), .error_code = @errorName(err) } }) catch {};
                    return err;
                }
                const hint = active_provider.retryHint(err);
                last_retry_hint.* = hint;
                const no_output_yet = !collected.output_started;
                const can_retry = self.retry.enabled and
                    attempt < self.retry.max_retries and
                    no_output_yet and
                    (hint != null and hint.?.retryable);
                if (can_retry) {
                    const shift: u6 = @intCast(@min(attempt, 30));
                    const exp_delay = std.math.mul(u64, self.retry.base_delay_ms, @as(u64, 1) << shift) catch self.retry.max_delay_ms;
                    const jittered_exp = if (hint.?.retry_after_ms == null and exp_delay >= 100) blk: {
                        var rand_byte: [1]u8 = undefined;
                        self.io.random(&rand_byte);
                        // Add 0..25% positive jitter to avoid synchronized retry storms.
                        const extra = (exp_delay / 4) * @as(u64, rand_byte[0]) / 255;
                        break :blk exp_delay +| extra;
                    } else exp_delay;
                    const delay_ms = @min(self.retry.max_delay_ms, @max(hint.?.retry_after_ms orelse 0, jittered_exp));
                    attempt += 1;
                    try sink.emit(sink.context, .{ .retry_scheduled = .{
                        .attempt = attempt,
                        .max_attempts = self.retry.max_retries,
                        .delay_ms = delay_ms,
                        .error_code = @errorName(err),
                    } });
                    sleepCancellable(self.io, delay_ms, self.cancel) catch |sleep_err| {
                        sink.emit(sink.context, .{ .retry_finished = .{ .success = false, .attempt = reportedRetryAttempt(attempt, fallback_idx), .error_code = @errorName(sleep_err) } }) catch {};
                        return sleep_err;
                    };
                    collected.* = .{ .allocator = turn_alloc, .sink = sink };
                    continue;
                }

                // Retries exhausted on active provider: try tiered fallback chain if configured and no output was emitted yet.
                const fallback_eligible = no_output_yet and
                    err != error.ContextLengthExceeded and
                    ((hint != null and hint.?.retryable) or isFallbackEligibleError(err));
                if (fallback_eligible) {
                    if (self.fallback_hook) |fb| {
                        const maybe_target = fb.next(fb.context, .{ .attempt_index = fallback_idx, .error_code = @errorName(err) }) catch |fb_err| blk: {
                            if (fb_err == error.Canceled or fb_err == error.OutOfMemory) {
                                if (attempt > 0 or used_fallback) sink.emit(sink.context, .{ .retry_finished = .{ .success = false, .attempt = reportedRetryAttempt(attempt, fallback_idx), .error_code = @errorName(fb_err) } }) catch {};
                                return fb_err;
                            }
                            break :blk null;
                        };
                        if (maybe_target) |target| {
                            fallback_idx += 1;
                            used_fallback = true;
                            attempt = 0;
                            active_provider = target.provider;
                            collected.* = .{ .allocator = turn_alloc, .sink = sink };
                            try sink.emit(sink.context, .{ .retry_scheduled = .{
                                .attempt = @intCast(@min(fallback_idx, 255)),
                                .max_attempts = @intCast(@min(fallback_idx, 255)),
                                .delay_ms = 0,
                                .error_code = target.label,
                            } });
                            continue;
                        }
                    }
                }

                if (attempt > 0 or used_fallback) sink.emit(sink.context, .{ .retry_finished = .{ .success = false, .attempt = reportedRetryAttempt(attempt, fallback_idx), .error_code = @errorName(err) } }) catch {};
                return err;
            };
            model.Timing.finish(self.timing, self.io, provider_started, "provider_call_including_decode_and_delivery");
            if (attempt > 0 or used_fallback) {
                try sink.emit(sink.context, .{ .retry_finished = .{ .success = true, .attempt = reportedRetryAttempt(attempt, fallback_idx) } });
            }
            return;
        }
    }

    fn sleepCancellable(io: std.Io, delay_ms: u64, cancel_opt: ?model.Cancel) !void {
        if (delay_ms == 0) return;
        const cancel = cancel_opt orelse {
            io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake) catch return error.Canceled;
            return;
        };
        if (cancel.isCanceled()) return error.Canceled;
        const Completion = union(enum) { timer: std.Io.Cancelable!void, cancel: std.Io.Cancelable!void };
        var storage: [2]Completion = undefined;
        var select = std.Io.Select(Completion).init(io, &storage);
        defer select.cancelDiscard();
        try select.concurrent(.timer, waitDelay, .{ io, delay_ms });
        try select.concurrent(.cancel, waitCancel, .{ cancel, io });
        switch (try select.await()) {
            .timer => |res| try res,
            .cancel => |res| {
                try res;
                return error.Canceled;
            },
        }
    }

    fn waitDelay(io: std.Io, delay_ms: u64) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake);
    }

    fn waitCancel(cancel: model.Cancel, io: std.Io) std.Io.Cancelable!void {
        try cancel.wait(io);
    }
    fn notifyCommit(self: *Agent, sink: Sink) !void {
        sink.emit(sink.context, .{ .message_appended = self.messages.items[self.messages.items.len - 1] }) catch |err| {
            self.commit_failed = true;
            return err;
        };
    }

    /// Returns a rejection explanation when any call in the batch has invalid
    /// arguments or a schema violation, so the caller fails the whole batch
    /// closed. A tool without a declared schema is unconstrained; built-in
    /// decoders keep their own checks, while plugin and MCP tools fail here.
    fn validateCallBatch(self: *Agent, allocator: std.mem.Allocator, calls: []const model.ToolCall, tools: []const Tool) !?[]const u8 {
        _ = self;
        for (calls) |call| {
            if (call.arguments_error != null) return "Tool call rejected: arguments must be a valid JSON object.";
            for (tools) |tool| {
                if (!std.mem.eql(u8, call.name, tool.definition.name)) continue;
                if (!tool.available()) break;
                const outcome = schema.validate(allocator, tool.definition.parameters, call.arguments) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return "Tool call rejected: the declared tool schema is invalid.",
                };
                switch (outcome) {
                    .valid => {},
                    .invalid => |message| return try std.fmt.allocPrint(allocator, "Tool call rejected: {s}.", .{message}),
                }
                break;
            }
        }
        return null;
    }

    fn isConcurrentReadOnly(self: *const Agent, call: model.ToolCall, tools: []const Tool) bool {
        _ = self;
        for (tools) |tool| {
            if (!std.mem.eql(u8, call.name, tool.definition.name)) continue;
            return tool.available() and tool.read_only_concurrent and !tool.defer_authorization;
        }
        return false;
    }

    const ParallelBatchOutcome = struct {
        all_committed: bool = true,
        deferred_error: ?anyerror = null,
    };

    fn executeParallelBatch(self: *Agent, batch: []const model.ToolCall, sink: Sink, tools: []const Tool) !ParallelBatchOutcome {
        const max_parallel = 8;
        const Worker = struct {
            agent_ptr: *Agent,
            call: model.ToolCall,
            sink: Sink,
            sink_mutex: *std.Io.Mutex,
            tools: []const Tool,
            arena: std.heap.ArenaAllocator,
            outcome: anyerror!ToolExecOutcome = .{ .result = .{ .text = "" } },
            fn run(w: *@This()) void {
                w.outcome = w.agent_ptr.executeTool(w.call, w.arena.allocator(), w.sink, w.sink_mutex, w.tools);
            }
        };
        for (batch) |call| try sink.emit(sink.context, .{ .tool_start = call });
        const batch_started = model.Timing.start(self.timing, self.io);
        var sink_mutex: std.Io.Mutex = .init;
        var workers: [max_parallel]Worker = undefined;
        var threads: [max_parallel]std.Thread = undefined;
        var started: usize = 0;
        var joined = false;
        defer {
            if (!joined) {
                for (threads[0..started]) |thread| thread.join();
            }
            for (workers[0..started]) |*worker| worker.arena.deinit();
        }
        for (batch, 0..) |call, i| {
            workers[i] = .{
                .agent_ptr = self,
                .call = call,
                .sink = sink,
                .sink_mutex = &sink_mutex,
                .tools = tools,
                .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
            };
            threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
            started += 1;
        }
        for (threads[0..started]) |thread| thread.join();
        joined = true;
        model.Timing.finish(self.timing, self.io, batch_started, "tool_execute_only");

        // Commit completed workers' results in call order before surfacing any
        // batch error so only unfinished calls require reconciliation.
        var out: ParallelBatchOutcome = .{};
        for (batch, workers[0..started]) |call, *worker| {
            const exec = worker.outcome catch |err| {
                out.all_committed = false;
                if (out.deferred_error == null) out.deferred_error = err;
                continue;
            };
            try self.appendToolResult(worker.arena.allocator(), call, exec.result);
            try self.notifyCommit(sink);
            try sink.emit(sink.context, .{ .tool_end = .{ .call = call, .result = exec.result } });
            if (out.deferred_error == null and exec.post_error != null) out.deferred_error = exec.post_error;
        }
        return out;
    }

    fn appendToolResult(self: *Agent, scratch: std.mem.Allocator, call: model.ToolCall, result: ToolResult) !void {
        if (result.images.len == 0) {
            return self.append(.{
                .role = .tool_result,
                .content = &.{.{ .text = result.text }},
                .tool_call_id = call.id,
                .tool_name = call.name,
                .is_error = result.is_error,
                .details = result.details,
            });
        }
        const parts = try scratch.alloc(model.Content, 1 + result.images.len);
        parts[0] = .{ .text = result.text };
        for (result.images, parts[1..]) |img, *dst| dst.* = .{ .image = img };
        return self.append(.{
            .role = .tool_result,
            .content = parts,
            .tool_call_id = call.id,
            .tool_name = call.name,
            .is_error = result.is_error,
            .details = result.details,
        });
    }

    const Update = struct {
        call: model.ToolCall,
        sink: Sink,
        plugin_id: ?[]const u8,
        io: std.Io,
        mutex: ?*std.Io.Mutex = null,
        failure: ?anyerror = null,
        fn emit(context: ?*anyopaque, result: ToolResult) anyerror!void {
            const self: *Update = @ptrCast(@alignCast(context.?));
            if (self.mutex) |m| m.lockUncancelable(self.io);
            defer if (self.mutex) |m| m.unlock(self.io);
            self.sink.emit(self.sink.context, .{ .tool_update = .{ .call = self.call, .result = result, .plugin_id = self.plugin_id } }) catch |err| {
                self.failure = err;
                return err;
            };
        }
    };
    const ToolExecOutcome = struct {
        result: ToolResult,
        post_error: ?anyerror = null,
    };

    fn executeTool(self: *Agent, call: model.ToolCall, allocator: std.mem.Allocator, sink: Sink, sink_mutex: ?*std.Io.Mutex, tools: []const Tool) !ToolExecOutcome {
        for (tools) |tool| {
            if (!std.mem.eql(u8, call.name, tool.definition.name)) continue;
            if (!tool.available()) return .{ .result = .{ .text = "Tool failed: PluginUnavailable", .is_error = true } };
            var update = Update{ .call = call, .sink = sink, .plugin_id = tool.plugin_id, .io = self.io, .mutex = sink_mutex };
            var authorization: ?security.Authorization = null;
            const context: ToolContext = .{
                .allocator = allocator,
                .io = self.io,
                .cwd = self.cwd,
                .call_id = call.id,
                .cancel = self.cancel,
                .authorize_url = self.authorize_url,
                .authorization_context = self.security_context,
                .authorize_rewritten = if (tool.defer_authorization) self.authorize_tool else null,
                .rewritten_authorization = &authorization,
                .policy_root_override = self.policy_root_override,
                .update_context = &update,
                .on_update = Update.emit,
            };
            if (!tool.defer_authorization) if (self.authorize_tool) |authorize| authorize(self.security_context, tool, context, call.arguments, &authorization) catch |err| {
                if (err == error.CapabilityDenied) {
                    if (self.fail_stop_on_denial) return error.CapabilityDenied;
                    return .{ .result = try authorizationDenied(allocator, authorization) };
                }
                return err;
            };
            // Reject arguments that violate the tool's declared schema before any
            // side effect. Native plugins, MCP servers and built-ins all declare
            // schemas, but only this point sees every source uniformly.
            if (self.before_tool_gate) |gate| {
                const gated = gate(self.before_tool_context, tool, context, call.arguments) catch |err| {
                    const denied = err == error.CapabilityDenied or (self.fail_stop_on_denial and isSecurityBoundaryError(err));
                    const outcome: security.Outcome = if (err == error.Canceled)
                        .cancelled
                    else if (err == error.OutOfMemory)
                        .unknown
                    else if (denied)
                        .denied
                    else
                        .failed;
                    if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, outcome);
                    if (err == error.Canceled or err == error.OutOfMemory or isBudgetAbortError(err)) return err;
                    if (err == error.CapabilityDenied) {
                        if (self.fail_stop_on_denial) return error.CapabilityDenied;
                        return .{ .result = try authorizationDenied(allocator, authorization) };
                    }
                    if (self.fail_stop_on_denial and isSecurityBoundaryError(err)) {
                        return err;
                    }
                    // Fail closed: never allow tool execution when a policy/security gate errors.
                    return .{ .result = .{ .text = try allocator.print("Tool blocked by gate: {s}", .{@errorName(err)}), .is_error = true } };
                };
                if (gated) |blocked| {
                    if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, .failed);
                    return .{ .result = blocked };
                }
            }
            if (self.before_tool_execute) |hook| {
                hook(self.before_tool_context, tool, context, call.arguments) catch |err| {
                    if (err == error.Canceled or err == error.OutOfMemory) {
                        if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, if (err == error.Canceled) .cancelled else .unknown);
                        return err;
                    }
                    // Non-fatal pre-execute checkpointing errors are best-effort.
                };
            }
            var result = tool.execute(tool.context, context, call.arguments) catch |err| {
                // Tool adapters use Canceled for lost transport or interrupted
                // execution as well as explicit cancellation.
                const outcome: security.Outcome = if (update.failure != null or err == error.OutOfMemory or err == error.Timeout)
                    .unknown
                else if (err == error.Canceled)
                    if (context.cancel) |cancel| (if (cancel.isCanceled()) .cancelled else .unknown) else .unknown
                else if (err == error.CapabilityDenied or (self.fail_stop_on_denial and isSecurityBoundaryError(err)))
                    .denied
                else
                    .failed;
                if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, outcome);
                if (update.failure) |failure| return failure;
                if (err == error.Canceled or err == error.OutOfMemory or isBudgetAbortError(err)) return err;
                if (err == error.CapabilityDenied) {
                    if (self.fail_stop_on_denial) return error.CapabilityDenied;
                    return .{ .result = try authorizationDenied(allocator, authorization) };
                }
                if (self.fail_stop_on_denial and isSecurityBoundaryError(err)) {
                    return err;
                }
                if (tool.format_error) |fmt_err| {
                    const formatted = fmt_err(tool.context, context, call.arguments, err) catch |fmt_fail| blk: {
                        if (fmt_fail == error.Canceled or fmt_fail == error.OutOfMemory) return fmt_fail;
                        break :blk null;
                    };
                    if (formatted) |custom_msg| {
                        return .{ .result = .{ .text = custom_msg, .is_error = true } };
                    }
                }
                return .{ .result = .{ .text = try allocator.print("Tool failed: {s}", .{@errorName(err)}), .is_error = true } };
            };
            if (update.failure) |failure| {
                if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, .unknown);
                return failure;
            }
            var post_error: ?anyerror = null;
            if (self.after_tool_execute) |after_hook| {
                const extra_opt = after_hook(self.before_tool_context, tool, context, call.arguments, result) catch |err| blk: {
                    if (err == error.OutOfMemory) {
                        if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, .unknown);
                        return err;
                    }
                    if (err == error.Canceled or isBudgetAbortError(err) or (self.fail_stop_on_denial and isSecurityBoundaryError(err))) {
                        // Preserve the completed tool's real audit outcome and result;
                        // the caller will commit the tool result and then stop the turn.
                        post_error = err;
                        break :blk @as(?[]const u8, null);
                    }
                    break :blk @as(?[]const u8, null);
                };
                if (extra_opt) |extra| {
                    if (extra.len > 0) {
                        result.text = if (result.text.len == 0)
                            extra
                        else
                            try allocator.print("{s}\n\n{s}", .{ result.text, extra });
                    }
                }
            }
            if (self.tool_result_filter) |filter_fn| {
                const filtered_opt = filter_fn(self.before_tool_context, tool, context, call.arguments, result) catch |err| blk: {
                    if (err == error.OutOfMemory) {
                        if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, .unknown);
                        return err;
                    }
                    if (err == error.Canceled or (self.fail_stop_on_denial and isSecurityBoundaryError(err))) {
                        if (post_error == null) post_error = err;
                        break :blk @as(?ToolResult, null);
                    }
                    break :blk @as(?ToolResult, null);
                };
                if (filtered_opt) |filtered| {
                    result = filtered;
                }
            }
            if (self.audit_tool_outcome) |audit| try audit(self.security_context, tool, authorization, if (result.is_error) .failed else .allowed);
            return .{ .result = result, .post_error = post_error };
        }
        return .{ .result = .{ .text = try allocator.print("Unknown tool: {s}", .{call.name}), .is_error = true } };
    }
};

fn isBudgetAbortError(err: anyerror) bool {
    return err == error.CostBudgetExceeded or err == error.ExecutionTimeout;
}

fn isSecurityBoundaryError(err: anyerror) bool {
    return err == error.CapabilityDenied or err == error.PathOutsideWorkspace or err == error.SandboxWriteDenied;
}

fn authorizationDenied(a: std.mem.Allocator, authorization: ?security.Authorization) !ToolResult {
    var details: std.json.ObjectMap = .empty;
    try details.put(a, "type", .{ .string = "authorization_denied" });
    try details.put(a, "code", .{ .string = "CapabilityDenied" });
    if (authorization) |auth| {
        try details.put(a, "capability", .{ .string = auth.request.capability.name() });
        try details.put(a, "targetKind", .{ .string = @tagName(auth.request.target.kind) });
        try details.put(a, "policySource", .{ .string = @tagName(auth.result.policy_source) });
        try details.put(a, "reason", .{ .string = auth.result.reason });
    }
    return .{
        .text = "Capability denied by security policy.",
        .is_error = true,
        .details = .{ .object = details },
    };
}

test {
    _ = observation_mask;
}

const CollectedThinking = struct {
    text: []const u8,
    signature: ?[]const u8 = null,
    redacted_data: ?[]const u8 = null,
    item_id: ?[]const u8 = null,
    encrypted_content: ?[]const u8 = null,
};

const Collector = struct {
    allocator: std.mem.Allocator,
    sink: Sink,
    text: std.ArrayList(u8) = .empty,
    thinking_blocks: std.ArrayList(CollectedThinking) = .empty,
    calls: std.ArrayList(model.ToolCall) = .empty,
    reason: ?model.StopReason = null,
    output_started: bool = false,
    fn emit(context: *anyopaque, event: model.Event) anyerror!void {
        const self: *Collector = @ptrCast(@alignCast(context));
        if (self.reason != null) return error.EventAfterCompletion;
        switch (event) {
            .text_delta => |text| {
                if (text.len > 0) self.output_started = true;
                try self.text.appendSlice(self.allocator, text);
            },
            .thinking_delta => |text| {
                if (text.len > 0) self.output_started = true;
            },
            .thinking_block => |tb| {
                self.output_started = true;
                try self.thinking_blocks.append(self.allocator, .{
                    .text = try self.allocator.dupe(u8, tb.text),
                    .signature = if (tb.signature) |s| try self.allocator.dupe(u8, s) else null,
                    .redacted_data = if (tb.redacted_data) |d| try self.allocator.dupe(u8, d) else null,
                    .item_id = if (tb.item_id) |id| try self.allocator.dupe(u8, id) else null,
                    .encrypted_content = if (tb.encrypted_content) |enc| try self.allocator.dupe(u8, enc) else null,
                });
            },
            .tool_call_start, .tool_call_delta => {
                self.output_started = true;
            },
            .tool_call_end => |completed| {
                self.output_started = true;
                for (self.calls.items) |call| if (std.mem.eql(u8, call.id, completed.call.id)) return error.DuplicateToolCall;
                try self.calls.append(self.allocator, .{
                    .id = try self.allocator.dupe(u8, completed.call.id),
                    .name = try self.allocator.dupe(u8, completed.call.name),
                    .arguments = try cloneValue(self.allocator, completed.call.arguments, 0),
                    .arguments_error = completed.call.arguments_error,
                    .thought_signature = if (completed.call.thought_signature) |sig| try self.allocator.dupe(u8, sig) else null,
                });
            },
            .done => |reason| self.reason = reason,
            else => {},
        }
        try self.sink.emit(self.sink.context, .{ .provider = event });
    }
};

pub fn cloneValue(allocator: std.mem.Allocator, value: std.json.Value, depth: usize) error{ OutOfMemory, ValueTooDeep }!std.json.Value {
    if (depth > 64) return error.ValueTooDeep;
    return switch (value) {
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
        .array => |array| blk: {
            var result = std.json.Array.init(allocator);
            for (array.items) |item| try result.append(try cloneValue(allocator, item, depth + 1));
            break :blk .{ .array = result };
        },
        .object => |object| blk: {
            var result: std.json.ObjectMap = .empty;
            var iter = object.iterator();
            while (iter.next()) |entry| try result.put(allocator, try allocator.dupe(u8, entry.key_ptr.*), try cloneValue(allocator, entry.value_ptr.*, depth + 1));
            break :blk .{ .object = result };
        },
        else => value,
    };
}

pub fn cloneMessage(allocator: std.mem.Allocator, message: model.Message) !model.Message {
    const content = try allocator.alloc(model.Content, message.content.len);
    for (message.content, content) |part, *owned| owned.* = switch (part) {
        .text => |text| .{ .text = try model.sanitizeUtf8Lossy(allocator, text) },
        .thinking => |thinking| .{ .thinking = .{
            .text = try model.sanitizeUtf8Lossy(allocator, thinking.text),
            .signature = if (thinking.signature) |s| try allocator.dupe(u8, s) else null,
            .redacted_data = if (thinking.redacted_data) |d| try allocator.dupe(u8, d) else null,
            .item_id = if (thinking.item_id) |id| try allocator.dupe(u8, id) else null,
            .encrypted_content = if (thinking.encrypted_content) |enc| try allocator.dupe(u8, enc) else null,
        } },
        .image => |image| .{ .image = .{ .bytes = try allocator.dupe(u8, image.bytes), .mime_type = try allocator.dupe(u8, image.mime_type) } },
        .tool_call => |call| .{ .tool_call = .{
            .id = try allocator.dupe(u8, call.id),
            .name = try allocator.dupe(u8, call.name),
            .arguments = try cloneValue(allocator, call.arguments, 0),
            .arguments_error = call.arguments_error,
            .thought_signature = if (call.thought_signature) |sig| try allocator.dupe(u8, sig) else null,
        } },
    };
    return .{
        .role = message.role,
        .content = content,
        .tool_call_id = if (message.tool_call_id) |id| try allocator.dupe(u8, id) else null,
        .tool_name = if (message.tool_name) |name| try allocator.dupe(u8, name) else null,
        .is_error = message.is_error,
        .details = if (message.details) |value| try cloneValue(allocator, value, 0) else null,
        .system_prompt_replace = message.system_prompt_replace,
    };
}
