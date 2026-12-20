//! Goal-driven autonomous execution loop (`/goal`).
//!
//! Parses `/goal` commands, formats structured autonomous prompts and
//! continuation prompts, inspects completion/blocker markers (ignoring fenced
//! code blocks), and tracks bounded status for `/goal status`.
const std = @import("std");

pub const default_max_iterations: usize = 5;
pub const max_allowed_iterations: usize = 20;
pub const max_objective_bytes: usize = 64 * 1024;
pub const max_verify_bytes: usize = 16 * 1024;
pub const max_verify_feedback_bytes: usize = 8 * 1024;

pub const complete_marker = "<goal-complete/>";
pub const complete_marker_pair = "<goal-complete></goal-complete>";
pub const blocked_open = "<goal-blocked>";
pub const blocked_close = "</goal-blocked>";

pub const usage_text =
    "Usage: /goal [--max-iterations N] [--verify \"<cmd>\"] <objective>\n" ++
    "       /goal status\n" ++
    "Runs an autonomous multi-iteration loop until the agent emits <goal-complete/> (and optional --verify passes) or reaches max iterations (default 5, max 20).\n";

pub const Spec = struct {
    objective: []const u8,
    max_iterations: usize = default_max_iterations,
    verify_command: ?[]const u8 = null,
};

pub const Command = union(enum) {
    usage,
    status,
    run: Spec,
};

pub const Outcome = union(enum) {
    incomplete,
    complete,
    blocked: []const u8,
};

pub const Status = enum {
    idle,
    running,
    achieved,
    blocked,
    verify_failed,
    max_iterations,
    canceled,
    failed,
};

pub const UpdatePhase = enum {
    started,
    iteration_start,
    verifying,
    verify_passed,
    verify_failed,
    continuing,
    achieved,
    blocked,
    incomplete,
    canceled,
    failed,
};

pub const Update = struct {
    phase: UpdatePhase,
    iteration: usize = 0,
    max_iterations: usize = 0,
    detail: []const u8 = "",
};

pub const Record = struct {
    status: Status = .idle,
    objective: ?[]u8 = null,
    verify_command: ?[]u8 = null,
    blocked_reason: ?[]u8 = null,
    iteration: usize = 0,
    max_iterations: usize = 0,
    elapsed_ms: u64 = 0,
    verify_passed: ?bool = null,

    pub fn deinit(self: *Record, gpa: std.mem.Allocator) void {
        if (self.objective) |v| gpa.free(v);
        if (self.verify_command) |v| gpa.free(v);
        if (self.blocked_reason) |v| gpa.free(v);
        self.* = .{};
    }

    pub fn begin(self: *Record, gpa: std.mem.Allocator, spec: Spec) !void {
        self.deinit(gpa);
        self.objective = try gpa.dupe(u8, spec.objective);
        errdefer {
            if (self.objective) |v| gpa.free(v);
            self.objective = null;
        }
        if (spec.verify_command) |cmd| {
            self.verify_command = try gpa.dupe(u8, cmd);
        }
        self.status = .running;
        self.iteration = 0;
        self.max_iterations = spec.max_iterations;
        self.elapsed_ms = 0;
        self.verify_passed = null;
    }

    pub fn setBlockedReason(self: *Record, gpa: std.mem.Allocator, reason: []const u8) void {
        if (self.blocked_reason) |old| gpa.free(old);
        const clipped = reason[0..clippedUtf8(reason, 512)];
        self.blocked_reason = gpa.dupe(u8, clipped) catch null;
    }

    pub fn formatStatusAlloc(self: *const Record, a: std.mem.Allocator) ![]u8 {
        if (self.status == .idle or self.objective == null) {
            return a.dupe(u8, "No active or recent goal.\n" ++ usage_text);
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        const tenths = self.elapsed_ms / 100;
        try out.print(a, "Goal status: {s} (iteration {d}/{d}, {d}.{d}s)\n", .{
            @tagName(self.status),
            self.iteration,
            self.max_iterations,
            tenths / 10,
            tenths % 10,
        });
        const obj = self.objective.?;
        const obj_preview = obj[0..clippedUtf8(obj, 200)];
        try out.print(a, "Objective:   {s}{s}\n", .{ obj_preview, if (obj_preview.len < obj.len) "..." else "" });
        if (self.verify_command) |cmd| {
            const v_state: []const u8 = if (self.verify_passed) |ok| (if (ok) "passed" else "failed") else "pending";
            try out.print(a, "Verify:      {s} ({s})\n", .{ cmd, v_state });
        }
        if (self.blocked_reason) |reason| {
            try out.print(a, "Blocked:     {s}\n", .{reason});
        }
        return out.toOwnedSlice(a);
    }
};

pub fn isGoalCommand(input: []const u8) bool {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (!std.mem.startsWith(u8, trimmed, "/goal")) return false;
    if (trimmed.len == "/goal".len) return true;
    return std.ascii.isWhitespace(trimmed["/goal".len]);
}

pub fn parseCommand(a: std.mem.Allocator, input: []const u8) !Command {
    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (!isGoalCommand(trimmed)) return error.InvalidGoalArguments;
    if (!std.unicode.utf8ValidateSlice(trimmed) or std.mem.indexOfScalar(u8, trimmed, 0) != null) return error.InvalidGoalArguments;

    var rest = std.mem.trimStart(u8, trimmed["/goal".len..], " \t\r\n");
    if (rest.len == 0) return .usage;
    if (std.mem.eql(u8, rest, "status") or std.mem.eql(u8, rest, "--status")) return .status;
    if (std.mem.eql(u8, rest, "help") or std.mem.eql(u8, rest, "--help") or std.mem.eql(u8, rest, "-h")) return .usage;

    var max_iterations: usize = default_max_iterations;
    var verify_command: ?[]const u8 = null;

    while (rest.len > 0 and rest[0] == '-') {
        if (std.mem.eql(u8, rest, "--") or std.mem.startsWith(u8, rest, "-- ") or std.mem.startsWith(u8, rest, "--\t") or std.mem.startsWith(u8, rest, "--\n")) {
            rest = std.mem.trimStart(u8, rest[2..], " \t\r\n");
            break;
        }
        const tok = takeToken(a, &rest) catch return error.InvalidGoalArguments;
        if (std.mem.eql(u8, tok, "--max-iterations") or std.mem.eql(u8, tok, "-n")) {
            const val = takeToken(a, &rest) catch return error.InvalidGoalArguments;
            max_iterations = parseIterations(val) orelse return error.InvalidGoalArguments;
        } else if (std.mem.startsWith(u8, tok, "--max-iterations=")) {
            max_iterations = parseIterations(tok["--max-iterations=".len..]) orelse return error.InvalidGoalArguments;
        } else if (std.mem.startsWith(u8, tok, "-n=")) {
            max_iterations = parseIterations(tok["-n=".len..]) orelse return error.InvalidGoalArguments;
        } else if (std.mem.eql(u8, tok, "--verify") or std.mem.eql(u8, tok, "-v")) {
            const val = takeToken(a, &rest) catch return error.InvalidGoalArguments;
            const cmd = std.mem.trim(u8, val, " \t\r\n");
            if (cmd.len == 0 or cmd.len > max_verify_bytes) return error.InvalidGoalArguments;
            verify_command = cmd;
        } else if (std.mem.startsWith(u8, tok, "--verify=")) {
            const val = try unquoteValue(a, tok["--verify=".len..]);
            const cmd = std.mem.trim(u8, val, " \t\r\n");
            if (cmd.len == 0 or cmd.len > max_verify_bytes) return error.InvalidGoalArguments;
            verify_command = cmd;
        } else {
            return error.InvalidGoalArguments;
        }
    }

    const objective = std.mem.trim(u8, rest, " \t\r\n");
    if (objective.len == 0 or objective.len > max_objective_bytes) return error.InvalidGoalArguments;
    return .{ .run = .{
        .objective = objective,
        .max_iterations = max_iterations,
        .verify_command = verify_command,
    } };
}

fn parseIterations(text: []const u8) ?usize {
    if (text.len == 0) return null;
    const n = std.fmt.parseInt(usize, text, 10) catch return null;
    if (n == 0 or n > max_allowed_iterations) return null;
    return n;
}

fn unquoteValue(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len >= 2 and (raw[0] == '"' or raw[0] == '\'')) {
        const quote = raw[0];
        if (raw[raw.len - 1] != quote) return error.InvalidGoalArguments;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var i: usize = 1;
        while (i + 1 < raw.len) : (i += 1) {
            if (quote == '"' and raw[i] == '\\' and i + 2 < raw.len) {
                i += 1;
            }
            try out.append(a, raw[i]);
        }
        return out.toOwnedSlice(a);
    }
    return raw;
}

fn takeToken(a: std.mem.Allocator, rest: *[]const u8) ![]const u8 {
    const s = std.mem.trimStart(u8, rest.*, " \t\r\n");
    if (s.len == 0) return error.InvalidGoalArguments;
    if (s[0] == '"' or s[0] == '\'') {
        const quote = s[0];
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            if (quote == '"' and s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                try out.append(a, s[i]);
                continue;
            }
            if (s[i] == quote) {
                rest.* = std.mem.trimStart(u8, s[i + 1 ..], " \t\r\n");
                return out.toOwnedSlice(a);
            }
            try out.append(a, s[i]);
        }
        return error.InvalidGoalArguments;
    }
    var i: usize = 0;
    var in_quote: u8 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_quote != 0) {
            if (in_quote == '"' and c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == in_quote) in_quote = 0;
        } else {
            if (c == '"' or c == '\'') {
                in_quote = c;
            } else if (std.ascii.isWhitespace(c)) {
                break;
            }
        }
    }
    if (in_quote != 0) return error.InvalidGoalArguments;
    const tok = s[0..i];
    rest.* = std.mem.trimStart(u8, s[i..], " \t\r\n");
    return tok;
}

/// Inspect assistant text for `<goal-complete/>` or `<goal-blocked>...</goal-blocked>`,
/// skipping markdown fenced code blocks so examples do not falsely terminate the loop.
pub fn inspectResponse(text: []const u8) Outcome {
    var in_fence = false;
    var found_complete = false;
    var blocked_reason: ?[]const u8 = null;

    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line_start = offset;
        offset += raw_line.len + 1;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;

        if (std.mem.indexOf(u8, raw_line, blocked_open)) |open_rel| {
            const abs_open = line_start + open_rel + blocked_open.len;
            if (std.mem.indexOf(u8, text[abs_open..], blocked_close)) |close_rel| {
                const reason = std.mem.trim(u8, text[abs_open .. abs_open + close_rel], " \t\r\n");
                blocked_reason = if (reason.len > 0) reason else "Blocked";
            }
        }
        if (std.mem.indexOf(u8, raw_line, complete_marker) != null or
            std.mem.indexOf(u8, raw_line, complete_marker_pair) != null)
        {
            found_complete = true;
        }
    }

    if (blocked_reason) |reason| return .{ .blocked = reason };
    if (found_complete) return .complete;
    return .incomplete;
}

pub fn buildInitialPrompt(a: std.mem.Allocator, spec: Spec, has_subagent: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a,
        \\[Goal Mode — max {d} iterations]
        \\Objective:
        \\{s}
        \\
        \\Execution rules:
        \\1. Break the objective down into concrete, verifiable acceptance criteria before making changes.
        \\2. Work thoroughly and autonomously across multiple tool calls without stopping early at partial progress or asking routine confirmation questions.
        \\3. Verify every change against tests, builds, or concrete checks before concluding.
        \\
    , .{ spec.max_iterations, spec.objective });
    if (has_subagent) {
        try out.appendSlice(a, "4. The `subagent` tool is enabled: delegate independent parallel exploration, code review, or worktree-isolated edits when helpful.\n");
    }
    if (spec.verify_command) |cmd| {
        try out.print(a, "Verification command (Zpi will run this automatically when you report completion): `{s}`\n", .{cmd});
    }
    try out.appendSlice(a,
        \\Completion protocol:
        \\- Only when the objective is fully achieved and verified, end your final response with `<goal-complete/>` on its own line.
        \\- If you hit an external blocker you cannot resolve autonomously (e.g. missing credentials, denied capability, missing external service), end with `<goal-blocked>concise reason</goal-blocked>`.
    );
    return out.toOwnedSlice(a);
}

pub fn buildContinuationPrompt(
    a: std.mem.Allocator,
    spec: Spec,
    completed_iteration: usize,
    verify_failure: ?[]const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    if (verify_failure) |failure| {
        const clipped = failure[0..clippedUtf8(failure, max_verify_feedback_bytes)];
        try out.print(a,
            \\[Goal Mode — iteration {d}/{d}: verification failed]
            \\The verification command `{s}` failed with the following output:
            \\```
            \\{s}
            \\```
            \\Diagnose and fix the root cause, re-verify thoroughly, and end with `<goal-complete/>` only once everything passes (or `<goal-blocked>reason</goal-blocked>` if truly blocked).
        , .{ completed_iteration + 1, spec.max_iterations, spec.verify_command orelse "", clipped });
    } else {
        try out.print(a,
            \\[Goal Mode — iteration {d}/{d}: continue until goal is complete]
            \\Your previous response did not emit `<goal-complete/>` or `<goal-blocked>...</goal-blocked>`.
            \\Original objective: {s}
            \\Inspect what remains, finish all remaining implementation and verification steps thoroughly, and end with `<goal-complete/>` once fully achieved and verified (or `<goal-blocked>reason</goal-blocked>` if blocked).
        , .{ completed_iteration + 1, spec.max_iterations, spec.objective });
    }
    return out.toOwnedSlice(a);
}

fn clippedUtf8(text: []const u8, limit: usize) usize {
    var len = @min(text.len, limit);
    while (len > 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
    return len;
}

test "parseCommand parses usage, status, flags, quoted verify commands, and rejects invalid input" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    try std.testing.expect(isGoalCommand("/goal"));
    try std.testing.expect(isGoalCommand("  /goal ship feature"));
    try std.testing.expect(!isGoalCommand("/goals foo"));
    try std.testing.expect(!isGoalCommand("please /goal foo"));

    try std.testing.expectEqual(Command.usage, try parseCommand(aa, "/goal"));
    try std.testing.expectEqual(Command.usage, try parseCommand(aa, "/goal --help"));
    try std.testing.expectEqual(Command.status, try parseCommand(aa, "/goal status"));

    const simple = try parseCommand(aa, "/goal Fix all compiler warnings");
    try std.testing.expectEqualStrings("Fix all compiler warnings", simple.run.objective);
    try std.testing.expectEqual(@as(usize, default_max_iterations), simple.run.max_iterations);
    try std.testing.expect(simple.run.verify_command == null);

    const flagged = try parseCommand(aa, "/goal --max-iterations 3 --verify \"zig build test\" Implement parser and tests");
    try std.testing.expectEqual(@as(usize, 3), flagged.run.max_iterations);
    try std.testing.expectEqualStrings("zig build test", flagged.run.verify_command.?);
    try std.testing.expectEqualStrings("Implement parser and tests", flagged.run.objective);

    const eq_flagged = try parseCommand(aa, "/goal -n=8 --verify='pytest -q' -- --weird-objective");
    try std.testing.expectEqual(@as(usize, 8), eq_flagged.run.max_iterations);
    try std.testing.expectEqualStrings("pytest -q", eq_flagged.run.verify_command.?);
    try std.testing.expectEqualStrings("--weird-objective", eq_flagged.run.objective);

    try std.testing.expectError(error.InvalidGoalArguments, parseCommand(aa, "/goal --max-iterations 0 do thing"));
    try std.testing.expectError(error.InvalidGoalArguments, parseCommand(aa, "/goal --max-iterations 25 do thing"));
    try std.testing.expectError(error.InvalidGoalArguments, parseCommand(aa, "/goal --unknown foo"));
    try std.testing.expectError(error.InvalidGoalArguments, parseCommand(aa, "/goal --verify \"unterminated"));
    try std.testing.expectError(error.InvalidGoalArguments, parseCommand(aa, "/goal --max-iterations 3"));
}

test "inspectResponse detects completion and blocker markers while ignoring fenced code blocks" {
    try std.testing.expectEqual(Outcome.incomplete, inspectResponse("Working on step 1 of 3."));
    try std.testing.expectEqual(Outcome.incomplete, inspectResponse("Example:\n```xml\n<goal-complete/>\n```\nStill working."));
    try std.testing.expectEqual(Outcome.complete, inspectResponse("All tests pass.\n<goal-complete/>"));
    try std.testing.expectEqual(Outcome.complete, inspectResponse("Done.\n<goal-complete></goal-complete>"));
    const blocked = inspectResponse("Cannot proceed.\n<goal-blocked>Missing API credentials</goal-blocked>");
    try std.testing.expectEqualStrings("Missing API credentials", blocked.blocked);
}
