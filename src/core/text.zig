//! Zero-dependency, WASM-safe UTF-8 and ASCII text utilities shared across
//! core, tools, security, platform, and TUI modules.
const std = @import("std");

pub const Utf8Step = struct {
    cp: u21,
    len: usize,
    valid: bool,
};

/// Decode one UTF-8 scalar from the start of a non-empty slice without ever
/// triggering `std.unicode.utf8Decode` assertions on truncated or invalid bytes.
pub fn decodeUtf8Step(text: []const u8) Utf8Step {
    const seq_len = std.unicode.utf8ByteSequenceLength(text[0]) catch return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    if (seq_len > text.len) return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    const cp = std.unicode.utf8Decode(text[0..seq_len]) catch return .{ .cp = 0xFFFD, .len = 1, .valid = false };
    return .{ .cp = cp, .len = seq_len, .valid = true };
}

/// Return the longest prefix of `text` whose byte length is `<= max_bytes`
/// without splitting a valid multi-byte UTF-8 sequence.
pub fn utf8PrefixMaxBytes(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var i: usize = 0;
    while (i < text.len) {
        const step = decodeUtf8Step(text[i..]);
        if (i + step.len > max_bytes) break;
        i += step.len;
    }
    return text[0..i];
}

/// Return the longest suffix of `text` whose byte length is `<= max_bytes`
/// starting on a UTF-8 codepoint boundary.
pub fn utf8SuffixMaxBytes(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var start = text.len - max_bytes;
    while (start < text.len and (text[start] & 0xc0) == 0x80) : (start += 1) {}
    return text[start..];
}

/// Replace invalid UTF-8 bytes and embedded NULs with U+FFFD, preserving valid UTF-8.
pub fn sanitizeUtf8Lossy(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(raw) and std.mem.indexOfScalar(u8, raw, 0) == null) {
        return allocator.dupe(u8, raw);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == 0) {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        const step = decodeUtf8Step(raw[i..]);
        if (!step.valid) {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        try out.appendSlice(allocator, raw[i .. i + step.len]);
        i += step.len;
    }
    return out.toOwnedSlice(allocator);
}

/// Find the first index of `needle` inside `haystack` using ASCII case-insensitive comparison.
pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// Return true when `haystack` contains `needle` (ASCII case-insensitive).
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCase(haystack, needle) != null;
}

/// Return true when `haystack` ends with `suffix` (ASCII case-insensitive).
pub fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

test "text helpers handle truncated UTF-8, lossy sanitization, and ASCII matching" {
    const a = std.testing.allocator;
    const cjk = "实验A：全部完成后观察抽屉是否自动收起";
    const pref = utf8PrefixMaxBytes(cjk, 36);
    try std.testing.expect(pref.len <= 36);
    try std.testing.expect(std.unicode.utf8ValidateSlice(pref));

    const suf = utf8SuffixMaxBytes(cjk, 10);
    try std.testing.expect(suf.len <= 10);
    try std.testing.expect(std.unicode.utf8ValidateSlice(suf));

    const dirty = "ok\x00\xe5\xb1tail";
    const clean = try sanitizeUtf8Lossy(a, dirty);
    defer a.free(clean);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
    try std.testing.expect(std.mem.indexOfScalar(u8, clean, 0) == null);

    try std.testing.expectEqual(@as(?usize, 3), indexOfIgnoreCase("C:\\Windows\\Temp", "windows"));
    try std.testing.expect(containsIgnoreCase("Transfer-Encoding", "encoding"));
    try std.testing.expect(endsWithIgnoreCase("Host.LOCAL", ".local"));
}
