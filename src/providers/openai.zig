//! OpenAI-compatible Chat Completions adapter. JSON is encoded/decoded only
//! at the network boundary. Native consumers receive borrowed typed events.
const std = @import("std");
const builtin = @import("builtin");
const is_wasm = builtin.target.cpu.arch.isWasm();
const model = @import("model");
const sse = @import("sse");
const http_headers = @import("http_headers");
const http_transport = if (is_wasm) struct {
    pub const default_request_timeout_ms: i64 = 120_000;
    pub const ProxyPolicy = enum { system, none };
    pub const ConnectionPool = struct {};
    pub const ErrorBodyFlags = struct {};
} else @import("http_transport");
const context_budget = @import("context_budget");

pub const ProxyPolicy = http_transport.ProxyPolicy;
pub const ConnectionPool = http_transport.ConnectionPool;

pub const Config = struct {
    endpoint: []const u8,
    model_id: []const u8,
    api_key: []const u8,
    headers: []const std.http.Header = &.{},
    max_tokens: u32 = 1024,
    /// Zero disables approximate context-window clipping.
    context_window: u32 = 0,
    thinking_level: model.ThinkingLevel = .off,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    reasoning_effort_aliases: ReasoningEffortAliases = .{},
    /// Additional Chat Completions request fields merged after managed fields.
    /// Managed request keys are ignored so extra_body cannot replace messages,
    /// tools, limits, or the selected model.
    extra_body: ?std.json.Value = null,
    prompt_cache: bool = true,
    prompt_cache_key: ?[]const u8 = null,
    prompt_cache_retention: ?[]const u8 = null,
    compat: Compat = .{},
    timeout_ms: i64 = http_transport.default_request_timeout_ms,
};

pub const ReasoningEffortAliases = struct {
    off: ?[]const u8 = null,
    minimal: ?[]const u8 = null,
    low: ?[]const u8 = null,
    medium: ?[]const u8 = null,
    high: ?[]const u8 = null,
    xhigh: ?[]const u8 = null,
    max: ?[]const u8 = null,

    pub fn resolve(self: ReasoningEffortAliases, level: model.ThinkingLevel) ?[]const u8 {
        return switch (level) {
            .off => self.off,
            .minimal => self.minimal orelse "minimal",
            .low => self.low orelse "low",
            .medium => self.medium orelse "medium",
            .high => self.high orelse "high",
            .xhigh => self.xhigh orelse "high",
            .max => self.max orelse "high",
        };
    }
};

pub const Compat = struct {
    pub const MaxTokensField = enum { max_tokens, max_completion_tokens };
    max_tokens_field: MaxTokensField = .max_tokens,
    requires_non_null_assistant_content: bool = false,
    requires_tools_with_tool_history: bool = false,
    requires_tool_result_name: bool = false,
    requires_assistant_after_tool_result: bool = false,
    supports_usage_in_streaming: bool = true,
    supports_finish_reason: bool = true,
    supports_store: bool = false,
    supports_prompt_cache_key: bool = false,
    supports_prompt_cache_retention: bool = false,
};

pub const Client = struct {
    io: std.Io,
    config: Config,
    environ: ?*const std.process.Environ.Map = null,
    proxy_policy: ProxyPolicy = .system,
    http_pool: ?*ConnectionPool = null,
    cancel: ?model.Cancel = null,
    timing: ?model.Timing = null,
    status: ?std.http.Status = null,
    retry_after_ms: ?u64 = null,
    error_flags: http_transport.ErrorBodyFlags = .{},

    pub fn provider(self: *Client) model.Provider {
        return .{ .context = self, .run_fn = runErased, .retry_info_fn = retryInfoErased };
    }

    fn runErased(context: *anyopaque, allocator: std.mem.Allocator, messages: []const model.Message, tools: []const model.ToolDefinition, sink: model.EventSink) anyerror!void {
        const self: *Client = @ptrCast(@alignCast(context));
        return self.run(allocator, messages, tools, sink);
    }

    fn retryInfoErased(context: *anyopaque, err: anyerror) ?model.RetryHint {
        const self: *const Client = @ptrCast(@alignCast(context));
        return self.retryHint(err);
    }

    pub fn retryHint(self: *const Client, err: anyerror) model.RetryHint {
        return http_transport.retryHintWithFlags(err, self.status, self.retry_after_ms, self.error_flags);
    }

    pub fn run(self: *Client, allocator: std.mem.Allocator, messages: []const model.Message, tools: []const model.ToolDefinition, sink: model.EventSink) anyerror!void {
        if (self.config.timeout_ms <= 0) return error.InvalidTimeout;
        if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        self.status = null;
        self.retry_after_ms = null;
        self.error_flags = .{};
        var cancel_socket: model.CancelSocket = .{};
        // Join all tasks before returning so no borrowed state survives timeout or cancel.
        const Completion = union(enum) { request: anyerror!void, timer: std.Io.Cancelable!void, cancel: std.Io.Cancelable!void };
        var results: [3]Completion = undefined;
        var select = std.Io.Select(Completion).init(self.io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.timer, waitTimeout, .{ self.io, self.config.timeout_ms });
        try select.concurrent(.request, request, .{ self, allocator, messages, tools, sink, &cancel_socket });
        if (self.cancel) |cancel| try select.concurrent(.cancel, waitCancel, .{ cancel, self.io });
        switch (try select.await()) {
            .request => |result| try result,
            .timer => |result| {
                cancel_socket.abort(self.io);
                try result;
                return error.RequestTimeout;
            },
            .cancel => |result| {
                cancel_socket.abort(self.io);
                try result;
                return error.Canceled;
            },
        }
    }

    fn waitTimeout(io: std.Io, milliseconds: i64) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(milliseconds), .awake);
    }
    fn waitCancel(cancel: model.Cancel, io: std.Io) std.Io.Cancelable!void {
        try cancel.wait(io);
    }

    fn request(self: *Client, allocator: std.mem.Allocator, messages: []const model.Message, tools: []const model.ToolDefinition, sink: model.EventSink, cancel_socket: *model.CancelSocket) anyerror!void {
        const uri = try std.Uri.parse(self.config.endpoint);
        if (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) return error.InvalidEndpoint;
        if (uri.user != null or uri.password != null) return error.InvalidEndpoint;
        if (std.mem.indexOfAny(u8, self.config.api_key, "\r\n") != null) return error.InvalidCredential;
        try http_headers.validateAll(self.config.headers);
        const authorization = try std.fmt.allocPrint(allocator, "Bearer {s}", .{self.config.api_key});
        defer allocator.free(authorization);
        const auth_override = http_headers.get(self.config.headers, "authorization");
        const extra_headers = try allocator.alloc(std.http.Header, self.config.headers.len + 1);
        defer allocator.free(extra_headers);
        var extra_count: usize = 0;
        if (http_headers.get(self.config.headers, "accept") == null) {
            extra_headers[extra_count] = .{ .name = "accept", .value = "text/event-stream" };
            extra_count += 1;
        }
        for (self.config.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
            extra_headers[extra_count] = header;
            extra_count += 1;
        }
        const encoding_started = model.Timing.start(self.timing, self.io);
        const payload = try encodeRequest(allocator, self.config, messages, tools);
        model.Timing.finish(self.timing, self.io, encoding_started, "request_encode");
        defer allocator.free(payload);
        var decoder = Decoder.init(allocator, sink);
        decoder.supports_finish_reason = self.config.compat.supports_finish_reason;
        defer decoder.deinit();
        const transport_started = model.Timing.start(self.timing, self.io);
        http_transport.postSseWithFlags(allocator, self.io, .{
            .uri = uri,
            .authorization = if (auth_override) |value| value else if (self.config.api_key.len == 0) null else authorization,
            .extra_headers = extra_headers[0..extra_count],
            .payload = payload,
            .environ = self.environ,
            .proxy_policy = self.proxy_policy,
            .pool = self.http_pool,
            .cancel_socket = cancel_socket,
            .timing = self.timing,
        }, decoder.sseSink(), &decoder.done, &self.status, &self.retry_after_ms, &self.error_flags) catch |err| {
            if (self.environ) |env| {
                if (std.mem.eql(u8, env.get("ZPI_TRACE_PROVIDER") orelse "", "1")) {
                    // Only log static labels and counts. SSE payloads can contain private data.
                    var buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "[openai] error={s} event={d} stage={s} detail={s} bytes={d}\n", .{
                        @errorName(err), decoder.event_count, if (decoder.failed) decoder.stage else "transport", decoder.detail, decoder.total_bytes,
                    }) catch "";
                    std.Io.File.stderr().writeStreamingAll(self.io, msg) catch {};
                }
            }
            return err;
        };
        model.Timing.finish(self.timing, self.io, transport_started, "http_sse_transport");
    }
};

pub fn encodeRequest(allocator: std.mem.Allocator, config: Config, messages: []const model.Message, tools: []const model.ToolDefinition) ![]u8 {
    const projected = try model.projectSystemPrompt(allocator, messages);
    defer allocator.free(projected);
    try model.validateRequestImages(projected);
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(config.model_id);
    try json.objectField("stream");
    try json.write(true);
    if (config.compat.supports_store) {
        try json.objectField("store");
        try json.write(false);
    }
    if (config.compat.supports_usage_in_streaming) {
        try json.objectField("stream_options");
        try json.beginObject();
        try json.objectField("include_usage");
        try json.write(true);
        try json.endObject();
    }
    try json.objectField(@tagName(config.compat.max_tokens_field));
    try json.write(try context_budget.clampMaxTokens(allocator, projected, tools, config.context_window, config.max_tokens));
    if (config.temperature) |temperature| {
        if (!std.math.isFinite(temperature) or temperature < 0 or temperature > 2) return error.InvalidTemperature;
        try json.objectField("temperature");
        try json.write(temperature);
    }
    if (config.top_p) |top_p| {
        if (!std.math.isFinite(top_p) or top_p < 0 or top_p > 1) return error.InvalidTopP;
        try json.objectField("top_p");
        try json.write(top_p);
    }
    if (config.reasoning_effort_aliases.resolve(config.thinking_level)) |effort| {
        try json.objectField("reasoning_effort");
        try json.write(effort);
    }
    const emit_cache_key = config.prompt_cache and config.compat.supports_prompt_cache_key and config.prompt_cache_key != null and config.prompt_cache_key.?.len > 0;
    const emit_cache_retention = config.prompt_cache and config.compat.supports_prompt_cache_retention and config.prompt_cache_retention != null and config.prompt_cache_retention.?.len > 0;
    if (emit_cache_key) {
        try json.objectField("prompt_cache_key");
        try json.write(config.prompt_cache_key.?);
    }
    if (emit_cache_retention) {
        try json.objectField("prompt_cache_retention");
        try json.write(config.prompt_cache_retention.?);
    }
    try json.objectField("messages");
    try json.beginArray();
    var previous_role: ?model.Role = null;
    var pending_tool_images: std.ArrayList(model.Image) = .empty;
    defer pending_tool_images.deinit(allocator);
    for (projected) |message| {
        if (pending_tool_images.items.len > 0 and message.role != .tool_result) {
            try writeToolImagesUserMessage(&json, pending_tool_images.items);
            pending_tool_images.clearRetainingCapacity();
            previous_role = .user;
        }
        if (config.compat.requires_assistant_after_tool_result and previous_role == .tool_result and message.role == .user) {
            try writeAssistantBridge(&json);
        }
        try json.beginObject();
        try json.objectField("role");
        try json.write(if (message.role == .tool_result) "tool" else @tagName(message.role));
        if (message.role == .tool_result) {
            try json.objectField("tool_call_id");
            try json.write(message.tool_call_id orelse return error.MissingToolCallId);
            if (config.compat.requires_tool_result_name) {
                if (message.tool_name) |name| {
                    try json.objectField("name");
                    try json.write(name);
                }
            }
        }
        var text = std.ArrayList(u8).empty;
        defer text.deinit(allocator);
        var calls = std.ArrayList(model.ToolCall).empty;
        defer calls.deinit(allocator);
        var has_image = false;
        for (message.content) |content| switch (content) {
            .text => |part| try text.appendSlice(allocator, part),
            .tool_call => |call| {
                if (message.role != .assistant) return error.InvalidToolCallRole;
                try calls.append(allocator, call);
            },
            .image => has_image = true,
            // Chat Completions reasoning is plain text without a replay
            // signature. Keep it in the transcript for display, but do not
            // send it back: providers either ignore it or reject the field.
            // Signed/encrypted blocks belong to other adapters.
            .thinking => {},
        };
        if (has_image and message.role != .user and message.role != .tool_result) return error.InvalidImageRole;
        try json.objectField("content");
        if (has_image and message.role == .user) {
            try json.beginArray();
            if (text.items.len > 0) {
                try json.beginObject();
                try json.objectField("type");
                try json.write("text");
                try json.objectField("text");
                try json.write(text.items);
                try json.endObject();
            }
            for (message.content) |content| if (content == .image) try writeImagePart(&json, content.image);
            try json.endArray();
        } else if (calls.items.len > 0 and text.items.len == 0 and !config.compat.requires_non_null_assistant_content and !config.compat.requires_assistant_after_tool_result) try json.write(null) else try json.write(text.items);
        if (calls.items.len > 0) {
            try json.objectField("tool_calls");
            try json.beginArray();
            for (calls.items) |call| {
                if (call.arguments != .object) return error.InvalidToolArguments;
                try json.beginObject();
                try json.objectField("id");
                try json.write(call.id);
                try json.objectField("type");
                try json.write("function");
                try json.objectField("function");
                try json.beginObject();
                try json.objectField("name");
                try json.write(call.name);
                try json.objectField("arguments");
                const arguments = try std.json.Stringify.valueAlloc(allocator, call.arguments, .{});
                defer allocator.free(arguments);
                try json.write(arguments);
                try json.endObject();
                try json.endObject();
            }
            try json.endArray();
        }
        try json.endObject();
        if (has_image and message.role == .tool_result) {
            for (message.content) |content| if (content == .image) try pending_tool_images.append(allocator, content.image);
        }
        previous_role = message.role;
    }
    if (pending_tool_images.items.len > 0) {
        try writeToolImagesUserMessage(&json, pending_tool_images.items);
    }
    try json.endArray();
    if (tools.len > 0 or (config.compat.requires_tools_with_tool_history and hasToolHistory(projected))) {
        try json.objectField("tools");
        try json.beginArray();
        for (tools) |tool| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("function");
            try json.objectField("function");
            try json.beginObject();
            try json.objectField("name");
            try json.write(tool.name);
            try json.objectField("description");
            try json.write(tool.description);
            try json.objectField("parameters");
            try json.write(tool.parameters);
            try json.endObject();
            try json.endObject();
        }
        try json.endArray();
    }
    try writeExtraBody(&json, config.extra_body, emit_cache_key or !config.prompt_cache, emit_cache_retention or !config.prompt_cache);
    try json.endObject();
    return out.toOwnedSlice();
}

const max_extra_body_depth: usize = 32;

/// Strict RFC 8259 JSON number grammar validator for raw `.number_string`
/// values: rejects `+1`, `1_0`, leading zeros (`01`), whitespace, and `NaN`,
/// while accepting arbitrary-precision valid JSON numbers such as `1e400`.
fn isValidJsonNumber(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[i] == '-') {
        i += 1;
        if (i >= s.len) return false;
    }
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
    } else {
        return false;
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
        if (i == frac_start) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
        if (i == exp_start) return false;
    }
    return i == s.len;
}

fn validateExtraBodyValue(value: std.json.Value, depth: usize) !void {
    if (depth >= max_extra_body_depth) return error.InvalidExtraBody;
    switch (value) {
        .null, .bool, .integer, .string => {},
        .float => |f| if (!std.math.isFinite(f)) return error.InvalidExtraBody,
        .number_string => |s| if (!isValidJsonNumber(s)) return error.InvalidExtraBody,
        .array => |arr| for (arr.items) |item| try validateExtraBodyValue(item, depth + 1),
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| try validateExtraBodyValue(entry.value_ptr.*, depth + 1);
        },
    }
}

fn writeExtraBody(json: *std.json.Stringify, extra_body: ?std.json.Value, has_cache_key: bool, has_cache_retention: bool) !void {
    const body = extra_body orelse return;
    if (body != .object) return error.InvalidExtraBody;
    var it = body.object.iterator();
    while (it.next()) |entry| {
        if (isManagedRequestField(entry.key_ptr.*)) continue;
        if (has_cache_key and std.ascii.eqlIgnoreCase(entry.key_ptr.*, "prompt_cache_key")) continue;
        if (has_cache_retention and std.ascii.eqlIgnoreCase(entry.key_ptr.*, "prompt_cache_retention")) continue;
        try validateExtraBodyValue(entry.value_ptr.*, 1);
        try json.objectField(entry.key_ptr.*);
        try json.write(entry.value_ptr.*);
    }
}

fn isManagedRequestField(name: []const u8) bool {
    const managed = [_][]const u8{
        "model",
        "messages",
        "stream",
        "stream_options",
        "store",
        "max_tokens",
        "max_completion_tokens",
        "temperature",
        "top_p",
        "reasoning_effort",
        "tools",
        "tool_choice",
        "functions",
        "function_call",
    };
    for (managed) |managed_field| if (std.ascii.eqlIgnoreCase(name, managed_field)) return true;
    return false;
}

fn writeToolImagesUserMessage(json: *std.json.Stringify, images: []const model.Image) !void {
    try json.beginObject();
    try json.objectField("role");
    try json.write("user");
    try json.objectField("content");
    try json.beginArray();
    try json.beginObject();
    try json.objectField("type");
    try json.write("text");
    try json.objectField("text");
    try json.write("Attached image(s) returned by tool call:");
    try json.endObject();
    for (images) |img| try writeImagePart(json, img);
    try json.endArray();
    try json.endObject();
}

fn writeImagePart(json: *std.json.Stringify, image: anytype) !void {
    try image.validate();
    try json.beginObject();
    try json.objectField("type");
    try json.write("image_url");
    try json.objectField("image_url");
    try json.beginObject();
    try json.objectField("url");
    try image.writeBase64(json, true);
    try json.endObject();
    try json.endObject();
}

fn writeAssistantBridge(json: *std.json.Stringify) !void {
    try json.beginObject();
    try json.objectField("role");
    try json.write("assistant");
    try json.objectField("content");
    try json.write("I have processed the tool results.");
    try json.endObject();
}

const PendingCall = struct {
    wire_index: ?usize,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
    started: bool = false,
    emitted_arguments: usize = 0,
    fn deinit(self: *PendingCall, allocator: std.mem.Allocator) void {
        self.id.deinit(allocator);
        self.name.deinit(allocator);
        self.arguments.deinit(allocator);
    }
};

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    sink: model.EventSink,
    calls: std.ArrayList(PendingCall) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    started: bool = false,
    done: bool = false,
    failed: bool = false,
    finish_reason: ?model.StopReason = null,
    supports_finish_reason: bool = true,
    total_bytes: usize = 0,
    event_count: usize = 0,
    stage: []const u8 = "sse",
    detail: []const u8 = "-",

    pub fn init(allocator: std.mem.Allocator, sink: model.EventSink) Decoder {
        return .{ .allocator = allocator, .sink = sink };
    }
    pub fn deinit(self: *Decoder) void {
        for (self.calls.items) |*call| call.deinit(self.allocator);
        self.calls.deinit(self.allocator);
        self.thinking.deinit(self.allocator);
    }
    pub fn sseSink(self: *Decoder) sse.Sink {
        return .{ .context = self, .emit = onSse };
    }
    fn onSse(context: *anyopaque, event: sse.Event) anyerror!void {
        const self: *Decoder = @ptrCast(@alignCast(context));
        try self.feed(event.data);
    }
    fn emit(self: *Decoder, event: model.Event) !void {
        try self.sink.emit(self.sink.context, event);
    }
    pub fn feed(self: *Decoder, raw: []const u8) !void {
        if (self.failed) return error.DecoderFailed;
        // A finished stream is terminal. Ignore trailing events that proxies or
        // gateways emit after the terminal event.
        if (self.done) return;
        errdefer self.failed = true;
        self.event_count += 1;
        self.stage = "sse";
        if (self.total_bytes > 16 * 1024 * 1024 or raw.len > 16 * 1024 * 1024 - self.total_bytes) return error.ResponseTooLarge;
        self.total_bytes += raw.len;
        const data = std.mem.trim(u8, raw, " \r\n\t");
        if (data.len == 0) return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            self.stage = "done";
            const reason: model.StopReason = self.finish_reason orelse reason: {
                if (self.supports_finish_reason) return error.MissingFinishReason;
                // An explicit [DONE] still gates inference. EOF never reaches this path.
                break :reason if (self.calls.items.len > 0) .tool_use else .stop;
            };
            if (!self.started) return error.EmptyResponse;
            if (self.thinking.items.len > 0) try self.emit(.{ .thinking_block = .{ .text = self.thinking.items } });
            if (reason == .error_response) {
                // A failed response can contain partial calls. End the stream
                // without exposing them for dispatch.
                try self.emit(.{ .done = reason });
                self.done = true;
                return;
            }
            if (self.calls.items.len > 0 and reason != .tool_use) return error.IncompleteToolResponse;
            // Validate the whole batch before emitting completed calls. The
            // agent rejects the batch if any completed call has invalid arguments.
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var complete = try std.ArrayList(model.ToolCall).initCapacity(allocator, self.calls.items.len);
            for (self.calls.items) |call| {
                if (call.id.items.len == 0 or call.name.items.len == 0) {
                    if (reason == .length) {
                        try self.emit(.{ .done = .length });
                        self.done = true;
                        return;
                    }
                    return error.IncompleteToolCall;
                }
                for (complete.items) |prior| if (std.mem.eql(u8, prior.id, call.id.items)) return error.DuplicateToolCallId;
                const pending: model.ToolCall = .{ .id = call.id.items, .name = call.name.items, .arguments = .null };
                try complete.append(allocator, try pending.parseArguments(allocator, call.arguments.items));
            }
            if (reason == .tool_use and complete.items.len == 0) return error.IncompleteToolCall;
            for (complete.items, 0..) |call, index| try self.emit(.{ .tool_call_end = .{ .index = index, .call = call } });
            try self.emit(.{ .done = reason });
            self.done = true;
            return;
        }
        self.stage = "json";
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch |err| {
            self.detail = @errorName(err);
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidResponse;
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return error.InvalidResponse;
        if (field(root, "error") != null) return error.ProviderError;
        self.stage = "choices";
        if (field(root, "choices") == null and field(root, "usage") == null) {
            if (field(root, "type")) |kind| {
                if (kind == .string and std.mem.eql(u8, kind.string, "ping")) return;
            }
            return error.InvalidResponse;
        }
        if (!self.started) {
            try self.emit(.start);
            self.started = true;
        }
        self.stage = "usage";
        if (field(root, "usage")) |usage| {
            if (usage == .object) {
                const cached = if (usage.object.get("prompt_tokens_details")) |details|
                    (if (details == .object) try tokenCount(details, "cached_tokens") else 0)
                else
                    0;
                try self.emit(.{ .usage = .{
                    .input_tokens = try tokenCount(usage, "prompt_tokens"),
                    .output_tokens = try tokenCount(usage, "completion_tokens"),
                    .total_tokens = try tokenCount(usage, "total_tokens"),
                    .cache_read_tokens = cached,
                } });
            }
        }
        self.stage = "choices";
        const choices = field(root, "choices") orelse return; // usage-only trailer
        if (choices != .array or choices.array.items.len > 1) return error.InvalidResponse;
        for (choices.array.items) |choice| {
            if (choice != .object) return error.InvalidResponse;
            self.stage = "choices.index";
            // Some single-choice gateways omit index, especially on the last chunk.
            if (field(choice, "index")) |index| {
                if (index != .integer or index.integer != 0) return error.InvalidResponse;
            }
            self.stage = "choices.finish_reason";
            const finish = field(choice, "finish_reason");
            if (finish != null and finish.? != .string) return error.InvalidResponse;
            self.stage = "choices.delta";
            const delta = field(choice, "delta") orelse {
                // Finish-only frames may omit delta or explicitly set it to null.
                // Do not treat a non-streaming message as an empty completion.
                if (finish == null or field(choice, "message") != null) return error.InvalidResponse;
                try self.setFinish(finish.?.string);
                continue;
            };
            if (delta != .object) return error.InvalidResponse;
            if (self.finish_reason != null) {
                // Usage trailers may arrive after the terminal choice. Never
                // let those accounting-only chunks mutate conversational state.
                if (finish) |reason| try self.setFinish(reason.string);
                for ([_][]const u8{ "content", "reasoning_content", "reasoning", "reasoning_text", "tool_calls" }) |key| {
                    if (delta.object.get(key)) |v| {
                        if (!try isEmptyPostFinishField(key, v)) return error.DataAfterFinish;
                    }
                }
                continue;
            }
            self.stage = "delta.content";
            if (field(delta, "content")) |content| switch (content) {
                .string => if (content.string.len > 0) try self.emit(.{ .text_delta = content.string }),
                .array => |parts| for (parts.items) |part| {
                    if (part != .object) return error.InvalidResponse;
                    const kind = field(part, "type") orelse return error.InvalidResponse;
                    const text = field(part, "text") orelse return error.InvalidResponse;
                    if (kind != .string or !std.mem.eql(u8, kind.string, "text") or text != .string) return error.InvalidResponse;
                    if (text.string.len > 0) try self.emit(.{ .text_delta = text.string });
                },
                else => return error.InvalidResponse,
            };
            self.stage = "delta.reasoning";
            if (try reasoningDelta(delta)) |thinking| {
                // Chat Completions has no replayable signature for plain text
                // reasoning. Keep the full block so it survives session resume.
                try self.thinking.appendSlice(self.allocator, thinking);
                try self.emit(.{ .thinking_delta = thinking });
            }
            self.stage = "delta.tool_calls";
            if (field(delta, "tool_calls")) |calls| {
                if (calls != .array) return error.InvalidResponse;
                for (calls.array.items) |fragment| try self.appendCall(fragment);
            }
            if (finish) |reason| try self.setFinish(reason.string);
        }
    }

    fn setFinish(self: *Decoder, reason: []const u8) !void {
        const parsed = parseFinish(reason);
        if (self.finish_reason) |previous| if (parsed != previous) return error.DataAfterFinish;
        self.finish_reason = parsed;
    }

    // Some gateways repeat a stable call ID instead of a numeric index.
    // Never infer a slot from array position or the most recent call.
    fn callSlot(self: *Decoder, index: ?usize, id: []const u8) !usize {
        if (index == null and id.len == 0) return error.InvalidResponse;
        var match: ?usize = null;
        for (self.calls.items, 0..) |existing, slot| {
            const by_index = index != null and existing.wire_index == index;
            const by_id = id.len != 0 and std.mem.eql(u8, id, existing.id.items);
            if (!by_index and !by_id) continue;
            if (match != null or (index != null and existing.wire_index != null and !by_index))
                return error.DuplicateToolCallId;
            match = slot;
        }
        if (match) |slot| {
            if (index != null) self.calls.items[slot].wire_index = index;
            return slot;
        }
        if (self.calls.items.len >= 64) return error.InvalidToolIndex;
        try self.calls.append(self.allocator, .{ .wire_index = index });
        return self.calls.items.len - 1;
    }

    fn appendCall(self: *Decoder, value: std.json.Value) !void {
        self.stage = "tool_calls.index";
        if (value != .object) return error.InvalidResponse;
        const index: ?usize = if (field(value, "index")) |v| blk: {
            if (v != .integer or v.integer < 0 or v.integer >= 64) return error.InvalidToolIndex;
            break :blk @intCast(v.integer);
        } else null;
        self.stage = "tool_calls.id";
        const id = if (field(value, "id")) |v| (if (v == .string) v.string else return error.InvalidResponse) else "";
        self.stage = "tool_calls.index";
        const slot_index = try self.callSlot(index, id);
        const call = &self.calls.items[slot_index];
        self.stage = "tool_calls.type";
        if (field(value, "type")) |kind| {
            if (kind != .string or !std.mem.eql(u8, kind.string, "function")) return error.UnsupportedToolType;
        }
        self.stage = "tool_calls.id";
        if (id.len != 0 and !std.mem.eql(u8, id, call.id.items)) {
            if (call.started) return error.InvalidResponse;
            try appendBounded(self.allocator, &call.id, id);
        }
        self.stage = "tool_calls.function";
        if (field(value, "function")) |function| {
            if (function != .object) return error.InvalidResponse;
            self.stage = "tool_calls.name";
            if (field(function, "name")) |name| {
                if (name != .string) return error.InvalidResponse;
                if (!std.mem.eql(u8, name.string, call.name.items)) try appendBounded(self.allocator, &call.name, name.string);
            }
            self.stage = "tool_calls.arguments";
            if (field(function, "arguments")) |arguments| {
                if (arguments != .string) return error.InvalidResponse;
                try appendBounded(self.allocator, &call.arguments, arguments.string);
            }
        }
        if (!call.started and call.id.items.len > 0 and call.name.items.len > 0) {
            try self.emit(.{ .tool_call_start = .{ .index = slot_index, .id = call.id.items, .name = call.name.items } });
            call.started = true;
        }
        if (call.started and call.arguments.items.len > call.emitted_arguments) {
            try self.emit(.{ .tool_call_delta = .{ .index = slot_index, .arguments_fragment = call.arguments.items[call.emitted_arguments..] } });
            call.emitted_arguments = call.arguments.items.len;
        }
    }
};

// Nullable optional fields are common in serialized SDK stream chunks.
fn field(obj: std.json.Value, key: []const u8) ?std.json.Value {
    const value = obj.object.get(key) orelse return null;
    return if (value == .null) null else value;
}

fn isEmptyPostFinishField(key: []const u8, v: std.json.Value) !bool {
    if (v == .null) return true;
    if (std.mem.eql(u8, key, "tool_calls")) {
        return v == .array and v.array.items.len == 0;
    }
    if (std.mem.eql(u8, key, "content")) {
        return switch (v) {
            .string => |s| s.len == 0,
            .array => |parts| blk: {
                for (parts.items) |part| {
                    if (part != .object) return error.InvalidResponse;
                    const kind = field(part, "type") orelse return error.InvalidResponse;
                    const text = field(part, "text") orelse return error.InvalidResponse;
                    if (kind != .string or !std.mem.eql(u8, kind.string, "text") or text != .string) return error.InvalidResponse;
                    if (text.string.len > 0) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }
    // reasoning_content / reasoning / reasoning_text
    return switch (v) {
        .string => |s| s.len == 0,
        .object => blk: {
            const text = field(v, "text") orelse return error.InvalidResponse;
            if (text != .string) return error.InvalidResponse;
            break :blk text.string.len == 0;
        },
        else => false,
    };
}

fn reasoningDelta(delta: std.json.Value) !?[]const u8 {
    // OpenAI-compatible servers disagree on the field name (`reasoning_content`
    // from DeepSeek/llama.cpp, `reasoning` from OpenRouter-style gateways and
    // some proxies, `reasoning_text` from a few others). Use the first
    // non-empty field so a server that mirrors the same text in several fields
    // never renders it twice.
    for ([_][]const u8{ "reasoning_content", "reasoning", "reasoning_text" }) |key| {
        const raw = field(delta, key) orelse continue;
        const value = if (raw == .object) field(raw, "text") orelse return error.InvalidResponse else raw;
        if (value != .string) return error.InvalidResponse;
        if (value.string.len > 0) return value.string;
    }
    return null;
}
fn appendBounded(allocator: std.mem.Allocator, list: *std.ArrayList(u8), value: []const u8) !void {
    if (list.items.len > 1024 * 1024 or value.len > 1024 * 1024 - list.items.len) return error.ToolCallTooLarge;
    try list.appendSlice(allocator, value);
}
fn hasToolHistory(messages: []const model.Message) bool {
    for (messages) |message| {
        if (message.role == .tool_result) return true;
        for (message.content) |part| if (part == .tool_call) return true;
    }
    return false;
}

fn parseFinish(value: []const u8) model.StopReason {
    if (std.mem.eql(u8, value, "stop") or std.mem.eql(u8, value, "end")) return .stop;
    if (std.mem.eql(u8, value, "tool_calls") or std.mem.eql(u8, value, "function_call")) return .tool_use;
    if (std.mem.eql(u8, value, "length")) return .length;
    // Provider failures such as content_filter and network_error, and unknown
    // reasons, all map to a failed completion.
    return .error_response;
}
fn tokenCount(value: std.json.Value, name: []const u8) !u64 {
    const number = value.object.get(name) orelse return 0;
    if (number != .integer or number.integer < 0) return error.InvalidUsage;
    return @intCast(number.integer);
}
