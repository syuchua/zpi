//! Integration unit tests for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const harness_mod = @import("harness.zig");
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
