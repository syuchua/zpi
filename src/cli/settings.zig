//! User settings loader (`<agent-dir>/settings.json`). Uses the same bounded
//! JSON-with-comments subset as models.json and fails closed on invalid data.
const std = @import("std");
const zpi = @import("zpi");
const models_json = @import("models_json");

const max_settings_bytes = 4 * 1024 * 1024;

pub const CompactionOverride = struct {
    reserve_tokens: ?u64 = null,
    keep_recent_tokens: ?u64 = null,
};

pub const ModelCompactionEntry = struct {
    key: []const u8,
    override: CompactionOverride,
};

pub const ModelThinkingEntry = struct {
    key: []const u8,
    level: zpi.model.ThinkingLevel,
};

pub const SubagentIsolation = enum { shared, worktree, auto };

pub const ShellHookRule = struct {
    matcher: []const u8 = "*",
    command: []const u8,
    timeout_ms: u32 = 10_000,
    validate: bool = false,
};

pub const ShellHooks = struct {
    pre_tool_use: []const ShellHookRule = &.{},
    post_tool_use: []const ShellHookRule = &.{},
    stop: []const ShellHookRule = &.{},
    max_stop_retries: u8 = 1,

    pub fn isEmpty(self: ShellHooks) bool {
        return self.pre_tool_use.len == 0 and self.post_tool_use.len == 0 and self.stop.len == 0;
    }
};

pub const Settings = struct {
    default_provider: ?[]const u8 = null,
    default_model: ?[]const u8 = null,
    collapse_thinking: ?bool = null,
    collapse_tool_output: bool = true,
    security_mode: zpi.security.Mode = .compatibility,
    audit_log: ?[]const u8 = null,
    security_policy: ?[]const u8 = null,
    sandbox_mode: ?zpi.sandbox.Mode = null,
    sandbox_network: ?zpi.sandbox.Network = null,
    sandbox_required: bool = false,
    shell: ?@import("platform").shell.Preference = null,
    sandbox_extra_read_paths: []const []const u8 = &.{},
    sandbox_extra_write_paths: []const []const u8 = &.{},
    image_paste_max_bytes: usize = 2 * 1024 * 1024,
    default_thinking_level: ?zpi.model.ThinkingLevel = null,
    model_thinking_levels: []const ModelThinkingEntry = &.{},
    default_tools: ?[]const []const u8 = null,
    plugins: []const []const u8 = &.{},
    hooks: ShellHooks = .{},
    transcript_max_lines: usize = 32_768,
    subagent_isolation: ?SubagentIsolation = null,
    compaction: zpi.compaction.Settings = .{},
    compaction_overrides: []const ModelCompactionEntry = &.{},
    observation_masking: zpi.agent.observation_mask.Policy = .{},
    context_mode: zpi.context_store.Policy = .{},
    retry: zpi.agent.RetryPolicy = .{},
    max_turns: ?usize = null,
    session_dir: ?[]const u8 = null,
    hide_thinking_block: bool = false,
    hide_builtin_models: bool = false,
    tool_outputs_expanded: bool = false,
    quiet_startup: bool = false,
    theme: []const u8 = "amber",
    /// Opt in to project context. Project settings require explicit project trust.
    load_project_context: bool = false,
    /// True when load() read `<project>/.zpi/agent/settings.json`.
    project_scoped: bool = false,

    pub fn thinkingFor(self: Settings, allocator: std.mem.Allocator, provider: []const u8, model_id: []const u8) !?zpi.model.ThinkingLevel {
        if (self.model_thinking_levels.len > 0) {
            const key = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider, model_id });
            defer allocator.free(key);
            for (self.model_thinking_levels) |entry| {
                if (std.mem.eql(u8, entry.key, key)) return entry.level;
            }
        }
        return self.default_thinking_level;
    }

    pub fn compactionFor(self: Settings, allocator: std.mem.Allocator, provider: []const u8, model_id: []const u8) !zpi.compaction.Settings {
        var resolved = self.compaction;
        if (self.compaction_overrides.len > 0) {
            const key = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ provider, model_id });
            defer allocator.free(key);
            for (self.compaction_overrides) |entry| {
                if (std.mem.eql(u8, entry.key, key)) {
                    if (entry.override.reserve_tokens) |r| resolved.reserve_tokens = r;
                    if (entry.override.keep_recent_tokens) |k| resolved.keep_recent_tokens = k;
                    break;
                }
            }
        }
        return resolved;
    }
};

pub fn load(allocator: std.mem.Allocator, io: std.Io, launch_cwd: []const u8, env: *const std.process.Environ.Map) !Settings {
    const path = try settingsFilePath(allocator, launch_cwd, env);
    var settings = try readSettings(allocator, io, path);
    if (path) |settings_path| {
        const base = std.fs.path.dirname(settings_path) orelse launch_cwd;
        if (settings.audit_log) |value| settings.audit_log = try resolveSettingPath(allocator, base, env, value);
        if (settings.security_policy) |value| settings.security_policy = try resolveSettingPath(allocator, base, env, value);
        if (settings.sandbox_extra_read_paths.len > 0) {
            const resolved_reads = try allocator.alloc([]const u8, settings.sandbox_extra_read_paths.len);
            for (settings.sandbox_extra_read_paths, resolved_reads) |value, *dst| {
                dst.* = try resolveSettingPath(allocator, base, env, value);
            }
            settings.sandbox_extra_read_paths = resolved_reads;
        }
        if (settings.sandbox_extra_write_paths.len > 0) {
            const resolved_paths = try allocator.alloc([]const u8, settings.sandbox_extra_write_paths.len);
            for (settings.sandbox_extra_write_paths, resolved_paths) |value, *dst| {
                dst.* = try resolveSettingPath(allocator, base, env, value);
            }
            settings.sandbox_extra_write_paths = resolved_paths;
        }
        if (settings.plugins.len > 0) {
            const resolved_plugins = try allocator.alloc([]const u8, settings.plugins.len);
            for (settings.plugins, resolved_plugins) |value, *dst| {
                dst.* = try resolveSettingPath(allocator, base, env, value);
            }
            settings.plugins = resolved_plugins;
        }
    }
    return settings;
}

/// Read only the project's own `.zpi/agent/settings.json`, relative to the
/// project directory. An agent-directory override cannot redirect this read.
pub fn loadProjectScoped(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, env: *const std.process.Environ.Map) !Settings {
    _ = env;
    const project_root = try std.fs.path.resolveAlloc(allocator, &.{project_dir});
    const default_path = try std.fs.path.join(allocator, &.{ project_root, ".zpi", "agent", "settings.json" });
    const project = try readSettings(allocator, io, default_path);
    return .{ .load_project_context = project.load_project_context, .project_scoped = project.load_project_context };
}

fn readSettings(allocator: std.mem.Allocator, io: std.Io, path: ?[]const u8) !Settings {
    const resolved = path orelse return .{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, resolved, allocator, .limited(max_settings_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{},
        error.StreamTooLong => return error.SettingsFileTooLarge,
        else => return err,
    };
    if (text.len > max_settings_bytes) return error.SettingsFileTooLarge;
    const normalized = try models_json.normalize(allocator, text);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, normalized, .{ .parse_numbers = false }) catch return error.InvalidSettings;
    if (parsed.value != .object) return error.InvalidSettings;
    return parseObject(allocator, parsed.value);
}

fn resolveSettingPath(a: std.mem.Allocator, base: []const u8, env: *const std.process.Environ.Map, value: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(value) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidSettings;
    if (std.mem.startsWith(u8, value, "~/") or std.mem.startsWith(u8, value, "~\\")) {
        return std.fs.path.resolveAlloc(a, &.{ @import("platform").env.homeDir(env) orelse return error.MissingHome, value[2..] });
    }
    return std.fs.path.resolveAlloc(a, &.{ base, value });
}

pub fn settingsFilePath(allocator: std.mem.Allocator, launch_cwd: []const u8, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("PI_CODING_AGENT_DIR")) |agent_dir| {
        if (agent_dir.len > 0) {
            if (std.mem.indexOfScalar(u8, agent_dir, 0) != null or !std.unicode.utf8ValidateSlice(agent_dir)) return error.InvalidAgentDirectory;
            if (std.mem.eql(u8, agent_dir, "~") or std.mem.startsWith(u8, agent_dir, "~/") or std.mem.startsWith(u8, agent_dir, "~\\")) {
                const home = @import("platform").env.homeDir(env) orelse return error.MissingHome;
                const expanded = if (agent_dir.len == 1) try allocator.dupe(u8, home) else try std.fs.path.join(allocator, &.{ home, agent_dir[2..] });
                const resolved = try std.fs.path.resolveAlloc(allocator, &.{ launch_cwd, expanded });
                return try std.fs.path.join(allocator, &.{ resolved, "settings.json" });
            }
            const resolved = try std.fs.path.resolveAlloc(allocator, &.{ launch_cwd, agent_dir });
            return try std.fs.path.join(allocator, &.{ resolved, "settings.json" });
        }
    }
    const home = @import("platform").env.homeDir(env) orelse return null;
    return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent", "settings.json" });
}

fn parseObject(allocator: std.mem.Allocator, root: std.json.Value) !Settings {
    var out: Settings = .{};
    const obj = root.object;

    if (obj.get("defaultProvider")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidSettings;
        out.default_provider = v.string;
    }
    if (obj.get("defaultModel")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidSettings;
        out.default_model = v.string;
    }
    if (obj.get("collapseThinking")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.collapse_thinking = v.bool;
    }
    if (obj.get("securityMode")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.security_mode = std.meta.stringToEnum(zpi.security.Mode, v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("auditLog")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidSettings;
        out.audit_log = v.string;
    }
    if (obj.get("securityPolicy")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidSettings;
        out.security_policy = v.string;
    }
    if (obj.get("sandboxMode")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.sandbox_mode = zpi.sandbox.Mode.parse(v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("sandboxNetwork")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.sandbox_network = zpi.sandbox.Network.parse(v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("sandboxRequired")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.sandbox_required = v.bool;
    }
    if (obj.get("shell")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.shell = @import("platform").shell.Preference.parse(v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("sandboxExtraReadPaths")) |v| {
        if (v != .array or v.array.items.len > 32) return error.InvalidSettings;
        var list = try allocator.alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string or item.string.len == 0 or std.mem.indexOfScalar(u8, item.string, 0) != null or !std.unicode.utf8ValidateSlice(item.string)) return error.InvalidSettings;
            list[i] = item.string;
        }
        out.sandbox_extra_read_paths = list;
    }
    if (obj.get("sandboxExtraWritePaths")) |v| {
        if (v != .array or v.array.items.len > 32) return error.InvalidSettings;
        var list = try allocator.alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string or item.string.len == 0 or std.mem.indexOfScalar(u8, item.string, 0) != null or !std.unicode.utf8ValidateSlice(item.string)) return error.InvalidSettings;
            list[i] = item.string;
        }
        out.sandbox_extra_write_paths = list;
    }
    if (obj.get("collapseToolOutput")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.collapse_tool_output = v.bool;
    }
    if (obj.get("imagePasteMaxBytes")) |v| {
        const size = try parseNonNegativeInt(v);
        if (size == 0 or size > 2 * 1024 * 1024) return error.InvalidSettings;
        out.image_paste_max_bytes = @intCast(size);
    }
    if (obj.get("defaultThinkingLevel")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.default_thinking_level = zpi.model.ThinkingLevel.parse(v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("modelThinkingLevels")) |v| {
        if (v != .object) return error.InvalidSettings;
        var entries: std.ArrayList(ModelThinkingEntry) = .empty;
        var it = v.object.iterator();
        while (it.next()) |item| {
            if (item.value_ptr.* != .string) return error.InvalidSettings;
            const lvl = zpi.model.ThinkingLevel.parse(item.value_ptr.string) orelse return error.InvalidSettings;
            try entries.append(allocator, .{ .key = item.key_ptr.*, .level = lvl });
        }
        out.model_thinking_levels = try entries.toOwnedSlice(allocator);
    }
    if (obj.get("defaultTools")) |v| {
        if (v != .array) return error.InvalidSettings;
        var list = try allocator.alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string or item.string.len == 0) return error.InvalidSettings;
            list[i] = item.string;
        }
        out.default_tools = list;
    }
    if (obj.get("plugins")) |v| {
        if (v != .array or v.array.items.len > 8) return error.InvalidSettings;
        var list = try allocator.alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string or item.string.len == 0 or std.mem.indexOfScalar(u8, item.string, 0) != null or !std.unicode.utf8ValidateSlice(item.string)) return error.InvalidSettings;
            list[i] = item.string;
        }
        out.plugins = list;
    }
    if (obj.get("hooks")) |v| {
        if (v != .object) return error.InvalidSettings;
        if (v.object.get("preToolUse")) |arr| out.hooks.pre_tool_use = try parseHookRules(allocator, arr);
        if (v.object.get("postToolUse")) |arr| out.hooks.post_tool_use = try parseHookRules(allocator, arr);
        if (v.object.get("stop")) |arr| out.hooks.stop = try parseHookRules(allocator, arr);
        if (v.object.get("maxStopRetries")) |r| {
            const n = try parseNonNegativeInt(r);
            if (n > 3) return error.InvalidSettings;
            out.hooks.max_stop_retries = @intCast(n);
        }
    }
    if (obj.get("observationMasking")) |v| {
        if (v != .object) return error.InvalidSettings;
        if (v.object.get("enabled")) |e| {
            if (e != .bool) return error.InvalidSettings;
            out.observation_masking.enabled = e.bool;
        }
        if (v.object.get("keepRecentToolResults")) |k| {
            const val = try parseNonNegativeInt(k);
            if (val > 256) return error.InvalidSettings;
            out.observation_masking.keep_recent_tool_results = @intCast(val);
        }
        if (v.object.get("keepRecentImages")) |k| {
            const val = try parseNonNegativeInt(k);
            if (val > 64) return error.InvalidSettings;
            out.observation_masking.keep_recent_images = @intCast(val);
        }
        if (v.object.get("minTotalToolBytes")) |m| {
            const val = try parseNonNegativeInt(m);
            if (val > 64 * 1024 * 1024) return error.InvalidSettings;
            out.observation_masking.min_total_tool_bytes = @intCast(val);
        }
        if (v.object.get("minEntryBytes")) |m| {
            const val = try parseNonNegativeInt(m);
            if (val > 4 * 1024 * 1024) return error.InvalidSettings;
            out.observation_masking.min_entry_bytes = @intCast(val);
        }
    }
    if (obj.get("contextMode")) |v| {
        switch (v) {
            .string => |s| {
                out.context_mode.mode = zpi.context_store.Mode.parse(s) orelse return error.InvalidSettings;
            },
            .bool => |b| {
                out.context_mode.mode = if (b) .on else .off;
            },
            .object => |co| {
                if (co.get("mode")) |mv| {
                    if (mv != .string) return error.InvalidSettings;
                    out.context_mode.mode = zpi.context_store.Mode.parse(mv.string) orelse return error.InvalidSettings;
                }
                if (co.get("thresholdBytes")) |tv| {
                    const val = try parseNonNegativeInt(tv);
                    if (val < 1024 or val > 4 * 1024 * 1024) return error.InvalidSettings;
                    out.context_mode.threshold_bytes = @intCast(val);
                }
                if (co.get("onThresholdBytes")) |tv| {
                    const val = try parseNonNegativeInt(tv);
                    if (val < 1024 or val > 4 * 1024 * 1024) return error.InvalidSettings;
                    out.context_mode.on_threshold_bytes = @intCast(val);
                }
                if (co.get("previewHeadBytes")) |pv| {
                    const val = try parseNonNegativeInt(pv);
                    if (val > 32 * 1024) return error.InvalidSettings;
                    out.context_mode.preview_head_bytes = @intCast(val);
                }
                if (co.get("previewTailBytes")) |pv| {
                    const val = try parseNonNegativeInt(pv);
                    if (val > 32 * 1024) return error.InvalidSettings;
                    out.context_mode.preview_tail_bytes = @intCast(val);
                }
                if (co.get("maxEntries")) |ev| {
                    const val = try parseNonNegativeInt(ev);
                    if (val == 0 or val > 1024) return error.InvalidSettings;
                    out.context_mode.max_entries = @intCast(val);
                }
            },
            else => return error.InvalidSettings,
        }
    }
    if (obj.get("transcriptMaxLines")) |v| {
        const lines = try parseNonNegativeInt(v);
        if (lines < 1024 or lines > 262_144) return error.InvalidSettings;
        out.transcript_max_lines = @intCast(lines);
    }
    if (obj.get("subagentIsolation")) |v| {
        if (v != .string) return error.InvalidSettings;
        out.subagent_isolation = std.meta.stringToEnum(SubagentIsolation, v.string) orelse return error.InvalidSettings;
    }
    if (obj.get("maxTurns")) |v| {
        if (v == .null) {
            out.max_turns = null;
        } else {
            const limit = try parseNonNegativeInt(v);
            if (limit == 0 or limit > 10_000) return error.InvalidSettings;
            out.max_turns = @intCast(limit);
        }
    }
    if (obj.get("sessionDir")) |v| {
        if (v != .string or v.string.len == 0) return error.InvalidSettings;
        out.session_dir = v.string;
    }
    if (obj.get("hideThinkingBlock")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.hide_thinking_block = v.bool;
    }
    if (obj.get("hideBuiltinModels")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.hide_builtin_models = v.bool;
    }
    if (obj.get("toolOutputsExpanded")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.tool_outputs_expanded = v.bool;
    }
    if (obj.get("theme")) |v| {
        if (v != .string) return error.InvalidSettings;
        if (!std.mem.eql(u8, v.string, "amber") and !std.mem.eql(u8, v.string, "default") and
            !std.mem.eql(u8, v.string, "nord") and !std.mem.eql(u8, v.string, "catppuccin"))
        {
            return error.InvalidSettings;
        }
        out.theme = v.string;
    }
    if (obj.get("loadProjectContext")) |v| {
        if (v != .bool) return error.InvalidSettings;
        out.load_project_context = v.bool;
    }
    if (obj.get("quietStartup")) |v| {
        switch (v) {
            .bool => |b| out.quiet_startup = b,
            .string => |s| {
                if (std.mem.eql(u8, s, "header")) out.quiet_startup = false else return error.InvalidSettings;
            },
            else => return error.InvalidSettings,
        }
    }
    if (obj.get("compaction")) |comp_val| {
        if (comp_val != .object) return error.InvalidSettings;
        const cobj = comp_val.object;
        if (cobj.get("enabled")) |v| {
            if (v != .bool) return error.InvalidSettings;
            out.compaction.enabled = v.bool;
        }
        if (cobj.get("reserveTokens")) |v| out.compaction.reserve_tokens = try parseNonNegativeInt(v);
        if (cobj.get("keepRecentTokens")) |v| out.compaction.keep_recent_tokens = try parseNonNegativeInt(v);
        if (cobj.get("modelOverrides")) |ov_val| {
            if (ov_val != .object) return error.InvalidSettings;
            var entries: std.ArrayList(ModelCompactionEntry) = .empty;
            var it = ov_val.object.iterator();
            while (it.next()) |item| {
                if (item.value_ptr.* != .object) return error.InvalidSettings;
                var ov: CompactionOverride = .{};
                if (item.value_ptr.object.get("reserveTokens")) |r| ov.reserve_tokens = try parseNonNegativeInt(r);
                if (item.value_ptr.object.get("keepRecentTokens")) |k| ov.keep_recent_tokens = try parseNonNegativeInt(k);
                try entries.append(allocator, .{ .key = item.key_ptr.*, .override = ov });
            }
            out.compaction_overrides = try entries.toOwnedSlice(allocator);
        }
    }
    if (obj.get("retry")) |retry_val| {
        if (retry_val != .object) return error.InvalidSettings;
        const robj = retry_val.object;
        if (robj.get("enabled")) |v| {
            if (v != .bool) return error.InvalidSettings;
            out.retry.enabled = v.bool;
        }
        if (robj.get("maxRetries")) |v| {
            const n = try parseNonNegativeInt(v);
            if (n > 20) return error.InvalidSettings;
            out.retry.max_retries = @intCast(n);
        }
        if (robj.get("baseDelayMs")) |v| out.retry.base_delay_ms = try parseNonNegativeInt(v);
        if (robj.get("maxAgentDelayMs")) |v| out.retry.max_delay_ms = try parseNonNegativeInt(v);
    }
    return out;
}

fn parseHookRules(allocator: std.mem.Allocator, value: std.json.Value) ![]const ShellHookRule {
    if (value != .array or value.array.items.len > 16) return error.InvalidSettings;
    var list = try allocator.alloc(ShellHookRule, value.array.items.len);
    for (value.array.items, 0..) |item, i| {
        if (item != .object) return error.InvalidSettings;
        const cmd_val = item.object.get("command") orelse return error.InvalidSettings;
        if (cmd_val != .string or cmd_val.string.len == 0 or std.mem.indexOfScalar(u8, cmd_val.string, 0) != null or !std.unicode.utf8ValidateSlice(cmd_val.string)) return error.InvalidSettings;
        var matcher: []const u8 = "*";
        if (item.object.get("matcher")) |m| {
            if (m != .string or m.string.len == 0 or std.mem.indexOfScalar(u8, m.string, 0) != null or !std.unicode.utf8ValidateSlice(m.string)) return error.InvalidSettings;
            matcher = m.string;
        }
        var timeout_ms: u32 = 10_000;
        if (item.object.get("timeoutMs")) |t| {
            const raw = try parseNonNegativeInt(t);
            if (raw < 100 or raw > 60_000) return error.InvalidSettings;
            timeout_ms = @intCast(raw);
        }
        var validate = false;
        if (item.object.get("validate")) |val| {
            if (val != .bool) return error.InvalidSettings;
            validate = val.bool;
        }
        list[i] = .{
            .matcher = matcher,
            .command = cmd_val.string,
            .timeout_ms = timeout_ms,
            .validate = validate,
        };
    }
    return list;
}

fn parseNonNegativeInt(v: std.json.Value) !u64 {
    return switch (v) {
        .integer => |n| if (n < 0) error.InvalidSettings else @intCast(n),
        .number_string => |s| blk: {
            if (std.mem.indexOfAny(u8, s, ".eE+-") != null) return error.InvalidSettings;
            break :blk std.fmt.parseInt(u64, s, 10) catch return error.InvalidSettings;
        },
        else => error.InvalidSettings,
    };
}

test "settings loads defaults, per-model overrides, tools, compaction, and retry policy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "settings.json",
        .data =
        \\// user settings
        \\{
        \\  "defaultProvider": "anthropic",
        \\  "defaultModel": "claude-sonnet-4-5",
        \\  "securityMode": "secure",
        \\  "auditLog": "~/zpi-audit.jsonl",
        \\  "securityPolicy": "policy.json",
        \\  "sandboxMode": "workspace-write",
        \\  "sandboxNetwork": "on",
        \\  "sandboxRequired": true,
        \\  "sandboxExtraWritePaths": ["~/shared-cache", "./extra-out"],
        \\  "collapseThinking": false,
        \\  "collapseToolOutput": false,
        \\  "imagePasteMaxBytes": 1048576,
        \\  "defaultThinkingLevel": "medium",
        \\  "modelThinkingLevels": { "openai/gpt-5": "high" },
        \\  "defaultTools": ["-bash", "+grep"],
        \\  "plugins": ["./my-plugin"],
        \\  "subagentIsolation": "auto",
        \\  "maxTurns": 80,
        \\  "sessionDir": "~/custom-sessions",
        \\  "hideThinkingBlock": true,
        \\  "toolOutputsExpanded": true,
        \\  "quietStartup": true,
        \\  "theme": "nord",
        \\  "loadProjectContext": true,
        \\  "compaction": {
        \\    "enabled": true,
        \\    "reserveTokens": 8192,
        \\    "keepRecentTokens": 4096,
        \\    "modelOverrides": { "openai/gpt-5": { "reserveTokens": 24000 } }
        \\  },
        \\  "retry": { "enabled": false, "maxRetries": 5, "baseDelayMs": 500, "maxAgentDelayMs": 15000 },
        \\}
        ,
    });
    const dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", dir);
    try env.put("HOME", "/fixture-home");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try load(arena.allocator(), std.testing.io, ".", &env);

    try std.testing.expectEqualStrings("anthropic", s.default_provider.?);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", s.default_model.?);
    try std.testing.expectEqual(zpi.security.Mode.secure, s.security_mode);
    try std.testing.expectEqualStrings("/fixture-home/zpi-audit.jsonl", s.audit_log.?);
    try std.testing.expect(std.mem.endsWith(u8, s.security_policy.?, "/policy.json"));
    try std.testing.expectEqual(zpi.sandbox.Mode.workspace_write, s.sandbox_mode.?);
    try std.testing.expectEqual(zpi.sandbox.Network.on, s.sandbox_network.?);
    try std.testing.expect(s.sandbox_required);
    try std.testing.expectEqual(@as(usize, 2), s.sandbox_extra_write_paths.len);
    try std.testing.expectEqualStrings("/fixture-home/shared-cache", s.sandbox_extra_write_paths[0]);
    try std.testing.expect(std.mem.endsWith(u8, s.sandbox_extra_write_paths[1], "/extra-out"));
    try std.testing.expectEqual(@as(?bool, false), s.collapse_thinking);
    try std.testing.expectEqual(@as(usize, 1_048_576), s.image_paste_max_bytes);
    try std.testing.expect(!s.collapse_tool_output);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.medium, s.default_thinking_level.?);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, (try s.thinkingFor(arena.allocator(), "openai", "gpt-5")).?);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.medium, (try s.thinkingFor(arena.allocator(), "anthropic", "claude-sonnet-4-5")).?);
    try std.testing.expectEqual(@as(usize, 2), s.default_tools.?.len);
    try std.testing.expectEqualStrings("-bash", s.default_tools.?[0]);
    try std.testing.expectEqual(@as(usize, 1), s.plugins.len);
    try std.testing.expect(std.mem.endsWith(u8, s.plugins[0], "/my-plugin"));
    try std.testing.expectEqual(SubagentIsolation.auto, s.subagent_isolation.?);
    try std.testing.expectEqual(@as(?usize, 80), s.max_turns);
    var default_dir = std.testing.tmpDir(.{});
    defer default_dir.cleanup();
    try default_dir.dir.writeFile(std.testing.io, .{ .sub_path = "settings.json", .data = "{}" });
    const default_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &default_dir.sub_path, "settings.json" });
    defer std.testing.allocator.free(default_path);
    try env.put("PI_CODING_AGENT_DIR", default_path[0 .. default_path.len - "settings.json".len]);
    const defaults = try load(arena.allocator(), std.testing.io, ".", &env);
    try std.testing.expect(defaults.max_turns == null);
    try std.testing.expectEqual(zpi.security.Mode.compatibility, defaults.security_mode);
    try std.testing.expect(defaults.audit_log == null);
    try std.testing.expect(defaults.collapse_thinking == null);
    try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), defaults.image_paste_max_bytes);
    try std.testing.expect(defaults.collapse_tool_output);
    try std.testing.expectEqualStrings("~/custom-sessions", s.session_dir.?);
    try std.testing.expect(s.hide_thinking_block);
    try std.testing.expect(s.tool_outputs_expanded);
    try std.testing.expect(s.quiet_startup);
    try std.testing.expectEqualStrings("nord", s.theme);
    try std.testing.expectEqualStrings("amber", defaults.theme);
    try std.testing.expect(s.load_project_context);

    const comp_default = try s.compactionFor(arena.allocator(), "anthropic", "claude-sonnet-4-5");
    try std.testing.expectEqual(@as(u64, 8192), comp_default.reserve_tokens);
    try std.testing.expectEqual(@as(u64, 4096), comp_default.keep_recent_tokens);

    const comp_ov = try s.compactionFor(arena.allocator(), "openai", "gpt-5");
    try std.testing.expectEqual(@as(u64, 24000), comp_ov.reserve_tokens);
    try std.testing.expectEqual(@as(u64, 4096), comp_ov.keep_recent_tokens);

    try std.testing.expect(!s.retry.enabled);
    try std.testing.expectEqual(@as(u8, 5), s.retry.max_retries);
    try std.testing.expectEqual(@as(u64, 500), s.retry.base_delay_ms);
    try std.testing.expectEqual(@as(u64, 15000), s.retry.max_delay_ms);
}

test "settings parses shell hooks and transcriptMaxLines without exposing them to project settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "settings.json",
        .data =
        \\{
        \\  "transcriptMaxLines": 65536,
        \\  "hooks": {
        \\    "preToolUse": [{ "matcher": "bash", "command": "echo pre", "timeoutMs": 5000 }],
        \\    "postToolUse": [{ "matcher": "write|edit", "command": "echo post" }],
        \\    "stop": [{ "command": "echo stop" }]
        \\  }
        \\}
        ,
    });
    const dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(dir);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try load(arena.allocator(), std.testing.io, ".", &env);
    try std.testing.expectEqual(@as(usize, 65536), s.transcript_max_lines);
    try std.testing.expectEqual(@as(usize, 1), s.hooks.pre_tool_use.len);
    try std.testing.expectEqualStrings("bash", s.hooks.pre_tool_use[0].matcher);
    try std.testing.expectEqual(@as(u32, 5000), s.hooks.pre_tool_use[0].timeout_ms);
    try std.testing.expectEqual(@as(usize, 1), s.hooks.post_tool_use.len);
    try std.testing.expectEqual(@as(usize, 1), s.hooks.stop.len);
    try std.testing.expectEqualStrings("*", s.hooks.stop[0].matcher);
}

test "load parses observationMasking.keepRecentImages" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "settings.json",
        .data =
        \\{
        \\  "observationMasking": {
        \\    "enabled": true,
        \\    "keepRecentToolResults": 4,
        \\    "keepRecentImages": 2
        \\  }
        \\}
        ,
    });
    const dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(dir);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try load(arena.allocator(), std.testing.io, ".", &env);
    try std.testing.expect(s.observation_masking.enabled);
    try std.testing.expectEqual(@as(usize, 4), s.observation_masking.keep_recent_tool_results);
    try std.testing.expectEqual(@as(usize, 2), s.observation_masking.keep_recent_images);
}
