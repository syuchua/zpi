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
const rpc = @import("rpc.zig");
const acp = @import("acp");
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
    \\       zpi mcp list|add|login|remove            Manage stdio/HTTP/SSE MCP servers
    \\       zpi plugin list|add|install|update|remove|init  Manage Zpi plugins (Node & executable)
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
    \\  --env-isolation MODE       Child env: inherit (default in compatibility) or strict (default in secure/explicit --sandbox)
    \\  --env-allow NAME           Forward an env var under strict isolation (repeatable)
    \\  --subagent-isolation MODE  Subagent workspace: auto (default), shared, or worktree
    \\  --unattended               Headless fail-stop mode requiring secure + policy + sandbox + audit
    \\  --max-turns N              Limit agent turns per prompt (1..10000; default unlimited)
    \\  --output-schema PATH       Require final JSON output matching a JSON Schema file
    \\  --enable-project-context   Load AGENTS.md/CLAUDE.md as inert data
    \\  --no-context-files         Disable project context loading
    \\  --verbose                  Static build details and hints for every error (stderr)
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
var shutdown_requested = std.atomic.Value(bool).init(false);

fn handleSigint(_: std.posix.SIG) callconv(.c) void {
    if (@atomicLoad(?*zpi.model.Interrupt, &active_interrupt, .acquire)) |interrupt| {
        interrupt.trigger();
    }
}

fn handleSigterm(_: std.posix.SIG) callconv(.c) void {
    shutdown_requested.store(true, .release);
    handleSigint(.INT);
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        if (shutdown_requested.load(.acquire)) std.process.exit(143);
        var buffer: [2048]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &buffer);
        error_hint.report(&stderr.interface, err, verbose_probe(init)) catch {};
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
        .mcp => try manage.runMcp(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .plugin => try manage.runPlugin(init.io, a, host_cwd, init.environ_map, sub_args, &stdout.interface),
        .sessions => try sessions_cli.run(init, a, host_cwd, sub_args, &stdout.interface),
        .completion => try completion.run(sub_args, &stdout.interface),
        .update => try manage.runUpdate(init.io, a, host_cwd, init.environ_map, zpi.VERSION, sub_args, &stdout.interface),
    }
    try stdout.interface.flush();
}

const doctor_help = sessions_cli.doctor_help;

fn verbose_probe(init: std.process.Init) bool {
    var it = init.minimal.args.iterate();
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

fn saveProjectContextTrust(io: std.Io, a: std.mem.Allocator, project_dir: []const u8) !void {
    const dir_path = try std.fs.path.join(a, &.{ project_dir, ".zpi", "agent" });
    const file_path = try std.fs.path.join(a, &.{ dir_path, "settings.json" });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    var obj: std.json.ObjectMap = .empty;
    const existing = std.Io.Dir.cwd().readFileAlloc(io, file_path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (existing) |bytes| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch return error.InvalidSettings;
        if (parsed != .object) return error.InvalidSettings;
        obj = parsed.object;
    }
    try obj.put(a, "loadProjectContext", .{ .bool = true });
    const encoded = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
    const with_nl = try a.print("{s}\n", .{encoded});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = with_nl });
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
        var input_buffer: [8192]u8 = undefined;
        var stdin_reader = std.Io.File.stdin().readerStreaming(init.io, &input_buffer);
        const piped = stdin_reader.interface.allocRemaining(a, .limited(1024 * 1024 + 1)) catch |err| switch (err) {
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
    var old_sigint: ?std.posix.Sigaction = null;
    var old_sigterm: ?std.posix.Sigaction = null;
    var old_sigpipe: ?std.posix.Sigaction = null;
    defer {
        if (old_sigpipe) |*old| std.posix.sigaction(.PIPE, old, null);
        if (old_sigterm) |*old| std.posix.sigaction(.TERM, old, null);
        if (old_sigint) |*old| {
            std.posix.sigaction(.INT, old, null);
            @atomicStore(?*zpi.model.Interrupt, &active_interrupt, null, .release);
        }
        if (interrupt) |*int| int.deinit(init.io);
    }
    if (interrupt) |*int| {
        @atomicStore(?*zpi.model.Interrupt, &active_interrupt, int, .release);
        var old: std.posix.Sigaction = undefined;
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSigint },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };
        std.posix.sigaction(.INT, &act, &old);
        old_sigint = old;
        if (effective_plugin_paths.len > 0 or options.extensions.items.len > 0) {
            if (effective_plugin_paths.len > 0) {
                shutdown_requested.store(false, .release);
                var old_term: std.posix.Sigaction = undefined;
                std.posix.sigaction(.TERM, &.{ .handler = .{ .handler = handleSigterm }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESTART }, &old_term);
                old_sigterm = old_term;
            }
            // A worker or extension host can exit between poll and write. Handle EPIPE in the transport.
            var old_pipe: std.posix.Sigaction = undefined;
            std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, &old_pipe);
            old_sigpipe = old_pipe;
        }
    }
    const cancel_token: ?zpi.model.Cancel = if (interrupt) |*int| blk: {
        var token = int.cancel();
        if (old_sigterm != null) token.shutdown = &shutdown_requested;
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

const CliAdapter = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    trace_perf: bool = false,
    mode: args_module.OutputMode,
    show_thinking: bool = false,
    output_schema: ?output_schema_mod.Loaded = null,
    fullscreen_view: if (build_options.enable_tui) ?*tui.ConversationView else ?void = null,
    interrupt: ?*zpi.model.Interrupt = null,
    stderr_is_tty: bool = false,
    stderr_color: bool = false,
    live_writer: if (build_options.enable_tui) ?tui.LiveWriter else ?void = null,
    tui_theme: if (build_options.enable_tui) tui.theme.Theme else void = if (build_options.enable_tui) .{} else {},
    in_thinking: bool = false,
    turn_user_committed: bool = false,
    herdr_seq: std.atomic.Value(u64) = .init(0),
    diff_seq: u64 = 0,
    live_thinking: std.ArrayList(u8) = .empty,
    live_thinking_truncated: bool = false,
    live_tool_lines: usize = 0,
    live_tool_truncated: bool = false,
    tool_started_ms: i64 = 0,
    expanded_details: bool = false,
    thinking_expanded: ?bool = null,
    active_turn: bool = false,
    pending_model: ?[]u8 = null,
    in_goal: bool = false,
    show_full_history: bool = true,
    history_pagination_initialized: bool = false,
    history_source_full: bool = true,
    history_render_start: usize = 0,
    history_page_size: usize = 8,
    history_render_end: usize = 0,
    history_total_count: usize = 0,
    status_mutex: std.Io.Mutex = .init,
    path_prompt_mutex: std.Io.Mutex = .init,
    cached_tokens: u64 = 0,
    stream_rate: StreamRate = .{},
    committed_in_tokens: u64 = 0,
    committed_out_tokens: u64 = 0,
    committed_cache_read_tokens: u64 = 0,
    committed_cache_write_tokens: u64 = 0,
    req_in_tokens: u64 = 0,
    req_out_tokens: u64 = 0,
    req_cache_read_tokens: u64 = 0,
    req_cache_write_tokens: u64 = 0,
    usage_requests: usize = 0,
    harness: ?*harness.Harness = null,

    const writeSafe = tool_summary.writeSafe;
    const writeSafeText = tool_summary.writeSafeText;

    fn approveOnceErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return .unavailable;
            const approve = writer.approve_once orelse return .unavailable;
            return approve(writer.context, request, if (self.interrupt) |token| token.cancel() else null);
        }
        return .unavailable;
    }

    fn askUserErased(context: ?*anyopaque, prompt: harness.plan_tools.AskQuestion, a: std.mem.Allocator, cancel: ?zpi.model.Cancel) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return null;
            const ask = writer.ask_user orelse return null;
            return ask(writer.context, .{
                .question = prompt.question,
                .options = prompt.options,
                .allow_other = prompt.allow_other,
            }, a, cancel);
        }
        return null;
    }

    fn requestUnsandboxedBashErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        cancel: ?zpi.model.Cancel,
    ) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime !build_options.enable_tui) return false;
        const h = self.harness orelse return false;
        const writer = self.live_writer orelse return false;
        const ask = writer.ask_user orelse return false;
        if (h.security_policy.mode == .secure or h.require_sandbox or h.unattended) return false;
        if (!h.sandbox.isConfined()) return true;

        self.path_prompt_mutex.lockUncancelable(io);
        defer self.path_prompt_mutex.unlock(io);

        const preview_max: usize = 360;
        const cmd_preview = if (command.len > preview_max) command[0..preview_max] else command;
        const suffix = if (command.len > preview_max) "..." else "";
        const question = try std.fmt.allocPrint(
            a,
            "Tool `bash` requested ONE-SHOT execution outside the OS sandbox:\n  Command: {s}{s}\n  Scope: single command only (sandbox remains active afterwards)",
            .{ cmd_preview, suffix },
        );
        defer a.free(question);

        const options = [_][]const u8{
            "Allow ONCE outside sandbox",
            "Deny (default)",
        };
        const answer_opt = try ask(writer.context, .{
            .title = "! Unsandboxed Command",
            .question = question,
            .options = &options,
            .allow_other = false,
            .is_permission = true,
        }, a, cancel);
        const answer = answer_opt orelse return false;
        defer a.free(answer);
        return std.mem.eql(u8, answer, options[0]);
    }

    fn requestPathAccessErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        tool_name: []const u8,
        target_path: []const u8,
        write_access: bool,
        cancel: ?zpi.model.Cancel,
    ) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime !build_options.enable_tui) return false;
        const h = self.harness orelse return false;
        const writer = self.live_writer orelse return false;
        const ask = writer.ask_user orelse return false;
        if (write_access and h.sandbox.mode == .read_only) return false;

        self.path_prompt_mutex.lockUncancelable(io);
        defer self.path_prompt_mutex.unlock(io);

        // Re-check after acquiring lock in case a concurrent tool already granted this subtree.
        if (zpi.sandbox.resolveToolPath(a, io, h.sandbox, h.cwd, target_path, write_access)) |already| {
            a.free(already);
            return true;
        } else |_| {}

        const canonical_dir = h.resolveGrantDirectory(a, target_path, write_access) catch return false;
        defer a.free(canonical_dir);
        if (std.mem.eql(u8, canonical_dir, "/")) return false;

        const can_persist = zpi.sandbox.isSafeUserGrantDir(canonical_dir, h.environ.get("HOME"));
        const access_kind = if (write_access) "write" else "read";
        const question = try std.fmt.allocPrint(
            a,
            "Tool `{s}` requested {s} access outside workspace & /tmp:\n  Target: {s}\n  Directory: {s}",
            .{ tool_name, access_kind, target_path, canonical_dir },
        );
        defer a.free(question);

        const write_opts_persist = [_][]const u8{
            "Allow write for this session",
            "Allow & save to settings.json (sandboxExtraWritePaths)",
            "Deny",
        };
        const write_opts_sensitive = [_][]const u8{
            "Allow write for this session only (sensitive path, not saved)",
            "Deny",
        };
        const read_opts_persist = [_][]const u8{
            "Allow read for this session",
            "Allow read & save to settings.json (sandboxExtraReadPaths)",
            "Allow read + write & save to settings.json (sandboxExtraWritePaths)",
            "Deny",
        };
        const read_opts_sensitive = [_][]const u8{
            "Allow read for this session only (sensitive path, not saved)",
            "Deny",
        };
        const options: []const []const u8 = if (write_access)
            (if (can_persist) &write_opts_persist else &write_opts_sensitive)
        else
            (if (can_persist) &read_opts_persist else &read_opts_sensitive);

        const answer_opt = try ask(writer.context, .{
            .question = question,
            .options = options,
            .allow_other = false,
            .is_permission = true,
        }, a, cancel);
        const answer = answer_opt orelse return false;
        defer a.free(answer);
        if (std.mem.eql(u8, answer, "Deny")) return false;

        const grant_write = write_access or std.mem.indexOf(u8, answer, "read + write") != null;
        const persist = can_persist and std.mem.indexOf(u8, answer, "settings.json") != null;
        const granted = try h.grantSandboxPath(a, canonical_dir, grant_write);
        defer a.free(granted);

        if (persist) {
            if (manage.saveSandboxExtraPath(a, io, h.host_cwd, h.environ, grant_write, granted)) |saved_path| {
                defer a.free(saved_path);
                if (writer.write_notice) |write_n| {
                    const note = std.fmt.allocPrint(a, "Saved {s} to settings.json", .{granted}) catch null;
                    defer if (note) |n| a.free(n);
                    if (note) |n| write_n(writer.context, n) catch {};
                }
            } else |_| {}
        }
        return true;
    }

    fn resetCancelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.interrupt) |int| {
            int.reset();
            if (shutdown_requested.load(.acquire)) int.trigger();
        }
    }

    fn triggerCancelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.interrupt) |int| int.trigger();
    }

    fn writeNoticeErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return;
            if (writer.write_notice) |write| try write(writer.context, text);
        }
    }

    fn setLiveWriterErased(context: *anyopaque, writer: if (build_options.enable_tui) ?tui.LiveWriter else ?void) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.live_writer = writer;
    }

    fn outSegment(self: *CliAdapter, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                return writer.write_segment(writer.context, prefix, safe, suffix);
            }
        }
        const stdout = std.Io.File.stdout();
        if (prefix.len > 0) try stdout.writeStreamingAll(self.io, prefix);
        if (safe.len > 0) try writeSafe(self.io, stdout, safe);
        if (suffix.len > 0) try stdout.writeStreamingAll(self.io, suffix);
    }

    fn errSegment(self: *CliAdapter, prefix: []const u8, safe: []const u8, suffix: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (self.stderr_is_tty) return writer.write_segment(writer.context, prefix, safe, suffix);
            }
        }
        const stderr = std.Io.File.stderr();
        if (prefix.len > 0) try stderr.writeStreamingAll(self.io, prefix);
        if (safe.len > 0) try writeSafe(self.io, stderr, safe);
        if (suffix.len > 0) try stderr.writeStreamingAll(self.io, suffix);
    }

    fn toolSegment(self: *CliAdapter, text: []const u8, id: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (writer.write_tool_text) |write_tool| return write_tool(writer.context, text, id);
            }
        }
        try self.errSegment(text, "", "");
    }

    fn refreshCachedStats(self: *CliAdapter) void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        const stats = h.sessionStats() catch return;
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.cached_tokens = stats.context_tokens_estimate;
    }

    const StreamRate = struct {
        started_ms: ?i64 = null,
        bytes: u64 = 0,

        fn add(self: *StreamRate, now: i64, text: []const u8) void {
            if (text.len == 0) return;
            if (self.started_ms == null) self.started_ms = now;
            self.bytes +|= text.len;
        }

        fn tokensPerSecond(self: StreamRate, now: i64) ?u64 {
            const elapsed = now -| (self.started_ms orelse return null);
            if (elapsed < 250) return null;
            // Live sampling has no provider tokenizer. Estimate one token per four bytes.
            return (self.bytes *| 250) / @as(u64, @intCast(elapsed));
        }
    };

    fn recordStreamDelta(self: *CliAdapter, text: []const u8) void {
        const now = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.stream_rate.add(now, text);
    }

    fn clearStreamRate(self: *CliAdapter) void {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        self.stream_rate = .{};
    }

    fn updateRequestUsage(self: *CliAdapter, usage: zpi.model.Usage) void {
        self.status_mutex.lockUncancelable(self.io);
        self.req_in_tokens = usage.input_tokens;
        self.req_out_tokens = usage.output_tokens;
        self.req_cache_read_tokens = usage.cache_read_tokens;
        self.req_cache_write_tokens = usage.cache_write_tokens;
        self.status_mutex.unlock(self.io);

        // total_tokens is per-request input + output, not session context occupancy.
        self.refreshCachedStats();
    }

    fn resetLiveUsageAndRefresh(self: *CliAdapter) void {
        self.status_mutex.lockUncancelable(self.io);
        self.committed_in_tokens = 0;
        self.committed_out_tokens = 0;
        self.committed_cache_read_tokens = 0;
        self.committed_cache_write_tokens = 0;
        self.req_in_tokens = 0;
        self.req_out_tokens = 0;
        self.req_cache_read_tokens = 0;
        self.req_cache_write_tokens = 0;
        self.usage_requests = 0;
        self.status_mutex.unlock(self.io);
        self.refreshCachedStats();
    }

    fn cycleThinkingErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| {
            _ = try h.cycleThinking();
        }
    }

    fn isExpanded(self: *CliAdapter) bool {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.expanded_details;
    }

    fn isThinkingExpanded(self: *CliAdapter) bool {
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.thinking_expanded orelse self.expanded_details;
    }

    fn toggleExpandErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        self.expanded_details = !self.expanded_details;
        const expanded = self.expanded_details;
        self.thinking_expanded = expanded;
        self.status_mutex.unlock(self.io);
        return expanded;
    }

    fn pushSteeringErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| try h.pushSteering(text);
    }

    fn turnActiveErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        defer self.status_mutex.unlock(self.io);
        return self.active_turn;
    }

    fn setTurnActiveErased(context: *anyopaque, active: bool) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        self.active_turn = active;
        if (!active) self.stream_rate = .{};
        self.status_mutex.unlock(self.io);
    }

    fn steeringPreviewsErased(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const tui.PendingPreview {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return &.{};
        const snapshots = try h.steeringPreviews(arena);
        const previews = try arena.alloc(tui.PendingPreview, snapshots.len);
        for (snapshots, previews) |snapshot, *preview| {
            preview.* = .{ .key = .{ .kind = .steer, .id = snapshot.id }, .text = snapshot.text };
        }
        return previews;
    }

    fn takeSteeringErased(context: *anyopaque, id: u64, max_bytes: usize, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return null;
        return h.takeSteering(id, max_bytes, allocator);
    }

    fn drainSteeringErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror![][]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| return try h.drainSteering(allocator);
        return try allocator.alloc([]u8, 0);
    }

    fn errorHintErased(err: anyerror) ?[]const u8 {
        return if (error_hint.hintFor(@errorName(err))) |hint| hint.text else null;
    }

    fn renderBlockErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        kind: []const u8,
        lang: []const u8,
        content: []const u8,
        width: usize,
        color_mode: []const u8,
        theme_name: []const u8,
    ) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return null;
        return h.renderBlock(a, kind, lang, content, width, color_mode, theme_name);
    }

    fn statusInfoErased(context: *anyopaque) tui.components.chrome.FooterInfo {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return .{};
        const status = h.statusSummary();
        const cost_cfg = status.cost;
        self.status_mutex.lockUncancelable(self.io);
        const tokens = self.cached_tokens;
        const in_tok = self.committed_in_tokens +| self.req_in_tokens;
        const out_tok = self.committed_out_tokens +| self.req_out_tokens;
        const cr_tok = self.committed_cache_read_tokens +| self.req_cache_read_tokens;
        const cw_tok = self.committed_cache_write_tokens +| self.req_cache_write_tokens;
        const expanded = self.expanded_details;
        const rate = self.stream_rate;
        self.status_mutex.unlock(self.io);
        const sub = h.subagentUsageSummary();
        const comp = h.compactionUsageSummary();
        const all_in = in_tok +| sub.usage.input_tokens +| comp.usage.input_tokens;
        const all_out = out_tok +| sub.usage.output_tokens +| comp.usage.output_tokens;
        const all_cr = cr_tok +| sub.usage.cache_read_tokens +| comp.usage.cache_read_tokens;
        const all_cw = cw_tok +| sub.usage.cache_write_tokens +| comp.usage.cache_write_tokens;
        const hit_pct: ?u8 = if (harness.ModelCost.cacheHitPercent(status.api, all_in, all_cr, all_cw)) |pct|
            @intFromFloat(@min(100.0, @max(0.0, @round(pct))))
        else
            null;
        const est_usd: ?f64 = if (cost_cfg) |pricing|
            if (!pricing.isZero()) pricing.estimateUsdForApi(status.api, all_in, all_out, all_cr, all_cw) else null
        else
            null;
        var info = tui.components.chrome.FooterInfo{
            .provider = status.provider,
            .model = status.model,
            .thinking_level = @tagName(status.thinking_level),
            .cwd = status.cwd,
            .input_tokens = all_in,
            .output_tokens = all_out,
            .cache_hit_pct = hit_pct,
            .estimated_cost_usd = est_usd,
            .stream_tokens_per_second = rate.tokensPerSecond(std.Io.Timestamp.now(self.io, .awake).toMilliseconds()),
            .context_tokens = tokens,
            .context_window = status.context_window,
            .steering_count = h.steeringCount(),
            .bg_running_count = h.bgRunningCount(),
            .mcp_count = h.mcp_server_names.len,
            .secure_mode = h.security_policy.mode == .secure,
            .full_access = h.full_access,
            .sandbox_active = h.sandbox.isConfined(),
            .sandbox_degraded = h.sandbox_degraded,
            .sandbox_off = !h.sandbox.isConfined() and !h.sandbox_degraded,
            .plan_mode = h.plan_mode,
            .expanded = expanded,
        };
        var todo_buf: [96]u8 = undefined;
        const todo_summary = h.formatTodoFooter(&todo_buf);
        if (todo_summary.len > 0) info.setTodoSummary(todo_summary);
        info.git_branch_len = tui.components.chrome.detectGitBranch(self.io, status.cwd, &info.git_branch_buf);
        return info;
    }

    const formatToolArgSummary = tool_summary.formatToolArgSummary;
    const formatSubagentSummaryAlloc = tool_summary.formatSubagentSummaryAlloc;
    const extractToolArgSummary = tool_summary.extractToolArgSummary;

    fn pasteImageErased(context: *anyopaque) anyerror!zpi.model.Image {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return error.SessionUnavailable;
        const process = try h.authorizeWithoutPrompt(.{ .capability = .process_exec, .source = .system, .target = .{ .kind = .command } }, null);
        if (!process.result.allowed()) return error.CapabilityDenied;
        const clipboard = try h.authorizeWithoutPrompt(.{ .capability = .clipboard_read, .source = .system }, process.event_id);
        if (!clipboard.result.allowed()) return error.CapabilityDenied;
        const image = @import("clipboard_image").paste(self.io, self.allocator, h.environ, h.settings.image_paste_max_bytes) catch |err| {
            const outcome: zpi.security.Outcome = switch (err) {
                error.ClipboardImageTimeout => .unknown,
                error.Canceled => .cancelled,
                else => .failed,
            };
            try h.auditOutcome(outcome, process);
            try h.auditOutcome(outcome, clipboard);
            return err;
        };
        errdefer self.allocator.free(image.bytes);
        try h.auditOutcome(.allowed, process);
        try h.auditOutcome(.allowed, clipboard);
        return image;
    }

    fn submit(self: *CliAdapter, prompt: []const u8) !void {
        return self.submitWithImages(prompt, &.{});
    }

    fn submitImagesErased(context: *anyopaque, prompt: []const u8, images: []const zpi.model.Image) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.submitWithImages(prompt, images);
    }

    fn reportHerdrState(self: *CliAdapter, state: []const u8) !void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        return herdr_integration.reportState(self.io, h, &self.herdr_seq, state);
    }

    fn releaseHerdrAgent(self: *CliAdapter) !void {
        if (self.mode != .interactive) return;
        const h = self.harness orelse return;
        return herdr_integration.releaseAgent(self.io, h, &self.herdr_seq);
    }

    fn finishMarkdown(self: *CliAdapter) !void {
        if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
            if (writer.finish_markdown) |finish| try finish(writer.context);
        };
    }

    fn finishThinking(self: *CliAdapter) !void {
        if (self.in_thinking) {
            self.in_thinking = false;
            try self.errSegment("\n", "", "");
        }
        if (comptime build_options.enable_tui) {
            if (self.live_thinking.items.len == 0 and !self.live_thinking_truncated) return;
            defer self.live_thinking.clearRetainingCapacity();
            defer self.live_thinking_truncated = false;
            const text = std.mem.trim(u8, self.live_thinking.items, " \t\r\n");
            if (text.len == 0 and !self.live_thinking_truncated) return;
            try self.finishMarkdown();
            if (self.live_writer) |writer| {
                if (writer.write_thinking) |write| return write(writer.context, text, self.live_thinking_truncated);
            }
            const rendered = try tui.components.message.formatThinkingBlockAlloc(self.allocator, self.tui_theme, text, self.live_thinking_truncated, self.isThinkingExpanded());
            defer self.allocator.free(rendered);
            try self.errSegment(rendered, "", "");
        }
    }

    fn submitWithImages(self: *CliAdapter, prompt: []const u8, images: []const zpi.model.Image) !void {
        self.turn_user_committed = false;
        self.in_goal = false;
        defer self.in_goal = false;
        const result = try self.harness.?.submitWithImages(prompt, images);
        if (result.handled) return;
        try self.finishThinking();
        if (self.output_schema) |loaded_schema| {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();
            var current_text = result.final_text;
            var attempt: usize = 0;
            const max_repairs: usize = 2;
            const validated_json: []const u8 = while (true) {
                switch (try output_schema_mod.validateResponse(sa, loaded_schema.schema_value, current_text)) {
                    .valid => |clean| break clean,
                    .invalid => |reason| {
                        if (attempt >= max_repairs) return error.OutputSchemaValidationFailed;
                        attempt += 1;
                        const repair_prompt = try std.fmt.allocPrint(
                            sa,
                            "Your previous response did not conform to the required JSON Schema ({s}). Reply with ONLY a valid JSON value matching the schema, with no surrounding prose or markdown fences.",
                            .{reason},
                        );
                        const repair_res = try self.harness.?.submit(repair_prompt);
                        current_text = repair_res.final_text;
                    },
                }
            };
            if (self.mode == .json) {
                try self.json(.{ .type = "structured_output", .valid = true, .text = validated_json });
            } else if (self.mode == .print) {
                try std.Io.File.stdout().writeStreamingAll(self.io, validated_json);
                try self.outSegment("\n", "", "");
            } else {
                try self.outSegment("\n", "", "");
            }
            self.refreshCachedStats();
            return;
        }
        if (self.mode == .print and result.final_text.len > 0) {
            try std.Io.File.stdout().writeStreamingAll(self.io, result.final_text);
        }
        if (self.mode != .json) try self.outSegment("\n", "", "");
        self.refreshCachedStats();
    }

    fn submitErased(context: *anyopaque, prompt: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.submit(prompt);
    }

    fn runUserShellErased(context: *anyopaque, allocator: std.mem.Allocator, command: []const u8, cancel: ?zpi.model.Cancel) anyerror!zpi.agent.ToolResult {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.executeUserShell(allocator, command, cancel);
    }

    fn runPluginCommandErased(context: *anyopaque, allocator: std.mem.Allocator, name: []const u8, arguments: []const u8, cancel: ?zpi.model.Cancel) anyerror!zpi.agent.ToolResult {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.runPluginCommand(allocator, name, arguments, cancel, null);
    }

    fn pluginEpochErased(context: *anyopaque) u64 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.plugin_epoch;
    }

    fn showPluginCommandErased(context: *anyopaque, raw: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const command = tui.splitPluginCommand(raw);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const cancel = self.harness.?.runtime.cancel;
        const result = try self.harness.?.runPluginCommand(scratch.allocator(), command.name, command.arguments, cancel, .{ .context = self, .emit = pluginCommandProgress });
        const safe = try tui.terminal.safeUtf8Alloc(scratch.allocator(), result.text);
        try self.outSegment("", safe, if (std.mem.endsWith(u8, safe, "\n")) "" else "\n");
    }

    fn pluginCommandProgress(context: ?*anyopaque, update: zpi.agent.ToolResult) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context.?));
        self.showPluginProgress(update.text);
    }

    fn showPluginProgress(self: *CliAdapter, text: []const u8) void {
        if (comptime build_options.enable_tui) {
            const writer = self.live_writer orelse return;
            const set_progress = writer.set_progress orelse return;
            set_progress(writer.context, null, text);
        }
    }

    fn recordUserShellResultErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.harness.?.recordUserShellResult(text);
    }

    fn modelSourceErased(context: *anyopaque) anyerror!?tui.ModelSource {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const outcome = try self.harness.?.switchModel("");
        var listed = switch (outcome) {
            .listed => |l| l,
            .switched => unreachable,
        };
        errdefer listed.deinit();

        const State = struct {
            allocator: std.mem.Allocator,
            listed: harness.ModelList,
            items: []tui.ModelItem,
            active: ?usize,
            fn item(ctx: *anyopaque, idx: usize) tui.ModelItem {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                return st.items[idx];
            }
            fn deinit(ctx: *anyopaque) void {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                const alloc = st.allocator;
                st.listed.deinit();
                alloc.destroy(st);
            }
        };
        const list_alloc = listed.arena.allocator();
        const items = try list_alloc.alloc(tui.ModelItem, listed.choices.len);
        var active: ?usize = null;
        for (listed.choices, items, 0..) |choice, *dst, idx| {
            const is_active = std.mem.eql(u8, choice.provider, listed.active_provider) and std.mem.eql(u8, choice.id, listed.active_model);
            if (is_active) active = idx;
            dst.* = .{
                .ref = try std.fmt.allocPrint(list_alloc, "{s}/{s}", .{ choice.provider, choice.id }),
                .api = @tagName(choice.api),
                .is_active = is_active,
            };
        }
        const st = try self.allocator.create(State);
        st.* = .{
            .allocator = self.allocator,
            .listed = listed,
            .items = items,
            .active = active,
        };
        return .{
            .context = st,
            .len = items.len,
            .active = active,
            .item = State.item,
            .deinit = State.deinit,
        };
    }

    fn switchModelErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (arg.len > 0 and turnActiveErased(context)) {
            const pending = try self.allocator.dupe(u8, arg);
            self.status_mutex.lockUncancelable(self.io);
            const previous = self.pending_model;
            self.pending_model = pending;
            self.status_mutex.unlock(self.io);
            if (previous) |model| self.allocator.free(model);
            try writeNoticeErased(context, "Model switch scheduled for the next request");
            return;
        }
        try self.switchModelNow(arg);
    }

    fn applyPendingModelErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.status_mutex.lockUncancelable(self.io);
        const pending = self.pending_model;
        self.pending_model = null;
        self.status_mutex.unlock(self.io);
        if (pending) |model| {
            defer self.allocator.free(model);
            self.switchModelNow(model) catch |err| {
                self.outSegment("zpi: model switch failed: ", @errorName(err), "\n") catch {};
            };
        }
    }

    fn switchModelNow(self: *CliAdapter, arg: []const u8) !void {
        var outcome = try self.harness.?.switchModel(arg);
        switch (outcome) {
            .listed => |*listed| {
                defer listed.deinit();
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.allocator);
                try out.print(self.allocator, "Active: {s}/{s} ({s}, thinking: {s})\n", .{
                    listed.active_provider,
                    listed.active_model,
                    @tagName(listed.active_api),
                    @tagName(listed.thinking_level),
                });
                for (listed.choices) |choice| {
                    const active = std.mem.eql(u8, choice.provider, listed.active_provider) and std.mem.eql(u8, choice.id, listed.active_model);
                    try out.print(self.allocator, "{s} {s}/{s} ({s})\n", .{ if (active) "*" else " ", choice.provider, choice.id, @tagName(choice.api) });
                }
                try self.historyTextOrLive(out.items);
            },
            .switched => |status| {
                self.refreshCachedStats();
                const notice = try std.fmt.allocPrint(self.allocator, "[model: {s}/{s} ({s}), thinking: {s}]\n", .{
                    status.provider,
                    status.model,
                    @tagName(status.api),
                    @tagName(status.thinking_level),
                });
                defer self.allocator.free(notice);
                try self.historyTextOrLive(notice);
            },
        }
    }

    fn setThinkingErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const level = try self.harness.?.setThinking(arg);
        self.refreshCachedStats();
        const msg = if (arg.len == 0)
            try std.fmt.allocPrint(self.allocator, "Thinking: {s} (off, minimal, low, medium, high, xhigh, max)\n", .{@tagName(level)})
        else
            try std.fmt.allocPrint(self.allocator, "[thinking: {s}]\n", .{@tagName(level)});
        defer self.allocator.free(msg);
        try self.historyText(msg, false);
    }

    fn compactErased(context: *anyopaque, focus: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        _ = try self.harness.?.compact(focus);
        self.resetLiveUsageAndRefresh();
    }

    fn treeSourceErased(context: *anyopaque) tui.TreeSource {
        const self: *const CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        return .{
            .context = self,
            .len = h.treeCount(),
            .active = h.treeActiveIndex(),
            .item = treeItemErased,
        };
    }

    fn treeItemErased(context: *const anyopaque, index: usize) tui.TreeItem {
        const self: *const CliAdapter = @ptrCast(@alignCast(context));
        const view = self.harness.?.treeEntryAt(index);
        return .{
            .id = view.id,
            .role = view.role,
            .preview = view.preview,
            .depth = view.depth,
            .is_user_message = view.is_user_message,
            .parent_id = view.parent_id,
            .full_text = view.full_text,
        };
    }

    fn treeErased(context: *anyopaque, args: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        var res = try self.harness.?.runTreeCommand(args);
        switch (res) {
            .list => |*page| {
                defer page.deinit();
                var output: std.ArrayList(u8) = .empty;
                defer output.deinit(self.allocator);
                try output.print(self.allocator, "Session tree (active: {s})\n", .{page.active});
                for (page.entries) |entry| {
                    try output.print(self.allocator, "{s} {s} <- {s}  {s}  {s}{s}\n", .{
                        if (entry.is_active) "*" else " ",
                        entry.id,
                        entry.parent_id orelse "root",
                        entry.label,
                        entry.preview,
                        if (entry.preview.len == 72) "..." else "",
                    });
                }
                if (page.earlier_id) |id| try output.print(self.allocator, "Earlier entries: /tree --older {s}\n", .{id});
                try output.appendSlice(self.allocator, "Use /tree ENTRY-ID or /tree --summary ENTRY-ID.\n");
                try self.historyText(output.items, false);
            },
            .already_active => try self.historyText("[already at this entry]\n", false),
            .branched => |b| {
                self.resetLiveUsageAndRefresh();
                self.resetHistoryPagination();
                if (self.fullscreen_view != null) _ = try self.renderSessionHistory();
                const line = try std.fmt.allocPrint(self.allocator, "[branched to {s}{s}]\n", .{ b.target, if (b.summarized) " with summary" else "" });
                defer self.allocator.free(line);
                try self.historyText(line, false);
            },
        }
    }

    fn setThemeErased(context: *anyopaque, preset: tui.theme.Preset, save: bool) anyerror!?[]u8 {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (comptime build_options.enable_tui) {
            self.tui_theme.preset = preset;
        }
        if (save) {
            const h = self.harness orelse return null;
            return try manage.saveTheme(self.allocator, self.io, h.host_cwd, h.environ, preset.name());
        }
        return null;
    }

    fn renameSessionErased(context: *anyopaque, title: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const saved = try h.renameSession(title);
        const msg = try std.fmt.allocPrint(self.allocator, "[session renamed: {s}]\n", .{saved});
        defer self.allocator.free(msg);
        try self.historyText(msg, false);
    }

    fn pluginsInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.formatPluginsStatusAlloc(self.allocator);
        defer self.allocator.free(text);
        try self.historyText(text, false);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    fn mcpInfoErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const probe = std.mem.eql(u8, arg, "ping") or std.mem.eql(u8, arg, "probe") or std.mem.eql(u8, arg, "reconnect");
        const text = try h.formatMcpStatusAlloc(self.allocator, probe);
        defer self.allocator.free(text);
        try self.historyText(text, false);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    fn settingsInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.formatSettingsStatusAlloc(self.allocator);
        defer self.allocator.free(text);
        try self.historyText(text, false);
        if (!std.mem.endsWith(u8, text, "\n")) try self.historyText("\n", false);
    }

    fn sandboxCmdErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "status") or std.mem.eql(u8, trimmed, "list")) {
            const text = try h.formatSandboxStatusAlloc(self.allocator);
            defer self.allocator.free(text);
            try self.historyText(text, false);
            return;
        }
        if (std.mem.startsWith(u8, trimmed, "allow ")) {
            const rest = std.mem.trim(u8, trimmed["allow ".len..], " \t");
            const sp = std.mem.indexOfAny(u8, rest, " \t") orelse {
                try self.historyText("Usage: /sandbox allow <read|write> <path> [--save]\n", false);
                return;
            };
            const mode_tok = rest[0..sp];
            const write_access = if (std.mem.eql(u8, mode_tok, "write") or std.mem.eql(u8, mode_tok, "rw"))
                true
            else if (std.mem.eql(u8, mode_tok, "read") or std.mem.eql(u8, mode_tok, "ro"))
                false
            else {
                try self.historyText("Usage: /sandbox allow <read|write> <path> [--save]\n", false);
                return;
            };
            var path_part = std.mem.trim(u8, rest[sp + 1 ..], " \t");
            var save = false;
            if (std.mem.endsWith(u8, path_part, " --save")) {
                save = true;
                path_part = std.mem.trimEnd(u8, path_part[0 .. path_part.len - " --save".len], " \t");
            } else if (std.mem.startsWith(u8, path_part, "--save ")) {
                save = true;
                path_part = std.mem.trimStart(u8, path_part["--save ".len..], " \t");
            }
            if (path_part.len == 0) {
                try self.historyText("Usage: /sandbox allow <read|write> <path> [--save]\n", false);
                return;
            }
            const canonical_dir = h.resolveGrantDirectory(self.allocator, path_part, write_access) catch |err| {
                const msg = try std.fmt.allocPrint(self.allocator, "zpi: cannot resolve path `{s}`: {s}\n", .{ path_part, @errorName(err) });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
                return;
            };
            defer self.allocator.free(canonical_dir);
            if (std.mem.eql(u8, canonical_dir, "/")) {
                try self.historyText("zpi: refusing to grant `/` (too broad).\n", false);
                return;
            }
            if (save and !zpi.sandbox.isSafeUserGrantDir(canonical_dir, h.environ.get("HOME"))) {
                const msg = try std.fmt.allocPrint(self.allocator, "zpi: refusing to persist sensitive or broad root `{s}` to settings.json (use without --save for session-only access).\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
                return;
            }
            const granted = try h.grantSandboxPath(self.allocator, canonical_dir, write_access);
            defer self.allocator.free(granted);
            if (save) {
                const saved_path = try manage.saveSandboxExtraPath(self.allocator, self.io, h.host_cwd, h.environ, write_access, granted);
                defer self.allocator.free(saved_path);
                const msg = try std.fmt.allocPrint(self.allocator, "Granted {s} access to `{s}` and saved to {s}.\n", .{
                    if (write_access) "read+write" else "read",
                    granted,
                    saved_path,
                });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            } else {
                const msg = try std.fmt.allocPrint(self.allocator, "Granted {s} access to `{s}` for this session.\n", .{
                    if (write_access) "read+write" else "read",
                    granted,
                });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            }
            return;
        }
        if (std.mem.startsWith(u8, trimmed, "remove ")) {
            var path_part = std.mem.trim(u8, trimmed["remove ".len..], " \t");
            var save = false;
            if (std.mem.endsWith(u8, path_part, " --save")) {
                save = true;
                path_part = std.mem.trimEnd(u8, path_part[0 .. path_part.len - " --save".len], " \t");
            } else if (std.mem.startsWith(u8, path_part, "--save ")) {
                save = true;
                path_part = std.mem.trimStart(u8, path_part["--save ".len..], " \t");
            }
            if (path_part.len == 0) {
                try self.historyText("Usage: /sandbox remove <path> [--save]\n", false);
                return;
            }
            const canonical_dir = h.resolveGrantDirectory(self.allocator, path_part, true) catch try self.allocator.dupe(u8, path_part);
            defer self.allocator.free(canonical_dir);
            const removed_live = try h.revokeSandboxPath(canonical_dir);
            if (save) {
                const res = try manage.removeSandboxExtraPath(self.allocator, self.io, h.host_cwd, h.environ, canonical_dir);
                defer self.allocator.free(res.settings_path);
                const msg = if (removed_live or res.removed)
                    try std.fmt.allocPrint(self.allocator, "Removed `{s}` from sandbox paths (updated {s}).\n", .{ canonical_dir, res.settings_path })
                else
                    try std.fmt.allocPrint(self.allocator, "Path `{s}` was not in extra sandbox paths.\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            } else {
                const msg = if (removed_live)
                    try std.fmt.allocPrint(self.allocator, "Removed `{s}` from this session's extra sandbox paths.\n", .{canonical_dir})
                else
                    try std.fmt.allocPrint(self.allocator, "Path `{s}` was not in this session's extra sandbox paths.\n", .{canonical_dir});
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            }
            return;
        }
        if (std.mem.eql(u8, trimmed, "off") or std.mem.startsWith(u8, trimmed, "off ") or
            std.mem.eql(u8, trimmed, "on") or std.mem.startsWith(u8, trimmed, "on ") or
            std.mem.startsWith(u8, trimmed, "mode "))
        {
            var save = false;
            var mode_str: []const u8 = "";
            if (std.mem.eql(u8, trimmed, "off") or std.mem.startsWith(u8, trimmed, "off ")) {
                mode_str = "off";
                const rest = std.mem.trim(u8, trimmed["off".len..], " \t");
                if (std.mem.eql(u8, rest, "--save")) {
                    save = true;
                } else if (rest.len > 0) {
                    try self.historyText("Usage: /sandbox off [--save]\n", false);
                    return;
                }
            } else if (std.mem.eql(u8, trimmed, "on") or std.mem.startsWith(u8, trimmed, "on ")) {
                mode_str = "workspace-write";
                const rest = std.mem.trim(u8, trimmed["on".len..], " \t");
                if (std.mem.eql(u8, rest, "--save")) {
                    save = true;
                } else if (rest.len > 0) {
                    try self.historyText("Usage: /sandbox on [--save]\n", false);
                    return;
                }
            } else {
                var rest = std.mem.trim(u8, trimmed["mode ".len..], " \t");
                if (std.mem.endsWith(u8, rest, " --save")) {
                    save = true;
                    rest = std.mem.trimEnd(u8, rest[0 .. rest.len - " --save".len], " \t");
                } else if (std.mem.startsWith(u8, rest, "--save ")) {
                    save = true;
                    rest = std.mem.trimStart(u8, rest["--save ".len..], " \t");
                }
                mode_str = rest;
            }
            const target_mode = zpi.sandbox.Mode.parse(mode_str) orelse {
                try self.historyText("Usage: /sandbox mode <off|workspace-write|read-only> [--save]\n", false);
                return;
            };
            h.setSandboxMode(target_mode) catch |err| switch (err) {
                error.SandboxRequired => {
                    try self.historyText("zpi: cannot disable sandbox while --require-sandbox, --security secure, or --unattended is active.\n", false);
                    return;
                },
                error.SandboxUnavailable => {
                    try self.historyText("zpi: no OS sandbox backend (Seatbelt/Landlock/bwrap) is available on this host.\n", false);
                    return;
                },
                else => return err,
            };
            if (save) {
                const saved_path = try manage.saveSandboxMode(self.allocator, self.io, h.host_cwd, h.environ, target_mode);
                defer self.allocator.free(saved_path);
                const msg = try std.fmt.allocPrint(self.allocator, "Sandbox mode set to `{s}` ({s}) and saved to {s}.\n", .{
                    target_mode.name(),
                    h.sandbox_summary,
                    saved_path,
                });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            } else {
                const msg = try std.fmt.allocPrint(self.allocator, "Sandbox mode set to `{s}` ({s}) for this session.\n", .{
                    target_mode.name(),
                    h.sandbox_summary,
                });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
            }
            return;
        }
        try self.historyText("Usage: /sandbox [status|off|on|mode <off|workspace-write|read-only>] [--save]\n       /sandbox allow <read|write> <path> [--save]\n       /sandbox remove <path> [--save]\n", false);
    }

    fn detachBashErased(context: *anyopaque) bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return false;
        return h.requestBashDetach();
    }

    fn jobsErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.runJobsCommand(self.allocator, arg);
        defer self.allocator.free(text);
        try self.historyText(text, false);
        try self.historyText("\n", false);
    }

    fn goalInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.goalStatusText(self.allocator);
        defer self.allocator.free(text);
        try self.historyText(text, false);
    }

    fn rewindErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const text = try h.rewind(self.allocator, arg);
        defer self.allocator.free(text);
        if (std.mem.indexOf(u8, text, "branched conversation") != null) {
            self.resetLiveUsageAndRefresh();
            self.resetHistoryPagination();
            if (self.fullscreen_view != null) _ = try self.renderSessionHistory();
        }
        try self.historyText(text, false);
    }

    fn planErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, arg, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "status")) {
            try self.historyText(if (h.plan_mode) "[plan: active (read-only mode) — run `/plan off` to resume editing]\n" else "[plan: inactive — run `/plan` or `/plan on` to enter read-only planning mode]\n", false);
            return;
        }
        const next_state = if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "toggle"))
            !h.plan_mode
        else if (std.mem.eql(u8, trimmed, "on") or std.mem.eql(u8, trimmed, "enable"))
            true
        else if (std.mem.eql(u8, trimmed, "off") or std.mem.eql(u8, trimmed, "disable"))
            false
        else {
            try self.historyText("Usage: /plan [on|off|toggle|status]\n", false);
            return;
        };
        h.setPlanMode(next_state);
        try self.historyText(if (next_state)
            "[plan: enabled (read-only tools only: read/grep/find/ls/web/todo/ask_user). Run `/plan off` when ready to execute.]\n"
        else
            "[plan: disabled — full tool set restored.]\n", false);
    }

    fn taskItemsErased(context: *anyopaque, a: std.mem.Allocator) anyerror![]const tui.TaskItem {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return &.{};
        const snapshots = try h.todoSnapshots(a);
        const items = try a.alloc(tui.TaskItem, snapshots.len);
        for (snapshots, items) |snapshot, *item| {
            item.* = .{
                .text = snapshot.content,
                .status = std.meta.stringToEnum(@FieldType(tui.TaskItem, "status"), snapshot.status) orelse .pending,
            };
        }
        return items;
    }

    fn todoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const list = try h.formatTodoList(self.allocator);
        defer self.allocator.free(list);
        try self.historyTextOrLive(list);
        if (!std.mem.endsWith(u8, list, "\n")) try self.historyTextOrLive("\n");
    }

    fn diffErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const diff_text = try h.gitDiff(self.allocator, arg);
        defer self.allocator.free(diff_text);
        if (comptime build_options.enable_tui) {
            const is_unified = std.mem.indexOf(u8, diff_text, "@@") != null or std.mem.startsWith(u8, diff_text, "diff --git");
            if (is_unified) {
                const cols = tui.terminal.terminalColumns(.stdout());
                if (self.fullscreen_view) |view| {
                    self.diff_seq += 1;
                    var id_buf: [32]u8 = undefined;
                    const diff_id = std.fmt.bufPrint(&id_buf, "cmd_git_diff_{d}", .{self.diff_seq}) catch "cmd_git_diff";
                    const header = try tui.components.tool_card.formatHeaderStatusAlloc(
                        self.allocator,
                        self.tui_theme,
                        "Diff",
                        if (arg.len > 0) arg else "git diff",
                        cols,
                        .ok,
                    );
                    defer self.allocator.free(header);
                    try view.appendToolText(std.mem.trim(u8, header, "\r\n"), diff_id);
                    try view.appendToolDiff(diff_text, diff_id);
                    try view.appendText("\n");
                    return;
                }
                const formatted = try tui.components.diff_view.formatPreview(
                    self.allocator,
                    self.tui_theme,
                    diff_text,
                    cols,
                    tui.components.diff_view.max_rows,
                    true,
                );
                defer self.allocator.free(formatted);
                if (formatted.len > 0) {
                    try self.historyText(formatted, true);
                    return;
                }
            }
        }
        try self.historyText(diff_text, false);
        if (!std.mem.endsWith(u8, diff_text, "\n")) try self.historyText("\n", false);
    }

    fn exportErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const written = try h.exportMarkdown(self.allocator, arg);
        defer self.allocator.free(written);
        const msg = try std.fmt.allocPrint(self.allocator, "[export: saved full active branch to {s}]\n", .{written});
        defer self.allocator.free(msg);
        try self.historyText(msg, false);
    }

    fn historyErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        const trimmed = std.mem.trim(u8, arg, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "full")) {
            self.show_full_history = true;
            _ = try self.renderSessionHistory();
            try self.historyText("[history: showing full active branch including pre-compaction turns]\n", false);
            return;
        }
        if (std.mem.eql(u8, trimmed, "compact")) {
            self.show_full_history = false;
            _ = try self.renderSessionHistory();
            try self.historyText("[history: showing compacted active context only]\n", false);
            return;
        }
        const summary = try h.formatHistorySummary(self.allocator, trimmed);
        defer self.allocator.free(summary);
        try self.historyText(summary, false);
    }

    fn resetBgWakeErased(context: *anyopaque) void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.harness) |h| h.resetBgWake();
    }

    fn popBgNotificationsErased(context: *anyopaque, allocator: std.mem.Allocator) anyerror![]tui.BgNotification {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return try allocator.alloc(tui.BgNotification, 0);
        const raw = try h.popBgNotifications(allocator);
        defer {
            for (raw) |*n| @constCast(n).deinit(allocator);
            allocator.free(raw);
        }
        const out = try allocator.alloc(tui.BgNotification, raw.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |item| {
                allocator.free(item.task_name);
                allocator.free(item.text);
            }
            allocator.free(out);
        }
        for (raw) |n| {
            out[built] = .{
                .task_name = try allocator.dupe(u8, n.task_name),
                .status = @tagName(n.status),
                .text = try allocator.dupe(u8, n.text),
                .trigger = n.trigger,
            };
            built += 1;
        }
        return out;
    }

    fn sessionInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const stats = try h.sessionStats();
        const title_line = if (h.sessionTitle()) |t|
            try std.fmt.allocPrint(self.allocator, "Title: {s}\n", .{t})
        else
            try self.allocator.dupe(u8, "");
        defer self.allocator.free(title_line);
        const info = try std.fmt.allocPrint(
            self.allocator,
            "Session Info\n\n{s}File: {s}\nModel: {s}/{s} ({s}, thinking: {s})\nMessages: {d} total ({d} user, {d} assistant)\nTools: {d} calls, {d} results\nActive entry: {s}\n",
            .{ title_line, stats.file_path orelse "In-memory", stats.provider, stats.model, @tagName(stats.api), @tagName(stats.thinking_level), stats.total_messages, stats.user_messages, stats.assistant_messages, stats.tool_calls, stats.tool_results, stats.active_leaf orelse "root" },
        );
        defer self.allocator.free(info);
        try self.historyText(info, false);
    }

    fn costInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const summary = h.statusSummary();
        const cost_cfg = h.modelCost();
        self.status_mutex.lockUncancelable(self.io);
        const main_in = self.committed_in_tokens +| self.req_in_tokens;
        const main_out = self.committed_out_tokens +| self.req_out_tokens;
        const main_cr = self.committed_cache_read_tokens +| self.req_cache_read_tokens;
        const main_cw = self.committed_cache_write_tokens +| self.req_cache_write_tokens;
        const main_reqs = self.usage_requests;
        self.status_mutex.unlock(self.io);
        const sub = h.subagentUsageSummary();
        const comp = h.compactionUsageSummary();
        const in_tok = main_in +| sub.usage.input_tokens +| comp.usage.input_tokens;
        const out_tok = main_out +| sub.usage.output_tokens +| comp.usage.output_tokens;
        const cache_r = main_cr +| sub.usage.cache_read_tokens +| comp.usage.cache_read_tokens;
        const cache_w = main_cw +| sub.usage.cache_write_tokens +| comp.usage.cache_write_tokens;
        const reqs = main_reqs +| sub.requests +| comp.requests;
        const total_tok: u64 = switch (summary.api) {
            .anthropic_messages => in_tok +| out_tok +| cache_r +| cache_w,
            .openai_completions, .openai_responses, .gemini_generate_content => in_tok +| out_tok,
        };
        const hit_pct = harness.ModelCost.cacheHitPercent(summary.api, in_tok, cache_r, cache_w);
        const cm_stats = h.contextModeStats();

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.print(self.allocator, "Usage, Cache & Cost\n\nModel: {s}/{s} ({s})\nRequests: {d}\nInput tokens: {d}\nOutput tokens: {d}\n", .{ summary.provider, summary.model, summary.api.label(), reqs, in_tok, out_tok });
        if (cache_r > 0 or cache_w > 0) {
            if (hit_pct) |pct| {
                try buf.print(self.allocator, "Prompt cache: {d:.1}% hit rate (read {d}, write {d})\n", .{ pct, cache_r, cache_w });
            } else {
                try buf.print(self.allocator, "Cache read: {d}\nCache write: {d}\n", .{ cache_r, cache_w });
            }
        }
        if (sub.requests > 0) {
            try buf.print(self.allocator, "Subagents: {d} request(s) ({d} in / {d} out tokens)\n", .{ sub.requests, sub.usage.input_tokens, sub.usage.output_tokens });
        }
        if (comp.requests > 0) {
            try buf.print(self.allocator, "Compaction: {d} request(s) ({d} in / {d} out tokens)\n", .{ comp.requests, comp.usage.input_tokens, comp.usage.output_tokens });
        }
        try buf.print(self.allocator, "Total tokens: {d}\n", .{total_tok});
        if (cost_cfg) |pricing| {
            const usd = pricing.estimateUsdForApi(summary.api, in_tok, out_tok, cache_r, cache_w);
            try buf.print(self.allocator, "Estimated cost: ${d:.6} (rates/1M: in=${d:.3}, out=${d:.3}", .{ usd, pricing.input, pricing.output });
            if (pricing.cache_read > 0) try buf.print(self.allocator, ", cache_r=${d:.3}", .{pricing.cache_read});
            if (pricing.cache_write > 0) try buf.print(self.allocator, ", cache_w=${d:.3}", .{pricing.cache_write});
            try buf.appendSlice(self.allocator, ")\n");
            if (cache_r > 0) {
                const sav = pricing.estimateCacheSavingsUsd(cache_r, cache_w);
                if (sav.gross_usd > 0) {
                    try buf.print(self.allocator, "Cache savings: ~${d:.6} net (gross read savings ${d:.6})\n", .{ sav.net_usd, sav.gross_usd });
                }
            }
        } else {
            try buf.appendSlice(self.allocator, "Estimated cost: pricing not configured in models.json\n");
        }
        try buf.print(
            self.allocator,
            "\nContext Mode ({s}, threshold {d} KiB): {d} indexed ({d} active), saved ~{d} tok ({d}B -> {d}B)",
            .{ cm_stats.mode.name(), cm_stats.threshold_bytes / 1024, cm_stats.indexed_count, cm_stats.active_entries, cm_stats.tokens_saved_estimate, cm_stats.raw_bytes_total, cm_stats.digest_bytes_total },
        );
        if (cost_cfg) |pricing| {
            const cm_usd = pricing.estimateInputSavingsUsd(cm_stats.tokens_saved_estimate);
            if (cm_usd > 0) try buf.print(self.allocator, " (~${d:.5} input saved)", .{cm_usd});
        }
        if (cm_stats.search_calls > 0 or cm_stats.read_calls > 0) {
            try buf.print(self.allocator, " · {d} searches, {d} reads", .{ cm_stats.search_calls, cm_stats.read_calls });
        }
        try buf.append(self.allocator, '\n');

        const tool_buckets = h.toolContextBreakdownAlloc(self.allocator) catch &.{};
        defer if (tool_buckets.len > 0) self.allocator.free(tool_buckets);
        if (tool_buckets.len > 0) {
            try buf.appendSlice(self.allocator, "\nTop tool outputs in active context:\n");
            const show_n = @min(tool_buckets.len, 6);
            for (tool_buckets[0..show_n]) |tb| {
                try buf.print(self.allocator, "  {s}: ~{d} tok ({d} call(s))\n", .{ tb.name, tb.tokens, tb.calls });
            }
        }
        try self.historyText(buf.items, false);
    }

    fn contextInfoErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        if (std.mem.eql(u8, arg, "trust") or std.mem.eql(u8, arg, "trust --save")) {
            const save = std.mem.eql(u8, arg, "trust --save");
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const doc = try context_files.load(self.io, h.arena.allocator(), scratch.allocator(), h.cwd, .{ .flag = true });
            if (doc.files.len == 0) {
                try self.historyText("No project context files (AGENTS.md/CLAUDE.md) found in workspace.\n", false);
                return;
            }
            const formatted = try context_files.formatPrompt(h.arena.allocator(), doc);
            h.setProjectContext(formatted);
            try h.applyProjectContext();
            if (save) {
                try saveProjectContextTrust(self.io, scratch.allocator(), h.cwd);
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.print(self.allocator, "[context: loaded {d} project context file(s):", .{doc.files.len});
            for (doc.files) |f| try out.print(self.allocator, " {s}", .{f.name});
            if (save) try out.appendSlice(self.allocator, " (saved to .zpi/agent/settings.json)");
            try out.appendSlice(self.allocator, "]\n");
            try self.historyText(out.items, false);
            return;
        }
        if (std.mem.startsWith(u8, arg, "mode")) {
            const val = std.mem.trim(u8, arg["mode".len..], " \t");
            if (val.len == 0) {
                const st = h.contextModeStats();
                const msg = try std.fmt.allocPrint(self.allocator, "Context Mode: {s} (threshold {d} KiB, {d} indexed, ~{d} tok saved)\nUsage: /context mode <auto|on|off>\n", .{ st.mode.name(), st.threshold_bytes / 1024, st.indexed_count, st.tokens_saved_estimate });
                defer self.allocator.free(msg);
                try self.historyText(msg, false);
                return;
            }
            const parsed_mode = zpi.context_store.Mode.parse(val) orelse {
                try self.historyText("Invalid Context Mode. Use: /context mode <auto|on|off>\n", false);
                return;
            };
            h.setContextMode(parsed_mode);
            const st = h.contextModeStats();
            const msg = try std.fmt.allocPrint(self.allocator, "[context: mode set to {s} (threshold {d} KiB)]\n", .{ st.mode.name(), st.threshold_bytes / 1024 });
            defer self.allocator.free(msg);
            try self.historyText(msg, false);
            return;
        }
        if (std.mem.eql(u8, arg, "list")) {
            const entries = try h.listContextEntriesAlloc(self.allocator);
            defer harness.Harness.freeContextEntries(self.allocator, entries);
            if (entries.len == 0) {
                try self.historyText("Context Mode index is empty.\n", false);
                return;
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            const st = h.contextModeStats();
            try out.print(self.allocator, "Context Mode Indexed Outputs ({d} active, ~{d} tok saved):\n", .{ entries.len, st.tokens_saved_estimate });
            for (entries) |entry| {
                try out.print(self.allocator, "  {s}  [{s}{s}]  {d} lines · {d}B -> {d}B", .{ entry.id, entry.tool_name, if (entry.is_error) " ERR" else "", entry.line_count, entry.raw_bytes, entry.digest_bytes });
                if (entry.hint.len > 0) try out.print(self.allocator, " · {s}", .{entry.hint});
                try out.append(self.allocator, '\n');
            }
            try self.historyText(out.items, false);
            return;
        }
        if (std.mem.eql(u8, arg, "clear")) {
            h.clearContextStore();
            try self.historyText("[context: cleared Context Mode index]\n", false);
            return;
        }
        if (arg.len > 0) {
            try self.historyText("Usage: /context | /context mode <auto|on|off> | /context list | /context clear | /context trust [--save]\n", false);
            return;
        }
        const ctx = try h.contextSummary();
        const b = ctx.breakdown;
        const used_tokens = if (ctx.effective_tokens > 0) ctx.effective_tokens else b.total_tokens;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        try buf.print(self.allocator, "Context Breakdown\n\nModel: {s}/{s}\n", .{ ctx.provider, ctx.model });
        if (ctx.context_window > 0) {
            const pct = @min(@as(u64, 100), (used_tokens *| 100) / @as(u64, ctx.context_window));
            if (ctx.anchored) {
                try buf.print(self.allocator, "Context usage: {d} / {d} tokens ({d}%) [provider-anchored at {d} msgs + estimated delta]\n", .{ used_tokens, ctx.context_window, pct, ctx.anchored_messages });
            } else {
                try buf.print(self.allocator, "Estimated usage: ~{d} / {d} tokens ({d}%) [UTF-16 char estimate; calibrates after first turn]\n", .{ used_tokens, ctx.context_window, pct });
            }
        } else if (ctx.anchored) {
            try buf.print(self.allocator, "Context usage: {d} tokens [provider-anchored at {d} msgs; context window not configured]\n", .{ used_tokens, ctx.anchored_messages });
        } else {
            try buf.print(self.allocator, "Estimated usage: ~{d} tokens [UTF-16 char estimate; context window not configured]\n", .{used_tokens});
        }
        try buf.print(self.allocator, "\n  System prompt:    ~{d} tok", .{b.system_tokens});
        if (ctx.project_context_tokens > 0 or ctx.skills_tokens > 0) {
            try buf.print(self.allocator, " (project context ~{d}, skills ~{d})", .{ ctx.project_context_tokens, ctx.skills_tokens });
        }
        try buf.print(
            self.allocator,
            "\n  User messages:    ~{d} tok ({d})\n  Assistant msgs:   ~{d} tok ({d})\n  Tool results:     ~{d} tok ({d})\n  Tool definitions: ~{d} tok ({d} enabled)\n",
            .{ b.user_tokens, b.user_messages, b.assistant_tokens, b.assistant_messages, b.tool_result_tokens, b.tool_result_messages, b.tool_definition_tokens, b.tool_count },
        );
        const cm_stats = h.contextModeStats();
        const om_stats = h.observationMaskingStats();
        try buf.print(
            self.allocator,
            "\n  Context Mode:     {s} (threshold {d} KiB; {d} indexed, ~{d} tok saved)\n",
            .{ cm_stats.mode.name(), cm_stats.threshold_bytes / 1024, cm_stats.indexed_count, cm_stats.tokens_saved_estimate },
        );
        if (om_stats.enabled) {
            if (om_stats.images_pruned > 0) {
                try buf.print(
                    self.allocator,
                    "  Obs. masking:     on (last turn folded {d} result(s), {d} image(s), {d}B saved)\n",
                    .{ om_stats.masked_count, om_stats.images_pruned, om_stats.bytes_saved },
                );
            } else {
                try buf.print(
                    self.allocator,
                    "  Obs. masking:     on (last turn folded {d} result(s), {d}B saved)\n",
                    .{ om_stats.masked_count, om_stats.bytes_saved },
                );
            }
        }
        const tool_buckets = h.toolContextBreakdownAlloc(self.allocator) catch &.{};
        defer if (tool_buckets.len > 0) self.allocator.free(tool_buckets);
        if (tool_buckets.len > 0) {
            try buf.appendSlice(self.allocator, "  By tool:         ");
            const show_n = @min(tool_buckets.len, 5);
            for (tool_buckets[0..show_n], 0..) |tb, i| {
                if (i > 0) try buf.appendSlice(self.allocator, ", ");
                try buf.print(self.allocator, "{s} ~{d} tok ({d})", .{ tb.name, tb.tokens, tb.calls });
            }
            try buf.append(self.allocator, '\n');
        }
        if (h.project_context == null) {
            const probe_rep = context_files.probe(self.io, self.allocator, h.cwd) catch null;
            if (probe_rep) |rep| {
                if (rep.present > 0) {
                    try buf.print(self.allocator, "\n  Project context:  {d} file(s) detected (not loaded; run `/context trust` or `/context trust --save`)\n", .{rep.present});
                }
            }
        }
        try self.historyText(buf.items, false);
    }

    fn fullAccessErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        try self.harness.?.enableFullAccess();
        try self.historyText("FULL ACCESS enabled for this process. Sandbox off. Child environment inherited.\n", false);
    }

    fn securityInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var buffer: [512]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &buffer,
            "Security mode: {s}\nSandbox: {s} (network {s})\nChild environment: {s}\nAudit log: {s}\nPersistent policy: {s}\nChange startup settings with --security or settings.json, then restart Zpi.\n",
            .{ @tagName(h.security_policy.mode), h.sandbox.mode.name(), @tagName(h.sandbox.network), @tagName(h.sandbox.env_isolation), if (h.audit_sink.enabled()) "enabled" else "disabled", if (h.security_policy.active_scopes.persistent) "loaded" else "not loaded" },
        );
        try self.historyText(text, false);
    }

    fn authInfoErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var args_list: std.ArrayList([:0]const u8) = .empty;
        try args_list.append(a, "status");
        if (h.models_file) |mf| {
            try args_list.append(a, "--models-file");
            try args_list.append(a, try a.dupeSentinel(u8, mf, 0));
        }

        var out: std.Io.Writer.Allocating = .init(a);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, args_list.items, null, &out.writer);
        try self.historyText(out.written(), false);
    }

    fn authLoginErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        var args_list: std.ArrayList([:0]const u8) = .empty;
        try args_list.append(a, "login");
        var it = std.mem.tokenizeAny(u8, raw_arg, " \t");
        while (it.next()) |tok| {
            try args_list.append(a, try a.dupeSentinel(u8, tok, 0));
        }
        if (args_list.items.len < 2) return error.InvalidAuthArguments;

        var buf: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(self.io, &buf);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, args_list.items, null, &stdout.interface);
        try stdout.interface.flush();

        h.reloadAuth() catch {};
        const notice = try std.fmt.allocPrint(a, "Authenticated provider '{s}' (saved to auth.json, mode 0600).\n", .{args_list.items[1]});
        try self.historyText(notice, false);
    }

    fn authLogoutErased(context: *anyopaque, raw_arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        const provider = std.mem.trim(u8, raw_arg, " \t");
        if (provider.len == 0) return error.InvalidAuthArguments;
        const prov_z = try a.dupeSentinel(u8, provider, 0);

        var out: std.Io.Writer.Allocating = .init(a);
        try manage.runAuth(self.io, a, h.host_cwd, h.environ, &.{ "logout", prov_z }, null, &out.writer);
        h.reloadAuth() catch {};
        try self.historyText(out.written(), false);
    }

    fn sessionSourceErased(context: *anyopaque) anyerror!?tui.SessionSource {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness.?;
        const listing_started = perf_trace.now(self.io);
        const candidates = try h.listSessions(self.allocator);
        perf_trace.report(self.io, self.trace_perf, "resume.list_sessions", listing_started);
        errdefer harness.freeSessionList(self.allocator, candidates);

        const State = struct {
            allocator: std.mem.Allocator,
            candidates: []harness.SessionCandidate,
            items: []tui.SessionItem,
            labels: [][]u8,
            active: ?usize,
            fn item(ctx: *anyopaque, idx: usize) tui.SessionItem {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                return st.items[idx];
            }
            fn deinit(ctx: *anyopaque) void {
                const st: *@This() = @ptrCast(@alignCast(ctx));
                const alloc = st.allocator;
                for (st.labels) |lbl| alloc.free(lbl);
                alloc.free(st.labels);
                alloc.free(st.items);
                harness.freeSessionList(alloc, st.candidates);
                alloc.destroy(st);
            }
        };

        const items = try self.allocator.alloc(tui.SessionItem, candidates.len);
        errdefer self.allocator.free(items);
        const labels = try self.allocator.alloc([]u8, candidates.len);
        errdefer self.allocator.free(labels);

        var built_labels: usize = 0;
        errdefer for (labels[0..built_labels]) |lbl| self.allocator.free(lbl);

        const active_path = h.store.file_path;
        var active: ?usize = null;
        for (candidates, items, labels, 0..) |cand, *dst, *lbl, idx| {
            const is_active = if (active_path) |ap| std.mem.eql(u8, ap, cand.path) else false;
            if (is_active) active = idx;
            lbl.* = try std.fmt.allocPrint(self.allocator, "{s} ({d} msgs)", .{ cand.basename, cand.message_count });
            built_labels += 1;
            dst.* = .{
                .path = cand.path,
                .label = lbl.*,
                .preview = cand.preview,
                .is_active = is_active,
            };
        }
        const st = try self.allocator.create(State);
        st.* = .{
            .allocator = self.allocator,
            .candidates = candidates,
            .items = items,
            .labels = labels,
            .active = active,
        };
        return .{
            .context = st,
            .len = items.len,
            .active = active,
            .item = State.item,
            .deinit = State.deinit,
        };
    }

    fn renderInitialHistoryErased(context: *anyopaque) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return try self.renderSessionHistory();
    }

    fn renderFullscreenHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        self.fullscreen_view = view;
        return self.renderSessionHistory();
    }

    fn loadOlderHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const load_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.load_older", load_started);
        if (!self.history_pagination_initialized or self.history_render_start == 0) return false;
        self.history_render_end = self.history_render_start;
        self.history_render_start = self.history_render_end -| self.history_page_size;
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    fn loadNewerHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const load_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.load_newer", load_started);
        if (!self.history_pagination_initialized or self.history_render_end >= self.history_total_count) return false;
        self.history_total_count = try self.currentHistoryCount();
        if (self.history_render_end >= self.history_total_count) return false;
        self.history_render_start = self.history_render_end;
        self.history_render_end = @min(self.history_total_count, self.history_render_start +| self.history_page_size);
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    fn renderLatestHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        // Live turns append to the visible tail after the last history render.
        if (self.history_render_end >= self.history_total_count) return false;
        const total = try self.currentHistoryCount();
        self.history_total_count = total;
        self.history_render_end = self.history_total_count;
        self.history_render_start = self.history_render_end -| self.history_page_size;
        self.history_pagination_initialized = true;
        self.history_source_full = self.show_full_history;
        self.fullscreen_view = view;
        _ = try self.renderSessionHistory();
        return true;
    }

    fn renderAllHistoryErased(context: *anyopaque, view: *tui.ConversationView) anyerror!bool {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        if (self.history_render_start == 0 and self.history_render_end >= self.history_total_count) return false;
        self.history_total_count = try self.currentHistoryCount();
        self.history_render_start = 0;
        self.history_render_end = self.history_total_count;
        self.history_pagination_initialized = true;
        self.history_source_full = self.show_full_history;
        self.fullscreen_view = view;
        return self.renderSessionHistory();
    }

    fn currentHistoryCount(self: *CliAdapter) !usize {
        const h = self.harness orelse return 0;
        const projected = if (self.show_full_history)
            try h.store.activePath(self.allocator)
        else
            try h.store.projectedActivePath(self.allocator);
        defer self.allocator.free(projected);
        return projected.len;
    }

    fn renderSavedSessionOnExitErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return;
        if (h.store.pending_create) return;
        const session_path = h.store.file_path orelse return;
        try std.Io.File.stdout().writeStreamingAll(self.io, "Saved session: ");
        try writeSafe(self.io, .stdout(), std.fs.path.basename(session_path));
        try std.Io.File.stdout().writeStreamingAll(self.io, "\n");
    }

    fn resetHistoryPagination(self: *CliAdapter) void {
        self.history_pagination_initialized = false;
        self.history_render_start = 0;
        self.history_render_end = 0;
        self.history_total_count = 0;
        self.history_page_size = self.defaultHistoryPageSize();
    }

    fn defaultHistoryPageSize(self: *const CliAdapter) usize {
        _ = self;
        if (comptime build_options.enable_tui) {
            const rows = tui.terminal.terminalSize(std.Io.File.stdout()).row;
            // Projected entries average a few transcript rows. Keep initial
            // work near one usable screen and cap redraw cost on tall terms.
            return @min(24, @max(4, @as(usize, rows) / 3));
        } else return 8;
    }

    fn historyTextOrLive(self: *CliAdapter, text: []const u8) !void {
        if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
            return writer.write_segment(writer.context, "", text, "");
        };
        return self.historyText(text, false);
    }

    fn historyText(self: *CliAdapter, text: []const u8, styled: bool) !void {
        if (comptime build_options.enable_tui) {
            if (self.fullscreen_view) |view| {
                if (styled) return view.appendText(text);
                const safe = try tui.terminal.safeUtf8Alloc(self.allocator, text);
                defer self.allocator.free(safe);
                return view.appendText(safe);
            }
        }
        if (styled) return std.Io.File.stdout().writeStreamingAll(self.io, text);
        return writeSafe(self.io, .stdout(), text);
    }

    const HistoryOutput = struct {
        cli: *CliAdapter,
        writer: *std.Io.Writer,

        fn text(self: HistoryOutput, bytes: []const u8, styled: bool) !void {
            if (comptime build_options.enable_tui) {
                if (self.cli.fullscreen_view != null) return self.cli.historyText(bytes, styled);
            }
            if (styled) return self.writer.writeAll(bytes);
            return writeSafeText(self.writer, bytes);
        }
    };

    fn renderSessionHistory(self: *CliAdapter) anyerror!bool {
        const render_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "history.render", render_started);
        const h = self.harness orelse return false;
        const projected = if (self.show_full_history)
            try h.store.activePath(self.allocator)
        else
            try h.store.projectedActivePath(self.allocator);
        defer self.allocator.free(projected);

        // Keep one bounded history window in the transcript. Older and newer
        // pages are swapped in at the scroll boundaries, so a long session
        // does not grow into a full-history render as the user browses it.
        const history_source_changed = self.history_pagination_initialized and self.history_source_full != self.show_full_history;
        if (!self.history_pagination_initialized or history_source_changed) {
            self.history_pagination_initialized = true;
            self.history_source_full = self.show_full_history;
            self.history_page_size = self.defaultHistoryPageSize();
            self.history_total_count = projected.len;
            self.history_render_end = projected.len;
            self.history_render_start = if (comptime build_options.enable_tui)
                if (self.fullscreen_view != null) projected.len -| self.history_page_size else 0
            else
                0;
        } else if (self.history_total_count != projected.len) {
            const was_following_tail = self.history_render_end >= self.history_total_count;
            self.history_total_count = projected.len;
            if (was_following_tail) {
                self.history_render_end = projected.len;
                self.history_render_start = if (comptime build_options.enable_tui)
                    if (self.fullscreen_view != null) projected.len -| self.history_page_size else 0
                else
                    0;
            } else {
                self.history_render_end = @min(self.history_render_end, projected.len);
                self.history_render_start = @min(self.history_render_start, self.history_render_end);
            }
        }
        const render_start = @min(self.history_render_start, projected.len);
        const render_end = @min(@max(self.history_render_end, render_start), projected.len);

        if (comptime build_options.enable_tui) if (self.fullscreen_view) |view| view.clear();
        var has_visible = false;
        for (projected) |entry| {
            if (entry.message.role != .system) {
                has_visible = true;
                break;
            }
        }

        const stdout = std.Io.File.stdout();
        // Keep a fixed-size output buffer and flush the final chunk before the editor paints.
        var storage: [32 * 1024]u8 = undefined;
        var writer = stdout.writerStreaming(self.io, &storage);
        const output = HistoryOutput{ .cli = self, .writer = &writer.interface };
        const cols = if (comptime build_options.enable_tui) tui.terminal.terminalColumns(stdout) else 80;
        const wrap_cols = @max(@as(usize, 1), cols -| 1);
        const hide_thinking = h.settings.hide_thinking_block;
        const expanded = if (comptime build_options.enable_tui) self.isExpanded() else false;

        var tool_outcome: std.StringHashMapUnmanaged(bool) = .empty;
        defer tool_outcome.deinit(self.allocator);
        // Tool calls and outcomes can straddle a page boundary. Build status
        // from the complete path while formatting only the current window.
        for (projected) |entry| {
            if (entry.message.role != .tool_result) continue;
            if (entry.message.tool_call_id) |tid| {
                try tool_outcome.put(self.allocator, tid, entry.message.is_error);
            }
        }

        for (projected[render_start..render_end]) |entry| {
            if (entry.message.role == .system) continue;
            if (entry.compaction) |comp| {
                const line = try std.fmt.allocPrint(self.allocator, "[compacted history]\n{s}\n\n", .{comp.summary});
                defer self.allocator.free(line);
                try output.text(line, false);
                continue;
            }
            if (entry.branch_summary) |bs| {
                const line = try std.fmt.allocPrint(self.allocator, "[branch summary]\n{s}\n\n", .{bs.summary});
                defer self.allocator.free(line);
                try output.text(line, false);
                continue;
            }
            switch (entry.message.role) {
                .user => {
                    for (entry.message.content) |part| switch (part) {
                        .image => |image| {
                            const label = try std.fmt.allocPrint(self.allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
                            defer self.allocator.free(label);
                            if (comptime build_options.enable_tui) {
                                const styled = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, label, cols);
                                defer self.allocator.free(styled);
                                if (self.fullscreen_view) |view| {
                                    try view.appendUserMessage(label, styled, if (self.tui_theme.mode == .none or cols < 5) 0 else 1);
                                } else try output.text(styled, true);
                                try output.text("\n\n", true);
                            } else {
                                try output.text("> ", true);
                                try output.text(label, false);
                                try output.text("\n\n", true);
                            }
                        },
                        .text => |txt| {
                            if (comptime build_options.enable_tui) {
                                const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, txt, cols);
                                defer self.allocator.free(echo);
                                if (self.fullscreen_view) |view| {
                                    try view.appendUserMessage(txt, echo, if (self.tui_theme.mode == .none or cols < 5) 0 else 1);
                                } else try output.text(echo, true);
                                try output.text("\n\n", true);
                            } else {
                                try output.text("> ", true);
                                try output.text(txt, false);
                                try output.text("\n\n", true);
                            }
                        },
                        else => {},
                    };
                },
                .assistant => {
                    for (entry.message.content) |part| switch (part) {
                        .thinking => |thk| if (!hide_thinking and thk.text.len > 0) {
                            if (comptime build_options.enable_tui) {
                                const text = std.mem.trim(u8, thk.text, " \t\r\n");
                                const limit = tui.components.message.thinkingPrefix(text, tui.components.message.thinking_preview_bytes);
                                if (text.len > 0) {
                                    if (self.fullscreen_view) |view| {
                                        try view.appendThinking(self.tui_theme, text[0..limit], limit < text.len);
                                    } else {
                                        const rendered = try tui.components.message.formatThinkingBlockAlloc(self.allocator, self.tui_theme, text[0..limit], limit < text.len, self.isThinkingExpanded());
                                        defer self.allocator.free(rendered);
                                        try output.text(rendered, true);
                                    }
                                }
                            }
                        },
                        .text => |txt| if (txt.len > 0) {
                            if (comptime build_options.enable_tui) {
                                var md: tui.components.markdown.MarkdownStyler = .{};
                                var block_filter: tui.components.markdown.PluginBlockFilter = .{
                                    .renderer = if (self.harness != null and self.harness.?.hasBlockRenderer()) .{
                                        .context = self,
                                        .render = CliAdapter.renderBlockErased,
                                    } else null,
                                };
                                defer block_filter.deinit(self.allocator);
                                const wrap_prose = self.fullscreen_view == null;
                                var tbl_hdr: std.ArrayList(u8) = .empty;
                                defer tbl_hdr.deinit(self.allocator);
                                var tbl_buf: std.ArrayList(u8) = .empty;
                                defer tbl_buf.deinit(self.allocator);
                                var in_tbl = false;
                                var lines = std.mem.splitScalar(u8, txt, '\n');
                                while (lines.next()) |line| {
                                    if (line.len == 0 and lines.index == null) break;
                                    if (self.fullscreen_view) |view| {
                                        if (md.fence == null and !block_filter.isCapturing()) {
                                            if (in_tbl) {
                                                if (tui.components.markdown.MarkdownStyler.isPipeTableCandidate(line) and tbl_buf.items.len + line.len + 1 <= 64 * 1024) {
                                                    try tbl_buf.append(self.allocator, '\n');
                                                    try tbl_buf.appendSlice(self.allocator, line);
                                                    continue;
                                                }
                                                try view.appendMarkdownTable(tbl_buf.items);
                                                tbl_buf.clearRetainingCapacity();
                                                in_tbl = false;
                                            } else if (tbl_hdr.items.len > 0) {
                                                if (tui.components.markdown.MarkdownStyler.isPipeTableSeparator(tbl_hdr.items, line)) {
                                                    tbl_buf.clearRetainingCapacity();
                                                    try tbl_buf.appendSlice(self.allocator, tbl_hdr.items);
                                                    try tbl_buf.append(self.allocator, '\n');
                                                    try tbl_buf.appendSlice(self.allocator, line);
                                                    tbl_hdr.clearRetainingCapacity();
                                                    in_tbl = true;
                                                    continue;
                                                }
                                                if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, tbl_hdr.items, wrap_cols, wrap_prose)) |styled| {
                                                    defer self.allocator.free(styled);
                                                    try output.text(styled, true);
                                                    try output.text("\n", true);
                                                }
                                                tbl_hdr.clearRetainingCapacity();
                                            } else if (tui.components.markdown.MarkdownStyler.isPipeTableCandidate(line)) {
                                                try tbl_hdr.appendSlice(self.allocator, line);
                                                continue;
                                            }
                                        }
                                    }
                                    if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, line, wrap_cols, wrap_prose)) |styled| {
                                        defer self.allocator.free(styled);
                                        try output.text(styled, true);
                                        try output.text("\n", true);
                                    }
                                }
                                if (self.fullscreen_view) |view| {
                                    if (in_tbl and tbl_buf.items.len > 0) {
                                        try view.appendMarkdownTable(tbl_buf.items);
                                    } else if (tbl_hdr.items.len > 0) {
                                        if (try block_filter.pushLine(&md, self.allocator, self.tui_theme, tbl_hdr.items, wrap_cols, wrap_prose)) |styled| {
                                            defer self.allocator.free(styled);
                                            try output.text(styled, true);
                                            try output.text("\n", true);
                                        }
                                    }
                                }
                                if (try block_filter.finish(&md, self.allocator, self.tui_theme, wrap_cols, wrap_prose)) |styled| {
                                    defer self.allocator.free(styled);
                                    try output.text(styled, true);
                                    try output.text("\n", true);
                                }
                            } else {
                                try output.text(txt, false);
                                try output.text("\n", true);
                            }
                        },
                        .tool_call => |call| {
                            if (comptime build_options.enable_tui) {
                                var arg_buf: [160]u8 = undefined;
                                const arg_summary = formatToolArgSummary(&arg_buf, call);
                                const status: tui.components.tool_card.HeaderStatus = if (tool_outcome.get(call.id)) |is_err|
                                    (if (is_err) .err else .ok)
                                else
                                    .running;
                                if (self.fullscreen_view) |view| {
                                    const input = try tui.components.tool_card.formatHeaderStatusAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols, status);
                                    defer self.allocator.free(input);
                                    const line = std.mem.trim(u8, input, "\r\n");
                                    if (line.len > 0) try view.appendToolText(line, call.id);
                                } else {
                                    const header = try tui.components.tool_card.formatHeaderStatusAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols, status);
                                    defer self.allocator.free(header);
                                    try output.text(header, true);
                                }
                            } else {
                                try output.text("[tool: ", true);
                                try output.text(call.name, false);
                                try output.text("]\n", true);
                            }
                        },
                        else => {},
                    };
                    try output.text("\n", true);
                },
                .tool_result => {
                    if (comptime build_options.enable_tui) {
                        var result_text: std.ArrayList(u8) = .empty;
                        defer result_text.deinit(self.allocator);
                        for (entry.message.content, 0..) |part, index| switch (part) {
                            .text => |txt| {
                                if (index > 0) try result_text.append(self.allocator, '\n');
                                try result_text.appendSlice(self.allocator, txt);
                            },
                            else => {},
                        };
                        const diff: ?[]const u8 = if (entry.message.details) |details|
                            if (details == .object) if (details.object.get("diff")) |value|
                                if (value == .string and value.string.len > 0) value.string else null
                            else
                                null else null
                        else
                            null;
                        const tool_name = entry.message.tool_name orelse "";
                        const id = entry.message.tool_call_id orelse "";
                        const failure = if (entry.message.is_error)
                            tui.components.tool_card.splitFailure(tool_name, result_text.items)
                        else
                            null;
                        const subagent_pretty = if (std.mem.eql(u8, tool_name, "subagent"))
                            try formatSubagentSummaryAlloc(self.allocator, entry.message.details)
                        else
                            null;
                        defer if (subagent_pretty) |s| self.allocator.free(s);
                        const has_diff = diff != null and failure == null;
                        const body_text = if (has_diff) "" else if (subagent_pretty) |s| s else if (failure) |parts| parts.body else result_text.items;
                        const preview_rows: usize = if (failure != null or subagent_pretty != null) 6 else 0;
                        if (body_text.len > 0) {
                            if (self.fullscreen_view) |view| {
                                try view.appendToolBodyFolded(body_text, id, preview_rows, false);
                            } else if (self.isExpanded() or preview_rows > 0) {
                                const body = try tui.components.tool_card.formatBodyPreviewAlloc(
                                    self.allocator,
                                    self.tui_theme,
                                    body_text,
                                    if (self.isExpanded()) 20 else preview_rows,
                                    cols,
                                );
                                defer self.allocator.free(body.text);
                                try output.text(body.text, true);
                                if (body.truncated) {
                                    const hint = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, if (self.isExpanded()) "... (Ctrl+O to collapse)" else "... (Ctrl+O to expand)");
                                    defer self.allocator.free(hint);
                                    try output.text(hint, true);
                                }
                            }
                        }
                        if (diff) |text| {
                            if (self.fullscreen_view) |view| {
                                try view.appendToolDiff(text, id);
                            } else {
                                const preview = try tui.components.diff_view.formatPreview(
                                    self.allocator,
                                    self.tui_theme,
                                    text,
                                    cols -| 1,
                                    if (expanded) 20 else tui.components.diff_view.compact_rows,
                                    expanded,
                                );
                                defer self.allocator.free(preview);
                                try output.text(preview, true);
                            }
                        }
                        if (failure) |parts| {
                            const err_line = try tui.components.tool_card.formatEndErrorAlloc(self.allocator, self.tui_theme, parts.status);
                            defer self.allocator.free(err_line);
                            if (self.fullscreen_view) |view| {
                                try view.appendToolText(std.mem.trim(u8, err_line, "\r\n"), id);
                            } else try output.text(err_line, true);
                        } else {
                            const summary_str = try tui.components.tool_card.summarizeResultAlloc(self.allocator, tool_name, result_text.items, entry.message.details, false);
                            defer self.allocator.free(summary_str);
                            const ok_line = try tui.components.tool_card.formatEndOkWithSummaryAlloc(self.allocator, self.tui_theme, summary_str, 0);
                            defer self.allocator.free(ok_line);
                            if (self.fullscreen_view) |view| {
                                try view.appendToolText(std.mem.trim(u8, ok_line, "\r\n"), id);
                            } else try output.text(ok_line, true);
                        }
                    }
                },
                .system => unreachable,
            }
        }
        try writer.interface.flush();
        return has_visible;
    }

    fn newSessionErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        _ = try self.harness.?.newSession();
        self.resetHistoryPagination();
        self.resetLiveUsageAndRefresh();
        if (self.fullscreen_view) |view| {
            view.clear();
            _ = try self.renderSessionHistory();
        }
        try self.historyText("[new session]\n", false);
    }

    fn resumeErased(context: *anyopaque, arg: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const resume_started = perf_trace.now(self.io);
        defer perf_trace.report(self.io, self.trace_perf, "resume.total", resume_started);
        const h = self.harness.?;
        if (arg.len == 0) {
            const candidates = try h.listSessions(self.allocator);
            defer harness.freeSessionList(self.allocator, candidates);
            if (candidates.len == 0) {
                try self.historyText("No matching sessions found.\n", false);
                return;
            }
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(self.allocator);
            try out.appendSlice(self.allocator, "Sessions\n");
            for (candidates) |cand| {
                const is_active = if (h.store.file_path) |ap| std.mem.eql(u8, ap, cand.path) else false;
                try out.print(self.allocator, "{s} {s} ({d} msgs)  {s}\n", .{
                    if (is_active) "*" else " ",
                    cand.basename,
                    cand.message_count,
                    cand.preview,
                });
            }
            try self.historyText(out.items, false);
            return;
        }
        _ = try h.resumeSession(arg);
        self.resetHistoryPagination();
        self.status_mutex.lockUncancelable(self.io);
        self.expanded_details = h.settings.tool_outputs_expanded;
        const tools_expanded = self.expanded_details;
        const thinking_expanded: ?bool = if (h.settings.collapse_thinking) |collapse| !collapse else null;
        self.thinking_expanded = thinking_expanded;
        self.status_mutex.unlock(self.io);
        if (self.fullscreen_view) |view| {
            view.setToolsExpanded(tools_expanded);
            view.thinking_expanded = thinking_expanded;
        }
        self.resetLiveUsageAndRefresh();
        const notice = try std.fmt.allocPrint(self.allocator, "[resumed: {s}]\n", .{std.fs.path.basename(arg)});
        defer self.allocator.free(notice);
        if (self.fullscreen_view != null) {
            _ = try self.renderSessionHistory();
            try self.historyText(notice, false);
        } else {
            try self.historyText(notice, false);
            if (self.mode == .interactive) {
                try self.historyText("\n", false);
                _ = try self.renderSessionHistory();
            }
        }
    }

    fn emit(context: *anyopaque, event: harness.Event) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        switch (event) {
            .performance => {},
            .turn_started => {
                self.status_mutex.lockUncancelable(self.io);
                self.active_turn = true;
                self.status_mutex.unlock(self.io);
                self.reportHerdrState("working") catch {};
                if (comptime build_options.enable_tui) if (self.live_writer) |writer| {
                    if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                };
            },
            .turn_error => |err| {
                self.finishThinking() catch {};
                self.finishMarkdown() catch {};
                if (self.mode == .interactive) self.outSegment("\n", "", "") catch {};
                if (self.mode == .json) try self.json(.{ .type = "error", .error_code = @errorName(err) });
            },
            .compaction_empty => {
                if (self.mode == .interactive) {
                    if (comptime build_options.enable_tui) {
                        if (self.live_writer) |writer| if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                    }
                    try self.errSegment("[nothing to compact]\n", "", "");
                }
            },
            .plugin_diagnostic => |diagnostic| {
                if (self.mode == .json) {
                    try self.json(.{ .type = "plugin_diagnostic", .pluginId = diagnostic.id, .phase = diagnostic.phase, .code = diagnostic.code });
                } else {
                    try self.errSegment("zpi: plugin ", diagnostic.id, " ");
                    try self.errSegment("", diagnostic.phase, " ");
                    try self.errSegment("", diagnostic.code, "\n");
                }
            },
            .goal_update => |g| {
                const is_terminal = switch (g.phase) {
                    .achieved, .blocked, .incomplete, .canceled, .failed => true,
                    else => false,
                };
                if (g.phase == .started) self.in_goal = true;
                if (is_terminal) self.in_goal = false;
                if (self.mode == .json) {
                    try self.json(.{
                        .type = "goal_update",
                        .phase = @tagName(g.phase),
                        .iteration = g.iteration,
                        .maxIterations = g.max_iterations,
                        .detail = if (g.detail.len > 0) g.detail else null,
                    });
                    if (is_terminal) try self.json(.{ .type = "agent_settled" });
                } else if (self.mode == .interactive) {
                    try self.finishThinking();
                    try self.finishMarkdown();
                    if (comptime build_options.enable_tui) {
                        if (self.live_writer) |writer| {
                            var prog_buf: [64]u8 = undefined;
                            switch (g.phase) {
                                .iteration_start => {
                                    if (writer.set_phase) |set_phase| {
                                        const d = std.fmt.bufPrint(&prog_buf, "goal {d}/{d}", .{ g.iteration, g.max_iterations }) catch "";
                                        set_phase(writer.context, .streaming, d);
                                    }
                                    if (writer.set_progress) |set_progress| {
                                        const pct: u8 = if (g.max_iterations > 0) @intCast(@min(@as(usize, 99), (g.iteration -| 1) * 100 / g.max_iterations)) else 0;
                                        const msg = std.fmt.bufPrint(&prog_buf, "goal {d}/{d}", .{ g.iteration, g.max_iterations }) catch "";
                                        set_progress(writer.context, pct, msg);
                                    }
                                },
                                .verifying => {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .tool, "goal verify");
                                },
                                .achieved => {
                                    if (writer.set_progress) |set_progress| set_progress(writer.context, 100, "goal achieved");
                                },
                                else => {},
                            }
                        }
                    }
                    var msg_buf: [256]u8 = undefined;
                    const notice: ?[]const u8 = switch (g.phase) {
                        .started => std.fmt.bufPrint(&msg_buf, "\n[goal: started (max {d} iterations)]\n", .{g.max_iterations}) catch null,
                        .iteration_start => if (g.iteration > 1) std.fmt.bufPrint(&msg_buf, "\n[goal: iteration {d}/{d}]\n", .{ g.iteration, g.max_iterations }) catch null else null,
                        .verifying => std.fmt.bufPrint(&msg_buf, "\n[goal: verifying `{s}`...]\n", .{g.detail[0..@min(g.detail.len, 120)]}) catch null,
                        .verify_passed => "[goal: verification passed]\n",
                        .verify_failed => std.fmt.bufPrint(&msg_buf, "[goal: verification failed ({d}/{d})]\n", .{ g.iteration, g.max_iterations }) catch null,
                        .continuing => std.fmt.bufPrint(&msg_buf, "\n[goal: continuing to iteration {d}/{d}...]\n", .{ g.iteration + 1, g.max_iterations }) catch null,
                        .achieved => std.fmt.bufPrint(&msg_buf, "\n[goal: achieved in {d}/{d} iterations]\n", .{ g.iteration, g.max_iterations }) catch null,
                        .blocked => std.fmt.bufPrint(&msg_buf, "\n[goal: blocked ({d}/{d}) — {s}]\n", .{ g.iteration, g.max_iterations, g.detail[0..@min(g.detail.len, 140)] }) catch null,
                        .incomplete => std.fmt.bufPrint(&msg_buf, "\n[goal: incomplete ({d}/{d}) — {s}]\n", .{ g.iteration, g.max_iterations, g.detail[0..@min(g.detail.len, 140)] }) catch null,
                        .canceled => "\n[goal: canceled]\n",
                        .failed => std.fmt.bufPrint(&msg_buf, "\n[goal: failed — {s}]\n", .{g.detail[0..@min(g.detail.len, 120)]}) catch null,
                    };
                    if (notice) |line| try self.errSegment(line, "", "");
                    if (is_terminal) {
                        self.status_mutex.lockUncancelable(self.io);
                        self.active_turn = false;
                        self.status_mutex.unlock(self.io);
                        self.reportHerdrState("idle") catch {};
                    }
                }
            },
            .extension_event => |ext| {
                if (self.mode == .json) {
                    try self.json(.{ .type = "extension_event", .event = ext });
                } else if (ext.object.get("type")) |kind| {
                    if (kind == .string and std.mem.eql(u8, kind.string, "extension_error"))
                        try self.errSegment("zpi: extension handler failed\n", "", "");
                }
            },
            .agent => |agent_event| switch (agent_event) {
                .message_appended => |message| {
                    if (self.mode == .json) try self.json(.{ .type = "message_end", .message = message });
                    if (self.mode == .interactive and message.role == .user) {
                        if (!self.turn_user_committed or self.in_goal) {
                            self.turn_user_committed = true;
                        } else if (comptime build_options.enable_tui) {
                            for (message.content) |part| switch (part) {
                                .image => |image| {
                                    const label = try std.fmt.allocPrint(self.allocator, "[image {s}, {d} bytes]", .{ image.mime_type, image.bytes.len });
                                    defer self.allocator.free(label);
                                    const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, label, tui.terminal.terminalColumns(.stdout()));
                                    defer self.allocator.free(echo);
                                    try self.outSegment("\n", "", "");
                                    try self.outSegment(echo, "", "\n");
                                },
                                .text => |txt| {
                                    const echo = try tui.components.message.formatUserEchoAlloc(self.allocator, self.tui_theme, txt, tui.terminal.terminalColumns(.stdout()));
                                    defer self.allocator.free(echo);
                                    try self.outSegment("\n", "", "");
                                    try self.outSegment(echo, "", "\n");
                                    break;
                                },
                                else => {},
                            };
                        }
                    }
                    self.refreshCachedStats();
                },
                .provider => |provider_event| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "provider_event", .event = provider_event });
                    } else if (self.mode == .print) switch (provider_event) {
                        .thinking_delta => |text| if (self.show_thinking and text.len > 0 and !(if (self.harness) |h| h.settings.hide_thinking_block else false)) {
                            if (!self.in_thinking) {
                                self.in_thinking = true;
                                try self.errSegment("[reasoning]\n", "", "");
                            }
                            try self.errSegment("", text, "");
                        },
                        .text_delta, .done, .start => try self.finishThinking(),
                        else => {},
                    } else if (self.mode == .interactive) switch (provider_event) {
                        .text_delta => |text| {
                            self.recordStreamDelta(text);
                            try self.finishThinking();
                            if (comptime build_options.enable_tui) {
                                if (self.live_writer) |writer| {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                                    if (writer.write_markdown) |write_md| {
                                        try write_md(writer.context, text);
                                        return;
                                    }
                                }
                            }
                            try self.outSegment("", text, "");
                        },
                        .thinking_delta => |text| {
                            self.recordStreamDelta(text);
                            if (comptime build_options.enable_tui) {
                                if (text.len == 0) return;
                                if (self.live_writer) |writer| {
                                    if (writer.set_phase) |set_phase| set_phase(writer.context, .thinking, "");
                                }
                                if (self.harness) |h| if (h.settings.hide_thinking_block) return;
                                if (self.live_thinking_truncated) return;
                                const remaining = tui.components.message.thinking_preview_bytes - self.live_thinking.items.len;
                                const take = tui.components.message.thinkingPrefix(text, remaining);
                                try self.live_thinking.appendSlice(self.allocator, text[0..take]);
                                self.live_thinking_truncated = take < text.len;
                            }
                        },
                        .done => {
                            self.clearStreamRate();
                            try self.finishThinking();
                            try self.finishMarkdown();
                        },
                        .start => {
                            self.status_mutex.lockUncancelable(self.io);
                            self.stream_rate = .{};
                            self.committed_in_tokens +|= self.req_in_tokens;
                            self.committed_out_tokens +|= self.req_out_tokens;
                            self.committed_cache_read_tokens +|= self.req_cache_read_tokens;
                            self.committed_cache_write_tokens +|= self.req_cache_write_tokens;
                            self.req_in_tokens = 0;
                            self.req_out_tokens = 0;
                            self.req_cache_read_tokens = 0;
                            self.req_cache_write_tokens = 0;
                            self.usage_requests += 1;
                            self.status_mutex.unlock(self.io);
                        },
                        .usage => |u| self.updateRequestUsage(u),
                        else => {},
                    };
                },
                .tool_start => |call| {
                    if (self.mode == .json) try self.json(.{ .type = "tool_execution_start", .id = call.id, .name = call.name });
                    if (self.mode == .interactive) {
                        try self.finishThinking();
                        try self.finishMarkdown();
                        if (comptime build_options.enable_tui) {
                            self.live_tool_lines = 0;
                            self.live_tool_truncated = false;
                            self.tool_started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .tool, call.name);
                            }
                            const cols = tui.terminal.terminalColumns(.stdout());
                            var arg_buf: [160]u8 = undefined;
                            const arg_summary = formatToolArgSummary(&arg_buf, call);
                            const header = if (self.fullscreen_view != null)
                                try tui.components.tool_card.formatInputAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols)
                            else
                                try tui.components.tool_card.formatStartWithArgAlloc(self.allocator, self.tui_theme, call.name, arg_summary, cols);
                            defer self.allocator.free(header);
                            try self.toolSegment(header, call.id);
                        } else {
                            try self.errSegment("\n[tool: ", call.name, "]\n");
                        }
                    }
                },
                .tool_update => |update| {
                    if (self.mode == .json) {
                        if (update.plugin_id) |plugin_id| if (update.result.details == null) {
                            try self.json(.{ .type = "plugin_progress", .pluginId = plugin_id, .callId = update.call.id, .text = update.result.text });
                            return;
                        };
                        try self.json(.{ .type = "tool_execution_update", .id = update.call.id, .name = update.call.name, .result = update.result });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (update.plugin_id != null and update.result.details == null) {
                                if (self.live_writer) |writer| if (writer.set_progress) |set_progress| set_progress(writer.context, null, update.result.text);
                                return;
                            }
                            if (update.result.details) |details_val| {
                                if (details_val == .object) {
                                    if (details_val.object.get("mcpProgress")) |prog_val| {
                                        if (prog_val == .object) {
                                            if (self.live_writer) |writer| {
                                                if (writer.set_progress) |set_progress| {
                                                    const pct: ?u8 = if (prog_val.object.get("percent")) |pv|
                                                        (if (pv == .integer and pv.integer >= 0 and pv.integer <= 100) @intCast(pv.integer) else null)
                                                    else
                                                        null;
                                                    const msg: []const u8 = if (prog_val.object.get("message")) |mv|
                                                        (if (mv == .string) mv.string else "")
                                                    else
                                                        "";
                                                    set_progress(writer.context, pct, msg);
                                                }
                                            }
                                        }
                                    }
                                    if (details_val.object.get("subagentProgress")) |sub_val| {
                                        if (sub_val == .object) {
                                            if (self.live_writer) |writer| {
                                                if (writer.set_progress) |set_progress| {
                                                    const completed: usize = if (sub_val.object.get("completed")) |cv| (if (cv == .integer and cv.integer >= 0) @intCast(cv.integer) else 0) else 0;
                                                    const total: usize = if (sub_val.object.get("total")) |tv| (if (tv == .integer and tv.integer > 0) @intCast(tv.integer) else 1) else 1;
                                                    const name = if (sub_val.object.get("name")) |nv| (if (nv == .string) nv.string else "child") else "child";
                                                    const phase_str = if (sub_val.object.get("tool")) |tlv| (if (tlv == .string) tlv.string else "") else if (sub_val.object.get("phase")) |pv| (if (pv == .string) pv.string else "") else "";
                                                    const pct: u8 = @intCast(@min(@as(usize, 100), completed * 100 / total));
                                                    var pbuf: [48]u8 = undefined;
                                                    const pmsg = if (phase_str.len > 0)
                                                        std.fmt.bufPrint(&pbuf, "{d}/{d} · {s}: {s}", .{ completed, total, name, phase_str }) catch name
                                                    else
                                                        std.fmt.bufPrint(&pbuf, "{d}/{d} · {s}", .{ completed, total, name }) catch name;
                                                    set_progress(writer.context, pct, pmsg);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            // Fullscreen stores the final result as one foldable preview.
                            if (self.fullscreen_view != null or update.result.text.len == 0) return;
                            const expanded = self.isExpanded();
                            const max_lines: usize = if (expanded) 512 else tui.ConversationView.compact_tool_rows;
                            const block = try tui.components.tool_card.formatBodyPreviewAlloc(
                                self.allocator,
                                self.tui_theme,
                                update.result.text,
                                max_lines -| self.live_tool_lines,
                                tui.terminal.terminalColumns(.stdout()),
                            );
                            defer self.allocator.free(block.text);
                            if (block.text.len > 0) try self.toolSegment(block.text, update.call.id);
                            self.live_tool_lines += block.lines_written;
                            if (block.truncated and !self.live_tool_truncated) {
                                self.live_tool_truncated = true;
                                const hint = if (expanded) "... (preview truncated)" else "... (Ctrl+O to expand)";
                                const note = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, hint);
                                defer self.allocator.free(note);
                                try self.toolSegment(note, update.call.id);
                            }
                        } else {
                            try self.errSegment("", update.result.text, "\n");
                        }
                    }
                },
                .tool_end => |ended| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "tool_execution_end", .id = ended.call.id, .result = ended.result });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                                if (writer.update_tool_header) |update_hdr| {
                                    const cols = tui.terminal.terminalColumns(.stdout());
                                    var arg_buf: [160]u8 = undefined;
                                    const arg_summary = formatToolArgSummary(&arg_buf, ended.call);
                                    const updated_hdr = try tui.components.tool_card.formatHeaderStatusAlloc(
                                        self.allocator,
                                        self.tui_theme,
                                        ended.call.name,
                                        arg_summary,
                                        cols,
                                        if (ended.result.is_error) .err else .ok,
                                    );
                                    defer self.allocator.free(updated_hdr);
                                    try update_hdr(writer.context, ended.call.id, updated_hdr);
                                }
                            }
                            const failure = if (ended.result.is_error)
                                tui.components.tool_card.splitFailure(ended.call.name, ended.result.text)
                            else
                                null;
                            const subagent_pretty = if (std.mem.eql(u8, ended.call.name, "subagent"))
                                try formatSubagentSummaryAlloc(self.allocator, ended.result.details)
                            else
                                null;
                            defer if (subagent_pretty) |s| self.allocator.free(s);
                            const edit_diff: ?[]const u8 = if (std.mem.eql(u8, ended.call.name, "edit") and failure == null) blk: {
                                if (ended.result.details) |details| {
                                    if (details == .object) if (details.object.get("diff")) |diff| {
                                        if (diff == .string and diff.string.len > 0) break :blk diff.string;
                                    };
                                }
                                break :blk null;
                            } else null;
                            const body_text = if (edit_diff != null) "" else if (subagent_pretty) |s| s else if (failure) |parts| parts.body else ended.result.text;
                            const preview_rows: usize = if (failure != null or subagent_pretty != null) 6 else 0;
                            const write_body = if (self.live_writer) |writer| writer.write_tool_body else null;
                            if (write_body) |write| {
                                if (body_text.len > 0) try write(self.live_writer.?.context, body_text, ended.call.id, preview_rows);
                            } else if ((failure != null or subagent_pretty != null or self.isExpanded()) and body_text.len > 0 and self.live_tool_lines == 0) {
                                const expanded = self.isExpanded();
                                const preview = try tui.components.tool_card.formatBodyPreviewAlloc(
                                    self.allocator,
                                    self.tui_theme,
                                    body_text,
                                    if (expanded) 20 else @max(@as(usize, 1), preview_rows),
                                    tui.terminal.terminalColumns(.stdout()),
                                );
                                defer self.allocator.free(preview.text);
                                try self.toolSegment(preview.text, ended.call.id);
                                if (preview.truncated) {
                                    const hint = try tui.components.tool_card.formatBodyLineAlloc(self.allocator, self.tui_theme, if (expanded) "... (preview truncated)" else "... (Ctrl+O to expand)");
                                    defer self.allocator.free(hint);
                                    try self.toolSegment(hint, ended.call.id);
                                }
                            }
                            if (edit_diff) |diff_str| {
                                try self.writeDiffPreview(diff_str, ended.call.id);
                            } else if (ended.result.details) |details| {
                                if (details == .object and std.mem.eql(u8, ended.call.name, "bash")) {
                                    if (details.object.get("fullOutputPath")) |path| {
                                        if (path == .string and path.string.len > 0) {
                                            const spill = try tui.components.tool_card.formatSpillLineAlloc(self.allocator, self.tui_theme, path.string);
                                            defer self.allocator.free(spill);
                                            try self.toolSegment(spill, ended.call.id);
                                        }
                                    }
                                }
                            }
                            const elapsed_ms: u64 = if (self.tool_started_ms > 0) blk: {
                                const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
                                break :blk if (now_ms > self.tool_started_ms) @intCast(now_ms - self.tool_started_ms) else 0;
                            } else 0;
                            if (failure) |parts| {
                                const line = try tui.components.tool_card.formatEndErrorWithDurationAlloc(self.allocator, self.tui_theme, parts.status, elapsed_ms);
                                defer self.allocator.free(line);
                                try self.toolSegment(line, ended.call.id);
                            } else {
                                const summary_str = try tui.components.tool_card.summarizeResultAlloc(self.allocator, ended.call.name, ended.result.text, ended.result.details, false);
                                defer self.allocator.free(summary_str);
                                const ok_line = try tui.components.tool_card.formatEndOkWithSummaryAlloc(self.allocator, self.tui_theme, summary_str, elapsed_ms);
                                defer self.allocator.free(ok_line);
                                try self.toolSegment(ok_line, ended.call.id);
                            }
                        } else {
                            if (ended.result.is_error) {
                                try self.errSegment("", ended.result.text, "\n");
                            } else if (ended.result.details) |details_val| {
                                if (details_val == .object) {
                                    if (std.mem.eql(u8, ended.call.name, "edit")) {
                                        if (details_val.object.get("diff")) |diff_val| {
                                            if (diff_val == .string and diff_val.string.len > 0) {
                                                try self.writeDiffPreview(diff_val.string, ended.call.id);
                                            }
                                        }
                                    } else if (std.mem.eql(u8, ended.call.name, "bash")) {
                                        if (details_val.object.get("fullOutputPath")) |path_val| {
                                            if (path_val == .string and path_val.string.len > 0) {
                                                try self.errSegment("[full output: ", path_val.string, "]\n");
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                .retry_scheduled => |r| {
                    self.live_thinking.clearRetainingCapacity();
                    self.live_thinking_truncated = false;
                    try self.finishThinking();
                    if (self.mode == .json) {
                        try self.json(.{ .type = "auto_retry_start", .attempt = r.attempt, .max_attempts = r.max_attempts, .delay_ms = r.delay_ms, .error_code = r.error_code });
                    } else if (self.mode == .interactive) {
                        var msg: [160]u8 = undefined;
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| {
                                    const detail = std.fmt.bufPrint(&msg, "{d}/{d} in {d}ms", .{ r.attempt, r.max_attempts, r.delay_ms }) catch "";
                                    set_phase(writer.context, .retrying, detail);
                                }
                            }
                        }
                        const line = try std.fmt.bufPrint(&msg, "\n[retrying {d}/{d} in {d}ms: {s}]\n", .{ r.attempt, r.max_attempts, r.delay_ms, r.error_code });
                        try self.errSegment(line, "", "");
                    }
                },
                .retry_finished => |r| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "auto_retry_end", .success = r.success, .attempt = r.attempt, .error_code = r.error_code });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| {
                                if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                            }
                        }
                    }
                },
                .compacted => |c| {
                    if (self.mode == .json) {
                        try self.json(.{ .type = "compaction", .tokens_before = c.tokens_before, .first_kept_id = c.first_kept_id, .automatic = c.automatic });
                    } else if (self.mode == .interactive) {
                        if (comptime build_options.enable_tui) {
                            if (self.live_writer) |writer| if (writer.set_phase) |set_phase| set_phase(writer.context, .streaming, "");
                        }
                        var msg: [220]u8 = undefined;
                        const line = if (c.tokens_after > 0)
                            try std.fmt.bufPrint(&msg, "\n[compacted: {d} -> ~{d} tokens ({d} msg(s) summarized; full history preserved in session)]\n", .{ c.tokens_before, c.tokens_after, c.summarized_messages })
                        else
                            try std.fmt.bufPrint(&msg, "\n[compacted: {d} tokens before compaction]\n", .{c.tokens_before});
                        try self.errSegment(line, "", "");
                    }
                    self.refreshCachedStats();
                },
                .settled => {
                    if (!self.in_goal) {
                        self.status_mutex.lockUncancelable(self.io);
                        self.active_turn = false;
                        self.status_mutex.unlock(self.io);
                        if (self.mode == .json) try self.json(.{ .type = "agent_settled" });
                        if (self.mode == .interactive) self.reportHerdrState("idle") catch {};
                    }
                },
            },
        }
    }

    fn writeDiffPreview(self: *CliAdapter, diff: []const u8, id: []const u8) !void {
        if (comptime build_options.enable_tui) {
            if (self.live_writer) |writer| {
                if (writer.write_tool_diff) |write| return write(writer.context, diff, id);
            }
            const expanded = self.isExpanded();
            const preview = try tui.components.diff_view.formatPreview(
                self.allocator,
                self.tui_theme,
                diff,
                tui.terminal.terminalColumns(.stdout()) -| 1,
                if (expanded) 20 else tui.components.diff_view.compact_rows,
                expanded,
            );
            defer self.allocator.free(preview);
            try self.toolSegment(preview, id);
        } else {
            var lines = std.mem.splitScalar(u8, diff, '\n');
            for (0..40) |_| {
                const line = lines.next() orelse return;
                try self.errSegment("", line, "\n");
            }
            if (lines.next() != null) try self.errSegment("… diff preview limit reached\n", "", "");
        }
    }

    fn copySelectionErased(context: *anyopaque, text: []const u8) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        return self.copySelectionWithRunner(@import("clipboard").spawnRunner, text);
    }

    fn copySelectionWithRunner(self: *CliAdapter, runner: @import("clipboard").Runner, text: []const u8) anyerror!void {
        const h = self.harness orelse return error.SessionUnavailable;
        const clipboard = @import("clipboard");
        const command = clipboard.systemCommandFromEnv(clipboard.nativePlatform(), clipboard.Env.fromProcess(h.environ)) orelse return error.ClipboardUnavailable;
        clipboard.validatePayload(text) catch return error.InvalidClipboardPayload;
        const process_authorization = try h.authorize(.process_exec, .system, .command, null);
        if (!process_authorization.result.allowed()) return error.CapabilityDenied;
        const clipboard_authorization = try h.authorize(.clipboard_write, .system, .request, process_authorization.event_id);
        if (!clipboard_authorization.result.allowed()) return error.CapabilityDenied;
        const result = clipboard.copyWithRunner(self.io, runner, command, text, .{});
        const outcome: zpi.security.Outcome = if (result) |_| .allowed else |err| if (err == error.Timeout) .unknown else .failed;
        try h.auditOutcome(outcome, process_authorization);
        try h.auditOutcome(outcome, clipboard_authorization);
        return result catch |err| switch (err) {
            error.Unavailable => error.ClipboardUnavailable,
            error.Failed => error.ClipboardFailed,
            error.Timeout => error.ClipboardTimeout,
            error.InvalidPayload => error.InvalidClipboardPayload,
        };
    }

    fn copyLastReplyErased(context: *anyopaque) anyerror!void {
        const self: *CliAdapter = @ptrCast(@alignCast(context));
        const h = self.harness orelse return error.SessionUnavailable;
        const text = try latestAssistantText(self.allocator, &h.store);
        defer self.allocator.free(text);
        return copySelectionErased(context, text);
    }

    fn json(self: *CliAdapter, value: anytype) !void {
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        defer self.allocator.free(encoded);
        try std.Io.File.stdout().writeStreamingAll(self.io, encoded);
        try std.Io.File.stdout().writeStreamingAll(self.io, "\n");
    }
};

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
