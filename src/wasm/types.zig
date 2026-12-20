//! Owned data types, provider stream decoders, and small JSON/identifier helpers
//! for the sans-I/O `wasm_core` kernel.
const std = @import("std");
const model = @import("model");
const sse = @import("sse");
const openai = @import("openai");
const openai_responses = @import("openai_responses");
const anthropic = @import("anthropic");
const gemini = @import("gemini");

pub const ProviderKind = enum {
    openai,
    openai_responses,
    anthropic,
    gemini,

    pub fn parse(name: []const u8) ?ProviderKind {
        if (std.mem.eql(u8, name, "openai") or std.mem.eql(u8, name, "openai-chat")) return .openai;
        if (std.mem.eql(u8, name, "openai-responses") or std.mem.eql(u8, name, "openai_responses")) return .openai_responses;
        if (std.mem.eql(u8, name, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, name, "gemini") or std.mem.eql(u8, name, "google")) return .gemini;
        return null;
    }

    pub fn wireName(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai => "openai",
            .openai_responses => "openai-responses",
            .anthropic => "anthropic",
            .gemini => "gemini",
        };
    }
};

pub const Phase = enum {
    idle,
    needs_request,
    needs_compaction_request,
    streaming,
    needs_tool_results,
    done,
};

pub const PendingCompaction = struct {
    cut_index: usize,
    summarize_start: usize,
    manual: bool,
    instructions: ?[]u8 = null,

    pub fn deinit(self: *PendingCompaction, a: std.mem.Allocator) void {
        if (self.instructions) |s| a.free(s);
    }
};

pub const OwnedToolDef = struct {
    name: []u8,
    description: []u8,
    parameters_parsed: std.json.Parsed(std.json.Value),
    builtin_context: bool = false,
    namespace: ?[]u8 = null,

    pub fn deinit(self: *OwnedToolDef, a: std.mem.Allocator) void {
        a.free(self.name);
        a.free(self.description);
        self.parameters_parsed.deinit();
        if (self.namespace) |ns| a.free(ns);
    }

    pub fn asModel(self: *const OwnedToolDef) model.ToolDefinition {
        return .{
            .name = self.name,
            .description = self.description,
            .parameters = self.parameters_parsed.value,
        };
    }
};

pub const OwnedToolCall = struct {
    id: []u8,
    name: []u8,
    arguments_json: []u8,
    arguments_parsed: std.json.Parsed(std.json.Value),
    thought_signature: ?[]u8 = null,

    pub fn deinit(self: *OwnedToolCall, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.name);
        a.free(self.arguments_json);
        self.arguments_parsed.deinit();
        if (self.thought_signature) |sig| a.free(sig);
    }

    pub fn asModel(self: *const OwnedToolCall) model.ToolCall {
        return .{
            .id = self.id,
            .name = self.name,
            .arguments = self.arguments_parsed.value,
            .thought_signature = self.thought_signature,
        };
    }
};

pub const OwnedThinking = struct {
    text: []u8,
    signature: ?[]u8 = null,
    redacted_data: ?[]u8 = null,
    item_id: ?[]u8 = null,
    encrypted_content: ?[]u8 = null,

    pub fn deinit(self: *OwnedThinking, a: std.mem.Allocator) void {
        a.free(self.text);
        if (self.signature) |v| a.free(v);
        if (self.redacted_data) |v| a.free(v);
        if (self.item_id) |v| a.free(v);
        if (self.encrypted_content) |v| a.free(v);
    }
};

pub const OwnedImage = struct {
    bytes: []u8,
    mime_type: []u8,

    pub fn deinit(self: *OwnedImage, a: std.mem.Allocator) void {
        a.free(self.bytes);
        a.free(self.mime_type);
    }
};

pub const OwnedMessage = struct {
    role: model.Role,
    texts: std.ArrayList([]u8) = .empty,
    thinkings: std.ArrayList(OwnedThinking) = .empty,
    images: std.ArrayList(OwnedImage) = .empty,
    tool_calls: std.ArrayList(OwnedToolCall) = .empty,
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
    is_error: bool = false,

    pub fn deinit(self: *OwnedMessage, a: std.mem.Allocator) void {
        for (self.texts.items) |t| a.free(t);
        self.texts.deinit(a);
        for (self.thinkings.items) |*th| th.deinit(a);
        self.thinkings.deinit(a);
        for (self.images.items) |*img| img.deinit(a);
        self.images.deinit(a);
        for (self.tool_calls.items) |*tc| tc.deinit(a);
        self.tool_calls.deinit(a);
        if (self.tool_call_id) |v| a.free(v);
        if (self.tool_name) |v| a.free(v);
    }

    pub fn buildModelContent(self: *const OwnedMessage, a: std.mem.Allocator) ![]model.Content {
        const total = self.texts.items.len + self.thinkings.items.len + self.images.items.len + self.tool_calls.items.len;
        const parts = try a.alloc(model.Content, total);
        var idx: usize = 0;
        for (self.thinkings.items) |th| {
            parts[idx] = .{ .thinking = .{
                .text = th.text,
                .signature = th.signature,
                .redacted_data = th.redacted_data,
                .item_id = th.item_id,
                .encrypted_content = th.encrypted_content,
            } };
            idx += 1;
        }
        for (self.texts.items) |t| {
            parts[idx] = .{ .text = t };
            idx += 1;
        }
        for (self.images.items) |img| {
            parts[idx] = .{ .image = .{ .bytes = img.bytes, .mime_type = img.mime_type } };
            idx += 1;
        }
        for (self.tool_calls.items) |*tc| {
            parts[idx] = .{ .tool_call = tc.asModel() };
            idx += 1;
        }
        return parts;
    }
};

pub const PendingHostCall = struct {
    id: []u8,
    name: []u8,
    arguments_json: []u8,
    fulfilled: bool = false,

    pub fn deinit(self: *PendingHostCall, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.name);
        a.free(self.arguments_json);
    }
};

pub const ProviderDecoder = union(ProviderKind) {
    openai: openai.Decoder,
    openai_responses: openai_responses.Decoder,
    anthropic: anthropic.Decoder,
    gemini: gemini.Decoder,

    pub fn deinit(self: *ProviderDecoder) void {
        switch (self.*) {
            inline else => |*d| d.deinit(),
        }
    }

    pub fn sseSink(self: *ProviderDecoder) sse.Sink {
        return switch (self.*) {
            inline else => |*d| d.sseSink(),
        };
    }

    pub fn isDone(self: *const ProviderDecoder) bool {
        return switch (self.*) {
            inline else => |*d| d.done,
        };
    }
};

pub const StreamState = struct {
    allocator: std.mem.Allocator,
    sse_decoder: sse.Decoder,
    provider_decoder: ProviderDecoder,
    text_buf: std.ArrayList(u8) = .empty,
    thinking_buf: std.ArrayList(u8) = .empty,
    thinking_blocks: std.ArrayList(OwnedThinking) = .empty,
    tool_calls: std.ArrayList(OwnedToolCall) = .empty,
    turn_usage: model.Usage = .{},
    stop_reason: ?model.StopReason = null,
    /// Per-feed JSON events array builder (reset each `feedSse` call).
    events_json: std.ArrayList(u8) = .empty,
    events_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, kind: ProviderKind, supports_finish_reason: bool) !*StreamState {
        const self = try allocator.create(StreamState);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .sse_decoder = sse.Decoder.init(allocator, 4 * 1024 * 1024),
            .provider_decoder = undefined,
        };
        const sink: model.EventSink = .{ .context = self, .emit = onModelEvent };
        self.provider_decoder = switch (kind) {
            .openai => blk: {
                var d = openai.Decoder.init(allocator, sink);
                d.supports_finish_reason = supports_finish_reason;
                break :blk .{ .openai = d };
            },
            .openai_responses => .{ .openai_responses = openai_responses.Decoder.init(allocator, sink) },
            .anthropic => .{ .anthropic = anthropic.Decoder.init(allocator, sink) },
            .gemini => .{ .gemini = gemini.Decoder.init(allocator, sink) },
        };
        return self;
    }

    pub fn deinit(self: *StreamState) void {
        const a = self.allocator;
        self.sse_decoder.deinit();
        self.provider_decoder.deinit();
        self.text_buf.deinit(a);
        self.thinking_buf.deinit(a);
        for (self.thinking_blocks.items) |*th| th.deinit(a);
        self.thinking_blocks.deinit(a);
        for (self.tool_calls.items) |*tc| tc.deinit(a);
        self.tool_calls.deinit(a);
        self.events_json.deinit(a);
        a.destroy(self);
    }

    pub fn appendEventJson(self: *StreamState, event: model.Event) !void {
        var out = std.Io.Writer.Allocating.init(self.allocator);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("type");
        switch (event) {
            .start => try json.write("start"),
            .text_delta => |t| {
                try json.write("text_delta");
                try json.objectField("text");
                try json.write(t);
            },
            .thinking_delta => |t| {
                try json.write("thinking_delta");
                try json.objectField("text");
                try json.write(t);
            },
            .thinking_block => |tb| {
                try json.write("thinking_block");
                try json.objectField("text");
                try json.write(tb.text);
            },
            .tool_call_start => |tc| {
                try json.write("tool_call_start");
                try json.objectField("index");
                try json.write(tc.index);
                try json.objectField("id");
                try json.write(tc.id);
                try json.objectField("name");
                try json.write(tc.name);
            },
            .tool_call_delta => |tc| {
                try json.write("tool_call_delta");
                try json.objectField("index");
                try json.write(tc.index);
                try json.objectField("arguments_fragment");
                try json.write(tc.arguments_fragment);
            },
            .tool_call_end => |tc| {
                try json.write("tool_call_end");
                try json.objectField("index");
                try json.write(tc.index);
                try json.objectField("id");
                try json.write(tc.call.id);
                try json.objectField("name");
                try json.write(tc.call.name);
                try json.objectField("arguments");
                try json.write(tc.call.arguments);
            },
            .usage => |u| {
                try json.write("usage");
                try json.objectField("input_tokens");
                try json.write(u.input_tokens);
                try json.objectField("output_tokens");
                try json.write(u.output_tokens);
                try json.objectField("total_tokens");
                try json.write(u.total_tokens);
                try json.objectField("cache_read_tokens");
                try json.write(u.cache_read_tokens);
                try json.objectField("cache_write_tokens");
                try json.write(u.cache_write_tokens);
            },
            .done => |reason| {
                try json.write("done");
                try json.objectField("stop_reason");
                try json.write(@tagName(reason));
            },
        }
        try json.endObject();

        if (self.events_count > 0) try self.events_json.append(self.allocator, ',');
        try self.events_json.appendSlice(self.allocator, out.written());
        self.events_count += 1;
    }

    pub fn onModelEvent(context: *anyopaque, event: model.Event) anyerror!void {
        const self: *StreamState = @ptrCast(@alignCast(context));
        const a = self.allocator;
        switch (event) {
            .start => {},
            .text_delta => |t| try self.text_buf.appendSlice(a, t),
            .thinking_delta => |t| try self.thinking_buf.appendSlice(a, t),
            .thinking_block => |tb| {
                const owned: OwnedThinking = .{
                    .text = try a.dupe(u8, tb.text),
                    .signature = if (tb.signature) |s| try a.dupe(u8, s) else null,
                    .redacted_data = if (tb.redacted_data) |s| try a.dupe(u8, s) else null,
                    .item_id = if (tb.item_id) |s| try a.dupe(u8, s) else null,
                    .encrypted_content = if (tb.encrypted_content) |s| try a.dupe(u8, s) else null,
                };
                try self.thinking_blocks.append(a, owned);
            },
            .tool_call_start, .tool_call_delta => {},
            .tool_call_end => |tc| {
                var args_out = std.Io.Writer.Allocating.init(a);
                defer args_out.deinit();
                var json: std.json.Stringify = .{ .writer = &args_out.writer };
                try json.write(tc.call.arguments);
                const args_json = try a.dupe(u8, args_out.written());
                errdefer a.free(args_json);
                const parsed = try std.json.parseFromSlice(std.json.Value, a, args_json, .{ .parse_numbers = false });
                errdefer parsed.deinit();
                const id = try a.dupe(u8, tc.call.id);
                errdefer a.free(id);
                const name = try a.dupe(u8, tc.call.name);
                errdefer a.free(name);
                const sig = if (tc.call.thought_signature) |s| try a.dupe(u8, s) else null;
                errdefer if (sig) |s| a.free(s);
                try self.tool_calls.append(a, .{
                    .id = id,
                    .name = name,
                    .arguments_json = args_json,
                    .arguments_parsed = parsed,
                    .thought_signature = sig,
                });
            },
            .usage => |u| {
                if (u.input_tokens > 0) self.turn_usage.input_tokens = u.input_tokens;
                if (u.output_tokens > 0) self.turn_usage.output_tokens = u.output_tokens;
                if (u.total_tokens > 0) self.turn_usage.total_tokens = u.total_tokens;
                if (u.cache_read_tokens > 0) self.turn_usage.cache_read_tokens = u.cache_read_tokens;
                if (u.cache_write_tokens > 0) self.turn_usage.cache_write_tokens = u.cache_write_tokens;
            },
            .done => |reason| self.stop_reason = reason,
        }
        try self.appendEventJson(event);
    }
};

pub fn cloneOwnedMessage(a: std.mem.Allocator, src: *const OwnedMessage) !OwnedMessage {
    var dst: OwnedMessage = .{
        .role = src.role,
        .tool_call_id = if (src.tool_call_id) |s| try a.dupe(u8, s) else null,
        .tool_name = if (src.tool_name) |s| try a.dupe(u8, s) else null,
        .is_error = src.is_error,
    };
    errdefer dst.deinit(a);
    for (src.texts.items) |t| try dst.texts.append(a, try a.dupe(u8, t));
    for (src.thinkings.items) |th| {
        try dst.thinkings.append(a, .{
            .text = try a.dupe(u8, th.text),
            .signature = if (th.signature) |s| try a.dupe(u8, s) else null,
            .redacted_data = if (th.redacted_data) |s| try a.dupe(u8, s) else null,
            .item_id = if (th.item_id) |s| try a.dupe(u8, s) else null,
            .encrypted_content = if (th.encrypted_content) |s| try a.dupe(u8, s) else null,
        });
    }
    for (src.images.items) |img| {
        try dst.images.append(a, .{
            .bytes = try a.dupe(u8, img.bytes),
            .mime_type = try a.dupe(u8, img.mime_type),
        });
    }
    for (src.tool_calls.items) |*tc| {
        const args_json = try a.dupe(u8, tc.arguments_json);
        errdefer a.free(args_json);
        const args_parsed = try std.json.parseFromSlice(std.json.Value, a, args_json, .{ .parse_numbers = false });
        errdefer args_parsed.deinit();
        try dst.tool_calls.append(a, .{
            .id = try a.dupe(u8, tc.id),
            .name = try a.dupe(u8, tc.name),
            .arguments_json = args_json,
            .arguments_parsed = args_parsed,
            .thought_signature = if (tc.thought_signature) |s| try a.dupe(u8, s) else null,
        });
    }
    return dst;
}

pub fn parseRole(name: []const u8) ?model.Role {
    if (std.mem.eql(u8, name, "system")) return .system;
    if (std.mem.eql(u8, name, "user")) return .user;
    if (std.mem.eql(u8, name, "assistant")) return .assistant;
    if (std.mem.eql(u8, name, "tool_result")) return .tool_result;
    return null;
}

pub fn getU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n < 0) return null;
    return @intCast(n);
}

pub fn defaultEndpoint(kind: ProviderKind) []const u8 {
    return switch (kind) {
        .openai => "https://api.openai.com/v1/chat/completions",
        .openai_responses => "https://api.openai.com/v1/responses",
        .anthropic => "https://api.anthropic.com/v1/messages",
        .gemini => "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
    };
}

pub fn parseThinkingLevel(name: []const u8) model.ThinkingLevel {
    if (std.mem.eql(u8, name, "minimal")) return .minimal;
    if (std.mem.eql(u8, name, "low")) return .low;
    if (std.mem.eql(u8, name, "medium")) return .medium;
    if (std.mem.eql(u8, name, "high")) return .high;
    if (std.mem.eql(u8, name, "xhigh")) return .xhigh;
    if (std.mem.eql(u8, name, "max")) return .max;
    return .off;
}

pub fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const v = obj.get(key) orelse return null;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n < 0) return null;
    return @intCast(n);
}

pub fn sanitizeToolIdentAlloc(a: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (raw) |ch| {
        if (out.items.len >= max_len) break;
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
            try out.append(a, ch);
        } else {
            try out.append(a, '_');
        }
    }
    if (out.items.len == 0) try out.append(a, 'x');
    return out.toOwnedSlice(a);
}

pub fn buildExposedToolNameAlloc(a: std.mem.Allocator, namespace: ?[]const u8, raw_name: []const u8) ![]u8 {
    if (namespace) |ns| {
        const clean_tool = try sanitizeToolIdentAlloc(a, raw_name, 48);
        defer a.free(clean_tool);
        const full = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ ns, clean_tool });
        if (full.len <= 64) return full;
        const truncated = try a.dupe(u8, full[0..64]);
        a.free(full);
        return truncated;
    }
    return sanitizeToolIdentAlloc(a, raw_name, 64);
}
