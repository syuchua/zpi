//! Open the handle first, then let the caller validate type, size and identity
//! on that same handle. POSIX NONBLOCK prevents hanging on a substituted FIFO.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.target.os.tag == .windows;

pub const Access = enum { read, read_write, audit };

pub fn openNoFollow(io: std.Io, dir: std.Io.Dir, path: []const u8, access: Access) !std.Io.File {
    return open(io, dir, path, access, false);
}

/// Explicit user attachments may follow symlinks. Still avoid blocking on FIFOs.
pub fn openInput(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File {
    return open(io, dir, path, .read, true);
}

fn open(io: std.Io, dir: std.Io.Dir, path: []const u8, access: Access, comptime follow: bool) !std.Io.File {
    if (comptime windows) {
        if (access == .audit) return error.PrivateFilePermissionsUnavailable;
        return dir.openFile(io, path, .{
            .mode = if (access == .read) .read_only else .read_write,
            .follow_symlinks = follow,
        });
    }
    const handle = try std.posix.openat(dir.handle, path, .{
        .ACCMODE = if (access == .read) .RDONLY else .RDWR,
        .CREAT = access == .audit,
        .CLOEXEC = true,
        .NOFOLLOW = !follow,
        .NONBLOCK = true,
    }, if (access == .audit) 0o600 else 0);
    return .{ .handle = handle, .flags = .{ .nonblocking = true } };
}

/// A Windows file's read-only attribute cannot express owner-only access.
pub fn privatePermissions() !std.Io.File.Permissions {
    if (comptime windows) return error.PrivateFilePermissionsUnavailable;
    return .fromMode(0o600);
}

pub fn privateDirPermissions() !std.Io.File.Permissions {
    if (comptime windows) return error.PrivateFilePermissionsUnavailable;
    return .fromMode(0o700);
}

/// Candidate filter only. Windows execution policy and ACLs are enforced at launch.
pub fn executableCandidate(path: []const u8, stat: std.Io.File.Stat) bool {
    if (stat.kind != .file) return false;
    if (comptime windows) return std.ascii.endsWithIgnoreCase(path, ".exe");
    return stat.permissions.toMode() & 0o111 != 0;
}

pub fn isPrivateFile(file: std.Io.File, stat: std.Io.File.Stat) bool {
    if (comptime windows) return false; // No owner/DACL verifier yet.
    if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return false;
    if (comptime builtin.os.tag == .linux) {
        var metadata: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(file.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true }, &metadata);
        return rc == 0 and metadata.mask.UID and metadata.uid == std.os.linux.geteuid();
    }
    if (comptime builtin.os.tag == .macos or builtin.os.tag.isBSD()) {
        var metadata: std.c.Stat = undefined;
        return std.c.fstat(file.handle, &metadata) == 0 and metadata.uid == std.c.geteuid();
    }
    return false;
}

test "private files require owner-only access and audit opens do not truncate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (comptime windows) {
        try std.testing.expectError(error.PrivateFilePermissionsUnavailable, privatePermissions());
        try std.testing.expectError(error.PrivateFilePermissionsUnavailable, openNoFollow(io, tmp.dir, "log", .audit));
        return;
    }
    const log = try openNoFollow(io, tmp.dir, "log", .audit);
    defer log.close(io);
    try std.testing.expect(isPrivateFile(log, try log.stat(io)));
    try log.writePositionalAll(io, "record", 0);
    const reopened = try openNoFollow(io, tmp.dir, "log", .audit);
    defer reopened.close(io);
    try std.testing.expectEqual(6, try reopened.length(io));
    try log.setPermissions(io, .fromMode(0o644));
    try std.testing.expect(!isPrivateFile(log, try log.stat(io)));
}

pub fn installedPermissions(executable: bool) std.Io.File.Permissions {
    if (comptime windows) return .default_file;
    return .fromMode(if (executable) 0o755 else 0o644);
}
