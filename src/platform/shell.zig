//! Command strings and executable argv are separate APIs. Only shell tools,
//! hooks and interactive commands pass through this builder.
const std = @import("std");

pub const Shell = union(enum) {
    posix,
    pwsh7: []const u8,
    git_bash: []const u8,

    pub fn native() !Shell {
        // Windows needs a verified executable path and process-tree support.
        if (@import("builtin").target.os.tag == .windows) return error.ShellNotConfigured;
        return .posix;
    }

    /// label is null for an interactive command with inherited streams.
    /// Otherwise the POSIX wrapper merges stderr without quoting user input.
    pub fn command(self: Shell, a: std.mem.Allocator, text: []const u8, label: ?[]const u8) !Command {
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidCommand;
        switch (self) {
            .posix, .git_bash => {
                const exe = if (self == .posix) "/bin/sh" else self.git_bash;
                if (label) |name| return if (self == .posix) .{
                    .args = .{ exe, "-c", "exec /bin/sh -c \"$1\" 2>&1", name, text, "" },
                    .len = 5,
                } else .{
                    .args = .{ exe, "-c", "exec \"$1\" -c \"$2\" 2>&1", name, exe, text },
                    .len = 6,
                };
                return .{ .args = .{ exe, "-c", text, "", "", "" }, .len = 3 };
            },
            .pwsh7 => |exe| {
                if (!std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(exe), "pwsh.exe")) return error.InvalidShell;
                const utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, text);
                defer a.free(utf16);
                const bytes = std.mem.sliceAsBytes(utf16);
                const encoder = std.base64.standard.Encoder;
                const len = encoder.calcSize(bytes.len);
                if (len + exe.len + 64 >= 32767) return error.CommandTooLong;
                const encoded = try a.alloc(u8, len);
                _ = encoder.encode(encoded, bytes);
                return .{
                    .args = if (label != null)
                        .{ exe, "-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded }
                    else
                        .{ exe, "-NoLogo", "-NoProfile", "-EncodedCommand", encoded, "" },
                    .len = if (label != null) 6 else 5,
                    .owned = encoded,
                };
            },
        }
    }
};

pub const Command = struct {
    args: [6][]const u8,
    len: usize,
    owned: ?[]u8 = null,

    pub fn argv(self: *const Command) []const []const u8 {
        return self.args[0..self.len];
    }

    pub fn deinit(self: Command, a: std.mem.Allocator) void {
        if (self.owned) |bytes| a.free(bytes);
    }
};

test "command strings remain separate from the POSIX wrapper" {
    const a = std.testing.allocator;
    const text = "printf '%s' \"$HOME\"";
    const cmd = try Shell.command(.posix, a, text, "zpi-hook");
    defer cmd.deinit(a);
    try std.testing.expectEqualStrings(text, cmd.argv()[cmd.len - 1]);
    try std.testing.expectEqualStrings("/bin/sh", cmd.argv()[0]);
    try std.testing.expectError(error.InvalidCommand, Shell.command(.posix, a, "a\x00b", null));
}

test "PowerShell accepts only pwsh and encodes Unicode as UTF-16LE" {
    const a = std.testing.allocator;
    const shell: Shell = .{ .pwsh7 = "C:\\Program Files\\PowerShell\\7\\pwsh.exe" };
    const cmd = try shell.command(a, "A中", "zpi-bash");
    defer cmd.deinit(a);
    try std.testing.expectEqualStrings("-NonInteractive", cmd.argv()[3]);
    try std.testing.expectEqualStrings("QQAtTg==", cmd.argv()[5]);
    try std.testing.expectError(error.InvalidShell, Shell.command(.{ .pwsh7 = "powershell.exe" }, a, "pwd", null));
}

test "Git Bash executable with spaces is one argument and never interpolated" {
    const a = std.testing.allocator;
    const path = "C:\\Program Files\\Git\\bin\\bash.exe";
    const shell: Shell = .{ .git_bash = path };
    const cmd = try shell.command(a, "echo 中文", "zpi-bg");
    defer cmd.deinit(a);
    try std.testing.expectEqualStrings(path, cmd.argv()[0]);
    try std.testing.expectEqualStrings(path, cmd.argv()[4]);
    try std.testing.expectEqualStrings("echo 中文", cmd.argv()[5]);
}
