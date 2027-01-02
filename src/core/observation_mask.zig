//! Non-destructive observation masking for bulky, older `tool_result` outputs
//! and sliding-window pruning for older multimodal image attachments.
//! Operates purely on an ephemeral outbound message slice before a provider
//! request; persisted session JSONL and in-memory Agent history remain intact.
const std = @import("std");
const model = @import("model");

pub const Policy = struct {
    enabled: bool = true,
    /// Keep the most recent N tool_result messages completely unmasked.
    keep_recent_tool_results: usize = 6,
    /// Quantize the text masking cutoff down to multiples of `batch_step`
    /// so the outbound message prefix stays append-only between batches
    /// instead of mutating an older tool_result on every turn and busting
    /// provider KV prompt caches. Set to `0` or `1` for per-turn sliding masking.
    batch_step: usize = 16,
    /// Keep the most recent N multimodal image attachments intact across user
    /// and tool_result messages; older images are replaced with compact text notes.
    keep_recent_images: usize = 3,
    /// Activate masking only once total tool_result text bytes reach this threshold.
    min_total_tool_bytes: usize = 24 * 1024,
    /// Only mask individual tool_result text payloads larger than this threshold.
    min_entry_bytes: usize = 1536,
    /// Leading UTF-8 preview bytes retained inside the folded placeholder.
    preview_bytes: usize = 180,
};

pub const MaskedView = struct {
    messages: []const model.Message,
    masked_count: usize = 0,
    images_pruned: usize = 0,
    bytes_saved: usize = 0,
};

pub fn apply(a: std.mem.Allocator, messages: []const model.Message, policy: Policy) !MaskedView {
    if (!policy.enabled) return .{ .messages = messages };

    var total_tr: usize = 0;
    var total_tr_bytes: usize = 0;
    var total_images: usize = 0;
    for (messages) |msg| {
        if (msg.role == .tool_result) {
            total_tr += 1;
            for (msg.content) |part| {
                if (part == .text) total_tr_bytes += part.text.len;
            }
        }
        if (msg.role == .user or msg.role == .tool_result) {
            for (msg.content) |part| {
                if (part == .image) total_images += 1;
            }
        }
    }
    const raw_mask_cutoff = if (total_tr > policy.keep_recent_tool_results and total_tr_bytes >= policy.min_total_tool_bytes)
        total_tr - policy.keep_recent_tool_results
    else
        0;
    const mask_cutoff = if (policy.batch_step > 1)
        (raw_mask_cutoff / policy.batch_step) * policy.batch_step
    else
        raw_mask_cutoff;
    const do_text_mask = mask_cutoff > 0;
    const do_image_prune = total_images > policy.keep_recent_images;
    if (!do_text_mask and !do_image_prune) {
        return .{ .messages = messages };
    }

    var copy: ?[]model.Message = null;
    var masked_count: usize = 0;
    var images_pruned: usize = 0;
    var bytes_saved: usize = 0;

    if (do_image_prune) {
        const image_cutoff = total_images - policy.keep_recent_images;
        var img_idx: usize = 0;
        for (messages, 0..) |msg, msg_idx| {
            if (msg.role != .user and msg.role != .tool_result) continue;
            var msg_has_pruned = false;
            var scan_idx = img_idx;
            for (msg.content) |part| {
                if (part == .image) {
                    if (scan_idx < image_cutoff) msg_has_pruned = true;
                    scan_idx += 1;
                }
            }
            if (!msg_has_pruned) {
                img_idx = scan_idx;
                continue;
            }
            if (copy == null) copy = try a.dupe(model.Message, messages);
            const parts = try a.alloc(model.Content, msg.content.len);
            for (msg.content, 0..) |part, pi| {
                switch (part) {
                    .image => |img| {
                        const cur_img = img_idx;
                        img_idx += 1;
                        if (cur_img < image_cutoff) {
                            const approx_kib = @max(@as(usize, 1), (img.bytes.len + 512) / 1024);
                            const note = try std.fmt.allocPrint(
                                a,
                                "[earlier image omitted ({s}, ~{d} KiB) — re-capture or re-read if visual details are still needed]",
                                .{ img.mime_type, approx_kib },
                            );
                            parts[pi] = .{ .text = note };
                            images_pruned += 1;
                            bytes_saved += img.bytes.len -| note.len;
                        } else {
                            parts[pi] = part;
                        }
                    },
                    else => parts[pi] = part,
                }
            }
            copy.?[msg_idx].content = parts;
        }
    }

    if (do_text_mask) {
        const active_msgs = if (copy) |c| c else messages;
        var tr_idx: usize = 0;

        for (active_msgs, 0..) |msg, msg_idx| {
            if (msg.role != .tool_result) continue;
            const current_tr = tr_idx;
            tr_idx += 1;
            if (current_tr >= mask_cutoff) continue;
            if (msg.is_error) continue;

            // Check `has_image` against the original unpruned message so pruning
            // an older image never flips text-masking eligibility mid-batch or
            // overwrites the `[earlier image omitted ...]` placeholder.
            var has_image = false;
            for (messages[msg_idx].content) |orig_part| {
                if (orig_part == .image) {
                    has_image = true;
                    break;
                }
            }
            var text_bytes: usize = 0;
            var line_count: usize = 0;
            var first_text: []const u8 = "";
            for (msg.content) |part| switch (part) {
                .text => |t| {
                    if (first_text.len == 0 and t.len > 0) first_text = t;
                    text_bytes += t.len;
                    line_count += std.mem.countScalar(u8, t, '\n') + @intFromBool(t.len > 0);
                },
                .image => has_image = true,
                else => {},
            };
            if (has_image or text_bytes <= policy.min_entry_bytes) continue;

            const trimmed_preview = std.mem.trim(u8, first_text, " \t\r\n");
            var preview_len = @min(trimmed_preview.len, policy.preview_bytes);
            while (preview_len > 0 and preview_len < trimmed_preview.len and (trimmed_preview[preview_len] & 0xc0) == 0x80) {
                preview_len -= 1;
            }
            const preview = trimmed_preview[0..preview_len];
            const tool_name = msg.tool_name orelse "tool";
            const placeholder = if (preview.len > 0)
                try std.fmt.allocPrint(
                    a,
                    "[earlier tool_result omitted: {s} ({d} bytes, {d} lines) — re-run tool if full output is needed]\n{s}{s}",
                    .{ tool_name, text_bytes, line_count, preview, if (preview_len < trimmed_preview.len) "..." else "" },
                )
            else
                try std.fmt.allocPrint(
                    a,
                    "[earlier tool_result omitted: {s} ({d} bytes, {d} lines) — re-run tool if full output is needed]",
                    .{ tool_name, text_bytes, line_count },
                );
            if (placeholder.len >= text_bytes) continue;

            if (copy == null) {
                copy = try a.dupe(model.Message, messages);
            }
            const parts = try a.alloc(model.Content, 1);
            parts[0] = .{ .text = placeholder };
            copy.?[msg_idx].content = parts;
            masked_count += 1;
            bytes_saved += text_bytes - placeholder.len;
        }
    }

    return .{
        .messages = if (copy) |c| c else messages,
        .masked_count = masked_count,
        .images_pruned = images_pruned,
        .bytes_saved = bytes_saved,
    };
}

test "observation masking folds old bulky tool results while preserving recent, error, and small results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big_prefix = "line 1 of a huge log output\n";
    const big_body = try a.alloc(u8, big_prefix.len + 4096);
    @memcpy(big_body[0..big_prefix.len], big_prefix);
    @memset(big_body[big_prefix.len..], 'x');

    const err_prefix = "error trace:\n";
    const err_body = try a.alloc(u8, err_prefix.len + 4096);
    @memcpy(err_body[0..err_prefix.len], err_prefix);
    @memset(err_body[err_prefix.len..], 'e');
    const small_body = "short ok";

    const msgs = [_]model.Message{
        .{ .role = .user, .content = &.{.{ .text = "start" }} },
        // Old bulky tool_result -> MUST be masked
        .{ .role = .tool_result, .tool_call_id = "c1", .tool_name = "read", .content = &.{.{ .text = big_body }} },
        // Old error tool_result -> MUST be preserved
        .{ .role = .tool_result, .tool_call_id = "c2", .tool_name = "bash", .is_error = true, .content = &.{.{ .text = err_body }} },
        // Old small tool_result -> MUST be preserved
        .{ .role = .tool_result, .tool_call_id = "c3", .tool_name = "ls", .content = &.{.{ .text = small_body }} },
        // Recent bulky tool_result -> MUST be preserved (within keep_recent_tool_results = 2)
        .{ .role = .tool_result, .tool_call_id = "c4", .tool_name = "read", .content = &.{.{ .text = big_body }} },
        .{ .role = .tool_result, .tool_call_id = "c5", .tool_name = "grep", .content = &.{.{ .text = big_body }} },
    };

    const view = try apply(a, &msgs, .{
        .enabled = true,
        .keep_recent_tool_results = 2,
        .batch_step = 1,
        .min_total_tool_bytes = 4096,
        .min_entry_bytes = 512,
    });
    try std.testing.expectEqual(@as(usize, 1), view.masked_count);
    try std.testing.expect(view.bytes_saved > 3000);
    // Masked entry has informative placeholder + preview
    try std.testing.expect(std.mem.indexOf(u8, view.messages[1].content[0].text, "[earlier tool_result omitted: read") != null);
    try std.testing.expect(std.mem.indexOf(u8, view.messages[1].content[0].text, "line 1 of a huge log output") != null);
    // Error, small, and recent tool_results stay intact
    try std.testing.expectEqualStrings(err_body, view.messages[2].content[0].text);
    try std.testing.expectEqualStrings(small_body, view.messages[3].content[0].text);
    try std.testing.expectEqualStrings(big_body, view.messages[4].content[0].text);
    try std.testing.expectEqualStrings(big_body, view.messages[5].content[0].text);
    // Original slice is untouched
    try std.testing.expectEqualStrings(big_body, msgs[1].content[0].text);
}

test "observation masking prunes older multimodal images while keeping recent ones and companion text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fake_png = try a.alloc(u8, 4096);
    @memset(fake_png, 0x42);
    const img: model.Image = .{ .mime_type = "image/png", .bytes = fake_png };

    const msgs = [_]model.Message{
        .{ .role = .user, .content = &.{ .{ .text = "check mockup" }, .{ .image = img } } },
        .{ .role = .tool_result, .tool_call_id = "s1", .tool_name = "zpi_browser__screenshot", .content = &.{ .{ .text = "shot 1" }, .{ .image = img } } },
        .{ .role = .tool_result, .tool_call_id = "s2", .tool_name = "zpi_browser__screenshot", .content = &.{ .{ .text = "shot 2" }, .{ .image = img } } },
        .{ .role = .tool_result, .tool_call_id = "s3", .tool_name = "zpi_browser__screenshot", .content = &.{ .{ .text = "shot 3" }, .{ .image = img } } },
    };

    const view = try apply(a, &msgs, .{ .enabled = true, .keep_recent_images = 2 });
    try std.testing.expectEqual(@as(usize, 2), view.images_pruned);
    try std.testing.expect(view.bytes_saved > 6000);
    // First 2 images replaced with compact text notes while keeping companion text.
    try std.testing.expectEqualStrings("check mockup", view.messages[0].content[0].text);
    try std.testing.expect(view.messages[0].content[1] == .text);
    try std.testing.expect(std.mem.indexOf(u8, view.messages[0].content[1].text, "[earlier image omitted (image/png") != null);
    try std.testing.expectEqualStrings("shot 1", view.messages[1].content[0].text);
    try std.testing.expect(view.messages[1].content[1] == .text);
    // Last 2 images remain intact.
    try std.testing.expect(view.messages[2].content[1] == .image);
    try std.testing.expect(view.messages[3].content[1] == .image);
    // Original messages slice untouched.
    try std.testing.expect(msgs[0].content[1] == .image);
}

test "observation masking batch_step preserves append-only prefix between batch boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big_body = try a.alloc(u8, 4096);
    @memset(big_body, 'z');

    var msgs: std.ArrayList(model.Message) = .empty;
    try msgs.append(a, .{ .role = .user, .content = &.{.{ .text = "start" }} });
    for (0..12) |i| {
        const id = try a.print("c{d}", .{i});
        try msgs.append(a, .{ .role = .tool_result, .tool_call_id = id, .tool_name = "read", .content = &.{.{ .text = big_body }} });
    }

    const policy: Policy = .{
        .enabled = true,
        .keep_recent_tool_results = 2,
        .batch_step = 4,
        .min_total_tool_bytes = 4096,
        .min_entry_bytes = 512,
    };

    // 5 tool_results -> raw_cutoff = 3, quantized to 0 -> prefix untouched!
    const v5 = try apply(a, msgs.items[0..6], policy);
    try std.testing.expectEqual(@as(usize, 0), v5.masked_count);

    // 6 tool_results -> raw_cutoff = 4, quantized to 4 -> folds first 4 tool_results.
    const v6 = try apply(a, msgs.items[0..7], policy);
    try std.testing.expectEqual(@as(usize, 4), v6.masked_count);

    // 7, 8, 9 tool_results -> raw_cutoff = 5, 6, 7, ALL quantize to 4 ->
    // prefix [0..7] remains byte-identical across turns (zero KV cache invalidation)!
    for ([_]usize{ 8, 9, 10 }) |slice_len| {
        const vn = try apply(a, msgs.items[0..slice_len], policy);
        try std.testing.expectEqual(@as(usize, 4), vn.masked_count);
        for (0..7) |idx| {
            try std.testing.expectEqualStrings(v6.messages[idx].content[0].text, vn.messages[idx].content[0].text);
        }
    }

    // 10 tool_results -> raw_cutoff = 8, quantized to 8 -> folds next batch of 4.
    const v10 = try apply(a, msgs.items[0..11], policy);
    try std.testing.expectEqual(@as(usize, 8), v10.masked_count);

    // batch_step = 0 behaves as per-turn sliding window without division by zero.
    var sliding = policy;
    sliding.batch_step = 0;
    const vs = try apply(a, msgs.items[0..6], sliding);
    try std.testing.expectEqual(@as(usize, 3), vs.masked_count);
}

test "observation masking preserves pruned image placeholder instead of overwriting via text mask" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big_text = try a.alloc(u8, 4096);
    @memset(big_text, 't');
    const fake_png = try a.alloc(u8, 4096);
    @memset(fake_png, 0x42);
    const img: model.Image = .{ .mime_type = "image/png", .bytes = fake_png };

    const msgs = [_]model.Message{
        .{ .role = .tool_result, .tool_call_id = "s1", .tool_name = "browser", .content = &.{ .{ .text = big_text }, .{ .image = img } } },
        .{ .role = .tool_result, .tool_call_id = "s2", .tool_name = "browser", .content = &.{ .{ .text = "shot 2" }, .{ .image = img } } },
        .{ .role = .tool_result, .tool_call_id = "s3", .tool_name = "browser", .content = &.{ .{ .text = "shot 3" }, .{ .image = img } } },
    };

    const view = try apply(a, &msgs, .{
        .enabled = true,
        .keep_recent_tool_results = 1,
        .batch_step = 1,
        .keep_recent_images = 2,
        .min_total_tool_bytes = 1024,
        .min_entry_bytes = 512,
    });
    try std.testing.expectEqual(@as(usize, 1), view.images_pruned);
    try std.testing.expectEqual(@as(usize, 0), view.masked_count);
    try std.testing.expectEqual(@as(usize, 2), view.messages[0].content.len);
    try std.testing.expect(std.mem.indexOf(u8, view.messages[0].content[1].text, "[earlier image omitted (image/png") != null);
}
