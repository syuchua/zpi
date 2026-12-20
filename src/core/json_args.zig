//! Unified JSON tool-argument integer parsers supporting both `.integer` and
//! `.number_string` (produced when parsing JSON with `.parse_numbers = false`).
const std = @import("std");

/// Parse a JSON integer value that may be `.integer` or `.number_string`.
pub fn parseInt64(val: std.json.Value) ?i64 {
    return switch (val) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// Parse an optional positive integer (`1..=max_val`) from a JSON object field.
pub fn positiveInt(args: std.json.Value, key: []const u8, fallback: usize, max_val: usize) !usize {
    const val = args.object.get(key) orelse return fallback;
    const n = parseInt64(val) orelse return error.ExpectedPositiveInteger;
    if (n <= 0 or n > max_val) return error.OutOfRange;
    return @intCast(n);
}

/// Parse an optional non-negative integer (`0..=max_val`) from a JSON object field.
pub fn nonnegativeInt(args: std.json.Value, key: []const u8, fallback: usize, max_val: usize) !usize {
    const val = args.object.get(key) orelse return fallback;
    const n = parseInt64(val) orelse return error.ExpectedNonnegativeInteger;
    if (n < 0 or n > max_val) return error.OutOfRange;
    return @intCast(n);
}

test "json_args parses both integer and number_string JSON values" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"timeout\":15,\"offset\":0,\"bad\":\"x\",\"big\":999}", .{ .parse_numbers = false });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 15), try positiveInt(parsed.value, "timeout", 30, 120));
    try std.testing.expectEqual(@as(usize, 30), try positiveInt(parsed.value, "missing", 30, 120));
    try std.testing.expectEqual(@as(usize, 0), try nonnegativeInt(parsed.value, "offset", 10, 100));
    try std.testing.expectError(error.ExpectedPositiveInteger, positiveInt(parsed.value, "bad", 30, 120));
    try std.testing.expectError(error.OutOfRange, positiveInt(parsed.value, "big", 30, 120));
}
