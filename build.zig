const std = @import("std");

fn defaultOptimizeOption(b: *std.Build) std.builtin.Optimize {
    const requested = b.option(std.builtin.Optimize, "optimize", "Prioritize performance, safety, or binary size");
    const debug = b.option(bool, "debug", "Build in Debug mode") orelse false;
    if (requested) |mode| return mode;
    if (debug) return .debug;
    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = defaultOptimizeOption(b);
    const TuiMode = enum { native, none };
    const tui_mode = b.option(TuiMode, "tui", "Terminal UI frontend: native (default) or none (headless)") orelse .native;
    // Debug symbols are stripped when requested. Release archives set this to
    // keep ELF binaries from embedding tens of megabytes of DWARF.
    const strip = b.option(bool, "strip", "Omit debug symbols from the installed executable") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "enable_tui", tui_mode == .native);
    const build_options_mod = build_options.createModule();
    const text_mod = b.addModule("text", .{
        .root_source_file = b.path("src/core/text.zig"),
        .target = target,
        .optimize = optimize,
    });
    const sort_mod = b.addModule("sort", .{
        .root_source_file = b.path("src/core/sort.zig"),
        .target = target,
        .optimize = optimize,
    });
    const json_args = b.addModule("json_args", .{
        .root_source_file = b.path("src/core/json_args.zig"),
        .target = target,
        .optimize = optimize,
    });
    const http_headers = b.addModule("http_headers", .{
        .root_source_file = b.path("src/core/http_headers.zig"),
        .target = target,
        .optimize = optimize,
    });
    const sse = b.addModule("sse", .{
        .root_source_file = b.path("src/core/sse.zig"),
        .target = target,
        .optimize = optimize,
    });
    const platform = b.addModule("platform", .{
        .root_source_file = b.path("src/platform/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const model = b.addModule("model", .{
        .root_source_file = b.path("src/core/model.zig"),
        .target = target,
        .optimize = optimize,
    });
    const http_transport = b.addModule("http_transport", .{
        .root_source_file = b.path("src/core/http_transport.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "sse", .module = sse }, .{ .name = "http_headers", .module = http_headers } },
    });
    const context_budget = b.addModule("context_budget", .{
        .root_source_file = b.path("src/core/context_budget.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "model", .module = model }},
    });
    const compaction = b.addModule("compaction", .{
        .root_source_file = b.path("src/core/compaction.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "context_budget", .module = context_budget } },
    });
    const security = b.addModule("security", .{ .root_source_file = b.path("src/security/security.zig"), .target = target, .optimize = optimize });
    const sandbox = b.addModule("sandbox", .{ .root_source_file = b.path("src/security/sandbox.zig"), .target = target, .optimize = optimize });
    const worktree = b.addModule("worktree", .{ .root_source_file = b.path("src/runtime/worktree.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "sandbox", .module = sandbox }} });
    const audit = b.addModule("audit", .{ .root_source_file = b.path("src/security/audit.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "security", .module = security }} });
    const schema_mod = b.addModule("schema", .{ .root_source_file = b.path("src/core/schema.zig"), .target = target, .optimize = optimize });
    const observation_mask_mod = b.addModule("observation_mask", .{
        .root_source_file = b.path("src/core/observation_mask.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "model", .module = model }},
    });
    const agent = b.addModule("agent", .{
        .root_source_file = b.path("src/core/agent.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "security", .module = security }, .{ .name = "schema", .module = schema_mod }, .{ .name = "observation_mask", .module = observation_mask_mod } },
    });
    const context_store = b.addModule("context_store", .{
        .root_source_file = b.path("src/core/context_store.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "context_budget", .module = context_budget } },
    });
    const code_mode = b.addModule("code_mode", .{
        .root_source_file = b.path("src/tools/code_mode.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "sandbox", .module = sandbox } },
    });
    const session = b.addModule("session", .{
        .root_source_file = b.path("src/runtime/session.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "agent", .module = agent }, .{ .name = "compaction", .module = compaction } },
    });
    const replacements = b.addModule("replacements", .{
        .root_source_file = b.path("src/tools/replacements.zig"),
        .target = target,
        .optimize = optimize,
    });
    const search = b.addModule("search", .{
        .root_source_file = b.path("src/tools/rg.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sandbox", .module = sandbox }},
    });
    const web_fetch = b.addModule("web_fetch", .{
        .root_source_file = b.path("src/tools/web_fetch.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "model", .module = model } },
    });
    const web_search = b.addModule("web_search", .{
        .root_source_file = b.path("src/tools/web_search.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "model", .module = model }, .{ .name = "web_fetch", .module = web_fetch } },
    });
    const bg_tasks = b.addModule("bg_tasks", .{
        .root_source_file = b.path("src/tools/bg_tasks.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "model", .module = model }, .{ .name = "sandbox", .module = sandbox } },
    });
    const tools = b.addModule("tools", .{
        .root_source_file = b.path("src/tools/tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "replacements", .module = replacements }, .{ .name = "search", .module = search }, .{ .name = "web_fetch", .module = web_fetch }, .{ .name = "web_search", .module = web_search }, .{ .name = "bg_tasks", .module = bg_tasks }, .{ .name = "sandbox", .module = sandbox } },
    });
    const openai = b.addModule("openai", .{
        .root_source_file = b.path("src/providers/openai.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "sse", .module = sse }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers }, .{ .name = "http_transport", .module = http_transport }, .{ .name = "context_budget", .module = context_budget } },
    });
    const openai_responses = b.addModule("openai_responses", .{
        .root_source_file = b.path("src/providers/openai_responses.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "sse", .module = sse }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers }, .{ .name = "http_transport", .module = http_transport }, .{ .name = "context_budget", .module = context_budget } },
    });
    const native_plugin = b.addModule("native_plugin", .{
        .root_source_file = b.path("src/plugins/native_plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    const native_json = b.addModule("native_json", .{
        .root_source_file = b.path("src/plugins/native_json.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "native_plugin", .module = native_plugin }},
    });
    const native_runtime = b.addModule("native_runtime", .{
        .root_source_file = b.path("src/plugins/native_runtime.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "native_plugin", .module = native_plugin }, .{ .name = "native_json", .module = native_json }, .{ .name = "schema", .module = schema_mod } },
    });
    const native_tools = b.addModule("native_tools", .{
        .root_source_file = b.path("src/plugins/native_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "native_runtime", .module = native_runtime }, .{ .name = "native_plugin", .module = native_plugin }, .{ .name = "native_json", .module = native_json } },
    });
    const extensions = b.addModule("extensions", .{
        .root_source_file = b.path("src/plugins/extensions.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "sandbox", .module = sandbox } },
    });
    const extension_tools = b.addModule("extension_tools", .{
        .root_source_file = b.path("src/plugins/extension_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "extensions", .module = extensions }, .{ .name = "agent", .module = agent } },
    });
    const anthropic = b.addModule("anthropic", .{
        .root_source_file = b.path("src/providers/anthropic.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "sse", .module = sse }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers }, .{ .name = "http_transport", .module = http_transport }, .{ .name = "context_budget", .module = context_budget } },
    });
    const gemini = b.addModule("gemini", .{
        .root_source_file = b.path("src/providers/gemini.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "sse", .module = sse }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers }, .{ .name = "http_transport", .module = http_transport }, .{ .name = "context_budget", .module = context_budget } },
    });
    const platform_tests = b.addTest(.{ .name = "platform-tests", .root_module = platform });
    const tui = b.addModule("tui", .{
        .root_source_file = b.path("src/tui/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "platform", .module = platform } },
    });
    const clipboard = b.createModule(.{
        .root_source_file = b.path("src/desktop/clipboard.zig"),
        .target = target,
        .optimize = optimize,
    });
    const clipboard_image = b.createModule(.{
        .root_source_file = b.path("src/desktop/clipboard_image.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "model", .module = model }},
    });
    const version_str = @import("build.zig.zon").version;
    const version_options = b.addOptions();
    version_options.addOption([]const u8, "VERSION", version_str);
    const version = version_options.createModule();
    const mcp = b.addModule("mcp", .{
        .root_source_file = b.path("src/mcp/mcp.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "model", .module = model },
            .{ .name = "sse", .module = sse },
            .{ .name = "http_headers", .module = http_headers },
            .{ .name = "web_fetch", .module = web_fetch },
            .{ .name = "version", .module = version },
            .{ .name = "sandbox", .module = sandbox },
        },
    });
    const mcp_tools = b.addModule("mcp_tools", .{
        .root_source_file = b.path("src/mcp/mcp_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "mcp", .module = mcp } },
    });
    const skill_tools = b.addModule("skill_tools", .{
        .root_source_file = b.path("src/tools/skill_tools.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "model", .module = model }, .{ .name = "sandbox", .module = sandbox } },
    });
    const core = b.addModule("zpi", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "sse", .module = sse },
            .{ .name = "model", .module = model },
            .{ .name = "openai", .module = openai },
            .{ .name = "openai_responses", .module = openai_responses },
            .{ .name = "anthropic", .module = anthropic },
            .{ .name = "gemini", .module = gemini },
            .{ .name = "extensions", .module = extensions },
            .{ .name = "extension_tools", .module = extension_tools },
            .{ .name = "native_runtime", .module = native_runtime },
            .{ .name = "native_tools", .module = native_tools },
            .{ .name = "agent", .module = agent },
            .{ .name = "tools", .module = tools },
            .{ .name = "web_search", .module = web_search },
            .{ .name = "bg_tasks", .module = bg_tasks },
            .{ .name = "session", .module = session },
            .{ .name = "replacements", .module = replacements },
            .{ .name = "mcp", .module = mcp },
            .{ .name = "mcp_tools", .module = mcp_tools },
            .{ .name = "skill_tools", .module = skill_tools },
            .{ .name = "context_budget", .module = context_budget },
            .{ .name = "compaction", .module = compaction },
            .{ .name = "context_store", .module = context_store },
            .{ .name = "code_mode", .module = code_mode },
            .{ .name = "compaction", .module = compaction },
            .{ .name = "security", .module = security },
            .{ .name = "sandbox", .module = sandbox },
            .{ .name = "audit", .module = audit },
            .{ .name = "version", .module = version },
        },
    });
    core.addAnonymousImport("release_notes", .{
        .root_source_file = b.path(b.fmt("docs/releases/v{s}.md", .{version_str})),
    });
    const skills = b.createModule(.{ .root_source_file = b.path("src/cli/skills.zig"), .target = target, .optimize = optimize });
    const prompt_templates = b.createModule(.{ .root_source_file = b.path("src/cli/prompt_templates.zig"), .target = target, .optimize = optimize });
    const tool_selection = b.createModule(.{ .root_source_file = b.path("src/cli/tool_selection.zig"), .target = target, .optimize = optimize });
    const models_json = b.createModule(.{ .root_source_file = b.path("src/cli/models_json.zig"), .target = target, .optimize = optimize });
    const mcp_config = b.createModule(.{
        .root_source_file = b.path("src/cli/mcp_config.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "models_json", .module = models_json }},
    });
    const catalog = b.createModule(.{
        .root_source_file = b.path("src/cli/catalog.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "http_headers", .module = http_headers }, .{ .name = "models_json", .module = models_json }, .{ .name = "mcp_config", .module = mcp_config } },
    });
    const oauth = b.createModule(.{
        .root_source_file = b.path("src/cli/oauth.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "catalog", .module = catalog }, .{ .name = "mcp_config", .module = mcp_config }, .{ .name = "http_headers", .module = http_headers }, .{ .name = "web_fetch", .module = web_fetch } },
    });
    const config = b.createModule(.{
        .root_source_file = b.path("src/cli/config.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zpi", .module = core },
            .{ .name = "http_headers", .module = http_headers },
            .{ .name = "models_json", .module = models_json },
            .{ .name = "catalog", .module = catalog },
            .{ .name = "oauth", .module = oauth },
        },
    });
    const settings = b.createModule(.{
        .root_source_file = b.path("src/cli/settings.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "models_json", .module = models_json } },
    });
    const context_files = b.createModule(.{ .root_source_file = b.path("src/cli/context_files.zig"), .target = target, .optimize = optimize });
    const plugin_manifest = b.createModule(.{
        .root_source_file = b.path("src/cli/plugin_manifest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const manage = b.createModule(.{
        .root_source_file = b.path("src/cli/manage.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "platform", .module = platform },
            .{ .name = "sandbox", .module = sandbox },
            .{ .name = "config", .module = config },
            .{ .name = "catalog", .module = catalog },
            .{ .name = "oauth", .module = oauth },
            .{ .name = "settings", .module = settings },
            .{ .name = "models_json", .module = models_json },
            .{ .name = "mcp_config", .module = mcp_config },
            .{ .name = "plugin_manifest", .module = plugin_manifest },
        },
    });
    manage.addImport("build_options", build_options_mod);
    const error_hint = b.createModule(.{ .root_source_file = b.path("src/cli/error_hint.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "zpi", .module = core }} });
    const plugins = b.createModule(.{
        .root_source_file = b.path("src/plugins/plugins.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "sandbox", .module = sandbox }, .{ .name = "security", .module = security }, .{ .name = "plugin_manifest", .module = plugin_manifest } },
    });
    const recent_session = b.createModule(.{
        .root_source_file = b.path("src/cli/recent_session.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "platform", .module = platform }, .{ .name = "sort", .module = sort_mod } },
    });
    const harness = b.addModule("harness", .{
        .root_source_file = b.path("src/runtime/harness.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zpi", .module = core },
            .{ .name = "http_headers", .module = http_headers },
            .{ .name = "skills", .module = skills },
            .{ .name = "prompt_templates", .module = prompt_templates },
            .{ .name = "tool_selection", .module = tool_selection },
            .{ .name = "config", .module = config },
            .{ .name = "oauth", .module = oauth },
            .{ .name = "settings", .module = settings },
            .{ .name = "models_json", .module = models_json },
            .{ .name = "context_files", .module = context_files },
            .{ .name = "plugins", .module = plugins },
            .{ .name = "plugin_manifest", .module = plugin_manifest },
            .{ .name = "worktree", .module = worktree },
            .{ .name = "system_prompt", .module = b.createModule(.{ .root_source_file = b.path("src/cli/system_prompt.zig"), .target = target, .optimize = optimize }) },
            .{ .name = "recent_session", .module = recent_session },
            .{ .name = "plan_tools", .module = b.createModule(.{ .root_source_file = b.path("src/tools/plan_tools.zig"), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "text", .module = text_mod } } }) },
        },
    });
    const doctor = b.createModule(.{
        .root_source_file = b.path("src/cli/doctor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "config", .module = config }, .{ .name = "settings", .module = settings }, .{ .name = "context_files", .module = context_files }, .{ .name = "error_hint", .module = error_hint }, .{ .name = "skills", .module = skills }, .{ .name = "prompt_templates", .module = prompt_templates }, .{ .name = "mcp_config", .module = mcp_config } },
    });
    const pi_session = b.createModule(.{
        .root_source_file = b.path("src/runtime/pi_session.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "session", .module = session } },
    });
    for ([_]*std.Build.Module{ model, sandbox, session, pi_session, audit, harness, tools, bg_tasks, plugin_manifest, mcp, mcp_config, web_fetch, search, clipboard, code_mode, extensions, skill_tools, plugins, config, oauth, settings, catalog, doctor }) |mod|
        mod.addImport("platform", platform);
    for ([_]*std.Build.Module{ model, http_transport, context_store, sandbox, web_fetch, bg_tasks, tui }) |mod|
        mod.addImport("text", text_mod);
    for ([_]*std.Build.Module{ web_fetch, web_search, bg_tasks, code_mode, context_store, tools }) |mod|
        mod.addImport("json_args", json_args);
    for ([_]*std.Build.Module{ context_store, replacements, search, harness, pi_session, tui }) |mod|
        mod.addImport("sort", sort_mod);
    const acp = b.createModule(.{
        .root_source_file = b.path("src/protocol/acp.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "harness", .module = harness } },
    });
    const acp_tests = b.addTest(.{ .name = "acp-tests", .root_module = acp });
    const mcp_server = b.createModule(.{
        .root_source_file = b.path("src/mcp/mcp_server.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "tool_selection", .module = tool_selection }, .{ .name = "platform", .module = platform } },
    });
    const mcp_server_tests = b.addTest(.{ .name = "mcp-server-tests", .root_module = mcp_server });
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = if (strip and target.result.os.tag != .windows) .none else null,
        .error_tracing = if (strip) false else null,
        .imports = if (tui_mode == .native) &.{
            .{ .name = "zpi", .module = core },
            .{ .name = "harness", .module = harness },
            .{ .name = "tui", .module = tui },
            .{ .name = "clipboard", .module = clipboard },
            .{ .name = "clipboard_image", .module = clipboard_image },
            .{ .name = "tool_selection", .module = tool_selection },
            .{ .name = "pi_session", .module = pi_session },
            .{ .name = "doctor", .module = doctor },
            .{ .name = "mcp_config", .module = mcp_config },
            .{ .name = "manage", .module = manage },
            .{ .name = "platform", .module = platform },
            .{ .name = "context_files", .module = context_files },
            .{ .name = "error_hint", .module = error_hint },
            .{ .name = "acp", .module = acp },
            .{ .name = "mcp_server", .module = mcp_server },
        } else &.{
            .{ .name = "zpi", .module = core },
            .{ .name = "harness", .module = harness },
            .{ .name = "clipboard", .module = clipboard },
            .{ .name = "clipboard_image", .module = clipboard_image },
            .{ .name = "tool_selection", .module = tool_selection },
            .{ .name = "pi_session", .module = pi_session },
            .{ .name = "doctor", .module = doctor },
            .{ .name = "mcp_config", .module = mcp_config },
            .{ .name = "manage", .module = manage },
            .{ .name = "platform", .module = platform },
            .{ .name = "context_files", .module = context_files },
            .{ .name = "error_hint", .module = error_hint },
            .{ .name = "acp", .module = acp },
            .{ .name = "mcp_server", .module = mcp_server },
        },
    });
    exe_module.addImport("build_options", build_options_mod);
    const exe = b.addExecutable(.{
        .name = "zpi",
        .linkage = .dynamic,
        .root_module = exe_module,
    });
    b.installArtifact(exe);
    b.installFile("runtime/js/ts-host.mjs", "share/zpi/ts-host.mjs");
    b.installFile("runtime/js/pi-sdk.mjs", "share/zpi/pi-sdk.mjs");
    b.installFile("runtime/js/zpi-plugin-host.mjs", "share/zpi/zpi-plugin-host.mjs");
    b.installDirectory(.{ .source_dir = b.path("examples/zpi-plugin"), .install_dir = .{ .custom = "share/zpi/examples/zpi-plugin" }, .install_subdir = "" });
    b.installDirectory(.{ .source_dir = b.path("examples/zpi-memory-plugin"), .install_dir = .{ .custom = "share/zpi/examples/zpi-memory-plugin" }, .install_subdir = "" });
    b.installDirectory(.{ .source_dir = b.path("examples/zpi-native-plugin"), .install_dir = .{ .custom = "share/zpi/examples/zpi-native-plugin" }, .install_subdir = "" });
    b.installDirectory(.{ .source_dir = b.path("packages/zpi-plugin-sdk"), .install_dir = .{ .custom = "share/zpi/packages/zpi-plugin-sdk" }, .install_subdir = "" });
    b.installDirectory(.{ .source_dir = b.path("packages/zpi-rpc-sdk"), .install_dir = .{ .custom = "share/zpi/packages/zpi-rpc-sdk" }, .install_subdir = "" });
    b.installDirectory(.{ .source_dir = b.path("packages/zpi-rpc-sdk-py"), .install_dir = .{ .custom = "share/zpi/packages/zpi-rpc-sdk-py" }, .install_subdir = "" });
    b.installFile("include/zpi_plugin.h", "include/zpi_plugin.h");
    b.installFile("include/zpi_plugin_runtime.h", "include/zpi_plugin_runtime.h");

    const provider_smoke = b.addExecutable(.{
        .name = "provider-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/providers/provider_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "zpi", .module = core }, .{ .name = "http_headers", .module = http_headers } },
        }),
    });
    const smoke_cmd = b.addRunArtifact(provider_smoke);
    smoke_cmd.addPassthruArgs();
    b.step("provider-smoke", "Explicit network check using the local amd-radeon configuration").dependOn(&smoke_cmd.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run zpi");
    run_step.dependOn(&run_cmd.step);

    const sort_tests = b.addTest(.{ .name = "sort-tests", .root_module = sort_mod });
    const lib_tests = b.addTest(.{ .name = "core-tests", .root_module = core });
    const exe_tests = std.Build.Step.Compile.create(b, .{ .name = "cli-tests", .kind = .@"test", .linkage = .dynamic, .root_module = exe.root_module });
    const harness_tests = b.addTest(.{ .name = "harness-tests", .root_module = harness });
    const skills_tests = b.addTest(.{ .name = "skills-tests", .root_module = skills });
    const tool_selection_tests = b.addTest(.{ .name = "tool-selection-tests", .root_module = tool_selection });
    const security_tests = b.addTest(.{ .name = "security-tests", .root_module = security });
    const sandbox_tests = b.addTest(.{ .name = "sandbox-tests", .root_module = sandbox });
    const worktree_tests = b.addTest(.{ .name = "worktree-tests", .root_module = worktree });
    const doctor_tests = b.addTest(.{ .name = "doctor-tests", .root_module = doctor });
    const plugin_manifest_tests = b.addTest(.{ .name = "plugin-manifest-tests", .root_module = plugin_manifest });
    const plugin_tests = b.addTest(.{ .name = "plugin-tests", .root_module = plugins });
    const context_files_tests = b.addTest(.{ .name = "context-files-tests", .root_module = context_files });
    const error_hint_tests = b.addTest(.{ .name = "error-hint-tests", .root_module = error_hint });
    const audit_tests = b.addTest(.{ .name = "audit-tests", .root_module = audit });
    const tui_tests = b.addTest(.{ .name = "tui-tests", .root_module = tui });
    const clipboard_tests = b.addTest(.{ .name = "clipboard-tests", .root_module = clipboard });
    const prompt_template_tests = b.addTest(.{ .name = "prompt-template-tests", .root_module = prompt_templates });
    const pi_session_tests = b.addTest(.{ .name = "pi-session-tests", .root_module = pi_session });
    const sse_tests = b.addTest(.{ .name = "sse-tests", .root_module = sse });
    const http_header_tests = b.addTest(.{ .name = "http-header-tests", .root_module = http_headers });
    const http_transport_tests = b.addTest(.{
        .name = "http-transport-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/http_transport_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "http_transport", .module = http_transport }, .{ .name = "sse", .module = sse } },
        }),
    });
    const model_tests = b.addTest(.{ .name = "model-tests", .root_module = model });
    const context_budget_tests = b.addTest(.{ .name = "context-budget-tests", .root_module = context_budget });
    const context_store_tests = b.addTest(.{ .name = "context-store-tests", .root_module = context_store });
    const code_mode_tests = b.addTest(.{ .name = "code-mode-tests", .root_module = code_mode });
    const compaction_tests = b.addTest(.{ .name = "compaction-tests", .root_module = compaction });
    const mcp_tests = b.addTest(.{ .name = "mcp-tests", .root_module = mcp });
    const mcp_tool_tests = b.addTest(.{ .name = "mcp-tool-tests", .root_module = mcp_tools });
    const extension_tool_tests = b.addTest(.{ .name = "extension-tool-tests", .root_module = extension_tools });
    const replacement_tests = b.addTest(.{ .name = "replacement-tests", .root_module = replacements });
    const search_tests = b.addTest(.{ .name = "search-tests", .root_module = search });
    const web_fetch_tests = b.addTest(.{ .name = "web-fetch-tests", .root_module = web_fetch });
    const web_search_tests = b.addTest(.{ .name = "web-search-tests", .root_module = web_search });
    const bg_tasks_tests = b.addTest(.{ .name = "bg-tasks-tests", .root_module = bg_tasks });
    const session_tests = b.addTest(.{
        .name = "session-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime/session_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "session", .module = session } },
        }),
    });
    const tool_tests = b.addTest(.{
        .name = "tool-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/tools_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "agent", .module = agent }, .{ .name = "tools", .module = tools } },
        }),
    });
    const agent_tests = b.addTest(.{
        .name = "agent-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core/agent_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "model", .module = model }, .{ .name = "agent", .module = agent }, .{ .name = "security", .module = security } },
        }),
    });
    const openai_tests = b.addTest(.{
        .name = "openai-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/providers/openai_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "openai", .module = openai }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers } },
        }),
    });
    const openai_responses_tests = b.addTest(.{
        .name = "openai-responses-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/providers/openai_responses_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "openai_responses", .module = openai_responses }, .{ .name = "model", .module = model }, .{ .name = "http_headers", .module = http_headers } },
        }),
    });
    const anthropic_edge_tests = b.addTest(.{
        .name = "anthropic-edge-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/providers/anthropic_edge_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "anthropic", .module = anthropic }, .{ .name = "model", .module = model }, .{ .name = "sse", .module = sse }, .{ .name = "http_headers", .module = http_headers } },
        }),
    });
    const anthropic_tests = b.addTest(.{
        .name = "anthropic-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/providers/anthropic_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "anthropic", .module = anthropic }, .{ .name = "model", .module = model }, .{ .name = "sse", .module = sse }, .{ .name = "http_headers", .module = http_headers } },
        }),
    });
    const gemini_tests = b.addTest(.{
        .name = "gemini-tests",
        .root_module = gemini,
    });
    const mcp_config_tests = b.addTest(.{
        .name = "mcp-config-tests",
        .root_module = mcp_config,
    });
    const config_tests = b.addTest(.{
        .name = "config-tests",
        .root_module = config,
    });
    const settings_tests = b.addTest(.{
        .name = "settings-tests",
        .root_module = settings,
    });
    const catalog_tests = b.addTest(.{
        .name = "catalog-tests",
        .root_module = catalog,
    });
    const oauth_tests = b.addTest(.{
        .name = "oauth-tests",
        .root_module = oauth,
    });
    const skill_tools_tests = b.addTest(.{
        .name = "skill-tools-tests",
        .root_module = skill_tools,
    });
    const manage_tests = b.addTest(.{
        .name = "manage-tests",
        .root_module = manage,
    });
    const extension_tests = b.addTest(.{
        .name = "extension-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/plugins/extensions_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "extensions", .module = extensions }},
        }),
    });
    const native_tests = b.addTest(.{
        .name = "native-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/plugins/native_plugin_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "native_plugin", .module = native_plugin }},
        }),
    });
    native_tests.root_module.addIncludePath(b.path("include"));
    native_tests.root_module.addCSourceFile(.{ .file = b.path("tests/fixtures/native-c-plugin.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    const native_value_tests = b.addTest(.{ .name = "native-value-tests", .root_module = native_plugin });
    const native_json_tests = b.addTest(.{ .name = "native-json-tests", .root_module = native_json });
    const test_step = b.step("test", "Run unit tests");
    const native_fixtures = b.step("native-fixtures", "Install native plugin test fixture libraries");
    const platform_install = b.step("install-platform-probes", "Install CLI and platform test probe binaries into prefix/bin");
    const test_binaries = b.step("test-binaries", "Install test executables for guest execution");
    for ([_][]const u8{ "c", "zig" }) |language| {
        const fixture_module = b.createModule(.{
            .root_source_file = if (std.mem.eql(u8, language, "zig")) b.path("tests/fixtures/native-runtime-plugin.zig") else b.path("tests/fixtures/native-runtime-empty.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "native_runtime", .module = native_runtime }, .{ .name = "native_plugin", .module = native_plugin } },
        });
        if (std.mem.eql(u8, language, "c")) {
            fixture_module.addIncludePath(b.path("include"));
            fixture_module.addCSourceFile(.{ .file = b.path("tests/fixtures/native-runtime-plugin.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        }
        const library = b.addLibrary(.{ .name = b.fmt("zpi-native-{s}-fixture", .{language}), .linkage = .dynamic, .root_module = fixture_module });
        const fixture_options = b.addOptions();
        fixture_options.addOptionPath("path", library.getEmittedBin());
        const test_module = b.createModule(.{
            .root_source_file = b.path("src/plugins/native_runtime_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "native_runtime", .module = native_runtime }, .{ .name = "native_plugin", .module = native_plugin }, .{ .name = "native_tools", .module = native_tools }, .{ .name = "agent", .module = agent } },
        });
        test_module.addOptions("native_fixture", fixture_options);
        // System dlopen on musl requires a dynamically linked host.
        const runtime_tests = std.Build.Step.Compile.create(b, .{
            .name = b.fmt("native-runtime-{s}-tests", .{language}),
            .kind = .@"test",
            .linkage = .dynamic,
            .root_module = test_module,
        });
        const install_library = b.addInstallArtifact(library, .{});
        const run_tests = b.addRunArtifact(runtime_tests);
        run_tests.addFileInput(library.getEmittedBin());
        test_step.dependOn(&run_tests.step);
        native_fixtures.dependOn(&install_library.step);
        platform_install.dependOn(&install_library.step);
        platform_install.dependOn(&b.addInstallArtifact(runtime_tests, .{}).step);
        test_binaries.dependOn(&install_library.step);
        test_binaries.dependOn(&b.addInstallArtifact(runtime_tests, .{}).step);
    }
    const rejection_options = b.addOptions();
    const rejection_libraries = b.allocator.alloc(*std.Build.Step.Compile, 10) catch @panic("OOM");
    for (0..10) |index| {
        const fixture_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        fixture_module.addIncludePath(b.path("include"));
        fixture_module.addCSourceFile(.{
            .file = b.path("tests/fixtures/native-rejection-plugin.c"),
            .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", b.fmt("-DCASE={d}", .{index}) },
        });
        const library = b.addLibrary(.{ .name = b.fmt("zpi-rejection-{d}", .{index}), .linkage = .dynamic, .root_module = fixture_module });
        rejection_libraries[index] = library;
        rejection_options.addOptionPath(b.fmt("case_{d}", .{index}), library.getEmittedBin());
    }
    // Callback-error matrix: one independently compiled library per callback so
    // each host error mapping is exercised in isolation.
    const callback_error_options = b.addOptions();
    const callback_error_libraries = b.allocator.alloc(*std.Build.Step.Compile, 9) catch @panic("OOM");
    for (0..9) |index| {
        const fixture_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        fixture_module.addIncludePath(b.path("include"));
        fixture_module.addCSourceFile(.{
            .file = b.path("tests/fixtures/native-callback-error-plugin.c"),
            .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", b.fmt("-DCASE={d}", .{index}) },
        });
        const library = b.addLibrary(.{ .name = b.fmt("zpi-callback-error-{d}", .{index}), .linkage = .dynamic, .root_module = fixture_module });
        callback_error_libraries[index] = library;
        callback_error_options.addOptionPath(b.fmt("case_{d}", .{index}), library.getEmittedBin());
    }
    const callback_error_module = b.createModule(.{
        .root_source_file = b.path("src/plugins/native_callback_error_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "native_runtime", .module = native_runtime }, .{ .name = "native_plugin", .module = native_plugin } },
    });
    callback_error_module.addOptions("callback_error_fixtures", callback_error_options);
    const callback_error_tests = std.Build.Step.Compile.create(b, .{ .name = "native-callback-error-tests", .kind = .@"test", .linkage = .dynamic, .root_module = callback_error_module });
    const callback_error_run = b.addRunArtifact(callback_error_tests);
    for (callback_error_libraries) |library| callback_error_run.addFileInput(library.getEmittedBin());
    test_step.dependOn(&callback_error_run.step);
    for (callback_error_libraries) |library| test_binaries.dependOn(&b.addInstallArtifact(library, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(callback_error_tests, .{}).step);

    const rejection_module = b.createModule(.{
        .root_source_file = b.path("src/plugins/native_rejection_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "native_runtime", .module = native_runtime }},
    });
    rejection_module.addOptions("rejection_fixtures", rejection_options);
    const rejection_tests = std.Build.Step.Compile.create(b, .{ .name = "native-rejection-tests", .kind = .@"test", .linkage = .dynamic, .root_module = rejection_module });
    const rejection_run = b.addRunArtifact(rejection_tests);
    for (rejection_libraries) |library| rejection_run.addFileInput(library.getEmittedBin());
    test_step.dependOn(&rejection_run.step);
    for (rejection_libraries) |library| test_binaries.dependOn(&b.addInstallArtifact(library, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(rejection_tests, .{}).step);
    test_step.dependOn(&b.addRunArtifact(native_tests).step);
    test_step.dependOn(&b.addRunArtifact(native_value_tests).step);
    test_step.dependOn(&b.addRunArtifact(native_json_tests).step);
    const extension_test_run = b.addRunArtifact(extension_tests);
    // These tests execute a runtime-selected SDK and scripts outside the Zig
    // import graph. Do not reuse a cached skip or an old script's success.
    extension_test_run.has_side_effects = true;
    test_step.dependOn(&extension_test_run.step);
    test_step.dependOn(&b.addRunArtifact(anthropic_tests).step);
    test_step.dependOn(&b.addRunArtifact(anthropic_edge_tests).step);
    test_step.dependOn(&b.addRunArtifact(sort_tests).step);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(harness_tests).step);
    test_step.dependOn(&b.addRunArtifact(skills_tests).step);
    test_step.dependOn(&b.addRunArtifact(tool_selection_tests).step);
    test_step.dependOn(&b.addRunArtifact(security_tests).step);
    test_step.dependOn(&b.addRunArtifact(sandbox_tests).step);
    test_step.dependOn(&b.addRunArtifact(worktree_tests).step);
    test_step.dependOn(&b.addRunArtifact(doctor_tests).step);
    test_step.dependOn(&b.addRunArtifact(plugin_manifest_tests).step);
    test_step.dependOn(&b.addRunArtifact(plugin_tests).step);
    test_step.dependOn(&b.addRunArtifact(context_files_tests).step);
    test_step.dependOn(&b.addRunArtifact(error_hint_tests).step);
    test_step.dependOn(&b.addRunArtifact(acp_tests).step);
    test_step.dependOn(&b.addRunArtifact(audit_tests).step);
    if (tui_mode == .native) test_step.dependOn(&b.addRunArtifact(tui_tests).step);
    test_step.dependOn(&b.addRunArtifact(clipboard_tests).step);
    test_step.dependOn(&b.addRunArtifact(sse_tests).step);
    test_step.dependOn(&b.addRunArtifact(http_header_tests).step);
    test_step.dependOn(&b.addRunArtifact(http_transport_tests).step);
    test_step.dependOn(&b.addRunArtifact(model_tests).step);
    test_step.dependOn(&b.addRunArtifact(context_budget_tests).step);
    test_step.dependOn(&b.addRunArtifact(context_store_tests).step);
    test_step.dependOn(&b.addRunArtifact(code_mode_tests).step);
    test_step.dependOn(&b.addRunArtifact(compaction_tests).step);
    test_step.dependOn(&b.addRunArtifact(mcp_tests).step);
    test_step.dependOn(&b.addRunArtifact(mcp_server_tests).step);
    test_step.dependOn(&b.addRunArtifact(mcp_tool_tests).step);
    test_step.dependOn(&b.addRunArtifact(extension_tool_tests).step);
    test_step.dependOn(&b.addRunArtifact(prompt_template_tests).step);
    test_step.dependOn(&b.addRunArtifact(pi_session_tests).step);
    test_step.dependOn(&b.addRunArtifact(openai_tests).step);
    test_step.dependOn(&b.addRunArtifact(openai_responses_tests).step);
    test_step.dependOn(&b.addRunArtifact(gemini_tests).step);
    test_step.dependOn(&b.addRunArtifact(mcp_config_tests).step);
    test_step.dependOn(&b.addRunArtifact(config_tests).step);
    test_step.dependOn(&b.addRunArtifact(settings_tests).step);
    test_step.dependOn(&b.addRunArtifact(catalog_tests).step);
    test_step.dependOn(&b.addRunArtifact(oauth_tests).step);
    test_step.dependOn(&b.addRunArtifact(skill_tools_tests).step);
    test_step.dependOn(&b.addRunArtifact(manage_tests).step);
    test_step.dependOn(&b.addRunArtifact(platform_tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "schema-tests", .root_module = schema_mod })).step);
    test_step.dependOn(&b.addRunArtifact(agent_tests).step);
    test_step.dependOn(&b.addRunArtifact(tool_tests).step);
    test_step.dependOn(&b.addRunArtifact(session_tests).step);
    test_step.dependOn(&b.addRunArtifact(replacement_tests).step);
    test_step.dependOn(&b.addRunArtifact(search_tests).step);
    test_step.dependOn(&b.addRunArtifact(web_fetch_tests).step);
    test_step.dependOn(&b.addRunArtifact(web_search_tests).step);
    test_step.dependOn(&b.addRunArtifact(bg_tasks_tests).step);
    const changelog_tests = b.addTest(.{
        .name = "changelog-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/changelog.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(changelog_tests).step);

    // Sans-I/O WASM Core: native unit tests + `zig build wasm` (`wasm32-freestanding`).
    const wasm_core_native = b.createModule(.{
        .root_source_file = b.path("src/wasm/wasm_core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "model", .module = model },
            .{ .name = "sse", .module = sse },
            .{ .name = "schema", .module = schema_mod },
            .{ .name = "context_budget", .module = context_budget },
            .{ .name = "compaction", .module = compaction },
            .{ .name = "context_store", .module = context_store },
            .{ .name = "observation_mask", .module = observation_mask_mod },
            .{ .name = "openai", .module = openai },
            .{ .name = "openai_responses", .module = openai_responses },
            .{ .name = "anthropic", .module = anthropic },
            .{ .name = "gemini", .module = gemini },
            .{ .name = "version", .module = version },
        },
    });
    const wasm_core_tests = b.addTest(.{ .name = "wasm-core-tests", .root_module = wasm_core_native });
    test_step.dependOn(&b.addRunArtifact(wasm_core_tests).step);

    // Cross-compile the CLI and probes without requiring a target emulator.
    const text_tests = b.addTest(.{ .name = "text-tests", .root_module = text_mod });
    const json_args_tests = b.addTest(.{ .name = "json-args-tests", .root_module = json_args });
    test_step.dependOn(&b.addRunArtifact(text_tests).step);
    test_step.dependOn(&b.addRunArtifact(json_args_tests).step);
    const platform_check = b.step("platform-check", "Compile the CLI and platform probes without running them");
    platform_check.dependOn(&exe.step);
    platform_install.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const platform_test = b.step("test-platform", "Run native platform and core probes");
    for ([_]*std.Build.Step.Compile{ text_tests, json_args_tests, platform_tests, model_tests, wasm_core_tests, http_transport_tests, openai_tests, tui_tests, security_tests, audit_tests, session_tests, sandbox_tests, mcp_server_tests, web_fetch_tests, native_tests, code_mode_tests, doctor_tests, error_hint_tests, worktree_tests }) |probe| {
        platform_check.dependOn(&probe.step);
        platform_install.dependOn(&b.addInstallArtifact(probe, .{}).step);
        platform_test.dependOn(&b.addRunArtifact(probe).step);
    }

    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const wasm_optimize = b.option(std.builtin.Optimize, "wasm-optimize", "Optimize mode for zpi-core.wasm (default: small)") orelse .small;
    const wasm_http_headers = b.createModule(.{ .root_source_file = b.path("src/core/http_headers.zig"), .target = wasm_target, .optimize = wasm_optimize });
    const wasm_sse = b.createModule(.{ .root_source_file = b.path("src/core/sse.zig"), .target = wasm_target, .optimize = wasm_optimize });
    const wasm_text = b.createModule(.{ .root_source_file = b.path("src/core/text.zig"), .target = wasm_target, .optimize = wasm_optimize });
    const wasm_model = b.createModule(.{ .root_source_file = b.path("src/core/model.zig"), .target = wasm_target, .optimize = wasm_optimize, .imports = &.{.{ .name = "text", .module = wasm_text }} });
    const wasm_schema = b.createModule(.{ .root_source_file = b.path("src/core/schema.zig"), .target = wasm_target, .optimize = wasm_optimize });
    const wasm_context_budget = b.createModule(.{
        .root_source_file = b.path("src/core/context_budget.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{.{ .name = "model", .module = wasm_model }},
    });
    const wasm_compaction = b.createModule(.{
        .root_source_file = b.path("src/core/compaction.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "model", .module = wasm_model },
            .{ .name = "context_budget", .module = wasm_context_budget },
        },
    });
    const wasm_observation_mask = b.createModule(.{
        .root_source_file = b.path("src/core/observation_mask.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{.{ .name = "model", .module = wasm_model }},
    });
    const wasm_sort = b.createModule(.{
        .root_source_file = b.path("src/core/sort.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
    });
    const wasm_context_store = b.createModule(.{
        .root_source_file = b.path("src/core/context_store.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "context_budget", .module = wasm_context_budget },
            .{ .name = "sort", .module = wasm_sort },
        },
    });
    const wasm_openai = b.createModule(.{
        .root_source_file = b.path("src/providers/openai.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "sse", .module = wasm_sse },
            .{ .name = "model", .module = wasm_model },
            .{ .name = "http_headers", .module = wasm_http_headers },
            .{ .name = "context_budget", .module = wasm_context_budget },
        },
    });
    const wasm_openai_responses = b.createModule(.{
        .root_source_file = b.path("src/providers/openai_responses.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "sse", .module = wasm_sse },
            .{ .name = "model", .module = wasm_model },
            .{ .name = "http_headers", .module = wasm_http_headers },
            .{ .name = "context_budget", .module = wasm_context_budget },
        },
    });
    const wasm_anthropic = b.createModule(.{
        .root_source_file = b.path("src/providers/anthropic.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "sse", .module = wasm_sse },
            .{ .name = "model", .module = wasm_model },
            .{ .name = "http_headers", .module = wasm_http_headers },
            .{ .name = "context_budget", .module = wasm_context_budget },
        },
    });
    const wasm_gemini = b.createModule(.{
        .root_source_file = b.path("src/providers/gemini.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .imports = &.{
            .{ .name = "sse", .module = wasm_sse },
            .{ .name = "model", .module = wasm_model },
            .{ .name = "http_headers", .module = wasm_http_headers },
            .{ .name = "context_budget", .module = wasm_context_budget },
        },
    });
    const wasm_exe = b.addExecutable(.{
        .name = "zpi-core",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm/wasm_core.zig"),
            .target = wasm_target,
            .optimize = wasm_optimize,
            .strip = true,
            .imports = &.{
                .{ .name = "model", .module = wasm_model },
                .{ .name = "sse", .module = wasm_sse },
                .{ .name = "schema", .module = wasm_schema },
                .{ .name = "context_budget", .module = wasm_context_budget },
                .{ .name = "compaction", .module = wasm_compaction },
                .{ .name = "context_store", .module = wasm_context_store },
                .{ .name = "observation_mask", .module = wasm_observation_mask },
                .{ .name = "openai", .module = wasm_openai },
                .{ .name = "openai_responses", .module = wasm_openai_responses },
                .{ .name = "anthropic", .module = wasm_anthropic },
                .{ .name = "gemini", .module = wasm_gemini },
                .{ .name = "version", .module = version },
            },
        }),
    });
    wasm_exe.entry = .disabled;
    wasm_exe.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    const wasm_step = b.step("wasm", "Build zpi-core.wasm (wasm32-freestanding sans-I/O core)");
    wasm_step.dependOn(&install_wasm.step);

    // Compile/install target tests without executing them on the build host.
    test_binaries.dependOn(&b.addInstallArtifact(native_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(native_value_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(native_json_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(extension_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(anthropic_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(anthropic_edge_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(lib_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(exe_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(harness_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(skills_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(tool_selection_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(security_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(sandbox_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(worktree_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(doctor_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(plugin_manifest_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(plugin_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(context_files_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(error_hint_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(audit_tests, .{}).step);
    if (tui_mode == .native) test_binaries.dependOn(&b.addInstallArtifact(tui_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(clipboard_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(sse_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(http_header_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(http_transport_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(model_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(context_budget_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(context_store_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(code_mode_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(compaction_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(mcp_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(mcp_tool_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(extension_tool_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(prompt_template_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(pi_session_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(openai_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(openai_responses_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(gemini_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(mcp_config_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(catalog_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(oauth_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(skill_tools_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(manage_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(platform_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(agent_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(tool_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(session_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(replacement_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(search_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(web_fetch_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(web_search_tests, .{}).step);
    test_binaries.dependOn(&b.addInstallArtifact(bg_tasks_tests, .{}).step);
}
