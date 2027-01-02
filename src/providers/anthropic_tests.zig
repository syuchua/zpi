const std = @import("std");
const model = @import("model");
const anthropic = @import("anthropic");
const sse = @import("sse");
const a = std.testing.allocator;
const Capture = struct {
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    thinking_blocks: usize = 0,
    last_signature: ?[]u8 = null,
    last_redacted: ?[]u8 = null,
    calls: usize = 0,
    rejected_calls: usize = 0,
    starts: usize = 0,
    done: ?model.StopReason = null,
    usage: model.Usage = .{},
    fn sink(self: *Capture) model.EventSink {
        return .{ .context = self, .emit = emit };
    }
    fn emit(ctx: *anyopaque, event: model.Event) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        switch (event) {
            .text_delta => |t| try self.text.appendSlice(a, t),
            .thinking_delta => |t| try self.thinking.appendSlice(a, t),
            .thinking_block => |tb| {
                self.thinking_blocks += 1;
                if (self.last_signature) |old| a.free(old);
                self.last_signature = if (tb.signature) |s| try a.dupe(u8, s) else null;
                if (self.last_redacted) |old| a.free(old);
                self.last_redacted = if (tb.redacted_data) |d| try a.dupe(u8, d) else null;
            },
            .tool_call_start => self.starts += 1,
            .tool_call_end => |t| {
                try std.testing.expect(t.call.arguments == .object);
                self.calls += 1;
                if (t.call.arguments_error != null) self.rejected_calls += 1;
            },
            .done => |r| self.done = r,
            .usage => |u| self.usage = u,
            else => {},
        }
    }
    fn deinit(self: *Capture) void {
        self.text.deinit(a);
        self.thinking.deinit(a);
        if (self.last_signature) |old| a.free(old);
        if (self.last_redacted) |old| a.free(old);
    }
};
const start = "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"output_tokens\":0,\"cache_read_input_tokens\":7}}}";
fn feed(decoder: *anthropic.Decoder, data: []const u8) !void {
    try decoder.feed("", data);
}
fn tool(decoder: *anthropic.Decoder, index: usize, id: []const u8, arguments: []const u8) !void {
    const begin = try std.fmt.allocPrint(a, "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"read\",\"input\":{{}}}}}}", .{ index, id });
    defer a.free(begin);
    try feed(decoder, begin);
    const quoted = try std.json.Stringify.valueAlloc(a, arguments, .{});
    defer a.free(quoted);
    const delta = try std.fmt.allocPrint(a, "{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":{s}}}}}", .{ index, quoted });
    defer a.free(delta);
    try feed(decoder, delta);
    const end = try std.fmt.allocPrint(a, "{{\"type\":\"content_block_stop\",\"index\":{d}}}", .{index});
    defer a.free(end);
    try feed(decoder, end);
}
test "Anthropic assembles calls only after all blocks validate and merges cache usage" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = anthropic.Decoder.init(a, capture.sink());
    defer decoder.deinit();
    try feed(&decoder, start);
    try feed(&decoder, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Hello\"}}");
    try feed(&decoder, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\" world\"}}");
    try feed(&decoder, "{\"type\":\"content_block_stop\",\"index\":0}");
    try tool(&decoder, 1, "call_1", "{\"path\":\"a\"}");
    try std.testing.expectEqual(@as(usize, 0), capture.calls);
    try feed(&decoder, "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":2,\"input_tokens\":null}}");
    try feed(&decoder, "{\"type\":\"message_stop\"}");
    try std.testing.expectEqualStrings("Hello world", capture.text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(model.StopReason.tool_use, capture.done.?);
    try std.testing.expectEqual(@as(u64, 12), capture.usage.total_tokens);
}
test "Anthropic marks malformed arguments and rejects duplicate IDs before emitting calls" {
    for ([_]bool{ false, true }) |duplicate| {
        var capture: Capture = .{};
        defer capture.deinit();
        var decoder = anthropic.Decoder.init(a, capture.sink());
        defer decoder.deinit();
        try feed(&decoder, start);
        try tool(&decoder, 0, "call_1", "{}");
        try tool(&decoder, 1, if (duplicate) "call_1" else "call_2", if (duplicate) "{}" else "{broken");
        try feed(&decoder, "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}");
        if (duplicate) {
            try std.testing.expectError(error.DuplicateToolCallId, feed(&decoder, "{\"type\":\"message_stop\"}"));
            try std.testing.expectEqual(@as(usize, 0), capture.calls);
            try std.testing.expect(capture.done == null);
        } else {
            try feed(&decoder, "{\"type\":\"message_stop\"}");
            try std.testing.expectEqual(@as(usize, 2), capture.calls);
            try std.testing.expectEqual(@as(usize, 1), capture.rejected_calls);
            try std.testing.expectEqual(model.StopReason.tool_use, capture.done.?);
        }
    }
}
test "Anthropic decodes thinking with signature and redacted_thinking and rejects closed block deltas" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = anthropic.Decoder.init(a, capture.sink());
    defer decoder.deinit();
    try feed(&decoder, start);
    try feed(&decoder, "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"step 1\"}}");
    try feed(&decoder, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\" -> step 2\"}}");
    try feed(&decoder, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_abc\"}}");
    try feed(&decoder, "{\"type\":\"content_block_stop\",\"index\":0}");
    try feed(&decoder, "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"enc_blob\"}}");
    try feed(&decoder, "{\"type\":\"content_block_stop\",\"index\":1}");
    try feed(&decoder, "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"done\"}}");
    try feed(&decoder, "{\"type\":\"content_block_stop\",\"index\":2}");
    try feed(&decoder, "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}");
    try feed(&decoder, "{\"type\":\"message_stop\"}");
    try std.testing.expectEqualStrings("step 1 -> step 2", capture.thinking.items);
    try std.testing.expectEqual(@as(usize, 2), capture.thinking_blocks);
    try std.testing.expectEqualStrings("enc_blob", capture.last_redacted.?);
    try std.testing.expectEqualStrings("done", capture.text.items);

    var other = anthropic.Decoder.init(a, capture.sink());
    defer other.deinit();
    try feed(&other, start);
    try tool(&other, 0, "call", "{}");
    try std.testing.expectError(error.UnknownBlock, feed(&other, "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}"));
}
test "Anthropic encodes user image blocks and validates detected MIME type" {
    const allocator = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nfixture";
    const messages = [_]model.Message{.{ .role = .user, .content = &.{ .{ .text = "describe" }, .{ .image = .{ .bytes = png, .mime_type = "image/png" } } } }};
    const body = try anthropic.encodeRequest(allocator, .{ .endpoint = "unused", .api_key = "", .model_id = "fixture" }, &messages, &.{});
    defer allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("image", content[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", content[1].object.get("source").?.object.get("media_type").?.string);
    const invalid = [_]model.Message{.{ .role = .user, .content = &.{.{ .image = .{ .bytes = "bad", .mime_type = "image/png" } }} }};
    try std.testing.expectError(error.UnsupportedImageType, anthropic.encodeRequest(allocator, .{ .endpoint = "unused", .api_key = "", .model_id = "fixture" }, &invalid, &.{}));
}
test "Anthropic request lifts leading system and groups consecutive tool results" {
    const messages = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = "instructions" }} },
        .{ .role = .user, .content = &.{.{ .text = "hello" }} },
        .{ .role = .assistant, .content = &.{
            .{ .tool_call = .{ .id = "call_1", .name = "read", .arguments = .{ .object = .empty } } },
            .{ .tool_call = .{ .id = "call_2", .name = "read", .arguments = .{ .object = .empty } } },
        } },
        .{ .role = .tool_result, .tool_call_id = "call_1", .content = &.{ .{ .text = "a" }, .{ .text = "b" } } },
        .{ .role = .tool_result, .tool_call_id = "call_2", .is_error = true, .content = &.{.{ .text = "failed" }} },
    };
    const body = try anthropic.encodeRequest(a, .{ .endpoint = "unused", .api_key = "", .model_id = "fixture" }, &messages, &.{});
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const sys_blocks = parsed.value.object.get("system").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sys_blocks.len);
    try std.testing.expectEqualStrings("instructions", sys_blocks[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("ephemeral", sys_blocks[0].object.get("cache_control").?.object.get("type").?.string);
    const wire = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), wire.len);
    try std.testing.expectEqualStrings("user", wire[2].object.get("role").?.string);
    const results = wire[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expect(results[1].object.get("is_error").?.bool);
    try std.testing.expectEqualStrings("ephemeral", results[1].object.get("cache_control").?.object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 2), results[0].object.get("content").?.array.items.len);
    const bad = [_]model.Message{.{ .role = .assistant, .content = &.{.{ .tool_call = .{ .id = "bad/id", .name = "read", .arguments = .{ .object = .empty } } }} }};
    try std.testing.expectError(error.InvalidToolCallId, anthropic.encodeRequest(a, .{ .endpoint = "unused", .api_key = "", .model_id = "fixture" }, &bad, &.{}));
}
test "Anthropic clips output from the projected context and leaves defaults unchanged" {
    const messages = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = "1234567" }}, .system_prompt_replace = true },
        .{ .role = .user, .content = &.{.{ .text = "1234567" }} },
    };
    for ([_]struct { window: u32, expected: i64 }{
        .{ .window = 0, .expected = 2000 },
        .{ .window = 5000, .expected = 900 },
        .{ .window = 4096, .expected = 1 },
    }) |case| {
        const body = try anthropic.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .max_tokens = 2000, .context_window = case.window }, &messages, &.{});
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, parsed.value.object.get("max_tokens").?.integer);
        try std.testing.expectEqualStrings("1234567", parsed.value.object.get("system").?.array.items[0].object.get("text").?.string);
    }
}

test "Anthropic encodes extended thinking budget, prompt caching on tools, and replays signed thinking" {
    const tool_defs = [_]model.ToolDefinition{
        .{ .name = "read", .description = "Read file", .parameters = .{ .object = .empty } },
        .{ .name = "write", .description = "Write file", .parameters = .{ .object = .empty } },
    };
    const msgs = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = "sys" }} },
        .{ .role = .user, .content = &.{.{ .text = "hi" }} },
        .{ .role = .assistant, .content = &.{
            .{ .thinking = .{ .text = "plan", .signature = "sig_123" } },
            .{ .thinking = .{ .text = "", .redacted_data = "red_456" } },
            .{ .thinking = .{ .text = "unsigned_ignored" } },
            .{ .text = "answer" },
        } },
        .{ .role = .user, .content = &.{.{ .text = "next" }} },
    };
    const body = try anthropic.encodeRequest(a, .{
        .endpoint = "unused",
        .model_id = "claude-sonnet-4-5",
        .api_key = "",
        .max_tokens = 2048,
        .thinking_level = .medium,
    }, &msgs, &tool_defs);
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 9216), parsed.value.object.get("max_tokens").?.integer);
    const thk = parsed.value.object.get("thinking").?.object;
    try std.testing.expectEqualStrings("enabled", thk.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 8192), thk.get("budget_tokens").?.integer);
    const wire_tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expect(wire_tools[0].object.get("cache_control") == null);
    try std.testing.expectEqualStrings("ephemeral", wire_tools[1].object.get("cache_control").?.object.get("type").?.string);
    const asst = parsed.value.object.get("messages").?.array.items[1].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), asst.len);
    try std.testing.expectEqualStrings("thinking", asst[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("sig_123", asst[0].object.get("signature").?.string);
    try std.testing.expectEqualStrings("redacted_thinking", asst[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("red_456", asst[1].object.get("data").?.string);
    try std.testing.expectEqualStrings("text", asst[2].object.get("type").?.string);
}

const FakeServer = struct {
    server: *std.Io.net.Server,
    mode: enum { ok, unauthorized, truncated, stall, provider_error } = .ok,
    expected_api_key: []const u8 = "fixture-key",
    expected_version: []const u8 = "2023-06-01",
    expected_headers: []const std.http.Header = &.{},
    absent: ?[]const u8 = null,
    fn run(self: *FakeServer) !void {
        const stream = try self.server.accept(std.testing.io);
        defer stream.close(std.testing.io);
        var ib: [16384]u8 = undefined;
        var ob: [4096]u8 = undefined;
        var input = stream.reader(std.testing.io, &ib);
        var output = stream.writer(std.testing.io, &ob);
        var server = std.http.Server.init(&input.interface, &output.interface);
        var req = try server.receiveHead();
        if (!std.mem.eql(u8, req.head.target, "/v1/messages")) return error.WrongPath;
        const defaults = [_]std.http.Header{
            .{ .name = "x-api-key", .value = self.expected_api_key },
            .{ .name = "anthropic-version", .value = self.expected_version },
        };
        for ([_][]const std.http.Header{ &defaults, self.expected_headers }) |expected_headers| {
            for (expected_headers) |expected| {
                var count: usize = 0;
                var iterator = req.iterateHeaders();
                while (iterator.next()) |header| {
                    if (!std.ascii.eqlIgnoreCase(header.name, expected.name)) continue;
                    count += 1;
                    if (!std.mem.eql(u8, header.value, expected.value)) return error.WrongCustomHeader;
                }
                if (count != 1) return error.MissingOrDuplicateCustomHeader;
            }
        }
        if (self.absent) |needle| if (std.mem.indexOf(u8, req.head_buffer, needle) != null) return error.UnexpectedHeader;
        var bb: [4096]u8 = undefined;
        const body = try req.readerExpectNone(&bb).allocRemaining(a, .limited(1024 * 1024));
        defer a.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        if (!parsed.value.object.get("stream").?.bool) return error.WrongBody;
        if (self.mode == .unauthorized) return req.respond("fixture", .{ .status = .unauthorized });
        if (self.mode == .stall) {
            try std.testing.io.sleep(.fromSeconds(30), .awake);
            return;
        }
        var streaming = try req.respondStreaming(&.{}, .{ .respond_options = .{ .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }} } });
        const payload = "event: message_start\ndata: " ++ start ++ "\n\nevent: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"hello\"}}\n\nevent: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n";
        for (payload) |byte| {
            try streaming.writer.writeByte(byte);
            try streaming.writer.flush();
        }
        if (self.mode == .provider_error) try streaming.writer.writeAll("event: error\ndata: {\"type\":\"error\"}\n\n") else if (self.mode != .truncated) try streaming.writer.writeAll("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\nevent: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
        try streaming.end();
    }
};
test "Anthropic HTTP headers streaming truncation provider errors and timeout" {
    for ([_]@FieldType(FakeServer, "mode"){ .ok, .unauthorized, .truncated, .stall, .provider_error }) |mode| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(std.testing.io, .{ .reuse_address = true });
        defer server.deinit(std.testing.io);
        const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{server.socket.address.getPort()});
        defer a.free(endpoint);
        var fake = FakeServer{ .server = &server, .mode = mode };
        var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
        defer _ = task.cancel(std.testing.io) catch {};
        var capture: Capture = .{};
        defer capture.deinit();
        var client = anthropic.Client{ .io = std.testing.io, .config = .{ .endpoint = endpoint, .api_key = "fixture-key", .model_id = "fixture", .timeout_ms = if (mode == .stall) 150 else 3000 } };
        const messages = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
        const result = client.run(a, &messages, &.{}, capture.sink());
        switch (mode) {
            .ok => {
                try result;
                try std.testing.expectEqualStrings("hello", capture.text.items);
                try std.testing.expectEqual(model.StopReason.stop, capture.done.?);
            },
            .unauthorized => try std.testing.expectError(error.HttpRequestFailed, result),
            .truncated => try std.testing.expectError(error.TruncatedStream, result),
            .stall => try std.testing.expectError(error.RequestTimeout, result),
            .provider_error => try std.testing.expectError(error.ProviderError, result),
        }
        if (mode == .stall) {
            _ = task.cancel(std.testing.io) catch {};
        } else try task.await(std.testing.io);
        if (mode != .ok) try std.testing.expect(capture.done == null);
    }
}

test "configured Anthropic headers override defaults without duplicates" {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{server.socket.address.getPort()});
    defer a.free(endpoint);
    var fake = FakeServer{
        .server = &server,
        .expected_api_key = "custom-key",
        .expected_version = "2024-01-01",
        .expected_headers = &.{
            .{ .name = "accept", .value = "application/json" },
            .{ .name = "x-fixture", .value = "enabled" },
        },
        .absent = "fixture-key",
    };
    var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
    defer _ = task.cancel(std.testing.io) catch {};
    var capture: Capture = .{};
    defer capture.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "X-Api-Key", .value = "custom-key" },
        .{ .name = "Anthropic-Version", .value = "2024-01-01" },
        .{ .name = "x-fixture", .value = "enabled" },
    };
    var client = anthropic.Client{ .io = std.testing.io, .config = .{
        .endpoint = endpoint,
        .api_key = "fixture-key",
        .model_id = "fixture",
        .headers = &headers,
        .timeout_ms = 3000,
    } };
    const messages = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
    try client.run(a, &messages, &.{}, capture.sink());
    try task.await(std.testing.io);
    try std.testing.expectEqualStrings("hello", capture.text.items);
    try std.testing.expectEqual(model.StopReason.stop, capture.done.?);
}

test "Anthropic client aborts stalled stream promptly on interrupt" {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/messages", .{server.socket.address.getPort()});
    defer a.free(endpoint);
    var fake = FakeServer{ .server = &server, .mode = .stall };
    var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
    defer _ = task.cancel(std.testing.io) catch {};
    var interrupt = try model.Interrupt.init();
    defer interrupt.deinit(std.testing.io);
    const Trigger = struct {
        target: *model.Interrupt,
        fn run(self: *@This(), io: std.Io) std.Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(40), .awake);
            self.target.trigger();
        }
    };
    var trig = Trigger{ .target = &interrupt };
    var trig_task = try std.Io.concurrent(std.testing.io, Trigger.run, .{ &trig, std.testing.io });
    defer _ = trig_task.cancel(std.testing.io) catch {};
    var capture: Capture = .{};
    defer capture.deinit();
    var client = anthropic.Client{
        .io = std.testing.io,
        .config = .{ .endpoint = endpoint, .api_key = "fixture-key", .model_id = "fixture", .timeout_ms = 5000 },
        .cancel = interrupt.cancel(),
    };
    const messages = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
    try std.testing.expectError(error.Canceled, client.run(a, &messages, &.{}, capture.sink()));
    try trig_task.await(std.testing.io);
    try std.testing.expect(capture.done == null);
}

test "anthropic prompt cache supports 1h TTL, static/dynamic system split, whitespace guards, and 1h usage parsing" {
    const static_base = "You are a coding assistant.";
    const full_system = static_base ++ "\n\n<project-context>repo notes</project-context>";
    const msgs = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = full_system }} },
        .{ .role = .user, .content = &.{.{ .text = "hello" }} },
    };
    const empty_schema: std.json.Value = .{ .object = .empty };
    const tools = [_]model.ToolDefinition{
        .{ .name = "read", .description = "Read file", .parameters = empty_schema },
    };

    // 1h TTL + static/dynamic system split + tools -> exactly 4 cache_control breakpoints (Anthropic cap).
    const split_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = true,
        .prompt_cache_ttl = .@"1h",
        .static_system_prefix = static_base,
    }, &msgs, &tools);
    defer a.free(split_body);
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, split_body, "\"cache_control\""));
    var parsed = try std.json.parseFromSlice(std.json.Value, a, split_body, .{});
    defer parsed.deinit();
    const sys_blocks = parsed.value.object.get("system").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), sys_blocks.len);
    try std.testing.expectEqualStrings(static_base, sys_blocks[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("1h", sys_blocks[0].object.get("cache_control").?.object.get("ttl").?.string);
    try std.testing.expectEqualStrings("<project-context>repo notes</project-context>", sys_blocks[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("1h", sys_blocks[1].object.get("cache_control").?.object.get("ttl").?.string);
    const user_blocks = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("1h", user_blocks[0].object.get("cache_control").?.object.get("ttl").?.string);

    // Multi-message system joins with "\n\n" so subagent extra system prompts also split cleanly.
    const multi_sys_msgs = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = static_base }} },
        .{ .role = .system, .content = &.{.{ .text = "Subagent focus" }} },
        .{ .role = .user, .content = &.{.{ .text = "go" }} },
    };
    const multi_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = true,
        .static_system_prefix = static_base,
    }, &multi_sys_msgs, &.{});
    defer a.free(multi_body);
    var parsed_multi = try std.json.parseFromSlice(std.json.Value, a, multi_body, .{});
    defer parsed_multi.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed_multi.value.object.get("system").?.array.items.len);

    // Whitespace-only system is omitted completely (never emits whitespace block with cache_control).
    const ws_msgs = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = "   \n\t " }} },
        .{ .role = .user, .content = &.{.{ .text = "hi" }} },
    };
    const ws_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = true,
        .static_system_prefix = "   \n",
    }, &ws_msgs, &.{});
    defer a.free(ws_body);
    var parsed_ws = try std.json.parseFromSlice(std.json.Value, a, ws_body, .{});
    defer parsed_ws.deinit();
    try std.testing.expect(parsed_ws.value.object.get("system") == null);

    // Whitespace-only dynamic suffix does NOT emit a second whitespace block with cache_control.
    const ws_dyn_msgs = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = static_base ++ "\n\n   \t\n" }} },
        .{ .role = .user, .content = &.{.{ .text = "hi" }} },
    };
    const ws_dyn_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = true,
        .static_system_prefix = static_base,
    }, &ws_dyn_msgs, &.{});
    defer a.free(ws_dyn_body);
    var parsed_ws_dyn = try std.json.parseFromSlice(std.json.Value, a, ws_dyn_body, .{});
    defer parsed_ws_dyn.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed_ws_dyn.value.object.get("system").?.array.items.len);

    // Mismatched static prefix falls back safely to a single cached system block (5m omits ttl).
    const fallback_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = true,
        .prompt_cache_ttl = .@"5m",
        .static_system_prefix = "Different base prompt",
    }, &msgs, &.{});
    defer a.free(fallback_body);
    var parsed_fb = try std.json.parseFromSlice(std.json.Value, a, fallback_body, .{});
    defer parsed_fb.deinit();
    const fb_blocks = parsed_fb.value.object.get("system").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), fb_blocks.len);
    try std.testing.expect(fb_blocks[0].object.get("cache_control").?.object.get("ttl") == null);

    // Disabling prompt_cache emits plain system string and omits cache_control.
    const disabled_body = try anthropic.encodeRequest(a, .{
        .endpoint = "https://api.anthropic.com/v1/messages",
        .model_id = "claude-sonnet-4-6",
        .api_key = "k",
        .prompt_cache = false,
        .prompt_cache_ttl = .@"1h",
        .static_system_prefix = static_base,
    }, &msgs, &.{});
    defer a.free(disabled_body);
    var parsed_off = try std.json.parseFromSlice(std.json.Value, a, disabled_body, .{});
    defer parsed_off.deinit();
    try std.testing.expectEqualStrings(full_system, parsed_off.value.object.get("system").?.string);

    // Decoder parses usage.cache_creation.ephemeral_1h_input_tokens and falls back on 1h TTL without breakdown.
    var cap1: Capture = .{};
    defer cap1.deinit();
    var dec1 = anthropic.Decoder.initWithTtl(a, cap1.sink(), .@"1h");
    defer dec1.deinit();
    try dec1.feed("message_start", "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0,\"cache_creation_input_tokens\":500,\"cache_creation\":{\"ephemeral_5m_input_tokens\":100,\"ephemeral_1h_input_tokens\":400}}}}");
    try std.testing.expectEqual(@as(u64, 500), cap1.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 400), cap1.usage.cache_write_1h_tokens);

    var cap2: Capture = .{};
    defer cap2.deinit();
    var dec2 = anthropic.Decoder.initWithTtl(a, cap2.sink(), .@"1h");
    defer dec2.deinit();
    try dec2.feed("message_start", "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"output_tokens\":0,\"cache_creation_input_tokens\":300}}}");
    try std.testing.expectEqual(@as(u64, 300), cap2.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 300), cap2.usage.cache_write_1h_tokens);
}
