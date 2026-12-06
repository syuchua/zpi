//! Structured JSON output schema loader, prompt builder, and response validator (`--output-schema`).
const std = @import("std");
const zpi = @import("zpi");

const max_schema_bytes = 64 * 1024;

pub const Loaded = struct {
    raw_json: []const u8,
    schema_value: std.json.Value,
};

pub const ValidationOutcome = union(enum) {
    valid: []const u8,
    invalid: []const u8,
};

pub fn loadAndValidate(a: std.mem.Allocator, io: std.Io, host_cwd: []const u8, path_input: []const u8) !Loaded {
    if (path_input.len == 0 or !std.unicode.utf8ValidateSlice(path_input) or std.mem.indexOfScalar(u8, path_input, 0) != null) {
        return error.InvalidOutputSchema;
    }
    const resolved = try std.fs.path.resolveAlloc(a, &.{ host_cwd, path_input });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, resolved, a, .limited(max_schema_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.InvalidOutputSchema,
    };
    if (bytes.len == 0 or bytes.len > max_schema_bytes or !std.unicode.utf8ValidateSlice(bytes)) {
        return error.InvalidOutputSchema;
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch {
        return error.InvalidOutputSchema;
    };
    if (parsed != .object) return error.InvalidOutputSchema;
    zpi.agent.schema.validateDefinition(a, parsed) catch return error.InvalidOutputSchema;
    const compact = try std.json.Stringify.valueAlloc(a, parsed, .{});
    return .{ .raw_json = compact, .schema_value = parsed };
}

pub fn buildInstruction(a: std.mem.Allocator, raw_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        a,
        "Structured output requirement: Your FINAL response must be a single valid JSON value conforming strictly to the following JSON Schema. Output ONLY raw JSON with no surrounding prose, commentary, or markdown fences.\n\n<output-schema>\n{s}\n</output-schema>",
        .{raw_json},
    );
}

/// Strip surrounding whitespace and an optional single markdown code fence (```json ... ```).
pub fn extractJsonPayload(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "```")) {
        const after_open = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return trimmed;
        const body = trimmed[after_open + 1 ..];
        if (std.mem.endsWith(u8, body, "```")) {
            return std.mem.trim(u8, body[0 .. body.len - 3], " \t\r\n");
        }
    }
    return trimmed;
}

pub fn validateResponse(a: std.mem.Allocator, schema_value: std.json.Value, raw_text: []const u8) !ValidationOutcome {
    const candidate = extractJsonPayload(raw_text);
    if (candidate.len == 0) {
        return .{ .invalid = "response was empty; expected valid JSON matching the schema" };
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, candidate, .{ .parse_numbers = false }) catch {
        return .{ .invalid = "response is not valid JSON" };
    };
    switch (try zpi.agent.schema.validate(a, schema_value, parsed)) {
        .valid => return .{ .valid = try a.dupe(u8, candidate) },
        .invalid => |reason| return .{ .invalid = reason },
    }
}

test "output_schema extracts fenced JSON and validates against schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const schema_text =
        \\{"type":"object","properties":{"status":{"type":"string"},"count":{"type":"integer"}},"required":["status","count"],"additionalProperties":false}
    ;
    const schema_val = try std.json.parseFromSliceLeaky(std.json.Value, a, schema_text, .{ .parse_numbers = false });
    try zpi.agent.schema.validateDefinition(a, schema_val);

    const fenced = "```json\n{\"status\":\"ok\",\"count\":3}\n```";
    const ok = try validateResponse(a, schema_val, fenced);
    try std.testing.expect(ok == .valid);
    try std.testing.expectEqualStrings("{\"status\":\"ok\",\"count\":3}", ok.valid);

    const bad = try validateResponse(a, schema_val, "{\"status\":\"ok\",\"count\":\"not-int\"}");
    try std.testing.expect(bad == .invalid);

    const not_json = try validateResponse(a, schema_val, "Here is the answer: ok");
    try std.testing.expect(not_json == .invalid);
}
