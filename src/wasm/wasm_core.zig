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

const types = @import("types.zig");
const mcp_codec = @import("mcp_codec.zig");

pub const ProviderKind = types.ProviderKind;
pub const Phase = types.Phase;
const PendingCompaction = types.PendingCompaction;
const OwnedToolDef = types.OwnedToolDef;
const OwnedToolCall = types.OwnedToolCall;
const OwnedThinking = types.OwnedThinking;
const OwnedImage = types.OwnedImage;
const OwnedMessage = types.OwnedMessage;
const PendingHostCall = types.PendingHostCall;
const ProviderDecoder = types.ProviderDecoder;
const StreamState = types.StreamState;
const cloneOwnedMessage = types.cloneOwnedMessage;
const parseRole = types.parseRole;
const getU64 = types.getU64;
const defaultEndpoint = types.defaultEndpoint;
const parseThinkingLevel = types.parseThinkingLevel;
const getString = types.getString;
const getBool = types.getBool;
const getUsize = types.getUsize;
const sanitizeToolIdentAlloc = types.sanitizeToolIdentAlloc;
const buildExposedToolNameAlloc = types.buildExposedToolNameAlloc;

pub const mcpEncodeRequestAlloc = mcp_codec.mcpEncodeRequestAlloc;
pub const mcpDecodeResponseAlloc = mcp_codec.mcpDecodeResponseAlloc;
pub const mcpHandleRequestAlloc = mcp_codec.mcpHandleRequestAlloc;
pub const mcpEncodeToolResultAlloc = mcp_codec.mcpEncodeToolResultAlloc;

pub const CoreSession = struct {
    allocator: std.mem.Allocator,
    provider: ProviderKind,
    endpoint: []u8,
    model_id: []u8,
    api_key: []u8,
    max_tokens: u32 = 16384,
    context_window: u32 = 128_000,
    thinking_level: model.ThinkingLevel = .off,
    browser_direct: bool = true,
    openai_compat: openai.Compat = .{},
    prompt_cache: bool = true,
    prompt_cache_ttl: anthropic.CacheTtl = .@"5m",
    prompt_cache_key: []u8 = &.{},
    prompt_cache_retention: []u8 = &.{},
    static_system_prefix: []u8 = &.{},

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
        if (getUsize(obj, "batch_step")) |v| mask_policy.batch_step = v;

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
            if (getBool(cv.object, "supports_prompt_cache_key")) |b| openai_compat.supports_prompt_cache_key = b;
            if (getBool(cv.object, "supports_prompt_cache_retention")) |b| openai_compat.supports_prompt_cache_retention = b;
        };

        var prompt_cache_enabled = true;
        var prompt_cache_ttl: anthropic.CacheTtl = .@"5m";
        var prompt_cache_key: []u8 = &.{};
        errdefer if (prompt_cache_key.len > 0) allocator.free(prompt_cache_key);
        var prompt_cache_retention: []u8 = &.{};
        errdefer if (prompt_cache_retention.len > 0) allocator.free(prompt_cache_retention);
        var static_system_prefix: []u8 = &.{};
        errdefer if (static_system_prefix.len > 0) allocator.free(static_system_prefix);
        if (obj.get("prompt_cache")) |pv| switch (pv) {
            .bool => |b| prompt_cache_enabled = b,
            .object => |po| {
                if (getBool(po, "enabled")) |b| prompt_cache_enabled = b;
                if (getString(po, "ttl")) |s| if (anthropic.CacheTtl.parse(s)) |t| {
                    prompt_cache_ttl = t;
                };
                if (getString(po, "key")) |s| if (s.len > 0) {
                    prompt_cache_key = try allocator.dupe(u8, s);
                };
                if (getString(po, "retention")) |s| if (s.len > 0) {
                    prompt_cache_retention = try allocator.dupe(u8, s);
                };
                if (getString(po, "static_system_prefix")) |s| if (s.len > 0) {
                    static_system_prefix = try allocator.dupe(u8, s);
                };
            },
            else => {},
        };

        const store_io = if (is_wasm) {} else std.Io.Threaded.global_single_threaded.io();

        self.* = .{
            .allocator = allocator,
            .provider = provider,
            .endpoint = endpoint,
            .model_id = model_id,
            .api_key = api_key,
            .max_tokens = @intCast(getUsize(obj, "max_tokens") orelse 16384),
            .context_window = @intCast(getUsize(obj, "context_window") orelse 128_000),
            .thinking_level = parseThinkingLevel(getString(obj, "thinking_level") orelse "off"),
            .browser_direct = getBool(obj, "browser_direct") orelse true,
            .openai_compat = openai_compat,
            .prompt_cache = prompt_cache_enabled,
            .prompt_cache_ttl = prompt_cache_ttl,
            .prompt_cache_key = prompt_cache_key,
            .prompt_cache_retention = prompt_cache_retention,
            .static_system_prefix = static_system_prefix,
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
        if (self.prompt_cache_key.len > 0) a.free(self.prompt_cache_key);
        if (self.prompt_cache_retention.len > 0) a.free(self.prompt_cache_retention);
        if (self.static_system_prefix.len > 0) a.free(self.static_system_prefix);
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
        if (getUsize(obj, "batch_step")) |v| self.mask_policy.batch_step = v;
        if (getUsize(obj, "output_schema_max_retries")) |v| self.output_schema_max_retries = @intCast(@min(v, 5));
        if (getUsize(obj, "max_tool_output_bytes")) |v| self.max_tool_output_bytes = @max(v, 4096);

        if (obj.get("compat")) |cv| if (cv == .object) {
            if (getBool(cv.object, "supports_usage_in_streaming")) |b| self.openai_compat.supports_usage_in_streaming = b;
            if (getBool(cv.object, "supports_finish_reason")) |b| self.openai_compat.supports_finish_reason = b;
            if (getBool(cv.object, "supports_store")) |b| self.openai_compat.supports_store = b;
            if (getBool(cv.object, "supports_prompt_cache_key")) |b| self.openai_compat.supports_prompt_cache_key = b;
            if (getBool(cv.object, "supports_prompt_cache_retention")) |b| self.openai_compat.supports_prompt_cache_retention = b;
        };

        if (obj.get("prompt_cache")) |pv| switch (pv) {
            .bool => |b| self.prompt_cache = b,
            .object => |po| {
                if (getBool(po, "enabled")) |b| self.prompt_cache = b;
                if (getString(po, "ttl")) |s| if (anthropic.CacheTtl.parse(s)) |t| {
                    self.prompt_cache_ttl = t;
                };
                if (po.get("key")) |kv| {
                    if (kv == .null) {
                        if (self.prompt_cache_key.len > 0) a.free(self.prompt_cache_key);
                        self.prompt_cache_key = &.{};
                    } else if (kv == .string) {
                        const dup = if (kv.string.len > 0) try a.dupe(u8, kv.string) else @as([]u8, &.{});
                        if (self.prompt_cache_key.len > 0) a.free(self.prompt_cache_key);
                        self.prompt_cache_key = dup;
                    }
                }
                if (po.get("retention")) |rv| {
                    if (rv == .null) {
                        if (self.prompt_cache_retention.len > 0) a.free(self.prompt_cache_retention);
                        self.prompt_cache_retention = &.{};
                    } else if (rv == .string) {
                        const dup = if (rv.string.len > 0) try a.dupe(u8, rv.string) else @as([]u8, &.{});
                        if (self.prompt_cache_retention.len > 0) a.free(self.prompt_cache_retention);
                        self.prompt_cache_retention = dup;
                    }
                }
                if (po.get("static_system_prefix")) |sv| {
                    if (sv == .null) {
                        if (self.static_system_prefix.len > 0) a.free(self.static_system_prefix);
                        self.static_system_prefix = &.{};
                    } else if (sv == .string) {
                        const dup = if (sv.string.len > 0) try a.dupe(u8, sv.string) else @as([]u8, &.{});
                        if (self.static_system_prefix.len > 0) a.free(self.static_system_prefix);
                        self.static_system_prefix = dup;
                    }
                }
            },
            else => {},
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
        if (self.pending_compaction) |*pc| {
            pc.deinit(a);
            self.pending_compaction = null;
        }
        self.clearPendingCalls();
        self.output_schema_retries = 0;
        self.last_output_schema_valid = null;
        if (self.last_output_schema_error.len > 0) {
            a.free(self.last_output_schema_error);
            self.last_output_schema_error = &.{};
        }

        try self.messages.ensureUnusedCapacity(a, 1);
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
                        try msg.texts.ensureUnusedCapacity(a, 1);
                        msg.texts.appendAssumeCapacity(try a.dupe(u8, t));
                        parsed_ok = true;
                    }
                    if (parsed.value.object.get("images")) |iv| if (iv == .array) {
                        for (iv.array.items) |img_val| {
                            if (img_val != .object) continue;
                            const mime = getString(img_val.object, "mime_type") orelse continue;
                            const b64 = getString(img_val.object, "data") orelse continue;
                            const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                            try msg.images.ensureUnusedCapacity(a, 1);
                            const bytes = try a.alloc(u8, size);
                            errdefer a.free(bytes);
                            std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                            const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                            try img.validate();
                            const dup_mime = try a.dupe(u8, mime);
                            msg.images.appendAssumeCapacity(.{ .bytes = bytes, .mime_type = dup_mime });
                            parsed_ok = true;
                        }
                    };
                }
            } else |_| {}
        }
        if (!parsed_ok) {
            try msg.texts.ensureUnusedCapacity(a, 1);
            msg.texts.appendAssumeCapacity(try a.dupe(u8, input));
        }

        self.messages.appendAssumeCapacity(msg);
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
        std.mem.sort(model.ToolDefinition, tool_defs, {}, struct {
            fn lessThan(_: void, lhs: model.ToolDefinition, rhs: model.ToolDefinition) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);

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
        std.mem.sort(model.ToolDefinition, tool_defs, {}, struct {
            fn lessThan(_: void, lhs: model.ToolDefinition, rhs: model.ToolDefinition) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);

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
        const cache_key: ?[]const u8 = if (self.prompt_cache and self.prompt_cache_key.len > 0) self.prompt_cache_key else null;
        const cache_retention: ?[]const u8 = if (self.prompt_cache and self.prompt_cache_retention.len > 0) self.prompt_cache_retention else null;
        const static_prefix: ?[]const u8 = if (self.prompt_cache and self.static_system_prefix.len > 0) self.static_system_prefix else null;
        return switch (self.provider) {
            .openai => try openai.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
                .prompt_cache = self.prompt_cache,
                .prompt_cache_key = cache_key,
                .prompt_cache_retention = cache_retention,
                .compat = self.openai_compat,
            }, messages, tool_defs),
            .openai_responses => try openai_responses.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
                .prompt_cache_key = cache_key,
                .prompt_cache_retention = cache_retention,
                .supports_prompt_cache_retention = self.openai_compat.supports_prompt_cache_retention,
            }, messages, tool_defs),
            .anthropic => try anthropic.encodeRequest(tmp, .{
                .endpoint = self.endpoint,
                .model_id = self.model_id,
                .api_key = self.api_key,
                .max_tokens = self.max_tokens,
                .context_window = self.context_window,
                .thinking_level = self.thinking_level,
                .prompt_cache = self.prompt_cache,
                .prompt_cache_ttl = self.prompt_cache_ttl,
                .static_system_prefix = static_prefix,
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
        std.mem.sort(model.ToolDefinition, tool_defs, {}, struct {
            fn lessThan(_: void, lhs: model.ToolDefinition, rhs: model.ToolDefinition) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);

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
        var finished_ok = false;
        defer {
            stream.deinit();
            self.stream = null;
            if (!finished_ok) {
                if (self.pending_compaction) |*pc| {
                    pc.deinit(a);
                    self.pending_compaction = null;
                }
                if (self.phase == .streaming) {
                    self.phase = .idle;
                }
            }
        }

        try stream.sse_decoder.finish();
        if (!stream.provider_decoder.isDone()) return error.IncompleteStream;

        self.total_usage.input_tokens += stream.turn_usage.input_tokens;
        self.total_usage.output_tokens += stream.turn_usage.output_tokens;
        self.total_usage.total_tokens += stream.turn_usage.total_tokens;
        self.total_usage.cache_read_tokens += stream.turn_usage.cache_read_tokens;
        self.total_usage.cache_write_tokens += stream.turn_usage.cache_write_tokens;

        // If this stream was a compaction summarization pass, stage all allocations
        // before committing history and session fields so OOM leaves zero dangling state.
        if (self.pending_compaction) |*pc| {
            const cut_index = pc.cut_index;
            const manual = pc.manual;
            const summary_raw = std.mem.trim(u8, stream.text_buf.items, " \t\r\n");
            const before_msgs = self.messages.items.len;
            const next_phase: Phase = if (manual) .done else .needs_request;

            var new_messages = try self.buildCompactedMessages(cut_index, summary_raw);
            var comp_committed = false;
            defer if (!comp_committed) {
                for (new_messages.items) |*m| m.deinit(a);
                new_messages.deinit(a);
            };
            const next_last_text = try a.dupe(u8, summary_raw);
            defer if (!comp_committed and next_last_text.len > 0) a.free(next_last_text);
            const resp = try a.print(
                "{{\"phase\":\"{s}\",\"compacted\":true,\"before_messages\":{d},\"after_messages\":{d},\"compactions\":{d}}}",
                .{ @tagName(next_phase), before_msgs, new_messages.items.len, self.compactions + 1 },
            );

            // Commit compaction atomically with zero fallible calls remaining.
            pc.deinit(a);
            self.pending_compaction = null;
            for (self.messages.items) |*m| m.deinit(a);
            self.messages.deinit(a);
            self.messages = new_messages;
            self.compactions += 1;
            if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
            self.last_assistant_text = next_last_text;
            if (self.last_assistant_thinking.len > 0) a.free(self.last_assistant_thinking);
            self.last_assistant_thinking = &.{};
            self.last_stop_reason = .stop;
            self.phase = next_phase;
            comp_committed = true;
            finished_ok = true;
            return resp;
        }

        // Stage all turn outputs, tool calls, auto-executed context results,
        // schema checks, and response JSON BEFORE mutating `self` so any OOM
        // rolls back cleanly with zero leaks and zero double-frees.
        var committed = false;
        const next_last_text = try a.dupe(u8, stream.text_buf.items);
        defer if (!committed and next_last_text.len > 0) a.free(next_last_text);
        const next_last_thinking = try a.dupe(u8, stream.thinking_buf.items);
        defer if (!committed and next_last_thinking.len > 0) a.free(next_last_thinking);

        var msg: OwnedMessage = .{ .role = .assistant };
        defer if (!committed) msg.deinit(a);
        if (stream.thinking_blocks.items.len > 0) {
            for (stream.thinking_blocks.items) |th| {
                try types.appendOwnedThinking(a, &msg.thinkings, th.text, th.signature, th.redacted_data, th.item_id, th.encrypted_content);
            }
        } else if (stream.thinking_buf.items.len > 0) {
            try types.appendOwnedThinking(a, &msg.thinkings, stream.thinking_buf.items, null, null, null, null);
        }
        if (stream.text_buf.items.len > 0) {
            try msg.texts.ensureUnusedCapacity(a, 1);
            msg.texts.appendAssumeCapacity(try a.dupe(u8, stream.text_buf.items));
        }

        var auto_executed: usize = 0;
        var schema_rejected: usize = 0;
        var deferred_results: std.ArrayList(OwnedMessage) = .empty;
        defer {
            for (deferred_results.items) |*m| m.deinit(a);
            deferred_results.deinit(a);
        }
        var next_pending: std.ArrayList(PendingHostCall) = .empty;
        defer if (!committed) {
            for (next_pending.items) |*c| c.deinit(a);
            next_pending.deinit(a);
        };

        for (stream.tool_calls.items) |*tc| {
            try types.appendOwnedToolCall(a, &msg.tool_calls, tc.id, tc.name, tc.arguments_json, tc.thought_signature);

            // Built-in pure-Zig BM25 Context Mode tools run directly inside WASM!
            if (std.mem.eql(u8, tc.name, "context_search") or std.mem.eql(u8, tc.name, "context_read")) {
                var is_err = false;
                const result_text = self.executeBuiltinContextTool(tc.name, tc.arguments_parsed.value) catch |err| blk: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    is_err = true;
                    break :blk try a.print("context tool error: {s}", .{@errorName(err)});
                };
                try types.appendToolResultMessage(a, &deferred_results, tc.id, tc.name, result_text, is_err);
                auto_executed += 1;
            } else {
                // Validate model-generated tool arguments against the tool's JSON Schema before dispatching to host.
                var rejected_reason: ?[]u8 = null;
                errdefer if (rejected_reason) |r| a.free(r);
                for (self.tools.items) |*def| {
                    if (std.mem.eql(u8, def.name, tc.name)) {
                        const outcome = schema.validate(a, def.parameters_parsed.value, tc.arguments_parsed.value) catch |err| blk: {
                            if (err == error.OutOfMemory) return error.OutOfMemory;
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
                    rejected_reason = null;
                    try types.appendToolResultMessage(a, &deferred_results, tc.id, tc.name, reason_text, true);
                    schema_rejected += 1;
                } else {
                    try types.appendPendingToolCall(a, &next_pending, tc.id, tc.name, tc.arguments_json);
                }
            }
        }

        const next_stop_reason = stream.stop_reason orelse .stop;
        var next_phase: Phase = .done;
        var next_schema_valid: ?bool = self.last_output_schema_valid;
        var next_schema_err: ?[]u8 = null;
        var replace_schema_err = false;
        defer if (!committed) if (next_schema_err) |e| a.free(e);
        var next_schema_retries: u8 = self.output_schema_retries;
        var fix_msg_opt: ?OwnedMessage = null;
        defer if (!committed) if (fix_msg_opt) |*fm| fm.deinit(a);
        var output_schema_retry_scheduled = false;

        if (next_pending.items.len > 0) {
            next_phase = .needs_tool_results;
        } else if (auto_executed > 0 or schema_rejected > 0) {
            next_phase = .needs_request;
        } else if (self.output_schema) |os| {
            const check = validateAssistantOutputSchemaAlloc(a, os.value, next_last_text);
            if (check.valid) {
                next_schema_valid = true;
                replace_schema_err = true;
                next_schema_err = null;
                next_phase = .done;
            } else {
                const err_reason = check.err_msg orelse try a.dupe(u8, "Output did not match output_schema");
                next_schema_err = err_reason;
                replace_schema_err = true;
                next_schema_valid = false;

                if (next_schema_retries < self.output_schema_max_retries) {
                    next_schema_retries += 1;
                    var fix_msg: OwnedMessage = .{ .role = .user };
                    errdefer fix_msg.deinit(a);
                    try fix_msg.texts.ensureUnusedCapacity(a, 1);
                    const prompt = try a.print(
                        "Your previous response did not conform to the required JSON output_schema ({s}). Return ONLY a valid JSON value matching the schema with no surrounding prose.",
                        .{err_reason},
                    );
                    fix_msg.texts.appendAssumeCapacity(prompt);
                    fix_msg_opt = fix_msg;
                    next_phase = .needs_request;
                    output_schema_retry_scheduled = true;
                } else {
                    next_phase = .done;
                }
            }
        } else {
            next_phase = .done;
        }

        // Reserve capacity in `self.messages` and pre-format JSON response BEFORE committing.
        try self.messages.ensureUnusedCapacity(a, 1 + deferred_results.items.len + @intFromBool(fix_msg_opt != null));

        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("phase");
        try json.write(@tagName(next_phase));
        try json.objectField("stop_reason");
        try json.write(@tagName(next_stop_reason));
        try json.objectField("pending_host_calls");
        try json.write(next_pending.items.len);
        try json.objectField("auto_executed_context_calls");
        try json.write(auto_executed);
        try json.objectField("schema_rejected_calls");
        try json.write(schema_rejected);
        if (next_schema_valid) |v| {
            try json.objectField("output_schema_valid");
            try json.write(v);
            const eff_err: []const u8 = if (replace_schema_err) (next_schema_err orelse "") else self.last_output_schema_error;
            if (!v and eff_err.len > 0) {
                try json.objectField("output_schema_error");
                try json.write(eff_err);
            }
            if (output_schema_retry_scheduled) {
                try json.objectField("output_schema_retry");
                try json.write(next_schema_retries);
            }
        }
        try json.endObject();
        const resp = try a.dupe(u8, out.written());

        // Commit state cleanly with zero fallible operations remaining.
        self.turns += 1;
        self.last_stop_reason = next_stop_reason;
        if (self.last_assistant_text.len > 0) a.free(self.last_assistant_text);
        self.last_assistant_text = next_last_text;
        if (self.last_assistant_thinking.len > 0) a.free(self.last_assistant_thinking);
        self.last_assistant_thinking = next_last_thinking;
        self.clearPendingCalls();
        self.pending_calls.deinit(a);
        self.pending_calls = next_pending;
        self.messages.appendAssumeCapacity(msg);
        for (deferred_results.items) |tr| {
            self.messages.appendAssumeCapacity(tr);
        }
        deferred_results.clearRetainingCapacity();
        if (fix_msg_opt) |fm| self.messages.appendAssumeCapacity(fm);
        self.last_output_schema_valid = next_schema_valid;
        if (replace_schema_err) {
            if (self.last_output_schema_error.len > 0) a.free(self.last_output_schema_error);
            self.last_output_schema_error = next_schema_err orelse &.{};
        }
        self.output_schema_retries = next_schema_retries;
        self.phase = next_phase;
        committed = true;
        finished_ok = true;
        return resp;
    }

    fn executeBuiltinContextTool(self: *CoreSession, name: []const u8, args: std.json.Value) ![]u8 {
        const a = self.allocator;
        if (std.mem.eql(u8, name, "context_search")) {
            const parsed = try context_store.parseSearchArgs(args);
            return self.store.searchWithOptionsAlloc(a, parsed.query, parsed.opts);
        }
        const opts = try context_store.parseReadArgs(args);
        return self.store.readWithOptionsAlloc(a, opts);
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
    /// Validates images and stages message + response allocations BEFORE mutating
    /// session history, pending calls, or phase so OOM / invalid image never leaks
    /// or double-frees.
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

        // Decode & validate optional image attachments BEFORE mutating ContextStore.
        var staged_images: std.ArrayList(OwnedImage) = .empty;
        defer {
            for (staged_images.items) |*img| img.deinit(a);
            staged_images.deinit(a);
        }
        if (obj.get("images")) |iv| if (iv == .array) {
            for (iv.array.items) |img_val| {
                if (img_val != .object) continue;
                const mime = getString(img_val.object, "mime_type") orelse continue;
                const b64 = getString(img_val.object, "data") orelse continue;
                const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                try staged_images.ensureUnusedCapacity(a, 1);
                const bytes = try a.alloc(u8, size);
                errdefer a.free(bytes);
                std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                try img.validate();
                const dup_mime = try a.dupe(u8, mime);
                staged_images.appendAssumeCapacity(.{ .bytes = bytes, .mime_type = dup_mime });
            }
        };

        // Sanitize invalid UTF-8 / NUL bytes and enforce a bounded output cap.
        const output = try sanitizeAndBoundToolOutputAlloc(a, raw_output, self.max_tool_output_bytes);
        defer a.free(output);

        // Run real pure-Zig BM25 Context Mode indexing.
        const maybe_digest = try self.store.maybeIndexAlloc(a, tool_name, hint, output, is_error);
        const indexed = maybe_digest != null;
        const stored_text = maybe_digest orelse try a.dupe(u8, output);
        var stored_moved = false;
        defer if (!stored_moved) a.free(stored_text);
        const stored_len = stored_text.len;

        var msg: OwnedMessage = .{
            .role = .tool_result,
            .is_error = is_error,
        };
        var committed = false;
        defer if (!committed) msg.deinit(a);
        msg.tool_call_id = try a.dupe(u8, call_id);
        msg.tool_name = try a.dupe(u8, tool_name);
        try msg.texts.ensureUnusedCapacity(a, 1);
        msg.texts.appendAssumeCapacity(stored_text);
        stored_moved = true;
        msg.images = staged_images;
        staged_images = .empty;

        // Compute post-commit remaining calls and phase read-only before mutating `self`.
        var remaining: usize = 0;
        for (self.pending_calls.items) |c| {
            const fulfilled = c.fulfilled or std.mem.eql(u8, c.id, call_id);
            if (!fulfilled) remaining += 1;
        }
        const next_phase: Phase = if (remaining == 0 and self.phase == .needs_tool_results) .needs_request else self.phase;

        // Reserve history slot and pre-format JSON response BEFORE committing state.
        try self.messages.ensureUnusedCapacity(a, 1);
        const bytes_saved = output.len -| stored_len;
        var out = std.Io.Writer.Allocating.init(a);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("indexed");
        try json.write(indexed);
        try json.objectField("raw_bytes");
        try json.write(output.len);
        try json.objectField("stored_bytes");
        try json.write(stored_len);
        try json.objectField("bytes_saved");
        try json.write(bytes_saved);
        try json.objectField("remaining_calls");
        try json.write(remaining);
        try json.objectField("phase");
        try json.write(@tagName(next_phase));
        try json.endObject();
        const resp = try a.dupe(u8, out.written());

        // Commit cleanly with zero remaining fallible operations.
        self.messages.appendAssumeCapacity(msg);
        for (self.pending_calls.items) |*c| {
            if (std.mem.eql(u8, c.id, call_id)) c.fulfilled = true;
        }
        if (remaining == 0 and self.phase == .needs_tool_results) {
            self.clearPendingCalls();
        }
        self.phase = next_phase;
        committed = true;
        return resp;
    }

    pub fn searchContextAlloc(self: *CoreSession, query_json: []const u8) ![]u8 {
        const a = self.allocator;
        const parsed_json = try std.json.parseFromSlice(std.json.Value, a, query_json, .{ .parse_numbers = false });
        defer parsed_json.deinit();
        const parsed = try context_store.parseSearchArgs(parsed_json.value);
        return self.store.searchWithOptionsAlloc(a, parsed.query, parsed.opts);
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
        std.mem.sort(model.ToolDefinition, tool_defs, {}, struct {
            fn lessThan(_: void, lhs: model.ToolDefinition, rhs: model.ToolDefinition) bool {
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.lessThan);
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

    fn buildCompactedMessages(self: *CoreSession, cut_index: usize, summary_text: []const u8) !std.ArrayList(OwnedMessage) {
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
            try new_messages.ensureUnusedCapacity(a, 1);
            new_messages.appendAssumeCapacity(try cloneOwnedMessage(a, &self.messages.items[sys_end]));
        }

        // Insert formatted compaction summary user message cleanly without overlapping errdefers.
        {
            try new_messages.ensureUnusedCapacity(a, 1);
            const formatted = try compaction.formatSummaryUserText(a, summary_text);
            var formatted_moved = false;
            defer if (!formatted_moved) a.free(formatted);
            var sum_msg: OwnedMessage = .{ .role = .user };
            errdefer sum_msg.deinit(a);
            try sum_msg.texts.ensureUnusedCapacity(a, 1);
            sum_msg.texts.appendAssumeCapacity(formatted);
            formatted_moved = true;
            new_messages.appendAssumeCapacity(sum_msg);
        }

        // Preserve trailing messages from cut_index onwards.
        const keep_start = @max(sys_end, clamped_cut);
        for (self.messages.items[keep_start..]) |*m| {
            try new_messages.ensureUnusedCapacity(a, 1);
            new_messages.appendAssumeCapacity(try cloneOwnedMessage(a, m));
        }

        return new_messages;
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
            try json.objectField("content_kind");
            try json.write(entry.content_kind.label());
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
        var restored_store = context_store.ContextStore.init(a, self.store.io, self.store.policy);
        var committed = false;
        defer if (!committed) {
            restored_store.deinit();
            for (restored_msgs.items) |*m| m.deinit(a);
            restored_msgs.deinit(a);
        };

        if (obj.get("messages")) |mv| if (mv == .array) {
            for (mv.array.items) |item| {
                if (item != .object) return error.InvalidState;
                const mobj = item.object;
                const role_str = getString(mobj, "role") orelse return error.InvalidState;
                const role = parseRole(role_str) orelse return error.InvalidState;

                try restored_msgs.ensureUnusedCapacity(a, 1);
                var msg: OwnedMessage = .{
                    .role = role,
                    .is_error = getBool(mobj, "is_error") orelse false,
                };
                errdefer msg.deinit(a);
                if (getString(mobj, "tool_call_id")) |s| msg.tool_call_id = try a.dupe(u8, s);
                if (getString(mobj, "tool_name")) |s| msg.tool_name = try a.dupe(u8, s);

                if (mobj.get("texts")) |tv| if (tv == .array) {
                    for (tv.array.items) |t| if (t == .string) {
                        try msg.texts.ensureUnusedCapacity(a, 1);
                        msg.texts.appendAssumeCapacity(try a.dupe(u8, t.string));
                    };
                };
                if (mobj.get("thinkings")) |thv| if (thv == .array) {
                    for (thv.array.items) |th_item| if (th_item == .object) {
                        const to = th_item.object;
                        const text = getString(to, "text") orelse "";
                        try types.appendOwnedThinking(
                            a,
                            &msg.thinkings,
                            text,
                            getString(to, "signature"),
                            getString(to, "redacted_data"),
                            getString(to, "item_id"),
                            getString(to, "encrypted_content"),
                        );
                    };
                };
                if (mobj.get("images")) |iv| if (iv == .array) {
                    for (iv.array.items) |img_val| if (img_val == .object) {
                        const mime = getString(img_val.object, "mime_type") orelse continue;
                        const b64 = getString(img_val.object, "data") orelse continue;
                        const size = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidImageBase64;
                        try msg.images.ensureUnusedCapacity(a, 1);
                        const bytes = try a.alloc(u8, size);
                        errdefer a.free(bytes);
                        std.base64.standard.Decoder.decode(bytes, b64) catch return error.InvalidImageBase64;
                        const img: model.Image = .{ .bytes = bytes, .mime_type = mime };
                        try img.validate();
                        const dup_mime = try a.dupe(u8, mime);
                        msg.images.appendAssumeCapacity(.{ .bytes = bytes, .mime_type = dup_mime });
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
                        try types.appendOwnedToolCall(
                            a,
                            &msg.tool_calls,
                            id,
                            name,
                            args_out.written(),
                            getString(tco, "thought_signature"),
                        );
                    };
                };
                restored_msgs.appendAssumeCapacity(msg);
            }
        };

        const next_turns = getU64(obj, "turns") orelse 0;
        const next_compactions = getU64(obj, "compactions") orelse 0;
        var next_usage: model.Usage = .{};
        if (obj.get("usage")) |uv| if (uv == .object) {
            next_usage.input_tokens = getU64(uv.object, "input_tokens") orelse 0;
            next_usage.output_tokens = getU64(uv.object, "output_tokens") orelse 0;
            next_usage.total_tokens = getU64(uv.object, "total_tokens") orelse 0;
            next_usage.cache_read_tokens = getU64(uv.object, "cache_read_tokens") orelse 0;
            next_usage.cache_write_tokens = getU64(uv.object, "cache_write_tokens") orelse 0;
        };

        var restored_entries: usize = 0;
        if (obj.get("context_entries")) |cev| if (cev == .array) {
            // Validate aggregate store budgets BEFORE staging any entries.
            var planned_count: usize = 0;
            var planned_bytes: usize = 0;
            for (cev.array.items) |ce| if (ce == .object) {
                const eo = ce.object;
                if (getString(eo, "id") == null) continue;
                const content = getString(eo, "content") orelse "";
                planned_count += 1;
                planned_bytes +|= content.len;
                if (planned_count > restored_store.policy.max_entries or planned_bytes > restored_store.policy.max_total_bytes) {
                    return error.ContextBudgetExceeded;
                }
            };
            for (cev.array.items) |ce| if (ce == .object) {
                const eo = ce.object;
                const id = getString(eo, "id") orelse continue;
                const tn = getString(eo, "tool_name") orelse "tool";
                const hint = getString(eo, "hint") orelse "";
                const content = getString(eo, "content") orelse "";
                const digest_bytes = getUsize(eo, "digest_bytes") orelse @min(content.len, 1024);
                const is_err = getBool(eo, "is_error") orelse false;
                const content_kind = if (getString(eo, "content_kind")) |ck|
                    context_store.structure_index.ContentKind.parse(ck)
                else
                    null;
                try restored_store.restoreEntryWithKind(id, tn, hint, content, digest_bytes, is_err, content_kind);
                restored_entries += 1;
            };
        };

        // Pre-format response BEFORE committing state so no fallible call can run post-commit.
        const resp = try a.print(
            "{{\"ok\":true,\"messages\":{d},\"context_entries\":{d},\"turns\":{d},\"compactions\":{d}}}",
            .{ restored_msgs.items.len, restored_entries, next_turns, next_compactions },
        );

        // Commit state cleanly with zero remaining fallible operations.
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
        self.store.deinit();
        self.store = restored_store;
        self.turns = next_turns;
        self.compactions = next_compactions;
        self.total_usage = next_usage;
        self.phase = .idle;
        committed = true;
        return resp;
    }

    fn clearPendingCalls(self: *CoreSession) void {
        for (self.pending_calls.items) |*c| c.deinit(self.allocator);
        self.pending_calls.clearRetainingCapacity();
    }
};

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

test {
    _ = @import("wasm_core_tests.zig");
}
