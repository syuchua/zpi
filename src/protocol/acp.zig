//! ACP v1 JSON-RPC stdio frontend. Zpi owns filesystem and tool execution.
//! Client-side filesystem, terminal, images and MCP overrides are not advertised.
const std = @import("std");
const harness = @import("harness");
const zpi = @import("zpi");

const max_frame_bytes = 1024 * 1024;
const max_json_tokens = 8192;
const max_pending_permissions = 32;
const default_permission_timeout_ms: i64 = 5 * 60 * 1000;
const unsandboxed_command_preview_max: usize = 4096;
const empty_object: std.json.Value = .{ .object = .empty };

/// Return the longest valid UTF-8 prefix of `bytes` whose byte length is <= `max_bytes`.
fn utf8Prefix(bytes: []const u8, max_bytes: usize) []const u8 {
    if (bytes.len <= max_bytes) return bytes;
    var end = max_bytes;
    while (end > 0 and (bytes[end] & 0xc0) == 0x80) : (end -= 1) {}
    return bytes[0..end];
}

const PermissionToolCall = struct {
    title: []const u8,
    kind: ?[]const u8 = null,
    status: []const u8 = "in_progress",
    raw_input_command: ?[]const u8 = null,
    raw_input_truncated: bool = false,
};

const PermissionOption = enum {
    pending,
    allow_once,
    allow_always,
    reject_once,
    reject_always,
    cancelled,
};

const AllowedOptions = packed struct {
    allow_once: bool = true,
    allow_always: bool = false,
    reject_once: bool = true,
    reject_always: bool = false,

    fn permits(self: AllowedOptions, opt: PermissionOption) bool {
        return switch (opt) {
            .allow_once => self.allow_once,
            .allow_always => self.allow_always,
            .reject_once => self.reject_once,
            .reject_always => self.reject_always,
            .cancelled => true,
            .pending => false,
        };
    }
};

const Permission = struct {
    expected_id: []const u8 = "",
    session_seq: u64 = 0,
    allowed: AllowedOptions = .{},
    option: PermissionOption = .pending,
};

/// Bounded registry of in-flight ACP `session/request_permission` requests.
/// Callers must hold the owning mutex for all methods.
const PermissionRegistry = struct {
    slots: [max_pending_permissions]?*Permission = @splat(null),

    fn registerLocked(self: *PermissionRegistry, entry: *Permission) !void {
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                slot.* = entry;
                return;
            }
        }
        return error.TooManyPendingPermissions;
    }

    fn unregisterLocked(self: *PermissionRegistry, entry: *Permission) void {
        for (&self.slots) |*slot| {
            if (slot.* == entry) {
                slot.* = null;
                return;
            }
        }
    }

    /// Resolve a matching pending entry at most once.
    /// Options not permitted by `entry.allowed` fail closed to `.reject_once`.
    fn resolveLocked(self: *PermissionRegistry, request_id: []const u8, candidate: PermissionOption) bool {
        if (request_id.len == 0) return false;
        for (self.slots) |maybe_entry| {
            const entry = maybe_entry orelse continue;
            if (!std.mem.eql(u8, entry.expected_id, request_id)) continue;
            if (entry.option != .pending) return false;
            entry.option = if (entry.allowed.permits(candidate)) candidate else .reject_once;
            return true;
        }
        return false;
    }

    fn cancelAllLocked(self: *PermissionRegistry, session_seq_filter: ?u64) void {
        for (self.slots) |maybe_entry| {
            const entry = maybe_entry orelse continue;
            if (session_seq_filter) |seq| {
                if (entry.session_seq != seq) continue;
            }
            if (entry.option == .pending) entry.option = .cancelled;
        }
    }
};

const JobId = union(enum) { text: []u8, number: []u8 };

const PromptJob = struct {
    id: JobId,
    session_id: []u8,
    text: []u8,
    fn idValue(self: *const PromptJob) std.json.Value {
        return switch (self.id) {
            .text => |v| .{ .string = v },
            .number => |v| .{ .number_string = v },
        };
    }
    fn deinit(self: *PromptJob, a: std.mem.Allocator) void {
        switch (self.id) {
            .text => |v| a.free(v),
            .number => |v| a.free(v),
        }
        a.free(self.session_id);
        a.free(self.text);
        a.destroy(self);
    }
};

const Server = struct {
    h: *harness.Harness,
    interrupt: *zpi.model.Interrupt,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    worker: ?std.Thread = null,
    permissions: PermissionRegistry = .{},
    permission_timeout_ms: i64 = default_permission_timeout_ms,
    busy: bool = false,
    initialized: bool = false,
    eof: bool = false,
    session_id: ?[]u8 = null,
    // Serialized non-empty `mcpServers` JSON array from session/new or session/load
    // waiting to attach in secure mode until the first non-local prompt installs the
    // approval callback. Non-null iff deferred attachment is pending; null otherwise.
    pending_mcp_servers: ?[]u8 = null,
    session_seq: u64 = 0,
    request_seq: u64 = 0,
    stop_reason: ?zpi.model.StopReason = null,
    turn_usage: zpi.model.Usage = .{},

    fn writeLocked(self: *Server, value: anytype) !void {
        const encoded = try std.json.Stringify.valueAlloc(self.h.gpa, value, .{ .emit_null_optional_fields = false });
        defer self.h.gpa.free(encoded);
        try std.Io.File.stdout().writeStreamingAll(self.h.io, encoded);
        try std.Io.File.stdout().writeStreamingAll(self.h.io, "\n");
    }
    fn write(self: *Server, value: anytype) !void {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        try self.writeLocked(value);
    }
    fn response(self: *Server, id: std.json.Value, result: anytype) !void {
        try self.write(.{ .jsonrpc = "2.0", .id = id, .result = result });
    }
    fn rpcError(self: *Server, id: std.json.Value, code: i32, message: []const u8) !void {
        try self.write(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
    }
    fn notify(self: *Server, method: []const u8, params: anytype) !void {
        try self.write(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }
    fn update(self: *Server, session_id: []const u8, value: anytype) !void {
        try self.notify("session/update", .{ .sessionId = session_id, .update = value });
    }

    fn dispatch(self: *Server, frame: []const u8) !void {
        const parsed = parseFrame(self.h.gpa, frame) catch |err| return self.rpcError(.null, -32700, @errorName(err));
        defer parsed.deinit();
        if (parsed.value != .object) return self.rpcError(.null, -32600, "Expected request object");
        const obj = parsed.value.object;
        const method_value = obj.get("method") orelse {
            if (obj.get("id")) |resp_id| {
                if (obj.get("result") != null or obj.get("error") != null) {
                    return self.handleClientResponse(resp_id, obj.get("result"), obj.get("error"));
                }
            }
            return self.rpcError(.null, -32600, "Missing method");
        };
        if (method_value != .string) return self.rpcError(.null, -32600, "Method must be a string");
        const id = obj.get("id") orelse .null;
        const params = obj.get("params") orelse empty_object;
        if (params != .object) return if (id == .null) {} else self.rpcError(id, -32602, "params must be an object");
        const method = method_value.string;
        if (std.mem.eql(u8, method, "initialize")) return self.initialize(id, params.object);
        if (!self.initialized) return if (id == .null) {} else self.rpcError(id, -32002, "Initialize must be called first");
        if (std.mem.eql(u8, method, "session/new")) return self.newSession(id, params.object);
        if (std.mem.eql(u8, method, "session/load")) return self.loadSession(id, params.object);
        if (std.mem.eql(u8, method, "session/set_config_option")) return self.setConfigOption(id, params.object);
        if (std.mem.eql(u8, method, "session/set_mode")) return self.setMode(id, params.object);
        if (std.mem.eql(u8, method, "session/prompt")) return self.prompt(id, params.object);
        if (std.mem.eql(u8, method, "session/cancel")) return self.cancel(params.object);
        if (std.mem.eql(u8, method, "session/request_permission")) return self.permissionResponse(id, params.object);
        if (id == .null) return;
        return self.rpcError(id, -32601, "Method not found");
    }

    fn initialize(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const requested = params.get("protocolVersion") orelse return self.rpcError(id, -32602, "Missing protocolVersion");
        const version = switch (requested) {
            .integer => |n| n,
            .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return self.rpcError(id, -32602, "Only ACP protocol version 1 is supported"),
            else => return self.rpcError(id, -32602, "Only ACP protocol version 1 is supported"),
        };
        if (version != 1) return self.rpcError(id, -32602, "Only ACP protocol version 1 is supported");
        if (self.initialized) return self.rpcError(id, -32600, "Already initialized");
        self.initialized = true;
        return self.response(id, .{
            .protocolVersion = @as(u32, 1),
            .agentInfo = .{
                .name = "zpi",
                .version = zpi.VERSION,
            },
            .agentCapabilities = .{
                .loadSession = self.h.session_enabled,
                .promptCapabilities = .{ .audio = false, .embeddedContext = false, .image = false },
                .mcpCapabilities = .{ .http = true, .sse = true },
            },
            .authMethods = [_][]const u8{},
        });
    }

    fn isBusy(self: *Server) bool {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return self.busy;
    }

    const ConfigSelectOption = struct {
        value: []const u8,
        name: []const u8,
    };

    const ConfigOption = struct {
        id: []const u8,
        name: []const u8,
        category: []const u8,
        type: []const u8,
        currentValue: []const u8,
        options: []const ConfigSelectOption,
    };

    const SessionMode = struct {
        id: []const u8,
        name: []const u8,
        description: []const u8,
    };

    const SessionModeState = struct {
        currentModeId: []const u8,
        availableModes: []const SessionMode,
    };

    const available_modes = [_]SessionMode{
        .{ .id = "default", .name = "Default", .description = "Full workspace tool set (subject to active security policy)" },
        .{ .id = "plan", .name = "Plan", .description = "Read-only planning mode (file inspection, search, todo, and questions only)" },
    };

    fn modeState(self: *const Server) SessionModeState {
        return .{
            .currentModeId = if (self.h.plan_mode) "plan" else "default",
            .availableModes = &available_modes,
        };
    }

    const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    const mode_options = [_]ConfigSelectOption{
        .{ .value = "default", .name = "Default" },
        .{ .value = "plan", .name = "Plan (read-only)" },
    };

    fn configOptions(self: *Server, allocator: std.mem.Allocator) ![]ConfigOption {
        const result = try self.h.switchModel("");
        var model_list = switch (result) {
            .listed => |list| list,
            .switched => unreachable,
        };
        defer model_list.deinit();

        const options = try allocator.alloc(ConfigSelectOption, model_list.choices.len);
        var current_value: []const u8 = "";
        for (model_list.choices, options) |choice, *option| {
            const value = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ choice.provider, choice.id });
            const name = try std.fmt.allocPrint(allocator, "{s} / {s}", .{ choice.provider, choice.id });
            option.* = .{ .value = value, .name = name };
            if (std.mem.eql(u8, choice.provider, model_list.active_provider) and
                std.mem.eql(u8, choice.id, model_list.active_model))
            {
                current_value = value;
            }
        }
        if (current_value.len == 0) {
            current_value = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ model_list.active_provider, model_list.active_model });
        }
        const thought_options = try allocator.alloc(ConfigSelectOption, thinking_levels.len);
        for (thinking_levels, thought_options) |level, *option| option.* = .{ .value = level, .name = level };
        const config_options = try allocator.alloc(ConfigOption, 3);
        config_options[0] = .{
            .id = "model",
            .name = "Model",
            .category = "model",
            .type = "select",
            .currentValue = current_value,
            .options = options,
        };
        config_options[1] = .{
            .id = "thought_level",
            .name = "Reasoning effort",
            .category = "thought_level",
            .type = "select",
            .currentValue = @tagName(self.h.statusSummary().thinking_level),
            .options = thought_options,
        };
        config_options[2] = .{
            .id = "mode",
            .name = "Mode",
            .category = "mode",
            .type = "select",
            .currentValue = if (self.h.plan_mode) "plan" else "default",
            .options = &mode_options,
        };
        return config_options;
    }

    fn setConfigOption(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?))
            return self.rpcError(id, -32602, "Unknown sessionId");
        if (self.isBusy()) return self.rpcError(id, -32603, "Cannot change settings while a prompt is in progress");
        const config_id = params.get("configId") orelse return self.rpcError(id, -32602, "Missing configId");
        if (config_id != .string) return self.rpcError(id, -32602, "configId must be a string");
        const is_model = std.mem.eql(u8, config_id.string, "model");
        const is_thought = std.mem.eql(u8, config_id.string, "thought_level");
        const is_mode = std.mem.eql(u8, config_id.string, "mode");
        if (!is_model and !is_thought and !is_mode) return self.rpcError(id, -32602, "Unknown config option");
        const value = params.get("value") orelse return self.rpcError(id, -32602, "Missing value");
        if (value != .string or value.string.len == 0) return self.rpcError(id, -32602, "Config value must be a nonempty string");
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const before = self.configOptions(allocator) catch |err| return self.rpcError(id, -32603, @errorName(err));
        const index: usize = if (is_model) 0 else if (is_thought) 1 else 2;
        var valid = false;
        for (before[index].options) |option| {
            if (std.mem.eql(u8, option.value, value.string)) {
                valid = true;
                break;
            }
        }
        if (!valid) return self.rpcError(id, -32602, "Value is not an available option");
        if (is_model) {
            _ = self.h.switchModel(value.string) catch |err| return self.rpcError(id, -32602, @errorName(err));
        } else if (is_thought) {
            _ = self.h.setThinking(value.string) catch |err| return self.rpcError(id, -32602, @errorName(err));
        } else {
            self.h.setPlanMode(std.mem.eql(u8, value.string, "plan"));
            try self.update(self.session_id.?, .{
                .sessionUpdate = "current_mode_update",
                .currentModeId = if (self.h.plan_mode) "plan" else "default",
            });
        }
        const options = self.configOptions(allocator) catch |err| return self.rpcError(id, -32603, @errorName(err));
        return self.response(id, .{ .configOptions = options });
    }

    fn setMode(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?))
            return self.rpcError(id, -32602, "Unknown sessionId");
        if (self.isBusy()) return self.rpcError(id, -32603, "Cannot change settings while a prompt is in progress");
        const mode_val = params.get("modeId") orelse return self.rpcError(id, -32602, "Missing modeId");
        if (mode_val != .string) return self.rpcError(id, -32602, "modeId must be a string");
        const is_default = std.mem.eql(u8, mode_val.string, "default");
        const is_plan = std.mem.eql(u8, mode_val.string, "plan");
        if (!is_default and !is_plan) return self.rpcError(id, -32602, "Unknown modeId");
        self.h.setPlanMode(is_plan);
        try self.response(id, .{});
        try self.update(self.session_id.?, .{
            .sessionUpdate = "current_mode_update",
            .currentModeId = mode_val.string,
        });
    }

    /// Validate and (in secure mode) serialize non-empty `mcpServers` BEFORE
    /// committing a session switch so allocation/validation failures leave the
    /// prior session untouched.
    fn stageSessionMcpServers(self: *Server, servers_val: ?std.json.Value) !?[]u8 {
        const value = servers_val orelse return null;
        if (value != .array) return error.InvalidMcpServers;
        if (self.h.security_policy.mode != .secure) return null;
        if (value.array.items.len == 0) return null;
        return try std.json.Stringify.valueAlloc(self.h.gpa, value, .{});
    }

    /// Unblock any lingering background-subagent approval waits, join running
    /// background subagents cleanly, and reset stale turn cancellation before
    /// attaching a new session's MCP servers.
    fn resetSessionBoundary(self: *Server) void {
        self.interrupt.trigger();
        self.mutex.lockUncancelable(self.h.io);
        self.permissions.cancelAllLocked(null);
        self.condition.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
        self.h.subagent_manager.stopAll(self.h.gpa, self.h.io);
        self.interrupt.reset();
    }

    /// Apply previously staged `mcpServers` after a session switch succeeds.
    /// Always tears down the prior session's MCP servers immediately so no
    /// tools or prompt commands leak across sessions.
    fn applySessionMcpServers(self: *Server, servers_val: ?std.json.Value, staged_json: ?[]u8) !void {
        self.resetSessionBoundary();
        if (self.pending_mcp_servers) |old| {
            self.h.gpa.free(old);
            self.pending_mcp_servers = null;
        }
        if (self.h.security_policy.mode != .secure) {
            if (staged_json) |s| self.h.gpa.free(s);
            try self.attachSessionMcpServers(servers_val);
            return;
        }
        self.h.clearSessionMcpServers();
        self.pending_mcp_servers = staged_json;
    }

    /// Attach deferred secure-mode `mcpServers` once the approval callback is active.
    /// Preserves `pending_mcp_servers` if cancelled so a subsequent prompt can retry;
    /// returns `true` when one or more servers attached (so callers can refresh commands).
    fn attachPendingSessionMcpServers(self: *Server) !bool {
        if (self.interrupt.isCanceled()) return error.Canceled;
        const json = self.pending_mcp_servers orelse return false;
        const parsed = std.json.parseFromSlice(std.json.Value, self.h.gpa, json, .{ .parse_numbers = false }) catch return error.InvalidMcpServers;
        defer parsed.deinit();
        self.attachSessionMcpServers(parsed.value) catch |err| {
            if (err == error.Canceled or self.interrupt.isCanceled()) return error.Canceled;
            return err;
        };
        if (self.interrupt.isCanceled()) return error.Canceled;
        self.h.gpa.free(json);
        self.pending_mcp_servers = null;
        return self.h.session_mcp_started > 0;
    }

    fn attachSessionMcpServers(self: *Server, servers_val: ?std.json.Value) !void {
        const value = servers_val orelse {
            self.h.clearSessionMcpServers();
            return;
        };
        if (value != .array) return error.InvalidMcpServers;
        var scratch = std.heap.ArenaAllocator.init(self.h.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        var specs: std.ArrayList(harness.Harness.SessionMcpSpec) = .empty;
        for (value.array.items) |item| {
            if (item != .object) continue;
            const obj = item.object;
            const name_val = obj.get("name") orelse continue;
            if (name_val != .string or name_val.string.len == 0) continue;

            const type_str: []const u8 = if (obj.get("type")) |tv|
                (if (tv == .string) tv.string else "")
            else
                "";

            if (std.mem.eql(u8, type_str, "http") or std.mem.eql(u8, type_str, "sse")) {
                const url_val = obj.get("url") orelse continue;
                if (url_val != .string or url_val.string.len == 0) continue;
                var hdrs: std.ArrayList(std.http.Header) = .empty;
                if (obj.get("headers")) |hv| {
                    if (hv == .array) {
                        for (hv.array.items) |entry| {
                            if (entry != .object) continue;
                            const hk = entry.object.get("name") orelse continue;
                            const val = entry.object.get("value") orelse continue;
                            if (hk == .string and val == .string and hk.string.len > 0) {
                                try hdrs.append(a, .{ .name = hk.string, .value = val.string });
                            }
                        }
                    }
                }
                try specs.append(a, .{
                    .name = name_val.string,
                    .transport = if (std.mem.eql(u8, type_str, "http")) .http else .sse,
                    .url = url_val.string,
                    .headers = hdrs.items,
                });
            } else if (type_str.len == 0 or std.mem.eql(u8, type_str, "stdio")) {
                const cmd_val = obj.get("command") orelse continue;
                if (cmd_val != .string or cmd_val.string.len == 0) continue;
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(a, cmd_val.string);
                if (obj.get("args")) |av| {
                    if (av == .array) {
                        for (av.array.items) |arg| {
                            if (arg == .string) try argv.append(a, arg.string);
                        }
                    }
                }
                var env_list: std.ArrayList(zpi.sandbox.EnvEntry) = .empty;
                if (obj.get("env")) |ev| {
                    if (ev == .array) {
                        for (ev.array.items) |entry| {
                            if (entry != .object) continue;
                            const ek = entry.object.get("name") orelse continue;
                            const val = entry.object.get("value") orelse continue;
                            if (ek == .string and val == .string and ek.string.len > 0) {
                                try env_list.append(a, .{ .name = ek.string, .value = val.string });
                            }
                        }
                    }
                }
                try specs.append(a, .{
                    .name = name_val.string,
                    .transport = .stdio,
                    .argv = argv.items,
                    .env = env_list.items,
                });
            }
        }
        try self.h.setSessionMcpServers(specs.items);
    }

    fn newSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.rpcError(id, -32603, "Agent is busy");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        const cwd = params.get("cwd") orelse return self.rpcError(id, -32602, "Missing cwd");
        if (cwd != .string or !std.fs.path.isAbsolute(cwd.string)) return self.rpcError(id, -32602, "cwd must be an absolute path");
        if (params.get("mcpServers")) |servers| {
            if (servers != .array) return self.rpcError(id, -32602, "mcpServers must be an array");
        }
        const requested = try std.fs.path.resolveAlloc(self.h.gpa, &.{cwd.string});
        defer self.h.gpa.free(requested);
        const active = try std.fs.path.resolveAlloc(self.h.gpa, &.{self.h.runtime.cwd});
        defer self.h.gpa.free(active);
        if (!std.mem.eql(u8, requested, active)) {
            const message = try self.h.gpa.print("ACP session cwd {s} does not match the zpi working directory {s}; start zpi with --cwd pointing at the project", .{ requested, active });
            defer self.h.gpa.free(message);
            return self.rpcError(id, -32602, message);
        }
        const staged_mcp = self.stageSessionMcpServers(params.get("mcpServers")) catch |err| return self.rpcError(id, -32603, @errorName(err));
        var staged_owned = true;
        errdefer if (staged_owned) if (staged_mcp) |s| self.h.gpa.free(s);
        _ = self.h.newSession() catch |err| {
            if (staged_mcp) |s| self.h.gpa.free(s);
            staged_owned = false;
            return self.rpcError(id, -32603, @errorName(err));
        };
        staged_owned = false;
        self.applySessionMcpServers(params.get("mcpServers"), staged_mcp) catch |err| {
            if (self.session_id) |old| self.h.gpa.free(old);
            self.session_id = null;
            return self.rpcError(id, -32603, @errorName(err));
        };
        const next_id = if (self.h.store.file_path) |path| blk: {
            self.h.store.ensureMaterialized() catch |err| {
                if (self.session_id) |old| self.h.gpa.free(old);
                self.session_id = null;
                return self.rpcError(id, -32603, @errorName(err));
            };
            break :blk try self.h.gpa.dupe(u8, path);
        } else blk: {
            self.session_seq += 1;
            break :blk try self.h.gpa.print("zpi-{d}", .{self.session_seq});
        };
        if (self.session_id) |old| self.h.gpa.free(old);
        self.session_id = next_id;
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const options = self.configOptions(arena.allocator()) catch |err| return self.rpcError(id, -32603, @errorName(err));
        try self.response(id, .{
            .sessionId = self.session_id.?,
            .modes = self.modeState(),
            .configOptions = options,
        });
        try self.sendAvailableCommands(self.session_id.?);
    }

    /// `session/load` restores a previous Zpi session and replays its transcript
    /// as `session/update` notifications, as ACP clients expect after a reconnect.
    fn loadSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (!self.h.session_enabled) return self.rpcError(id, -32002, "Session loading is disabled");
        if (self.isBusy()) return self.rpcError(id, -32603, "Agent is busy");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        const session_value = params.get("sessionId") orelse return self.rpcError(id, -32602, "Missing sessionId");
        if (params.get("mcpServers")) |servers| {
            if (servers != .array) return self.rpcError(id, -32602, "mcpServers must be an array");
        }
        if (session_value != .string) return self.rpcError(id, -32602, "sessionId must be a string");
        const path = session_value.string;
        if (std.mem.startsWith(u8, path, "zpi-")) return self.rpcError(id, -32002, "This session ID was issued without persistent history. Start a new Zpi thread.");
        const directory = try self.h.sessionDirectory(self.h.gpa);
        defer self.h.gpa.free(directory);
        const filename = std.fs.path.basename(path);
        if (!std.mem.endsWith(u8, filename, ".jsonl") or std.mem.indexOfScalar(u8, path, 0) != null)
            return self.rpcError(id, -32002, "Unknown sessionId");
        const expected = try std.fs.path.join(self.h.gpa, &.{ directory, filename });
        defer self.h.gpa.free(expected);
        if (!std.mem.eql(u8, expected, path)) return self.rpcError(id, -32002, "Unknown sessionId");

        const cwd = params.get("cwd") orelse return self.rpcError(id, -32602, "Missing cwd");
        if (cwd != .string or !std.fs.path.isAbsolute(cwd.string) or std.mem.indexOfScalar(u8, cwd.string, 0) != null)
            return self.rpcError(id, -32602, "cwd must be an absolute path");
        const requested_cwd = try std.fs.path.resolveAlloc(self.h.gpa, &.{cwd.string});
        defer self.h.gpa.free(requested_cwd);
        const active_cwd = try std.fs.path.resolveAlloc(self.h.gpa, &.{self.h.runtime.cwd});
        defer self.h.gpa.free(active_cwd);
        if (!std.mem.eql(u8, requested_cwd, active_cwd)) return self.rpcError(id, -32602, "session cwd does not match the zpi working directory");
        const staged_mcp = self.stageSessionMcpServers(params.get("mcpServers")) catch |err| return self.rpcError(id, -32603, @errorName(err));
        var staged_owned = true;
        errdefer if (staged_owned) if (staged_mcp) |s| self.h.gpa.free(s);
        const next_id = try self.h.gpa.dupe(u8, path);
        _ = self.h.resumeSessionForWorkspace(path, requested_cwd) catch |err| {
            self.h.gpa.free(next_id);
            if (staged_mcp) |s| self.h.gpa.free(s);
            staged_owned = false;
            return self.rpcError(id, -32002, @errorName(err));
        };
        staged_owned = false;
        self.applySessionMcpServers(params.get("mcpServers"), staged_mcp) catch |err| {
            self.h.gpa.free(next_id);
            if (self.session_id) |old| self.h.gpa.free(old);
            self.session_id = null;
            return self.rpcError(id, -32603, @errorName(err));
        };
        if (self.session_id) |old| self.h.gpa.free(old);
        self.session_id = next_id;
        // Replay the active branch so the editor can render prior turns.
        const entries = self.h.store.activePath(self.h.gpa) catch |err| return self.rpcError(id, -32603, @errorName(err));
        defer self.h.gpa.free(entries);
        for (entries) |entry| {
            const message = entry.message;
            switch (message.role) {
                .user => for (message.content) |part| if (part == .text) try self.update(self.session_id.?, .{
                    .sessionUpdate = "user_message_chunk",
                    .content = .{ .type = "text", .text = part.text, .annotations = null },
                    .messageId = entry.id,
                }),
                .assistant => for (message.content) |part| switch (part) {
                    .text => |text| try self.update(self.session_id.?, .{
                        .sessionUpdate = "agent_message_chunk",
                        .content = .{ .type = "text", .text = text, .annotations = null },
                        .messageId = entry.id,
                    }),
                    .tool_call => |call| try self.update(self.session_id.?, .{
                        .sessionUpdate = "tool_call",
                        .toolCallId = call.id,
                        .title = call.name,
                        .name = call.name,
                        .kind = toolKind(call.name),
                        .status = "pending",
                        .rawInput = call.arguments,
                    }),
                    else => {},
                },
                .tool_result => if (message.tool_call_id) |call_id| {
                    for (message.content) |part| if (part == .text) {
                        try self.update(self.session_id.?, .{
                            .sessionUpdate = "tool_call_update",
                            .toolCallId = call_id,
                            .status = if (message.is_error) "failed" else "completed",
                            .content = &.{.{ .type = "content", .content = .{ .type = "text", .text = part.text } }},
                        });
                    };
                },
                .system => {},
            }
        }
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const options = self.configOptions(arena.allocator()) catch |err| return self.rpcError(id, -32603, @errorName(err));
        try self.response(id, .{ .modes = self.modeState(), .configOptions = options });
        try self.sendAvailableCommands(self.session_id.?);
    }

    const AvailableCommand = struct {
        name: []const u8,
        description: []const u8,
    };

    /// ACP v1 advertises slash commands through a session notification. Built-in
    /// TUI-only commands are omitted: they change editor state, not the agent.
    fn sendAvailableCommands(self: *Server, session_id: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var commands: std.ArrayList(AvailableCommand) = .empty;
        try commands.append(a, .{
            .name = "goal",
            .description = "Run autonomous goal loop until verified (/goal [--max-iterations N] [--verify CMD] <objective> | status)",
        });
        try commands.append(a, .{
            .name = "plan",
            .description = "Toggle read-only Plan Mode (/plan [on|off|toggle|status])",
        });
        try commands.append(a, .{
            .name = "todo",
            .description = "Show current session task list",
        });
        try commands.append(a, .{
            .name = "diff",
            .description = "Show workspace git diff (/diff [--staged|--stat])",
        });
        try commands.append(a, .{
            .name = "history",
            .description = "Inspect full active branch history including pre-compaction turns",
        });
        try commands.append(a, .{
            .name = "rewind",
            .description = "List or undo recent file edit checkpoints (/rewind [list|last|#id] [--branch])",
        });
        for (self.h.discovered_skills) |skill| {
            if (skill.disable_model_invocation) continue;
            try commands.append(a, .{
                .name = try a.print("skill:{s}", .{skill.name}),
                .description = if (skill.description.len > 0) skill.description else "Skill",
            });
        }
        for (self.h.discovered_templates) |template| {
            try commands.append(a, .{ .name = try a.dupe(u8, template.name), .description = "Prompt template" });
        }
        for (self.h.discovered_mcp_prompts) |mcp_prompt| {
            try commands.append(a, .{
                .name = try a.dupe(u8, mcp_prompt.command_name),
                .description = if (mcp_prompt.description.len > 0) mcp_prompt.description else "MCP prompt",
            });
        }
        try self.update(session_id, .{
            .sessionUpdate = "available_commands_update",
            .availableCommands = commands.items,
        });
    }

    /// Expand a registered slash command before the prompt reaches the model.
    /// Harness expansion covers the agent-facing commands; commands that only
    /// exist in the TUI are answered inline so they are not sent as text.
    fn resolveCommand(self: *Server, scratch: std.mem.Allocator, text: []const u8) !?[]const u8 {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '/') return text;
        const token_end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        const token = trimmed[0..token_end];
        const local_reply = try self.runSessionCommand(scratch, trimmed, token, token_end);
        if (local_reply) |reply| {
            try self.update(self.session_id orelse "", .{
                .sessionUpdate = "agent_message_chunk",
                .content = .{ .type = "text", .text = reply, .annotations = null },
            });
            return null;
        }
        return text;
    }

    /// Commands that change session settings are executed here rather than sent
    /// to the model. The reply is emitted as an agent message chunk.
    fn runSessionCommand(self: *Server, scratch: std.mem.Allocator, trimmed: []const u8, token: []const u8, token_end: usize) !?[]const u8 {
        const arg = std.mem.trim(u8, trimmed[token_end..], " \t\r\n");
        if (std.mem.eql(u8, token, "/thinking")) {
            const level = if (arg.len == 0)
                self.h.statusSummary().thinking_level
            else
                self.h.setThinking(arg) catch return error.InvalidThinkingLevel;
            return try scratch.print("Thinking level is {s}.", .{@tagName(level)});
        }
        if (std.mem.eql(u8, token, "/model")) {
            const summary = if (arg.len == 0)
                self.h.statusSummary()
            else switch (self.h.switchModel(arg) catch return error.InvalidModelReference) {
                .switched => |status| status,
                .listed => self.h.statusSummary(),
            };
            return try scratch.print("Model is {s}/{s}.", .{ summary.provider, summary.model });
        }
        if (std.mem.eql(u8, token, "/compact")) {
            const compacted = self.h.compact(arg) catch return error.CompactionFailed;
            return try scratch.dupe(u8, if (compacted) "Context compacted." else "Nothing to compact.");
        }
        if (std.mem.eql(u8, token, "/goal")) {
            if (arg.len == 0 or std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return try scratch.dupe(u8, harness.goal.usage_text);
            }
            if (std.mem.eql(u8, arg, "status") or std.mem.eql(u8, arg, "--status")) {
                return try self.h.goalStatusText(scratch);
            }
            return null;
        }
        if (std.mem.eql(u8, token, "/plan")) {
            if (std.mem.eql(u8, arg, "status")) {
                return try scratch.dupe(u8, if (self.h.plan_mode) "Plan Mode is active (read-only)." else "Plan Mode is inactive.");
            }
            const next_state = if (arg.len == 0 or std.mem.eql(u8, arg, "toggle"))
                !self.h.plan_mode
            else if (std.mem.eql(u8, arg, "on") or std.mem.eql(u8, arg, "enable"))
                true
            else if (std.mem.eql(u8, arg, "off") or std.mem.eql(u8, arg, "disable"))
                false
            else
                return try scratch.dupe(u8, "Usage: /plan [on|off|toggle|status]");
            self.h.setPlanMode(next_state);
            if (self.session_id) |sid| {
                self.update(sid, .{
                    .sessionUpdate = "current_mode_update",
                    .currentModeId = if (next_state) "plan" else "default",
                }) catch {};
            }
            return try scratch.dupe(u8, if (next_state) "Plan Mode enabled (read-only tools only)." else "Plan Mode disabled (full tool set restored).");
        }
        if (std.mem.eql(u8, token, "/todo")) {
            return try self.h.formatTodoList(scratch);
        }
        if (std.mem.eql(u8, token, "/diff")) {
            return try self.h.gitDiff(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/history")) {
            return try self.h.formatHistorySummary(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/rewind")) {
            return try self.h.rewind(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/cost") or std.mem.eql(u8, token, "/stats") or std.mem.eql(u8, token, "/context") or
            std.mem.eql(u8, token, "/session") or std.mem.eql(u8, token, "/jobs") or
            std.mem.eql(u8, token, "/auth"))
        {
            return try scratch.print("Use the Zpi terminal UI for {s}.", .{token});
        }
        if (std.mem.eql(u8, token, "/help") or std.mem.eql(u8, token, "/hotkeys")) {
            return try scratch.dupe(u8, "Slash commands: use the command list in the composer, or type /skill:NAME or a prompt template name.");
        }
        return null;
    }

    fn prompt(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?)) return self.rpcError(id, -32602, "Unknown sessionId");
        const blocks = params.get("prompt") orelse return self.rpcError(id, -32602, "Missing prompt");
        if (blocks != .array) return self.rpcError(id, -32602, "prompt must be an array");
        if (self.isBusy()) return self.rpcError(id, -32603, "Prompt already in progress");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.h.gpa);
        for (blocks.array.items) |block| {
            if (block != .object) return self.rpcError(id, -32602, "Invalid content block");
            const kind = block.object.get("type") orelse return self.rpcError(id, -32602, "Missing content type");
            if (kind != .string) return self.rpcError(id, -32602, "Invalid content type");
            if (!std.mem.eql(u8, kind.string, "text")) return self.rpcError(id, -32602, "Only text content is supported");
            const value = block.object.get("text") orelse return self.rpcError(id, -32602, "Missing text");
            if (value != .string) return self.rpcError(id, -32602, "text must be a string");
            if (text.items.len > 0) try text.append(self.h.gpa, '\n');
            try text.appendSlice(self.h.gpa, value.string);
        }
        if (std.mem.trim(u8, text.items, " \t\r\n").len == 0) return self.rpcError(id, -32602, "Empty prompt");
        if (id != .string and id != .number_string and id != .integer)
            return self.rpcError(id, -32600, "session/prompt requires a string or integer id");
        const job = try self.h.gpa.create(PromptJob);
        errdefer self.h.gpa.destroy(job);
        const job_id: JobId = switch (id) {
            .string => |v| .{ .text = try self.h.gpa.dupe(u8, v) },
            .number_string => |v| .{ .number = try self.h.gpa.dupe(u8, v) },
            .integer => |v| .{ .number = try self.h.gpa.print("{d}", .{v}) },
            else => unreachable,
        };
        errdefer switch (job_id) {
            .text, .number => |value| self.h.gpa.free(value),
        };
        const session_id = try self.h.gpa.dupe(u8, self.session_id.?);
        errdefer self.h.gpa.free(session_id);
        job.* = .{
            .id = job_id,
            .session_id = session_id,
            .text = try self.h.gpa.dupe(u8, text.items),
        };
        self.interrupt.reset();
        self.mutex.lockUncancelable(self.h.io);
        self.busy = true;
        self.stop_reason = null;
        self.turn_usage = .{};
        self.mutex.unlock(self.h.io);
        self.worker = std.Thread.spawn(.{}, runPrompt, .{ self, job }) catch |err| {
            self.mutex.lockUncancelable(self.h.io);
            self.busy = false;
            self.mutex.unlock(self.h.io);
            defer job.deinit(self.h.gpa);
            self.rpcError(id, -32603, @errorName(err)) catch {};
            return;
        };
    }

    fn cancel(self: *Server, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return;
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?)) return;
        self.interrupt.trigger();
        self.mutex.lockUncancelable(self.h.io);
        self.permissions.cancelAllLocked(null);
        self.condition.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
    }

    fn jsonIdSlice(value: std.json.Value) ?[]const u8 {
        return switch (value) {
            .string => |s| s,
            .number_string => |s| s,
            else => null,
        };
    }

    fn parsePermissionOption(container: std.json.ObjectMap) PermissionOption {
        const outcome = container.get("outcome") orelse return .reject_once;
        if (outcome != .object) return .reject_once;
        const kind_value = outcome.object.get("outcome") orelse return .reject_once;
        if (kind_value != .string) return .reject_once;
        if (std.mem.eql(u8, kind_value.string, "cancelled")) {
            return .cancelled;
        }
        if (std.mem.eql(u8, kind_value.string, "selected")) {
            const option = outcome.object.get("optionId") orelse return .reject_once;
            if (option != .string) return .reject_once;
            if (std.mem.eql(u8, option.string, "allow_once")) return .allow_once;
            if (std.mem.eql(u8, option.string, "allow_always")) return .allow_always;
            if (std.mem.eql(u8, option.string, "reject_once")) return .reject_once;
            if (std.mem.eql(u8, option.string, "reject_always")) return .reject_always;
            return .reject_once;
        }
        return .reject_once;
    }

    fn handleClientResponse(self: *Server, id: std.json.Value, result: ?std.json.Value, rpc_err: ?std.json.Value) !void {
        const id_slice = jsonIdSlice(id) orelse return;
        const parsed: PermissionOption = if (rpc_err != null)
            .cancelled
        else if (result) |res|
            if (res == .object) parsePermissionOption(res.object) else .reject_once
        else
            .reject_once;

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        if (self.permissions.resolveLocked(id_slice, parsed)) {
            self.condition.broadcast(self.h.io);
        }
    }

    /// Legacy compatibility path for clients sending a `session/request_permission`
    /// method frame as a reply. Requires an explicit correlation ID (`params.requestId`
    /// or top-level `id`) matching an active pending request; uncorrelatable replies
    /// are ignored and never grant permission.
    fn permissionResponse(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const req_id = if (params.get("requestId")) |rid|
            jsonIdSlice(rid)
        else
            jsonIdSlice(id);
        const id_slice = req_id orelse return;
        const parsed = parsePermissionOption(params);

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        if (self.permissions.resolveLocked(id_slice, parsed)) {
            self.condition.broadcast(self.h.io);
        }
    }

    fn runPrompt(self: *Server, job: *PromptJob) void {
        defer job.deinit(self.h.gpa);
        var scratch = std.heap.ArenaAllocator.init(self.h.gpa);
        defer scratch.deinit();
        const resolved = self.resolveCommand(scratch.allocator(), job.text) catch |err| {
            self.finishPrompt(job, err);
            return;
        };
        const resolved_text = resolved orelse {
            self.finishPrompt(job, .{ .handled = true, .final_text = "" });
            return;
        };
        self.mutex.lockUncancelable(self.h.io);
        self.stop_reason = null;
        self.mutex.unlock(self.h.io);
        self.h.approval = approveErased;
        self.h.approval_context = self;
        if (self.h.canEscalateUnsandboxedBash()) {
            self.h.setUnsandboxedBashCallback(self, requestUnsandboxedBashErased);
        }
        defer {
            self.h.approval = null;
            self.h.approval_context = null;
            self.h.setUnsandboxedBashCallback(null, null);
        }
        // Secure mode: attach client mcpServers once approval is active. For
        // `/mcp:` prompts attach BEFORE preparePrompt() so first-turn MCP
        // commands expand; for other prompts defer until preparePrompt()
        // confirms a provider turn is needed so harness-only local commands do
        // not trigger unnecessary startup permission prompts.
        const trimmed_resolved = std.mem.trimStart(u8, resolved_text, " \t\r\n");
        const is_mcp_prompt = std.mem.startsWith(u8, trimmed_resolved, "/mcp:");
        if (is_mcp_prompt) {
            const attached = self.attachPendingSessionMcpServers() catch |err| {
                self.finishPrompt(job, err);
                return;
            };
            if (attached) {
                if (self.session_id) |sid| self.sendAvailableCommands(sid) catch {};
            }
            if (self.interrupt.isCanceled()) {
                self.finishPrompt(job, error.Canceled);
                return;
            }
        }
        const prepared = self.h.preparePrompt(scratch.allocator(), resolved_text, "acp") catch |err| {
            self.finishPrompt(job, err);
            return;
        };
        if (prepared == null) {
            // Harness expansion consumed this command without a provider turn.
            self.finishPrompt(job, .{ .handled = true, .final_text = "" });
            return;
        }
        if (!is_mcp_prompt) {
            const attached = self.attachPendingSessionMcpServers() catch |err| {
                self.finishPrompt(job, err);
                return;
            };
            if (attached) {
                if (self.session_id) |sid| self.sendAvailableCommands(sid) catch {};
            }
        }
        if (self.interrupt.isCanceled()) {
            self.finishPrompt(job, error.Canceled);
            return;
        }
        const result = if (prepared) |effective| self.h.submitPrepared(effective) else harness.SubmitResult{ .handled = true };
        self.finishPrompt(job, result);
    }

    /// The terminal response must be written before `busy` clears, otherwise a
    /// client that promptly starts the next turn can observe this response as
    /// the answer to the newer request id.
    fn finishPrompt(self: *Server, job: *PromptJob, result: anyerror!harness.SubmitResult) void {
        const stats_est: u64 = if (self.h.sessionStats()) |st| @intCast(st.context_tokens_estimate) else |_| 0;
        const ctx_window: u64 = self.h.selection.context_window;
        const cost_cfg = self.h.selection.cost;

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        const aborted = self.interrupt.isCanceled();
        const reason: ?zpi.model.StopReason = self.stop_reason;
        const u = self.turn_usage;
        const used_tokens: u64 = if (stats_est > 0) stats_est else u.input_tokens +| u.cache_read_tokens +| u.cache_write_tokens;
        const usd: ?f64 = if (cost_cfg) |cc|
            (@as(f64, @floatFromInt(u.input_tokens)) * cc.input +
                @as(f64, @floatFromInt(u.output_tokens)) * cc.output +
                @as(f64, @floatFromInt(u.cache_read_tokens)) * cc.cache_read +
                @as(f64, @floatFromInt(u.cache_write_tokens)) * cc.cache_write) / 1_000_000.0
        else
            null;

        if (used_tokens > 0 or u.output_tokens > 0 or ctx_window > 0) {
            if (usd) |amount| {
                self.writeLocked(.{
                    .jsonrpc = "2.0",
                    .method = "session/update",
                    .params = .{
                        .sessionId = job.session_id,
                        .update = .{
                            .sessionUpdate = "usage_update",
                            .used = used_tokens,
                            .size = ctx_window,
                            .cost = .{ .amount = amount, .currency = "USD" },
                        },
                    },
                }) catch {};
            } else {
                self.writeLocked(.{
                    .jsonrpc = "2.0",
                    .method = "session/update",
                    .params = .{
                        .sessionId = job.session_id,
                        .update = .{
                            .sessionUpdate = "usage_update",
                            .used = used_tokens,
                            .size = ctx_window,
                        },
                    },
                }) catch {};
            }
        }

        const prompt_usage = .{
            .inputTokens = u.input_tokens,
            .outputTokens = u.output_tokens,
            .thoughtTokens = @as(u64, 0),
            .cachedReadTokens = u.cache_read_tokens,
            .cachedWriteTokens = u.cache_write_tokens,
        };
        if (result) |_| {
            const stop: []const u8 = if (aborted) "cancelled" else switch (reason orelse .stop) {
                .length => "max_tokens",
                .error_response => "refusal",
                else => "end_turn",
            };
            self.writeLocked(.{ .jsonrpc = "2.0", .id = job.idValue(), .result = .{ .stopReason = stop, .usage = prompt_usage } }) catch {};
        } else |err| {
            const stop: []const u8 = if (err == error.Canceled or aborted) "cancelled" else "refusal";
            if (err != error.Canceled and !aborted) {
                const message = std.fmt.allocPrint(self.h.gpa, "Turn failed: {s}", .{@errorName(err)}) catch null;
                defer if (message) |text| self.h.gpa.free(text);
                self.writeLocked(.{ .jsonrpc = "2.0", .method = "session/update", .params = .{
                    .sessionId = job.session_id,
                    .update = .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = message orelse "Turn failed" } },
                } }) catch {};
            }
            self.writeLocked(.{ .jsonrpc = "2.0", .id = job.idValue(), .result = .{ .stopReason = stop, .usage = prompt_usage } }) catch {};
        }
        self.busy = false;
    }

    fn approveErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.approve(request);
    }

    fn waitPermission(
        self: *Server,
        allowed: AllowedOptions,
        cancel_token: ?zpi.model.Cancel,
        tool_call: PermissionToolCall,
        options: anytype,
    ) PermissionOption {
        var pending: Permission = .{ .allowed = allowed };
        self.mutex.lockUncancelable(self.h.io);
        if (self.eof or self.interrupt.isCanceled() or (if (cancel_token) |c| c.isCanceled() else false)) {
            self.mutex.unlock(self.h.io);
            return .cancelled;
        }
        self.request_seq += 1;
        const request_id = std.fmt.allocPrint(self.h.gpa, "perm-{d}", .{self.request_seq}) catch {
            self.mutex.unlock(self.h.io);
            return .reject_once;
        };
        defer self.h.gpa.free(request_id);

        pending.expected_id = request_id;
        pending.session_seq = self.session_seq;
        self.permissions.registerLocked(&pending) catch {
            self.mutex.unlock(self.h.io);
            return .reject_once;
        };
        defer {
            self.permissions.unregisterLocked(&pending);
            self.mutex.unlock(self.h.io);
        }

        const write_res = if (tool_call.raw_input_command) |cmd_preview|
            self.writeLocked(.{
                .jsonrpc = "2.0",
                .id = request_id,
                .method = "session/request_permission",
                .params = .{
                    .sessionId = self.session_id orelse "",
                    .toolCall = .{
                        .toolCallId = request_id,
                        .title = tool_call.title,
                        .kind = tool_call.kind,
                        .status = tool_call.status,
                        .rawInput = .{
                            .command = cmd_preview,
                            .truncated = tool_call.raw_input_truncated,
                            .unsandboxed = true,
                            .scope = "one_shot",
                        },
                    },
                    .options = options,
                },
            })
        else
            self.writeLocked(.{
                .jsonrpc = "2.0",
                .id = request_id,
                .method = "session/request_permission",
                .params = .{
                    .sessionId = self.session_id orelse "",
                    .toolCall = .{
                        .toolCallId = request_id,
                        .title = tool_call.title,
                        .kind = tool_call.kind,
                        .status = tool_call.status,
                    },
                    .options = options,
                },
            });
        write_res catch {
            return .reject_once;
        };

        const started_ms = std.Io.Timestamp.now(self.h.io, .awake).toMilliseconds();
        while (pending.option == .pending and !self.eof and !self.interrupt.isCanceled() and self.session_seq == pending.session_seq) {
            if (cancel_token) |c| if (c.isCanceled()) break;
            const elapsed_ms = std.Io.Timestamp.now(self.h.io, .awake).toMilliseconds() - started_ms;
            if (elapsed_ms >= self.permission_timeout_ms) break;
            const remaining_ms = @min(@as(i64, 50), self.permission_timeout_ms - elapsed_ms);
            self.condition.waitTimeout(self.h.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@max(@as(i64, 1), remaining_ms)), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        }
        return pending.option;
    }

    fn approve(self: *Server, request: zpi.security.Request) !zpi.security.ApprovalOutcome {
        if (self.h.unattended) return .unavailable;
        const outcome = self.waitPermission(
            .{ .allow_once = true, .allow_always = true, .reject_once = true, .reject_always = true },
            null,
            .{ .title = @tagName(request.capability) },
            .{
                .{ .optionId = "allow_once", .name = "Allow once", .kind = "allow_once" },
                .{ .optionId = "allow_always", .name = "Allow this capability for this session", .kind = "allow_always" },
                .{ .optionId = "reject_once", .name = "Reject", .kind = "reject_once" },
            },
        );
        return switch (outcome) {
            .allow_once => .approved,
            .allow_always => blk: {
                self.h.addSessionGrant(request.capability) catch return .denied;
                break :blk .approved;
            },
            else => .denied,
        };
    }

    fn requestUnsandboxedBashErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        cancel_token: ?zpi.model.Cancel,
    ) anyerror!bool {
        _ = io;
        const self: *Server = @ptrCast(@alignCast(context));
        if (!self.h.canEscalateUnsandboxedBash()) return false;
        if (!self.h.sandbox.isConfined()) return true;

        const preview = utf8Prefix(command, unsandboxed_command_preview_max);
        const truncated = preview.len < command.len;
        const title = try std.fmt.allocPrint(
            a,
            "Run command outside OS sandbox (one-time): {s}{s}",
            .{ preview, if (truncated) "... [truncated]" else "" },
        );
        defer a.free(title);

        const outcome = self.waitPermission(
            .{ .allow_once = true, .allow_always = false, .reject_once = true, .reject_always = false },
            cancel_token,
            .{
                .title = title,
                .kind = "execute",
                .raw_input_command = preview,
                .raw_input_truncated = truncated,
            },
            .{
                .{ .optionId = "allow_once", .name = "Allow once outside OS sandbox", .kind = "allow_once" },
                .{ .optionId = "reject_once", .name = "Reject (keep sandboxed)", .kind = "reject_once" },
            },
        );
        return outcome == .allow_once;
    }

    fn emitErased(context: ?*anyopaque, event: harness.Event) anyerror!void {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.emit(event);
    }

    fn emit(self: *Server, event: harness.Event) anyerror!void {
        const session = self.session_id orelse return;
        switch (event) {
            .agent => |ev| switch (ev) {
                .provider => |provider| switch (provider) {
                    .text_delta => |text| try self.update(session, .{ .sessionUpdate = "agent_message_chunk", .content = .{ .type = "text", .text = text, .annotations = null } }),
                    .thinking_delta => |text| try self.update(session, .{ .sessionUpdate = "agent_thought_chunk", .content = .{ .type = "text", .text = text, .annotations = null } }),
                    .usage => |u| {
                        self.mutex.lockUncancelable(self.h.io);
                        self.turn_usage.input_tokens +|= u.input_tokens;
                        self.turn_usage.output_tokens +|= u.output_tokens;
                        self.turn_usage.total_tokens +|= u.total_tokens;
                        self.turn_usage.cache_read_tokens +|= u.cache_read_tokens;
                        self.turn_usage.cache_write_tokens +|= u.cache_write_tokens;
                        self.mutex.unlock(self.h.io);
                    },
                    .done => |reason| {
                        self.mutex.lockUncancelable(self.h.io);
                        self.stop_reason = reason;
                        self.mutex.unlock(self.h.io);
                    },
                    else => {},
                },
                .tool_start => |call| try self.update(session, .{ .sessionUpdate = "tool_call", .toolCallId = call.id, .title = call.name, .name = call.name, .kind = toolKind(call.name), .status = "pending", .rawInput = call.arguments }),
                .tool_update => |progress| try self.update(session, .{ .sessionUpdate = "tool_call_update", .toolCallId = progress.call.id, .status = "in_progress" }),
                .tool_end => |ended| try self.update(session, .{
                    .sessionUpdate = "tool_call_update",
                    .toolCallId = ended.call.id,
                    .status = if (ended.result.is_error) "failed" else "completed",
                    .rawOutput = ended.result.text,
                    .content = &.{.{ .type = "content", .content = .{ .type = "text", .text = ended.result.text, .annotations = null } }},
                }),
                else => {},
            },
            else => {},
        }
    }

    fn joinWorker(self: *Server) void {
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
    }
};

fn toolKind(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "ls")) return "read";
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) return "edit";
    if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "find")) return "search";
    if (std.mem.eql(u8, name, "bash")) return "execute";
    if (std.mem.eql(u8, name, "web_fetch") or std.mem.eql(u8, name, "get_content") or std.mem.eql(u8, name, "web_search")) return "fetch";
    return "other";
}

fn parseFrame(allocator: std.mem.Allocator, frame: []const u8) !std.json.Parsed(std.json.Value) {
    if (!std.unicode.utf8ValidateSlice(frame)) return error.InvalidUtf8;
    var scanner = std.json.Scanner.initCompleteInput(allocator, frame);
    defer scanner.deinit();
    for (0..max_json_tokens) |_| {
        const token = try scanner.next();
        if (scanner.stackHeight() > 32) return error.TooDeep;
        if (token == .end_of_document) return std.json.parseFromSlice(std.json.Value, allocator, frame, .{ .parse_numbers = false });
    }
    return error.TooComplex;
}

pub fn run(h: *harness.Harness, interrupt: *zpi.model.Interrupt) !void {
    var server: Server = .{ .h = h, .interrupt = interrupt };
    h.setSink(.{ .context = &server, .emit = Server.emitErased });
    defer h.setSink(null);
    defer {
        server.mutex.lockUncancelable(h.io);
        server.eof = true;
        server.interrupt.trigger();
        server.permissions.cancelAllLocked(null);
        server.condition.broadcast(h.io);
        server.mutex.unlock(h.io);
        server.joinWorker();
        if (server.session_id) |session_id| h.gpa.free(session_id);
        if (server.pending_mcp_servers) |pending| h.gpa.free(pending);
    }
    const buffer = try h.gpa.alloc(u8, max_frame_bytes + 2);
    defer h.gpa.free(buffer);
    var stdin = std.Io.File.stdin().readerStreaming(h.io, buffer);
    const reader = &stdin.interface;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch {};
                try server.rpcError(.null, -32001, "Frame too large");
                continue;
            },
            else => |e| return e,
        };
        const raw = std.mem.trimEnd(u8, line[0 .. line.len - 1], "\r");
        if (raw.len == 0) continue;
        if (raw.len > max_frame_bytes) {
            try server.rpcError(.null, -32001, "Frame too large");
            continue;
        }
        try server.dispatch(raw);
    }
}

test "ACP kinds, frames and protocol version rejection are bounded" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("edit", toolKind("edit"));
    try std.testing.expectEqualStrings("execute", toolKind("bash"));
    try std.testing.expectEqualStrings("other", toolKind("subagent"));
    const parsed = try parseFrame(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("1", parsed.value.object.get("id").?.number_string);
    try std.testing.expectError(error.InvalidUtf8, parseFrame(a, "\"\xff\""));
}

test "ACP PermissionRegistry resolves concurrent out-of-order requests, enforces allowed options, and isolates sessions" {
    const io = std.testing.io;
    var reg: PermissionRegistry = .{};
    var mutex: std.Io.Mutex = .init;
    var cond: std.Io.Condition = .init;

    const WaiterCtx = struct {
        io: std.Io,
        reg: *PermissionRegistry,
        mutex: *std.Io.Mutex,
        cond: *std.Io.Condition,
        entry: *Permission,
        registered: *std.atomic.Value(u32),
        outcome: PermissionOption = .pending,
        fn run(ctx: *@This()) void {
            ctx.mutex.lockUncancelable(ctx.io);
            defer ctx.mutex.unlock(ctx.io);
            ctx.reg.registerLocked(ctx.entry) catch unreachable;
            defer ctx.reg.unregisterLocked(ctx.entry);
            _ = ctx.registered.fetchAdd(1, .release);
            ctx.cond.broadcast(ctx.io);
            while (ctx.entry.option == .pending) {
                ctx.cond.waitTimeout(ctx.io, ctx.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
            }
            ctx.outcome = ctx.entry.option;
        }
    };

    var e1: Permission = .{ .expected_id = "perm-1", .session_seq = 1, .allowed = .{ .allow_once = true, .allow_always = true, .reject_once = true } };
    var e2: Permission = .{ .expected_id = "perm-2", .session_seq = 1, .allowed = .{ .allow_once = true, .allow_always = false, .reject_once = true } };
    var registered = std.atomic.Value(u32).init(0);
    var w1: WaiterCtx = .{ .io = io, .reg = &reg, .mutex = &mutex, .cond = &cond, .entry = &e1, .registered = &registered };
    var w2: WaiterCtx = .{ .io = io, .reg = &reg, .mutex = &mutex, .cond = &cond, .entry = &e2, .registered = &registered };

    const t1 = try std.Thread.spawn(.{}, WaiterCtx.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, WaiterCtx.run, .{&w2});

    mutex.lockUncancelable(io);
    while (registered.load(.acquire) < 2) {
        cond.waitTimeout(io, &mutex, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
    }
    // Unknown ID does nothing.
    try std.testing.expect(!reg.resolveLocked("perm-999", .allow_once));
    // Resolve out-of-order: perm-2 with disallowed allow_always -> fails closed to reject_once.
    try std.testing.expect(reg.resolveLocked("perm-2", .allow_always));
    // Duplicate reply to perm-2 is ignored.
    try std.testing.expect(!reg.resolveLocked("perm-2", .allow_once));
    // Resolve perm-1 with allow_always (allowed).
    try std.testing.expect(reg.resolveLocked("perm-1", .allow_always));
    cond.broadcast(io);
    mutex.unlock(io);

    t1.join();
    t2.join();
    try std.testing.expectEqual(PermissionOption.allow_always, w1.outcome);
    try std.testing.expectEqual(PermissionOption.reject_once, w2.outcome);

    // Session-scoped cancellation leaves newer sessions intact.
    var s1: Permission = .{ .expected_id = "perm-s1", .session_seq = 1 };
    var s2: Permission = .{ .expected_id = "perm-s2", .session_seq = 2 };
    try reg.registerLocked(&s1);
    try reg.registerLocked(&s2);
    reg.cancelAllLocked(1);
    try std.testing.expectEqual(PermissionOption.cancelled, s1.option);
    try std.testing.expectEqual(PermissionOption.pending, s2.option);
    reg.cancelAllLocked(null);
    try std.testing.expectEqual(PermissionOption.cancelled, s2.option);
    reg.unregisterLocked(&s1);
    reg.unregisterLocked(&s2);
}

test "ACP utf8Prefix never splits multibyte UTF-8 characters" {
    // '中' is 3 bytes (e4 b8 ad); cutting at 2 or 4 bytes must step back to valid boundary.
    const s = "a中文b"; // bytes: [a](1) [中](3) [文](3) [b](1) = 8 bytes
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 1));
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 2));
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 3));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 4));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 5));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 6));
    try std.testing.expectEqualStrings("a中文", utf8Prefix(s, 7));
    try std.testing.expectEqualStrings(s, utf8Prefix(s, 8));
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8Prefix(s, 5)));
}
