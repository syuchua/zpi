//! Tracks the last-seen Zpi version per agent directory so the interactive TUI
//! can display rendered Markdown release notes once after an upgrade.
const std = @import("std");

const state_filename = "last-seen-version";

/// Resolve the active Zpi agent directory (`PI_CODING_AGENT_DIR` or `$HOME/.zpi/agent`).
pub fn resolveAgentDir(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]u8 {
    if (environ.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0) return try allocator.dupe(u8, dir);
    }
    if (@import("platform").env.homeDir(environ)) |home| {
        if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent" });
    }
    return null;
}

/// Trim the trailing `## Verification` section (if present) and surrounding
/// whitespace so the TUI shows concise user-facing release notes.
pub fn trimForDisplay(raw: []const u8) []const u8 {
    const body = if (std.mem.indexOf(u8, raw, "\n## Verification")) |idx|
        raw[0..idx]
    else
        raw;
    return std.mem.trim(u8, body, " \t\r\n");
}

/// Checks whether Zpi was upgraded since the last interactive TUI launch in
/// `agent_dir`, and updates `last-seen-version` to `current_version`.
/// Returns an owned previous-version string (caller frees) when release notes
/// should be shown, or `null` on same-version launches and brand-new installs.
pub fn checkUpgrade(
    allocator: std.mem.Allocator,
    io: std.Io,
    agent_dir: []const u8,
    current_version: []const u8,
) !?[]u8 {
    if (agent_dir.len == 0 or current_version.len == 0) return null;
    const state_path = try std.fs.path.join(allocator, &.{ agent_dir, state_filename });
    defer allocator.free(state_path);

    if (std.Io.Dir.cwd().readFileAlloc(io, state_path, allocator, .limited(128))) |raw| {
        defer allocator.free(raw);
        const prev = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.eql(u8, prev, current_version)) return null;
        writeVersionBestEffort(allocator, io, agent_dir, state_path, current_version);
        return try allocator.dupe(u8, if (prev.len > 0) prev else "previous");
    } else |_| {}

    const had_prior_sessions = hasExistingSessions(allocator, io, agent_dir);
    writeVersionBestEffort(allocator, io, agent_dir, state_path, current_version);
    if (had_prior_sessions) {
        return try allocator.dupe(u8, "previous");
    }
    return null;
}

fn hasExistingSessions(allocator: std.mem.Allocator, io: std.Io, agent_dir: []const u8) bool {
    const sessions_dir = std.fs.path.join(allocator, &.{ agent_dir, "sessions" }) catch return false;
    defer allocator.free(sessions_dir);
    var dir = std.Io.Dir.cwd().openDir(io, sessions_dir, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".jsonl")) return true;
    }
    return false;
}

fn writeVersionBestEffort(
    allocator: std.mem.Allocator,
    io: std.Io,
    agent_dir: []const u8,
    state_path: []const u8,
    current_version: []const u8,
) void {
    std.Io.Dir.cwd().createDirPath(io, agent_dir) catch return;
    const line = std.fmt.allocPrint(allocator, "{s}\n", .{current_version}) catch return;
    defer allocator.free(line);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = state_path, .data = line }) catch {};
}

test "changelog trimForDisplay strips Verification section" {
    const sample = "# Zpi v0.4.3\n\n## Highlights\n\n- Fixed stuff\n\n## Verification\n\n- zig build test\n";
    try std.testing.expectEqualStrings("# Zpi v0.4.3\n\n## Highlights\n\n- Fixed stuff", trimForDisplay(sample));
}

test "checkUpgrade is silent on fresh dir, triggers on version bump and prior sessions" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const agent_dir = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer a.free(agent_dir);

    // 1. Fresh install: silent, writes version file.
    try std.testing.expect((try checkUpgrade(a, std.testing.io, agent_dir, "0.4.2")) == null);
    // 2. Same version launch: silent.
    try std.testing.expect((try checkUpgrade(a, std.testing.io, agent_dir, "0.4.2")) == null);
    // 3. Upgraded to 0.4.3: returns previous version "0.4.2".
    const prev = (try checkUpgrade(a, std.testing.io, agent_dir, "0.4.3")).?;
    defer a.free(prev);
    try std.testing.expectEqualStrings("0.4.2", prev);
    // 4. Subsequent 0.4.3 launch: silent.
    try std.testing.expect((try checkUpgrade(a, std.testing.io, agent_dir, "0.4.3")) == null);

    // 5. Legacy upgrade (no last-seen-version yet, but sessions/*.jsonl exists): triggers once.
    const legacy_dir = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "legacy-agent" });
    defer a.free(legacy_dir);
    try tmp.dir.createDirPath(std.testing.io, "legacy-agent/sessions");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "legacy-agent/sessions/s1.jsonl", .data = "{}\n" });
    const legacy_prev = (try checkUpgrade(a, std.testing.io, legacy_dir, "0.4.3")).?;
    defer a.free(legacy_prev);
    try std.testing.expectEqualStrings("previous", legacy_prev);
    try std.testing.expect((try checkUpgrade(a, std.testing.io, legacy_dir, "0.4.3")) == null);
}
