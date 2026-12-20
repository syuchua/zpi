//! `zpi doctor`: offline onboarding report. It performs no network requests,
//! executes no project or user code, loads no pi SDK, and prints no credential
//! values, URLs, commands or file contents. Only presence, counts and bounded
//! package metadata are reported.
const std = @import("std");
const zpi = @import("zpi");
/// Reported by main, which owns the compile-time TUI option.
pub var tui_built = true;
const config = @import("config");
const settings_mod = @import("settings");
const skills = @import("skills");
const prompt_templates = @import("prompt_templates");
const context_files = @import("context_files");
const mcp_config = @import("mcp_config");

pub const Options = struct {
    host_cwd: []const u8,
    home: ?[]const u8,
    environ: *const std.process.Environ.Map,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?zpi.model.ThinkingLevel = null,
    endpoint: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    models_file: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    pi_sdk: ?[]const u8 = null,
    trust_project: bool = false,
    enable_project_context: bool = false,
    no_context_files: bool = false,
    no_skills: bool = false,
    skills: []const []const u8 = &.{},
    trust_project_skills: bool = false,
    no_prompt_templates: bool = false,
    prompt_templates: []const []const u8 = &.{},
    trust_project_prompts: bool = false,
    trust_project_mcp: bool = false,
    no_mcp_config: bool = false,
    strict: bool = false,
};

/// Warnings mark items that usually prevent a first request or make tools
/// unavailable. By default they are advisory (`zpi doctor` exits 0); pass
/// `--strict` to exit non-zero when any warning is reported.
pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, writer: *std.Io.Writer, options: Options) !void {
    var warnings: usize = 0;
    try writer.print("zpi doctor {s}\n", .{zpi.VERSION});
    try writer.print("  build:    optimize {s}, tui {s}\n", .{ @tagName(@import("builtin").mode), if (tui_built) "native" else "none (headless)" });
    try terminal(io, env, writer);
    try models(io, a, writer, options, &warnings);
    if (options.no_skills) {
        try writer.writeAll("  skills:   disabled by --no-skills\n");
    } else try skillsReport(io, a, writer, options);
    if (options.no_prompt_templates) {
        try writer.writeAll("  templates: disabled by --no-prompt-templates\n");
    } else try templatesReport(io, a, writer, options);
    try contextReport(io, a, writer, options);
    try mcpReport(io, a, writer, options);
    try searchReport(io, a, writer, options, &warnings);
    try nodeReport(io, a, writer, options, &warnings);
    try pluginsAndHooksReport(io, a, writer, options);
    const sandbox_backend = zpi.sandbox.detectBackend(io, .auto) catch null;
    const sandbox_status = if (sandbox_backend) |backend| @tagName(backend) else "unavailable";
    if (comptime @import("builtin").target.os.tag == .windows) {
        if (@import("platform").shell.Shell.native()) |sh| {
            const path_str = switch (sh) {
                .pwsh7 => |p| p,
                .git_bash => |p| p,
                .posix => "/bin/sh",
            };
            try writer.print("  shell:    {s} ({s})\n", .{ sh.dialect().label(), path_str });
        } else |_| {
            try writer.writeAll("  shell:    unavailable (install PowerShell 7 `pwsh.exe` or Git for Windows)\n");
            warnings += 1;
        }
    }
    try writer.print("  sandbox:  {s} (default: workspace-write when available, + temp in compatibility mode; override with --sandbox or settings.json)\n", .{sandbox_status});
    if (sandbox_backend == null) {
        try writer.writeAll("            warning: default compatibility mode will fall back to unconfined execution on this host\n");
        if (comptime @import("builtin").target.os.tag == .windows) {
            try writer.writeAll("            hint: OS kernel sandboxing is not yet supported on Windows; default compatibility mode falls back to unconfined execution; pass --require-sandbox to fail closed\n");
        } else {
            try writer.writeAll("            hint: install bubblewrap (`bwrap`) on Linux or upgrade to kernel 5.13+ for Landlock; pass --require-sandbox (or settings.json `sandboxRequired: true`) to fail closed\n");
        }
        warnings += 1;
    }
    try subagentReport(io, a, writer, options);
    try writer.print("  policy:   project resources {s}; project files remain untrusted data and MCP commands are never run by doctor\n", .{
        if (options.trust_project or options.trust_project_skills or options.trust_project_prompts or options.trust_project_mcp or options.enable_project_context)
            "included in this report by explicit trust flags"
        else
            "not loaded unless explicitly trusted",
    });
    if (warnings == 0) {
        try writer.writeAll("\nno warnings; start with `zpi` in a terminal or `zpi -p \"hello\"`\n");
    } else {
        try writer.print("\n{d} warning(s); resolve the relevant ones before the first request (re-check with `zpi doctor --strict`)\n", .{warnings});
        if (options.strict) {
            try writer.flush();
            return error.DoctorWarnings;
        }
    }
}

fn terminal(io: std.Io, env: *const std.process.Environ.Map, writer: *std.Io.Writer) !void {
    const stdin_tty = std.Io.File.stdin().isTty(io) catch false;
    const stdout_tty = std.Io.File.stdout().isTty(io) catch false;
    const ansi = std.Io.File.stdout().supportsAnsiEscapeCodes(io) catch false;
    const dumb = std.mem.eql(u8, env.get("TERM") orelse "", "dumb");
    const mode = if (!tui_built)
        "not built"
    else if (!stdin_tty or !stdout_tty)
        "inactive until stdin and stdout are terminals"
    else if (dumb)
        "regular (TERM=dumb)"
    else if (ansi)
        "fullscreen available"
    else
        "regular (no ANSI)";
    try writer.print("  terminal: stdin {s}, stdout {s}, ansi {s}, tui {s}\n", .{
        if (stdin_tty) "tty" else "redirected",
        if (stdout_tty) "tty" else "redirected",
        if (ansi) "supported" else "not detected",
        mode,
    });
}

/// Effective model selection from the same loader the CLI uses, with a
/// human-readable origin. On failure the report shows the error name and a
/// static hint, never configuration text.
fn models(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options, warnings: *usize) !void {
    const settings = settings_mod.load(a, io, options.host_cwd, options.environ) catch |err| blk: {
        try writer.print("  settings: unavailable ({s})\n", .{@errorName(err)});
        break :blk settings_mod.Settings{};
    };
    try writer.print("  security: {s} (settings default)\n", .{@tagName(settings.security_mode)});
    if (settings.security_mode == .secure and settings.audit_log == null) {
        try writer.writeAll("            hint: configure auditLog or pass --audit-log PATH\n");
        warnings.* += 1;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const config_result = config.loadWithSource(arena.allocator(), io, options.environ, .{
        .provider = options.provider,
        .model = options.model,
        .endpoint = options.endpoint,
        .api_key = options.api_key,
        .models_file = options.models_file,
        .default_provider = settings.default_provider,
        .default_model = settings.default_model,
        .allow_auth_refresh = false,
    });
    const selection = switch (config_result.selection) {
        .ok => |selection| selection,
        .err => |err| {
            try writer.print("  models:   unavailable ({s})\n", .{@errorName(err)});
            if (hintFor(err)) |hint| try writer.print("            hint: {s}\n", .{hint});
            try writer.print("  source:   {s}\n", .{config_result.source.label()});
            warnings.* += 1;
            return;
        },
    };
    try writer.print("  models:   provider {s}, model {s}, api {s}\n", .{ selection.provider, selection.model, @tagName(selection.api) });
    try writer.print("  source:   {s}\n", .{config_result.source.label()});
    try writer.print("  endpoint: configured ({s})\n", .{endpointShape(selection.endpoint)});
    try writer.print("  credential: {s}\n", .{credentialState(options, settings.default_provider)});
    if (selection.api_key.len == 0) {
        try writer.writeAll("            hint: run `zpi init`, `zpi auth login <provider>`, or `zpi auth set <provider> --stdin`\n");
        warnings.* += 1;
    }
    const thinking = options.thinking orelse selection.thinking_suffix orelse settings.default_thinking_level orelse .off;
    try writer.print("  thinking: {s}\n", .{@tagName(thinking)});
}

/// Only the URL scheme is reported so a proxy or fixture is recognizable
/// without exposing hosts, paths, queries or embedded credentials.
fn isWithin(path: []const u8, directory: []const u8) bool {
    if (std.mem.eql(u8, path, directory)) return true;
    if (!std.mem.startsWith(u8, path, directory)) return false;
    if (directory.len == 0 or std.fs.path.isSep(directory[directory.len - 1])) return true;
    return path.len > directory.len and std.fs.path.isSep(path[directory.len]);
}

fn endpointShape(endpoint: []const u8) []const u8 {
    if (std.mem.startsWith(u8, endpoint, "https://")) return "https scheme";
    if (std.mem.startsWith(u8, endpoint, "http://")) return "http scheme";
    return "custom scheme";
}

/// Credentials report presence only; values are never read into the report.
fn credentialState(options: Options, default_provider: ?[]const u8) []const u8 {
    if (options.api_key) |key| return if (key.len == 0) "from --api-key (empty)" else "from --api-key";
    const provider = options.provider orelse default_provider orelse "openai";
    if (std.mem.eql(u8, provider, "anthropic")) return envState(options.environ, "ANTHROPIC_API_KEY");
    if (std.mem.eql(u8, provider, "openai")) return envState(options.environ, "OPENAI_API_KEY");
    if (std.mem.eql(u8, provider, "gemini")) {
        if (options.environ.get("GEMINI_API_KEY")) |v| return if (v.len == 0) "environment variable set but empty" else "available from environment";
        return envState(options.environ, "GOOGLE_API_KEY");
    }
    return "resolved from models.json for the configured provider";
}

fn envState(env: *const std.process.Environ.Map, name: []const u8) []const u8 {
    const value = env.get(name) orelse return "not available";
    return if (value.len == 0) "environment variable set but empty" else "available from environment";
}

fn hintFor(err: anyerror) ?[]const u8 {
    const name = @errorName(err);
    inline for (.{
        .{ "ProviderNotConfigured", "run `zpi init` or set --provider openai, anthropic, or gemini (or add a provider to models.json)" },
        .{ "MissingProviderEndpoint", "add baseUrl to the provider entry in models.json" },
        .{ "MissingCredentialEnvironment", "set the environment variable named by the models.json credential reference" },
        .{ "MissingProviderCredential", "run `zpi init`, `zpi auth login <provider>`, or `zpi auth set <provider> --stdin`" },
        .{ "InvalidModelsConfig", "models.json must use the supported JSON-with-comments subset" },
        .{ "InvalidModelsUtf8", "models.json must be UTF-8 text" },
        .{ "FileNotFound", "an explicit --models-file or ZPI_MODELS_FILE path does not exist" },
        .{ "InvalidModel", "choose a model with --model or list one under the provider in models.json" },
    }) |rule| {
        if (std.mem.eql(u8, name, rule[0])) return rule[1];
    }
    return null;
}

fn mcpReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    if (options.no_mcp_config) {
        try writer.writeAll("  mcp:      disabled by --no-mcp-config\n");
        return;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const entries = mcp_config.load(
        arena.allocator(),
        io,
        options.host_cwd,
        options.cwd orelse options.host_cwd,
        options.environ,
        options.trust_project_mcp,
        false,
    ) catch |err| {
        try writer.print("  mcp:      unavailable ({s})\n", .{@errorName(err)});
        return;
    };
    var project_count: usize = 0;
    for (entries) |entry| if (entry.source == .project) {
        project_count += 1;
    };
    try writer.print("  mcp:      {d} configured ({d} project){s}\n", .{
        entries.len,
        project_count,
        if (options.trust_project or options.trust_project_mcp) " [project trust enabled]" else "",
    });
}

fn skillsReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    const found = skills.discover(a, io, options.host_cwd, options.cwd orelse options.host_cwd, options.home, options.environ.get("PI_CODING_AGENT_DIR"), options.skills, options.trust_project or options.trust_project_skills, true) catch |err| {
        try writer.print("  skills:   unavailable ({s})\n", .{@errorName(err)});
        return;
    };
    defer skills.freeSkills(a, found);
    var project_count: usize = 0;
    for (found) |skill| if (isWithin(skill.path, options.cwd orelse options.host_cwd)) {
        project_count += 1;
    };
    try writer.print("  skills:   {d} available ({d} project){s}\n", .{
        found.len,
        project_count,
        if (options.trust_project or options.trust_project_skills) " [project trust enabled]" else "",
    });
}

fn templatesReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    const base = prompt_templates.discover(a, io, .{
        .launch_cwd = options.host_cwd,
        .project_cwd = options.cwd orelse options.host_cwd,
        .home = options.home,
        .agent_dir = options.environ.get("PI_CODING_AGENT_DIR"),
        .paths = options.prompt_templates,
        .defaults = true,
        .trust_project = false,
    }) catch |err| {
        try writer.print("  templates: unavailable ({s})\n", .{@errorName(err)});
        return;
    };
    const trust = options.trust_project or options.trust_project_prompts;
    const found = if (trust) try prompt_templates.discover(a, io, .{
        .launch_cwd = options.host_cwd,
        .project_cwd = options.cwd orelse options.host_cwd,
        .home = options.home,
        .agent_dir = options.environ.get("PI_CODING_AGENT_DIR"),
        .paths = options.prompt_templates,
        .defaults = true,
        .trust_project = true,
    }) else base;
    try writer.print("  templates: {d} available ({d} project){s}\n", .{
        found.len,
        if (trust) found.len -| base.len else 0,
        if (trust) " [project trust enabled]" else "",
    });
}

fn contextReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    const project = options.cwd orelse options.host_cwd;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const user_settings = settings_mod.load(arena.allocator(), io, options.host_cwd, options.environ) catch settings_mod.Settings{};
    const project_settings = if (options.trust_project)
        settings_mod.loadProjectScoped(arena.allocator(), io, project, options.environ) catch settings_mod.Settings{}
    else
        settings_mod.Settings{};
    const opt_in: context_files.OptIn = .{
        .flag = options.enable_project_context,
        .suppress = options.no_context_files,
        .setting = user_settings.load_project_context or (options.trust_project and project_settings.load_project_context),
    };
    const report = context_files.probe(io, arena.allocator(), project) catch |err| {
        try writer.print("  context:  unavailable ({s})\n", .{@errorName(err)});
        return;
    };
    const loaded = if (opt_in.enabled()) context_files.load(io, arena.allocator(), arena.allocator(), project, opt_in) catch null else null;
    const loaded_count = if (loaded) |doc| doc.files.len else 0;
    try writer.print("  context:  {s}; {d} of {d} present, {d} loadable{s}\n", .{
        if (opt_in.enabled()) "project context opt-in enabled" else "disabled until --enable-project-context or settings loadProjectContext",
        report.present,
        context_files.file_names.len,
        loaded_count,
        if (report.capped) " (more than Zpi reads)" else "",
    });
}

fn searchReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options, warnings: *usize) !void {
    const path = options.environ.get("PATH") orelse "";
    const rg = try findExecutable(io, a, path, "rg");
    const fd = try findExecutable(io, a, path, "fd");
    const fdfind = if (fd) false else try findExecutable(io, a, path, "fdfind");
    try writer.print("  search:   rg {s}, fd {s}\n", .{
        if (rg) "available" else "not found",
        if (fd) "available" else if (fdfind) "available as fdfind" else "not found",
    });
    if (!rg or (!fd and !fdfind)) {
        try writer.writeAll("            hint: install ripgrep and fd; the grep/find tools report unavailable without them\n");
        warnings.* += 1;
    }
}

/// PATH lookup only. Doctor never executes a probed binary, so no local or
/// user-supplied program runs to produce this report.
fn findExecutable(io: std.Io, a: std.mem.Allocator, path_env: []const u8, name: []const u8) !bool {
    const exe_name = try std.fmt.allocPrint(a, "{s}{s}", .{ name, @import("builtin").target.exeFileExt() });
    defer a.free(exe_name);
    var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(a, &.{ dir, exe_name });
        defer a.free(candidate);
        const stat = std.Io.Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = true }) catch continue;
        if (stat.kind == .file or stat.kind == .sym_link) return true;
    }
    return false;
}

fn nodeReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options, warnings: *usize) !void {
    try writer.print("  node:     {s} (.mjs requires Node 20+, .mts requires Node 22.18+/24+)\n", .{if (try findExecutable(io, a, options.environ.get("PATH") orelse "", "node")) "available (not executed)" else "not found"});
    const sdk = options.pi_sdk orelse {
        try writer.writeAll("  pi sdk:   not configured; --pi-sdk enables TypeScript extensions\n");
        return;
    };
    const version = packageVersion(io, a, sdk) catch |err| {
        try writer.print("  pi sdk:   unavailable ({s})\n", .{@errorName(err)});
        warnings.* += 1;
        return;
    };
    if (version) |value| {
        try writer.print("  pi sdk:   @earendil-works/pi-ai {s} (metadata only)\n", .{value});
    } else {
        try writer.writeAll("  pi sdk:   unavailable (@earendil-works/pi-ai package manifest not found)\n");
        warnings.* += 1;
    }
}

/// Reads only nearby package.json metadata for `@earendil-works/pi-ai`. The
/// package is never imported, executed, or resolved over the network.
fn packageVersion(io: std.Io, a: std.mem.Allocator, sdk: []const u8) !?[]const u8 {
    if (sdk.len == 0 or std.mem.indexOfScalar(u8, sdk, 0) != null or !std.unicode.utf8ValidateSlice(sdk)) return error.InvalidPiSdkPath;
    for ([_][]const u8{
        "node_modules/@earendil-works/pi-ai/package.json",
        "../@earendil-works/pi-ai/package.json",
        "../pi-ai/package.json",
    }) |relative| {
        const path = try std.fs.path.join(a, &.{ sdk, relative });
        defer a.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NameTooLong, error.AccessDenied => continue,
            else => return err,
        };
        defer a.free(bytes);
        return try parsePackageVersion(a, bytes);
    }
    return null;
}

fn parsePackageVersion(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    // `a` is an invocation arena; the returned slice lives as long as it.
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return error.InvalidSdkManifest;
    if (parsed != .object) return error.InvalidSdkManifest;
    const name = parsed.object.get("name") orelse return error.InvalidSdkManifest;
    const version = parsed.object.get("version") orelse return error.InvalidSdkManifest;
    if (name != .string or version != .string) return error.InvalidSdkManifest;
    if (!std.mem.eql(u8, name.string, "@earendil-works/pi-ai")) return error.InvalidSdkManifest;
    const text = version.string;
    if (text.len == 0 or text.len > 32) return error.InvalidSdkManifest;
    for (text) |c| if (!std.ascii.isDigit(c) and c != '.' and c != '-' and c != '+') return error.InvalidSdkManifest;
    return text;
}

fn pluginsAndHooksReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const settings = settings_mod.load(arena.allocator(), io, options.host_cwd, options.environ) catch settings_mod.Settings{};
    try writer.print("  plugins:  {d} configured in user settings (manage via `zpi plugin list|add|remove|init`)\n", .{settings.plugins.len});
    const total_hooks = settings.hooks.pre_tool_use.len + settings.hooks.post_tool_use.len + settings.hooks.stop.len;
    try writer.print("  hooks:    {d} configured in user settings ({d} preToolUse, {d} postToolUse, {d} stop)\n", .{
        total_hooks,
        settings.hooks.pre_tool_use.len,
        settings.hooks.post_tool_use.len,
        settings.hooks.stop.len,
    });
}

fn subagentReport(io: std.Io, a: std.mem.Allocator, writer: *std.Io.Writer, options: Options) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const settings = settings_mod.load(arena.allocator(), io, options.host_cwd, options.environ) catch settings_mod.Settings{};
    const enabled = subagentInDefaultTools(settings.default_tools);
    const iso_label: []const u8 = if (settings.subagent_isolation) |iso| @tagName(iso) else "auto";
    if (enabled) {
        try writer.print("  subagent: enabled by default (isolation: {s}; disable with --tools -subagent; supports --subagent-isolation shared|worktree|auto)\n", .{iso_label});
    } else {
        try writer.print("  subagent: disabled via settings defaultTools (re-enable with --tools +subagent; isolation: {s})\n", .{iso_label});
    }
}

fn subagentInDefaultTools(default_tools: ?[]const []const u8) bool {
    const list = default_tools orelse return true;
    var has_plain = false;
    for (list) |entry| {
        if (entry.len > 0 and entry[0] != '+' and entry[0] != '-') {
            has_plain = true;
            break;
        }
    }
    var enabled = !(has_plain or list.len == 0);
    for (list) |name| {
        if (std.mem.eql(u8, name, "-subagent")) {
            enabled = false;
        } else if (std.mem.eql(u8, name, "subagent") or std.mem.eql(u8, name, "+subagent") or std.mem.eql(u8, name, "*")) {
            enabled = true;
        }
    }
    return enabled;
}

test "subagent default tools detection handles default-on and configured lists" {
    try std.testing.expect(subagentInDefaultTools(null));
    try std.testing.expect(!subagentInDefaultTools(&.{}));
    try std.testing.expect(!subagentInDefaultTools(&.{"-subagent"}));
    try std.testing.expect(!subagentInDefaultTools(&.{ "read", "bash" }));
    try std.testing.expect(subagentInDefaultTools(&.{ "read", "subagent" }));
    try std.testing.expect(subagentInDefaultTools(&.{"+subagent"}));
    try std.testing.expect(subagentInDefaultTools(&.{"*"}));
}

test "package version metadata accepts pinned pi-ai manifests only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("1.6.0", try parsePackageVersion(a, "{\"name\":\"@earendil-works/pi-ai\",\"version\":\"1.6.0\"}"));
    try std.testing.expectError(error.InvalidSdkManifest, parsePackageVersion(a, "{\"name\":\"other\",\"version\":\"1.6.0\"}"));
    try std.testing.expectError(error.InvalidSdkManifest, parsePackageVersion(a, "{\"name\":\"@earendil-works/pi-ai\",\"version\":\"$TOKEN\"}"));
    try std.testing.expectError(error.InvalidSdkManifest, parsePackageVersion(a, "not json"));
}

test "project path boundary excludes neighboring directories" {
    try std.testing.expect(isWithin("/work/project/.agents/skills/x/SKILL.md", "/work/project"));
    try std.testing.expect(!isWithin("/work/project-copy/.agents/skills/x/SKILL.md", "/work/project"));
}

test "endpoint shape never includes host or path" {
    try std.testing.expectEqualStrings("https scheme", endpointShape("https://secret.example/v1/chat"));
    try std.testing.expectEqualStrings("http scheme", endpointShape("http://127.0.0.1:1234/v1"));
    try std.testing.expectEqualStrings("custom scheme", endpointShape("unix:/run/socket"));
}
