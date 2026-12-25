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
const oauth_mod = @import("mcp_oauth.zig");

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
    \\  --allow-playground       Allow CORS from https://zpiagent.com and localhost dev origins
    \\  --cors-origin ORIGIN     Allow an explicit browser Origin (repeatable)
    \\  --trust-proxy            Accept reverse-proxy / tunnel Host headers (still requires Bearer token)
    \\  --oauth                  Enable built-in single-user OAuth 2.1 (PKCE + DCR) for Gemini/Claude/ChatGPT
    \\  --public-url URL         Explicit public HTTPS origin for OAuth metadata (default: auto from Host)
    \\  --oauth-state PATH       OAuth client/token hash persistence file (default: ~/.zpi/mcp-oauth.json)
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
    oauth: bool = false,
    public_url: ?[]const u8 = null,
    oauth_state_path: ?[]const u8 = null,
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
        } else if (std.mem.eql(u8, arg, "--oauth")) {
            opts.oauth = true;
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
        } else if (try takeOption(args, &i, "--public-url")) |v| {
            if (!isValidOrigin(v)) return error.InvalidMcpArguments;
            opts.public_url = std.mem.trimEnd(u8, v, "/");
        } else if (try takeOption(args, &i, "--oauth-state")) |v| {
            if (v.len == 0) return error.InvalidMcpArguments;
            opts.oauth_state_path = v;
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
    if (std.mem.eql(u8, origin, "https://zpiagent.com")) return true;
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
            try writeToolAnnotations(&jw, t.definition.name);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    fn writeToolAnnotations(jw: *std.json.Stringify, name: []const u8) !void {
        const ToolHints = struct {
            title: []const u8,
            read_only: bool,
            destructive: bool,
            idempotent: bool,
            open_world: bool,
        };
        const hints: ToolHints = if (std.mem.eql(u8, name, "read"))
            .{ .title = "Read File", .read_only = true, .destructive = false, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "write"))
            .{ .title = "Write File", .read_only = false, .destructive = true, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "edit"))
            .{ .title = "Edit File", .read_only = false, .destructive = false, .idempotent = false, .open_world = false }
        else if (std.mem.eql(u8, name, "bash"))
            .{ .title = "Run Shell Command", .read_only = false, .destructive = true, .idempotent = false, .open_world = true }
        else if (std.mem.eql(u8, name, "grep"))
            .{ .title = "Search File Contents", .read_only = true, .destructive = false, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "find"))
            .{ .title = "Find Files", .read_only = true, .destructive = false, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "ls"))
            .{ .title = "List Directory", .read_only = true, .destructive = false, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "web_fetch"))
            .{ .title = "Fetch Web Page", .read_only = true, .destructive = false, .idempotent = true, .open_world = true }
        else if (std.mem.eql(u8, name, "get_content"))
            .{ .title = "Read Cached Web Content", .read_only = true, .destructive = false, .idempotent = true, .open_world = false }
        else if (std.mem.eql(u8, name, "web_search"))
            .{ .title = "Search Web", .read_only = true, .destructive = false, .idempotent = true, .open_world = true }
        else
            return;

        try jw.objectField("annotations");
        try jw.beginObject();
        try jw.objectField("title");
        try jw.write(hints.title);
        try jw.objectField("readOnlyHint");
        try jw.write(hints.read_only);
        try jw.objectField("destructiveHint");
        try jw.write(hints.destructive);
        try jw.objectField("idempotentHint");
        try jw.write(hints.idempotent);
        try jw.objectField("openWorldHint");
        try jw.write(hints.open_world);
        try jw.endObject();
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
    public_url: ?[]u8 = null,
    oauth: ?oauth_mod.OAuthStore = null,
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

        const public_url = if (opts.public_url) |u| try gpa.dupe(u8, u) else null;
        errdefer if (public_url) |u| gpa.free(u);

        var oauth_store: ?oauth_mod.OAuthStore = null;
        if (opts.oauth) {
            oauth_store = try oauth_mod.OAuthStore.init(gpa, io, opts.oauth_state_path);
        }
        errdefer if (oauth_store) |*o| o.deinit();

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
            .public_url = public_url,
            .oauth = oauth_store,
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
        if (self.oauth) |*o| o.deinit();
        if (self.public_url) |u| self.gpa.free(u);
        self.gpa.free(self.bind_host);
        self.gpa.free(self.token);
        self.gpa.free(self.bearer_expected);
        self.gpa.destroy(self);
    }

    pub fn requestStop(self: *HttpMcpServer) void {
        if (self.stop_flag.swap(true, .acq_rel)) return;
        // Perform a brief loopback self-connect so accept() unblocks immediately
        // on macOS and Windows.
        const wake_addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = self.port } };
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |s| {
            s.close(self.io);
        } else |_| {}
        if (comptime builtin.os.tag != .windows) {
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

        const req = readHttpRequest(a, self.io, stream) catch |err| {
            if (self.oauth != null) {
                std.log.warn("zpi-mcp readHttpRequest failed: {s}", .{@errorName(err)});
            }
            switch (err) {
                error.UnsupportedEncoding => sendHttpResponse(a, self.io, stream, 415, "application/json", "{\"error\":\"Unsupported encoding\"}", null, null),
                error.RequestTooLarge => sendHttpResponse(a, self.io, stream, 413, "application/json", "{\"error\":\"Request too large\"}", null, null),
                error.BadRequest => sendHttpResponse(a, self.io, stream, 400, "application/json", "{\"error\":\"Bad request\"}", null, null),
                else => {},
            }
            return;
        };

        if (self.oauth != null) {
            std.log.info("zpi-mcp {s} {s} host={s} body={d}", .{ req.method, req.path, req.host orelse "-", req.body.len });
        }

        // Host header check (DNS rebinding defense).
        if (!self.isAllowedHost(a, req.host)) {
            sendHttpResponse(a, self.io, stream, 403, "application/json", "{\"error\":\"Invalid Host header\"}", null, null);
            return;
        }

        // OAuth 2.1 + PKCE + DCR endpoints (when --oauth is enabled).
        if (self.oauth != null and isOAuthPath(req.path)) {
            self.handleOAuthRequest(a, stream, req);
            return;
        }

        const cors_origin: ?[]const u8 = if (req.origin) |orig| blk: {
            if (isAllowedCorsOrigin(orig, self.allow_playground, self.cors_origins)) break :blk orig;
            if (self.oauth != null and std.mem.eql(u8, req.path, "/mcp") and isValidOrigin(orig)) break :blk orig;
            break :blk null;
        } else null;

        // CORS preflight for /mcp and /health.
        if (std.mem.eql(u8, req.method, "OPTIONS")) {
            if (cors_origin == null) {
                if (self.oauth != null and std.mem.eql(u8, req.path, "/mcp")) {
                    sendOAuthPreflight(a, self.io, stream);
                    return;
                }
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
            const health = std.fmt.allocPrint(a, "{{\"ok\":true,\"server\":\"zpi-mcp\",\"version\":\"{s}\",\"tools\":{d},\"oauth\":{}}}", .{ zpi.VERSION, self.mcp.enabled_tools.len, self.oauth != null }) catch return;
            sendHttpResponse(a, self.io, stream, 200, "application/json", health, cors_origin, null);
            return;
        }

        if (!std.mem.eql(u8, req.path, "/mcp")) {
            sendHttpResponse(a, self.io, stream, 404, "application/json", "{\"error\":\"Not found. Use POST /mcp.\"}", cors_origin, null);
            return;
        }

        // Mandatory constant-time Bearer token check on /mcp (static token OR OAuth 2.1 access_token).
        var authorized = false;
        if (req.authorization) |auth| {
            if (constantTimeEql(auth, self.bearer_expected)) {
                authorized = true;
            } else if (self.oauth) |*store| {
                if (std.mem.startsWith(u8, auth, "Bearer ")) {
                    const tok = std.mem.trim(u8, auth[7..], " \t");
                    if (store.verifyAccessToken(tok)) authorized = true;
                }
            }
        }
        if (!authorized) {
            if (self.oauth != null) {
                const origin = self.resolvePublicOrigin(a, req) catch return;
                const www_auth = std.fmt.allocPrint(a, "Bearer realm=\"zpi\", resource_metadata=\"{s}/.well-known/oauth-protected-resource\"", .{origin}) catch return;
                sendHttpResponseEx(a, self.io, stream, 401, "application/json", "{\"error\":\"Unauthorized: OAuth 2.1 Bearer token or static token required\"}", cors_origin orelse "*", null, www_auth, null);
            } else {
                sendHttpResponse(a, self.io, stream, 401, "application/json", "{\"error\":\"Unauthorized: missing or invalid Bearer token\"}", cors_origin, null);
            }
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

    fn resolvePublicOrigin(self: *const HttpMcpServer, a: std.mem.Allocator, req: HttpRequest) ![]u8 {
        if (self.public_url) |u| return a.dupe(u8, u);
        const host = req.host orelse return std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{self.port});
        const is_loopback = std.mem.startsWith(u8, host, "127.0.0.1") or
            std.mem.startsWith(u8, host, "localhost") or
            std.mem.startsWith(u8, host, "[::1]");
        const proto: []const u8 = if (req.forwarded_proto) |fp|
            (if (std.ascii.eqlIgnoreCase(fp, "https")) "https" else "http")
        else if (self.trust_proxy and !is_loopback)
            "https"
        else
            "http";
        return std.fmt.allocPrint(a, "{s}://{s}", .{ proto, host });
    }

    fn handleOAuthRequest(self: *HttpMcpServer, a: std.mem.Allocator, stream: std.Io.net.Stream, req: HttpRequest) void {
        const store = &(self.oauth orelse return);
        const origin = self.resolvePublicOrigin(a, req) catch return;

        if (std.mem.eql(u8, req.method, "OPTIONS")) {
            sendOAuthPreflight(a, self.io, stream);
            return;
        }

        // 1. RFC 9728 Protected Resource Metadata
        if (std.mem.eql(u8, req.path, "/.well-known/oauth-protected-resource") or
            std.mem.eql(u8, req.path, "/.well-known/oauth-protected-resource/mcp"))
        {
            if (!std.mem.eql(u8, req.method, "GET")) {
                sendHttpResponseEx(a, self.io, stream, 405, "application/json", "{\"error\":\"method_not_allowed\"}", "*", null, null, null);
                return;
            }
            const body = std.fmt.allocPrint(
                a,
                "{{\"resource\":\"{s}/mcp\",\"authorization_servers\":[\"{s}\"],\"bearer_methods_supported\":[\"header\"],\"scopes_supported\":[\"mcp\"]}}",
                .{ origin, origin },
            ) catch return;
            sendHttpResponseEx(a, self.io, stream, 200, "application/json", body, "*", null, null, null);
            return;
        }

        // 2. RFC 8414 Authorization Server Metadata (+ path-suffixed & OpenID discovery aliases)
        if (std.mem.eql(u8, req.path, "/.well-known/oauth-authorization-server") or
            std.mem.eql(u8, req.path, "/.well-known/oauth-authorization-server/mcp") or
            std.mem.eql(u8, req.path, "/.well-known/openid-configuration"))
        {
            if (!std.mem.eql(u8, req.method, "GET")) {
                sendHttpResponseEx(a, self.io, stream, 405, "application/json", "{\"error\":\"method_not_allowed\"}", "*", null, null, null);
                return;
            }
            const body = std.fmt.allocPrint(
                a,
                "{{\"issuer\":\"{s}\",\"authorization_endpoint\":\"{s}/oauth/authorize\",\"token_endpoint\":\"{s}/oauth/token\",\"registration_endpoint\":\"{s}/oauth/register\",\"response_types_supported\":[\"code\"],\"response_modes_supported\":[\"query\"],\"grant_types_supported\":[\"authorization_code\",\"refresh_token\"],\"token_endpoint_auth_methods_supported\":[\"none\",\"client_secret_post\",\"client_secret_basic\"],\"code_challenge_methods_supported\":[\"S256\"],\"scopes_supported\":[\"mcp\"]}}",
                .{ origin, origin, origin, origin },
            ) catch return;
            sendHttpResponseEx(a, self.io, stream, 200, "application/json", body, "*", null, null, null);
            return;
        }

        // 3. RFC 7591 Dynamic Client Registration
        if (std.mem.eql(u8, req.path, "/oauth/register")) {
            if (!std.mem.eql(u8, req.method, "POST")) {
                sendHttpResponseEx(a, self.io, stream, 405, "application/json", "{\"error\":\"method_not_allowed\"}", "*", null, null, null);
                return;
            }
            const res = store.registerClientJson(a, req.body) catch |err| {
                std.log.warn("zpi-oauth DCR rejected ({s}, body_len={d})", .{ @errorName(err), req.body.len });
                const msg = switch (err) {
                    error.InvalidRedirectUris => "{\"error\":\"invalid_redirect_uri\",\"error_description\":\"redirect_uris must be valid HTTPS or loopback URLs\"}",
                    else => "{\"error\":\"invalid_client_metadata\",\"error_description\":\"Malformed client registration payload\"}",
                };
                sendHttpResponseEx(a, self.io, stream, 400, "application/json", msg, "*", null, null, null);
                return;
            };
            sendHttpResponseEx(a, self.io, stream, 201, "application/json", res.response_json, "*", null, null, null);
            return;
        }

        // 4. OAuth 2.1 Authorization Screen (GET / POST /oauth/authorize)
        if (std.mem.eql(u8, req.path, "/oauth/authorize")) {
            const sandbox_lbl = if (self.mcp.read_only) "read-only" else self.mcp.sandbox_mode.name();
            if (std.mem.eql(u8, req.method, "GET")) {
                var q = oauth_mod.parseQueryOrForm(a, req.query) catch {
                    const html = oauth_mod.renderErrorHtml(a, "BAD REQUEST", "Malformed query string.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                };
                const resp_type = q.get("response_type") orelse "";
                const client_id = q.get("client_id") orelse "";
                const redirect_uri = q.get("redirect_uri") orelse "";
                const scope = q.get("scope") orelse "mcp";
                const state = q.get("state") orelse "";
                const code_challenge = q.get("code_challenge") orelse "";
                const challenge_method = q.get("code_challenge_method") orelse "S256";

                if (!std.mem.eql(u8, resp_type, "code")) {
                    const html = oauth_mod.renderErrorHtml(a, "UNSUPPORTED RESPONSE TYPE", "Only response_type=code is supported.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                }
                if (code_challenge.len > 0 and !std.mem.eql(u8, challenge_method, "S256")) {
                    const html = oauth_mod.renderErrorHtml(a, "UNSUPPORTED PKCE METHOD", "Only PKCE code_challenge_method=S256 is supported.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                }
                const summary = (store.lookupClientForAuthorize(a, client_id, redirect_uri) catch null) orelse {
                    const html = oauth_mod.renderErrorHtml(a, "UNKNOWN CLIENT", "This OAuth client_id is not registered.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                };
                if (!summary.redirect_uri_valid) {
                    const html = oauth_mod.renderErrorHtml(a, "REDIRECT URI MISMATCH", "redirect_uri is not registered for this client.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                }
                const html = oauth_mod.renderAuthorizeHtml(a, .{
                    .client_id = summary.client_id,
                    .client_name = summary.client_name,
                    .redirect_uri = redirect_uri,
                    .scope = scope,
                    .state = state,
                    .code_challenge = code_challenge,
                    .workspace = self.mcp.workspace,
                    .sandbox_label = sandbox_lbl,
                }) catch return;
                sendHttpResponseEx(a, self.io, stream, 200, "text/html; charset=utf-8", html, null, null, null, null);
                return;
            }

            if (std.mem.eql(u8, req.method, "POST")) {
                var form = oauth_mod.parseQueryOrForm(a, req.body) catch {
                    const html = oauth_mod.renderErrorHtml(a, "BAD REQUEST", "Malformed form submission.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                };
                const client_id = form.get("client_id") orelse "";
                const redirect_uri = form.get("redirect_uri") orelse "";
                const scope = form.get("scope") orelse "mcp";
                const state = form.get("state") orelse "";
                const code_challenge = form.get("code_challenge") orelse "";
                const decision = form.get("decision") orelse "deny";
                const op_token = std.mem.trim(u8, form.get("operator_token") orelse "", " \t\r\n");

                const summary = (store.lookupClientForAuthorize(a, client_id, redirect_uri) catch null) orelse {
                    const html = oauth_mod.renderErrorHtml(a, "INVALID CLIENT", "Client or redirect_uri is invalid.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                };
                if (!summary.redirect_uri_valid) {
                    const html = oauth_mod.renderErrorHtml(a, "REDIRECT URI MISMATCH", "redirect_uri is not registered for this client.") catch return;
                    sendHttpResponseEx(a, self.io, stream, 400, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                }

                if (!std.mem.eql(u8, decision, "approve")) {
                    var loc = oauth_mod.appendQueryParam(a, redirect_uri, "error", "access_denied") catch return;
                    if (state.len > 0) loc = oauth_mod.appendQueryParam(a, loc, "state", state) catch return;
                    sendHttpResponseEx(a, self.io, stream, 302, "text/plain", "", null, null, null, loc);
                    return;
                }

                if (!constantTimeEql(op_token, self.token)) {
                    const html = oauth_mod.renderAuthorizeHtml(a, .{
                        .client_id = summary.client_id,
                        .client_name = summary.client_name,
                        .redirect_uri = redirect_uri,
                        .scope = scope,
                        .state = state,
                        .code_challenge = code_challenge,
                        .workspace = self.mcp.workspace,
                        .sandbox_label = sandbox_lbl,
                        .error_msg = "Invalid Bearer token — authorization denied.",
                    }) catch return;
                    sendHttpResponseEx(a, self.io, stream, 401, "text/html; charset=utf-8", html, null, null, null, null);
                    return;
                }

                const code = store.createCode(a, client_id, redirect_uri, code_challenge, scope) catch return;
                var loc = oauth_mod.appendQueryParam(a, redirect_uri, "code", code) catch return;
                if (state.len > 0) loc = oauth_mod.appendQueryParam(a, loc, "state", state) catch return;
                sendHttpResponseEx(a, self.io, stream, 302, "text/plain", "", null, null, null, loc);
                return;
            }

            sendHttpResponseEx(a, self.io, stream, 405, "text/plain", "Method Not Allowed", null, null, null, null);
            return;
        }

        // 5. OAuth 2.1 Token Endpoint (POST /oauth/token)
        if (std.mem.eql(u8, req.path, "/oauth/token")) {
            if (!std.mem.eql(u8, req.method, "POST")) {
                sendHttpResponseEx(a, self.io, stream, 405, "application/json", "{\"error\":\"method_not_allowed\"}", "*", null, null, null);
                return;
            }
            var params: std.StringHashMapUnmanaged([]u8) = .empty;
            if (req.content_type != null and isJsonContentType(req.content_type.?)) {
                const parsed = std.json.parseFromSlice(std.json.Value, a, req.body, .{}) catch {
                    sendHttpResponseEx(a, self.io, stream, 400, "application/json", "{\"error\":\"invalid_request\",\"error_description\":\"Malformed JSON body\"}", "*", null, null, null);
                    return;
                };
                if (parsed.value == .object) {
                    var it = parsed.value.object.iterator();
                    while (it.next()) |e| {
                        if (e.value_ptr.* == .string) {
                            params.put(a, e.key_ptr.*, a.dupe(u8, e.value_ptr.string) catch continue) catch {};
                        }
                    }
                }
            } else {
                params = oauth_mod.parseQueryOrForm(a, req.body) catch {
                    sendHttpResponseEx(a, self.io, stream, 400, "application/json", "{\"error\":\"invalid_request\",\"error_description\":\"Malformed form body\"}", "*", null, null, null);
                    return;
                };
            }

            const basic = oauth_mod.parseBasicAuth(a, req.authorization);
            const grant_type = params.get("grant_type") orelse "";
            const client_id = params.get("client_id") orelse (if (basic) |b| b.client_id else "");
            const client_secret: ?[]const u8 = params.get("client_secret") orelse (if (basic) |b| b.client_secret else null);

            if (std.mem.eql(u8, grant_type, "authorization_code")) {
                const res = store.exchangeCode(
                    a,
                    params.get("code") orelse "",
                    client_id,
                    client_secret,
                    params.get("redirect_uri") orelse "",
                    params.get("code_verifier") orelse "",
                ) catch {
                    sendHttpResponseEx(a, self.io, stream, 500, "application/json", "{\"error\":\"server_error\"}", "*", null, null, null);
                    return;
                };
                sendHttpResponseEx(a, self.io, stream, res.status, "application/json", res.response_json, "*", null, null, null);
                return;
            }

            if (std.mem.eql(u8, grant_type, "refresh_token")) {
                const res = store.refreshToken(
                    a,
                    params.get("refresh_token") orelse "",
                    if (client_id.len > 0) client_id else null,
                    client_secret,
                ) catch {
                    sendHttpResponseEx(a, self.io, stream, 500, "application/json", "{\"error\":\"server_error\"}", "*", null, null, null);
                    return;
                };
                sendHttpResponseEx(a, self.io, stream, res.status, "application/json", res.response_json, "*", null, null, null);
                return;
            }

            sendHttpResponseEx(a, self.io, stream, 400, "application/json", "{\"error\":\"unsupported_grant_type\",\"error_description\":\"Supported: authorization_code, refresh_token\"}", "*", null, null, null);
            return;
        }
    }
};

fn isOAuthPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/.well-known/oauth-protected-resource") or
        std.mem.eql(u8, path, "/.well-known/oauth-protected-resource/mcp") or
        std.mem.eql(u8, path, "/.well-known/oauth-authorization-server") or
        std.mem.eql(u8, path, "/.well-known/oauth-authorization-server/mcp") or
        std.mem.eql(u8, path, "/.well-known/openid-configuration") or
        std.mem.eql(u8, path, "/oauth/register") or
        std.mem.eql(u8, path, "/oauth/authorize") or
        std.mem.eql(u8, path, "/oauth/token");
}

var global_http_server: std.atomic.Value(?*HttpMcpServer) = .init(null);

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (global_http_server.load(.acquire)) |srv| {
        srv.requestStop();
    }
}

fn handleWinCtrl(_: u32) callconv(.winapi) i32 {
    if (global_http_server.load(.acquire)) |srv| {
        srv.requestStop();
    }
    return 1;
}

extern "kernel32" fn SetConsoleCtrlHandler(*const fn (u32) callconv(.winapi) i32, i32) callconv(.winapi) i32;

fn installSignalHandlers() void {
    if (comptime builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(handleWinCtrl, 1);
        return;
    }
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
            var default_oauth_path: ?[]u8 = null;
            defer if (default_oauth_path) |p| gpa.free(p);
            if (opts.oauth and opts.oauth_state_path == null) {
                if (@import("platform").env.homeDir(env)) |home| {
                    default_oauth_path = try std.fs.path.join(gpa, &.{ home, ".zpi", "mcp-oauth.json" });
                    opts.oauth_state_path = default_oauth_path;
                }
            }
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
                try stdout_writer.writeAll("CORS         https://zpiagent.com + localhost (Playground ready)\n");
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
            if (opts.oauth) {
                try stdout_writer.print("OAuth 2.1    enabled (PKCE + DCR; state={s})\n", .{opts.oauth_state_path orelse "in-memory"});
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
    query: []const u8 = "",
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    forwarded_proto: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    content_encoding: ?[]const u8 = null,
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

fn readFromStream(io: std.Io, stream: std.Io.net.Stream, buf: []u8) !usize {
    if (comptime builtin.os.tag == .windows) {
        var r = stream.reader(io, &.{});
        var vec = [_][]u8{buf};
        return r.interface.vtable.readVec(&r.interface, &vec) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return error.ConnectionReset,
        };
    }
    while (true) {
        const rc = std.posix.system.read(stream.socket.handle, buf.ptr, buf.len);
        if (rc >= 0) return @intCast(rc);
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        return error.ConnectionReset;
    }
}

fn readHttpRequest(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream) !HttpRequest {
    var raw: std.ArrayList(u8) = .empty;
    var tmp: [4096]u8 = undefined;
    var header_end: ?usize = null;

    while (header_end == null) {
        const n = try readFromStream(io, stream, &tmp);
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
    const q_idx = std.mem.indexOfScalar(u8, raw_target, '?');
    const path = if (q_idx) |q| raw_target[0..q] else raw_target;
    const query = if (q_idx) |q| raw_target[q + 1 ..] else "";

    var req: HttpRequest = .{ .method = method, .path = path, .query = query };
    var content_length: usize = 0;
    var is_chunked = false;
    var expect_continue = false;

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadRequest;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            req.host = val;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            req.origin = val;
        } else if (std.ascii.eqlIgnoreCase(name, "x-forwarded-proto")) {
            req.forwarded_proto = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            req.content_type = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-encoding")) {
            req.content_encoding = val;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            req.authorization = val;
        } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
            req.mcp_session_id = val;
        } else if (std.ascii.eqlIgnoreCase(name, "expect")) {
            if (std.ascii.eqlIgnoreCase(val, "100-continue")) expect_continue = true;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            var te_parts = std.mem.splitScalar(u8, val, ',');
            while (te_parts.next()) |p| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, p, " \t"), "chunked")) {
                    is_chunked = true;
                    break;
                }
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.BadRequest;
            if (content_length > max_http_body_bytes) return error.RequestTooLarge;
        }
    }

    const body_start = hend + 4;
    if (expect_continue and (is_chunked or raw.items.len - body_start < content_length)) {
        writeAllStream(io, stream, "HTTP/1.1 100 Continue\r\n\r\n");
    }
    var bb: std.ArrayList(u8) = .empty;
    try bb.appendSlice(a, raw.items[body_start..]);
    if (is_chunked) {
        const raw_body = try readChunkedBody(a, io, stream, &bb, 0);
        req.body = try decodeContentEncoding(a, req.content_encoding, raw_body);
        return req;
    }

    while (bb.items.len < content_length) {
        const remaining = content_length - bb.items.len;
        const want = @min(remaining, tmp.len);
        const n = try readFromStream(io, stream, tmp[0..want]);
        if (n == 0) return error.BadRequest;
        try bb.appendSlice(a, tmp[0..n]);
    }
    req.body = try decodeContentEncoding(a, req.content_encoding, bb.items[0..content_length]);
    return req;
}

fn readChunkedBody(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, raw: *std.ArrayList(u8), body_start: usize) ![]u8 {
    var decoded: std.ArrayList(u8) = .empty;
    var cursor: usize = body_start;
    var tmp: [4096]u8 = undefined;

    while (true) {
        // Ensure we have a full chunk-size line ending in CRLF.
        var line_end: ?usize = null;
        while (line_end == null) {
            if (std.mem.indexOfPos(u8, raw.items, cursor, "\r\n")) |idx| {
                line_end = idx;
                break;
            }
            const n = try readFromStream(io, stream, &tmp);
            if (n == 0) return error.BadRequest;
            if (raw.items.len + n > max_http_header_bytes + max_http_body_bytes) return error.RequestTooLarge;
            try raw.appendSlice(a, tmp[0..n]);
        }

        const size_line = raw.items[cursor..line_end.?];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const size_hex = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = std.fmt.parseInt(usize, size_hex, 16) catch return error.BadRequest;
        cursor = line_end.? + 2;

        if (chunk_len == 0) {
            // Read optional trailers until final CRLF (or already terminated).
            while (raw.items.len < cursor + 2) {
                const n = readFromStream(io, stream, &tmp) catch break;
                if (n == 0) break;
                try raw.appendSlice(a, tmp[0..n]);
            }
            break;
        }

        if (decoded.items.len + chunk_len > max_http_body_bytes) return error.RequestTooLarge;

        // Ensure chunk data + trailing CRLF are buffered.
        const need_end = cursor + chunk_len + 2;
        while (raw.items.len < need_end) {
            const n = try readFromStream(io, stream, &tmp);
            if (n == 0) return error.BadRequest;
            if (raw.items.len + n > max_http_header_bytes + max_http_body_bytes) return error.RequestTooLarge;
            try raw.appendSlice(a, tmp[0..n]);
        }
        if (raw.items[cursor + chunk_len] != '\r' or raw.items[cursor + chunk_len + 1] != '\n') {
            return error.BadRequest;
        }
        try decoded.appendSlice(a, raw.items[cursor .. cursor + chunk_len]);
        cursor = need_end;
    }

    return decoded.toOwnedSlice(a);
}
fn inflateBody(a: std.mem.Allocator, c: std.compress.flate.Container, data: []const u8) ![]u8 {
    var r: std.Io.Reader = .fixed(data);
    var wbuf: [std.compress.flate.max_window_len]u8 = undefined;
    var d = std.compress.flate.Decompress.init(&r, c, &wbuf);
    return d.reader.allocRemaining(a, .limited(max_http_body_bytes)) catch |e| switch (e) {
        error.StreamTooLong => return error.RequestTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadRequest,
    };
}
fn decodeContentEncoding(a: std.mem.Allocator, eo: ?[]const u8, b: []const u8) ![]const u8 {
    const e = std.mem.trim(u8, eo orelse return b, " \t");
    if (e.len == 0 or std.ascii.eqlIgnoreCase(e, "identity")) return b;
    if (std.ascii.eqlIgnoreCase(e, "gzip") or std.ascii.eqlIgnoreCase(e, "x-gzip")) return inflateBody(a, .gzip, b);
    if (std.ascii.eqlIgnoreCase(e, "deflate")) return inflateBody(a, .zlib, b) catch inflateBody(a, .raw, b);
    return error.UnsupportedEncoding;
}
fn isJsonContentType(ct: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const base = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(base, "application/json");
}

fn statusText(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        302 => "Found",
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

fn sendOAuthPreflight(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream) void {
    const resp =
        "HTTP/1.1 204 No Content\r\n" ++
        "Access-Control-Allow-Origin: *\r\n" ++
        "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n" ++
        "Access-Control-Allow-Headers: Content-Type, Authorization, Accept, Mcp-Session-Id, MCP-Protocol-Version\r\n" ++
        "Access-Control-Expose-Headers: WWW-Authenticate, Mcp-Session-Id\r\n" ++
        "Access-Control-Max-Age: 600\r\n" ++
        "Cache-Control: no-store\r\n" ++
        "Connection: close\r\n" ++
        "Content-Length: 0\r\n\r\n";
    _ = a;
    writeAllStream(io, stream, resp);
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
    sendHttpResponseEx(a, io, stream, code, content_type, body, cors_origin, session_id, null, null);
}

fn sendHttpResponseEx(
    a: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    code: u16,
    content_type: []const u8,
    body: []const u8,
    cors_origin: ?[]const u8,
    session_id: ?[]const u8,
    www_authenticate: ?[]const u8,
    location: ?[]const u8,
) void {
    var buf = std.Io.Writer.Allocating.init(a);
    defer buf.deinit();
    const w = &buf.writer;
    w.print("HTTP/1.1 {d} {s}\r\n", .{ code, statusText(code) }) catch return;
    w.writeAll("Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nConnection: close\r\n") catch return;
    if (cors_origin) |orig| {
        if (std.mem.eql(u8, orig, "*")) {
            w.writeAll("Access-Control-Allow-Origin: *\r\nAccess-Control-Expose-Headers: WWW-Authenticate, Mcp-Session-Id\r\n") catch return;
        } else {
            w.print("Access-Control-Allow-Origin: {s}\r\nAccess-Control-Expose-Headers: WWW-Authenticate, Mcp-Session-Id\r\nAccess-Control-Allow-Private-Network: true\r\nVary: Origin\r\n", .{orig}) catch return;
        }
    }
    if (www_authenticate) |wa| {
        if (std.mem.indexOfAny(u8, wa, "\r\n") == null) {
            w.print("WWW-Authenticate: {s}\r\n", .{wa}) catch return;
        }
    }
    if (location) |loc| {
        if (std.mem.indexOfAny(u8, loc, "\r\n") == null) {
            w.print("Location: {s}\r\n", .{loc}) catch return;
        }
    }
    if (session_id) |sid| {
        if (sid.len > 0 and std.mem.indexOfAny(u8, sid, "\r\n") == null) {
            w.print("Mcp-Session-Id: {s}\r\n", .{sid}) catch return;
        }
    }
    if (code != 204 and code != 202 and code != 302) {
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

comptime {
    _ = oauth_mod;
}

test "mcp_server JSON-RPC initialize, tools/list, tools/call, and workspace isolation" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "ws", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/hello.txt", .data = "line1\nsecret-token-42\nline3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "should-never-be-read\n" });

    const ws_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/ws", .{tmp.sub_path});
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
    const escape_out = try srv.handleMessage(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"../outside.txt\"}}}");
    defer if (escape_out.response_json) |r| a.free(r);
    try std.testing.expect(std.mem.indexOf(u8, escape_out.response_json.?, "\"isError\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, escape_out.response_json.?, "outside the authorized workspace") != null);
}

test "mcp_server Streamable HTTP auth, CORS preflight, and live tool call" {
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

    // 1. OPTIONS preflight from https://zpiagent.com succeeds with PNA header (and legacy https://zpi.yuchu.me remains allowed)
    try std.testing.expect(isAllowedCorsOrigin("https://zpiagent.com", true, &.{}));
    try std.testing.expect(isAllowedCorsOrigin("https://zpi.yuchu.me", true, &.{}));
    const preflight_req = try std.fmt.allocPrint(
        a,
        "OPTIONS /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpiagent.com\r\nAccess-Control-Request-Method: POST\r\n\r\n",
        .{http_srv.port},
    );
    defer a.free(preflight_req);
    const preflight_resp = try sendRawLoopback(a, io, http_srv.port, preflight_req);
    defer a.free(preflight_resp);
    try std.testing.expect(std.mem.startsWith(u8, preflight_resp, "HTTP/1.1 204 "));
    try std.testing.expect(std.mem.indexOf(u8, preflight_resp, "Access-Control-Allow-Origin: https://zpiagent.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, preflight_resp, "Access-Control-Allow-Private-Network: true") != null);

    // 2. Unauthorized POST fails with 401
    const unauth_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";
    const unauth_req = try std.fmt.allocPrint(
        a,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpiagent.com\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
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
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://zpiagent.com\r\nAuthorization: Bearer test-secret-token-1234\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ http_srv.port, call_body.len, call_body },
    );
    defer a.free(call_req);
    const call_resp = try sendRawLoopback(a, io, http_srv.port, call_req);
    defer a.free(call_resp);
    try std.testing.expect(std.mem.startsWith(u8, call_resp, "HTTP/1.1 200 "));
    try std.testing.expect(std.mem.indexOf(u8, call_resp, "hello-over-http-mcp") != null);
}

test "mcp_server HTTP OAuth 2.1 discovery, DCR, PKCE exchange, and /mcp call" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "oauth-note.txt", .data = "oauth-2.1-verified\n" });

    const ws_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(ws_path);
    const oauth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/oauth-state.json", .{tmp.sub_path});
    defer a.free(oauth_path);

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
        .token = "master-operator-token-999",
        .trust_proxy = true,
        .oauth = true,
        .oauth_state_path = oauth_path,
    });
    defer http_srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{http_srv});
    defer {
        http_srv.requestStop();
        srv_thread.join();
    }

    // 1. Unauthenticated /mcp returns 401 with WWW-Authenticate resource_metadata
    const unauth_req = "POST /mcp HTTP/1.1\r\nHost: demo.ts.net\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
    const unauth_resp = try sendRawLoopback(a, io, http_srv.port, unauth_req);
    defer a.free(unauth_resp);
    try std.testing.expect(std.mem.startsWith(u8, unauth_resp, "HTTP/1.1 401 "));
    try std.testing.expect(std.mem.indexOf(u8, unauth_resp, "resource_metadata=\"https://demo.ts.net/.well-known/oauth-protected-resource\"") != null);

    // 2. Protected resource & authorization server metadata
    const pr_resp = try sendRawLoopback(a, io, http_srv.port, "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: demo.ts.net\r\n\r\n");
    defer a.free(pr_resp);
    try std.testing.expect(std.mem.startsWith(u8, pr_resp, "HTTP/1.1 200 "));
    try std.testing.expect(std.mem.indexOf(u8, pr_resp, "\"resource\":\"https://demo.ts.net/mcp\"") != null);

    const as_resp = try sendRawLoopback(a, io, http_srv.port, "GET /.well-known/oauth-authorization-server HTTP/1.1\r\nHost: demo.ts.net\r\n\r\n");
    defer a.free(as_resp);
    try std.testing.expect(std.mem.startsWith(u8, as_resp, "HTTP/1.1 200 "));
    try std.testing.expect(std.mem.indexOf(u8, as_resp, "\"registration_endpoint\":\"https://demo.ts.net/oauth/register\"") != null);

    // 3. DCR registration via Transfer-Encoding: chunked (as forwarded by Tailscale Funnel / HTTP/2 proxies) -> 201 Created
    const dcr_part1 = "{\"client_name\":\"Gemini Smoke\",";
    const dcr_part2 = "\"redirect_uris\":[\"https://gemini.google.com/oauth/callback\"],\"token_endpoint_auth_method\":\"none\"}";
    const dcr_req = try std.fmt.allocPrint(
        a,
        "POST /oauth/register HTTP/1.1\r\nHost: demo.ts.net\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n{x}\r\n{s}\r\n0\r\n\r\n",
        .{ dcr_part1.len, dcr_part1, dcr_part2.len, dcr_part2 },
    );
    defer a.free(dcr_req);
    const dcr_resp = try sendRawLoopback(a, io, http_srv.port, dcr_req);
    defer a.free(dcr_resp);
    try std.testing.expect(std.mem.startsWith(u8, dcr_resp, "HTTP/1.1 201 "));
    const dcr_json_start = std.mem.indexOf(u8, dcr_resp, "\r\n\r\n").? + 4;
    const dcr_parsed = try std.json.parseFromSlice(std.json.Value, a, dcr_resp[dcr_json_start..], .{});
    defer dcr_parsed.deinit();
    const client_id = dcr_parsed.value.object.get("client_id").?.string;

    // 4. POST /oauth/authorize approves & redirects with code
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const challenge = oauth_mod.sha256Base64Url(verifier);
    const auth_form = try std.fmt.allocPrint(
        a,
        "client_id={s}&redirect_uri=https%3A%2F%2Fgemini.google.com%2Foauth%2Fcallback&scope=mcp&state=xyz&code_challenge={s}&operator_token=master-operator-token-999&decision=approve",
        .{ client_id, challenge },
    );
    defer a.free(auth_form);
    const auth_req = try std.fmt.allocPrint(
        a,
        "POST /oauth/authorize HTTP/1.1\r\nHost: demo.ts.net\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ auth_form.len, auth_form },
    );
    defer a.free(auth_req);
    const auth_resp = try sendRawLoopback(a, io, http_srv.port, auth_req);
    defer a.free(auth_resp);
    try std.testing.expect(std.mem.startsWith(u8, auth_resp, "HTTP/1.1 302 "));
    const code_pos = std.mem.indexOf(u8, auth_resp, "code=").? + 5;
    const code_end = std.mem.indexOfAnyPos(u8, auth_resp, code_pos, "&\r\n").?;
    const code = auth_resp[code_pos..code_end];

    // 5. POST /oauth/token exchanges code + PKCE verifier for access_token
    const tok_form = try std.fmt.allocPrint(
        a,
        "grant_type=authorization_code&code={s}&client_id={s}&redirect_uri=https%3A%2F%2Fgemini.google.com%2Foauth%2Fcallback&code_verifier={s}",
        .{ code, client_id, verifier },
    );
    defer a.free(tok_form);
    const tok_req = try std.fmt.allocPrint(
        a,
        "POST /oauth/token HTTP/1.1\r\nHost: demo.ts.net\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ tok_form.len, tok_form },
    );
    defer a.free(tok_req);
    const tok_resp = try sendRawLoopback(a, io, http_srv.port, tok_req);
    defer a.free(tok_resp);
    try std.testing.expect(std.mem.startsWith(u8, tok_resp, "HTTP/1.1 200 "));
    const tok_json_start = std.mem.indexOf(u8, tok_resp, "\r\n\r\n").? + 4;
    const tok_parsed = try std.json.parseFromSlice(std.json.Value, a, tok_resp[tok_json_start..], .{});
    defer tok_parsed.deinit();
    const access_tok = tok_parsed.value.object.get("access_token").?.string;

    // 6. Call /mcp using OAuth access_token
    const call_body = "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"path\":\"oauth-note.txt\"}}}";
    const call_req = try std.fmt.allocPrint(
        a,
        "POST /mcp HTTP/1.1\r\nHost: demo.ts.net\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ access_tok, call_body.len, call_body },
    );
    defer a.free(call_req);
    const call_resp = try sendRawLoopback(a, io, http_srv.port, call_req);
    defer a.free(call_resp);
    try std.testing.expect(std.mem.startsWith(u8, call_resp, "HTTP/1.1 200 "));
    try std.testing.expect(std.mem.indexOf(u8, call_resp, "oauth-2.1-verified") != null);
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
        const n = readFromStream(io, stream, &buf) catch break;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

test "decodeContentEncoding" {
    const a = std.testing.allocator;
    const g = [_]u8{ 31, 139, 8, 0, 87, 2, 39, 107, 2, 255, 171, 86, 202, 207, 86, 178, 42, 41, 42, 77, 173, 5, 0, 144, 95, 212, 167, 11, 0, 0, 0 };
    const z = [_]u8{ 120, 156, 171, 86, 202, 207, 86, 178, 42, 41, 42, 77, 173, 5, 0, 22, 227, 4, 17 };
    const dg = try decodeContentEncoding(a, "gzip", &g);
    defer a.free(dg);
    try std.testing.expectEqualStrings("{\"ok\":true}", dg);
    const dz = try decodeContentEncoding(a, "deflate", &z);
    defer a.free(dz);
    try std.testing.expectEqualStrings("{\"ok\":true}", dz);
    try std.testing.expectError(error.UnsupportedEncoding, decodeContentEncoding(a, "br", &g));
}
