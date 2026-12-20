//! Built-in planning & interaction tools: structured `todo` task tracking and
//! interactive `ask_user` clarification prompts.
const std = @import("std");
const zpi = @import("zpi");
const agent = zpi.agent;
const model = zpi.model;

pub const TodoStatus = enum {
    pending,
    in_progress,
    completed,
    cancelled,

    pub fn parse(raw: []const u8) ?TodoStatus {
        if (std.mem.eql(u8, raw, "pending")) return .pending;
        if (std.mem.eql(u8, raw, "in_progress")) return .in_progress;
        if (std.mem.eql(u8, raw, "completed")) return .completed;
        if (std.mem.eql(u8, raw, "cancelled") or std.mem.eql(u8, raw, "canceled")) return .cancelled;
        return null;
    }

    pub fn glyph(self: TodoStatus) []const u8 {
        return switch (self) {
            .pending => "[ ]",
            .in_progress => "[~]",
            .completed => "[x]",
            .cancelled => "[-]",
        };
    }
};

pub const TodoItem = struct {
    id: []u8,
    content: []u8,
    status: TodoStatus,

    fn deinit(self: TodoItem, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.content);
    }
};

pub const TodoStore = struct {
    pub const max_items: usize = 64;
    pub const max_content_bytes: usize = 512;

    mutex: std.Io.Mutex = .init,
    items: std.ArrayList(TodoItem) = .empty,

    pub fn deinit(self: *TodoStore, a: std.mem.Allocator) void {
        for (self.items.items) |item| item.deinit(a);
        self.items.deinit(a);
    }

    pub fn clear(self: *TodoStore, io: std.Io, a: std.mem.Allocator) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |item| item.deinit(a);
        self.items.clearRetainingCapacity();
    }

    pub fn replaceFromValue(self: *TodoStore, io: std.Io, a: std.mem.Allocator, list_val: std.json.Value) !void {
        if (list_val != .array) return error.ExpectedTodoArray;
        if (list_val.array.items.len > max_items) return error.TooManyTodos;

        var staged: std.ArrayList(TodoItem) = .empty;
        errdefer {
            for (staged.items) |item| item.deinit(a);
            staged.deinit(a);
        }
        for (list_val.array.items, 0..) |entry, idx| {
            if (entry != .object) return error.ExpectedTodoObject;
            const content_val = entry.object.get("content") orelse return error.MissingArgument;
            if (content_val != .string or content_val.string.len == 0 or content_val.string.len > max_content_bytes) return error.InvalidTodoContent;
            const status_str = if (entry.object.get("status")) |sv| blk: {
                if (sv != .string) return error.InvalidTodoStatus;
                break :blk sv.string;
            } else "pending";
            const status = TodoStatus.parse(status_str) orelse return error.InvalidTodoStatus;
            const id_owned = if (entry.object.get("id")) |iv| blk: {
                if (iv != .string or iv.string.len == 0 or iv.string.len > 64) return error.InvalidTodoId;
                break :blk try a.dupe(u8, iv.string);
            } else try std.fmt.allocPrint(a, "{d}", .{idx + 1});
            errdefer a.free(id_owned);
            const content_owned = try a.dupe(u8, content_val.string);
            try staged.append(a, .{ .id = id_owned, .content = content_owned, .status = status });
        }

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.items.items) |item| item.deinit(a);
        self.items.deinit(a);
        self.items = staged;
    }

    pub const Snapshot = struct {
        id: []u8,
        content: []u8,
        status: []const u8,
    };

    pub fn count(self: *TodoStore, io: std.Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.items.items.len;
    }

    pub fn snapshotAlloc(self: *TodoStore, io: std.Io, a: std.mem.Allocator) ![]Snapshot {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const out = try a.alloc(Snapshot, self.items.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |s| {
                a.free(s.id);
                a.free(s.content);
            }
            a.free(out);
        }
        for (self.items.items) |item| {
            const id_copy = try a.dupe(u8, item.id);
            errdefer a.free(id_copy);
            const content_copy = try a.dupe(u8, item.content);
            out[built] = .{
                .id = id_copy,
                .content = content_copy,
                .status = @tagName(item.status),
            };
            built += 1;
        }
        return out;
    }

    pub fn freeSnapshots(a: std.mem.Allocator, list: []Snapshot) void {
        for (list) |item| {
            a.free(item.id);
            a.free(item.content);
        }
        a.free(list);
    }

    pub fn formatListAlloc(self: *TodoStore, io: std.Io, a: std.mem.Allocator) ![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) return a.dupe(u8, "No active tasks.");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var done: usize = 0;
        var active: usize = 0;
        for (self.items.items) |item| {
            if (item.status == .completed) done += 1;
            if (item.status != .cancelled) active += 1;
        }
        try out.print(a, "Tasks ({d}/{d} completed)\n", .{ done, active });
        for (self.items.items) |item| {
            try out.print(a, "  {s} {s}: {s}\n", .{ item.status.glyph(), item.id, item.content });
        }
        return out.toOwnedSlice(a);
    }

    pub fn formatFooterSummary(self: *TodoStore, io: std.Io, buf: []u8) []const u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len == 0) return "";
        var done: usize = 0;
        var active: usize = 0;
        var current: ?[]const u8 = null;
        for (self.items.items) |item| {
            if (item.status == .completed) done += 1;
            if (item.status != .cancelled) active += 1;
            if (item.status == .in_progress and current == null) current = item.content;
        }
        if (active == 0) return "";
        if (current) |label| {
            const clip = utf8PrefixMaxBytes(label, 36);
            return std.fmt.bufPrint(buf, "tasks {d}/{d}: {s}", .{ done, active, clip }) catch "";
        }
        return std.fmt.bufPrint(buf, "tasks {d}/{d}", .{ done, active }) catch "";
    }
};

fn utf8PrefixMaxBytes(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            if (i + 1 > max_bytes) break;
            i += 1;
            continue;
        };
        if (i + seq_len > text.len or i + seq_len > max_bytes) break;
        i += seq_len;
    }
    return text[0..i];
}

pub const AskQuestion = struct {
    question: []const u8,
    options: []const []const u8 = &.{},
    allow_other: bool = true,
};

pub const AskUserFn = *const fn (?*anyopaque, AskQuestion, std.mem.Allocator, ?model.Cancel) anyerror!?[]u8;

pub const TodoToolContext = struct {
    gpa: std.mem.Allocator,
    store: *TodoStore,
};

pub const AskToolContext = struct {
    ask_fn: ?AskUserFn = null,
    ask_context: ?*anyopaque = null,
};

pub fn makeTodoTool(a: std.mem.Allocator, ctx: *TodoToolContext) !agent.Tool {
    const schema_json =
        \\{"type":"object","properties":{"todos":{"type":"array","maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string"},"content":{"type":"string"},"status":{"type":"string","enum":["pending","in_progress","completed","cancelled"]}},"required":["content"],"additionalProperties":false}}},"additionalProperties":false}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, schema_json, .{ .allocate = .alloc_always });
    return .{
        .definition = .{
            .name = "todo",
            .description = "Track multi-step tasks for the current session. Pass the full `todos` array to create or update the checklist and show the fullscreen Tasks drawer. Pass an empty `todos` array to clear it and close the drawer. Call with `{}` to read the current checklist.",
            .parameters = parsed,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .context = ctx,
        .execute = executeTodo,
    };
}

pub fn makeAskUserTool(a: std.mem.Allocator, ctx: *AskToolContext) !agent.Tool {
    const schema_json =
        \\{"type":"object","properties":{"question":{"type":"string","minLength":1,"maxLength":1024},"options":{"type":"array","maxItems":6,"items":{"type":"string","minLength":1,"maxLength":200}},"allowOther":{"type":"boolean"}},"required":["question"],"additionalProperties":false}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, schema_json, .{ .allocate = .alloc_always });
    return .{
        .definition = .{
            .name = "ask_user",
            .description = "Ask the interactive user a concise clarifying question with optional choices. Returns their selected answer; unavailable in headless/non-interactive runs.",
            .parameters = parsed,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .context = ctx,
        .execute = executeAskUser,
    };
}

fn executeTodo(raw_ctx: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const tctx: *TodoToolContext = @ptrCast(@alignCast(raw_ctx.?));
    if (args != .object) return error.ExpectedObject;
    if (args.object.get("todos")) |list_val| {
        try tctx.store.replaceFromValue(ctx.io, tctx.gpa, list_val);
    }
    const text = try tctx.store.formatListAlloc(ctx.io, ctx.allocator);
    return .{ .text = text };
}

fn executeAskUser(raw_ctx: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const actx: *AskToolContext = @ptrCast(@alignCast(raw_ctx.?));
    if (args != .object) return error.ExpectedObject;
    const q_val = args.object.get("question") orelse return error.MissingArgument;
    if (q_val != .string or q_val.string.len == 0 or q_val.string.len > 1024) return error.InvalidQuestion;

    var opts: std.ArrayList([]const u8) = .empty;
    defer opts.deinit(ctx.allocator);
    if (args.object.get("options")) |ov| {
        if (ov != .array or ov.array.items.len > 6) return error.InvalidOptions;
        for (ov.array.items) |item| {
            if (item != .string or item.string.len == 0 or item.string.len > 200) return error.InvalidOptions;
            try opts.append(ctx.allocator, item.string);
        }
    }
    const allow_other = if (args.object.get("allowOther")) |av| blk: {
        if (av != .bool) return error.ExpectedBoolean;
        break :blk av.bool;
    } else true;

    const ask_fn = actx.ask_fn orelse {
        return .{
            .text = "ask_user is unavailable in non-interactive mode. Proceed with reasonable defaults and state your assumptions clearly.",
            .is_error = true,
        };
    };
    const answer = (try ask_fn(actx.ask_context, .{
        .question = q_val.string,
        .options = opts.items,
        .allow_other = allow_other,
    }, ctx.allocator, ctx.cancel)) orelse {
        return .{ .text = "User dismissed the question without answering.", .is_error = true };
    };
    return .{ .text = try std.fmt.allocPrint(ctx.allocator, "User answered: {s}", .{answer}) };
}

test "TodoStore updates, formats list and footer summary cleanly" {
    const a = std.testing.allocator;
    var store: TodoStore = .{};
    defer store.deinit(a);
    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"id":"1","content":"Parse config","status":"completed"},{"id":"2","content":"Wire footer","status":"in_progress"},{"id":"3","content":"Add tests","status":"pending"}]
    , .{});
    defer parsed.deinit();
    try store.replaceFromValue(std.testing.io, a, parsed.value);
    const list = try store.formatListAlloc(std.testing.io, a);
    defer a.free(list);
    try std.testing.expect(std.mem.indexOf(u8, list, "Tasks (1/3 completed)") != null);
    try std.testing.expect(std.mem.indexOf(u8, list, "[~] 2: Wire footer") != null);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("tasks 1/3: Wire footer", store.formatFooterSummary(std.testing.io, &buf));

    var cleared = try std.json.parseFromSlice(std.json.Value, a, "[]", .{});
    defer cleared.deinit();
    try store.replaceFromValue(std.testing.io, a, cleared.value);
    try std.testing.expectEqual(@as(usize, 0), store.count(std.testing.io));
    try std.testing.expectEqualStrings("", store.formatFooterSummary(std.testing.io, &buf));
}

test "TodoStore footer summary truncates CJK labels on valid UTF-8 boundaries" {
    const a = std.testing.allocator;
    var store: TodoStore = .{};
    defer store.deinit(a);
    const payloads = [_][]const u8{
        \\[{"id":"a1","content":"实验A：全部完成后观察抽屉是否自动收起","status":"in_progress"}]
        ,
        \\[{"id":"1","content":"获取官网文档 zpi.yuchu.me，梳理声明的功能清单","status":"in_progress"}]
        ,
    };
    var buf: [96]u8 = undefined;
    for (payloads) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        try store.replaceFromValue(std.testing.io, a, parsed.value);
        const summary = store.formatFooterSummary(std.testing.io, &buf);
        try std.testing.expect(summary.len > 0);
        try std.testing.expect(std.unicode.utf8ValidateSlice(summary));
    }
}
