//! Sandbox confinement controls, path grants, settings status, and session mode switching for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const settings_mod = @import("settings");
const harness_mod = @import("../harness.zig");
const Harness = harness_mod.Harness;
const agent = zpi.agent;

/// Activate the full-access preset for this process. Existing explicit deny rules still apply.
pub fn enableFullAccess(self: *Harness) !void {
    if (self.unattended) return error.UnattendedRequiresSecureMode;
    if (self.require_sandbox) return error.SandboxRequired;
    if (self.runtime.running or self.bgRunningCount() > 0) return error.AgentBusy;
    self.authorization_mutex.lockUncancelable(self.io);
    defer self.authorization_mutex.unlock(self.io);
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    self.security_policy.mode = .compatibility;
    self.sandbox.mode = .off;
    self.sandbox.env_isolation = .inherit;
    self.sandbox.restrict_reads = false;
    self.sandbox_degraded = false;
    self.sandbox_summary = "off (full access)";
    self.tool_set.updateSandbox(self.sandbox);
    self.tool_set.setUnsandboxedEscalationAllowed(self.canEscalateUnsandboxedBash());
    self.full_access = true;
}

/// Toggle or switch the live sandbox mode (`off`, `workspace-write`, `read-only`).
/// Refuses disabling confinement when `--security secure`, `--require-sandbox`, or
/// `--unattended` is active.
pub fn setSandboxMode(self: *Harness, mode: zpi.sandbox.Mode) !void {
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    if (mode == .off) {
        if (self.security_policy.mode == .secure or self.require_sandbox or self.unattended) {
            return error.SandboxRequired;
        }
        self.sandbox.mode = .off;
        self.sandbox_degraded = false;
        self.sandbox_summary = "off (disabled in session)";
        self.tool_set.updateSandbox(self.sandbox);
        return;
    }
    const backend = try zpi.sandbox.detectBackend(self.io, self.sandbox.backend);
    self.sandbox.mode = mode;
    self.full_access = false;
    self.sandbox_degraded = false;
    const a = self.arena.allocator();
    self.sandbox_summary = if (!self.sandbox.restrict_reads and mode == .workspace_write)
        try std.fmt.allocPrint(a, "workspace-write + /tmp ({s})", .{@tagName(backend)})
    else
        try std.fmt.allocPrint(a, "{s} ({s})", .{ mode.name(), @tagName(backend) });
    self.tool_set.updateSandbox(self.sandbox);
}

/// Resolve a user-supplied or tool-supplied path into the canonical directory
/// suitable for granting extra sandbox read/write access.
pub fn resolveGrantDirectory(self: *Harness, a: std.mem.Allocator, raw_path: []const u8, allow_missing: bool) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidPath;
    const expanded = blk: {
        if (std.mem.eql(u8, trimmed, "~") or std.mem.startsWith(u8, trimmed, "~/") or std.mem.startsWith(u8, trimmed, "~\\")) {
            const home = @import("platform").env.homeDir(self.environ) orelse return error.MissingHome;
            if (trimmed.len == 1) break :blk try a.dupe(u8, home);
            break :blk try std.fs.path.join(a, &.{ home, trimmed[2..] });
        }
        break :blk try a.dupe(u8, trimmed);
    };
    defer a.free(expanded);
    const canonical = try zpi.sandbox.canonicalizePath(a, self.io, self.cwd, expanded, allow_missing);
    errdefer a.free(canonical);
    if (std.Io.Dir.cwd().statFile(self.io, canonical, .{})) |stat| {
        if (stat.kind == .directory) return canonical;
        const parent = std.fs.path.dirname(canonical) orelse return canonical;
        const dup = try a.dupe(u8, parent);
        a.free(canonical);
        return dup;
    } else |_| {
        const parent = std.fs.path.dirname(canonical) orelse return canonical;
        const dup = try a.dupe(u8, parent);
        a.free(canonical);
        return dup;
    }
}

/// Hot-grant an extra canonical directory for read or read+write access in the live sandbox.
pub fn grantSandboxPath(self: *Harness, a: std.mem.Allocator, canonical_dir: []const u8, write_access: bool) ![]u8 {
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    const arena = self.arena.allocator();
    const existing = if (write_access) self.sandbox.extra_write_paths else self.sandbox.extra_read_paths;
    for (existing) |p| {
        if (std.mem.eql(u8, p, canonical_dir)) return a.dupe(u8, canonical_dir);
    }
    if (existing.len >= 32) return error.TooManySandboxPaths;
    const next = try arena.alloc([]const u8, existing.len + 1);
    @memcpy(next[0..existing.len], existing);
    next[existing.len] = try arena.dupe(u8, canonical_dir);
    if (write_access) {
        self.sandbox.extra_write_paths = next;
    } else {
        self.sandbox.extra_read_paths = next;
    }
    self.tool_set.updateSandbox(self.sandbox);
    return a.dupe(u8, canonical_dir);
}

/// Remove a directory from live extra read/write sandbox paths.
pub fn revokeSandboxPath(self: *Harness, canonical_dir: []const u8) !bool {
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    const arena = self.arena.allocator();
    var removed = false;
    if (self.sandbox.extra_read_paths.len > 0) {
        var kept: std.ArrayList([]const u8) = .empty;
        for (self.sandbox.extra_read_paths) |p| {
            if (std.mem.eql(u8, p, canonical_dir)) {
                removed = true;
            } else {
                try kept.append(arena, p);
            }
        }
        if (removed) self.sandbox.extra_read_paths = try kept.toOwnedSlice(arena);
    }
    if (self.sandbox.extra_write_paths.len > 0) {
        var removed_w = false;
        var kept: std.ArrayList([]const u8) = .empty;
        for (self.sandbox.extra_write_paths) |p| {
            if (std.mem.eql(u8, p, canonical_dir)) {
                removed_w = true;
                removed = true;
            } else {
                try kept.append(arena, p);
            }
        }
        if (removed_w) self.sandbox.extra_write_paths = try kept.toOwnedSlice(arena);
    }
    if (removed) self.tool_set.updateSandbox(self.sandbox);
    return removed;
}

pub fn formatSandboxStatusAlloc(self: *Harness, a: std.mem.Allocator) ![]u8 {
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "Sandbox: {s}\n", .{self.sandbox_summary});
    try out.print(a, "  Mode: {s}  ·  Network: {s}  ·  Restrict reads: {s}\n", .{
        self.sandbox.mode.name(),
        @tagName(self.sandbox.network),
        if (self.sandbox.restrict_reads) "yes" else "no",
    });
    try out.print(a, "  Workspace: {s}\n", .{self.sandbox.workspace});
    try out.appendSlice(a, "  Extra readable paths (sandboxExtraReadPaths):\n");
    if (self.sandbox.extra_read_paths.len == 0) {
        try out.appendSlice(a, "    (none)\n");
    } else {
        for (self.sandbox.extra_read_paths) |p| try out.print(a, "    - {s}\n", .{p});
    }
    try out.appendSlice(a, "  Extra writable paths (sandboxExtraWritePaths):\n");
    if (self.sandbox.extra_write_paths.len == 0) {
        try out.appendSlice(a, "    (none)\n");
    } else {
        for (self.sandbox.extra_write_paths) |p| try out.print(a, "    - {s}\n", .{p});
    }
    try out.appendSlice(a, "\nUsage: /sandbox [status|off|on|mode <off|workspace-write|read-only>] [--save]\n       /sandbox allow <read|write> <path> [--save]\n       /sandbox remove <path> [--save]\n");
    return out.toOwnedSlice(a);
}

pub fn formatSettingsStatusAlloc(self: *Harness, a: std.mem.Allocator) ![]u8 {
    const pinned = self.snapshotModelConfig();
    defer pinned.deinit();
    self.sandbox_mutex.lockUncancelable(self.io);
    defer self.sandbox_mutex.unlock(self.io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const settings_path = settings_mod.settingsFilePath(a, self.host_cwd, self.environ) catch null;
    defer if (settings_path) |p| a.free(p);
    try out.print(a, "Settings ({s}):\n", .{settings_path orelse "default / not created"});
    try out.print(a, "  Model: {s}/{s} (thinking: {s})\n", .{
        pinned.selection.provider,
        pinned.selection.model,
        @tagName(pinned.thinking_level),
    });
    try out.print(a, "  Theme: {s}  ·  Quiet startup: {s}  ·  Collapse tools: {s}\n", .{
        if (self.settings.theme.len > 0) self.settings.theme else "amber",
        if (self.settings.quiet_startup) "yes" else "no",
        if (self.settings.collapse_tool_output) "yes" else "no",
    });
    try out.print(a, "  Security: {s}  ·  Sandbox: {s}\n", .{
        @tagName(self.security_policy.mode),
        self.sandbox_summary,
    });
    try out.print(a, "  Extra read paths: {d}  ·  Extra write paths: {d}\n", .{
        self.sandbox.extra_read_paths.len,
        self.sandbox.extra_write_paths.len,
    });
    try out.print(a, "  Compaction: {s} (reserve {d} tok, keep {d} tok)\n", .{
        if (self.settings.compaction.enabled) "on" else "off",
        self.settings.compaction.reserve_tokens,
        self.settings.compaction.keep_recent_tokens,
    });
    try out.print(a, "  Prompt Cache: {s} (ttl: {s}, retention: {s})\n", .{
        if (self.settings.prompt_cache.enabled) "on" else "off",
        @tagName(self.settings.prompt_cache.ttl),
        self.settings.prompt_cache.retention.wireValue() orelse "default",
    });
    try out.print(a, "  Observation Masking: {s} (keep {d} tools, batch {d}, keep {d} images)\n", .{
        if (self.runtime.observation_masking.enabled) "on" else "off",
        self.runtime.observation_masking.keep_recent_tool_results,
        self.runtime.observation_masking.batch_step,
        self.runtime.observation_masking.keep_recent_images,
    });
    const cm_stats = self.context_store.stats();
    try out.print(a, "  Context Mode: {s} (threshold {d} KiB, {d} indexed, ~{d} tok saved)\n", .{
        cm_stats.mode.name(),
        cm_stats.threshold_bytes / 1024,
        cm_stats.indexed_count,
        cm_stats.tokens_saved_estimate,
    });
    try out.print(a, "  Retry: {s} (max {d}, base {d}ms, cap {d}ms)\n", .{
        if (self.runtime.retry.enabled) "on" else "off",
        self.runtime.retry.max_retries,
        self.runtime.retry.base_delay_ms,
        self.runtime.retry.max_delay_ms,
    });
    try out.print(a, "  Subagent isolation: {s}\n", .{@tagName(self.subagent_isolation)});
    if (!self.settings.routing.isEmpty()) {
        try out.appendSlice(a, "  Routing:\n");
        if (self.settings.routing.compaction) |c| try out.print(a, "    compaction:       {s}\n", .{c});
        if (self.settings.routing.subagent) |s| try out.print(a, "    subagent:         {s}\n", .{s});
        if (self.settings.routing.subagent_read_only) |sr| try out.print(a, "    subagentReadOnly: {s}\n", .{sr});
        if (self.settings.routing.fallbacks.len > 0) {
            try out.appendSlice(a, "    fallbacks:        ");
            for (self.settings.routing.fallbacks, 0..) |fb, i| {
                if (i > 0) try out.appendSlice(a, " -> ");
                try out.appendSlice(a, fb);
            }
            try out.append(a, '\n');
        }
    }
    return out.toOwnedSlice(a);
}

pub fn isPlanModeSafeTool(tool: agent.Tool) bool {
    if (!tool.builtin or zpi.extension_tools.isWrapped(tool)) return false;
    if (tool.read_only_concurrent) return true;
    const name = tool.definition.name;
    return std.mem.eql(u8, name, "web_fetch") or std.mem.eql(u8, name, "todo") or std.mem.eql(u8, name, "ask_user") or std.mem.eql(u8, name, "exit_plan");
}

/// Read-only session mode: inspection and web lookup tools only. todo,
/// ask_user, exit_plan, subagent, code_exec, MCP and skill tools are excluded.
pub fn isReadOnlyModeSafeTool(tool: agent.Tool) bool {
    if (!tool.builtin or zpi.extension_tools.isWrapped(tool)) return false;
    return tool.read_only_concurrent or std.mem.eql(u8, tool.definition.name, "web_fetch");
}

pub fn toolsForMode(self: *const Harness, mode: harness_mod.SessionMode) []agent.Tool {
    return switch (mode) {
        .default => self.all_enabled_tools,
        .plan => if (self.exit_plan_ctx.approve_fn != null) self.plan_tools_slice else self.plan_tools_no_exit_slice,
        .read_only => self.read_only_tools_slice,
    };
}

pub fn activateToolsForMode(self: *Harness) void {
    self.enabled_tools = toolsForMode(self, self.session_mode);
    self.runtime.tools = self.enabled_tools;
}

/// Switch the session mode (default, plan, read-only). Entering read-only
/// narrows the OS sandbox to read-only when a backend is available, and
/// leaving restores the previous sandbox mode.
pub fn setSessionMode(self: *Harness, mode: harness_mod.SessionMode) error{BackgroundTasksActive}!void {
    // Background shell tasks and async subagents keep the sandbox/toolset
    // they were started with; refuse narrowing the mode until they finish.
    if (mode != .default and self.session_mode != mode and self.bgRunningCount() > 0)
        return error.BackgroundTasksActive;
    if (mode == .read_only and self.session_mode != .read_only) {
        const previous_mode = self.sandbox.mode;
        const previous_full_access = self.full_access;
        if (self.setSandboxMode(.read_only)) |_| {
            self.saved_sandbox_mode = previous_mode;
            self.saved_full_access = previous_full_access;
        } else |_| {}
    } else if (mode != .read_only and self.session_mode == .read_only) {
        if (self.saved_sandbox_mode) |previous| {
            if (self.saved_full_access and previous == .off) {
                self.sandbox_mutex.lockUncancelable(self.io);
                self.sandbox.mode = .off;
                self.sandbox_degraded = false;
                self.sandbox_summary = "off (full access)";
                self.tool_set.updateSandbox(self.sandbox);
                self.sandbox_mutex.unlock(self.io);
                self.full_access = true;
            } else {
                self.setSandboxMode(previous) catch {};
                self.full_access = self.saved_full_access;
            }
            self.saved_sandbox_mode = null;
            self.saved_full_access = false;
        }
    }
    self.session_mode = mode;
    activateToolsForMode(self);
}

test {
    std.testing.refAllDecls(@This());
}
