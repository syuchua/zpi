//! MCP client supporting stdio, Streamable HTTP (2025-03-26 / 2025-11-25),
//! and Legacy HTTP+SSE (2024-11-05) transports.
//! One in-flight request at a time; bounded framing; SSRF validation on remote URLs.
const std = @import("std");
const child_process = @import("platform").process;
const model = @import("model");
const sse = @import("sse");
const http_headers = @import("http_headers");
const web_fetch = @import("web_fetch");
const build_version = @import("version");
const sandbox_mod = @import("sandbox");

const EmptyObject = struct {};

const max_line = 1024 * 1024;
const max_http_body = 4 * 1024 * 1024;
const max_inbound_frames = 128;
const max_depth = 64;
pub const max_pages: usize = 32;
const preferred_version = "2025-11-25";

pub const ProgressEvent = struct {
    token: []const u8,
    progress: f64,
    total: ?f64 = null,
    message: ?[]const u8 = null,
};

pub const ProgressSink = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, ProgressEvent) void,
};

pub const PagedReplies = struct {
    allocator: std.mem.Allocator,
    pages: []Reply,

    pub fn deinit(self: PagedReplies) void {
        for (self.pages) |page| page.deinit();
        self.allocator.free(self.pages);
    }
};

pub const TransportKind = enum {
    stdio,
    http,
    sse,

    pub fn label(self: TransportKind) []const u8 {
        return switch (self) {
            .stdio => "stdio",
            .http => "http",
            .sse => "sse",
        };
    }
};

pub const Config = struct {
    transport: TransportKind = .stdio,
    /// Used when `transport == .stdio`.
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "",
    extra_env: []const sandbox_mod.EnvEntry = &.{},
    /// Used when `transport == .http` or `.sse`.
    url: []const u8 = "",
    headers: []const std.http.Header = &.{},
    bearer_token: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    allow_loopback: bool = false,
    timeout_ms: u32 = 60_000,
    cancel: ?model.Cancel = null,
    sandbox: sandbox_mod.Config = .{},
};

pub const Reply = struct {
    parsed: std.json.Parsed(std.json.Value),

    pub fn result(self: Reply) std.json.Value {
        return self.parsed.value.object.get("result").?;
    }

    pub fn deinit(self: Reply) void {
        self.parsed.deinit();
    }
};

const OwnedHeader = struct {
    name: []u8,
    value: []u8,
};

const HttpState = struct {
    url: []u8,
    headers: []OwnedHeader,
    bearer_token: ?[]u8,
    environ: ?*const std.process.Environ.Map,
    allow_loopback: bool,
    session_id: ?[]u8 = null,
    connected: bool = true,

    fn deinit(self: *HttpState, a: std.mem.Allocator) void {
        a.free(self.url);
        for (self.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(self.headers);
        if (self.bearer_token) |t| a.free(t);
        if (self.session_id) |sid| a.free(sid);
        a.destroy(self);
    }
};

const SseState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []u8,
    headers: []OwnedHeader,
    bearer_token: ?[]u8,
    environ: ?*const std.process.Environ.Map,
    allow_loopback: bool,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    endpoint_url: ?[]u8 = null,
    messages: std.ArrayList([]u8) = .empty,
    closed: bool = false,
    failed: bool = false,
    unauthorized: bool = false,
    cancel_socket: model.CancelSocket = .{},
    thread: ?std.Thread = null,

    fn deinit(self: *SseState) void {
        self.stop();
        const a = self.allocator;
        a.free(self.url);
        for (self.headers) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(self.headers);
        if (self.bearer_token) |t| a.free(t);
        if (self.endpoint_url) |ep| a.free(ep);
        for (self.messages.items) |m| a.free(m);
        self.messages.deinit(a);
        a.destroy(self);
    }

    fn stop(self: *SseState) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.cancel_socket.abort(self.io);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn isClosed(self: *SseState) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.closed or self.failed;
    }

    fn pushEvent(self: *SseState, event_name: []const u8, data: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;

        if (std.mem.eql(u8, event_name, "endpoint")) {
            const trimmed = std.mem.trim(u8, data, " \t\r\n");
            if (trimmed.len > 0 and self.endpoint_url == null) {
                if (resolveEndpointUrl(self.allocator, self.io, self.url, trimmed, self.allow_loopback)) |resolved| {
                    self.endpoint_url = resolved;
                    self.cond.broadcast(self.io);
                } else |_| {
                    self.failed = true;
                    self.cond.broadcast(self.io);
                }
            }
            return;
        }

        if (event_name.len == 0 or std.mem.eql(u8, event_name, "message")) {
            const trimmed = std.mem.trim(u8, data, " \t\r\n");
            if (trimmed.len == 0 or trimmed.len >= max_line) return;
            if (self.messages.items.len >= max_inbound_frames) {
                self.failed = true;
                self.cond.broadcast(self.io);
                return;
            }
            const copy = self.allocator.dupe(u8, trimmed) catch {
                self.failed = true;
                self.cond.broadcast(self.io);
                return;
            };
            self.messages.append(self.allocator, copy) catch {
                self.allocator.free(copy);
                self.failed = true;
                self.cond.broadcast(self.io);
                return;
            };
            self.cond.broadcast(self.io);
        }
    }

    fn sseCallback(ctx: *anyopaque, event: sse.Event) anyerror!void {
        const self: *SseState = @ptrCast(@alignCast(ctx));
        self.pushEvent(event.event, event.data);
    }

    fn readerThread(self: *SseState) void {
        self.runReader() catch {};
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn runReader(self: *SseState) !void {
        const uri = std.Uri.parse(self.url) catch return error.InvalidMcpConfig;
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        var proxy_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer proxy_arena.deinit();
        if (self.environ) |env| client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

        var hdrs: std.ArrayList(std.http.Header) = .empty;
        defer hdrs.deinit(self.allocator);
        try hdrs.append(self.allocator, .{ .name = "accept", .value = "text/event-stream" });
        try hdrs.append(self.allocator, .{ .name = "cache-control", .value = "no-cache" });
        var auth_buf: ?[]u8 = null;
        defer if (auth_buf) |v| self.allocator.free(v);
        var has_auth = false;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) has_auth = true;
            try hdrs.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        if (!has_auth) {
            if (self.bearer_token) |tok| {
                auth_buf = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{tok});
                try hdrs.append(self.allocator, .{ .name = "authorization", .value = auth_buf.? });
            }
        }

        var req = client.request(.GET, uri, .{ .extra_headers = hdrs.items, .redirect_behavior = .unhandled }) catch return;
        defer req.deinit();
        if (req.connection) |conn| self.cancel_socket.set(self.io, conn.stream_writer.stream);
        defer self.cancel_socket.clear(self.io);
        req.sendBodiless() catch return;

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch return;
        if (response.head.status == .unauthorized) {
            self.mutex.lockUncancelable(self.io);
            self.unauthorized = true;
            self.failed = true;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
            return;
        }
        if (response.head.status != .ok) {
            self.mutex.lockUncancelable(self.io);
            self.failed = true;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
            return;
        }

        var parser = sse.Decoder.init(self.allocator, max_line);
        defer parser.deinit();
        const sink: sse.Sink = .{ .context = self, .emit = sseCallback };

        var transfer_buf: [8192]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);

        var chunk: [4096]u8 = undefined;
        while (!self.isClosed()) {
            const buffered = reader.buffered();
            if (buffered.len > 0) {
                parser.feed(buffered, sink) catch break;
                reader.toss(buffered.len);
                continue;
            }
            var vectors = [_][]u8{&chunk};
            const n = reader.readVec(&vectors) catch break;
            if (n > 0) parser.feed(chunk[0..n], sink) catch break;
        }
        parser.finish() catch {};
    }

    fn waitForEndpoint(self: *SseState, timeout_ms: u32, cancel: ?model.Cancel) ![]const u8 {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(timeout_ms));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.endpoint_url == null and !self.closed and !self.failed) {
            if (cancel) |c| if (c.isCanceled()) return error.Canceled;
            const now = std.Io.Clock.awake.now(self.io);
            const rem_ns = deadline.nanoseconds - now.nanoseconds;
            if (rem_ns <= 0) return error.McpTimeout;
            const step_ms: i64 = @intCast(@min(@divTrunc(rem_ns, std.time.ns_per_ms) + 1, 50));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(step_ms), .clock = .awake } }) catch {};
        }
        if (self.unauthorized) return error.McpUnauthorized;
        if (self.endpoint_url) |ep| return ep;
        return error.McpDisconnected;
    }

    fn popMessage(self: *SseState, timeout_ms: u32, cancel: ?model.Cancel) ![]u8 {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(timeout_ms));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.messages.items.len == 0 and !self.closed and !self.failed) {
            if (cancel) |c| if (c.isCanceled()) return error.Canceled;
            const now = std.Io.Clock.awake.now(self.io);
            const rem_ns = deadline.nanoseconds - now.nanoseconds;
            if (rem_ns <= 0) return error.McpTimeout;
            const step_ms: i64 = @intCast(@min(@divTrunc(rem_ns, std.time.ns_per_ms) + 1, 50));
            self.cond.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(step_ms), .clock = .awake } }) catch {};
        }
        if (self.messages.items.len > 0) {
            return self.messages.orderedRemove(0);
        }
        if (self.unauthorized) return error.McpUnauthorized;
        return error.McpDisconnected;
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    transport: TransportKind = .stdio,
    child: std.process.Child,
    http_state: ?*HttpState = null,
    sse_state: ?*SseState = null,
    timeout_ms: u32,
    pending: std.ArrayList(u8) = .empty,
    next_id: u32 = 1,
    ready: bool = false,
    has_tools: bool = false,
    has_resources: bool = false,
    has_prompts: bool = false,
    cancel: ?model.Cancel = null,
    active_progress_token: ?[]const u8 = null,
    active_progress_sink: ?ProgressSink = null,

    /// Starts an MCP client using stdio, Streamable HTTP, or Legacy SSE transport.
    pub fn start(a: std.mem.Allocator, io: std.Io, config: Config) !Client {
        if (config.timeout_ms == 0 or config.timeout_ms > 300_000) return error.InvalidMcpConfig;
        return switch (config.transport) {
            .stdio => startStdio(a, io, config),
            .http => startHttp(a, io, config),
            .sse => startSse(a, io, config),
        };
    }

    fn startStdio(a: std.mem.Allocator, io: std.Io, config: Config) !Client {
        if (config.cwd.len > 4096 or config.argv.len == 0 or config.argv.len > 128 or config.argv[0].len == 0 or
            !std.fs.path.isAbsolute(config.cwd) or std.mem.indexOfScalar(u8, config.cwd, 0) != null or
            !std.unicode.utf8ValidateSlice(config.cwd))
            return error.InvalidMcpConfig;
        for (config.argv) |arg| {
            if (arg.len > 16 * 1024 or std.mem.indexOfScalar(u8, arg, 0) != null or !std.unicode.utf8ValidateSlice(arg)) return error.InvalidMcpConfig;
        }
        var extra_reads: [2][]const u8 = undefined;
        var extra_read_count: usize = 0;
        for (config.argv[1..]) |arg| {
            if (extra_read_count >= extra_reads.len) break;
            if (std.fs.path.isAbsolute(arg)) {
                if (std.fs.path.dirname(arg)) |parent| {
                    if (!std.mem.eql(u8, parent, "/")) {
                        extra_reads[extra_read_count] = parent;
                        extra_read_count += 1;
                    }
                }
            }
        }
        const child = try sandbox_mod.spawn(a, io, config.sandbox, .{
            .argv = config.argv,
            .cwd = config.cwd,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .extra_read_paths = extra_reads[0..extra_read_count],
            .extra_env = config.extra_env,
        });
        return .{
            .allocator = a,
            .io = io,
            .transport = .stdio,
            .child = child,
            .timeout_ms = config.timeout_ms,
            .cancel = config.cancel,
        };
    }

    fn startHttp(a: std.mem.Allocator, io: std.Io, config: Config) !Client {
        try validateRemoteConfig(io, config);
        const state = try a.create(HttpState);
        errdefer a.destroy(state);
        state.* = .{
            .url = try a.dupe(u8, config.url),
            .headers = try dupeHeaders(a, config.headers),
            .bearer_token = if (config.bearer_token) |t| try a.dupe(u8, t) else null,
            .environ = config.environ,
            .allow_loopback = config.allow_loopback,
        };
        return .{
            .allocator = a,
            .io = io,
            .transport = .http,
            .child = emptyChild(),
            .http_state = state,
            .timeout_ms = config.timeout_ms,
            .cancel = config.cancel,
        };
    }

    fn startSse(a: std.mem.Allocator, io: std.Io, config: Config) !Client {
        try validateRemoteConfig(io, config);
        const state = try a.create(SseState);
        const dup_url = a.dupe(u8, config.url) catch |err| {
            a.destroy(state);
            return err;
        };
        const dup_headers = dupeHeaders(a, config.headers) catch |err| {
            a.free(dup_url);
            a.destroy(state);
            return err;
        };
        const dup_token = if (config.bearer_token) |t| a.dupe(u8, t) catch |err| {
            for (dup_headers) |h| {
                a.free(h.name);
                a.free(h.value);
            }
            a.free(dup_headers);
            a.free(dup_url);
            a.destroy(state);
            return err;
        } else null;
        state.* = .{
            .allocator = a,
            .io = io,
            .url = dup_url,
            .headers = dup_headers,
            .bearer_token = dup_token,
            .environ = config.environ,
            .allow_loopback = config.allow_loopback,
        };
        errdefer state.deinit();
        state.thread = try std.Thread.spawn(.{}, SseState.readerThread, .{state});
        _ = try state.waitForEndpoint(config.timeout_ms, config.cancel);
        return .{
            .allocator = a,
            .io = io,
            .transport = .sse,
            .child = emptyChild(),
            .sse_state = state,
            .timeout_ms = config.timeout_ms,
            .cancel = config.cancel,
        };
    }

    pub fn deinit(self: *Client) void {
        self.terminate();
        if (self.http_state) |hs| {
            hs.deinit(self.allocator);
            self.http_state = null;
        }
        if (self.sse_state) |ss| {
            ss.deinit();
            self.sse_state = null;
        }
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    fn terminate(self: *Client) void {
        switch (self.transport) {
            .stdio => {
                if (self.child.id) |pid| child_process.stopGroup(pid, .kill);
                self.child.kill(self.io);
            },
            .http => {
                if (self.http_state) |hs| {
                    if (hs.connected) {
                        if (hs.session_id) |sid| {
                            self.sendHttpDeleteBestEffort(hs, sid);
                        }
                        hs.connected = false;
                    }
                }
            },
            .sse => {
                if (self.sse_state) |ss| ss.stop();
            },
        }
        self.ready = false;
        self.has_tools = false;
        self.has_resources = false;
        self.has_prompts = false;
    }

    pub fn initialize(self: *Client) !void {
        if (self.ready) return error.McpAlreadyInitialized;
        errdefer self.terminate();
        const reply = (try self.exchange(self.next_id, .{
            .jsonrpc = "2.0",
            .id = self.next_id,
            .method = "initialize",
            .params = .{ .protocolVersion = preferred_version, .capabilities = EmptyObject{}, .clientInfo = .{ .name = "zpi", .version = build_version.VERSION } },
        })).?;
        self.next_id += 1;
        defer reply.deinit();
        const result = reply.result();
        const version = get(result, "protocolVersion");
        if (version != .string) return error.InvalidMcpHandshake;
        if (!supportedVersion(version.string)) return error.UnsupportedMcpVersion;
        const server = get(result, "serverInfo");
        const caps = get(result, "capabilities");
        if (get(server, "name") != .string or get(server, "version") != .string or caps != .object)
            return error.InvalidMcpHandshake;
        const tools = get(caps, "tools");
        if (tools != .null and tools != .object) return error.InvalidMcpHandshake;
        const resources = get(caps, "resources");
        if (resources != .null and resources != .object) return error.InvalidMcpHandshake;
        const prompts = get(caps, "prompts");
        if (prompts != .null and prompts != .object) return error.InvalidMcpHandshake;
        self.has_tools = tools == .object;
        self.has_resources = resources == .object;
        self.has_prompts = prompts == .object;
        _ = try self.exchange(null, .{ .jsonrpc = "2.0", .method = "notifications/initialized" });
        self.ready = true;
    }

    pub fn supportsTools(self: *const Client) bool {
        return self.has_tools;
    }

    pub fn supportsResources(self: *const Client) bool {
        return self.has_resources;
    }

    pub fn supportsPrompts(self: *const Client) bool {
        return self.has_prompts;
    }

    pub fn listTools(self: *Client) !Reply {
        return self.listToolsPage(null);
    }

    pub fn listToolsPage(self: *Client, cursor: ?[]const u8) !Reply {
        if (!self.has_tools) return error.McpToolsUnavailable;
        if (cursor) |c| return self.request("tools/list", .{ .cursor = c });
        return self.request("tools/list", EmptyObject{});
    }

    pub fn listToolsAll(self: *Client, allocator: std.mem.Allocator) !PagedReplies {
        if (!self.has_tools) return error.McpToolsUnavailable;
        return self.listPaginated(allocator, "tools/list");
    }

    pub fn listResources(self: *Client, cursor: ?[]const u8) !Reply {
        if (!self.has_resources) return error.McpResourcesUnavailable;
        if (cursor) |c| return self.request("resources/list", .{ .cursor = c });
        return self.request("resources/list", EmptyObject{});
    }

    pub fn listResourcesAll(self: *Client, allocator: std.mem.Allocator) !PagedReplies {
        if (!self.has_resources) return error.McpResourcesUnavailable;
        return self.listPaginated(allocator, "resources/list");
    }

    pub fn listResourceTemplates(self: *Client, cursor: ?[]const u8) !Reply {
        if (!self.has_resources) return error.McpResourcesUnavailable;
        if (cursor) |c| return self.request("resources/templates/list", .{ .cursor = c });
        return self.request("resources/templates/list", EmptyObject{});
    }

    pub fn listResourceTemplatesAll(self: *Client, allocator: std.mem.Allocator) !PagedReplies {
        if (!self.has_resources) return error.McpResourcesUnavailable;
        return self.listPaginated(allocator, "resources/templates/list");
    }

    pub fn readResource(self: *Client, uri: []const u8) !Reply {
        if (!self.ready) return error.McpNotReady;
        if (!self.has_resources) return error.McpResourcesUnavailable;
        if (uri.len == 0 or uri.len > 4096 or std.mem.indexOfAny(u8, uri, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(uri)) {
            return error.InvalidMcpResourceUri;
        }
        return self.request("resources/read", .{ .uri = uri });
    }

    pub fn listPrompts(self: *Client, cursor: ?[]const u8) !Reply {
        if (!self.has_prompts) return error.McpPromptsUnavailable;
        if (cursor) |c| return self.request("prompts/list", .{ .cursor = c });
        return self.request("prompts/list", EmptyObject{});
    }

    pub fn listPromptsAll(self: *Client, allocator: std.mem.Allocator) !PagedReplies {
        if (!self.has_prompts) return error.McpPromptsUnavailable;
        return self.listPaginated(allocator, "prompts/list");
    }

    pub fn getPrompt(self: *Client, name: []const u8, arguments: ?std.json.Value) !Reply {
        if (!self.ready) return error.McpNotReady;
        if (!self.has_prompts) return error.McpPromptsUnavailable;
        if (name.len == 0 or name.len > 128 or std.mem.indexOfAny(u8, name, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(name)) {
            return error.InvalidMcpPromptArguments;
        }
        if (arguments) |args_val| {
            if (args_val != .object) return error.InvalidMcpPromptArguments;
            return self.request("prompts/get", .{ .name = name, .arguments = args_val });
        }
        return self.request("prompts/get", .{ .name = name });
    }

    fn listPaginated(self: *Client, allocator: std.mem.Allocator, method: []const u8) !PagedReplies {
        if (!self.ready) return error.McpNotReady;
        var pages: std.ArrayList(Reply) = .empty;
        errdefer {
            for (pages.items) |p| p.deinit();
            pages.deinit(allocator);
        }
        var seen_cursors: std.ArrayList([]u8) = .empty;
        defer {
            for (seen_cursors.items) |c| allocator.free(c);
            seen_cursors.deinit(allocator);
        }

        var next_cursor: ?[]u8 = null;
        defer if (next_cursor) |c| allocator.free(c);

        while (true) {
            if (pages.items.len >= max_pages) return error.McpPaginationLimitExceeded;
            const reply = if (next_cursor) |c|
                try self.request(method, .{ .cursor = c })
            else
                try self.request(method, EmptyObject{});
            try pages.append(allocator, reply);

            const res = reply.result();
            if (res != .object) break;
            const cursor_val = res.object.get("nextCursor") orelse break;
            if (cursor_val == .null) break;
            if (cursor_val != .string) return error.InvalidMcpCursor;
            if (cursor_val.string.len == 0) break;
            if (cursor_val.string.len > 4096) return error.InvalidMcpCursor;

            for (seen_cursors.items) |prev| {
                if (std.mem.eql(u8, prev, cursor_val.string)) return error.InvalidMcpCursor;
            }
            const dup = try allocator.dupe(u8, cursor_val.string);
            try seen_cursors.append(allocator, dup);
            if (next_cursor) |old| allocator.free(old);
            next_cursor = try allocator.dupe(u8, cursor_val.string);
        }

        return .{
            .allocator = allocator,
            .pages = try pages.toOwnedSlice(allocator),
        };
    }

    pub fn callTool(self: *Client, name: []const u8, arguments: std.json.Value) !Reply {
        return self.callToolWithProgress(name, arguments, null);
    }

    pub fn callToolWithProgress(self: *Client, name: []const u8, arguments: std.json.Value, progress_sink: ?ProgressSink) !Reply {
        if (!self.ready) return error.McpNotReady;
        if (!self.has_tools) return error.McpToolsUnavailable;
        if (!validToolName(name) or arguments != .object) return error.InvalidMcpToolArguments;
        if (progress_sink) |sink| {
            var tok_buf: [32]u8 = undefined;
            const token = std.fmt.bufPrint(&tok_buf, "zpi-p-{d}", .{self.next_id}) catch unreachable;
            self.active_progress_token = token;
            self.active_progress_sink = sink;
            defer {
                self.active_progress_token = null;
                self.active_progress_sink = null;
            }
            return self.request("tools/call", .{
                .name = name,
                .arguments = arguments,
                ._meta = .{ .progressToken = token },
            });
        }
        return self.request("tools/call", .{ .name = name, .arguments = arguments });
    }

    pub fn request(self: *Client, method: []const u8, params: anytype) !Reply {
        if (!self.ready) return error.McpNotReady;
        if (self.next_id == std.math.maxInt(u32)) return error.McpRequestIdExhausted;
        const id = self.next_id;
        self.next_id += 1;
        return (try self.exchange(id, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params })).?;
    }

    fn exchange(self: *Client, id: ?u32, payload: anytype) !?Reply {
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, payload, .{});
        defer self.allocator.free(encoded);
        if (encoded.len >= max_line) return error.McpRequestTooLarge;
        return switch (self.transport) {
            .stdio => blk: {
                if (self.child.id == null) return error.McpDisconnected;
                break :blk self.exchangeTimed(id, encoded) catch |err| {
                    if (err != error.McpRemoteError) self.terminate();
                    return err;
                };
            },
            .http => self.exchangeHttpTimed(id, encoded) catch |err| {
                if (err != error.McpRemoteError) self.terminate();
                return err;
            },
            .sse => self.exchangeSse(id, encoded) catch |err| {
                if (err != error.McpRemoteError) self.terminate();
                return err;
            },
        };
    }

    fn exchangeTimed(self: *Client, id: ?u32, encoded: []const u8) !?Reply {
        if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        const Completion = union(enum) { reply: anyerror!?Reply, timer: std.Io.Cancelable!void, cancel: std.Io.Cancelable!void };
        var storage: [3]Completion = undefined;
        var select = std.Io.Select(Completion).init(self.io, &storage);
        defer while (select.cancel()) |item| switch (item) {
            .reply => |result| if (result) |owned| {
                if (owned) |reply| reply.deinit();
            } else |_| {},
            .timer, .cancel => {},
        };
        try select.concurrent(.timer, timer, .{ self.io, self.timeout_ms });
        try select.concurrent(.reply, exchangeFrames, .{ self, id, encoded });
        if (self.cancel) |cancel| try select.concurrent(.cancel, waitCancel, .{ cancel, self.io });
        return switch (try select.await()) {
            .reply => |reply| reply,
            .timer => |finished| blk: {
                try finished;
                break :blk error.McpTimeout;
            },
            .cancel => |finished| blk: {
                try finished;
                break :blk error.Canceled;
            },
        };
    }

    fn exchangeHttpTimed(self: *Client, id: ?u32, encoded: []const u8) !?Reply {
        if (self.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        var cancel_socket: model.CancelSocket = .{};
        const Completion = union(enum) { reply: anyerror!?Reply, timer: std.Io.Cancelable!void, cancel: std.Io.Cancelable!void };
        var storage: [3]Completion = undefined;
        var select = std.Io.Select(Completion).init(self.io, &storage);
        defer while (select.cancel()) |item| switch (item) {
            .reply => |result| if (result) |owned| {
                if (owned) |reply| reply.deinit();
            } else |_| {},
            .timer, .cancel => {},
        };
        try select.concurrent(.timer, timer, .{ self.io, self.timeout_ms });
        try select.concurrent(.reply, exchangeHttp, .{ self, id, encoded, &cancel_socket });
        if (self.cancel) |cancel| try select.concurrent(.cancel, waitCancel, .{ cancel, self.io });
        return switch (try select.await()) {
            .reply => |reply| reply,
            .timer => |finished| blk: {
                cancel_socket.abort(self.io);
                try finished;
                break :blk error.McpTimeout;
            },
            .cancel => |finished| blk: {
                cancel_socket.abort(self.io);
                try finished;
                break :blk error.Canceled;
            },
        };
    }

    fn exchangeHttp(self: *Client, id: ?u32, encoded: []const u8, cancel_socket: *model.CancelSocket) anyerror!?Reply {
        const hs = self.http_state orelse return error.McpDisconnected;
        if (!hs.connected) return error.McpDisconnected;

        const uri = std.Uri.parse(hs.url) catch return error.InvalidMcpConfig;
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        var proxy_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer proxy_arena.deinit();
        if (hs.environ) |env| client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

        var hdrs: std.ArrayList(std.http.Header) = .empty;
        defer hdrs.deinit(self.allocator);
        try hdrs.append(self.allocator, .{ .name = "content-type", .value = "application/json" });
        try hdrs.append(self.allocator, .{ .name = "accept", .value = "application/json, text/event-stream" });
        try hdrs.append(self.allocator, .{ .name = "mcp-protocol-version", .value = preferred_version });
        if (hs.session_id) |sid| {
            try hdrs.append(self.allocator, .{ .name = "mcp-session-id", .value = sid });
        }

        var auth_buf: ?[]u8 = null;
        defer if (auth_buf) |v| self.allocator.free(v);
        var has_auth = false;
        for (hs.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) has_auth = true;
            try hdrs.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        if (!has_auth) {
            if (hs.bearer_token) |tok| {
                auth_buf = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{tok});
                try hdrs.append(self.allocator, .{ .name = "authorization", .value = auth_buf.? });
            }
        }

        var req = try client.request(.POST, uri, .{ .extra_headers = hdrs.items, .redirect_behavior = .unhandled });
        defer req.deinit();
        if (req.connection) |conn| cancel_socket.set(self.io, conn.stream_writer.stream);
        defer cancel_socket.clear(self.io);

        req.transfer_encoding = .{ .content_length = encoded.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(encoded);
        try body_writer.end();
        try req.connection.?.flush();

        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        // Capture Mcp-Session-Id response header if provided.
        var header_it = response.head.iterateHeaders();
        while (header_it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id") and h.value.len > 0 and h.value.len <= 512) {
                if (hs.session_id) |old| self.allocator.free(old);
                hs.session_id = try self.allocator.dupe(u8, h.value);
                break;
            }
        }

        if (response.head.status == .unauthorized) return error.McpUnauthorized;
        const status_code = @backingInt(response.head.status);
        if (status_code < 200 or status_code >= 300) return error.McpHttpError;

        if (id == null) {
            // Notifications may receive 202 Accepted or 204 No Content with empty body.
            return null;
        }

        // Inspect response.head before readerDecompressing invalidates header slices.
        const is_sse = std.ascii.findIgnoreCase(response.head.content_type orelse "", "text/event-stream") != null;

        var transfer_buf: [8192]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);

        const expected = id.?;

        if (is_sse) {
            return try self.readSseResponseStreaming(reader, expected);
        }

        const body = reader.allocRemaining(self.allocator, .limited(max_http_body)) catch |err| switch (err) {
            error.StreamTooLong => return error.McpResponseTooLarge,
            else => return err,
        };
        defer self.allocator.free(body);
        return (try self.parseJsonRpcFrame(std.mem.trim(u8, body, " \t\r\n"), expected)) orelse error.InvalidMcpMessage;
    }

    fn sendHttpDeleteBestEffort(self: *Client, hs: *HttpState, session_id: []const u8) void {
        const uri = std.Uri.parse(hs.url) catch return;
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        var hdrs: [2]std.http.Header = .{
            .{ .name = "mcp-session-id", .value = session_id },
            .{ .name = "mcp-protocol-version", .value = preferred_version },
        };
        var req = client.request(.DELETE, uri, .{ .extra_headers = &hdrs, .redirect_behavior = .unhandled }) catch return;
        defer req.deinit();
        req.sendBodiless() catch return;
        var rbuf: [1024]u8 = undefined;
        _ = req.receiveHead(&rbuf) catch {};
    }

    fn exchangeSse(self: *Client, id: ?u32, encoded: []const u8) !?Reply {
        const ss = self.sse_state orelse return error.McpDisconnected;
        if (ss.isClosed()) return error.McpDisconnected;
        const endpoint = ss.endpoint_url orelse return error.McpDisconnected;

        const uri = std.Uri.parse(endpoint) catch return error.InvalidMcpConfig;
        var client: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();
        var proxy_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer proxy_arena.deinit();
        if (ss.environ) |env| client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

        var hdrs: std.ArrayList(std.http.Header) = .empty;
        defer hdrs.deinit(self.allocator);
        try hdrs.append(self.allocator, .{ .name = "content-type", .value = "application/json" });
        var auth_buf: ?[]u8 = null;
        defer if (auth_buf) |v| self.allocator.free(v);
        var has_auth = false;
        for (ss.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) has_auth = true;
            try hdrs.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        if (!has_auth) {
            if (ss.bearer_token) |tok| {
                auth_buf = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{tok});
                try hdrs.append(self.allocator, .{ .name = "authorization", .value = auth_buf.? });
            }
        }

        var req = try client.request(.POST, uri, .{ .extra_headers = hdrs.items, .redirect_behavior = .unhandled });
        defer req.deinit();
        req.transfer_encoding = .{ .content_length = encoded.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(encoded);
        try body_writer.end();
        try req.connection.?.flush();

        var redirect_buf: [4096]u8 = undefined;
        const response = try req.receiveHead(&redirect_buf);
        if (response.head.status == .unauthorized) return error.McpUnauthorized;
        const code = @backingInt(response.head.status);
        if (code < 200 or code >= 300) return error.McpHttpError;

        const expected = id orelse return null;
        for (0..max_inbound_frames) |_| {
            const msg = try ss.popMessage(self.timeout_ms, self.cancel);
            defer self.allocator.free(msg);
            if (try self.parseJsonRpcFrame(msg, expected)) |reply| return reply;
        }
        return error.TooManyMcpFrames;
    }

    fn readSseResponseStreaming(self: *Client, reader: anytype, expected: u32) !Reply {
        const Collector = struct {
            client: *Client,
            expected: u32,
            reply: ?Reply = null,
            err: ?anyerror = null,
            frames: usize = 0,

            fn emit(ctx: *anyopaque, event: sse.Event) anyerror!void {
                const c: *@This() = @ptrCast(@alignCast(ctx));
                if (c.reply != null or c.err != null) return;
                const trimmed = std.mem.trim(u8, event.data, " \t\r\n");
                if (trimmed.len == 0) return;
                c.frames += 1;
                if (c.frames > max_inbound_frames) {
                    c.err = error.TooManyMcpFrames;
                    return;
                }
                if (c.client.parseJsonRpcFrame(trimmed, c.expected)) |maybe_reply| {
                    if (maybe_reply) |rep| c.reply = rep;
                } else |e| {
                    c.err = e;
                }
            }
        };

        var collector: Collector = .{ .client = self, .expected = expected };
        var parser = sse.Decoder.init(self.allocator, max_line);
        defer parser.deinit();
        const sink: sse.Sink = .{ .context = &collector, .emit = Collector.emit };

        var total_bytes: usize = 0;
        var chunk: [4096]u8 = undefined;
        while (collector.reply == null and collector.err == null) {
            const buffered = reader.buffered();
            if (buffered.len > 0) {
                total_bytes += buffered.len;
                if (total_bytes > max_http_body) return error.McpResponseTooLarge;
                try parser.feed(buffered, sink);
                reader.toss(buffered.len);
                continue;
            }
            var vectors = [_][]u8{&chunk};
            const n = reader.readVec(&vectors) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n > 0) {
                total_bytes += n;
                if (total_bytes > max_http_body) return error.McpResponseTooLarge;
                try parser.feed(chunk[0..n], sink);
            }
        }
        if (collector.reply == null and collector.err == null) {
            try parser.feed("\n\n", sink);
            try parser.finish();
        }
        if (collector.err) |e| return e;
        return collector.reply orelse error.InvalidMcpMessage;
    }

    fn dispatchProgressNotification(self: *Client, params_val: ?std.json.Value) void {
        const sink = self.active_progress_sink orelse return;
        const expected_token = self.active_progress_token orelse return;
        const params = params_val orelse return;
        if (params != .object) return;

        const tok_val = params.object.get("progressToken") orelse return;
        const tok_str: []const u8 = switch (tok_val) {
            .string => |s| s,
            .number_string => |s| s,
            else => return,
        };
        if (!std.mem.eql(u8, tok_str, expected_token)) return;

        const progress = jsonFloat(params.object.get("progress") orelse return) orelse return;
        const total = if (params.object.get("total")) |tv| jsonFloat(tv) else null;
        const message: ?[]const u8 = if (params.object.get("message")) |mv| (if (mv == .string) mv.string else null) else null;

        sink.emit(sink.context, .{
            .token = tok_str,
            .progress = progress,
            .total = total,
            .message = message,
        });
    }

    fn parseJsonRpcFrame(self: *Client, frame: []const u8, expected: u32) !?Reply {
        var id_buffer: [10]u8 = undefined;
        const expected_id = std.fmt.bufPrint(&id_buffer, "{d}", .{expected}) catch unreachable;
        try validateFrame(frame);
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, frame, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidMcpMessage,
        };
        errdefer parsed.deinit();
        const root = parsed.value;
        if (root != .object) return error.InvalidMcpMessage;
        const rpc = get(root, "jsonrpc");
        if (rpc != .string or !std.mem.eql(u8, rpc.string, "2.0")) return error.InvalidMcpMessage;
        const request_id = get(root, "id");
        const result = root.object.get("result");
        const remote_error = root.object.get("error");
        if (root.object.get("method")) |method| {
            if (method != .string or method.string.len == 0 or result != null or remote_error != null) return error.InvalidMcpMessage;
            if (root.object.contains("id")) return error.UnsupportedMcpServerRequest;
            if (std.mem.eql(u8, method.string, "notifications/progress")) {
                self.dispatchProgressNotification(root.object.get("params"));
            }
            parsed.deinit();
            return null;
        }
        if (request_id != .number_string or !std.mem.eql(u8, request_id.number_string, expected_id)) return error.UnexpectedMcpReplyId;
        if ((result == null) == (remote_error == null)) return error.InvalidMcpMessage;
        if (remote_error) |failure| {
            if (failure != .object) return error.InvalidMcpMessage;
            const code = get(failure, "code");
            if (code != .number_string or get(failure, "message") != .string) return error.InvalidMcpMessage;
            _ = std.fmt.parseInt(i32, code.number_string, 10) catch return error.InvalidMcpMessage;
            return error.McpRemoteError;
        }
        return .{ .parsed = parsed };
    }

    fn exchangeFrames(self: *Client, id: ?u32, encoded: []const u8) anyerror!?Reply {
        try self.child.stdin.?.writeStreamingAll(self.io, encoded);
        try self.child.stdin.?.writeStreamingAll(self.io, "\n");
        const expected = id orelse return null;
        var aggregate: usize = 0;
        for (0..max_inbound_frames) |_| {
            const len = try self.frameLength();
            aggregate += len + 1;
            if (aggregate > 4 * max_line) return error.McpResponseTooLarge;
            const frame = try self.allocator.dupe(u8, self.pending.items[0..len]);
            defer self.allocator.free(frame);
            const tail = self.pending.items[len + 1 ..];
            std.mem.copyForwards(u8, self.pending.items[0..tail.len], tail);
            self.pending.items.len = tail.len;
            if (try self.parseJsonRpcFrame(frame, expected)) |reply| return reply;
        }
        return error.TooManyMcpFrames;
    }

    fn frameLength(self: *Client) !usize {
        var searched: usize = 0;
        while (true) {
            if (std.mem.indexOfScalarPos(u8, self.pending.items, searched, '\n')) |newline| {
                if (newline >= max_line) return error.McpResponseTooLarge;
                return newline;
            }
            searched = self.pending.items.len;
            if (searched >= max_line) return error.McpResponseTooLarge;
            var scratch: [8192]u8 = undefined;
            const n = self.child.stdout.?.readStreaming(self.io, &.{&scratch}) catch |err| switch (err) {
                error.EndOfStream => return error.McpDisconnected,
                else => return err,
            };
            try self.pending.appendSlice(self.allocator, scratch[0..n]);
        }
    }
};

fn emptyChild() std.process.Child {
    return .{
        .id = null,
        .thread_handle = if (@import("builtin").target.os.tag == .windows) undefined else {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
        .resource_usage_statistics = .{},
    };
}

fn validateRemoteConfig(io: std.Io, config: Config) !void {
    if (config.url.len == 0 or config.url.len > 4096) return error.InvalidMcpConfig;
    const uri = std.Uri.parse(config.url) catch return error.InvalidMcpConfig;
    web_fetch.validateUriBasics(uri) catch return error.InvalidMcpConfig;
    web_fetch.validateUrlSsrf(io, uri, config.allow_loopback) catch return error.McpSsrfBlocked;
    try http_headers.validateAll(config.headers);
    if (config.bearer_token) |tok| {
        if (std.mem.indexOfAny(u8, tok, "\r\n") != null) return error.InvalidMcpConfig;
    }
}

fn resolveEndpointUrl(allocator: std.mem.Allocator, io: std.Io, base_url: []const u8, raw_endpoint: []const u8, allow_loopback: bool) ![]u8 {
    if (std.mem.startsWith(u8, raw_endpoint, "http://") or std.mem.startsWith(u8, raw_endpoint, "https://")) {
        const uri = std.Uri.parse(raw_endpoint) catch return error.InvalidMcpMessage;
        web_fetch.validateUriBasics(uri) catch return error.InvalidMcpMessage;
        web_fetch.validateUrlSsrf(io, uri, allow_loopback) catch return error.McpSsrfBlocked;
        return try allocator.dupe(u8, raw_endpoint);
    }
    const base_uri = std.Uri.parse(base_url) catch return error.InvalidMcpConfig;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = std.Io.net.HostName.fromUri(base_uri, &host_buf) catch return error.InvalidMcpConfig;
    const path = if (std.mem.startsWith(u8, raw_endpoint, "/")) raw_endpoint else try std.fmt.allocPrint(allocator, "/{s}", .{raw_endpoint});
    defer if (!std.mem.startsWith(u8, raw_endpoint, "/")) allocator.free(path);
    if (base_uri.port) |p| {
        return try std.fmt.allocPrint(allocator, "{s}://{s}:{d}{s}", .{ base_uri.scheme, host.bytes, p, path });
    }
    return try std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ base_uri.scheme, host.bytes, path });
}

fn dupeHeaders(a: std.mem.Allocator, headers: []const std.http.Header) ![]OwnedHeader {
    const out = try a.alloc(OwnedHeader, headers.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        a.free(out);
    }
    for (headers, out) |h, *dst| {
        dst.* = .{
            .name = try a.dupe(u8, h.name),
            .value = try a.dupe(u8, h.value),
        };
        initialized += 1;
    }
    return out;
}

fn timer(io: std.Io, ms: u32) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}
fn waitCancel(cancel: model.Cancel, io: std.Io) std.Io.Cancelable!void {
    try cancel.wait(io);
}

pub fn validToolName(name: []const u8) bool {
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return name.len > 0 and name.len <= 64;
}

fn get(value: std.json.Value, key: []const u8) std.json.Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn jsonFloat(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

fn supportedVersion(version: []const u8) bool {
    for ([_][]const u8{ preferred_version, "2025-06-18", "2025-03-26", "2024-11-05" }) |candidate| {
        if (std.mem.eql(u8, version, candidate)) return true;
    }
    return false;
}

fn validateFrame(frame: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(frame)) return error.InvalidMcpMessage;
    var nesting: usize = 0;
    var quoted = false;
    var escaped = false;
    for (frame) |c| {
        if (quoted) {
            if (escaped) escaped = false else if (c == '\\') escaped = true else if (c == '"') quoted = false;
        } else switch (c) {
            '"' => quoted = true,
            '{', '[' => {
                nesting += 1;
                if (nesting > max_depth) return error.McpMessageTooDeep;
            },
            '}', ']' => {
                if (nesting == 0) return error.InvalidMcpMessage;
                nesting -= 1;
            },
            else => {},
        }
    }
}

test "MCP frame nesting ignores quoted brackets" {
    try validateFrame("{\"text\":\"\\\"[[[\"}");
    var deep: [max_depth + 1]u8 = undefined;
    @memset(&deep, '[');
    try std.testing.expectError(error.McpMessageTooDeep, validateFrame(&deep));
    try std.testing.expectError(error.InvalidMcpMessage, validateFrame("\xff"));
}

fn fixture(script: []const u8, timeout_ms: u32) !Client {
    const cwd = try std.process.currentPathAlloc(std.testing.io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    return Client.start(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "/bin/sh", "-ec", script },
        .cwd = cwd,
        .timeout_ms = timeout_ms,
    });
}

const fixture_handshake_prefix = std.fmt.comptimePrint(
    \\IFS= read -r init
    \\case "$init" in *'"id":1'*'"method":"initialize"'*'"protocolVersion":"2025-11-25"'*) ;; *) exit 12;; esac
    \\case "$init" in *'"clientInfo":{{"name":"zpi","version":"{s}"}}'*) ;; *) exit 14;; esac
    \\printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2025-06-18","serverInfo":{{"name":"fixture","version":"1"}},"capabilities":{{"tools":{{}}}}}}}}'
    \\IFS= read -r initialized
    \\case "$initialized" in *'"method":"notifications/initialized"'*) ;; *) exit 13;; esac
, .{build_version.VERSION});

const fixture_handshake = fixture_handshake_prefix ++ "\n" ++
    \\IFS= read -r request
    \\case "$request" in *'"id":2'*'"method":"tools/list"'*) ;; *) exit 17;; esac
    \\printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"fixture"}}'
    \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"fixture error"}}'
    \\IFS= read -r request
    \\case "$request" in *'"id":3'*'"method":"tools/list"'*) ;; *) exit 18;; esac
    \\printf '%s' '{"jsonrpc":"2.0","id":3,"result":'
    \\printf '%s\n' '{"tools":[]}}'
;

test "MCP stdio negotiates, accepts notifications and recovers from RPC errors" {
    var client = try fixture(fixture_handshake, 5000);
    defer client.deinit();
    try std.testing.expectError(error.McpNotReady, client.request("tools/list", .{}));
    try client.initialize();
    try std.testing.expectError(error.McpRemoteError, client.request("tools/list", .{}));
    const reply = try client.request("tools/list", .{});
    defer reply.deinit();
    try std.testing.expectEqual(@as(usize, 0), get(reply.result(), "tools").array.items.len);
}

test "MCP mismatched reply ID closes the connection" {
    var client = try fixture(fixture_handshake_prefix ++ "\n" ++
        \\IFS= read -r request
        \\case "$request" in *'"method":"tools/list"'*) ;; *) exit 16;; esac
        \\printf '%s\n' '{"jsonrpc":"2.0","id":99,"result":{}}'
    , 5000);
    defer client.deinit();
    try client.initialize();
    try std.testing.expectError(error.UnexpectedMcpReplyId, client.request("tools/list", .{}));
    try std.testing.expectEqual(null, client.child.id);
    try std.testing.expectError(error.McpNotReady, client.request("tools/list", .{}));
}

test "MCP rejects invalid replies and server requests and closes the connection" {
    const read_request = fixture_handshake_prefix ++ "\n" ++
        \\IFS= read -r request
        \\case "$request" in *'"method":"tools/list"'*) ;; *) exit 19;; esac
    ++ "\n";
    const cases = .{
        .{ "printf '%s\\n' '[]'", error.InvalidMcpMessage },
        .{ "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":null}'", error.InvalidMcpMessage },
        .{ "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{},\"error\":{}}'", error.InvalidMcpMessage },
        .{ "printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"ping\"}'", error.UnsupportedMcpServerRequest },
        .{ "printf '%s' '{\"jsonrpc\":\"2.0\"'", error.McpDisconnected },
    };
    inline for (cases) |case| {
        var client = try fixture(read_request ++ case[0], 5000);
        defer client.deinit();
        try client.initialize();
        try std.testing.expectError(case[1], client.listTools());
        try std.testing.expectEqual(null, client.child.id);
        try std.testing.expect(!client.supportsTools());
    }
}

test "MCP deadline terminates and reaps a stalled server" {
    var client = try fixture("IFS= read -r init; sleep 30", 150);
    defer client.deinit();
    try std.testing.expectError(error.McpTimeout, client.initialize());
    try std.testing.expectEqual(null, client.child.id);
}

test "MCP Streamable HTTP handles JSON + SSE responses, session IDs, and SSRF guard" {
    const io = std.testing.io;
    const a = std.testing.allocator;

    // SSRF guard blocks loopback by default.
    try std.testing.expectError(error.McpSsrfBlocked, Client.start(a, io, .{
        .transport = .http,
        .url = "http://127.0.0.1:9999/mcp",
    }));

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const MockHttpMcp = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(ctx: @This()) void {
            var served: usize = 0;
            while (served < 5) : (served += 1) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch return;
                if (req.head.method == .DELETE) {
                    req.respond("", .{ .status = .no_content }) catch {};
                    continue;
                }
                var bbuf: [4096]u8 = undefined;
                const br = req.readerExpectNone(&bbuf);
                const body = br.allocRemaining(std.heap.page_allocator, .limited(16 * 1024)) catch "";
                defer if (body.len > 0) std.heap.page_allocator.free(body);
                if (std.mem.indexOf(u8, body, "\"initialize\"") != null) {
                    req.respond(
                        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\",\"serverInfo\":{\"name\":\"http-mcp\",\"version\":\"1\"},\"capabilities\":{\"tools\":{}}}}",
                        .{ .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "mcp-session-id", .value = "sess-42" },
                        } },
                    ) catch {};
                } else if (std.mem.indexOf(u8, body, "\"notifications/initialized\"") != null) {
                    req.respond("", .{ .status = .accepted }) catch {};
                } else if (std.mem.indexOf(u8, body, "\"tools/list\"") != null) {
                    // Respond via SSE framing to exercise Streamable HTTP SSE path!
                    req.respond(
                        "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"ping\",\"inputSchema\":{\"type\":\"object\"}}]}}\n\n",
                        .{ .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }} },
                    ) catch {};
                } else if (std.mem.indexOf(u8, body, "\"tools/call\"") != null) {
                    req.respond(
                        "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pong-http\"}]}}",
                        .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
                    ) catch {};
                }
            }
        }
    };

    var thread = try std.Thread.spawn(.{}, MockHttpMcp.run, .{MockHttpMcp{ .srv = &server, .io = io }});
    defer thread.join();

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{port});
    defer a.free(url);

    var client = try Client.start(a, io, .{
        .transport = .http,
        .url = url,
        .bearer_token = "tok-123",
        .allow_loopback = true,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    try client.initialize();
    try std.testing.expect(client.supportsTools());
    try std.testing.expectEqualStrings("sess-42", client.http_state.?.session_id.?);

    const list_reply = try client.listTools();
    defer list_reply.deinit();
    try std.testing.expectEqual(@as(usize, 1), get(list_reply.result(), "tools").array.items.len);

    var empty_obj: std.json.ObjectMap = .empty;
    const call_reply = try client.callTool("ping", .{ .object = empty_obj });
    defer call_reply.deinit();
    const content = get(call_reply.result(), "content").array.items[0];
    try std.testing.expectEqualStrings("pong-http", get(content, "text").string);
    empty_obj.deinit(a);
}

test "MCP Legacy SSE receives endpoint event and exchanges JSON-RPC over SSE stream" {
    const io = std.testing.io;
    const a = std.testing.allocator;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const SharedSse = struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        pending: std.ArrayList([]u8) = .empty,
        done: bool = false,

        fn push(self: *@This(), msg: []const u8) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const copy = std.heap.page_allocator.dupe(u8, msg) catch return;
            self.pending.append(std.heap.page_allocator, copy) catch return;
            self.cond.broadcast(self.io);
        }
    };

    var shared: SharedSse = .{ .io = io };

    const SseServer = struct {
        srv: *std.Io.net.Server,
        shared: *SharedSse,

        fn run(ctx: @This()) void {
            // Connection 1: GET /sse (stays open and pushes events)
            const sse_stream = ctx.srv.accept(ctx.shared.io) catch return;
            const WriterThread = struct {
                stream: std.Io.net.Stream,
                shared: *SharedSse,
                fn runWriter(wctx: @This()) void {
                    defer wctx.stream.close(wctx.shared.io);
                    var rbuf: [2048]u8 = undefined;
                    var wbuf: [2048]u8 = undefined;
                    var reader = wctx.stream.reader(wctx.shared.io, &rbuf);
                    var writer = wctx.stream.writer(wctx.shared.io, &wbuf);
                    var http_srv = std.http.Server.init(&reader.interface, &writer.interface);
                    const req = http_srv.receiveHead() catch return;
                    _ = req;
                    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\nevent: endpoint\ndata: /messages\n\n";
                    writer.interface.writeAll(head) catch return;
                    writer.interface.flush() catch return;
                    while (true) {
                        wctx.shared.mutex.lockUncancelable(wctx.shared.io);
                        while (wctx.shared.pending.items.len == 0 and !wctx.shared.done) {
                            wctx.shared.cond.waitTimeout(wctx.shared.io, &wctx.shared.mutex, .{ .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake } }) catch {};
                        }
                        if (wctx.shared.pending.items.len == 0 and wctx.shared.done) {
                            wctx.shared.mutex.unlock(wctx.shared.io);
                            break;
                        }
                        const msg = wctx.shared.pending.orderedRemove(0);
                        wctx.shared.mutex.unlock(wctx.shared.io);
                        defer std.heap.page_allocator.free(msg);
                        writer.interface.writeAll(msg) catch break;
                        writer.interface.flush() catch break;
                    }
                }
            };
            var sse_thread = std.Thread.spawn(.{}, WriterThread.runWriter, .{WriterThread{ .stream = sse_stream, .shared = ctx.shared }}) catch return;
            defer {
                ctx.shared.mutex.lockUncancelable(ctx.shared.io);
                ctx.shared.done = true;
                ctx.shared.cond.broadcast(ctx.shared.io);
                ctx.shared.mutex.unlock(ctx.shared.io);
                sse_thread.join();
            }

            // Connections 2..4: POST /messages (initialize, notifications/initialized, tools/list)
            var count: usize = 0;
            while (count < 3) : (count += 1) {
                var post_stream = ctx.srv.accept(ctx.shared.io) catch return;
                defer post_stream.close(ctx.shared.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = post_stream.reader(ctx.shared.io, &rbuf);
                var writer = post_stream.writer(ctx.shared.io, &wbuf);
                var http_srv = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_srv.receiveHead() catch return;
                var bbuf: [4096]u8 = undefined;
                const br = req.readerExpectNone(&bbuf);
                const body = br.allocRemaining(std.heap.page_allocator, .limited(16 * 1024)) catch "";
                defer if (body.len > 0) std.heap.page_allocator.free(body);
                req.respond("", .{ .status = .accepted }) catch {};

                if (std.mem.indexOf(u8, body, "\"initialize\"") != null) {
                    ctx.shared.push("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2024-11-05\",\"serverInfo\":{\"name\":\"sse-mcp\",\"version\":\"1\"},\"capabilities\":{\"tools\":{}}}}\n\n");
                } else if (std.mem.indexOf(u8, body, "\"tools/list\"") != null) {
                    ctx.shared.push("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"hello\",\"inputSchema\":{\"type\":\"object\"}}]}}\n\n");
                }
            }
        }
    };

    var thread = try std.Thread.spawn(.{}, SseServer.run, .{SseServer{ .srv = &server, .shared = &shared }});
    defer thread.join();

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/sse", .{port});
    defer a.free(url);

    var client = try Client.start(a, io, .{
        .transport = .sse,
        .url = url,
        .allow_loopback = true,
        .timeout_ms = 5000,
    });
    defer client.deinit();

    try client.initialize();
    const list_reply = try client.listTools();
    defer list_reply.deinit();
    try std.testing.expectEqual(@as(usize, 1), get(list_reply.result(), "tools").array.items.len);
}

test "MCP client supports pagination, resources, prompts, and live progress notifications" {
    const script = std.fmt.comptimePrint(
        \\IFS= read -r init
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"2025-11-25","serverInfo":{{"name":"full","version":"1"}},"capabilities":{{"tools":{{}},"resources":{{}},"prompts":{{}}}}}}}}'
        \\IFS= read -r initialized
        \\IFS= read -r req
        \\case "$req" in *'"method":"tools/list"'*) ;; *) exit 21;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"t1","inputSchema":{{"type":"object"}}}}],"nextCursor":"p2"}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"cursor":"p2"'*) ;; *) exit 22;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":3,"result":{{"tools":[{{"name":"t2","inputSchema":{{"type":"object"}}}}]}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"method":"resources/list"'*) ;; *) exit 23;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":4,"result":{{"resources":[{{"uri":"docs://readme","name":"README","mimeType":"text/markdown"}}]}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"method":"resources/read"'*'"uri":"docs://readme"'*) ;; *) exit 24;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":5,"result":{{"contents":[{{"uri":"docs://readme","mimeType":"text/markdown","text":"# Hello MCP"}}]}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"method":"prompts/list"'*) ;; *) exit 25;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":6,"result":{{"prompts":[{{"name":"summarize","description":"Summarize target","arguments":[{{"name":"topic","required":true}}]}}]}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"method":"prompts/get"'*'"name":"summarize"'*) ;; *) exit 26;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":7,"result":{{"description":"Summarize","messages":[{{"role":"user","content":{{"type":"text","text":"Please summarize zig"}}}}]}}}}'
        \\IFS= read -r req
        \\case "$req" in *'"method":"tools/call"'*'"progressToken":"zpi-p-8"'*) ;; *) exit 27;; esac
        \\printf '%s\n' '{{"jsonrpc":"2.0","method":"notifications/progress","params":{{"progressToken":"wrong-tok","progress":1,"total":10,"message":"ignored"}}}}'
        \\printf '%s\n' '{{"jsonrpc":"2.0","method":"notifications/progress","params":{{"progressToken":"zpi-p-8","progress":50,"total":100,"message":"halfway"}}}}'
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":8,"result":{{"content":[{{"type":"text","text":"done-with-progress"}}]}}}}'
    , .{});

    var client = try fixture(script, 5000);
    defer client.deinit();
    try client.initialize();
    try std.testing.expect(client.supportsTools());
    try std.testing.expect(client.supportsResources());
    try std.testing.expect(client.supportsPrompts());

    // Paginated tools/list across 2 pages.
    const paged_tools = try client.listToolsAll(std.testing.allocator);
    defer paged_tools.deinit();
    try std.testing.expectEqual(@as(usize, 2), paged_tools.pages.len);
    try std.testing.expectEqualStrings("t1", get(get(paged_tools.pages[0].result(), "tools").array.items[0], "name").string);
    try std.testing.expectEqualStrings("t2", get(get(paged_tools.pages[1].result(), "tools").array.items[0], "name").string);

    // Resources list + read.
    const res_pages = try client.listResourcesAll(std.testing.allocator);
    defer res_pages.deinit();
    try std.testing.expectEqual(@as(usize, 1), res_pages.pages.len);
    const read_rep = try client.readResource("docs://readme");
    defer read_rep.deinit();
    try std.testing.expectEqualStrings("# Hello MCP", get(get(read_rep.result(), "contents").array.items[0], "text").string);

    // Prompts list + get.
    const prompt_pages = try client.listPromptsAll(std.testing.allocator);
    defer prompt_pages.deinit();
    try std.testing.expectEqual(@as(usize, 1), prompt_pages.pages.len);
    var arg_obj: std.json.ObjectMap = .empty;
    defer arg_obj.deinit(std.testing.allocator);
    try arg_obj.put(std.testing.allocator, "topic", .{ .string = "zig" });
    const prompt_rep = try client.getPrompt("summarize", .{ .object = arg_obj });
    defer prompt_rep.deinit();
    try std.testing.expectEqualStrings("Please summarize zig", get(get(get(prompt_rep.result(), "messages").array.items[0], "content"), "text").string);

    // Tool call with progress notification filtering & delivery.
    const ProgressRecorder = struct {
        count: usize = 0,
        last_progress: f64 = 0,
        last_total: ?f64 = null,
        saw_halfway: bool = false,
        fn emit(ctx: *anyopaque, ev: ProgressEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            self.last_progress = ev.progress;
            self.last_total = ev.total;
            if (ev.message) |m| if (std.mem.eql(u8, m, "halfway")) {
                self.saw_halfway = true;
            };
        }
    };
    var rec: ProgressRecorder = .{};
    const call_rep = try client.callToolWithProgress("t1", .{ .object = .empty }, .{
        .context = &rec,
        .emit = ProgressRecorder.emit,
    });
    defer call_rep.deinit();
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqual(@as(f64, 50), rec.last_progress);
    try std.testing.expectEqual(@as(?f64, 100), rec.last_total);
    try std.testing.expect(rec.saw_halfway);
}

test "MCP pagination rejects repeated cursor cycles" {
    const script =
        \\IFS= read -r init
        \\printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","serverInfo":{"name":"loop","version":"1"},"capabilities":{"tools":{}}}}'
        \\IFS= read -r initialized
        \\IFS= read -r req
        \\printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[],"nextCursor":"same"}}'
        \\IFS= read -r req
        \\printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"tools":[],"nextCursor":"same"}}'
    ;
    var client = try fixture(script, 5000);
    defer client.deinit();
    try client.initialize();
    try std.testing.expectError(error.InvalidMcpCursor, client.listToolsAll(std.testing.allocator));
}
