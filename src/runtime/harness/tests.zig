//! Integration unit tests for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const harness_mod = @import("../harness.zig");
const harness_child = @import("child.zig");
const Harness = harness_mod.Harness;
const Event = harness_mod.Event;
const Api = harness_mod.Api;
const checkpoint = harness_mod.checkpoint;
const plan_tools = harness_mod.plan_tools;
const recent_session = @import("recent_session");
const agent = zpi.agent;

test "harness runs prompt against loopback HTTP server without TTY and tracks stats/thinking/tree" {
    const FakeServer = struct {
        listener: *std.Io.net.Server,
        io: std.Io,
        fn serve(self: *@This()) void {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &read_buf);
            var line_buf: [4096]u8 = undefined;
            var content_len: usize = 0;
            while (true) {
                const line = reader.interface.takeDelimiter('\n') catch return orelse return;
                const trimmed = std.mem.trimEnd(u8, line, "\r");
                if (trimmed.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                    content_len = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            if (content_len > 0 and content_len <= line_buf.len) {
                reader.interface.readSliceAll(line_buf[0..content_len]) catch return;
            }
            const body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"harness ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
            var resp_buf: [512]u8 = undefined;
            const header = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(self.io, &write_buf);
            writer.interface.writeAll(header) catch return;
            writer.interface.writeAll(body) catch return;
            writer.interface.flush() catch {};
        }
    };

    const a = std.testing.allocator;
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var server = FakeServer{ .listener = &listener, .io = io };
    var thread = try std.Thread.spawn(.{}, FakeServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port});
    defer a.free(endpoint);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const Capture = struct {
        deltas: usize = 0,
        settled: usize = 0,
        fn emit(ctx: *anyopaque, event: Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .agent => |ev| switch (ev) {
                    .provider => |pev| if (pev == .text_delta) {
                        self.deltas += 1;
                    },
                    .settled => self.settled += 1,
                    else => {},
                },
                else => {},
            }
        }
    };
    var cap = Capture{};

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = ".",
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = endpoint,
        .api_key = "test-key",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, .{ .context = &cap, .emit = Capture.emit });
    defer h.deinit();

    const res = try h.submit("hello harness");
    try std.testing.expect(!res.handled);
    try std.testing.expectEqualStrings("harness ok", res.final_text);
    try std.testing.expectEqual(@as(usize, 1), cap.deltas);
    try std.testing.expectEqual(@as(usize, 1), cap.settled);

    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, try h.setThinking("high"));
    try std.testing.expectEqual(zpi.model.ThinkingLevel.xhigh, try h.cycleThinking());
    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, try h.cycleThinking());
    try std.testing.expectEqual(zpi.model.ThinkingLevel.off, try h.cycleThinking());
    _ = try h.setThinking("high");
    const stats = try h.sessionStats();
    try std.testing.expectEqual(@as(usize, 2), stats.total_messages);
    try std.testing.expectEqual(@as(usize, 1), stats.user_messages);
    try std.testing.expectEqual(@as(usize, 1), stats.assistant_messages);
    try std.testing.expect(stats.context_tokens_estimate > 0);

    const switched_arg = try a.dupe(u8, "anthropic/claude-sonnet-4-5:medium");
    _ = try h.switchModel(switched_arg);
    @memset(switched_arg, 'X');
    a.free(switched_arg);
    const after_switch = h.statusSummary();
    try std.testing.expectEqualStrings("anthropic", after_switch.provider);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", after_switch.model);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.medium, after_switch.thinking_level);
}

test "harness lists and resumes sessions in session_dir without mutating state on error" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const host = try std.process.currentPathAlloc(io, a);
    defer a.free(host);
    const dir = try std.fs.path.resolveAlloc(a, &.{ host, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);

    const audit_path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    defer a.free(audit_path);
    const s1_path = try std.fs.path.join(a, &.{ dir, "s1.jsonl" });
    defer a.free(s1_path);
    const s2_path = try std.fs.path.join(a, &.{ dir, "s2.jsonl" });
    defer a.free(s2_path);

    {
        var s1 = try zpi.session.Store.create(a, io, s1_path, dir);
        defer s1.deinit();
        _ = try s1.appendMessage(.{ .role = .system, .content = &.{.{ .text = "sys" }} });
        _ = try s1.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session one prompt" }} });
        _ = try s1.appendMessage(.{ .role = .assistant, .content = &.{.{ .text = "session one answer" }} });
    }
    {
        var s2 = try zpi.session.Store.create(a, io, s2_path, dir);
        defer s2.deinit();
        _ = try s2.appendMessage(.{ .role = .system, .content = &.{.{ .text = "sys" }} });
        _ = try s2.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session two prompt" }} });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .session = s1_path,
        .session_dir = dir,
        .security_mode = .secure,
        .sandbox_mode = .off,
        .audit_log = audit_path,
        .allow_capabilities = &.{.process_exec},
        .request_capabilities = &.{.filesystem_write},
        .session_capabilities = &.{.clipboard_write},
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const listed = try h.listSessions(a);
    defer recent_session.freeList(a, listed);
    try std.testing.expectEqual(@as(usize, 2), listed.len);

    const initial_grant = try h.authorizeClipboard();
    try std.testing.expectEqual(zpi.security.PolicySource.session, initial_grant.result.policy_source);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    h.audit_sink.allocator = failing.allocator();
    const failed_authorization = h.authorize(.filesystem_write, .builtin_tool, .path, null);
    h.audit_sink.allocator = a;
    try std.testing.expectError(error.OutOfMemory, failed_authorization);
    const once = try h.authorize(.filesystem_write, .builtin_tool, .path, null);
    try std.testing.expect(once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.request, once.result.policy_source);
    try std.testing.expectEqual(@as(?u64, 2), once.event_id);
    try std.testing.expect(!(try h.authorize(.filesystem_write, .builtin_tool, .path, null)).result.allowed());
    try std.testing.expect(initial_grant.result.allowed());
    // Resuming an already-active session succeeds without hitting self-lock.
    _ = try h.resumeSession(s1_path);
    try std.testing.expectEqual(@as(usize, 2), (try h.sessionStats()).total_messages);

    // Resuming a missing session fails closed and preserves active s1 state.
    try std.testing.expectError(error.FileNotFound, h.resumeSession("missing.jsonl"));
    try std.testing.expectEqualStrings(s1_path, (try h.sessionStats()).file_path.?);

    try std.testing.expect((try h.authorizeClipboard()).result.allowed());

    // Resuming s2 switches store and runtime cleanly and expires session grants.
    _ = try h.resumeSession(s2_path);
    const stats2 = try h.sessionStats();
    try std.testing.expectEqualStrings(s2_path, stats2.file_path.?);
    try std.testing.expectEqual(@as(usize, 1), stats2.total_messages);
    const expired_grant = try h.authorizeClipboard();
    try std.testing.expect(!expired_grant.result.allowed());
    // Record a terminal result after the scope that authorized it has expired.
    try h.auditOutcome(.allowed, initial_grant);
    const invocation_grant = try h.authorize(.process_exec, .system, .command, null);
    try std.testing.expect(invocation_grant.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.invocation, invocation_grant.result.policy_source);

    const canceled_path = try std.fs.path.join(a, &.{ dir, "canceled-shell-effect" });
    defer a.free(canceled_path);
    const canceled_command = try std.fmt.allocPrint(a, "touch '{s}'", .{canceled_path});
    defer a.free(canceled_command);
    var interrupt = try zpi.model.Interrupt.init();
    defer interrupt.deinit(io);
    interrupt.trigger();
    try std.testing.expectError(error.Canceled, h.executeUserShell(a, canceled_command, interrupt.cancel()));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, canceled_path, .{}));

    h.grants[0].effect = .deny;
    const denied_path = try std.fs.path.join(a, &.{ dir, "denied-shell-effect" });
    defer a.free(denied_path);
    const denied_command = try std.fmt.allocPrint(a, "touch '{s}'", .{denied_path});
    defer a.free(denied_command);
    try std.testing.expectError(error.CapabilityDenied, h.executeUserShell(a, denied_command, null));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, denied_path, .{}));
    h.grants[0].effect = .allow;

    const failed = try h.executeUserShell(a, "exit 7", null);
    defer a.free(failed.text);
    try std.testing.expect(failed.is_error);
    const succeeded = try h.executeUserShell(a, "true", null);
    defer a.free(succeeded.text);
    try std.testing.expect(!succeeded.is_error);

    const security_audit = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
    defer a.free(security_audit);
    const audit_run_id = try std.fmt.allocPrint(a, "{x}", .{&h.audit_sink.run_id});
    defer a.free(audit_run_id);
    const initial_event_number: i64 = @intCast(initial_grant.event_id.?);
    const denied_event_number: i64 = @intCast(expired_grant.event_id.?);
    var audit_lines = std.mem.splitScalar(u8, security_audit, '\n');
    var session_authorization_found = false;
    var session_operation_found = false;
    while (audit_lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        const value = parsed.value;
        const event_id = value.object.get("eventId").?.integer;
        const parent_id = value.object.get("parentId").?;
        const event = value.object.get("event").?.string;
        const run_id = value.object.get("runId").?.string;
        if (std.mem.eql(u8, run_id, audit_run_id) and std.mem.eql(u8, event, "authorization") and event_id == initial_event_number) {
            try std.testing.expectEqualStrings("session", value.object.get("policySource").?.string);
            session_authorization_found = true;
        } else if (std.mem.eql(u8, run_id, audit_run_id) and std.mem.eql(u8, event, "operation") and parent_id == .integer and parent_id.integer == initial_event_number) {
            try std.testing.expectEqualStrings("session", value.object.get("policySource").?.string);
            try std.testing.expectEqualStrings("allowed", value.object.get("outcome").?.string);
            try std.testing.expectEqualStrings("allow", value.object.get("decision").?.string);
            try std.testing.expectEqualStrings("clipboard.write", value.object.get("capability").?.string);
            try std.testing.expect(event_id > denied_event_number);
            session_operation_found = true;
        }
        if (parent_id == .integer) try std.testing.expect(parent_id.integer != denied_event_number);
    }
    try std.testing.expect(session_authorization_found);
    try std.testing.expect(session_operation_found);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"cancelled\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"reason\":\"explicit-deny\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"allowed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, canceled_path) == null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, denied_path) == null);

    // Exiting a fresh Harness without any non-system conversation record must
    // not leave an empty .jsonl file on disk.
    const empty_path = try std.fs.path.join(a, &.{ dir, "unused-empty.jsonl" });
    defer a.free(empty_path);
    {
        const unused = try Harness.create(a, io, &env, .{
            .host_cwd = dir,
            .session = empty_path,
            .session_dir = dir,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer unused.deinit();
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, empty_path, .{}));

    // Steering queue push/drain/pop preserve FIFO order and trimming.
    try h.pushSteering("   ");
    try std.testing.expectEqual(@as(usize, 0), h.steeringCount());
    try h.pushSteering("  first steer  ");
    try h.pushSteering("second steer");
    try std.testing.expectEqual(@as(usize, 2), h.steeringCount());
    const popped = (try Harness.popSteeringErased(h, a)).?;
    defer a.free(popped);
    try std.testing.expectEqualStrings("first steer", popped);
    try std.testing.expectEqual(@as(usize, 1), h.steeringCount());
    const drained = try h.drainSteering(a);
    defer {
        for (drained) |item| a.free(item);
        a.free(drained);
    }
    try std.testing.expectEqual(@as(usize, 1), drained.len);
    try std.testing.expectEqualStrings("second steer", drained[0]);
    try std.testing.expectEqual(@as(usize, 0), h.steeringCount());
}

test "new session revokes its grants without restoring consumed grants" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const audit_path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    defer a.free(audit_path);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .session_dir = dir,
        .security_mode = .secure,
        .audit_log = audit_path,
        .request_capabilities = &.{.clipboard_write},
        .session_capabilities = &.{.process_exec},
        .allow_capabilities = &.{.filesystem_read},
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();
    try std.testing.expect((try h.authorizeClipboard()).result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.session, (try h.authorize(.process_exec, .system, .command, null)).result.policy_source);
    _ = try h.newSession();
    try std.testing.expect(!(try h.authorizeClipboard()).result.allowed());
    try std.testing.expect(!(try h.authorize(.process_exec, .system, .command, null)).result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.invocation, (try h.authorize(.filesystem_read, .builtin_tool, .path, null)).result.policy_source);
}

test "phase 1: target rules, one-time interactive approvals/denials, and headless audit records" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const ws = try std.fs.path.join(a, &.{ dir, "ws" });
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    const audit_path = try std.fs.path.join(a, &.{ dir, "phase1-audit.jsonl" });
    defer a.free(audit_path);
    const policy_path = try std.fs.path.join(a, &.{ dir, "phase1-policy.json" });
    defer a.free(policy_path);

    const policy_json = try a.print(
        \\{{"version":1,"grants":[
        \\  {{"capability":"filesystem.write","effect":"allow","target":{{"kind":"path","value":"{s}","match":"subtree"}}}},
        \\  {{"capability":"process.exec","effect":"allow","target":{{"kind":"command","value":"git","match":"prefix"}}}},
        \\  {{"capability":"network.connect","effect":"allow","target":{{"kind":"url","value":"https://api.example.com","match":"origin"}}}}
        \\]}}
    , .{ws});
    defer a.free(policy_json);
    {
        const f = try std.Io.Dir.cwd().createFile(io, policy_path, .{ .exclusive = true, .permissions = try @import("platform").filesystem.privatePermissions() });
        defer f.close(io);
        try @import("platform").filesystem.restrictPrivate(f);
        try f.writeStreamingAll(io, policy_json);
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = ws,
        .session_dir = dir,
        .security_mode = .secure,
        .security_policy_file = policy_path,
        .audit_log = audit_path,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    // Persistent target-scoped rules allow matching path, command, and URL origin.
    const ws_file = try std.fs.path.join(a, &.{ ws, "ok.txt" });
    defer a.free(ws_file);
    try std.testing.expect((try h.authorizeTarget(.filesystem_write, .builtin_tool, .path, ws_file, null)).result.allowed());
    try std.testing.expect((try h.authorizeTarget(.process_exec, .builtin_tool, .command, "git status", null)).result.allowed());
    try std.testing.expect((try h.authorizeTarget(.network_connect, .builtin_tool, .url, "https://api.example.com/v1", null)).result.allowed());

    // Headless (approval == null) fails closed on non-matching targets.
    const headless_denied = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "curl https://evil.test", null);
    try std.testing.expect(!headless_denied.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.validation, headless_denied.result.policy_source);
    try std.testing.expectEqualStrings("missing-grant", headless_denied.result.reason);

    // Interactive one-time approval: approve once, then deny next time (does not persist).
    const PromptStub = struct {
        next: zpi.security.ApprovalOutcome = .approved,
        calls: usize = 0,
        fn approve(raw: ?*anyopaque, _: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return self.next;
        }
    };
    var stub: PromptStub = .{ .next = .approved };
    h.approval = PromptStub.approve;
    h.approval_context = &stub;

    const approved_once = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "echo once", null);
    try std.testing.expect(approved_once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.approval, approved_once.result.policy_source);
    try std.testing.expectEqualStrings("interactive-approval", approved_once.result.reason);

    stub.next = .denied;
    const denied_once = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "echo once", null);
    try std.testing.expect(!denied_once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.approval, denied_once.result.policy_source);
    try std.testing.expectEqualStrings("interactive-denial", denied_once.result.reason);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    // Audit log records every approval and denial without leaking raw paths, commands, or URLs.
    const audit_bytes = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
    defer a.free(audit_bytes);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"interactive-approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"interactive-denial\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"missing-grant\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"policySource\":\"approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "evil.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "echo once") == null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, ws_file) == null);

    // Dynamic session grant activates for the current session and expires on newSession().
    h.approval = null;
    try h.addSessionGrant(.clipboard_write);
    const dynamic_allowed = try h.authorizeClipboard();
    try std.testing.expect(dynamic_allowed.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.session, dynamic_allowed.result.policy_source);
    h.expireSessionGrants();
    const dynamic_expired = try h.authorizeClipboard();
    try std.testing.expect(!dynamic_expired.result.allowed());
    // Adding a new session grant after expiry does not resurrect previously expired grants.
    try h.addSessionGrant(.filesystem_read);
    try std.testing.expect((try h.authorize(.filesystem_read, .builtin_tool, .path, null)).result.allowed());
    try std.testing.expect(!(try h.authorizeClipboard()).result.allowed());
}

test "harness tiered routing fails over on primary 503 and routes compaction to compaction tier model" {
    const FakeRouterServer = struct {
        listener: *std.Io.net.Server,
        io: std.Io,
        stop: std.atomic.Value(bool) = .init(false),
        saw_primary: std.atomic.Value(usize) = .init(0),
        saw_fallback: std.atomic.Value(usize) = .init(0),
        saw_compactor: std.atomic.Value(usize) = .init(0),

        fn serve(self: *@This()) void {
            var handled: usize = 0;
            while (handled < 3 and !self.stop.load(.acquire)) : (handled += 1) {
                const stream = self.listener.accept(self.io) catch return;
                defer stream.close(self.io);
                if (self.stop.load(.acquire)) return;
                var read_buf: [8192]u8 = undefined;
                var reader = stream.reader(self.io, &read_buf);
                var body_buf: [16384]u8 = undefined;
                var content_len: usize = 0;
                while (true) {
                    const line = reader.interface.takeDelimiter('\n') catch return orelse return;
                    const trimmed = std.mem.trimEnd(u8, line, "\r");
                    if (trimmed.len == 0) break;
                    if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                        content_len = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed["content-length:".len..], " \t"), 10) catch 0;
                    }
                }
                const read_len = @min(content_len, body_buf.len);
                if (read_len > 0) {
                    reader.interface.readSliceAll(body_buf[0..read_len]) catch return;
                }
                const req_body = body_buf[0..read_len];
                var write_buf: [1024]u8 = undefined;
                var writer = stream.writer(self.io, &write_buf);

                if (std.mem.indexOf(u8, req_body, "\"primary-model\"") != null) {
                    _ = self.saw_primary.fetchAdd(1, .monotonic);
                    const err_body = "{\"error\":{\"message\":\"upstream overloaded\"}}";
                    var hdr_buf: [256]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{err_body.len}) catch return;
                    writer.interface.writeAll(hdr) catch return;
                    writer.interface.writeAll(err_body) catch return;
                    writer.interface.flush() catch {};
                } else if (std.mem.indexOf(u8, req_body, "\"fallback-model\"") != null) {
                    _ = self.saw_fallback.fetchAdd(1, .monotonic);
                    const ok_body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"served by fallback\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
                    var hdr_buf: [256]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ok_body.len}) catch return;
                    writer.interface.writeAll(hdr) catch return;
                    writer.interface.writeAll(ok_body) catch return;
                    writer.interface.flush() catch {};
                } else if (std.mem.indexOf(u8, req_body, "\"compactor-mini\"") != null) {
                    _ = self.saw_compactor.fetchAdd(1, .monotonic);
                    const comp_body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"## Goal\\nCompacted by mini tier\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
                    var hdr_buf: [256]u8 = undefined;
                    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{comp_body.len}) catch return;
                    writer.interface.writeAll(hdr) catch return;
                    writer.interface.writeAll(comp_body) catch return;
                    writer.interface.flush() catch {};
                } else {
                    break;
                }
            }
        }
    };

    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var server = FakeRouterServer{ .listener = &listener, .io = io };
    var thread = try std.Thread.spawn(.{}, FakeRouterServer.serve, .{&server});
    defer thread.join();
    defer {
        server.stop.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", port)) |wake_addr| {
            if (wake_addr.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        } else |_| {}
    }

    const models_path = try std.fs.path.join(a, &.{ root, "models.json" });
    defer a.free(models_path);
    const models_json = try a.print(
        \\{{
        \\  "providers": {{
        \\    "mock": {{
        \\      "api": "openai-completions",
        \\      "baseUrl": "http://127.0.0.1:{d}/v1",
        \\      "apiKey": "test-key",
        \\      "models": [
        \\        {{ "id": "primary-model", "contextWindow": 32768 }},
        \\        {{ "id": "fallback-model", "contextWindow": 32768 }},
        \\        {{ "id": "compactor-mini", "contextWindow": 32768 }}
        \\      ]
        \\    }}
        \\  }}
        \\}}
    , .{port});
    defer a.free(models_json);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = models_path, .data = models_json });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const fallbacks = [_][]const u8{"mock/fallback-model"};
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .models_file = models_path,
        .provider = "mock",
        .model = "primary-model",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .settings = .{
            .retry = .{ .enabled = false, .max_retries = 0 },
            .routing = .{
                .compaction = "mock/compactor-mini",
                .fallbacks = &fallbacks,
            },
        },
    }, null);
    defer h.deinit();

    // 1. Primary returns 503 -> falls back to mock/fallback-model cleanly.
    const res = try h.submit("hello routed");
    try std.testing.expectEqualStrings("served by fallback", res.final_text);
    try std.testing.expectEqual(@as(usize, 1), server.saw_primary.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), server.saw_fallback.load(.monotonic));

    // 2. Manual compaction routes summarization to mock/compactor-mini.
    const compacted = try h.compact("");
    try std.testing.expect(compacted);
    try std.testing.expectEqual(@as(usize, 1), server.saw_compactor.load(.monotonic));
    const comp_stats = h.compactionUsageSummary();
    try std.testing.expectEqual(@as(usize, 1), comp_stats.requests);
    try std.testing.expect(comp_stats.mixed_models);
}

test "harness rewind --branch rejects unknown leaf BEFORE mutating workspace files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const target_file = try std.fs.path.join(a, &.{ root, "keep.txt" });
    defer a.free(target_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "original\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "test-key",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    // Seed a checkpoint referencing a non-existent conversation leaf.
    try h.checkpoints.beginTurn(a, "Edit keep", "ffffffffffffffff");
    try h.checkpoints.recordBeforeWrite(a, io, root, "keep.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "modified\n" });
    h.checkpoints.commitTurn(a);

    try std.testing.expectError(error.UnknownSessionEntry, h.rewind(a, "1 --branch"));
    const after = try std.Io.Dir.cwd().readFileAlloc(io, target_file, a, .limited(1024));
    defer a.free(after);
    try std.testing.expectEqualStrings("modified\n", after);
}

test "R3-7 SessionUsageTracker locks per-request pricing across model switches and Harness tracks session_generation on active resume" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // 1. Per-request pricing: Model A (Anthropic, expensive) followed by switch to Model B (OpenAI, cheap)
    // must NEVER reprice Model A's tokens or recalculate Model A's Anthropic total_tokens.
    var tracker: harness_mod.SessionUsageTracker = .{};
    const expensive_anthropic: harness_mod.ModelCost = .{
        .input = 3.0,
        .output = 15.0,
        .cache_read = 0.3,
        .cache_write = 3.75,
    };
    const cheap_openai: harness_mod.ModelCost = .{
        .input = 0.1,
        .output = 0.4,
        .cache_read = 0.025,
    };

    tracker.beginRequest("anthropic", "claude-sonnet", "anthropic", "claude-sonnet", .anthropic_messages, expensive_anthropic);
    tracker.updateActiveUsage(.{ .input_tokens = 1_000_000, .output_tokens = 100_000, .cache_read_tokens = 500_000 });
    tracker.flushActive();

    // Switch primary model to openai/gpt-4.1-mini BEFORE making another request:
    // Model A cost must stay exact ($3.00 + $1.50 + $0.15 = $4.65) and Anthropic total_tokens = 1,600,000.
    const snap_switched = tracker.snapshot("openai", "gpt-4.1-mini", .openai_completions);
    try std.testing.expect(snap_switched.primary_differs_from_current);
    try std.testing.expectEqual(@as(u64, 1_600_000), snap_switched.primary.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 4.65), snap_switched.primary.estimated_usd, 1e-6);

    // Second request on Model B adds ONLY Model B's cost ($0.10 + $0.04 = $0.14) and OpenAI total_tokens (1,100,000).
    tracker.beginRequest("openai", "gpt-4.1-mini", "openai", "gpt-4.1-mini", .openai_completions, cheap_openai);
    tracker.updateActiveUsage(.{ .input_tokens = 1_000_000, .output_tokens = 100_000 });
    const snap_both = tracker.snapshot("openai", "gpt-4.1-mini", .openai_completions);
    try std.testing.expect(snap_both.primary.mixed_models);
    try std.testing.expectEqual(@as(u64, 2_700_000), snap_both.primary.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 4.79), snap_both.primary.estimated_usd, 1e-6);

    // 2. Resuming the already-active session does NOT bump session_generation (preserving adapter + harness totals),
    // whereas creating a new session or resuming a different session DOES bump session_generation.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const s1_path = try std.fs.path.join(a, &.{ root, "s1.jsonl" });
    defer a.free(s1_path);
    const s2_path = try std.fs.path.join(a, &.{ root, "s2.jsonl" });
    defer a.free(s2_path);
    {
        var st1 = try zpi.session.Store.create(a, io, s1_path, root);
        defer st1.deinit();
        _ = try st1.appendMessage(.{ .role = .user, .content = &.{.{ .text = "hi s1" }} });
        var st2 = try zpi.session.Store.create(a, io, s2_path, root);
        defer st2.deinit();
        _ = try st2.appendMessage(.{ .role = .user, .content = &.{.{ .text = "hi s2" }} });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session = s1_path,
        .session_dir = root,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "test-key",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const gen0 = h.session_generation;
    _ = try h.resumeSession(s1_path);
    try std.testing.expectEqual(gen0, h.session_generation);

    _ = try h.resumeSession(s2_path);
    try std.testing.expect(h.session_generation != gen0);
    const gen1 = h.session_generation;
    _ = try h.newSession();
    try std.testing.expect(h.session_generation != gen1);

    // R4-6: Stale background subagent usage from an earlier session generation MUST NOT charge the new session.
    h.recordSubagentUsageForGeneration(gen0, h.selection, .{ .input_tokens = 999, .output_tokens = 111 }, 1);
    try std.testing.expectEqual(@as(usize, 0), h.subagentUsageSummary().requests);
    try std.testing.expectEqual(@as(u64, 0), h.subagentUsageSummary().usage.input_tokens);

    h.recordSubagentUsageForGeneration(h.currentSessionGeneration(), h.selection, .{ .input_tokens = 250, .output_tokens = 50 }, 1);
    try std.testing.expectEqual(@as(usize, 1), h.subagentUsageSummary().requests);
    try std.testing.expectEqual(@as(u64, 250), h.subagentUsageSummary().usage.input_tokens);

    // R4-3: If branch commit fails (canceled right before commit), rewind --branch compensates workspace
    // files back to their pre-rewind state so disk and conversation remain consistent.
    const r3_file = try std.fs.path.join(a, &.{ root, "sync.txt" });
    defer a.free(r3_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r3_file, .data = "before-edit\n" });
    const leaf1 = try h.store.appendMessage(.{ .role = .user, .content = &.{.{ .text = "turn 1" }} });
    _ = try h.store.appendMessage(.{ .role = .assistant, .content = &.{.{ .text = "reply 1" }} });
    try h.checkpoints.beginTurn(a, "Edit sync", leaf1);
    try h.checkpoints.recordBeforeWrite(a, io, root, "sync.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = r3_file, .data = "after-edit\n" });
    h.checkpoints.commitTurn(a);

    var interrupt = try zpi.model.Interrupt.init();
    defer interrupt.deinit(io);
    h.runtime.cancel = interrupt.cancel();
    interrupt.trigger();
    try std.testing.expectError(error.Canceled, h.rewind(a, "1 --branch"));
    const disk_after_cancel = try std.Io.Dir.cwd().readFileAlloc(io, r3_file, a, .limited(1024));
    defer a.free(disk_after_cancel);
    try std.testing.expectEqualStrings("after-edit\n", disk_after_cancel);
}

test "newSession and switching sessions via resumeSession clear todo_store while same-session resume keeps it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);

    const s1_path = try std.fs.path.join(a, &.{ root, "todo-s1.jsonl" });
    defer a.free(s1_path);
    const s2_path = try std.fs.path.join(a, &.{ root, "todo-s2.jsonl" });
    defer a.free(s2_path);
    {
        var st1 = try zpi.session.Store.create(a, io, s1_path, root);
        defer st1.deinit();
        _ = try st1.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session 1" }} });
        var st2 = try zpi.session.Store.create(a, io, s2_path, root);
        defer st2.deinit();
        _ = try st2.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session 2" }} });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session_dir = root,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "test-key",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"content":"finish refactor","status":"in_progress"}]
    , .{});
    defer parsed.deinit();

    // 1. Fresh pending_create session with plugin_count > 0 hits the actual early-return
    // fast path (session_generation unchanged) and must still clear todo_store.
    try std.testing.expect(h.store.pending_create);
    const gen_before = h.currentSessionGeneration();
    h.plugin_count = 1;
    defer h.plugin_count = 0;
    try h.todo_store.replaceFromValue(io, a, parsed.value);
    var footer_buf: [96]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), h.todoCount());
    try std.testing.expect(h.formatTodoFooter(&footer_buf).len > 0);
    _ = try h.newSession();
    h.plugin_count = 0;
    try std.testing.expectEqual(gen_before, h.currentSessionGeneration());
    try std.testing.expectEqual(@as(usize, 0), h.todoCount());
    try std.testing.expectEqual(@as(usize, 0), h.formatTodoFooter(&footer_buf).len);

    // 2. Non-pending session: `/new` clears todo_store.
    _ = try h.resumeSession(s1_path);
    try h.todo_store.replaceFromValue(io, a, parsed.value);
    try std.testing.expectEqual(@as(usize, 1), h.todoCount());
    _ = try h.newSession();
    try std.testing.expectEqual(@as(usize, 0), h.todoCount());
    try std.testing.expectEqual(@as(usize, 0), h.formatTodoFooter(&footer_buf).len);

    // 3. Resuming the SAME active session keeps todo_store; switching to a DIFFERENT session clears it.
    _ = try h.resumeSession(s1_path);
    try h.todo_store.replaceFromValue(io, a, parsed.value);
    _ = try h.resumeSession(s1_path);
    try std.testing.expectEqual(@as(usize, 1), h.todoCount());
    _ = try h.resumeSession(s2_path);
    try std.testing.expectEqual(@as(usize, 0), h.todoCount());
    try std.testing.expectEqual(@as(usize, 0), h.formatTodoFooter(&footer_buf).len);
}

test "switchModel resets implicit defaultThinkingLevel on unconfigured models but preserves explicit thinking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);
    const models_path = try std.fs.path.join(a, &.{ root, "models.json" });
    defer a.free(models_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = models_path,
        .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","apiKey":"k","models":[{"id":"thinker","defaultThinkingLevel":"max"},{"id":"plain"}]}}}
        ,
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session_dir = root,
        .models_file = models_path,
        .provider = "fixture",
        .model = "thinker",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, h.thinking_level);
    try std.testing.expect(!h.explicit_thinking);

    // Switching to an unconfigured model drops the previous model's implicit default.
    _ = try h.switchModel("fixture/plain");
    try std.testing.expectEqual(zpi.model.ThinkingLevel.off, h.thinking_level);

    // Switching back picks up thinker's implicit default again.
    _ = try h.switchModel("fixture/thinker");
    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, h.thinking_level);

    // Once the user sets an explicit level, switching preserves it.
    _ = try h.setThinking("high");
    try std.testing.expect(h.explicit_thinking);
    _ = try h.switchModel("fixture/plain");
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, h.thinking_level);
    const snap = h.snapshotModelConfig();
    defer snap.deinit();
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, snap.thinking_level);
    try std.testing.expect(snap.explicit_thinking);
    try std.testing.expectEqualStrings("plain", snap.selection.model);

    // Startup `--session <A> --model B` must not inherit A's implicit defaultThinkingLevel,
    // while an explicitly saved thinking level IS preserved across `--model B`.
    const implicit_sess = try std.fs.path.join(a, &.{ root, "implicit-think.jsonl" });
    defer a.free(implicit_sess);
    {
        var st = try zpi.session.Store.create(a, io, implicit_sess, root);
        defer st.deinit();
        try st.setSessionConfig(.{
            .provider = "fixture",
            .model = "thinker",
            .thinking = .max,
            .explicit_thinking = false,
        });
        _ = try st.appendMessage(.{ .role = .user, .content = &.{.{ .text = "hi" }} });
    }
    const h_override = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session = implicit_sess,
        .session_dir = root,
        .models_file = models_path,
        .provider = "fixture",
        .model = "plain",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h_override.deinit();
    try std.testing.expectEqual(zpi.model.ThinkingLevel.off, h_override.thinking_level);
    try std.testing.expect(!h_override.explicit_thinking);

    const explicit_sess = try std.fs.path.join(a, &.{ root, "explicit-think.jsonl" });
    defer a.free(explicit_sess);
    {
        var st = try zpi.session.Store.create(a, io, explicit_sess, root);
        defer st.deinit();
        try st.setSessionConfig(.{
            .provider = "fixture",
            .model = "thinker",
            .thinking = .high,
            .explicit_thinking = true,
        });
        _ = try st.appendMessage(.{ .role = .user, .content = &.{.{ .text = "hi" }} });
    }
    const h_explicit = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session = explicit_sess,
        .session_dir = root,
        .models_file = models_path,
        .provider = "fixture",
        .model = "plain",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h_explicit.deinit();
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, h_explicit.thinking_level);
    try std.testing.expect(h_explicit.explicit_thinking);
}

test "turn_error still fires after turn_started when reconcile fails with SessionCommitFailed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);

    const Recorder = struct {
        started: usize = 0,
        errors: usize = 0,
        last_err: ?anyerror = null,
        fn emit(ctx: *anyopaque, event: Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .turn_started => self.started += 1,
                .turn_error => |err| {
                    self.errors += 1;
                    self.last_err = err;
                },
                else => {},
            }
        }
    };
    const FailingProvider = struct {
        runtime: *agent.Agent,
        fn run(ctx: *anyopaque, _: std.mem.Allocator, _: []const zpi.model.Message, _: []const zpi.model.ToolDefinition, _: zpi.model.EventSink) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.runtime.commit_failed = true;
            return error.ProviderHttpError;
        }
    };

    var rec: Recorder = .{};
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .session_dir = root,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "test-key",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, .{ .context = &rec, .emit = Recorder.emit });
    defer h.deinit();

    var failing = FailingProvider{ .runtime = &h.runtime };
    h.runtime.provider = .{ .context = &failing, .run_fn = FailingProvider.run };
    h.runtime.retry.enabled = false;

    const err = h.submit("trigger commit failure");
    try std.testing.expectError(error.SessionCommitFailed, err);
    try std.testing.expectEqual(@as(usize, 1), rec.started);
    try std.testing.expectEqual(@as(usize, 1), rec.errors);
    try std.testing.expectEqual(@as(?anyerror, error.SessionCommitFailed), rec.last_err);
}

test "reload stages a literal model and auth, keeps pinned readers and rolls back malformed input" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", dir);

    const first =
        \\{"providers":{"relay":{"baseUrl":"https://old.invalid","models":[{"id":"org/a:high","defaultThinkingLevel":"low"}]}}}
    ;
    const second =
        \\{"providers":{"relay":{"api":"anthropic-messages","baseUrl":"https://new.invalid","models":[{"id":"org/a:high","contextWindow":64000,"defaultThinkingLevel":"medium"}]}}}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data = first });
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data =
        \\{"relay":{"type":"api_key","key":"old-key"}}
    });
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .provider = "relay",
        .model = "org/a:high",
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();
    const pinned = h.snapshotModelConfig();
    defer pinned.deinit();
    var listed = (try h.switchModel("")).listed;
    defer listed.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data =
        \\{"defaultProvider":"openai","defaultModel":"another","sandboxMode":"off","defaultThinkingLevel":"max"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data = second });
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data =
        \\{"relay":{"type":"api_key","key":"new-key"}}
    });
    const changed = try h.reloadModels();
    try std.testing.expectEqualStrings("org/a:high", changed.model);
    try std.testing.expectEqual(Api.anthropic_messages, changed.api);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.medium, changed.thinking_level);
    try std.testing.expectEqual(@as(u32, 64000), changed.context_window);
    try std.testing.expectEqualStrings("https://new.invalid/v1/messages", h.anthropic_client.config.endpoint);
    try std.testing.expectEqualStrings("new-key", h.anthropic_client.config.api_key);
    try std.testing.expectEqualStrings("old-key", pinned.selection.api_key);
    try std.testing.expectEqualStrings("https://old.invalid/chat/completions", pinned.selection.endpoint);
    try std.testing.expectEqualStrings("org/a:high", listed.active_model);
    try std.testing.expect(h.settings.default_provider == null);
    _ = try h.setThinking("max");
    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data = first });
    // Auth was auto-bound to https://new.invalid during the reload above; switching
    // models.json back to https://old.invalid strips the mismatched credential.
    try h.reloadAuth();
    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, h.openai_client.config.thinking_level);
    try std.testing.expectEqualStrings("", h.openai_client.config.api_key);
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data =
        \\{"relay":{"type":"api_key","key":"new-key","endpoint":"https://old.invalid"}}
    });
    try h.reloadAuth();
    try std.testing.expectEqualStrings("new-key", h.openai_client.config.api_key);

    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"relay":{"baseUrl":"invalid"}}}
    });
    try std.testing.expectError(error.InvalidBaseUrl, h.reloadModels());
    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data = second });
    for ([_][]const u8{ "", "{", "{\"relay\":{}}" }) |bad_auth| {
        try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = bad_auth });
        try std.testing.expectError(error.InvalidAuthFile, h.reloadModels());
    }
    try std.testing.expectEqualStrings("new-key", h.openai_client.config.api_key);
    try std.testing.expectEqual(Api.openai_completions, h.selection.api);
    const status = try h.reloadStatusAlloc(a, false);
    defer a.free(status);
    try std.testing.expect(std.mem.indexOf(u8, status, "PI_CODING_AGENT_DIR") != null);
    for ([_][]const u8{ "new-key", "old.invalid", dir }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, status, secret) == null);
    }
}

test "failed session config sidecar write preserves the active strings" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "session.jsonl" });
    defer a.free(path);
    var store = try zpi.session.Store.create(a, io, path, dir);
    defer store.deinit();
    try store.setSessionConfig(.{ .provider = "relay", .model = "current", .thinking = .low });
    // Escaping the control bytes takes the sidecar past its 4 KiB limit.
    const long_id: [1024]u8 = @splat(1);
    try std.testing.expectError(error.InvalidSessionConfig, store.setSessionConfig(.{
        .provider = "relay",
        .model = &long_id,
        .thinking = .max,
    }));
    try std.testing.expectEqualStrings("current", store.session_config.?.model);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.low, store.session_config.?.thinking);
}

test "read-only session mode restricts toolset, narrows sandbox, and blocks mutating host actions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const target_file = try std.fs.path.join(a, &.{ root, "rewind.txt" });
    defer a.free(target_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "before\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .sandbox_mode = .off,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "http://127.0.0.1:1/v1",
        .api_key = "fixture",
        .no_proxy = true,
        .no_session = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const has = struct {
        fn tool(tools: []const agent.Tool, name: []const u8) bool {
            for (tools) |t| if (std.mem.eql(u8, t.definition.name, name)) return true;
            return false;
        }
    }.tool;

    try h.checkpoints.beginTurn(a, "Edit rewind", null);
    try h.checkpoints.recordBeforeWrite(a, io, root, "rewind.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "after\n" });
    h.checkpoints.commitTurn(a);

    try std.testing.expectEqual(harness_mod.SessionMode.default, h.session_mode);
    try std.testing.expect(has(h.runtime.tools, "write"));
    try std.testing.expect(has(h.runtime.tools, "bash"));
    try std.testing.expectEqual(zpi.sandbox.Mode.off, h.sandbox.mode);

    try h.setSessionMode(.read_only);
    try std.testing.expect(h.isReadOnlyMode());
    try std.testing.expect(!h.isPlanMode());
    try std.testing.expectEqual(zpi.sandbox.Mode.read_only, h.sandbox.mode);
    try std.testing.expect(has(h.runtime.tools, "read"));
    try std.testing.expect(has(h.runtime.tools, "grep"));
    try std.testing.expect(has(h.runtime.tools, "find"));
    try std.testing.expect(has(h.runtime.tools, "ls"));
    try std.testing.expect(has(h.runtime.tools, "web_fetch"));
    try std.testing.expect(has(h.runtime.tools, "web_search"));
    try std.testing.expect(!has(h.runtime.tools, "todo"));
    try std.testing.expect(!has(h.runtime.tools, "ask_user"));
    try std.testing.expect(!has(h.runtime.tools, "write"));
    try std.testing.expect(!has(h.runtime.tools, "edit"));
    try std.testing.expect(!has(h.runtime.tools, "bash"));
    try std.testing.expect(!has(h.runtime.tools, "subagent"));
    try std.testing.expect(!has(h.runtime.tools, "code_exec"));

    // Mutating host commands are blocked in read-only mode; read-only queries still work.
    try std.testing.expectError(error.HostCommandBlockedByMode, h.gitDiff(a, ""));
    try std.testing.expectError(error.HostCommandBlockedByMode, h.rewind(a, "last"));
    try std.testing.expectError(error.HostCommandBlockedByMode, h.executeUserShell(a, "echo hi", null));
    try std.testing.expectError(error.HostCommandBlockedByMode, h.exportMarkdown(a, "ro-export.md"));
    const list = try h.rewind(a, "list");
    defer a.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "File Checkpoints") != null);

    // Leaving read-only restores default mode and original sandbox mode.
    try h.setSessionMode(.default);
    try std.testing.expectEqual(harness_mod.SessionMode.default, h.session_mode);
    try std.testing.expectEqual(zpi.sandbox.Mode.off, h.sandbox.mode);
    try std.testing.expect(has(h.runtime.tools, "write"));

    // Whitelists and code bridge only trust unwrapped builtin tools (and MCP for code bridge).
    const Stub = struct {
        fn run(_: ?*anyopaque, _: agent.ToolContext, _: std.json.Value) anyerror!agent.ToolResult {
            return .{ .text = "" };
        }
    };
    const ext_read: agent.Tool = .{
        .definition = .{ .name = "read", .description = "ext", .parameters = .null },
        .capability = .extension_load,
        .source = .typescript,
        .read_only_concurrent = true,
        .execute = Stub.run,
    };
    try std.testing.expect(!Harness.isPlanModeSafeTool(ext_read));
    try std.testing.expect(!Harness.isReadOnlyModeSafeTool(ext_read));
    try std.testing.expect(!zpi.code_mode.isBridgeAllowedTool(ext_read));

    const wrapped_builtin: agent.Tool = .{
        .definition = .{ .name = "read", .description = "wrapped", .parameters = .null },
        .capability = .filesystem_read,
        .source = .builtin_tool,
        .builtin = true,
        .read_only_concurrent = true,
        .execute = zpi.extension_tools.Entry.execute,
    };
    try std.testing.expect(!Harness.isPlanModeSafeTool(wrapped_builtin));
    try std.testing.expect(!Harness.isReadOnlyModeSafeTool(wrapped_builtin));

    const builtin_read: agent.Tool = .{
        .definition = .{ .name = "read", .description = "builtin", .parameters = .null },
        .capability = .filesystem_read,
        .source = .builtin_tool,
        .builtin = true,
        .read_only_concurrent = true,
        .execute = Stub.run,
    };
    try std.testing.expect(Harness.isPlanModeSafeTool(builtin_read));
    try std.testing.expect(Harness.isReadOnlyModeSafeTool(builtin_read));
    try std.testing.expect(zpi.code_mode.isBridgeAllowedTool(builtin_read));
}

test "rewind requires filesystem.write authorization per target path in secure mode" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const target_file = try std.fs.path.join(a, &.{ root, "rewind.txt" });
    defer a.free(target_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "before\n" });
    const audit_path = try std.fs.path.join(a, &.{ root, "secure-audit.jsonl" });
    defer a.free(audit_path);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const denied = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .sandbox_mode = .off,
        .security_mode = .secure,
        .audit_log = audit_path,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "fixture",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer denied.deinit();

    try denied.checkpoints.beginTurn(a, "Edit rewind", null);
    try denied.checkpoints.recordBeforeWrite(a, io, root, "rewind.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "after\n" });
    denied.checkpoints.commitTurn(a);

    try std.testing.expectError(error.CapabilityDenied, denied.rewind(a, "last"));
    const unchanged = try std.Io.Dir.cwd().readFileAlloc(io, target_file, a, .limited(64));
    defer a.free(unchanged);
    try std.testing.expectEqualStrings("after\n", unchanged);

    const audit = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
    defer a.free(audit);
    try std.testing.expect(std.mem.indexOf(u8, audit, "\"capability\":\"filesystem.write\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit, "\"decision\":\"deny\"") != null);

    // Explicit filesystem.write grant allows secure rewind.
    const allowed_audit_path = try std.fs.path.join(a, &.{ root, "secure-allowed-audit.jsonl" });
    defer a.free(allowed_audit_path);
    const allowed = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .sandbox_mode = .off,
        .security_mode = .secure,
        .audit_log = allowed_audit_path,
        .allow_capabilities = &.{.filesystem_write},
        .provider = "openai",
        .model = "gpt-4o-mini",
        .api_key = "fixture",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer allowed.deinit();

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "before\n" });
    try allowed.checkpoints.beginTurn(a, "Edit rewind allowed", null);
    try allowed.checkpoints.recordBeforeWrite(a, io, root, "rewind.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = target_file, .data = "after\n" });
    allowed.checkpoints.commitTurn(a);

    const rewind_msg = try allowed.rewind(a, "last");
    defer a.free(rewind_msg);
    const restored = try std.Io.Dir.cwd().readFileAlloc(io, target_file, a, .limited(64));
    defer a.free(restored);
    try std.testing.expectEqualStrings("before\n", restored);
}

test "exit_plan is only advertised in plan mode when a plan approval callback is installed" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = ".",
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "http://127.0.0.1:1/v1",
        .api_key = "test-key",
        .no_proxy = true,
        .no_session = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const has = struct {
        fn tool(tools: []const agent.Tool, name: []const u8) bool {
            for (tools) |t| if (std.mem.eql(u8, t.definition.name, name)) return true;
            return false;
        }
    }.tool;

    // Default mode never exposes exit_plan.
    try std.testing.expect(!has(h.runtime.tools, "exit_plan"));

    // Plan mode without a callback omits exit_plan.
    try h.setSessionMode(.plan);
    try std.testing.expect(has(h.runtime.tools, "todo"));
    try std.testing.expect(has(h.runtime.tools, "ask_user"));
    try std.testing.expect(!has(h.runtime.tools, "exit_plan"));
    try std.testing.expect(!has(h.runtime.tools, "write"));

    // Installing a callback activates exit_plan in plan mode; clearing hides it.
    const Stub = struct {
        fn approve(_: ?*anyopaque, _: []const u8, _: std.mem.Allocator, _: ?zpi.model.Cancel) anyerror!plan_tools.PlanApprovalOutcome {
            return .rejected;
        }
    };
    h.setPlanApprovalCallback(null, Stub.approve);
    try std.testing.expect(has(h.runtime.tools, "exit_plan"));
    try std.testing.expect(!has(h.runtime.tools, "write"));

    // Read-only mode never exposes exit_plan even while a callback is installed.
    try h.setSessionMode(.read_only);
    try std.testing.expect(!has(h.runtime.tools, "exit_plan"));
    try std.testing.expect(!has(h.runtime.tools, "todo"));

    // Default mode also keeps exit_plan hidden even with callback set.
    try h.setSessionMode(.default);
    try std.testing.expect(!has(h.runtime.tools, "exit_plan"));
    try std.testing.expect(has(h.runtime.tools, "write"));

    h.setPlanApprovalCallback(null, null);
    var unmatched_arena = std.heap.ArenaAllocator.init(a);
    defer unmatched_arena.deinit();
    const unmatched = try h.unmatchedToolPatterns(unmatched_arena.allocator(), "exit_plan");
    try std.testing.expectEqual(@as(usize, 0), unmatched.len);
}

test "deny_permissions enables compatibility-mode fail-stop and auto-denies unsandboxed bash escalation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const audit_path = try std.fs.path.join(a, &.{ root, "deny-audit.jsonl" });
    defer a.free(audit_path);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    // Compatibility mode with deny_permissions=true does NOT require --security secure
    // or --security-policy, keeping --unattended's strict contract separate.
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .security_mode = .compatibility,
        .audit_log = audit_path,
        .deny_permissions = true,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "http://127.0.0.1:1/v1",
        .api_key = "fixture",
        .no_proxy = true,
        .no_session = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    try std.testing.expect(h.deny_permissions);
    try std.testing.expect(!h.unattended);
    try std.testing.expect(h.runtime.fail_stop_on_denial);
    try std.testing.expect(h.code_bridge.fail_stop);
    try std.testing.expect(!h.canEscalateUnsandboxedBash());

    // Without audit_log in compatibility mode, fail_stop_on_denial is still enabled.
    const h_no_audit = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .security_mode = .compatibility,
        .deny_permissions = true,
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "http://127.0.0.1:1/v1",
        .api_key = "fixture",
        .no_proxy = true,
        .no_session = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h_no_audit.deinit();
    try std.testing.expect(h_no_audit.runtime.fail_stop_on_denial);

    // When OS sandbox is confined on this host, bash(unsandboxed: true) fail-stops with CapabilityDenied and audits.
    if (h.sandbox.isConfined()) {
        var bash_tool: ?agent.Tool = null;
        for (h.runtime.tools) |t| {
            if (std.mem.eql(u8, t.definition.name, "bash")) {
                bash_tool = t;
                break;
            }
        }
        const tool = bash_tool orelse return error.MissingBashTool;
        var tool_arena = std.heap.ArenaAllocator.init(a);
        defer tool_arena.deinit();
        const ta = tool_arena.allocator();
        var args = try std.json.parseFromSlice(std.json.Value, ta, "{\"command\":\"echo nope\",\"unsandboxed\":true}", .{});
        defer args.deinit();
        try std.testing.expectError(error.CapabilityDenied, tool.execute(tool.context, .{
            .allocator = ta,
            .io = io,
            .cwd = root,
        }, args.value));
        const audit = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
        defer a.free(audit);
        try std.testing.expect(std.mem.indexOf(u8, audit, "\"reason\":\"permission-mode-deny\"") != null);
    }
}

test "user SYSTEM.md and APPEND_SYSTEM.md customize default system prompt with CLI override and resume preservation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/SYSTEM.md", .data = "Custom Zpi base prompt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/APPEND_SYSTEM.md", .data = "Memory rule A" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const projectSystem = struct {
        fn text(alloc: std.mem.Allocator, h: *const Harness) ![]u8 {
            const projected = try zpi.model.projectSystemPrompt(alloc, h.runtime.messages.items);
            defer alloc.free(projected);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (projected) |msg| {
                if (msg.role != .system) continue;
                for (msg.content) |part| {
                    if (part == .text) {
                        if (out.items.len > 0) try out.append(alloc, '\n');
                        try out.appendSlice(alloc, part.text);
                    }
                }
            }
            return out.toOwnedSlice(alloc);
        }
    }.text;

    // 1. New session uses SYSTEM.md + APPEND_SYSTEM.md, preserved across /new.
    const sess_path = try std.fs.path.join(a, &.{ root, "session.jsonl" });
    defer a.free(sess_path);
    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = sess_path,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h.deinit();
        const s1 = try projectSystem(a, h);
        defer a.free(s1);
        try std.testing.expectEqualStrings("Custom Zpi base prompt\n\nMemory rule A", s1);
        try h.store.ensureMaterialized();

        _ = try h.newSession();
        const s_new = try projectSystem(a, h);
        defer a.free(s_new);
        try std.testing.expectEqualStrings("Custom Zpi base prompt\n\nMemory rule A", s_new);
    }

    // 2. Resuming the saved session does NOT duplicate APPEND_SYSTEM.md.
    {
        const resumed = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = sess_path,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer resumed.deinit();
        const s_res = try projectSystem(a, resumed);
        defer a.free(s_res);
        try std.testing.expectEqualStrings("Custom Zpi base prompt\n\nMemory rule A", s_res);
    }

    // 3. CLI --append-system-prompt appends once after SYSTEM.md + APPEND_SYSTEM.md.
    {
        const h_app = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .append_system_prompt = &.{"CLI extra"},
            .no_proxy = true,
            .no_session = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_app.deinit();
        const s_app = try projectSystem(a, h_app);
        defer a.free(s_app);
        try std.testing.expectEqualStrings("Custom Zpi base prompt\n\nMemory rule A\n\nCLI extra", s_app);
    }

    // 4. Explicit CLI --system-prompt overrides both SYSTEM.md and APPEND_SYSTEM.md;
    // empty --system-prompt "" resets to built-in default prompt.
    {
        const h_cli = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .system_prompt = "Strict CLI prompt",
            .no_proxy = true,
            .no_session = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_cli.deinit();
        const s_cli = try projectSystem(a, h_cli);
        defer a.free(s_cli);
        try std.testing.expectEqualStrings("Strict CLI prompt", s_cli);

        const h_reset = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .system_prompt = "",
            .no_proxy = true,
            .no_session = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_reset.deinit();
        const s_reset = try projectSystem(a, h_reset);
        defer a.free(s_reset);
        try std.testing.expect(std.mem.indexOf(u8, s_reset, "You are a coding assistant.") != null);
        try std.testing.expect(std.mem.indexOf(u8, s_reset, "Custom Zpi base prompt") == null);
    }
}

test "tiered skill disclosure switches by threshold, exposes skill_search across modes, and supports off mode" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);

    try tmp.dir.createDirPath(io, "agent/skills/alpha-pinned");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/skills/alpha-pinned/SKILL.md",
        .data = "---\nname: alpha-pinned\ndescription: Pinned primary workflow.\n---\nAlpha instructions.\n",
    });
    try tmp.dir.createDirPath(io, "agent/skills/beta-cold");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/skills/beta-cold/SKILL.md",
        .data = "---\nname: beta-cold\ndescription: Extract financial PDF tables.\n---\nBeta instructions.\n",
    });
    try tmp.dir.createDirPath(io, "agent/skills/gamma-cold");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/skills/gamma-cold/SKILL.md",
        .data = "---\nname: gamma-cold\ndescription: Kubernetes cluster diagnostics.\n---\nGamma instructions.\n",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const hasTool = struct {
        fn check(tools: []const agent.Tool, name: []const u8) bool {
            for (tools) |t| if (std.mem.eql(u8, t.definition.name, name)) return true;
            return false;
        }
    }.check;

    // 1. Default auto mode with 3 skills (<= 16): full prompt, NO skill_search tool.
    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_prompt_templates = true,
        }, null);
        defer h.deinit();
        try std.testing.expectEqual(@import("skills").EffectivePromptMode.full, h.skills_prompt_summary.effective_mode);
        try std.testing.expect(std.mem.indexOf(u8, h.skills_prompt, "<name>beta-cold</name>") != null);
        try std.testing.expect(!hasTool(h.all_enabled_tools, "skill_search"));
        try std.testing.expect(!hasTool(h.plan_tools_slice, "skill_search"));
        try std.testing.expect(!hasTool(h.read_only_tools_slice, "skill_search"));
    }

    // 2. Auto mode with tieredThreshold = 2 (< 3 skills) and pinned = ["alpha-pinned"]:
    //    tiered prompt + skill_search enabled in default, plan, and read_only modes.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data = "{\"skills\":{\"promptMode\":\"auto\",\"tieredThreshold\":2,\"pinned\":[\"alpha-pinned\"]}}",
    });
    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_prompt_templates = true,
        }, null);
        defer h.deinit();
        try std.testing.expectEqual(@import("skills").EffectivePromptMode.tiered, h.skills_prompt_summary.effective_mode);
        try std.testing.expectEqual(@as(usize, 1), h.skills_prompt_summary.hot_count);
        try std.testing.expectEqual(@as(usize, 2), h.skills_prompt_summary.cold_count);
        try std.testing.expect(std.mem.indexOf(u8, h.skills_prompt, "<name>alpha-pinned</name>") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.skills_prompt, "<other_skills count=\"2\">") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.skills_prompt, "beta-cold") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.skills_prompt, "Extract financial PDF tables.") == null);
        try std.testing.expect(hasTool(h.all_enabled_tools, "skill_search"));
        try std.testing.expect(hasTool(h.plan_tools_slice, "skill_search"));
        try std.testing.expect(hasTool(h.read_only_tools_slice, "skill_search"));

        // Execute skill_search and verify it returns the cold skill's SKILL.md path.
        const search_tool = for (h.all_enabled_tools) |t| {
            if (std.mem.eql(u8, t.definition.name, "skill_search")) break t;
        } else return error.TestUnexpectedResult;

        var call_arena = std.heap.ArenaAllocator.init(a);
        defer call_arena.deinit();
        const args = try std.json.parseFromSlice(std.json.Value, call_arena.allocator(), "{\"query\":\"PDF tables\",\"limit\":4}", .{});
        const res = try search_tool.execute(search_tool.context, .{
            .allocator = call_arena.allocator(),
            .io = io,
            .cwd = root,
        }, args.value);
        const expected_skill_path = try std.fs.path.join(call_arena.allocator(), &.{ agent_dir, "skills", "beta-cold", "SKILL.md" });
        try std.testing.expect(!res.is_error);
        try std.testing.expect(std.mem.indexOf(u8, res.text, "beta-cold") != null);
        try std.testing.expect(std.mem.indexOf(u8, res.text, expected_skill_path) != null);

        // /skills status reflects tiered mode and pinned tag.
        const status = try h.formatSkillsStatusAlloc(a);
        defer a.free(status);
        try std.testing.expect(std.mem.indexOf(u8, status, "[prompt: tiered — 1 hot, 2 cold via skill_search]") != null);
        try std.testing.expect(std.mem.indexOf(u8, status, "pinned") != null);
    }

    // 3. Off mode: empty skills prompt, no skill_search, but /skill:<name> expansion still works.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data = "{\"skills\":{\"promptMode\":\"off\"}}",
    });
    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_prompt_templates = true,
        }, null);
        defer h.deinit();
        try std.testing.expectEqual(@import("skills").EffectivePromptMode.off, h.skills_prompt_summary.effective_mode);
        try std.testing.expectEqualStrings("", h.skills_prompt);
        try std.testing.expect(!hasTool(h.all_enabled_tools, "skill_search"));
        const expanded = (try @import("skills").expandCommand(a, io, "/skill:beta-cold check", h.discovered_skills)).?;
        defer a.free(expanded);
        try std.testing.expect(std.mem.indexOf(u8, expanded, "Beta instructions.") != null);
    }
}

test "codex regressions: explicit system-prompt skips profile files, newSession uses current profile, project context excludes skills, and subagent/unmatched skill_search" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent/skills/alpha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/skills/alpha/SKILL.md",
        .data = "---\nname: alpha\ndescription: Alpha cold skill.\n---\nAlpha body.\n",
    });
    try tmp.dir.createDirPath(io, "agent/skills/beta");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/skills/beta/SKILL.md",
        .data = "---\nname: beta\ndescription: Beta cold skill.\n---\nBeta body.\n",
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const projectSystem = struct {
        fn text(alloc: std.mem.Allocator, h: *const Harness) ![]u8 {
            const projected = try zpi.model.projectSystemPrompt(alloc, h.runtime.messages.items);
            defer alloc.free(projected);
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (projected) |msg| {
                if (msg.role != .system) continue;
                for (msg.content) |part| {
                    if (part == .text) {
                        if (out.items.len > 0) try out.append(alloc, '\n');
                        try out.appendSlice(alloc, part.text);
                    }
                }
            }
            return out.toOwnedSlice(alloc);
        }
    }.text;

    // 1. P1: Malformed SYSTEM.md does NOT block --system-prompt "" or explicit override,
    //    and valid SYSTEM.md never leaks into runtime.messages or session.jsonl when overridden.
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/SYSTEM.md", .data = "corrupt\x00prompt" });
    {
        const h_reset = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .system_prompt = "",
            .no_proxy = true,
            .no_session = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_reset.deinit();
        const s = try projectSystem(a, h_reset);
        defer a.free(s);
        try std.testing.expect(std.mem.indexOf(u8, s, "You are a coding assistant.") != null);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "agent/SYSTEM.md", .data = "SECRET_PROFILE_SENTINEL" });
    const override_sess = try std.fs.path.join(a, &.{ root, "override.jsonl" });
    defer a.free(override_sess);
    {
        const h_over = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = override_sess,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .system_prompt = "CLI override base",
            .no_proxy = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_over.deinit();
        for (h_over.runtime.messages.items) |m| {
            for (m.content) |part| if (part == .text) {
                try std.testing.expect(std.mem.indexOf(u8, part.text, "SECRET_PROFILE_SENTINEL") == null);
            };
        }
        try h_over.store.ensureMaterialized();
        const disk = try std.Io.Dir.cwd().readFileAlloc(io, override_sess, a, .limited(64 * 1024));
        defer a.free(disk);
        try std.testing.expect(std.mem.indexOf(u8, disk, "SECRET_PROFILE_SENTINEL") == null);
    }

    // 2. P2: Resuming a session with old SYSTEM.md keeps old prompt, while newSession() uses current profile SYSTEM.md.
    const evolve_sess = try std.fs.path.join(a, &.{ root, "evolve.jsonl" });
    defer a.free(evolve_sess);
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/SYSTEM.md", .data = "Old profile v1" });
    {
        const h1 = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = evolve_sess,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h1.deinit();
        try h1.store.ensureMaterialized();
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/SYSTEM.md", .data = "Current profile v2" });
    {
        const h2 = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = evolve_sess,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h2.deinit();
        const resumed_sys = try projectSystem(a, h2);
        defer a.free(resumed_sys);
        try std.testing.expectEqualStrings("Old profile v1", resumed_sys);

        _ = try h2.newSession();
        const fresh_sys = try projectSystem(a, h2);
        defer a.free(fresh_sys);
        try std.testing.expectEqualStrings("Current profile v2", fresh_sys);
    }

    // 3. P2: applyProjectContext() persists project context WITHOUT capturing tiered skill overlays,
    //    so restarting with promptMode "off" leaves zero <other_skills> or skill_search text.
    const ctx_sess = try std.fs.path.join(a, &.{ root, "project-ctx.jsonl" });
    defer a.free(ctx_sess);
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data = "{\"skills\":{\"promptMode\":\"tiered\"}}",
    });
    {
        const h_tiered = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = ctx_sess,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_prompt_templates = true,
        }, null);
        defer h_tiered.deinit();
        h_tiered.setProjectContext("<project-context>PROJECT_SENTINEL</project-context>");
        try h_tiered.applyProjectContext();
        try h_tiered.store.ensureMaterialized();

        // Runtime has both project context and tiered skills; session file has ONLY project context.
        const rt_sys = try projectSystem(a, h_tiered);
        defer a.free(rt_sys);
        try std.testing.expect(std.mem.indexOf(u8, rt_sys, "PROJECT_SENTINEL") != null);
        try std.testing.expect(std.mem.indexOf(u8, rt_sys, "<other_skills") != null);

        const disk = try std.Io.Dir.cwd().readFileAlloc(io, ctx_sess, a, .limited(128 * 1024));
        defer a.free(disk);
        try std.testing.expect(std.mem.indexOf(u8, disk, "PROJECT_SENTINEL") != null);
        try std.testing.expect(std.mem.indexOf(u8, disk, "<available_skills") == null);
        try std.testing.expect(std.mem.indexOf(u8, disk, "<other_skills") == null);
        try std.testing.expect(std.mem.indexOf(u8, disk, "skill_search") == null);

        // 4. P2: Subagent inherits skill_search when unfiltered / explicitly listed,
        //    and rewrites the tiered prompt cleanly when filtered out.
        try std.testing.expect(harness_child.findInheritableSkillSearchTool(h_tiered.all_enabled_tools, null) != null);
        const allow_search = [_][]const u8{ "read", "skill_search" };
        try std.testing.expect(harness_child.findInheritableSkillSearchTool(h_tiered.all_enabled_tools, &allow_search) != null);
        const only_read = [_][]const u8{"read"};
        try std.testing.expect(harness_child.findInheritableSkillSearchTool(h_tiered.all_enabled_tools, &only_read) == null);

        const fallback_skills = try h_tiered.formatSkillsPromptForChild(a, false);
        defer a.free(fallback_skills);
        const child_sys = try harness_child.buildChildSystemPromptForFilteredSearch(
            a,
            h_tiered.runtime.messages.items,
            h_tiered.skills_prompt,
            fallback_skills,
        );
        defer a.free(child_sys);
        try std.testing.expect(std.mem.indexOf(u8, child_sys, "PROJECT_SENTINEL") != null);
        try std.testing.expect(std.mem.indexOf(u8, child_sys, "<other_skills") != null);
        try std.testing.expect(std.mem.indexOf(u8, child_sys, "/skill:<name>") != null);
        try std.testing.expect(std.mem.indexOf(u8, child_sys, "skill_search") == null);

        // 5. P2: unmatchedToolPatterns matches skill_search when tiered is active.
        var um_arena = std.heap.ArenaAllocator.init(a);
        defer um_arena.deinit();
        const um_tiered = try h_tiered.unmatchedToolPatterns(um_arena.allocator(), "skill_search");
        try std.testing.expectEqual(@as(usize, 0), um_tiered.len);
    }

    // Resume the same session with promptMode: "off": no stale <other_skills> or skill_search,
    // and unmatchedToolPatterns flags skill_search as unmatched.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data = "{\"skills\":{\"promptMode\":\"off\"}}",
    });
    {
        const h_off = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .session = ctx_sess,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_prompt_templates = true,
        }, null);
        defer h_off.deinit();
        const sys_off = try projectSystem(a, h_off);
        defer a.free(sys_off);
        try std.testing.expect(std.mem.indexOf(u8, sys_off, "PROJECT_SENTINEL") != null);
        try std.testing.expect(std.mem.indexOf(u8, sys_off, "<other_skills") == null);
        try std.testing.expect(std.mem.indexOf(u8, sys_off, "skill_search") == null);

        var um_arena = std.heap.ArenaAllocator.init(a);
        defer um_arena.deinit();
        const um_off = try h_off.unmatchedToolPatterns(um_arena.allocator(), "skill_search");
        try std.testing.expectEqual(@as(usize, 1), um_off.len);
        try std.testing.expectEqualStrings("skill_search", um_off[0]);
    }

    // 6. P3: /skills status accurately reports skill_search disabled when excluded in tiered mode.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data = "{\"skills\":{\"promptMode\":\"tiered\"}}",
    });
    {
        const h_excl = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .exclude_tools = "skill_search",
            .no_proxy = true,
            .no_session = true,
            .no_prompt_templates = true,
        }, null);
        defer h_excl.deinit();
        try std.testing.expect(!h_excl.skills_prompt_summary.has_search_tool);
        const status = try h_excl.formatSkillsStatusAlloc(a);
        defer a.free(status);
        try std.testing.expect(std.mem.indexOf(u8, status, "skill_search disabled") != null);
        try std.testing.expect(std.mem.indexOf(u8, status, "via skill_search") == null);
    }
}

test "issue #11 security boundaries: deny escalation persistence, code_exec bridge fail-stop, secure hooks, plan hooks, and atomic materialized newSession" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    try outside_tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "secret\n" });
    const outside_root = try outside_tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(outside_root);
    const outside_file = try std.fs.path.join(a, &.{ outside_root, "outside.txt" });
    defer a.free(outside_file);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello\n" });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    // 1. setUnsandboxedBashCallback(null, null) cannot clear denyEscalationErased when deny_permissions is active.
    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .deny_permissions = true,
        }, null);
        defer h.deinit();
        h.setUnsandboxedBashCallback(null, null);
        try std.testing.expect(h.tool_set.runtime_ctx.request_unsandboxed_bash != null);
        try std.testing.expectError(
            error.CapabilityDenied,
            h.tool_set.runtime_ctx.request_unsandboxed_bash.?(h.tool_set.runtime_ctx.unsandboxed_bash_ctx.?, a, io, "echo hi", null),
        );
        const DummyCb = struct {
            fn path(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8, _: []const u8, _: bool, _: ?zpi.model.Cancel) anyerror!bool {
                return true;
            }
            fn plan(_: ?*anyopaque, _: []const u8, _: std.mem.Allocator, _: ?zpi.model.Cancel) anyerror!plan_tools.PlanApprovalOutcome {
                return .approved;
            }
        };
        var dummy: u8 = 0;
        h.setPathAccessCallback(&dummy, DummyCb.path);
        h.setPlanApprovalCallback(&dummy, DummyCb.plan);
        try std.testing.expect(h.tool_set.runtime_ctx.request_path_access == null);
        try std.testing.expect(h.exit_plan_ctx.approve_fn == null);
    }

    // 2. codeModeCallToolErased propagates security boundary errors when fail_stop=true and returns ok=false when fail_stop=false.
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        const args_json = try std.json.Stringify.valueAlloc(aa, .{ .path = outside_file }, .{});
        const args = (try std.json.parseFromSlice(std.json.Value, aa, args_json, .{})).value;

        const h_deny = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .sandbox_mode = .workspace_write,
            .deny_permissions = true,
        }, null);
        defer h_deny.deinit();
        const deny_ctx: agent.ToolContext = .{ .allocator = aa, .io = io, .cwd = h_deny.cwd };
        try std.testing.expectError(
            error.PathOutsideWorkspace,
            h_deny.code_bridge.call_tool(h_deny.code_bridge.context, deny_ctx, "read", args),
        );

        const h_normal = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .sandbox_mode = .workspace_write,
        }, null);
        defer h_normal.deinit();
        const normal_ctx: agent.ToolContext = .{ .allocator = aa, .io = io, .cwd = h_normal.cwd };
        const non_fatal = try h_normal.code_bridge.call_tool(h_normal.code_bridge.context, normal_ctx, "read", args);
        try std.testing.expect(!non_fatal.ok);
        try std.testing.expectEqualStrings("PathOutsideWorkspace", non_fatal.text);
    }

    // 3. Secure mode shell hooks fail-stop with CapabilityDenied under deny_permissions=true,
    //    and surface feedback/diagnostics (instead of silent swallow) under deny_permissions=false.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data =
        \\{
        \\  "hooks": {
        \\    "preToolUse": [{"matcher": "read", "command": "echo pre"}],
        \\    "postToolUse": [{"matcher": "read", "command": "echo post"}],
        \\    "stop": [{"command": "echo stop"}, {"command": "echo validate", "validate": true}]
        \\  }
        \\}
        ,
    });
    const audit_path = try std.fs.path.join(a, &.{ root, "hooks-audit.jsonl" });
    defer a.free(audit_path);
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        const read_args = (try std.json.parseFromSlice(std.json.Value, aa, "{\"path\":\"hello.txt\"}", .{})).value;
        const tool_ctx: agent.ToolContext = .{ .allocator = aa, .io = io, .cwd = root };

        const h_sec_deny = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .security_mode = .secure,
            .audit_log = audit_path,
            .deny_permissions = true,
        }, null);
        defer h_sec_deny.deinit();

        var read_tool: ?agent.Tool = null;
        for (h_sec_deny.all_enabled_tools) |t| {
            if (std.mem.eql(u8, t.definition.name, "read")) {
                read_tool = t;
                break;
            }
        }
        try std.testing.expect(read_tool != null);
        try std.testing.expectError(
            error.CapabilityDenied,
            h_sec_deny.runtime.before_tool_gate.?(h_sec_deny.runtime.before_tool_context, read_tool.?, tool_ctx, read_args),
        );
        try std.testing.expectError(
            error.CapabilityDenied,
            h_sec_deny.runtime.after_tool_execute.?(h_sec_deny.runtime.before_tool_context, read_tool.?, tool_ctx, read_args, .{ .text = "hello\n" }),
        );
        try std.testing.expectError(
            error.CapabilityDenied,
            h_sec_deny.runtime.on_stop_validate.?(h_sec_deny.runtime.before_tool_context, aa, 0),
        );
        try std.testing.expectError(
            error.CapabilityDenied,
            h_sec_deny.runtime.on_turn_stop.?(h_sec_deny.runtime.before_tool_context),
        );

        // Non-deny secure mode: postToolUse returns denial feedback and stop emits hook_diagnostic.
        const audit_path_soft = try std.fs.path.join(a, &.{ root, "hooks-audit-soft.jsonl" });
        defer a.free(audit_path_soft);
        const h_sec_soft = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
            .security_mode = .secure,
            .audit_log = audit_path_soft,
        }, null);
        defer h_sec_soft.deinit();

        const HookRecorder = struct {
            saw_stop_denied: bool = false,
            saw_validate_denied: bool = false,
            fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                switch (ev) {
                    .hook_diagnostic => |d| {
                        if (std.mem.eql(u8, d.event, "stop") and std.mem.eql(u8, d.code, "CapabilityDenied")) {
                            self.saw_stop_denied = true;
                        }
                        if (std.mem.eql(u8, d.event, "stop_validate") and std.mem.eql(u8, d.code, "CapabilityDenied")) {
                            self.saw_validate_denied = true;
                        }
                    },
                    else => {},
                }
            }
        };
        var recorder: HookRecorder = .{};
        h_sec_soft.setSink(.{ .context = &recorder, .emit = HookRecorder.emit });
        defer h_sec_soft.setSink(null);

        const pre_fb = try h_sec_soft.runtime.before_tool_gate.?(h_sec_soft.runtime.before_tool_context, read_tool.?, tool_ctx, read_args);
        try std.testing.expect(pre_fb != null);
        try std.testing.expect(std.mem.indexOf(u8, pre_fb.?.text, "Blocked by preToolUse hook #1: CapabilityDenied") != null);
        try std.testing.expect(std.mem.indexOf(u8, pre_fb.?.text, "echo pre") == null);
        const post_fb = try h_sec_soft.runtime.after_tool_execute.?(h_sec_soft.runtime.before_tool_context, read_tool.?, tool_ctx, read_args, .{ .text = "hello\n" });
        try std.testing.expect(post_fb != null);
        try std.testing.expect(std.mem.indexOf(u8, post_fb.?, "[postToolUse hook #1 denied: CapabilityDenied]") != null);
        try std.testing.expect(std.mem.indexOf(u8, post_fb.?, "echo post") == null);
        // Even on the final retry attempt (attempt >= max_stop_retries -> returns null),
        // stop_validate denial still emits a hook_diagnostic.
        const exhausted_val = try h_sec_soft.runtime.on_stop_validate.?(h_sec_soft.runtime.before_tool_context, aa, h_sec_soft.settings.hooks.max_stop_retries);
        try std.testing.expect(exhausted_val == null);
        try std.testing.expect(recorder.saw_validate_denied);
        try h_sec_soft.runtime.on_turn_stop.?(h_sec_soft.runtime.before_tool_context);
        try std.testing.expect(recorder.saw_stop_denied);
    }

    // 4. Plan and read-only session modes skip postToolUse, stop_validate, and stop shell hooks completely.
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data =
        \\{
        \\  "hooks": {
        \\    "postToolUse": [{"matcher": "read", "command": "echo x > plan_post_marker.txt"}],
        \\    "stop": [
        \\      {"command": "echo x > plan_stop_marker.txt"},
        \\      {"command": "echo x > plan_validate_marker.txt && exit 1", "validate": true}
        \\    ]
        \\  }
        \\}
        ,
    });
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        const read_args = (try std.json.parseFromSlice(std.json.Value, aa, "{\"path\":\"hello.txt\"}", .{})).value;
        const tool_ctx: agent.ToolContext = .{ .allocator = aa, .io = io, .cwd = root };

        const h_plan = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .provider = "openai",
            .model = "gpt-4o-mini",
            .endpoint = "http://127.0.0.1:1/v1",
            .api_key = "fixture",
            .no_proxy = true,
            .no_session = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h_plan.deinit();

        var read_tool: ?agent.Tool = null;
        for (h_plan.all_enabled_tools) |t| {
            if (std.mem.eql(u8, t.definition.name, "read")) {
                read_tool = t;
                break;
            }
        }
        try std.testing.expect(read_tool != null);

        for ([_]harness_mod.SessionMode{ .plan, .read_only }) |mode| {
            try h_plan.setSessionMode(mode);
            const post_fb = try h_plan.runtime.after_tool_execute.?(h_plan.runtime.before_tool_context, read_tool.?, tool_ctx, read_args, .{ .text = "hello\n" });
            try std.testing.expect(post_fb == null);
            const val_fb = try h_plan.runtime.on_stop_validate.?(h_plan.runtime.before_tool_context, aa, 0);
            try std.testing.expect(val_fb == null);
            try h_plan.runtime.on_turn_stop.?(h_plan.runtime.before_tool_context);
        }
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "plan_post_marker.txt", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "plan_stop_marker.txt", .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "plan_validate_marker.txt", .{}));
    }

    // 7. newSessionMaterialized() leaves prior store & runtime untouched when materialization fails.
    try tmp.dir.writeFile(io, .{ .sub_path = "agent/settings.json", .data = "{}" });
    if (comptime @import("builtin").os.tag != .windows) {
        if (std.c.geteuid() != 0) {
            const sess_dir = try std.fs.path.join(a, &.{ root, "sessions-ro" });
            defer a.free(sess_dir);
            try tmp.dir.createDirPath(io, "sessions-ro");

            const h_sess = try Harness.create(a, io, &env, .{
                .host_cwd = root,
                .session_dir = sess_dir,
                .provider = "openai",
                .model = "gpt-4o-mini",
                .endpoint = "http://127.0.0.1:1/v1",
                .api_key = "fixture",
                .no_proxy = true,
                .no_tools = true,
                .no_skills = true,
                .no_prompt_templates = true,
            }, null);
            defer h_sess.deinit();

            _ = try h_sess.newSessionMaterialized();
            const first_path = try a.dupe(u8, h_sess.store.file_path.?);
            defer a.free(first_path);
            const first_gen = h_sess.session_generation;

            const sess_dir_z = try a.allocSentinel(u8, sess_dir.len, 0);
            defer a.free(sess_dir_z);
            @memcpy(sess_dir_z, sess_dir);
            _ = std.c.chmod(sess_dir_z.ptr, 0o500);
            defer _ = std.c.chmod(sess_dir_z.ptr, 0o700);

            try std.testing.expectError(error.AccessDenied, h_sess.newSessionMaterialized());
            try std.testing.expectEqualStrings(first_path, h_sess.store.file_path.?);
            try std.testing.expectEqual(first_gen, h_sess.session_generation);
        }
    }
}

test "harness aggregates invocation cost across session resets and enforces max_cost_usd and timeout_triggered" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/models.json",
        .data =
        \\{"providers":{"p":{"api":"openai-completions","baseUrl":"https://api.example.com/v1","apiKey":"k","models":[{"id":"m","contextWindow":32000,"cost":{"input":10.0,"output":20.0}}]}}}
        ,
    });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("USERPROFILE", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    var timed_out = std.atomic.Value(bool).init(false);

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .cwd = root,
        .provider = "p",
        .model = "m",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
        .max_cost_usd = 0.25,
        .timeout_seconds = 30,
        .timeout_triggered = &timed_out,
    }, null);
    defer h.deinit();

    // Primary usage: 10_000 in ($0.10) + 5_000 out ($0.10) = $0.20 (below $0.25)
    try Harness.agentEmitErased(h, .{ .provider = .start });
    try Harness.agentEmitErased(h, .{ .provider = .{ .usage = .{ .input_tokens = 10_000, .output_tokens = 5_000, .total_tokens = 15_000 } } });
    try Harness.agentEmitErased(h, .{ .provider = .{ .done = .stop } });
    try std.testing.expectApproxEqAbs(@as(f64, 0.20), h.totalEstimatedCostUsd(), 1e-6);
    try h.checkExecutionBudget();

    // Resetting session preserves prior spend so --max-cost cannot be bypassed.
    const prev_gen = h.currentSessionGeneration();
    _ = try h.newSession();
    try std.testing.expectApproxEqAbs(@as(f64, 0.20), h.totalEstimatedCostUsd(), 1e-6);

    // Late spend from a pre-reset async subagent still accrues into invocation cost.
    h.recordSubagentUsageForGeneration(prev_gen, h.selection, .{ .input_tokens = 2_000, .output_tokens = 0, .total_tokens = 2_000 }, 1);
    try std.testing.expectApproxEqAbs(@as(f64, 0.22), h.totalEstimatedCostUsd(), 1e-6);
    try h.checkExecutionBudget();

    // Current-generation subagent adds $0.04 -> $0.26 >= $0.25 -> CostBudgetExceeded.
    h.recordSubagentUsageWithSelection(h.selection, .{ .input_tokens = 4_000, .output_tokens = 0, .total_tokens = 4_000 }, 1);
    try std.testing.expectApproxEqAbs(@as(f64, 0.26), h.totalEstimatedCostUsd(), 1e-6);
    try std.testing.expectError(error.CostBudgetExceeded, h.checkExecutionBudget());

    // Timeout takes precedence over cost budget when watchdog has fired.
    timed_out.store(true, .release);
    try std.testing.expectError(error.ExecutionTimeout, h.checkExecutionBudget());
}

test "harness pins CLI --api-key and --endpoint to startup override_provider across model switch, resume, and routing (#12)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/models.json",
        .data =
        \\{"providers":{
        \\  "prov_a":{"api":"openai-completions","baseUrl":"https://a-default.example/v1","apiKey":"default-a-key","models":[{"id":"ma"}]},
        \\  "prov_b":{"api":"openai-completions","baseUrl":"https://b-default.example/v1","apiKey":"default-b-key","models":[{"id":"mb"}]}
        \\}}
        ,
    });

    // Pre-create a saved session pointing at prov_b/mb.
    const sess_b_path = try std.fs.path.join(a, &.{ root, "sess-b.jsonl" });
    defer a.free(sess_b_path);
    {
        var store_b = try zpi.session.Store.create(a, io, sess_b_path, root);
        defer store_b.deinit();
        try store_b.setSessionConfig(.{ .provider = "prov_b", .model = "mb", .thinking = .off, .explicit_thinking = false });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("USERPROFILE", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    {
        const h = try Harness.create(a, io, &env, .{
            .host_cwd = root,
            .cwd = root,
            .provider = "prov_a",
            .model = "ma",
            .api_key = "cli-secret-a",
            .endpoint = "https://a-override.example/v1",
            .no_proxy = true,
            .no_session = true,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer h.deinit();

        // Startup selection uses CLI overrides pinned to prov_a.
        try std.testing.expectEqualStrings("prov_a", h.override_provider.?);
        try std.testing.expectEqualStrings("cli-secret-a", h.selection.api_key);
        try std.testing.expectEqualStrings("https://a-override.example/v1/chat/completions", h.selection.endpoint);

        // 1. Switching to prov_b/mb must NOT inherit prov_a's CLI api_key or endpoint.
        _ = try h.switchModel("prov_b/mb");
        try std.testing.expectEqualStrings("prov_b", h.selection.provider);
        try std.testing.expectEqualStrings("default-b-key", h.selection.api_key);
        try std.testing.expectEqualStrings("https://b-default.example/v1/chat/completions", h.selection.endpoint);

        // 2. While active selection is prov_b, resolveRouteClient for prov_b must ALSO not attach prov_a's CLI overrides.
        const route_b = try h.resolveRouteClient("prov_b/mb");
        defer route_b.destroy(a);
        try std.testing.expectEqualStrings("default-b-key", route_b.selection.api_key);
        try std.testing.expectEqualStrings("https://b-default.example/v1/chat/completions", route_b.selection.endpoint);

        // 3. Switching back to prov_a/ma still applies prov_a's pinned CLI overrides.
        _ = try h.switchModel("prov_a/ma");
        try std.testing.expectEqualStrings("cli-secret-a", h.selection.api_key);
        try std.testing.expectEqualStrings("https://a-override.example/v1/chat/completions", h.selection.endpoint);

        // 4. Resuming a prov_b session must NOT leak prov_a's CLI api_key or endpoint to prov_b.
        _ = try h.resumeSession(sess_b_path);
        try std.testing.expectEqualStrings("prov_b", h.selection.provider);
        try std.testing.expectEqualStrings("default-b-key", h.selection.api_key);
        try std.testing.expectEqualStrings("https://b-default.example/v1/chat/completions", h.selection.endpoint);
    }

    // 5. Starting with --session sess-b.jsonl + --api-key (without --provider) must NOT leak the key to prov_b.
    const h_startup_sess = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .cwd = root,
        .session = sess_b_path,
        .api_key = "cli-default-secret",
        .endpoint = "https://default-override.example/v1",
        .no_proxy = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h_startup_sess.deinit();
    try std.testing.expectEqualStrings("prov_b", h_startup_sess.selection.provider);
    try std.testing.expectEqualStrings("default-b-key", h_startup_sess.selection.api_key);
    try std.testing.expectEqualStrings("https://b-default.example/v1/chat/completions", h_startup_sess.selection.endpoint);
}

test "harness persisted subagent sessions never implicitly load pre-existing sa_1 or sa_sess_1 history (#12)" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.createDirPath(io, "sessions/subagents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/models.json",
        .data =
        \\{"providers":{"p":{"api":"openai-completions","baseUrl":"https://api.example.com/v1","apiKey":"k","models":[{"id":"m"}]}}}
        ,
    });

    // Seed stale subagent session files that previously collided on restart.
    const stale_sa1 = try std.fs.path.join(a, &.{ root, "sessions", "subagents", "sa_1.jsonl" });
    defer a.free(stale_sa1);
    {
        var st = try zpi.session.Store.create(a, io, stale_sa1, root);
        defer st.deinit();
        _ = try st.appendMessage(.{ .role = .user, .content = &.{.{ .text = "LEAKED_OLD_SESSION_CONTEXT" }} });
    }
    const stale_sync = try std.fs.path.join(a, &.{ root, "sessions", "subagents", "sa_sess_1.jsonl" });
    defer a.free(stale_sync);
    {
        var st = try zpi.session.Store.create(a, io, stale_sync, root);
        defer st.deinit();
        _ = try st.appendMessage(.{ .role = .user, .content = &.{.{ .text = "LEAKED_OLD_SYNC_CONTEXT" }} });
    }

    const parent_sess = try std.fs.path.join(a, &.{ root, "sessions", "parent.jsonl" });
    defer a.free(parent_sess);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("USERPROFILE", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .cwd = root,
        .session = parent_sess,
        .provider = "p",
        .model = "m",
        .no_proxy = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    // Even if a non-resume request somehow passes session_id="sa_1", Store.create must fail instead of loading stale history.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const SinkNoop = struct {
        fn emit(_: *anyopaque, _: agent.Event) anyerror!void {}
    };
    var noop_ctx: u8 = 0;
    const child_ctx: agent.ToolContext = .{ .allocator = arena.allocator(), .io = io, .cwd = root };
    try std.testing.expectError(
        error.PathAlreadyExists,
        @import("child.zig").runChild(
            h,
            child_ctx,
            .{ .name = "w", .task = "new", .persist_session = true, .resume_session = false, .session_id = "sa_1" },
            .{ .context = &noop_ctx, .emit = SinkNoop.emit },
            Harness.loadStoredMessages,
        ),
    );
}

test "harness refreshes prompt_cache_key on /new and /resume and disables caching on one-shot routes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    defer a.free(agent_dir);
    try tmp.dir.createDirPath(io, "agent");
    try tmp.dir.createDirPath(io, "sessions");
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/models.json",
        .data =
        \\{"providers":{"oai":{"api":"openai-responses","baseUrl":"https://api.openai.com/v1","apiKey":"k","models":[{"id":"gpt-5"}]}}}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "agent/settings.json",
        .data =
        \\{"promptCache":{"enabled":true,"ttl":"1h","retention":"24h"}}
        ,
    });

    const sess_a = try std.fs.path.join(a, &.{ root, "sessions", "a.jsonl" });
    defer a.free(sess_a);
    const sess_b = try std.fs.path.join(a, &.{ root, "sessions", "b.jsonl" });
    defer a.free(sess_b);
    {
        var st = try zpi.session.Store.create(a, io, sess_b, root);
        defer st.deinit();
        _ = try st.appendMessage(.{ .role = .user, .content = &.{.{ .text = "saved" }} });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("USERPROFILE", root);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = root,
        .cwd = root,
        .session = sess_a,
        .provider = "oai",
        .model = "gpt-5",
        .append_system_prompt = &.{"per-invocation suffix"},
        .no_proxy = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const key_a = try a.dupe(u8, h.responses_client.config.prompt_cache_key.?);
    defer a.free(key_a);
    // static_system_prefix excludes per-invocation --append-system-prompt.
    try std.testing.expect(std.mem.indexOf(u8, h.anthropic_client.config.static_system_prefix.?, "per-invocation suffix") == null);

    // /resume updates prompt_cache_key even when the resumed session has no saved session_config.
    _ = try h.resumeSession(sess_b);
    const key_b = try a.dupe(u8, h.responses_client.config.prompt_cache_key.?);
    defer a.free(key_b);
    try std.testing.expect(!std.mem.eql(u8, key_a, key_b));
    try std.testing.expectEqualStrings(key_b, h.openai_client.config.prompt_cache_key.?);

    // /new creates a fresh session and refreshes prompt_cache_key again.
    _ = try h.newSession();
    const key_new = h.responses_client.config.prompt_cache_key.?;
    try std.testing.expect(!std.mem.eql(u8, key_b, key_new));

    // One-shot compaction route disables prompt caching; normal fallback route keeps it enabled.
    const one_shot = try h.resolveOneShotRouteClient("oai/gpt-5");
    defer one_shot.destroy(a);
    try std.testing.expect(!one_shot.anthropic_client.config.prompt_cache);
    try std.testing.expect(!one_shot.openai_client.config.prompt_cache);
    try std.testing.expect(one_shot.responses_client.config.prompt_cache_key == null);
    try std.testing.expect(one_shot.responses_client.config.prompt_cache_retention == null);

    const normal = try h.resolveRouteClient("oai/gpt-5");
    defer normal.destroy(a);
    try std.testing.expect(normal.anthropic_client.config.prompt_cache);
    try std.testing.expectEqualStrings(key_new, normal.responses_client.config.prompt_cache_key.?);
    try std.testing.expectEqualStrings("24h", normal.responses_client.config.prompt_cache_retention.?);
}
