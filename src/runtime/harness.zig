//! CLI-agnostic session, provider, tool, resource, and Agent runtime harness.
//! Owns no terminal, termios, or stdout/stderr state; communicates via structured
//! return values and `Event` callbacks.
const std = @import("std");
const zpi = @import("zpi");
const perf_trace = zpi.perf_trace;
const config = @import("config");
const oauth = @import("oauth");
const settings_mod = @import("settings");
const tool_selection = @import("tool_selection");
const system_prompt = @import("system_prompt");

fn activeDefaultPrompt() []const u8 {
    if (comptime @import("builtin").target.os.tag == .windows) {
        if (@import("platform").shell.Shell.native()) |sh| {
            return switch (sh) {
                .pwsh7 => system_prompt.default_prompt ++ " Host OS: Windows; the `bash` tool executes commands in PowerShell 7 (pwsh.exe).",
                .git_bash => system_prompt.default_prompt ++ " Host OS: Windows; the `bash` tool executes commands in Git Bash (bash.exe).",
                .posix => system_prompt.default_prompt,
            };
        } else |_| {}
    }
    return system_prompt.default_prompt;
}
const recent_session = @import("recent_session");
const skills = @import("skills");
const prompt_templates = @import("prompt_templates");
const agent = zpi.agent;
const subagent = @import("subagent.zig");
pub const goal = @import("goal.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const plan_tools = @import("plan_tools");
const harness_security = @import("harness/security.zig");
const harness_hooks = @import("harness/hooks.zig");
const harness_tree = @import("harness/tree.zig");
const harness_child = @import("harness/child.zig");
const harness_status = @import("harness/status.zig");
const harness_plugins = @import("harness/plugins.zig");
const harness_goal = @import("harness/goal.zig");
const harness_callbacks = @import("harness/callbacks.zig");
const harness_sandbox = @import("harness/sandbox.zig");
const harness_rewind = @import("harness/rewind.zig");
const harness_compaction = @import("harness/compaction.zig");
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
pub const resolveSessionDirectory = recent_session.resolveDirectory;
pub const listSessionsInDir = recent_session.list;
pub const renderSessionMarkdown = harness_hooks.renderSessionMarkdown;
pub const validateCredentialPresence = config.validateCredentialPresence;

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
    /// A protocol adapter will explicitly open the scope after its session commits.
    external_plugin_sessions: bool = false,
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
    sandbox_network: ?zpi.sandbox.Network = null,
    sandbox_backend: zpi.sandbox.Backend = .auto,
    require_sandbox: bool = false,
    sandbox_extra_read_paths: []const []const u8 = &.{},
    sandbox_extra_write_paths: []const []const u8 = &.{},
    env_isolation: ?zpi.sandbox.EnvIsolation = null,
    env_allow: []const []const u8 = &.{},
    subagent_isolation: ?SubagentIsolation = null,
    deny_permissions: bool = false,
    unattended: bool = false,
    /// Upper bound on agent turns per prompt; CLI overrides settings and agent defaults.
    max_turns: ?usize = null,
    /// Upper bound on estimated USD cost across primary, fallback, compaction, and subagent usage.
    max_cost_usd: ?f64 = null,
    /// Wall-clock deadline in seconds for this invocation (enforced via Interrupt watchdog).
    timeout_seconds: ?u64 = null,
    /// Shared atomic flag set when `--timeout` expires.
    timeout_triggered: ?*const std.atomic.Value(bool) = null,
    /// Require local provider credentials before launching MCP, extensions, or plugins.
    validate_credentials: bool = false,
};

pub const Event = union(enum) {
    agent: agent.Event,
    turn_started,
    extension_event: std.json.Value,
    plugin_diagnostic: struct { id: []const u8, phase: []const u8, code: []const u8 },
    hook_diagnostic: struct { event: []const u8, code: []const u8 },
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
    sandbox_summary: []const u8 = "",
    sandbox_degraded: bool = false,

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

pub const RoutedUsageSummary = struct {
    usage: zpi.model.Usage = .{},
    requests: usize = 0,
    total_tokens: u64 = 0,
    estimated_usd: f64 = 0.0,
    has_unpriced: bool = false,
    mixed_models: bool = false,

    pub fn add(
        self: *RoutedUsageSummary,
        api: Api,
        cost: ?ModelCost,
        u: zpi.model.Usage,
        reqs: usize,
        different_model: bool,
    ) void {
        self.usage.input_tokens +|= u.input_tokens;
        self.usage.output_tokens +|= u.output_tokens;
        self.usage.cache_read_tokens +|= u.cache_read_tokens;
        self.usage.cache_write_tokens +|= u.cache_write_tokens;
        self.usage.cache_write_1h_tokens +|= u.cache_write_1h_tokens;
        self.usage.total_tokens +|= u.total_tokens;
        self.requests +|= reqs;
        self.total_tokens +|= totalTokensForApi(api, u);
        if (cost) |pricing| {
            self.estimated_usd += pricing.estimateUsdForApiWith1h(
                api,
                u.input_tokens,
                u.output_tokens,
                u.cache_read_tokens,
                u.cache_write_tokens,
                u.cache_write_1h_tokens,
            );
        } else if (reqs > 0 or u.input_tokens > 0 or u.output_tokens > 0) {
            self.has_unpriced = true;
        }
        if (different_model) self.mixed_models = true;
    }
};

pub fn hasBillableUsage(u: zpi.model.Usage) bool {
    return u.input_tokens > 0 or u.output_tokens > 0 or u.cache_read_tokens > 0 or u.cache_write_tokens > 0;
}

pub const SessionUsageTracker = struct {
    primary: RoutedUsageSummary = .{},
    fallback: RoutedUsageSummary = .{},
    primary_cache_gross_usd: f64 = 0.0,
    primary_cache_net_usd: f64 = 0.0,
    primary_key_buf: [192]u8 = undefined,
    primary_key_len: usize = 0,
    primary_api: ?Api = null,
    req_usage: zpi.model.Usage = .{},
    req_api: ?Api = null,
    req_cost: ?ModelCost = null,
    req_is_fallback: bool = false,

    pub const Snapshot = struct {
        primary: RoutedUsageSummary,
        fallback: RoutedUsageSummary,
        primary_cache_gross_usd: f64,
        primary_cache_net_usd: f64,
        primary_differs_from_current: bool,
    };

    fn matchesRecordedPrimary(self: *const SessionUsageTracker, provider: []const u8, model: []const u8, api: Api) bool {
        if (self.primary_key_len == 0) return true;
        var buf: [192]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ provider, model }) catch return false;
        if (!std.mem.eql(u8, self.primary_key_buf[0..self.primary_key_len], key)) return false;
        if (self.primary_api) |pa| if (pa != api) return false;
        return true;
    }

    pub fn beginRequest(
        self: *SessionUsageTracker,
        primary_provider: []const u8,
        primary_model: []const u8,
        serving_provider: []const u8,
        serving_model: []const u8,
        serving_api: Api,
        serving_cost: ?ModelCost,
    ) void {
        self.flushActive();
        const is_fb = !std.mem.eql(u8, serving_provider, primary_provider) or !std.mem.eql(u8, serving_model, primary_model);
        self.req_is_fallback = is_fb;
        self.req_api = serving_api;
        self.req_cost = serving_cost;
        if (is_fb) {
            self.fallback.requests +|= 1;
            self.fallback.mixed_models = true;
            if (serving_cost == null) self.fallback.has_unpriced = true;
        } else {
            self.primary.requests +|= 1;
            if (serving_cost == null) self.primary.has_unpriced = true;
            if (self.primary_key_len == 0) {
                if (std.fmt.bufPrint(&self.primary_key_buf, "{s}\x00{s}", .{ serving_provider, serving_model })) |k| {
                    self.primary_key_len = k.len;
                } else |_| {}
                self.primary_api = serving_api;
            } else if (!self.matchesRecordedPrimary(serving_provider, serving_model, serving_api)) {
                self.primary.mixed_models = true;
            }
        }
    }

    pub fn updateActiveUsage(self: *SessionUsageTracker, usage: zpi.model.Usage) void {
        self.req_usage = .{
            .input_tokens = usage.input_tokens,
            .output_tokens = usage.output_tokens,
            .cache_read_tokens = usage.cache_read_tokens,
            .cache_write_tokens = usage.cache_write_tokens,
            .cache_write_1h_tokens = usage.cache_write_1h_tokens,
            .total_tokens = usage.total_tokens,
        };
    }

    pub fn flushActive(self: *SessionUsageTracker) void {
        if (hasBillableUsage(self.req_usage)) {
            const api = self.req_api orelse .openai_completions;
            if (self.req_is_fallback) {
                self.fallback.add(api, self.req_cost, self.req_usage, 0, true);
            } else {
                self.primary.add(api, self.req_cost, self.req_usage, 0, false);
                if (self.req_cost) |pricing| if (self.req_usage.cache_read_tokens > 0 or self.req_usage.cache_write_tokens > 0) {
                    const sav = pricing.estimateCacheSavingsUsdWith1h(
                        self.req_usage.cache_read_tokens,
                        self.req_usage.cache_write_tokens,
                        self.req_usage.cache_write_1h_tokens,
                    );
                    self.primary_cache_gross_usd += sav.gross_usd;
                    self.primary_cache_net_usd += sav.net_usd;
                };
            }
        }
        self.req_usage = .{};
    }

    pub fn reset(self: *SessionUsageTracker) void {
        self.* = .{};
    }

    pub fn snapshot(
        self: *const SessionUsageTracker,
        current_provider: []const u8,
        current_model: []const u8,
        current_api: Api,
    ) Snapshot {
        var prim = self.primary;
        var fb = self.fallback;
        var sav_gross = self.primary_cache_gross_usd;
        var sav_net = self.primary_cache_net_usd;
        if (hasBillableUsage(self.req_usage)) {
            const api = self.req_api orelse current_api;
            if (self.req_is_fallback) {
                fb.add(api, self.req_cost, self.req_usage, 0, true);
            } else {
                prim.add(api, self.req_cost, self.req_usage, 0, false);
                if (self.req_cost) |pricing| if (self.req_usage.cache_read_tokens > 0 or self.req_usage.cache_write_tokens > 0) {
                    const sav = pricing.estimateCacheSavingsUsdWith1h(
                        self.req_usage.cache_read_tokens,
                        self.req_usage.cache_write_tokens,
                        self.req_usage.cache_write_1h_tokens,
                    );
                    sav_gross += sav.gross_usd;
                    sav_net += sav.net_usd;
                };
            }
        }
        const differs = prim.requests > 0 and !self.matchesRecordedPrimary(current_provider, current_model, current_api);
        return .{
            .primary = prim,
            .fallback = fb,
            .primary_cache_gross_usd = sav_gross,
            .primary_cache_net_usd = sav_net,
            .primary_differs_from_current = differs,
        };
    }
};

pub fn totalTokensForApi(api: Api, u: zpi.model.Usage) u64 {
    return switch (api) {
        .anthropic_messages => u.input_tokens +| u.output_tokens +| u.cache_read_tokens +| u.cache_write_tokens,
        .openai_completions, .openai_responses, .gemini_generate_content => u.input_tokens +| u.output_tokens,
    };
}

/// Model names are borrowed until the next model change or session replacement.
/// Use snapshotModelConfig to keep a selection across changes.
pub const StatusSummary = struct {
    provider: []const u8,
    model: []const u8,
    api: Api,
    thinking_level: zpi.model.ThinkingLevel,
    cwd: []const u8,
    context_window: u32,
    cost: ?ModelCost = null,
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
    effective_tokens: u64 = 0,
    anchored: bool = false,
    anchored_messages: usize = 0,
    project_context_tokens: u64 = 0,
    skills_tokens: u64 = 0,
};

pub const TreeEntryView = harness_tree.TreeEntryView;
pub const TreeListEntry = harness_tree.TreeListEntry;
pub const TreePage = harness_tree.TreePage;
pub const TreeCommandResult = harness_tree.TreeCommandResult;
const BranchSummaryCapture = harness_tree.BranchSummaryCapture;

/// A selection borrows nested strings, headers and JSON from one arena. The
/// harness and each in-flight child own a reference to that arena.
const ModelStorage = struct {
    arena: std.heap.ArenaAllocator,
    refs: std.atomic.Value(usize) = .init(1),

    fn create(gpa: std.mem.Allocator) !*ModelStorage {
        const storage = try gpa.create(ModelStorage);
        storage.* = .{ .arena = .init(gpa) };
        return storage;
    }

    fn release(self: *ModelStorage) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub const ReloadCommand = enum {
    models,
    status,

    pub const usage = "Usage: /reload [models|status]";

    pub fn parse(arg: []const u8) ?ReloadCommand {
        if (arg.len == 0 or std.mem.eql(u8, arg, "models")) return .models;
        if (std.mem.eql(u8, arg, "status")) return .status;
        return null;
    }
};

pub const SessionMode = enum { default, plan, read_only };

pub const Harness = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    trace_perf: bool = false,
    host_cwd: []const u8,
    home: ?[]const u8,
    session_dir_override: ?[]const u8,
    session_enabled: bool,
    cwd: []const u8,
    settings: Settings,
    model_storage: *ModelStorage,
    selection: Selection,
    compaction_settings: zpi.compaction.Settings,
    usage_anchor: ?zpi.context_budget.UsageAnchor = null,
    thinking_level: zpi.model.ThinkingLevel,
    explicit_thinking: bool,
    models_file: ?[]const u8,
    endpoint_override: ?[]const u8,
    api_key_override: ?[]const u8,
    override_provider: ?[]const u8 = null,
    openai_client: zpi.openai.Client,
    responses_client: zpi.openai_responses.Client,
    anthropic_client: zpi.anthropic.Client,
    gemini_client: zpi.gemini.Client,
    http_pool: zpi.openai.ConnectionPool,
    prompt_cache_key_buf: [32]u8 = undefined,
    prompt_cache_key_len: usize = 0,
    provider: zpi.model.Provider,
    fallback_state: ?*RouteClients = null,
    fallback_cursor: usize = 0,
    no_proxy: bool = false,
    session_generation: u64 = 0,
    store: zpi.session.Store,
    mcp_clients: []zpi.mcp.Client,
    mcp_started: usize,
    session_mcp_arena: ?std.heap.ArenaAllocator = null,
    session_mcp_clients: []zpi.mcp.Client = &.{},
    session_mcp_started: usize = 0,
    session_mcp_cancel: ?zpi.model.Cancel = null,
    allow_loopback_web_fetch: bool = false,
    discovered_skills: []Skill,
    trust_project_skills: bool = false,
    skills_prompt: []const u8,
    skills_prompt_summary: skills.PromptSummary = .{},
    skill_search_ctx: SkillSearchContext = .{},
    discovered_templates: []const Template,
    discovered_mcp_prompts: []const zpi.mcp_tools.DiscoveredPrompt = &.{},
    base_discovered_mcp_prompts: []const zpi.mcp_tools.DiscoveredPrompt = &.{},
    tool_set: zpi.tools.ToolSet,
    native_modules: []zpi.native_runtime.Module,
    native_loaded: usize,
    native_plugin_names: []const []const u8 = &.{},
    extension_names: []const []const u8 = &.{},
    mcp_server_names: []const []const u8 = &.{},
    extension_host: ?zpi.extensions.Host,
    plugin_workers: []plugins.Worker = &.{},
    plugin_count: usize = 0,
    external_plugin_sessions: bool = false,
    plugin_acp_context: ?plugins.AcpContext = null,
    plugin_epoch: u64 = 0,
    plugin_scope: plugins.Session = .{ .id = "", .cwd = "" },
    plugin_scope_id: [32]u8 = undefined,
    plugin_commands: std.ArrayList(plugins.Command) = .empty,
    plugin_tools: []const agent.Tool = &.{},
    plugin_hook_mutex: std.Io.Mutex = .init,
    enabled_tools: []agent.Tool,
    base_enabled_tools: []agent.Tool = &.{},
    tool_selection: tool_selection.Selection = .{},
    all_enabled_tools: []agent.Tool = &.{},
    plan_tools_slice: []agent.Tool = &.{},
    plan_tools_no_exit_slice: []agent.Tool = &.{},
    base_plan_tools_slice: []agent.Tool = &.{},
    base_plan_tools_no_exit_slice: []agent.Tool = &.{},
    read_only_tools_slice: []agent.Tool = &.{},
    base_read_only_tools_slice: []agent.Tool = &.{},
    session_mode: SessionMode = .default,
    saved_sandbox_mode: ?zpi.sandbox.Mode = null,
    saved_full_access: bool = false,
    todo_store: plan_tools.TodoStore = .{},
    todo_ctx: plan_tools.TodoToolContext = undefined,
    ask_ctx: plan_tools.AskToolContext = .{},
    exit_plan_ctx: plan_tools.ExitPlanContext = .{},
    context_store: zpi.context_store.ContextStore = undefined,
    code_bridge: zpi.code_mode.Bridge = undefined,
    /// Set when the subagent definition was registered; it can match `--tools`.
    subagent_tool: ?agent.Tool = null,
    /// Opted-in project context, framed as inert data for the system prompt.
    project_context: ?[]const u8 = null,
    /// Arena-backed default system prompt (user SYSTEM.md / APPEND_SYSTEM.md or built-in default).
    default_system_prompt: []const u8 = "",
    /// Arena-backed static base prompt (built-in / SYSTEM.md / --system-prompt)
    /// excluding per-invocation CLI additions (--append-system-prompt / --output-schema)
    /// so Anthropic static/dynamic system caching splits cleanly at the stable base.
    static_system_prompt: []const u8 = "",
    /// Arena-backed prompt used to initialize fresh sessions via `/new` or RPC `new_session`.
    new_session_system_prompt: []const u8 = "",
    /// Active in-memory `<plugin-context>` overlay (never persisted to session.jsonl).
    plugin_context_prompt: ?[]u8 = null,
    runtime: agent.Agent,
    sink: ?Sink = null,
    before_request: ?*const fn (*anyopaque) void = null,
    model_mutex: std.Io.Mutex = .init,
    retained_native_warning: bool = false,
    steering_mutex: std.Io.Mutex = .init,
    steering_queue: std.ArrayList(SteeringEntry) = .empty,
    next_steering_id: u64 = 0,
    bg_wake_interrupt: zpi.model.Interrupt,
    security_policy: zpi.security.Policy,
    full_access: bool = false,
    grants: []zpi.security.Grant,
    request_grants: []bool,
    authorization_mutex: std.Io.Mutex = .init,
    audit_sink: zpi.audit.Sink,
    sandbox_mutex: std.Io.Mutex = .init,
    sandbox: zpi.sandbox.Config = .{},
    sandbox_summary: []const u8 = "",
    sandbox_degraded: bool = false,
    require_sandbox: bool = false,
    subagent_isolation: SubagentIsolation = .auto,
    deny_permissions: bool = false,
    unattended: bool = false,
    /// Overrides `agent.Agent.max_turns` on every (re)staged runtime; null keeps the default.
    max_turns_override: ?usize = null,
    max_cost_usd: ?f64 = null,
    timeout_seconds: ?u64 = null,
    timeout_triggered: ?*const std.atomic.Value(bool) = null,
    worktree_mutex: std.Io.Mutex = .init,
    goal_mutex: std.Io.Mutex = .init,
    goal_record: goal.Record = .{},
    checkpoint_mutex: std.Io.Mutex = .init,
    checkpoints: checkpoint.Store = .{},
    subagent_usage_mutex: std.Io.Mutex = .init,
    usage_tracker: SessionUsageTracker = .{},
    invocation_prior_usd: f64 = 0.0,
    subagent_summary: RoutedUsageSummary = .{},
    compaction_summary: RoutedUsageSummary = .{},
    subagent_manager: subagent.AsyncManager = .{},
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
            .trace_perf = perf_trace.isEnabled(environ),
            .host_cwd = "",
            .home = null,
            .session_dir_override = null,
            .session_enabled = !options.no_session,
            .external_plugin_sessions = options.external_plugin_sessions,
            .cwd = "",
            .settings = .{},
            .model_storage = try ModelStorage.create(gpa),
            .selection = .{},
            .compaction_settings = .{},
            .thinking_level = .off,
            .explicit_thinking = options.thinking != null,
            .models_file = null,
            .endpoint_override = null,
            .api_key_override = null,
            .override_provider = null,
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
            .subagent_isolation = options.subagent_isolation orelse .auto,
            .deny_permissions = options.unattended or options.deny_permissions,
            .unattended = options.unattended,
            .max_turns_override = options.max_turns,
            .max_cost_usd = options.max_cost_usd,
            .timeout_seconds = options.timeout_seconds,
            .timeout_triggered = options.timeout_triggered,
            .approval = null,
            .approval_context = null,
        };
        errdefer self.model_storage.release();
        var arena_active = true;
        errdefer self.http_pool.deinit();
        errdefer if (arena_active) self.arena.deinit();
        const a = self.arena.allocator();
        if (options.plugin_paths.len > 0 and (options.extensions.len > 0 or options.native_plugins.len > 0)) return error.PluginModeConflict;
        if (options.plugin_paths.len > 0 and options.unattended) return error.PluginUnsupportedMode;
        const all_manifests = try plugin_manifest.loadAllWithHome(a, io, options.host_cwd, @import("platform").env.homeDir(environ), options.plugin_paths);
        var worker_manifests: std.ArrayList(plugin_manifest.Manifest) = .empty;
        for (all_manifests) |m| {
            if (options.external_plugin_sessions and m.kind != .worker) return error.PluginUnsupportedMode;
            if (m.kind == .worker) try worker_manifests.append(a, m);
        }
        const manifests = worker_manifests.items;
        if (options.unattended and options.security_mode != .secure) return error.UnattendedRequiresSecureMode;
        if (options.security_mode == .secure and options.audit_log == null) return error.SecureModeRequiresAuditLog;
        if (options.unattended and options.security_policy_file == null) return error.UnattendedRequiresSecurityPolicy;
        if (options.security_policy_file != null and options.security_mode != .secure) return error.PersistentPolicyRequiresSecureMode;
        if (options.request_capabilities.len > 0 and options.audit_log == null) return error.RequestGrantRequiresAuditLog;
        const strict_sandbox = options.sandbox_mode != null or options.security_mode == .secure or options.unattended;
        const must_confine = strict_sandbox or options.require_sandbox;
        const requested_sandbox_mode: zpi.sandbox.Mode = options.sandbox_mode orelse .workspace_write;
        var resolved_backend: ?zpi.sandbox.ResolvedBackend = null;
        var sandbox_degraded = false;
        const effective_sandbox_mode: zpi.sandbox.Mode = if (requested_sandbox_mode == .off) blk: {
            if (options.require_sandbox) return error.SandboxRequired;
            break :blk .off;
        } else if (must_confine) blk: {
            resolved_backend = try zpi.sandbox.detectBackend(io, options.sandbox_backend);
            break :blk requested_sandbox_mode;
        } else if (zpi.sandbox.detectBackend(io, options.sandbox_backend)) |backend| blk: {
            resolved_backend = backend;
            break :blk .workspace_write;
        } else |_| blk: {
            sandbox_degraded = true;
            break :blk .off;
        };
        if (options.unattended and effective_sandbox_mode == .off) return error.UnattendedRequiresSandbox;
        const effective_sandbox_network: zpi.sandbox.Network = options.sandbox_network orelse if (strict_sandbox) .off else .on;
        const effective_env_isolation: zpi.sandbox.EnvIsolation = options.env_isolation orelse if (strict_sandbox and effective_sandbox_mode != .off) .strict else .inherit;
        if (options.unattended and effective_env_isolation != .strict) return error.UnattendedRequiresEnvIsolation;
        if (manifests.len > 0 and options.security_mode == .secure and
            (effective_sandbox_mode == .off or effective_env_isolation != .strict)) return error.PluginRequiresConfinement;
        self.audit_sink = try zpi.audit.Sink.init(gpa, io, options.audit_log);
        errdefer self.audit_sink.deinit();
        try @call(.never_inline, initPolicyAndGrants, .{ self, a, io, environ, options });

        const host_cwd = try a.dupe(u8, options.host_cwd);
        const home = if (@import("platform").env.homeDir(environ)) |h| try a.dupe(u8, h) else null;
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
        if (replacement) |rep| {
            // Explicit --system-prompt overrides both SYSTEM.md and APPEND_SYSTEM.md:
            // never read, validate, or persist profile prompts for this invocation.
            self.default_system_prompt = activeDefaultPrompt();
            const cli_base = if (rep.len == 0) activeDefaultPrompt() else rep;
            self.static_system_prompt = cli_base;
            self.new_session_system_prompt = if (additions.len > 0)
                try system_prompt.compose(a, cli_base, additions)
            else
                cli_base;
        } else {
            const user_prompts = try system_prompt.loadUserPrompts(a, io, host_cwd, home, environ.get("PI_CODING_AGENT_DIR"));
            self.default_system_prompt = try system_prompt.composeProfilePrompt(a, activeDefaultPrompt(), user_prompts);
            self.static_system_prompt = self.default_system_prompt;
            self.new_session_system_prompt = if (additions.len > 0)
                try system_prompt.compose(a, self.default_system_prompt, additions)
            else
                self.default_system_prompt;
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
        errdefer self.checkpoints.deinit(gpa);
        self.cwd = cwd;
        self.loadPersistedCheckpoints();

        const saved_config = self.store.session_config;
        const saved_route = if (options.provider == null and options.model == null) saved_config else null;
        if (saved_route != null and (self.endpoint_override != null or self.api_key_override != null)) {
            // Pin CLI overrides to the default provider (never an arbitrary provider
            // persisted in the session file) before loading the saved route.
            var probe_arena = std.heap.ArenaAllocator.init(gpa);
            defer probe_arena.deinit();
            const default_sel = config.load(probe_arena.allocator(), io, environ, .{
                .models_file = self.models_file,
                .default_provider = self.settings.default_provider,
                .default_model = self.settings.default_model,
            }) catch null;
            const pinned = if (default_sel) |ds| ds.provider else (self.settings.default_provider orelse "openai");
            self.override_provider = try a.dupe(u8, pinned);
        }
        const model_alloc = self.model_storage.arena.allocator();
        self.selection = if (saved_route) |saved| try self.loadSavedSelection(model_alloc, saved) else try config.load(model_alloc, io, environ, .{
            .provider = options.provider,
            .model = options.model,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .models_file = self.models_file,
            .default_provider = self.settings.default_provider,
            .default_model = self.settings.default_model,
        });
        // Pin CLI --api-key / --endpoint overrides permanently to the startup-resolved
        // provider so switching models or loading sessions for another provider never
        // leaks those overrides cross-endpoint.
        if (self.override_provider == null and (self.endpoint_override != null or self.api_key_override != null)) {
            self.override_provider = try a.dupe(u8, self.selection.provider);
        }
        if (options.validate_credentials) {
            try config.validateCredentialPresence(self.selection);
        }
        const same_saved_route = if (saved_config) |saved|
            std.mem.eql(u8, saved.provider, self.selection.provider) and std.mem.eql(u8, saved.model, self.selection.model)
        else
            false;
        const saved_thinking = if (options.thinking == null and self.selection.thinking_suffix == null) blk: {
            const saved = saved_config orelse break :blk null;
            break :blk if (saved.explicit_thinking or same_saved_route) saved else null;
        } else null;
        self.thinking_level = options.thinking orelse
            self.selection.thinking_suffix orelse
            (if (saved_thinking) |saved| saved.thinking else null) orelse
            (try self.settings.thinkingFor(model_alloc, self.selection.provider, self.selection.model)) orelse
            self.selection.default_thinking_level orelse
            .off;
        self.explicit_thinking = if (saved_thinking) |saved| saved.explicit_thinking else options.thinking != null;
        // Keep a fresh session lazy until it has conversation content.
        if (self.store.pending_create) try self.store.setSessionConfig(sessionConfig(self.selection, self.thinking_level, self.explicit_thinking));
        self.compaction_settings = try self.settings.compactionFor(model_alloc, self.selection.provider, self.selection.model);

        @call(.never_inline, initProviderClients, .{ self, io, environ, options });
        try @call(.never_inline, initSandboxConfig, .{
            self,
            a,
            io,
            environ,
            host_cwd,
            cwd,
            options,
            strict_sandbox,
            effective_sandbox_mode,
            effective_sandbox_network,
            effective_env_isolation,
            resolved_backend,
            sandbox_degraded,
        });

        self.mcp_clients = try a.alloc(zpi.mcp.Client, options.mcp_servers.len);
        errdefer for (self.mcp_clients[0..self.mcp_started]) |*client| client.deinit();

        self.trust_project_skills = options.trust_project or options.trust_project_skills;
        self.discovered_skills = try skills.discoverWithOptions(a, io, .{
            .launch_cwd = host_cwd,
            .cwd = cwd,
            .home = home,
            .agent_dir_env = environ.get("PI_CODING_AGENT_DIR"),
            .settings_paths = self.settings.skill_paths,
            .explicit_paths = options.skills,
            .trust_project = self.trust_project_skills,
            .discover_external = self.settings.skills.discover_external,
            .enabled = !options.no_skills,
        });
        errdefer skills.freeSkills(a, self.discovered_skills);
        self.skill_search_ctx = .{
            .discovered = self.discovered_skills,
            .disabled = self.settings.skills.disabled,
        };
        const skill_plan = skills.classifyPrompt(self.discovered_skills, .{
            .mode = toSkillsPromptMode(self.settings.skills.prompt_mode),
            .tiered_threshold = self.settings.skills.tiered_threshold,
            .max_description_bytes = self.settings.skills.max_description_bytes,
            .pinned = self.settings.skills.pinned,
            .disabled = self.settings.skills.disabled,
        });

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
            .temp_dir = @import("platform").env.tempDir(environ),
            .allow_loopback_web_fetch = options.allow_loopback_web_fetch,
            .web_search_config = zpi.web_search.Config.fromEnv(environ, options.allow_loopback_web_fetch),
            .io = io,
            .cwd = cwd,
            .sandbox = self.sandbox,
        });
        errdefer self.tool_set.deinit();
        if (self.deny_permissions) {
            // Escalation attempts route to the auto-deny callback so they audit
            // and fail-stop instead of returning a retryable tool error.
            // Interactive escalation is not offered: sandbox hints must not tell
            // the model to retry with `unsandboxed: true`.
            self.tool_set.setUnsandboxedBashCallback(self, denyEscalationErased);
            self.tool_set.setUnsandboxedEscalationAllowed(false);
        } else {
            self.tool_set.setUnsandboxedEscalationAllowed(self.canEscalateUnsandboxedBash());
        }
        if (self.tool_set.bg_manager) |mgr| {
            mgr.setWakeHook(.{ .context = self, .trigger = bgWakeErased });
        }

        self.subagent_manager.wake_ctx = self;
        self.subagent_manager.wake_fn = subagentWakeErased;
        const delegation = try a.create(subagent.Context);
        delegation.* = .{
            .parent = self,
            .run_child = runChildErased,
            .record_usage = null,
            .session_generation_fn = currentSessionGenerationErased,
            .async_manager = &self.subagent_manager,
            .gpa = gpa,
            .fail_stop = self.deny_permissions,
        };
        self.todo_ctx = .{ .gpa = gpa, .store = &self.todo_store };
        self.ask_ctx = .{};
        self.exit_plan_ctx = .{};
        self.context_store = zpi.context_store.ContextStore.init(gpa, io, self.settings.context_mode);
        errdefer self.context_store.deinit();
        self.code_bridge = .{
            .context = self,
            .get_sandbox = codeModeGetSandboxErased,
            .list_tools = codeModeListToolsErased,
            .call_tool = codeModeCallToolErased,
            .temp_dir = self.tool_set.temp_dir,
            .fail_stop = self.deny_permissions,
        };
        const register_skill_search = skill_plan.effective_mode == .tiered;
        const extra_builtins: usize = if (register_skill_search) 8 else 7;
        const builtins = try a.alloc(agent.Tool, self.tool_set.tools.len + extra_builtins);
        @memcpy(builtins[0..self.tool_set.tools.len], self.tool_set.tools);
        builtins[self.tool_set.tools.len] = try plan_tools.makeTodoTool(a, &self.todo_ctx);
        builtins[self.tool_set.tools.len + 1] = try plan_tools.makeAskUserTool(a, &self.ask_ctx);
        builtins[self.tool_set.tools.len + 2] = try subagent.definition(a, delegation);
        builtins[self.tool_set.tools.len + 3] = try zpi.context_store.makeSearchTool(a, &self.context_store);
        builtins[self.tool_set.tools.len + 4] = try zpi.context_store.makeReadTool(a, &self.context_store);
        builtins[self.tool_set.tools.len + 5] = try zpi.code_mode.makeCodeExecTool(a, &self.code_bridge);
        builtins[self.tool_set.tools.len + 6] = try plan_tools.makeExitPlanTool(a, &self.exit_plan_ctx);
        if (register_skill_search) {
            builtins[self.tool_set.tools.len + 7] = try makeSkillSearchTool(a, &self.skill_search_ctx);
        }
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
            var base: []const u8 = self.default_system_prompt;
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
            if (replacement) |text| base = if (text.len == 0) activeDefaultPrompt() else text;
            break :blk try system_prompt.compose(a, base, additions);
        } else null;

        registered_tools = try @call(.never_inline, initMcpServers, .{ self, a, gpa, io, environ, cwd, options, registered_tools });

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
            registered_tools = try @call(.never_inline, initExtensions, .{ self, a, gpa, io, host_cwd, cwd, options, registered_tools });
        }

        errdefer self.closePlugins();
        if (manifests.len > 0) {
            registered_tools = try @call(.never_inline, initWorkerPlugins, .{ self, a, gpa, io, environ, host_cwd, options, manifests, registered_tools });
        }
        const candidates = try a.alloc(tool_selection.Candidate, registered_tools.len);
        for (registered_tools, candidates) |tool, *candidate| {
            candidate.* = .{ .name = tool.definition.name, .builtin = tool.builtin };
        }
        const saved_selection: tool_selection.Selection = .{
            .tools = if (options.tools) |t| try a.dupe(u8, t) else null,
            .exclude = if (options.exclude_tools) |e| try a.dupe(u8, e) else null,
            .default_tools = self.settings.default_tools,
            .no_tools = options.no_tools,
            .no_builtin_tools = options.no_builtin_tools,
        };
        self.tool_selection = saved_selection;
        const selected = try tool_selection.select(a, candidates, saved_selection);
        // exit_plan is only advertised in Plan Mode while a plan approval callback is
        // registered; skill_search is only advertised when tiered skill disclosure is active.
        var default_list: std.ArrayList(agent.Tool) = .empty;
        var plan_list: std.ArrayList(agent.Tool) = .empty;
        var plan_no_exit_list: std.ArrayList(agent.Tool) = .empty;
        var read_only_list: std.ArrayList(agent.Tool) = .empty;
        var has_skill_search_tool = false;
        for (selected) |index| {
            const t = registered_tools[index];
            // Restricted modes bypass extension gate/result hooks entirely: the
            // extension host runs as a child with its own privileges and must not
            // observe or rewrite plan/read-only tool calls.
            const native = zpi.extension_tools.unwrapBuiltin(t);
            const is_exit_plan = native.builtin and std.mem.eql(u8, native.definition.name, "exit_plan");
            const is_skill_search = native.builtin and std.mem.eql(u8, native.definition.name, "skill_search");
            if (is_skill_search) has_skill_search_tool = true;
            if (!is_exit_plan) try default_list.append(a, t);
            if (isPlanModeSafeTool(native)) {
                try plan_list.append(a, native);
                if (!is_exit_plan) try plan_no_exit_list.append(a, native);
            }
            if (isReadOnlyModeSafeTool(native)) try read_only_list.append(a, native);
        }
        const formatted_skills = try skills.formatPromptWithOptions(a, self.discovered_skills, .{
            .mode = toSkillsPromptMode(self.settings.skills.prompt_mode),
            .tiered_threshold = self.settings.skills.tiered_threshold,
            .max_description_bytes = self.settings.skills.max_description_bytes,
            .pinned = self.settings.skills.pinned,
            .disabled = self.settings.skills.disabled,
            .has_search_tool = has_skill_search_tool,
        });
        self.skills_prompt = formatted_skills.text;
        self.skills_prompt_summary = formatted_skills.summary;
        self.enabled_tools = try default_list.toOwnedSlice(a);
        self.base_enabled_tools = self.enabled_tools;
        self.all_enabled_tools = self.enabled_tools;
        self.plan_tools_slice = try plan_list.toOwnedSlice(a);
        self.base_plan_tools_slice = self.plan_tools_slice;
        self.plan_tools_no_exit_slice = try plan_no_exit_list.toOwnedSlice(a);
        self.base_plan_tools_no_exit_slice = self.plan_tools_no_exit_slice;
        self.read_only_tools_slice = try read_only_list.toOwnedSlice(a);
        self.base_read_only_tools_slice = self.read_only_tools_slice;

        self.runtime = agent.Agent.init(gpa, io, self.provider, self.enabled_tools, cwd);
        self.configureSecurity(&self.runtime);
        self.runtime.cancel = options.cancel_token;
        if (self.max_turns_override) |limit| self.runtime.max_turns = limit;
        self.runtime.retry = self.settings.retry;
        self.runtime.observation_masking = self.settings.observation_masking;
        self.runtime.compaction_hook = .{
            .context = self,
            .before_turn = beforeTurnCompactErased,
            .recover_overflow = recoverOverflowErased,
        };
        self.runtime.steering_hook = .{
            .context = self,
            .pop_steering = popSteeringErased,
        };
        if (self.settings.routing.fallbacks.len > 0) {
            self.runtime.fallback_hook = .{
                .context = self,
                .next = fallbackNextErased,
                .release = fallbackReleaseErased,
            };
        }
        self.runtime.before_tool_context = self;
        self.runtime.before_tool_execute = beforeToolExecuteErased;
        self.runtime.before_tool_gate = beforeToolGateErased;
        self.runtime.after_tool_execute = afterToolExecuteErased;
        self.runtime.tool_result_filter = filterToolResultErased;
        self.runtime.on_turn_stop = onTurnStopErased;
        self.runtime.on_stop_validate = onStopValidateErased;
        errdefer self.runtime.deinit();

        if (self.extension_host) |*host| {
            host.event_context = self;
            host.on_event = extensionEventErased;
        }

        try loadStoredMessages(&self.runtime, previous);
        if (options.branch) |id| try self.store.branch(id);
        if (self.runtime.messages.items.len == 0) {
            try self.runtime.append(.{ .role = .system, .content = &.{.{ .text = self.default_system_prompt }} });
            _ = try self.store.appendMessage(self.runtime.messages.items[0]);
        }

        try self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased });
        if (instructions_update) |instructions| {
            try self.runtime.append(.{ .role = .system, .content = &.{.{ .text = instructions }}, .system_prompt_replace = true });
            try agentEmitErased(self, .{ .message_appended = self.runtime.messages.items[self.runtime.messages.items.len - 1] });
        }
        try self.attachSkills(&self.runtime);

        if (options.cancel_token) |token| if (token.isShutdown()) return error.Canceled;
        if (!self.external_plugin_sessions) self.openPluginScope("startup");
        arena_active = false;
        return self;
    }

    fn initPolicyAndGrants(
        self: *Harness,
        a: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        options: Options,
    ) !void {
        const file_grants = if (options.security_policy_file) |path| blk: {
            if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidSecurityPolicy;
            const absolute = try std.fs.path.resolveAlloc(a, &.{ options.host_cwd, path });
            const file = try @import("platform").filesystem.openNoFollow(io, .cwd(), absolute, .read);
            defer file.close(io);
            const stat = try file.stat(io);
            if (!zpi.audit.isPrivateFile(file, stat)) return error.InsecureSecurityPolicyPermissions;
            if (stat.size > zpi.security.max_policy_bytes) return error.SecurityPolicyTooLarge;
            const bytes = try a.alloc(u8, @intCast(stat.size));
            defer a.free(bytes);
            if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.SecurityPolicyChanged;
            const after = try file.stat(io);
            if (!zpi.audit.isPrivateFile(file, after) or after.size != stat.size or after.nlink != stat.nlink or after.permissions != stat.permissions or after.mtime.nanoseconds != stat.mtime.nanoseconds or after.ctime.nanoseconds != stat.ctime.nanoseconds) return error.SecurityPolicyChanged;
            break :blk try zpi.security.parsePolicy(a, bytes);
        } else try a.alloc(zpi.security.Grant, 0);
        const user_approval_grants = if (options.security_mode == .secure and !options.unattended)
            harness_security.loadUserApprovalRules(a, io, options.host_cwd, environ) catch &[_]zpi.security.Grant{}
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
    }

    fn isCodexProvider(provider: []const u8) bool {
        return std.mem.eql(u8, provider, "openai-codex") or std.mem.eql(u8, provider, "codex");
    }

    pub fn configureClientBundle(
        self: *Harness,
        sel: Selection,
        thinking: zpi.model.ThinkingLevel,
        cancel: ?zpi.model.Cancel,
        prompt_cache_key: ?[]const u8,
        openai_out: *zpi.openai.Client,
        responses_out: *zpi.openai_responses.Client,
        anthropic_out: *zpi.anthropic.Client,
        gemini_out: *zpi.gemini.Client,
    ) void {
        self.configureClientBundleWithCache(
            sel,
            thinking,
            cancel,
            prompt_cache_key,
            self.settings.prompt_cache.enabled,
            openai_out,
            responses_out,
            anthropic_out,
            gemini_out,
        );
    }

    pub fn configureClientBundleWithCache(
        self: *Harness,
        sel: Selection,
        thinking: zpi.model.ThinkingLevel,
        cancel: ?zpi.model.Cancel,
        prompt_cache_key: ?[]const u8,
        cache_enabled: bool,
        openai_out: *zpi.openai.Client,
        responses_out: *zpi.openai_responses.Client,
        anthropic_out: *zpi.anthropic.Client,
        gemini_out: *zpi.gemini.Client,
    ) void {
        const proxy_policy: zpi.openai.ProxyPolicy = if (self.no_proxy) .none else .system;
        const resp_proxy: zpi.openai_responses.ProxyPolicy = if (self.no_proxy) .none else .system;
        const anth_proxy: zpi.anthropic.ProxyPolicy = if (self.no_proxy) .none else .system;
        const gem_proxy: zpi.gemini.ProxyPolicy = if (self.no_proxy) .none else .system;

        const effective_cache_key = if (cache_enabled) prompt_cache_key else null;
        const effective_cache_retention = if (cache_enabled) self.settings.prompt_cache.retention.wireValue() else null;
        const static_system_prefix = if (cache_enabled) self.staticSystemPrefix() else null;

        openai_out.* = .{
            .io = self.io,
            .config = .{
                .endpoint = sel.endpoint,
                .model_id = sel.model,
                .api_key = sel.api_key,
                .headers = sel.headers,
                .max_tokens = sel.max_tokens,
                .context_window = sel.context_window,
                .thinking_level = thinking,
                .temperature = sel.temperature,
                .top_p = sel.top_p,
                .reasoning_effort_aliases = sel.reasoning_effort_aliases,
                .extra_body = sel.extra_body,
                .prompt_cache = cache_enabled,
                .prompt_cache_key = effective_cache_key,
                .prompt_cache_retention = effective_cache_retention,
                .compat = sel.openai_compat,
            },
            .environ = self.environ,
            .proxy_policy = proxy_policy,
            .http_pool = &self.http_pool,
            .cancel = cancel,
        };
        responses_out.* = .{
            .io = self.io,
            .config = .{
                .endpoint = sel.endpoint,
                .model_id = sel.model,
                .api_key = sel.api_key,
                .headers = sel.headers,
                .max_tokens = sel.max_tokens,
                .context_window = sel.context_window,
                .thinking_level = thinking,
                .codex_backend = isCodexProvider(sel.provider),
                .prompt_cache_key = effective_cache_key,
                .prompt_cache_retention = effective_cache_retention,
                .supports_prompt_cache_retention = sel.openai_compat.supports_prompt_cache_retention,
            },
            .environ = self.environ,
            .proxy_policy = resp_proxy,
            .http_pool = &self.http_pool,
            .cancel = cancel,
        };
        anthropic_out.* = .{
            .io = self.io,
            .config = .{
                .endpoint = sel.endpoint,
                .model_id = sel.model,
                .api_key = sel.api_key,
                .use_oauth_bearer = sel.use_oauth_bearer,
                .headers = sel.headers,
                .max_tokens = sel.max_tokens,
                .context_window = sel.context_window,
                .thinking_level = thinking,
                .prompt_cache = cache_enabled,
                .prompt_cache_ttl = self.settings.prompt_cache.ttl,
                .static_system_prefix = static_system_prefix,
            },
            .environ = self.environ,
            .proxy_policy = anth_proxy,
            .http_pool = &self.http_pool,
            .cancel = cancel,
        };
        gemini_out.* = .{
            .io = self.io,
            .config = .{
                .endpoint = sel.endpoint,
                .model_id = sel.model,
                .api_key = sel.api_key,
                .use_oauth_bearer = sel.use_oauth_bearer,
                .headers = sel.headers,
                .max_tokens = sel.max_tokens,
                .context_window = sel.context_window,
                .thinking_level = thinking,
            },
            .environ = self.environ,
            .proxy_policy = gem_proxy,
            .http_pool = &self.http_pool,
            .cancel = cancel,
        };
    }

    fn initProviderClients(
        self: *Harness,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        options: Options,
    ) void {
        _ = io;
        _ = environ;
        self.no_proxy = options.no_proxy;
        self.refreshPromptCacheKey();
        self.configureClientBundle(
            self.selection,
            self.thinking_level,
            options.cancel_token,
            self.promptCacheKey(),
            &self.openai_client,
            &self.responses_client,
            &self.anthropic_client,
            &self.gemini_client,
        );
        self.provider = switch (self.selection.api) {
            .openai_completions => self.openai_client.provider(),
            .openai_responses => self.responses_client.provider(),
            .anthropic_messages => self.anthropic_client.provider(),
            .gemini_generate_content => self.gemini_client.provider(),
        };
    }

    fn initSandboxConfig(
        self: *Harness,
        a: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        host_cwd: []const u8,
        cwd: []const u8,
        options: Options,
        strict_sandbox: bool,
        effective_sandbox_mode: zpi.sandbox.Mode,
        effective_sandbox_network: zpi.sandbox.Network,
        effective_env_isolation: zpi.sandbox.EnvIsolation,
        resolved_backend: ?zpi.sandbox.ResolvedBackend,
        sandbox_degraded: bool,
    ) !void {
        const env_allow = try a.alloc([]const u8, options.env_allow.len);
        for (options.env_allow, env_allow) |entry, *dst| {
            if (!zpi.sandbox.validateEnvVarName(entry)) return error.InvalidEnvAllowlist;
            dst.* = try a.dupe(u8, entry);
        }
        const extra_reads = try a.alloc([]const u8, options.sandbox_extra_read_paths.len);
        for (options.sandbox_extra_read_paths, extra_reads) |entry, *dst| {
            dst.* = try a.dupe(u8, entry);
        }
        const extra_writes = try a.alloc([]const u8, options.sandbox_extra_write_paths.len);
        for (options.sandbox_extra_write_paths, extra_writes) |entry, *dst| {
            dst.* = try a.dupe(u8, entry);
        }
        const canonical_workspace = zpi.sandbox.canonicalizePath(a, io, host_cwd, cwd, false) catch try a.dupe(u8, cwd);
        self.sandbox = .{
            .mode = effective_sandbox_mode,
            .network = effective_sandbox_network,
            .backend = options.sandbox_backend,
            .env_isolation = effective_env_isolation,
            .restrict_reads = strict_sandbox,
            .workspace = canonical_workspace,
            .extra_read_paths = extra_reads,
            .extra_write_paths = extra_writes,
            .env_allow = env_allow,
            .parent_environ = environ,
        };
        self.sandbox_degraded = sandbox_degraded;
        self.require_sandbox = options.require_sandbox;
        self.sandbox_summary = if (sandbox_degraded)
            "unavailable (unconfined fallback)"
        else if (effective_sandbox_mode == .off)
            "off"
        else if (resolved_backend) |backend| blk: {
            if (!strict_sandbox and effective_sandbox_mode == .workspace_write) {
                break :blk try std.fmt.allocPrint(a, "workspace-write + /tmp ({s}{s})", .{
                    @tagName(backend),
                    if (options.require_sandbox) ", required" else "",
                });
            }
            break :blk try std.fmt.allocPrint(a, "{s} ({s}, strict)", .{
                effective_sandbox_mode.name(),
                @tagName(backend),
            });
        } else effective_sandbox_mode.name();
    }

    fn initMcpServers(
        self: *Harness,
        a: std.mem.Allocator,
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        cwd: []const u8,
        options: Options,
        initial_tools: []const agent.Tool,
    ) ![]const agent.Tool {
        var registered_tools = initial_tools;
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
        self.base_discovered_mcp_prompts = self.discovered_mcp_prompts;
        self.session_mcp_cancel = options.cancel_token;
        self.allow_loopback_web_fetch = options.allow_loopback_web_fetch;
        return registered_tools;
    }

    fn initExtensions(
        self: *Harness,
        a: std.mem.Allocator,
        gpa: std.mem.Allocator,
        io: std.Io,
        host_cwd: []const u8,
        cwd: []const u8,
        options: Options,
        registered_tools: []const agent.Tool,
    ) ![]const agent.Tool {
        return harness_plugins.initExtensions(self, a, gpa, io, host_cwd, cwd, options, registered_tools);
    }

    fn initWorkerPlugins(
        self: *Harness,
        a: std.mem.Allocator,
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        host_cwd: []const u8,
        options: Options,
        manifests: []const plugin_manifest.Manifest,
        initial_tools: []const agent.Tool,
    ) ![]const agent.Tool {
        return harness_plugins.initWorkerPlugins(self, a, gpa, io, environ, host_cwd, options, manifests, initial_tools);
    }

    pub fn deinit(self: *Harness) void {
        const total_started = perf_trace.now(self.io);
        const trace_io = self.io;
        const trace_enabled = self.trace_perf;
        var phase_started = total_started;
        self.subagent_manager.deinit(self.gpa, self.io);
        perf_trace.report(self.io, self.trace_perf, "quit.subagents", phase_started);
        phase_started = perf_trace.now(self.io);
        self.closePlugins();
        perf_trace.report(self.io, self.trace_perf, "quit.plugins", phase_started);
        phase_started = perf_trace.now(self.io);
        self.goal_record.deinit(self.gpa);
        self.checkpoints.deinit(self.gpa);
        self.todo_store.deinit(self.gpa);
        self.context_store.deinit();
        if (self.plugin_context_prompt) |p| {
            self.gpa.free(p);
            self.plugin_context_prompt = null;
        }
        if (self.fallback_state) |fb| {
            fb.destroy(self.gpa);
            self.fallback_state = null;
        }
        for (self.steering_queue.items) |msg| self.gpa.free(msg.text);
        self.steering_queue.deinit(self.gpa);
        self.runtime.deinit();
        perf_trace.report(self.io, self.trace_perf, "quit.agent", phase_started);
        phase_started = perf_trace.now(self.io);
        if (self.extension_host) |*host| {
            host.shutdown() catch {};
            host.deinit();
        }
        perf_trace.report(self.io, self.trace_perf, "quit.extension_host", phase_started);
        phase_started = perf_trace.now(self.io);
        self.audit_sink.deinit();
        for (self.native_modules[0..self.native_loaded]) |*module| {
            module.close() catch {
                self.retained_native_warning = true;
            };
        }
        self.tool_set.deinit();
        self.bg_wake_interrupt.deinit(self.io);
        skills.freeSkills(self.arena.allocator(), self.discovered_skills);
        self.clearSessionMcpServers();
        for (self.mcp_clients[0..self.mcp_started]) |*client| client.deinit();
        perf_trace.report(self.io, self.trace_perf, "quit.mcp", phase_started);
        phase_started = perf_trace.now(self.io);
        self.store.deinit();
        perf_trace.report(self.io, self.trace_perf, "quit.session_store", phase_started);
        phase_started = perf_trace.now(self.io);
        self.http_pool.deinit();
        perf_trace.report(self.io, self.trace_perf, "quit.http_pool", phase_started);
        self.model_storage.release();
        self.arena.deinit();
        perf_trace.report(trace_io, trace_enabled, "quit.total", total_started);
        self.gpa.destroy(self);
    }

    pub fn pluginDiagnostic(self: *Harness, worker: *const plugins.Worker, phase: []const u8, err: anyerror) void {
        harness_plugins.pluginDiagnostic(self, worker, phase, err);
    }

    fn openPluginScope(self: *Harness, reason: []const u8) void {
        harness_plugins.openPluginScope(self, reason);
    }

    pub fn applyPluginContext(self: *Harness, reason: []const u8) !void {
        return harness_plugins.applyPluginContext(self, reason);
    }

    pub fn hasBlockRenderer(self: *const Harness) bool {
        return harness_plugins.hasBlockRenderer(self);
    }

    pub fn renderBlock(
        self: *Harness,
        a: std.mem.Allocator,
        kind: []const u8,
        lang: []const u8,
        content: []const u8,
        width: usize,
        color_mode: []const u8,
        theme_name: []const u8,
    ) !?[]u8 {
        return harness_plugins.renderBlock(self, a, kind, lang, content, width, color_mode, theme_name);
    }

    fn closePluginScope(self: *Harness, reason: []const u8) void {
        harness_plugins.closePluginScope(self, reason);
    }

    pub fn replacePluginScope(self: *Harness, reason: []const u8) void {
        harness_plugins.replacePluginScope(self, reason);
    }

    pub const PluginSessionStart = harness_plugins.PluginSessionStart;
    pub const PluginCommandInfo = harness_plugins.PluginCommandInfo;
    pub const PluginCommandIterator = harness_plugins.PluginCommandIterator;

    pub fn endExternalPluginSession(self: *Harness, reason: ?PluginSessionStart) void {
        harness_plugins.endExternalPluginSession(self, reason);
    }

    pub fn beginAcpPluginSession(self: *Harness, reason: PluginSessionStart, client: plugins.AcpContext) void {
        harness_plugins.beginAcpPluginSession(self, reason, client);
    }

    pub fn pluginCommands(self: *const Harness) PluginCommandIterator {
        return harness_plugins.pluginCommands(self);
    }

    fn closePlugins(self: *Harness) void {
        harness_plugins.closePlugins(self);
    }

    pub fn runPluginCommand(self: *Harness, a: std.mem.Allocator, name: []const u8, args: []const u8, cancel: ?zpi.model.Cancel, progress: ?plugins.Worker.Progress) !agent.ToolResult {
        return harness_plugins.runPluginCommand(self, a, name, args, cancel, progress);
    }

    fn bgWakeErased(context: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(context));
        self.bg_wake_interrupt.trigger();
    }

    fn subagentWakeErased(context: ?*anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(context orelse return));
        self.bg_wake_interrupt.trigger();
    }

    pub fn sessionTitle(self: *const Harness) ?[]const u8 {
        return self.store.title;
    }

    pub fn renameSession(self: *Harness, raw_title: []const u8) ![]const u8 {
        return self.store.setTitle(raw_title);
    }

    pub fn formatPluginsStatusAlloc(self: *const Harness, a: std.mem.Allocator) ![]u8 {
        return harness_status.formatPluginsStatusAlloc(self, a);
    }

    pub fn formatSkillsStatusAlloc(self: *const Harness, a: std.mem.Allocator) ![]u8 {
        return harness_status.formatSkillsStatusAlloc(self, a);
    }

    pub fn formatMcpStatusAlloc(self: *const Harness, a: std.mem.Allocator, probe: bool) ![]u8 {
        return harness_status.formatMcpStatusAlloc(self, a, probe);
    }

    pub fn bgRunningCount(self: *const Harness) usize {
        const bg_count = if (self.tool_set.bg_manager) |mgr| mgr.runningCount() else 0;
        return bg_count + self.subagent_manager.runningCount();
    }

    pub fn requestBashDetach(self: *Harness) bool {
        return self.tool_set.requestBashDetach();
    }

    pub fn bgStatusText(self: *const Harness, allocator: std.mem.Allocator, task_id: ?[]const u8) ![]u8 {
        if (self.tool_set.bg_manager) |mgr| return try mgr.formatStatusAlloc(allocator, task_id);
        return try allocator.dupe(u8, "Background tasks unavailable.");
    }

    /// Unified `/jobs` command handler covering both shell background tasks
    /// (`bg_manager`) and async background subagents (`subagent_manager`).
    /// Subcommands:
    ///   /jobs [list|<id>]
    ///   /jobs run <command>
    ///   /jobs logs <id> [lines]
    ///   /jobs kill <id|all>
    ///   /jobs clear
    pub fn runJobsCommand(self: *Harness, a: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        return harness_status.runJobsCommand(self, a, raw_arg);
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
        try candidates.append(allocator, .{ .name = "exit_plan", .builtin = true });
        if (self.skills_prompt_summary.effective_mode == .tiered) {
            try candidates.append(allocator, .{ .name = "skill_search", .builtin = true });
        }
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

    pub fn activeServingStatus(self: *Harness) StatusSummary {
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        const sel = self.activeServingSelection();
        return .{
            .provider = sel.provider,
            .model = sel.model,
            .api = sel.api,
            .thinking_level = self.thinking_level,
            .cwd = self.cwd,
            .context_window = sel.context_window,
            .cost = sel.cost,
            .hide_thinking_block = self.settings.hide_thinking_block,
            .quiet_startup = self.settings.quiet_startup,
        };
    }

    fn activeServingSelection(self: *const Harness) Selection {
        if (self.fallback_state) |fb| return fb.selection;
        return self.selection;
    }

    pub fn statusSummary(self: *Harness) StatusSummary {
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        return self.statusSummaryLocked();
    }

    fn statusSummaryLocked(self: *const Harness) StatusSummary {
        return .{
            .provider = self.selection.provider,
            .model = self.selection.model,
            .api = self.selection.api,
            .thinking_level = self.thinking_level,
            .cwd = self.cwd,
            .context_window = self.selection.context_window,
            .cost = self.selection.cost,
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
            .sandbox_summary = self.sandbox_summary,
            .sandbox_degraded = self.sandbox_degraded,
        };
    }

    pub fn slashCommands(self: *const Harness, allocator: std.mem.Allocator) ![][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |cmd| allocator.free(cmd);
            list.deinit(allocator);
        }
        for (self.discovered_skills) |skill| {
            if (!skill.user_invocable) continue;
            try list.append(allocator, try allocator.print("/skill:{s}", .{skill.name}));
        }
        for (self.discovered_templates) |tmpl| {
            try list.append(allocator, try std.fmt.allocPrint(allocator, "/{s}", .{tmpl.name}));
        }
        for (self.discovered_mcp_prompts) |p| {
            try list.append(allocator, try std.fmt.allocPrint(allocator, "/{s}", .{p.command_name}));
        }
        var commands = self.pluginCommands();
        while (commands.next()) |command| try list.append(allocator, try allocator.dupe(u8, command.name));
        return list.toOwnedSlice(allocator);
    }

    fn sessionConfig(selection: Selection, thinking: zpi.model.ThinkingLevel, explicit: bool) zpi.session.SessionConfig {
        return .{ .provider = selection.provider, .model = selection.model, .thinking = thinking, .explicit_thinking = explicit };
    }

    fn loadSavedSelection(self: *Harness, a: std.mem.Allocator, saved: zpi.session.SessionConfig) !Selection {
        return config.load(a, self.io, self.environ, .{
            .provider = saved.provider,
            .model = saved.model,
            .literal_model = true,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .override_for_provider = self.override_provider,
            .models_file = self.models_file,
        });
    }

    pub fn switchModel(self: *Harness, arg: []const u8) !SwitchModelResult {
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        const list_all = std.mem.eql(u8, arg, "--all");
        if (arg.len == 0 or list_all or std.mem.eql(u8, arg, "--list")) {
            var list_arena = std.heap.ArenaAllocator.init(self.gpa);
            errdefer list_arena.deinit();
            const choices = try config.listModelsFiltered(list_arena.allocator(), self.io, self.environ, self.models_file, .{
                .hide_builtin_models = self.settings.hide_builtin_models,
                .include_all_builtin = list_all,
                .active_provider = self.selection.provider,
                .active_model = self.selection.model,
            });
            return .{ .listed = .{
                .active_provider = try list_arena.allocator().dupe(u8, self.selection.provider),
                .active_model = try list_arena.allocator().dupe(u8, self.selection.model),
                .active_api = self.selection.api,
                .thinking_level = self.thinking_level,
                .choices = choices,
                .arena = list_arena,
            } };
        }
        return .{ .switched = try self.changeModelLocked(arg) };
    }

    /// Call between main turns. Reload only the current literal route, keeping
    /// startup settings, trust decisions, overrides and explicit thinking.
    pub fn reloadModels(self: *Harness) !StatusSummary {
        if (self.runtime.running) return error.AgentBusy;
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        return self.changeModelLocked(null);
    }

    /// Caller owns the text. Status never reads disk or displays secrets or URLs.
    pub fn reloadStatusAlloc(self: *Harness, a: std.mem.Allocator, pending: bool) ![]u8 {
        const snap = self.snapshotModelConfig();
        defer snap.deinit();
        return a.print("Model: {s}/{s} ({s}, thinking: {s})\n" ++
            "Models source: {s}\nCLI overrides: endpoint={s}, api-key={s}\n" ++
            "Reload: {s}models and credentials only. Restart for settings or environment changes.\n", .{
            snap.selection.provider,
            snap.selection.model,
            @tagName(snap.selection.api),
            @tagName(snap.thinking_level),
            config.modelsSource(self.environ, self.models_file).label(),
            if (self.endpoint_override != null) "set" else "unset",
            if (self.api_key_override != null) "set" else "unset",
            if (pending) "pending after this turn, " else "",
        });
    }

    fn changeModelLocked(self: *Harness, reference: ?[]const u8) !StatusSummary {
        const storage = try ModelStorage.create(self.gpa);
        errdefer storage.release();
        const a = storage.arena.allocator();
        const reload = reference == null;
        var next_selection = try config.load(a, self.io, self.environ, .{
            .provider = if (reload) self.selection.provider else null,
            .literal_model = reload,
            .model = reference orelse self.selection.model,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .override_for_provider = self.override_provider,
            .models_file = self.models_file,
            .default_provider = self.selection.provider,
            .strict_auth = reload,
        });
        if (reload) {
            if (!std.mem.eql(u8, next_selection.provider, self.selection.provider)) return error.ProviderNotConfigured;
            const uri = std.Uri.parse(next_selection.endpoint) catch return error.InvalidEndpoint;
            if (uri.host == null or uri.user != null or uri.password != null or
                (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http"))) return error.InvalidEndpoint;
            if (!self.explicit_thinking) next_selection.thinking_suffix = self.selection.thinking_suffix;
        }
        const next_thinking = next_selection.thinking_suffix orelse
            (if (self.explicit_thinking)
                self.thinking_level
            else
                (try self.settings.thinkingFor(a, next_selection.provider, next_selection.model)) orelse
                    next_selection.default_thinking_level orelse
                    .off);
        const next_compaction = try self.settings.compactionFor(a, next_selection.provider, next_selection.model);
        try self.store.setSessionConfig(sessionConfig(next_selection, next_thinking, self.explicit_thinking));
        const previous = self.model_storage;
        defer previous.release();
        self.model_storage = storage;
        self.selection = next_selection;
        self.thinking_level = next_thinking;
        self.compaction_settings = next_compaction;
        self.usage_anchor = null;
        self.syncClients();
        return self.statusSummaryLocked();
    }

    pub const ModelSnapshot = struct {
        storage: *ModelStorage,
        selection: Selection,
        thinking_level: zpi.model.ThinkingLevel,
        explicit_thinking: bool,
        compaction_settings: zpi.compaction.Settings,

        pub fn deinit(self: ModelSnapshot) void {
            self.storage.release();
        }
    };

    /// Retains the model, including credentials, across reloads. Call deinit once.
    pub fn snapshotModelConfig(self: *Harness) ModelSnapshot {
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        _ = self.model_storage.refs.fetchAdd(1, .monotonic);
        return .{
            .storage = self.model_storage,
            .selection = self.selection,
            .thinking_level = self.thinking_level,
            .explicit_thinking = self.explicit_thinking,
            .compaction_settings = self.compaction_settings,
        };
    }

    pub fn setThinking(self: *Harness, arg: []const u8) !zpi.model.ThinkingLevel {
        self.model_mutex.lockUncancelable(self.io);
        defer self.model_mutex.unlock(self.io);
        if (arg.len == 0) return self.thinking_level;
        const level = zpi.model.ThinkingLevel.parse(arg) orelse return error.InvalidThinkingLevel;
        try self.store.setSessionConfig(sessionConfig(self.selection, level, true));
        self.thinking_level = level;
        self.explicit_thinking = true;
        self.syncClients();
        return level;
    }

    pub fn cycleThinking(self: *Harness) !zpi.model.ThinkingLevel {
        const next = self.statusSummary().thinking_level.next();
        return self.setThinking(@tagName(next));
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
        return self.newSessionInternal(false);
    }

    /// Create and immediately materialize the new session file before swapping
    /// active harness state, so storage errors leave the prior session intact.
    pub fn newSessionMaterialized(self: *Harness) !StatusSummary {
        return self.newSessionInternal(true);
    }

    fn newSessionInternal(self: *Harness, materialize: bool) !StatusSummary {
        if (self.runtime.running) return error.AgentBusy;
        // A deferred plugin session may already have in-memory system entries.
        if (self.store.pending_create and (self.plugin_count > 0 or self.store.entries.items.len == 0)) {
            if (materialize and self.store.file_path != null) try self.store.ensureMaterialized();
            self.expireSessionGrants();
            self.todo_store.clear(self.io, self.gpa);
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
        staged.observation_masking = self.runtime.observation_masking;
        staged.compaction_hook = self.runtime.compaction_hook;
        staged.steering_hook = self.runtime.steering_hook;
        staged.fallback_hook = self.runtime.fallback_hook;
        staged.before_tool_context = self;
        staged.before_tool_execute = beforeToolExecuteErased;
        staged.before_tool_gate = beforeToolGateErased;
        staged.after_tool_execute = afterToolExecuteErased;
        staged.tool_result_filter = filterToolResultErased;
        staged.on_turn_stop = onTurnStopErased;
        staged.on_stop_validate = onStopValidateErased;
        const fresh_base = if (self.project_context) |ctx_text|
            try system_prompt.compose(a, self.new_session_system_prompt, &.{ctx_text})
        else
            self.new_session_system_prompt;
        try staged.append(.{ .role = .system, .content = &.{.{ .text = fresh_base }} });
        _ = try next.appendMessage(staged.messages.items[0]);
        try self.attachSkills(&staged);
        if (materialize and next.file_path != null) try next.ensureMaterialized();
        self.runtime.deinit();
        self.store.deinit();
        self.store = next;
        self.runtime = staged;
        {
            self.model_mutex.lockUncancelable(self.io);
            defer self.model_mutex.unlock(self.io);
            self.refreshPromptCacheKey();
            self.syncClients();
        }
        if (self.plugin_context_prompt) |old| {
            self.gpa.free(old);
            self.plugin_context_prompt = null;
        }
        self.expireSessionGrants();
        self.usage_anchor = null;
        self.context_store.clear();
        self.todo_store.clear(self.io, self.gpa);
        self.steering_mutex.lockUncancelable(self.io);
        for (self.steering_queue.items) |item| self.gpa.free(item.text);
        self.steering_queue.clearRetainingCapacity();
        self.steering_mutex.unlock(self.io);
        if (!self.external_plugin_sessions) self.replacePluginScope("new");
        self.goal_mutex.lockUncancelable(self.io);
        self.goal_record.deinit(self.gpa);
        self.goal_mutex.unlock(self.io);
        self.checkpoint_mutex.lockUncancelable(self.io);
        self.checkpoints.clear(self.gpa);
        self.checkpoint_mutex.unlock(self.io);
        self.resetSessionUsageKeepingInvocationCost();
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

        var phase_started = perf_trace.now(self.io);
        var next_store = try zpi.session.Store.openForWorkspaceStaged(self.gpa, self.io, resolved, cwd);
        perf_trace.report(self.io, self.trace_perf, "resume.session_open_parse", phase_started);
        phase_started = perf_trace.now(self.io);
        var installed = false;
        errdefer if (!installed) next_store.deinit();

        const saved = next_store.session_config;
        phase_started = perf_trace.now(self.io);
        const storage = if (saved != null) try ModelStorage.create(self.gpa) else null;
        errdefer if (!installed) {
            if (storage) |staged_storage| staged_storage.release();
        };
        const selection = if (saved) |value| self.loadSavedSelection(storage.?.arena.allocator(), value) catch |err| {
            perf_trace.report(self.io, self.trace_perf, "resume.model_selection", phase_started);
            return err;
        } else self.selection;
        perf_trace.report(self.io, self.trace_perf, "resume.model_selection", phase_started);
        phase_started = perf_trace.now(self.io);
        const next_compaction = if (saved != null)
            try self.settings.compactionFor(storage.?.arena.allocator(), selection.provider, selection.model)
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
        staged.observation_masking = self.runtime.observation_masking;
        staged.compaction_hook = self.runtime.compaction_hook;
        staged.steering_hook = self.runtime.steering_hook;
        staged.fallback_hook = self.runtime.fallback_hook;
        staged.before_tool_context = self;
        staged.before_tool_execute = beforeToolExecuteErased;
        staged.before_tool_gate = beforeToolGateErased;
        staged.after_tool_execute = afterToolExecuteErased;
        staged.tool_result_filter = filterToolResultErased;
        staged.on_turn_stop = onTurnStopErased;
        staged.on_stop_validate = onStopValidateErased;

        try loadStoredMessages(&staged, projected);
        if (staged.messages.items.len == 0) {
            try staged.append(.{ .role = .system, .content = &.{.{ .text = self.default_system_prompt }} });
            _ = try next_store.appendMessage(staged.messages.items[0]);
        }
        try self.attachSkills(&staged);
        perf_trace.report(self.io, self.trace_perf, "resume.restore_runtime", phase_started);

        phase_started = perf_trace.now(self.io);
        self.runtime.deinit();
        self.store.deinit();
        self.store = next_store;
        self.store.flushTail() catch {};
        self.runtime = staged;
        {
            self.model_mutex.lockUncancelable(self.io);
            defer self.model_mutex.unlock(self.io);
            self.refreshPromptCacheKey();
            if (saved) |value| {
                const previous = self.model_storage;
                defer previous.release();
                self.model_storage = storage.?;
                self.selection = selection;
                self.thinking_level = value.thinking;
                self.explicit_thinking = value.explicit_thinking;
                self.compaction_settings = next_compaction;
            }
            self.syncClients();
        }
        perf_trace.report(self.io, self.trace_perf, "resume.replace_runtime", phase_started);
        phase_started = perf_trace.now(self.io);
        self.expireSessionGrants();
        self.usage_anchor = null;
        self.context_store.clear();
        self.todo_store.clear(self.io, self.gpa);
        self.loadPersistedCheckpoints();
        self.resetSessionUsageKeepingInvocationCost();
        installed = true;
        if (self.plugin_context_prompt) |old| {
            self.gpa.free(old);
            self.plugin_context_prompt = null;
        }
        if (!self.external_plugin_sessions) self.replacePluginScope("resume");
        try self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased });
        perf_trace.report(self.io, self.trace_perf, "resume.plugin_reconcile", phase_started);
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
        return harness_tree.entryAt(&self.store, index);
    }

    pub fn treePage(self: *const Harness, end_index: usize) !TreePage {
        return harness_tree.page(self.gpa, &self.store, end_index);
    }

    pub fn runTreeCommand(self: *Harness, args: []const u8) !TreeCommandResult {
        return harness_tree.runCommand(self, args, loadStoredMessages);
    }

    pub fn sessionStats(self: *const Harness) !SessionStats {
        return self.sessionStatsForModel(self.selection, self.thinking_level);
    }

    /// Model names borrow from the caller's selection.
    pub fn sessionStatsForModel(self: *const Harness, selection: Selection, thinking: zpi.model.ThinkingLevel) !SessionStats {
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
        const est = (zpi.context_budget.estimateAnchoredInputTokens(self.gpa, self.runtime.messages.items, defs, self.usage_anchor) catch zpi.context_budget.AnchoredEstimate{ .tokens = 0, .anchored = false }).tokens;
        return .{
            .file_path = self.store.file_path,
            .provider = selection.provider,
            .model = selection.model,
            .api = selection.api,
            .thinking_level = thinking,
            .total_messages = total,
            .user_messages = users,
            .assistant_messages = assistants,
            .tool_calls = tool_calls,
            .tool_results = tool_results,
            .active_leaf = self.store.active_leaf,
            .context_tokens_estimate = est,
            .context_window = selection.context_window,
        };
    }

    pub fn reloadAuth(self: *Harness) !void {
        _ = try self.reloadModels();
    }

    pub fn modelCost(self: *const Harness) ?ModelCost {
        return self.selection.cost;
    }

    pub fn contextSummary(self: *const Harness) !ContextSummary {
        return self.contextSummaryForModel(self.selection);
    }

    /// Model names borrow from the caller's selection.
    pub fn contextSummaryForModel(self: *const Harness, selection: Selection) !ContextSummary {
        const defs = try self.gpa.alloc(zpi.model.ToolDefinition, self.enabled_tools.len);
        defer self.gpa.free(defs);
        for (self.enabled_tools, defs) |tool, *def| def.* = tool.definition;
        const breakdown = try zpi.context_budget.estimateBreakdown(self.gpa, self.runtime.messages.items, defs);
        const anchored_est = try zpi.context_budget.estimateAnchoredInputTokens(self.gpa, self.runtime.messages.items, defs, self.usage_anchor);
        const proj_tok: u64 = if (self.project_context) |ctx| (zpi.context_budget.estimateTextTokens(ctx) catch 0) else 0;
        const skills_tok: u64 = if (self.skills_prompt.len > 0) (zpi.context_budget.estimateTextTokens(self.skills_prompt) catch 0) else 0;
        return .{
            .provider = selection.provider,
            .model = selection.model,
            .context_window = selection.context_window,
            .breakdown = breakdown,
            .effective_tokens = anchored_est.tokens,
            .anchored = anchored_est.anchored,
            .anchored_messages = if (anchored_est.anchored) self.usage_anchor.?.message_count else 0,
            .project_context_tokens = proj_tok,
            .skills_tokens = skills_tok,
        };
    }

    pub fn currentSessionGeneration(self: *Harness) u64 {
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        return self.session_generation;
    }

    fn currentSessionGenerationErased(parent: *anyopaque) u64 {
        const self: *Harness = @ptrCast(@alignCast(parent));
        return self.currentSessionGeneration();
    }

    pub fn recordSubagentUsageWithSelection(self: *Harness, sel: Selection, usage: zpi.model.Usage, requests: usize) void {
        self.recordSubagentUsageForGeneration(self.currentSessionGeneration(), sel, usage, requests);
    }

    pub fn recordSubagentUsageForGeneration(self: *Harness, launched_generation: u64, sel: Selection, usage: zpi.model.Usage, requests: usize) void {
        if (requests == 0 and !hasBillableUsage(usage)) return;
        const active = self.snapshotModelConfig();
        defer active.deinit();
        const diff_model = !std.mem.eql(u8, sel.provider, active.selection.provider) or
            !std.mem.eql(u8, sel.model, active.selection.model);
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        if (self.session_generation != launched_generation) {
            if (sel.cost) |pricing| {
                self.invocation_prior_usd += pricing.estimateUsdForApiWith1h(
                    sel.api,
                    usage.input_tokens,
                    usage.output_tokens,
                    usage.cache_read_tokens,
                    usage.cache_write_tokens,
                    usage.cache_write_1h_tokens,
                );
            }
            return;
        }
        self.subagent_summary.add(sel.api, sel.cost, usage, requests, diff_model);
    }

    pub fn recordCompactionUsageWithSelection(self: *Harness, sel: Selection, usage: zpi.model.Usage, requests: usize) void {
        if (requests == 0 and !hasBillableUsage(usage)) return;
        const active = self.snapshotModelConfig();
        defer active.deinit();
        const diff_model = !std.mem.eql(u8, sel.provider, active.selection.provider) or
            !std.mem.eql(u8, sel.model, active.selection.model);
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        self.compaction_summary.add(sel.api, sel.cost, usage, requests, diff_model);
    }

    pub fn subagentUsageSummary(self: *Harness) RoutedUsageSummary {
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        return self.subagent_summary;
    }

    pub fn compactionUsageSummary(self: *Harness) RoutedUsageSummary {
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        return self.compaction_summary;
    }

    fn resetSessionUsageKeepingInvocationCost(self: *Harness) void {
        const active = self.snapshotModelConfig();
        defer active.deinit();
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        const snap = self.usage_tracker.snapshot(active.selection.provider, active.selection.model, active.selection.api);
        self.invocation_prior_usd += snap.primary.estimated_usd + snap.fallback.estimated_usd +
            self.subagent_summary.estimated_usd + self.compaction_summary.estimated_usd;
        self.usage_tracker.reset();
        self.subagent_summary = .{};
        self.compaction_summary = .{};
        self.session_generation +%= 1;
    }

    pub fn totalEstimatedCostUsd(self: *Harness) f64 {
        const active = self.snapshotModelConfig();
        defer active.deinit();
        self.subagent_usage_mutex.lockUncancelable(self.io);
        defer self.subagent_usage_mutex.unlock(self.io);
        const snap = self.usage_tracker.snapshot(active.selection.provider, active.selection.model, active.selection.api);
        return self.invocation_prior_usd +
            snap.primary.estimated_usd +
            snap.fallback.estimated_usd +
            self.subagent_summary.estimated_usd +
            self.compaction_summary.estimated_usd;
    }

    pub fn isTimedOut(self: *const Harness) bool {
        return if (self.timeout_triggered) |flag| flag.load(.acquire) else false;
    }

    pub fn checkExecutionBudget(self: *Harness) !void {
        if (self.isTimedOut()) return error.ExecutionTimeout;
        if (self.subagent_manager.pendingFailStopError(self.io)) |err| return err;
        if (self.max_cost_usd) |limit| {
            if (self.totalEstimatedCostUsd() >= limit) return error.CostBudgetExceeded;
        }
    }

    fn checkBudgetErased(context: ?*anyopaque) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        return self.checkExecutionBudget();
    }

    fn runChildErased(parent: *anyopaque, ctx: agent.ToolContext, request: subagent.Request, sink: agent.Sink) anyerror!subagent.ChildOutput {
        const self: *Harness = @ptrCast(@alignCast(parent));
        return harness_child.runChild(self, ctx, request, sink, loadStoredMessages);
    }

    pub fn configureSecurity(self: *Harness, runtime: *agent.Agent) void {
        runtime.fail_stop_on_denial = self.deny_permissions;
        runtime.budget_context = self;
        runtime.check_budget = checkBudgetErased;
        if (self.security_policy.mode == .compatibility and !self.audit_sink.enabled() and self.security_policy.grants.len == 0) return;
        runtime.security_context = self;
        runtime.authorize_tool = authorizeToolErased;
        runtime.authorize_url = authorizeUrlErased;
        runtime.audit_tool_outcome = auditToolOutcomeErased;
    }

    pub fn authorizeToolErased(context: ?*anyopaque, tool: agent.Tool, tool_context: agent.ToolContext, arguments: std.json.Value, authorization: *?zpi.security.Authorization) anyerror!void {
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

    pub fn expireSessionGrants(self: *Harness) void {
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

    fn saveUserApprovalRuleLocked(self: *Harness, new_grant: zpi.security.Grant) !void {
        if (self.deny_permissions) return;
        try harness_security.saveUserApprovalRule(self.gpa, self.io, self.host_cwd, self.environ, new_grant);
    }

    pub fn auditToolOutcomeErased(context: ?*anyopaque, tool: agent.Tool, authorization: ?zpi.security.Authorization, outcome: zpi.security.Outcome) anyerror!void {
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
        if (self.session_mode != .default) return error.HostCommandBlockedByMode;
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
        return harness_goal.goalStatusText(self, allocator);
    }

    pub fn runGoal(self: *Harness, spec: goal.Spec, images: []const zpi.model.Image) !SubmitResult {
        return harness_goal.runGoal(self, spec, images);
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

    pub fn submitTextAndImagesMessage(self: *Harness, effective: []const u8, images: []const zpi.model.Image) !SubmitResult {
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
        return harness_callbacks.beforeToolExecuteErased(context, tool, tool_ctx, arguments);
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

    fn staticSystemPrefix(self: *const Harness) ?[]const u8 {
        if (self.static_system_prompt.len > 0) return self.static_system_prompt;
        if (self.default_system_prompt.len > 0) return self.default_system_prompt;
        return null;
    }

    fn beforeToolGateErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value) anyerror!?agent.ToolResult {
        return harness_callbacks.beforeToolGateErased(context, tool, tool_ctx, arguments);
    }

    fn afterToolExecuteErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value, result: agent.ToolResult) anyerror!?[]const u8 {
        return harness_callbacks.afterToolExecuteErased(context, tool, tool_ctx, arguments, result);
    }

    fn codeModeGetSandboxErased(context: *anyopaque) zpi.sandbox.Config {
        return harness_callbacks.codeModeGetSandboxErased(context);
    }

    fn codeModeListToolsErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]zpi.code_mode.ToolSummary {
        return harness_callbacks.codeModeListToolsErased(context, allocator);
    }

    fn codeModeCallToolErased(context: *anyopaque, tool_ctx: agent.ToolContext, name: []const u8, arguments: std.json.Value) anyerror!zpi.code_mode.BridgeCallResult {
        return harness_callbacks.codeModeCallToolErased(context, tool_ctx, name, arguments);
    }

    fn filterToolResultErased(context: ?*anyopaque, tool: agent.Tool, tool_ctx: agent.ToolContext, arguments: std.json.Value, result: agent.ToolResult) anyerror!?agent.ToolResult {
        return harness_callbacks.filterToolResultErased(context, tool, tool_ctx, arguments, result);
    }

    pub const ToolTokenBucket = struct {
        name: []const u8,
        tokens: u64 = 0,
        calls: usize = 0,
    };

    pub fn toolContextBreakdownAlloc(self: *const Harness, allocator: std.mem.Allocator) ![]ToolTokenBucket {
        var buckets: std.ArrayList(ToolTokenBucket) = .empty;
        errdefer buckets.deinit(allocator);
        for (self.runtime.messages.items) |msg| {
            if (msg.role != .tool_result) continue;
            const name = msg.tool_name orelse "tool";
            var tok: u64 = 0;
            for (msg.content) |part| switch (part) {
                .text => |t| tok +|= zpi.context_budget.estimateTextTokens(t) catch (t.len / 4),
                .image => tok +|= 1372,
                else => {},
            };
            var found = false;
            for (buckets.items) |*b| {
                if (std.mem.eql(u8, b.name, name)) {
                    b.tokens +|= tok;
                    b.calls += 1;
                    found = true;
                    break;
                }
            }
            if (!found) {
                try buckets.append(allocator, .{ .name = name, .tokens = tok, .calls = 1 });
            }
        }
        @import("sort").slice(ToolTokenBucket, buckets.items, struct {
            fn greater(lhs: ToolTokenBucket, rhs: ToolTokenBucket) bool {
                if (lhs.tokens != rhs.tokens) return lhs.tokens > rhs.tokens;
                if (lhs.calls != rhs.calls) return lhs.calls > rhs.calls;
                return std.mem.lessThan(u8, lhs.name, rhs.name);
            }
        }.greater);
        return buckets.toOwnedSlice(allocator);
    }

    pub fn contextModeStats(self: *Harness) zpi.context_store.Stats {
        return self.context_store.stats();
    }

    pub fn setContextMode(self: *Harness, mode: zpi.context_store.Mode) void {
        self.context_store.setMode(mode);
    }

    pub fn clearContextStore(self: *Harness) void {
        self.context_store.clear();
    }

    pub fn listContextEntriesAlloc(self: *Harness, allocator: std.mem.Allocator) ![]zpi.context_store.EntrySummary {
        return self.context_store.listSummariesAlloc(allocator);
    }

    pub fn freeContextEntries(allocator: std.mem.Allocator, items: []zpi.context_store.EntrySummary) void {
        zpi.context_store.ContextStore.freeSummaries(allocator, items);
    }

    pub fn observationMaskingStats(self: *const Harness) struct { enabled: bool, masked_count: usize, images_pruned: usize, bytes_saved: usize } {
        return .{
            .enabled = self.runtime.observation_masking.enabled,
            .masked_count = self.runtime.last_masked_tool_results,
            .images_pruned = self.runtime.last_masked_images,
            .bytes_saved = self.runtime.last_masked_bytes_saved,
        };
    }

    fn onStopValidateErased(context: ?*anyopaque, allocator: std.mem.Allocator, attempt: usize) anyerror!?[]u8 {
        return harness_callbacks.onStopValidateErased(context, allocator, attempt);
    }

    fn onTurnStopErased(context: ?*anyopaque) anyerror!void {
        return harness_callbacks.onTurnStopErased(context);
    }

    pub fn setAskUserCallback(self: *Harness, context: ?*anyopaque, cb: ?plan_tools.AskUserFn) void {
        self.ask_ctx.ask_context = context;
        self.ask_ctx.ask_fn = cb;
    }

    pub fn setPlanApprovalCallback(self: *Harness, context: ?*anyopaque, cb: ?plan_tools.PlanApprovalFn) void {
        if (self.deny_permissions) {
            self.exit_plan_ctx.approve_context = null;
            self.exit_plan_ctx.approve_fn = null;
            if (self.session_mode == .plan) self.activateToolsForMode();
            return;
        }
        self.exit_plan_ctx.approve_context = context;
        self.exit_plan_ctx.approve_fn = cb;
        if (self.session_mode == .plan) self.activateToolsForMode();
    }

    /// Auto-deny policy for unsandboxed bash escalation under `--permission-mode deny`
    /// or `--unattended`: record the denial in the audit sink (when enabled) and
    /// fail-stop through `CapabilityDenied`.
    fn denyEscalation(self: *Harness) !bool {
        _ = self.audit_sink.append(.{
            .event = .authorization,
            .parent_id = null,
            .source = .builtin_tool,
            .capability = .process_exec,
            .target_kind = .command,
            .mode = self.security_policy.mode,
            .decision = .deny,
            .outcome = .denied,
            .policy_source = .validation,
            .reason = if (self.unattended) "unattended-escalation-denied" else "permission-mode-deny",
        }) catch return error.CapabilityDenied;
        return error.CapabilityDenied;
    }

    fn denyEscalationErased(context: *anyopaque, a: std.mem.Allocator, io: std.Io, command: []const u8, cancel: ?zpi.model.Cancel) anyerror!bool {
        _ = a;
        _ = io;
        _ = command;
        _ = cancel;
        const self: *Harness = @ptrCast(@alignCast(context));
        return self.denyEscalation();
    }

    /// Subagents have no interactive escalation channel. When auto-deny is active,
    /// route `unsandboxed: true` attempts to the same fail-stop callback as the parent.
    pub fn configureSubagentToolSet(self: *Harness, tools: *zpi.tools.ToolSet) void {
        tools.setUnsandboxedEscalationAllowed(false);
        if (self.deny_permissions) tools.setUnsandboxedBashCallback(self, denyEscalationErased);
    }

    pub fn setPathAccessCallback(self: *Harness, ctx: ?*anyopaque, cb: ?zpi.tools.PathAccessCallback) void {
        if (self.deny_permissions) {
            self.tool_set.setPathAccessCallback(null, null);
            return;
        }
        self.tool_set.setPathAccessCallback(ctx, cb);
    }

    /// Returns true if the session security policy permits interactive one-shot
    /// unsandboxed bash confirmation (strictly forbidden in secure mode,
    /// `--require-sandbox`, `--permission-mode deny`, or unattended sessions).
    pub fn canEscalateUnsandboxedBash(self: *const Harness) bool {
        if (self.security_policy.mode == .secure) return false;
        if (self.require_sandbox or self.deny_permissions) return false;
        return true;
    }

    /// Returns true if one-shot unsandboxed bash confirmation is both allowed by
    /// policy and currently meaningful (OS sandboxing is active).
    pub fn canRequestUnsandboxedBash(self: *const Harness) bool {
        return self.canEscalateUnsandboxedBash() and self.sandbox.isConfined();
    }

    pub fn setUnsandboxedBashCallback(self: *Harness, ctx: ?*anyopaque, cb: ?zpi.tools.UnsandboxedBashCallback) void {
        if (self.deny_permissions) {
            // `--permission-mode deny` / `--unattended` permanently route
            // unsandboxed escalation attempts to the auto-deny fail-stop hook.
            self.tool_set.setUnsandboxedBashCallback(self, denyEscalationErased);
            return;
        }
        self.tool_set.setUnsandboxedBashCallback(ctx, cb);
    }

    pub fn enableFullAccess(self: *Harness) !void {
        return harness_sandbox.enableFullAccess(self);
    }

    pub fn setSandboxMode(self: *Harness, mode: zpi.sandbox.Mode) !void {
        return harness_sandbox.setSandboxMode(self, mode);
    }

    pub fn resolveGrantDirectory(self: *Harness, a: std.mem.Allocator, raw_path: []const u8, allow_missing: bool) ![]u8 {
        return harness_sandbox.resolveGrantDirectory(self, a, raw_path, allow_missing);
    }

    pub fn grantSandboxPath(self: *Harness, a: std.mem.Allocator, canonical_dir: []const u8, write_access: bool) ![]u8 {
        return harness_sandbox.grantSandboxPath(self, a, canonical_dir, write_access);
    }

    pub fn revokeSandboxPath(self: *Harness, canonical_dir: []const u8) !bool {
        return harness_sandbox.revokeSandboxPath(self, canonical_dir);
    }

    pub fn formatSandboxStatusAlloc(self: *Harness, a: std.mem.Allocator) ![]u8 {
        return harness_sandbox.formatSandboxStatusAlloc(self, a);
    }

    pub fn formatSettingsStatusAlloc(self: *Harness, a: std.mem.Allocator) ![]u8 {
        return harness_sandbox.formatSettingsStatusAlloc(self, a);
    }

    pub fn isPlanModeSafeTool(tool: agent.Tool) bool {
        return harness_sandbox.isPlanModeSafeTool(tool);
    }

    pub fn isReadOnlyModeSafeTool(tool: agent.Tool) bool {
        return harness_sandbox.isReadOnlyModeSafeTool(tool);
    }

    pub fn isPlanMode(self: *const Harness) bool {
        return self.session_mode == .plan;
    }

    pub fn isReadOnlyMode(self: *const Harness) bool {
        return self.session_mode == .read_only;
    }

    fn toolsForMode(self: *const Harness, mode: SessionMode) []agent.Tool {
        return harness_sandbox.toolsForMode(self, mode);
    }

    fn activateToolsForMode(self: *Harness) void {
        harness_sandbox.activateToolsForMode(self);
    }

    pub fn setSessionMode(self: *Harness, mode: SessionMode) error{BackgroundTasksActive}!void {
        return harness_sandbox.setSessionMode(self, mode);
    }

    pub fn setPlanMode(self: *Harness, enabled: bool) error{BackgroundTasksActive}!void {
        return self.setSessionMode(if (enabled) .plan else .default);
    }

    pub const SessionMcpSpec = struct {
        name: []const u8,
        transport: zpi.mcp.TransportKind = .stdio,
        argv: []const []const u8 = &.{},
        env: []const zpi.sandbox.EnvEntry = &.{},
        url: []const u8 = "",
        headers: []const std.http.Header = &.{},
    };

    /// Tears down all session-scoped MCP clients and frees `session_mcp_arena`,
    /// restoring `all_enabled_tools`, `plan_tools_slice`, `enabled_tools`, and
    /// `discovered_mcp_prompts` back to the base startup set.
    ///
    /// Side effects & concurrency: when any session MCP client is running, stops
    /// and joins all background subagents first so no worker retains dangling
    /// pointers into `session_mcp_arena`. Must be called on the owning harness
    /// thread while no active main turn is executing tools.
    pub fn clearSessionMcpServers(self: *Harness) void {
        if (self.session_mcp_started > 0) {
            // Stop and join any background subagents that may have shallow-copied
            // tool pointers into `session_mcp_arena` before destroying clients.
            self.subagent_manager.stopAll(self.gpa, self.io);
        }
        for (self.session_mcp_clients[0..self.session_mcp_started]) |*client| client.deinit();
        self.session_mcp_clients = &.{};
        self.session_mcp_started = 0;
        if (self.session_mcp_arena) |*arena| {
            arena.deinit();
            self.session_mcp_arena = null;
        }
        self.all_enabled_tools = self.base_enabled_tools;
        self.plan_tools_slice = self.base_plan_tools_slice;
        self.plan_tools_no_exit_slice = self.base_plan_tools_no_exit_slice;
        self.read_only_tools_slice = self.base_read_only_tools_slice;
        self.discovered_mcp_prompts = self.base_discovered_mcp_prompts;
        self.activateToolsForMode();
    }

    /// Best-effort attach session-scoped MCP servers (e.g., from ACP `session/new`
    /// or `session/load`).
    ///
    /// Ownership & lifetime: clears any prior session MCP servers via
    /// `clearSessionMcpServers` (stopping active background subagents), then
    /// allocates clients, discovered tools, and prompt metadata inside a fresh
    /// `session_mcp_arena` owned by `self` until the next `setSessionMcpServers`,
    /// `clearSessionMcpServers`, or `deinit`. The caller's `specs` slices are
    /// only borrowed for the duration of this call.
    ///
    /// Errors & cancellation: failing individual server entries are audited and
    /// skipped so one broken server does not block the session; cancellation
    /// propagates immediately as `error.Canceled` with all partially started
    /// clients cleaned up. Must be called on the owning harness thread while idle.
    pub fn setSessionMcpServers(self: *Harness, specs: []const SessionMcpSpec) !void {
        self.clearSessionMcpServers();
        if (specs.len == 0) return;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const clients = try a.alloc(zpi.mcp.Client, specs.len);
        var started: usize = 0;
        errdefer for (clients[0..started]) |*client| client.deinit();

        const base_len = self.base_enabled_tools.len;
        var combined_tools: []const agent.Tool = self.base_enabled_tools;
        var prompts_list: std.ArrayList(zpi.mcp_tools.DiscoveredPrompt) = .empty;
        try prompts_list.appendSlice(a, self.base_discovered_mcp_prompts);

        for (specs) |spec| {
            if (self.session_mcp_cancel) |c| if (c.isCanceled()) return error.Canceled;
            if (spec.name.len == 0) continue;
            const server_auth = self.authorizeTarget(.mcp_start, .mcp, .server, spec.name, null) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                continue;
            };
            if (self.session_mcp_cancel) |c| if (c.isCanceled()) return error.Canceled;
            if (!server_auth.result.allowed()) {
                if (self.deny_permissions) return error.CapabilityDenied;
                continue;
            }

            var client: zpi.mcp.Client = undefined;
            switch (spec.transport) {
                .stdio => {
                    if (spec.argv.len == 0 or spec.argv[0].len == 0) {
                        self.auditOutcome(.failed, server_auth) catch {};
                        continue;
                    }
                    const process_auth = self.authorizeTarget(.process_exec, .mcp, .command, spec.argv[0], server_auth.event_id) catch |err| {
                        self.auditOutcome(.failed, server_auth) catch {};
                        if (err == error.Canceled) return error.Canceled;
                        continue;
                    };
                    if (self.session_mcp_cancel) |c| if (c.isCanceled()) return error.Canceled;
                    if (!process_auth.result.allowed()) {
                        if (self.deny_permissions) return error.CapabilityDenied;
                        continue;
                    }
                    const command = try a.alloc([]const u8, spec.argv.len);
                    for (spec.argv, command) |arg, *dst| dst.* = try a.dupe(u8, arg);
                    const env_entries = try a.alloc(zpi.sandbox.EnvEntry, spec.env.len);
                    for (spec.env, env_entries) |entry, *dst| {
                        dst.* = .{
                            .name = try a.dupe(u8, entry.name),
                            .value = try a.dupe(u8, entry.value),
                        };
                    }
                    client = zpi.mcp.Client.start(self.gpa, self.io, .{
                        .transport = .stdio,
                        .argv = command,
                        .cwd = self.cwd,
                        .extra_env = env_entries,
                        .sandbox = self.sandbox,
                        .cancel = self.session_mcp_cancel,
                    }) catch |err| {
                        self.auditOutcome(.failed, process_auth) catch {};
                        self.auditOutcome(.failed, server_auth) catch {};
                        if (err == error.Canceled) return error.Canceled;
                        continue;
                    };
                    self.auditOutcome(.allowed, process_auth) catch {};
                },
                .http, .sse => {
                    if (spec.url.len == 0) {
                        self.auditOutcome(.failed, server_auth) catch {};
                        continue;
                    }
                    const net_auth = self.authorizeTarget(.network_connect, .mcp, .url, spec.url, server_auth.event_id) catch |err| {
                        self.auditOutcome(.failed, server_auth) catch {};
                        if (err == error.Canceled) return error.Canceled;
                        continue;
                    };
                    if (self.session_mcp_cancel) |c| if (c.isCanceled()) return error.Canceled;
                    if (!net_auth.result.allowed()) {
                        if (self.deny_permissions) return error.CapabilityDenied;
                        continue;
                    }
                    const url_copy = try a.dupe(u8, spec.url);
                    const hdrs = try a.alloc(std.http.Header, spec.headers.len);
                    for (spec.headers, hdrs) |h, *dst| {
                        dst.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
                    }
                    client = zpi.mcp.Client.start(self.gpa, self.io, .{
                        .transport = spec.transport,
                        .url = url_copy,
                        .headers = hdrs,
                        .environ = self.environ,
                        .allow_loopback = self.allow_loopback_web_fetch,
                        .cancel = self.session_mcp_cancel,
                    }) catch |err| {
                        self.auditOutcome(.failed, net_auth) catch {};
                        self.auditOutcome(.failed, server_auth) catch {};
                        if (err == error.Canceled) return error.Canceled;
                        continue;
                    };
                    self.auditOutcome(.allowed, net_auth) catch {};
                },
            }

            client.cancel = self.session_mcp_cancel;
            clients[started] = client;
            const slot = &clients[started];
            slot.initialize() catch |err| {
                slot.deinit();
                self.auditOutcome(.failed, server_auth) catch {};
                if (err == error.Canceled) return error.Canceled;
                continue;
            };
            started += 1;
            self.auditOutcome(.allowed, server_auth) catch {};

            const server_name = try a.dupe(u8, spec.name);
            if (!self.tool_selection.no_tools or self.tool_selection.tools != null) {
                if (slot.supportsTools()) {
                    if (slot.listToolsAll(a)) |paged| {
                        defer paged.deinit();
                        combined_tools = zpi.mcp_tools.combinePages(a, slot, server_name, combined_tools, paged.pages) catch combined_tools;
                    } else |err| {
                        if (err == error.Canceled) return error.Canceled;
                    }
                }
                if (slot.supportsResources()) {
                    combined_tools = zpi.mcp_tools.combineResources(a, slot, server_name, combined_tools) catch combined_tools;
                }
            }
            if (slot.supportsPrompts()) {
                if (slot.listPromptsAll(a)) |prompt_pages| {
                    defer prompt_pages.deinit();
                    zpi.mcp_tools.collectPrompts(a, slot, server_name, prompt_pages.pages, &prompts_list) catch {};
                } else |err| {
                    if (err == error.Canceled) return error.Canceled;
                }
            }
        }

        if (started == 0) {
            arena.deinit();
            return;
        }

        // Apply the harness's original tool selection (--no-tools, --tools, --exclude-tools)
        // to newly discovered session MCP tools so dynamic attachment cannot bypass filters.
        const new_mcp_tools = combined_tools[base_len..];
        const new_candidates = try a.alloc(tool_selection.Candidate, new_mcp_tools.len);
        for (new_mcp_tools, new_candidates) |tool, *cand| {
            cand.* = .{ .name = tool.definition.name, .builtin = tool.builtin };
        }
        const selected_new = try tool_selection.select(a, new_candidates, self.tool_selection);
        const all_tools_mut = try a.alloc(agent.Tool, base_len + selected_new.len);
        @memcpy(all_tools_mut[0..base_len], self.base_enabled_tools);
        for (selected_new, 0..) |idx, i| all_tools_mut[base_len + i] = new_mcp_tools[idx];

        var plan_list: std.ArrayList(agent.Tool) = .empty;
        var plan_no_exit_list: std.ArrayList(agent.Tool) = .empty;
        var read_only_list: std.ArrayList(agent.Tool) = .empty;
        for (all_tools_mut) |t| {
            const native = zpi.extension_tools.unwrapBuiltin(t);
            const is_exit_plan = native.builtin and std.mem.eql(u8, native.definition.name, "exit_plan");
            if (isPlanModeSafeTool(native)) {
                try plan_list.append(a, native);
                if (!is_exit_plan) try plan_no_exit_list.append(a, native);
            }
            if (isReadOnlyModeSafeTool(native)) try read_only_list.append(a, native);
        }
        // all_tools_mut starts from base_enabled_tools, which omits exit_plan.
        for (self.base_plan_tools_slice) |t| {
            if (t.builtin and std.mem.eql(u8, t.definition.name, "exit_plan")) try plan_list.append(a, t);
        }
        const plan_tools_mut = try plan_list.toOwnedSlice(a);
        const plan_tools_no_exit_mut = try plan_no_exit_list.toOwnedSlice(a);
        const read_only_tools_mut = try read_only_list.toOwnedSlice(a);

        self.session_mcp_arena = arena;
        self.session_mcp_clients = clients;
        self.session_mcp_started = started;
        self.all_enabled_tools = all_tools_mut;
        self.plan_tools_slice = plan_tools_mut;
        self.plan_tools_no_exit_slice = plan_tools_no_exit_mut;
        self.read_only_tools_slice = read_only_tools_mut;
        self.discovered_mcp_prompts = try prompts_list.toOwnedSlice(a);
        self.activateToolsForMode();
    }

    pub fn formatTodoList(self: *Harness, allocator: std.mem.Allocator) ![]u8 {
        return self.todo_store.formatListAlloc(self.io, allocator);
    }

    pub fn formatTodoFooter(self: *Harness, buf: []u8) []const u8 {
        return self.todo_store.formatFooterSummary(self.io, buf);
    }

    pub fn todoCount(self: *Harness) usize {
        return self.todo_store.count(self.io);
    }

    pub fn todoSnapshots(self: *Harness, allocator: std.mem.Allocator) ![]plan_tools.TodoStore.Snapshot {
        return self.todo_store.snapshotAlloc(self.io, allocator);
    }

    pub fn freeTodoSnapshots(allocator: std.mem.Allocator, list: []plan_tools.TodoStore.Snapshot) void {
        plan_tools.TodoStore.freeSnapshots(allocator, list);
    }

    pub fn subagentSnapshots(self: *Harness, allocator: std.mem.Allocator) ![]subagent.AsyncManager.JobSnapshot {
        return self.subagent_manager.listSnapshotsAlloc(self.io, allocator);
    }

    pub fn freeSubagentSnapshots(allocator: std.mem.Allocator, list: []subagent.AsyncManager.JobSnapshot) void {
        subagent.AsyncManager.freeSnapshots(allocator, list);
    }

    pub fn exportMarkdown(self: *Harness, allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
        return harness_rewind.exportMarkdown(self, allocator, raw_path);
    }

    pub fn formatHistorySummary(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        return harness_rewind.formatHistorySummary(self, allocator, raw_arg);
    }

    pub fn gitDiff(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        return harness_rewind.gitDiff(self, allocator, raw_arg);
    }

    pub fn lastCheckpointError(self: *Harness) ?anyerror {
        return harness_rewind.lastCheckpointError(self);
    }

    fn persistCheckpoints(self: *Harness) void {
        harness_rewind.persistCheckpoints(self);
    }

    fn loadPersistedCheckpoints(self: *Harness) void {
        harness_rewind.loadPersistedCheckpoints(self);
    }

    pub fn rewind(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
        return harness_rewind.rewind(self, allocator, raw_arg);
    }

    pub fn submitPreparedMessage(self: *Harness, message: zpi.model.Message) !SubmitResult {
        if (self.runtime.running) return error.AgentBusy;
        try self.store.setSessionConfig(sessionConfig(self.selection, self.thinking_level, self.explicit_thinking));
        {
            self.checkpoint_mutex.lockUncancelable(self.io);
            defer self.checkpoint_mutex.unlock(self.io);
            self.checkpoints.beginTurn(self.gpa, firstMessageText(message), self.store.active_leaf) catch |err| {
                self.checkpoints.last_capture_error = err;
            };
        }
        defer {
            const now_ms: i64 = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
            {
                self.checkpoint_mutex.lockUncancelable(self.io);
                defer self.checkpoint_mutex.unlock(self.io);
                self.checkpoints.commitTurnMeta(self.gpa, self.store.active_leaf, now_ms);
            }
            self.persistCheckpoints();
        }
        try self.emitEvent(.turn_started);
        self.checkExecutionBudget() catch |err| {
            self.emitEvent(.{ .turn_error = err }) catch {};
            return err;
        };
        const preparation_started = zpi.model.Timing.start(self.runtime.timing, self.io);
        self.runtime.promptMessage(message, .{ .context = self, .emit = agentEmitErased }) catch |err| {
            var final_err = if (err == error.Canceled and self.isTimedOut()) error.ExecutionTimeout else err;
            self.runtime.reconcile(.{ .context = self, .emit = agentEmitErased }) catch |reconcile_err| {
                if (final_err != error.SessionCommitFailed) final_err = reconcile_err;
            };
            self.emitEvent(.{ .turn_error = final_err }) catch {};
            return final_err;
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
        if (try self.expandGitAtRefs(scratch, effective)) |text| effective = text;
        return effective;
    }

    fn expandGitAtRefs(self: *Harness, scratch: std.mem.Allocator, input: []const u8) !?[]const u8 {
        if (std.mem.indexOf(u8, input, "@git:diff") == null and std.mem.indexOf(u8, input, "@git:staged") == null) {
            return null;
        }
        const max_diff_bytes: usize = 64 * 1024;
        var out: std.ArrayList(u8) = .empty;
        var changed = false;
        var i: usize = 0;
        while (i < input.len) {
            const at_boundary = i == 0 or std.ascii.isWhitespace(input[i - 1]);
            if (at_boundary and std.mem.startsWith(u8, input[i..], "@git:staged") and
                (i + 11 == input.len or std.ascii.isWhitespace(input[i + 11])))
            {
                const diff = try self.gitDiff(scratch, "--staged");
                var clip = @min(diff.len, max_diff_bytes);
                while (clip > 0 and clip < diff.len and (diff[clip] & 0xc0) == 0x80) clip -= 1;
                try out.appendSlice(scratch, "<git-diff scope=\"staged\">\n");
                try out.appendSlice(scratch, diff[0..clip]);
                if (clip < diff.len) try out.appendSlice(scratch, "\n... (truncated at 64 KiB)");
                try out.appendSlice(scratch, "\n</git-diff>");
                i += 11;
                changed = true;
                continue;
            }
            if (at_boundary and std.mem.startsWith(u8, input[i..], "@git:diff") and
                (i + 9 == input.len or std.ascii.isWhitespace(input[i + 9])))
            {
                const diff = try self.gitDiff(scratch, "");
                var clip = @min(diff.len, max_diff_bytes);
                while (clip > 0 and clip < diff.len and (diff[clip] & 0xc0) == 0x80) clip -= 1;
                try out.appendSlice(scratch, "<git-diff scope=\"unstaged\">\n");
                try out.appendSlice(scratch, diff[0..clip]);
                if (clip < diff.len) try out.appendSlice(scratch, "\n... (truncated at 64 KiB)");
                try out.appendSlice(scratch, "\n</git-diff>");
                i += 9;
                changed = true;
                continue;
            }
            try out.append(scratch, input[i]);
            i += 1;
        }
        if (!changed) return null;
        return try out.toOwnedSlice(scratch);
    }

    fn syncClients(self: *Harness) void {
        const cache_enabled = self.settings.prompt_cache.enabled;
        const effective_cache_key = if (cache_enabled) self.promptCacheKey() else null;
        const effective_cache_retention = if (cache_enabled) self.settings.prompt_cache.retention.wireValue() else null;

        self.openai_client.config.endpoint = self.selection.endpoint;
        self.openai_client.config.model_id = self.selection.model;
        self.openai_client.config.api_key = self.selection.api_key;
        self.openai_client.config.headers = self.selection.headers;
        self.openai_client.config.max_tokens = self.selection.max_tokens;
        self.openai_client.config.context_window = self.selection.context_window;
        self.openai_client.config.thinking_level = self.thinking_level;
        self.openai_client.config.temperature = self.selection.temperature;
        self.openai_client.config.top_p = self.selection.top_p;
        self.openai_client.config.reasoning_effort_aliases = self.selection.reasoning_effort_aliases;
        self.openai_client.config.extra_body = self.selection.extra_body;
        self.openai_client.config.prompt_cache = cache_enabled;
        self.openai_client.config.prompt_cache_key = effective_cache_key;
        self.openai_client.config.prompt_cache_retention = effective_cache_retention;
        self.openai_client.config.compat = self.selection.openai_compat;

        self.responses_client.config.endpoint = self.selection.endpoint;
        self.responses_client.config.model_id = self.selection.model;
        self.responses_client.config.api_key = self.selection.api_key;
        self.responses_client.config.headers = self.selection.headers;
        self.responses_client.config.max_tokens = self.selection.max_tokens;
        self.responses_client.config.context_window = self.selection.context_window;
        self.responses_client.config.thinking_level = self.thinking_level;
        self.responses_client.config.codex_backend = isCodexProvider(self.selection.provider);
        self.responses_client.config.prompt_cache_key = effective_cache_key;
        self.responses_client.config.prompt_cache_retention = effective_cache_retention;
        self.responses_client.config.supports_prompt_cache_retention = self.selection.openai_compat.supports_prompt_cache_retention;

        self.anthropic_client.config.endpoint = self.selection.endpoint;
        self.anthropic_client.config.model_id = self.selection.model;
        self.anthropic_client.config.api_key = self.selection.api_key;
        self.anthropic_client.config.use_oauth_bearer = self.selection.use_oauth_bearer;
        self.anthropic_client.config.headers = self.selection.headers;
        self.anthropic_client.config.max_tokens = self.selection.max_tokens;
        self.anthropic_client.config.context_window = self.selection.context_window;
        self.anthropic_client.config.thinking_level = self.thinking_level;
        self.anthropic_client.config.prompt_cache = cache_enabled;
        self.anthropic_client.config.prompt_cache_ttl = self.settings.prompt_cache.ttl;
        self.anthropic_client.config.static_system_prefix = self.staticSystemPrefix();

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

    const SteeringEntry = struct { id: u64, text: []u8 };
    pub const SteeringPreview = struct { id: u64, text: []const u8 };

    pub fn pushSteering(self: *Harness, text: []const u8) !void {
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (trimmed.len == 0) return;
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        if (self.steering_queue.items.len >= 32) return error.SteeringQueueFull;
        try self.steering_queue.ensureUnusedCapacity(self.gpa, 1);
        const owned = try self.gpa.dupe(u8, trimmed);
        self.steering_queue.appendAssumeCapacity(.{ .id = self.next_steering_id, .text = owned });
        self.next_steering_id += 1;
    }

    pub fn steeringCount(self: *Harness) usize {
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        return self.steering_queue.items.len;
    }

    pub fn steeringPreviews(self: *Harness, allocator: std.mem.Allocator) ![]SteeringPreview {
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        const out = try allocator.alloc(SteeringPreview, self.steering_queue.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |item| allocator.free(item.text);
            allocator.free(out);
        }
        for (self.steering_queue.items, out) |item, *preview| {
            preview.* = .{ .id = item.id, .text = try allocator.dupe(u8, item.text) };
            built += 1;
        }
        return out;
    }

    /// Atomically remove the still-pending message with this ID. Dispatch uses the same lock.
    pub fn takeSteering(self: *Harness, id: u64, max_bytes: usize, allocator: std.mem.Allocator) !?[]u8 {
        self.steering_mutex.lockUncancelable(self.io);
        defer self.steering_mutex.unlock(self.io);
        for (self.steering_queue.items, 0..) |item, i| {
            if (item.id != id) continue;
            if (item.text.len > max_bytes) return error.StreamTooLong;
            const text = try allocator.dupe(u8, item.text);
            _ = self.steering_queue.orderedRemove(i);
            self.gpa.free(item.text);
            return text;
        }
        return null;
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
            out[built] = try allocator.dupe(u8, item.text);
            built += 1;
        }
        for (self.steering_queue.items) |item| self.gpa.free(item.text);
        self.steering_queue.clearRetainingCapacity();
        return out;
    }

    pub fn popSteeringErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *Harness = @ptrCast(@alignCast(context));
        const raw: []u8 = blk: {
            self.steering_mutex.lockUncancelable(self.io);
            defer self.steering_mutex.unlock(self.io);
            if (self.steering_queue.items.len == 0) return null;
            break :blk self.steering_queue.orderedRemove(0).text;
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

    pub fn emitEvent(self: *Harness, event: Event) !void {
        if (self.sink) |sink| try sink.emit(sink.context, event);
    }

    fn promptTokensForApi(api: Api, u: zpi.model.Usage) u64 {
        return switch (api) {
            .anthropic_messages => u.input_tokens +| u.cache_read_tokens +| u.cache_write_tokens,
            .openai_completions, .openai_responses, .gemini_generate_content => u.input_tokens,
        };
    }

    pub fn agentEmitErased(context: *anyopaque, event: agent.Event) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context));
        if (event == .provider) switch (event.provider) {
            .start => {
                const primary = self.statusSummary();
                const serving = self.activeServingStatus();
                self.subagent_usage_mutex.lockUncancelable(self.io);
                self.usage_tracker.beginRequest(
                    primary.provider,
                    primary.model,
                    serving.provider,
                    serving.model,
                    serving.api,
                    serving.cost,
                );
                self.subagent_usage_mutex.unlock(self.io);
            },
            .usage => |u| {
                const serving = self.activeServingSelection();
                self.subagent_usage_mutex.lockUncancelable(self.io);
                self.usage_tracker.updateActiveUsage(u);
                self.subagent_usage_mutex.unlock(self.io);
                const prompt_tokens = promptTokensForApi(serving.api, u);
                if (prompt_tokens > 0 and self.runtime.messages.items.len > 0) {
                    self.usage_anchor = .{
                        .message_count = self.runtime.messages.items.len,
                        .prompt_tokens = prompt_tokens,
                        .tool_count = self.enabled_tools.len,
                    };
                }
            },
            .done => {
                self.subagent_usage_mutex.lockUncancelable(self.io);
                self.usage_tracker.flushActive();
                self.subagent_usage_mutex.unlock(self.io);
            },
            else => {},
        };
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

    pub fn extensionEventErased(context: ?*anyopaque, event: std.json.Value) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context.?));
        try self.emitEvent(.{ .extension_event = event });
    }

    fn beforeTurnCompactErased(context: *anyopaque) anyerror!void {
        const self: *Harness = @ptrCast(@alignCast(context));
        if (self.before_request) |prepare| if (self.sink) |sink| prepare(sink.context);
        _ = try self.runCompaction(null, true, false);
    }

    fn recoverOverflowErased(context: *anyopaque) anyerror!bool {
        const self: *Harness = @ptrCast(@alignCast(context));
        return try self.runCompaction(null, true, true);
    }

    fn runCompaction(self: *Harness, custom_instructions: ?[]const u8, automatic: bool, force: bool) !bool {
        return harness_compaction.runCompaction(self, custom_instructions, automatic, force);
    }

    pub fn rebuildRuntimeMessages(self: *Harness) !void {
        return harness_compaction.rebuildRuntimeMessages(self);
    }

    pub fn loadStoredMessages(runtime: *agent.Agent, entries: []const zpi.session.EntryView) !void {
        return harness_compaction.loadStoredMessages(runtime, entries);
    }

    pub fn attachSkills(self: *const Harness, runtime: *agent.Agent) !void {
        return harness_compaction.attachSkills(self, runtime);
    }

    pub fn formatSkillsPromptForChild(self: *const Harness, a: std.mem.Allocator, has_search_tool: bool) ![]u8 {
        return harness_compaction.formatSkillsPromptForChild(self, a, has_search_tool);
    }

    pub fn replaceSystemPromptUnnotified(self: *const Harness, runtime: *agent.Agent, additions: []const []const u8) !void {
        return harness_compaction.replaceSystemPromptUnnotified(self, runtime, additions);
    }

    pub fn applyProjectContext(self: *Harness) !void {
        return harness_compaction.applyProjectContext(self);
    }

    pub fn summarizeBranch(self: *Harness, departing: []const zpi.session.EntryView) !?[]u8 {
        return harness_compaction.summarizeBranch(self, departing);
    }

    /// Heap-allocated provider client bundle for tiered routing (compaction,
    /// branch summarization, and turn-level provider fallbacks) so provider
    /// context pointers stay address-stable while running.
    pub const RouteClients = struct {
        arena: std.heap.ArenaAllocator,
        selection: Selection,
        label: []const u8,
        openai_client: zpi.openai.Client,
        responses_client: zpi.openai_responses.Client,
        anthropic_client: zpi.anthropic.Client,
        gemini_client: zpi.gemini.Client,

        pub fn provider(self: *RouteClients) zpi.model.Provider {
            return switch (self.selection.api) {
                .openai_completions => self.openai_client.provider(),
                .openai_responses => self.responses_client.provider(),
                .anthropic_messages => self.anthropic_client.provider(),
                .gemini_generate_content => self.gemini_client.provider(),
            };
        }

        pub fn destroy(self: *RouteClients, gpa: std.mem.Allocator) void {
            self.arena.deinit();
            gpa.destroy(self);
        }
    };

    pub fn usesBuiltinClientProvider(self: *const Harness) bool {
        const ctx: usize = @intFromPtr(self.provider.context);
        return ctx == @intFromPtr(&self.openai_client) or
            ctx == @intFromPtr(&self.responses_client) or
            ctx == @intFromPtr(&self.anthropic_client) or
            ctx == @intFromPtr(&self.gemini_client);
    }

    pub fn resolveRouteClient(self: *Harness, spec: []const u8) !*RouteClients {
        return self.resolveRouteClientWithCache(spec, self.settings.prompt_cache.enabled);
    }

    pub fn resolveOneShotRouteClient(self: *Harness, spec: []const u8) !*RouteClients {
        return self.resolveRouteClientWithCache(spec, false);
    }

    fn resolveRouteClientWithCache(self: *Harness, spec: []const u8, allow_prompt_cache: bool) !*RouteClients {
        const route = try self.gpa.create(RouteClients);
        errdefer self.gpa.destroy(route);
        route.arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer route.arena.deinit();
        const a = route.arena.allocator();

        const sel = try config.load(a, self.io, self.environ, .{
            .model = spec,
            .endpoint = self.endpoint_override,
            .api_key = self.api_key_override,
            .override_for_provider = self.override_provider,
            .models_file = self.models_file,
            .default_provider = self.selection.provider,
        });
        const thinking = sel.thinking_suffix orelse
            (try self.settings.thinkingFor(a, sel.provider, sel.model)) orelse
            sel.default_thinking_level orelse
            .off;
        const label = try a.print("fallback:{s}/{s}", .{ sel.provider, sel.model });

        route.selection = sel;
        route.label = label;
        self.configureClientBundleWithCache(
            sel,
            thinking,
            self.runtime.cancel,
            if (allow_prompt_cache) self.promptCacheKey() else null,
            allow_prompt_cache,
            &route.openai_client,
            &route.responses_client,
            &route.anthropic_client,
            &route.gemini_client,
        );
        return route;
    }

    fn fallbackNextErased(context: *anyopaque, req: agent.FallbackRequest) anyerror!?agent.FallbackTarget {
        const self: *Harness = @ptrCast(@alignCast(context));
        const chain = self.settings.routing.fallbacks;
        if (req.attempt_index == 0) self.fallback_cursor = 0;
        var idx = self.fallback_cursor;
        while (idx < chain.len) : (idx += 1) {
            const spec = chain[idx];
            const route = self.resolveRouteClient(spec) catch |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                continue;
            };
            if (std.mem.eql(u8, route.selection.provider, self.selection.provider) and
                std.mem.eql(u8, route.selection.model, self.selection.model))
            {
                route.destroy(self.gpa);
                continue;
            }
            self.model_mutex.lockUncancelable(self.io);
            const old = self.fallback_state;
            self.fallback_state = route;
            self.model_mutex.unlock(self.io);
            if (old) |prev| prev.destroy(self.gpa);
            self.fallback_cursor = idx + 1;
            return .{
                .provider = route.provider(),
                .label = route.label,
            };
        }
        self.fallback_cursor = chain.len;
        return null;
    }

    fn fallbackReleaseErased(context: *anyopaque) void {
        const self: *Harness = @ptrCast(@alignCast(context));
        self.fallback_cursor = 0;
        self.model_mutex.lockUncancelable(self.io);
        const old = self.fallback_state;
        self.fallback_state = null;
        self.model_mutex.unlock(self.io);
        if (old) |fb| fb.destroy(self.gpa);
    }

    const SkillSearchContext = struct {
        discovered: []const Skill = &.{},
        disabled: []const []const u8 = &.{},
    };

    pub fn toSkillsPromptMode(mode: settings_mod.SkillPromptMode) skills.PromptMode {
        return switch (mode) {
            .auto => .auto,
            .full => .full,
            .tiered => .tiered,
            .off => .off,
        };
    }

    fn makeSkillSearchTool(a: std.mem.Allocator, ctx: *SkillSearchContext) !agent.Tool {
        const schema_json =
            \\{"type":"object","properties":{"query":{"type":"string","description":"Keyword, topic, or skill name to search for (max 256 bytes). Omit or pass an empty string to list available skills."},"limit":{"type":"integer","minimum":1,"maximum":32,"description":"Maximum number of matching skills to return (default 8, max 32)."}},"additionalProperties":false}
        ;
        const parsed = try std.json.parseFromSlice(std.json.Value, a, schema_json, .{});
        try agent.schema.validateDefinition(a, parsed.value);
        return .{
            .definition = .{
                .name = "skill_search",
                .description = "Search installed skills listed under <other_skills> by name or keyword to retrieve their description, argument hint, and SKILL.md location for loading with the read tool.",
                .parameters = parsed.value,
            },
            .capability = .filesystem_read,
            .builtin = true,
            .read_only_concurrent = true,
            .context = ctx,
            .execute = executeSkillSearch,
        };
    }

    fn executeSkillSearch(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
        const sctx: *const SkillSearchContext = @ptrCast(@alignCast(context orelse return error.SkillSearchUnavailable));
        if (args != .object) return error.ExpectedObject;

        var key_it = args.object.iterator();
        while (key_it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (!std.mem.eql(u8, k, "query") and !std.mem.eql(u8, k, "limit")) {
                return .{
                    .text = try std.fmt.allocPrint(ctx.allocator, "Unknown argument: {s}", .{k}),
                    .is_error = true,
                };
            }
        }

        var query: []const u8 = "";
        if (args.object.get("query")) |qv| {
            if (qv != .string) return error.ExpectedString;
            if (qv.string.len > 256) {
                return .{
                    .text = try ctx.allocator.dupe(u8, "query exceeds maximum length of 256 bytes"),
                    .is_error = true,
                };
            }
            if (!std.unicode.utf8ValidateSlice(qv.string) or std.mem.indexOfScalar(u8, qv.string, 0) != null) {
                return .{
                    .text = try ctx.allocator.dupe(u8, "query must be valid UTF-8 without NUL bytes"),
                    .is_error = true,
                };
            }
            query = qv.string;
        }

        var limit: usize = 8;
        if (args.object.get("limit")) |lv| {
            const raw = switch (lv) {
                .integer => |n| n,
                .number_string => |s| std.fmt.parseInt(i64, s, 10) catch {
                    return .{
                        .text = try ctx.allocator.dupe(u8, "limit must be an integer between 1 and 32"),
                        .is_error = true,
                    };
                },
                else => {
                    return .{
                        .text = try ctx.allocator.dupe(u8, "limit must be an integer between 1 and 32"),
                        .is_error = true,
                    };
                },
            };
            if (raw < 1 or raw > 32) {
                return .{
                    .text = try ctx.allocator.dupe(u8, "limit must be between 1 and 32"),
                    .is_error = true,
                };
            }
            limit = @intCast(raw);
        }

        const hits = try skills.searchSkillsAlloc(ctx.allocator, sctx.discovered, sctx.disabled, query, limit);
        defer ctx.allocator.free(hits);

        if (hits.len == 0) {
            return .{ .text = try ctx.allocator.dupe(u8, "No matching skills found.") };
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(ctx.allocator);
        try out.print(ctx.allocator, "Found {d} matching skill(s):\n", .{hits.len});
        for (hits) |hit| {
            const sk = sctx.discovered[hit.index];
            try out.print(ctx.allocator, "- {s} [{s}]\n  description: {s}\n  location: {s}\n", .{
                sk.name,
                sk.source_label,
                sk.description,
                sk.path,
            });
            if (sk.argument_hint) |hint| {
                try out.print(ctx.allocator, "  argument-hint: {s}\n", .{hint});
            }
        }
        try out.appendSlice(ctx.allocator, "Use the read tool on a skill's location to load its full instructions.");
        return .{ .text = try out.toOwnedSlice(ctx.allocator) };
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

test {
    _ = @import("harness/tests.zig");
    _ = checkpoint;
    _ = plan_tools;
    _ = harness_security;
    _ = harness_hooks;
    _ = harness_plugins;
    _ = harness_goal;
    _ = harness_callbacks;
    _ = harness_sandbox;
    _ = harness_rewind;
    _ = harness_compaction;
}
