//! Command strings and executable argv are separate APIs. Only shell tools,
//! hooks and interactive commands pass through this builder.
const std = @import("std");
const builtin = @import("builtin");
const is_windows = builtin.target.os.tag == .windows;

pub const Preference = enum {
    auto,
    pwsh,
    git_bash,

    pub fn parse(raw: []const u8) ?Preference {
        if (std.ascii.eqlIgnoreCase(raw, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(raw, "pwsh") or std.ascii.eqlIgnoreCase(raw, "pwsh7") or std.ascii.eqlIgnoreCase(raw, "powershell7")) return .pwsh;
        if (std.ascii.eqlIgnoreCase(raw, "git-bash") or std.ascii.eqlIgnoreCase(raw, "git_bash") or std.ascii.eqlIgnoreCase(raw, "bash")) return .git_bash;
        return null;
    }

    pub fn name(self: Preference) []const u8 {
        return switch (self) {
            .auto => "auto",
            .pwsh => "pwsh",
            .git_bash => "git-bash",
        };
    }
};

pub const Dialect = enum {
    posix,
    pwsh7,
    git_bash,

    pub fn label(self: Dialect) []const u8 {
        return switch (self) {
            .posix => "sh",
            .pwsh7 => "pwsh 7",
            .git_bash => "git-bash",
        };
    }
};

pub const Shell = union(enum) {
    posix,
    pwsh7: []const u8,
    git_bash: []const u8,

    pub fn dialect(self: Shell) Dialect {
        return switch (self) {
            .posix => .posix,
            .pwsh7 => .pwsh7,
            .git_bash => .git_bash,
        };
    }

    /// Return the active native shell for this process (cached after first
    /// discovery on Windows; POSIX always returns `.posix`).
    pub fn native() !Shell {
        if (comptime !is_windows) return .posix;
        return resolveCachedWindows();
    }

    /// Configure the process-wide shell preference on Windows (`auto`, `pwsh`,
    /// or `git-bash`) and verify that the selected shell is available.
    pub fn configure(pref: Preference) !Shell {
        if (comptime !is_windows) {
            if (pref == .pwsh) return error.ShellNotConfigured;
            return .posix;
        }
        return configureWindows(pref);
    }

    /// Return a POSIX-compatible `sh`/`bash` executable path if available
    /// (`/bin/sh` on POSIX, or Git Bash on Windows), or `null` when unavailable.
    pub fn findPosixShellAlloc(a: std.mem.Allocator) !?[]u8 {
        if (comptime !is_windows) return try a.dupe(u8, "/bin/sh");
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (findGitBashPath(&buf)) |path| return try a.dupe(u8, path);
        return null;
    }

    /// label is null for an interactive command with inherited streams.
    /// Otherwise stdout and stderr are merged without interpolating user input.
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
                const script: []const u8 = if (label != null)
                    try buildPwshCapturedScript(a, text)
                else
                    text;
                defer if (label != null) a.free(script);

                const utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, script);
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

/// Build a PowerShell 7 wrapper that enforces UTF-8 pipe I/O, executes the
/// Base64-decoded user script without syntax interference, merges all output
/// streams (including native stderr) to stdout, and preserves exit codes.
fn buildPwshCapturedScript(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const b64_len = std.base64.standard.Encoder.calcSize(text.len);
    const b64 = try a.alloc(u8, b64_len);
    defer a.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, text);
    return std.fmt.allocPrint(
        a,
        "[Console]::InputEncoding=[Console]::OutputEncoding=$OutputEncoding=[System.Text.UTF8Encoding]::new($false);" ++
            "$global:LASTEXITCODE=0;" ++
            "try{{&([scriptblock]::Create([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('{s}'))))*>&1|ForEach-Object{{if($_ -is [System.Management.Automation.ErrorRecord]){{$_.ToString()}}else{{$_}}}}}}catch{{Write-Output $_;exit 1}};" ++
            "if($LASTEXITCODE -ne 0){{exit $LASTEXITCODE}};" ++
            "if(-not $?){{exit 1}}",
        .{b64},
    );
}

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

// ---------------------------------------------------------------------------
// Windows shell discovery & process-wide cache
// ---------------------------------------------------------------------------

const WinCacheState = enum(u8) { uninitialized, pwsh7, git_bash, unavailable };

var win_lock: std.atomic.Value(bool) = .init(false);
var win_state: WinCacheState = .uninitialized;
var win_pref: Preference = .auto;
var win_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var win_path_len: usize = 0;

fn lockCache() void {
    while (win_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockCache() void {
    win_lock.store(false, .release);
}

fn resolveCachedWindows() !Shell {
    lockCache();
    defer unlockCache();
    if (win_state == .uninitialized) {
        discoverWindowsLocked(win_pref);
    }
    return switch (win_state) {
        .pwsh7 => .{ .pwsh7 = win_path_buf[0..win_path_len] },
        .git_bash => .{ .git_bash = win_path_buf[0..win_path_len] },
        .unavailable, .uninitialized => error.ShellNotConfigured,
    };
}

fn configureWindows(pref: Preference) !Shell {
    lockCache();
    defer unlockCache();
    win_pref = pref;
    discoverWindowsLocked(pref);
    return switch (win_state) {
        .pwsh7 => .{ .pwsh7 = win_path_buf[0..win_path_len] },
        .git_bash => .{ .git_bash = win_path_buf[0..win_path_len] },
        .unavailable, .uninitialized => error.ShellNotConfigured,
    };
}

extern "kernel32" fn SearchPathW(?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, u32, [*]u16, ?*?[*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;

const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x0000_0010;

fn winFileExists(path: []const u8) bool {
    var wbuf: [1024]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, path) catch return false;
    if (wlen >= wbuf.len) return false;
    wbuf[wlen] = 0;
    const attrs = GetFileAttributesW(@ptrCast(wbuf[0..wlen :0].ptr));
    return attrs != INVALID_FILE_ATTRIBUTES and (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

fn winSearchPath(name_utf8: []const u8, out_buf: []u8) ?[]const u8 {
    var wname: [128]u16 = undefined;
    const wname_len = std.unicode.utf8ToUtf16Le(&wname, name_utf8) catch return null;
    if (wname_len >= wname.len) return null;
    wname[wname_len] = 0;

    var wout: [1024]u16 = undefined;
    const got = SearchPathW(null, @ptrCast(wname[0..wname_len :0].ptr), null, wout.len, &wout, null);
    if (got == 0 or got >= wout.len) return null;
    const utf8_len = std.unicode.utf16LeToUtf8(out_buf, wout[0..got]) catch return null;
    return out_buf[0..utf8_len];
}

pub fn isWslBashPath(path: []const u8) bool {
    return containsIgnoreCase(path, "\\windows\\system32\\bash.exe") or
        containsIgnoreCase(path, "\\windows\\syswow64\\bash.exe") or
        containsIgnoreCase(path, "\\windowsapps\\bash.exe");
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn storeWinShell(kind: WinCacheState, path: []const u8) bool {
    if (path.len == 0 or path.len > win_path_buf.len) return false;
    @memcpy(win_path_buf[0..path.len], path);
    win_path_len = path.len;
    win_state = kind;
    return true;
}

fn findPwsh7Locked() bool {
    var tmp: [std.fs.max_path_bytes]u8 = undefined;
    if (winSearchPath("pwsh.exe", &tmp)) |found| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basenameWindows(found), "pwsh.exe") and winFileExists(found)) {
            return storeWinShell(.pwsh7, found);
        }
    }
    const candidates = [_][]const u8{
        "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
        "C:\\Program Files\\PowerShell\\7-preview\\pwsh.exe",
    };
    for (candidates) |cand| {
        if (winFileExists(cand)) return storeWinShell(.pwsh7, cand);
    }
    return false;
}

fn findGitBashPath(out_buf: []u8) ?[]const u8 {
    var tmp: [std.fs.max_path_bytes]u8 = undefined;
    // 1. Derive Git root from git.exe on PATH (handles custom drives like D:\Git\bin\git.exe).
    if (winSearchPath("git.exe", &tmp)) |git_exe| {
        if (std.fs.path.dirname(git_exe)) |bin_or_cmd| {
            if (std.fmt.bufPrint(out_buf, "{s}\\bash.exe", .{bin_or_cmd})) |direct| {
                if (!isWslBashPath(direct) and winFileExists(direct)) return direct;
            } else |_| {}
            if (std.fs.path.dirname(bin_or_cmd)) |git_root| {
                const rels = [_][]const u8{ "bin\\bash.exe", "usr\\bin\\bash.exe" };
                for (rels) |rel| {
                    if (std.fmt.bufPrint(out_buf, "{s}\\{s}", .{ git_root, rel })) |cand| {
                        if (!isWslBashPath(cand) and winFileExists(cand)) return cand;
                    } else |_| {}
                }
            }
        }
    }
    // 2. Standard Git for Windows installation paths.
    const candidates = [_][]const u8{
        "C:\\Program Files\\Git\\bin\\bash.exe",
        "C:\\Program Files\\Git\\usr\\bin\\bash.exe",
        "C:\\Program Files (x86)\\Git\\bin\\bash.exe",
    };
    for (candidates) |cand| {
        if (winFileExists(cand) and cand.len <= out_buf.len) {
            @memcpy(out_buf[0..cand.len], cand);
            return out_buf[0..cand.len];
        }
    }
    // 3. bash.exe on PATH, explicitly excluding WSL's System32\bash.exe launcher.
    if (winSearchPath("bash.exe", out_buf)) |found| {
        if (!isWslBashPath(found) and winFileExists(found)) {
            return found;
        }
    }
    return null;
}

fn findGitBashLocked() bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (findGitBashPath(&buf)) |found| return storeWinShell(.git_bash, found);
    return false;
}

fn discoverWindowsLocked(pref: Preference) void {
    win_state = .unavailable;
    win_path_len = 0;
    switch (pref) {
        .auto => {
            if (findPwsh7Locked()) return;
            _ = findGitBashLocked();
        },
        .pwsh => {
            _ = findPwsh7Locked();
        },
        .git_bash => {
            _ = findGitBashLocked();
        },
    }
}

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
    const interactive = try shell.command(a, "A中", null);
    defer interactive.deinit(a);
    try std.testing.expectEqual(@as(usize, 5), interactive.len);
    try std.testing.expectEqualStrings("QQAtTg==", interactive.argv()[4]);

    const captured = try shell.command(a, "A中", "zpi-bash");
    defer captured.deinit(a);
    try std.testing.expectEqualStrings("-NonInteractive", captured.argv()[3]);
    try std.testing.expect(captured.argv()[5].len > 0);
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
    try std.testing.expect(isWslBashPath("C:\\Windows\\System32\\bash.exe"));
    try std.testing.expect(!isWslBashPath(path));
}

test "Windows shell discovery finds pwsh7 and git-bash and preserves UTF-8 and exit codes" {
    if (comptime !is_windows) return;
    const a = std.testing.allocator;
    const io = std.testing.io;

    // Auto mode finds pwsh7 on this Windows host.
    const auto_sh = try Shell.configure(.auto);
    try std.testing.expect(auto_sh == .pwsh7);

    // Execute real pwsh7 command verifying UTF-8/CJK output + stderr merge + non-zero exit code.
    const utf8_cmd = try auto_sh.command(a, "Write-Output 'hello-中文'; cmd /c \"echo err-line 1>&2\"; exit 42", "zpi-test");
    defer utf8_cmd.deinit(a);
    const res = try std.process.run(a, io, .{ .argv = utf8_cmd.argv() });
    defer {
        a.free(res.stdout);
        a.free(res.stderr);
    }
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 42 }, res.term);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "hello-中文") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "err-line") != null);

    // Also verify git-bash discovery works when Git is installed (and restore auto afterwards).
    defer _ = Shell.configure(.auto) catch {};
    if (Shell.configure(.git_bash)) |gb| {
        try std.testing.expect(gb == .git_bash);
        try std.testing.expect(!isWslBashPath(gb.git_bash));
        const gb_cmd = try gb.command(a, "printf 'gb-中文'; echo gb-err >&2; exit 7", "zpi-test");
        defer gb_cmd.deinit(a);
        const gb_res = try std.process.run(a, io, .{ .argv = gb_cmd.argv() });
        defer {
            a.free(gb_res.stdout);
            a.free(gb_res.stderr);
        }
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, gb_res.term);
        try std.testing.expect(std.mem.indexOf(u8, gb_res.stdout, "gb-中文") != null);
        try std.testing.expect(std.mem.indexOf(u8, gb_res.stdout, "gb-err") != null);
    } else |_| {}
}
