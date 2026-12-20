//! Clipboard image attachment markers and per-editor pasted image registry.
const std = @import("std");
const agent = @import("agent");
const root = @import("root.zig");
const EditorState = @import("editor.zig").EditorState;
const Submit = root.Submit;
const max_queued_followups = root.max_queued_followups;

pub const PromptInput = struct {
    text: []u8,
    is_bg_wakeup: bool = false,
};

pub const ImagePrompt = struct {
    text: []const u8,
    owned_text: ?[]u8 = null,
    attachments: [agent.model.Image.max_message_images]agent.model.Image = undefined,
    count: usize = 0,

    pub fn images(self: *const ImagePrompt) []const agent.model.Image {
        return self.attachments[0..self.count];
    }

    pub fn displayAlloc(self: *const ImagePrompt, allocator: std.mem.Allocator) ![]u8 {
        var display: std.ArrayList(u8) = .empty;
        defer display.deinit(allocator);
        try display.appendSlice(allocator, self.text);
        for (self.images()) |image| {
            if (display.items.len != 0) try display.append(allocator, '\n');
            try display.print(allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
        }
        return display.toOwnedSlice(allocator);
    }

    pub fn deinit(self: ImagePrompt, allocator: std.mem.Allocator) void {
        if (self.owned_text) |text| allocator.free(text);
    }
};

test "image-only and text-and-image prompts have a visible transcript label" {
    const a = std.testing.allocator;
    var attachments = PastedImages{};
    defer attachments.deinit(a);
    try attachments.entries.append(a, .{
        .id = .{ 0, 0, 0, 0, 0, 0, 0, 1 },
        .image = .{ .mime_type = "image/png", .bytes = try a.dupe(u8, "data") },
    });
    for ([_][2][]const u8{
        .{ "[Image 0000000000000001]", "[image image/png, 4 bytes]" },
        .{ "Describe it [Image 0000000000000001]", "Describe it\n[image image/png, 4 bytes]" },
    }) |fixture| {
        var prompt = try attachments.extract(a, fixture[0]);
        defer prompt.deinit(a);
        const display = try prompt.displayAlloc(a);
        defer a.free(display);
        try std.testing.expectEqualStrings(fixture[1], display);
        try std.testing.expectEqualStrings("data", prompt.images()[0].bytes);
    }
}

// The editor and its queue carry attachment markers across turns and edits.
// Release the image bytes when the marker is no longer referenced.
pub const PastedImages = struct {
    const Image = agent.model.Image;
    const Entry = struct {
        id: [8]u8,
        image: Image,

        fn marker(self: Entry, buffer: *[32]u8) []const u8 {
            return std.fmt.bufPrint(buffer, "[Image {s}]", .{&std.fmt.bytesToHex(&self.id, .lower)}) catch unreachable;
        }

        fn inText(self: Entry, text: []const u8) bool {
            var buffer: [32]u8 = undefined;
            return std.mem.indexOf(u8, text, self.marker(&buffer)) != null;
        }
    };

    entries: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,

    pub fn deinit(self: *PastedImages, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry.image.bytes);
        self.entries.deinit(allocator);
    }

    pub fn prune(self: *PastedImages, allocator: std.mem.Allocator, draft: []const u8, queued: []const []const u8) void {
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = self.entries.items[index];
            const referenced = blk: {
                if (entry.inText(draft)) break :blk true;
                for (queued) |text| if (entry.inText(text)) break :blk true;
                break :blk false;
            };
            if (referenced) {
                index += 1;
            } else {
                _ = self.entries.swapRemove(index);
                self.bytes -= entry.image.bytes.len;
                allocator.free(entry.image.bytes);
            }
        }
    }

    pub fn containsAttachment(self: *const PastedImages, text: []const u8) bool {
        for (self.entries.items) |entry| if (entry.inText(text)) return true;
        return false;
    }

    pub fn extract(self: *const PastedImages, allocator: std.mem.Allocator, text: []const u8) !ImagePrompt {
        var result = ImagePrompt{ .text = text };
        var plain: std.ArrayList(u8) = .empty;
        defer plain.deinit(allocator);
        var rest = text;
        var total: usize = 0;
        while (rest.len > 0) {
            var first: ?struct { pos: usize, len: usize, image: Image } = null;
            for (self.entries.items) |entry| {
                var buffer: [32]u8 = undefined;
                const marker = entry.marker(&buffer);
                const pos = std.mem.indexOf(u8, rest, marker) orelse continue;
                if (first == null or pos < first.?.pos) first = .{ .pos = pos, .len = marker.len, .image = entry.image };
            }
            const match = first orelse break;
            if (result.count == result.attachments.len) return error.TooManyImages;
            total += match.image.bytes.len;
            if (total > Image.max_message_bytes) return error.ImageAttachmentsTooLarge;
            result.attachments[result.count] = match.image;
            result.count += 1;
            try plain.appendSlice(allocator, rest[0..match.pos]);
            rest = rest[match.pos + match.len ..];
        }
        if (result.count == 0) return result;
        try plain.appendSlice(allocator, rest);
        const owned = try plain.toOwnedSlice(allocator);
        result.owned_text = owned;
        result.text = std.mem.trim(u8, owned, " \t\r\n");
        return result;
    }

    pub fn paste(self: *PastedImages, io: std.Io, submit: Submit, editor: *EditorState) !void {
        const read = submit.paste_image orelse return error.ClipboardImageUnavailable;
        if (submit.run_with_images == null) return error.ClipboardImageUnavailable;
        var image_count: usize = 0;
        var image_bytes: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.inText(editor.buf.items)) {
                image_count += 1;
                image_bytes += entry.image.bytes.len;
            }
        }
        if (image_count >= Image.max_message_images) return error.TooManyImages;
        const image = try read(submit.context);
        errdefer submit.allocator.free(image.bytes);
        try image.validate();
        if (image_bytes + image.bytes.len > Image.max_message_bytes or self.bytes + image.bytes.len > Image.max_request_bytes) return error.ImageAttachmentsTooLarge;
        if (self.entries.items.len >= max_queued_followups * Image.max_message_images) return error.TooManyImages;
        try self.entries.ensureUnusedCapacity(submit.allocator, 1);
        // Attachment IDs are local to this editor. The process RNG still
        // provides them on hosts without a fresh system entropy source.
        var entry = Entry{ .id = undefined, .image = image };
        io.random(&entry.id);
        var buffer: [32]u8 = undefined;
        try editor.insertSlice(entry.marker(&buffer));
        self.entries.appendAssumeCapacity(entry);
        self.bytes += image.bytes.len;
    }
};
