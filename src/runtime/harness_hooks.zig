//! Shell hook execution, session Markdown export, full history summary, and
//! git diff helpers extracted from `harness.zig`.
const std = @import("std");
const child_process = @import("platform").process;
const zpi = @import("zpi");

pub const HookExecResult = struct {
    exit_code: u32,
    output: []u8,
};

pub fn hookMatchesTool(matcher: []const u8, tool_name: []const u8) bool {
    if (std.mem.eql(u8, matcher, "*")) return true;
    var it = std.mem.splitScalar(u8, matcher, '|');
    while (it.next()) |token| {
        const trimmed = std.mem.trim(u8, token, " \t");
        if (trimmed.len > 0 and (std.mem.eql(u8, trimmed, "*") or std.mem.eql(u8, trimmed, tool_name))) return true;
    }
    return false;
}

pub fn runSandboxedShell(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    sandbox: zpi.sandbox.Config,
    command: []const u8,
    timeout_ms: u32,
    stdin_payload: []const u8,
    max_output_bytes: usize,
    cancel: ?zpi.model.Cancel,
) !HookExecResult {
    if (cancel) |c| if (c.isCanceled()) return error.Canceled;
    const shell = try @import("platform").shell.Shell.native();
    const invocation = try shell.command(allocator, command, "zpi-hook");
    defer invocation.deinit(allocator);
    var child = try zpi.sandbox.spawn(allocator, io, sandbox, .{
        .argv = invocation.argv(),
        .cwd = cwd,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const pid = child.id orelse return error.ChildAlreadyTerminated;
    var completed = false;
    defer if (!completed) {
        child_process.stopGroup(pid, .kill);
        child.kill(io);
    };
    const Runner = struct {
        fn drainAndWait(
            rio: std.Io,
            a: std.mem.Allocator,
            proc: *std.process.Child,
            payload: []const u8,
            cap: usize,
        ) anyerror!HookExecResult {
            if (proc.stdin) |stdin_file| {
                if (payload.len > 0) stdin_file.writeStreamingAll(rio, payload) catch {};
                stdin_file.close(rio);
                proc.stdin = null;
            }
            const stdout = proc.stdout orelse return error.MissingChildStdout;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(a);
            var buf: [4096]u8 = undefined;
            // Always drain stdout to EOF (discarding bytes past `cap`) so verbose
            // hooks cannot deadlock on a full pipe buffer before exit.
            while (true) {
                const n = stdout.readStreaming(rio, &.{&buf}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n == 0) continue;
                if (out.items.len < cap) {
                    const take = @min(n, cap - out.items.len);
                    try out.appendSlice(a, buf[0..take]);
                }
            }
            const waited = try proc.wait(rio);
            const code: u32 = switch (waited) {
                .exited => |c| c,
                .signal => |s| 128 + @as(u32, @intCast(@backingInt(s))),
                .stopped, .unknown => 1,
            };
            return .{ .exit_code = code, .output = try out.toOwnedSlice(a) };
        }
        fn timer(rio: std.Io, ms: u32) std.Io.Cancelable!void {
            try rio.sleep(.fromMilliseconds(@intCast(ms)), .awake);
        }
        fn waitCancel(rio: std.Io, c: zpi.model.Cancel) std.Io.Cancelable!void {
            while (!c.isCanceled()) {
                try rio.sleep(.fromMilliseconds(25), .awake);
            }
        }
    };
    const Done = union(enum) {
        process: anyerror!HookExecResult,
        timeout: std.Io.Cancelable!void,
        canceled: std.Io.Cancelable!void,
    };
    var storage: [3]Done = undefined;
    var sel = std.Io.Select(Done).init(io, &storage);
    defer sel.cancelDiscard();
    try sel.concurrent(.process, Runner.drainAndWait, .{ io, allocator, &child, stdin_payload, max_output_bytes });
    try sel.concurrent(.timeout, Runner.timer, .{ io, timeout_ms });
    if (cancel) |c| try sel.concurrent(.canceled, Runner.waitCancel, .{ io, c });
    return switch (try sel.await()) {
        .process => |r| blk: {
            const res = try r;
            completed = true;
            break :blk res;
        },
        .timeout => blk: {
            child_process.stopGroup(pid, .kill);
            break :blk error.Timeout;
        },
        .canceled => blk: {
            child_process.stopGroup(pid, .kill);
            break :blk error.Canceled;
        },
    };
}

test "runSandboxedShell drains verbose stdout beyond cap and enforces timeout" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // Emit ~128 KiB (> OS pipe buffer) while capping capture at 1 KiB — must not deadlock.
    const verbose = try runSandboxedShell(
        a,
        io,
        ".",
        .{ .mode = .off },
        "yes abcdefghijklmnop | head -n 8000",
        5_000,
        "",
        1024,
        null,
    );
    defer a.free(verbose.output);
    try std.testing.expectEqual(@as(usize, 1024), verbose.output.len);

    // Timeout interrupts a sleeping hook cleanly.
    const timed = runSandboxedShell(a, io, ".", .{ .mode = .off }, "sleep 10", 150, "", 1024, null);
    try std.testing.expectError(error.Timeout, timed);
}

pub fn renderSessionMarkdown(
    allocator: std.mem.Allocator,
    provider: []const u8,
    model_id: []const u8,
    cwd: []const u8,
    session_file: ?[]const u8,
    entries: []const zpi.session.EntryView,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "# Zpi Session Export\n\n- Model: `{s}/{s}`\n- Workspace: `{s}`\n", .{ provider, model_id, cwd });
    if (session_file) |sp| try out.print(allocator, "- Session file: `{s}`\n", .{sp});
    try out.print(allocator, "- Entries on active branch: {d}\n\n---\n\n", .{entries.len});

    var turn_no: usize = 0;
    for (entries) |entry| {
        if (entry.message.role == .system) continue;
        if (entry.compaction) |comp| {
            try out.print(allocator, "## [Compaction ({d} tokens before)]\n\n{s}\n\n", .{ comp.tokens_before, comp.summary });
            continue;
        }
        if (entry.branch_summary) |bs| {
            try out.print(allocator, "## [Branch Summary]\n\n{s}\n\n", .{bs.summary});
            continue;
        }
        switch (entry.message.role) {
            .user => {
                turn_no += 1;
                try out.print(allocator, "## Turn {d} — User\n\n", .{turn_no});
                for (entry.message.content) |part| switch (part) {
                    .text => |t| try out.print(allocator, "{s}\n\n", .{t}),
                    .image => |img| try out.print(allocator, "_[image: {s}, {d} bytes]_\n\n", .{ img.mime_type, img.bytes.len }),
                    else => {},
                };
            },
            .assistant => {
                try out.appendSlice(allocator, "### Assistant\n\n");
                for (entry.message.content) |part| switch (part) {
                    .text => |t| if (t.len > 0) try out.print(allocator, "{s}\n\n", .{t}),
                    .tool_call => |call| {
                        const args_str = std.json.Stringify.valueAlloc(allocator, call.arguments, .{}) catch try allocator.dupe(u8, "{}");
                        defer allocator.free(args_str);
                        try out.print(allocator, "- Tool call `{s}`: `{s}`\n", .{ call.name, args_str[0..@min(args_str.len, 240)] });
                    },
                    else => {},
                };
                try out.append(allocator, '\n');
            },
            .tool_result => {
                const tname = entry.message.tool_name orelse "tool";
                try out.print(allocator, "<details><summary>Tool result: {s}{s}</summary>\n\n```text\n", .{ tname, if (entry.message.is_error) " (error)" else "" });
                for (entry.message.content) |part| switch (part) {
                    .text => |t| try out.appendSlice(allocator, t[0..@min(t.len, 4096)]),
                    .image => |img| try out.print(allocator, "\n[image {s}, {d} bytes]\n", .{ img.mime_type, img.bytes.len }),
                    else => {},
                };
                try out.appendSlice(allocator, "\n```\n</details>\n\n");
            },
            .system => {},
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn formatHistorySummary(
    allocator: std.mem.Allocator,
    entries: []const zpi.session.EntryView,
    raw_arg: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
    const limit: usize = if (trimmed.len > 0) (std.fmt.parseInt(usize, trimmed, 10) catch 100) else 100;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var user_turns: usize = 0;
    var compactions: usize = 0;
    for (entries) |entry| {
        if (entry.compaction != null) compactions += 1 else if (entry.message.role == .user) user_turns += 1;
    }
    try out.print(allocator, "Full Session History ({d} user turns, {d} compaction(s), {d} total entries)\n\n", .{ user_turns, compactions, entries.len });
    if (user_turns == 0 and compactions == 0) {
        try out.appendSlice(allocator, "(no messages yet)\n");
        return out.toOwnedSlice(allocator);
    }
    var shown: usize = 0;
    var turn_idx: usize = 0;
    const skip_turns = user_turns -| limit;
    for (entries) |entry| {
        if (entry.compaction) |comp| {
            try out.print(allocator, "  --- [compaction: {d} tokens before] ---\n", .{comp.tokens_before});
            continue;
        }
        if (entry.message.role != .user) continue;
        turn_idx += 1;
        if (turn_idx <= skip_turns) continue;
        var preview_buf: [120]u8 = undefined;
        var p_len: usize = 0;
        for (entry.message.content) |part| if (part == .text) {
            for (part.text) |c| {
                if (p_len >= preview_buf.len) break;
                preview_buf[p_len] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
                p_len += 1;
            }
        };
        while (p_len > 0 and (preview_buf[p_len - 1] & 0xc0) == 0x80) : (p_len -= 1) {}
        try out.print(allocator, "  #{d:<3} [{s}] {s}\n", .{ turn_idx, entry.id, preview_buf[0..p_len] });
        shown += 1;
    }
    if (skip_turns > 0) {
        try out.print(allocator, "\nShowing last {d} of {d} turns. Run `/history <N>` or `/export` to view all.\n", .{ shown, user_turns });
    } else {
        try out.appendSlice(allocator, "\nTip: run `/export [path.md]` to save the complete uncompacted transcript to Markdown.\n");
    }
    return out.toOwnedSlice(allocator);
}

test "hookMatchesTool matches wildcards, exact names, and pipe-delimited lists" {
    try std.testing.expect(hookMatchesTool("*", "bash"));
    try std.testing.expect(hookMatchesTool("write|edit", "edit"));
    try std.testing.expect(hookMatchesTool(" write | edit ", "write"));
    try std.testing.expect(!hookMatchesTool("write|edit", "read"));
}
