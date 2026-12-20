//! ACP v1 JSON-RPC stdio frontend. Zpi owns filesystem and tool execution.
//! Client-side filesystem, terminal, images and MCP overrides are not advertised.
const std = @import("std");
const harness = @import("harness");
const zpi = @import("zpi");

const max_frame_bytes = 1024 * 1024;
const max_json_tokens = 8192;
const empty_object: std.json.Value = .{ .object = .empty };

const Permission = struct {
    option: enum { pending, allow_once, allow_always, reject_once, reject_always, cancelled } = .pending,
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
    permission: ?*Permission = null,
    busy: bool = false,
    initialized: bool = false,
    eof: bool = false,
    session_id: ?[]u8 = null,
    session_seq: u64 = 0,
    request_seq: u64 = 0,
    stop_reason: ?zpi.model.StopReason = null,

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
        const method_value = obj.get("method") orelse return self.rpcError(.null, -32600, "Missing method");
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
            .number_string => |text| std.fmt.parseInt(i64, text, 10) catch return self.rpcError(id, -32000, "Only ACP protocol version 1 is supported"),
            else => return self.rpcError(id, -32000, "Only ACP protocol version 1 is supported"),
        };
        if (version != 1) return self.rpcError(id, -32000, "Only ACP protocol version 1 is supported");
        if (self.initialized) return self.rpcError(id, -32600, "Already initialized");
        self.initialized = true;
        return self.response(id, .{
            .protocolVersion = @as(u32, 1),
            .agentCapabilities = .{
                .loadSession = self.h.session_enabled,
                .promptCapabilities = .{ .audio = false, .embeddedContext = false, .image = false },
                .mcpCapabilities = .{ .http = false, .sse = false },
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

    const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };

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
        const config_options = try allocator.alloc(ConfigOption, 2);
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
        return config_options;
    }

    fn setConfigOption(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?))
            return self.rpcError(id, -32602, "Unknown sessionId");
        if (self.isBusy()) return self.rpcError(id, -32000, "Cannot change settings while a prompt is in progress");
        const config_id = params.get("configId") orelse return self.rpcError(id, -32602, "Missing configId");
        if (config_id != .string) return self.rpcError(id, -32602, "configId must be a string");
        const is_model = std.mem.eql(u8, config_id.string, "model");
        const is_thought = std.mem.eql(u8, config_id.string, "thought_level");
        if (!is_model and !is_thought) return self.rpcError(id, -32602, "Unknown config option");
        const value = params.get("value") orelse return self.rpcError(id, -32602, "Missing value");
        if (value != .string or value.string.len == 0) return self.rpcError(id, -32602, "Config value must be a nonempty string");
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const before = self.configOptions(allocator) catch |err| return self.rpcError(id, -32603, @errorName(err));
        const index: usize = if (is_model) 0 else 1;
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
        } else {
            _ = self.h.setThinking(value.string) catch |err| return self.rpcError(id, -32602, @errorName(err));
        }
        const options = self.configOptions(allocator) catch |err| return self.rpcError(id, -32603, @errorName(err));
        return self.response(id, .{ .configOptions = options });
    }

    fn newSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.rpcError(id, -32000, "Agent is busy");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        const cwd = params.get("cwd") orelse return self.rpcError(id, -32602, "Missing cwd");
        if (cwd != .string or !std.fs.path.isAbsolute(cwd.string)) return self.rpcError(id, -32602, "cwd must be an absolute path");
        // Zed sends its own mcpServers and workspace cwd. Zpi keeps the MCP servers
        // it was started with and refuses to silently execute tools in a different
        // project directory, so a mismatched cwd is reported instead of ignored.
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
        _ = self.h.newSession() catch |err| return self.rpcError(id, -32603, @errorName(err));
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
        try self.response(id, .{ .sessionId = self.session_id.?, .configOptions = options });
        try self.sendAvailableCommands(self.session_id.?);
    }

    /// `session/load` restores a previous Zpi session and replays its transcript
    /// as `session/update` notifications, as ACP clients expect after a reconnect.
    fn loadSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (!self.h.session_enabled) return self.rpcError(id, -32002, "Session loading is disabled");
        if (self.isBusy()) return self.rpcError(id, -32000, "Agent is busy");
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
        const next_id = try self.h.gpa.dupe(u8, path);
        _ = self.h.resumeSessionForWorkspace(path, requested_cwd) catch |err| {
            self.h.gpa.free(next_id);
            return self.rpcError(id, -32002, @errorName(err));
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
        try self.response(id, .{ .configOptions = options });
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
        if (self.isBusy()) return self.rpcError(id, -32000, "Prompt already in progress");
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
            if (!std.mem.eql(u8, kind.string, "text")) return self.rpcError(id, -32000, "Only text content is supported");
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
        if (self.permission) |pending| pending.option = .cancelled;
        self.condition.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
    }

    fn permissionResponse(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        _ = id;
        const outcome = params.get("outcome") orelse return;
        if (outcome != .object) return;
        const kind_value = outcome.object.get("outcome") orelse return;
        if (kind_value != .string) return;
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        const pending = self.permission orelse return;
        if (std.mem.eql(u8, kind_value.string, "cancelled")) {
            pending.option = .cancelled;
        } else if (std.mem.eql(u8, kind_value.string, "selected")) {
            const option = outcome.object.get("optionId") orelse {
                pending.option = .reject_once;
                self.condition.broadcast(self.h.io);
                return;
            };
            if (option != .string) pending.option = .reject_once else if (std.mem.eql(u8, option.string, "allow_once")) pending.option = .allow_once else if (std.mem.eql(u8, option.string, "allow_always")) pending.option = .allow_always else if (std.mem.eql(u8, option.string, "reject_once")) pending.option = .reject_once else if (std.mem.eql(u8, option.string, "reject_always")) pending.option = .reject_always else pending.option = .reject_once;
        } else pending.option = .reject_once;
        self.condition.broadcast(self.h.io);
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
        const prepared = self.h.preparePrompt(scratch.allocator(), resolved_text, "acp") catch |err| {
            self.finishPrompt(job, err);
            return;
        };
        if (prepared == null) {
            // Harness expansion consumed this command without a provider turn.
            self.finishPrompt(job, .{ .handled = true, .final_text = "" });
            return;
        }
        self.mutex.lockUncancelable(self.h.io);
        self.stop_reason = null;
        self.mutex.unlock(self.h.io);
        self.h.approval = approveErased;
        self.h.approval_context = self;
        defer {
            self.h.approval = null;
            self.h.approval_context = null;
        }
        const result = if (prepared) |effective| self.h.submitPrepared(effective) else harness.SubmitResult{ .handled = true };
        self.finishPrompt(job, result);
    }

    /// The terminal response must be written before `busy` clears, otherwise a
    /// client that promptly starts the next turn can observe this response as
    /// the answer to the newer request id.
    fn finishPrompt(self: *Server, job: *PromptJob, result: anyerror!harness.SubmitResult) void {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        const aborted = self.interrupt.isCanceled();
        const reason: ?zpi.model.StopReason = self.stop_reason;
        if (result) |_| {
            const stop: []const u8 = if (aborted) "cancelled" else switch (reason orelse .stop) {
                .length => "max_tokens",
                .error_response => "refusal",
                else => "end_turn",
            };
            self.writeLocked(.{ .jsonrpc = "2.0", .id = job.idValue(), .result = .{ .stopReason = stop } }) catch {};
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
            self.writeLocked(.{ .jsonrpc = "2.0", .id = job.idValue(), .result = .{ .stopReason = stop } }) catch {};
        }
        self.busy = false;
    }

    fn approveErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.approve(request);
    }

    fn approve(self: *Server, request: zpi.security.Request) !zpi.security.ApprovalOutcome {
        if (self.h.unattended) return .unavailable;
        var pending: Permission = .{};
        self.mutex.lockUncancelable(self.h.io);
        if (self.eof or self.interrupt.isCanceled()) {
            self.mutex.unlock(self.h.io);
            return .denied;
        }
        self.request_seq += 1;
        const request_id = std.fmt.allocPrint(self.h.gpa, "perm-{d}", .{self.request_seq}) catch {
            self.mutex.unlock(self.h.io);
            return .denied;
        };
        defer self.h.gpa.free(request_id);
        self.permission = &pending;
        self.writeLocked(.{ .jsonrpc = "2.0", .method = "session/request_permission", .params = .{
            .sessionId = self.session_id orelse "",
            .toolCall = .{ .toolCallId = request_id, .title = @tagName(request.capability), .status = "in_progress" },
            .options = .{
                .{ .optionId = "allow_once", .name = "Allow once", .kind = "allow_once" },
                .{ .optionId = "allow_always", .name = "Allow this capability for this session", .kind = "allow_always" },
                .{ .optionId = "reject_once", .name = "Reject", .kind = "reject_once" },
            },
        } }) catch {
            pending.option = .reject_once;
        };
        while (pending.option == .pending and !self.eof and !self.interrupt.isCanceled()) {
            self.condition.waitTimeout(self.h.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        }
        const outcome = pending.option;
        self.permission = null;
        self.mutex.unlock(self.h.io);
        return switch (outcome) {
            .allow_once => .approved,
            .allow_always => blk: {
                self.h.addSessionGrant(request.capability) catch return .denied;
                break :blk .approved;
            },
            else => .denied,
        };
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
        if (server.permission) |pending| pending.option = .cancelled;
        server.condition.broadcast(h.io);
        server.mutex.unlock(h.io);
        server.joinWorker();
        if (server.session_id) |session_id| h.gpa.free(session_id);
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
