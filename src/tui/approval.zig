//! Pure UTF-8 safety validation and line-wrapping helpers for TUI approval and
//! interactive question overlays, extracted from `tui.zig`.
const std = @import("std");

/// Validates that an approval target label is well-formed UTF-8 and contains no
/// C0/DEL/C1 control characters or Unicode BiDi override/isolate controls that
/// could spoof terminal display. Allows printable ASCII and Unicode (including CJK).
pub fn isSafeApprovalTarget(target: []const u8) bool {
    if (target.len > 4096) return false;
    if (!std.unicode.utf8ValidateSlice(target)) return false;
    const view = std.unicode.Utf8View.initUnchecked(target);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return false;
        if ((cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069)) return false;
    }
    return true;
}

/// Wraps UTF-8 text into byte-bounded slices without ever splitting a multi-byte
/// UTF-8 codepoint. Returns false if wrapping exceeds `max_lines`.
pub fn wrapUtf8Slices(
    allocator: std.mem.Allocator,
    out: *std.ArrayList([]const u8),
    text: []const u8,
    max_bytes_per_line: usize,
    max_lines: usize,
) !bool {
    if (max_bytes_per_line == 0 or max_lines == 0) return false;
    var offset: usize = 0;
    var added: usize = 0;
    while (offset < text.len) {
        if (added >= max_lines) return false;
        var end = @min(text.len, offset + max_bytes_per_line);
        while (end > offset and end < text.len and (text[end] & 0xc0) == 0x80) : (end -= 1) {}
        if (end == offset) {
            // Single UTF-8 codepoint wider than max_bytes_per_line: advance whole codepoint.
            end = offset + 1;
            while (end < text.len and (text[end] & 0xc0) == 0x80) : (end += 1) {}
        }
        try out.append(allocator, text[offset..end]);
        offset = end;
        added += 1;
    }
    return true;
}

test "isSafeApprovalTarget accepts CJK UTF-8 and rejects control/BiDi spoofing" {
    try std.testing.expect(isSafeApprovalTarget("git commit -m \"修复中文路径\""));
    try std.testing.expect(isSafeApprovalTarget("/Users/dev/项目/说明.md"));
    try std.testing.expect(!isSafeApprovalTarget("ok\x1b[31mred"));
    try std.testing.expect(!isSafeApprovalTarget("ok\x00nul"));
    try std.testing.expect(!isSafeApprovalTarget("ok\xc2\x9bcsi")); // C1 CSI U+009B
    try std.testing.expect(!isSafeApprovalTarget("ok\xe2\x80\xaebidi")); // RLO U+202E
}

test "wrapUtf8Slices never splits multi-byte Chinese characters" {
    const a = std.testing.allocator;
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    const sample = "中文路径测试文件";
    try std.testing.expect(try wrapUtf8Slices(a, &lines, sample, 7, 10));
    for (lines.items) |slice| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(slice));
        try std.testing.expect(slice.len <= 7);
    }
}
