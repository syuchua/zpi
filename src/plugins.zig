//! First-party plugin transport. The caller serializes requests and owns policy.
const std = @import("std");
const agent = @import("agent");
const sandbox = @import("sandbox");
const security = @import("security");
const manifest_mod = @import("plugin_manifest");
pub const Manifest = manifest_mod.Manifest;
pub const cache = @import("plugin_cache.zig");
const max_frame = 4 * 1024 * 1024;
const max_id = 9007199254740991;
const capabilities = [_][]const u8{ "tools", "commands", "session_hooks", "cancel", "progress" };

pub const Hooks = struct {
    session_open: bool = true,
    session_close: bool = true,
    turn_end: bool = true,
    tool_result: bool = true,
    context_snippet: bool = false,
    render_block: bool = false,
    known: bool = false,

    pub fn parse(value: ?std.json.Value) !Hooks {
        const raw = value orelse return .{};
        if (raw != .array or raw.array.items.len > 12) return error.PluginInvalidCatalog;
        var out: Hooks = .{
            .session_open = false,
            .session_close = false,
            .turn_end = false,
            .tool_result = false,
            .context_snippet = false,
            .render_block = false,
            .known = true,
        };
        for (raw.array.items) |item| {
            if (item != .string) return error.PluginInvalidCatalog;
            if (eql(item.string, "session_open")) {
                out.session_open = true;
            } else if (eql(item.string, "session_close")) {
                out.session_close = true;
            } else if (eql(item.string, "turn_end")) {
                out.turn_end = true;
            } else if (eql(item.string, "tool_result")) {
                out.tool_result = true;
            } else if (eql(item.string, "context_snippet")) {
                out.context_snippet = true;
            } else if (eql(item.string, "render_block")) {
                out.render_block = true;
            } else return error.PluginInvalidCatalog;
        }
        return out;
    }
};

pub const LazyConfig = struct {
    node: []const u8,
    script: ?[]const u8,
    cwd: []const u8,
    sandbox: sandbox.Config,
    manifest: Manifest,
    process_auth: agent.security.Authorization,
    load_auth: agent.security.Authorization,
};

/// Fast PATH probe for `node` without spawning a subprocess.
pub fn nodeAvailable(io: std.Io, env: *const std.process.Environ.Map) bool {
    const path_env = env.get("PATH") orelse return false;
    var parts = std.mem.splitScalar(u8, path_env, ':');
    var buf: [4096]u8 = undefined;
    while (parts.next()) |dir_entry| {
        if (dir_entry.len == 0) continue;
        const candidate = std.fmt.bufPrint(&buf, "{s}/node", .{dir_entry}) catch continue;
        const st = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (st.kind == .file and (st.permissions.toMode() & 0o111) != 0) return true;
    }
    return false;
}

pub const Session = struct { id: []const u8, cwd: []const u8 };
pub const Reply = struct {
    parsed: std.json.Parsed(std.json.Value),
    pub fn result(self: Reply) std.json.Value {
        return self.parsed.value.object.get("result").?;
    }
    pub fn deinit(self: Reply) void {
        self.parsed.deinit();
    }
};

pub const Worker = struct {
    a: std.mem.Allocator,
    io: std.Io,
    child: ?std.process.Child = null,
    pending: std.ArrayList(u8) = .empty,
    next_id: u64 = 1,
    id: []const u8,
    started: bool = false,
    started_setup: bool = false,
    session_opened: bool = false,
    faulted: bool = false,
    stopped_cleanly: bool = false,
    hooks: Hooks = .{},
    lazy_config: ?LazyConfig = null,

    pub fn initLazy(a: std.mem.Allocator, io: std.Io, config: LazyConfig, hooks: Hooks) Worker {
        return .{
            .a = a,
            .io = io,
            .child = null,
            .id = config.manifest.id,
            .started = false,
            .hooks = hooks,
            .lazy_config = config,
        };
    }

    pub fn start(a: std.mem.Allocator, io: std.Io, node: []const u8, script: ?[]const u8, cwd: []const u8, sb: sandbox.Config, manifest: Manifest, process_auth: agent.security.Authorization, load_auth: agent.security.Authorization, cancel: ?agent.model.Cancel) !Worker {
        if (isCanceled(cancel)) return error.Canceled;
        if (!process_auth.result.allowed() or !load_auth.result.allowed()) return error.CapabilityDenied;
        var config = sb;
        config.env_isolation = .strict;
        // Do not forward even explicitly allowed credential variables to plugin workers.
        config.env_allow = &.{};

        const child = switch (manifest.runtime) {
            .node => blk: {
                const host_script = script orelse return error.PluginHostMissing;
                if ((std.Io.Dir.cwd().statFile(io, host_script, .{}) catch return error.PluginHostMissing).kind != .file) return error.PluginHostMissing;
                const script_dir = std.fs.path.dirname(host_script) orelse return error.PluginHostMissing;
                break :blk try sandbox.spawn(a, io, config, .{
                    .argv = &.{ node, host_script, "--worker", manifest.id },
                    .cwd = cwd,
                    .pgid = 0,
                    .stdin = .pipe,
                    .stdout = .pipe,
                    // Discard raw diagnostics, without a pipe that could block the child.
                    .stderr = .ignore,
                    .extra_read_paths = &.{ script_dir, manifest.directory },
                });
            },
            .executable => blk: {
                const st = std.Io.Dir.cwd().statFile(io, manifest.entry, .{}) catch return error.InvalidPluginEntry;
                if (st.kind != .file or (st.permissions.toMode() & 0o111) == 0) return error.InvalidPluginEntry;
                break :blk try sandbox.spawn(a, io, config, .{
                    .argv = &.{ manifest.entry, "--worker", manifest.id },
                    .cwd = cwd,
                    .pgid = 0,
                    .stdin = .pipe,
                    .stdout = .pipe,
                    .stderr = .ignore,
                    .extra_read_paths = &.{manifest.directory},
                });
            },
        };
        var self: Worker = .{
            .a = a,
            .io = io,
            .id = manifest.id,
            .started = true,
            .child = child,
        };
        errdefer self.deinit();
        for ([_]std.Io.File{ self.child.?.stdin.?, self.child.?.stdout.? }) |file| {
            const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
            if (std.c.fcntl(file.handle, std.posix.F.SETFL, flags) < 0) return error.PluginProtocolFault;
        }
        try self.handshake(manifest.id, cancel);
        return self;
    }

    /// Lazily spawns, handshakes, sets up, and opens the current session scope on first demand.
    pub fn ensureStarted(self: *Worker, view: Session, cancel: ?agent.model.Cancel) !void {
        if (self.faulted or self.stopped_cleanly) return error.PluginUnavailable;
        if (self.started) return;
        const cfg = self.lazy_config orelse return error.PluginUnavailable;
        var live = Worker.start(self.a, self.io, cfg.node, cfg.script, cfg.cwd, cfg.sandbox, cfg.manifest, cfg.process_auth, cfg.load_auth, cancel) catch |err| {
            self.faulted = true;
            return if (err == error.FileNotFound and cfg.manifest.runtime == .node) error.PluginNodeMissing else err;
        };
        defer live.deinit();
        self.child = live.child;
        live.child = null;
        self.pending.deinit(self.a);
        self.pending = live.pending;
        live.pending = .empty;
        live.stopped_cleanly = true;
        self.started = true;
        errdefer self.quarantine();
        const reply = try self.setup(cfg.manifest, cancel);
        defer reply.deinit();
        if (reply.result() == .object) {
            self.hooks = Hooks.parse(reply.result().object.get("hooks")) catch self.hooks;
        }
        if (view.id.len > 0) {
            try self.sendSessionOpen(view, "startup");
        }
    }

    fn sendSessionOpen(self: *Worker, view: Session, reason: []const u8) !void {
        const reply = try self.request("session_open", .{ .session = view, .reason = reason }, 2000, null, null);
        defer reply.deinit();
        if (reply.result() != .null) {
            self.quarantine();
            return error.PluginProtocolFault;
        }
        self.session_opened = true;
    }

    fn handshake(self: *Worker, id: []const u8, cancel: ?agent.model.Cancel) !void {
        const deadline = self.now() + 5000;
        const hello = self.readFrame(deadline, cancel) catch |err| return if (err == error.Canceled) err else error.PluginHandshakeFailed;
        defer hello.deinit();
        const obj = hello.value.object;
        if (!match(obj, "type", "hello") or !match(obj, "pluginId", id) or
            uint(obj, "protocolMajor") != 1 or uint(obj, "pluginApiMajor") != 1 or uint(obj, "protocolMinor") == null)
            return error.PluginHandshakeFailed;
        const offered = obj.get("capabilities") orelse return error.PluginHandshakeFailed;
        const required = obj.get("requires") orelse return error.PluginHandshakeFailed;
        if (offered != .array or required != .array) return error.PluginHandshakeFailed;
        for (capabilities) |cap| {
            var found = false;
            for (offered.array.items) |item| {
                if (item == .string and eql(item.string, cap)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.PluginHandshakeFailed;
        }
        for (required.array.items) |item| {
            if (item != .string) return error.PluginHandshakeFailed;
            var found = false;
            for (capabilities) |cap| {
                if (eql(item.string, cap)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.PluginHandshakeFailed;
        }
        const ack = try encode(self.a, .{ .type = "hello_ok", .protocolMajor = 1, .protocolMinor = 0, .pluginId = id, .capabilities = capabilities });
        defer self.a.free(ack);
        if (isCanceled(cancel)) return error.Canceled;
        self.writeFrame(ack, deadline, cancel) catch |err| return if (err == error.Canceled) err else error.PluginHandshakeFailed;
    }

    pub fn setup(self: *Worker, manifest: Manifest, cancel: ?agent.model.Cancel) !Reply {
        if (self.started_setup) return error.PluginProtocolFault;
        if (isCanceled(cancel)) return error.Canceled;
        return self.request("setup", .{ .entry = manifest.entry, .pluginId = manifest.id, .version = manifest.version, .apiMajor = 1 }, 10000, cancel, null);
    }

    pub fn session(self: *Worker, op: enum { session_open, session_close }, view: Session, reason: []const u8) !void {
        switch (op) {
            .session_open => {
                if (!self.started) {
                    if (self.hooks.known and !self.hooks.session_open) return;
                    try self.ensureStarted(view, null);
                    return;
                }
                try self.sendSessionOpen(view, reason);
            },
            .session_close => {
                if (!self.started or !self.session_opened) return;
                const reply = try self.request("session_close", .{ .session = view, .reason = reason }, 2000, null, null);
                defer reply.deinit();
                self.session_opened = false;
                if (reply.result() != .null) {
                    self.quarantine();
                    return error.PluginProtocolFault;
                }
            },
        }
    }

    pub fn turnEnd(self: *Worker, view: Session, reason: []const u8, has_tool_calls: bool) !void {
        if (self.hooks.known and !self.hooks.turn_end) return;
        if (!self.started) try self.ensureStarted(view, null);
        const reply = try self.request("turn_end", .{
            .session = view,
            .reason = reason,
            .hasToolCalls = has_tool_calls,
        }, 2000, null, null);
        defer reply.deinit();
        if (reply.result() != .null) {
            self.quarantine();
            return error.PluginProtocolFault;
        }
    }

    pub fn toolResult(self: *Worker, a: std.mem.Allocator, view: Session, tool: []const u8, is_error: bool, summary: []const u8, path: ?[]const u8) !?[]u8 {
        if (self.hooks.known and !self.hooks.tool_result) return null;
        if (!self.started) try self.ensureStarted(view, null);
        const reply = if (path) |p|
            try self.request("tool_result", .{
                .session = view,
                .tool = tool,
                .isError = is_error,
                .summary = summary,
                .path = p,
            }, 5000, null, null)
        else
            try self.request("tool_result", .{
                .session = view,
                .tool = tool,
                .isError = is_error,
                .summary = summary,
            }, 5000, null, null);
        defer reply.deinit();
        const res = reply.result();
        if (res == .null) return null;
        if (res != .object or res.object.count() != 1) {
            self.quarantine();
            return error.PluginProtocolFault;
        }
        const note = textField(res.object, "appendNote", 2048) catch {
            self.quarantine();
            return error.PluginProtocolFault;
        };
        const trimmed = std.mem.trim(u8, note, " \t\r\n");
        if (trimmed.len == 0) return null;
        return try a.dupe(u8, trimmed);
    }

    pub fn contextSnippet(self: *Worker, a: std.mem.Allocator, view: Session, reason: []const u8) !?[]u8 {
        if (!self.hooks.context_snippet) return null;
        if (!self.started) try self.ensureStarted(view, null);
        const reply = try self.request("context_snippet", .{
            .session = view,
            .reason = reason,
        }, 2000, null, null);
        defer reply.deinit();
        const res = reply.result();
        if (res == .null) return null;
        if (res != .object or res.object.count() != 1) {
            self.quarantine();
            return error.PluginProtocolFault;
        }
        const snippet = textField(res.object, "text", 4096) catch {
            self.quarantine();
            return error.PluginProtocolFault;
        };
        const trimmed = std.mem.trim(u8, snippet, " \t\r\n");
        if (trimmed.len == 0) return null;
        return try a.dupe(u8, trimmed);
    }

    pub fn renderBlock(
        self: *Worker,
        a: std.mem.Allocator,
        view: Session,
        kind: []const u8,
        lang: []const u8,
        content: []const u8,
        width: usize,
        color_mode: []const u8,
        theme_name: []const u8,
    ) !?[]u8 {
        if (!self.hooks.render_block) return null;
        if (!self.started) try self.ensureStarted(view, null);
        const reply = try self.request("render_block", .{
            .session = view,
            .kind = kind,
            .lang = lang,
            .content = content,
            .width = width,
            .colorMode = color_mode,
            .theme = theme_name,
        }, 1500, null, null);
        defer reply.deinit();
        const res = reply.result();
        if (res == .null) return null;
        if (res != .object or res.object.count() != 1) {
            self.quarantine();
            return error.PluginProtocolFault;
        }
        const rendered = textField(res.object, "text", 128 * 1024) catch {
            self.quarantine();
            return error.PluginProtocolFault;
        };
        if (rendered.len == 0) return null;
        return try a.dupe(u8, rendered);
    }

    pub fn dispose(self: *Worker) !void {
        if (!self.started or self.faulted or self.stopped_cleanly or !self.started_setup) return;
        const reply = try self.request("dispose", std.json.Value{ .object = .empty }, 2000, null, null);
        defer reply.deinit();
        if (reply.result() != .null) return error.PluginProtocolFault;
    }

    pub const Progress = struct {
        context: ?*anyopaque,
        emit: *const fn (?*anyopaque, agent.ToolResult) anyerror!void,
    };

    pub fn request(self: *Worker, op: []const u8, payload: anytype, ms: i64, cancel: ?agent.model.Cancel, progress: ?Progress) !Reply {
        if (isCanceled(cancel)) return error.Canceled;
        if (self.faulted or self.stopped_cleanly) return error.PluginUnavailable;
        // An idle worker must not emit a second terminal response or progress.
        self.checkIdle() catch |err| {
            self.quarantine();
            return err;
        };
        if (self.next_id > max_id) return error.PluginProtocolFault;
        const id = self.next_id;
        const encoded = try encode(self.a, .{ .type = "request", .id = id, .op = op, .payload = payload });
        defer self.a.free(encoded);
        if (isCanceled(cancel)) return error.Canceled;
        self.next_id += 1;
        if (eql(op, "setup")) self.started_setup = true;
        const deadline = self.now() + ms;
        // Partial writes cannot be followed by a cancel frame: close the worker.
        self.writeFrame(encoded, deadline, cancel) catch |err| {
            self.quarantine();
            return err;
        };
        var budget: ProgressBudget = .{};
        return self.receive(id, deadline, cancel, progress, false, &budget) catch |err| switch (err) {
            error.Canceled, error.PluginTimeout => blk: {
                const reason: []const u8 = if (err == error.PluginTimeout) "deadline" else if (cancel != null and cancel.?.isShutdown()) "shutdown" else "user";
                const drained = self.drain(id, reason, &budget);
                if (!drained) self.quarantine();
                break :blk err;
            },
            error.PluginHandlerFailed, error.PluginSetupFailed, error.PluginInvalidResult => err,
            else => blk: {
                self.quarantine();
                break :blk err;
            },
        };
    }

    fn checkIdle(self: *Worker) !void {
        if (self.pending.items.len != 0) return error.PluginProtocolFault;
        const child = self.child orelse return error.PluginUnavailable;
        var fds = [_]std.posix.pollfd{.{ .fd = child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 0) != 0) return error.PluginProtocolFault;
    }

    fn drain(self: *Worker, id: u64, reason: []const u8, budget: *ProgressBudget) bool {
        const deadline = self.now() + 1000;
        const frame = encode(self.a, .{ .type = "cancel", .id = id, .reason = reason }) catch return false;
        defer self.a.free(frame);
        self.writeFrame(frame, deadline, null) catch return false;
        const reply = self.receive(id, deadline, null, null, true, budget) catch |err| return err == error.PluginDrained;
        reply.deinit();
        return true;
    }

    const ProgressBudget = struct { count: usize = 0, bytes: usize = 0 };
    fn receive(self: *Worker, id: u64, deadline: i64, cancel: ?agent.model.Cancel, progress: ?Progress, draining: bool, budget: *ProgressBudget) !Reply {
        while (true) {
            const parsed = try self.readFrame(deadline, cancel);
            errdefer parsed.deinit();
            const obj = parsed.value.object;
            if (uint(obj, "id") != id) return error.PluginProtocolFault;
            if (match(obj, "type", "progress")) {
                const message = try textField(obj, "text", 8192);
                budget.count += 1;
                budget.bytes += message.len;
                if (budget.count > 1024 or budget.bytes > max_frame) return error.PluginProtocolFault;
                if (progress) |p| try p.emit(p.context, .{ .text = message });
                parsed.deinit();
                continue;
            }
            if (!match(obj, "type", "response")) return error.PluginProtocolFault;
            const ok = obj.get("ok") orelse return error.PluginProtocolFault;
            if (ok != .bool) return error.PluginProtocolFault;
            if (ok.bool) {
                if (!obj.contains("result") or obj.contains("error")) return error.PluginProtocolFault;
                return .{ .parsed = parsed };
            }
            const failure = obj.get("error") orelse return error.PluginProtocolFault;
            if (failure != .object or obj.contains("result")) return error.PluginProtocolFault;
            const code = try textField(failure.object, "code", 64);
            const mapped: anyerror = if (eql(code, "SETUP_FAILED")) error.PluginSetupFailed else if (eql(code, "HANDLER_FAILED")) error.PluginHandlerFailed else if (eql(code, "INVALID_RESULT")) error.PluginInvalidResult else if (draining and eql(code, "CANCELED")) error.PluginDrained else return error.PluginProtocolFault;
            return if (draining) error.PluginDrained else mapped;
        }
    }

    fn now(self: *const Worker) i64 {
        return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn awaitFd(self: *Worker, fd: std.posix.fd_t, events: i16, deadline: i64, cancel: ?agent.model.Cancel) !void {
        while (true) {
            if (isCanceled(cancel)) return error.Canceled;
            const left = deadline - self.now();
            if (left <= 0) return error.PluginTimeout;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(@min(left, 20))) != 0) return;
        }
    }

    fn writeFrame(self: *Worker, bytes: []const u8, deadline: i64, cancel: ?agent.model.Cancel) !void {
        const fd = (self.child orelse return error.PluginUnavailable).stdin.?.handle;
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.awaitFd(fd, std.posix.POLL.OUT, deadline, cancel);
            const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
            switch (std.posix.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.PluginProtocolFault;
                    offset += @intCast(n);
                },
                .AGAIN, .INTR => {},
                else => return error.PluginProtocolFault,
            }
        }
    }

    fn readFrame(self: *Worker, deadline: i64, cancel: ?agent.model.Cancel) !std.json.Parsed(std.json.Value) {
        const fd = (self.child orelse return error.PluginUnavailable).stdout.?.handle;
        while (true) {
            if (isCanceled(cancel)) return error.Canceled;
            if (self.now() >= deadline) return error.PluginTimeout;
            if (std.mem.findScalar(u8, self.pending.items, '\n')) |end| {
                const frame = self.pending.items[0..end];
                const parsed = try parseFrame(self.a, if (std.mem.endsWith(u8, frame, "\r")) frame[0 .. frame.len - 1] else frame);
                const rest = self.pending.items[end + 1 ..];
                std.mem.copyForwards(u8, self.pending.items, rest);
                self.pending.items.len = rest.len;
                return parsed;
            }
            if (self.pending.items.len >= max_frame) return error.PluginProtocolFault;
            try self.awaitFd(fd, std.posix.POLL.IN, deadline, cancel);
            var buf: [8192]u8 = undefined;
            const n = std.c.read(fd, &buf, @min(buf.len, max_frame - self.pending.items.len));
            switch (std.posix.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.PluginProtocolFault;
                    try self.pending.appendSlice(self.a, buf[0..@intCast(n)]);
                },
                .AGAIN, .INTR => {},
                else => return error.PluginProtocolFault,
            }
        }
    }

    pub fn quarantine(self: *Worker) void {
        if (self.faulted or self.stopped_cleanly) return;
        self.faulted = true;
        self.stop() catch {};
    }

    pub fn deinit(self: *Worker) void {
        defer self.pending.deinit(self.a);
        if (!self.stopped_cleanly) self.stop() catch {};
    }

    fn stop(self: *Worker) !void {
        if (self.child == null) {
            self.stopped_cleanly = true;
            return;
        }
        const child = &self.child.?;
        const pid = child.id orelse {
            self.stopped_cleanly = true;
            return;
        };
        if (child.stdin) |file| file.close(self.io);
        if (child.stdout) |file| file.close(self.io);
        child.stdin = null;
        child.stdout = null;
        std.posix.kill(-pid, .KILL) catch {};
        std.posix.kill(pid, .KILL) catch {};
        const deadline = self.now() + 5000;
        while (self.now() < deadline) {
            const result = std.c.waitpid(pid, null, std.posix.W.NOHANG);
            if (result == pid) {
                child.id = null;
                self.stopped_cleanly = true;
                self.pending.clearRetainingCapacity();
                return;
            }
            if (result < 0 and std.posix.errno(result) != .INTR) return error.PluginCleanupFailed;
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return error.PluginCleanupFailed;
    }
};

pub const Command = struct {
    name: []const u8,
    local: []const u8,
    worker: *Worker,

    pub fn run(self: Command, a: std.mem.Allocator, view: Session, args: []const u8, cancel: ?agent.model.Cancel, progress: ?Worker.Progress) !agent.ToolResult {
        if (args.len > 8192 or !std.unicode.utf8ValidateSlice(args)) return error.PluginInvalidArguments;
        if (!self.worker.started) try self.worker.ensureStarted(view, cancel);
        const reply = try self.worker.request("command_execute", .{ .name = self.local, .arguments = args, .session = view }, 60000, cancel, progress);
        defer reply.deinit();
        const result = reply.result();
        if (result != .object or result.object.count() != 1) return error.PluginInvalidResult;
        const output = textField(result.object, "text", 50 * 1024) catch return error.PluginInvalidResult;
        return .{ .text = try a.dupe(u8, output) };
    }
};

pub const Entry = struct {
    worker: *Worker,
    session: *const Session,
    local_name: []const u8,

    fn available(context: ?*anyopaque) bool {
        const self: *Entry = @ptrCast(@alignCast(context.?));
        return !self.worker.faulted;
    }

    fn execute(context: ?*anyopaque, ctx: agent.ToolContext, arguments: std.json.Value) anyerror!agent.ToolResult {
        const self: *Entry = @ptrCast(@alignCast(context.?));
        if (self.worker.faulted) return error.PluginUnavailable;
        var bounds: Bounds = .{};
        bounds.check(arguments, 0) catch return error.PluginInvalidArguments;
        if (!self.worker.started) try self.worker.ensureStarted(self.session.*, ctx.cancel);
        const reply = try self.worker.request("tool_execute", .{ .name = self.local_name, .callId = ctx.call_id, .arguments = arguments, .session = self.session.* }, 60000, ctx.cancel, if (ctx.on_update) |emit| .{ .context = ctx.update_context, .emit = emit } else null);
        defer reply.deinit();
        const result = reply.result();
        if (result != .object) return error.PluginInvalidResult;
        const obj = result.object;
        const message = textField(obj, "text", 50 * 1024) catch return error.PluginInvalidResult;
        const details = obj.get("details");
        const images_val = obj.get("images");
        const expected_fields: usize = @as(usize, 1) + @intFromBool(details != null) + @intFromBool(images_val != null);
        if (obj.count() != expected_fields) return error.PluginInvalidResult;
        if (details) |value| {
            var details_bounds: Bounds = .{};
            details_bounds.check(value, 0) catch return error.PluginInvalidResult;
        }
        if (details) |value| {
            const serialized = try std.json.Stringify.valueAlloc(self.worker.a, value, .{});
            defer self.worker.a.free(serialized);
            if (serialized.len > 16 * 1024) return error.PluginInvalidResult;
        }
        const images = if (images_val) |iv| try decodePluginImages(ctx.allocator, iv) else &[_]agent.model.Image{};
        return .{
            .text = try ctx.allocator.dupe(u8, message),
            .details = if (details) |value| try agent.cloneValue(ctx.allocator, value, 0) else null,
            .images = images,
        };
    }
};

fn decodePluginImages(allocator: std.mem.Allocator, value: std.json.Value) ![]agent.model.Image {
    if (value != .array) return error.PluginInvalidResult;
    const items = value.array.items;
    if (items.len == 0) return &.{};
    if (items.len > 4) return error.PluginInvalidResult;
    var out = try allocator.alloc(agent.model.Image, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |img| {
            allocator.free(img.bytes);
            allocator.free(img.mime_type);
        }
        allocator.free(out);
    }
    var total_bytes: usize = 0;
    for (items, 0..) |item, i| {
        if (item != .object or item.object.count() != 2) return error.PluginInvalidResult;
        const mime = textField(item.object, "mimeType", 64) catch return error.PluginInvalidResult;
        const data_v = item.object.get("data") orelse return error.PluginInvalidResult;
        if (data_v != .string or data_v.string.len == 0 or data_v.string.len > 3 * 1024 * 1024) return error.PluginInvalidResult;
        const dec_size = std.base64.standard.Decoder.calcSizeForSlice(data_v.string) catch return error.PluginInvalidResult;
        if (dec_size == 0 or dec_size > agent.model.Image.max_message_bytes) return error.PluginInvalidResult;
        total_bytes += dec_size;
        if (total_bytes > agent.model.Image.max_message_bytes) return error.PluginInvalidResult;
        const bytes = try allocator.alloc(u8, dec_size);
        errdefer allocator.free(bytes);
        std.base64.standard.Decoder.decode(bytes, data_v.string) catch return error.PluginInvalidResult;
        const owned_mime = try allocator.dupe(u8, mime);
        errdefer allocator.free(owned_mime);
        const img: agent.model.Image = .{ .bytes = bytes, .mime_type = owned_mime };
        img.validate() catch return error.PluginInvalidResult;
        out[i] = img;
        filled += 1;
    }
    return out;
}

/// Catalog construction uses the harness arena. No tool is published until the
/// caller has staged all workers and merged all catalogs successfully.
pub fn combine(a: std.mem.Allocator, worker: *Worker, session: *const Session, manifest: Manifest, ready: std.json.Value, existing: []const agent.Tool, catalog: *std.ArrayList(Command)) ![]agent.Tool {
    if (ready != .object) return error.PluginInvalidCatalog;
    const hooks_field = ready.object.get("hooks");
    const expected_fields: usize = if (hooks_field != null) 3 else 2;
    if (ready.object.count() != expected_fields) return error.PluginInvalidCatalog;
    worker.hooks = try Hooks.parse(hooks_field);
    const tools = ready.object.get("tools") orelse return error.PluginInvalidCatalog;
    const commands = ready.object.get("commands") orelse return error.PluginInvalidCatalog;
    if (tools != .array or commands != .array or tools.array.items.len > 32 or commands.array.items.len > 32) return error.PluginInvalidCatalog;
    for (commands.array.items, 0..) |item, i| {
        if (item != .object or item.object.count() != 2) return error.PluginInvalidCatalog;
        const name = try catalogName(item.object);
        _ = try catalogDescription(item.object);
        for (commands.array.items[0..i]) |other| if (match(other.object, "name", name)) return error.PluginInvalidCatalog;
        const public_name = try std.fmt.allocPrint(a, "/plugin:{s}:{s}", .{ manifest.id, name });
        for (catalog.items) |prior| if (eql(prior.name, public_name)) return error.PluginCommandCollision;
        try catalog.append(a, .{ .name = public_name, .local = try a.dupe(u8, name), .worker = worker });
    }
    const out = try a.alloc(agent.Tool, existing.len + tools.array.items.len);
    @memcpy(out[0..existing.len], existing);
    for (tools.array.items, existing.len..) |item, i| {
        if (item != .object or item.object.count() != 3) return error.PluginInvalidCatalog;
        const local = try catalogName(item.object);
        const description = try catalogDescription(item.object);
        const parameters = item.object.get("parameters") orelse return error.PluginInvalidCatalog;
        if (parameters != .object or !match(parameters.object, "type", "object")) return error.PluginInvalidCatalog;
        try agent.schema.validateDefinition(a, parameters);
        const name = try std.fmt.allocPrint(a, "zpi_{s}__{s}", .{ manifest.id, local });
        for (out[0..i]) |prior| if (eql(prior.definition.name, name)) return error.PluginToolCollision;
        const entry = try a.create(Entry);
        entry.* = .{ .worker = worker, .local_name = try a.dupe(u8, local), .session = session };
        out[i] = .{
            .definition = .{ .name = name, .description = try a.dupe(u8, description), .parameters = try agent.cloneValue(a, parameters, 0) },
            .source = .typescript,
            .capability = .extension_load,
            .plugin_id = manifest.id,
            .context = entry,
            .is_available = Entry.available,
            .execute = Entry.execute,
        };
    }
    return out;
}

fn catalogName(obj: std.json.ObjectMap) ![]const u8 {
    const name = try textField(obj, "name", 24);
    if (!manifest_mod.validName(name)) return error.PluginInvalidCatalog;
    return name;
}
fn catalogDescription(obj: std.json.ObjectMap) ![]const u8 {
    const desc = try textField(obj, "description", 512);
    if (desc.len == 0) return error.PluginInvalidCatalog;
    return desc;
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn isCanceled(cancel: ?agent.model.Cancel) bool {
    return if (cancel) |token| token.isCanceled() else false;
}
fn uint(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    if (v != .number_string) return null;
    for (v.number_string) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, v.number_string, 10) catch null;
}
fn match(obj: std.json.ObjectMap, key: []const u8, expected: []const u8) bool {
    const value = obj.get(key) orelse return false;
    return value == .string and eql(value.string, expected);
}
fn textField(obj: std.json.ObjectMap, key: []const u8, max: usize) ![]const u8 {
    const value = obj.get(key) orelse return error.PluginProtocolFault;
    if (value != .string or value.string.len > max) return error.PluginProtocolFault;
    return value.string;
}
fn encode(a: std.mem.Allocator, value: anytype) ![]u8 {
    var list: std.Io.Writer.Allocating = .init(a);
    defer list.deinit();
    try std.json.Stringify.value(value, .{}, &list.writer);
    if (list.written().len >= max_frame) return error.PluginFrameTooLarge;
    try list.writer.writeByte('\n');
    return list.toOwnedSlice();
}

const Bounds = struct {
    nodes: usize = 0,
    bytes: usize = 0,
    fn str(self: *Bounds, s: []const u8) !void {
        if (s.len > 3 * 1024 * 1024 or !std.unicode.utf8ValidateSlice(s)) return error.PluginProtocolFault;
        self.bytes += s.len;
        if (self.bytes > max_frame) return error.PluginProtocolFault;
    }
    fn number(n: f64) !void {
        if (!std.math.isFinite(n) or (@trunc(n) == n and @abs(n) > max_id)) return error.PluginProtocolFault;
    }
    fn check(self: *Bounds, value: std.json.Value, depth: usize) !void {
        self.nodes += 1;
        if (depth > 64 or self.nodes > 65536) return error.PluginProtocolFault;
        switch (value) {
            .string => |s| try self.str(s),
            .number_string => |s| try number(std.fmt.parseFloat(f64, s) catch return error.PluginProtocolFault),
            .integer => |n| if (@abs(n) > max_id) return error.PluginProtocolFault,
            .float => |n| try number(n),
            .array => |items| for (items.items) |child| try self.check(child, depth + 1),
            .object => |obj| for (obj.keys(), obj.values()) |key, child| {
                try self.str(key);
                try self.check(child, depth + 1);
            },
            else => {},
        }
    }
};
fn parseFrame(a: std.mem.Allocator, frame: []const u8) !std.json.Parsed(std.json.Value) {
    if (frame.len >= max_frame or !std.unicode.utf8ValidateSlice(frame)) return error.PluginProtocolFault;
    var scanner = std.json.Scanner.initCompleteInput(a, frame);
    defer scanner.deinit();
    var end = false;
    for (0..4 * 65536) |_| {
        const token = scanner.next() catch return error.PluginProtocolFault;
        if (scanner.stackHeight() > 65) return error.PluginProtocolFault;
        if (token == .end_of_document) {
            end = true;
            break;
        }
    }
    if (!end) return error.PluginProtocolFault;
    const parsed = std.json.parseFromSlice(std.json.Value, a, frame, .{ .allocate = .alloc_always, .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.PluginProtocolFault,
    };
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.PluginProtocolFault;
    var bounds: Bounds = .{};
    try bounds.check(parsed.value, 0);
    return parsed;
}

test "worker frame parser rejects duplicate keys and unsafe numbers" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.PluginProtocolFault, parseFrame(a, "{\"a\":1,\"a\":2}"));
    try std.testing.expectError(error.PluginProtocolFault, parseFrame(a, "{\"a\":9.007199254740992e15}"));
    try std.testing.expectError(error.PluginProtocolFault, parseFrame(a, "{\"a\":\"\\ud800\"}"));
    const parsed = try parseFrame(a, "{\"a\":9007199254740991}");
    defer parsed.deinit();
}

test "worker deadline drains a late response and quarantines duplicates or missing responses" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = std.testing.environ.getPosix("PATH") orelse return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("PATH", path);
    const host = try std.Io.Dir.cwd().realPathFileAlloc(io, "scripts/zpi-worker-fixture.mjs", a);
    defer a.free(host);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    const manifest: Manifest = .{ .id = "deadline-fixture", .version = "1.0.0", .directory = cwd, .entry = host };
    const load_auth: agent.security.Authorization = .{
        .request = .{ .capability = .extension_load, .source = .typescript, .target = .{ .kind = .plugin, .value = manifest.id } },
        .result = .{ .decision = .allow, .policy_source = .invocation, .reason = "fixture" },
        .event_id = null,
    };
    var process_auth = load_auth;
    process_auth.request = .{ .capability = .process_exec, .source = .typescript, .target = .{ .kind = .command, .value = "node" } };
    const payload: std.json.Value = .{ .object = .empty };

    const ops = [_][]const u8{ "late", "duplicate", "blocked" };
    for (ops) |op| {
        var worker = Worker.start(a, io, "node", host, cwd, .{ .parent_environ = &env }, manifest, process_auth, load_auth, null) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer worker.deinit();
        const pid = worker.child.?.id.?;
        try expectWorkerError(error.PluginTimeout, worker.request(op, payload, 100, null, null));
        if (eql(op, "late")) {
            const reply = try worker.request("probe", payload, 2000, null, null);
            defer reply.deinit();
            try std.testing.expectEqualStrings("reused", reply.result().string);
            try std.testing.expect(!worker.faulted);
        } else {
            if (eql(op, "duplicate")) {
                // The second response is queued with the first in one pipe write.
                try std.testing.expectEqual(@as(u64, 2), worker.next_id);
                try expectWorkerError(error.PluginProtocolFault, worker.request("probe", payload, 2000, null, null));
                try std.testing.expectEqual(@as(u64, 2), worker.next_id);
            }
            try std.testing.expect(worker.faulted);
            try std.testing.expect(worker.child.?.id == null);
            const reaped = std.c.waitpid(pid, null, std.posix.W.NOHANG);
            try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(reaped));
            try expectWorkerError(error.PluginUnavailable, worker.request("probe", payload, 2000, null, null));
        }
    }
}

test "lazy worker ensureStarted transfers handshake buffer without leaking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const path = std.testing.environ.getPosix("PATH") orelse return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("PATH", path);
    const host = try std.Io.Dir.cwd().realPathFileAlloc(io, "scripts/zpi-worker-fixture.mjs", a);
    defer a.free(host);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(cwd);
    const manifest: Manifest = .{ .id = "lazy-fixture", .version = "1.0.0", .directory = cwd, .entry = host };
    const load_auth: agent.security.Authorization = .{
        .request = .{ .capability = .extension_load, .source = .typescript, .target = .{ .kind = .plugin, .value = manifest.id } },
        .result = .{ .decision = .allow, .policy_source = .invocation, .reason = "fixture" },
        .event_id = null,
    };
    var process_auth = load_auth;
    process_auth.request = .{ .capability = .process_exec, .source = .typescript, .target = .{ .kind = .command, .value = "node" } };

    var worker = Worker.initLazy(a, io, .{
        .node = "node",
        .script = host,
        .cwd = cwd,
        .sandbox = .{ .parent_environ = &env },
        .manifest = manifest,
        .process_auth = process_auth,
        .load_auth = load_auth,
    }, .{ .session_open = true, .known = true });
    defer worker.deinit();

    worker.ensureStarted(.{ .id = "sess-1", .cwd = cwd }, null) catch |err| switch (err) {
        error.PluginNodeMissing => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(worker.started);
    try std.testing.expect(worker.session_opened);
}

fn expectWorkerError(expected: anyerror, outcome: anyerror!Reply) !void {
    if (outcome) |reply| reply.deinit() else |err| return std.testing.expectEqual(expected, err);
    return error.TestExpectedError;
}

test "decodePluginImages validates base64 and magic bytes" {
    const a = std.testing.allocator;
    // Valid 1x1 PNG header bytes (sufficient for Image.detectMime + validate).
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const valid_json = "[{\"mimeType\":\"image/png\",\"data\":\"" ++ png_b64 ++ "\"}]";
    const parsed = try std.json.parseFromSlice(std.json.Value, a, valid_json, .{});
    defer parsed.deinit();
    const imgs = try decodePluginImages(a, parsed.value);
    defer {
        for (imgs) |img| {
            a.free(img.bytes);
            a.free(img.mime_type);
        }
        a.free(imgs);
    }
    try std.testing.expectEqual(@as(usize, 1), imgs.len);
    try std.testing.expectEqualStrings("image/png", imgs[0].mime_type);
    try std.testing.expect(std.mem.startsWith(u8, imgs[0].bytes, "\x89PNG\r\n\x1a\n"));

    // Mismatched mimeType fails closed.
    const bad_json = "[{\"mimeType\":\"image/jpeg\",\"data\":\"" ++ png_b64 ++ "\"}]";
    const bad_parsed = try std.json.parseFromSlice(std.json.Value, a, bad_json, .{});
    defer bad_parsed.deinit();
    try std.testing.expectError(error.PluginInvalidResult, decodePluginImages(a, bad_parsed.value));
}

test {
    _ = cache;
}
