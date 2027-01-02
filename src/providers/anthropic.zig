//! Anthropic Messages text/tool subset. Unsupported content fails explicitly.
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

pub const CacheTtl = enum {
    @"5m",
    @"1h",

    pub fn parse(value: []const u8) ?CacheTtl {
        if (std.mem.eql(u8, value, "5m") or std.mem.eql(u8, value, "default")) return .@"5m";
        if (std.mem.eql(u8, value, "1h")) return .@"1h";
        return null;
    }
};

pub const ProxyPolicy = http_transport.ProxyPolicy;
pub const Config = struct {
    endpoint: []const u8,
    model_id: []const u8,
    api_key: []const u8,
    use_oauth_bearer: bool = false,
    headers: []const std.http.Header = &.{},
    max_tokens: u32 = 1024,
    context_window: u32 = 0,
    thinking_level: model.ThinkingLevel = .off,
    prompt_cache: bool = true,
    prompt_cache_ttl: CacheTtl = .@"5m",
    /// Optional stable prefix of the system prompt (e.g. core SYSTEM.md /
    /// built-in prompt before session-dynamic overlays). When matched on a
    /// `\n\n` boundary, `system` splits into 2 cached blocks so overlay edits
    /// do not invalidate the static base prompt cache.
    static_system_prefix: ?[]const u8 = null,
    timeout_ms: i64 = http_transport.default_request_timeout_ms,
};

fn thinkingBudget(level: model.ThinkingLevel) ?u32 {
    return switch (level) {
        .off => null,
        .minimal => 1024,
        .low => 2048,
        .medium => 8192,
        .high => 16384,
        .xhigh => 24576,
        .max => 32768,
    };
}

fn writeCacheControl(json: *std.json.Stringify, ttl: CacheTtl) !void {
    try json.objectField("cache_control");
    try json.beginObject();
    try json.objectField("type");
    try json.write("ephemeral");
    if (ttl == .@"1h") {
        try json.objectField("ttl");
        try json.write("1h");
    }
    try json.endObject();
}

fn lastCacheableContentIndex(content: []const model.Content) ?usize {
    var i = content.len;
    while (i > 0) {
        i -= 1;
        switch (content[i]) {
            .text, .image, .tool_call => return i,
            .thinking => {},
        }
    }
    return null;
}

fn findLastCacheableMessage(projected: []const model.Message) ?usize {
    var i = projected.len;
    while (i > 0) {
        i -= 1;
        const msg = projected[i];
        if (msg.role == .system) continue;
        if (msg.role == .tool_result) return i;
        if (lastCacheableContentIndex(msg.content) != null) return i;
    }
    return null;
}
pub const Client = struct {
    io: std.Io,
    config: Config,
    environ: ?*const std.process.Environ.Map = null,
    proxy_policy: ProxyPolicy = .system,
    http_pool: ?*http_transport.ConnectionPool = null,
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
    pub fn run(self: *Client, allocator: std.mem.Allocator, messages: []const model.Message, tools: []const model.ToolDefinition, sink: model.EventSink) !void {
        if (self.config.timeout_ms <= 0) return error.InvalidTimeout;
        if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        self.status = null;
        self.retry_after_ms = null;
        self.error_flags = .{};
        var cancel_socket: model.CancelSocket = .{};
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
        if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or uri.user != null or uri.password != null) return error.InvalidEndpoint;
        const is_oauth = self.config.use_oauth_bearer or std.mem.startsWith(u8, self.config.api_key, "sk-ant-oat");
        if (std.mem.indexOfAny(u8, self.config.api_key, "\r\n") != null) return error.InvalidCredential;
        try http_headers.validateAll(self.config.headers);
        const encoding_started = model.Timing.start(self.timing, self.io);
        const payload = try encodeRequest(allocator, self.config, messages, tools);
        model.Timing.finish(self.timing, self.io, encoding_started, "request_encode");
        defer allocator.free(payload);
        const accept_override = http_headers.get(self.config.headers, "accept");
        const api_key_override = http_headers.get(self.config.headers, "x-api-key");
        const auth_override = http_headers.get(self.config.headers, "authorization");
        const version_override = http_headers.get(self.config.headers, "anthropic-version");
        const beta_override = http_headers.get(self.config.headers, "anthropic-beta");
        const bearer_auth: ?[]u8 = if (is_oauth and auth_override == null and self.config.api_key.len > 0)
            try std.fmt.allocPrint(allocator, "Bearer {s}", .{self.config.api_key})
        else
            null;
        defer if (bearer_auth) |v| allocator.free(v);
        const merged_beta: ?[]u8 = if (is_oauth) blk: {
            if (beta_override) |existing| {
                if (std.mem.indexOf(u8, existing, "oauth-2025-04-20") != null) break :blk null;
                break :blk try std.fmt.allocPrint(allocator, "{s},oauth-2025-04-20", .{existing});
            }
            break :blk try allocator.dupe(u8, "oauth-2025-04-20");
        } else null;
        defer if (merged_beta) |v| allocator.free(v);

        const extra_headers = try allocator.alloc(std.http.Header, self.config.headers.len + 4);
        defer allocator.free(extra_headers);
        var header_count: usize = 0;
        if (accept_override) |value| {
            extra_headers[header_count] = .{ .name = "accept", .value = value };
        } else {
            extra_headers[header_count] = .{ .name = "accept", .value = "text/event-stream" };
        }
        header_count += 1;
        if (api_key_override) |value| {
            extra_headers[header_count] = .{ .name = "x-api-key", .value = value };
            header_count += 1;
        } else if (!is_oauth) {
            extra_headers[header_count] = .{ .name = "x-api-key", .value = self.config.api_key };
            header_count += 1;
        }
        if (version_override) |value| {
            extra_headers[header_count] = .{ .name = "anthropic-version", .value = value };
        } else {
            extra_headers[header_count] = .{ .name = "anthropic-version", .value = "2023-06-01" };
        }
        header_count += 1;
        if (merged_beta) |beta| {
            extra_headers[header_count] = .{ .name = "anthropic-beta", .value = beta };
            header_count += 1;
        } else if (beta_override) |beta| {
            extra_headers[header_count] = .{ .name = "anthropic-beta", .value = beta };
            header_count += 1;
        }
        for (self.config.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "accept") or
                std.ascii.eqlIgnoreCase(header.name, "x-api-key") or
                std.ascii.eqlIgnoreCase(header.name, "authorization") or
                std.ascii.eqlIgnoreCase(header.name, "anthropic-version") or
                std.ascii.eqlIgnoreCase(header.name, "anthropic-beta")) continue;
            extra_headers[header_count] = header;
            header_count += 1;
        }
        var decoder = Decoder.initWithTtl(allocator, sink, if (self.config.prompt_cache) self.config.prompt_cache_ttl else .@"5m");
        defer decoder.deinit();
        const transport_started = model.Timing.start(self.timing, self.io);
        try http_transport.postSseWithFlags(allocator, self.io, .{
            .uri = uri,
            .authorization = auth_override orelse bearer_auth,
            .extra_headers = extra_headers[0..header_count],
            .payload = payload,
            .environ = self.environ,
            .proxy_policy = self.proxy_policy,
            .pool = self.http_pool,
            .cancel_socket = cancel_socket,
            .timing = self.timing,
        }, decoder.sseSink(), &decoder.done, &self.status, &self.retry_after_ms, &self.error_flags);
        model.Timing.finish(self.timing, self.io, transport_started, "http_sse_transport");
    }
};

pub fn encodeRequest(a: std.mem.Allocator, config: Config, messages: []const model.Message, tools: []const model.ToolDefinition) ![]u8 {
    if (config.max_tokens == 0) return error.InvalidTokenLimit;
    const projected = try model.projectSystemPrompt(a, messages);
    defer a.free(projected);
    try model.validateRequestImages(projected);
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("model");
    try json.write(config.model_id);
    const clamped_max = try context_budget.clampMaxTokens(a, projected, tools, config.context_window, config.max_tokens);
    var effective_max_tokens = clamped_max;
    var active_thinking_budget: ?u32 = null;
    if (thinkingBudget(config.thinking_level)) |desired| {
        if (config.context_window == 0 and effective_max_tokens <= desired) {
            effective_max_tokens = desired + 1024;
            active_thinking_budget = desired;
        } else if (effective_max_tokens > 1024) {
            active_thinking_budget = @min(desired, effective_max_tokens - 1);
        }
    }
    const cache_msg_idx: ?usize = if (config.prompt_cache) findLastCacheableMessage(projected) else null;

    try json.objectField("max_tokens");
    try json.write(effective_max_tokens);
    if (active_thinking_budget) |budget| {
        try json.objectField("thinking");
        try json.beginObject();
        try json.objectField("type");
        try json.write("enabled");
        try json.objectField("budget_tokens");
        try json.write(budget);
        try json.endObject();
    }
    try json.objectField("stream");
    try json.write(true);
    var system: std.ArrayList(u8) = .empty;
    defer system.deinit(a);
    try json.objectField("messages");
    try json.beginArray();
    var pending_tool_uses: std.ArrayList([]const u8) = .empty;
    defer pending_tool_uses.deinit(a);
    var tool_result_count: usize = 0;
    var conversation_started = false;
    for (projected, 0..) |message, msg_idx| {
        if (message.role == .tool_result) {
            if (!conversation_started) return error.OrphanToolResult;
            conversation_started = true;
            if (message.tool_call_id == null) return error.MissingToolCallId;
            if (tool_result_count == 0) {
                try json.beginObject();
                try json.objectField("role");
                try json.write("user");
                try json.objectField("content");
                try json.beginArray();
            }
            try json.beginObject();
            try json.objectField("type");
            try json.write("tool_result");
            try json.objectField("tool_use_id");
            const tool_id = try checkedId(message.tool_call_id.?);
            var found = false;
            for (pending_tool_uses.items, 0..) |pending, i| if (std.mem.eql(u8, pending, tool_id)) {
                _ = pending_tool_uses.orderedRemove(i);
                found = true;
                break;
            };
            if (!found) return error.OrphanToolResult;
            try json.write(tool_id);
            try json.objectField("is_error");
            try json.write(message.is_error);
            try json.objectField("content");
            try writeTextContent(&json, message.content);
            if (cache_msg_idx != null and cache_msg_idx.? == msg_idx) try writeCacheControl(&json, config.prompt_cache_ttl);
            try json.endObject();
            tool_result_count += 1;
            continue;
        }
        if (tool_result_count > 0) {
            try json.endArray();
            try json.endObject();
            tool_result_count = 0;
        }
        if (pending_tool_uses.items.len > 0) return error.MissingToolResult;
        if (message.role == .system) {
            if (conversation_started) return error.MidConversationSystemUnsupported;
            for (message.content) |part| switch (part) {
                .text => |text| {
                    if (text.len == 0) continue;
                    if (system.items.len > 0) try system.appendSlice(a, "\n\n");
                    try system.appendSlice(a, text);
                },
                else => return error.UnsupportedContent,
            };
            continue;
        }
        conversation_started = true;
        if (message.role == .assistant) {
            for (message.content) |part| if (part == .tool_call) {
                if (part.tool_call.arguments != .object) return error.InvalidToolArguments;
                const tool_id = try checkedId(part.tool_call.id);
                for (pending_tool_uses.items) |prior| if (std.mem.eql(u8, prior, tool_id)) return error.DuplicateToolCallId;
                try pending_tool_uses.append(a, tool_id);
            };
        }
        const cache_part_idx: ?usize = if (cache_msg_idx != null and cache_msg_idx.? == msg_idx)
            lastCacheableContentIndex(message.content)
        else
            null;
        try json.beginObject();
        try json.objectField("role");
        try json.write(if (message.role == .assistant) "assistant" else "user");
        try json.objectField("content");
        try json.beginArray();
        for (message.content, 0..) |part, part_idx| {
            const mark_cache = cache_part_idx != null and cache_part_idx.? == part_idx;
            switch (part) {
                .text => |text| {
                    try json.beginObject();
                    try json.objectField("type");
                    try json.write("text");
                    try json.objectField("text");
                    try json.write(text);
                    if (mark_cache) try writeCacheControl(&json, config.prompt_cache_ttl);
                    try json.endObject();
                },
                .thinking => |thk| {
                    if (message.role != .assistant) return error.UnsupportedContent;
                    if (thk.redacted_data) |data| {
                        try json.beginObject();
                        try json.objectField("type");
                        try json.write("redacted_thinking");
                        try json.objectField("data");
                        try json.write(data);
                        try json.endObject();
                    } else if (thk.signature) |sig| {
                        if (sig.len > 0) {
                            try json.beginObject();
                            try json.objectField("type");
                            try json.write("thinking");
                            try json.objectField("thinking");
                            try json.write(thk.text);
                            try json.objectField("signature");
                            try json.write(sig);
                            try json.endObject();
                        }
                    }
                },
                .image => |image| {
                    if (message.role != .user) return error.InvalidImageRole;
                    try writeImageBlock(&json, image, mark_cache, config.prompt_cache_ttl);
                },
                .tool_call => |call| {
                    if (message.role != .assistant or call.arguments != .object) return error.InvalidToolArguments;
                    try json.beginObject();
                    try json.objectField("type");
                    try json.write("tool_use");
                    try json.objectField("id");
                    try json.write(try checkedId(call.id));
                    try json.objectField("name");
                    try json.write(call.name);
                    try json.objectField("input");
                    try json.write(call.arguments);
                    if (mark_cache) try writeCacheControl(&json, config.prompt_cache_ttl);
                    try json.endObject();
                },
            }
        }
        try json.endArray();
        try json.endObject();
    }
    if (tool_result_count > 0) {
        try json.endArray();
        try json.endObject();
    }
    if (pending_tool_uses.items.len != 0) return error.MissingToolResult;
    // Close array before writing top-level fields.
    try json.endArray();
    const has_non_ws_system = std.mem.trim(u8, system.items, " \t\r\n").len > 0;
    if (has_non_ws_system) {
        try json.objectField("system");
        if (config.prompt_cache) {
            try json.beginArray();
            const split_dynamic: ?struct { static: []const u8, dynamic: []const u8 } = blk: {
                const prefix = config.static_system_prefix orelse break :blk null;
                if (std.mem.trim(u8, prefix, " \t\r\n").len == 0) break :blk null;
                if (system.items.len <= prefix.len + 2) break :blk null;
                if (!std.mem.startsWith(u8, system.items, prefix)) break :blk null;
                if (!std.mem.startsWith(u8, system.items[prefix.len..], "\n\n")) break :blk null;
                const dyn = system.items[prefix.len + 2 ..];
                if (std.mem.trim(u8, dyn, " \t\r\n").len == 0) break :blk null;
                break :blk .{ .static = prefix, .dynamic = dyn };
            };
            if (split_dynamic) |parts| {
                // Block 1: static core prompt (survives dynamic overlay changes).
                try json.beginObject();
                try json.objectField("type");
                try json.write("text");
                try json.objectField("text");
                try json.write(parts.static);
                try writeCacheControl(&json, config.prompt_cache_ttl);
                try json.endObject();
                // Block 2: session-scoped overlays (project context, skills, plugins).
                try json.beginObject();
                try json.objectField("type");
                try json.write("text");
                try json.objectField("text");
                try json.write(parts.dynamic);
                try writeCacheControl(&json, config.prompt_cache_ttl);
                try json.endObject();
            } else {
                try json.beginObject();
                try json.objectField("type");
                try json.write("text");
                try json.objectField("text");
                try json.write(system.items);
                try writeCacheControl(&json, config.prompt_cache_ttl);
                try json.endObject();
            }
            try json.endArray();
        } else {
            try json.write(system.items);
        }
    }
    if (tools.len > 0) {
        try json.objectField("tools");
        try json.beginArray();
        for (tools, 0..) |tool, tool_idx| {
            try json.beginObject();
            try json.objectField("name");
            try json.write(tool.name);
            try json.objectField("description");
            try json.write(tool.description);
            try json.objectField("input_schema");
            try json.write(tool.parameters);
            if (config.prompt_cache and tool_idx + 1 == tools.len) try writeCacheControl(&json, config.prompt_cache_ttl);
            try json.endObject();
        }
        try json.endArray();
    }
    try json.endObject();
    return out.toOwnedSlice();
}
fn writeImageBlock(json: *std.json.Stringify, image: model.Image, mark_cache: bool, ttl: CacheTtl) !void {
    try json.beginObject();
    try json.objectField("type");
    try json.write("image");
    try json.objectField("source");
    try json.beginObject();
    try json.objectField("type");
    try json.write("base64");
    try json.objectField("media_type");
    try json.write(image.mime_type);
    try json.objectField("data");
    try image.writeBase64(json, false);
    try json.endObject();
    if (mark_cache) try writeCacheControl(json, ttl);
    try json.endObject();
}

fn writeTextContent(json: *std.json.Stringify, content: []const model.Content) !void {
    try json.beginArray();
    for (content) |part| switch (part) {
        .text => |text| {
            try json.beginObject();
            try json.objectField("type");
            try json.write("text");
            try json.objectField("text");
            try json.write(text);
            try json.endObject();
        },
        .image => |image| try writeImageBlock(json, image, false, .@"5m"),
        else => return error.UnsupportedContent,
    };
    try json.endArray();
}
fn checkedId(id: []const u8) ![]const u8 {
    // Reject foreign IDs rather than mapping multiple IDs onto one value.
    if (!validId(id)) return error.InvalidToolCallId;
    return id;
}
fn field(v: std.json.Value, key: []const u8) !std.json.Value {
    if (v != .object) return error.InvalidResponse;
    return v.object.get(key) orelse error.InvalidResponse;
}
fn str(v: std.json.Value) ![]const u8 {
    if (v != .string) return error.InvalidResponse;
    return v.string;
}
fn uint(v: std.json.Value) !u64 {
    return switch (v) {
        .integer => |number| if (number < 0) error.InvalidUsage else @intCast(number),
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch error.InvalidUsage,
        else => error.InvalidUsage,
    };
}
fn blockIndex(value: std.json.Value) !usize {
    const index = uint(value) catch return error.InvalidBlockIndex;
    if (index >= 256) return error.InvalidBlockIndex;
    return @intCast(index);
}
const Block = union(enum) {
    text,
    thinking: struct { text: std.ArrayList(u8), signature: std.ArrayList(u8) },
    redacted_thinking: struct { data: []u8 },
    tool: struct { id: []u8, name: []u8, args: std.ArrayList(u8), initial: []u8 },
};
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    sink: model.EventSink,
    blocks: std.ArrayList(?Block) = .empty,
    started: bool = false,
    done: bool = false,
    failed: bool = false,
    reason: ?model.StopReason = null,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    cache_write_1h: u64 = 0,
    saw_cache_creation_breakdown: bool = false,
    request_ttl: CacheTtl = .@"5m",
    bytes: usize = 0,
    ended_blocks: [256]bool = @splat(false),
    pub fn init(a: std.mem.Allocator, sink: model.EventSink) Decoder {
        return .{ .allocator = a, .sink = sink };
    }
    pub fn initWithTtl(a: std.mem.Allocator, sink: model.EventSink, ttl: CacheTtl) Decoder {
        return .{ .allocator = a, .sink = sink, .request_ttl = ttl };
    }
    pub fn deinit(self: *Decoder) void {
        for (self.blocks.items) |*maybe| if (maybe.*) |*b| switch (b.*) {
            .text => {},
            .thinking => |*t| {
                t.text.deinit(self.allocator);
                t.signature.deinit(self.allocator);
            },
            .redacted_thinking => |r| self.allocator.free(r.data),
            .tool => |*x| {
                self.allocator.free(x.id);
                self.allocator.free(x.name);
                self.allocator.free(x.initial);
                x.args.deinit(self.allocator);
            },
        };
        self.blocks.deinit(self.allocator);
    }
    pub fn sseSink(self: *Decoder) sse.Sink {
        return .{ .context = self, .emit = onSse };
    }
    fn onSse(ctx: *anyopaque, event: sse.Event) anyerror!void {
        const self: *Decoder = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, event.event, "error")) {
            self.failed = true;
            return error.ProviderError;
        }
        if (std.mem.eql(u8, event.event, "ping")) return;
        if (!std.mem.eql(u8, event.event, "message") and !knownEvent(event.event)) return;
        const event_name = if (std.mem.eql(u8, event.event, "message")) "" else event.event;
        try self.feed(event_name, event.data);
    }
    fn emit(self: *Decoder, event: model.Event) !void {
        try self.sink.emit(self.sink.context, event);
    }
    pub fn feed(self: *Decoder, event_name: []const u8, data: []const u8) !void {
        if (self.failed) return error.DecoderFailed;
        // A finished stream is terminal. Ignore trailing events that proxies or
        // gateways emit after the terminal event.
        if (self.done) return;
        errdefer self.failed = true;
        if (self.bytes > 16 * 1024 * 1024 or data.len > 16 * 1024 * 1024 - self.bytes) return error.ResponseTooLarge;
        self.bytes += data.len;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{ .parse_numbers = false }) catch return error.InvalidResponse;
        defer parsed.deinit();
        const root = parsed.value;
        const kind = try str(try field(root, "type"));
        if (event_name.len > 0 and !std.mem.eql(u8, event_name, kind)) return error.EventTypeMismatch;
        if (std.mem.eql(u8, kind, "error")) return error.ProviderError;
        if (!self.started and !std.mem.eql(u8, kind, "message_start")) return error.MissingMessageStart;
        if (self.reason != null and !std.mem.eql(u8, kind, "message_stop")) return error.DataAfterFinish;
        if (std.mem.eql(u8, kind, "message_start")) {
            if (self.started) return error.DuplicateMessageStart;
            self.started = true;
            try self.emit(.start);
            const message = try field(root, "message");
            const usage = try field(message, "usage");
            try self.updateUsage(usage);
        } else if (std.mem.eql(u8, kind, "content_block_start")) {
            if (!self.started) return error.MissingMessageStart;
            const idx = try blockIndex(try field(root, "index"));
            while (self.blocks.items.len <= idx) try self.blocks.append(self.allocator, null);
            if (self.blocks.items[idx] != null) return error.BlockAlreadyOpen;
            const block = try field(root, "content_block");
            const block_type = try str(try field(block, "type"));
            if (std.mem.eql(u8, block_type, "text")) {
                const text = try str(try field(block, "text"));
                self.blocks.items[idx] = .text;
                if (text.len > 0) try self.emit(.{ .text_delta = text });
            } else if (std.mem.eql(u8, block_type, "thinking")) {
                var thk_text: std.ArrayList(u8) = .empty;
                errdefer thk_text.deinit(self.allocator);
                var thk_sig: std.ArrayList(u8) = .empty;
                errdefer thk_sig.deinit(self.allocator);
                if (block.object.get("thinking")) |tv| {
                    const initial = try str(tv);
                    if (initial.len > 0) try appendBounded(self.allocator, &thk_text, initial);
                }
                if (block.object.get("signature")) |sv| {
                    const initial_sig = try str(sv);
                    if (initial_sig.len > 0) try appendBounded(self.allocator, &thk_sig, initial_sig);
                }
                self.blocks.items[idx] = .{ .thinking = .{ .text = thk_text, .signature = thk_sig } };
                if (self.blocks.items[idx].?.thinking.text.items.len > 0) {
                    try self.emit(.{ .thinking_delta = self.blocks.items[idx].?.thinking.text.items });
                }
            } else if (std.mem.eql(u8, block_type, "redacted_thinking")) {
                const data_str = try str(try field(block, "data"));
                if (data_str.len > 1024 * 1024) return error.ResponseTooLarge;
                const duped = try self.allocator.dupe(u8, data_str);
                self.blocks.items[idx] = .{ .redacted_thinking = .{ .data = duped } };
            } else if (std.mem.eql(u8, block_type, "tool_use")) {
                const raw_id = try str(try field(block, "id"));
                const raw_name = try str(try field(block, "name"));
                if (!validId(raw_id) or raw_name.len == 0) return error.InvalidToolCall;
                const input = try field(block, "input");
                const owned = blk: {
                    const id = try self.allocator.dupe(u8, raw_id);
                    errdefer self.allocator.free(id);
                    const name = try self.allocator.dupe(u8, raw_name);
                    errdefer self.allocator.free(name);
                    const initial = try std.json.Stringify.valueAlloc(self.allocator, input, .{});
                    break :blk Block{ .tool = .{ .id = id, .name = name, .args = .empty, .initial = initial } };
                };
                self.blocks.items[idx] = owned;
                try self.emit(.{ .tool_call_start = .{ .index = idx, .id = owned.tool.id, .name = owned.tool.name } });
            } else return error.UnsupportedContent;
        } else if (std.mem.eql(u8, kind, "content_block_delta")) {
            const idx = try blockIndex(try field(root, "index"));
            if (idx >= self.blocks.items.len or self.blocks.items[idx] == null or self.ended_blocks[idx]) return error.UnknownBlock;
            const delta = try field(root, "delta");
            const delta_type = try str(try field(delta, "type"));
            switch (self.blocks.items[idx].?) {
                .text => {
                    if (!std.mem.eql(u8, delta_type, "text_delta")) return error.InvalidBlockDelta;
                    try self.emit(.{ .text_delta = try str(try field(delta, "text")) });
                },
                .thinking => |*t| {
                    if (std.mem.eql(u8, delta_type, "thinking_delta")) {
                        const fragment = try str(try field(delta, "thinking"));
                        try appendBounded(self.allocator, &t.text, fragment);
                        if (fragment.len > 0) try self.emit(.{ .thinking_delta = fragment });
                    } else if (std.mem.eql(u8, delta_type, "signature_delta")) {
                        const sig_frag = try str(try field(delta, "signature"));
                        try appendBounded(self.allocator, &t.signature, sig_frag);
                    } else return error.InvalidBlockDelta;
                },
                .redacted_thinking => return error.InvalidBlockDelta,
                .tool => |*b| {
                    if (!std.mem.eql(u8, delta_type, "input_json_delta")) return error.InvalidBlockDelta;
                    if (b.args.items.len == 0 and !std.mem.eql(u8, b.initial, "{}")) return error.ConflictingToolInput;
                    const fragment = try str(try field(delta, "partial_json"));
                    try appendBounded(self.allocator, &b.args, fragment);
                    try self.emit(.{ .tool_call_delta = .{ .index = idx, .arguments_fragment = fragment } });
                },
            }
        } else if (std.mem.eql(u8, kind, "content_block_stop")) {
            const idx = try blockIndex(try field(root, "index"));
            if (idx >= self.blocks.items.len or self.blocks.items[idx] == null or self.ended_blocks[idx]) return error.UnknownBlock;
            // Keep data until message_stop so all calls are validated atomically.
            self.ended_blocks[idx] = true;
        } else if (std.mem.eql(u8, kind, "message_delta")) {
            const delta = try field(root, "delta");
            if (delta != .object) return error.InvalidResponse;
            if (delta.object.get("stop_reason")) |stop| {
                if (stop != .null) self.reason = try parseStop(try str(stop));
            }
            if (root.object.get("usage")) |usage| try self.updateUsage(usage);
        } else if (std.mem.eql(u8, kind, "message_stop")) {
            if (!self.started) return error.MissingMessageStart;
            const reason = self.reason orelse return error.MissingStopReason;
            if (reason == .error_response) return error.ProviderRefusal;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var calls: std.ArrayList(model.ToolCall) = .empty;
            for (self.blocks.items, 0..) |maybe, block_index| {
                if (maybe) |block| switch (block) {
                    .tool => |tool| {
                        if (!self.ended_blocks[block_index]) return error.UnclosedBlock;
                        for (calls.items) |prior| if (std.mem.eql(u8, prior.id, tool.id)) return error.DuplicateToolCallId;
                        const arguments = if (tool.args.items.len > 0) tool.args.items else tool.initial;
                        const pending: model.ToolCall = .{ .id = tool.id, .name = tool.name, .arguments = .null };
                        try calls.append(a, try pending.parseArguments(a, arguments));
                    },
                    .text, .thinking, .redacted_thinking => if (!self.ended_blocks[block_index]) return error.UnclosedBlock,
                };
            }
            if (reason == .tool_use and calls.items.len == 0) return error.MissingToolCalls;
            if (calls.items.len > 0 and reason != .tool_use) return error.InvalidStopReason;
            for (self.blocks.items) |maybe| {
                if (maybe) |block| switch (block) {
                    .thinking => |t| try self.emit(.{ .thinking_block = .{
                        .text = t.text.items,
                        .signature = if (t.signature.items.len > 0) t.signature.items else null,
                    } }),
                    .redacted_thinking => |r| try self.emit(.{ .thinking_block = .{
                        .text = "",
                        .redacted_data = r.data,
                    } }),
                    else => {},
                };
            }
            var call_index: usize = 0;
            for (self.blocks.items, 0..) |maybe, block_index| {
                if (maybe) |block| if (block == .tool) {
                    try self.emit(.{ .tool_call_end = .{ .index = block_index, .call = calls.items[call_index] } });
                    call_index += 1;
                };
            }
            try self.emit(.{ .done = reason });
            self.done = true;
        } else return error.UnsupportedEvent;
    }
    fn updateUsage(self: *Decoder, value: std.json.Value) !void {
        if (value != .object) return error.InvalidUsage;
        const keys = [_][]const u8{ "input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens" };
        const targets = [_]*u64{ &self.input_tokens, &self.output_tokens, &self.cache_read, &self.cache_write };
        for (keys, targets) |key, target| {
            if (value.object.get(key)) |v| if (v != .null) {
                target.* = try uint(v);
            };
        }
        if (value.object.get("cache_creation")) |cc| if (cc == .object) {
            self.saw_cache_creation_breakdown = true;
            if (cc.object.get("ephemeral_1h_input_tokens")) |v1h| if (v1h != .null) {
                self.cache_write_1h = try uint(v1h);
            };
        };
        const effective_write_1h = if (self.saw_cache_creation_breakdown)
            @min(self.cache_write_1h, self.cache_write)
        else if (self.request_ttl == .@"1h")
            self.cache_write
        else
            0;
        try self.emit(.{ .usage = .{
            .input_tokens = self.input_tokens,
            .output_tokens = self.output_tokens,
            .total_tokens = self.input_tokens +| self.output_tokens +| self.cache_read +| self.cache_write,
            .cache_read_tokens = self.cache_read,
            .cache_write_tokens = self.cache_write,
            .cache_write_1h_tokens = effective_write_1h,
        } });
    }
};
fn knownEvent(name: []const u8) bool {
    inline for (.{ "message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}
fn appendBounded(a: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) !void {
    if (list.items.len > 1024 * 1024 or text.len > 1024 * 1024 - list.items.len) return error.ToolCallTooLarge;
    try list.appendSlice(a, text);
}
fn parseStop(stop: []const u8) !model.StopReason {
    if (std.mem.eql(u8, stop, "end_turn") or std.mem.eql(u8, stop, "stop_sequence") or std.mem.eql(u8, stop, "pause_turn")) return .stop;
    if (std.mem.eql(u8, stop, "max_tokens")) return .length;
    if (std.mem.eql(u8, stop, "tool_use")) return .tool_use;
    if (std.mem.eql(u8, stop, "refusal") or std.mem.eql(u8, stop, "sensitive")) return .error_response;
    return error.UnsupportedStopReason;
}
