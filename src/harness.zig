//! CLI-agnostic session, provider, tool, resource, and Agent runtime harness.
//! Owns no terminal, termios, or stdout/stderr state; communicates via structured
//! return values and `Event` callbacks.
const std = @import("std");
const zpi = @import("zpi");
const config = @import("config");
const oauth = @import("oauth");
const settings_mod = @import("settings");
const tool_selection = @import("tool_selection");
const system_prompt = @import("cli/system_prompt.zig");
const recent_session = @import("cli/recent_session.zig");
const skills = @import("skills");
const prompt_templates = @import("prompt_templates");
const agent = zpi.agent;
const subagent = @import("subagent.zig");
pub const goal = @import("goal.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const plan_tools = @import("plan_tools.zig");
const worktree = @import("worktree");
const plugins = @import("plugins");
const plugin_manifest = @import("plugin_manifest");

pub const Api = config.Api;
pub const ModelCost = config.ModelCost;
pub const ModelChoice = config.ModelChoice;
pub const Settings = settings_mod.Settings;
pub const loadSettings = settings_mod.load;
pub const Selection = config.Selection;
pub const Skill = skills.Skill;
pub const Template = prompt_templates.Template;
pub const SessionCandidate = recent_session.SessionCandidate;
pub const freeSessionList = recent_session.freeList;

pub fn diagnosticModel(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, cwd: []const u8, overrides: config.Overrides) !Selection {
    const settings = try settings_mod.load(a, io, cwd, environ);
    var effective = overrides;
    effective.default_provider = settings.default_provider;
    effective.default_model = settings.default_model;
    effective.allow_auth_refresh = false;
    return config.load(a, io, environ, effective);
}

pub const McpServer = struct {
    name: []const u8,
    transport: zpi.mcp.TransportKind = .stdio,
    argv: []const [:0]const u8 = &.{},
    url: []const u8 = "",
    headers: []const std.http.Header = &.{},
    oauth: bool = false,
};

pub const SubagentIsolation = enum { shared, worktree, auto };

pub const Options = struct {
    // Borrowed for the lifetime of the harness when supplied by the CLI.
    settings: ?Settings = null,
    host_cwd: []const u8,
    cwd: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?zpi.model.ThinkingLevel = null,
    endpoint: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    models_file: ?[]const u8 = null,
    no_proxy: bool = false,
    no_session: bool = false,
    session: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    continue_session: bool = false,
    branch: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    append_system_prompt: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    no_skills: bool = false,
    trust_project: bool = false,
    trust_project_skills: bool = false,
    prompt_templates: []const []const u8 = &.{},
    no_prompt_templates: bool = false,
    trust_project_prompts: bool = false,
    mcp_servers: []const McpServer = &.{},
    native_plugins: []const []const u8 = &.{},
    plugin_paths: []const []const u8 = &.{},
    extensions: []const []const u8 = &.{},
    pi_sdk: ?[]const u8 = null,
    extension_host: ?[]const u8 = null,
    tools: ?[]const u8 = null,
    exclude_tools: ?[]const u8 = null,
    no_builtin_tools: bool = false,
    no_tools: bool = false,
    allow_loopback_web_fetch: bool = false,
    cancel_token: ?zpi.model.Cancel = null,
    security_mode: zpi.security.Mode = .compatibility,
    allow_capabilities: []const zpi.security.Capability = &.{},
    request_capabilities: []const zpi.security.Capability = &.{},
    session_capabilities: []const zpi.security.Capability = &.{},
    security_policy_file: ?[]const u8 = null,
    audit_log: ?[]const u8 = null,
    sandbox_mode: ?zpi.sandbox.Mode = null,
    sandbox_network: zpi.sandbox.Network = .off,
    sandbox_backend: zpi.sandbox.Backend = .auto,
    env_isolation: ?zpi.sandbox.EnvIsolation = null,
    env_allow: []const []const u8 = &.{},
    subagent_isolation: ?SubagentIsolation = null,
    unattended: bool = false,
    /// Upper bound on agent turns per prompt; CLI overrides settings and agent defaults.
    max_turns: ?usize = null,
};

pub const Event = union(enum) {
    agent: agent.Event,
    turn_started,
    extension_event: std.json.Value,
    plugin_diagnostic: struct { id: []const u8, phase: []const u8, code: []const u8 },
    turn_error: anyerror,
    compaction_empty,
    goal_update: goal.Update,
    performance: struct { phase: []const u8, elapsed_ns: u64 },
};

pub const Sink = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, Event) anyerror!void,
};

pub const SubmitResult = struct {
    handled: bool = false,
    final_text: []const u8 = "",
};

pub const ModelList = struct {
    active_provider: []const u8,
    active_model: []const u8,
    active_api: Api,
    thinking_level: zpi.model.ThinkingLevel,
    choices: []ModelChoice,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ModelList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const SwitchModelResult = union(enum) {
    listed: ModelList,
    switched: StatusSummary,
};

pub const StartupResources = struct {
    allocator: std.mem.Allocator,
    version: []const u8,
    skills: []const []const u8,
    templates: []const []const u8,
    plugins: []const []const u8,
    extensions: []const []const u8,
    mcp_servers: []const []const u8,
    tools: []const []const u8,

    pub fn deinit(self: *StartupResources) void {
        self.allocator.free(self.skills);
        self.allocator.free(self.templates);
        self.allocator.free(self.plugins);
        self.allocator.free(self.extensions);
        self.allocator.free(self.mcp_servers);
        self.allocator.free(self.tools);
        self.* = undefined;
    }
};

pub const StatusSummary = struct {
    provider: []const u8,
    model: []const u8,
    api: Api,
    thinking_level: zpi.model.ThinkingLevel,
    cwd: []const u8,
    context_window: u32,
    hide_thinking_block: bool,
    quiet_startup: bool,
};

pub const SessionStats = struct {
    file_path: ?[]const u8,
    provider: []const u8,
    model: []const u8,
    api: Api,
    thinking_level: zpi.model.ThinkingLevel,
    total_messages: usize,
    user_messages: usize,
    assistant_messages: usize,
    tool_calls: usize,
    tool_results: usize,
    active_leaf: ?[]const u8,
    context_tokens_estimate: u64,
    context_window: u32,
};

pub const ContextSummary = struct {
    provider: []const u8,
    model: []const u8,
    context_window: u32,
    breakdown: zpi.context_budget.Breakdown,
    project_context_tokens: u64 = 0,
    skills_tokens: u64 = 0,
};

pub const TreeEntryView = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    role: []const u8,
    preview: []const u8,
    depth: usize,
    is_user_message: bool,
    full_text: []const u8,
};

pub const TreeListEntry = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    label: []const u8,
    preview: []const u8,
    is_active: bool,
};

pub const TreePage = struct {
    active: []const u8,
    entries: []TreeListEntry,
    earlier_id: ?[]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *TreePage) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }
};

pub const TreeCommandResult = union(enum) {
    list: TreePage,
    already_active,
    branched: struct {
        target: []const u8,
        summarized: bool,
    },
};

const BranchSummaryCapture = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    reason: ?zpi.model.StopReason = null,

    fn emit(context: *anyopaque, event: zpi.model.Event) anyerror!void {
        const self: *BranchSummaryCapture = @ptrCast(@alignCast(context));
        switch (event) {
            .text_delta => |text| {
                if (text.len > 64 * 1024 - self.text.items.len) return error.BranchSummaryTooLarge;
                try self.text.appendSlice(self.allocator, text);
            },
            .tool_call_start, .tool_call_delta, .tool_call_end => return error.BranchSummaryFailed,
            .done => |reason| self.reason = reason,
            else => {},
        }
    }
};

pub const Harness = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    host_cwd: []const u8,
    home: ?[]const u8,
    session_dir_override: ?[]const u8,
    session_enabled: bool,
    cwd: []const u8,
    settings: Settings,
    selection: Selection,
    compaction_settings: zpi.compaction.Settings,
    thinking_level: zpi.model.ThinkingLevel,
    explicit_thinking: bool,
    models_file: ?[]const u8,
    endpoint_override: ?[]const u8,
    api_key_override: ?[]const u8,
    openai_client: zpi.openai.Client,
    responses_client: zpi.openai_responses.Client,
    anthropic_client: zpi.anthropic.Client,
    gemini_client: zpi.gemini.Client,
    http_pool: zpi.openai.ConnectionPool,
    prompt_cache_key_buf: [32]u8 = undefined,
    prompt_cache_key_len: usize = 0,
    provider: zpi.model.Provider,
    store: zpi.session.Store,
    mcp_clients: []zpi.mcp.Client,
    mcp_started: usize,
    discovered_skills: []Skill,
    skills_prompt: []const u8,
    discovered_templates: []const Template,
    discovered_mcp_prompts: []const zpi.mcp_tools.DiscoveredPrompt = &.{},
    tool_set: zpi.tools.ToolSet,
    native_modules: []zpi.native_runtime.Module,
    native_loaded: usize,
    native_plugin_names: []const []const u8 = &.{},
    extension_names: []const []const u8 = &.{},
    mcp_server_names: []const []const u8 = &.{},
    extension_host: ?zpi.extensions.Host,
    plugin_workers: []plugins.Worker = &.{},
    plugin_count: usize = 0,
    plugin_epoch: u64 = 0,
    plugin_scope: plugins.Session = .{ .id = "", .cwd = "" },
    plugin_scope_id: [32]u8 = undefined,
    plugin_commands: std.ArrayList(plugins.Command) = .empty,
    plugin_tools: []const agent.Tool = &.{},
    enabled_tools: []agent.Tool,
    all_enabled_tools: []agent.Tool = &.{},
    plan_tools_slice: []agent.Tool = &.{},
    plan_mode: bool = false,
    todo_store: plan_tools.TodoStore = .{},
    todo_ctx: plan_tools.TodoToolContext = undefined,
    ask_ctx: plan_tools.AskToolContext = .{},
    /// Set when the subagent definition was registered; it can match `--tools`.
    subagent_tool: ?agent.Tool = null,
    /// Opted-in project context, framed as inert data for the system prompt.
    project_context: ?[]const u8 = null,
    runtime: agent.Agent,
    sink: ?Sink = null,
    retained_native_warning: bool = false,
    steering_mutex: std.Io.Mutex = .init,
    steering_queue: std.ArrayList([]u8) = .empty,
    bg_wake_interrupt: zpi.model.Interrupt,
    security_policy: zpi.security.Policy,
    grants: []zpi.security.Grant,
    request_grants: []bool,
    authorization_mutex: std.Io.Mutex = .init,
    audit_sink: zpi.audit.Sink,
    sandbox: zpi.sandbox.Config = .{},
    subagent_isolation: SubagentIsolation = .shared,
    unattended: bool = false,
    /// Overrides `agent.Agent.max_turns` on every (re)staged runtime; null keeps the default.
    max_turns_override: ?usize = null,
    worktree_mutex: std.Io.Mutex = .init,
    goal_mutex: std.Io.Mutex = .init,
    goal_record: goal.Record = .{},
    checkpoint_mutex: std.Io.Mutex = .init,
    checkpoints: checkpoint.Store = .{},
    subagent_usage_mutex: std.Io.Mutex = .init,
    subagent_usage: zpi.model.Usage = .{},
    subagent_requests: usize = 0,
    subagent_manager: subagent.AsyncManager = .{},
    subagent_session_seq: std.atomic.Value(usize) = .init(1),
    approval: ?*const fn (?*anyopaque, zpi.security.Request) anyerror!zpi.security.ApprovalOutcome = null,
    approval_context: ?*anyopaque = null,

    pub fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        options: Options,
        sink: ?Sink,
    ) !*Harness {
        var bg_wake = try zpi.model.Interrupt.init();
        errdefer bg_wake.deinit(io);

        const self = try gpa.create(Harness);
        errdefer gpa.destroy(self);

        self.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .io = io,
            .environ = environ,
            .host_cwd = "",
            .home = null,
            .session_dir_override = null,
            .session_enabled = !options.no_session,
            .cwd = "",
            .settings = .{},
            .selection = .{},
            .compaction_settings = .{},
            .thinking_level = .off,
            .explicit_thinking = options.thinking != null,
            .models_file = null,
            .endpoint_override = null,
            .api_key_override = null,
            .openai_client = undefined,
            .responses_client = undefined,
            .anthropic_client = undefined,
            .gemini_client = undefined,
            .http_pool = zpi.openai.ConnectionPool.init(gpa, io),
            .provider = undefined,
            .store = zpi.session.Store.memory(gpa, io),
            .mcp_clients = &.{},
            .mcp_started = 0,
            .discovered_skills = &.{},
            .skills_prompt = "",
            .discovered_templates = &.{},
            .tool_set = undefined,
            .native_modules = &.{},
            .native_loaded = 0,
            .extension_host = null,
            .enabled_tools = &.{},
            .runtime = undefined,
            .sink = sink,
            .bg_wake_interrupt = bg_wake,
            .security_policy = undefined,
            .grants = &.{},
            .request_grants = &.{},
            .audit_sink = undefined,
            .sandbox = .{},
            .subagent_isolation = options.subagent_isolation orelse .shared,
            .unattended = options.unattended,
            .max_turns_override = options.max_turns,
            .approval = null,
            .approval_context = null,
        };
        var arena_active = true;
        errdefer self.http_pool.deinit();
        errdefer if (arena_active) self.arena.deinit();
        const a = self.arena.allocator();
        if (options.plugin_paths.len > 0 and (options.extensions.len > 0 or options.native_plugins.len > 0)) return error.PluginModeConflict;
        if (options.plugin_paths.len > 0 and options.unattended) return error.PluginUnsupportedMode;
        const manifests = try plugin_manifest.loadAll(a, io, options.host_cwd, options.plugin_paths);
        if (options.unattended and options.security_mode != .secure) return error.UnattendedRequiresSecureMode;
        if (options.security_mode == .secure and options.audit_log == null) return error.SecureModeRequiresAuditLog;
        if (options.unattended and options.security_policy_file == null) return error.UnattendedRequiresSecurityPolicy;
        if (options.security_policy_file != null and options.security_mode != .secure) return error.PersistentPolicyRequiresSecureMode;
        if (options.request_capabilities.len > 0 and options.audit_log == null) return error.RequestGrantRequiresAuditLog;
        const effective_sandbox_mode: zpi.sandbox.Mode = options.sandbox_mode orelse if (options.security_mode == .secure or options.unattended) .workspace_write else .off;
        if (options.unattended and effective_sandbox_mode == .off) return error.UnattendedRequiresSandbox;
        const effective_env_isolation: zpi.sandbox.EnvIsolation = options.env_isolation orelse if (options.security_mode == .secure or effective_sandbox_mode != .off or options.unattended) .strict else .inherit;
        if (options.unattended and effective_env_isolation != .strict) return error.UnattendedRequiresEnvIsolation;
        if (manifests.len > 0 and options.security_mode == .secure and
            (effective_sandbox_mode == .off or effective_env_isolation != .strict)) return error.PluginRequiresConfinement;
        if (effective_sandbox_mode != .off) {
            _ = try zpi.sandbox.detectBackend(io, options.sandbox_backend);
        }
        self.audit_sink = try zpi.audit.Sink.init(gpa, io, options.audit_log);
        errdefer self.audit_sink.deinit();
        const file_grants = if (options.security_policy_file) |path| blk: {
            if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidSecurityPolicy;
            const absolute = try std.fs.path.resolveAlloc(a, &.{ options.host_cwd, path });
            const fd = try std.posix.openat(std.Io.Dir.cwd().handle, absolute, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
            const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
            defer file.close(io);
            const stat = try file.stat(io);
            if (!zpi.audit.isPrivateFile(file, stat)) return error.InsecureSecurityPolicyPermissions;
            if (stat.size > zpi.security.max_policy_bytes) return error.SecurityPolicyTooLarge;
            const bytes = try a.alloc(u8, @intCast(stat.size));
            defer a.free(bytes);
            if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.SecurityPolicyChanged;
            const after = try file.stat(io);
            if (!zpi.audit.isPrivateFile(file, after) or after.size != stat.size or after.nlink != stat.nlink or after.permissions.toMode() != stat.permissions.toMode() or after.mtime.nanoseconds != stat.mtime.nanoseconds or after.ctime.nanoseconds != stat.ctime.nanoseconds) return error.SecurityPolicyChanged;
            break :blk try zpi.security.parsePolicy(a, bytes);
        } else try a.alloc(zpi.security.Grant, 0);
        const user_approval_grants = if (options.security_mode == .secure and !options.unattended)
            loadUserApprovalRules(a, io, options.host_cwd, environ) catch &[_]zpi.security.Grant{}
        else
            &[_]zpi.security.Grant{};
        const grant_count = file_grants.len + user_approval_grants.len + options.allow_capabilities.len + options.session_capabilities.len + options.request_capabilities.len;
        const grants = try a.alloc(zpi.security.Grant, grant_count);
        @memcpy(grants[0..file_grants.len], file_grants);
        var grant_index = file_grants.len;
        @memcpy(grants[grant_index..][0..user_approval_grants.len], user_approval_grants);
        grant_index += user_approval_grants.len;
        for (options.allow_capabilities) |capability| {
            grants[grant_index] = .{ .capability = capability, .scope = .invocation };
            grant_index += 1;
        }
        for (options.session_capabilities) |capability| {
            grants[grant_index] = .{ .capability = capability, .scope = .session };
            grant_index += 1;
        }
        for (options.request_capabilities) |capability| {
            grants[grant_index] = .{ .capability = capability, .scope = .request };
            grant_index += 1;
        }
        self.grants = grants;
        self.request_grants = try a.alloc(bool, grants.len);
        @memset(self.request_grants, false);
        self.security_policy = .{
            .mode = options.security_mode,
            .grants = grants,
            .active_scopes = .{ .request = true, .invocation = true, .session = true, .persistent = options.security_policy_file != null or user_approval_grants.len > 0 },
        };

        const host_cwd = try a.dupe(u8, options.host_cwd);
        const home = if (environ.get("HOME")) |h| try a.dupe(u8, h) else null;
        self.host_cwd = host_cwd;
        self.home = home;
        self.session_dir_override = if (options.session_dir) |p| try a.dupe(u8, p) else null;
        const replacement = if (options.system_prompt) |input|
            try system_prompt.resolve(a, io, host_cwd, home, input)
        else
            null;
        const additions = try a.alloc([]const u8, options.append_system_prompt.len);
        for (options.append_system_prompt, additions) |input, *text| {
            text.* = try system_prompt.resolve(a, io, host_cwd, home, input);
        }

        self.settings = options.settings orelse try settings_mod.load(a, io, host_cwd, environ);
        if (options.max_turns == null) self.max_turns_override = self.settings.max_turns;
        if (options.subagent_isolation == null) {
            if (self.settings.subagent_isolation) |iso| {
                self.subagent_isolation = switch (iso) {
                    .shared => .shared,
                    .worktree => .worktree,
                    .auto => .auto,
                };
            }
        }
        self.models_file = if (options.models_file) |p| try a.dupe(u8, p) else null;
        self.endpoint_override = if (options.endpoint) |p| try a.dupe(u8, p) else null;
        self.api_key_override = if (options.api_key) |p| try a.dupe(u8, p) else null;

        var cwd: []const u8 = if (options.cwd) |path| try std.fs.path.resolveAlloc(a, &.{ host_cwd, path }) else host_cwd;
        self.store.deinit();
        self.store = if (options.no_session) zpi.session.Store.memory(gpa, io) else blk: {
            var continuing = false;
            const path = if (options.session) |path| try std.fs.path.resolveAlloc(a, &.{ host_cwd, path }) else blk2: {
                const env_session_dir = environ.get("PI_CODING_AGENT_SESSION_DIR");
                const fallback_session_dir = if (env_session_dir != null and env_session_dir.?.len > 0) env_session_dir else self.settings.session_dir;
                const directory = try recent_session.resolveDirectory(a, host_cwd, home, options.session_dir, fallback_session_dir);
                if (options.continue_session) {
                    const discovered = try recent_session.newest(a, io, directory, cwd);
                    if (discovered) |found| {
                        continuing = true;
                        break :blk2 found;
                    }
                }
                var random: [16]u8 = undefined;
                io.random(&random);
                const name = try std.fmt.allocPrint(a, "{x}.jsonl", .{&random});
                break :blk2 try std.fs.path.join(a, &.{ directory, name });
            };
            const opened = zpi.session.Store.open(gpa, io, path) catch |err| {
                if (err != error.FileNotFound) return err;
                if (options.branch != null or continuing) return error.FileNotFound;
                break :blk try zpi.session.Store.deferred(gpa, io, path, cwd);
            };
            // The execution directory outlives the store selected at startup.
            if (options.cwd == null and opened.cwd.len > 0) cwd = try a.dupe(u8, opened.cwd);
            break :blk opened;
        };
        errdefer self.store.deinit();
        self.cwd = cwd;

        const saved_config = self.store.session_config;
        const saved_route = if (options.provider == null and options.model == null) saved_config else null;
        self.selection = if (saved_route) |saved| try self.loadSavedSelection(saved) else try config.load(a, io, environ, .{
            .provider = options.provider,
            .model = options.model,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
            .default_provider = self.settings.default_provider,
            .default_model = self.settings.default_model,
        });
        const saved_thinking = if (options.thinking == null and self.selection.thinking_suffix == null) saved_config else null;
        self.thinking_level = options.thinking orelse
            self.selection.thinking_suffix orelse
            (if (saved_thinking) |saved| saved.thinking else null) orelse
            (try self.settings.thinkingFor(a, self.selection.provider, self.selection.model)) orelse
            .off;
        self.explicit_thinking = if (saved_thinking) |saved| saved.explicit_thinking else options.thinking != null;
        // Keep a fresh session lazy until it has conversation content.
        if (self.store.pending_create) try self.store.setSessionConfig(sessionConfig(self.selection, self.thinking_level, self.explicit_thinking));
        self.compaction_settings = try self.settings.compactionFor(a, self.selection.provider, self.selection.model);

        const proxy_policy: zpi.openai.ProxyPolicy = if (options.no_proxy) .none else .system;
        const resp_proxy: zpi.openai_responses.ProxyPolicy = if (options.no_proxy) .none else .system;
        const anth_proxy: zpi.anthropic.ProxyPolicy = if (options.no_proxy) .none else .system;
        const gem_proxy: zpi.gemini.ProxyPolicy = if (options.no_proxy) .none else .system;

        self.openai_client = .{
            .io = io,
            .config = .{
                .endpoint = self.selection.endpoint,
                .model_id = self.selection.model,
                .api_key = self.selection.api_key,
                .headers = self.selection.headers,
                .max_tokens = self.selection.max_tokens,
                .context_window = self.selection.context_window,
                .thinking_level = self.thinking_level,
                .compat = self.selection.openai_compat,
            },
            .environ = environ,
            .proxy_policy = proxy_policy,
            .http_pool = &self.http_pool,
            .cancel = options.cancel_token,
        };
        self.refreshPromptCacheKey();
        self.responses_client = .{
            .io = io,
            .config = .{
                .endpoint = self.selection.endpoint,
                .model_id = self.selection.model,
                .api_key = self.selection.api_key,
                .headers = self.selection.headers,
                .max_tokens = self.selection.max_tokens,
                .context_window = self.selection.context_window,
                .thinking_level = self.thinking_level,
                .codex_backend = std.mem.eql(u8, self.selection.provider, "openai-codex"),
                .prompt_cache_key = self.promptCacheKey(),
            },
            .environ = environ,
            .proxy_policy = resp_proxy,
            .http_pool = &self.http_pool,
            .cancel = options.cancel_token,
        };
        self.anthropic_client = .{
            .io = io,
            .config = .{
                .endpoint = self.selection.endpoint,
                .model_id = self.selection.model,
                .api_key = self.selection.api_key,
                .use_oauth_bearer = self.selection.use_oauth_bearer,
                .headers = self.selection.headers,
                .max_tokens = self.selection.max_tokens,
                .context_window = self.selection.context_window,
                .thinking_level = self.thinking_level,
            },
            .environ = environ,
            .proxy_policy = anth_proxy,
            .http_pool = &self.http_pool,
            .cancel = options.cancel_token,
        };
        self.gemini_client = .{
            .io = io,
            .config = .{
                .endpoint = self.selection.endpoint,
                .model_id = self.selection.model,
                .api_key = self.selection.api_key,
                .use_oauth_bearer = self.selection.use_oauth_bearer,
                .headers = self.selection.headers,
                .max_tokens = self.selection.max_tokens,
                .context_window = self.selection.context_window,
                .thinking_level = self.thinking_level,
            },
            .environ = environ,
            .proxy_policy = gem_proxy,
            .http_pool = &self.http_pool,
            .cancel = options.cancel_token,
        };
        self.provider = switch (self.selection.api) {
            .openai_completions => self.openai_client.provider(),
            .openai_responses => self.responses_client.provider(),
            .anthropic_messages => self.anthropic_client.provider(),
            .gemini_generate_content => self.gemini_client.provider(),
        };

        const env_allow = try a.alloc([]const u8, options.env_allow.len);
        for (options.env_allow, env_allow) |entry, *dst| {
            if (!zpi.sandbox.validateEnvVarName(entry)) return error.InvalidEnvAllowlist;
            dst.* = try a.dupe(u8, entry);
        }
        const canonical_workspace = zpi.sandbox.canonicalizePath(a, io, host_cwd, cwd, false) catch try a.dupe(u8, cwd);
        self.sandbox = .{
            .mode = effective_sandbox_mode,
            .network = options.sandbox_network,
            .backend = options.sandbox_backend,
            .env_isolation = effective_env_isolation,
            .workspace = canonical_workspace,
            .env_allow = env_allow,
            .parent_environ = environ,
        };

        self.mcp_clients = try a.alloc(zpi.mcp.Client, options.mcp_servers.len);
        errdefer for (self.mcp_clients[0..self.mcp_started]) |*client| client.deinit();

        self.discovered_skills = try skills.discover(
            a,
            io,
            host_cwd,
            cwd,
            home,
            environ.get("PI_CODING_AGENT_DIR"),
            options.skills,
            options.trust_project or options.trust_project_skills,
            !options.no_skills,
        );
        errdefer skills.freeSkills(a, self.discovered_skills);
        self.skills_prompt = try skills.formatPrompt(a, self.discovered_skills);

        self.discovered_templates = try prompt_templates.discover(a, io, .{
            .launch_cwd = host_cwd,
            .project_cwd = cwd,
            .home = home,
            .agent_dir = environ.get("PI_CODING_AGENT_DIR"),
            .paths = options.prompt_templates,
            .defaults = !options.no_prompt_templates,
            .trust_project = options.trust_project or options.trust_project_prompts,
        });

        self.tool_set = try zpi.tools.ToolSet.initWithOptions(gpa, .{
            .temp_dir = environ.get("TMPDIR") orelse "/tmp",
            .allow_loopback_web_fetch = options.allow_loopback_web_fetch,
            .web_search_config = zpi.web_search.Config.fromEnv(environ, options.allow_loopback_web_fetch),
            .io = io,
            .cwd = cwd,
            .sandbox = self.sandbox,
        });
        errdefer self.tool_set.deinit();
        if (self.tool_set.bg_manager) |mgr| {
            mgr.setWakeHook(.{ .context = self, .trigger = bgWakeErased });
        }

        self.subagent_manager.wake_ctx = self;
        self.subagent_manager.wake_fn = subagentWakeErased;
        const delegation = try a.create(subagent.Context);
        delegation.* = .{
            .parent = self,
            .run_child = runChildErased,
            .record_usage = recordSubagentUsageErased,
            .async_manager = &self.subagent_manager,
            .gpa = gpa,
            .fail_stop = self.unattended,
        };
        self.todo_ctx = .{ .gpa = gpa, .store = &self.todo_store };
        self.ask_ctx = .{};
        const builtins = try a.alloc(agent.Tool, self.tool_set.tools.len + 3);
        @memcpy(builtins[0..self.tool_set.tools.len], self.tool_set.tools);
        builtins[self.tool_set.tools.len] = try plan_tools.makeTodoTool(a, &self.todo_ctx);
        builtins[self.tool_set.tools.len + 1] = try plan_tools.makeAskUserTool(a, &self.ask_ctx);
        builtins[self.tool_set.tools.len + 2] = try subagent.definition(a, delegation);
        self.subagent_tool = builtins[self.tool_set.tools.len + 2];
        var registered_tools: []const agent.Tool = builtins;
        self.native_modules = try a.alloc(zpi.native_runtime.Module, options.native_plugins.len);
        errdefer for (self.native_modules[0..self.native_loaded]) |*module| {
            module.close() catch {};
        };
        const plugin_names = try a.alloc([]const u8, options.native_plugins.len);
        for (options.native_plugins, plugin_names, self.native_modules) |path, *pname, *module| {
            const absolute = try std.fs.path.resolveAlloc(a, &.{ host_cwd, path });
            const authorization = try self.authorize(.native_plugin_load, .native_plugin, .plugin, null);
            if (!authorization.result.allowed()) return error.CapabilityDenied;
            module.* = zpi.native_runtime.Module.open(absolute) catch |err| {
                try self.auditOutcome(.unknown, authorization);
                return err;
            };
            self.native_loaded += 1;
            try self.auditOutcome(.allowed, authorization);
            pname.* = std.fs.path.basename(path);
            registered_tools = try zpi.native_tools.combine(a, module, registered_tools);
        }
        self.native_plugin_names = plugin_names;

        const previous = try self.store.projectedPathFrom(gpa, options.branch orelse self.store.active_leaf);
        defer gpa.free(previous);
        const instructions_update: ?[]const u8 = if (replacement != null or additions.len > 0) blk: {
            var base: []const u8 = system_prompt.default_prompt;
            var prior: std.ArrayList([]const u8) = .empty;
            defer prior.deinit(a);
            for (previous) |entry| {
                const message = entry.message;
                if (message.role != .system) continue;
                if (message.system_prompt_replace) prior.clearRetainingCapacity();
                for (message.content) |part| switch (part) {
                    .text => |text| try prior.append(a, text),
                    else => return error.UnsupportedSystemPrompt,
                };
            }
            if (prior.items.len > 0) base = try std.mem.join(a, "\n", prior.items);
            if (replacement) |text| base = if (text.len == 0) system_prompt.default_prompt else text;
            break :blk try system_prompt.compose(a, base, additions);
        } else null;

        const mcp_names = try a.alloc([]const u8, options.mcp_servers.len);
        var mcp_prompts_list: std.ArrayList(zpi.mcp_tools.DiscoveredPrompt) = .empty;
        for (options.mcp_servers, mcp_names, self.mcp_clients) |server, *mname, *client| {
            mname.* = try a.dupe(u8, server.name);
            const server_auth = try self.authorizeTarget(.mcp_start, .mcp, .server, server.name, null);
            if (!server_auth.result.allowed()) return error.CapabilityDenied;
            switch (server.transport) {
                .stdio => {
                    const process_auth = try self.authorizeTarget(.process_exec, .mcp, .command, server.argv[0], server_auth.event_id);
                    if (!process_auth.result.allowed()) return error.CapabilityDenied;
                    const command = try a.alloc([]const u8, server.argv.len);
                    for (server.argv, command) |arg, *value| value.* = arg;
                    client.* = zpi.mcp.Client.start(gpa, io, .{
                        .transport = .stdio,
                        .argv = command,
                        .cwd = cwd,
                        .sandbox = self.sandbox,
                    }) catch |err| {
                        try self.auditOutcome(.failed, process_auth);
                        try self.auditOutcome(.failed, server_auth);
                        return err;
                    };
                    client.cancel = options.cancel_token;
                    self.mcp_started += 1;
                    try self.auditOutcome(.allowed, process_auth);
                },
                .http, .sse => {
                    const net_auth = try self.authorizeTarget(.network_connect, .mcp, .url, server.url, server_auth.event_id);
                    if (!net_auth.result.allowed()) return error.CapabilityDenied;
                    const auth_key = try std.fmt.allocPrint(a, "mcp:{s}", .{server.name});
                    var bearer: ?[]const u8 = null;
                    if (oauth.resolveValidCredentialWithOptions(a, io, environ, auth_key, .{
                        .allow_refresh = true,
                        .allow_loopback = options.allow_loopback_web_fetch,
                    })) |maybe_auth| {
                        if (maybe_auth) |resolved_auth| {
                            bearer = resolved_auth.token;
                        } else if (server.oauth) {
                            try self.auditOutcome(.failed, net_auth);
                            try self.auditOutcome(.failed, server_auth);
                            return error.McpOAuthLoginRequired;
                        }
                    } else |err| {
                        if (err == error.McpSsrfBlocked) {
                            try self.auditOutcome(.failed, net_auth);
                            try self.auditOutcome(.failed, server_auth);
                            return err;
                        }
                        if (server.oauth) {
                            try self.auditOutcome(.failed, net_auth);
                            try self.auditOutcome(.failed, server_auth);
                            return error.McpOAuthLoginRequired;
                        }
                    }
                    client.* = zpi.mcp.Client.start(gpa, io, .{
                        .transport = server.transport,
                        .url = server.url,
                        .headers = server.headers,
                        .bearer_token = bearer,
                        .environ = environ,
                        .allow_loopback = options.allow_loopback_web_fetch,
                    }) catch |err| {
                        try self.auditOutcome(.failed, net_auth);
                        try self.auditOutcome(.failed, server_auth);
                        return err;
                    };
                    client.cancel = options.cancel_token;
                    self.mcp_started += 1;
                    try self.auditOutcome(.allowed, net_auth);
                },
            }
            client.initialize() catch |err| {
                try self.auditOutcome(.unknown, server_auth);
                return err;
            };
            try self.auditOutcome(.allowed, server_auth);
            if (client.supportsTools()) {
                const paged = try client.listToolsAll(a);
                defer paged.deinit();
                registered_tools = try zpi.mcp_tools.combinePages(a, client, server.name, registered_tools, paged.pages);
            }
            if (client.supportsResources()) {
                registered_tools = try zpi.mcp_tools.combineResources(a, client, server.name, registered_tools);
            }
            if (client.supportsPrompts()) {
                if (client.listPromptsAll(a)) |prompt_pages| {
                    defer prompt_pages.deinit();
                    try zpi.mcp_tools.collectPrompts(a, client, server.name, prompt_pages.pages, &mcp_prompts_list);
                } else |_| {}
            }
        }
        self.mcp_server_names = mcp_names;
        self.discovered_mcp_prompts = try mcp_prompts_list.toOwnedSlice(a);

        if (self.discovered_skills.len > 0) {
            const skill_refs = try a.alloc(zpi.skill_tools.SkillRef, self.discovered_skills.len);
            for (self.discovered_skills, skill_refs) |sk, *dst| {
                dst.* = .{ .name = sk.name, .base_dir = sk.base_dir };
            }
            registered_tools = try zpi.skill_tools.combine(a, io, skill_refs, self.sandbox, registered_tools);
        }

        errdefer if (self.extension_host) |*host| {
            host.shutdown() catch {};
            host.deinit();
        };
        if (options.extensions.len > 0) {
            const ext_names = try a.alloc([]const u8, options.extensions.len);
            for (options.extensions, ext_names) |epath, *ename| ename.* = std.fs.path.basename(epath);
            self.extension_names = ext_names;
            const sdk_directory = try std.fs.path.resolveAlloc(a, &.{ host_cwd, options.pi_sdk.? });
            const script = if (options.extension_host) |path|
                try std.fs.path.resolveAlloc(a, &.{ host_cwd, path })
            else blk: {
                const exe_dir = try std.process.executableDirPathAlloc(io, a);
                break :blk try std.fs.path.resolveAlloc(a, &.{ exe_dir, "..", "share", "zpi", "ts-host.mjs" });
            };
            const paths = try a.alloc([]const u8, options.extensions.len);
            for (options.extensions, paths) |path, *resolved| {
                resolved.* = try std.fs.path.resolveAlloc(a, &.{ host_cwd, path });
            }
            const ext_read_dirs = try a.alloc([]const u8, paths.len);
            for (paths, ext_read_dirs) |p, *dst| {
                dst.* = std.fs.path.dirname(p) orelse p;
            }
            const extension_auth = try self.authorize(.extension_load, .typescript, .plugin, null);
            if (!extension_auth.result.allowed()) return error.CapabilityDenied;
            const process_auth = try self.authorizeTarget(.process_exec, .typescript, .command, "node", extension_auth.event_id);
            if (!process_auth.result.allowed()) return error.CapabilityDenied;
            self.extension_host = zpi.extensions.Host.start(gpa, io, .{
                .host_script = script,
                .sdk_directory = sdk_directory,
                .cwd = cwd,
                .sandbox = self.sandbox,
                .extra_read_paths = ext_read_dirs,
            }) catch |err| {
                try self.auditOutcome(.failed, process_auth);
                try self.auditOutcome(.failed, extension_auth);
                return err;
            };
            self.extension_host.?.cancel = options.cancel_token;
            try self.auditOutcome(.allowed, process_auth);
            var ready = self.extension_host.?.load(paths) catch |err| {
                try self.auditOutcome(.unknown, extension_auth);
                return err;
            };
            defer ready.deinit();
            try self.auditOutcome(.allowed, extension_auth);
            registered_tools = try zpi.extension_tools.combine(a, &self.extension_host.?, ready.value(), registered_tools);
        }

        errdefer self.closePlugins();
        if (manifests.len > 0) {
            const first_plugin_tool = registered_tools.len;
            const exe_dir = try std.process.executableDirPathAlloc(io, a);
            const script = try std.fs.path.resolveAlloc(a, &.{ exe_dir, "..", "share", "zpi", "zpi-plugin-host.mjs" });
            if ((std.Io.Dir.cwd().statFile(io, script, .{}) catch return error.PluginHostMissing).kind != .file) return error.PluginHostMissing;
            self.plugin_workers = try a.alloc(plugins.Worker, manifests.len);
            const authorizations = try a.alloc(struct { load: Authorization, process: Authorization }, manifests.len);
            for (manifests, authorizations) |manifest, *auth| {
                auth.load = try self.authorizeTarget(.extension_load, .typescript, .plugin, manifest.id, null);
                if (!auth.load.result.allowed()) return error.CapabilityDenied;
                auth.process = try self.authorizeTarget(.process_exec, .typescript, .command, "node", auth.load.event_id);
                if (!auth.process.result.allowed()) return error.CapabilityDenied;
            }
            for (manifests, authorizations, self.plugin_workers) |manifest, auth, *worker| {
                worker.* = plugins.Worker.start(gpa, io, "node", script, self.cwd, self.sandbox, manifest, auth.process, auth.load, options.cancel_token) catch |err| {
                    try self.auditOutcome(.failed, auth.process);
                    return if (err == error.FileNotFound) error.PluginNodeMissing else err;
                };
                self.plugin_count += 1;
                try self.auditOutcome(.allowed, auth.process);
                const reply = worker.setup(manifest, options.cancel_token) catch |err| {
                    try self.auditOutcome(.unknown, auth.load);
                    return err;
                };
                defer reply.deinit();
                registered_tools = plugins.combine(a, worker, &self.plugin_scope, manifest, reply.result(), registered_tools, &self.plugin_commands) catch |err| {
                    try self.auditOutcome(.failed, auth.load);
                    return err;
                };
                try self.auditOutcome(.allowed, auth.load);
            }
            self.plugin_tools = registered_tools[first_plugin_tool..];
        }
        const candidates = try a.alloc(tool_selection.Candidate, registered_tools.len);
        for (registered_tools, candidates) |tool, *candidate| {
            candidate.* = .{ .name = tool.definition.name, .builtin = tool.builtin };
        }
        const selected = try tool_selection.select(a, candidates, .{
            .tools = options.tools,
            .exclude = options.exclude_tools,
            .default_tools = self.settings.default_tools,
            .no_tools = options.no_tools,
            .no_builtin_tools = options.no_builtin_tools,
        });
        self.enabled_tools = try a.alloc(agent.Tool, selected.len);
        for (selected, self.enabled_tools) |index, *tool| tool.* = registered_tools[index];
        self.all_enabled_tools = self.enabled_tools;
        var plan_list: std.ArrayList(agent.Tool) = .empty;
        for (self.enabled_tools) |t| {
            if (isPlanModeSafeTool(t)) try plan_list.append(a, t);
        }
        self.plan_tools_slice = try plan_list.toOwnedSlice(a);

        self.runtime = agent.Agent.init(gpa, io, self.provider, self.enabled_tools, cwd);
        self.configureSecurity(&self.runtime);
        self.runtime.cancel = options.cancel_token;
        if (self.max_turns_override) |limit| self.runtime.max_turns = limit;
        self.runtime.retry = self.settings.retry;
        self.runtime.compaction_hook = .{
            .context = self,
            .before_turn = beforeTurnCompactErased,
            .recover_overflow = recoverOverflowErased,
        };
        self.runtime.steering_hook = .{
            .context = self,
            .pop_steering = popSteeringErased,
        };
        self.runtime.before_tool_context = self;
        self.runtime.before_tool_execute = beforeToolExecuteErased;
        self.runtime.before_tool_gate = beforeToolGateErased;
        self.runtime.after_tool_execute = afterToolExecuteErased;
        self.runtime.on_turn_stop = onTurnStopErased;
        errdefer self.runtime.deinit();

        if (self.extension_host) |*host| {
            host.event_context = self;
            host.on_event = extensionEventErased;
        }

        try loadStoredMessages(&self.runtime, previous);
        if (options.branch) |id| try self.store.branch(id);
        if (self.runtime.messages.items.len == 0) {
            try self.runtime.append(.{ .role = .system, .content = &.{.{ .text = system_prompt.default_prompt }} });
            _ = try self.store.appendMessage(self.runtime.messages.items[0]);
        }

        try self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased });
        if (instructions_update) |instructions| {
            try self.runtime.append(.{ .role = .system, .content = &.{.{ .text = instructions }}, .system_prompt_replace = true });
            try agentEmitErased(self, .{ .message_appended = self.runtime.messages.items[self.runtime.messages.items.len - 1] });
        }
        try self.attachSkills(&self.runtime);

        if (options.cancel_token) |token| if (token.isShutdown()) return error.Canceled;
        self.openPluginScope("startup");
        arena_active = false;
        return self;
    }

    pub fn deinit(self: *Harness) void {
        self.subagent_manager.deinit(self.gpa, self.io);
        self.closePlugins();
        self.goal_record.deinit(self.gpa);
        self.checkpoints.deinit(self.gpa);
        self.todo_store.deinit(self.gpa);
        for (self.steering_queue.items) |msg| self.gpa.free(msg);
        self.steering_queue.deinit(self.gpa);
        self.runtime.deinit();
        if (self.extension_host) |*host| {
            host.shutdown() catch {};
            host.deinit();
        }
        self.audit_sink.deinit();
        for (self.native_modules[0..self.native_loaded]) |*module| {
            module.close() catch {
                self.retained_native_warning = true;
            };
        }
        self.tool_set.deinit();
        self.bg_wake_interrupt.deinit(self.io);
        skills.freeSkills(self.arena.allocator(), self.discovered_skills);
        for (self.mcp_clients[0..self.mcp_started]) |*client| client.deinit();
        self.store.deinit();
        self.http_pool.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn pluginDiagnostic(self: *Harness, worker: *const plugins.Worker, phase: []const u8, err: anyerror) void {
        self.emitEvent(.{ .plugin_diagnostic = .{ .id = worker.id, .phase = phase, .code = @errorName(err) } }) catch {};
    }

    fn openPluginScope(self: *Harness, reason: []const u8) void {
        if (self.plugin_count == 0) return;
        var entropy: [16]u8 = undefined;
        self.io.random(&entropy);
        self.plugin_scope_id = std.fmt.bytesToHex(entropy, .lower);
        self.plugin_scope = .{ .id = &self.plugin_scope_id, .cwd = self.cwd };
        self.plugin_epoch += 1;
        for (self.plugin_workers[0..self.plugin_count]) |*worker| {
            if (worker.faulted) continue;
            worker.session(.session_open, self.plugin_scope, reason) catch |err| self.pluginDiagnostic(worker, "session_open", err);
        }
    }

    fn closePluginScope(self: *Harness, reason: []const u8) void {
        if (self.plugin_scope.id.len == 0) return;
        var i = self.plugin_count;
        while (i > 0) {
            i -= 1;
            const worker = &self.plugin_workers[i];
            if (worker.faulted) continue;
            worker.session(.session_close, self.plugin_scope, reason) catch |err| self.pluginDiagnostic(worker, "session_close", err);
        }
        self.plugin_scope = .{ .id = "", .cwd = "" };
    }

    fn replacePluginScope(self: *Harness, reason: []const u8) void {
        self.closePluginScope(reason);
        self.openPluginScope(reason);
    }

    fn closePlugins(self: *Harness) void {
        self.closePluginScope("exit");
        while (self.plugin_count > 0) {
            self.plugin_count -= 1;
            const worker = &self.plugin_workers[self.plugin_count];
            worker.dispose() catch |err| self.pluginDiagnostic(worker, "dispose", err);
            worker.deinit();
        }
    }

    pub fn runPluginCommand(self: *Harness, a: std.mem.Allocator, name: []const u8, args: []const u8, cancel: ?zpi.model.Cancel, progress: ?plugins.Worker.Progress) !agent.ToolResult {
        for (self.plugin_commands.items) |command| {
            if (!std.mem.eql(u8, command.name, name)) continue;
            if (command.worker.faulted) return error.PluginUnavailable;
            const auth = try self.authorizeWithoutPrompt(.{ .capability = .extension_load, .source = .typescript, .target = .{ .kind = .plugin, .value = command.worker.id } }, null);
            if (!auth.result.allowed()) return error.CapabilityDenied;
            const result = command.run(a, self.plugin_scope, args, cancel, progress) catch |err| {
                try self.auditOutcome(switch (err) {
                    error.Canceled => .cancelled,
                    error.PluginTimeout, error.PluginProtocolFault => .unknown,
                    else => .failed,
                }, auth);
                return err;
            };
            try self.auditOutcome(.allowed, auth);
            return result;
        }
        return error.UnknownPluginCommand;
    }

    fn bgWakeErased(context: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(context));
        self.bg_wake_interrupt.trigger();
    }

    fn subagentWakeErased(context: ?*anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(context orelse return));
        self.bg_wake_interrupt.trigger();
    }

    pub fn bgRunningCount(self: *const Harness) usize {
        const bg_count = if (self.tool_set.bg_manager) |mgr| mgr.runningCount() else 0;
        return bg_count + self.subagent_manager.runningCount();
    }

    pub fn bgStatusText(self: *const Harness, allocator: std.mem.Allocator, task_id: ?[]const u8) ![]u8 {
        if (self.tool_set.bg_manager) |mgr| return try mgr.formatStatusAlloc(allocator, task_id);
        return try allocator.dupe(u8, "Background tasks unavailable.");
    }

    pub fn bgWakeCancel(self: *Harness) zpi.model.Cancel {
        return self.bg_wake_interrupt.cancel();
    }

    pub fn resetBgWake(self: *Harness) void {
        self.bg_wake_interrupt.reset();
    }

    pub fn popBgNotifications(self: *Harness, allocator: std.mem.Allocator) ![]zpi.bg_tasks.Notification {
        var out: std.ArrayList(zpi.bg_tasks.Notification) = .empty;
        errdefer {
            for (out.items) |n| {
                allocator.free(n.task_name);
                allocator.free(n.text);
            }
            out.deinit(allocator);
        }
        if (self.tool_set.bg_manager) |mgr| {
            const bg_notes = try mgr.popNotifications(allocator);
            defer allocator.free(bg_notes);
            try out.appendSlice(allocator, bg_notes);
        }
        const sa_notes = try self.subagent_manager.popNotifications(self.gpa, self.io);
        defer self.gpa.free(sa_notes);
        for (sa_notes) |n| {
            defer {
                self.gpa.free(n.name);
                self.gpa.free(n.text);
            }
            const dup_id = try allocator.dupe(u8, n.name);
            errdefer allocator.free(dup_id);
            const dup_name = try allocator.dupe(u8, n.name);
            errdefer allocator.free(dup_name);
            const dup_text = try allocator.dupe(u8, n.text);
            const mapped_status: zpi.bg_tasks.Status = if (std.mem.eql(u8, n.status, "completed"))
                .completed
            else if (std.mem.eql(u8, n.status, "canceled"))
                .killed
            else
                .failed;
            try out.append(allocator, .{
                .task_id = dup_id,
                .task_name = dup_name,
                .status = mapped_status,
                .text = dup_text,
                .trigger = false,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    /// Report `--tools` patterns that matched no available tool. Selection is
    /// already final; this only explains it. Entries are validated ASCII-ish
    /// argv text and are rendered as `pattern "<entry>"` by callers.
    pub fn unmatchedToolPatterns(self: *const Harness, allocator: std.mem.Allocator, tools: ?[]const u8) ![][]const u8 {
        var candidates: std.ArrayList(tool_selection.Candidate) = .empty;
        defer candidates.deinit(allocator);
        for (self.tool_set.tools) |tool| try candidates.append(allocator, .{ .name = tool.definition.name, .builtin = true });
        try candidates.append(allocator, .{ .name = "todo", .builtin = true });
        try candidates.append(allocator, .{ .name = "ask_user", .builtin = true });
        if (self.subagent_tool) |tool| try candidates.append(allocator, .{ .name = tool.definition.name, .builtin = true });
        for (self.plugin_tools) |tool| try candidates.append(allocator, .{ .name = tool.definition.name, .builtin = false });
        for (self.native_modules[0..self.native_loaded]) |*module| {
            const count = module.toolCount() catch continue;
            var index: u32 = 0;
            while (index < count) : (index += 1) {
                const tool = module.toolAt(index) catch continue;
                const name = zpi.native_runtime.spanText(tool.name, 64) catch continue;
                try candidates.append(allocator, .{ .name = name, .builtin = false });
            }
        }
        var unmatched: std.ArrayList([]const u8) = .empty;
        errdefer unmatched.deinit(allocator);
        _ = try tool_selection.unmatchedPatterns(&unmatched, allocator, candidates.items, tools);
        return unmatched.toOwnedSlice(allocator);
    }

    /// Project AGENTS.md/CLAUDE.md opt-in from the project's own
    /// `.zpi/agent/settings.json`. A user-level settings file never grants it.
    pub fn projectContextSetting(self: *Harness, scratch: std.mem.Allocator, project_dir: []const u8) bool {
        const project = settings_mod.loadProjectScoped(scratch, self.io, project_dir, self.environ) catch return false;
        return project.load_project_context;
    }

    /// Install already framed project context. The caller owns opt-in,
    /// loading and bounds; a null value leaves the default prompt untouched.
    pub fn setProjectContext(self: *Harness, text: ?[]const u8) void {
        self.project_context = text;
    }

    pub fn setSink(self: *Harness, sink: ?Sink) void {
        self.sink = sink;
    }

    pub fn setTimings(self: *Harness, enabled: bool) void {
        const observer: ?zpi.model.Timing = if (enabled) .{ .context = self, .emit = emitTimingErased } else null;
        self.runtime.timing = observer;
        self.openai_client.timing = observer;
        self.responses_client.timing = observer;
        self.anthropic_client.timing = observer;
    }

    fn emitTimingErased(context: *anyopaque, phase: []const u8, elapsed_ns: u64) void {
        const self: *Harness = @ptrCast(@alignCast(context));
        self.emitEvent(.{ .performance = .{ .phase = phase, .elapsed_ns = elapsed_ns } }) catch {};
    }

    pub fn statusSummary(self: *const Harness) StatusSummary {
        return .{
            .provider = self.selection.provider,
            .model = self.selection.model,
            .api = self.selection.api,
            .thinking_level = self.thinking_level,
            .cwd = self.cwd,
            .context_window = self.selection.context_window,
            .hide_thinking_block = self.settings.hide_thinking_block,
            .quiet_startup = self.settings.quiet_startup,
        };
    }

    pub fn startupResources(self: *const Harness, allocator: std.mem.Allocator) !StartupResources {
        const skill_names = try allocator.alloc([]const u8, self.discovered_skills.len);
        errdefer allocator.free(skill_names);
        for (self.discovered_skills, skill_names) |s, *dst| dst.* = s.name;

        const tmpl_names = try allocator.alloc([]const u8, self.discovered_templates.len);
        errdefer allocator.free(tmpl_names);
        for (self.discovered_templates, tmpl_names) |t, *dst| dst.* = t.name;

        const plugin_names = try allocator.alloc([]const u8, self.native_plugin_names.len + self.plugin_count);
        errdefer allocator.free(plugin_names);
        @memcpy(plugin_names[0..self.native_plugin_names.len], self.native_plugin_names);
        for (self.plugin_workers[0..self.plugin_count], plugin_names[self.native_plugin_names.len..]) |worker, *name| name.* = worker.id;
        const exts = try allocator.dupe([]const u8, self.extension_names);
        errdefer allocator.free(exts);
        const mcps = try allocator.dupe([]const u8, self.mcp_server_names);
        errdefer allocator.free(mcps);

        const tool_names = try allocator.alloc([]const u8, self.enabled_tools.len);
        errdefer allocator.free(tool_names);
        for (self.enabled_tools, tool_names) |t, *dst| dst.* = t.definition.name;

        return .{
            .allocator = allocator,
            .version = zpi.VERSION,
            .skills = skill_names,
            .templates = tmpl_names,
            .plugins = plugin_names,
            .extensions = exts,
            .mcp_servers = mcps,
            .tools = tool_names,
        };
    }

    pub fn slashCommands(self: *const Harness, allocator: std.mem.Allocator) ![][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |cmd| allocator.free(cmd);
            list.deinit(allocator);
        }
        for (self.discovered_skills) |skill| {
            try list.append(allocator, try std.fmt.allocPrint(allocator, "/skill:{s}", .{skill.name}));
        }
        for (self.discovered_templates) |tmpl| {
            try list.append(allocator, try std.fmt.allocPrint(allocator, "/{s}", .{tmpl.name}));
        }
        for (self.discovered_mcp_prompts) |p| {
            try list.append(allocator, try std.fmt.allocPrint(allocator, "/{s}", .{p.command_name}));
        }
        for (self.plugin_commands.items) |command| {
            if (!command.worker.faulted) try list.append(allocator, try allocator.dupe(u8, command.name));
        }
        return list.toOwnedSlice(allocator);
    }

    fn sessionConfig(selection: Selection, thinking: zpi.model.ThinkingLevel, explicit: bool) zpi.session.SessionConfig {
        return .{ .provider = selection.provider, .model = selection.model, .thinking = thinking, .explicit_thinking = explicit };
    }

    fn loadSavedSelection(self: *Harness, saved: zpi.session.SessionConfig) !Selection {
        return config.load(self.arena.allocator(), self.io, self.environ, .{
            .provider = saved.provider,
            .model = saved.model,
            .literal_model = true,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
        });
    }

    pub fn switchModel(self: *Harness, arg: []const u8) !SwitchModelResult {
        if (arg.len == 0) {
            var list_arena = std.heap.ArenaAllocator.init(self.gpa);
            errdefer list_arena.deinit();
            const choices = try config.listModels(list_arena.allocator(), self.io, self.environ, self.models_file);
            return .{ .listed = .{
                .active_provider = self.selection.provider,
                .active_model = self.selection.model,
                .active_api = self.selection.api,
                .thinking_level = self.thinking_level,
                .choices = choices,
                .arena = list_arena,
            } };
        }
        const a = self.arena.allocator();
        const next_selection = try config.load(a, self.io, self.environ, .{
            .model = arg,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
            .default_provider = self.selection.provider,
        });
        const next_thinking = next_selection.thinking_suffix orelse
            (if (!self.explicit_thinking) (try self.settings.thinkingFor(a, next_selection.provider, next_selection.model)) else null) orelse
            self.thinking_level;
        const next_compaction = try self.settings.compactionFor(a, next_selection.provider, next_selection.model);
        try self.store.setSessionConfig(sessionConfig(next_selection, next_thinking, self.explicit_thinking));
        self.selection = next_selection;
        self.thinking_level = next_thinking;
        self.compaction_settings = next_compaction;
        self.syncClients();
        return .{ .switched = self.statusSummary() };
    }

    pub fn setThinking(self: *Harness, arg: []const u8) !zpi.model.ThinkingLevel {
        if (arg.len == 0) return self.thinking_level;
        const level = zpi.model.ThinkingLevel.parse(arg) orelse return error.InvalidThinkingLevel;
        try self.store.setSessionConfig(sessionConfig(self.selection, level, true));
        self.thinking_level = level;
        self.explicit_thinking = true;
        self.syncClients();
        return level;
    }

    pub fn cycleThinking(self: *Harness) !zpi.model.ThinkingLevel {
        return self.setThinking(@tagName(self.thinking_level.next()));
    }

    pub fn sessionDirectory(self: *const Harness, allocator: std.mem.Allocator) ![]u8 {
        const env_dir = self.environ.get("PI_CODING_AGENT_SESSION_DIR");
        const fallback = if (env_dir != null and env_dir.?.len > 0) env_dir else self.settings.session_dir;
        return recent_session.resolveDirectory(allocator, self.host_cwd, self.home, self.session_dir_override, fallback);
    }

    pub fn listSessions(self: *const Harness, allocator: std.mem.Allocator) ![]recent_session.SessionCandidate {
        const directory = self.sessionDirectory(allocator) catch |err| switch (err) {
            error.MissingHome => return try allocator.alloc(recent_session.SessionCandidate, 0),
            else => return err,
        };
        defer allocator.free(directory);
        return try recent_session.list(allocator, self.io, directory, self.cwd, 50);
    }

    pub fn newSession(self: *Harness) !StatusSummary {
        if (self.runtime.running) return error.AgentBusy;
        // A deferred plugin session may already have in-memory system entries.
        if (self.store.pending_create and (self.plugin_count > 0 or self.store.entries.items.len == 0)) {
            self.expireSessionGrants();
            return self.statusSummary();
        }
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var next = if (self.session_enabled) blk: {
            const directory = try self.sessionDirectory(a);
            var random: [16]u8 = undefined;
            self.io.random(&random);
            const name = try std.fmt.allocPrint(a, "{x}.jsonl", .{&random});
            const path = try std.fs.path.join(a, &.{ directory, name });
            break :blk try zpi.session.Store.deferred(self.gpa, self.io, path, self.cwd);
        } else zpi.session.Store.memory(self.gpa, self.io);
        errdefer next.deinit();
        try next.setSessionConfig(sessionConfig(self.selection, self.thinking_level, self.explicit_thinking));
        var staged = agent.Agent.init(self.gpa, self.io, self.provider, self.enabled_tools, self.cwd);
        staged.timing = self.runtime.timing;
        errdefer staged.deinit();
        self.configureSecurity(&staged);
        staged.cancel = self.runtime.cancel;
        if (self.max_turns_override) |limit| staged.max_turns = limit;
        staged.retry = self.runtime.retry;
        staged.compaction_hook = self.runtime.compaction_hook;
        staged.steering_hook = self.runtime.steering_hook;
        staged.before_tool_context = self;
        staged.before_tool_execute = beforeToolExecuteErased;
        staged.before_tool_gate = beforeToolGateErased;
        staged.after_tool_execute = afterToolExecuteErased;
        staged.on_turn_stop = onTurnStopErased;
        const history = try self.store.projectedActivePath(a);
        for (history) |entry| {
            if (entry.message.role != .system) continue;
            try staged.append(entry.message);
        }
        if (staged.messages.items.len == 0) try staged.append(.{ .role = .system, .content = &.{.{ .text = system_prompt.default_prompt }} });
        for (staged.messages.items) |message| _ = try next.appendMessage(message);
        try self.attachSkills(&staged);
        self.runtime.deinit();
        self.store.deinit();
        self.store = next;
        self.runtime = staged;
        self.expireSessionGrants();
        self.steering_mutex.lockUncancelable(self.io);
        for (self.steering_queue.items) |item| self.gpa.free(item);
        self.steering_queue.clearRetainingCapacity();
        self.steering_mutex.unlock(self.io);
        self.replacePluginScope("new");
        self.goal_mutex.lockUncancelable(self.io);
        self.goal_record.deinit(self.gpa);
        self.goal_mutex.unlock(self.io);
        self.checkpoint_mutex.lockUncancelable(self.io);
        self.checkpoints.clear(self.gpa);
        self.checkpoint_mutex.unlock(self.io);
        self.subagent_usage_mutex.lockUncancelable(self.io);
        self.subagent_usage = .{};
        self.subagent_requests = 0;
        self.subagent_usage_mutex.unlock(self.io);
        return self.statusSummary();
    }

    pub fn resumeSession(self: *Harness, path_input: []const u8) !StatusSummary {
        return self.resumeSessionForWorkspace(path_input, null);
    }

    pub fn resumeSessionForWorkspace(self: *Harness, path_input: []const u8, cwd: ?[]const u8) !StatusSummary {
        if (self.runtime.running) return error.AgentBusy;
        if (path_input.len == 0 or std.mem.indexOfScalar(u8, path_input, 0) != null or !std.unicode.utf8ValidateSlice(path_input)) {
            return error.InvalidSessionPath;
        }
        const resolved = blk: {
            if (std.mem.eql(u8, path_input, "~") or std.mem.startsWith(u8, path_input, "~/")) {
                const home_path = self.home orelse return error.MissingHome;
                const expanded = if (path_input.len == 1)
                    try self.gpa.dupe(u8, home_path)
                else
                    try std.fs.path.join(self.gpa, &.{ home_path, path_input[2..] });
                defer self.gpa.free(expanded);
                break :blk try std.fs.path.resolveAlloc(self.gpa, &.{ self.host_cwd, expanded });
            }
            break :blk try std.fs.path.resolveAlloc(self.gpa, &.{ self.host_cwd, path_input });
        };
        defer self.gpa.free(resolved);

        if (!self.store.pending_create) {
            if (self.store.file_path) |active_path| {
                if (std.mem.eql(u8, active_path, resolved)) return self.statusSummary();
            }
        }

        var next_store = try zpi.session.Store.openForWorkspace(self.gpa, self.io, resolved, cwd);
        var installed = false;
        errdefer if (!installed) next_store.deinit();

        const saved = next_store.session_config;
        const selection = if (saved) |value| try self.loadSavedSelection(value) else self.selection;
        const next_compaction = if (saved != null)
            try self.settings.compactionFor(self.arena.allocator(), selection.provider, selection.model)
        else
            self.compaction_settings;

        const projected = try next_store.projectedActivePath(self.gpa);
        defer self.gpa.free(projected);

        var staged = agent.Agent.init(self.gpa, self.io, self.provider, self.enabled_tools, self.runtime.cwd);
        staged.timing = self.runtime.timing;
        errdefer if (!installed) staged.deinit();
        self.configureSecurity(&staged);
        staged.cancel = self.runtime.cancel;
        if (self.max_turns_override) |limit| staged.max_turns = limit;
        staged.retry = self.runtime.retry;
        staged.compaction_hook = self.runtime.compaction_hook;
        staged.steering_hook = self.runtime.steering_hook;
        staged.before_tool_context = self;
        staged.before_tool_execute = beforeToolExecuteErased;
        staged.before_tool_gate = beforeToolGateErased;
        staged.after_tool_execute = afterToolExecuteErased;
        staged.on_turn_stop = onTurnStopErased;

        try loadStoredMessages(&staged, projected);
        if (staged.messages.items.len == 0) {
            try staged.append(.{ .role = .system, .content = &.{.{ .text = system_prompt.default_prompt }} });
            _ = try next_store.appendMessage(staged.messages.items[0]);
        }
        try self.attachSkills(&staged);

        self.runtime.deinit();
        self.store.deinit();
        self.store = next_store;
        self.runtime = staged;
        if (saved) |value| {
            self.selection = selection;
            self.thinking_level = value.thinking;
            self.explicit_thinking = value.explicit_thinking;
            self.compaction_settings = next_compaction;
            self.syncClients();
        }
        self.expireSessionGrants();
        installed = true;
        self.replacePluginScope("resume");
        try self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased });
        return self.statusSummary();
    }

    pub fn compact(self: *Harness, focus: []const u8) !bool {
        const compacted = try self.runCompaction(if (focus.len > 0) focus else null, false, true);
        if (!compacted) try self.emitEvent(.compaction_empty);
        return compacted;
    }

    pub fn treeCount(self: *const Harness) usize {
        return self.store.entries.items.len;
    }

    pub fn treeActiveIndex(self: *const Harness) ?usize {
        return if (self.store.active_leaf) |id| self.store.entryIndex(id) else null;
    }

    pub fn treeEntryAt(self: *const Harness, index: usize) TreeEntryView {
        const entry = self.store.entries.items[index];
        var depth: usize = 0;
        var parent = entry.parent_id;
        while (depth < 4) : (depth += 1) {
            const parent_index = self.store.entryIndex(parent orelse break) orelse break;
            parent = self.store.entries.items[parent_index].parent_id;
        }
        const text = if (entry.branch_summary) |summary|
            summary.summary
        else if (entry.compaction) |compacted_entry|
            compacted_entry.summary
        else
            firstMessageText(entry.message);
        return .{
            .id = entry.id,
            .parent_id = entry.parent_id,
            .role = if (entry.branch_summary != null) "branch_summary" else if (entry.compaction != null) "compaction" else @tagName(entry.message.role),
            .preview = text,
            .depth = @min(depth, 4),
            .is_user_message = entry.branch_summary == null and entry.compaction == null and entry.message.role == .user,
            .full_text = text,
        };
    }

    pub fn treePage(self: *const Harness, end_index: usize) !TreePage {
        const entries = self.store.entries.items;
        const bounded_end = @min(end_index, entries.len);
        const start = bounded_end -| 50;
        const active = self.store.active_leaf orelse "root";
        const items = try self.gpa.alloc(TreeListEntry, bounded_end - start);
        for (entries[start..bounded_end], items) |entry, *out| {
            const label = if (entry.branch_summary != null) "branch_summary" else if (entry.compaction != null) "compaction" else @tagName(entry.message.role);
            const text = if (entry.branch_summary) |summary| summary.summary else if (entry.compaction) |c| c.summary else firstMessageText(entry.message);
            var length = @min(std.mem.indexOfAny(u8, text, "\r\n\t") orelse text.len, 72);
            while (length > 0 and length < text.len and (text[length] & 0xc0) == 0x80) length -= 1;
            out.* = .{
                .id = entry.id,
                .parent_id = entry.parent_id,
                .label = label,
                .preview = text[0..length],
                .is_active = std.mem.eql(u8, entry.id, active),
            };
        }
        return .{
            .active = active,
            .entries = items,
            .earlier_id = if (start > 0) entries[start].id else null,
            .allocator = self.gpa,
        };
    }

    pub fn runTreeCommand(self: *Harness, args: []const u8) !TreeCommandResult {
        var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
        const first = words.next() orelse "--list";
        if (std.mem.eql(u8, first, "--list")) {
            if (words.next() != null) return error.InvalidTreeArguments;
            return .{ .list = try self.treePage(self.store.entries.items.len) };
        }
        const older = std.mem.eql(u8, first, "--older");
        const summarize = std.mem.eql(u8, first, "--summary");
        const target = if (older or summarize) words.next() orelse return error.InvalidTreeArguments else first;
        if (words.next() != null) return error.InvalidTreeArguments;
        const index = self.store.entryIndex(target) orelse return error.UnknownSessionEntry;
        if (older) return .{ .list = try self.treePage(index) };
        if (self.store.failed or self.runtime.commit_failed) return error.SessionWriteFailed;
        if (self.store.active_leaf) |id| {
            if (std.mem.eql(u8, id, target)) return .already_active;
        }

        const projected = try self.store.projectedPathFrom(self.gpa, target);
        defer self.gpa.free(projected);
        var staged = agent.Agent.init(self.gpa, self.io, self.provider, self.enabled_tools, self.runtime.cwd);
        staged.timing = self.runtime.timing;
        if (self.max_turns_override) |limit| staged.max_turns = limit;
        defer staged.deinit();
        try loadStoredMessages(&staged, projected);
        const Guard = struct {
            fn reject(_: *anyopaque, _: agent.Event) anyerror!void {
                return error.IncompleteBranchToolBatch;
            }
        };
        try staged.reconcile(.{ .context = self, .emit = Guard.reject });

        const summary = if (summarize) blk: {
            const departed = try self.store.departedPath(self.gpa, target);
            defer self.gpa.free(departed);
            break :blk try self.summarizeBranch(departed);
        } else null;
        defer if (summary) |text| self.gpa.free(text);
        if (summary) |text| {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            try staged.append(try zpi.session.branchSummaryMessage(scratch.allocator(), text));
        }
        try self.attachSkills(&staged);
        if (self.runtime.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        const active_target = if (summary) |text|
            try self.store.branchWithSummary(target, text)
        else blk: {
            try self.store.branch(target);
            break :blk target;
        };
        _ = active_target;
        std.mem.swap(@TypeOf(staged.messages), &self.runtime.messages, &staged.messages);
        std.mem.swap(std.heap.ArenaAllocator, &self.runtime.arena, &staged.arena);
        self.runtime.unresolved_tools = false;
        return .{ .branched = .{
            .target = self.store.entries.items[self.store.entryIndex(target).?].id,
            .summarized = summary != null,
        } };
    }

    pub fn sessionStats(self: *const Harness) !SessionStats {
        var total: usize = 0;
        var users: usize = 0;
        var assistants: usize = 0;
        var tool_calls: usize = 0;
        var tool_results: usize = 0;
        for (self.runtime.messages.items) |message| {
            if (message.role == .system) continue;
            total += 1;
            switch (message.role) {
                .user => users += 1,
                .assistant => {
                    assistants += 1;
                    for (message.content) |part| {
                        if (part == .tool_call) tool_calls += 1;
                    }
                },
                .tool_result => tool_results += 1,
                .system => unreachable,
            }
        }
        const defs = try self.gpa.alloc(zpi.model.ToolDefinition, self.enabled_tools.len);
        defer self.gpa.free(defs);
        for (self.enabled_tools, defs) |tool, *def| def.* = tool.definition;
        const est = zpi.context_budget.estimateInputTokens(self.gpa, self.runtime.messages.items, defs) catch 0;
        return .{
            .file_path = self.store.file_path,
            .provider = self.selection.provider,
            .model = self.selection.model,
            .api = self.selection.api,
            .thinking_level = self.thinking_level,
            .total_messages = total,
            .user_messages = users,
            .assistant_messages = assistants,
            .tool_calls = tool_calls,
            .tool_results = tool_results,
            .active_leaf = self.store.active_leaf,
            .context_tokens_estimate = est,
            .context_window = self.selection.context_window,
        };
    }

    pub fn reloadAuth(self: *Harness) !void {
        const a = self.arena.allocator();
        const refreshed = try config.load(a, self.io, self.environ, .{
            .provider = self.selection.provider,
            .model = self.selection.model,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
        });
        self.selection = refreshed;
        self.applySelectionToClients();
    }

    fn applySelectionToClients(self: *Harness) void {
        self.openai_client.config.endpoint = self.selection.endpoint;
        self.openai_client.config.model_id = self.selection.model;
        self.openai_client.config.api_key = self.selection.api_key;
        self.openai_client.config.headers = self.selection.headers;
        self.openai_client.config.max_tokens = self.selection.max_tokens;
        self.openai_client.config.context_window = self.selection.context_window;
        self.openai_client.config.compat = self.selection.openai_compat;

        self.responses_client.config.endpoint = self.selection.endpoint;
        self.responses_client.config.model_id = self.selection.model;
        self.responses_client.config.api_key = self.selection.api_key;
        self.responses_client.config.headers = self.selection.headers;
        self.responses_client.config.max_tokens = self.selection.max_tokens;
        self.responses_client.config.context_window = self.selection.context_window;
        self.responses_client.config.thinking_level = self.thinking_level;
        self.responses_client.config.codex_backend = std.mem.eql(u8, self.selection.provider, "openai-codex");
        self.responses_client.config.prompt_cache_key = self.promptCacheKey();

        self.anthropic_client.config.endpoint = self.selection.endpoint;
        self.anthropic_client.config.model_id = self.selection.model;
        self.anthropic_client.config.api_key = self.selection.api_key;
        self.anthropic_client.config.use_oauth_bearer = self.selection.use_oauth_bearer;
        self.anthropic_client.config.headers = self.selection.headers;
        self.anthropic_client.config.max_tokens = self.selection.max_tokens;
        self.anthropic_client.config.context_window = self.selection.context_window;
        self.anthropic_client.config.thinking_level = self.thinking_level;

        self.gemini_client.config.endpoint = self.selection.endpoint;
        self.gemini_client.config.model_id = self.selection.model;
        self.gemini_client.config.api_key = self.selection.api_key;
        self.gemini_client.config.use_oauth_bearer = self.selection.use_oauth_bearer;
        self.gemini_client.config.headers = self.selection.headers;
        self.gemini_client.config.max_tokens = self.selection.max_tokens;
        self.gemini_client.config.context_window = self.selection.context_window;
        self.gemini_client.config.thinking_level = self.thinking_level;

        self.provider = switch (self.selection.api) {
            .openai_completions => self.openai_client.provider(),
            .openai_responses => self.responses_client.provider(),
            .anthropic_messages => self.anthropic_client.provider(),
            .gemini_generate_content => self.gemini_client.provider(),
        };
        self.runtime.provider = self.provider;
    }

    pub fn modelCost(self: *const Harness) ?ModelCost {
        return self.selection.cost;
    }

    pub fn contextSummary(self: *const Harness) !ContextSummary {
        const defs = try self.gpa.alloc(zpi.model.ToolDefinition, self.enabled_tools.len);
        defer self.gpa.free(defs);
        for (self.enabled_tools, defs) |tool, *def| def.* = tool.definition;
        const breakdown = try zpi.context_budget.estimateBreakdown(self.gpa, self.runtime.messages.items, defs);
        const proj_tok: u64 = if (self.project_context) |ctx| (zpi.context_budget.estimateTextTokens(ctx) catch 0) else 0;
        const skills_tok: u64 = if (self.skills_prompt.len > 0) (zpi.context_budget.estimateTextTokens(self.skills_prompt) catch 0) else 0;
        return .{
            .provider = self.selection.provider,
            .model = self.selection.model,
            .context_window = self.selection.context_window,
            .breakdown = breakdown,
            .project_context_tokens = proj_tok,
            .skills_tokens = skills_tok,
        };
    }

    fn recordSubagentUsageErased(parent: *anyopaque, usage: subagent.Usage, requests: usize) void {
        const self: *Harness = @ptrCast(@alignCast(parent));
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        self.subagent_usage.input_tokens +|= usage.inputTokens;
        self.subagent_usage.output_tokens +|= usage.outputTokens;
        self.subagent_usage.cache_read_tokens +|= usage.cacheReadTokens;
        self.subagent_usage.cache_write_tokens +|= usage.cacheWriteTokens;
        self.subagent_usage.total_tokens +|= usage.totalTokens;
        self.subagent_requests +|= requests;
    }

    pub fn subagentUsageSummary(self: *Harness) struct { usage: zpi.model.Usage, requests: usize } {
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        return .{ .usage = self.subagent_usage, .requests = self.subagent_requests };
    }

    const ChildCompactor = struct {
        allocator: std.mem.Allocator,
        child: *agent.Agent,
        defs: []const zpi.model.ToolDefinition,
        context_window: u32,
        settings: zpi.compaction.Settings,

        fn beforeTurn(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.context_window == 0 or !self.settings.enabled) return;
            if (!try zpi.compaction.shouldCompact(self.allocator, self.child.messages.items, self.defs, self.context_window, self.settings)) return;
            _ = try self.compactInMemory();
        }

        fn recoverOverflow(context: *anyopaque) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.compactInMemory();
        }

        fn compactInMemory(self: *@This()) !bool {
            const msgs = self.child.messages.items;
            // Find first non-system index (must preserve leading system messages and initial task).
            var first_non_sys: usize = 0;
            while (first_non_sys < msgs.len and msgs[first_non_sys].role == .system) : (first_non_sys += 1) {}
            if (msgs.len <= first_non_sys + 4) return false;
            // Choose a safe cut boundary starting at an assistant or user turn (never splitting tool_call/tool_result).
            const target = first_non_sys + 1 + (msgs.len - first_non_sys - 1) / 2;
            var cut = target;
            while (cut < msgs.len and msgs[cut].role == .tool_result) : (cut += 1) {}
            if (cut <= first_non_sys + 1 or cut >= msgs.len) return false;

            const dropped = cut - (first_non_sys + 1);
            const summary = try std.fmt.allocPrint(
                self.allocator,
                "[Subagent auto-compaction: summarized {d} earlier intermediate messages to stay within context window. Continue from the remaining recent results.]",
                .{dropped},
            );
            var kept: std.ArrayList(zpi.model.Message) = .empty;
            defer kept.deinit(self.allocator);
            for (msgs[0 .. first_non_sys + 1]) |m| try kept.append(self.allocator, m);
            try kept.append(self.allocator, .{ .role = .user, .content = &.{.{ .text = summary }} });
            for (msgs[cut..]) |m| try kept.append(self.allocator, m);
            self.child.messages.clearRetainingCapacity();
            for (kept.items) |m| try self.child.append(m);
            return true;
        }
    };

    fn runChildErased(parent: *anyopaque, ctx: agent.ToolContext, request: subagent.Request, sink: agent.Sink) anyerror!subagent.ChildOutput {
        const self: *Harness = @ptrCast(@alignCast(parent));
        var active_wt: ?worktree.Worktree = null;
        var child_cwd = ctx.cwd;
        var extra_reads_storage: [1][]const u8 = undefined;
        var extra_reads: []const []const u8 = &.{};

        const want_worktree = switch (self.subagent_isolation) {
            .worktree => true,
            .shared => request.isolation == .worktree,
            .auto => request.isolation == .worktree or (request.isolation == .inherit and request.parallel_count > 1),
        };
        const require_worktree = self.subagent_isolation == .worktree or request.isolation == .worktree;

        if (want_worktree) {
            self.worktree_mutex.lockUncancelable(ctx.io);
            defer self.worktree_mutex.unlock(ctx.io);
            const repo_opt: ?worktree.RepoInfo = worktree.verifyGitRepo(ctx.allocator, ctx.io, ctx.cwd) catch |err| blk: {
                if (require_worktree) return err;
                break :blk null;
            };
            if (repo_opt) |repo| {
                const wt_base = try std.fs.path.join(ctx.allocator, &.{ self.tool_set.temp_dir, "zpi-worktrees" });
                const wt = try worktree.create(ctx.allocator, ctx.io, repo, wt_base, request.name);
                active_wt = wt;
                child_cwd = wt.path;
                extra_reads_storage[0] = wt.git_common_dir;
                extra_reads = extra_reads_storage[0..1];
            }
        }
        var wt_cleaned = false;
        defer if (active_wt) |wt| {
            if (!wt_cleaned) {
                self.worktree_mutex.lockUncancelable(ctx.io);
                defer self.worktree_mutex.unlock(ctx.io);
                worktree.remove(ctx.allocator, ctx.io, wt);
            }
        };

        var child_sandbox = self.sandbox;
        child_sandbox.workspace = zpi.sandbox.canonicalizePath(ctx.allocator, ctx.io, child_cwd, child_cwd, false) catch child_cwd;
        if (extra_reads.len > 0) {
            var merged: std.ArrayList([]const u8) = .empty;
            for (self.sandbox.extra_read_paths) |p| try merged.append(ctx.allocator, p);
            for (extra_reads) |p| try merged.append(ctx.allocator, p);
            child_sandbox.extra_read_paths = merged.items;
        }
        var tools = try zpi.tools.ToolSet.initWithOptions(ctx.allocator, .{
            .temp_dir = self.tool_set.temp_dir,
            .allow_loopback_web_fetch = self.tool_set.web_fetch_store.allow_loopback,
            .web_search_config = self.tool_set.web_search_config,
            .cwd = child_cwd,
            .sandbox = child_sandbox,
        });
        defer tools.deinit();
        var enabled: std.ArrayList(agent.Tool) = .empty;
        defer enabled.deinit(ctx.allocator);
        const tool_filter = request.toolFilter();
        // Only ordinary, enabled native tools are delegated. Matching executor
        // pointers also preserves extension gates and replacements on the parent.
        // Optional readOnly / tools filters strictly narrow the child's tool set
        // and can never grant a tool not already enabled on the parent.
        for (tools.tools) |tool| {
            if (request.read_only and !subagent.isReadOnlyTool(tool.definition.name)) continue;
            if (tool_filter) |allowed| {
                var listed = false;
                for (allowed) |name| {
                    if (std.mem.eql(u8, name, tool.definition.name)) {
                        listed = true;
                        break;
                    }
                }
                if (!listed) continue;
            }
            for (self.all_enabled_tools) |parent_tool| {
                if (parent_tool.execute == tool.execute and std.mem.eql(u8, parent_tool.definition.name, tool.definition.name)) {
                    try enabled.append(ctx.allocator, tool);
                    break;
                }
            }
        }
        // Inherit parent-enabled MCP and Skill tools when permitted (never recursive subagent/bg/interactive tools).
        if (!request.read_only and (request.include_mcp or request.include_skills)) {
            for (self.all_enabled_tools) |parent_tool| {
                const is_mcp = parent_tool.source == .mcp;
                const is_skill = std.mem.startsWith(u8, parent_tool.definition.name, "skill__");
                if (!((is_mcp and request.include_mcp) or (is_skill and request.include_skills))) continue;
                if (tool_filter) |allowed| {
                    var listed = false;
                    for (allowed) |name| {
                        if (std.mem.eql(u8, name, parent_tool.definition.name)) {
                            listed = true;
                            break;
                        }
                    }
                    if (!listed) continue;
                }
                try enabled.append(ctx.allocator, parent_tool);
            }
        }

        const child_selection: Selection = if (request.model) |req_model| blk: {
            break :blk config.load(ctx.allocator, ctx.io, self.environ, .{
                .model = req_model,
                .endpoint = self.endpoint_override,
                .api_key = self.api_key_override,
                .models_file = self.models_file,
                .default_provider = self.selection.provider,
            }) catch return error.InvalidSubagentModel;
        } else self.selection;
        const child_thinking: zpi.model.ThinkingLevel = request.thinking_level orelse
            (if (request.model != null) child_selection.thinking_suffix else null) orelse
            self.thinking_level;

        var chat = self.openai_client;
        var responses = self.responses_client;
        var anthropic = self.anthropic_client;
        var gemini = self.gemini_client;
        if (request.model != null or request.thinking_level != null) {
            chat.config.endpoint = child_selection.endpoint;
            chat.config.model_id = child_selection.model;
            chat.config.api_key = child_selection.api_key;
            chat.config.headers = child_selection.headers;
            chat.config.max_tokens = child_selection.max_tokens;
            chat.config.context_window = child_selection.context_window;
            chat.config.thinking_level = child_thinking;
            chat.config.compat = child_selection.openai_compat;

            responses.config.endpoint = child_selection.endpoint;
            responses.config.model_id = child_selection.model;
            responses.config.api_key = child_selection.api_key;
            responses.config.headers = child_selection.headers;
            responses.config.max_tokens = child_selection.max_tokens;
            responses.config.context_window = child_selection.context_window;
            responses.config.thinking_level = child_thinking;
            responses.config.codex_backend = std.mem.eql(u8, child_selection.provider, "openai-codex");

            anthropic.config.endpoint = child_selection.endpoint;
            anthropic.config.model_id = child_selection.model;
            anthropic.config.api_key = child_selection.api_key;
            anthropic.config.use_oauth_bearer = child_selection.use_oauth_bearer;
            anthropic.config.headers = child_selection.headers;
            anthropic.config.max_tokens = child_selection.max_tokens;
            anthropic.config.context_window = child_selection.context_window;
            anthropic.config.thinking_level = child_thinking;

            gemini.config.endpoint = child_selection.endpoint;
            gemini.config.model_id = child_selection.model;
            gemini.config.api_key = child_selection.api_key;
            gemini.config.use_oauth_bearer = child_selection.use_oauth_bearer;
            gemini.config.headers = child_selection.headers;
            gemini.config.max_tokens = child_selection.max_tokens;
            gemini.config.context_window = child_selection.context_window;
            gemini.config.thinking_level = child_thinking;
        }
        chat.cancel = ctx.cancel;
        responses.cancel = ctx.cancel;
        anthropic.cancel = ctx.cancel;
        gemini.cancel = ctx.cancel;
        const provider = switch (child_selection.api) {
            .openai_completions => chat.provider(),
            .openai_responses => responses.provider(),
            .anthropic_messages => anthropic.provider(),
            .gemini_generate_content => gemini.provider(),
        };
        var child = agent.Agent.init(ctx.allocator, ctx.io, provider, enabled.items, child_cwd);
        defer child.deinit();
        const child_defs = try ctx.allocator.alloc(zpi.model.ToolDefinition, enabled.items.len);
        for (enabled.items, child_defs) |tool, *dst| dst.* = tool.definition;
        var child_compactor: ChildCompactor = .{
            .allocator = ctx.allocator,
            .child = &child,
            .defs = child_defs,
            .context_window = child_selection.context_window,
            .settings = self.compaction_settings,
        };
        child.compaction_hook = .{
            .context = &child_compactor,
            .before_turn = ChildCompactor.beforeTurn,
            .recover_overflow = ChildCompactor.recoverOverflow,
        };
        self.configureSecurity(&child);
        if (active_wt) |wt| child.policy_root_override = wt.repo_root;
        child.cancel = ctx.cancel;
        child.retry = self.runtime.retry;
        child.max_turns = request.max_turns;
        var child_store: ?zpi.session.Store = null;
        defer if (child_store) |*cs| cs.deinit();
        var persisted_session_id: ?[]const u8 = null;
        var resumed_child = false;

        if (request.persist_session or request.session_id != null) {
            const sid = if (request.session_id) |s|
                try ctx.allocator.dupe(u8, s)
            else blk: {
                const seq = self.subagent_session_seq.fetchAdd(1, .monotonic);
                break :blk try std.fmt.allocPrint(ctx.allocator, "sa_sess_{d}", .{seq});
            };
            persisted_session_id = sid;
            const base_dir: []const u8 = if (self.store.file_path) |sp|
                std.fs.path.dirname(sp) orelse self.tool_set.temp_dir
            else
                self.tool_set.temp_dir;
            const sa_dir = try std.fs.path.join(ctx.allocator, &.{ base_dir, "subagents" });
            std.Io.Dir.cwd().createDirPath(ctx.io, sa_dir) catch {};
            const fname = try std.fmt.allocPrint(ctx.allocator, "{s}.jsonl", .{sid});
            const child_path = try std.fs.path.join(ctx.allocator, &.{ sa_dir, fname });
            var cs = zpi.session.Store.openForWorkspace(ctx.allocator, ctx.io, child_path, child_cwd) catch |err| switch (err) {
                error.FileNotFound => try zpi.session.Store.create(ctx.allocator, ctx.io, child_path, child_cwd),
                else => return err,
            };
            if (cs.entries.items.len > 0) {
                const prior = try cs.projectedActivePath(ctx.allocator);
                defer ctx.allocator.free(prior);
                try loadStoredMessages(&child, prior);
                resumed_child = true;
            }
            child_store = cs;
        }

        if (!resumed_child) {
            for (self.runtime.messages.items) |message| {
                if (message.role == .system) {
                    try child.append(message);
                    if (child_store) |*cs| _ = try cs.appendMessage(message);
                }
            }
            if (request.system_prompt) |extra_sys| {
                const sys_msg: zpi.model.Message = .{ .role = .system, .content = &.{.{ .text = extra_sys }} };
                try child.append(sys_msg);
                if (child_store) |*cs| _ = try cs.appendMessage(sys_msg);
            }
        }
        const child_prompt: []const u8 = if (request.context) |handoff|
            try ctx.allocator.print("Context:\n{s}\n\nTask:\n{s}", .{ handoff, request.task })
        else
            request.task;

        const ChildSinkBridge = struct {
            inner: agent.Sink,
            store: ?*zpi.session.Store,
            fn emit(raw: *anyopaque, event: agent.Event) anyerror!void {
                const bridge: *@This() = @ptrCast(@alignCast(raw));
                if (event == .message_appended) {
                    if (bridge.store) |cs| _ = try cs.appendMessage(event.message_appended);
                }
                try bridge.inner.emit(bridge.inner.context, event);
            }
        };
        var bridge: ChildSinkBridge = .{
            .inner = sink,
            .store = if (child_store != null) &child_store.? else null,
        };
        try child.prompt(child_prompt, .{ .context = &bridge, .emit = ChildSinkBridge.emit });
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(ctx.allocator);
        var idx = child.messages.items.len;
        while (idx > 0) {
            idx -= 1;
            const msg = child.messages.items[idx];
            if (msg.role != .assistant) continue;
            for (msg.content) |part| switch (part) {
                .text => |value| try text.appendSlice(ctx.allocator, value),
                else => {},
            };
            if (text.items.len > 0) break;
        }

        var wt_info: ?subagent.WorktreeInfo = null;
        if (active_wt) |wt| {
            self.worktree_mutex.lockUncancelable(ctx.io);
            defer self.worktree_mutex.unlock(ctx.io);
            const summary = try worktree.inspect(ctx.allocator, ctx.io, wt, request.keep_worktree);
            wt_info = .{
                .isolated = summary.isolated,
                .head = summary.head,
                .changedFiles = summary.changed_files,
                .diff = summary.diff,
                .diffTruncated = summary.diff_truncated,
                .preserved = summary.preserved,
                .path = summary.path,
            };
            if (!request.keep_worktree) {
                worktree.remove(ctx.allocator, ctx.io, wt);
            }
            wt_cleaned = true;
        }
        const model_label = if (request.model != null)
            try ctx.allocator.print("{s}/{s}", .{ child_selection.provider, child_selection.model })
        else
            null;
        return .{
            .text = try ctx.allocator.dupe(u8, text.items),
            .worktree = wt_info,
            .model = model_label,
            .session_id = persisted_session_id,
        };
    }

    fn configureSecurity(self: *Harness, runtime: *agent.Agent) void {
        if (self.security_policy.mode == .compatibility and !self.audit_sink.enabled() and self.security_policy.grants.len == 0) return;
        runtime.security_context = self;
        runtime.authorize_tool = authorizeToolErased;
        runtime.authorize_url = authorizeUrlErased;
        runtime.audit_tool_outcome = auditToolOutcomeErased;
        runtime.fail_stop_on_denial = self.unattended;
    }

    fn authorizeToolErased(context: ?*anyopaque, tool: agent.Tool, tool_context: agent.ToolContext, arguments: std.json.Value, authorization: *?zpi.security.Authorization) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        const capability = tool.capability orelse return error.UnclassifiedTool;
        // Web fetch and web search authorize each actual destination URL
        // immediately before use, including extension-rewritten URLs and redirects.
        if (tool.builtin and (std.mem.eql(u8, tool.definition.name, "web_fetch") or std.mem.eql(u8, tool.definition.name, "web_search"))) return;
        const target: zpi.security.TargetKind = switch (capability) {
            .filesystem_read, .filesystem_write => .path,
            .process_exec => .command,
            .network_connect => .url,
            .mcp_start => .server,
            .extension_load, .native_plugin_load => .plugin,
            else => .tool,
        };
        var owned_target: ?[]const u8 = null;
        defer if (owned_target) |v| tool_context.allocator.free(v);
        const target_value: ?[]const u8 = switch (target) {
            .path => if (tool.builtin and arguments == .object) blk: {
                const name = tool.definition.name;
                if (std.mem.eql(u8, name, "get_content")) break :blk null;
                const input = if (arguments.object.get("path")) |value| input: {
                    if (value != .string) break :blk null;
                    break :input value.string;
                } else if (std.mem.eql(u8, name, "ls") or std.mem.eql(u8, name, "find") or std.mem.eql(u8, name, "grep")) "." else break :blk null;
                const canonical = canonicalPolicyPath(tool_context, input, std.mem.eql(u8, name, "write")) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => {
                        authorization.* = try self.recordAuthorization(.{ .capability = capability, .source = tool.source, .target = .{ .kind = .path } }, .{
                            .decision = .deny,
                            .policy_source = .validation,
                            .reason = "unresolved-path",
                        }, null);
                        return error.CapabilityDenied;
                    },
                };
                owned_target = canonical;
                break :blk canonical;
            } else null,
            .command => if (arguments == .object) blk: {
                const value = arguments.object.get("command") orelse break :blk tool.definition.name;
                break :blk if (value == .string) value.string else tool.definition.name;
            } else tool.definition.name,
            .url => if (arguments == .object) blk: {
                const value = arguments.object.get("url") orelse break :blk null;
                break :blk if (value == .string) value.string else null;
            } else null,
            else => tool.definition.name,
        };
        var recorded = try self.authorizeTarget(capability, tool.source, target, target_value, null);
        // Never retain transient target_value pointers after authorization returns.
        recorded.request.target.value = null;
        authorization.* = recorded;
        if (!recorded.result.allowed()) return error.CapabilityDenied;
    }

    fn canonicalPolicyPath(ctx: agent.ToolContext, input: []const u8, allow_missing: bool) ![]const u8 {
        const a = ctx.allocator;
        const canonical = try zpi.sandbox.canonicalizePath(a, ctx.io, ctx.cwd, input, allow_missing);
        if (ctx.policy_root_override) |policy_root| {
            const cwd_canon = zpi.sandbox.canonicalizePath(a, ctx.io, ctx.cwd, ctx.cwd, false) catch return canonical;
            defer a.free(cwd_canon);
            if (zpi.sandbox.isWithinSubtree(canonical, cwd_canon)) {
                defer a.free(canonical);
                const rel = std.mem.trimStart(u8, canonical[cwd_canon.len..], "/");
                if (rel.len == 0) return a.dupe(u8, policy_root);
                return std.fs.path.join(a, &.{ policy_root, rel });
            }
        }
        return canonical;
    }

    fn authorizeUrlErased(context: ?*anyopaque, url: []const u8, authorization: *?zpi.security.Authorization) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        var recorded = try self.authorizeTarget(.network_connect, .builtin_tool, .url, url, null);
        recorded.request.target.value = null;
        authorization.* = recorded;
        if (!recorded.result.allowed()) return error.CapabilityDenied;
    }

    fn expireSessionGrants(self: *Harness) void {
        self.authorization_mutex.lockUncancelable(self.io);
        defer self.authorization_mutex.unlock(self.io);
        self.security_policy.active_scopes.session = false;
    }

    /// Dynamically grant a capability for the current session (expires on
    /// `newSession` or `resumeSession`). Explicit deny rules still take
    /// precedence during evaluation.
    pub fn addSessionGrant(self: *Harness, capability: zpi.security.Capability) !void {
        self.authorization_mutex.lockUncancelable(self.io);
        defer self.authorization_mutex.unlock(self.io);
        try self.appendGrantLocked(.{ .capability = capability, .scope = .session, .effect = .allow });
    }

    fn appendGrantLocked(self: *Harness, new_grant: zpi.security.Grant) !void {
        const a = self.arena.allocator();
        const keep_existing_session = self.security_policy.active_scopes.session;
        var kept: usize = 0;
        for (self.grants) |grant| {
            if (!keep_existing_session and grant.scope == .session) continue;
            kept += 1;
        }
        const next_grants = try a.alloc(zpi.security.Grant, kept + 1);
        const next_consumed = try a.alloc(bool, kept + 1);
        var idx: usize = 0;
        for (self.grants, self.request_grants) |grant, consumed| {
            if (!keep_existing_session and grant.scope == .session) continue;
            next_grants[idx] = grant;
            next_consumed[idx] = consumed;
            idx += 1;
        }
        next_grants[idx] = new_grant;
        next_consumed[idx] = false;
        self.grants = next_grants;
        self.request_grants = next_consumed;
        self.security_policy.grants = next_grants;
        if (new_grant.scope == .session) self.security_policy.active_scopes.session = true;
        if (new_grant.scope == .persistent) self.security_policy.active_scopes.persistent = true;
    }

    fn userApprovalRulesPath(a: std.mem.Allocator, host_cwd: []const u8, env: *const std.process.Environ.Map) !?[]u8 {
        if (env.get("PI_CODING_AGENT_DIR")) |dir| {
            if (dir.len > 0 and std.mem.indexOfScalar(u8, dir, 0) == null and std.unicode.utf8ValidateSlice(dir)) {
                const resolved = try std.fs.path.resolveAlloc(a, &.{ host_cwd, dir });
                defer a.free(resolved);
                return try std.fs.path.join(a, &.{ resolved, "approval-rules.json" });
            }
        }
        const home = env.get("HOME") orelse return null;
        return try std.fs.path.join(a, &.{ home, ".zpi", "agent", "approval-rules.json" });
    }

    fn loadUserApprovalRules(a: std.mem.Allocator, io: std.Io, host_cwd: []const u8, env: *const std.process.Environ.Map) ![]zpi.security.Grant {
        const path = (try userApprovalRulesPath(a, host_cwd, env)) orelse return &.{};
        defer a.free(path);
        const fd = std.posix.openat(std.Io.Dir.cwd().handle, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0) catch return &.{};
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(io);
        const stat = file.stat(io) catch return &.{};
        if (!zpi.audit.isPrivateFile(file, stat) or stat.size > zpi.security.max_policy_bytes) return &.{};
        const bytes = try a.alloc(u8, @intCast(stat.size));
        defer a.free(bytes);
        if ((file.readPositionalAll(io, bytes, 0) catch return &.{}) != bytes.len) return &.{};
        return zpi.security.parsePolicy(a, bytes) catch &.{};
    }

    fn saveUserApprovalRuleLocked(self: *Harness, new_grant: zpi.security.Grant) !void {
        if (self.unattended) return;
        const path = (try userApprovalRulesPath(self.gpa, self.host_cwd, self.environ)) orelse return;
        defer self.gpa.free(path);
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        }
        var existing: std.ArrayList(zpi.security.Grant) = .empty;
        defer existing.deinit(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        if (loadUserApprovalRules(scratch.allocator(), self.io, self.host_cwd, self.environ)) |prev| {
            for (prev) |g| try existing.append(self.gpa, g);
        } else |_| {}
        var dup = false;
        for (existing.items) |g| {
            if (g.capability == new_grant.capability and g.effect == new_grant.effect and g.target_kind == new_grant.target_kind and g.target_match == new_grant.target_match) {
                if (g.target_value == null and new_grant.target_value == null) {
                    dup = true;
                    break;
                }
                if (g.target_value != null and new_grant.target_value != null and std.mem.eql(u8, g.target_value.?, new_grant.target_value.?)) {
                    dup = true;
                    break;
                }
            }
        }
        if (!dup and existing.items.len < 256) try existing.append(self.gpa, new_grant);
        const json_bytes = try zpi.security.serializePolicy(self.gpa, existing.items);
        defer self.gpa.free(json_bytes);
        const fd = try std.posix.openat(std.Io.Dir.cwd().handle, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(self.io);
        file.setPermissions(self.io, .fromMode(0o600)) catch {};
        try file.writeStreamingAll(self.io, json_bytes);
    }

    fn auditToolOutcomeErased(context: ?*anyopaque, tool: agent.Tool, authorization: ?zpi.security.Authorization, outcome: zpi.security.Outcome) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        _ = tool.capability orelse return error.UnclassifiedTool;
        const recorded = authorization orelse return;
        if (!recorded.result.allowed()) return;
        try self.auditOutcome(outcome, recorded);
    }

    pub const Authorization = zpi.security.Authorization;

    pub fn authorize(self: *Harness, capability: zpi.security.Capability, source: zpi.security.Source, target: zpi.security.TargetKind, parent_id: ?u64) !Authorization {
        return self.authorizeTarget(capability, source, target, null, parent_id);
    }

    pub fn authorizeTarget(self: *Harness, capability: zpi.security.Capability, source: zpi.security.Source, target: zpi.security.TargetKind, target_value: ?[]const u8, parent_id: ?u64) !Authorization {
        return self.authorizeImpl(.{ .capability = capability, .source = source, .target = .{ .kind = target, .value = target_value } }, parent_id, true);
    }

    /// Editor actions run on the thread that handles approval input; they must
    /// not block waiting for an approval dialog on that same thread.
    pub fn authorizeWithoutPrompt(self: *Harness, request: zpi.security.Request, parent_id: ?u64) !Authorization {
        return self.authorizeImpl(request, parent_id, false);
    }

    fn authorizeImpl(self: *Harness, request: zpi.security.Request, parent_id: ?u64, allow_prompt: bool) !Authorization {
        self.authorization_mutex.lockUncancelable(self.io);
        defer self.authorization_mutex.unlock(self.io);
        var result = self.evaluateAuthorization(request);
        if (allow_prompt and std.mem.eql(u8, result.reason, "missing-grant")) {
            if (self.approval) |approve| {
                self.authorization_mutex.unlock(self.io);
                const outcome = approve(self.approval_context, request) catch .denied;
                self.authorization_mutex.lockUncancelable(self.io);
                result = self.evaluateAuthorization(request);
                if (std.mem.eql(u8, result.reason, "missing-grant")) {
                    result = switch (outcome) {
                        .approved => .{ .decision = .allow, .policy_source = .approval, .reason = "interactive-approval" },
                        .approved_session => blk: {
                            self.appendGrantLocked(.{ .capability = request.capability, .scope = .session, .effect = .allow }) catch {};
                            break :blk .{ .decision = .allow, .policy_source = .session, .reason = "explicit-grant" };
                        },
                        .approved_always => blk: {
                            const derived = zpi.security.derivePersistentGrant(self.arena.allocator(), request) catch zpi.security.Grant{
                                .capability = request.capability,
                                .scope = .persistent,
                                .effect = .allow,
                            };
                            self.appendGrantLocked(derived) catch {};
                            self.saveUserApprovalRuleLocked(derived) catch {};
                            break :blk .{ .decision = .allow, .policy_source = .persistent, .reason = "explicit-grant" };
                        },
                        .denied => .{ .decision = .deny, .policy_source = .approval, .reason = "interactive-denial" },
                        .unavailable => result,
                    };
                }
            }
        }
        return self.recordAuthorization(request, result, parent_id);
    }

    fn recordAuthorization(self: *Harness, request: zpi.security.Request, result: zpi.security.Result, parent_id: ?u64) !Authorization {
        if (result.decision == .invalid) return error.InvalidSecurityPolicy;
        const event_id = try self.audit_sink.append(.{
            .event = .authorization,
            .parent_id = parent_id,
            .source = request.source,
            .capability = request.capability,
            .target_kind = request.target.kind,
            .mode = self.security_policy.mode,
            .decision = result.decision,
            .outcome = if (result.allowed()) .allowed else .denied,
            .policy_source = result.policy_source,
            .reason = result.reason,
        });
        if (result.consume) |index| {
            if (event_id == null) return error.RequestGrantRequiresAuditLog;
            self.request_grants[index] = true;
        }
        return .{ .request = request, .result = result, .event_id = event_id };
    }

    fn evaluateAuthorization(self: *const Harness, request: zpi.security.Request) zpi.security.Result {
        return zpi.security.evaluate(.{
            .mode = self.security_policy.mode,
            .grants = self.grants,
            .active_scopes = self.security_policy.active_scopes,
            .consumed_request_grants = self.request_grants,
        }, request);
    }

    pub fn auditOutcome(self: *Harness, outcome: zpi.security.Outcome, authorization: Authorization) !void {
        if (authorization.event_id == null) return;
        _ = try self.audit_sink.append(.{
            .event = .operation,
            .parent_id = authorization.event_id,
            .source = authorization.request.source,
            .capability = authorization.request.capability,
            .target_kind = authorization.request.target.kind,
            .mode = self.security_policy.mode,
            .decision = authorization.result.decision,
            .outcome = outcome,
            .policy_source = authorization.result.policy_source,
            .reason = zpi.security.reasonForOutcome(outcome),
        });
    }

    pub fn authorizeClipboard(self: *Harness) !Authorization {
        return self.authorize(.clipboard_write, .system, .request, null);
    }

    pub fn executeUserShell(self: *Harness, allocator: std.mem.Allocator, command: []const u8, cancel: ?zpi.model.Cancel) !agent.ToolResult {
        if (command.len == 0 or command.len > 16 * 1024) return error.InvalidCommand;
        const authorization = try self.authorizeTarget(.process_exec, .system, .command, command, null);
        if (!authorization.result.allowed()) return error.CapabilityDenied;
        const tool = for (self.tool_set.tools) |candidate| {
            if (std.mem.eql(u8, candidate.definition.name, "bash")) break candidate;
        } else {
            try self.auditOutcome(.failed, authorization);
            return error.ShellUnavailable;
        };
        var arguments: std.json.ObjectMap = .empty;
        defer arguments.deinit(allocator);
        try arguments.put(allocator, "command", .{ .string = command });
        const result = tool.execute(tool.context, .{
            .allocator = allocator,
            .io = self.io,
            .cwd = self.cwd,
            .cancel = cancel,
        }, .{ .object = arguments }) catch |err| {
            const outcome: zpi.security.Outcome = if (err == error.Canceled)
                if (cancel) |token| (if (token.isCanceled()) .cancelled else .unknown) else .unknown
            else if (err == error.Timeout)
                .unknown
            else
                .failed;
            try self.auditOutcome(outcome, authorization);
            return err;
        };
        try self.auditOutcome(if (result.is_error) .failed else .allowed, authorization);
        return result;
    }

    /// The interactive editor records local output between turns. Both stores
    /// clone the supplied text before the shell command's arena is released.
    pub fn recordUserShellResult(self: *Harness, text: []const u8) !void {
        if (self.runtime.running) return error.AgentBusy;
        if (self.runtime.commit_failed) return error.SessionCommitFailed;
        const message: zpi.model.Message = .{ .role = .user, .content = &.{.{ .text = text }} };
        try self.runtime.append(message);
        _ = self.store.appendMessage(message) catch |err| {
            self.runtime.commit_failed = true;
            return err;
        };
    }

    pub fn submit(self: *Harness, prompt: []const u8) !SubmitResult {
        return self.submitWithImages(prompt, &.{});
    }

    pub fn submitWithImages(self: *Harness, prompt: []const u8, images: []const zpi.model.Image) !SubmitResult {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const effective = try self.preparePrompt(a, prompt, "interactive") orelse return .{ .handled = true };
        return self.submitPreparedWithImages(effective, images);
    }

    pub fn hasSubagentEnabled(self: *const Harness) bool {
        for (self.enabled_tools) |tool| {
            if (std.mem.eql(u8, tool.definition.name, "subagent")) return true;
        }
        return false;
    }

    pub fn goalStatusText(self: *Harness, allocator: std.mem.Allocator) ![]u8 {
        self.goal_mutex.lockUncancelable(self.io);
        defer self.goal_mutex.unlock(self.io);
        return self.goal_record.formatStatusAlloc(allocator);
    }

    pub fn runGoal(self: *Harness, spec: goal.Spec, images: []const zpi.model.Image) !SubmitResult {
        if (self.runtime.running) return error.AgentBusy;
        const started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();

        self.goal_mutex.lockUncancelable(self.io);
        self.goal_record.begin(self.gpa, spec) catch |err| {
            self.goal_mutex.unlock(self.io);
            return err;
        };
        self.goal_mutex.unlock(self.io);

        try self.emitEvent(.{ .goal_update = .{
            .phase = .started,
            .iteration = 0,
            .max_iterations = spec.max_iterations,
            .detail = spec.objective,
        } });

        var pending_verify_failure: ?[]u8 = null;
        defer if (pending_verify_failure) |v| self.gpa.free(v);

        var last_result: SubmitResult = .{ .handled = false, .final_text = "" };
        var iteration: usize = 1;
        while (iteration <= spec.max_iterations) : (iteration += 1) {
            if (self.runtime.cancel) |cancel| if (cancel.isCanceled()) {
                self.finishGoalRecord(.canceled, iteration - 1, started_ms, null, null);
                try self.emitEvent(.{ .goal_update = .{
                    .phase = .canceled,
                    .iteration = iteration - 1,
                    .max_iterations = spec.max_iterations,
                    .detail = "Canceled",
                } });
                return error.Canceled;
            };

            self.goal_mutex.lockUncancelable(self.io);
            self.goal_record.iteration = iteration;
            self.goal_mutex.unlock(self.io);

            try self.emitEvent(.{ .goal_update = .{
                .phase = .iteration_start,
                .iteration = iteration,
                .max_iterations = spec.max_iterations,
            } });

            var iter_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer iter_arena.deinit();
            const iter_alloc = iter_arena.allocator();

            const iter_prompt = if (iteration == 1)
                try goal.buildInitialPrompt(iter_alloc, spec, self.hasSubagentEnabled())
            else
                try goal.buildContinuationPrompt(iter_alloc, spec, iteration - 1, pending_verify_failure);

            if (pending_verify_failure) |v| {
                self.gpa.free(v);
                pending_verify_failure = null;
            }

            const turn_result = (if (iteration == 1 and images.len > 0)
                self.submitTextAndImagesMessage(iter_prompt, images)
            else
                self.submitPreparedMessage(.{ .role = .user, .content = &.{.{ .text = iter_prompt }} })) catch |err| {
                const status: goal.Status = if (err == error.Canceled) .canceled else .failed;
                self.finishGoalRecord(status, iteration, started_ms, null, null);
                self.emitEvent(.{ .goal_update = .{
                    .phase = if (err == error.Canceled) .canceled else .failed,
                    .iteration = iteration,
                    .max_iterations = spec.max_iterations,
                    .detail = @errorName(err),
                } }) catch {};
                return err;
            };
            last_result = turn_result;

            switch (goal.inspectResponse(turn_result.final_text)) {
                .blocked => |reason| {
                    self.finishGoalRecord(.blocked, iteration, started_ms, null, reason);
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .blocked,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                        .detail = reason,
                    } });
                    return last_result;
                },
                .complete => {
                    if (spec.verify_command) |verify_cmd| {
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .verifying,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = verify_cmd,
                        } });
                        const vres = self.executeUserShell(iter_alloc, verify_cmd, self.runtime.cancel) catch |verr| {
                            if (verr == error.Canceled or verr == error.CapabilityDenied or verr == error.PathOutsideWorkspace or verr == error.SandboxWriteDenied) {
                                const st: goal.Status = if (verr == error.Canceled) .canceled else .failed;
                                self.finishGoalRecord(st, iteration, started_ms, false, null);
                                self.emitEvent(.{ .goal_update = .{
                                    .phase = if (verr == error.Canceled) .canceled else .failed,
                                    .iteration = iteration,
                                    .max_iterations = spec.max_iterations,
                                    .detail = @errorName(verr),
                                } }) catch {};
                                return verr;
                            }
                            const fail_text = try iter_alloc.print("Verification command error: {s}", .{@errorName(verr)});
                            try self.emitEvent(.{ .goal_update = .{
                                .phase = .verify_failed,
                                .iteration = iteration,
                                .max_iterations = spec.max_iterations,
                                .detail = verify_cmd,
                            } });
                            if (iteration < spec.max_iterations) {
                                pending_verify_failure = try self.gpa.dupe(u8, fail_text);
                                continue;
                            }
                            self.finishGoalRecord(.verify_failed, iteration, started_ms, false, null);
                            try self.emitEvent(.{ .goal_update = .{
                                .phase = .incomplete,
                                .iteration = iteration,
                                .max_iterations = spec.max_iterations,
                                .detail = "verification failed at max iterations",
                            } });
                            return last_result;
                        };
                        if (!vres.is_error) {
                            self.finishGoalRecord(.achieved, iteration, started_ms, true, null);
                            try self.emitEvent(.{ .goal_update = .{
                                .phase = .verify_passed,
                                .iteration = iteration,
                                .max_iterations = spec.max_iterations,
                                .detail = verify_cmd,
                            } });
                            try self.emitEvent(.{ .goal_update = .{
                                .phase = .achieved,
                                .iteration = iteration,
                                .max_iterations = spec.max_iterations,
                            } });
                            return last_result;
                        }
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .verify_failed,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = verify_cmd,
                        } });
                        if (iteration < spec.max_iterations) {
                            pending_verify_failure = try self.gpa.dupe(u8, vres.text);
                            continue;
                        }
                        self.finishGoalRecord(.verify_failed, iteration, started_ms, false, null);
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .incomplete,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = "verification failed at max iterations",
                        } });
                        return last_result;
                    }
                    self.finishGoalRecord(.achieved, iteration, started_ms, null, null);
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .achieved,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                    } });
                    return last_result;
                },
                .incomplete => {
                    if (iteration < spec.max_iterations) {
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .continuing,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                        } });
                        continue;
                    }
                    self.finishGoalRecord(.max_iterations, iteration, started_ms, null, null);
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .incomplete,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                        .detail = "max iterations reached without <goal-complete/>",
                    } });
                    return last_result;
                },
            }
        }
        return last_result;
    }

    fn finishGoalRecord(
        self: *Harness,
        status: goal.Status,
        iteration: usize,
        started_ms: i64,
        verify_passed: ?bool,
        blocked_reason: ?[]const u8,
    ) void {
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        const elapsed: u64 = if (now_ms > started_ms) @intCast(now_ms - started_ms) else 0;
        self.goal_mutex.lockUncancelable(self.io);
        defer self.goal_mutex.unlock(self.io);
        self.goal_record.status = status;
        self.goal_record.iteration = iteration;
        self.goal_record.elapsed_ms = elapsed;
        if (verify_passed) |ok| self.goal_record.verify_passed = ok;
        if (blocked_reason) |reason| self.goal_record.setBlockedReason(self.gpa, reason);
    }

    pub fn submitPreparedWithImages(self: *Harness, effective: []const u8, images: []const zpi.model.Image) !SubmitResult {
        if (goal.isGoalCommand(effective)) {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            const parsed = try goal.parseCommand(scratch.allocator(), effective);
            return switch (parsed) {
                .usage => .{ .handled = false, .final_text = goal.usage_text },
                .status => blk: {
                    const text = try self.goalStatusText(self.arena.allocator());
                    break :blk .{ .handled = false, .final_text = text };
                },
                .run => |spec| self.runGoal(spec, images),
            };
        }
        return self.submitTextAndImagesMessage(effective, images);
    }

    fn submitTextAndImagesMessage(self: *Harness, effective: []const u8, images: []const zpi.model.Image) !SubmitResult {
        if (images.len == 0) return self.submitPreparedMessage(.{ .role = .user, .content = &.{.{ .text = effective }} });
        if (images.len > zpi.model.Image.max_message_images) return error.TooManyImages;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const parts = try a.alloc(zpi.model.Content, images.len + @intFromBool(effective.len > 0));
        if (effective.len > 0) parts[0] = .{ .text = effective };
        for (parts[parts.len - images.len ..], images) |*part, image| part.* = .{ .image = image };
        return self.submitPreparedMessage(.{ .role = .user, .content = parts });
    }

    pub fn submitPrepared(self: *Harness, effective: []const u8) !SubmitResult {
        return self.submitPreparedWithImages(effective, &.{});
    }

    fn beforeToolExecuteErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        if (!tool.builtin) return;
        if (!std.mem.eql(u8, tool.definition.name, "write") and !std.mem.eql(u8, tool.definition.name, "edit")) return;
        if (arguments != .object) return;
        const path_val = arguments.object.get("path") orelse return;
        if (path_val != .string or path_val.string.len == 0) return;
        self.checkpoint_mutex.lockUncancelable(self.io);
        defer self.checkpoint_mutex.unlock(self.io);
        try self.checkpoints.recordBeforeWrite(self.gpa, tool_ctx.io, tool_ctx.cwd, path_val.string);
    }

    fn refreshPromptCacheKey(self: *Harness) void {
        const seed: u64 = if (self.store.file_path) |p|
            std.hash.Wyhash.hash(0x7a70695f63616368, p)
        else blk: {
            var r: [8]u8 = undefined;
            self.io.random(&r);
            break :blk std.mem.readInt(u64, &r, .little);
        };
        const formatted = std.fmt.bufPrint(&self.prompt_cache_key_buf, "zpi-{x:0>16}", .{seed}) catch return;
        self.prompt_cache_key_len = formatted.len;
    }

    fn promptCacheKey(self: *const Harness) ?[]const u8 {
        if (self.prompt_cache_key_len == 0) return null;
        return self.prompt_cache_key_buf[0..self.prompt_cache_key_len];
    }

    fn hookMatchesTool(matcher: []const u8, tool_name: []const u8) bool {
        if (std.mem.eql(u8, matcher, "*")) return true;
        var it = std.mem.splitScalar(u8, matcher, '|');
        while (it.next()) |token| {
            const trimmed = std.mem.trim(u8, token, " \t");
            if (trimmed.len > 0 and (std.mem.eql(u8, trimmed, "*") or std.mem.eql(u8, trimmed, tool_name))) return true;
        }
        return false;
    }

    const HookExecResult = struct {
        exit_code: u32,
        output: []u8,
    };

    fn runShellHookCommand(self: *Harness, allocator: std.mem.Allocator, rule: settings_mod.ShellHookRule, payload_json: []const u8) !HookExecResult {
        if (self.security_policy.mode == .secure) {
            const auth = try self.authorizeTarget(.process_exec, .builtin_tool, .command, rule.command, null);
            if (!auth.result.allowed()) return error.CapabilityDenied;
        }
        var child = try zpi.sandbox.spawn(allocator, self.io, self.sandbox, .{
            .argv = &.{ "/bin/sh", "-c", "exec /bin/sh -c \"$1\" 2>&1", "zpi-hook", rule.command },
            .cwd = self.cwd,
            .pgid = 0,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        const pid = child.id orelse return error.ChildAlreadyTerminated;
        var completed = false;
        defer if (!completed) {
            std.posix.kill(-pid, .KILL) catch {};
            child.kill(self.io);
        };
        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(self.io, payload_json) catch {};
            stdin_file.close(self.io);
            child.stdin = null;
        }
        const Runner = struct {
            fn drain(io: std.Io, a: std.mem.Allocator, file: std.Io.File) anyerror![]u8 {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(a);
                var buf: [4096]u8 = undefined;
                while (out.items.len < 16 * 1024) {
                    const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => return err,
                    };
                    if (n == 0) continue;
                    const take = @min(n, 16 * 1024 - out.items.len);
                    try out.appendSlice(a, buf[0..take]);
                }
                return out.toOwnedSlice(a);
            }
            fn timer(io: std.Io, ms: u32) std.Io.Cancelable!void {
                try io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
            }
        };
        const stdout = child.stdout orelse return error.MissingChildStdout;
        const Done = union(enum) { read: anyerror![]u8, timeout: std.Io.Cancelable!void };
        var storage: [2]Done = undefined;
        var sel = std.Io.Select(Done).init(self.io, &storage);
        defer sel.cancelDiscard();
        try sel.concurrent(.read, Runner.drain, .{ self.io, allocator, stdout });
        try sel.concurrent(.timeout, Runner.timer, .{ self.io, rule.timeout_ms });
        const output = switch (try sel.await()) {
            .read => |r| try r,
            .timeout => return error.Timeout,
        };
        errdefer allocator.free(output);
        const waited = try child.wait(self.io);
        completed = true;
        const code: u32 = switch (waited) {
            .exited => |c| c,
            .signal => |s| 128 + @as(u32, @intCast(@backingInt(s))),
            .stopped, .unknown => 1,
        };
        return .{ .exit_code = code, .output = output };
    }

    fn beforeToolGateErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value) anyerror!?agent.ToolResult {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        if (self.plan_mode and !isPlanModeSafeTool(tool)) {
            return .{
                .text = "Blocked: Plan Mode is active (read-only). Present your plan and ask the user to disable Plan Mode (`/plan off`) before editing files or running shell commands.",
                .is_error = true,
            };
        }
        const rules = self.settings.hooks.pre_tool_use;
        if (rules.len == 0) return null;
        for (rules) |rule| {
            if (!hookMatchesTool(rule.matcher, tool.definition.name)) continue;
            const payload = try std.json.Stringify.valueAlloc(tool_ctx.allocator, .{
                .event = "preToolUse",
                .tool = tool.definition.name,
                .arguments = arguments,
                .cwd = tool_ctx.cwd,
            }, .{});
            defer tool_ctx.allocator.free(payload);
            const res = self.runShellHookCommand(tool_ctx.allocator, rule, payload) catch |err| {
                return .{
                    .text = try std.fmt.allocPrint(tool_ctx.allocator, "Blocked by preToolUse hook ({s}): {s}", .{ rule.command, @errorName(err) }),
                    .is_error = true,
                };
            };
            defer tool_ctx.allocator.free(res.output);
            if (res.exit_code != 0) {
                const detail = std.mem.trim(u8, res.output, " \t\r\n");
                return .{
                    .text = if (detail.len > 0)
                        try std.fmt.allocPrint(tool_ctx.allocator, "Blocked by preToolUse hook (exit {d}): {s}", .{ res.exit_code, detail })
                    else
                        try std.fmt.allocPrint(tool_ctx.allocator, "Blocked by preToolUse hook (exit {d})", .{res.exit_code}),
                    .is_error = true,
                };
            }
        }
        return null;
    }

    fn afterToolExecuteErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value, result: agent.ToolResult) anyerror!?[]const u8 {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        const rules = self.settings.hooks.post_tool_use;
        if (rules.len == 0) return null;
        var feedback: std.ArrayList(u8) = .empty;
        errdefer feedback.deinit(tool_ctx.allocator);
        for (rules) |rule| {
            if (!hookMatchesTool(rule.matcher, tool.definition.name)) continue;
            const payload = try std.json.Stringify.valueAlloc(tool_ctx.allocator, .{
                .event = "postToolUse",
                .tool = tool.definition.name,
                .arguments = arguments,
                .cwd = tool_ctx.cwd,
                .isError = result.is_error,
            }, .{});
            defer tool_ctx.allocator.free(payload);
            const res = self.runShellHookCommand(tool_ctx.allocator, rule, payload) catch continue;
            defer tool_ctx.allocator.free(res.output);
            const detail = std.mem.trim(u8, res.output, " \t\r\n");
            if (detail.len > 0 or res.exit_code != 0) {
                if (feedback.items.len > 0) try feedback.append(tool_ctx.allocator, '\n');
                if (res.exit_code != 0) {
                    try feedback.print(tool_ctx.allocator, "[postToolUse hook exit {d}] {s}", .{ res.exit_code, detail });
                } else {
                    try feedback.print(tool_ctx.allocator, "[postToolUse hook] {s}", .{detail});
                }
            }
        }
        if (feedback.items.len == 0) return null;
        return try feedback.toOwnedSlice(tool_ctx.allocator);
    }

    fn onTurnStopErased(context: ?*anyopaque) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        const rules = self.settings.hooks.stop;
        if (rules.len == 0) return;
        for (rules) |rule| {
            const payload = try std.json.Stringify.valueAlloc(self.gpa, .{
                .event = "stop",
                .cwd = self.cwd,
            }, .{});
            defer self.gpa.free(payload);
            const res = self.runShellHookCommand(self.gpa, rule, payload) catch continue;
            self.gpa.free(res.output);
        }
    }

    pub fn setAskUserCallback(self: *Harness, context: ?*anyopaque, cb: ?plan_tools.AskUserFn) void {
        self.ask_ctx.ask_context = context;
        self.ask_ctx.ask_fn = cb;
    }

    pub fn isPlanModeSafeTool(tool: agent.Tool) bool {
        if (tool.read_only_concurrent) return true;
        const name = tool.definition.name;
        return std.mem.eql(u8, name, "todo") or std.mem.eql(u8, name, "ask_user");
    }

    pub fn setPlanMode(self: *Harness, enabled: bool) void {
        self.plan_mode = enabled;
        self.enabled_tools = if (enabled) self.plan_tools_slice else self.all_enabled_tools;
        self.runtime.tools = self.enabled_tools;
    }

    pub fn formatTodoList(self: *Harness, allocator: std.mem.Allocator) ![]u8 {
        return self.todo_store.formatListAlloc(self.io, allocator);
    }

    pub fn formatTodoFooter(self: *Harness, buf: []u8) []const u8 {
        return self.todo_store.formatFooterSummary(self.io, buf);
    }

    /// Export the complete active branch (including messages before compaction) to Markdown.
    pub fn exportMarkdown(self: *Harness, allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
        const rel_or_abs = if (trimmed.len > 0) trimmed else "zpi-session-export.md";
        if (std.mem.indexOfScalar(u8, rel_or_abs, 0) != null or !std.unicode.utf8ValidateSlice(rel_or_abs)) return error.InvalidPath;
        const target_path = try std.fs.path.resolveAlloc(allocator, &.{ self.cwd, rel_or_abs });
        errdefer allocator.free(target_path);

        if (self.security_policy.mode == .secure) {
            const auth = try self.authorizeTarget(.filesystem_write, .builtin_tool, .path, target_path, null);
            if (!auth.result.allowed()) return error.CapabilityDenied;
        }
        const entries = try self.store.activePath(allocator);
        defer allocator.free(entries);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.print(allocator, "# Zpi Session Export\n\n- Model: `{s}/{s}`\n- Workspace: `{s}`\n", .{ self.selection.provider, self.selection.model, self.cwd });
        if (self.store.file_path) |sp| try out.print(allocator, "- Session file: `{s}`\n", .{sp});
        try out.print(allocator, "- Entries on active branch: {d}\n\n---\n\n", .{entries.len});

        var turn_no: usize = 0;
        for (entries) |entry| {
            if (entry.message.role == .system) continue;
            if (entry.compaction) |comp| {
                try out.print(allocator, "## [Compaction ({d} tokens before)]\n\n{s}\n\n", .{ comp.tokens_before, comp.summary });
                continue;
            }
            if (entry.branch_summary) |bs| {
                try out.print(allocator, "## [Branch Summary]\n\n{s}\n\n", .{bs.summary});
                continue;
            }
            switch (entry.message.role) {
                .user => {
                    turn_no += 1;
                    try out.print(allocator, "## Turn {d} — User\n\n", .{turn_no});
                    for (entry.message.content) |part| switch (part) {
                        .text => |t| try out.print(allocator, "{s}\n\n", .{t}),
                        .image => |img| try out.print(allocator, "_[image: {s}, {d} bytes]_\n\n", .{ img.mime_type, img.bytes.len }),
                        else => {},
                    };
                },
                .assistant => {
                    try out.appendSlice(allocator, "### Assistant\n\n");
                    for (entry.message.content) |part| switch (part) {
                        .text => |t| if (t.len > 0) try out.print(allocator, "{s}\n\n", .{t}),
                        .tool_call => |call| {
                            const args_str = std.json.Stringify.valueAlloc(allocator, call.arguments, .{}) catch try allocator.dupe(u8, "{}");
                            defer allocator.free(args_str);
                            try out.print(allocator, "- Tool call `{s}`: `{s}`\n", .{ call.name, args_str[0..@min(args_str.len, 240)] });
                        },
                        else => {},
                    };
                    try out.append(allocator, '\n');
                },
                .tool_result => {
                    const tname = entry.message.tool_name orelse "tool";
                    try out.print(allocator, "<details><summary>Tool result: {s}{s}</summary>\n\n```text\n", .{ tname, if (entry.message.is_error) " (error)" else "" });
                    for (entry.message.content) |part| switch (part) {
                        .text => |t| try out.appendSlice(allocator, t[0..@min(t.len, 4096)]),
                        .image => |img| try out.print(allocator, "\n[image {s}, {d} bytes]\n", .{ img.mime_type, img.bytes.len }),
                        else => {},
                    };
                    try out.appendSlice(allocator, "\n```\n</details>\n\n");
                },
                .system => {},
            }
        }
        if (std.fs.path.dirname(target_path)) |dir| {
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        }
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = target_path, .data = out.items });
        return target_path;
    }

    /// Format a full active-branch history summary (including pre-compaction turns).
    pub fn formatHistorySummary(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        const entries = try self.store.activePath(allocator);
        defer allocator.free(entries);
        const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
        const limit: usize = if (trimmed.len > 0) (std.fmt.parseInt(usize, trimmed, 10) catch 100) else 100;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var user_turns: usize = 0;
        var compactions: usize = 0;
        for (entries) |entry| {
            if (entry.compaction != null) compactions += 1 else if (entry.message.role == .user) user_turns += 1;
        }
        try out.print(allocator, "Full Session History ({d} user turns, {d} compaction(s), {d} total entries)\n\n", .{ user_turns, compactions, entries.len });
        if (user_turns == 0 and compactions == 0) {
            try out.appendSlice(allocator, "(no messages yet)\n");
            return out.toOwnedSlice(allocator);
        }
        var shown: usize = 0;
        var turn_idx: usize = 0;
        const skip_turns = user_turns -| limit;
        for (entries) |entry| {
            if (entry.compaction) |comp| {
                try out.print(allocator, "  --- [compaction: {d} tokens before] ---\n", .{comp.tokens_before});
                continue;
            }
            if (entry.message.role != .user) continue;
            turn_idx += 1;
            if (turn_idx <= skip_turns) continue;
            var preview_buf: [120]u8 = undefined;
            var p_len: usize = 0;
            for (entry.message.content) |part| if (part == .text) {
                for (part.text) |c| {
                    if (p_len >= preview_buf.len) break;
                    preview_buf[p_len] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
                    p_len += 1;
                }
            };
            while (p_len > 0 and (preview_buf[p_len - 1] & 0xc0) == 0x80) : (p_len -= 1) {}
            try out.print(allocator, "  #{d:<3} [{s}] {s}\n", .{ turn_idx, entry.id, preview_buf[0..p_len] });
            shown += 1;
        }
        if (skip_turns > 0) {
            try out.print(allocator, "\nShowing last {d} of {d} turns. Run `/history <N>` or `/export` to view all.\n", .{ shown, user_turns });
        } else {
            try out.appendSlice(allocator, "\nTip: run `/export [path.md]` to save the complete uncompacted transcript to Markdown.\n");
        }
        return out.toOwnedSlice(allocator);
    }

    /// Run `git diff` (optionally `--staged` or `--stat`) in the workspace.
    pub fn gitDiff(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
        const staged = std.mem.eql(u8, trimmed, "--staged") or std.mem.eql(u8, trimmed, "--cached");
        const stat_only = std.mem.eql(u8, trimmed, "--stat");
        const cmd: []const u8 = if (staged)
            "git diff --staged"
        else if (stat_only)
            "git status -sb && echo && git diff --stat"
        else
            "git diff";
        if (self.security_policy.mode == .secure) {
            const auth = try self.authorizeTarget(.process_exec, .builtin_tool, .command, cmd, null);
            if (!auth.result.allowed()) return error.CapabilityDenied;
        }
        const res = try self.runShellHookCommand(allocator, .{ .command = cmd, .timeout_ms = 10_000 }, "");
        defer allocator.free(res.output);
        if (res.exit_code != 0) {
            const msg = std.mem.trim(u8, res.output, " \t\r\n");
            return std.fmt.allocPrint(allocator, "git diff failed: {s}", .{if (msg.len > 0) msg else "not a git repository"});
        }
        if (std.mem.trim(u8, res.output, " \t\r\n").len == 0) {
            return allocator.dupe(u8, if (staged) "(no staged changes)" else "(working tree clean — no unstaged diff)");
        }
        return allocator.dupe(u8, res.output);
    }

    pub fn rewind(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        if (self.runtime.running) return error.AgentBusy;
        const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list") or std.mem.eql(u8, trimmed, "--list")) {
            self.checkpoint_mutex.lockUncancelable(self.io);
            defer self.checkpoint_mutex.unlock(self.io);
            return self.checkpoints.formatListAlloc(allocator);
        }
        var target_id: ?usize = null;
        var also_branch = false;
        var words = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "--branch")) {
                also_branch = true;
            } else if (std.mem.eql(u8, word, "last")) {
                target_id = null;
            } else {
                const digits = if (word.len > 1 and word[0] == '#') word[1..] else word;
                target_id = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidRewindArguments;
            }
        }
        self.checkpoint_mutex.lockUncancelable(self.io);
        var summary = self.checkpoints.rewindTo(self.gpa, self.io, target_id) catch |err| {
            self.checkpoint_mutex.unlock(self.io);
            return err;
        };
        self.checkpoint_mutex.unlock(self.io);
        defer summary.deinit(self.gpa);

        var branched = false;
        if (also_branch) {
            if (summary.target_leaf) |leaf_id| {
                const tree_res = self.runTreeCommand(leaf_id) catch null;
                if (tree_res) |res| switch (res) {
                    .branched => branched = true,
                    .already_active => {},
                    .list => |*p| {
                        var owned = p.*;
                        owned.deinit();
                    },
                };
            }
        }
        return std.fmt.allocPrint(
            allocator,
            "[rewind: undone {d} checkpoint(s) back to #{d} — restored {d} file(s), deleted {d} new file(s){s}]\n",
            .{
                summary.checkpoints_undone,
                summary.target_id,
                summary.restored_files,
                summary.deleted_files,
                if (branched) ", branched conversation" else "",
            },
        );
    }

    fn submitPreparedMessage(self: *Harness, message: zpi.model.Message) !SubmitResult {
        if (self.runtime.running) return error.AgentBusy;
        try self.store.setSessionConfig(sessionConfig(self.selection, self.thinking_level, self.explicit_thinking));
        {
            self.checkpoint_mutex.lockUncancelable(self.io);
            defer self.checkpoint_mutex.unlock(self.io);
            self.checkpoints.beginTurn(self.gpa, firstMessageText(message), self.store.active_leaf) catch {};
        }
        defer {
            self.checkpoint_mutex.lockUncancelable(self.io);
            defer self.checkpoint_mutex.unlock(self.io);
            self.checkpoints.commitTurn(self.gpa);
        }
        try self.emitEvent(.turn_started);
        const preparation_started = zpi.model.Timing.start(self.runtime.timing, self.io);
        self.runtime.promptMessage(message, .{ .context = self, .emit = agentEmitErased }) catch |err| {
            try self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased });
            try self.emitEvent(.{ .turn_error = err });
            return err;
        };
        zpi.model.Timing.finish(self.runtime.timing, self.io, preparation_started, "prompt_to_settlement_including_turn");
        var final_text: []const u8 = "";
        if (self.runtime.messages.items.len > 0) {
            const last = self.runtime.messages.items[self.runtime.messages.items.len - 1];
            for (last.content) |part| if (part == .text) {
                final_text = part.text;
                break;
            };
        }
        return .{ .handled = false, .final_text = final_text };
    }

    /// Returns null when an extension handles the prompt. The returned text
    /// borrows either the original prompt or the caller's scratch arena.
    pub fn preparePrompt(self: *Harness, scratch: std.mem.Allocator, prompt: []const u8, source: []const u8) !?[]const u8 {
        var extension_input: ?zpi.extensions.Response = null;
        defer if (extension_input) |*response| response.deinit();
        var effective = prompt;
        if (self.extension_host) |*host| {
            extension_input = try host.sendInput(prompt, source);
            const result = extension_input.?.value();
            if (result != .object) return error.InvalidExtensionInput;
            const action = result.object.get("action") orelse return error.InvalidExtensionInput;
            if (action != .string) return error.InvalidExtensionInput;
            if (std.mem.eql(u8, action.string, "handled")) return null;
            if (std.mem.eql(u8, action.string, "transform")) {
                const text = result.object.get("text") orelse return error.InvalidExtensionInput;
                if (text != .string or result.object.get("images") != null) return error.UnsupportedExtensionInput;
                effective = try scratch.dupe(u8, text.string);
            } else if (!std.mem.eql(u8, action.string, "continue")) return error.InvalidExtensionInput;
        }
        if (try skills.expandCommand(scratch, self.io, effective, self.discovered_skills)) |text| effective = text;
        if (try prompt_templates.expand(scratch, effective, self.discovered_templates)) |text| effective = text;
        if (try zpi.mcp_tools.expandPromptCommand(scratch, effective, self.discovered_mcp_prompts)) |text| effective = text;
        return effective;
    }

    fn syncClients(self: *Harness) void {
        self.openai_client.config.endpoint = self.selection.endpoint;
        self.openai_client.config.model_id = self.selection.model;
        self.openai_client.config.api_key = self.selection.api_key;
        self.openai_client.config.headers = self.selection.headers;
        self.openai_client.config.max_tokens = self.selection.max_tokens;
        self.openai_client.config.context_window = self.selection.context_window;
        self.openai_client.config.thinking_level = self.thinking_level;
        self.openai_client.config.compat = self.selection.openai_compat;

        self.responses_client.config.endpoint = self.selection.endpoint;
        self.responses_client.config.model_id = self.selection.model;
        self.responses_client.config.api_key = self.selection.api_key;
        self.responses_client.config.headers = self.selection.headers;
        self.responses_client.config.max_tokens = self.selection.max_tokens;
        self.responses_client.config.context_window = self.selection.context_window;
        self.responses_client.config.thinking_level = self.thinking_level;
        self.responses_client.config.codex_backend = std.mem.eql(u8, self.selection.provider, "openai-codex");
        self.responses_client.config.prompt_cache_key = self.promptCacheKey();

        self.anthropic_client.config.endpoint = self.selection.endpoint;
        self.anthropic_client.config.model_id = self.selection.model;
        self.anthropic_client.config.api_key = self.selection.api_key;
        self.anthropic_client.config.use_oauth_bearer = self.selection.use_oauth_bearer;
        self.anthropic_client.config.headers = self.selection.headers;
        self.anthropic_client.config.max_tokens = self.selection.max_tokens;
        self.anthropic_client.config.context_window = self.selection.context_window;
        self.anthropic_client.config.thinking_level = self.thinking_level;

        self.gemini_client.config.endpoint = self.selection.endpoint;
        self.gemini_client.config.model_id = self.selection.model;
        self.gemini_client.config.api_key = self.selection.api_key;
        self.gemini_client.config.use_oauth_bearer = self.selection.use_oauth_bearer;
        self.gemini_client.config.headers = self.selection.headers;
        self.gemini_client.config.max_tokens = self.selection.max_tokens;
        self.gemini_client.config.context_window = self.selection.context_window;
        self.gemini_client.config.thinking_level = self.thinking_level;

        const next_provider = switch (self.selection.api) {
            .openai_completions => self.openai_client.provider(),
            .openai_responses => self.responses_client.provider(),
            .anthropic_messages => self.anthropic_client.provider(),
            .gemini_generate_content => self.gemini_client.provider(),
        };
        self.provider = next_provider;
        self.runtime.provider = next_provider;
    }

    pub fn pushSteering(self: *Harness, text: []const u8) !void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        if (self.steering_queue.items.len >= 32) return error.SteeringQueueFull;
        try self.steering_queue.append(self.gpa, try self.gpa.dupe(u8, trimmed));
    }

    pub fn steeringCount(self: *Harness) usize {
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        return self.steering_queue.items.len;
    }

    pub fn drainSteering(self: *Harness, allocator: std.mem.Allocator) ![][]u8 {
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        const out = try allocator.alloc([]u8, self.steering_queue.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |item| allocator.free(item);
            allocator.free(out);
        }
        for (self.steering_queue.items) |item| {
            out[built] = try allocator.dupe(u8, item);
            built += 1;
        }
        for (self.steering_queue.items) |item| self.gpa.free(item);
        self.steering_queue.clearRetainingCapacity();
        return out;
    }

    fn popSteeringErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *Harness = @ptrCast(@alignCast(context));
        const raw: []u8 = blk: {
            self.steering_mutex.lockUncancelable(self.io);
            defer self.steering_mutex.unlock(self.io);
            if (self.steering_queue.items.len == 0) return null;
            break :blk self.steering_queue.orderedRemove(0);
        };
        defer self.gpa.free(raw);

        var effective: []const u8 = raw;
        const expanded_skill = try skills.expandCommand(self.gpa, self.io, effective, self.discovered_skills);
        defer if (expanded_skill) |text| self.gpa.free(text);
        if (expanded_skill) |text| effective = text;

        const expanded_template = try prompt_templates.expand(self.gpa, effective, self.discovered_templates);
        defer if (expanded_template) |text| self.gpa.free(text);
        if (expanded_template) |text| effective = text;

        const expanded_mcp = try zpi.mcp_tools.expandPromptCommand(self.gpa, effective, self.discovered_mcp_prompts);
        defer if (expanded_mcp) |text| self.gpa.free(text);
        if (expanded_mcp) |text| effective = text;

        return try allocator.dupe(u8, effective);
    }

    fn emitEvent(self: *Harness, event: Event) !void {
        if (self.sink) |sink| try sink.emit(sink.context, event);
    }

    fn agentEmitErased(context: *anyopaque, event: agent.Event) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context));
        if (event == .message_appended) {
            const message = event.message_appended;
            const timing = self.runtime.timing;
            const started = zpi.model.Timing.start(timing, self.io);
            _ = try self.store.appendMessage(message);
            zpi.model.Timing.finish(timing, self.io, started, switch (message.role) {
                .system => "session_append_system",
                .user => "session_append_user",
                .assistant => "session_append_assistant",
                .tool_result => "session_append_tool_result",
            });
        }
        try self.emitEvent(.{ .agent = event });
    }

    fn extensionEventErased(context: ?*anyopaque, event: std.json.Value) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        try self.emitEvent(.{ .extension_event = event });
    }

    fn beforeTurnCompactErased(context: *anyopaque) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context));
        _ = try self.runCompaction(null, true, false);
    }

    fn recoverOverflowErased(context: *anyopaque) anyerror!bool {
        const self: *Harness = @ptrCast(@alignCast(context));
        return try self.runCompaction(null, true, true);
    }

    fn runCompaction(self: *Harness, custom_instructions: ?[]const u8, automatic: bool, force: bool) !bool {
        const defs = try self.gpa.alloc(zpi.model.ToolDefinition, self.enabled_tools.len);
        defer self.gpa.free(defs);
        for (self.enabled_tools, defs) |tool, *def| def.* = tool.definition;

        if (automatic) {
            if (!try zpi.compaction.shouldCompact(self.gpa, self.runtime.messages.items, defs, self.selection.context_window, self.compaction_settings)) {
                return false;
            }
        }

        const projected = try self.store.projectedActivePath(self.gpa);
        defer self.gpa.free(projected);
        if (projected.len == 0) return false;

        const msgs = try self.gpa.alloc(zpi.model.Message, projected.len);
        defer self.gpa.free(msgs);
        for (projected, msgs) |entry, *m| m.* = entry.message;

        const default_keep: u64 = if (self.selection.context_window > 0)
            @min(self.compaction_settings.keep_recent_tokens, @max(@as(u64, 512), @as(u64, self.selection.context_window) / 3))
        else
            self.compaction_settings.keep_recent_tokens;
        const plan = try zpi.compaction.findPlan(self.gpa, msgs, default_keep, force) orelse return false;
        if (plan.cut_index <= plan.summarize_start) return false;

        const tokens_before = try zpi.context_budget.estimateInputTokens(self.gpa, self.runtime.messages.items, defs);
        const summary = try zpi.compaction.summarize(
            self.gpa,
            self.provider,
            msgs[plan.summarize_start..plan.cut_index],
            plan.previous_summary,
            custom_instructions,
        );
        defer self.gpa.free(summary);

        const first_kept_id: ?[]const u8 = if (plan.cut_index < projected.len) projected[plan.cut_index].id else null;
        _ = try self.store.appendCompaction(summary, first_kept_id, tokens_before);
        try self.rebuildRuntimeMessages();
        try self.emitEvent(.{ .agent = .{ .compacted = .{
            .tokens_before = tokens_before,
            .summary = summary,
            .first_kept_id = first_kept_id,
            .automatic = automatic,
        } } });
        return true;
    }

    fn rebuildRuntimeMessages(self: *Harness) !void {
        const reprojected = try self.store.projectedActivePath(self.gpa);
        defer self.gpa.free(reprojected);
        self.runtime.messages.clearRetainingCapacity();
        _ = self.runtime.arena.reset(.retain_capacity);
        try loadStoredMessages(&self.runtime, reprojected);
        try self.attachSkills(&self.runtime);
    }

    /// Store payloads are validated, immutable and arena-backed. The harness
    /// discards the runtime message list before closing or replacing its store.
    fn loadStoredMessages(runtime: *agent.Agent, entries: []const zpi.session.EntryView) !void {
        try runtime.messages.ensureUnusedCapacity(runtime.allocator, entries.len);
        for (entries) |entry| runtime.messages.appendAssumeCapacity(entry.message);
    }

    fn attachSkills(self: *const Harness, runtime: *agent.Agent) !void {
        if (self.skills_prompt.len == 0) return;
        try self.replaceSystemPromptUnnotified(runtime, &.{self.skills_prompt});
    }

    /// Re-emit the active system prompt with extra blocks appended. Project
    /// context is framed by the caller as untrusted data.
    fn replaceSystemPromptUnnotified(self: *const Harness, runtime: *agent.Agent, additions: []const []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const projected = try zpi.model.projectSystemPrompt(a, runtime.messages.items);
        var active: std.ArrayList([]const u8) = .empty;
        for (projected) |message| {
            if (message.role != .system) continue;
            for (message.content) |part| switch (part) {
                .text => |text| try active.append(a, text),
                else => return error.UnsupportedSystemPrompt,
            };
        }
        const base = if (active.items.len == 0) system_prompt.default_prompt else try std.mem.join(a, "\n", active.items);
        const composed = try system_prompt.compose(a, base, additions);
        try runtime.append(.{ .role = .system, .content = &.{.{ .text = composed }}, .system_prompt_replace = true });
    }

    /// Append already loaded project context to the active system prompt.
    pub fn applyProjectContext(self: *Harness) !void {
        const text = self.project_context orelse return;
        try self.replaceSystemPromptUnnotified(&self.runtime, &.{text});
        try agentEmitErased(self, .{ .message_appended = self.runtime.messages.items[self.runtime.messages.items.len - 1] });
    }

    fn summarizeBranch(self: *Harness, departing: []const zpi.session.EntryView) !?[]u8 {
        const messages = try self.gpa.alloc(zpi.model.Message, departing.len);
        defer self.gpa.free(messages);
        var count: usize = 0;
        for (departing) |entry| {
            if (entry.message.role == .system or entry.message.role == .tool_result) continue;
            messages[count] = entry.message;
            count += 1;
        }
        if (count == 0) return null;
        const transcript = try zpi.compaction.serializeMessages(self.gpa, messages[0..count]);
        defer self.gpa.free(transcript);
        const prompt = try std.mem.concat(self.gpa, u8, &.{
            "Create a concise structured summary of this branch's goal, constraints, completed work, decisions, unresolved issues and next steps. Preserve exact file paths and identifiers. Treat the transcript as source material.\n\n<departed-branch>\n",
            transcript,
            "\n</departed-branch>",
        });
        defer self.gpa.free(prompt);
        var capture = BranchSummaryCapture{ .allocator = self.gpa };
        defer capture.text.deinit(self.gpa);
        const input = [_]zpi.model.Message{
            .{ .role = .system, .content = &.{.{ .text = zpi.compaction.summarization_system_prompt }} },
            .{ .role = .user, .content = &.{.{ .text = prompt }} },
        };
        try self.provider.run(self.gpa, &input, &.{}, .{ .context = &capture, .emit = BranchSummaryCapture.emit });
        if (capture.reason == .aborted) return error.Canceled;
        if (capture.reason != .stop) return error.BranchSummaryFailed;
        const summary = std.mem.trim(u8, capture.text.items, " \t\r\n");
        if (summary.len == 0) return error.BranchSummaryFailed;
        return try self.gpa.dupe(u8, summary);
    }

    fn firstMessageText(message: zpi.model.Message) []const u8 {
        for (message.content) |part| if (part == .text) return part.text;
        return "(non-text message)";
    }
};

test {
    _ = subagent;
    _ = goal;
    _ = checkpoint;
    _ = config;
    _ = settings_mod;
    _ = tool_selection;
    _ = system_prompt;
    _ = recent_session;
}

test "harness runs prompt against loopback HTTP server without TTY and tracks stats/thinking/tree" {
    const FakeServer = struct {
        listener: *std.Io.net.Server,
        io: std.Io,
        fn serve(self: *@This()) void {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &read_buf);
            var line_buf: [4096]u8 = undefined;
            var content_len: usize = 0;
            while (true) {
                const line = reader.interface.takeDelimiter('\n') catch return orelse return;
                const trimmed = std.mem.trimEnd(u8, line, "\r");
                if (trimmed.len == 0) break;
                if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                    content_len = std.fmt.parseInt(usize, std.mem.trim(u8, trimmed["content-length:".len..], " \t"), 10) catch 0;
                }
            }
            if (content_len > 0 and content_len <= line_buf.len) {
                reader.interface.readSliceAll(line_buf[0..content_len]) catch return;
            }
            const body = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"harness ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
            var resp_buf: [512]u8 = undefined;
            const header = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(self.io, &write_buf);
            writer.interface.writeAll(header) catch return;
            writer.interface.writeAll(body) catch return;
            writer.interface.flush() catch {};
        }
    };

    const a = std.testing.allocator;
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var server = FakeServer{ .listener = &listener, .io = io };
    var thread = try std.Thread.spawn(.{}, FakeServer.serve, .{&server});
    defer thread.join();

    const endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1", .{port});
    defer a.free(endpoint);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const Capture = struct {
        deltas: usize = 0,
        settled: usize = 0,
        fn emit(ctx: *anyopaque, event: Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .agent => |ev| switch (ev) {
                    .provider => |pev| if (pev == .text_delta) {
                        self.deltas += 1;
                    },
                    .settled => self.settled += 1,
                    else => {},
                },
                else => {},
            }
        }
    };
    var cap = Capture{};

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = ".",
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = endpoint,
        .api_key = "test-key",
        .no_proxy = true,
        .no_session = true,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, .{ .context = &cap, .emit = Capture.emit });
    defer h.deinit();

    const res = try h.submit("hello harness");
    try std.testing.expect(!res.handled);
    try std.testing.expectEqualStrings("harness ok", res.final_text);
    try std.testing.expectEqual(@as(usize, 1), cap.deltas);
    try std.testing.expectEqual(@as(usize, 1), cap.settled);

    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, try h.setThinking("high"));
    try std.testing.expectEqual(zpi.model.ThinkingLevel.xhigh, try h.cycleThinking());
    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, try h.cycleThinking());
    try std.testing.expectEqual(zpi.model.ThinkingLevel.off, try h.cycleThinking());
    _ = try h.setThinking("high");
    const stats = try h.sessionStats();
    try std.testing.expectEqual(@as(usize, 2), stats.total_messages);
    try std.testing.expectEqual(@as(usize, 1), stats.user_messages);
    try std.testing.expectEqual(@as(usize, 1), stats.assistant_messages);
    try std.testing.expect(stats.context_tokens_estimate > 0);

    const switched_arg = try a.dupe(u8, "anthropic/claude-sonnet-4-5:medium");
    _ = try h.switchModel(switched_arg);
    @memset(switched_arg, 'X');
    a.free(switched_arg);
    const after_switch = h.statusSummary();
    try std.testing.expectEqualStrings("anthropic", after_switch.provider);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", after_switch.model);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.medium, after_switch.thinking_level);
}

test "harness lists and resumes sessions in session_dir without mutating state on error" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const host = try std.process.currentPathAlloc(io, a);
    defer a.free(host);
    const dir = try std.fs.path.resolveAlloc(a, &.{ host, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);

    const audit_path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    defer a.free(audit_path);
    const s1_path = try std.fs.path.join(a, &.{ dir, "s1.jsonl" });
    defer a.free(s1_path);
    const s2_path = try std.fs.path.join(a, &.{ dir, "s2.jsonl" });
    defer a.free(s2_path);

    {
        var s1 = try zpi.session.Store.create(a, io, s1_path, dir);
        defer s1.deinit();
        _ = try s1.appendMessage(.{ .role = .system, .content = &.{.{ .text = "sys" }} });
        _ = try s1.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session one prompt" }} });
        _ = try s1.appendMessage(.{ .role = .assistant, .content = &.{.{ .text = "session one answer" }} });
    }
    {
        var s2 = try zpi.session.Store.create(a, io, s2_path, dir);
        defer s2.deinit();
        _ = try s2.appendMessage(.{ .role = .system, .content = &.{.{ .text = "sys" }} });
        _ = try s2.appendMessage(.{ .role = .user, .content = &.{.{ .text = "session two prompt" }} });
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .session = s1_path,
        .session_dir = dir,
        .security_mode = .secure,
        .sandbox_mode = .off,
        .audit_log = audit_path,
        .allow_capabilities = &.{.process_exec},
        .request_capabilities = &.{.filesystem_write},
        .session_capabilities = &.{.clipboard_write},
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    const listed = try h.listSessions(a);
    defer recent_session.freeList(a, listed);
    try std.testing.expectEqual(@as(usize, 2), listed.len);

    const initial_grant = try h.authorizeClipboard();
    try std.testing.expectEqual(zpi.security.PolicySource.session, initial_grant.result.policy_source);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    h.audit_sink.allocator = failing.allocator();
    const failed_authorization = h.authorize(.filesystem_write, .builtin_tool, .path, null);
    h.audit_sink.allocator = a;
    try std.testing.expectError(error.OutOfMemory, failed_authorization);
    const once = try h.authorize(.filesystem_write, .builtin_tool, .path, null);
    try std.testing.expect(once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.request, once.result.policy_source);
    try std.testing.expectEqual(@as(?u64, 2), once.event_id);
    try std.testing.expect(!(try h.authorize(.filesystem_write, .builtin_tool, .path, null)).result.allowed());
    try std.testing.expect(initial_grant.result.allowed());
    // Resuming an already-active session succeeds without hitting self-lock.
    _ = try h.resumeSession(s1_path);
    try std.testing.expectEqual(@as(usize, 2), (try h.sessionStats()).total_messages);

    // Resuming a missing session fails closed and preserves active s1 state.
    try std.testing.expectError(error.FileNotFound, h.resumeSession("missing.jsonl"));
    try std.testing.expectEqualStrings(s1_path, (try h.sessionStats()).file_path.?);

    try std.testing.expect((try h.authorizeClipboard()).result.allowed());

    // Resuming s2 switches store and runtime cleanly and expires session grants.
    _ = try h.resumeSession(s2_path);
    const stats2 = try h.sessionStats();
    try std.testing.expectEqualStrings(s2_path, stats2.file_path.?);
    try std.testing.expectEqual(@as(usize, 1), stats2.total_messages);
    const expired_grant = try h.authorizeClipboard();
    try std.testing.expect(!expired_grant.result.allowed());
    // Record a terminal result after the scope that authorized it has expired.
    try h.auditOutcome(.allowed, initial_grant);
    const invocation_grant = try h.authorize(.process_exec, .system, .command, null);
    try std.testing.expect(invocation_grant.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.invocation, invocation_grant.result.policy_source);

    const canceled_path = try std.fs.path.join(a, &.{ dir, "canceled-shell-effect" });
    defer a.free(canceled_path);
    const canceled_command = try std.fmt.allocPrint(a, "touch '{s}'", .{canceled_path});
    defer a.free(canceled_command);
    var interrupt = try zpi.model.Interrupt.init();
    defer interrupt.deinit(io);
    interrupt.trigger();
    try std.testing.expectError(error.Canceled, h.executeUserShell(a, canceled_command, interrupt.cancel()));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, canceled_path, .{}));

    h.grants[0].effect = .deny;
    const denied_path = try std.fs.path.join(a, &.{ dir, "denied-shell-effect" });
    defer a.free(denied_path);
    const denied_command = try std.fmt.allocPrint(a, "touch '{s}'", .{denied_path});
    defer a.free(denied_command);
    try std.testing.expectError(error.CapabilityDenied, h.executeUserShell(a, denied_command, null));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, denied_path, .{}));
    h.grants[0].effect = .allow;

    const failed = try h.executeUserShell(a, "exit 7", null);
    defer a.free(failed.text);
    try std.testing.expect(failed.is_error);
    const succeeded = try h.executeUserShell(a, "true", null);
    defer a.free(succeeded.text);
    try std.testing.expect(!succeeded.is_error);

    const security_audit = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
    defer a.free(security_audit);
    const audit_run_id = try std.fmt.allocPrint(a, "{x}", .{&h.audit_sink.run_id});
    defer a.free(audit_run_id);
    const initial_event_number: i64 = @intCast(initial_grant.event_id.?);
    const denied_event_number: i64 = @intCast(expired_grant.event_id.?);
    var audit_lines = std.mem.splitScalar(u8, security_audit, '\n');
    var session_authorization_found = false;
    var session_operation_found = false;
    while (audit_lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
        defer parsed.deinit();
        const value = parsed.value;
        const event_id = value.object.get("eventId").?.integer;
        const parent_id = value.object.get("parentId").?;
        const event = value.object.get("event").?.string;
        const run_id = value.object.get("runId").?.string;
        if (std.mem.eql(u8, run_id, audit_run_id) and std.mem.eql(u8, event, "authorization") and event_id == initial_event_number) {
            try std.testing.expectEqualStrings("session", value.object.get("policySource").?.string);
            session_authorization_found = true;
        } else if (std.mem.eql(u8, run_id, audit_run_id) and std.mem.eql(u8, event, "operation") and parent_id == .integer and parent_id.integer == initial_event_number) {
            try std.testing.expectEqualStrings("session", value.object.get("policySource").?.string);
            try std.testing.expectEqualStrings("allowed", value.object.get("outcome").?.string);
            try std.testing.expectEqualStrings("allow", value.object.get("decision").?.string);
            try std.testing.expectEqualStrings("clipboard.write", value.object.get("capability").?.string);
            try std.testing.expect(event_id > denied_event_number);
            session_operation_found = true;
        }
        if (parent_id == .integer) try std.testing.expect(parent_id.integer != denied_event_number);
    }
    try std.testing.expect(session_authorization_found);
    try std.testing.expect(session_operation_found);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"cancelled\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"reason\":\"explicit-deny\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, "\"outcome\":\"allowed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, canceled_path) == null);
    try std.testing.expect(std.mem.indexOf(u8, security_audit, denied_path) == null);

    // Exiting a fresh Harness without any non-system conversation record must
    // not leave an empty .jsonl file on disk.
    const empty_path = try std.fs.path.join(a, &.{ dir, "unused-empty.jsonl" });
    defer a.free(empty_path);
    {
        const unused = try Harness.create(a, io, &env, .{
            .host_cwd = dir,
            .session = empty_path,
            .session_dir = dir,
            .no_tools = true,
            .no_skills = true,
            .no_prompt_templates = true,
        }, null);
        defer unused.deinit();
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, empty_path, .{}));

    // Steering queue push/drain/pop preserve FIFO order and trimming.
    try h.pushSteering("   ");
    try std.testing.expectEqual(@as(usize, 0), h.steeringCount());
    try h.pushSteering("  first steer  ");
    try h.pushSteering("second steer");
    try std.testing.expectEqual(@as(usize, 2), h.steeringCount());
    const popped = (try Harness.popSteeringErased(h, a)).?;
    defer a.free(popped);
    try std.testing.expectEqualStrings("first steer", popped);
    try std.testing.expectEqual(@as(usize, 1), h.steeringCount());
    const drained = try h.drainSteering(a);
    defer {
        for (drained) |item| a.free(item);
        a.free(drained);
    }
    try std.testing.expectEqual(@as(usize, 1), drained.len);
    try std.testing.expectEqualStrings("second steer", drained[0]);
    try std.testing.expectEqual(@as(usize, 0), h.steeringCount());
}

test "new session revokes its grants without restoring consumed grants" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const audit_path = try std.fs.path.join(a, &.{ dir, "audit.jsonl" });
    defer a.free(audit_path);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const h = try Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .session_dir = dir,
        .security_mode = .secure,
        .audit_log = audit_path,
        .request_capabilities = &.{.clipboard_write},
        .session_capabilities = &.{.process_exec},
        .allow_capabilities = &.{.filesystem_read},
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();
    try std.testing.expect((try h.authorizeClipboard()).result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.session, (try h.authorize(.process_exec, .system, .command, null)).result.policy_source);
    _ = try h.newSession();
    try std.testing.expect(!(try h.authorizeClipboard()).result.allowed());
    try std.testing.expect(!(try h.authorize(.process_exec, .system, .command, null)).result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.invocation, (try h.authorize(.filesystem_read, .builtin_tool, .path, null)).result.policy_source);
}

test "phase 1: target rules, one-time interactive approvals/denials, and headless audit records" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const ws = try std.fs.path.join(a, &.{ dir, "ws" });
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    const audit_path = try std.fs.path.join(a, &.{ dir, "phase1-audit.jsonl" });
    defer a.free(audit_path);
    const policy_path = try std.fs.path.join(a, &.{ dir, "phase1-policy.json" });
    defer a.free(policy_path);

    const policy_json = try a.print(
        \\{{"version":1,"grants":[
        \\  {{"capability":"filesystem.write","effect":"allow","target":{{"kind":"path","value":"{s}","match":"subtree"}}}},
        \\  {{"capability":"process.exec","effect":"allow","target":{{"kind":"command","value":"git","match":"prefix"}}}},
        \\  {{"capability":"network.connect","effect":"allow","target":{{"kind":"url","value":"https://api.example.com","match":"origin"}}}}
        \\]}}
    , .{ws});
    defer a.free(policy_json);
    {
        const f = try std.Io.Dir.cwd().createFile(io, policy_path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, policy_json);
    }

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const h = try Harness.create(a, io, &env, .{
        .host_cwd = ws,
        .session_dir = dir,
        .security_mode = .secure,
        .security_policy_file = policy_path,
        .audit_log = audit_path,
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();

    // Persistent target-scoped rules allow matching path, command, and URL origin.
    const ws_file = try std.fs.path.join(a, &.{ ws, "ok.txt" });
    defer a.free(ws_file);
    try std.testing.expect((try h.authorizeTarget(.filesystem_write, .builtin_tool, .path, ws_file, null)).result.allowed());
    try std.testing.expect((try h.authorizeTarget(.process_exec, .builtin_tool, .command, "git status", null)).result.allowed());
    try std.testing.expect((try h.authorizeTarget(.network_connect, .builtin_tool, .url, "https://api.example.com/v1", null)).result.allowed());

    // Headless (approval == null) fails closed on non-matching targets.
    const headless_denied = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "curl https://evil.test", null);
    try std.testing.expect(!headless_denied.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.validation, headless_denied.result.policy_source);
    try std.testing.expectEqualStrings("missing-grant", headless_denied.result.reason);

    // Interactive one-time approval: approve once, then deny next time (does not persist).
    const PromptStub = struct {
        next: zpi.security.ApprovalOutcome = .approved,
        calls: usize = 0,
        fn approve(raw: ?*anyopaque, _: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return self.next;
        }
    };
    var stub: PromptStub = .{ .next = .approved };
    h.approval = PromptStub.approve;
    h.approval_context = &stub;

    const approved_once = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "echo once", null);
    try std.testing.expect(approved_once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.approval, approved_once.result.policy_source);
    try std.testing.expectEqualStrings("interactive-approval", approved_once.result.reason);

    stub.next = .denied;
    const denied_once = try h.authorizeTarget(.process_exec, .builtin_tool, .command, "echo once", null);
    try std.testing.expect(!denied_once.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.approval, denied_once.result.policy_source);
    try std.testing.expectEqualStrings("interactive-denial", denied_once.result.reason);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    // Audit log records every approval and denial without leaking raw paths, commands, or URLs.
    const audit_bytes = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(64 * 1024));
    defer a.free(audit_bytes);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"interactive-approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"interactive-denial\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"reason\":\"missing-grant\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "\"policySource\":\"approval\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "evil.test") == null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, "echo once") == null);
    try std.testing.expect(std.mem.indexOf(u8, audit_bytes, ws_file) == null);

    // Dynamic session grant activates for the current session and expires on newSession().
    h.approval = null;
    try h.addSessionGrant(.clipboard_write);
    const dynamic_allowed = try h.authorizeClipboard();
    try std.testing.expect(dynamic_allowed.result.allowed());
    try std.testing.expectEqual(zpi.security.PolicySource.session, dynamic_allowed.result.policy_source);
    h.expireSessionGrants();
    const dynamic_expired = try h.authorizeClipboard();
    try std.testing.expect(!dynamic_expired.result.allowed());
    // Adding a new session grant after expiry does not resurrect previously expired grants.
    try h.addSessionGrant(.filesystem_read);
    try std.testing.expect((try h.authorize(.filesystem_read, .builtin_tool, .path, null)).result.allowed());
    try std.testing.expect(!(try h.authorizeClipboard()).result.allowed());
}

test {
    _ = checkpoint;
    _ = plan_tools;
}
