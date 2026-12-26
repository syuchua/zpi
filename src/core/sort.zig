const std = @import("std");

/// Type-erased comparator for sorting opaque element pointers.
const LessFn = *const fn (*const anyopaque, *const anyopaque) bool;

/// Sorts `items` in-place in guaranteed O(n log n) time and O(1) extra space
/// using a single non-generic heapsort implementation shared across all types.
pub fn slice(comptime T: type, items: []T, comptime lessThan: fn (T, T) bool) void {
    if (items.len < 2 or @sizeOf(T) == 0) return;
    const Adapter = struct {
        fn less(a: *const anyopaque, b: *const anyopaque) bool {
            const lhs: *const T = @ptrCast(@alignCast(a));
            const rhs: *const T = @ptrCast(@alignCast(b));
            return lessThan(lhs.*, rhs.*);
        }
    };
    heapsortBytes(@ptrCast(items.ptr), items.len, @sizeOf(T), Adapter.less);
}

fn swapBytes(a: [*]u8, b: [*]u8, size: usize) void {
    if (a == b) return;
    var tmp: [64]u8 = undefined;
    var offset: usize = 0;
    while (offset < size) {
        const chunk = @min(size - offset, tmp.len);
        @memcpy(tmp[0..chunk], a[offset .. offset + chunk]);
        @memcpy(a[offset .. offset + chunk], b[offset .. offset + chunk]);
        @memcpy(b[offset .. offset + chunk], tmp[0..chunk]);
        offset += chunk;
    }
}

fn siftDown(base: [*]u8, start: usize, end: usize, elem_size: usize, less: LessFn) void {
    var root = start;
    while (true) {
        const left = root * 2 + 1;
        if (left >= end) break;
        var swap_idx = root;
        if (less(base + swap_idx * elem_size, base + left * elem_size)) {
            swap_idx = left;
        }
        const right = left + 1;
        if (right < end and less(base + swap_idx * elem_size, base + right * elem_size)) {
            swap_idx = right;
        }
        if (swap_idx == root) break;
        swapBytes(base + root * elem_size, base + swap_idx * elem_size, elem_size);
        root = swap_idx;
    }
}

fn heapsortBytes(base: [*]u8, len: usize, elem_size: usize, less: LessFn) void {
    var i: usize = len / 2;
    while (i > 0) {
        i -= 1;
        siftDown(base, i, len, elem_size, less);
    }
    var end: usize = len;
    while (end > 1) {
        end -= 1;
        swapBytes(base, base + end * elem_size, elem_size);
        siftDown(base, 0, end, elem_size, less);
    }
}

test "slice sorts integers, duplicates, and large arrays" {
    var empty: [0]i32 = .{};
    slice(i32, &empty, struct {
        fn less(a: i32, b: i32) bool {
            return a < b;
        }
    }.less);

    var one = [_]i32{42};
    slice(i32, &one, struct {
        fn less(a: i32, b: i32) bool {
            return a < b;
        }
    }.less);
    try std.testing.expectEqual(@as(i32, 42), one[0]);

    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    var values: [512]i32 = undefined;
    for (&values) |*v| v.* = prng.random().intRangeAtMost(i32, -50, 50);
    slice(i32, &values, struct {
        fn less(a: i32, b: i32) bool {
            return a < b;
        }
    }.less);
    for (values[1..], values[0 .. values.len - 1]) |cur, prev| {
        try std.testing.expect(prev <= cur);
    }
}

test "slice handles structs larger than swap chunk" {
    const Big = struct {
        key: u32,
        pad: [96]u8 = undefined,
    };
    var items = [_]Big{
        .{ .key = 9, .pad = @splat(9) },
        .{ .key = 2, .pad = @splat(2) },
        .{ .key = 5, .pad = @splat(5) },
        .{ .key = 1, .pad = @splat(1) },
    };
    slice(Big, &items, struct {
        fn less(a: Big, b: Big) bool {
            return a.key < b.key;
        }
    }.less);
    const expected = [_]u32{ 1, 2, 5, 9 };
    for (items, expected) |item, exp| {
        try std.testing.expectEqual(exp, item.key);
        try std.testing.expectEqual(@as(u8, @intCast(exp)), item.pad[95]);
    }
}
