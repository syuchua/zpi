//! Persistent user approval rules (`<agent-dir>/approval-rules.json`, mode 0600)
//! extracted from `harness.zig` to keep security rule I/O isolated and unit-testable.
const std = @import("std");
const zpi = @import("zpi");

pub fn userApprovalRulesPath(a: std.mem.Allocator, host_cwd: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0 and std.mem.indexOfScalar(u8, dir, 0) == null and std.unicode.utf8ValidateSlice(dir)) {
            const resolved = try std.fs.path.resolveAlloc(a, &.{ host_cwd, dir });
            defer a.free(resolved);
            return try std.fs.path.join(a, &.{ resolved, "approval-rules.json" });
        }
    }
    const home = env.get("HOME") orelse return null;
    return try std.fs.path.join(a, &.{ home, ".zpi", "agent", "approval-rules.json" });
}

pub fn loadUserApprovalRules(a: std.mem.Allocator, io: std.Io, host_cwd: []const u8, env: *const std.process.Environ.Map) ![]zpi.security.Grant {
    const path = (try userApprovalRulesPath(a, host_cwd, env)) orelse return &.{};
    defer a.free(path);
    const fd = std.posix.openat(std.Io.Dir.cwd().handle, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return &.{};
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = file.stat(io) catch return &.{};
    if (!zpi.audit.isPrivateFile(file, stat) or stat.size > zpi.security.max_policy_bytes) return &.{};
    const bytes = try a.alloc(u8, @intCast(stat.size));
    defer a.free(bytes);
    if ((file.readPositionalAll(io, bytes, 0) catch return &.{}) != bytes.len) return &.{};
    return zpi.security.parsePolicy(a, bytes) catch &.{};
}

pub fn saveUserApprovalRule(
    gpa: std.mem.Allocator,
    io: std.Io,
    host_cwd: []const u8,
    env: *const std.process.Environ.Map,
    new_grant: zpi.security.Grant,
) !void {
    const path = (try userApprovalRulesPath(gpa, host_cwd, env)) orelse return;
    defer gpa.free(path);
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
    var existing: std.ArrayList(zpi.security.Grant) = .empty;
    defer existing.deinit(gpa);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    if (loadUserApprovalRules(scratch.allocator(), io, host_cwd, env)) |prev| {
        for (prev) |g| try existing.append(gpa, g);
    } else |_| {}
    var dup = false;
    for (existing.items) |g| {
        if (g.capability == new_grant.capability and g.effect == new_grant.effect and g.target_kind == new_grant.target_kind and g.target_match == new_grant.target_match) {
            if (g.target_value == null and new_grant.target_value == null) {
                dup = true;
                break;
            }
            if (g.target_value != null and new_grant.target_value != null and std.mem.eql(u8, g.target_value.?, new_grant.target_value.?)) {
                dup = true;
                break;
            }
        }
    }
    if (!dup and existing.items.len < 256) try existing.append(gpa, new_grant);
    const json_bytes = try zpi.security.serializePolicy(gpa, existing.items);
    defer gpa.free(json_bytes);
    const fd = try std.posix.openat(std.Io.Dir.cwd().handle, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    file.setPermissions(io, .fromMode(0o600)) catch {};
    try file.writeStreamingAll(io, json_bytes);
}
