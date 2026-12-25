//! Bounded JSON Schema validation for tool arguments.
//!
//! This is a strict subset of JSON Schema draft 2020-12 covering the keywords
//! Zpi itself emits and the ones MCP servers and native plugins commonly
//! publish. Unknown keywords and unsupported dialects are rejected at tool
//! registration instead of silently weakening the declared contract.
//!
//! Validation is fail-closed for supported constraints: violations produce a
//! diagnostic and the tool is never dispatched. `true` and `false` boolean
//! schemas retain their JSON Schema meaning.
const std = @import("std");

pub const Keyword = enum {
    type,
    properties,
    required,
    additionalProperties,
    items,
    minItems,
    maxItems,
    enum_,
    const_,
    minimum,
    maximum,
    minLength,
    maxLength,
    minProperties,
    maxProperties,
    oneOf,
    anyOf,
    allOf,
};

pub const keywords = std.StaticStringMap(Keyword).initComptime(.{
    .{ "type", .type },
    .{ "properties", .properties },
    .{ "required", .required },
    .{ "additionalProperties", .additionalProperties },
    .{ "items", .items },
    .{ "minItems", .minItems },
    .{ "maxItems", .maxItems },
    .{ "enum", .enum_ },
    .{ "const", .const_ },
    .{ "minimum", .minimum },
    .{ "maximum", .maximum },
    .{ "minLength", .minLength },
    .{ "maxLength", .maxLength },
    .{ "minProperties", .minProperties },
    .{ "maxProperties", .maxProperties },
    .{ "oneOf", .oneOf },
    .{ "anyOf", .anyOf },
    .{ "allOf", .allOf },
});

/// Nesting bound. Schemas are attacker-influenced through MCP servers and
/// plugins, so recursion depth is capped rather than trusted.
pub const max_depth: usize = 32;
/// Bound on messages accumulated for one validation failure.
pub const max_errors: usize = 4;
/// Bound on the rendered diagnostic, which is fed back to the model.
pub const max_message_bytes: usize = 512;

pub const Error = struct {
    /// Slash-separated JSON pointer into the arguments, empty at the root.
    path: []const u8,
    reason: Reason,
};

pub const Reason = enum {
    expected_object,
    type_mismatch,
    missing_required,
    unexpected_property,
    enum_mismatch,
    const_mismatch,
    below_minimum,
    above_maximum,
    too_short,
    too_long,
    too_few_items,
    too_many_items,
    too_few_properties,
    too_many_properties,
    no_variant_matched,
    depth_exceeded,
};

/// Result of validating `value` against `schema`. Diagnostics borrow from the
/// caller's allocator and are only produced when `valid` is false.
pub const Outcome = union(enum) {
    valid,
    invalid: []const u8,
};

pub const SchemaError = error{InvalidSchema};

fn validTypeName(value: []const u8) bool {
    inline for (.{ "object", "array", "string", "boolean", "integer", "number", "null" }) |name| {
        if (std.mem.eql(u8, value, name)) return true;
    }
    return false;
}

fn validStringArray(value: std.json.Value, allow_empty: bool) bool {
    if (value != .array or (!allow_empty and value.array.items.len == 0)) return false;
    for (value.array.items) |item| if (item != .string) return false;
    return true;
}

fn validateSchema(a: std.mem.Allocator, schema: std.json.Value, depth: usize) SchemaError!void {
    if (depth > max_depth) return error.InvalidSchema;
    if (schema == .null or schema == .bool) return;
    if (schema != .object) return error.InvalidSchema;
    if (schema.object.get("$schema")) |dialect| {
        if (dialect != .string or !std.mem.eql(u8, dialect.string, "https://json-schema.org/draft/2020-12/schema")) return error.InvalidSchema;
    }
    for (schema.object.keys()) |key| {
        if (std.mem.eql(u8, key, "$schema") or std.mem.eql(u8, key, "$id") or std.mem.eql(u8, key, "$anchor") or
            std.mem.eql(u8, key, "$comment") or std.mem.eql(u8, key, "title") or std.mem.eql(u8, key, "description") or
            std.mem.eql(u8, key, "default") or std.mem.eql(u8, key, "examples") or std.mem.eql(u8, key, "deprecated") or
            std.mem.eql(u8, key, "readOnly") or std.mem.eql(u8, key, "writeOnly")) continue;
        if (keywords.get(key) == null) return error.InvalidSchema;
        const value = schema.object.get(key).?;
        switch (keywords.get(key).?) {
            .type => switch (value) {
                .string => |name| if (!validTypeName(name)) return error.InvalidSchema,
                .array => |names| {
                    if (names.items.len == 0) return error.InvalidSchema;
                    for (names.items) |item| if (item != .string or !validTypeName(item.string)) return error.InvalidSchema;
                },
                else => return error.InvalidSchema,
            },
            .properties => if (value != .object) return error.InvalidSchema,
            .required => if (!validStringArray(value, true)) return error.InvalidSchema,
            .enum_ => if (value != .array or value.array.items.len == 0) return error.InvalidSchema,
            .oneOf, .anyOf, .allOf => {
                if (value != .array or value.array.items.len == 0) return error.InvalidSchema;
                for (value.array.items) |variant| if (variant != .object and variant != .bool) return error.InvalidSchema;
            },
            .additionalProperties, .items => if (value != .bool and value != .object) return error.InvalidSchema,

            .minItems, .maxItems, .minProperties, .maxProperties, .minLength, .maxLength => if (value != .integer or value.integer < 0) return error.InvalidSchema,
            .minimum, .maximum => if (numericValue(value) == null) return error.InvalidSchema,
            .const_ => {},
        }
    }
    if (schema.object.get("properties")) |properties| for (properties.object.values()) |child| try validateSchema(a, child, depth + 1);
    if (schema.object.get("items")) |items| try validateSchema(a, items, depth + 1);
    if (schema.object.get("additionalProperties")) |additional| if (additional == .object) try validateSchema(a, additional, depth + 1);
    for ([_][]const u8{ "oneOf", "anyOf", "allOf" }) |name| if (schema.object.get(name)) |variants| for (variants.array.items) |variant| try validateSchema(a, variant, depth + 1);
}

/// Registration-time validation. MCP and plugin schemas are not trusted and
/// must be checked before the tool reaches the provider or dispatcher.
pub fn validateDefinition(allocator: std.mem.Allocator, schema: std.json.Value) !void {
    // `null` denotes a tool with no declared parameter contract.
    if (schema == .null) return;
    try validateSchema(allocator, schema, 0);
}

pub fn validateArguments(a: std.mem.Allocator, schema: std.json.Value, value: std.json.Value) !Outcome {
    return validate(a, schema, value);
}

/// Validates `value` against `schema`. A null schema denotes no declared
/// contract; boolean schemas retain their JSON Schema meaning.
/// Returns `.invalid` with a bounded, model-facing diagnostic on failure.
pub fn validate(a: std.mem.Allocator, schema: std.json.Value, value: std.json.Value) !Outcome {
    try validateDefinition(a, schema);
    if (schema == .null or (schema == .bool and schema.bool)) return .valid;
    if (schema == .bool) {
        var buffer: std.ArrayList(u8) = .empty;
        errdefer buffer.deinit(a);
        var failures: usize = 0;
        _ = try append(a, &buffer, &failures, "", .type_mismatch);
        return .{ .invalid = try buffer.toOwnedSlice(a) };
    }
    if (schema != .object) return error.InvalidSchema;
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(a);
    var failures: usize = 0;
    if (try check(schema, value, "", 0, &buffer, a, &failures)) {
        buffer.deinit(a);
        return .valid;
    }
    if (buffer.items.len > max_message_bytes) buffer.shrinkRetainingCapacity(max_message_bytes);
    return .{ .invalid = try buffer.toOwnedSlice(a) };
}

fn append(a: std.mem.Allocator, buffer: *std.ArrayList(u8), failures: *usize, path: []const u8, reason: Reason) std.mem.Allocator.Error!bool {
    if (failures.* < max_errors and buffer.items.len < max_message_bytes) {
        if (failures.* != 0) try buffer.appendSlice(a, "; ");
        const location = if (path.len == 0) "arguments" else path;
        try buffer.appendSlice(a, location);
        try buffer.appendSlice(a, ": ");
        try buffer.appendSlice(a, describe(reason));
    }
    failures.* += 1;
    return false;
}

fn describe(reason: Reason) []const u8 {
    return switch (reason) {
        .expected_object => "must be an object",
        .type_mismatch => "has the wrong type",
        .missing_required => "is required",
        .unexpected_property => "is not allowed",
        .enum_mismatch => "is not one of the allowed values",
        .const_mismatch => "does not match the required value",
        .below_minimum => "is below the minimum",
        .above_maximum => "is above the maximum",
        .too_short => "is shorter than the minimum length",
        .too_long => "is longer than the maximum length",
        .too_few_items => "has too few items",
        .too_many_items => "has too many items",
        .too_few_properties => "has too few properties",
        .too_many_properties => "has too many properties",
        .no_variant_matched => "does not match any allowed schema",
        .depth_exceeded => "nests too deeply for validation",
    };
}

/// Child path for diagnostics. Keys are appended verbatim; the rendered text
/// is bounded by `max_message_bytes` regardless of key length.
fn childPath(a: std.mem.Allocator, path: []const u8, key: []const u8) std.mem.Allocator.Error![]u8 {
    return a.print("{s}/{s}", .{ path, key });
}

fn check(schema: std.json.Value, value: std.json.Value, path: []const u8, depth: usize, buffer: *std.ArrayList(u8), a: std.mem.Allocator, failures: *usize) std.mem.Allocator.Error!bool {
    if (schema == .bool) return if (schema.bool) true else try append(a, buffer, failures, path, .type_mismatch);
    if (schema != .object) return true;
    if (depth > max_depth) return try append(a, buffer, failures, path, .depth_exceeded);
    const object = schema.object;

    var ok = true;
    if (object.get("type")) |type_value| ok = (try checkType(type_value, value, path, buffer, a, failures)) and ok;
    if (!ok) return false;

    switch (value) {
        .object => |map| ok = (try checkObject(object, map, path, depth, buffer, a, failures)) and ok,
        .array => |list| ok = (try checkArray(object, list.items, path, depth, buffer, a, failures)) and ok,
        .string => |text| {
            if (object.get("minLength")) |limit| if (limit == .integer) {
                if (text.len < @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_short)) and ok;
            };
            if (object.get("maxLength")) |limit| if (limit == .integer) {
                if (text.len > @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_long)) and ok;
            };
        },
        .integer, .float, .number_string => ok = (try checkNumber(object, value, path, buffer, a, failures)) and ok,
        else => {},
    }

    if (object.get("enum")) |enum_value| {
        if (enum_value == .array and !matchesAny(enum_value.array.items, value)) ok = (try append(a, buffer, failures, path, .enum_mismatch)) and ok;
    }
    if (object.get("const")) |const_value| {
        if (!eql(const_value, value)) ok = (try append(a, buffer, failures, path, .const_mismatch)) and ok;
    }
    if (!ok) return false;

    // Composition keywords. Variants are validated with a discarded buffer so a
    // near-miss inside oneOf does not pollute the outer diagnostic.
    if (object.get("anyOf")) |variants| if (variants == .array) {
        if (!try anyVariant(a, variants.array.items, value, depth)) ok = (try append(a, buffer, failures, path, .no_variant_matched)) and ok;
    };
    if (object.get("allOf")) |variants| if (variants == .array) {
        for (variants.array.items) |variant| {
            if (!try check(variant, value, path, depth + 1, buffer, a, failures)) ok = false;
        }
    };
    if (object.get("oneOf")) |variants| if (variants == .array) {
        var matched: usize = 0;
        for (variants.array.items) |variant| {
            if (try coerces(a, variant, value, depth)) matched += 1;
        }
        if (matched != 1) ok = (try append(a, buffer, failures, path, .no_variant_matched)) and ok;
    };
    return ok;
}

fn anyVariant(a: std.mem.Allocator, variants: []const std.json.Value, value: std.json.Value, depth: usize) std.mem.Allocator.Error!bool {
    for (variants) |variant| if (try coerces(a, variant, value, depth)) return true;
    return false;
}

/// True when `value` satisfies `schema`, ignoring diagnostics.
fn coerces(a: std.mem.Allocator, schema: std.json.Value, value: std.json.Value, depth: usize) std.mem.Allocator.Error!bool {
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    var failures: usize = 0;
    return check(schema, value, "", depth + 1, &scratch, a, &failures);
}

fn checkType(type_value: std.json.Value, value: std.json.Value, path: []const u8, buffer: *std.ArrayList(u8), a: std.mem.Allocator, failures: *usize) std.mem.Allocator.Error!bool {
    switch (type_value) {
        .string => |name| return if (matchesType(name, value)) true else try append(a, buffer, failures, path, .type_mismatch),
        .array => |names| {
            for (names.items) |entry| {
                if (entry != .string) continue;
                if (matchesType(entry.string, value)) return true;
            }
            return try append(a, buffer, failures, path, .type_mismatch);
        },
        else => return true,
    }
}

fn matchesType(name: []const u8, value: std.json.Value) bool {
    if (std.mem.eql(u8, name, "object")) return value == .object;
    if (std.mem.eql(u8, name, "array")) return value == .array;
    if (std.mem.eql(u8, name, "string")) return value == .string;
    if (std.mem.eql(u8, name, "boolean")) return value == .bool;
    if (std.mem.eql(u8, name, "null")) return value == .null;
    if (std.mem.eql(u8, name, "integer")) return switch (value) {
        .integer => true,
        // Lossless parsing keeps integers as lexemes; accept an integral lexeme
        // so `{"timeout": 60}` is not misclassified as a type error.
        .number_string => |text| isIntegralLexeme(text),
        .float => |number| std.math.floor(number) == number and std.math.isFinite(number),
        else => false,
    };
    if (std.mem.eql(u8, name, "number")) return switch (value) {
        .integer, .float => true,
        .number_string => |text| std.fmt.parseFloat(f64, text) != error.InvalidCharacter,
        else => false,
    };
    return true;
}

fn isIntegralLexeme(text: []const u8) bool {
    if (std.mem.indexOfAny(u8, text, ".eE") != null) return false;
    _ = std.fmt.parseInt(i128, text, 10) catch return false;
    return true;
}

fn checkObject(schema: std.json.ObjectMap, map: std.json.ObjectMap, path: []const u8, depth: usize, buffer: *std.ArrayList(u8), a: std.mem.Allocator, failures: *usize) std.mem.Allocator.Error!bool {
    var ok = true;
    if (schema.get("required")) |required| if (required == .array) {
        for (required.array.items) |entry| {
            if (entry != .string) continue;
            if (map.get(entry.string) == null) {
                const child = try childPath(a, path, entry.string);
                defer a.free(child);
                ok = (try append(a, buffer, failures, child, .missing_required)) and ok;
            }
        }
    };
    if (schema.get("properties")) |properties| if (properties == .object) {
        for (map.keys(), map.values()) |key, entry| {
            const property = properties.object.get(key) orelse continue;
            const child = try childPath(a, path, key);
            defer a.free(child);
            if (!try check(property, entry, child, depth + 1, buffer, a, failures)) ok = false;
        }
    };
    if (schema.get("additionalProperties")) |additional| switch (additional) {
        .bool => |allowed| if (!allowed) {
            for (map.keys()) |key| {
                if (schema.get("properties")) |properties| if (properties == .object and properties.object.get(key) != null) continue;
                const child = try childPath(a, path, key);
                defer a.free(child);
                ok = (try append(a, buffer, failures, child, .unexpected_property)) and ok;
            }
        },
        .object => {
            for (map.keys(), map.values()) |key, entry| {
                if (schema.get("properties")) |properties| if (properties == .object and properties.object.get(key) != null) continue;
                const child = try childPath(a, path, key);
                defer a.free(child);
                if (!try check(additional, entry, child, depth + 1, buffer, a, failures)) ok = false;
            }
        },
        else => {},
    };
    if (schema.get("minProperties")) |limit| if (limit == .integer) {
        if (map.count() < @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_few_properties)) and ok;
    };
    if (schema.get("maxProperties")) |limit| if (limit == .integer) {
        if (map.count() > @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_many_properties)) and ok;
    };
    return ok;
}

fn checkArray(schema: std.json.ObjectMap, items: []const std.json.Value, path: []const u8, depth: usize, buffer: *std.ArrayList(u8), a: std.mem.Allocator, failures: *usize) std.mem.Allocator.Error!bool {
    var ok = true;
    if (schema.get("minItems")) |limit| if (limit == .integer) {
        if (items.len < @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_few_items)) and ok;
    };
    if (schema.get("maxItems")) |limit| if (limit == .integer) {
        if (items.len > @as(usize, @intCast(@max(limit.integer, 0)))) ok = (try append(a, buffer, failures, path, .too_many_items)) and ok;
    };
    if (schema.get("items")) |item_schema| if (item_schema == .object or item_schema == .bool) {
        for (items, 0..) |item, index| {
            const child = try a.print("{s}[{d}]", .{ path, index });
            defer a.free(child);
            if (!try check(item_schema, item, child, depth + 1, buffer, a, failures)) ok = false;
        }
    };
    return ok;
}

fn checkNumber(schema: std.json.ObjectMap, value: std.json.Value, path: []const u8, buffer: *std.ArrayList(u8), a: std.mem.Allocator, failures: *usize) std.mem.Allocator.Error!bool {
    const number = numericValue(value) orelse return true;
    var ok = true;
    if (schema.get("minimum")) |limit| if (numericValue(limit)) |bound| {
        if (number < bound) ok = (try append(a, buffer, failures, path, .below_minimum)) and ok;
    };
    if (schema.get("maximum")) |limit| if (numericValue(limit)) |bound| {
        if (number > bound) ok = (try append(a, buffer, failures, path, .above_maximum)) and ok;
    };
    return ok;
}

fn numericValue(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

/// Structural equality over parsed JSON values. Zig 0.17 has no `Value.eql`,
/// and `enum`/`const` comparisons only need value semantics, not identity.
fn eql(left: std.json.Value, right: std.json.Value) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) {
        // Treat integral floats and integers as equal so `const: 1` matches 1.0.
        if (numericValue(left)) |l| if (numericValue(right)) |r| return l == r;
        return false;
    }
    return switch (left) {
        .null => true,
        .bool => |v| v == right.bool,
        .integer => |v| v == right.integer,
        .float => |v| v == right.float,
        .number_string => |v| std.mem.eql(u8, v, right.number_string),
        .string => |v| std.mem.eql(u8, v, right.string),
        .array => |list| blk: {
            if (list.items.len != right.array.items.len) break :blk false;
            for (list.items, right.array.items) |l, r| if (!eql(l, r)) break :blk false;
            break :blk true;
        },
        .object => |map| blk: {
            if (map.count() != right.object.count()) break :blk false;
            for (map.keys(), map.values()) |key, entry| {
                const other = right.object.get(key) orelse break :blk false;
                if (!eql(entry, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn matchesAny(candidates: []const std.json.Value, value: std.json.Value) bool {
    for (candidates) |candidate| if (eql(candidate, value)) return true;
    return false;
}

test "validates required, type and enum constraints" {
    const a = std.testing.allocator;
    const schema = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"mode\":{\"type\":\"string\",\"enum\":[\"readable\",\"raw\"]},\"limit\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"mode\"],\"additionalProperties\":false}", .{});
    defer schema.deinit();

    const good = try std.json.parseFromSlice(std.json.Value, a, "{\"mode\":\"raw\",\"limit\":3}", .{});
    defer good.deinit();
    try std.testing.expect(.valid == try validate(a, schema.value, good.value));

    const missing = try std.json.parseFromSlice(std.json.Value, a, "{\"limit\":3}", .{});
    defer missing.deinit();
    const missing_outcome = try validate(a, schema.value, missing.value);
    defer if (missing_outcome == .invalid) a.free(missing_outcome.invalid);
    try std.testing.expect(missing_outcome == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, missing_outcome.invalid, "/mode") != null);

    const bad_enum = try std.json.parseFromSlice(std.json.Value, a, "{\"mode\":\"bogus\"}", .{});
    defer bad_enum.deinit();
    const enum_outcome = try validate(a, schema.value, bad_enum.value);
    defer if (enum_outcome == .invalid) a.free(enum_outcome.invalid);
    try std.testing.expect(enum_outcome == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, enum_outcome.invalid, "allowed values") != null);

    const extra = try std.json.parseFromSlice(std.json.Value, a, "{\"mode\":\"raw\",\"nope\":1}", .{});
    defer extra.deinit();
    const extra_outcome = try validate(a, schema.value, extra.value);
    defer if (extra_outcome == .invalid) a.free(extra_outcome.invalid);
    try std.testing.expect(extra_outcome == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, extra_outcome.invalid, "/nope") != null);
}

test "lossless integer lexemes satisfy the integer type" {
    const a = std.testing.allocator;
    const schema = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"timeoutSeconds\":{\"type\":\"integer\"}}}", .{});
    defer schema.deinit();
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"timeoutSeconds\":3600}", .{ .parse_numbers = false });
    defer parsed.deinit();
    try std.testing.expect(.valid == try validate(a, schema.value, parsed.value));
}

test "nested arrays, bounds and oneOf" {
    const a = std.testing.allocator;
    const schema = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"minItems\":1,\"maxItems\":2,\"items\":{\"type\":\"object\",\"required\":[\"name\"],\"properties\":{\"name\":{\"type\":\"string\"}}}},\"pick\":{\"oneOf\":[{\"type\":\"string\"},{\"type\":\"array\",\"items\":{\"type\":\"string\"}}]}}}", .{});
    defer schema.deinit();

    const good = try std.json.parseFromSlice(std.json.Value, a, "{\"items\":[{\"name\":\"a\"}],\"pick\":\"x\"}", .{});
    defer good.deinit();
    try std.testing.expect(.valid == try validate(a, schema.value, good.value));

    const too_many = try std.json.parseFromSlice(std.json.Value, a, "{\"items\":[{\"name\":\"a\"},{\"name\":\"b\"},{\"name\":\"c\"}]}", .{});
    defer too_many.deinit();
    const too_many_outcome = try validate(a, schema.value, too_many.value);
    defer if (too_many_outcome == .invalid) a.free(too_many_outcome.invalid);
    try std.testing.expect(too_many_outcome == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, too_many_outcome.invalid, "too many items") != null);

    const bad_item = try std.json.parseFromSlice(std.json.Value, a, "{\"items\":[{\"name\":1}]}", .{});
    defer bad_item.deinit();
    const bad_item_outcome = try validate(a, schema.value, bad_item.value);
    defer if (bad_item_outcome == .invalid) a.free(bad_item_outcome.invalid);
    try std.testing.expect(bad_item_outcome == .invalid);
    try std.testing.expect(std.mem.indexOf(u8, bad_item_outcome.invalid, "/items[0]/name") != null);

    const bad_pick = try std.json.parseFromSlice(std.json.Value, a, "{\"pick\":7}", .{});
    defer bad_pick.deinit();
    const bad_pick_outcome = try validate(a, schema.value, bad_pick.value);
    defer if (bad_pick_outcome == .invalid) a.free(bad_pick_outcome.invalid);
    try std.testing.expect(bad_pick_outcome == .invalid);
}

test "invalid schemas and unknown keywords fail closed" {
    const a = std.testing.allocator;
    const value = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    defer value.deinit();
    const unknown = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"patternProperties\":{\"^x\":{\"type\":\"string\"}}}", .{});
    defer unknown.deinit();
    try std.testing.expectError(error.InvalidSchema, validateDefinition(a, unknown.value));
    try std.testing.expectError(error.InvalidSchema, validate(a, unknown.value, value.value));
    const unsupported = try std.json.parseFromSlice(std.json.Value, a, "{\"$schema\":\"http://json-schema.org/draft-07/schema#\",\"type\":\"object\"}", .{});
    defer unsupported.deinit();
    try std.testing.expectError(error.InvalidSchema, validateDefinition(a, unsupported.value));
    const malformed = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"required\":\"name\"}", .{});
    defer malformed.deinit();
    try std.testing.expectError(error.InvalidSchema, validateDefinition(a, malformed.value));

    const forbidden = try std.json.parseFromSlice(std.json.Value, a, "false", .{});
    defer forbidden.deinit();
    const rejected = try validate(a, forbidden.value, value.value);
    defer if (rejected == .invalid) a.free(rejected.invalid);
    try std.testing.expect(rejected == .invalid);

    const bool_items = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"array\",\"items\":false}", .{});
    defer bool_items.deinit();
    const values = try std.json.parseFromSlice(std.json.Value, a, "[1]", .{});
    defer values.deinit();
    const invalid_item = try validate(a, bool_items.value, values.value);
    defer if (invalid_item == .invalid) a.free(invalid_item.invalid);
    try std.testing.expect(invalid_item == .invalid);
}

test "absent or non-object schemas disable validation" {
    const a = std.testing.allocator;
    const value = try std.json.parseFromSlice(std.json.Value, a, "{\"anything\":true}", .{});
    defer value.deinit();
    try std.testing.expect(.valid == try validate(a, .null, value.value));
}

test "diagnostics are bounded" {
    const a = std.testing.allocator;
    const required = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"object\",\"required\":[\"a\",\"b\",\"c\",\"d\",\"e\",\"f\",\"g\"]}", .{});
    defer required.deinit();
    const empty = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    defer empty.deinit();
    const outcome = try validate(a, required.value, empty.value);
    defer if (outcome == .invalid) a.free(outcome.invalid);
    try std.testing.expect(outcome == .invalid);
    try std.testing.expect(outcome.invalid.len <= max_message_bytes);
    // At most max_errors messages are rendered.
    try std.testing.expect(std.mem.count(u8, outcome.invalid, "; ") < max_errors);
}

test "schema validation propagates OutOfMemory instead of misreporting invalid" {
    const a = std.testing.allocator;
    const schema_doc = try std.json.parseFromSlice(
        std.json.Value,
        a,
        "{\"type\":\"object\",\"properties\":{\"items\":{\"type\":\"array\",\"items\":{\"oneOf\":[{\"type\":\"string\"},{\"type\":\"object\",\"required\":[\"name\"]}]}}}}",
        .{},
    );
    defer schema_doc.deinit();
    const valid_doc = try std.json.parseFromSlice(
        std.json.Value,
        a,
        "{\"items\":[{\"name\":\"ok\"}]}",
        .{},
    );
    defer valid_doc.deinit();

    var saw_oom = false;
    var fail_idx: usize = 0;
    while (fail_idx < 32) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = validate(fa.allocator(), schema_doc.value, valid_doc.value);
        if (res) |outcome| {
            if (outcome == .invalid) fa.allocator().free(outcome.invalid);
            try std.testing.expect(outcome == .valid);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);
}
