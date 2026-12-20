//! Open the handle first, then let the caller validate type, size and identity
//! on that same handle. POSIX NONBLOCK prevents hanging on a substituted FIFO.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.target.os.tag == .windows;
const win_sec = if (windows) @import("windows/security.zig") else struct {};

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
        const opened = if (access == .audit)
            try openOrCreateAuditWindows(io, dir, path)
        else
            try dir.openFile(io, path, .{
                .mode = if (access == .read) .read_only else .read_write,
                .follow_symlinks = follow,
            });
        if (!follow) {
            const st = opened.stat(io) catch |err| {
                opened.close(io);
                return err;
            };
            if (st.kind == .sym_link) {
                opened.close(io);
                return error.SymLinkLoop;
            }
        }
        return opened;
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

fn openOrCreateAuditWindows(io: std.Io, dir: std.Io.Dir, path: []const u8) !std.Io.File {
    // Open existing without following symlinks or truncating.
    if (dir.openFile(io, path, .{ .mode = .read_write, .follow_symlinks = false })) |existing| {
        return existing;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    // Create exclusively with owner-only DACL; handle creation race cleanly.
    const created = dir.createFile(io, path, .{
        .read = true,
        .exclusive = true,
        .truncate = false,
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return dir.openFile(io, path, .{ .mode = .read_write, .follow_symlinks = false }),
        else => return err,
    };
    errdefer created.close(io);
    try restrictPrivate(created);
    return created;
}

/// Read all bytes from stdin up to `max_bytes`, handling overlapped Windows
/// stdin pipes (e.g. OpenSSH / ConPTY) safely.
pub fn readAllStdin(io: std.Io, a: std.mem.Allocator, max_bytes: usize) ![]u8 {
    if (comptime windows) {
        return win_sec.readAllHandle(std.Io.File.stdin().handle, a, max_bytes);
    }
    var input_buffer: [8192]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    return stdin_reader.interface.allocRemaining(a, .limited(max_bytes));
}

/// Acquire a non-blocking exclusive writer lock without blocking concurrent
/// read-only snapshots of committed bytes on Windows.
pub fn tryLockExclusive(io: std.Io, file: std.Io.File) !bool {
    if (comptime windows) {
        return win_sec.tryLockSentinel(file.handle);
    }
    return file.tryLock(io, .exclusive);
}

/// Enforce owner-only DACL on an open Windows file handle.
/// No-op on POSIX where `privatePermissions()` applies mode 0600 at creation.
pub fn restrictPrivate(file: std.Io.File) !void {
    if (comptime windows) {
        try win_sec.restrictHandleToOwner(file.handle);
    }
}

/// Create a private directory with owner-only permissions/DACL.
pub fn createPrivateDir(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    if (comptime windows) {
        try dir.createDir(io, path, .default_dir);
        errdefer dir.deleteDir(io, path) catch {};
        var opened = try dir.openDir(io, path, .{});
        defer opened.close(io);
        try win_sec.restrictDirHandleToOwner(opened.handle);
        return;
    }
    try dir.createDir(io, path, .fromMode(0o700));
}

/// File creation permissions for private files. Callers on Windows MUST also
/// invoke `restrictPrivate(file)` on the created handle before publishing.
pub fn privatePermissions() !std.Io.File.Permissions {
    if (comptime windows) return .default_file;
    return .fromMode(0o600);
}

pub fn privateDirPermissions() !std.Io.File.Permissions {
    if (comptime windows) return .default_dir;
    return .fromMode(0o700);
}

/// Candidate filter only. Windows execution policy and ACLs are enforced at launch.
pub fn executableCandidate(path: []const u8, stat: std.Io.File.Stat) bool {
    if (stat.kind != .file) return false;
    if (comptime windows) return std.ascii.endsWithIgnoreCase(path, ".exe");
    return stat.permissions.toMode() & 0o111 != 0;
}

pub fn isPrivateFile(file: std.Io.File, stat: std.Io.File.Stat) bool {
    if (stat.kind != .file or stat.nlink != 1) return false;
    if (comptime windows) {
        return win_sec.isHandlePrivate(file.handle);
    }
    if (stat.permissions.toMode() & 0o077 != 0) return false;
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
    const log = try openNoFollow(io, tmp.dir, "log", .audit);
    defer log.close(io);
    try std.testing.expect(isPrivateFile(log, try log.stat(io)));
    try log.writePositionalAll(io, "record", 0);
    const reopened = try openNoFollow(io, tmp.dir, "log", .audit);
    defer reopened.close(io);
    try std.testing.expectEqual(6, try reopened.length(io));
    if (comptime windows) {
        try win_sec.grantWorldReadForTest(log.handle);
        try std.testing.expect(!isPrivateFile(log, try log.stat(io)));
    } else {
        try log.setPermissions(io, .fromMode(0o644));
        try std.testing.expect(!isPrivateFile(log, try log.stat(io)));
    }
}

test "createPrivateDir creates an owner-only directory and child files stay private" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createPrivateDir(io, tmp.dir, "priv-dir");
    var sub = try tmp.dir.openDir(io, "priv-dir", .{});
    defer sub.close(io);
    if (comptime windows) {
        try std.testing.expect(win_sec.isHandlePrivate(sub.handle));
    }
    try sub.writeFile(io, .{ .sub_path = "child.txt", .data = "ok" });
    if (comptime windows) {
        const f = try sub.openFile(io, "child.txt", .{});
        defer f.close(io);
        try std.testing.expect(isPrivateFile(f, try f.stat(io)));
    }
}

pub fn installedPermissions(executable: bool) std.Io.File.Permissions {
    if (comptime windows) return .default_file;
    return .fromMode(if (executable) 0o755 else 0o644);
}
