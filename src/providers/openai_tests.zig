const std = @import("std");
const model = @import("model");
const openai = @import("openai");

const Capture = struct {
    text: std.ArrayList(u8) = .empty,
    text_deltas: usize = 0,
    thinking: std.ArrayList(u8) = .empty,
    thinking_blocks: std.ArrayList(u8) = .empty,
    thinking_block_count: usize = 0,
    calls: usize = 0,
    starts: usize = 0,
    fragments_before_start: usize = 0,
    fragments: std.ArrayList(u8) = .empty,
    finishes: usize = 0,
    reason: ?model.StopReason = null,
    rejected: bool = false,
    arg: i64 = -1,
    tool_name: [32]u8 = undefined,
    tool_name_len: usize = 0,

    fn sink(self: *Capture) model.EventSink {
        return .{ .context = self, .emit = emit };
    }
    fn emit(context: *anyopaque, event: model.Event) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        switch (event) {
            .start => self.starts += 1,
            .text_delta => |text| {
                self.text_deltas += 1;
                try self.text.appendSlice(std.testing.allocator, text);
            },
            .thinking_delta => |text| try self.thinking.appendSlice(std.testing.allocator, text),
            .thinking_block => |block| {
                self.thinking_block_count += 1;
                try self.thinking_blocks.appendSlice(std.testing.allocator, block.text);
            },
            .tool_call_end => |call| {
                self.calls += 1;
                self.rejected = call.call.arguments_error != null;
                if (self.rejected) return;
                if (call.call.name.len > self.tool_name.len) return error.NameTooLong;
                @memcpy(self.tool_name[0..call.call.name.len], call.call.name);
                self.tool_name_len = call.call.name.len;
                const n = call.call.arguments.object.get("n") orelse return error.MissingArgument;
                self.arg = switch (n) {
                    .integer => n.integer,
                    .number_string => |s| try std.fmt.parseInt(i64, s, 10),
                    else => return error.InvalidArgument,
                };
            },
            .tool_call_start => self.starts += 1,
            .tool_call_delta => |delta| {
                if (self.starts == 0) self.fragments_before_start += 1;
                try self.fragments.appendSlice(std.testing.allocator, delta.arguments_fragment);
            },
            .done => |reason| {
                self.finishes += 1;
                self.reason = reason;
            },
            else => {},
        }
    }
    fn deinit(self: *Capture) void {
        self.text.deinit(std.testing.allocator);
        self.thinking.deinit(std.testing.allocator);
        self.thinking_blocks.deinit(std.testing.allocator);
        self.fragments.deinit(std.testing.allocator);
    }
};

const first = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"n\\\":\"}}]},\"finish_reason\":null}]}";
const second = "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"7}\"}}]},\"finish_reason\":\"tool_calls\"}]}";

test "stream decoder assembles tool arguments and preserves terminal ordering" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(first);
    try decoder.feed(second);
    try std.testing.expectEqual(@as(usize, 0), capture.calls);
    try decoder.feed("[DONE]");
    try std.testing.expectEqualStrings("hello", capture.text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqualStrings("read", capture.tool_name[0..capture.tool_name_len]);
    try std.testing.expectEqual(@as(i64, 7), capture.arg);
    try std.testing.expectEqual(model.StopReason.tool_use, capture.reason.?);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expectEqualStrings("{\"n\":7}", capture.fragments.items);
    try std.testing.expectEqual(@as(usize, 0), capture.fragments_before_start);
    // Trailing framing after the terminal event is ignored, never an error.
    try decoder.feed("[DONE]");
}

test "malformed tool-call arguments are marked for rejection, never decoded as empty objects" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(first);
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expectEqual(model.StopReason.tool_use, capture.reason.?);
    try std.testing.expect(capture.rejected);
}

test "request serializes image input as OpenAI data URL and rejects invalid bytes" {
    const a = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\nfixture";
    const messages = [_]model.Message{.{ .role = .user, .content = &.{ .{ .text = "describe" }, .{ .image = .{ .bytes = png, .mime_type = "image/png" } } } }};
    const body = try openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "" }, &messages, &.{});
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("describe", content[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,iVBORw0KGgpmaXh0dXJl", content[1].object.get("image_url").?.object.get("url").?.string);
    const invalid = [_]model.Message{.{ .role = .user, .content = &.{.{ .image = .{ .bytes = "bad", .mime_type = "image/png" } }} }};
    try std.testing.expectError(error.UnsupportedImageType, openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "" }, &invalid, &.{}));
}

test "request serializes text, schemas and tool result IDs" {
    var schema = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"type\":\"object\"}", .{});
    defer schema.deinit();
    const content = [_]model.Content{.{ .text = "file" }};
    const messages = [_]model.Message{.{ .role = .tool_result, .content = &content, .tool_call_id = "id-1" }};
    const tools = [_]model.ToolDefinition{.{ .name = "read", .description = "read a file", .parameters = schema.value }};
    const body = try openai.encodeRequest(std.testing.allocator, .{ .endpoint = "http://127.0.0.1/", .model_id = "test", .api_key = "" }, &messages, &tools);
    defer std.testing.allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("test", parsed.value.object.get("model").?.string);
    try std.testing.expectEqualStrings("id-1", parsed.value.object.get("messages").?.array.items[0].object.get("tool_call_id").?.string);
    try std.testing.expect(parsed.value.object.get("stream").?.bool);
}

test "OpenAI compatibility settings select request fields and replay requirements" {
    const a = std.testing.allocator;
    const empty_args = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    defer empty_args.deinit();
    const history = [_]model.Message{
        .{ .role = .assistant, .content = &.{.{ .tool_call = .{ .id = "call-1", .name = "read", .arguments = empty_args.value } }} },
        .{ .role = .tool_result, .tool_call_id = "call-1", .content = &.{.{ .text = "result" }} },
    };
    const normal = try openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .compat = .{ .max_tokens_field = .max_completion_tokens } }, &history, &.{});
    defer a.free(normal);
    const normal_json = try std.json.parseFromSlice(std.json.Value, a, normal, .{});
    defer normal_json.deinit();
    try std.testing.expect(normal_json.value.object.get("max_completion_tokens") != null);
    try std.testing.expect(normal_json.value.object.get("max_tokens") == null);
    try std.testing.expect(normal_json.value.object.get("tools") == null);
    try std.testing.expect(normal_json.value.object.get("stream_options").?.object.get("include_usage").?.bool);
    try std.testing.expect(normal_json.value.object.get("store") == null);
    try std.testing.expect(normal_json.value.object.get("messages").?.array.items[0].object.get("content").? == .null);

    const no_usage = try openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .compat = .{ .supports_usage_in_streaming = false } }, &.{}, &.{});
    defer a.free(no_usage);
    const no_usage_json = try std.json.parseFromSlice(std.json.Value, a, no_usage, .{});
    defer no_usage_json.deinit();
    try std.testing.expect(no_usage_json.value.object.get("stream_options") == null);

    const compatible = try openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .compat = .{ .max_tokens_field = .max_completion_tokens, .requires_non_null_assistant_content = true, .requires_tools_with_tool_history = true } }, &history, &.{});
    defer a.free(compatible);
    const compatible_json = try std.json.parseFromSlice(std.json.Value, a, compatible, .{});
    defer compatible_json.deinit();
    const first_message = compatible_json.value.object.get("messages").?.array.items[0];
    try std.testing.expectEqualStrings("", first_message.object.get("content").?.string);
    try std.testing.expectEqual(@as(usize, 0), compatible_json.value.object.get("tools").?.array.items.len);

    const store_request = try openai.encodeRequest(a, .{
        .endpoint = "unused",
        .model_id = "fixture",
        .api_key = "",
        .compat = .{ .supports_store = true },
    }, &.{}, &.{});
    defer a.free(store_request);
    const store_json = try std.json.parseFromSlice(std.json.Value, a, store_request, .{});
    defer store_json.deinit();
    try std.testing.expect(store_json.value.object.get("store").? == .bool);
    try std.testing.expect(!store_json.value.object.get("store").?.bool);
}

test "OpenAI compatibility handles tool result names and assistant bridge requirements" {
    const a = std.testing.allocator;
    const messages = [_]model.Message{
        .{ .role = .assistant, .content = &.{.{ .tool_call = .{ .id = "call", .name = "read", .arguments = .{ .object = .empty } } }} },
        .{ .role = .tool_result, .tool_call_id = "call", .tool_name = "read", .content = &.{.{ .text = "result" }} },
        .{ .role = .user, .content = &.{.{ .text = "follow-up" }} },
    };
    const config: openai.Config = .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .compat = .{ .requires_tool_result_name = true, .requires_assistant_after_tool_result = true } };
    const body = try openai.encodeRequest(a, config, &messages, &.{});
    defer a.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const wire = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), wire.len);
    try std.testing.expectEqualStrings("read", wire[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("assistant", wire[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("I have processed the tool results.", wire[2].object.get("content").?.string);
    try std.testing.expectEqualStrings("user", wire[3].object.get("role").?.string);

    const tool_only = [_]model.Message{messages[0]};
    const tool_body = try openai.encodeRequest(a, config, &tool_only, &.{});
    defer a.free(tool_body);
    const tool_parsed = try std.json.parseFromSlice(std.json.Value, a, tool_body, .{});
    defer tool_parsed.deinit();
    try std.testing.expectEqualStrings("", tool_parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string);
}

test "OpenAI clips output against projected system context on each request" {
    const a = std.testing.allocator;
    const old = try a.alloc(u8, 20000);
    defer a.free(old);
    @memset(old, 'x');
    const messages = [_]model.Message{
        .{ .role = .system, .content = &.{.{ .text = old }} },
        .{ .role = .system, .content = &.{.{ .text = "1234567" }}, .system_prompt_replace = true },
        .{ .role = .user, .content = &.{.{ .text = "1234567" }} },
    };
    for ([_]struct { window: u32, expected: i64 }{
        .{ .window = 0, .expected = 2000 },
        .{ .window = 5000, .expected = 900 },
        .{ .window = 4096, .expected = 1 },
    }) |case| {
        const body = try openai.encodeRequest(a, .{ .endpoint = "unused", .model_id = "fixture", .api_key = "", .max_tokens = 2000, .context_window = case.window }, &messages, &.{});
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, parsed.value.object.get("max_tokens").?.integer);
        try std.testing.expectEqual(@as(usize, 2), parsed.value.object.get("messages").?.array.items.len);
    }
}

test "multiple tool calls and multipart messages remain valid without leaks" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"n\\\":1}\"}},{\"index\":1,\"id\":\"c2\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"n\\\":2}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    const messages = [_]model.Message{.{ .role = .user, .content = &.{ .{ .text = "a" }, .{ .text = "b" } } }};
    const body = try openai.encodeRequest(std.testing.allocator, .{ .endpoint = "http://127.0.0.1", .model_id = "fixture", .api_key = "" }, &messages, &.{});
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"ab\"") != null);
}

test "OpenAI stop reason mapping matches pi and unsupported reasons fail closed" {
    const cases = [_]struct { value: []const u8, expected: model.StopReason }{
        .{ .value = "stop", .expected = .stop },
        .{ .value = "end", .expected = .stop },
        .{ .value = "length", .expected = .length },
        .{ .value = "tool_calls", .expected = .tool_use },
        .{ .value = "function_call", .expected = .tool_use },
        .{ .value = "content_filter", .expected = .error_response },
        .{ .value = "network_error", .expected = .error_response },
        .{ .value = "future_reason", .expected = .error_response },
    };
    for (cases) |case| {
        var capture: Capture = .{};
        defer capture.deinit();
        var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
        defer decoder.deinit();
        // Stage an incomplete call even for failed completions. Only a valid
        // tool-use finish may publish an executable call.
        if (case.expected == .tool_use or case.expected == .error_response) try decoder.feed(first);
        const delta = if (case.expected == .tool_use)
            "{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"7}\"}}]}"
        else
            "{}";
        const terminal = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"choices\":[{{\"index\":0,\"delta\":{s},\"finish_reason\":\"{s}\"}}]}}",
            .{ delta, case.value },
        );
        defer std.testing.allocator.free(terminal);
        try decoder.feed(terminal);
        try std.testing.expectEqual(@as(usize, 0), capture.finishes);
        try decoder.feed("[DONE]");
        try std.testing.expectEqual(case.expected, capture.reason.?);
        try std.testing.expectEqual(@as(usize, 1), capture.finishes);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.expected == .tool_use)), capture.calls);
    }
}

test "finish reason may be inferred only when explicitly configured" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    decoder.supports_finish_reason = false;
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":null}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(model.StopReason.stop, capture.reason.?);

    var strict_capture: Capture = .{};
    defer strict_capture.deinit();
    var strict = openai.Decoder.init(std.testing.allocator, strict_capture.sink());
    defer strict.deinit();
    try strict.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":null}]}");
    try std.testing.expectError(error.MissingFinishReason, strict.feed("[DONE]"));

    var calls_capture: Capture = .{};
    defer calls_capture.deinit();
    var calls = openai.Decoder.init(std.testing.allocator, calls_capture.sink());
    calls.supports_finish_reason = false;
    defer calls.deinit();
    try calls.feed(first);
    try calls.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"7}\"}}]}}]}");
    try std.testing.expectEqual(@as(usize, 0), calls_capture.calls);
    try calls.feed("[DONE]");
    try std.testing.expectEqual(model.StopReason.tool_use, calls_capture.reason.?);
    try std.testing.expectEqual(@as(usize, 1), calls_capture.calls);

    var incomplete_capture: Capture = .{};
    defer incomplete_capture.deinit();
    var incomplete = openai.Decoder.init(std.testing.allocator, incomplete_capture.sink());
    incomplete.supports_finish_reason = false;
    defer incomplete.deinit();
    try incomplete.feed(first);
    try incomplete.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 1), incomplete_capture.calls);
    try std.testing.expect(incomplete_capture.rejected);
    try std.testing.expectEqual(@as(usize, 1), incomplete_capture.finishes);

    var filtered_capture: Capture = .{};
    defer filtered_capture.deinit();
    var filtered = openai.Decoder.init(std.testing.allocator, filtered_capture.sink());
    filtered.supports_finish_reason = false;
    defer filtered.deinit();
    try filtered.feed(first);
    try filtered.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"content_filter\"}]}");
    try filtered.feed("[DONE]");
    try std.testing.expectEqual(model.StopReason.error_response, filtered_capture.reason.?);
    try std.testing.expectEqual(@as(usize, 0), filtered_capture.calls);
}

test "duplicate terminal choices and usage trailers are accepted but new data is rejected" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    const terminal = "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}";
    try decoder.feed(terminal);
    try decoder.feed(terminal);
    try decoder.feed("{\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2,\"total_tokens\":3}}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    var invalid = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer invalid.deinit();
    try invalid.feed(terminal);
    try std.testing.expectError(error.DataAfterFinish, invalid.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"late\"},\"finish_reason\":null}]}"));
}

test "empty post-finish deltas from OpenRouter are ignored" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\",\"reasoning\":null,\"tool_calls\":[]},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\",\"role\":\"assistant\"},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("{\"choices\":[],\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2,\"total_tokens\":3}}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
}

test "empty OpenRouter content chunks alongside reasoning emit no empty text deltas" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning\":\"We\"},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning\":\" need\"},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"answer\",\"reasoning\":null},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqualStrings("We need", capture.thinking.items);
    try std.testing.expectEqualStrings("answer", capture.text.items);
    try std.testing.expectEqual(@as(usize, 1), capture.text_deltas);
}

test "decoder accepts sparse or 1-based tool_calls wire indices without creating phantom empty slots" {
    const SparseCapture = struct {
        text: std.ArrayList(u8) = .empty,
        log: std.ArrayList(u8) = .empty,
        calls: usize = 0,
        finishes: usize = 0,
        reason: ?model.StopReason = null,
        fn sink(self: *@This()) model.EventSink {
            return .{ .context = self, .emit = emit };
        }
        fn emit(context: *anyopaque, event: model.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const a = std.testing.allocator;
            switch (event) {
                .text_delta => |t| try self.text.appendSlice(a, t),
                .tool_call_start => |s| try self.log.print(a, "start:{d}:{s}:{s}\n", .{ s.index, s.id, s.name }),
                .tool_call_end => |e| {
                    self.calls += 1;
                    try self.log.print(a, "end:{d}:{s}:{s}\n", .{ e.index, e.call.id, e.call.name });
                },
                .done => |r| {
                    self.finishes += 1;
                    self.reason = r;
                },
                else => {},
            }
        }
        fn deinit(self: *@This()) void {
            self.text.deinit(std.testing.allocator);
            self.log.deinit(std.testing.allocator);
        }
    };

    var capture: SparseCapture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    // Simulate a Responses-to-Chat proxy where output_index 0 was text and tool calls start at index 1 and 3.
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Checking...\"},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_a\",\"type\":\"function\",\"function\":{\"name\":\"ls\",\"arguments\":\"{\"}}]},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"}\"}}]},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":3,\"id\":\"call_b\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}]},\"finish_reason\":null}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);
    try std.testing.expectEqual(model.StopReason.tool_use, capture.reason.?);
    try std.testing.expectEqualStrings("Checking...", capture.text.items);
    try std.testing.expect(std.mem.indexOf(u8, capture.log.items, "start:0:call_a:ls\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture.log.items, "start:1:call_b:read\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture.log.items, "end:0:call_a:ls\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, capture.log.items, "end:1:call_b:read\n") != null);

    // A genuinely incomplete fragment on a non-zero wire index still fails with IncompleteToolCall.
    var bad_cap: SparseCapture = .{};
    defer bad_cap.deinit();
    var bad = openai.Decoder.init(std.testing.allocator, bad_cap.sink());
    defer bad.deinit();
    try bad.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":2,\"function\":{\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}");
    try bad.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
    try std.testing.expectError(error.IncompleteToolCall, bad.feed("[DONE]"));
}

const FakeServer = struct {
    io: std.Io,
    server: *std.Io.net.Server,
    response: []const u8,
    mode: enum { ok, status_error, wrong_content_type, no_done, stall } = .ok,
    status_body: []const u8 = "fixture failure",
    status: std.http.Status = .unauthorized,
    expected_authorization: []const u8 = "Bearer test-key",
    expected_headers: []const std.http.Header = &.{},
    absent: ?[]const u8 = null,
    fn run(self: *FakeServer) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var input_buffer: [16384]u8 = undefined;
        var output_buffer: [4096]u8 = undefined;
        var input = stream.reader(self.io, &input_buffer);
        var output = stream.writer(self.io, &output_buffer);
        var server = std.http.Server.init(&input.interface, &output.interface);
        var req = try server.receiveHead();
        if (req.head.method != .POST or !std.mem.eql(u8, req.head.target, "/v1/chat/completions")) return error.UnexpectedRequest;
        var auth_count: usize = 0;
        var auth_value: ?[]const u8 = null;
        var iterator = req.iterateHeaders();
        while (iterator.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
            auth_count += 1;
            auth_value = header.value;
        }
        if (auth_count != 1 or !std.mem.eql(u8, auth_value orelse "", self.expected_authorization)) return error.InvalidAuthorization;
        for (self.expected_headers) |expected| {
            var count: usize = 0;
            iterator = req.iterateHeaders();
            while (iterator.next()) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, expected.name)) continue;
                count += 1;
                if (!std.mem.eql(u8, header.value, expected.value)) return error.WrongCustomHeader;
            }
            if (count != 1) return error.MissingOrDuplicateCustomHeader;
        }
        if (self.absent) |needle| if (std.mem.indexOf(u8, req.head_buffer, needle) != null) return error.UnexpectedHeader;
        var body_buffer: [4096]u8 = undefined;
        const body_reader = req.readerExpectNone(&body_buffer);
        const body = try body_reader.allocRemaining(std.testing.allocator, .limited(1024 * 1024));
        defer std.testing.allocator.free(body);
        var request_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
        defer request_json.deinit();
        if (!request_json.value.object.get("stream").?.bool) return error.StreamNotRequested;
        switch (self.mode) {
            .status_error => return req.respond(self.status_body, .{ .status = self.status }),
            .wrong_content_type => return req.respond("{}", .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} }),
            .stall => {
                try self.io.sleep(.fromMilliseconds(30000), .awake);
                return;
            },
            else => {},
        }
        var streaming = try req.respondStreaming(&.{}, .{ .respond_options = .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
        } });
        // Every byte is its own flushed HTTP chunk: HTTP/SSE framing must not
        // assume chunk boundaries align with UTF-8, JSON tokens or lines.
        const payload = if (self.mode == .no_done) "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n" else self.response;
        for (payload) |byte| {
            try streaming.writer.writeByte(byte);
            try streaming.writer.flush();
        }
        try streaming.end();
    }
};

test "HTTP failures truncated streams and stalls return explicit errors without body capture" {
    const cases = [_]struct {
        mode: @FieldType(FakeServer, "mode"),
        expected: anyerror,
        status: ?std.http.Status = .ok,
        body: []const u8 = "",
    }{
        .{ .mode = .status_error, .expected = error.HttpRequestFailed, .status = .unauthorized, .body = "fixture failure" },
        .{ .mode = .status_error, .expected = error.HttpRequestFailed, .status = .too_many_requests, .body = "sensitive-key reflected by proxy" },
        .{ .mode = .wrong_content_type, .expected = error.InvalidContentType },
        .{ .mode = .no_done, .expected = error.TruncatedStream },
        .{ .mode = .stall, .expected = error.RequestTimeout, .status = null },
    };
    for (cases) |case| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(std.testing.io, .{ .reuse_address = true });
        defer server.deinit(std.testing.io);
        const endpoint = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()});
        defer std.testing.allocator.free(endpoint);
        var fake = FakeServer{ .io = std.testing.io, .server = &server, .response = "", .mode = case.mode, .status = case.status orelse .ok, .status_body = case.body };
        var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
        defer _ = task.cancel(std.testing.io) catch {};
        var capture: Capture = .{};
        defer capture.deinit();
        var client = openai.Client{ .io = std.testing.io, .config = .{
            .endpoint = endpoint,
            .api_key = "test-key",
            .model_id = "fixture",
            .timeout_ms = if (case.mode == .stall) 200 else 3000,
            .compat = .{ .supports_finish_reason = case.mode != .no_done },
        } };
        const messages = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
        try std.testing.expectError(case.expected, client.run(std.testing.allocator, &messages, &.{}, capture.sink()));
        try std.testing.expectEqual(case.status, client.status);
        try std.testing.expectEqual(@as(usize, 0), capture.finishes);
        if (case.mode == .stall) {
            try std.testing.expectError(error.Canceled, task.cancel(std.testing.io));
        } else {
            try task.await(std.testing.io);
        }
    }
}

test "late tool id buffers argument fragments until tool start" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"n\\\":\"}}]},\"finish_reason\":null}]}");
    try std.testing.expectEqual(@as(usize, 0), capture.fragments.items.len);
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"late\",\"function\":{\"arguments\":\"7}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 0), capture.fragments_before_start);
    try std.testing.expectEqualStrings("{\"n\":7}", capture.fragments.items);
}

test "local HTTP streaming accepts OpenAI request and emits deltas" {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const endpoint = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(endpoint);
    var fake = FakeServer{ .io = std.testing.io, .server = &server, .response = ": keepalive\r\n\r\ndata: {\"type\":\"ping\"}\r\n\r\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\",\"tool_calls\":null}}]}\r\n\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: {\"usage\":{\"total_tokens\":10},\"choices\":null}\n\ndata: [DONE]\n\n" };
    var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
    defer _ = task.cancel(std.testing.io) catch {};
    var capture: Capture = .{};
    defer capture.deinit();
    var client = openai.Client{ .io = std.testing.io, .config = .{ .endpoint = endpoint, .api_key = "test-key", .model_id = "fixture", .timeout_ms = 3000 } };
    const content = [_]model.Content{.{ .text = "hi" }};
    const messages = [_]model.Message{.{ .role = .user, .content = &content }};
    try client.run(std.testing.allocator, &messages, &.{}, capture.sink());
    try task.await(std.testing.io);
    try std.testing.expectEqualStrings("hello你好", capture.text.items);
    try std.testing.expectEqual(model.StopReason.stop, capture.reason.?);
}

test "configured OpenAI headers override authorization and are sent once" {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const endpoint = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(endpoint);
    var fake = FakeServer{
        .io = std.testing.io,
        .server = &server,
        .response = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
        .expected_authorization = "Token fixture",
        .expected_headers = &.{ .{ .name = "x-fixture", .value = "enabled" }, .{ .name = "accept", .value = "application/json" } },
        .absent = "Bearer test-key",
    };
    var task = try std.Io.concurrent(std.testing.io, FakeServer.run, .{&fake});
    defer _ = task.cancel(std.testing.io) catch {};
    var capture: Capture = .{};
    defer capture.deinit();
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = "Token fixture" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "x-fixture", .value = "enabled" },
    };
    var client = openai.Client{ .io = std.testing.io, .config = .{
        .endpoint = endpoint,
        .api_key = "test-key",
        .model_id = "fixture",
        .headers = &headers,
        .timeout_ms = 3000,
    } };
    const content = [_]model.Content{.{ .text = "hi" }};
    const messages = [_]model.Message{.{ .role = .user, .content = &content }};
    try client.run(std.testing.allocator, &messages, &.{}, capture.sink());
    try task.await(std.testing.io);
    try std.testing.expectEqualStrings("hello", capture.text.items);
    try std.testing.expectEqual(model.StopReason.stop, capture.reason.?);
}

test "OpenAI retry hints include transient connection failures but not auth errors" {
    var client = openai.Client{ .io = std.testing.io, .config = .{ .endpoint = "https://example.invalid", .model_id = "fixture", .api_key = "" } };
    for ([_]anyerror{
        error.UnknownHostName,
        error.ConnectionRefused,
        error.HttpConnectionClosing,
        error.TlsConnectionTruncated,
    }) |err| try std.testing.expect(client.retryHint(err).retryable);
    try std.testing.expect(!client.retryHint(error.InvalidCredential).retryable);
    client.status = .service_unavailable;
    try std.testing.expect(client.retryHint(error.HttpRequestFailed).retryable);
    client.status = .unauthorized;
    try std.testing.expect(!client.retryHint(error.HttpRequestFailed).retryable);
}

test "OpenAI client aborts stalled stream promptly on interrupt" {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{ .reuse_address = true });
    defer server.deinit(std.testing.io);
    const endpoint = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/chat/completions", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(endpoint);
    var fake = FakeServer{ .io = std.testing.io, .server = &server, .response = "", .mode = .stall };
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
    var client = openai.Client{
        .io = std.testing.io,
        .config = .{ .endpoint = endpoint, .api_key = "test-key", .model_id = "fixture", .timeout_ms = 5000 },
        .cancel = interrupt.cancel(),
    };
    const content = [_]model.Content{.{ .text = "hi" }};
    const messages = [_]model.Message{.{ .role = .user, .content = &content }};
    try std.testing.expectError(error.Canceled, client.run(std.testing.allocator, &messages, &.{}, capture.sink()));
    try trig_task.await(std.testing.io);
    try std.testing.expect(capture.reason == null);
}

test "OpenAI Chat Completions encodes reasoning_effort only when thinking_level != off" {
    const a = std.testing.allocator;
    const msgs = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
    const off_body = try openai.encodeRequest(a, .{ .endpoint = "http://127.0.0.1/v1/chat/completions", .model_id = "m", .api_key = "" }, &msgs, &.{});
    defer a.free(off_body);
    var off_parsed = try std.json.parseFromSlice(std.json.Value, a, off_body, .{});
    defer off_parsed.deinit();
    try std.testing.expect(off_parsed.value.object.get("reasoning_effort") == null);

    const max_body = try openai.encodeRequest(a, .{ .endpoint = "http://127.0.0.1/v1/chat/completions", .model_id = "m", .api_key = "", .thinking_level = .max }, &msgs, &.{});
    defer a.free(max_body);
    var max_parsed = try std.json.parseFromSlice(std.json.Value, a, max_body, .{});
    defer max_parsed.deinit();
    try std.testing.expectEqualStrings("high", max_parsed.value.object.get("reasoning_effort").?.string);
}

test "stream decoder accepts reasoning field aliases and emits one durable thinking block" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"first\"}}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":\" second\"}}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_text\":\" third\"}}]}");
    // Some gateways mirror the same delta under several names; it must render once.
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\" fourth\",\"reasoning\":\" fourth\"}}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"answer\"},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqualStrings("first second third fourth", capture.thinking.items);
    try std.testing.expectEqual(@as(usize, 1), capture.thinking_block_count);
    try std.testing.expectEqualStrings("first second third fourth", capture.thinking_blocks.items);
    try std.testing.expectEqualStrings("answer", capture.text.items);
    try std.testing.expectEqual(model.StopReason.stop, capture.reason.?);
}

test "stream decoder rejects malformed nested reasoning" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try std.testing.expectError(error.InvalidResponse, decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":{\"text\":42}}}]}"));
}

test "OpenAI Chat Completions omits unsigned reasoning during replay" {
    const a = std.testing.allocator;
    const messages = [_]model.Message{.{ .role = .assistant, .content = &.{
        .{ .thinking = .{ .text = "private thought" } },
        .{ .text = "answer" },
    } }};
    const body = try openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
    }, &messages, &.{});
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const message = parsed.value.object.get("messages").?.array.items[0];
    try std.testing.expectEqualStrings("answer", message.object.get("content").?.string);
    try std.testing.expect(message.object.get("reasoning") == null);
    try std.testing.expect(message.object.get("reasoning_content") == null);
}

test "chat gateway accepts nullable deltas, structured text and finish-only events" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(" ");
    try decoder.feed(
        \\{"choices":[{"delta":{"reasoning":{"text":"plan"},"content":null,"tool_calls":null}}]}
    );
    try decoder.feed(
        \\{"choices":[{"delta":{"content":[{"type":"text","text":"answer"}]}}]}
    );
    try decoder.feed(
        \\{"choices":[{"delta":null,"finish_reason":"stop"}]}
    );
    try decoder.feed(
        \\{"usage":{"total_tokens":7},"choices":null}
    );
    try decoder.feed(" [DONE] ");
    try std.testing.expectEqualStrings("plan", capture.thinking.items);
    try std.testing.expectEqualStrings("answer", capture.text.items);
    try std.testing.expectEqual(model.StopReason.stop, capture.reason.?);
}

test "null placeholders in streamed tool fragments do not change tool identity" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(first);
    try decoder.feed(
        \\{"choices":[{"delta":{"tool_calls":[{"index":0,"id":null,"type":null,"function":{"name":null,"arguments":"7}"}}]}}]}
    );
    try decoder.feed(
        \\{"choices":[{"finish_reason":"tool_calls"}]}
    );
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(i64, 7), capture.arg);
    try std.testing.expectEqual(@as(usize, 1), capture.calls);
}

test "gateway compatibility keeps malformed choices and ambiguous tool calls invalid" {
    const cases = [_]struct { frame: []const u8, stage: []const u8 }{
        .{ .frame = "{\"choices\":", .stage = "json" },
        .{ .frame = "{\"choices\":[{\"index\":1,\"delta\":{}}]}", .stage = "choices.index" },
        .{ .frame = "{\"choices\":[{\"message\":{},\"finish_reason\":\"stop\"}]}", .stage = "choices.delta" },
        .{ .frame = "{\"choices\":[{\"delta\":{\"content\":[{\"type\":\"text\",\"text\":false}]}}]}", .stage = "delta.content" },
        .{ .frame = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":null}]}}]}", .stage = "tool_calls.index" },
    };
    for (cases) |case| {
        var capture: Capture = .{};
        defer capture.deinit();
        var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
        defer decoder.deinit();
        try std.testing.expectError(error.InvalidResponse, decoder.feed(case.frame));
        try std.testing.expectEqualStrings(case.stage, decoder.stage);
        try std.testing.expectError(error.DecoderFailed, decoder.feed("[DONE]"));
        try std.testing.expectEqual(0, capture.calls);
    }
}

test "finish-only frames cannot override a previous stop reason" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"finish_reason\":\"stop\"}]}");
    try std.testing.expectError(error.DataAfterFinish, decoder.feed("{\"choices\":[{\"finish_reason\":\"tool_calls\"}]}"));
}

test "parallel tool deltas without indices use stable IDs even in reverse order" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(
        \\{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"read","arguments":"{\"n\":"}},{"id":"b","index":3,"function":{"name":"read","arguments":"{\"n\":"}}]}}]}
    );
    try decoder.feed(
        \\{"choices":[{"delta":{"tool_calls":[{"id":"b","function":{"name":"read","arguments":"2}"}},{"id":"a","index":0,"function":{"arguments":"1}"}}]},"finish_reason":"tool_calls"}]}
    );
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(2, capture.calls);
    try std.testing.expectEqual(2, capture.arg);
    try std.testing.expectEqualStrings("read", capture.tool_name[0..capture.tool_name_len]);
}

test "conflicting tool indices and IDs cannot coalesce calls" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed(first);
    try std.testing.expectError(error.DuplicateToolCallId, decoder.feed(
        \\{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_1","function":{"arguments":"7}"}}]}}]}
    ));
    try std.testing.expectEqual(0, capture.calls);
}

test "OpenAI Chat Completions supports sampling reasoning aliases and guarded extra_body" {
    const a = std.testing.allocator;
    const msgs = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};
    var extra = try std.json.parseFromSlice(std.json.Value, a,
        \\{"provider":{"only":["deepseek"],"allow_fallbacks":false},"transforms":["middle-out"],"model":"evil","messages":[],"stream":false,"stream_options":{"include_usage":false},"store":true,"max_tokens":1,"max_completion_tokens":1,"temperature":1.9,"top_p":0.5,"reasoning_effort":"low","tools":[],"tool_choice":"none","functions":[],"function_call":"none"}
    , .{});
    defer extra.deinit();
    const aliases: openai.ReasoningEffortAliases = .{ .off = "none", .low = "low", .high = "high", .max = "max", .xhigh = "max" };
    const body = try openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .thinking_level = .off,
        .temperature = 0.2,
        .top_p = 1.0,
        .reasoning_effort_aliases = aliases,
        .extra_body = extra.value,
    }, &msgs, &.{});
    defer a.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("m", obj.get("model").?.string);
    try std.testing.expect(obj.get("stream").?.bool);
    try std.testing.expectEqual(@as(usize, 1), obj.get("messages").?.array.items.len);
    try std.testing.expectEqual(@as(i64, 1024), obj.get("max_tokens").?.integer);
    try std.testing.expect(obj.get("max_completion_tokens") == null);
    try std.testing.expect(obj.get("store") == null);
    try std.testing.expect(obj.get("tools") == null);
    try std.testing.expect(obj.get("tool_choice") == null);
    try std.testing.expect(obj.get("functions") == null);
    try std.testing.expect(obj.get("function_call") == null);
    try std.testing.expectEqualStrings("none", obj.get("reasoning_effort").?.string);
    const temperature: f64 = switch (obj.get("temperature").?) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| try std.fmt.parseFloat(f64, s),
        else => return error.TestUnexpectedResult,
    };
    const top_p: f64 = switch (obj.get("top_p").?) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| try std.fmt.parseFloat(f64, s),
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(f64, 0.2), temperature);
    try std.testing.expectEqual(@as(f64, 1.0), top_p);
    const provider = obj.get("provider").?.object;
    try std.testing.expectEqualStrings("deepseek", provider.get("only").?.array.items[0].string);
    try std.testing.expect(!provider.get("allow_fallbacks").?.bool);
    try std.testing.expectEqualStrings("middle-out", obj.get("transforms").?.array.items[0].string);

    const max_body = try openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .thinking_level = .max,
        .reasoning_effort_aliases = aliases,
    }, &msgs, &.{});
    defer a.free(max_body);
    var max_parsed = try std.json.parseFromSlice(std.json.Value, a, max_body, .{});
    defer max_parsed.deinit();
    try std.testing.expectEqualStrings("max", max_parsed.value.object.get("reasoning_effort").?.string);
}

test "sparse ReasoningEffortAliases does not bleed across neighboring levels" {
    const sparse: openai.ReasoningEffortAliases = .{ .high = "very_high" };
    try std.testing.expect(sparse.resolve(.off) == null);
    try std.testing.expectEqualStrings("minimal", sparse.resolve(.minimal).?);
    try std.testing.expectEqualStrings("low", sparse.resolve(.low).?);
    try std.testing.expectEqualStrings("medium", sparse.resolve(.medium).?);
    try std.testing.expectEqualStrings("very_high", sparse.resolve(.high).?);
    try std.testing.expectEqualStrings("high", sparse.resolve(.xhigh).?);
    try std.testing.expectEqualStrings("high", sparse.resolve(.max).?);
}

test "encodeRequest validates sampling, case-insensitive managed fields, and extra_body safety" {
    const a = std.testing.allocator;
    const msgs = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};

    try std.testing.expectError(error.InvalidTemperature, openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .temperature = 2.5,
    }, &msgs, &.{}));
    try std.testing.expectError(error.InvalidTemperature, openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .temperature = std.math.nan(f64),
    }, &msgs, &.{}));
    try std.testing.expectError(error.InvalidTopP, openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .top_p = 1.5,
    }, &msgs, &.{}));

    // Case-insensitive managed keys must not leak into the request body.
    var mixed_case = try std.json.parseFromSlice(std.json.Value, a,
        \\{"Model":"evil","Tools":[],"Reasoning_Effort":"none","custom_flag":true}
    , .{});
    defer mixed_case.deinit();
    const encoded = try openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .extra_body = mixed_case.value,
    }, &msgs, &.{});
    defer a.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("Model") == null);
    try std.testing.expect(parsed.value.object.get("Tools") == null);
    try std.testing.expect(parsed.value.object.get("Reasoning_Effort") == null);
    try std.testing.expect(parsed.value.object.get("custom_flag").?.bool);

    // Malformed .number_string tokens (including Zig/non-JSON syntax like +1, 1_0, 01) are rejected,
    // while valid RFC 8259 JSON numbers (including large exponents like 1e400) are accepted.
    for ([_][]const u8{ "not-a-number", "+1", "1_0", "01", ".5", "1.", "NaN", " 1" }) |bad_tok| {
        var bad_obj: std.json.ObjectMap = .empty;
        defer bad_obj.deinit(a);
        try bad_obj.put(a, "bad_num", .{ .number_string = bad_tok });
        try std.testing.expectError(error.InvalidExtraBody, openai.encodeRequest(a, .{
            .endpoint = "http://127.0.0.1/v1/chat/completions",
            .model_id = "m",
            .api_key = "",
            .extra_body = .{ .object = bad_obj },
        }, &msgs, &.{}));
    }
    for ([_][]const u8{ "0", "-0.25e-10", "1e400" }) |good_tok| {
        var good_obj: std.json.ObjectMap = .empty;
        defer good_obj.deinit(a);
        try good_obj.put(a, "big_num", .{ .number_string = good_tok });
        const ok_body = try openai.encodeRequest(a, .{
            .endpoint = "http://127.0.0.1/v1/chat/completions",
            .model_id = "m",
            .api_key = "",
            .extra_body = .{ .object = good_obj },
        }, &msgs, &.{});
        defer a.free(ok_body);
        try std.testing.expect(std.mem.indexOf(u8, ok_body, good_tok) != null);
    }
}

test "post-finish empty structured content and reasoning deltas are accepted while late text is rejected" {
    var capture: Capture = .{};
    defer capture.deinit();
    var decoder = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer decoder.deinit();
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":[],\"reasoning\":{\"text\":\"\"}},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"text\",\"text\":\"\"}]},\"finish_reason\":\"stop\"}]}");
    try decoder.feed("[DONE]");
    try std.testing.expectEqual(@as(usize, 1), capture.finishes);

    var late_content = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer late_content.deinit();
    try late_content.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try std.testing.expectError(error.DataAfterFinish, late_content.feed("{\"choices\":[{\"index\":0,\"delta\":{\"content\":[{\"type\":\"text\",\"text\":\"late\"}]},\"finish_reason\":\"stop\"}]}"));

    var late_reasoning = openai.Decoder.init(std.testing.allocator, capture.sink());
    defer late_reasoning.deinit();
    try late_reasoning.feed("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try std.testing.expectError(error.DataAfterFinish, late_reasoning.feed("{\"choices\":[{\"index\":0,\"delta\":{\"reasoning\":{\"text\":\"late\"}},\"finish_reason\":\"stop\"}]}"));
}

test "openai completions gates prompt_cache_key and retention independently and honors prompt_cache=false" {
    const a = std.testing.allocator;
    const msgs = [_]model.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }} }};

    // Disabled by default for generic relays so strict third-party endpoints never receive unknown keys.
    const relay_body = try openai.encodeRequest(a, .{
        .endpoint = "http://127.0.0.1/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .prompt_cache_key = "zpi-1234",
        .prompt_cache_retention = "24h",
    }, &msgs, &.{});
    defer a.free(relay_body);
    var relay_parsed = try std.json.parseFromSlice(std.json.Value, a, relay_body, .{});
    defer relay_parsed.deinit();
    try std.testing.expect(relay_parsed.value.object.get("prompt_cache_key") == null);
    try std.testing.expect(relay_parsed.value.object.get("prompt_cache_retention") == null);

    // Key-only relay emits prompt_cache_key without forcing prompt_cache_retention.
    const key_only_body = try openai.encodeRequest(a, .{
        .endpoint = "https://relay.example/v1/chat/completions",
        .model_id = "m",
        .api_key = "",
        .prompt_cache_key = "zpi-1234",
        .prompt_cache_retention = "24h",
        .compat = .{ .supports_prompt_cache_key = true, .supports_prompt_cache_retention = false },
    }, &msgs, &.{});
    defer a.free(key_only_body);
    var key_only = try std.json.parseFromSlice(std.json.Value, a, key_only_body, .{});
    defer key_only.deinit();
    try std.testing.expectEqualStrings("zpi-1234", key_only.value.object.get("prompt_cache_key").?.string);
    try std.testing.expect(key_only.value.object.get("prompt_cache_retention") == null);

    // Both enabled: emits both and suppresses extra_body duplicates.
    var dup_extra = try std.json.parseFromSlice(std.json.Value, a,
        \\{"prompt_cache_key":"override","prompt_cache_retention":"in_memory","keep":1}
    , .{});
    defer dup_extra.deinit();
    const oai_body = try openai.encodeRequest(a, .{
        .endpoint = "https://api.openai.com/v1/chat/completions",
        .model_id = "gpt-5",
        .api_key = "",
        .prompt_cache_key = "zpi-1234",
        .prompt_cache_retention = "24h",
        .extra_body = dup_extra.value,
        .compat = .{ .supports_prompt_cache_key = true, .supports_prompt_cache_retention = true },
    }, &msgs, &.{});
    defer a.free(oai_body);
    var oai_parsed = try std.json.parseFromSlice(std.json.Value, a, oai_body, .{});
    defer oai_parsed.deinit();
    try std.testing.expectEqualStrings("zpi-1234", oai_parsed.value.object.get("prompt_cache_key").?.string);
    try std.testing.expectEqualStrings("24h", oai_parsed.value.object.get("prompt_cache_retention").?.string);
    try std.testing.expectEqual(@as(i64, 1), oai_parsed.value.object.get("keep").?.integer);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, oai_body, "\"prompt_cache_key\""));

    // prompt_cache = false suppresses both Zpi-managed AND extra_body cache keys.
    const disabled_body = try openai.encodeRequest(a, .{
        .endpoint = "https://api.openai.com/v1/chat/completions",
        .model_id = "gpt-5",
        .api_key = "",
        .prompt_cache = false,
        .prompt_cache_key = "zpi-1234",
        .prompt_cache_retention = "24h",
        .extra_body = dup_extra.value,
        .compat = .{ .supports_prompt_cache_key = true, .supports_prompt_cache_retention = true },
    }, &msgs, &.{});
    defer a.free(disabled_body);
    var off_parsed = try std.json.parseFromSlice(std.json.Value, a, disabled_body, .{});
    defer off_parsed.deinit();
    try std.testing.expect(off_parsed.value.object.get("prompt_cache_key") == null);
    try std.testing.expect(off_parsed.value.object.get("prompt_cache_retention") == null);
    try std.testing.expectEqual(@as(i64, 1), off_parsed.value.object.get("keep").?.integer);
}
