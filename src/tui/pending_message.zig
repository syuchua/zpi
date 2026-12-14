//! Pending messages and the identities of their last painted previews.
const std = @import("std");
const terminal = @import("terminal.zig");

pub const Kind = enum { steer, queued };
pub const Key = struct { kind: Kind, id: u64 };
pub const Preview = struct { key: Key, text: []const u8, number: usize = 1 };
pub const max_visible = 4;

pub const Frame = struct {
    top: usize = 0,
    keys: [max_visible]Key = undefined,
    len: usize = 0,

    pub fn keyAt(self: Frame, row: usize) ?Key {
        if (row < self.top) return null;
        const index = row - self.top;
        if (index >= self.len) return null;
        return self.keys[index];
    }
};

pub fn appendPreview(out: *std.ArrayList(u8), a: std.mem.Allocator, preview: Preview, width: usize) !void {
    var label: [48]u8 = undefined;
    const name = if (preview.key.kind == .steer) "steer" else "queued";
    const prefix = try std.fmt.bufPrint(&label, "[{s} {d}] ", .{ name, preview.number });
    const used = try terminal.appendClippedText(out, a, prefix, width);
    _ = try terminal.appendClippedText(out, a, preview.text, width - used);
}
