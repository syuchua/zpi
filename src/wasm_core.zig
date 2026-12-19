//! Sans-I/O Zpi Core engine for WebAssembly (`wasm32-freestanding`) and
//! embedded hosts (browsers, Chrome extensions, Cloudflare Workers / Durable Objects).
//!
//! Zero OS threads, zero POSIX syscalls, zero JSPI/Asyncify required:
//! the host drives an explicit synchronous state machine (`step` -> `feedSse` ->
//! `finishStream` -> `submitToolResult`) while all provider wire encoding, SSE
//! streaming decoding, pure-Zig BM25 Context Mode indexing/search, observation
//! masking, image sliding-window pruning, and token/cache accounting run inside
//! the shared native Zpi core modules.
const std = @import("std");
const builtin = @import("builtin");
const is_wasm = builtin.target.cpu.arch.isWasm();

const model = @import("model");
const sse = @import("sse");
const schema = @import("schema");
const context_budget = @import("context_budget");
const compaction = @import("compaction");
const context_store = @import("context_store");
const observation_mask = @import("observation_mask");
const openai = @import("openai");
const openai_responses = @import("openai_responses");
const anthropic = @import("anthropic");
const gemini = @import("gemini");
const version = @import("version");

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

const PendingCompaction = struct {
    cut_index: usize,
    summarize_start: usize,
    manual: bool,
    instructions: ?[]u8 = null,

    fn deinit(self: *PendingCompaction, a: std.mem.Allocator) void {
        if (self.instructions) |s| a.free(s);
    }
};

const OwnedToolDef = struct {
    name: []u8,
    description: []u8,
    parameters_parsed: std.json.Parsed(std.json.Value),
    builtin_context: bool = false,
    namespace: ?[]u8 = null,

    fn deinit(self: *OwnedToolDef, a: std.mem.Allocator) void {
        a.free(self.name);
        a.free(self.description);
        self.parameters_parsed.deinit();
        if (self.namespace) |ns| a.free(ns);
    }

    fn asModel(self: *const OwnedToolDef) model.ToolDefinition {
        return .{
            .name = self.name,
            .description = self.description,
            .parameters = self.parameters_parsed.value,
        };
    }
};

const OwnedToolCall = struct {
    id: []u8,
    name: []u8,
    arguments_json: []u8,
    arguments_parsed: std.json.Parsed(std.json.Value),
    thought_signature: ?[]u8 = null,

    fn deinit(self: *OwnedToolCall, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.name);
        a.free(self.arguments_json);
        self.arguments_parsed.deinit();
        if (self.thought_signature) |sig| a.free(sig);
    }

    fn asModel(self: *const OwnedToolCall) model.ToolCall {
        return .{
            .id = self.id,
            .name = self.name,
            .arguments = self.arguments_parsed.value,
            .thought_signature = self.thought_signature,
        };
    }
};

const OwnedThinking = struct {
    text: []u8,
    signature: ?[]u8 = null,
    redacted_data: ?[]u8 = null,
    item_id: ?[]u8 = null,
    encrypted_content: ?[]u8 = null,

    fn deinit(self: *OwnedThinking, a: std.mem.Allocator) void {
        a.free(self.text);
        if (self.signature) |v| a.free(v);
        if (self.redacted_data) |v| a.free(v);
        if (self.item_id) |v| a.free(v);
        if (self.encrypted_content) |v| a.free(v);
    }
};

const OwnedImage = struct {
    bytes: []u8,
    mime_type: []u8,

    fn deinit(self: *OwnedImage, a: std.mem.Allocator) void {
        a.free(self.bytes);
        a.free(self.mime_type);
    }
};

const OwnedMessage = struct {
    role: model.Role,
    texts: std.ArrayList([]u8) = .empty,
    thinkings: std.ArrayList(OwnedThinking) = .empty,
    images: std.ArrayList(OwnedImage) = .empty,
    tool_calls: std.ArrayList(OwnedToolCall) = .empty,
    tool_call_id: ?[]u8 = null,
    tool_name: ?[]u8 = null,
    is_error: bool = false,

    fn deinit(self: *OwnedMessage, a: std.mem.Allocator) void {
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

    fn buildModelContent(self: *const OwnedMessage, a: std.mem.Allocator) ![]model.Content {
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

const PendingHostCall = struct {
    id: []u8,
    name: []u8,
    arguments_json: []u8,
    fulfilled: bool = false,

    fn deinit(self: *PendingHostCall, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.name);
        a.free(self.arguments_json);
    }
};

const ProviderDecoder = union(ProviderKind) {
    openai: openai.Decoder,
    openai_responses: openai_responses.Decoder,
    anthropic: anthropic.Decoder,
    gemini: gemini.Decoder,

    fn deinit(self: *ProviderDecoder) void {
        switch (self.*) {
            inline else => |*d| d.deinit(),
        }
    }

    fn sseSink(self: *ProviderDecoder) sse.Sink {
        return switch (self.*) {
            inline else => |*d| d.sseSink(),
        };
    }

    fn isDone(self: *const ProviderDecoder) bool {
        return switch (self.*) {
            inline else => |*d| d.done,
        };
    }
};

const StreamState = struct {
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

    fn init(allocator: std.mem.Allocator, kind: ProviderKind, supports_finish_reason: bool) !*StreamState {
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

    fn deinit(self: *StreamState) void {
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

    fn appendEventJson(self: *StreamState, event: model.Event) !void {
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

    fn onModelEvent(context: *anyopaque, event: model.Event) anyerror!void {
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

pub const CoreSession = struct {
    allocator: std.mem.Allocator,
    provider: ProviderKind,
    endpoint: []u8,
    model_id: []u8,
    api_key: []u8,
    max_tokens: u32 = 2048,
    context_window: u32 = 128_000,
    thinking_level: model.ThinkingLevel = .off,
    browser_direct: bool = true,
    openai_compat: openai.Compat = .{},

    tools: std.ArrayList(OwnedToolDef) = .empty,
    messages: std.ArrayList(OwnedMessage) = .empty,
    pending_calls: std.ArrayList(PendingHostCall) = .empty,
    store: context_store.ContextStore,
    mask_policy: observation_mask.Policy = .{},
    compaction_settings: compaction.Settings = .{},
    pending_compaction: ?PendingCompaction = null,

    phase: Phase = .idle,
    stream: ?*StreamState = null,
    turns: u64 = 0,
    compactions: u64 = 0,
    total_usage: model.Usage = .{},
    last_stop_reason: model.StopReason = .stop,
    last_assistant_text: []u8 = &.{},
    last_assistant_thinking: []u8 = &.{},
    last_masked_count: usize = 0,
    last_images_pruned: usize = 0,
    last_mask_bytes_saved: usize = 0,
    output_schema: ?std.json.Parsed(std.json.Value) = null,
    output_schema_max_retries: u8 = 1,
    output_schema_retries: u8 = 0,
    last_output_schema_valid: ?bool = null,
    last_output_schema_error: []u8 = &.{},
    max_tool_output_bytes: usize = 2 * 1024 * 1024,

    pub fn createFromJson(allocator: std.mem.Allocator, config_json: []const u8) !*CoreSession {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, config_json, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidConfig;
        const obj = parsed.value.object;

        const provider_str = getString(obj, "provider") orelse "openai";
        const provider = ProviderKind.parse(provider_str) orelse return error.UnsupportedProvider;
        const endpoint_str = getString(obj, "endpoint") orelse defaultEndpoint(provider);
        const model_str = getString(obj, "model") orelse return error.MissingModel;
        const api_key_str = getString(obj, "api_key") orelse "";

        var ctx_policy: context_store.Policy = .{};
        if (obj.get("context_mode")) |cm| switch (cm) {
            .string => |s| if (context_store.Mode.parse(s)) |m| {
                ctx_policy.mode = m;
            },
            .object => |cm_obj| {
                if (getString(cm_obj, "mode")) |s| if (context_store.Mode.parse(s)) |m| {
                    ctx_policy.mode = m;
                };
                if (getUsize(cm_obj, "threshold_bytes")) |v| ctx_policy.threshold_bytes = v;
                if (getUsize(cm_obj, "on_threshold_bytes")) |v| ctx_policy.on_threshold_bytes = v;
                if (getUsize(cm_obj, "preview_head_bytes")) |v| ctx_policy.preview_head_bytes = v;
                if (getUsize(cm_obj, "preview_tail_bytes")) |v| ctx_policy.preview_tail_bytes = v;
            },
            else => {},
        };

        var mask_policy: observation_mask.Policy = .{};
        if (getUsize(obj, "keep_recent_images")) |v| mask_policy.keep_recent_images = v;
        if (getUsize(obj, "keep_recent_tool_results")) |v| mask_policy.keep_recent_tool_results = v;

        var compaction_settings: compaction.Settings = .{};
        if (obj.get("compaction")) |cv| switch (cv) {
            .bool => |b| compaction_settings.enabled = b,
            .object => |co| {
                if (getBool(co, "enabled")) |b| compaction_settings.enabled = b;
                if (getUsize(co, "reserve_tokens")) |v| compaction_settings.reserve_tokens = v;
                if (getUsize(co, "keep_recent_tokens")) |v| compaction_settings.keep_recent_tokens = v;
            },
            else => {},
        };

        const self = try allocator.create(CoreSession);
        errdefer allocator.destroy(self);

        const endpoint = try allocator.dupe(u8, endpoint_str);
        errdefer allocator.free(endpoint);
        const model_id = try allocator.dupe(u8, model_str);
        errdefer allocator.free(model_id);
        const api_key = try allocator.dupe(u8, api_key_str);
        errdefer allocator.free(api_key);

        var openai_compat: openai.Compat = .{};
        if (obj.get("compat")) |cv| if (cv == .object) {
            if (getBool(cv.object, "supports_usage_in_streaming")) |b| openai_compat.supports_usage_in_streaming = b;
            if (getBool(cv.object, "supports_finish_reason")) |b| openai_compat.supports_finish_reason = b;
            if (getBool(cv.object, "supports_store")) |b| openai_compat.supports_store = b;
        };

        const store_io = if (is_wasm) {} else std.Io.Threaded.global_single_threaded.io();

        self.* = .{
            .allocator = allocator,
            .provider = provider,
            .endpoint = endpoint,
            .model_id = model_id,
            .api_key = api_key,
            .max_tokens = @intCast(getUsize(obj, "max_tokens") orelse 2048),
            .context_window = @intCast(getUsize(obj, "context_window") orelse 128_000),
            .thinking_level = parseThinkingLevel(getString(obj, "thinking_level") orelse "off"),
            .browser_direct = getBool(obj, "browser_direct") orelse true,
            .openai_compat = openai_compat,
            .store = context_store.ContextStore.init(allocator, store_io, ctx_policy),
            .mask_policy = mask_policy,
            .compaction_settings = compaction_settings,
            .output_schema_max_retries = @intCast(@min(getUsize(obj, "output_schema_max_retries") orelse 1, 5)),
            .max_tool_output_bytes = @max(getUsize(obj, "max_tool_output_bytes") orelse (2 * 1024 * 1024), 4096),
        };
        errdefer self.deinit();

        if (obj.get("output_schema")) |osv| {
            if (osv != .null) {
                try self.setOutputSchemaValue(osv);
            }
        }

        if (getString(obj, "system_prompt")) |sys| {
            if (sys.len > 0) {
                var msg: OwnedMessage = .{ .role = .system };
                errdefer msg.deinit(allocator);
                try msg.texts.append(allocator, try allocator.dupe(u8, sys));
                try self.messages.append(allocator, msg);
            }
        }

        // Register built-in pure-Zig BM25 Context Mode tools whenever Context Mode is active.
        if (ctx_policy.mode != .off) {
            try self.registerTool(
                "context_search",
                "BM25 + substring search across large tool outputs indexed by Context Mode (ctx_N). Use this to find exact lines, errors, or symbols without reloading full output into context.",
                context_store.search_tool_schema_json,
                true,
            );
            try self.registerTool(
                "context_read",
                "Read a specific line range from a Context Mode indexed tool output (ctx_N), or omit id to list all indexed entries.",
                context_store.read_tool_schema_json,
                true,
            );
        }

        // Register host-provided tools (browser DOM, fetch, page eval, etc.).
        if (obj.get("tools")) |tv| if (tv == .array) {
            for (tv.array.items) |item| {
                if (item != .object) return error.InvalidToolDefinition;
                const tname = getString(item.object, "name") orelse return error.InvalidToolDefinition;
                if (std.mem.eql(u8, tname, "context_search") or std.mem.eql(u8, tname, "context_read")) continue;
                const tdesc = getString(item.object, "description") orelse "";
                const params_val = item.object.get("parameters") orelse std.json.Value{ .object = .empty };
                var params_out = std.Io.Writer.Allocating.init(allocator);
                defer params_out.deinit();
                var json: std.json.Stringify = .{ .writer = &params_out.writer };
                try json.write(params_val);
                try self.registerTool(tname, tdesc, params_out.written(), false);
            }
        };

        return self;
    }

    pub fn deinit(self: *CoreSession) void {
        const a = self.allocator;
        if (self.stream) |s| s.deinit();
        if (self.pending_compaction) |*pc| pc.deinit(a);
        a.free(self.endpoint);
        a.free(self.model_id);
        a.free(self.api_key);
        for (self.tools.items) |*t| t.deinit(a);
        self.tools.deinit(a);
        for (self.messages.items) |*m| m.deinit(a);
        self.messages.deinit(a);
        for (self.pending_calls.items) |*c| c.deinit(a);
        self.pending_calls.deinit(a);
        self.store.deinit();
        if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
        if (self.last_assistant_thinking.len > 0) a.free(self.last_assistant_thinking);
        if (self.output_schema) |*os| os.deinit();
        if (self.last_output_schema_error.len > 0) a.free(self.last_output_schema_error);
        a.destroy(self);
    }

    fn setOutputSchemaValue(self: *CoreSession, val: std.json.Value) !void {
        const a = self.allocator;
        if (val == .null) {
            if (self.output_schema) |*old| old.deinit();
            self.output_schema = null;
            return;
        }
        var buf = std.Io.Writer.Allocating.init(a);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        try jw.write(val);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, buf.written(), .{ .parse_numbers = false });
        errdefer parsed.deinit();
        try schema.validateDefinition(a, parsed.value);
        if (self.output_schema) |*old| old.deinit();
        self.output_schema = parsed;
    }

    /// Safely aborts an in-flight stream, compaction, or incomplete tool-call batch
    /// and returns the session cleanly to `.idle` without leaving orphaned `tool_use`
    /// or `tool_result` entries in conversation history.
    pub fn abortAlloc(self: *CoreSession, opts_json: []const u8) ![]u8 {
        const a = self.allocator;
        var keep_partial_text = false;
        const trimmed = std.mem.trim(u8, opts_json, " \t\r\n");
        if (trimmed.len >= 2 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .parse_numbers = false })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    keep_partial_text = getBool(parsed.value.object, "keep_partial_text") orelse false;
                }
            } else |_| {}
        }

        var kept_text_bytes: usize = 0;
        var rolled_back: usize = 0;

        if (self.stream) |s| {
            if (keep_partial_text and self.pending_compaction == null and s.text_buf.items.len > 0) {
                var msg: OwnedMessage = .{ .role = .assistant };
                errdefer msg.deinit(a);
                try msg.texts.append(a, try a.dupe(u8, s.text_buf.items));
                try self.messages.append(a, msg);
                kept_text_bytes = s.text_buf.items.len;
                if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
                self.last_assistant_text = try a.dupe(u8, s.text_buf.items);
            }
            s.deinit();
            self.stream = null;
        }

        if (self.pending_compaction) |*pc| {
            pc.deinit(a);
            self.pending_compaction = null;
        }

        if (self.pending_calls.items.len > 0 or self.phase == .needs_tool_results) {
            self.clearPendingCalls();
            // Roll back any trailing partial tool_result messages and their parent assistant tool_use turn.
            while (self.messages.items.len > 0 and self.messages.items[self.messages.items.len - 1].role == .tool_result) {
                var removed = self.messages.pop().?;
                removed.deinit(a);
                rolled_back += 1;
            }
            if (self.messages.items.len > 0 and self.messages.items[self.messages.items.len - 1].role == .assistant and
                self.messages.items[self.messages.items.len - 1].tool_calls.items.len > 0)
            {
                var removed = self.messages.pop().?;
                removed.deinit(a);
                rolled_back += 1;
            }
        }

        self.last_stop_reason = .aborted;
        self.phase = .idle;

        return a.print(
            "{{\"ok\":true,\"phase\":\"idle\",\"kept_text_bytes\":{d},\"rolled_back_messages\":{d}}}",
            .{ kept_text_bytes, rolled_back },
        );
    }

    /// Hot-updates session configuration (provider, endpoint, model, api_key, system_prompt,
    /// thinking_level, context_mode, compaction, output_schema, etc.) while preserving
    /// conversation history, BM25 `ctx_N` entries, and usage counters.
    pub fn updateConfigAlloc(self: *CoreSession, patch_json: []const u8) ![]u8 {
        if (self.phase == .streaming) return error.SessionBusy;
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, patch_json, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidConfig;
        const obj = parsed.value.object;

        if (getString(obj, "provider")) |ps| {
            const next_p = ProviderKind.parse(ps) orelse return error.UnsupportedProvider;
            self.provider = next_p;
            if (obj.get("endpoint") == null) {
                const def_ep = try a.dupe(u8, defaultEndpoint(next_p));
                a.free(self.endpoint);
                self.endpoint = def_ep;
            }
        }
        if (getString(obj, "endpoint")) |ep| {
            const dup = try a.dupe(u8, ep);
            a.free(self.endpoint);
            self.endpoint = dup;
        }
        if (getString(obj, "model")) |m| {
            if (m.len == 0) return error.MissingModel;
            const dup = try a.dupe(u8, m);
            a.free(self.model_id);
            self.model_id = dup;
        }
        if (getString(obj, "api_key")) |k| {
            const dup = try a.dupe(u8, k);
            a.free(self.api_key);
            self.api_key = dup;
        }
        if (getUsize(obj, "max_tokens")) |v| self.max_tokens = @intCast(v);
        if (getUsize(obj, "context_window")) |v| self.context_window = @intCast(v);
        if (getString(obj, "thinking_level")) |tl| self.thinking_level = parseThinkingLevel(tl);
        if (getBool(obj, "browser_direct")) |bd| self.browser_direct = bd;
        if (getUsize(obj, "keep_recent_images")) |v| self.mask_policy.keep_recent_images = v;
        if (getUsize(obj, "keep_recent_tool_results")) |v| self.mask_policy.keep_recent_tool_results = v;
        if (getUsize(obj, "output_schema_max_retries")) |v| self.output_schema_max_retries = @intCast(@min(v, 5));
        if (getUsize(obj, "max_tool_output_bytes")) |v| self.max_tool_output_bytes = @max(v, 4096);

        if (obj.get("compat")) |cv| if (cv == .object) {
            if (getBool(cv.object, "supports_usage_in_streaming")) |b| self.openai_compat.supports_usage_in_streaming = b;
            if (getBool(cv.object, "supports_finish_reason")) |b| self.openai_compat.supports_finish_reason = b;
            if (getBool(cv.object, "supports_store")) |b| self.openai_compat.supports_store = b;
        };

        if (obj.get("compaction")) |cv| switch (cv) {
            .bool => |b| self.compaction_settings.enabled = b,
            .object => |co| {
                if (getBool(co, "enabled")) |b| self.compaction_settings.enabled = b;
                if (getUsize(co, "reserve_tokens")) |v| self.compaction_settings.reserve_tokens = v;
                if (getUsize(co, "keep_recent_tokens")) |v| self.compaction_settings.keep_recent_tokens = v;
            },
            else => {},
        };

        if (obj.get("context_mode")) |cm| {
            switch (cm) {
                .string => |s| if (context_store.Mode.parse(s)) |m| {
                    self.store.policy.mode = m;
                },
                .object => |cm_obj| {
                    if (getString(cm_obj, "mode")) |s| if (context_store.Mode.parse(s)) |m| {
                        self.store.policy.mode = m;
                    };
                    if (getUsize(cm_obj, "threshold_bytes")) |v| self.store.policy.threshold_bytes = v;
                    if (getUsize(cm_obj, "on_threshold_bytes")) |v| self.store.policy.on_threshold_bytes = v;
                    if (getUsize(cm_obj, "preview_head_bytes")) |v| self.store.policy.preview_head_bytes = v;
                    if (getUsize(cm_obj, "preview_tail_bytes")) |v| self.store.policy.preview_tail_bytes = v;
                },
                else => {},
            }
            if (self.store.policy.mode != .off) {
                var has_search = false;
                for (self.tools.items) |t| {
                    if (t.builtin_context) {
                        has_search = true;
                        break;
                    }
                }
                if (!has_search) {
                    try self.registerTool(
                        "context_search",
                        "BM25 + substring search across large tool outputs indexed by Context Mode (ctx_N). Use this to find exact lines, errors, or symbols without reloading full output into context.",
                        context_store.search_tool_schema_json,
                        true,
                    );
                    try self.registerTool(
                        "context_read",
                        "Read a specific line range from a Context Mode indexed tool output (ctx_N), or omit id to list all indexed entries.",
                        context_store.read_tool_schema_json,
                        true,
                    );
                }
            }
        }

        if (obj.get("system_prompt")) |spv| {
            if (spv == .string) {
                const sys_text = spv.string;
                if (self.messages.items.len > 0 and self.messages.items[0].role == .system) {
                    if (sys_text.len == 0) {
                        var removed = self.messages.orderedRemove(0);
                        removed.deinit(a);
                    } else {
                        for (self.messages.items[0].texts.items) |t| a.free(t);
                        self.messages.items[0].texts.clearRetainingCapacity();
                        try self.messages.items[0].texts.append(a, try a.dupe(u8, sys_text));
                    }
                } else if (sys_text.len > 0) {
                    var msg: OwnedMessage = .{ .role = .system };
                    errdefer msg.deinit(a);
                    try msg.texts.append(a, try a.dupe(u8, sys_text));
                    try self.messages.insert(a, 0, msg);
                }
            }
        }

        if (obj.get("output_schema")) |osv| {
            try self.setOutputSchemaValue(osv);
        }

        return self.statsAlloc();
    }

    /// Returns a lightweight structured message list (excluding raw BM25 entries)
    /// suitable for rendering chat histories in web/extension UIs.
    pub fn getMessagesAlloc(self: *const CoreSession, opts_json: []const u8) ![]u8 {
        const a = self.allocator;
        var limit: usize = 0;
        var include_system = false;
        const trimmed = std.mem.trim(u8, opts_json, " \t\r\n");
        if (trimmed.len >= 2 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .parse_numbers = false })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    limit = getUsize(parsed.value.object, "limit") orelse 0;
                    include_system = getBool(parsed.value.object, "include_system") orelse false;
                }
            } else |_| {}
        }

        var indices: std.ArrayList(usize) = .empty;
        defer indices.deinit(a);
        for (self.messages.items, 0..) |m, idx| {
            if (!include_system and m.role == .system) continue;
            try indices.append(a, idx);
        }
        const total = indices.items.len;
        const start = if (limit > 0 and total > limit) total - limit else 0;

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("total");
        try jw.write(total);
        try jw.objectField("messages");
        try jw.beginArray();
        for (indices.items[start..]) |idx| {
            const m = &self.messages.items[idx];
            try jw.beginObject();
            try jw.objectField("role");
            try jw.write(@tagName(m.role));
            if (m.tool_call_id) |tcid| {
                try jw.objectField("tool_call_id");
                try jw.write(tcid);
            }
            if (m.tool_name) |tn| {
                try jw.objectField("tool_name");
                try jw.write(tn);
            }
            if (m.is_error) {
                try jw.objectField("is_error");
                try jw.write(true);
            }
            var joined_text: std.ArrayList(u8) = .empty;
            defer joined_text.deinit(a);
            for (m.texts.items, 0..) |t, ti| {
                if (ti > 0) try joined_text.append(a, '\n');
                try joined_text.appendSlice(a, t);
            }
            try jw.objectField("text");
            try jw.write(joined_text.items);

            if (m.thinkings.items.len > 0) {
                var joined_th: std.ArrayList(u8) = .empty;
                defer joined_th.deinit(a);
                for (m.thinkings.items, 0..) |th, ti| {
                    if (ti > 0) try joined_th.append(a, '\n');
                    try joined_th.appendSlice(a, th.text);
                }
                try jw.objectField("thinking");
                try jw.write(joined_th.items);
            }
            if (m.images.items.len > 0) {
                try jw.objectField("image_count");
                try jw.write(m.images.items.len);
            }
            if (m.tool_calls.items.len > 0) {
                try jw.objectField("tool_calls");
                try jw.beginArray();
                for (m.tool_calls.items) |tc| {
                    try jw.beginObject();
                    try jw.objectField("id");
                    try jw.write(tc.id);
                    try jw.objectField("name");
                    try jw.write(tc.name);
                    try jw.objectField("arguments");
                    try jw.beginWriteRaw();
                    try jw.writer.writeAll(tc.arguments_json);
                    jw.endWriteRaw();
                    try jw.endObject();
                }
                try jw.endArray();
            }
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    /// Rewinds conversation history by `turns` user turns (default 1), preserving
    /// any leading system message and resetting active stream / pending tool state.
    pub fn rewindAlloc(self: *CoreSession, opts_json: []const u8) ![]u8 {
        const a = self.allocator;
        var turns_to_remove: usize = 1;
        const trimmed = std.mem.trim(u8, opts_json, " \t\r\n");
        if (trimmed.len >= 2 and trimmed[0] == '{') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .parse_numbers = false })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    turns_to_remove = getUsize(parsed.value.object, "turns") orelse 1;
                }
            } else |_| {}
        }

        if (self.stream) |s| {
            s.deinit();
            self.stream = null;
        }
        if (self.pending_compaction) |*pc| {
            pc.deinit(a);
            self.pending_compaction = null;
        }
        self.clearPendingCalls();
        self.phase = .idle;

        var removed_count: usize = 0;
        var user_turns_removed: usize = 0;
        while (user_turns_removed < turns_to_remove and self.messages.items.len > 0) {
            const top = self.messages.items[self.messages.items.len - 1];
            if (top.role == .system) break;
            var popped = self.messages.pop().?;
            const was_user = (popped.role == .user);
            popped.deinit(a);
            removed_count += 1;
            if (was_user) user_turns_removed += 1;
        }

        // Refresh last_assistant_text from remaining history if available.
        if (self.last_assistant_text.len > 0) {
            a.free(self.last_assistant_text);
            self.last_assistant_text = &.{};
        }
        var idx = self.messages.items.len;
        while (idx > 0) {
            idx -= 1;
            if (self.messages.items[idx].role == .assistant and self.messages.items[idx].texts.items.len > 0) {
                self.last_assistant_text = try a.dupe(u8, self.messages.items[idx].texts.items[0]);
                break;
            }
        }

        return a.print(
            "{{\"ok\":true,\"removed_turns\":{d},\"removed_messages\":{d},\"remaining_messages\":{d},\"phase\":\"idle\"}}",
            .{ user_turns_removed, removed_count, self.messages.items.len },
        );
    }

    fn registerTool(self: *CoreSession, name: []const u8, description: []const u8, params_json: []const u8, builtin_context: bool) !void {
        try self.registerToolWithNamespace(name, description, params_json, builtin_context, null);
    }

    fn registerToolWithNamespace(
        self: *CoreSession,
        name: []const u8,
        description: []const u8,
        params_json: []const u8,
        builtin_context: bool,
        namespace: ?[]const u8,
    ) !void {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, params_json, .{});
        errdefer parsed.deinit();
        try schema.validateDefinition(a, parsed.value);
        const dup_name = try a.dupe(u8, name);
        errdefer a.free(dup_name);
        const dup_desc = try a.dupe(u8, description);
        errdefer a.free(dup_desc);
        const dup_ns: ?[]u8 = if (namespace) |ns| try a.dupe(u8, ns) else null;
        errdefer if (dup_ns) |ns| a.free(ns);

        // Replace existing non-builtin tool with the same exposed name.
        for (self.tools.items, 0..) |*existing, idx| {
            if (std.mem.eql(u8, existing.name, dup_name)) {
                if (existing.builtin_context) {
                    return error.ReservedToolName;
                }
                existing.deinit(a);
                self.tools.items[idx] = .{
                    .name = dup_name,
                    .description = dup_desc,
                    .parameters_parsed = parsed,
                    .builtin_context = builtin_context,
                    .namespace = dup_ns,
                };
                return;
            }
        }

        try self.tools.append(a, .{
            .name = dup_name,
            .description = dup_desc,
            .parameters_parsed = parsed,
            .builtin_context = builtin_context,
            .namespace = dup_ns,
        });
    }

    /// Dynamically register (or replace) host / MCP tools on a live session.
    /// Input JSON:
    /// `{ "namespace": "local", "replace_namespace": true, "tools": [{ "name": "...", "description": "...", "inputSchema"|"parameters": {...} }] }`
    pub fn registerToolsAlloc(self: *CoreSession, input_json: []const u8) ![]u8 {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, input_json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidToolDefinition;
        const obj = parsed.value.object;

        const ns_raw = getString(obj, "namespace");
        const ns_clean: ?[]u8 = if (ns_raw) |ns| blk: {
            if (ns.len == 0) break :blk null;
            break :blk try sanitizeToolIdentAlloc(a, ns, 24);
        } else null;
        defer if (ns_clean) |ns| a.free(ns);

        const replace_ns = getBool(obj, "replace_namespace") orelse (ns_clean != null);
        if (replace_ns) {
            if (ns_clean) |ns| {
                var idx: usize = 0;
                while (idx < self.tools.items.len) {
                    const t = &self.tools.items[idx];
                    if (!t.builtin_context and t.namespace != null and std.mem.eql(u8, t.namespace.?, ns)) {
                        var removed = self.tools.orderedRemove(idx);
                        removed.deinit(a);
                        continue;
                    }
                    idx += 1;
                }
            }
        }

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("registered");
        try jw.beginArray();

        if (obj.get("tools")) |tv| {
            if (tv != .array) return error.InvalidToolDefinition;
            for (tv.array.items) |item| {
                if (item != .object) return error.InvalidToolDefinition;
                const orig_name = getString(item.object, "name") orelse return error.InvalidToolDefinition;
                if (orig_name.len == 0) return error.InvalidToolDefinition;
                const desc = getString(item.object, "description") orelse "";
                const params_val = item.object.get("parameters") orelse item.object.get("inputSchema") orelse std.json.Value{ .object = .empty };

                var params_out = std.Io.Writer.Allocating.init(a);
                defer params_out.deinit();
                var pjson: std.json.Stringify = .{ .writer = &params_out.writer };
                try pjson.write(params_val);

                const exposed = try buildExposedToolNameAlloc(a, ns_clean, orig_name);
                defer a.free(exposed);
                if (std.mem.eql(u8, exposed, "context_search") or std.mem.eql(u8, exposed, "context_read")) {
                    continue;
                }

                try self.registerToolWithNamespace(exposed, desc, params_out.written(), false, ns_clean);
                try jw.beginObject();
                try jw.objectField("exposed_name");
                try jw.write(exposed);
                try jw.objectField("original_name");
                try jw.write(orig_name);
                try jw.endObject();
            }
        }

        try jw.endArray();
        try jw.objectField("total_tools");
        try jw.write(self.tools.items.len);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    pub fn pushUser(self: *CoreSession, input: []const u8) !void {
        const a = self.allocator;
        if (self.stream) |s| {
            s.deinit();
            self.stream = null;
        }
        self.clearPendingCalls();
        self.output_schema_retries = 0;
        self.last_output_schema_valid = null;
        if (self.last_output_schema_error.len > 0) {
            a.free(self.last_output_schema_error);
            self.last_output_schema_error = &.{};
        }

        var msg: OwnedMessage = .{ .role = .user };
        errdefer msg.deinit(a);

        // Accept either JSON `{"text":"...","images":[...]}` or raw UTF-8 text.
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        var parsed_ok = false;
        if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
            if (std.json.parseFromSlice(std.json.Value, a, trimmed, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (getString(parsed.value.object, "text")) |t| {
                        try msg.texts.append(a, try a.dupe(u8, t));
                        parsed_ok = true;
                    }
                    if (parsed.value.object.get("images")) |iv| if (iv == .array) {
                        for (iv.array.items) |img_val| {
                            if (img_val != .object) continue;
                            const mime = getString(img_val.object, "mime_type") orelse continue;
                            const b64 = getString(img_val.object, "data") orelse continue;
                            const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                            const bytes = try a.alloc(u8, size);
                            errdefer a.free(bytes);
                            std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                            const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                            try img.validate();
                            const dup_mime = try a.dupe(u8, mime);
                            errdefer a.free(dup_mime);
                            try msg.images.append(a, .{ .bytes = bytes, .mime_type = dup_mime });
                            parsed_ok = true;
                        }
                    };
                }
            } else |_| {}
        }
        if (!parsed_ok) {
            try msg.texts.append(a, try a.dupe(u8, input));
        }

        try self.messages.append(a, msg);
        self.phase = .needs_request;
    }

    /// Drives the sans-I/O state machine one step and returns caller-owned JSON.
    pub fn stepAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        return switch (self.phase) {
            .idle => a.dupe(u8, "{\"action\":\"idle\"}"),
            .streaming => a.dupe(u8, "{\"action\":\"streaming\"}"),
            .needs_compaction_request => try self.buildCompactionRequestActionAlloc(),
            .needs_request => blk: {
                if (try self.maybePrepareAutoCompaction()) {
                    break :blk try self.buildCompactionRequestActionAlloc();
                }
                break :blk try self.buildHttpRequestActionAlloc();
            },
            .needs_tool_results => try self.buildToolCallsActionAlloc(),
            .done => try self.buildDoneActionAlloc(),
        };
    }

    fn maybePrepareAutoCompaction(self: *CoreSession) !bool {
        if (!self.compaction_settings.enabled or self.context_window == 0) return false;
        if (self.pending_compaction != null) return true;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const tmp = arena.allocator();

        const raw_msgs = try tmp.alloc(model.Message, self.messages.items.len);
        for (self.messages.items, 0..) |*m, i| {
            raw_msgs[i] = .{
                .role = m.role,
                .content = try m.buildModelContent(tmp),
                .tool_call_id = m.tool_call_id,
                .tool_name = m.tool_name,
                .is_error = m.is_error,
            };
        }
        const tool_defs = try tmp.alloc(model.ToolDefinition, self.tools.items.len);
        for (self.tools.items, 0..) |*t, i| tool_defs[i] = t.asModel();

        if (!try compaction.shouldCompact(tmp, raw_msgs, tool_defs, self.context_window, self.compaction_settings)) {
            return false;
        }
        const plan = (try compaction.findPlan(tmp, raw_msgs, self.compaction_settings.keep_recent_tokens, false)) orelse return false;
        self.pending_compaction = .{
            .cut_index = plan.cut_index,
            .summarize_start = plan.summarize_start,
            .manual = false,
        };
        self.phase = .needs_compaction_request;
        return true;
    }

    /// Requests manual (or threshold-checked) compaction. If compaction is needed,
    /// transitions phase to `.needs_compaction_request` so the standard `step()` ->
    /// `feedSse()` -> `finishStream()` loop executes it seamlessly.
    pub fn requestCompactionAlloc(self: *CoreSession, opts_json: []const u8) ![]u8 {
        const a = self.allocator;
        var force = true;
        var instructions: ?[]u8 = null;
        errdefer if (instructions) |s| a.free(s);

        const trimmed = std.mem.trim(u8, opts_json, " \t\r\n");
        if (trimmed.len > 0) {
            const parsed = try std.json.parseFromSlice(std.json.Value, a, trimmed, .{ .parse_numbers = false });
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (getBool(parsed.value.object, "force")) |b| force = b;
                if (getString(parsed.value.object, "instructions")) |s| {
                    if (s.len > 0) instructions = try a.dupe(u8, s);
                }
            }
        }

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();

        const raw_msgs = try tmp.alloc(model.Message, self.messages.items.len);
        for (self.messages.items, 0..) |*m, i| {
            raw_msgs[i] = .{
                .role = m.role,
                .content = try m.buildModelContent(tmp),
                .tool_call_id = m.tool_call_id,
                .tool_name = m.tool_name,
                .is_error = m.is_error,
            };
        }
        const tool_defs = try tmp.alloc(model.ToolDefinition, self.tools.items.len);
        for (self.tools.items, 0..) |*t, i| tool_defs[i] = t.asModel();

        const est_before = try context_budget.estimateInputTokens(tmp, raw_msgs, tool_defs);
        if (!force) {
            const needed = try compaction.shouldCompact(tmp, raw_msgs, tool_defs, self.context_window, self.compaction_settings);
            if (!needed) {
                if (instructions) |s| a.free(s);
                return a.print("{{\"needed\":false,\"messages\":{d},\"estimated_tokens\":{d}}}", .{ self.messages.items.len, est_before });
            }
        }
        const plan = (try compaction.findPlan(tmp, raw_msgs, self.compaction_settings.keep_recent_tokens, force)) orelse {
            if (instructions) |s| a.free(s);
            return a.print("{{\"needed\":false,\"messages\":{d},\"estimated_tokens\":{d}}}", .{ self.messages.items.len, est_before });
        };

        if (self.pending_compaction) |*old| old.deinit(a);
        self.pending_compaction = .{
            .cut_index = plan.cut_index,
            .summarize_start = plan.summarize_start,
            .manual = true,
            .instructions = instructions,
        };
        instructions = null;
        self.phase = .needs_compaction_request;

        const summarize_count = plan.cut_index -| plan.summarize_start;
        const kept_count = self.messages.items.len -| plan.cut_index;
        return a.print(
            "{{\"needed\":true,\"cut_index\":{d},\"summarize_count\":{d},\"kept_count\":{d},\"estimated_tokens_before\":{d},\"phase\":\"needs_compaction_request\"}}",
            .{ plan.cut_index, summarize_count, kept_count, est_before },
        );
    }

    fn buildCompactionRequestActionAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        const pc = self.pending_compaction orelse return error.NoPendingCompaction;

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();

        const raw_msgs = try tmp.alloc(model.Message, self.messages.items.len);
        for (self.messages.items, 0..) |*m, i| {
            raw_msgs[i] = .{
                .role = m.role,
                .content = try m.buildModelContent(tmp),
                .tool_call_id = m.tool_call_id,
                .tool_name = m.tool_name,
                .is_error = m.is_error,
            };
        }

        // Check for a prior compaction summary right before summarize_start.
        var prev_summary: ?[]const u8 = null;
        if (pc.summarize_start > 0 and pc.summarize_start <= raw_msgs.len) {
            prev_summary = compaction.extractSummaryText(raw_msgs[pc.summarize_start - 1]);
        }

        const slice_start = @min(pc.summarize_start, raw_msgs.len);
        const slice_end = @min(pc.cut_index, raw_msgs.len);
        const prompt_text = try compaction.buildSummarizationUserPrompt(
            tmp,
            raw_msgs[slice_start..slice_end],
            prev_summary,
            pc.instructions,
        );

        const req_msgs = [_]model.Message{
            .{ .role = .system, .content = &.{.{ .text = compaction.summarization_system_prompt }} },
            .{ .role = .user, .content = &.{.{ .text = prompt_text }} },
        };

        const body = try self.encodeProviderRequest(tmp, &req_msgs, &.{});
        return self.emitHttpRequestActionAlloc(tmp, body, "compaction");
    }

    fn encodeProviderRequest(
        self: *const CoreSession,
        tmp: std.mem.Allocator,
        messages: []const model.Message,
        tool_defs: []const model.ToolDefinition,
    ) ![]u8 {
        return switch (self.provider) {
            .openai => try openai.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
                .compat = self.openai_compat,
            }, messages, tool_defs),
            .openai_responses => try openai_responses.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
            }, messages, tool_defs),
            .anthropic => try anthropic.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
            }, messages, tool_defs),
            .gemini => try gemini.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
            }, messages, tool_defs),
        };
    }

    fn emitHttpRequestActionAlloc(self: *CoreSession, tmp: std.mem.Allocator, body: []const u8, purpose: []const u8) ![]u8 {
        const a = self.allocator;
        if (self.stream) |old| old.deinit();
        self.stream = try StreamState.init(a, self.provider, self.openai_compat.supports_finish_reason);
        self.phase = .streaming;

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("action");
        try json.write("http_request");
        try json.objectField("purpose");
        try json.write(purpose);
        try json.objectField("provider");
        try json.write(self.provider.wireName());
        try json.objectField("method");
        try json.write("POST");
        try json.objectField("url");
        try json.write(self.endpoint);
        try json.objectField("headers");
        try json.beginObject();
        try json.objectField("content-type");
        try json.write("application/json");
        try json.objectField("accept");
        try json.write("text/event-stream");
        switch (self.provider) {
            .openai, .openai_responses => {
                if (self.api_key.len > 0) {
                    const auth = try tmp.print("Bearer {s}", .{self.api_key});
                    try json.objectField("authorization");
                    try json.write(auth);
                }
            },
            .anthropic => {
                if (self.api_key.len > 0) {
                    try json.objectField("x-api-key");
                    try json.write(self.api_key);
                }
                try json.objectField("anthropic-version");
                try json.write("2023-06-01");
                if (self.browser_direct) {
                    try json.objectField("anthropic-dangerous-direct-browser-access");
                    try json.write("true");
                }
            },
            .gemini => {
                if (self.api_key.len > 0) {
                    try json.objectField("x-goog-api-key");
                    try json.write(self.api_key);
                }
            },
        }
        try json.endObject();
        try json.objectField("body");
        try json.write(body);
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    fn buildHttpRequestActionAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();

        const raw_msgs = try tmp.alloc(model.Message, self.messages.items.len);
        for (self.messages.items, 0..) |*m, i| {
            raw_msgs[i] = .{
                .role = m.role,
                .content = try m.buildModelContent(tmp),
                .tool_call_id = m.tool_call_id,
                .tool_name = m.tool_name,
                .is_error = m.is_error,
            };
        }

        const masked = try observation_mask.apply(tmp, raw_msgs, self.mask_policy);
        self.last_masked_count = masked.masked_count;
        self.last_images_pruned = masked.images_pruned;
        self.last_mask_bytes_saved = masked.bytes_saved;

        const tool_defs = try tmp.alloc(model.ToolDefinition, self.tools.items.len);
        for (self.tools.items, 0..) |*t, i| tool_defs[i] = t.asModel();

        const body = try self.encodeProviderRequest(tmp, masked.messages, tool_defs);
        return self.emitHttpRequestActionAlloc(tmp, body, "turn");
    }

    /// Feeds raw SSE response bytes into the active stream decoder and returns a JSON array of events.
    pub fn feedSseAlloc(self: *CoreSession, chunk: []const u8) ![]u8 {
        const a = self.allocator;
        const stream = self.stream orelse return error.NoActiveStream;
        stream.events_json.clearRetainingCapacity();
        stream.events_count = 0;

        try stream.sse_decoder.feed(chunk, stream.provider_decoder.sseSink());

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.append(a, '[');
        try out.appendSlice(a, stream.events_json.items);
        try out.append(a, ']');
        return out.toOwnedSlice(a);
    }

    /// Finalizes the active SSE stream, commits the assistant turn to history,
    /// auto-executes built-in pure-Zig BM25 Context Mode tools, and returns a status JSON.
    pub fn finishStreamAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        const stream = self.stream orelse return error.NoActiveStream;
        defer {
            stream.deinit();
            self.stream = null;
        }

        try stream.sse_decoder.finish();
        if (!stream.provider_decoder.isDone()) return error.IncompleteStream;

        self.total_usage.input_tokens += stream.turn_usage.input_tokens;
        self.total_usage.output_tokens += stream.turn_usage.output_tokens;
        self.total_usage.total_tokens += stream.turn_usage.total_tokens;
        self.total_usage.cache_read_tokens += stream.turn_usage.cache_read_tokens;
        self.total_usage.cache_write_tokens += stream.turn_usage.cache_write_tokens;

        // If this stream was a compaction summarization pass, rewrite history in place.
        if (self.pending_compaction) |*pc| {
            const cut_index = pc.cut_index;
            const manual = pc.manual;
            pc.deinit(a);
            self.pending_compaction = null;

            const summary_raw = std.mem.trim(u8, stream.text_buf.items, " \t\r\n");
            const before_msgs = self.messages.items.len;
            try self.applyCompactionSummary(cut_index, summary_raw);
            self.compactions += 1;

            if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
            self.last_assistant_text = try a.dupe(u8, summary_raw);
            if (self.last_assistant_thinking.len > 0) a.free(self.last_assistant_thinking);
            self.last_assistant_thinking = &.{};
            self.last_stop_reason = .stop;
            self.phase = if (manual) .done else .needs_request;

            return a.print(
                "{{\"phase\":\"{s}\",\"compacted\":true,\"before_messages\":{d},\"after_messages\":{d},\"compactions\":{d}}}",
                .{ @tagName(self.phase), before_msgs, self.messages.items.len, self.compactions },
            );
        }

        self.turns += 1;
        self.last_stop_reason = stream.stop_reason orelse .stop;

        if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
        self.last_assistant_text = try a.dupe(u8, stream.text_buf.items);
        if (self.last_assistant_thinking.len > 0) a.free(self.last_assistant_thinking);
        self.last_assistant_thinking = try a.dupe(u8, stream.thinking_buf.items);

        // Commit assistant message to history.
        var msg: OwnedMessage = .{ .role = .assistant };
        errdefer msg.deinit(a);
        if (stream.thinking_blocks.items.len > 0) {
            for (stream.thinking_blocks.items) |th| {
                try msg.thinkings.append(a, .{
                    .text = try a.dupe(u8, th.text),
                    .signature = if (th.signature) |s| try a.dupe(u8, s) else null,
                    .redacted_data = if (th.redacted_data) |s| try a.dupe(u8, s) else null,
                    .item_id = if (th.item_id) |s| try a.dupe(u8, s) else null,
                    .encrypted_content = if (th.encrypted_content) |s| try a.dupe(u8, s) else null,
                });
            }
        } else if (stream.thinking_buf.items.len > 0) {
            try msg.thinkings.append(a, .{ .text = try a.dupe(u8, stream.thinking_buf.items) });
        }
        if (stream.text_buf.items.len > 0) {
            try msg.texts.append(a, try a.dupe(u8, stream.text_buf.items));
        }

        self.clearPendingCalls();
        var auto_executed: usize = 0;
        var schema_rejected: usize = 0;
        var deferred_results: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (deferred_results.items) |*m| m.deinit(a);
            deferred_results.deinit(a);
        }

        for (stream.tool_calls.items) |*tc| {
            // Move into assistant message.
            const args_json = try a.dupe(u8, tc.arguments_json);
            errdefer a.free(args_json);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, args_json, .{ .parse_numbers = false });
            errdefer parsed.deinit();
            try msg.tool_calls.append(a, .{
                .id = try a.dupe(u8, tc.id),
                .name = try a.dupe(u8, tc.name),
                .arguments_json = args_json,
                .arguments_parsed = parsed,
                .thought_signature = if (tc.thought_signature) |s| try a.dupe(u8, s) else null,
            });

            // Built-in pure-Zig BM25 Context Mode tools run directly inside WASM!
            if (std.mem.eql(u8, tc.name, "context_search") or std.mem.eql(u8, tc.name, "context_read")) {
                var is_err = false;
                const result_text = self.executeBuiltinContextTool(tc.name, tc.arguments_parsed.value) catch |err| blk: {
                    is_err = true;
                    break :blk try a.print("context tool error: {s}", .{@errorName(err)});
                };
                var tr: OwnedMessage = .{
                    .role = .tool_result,
                    .tool_call_id = try a.dupe(u8, tc.id),
                    .tool_name = try a.dupe(u8, tc.name),
                    .is_error = is_err,
                };
                errdefer tr.deinit(a);
                try tr.texts.append(a, result_text);
                try deferred_results.append(a, tr);
                auto_executed += 1;
            } else {
                // Validate model-generated tool arguments against the tool's JSON Schema before dispatching to host.
                var rejected_reason: ?[]u8 = null;
                for (self.tools.items) |*def| {
                    if (std.mem.eql(u8, def.name, tc.name)) {
                        const outcome = schema.validate(a, def.parameters_parsed.value, tc.arguments_parsed.value) catch |err| blk: {
                            rejected_reason = try a.print("Tool argument schema error for '{s}': {s}", .{ tc.name, @errorName(err) });
                            break :blk schema.Outcome.valid;
                        };
                        switch (outcome) {
                            .valid => {},
                            .invalid => |reason| {
                                defer a.free(reason);
                                rejected_reason = try a.print("Invalid arguments for tool '{s}': {s}. Please fix the arguments and retry.", .{ tc.name, reason });
                            },
                        }
                        break;
                    }
                }
                if (rejected_reason) |reason_text| {
                    var tr: OwnedMessage = .{
                        .role = .tool_result,
                        .tool_call_id = try a.dupe(u8, tc.id),
                        .tool_name = try a.dupe(u8, tc.name),
                        .is_error = true,
                    };
                    errdefer {
                        a.free(reason_text);
                        tr.deinit(a);
                    }
                    try tr.texts.append(a, reason_text);
                    try deferred_results.append(a, tr);
                    schema_rejected += 1;
                } else {
                    try self.pending_calls.append(a, .{
                        .id = try a.dupe(u8, tc.id),
                        .name = try a.dupe(u8, tc.name),
                        .arguments_json = try a.dupe(u8, tc.arguments_json),
                    });
                }
            }
        }

        try self.messages.append(a, msg);
        // Append auto-executed built-in context / schema-rejected tool results right after assistant turn.
        while (deferred_results.items.len > 0) {
            const tr = deferred_results.orderedRemove(0);
            try self.messages.append(a, tr);
        }

        var output_schema_retry_scheduled = false;
        if (self.pending_calls.items.len > 0) {
            self.phase = .needs_tool_results;
        } else if (auto_executed > 0 or schema_rejected > 0) {
            self.phase = .needs_request;
        } else if (self.output_schema) |os| {
            const check = validateAssistantOutputSchemaAlloc(a, os.value, self.last_assistant_text);
            if (check.valid) {
                self.last_output_schema_valid = true;
                if (self.last_output_schema_error.len > 0) {
                    a.free(self.last_output_schema_error);
                    self.last_output_schema_error = &.{};
                }
                self.phase = .done;
            } else {
                const err_reason = check.err_msg orelse try a.dupe(u8, "Output did not match output_schema");
                if (self.last_output_schema_error.len > 0) a.free(self.last_output_schema_error);
                self.last_output_schema_error = err_reason;
                self.last_output_schema_valid = false;

                if (self.output_schema_retries < self.output_schema_max_retries) {
                    self.output_schema_retries += 1;
                    var fix_msg: OwnedMessage = .{ .role = .user };
                    errdefer fix_msg.deinit(a);
                    const prompt = try a.print(
                        "Your previous response did not conform to the required JSON output_schema ({s}). Return ONLY a valid JSON value matching the schema with no surrounding prose.",
                        .{err_reason},
                    );
                    try fix_msg.texts.append(a, prompt);
                    try self.messages.append(a, fix_msg);
                    self.phase = .needs_request;
                    output_schema_retry_scheduled = true;
                } else {
                    self.phase = .done;
                }
            }
        } else {
            self.phase = .done;
        }

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("phase");
        try json.write(@tagName(self.phase));
        try json.objectField("stop_reason");
        try json.write(@tagName(self.last_stop_reason));
        try json.objectField("pending_host_calls");
        try json.write(self.pending_calls.items.len);
        try json.objectField("auto_executed_context_calls");
        try json.write(auto_executed);
        try json.objectField("schema_rejected_calls");
        try json.write(schema_rejected);
        if (self.last_output_schema_valid) |v| {
            try json.objectField("output_schema_valid");
            try json.write(v);
            if (!v and self.last_output_schema_error.len > 0) {
                try json.objectField("output_schema_error");
                try json.write(self.last_output_schema_error);
            }
            if (output_schema_retry_scheduled) {
                try json.objectField("output_schema_retry");
                try json.write(self.output_schema_retries);
            }
        }
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    fn executeBuiltinContextTool(self: *CoreSession, name: []const u8, args: std.json.Value) ![]u8 {
        const a = self.allocator;
        if (args != .object) return error.ExpectedObject;
        if (std.mem.eql(u8, name, "context_search")) {
            const q = getString(args.object, "query") orelse return error.MissingQuery;
            const id = getString(args.object, "id");
            const limit = getUsize(args.object, "limit") orelse 5;
            const ctx_lines = getUsize(args.object, "contextLines") orelse 2;
            return self.store.searchAlloc(a, q, id, limit, ctx_lines);
        }
        const id = getString(args.object, "id");
        const start_line = getUsize(args.object, "startLine") orelse 1;
        const limit = getUsize(args.object, "limit") orelse 100;
        return self.store.readAlloc(a, id, start_line, limit);
    }

    fn buildToolCallsActionAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("action");
        try json.write("tool_calls");
        try json.objectField("calls");
        try json.beginArray();
        for (self.pending_calls.items) |c| {
            if (c.fulfilled) continue;
            try json.beginObject();
            try json.objectField("id");
            try json.write(c.id);
            try json.objectField("name");
            try json.write(c.name);
            try json.objectField("arguments");
            try json.beginWriteRaw();
            try json.writer.writeAll(c.arguments_json);
            json.endWriteRaw();
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    fn buildDoneActionAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        const stats_json = try self.statsAlloc();
        defer a.free(stats_json);

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("action");
        try json.write("done");
        try json.objectField("stop_reason");
        try json.write(@tagName(self.last_stop_reason));
        try json.objectField("text");
        try json.write(self.last_assistant_text);
        try json.objectField("thinking");
        try json.write(self.last_assistant_thinking);
        if (self.last_output_schema_valid) |v| {
            try json.objectField("output_schema_valid");
            try json.write(v);
            if (!v and self.last_output_schema_error.len > 0) {
                try json.objectField("output_schema_error");
                try json.write(self.last_output_schema_error);
            }
        }
        try json.objectField("stats");
        try json.beginWriteRaw();
        try json.writer.writeAll(stats_json);
        json.endWriteRaw();
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    /// Submits a host tool result JSON (`{"tool_call_id","tool_name","output","is_error","hint"}`).
    /// Runs Zpi's pure-Zig BM25 Context Mode automatically on bulky outputs.
    pub fn submitToolResultAlloc(self: *CoreSession, payload_json: []const u8) ![]u8 {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, payload_json, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidToolResult;
        const obj = parsed.value.object;

        const call_id = getString(obj, "tool_call_id") orelse return error.MissingToolCallId;
        const tool_name = getString(obj, "tool_name") orelse "tool";
        const raw_output = getString(obj, "output") orelse "";
        const hint = getString(obj, "hint") orelse "";
        const is_error = getBool(obj, "is_error") orelse false;

        // Sanitize invalid UTF-8 / NUL bytes and enforce a bounded output cap.
        const output = try sanitizeAndBoundToolOutputAlloc(a, raw_output, self.max_tool_output_bytes);
        defer a.free(output);

        // Run real pure-Zig BM25 Context Mode indexing.
        const maybe_digest = try self.store.maybeIndexAlloc(a, tool_name, hint, output, is_error);
        const indexed = maybe_digest != null;
        const stored_text = maybe_digest orelse try a.dupe(u8, output);
        errdefer a.free(stored_text);

        var msg: OwnedMessage = .{
            .role = .tool_result,
            .tool_call_id = try a.dupe(u8, call_id),
            .tool_name = try a.dupe(u8, tool_name),
            .is_error = is_error,
        };
        errdefer msg.deinit(a);
        try msg.texts.append(a, stored_text);

        // Optional base64 image attachments from tool (e.g. browser screenshot).
        if (obj.get("images")) |iv| if (iv == .array) {
            for (iv.array.items) |img_val| {
                if (img_val != .object) continue;
                const mime = getString(img_val.object, "mime_type") orelse continue;
                const b64 = getString(img_val.object, "data") orelse continue;
                const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                const bytes = try a.alloc(u8, size);
                errdefer a.free(bytes);
                std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                try img.validate();
                const dup_mime = try a.dupe(u8, mime);
                errdefer a.free(dup_mime);
                try msg.images.append(a, .{ .bytes = bytes, .mime_type = dup_mime });
            }
        };

        try self.messages.append(a, msg);

        var remaining: usize = 0;
        for (self.pending_calls.items) |*c| {
            if (std.mem.eql(u8, c.id, call_id)) c.fulfilled = true;
            if (!c.fulfilled) remaining += 1;
        }
        if (remaining == 0 and self.phase == .needs_tool_results) {
            self.clearPendingCalls();
            self.phase = .needs_request;
        }

        const bytes_saved = output.len -| stored_text.len;
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("indexed");
        try json.write(indexed);
        try json.objectField("raw_bytes");
        try json.write(output.len);
        try json.objectField("stored_bytes");
        try json.write(stored_text.len);
        try json.objectField("bytes_saved");
        try json.write(bytes_saved);
        try json.objectField("remaining_calls");
        try json.write(remaining);
        try json.objectField("phase");
        try json.write(@tagName(self.phase));
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    pub fn searchContextAlloc(self: *CoreSession, query_json: []const u8) ![]u8 {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, query_json, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidQuery;
        const q = getString(parsed.value.object, "query") orelse return error.MissingQuery;
        const id = getString(parsed.value.object, "id");
        const limit = getUsize(parsed.value.object, "limit") orelse 5;
        const ctx_lines = getUsize(parsed.value.object, "contextLines") orelse 2;
        return self.store.searchAlloc(a, q, id, limit, ctx_lines);
    }

    pub fn statsAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();

        const raw_msgs = try tmp.alloc(model.Message, self.messages.items.len);
        for (self.messages.items, 0..) |*m, i| {
            raw_msgs[i] = .{
                .role = m.role,
                .content = try m.buildModelContent(tmp),
                .tool_call_id = m.tool_call_id,
                .tool_name = m.tool_name,
                .is_error = m.is_error,
            };
        }
        const tool_defs = try tmp.alloc(model.ToolDefinition, self.tools.items.len);
        for (self.tools.items, 0..) |*t, i| tool_defs[i] = t.asModel();
        const est_tokens = try context_budget.estimateInputTokens(tmp, raw_msgs, tool_defs);
        const cs = self.store.stats();

        const denom = self.total_usage.input_tokens + self.total_usage.cache_read_tokens;
        const hit_ratio: f64 = if (denom > 0)
            @as(f64, @floatFromInt(self.total_usage.cache_read_tokens)) / @as(f64, @floatFromInt(denom))
        else
            0.0;

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("version");
        try json.write(version.VERSION);
        try json.objectField("provider");
        try json.write(self.provider.wireName());
        try json.objectField("model");
        try json.write(self.model_id);
        try json.objectField("phase");
        try json.write(@tagName(self.phase));
        try json.objectField("turns");
        try json.write(self.turns);
        try json.objectField("compactions");
        try json.write(self.compactions);
        try json.objectField("messages");
        try json.write(self.messages.items.len);
        try json.objectField("estimated_context_tokens");
        try json.write(est_tokens);
        try json.objectField("usage");
        try json.beginObject();
        try json.objectField("input_tokens");
        try json.write(self.total_usage.input_tokens);
        try json.objectField("output_tokens");
        try json.write(self.total_usage.output_tokens);
        try json.objectField("total_tokens");
        try json.write(self.total_usage.total_tokens);
        try json.objectField("cache_read_tokens");
        try json.write(self.total_usage.cache_read_tokens);
        try json.objectField("cache_write_tokens");
        try json.write(self.total_usage.cache_write_tokens);
        try json.objectField("cache_hit_ratio");
        try json.write(hit_ratio);
        try json.endObject();
        try json.objectField("context_mode");
        try json.beginObject();
        try json.objectField("mode");
        try json.write(cs.mode.name());
        try json.objectField("indexed_count");
        try json.write(cs.indexed_count);
        try json.objectField("active_entries");
        try json.write(cs.active_entries);
        try json.objectField("raw_bytes_total");
        try json.write(cs.raw_bytes_total);
        try json.objectField("digest_bytes_total");
        try json.write(cs.digest_bytes_total);
        try json.objectField("bytes_saved_total");
        try json.write(cs.bytes_saved_total);
        try json.objectField("tokens_saved_estimate");
        try json.write(cs.tokens_saved_estimate);
        try json.objectField("search_calls");
        try json.write(cs.search_calls);
        try json.objectField("read_calls");
        try json.write(cs.read_calls);
        try json.endObject();
        try json.objectField("observation_mask");
        try json.beginObject();
        try json.objectField("last_masked_count");
        try json.write(self.last_masked_count);
        try json.objectField("last_images_pruned");
        try json.write(self.last_images_pruned);
        try json.objectField("last_bytes_saved");
        try json.write(self.last_mask_bytes_saved);
        try json.endObject();
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    fn applyCompactionSummary(self: *CoreSession, cut_index: usize, summary_text: []const u8) !void {
        const a = self.allocator;
        const clamped_cut = @min(cut_index, self.messages.items.len);

        var new_messages: std.ArrayList(OwnedMessage) = .empty;
        errdefer {
            for (new_messages.items) |*m| m.deinit(a);
            new_messages.deinit(a);
        }

        // Preserve leading system messages verbatim.
        var sys_end: usize = 0;
        while (sys_end < self.messages.items.len and self.messages.items[sys_end].role == .system) : (sys_end += 1) {
            try new_messages.append(a, try cloneOwnedMessage(a, &self.messages.items[sys_end]));
        }

        // Insert formatted compaction summary user message.
        const formatted = try compaction.formatSummaryUserText(a, summary_text);
        errdefer a.free(formatted);
        var sum_msg: OwnedMessage = .{ .role = .user };
        errdefer sum_msg.deinit(a);
        try sum_msg.texts.append(a, formatted);
        try new_messages.append(a, sum_msg);

        // Preserve trailing messages from cut_index onwards.
        const keep_start = @max(sys_end, clamped_cut);
        for (self.messages.items[keep_start..]) |*m| {
            try new_messages.append(a, try cloneOwnedMessage(a, m));
        }

        for (self.messages.items) |*m| m.deinit(a);
        self.messages.deinit(a);
        self.messages = new_messages;
    }

    /// Exports the complete session state (conversation history, thinking blocks,
    /// tool calls, base64 images, cumulative usage/compaction counters, and all
    /// active BM25 Context Mode entries) as versioned JSON for persistence in
    /// browser localStorage, IndexedDB, or Cloudflare Durable Objects.
    pub fn exportStateAlloc(self: *CoreSession) ![]u8 {
        const a = self.allocator;
        const entries = try self.store.exportEntriesAlloc(a);
        defer context_store.ContextStore.freeSerializedEntries(a, entries);

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("schema_version");
        try json.write(@as(u32, 1));
        try json.objectField("version");
        try json.write(version.VERSION);
        try json.objectField("provider");
        try json.write(self.provider.wireName());
        try json.objectField("model");
        try json.write(self.model_id);
        try json.objectField("turns");
        try json.write(self.turns);
        try json.objectField("compactions");
        try json.write(self.compactions);
        try json.objectField("usage");
        try json.beginObject();
        try json.objectField("input_tokens");
        try json.write(self.total_usage.input_tokens);
        try json.objectField("output_tokens");
        try json.write(self.total_usage.output_tokens);
        try json.objectField("total_tokens");
        try json.write(self.total_usage.total_tokens);
        try json.objectField("cache_read_tokens");
        try json.write(self.total_usage.cache_read_tokens);
        try json.objectField("cache_write_tokens");
        try json.write(self.total_usage.cache_write_tokens);
        try json.endObject();

        try json.objectField("messages");
        try json.beginArray();
        for (self.messages.items) |*m| {
            try json.beginObject();
            try json.objectField("role");
            try json.write(@tagName(m.role));
            if (m.tool_call_id) |id| {
                try json.objectField("tool_call_id");
                try json.write(id);
            }
            if (m.tool_name) |tn| {
                try json.objectField("tool_name");
                try json.write(tn);
            }
            if (m.is_error) {
                try json.objectField("is_error");
                try json.write(true);
            }
            if (m.texts.items.len > 0) {
                try json.objectField("texts");
                try json.beginArray();
                for (m.texts.items) |t| try json.write(t);
                try json.endArray();
            }
            if (m.thinkings.items.len > 0) {
                try json.objectField("thinkings");
                try json.beginArray();
                for (m.thinkings.items) |th| {
                    try json.beginObject();
                    try json.objectField("text");
                    try json.write(th.text);
                    if (th.signature) |s| {
                        try json.objectField("signature");
                        try json.write(s);
                    }
                    if (th.redacted_data) |s| {
                        try json.objectField("redacted_data");
                        try json.write(s);
                    }
                    if (th.item_id) |s| {
                        try json.objectField("item_id");
                        try json.write(s);
                    }
                    if (th.encrypted_content) |s| {
                        try json.objectField("encrypted_content");
                        try json.write(s);
                    }
                    try json.endObject();
                }
                try json.endArray();
            }
            if (m.images.items.len > 0) {
                try json.objectField("images");
                try json.beginArray();
                for (m.images.items) |img| {
                    const mimg: model.Image = .{ .bytes = img.bytes, .mime_type = img.mime_type };
                    try mimg.jsonStringify(&json);
                }
                try json.endArray();
            }
            if (m.tool_calls.items.len > 0) {
                try json.objectField("tool_calls");
                try json.beginArray();
                for (m.tool_calls.items) |tc| {
                    try json.beginObject();
                    try json.objectField("id");
                    try json.write(tc.id);
                    try json.objectField("name");
                    try json.write(tc.name);
                    try json.objectField("arguments");
                    try json.beginWriteRaw();
                    try json.writer.writeAll(tc.arguments_json);
                    json.endWriteRaw();
                    if (tc.thought_signature) |sig| {
                        try json.objectField("thought_signature");
                        try json.write(sig);
                    }
                    try json.endObject();
                }
                try json.endArray();
            }
            try json.endObject();
        }
        try json.endArray();

        try json.objectField("context_entries");
        try json.beginArray();
        for (entries) |entry| {
            try json.beginObject();
            try json.objectField("id");
            try json.write(entry.id);
            try json.objectField("tool_name");
            try json.write(entry.tool_name);
            try json.objectField("hint");
            try json.write(entry.hint);
            try json.objectField("content");
            try json.write(entry.content);
            try json.objectField("digest_bytes");
            try json.write(entry.digest_bytes);
            try json.objectField("is_error");
            try json.write(entry.is_error);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
        return a.dupe(u8, out.written());
    }

    /// Restores a previously exported session snapshot JSON into this session.
    pub fn importStateAlloc(self: *CoreSession, state_json: []const u8) ![]u8 {
        const a = self.allocator;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, state_json, .{ .parse_numbers = false });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidState;
        const obj = parsed.value.object;

        const schema_ver = getUsize(obj, "schema_version") orelse 1;
        if (schema_ver != 1) return error.UnsupportedStateVersion;

        var restored_msgs: std.ArrayList(OwnedMessage) = .empty;
        errdefer {
            for (restored_msgs.items) |*m| m.deinit(a);
            restored_msgs.deinit(a);
        }

        if (obj.get("messages")) |mv| if (mv == .array) {
            for (mv.array.items) |item| {
                if (item != .object) return error.InvalidState;
                const mobj = item.object;
                const role_str = getString(mobj, "role") orelse return error.InvalidState;
                const role = parseRole(role_str) orelse return error.InvalidState;

                var msg: OwnedMessage = .{
                    .role = role,
                    .tool_call_id = if (getString(mobj, "tool_call_id")) |s| try a.dupe(u8, s) else null,
                    .tool_name = if (getString(mobj, "tool_name")) |s| try a.dupe(u8, s) else null,
                    .is_error = getBool(mobj, "is_error") orelse false,
                };
                errdefer msg.deinit(a);

                if (mobj.get("texts")) |tv| if (tv == .array) {
                    for (tv.array.items) |t| if (t == .string) {
                        try msg.texts.append(a, try a.dupe(u8, t.string));
                    };
                };
                if (mobj.get("thinkings")) |thv| if (thv == .array) {
                    for (thv.array.items) |th_item| if (th_item == .object) {
                        const to = th_item.object;
                        const text = getString(to, "text") orelse "";
                        try msg.thinkings.append(a, .{
                            .text = try a.dupe(u8, text),
                            .signature = if (getString(to, "signature")) |s| try a.dupe(u8, s) else null,
                            .redacted_data = if (getString(to, "redacted_data")) |s| try a.dupe(u8, s) else null,
                            .item_id = if (getString(to, "item_id")) |s| try a.dupe(u8, s) else null,
                            .encrypted_content = if (getString(to, "encrypted_content")) |s| try a.dupe(u8, s) else null,
                        });
                    };
                };
                if (mobj.get("images")) |iv| if (iv == .array) {
                    for (iv.array.items) |img_val| if (img_val == .object) {
                        const mime = getString(img_val.object, "mime_type") orelse continue;
                        const b64 = getString(img_val.object, "data") orelse continue;
                        const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                        const bytes = try a.alloc(u8, size);
                        errdefer a.free(bytes);
                        std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                        const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                        try img.validate();
                        const dup_mime = try a.dupe(u8, mime);
                        errdefer a.free(dup_mime);
                        try msg.images.append(a, .{ .bytes = bytes, .mime_type = dup_mime });
                    };
                };
                if (mobj.get("tool_calls")) |tcv| if (tcv == .array) {
                    for (tcv.array.items) |tc_val| if (tc_val == .object) {
                        const tco = tc_val.object;
                        const id = getString(tco, "id") orelse return error.InvalidState;
                        const name = getString(tco, "name") orelse return error.InvalidState;
                        const args_val = tco.get("arguments") orelse std.json.Value{ .object = .empty };
                        var args_out = std.Io.Writer.Allocating.init(a);
                        defer args_out.deinit();
                        var json_w: std.json.Stringify = .{ .writer = &args_out.writer };
                        try json_w.write(args_val);
                        const args_json = try a.dupe(u8, args_out.written());
                        errdefer a.free(args_json);
                        const args_parsed = try std.json.parseFromSlice(std.json.Value, a, args_json, .{ .parse_numbers = false });
                        errdefer args_parsed.deinit();
                        try msg.tool_calls.append(a, .{
                            .id = try a.dupe(u8, id),
                            .name = try a.dupe(u8, name),
                            .arguments_json = args_json,
                            .arguments_parsed = args_parsed,
                            .thought_signature = if (getString(tco, "thought_signature")) |s| try a.dupe(u8, s) else null,
                        });
                    };
                };
                try restored_msgs.append(a, msg);
            }
        };

        // Commit state cleanly.
        if (self.stream) |s| {
            s.deinit();
            self.stream = null;
        }
        if (self.pending_compaction) |*pc| {
            pc.deinit(a);
            self.pending_compaction = null;
        }
        self.clearPendingCalls();
        for (self.messages.items) |*m| m.deinit(a);
        self.messages.deinit(a);
        self.messages = restored_msgs;

        self.turns = getU64(obj, "turns") orelse 0;
        self.compactions = getU64(obj, "compactions") orelse 0;
        self.total_usage = .{};
        if (obj.get("usage")) |uv| if (uv == .object) {
            self.total_usage.input_tokens = getU64(uv.object, "input_tokens") orelse 0;
            self.total_usage.output_tokens = getU64(uv.object, "output_tokens") orelse 0;
            self.total_usage.total_tokens = getU64(uv.object, "total_tokens") orelse 0;
            self.total_usage.cache_read_tokens = getU64(uv.object, "cache_read_tokens") orelse 0;
            self.total_usage.cache_write_tokens = getU64(uv.object, "cache_write_tokens") orelse 0;
        };

        self.store.clear();
        var restored_entries: usize = 0;
        if (obj.get("context_entries")) |cev| if (cev == .array) {
            for (cev.array.items) |ce| if (ce == .object) {
                const eo = ce.object;
                const id = getString(eo, "id") orelse continue;
                const tn = getString(eo, "tool_name") orelse "tool";
                const hint = getString(eo, "hint") orelse "";
                const content = getString(eo, "content") orelse "";
                const digest_bytes = getUsize(eo, "digest_bytes") orelse @min(content.len, 1024);
                const is_err = getBool(eo, "is_error") orelse false;
                try self.store.restoreEntry(id, tn, hint, content, digest_bytes, is_err);
                restored_entries += 1;
            };
        };

        self.phase = .idle;
        return a.print(
            "{{\"ok\":true,\"messages\":{d},\"context_entries\":{d},\"turns\":{d},\"compactions\":{d}}}",
            .{ self.messages.items.len, restored_entries, self.turns, self.compactions },
        );
    }

    fn clearPendingCalls(self: *CoreSession) void {
        for (self.pending_calls.items) |*c| c.deinit(self.allocator);
        self.pending_calls.clearRetainingCapacity();
    }
};

fn cloneOwnedMessage(a: std.mem.Allocator, src: *const OwnedMessage) !OwnedMessage {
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

fn parseRole(name: []const u8) ?model.Role {
    if (std.mem.eql(u8, name, "system")) return .system;
    if (std.mem.eql(u8, name, "user")) return .user;
    if (std.mem.eql(u8, name, "assistant")) return .assistant;
    if (std.mem.eql(u8, name, "tool_result")) return .tool_result;
    return null;
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n < 0) return null;
    return @intCast(n);
}

fn defaultEndpoint(kind: ProviderKind) []const u8 {
    return switch (kind) {
        .openai => "https://api.openai.com/v1/chat/completions",
        .openai_responses => "https://api.openai.com/v1/responses",
        .anthropic => "https://api.anthropic.com/v1/messages",
        .gemini => "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
    };
}

fn parseThinkingLevel(name: []const u8) model.ThinkingLevel {
    if (std.mem.eql(u8, name, "minimal")) return .minimal;
    if (std.mem.eql(u8, name, "low")) return .low;
    if (std.mem.eql(u8, name, "medium")) return .medium;
    if (std.mem.eql(u8, name, "high")) return .high;
    if (std.mem.eql(u8, name, "xhigh")) return .xhigh;
    if (std.mem.eql(u8, name, "max")) return .max;
    return .off;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getUsize(obj: std.json.ObjectMap, key: []const u8) ?usize {
    const v = obj.get(key) orelse return null;
    const n: i64 = switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return null,
        else => return null,
    };
    if (n < 0) return null;
    return @intCast(n);
}

fn sanitizeToolIdentAlloc(a: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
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

fn buildExposedToolNameAlloc(a: std.mem.Allocator, namespace: ?[]const u8, raw_name: []const u8) ![]u8 {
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

// ---------------------------------------------------------------------------
// Sans-I/O MCP Streamable HTTP Client Codec (JSON-RPC 2.0 + SSE)
// ---------------------------------------------------------------------------

const mcp_default_protocol_version = "2025-11-25";

/// Encodes an MCP JSON-RPC 2.0 request / notification into a Streamable HTTP
/// request envelope (`{ method: "POST", headers, body, is_notification }`).
pub fn mcpEncodeRequestAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, input_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMcpRequest;
    const obj = parsed.value.object;

    const method = getString(obj, "method") orelse return error.MissingMcpMethod;
    if (method.len == 0) return error.MissingMcpMethod;

    const proto_ver = getString(obj, "protocol_version") orelse mcp_default_protocol_version;
    const session_id = getString(obj, "session_id");
    const is_notif = std.mem.startsWith(u8, method, "notifications/") or (getBool(obj, "notification") orelse false);

    // Build inner JSON-RPC 2.0 body.
    var rpc_buf = std.Io.Writer.Allocating.init(a);
    defer rpc_buf.deinit();
    var rjw: std.json.Stringify = .{ .writer = &rpc_buf.writer };
    try rjw.beginObject();
    try rjw.objectField("jsonrpc");
    try rjw.write("2.0");
    if (!is_notif) {
        try rjw.objectField("id");
        if (obj.get("id")) |id_v| {
            try rjw.write(id_v);
        } else {
            try rjw.write(@as(i64, 1));
        }
    }
    try rjw.objectField("method");
    try rjw.write(method);
    if (obj.get("params")) |params_v| {
        try rjw.objectField("params");
        try rjw.write(params_v);
    } else if (std.mem.eql(u8, method, "initialize")) {
        const client_name = getString(obj, "client_name") orelse "zpi-wasm";
        const client_ver = getString(obj, "client_version") orelse version.VERSION;
        try rjw.objectField("params");
        try rjw.beginObject();
        try rjw.objectField("protocolVersion");
        try rjw.write(proto_ver);
        try rjw.objectField("capabilities");
        try rjw.beginObject();
        try rjw.endObject();
        try rjw.objectField("clientInfo");
        try rjw.beginObject();
        try rjw.objectField("name");
        try rjw.write(client_name);
        try rjw.objectField("version");
        try rjw.write(client_ver);
        try rjw.endObject();
        try rjw.endObject();
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try rjw.objectField("params");
        try rjw.beginObject();
        if (getString(obj, "cursor")) |c| {
            try rjw.objectField("cursor");
            try rjw.write(c);
        }
        try rjw.endObject();
    }
    try rjw.endObject();

    // Wrap into Streamable HTTP envelope.
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("method");
    try jw.write("POST");
    try jw.objectField("headers");
    try jw.beginObject();
    try jw.objectField("Content-Type");
    try jw.write("application/json");
    try jw.objectField("Accept");
    try jw.write("application/json, text/event-stream");
    try jw.objectField("MCP-Protocol-Version");
    try jw.write(proto_ver);
    if (session_id) |sid| {
        if (sid.len > 0) {
            try jw.objectField("Mcp-Session-Id");
            try jw.write(sid);
        }
    }
    try jw.endObject();
    try jw.objectField("body");
    try jw.write(rpc_buf.written());
    try jw.objectField("is_notification");
    try jw.write(is_notif);
    try jw.endObject();
    return out.toOwnedSlice();
}

const McpSseCollector = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayList([]u8) = .empty,

    fn deinit(self: *McpSseCollector) void {
        for (self.frames.items) |f| self.allocator.free(f);
        self.frames.deinit(self.allocator);
    }

    fn emit(ctx: *anyopaque, ev: sse.Event) anyerror!void {
        const self: *McpSseCollector = @ptrCast(@alignCast(ctx));
        const trimmed = std.mem.trim(u8, ev.data, " \t\r\n");
        if (trimmed.len == 0) return;
        try self.frames.append(self.allocator, try self.allocator.dupe(u8, trimmed));
    }
};

fn jsonValueEql(a_val: std.json.Value, b_val: std.json.Value) bool {
    return switch (a_val) {
        .integer => |ai| switch (b_val) {
            .integer => |bi| ai == bi,
            else => false,
        },
        .string => |as| switch (b_val) {
            .string => |bs| std.mem.eql(u8, as, bs),
            else => false,
        },
        else => false,
    };
}

/// Decodes a Streamable HTTP MCP response (`application/json` or `text/event-stream`)
/// into normalized JSON for `initialize`, `tools_list`, `tools_call`, or `raw`.
pub fn mcpDecodeResponseAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed_in = try std.json.parseFromSlice(std.json.Value, a, input_json, .{});
    defer parsed_in.deinit();
    if (parsed_in.value != .object) return error.InvalidMcpResponse;
    const in_obj = parsed_in.value.object;

    const content_type = getString(in_obj, "content_type") orelse "application/json";
    const raw_body = getString(in_obj, "body") orelse "";
    const kind = getString(in_obj, "kind") orelse "raw";
    const expected_id = in_obj.get("expected_id");

    // Extract candidate JSON-RPC payload (either direct JSON or SSE event frames).
    var chosen_json: ?[]u8 = null;
    defer if (chosen_json) |buf| a.free(buf);

    if (containsAsciiIgnoreCase(content_type, "text/event-stream")) {
        var collector: McpSseCollector = .{ .allocator = a };
        defer collector.deinit();
        var dec = sse.Decoder.init(a, 4 * 1024 * 1024);
        defer dec.deinit();
        const sink: sse.Sink = .{ .context = &collector, .emit = McpSseCollector.emit };
        try dec.feed(raw_body, sink);
        // Ensure final event is flushed if stream ended without trailing blank line.
        if (!std.mem.endsWith(u8, raw_body, "\n\n") and !std.mem.endsWith(u8, raw_body, "\r\n\r\n")) {
            try dec.feed("\n\n", sink);
        }
        try dec.finish();

        // Prefer frame matching expected_id; fallback to last JSON-RPC response frame (with result or error).
        for (collector.frames.items) |frame| {
            const fp = std.json.parseFromSlice(std.json.Value, a, frame, .{}) catch continue;
            defer fp.deinit();
            if (fp.value != .object) continue;
            const fo = fp.value.object;
            if (fo.get("result") == null and fo.get("error") == null) continue;
            if (expected_id) |eid| {
                if (fo.get("id")) |fid| {
                    if (jsonValueEql(eid, fid)) {
                        if (chosen_json) |old| a.free(old);
                        chosen_json = try a.dupe(u8, frame);
                        break;
                    }
                }
            }
            if (chosen_json) |old| a.free(old);
            chosen_json = try a.dupe(u8, frame);
        }
        if (chosen_json == null) return error.EmptyMcpStream;
    } else {
        const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
        if (trimmed.len == 0) {
            return a.dupe(u8, "{\"ok\":true,\"empty\":true}");
        }
        chosen_json = try a.dupe(u8, trimmed);
    }

    const rpc_parsed = try std.json.parseFromSlice(std.json.Value, a, chosen_json.?, .{});
    defer rpc_parsed.deinit();
    if (rpc_parsed.value != .object) return error.InvalidMcpResponse;
    const rpc_obj = rpc_parsed.value.object;

    if (rpc_obj.get("error")) |err_val| {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("error");
        try jw.write(err_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    const res_val = rpc_obj.get("result") orelse return error.MissingMcpResult;

    if (std.mem.eql(u8, kind, "initialize")) {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        if (res_val == .object) {
            const ro = res_val.object;
            try jw.objectField("protocol_version");
            try jw.write(getString(ro, "protocolVersion") orelse mcp_default_protocol_version);
            if (ro.get("serverInfo")) |si| {
                try jw.objectField("server_info");
                try jw.write(si);
            }
            if (ro.get("capabilities")) |caps| {
                try jw.objectField("capabilities");
                try jw.write(caps);
            }
            if (getString(ro, "instructions")) |instr| {
                try jw.objectField("instructions");
                try jw.write(instr);
            }
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (std.mem.eql(u8, kind, "tools_list")) {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("tools");
        try jw.beginArray();
        if (res_val == .object) {
            if (res_val.object.get("tools")) |tv| if (tv == .array) {
                for (tv.array.items) |item| {
                    if (item != .object) continue;
                    const tname = getString(item.object, "name") orelse continue;
                    const tdesc = getString(item.object, "description") orelse "";
                    const tschema = item.object.get("inputSchema") orelse item.object.get("parameters") orelse std.json.Value{ .object = .empty };
                    try jw.beginObject();
                    try jw.objectField("name");
                    try jw.write(tname);
                    try jw.objectField("description");
                    try jw.write(tdesc);
                    try jw.objectField("parameters");
                    try jw.write(tschema);
                    try jw.endObject();
                }
            };
        }
        try jw.endArray();
        if (res_val == .object) {
            if (getString(res_val.object, "nextCursor")) |nc| {
                try jw.objectField("next_cursor");
                try jw.write(nc);
            }
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (std.mem.eql(u8, kind, "tools_call")) {
        var text_out: std.ArrayList(u8) = .empty;
        defer text_out.deinit(a);

        const ImgRef = struct { mime_type: []const u8, data: []const u8 };
        var images: std.ArrayList(ImgRef) = .empty;
        defer images.deinit(a);

        var is_err = false;
        if (res_val == .object) {
            const ro = res_val.object;
            is_err = getBool(ro, "isError") orelse false;
            if (ro.get("content")) |cv| if (cv == .array) {
                for (cv.array.items) |item| {
                    if (item != .object) continue;
                    const ctype = getString(item.object, "type") orelse "";
                    if (std.mem.eql(u8, ctype, "text")) {
                        if (getString(item.object, "text")) |t| {
                            if (text_out.items.len > 0) try text_out.append(a, '\n');
                            try text_out.appendSlice(a, t);
                        }
                    } else if (std.mem.eql(u8, ctype, "image")) {
                        const mime = getString(item.object, "mimeType") orelse "image/png";
                        if (getString(item.object, "data")) |d| {
                            try images.append(a, .{ .mime_type = mime, .data = d });
                        }
                    } else if (std.mem.eql(u8, ctype, "resource")) {
                        if (item.object.get("resource")) |rv| if (rv == .object) {
                            if (getString(rv.object, "text")) |rt| {
                                if (text_out.items.len > 0) try text_out.append(a, '\n');
                                try text_out.appendSlice(a, rt);
                            }
                        };
                    }
                }
            };
            if (text_out.items.len == 0) {
                if (ro.get("structuredContent")) |sc| {
                    var sc_buf = std.Io.Writer.Allocating.init(a);
                    defer sc_buf.deinit();
                    var sjw: std.json.Stringify = .{ .writer = &sc_buf.writer };
                    try sjw.write(sc);
                    try text_out.appendSlice(a, sc_buf.written());
                }
            }
        }

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("output");
        try jw.write(text_out.items);
        try jw.objectField("is_error");
        try jw.write(is_err);
        if (images.items.len > 0) {
            try jw.objectField("images");
            try jw.beginArray();
            for (images.items) |img| {
                try jw.beginObject();
                try jw.objectField("mime_type");
                try jw.write(img.mime_type);
                try jw.objectField("data");
                try jw.write(img.data);
                try jw.endObject();
            }
            try jw.endArray();
        }
        try jw.objectField("raw_result");
        try jw.write(res_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    if (rpc_obj.get("id")) |id_v| {
        try jw.objectField("id");
        try jw.write(id_v);
    }
    try jw.objectField("result");
    try jw.write(res_val);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn sanitizeAndBoundToolOutputAlloc(a: std.mem.Allocator, raw: []const u8, max_bytes: usize) ![]u8 {
    // 1. Lossy UTF-8 + NUL byte sanitization so malformed binary tool results never break JSON/LLM context.
    var clean: std.ArrayList(u8) = .empty;
    errdefer clean.deinit(a);
    try clean.ensureTotalCapacity(a, @min(raw.len, max_bytes));

    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b == 0) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try clean.append(a, b);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try clean.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len and std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
            try clean.appendSlice(a, raw[i .. i + seq_len]);
            i += seq_len;
        } else {
            try clean.appendSlice(a, "\xef\xbf\xbd");
            i += 1;
        }
    }

    if (clean.items.len <= max_bytes) return clean.toOwnedSlice(a);

    // 2. Hard cap with head + tail preservation so WASM linear memory stays bounded.
    const head_budget = (max_bytes * 2) / 3;
    const tail_budget = max_bytes - head_budget;
    var head_end = @min(head_budget, clean.items.len);
    while (head_end > 0 and (clean.items[head_end] & 0xC0) == 0x80) head_end -= 1;

    var tail_start = clean.items.len - @min(tail_budget, clean.items.len - head_end);
    while (tail_start < clean.items.len and (clean.items[tail_start] & 0xC0) == 0x80) tail_start += 1;

    const omitted = tail_start -| head_end;
    const bounded = try a.print("{s}\n... [truncated {d} bytes by zpi-core output limit] ...\n{s}", .{
        clean.items[0..head_end],
        omitted,
        clean.items[tail_start..],
    });
    clean.deinit(a);
    return bounded;
}

const OutputSchemaCheck = struct {
    valid: bool,
    err_msg: ?[]u8 = null,
};

fn extractJsonCandidate(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return trimmed;
    if (std.mem.startsWith(u8, trimmed, "```")) {
        if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
            const after = trimmed[nl + 1 ..];
            if (std.mem.lastIndexOf(u8, after, "```")) |end_fence| {
                return std.mem.trim(u8, after[0..end_fence], " \t\r\n");
            }
        }
    }
    return trimmed;
}

fn validateAssistantOutputSchemaAlloc(a: std.mem.Allocator, schema_val: std.json.Value, raw_text: []const u8) OutputSchemaCheck {
    const candidate = extractJsonCandidate(raw_text);
    if (candidate.len == 0) {
        return .{ .valid = false, .err_msg = a.dupe(u8, "empty response; expected JSON") catch null };
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a, candidate, .{ .parse_numbers = false }) catch {
        return .{ .valid = false, .err_msg = a.dupe(u8, "response is not valid JSON") catch null };
    };
    defer parsed.deinit();

    const outcome = schema.validate(a, schema_val, parsed.value) catch |err| {
        return .{ .valid = false, .err_msg = a.print("schema validation error: {s}", .{@errorName(err)}) catch null };
    };
    return switch (outcome) {
        .valid => .{ .valid = true },
        .invalid => |reason| blk: {
            defer a.free(reason);
            break :blk .{ .valid = false, .err_msg = a.dupe(u8, reason) catch null };
        },
    };
}

// ---------------------------------------------------------------------------
// Sans-I/O MCP Server Frame Handler (for Cloudflare Workers / Edge Hosts)
// ---------------------------------------------------------------------------

fn writeRpcIdField(jw: *std.json.Stringify, id_val: ?std.json.Value) !void {
    try jw.objectField("id");
    if (id_val) |id| try jw.write(id) else try jw.write(null);
}

fn encodeMcpRpcErrorAlloc(a: std.mem.Allocator, id_val: ?std.json.Value, code: i32, message: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeRpcIdField(&jw, id_val);
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code);
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn wrapMcpServerResponseAlloc(a: std.mem.Allocator, http_status: u16, is_init: bool, response_json: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write("response");
    try jw.objectField("http_status");
    try jw.write(http_status);
    try jw.objectField("is_initialize");
    try jw.write(is_init);
    try jw.objectField("response_json");
    try jw.write(response_json);
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Processes a single incoming Streamable HTTP MCP JSON-RPC 2.0 request frame
/// without any host I/O. Handles `initialize`, `notifications/*`, `ping`,
/// `tools/list`, `resources/list`, `prompts/list`, and schema-validated `tools/call`.
pub fn mcpHandleRequestAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed_in = try std.json.parseFromSlice(std.json.Value, a, input_json, .{ .parse_numbers = false });
    defer parsed_in.deinit();
    if (parsed_in.value != .object) return error.InvalidMcpRequest;
    const in_obj = parsed_in.value.object;

    const raw_body = getString(in_obj, "body") orelse "";
    const server_name = getString(in_obj, "server_name") orelse "zpi-wasm-mcp";
    const server_version = getString(in_obj, "server_version") orelse version.VERSION;
    const instructions = getString(in_obj, "instructions");
    const tools_arr = if (in_obj.get("tools")) |tv| (if (tv == .array) tv.array.items else &[_]std.json.Value{}) else &[_]std.json.Value{};

    const rpc_parsed = std.json.parseFromSlice(std.json.Value, a, raw_body, .{ .parse_numbers = false }) catch {
        const err_j = try encodeMcpRpcErrorAlloc(a, null, -32700, "Parse error");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    };
    defer rpc_parsed.deinit();

    if (rpc_parsed.value != .object) {
        const err_j = try encodeMcpRpcErrorAlloc(a, null, -32600, "Invalid Request");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    }
    const obj = rpc_parsed.value.object;
    const id_val = obj.get("id");
    const method = getString(obj, "method") orelse {
        if (id_val == null) return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
        const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32600, "Invalid Request: missing method");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    };

    if (std.mem.startsWith(u8, method, "notifications/")) {
        return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
    }

    if (std.mem.eql(u8, method, "initialize")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("protocolVersion");
        try jw.write(mcp_default_protocol_version);
        try jw.objectField("capabilities");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginObject();
        try jw.objectField("listChanged");
        try jw.write(false);
        try jw.endObject();
        try jw.endObject();
        try jw.objectField("serverInfo");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(server_name);
        try jw.objectField("version");
        try jw.write(server_version);
        try jw.endObject();
        if (instructions) |instr| {
            try jw.objectField("instructions");
            try jw.write(instr);
        }
        try jw.endObject();
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, true, rbuf.written());
    }

    if (std.mem.eql(u8, method, "ping") or std.mem.eql(u8, method, "resources/list") or std.mem.eql(u8, method, "prompts/list")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        if (std.mem.eql(u8, method, "ping")) {
            try jw.beginObject();
            try jw.endObject();
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try jw.beginObject();
            try jw.objectField("resources");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();
        } else {
            try jw.beginObject();
            try jw.objectField("prompts");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, false, rbuf.written());
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginArray();
        for (tools_arr) |item| {
            if (item != .object) continue;
            const tname = getString(item.object, "name") orelse continue;
            const tdesc = getString(item.object, "description") orelse "";
            const tschema = item.object.get("inputSchema") orelse item.object.get("parameters") orelse std.json.Value{ .object = .empty };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(tname);
            try jw.objectField("description");
            try jw.write(tdesc);
            try jw.objectField("inputSchema");
            try jw.write(tschema);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, false, rbuf.written());
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: missing params");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        };
        if (params != .object) {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: expected object");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        }
        const tname = getString(params.object, "name") orelse {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: missing tool name");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        };
        var empty_args = std.json.ObjectMap.empty;
        const args_val: std.json.Value = if (params.object.get("arguments")) |v| blk: {
            if (v != .object) {
                const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: arguments must be object");
                defer a.free(err_j);
                return wrapMcpServerResponseAlloc(a, 200, false, err_j);
            }
            break :blk v;
        } else .{ .object = empty_args };
        _ = &empty_args;

        var matched_schema: ?std.json.Value = null;
        var found_tool = false;
        for (tools_arr) |item| {
            if (item != .object) continue;
            const cand = getString(item.object, "name") orelse continue;
            if (std.mem.eql(u8, cand, tname)) {
                found_tool = true;
                matched_schema = item.object.get("inputSchema") orelse item.object.get("parameters");
                break;
            }
        }
        if (!found_tool) {
            const msg = try a.print("Unknown tool: {s}", .{tname});
            defer a.free(msg);
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, msg);
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        }

        if (matched_schema) |ms| {
            const outcome = schema.validate(a, ms, args_val) catch |err| {
                const msg = try a.print("Tool schema error: {s}", .{@errorName(err)});
                defer a.free(msg);
                const tr_j = try encodeMcpServerToolResultJsonAlloc(a, id_val, msg, &.{}, true);
                defer a.free(tr_j);
                return wrapMcpServerResponseAlloc(a, 200, false, tr_j);
            };
            switch (outcome) {
                .valid => {},
                .invalid => |reason| {
                    defer a.free(reason);
                    const msg = try a.print("Invalid arguments for tool '{s}': {s}", .{ tname, reason });
                    defer a.free(msg);
                    const tr_j = try encodeMcpServerToolResultJsonAlloc(a, id_val, msg, &.{}, true);
                    defer a.free(tr_j);
                    return wrapMcpServerResponseAlloc(a, 200, false, tr_j);
                },
            }
        }

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write("tool_call");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("tool_name");
        try jw.write(tname);
        try jw.objectField("arguments");
        try jw.write(args_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (id_val == null) return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
    const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32601, "Method not found");
    defer a.free(err_j);
    return wrapMcpServerResponseAlloc(a, 200, false, err_j);
}

const McpImgRef = struct { mime_type: []const u8, data: []const u8 };

fn encodeMcpServerToolResultJsonAlloc(
    a: std.mem.Allocator,
    id_val: ?std.json.Value,
    text: []const u8,
    images: []const McpImgRef,
    is_error: bool,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeRpcIdField(&jw, id_val);
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("content");
    try jw.beginArray();
    if (text.len > 0 or images.len == 0) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("text");
        try jw.objectField("text");
        try jw.write(text);
        try jw.endObject();
    }
    for (images) |img| {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("image");
        try jw.objectField("mimeType");
        try jw.write(img.mime_type);
        try jw.objectField("data");
        try jw.write(img.data);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("isError");
    try jw.write(is_error);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Encodes a host-executed MCP tool result into a JSON-RPC 2.0 `tools/call` response body.
pub fn mcpEncodeToolResultAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, input_json, .{ .parse_numbers = false });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidToolResult;
    const obj = parsed.value.object;

    const id_val = obj.get("id");
    const output = getString(obj, "output") orelse "";
    const is_error = getBool(obj, "is_error") orelse false;

    var imgs: std.ArrayList(McpImgRef) = .empty;
    defer imgs.deinit(a);
    if (obj.get("images")) |iv| if (iv == .array) {
        for (iv.array.items) |item| {
            if (item != .object) continue;
            const mime = getString(item.object, "mime_type") orelse getString(item.object, "mimeType") orelse "image/png";
            const data = getString(item.object, "data") orelse continue;
            try imgs.append(a, .{ .mime_type = mime, .data = data });
        }
    };

    return encodeMcpServerToolResultJsonAlloc(a, id_val, output, imgs.items, is_error);
}

// ---------------------------------------------------------------------------
// C-ABI WASM Exports (compiled only for wasm32 targets)
// ---------------------------------------------------------------------------

const wasm_abi = if (is_wasm) struct {
    const gpa = std.heap.wasm_allocator;
    var last_result: []u8 = &.{};

    fn setResult(bytes: []u8) void {
        if (last_result.len > 0) gpa.free(last_result);
        last_result = bytes;
    }

    fn setError(err: anyerror) i32 {
        const msg = gpa.print("{{\"error\":\"{s}\"}}", .{@errorName(err)}) catch {
            if (last_result.len > 0) gpa.free(last_result);
            last_result = &.{};
            return -1;
        };
        setResult(msg);
        return -1;
    }

    pub export fn zpi_alloc(len: usize) ?[*]u8 {
        if (len == 0) return null;
        const slice = gpa.alloc(u8, len) catch return null;
        return slice.ptr;
    }

    pub export fn zpi_free(ptr: ?[*]u8, len: usize) void {
        const p = ptr orelse return;
        if (len == 0) return;
        gpa.free(p[0..len]);
    }

    pub export fn zpi_result_ptr() [*]const u8 {
        return last_result.ptr;
    }

    pub export fn zpi_result_len() usize {
        return last_result.len;
    }

    pub export fn zpi_version() i32 {
        const out = gpa.print("{{\"version\":\"{s}\",\"target\":\"wasm32-freestanding\"}}", .{version.VERSION}) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_create(cfg_ptr: [*]const u8, cfg_len: usize) usize {
        const session = CoreSession.createFromJson(gpa, cfg_ptr[0..cfg_len]) catch |err| {
            _ = setError(err);
            return 0;
        };
        return @intFromPtr(session);
    }

    pub export fn zpi_session_destroy(handle: usize) void {
        if (handle == 0) return;
        const session: *CoreSession = @ptrFromInt(handle);
        session.deinit();
    }

    pub export fn zpi_session_push_user(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        session.pushUser(ptr[0..len]) catch |err| return setError(err);
        const ok = gpa.dupe(u8, "{\"ok\":true}") catch |err| return setError(err);
        setResult(ok);
        return 0;
    }

    pub export fn zpi_session_step(handle: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.stepAlloc() catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_feed_sse(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.feedSseAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_finish_stream(handle: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.finishStreamAlloc() catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_submit_tool_result(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.submitToolResultAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_stats(handle: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.statsAlloc() catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_search_context(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.searchContextAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_compact(handle: usize, ptr: ?[*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const opts: []const u8 = if (ptr) |p| p[0..len] else "";
        const out = session.requestCompactionAlloc(opts) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_export_state(handle: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.exportStateAlloc() catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_import_state(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.importStateAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_register_tools(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.registerToolsAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_mcp_encode_request(ptr: [*]const u8, len: usize) i32 {
        const out = mcpEncodeRequestAlloc(gpa, ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_mcp_decode_response(ptr: [*]const u8, len: usize) i32 {
        const out = mcpDecodeResponseAlloc(gpa, ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_abort(handle: usize, ptr: ?[*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const opts: []const u8 = if (ptr) |p| p[0..len] else "";
        const out = session.abortAlloc(opts) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_update_config(handle: usize, ptr: [*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const out = session.updateConfigAlloc(ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_get_messages(handle: usize, ptr: ?[*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const opts: []const u8 = if (ptr) |p| p[0..len] else "";
        const out = session.getMessagesAlloc(opts) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_session_rewind(handle: usize, ptr: ?[*]const u8, len: usize) i32 {
        if (handle == 0) return setError(error.InvalidHandle);
        const session: *CoreSession = @ptrFromInt(handle);
        const opts: []const u8 = if (ptr) |p| p[0..len] else "";
        const out = session.rewindAlloc(opts) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_mcp_handle_request(ptr: [*]const u8, len: usize) i32 {
        const out = mcpHandleRequestAlloc(gpa, ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }

    pub export fn zpi_mcp_encode_tool_result(ptr: [*]const u8, len: usize) i32 {
        const out = mcpEncodeToolResultAlloc(gpa, ptr[0..len]) catch |err| return setError(err);
        setResult(out);
        return 0;
    }
} else struct {};

comptime {
    if (is_wasm) {
        _ = &wasm_abi.zpi_alloc;
        _ = &wasm_abi.zpi_free;
        _ = &wasm_abi.zpi_result_ptr;
        _ = &wasm_abi.zpi_result_len;
        _ = &wasm_abi.zpi_version;
        _ = &wasm_abi.zpi_session_create;
        _ = &wasm_abi.zpi_session_destroy;
        _ = &wasm_abi.zpi_session_push_user;
        _ = &wasm_abi.zpi_session_step;
        _ = &wasm_abi.zpi_session_feed_sse;
        _ = &wasm_abi.zpi_session_finish_stream;
        _ = &wasm_abi.zpi_session_submit_tool_result;
        _ = &wasm_abi.zpi_session_stats;
        _ = &wasm_abi.zpi_session_search_context;
        _ = &wasm_abi.zpi_session_compact;
        _ = &wasm_abi.zpi_session_export_state;
        _ = &wasm_abi.zpi_session_import_state;
        _ = &wasm_abi.zpi_session_register_tools;
        _ = &wasm_abi.zpi_session_abort;
        _ = &wasm_abi.zpi_session_update_config;
        _ = &wasm_abi.zpi_session_get_messages;
        _ = &wasm_abi.zpi_session_rewind;
        _ = &wasm_abi.zpi_mcp_encode_request;
        _ = &wasm_abi.zpi_mcp_decode_response;
        _ = &wasm_abi.zpi_mcp_handle_request;
        _ = &wasm_abi.zpi_mcp_encode_tool_result;
    }
}

// ---------------------------------------------------------------------------
// Native Unit Tests (run under SafeAllocator in `zig build test`)
// ---------------------------------------------------------------------------

test "wasm_core sans-IO loop with OpenAI SSE, bulky BM25 Context Mode, and built-in context_search" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "endpoint": "https://api.example.test/v1/chat/completions",
        \\  "model": "gpt-4.1-mini",
        \\  "api_key": "sk-test",
        \\  "system_prompt": "You are a browser security auditor.",
        \\  "context_mode": { "mode": "on", "threshold_bytes": 1024, "on_threshold_bytes": 1024 },
        \\  "tools": [
        \\    {
        \\      "name": "dom_inspect",
        \\      "description": "Inspect DOM & scripts on current page",
        \\      "parameters": { "type": "object", "properties": { "selector": { "type": "string" } }, "required": ["selector"] }
        \\    }
        \\  ]
        \\}
    ;
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    try sess.pushUser("Inspect scripts on this page");

    // Step 1: should emit http_request with encoded OpenAI body including context_search, context_read, dom_inspect.
    const req1 = try sess.stepAlloc();
    defer a.free(req1);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"action\":\"http_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "dom_inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "context_search") != null);

    // Feed SSE response emitting a tool call to `dom_inspect`.
    const sse1 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"dom_inspect\",\"arguments\":\"{\\\"selector\\\":\\\"script\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":25,\"total_tokens\":145,\"prompt_tokens_details\":{\"cached_tokens\":60}}}\n\n" ++
        "data: [DONE]\n\n";
    const ev1 = try sess.feedSseAlloc(sse1);
    defer a.free(ev1);
    try std.testing.expect(std.mem.indexOf(u8, ev1, "\"type\":\"tool_call_end\"") != null);

    const fin1 = try sess.finishStreamAlloc();
    defer a.free(fin1);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"phase\":\"needs_tool_results\"") != null);

    const action_tc = try sess.stepAlloc();
    defer a.free(action_tc);
    try std.testing.expect(std.mem.indexOf(u8, action_tc, "\"action\":\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, action_tc, "\"id\":\"call_1\"") != null);

    // Submit a bulky (>2 KB) tool output with a hidden token in the middle so BM25 Context Mode indexes it!
    var big_out: std.ArrayList(u8) = .empty;
    defer big_out.deinit(a);
    for (0..45) |i| {
        if (i == 22) {
            try big_out.appendSlice(a, "line 22: window.__CYBER_ENDPOINT = '/api/v2/internal/debug_flags';\n");
        } else {
            const line = try a.print("line {d}: normal bundled javascript vendor chunk padding alpha beta gamma\n", .{i});
            defer a.free(line);
            try big_out.appendSlice(a, line);
        }
    }
    var tr_buf = std.Io.Writer.Allocating.init(a);
    defer tr_buf.deinit();
    var tr_json: std.json.Stringify = .{ .writer = &tr_buf.writer };
    try tr_json.beginObject();
    try tr_json.objectField("tool_call_id");
    try tr_json.write("call_1");
    try tr_json.objectField("tool_name");
    try tr_json.write("dom_inspect");
    try tr_json.objectField("output");
    try tr_json.write(big_out.items);
    try tr_json.endObject();

    const tr_res = try sess.submitToolResultAlloc(tr_buf.written());
    defer a.free(tr_res);
    try std.testing.expect(std.mem.indexOf(u8, tr_res, "\"indexed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, tr_res, "\"phase\":\"needs_request\"") != null);

    // Step 2: request 2 sends compact ctx_1 digest instead of raw 3+ KB dump.
    const req2 = try sess.stepAlloc();
    defer a.free(req2);
    try std.testing.expect(std.mem.indexOf(u8, req2, "ctx_1") != null);

    // Model calls built-in `context_search` -> WASM executes it internally without needing host!
    const sse2 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_ctx\",\"type\":\"function\",\"function\":{\"name\":\"context_search\",\"arguments\":\"{\\\"query\\\":\\\"debug_flags\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev2 = try sess.feedSseAlloc(sse2);
    defer a.free(ev2);
    const fin2 = try sess.finishStreamAlloc();
    defer a.free(fin2);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"auto_executed_context_calls\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"phase\":\"needs_request\"") != null);

    // Step 3: request 3 carries the BM25 search hit (`debug_flags`)!
    const req3 = try sess.stepAlloc();
    defer a.free(req3);
    try std.testing.expect(std.mem.indexOf(u8, req3, "debug_flags") != null);

    // Final assistant text response.
    const sse3 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Found /api/v2/internal/debug_flags via BM25.\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev3 = try sess.feedSseAlloc(sse3);
    defer a.free(ev3);
    const fin3 = try sess.finishStreamAlloc();
    defer a.free(fin3);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"phase\":\"done\"") != null);

    const done_act = try sess.stepAlloc();
    defer a.free(done_act);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "\"action\":\"done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "debug_flags") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "\"search_calls\":1") != null);

    // Export full session state (messages + BM25 ctx_1 entry), restore into a brand new session,
    // verify BM25 search still works, then run manual compaction cleanly.
    const exported = try sess.exportStateAlloc();
    defer a.free(exported);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"schema_version\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"context_entries\":[") != null);

    var restored = try CoreSession.createFromJson(a, cfg);
    defer restored.deinit();
    const imp = try restored.importStateAlloc(exported);
    defer a.free(imp);
    try std.testing.expect(std.mem.indexOf(u8, imp, "\"context_entries\":1") != null);

    const bm25_after = try restored.searchContextAlloc("{\"query\":\"debug_flags\"}");
    defer a.free(bm25_after);
    try std.testing.expect(std.mem.indexOf(u8, bm25_after, "debug_flags") != null);

    // Manual compaction on restored session.
    const plan_json = try restored.requestCompactionAlloc("{\"force\":true,\"instructions\":\"Keep endpoint paths\"}");
    defer a.free(plan_json);
    try std.testing.expect(std.mem.indexOf(u8, plan_json, "\"needed\":true") != null);

    const comp_req = try restored.stepAlloc();
    defer a.free(comp_req);
    try std.testing.expect(std.mem.indexOf(u8, comp_req, "\"purpose\":\"compaction\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp_req, "Keep endpoint paths") != null);

    const comp_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"## Goal\\nAudit scripts.\\n## Critical Context\\n- /api/v2/internal/debug_flags\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const cev = try restored.feedSseAlloc(comp_sse);
    defer a.free(cev);
    const cfin = try restored.finishStreamAlloc();
    defer a.free(cfin);
    try std.testing.expect(std.mem.indexOf(u8, cfin, "\"compacted\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfin, "\"compactions\":1") != null);
}

test "wasm_core sans-IO MCP client codec and dynamic tool registration" {
    const a = std.testing.allocator;

    // 1. Encode initialize request
    const init_env = try mcpEncodeRequestAlloc(a, "{\"method\":\"initialize\",\"id\":1,\"client_name\":\"zpi-playground\"}");
    defer a.free(init_env);
    try std.testing.expect(std.mem.indexOf(u8, init_env, "\"MCP-Protocol-Version\":\"2025-11-25\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_env, "zpi-playground") != null);

    // 2. Encode notification (no id)
    const notif_env = try mcpEncodeRequestAlloc(a, "{\"method\":\"notifications/initialized\",\"session_id\":\"sid_42\"}");
    defer a.free(notif_env);
    try std.testing.expect(std.mem.indexOf(u8, notif_env, "\"is_notification\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, notif_env, "\"Mcp-Session-Id\":\"sid_42\"") != null);

    // 3. Decode Streamable HTTP SSE tools/call response with text + image content
    const sse_resp_in =
        \\{"content_type":"text/event-stream","expected_id":9,"kind":"tools_call","body":"event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":50}}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"read ok\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBORw0=\"}],\"isError\":false}}\n\n"}
    ;
    const dec_call = try mcpDecodeResponseAlloc(a, sse_resp_in);
    defer a.free(dec_call);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"output\":\"read ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"mime_type\":\"image/png\"") != null);

    // 4. Dynamic registerTools on a live CoreSession (namespaced + replaceable)
    const cfg = "{\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"context_mode\":\"auto\"}";
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    const reg1 = try sess.registerToolsAlloc(
        \\{"namespace":"local","tools":[{"name":"read","description":"Read file","inputSchema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}]}
    );
    defer a.free(reg1);
    try std.testing.expect(std.mem.indexOf(u8, reg1, "\"exposed_name\":\"mcp__local__read\"") != null);

    // Replace namespace with empty list removes previously registered MCP tools
    const reg2 = try sess.registerToolsAlloc("{\"namespace\":\"local\",\"replace_namespace\":true,\"tools\":[]}");
    defer a.free(reg2);
    try std.testing.expect(std.mem.indexOf(u8, reg2, "\"total_tools\":2") != null); // only context_search + context_read remain
}

test "wasm_core abort, updateConfig, schema auto-rejection, output_schema retry, rewind, and MCP server codec" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "model": "gpt-4.1-mini",
        \\  "system_prompt": "Initial prompt",
        \\  "context_mode": "off",
        \\  "output_schema": {
        \\    "type": "object",
        \\    "properties": { "ok": { "type": "boolean" }, "score": { "type": "integer" } },
        \\    "required": ["ok", "score"],
        \\    "additionalProperties": false
        \\  },
        \\  "tools": [
        \\    {
        \\      "name": "lookup",
        \\      "description": "Lookup item by numeric id",
        \\      "parameters": {
        \\        "type": "object",
        \\        "properties": { "id": { "type": "integer" } },
        \\        "required": ["id"],
        \\        "additionalProperties": false
        \\      }
        \\    }
        \\  ]
        \\}
    ;
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    // 1. Hot-update config to anthropic and back to openai while preserving system prompt update
    const upd1 = try sess.updateConfigAlloc("{\"provider\":\"anthropic\",\"model\":\"claude-sonnet-4-5\",\"system_prompt\":\"Updated prompt\",\"thinking_level\":\"medium\"}");
    defer a.free(upd1);
    try std.testing.expect(std.mem.indexOf(u8, upd1, "\"provider\":\"anthropic\"") != null);
    const upd2 = try sess.updateConfigAlloc("{\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"thinking_level\":\"off\"}");
    defer a.free(upd2);
    try std.testing.expect(std.mem.indexOf(u8, upd2, "\"provider\":\"openai\"") != null);

    // 2. Abort mid-stream with keep_partial_text=true cleanly resets phase to idle
    try sess.pushUser("Start streaming");
    const r0 = try sess.stepAlloc();
    defer a.free(r0);
    const ev0 = try sess.feedSseAlloc("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Partial answer\"}}]}\n\n");
    defer a.free(ev0);
    const ab0 = try sess.abortAlloc("{\"keep_partial_text\":true}");
    defer a.free(ab0);
    try std.testing.expect(std.mem.indexOf(u8, ab0, "\"kept_text_bytes\":14") != null);
    try std.testing.expect(std.mem.indexOf(u8, ab0, "\"phase\":\"idle\"") != null);

    // Rewind that aborted turn so history is clean again
    const rw = try sess.rewindAlloc("{\"turns\":1}");
    defer a.free(rw);
    try std.testing.expect(std.mem.indexOf(u8, rw, "\"removed_turns\":1") != null);

    // 3. Tool call schema auto-rejection + output_schema retry
    try sess.pushUser("Lookup item and return JSON");
    const r1 = try sess.stepAlloc();
    defer a.free(r1);
    // Model passes wrong type ("abc" instead of integer) -> WASM rejects before host execution!
    const bad_tc_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"c_bad\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"id\\\":\\\"abc\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev1 = try sess.feedSseAlloc(bad_tc_sse);
    defer a.free(ev1);
    const fin1 = try sess.finishStreamAlloc();
    defer a.free(fin1);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"schema_rejected_calls\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"phase\":\"needs_request\"") != null);

    // Next step feeds invalid non-JSON assistant response -> triggers automatic output_schema retry!
    const r2 = try sess.stepAlloc();
    defer a.free(r2);
    const bad_out_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Sorry, not JSON\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev2 = try sess.feedSseAlloc(bad_out_sse);
    defer a.free(ev2);
    const fin2 = try sess.finishStreamAlloc();
    defer a.free(fin2);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"output_schema_valid\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"phase\":\"needs_request\"") != null);

    // Retry succeeds with valid fenced JSON matching output_schema
    const r3 = try sess.stepAlloc();
    defer a.free(r3);
    const good_out_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"```json\\n{\\\"ok\\\":true,\\\"score\\\":99}\\n```\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev3 = try sess.feedSseAlloc(good_out_sse);
    defer a.free(ev3);
    const fin3 = try sess.finishStreamAlloc();
    defer a.free(fin3);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"output_schema_valid\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"phase\":\"done\"") != null);

    const msgs = try sess.getMessagesAlloc("{\"limit\":10}");
    defer a.free(msgs);
    try std.testing.expect(std.mem.indexOf(u8, msgs, "\"total\":") != null);

    // 4. Sans-I/O MCP Server handler: tools/list + schema-validated tools/call + response encoding
    const tools_spec = "[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]";
    const list_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":1,\\\"method\\\":\\\"tools/list\\\"}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(list_in);
    const list_out = try mcpHandleRequestAlloc(a, list_in);
    defer a.free(list_out);
    try std.testing.expect(std.mem.indexOf(u8, list_out, "\"kind\":\"response\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out, "echo") != null);

    const bad_call_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":2,\\\"method\\\":\\\"tools/call\\\",\\\"params\\\":{{\\\"name\\\":\\\"echo\\\",\\\"arguments\\\":{{}}}}}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(bad_call_in);
    const bad_call_out = try mcpHandleRequestAlloc(a, bad_call_in);
    defer a.free(bad_call_out);
    try std.testing.expect(std.mem.indexOf(u8, bad_call_out, "\"kind\":\"response\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_call_out, "Invalid arguments") != null);

    const ok_call_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":3,\\\"method\\\":\\\"tools/call\\\",\\\"params\\\":{{\\\"name\\\":\\\"echo\\\",\\\"arguments\\\":{{\\\"text\\\":\\\"hi edge\\\"}}}}}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(ok_call_in);
    const ok_call_out = try mcpHandleRequestAlloc(a, ok_call_in);
    defer a.free(ok_call_out);
    try std.testing.expect(std.mem.indexOf(u8, ok_call_out, "\"kind\":\"tool_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok_call_out, "\"tool_name\":\"echo\"") != null);

    const enc_tr = try mcpEncodeToolResultAlloc(a, "{\"id\":3,\"output\":\"hi edge\",\"is_error\":false}");
    defer a.free(enc_tr);
    try std.testing.expect(std.mem.indexOf(u8, enc_tr, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, enc_tr, "\"text\":\"hi edge\"") != null);
}
