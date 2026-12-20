//! Cross-platform environment variable helpers for home, temp, and PATH.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.target.os.tag == .windows;

pub const path_list_delimiter: u8 = if (windows) ';' else ':';

/// Return the user's home directory from `env`.
/// Checks `HOME` first (POSIX standard and Git Bash / test overrides on Windows),
/// then falls back to `USERPROFILE` on Windows.
pub fn homeDir(env: *const std.process.Environ.Map) ?[]const u8 {
    return homeDirFor(windows, env);
}

fn homeDirFor(comptime is_windows: bool, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("HOME")) |home| {
        if (home.len > 0) return home;
    }
    if (comptime is_windows) {
        if (env.get("USERPROFILE")) |profile| {
            if (profile.len > 0) return profile;
        }
    }
    return null;
}

/// Return an owned copy of the user's home directory, including the Windows
/// `HOMEDRIVE` + `HOMEPATH` fallback when neither `HOME` nor `USERPROFILE` is set.
pub fn homeDirAlloc(a: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    return homeDirAllocFor(windows, a, env);
}

fn homeDirAllocFor(comptime is_windows: bool, a: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (homeDirFor(is_windows, env)) |h| return try a.dupe(u8, h);
    if (comptime is_windows) {
        if (env.get("HOMEDRIVE")) |drive| {
            if (env.get("HOMEPATH")) |path| {
                if (drive.len > 0 and path.len > 0) {
                    return try std.fmt.allocPrint(a, "{s}{s}", .{ drive, path });
                }
            }
        }
    }
    return null;
}

/// Default temporary directory when environment variables are absent.
pub fn defaultTempDir() []const u8 {
    return if (comptime windows) "C:\\Windows\\Temp" else "/tmp";
}

/// Return the active temporary directory from `env`.
/// Checks `TMPDIR`, then `TEMP` and `TMP` on Windows, falling back to `defaultTempDir()`.
pub fn tempDir(env: *const std.process.Environ.Map) []const u8 {
    return tempDirFor(windows, env);
}

fn tempDirFor(comptime is_windows: bool, env: *const std.process.Environ.Map) []const u8 {
    if (env.get("TMPDIR")) |t| {
        if (t.len > 0) return t;
    }
    if (comptime is_windows) {
        if (env.get("TEMP")) |t| {
            if (t.len > 0) return t;
        }
        if (env.get("TMP")) |t| {
            if (t.len > 0) return t;
        }
        return "C:\\Windows\\Temp";
    }
    return "/tmp";
}

/// Optional temporary directory from `env` without synthesizing a default fallback.
pub fn tempDirOverride(env: *const std.process.Environ.Map) ?[]const u8 {
    return tempDirOverrideFor(windows, env);
}

fn tempDirOverrideFor(comptime is_windows: bool, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("TMPDIR")) |t| {
        if (t.len > 0) return t;
    }
    if (comptime is_windows) {
        if (env.get("TEMP")) |t| {
            if (t.len > 0) return t;
        }
        if (env.get("TMP")) |t| {
            if (t.len > 0) return t;
        }
    }
    return null;
}

test "homeDir and tempDir resolve POSIX and Windows variables cleanly" {
    const a = std.testing.allocator;
    var map = std.process.Environ.Map.init(a);
    defer map.deinit();

    // Empty env
    try std.testing.expect(homeDirFor(false, &map) == null);
    try std.testing.expect(homeDirFor(true, &map) == null);
    try std.testing.expectEqualStrings("/tmp", tempDirFor(false, &map));
    try std.testing.expectEqualStrings("C:\\Windows\\Temp", tempDirFor(true, &map));
    try std.testing.expect(tempDirOverrideFor(true, &map) == null);

    // Windows USERPROFILE + TEMP + HOMEDRIVE/HOMEPATH
    try map.put("HOMEDRIVE", "C:");
    try map.put("HOMEPATH", "\\Users\\alice");
    const combined = (try homeDirAllocFor(true, a, &map)).?;
    defer a.free(combined);
    try std.testing.expectEqualStrings("C:\\Users\\alice", combined);

    try map.put("USERPROFILE", "C:\\Users\\bob");
    try map.put("TMP", "C:\\Temp\\tmp");
    try std.testing.expectEqualStrings("C:\\Users\\bob", homeDirFor(true, &map).?);
    try std.testing.expect(homeDirFor(false, &map) == null);
    try std.testing.expectEqualStrings("C:\\Temp\\tmp", tempDirFor(true, &map));

    try map.put("TEMP", "C:\\Users\\bob\\AppData\\Local\\Temp");
    try std.testing.expectEqualStrings("C:\\Users\\bob\\AppData\\Local\\Temp", tempDirFor(true, &map));

    // HOME and TMPDIR take precedence on both platforms (Git Bash / test overrides)
    try map.put("HOME", "/home/carol");
    try map.put("TMPDIR", "/var/tmp");
    try std.testing.expectEqualStrings("/home/carol", homeDirFor(false, &map).?);
    try std.testing.expectEqualStrings("/home/carol", homeDirFor(true, &map).?);
    try std.testing.expectEqualStrings("/var/tmp", tempDirFor(false, &map));
    try std.testing.expectEqualStrings("/var/tmp", tempDirFor(true, &map));
}
