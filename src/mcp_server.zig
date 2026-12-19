//! Built-in pure-Zig MCP server (`zpi mcp serve`).
//!
//! Exposes Zpi's sandboxed workspace tools (`read`, `write`, `edit`, `bash`,
//! `grep`, `find`, `ls`, `web_fetch`, `get_content`, `web_search`) over:
//!   - stdio (default): newline-delimited JSON-RPC 2.0 on stdin/stdout
//!   - Streamable HTTP (`--http` / `--transport http`): loopback HTTP/1.1
//!     `/mcp` endpoint with mandatory constant-time Bearer authentication,
//!     strict Host validation, and opt-in CORS allowlists (`--allow-playground`
//!     or `--cors-origin <origin>`, including Private Network Access preflight).
const std = @import("std");
const builtin = @import("builtin");
const zpi = @import("zpi");
const tool_selection = @import("tool_selection");

pub const protocol_version = "2025-11-25";

const max_stdio_frame_bytes: usize = 2 * 1024 * 1024;
const max_http_header_bytes: usize = 32 * 1024;
const max_http_body_bytes: usize = 2 * 1024 * 1024;

const read_only_tools = "read,grep,find,ls,web_fetch,get_content,web_search";

pub const help_text =
    \\Usage:
    \\  zpi mcp serve [options]
    \\
    \\Transports:
    \\  --transport stdio|http   Transport mode (default: stdio)
    \\  --http                   Shorthand for --transport http (Streamable HTTP /mcp)
    \\  --host ADDR              HTTP bind address (default: 127.0.0.1)
    \\  --port PORT              HTTP listen port (default: 3927; 0 for ephemeral)
    \\
    \\Workspace & Safety:
    \\  --workspace, --cwd DIR   Workspace root directory (default: current directory)
    \\  --read-only              Expose read-only tools only and enforce read-only sandbox
    \\  --tools LIST             Comma-separated tool allowlist or +name/-name modifiers
    \\  --exclude-tools LIST     Comma-separated tools to exclude
    \\  --sandbox MODE           OS sandbox mode: auto|workspace-write|read-only|off (default: auto)
    \\  --sandbox-network MODE   OS sandbox network: off|on (default: off)
    \\  --allow-loopback-web-fetch
    \\                           Allow web_fetch to access loopback addresses
    \\
    \\HTTP Authentication & CORS:
    \\  --token SECRET           Explicit Bearer token for HTTP mode (default: random 32-char)
    \\  --token-env VAR          Read Bearer token from environment variable VAR
    \\  --allow-playground       Allow CORS from https://zpi.yuchu.me and localhost dev origins
    \\  --cors-origin ORIGIN     Allow an explicit browser Origin (repeatable)
    \\  --trust-proxy            Accept reverse-proxy / tunnel Host headers (still requires Bearer token)
    \\  -h, --help               Show this help message
    \\
;

pub const Transport = enum { stdio, http };

pub const ServeOptions = struct {
    transport: Transport = .stdio,
    host: []const u8 = "127.0.0.1",
    port: u16 = 3927,
    workspace: ?[]const u8 = null,
    read_only: bool = false,
    tools: ?[]const u8 = null,
    exclude_tools: ?[]const u8 = null,
    sandbox_mode: ?zpi.sandbox.Mode = null,
    sandbox_network: zpi.sandbox.Network = .off,
    allow_loopback_web_fetch: bool = false,
    token: ?[]const u8 = null,
    allow_playground: bool = false,
    cors_origins: std.ArrayList([]const u8) = .empty,
    trust_proxy: bool = false,
    show_help: bool = false,

    pub fn deinit(self: *ServeOptions, a: std.mem.Allocator) void {
        self.cors_origins.deinit(a);
    }
};

pub fn parseServeArgs(a: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8) !ServeOptions {
    var opts: ServeOptions = .{};
    errdefer opts.deinit(a);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.show_help = true;
            return opts;
        } else if (std.mem.eql(u8, arg, "--http")) {
            opts.transport = .http;
        } else if (std.mem.eql(u8, arg, "--stdio")) {
            opts.transport = .stdio;
        } else if (std.mem.eql(u8, arg, "--read-only")) {
            opts.read_only = true;
        } else if (std.mem.eql(u8, arg, "--allow-playground")) {
            opts.allow_playground = true;
        } else if (std.mem.eql(u8, arg, "--trust-proxy")) {
            opts.trust_proxy = true;
        } else if (std.mem.eql(u8, arg, "--allow-loopback-web-fetch")) {
            opts.allow_loopback_web_fetch = true;
        } else if (try takeOption(args, &i, "--transport")) |v| {
            if (std.mem.eql(u8, v, "stdio")) {
                opts.transport = .stdio;
            } else if (std.mem.eql(u8, v, "http")) {
                opts.transport = .http;
            } else return error.InvalidMcpArguments;
        } else if (try takeOption(args, &i, "--host")) |v| {
            opts.host = v;
        } else if (try takeOption(args, &i, "--port")) |v| {
            opts.port = std.fmt.parseInt(u16, v, 10) catch return error.InvalidMcpArguments;
        } else if (try takeOption(args, &i, "--workspace")) |v| {
            opts.workspace = v;
        } else if (try takeOption(args, &i, "--cwd")) |v| {
            opts.workspace = v;
        } else if (try takeOption(args, &i, "--tools")) |v| {
            opts.tools = v;
        } else if (try takeOption(args, &i, "--exclude-tools")) |v| {
            opts.exclude_tools = v;
        } else if (try takeOption(args, &i, "--sandbox")) |v| {
            if (std.mem.eql(u8, v, "auto")) {
                opts.sandbox_mode = null;
            } else {
                opts.sandbox_mode = zpi.sandbox.Mode.parse(v) orelse return error.InvalidMcpArguments;
            }
        } else if (try takeOption(args, &i, "--sandbox-network")) |v| {
            opts.sandbox_network = zpi.sandbox.Network.parse(v) orelse return error.InvalidMcpArguments;
        } else if (try takeOption(args, &i, "--token")) |v| {
            if (v.len < 8) return error.InvalidMcpArguments;
            opts.token = v;
        } else if (try takeOption(args, &i, "--token-env")) |v| {
            const val = env.get(v) orelse return error.MissingValue;
            if (val.len < 8) return error.InvalidMcpArguments;
            opts.token = val;
        } else if (try takeOption(args, &i, "--cors-origin")) |v| {
            if (!isValidOrigin(v)) return error.InvalidMcpArguments;
            try opts.cors_origins.append(a, v);
        } else {
            return error.InvalidMcpArguments;
        }
    }
    return opts;
}

fn takeOption(args: []const [:0]const u8, i: *usize, name: []const u8) !?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        i.* += 1;
        if (i.* >= args.len) return error.MissingValue;
        return args[i.*];
    }
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    return null;
}

fn isValidOrigin(origin: []const u8) bool {
    if (origin.len < 8 or origin.len > 256) return false;
    if (!(std.mem.startsWith(u8, origin, "https://") or std.mem.startsWith(u8, origin, "http://"))) return false;
    for (origin) |ch| {
        if (ch == '\r' or ch == '\n' or ch == ' ' or ch == 0) return false;
    }
    return true;
}

pub fn isAllowedCorsOrigin(origin: []const u8, allow_playground: bool, extra_origins: []const []const u8) bool {
    if (!isValidOrigin(origin)) return false;
    for (extra_origins) |allowed| {
        if (std.mem.eql(u8, origin, allowed)) return true;
    }
    if (!allow_playground) return false;
    if (std.mem.eql(u8, origin, "https://zpi.yuchu.me")) return true;
    if (std.mem.startsWith(u8, origin, "http://127.0.0.1:") or std.mem.eql(u8, origin, "http://127.0.0.1")) return true;
    if (std.mem.startsWith(u8, origin, "http://localhost:") or std.mem.eql(u8, origin, "http://localhost")) return true;
    if (std.mem.startsWith(u8, origin, "http://[::1]:") or std.mem.eql(u8, origin, "http://[::1]")) return true;
    return false;
}

pub const DispatchOutcome = struct {
    /// null when the message was a JSON-RPC notification (no response frame).
    response_json: ?[]u8 = null,
    /// True when the request was `initialize` so HTTP transport attaches `Mcp-Session-Id`.
    is_initialize: bool = false,
};

pub const McpServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    workspace: []u8,
    toolset: zpi.tools.ToolSet,
    enabled_tools: []zpi.agent.Tool,
    sandbox_mode: zpi.sandbox.Mode,
    read_only: bool,
    exec_mutex: std.Io.Mutex = .init,

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        launch_cwd: []const u8,
        env: *const std.process.Environ.Map,
        opts: ServeOptions,
    ) !McpServer {
        const raw_ws = opts.workspace orelse launch_cwd;
        const workspace = try zpi.sandbox.canonicalizePath(gpa, io, launch_cwd, raw_ws, false);
        errdefer gpa.free(workspace);

        const desired_mode: zpi.sandbox.Mode = opts.sandbox_mode orelse if (opts.read_only) .read_only else .workspace_write;
        var effective_mode = desired_mode;
        if (desired_mode != .off) {
            if (zpi.sandbox.detectBackend(io, .auto)) |_| {} else |_| {
                // Keep path confinement active for file tools when OS sandbox backend
                // is unavailable unless the caller explicitly requested sandbox off.
                if (opts.sandbox_mode != null) return error.SandboxUnavailable;
                effective_mode = if (opts.read_only) .read_only else .workspace_write;
            }
        }

        const sb_cfg: zpi.sandbox.Config = .{
            .mode = effective_mode,
            .network = opts.sandbox_network,
            .backend = .auto,
            .env_isolation = .inherit,
            .restrict_reads = false,
            .workspace = workspace,
            .parent_environ = env,
        };

        var toolset = try zpi.tools.ToolSet.initWithOptions(gpa, .{
            .io = null, // Do not expose interactive background-task notification tools over stateless MCP
            .cwd = workspace,
            .allow_loopback_web_fetch = opts.allow_loopback_web_fetch,
            .sandbox = sb_cfg,
        });
        errdefer toolset.deinit();

        const candidates = try gpa.alloc(tool_selection.Candidate, toolset.tools.len);
        defer gpa.free(candidates);
        for (toolset.tools, 0..) |t, idx| {
            candidates[idx] = .{ .name = t.definition.name, .builtin = true };
        }

        const effective_tools_opt: ?[]const u8 = opts.tools orelse if (opts.read_only) read_only_tools else null;
        const selected = try tool_selection.select(gpa, candidates, .{
            .tools = effective_tools_opt,
            .exclude = opts.exclude_tools,
        });
        defer gpa.free(selected);

        var enabled: std.ArrayList(zpi.agent.Tool) = .empty;
        errdefer enabled.deinit(gpa);
        for (selected) |idx| {
            const t = toolset.tools[idx];
            if (opts.read_only and (std.mem.eql(u8, t.definition.name, "write") or
                std.mem.eql(u8, t.definition.name, "edit") or
                std.mem.eql(u8, t.definition.name, "bash")))
            {
                continue;
            }
            try enabled.append(gpa, t);
        }

        return .{
            .gpa = gpa,
            .io = io,
            .workspace = workspace,
            .toolset = toolset,
            .enabled_tools = try enabled.toOwnedSlice(gpa),
            .sandbox_mode = effective_mode,
            .read_only = opts.read_only,
        };
    }

    pub fn deinit(self: *McpServer) void {
        self.gpa.free(self.enabled_tools);
        self.toolset.deinit();
        self.gpa.free(self.workspace);
    }

    pub fn handleMessage(self: *McpServer, a: std.mem.Allocator, raw_json: []const u8) !DispatchOutcome {
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch {
            return .{ .response_json = try encodeJsonRpcError(a, null, -32700, "Parse error") };
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            return .{ .response_json = try encodeJsonRpcError(a, null, -32600, "Invalid Request: expected JSON object") };
        }
        const obj = parsed.value.object;
        const id_val = obj.get("id");
        const is_notification = (id_val == null);

        const method_val = obj.get("method") orelse {
            if (is_notification) return .{};
            return .{ .response_json = try encodeJsonRpcError(a, id_val, -32600, "Invalid Request: missing method") };
        };
        if (method_val != .string) {
            if (is_notification) return .{};
            return .{ .response_json = try encodeJsonRpcError(a, id_val, -32600, "Invalid Request: method must be string") };
        }
        const method = method_val.string;

        if (std.mem.startsWith(u8, method, "notifications/")) {
            return .{};
        }
        if (std.mem.eql(u8, method, "initialize")) {
            return .{
                .response_json = try self.handleInitialize(a, id_val),
                .is_initialize = true,
            };
        }
        if (std.mem.eql(u8, method, "ping")) {
            if (is_notification) return .{};
            return .{ .response_json = try encodeJsonRpcResultRaw(a, id_val, "{}") };
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            if (is_notification) return .{};
            return .{ .response_json = try self.handleToolsList(a, id_val) };
        }
        if (std.mem.eql(u8, method, "tools/call")) {
            if (is_notification) return .{};
            const params = obj.get("params") orelse {
                return .{ .response_json = try encodeJsonRpcError(a, id_val, -32602, "Invalid params: missing params object") };
            };
            return .{ .response_json = try self.handleToolsCall(a, id_val, params) };
        }
        if (std.mem.eql(u8, method, "resources/list")) {
            if (is_notification) return .{};
            return .{ .response_json = try encodeJsonRpcResultRaw(a, id_val, "{\"resources\":[]}") };
        }
        if (std.mem.eql(u8, method, "prompts/list")) {
            if (is_notification) return .{};
            return .{ .response_json = try encodeJsonRpcResultRaw(a, id_val, "{\"prompts\":[]}") };
        }

        if (is_notification) return .{};
        return .{ .response_json = try encodeJsonRpcError(a, id_val, -32601, "Method not found") };
    }

    fn handleInitialize(self: *McpServer, a: std.mem.Allocator, id_val: ?std.json.Value) ![]u8 {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeJsonRpcId(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("protocolVersion");
        try jw.write(protocol_version);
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
        try jw.write("zpi");
        try jw.objectField("version");
        try jw.write(zpi.VERSION);
        try jw.endObject();
        try jw.objectField("instructions");
        const instr = try std.fmt.allocPrint(a, "Zpi sandboxed workspace MCP server (workspace: {s}, mode: {s}).", .{
            self.workspace,
            if (self.read_only) "read-only" else self.sandbox_mode.name(),
        });
        defer a.free(instr);
        try jw.write(instr);
        try jw.endObject();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    fn handleToolsList(self: *McpServer, a: std.mem.Allocator, id_val: ?std.json.Value) ![]u8 {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeJsonRpcId(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginArray();
        for (self.enabled_tools) |t| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(t.definition.name);
            try jw.objectField("description");
            try jw.write(t.definition.description);
            try jw.objectField("inputSchema");
            try jw.write(t.definition.parameters);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    fn handleToolsCall(self: *McpServer, a: std.mem.Allocator, id_val: ?std.json.Value, params: std.json.Value) ![]u8 {
        if (params != .object) {
            return encodeJsonRpcError(a, id_val, -32602, "Invalid params: expected object");
        }
        const name_val = params.object.get("name") orelse {
            return encodeJsonRpcError(a, id_val, -32602, "Invalid params: missing tool name");
        };
        if (name_val != .string or name_val.string.len == 0) {
            return encodeJsonRpcError(a, id_val, -32602, "Invalid params: name must be non-empty string");
        }
        const tool_name = name_val.string;

        var empty_obj = std.json.ObjectMap.empty;
        const args_val: std.json.Value = if (params.object.get("arguments")) |v| blk: {
            if (v != .object) {
                return encodeJsonRpcError(a, id_val, -32602, "Invalid params: arguments must be an object");
            }
            break :blk v;
        } else .{ .object = empty_obj };
        _ = &empty_obj;

        var matched: ?zpi.agent.Tool = null;
        for (self.enabled_tools) |t| {
            if (std.mem.eql(u8, t.definition.name, tool_name)) {
                matched = t;
                break;
            }
        }
        const tool = matched orelse {
            const msg = try std.fmt.allocPrint(a, "Unknown or disabled tool: {s}", .{tool_name});
            defer a.free(msg);
            return encodeJsonRpcError(a, id_val, -32602, msg);
        };

        // Never allow remote MCP clients to request unsandboxed bash execution.
        if (std.mem.eql(u8, tool_name, "bash")) {
            if (args_val.object.get("unsandboxed")) |u| {
                if (u == .bool and u.bool) {
                    return encodeToolCallResult(a, id_val, "Refused: unsandboxed bash execution is not permitted over MCP.", &.{}, true);
                }
            }
        }

        // Validate arguments against the tool's JSON Schema before execution.
        const outcome = zpi.agent.schema.validate(a, tool.definition.parameters, args_val) catch |err| {
            const msg = try std.fmt.allocPrint(a, "Invalid tool arguments for {s}: {s}", .{ tool_name, @errorName(err) });
            defer a.free(msg);
            return encodeToolCallResult(a, id_val, msg, &.{}, true);
        };
        switch (outcome) {
            .valid => {},
            .invalid => |reason| {
                defer a.free(reason);
                const msg = try std.fmt.allocPrint(a, "Invalid tool arguments for {s}: {s}", .{ tool_name, reason });
                defer a.free(msg);
                return encodeToolCallResult(a, id_val, msg, &.{}, true);
            },
        }

        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        const ca = call_arena.allocator();

        const ctx: zpi.agent.ToolContext = .{
            .allocator = ca,
            .io = self.io,
            .cwd = self.workspace,
            .call_id = "mcp_call",
        };

        self.exec_mutex.lockUncancelable(self.io);
        defer self.exec_mutex.unlock(self.io);

        const res = tool.execute(tool.context, ctx, args_val) catch |err| {
            if (tool.format_error) |fmt_fn| {
                if (fmt_fn(tool.context, ctx, args_val, err) catch null) |friendly| {
                    return encodeToolCallResult(a, id_val, friendly, &.{}, true);
                }
            }
            const err_msg = switch (err) {
                error.PathOutsideWorkspace => "Access denied: path is outside the authorized workspace.",
                error.SandboxWriteDenied => "Access denied: write operation blocked in read-only mode.",
                error.SandboxUnavailable => "Execution failed: OS sandbox backend is unavailable.",
                else => try std.fmt.allocPrint(ca, "Tool '{s}' failed: {s}", .{ tool_name, @errorName(err) }),
            };
            return encodeToolCallResult(a, id_val, err_msg, &.{}, true);
        };

        return encodeToolCallResult(a, id_val, res.text, res.images, res.is_error);
    }
};

fn writeJsonRpcId(jw: *std.json.Stringify, id_val: ?std.json.Value) !void {
    try jw.objectField("id");
    if (id_val) |id| {
        try jw.write(id);
    } else {
        try jw.write(null);
    }
}

fn encodeJsonRpcResultRaw(a: std.mem.Allocator, id_val: ?std.json.Value, raw_result: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeJsonRpcId(&jw, id_val);
    try jw.objectField("result");
    try jw.beginWriteRaw();
    try jw.writer.writeAll(raw_result);
    jw.endWriteRaw();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn encodeJsonRpcError(a: std.mem.Allocator, id_val: ?std.json.Value, code: i32, message: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeJsonRpcId(&jw, id_val);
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

fn encodeToolCallResult(
    a: std.mem.Allocator,
    id_val: ?std.json.Value,
    text: []const u8,
    images: []const zpi.model.Image,
    is_error: bool,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeJsonRpcId(&jw, id_val);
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
        const enc_len = std.base64.standard.Encoder.calcSize(img.bytes.len);
        const b64 = try a.alloc(u8, enc_len);
        defer a.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, img.bytes);
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("image");
        try jw.objectField("mimeType");
        try jw.write(img.mime_type);
        try jw.objectField("data");
        try jw.write(b64);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("isError");
    try jw.write(is_error);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Stdio Transport
// ---------------------------------------------------------------------------

pub fn runStdio(server: *McpServer) !void {
    const buf = try server.gpa.alloc(u8, max_stdio_frame_bytes + 2);
    defer server.gpa.free(buf);
    var stdin_reader = std.Io.File.stdin().readerStreaming(server.io, buf);
    const reader = &stdin_reader.interface;

    var out_buf: [16 * 1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(server.io, &out_buf);

    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (reader.bufferedLen() == 0) break;
                const rem = reader.take(reader.bufferedLen()) catch break;
                try processStdioLine(server, rem, &stdout_writer.interface);
                break;
            },
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch {};
                const resp = try encodeJsonRpcError(server.gpa, null, -32600, "Frame exceeds 2 MiB limit");
                defer server.gpa.free(resp);
                try stdout_writer.interface.writeAll(resp);
                try stdout_writer.interface.writeByte('\n');
                try stdout_writer.interface.flush();
                continue;
            },
            else => |e| return e,
        };
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        try processStdioLine(server, trimmed, &stdout_writer.interface);
    }
}

fn processStdioLine(server: *McpServer, trimmed: []const u8, out: *std.Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(server.gpa);
    defer arena.deinit();
    const outcome = try server.handleMessage(arena.allocator(), trimmed);
    if (outcome.response_json) |resp| {
        try out.writeAll(resp);
        try out.writeByte('\n');
        try out.flush();
    }
}

// ---------------------------------------------------------------------------
// Streamable HTTP Transport (POSIX + loopback)
// ---------------------------------------------------------------------------

pub const HttpMcpServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mcp: *McpServer,
    port: u16,
    bind_host: []u8,
    token: []u8,
    bearer_expected: []u8,
    session_id: [32]u8,
    allow_playground: bool,
    cors_origins: []const []const u8,
    trust_proxy: bool,
    tcp_server: std.Io.net.Server,
    stop_flag: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(usize) = .init(0),

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        mcp: *McpServer,
        opts: ServeOptions,
    ) !*HttpMcpServer {
        const ip_addr = parseBindAddress(opts.host, opts.port) catch return error.InvalidMcpArguments;
        var tcp_server = try ip_addr.listen(io, .{ .reuse_address = true });
        errdefer tcp_server.deinit(io);
        const bound_port = tcp_server.socket.address.getPort();

        const token = if (opts.token) |t|
            try gpa.dupe(u8, t)
        else blk: {
            var raw: [24]u8 = undefined;
            io.random(&raw);
            const tok = try gpa.alloc(u8, 32);
            _ = std.base64.url_safe_no_pad.Encoder.encode(tok, &raw);
            break :blk tok;
        };
        errdefer gpa.free(token);

        const bearer = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token});
        errdefer gpa.free(bearer);

        const bind_host = try gpa.dupe(u8, opts.host);
        errdefer gpa.free(bind_host);

        var raw_sid: [24]u8 = undefined;
        io.random(&raw_sid);
        var sid: [32]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&sid, &raw_sid);

        const self = try gpa.create(HttpMcpServer);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .mcp = mcp,
            .port = bound_port,
            .bind_host = bind_host,
            .token = token,
            .bearer_expected = bearer,
            .session_id = sid,
            .allow_playground = opts.allow_playground,
            .cors_origins = opts.cors_origins.items,
            .trust_proxy = opts.trust_proxy,
            .tcp_server = tcp_server,
        };
        return self;
    }

    pub fn deinit(self: *HttpMcpServer) void {
        self.requestStop();
        var tries: usize = 0;
        while (self.active_conns.load(.acquire) > 0 and tries < 200) : (tries += 1) {
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        self.tcp_server.deinit(self.io);
        self.gpa.free(self.bind_host);
        self.gpa.free(self.token);
        self.gpa.free(self.bearer_expected);
        self.gpa.destroy(self);
    }

    pub fn requestStop(self: *HttpMcpServer) void {
        if (self.stop_flag.swap(true, .acq_rel)) return;
        if (builtin.os.tag != .windows) {
            // On macOS, shutdown() on a listening socket does not always wake accept();
            // perform a brief self-connect to unblock accept() immediately.
            const wake_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
            if (wake_addr.connect(self.io, .{ .mode = .stream })) |s| {
                s.close(self.io);
            } else |_| {}
            _ = std.posix.system.shutdown(self.tcp_server.socket.handle, std.posix.SHUT.RDWR);
        }
    }

    pub fn serve(self: *HttpMcpServer) void {
        while (!self.stop_flag.load(.acquire)) {
            if (builtin.os.tag != .windows) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.tcp_server.socket.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 100) catch |err| switch (err) {
                    else => {
                        if (self.stop_flag.load(.acquire)) break;
                        continue;
                    },
                };
                if (ready == 0) continue;
                if (self.stop_flag.load(.acquire)) break;
            }
            const stream = self.tcp_server.accept(self.io) catch {
                if (self.stop_flag.load(.acquire)) break;
                self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                continue;
            };
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            const ctx = self.gpa.create(ConnCtx) catch {
                stream.close(self.io);
                continue;
            };
            ctx.* = .{ .server = self, .stream = stream };
            _ = self.active_conns.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, handleConnThread, .{ctx}) catch {
                _ = self.active_conns.fetchSub(1, .acq_rel);
                stream.close(self.io);
                self.gpa.destroy(ctx);
                continue;
            };
            thread.detach();
        }
    }

    const ConnCtx = struct {
        server: *HttpMcpServer,
        stream: std.Io.net.Stream,
    };

    fn handleConnThread(ctx: *ConnCtx) void {
        const self = ctx.server;
        const stream = ctx.stream;
        self.gpa.destroy(ctx);
        defer {
            gracefulClose(stream.socket.handle);
            stream.close(self.io);
            _ = self.active_conns.fetchSub(1, .acq_rel);
        }
        self.handleConnection(stream);
    }

    fn handleConnection(self: *HttpMcpServer, stream: std.Io.net.Stream) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const req = readHttpRequest(a, stream) catch |err| {
            switch (err) {
                error.RequestTooLarge => sendHttpResponse(a, self.io, stream, 413, "application/json", "{\"error\":\"Request too large\"}", null, null),
                error.BadRequest => sendHttpResponse(a, self.io, stream, 400, "application/json", "{\"error\":\"Bad request\"}", null, null),
                else => {},
            }
            return;
        };

        // Host header check (DNS rebinding defense).
        if (!self.isAllowedHost(a, req.host)) {
            sendHttpResponse(a, self.io, stream, 403, "application/json", "{\"error\":\"Invalid Host header\"}", null, null);
            return;
        }

        const cors_origin: ?[]const u8 = if (req.origin) |orig| blk: {
            if (isAllowedCorsOrigin(orig, self.allow_playground, self.cors_origins)) break :blk orig;
            break :blk null;
        } else null;

        // CORS preflight for /mcp and /health.
        if (std.mem.eql(u8, req.method, "OPTIONS")) {
            if (cors_origin == null) {
                sendHttpResponse(a, self.io, stream, 403, "application/json", "{\"error\":\"Origin not allowed. Pass --allow-playground or --cors-origin <origin>.\"}", null, null);
                return;
            }
            sendPreflightResponse(a, self.io, stream, cors_origin.?);
            return;
        }

        // If browser sent an Origin header, require it to be on the allowlist.
        if (req.origin != null and cors_origin == null) {
            sendHttpResponse(a, self.io, stream, 403, "application/json", "{\"error\":\"Origin not allowed. Pass --allow-playground or --cors-origin <origin>.\"}", null, null);
            return;
        }

        if (std.mem.eql(u8, req.method, "GET") and std.mem.eql(u8, req.path, "/health")) {
            const health = std.fmt.allocPrint(a, "{{\"ok\":true,\"server\":\"zpi-mcp\",\"version\":\"{s}\",\"tools\":{d}}}", .{ zpi.VERSION, self.mcp.enabled_tools.len }) catch return;
            sendHttpResponse(a, self.io, stream, 200, "application/json", health, cors_origin, null);
            return;
        }

        if (!std.mem.eql(u8, req.path, "/mcp")) {
            sendHttpResponse(a, self.io, stream, 404, "application/json", "{\"error\":\"Not found. Use POST /mcp.\"}", cors_origin, null);
            return;
        }

        // Mandatory constant-time Bearer token check on /mcp.
        if (req.authorization == null or !constantTimeEql(req.authorization.?, self.bearer_expected)) {
            sendHttpResponse(a, self.io, stream, 401, "application/json", "{\"error\":\"Unauthorized: missing or invalid Bearer token\"}", cors_origin, null);
            return;
        }

        if (std.mem.eql(u8, req.method, "DELETE")) {
            sendHttpResponse(a, self.io, stream, 204, "application/json", "", cors_origin, null);
            return;
        }

        if (!std.mem.eql(u8, req.method, "POST")) {
            sendHttpResponse(a, self.io, stream, 405, "application/json", "{\"error\":\"Method not allowed. Use POST /mcp.\"}", cors_origin, null);
            return;
        }

        if (req.content_type == null or !isJsonContentType(req.content_type.?)) {
            sendHttpResponse(a, self.io, stream, 415, "application/json", "{\"error\":\"Content-Type must be application/json\"}", cors_origin, null);
            return;
        }

        const outcome = self.mcp.handleMessage(a, req.body) catch {
            sendHttpResponse(a, self.io, stream, 500, "application/json", "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}", cors_origin, null);
            return;
        };

        if (outcome.response_json) |resp_json| {
            const sid_hdr: ?[]const u8 = if (outcome.is_initialize) &self.session_id else req.mcp_session_id;
            sendHttpResponse(a, self.io, stream, 200, "application/json", resp_json, cors_origin, sid_hdr);
        } else {
            sendHttpResponse(a, self.io, stream, 202, "application/json", "", cors_origin, req.mcp_session_id);
        }
    }

    fn isAllowedHost(self: *const HttpMcpServer, a: std.mem.Allocator, host_opt: ?[]const u8) bool {
        const host = host_opt orelse return false;
        if (self.trust_proxy) return host.len > 0;
        const h1 = std.fmt.allocPrint(a, "127.0.0.1:{d}", .{self.port}) catch return false;
        if (std.mem.eql(u8, host, h1)) return true;
        const h2 = std.fmt.allocPrint(a, "localhost:{d}", .{self.port}) catch return false;
        if (std.mem.eql(u8, host, h2)) return true;
        const h3 = std.fmt.allocPrint(a, "[::1]:{d}", .{self.port}) catch return false;
        if (std.mem.eql(u8, host, h3)) return true;
        const h4 = std.fmt.allocPrint(a, "{s}:{d}", .{ self.bind_host, self.port }) catch return false;
        if (std.mem.eql(u8, host, h4)) return true;
        return false;
    }
};

var global_http_server: std.atomic.Value(?*HttpMcpServer) = .init(null);

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (global_http_server.load(.acquire)) |srv| {
        srv.requestStop();
    }
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return;
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    const ign = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ign, null);
}

pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    stdout_writer: *std.Io.Writer,
) !void {
    var opts = try parseServeArgs(gpa, env, args);
    defer opts.deinit(gpa);

    if (opts.show_help) {
        try stdout_writer.writeAll(help_text);
        return;
    }

    var mcp = try McpServer.init(gpa, io, launch_cwd, env, opts);
    defer mcp.deinit();

    switch (opts.transport) {
        .stdio => {
            try runStdio(&mcp);
        },
        .http => {
            if (builtin.os.tag == .windows) return error.UnsupportedPlatform;
            const http_srv = try HttpMcpServer.init(gpa, io, &mcp, opts);
            defer {
                global_http_server.store(null, .release);
                http_srv.deinit();
            }
            global_http_server.store(http_srv, .release);
            installSignalHandlers();

            try stdout_writer.print(
                "Zpi MCP Server (Streamable HTTP {s})\n" ++
                    "Endpoint     http://{s}:{d}/mcp\n" ++
                    "Bearer token {s}\n" ++
                    "Workspace    {s}\n" ++
                    "Sandbox      {s}\n" ++
                    "Tools ({d})   ",
                .{
                    protocol_version,
                    http_srv.bind_host,
                    http_srv.port,
                    http_srv.token,
                    mcp.workspace,
                    if (mcp.read_only) "read-only" else mcp.sandbox_mode.name(),
                    mcp.enabled_tools.len,
                },
            );
            for (mcp.enabled_tools, 0..) |t, idx| {
                if (idx > 0) try stdout_writer.writeAll(", ");
                try stdout_writer.writeAll(t.definition.name);
            }
            try stdout_writer.writeByte('\n');
            if (opts.allow_playground) {
                try stdout_writer.writeAll("CORS         https://zpi.yuchu.me + localhost (Playground ready)\n");
            } else if (opts.cors_origins.items.len > 0) {
                try stdout_writer.writeAll("CORS         ");
                for (opts.cors_origins.items, 0..) |orig, idx| {
                    if (idx > 0) try stdout_writer.writeAll(", ");
                    try stdout_writer.writeAll(orig);
                }
                try stdout_writer.writeByte('\n');
            } else {
                try stdout_writer.writeAll("CORS         disabled (add --allow-playground for browser Playground)\n");
            }
            try stdout_writer.flush();

            http_srv.serve();
        },
    }
}

// ---------------------------------------------------------------------------
// Minimal HTTP/1.1 Parser & Writer Helpers
// ---------------------------------------------------------------------------

const HttpRequest = struct {
    method: []const u8,
    path: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    mcp_session_id: ?[]const u8 = null,
    body: []const u8 = "",
};

fn parseBindAddress(host: []const u8, port: u16) !std.Io.net.IpAddress {
    if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1")) {
        return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    }
    if (std.mem.eql(u8, host, "0.0.0.0")) {
        return .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = port } };
    }
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) {
        return .{ .ip6 = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = port } };
    }
    return std.Io.net.IpAddress.parseIp4(host, port);
}

fn readFromStream(stream: std.Io.net.Stream, buf: []u8) !usize {
    if (builtin.os.tag == .windows) return error.UnsupportedPlatform;
    while (true) {
        const rc = std.posix.system.read(stream.socket.handle, buf.ptr, buf.len);
        if (rc >= 0) return @intCast(rc);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        return error.ConnectionReset;
    }
}

fn readHttpRequest(a: std.mem.Allocator, stream: std.Io.net.Stream) !HttpRequest {
    var raw: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    var header_end: ?usize = null;

    while (header_end == null) {
        const n = try readFromStream(stream, &tmp);
        if (n == 0) return error.ConnectionClosed;
        if (raw.items.len + n > max_http_header_bytes + max_http_body_bytes) return error.RequestTooLarge;
        try raw.appendSlice(a, tmp[0..n]);
        if (std.mem.indexOf(u8, raw.items, "\r\n\r\n")) |idx| {
            header_end = idx;
            break;
        }
        if (raw.items.len > max_http_header_bytes) return error.RequestTooLarge;
    }

    const hend = header_end.?;
    const header_block = raw.items[0..hend];
    var lines = std.mem.splitSequence(u8, header_block, "\r\n");
    const req_line = lines.next() orelse return error.BadRequest;

    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const raw_target = parts.next() orelse return error.BadRequest;
    const version = parts.next() orelse return error.BadRequest;
    if (!std.mem.startsWith(u8, version, "HTTP/1.")) return error.BadRequest;
    const path = if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;

    var req: HttpRequest = .{ .method = method, .path = path };
    var content_length: usize = 0;

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            req.host = val;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            req.origin = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            req.content_type = val;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            req.authorization = val;
        } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
            req.mcp_session_id = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.BadRequest;
            if (content_length > max_http_body_bytes) return error.RequestTooLarge;
        }
    }

    const body_start = hend + 4;
    while (raw.items.len - body_start < content_length) {
        const remaining = content_length - (raw.items.len - body_start);
        const want = @min(remaining, tmp.len);
        const n = try readFromStream(stream, tmp[0..want]);
        if (n == 0) return error.BadRequest;
        try raw.appendSlice(a, tmp[0..n]);
    }
    req.body = raw.items[body_start .. body_start + content_length];
    return req;
}

fn isJsonContentType(ct: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const base = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(base, "application/json");
}

fn statusText(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        else => "Internal Server Error",
    };
}

fn sendPreflightResponse(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, origin: []const u8) void {
    const resp = std.fmt.allocPrint(
        a,
        "HTTP/1.1 204 No Content\r\n" ++
            "Access-Control-Allow-Origin: {s}\r\n" ++
            "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n" ++
            "Access-Control-Allow-Headers: Content-Type, Authorization, Accept, Mcp-Session-Id, MCP-Protocol-Version\r\n" ++
            "Access-Control-Expose-Headers: Mcp-Session-Id\r\n" ++
            "Access-Control-Allow-Private-Network: true\r\n" ++
            "Access-Control-Max-Age: 600\r\n" ++
            "Vary: Origin\r\n" ++
            "Cache-Control: no-store\r\n" ++
            "Connection: close\r\n" ++
            "Content-Length: 0\r\n\r\n",
        .{origin},
    ) catch return;
    writeAllStream(io, stream, resp);
}

fn sendHttpResponse(
    a: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    code: u16,
    content_type: []const u8,
    body: []const u8,
    cors_origin: ?[]const u8,
    session_id: ?[]const u8,
) void {
    var buf = std.Io.Writer.Allocating.init(a);
    defer buf.deinit();
    const w = &buf.writer;
    w.print("HTTP/1.1 {d} {s}\r\n", .{ code, statusText(code) }) catch return;
    w.writeAll("Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n") catch return;
    if (cors_origin) |orig| {
        w.print("Access-Control-Allow-Origin: {s}\r\nAccess-Control-Expose-Headers: Mcp-Session-Id\r\nAccess-Control-Allow-Private-Network: true\r\nVary: Origin\r\n", .{orig}) catch return;
    }
    if (session_id) |sid| {
        if (sid.len > 0 and std.mem.indexOfAny(u8, sid, "\r\n") == null) {
            w.print("Mcp-Session-Id: {s}\r\n", .{sid}) catch return;
        }
    }
    if (code != 204 and code != 202) {
        w.print("Content-Type: {s}\r\n", .{content_type}) catch return;
    }
    w.print("Content-Length: {d}\r\n\r\n", .{body.len}) catch return;
    w.writeAll(body) catch return;
    writeAllStream(io, stream, buf.written());
}

fn writeAllStream(io: std.Io, stream: std.Io.net.Stream, data: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    writer.interface.writeAll(data) catch return;
    writer.interface.flush() catch {};
}

fn gracefulClose(fd: std.posix.fd_t) void {
    if (builtin.os.tag == .windows) return;
    _ = std.posix.system.shutdown(fd, std.posix.SHUT.WR);
    var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (std.posix.poll(&pfd, 30) catch 0 > 0) {
        var drain: [512]u8 = undefined;
        _ = std.posix.system.read(fd, &drain, drain.len);
    }
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= (x ^ y);
    return diff == 0;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "mcp_server JSON-RPC initialize, tools/list, tools/call, and workspace isolation" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "line1\nsecret-token-42\nline3\n" });

    const ws_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(ws_path);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    var srv = try McpServer.init(a, io, ".", &env, .{
        .workspace = ws_path,
        .read_only = true,
    });
    defer srv.deinit();

    // 1. initialize
    const init_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1.0\"}}}");
    defer if (init_out.response_json) |r| a.free(r);
    try std.testing.expect(init_out.is_initialize);
    try std.testing.expect(std.mem.indexOf(u8, init_out.response_json.?, "\"protocolVersion\":\"2025-11-25\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_out.response_json.?, "\"name\":\"zpi\"") != null);

    // 2. notification returns no frame
    const notif_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expect(notif_out.response_json == null);

    // 3. tools/list excludes write/edit/bash in read-only mode
    const list_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    defer if (list_out.response_json) |r| a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, list_out.response_json.?, "\"name\":\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out.response_json.?, "\"name\":\"ls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out.response_json.?, "\"name\":\"bash\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, list_out.response_json.?, "\"name\":\"write\"") == null);

    // 4. tools/call read inside workspace succeeds
    const read_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"hello.txt\"}}}");
    defer if (read_out.response_json) |r| a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, read_out.response_json.?, "secret-token-42") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_out.response_json.?, "\"isError\":false") != null);

    // 5. tools/call read outside workspace is blocked
    const escape_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"../../../build.zig\"}}}");
    defer if (escape_out.response_json) |r| a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, escape_out.response_json.?, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, escape_out.response_json.?, "outside the authorized workspace") != null);
}

test "mcp_server Streamable HTTP auth, CORS preflight, and live tool call" {
    if (builtin.os.tag == .windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "note.md", .data = "hello-over-http-mcp\n" });

    const ws_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(ws_path);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    var mcp = try McpServer.init(a, io, ".", &env, .{
        .workspace = ws_path,
        .read_only = true,
    });
    defer mcp.deinit();

    const http_srv = try HttpMcpServer.init(a, io, &mcp, .{
        .transport = .http,
        .host = "127.0.0.1",
        .port = 0,
        .token = "test-secret-token-1234",
        .allow_playground = true,
    });
    defer http_srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{http_srv});
    defer {
        http_srv.requestStop();
        srv_thread.join();
    }

    // 1. OPTIONS preflight from https://zpi.yuchu.me succeeds with PNA header
    const preflight_req = try std.fmt.allocPrint(
        a,
        "OPTIONS /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpi.yuchu.me\r\nAccess-Control-Request-Method: POST\r\n\r\n",
        .{http_srv.port},
    );
    defer a.free(preflight_req);
    const preflight_resp = try sendRawLoopback(a, io, http_srv.port, preflight_req);
    defer a.free(preflight_resp);
    try std.testing.expect(std.mem.startsWith(u8, preflight_resp, "HTTP/1.1 204 "));
    try std.testing.expect(std.mem.indexOf(u8, preflight_resp, "Access-Control-Allow-Origin: https://zpi.yuchu.me") != null);
    try std.testing.expect(std.mem.indexOf(u8, preflight_resp, "Access-Control-Allow-Private-Network: true") != null);

    // 2. Unauthorized POST fails with 401
    const unauth_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const unauth_req = try std.fmt.allocPrint(
        a,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpi.yuchu.me\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ http_srv.port, unauth_body.len, unauth_body },
    );
    defer a.free(unauth_req);
    const unauth_resp = try sendRawLoopback(a, io, http_srv.port, unauth_req);
    defer a.free(unauth_resp);
    try std.testing.expect(std.mem.startsWith(u8, unauth_resp, "HTTP/1.1 401 "));

    // 3. Authenticated initialize + tools/call read returns file content and Mcp-Session-Id
    const call_body = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"note.md\"}}}";
    const call_req = try std.fmt.allocPrint(
        a,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpi.yuchu.me\r\nAuthorization: Bearer test-secret-token-1234\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ http_srv.port, call_body.len, call_body },
    );
    defer a.free(call_req);
    const call_resp = try sendRawLoopback(a, io, http_srv.port, call_req);
    defer a.free(call_resp);
    try std.testing.expect(std.mem.startsWith(u8, call_resp, "HTTP/1.1 200 "));
    try std.testing.expect(std.mem.indexOf(u8, call_resp, "hello-over-http-mcp") != null);
}

fn sendRawLoopback(a: std.mem.Allocator, io: std.Io, port: u16, payload: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    writeAllStream(io, stream, payload);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [2048]u8 = undefined;
    while (true) {
        const n = readFromStream(stream, &buf) catch break;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}
