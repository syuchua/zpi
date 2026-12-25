//! Stdin/stdout JSONL RPC v1.1 frontend for Zpi.
//!
//! At most one worker owns harness mutation during a turn; the reader thread
//! remains responsive to `get_state`, `abort`, `steer`, and `approval_response`.
//! Clients that never send `initialize` observe exact v1.0 wire compatibility;
//! clients that negotiate capabilities via `initialize` opt into structured
//! `turn_start`/`turn_end` events, machine-readable `error_code` fields, and
//! interactive `approval_request`/`approval_response` security roundtrips.
const std = @import("std");
const harness = @import("harness");
const zpi = @import("zpi");

pub const protocol_version = "1.1";

const max_frame_bytes = 1024 * 1024;
const max_depth = 32;
const max_tokens = 4096;
const max_messages_limit = 1000;

const supported_commands = [_][]const u8{
    "initialize",
    "get_state",
    "prompt",
    "abort",
    "steer",
    "get_models",
    "set_model",
    "set_thinking_level",
    "new_session",
    "resume_session",
    "list_sessions",
    "get_messages",
    "compact",
    "get_tree",
    "switch_branch",
    "get_stats",
    "approval_response",
    "set_plan_mode",
    "get_todos",
    "rewind",
    "export_session",
    "list_subagents",
};

pub fn run(h: *harness.Harness, interrupt: *zpi.model.Interrupt, timings_enabled: bool) !void {
    h.setTimings(timings_enabled);
    var server: Server = .{
        .h = h,
        .interrupt = interrupt,
        .status = h.statusSummary(),
        .session_file = h.store.file_path,
    };
    server.refreshSnapshotLocked();
    defer server.deinit();
    h.setSink(.{ .context = &server, .emit = Server.emit });
    defer h.setSink(null);

    const buffer = try h.gpa.alloc(u8, max_frame_bytes + 2); // optional CR and required LF
    defer h.gpa.free(buffer);
    var stdin = std.Io.File.stdin().readerStreaming(h.io, buffer);
    const reader = &stdin.interface;
    defer {
        server.markEofAndWakeApprovals();
        server.joinWorker();
    }
    errdefer {
        server.markEofAndWakeApprovals();
        interrupt.trigger();
    }

    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (reader.bufferedLen() > 0) try server.failure(.{}, "ParseError", "Unterminated RPC record");
                break;
            },
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                    error.EndOfStream => 0,
                    else => |e| return e,
                };
                try server.failure(.{}, "FrameTooLarge", "RPC record exceeds 1 MiB");
                continue;
            },
            else => |e| return e,
        };
        const raw = line[0 .. line.len - 1];
        const frame = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (frame.len > max_frame_bytes) {
            try server.failure(.{}, "FrameTooLarge", "RPC record exceeds 1 MiB");
            continue;
        }
        try server.dispatch(frame);
    }
    server.markEofAndWakeApprovals();
    try server.waitForWorker();
}

const Request = struct {
    id: ?[]const u8 = null,
    command: []const u8 = "parse",
};

const NegotiatedCaps = struct {
    initialized: bool = false,
    approval: bool = false,
    turn_events: bool = false,
    error_codes: bool = false,
};

const ApprovalDecision = enum { pending, allow_once, allow_session, deny };

const ApprovalResolution = enum { resolved, already_resolved, unknown };

const ResolvedApprovalId = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const ResolvedApprovalId) []const u8 {
        return self.buf[0..self.len];
    }
};

const PendingApproval = struct {
    id_buf: [32]u8 = undefined,
    id_len: usize = 0,
    capability: zpi.security.Capability,
    decision: ApprovalDecision = .pending,

    fn id(self: *const PendingApproval) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

/// Bounded registry tracking in-flight and recently finalized approval requests
/// so each request ID transitions out of `.pending` at most once.
const ApprovalRegistry = struct {
    pending: std.ArrayList(*PendingApproval) = .empty,
    resolved_ring: [64]ResolvedApprovalId = @splat(.{}),
    resolved_next: usize = 0,

    fn deinit(self: *ApprovalRegistry, a: std.mem.Allocator) void {
        self.pending.deinit(a);
    }

    fn count(self: *const ApprovalRegistry) usize {
        return self.pending.items.len;
    }

    fn add(self: *ApprovalRegistry, a: std.mem.Allocator, entry: *PendingApproval) !void {
        try self.pending.append(a, entry);
    }

    fn removeAndRecord(self: *ApprovalRegistry, entry: *PendingApproval) void {
        self.recordResolved(entry.id());
        for (self.pending.items, 0..) |item, i| {
            if (item == entry) {
                _ = self.pending.orderedRemove(i);
                break;
            }
        }
    }

    fn resolve(self: *ApprovalRegistry, req_id: []const u8, decision: ApprovalDecision) ApprovalResolution {
        for (self.pending.items) |entry| {
            if (std.mem.eql(u8, entry.id(), req_id)) {
                if (entry.decision != .pending) return .already_resolved;
                entry.decision = decision;
                return .resolved;
            }
        }
        for (&self.resolved_ring) |*slot| {
            if (slot.len > 0 and std.mem.eql(u8, slot.slice(), req_id)) {
                return .already_resolved;
            }
        }
        return .unknown;
    }

    fn recordResolved(self: *ApprovalRegistry, req_id: []const u8) void {
        if (req_id.len == 0) return;
        for (&self.resolved_ring) |*slot| {
            if (slot.len > 0 and std.mem.eql(u8, slot.slice(), req_id)) return;
        }
        const n = @min(req_id.len, self.resolved_ring[0].buf.len);
        var slot = &self.resolved_ring[self.resolved_next];
        @memcpy(slot.buf[0..n], req_id[0..n]);
        slot.len = n;
        self.resolved_next = (self.resolved_next + 1) % self.resolved_ring.len;
    }
};

const OwnedImage = struct {
    bytes: []u8,
    mime_type: []u8,
};

const PromptJob = struct {
    text: []u8,
    images: []OwnedImage,
    authorization: zpi.security.Authorization,
    turn_id_buf: [32]u8 = undefined,
    turn_id_len: usize = 0,

    fn turnId(self: *const PromptJob) []const u8 {
        return self.turn_id_buf[0..self.turn_id_len];
    }

    fn deinit(self: *PromptJob, a: std.mem.Allocator) void {
        a.free(self.text);
        for (self.images) |img| {
            a.free(img.bytes);
            a.free(img.mime_type);
        }
        a.free(self.images);
        a.destroy(self);
    }
};

const Server = struct {
    h: *harness.Harness,
    interrupt: *zpi.model.Interrupt,
    status: harness.StatusSummary,
    session_file: ?[]const u8,
    active_leaf_buf: [128]u8 = undefined,
    active_leaf_len: usize = 0,
    caps: NegotiatedCaps = .{},
    // Serializes complete stdout records, turn state, and approval coordination.
    mutex: std.Io.Mutex = .init,
    approval_cond: std.Io.Condition = .init,
    approvals: ApprovalRegistry = .{},
    approval_seq: u64 = 0,
    turn_seq: u64 = 0,
    eof_reached: bool = false,
    busy: bool = false,
    worker: ?std.Thread = null,
    worker_error: ?anyerror = null,
    // Current turn telemetry (accessed only while `self.mutex` is held).
    turn_usage: zpi.model.Usage = .{},
    turn_stop_reason: ?zpi.model.StopReason = null,

    fn deinit(self: *Server) void {
        self.approvals.deinit(self.h.gpa);
    }

    fn activeLeafLocked(self: *const Server) ?[]const u8 {
        if (self.active_leaf_len == 0) return null;
        return self.active_leaf_buf[0..self.active_leaf_len];
    }

    fn refreshSnapshotLocked(self: *Server) void {
        self.status = self.h.statusSummary();
        self.session_file = self.h.store.file_path;
        if (self.h.store.active_leaf) |leaf| {
            const len = @min(leaf.len, self.active_leaf_buf.len);
            @memcpy(self.active_leaf_buf[0..len], leaf[0..len]);
            self.active_leaf_len = len;
        } else {
            self.active_leaf_len = 0;
        }
    }

    fn markEofAndWakeApprovals(self: *Server) void {
        self.mutex.lockUncancelable(self.h.io);
        self.eof_reached = true;
        self.approval_cond.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
    }

    fn isBusy(self: *Server) bool {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return self.busy;
    }

    fn dispatch(self: *Server, frame: []const u8) !void {
        const parsed = parseFrame(self.h.gpa, frame) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.failure(.{}, "ParseError", @errorName(err)),
        };
        defer parsed.deinit();
        if (parsed.value != .object) return self.failure(.{}, "ParseError", "Expected a JSON object");
        const obj = parsed.value.object;
        var req: Request = .{};
        if (obj.get("id")) |id| {
            if (id != .string) return self.failure(req, "InvalidParams", "Expected a string id");
            req.id = id.string;
        }
        const kind = obj.get("type") orelse return self.failure(req, "InvalidParams", "Missing command type");
        if (kind != .string) return self.failure(req, "InvalidParams", "Expected a string command type");
        req.command = kind.string;

        if (std.mem.eql(u8, req.command, "initialize")) return self.initialize(req, obj);
        if (std.mem.eql(u8, req.command, "get_state")) return self.getState(req);
        if (std.mem.eql(u8, req.command, "abort")) return self.abort(req);
        if (std.mem.eql(u8, req.command, "prompt")) return self.prompt(req, obj);
        if (std.mem.eql(u8, req.command, "steer")) return self.steer(req, obj);
        if (std.mem.eql(u8, req.command, "approval_response")) return self.approvalResponse(req, obj);
        if (std.mem.eql(u8, req.command, "get_models")) return self.getModels(req);
        if (std.mem.eql(u8, req.command, "set_model")) return self.setModel(req, obj);
        if (std.mem.eql(u8, req.command, "set_thinking_level")) return self.setThinkingLevel(req, obj);
        if (std.mem.eql(u8, req.command, "new_session")) return self.newSession(req);
        if (std.mem.eql(u8, req.command, "resume_session")) return self.resumeSession(req, obj);
        if (std.mem.eql(u8, req.command, "list_sessions")) return self.listSessions(req);
        if (std.mem.eql(u8, req.command, "get_messages")) return self.getMessages(req, obj);
        if (std.mem.eql(u8, req.command, "compact")) return self.compact(req, obj);
        if (std.mem.eql(u8, req.command, "get_tree")) return self.getTree(req, obj);
        if (std.mem.eql(u8, req.command, "switch_branch")) return self.switchBranch(req, obj);
        if (std.mem.eql(u8, req.command, "get_stats")) return self.getStats(req);
        if (std.mem.eql(u8, req.command, "set_plan_mode")) return self.setPlanMode(req, obj);
        if (std.mem.eql(u8, req.command, "get_todos")) return self.getTodos(req);
        if (std.mem.eql(u8, req.command, "rewind")) return self.rewindCommand(req, obj);
        if (std.mem.eql(u8, req.command, "export_session")) return self.exportSession(req, obj);
        if (std.mem.eql(u8, req.command, "list_subagents")) return self.listSubagents(req);
        return self.failure(req, "UnsupportedCommand", "Unsupported RPC command");
    }

    fn initialize(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        var req_approval = false;
        var req_turn_events = false;
        var req_error_codes = false;
        if (obj.get("capabilities")) |caps_val| {
            if (caps_val != .object) return self.failure(req, "InvalidParams", "Expected capabilities object");
            const caps_obj = caps_val.object;
            if (caps_obj.get("approval")) |v| {
                if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean capabilities.approval");
                req_approval = v.bool;
            }
            if (caps_obj.get("turnEvents")) |v| {
                if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean capabilities.turnEvents");
                req_turn_events = v.bool;
            }
            if (caps_obj.get("errorCodes")) |v| {
                if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean capabilities.errorCodes");
                req_error_codes = v.bool;
            }
        }
        if (obj.get("client")) |client_val| {
            if (client_val != .object) return self.failure(req, "InvalidParams", "Expected client object");
        }

        const effective_approval = req_approval and !self.h.unattended;
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.caps = .{
            .initialized = true,
            .approval = effective_approval,
            .turn_events = req_turn_events,
            .error_codes = req_error_codes,
        };
        return self.writeResponseLocked(req, .{
            .protocolVersion = protocol_version,
            .zpiVersion = zpi.VERSION,
            .commands = supported_commands,
            .capabilities = .{
                .approval = effective_approval,
                .turnEvents = req_turn_events,
                .errorCodes = req_error_codes,
                .images = true,
                .steering = true,
                .sessionTree = true,
                .securityMode = @tagName(self.h.security_policy.mode),
                .sandboxMode = @tagName(self.h.sandbox.mode),
                .unattended = self.h.unattended,
            },
        });
    }

    fn getState(self: *Server, req: Request) !void {
        const pending_steering = self.h.steeringCount();
        const tool_names = try self.h.gpa.alloc([]const u8, self.h.enabled_tools.len);
        defer self.h.gpa.free(tool_names);
        for (self.h.enabled_tools, tool_names) |tool, *dst| dst.* = tool.definition.name;

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        if (!self.busy) self.refreshSnapshotLocked();
        return self.writeLocked(.{
            .type = "response",
            .id = req.id,
            .command = req.command,
            .success = true,
            .data = .{
                .protocolVersion = protocol_version,
                .zpiVersion = zpi.VERSION,
                .model = .{
                    .id = self.status.model,
                    .provider = self.status.provider,
                    .api = apiName(self.status.api),
                    .contextWindow = self.status.context_window,
                },
                .thinkingLevel = @tagName(self.status.thinking_level),
                .isStreaming = self.busy,
                .sessionFile = self.session_file,
                .activeLeaf = self.activeLeafLocked(),
                .cwd = self.status.cwd,
                .pendingMessageCount = pending_steering,
                .pendingApprovalCount = self.approvals.count(),
                .planMode = self.h.plan_mode,
                .todoCount = self.h.todoCount(),
                .securityMode = @tagName(self.h.security_policy.mode),
                .sandboxMode = @tagName(self.h.sandbox.mode),
                .tools = tool_names,
                .mcpServers = self.h.mcp_server_names,
            },
        });
    }

    fn abort(self: *Server, req: Request) !void {
        self.mutex.lockUncancelable(self.h.io);
        if (self.busy) {
            self.interrupt.trigger();
            self.approval_cond.broadcast(self.h.io);
        }
        self.mutex.unlock(self.h.io);
        try self.waitForWorker();
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeLocked(.{ .type = "response", .id = req.id, .command = req.command, .success = true });
    }

    fn steer(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        const message = obj.get("message") orelse return self.failure(req, "InvalidParams", "Missing steer message");
        if (message != .string or std.mem.trim(u8, message.string, " \t\r\n").len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty text message");
        }
        if (!self.isBusy()) return self.failure(req, "NotStreaming", "Agent is not streaming");
        const authorization = self.h.authorize(.rpc_control, .rpc, .request, null) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        if (!authorization.result.allowed()) return self.failure(req, "CapabilityDenied", "CapabilityDenied");
        self.h.pushSteering(message.string) catch |err| {
            try self.h.auditOutcome(.failed, authorization);
            return self.failure(req, @errorName(err), @errorName(err));
        };
        try self.h.auditOutcome(.allowed, authorization);
        return self.response(req, .{ .pendingMessageCount = self.h.steeringCount() });
    }

    fn approvalResponse(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        const req_id_val = obj.get("requestId") orelse return self.failure(req, "InvalidParams", "Missing requestId");
        if (req_id_val != .string or req_id_val.string.len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty string requestId");
        }
        const decision_val = obj.get("decision") orelse return self.failure(req, "InvalidParams", "Missing decision");
        if (decision_val != .string) return self.failure(req, "InvalidParams", "Expected a string decision");
        const decision: ApprovalDecision = if (std.mem.eql(u8, decision_val.string, "allow_once"))
            .allow_once
        else if (std.mem.eql(u8, decision_val.string, "allow_session"))
            .allow_session
        else if (std.mem.eql(u8, decision_val.string, "deny"))
            .deny
        else
            return self.failure(req, "InvalidParams", "Invalid approval decision; use allow_once, allow_session, or deny");

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return switch (self.approvals.resolve(req_id_val.string, decision)) {
            .resolved => blk: {
                self.approval_cond.broadcast(self.h.io);
                break :blk self.writeResponseLocked(req, .{
                    .requestId = req_id_val.string,
                    .decision = decision_val.string,
                });
            },
            .already_resolved => self.writeFailureLocked(req, "ApprovalAlreadyResolved", "Approval request already resolved"),
            .unknown => self.writeFailureLocked(req, "UnknownApprovalRequest", "Unknown approval request"),
        };
    }

    fn prompt(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        const message_val = obj.get("message");
        const images_val = obj.get("images");
        const streaming_behavior = obj.get("streamingBehavior");

        var steer_if_busy = false;
        if (streaming_behavior) |behavior| {
            if (behavior != .string) return self.failure(req, "InvalidParams", "Expected string streamingBehavior");
            if (std.mem.eql(u8, behavior.string, "steer")) {
                steer_if_busy = true;
            } else if (!std.mem.eql(u8, behavior.string, "reject")) {
                return self.failure(req, "InvalidParams", "Unsupported streamingBehavior; use reject or steer");
            }
        }

        const text_message: []const u8 = if (message_val) |m| blk: {
            if (m != .string) return self.failure(req, "InvalidParams", "Expected a nonempty text message");
            break :blk m.string;
        } else "";
        const has_text = std.mem.trim(u8, text_message, " \t\r\n").len > 0;
        const has_images = images_val != null;

        if (!has_text and !has_images) {
            if (message_val == null) return self.failure(req, "InvalidParams", "Missing prompt message");
            return self.failure(req, "InvalidParams", "Expected a nonempty text message");
        }

        const busy = self.isBusy();
        if (busy) {
            if (steer_if_busy and has_text and !has_images) {
                const authorization = self.h.authorize(.rpc_control, .rpc, .request, null) catch |err| {
                    return self.failure(req, @errorName(err), @errorName(err));
                };
                if (!authorization.result.allowed()) return self.failure(req, "CapabilityDenied", "CapabilityDenied");
                self.h.pushSteering(text_message) catch |err| {
                    try self.h.auditOutcome(.failed, authorization);
                    return self.failure(req, @errorName(err), @errorName(err));
                };
                try self.h.auditOutcome(.allowed, authorization);
                return self.response(req, .{
                    .disposition = "steered",
                    .pendingMessageCount = self.h.steeringCount(),
                });
            }
            return self.failure(req, "AgentBusy", "Agent is busy");
        }

        const owned_images = if (images_val) |iv|
            decodeImages(self.h.gpa, iv) catch |err| return self.failure(req, @errorName(err), @errorName(err))
        else
            try self.h.gpa.alloc(OwnedImage, 0);
        errdefer freeOwnedImages(self.h.gpa, owned_images);
        if (!has_text and owned_images.len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty text message");
        }

        const authorization = self.h.authorize(.rpc_control, .rpc, .request, null) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        if (!authorization.result.allowed()) return self.failure(req, "CapabilityDenied", "CapabilityDenied");
        try self.waitForWorker();
        self.interrupt.reset();

        var scratch = std.heap.ArenaAllocator.init(self.h.gpa);
        defer scratch.deinit();
        const effective = if (has_text)
            (self.h.preparePrompt(scratch.allocator(), text_message, "rpc") catch |err| {
                try self.h.auditOutcome(.unknown, authorization);
                return self.failure(req, @errorName(err), @errorName(err));
            }) orelse {
                freeOwnedImages(self.h.gpa, owned_images);
                try self.h.auditOutcome(.allowed, authorization);
                return self.response(req, .{ .disposition = "handled" });
            }
        else
            "";

        const job = self.h.gpa.create(PromptJob) catch |err| {
            try self.h.auditOutcome(.unknown, authorization);
            return err;
        };
        const owned_text = self.h.gpa.dupe(u8, effective) catch |err| {
            self.h.gpa.destroy(job);
            try self.h.auditOutcome(.unknown, authorization);
            return err;
        };
        job.* = .{
            .text = owned_text,
            .images = owned_images,
            .authorization = authorization,
        };

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.turn_seq += 1;
        const turn_id = std.fmt.bufPrint(&job.turn_id_buf, "turn-{d}", .{self.turn_seq}) catch "turn";
        job.turn_id_len = turn_id.len;
        self.turn_usage = .{};
        self.turn_stop_reason = null;

        self.worker = std.Thread.spawn(.{}, runPrompt, .{ self, job }) catch |err| {
            job.deinit(self.h.gpa);
            try self.h.auditOutcome(.unknown, authorization);
            return self.writeFailureLocked(req, @errorName(err), @errorName(err));
        };
        self.busy = true;
        // The worker acquires the same mutex before starting, so acceptance
        // is sent first even if the provider fails or completes immediately.
        const write_res = if (self.caps.turn_events)
            self.writeResponseLocked(req, .{ .disposition = "started", .turnId = job.turnId() })
        else
            self.writeResponseLocked(req, .{ .disposition = "started" });
        write_res catch |err| {
            self.interrupt.trigger();
            self.approval_cond.broadcast(self.h.io);
            return err;
        };
    }

    fn runPrompt(self: *Server, job: *PromptJob) void {
        defer job.deinit(self.h.gpa);
        const started_at = std.Io.Clock.Timestamp.now(self.h.io, .awake);

        self.mutex.lockUncancelable(self.h.io);
        const emit_turn_events = self.caps.turn_events;
        const enable_approval = self.caps.approval and !self.h.unattended;
        if (emit_turn_events) {
            self.writeLocked(.{ .type = "turn_start", .turnId = job.turnId() }) catch |err| {
                self.worker_error = err;
            };
        }
        self.mutex.unlock(self.h.io);

        if (enable_approval) {
            self.h.approval = Server.approveErased;
            self.h.approval_context = self;
        }
        defer if (enable_approval) {
            self.h.approval = null;
            self.h.approval_context = null;
        };

        const canceled_before_start = self.interrupt.isCanceled();
        const result: anyerror!harness.SubmitResult = if (canceled_before_start)
            error.Canceled
        else if (job.images.len == 0)
            self.h.submitPrepared(job.text)
        else blk: {
            const views = self.h.gpa.alloc(zpi.model.Image, job.images.len) catch |err| break :blk err;
            defer self.h.gpa.free(views);
            for (job.images, views) |img, *dst| dst.* = .{ .bytes = img.bytes, .mime_type = img.mime_type };
            break :blk self.h.submitPreparedWithImages(job.text, views);
        };

        const outcome: zpi.security.Outcome = if (result) |_|
            .allowed
        else |err| switch (err) {
            error.Canceled => if (canceled_before_start) .cancelled else .unknown,
            else => .failed,
        };
        const audit_result = self.h.auditOutcome(outcome, job.authorization);
        const ended_at = std.Io.Clock.Timestamp.now(self.h.io, .awake);
        const elapsed_ms: u64 = @intCast(@max(0, @divFloor(started_at.durationTo(ended_at).raw.nanoseconds, std.time.ns_per_ms)));

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.busy = false;
        self.refreshSnapshotLocked();
        audit_result catch |err| {
            self.worker_error = err;
            self.writeLocked(.{ .type = "error", .error_code = @errorName(err) }) catch {};
        };
        if (result) |_| {
            if (emit_turn_events) {
                self.writeTurnEndLocked(job.turnId(), false, elapsed_ms) catch |err| {
                    self.worker_error = err;
                };
            }
            self.writeLocked(.{ .type = "agent_settled", .aborted = false }) catch |err| {
                self.worker_error = err;
            };
        } else |err| {
            const aborted = err == error.Canceled;
            self.writeLocked(.{ .type = "error", .error_code = @errorName(err) }) catch |write_err| {
                self.worker_error = write_err;
                return;
            };
            if (emit_turn_events) {
                self.writeTurnEndLocked(job.turnId(), aborted, elapsed_ms) catch |write_err| {
                    self.worker_error = write_err;
                };
            }
            self.writeLocked(.{ .type = "agent_settled", .aborted = aborted }) catch |write_err| {
                self.worker_error = write_err;
            };
        }
    }

    fn writeTurnEndLocked(self: *Server, turn_id: []const u8, aborted: bool, elapsed_ms: u64) !void {
        const stop_reason: ?[]const u8 = if (self.turn_stop_reason) |r| @tagName(r) else null;
        return self.writeLocked(.{
            .type = "turn_end",
            .turnId = turn_id,
            .aborted = aborted,
            .elapsedMs = elapsed_ms,
            .stopReason = stop_reason,
            .usage = .{
                .inputTokens = self.turn_usage.input_tokens,
                .outputTokens = self.turn_usage.output_tokens,
                .totalTokens = self.turn_usage.total_tokens,
                .cacheReadTokens = self.turn_usage.cache_read_tokens,
                .cacheWriteTokens = self.turn_usage.cache_write_tokens,
            },
        });
    }

    fn approveErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.approve(request);
    }

    fn approve(self: *Server, request: zpi.security.Request) !zpi.security.ApprovalOutcome {
        if (self.h.unattended) return .unavailable;
        if (request.target.value) |target| {
            if (target.len > 4096) return .denied;
            for (target) |byte| if (byte < 0x20 or byte == 0x7f) return .denied;
        }

        var pending: PendingApproval = .{ .capability = request.capability };
        self.mutex.lockUncancelable(self.h.io);
        if (!self.caps.approval or self.eof_reached or self.interrupt.isCanceled()) {
            self.mutex.unlock(self.h.io);
            return .denied;
        }
        self.approval_seq += 1;
        const req_id = std.fmt.bufPrint(&pending.id_buf, "apr-{d}", .{self.approval_seq}) catch {
            self.mutex.unlock(self.h.io);
            return .denied;
        };
        pending.id_len = req_id.len;
        self.approvals.add(self.h.gpa, &pending) catch {
            self.mutex.unlock(self.h.io);
            return .denied;
        };
        defer {
            self.mutex.lockUncancelable(self.h.io);
            self.approvals.removeAndRecord(&pending);
            self.mutex.unlock(self.h.io);
        }

        const scope_options = [_][]const u8{ "allow_once", "allow_session", "deny" };
        self.writeLocked(.{
            .type = "approval_request",
            .requestId = pending.id(),
            .capability = request.capability.name(),
            .source = @tagName(request.source),
            .targetKind = @tagName(request.target.kind),
            .target = request.target.value,
            .scopeOptions = scope_options,
        }) catch {
            self.mutex.unlock(self.h.io);
            return .denied;
        };

        while (pending.decision == .pending and !self.eof_reached and !self.interrupt.isCanceled()) {
            self.approval_cond.waitTimeout(self.h.io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        }
        const decision = pending.decision;
        self.mutex.unlock(self.h.io);

        return switch (decision) {
            .allow_once => .approved,
            .allow_session => blk: {
                self.h.addSessionGrant(request.capability) catch return .denied;
                break :blk .approved;
            },
            .deny, .pending => .denied,
        };
    }

    fn getModels(self: *Server, req: Request) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const result = self.h.switchModel("") catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        var listed = switch (result) {
            .listed => |l| l,
            .switched => unreachable,
        };
        defer listed.deinit();

        const ModelView = struct {
            provider: []const u8,
            id: []const u8,
            api: []const u8,
            contextWindow: u32,
            source: []const u8,
        };
        const items = try self.h.gpa.alloc(ModelView, listed.choices.len);
        defer self.h.gpa.free(items);
        for (listed.choices, items) |choice, *dst| {
            dst.* = .{
                .provider = choice.provider,
                .id = choice.id,
                .api = apiName(choice.api),
                .contextWindow = choice.context_window,
                .source = @tagName(choice.source),
            };
        }
        return self.response(req, .{
            .active = .{
                .provider = listed.active_provider,
                .id = listed.active_model,
                .api = apiName(listed.active_api),
                .thinkingLevel = @tagName(listed.thinking_level),
            },
            .models = items,
        });
    }

    fn setModel(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const model_val = obj.get("model") orelse return self.failure(req, "InvalidParams", "Missing model");
        if (model_val != .string or std.mem.trim(u8, model_val.string, " \t\r\n").len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty model string");
        }
        var spec_owned: ?[]u8 = null;
        defer if (spec_owned) |s| self.h.gpa.free(s);
        const spec = if (obj.get("provider")) |prov_val| blk: {
            if (prov_val != .string or prov_val.string.len == 0) {
                return self.failure(req, "InvalidParams", "Expected a nonempty provider string");
            }
            spec_owned = try std.fmt.allocPrint(self.h.gpa, "{s}/{s}", .{ prov_val.string, model_val.string });
            break :blk spec_owned.?;
        } else model_val.string;

        const switched = self.h.switchModel(spec) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        const summary = switch (switched) {
            .switched => |s| s,
            .listed => |*l| {
                var owned = l.*;
                owned.deinit();
                return self.failure(req, "InvalidParams", "Expected a nonempty model string");
            },
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{
            .model = .{
                .id = summary.model,
                .provider = summary.provider,
                .api = apiName(summary.api),
                .contextWindow = summary.context_window,
            },
            .thinkingLevel = @tagName(summary.thinking_level),
        });
    }

    fn setThinkingLevel(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const level_val = obj.get("level") orelse return self.failure(req, "InvalidParams", "Missing thinking level");
        if (level_val != .string or level_val.string.len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty thinking level");
        }
        const level = self.h.setThinking(level_val.string) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{ .thinkingLevel = @tagName(level) });
    }

    fn newSession(self: *Server, req: Request) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        _ = self.h.newSession() catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{
            .sessionFile = self.session_file,
            .activeLeaf = self.activeLeafLocked(),
            .cwd = self.status.cwd,
        });
    }

    fn resumeSession(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const path_val = obj.get("path") orelse return self.failure(req, "InvalidParams", "Missing session path");
        if (path_val != .string or path_val.string.len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty session path");
        }
        _ = self.h.resumeSession(path_val.string) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{
            .sessionFile = self.session_file,
            .activeLeaf = self.activeLeafLocked(),
            .messageCount = self.h.runtime.messages.items.len,
        });
    }

    fn listSessions(self: *Server, req: Request) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const sessions = self.h.listSessions(self.h.gpa) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer harness.freeSessionList(self.h.gpa, sessions);

        const SessionView = struct {
            path: []const u8,
            basename: []const u8,
            preview: []const u8,
            messageCount: usize,
            modifiedMs: i64,
        };
        const views = try self.h.gpa.alloc(SessionView, sessions.len);
        defer self.h.gpa.free(views);
        for (sessions, views) |s, *dst| {
            dst.* = .{
                .path = s.path,
                .basename = s.basename,
                .preview = s.preview,
                .messageCount = s.message_count,
                .modifiedMs = @intCast(@divFloor(s.mtime_ns, std.time.ns_per_ms)),
            };
        }
        return self.response(req, .{ .sessions = views });
    }

    fn getMessages(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        var include_system = false;
        if (obj.get("includeSystem")) |v| {
            if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean includeSystem");
            include_system = v.bool;
        }
        var limit: usize = max_messages_limit;
        if (obj.get("limit")) |v| {
            const parsed_limit = parsePositiveUsize(v) orelse return self.failure(req, "InvalidParams", "Expected positive integer limit");
            limit = @min(parsed_limit, max_messages_limit);
        }

        var filtered: std.ArrayList(zpi.model.Message) = .empty;
        defer filtered.deinit(self.h.gpa);
        for (self.h.runtime.messages.items) |msg| {
            if (!include_system and msg.role == .system) continue;
            try filtered.append(self.h.gpa, msg);
        }
        const total = filtered.items.len;
        const start = total -| limit;
        return self.response(req, .{
            .total = total,
            .messages = filtered.items[start..],
        });
    }

    fn compact(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const focus: []const u8 = if (obj.get("focus")) |v| blk: {
            if (v != .string) return self.failure(req, "InvalidParams", "Expected string focus");
            break :blk v.string;
        } else "";
        const compacted = self.h.compact(focus) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{
            .compacted = compacted,
            .activeLeaf = self.activeLeafLocked(),
        });
    }

    fn getTree(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        var end_index = self.h.treeCount();
        if (obj.get("before")) |before_val| {
            if (before_val != .string or before_val.string.len == 0) {
                return self.failure(req, "InvalidParams", "Expected nonempty string before");
            }
            end_index = self.h.store.entryIndex(before_val.string) orelse {
                return self.failure(req, "UnknownSessionEntry", "UnknownSessionEntry");
            };
        }
        var page = self.h.treePage(end_index) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer page.deinit();

        const EntryView = struct {
            id: []const u8,
            parentId: ?[]const u8,
            label: []const u8,
            preview: []const u8,
            isActive: bool,
        };
        const entries = try self.h.gpa.alloc(EntryView, page.entries.len);
        defer self.h.gpa.free(entries);
        for (page.entries, entries) |entry, *dst| {
            dst.* = .{
                .id = entry.id,
                .parentId = entry.parent_id,
                .label = entry.label,
                .preview = entry.preview,
                .isActive = entry.is_active,
            };
        }
        return self.response(req, .{
            .active = page.active,
            .earlierId = page.earlier_id,
            .entries = entries,
        });
    }

    fn switchBranch(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const target_val = obj.get("targetId") orelse return self.failure(req, "InvalidParams", "Missing targetId");
        if (target_val != .string or target_val.string.len == 0) {
            return self.failure(req, "InvalidParams", "Expected a nonempty string targetId");
        }
        var summarize = false;
        if (obj.get("summarize")) |v| {
            if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean summarize");
            summarize = v.bool;
        }
        var cmd_buf: [256]u8 = undefined;
        const cmd = if (summarize)
            std.fmt.bufPrint(&cmd_buf, "--summary {s}", .{target_val.string}) catch {
                return self.failure(req, "InvalidParams", "targetId is too long");
            }
        else
            target_val.string;

        const outcome = self.h.runTreeCommand(cmd) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return switch (outcome) {
            .already_active => self.writeResponseLocked(req, .{
                .status = "already_active",
                .target = target_val.string,
                .summarized = false,
                .activeLeaf = self.activeLeafLocked(),
            }),
            .branched => |b| self.writeResponseLocked(req, .{
                .status = "branched",
                .target = b.target,
                .summarized = b.summarized,
                .activeLeaf = self.activeLeafLocked(),
            }),
            .list => |*p| {
                var owned = p.*;
                owned.deinit();
                return self.writeFailureLocked(req, "InvalidParams", "Expected a target entry id");
            },
        };
    }

    fn getStats(self: *Server, req: Request) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const stats = self.h.sessionStats() catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        return self.response(req, .{
            .sessionFile = stats.file_path,
            .provider = stats.provider,
            .model = stats.model,
            .api = apiName(stats.api),
            .thinkingLevel = @tagName(stats.thinking_level),
            .totalMessages = stats.total_messages,
            .userMessages = stats.user_messages,
            .assistantMessages = stats.assistant_messages,
            .toolCalls = stats.tool_calls,
            .toolResults = stats.tool_results,
            .activeLeaf = stats.active_leaf,
            .contextTokensEstimate = stats.context_tokens_estimate,
            .contextWindow = stats.context_window,
        });
    }

    fn setPlanMode(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const enabled_val = obj.get("enabled") orelse return self.failure(req, "InvalidParams", "Missing enabled boolean");
        if (enabled_val != .bool) return self.failure(req, "InvalidParams", "Expected boolean enabled");
        self.h.setPlanMode(enabled_val.bool);
        const tool_names = try self.h.gpa.alloc([]const u8, self.h.enabled_tools.len);
        defer self.h.gpa.free(tool_names);
        for (self.h.enabled_tools, tool_names) |tool, *dst| dst.* = tool.definition.name;
        return self.response(req, .{
            .planMode = self.h.plan_mode,
            .tools = tool_names,
        });
    }

    fn getTodos(self: *Server, req: Request) !void {
        const items = self.h.todoSnapshots(self.h.gpa) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer harness.Harness.freeTodoSnapshots(self.h.gpa, items);
        return self.response(req, .{ .todos = items });
    }

    fn rewindCommand(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const target_str: []const u8 = if (obj.get("target")) |v| blk: {
            if (v != .string) return self.failure(req, "InvalidParams", "Expected string target");
            break :blk v.string;
        } else "list";
        var branch = false;
        if (obj.get("branch")) |v| {
            if (v != .bool) return self.failure(req, "InvalidParams", "Expected boolean branch");
            branch = v.bool;
        }
        const is_list = target_str.len == 0 or std.mem.eql(u8, target_str, "list") or std.mem.eql(u8, target_str, "--list");
        if (!is_list) {
            const auth = self.h.authorize(.rpc_control, .rpc, .request, null) catch |err| {
                return self.failure(req, @errorName(err), @errorName(err));
            };
            if (!auth.result.allowed()) return self.failure(req, "CapabilityDenied", "CapabilityDenied");
            try self.h.auditOutcome(.allowed, auth);
        }
        const arg = if (branch and !is_list)
            try std.fmt.allocPrint(self.h.gpa, "{s} --branch", .{target_str})
        else
            try self.h.gpa.dupe(u8, target_str);
        defer self.h.gpa.free(arg);
        const msg = self.h.rewind(self.h.gpa, arg) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer self.h.gpa.free(msg);
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        self.refreshSnapshotLocked();
        return self.writeResponseLocked(req, .{
            .message = std.mem.trimEnd(u8, msg, "\r\n"),
            .activeLeaf = self.activeLeafLocked(),
        });
    }

    fn exportSession(self: *Server, req: Request, obj: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.failure(req, "AgentBusy", "Agent is busy");
        try self.waitForWorker();
        const raw_path: []const u8 = if (obj.get("path")) |v| blk: {
            if (v != .string) return self.failure(req, "InvalidParams", "Expected string path");
            break :blk v.string;
        } else "";
        const auth = self.h.authorize(.rpc_control, .rpc, .request, null) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        if (!auth.result.allowed()) return self.failure(req, "CapabilityDenied", "CapabilityDenied");
        const written = self.h.exportMarkdown(self.h.gpa, raw_path) catch |err| {
            try self.h.auditOutcome(.failed, auth);
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer self.h.gpa.free(written);
        try self.h.auditOutcome(.allowed, auth);
        return self.response(req, .{ .path = written });
    }

    fn listSubagents(self: *Server, req: Request) !void {
        const items = self.h.subagentSnapshots(self.h.gpa) catch |err| {
            return self.failure(req, @errorName(err), @errorName(err));
        };
        defer harness.Harness.freeSubagentSnapshots(self.h.gpa, items);
        return self.response(req, .{ .subagents = items });
    }

    fn joinWorker(self: *Server) void {
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
    }

    fn waitForWorker(self: *Server) !void {
        self.joinWorker();
        if (self.worker_error) |err| return err;
    }

    fn response(self: *Server, req: Request, data: anytype) !void {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return self.writeResponseLocked(req, data);
    }

    fn writeResponseLocked(self: *Server, req: Request, data: anytype) !void {
        return self.writeLocked(.{ .type = "response", .id = req.id, .command = req.command, .success = true, .data = data });
    }

    fn failure(self: *Server, req: Request, code: []const u8, message: []const u8) !void {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return self.writeFailureLocked(req, code, message);
    }

    fn writeFailureLocked(self: *Server, req: Request, code: []const u8, message: []const u8) !void {
        if (self.caps.error_codes) {
            return self.writeLocked(.{
                .type = "response",
                .id = req.id,
                .command = req.command,
                .success = false,
                .error_code = code,
                .@"error" = message,
            });
        }
        return self.writeLocked(.{ .type = "response", .id = req.id, .command = req.command, .success = false, .@"error" = message });
    }

    fn emit(context: *anyopaque, event: harness.Event) anyerror!void {
        const self: *Server = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        switch (event) {
            .turn_started => {},
            .performance => |measurement| try self.writeLocked(.{ .type = "zpi_performance", .phase = measurement.phase, .elapsed_ns = measurement.elapsed_ns }),
            .extension_event => |ext| try self.writeLocked(.{ .type = "extension_event", .event = ext }),
            .agent => |ev| switch (ev) {
                .message_appended => |msg| try self.writeLocked(.{ .type = "message_end", .message = msg }),
                .provider => |provider| {
                    switch (provider) {
                        .usage => |u| {
                            self.turn_usage.input_tokens +|= u.input_tokens;
                            self.turn_usage.output_tokens +|= u.output_tokens;
                            self.turn_usage.total_tokens +|= u.total_tokens;
                            self.turn_usage.cache_read_tokens +|= u.cache_read_tokens;
                            self.turn_usage.cache_write_tokens +|= u.cache_write_tokens;
                        },
                        .done => |reason| self.turn_stop_reason = reason,
                        else => {},
                    }
                    try self.writeLocked(.{ .type = "provider_event", .event = provider });
                },
                .tool_start => |call| try self.writeLocked(.{
                    .type = "tool_execution_start",
                    .id = call.id,
                    .name = call.name,
                    .arguments = call.arguments,
                }),
                .tool_update => |update| try self.writeLocked(.{ .type = "tool_execution_update", .id = update.call.id, .name = update.call.name, .result = update.result }),
                .tool_end => |ended| {
                    const started = zpi.model.Timing.start(self.h.runtime.timing, self.h.io);
                    try self.writeLocked(.{ .type = "tool_execution_end", .id = ended.call.id, .result = ended.result });
                    if (started) |from| {
                        const to = std.Io.Clock.Timestamp.now(self.h.io, .awake);
                        try self.writeLocked(.{ .type = "zpi_performance", .phase = "rpc_tool_result_write", .elapsed_ns = from.durationTo(to).raw.nanoseconds });
                    }
                },
                .retry_scheduled => |r| try self.writeLocked(.{ .type = "auto_retry_start", .attempt = r.attempt, .max_attempts = r.max_attempts, .delay_ms = r.delay_ms, .error_code = r.error_code }),
                .retry_finished => |r| try self.writeLocked(.{ .type = "auto_retry_end", .success = r.success, .attempt = r.attempt, .error_code = r.error_code }),
                .compacted => |c| try self.writeLocked(.{ .type = "compaction", .tokens_before = c.tokens_before, .first_kept_id = c.first_kept_id, .automatic = c.automatic }),
                .settled => {}, // runPrompt emits the terminal event after the harness returns.
            },
            .goal_update => |g| if (self.caps.turn_events) try self.writeLocked(.{
                .type = "goal_update",
                .phase = @tagName(g.phase),
                .iteration = g.iteration,
                .maxIterations = g.max_iterations,
                .detail = if (g.detail.len > 0) g.detail else null,
            }),
            .plugin_diagnostic => |d| if (self.caps.turn_events) try self.writeLocked(.{
                .type = "plugin_diagnostic",
                .pluginId = d.id,
                .phase = d.phase,
                .code = d.code,
            }),
            .turn_error, .compaction_empty => {},
        }
    }

    fn writeLocked(self: *Server, value: anytype) !void {
        const data = try std.json.Stringify.valueAlloc(self.h.gpa, value, .{ .emit_null_optional_fields = false });
        defer self.h.gpa.free(data);
        const output = std.Io.File.stdout();
        try output.writeStreamingAll(self.h.io, data);
        try output.writeStreamingAll(self.h.io, "\n");
    }
};

fn decodeImages(a: std.mem.Allocator, value: std.json.Value) ![]OwnedImage {
    if (value != .array) return error.InvalidImages;
    const items = value.array.items;
    if (items.len > zpi.model.Image.max_message_images) return error.TooManyImages;
    var out = try a.alloc(OwnedImage, items.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |img| {
            a.free(img.bytes);
            a.free(img.mime_type);
        }
        a.free(out);
    }
    var total_bytes: usize = 0;
    for (items) |entry| {
        if (entry != .object) return error.InvalidImages;
        const mime_val = entry.object.get("mimeType") orelse entry.object.get("mime_type") orelse return error.InvalidImages;
        const data_val = entry.object.get("data") orelse return error.InvalidImages;
        if (mime_val != .string or data_val != .string) return error.InvalidImages;
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_val.string) catch return error.InvalidImageEncoding;
        if (decoded_len == 0 or decoded_len > zpi.model.Image.max_message_bytes) return error.InvalidImageSize;
        if (decoded_len > zpi.model.Image.max_message_bytes - total_bytes) return error.ImagesTooLarge;
        const bytes = try a.alloc(u8, decoded_len);
        errdefer a.free(bytes);
        std.base64.standard.Decoder.decode(bytes, data_val.string) catch return error.InvalidImageEncoding;
        const check: zpi.model.Image = .{ .bytes = bytes, .mime_type = mime_val.string };
        try check.validate();
        const mime = try a.dupe(u8, mime_val.string);
        out[built] = .{ .bytes = bytes, .mime_type = mime };
        built += 1;
        total_bytes += decoded_len;
    }
    return out;
}

fn freeOwnedImages(a: std.mem.Allocator, images: []OwnedImage) void {
    for (images) |img| {
        a.free(img.bytes);
        a.free(img.mime_type);
    }
    a.free(images);
}

fn parsePositiveUsize(value: std.json.Value) ?usize {
    return switch (value) {
        .integer => |n| if (n > 0) std.math.cast(usize, n) else null,
        .number_string => |s| blk: {
            const parsed = std.fmt.parseInt(usize, s, 10) catch break :blk null;
            break :blk if (parsed > 0) parsed else null;
        },
        else => null,
    };
}

fn apiName(api: harness.Api) []const u8 {
    return switch (api) {
        .openai_completions => "openai-completions",
        .openai_responses => "openai-responses",
        .anthropic_messages => "anthropic-messages",
        .gemini_generate_content => "gemini-generate-content",
    };
}

fn parseFrame(allocator: std.mem.Allocator, frame: []const u8) !std.json.Parsed(std.json.Value) {
    if (!std.unicode.utf8ValidateSlice(frame)) return error.InvalidRpcUtf8;
    var scanner = std.json.Scanner.initCompleteInput(allocator, frame);
    defer scanner.deinit();
    for (0..max_tokens) |_| {
        const token = try scanner.next();
        if (scanner.stackHeight() > max_depth) return error.RpcRecordTooDeep;
        if (token == .end_of_document) return std.json.parseFromSlice(std.json.Value, allocator, frame, .{ .parse_numbers = false });
    }
    return error.RpcRecordTooComplex;
}

test "RPC parser bounds nesting and rejects duplicate fields and invalid UTF-8" {
    const a = std.testing.allocator;
    const parsed = try parseFrame(a, "{\"id\":\"1\",\"type\":\"prompt\",\"message\":\"[[[[\\u2028]]]]\"}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("[[[[\u{2028}]]]]", parsed.value.object.get("message").?.string);
    try std.testing.expectError(error.DuplicateField, parseFrame(a, "{\"id\":\"a\",\"id\":\"b\"}"));
    try std.testing.expectError(error.InvalidRpcUtf8, parseFrame(a, "\"\xff\""));
    const nested_open: [max_depth + 1]u8 = @splat('[');
    const nested_close: [max_depth + 1]u8 = @splat(']');
    try std.testing.expectError(error.RpcRecordTooDeep, parseFrame(a, &(nested_open ++ nested_close)));
}

test "RPC image decoder validates PNG magic bytes and rejects mismatched MIME" {
    const a = std.testing.allocator;
    // Valid 8-byte PNG signature base64: iVBORw0KGgo=
    const good = try parseFrame(a, "[{\"mimeType\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}]");
    defer good.deinit();
    const images = try decodeImages(a, good.value);
    defer freeOwnedImages(a, images);
    try std.testing.expectEqual(@as(usize, 1), images.len);
    try std.testing.expectEqualStrings("image/png", images[0].mime_type);

    const bad_mime = try parseFrame(a, "[{\"mimeType\":\"image/jpeg\",\"data\":\"iVBORw0KGgo=\"}]");
    defer bad_mime.deinit();
    try std.testing.expectError(error.ImageMimeMismatch, decodeImages(a, bad_mime.value));

    const bad_b64 = try parseFrame(a, "[{\"mimeType\":\"image/png\",\"data\":\"not-base64!!!\"}]");
    defer bad_b64.deinit();
    try std.testing.expectError(error.InvalidImageEncoding, decodeImages(a, bad_b64.value));
}

test "RPC positive integer parser handles number_string and rejects zero or negative" {
    try std.testing.expectEqual(@as(?usize, 42), parsePositiveUsize(.{ .number_string = "42" }));
    try std.testing.expectEqual(@as(?usize, null), parsePositiveUsize(.{ .number_string = "0" }));
    try std.testing.expectEqual(@as(?usize, null), parsePositiveUsize(.{ .number_string = "-5" }));
    try std.testing.expectEqual(@as(?usize, null), parsePositiveUsize(.{ .string = "42" }));
}

test "ApprovalRegistry allows only one transition per request under concurrency and rejects late replies" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var registry = ApprovalRegistry{};
    defer registry.deinit(a);

    var pending = PendingApproval{ .capability = .process_exec };
    const id_str = "apr-42";
    @memcpy(pending.id_buf[0..id_str.len], id_str);
    pending.id_len = id_str.len;
    try registry.add(a, &pending);

    const Shared = struct {
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        barrier_cond: std.Io.Condition = .init,
        arrived: usize = 0,
        registry: *ApprovalRegistry,
        results: [2]ApprovalResolution = .{ .unknown, .unknown },

        fn worker(self: *@This(), idx: usize, decision: ApprovalDecision) void {
            self.mutex.lockUncancelable(self.io);
            self.arrived += 1;
            if (self.arrived < 2) {
                while (self.arrived < 2) {
                    self.barrier_cond.wait(self.io, &self.mutex) catch break;
                }
            } else {
                self.barrier_cond.broadcast(self.io);
            }
            self.results[idx] = self.registry.resolve("apr-42", decision);
            self.mutex.unlock(self.io);
        }
    };

    var shared = Shared{ .io = io, .registry = &registry };
    const t0 = try std.Thread.spawn(.{}, Shared.worker, .{ &shared, 0, .allow_once });
    const t1 = try std.Thread.spawn(.{}, Shared.worker, .{ &shared, 1, .deny });
    t0.join();
    t1.join();

    // Exactly one competitor won the single pending -> resolved transition.
    const won0 = shared.results[0] == .resolved and shared.results[1] == .already_resolved;
    const won1 = shared.results[1] == .resolved and shared.results[0] == .already_resolved;
    try std.testing.expect(won0 or won1);
    const expected_decision: ApprovalDecision = if (won0) .allow_once else .deny;
    try std.testing.expectEqual(expected_decision, pending.decision);

    // Late duplicate after removal still reports already_resolved, while unknown IDs report unknown.
    registry.removeAndRecord(&pending);
    try std.testing.expectEqual(ApprovalResolution.already_resolved, registry.resolve("apr-42", .allow_session));
    try std.testing.expectEqual(ApprovalResolution.unknown, registry.resolve("apr-999", .deny));
}
