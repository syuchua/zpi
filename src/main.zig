const std = @import("std");
const build_options = @import("build_options");
const zpi = @import("zpi");
const perf_trace = zpi.perf_trace;
const harness = @import("harness");
const args_module = @import("cli/args.zig");
const completion = @import("cli/completion.zig");
const changelog = @import("cli/changelog.zig");
const sessions_cli = @import("cli/sessions_cli.zig");
const tool_summary = @import("cli/tool_summary.zig");
const herdr_integration = @import("cli/herdr_integration.zig");
const output_schema_mod = @import("cli/output_schema.zig");
const initial_prompt = @import("cli/initial_prompt.zig");
const adapter_mod = @import("cli/adapter.zig");
const CliAdapter = adapter_mod.CliAdapter;
const saveProjectContextTrust = adapter_mod.saveProjectContextTrust;
const rpc = @import("protocol/rpc.zig");
const acp = @import("acp");
const mcp_server = @import("mcp_server");
const pi_session = @import("pi_session");
const doctor = @import("doctor");
const mcp_config = @import("mcp_config");
const manage = @import("manage");
const error_hint = @import("error_hint");
const context_files = @import("context_files");
const tui = if (build_options.enable_tui) @import("tui") else struct {};
const agent = zpi.agent;

const help =
    \\zpi - Zig coding agent (experimental)
    \\
    \\Usage: zpi [options] [--] [@files...] PROMPT...
    \\       zpi [options] --image PATH    Analyze an image with a text prompt
    \\       zpi [options]                 Interactive full-screen terminal UI
    \\       zpi init                      Interactive first-run setup wizard
    \\       zpi doctor [--strict]         Offline configuration and runtime checks
    \\       zpi auth status|login|logout|set|remove  Manage OAuth & API credentials (0600)
    \\       zpi models list|sync|set-default         Browse/sync model catalog or set default
    \\       zpi mcp list|add|login|remove|serve      Manage or serve stdio/HTTP MCP servers
    \\       zpi plugin list|add|install|update|remove|run|init  Manage Zpi plugins (Node & executable)
    \\       zpi web [options]                        Launch optional zpi-web browser workspace plugin
    \\       zpi sessions list|export                 List workspace sessions or export to Markdown
    \\       zpi completion bash|zsh|fish             Print shell completion script
    \\       zpi update [--check] [--plugins]         Update zpi binary and/or managed plugins
    \\       zpi --import-pi-session SOURCE --session DESTINATION
    \\       zpi --fork-session SOURCE --session DESTINATION
    \\
    \\Examples:
    \\  zpi doctor
    \\  zpi -p "Summarize README.md"
    \\  zpi --tools read -p "Review src/main.zig"
    \\  zpi --mode json --no-session --no-tools "Explain Zig error unions"
    \\  zpi --continue
    \\
    \\  -p, --print            Print final response and exit
    \\  --tui-mode <mode>      Interactive TUI mode: fullscreen (default) or regular
    \\  --mode text            Text output; print when stdin/stdout is redirected
    \\  --mode json            Write Zpi JSONL events and exit
    \\  --mode rpc             Serve JSONL RPC v1.1 (schema-backed) over stdin/stdout
    \\  --mode acp             Serve Agent Client Protocol v1 over stdin/stdout
    \\  --provider ID          Provider from models.json, openai, anthropic, or gemini
    \\  --model ID             Exact ID or known PROVIDER/ID[:THINKING] (without --provider)
    \\  --thinking LEVEL       Reasoning level: off, minimal, low, medium, high, xhigh, max
    \\  --show-thinking        Include provider reasoning in print-mode stderr output
    \\  --models-file PATH     Explicit models.json (e.g. ~/.pi/agent/models.json)
    \\  --endpoint URL         Provider base URL or API endpoint
    \\  --api-key KEY          Credential override; prefer environment/config
    \\  --image PATH           Attach PNG/JPEG/GIF/WebP input (repeatable, max 8)
    \\  --no-proxy             Explicitly connect directly
    \\  --cwd PATH             Working directory for tools and new sessions
    \\  --session PATH         Open an existing Zpi session or create one
    \\  --fork-session SOURCE Copy a committed snapshot; combine with --session DESTINATION
    \\  --session-dir PATH     Session directory for new sessions and --continue
    \\                          Defaults to PI_CODING_AGENT_SESSION_DIR when set
    \\  -c, --continue         Continue the newest Zpi session for the working directory
    \\  --branch ENTRY-ID      Continue after an entry in an existing Zpi session
    \\  /tree                  Pick an entry in the active session tree
    \\  --system-prompt TEXT|PATH Replace the system prompt
    \\  --append-system-prompt TEXT|PATH Append instructions (repeatable)
    \\  -s, --skills PATH      Load an additional skill directory or SKILL.md (repeatable)
    \\  --no-skills            Disable automatic discovery and explicit skill loading
    \\  --trust-project        Trust project skills, prompts, context settings, and MCP config
    \\  --trust-project-skills Load project skills from .agents/skills and .zpi/agent/skills
    \\  --prompt-template PATH Load a Markdown /command template (repeatable)
    \\  -np, --no-prompt-templates Disable default template discovery
    \\  --trust-project-prompts Load templates from .zpi/prompts in the project
    \\  --mcp-stdio NAME -- COMMAND [ARG...] Start a trusted MCP stdio server (repeatable)
    \\  --mcp-http NAME=URL    Connect to a remote Streamable HTTP MCP server (repeatable)
    \\  --mcp-sse NAME=URL     Connect to a remote Legacy SSE MCP server (repeatable)
    \\  --trust-project-mcp    Load project MCP servers from .zpi/mcp.json or .mcp.json
    \\  --no-mcp-config        Ignore user and project mcp.json files
    \\  --no-session           Keep the conversation in memory
    \\  --no-tools, -nt        Disable all tools by default
    \\  --no-builtin-tools, -nbt Disable built-ins by default; keep plugins
    \\  -t, --tools LIST       Select names/patterns (*) or exact +name,-name changes (e.g. +subagent)
    \\  -xt, --exclude-tools LIST Exclude names/patterns (*) after selection
    \\  -e, --extension PATH   Explicit trusted pi extension (repeatable)
    \\  --pi-sdk DIRECTORY     User-installed pi SDK (1.5.2 or 1.6.0) for extensions
    \\  --extension-host PATH  Override installed ts-host.mjs path
    \\  --plugin PATH          Explicit local Zpi JS/TS plugin manifest (repeatable)
    \\  --no-plugins           Ignore configured plugins from ~/.zpi/agent/settings.json
    \\  --native-plugin PATH   Explicit trusted native library (repeatable)
    \\  --security MODE        Policy: compatibility (default) or secure
    \\  --allow-capability ID       Grant a capability for this invocation
    \\  --allow-capability-once ID  Grant once for one authorization check
    \\  --allow-capability-session ID Grant until /new, resume, or process exit
    \\  --security-policy PATH      Load private persistent policy JSON in secure mode
    \\  --audit-log PATH           Append redacted JSONL events (required by secure)
    \\  --sandbox MODE             OS confinement: off, read-only, or workspace-write
    \\                             (default: workspace-write + /tmp when supported; fails closed in secure)
    \\  --require-sandbox          Fail closed if no OS sandbox backend is available (even in compatibility mode)
    \\  --full-access              Use compatibility security, sandbox off, and inherited child environment
    \\  --sandbox-network MODE     Child network under sandbox: on (default in compatibility) or off (default in secure/explicit --sandbox)
    \\  --sandbox-backend NAME     Backend: auto (default), seatbelt, landlock, or bwrap
    \\  --shell NAME               Agent shell on Windows: auto (default), pwsh, or git-bash
    \\  --env-isolation MODE       Child env: inherit (default in compatibility) or strict (default in secure/explicit --sandbox)
    \\  --env-allow NAME           Forward an env var under strict isolation (repeatable)
    \\  --subagent-isolation MODE  Subagent workspace: auto (default), shared, or worktree
    \\  --unattended               Headless fail-stop mode requiring secure + policy + sandbox + audit
    \\  --max-turns N              Limit agent turns per prompt (1..10000; default unlimited)
    \\  --output-schema PATH       Require final JSON output matching a JSON Schema file
    \\  --enable-project-context   Load AGENTS.md/CLAUDE.md as inert data
    \\  --no-context-files         Disable project context loading
    \\  --verbose                  Static build details and hints for every error (stderr)
    \\  ZPI_TRACE_PROVIDER=1       Trace OpenAI Chat Completions stream failures to stderr
    \\  ZPI_TRACE_PERF=1           Trace resume, history render, and shutdown phase timings to stderr
    \\  -h, --help             Show help
    \\  -v, --version          Show version
    \\
    \\@file: UTF-8 text, up to 1 MiB each, resolved from launch directory.
    \\Images: --image PATH, detected PNG/JPEG/GIF/WebP, up to 8 files and 2 MiB total.
    \\Initial prompt: stdin + text files + PROMPT, up to 4 MiB total.
    \\Piped stdin: UTF-8, up to 1 MiB; trimmed and prepended without a separator.
    \\Models: ~/.zpi/agent/models.json; PI_CODING_AGENT_DIR, ZPI_MODELS_FILE,
    \\--models-file override in order. Sessions use ~/.zpi/agent/sessions/. Tools run with
    \\your process permissions. Native plugins are experimental; pi parity remains incomplete.
    \\
;

var active_interrupt: ?*zpi.model.Interrupt = null;
const shutdown_requested = &adapter_mod.shutdown_requested;

fn handleSigint() void {
    if (@atomicLoad(?*zpi.model.Interrupt, &active_interrupt, .acquire)) |interrupt| {
        interrupt.trigger();
    }
}

fn handleSigterm() void {
    shutdown_requested.store(true, .release);
    handleSigint();
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        if (shutdown_requested.load(.acquire)) std.process.exit(143);
        var buffer: [2048]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
        error_hint.report(&stderr.interface, err, verboseProbe(init)) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(if (error_hint.hintFor(@errorName(err))) |hint| hint.exit_code else 1);
    };
    if (shutdown_requested.load(.acquire)) std.process.exit(143);
}

fn runDoctor(init: std.process.Init, a: std.mem.Allocator, options: *const args_module.Options) !void {
    doctor.tui_built = build_options.enable_tui;
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try doctor.run(init.io, a, init.environ_map, &stdout.interface, .{
        .host_cwd = try std.process.currentPathAlloc(init.io, a),
        .home = init.environ_map.get("HOME"),
        .environ = init.environ_map,
        .provider = options.provider,
        .model = options.model,
        .thinking = options.thinking,
        .endpoint = options.endpoint,
        .api_key = options.api_key,
        .models_file = options.models_file,
        .cwd = options.cwd,
        .pi_sdk = options.pi_sdk,
        .no_skills = options.no_skills,
        .trust_project = options.trust_project,
        .enable_project_context = options.context_files,
        .no_context_files = options.no_context_files,
        .skills = options.skills.items,
        .trust_project_skills = options.trust_project_skills,
        .no_prompt_templates = options.no_prompt_templates,
        .prompt_templates = options.prompt_templates.items,
        .trust_project_prompts = options.trust_project_prompts,
        .trust_project_mcp = options.trust_project_mcp,
        .no_mcp_config = options.no_mcp_config,
        .strict = options.doctor_strict,
    });
    try stdout.interface.flush();
}

fn runManageSubcommand(init: std.process.Init, a: std.mem.Allocator, sub: args_module.Subcommand, sub_args: []const [:0]const u8) !void {
    const host_cwd = try std.process.currentPathAlloc(init.io, a);
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    switch (sub) {
        .init => try manage.runInit(init.io, a, host_cwd, init.environ_map, std.Io.File.stdin(), sub_args, &stdout.interface),
        .auth => try manage.runAuth(init.io, a, host_cwd, init.environ_map, sub_args, null, &stdout.interface),
        .models => try manage.runModels(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .mcp => if (sub_args.len > 0 and std.mem.eql(u8, sub_args[0], "serve"))
            try mcp_server.run(init.io, init.gpa, host_cwd, init.environ_map, sub_args[1..], &stdout.interface)
        else
            try manage.runMcp(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .plugin => try manage.runPlugin(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .web => try manage.runWeb(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .sessions => try sessions_cli.run(init, a, host_cwd, sub_args, &stdout.interface),
        .completion => try completion.run(sub_args, &stdout.interface),
        .update => try manage.runUpdate(init.io, a, host_cwd, init.environ_map, zpi.VERSION, sub_args, &stdout.interface),
    }
    try stdout.interface.flush();
}

const doctor_help = sessions_cli.doctor_help;

fn verboseProbe(init: std.process.Init) bool {
    var it = init.minimal.args.iterateAllocator(init.gpa) catch return false;
    defer it.deinit();
    while (it.next()) |arg| if (std.mem.eql(u8, arg, "--verbose")) return true;
    return false;
}

fn validateLocalProviderConfig(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, host_cwd: []const u8, options: args_module.Options) !void {
    const selection = try harness.diagnosticModel(a, io, env, host_cwd, .{
        .provider = options.provider,
        .model = options.model,
        .endpoint = options.endpoint,
        .api_key = options.api_key,
        .models_file = options.models_file,
    });
    try harness.validateCredentialPresence(selection);
}

fn loadProjectContext(init: std.process.Init, a: std.mem.Allocator, h: *harness.Harness, options: args_module.Options) !void {
    const opt_in: context_files.OptIn = .{
        .flag = options.context_files,
        .suppress = options.no_context_files,
        .setting = h.settings.load_project_context or (options.trust_project and h.projectContextSetting(a, h.cwd)),
    };
    if (!opt_in.enabled()) return;
    const doc = try context_files.load(init.io, a, a, h.cwd, opt_in);
    const formatted = try context_files.formatPrompt(a, doc);
    h.setProjectContext(formatted);
    try h.applyProjectContext();
}

fn warnUnmatchedTools(io: std.Io, a: std.mem.Allocator, h: *harness.Harness, tools: ?[]const u8) !void {
    if (tools == null) return;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const unmatched = try h.unmatchedToolPatterns(arena.allocator(), tools);
    if (unmatched.len == 0) return;
    var buffer: [512]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &buffer);
    try stderr.interface.writeAll("zpi: warning: --tools patterns matched no tool:");
    for (unmatched) |entry| try stderr.interface.print(" \\\"{s}\\\"", .{entry});
    try stderr.interface.writeByte('\n');
    try stderr.interface.flush();
}

fn run(init: std.process.Init) !void {
    zpi.sandbox.linux_self_exec_available = true;
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len >= 5 and std.mem.eql(u8, argv[1], zpi.sandbox.internal_exec_flag) and std.mem.eql(u8, argv[3], "--")) {
        zpi.sandbox.execInternalLinuxSandbox(a, argv[2], argv[4..], init.environ_map);
    }
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--import-pi-session")) {
        if (argv.len != 5 or argv[2].len == 0 or !std.mem.eql(u8, argv[3], "--session") or argv[4].len == 0)
            return error.InvalidPiSessionImportArguments;
        return pi_session.convert(init.gpa, init.io, argv[2], argv[4]);
    }
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--fork-session")) {
        if (argv.len != 5 or argv[2].len == 0 or !std.mem.eql(u8, argv[3], "--session") or argv[4].len == 0)
            return error.InvalidForkSessionArguments;
        const cwd = try std.process.currentPathAlloc(init.io, a);
        const source = try std.fs.path.resolveAlloc(a, &.{ cwd, argv[2] });
        const destination = try std.fs.path.resolveAlloc(a, &.{ cwd, argv[4] });
        try zpi.session.Store.forkSnapshot(init.gpa, init.io, source, destination);
        return;
    }
    const input_tty = try std.Io.File.stdin().isTty(init.io);
    const output_tty = try std.Io.File.stdout().isTty(init.io);
    var options = try args_module.parse(a, argv[1..], input_tty, output_tty);
    defer options.prompt.deinit(a);
    defer options.extensions.deinit(a);
    defer options.native_plugins.deinit(a);
    defer options.plugin_manifests.deinit(a);
    defer options.include_files.deinit(a);
    defer options.image_files.deinit(a);
    defer options.append_system_prompt.deinit(a);
    defer options.skills.deinit(a);
    defer options.prompt_templates.deinit(a);
    defer options.mcp_servers.deinit(a);
    defer options.allow_capabilities.deinit(a);
    defer options.request_capabilities.deinit(a);
    defer options.session_capabilities.deinit(a);
    defer options.env_allow.deinit(a);
    if (options.doctor_subcommand) {
        if (options.print_help) return std.Io.File.stdout().writeStreamingAll(init.io, doctor_help);
        return runDoctor(init, a, &options);
    }
    if (options.print_help) return std.Io.File.stdout().writeStreamingAll(init.io, help);
    if (options.print_version) {
        return std.Io.File.stdout().writeStreamingAll(init.io, "zpi " ++ zpi.VERSION ++ "\n");
    }
    if (options.subcommand) |sub| return runManageSubcommand(init, a, sub, options.subcommand_args);
    if (options.unattended and options.mode == .interactive) return error.UnattendedRequiresHeadlessMode;
    if (options.mode == .interactive and !build_options.enable_tui) return error.TuiDisabled;

    const piped_input = if (input_tty or options.mode == .rpc or options.mode == .acp) "" else blk: {
        const piped = @import("platform").filesystem.readAllStdin(init.io, a, 1024 * 1024 + 1) catch |err| switch (err) {
            error.StreamTooLong => return error.StdinTooLarge,
            else => return err,
        };
        if (piped.len > 1024 * 1024) return error.StdinTooLarge;
        if (!std.unicode.utf8ValidateSlice(piped)) return error.InvalidStdinUtf8;
        break :blk std.mem.trim(u8, piped, " \t\r\n");
    };
    const host_cwd = try std.process.currentPathAlloc(init.io, a);
    var file_includes: std.ArrayList([]const u8) = .empty;
    var git_ref_words: std.ArrayList([]const u8) = .empty;
    for (options.include_files.items) |inc| {
        if (std.mem.eql(u8, inc, "git:diff") or std.mem.eql(u8, inc, "git:staged")) {
            try git_ref_words.append(a, try a.print("@{s}", .{inc}));
        } else {
            try file_includes.append(a, inc);
        }
    }
    var prompt_words: std.ArrayList([]const u8) = .empty;
    for (git_ref_words.items) |w| try prompt_words.append(a, w);
    for (options.prompt.items) |w| try prompt_words.append(a, w);
    const prompt = if (options.mode == .rpc or options.mode == .acp) "" else try initial_prompt.build(a, init.io, host_cwd, init.environ_map.get("HOME"), piped_input, file_includes.items, prompt_words.items);
    var image_input = std.heap.ArenaAllocator.init(init.gpa);
    defer image_input.deinit();
    const images = try initial_prompt.buildImages(image_input.allocator(), init.io, host_cwd, init.environ_map.get("HOME"), options.image_files.items);
    if (prompt.len == 0 and images.len == 0 and options.mode != .interactive and options.mode != .rpc and options.mode != .acp) return error.EmptyPrompt;
    const settings = try harness.loadSettings(a, init.io, host_cwd, init.environ_map);
    const security_mode = options.security_mode orelse settings.security_mode;
    // Leave unattended validation to the harness, but never satisfy its
    // explicit --security-policy requirement from settings.
    const security_policy = options.security_policy_file orelse if (security_mode == .secure and !options.unattended) settings.security_policy else null;
    const audit_log = options.audit_log orelse settings.audit_log;
    const requested_sandbox_mode = options.sandbox_mode orelse settings.sandbox_mode;
    if (options.shell orelse settings.shell) |shell_pref| {
        _ = try @import("platform").shell.Shell.configure(shell_pref);
    }
    const requested_sandbox_network = options.sandbox_network orelse settings.sandbox_network;
    const require_sandbox = options.require_sandbox or settings.sandbox_required;
    // Resolve provider/model and credential presence before launching MCP or
    // plugin resources. This path never refreshes OAuth or performs network IO.
    const may_inherit_session_route = (options.session != null or options.continue_session) and options.provider == null and options.model == null;
    if ((prompt.len > 0 or images.len > 0) and !may_inherit_session_route and security_mode == .compatibility and
        security_policy == null and options.allow_capabilities.items.len == 0 and
        options.request_capabilities.items.len == 0 and options.session_capabilities.items.len == 0 and
        audit_log == null and requested_sandbox_mode == null and !require_sandbox and !options.unattended)
    {
        try validateLocalProviderConfig(a, init.io, init.environ_map, host_cwd, options);
    } else if (options.mode == .interactive and input_tty and output_tty and
        options.provider == null and options.endpoint == null and options.api_key == null and
        options.models_file == null and options.session == null and !options.continue_session and
        prompt.len == 0 and images.len == 0 and init.environ_map.get("ZPI_NO_ONBOARDING") == null)
    {
        validateLocalProviderConfig(a, init.io, init.environ_map, host_cwd, options) catch |err| {
            if (err == error.MissingProviderCredential or err == error.ProviderNotConfigured) {
                var ob_buf: [2048]u8 = undefined;
                var ob_writer = std.Io.File.stdout().writerStreaming(init.io, &ob_buf);
                const configured = try manage.runFirstRunOnboarding(init.io, a, host_cwd, init.environ_map, std.Io.File.stdin(), &ob_writer.interface);
                if (!configured) return err;
            }
        };
    }

    var merged_plugins: std.ArrayList([]const u8) = .empty;
    if (!options.no_plugins and settings.plugins.len > 0 and options.mode != .acp and !options.unattended and
        options.extensions.items.len == 0 and options.native_plugins.items.len == 0)
    {
        for (settings.plugins) |p| try merged_plugins.append(a, p);
    }
    for (options.plugin_manifests.items) |p| {
        var dup = false;
        for (merged_plugins.items) |existing| {
            if (std.mem.eql(u8, existing, p)) {
                dup = true;
                break;
            }
        }
        if (!dup) try merged_plugins.append(a, p);
    }
    const effective_plugin_paths = merged_plugins.items;

    var interrupt: ?zpi.model.Interrupt = if (options.mode == .interactive or options.mode == .rpc or options.mode == .acp or effective_plugin_paths.len > 0 or options.extensions.items.len > 0) try zpi.model.Interrupt.init() else null;
    const Handlers = @import("platform").signals.Handlers(handleSigint, handleSigterm);
    const handle_shutdown = effective_plugin_paths.len > 0;
    var handlers: ?Handlers = null;
    defer {
        if (handlers) |*saved| saved.restore();
        if (interrupt) |*int| {
            @atomicStore(?*zpi.model.Interrupt, &active_interrupt, null, .release);
            int.deinit(init.io);
        }
    }
    if (interrupt) |*int| {
        if (handle_shutdown) shutdown_requested.store(false, .release);
        @atomicStore(?*zpi.model.Interrupt, &active_interrupt, int, .release);
        handlers = try Handlers.install(.{
            .shutdown = handle_shutdown,
            .ignore_broken_pipe = handle_shutdown or options.extensions.items.len > 0,
        });
    }
    const cancel_token: ?zpi.model.Cancel = if (interrupt) |*int| blk: {
        var token = int.cancel();
        if (handle_shutdown) token.shutdown = shutdown_requested;
        break :blk token;
    } else null;

    const configured_mcp = try mcp_config.load(
        a,
        init.io,
        host_cwd,
        options.cwd orelse host_cwd,
        init.environ_map,
        options.trust_project or options.trust_project_mcp,
        options.no_mcp_config,
    );
    const cli_mcp = try a.alloc(mcp_config.CliServer, options.mcp_servers.items.len);
    for (options.mcp_servers.items, cli_mcp) |server, *dst| {
        dst.* = .{
            .name = server.name,
            .transport = switch (server.transport) {
                .stdio => .stdio,
                .http => .http,
                .sse => .sse,
            },
            .argv = server.argv,
            .url = server.url,
        };
    }
    const merged_mcp = try mcp_config.mergeWithCli(a, configured_mcp, cli_mcp);
    const mcp_servers = try a.alloc(harness.McpServer, merged_mcp.len);
    for (merged_mcp, mcp_servers) |server, *dst| {
        const hdrs = try a.alloc(std.http.Header, server.headers.len);
        for (server.headers, hdrs) |h, *hdst| {
            hdst.* = .{ .name = h.name, .value = h.value };
        }
        dst.* = .{
            .name = server.name,
            .transport = switch (server.transport) {
                .stdio => .stdio,
                .http => .http,
                .sse => .sse,
            },
            .argv = server.argv,
            .url = server.url,
            .headers = hdrs,
            .oauth = server.oauth,
        };
    }

    const loaded_output_schema: ?output_schema_mod.Loaded = if (options.output_schema) |schema_path|
        try output_schema_mod.loadAndValidate(a, init.io, host_cwd, schema_path)
    else
        null;
    if (loaded_output_schema) |loaded_schema| {
        try options.append_system_prompt.append(a, try output_schema_mod.buildInstruction(a, loaded_schema.raw_json));
    }

    var adapter = CliAdapter{
        .allocator = init.gpa,
        .arena = a,
        .io = init.io,
        .trace_perf = perf_trace.isEnabled(init.environ_map),
        .mode = options.mode,
        .show_thinking = options.show_thinking,
        .output_schema = loaded_output_schema,
        .interrupt = if (interrupt) |*int| int else null,
        .stderr_is_tty = std.Io.File.stderr().isTty(init.io) catch false,
        .stderr_color = std.Io.File.stderr().supportsAnsiEscapeCodes(init.io) catch false,
    };

    defer adapter.live_thinking.deinit(init.gpa);

    const show_startup_status = options.mode == .interactive and input_tty and output_tty and (std.Io.File.stdout().supportsAnsiEscapeCodes(init.io) catch false);
    if (show_startup_status) try std.Io.File.stdout().writeStreamingAll(init.io, "\r\x1b[2K⠋ Initializing Zpi...");
    var startup_status_active = show_startup_status;
    defer if (startup_status_active) std.Io.File.stdout().writeStreamingAll(init.io, "\r\x1b[2K") catch {};
    const h = try harness.Harness.create(init.gpa, init.io, init.environ_map, .{
        .settings = settings,
        .host_cwd = host_cwd,
        .cwd = options.cwd,
        .provider = options.provider,
        .model = options.model,
        .thinking = options.thinking,
        .endpoint = options.endpoint,
        .api_key = options.api_key,
        .models_file = options.models_file,
        .no_proxy = options.no_proxy,
        .no_session = options.no_session,
        .session = options.session,
        .session_dir = options.session_dir,
        .continue_session = options.continue_session,
        .branch = options.branch,
        .system_prompt = options.system_prompt,
        .append_system_prompt = options.append_system_prompt.items,
        .skills = options.skills.items,
        .no_skills = options.no_skills,
        .trust_project = options.trust_project,
        .trust_project_skills = options.trust_project_skills,
        .prompt_templates = options.prompt_templates.items,
        .no_prompt_templates = options.no_prompt_templates,
        .trust_project_prompts = options.trust_project_prompts,
        .mcp_servers = mcp_servers,
        .native_plugins = options.native_plugins.items,
        .plugin_paths = effective_plugin_paths,
        .extensions = options.extensions.items,
        .pi_sdk = options.pi_sdk,
        .extension_host = options.extension_host,
        .tools = options.tools,
        .exclude_tools = options.exclude_tools,
        .no_builtin_tools = options.no_builtin_tools,
        .no_tools = options.no_tools,
        .validate_credentials = (prompt.len > 0 or images.len > 0) and options.mode != .rpc and options.mode != .acp,
        .allow_loopback_web_fetch = options.allow_loopback_web_fetch,
        .security_mode = security_mode,
        .allow_capabilities = options.allow_capabilities.items,
        .request_capabilities = options.request_capabilities.items,
        .session_capabilities = options.session_capabilities.items,
        .security_policy_file = security_policy,
        .audit_log = audit_log,
        .sandbox_mode = requested_sandbox_mode,
        .sandbox_network = requested_sandbox_network,
        .sandbox_backend = options.sandbox_backend,
        .require_sandbox = require_sandbox,
        .sandbox_extra_read_paths = settings.sandbox_extra_read_paths,
        .sandbox_extra_write_paths = settings.sandbox_extra_write_paths,
        .env_isolation = options.env_isolation,
        .env_allow = options.env_allow.items,
        .subagent_isolation = if (options.subagent_isolation) |iso| switch (iso) {
            .shared => .shared,
            .worktree => .worktree,
            .auto => .auto,
        } else null,
        .unattended = options.unattended,
        .max_turns = options.max_turns,
        .cancel_token = cancel_token,
    }, if (options.mode == .rpc or options.mode == .acp) null else .{ .context = &adapter, .emit = CliAdapter.emit });
    defer {
        const retained = h.retained_native_warning;
        h.deinit();
        if (retained) {
            std.Io.File.stderr().writeStreamingAll(init.io, "zpi: native plugin retained with undrained work\n") catch {};
        }
    }
    h.full_access = options.full_access;
    if (options.full_access and options.mode != .interactive) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "zpi: FULL ACCESS (sandbox off, child environment inherited)\n");
    }
    try loadProjectContext(init, a, h, options);
    if (options.mode != .rpc and options.mode != .acp) try warnUnmatchedTools(init.io, a, h, options.tools);
    if (h.sandbox_degraded and options.mode != .interactive and options.mode != .rpc and options.mode != .acp) {
        std.Io.File.stderr().writeStreamingAll(init.io, "zpi: warning: OS sandbox unavailable on this host; running unconfined (pass --require-sandbox to fail closed)\n") catch {};
    }
    if (options.mode == .rpc) {
        const timings_enabled = std.mem.eql(u8, init.environ_map.get("ZPI_RPC_TIMINGS") orelse "", "1");
        return rpc.run(h, &interrupt.?, timings_enabled);
    }
    if (options.mode == .acp) return acp.run(h, &interrupt.?);
    adapter.harness = h;
    h.before_request = CliAdapter.applyPendingModelErased;
    defer if (adapter.pending_model) |model| adapter.allocator.free(model);
    if (comptime build_options.enable_tui) {
        const out_color = std.Io.File.stdout().supportsAnsiEscapeCodes(init.io) catch false;
        const theme_preset = tui.theme.Preset.parse(h.settings.theme) orelse .amber;
        adapter.tui_theme = tui.theme.Theme.initWithPreset(tui.theme.Theme.detect(init.environ_map, out_color), theme_preset);
        adapter.expanded_details = h.settings.tool_outputs_expanded;
        adapter.thinking_expanded = if (h.settings.collapse_thinking) |collapse| !collapse else null;
        adapter.refreshCachedStats();
    }

    if (options.mode == .json) try adapter.json(.{ .type = "session", .format = "zpi-events", .version = 1 });
    if (prompt.len > 0 or images.len > 0) try adapter.submitWithImages(prompt, images);
    _ = image_input.reset(.free_all);

    if (options.mode == .interactive) {
        if (comptime build_options.enable_tui) {
            const slash_commands = try h.slashCommands(init.gpa);
            defer {
                for (slash_commands) |cmd| init.gpa.free(cmd);
                init.gpa.free(slash_commands);
            }
            var startup_res = try h.startupResources(init.gpa);
            defer startup_res.deinit();
            if (startup_status_active) {
                try std.Io.File.stdout().writeStreamingAll(init.io, "\r\x1b[2K");
                startup_status_active = false;
            }
            const status = h.statusSummary();
            if (security_mode == .secure and !options.unattended) {
                h.approval = CliAdapter.approveOnceErased;
                h.approval_context = &adapter;
            }
            h.setAskUserCallback(&adapter, CliAdapter.askUserErased);
            if (!options.unattended) {
                h.setPathAccessCallback(&adapter, CliAdapter.requestPathAccessErased);
            }
            if (h.canEscalateUnsandboxedBash()) {
                h.setUnsandboxedBashCallback(&adapter, CliAdapter.requestUnsandboxedBashErased);
            }
            const untrusted_ctx_count: usize = if (h.project_context == null and !options.no_context_files) blk: {
                const probe_rep = context_files.probe(init.io, a, h.cwd) catch break :blk 0;
                break :blk probe_rep.present;
            } else 0;
            const release_notes_md = changelog.trimForDisplay(zpi.RELEASE_NOTES);
            const upgrade_from: ?[]u8 = if (!status.quiet_startup and release_notes_md.len > 0) blk: {
                const agent_dir = (changelog.resolveAgentDir(a, init.environ_map) catch break :blk null) orelse break :blk null;
                defer a.free(agent_dir);
                break :blk changelog.checkUpgrade(a, init.io, agent_dir, zpi.VERSION) catch null;
            } else null;
            defer if (upgrade_from) |prev| a.free(prev);
            try adapter.reportHerdrState("idle");
            try tui.run(init.io, .{
                .context = &adapter,
                .run = CliAdapter.submitErased,
                .new_session = CliAdapter.newSessionErased,
                .session_info = CliAdapter.sessionInfoErased,
                .cost_info = CliAdapter.costInfoErased,
                .context_info = CliAdapter.contextInfoErased,
                .auth_info = CliAdapter.authInfoErased,
                .security_info = CliAdapter.securityInfoErased,
                .paste_image = CliAdapter.pasteImageErased,
                .run_with_images = CliAdapter.submitImagesErased,
                .auth_login = CliAdapter.authLoginErased,
                .auth_logout = CliAdapter.authLogoutErased,
                .copy_last_reply = CliAdapter.copyLastReplyErased,
                .copy_selection = CliAdapter.copySelectionErased,
                .render_initial_history = CliAdapter.renderInitialHistoryErased,
                .render_fullscreen_history = CliAdapter.renderFullscreenHistoryErased,
                .load_older_history = CliAdapter.loadOlderHistoryErased,
                .load_newer_history = CliAdapter.loadNewerHistoryErased,
                .render_latest_history = CliAdapter.renderLatestHistoryErased,
                .render_all_history = CliAdapter.renderAllHistoryErased,
                .render_saved_session_on_exit = CliAdapter.renderSavedSessionOnExitErased,
                .jobs_info = CliAdapter.jobsErased,
                .detach_bash = CliAdapter.detachBashErased,
                .set_theme = CliAdapter.setThemeErased,
                .rename_session = CliAdapter.renameSessionErased,
                .plugins_info = CliAdapter.pluginsInfoErased,
                .mcp_info = CliAdapter.mcpInfoErased,
                .sandbox_cmd = CliAdapter.sandboxCmdErased,
                .full_access_cmd = CliAdapter.fullAccessErased,
                .settings_info = CliAdapter.settingsInfoErased,
                .goal_info = CliAdapter.goalInfoErased,
                .rewind = CliAdapter.rewindErased,
                .plan_cmd = CliAdapter.planErased,
                .plan_mode_active = h.plan_mode,
                .thinking_level = @tagName(h.thinking_level),
                .context_mode = h.contextModeStats().mode.name(),
                .sandbox_mode = h.sandbox.mode.name(),
                .todo_cmd = CliAdapter.todoErased,
                .task_items = CliAdapter.taskItemsErased,
                .diff_cmd = CliAdapter.diffErased,
                .export_cmd = CliAdapter.exportErased,
                .history_cmd = CliAdapter.historyErased,
                .cancel = cancel_token,
                .reset_cancel = CliAdapter.resetCancelErased,
                .trigger_cancel = CliAdapter.triggerCancelErased,

                .set_live_writer = CliAdapter.setLiveWriterErased,
                .allocator = init.gpa,
                .fullscreen = options.fullscreen and !std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb"),
                .transcript_max_lines = h.settings.transcript_max_lines,
                .cwd = status.cwd,
                .commands = slash_commands,
                .compact = CliAdapter.compactErased,
                .tree = CliAdapter.treeErased,
                .tree_source = if (std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb")) null else CliAdapter.treeSourceErased,
                .switch_model = CliAdapter.switchModelErased,
                .apply_pending_model = CliAdapter.applyPendingModelErased,
                .model_source = if (std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb")) null else CliAdapter.modelSourceErased,
                .set_thinking = CliAdapter.setThinkingErased,
                .cycle_thinking = CliAdapter.cycleThinkingErased,
                .resume_session = CliAdapter.resumeErased,
                .session_source = if (std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "dumb")) null else CliAdapter.sessionSourceErased,
                .status_info = CliAdapter.statusInfoErased,
                .error_hint = CliAdapter.errorHintErased,
                .toggle_expand = CliAdapter.toggleExpandErased,
                .tool_outputs_expanded = h.settings.tool_outputs_expanded,
                .thinking_expanded = adapter.thinking_expanded,
                .run_user_shell = CliAdapter.runUserShellErased,
                .run_plugin_command = if (h.plugin_commands.items.len > 0) CliAdapter.runPluginCommandErased else null,
                .show_plugin_command = if (h.plugin_commands.items.len > 0) CliAdapter.showPluginCommandErased else null,
                .plugin_epoch = CliAdapter.pluginEpochErased,
                .record_user_shell = CliAdapter.recordUserShellResultErased,
                .push_steering = CliAdapter.pushSteeringErased,
                .write_notice = CliAdapter.writeNoticeErased,
                .turn_active = CliAdapter.turnActiveErased,
                .set_turn_active = CliAdapter.setTurnActiveErased,
                .drain_steering = CliAdapter.drainSteeringErased,
                .steering_previews = CliAdapter.steeringPreviewsErased,
                .take_steering = CliAdapter.takeSteeringErased,
                .bg_wake = h.bgWakeCancel(),
                .reset_bg_wake = CliAdapter.resetBgWakeErased,
                .pop_bg_notifications = CliAdapter.popBgNotificationsErased,
                .color_mode = adapter.tui_theme.mode,
                .theme_preset = adapter.tui_theme.preset,
                .block_renderer = if (h.hasBlockRenderer()) .{
                    .context = &adapter,
                    .render = CliAdapter.renderBlockErased,
                } else null,
                .quiet_startup = status.quiet_startup,
                .changelog_markdown = release_notes_md,
                .status_transport = tui.program_status.Transport.detect(init.io, std.Io.File.stdout(), init.environ_map),
                .startup_info = .{
                    .version = startup_res.version,
                    .skills = startup_res.skills,
                    .templates = startup_res.templates,
                    .plugins = startup_res.plugins,
                    .extensions = startup_res.extensions,
                    .mcp_servers = startup_res.mcp_servers,
                    .tools = startup_res.tools,
                    .sandbox_summary = startup_res.sandbox_summary,
                    .sandbox_degraded = startup_res.sandbox_degraded,
                    .untrusted_project_context_count = untrusted_ctx_count,
                    .whats_new_markdown = if (upgrade_from != null) release_notes_md else "",
                    .whats_new_from = upgrade_from orelse "",
                },
            });
            try adapter.releaseHerdrAgent();
        } else {
            return error.TuiDisabled;
        }
    }
}

const latestAssistantText = tool_summary.latestAssistantText;

test {
    _ = output_schema_mod;
}

test "clipboard request grant allows one copy and redacts audit records" {
    const clipboard = @import("clipboard");
    if (clipboard.nativePlatform() == .other) return error.SkipZigTest;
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
    try env.put("WAYLAND_DISPLAY", "zpi-test");
    const h = try harness.Harness.create(a, io, &env, .{
        .host_cwd = dir,
        .no_session = true,
        .security_mode = .secure,
        .audit_log = audit_path,
        .request_capabilities = &.{.clipboard_write},
        .session_capabilities = &.{.process_exec},
        .no_tools = true,
        .no_skills = true,
        .no_prompt_templates = true,
    }, null);
    defer h.deinit();
    const secret = "clipboard-content-secret";
    const Counter = struct {
        calls: usize = 0,
        expected: []const u8,
        fn copy(context: ?*anyopaque, _: std.Io, _: clipboard.Command, bytes: []const u8) clipboard.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            if (!std.mem.eql(u8, self.expected, bytes)) return error.Failed;
        }
    };
    var counter: Counter = .{ .expected = secret };
    const runner: clipboard.Runner = .{ .context = &counter, .copyFn = Counter.copy };
    var adapter: CliAdapter = .{ .allocator = a, .arena = a, .io = io, .mode = .interactive, .harness = h };
    h.security_policy.active_scopes.session = false;
    try std.testing.expectError(error.CapabilityDenied, adapter.copySelectionWithRunner(runner, secret));
    try std.testing.expectEqual(@as(usize, 0), counter.calls);
    // Restore the test's process grant without changing the request grant.
    h.security_policy.active_scopes.session = true;
    try adapter.copySelectionWithRunner(runner, secret);
    try std.testing.expectError(error.CapabilityDenied, adapter.copySelectionWithRunner(runner, secret));
    try std.testing.expectEqual(@as(usize, 1), counter.calls);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(8192));
    defer a.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    const denied_process = try std.json.parseFromSlice(std.json.Value, a, lines.next() orelse return error.MissingAuditEvent, .{});
    defer denied_process.deinit();
    const process_authorization = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer process_authorization.deinit();
    const clipboard_authorization = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer clipboard_authorization.deinit();
    const process_operation = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer process_operation.deinit();
    const clipboard_operation = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer clipboard_operation.deinit();
    const second_process_authorization = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer second_process_authorization.deinit();
    const denied = (try std.json.parseFromSlice(std.json.Value, a, lines.next().?, .{}));
    defer denied.deinit();
    try std.testing.expectEqualStrings("authorization", denied_process.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("process.exec", denied_process.value.object.get("capability").?.string);
    try std.testing.expectEqualStrings("deny", denied_process.value.object.get("decision").?.string);
    try std.testing.expectEqualStrings("missing-grant", denied_process.value.object.get("reason").?.string);
    try std.testing.expectEqualStrings("process.exec", process_authorization.value.object.get("capability").?.string);
    try std.testing.expectEqualStrings("session", process_authorization.value.object.get("policySource").?.string);
    try std.testing.expectEqualStrings("command", process_authorization.value.object.get("target").?.object.get("kind").?.string);
    try std.testing.expectEqualStrings("clipboard.write", clipboard_authorization.value.object.get("capability").?.string);
    try std.testing.expectEqualStrings("request", clipboard_authorization.value.object.get("policySource").?.string);
    try std.testing.expectEqualStrings("authorization", clipboard_authorization.value.object.get("event").?.string);
    try std.testing.expectEqual(process_authorization.value.object.get("eventId").?.integer, clipboard_authorization.value.object.get("parentId").?.integer);
    try std.testing.expectEqual(process_authorization.value.object.get("eventId").?.integer, process_operation.value.object.get("parentId").?.integer);
    try std.testing.expectEqual(clipboard_authorization.value.object.get("eventId").?.integer, clipboard_operation.value.object.get("parentId").?.integer);
    try std.testing.expectEqualStrings("operation", process_operation.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("session", process_operation.value.object.get("policySource").?.string);
    try std.testing.expectEqualStrings("request", clipboard_operation.value.object.get("policySource").?.string);
    try std.testing.expectEqualStrings("allowed", process_operation.value.object.get("outcome").?.string);
    try std.testing.expectEqualStrings("allowed", clipboard_operation.value.object.get("outcome").?.string);
    try std.testing.expectEqualStrings("authorization", denied.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("clipboard.write", denied.value.object.get("capability").?.string);
    try std.testing.expectEqual(second_process_authorization.value.object.get("eventId").?.integer, denied.value.object.get("parentId").?.integer);
    try std.testing.expectEqualStrings("deny", denied.value.object.get("decision").?.string);
    try std.testing.expectEqualStrings("denied", denied.value.object.get("outcome").?.string);
    try std.testing.expectEqualStrings("process.exec", second_process_authorization.value.object.get("capability").?.string);
    try std.testing.expectEqualStrings("authorization", second_process_authorization.value.object.get("event").?.string);
    try std.testing.expectEqualStrings("session", second_process_authorization.value.object.get("policySource").?.string);
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());
}

test "request usage does not replace footer context occupancy with per-request totals" {
    const allocator = std.testing.allocator;
    var adapter: CliAdapter = .{
        .allocator = allocator,
        .arena = allocator,
        .io = std.testing.io,
        .mode = .interactive,
        .cached_tokens = 12_345,
    };

    adapter.updateRequestUsage(.{
        .input_tokens = 300,
        .output_tokens = 200,
        .total_tokens = 500,
    });

    try std.testing.expectEqual(@as(u64, 12_345), adapter.cached_tokens);
    try std.testing.expectEqual(@as(u64, 300), adapter.req_in_tokens);
    try std.testing.expectEqual(@as(u64, 200), adapter.req_out_tokens);
}

test "copy text follows the active branch and preserves raw Markdown" {
    const allocator = std.testing.allocator;
    var store = zpi.session.Store.memory(allocator, std.testing.io);
    defer store.deinit();
    try std.testing.expectError(error.NoAssistantReply, latestAssistantText(allocator, &store));
    const prior = try store.appendMessage(.{ .role = .assistant, .content = &.{
        .{ .text = "# 标题\n\n" },
        .{ .thinking = .{ .text = "private thinking" } },
        .{ .text = "**answer**\n" },
    } });
    _ = try store.appendMessage(.{ .role = .assistant, .content = &.{.{ .text = "abandoned branch" }} });
    try store.branch(prior);
    _ = try store.appendMessage(.{ .role = .assistant, .content = &.{.{ .text = "" }} });
    _ = try store.appendMessage(.{ .role = .user, .content = &.{.{ .text = "new prompt" }} });
    const text = try latestAssistantText(allocator, &store);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("# 标题\n\n**answer**\n", text);
}

test {
    _ = args_module;
    _ = completion;
    _ = initial_prompt;
    _ = rpc;
    _ = pi_session;
}
