//! Read a bounded desktop clipboard image without writing a temporary file.
const std = @import("std");
const Image = @import("model").Image;

/// Caller owns the returned image bytes. The clipboard helpers get only the
/// display/session environment they need, not the provider credentials.
pub fn paste(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, max_bytes: usize) !Image {
    const limit = @min(max_bytes, Image.max_message_bytes);
    var child_env = std.process.Environ.Map.init(a);
    defer child_env.deinit();
    for ([_][]const u8{ "HOME", "LANG", "LC_ALL", "DISPLAY", "XAUTHORITY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XDG_RUNTIME_DIR" }) |key| {
        if (env.get(key)) |value| try child_env.put(key, value);
    }
    const bytes = switch (@import("builtin").target.os.tag) {
        .macos => try readMac(io, a, &child_env, limit),
        .linux => try readLinux(io, a, env, &child_env, limit),
        .windows => try readWindows(io, a, env, limit),
        else => return error.ClipboardImageUnsupportedPlatform,
    };
    errdefer a.free(bytes);
    return .{ .bytes = bytes, .mime_type = Image.detectMime(bytes) orelse return error.ClipboardDoesNotContainSupportedImage };
}

fn runWithTimeout(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, limit: usize, timeout_ms: i64) ![]u8 {
    const result = std.process.run(a, io, .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(limit),
        .stderr_limit = .limited(4096),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake }) },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.ClipboardImageUnavailable,
        error.StreamTooLong => return error.ClipboardImageTooLarge,
        error.Timeout => return error.ClipboardImageTimeout,
        else => return err,
    };
    errdefer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) return error.ClipboardImageCommandFailed;
    if (result.stdout.len > limit) return error.ClipboardImageTooLarge;
    return result.stdout;
}

fn run(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, limit: usize) ![]u8 {
    return runWithTimeout(a, io, env, argv, limit, 1500);
}

fn containsType(types: []const u8, mime: []const u8) bool {
    var rows = std.mem.tokenizeAny(u8, types, "\r\n \t");
    while (rows.next()) |row| if (std.mem.eql(u8, row, mime)) return true;
    return false;
}

const preferred_mimes = [_][]const u8{ "image/png", "image/jpeg", "image/webp", "image/gif" };

fn readLinux(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, child_env: *const std.process.Environ.Map, limit: usize) ![]u8 {
    const wayland_display = env.get("WAYLAND_DISPLAY");
    const session_type = env.get("XDG_SESSION_TYPE");
    const display = env.get("DISPLAY");
    const wayland = (if (wayland_display) |value| value.len > 0 else false) or
        (if (session_type) |value| std.mem.eql(u8, value, "wayland") else false);
    const x11 = if (display) |value| value.len > 0 else false;
    if (wayland) {
        const types = run(a, io, child_env, &.{ "wl-paste", "--list-types" }, 4096) catch |err| switch (err) {
            error.ClipboardImageUnavailable, error.ClipboardImageCommandFailed => if (x11) null else return err,
            else => return err,
        };
        if (types) |offered| {
            defer a.free(offered);
            for (preferred_mimes) |mime| if (containsType(offered, mime)) {
                return run(a, io, child_env, &.{ "wl-paste", "--type", mime, "--no-newline" }, limit);
            };
        }
    }
    if (x11) {
        const targets = try run(a, io, child_env, &.{ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" }, 4096);
        defer a.free(targets);
        for (preferred_mimes) |mime| if (containsType(targets, mime)) {
            return run(a, io, child_env, &.{ "xclip", "-selection", "clipboard", "-t", mime, "-o" }, limit);
        };
    }
    if (!wayland and !x11) return error.ClipboardImageUnavailable;
    return error.ClipboardDoesNotContainSupportedImage;
}

fn readWindows(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, limit: usize) ![]u8 {
    // Use PowerShell STA with System.Windows.Forms to export clipboard bitmap
    // as bounded PNG base64 without writing a temporary file. Embed the byte
    // limit directly in the script so it never depends on env-var propagation.
    const script = try std.fmt.allocPrint(a,
        \\Add-Type -AssemblyName System.Windows.Forms;
        \\Add-Type -AssemblyName System.Drawing;
        \\$img = [System.Windows.Forms.Clipboard]::GetImage();
        \\if ($null -eq $img) {{ exit 0 }}
        \\if (($img.Width * $img.Height) -gt 16000000) {{ Write-Output 'too-large'; exit 0 }}
        \\$ms = New-Object System.IO.MemoryStream;
        \\$img.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png);
        \\$bytes = $ms.ToArray();
        \\if ($bytes.Length -gt {d}) {{ Write-Output 'too-large'; exit 0 }}
        \\[Convert]::ToBase64String($bytes)
    , .{limit});
    defer a.free(script);

    var child_env = std.process.Environ.Map.init(a);
    defer child_env.deinit();
    for ([_][]const u8{
        "SystemRoot", "WINDIR",       "PATH",         "Path",               "TEMP",    "TMP",     "USERPROFILE",
        "APPDATA",    "LOCALAPPDATA", "ProgramFiles", "CommonProgramFiles", "COMSPEC", "PATHEXT",
    }) |key| {
        if (env.get(key)) |value| try child_env.put(key, value);
    }

    const utf16 = try std.unicode.utf8ToUtf16LeAlloc(a, script);
    defer a.free(utf16);
    const raw_bytes = std.mem.sliceAsBytes(utf16);
    const enc = try a.alloc(u8, std.base64.standard.Encoder.calcSize(raw_bytes.len));
    defer a.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, raw_bytes);

    const max_out = @max(16, std.base64.standard.Encoder.calcSize(limit) + 4);
    const win_timeout_ms: i64 = 5000;
    const output = runWithTimeout(a, io, &child_env, &.{ "pwsh.exe", "-NoLogo", "-NoProfile", "-STA", "-NonInteractive", "-EncodedCommand", enc }, max_out, win_timeout_ms) catch |err| switch (err) {
        error.ClipboardImageUnavailable, error.ClipboardImageCommandFailed, error.ClipboardImageTimeout => try runWithTimeout(a, io, &child_env, &.{ "powershell.exe", "-NoLogo", "-NoProfile", "-STA", "-NonInteractive", "-EncodedCommand", enc }, max_out, win_timeout_ms),
        else => return err,
    };
    defer a.free(output);
    return decodeMacOutput(a, output, limit);
}

fn readMac(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, limit: usize) ![]u8 {
    // The AppleScript file API cannot open a /dev/stdout pipe. Return bounded
    // ASCII instead, using AppKit directly without shell or UI automation.
    const script =
        \\function run(args) {
        \\  ObjC.import('AppKit');
        \\  const board = $.NSPasteboard.generalPasteboard;
        \\  const limit = Number(args[0]);
        \\  for (const type of ['public.png', 'public.jpeg', 'org.webmproject.webp', 'com.compuserve.gif', 'public.tiff']) {
        \\    let data = board.dataForType(type);
        \\    if (data.isNil() || Number(data.length) === 0) continue;
        \\    if (Number(data.length) > limit) return 'too-large';
        \\    if (type === 'public.tiff') {
        \\      const bitmap = $.NSBitmapImageRep.imageRepWithData(data);
        \\      if (bitmap.isNil() || Number(bitmap.pixelsWide) * Number(bitmap.pixelsHigh) > 16000000) continue;
        \\      data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
        \\      if (data.isNil()) continue;
        \\      if (Number(data.length) > limit) return 'too-large';
        \\    }
        \\    return ObjC.unwrap(data.base64EncodedStringWithOptions(0));
        \\  }
        \\  return '';
        \\}
    ;
    var limit_buffer: [32]u8 = undefined;
    const limit_arg = try std.fmt.bufPrint(&limit_buffer, "{d}", .{limit});
    const output = try run(a, io, env, &.{ "/usr/bin/osascript", "-l", "JavaScript", "-e", script, limit_arg }, @max(16, std.base64.standard.Encoder.calcSize(limit) + 2));
    defer a.free(output);
    return decodeMacOutput(a, output, limit);
}

fn decodeMacOutput(a: std.mem.Allocator, output: []const u8, limit: usize) ![]u8 {
    const encoded = std.mem.trimEnd(u8, output, "\r\n");
    if (std.mem.eql(u8, encoded, "too-large")) return error.ClipboardImageTooLarge;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.ClipboardImageCommandFailed;
    if (size == 0) return error.ClipboardDoesNotContainSupportedImage;
    if (size > limit) return error.ClipboardImageTooLarge;
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    decoder.decode(bytes, encoded) catch return error.ClipboardImageCommandFailed;
    return bytes;
}

test "macOS clipboard output is bounded and decoded without a temporary file" {
    const a = std.testing.allocator;
    const bytes = try decodeMacOutput(a, "iVBORw0KGgpmaXh0dXJl\n", 15);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nfixture", bytes);
    try std.testing.expectError(error.ClipboardImageTooLarge, decodeMacOutput(a, "iVBORw0KGgpmaXh0dXJl\n", 14));
    try std.testing.expectError(error.ClipboardImageTooLarge, decodeMacOutput(a, "too-large\n", 15));
    try std.testing.expectError(error.ClipboardDoesNotContainSupportedImage, decodeMacOutput(a, "\n", 15));
}
