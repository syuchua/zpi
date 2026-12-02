//! Adapt initialized MCP clients into ordinary agent tools (tools, resources,
//! live progress updates) and `/mcp:<server>:<prompt>` slash prompt commands.
const std = @import("std");
const agent = @import("agent");
const mcp = @import("mcp");

const max_output_bytes: usize = 50 * 1024;
const max_tools_per_server: usize = 128;
const max_prompts_per_server: usize = 128;

pub const PromptArg = struct {
    name: []const u8,
    description: []const u8 = "",
    required: bool = false,
};

pub const DiscoveredPrompt = struct {
    client: *mcp.Client,
    server: []const u8,
    command_name: []const u8,
    remote_name: []const u8,
    description: []const u8 = "",
    arguments: []const PromptArg = &.{},
};

pub const Entry = struct {
    client: *mcp.Client,
    remote_name: []const u8,

    const ProgressBridge = struct {
        ctx: agent.ToolContext,

        fn emit(raw: *anyopaque, ev: mcp.ProgressEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const on_update = self.ctx.on_update orelse return;

            var pct: ?u8 = null;
            if (ev.total) |tot| {
                if (tot > 0) {
                    const clamped = @max(@as(f64, 0), @min(@as(f64, 100), (ev.progress * 100.0) / tot));
                    pct = @intFromFloat(@round(clamped));
                }
            }

            var text_buf: [256]u8 = undefined;
            const summary = if (pct) |p| blk: {
                if (ev.message) |m| if (m.len > 0) {
                    break :blk std.fmt.bufPrint(&text_buf, "[progress {d}%] {s}", .{ p, m[0..@min(m.len, 180)] }) catch "[progress]";
                };
                break :blk std.fmt.bufPrint(&text_buf, "[progress {d}%]", .{p}) catch "[progress]";
            } else blk: {
                if (ev.message) |m| if (m.len > 0) {
                    break :blk std.fmt.bufPrint(&text_buf, "[progress {d:.0}] {s}", .{ ev.progress, m[0..@min(m.len, 180)] }) catch "[progress]";
                };
                break :blk std.fmt.bufPrint(&text_buf, "[progress {d:.0}]", .{ev.progress}) catch "[progress]";
            };

            var prog_obj: std.json.ObjectMap = .empty;
            prog_obj.put(self.ctx.allocator, "progress", .{ .float = ev.progress }) catch {};
            if (ev.total) |tot| prog_obj.put(self.ctx.allocator, "total", .{ .float = tot }) catch {};
            if (pct) |p| prog_obj.put(self.ctx.allocator, "percent", .{ .integer = p }) catch {};
            if (ev.message) |m| if (m.len > 0) {
                if (self.ctx.allocator.dupe(u8, m[0..@min(m.len, 180)])) |dm| {
                    prog_obj.put(self.ctx.allocator, "message", .{ .string = dm }) catch {};
                } else |_| {}
            };
            var details_obj: std.json.ObjectMap = .empty;
            details_obj.put(self.ctx.allocator, "mcpProgress", .{ .object = prog_obj }) catch {};
            const dup_text = self.ctx.allocator.dupe(u8, summary) catch return;
            on_update(self.ctx.update_context, .{
                .text = dup_text,
                .details = .{ .object = details_obj },
            }) catch {};
        }
    };

    pub fn execute(context: ?*anyopaque, ctx: agent.ToolContext, arguments: std.json.Value) anyerror!agent.ToolResult {
        const self: *Entry = @ptrCast(@alignCast(context.?));
        var bridge: ProgressBridge = .{ .ctx = ctx };
        const progress_sink: ?mcp.ProgressSink = if (ctx.on_update != null) .{
            .context = &bridge,
            .emit = ProgressBridge.emit,
        } else null;

        var reply = self.client.callToolWithProgress(self.remote_name, arguments, progress_sink) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (err == error.InvalidMcpToolArguments or err == error.McpRequestTooLarge or err == error.McpNotReady) return err;
            // A transport or RPC error does not establish whether the tool ran.
            return error.Canceled;
        };
        defer reply.deinit();
        const result = reply.result();
        if (result != .object) return error.InvalidMcpToolResult;
        const content = field(result, "content");
        if (content != .array or content.array.items.len > 256) return error.Canceled;
        var text: std.ArrayList(u8) = .empty;
        for (content.array.items) |block| {
            if (block != .object) return error.Canceled;
            const kind = field(block, "type");
            if (kind != .string) return error.Canceled;
            if (std.mem.eql(u8, kind.string, "text")) {
                const part = field(block, "text");
                if (part != .string) return error.Canceled;
                try appendBoundedLine(ctx.allocator, &text, part.string);
            } else if (std.mem.eql(u8, kind.string, "resource")) {
                const res = field(block, "resource");
                if (res != .object) return error.Canceled;
                const r_text = field(res, "text");
                if (r_text == .string) {
                    try appendBoundedLine(ctx.allocator, &text, r_text.string);
                } else if (field(res, "blob") == .string) {
                    const uri = if (field(res, "uri") == .string) field(res, "uri").string else "(resource)";
                    const note = try std.fmt.allocPrint(ctx.allocator, "[binary resource: {s}]", .{uri});
                    try appendBoundedLine(ctx.allocator, &text, note);
                } else return error.UnsupportedMcpToolContent;
            } else return error.UnsupportedMcpToolContent;
        }
        const failure = field(result, "isError");
        if (failure != .null and failure != .bool) return error.Canceled;
        return .{ .text = if (text.items.len > 0) try text.toOwnedSlice(ctx.allocator) else try ctx.allocator.dupe(u8, "(no text content)"), .is_error = failure == .bool and failure.bool };
    }
};

const ResourceEntry = struct {
    client: *mcp.Client,
    kind: enum { list, read },

    fn execute(context: ?*anyopaque, ctx: agent.ToolContext, arguments: std.json.Value) anyerror!agent.ToolResult {
        const self: *ResourceEntry = @ptrCast(@alignCast(context.?));
        return switch (self.kind) {
            .list => executeListResources(self.client, ctx.allocator),
            .read => executeReadResource(self.client, ctx.allocator, arguments),
        };
    }
};

fn executeListResources(client: *mcp.Client, a: std.mem.Allocator) !agent.ToolResult {
    const paged = client.listResourcesAll(a) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .text = try std.fmt.allocPrint(a, "Failed to list MCP resources: {s}", .{@errorName(err)}), .is_error = true };
    };
    defer paged.deinit();

    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (paged.pages) |page| {
        const resources = field(page.result(), "resources");
        if (resources != .array) continue;
        for (resources.array.items) |item| {
            if (item != .object) continue;
            const uri = field(item, "uri");
            if (uri != .string or uri.string.len == 0) continue;
            const name = if (field(item, "name") == .string) field(item, "name").string else "";
            const mime = if (field(item, "mimeType") == .string) field(item, "mimeType").string else "";
            const desc = if (field(item, "description") == .string) field(item, "description").string else "";
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(a, uri.string);
            if (name.len > 0) try line.print(a, "  ({s})", .{name});
            if (mime.len > 0) try line.print(a, "  [{s}]", .{mime});
            if (desc.len > 0) try line.print(a, " — {s}", .{desc[0..@min(desc.len, 160)]});
            appendBoundedLine(a, &out, line.items) catch break;
            count += 1;
        }
    }

    // Best-effort include URI templates when supported.
    if (client.listResourceTemplatesAll(a)) |tpl_pages| {
        defer tpl_pages.deinit();
        for (tpl_pages.pages) |page| {
            const templates = field(page.result(), "resourceTemplates");
            if (templates != .array) continue;
            for (templates.array.items) |item| {
                if (item != .object) continue;
                const tpl = field(item, "uriTemplate");
                if (tpl != .string or tpl.string.len == 0) continue;
                const name = if (field(item, "name") == .string) field(item, "name").string else "";
                var line: std.ArrayList(u8) = .empty;
                try line.print(a, "template: {s}", .{tpl.string});
                if (name.len > 0) try line.print(a, "  ({s})", .{name});
                appendBoundedLine(a, &out, line.items) catch break;
                count += 1;
            }
        }
    } else |_| {}

    if (count == 0) {
        return .{ .text = try a.dupe(u8, "(no resources available)") };
    }
    return .{ .text = try out.toOwnedSlice(a) };
}

fn executeReadResource(client: *mcp.Client, a: std.mem.Allocator, arguments: std.json.Value) !agent.ToolResult {
    if (arguments != .object) return error.InvalidMcpResourceUri;
    const uri_val = arguments.object.get("uri") orelse return .{ .text = try a.dupe(u8, "Missing required argument: uri"), .is_error = true };
    if (uri_val != .string or uri_val.string.len == 0) return .{ .text = try a.dupe(u8, "Invalid resource uri"), .is_error = true };

    var reply = client.readResource(uri_val.string) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .text = try std.fmt.allocPrint(a, "Failed to read MCP resource: {s}", .{@errorName(err)}), .is_error = true };
    };
    defer reply.deinit();

    const contents = field(reply.result(), "contents");
    if (contents != .array) return .{ .text = try a.dupe(u8, "(empty resource)"), .is_error = false };

    var out: std.ArrayList(u8) = .empty;
    for (contents.array.items) |item| {
        if (item != .object) continue;
        const text_val = field(item, "text");
        if (text_val == .string) {
            appendBoundedLine(a, &out, text_val.string) catch return error.McpToolOutputTooLarge;
            continue;
        }
        const blob_val = field(item, "blob");
        if (blob_val == .string) {
            const mime = if (field(item, "mimeType") == .string) field(item, "mimeType").string else "application/octet-stream";
            const note = try std.fmt.allocPrint(a, "[binary resource: {s}, {d} base64 bytes]", .{ mime, blob_val.string.len });
            appendBoundedLine(a, &out, note) catch return error.McpToolOutputTooLarge;
        }
    }
    return .{ .text = if (out.items.len > 0) try out.toOwnedSlice(a) else try a.dupe(u8, "(empty resource)") };
}

/// Combines all paginated `tools/list` replies into agent tool definitions.
/// Metadata and dispatch entries are owned by the invocation arena.
pub fn combinePages(
    a: std.mem.Allocator,
    client: *mcp.Client,
    server: []const u8,
    definitions: []const agent.Tool,
    pages: []const mcp.Reply,
) ![]const agent.Tool {
    if (!mcp.validToolName(server)) return error.InvalidMcpServerName;
    var result: std.ArrayList(agent.Tool) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, definitions);

    var added: usize = 0;
    for (pages) |page| {
        try appendListingTools(a, client, server, page.result(), &result, &added);
    }
    return result.toOwnedSlice(a);
}

/// Combines a single `tools/list` result object into agent tool definitions.
/// Rejects single-page callers that accidentally pass an unfollowed `nextCursor`.
pub fn combine(a: std.mem.Allocator, client: *mcp.Client, server: []const u8, definitions: []const agent.Tool, listing: std.json.Value) ![]const agent.Tool {
    if (!mcp.validToolName(server)) return error.InvalidMcpServerName;
    if (listing != .object) return error.InvalidMcpTools;
    if (listing.object.get("nextCursor")) |nc| {
        if (nc != .null and !(nc == .string and nc.string.len == 0)) return error.UnsupportedMcpPagination;
    }
    var result: std.ArrayList(agent.Tool) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, definitions);
    var added: usize = 0;
    try appendListingTools(a, client, server, listing, &result, &added);
    return result.toOwnedSlice(a);
}

fn appendListingTools(
    a: std.mem.Allocator,
    client: *mcp.Client,
    server: []const u8,
    listing: std.json.Value,
    result: *std.ArrayList(agent.Tool),
    added: *usize,
) !void {
    const tools = field(listing, "tools");
    if (tools != .array) return error.InvalidMcpTools;
    for (tools.array.items) |remote| {
        if (added.* >= max_tools_per_server) return error.TooManyMcpTools;
        const name_value = field(remote, "name");
        const description_value = field(remote, "description");
        const schema = field(remote, "inputSchema");
        if (name_value != .string or !mcp.validToolName(name_value.string) or schema != .object) return error.InvalidMcpTools;
        if (description_value != .null and (description_value != .string or description_value.string.len > 4096)) return error.InvalidMcpTools;
        agent.schema.validateDefinition(a, schema) catch return error.InvalidMcpTools;
        const object_type = field(schema, "type");
        if (object_type != .string or !std.mem.eql(u8, object_type.string, "object")) return error.InvalidMcpTools;
        const function_name_owned = try formatToolName(a, server, name_value.string);
        if (hasToolNamed(result.items, function_name_owned)) return error.McpToolNameCollision;
        const entry = try a.create(Entry);
        entry.* = .{ .client = client, .remote_name = try a.dupe(u8, name_value.string) };
        try result.append(a, .{
            .context = entry,
            .execute = Entry.execute,
            .capability = .mcp_start,
            .source = .mcp,
            .definition = .{
                .name = function_name_owned,
                .description = if (description_value == .string) try a.dupe(u8, description_value.string) else "MCP tool",
                .parameters = try agent.cloneValue(a, schema, 0),
            },
        });
        added.* += 1;
    }
}

/// Registers bounded `list_resources` and `read_resource` tools for an MCP
/// server that advertises `capabilities.resources`.
pub fn combineResources(
    a: std.mem.Allocator,
    client: *mcp.Client,
    server: []const u8,
    definitions: []const agent.Tool,
) ![]const agent.Tool {
    if (!mcp.validToolName(server)) return error.InvalidMcpServerName;
    var result: std.ArrayList(agent.Tool) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, definitions);

    if (formatToolName(a, server, "list_resources")) |list_name| {
        if (!hasToolNamed(result.items, list_name)) {
            const list_entry = try a.create(ResourceEntry);
            list_entry.* = .{ .client = client, .kind = .list };
            var params_obj: std.json.ObjectMap = .empty;
            try params_obj.put(a, "type", .{ .string = "object" });
            try params_obj.put(a, "properties", .{ .object = .empty });
            try result.append(a, .{
                .context = list_entry,
                .execute = ResourceEntry.execute,
                .capability = .mcp_start,
                .source = .mcp,
                .definition = .{
                    .name = list_name,
                    .description = try std.fmt.allocPrint(a, "List available MCP resources and URI templates on server '{s}'.", .{server}),
                    .parameters = .{ .object = params_obj },
                },
            });
        }
    } else |_| {}

    if (formatToolName(a, server, "read_resource")) |read_name| {
        if (!hasToolNamed(result.items, read_name)) {
            const read_entry = try a.create(ResourceEntry);
            read_entry.* = .{ .client = client, .kind = .read };
            var uri_prop: std.json.ObjectMap = .empty;
            try uri_prop.put(a, "type", .{ .string = "string" });
            try uri_prop.put(a, "description", .{ .string = "Resource URI from list_resources" });
            var props: std.json.ObjectMap = .empty;
            try props.put(a, "uri", .{ .object = uri_prop });
            var req_arr = std.json.Array.init(a);
            try req_arr.append(.{ .string = "uri" });
            var params_obj: std.json.ObjectMap = .empty;
            try params_obj.put(a, "type", .{ .string = "object" });
            try params_obj.put(a, "properties", .{ .object = props });
            try params_obj.put(a, "required", .{ .array = req_arr });
            try result.append(a, .{
                .context = read_entry,
                .execute = ResourceEntry.execute,
                .capability = .mcp_start,
                .source = .mcp,
                .definition = .{
                    .name = read_name,
                    .description = try std.fmt.allocPrint(a, "Read an MCP resource by URI from server '{s}'.", .{server}),
                    .parameters = .{ .object = params_obj },
                },
            });
        }
    } else |_| {}

    return result.toOwnedSlice(a);
}

/// Collects paginated `prompts/list` replies into `/mcp:<server>:<prompt>` slash commands.
pub fn collectPrompts(
    a: std.mem.Allocator,
    client: *mcp.Client,
    server: []const u8,
    pages: []const mcp.Reply,
    out: *std.ArrayList(DiscoveredPrompt),
) !void {
    if (!mcp.validToolName(server)) return error.InvalidMcpServerName;
    var count: usize = 0;
    for (pages) |page| {
        const prompts = field(page.result(), "prompts");
        if (prompts != .array) continue;
        for (prompts.array.items) |item| {
            if (count >= max_prompts_per_server) break;
            if (item != .object) continue;
            const name_val = field(item, "name");
            if (name_val != .string or name_val.string.len == 0 or name_val.string.len > 128) continue;
            if (std.mem.indexOfAny(u8, name_val.string, " \t\r\n") != null) continue;
            const desc = if (field(item, "description") == .string) try a.dupe(u8, field(item, "description").string) else "";

            var args_list: std.ArrayList(PromptArg) = .empty;
            const args_val = field(item, "arguments");
            if (args_val == .array) {
                for (args_val.array.items) |arg_item| {
                    if (arg_item != .object) continue;
                    const aname = field(arg_item, "name");
                    if (aname != .string or aname.string.len == 0) continue;
                    const adesc = if (field(arg_item, "description") == .string) try a.dupe(u8, field(arg_item, "description").string) else "";
                    const req_val = field(arg_item, "required");
                    try args_list.append(a, .{
                        .name = try a.dupe(u8, aname.string),
                        .description = adesc,
                        .required = req_val == .bool and req_val.bool,
                    });
                }
            }

            const cmd_name = try std.fmt.allocPrint(a, "mcp:{s}:{s}", .{ server, name_val.string });
            try out.append(a, .{
                .client = client,
                .server = try a.dupe(u8, server),
                .command_name = cmd_name,
                .remote_name = try a.dupe(u8, name_val.string),
                .description = desc,
                .arguments = try args_list.toOwnedSlice(a),
            });
            count += 1;
        }
    }
}

/// Expands `/mcp:<server>:<prompt> [args...]` via MCP `prompts/get`.
/// Supports `key=value`, `key="quoted value"`, and positional arguments mapped
/// to the prompt's declared argument list in order.
pub fn expandPromptCommand(
    a: std.mem.Allocator,
    input: []const u8,
    prompts: []const DiscoveredPrompt,
) !?[]u8 {
    if (prompts.len == 0 or !std.mem.startsWith(u8, input, "/mcp:")) return null;
    const after_slash = input[1..];
    var sep_idx: usize = after_slash.len;
    for (after_slash, 0..) |c, i| {
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            sep_idx = i;
            break;
        }
    }
    const cmd_token = after_slash[0..sep_idx];
    const matched = blk: {
        for (prompts) |p| {
            if (std.mem.eql(u8, p.command_name, cmd_token)) break :blk p;
        }
        return null;
    };

    var scratch_arena = std.heap.ArenaAllocator.init(a);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const rest = std.mem.trim(u8, after_slash[sep_idx..], " \t\r\n");
    var args_obj: std.json.ObjectMap = .empty;
    var has_args = false;
    if (rest.len > 0) {
        const tokens = try tokenizePromptArgs(scratch, rest);
        var pos_idx: usize = 0;
        for (tokens) |tok| {
            if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
                if (eq > 0) {
                    try args_obj.put(scratch, tok[0..eq], .{ .string = tok[eq + 1 ..] });
                    has_args = true;
                    continue;
                }
            }
            if (pos_idx < matched.arguments.len) {
                try args_obj.put(scratch, matched.arguments[pos_idx].name, .{ .string = tok });
                pos_idx += 1;
                has_args = true;
            }
        }
    }

    var reply = try matched.client.getPrompt(matched.remote_name, if (has_args) .{ .object = args_obj } else null);
    defer reply.deinit();

    const messages = field(reply.result(), "messages");
    if (messages != .array) return error.InvalidMcpMessage;

    var out: std.ArrayList(u8) = .empty;
    for (messages.array.items) |msg| {
        if (msg != .object) continue;
        const content = field(msg, "content");
        if (content != .object) continue;
        const ctype = field(content, "type");
        if (ctype != .string) continue;
        if (std.mem.eql(u8, ctype.string, "text")) {
            const t = field(content, "text");
            if (t == .string) try appendBoundedLine(scratch, &out, t.string);
        } else if (std.mem.eql(u8, ctype.string, "resource")) {
            const res = field(content, "resource");
            if (res == .object) {
                const t = field(res, "text");
                if (t == .string) try appendBoundedLine(scratch, &out, t.string);
            }
        }
    }
    return try a.dupe(u8, out.items);
}

fn tokenizePromptArgs(a: std.mem.Allocator, input: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        while (i < input.len and std.ascii.isWhitespace(input[i])) : (i += 1) {}
        if (i >= input.len) break;
        var tok: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        while (i < input.len) : (i += 1) {
            const c = input[i];
            if (quote != 0) {
                if (c == quote) {
                    quote = 0;
                } else if (c == '\\' and i + 1 < input.len) {
                    i += 1;
                    try tok.append(a, input[i]);
                } else {
                    try tok.append(a, c);
                }
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (std.ascii.isWhitespace(c)) {
                break;
            } else {
                try tok.append(a, c);
            }
        }
        try out.append(a, try tok.toOwnedSlice(a));
    }
    return out.toOwnedSlice(a);
}

fn formatToolName(a: std.mem.Allocator, server: []const u8, tool_name: []const u8) ![]u8 {
    var function_name: std.ArrayList(u8) = .empty;
    errdefer function_name.deinit(a);
    try function_name.appendSlice(a, "mcp__");
    for (server) |c| try function_name.append(a, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    try function_name.appendSlice(a, "__");
    for (tool_name) |c| try function_name.append(a, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    if (function_name.items.len > 64) return error.McpToolNameTooLong;
    return try function_name.toOwnedSlice(a);
}

fn hasToolNamed(tools: []const agent.Tool, name: []const u8) bool {
    for (tools) |existing| if (std.mem.eql(u8, existing.definition.name, name)) return true;
    return false;
}

fn appendBoundedLine(a: std.mem.Allocator, text: *std.ArrayList(u8), part: []const u8) !void {
    if (text.items.len + part.len + @intFromBool(text.items.len > 0) > max_output_bytes) return error.McpToolOutputTooLarge;
    if (text.items.len > 0) try text.append(a, '\n');
    try text.appendSlice(a, part);
}

fn field(value: std.json.Value, name: []const u8) std.json.Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

test "MCP adapter handles name collisions, pagination, resources, and prompts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var client: mcp.Client = undefined;
    const collision = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"tools":[{"name":"echo-text","inputSchema":{"type":"object"}},{"name":"echo_text","inputSchema":{"type":"object"}}]}
    , .{});
    try std.testing.expectError(error.McpToolNameCollision, combine(a, &client, "demo", &.{}, collision));
    const listing = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[{\"name\":\"echo\",\"inputSchema\":{\"type\":\"object\"}}]}", .{});
    const tools = try combine(a, &client, "demo", &.{}, listing);
    try std.testing.expectEqual(agent.security.Capability.mcp_start, tools[0].capability.?);
    try std.testing.expectEqual(agent.security.Source.mcp, tools[0].source);
    try std.testing.expectEqualStrings("mcp__demo__echo", tools[0].definition.name);

    const with_res = try combineResources(a, &client, "demo", tools);
    try std.testing.expectEqual(@as(usize, 3), with_res.len);
    try std.testing.expectEqualStrings("mcp__demo__list_resources", with_res[1].definition.name);
    try std.testing.expectEqualStrings("mcp__demo__read_resource", with_res[2].definition.name);

    const decision = agent.security.evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .mcp_start }} }, .{
        .capability = tools[0].capability.?,
        .source = tools[0].source,
        .target = .{ .kind = .server },
    });
    try std.testing.expect(decision.allowed());
    const page = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[],\"nextCursor\":\"more\"}", .{});
    try std.testing.expectError(error.UnsupportedMcpPagination, combine(a, &client, "demo", &.{}, page));
    try std.testing.expectError(error.InvalidMcpTools, combine(a, &client, "demo", &.{}, .null));

    const toks = try tokenizePromptArgs(a, "topic=\"hello world\" bare");
    try std.testing.expectEqual(@as(usize, 2), toks.len);
    try std.testing.expectEqualStrings("topic=hello world", toks[0]);
    try std.testing.expectEqualStrings("bare", toks[1]);
}
