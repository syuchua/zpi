//! OS-sandboxed Code Mode (`code_exec` tool) with a zero-socket, stdio-framed
//! tool bridge.
//!
//! Runs short Python 3, JavaScript (Node), or POSIX shell scripts inside the
//! active OS sandbox (`sandbox.Config`). Scripts can call allowed read-only,
//! Context Mode, and authorized MCP tools programmatically via `zpi.call(...)`
//! over a per-run random-nonce stdio RPC channel that works cleanly even under
//! `sandbox.network = off` (Seatbelt / Landlock+seccomp / bwrap).
const std = @import("std");
const child_process = @import("platform").process;
const platform_env = @import("platform").env;
const agent = @import("agent");
const sandbox_mod = @import("sandbox");

pub const max_code_bytes: usize = 256 * 1024;
pub const max_stdout_bytes: usize = 128 * 1024;
pub const max_stderr_bytes: usize = 64 * 1024;
pub const max_bridge_calls: usize = 64;
pub const max_rpc_line_bytes: usize = 512 * 1024;

pub const Language = enum {
    python,
    javascript,
    sh,

    pub fn parse(s: []const u8) ?Language {
        if (std.mem.eql(u8, s, "python") or std.mem.eql(u8, s, "python3") or std.mem.eql(u8, s, "py")) return .python;
        if (std.mem.eql(u8, s, "javascript") or std.mem.eql(u8, s, "js") or std.mem.eql(u8, s, "node")) return .javascript;
        if (std.mem.eql(u8, s, "sh") or std.mem.eql(u8, s, "shell") or std.mem.eql(u8, s, "bash")) return .sh;
        return null;
    }
};

pub const ToolSummary = struct {
    name: []const u8,
    description: []const u8,
};

pub const BridgeCallResult = struct {
    ok: bool,
    text: []const u8,
};

pub const Bridge = struct {
    context: *anyopaque,
    get_sandbox: *const fn (*anyopaque) sandbox_mod.Config,
    list_tools: *const fn (*anyopaque, std.mem.Allocator) anyerror![]ToolSummary,
    call_tool: *const fn (*anyopaque, agent.ToolContext, []const u8, std.json.Value) anyerror!BridgeCallResult,
    temp_dir: []const u8 = "",
};

pub fn isBridgeAllowedTool(tool: agent.Tool) bool {
    const name = tool.definition.name;
    inline for (.{ "read", "grep", "find", "ls", "context_search", "context_read", "get_content" }) |allowed| {
        if (std.mem.eql(u8, name, allowed)) return true;
    }
    return tool.source == .mcp;
}

pub fn makeCodeExecTool(a: std.mem.Allocator, bridge: *Bridge) !agent.Tool {
    const schema_json =
        \\{"type":"object","properties":{"language":{"type":"string","enum":["python","javascript","sh"],"description":"Script runtime (default: python). Python and JavaScript have a pre-installed `zpi` bridge module for calling read-only, Context Mode, and MCP tools programmatically."},"code":{"type":"string","description":"Script source code to execute inside the OS sandbox. Print only the concise final summary/result you want returned to context."},"timeout":{"type":"integer","minimum":1,"maximum":300,"description":"Execution timeout in seconds (default 30, max 300)"}},"required":["code"],"additionalProperties":false}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, schema_json, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .definition = .{
            .name = "code_exec",
            .description = "Code Mode: execute a Python, JavaScript, or shell script inside the OS sandbox to batch, filter, and aggregate data locally before returning compact results to context. In Python (`import zpi`) and JavaScript (pre-bound `zpi`), call `zpi.list_tools()` / `zpi.listTools()` and `zpi.call(name, ...)` to invoke read, grep, find, ls, context_search, context_read, and authorized MCP tools programmatically in one turn.",
            .parameters = parsed.value,
        },
        .capability = .process_exec,
        .builtin = true,
        .read_only_concurrent = false,
        .context = bridge,
        .execute = executeCodeExec,
    };
}

fn executeCodeExec(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const bridge: *Bridge = @ptrCast(@alignCast(context orelse return error.CodeModeUnavailable));
    if (args != .object) return error.ExpectedObject;

    const code_v = args.object.get("code") orelse return error.MissingArgument;
    if (code_v != .string) return error.ExpectedString;
    if (code_v.string.len == 0) return error.EmptyCode;
    if (code_v.string.len > max_code_bytes) return error.CodeTooLarge;
    if (std.mem.indexOfScalar(u8, code_v.string, 0) != null) return error.InvalidCode;

    const lang: Language = if (args.object.get("language")) |lv| switch (lv) {
        .string => |s| Language.parse(s) orelse return error.UnsupportedLanguage,
        else => return error.ExpectedString,
    } else .python;

    const timeout_sec: usize = if (args.object.get("timeout")) |tv| blk: {
        const n = switch (tv) {
            .integer => tv.integer,
            .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidTimeout,
            else => return error.InvalidTimeout,
        };
        if (n < 1 or n > 300) return error.InvalidTimeout;
        break :blk @intCast(n);
    } else 30;

    if (ctx.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;

    const Completion = union(enum) {
        run: anyerror!agent.ToolResult,
        timer: std.Io.Cancelable!void,
        cancel: std.Io.Cancelable!void,
    };
    var storage: [3]Completion = undefined;
    var select = std.Io.Select(Completion).init(ctx.io, &storage);
    defer select.cancelDiscard();
    try select.concurrent(.timer, waitTimer, .{ ctx.io, timeout_sec });
    try select.concurrent(.run, runSandboxedScript, .{ bridge, ctx, lang, code_v.string });
    if (ctx.cancel) |cancel| try select.concurrent(.cancel, waitCancel, .{ cancel, ctx.io });

    return switch (try select.await()) {
        .run => |res| res,
        .timer => |res| blk: {
            try res;
            break :blk error.Timeout;
        },
        .cancel => |res| blk: {
            try res;
            break :blk error.Canceled;
        },
    };
}

fn waitTimer(io: std.Io, seconds: usize) std.Io.Cancelable!void {
    try io.sleep(.fromSeconds(@intCast(seconds)), .awake);
}

fn waitCancel(cancel: agent.model.Cancel, io: std.Io) std.Io.Cancelable!void {
    try cancel.wait(io);
}

fn makeTempScriptDir(allocator: std.mem.Allocator, io: std.Io, temp_dir: []const u8) ![]u8 {
    const base = blk: {
        const trimmed = std.mem.trimEnd(u8, temp_dir, "/\\");
        break :blk if (trimmed.len == 0) platform_env.defaultTempDir() else trimmed;
    };
    for (0..8) |_| {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const dir_path = try std.fmt.allocPrint(allocator, "{s}/zpi-code-{x}", .{ base, rand_bytes });
        errdefer allocator.free(dir_path);
        @import("platform").filesystem.createPrivateDir(io, std.Io.Dir.cwd(), dir_path) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(dir_path);
                continue;
            },
            else => return err,
        };
        return dir_path;
    }
    return error.TempDirExhausted;
}

fn removeTempScriptDir(io: std.Io, dir_path: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
}

fn buildPythonBridgeSource(allocator: std.mem.Allocator, sentinel: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\import json, sys
        \\
        \\_SENTINEL = {f}
        \\
        \\def _rpc(payload):
        \\    line = _SENTINEL + json.dumps(payload, ensure_ascii=False) + "\n"
        \\    sys.__stdout__.write(line)
        \\    sys.__stdout__.flush()
        \\    resp_line = sys.__stdin__.readline()
        \\    if not resp_line:
        \\        raise RuntimeError("Zpi Code Mode bridge closed unexpectedly")
        \\    resp = json.loads(resp_line)
        \\    if not resp.get("ok", False):
        \\        raise RuntimeError(resp.get("error", "Zpi bridge call failed"))
        \\    return resp.get("data")
        \\
        \\def list_tools():
        \\    return _rpc({{"op": "list"}})
        \\
        \\def call(tool_name, **kwargs):
        \\    if not isinstance(tool_name, str) or not tool_name:
        \\        raise ValueError("tool_name must be a non-empty string")
        \\    return _rpc({{"op": "call", "tool": tool_name, "args": kwargs}})
        \\
    , .{std.json.fmt(sentinel, .{})});
}

fn buildJsBridgeSource(allocator: std.mem.Allocator, sentinel: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\const fs = require("fs");
        \\const _SENTINEL = {f};
        \\let _inBuf = Buffer.alloc(0);
        \\
        \\function _readLineSync() {{
        \\  const chunk = Buffer.alloc(4096);
        \\  while (true) {{
        \\    const nl = _inBuf.indexOf(10);
        \\    if (nl !== -1) {{
        \\      const line = _inBuf.subarray(0, nl).toString("utf8");
        \\      _inBuf = _inBuf.subarray(nl + 1);
        \\      return line;
        \\    }}
        \\    const n = fs.readSync(0, chunk, 0, chunk.length, null);
        \\    if (n === 0) {{
        \\      if (_inBuf.length === 0) return "";
        \\      const line = _inBuf.toString("utf8");
        \\      _inBuf = Buffer.alloc(0);
        \\      return line;
        \\    }}
        \\    _inBuf = Buffer.concat([_inBuf, chunk.subarray(0, n)]);
        \\  }}
        \\}}
        \\
        \\function _rpc(payload) {{
        \\  fs.writeSync(1, _SENTINEL + JSON.stringify(payload) + "\n");
        \\  const line = _readLineSync();
        \\  if (!line) throw new Error("Zpi Code Mode bridge closed unexpectedly");
        \\  const resp = JSON.parse(line);
        \\  if (!resp.ok) throw new Error(resp.error || "Zpi bridge call failed");
        \\  return resp.data;
        \\}}
        \\
        \\module.exports = {{
        \\  listTools() {{ return _rpc({{ op: "list" }}); }},
        \\  list_tools() {{ return _rpc({{ op: "list" }}); }},
        \\  call(toolName, args = {{}}) {{
        \\    if (typeof toolName !== "string" || !toolName) throw new Error("toolName must be a non-empty string");
        \\    return _rpc({{ op: "call", tool: toolName, args }});
        \\  }},
        \\}};
        \\
    , .{std.json.fmt(sentinel, .{})});
}

const StderrDrainer = struct {
    io: std.Io,
    file: std.Io.File,
    buf: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn run(self: *StderrDrainer) void {
        var tmp: [4096]u8 = undefined;
        while (true) {
            const n = self.file.readStreaming(self.io, &.{&tmp}) catch break;
            if (n == 0) break;
            if (self.buf.items.len < max_stderr_bytes) {
                const remain = max_stderr_bytes - self.buf.items.len;
                const take = @min(n, remain);
                self.buf.appendSlice(std.heap.page_allocator, tmp[0..take]) catch break;
                if (take < n) self.truncated = true;
            } else {
                self.truncated = true;
            }
        }
    }
};

fn runSandboxedScript(bridge: *Bridge, ctx: agent.ToolContext, lang: Language, code: []const u8) anyerror!agent.ToolResult {
    const a = ctx.allocator;
    const io = ctx.io;

    const script_dir = try makeTempScriptDir(a, io, bridge.temp_dir);
    defer {
        removeTempScriptDir(io, script_dir);
        a.free(script_dir);
    }

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const sentinel = try std.fmt.allocPrint(a, "__ZPI_CODE_RPC_{x}__:", .{nonce});
    defer a.free(sentinel);

    var argv_buf: [6][]const u8 = undefined;
    var argv_len: usize = 0;
    var script_path: []u8 = undefined;
    var owned_shell_exe: ?[]u8 = null;
    defer if (owned_shell_exe) |p| a.free(p);

    switch (lang) {
        .python => {
            const helper_path = try std.fs.path.join(a, &.{ script_dir, "zpi.py" });
            defer a.free(helper_path);
            const helper_src = try buildPythonBridgeSource(a, sentinel);
            defer a.free(helper_src);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = helper_path, .data = helper_src });

            script_path = try std.fs.path.join(a, &.{ script_dir, "script.py" });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = code });
            if (comptime @import("builtin").target.os.tag == .windows) {
                argv_buf[0] = "python";
                argv_buf[1] = "-X";
                argv_buf[2] = "utf8";
                argv_buf[3] = "-u";
                argv_buf[4] = script_path;
                argv_len = 5;
            } else {
                argv_buf[0] = "python3";
                argv_buf[1] = "-u";
                argv_buf[2] = script_path;
                argv_len = 3;
            }
        },
        .javascript => {
            const helper_path = try std.fs.path.join(a, &.{ script_dir, "zpi.cjs" });
            defer a.free(helper_path);
            const helper_src = try buildJsBridgeSource(a, sentinel);
            defer a.free(helper_src);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = helper_path, .data = helper_src });

            script_path = try std.fs.path.join(a, &.{ script_dir, "script.cjs" });
            const wrapped = try std.fmt.allocPrint(a, "const zpi = require(\"./zpi.cjs\");\n{s}\n", .{code});
            defer a.free(wrapped);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = wrapped });
            argv_buf[0] = "node";
            argv_buf[1] = script_path;
            argv_len = 2;
        },
        .sh => {
            if (comptime @import("builtin").target.os.tag == .windows) {
                if (try @import("platform").shell.Shell.findPosixShellAlloc(a)) |bash_exe| {
                    owned_shell_exe = bash_exe;
                    script_path = try std.fs.path.join(a, &.{ script_dir, "script.sh" });
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = code });
                    argv_buf[0] = bash_exe;
                    argv_buf[1] = script_path;
                    argv_len = 2;
                } else {
                    const sh = try @import("platform").shell.Shell.native();
                    switch (sh) {
                        .pwsh7 => |pwsh_exe| {
                            script_path = try std.fs.path.join(a, &.{ script_dir, "script.ps1" });
                            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = code });
                            argv_buf[0] = pwsh_exe;
                            argv_buf[1] = "-NoLogo";
                            argv_buf[2] = "-NoProfile";
                            argv_buf[3] = "-NonInteractive";
                            argv_buf[4] = "-File";
                            argv_buf[5] = script_path;
                            argv_len = 6;
                        },
                        .git_bash => |bash_exe| {
                            script_path = try std.fs.path.join(a, &.{ script_dir, "script.sh" });
                            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = code });
                            argv_buf[0] = bash_exe;
                            argv_buf[1] = script_path;
                            argv_len = 2;
                        },
                        .posix => return error.ShellNotConfigured,
                    }
                }
            } else {
                script_path = try std.fs.path.join(a, &.{ script_dir, "script.sh" });
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = code });
                argv_buf[0] = "/bin/sh";
                argv_buf[1] = script_path;
                argv_len = 2;
            }
        },
    }
    defer a.free(script_path);

    const sb = bridge.get_sandbox(bridge.context);
    const extra_reads = [_][]const u8{script_dir};
    var child = try sandbox_mod.spawn(a, io, sb, .{
        .argv = argv_buf[0..argv_len],
        .cwd = ctx.cwd,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .extra_read_paths = &extra_reads,
    });
    const pid = child.id orelse return error.ChildAlreadyTerminated;
    var completed = false;
    defer if (!completed) {
        child_process.stopGroup(pid, .kill);
        child.kill(io);
    };

    const child_stdin = child.stdin orelse return error.MissingChildStdin;
    const child_stdout = child.stdout orelse return error.MissingChildStdout;
    const child_stderr = child.stderr orelse return error.MissingChildStderr;

    var stderr_drainer = StderrDrainer{ .io = io, .file = child_stderr };
    defer stderr_drainer.buf.deinit(std.heap.page_allocator);
    var stderr_thread = try std.Thread.spawn(.{}, StderrDrainer.run, .{&stderr_drainer});
    var stderr_joined = false;
    defer if (!stderr_joined) stderr_thread.join();

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(a);
    var stdout_truncated = false;
    var bridge_calls: usize = 0;

    // Read child stdout line-by-line, servicing sentinel RPC frames synchronously.
    var line_acc: std.ArrayList(u8) = .empty;
    defer line_acc.deinit(a);
    var read_chunk: [4096]u8 = undefined;
    while (true) {
        const n = child_stdout.readStreaming(io, &.{&read_chunk}) catch break;
        if (n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            if (std.mem.indexOfScalarPos(u8, read_chunk[0..n], pos, '\n')) |nl| {
                const seg = read_chunk[pos..nl];
                if (line_acc.items.len + seg.len <= max_rpc_line_bytes) {
                    try line_acc.appendSlice(a, seg);
                }
                try handleStdoutLine(a, io, bridge, ctx, child_stdin, sentinel, line_acc.items, &stdout_buf, &stdout_truncated, &bridge_calls, true);
                line_acc.clearRetainingCapacity();
                pos = nl + 1;
            } else {
                const rem = read_chunk[pos..n];
                if (line_acc.items.len + rem.len <= max_rpc_line_bytes) {
                    try line_acc.appendSlice(a, rem);
                }
                break;
            }
        }
    }
    if (line_acc.items.len > 0) {
        try handleStdoutLine(a, io, bridge, ctx, child_stdin, sentinel, line_acc.items, &stdout_buf, &stdout_truncated, &bridge_calls, false);
    }

    stderr_thread.join();
    stderr_joined = true;

    const waited = try child.wait(io);
    completed = true;
    const exit_code: u32 = switch (waited) {
        .exited => |c| c,
        .signal => |s| 128 + @as(u32, @intCast(@backingInt(s))),
        .stopped, .unknown => 1,
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    if (stdout_buf.items.len > 0) {
        const clean = if (agent.model.isCleanUtf8(stdout_buf.items)) null else try agent.model.sanitizeUtf8Lossy(a, stdout_buf.items);
        defer if (clean) |c| a.free(c);
        try out.appendSlice(a, clean orelse stdout_buf.items);
        if (stdout_truncated) {
            try out.appendSlice(a, "\n[stdout truncated at 128 KiB]\n");
        }
    }
    if (stderr_drainer.buf.items.len > 0) {
        const clean_err = if (agent.model.isCleanUtf8(stderr_drainer.buf.items)) null else try agent.model.sanitizeUtf8Lossy(a, stderr_drainer.buf.items);
        defer if (clean_err) |c| a.free(c);
        const err_slice = clean_err orelse stderr_drainer.buf.items;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
        try out.appendSlice(a, "[stderr]\n");
        try out.appendSlice(a, err_slice);
        if (stderr_drainer.truncated) try out.appendSlice(a, "\n[stderr truncated at 64 KiB]");
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
    }
    if (out.items.len == 0) {
        try out.appendSlice(a, "(no output)");
    }
    if (bridge_calls > 0) {
        if (out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
        try out.print(a, "[code_exec: {d} bridged tool call(s)]", .{bridge_calls});
    }
    if (exit_code != 0) {
        if (out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
        try out.print(a, "Script exited with status {d}", .{exit_code});
    }
    return .{
        .text = try out.toOwnedSlice(a),
        .is_error = exit_code != 0,
    };
}

fn handleStdoutLine(
    a: std.mem.Allocator,
    io: std.Io,
    bridge: *Bridge,
    ctx: agent.ToolContext,
    child_stdin: std.Io.File,
    sentinel: []const u8,
    line: []const u8,
    stdout_buf: *std.ArrayList(u8),
    stdout_truncated: *bool,
    bridge_calls: *usize,
    had_newline: bool,
) !void {
    if (std.mem.startsWith(u8, line, sentinel)) {
        const json_payload = std.mem.trimEnd(u8, line[sentinel.len..], "\r");
        const response_line = try dispatchBridgeRpc(a, bridge, ctx, json_payload, bridge_calls);
        defer a.free(response_line);
        child_stdin.writeStreamingAll(io, response_line) catch {};
        return;
    }
    if (stdout_buf.items.len >= max_stdout_bytes) {
        stdout_truncated.* = true;
        return;
    }
    const remain = max_stdout_bytes - stdout_buf.items.len;
    const take = @min(line.len, remain);
    try stdout_buf.appendSlice(a, line[0..take]);
    if (take < line.len) {
        stdout_truncated.* = true;
    } else if (had_newline and stdout_buf.items.len < max_stdout_bytes) {
        try stdout_buf.append(a, '\n');
    }
}

fn dispatchBridgeRpc(
    a: std.mem.Allocator,
    bridge: *Bridge,
    ctx: agent.ToolContext,
    json_payload: []const u8,
    bridge_calls: *usize,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, scratch, json_payload, .{ .parse_numbers = false }) catch {
        return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Invalid bridge JSON request\"}}\n", .{});
    };
    if (parsed.value != .object) {
        return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Bridge request must be an object\"}}\n", .{});
    }
    const op_v = parsed.value.object.get("op") orelse {
        return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Missing op field\"}}\n", .{});
    };
    if (op_v != .string) {
        return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Invalid op field\"}}\n", .{});
    }

    if (std.mem.eql(u8, op_v.string, "list")) {
        const tools = bridge.list_tools(bridge.context, scratch) catch |err| {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":{f}}}\n", .{std.json.fmt(@errorName(err), .{})});
        };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, "{\"ok\":true,\"data\":");
        try out.print(a, "{f}", .{std.json.fmt(tools, .{})});
        try out.appendSlice(a, "}\n");
        return try out.toOwnedSlice(a);
    }

    if (std.mem.eql(u8, op_v.string, "call")) {
        if (bridge_calls.* >= max_bridge_calls) {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Exceeded max {d} bridged tool calls per code_exec\"}}\n", .{max_bridge_calls});
        }
        bridge_calls.* += 1;
        const tool_v = parsed.value.object.get("tool") orelse {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Missing tool field\"}}\n", .{});
        };
        if (tool_v != .string or tool_v.string.len == 0) {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Invalid tool name\"}}\n", .{});
        }
        const args_v = parsed.value.object.get("args") orelse std.json.Value{ .object = .empty };
        if (args_v != .object) {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Tool args must be a JSON object\"}}\n", .{});
        }
        var sub_ctx = ctx;
        sub_ctx.allocator = scratch;
        const call_res = bridge.call_tool(bridge.context, sub_ctx, tool_v.string, args_v) catch |err| {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":{f}}}\n", .{std.json.fmt(@errorName(err), .{})});
        };
        if (!call_res.ok) {
            return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":{f}}}\n", .{std.json.fmt(call_res.text, .{})});
        }
        return std.fmt.allocPrint(a, "{{\"ok\":true,\"data\":{f}}}\n", .{std.json.fmt(call_res.text, .{})});
    }

    return std.fmt.allocPrint(a, "{{\"ok\":false,\"error\":\"Unknown bridge op\"}}\n", .{});
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "code_exec runs Python script with stdio zpi tool bridge and aggregates result" {
    const a = std.testing.allocator;
    const MockHost = struct {
        calls: usize = 0,
        fn getSandbox(_: *anyopaque) sandbox_mod.Config {
            return .{};
        }
        fn listTools(_: *anyopaque, alloc: std.mem.Allocator) anyerror![]ToolSummary {
            const list = try alloc.alloc(ToolSummary, 1);
            list[0] = .{ .name = "mock_sum", .description = "Return doubled value" };
            return list;
        }
        fn callTool(ctx_ptr: *anyopaque, tool_ctx: agent.ToolContext, name: []const u8, args: std.json.Value) anyerror!BridgeCallResult {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.calls += 1;
            if (!std.mem.eql(u8, name, "mock_sum")) return .{ .ok = false, .text = "Unknown tool" };
            const n = args.object.get("n") orelse return .{ .ok = false, .text = "Missing n" };
            const val = switch (n) {
                .integer => n.integer,
                .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return .{ .ok = false, .text = "Bad n" },
                else => return .{ .ok = false, .text = "Bad n" },
            };
            const out = try std.fmt.allocPrint(tool_ctx.allocator, "{d}", .{val * 2});
            return .{ .ok = true, .text = out };
        }
    };

    var mock = MockHost{};
    var bridge = Bridge{
        .context = &mock,
        .get_sandbox = MockHost.getSandbox,
        .list_tools = MockHost.listTools,
        .call_tool = MockHost.callTool,
    };

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tool = try makeCodeExecTool(arena.allocator(), &bridge);

    const cwd = try std.process.currentPathAlloc(std.testing.io, arena.allocator());
    const script =
        \\import zpi
        \\tools = zpi.list_tools()
        \\vals = [int(zpi.call("mock_sum", n=i)) for i in (3, 4, 5)]
        \\print(f"tools={len(tools)} sum={sum(vals)}")
    ;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena.allocator(), "language", .{ .string = "python" });
    try obj.put(arena.allocator(), "code", .{ .string = script });

    const res = try tool.execute(tool.context, .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .cwd = cwd,
    }, .{ .object = obj });

    try std.testing.expect(!res.is_error);
    try std.testing.expectEqual(@as(usize, 3), mock.calls);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "tools=1 sum=24") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "3 bridged tool call(s)") != null);
}
