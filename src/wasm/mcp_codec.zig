//! Sans-I/O MCP Streamable HTTP client & server JSON-RPC 2.0 + SSE codecs
//! for browser and Cloudflare Workers edge hosts.
const std = @import("std");
const sse = @import("sse");
const schema = @import("schema");
const version = @import("version");
const types = @import("types.zig");

const getString = types.getString;
const getBool = types.getBool;
const getUsize = types.getUsize;
const sanitizeToolIdentAlloc = types.sanitizeToolIdentAlloc;
const buildExposedToolNameAlloc = types.buildExposedToolNameAlloc;

// ---------------------------------------------------------------------------
// Sans-I/O MCP Streamable HTTP Client Codec (JSON-RPC 2.0 + SSE)
// ---------------------------------------------------------------------------

const mcp_default_protocol_version = "2025-11-25";

/// Encodes an MCP JSON-RPC 2.0 request / notification into a Streamable HTTP
/// request envelope (`{ method: "POST", headers, body, is_notification }`).
pub fn mcpEncodeRequestAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, input_json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMcpRequest;
    const obj = parsed.value.object;

    const method = getString(obj, "method") orelse return error.MissingMcpMethod;
    if (method.len == 0) return error.MissingMcpMethod;

    const proto_ver = getString(obj, "protocol_version") orelse mcp_default_protocol_version;
    const session_id = getString(obj, "session_id");
    const is_notif = std.mem.startsWith(u8, method, "notifications/") or (getBool(obj, "notification") orelse false);

    // Build inner JSON-RPC 2.0 body.
    var rpc_buf = std.Io.Writer.Allocating.init(a);
    defer rpc_buf.deinit();
    var rjw: std.json.Stringify = .{ .writer = &rpc_buf.writer };
    try rjw.beginObject();
    try rjw.objectField("jsonrpc");
    try rjw.write("2.0");
    if (!is_notif) {
        try rjw.objectField("id");
        if (obj.get("id")) |id_v| {
            try rjw.write(id_v);
        } else {
            try rjw.write(@as(i64, 1));
        }
    }
    try rjw.objectField("method");
    try rjw.write(method);
    if (obj.get("params")) |params_v| {
        try rjw.objectField("params");
        try rjw.write(params_v);
    } else if (std.mem.eql(u8, method, "initialize")) {
        const client_name = getString(obj, "client_name") orelse "zpi-wasm";
        const client_ver = getString(obj, "client_version") orelse version.VERSION;
        try rjw.objectField("params");
        try rjw.beginObject();
        try rjw.objectField("protocolVersion");
        try rjw.write(proto_ver);
        try rjw.objectField("capabilities");
        try rjw.beginObject();
        try rjw.endObject();
        try rjw.objectField("clientInfo");
        try rjw.beginObject();
        try rjw.objectField("name");
        try rjw.write(client_name);
        try rjw.objectField("version");
        try rjw.write(client_ver);
        try rjw.endObject();
        try rjw.endObject();
    } else if (std.mem.eql(u8, method, "tools/list")) {
        try rjw.objectField("params");
        try rjw.beginObject();
        if (getString(obj, "cursor")) |c| {
            try rjw.objectField("cursor");
            try rjw.write(c);
        }
        try rjw.endObject();
    }
    try rjw.endObject();

    // Wrap into Streamable HTTP envelope.
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("method");
    try jw.write("POST");
    try jw.objectField("headers");
    try jw.beginObject();
    try jw.objectField("Content-Type");
    try jw.write("application/json");
    try jw.objectField("Accept");
    try jw.write("application/json, text/event-stream");
    try jw.objectField("MCP-Protocol-Version");
    try jw.write(proto_ver);
    if (session_id) |sid| {
        if (sid.len > 0) {
            try jw.objectField("Mcp-Session-Id");
            try jw.write(sid);
        }
    }
    try jw.endObject();
    try jw.objectField("body");
    try jw.write(rpc_buf.written());
    try jw.objectField("is_notification");
    try jw.write(is_notif);
    try jw.endObject();
    return out.toOwnedSlice();
}

const McpSseCollector = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayList([]u8) = .empty,

    fn deinit(self: *McpSseCollector) void {
        for (self.frames.items) |f| self.allocator.free(f);
        self.frames.deinit(self.allocator);
    }

    fn emit(ctx: *anyopaque, ev: sse.Event) anyerror!void {
        const self: *McpSseCollector = @ptrCast(@alignCast(ctx));
        const trimmed = std.mem.trim(u8, ev.data, " \t\r\n");
        if (trimmed.len == 0) return;
        try self.frames.append(self.allocator, try self.allocator.dupe(u8, trimmed));
    }
};

fn jsonValueEql(a_val: std.json.Value, b_val: std.json.Value) bool {
    return switch (a_val) {
        .integer => |ai| switch (b_val) {
            .integer => |bi| ai == bi,
            else => false,
        },
        .string => |as| switch (b_val) {
            .string => |bs| std.mem.eql(u8, as, bs),
            else => false,
        },
        else => false,
    };
}

/// Decodes a Streamable HTTP MCP response (`application/json` or `text/event-stream`)
/// into normalized JSON for `initialize`, `tools_list`, `tools_call`, or `raw`.
pub fn mcpDecodeResponseAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed_in = try std.json.parseFromSlice(std.json.Value, a, input_json, .{});
    defer parsed_in.deinit();
    if (parsed_in.value != .object) return error.InvalidMcpResponse;
    const in_obj = parsed_in.value.object;

    const content_type = getString(in_obj, "content_type") orelse "application/json";
    const raw_body = getString(in_obj, "body") orelse "";
    const kind = getString(in_obj, "kind") orelse "raw";
    const expected_id = in_obj.get("expected_id");

    // Extract candidate JSON-RPC payload (either direct JSON or SSE event frames).
    var chosen_json: ?[]u8 = null;
    defer if (chosen_json) |buf| a.free(buf);

    if (containsAsciiIgnoreCase(content_type, "text/event-stream")) {
        var collector: McpSseCollector = .{ .allocator = a };
        defer collector.deinit();
        var dec = sse.Decoder.init(a, 4 * 1024 * 1024);
        defer dec.deinit();
        const sink: sse.Sink = .{ .context = &collector, .emit = McpSseCollector.emit };
        try dec.feed(raw_body, sink);
        // Ensure final event is flushed if stream ended without trailing blank line.
        if (!std.mem.endsWith(u8, raw_body, "\n\n") and !std.mem.endsWith(u8, raw_body, "\r\n\r\n")) {
            try dec.feed("\n\n", sink);
        }
        try dec.finish();

        // Prefer frame matching expected_id; fallback to last JSON-RPC response frame (with result or error).
        for (collector.frames.items) |frame| {
            const fp = std.json.parseFromSlice(std.json.Value, a, frame, .{}) catch continue;
            defer fp.deinit();
            if (fp.value != .object) continue;
            const fo = fp.value.object;
            if (fo.get("result") == null and fo.get("error") == null) continue;
            if (expected_id) |eid| {
                if (fo.get("id")) |fid| {
                    if (jsonValueEql(eid, fid)) {
                        if (chosen_json) |old| a.free(old);
                        chosen_json = try a.dupe(u8, frame);
                        break;
                    }
                }
            }
            if (chosen_json) |old| a.free(old);
            chosen_json = try a.dupe(u8, frame);
        }
        if (chosen_json == null) return error.EmptyMcpStream;
    } else {
        const trimmed = std.mem.trim(u8, raw_body, " \t\r\n");
        if (trimmed.len == 0) {
            return a.dupe(u8, "{\"ok\":true,\"empty\":true}");
        }
        chosen_json = try a.dupe(u8, trimmed);
    }

    const rpc_parsed = try std.json.parseFromSlice(std.json.Value, a, chosen_json.?, .{});
    defer rpc_parsed.deinit();
    if (rpc_parsed.value != .object) return error.InvalidMcpResponse;
    const rpc_obj = rpc_parsed.value.object;

    if (rpc_obj.get("error")) |err_val| {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("error");
        try jw.write(err_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    const res_val = rpc_obj.get("result") orelse return error.MissingMcpResult;

    if (std.mem.eql(u8, kind, "initialize")) {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        if (res_val == .object) {
            const ro = res_val.object;
            try jw.objectField("protocol_version");
            try jw.write(getString(ro, "protocolVersion") orelse mcp_default_protocol_version);
            if (ro.get("serverInfo")) |si| {
                try jw.objectField("server_info");
                try jw.write(si);
            }
            if (ro.get("capabilities")) |caps| {
                try jw.objectField("capabilities");
                try jw.write(caps);
            }
            if (getString(ro, "instructions")) |instr| {
                try jw.objectField("instructions");
                try jw.write(instr);
            }
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (std.mem.eql(u8, kind, "tools_list")) {
        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("tools");
        try jw.beginArray();
        if (res_val == .object) {
            if (res_val.object.get("tools")) |tv| if (tv == .array) {
                for (tv.array.items) |item| {
                    if (item != .object) continue;
                    const tname = getString(item.object, "name") orelse continue;
                    const tdesc = getString(item.object, "description") orelse "";
                    const tschema = item.object.get("inputSchema") orelse item.object.get("parameters") orelse std.json.Value{ .object = .empty };
                    try jw.beginObject();
                    try jw.objectField("name");
                    try jw.write(tname);
                    try jw.objectField("description");
                    try jw.write(tdesc);
                    try jw.objectField("parameters");
                    try jw.write(tschema);
                    try jw.endObject();
                }
            };
        }
        try jw.endArray();
        if (res_val == .object) {
            if (getString(res_val.object, "nextCursor")) |nc| {
                try jw.objectField("next_cursor");
                try jw.write(nc);
            }
        }
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (std.mem.eql(u8, kind, "tools_call")) {
        var text_out: std.ArrayList(u8) = .empty;
        defer text_out.deinit(a);

        const ImgRef = struct { mime_type: []const u8, data: []const u8 };
        var images: std.ArrayList(ImgRef) = .empty;
        defer images.deinit(a);

        var is_err = false;
        if (res_val == .object) {
            const ro = res_val.object;
            is_err = getBool(ro, "isError") orelse false;
            if (ro.get("content")) |cv| if (cv == .array) {
                for (cv.array.items) |item| {
                    if (item != .object) continue;
                    const ctype = getString(item.object, "type") orelse "";
                    if (std.mem.eql(u8, ctype, "text")) {
                        if (getString(item.object, "text")) |t| {
                            if (text_out.items.len > 0) try text_out.append(a, '\n');
                            try text_out.appendSlice(a, t);
                        }
                    } else if (std.mem.eql(u8, ctype, "image")) {
                        const mime = getString(item.object, "mimeType") orelse "image/png";
                        if (getString(item.object, "data")) |d| {
                            try images.append(a, .{ .mime_type = mime, .data = d });
                        }
                    } else if (std.mem.eql(u8, ctype, "resource")) {
                        if (item.object.get("resource")) |rv| if (rv == .object) {
                            if (getString(rv.object, "text")) |rt| {
                                if (text_out.items.len > 0) try text_out.append(a, '\n');
                                try text_out.appendSlice(a, rt);
                            }
                        };
                    }
                }
            };
            if (text_out.items.len == 0) {
                if (ro.get("structuredContent")) |sc| {
                    var sc_buf = std.Io.Writer.Allocating.init(a);
                    defer sc_buf.deinit();
                    var sjw: std.json.Stringify = .{ .writer = &sc_buf.writer };
                    try sjw.write(sc);
                    try text_out.appendSlice(a, sc_buf.written());
                }
            }
        }

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(true);
        try jw.objectField("output");
        try jw.write(text_out.items);
        try jw.objectField("is_error");
        try jw.write(is_err);
        if (images.items.len > 0) {
            try jw.objectField("images");
            try jw.beginArray();
            for (images.items) |img| {
                try jw.beginObject();
                try jw.objectField("mime_type");
                try jw.write(img.mime_type);
                try jw.objectField("data");
                try jw.write(img.data);
                try jw.endObject();
            }
            try jw.endArray();
        }
        try jw.objectField("raw_result");
        try jw.write(res_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    if (rpc_obj.get("id")) |id_v| {
        try jw.objectField("id");
        try jw.write(id_v);
    }
    try jw.objectField("result");
    try jw.write(res_val);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Sans-I/O MCP Server Frame Handler (for Cloudflare Workers / Edge Hosts)
// ---------------------------------------------------------------------------

fn writeRpcIdField(jw: *std.json.Stringify, id_val: ?std.json.Value) !void {
    try jw.objectField("id");
    if (id_val) |id| try jw.write(id) else try jw.write(null);
}

fn encodeMcpRpcErrorAlloc(a: std.mem.Allocator, id_val: ?std.json.Value, code: i32, message: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeRpcIdField(&jw, id_val);
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code);
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn wrapMcpServerResponseAlloc(a: std.mem.Allocator, http_status: u16, is_init: bool, response_json: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write("response");
    try jw.objectField("http_status");
    try jw.write(http_status);
    try jw.objectField("is_initialize");
    try jw.write(is_init);
    try jw.objectField("response_json");
    try jw.write(response_json);
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Processes a single incoming Streamable HTTP MCP JSON-RPC 2.0 request frame
/// without any host I/O. Handles `initialize`, `notifications/*`, `ping`,
/// `tools/list`, `resources/list`, `prompts/list`, and schema-validated `tools/call`.
pub fn mcpHandleRequestAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed_in = try std.json.parseFromSlice(std.json.Value, a, input_json, .{ .parse_numbers = false });
    defer parsed_in.deinit();
    if (parsed_in.value != .object) return error.InvalidMcpRequest;
    const in_obj = parsed_in.value.object;

    const raw_body = getString(in_obj, "body") orelse "";
    const server_name = getString(in_obj, "server_name") orelse "zpi-wasm-mcp";
    const server_version = getString(in_obj, "server_version") orelse version.VERSION;
    const instructions = getString(in_obj, "instructions");
    const tools_arr = if (in_obj.get("tools")) |tv| (if (tv == .array) tv.array.items else &[_]std.json.Value{}) else &[_]std.json.Value{};

    const rpc_parsed = std.json.parseFromSlice(std.json.Value, a, raw_body, .{ .parse_numbers = false }) catch {
        const err_j = try encodeMcpRpcErrorAlloc(a, null, -32700, "Parse error");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    };
    defer rpc_parsed.deinit();

    if (rpc_parsed.value != .object) {
        const err_j = try encodeMcpRpcErrorAlloc(a, null, -32600, "Invalid Request");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    }
    const obj = rpc_parsed.value.object;
    const id_val = obj.get("id");
    const method = getString(obj, "method") orelse {
        if (id_val == null) return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
        const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32600, "Invalid Request: missing method");
        defer a.free(err_j);
        return wrapMcpServerResponseAlloc(a, 200, false, err_j);
    };

    if (std.mem.startsWith(u8, method, "notifications/")) {
        return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
    }

    if (std.mem.eql(u8, method, "initialize")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("protocolVersion");
        try jw.write(mcp_default_protocol_version);
        try jw.objectField("capabilities");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginObject();
        try jw.objectField("listChanged");
        try jw.write(false);
        try jw.endObject();
        try jw.endObject();
        try jw.objectField("serverInfo");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(server_name);
        try jw.objectField("version");
        try jw.write(server_version);
        try jw.endObject();
        if (instructions) |instr| {
            try jw.objectField("instructions");
            try jw.write(instr);
        }
        try jw.endObject();
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, true, rbuf.written());
    }

    if (std.mem.eql(u8, method, "ping") or std.mem.eql(u8, method, "resources/list") or std.mem.eql(u8, method, "prompts/list")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        if (std.mem.eql(u8, method, "ping")) {
            try jw.beginObject();
            try jw.endObject();
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try jw.beginObject();
            try jw.objectField("resources");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();
        } else {
            try jw.beginObject();
            try jw.objectField("prompts");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();
        }
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, false, rbuf.written());
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var rbuf = std.Io.Writer.Allocating.init(a);
        defer rbuf.deinit();
        var jw: std.json.Stringify = .{ .writer = &rbuf.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginArray();
        for (tools_arr) |item| {
            if (item != .object) continue;
            const tname = getString(item.object, "name") orelse continue;
            const tdesc = getString(item.object, "description") orelse "";
            const tschema = item.object.get("inputSchema") orelse item.object.get("parameters") orelse std.json.Value{ .object = .empty };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(tname);
            try jw.objectField("description");
            try jw.write(tdesc);
            try jw.objectField("inputSchema");
            try jw.write(tschema);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
        return wrapMcpServerResponseAlloc(a, 200, false, rbuf.written());
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: missing params");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        };
        if (params != .object) {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: expected object");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        }
        const tname = getString(params.object, "name") orelse {
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: missing tool name");
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        };
        var empty_args = std.json.ObjectMap.empty;
        const args_val: std.json.Value = if (params.object.get("arguments")) |v| blk: {
            if (v != .object) {
                const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, "Invalid params: arguments must be object");
                defer a.free(err_j);
                return wrapMcpServerResponseAlloc(a, 200, false, err_j);
            }
            break :blk v;
        } else .{ .object = empty_args };
        _ = &empty_args;

        var matched_schema: ?std.json.Value = null;
        var found_tool = false;
        for (tools_arr) |item| {
            if (item != .object) continue;
            const cand = getString(item.object, "name") orelse continue;
            if (std.mem.eql(u8, cand, tname)) {
                found_tool = true;
                matched_schema = item.object.get("inputSchema") orelse item.object.get("parameters");
                break;
            }
        }
        if (!found_tool) {
            const msg = try a.print("Unknown tool: {s}", .{tname});
            defer a.free(msg);
            const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32602, msg);
            defer a.free(err_j);
            return wrapMcpServerResponseAlloc(a, 200, false, err_j);
        }

        if (matched_schema) |ms| {
            const outcome = schema.validate(a, ms, args_val) catch |err| {
                const msg = try a.print("Tool schema error: {s}", .{@errorName(err)});
                defer a.free(msg);
                const tr_j = try encodeMcpServerToolResultJsonAlloc(a, id_val, msg, &.{}, true);
                defer a.free(tr_j);
                return wrapMcpServerResponseAlloc(a, 200, false, tr_j);
            };
            switch (outcome) {
                .valid => {},
                .invalid => |reason| {
                    defer a.free(reason);
                    const msg = try a.print("Invalid arguments for tool '{s}': {s}", .{ tname, reason });
                    defer a.free(msg);
                    const tr_j = try encodeMcpServerToolResultJsonAlloc(a, id_val, msg, &.{}, true);
                    defer a.free(tr_j);
                    return wrapMcpServerResponseAlloc(a, 200, false, tr_j);
                },
            }
        }

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write("tool_call");
        try writeRpcIdField(&jw, id_val);
        try jw.objectField("tool_name");
        try jw.write(tname);
        try jw.objectField("arguments");
        try jw.write(args_val);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    if (id_val == null) return a.dupe(u8, "{\"kind\":\"notification\",\"http_status\":202}");
    const err_j = try encodeMcpRpcErrorAlloc(a, id_val, -32601, "Method not found");
    defer a.free(err_j);
    return wrapMcpServerResponseAlloc(a, 200, false, err_j);
}

const McpImgRef = struct { mime_type: []const u8, data: []const u8 };

fn encodeMcpServerToolResultJsonAlloc(
    a: std.mem.Allocator,
    id_val: ?std.json.Value,
    text: []const u8,
    images: []const McpImgRef,
    is_error: bool,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try writeRpcIdField(&jw, id_val);
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("content");
    try jw.beginArray();
    if (text.len > 0 or images.len == 0) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("text");
        try jw.objectField("text");
        try jw.write(text);
        try jw.endObject();
    }
    for (images) |img| {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("image");
        try jw.objectField("mimeType");
        try jw.write(img.mime_type);
        try jw.objectField("data");
        try jw.write(img.data);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("isError");
    try jw.write(is_error);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Encodes a host-executed MCP tool result into a JSON-RPC 2.0 `tools/call` response body.
pub fn mcpEncodeToolResultAlloc(a: std.mem.Allocator, input_json: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, input_json, .{ .parse_numbers = false });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidToolResult;
    const obj = parsed.value.object;

    const id_val = obj.get("id");
    const output = getString(obj, "output") orelse "";
    const is_error = getBool(obj, "is_error") orelse false;

    var imgs: std.ArrayList(McpImgRef) = .empty;
    defer imgs.deinit(a);
    if (obj.get("images")) |iv| if (iv == .array) {
        for (iv.array.items) |item| {
            if (item != .object) continue;
            const mime = getString(item.object, "mime_type") orelse getString(item.object, "mimeType") orelse "image/png";
            const data = getString(item.object, "data") orelse continue;
            try imgs.append(a, .{ .mime_type = mime, .data = data });
        }
    };

    return encodeMcpServerToolResultJsonAlloc(a, id_val, output, imgs.items, is_error);
}
