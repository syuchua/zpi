//! Declarative Skill Tool Registration.
//!
//! Skills discovered by `skills.zig` may ship a bounded `tools.json` alongside
//! `SKILL.md` to declare parameterized CLI/script tools with JSON Schemas.
//!
//! Security model:
//! - Discovery NEVER executes any file or command.
//! - Project-level skills are only discovered when `--trust-project-skills` is
//!   explicitly enabled.
//! - Arguments are substituted strictly into individual `argv` elements (NEVER
//!   interpolated through `/bin/sh -c`), preventing shell injection.
//! - `argv[0]` cannot be controlled by model arguments (only literal binary or
//!   `{{skill_dir}}/...` without `..` traversal).
//! - Every invocation is classified as `Capability.process_exec` with
//!   `Source.skill`, passes through policy authorization, audit logging, and
//!   executes via `sandbox_mod.spawn` with process-group timeout/cancel cleanup.
const std = @import("std");
const child_process = @import("platform").process;
const agent = @import("agent");
const model = @import("model");
const sandbox_mod = @import("sandbox");

pub const max_tools_file_bytes: usize = 64 * 1024;
pub const max_tools_per_skill: usize = 16;
pub const max_total_skill_tools: usize = 64;
pub const max_argv_len: usize = 128;
pub const max_arg_bytes: usize = 16 * 1024;
pub const max_output_bytes: usize = 50 * 1024;
pub const default_timeout_ms: u32 = 30_000;
pub const max_timeout_ms: u32 = 300_000;

pub const SkillRef = struct {
    name: []const u8,
    base_dir: []const u8,
};

pub const CwdMode = enum { workspace, skill_dir };

pub const ArgSpec = union(enum) {
    template: []const u8,
    flag_when: struct { flag: []const u8, when: []const u8 },
    flag_arg: struct { flag: []const u8, arg: []const u8 },
};

pub const Entry = struct {
    skill_name: []const u8,
    skill_dir: []const u8,
    tool_name: []const u8,
    argv_specs: []const ArgSpec,
    required_params: []const []const u8,
    cwd_mode: CwdMode = .workspace,
    timeout_ms: u32 = default_timeout_ms,
    sandbox: sandbox_mod.Config = .{},

    pub fn execute(context: ?*anyopaque, ctx: agent.ToolContext, arguments: std.json.Value) anyerror!agent.ToolResult {
        const self: *const Entry = @ptrCast(@alignCast(context.?));
        if (arguments != .object) return error.InvalidSkillToolArguments;
        if (ctx.cancel) |c| if (c.isCanceled()) return error.Canceled;

        for (self.required_params) |req| {
            const val = arguments.object.get(req) orelse return error.MissingSkillToolArgument;
            if (val == .null) return error.MissingSkillToolArgument;
        }

        const argv = try renderArgv(ctx.allocator, self, ctx.cwd, arguments);
        defer {
            for (argv) |item| ctx.allocator.free(item);
            ctx.allocator.free(argv);
        }

        const run_cwd = switch (self.cwd_mode) {
            .workspace => ctx.cwd,
            .skill_dir => self.skill_dir,
        };

        var child = try sandbox_mod.spawn(ctx.allocator, ctx.io, self.sandbox, .{
            .argv = argv,
            .cwd = run_cwd,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .extra_read_paths = &.{self.skill_dir},
        });
        errdefer {
            if (child.id) |pid| child_process.stopGroup(pid, .kill);
            child.kill(ctx.io);
        }

        const Output = struct {
            bytes: []u8,
            truncated: bool,
            term: std.process.Child.Term,
        };

        const Runner = struct {
            fn collect(a: std.mem.Allocator, io: std.Io, ch: *std.process.Child) anyerror!Output {
                var combined: std.ArrayList(u8) = .empty;
                errdefer combined.deinit(a);
                var truncated = false;
                var buf: [4096]u8 = undefined;

                if (ch.stdout) |stdout_file| {
                    while (true) {
                        const n = stdout_file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                            error.EndOfStream => break,
                            else => return err,
                        };
                        if (n == 0) break;
                        const remaining = max_output_bytes -| combined.items.len;
                        if (remaining > 0) {
                            const take = @min(remaining, n);
                            try combined.appendSlice(a, buf[0..take]);
                            if (take < n) truncated = true;
                        } else {
                            truncated = true;
                        }
                    }
                }
                if (ch.stderr) |stderr_file| {
                    while (true) {
                        const n = stderr_file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                            error.EndOfStream => break,
                            else => return err,
                        };
                        if (n == 0) break;
                        const remaining = max_output_bytes -| combined.items.len;
                        if (remaining > 0) {
                            const take = @min(remaining, n);
                            try combined.appendSlice(a, buf[0..take]);
                            if (take < n) truncated = true;
                        } else {
                            truncated = true;
                        }
                    }
                }
                const term = try ch.wait(io);
                return .{
                    .bytes = try combined.toOwnedSlice(a),
                    .truncated = truncated,
                    .term = term,
                };
            }

            fn waitTimeout(io: std.Io, ms: u32) std.Io.Cancelable!void {
                try io.sleep(.fromMilliseconds(ms), .awake);
            }

            fn waitCancel(cancel: model.Cancel, io: std.Io) std.Io.Cancelable!void {
                try cancel.wait(io);
            }
        };

        const Completion = union(enum) {
            done: anyerror!Output,
            timer: std.Io.Cancelable!void,
            cancel: std.Io.Cancelable!void,
        };
        var storage: [3]Completion = undefined;
        var select = std.Io.Select(Completion).init(ctx.io, &storage);
        defer while (select.cancel()) |item| switch (item) {
            .done => |res| if (res) |out| ctx.allocator.free(out.bytes) else |_| {},
            .timer, .cancel => {},
        };

        try select.concurrent(.timer, Runner.waitTimeout, .{ ctx.io, self.timeout_ms });
        try select.concurrent(.done, Runner.collect, .{ ctx.allocator, ctx.io, &child });
        if (ctx.cancel) |c| try select.concurrent(.cancel, Runner.waitCancel, .{ c, ctx.io });

        const out = switch (try select.await()) {
            .done => |res| try res,
            .timer => |t| {
                if (child.id) |pid| child_process.stopGroup(pid, .kill);
                child.kill(ctx.io);
                try t;
                return .{
                    .text = try std.fmt.allocPrint(ctx.allocator, "Skill tool '{s}' timed out after {d}ms", .{ self.tool_name, self.timeout_ms }),
                    .is_error = true,
                };
            },
            .cancel => |c| {
                if (child.id) |pid| child_process.stopGroup(pid, .kill);
                child.kill(ctx.io);
                try c;
                return error.Canceled;
            },
        };
        defer ctx.allocator.free(out.bytes);

        const exit_ok = switch (out.term) {
            .exited => |code| code == 0,
            else => false,
        };

        var result_buf: std.ArrayList(u8) = .empty;
        errdefer result_buf.deinit(ctx.allocator);
        if (out.bytes.len > 0) {
            try result_buf.appendSlice(ctx.allocator, out.bytes);
        } else if (exit_ok) {
            try result_buf.appendSlice(ctx.allocator, "(no output)");
        }
        if (out.truncated) {
            try result_buf.appendSlice(ctx.allocator, "\n[output truncated at 50KB]");
        }
        if (!exit_ok) {
            const suffix = switch (out.term) {
                .exited => |code| try std.fmt.allocPrint(ctx.allocator, "\n[exit code {d}]", .{code}),
                .signal => |sig| try std.fmt.allocPrint(ctx.allocator, "\n[terminated by signal {d}]", .{@backingInt(sig)}),
                else => try ctx.allocator.dupe(u8, "\n[process terminated abnormally]"),
            };
            defer ctx.allocator.free(suffix);
            try result_buf.appendSlice(ctx.allocator, suffix);
        }

        return .{
            .text = try result_buf.toOwnedSlice(ctx.allocator),
            .is_error = !exit_ok,
        };
    }
};

/// Discovers declarative `tools.json` manifests inside each skill directory and
/// appends validated `agent.Tool` definitions onto `existing_tools`.
/// All allocations belong to the invocation arena `a`.
pub fn combine(
    a: std.mem.Allocator,
    io: std.Io,
    skills: []const SkillRef,
    sandbox_cfg: sandbox_mod.Config,
    existing_tools: []const agent.Tool,
) ![]const agent.Tool {
    var result: std.ArrayList(agent.Tool) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, existing_tools);

    var added_total: usize = 0;
    for (skills) |skill| {
        const manifest_path = try std.fs.path.join(a, &.{ skill.base_dir, "tools.json" });
        const stat = std.Io.Dir.cwd().statFile(io, manifest_path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (stat.kind != .file) return error.InvalidSkillToolsFile;
        if (stat.size > max_tools_file_bytes) return error.SkillToolsFileTooLarge;

        const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, a, .limited(max_tools_file_bytes + 1)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.StreamTooLong => return error.SkillToolsFileTooLarge,
            else => return err,
        };
        if (bytes.len > max_tools_file_bytes or !std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) {
            return error.InvalidSkillToolsFile;
        }

        const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch return error.InvalidSkillToolsFile;
        if (parsed.value != .object) return error.InvalidSkillToolsFile;
        const tools_val = parsed.value.object.get("tools") orelse return error.InvalidSkillToolsFile;
        if (tools_val != .array) return error.InvalidSkillToolsFile;
        if (tools_val.array.items.len > max_tools_per_skill) return error.TooManySkillTools;

        for (tools_val.array.items) |item| {
            if (added_total >= max_total_skill_tools) return error.TooManySkillTools;
            if (item != .object) return error.InvalidSkillToolsFile;

            const raw_name = jsonStr(item, "name") orelse return error.InvalidSkillToolsFile;
            if (!validIdentifier(raw_name)) return error.InvalidSkillToolName;

            const desc = jsonStr(item, "description") orelse return error.InvalidSkillToolsFile;
            if (desc.len == 0 or desc.len > 4096) return error.InvalidSkillToolsFile;

            const schema = item.object.get("parameters") orelse return error.InvalidSkillToolsFile;
            if (schema != .object) return error.InvalidSkillToolsFile;
            agent.schema.validateDefinition(a, schema) catch return error.InvalidSkillToolsFile;
            const schema_type = jsonStr(schema, "type") orelse return error.InvalidSkillToolsFile;
            if (!std.mem.eql(u8, schema_type, "object")) return error.InvalidSkillToolsFile;

            const argv_val = item.object.get("argv") orelse return error.InvalidSkillToolsFile;
            if (argv_val != .array or argv_val.array.items.len == 0 or argv_val.array.items.len > max_argv_len) {
                return error.InvalidSkillToolsFile;
            }

            const specs = try parseArgvSpecs(a, argv_val.array.items);
            const required_params = try parseRequiredParams(a, schema);

            var cwd_mode: CwdMode = .workspace;
            if (item.object.get("cwd")) |cwd_val| {
                if (cwd_val != .string) return error.InvalidSkillToolsFile;
                if (std.mem.eql(u8, cwd_val.string, "workspace")) {
                    cwd_mode = .workspace;
                } else if (std.mem.eql(u8, cwd_val.string, "skill_dir")) {
                    cwd_mode = .skill_dir;
                } else return error.InvalidSkillToolsFile;
            }

            var timeout_ms: u32 = default_timeout_ms;
            if (item.object.get("timeoutMs")) |tv| {
                const parsed_ms = parsePositiveU32(tv) orelse return error.InvalidSkillToolsFile;
                if (parsed_ms == 0 or parsed_ms > max_timeout_ms) return error.InvalidSkillToolsFile;
                timeout_ms = parsed_ms;
            }

            const function_name = try buildFunctionName(a, skill.name, raw_name);
            for (result.items) |existing| {
                if (std.mem.eql(u8, existing.definition.name, function_name)) {
                    return error.SkillToolNameCollision;
                }
            }

            const entry = try a.create(Entry);
            entry.* = .{
                .skill_name = try a.dupe(u8, skill.name),
                .skill_dir = try a.dupe(u8, skill.base_dir),
                .tool_name = function_name,
                .argv_specs = specs,
                .required_params = required_params,
                .cwd_mode = cwd_mode,
                .timeout_ms = timeout_ms,
                .sandbox = sandbox_cfg,
            };

            try result.append(a, .{
                .context = entry,
                .execute = Entry.execute,
                .capability = .process_exec,
                .source = .skill,
                .definition = .{
                    .name = function_name,
                    .description = try a.dupe(u8, desc),
                    .parameters = try agent.cloneValue(a, schema, 0),
                },
            });
            added_total += 1;
        }
    }

    return result.toOwnedSlice(a);
}

fn parseArgvSpecs(a: std.mem.Allocator, items: []const std.json.Value) ![]const ArgSpec {
    var specs: std.ArrayList(ArgSpec) = .empty;
    for (items, 0..) |item, idx| {
        if (item == .string) {
            const s = item.string;
            if (s.len > max_arg_bytes or std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidSkillToolsFile;
            if (idx == 0) {
                try validateExecutableTemplate(s);
            }
            try specs.append(a, .{ .template = try a.dupe(u8, s) });
        } else if (item == .object) {
            if (idx == 0) return error.InvalidSkillToolsFile;
            const flag = jsonStr(item, "flag") orelse return error.InvalidSkillToolsFile;
            if (flag.len == 0 or flag.len > 256 or std.mem.indexOfScalar(u8, flag, 0) != null) return error.InvalidSkillToolsFile;
            if (jsonStr(item, "when")) |when_key| {
                if (!validIdentifier(when_key)) return error.InvalidSkillToolsFile;
                try specs.append(a, .{ .flag_when = .{ .flag = try a.dupe(u8, flag), .when = try a.dupe(u8, when_key) } });
            } else if (jsonStr(item, "arg")) |arg_key| {
                if (!validIdentifier(arg_key)) return error.InvalidSkillToolsFile;
                try specs.append(a, .{ .flag_arg = .{ .flag = try a.dupe(u8, flag), .arg = try a.dupe(u8, arg_key) } });
            } else return error.InvalidSkillToolsFile;
        } else return error.InvalidSkillToolsFile;
    }
    return specs.toOwnedSlice(a);
}

/// Ensures `argv[0]` is NEVER controlled by model parameters: only a literal
/// binary/path or `{{skill_dir}}/<relative-path>` without `..` traversal.
fn validateExecutableTemplate(tmpl: []const u8) !void {
    if (tmpl.len == 0) return error.InvalidSkillToolExecutable;
    if (std.mem.indexOf(u8, tmpl, "{{") == null) return;
    if (!std.mem.startsWith(u8, tmpl, "{{skill_dir}}/")) return error.InvalidSkillToolExecutable;
    const rest = tmpl["{{skill_dir}}/".len..];
    if (rest.len == 0 or std.mem.indexOf(u8, rest, "{{") != null or std.mem.indexOf(u8, rest, "}}") != null) {
        return error.InvalidSkillToolExecutable;
    }
    var it = std.mem.splitScalar(u8, rest, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.InvalidSkillToolExecutable;
    }
}

fn parseRequiredParams(a: std.mem.Allocator, schema: std.json.Value) ![]const []const u8 {
    const req_val = schema.object.get("required") orelse return &.{};
    if (req_val != .array) return error.InvalidSkillToolsFile;
    var out: std.ArrayList([]const u8) = .empty;
    for (req_val.array.items) |item| {
        if (item != .string or item.string.len == 0) return error.InvalidSkillToolsFile;
        try out.append(a, try a.dupe(u8, item.string));
    }
    return out.toOwnedSlice(a);
}

fn renderArgv(
    a: std.mem.Allocator,
    entry: *const Entry,
    workspace_cwd: []const u8,
    arguments: std.json.Value,
) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| a.free(item);
        out.deinit(a);
    }

    for (entry.argv_specs) |spec| {
        switch (spec) {
            .template => |tmpl| {
                const rendered = try renderTemplate(a, tmpl, entry.skill_dir, workspace_cwd, arguments);
                if (rendered.len > max_arg_bytes or std.mem.indexOfScalar(u8, rendered, 0) != null) {
                    a.free(rendered);
                    return error.InvalidSkillToolArguments;
                }
                try out.append(a, rendered);
            },
            .flag_when => |fw| {
                if (arguments.object.get(fw.when)) |val| {
                    if (val == .bool and val.bool) {
                        try out.append(a, try a.dupe(u8, fw.flag));
                    }
                }
            },
            .flag_arg => |fa| {
                if (arguments.object.get(fa.arg)) |val| {
                    if (val != .null) {
                        const s = try stringifyScalarArg(a, val);
                        errdefer a.free(s);
                        if (s.len > max_arg_bytes or std.mem.indexOfScalar(u8, s, 0) != null) return error.InvalidSkillToolArguments;
                        try out.append(a, try a.dupe(u8, fa.flag));
                        try out.append(a, s);
                    }
                }
            },
        }
    }
    if (out.items.len == 0 or out.items.len > max_argv_len) return error.InvalidSkillToolArguments;
    return out.toOwnedSlice(a);
}

fn renderTemplate(
    a: std.mem.Allocator,
    tmpl: []const u8,
    skill_dir: []const u8,
    workspace_cwd: []const u8,
    arguments: std.json.Value,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var pos: usize = 0;
    while (pos < tmpl.len) {
        const start = std.mem.indexOfPos(u8, tmpl, pos, "{{") orelse {
            try out.appendSlice(a, tmpl[pos..]);
            break;
        };
        try out.appendSlice(a, tmpl[pos..start]);
        const end = std.mem.indexOfPos(u8, tmpl, start + 2, "}}") orelse return error.InvalidSkillToolsFile;
        const key = std.mem.trim(u8, tmpl[start + 2 .. end], " \t");
        if (std.mem.eql(u8, key, "skill_dir")) {
            try out.appendSlice(a, skill_dir);
        } else if (std.mem.eql(u8, key, "workspace")) {
            try out.appendSlice(a, workspace_cwd);
        } else {
            const val = arguments.object.get(key) orelse return error.MissingSkillToolArgument;
            const s = try stringifyScalarArg(a, val);
            defer a.free(s);
            try out.appendSlice(a, s);
        }
        pos = end + 2;
    }
    return out.toOwnedSlice(a);
}

fn stringifyScalarArg(a: std.mem.Allocator, val: std.json.Value) ![]u8 {
    return switch (val) {
        .string => |s| try a.dupe(u8, s),
        .integer => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .number_string => |s| try a.dupe(u8, s),
        .bool => |b| try a.dupe(u8, if (b) "true" else "false"),
        else => error.InvalidSkillToolArguments,
    };
}

fn buildFunctionName(a: std.mem.Allocator, skill_name: []const u8, tool_name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "skill__");
    for (skill_name) |c| try out.append(a, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    try out.appendSlice(a, "__");
    for (tool_name) |c| try out.append(a, if (std.ascii.isAlphanumeric(c) or c == '_') c else '_');
    if (out.items.len > 64) return error.SkillToolNameTooLong;
    return out.toOwnedSlice(a);
}

fn validIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

fn jsonStr(obj: std.json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn parsePositiveU32(val: std.json.Value) ?u32 {
    return switch (val) {
        .integer => |i| if (i > 0 and i <= std.math.maxInt(u32)) @intCast(i) else null,
        .number_string => |s| std.fmt.parseInt(u32, s, 10) catch null,
        else => null,
    };
}

test "skill_tools registers declarative tools, blocks argv[0] injection, and executes without shell interpolation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const skill_dir = try std.fs.path.join(std.testing.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "demo-skill" });
    defer std.testing.allocator.free(skill_dir);

    try tmp.dir.createDirPath(io, "demo-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "demo-skill/tools.json",
        .data =
        \\{
        \\  "tools": [
        \\    {
        \\      "name": "echo-args",
        \\      "description": "Echo arguments safely without shell interpolation",
        \\      "parameters": {
        \\        "type": "object",
        \\        "properties": {
        \\          "msg": { "type": "string" },
        \\          "loud": { "type": "boolean" },
        \\          "tag": { "type": "string" }
        \\        },
        \\        "required": ["msg"]
        \\      },
        \\      "argv": [
        \\        "/bin/echo",
        \\        {"flag": "LOUD", "when": "loud"},
        \\        {"flag": "--tag", "arg": "tag"},
        \\        "{{msg}}"
        \\      ]
        \\    }
        \\  ]
        \\}
        ,
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tools = try combine(a, io, &.{.{ .name = "demo-skill", .base_dir = skill_dir }}, .{}, &.{});
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("skill__demo_skill__echo_args", tools[0].definition.name);
    try std.testing.expectEqual(agent.security.Capability.process_exec, tools[0].capability.?);
    try std.testing.expectEqual(agent.security.Source.skill, tools[0].source);

    // Execute with shell metacharacters in `msg` — MUST be passed literally, NOT evaluated by a shell!
    const args = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"msg\":\"hello; echo PWNED\",\"loud\":true,\"tag\":\"v1\"}", .{});
    const res = try tools[0].execute(tools[0].context, .{
        .allocator = a,
        .io = io,
        .cwd = cwd,
    }, args);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("LOUD --tag v1 hello; echo PWNED\n", res.text);

    // Reject model-controlled executable in argv[0].
    try std.testing.expectError(error.InvalidSkillToolExecutable, validateExecutableTemplate("{{cmd}}"));
    try std.testing.expectError(error.InvalidSkillToolExecutable, validateExecutableTemplate("{{skill_dir}}/../escape.sh"));
    try validateExecutableTemplate("{{skill_dir}}/scripts/run.sh");
    try validateExecutableTemplate("git");
}
