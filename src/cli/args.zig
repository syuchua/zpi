const std = @import("std");
const zpi = @import("zpi");
const tool_selection = @import("tool_selection");

pub const OutputMode = enum { auto, interactive, print, json, rpc, acp };
pub const Mode = enum { tui, print, json };
pub const McpServer = struct {
    name: []const u8,
    transport: zpi.mcp.TransportKind = .stdio,
    argv: []const [:0]const u8 = &.{},
    url: []const u8 = "",
};

pub const SubagentIsolation = enum { shared, worktree, auto };
pub const Subcommand = enum { init, auth, models, mcp, plugin, web, sessions, completion, update };

pub const Options = struct {
    mode: OutputMode = .auto,
    prompt: std.ArrayList([]const u8) = .empty,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    thinking: ?zpi.model.ThinkingLevel = null,
    show_thinking: bool = false,
    endpoint: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    models_file: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    extensions: std.ArrayList([]const u8) = .empty,
    native_plugins: std.ArrayList([]const u8) = .empty,
    plugin_manifests: std.ArrayList([]const u8) = .empty,
    mcp_servers: std.ArrayList(McpServer) = .empty,
    pi_sdk: ?[]const u8 = null,
    extension_host: ?[]const u8 = null,
    include_files: std.ArrayList([]const u8) = .empty,
    image_files: std.ArrayList([]const u8) = .empty,
    tools: ?[]const u8 = null,
    exclude_tools: ?[]const u8 = null,
    no_builtin_tools: bool = false,
    no_session: bool = false,
    session: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    continue_session: bool = false,
    branch: ?[]const u8 = null,
    system_prompt: ?[]const u8 = null,
    append_system_prompt: std.ArrayList([]const u8) = .empty,
    skills: std.ArrayList([]const u8) = .empty,
    no_skills: bool = false,
    trust_project: bool = false,
    trust_project_skills: bool = false,
    prompt_templates: std.ArrayList([]const u8) = .empty,
    no_prompt_templates: bool = false,
    trust_project_prompts: bool = false,
    trust_project_mcp: bool = false,
    no_mcp_config: bool = false,
    no_plugins: bool = false,
    no_proxy: bool = false,
    no_tools: bool = false,
    allow_loopback_web_fetch: bool = false,
    security_mode: ?zpi.security.Mode = null,
    audit_log: ?[]const u8 = null,
    allow_capabilities: std.ArrayList(zpi.security.Capability) = .empty,
    request_capabilities: std.ArrayList(zpi.security.Capability) = .empty,
    session_capabilities: std.ArrayList(zpi.security.Capability) = .empty,
    security_policy_file: ?[]const u8 = null,
    sandbox_mode: ?zpi.sandbox.Mode = null,
    sandbox_network: ?zpi.sandbox.Network = null,
    sandbox_backend: zpi.sandbox.Backend = .auto,
    shell: ?@import("platform").shell.Preference = null,
    require_sandbox: bool = false,
    env_isolation: ?zpi.sandbox.EnvIsolation = null,
    env_allow: std.ArrayList([]const u8) = .empty,
    subagent_isolation: ?SubagentIsolation = null,
    unattended: bool = false,
    full_access: bool = false,
    max_turns: ?usize = null,
    output_schema: ?[]const u8 = null,
    context_files: bool = false,
    no_context_files: bool = false,
    doctor_subcommand: bool = false,
    doctor_strict: bool = false,
    subcommand: ?Subcommand = null,
    subcommand_args: []const [:0]const u8 = &.{},
    verbose: bool = false,
    fullscreen: bool = true,
    print_version: bool = false,
    print_help: bool = false,
};
pub const ParseError = error{ UnknownOption, MissingValue, InvalidMode, ConflictingMode, EmptyPrompt, ConflictingSessionOptions };

pub fn parse(allocator: std.mem.Allocator, args: []const [:0]const u8, stdin_is_tty: bool, stdout_is_tty: bool) !Options {
    var result: Options = .{};
    if (args.len > 0 and std.mem.eql(u8, args[0], "doctor")) {
        result.doctor_subcommand = true;
        // Doctor accepts the same read-only resource trust flags as normal
        // invocation; parse these rather than silently discarding them.
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--trust-project")) {
                result.trust_project = true;
                result.trust_project_skills = true;
                result.trust_project_prompts = true;
                result.trust_project_mcp = true;
            } else if (std.mem.eql(u8, arg, "--trust-project-skills")) {
                result.trust_project_skills = true;
            } else if (std.mem.eql(u8, arg, "--trust-project-prompts")) {
                result.trust_project_prompts = true;
            } else if (std.mem.eql(u8, arg, "--trust-project-mcp")) {
                result.trust_project_mcp = true;
            } else if (std.mem.eql(u8, arg, "--enable-project-context")) {
                result.context_files = true;
            } else if (std.mem.eql(u8, arg, "--no-context-files")) {
                result.no_context_files = true;
            } else if (std.mem.eql(u8, arg, "--no-skills")) {
                result.no_skills = true;
            } else if (std.mem.eql(u8, arg, "--no-prompt-templates")) {
                result.no_prompt_templates = true;
            } else if (std.mem.eql(u8, arg, "--strict")) {
                result.doctor_strict = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                result.print_help = true;
            } else return error.UnknownOption;
        }
        return result;
    }
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "init")) {
            result.subcommand = .init;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "auth")) {
            result.subcommand = .auth;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "models")) {
            result.subcommand = .models;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "mcp")) {
            result.subcommand = .mcp;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "plugin")) {
            result.subcommand = .plugin;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "web")) {
            result.subcommand = .web;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "sessions")) {
            result.subcommand = .sessions;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "completion")) {
            result.subcommand = .completion;
            result.subcommand_args = args[1..];
            return result;
        }
        if (std.mem.eql(u8, args[0], "update")) {
            result.subcommand = .update;
            result.subcommand_args = args[1..];
            return result;
        }
    }
    errdefer result.prompt.deinit(allocator);
    errdefer result.extensions.deinit(allocator);
    errdefer result.native_plugins.deinit(allocator);
    errdefer result.plugin_manifests.deinit(allocator);
    errdefer result.include_files.deinit(allocator);
    errdefer result.image_files.deinit(allocator);
    errdefer result.append_system_prompt.deinit(allocator);
    errdefer result.skills.deinit(allocator);
    errdefer result.prompt_templates.deinit(allocator);
    errdefer result.mcp_servers.deinit(allocator);
    errdefer result.allow_capabilities.deinit(allocator);
    errdefer result.request_capabilities.deinit(allocator);
    errdefer result.session_capabilities.deinit(allocator);
    errdefer result.env_allow.deinit(allocator);
    var selected_mode: ?OutputMode = null;
    var positional_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional_only and std.mem.eql(u8, arg, "--mcp-stdio")) {
            const name = try takeValue(args, &i);
            if (name.len == 0 or name.len > 64) return error.InvalidMcpServerName;
            for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return error.InvalidMcpServerName;
            if (!std.mem.eql(u8, try takeValue(args, &i), "--")) return error.MissingMcpCommandSeparator;
            if (result.mcp_servers.items.len >= 16) return error.TooManyMcpServers;
            for (result.mcp_servers.items) |prior| if (sameMcpNamespace(prior.name, name)) return error.DuplicateMcpServerName;
            const start = i + 1;
            var end = start;
            // Only a new server marker ends child argv. Put Zpi options and prompts first.
            while (end < args.len and !std.mem.eql(u8, args[end], "--mcp-stdio")) : (end += 1) {}
            const command = args[start..end];
            if (command.len == 0 or command.len > 128 or command[0].len == 0) return error.InvalidMcpCommand;
            for (command) |value| if (value.len > 16 * 1024 or std.mem.indexOfScalar(u8, value, 0) != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidMcpCommand;
            try result.mcp_servers.append(allocator, .{ .name = name, .transport = .stdio, .argv = command });
            if (end == args.len) break;
            i = end - 1;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--mcp-http") or std.mem.startsWith(u8, arg, "--mcp-http=") or
            std.mem.eql(u8, arg, "--mcp-sse") or std.mem.startsWith(u8, arg, "--mcp-sse=")))
        {
            const is_sse = std.mem.startsWith(u8, arg, "--mcp-sse");
            const prefix = if (is_sse) "--mcp-sse=" else "--mcp-http=";
            const spec = if (std.mem.eql(u8, arg, "--mcp-http") or std.mem.eql(u8, arg, "--mcp-sse"))
                try takeValue(args, &i)
            else
                arg[prefix.len..];
            const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidMcpConfig;
            const name = spec[0..eq];
            const url = spec[eq + 1 ..];
            if (name.len == 0 or name.len > 64) return error.InvalidMcpServerName;
            for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return error.InvalidMcpServerName;
            if (url.len == 0 or url.len > 4096 or (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://"))) {
                return error.InvalidMcpConfig;
            }
            if (result.mcp_servers.items.len >= 16) return error.TooManyMcpServers;
            for (result.mcp_servers.items) |prior| if (sameMcpNamespace(prior.name, name)) return error.DuplicateMcpServerName;
            try result.mcp_servers.append(allocator, .{
                .name = name,
                .transport = if (is_sse) .sse else .http,
                .url = url,
            });
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "@") and arg.len > 1) {
            try result.include_files.append(allocator, arg[1..]);
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--verbose")) {
            result.verbose = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--show-thinking")) {
            result.show_thinking = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) {
            result.print_help = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v"))) {
            result.print_version = true;
            continue;
        }

        if (!positional_only and (std.mem.eql(u8, arg, "--image") or std.mem.startsWith(u8, arg, "--image="))) {
            const value = if (std.mem.eql(u8, arg, "--image")) try takeValue(args, &i) else arg[8..];
            if (value.len == 0) return error.EmptyImagePath;
            if (result.image_files.items.len >= 16) return error.TooManyImages;
            try result.image_files.append(allocator, value);
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--no-proxy")) {
            result.no_proxy = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--allow-loopback-web-fetch")) {
            result.allow_loopback_web_fetch = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--security") or std.mem.startsWith(u8, arg, "--security="))) {
            const value = if (std.mem.eql(u8, arg, "--security")) try takeValue(args, &i) else arg[11..];
            if (std.mem.eql(u8, value, "secure")) result.security_mode = .secure else if (std.mem.eql(u8, value, "compatibility")) result.security_mode = .compatibility else return error.InvalidSecurityMode;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--allow-capability") or std.mem.startsWith(u8, arg, "--allow-capability="))) {
            const value = if (std.mem.eql(u8, arg, "--allow-capability")) try takeValue(args, &i) else arg[19..];
            const capability = zpi.security.Capability.parse(value) orelse return error.InvalidCapability;
            try result.allow_capabilities.append(allocator, capability);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--security-policy") or std.mem.startsWith(u8, arg, "--security-policy="))) {
            const value = if (std.mem.eql(u8, arg, "--security-policy")) try takeValue(args, &i) else arg[17..];
            if (value.len == 0) return error.InvalidSecurityPolicy;
            result.security_policy_file = value;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--allow-capability-once") or std.mem.startsWith(u8, arg, "--allow-capability-once="))) {
            const prefix = "--allow-capability-once=";
            const value = if (std.mem.eql(u8, arg, "--allow-capability-once")) try takeValue(args, &i) else arg[prefix.len..];
            const capability = zpi.security.Capability.parse(value) orelse return error.InvalidCapability;
            try result.request_capabilities.append(allocator, capability);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--allow-capability-session") or std.mem.startsWith(u8, arg, "--allow-capability-session="))) {
            const prefix = "--allow-capability-session=";
            const value = if (std.mem.eql(u8, arg, "--allow-capability-session")) try takeValue(args, &i) else arg[prefix.len..];
            const capability = zpi.security.Capability.parse(value) orelse return error.InvalidCapability;
            try result.session_capabilities.append(allocator, capability);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--audit-log") or std.mem.startsWith(u8, arg, "--audit-log="))) {
            const value = if (std.mem.eql(u8, arg, "--audit-log")) try takeValue(args, &i) else arg[12..];
            if (value.len == 0) return error.InvalidAuditPath;
            result.audit_log = value;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--sandbox") or std.mem.startsWith(u8, arg, "--sandbox="))) {
            const value = if (std.mem.eql(u8, arg, "--sandbox")) try takeValue(args, &i) else arg[10..];
            result.sandbox_mode = zpi.sandbox.Mode.parse(value) orelse return error.InvalidSandboxMode;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--full-access")) {
            result.full_access = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--require-sandbox")) {
            result.require_sandbox = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--sandbox-network") or std.mem.startsWith(u8, arg, "--sandbox-network="))) {
            const prefix = "--sandbox-network=";
            const value = if (std.mem.eql(u8, arg, "--sandbox-network")) try takeValue(args, &i) else arg[prefix.len..];
            result.sandbox_network = zpi.sandbox.Network.parse(value) orelse return error.InvalidSandboxNetwork;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--sandbox-backend") or std.mem.startsWith(u8, arg, "--sandbox-backend="))) {
            const prefix = "--sandbox-backend=";
            const value = if (std.mem.eql(u8, arg, "--sandbox-backend")) try takeValue(args, &i) else arg[prefix.len..];
            result.sandbox_backend = zpi.sandbox.Backend.parse(value) orelse return error.InvalidSandboxBackend;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--shell") or std.mem.startsWith(u8, arg, "--shell="))) {
            const prefix = "--shell=";
            const value = if (std.mem.eql(u8, arg, "--shell")) try takeValue(args, &i) else arg[prefix.len..];
            result.shell = @import("platform").shell.Preference.parse(value) orelse return error.InvalidShell;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--env-isolation") or std.mem.startsWith(u8, arg, "--env-isolation="))) {
            const prefix = "--env-isolation=";
            const value = if (std.mem.eql(u8, arg, "--env-isolation")) try takeValue(args, &i) else arg[prefix.len..];
            result.env_isolation = zpi.sandbox.EnvIsolation.parse(value) orelse return error.InvalidEnvIsolation;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--env-allow") or std.mem.startsWith(u8, arg, "--env-allow="))) {
            const prefix = "--env-allow=";
            const value = if (std.mem.eql(u8, arg, "--env-allow")) try takeValue(args, &i) else arg[prefix.len..];
            if (!zpi.sandbox.validateEnvVarName(value)) return error.InvalidEnvAllowlist;
            if (result.env_allow.items.len >= 64) return error.TooManyEnvAllowEntries;
            try result.env_allow.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--subagent-isolation") or std.mem.startsWith(u8, arg, "--subagent-isolation="))) {
            const prefix = "--subagent-isolation=";
            const value = if (std.mem.eql(u8, arg, "--subagent-isolation")) try takeValue(args, &i) else arg[prefix.len..];
            if (std.mem.eql(u8, value, "shared")) {
                result.subagent_isolation = .shared;
            } else if (std.mem.eql(u8, value, "worktree")) {
                result.subagent_isolation = .worktree;
            } else if (std.mem.eql(u8, value, "auto")) {
                result.subagent_isolation = .auto;
            } else return error.InvalidSubagentIsolation;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--unattended")) {
            result.unattended = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--max-turns") or std.mem.startsWith(u8, arg, "--max-turns="))) {
            const prefix = "--max-turns=";
            const value = if (std.mem.eql(u8, arg, "--max-turns")) try takeValue(args, &i) else arg[prefix.len..];
            const limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidMaxTurns;
            if (limit == 0 or limit > 10_000) return error.InvalidMaxTurns;
            result.max_turns = limit;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--enable-project-context")) {
            result.context_files = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--no-context-files")) {
            result.no_context_files = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--no-tools") or std.mem.eql(u8, arg, "-nt"))) {
            result.no_tools = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--no-builtin-tools") or std.mem.eql(u8, arg, "-nbt"))) {
            result.no_builtin_tools = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--tools") or std.mem.eql(u8, arg, "-t"))) {
            result.tools = try takeValue(args, &i);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--exclude-tools") or std.mem.eql(u8, arg, "-xt"))) {
            result.exclude_tools = try takeValue(args, &i);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c"))) {
            result.continue_session = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--no-session"))) {
            result.no_session = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--no-skills")) {
            result.no_skills = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--trust-project")) {
            result.trust_project = true;
            result.trust_project_skills = true;
            result.trust_project_prompts = true;
            result.trust_project_mcp = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--trust-project-skills")) {
            result.trust_project_skills = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--skill") or std.mem.eql(u8, arg, "--skills") or std.mem.eql(u8, arg, "-s") or
            std.mem.startsWith(u8, arg, "--skill=") or std.mem.startsWith(u8, arg, "--skills=")))
        {
            const value = if (std.mem.indexOfScalar(u8, arg, '=')) |offset| arg[offset + 1 ..] else try takeValue(args, &i);
            if (value.len == 0) return error.EmptySkillPath;
            try result.skills.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--no-prompt-templates") or std.mem.eql(u8, arg, "-np"))) {
            result.no_prompt_templates = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--trust-project-prompts")) {
            result.trust_project_prompts = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--trust-project-mcp")) {
            result.trust_project_mcp = true;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--no-mcp-config")) {
            result.no_mcp_config = true;
            continue;
        }
        const template_prefix = "--prompt-template=";
        if (!positional_only and (std.mem.eql(u8, arg, "--prompt-template") or std.mem.startsWith(u8, arg, template_prefix))) {
            const value = if (std.mem.startsWith(u8, arg, template_prefix)) arg[template_prefix.len..] else try takeValue(args, &i);
            if (value.len == 0) return error.EmptyPromptTemplatePath;
            if (result.prompt_templates.items.len >= 64) return error.TooManyPromptTemplatePaths;
            try result.prompt_templates.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--append-system-prompt") or std.mem.startsWith(u8, arg, "--append-system-prompt="))) {
            const value = if (std.mem.eql(u8, arg, "--append-system-prompt")) try takeValue(args, &i) else arg[23..];
            try result.append_system_prompt.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--branch") or std.mem.startsWith(u8, arg, "--branch="))) {
            result.branch = if (std.mem.eql(u8, arg, "--branch")) try takeValue(args, &i) else arg[9..];
            if (result.branch.?.len == 0) return error.InvalidBranchEntry;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print"))) {
            if (selected_mode) |mode| if (mode != .print and mode != .auto) return error.ConflictingMode;
            selected_mode = .print;
            if (i + 1 < args.len) {
                const next = args[i + 1];
                const prompt_value = !std.mem.startsWith(u8, next, "@") and (!std.mem.startsWith(u8, next, "-") or std.mem.startsWith(u8, next, "---"));
                if (prompt_value) {
                    try result.prompt.append(allocator, next);
                    i += 1;
                }
            }
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--mode") or std.mem.startsWith(u8, arg, "--mode="))) {
            const value = if (std.mem.eql(u8, arg, "--mode")) try takeValue(args, &i) else arg[7..];
            const mode: OutputMode = if (std.mem.eql(u8, value, "text")) .auto else if (std.mem.eql(u8, value, "json")) .json else if (std.mem.eql(u8, value, "print")) .print else if (std.mem.eql(u8, value, "rpc")) .rpc else if (std.mem.eql(u8, value, "acp")) .acp else return error.InvalidMode;
            if (selected_mode) |prior| {
                if (prior == .print and mode == .auto) continue;
                if (prior != mode and !(prior == .auto and mode == .print)) return error.ConflictingMode;
            }
            selected_mode = mode;
            continue;
        }
        if (!positional_only and std.mem.eql(u8, arg, "--no-plugins")) {
            result.no_plugins = true;
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--plugin") or std.mem.startsWith(u8, arg, "--plugin="))) {
            const value = if (std.mem.startsWith(u8, arg, "--plugin=")) arg[9..] else try takeValue(args, &i);
            if (value.len == 0) return error.EmptyPluginManifestPath;
            try result.plugin_manifests.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--extension") or std.mem.startsWith(u8, arg, "--extension="))) {
            const value = if (std.mem.startsWith(u8, arg, "--extension=")) arg[12..] else try takeValue(args, &i);
            if (value.len == 0) return error.EmptyExtensionPath;
            try result.extensions.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--native-plugin") or std.mem.startsWith(u8, arg, "--native-plugin="))) {
            const value = if (std.mem.startsWith(u8, arg, "--native-plugin=")) arg[16..] else try takeValue(args, &i);
            if (value.len == 0) return error.EmptyPluginPath;
            try result.native_plugins.append(allocator, value);
            continue;
        }
        if (!positional_only and (std.mem.eql(u8, arg, "--tui-mode") or std.mem.startsWith(u8, arg, "--tui-mode="))) {
            const value = if (std.mem.eql(u8, arg, "--tui-mode")) try takeValue(args, &i) else arg[11..];
            if (std.mem.eql(u8, value, "fullscreen")) {
                result.fullscreen = true;
            } else if (std.mem.eql(u8, value, "regular")) {
                result.fullscreen = false;
            } else return error.InvalidTuiMode;
            continue;
        }
        if (!positional_only and std.mem.startsWith(u8, arg, "--")) {
            const equals = std.mem.indexOfScalar(u8, arg, '=');
            const name = if (equals) |offset| arg[2..offset] else arg[2..];
            const option = std.meta.stringToEnum(ValueOption, name) orelse return error.UnknownOption;
            const value = if (equals) |offset| arg[offset + 1 ..] else try takeValue(args, &i);
            switch (option) {
                .@"session-dir" => result.session_dir = value,
                .@"system-prompt" => result.system_prompt = value,
                .tools => result.tools = value,
                .@"exclude-tools" => result.exclude_tools = value,
                .provider => result.provider = value,
                .model => result.model = value,
                .thinking => result.thinking = zpi.model.ThinkingLevel.parse(value) orelse return error.InvalidThinkingLevel,
                .endpoint => result.endpoint = value,
                .@"api-key" => result.api_key = value,
                .@"models-file" => result.models_file = value,
                .cwd => result.cwd = value,
                .session => result.session = value,
                .@"pi-sdk" => result.pi_sdk = value,
                .@"extension-host" => result.extension_host = value,
                .@"output-schema" => {
                    if (value.len == 0) return error.InvalidOutputSchema;
                    result.output_schema = value;
                },
            }
            continue;
        }
        if (!positional_only and std.mem.startsWith(u8, arg, "-") and arg.len > 1) return error.UnknownOption;
        try result.prompt.append(allocator, arg);
    }
    if (result.print_help or result.print_version) return result;
    if (result.full_access) {
        if (result.unattended) return error.UnattendedRequiresSecureMode;
        if (result.require_sandbox) return error.SandboxRequired;
        if ((result.security_mode orelse .compatibility) != .compatibility or
            (result.sandbox_mode orelse .off) != .off or
            (result.env_isolation orelse .inherit) != .inherit) return error.ConflictingFullAccessOptions;
        result.security_mode = .compatibility;
        result.sandbox_mode = .off;
        result.env_isolation = .inherit;
    }
    result.mode = selected_mode orelse .auto;
    if (result.mode == .auto) result.mode = if (stdin_is_tty and stdout_is_tty) .interactive else .print;
    if (result.no_session and result.session != null) return error.ConflictingSessionOptions;
    if (result.continue_session and (result.session != null or result.no_session)) return error.ConflictingSessionOptions;
    if (result.session_dir) |path| {
        if (path.len == 0) return error.InvalidSessionDirectory;
        if (std.mem.startsWith(u8, path, "file://")) return error.UnsupportedSessionDirectoryUrl;
        if (!std.unicode.utf8ValidateSlice(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidSessionDirectory;
    }
    if (result.branch != null and (result.session == null or result.no_session)) return error.BranchRequiresSession;
    if (result.plugin_manifests.items.len > 0 and (result.mode == .acp or result.unattended)) return error.PluginUnsupportedMode;
    if (result.plugin_manifests.items.len > 0 and (result.extensions.items.len > 0 or result.native_plugins.items.len > 0)) return error.PluginModeConflict;
    if (result.extensions.items.len > 0 and result.pi_sdk == null) return error.MissingPiSdk;
    if (result.extensions.items.len == 0 and (result.pi_sdk != null or result.extension_host != null)) return error.MissingExtensionPath;
    if (result.extensions.items.len > 64) return error.TooManyExtensions;
    if (result.native_plugins.items.len > 64) return error.TooManyNativePlugins;
    if (result.include_files.items.len > 64) return error.TooManyInputFiles;
    if (result.append_system_prompt.items.len > 64) return error.TooManyPromptAdditions;
    if (result.skills.items.len > 64) return error.TooManySkills;
    try tool_selection.validate(.{ .tools = result.tools, .no_tools = result.no_tools, .no_builtin_tools = result.no_builtin_tools });
    if (result.image_files.items.len > zpi.model.Image.max_message_images) return error.TooManyImages;
    if (result.mode == .rpc and (result.prompt.items.len != 0 or result.include_files.items.len != 0 or result.image_files.items.len != 0)) return error.RpcPromptArguments;
    if (result.mode == .acp and (result.prompt.items.len != 0 or result.include_files.items.len != 0 or result.image_files.items.len != 0)) return error.AcpPromptArguments;
    // Redirected stdin may supply the entire prompt. Validate emptiness after
    // reading it, before configuration, sessions, or executable resources load.
    if (result.prompt.items.len == 0 and result.include_files.items.len == 0 and result.image_files.items.len == 0 and result.mode != .interactive and result.mode != .rpc and result.mode != .acp and stdin_is_tty) return error.EmptyPrompt;
    return result;
}
const ValueOption = enum {
    @"session-dir",
    @"system-prompt",
    tools,
    @"exclude-tools",
    provider,
    model,
    thinking,
    endpoint,
    @"api-key",
    @"models-file",
    cwd,
    session,
    @"pi-sdk",
    @"extension-host",
    @"output-schema",
};

fn sameMcpNamespace(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| {
        const normalized_a = if (a == '-') '_' else std.ascii.toLower(a);
        const normalized_b = if (b == '-') '_' else std.ascii.toLower(b);
        if (normalized_a != normalized_b) return false;
    }
    return true;
}

fn takeValue(args: []const [:0]const u8, index: *usize) ParseError![]const u8 {
    if (index.* + 1 >= args.len) return error.MissingValue;
    index.* += 1;
    return args[index.*];
}

test "doctor parses explicit resource trust flags and rejects unsupported arguments" {
    const a = std.testing.allocator;
    const options = try parse(a, &.{ "doctor", "--trust-project" }, false, false);
    try std.testing.expect(options.doctor_subcommand and options.trust_project);
    try std.testing.expect(options.trust_project_skills and options.trust_project_prompts and options.trust_project_mcp);
    try std.testing.expectError(error.UnknownOption, parse(a, &.{ "doctor", "--typo" }, false, false));
}

test "unified project trust enables explicit project resource opt-ins" {
    const a = std.testing.allocator;
    var options = try parse(a, &.{ "--trust-project", "prompt" }, false, false);
    defer options.prompt.deinit(a);
    try std.testing.expect(options.trust_project);
    try std.testing.expect(options.trust_project_skills);
    try std.testing.expect(options.trust_project_prompts);
    try std.testing.expect(options.trust_project_mcp);
    try std.testing.expect(!options.context_files);
}

test "security options are explicit and reject unknown capability ids" {
    const a = std.testing.allocator;
    var options = try parse(a, &.{
        "--security",                                 "secure",
        "--audit-log",                                "audit.jsonl",
        "--security-policy",                          "policy.json",
        "--allow-capability",                         "filesystem.write",
        "--allow-capability-once",                    "process.exec",
        "--allow-capability-session=clipboard.write", "prompt",
    }, false, false);
    defer options.prompt.deinit(a);
    defer options.allow_capabilities.deinit(a);
    defer options.request_capabilities.deinit(a);
    defer options.session_capabilities.deinit(a);
    try std.testing.expectEqual(@as(?zpi.security.Mode, .secure), options.security_mode);
    try std.testing.expectEqualStrings("audit.jsonl", options.audit_log.?);
    try std.testing.expectEqualStrings("policy.json", options.security_policy_file.?);
    try std.testing.expectEqual(@as(usize, 1), options.allow_capabilities.items.len);
    try std.testing.expectEqual(@as(usize, 1), options.request_capabilities.items.len);
    try std.testing.expectEqual(@as(usize, 1), options.session_capabilities.items.len);
    try std.testing.expectError(error.InvalidCapability, parse(a, &.{"--allow-capability-once=unknown"}, false, false));
    const doctor = try parse(a, &.{"doctor"}, false, false);
    try std.testing.expect(doctor.doctor_subcommand);
    var prompt = try parse(a, &.{ "-p", "doctor" }, false, false);
    defer prompt.prompt.deinit(a);
    try std.testing.expect(!prompt.doctor_subcommand);
    try std.testing.expectEqualStrings("doctor", prompt.prompt.items[0]);
}

test "prompt template flags keep explicit paths with default discovery disabled" {
    const a = std.testing.allocator;
    var options = try parse(a, &.{ "-np", "--trust-project-prompts", "--prompt-template=a.md", "--prompt-template", "templates", "/review" }, false, false);
    defer options.prompt.deinit(a);
    defer options.prompt_templates.deinit(a);
    try std.testing.expect(options.no_prompt_templates and options.trust_project_prompts);
    try std.testing.expectEqual(@as(usize, 2), options.prompt_templates.items.len);
    try std.testing.expectEqualStrings("a.md", options.prompt_templates.items[0]);
    try std.testing.expectEqualStrings("templates", options.prompt_templates.items[1]);
    try std.testing.expectError(error.EmptyPromptTemplatePath, parse(a, &.{"--prompt-template="}, false, false));
}

test "CLI parses bounded repeatable image attachments" {
    const a = std.testing.allocator;
    var options = try parse(a, &.{ "-p", "inspect", "--image", "first.png", "--image=second.webp" }, false, false);
    defer options.prompt.deinit(a);
    defer options.image_files.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), options.prompt.items.len);
    try std.testing.expectEqual(@as(usize, 2), options.image_files.items.len);
    try std.testing.expectEqualStrings("first.png", options.image_files.items[0]);
    try std.testing.expectEqualStrings("second.webp", options.image_files.items[1]);
    try std.testing.expectError(error.EmptyImagePath, parse(a, &.{"--image="}, false, false));
    try std.testing.expectError(error.TooManyImages, parse(a, &.{ "--image", "1", "--image", "2", "--image", "3", "--image", "4", "--image", "5", "--image", "6", "--image", "7", "--image", "8", "--image", "9" }, false, false));
}

test "CLI parses modes, overrides, positionals and conflicts" {
    const a = [_][:0]const u8{ "-p", "--model", "MiniCPM5-2B", "--", "-strange" };
    var parsed = try parse(std.testing.allocator, &a, false, false);
    defer parsed.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(OutputMode.print, parsed.mode);
    try std.testing.expectEqualStrings("MiniCPM5-2B", parsed.model.?);
    var print_prompt = try parse(std.testing.allocator, &.{ "-p", "hello", "world" }, false, false);
    defer print_prompt.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), print_prompt.prompt.items.len);
    try std.testing.expectEqualStrings("hello", print_prompt.prompt.items[0]);
    try std.testing.expectEqualStrings("world", print_prompt.prompt.items[1]);
    var dash_print_prompt = try parse(std.testing.allocator, &.{ "-p", "--", "-hello" }, false, false);
    defer dash_print_prompt.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), dash_print_prompt.prompt.items.len);
    try std.testing.expectEqualStrings("-hello", dash_print_prompt.prompt.items[0]);
    try std.testing.expectEqualStrings("-strange", parsed.prompt.items[0]);
    var file_args = try parse(std.testing.allocator, &.{ "@first.txt", "hello", "--", "@second.txt", "@literal" }, false, false);
    defer file_args.prompt.deinit(std.testing.allocator);
    defer file_args.include_files.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), file_args.include_files.items.len);
    try std.testing.expectEqualStrings("first.txt", file_args.include_files.items[0]);
    try std.testing.expectEqualStrings("second.txt", file_args.include_files.items[1]);
    try std.testing.expectEqualStrings("literal", file_args.include_files.items[2]);
    try std.testing.expectEqualStrings("hello", file_args.prompt.items[0]);
    const b = [_][:0]const u8{ "--mode=json", "hi" };
    var json_mode = try parse(std.testing.allocator, &b, false, false);
    defer json_mode.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(OutputMode.json, json_mode.mode);
    const rpc_mode = try parse(std.testing.allocator, &.{ "--mode", "rpc" }, false, false);
    try std.testing.expectEqual(OutputMode.rpc, rpc_mode.mode);
    try std.testing.expectError(error.RpcPromptArguments, parse(std.testing.allocator, &.{ "--mode=rpc", "hello" }, false, false));
    try std.testing.expectError(error.RpcPromptArguments, parse(std.testing.allocator, &.{ "--mode=rpc", "@input.txt" }, false, false));
    try std.testing.expectError(error.ConflictingMode, parse(std.testing.allocator, &.{ "--mode=rpc", "-p" }, false, false));
    var text_auto = try parse(std.testing.allocator, &.{"--mode=text"}, false, false);
    defer text_auto.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(OutputMode.print, text_auto.mode);
    var text_tty = try parse(std.testing.allocator, &.{ "--mode", "text", "hello" }, true, true);
    defer text_tty.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(OutputMode.interactive, text_tty.mode);
    try std.testing.expect(text_tty.fullscreen);
    const regular = try parse(std.testing.allocator, &.{ "--tui-mode", "regular" }, true, true);
    try std.testing.expect(!regular.fullscreen);
    var fullscreen = try parse(std.testing.allocator, &.{"--tui-mode=fullscreen"}, true, true);
    try std.testing.expect(fullscreen.fullscreen);
    fullscreen.prompt.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidTuiMode, parse(std.testing.allocator, &.{ "--tui-mode", "unknown" }, true, true));
    try std.testing.expectError(error.EmptyPrompt, parse(std.testing.allocator, &.{"-p"}, true, true));
    var selected_tools = try parse(std.testing.allocator, &.{ "-nbt", "--tools=read,echo_*", "-xt", "write", "hi" }, false, false);
    defer selected_tools.prompt.deinit(std.testing.allocator);
    try std.testing.expect(selected_tools.no_builtin_tools);
    try std.testing.expectEqualStrings("read,echo_*", selected_tools.tools.?);
    try std.testing.expectEqualStrings("write", selected_tools.exclude_tools.?);
    var prompt_options = try parse(std.testing.allocator, &.{ "--system-prompt", "custom", "--append-system-prompt=file.md", "--append-system-prompt", "extra", "hello" }, false, false);
    defer prompt_options.prompt.deinit(std.testing.allocator);
    defer prompt_options.append_system_prompt.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("custom", prompt_options.system_prompt.?);
    try std.testing.expectEqualStrings("file.md", prompt_options.append_system_prompt.items[0]);
    try std.testing.expectEqualStrings("extra", prompt_options.append_system_prompt.items[1]);
    try std.testing.expectError(error.MixedToolSelection, parse(std.testing.allocator, &.{ "--tools", "read,+write", "hi" }, false, false));
    try std.testing.expectError(error.InvalidToolModifier, parse(std.testing.allocator, &.{ "--tools", "+r*", "hi" }, false, false));
    var continued = try parse(std.testing.allocator, &.{ "-c", "hello" }, false, false);
    defer continued.prompt.deinit(std.testing.allocator);
    try std.testing.expect(continued.continue_session);
    var custom_directory = try parse(std.testing.allocator, &.{ "--session-dir=logs", "-c", "hello" }, false, false);
    defer custom_directory.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("logs", custom_directory.session_dir.?);
    try std.testing.expectError(error.InvalidSessionDirectory, parse(std.testing.allocator, &.{ "--session-dir=", "hello" }, false, false));
    try std.testing.expectError(error.ConflictingSessionOptions, parse(std.testing.allocator, &.{ "-c", "--no-session", "hello" }, false, false));
    try std.testing.expectError(error.ConflictingSessionOptions, parse(std.testing.allocator, &.{ "--continue", "--session", "s.jsonl", "hello" }, false, false));
    var branched = try parse(std.testing.allocator, &.{ "--session", "tree.jsonl", "--branch=0001", "hello" }, false, false);
    defer branched.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("0001", branched.branch.?);
    try std.testing.expectError(error.BranchRequiresSession, parse(std.testing.allocator, &.{ "--branch", "0001", "hello" }, false, false));
    try std.testing.expectError(error.InvalidBranchEntry, parse(std.testing.allocator, &.{ "--session", "tree.jsonl", "--branch=", "hello" }, false, false));
    const c = [_][:0]const u8{ "--mode", "bad", "hi" };
    try std.testing.expectError(error.InvalidMode, parse(std.testing.allocator, &c, false, false));
    const d = [_][:0]const u8{ "-p", "--mode=json", "hi" };
    try std.testing.expectError(error.ConflictingMode, parse(std.testing.allocator, &d, false, false));
    var skills = try parse(std.testing.allocator, &.{ "--skill=./skills/one", "-s", "./skills/two/SKILL.md", "--skills", "three", "--skills=four", "--no-skills", "--trust-project-skills", "hi" }, false, false);
    defer skills.prompt.deinit(std.testing.allocator);
    defer skills.skills.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), skills.skills.items.len);
    try std.testing.expectEqualStrings("./skills/one", skills.skills.items[0]);
    try std.testing.expectEqualStrings("./skills/two/SKILL.md", skills.skills.items[1]);
    try std.testing.expectEqualStrings("three", skills.skills.items[2]);
    try std.testing.expectEqualStrings("four", skills.skills.items[3]);
    try std.testing.expectError(error.MissingValue, parse(std.testing.allocator, &.{"--skills"}, false, false));
    try std.testing.expectError(error.UnknownOption, parse(std.testing.allocator, &.{"--bad-flag"}, false, false));
    try std.testing.expectError(error.UnknownOption, parse(std.testing.allocator, &.{"--bad-flag=value"}, false, false));
    try std.testing.expectError(error.MissingValue, parse(std.testing.allocator, &.{"--api-key"}, false, false));
    try std.testing.expect(skills.no_skills and skills.trust_project_skills);
    var mcp = try parse(std.testing.allocator, &.{ "-p", "prompt", "--mcp-stdio", "demo", "--", "/bin/fixture", "--", "@literal" }, true, true);
    defer mcp.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(OutputMode.print, mcp.mode);
    try std.testing.expectEqualStrings("prompt", mcp.prompt.items[0]);
    defer mcp.mcp_servers.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), mcp.mcp_servers.items.len);
    const server = mcp.mcp_servers.items[0];
    try std.testing.expectEqualStrings("demo", server.name);
    try std.testing.expectEqual(@as(usize, 3), server.argv.len);
    try std.testing.expectEqualStrings("/bin/fixture", server.argv[0]);
    try std.testing.expectEqualStrings("--", server.argv[1]);
    try std.testing.expectEqualStrings("@literal", server.argv[2]);
    var two_mcp = try parse(std.testing.allocator, &.{ "-p", "prompt", "--mcp-stdio", "one", "--", "server-one", "--mcp-stdio", "two", "--", "server-two", "--print" }, false, false);
    defer two_mcp.mcp_servers.deinit(std.testing.allocator);
    defer two_mcp.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), two_mcp.mcp_servers.items.len);
    try std.testing.expectEqual(@as(usize, 1), two_mcp.mcp_servers.items[0].argv.len);
    try std.testing.expectEqualStrings("server-one", two_mcp.mcp_servers.items[0].argv[0]);
    try std.testing.expectEqual(@as(usize, 2), two_mcp.mcp_servers.items[1].argv.len);
    try std.testing.expectEqualStrings("server-two", two_mcp.mcp_servers.items[1].argv[0]);
    try std.testing.expectEqualStrings("--print", two_mcp.mcp_servers.items[1].argv[1]);
    for ([_]bool{ false, true }) |tty| {
        var no_initial_prompt = try parse(std.testing.allocator, &.{ "--mcp-stdio", "demo", "--", "fixture" }, tty, tty);
        defer no_initial_prompt.prompt.deinit(std.testing.allocator);
        defer no_initial_prompt.mcp_servers.deinit(std.testing.allocator);
        try std.testing.expectEqual(if (tty) OutputMode.interactive else OutputMode.print, no_initial_prompt.mode);
        try std.testing.expectEqual(@as(usize, 0), no_initial_prompt.prompt.items.len);
    }
    try std.testing.expectEqualStrings("prompt", two_mcp.prompt.items[0]);
    try std.testing.expectError(error.TooManyMcpServers, parse(std.testing.allocator, &.{ "--mcp-stdio", "1", "--", "a", "--mcp-stdio", "2", "--", "b", "--mcp-stdio", "3", "--", "c", "--mcp-stdio", "4", "--", "d", "--mcp-stdio", "5", "--", "e", "--mcp-stdio", "6", "--", "f", "--mcp-stdio", "7", "--", "g", "--mcp-stdio", "8", "--", "h", "--mcp-stdio", "9", "--", "i", "--mcp-stdio", "10", "--", "j", "--mcp-stdio", "11", "--", "k", "--mcp-stdio", "12", "--", "l", "--mcp-stdio", "13", "--", "m", "--mcp-stdio", "14", "--", "n", "--mcp-stdio", "15", "--", "o", "--mcp-stdio", "16", "--", "p", "--mcp-stdio", "17", "--", "q" }, false, false));
    try std.testing.expectError(error.DuplicateMcpServerName, parse(std.testing.allocator, &.{ "--mcp-stdio", "foo-bar", "--", "one", "--mcp-stdio", "foo_bar", "--", "two" }, false, false));
    try std.testing.expectError(error.MissingMcpCommandSeparator, parse(std.testing.allocator, &.{ "--mcp-stdio", "demo", "fixture" }, false, false));
    try std.testing.expectError(error.InvalidMcpCommand, parse(std.testing.allocator, &.{ "--mcp-stdio", "demo", "--" }, false, false));
    try std.testing.expectError(error.InvalidMcpServerName, parse(std.testing.allocator, &.{ "--mcp-stdio", "invalid/name", "--", "fixture" }, false, false));
    var native = try parse(std.testing.allocator, &.{ "--native-plugin=/tmp/one.so", "--native-plugin", "/tmp/two.so", "hi" }, false, false);
    defer native.prompt.deinit(std.testing.allocator);
    defer native.native_plugins.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), native.native_plugins.items.len);
    try std.testing.expectEqualStrings("/tmp/one.so", native.native_plugins.items[0]);
    try std.testing.expectError(error.EmptyPluginPath, parse(std.testing.allocator, &.{ "--native-plugin=", "hi" }, false, false));
    var plugins = try parse(std.testing.allocator, &.{ "--plugin", "example", "hi" }, false, false);
    defer plugins.prompt.deinit(std.testing.allocator);
    defer plugins.plugin_manifests.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), plugins.plugin_manifests.items.len);
    var rpc_plugins = try parse(std.testing.allocator, &.{ "--mode", "rpc", "--plugin", "example" }, false, false);
    defer rpc_plugins.plugin_manifests.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), rpc_plugins.plugin_manifests.items.len);
    try std.testing.expectError(error.PluginUnsupportedMode, parse(std.testing.allocator, &.{ "--mode", "acp", "--plugin", "example" }, false, false));
    try std.testing.expectError(error.PluginModeConflict, parse(std.testing.allocator, &.{ "--pi-sdk", "/sdk", "-e", "x.ts", "--plugin", "example", "hi" }, false, false));
    var show_thinking = try parse(std.testing.allocator, &.{ "--show-thinking", "-p", "hi" }, false, false);
    defer show_thinking.prompt.deinit(std.testing.allocator);
    try std.testing.expect(show_thinking.show_thinking);
    var thinking_opts = try parse(std.testing.allocator, &.{ "--thinking", "high", "hi" }, false, false);
    defer thinking_opts.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, thinking_opts.thinking.?);
    try std.testing.expectError(error.InvalidThinkingLevel, parse(std.testing.allocator, &.{ "--thinking=bogus", "hi" }, false, false));
}

test "CLI parses --max-turns and rejects out-of-range or non-numeric values" {
    var bounded = try parse(std.testing.allocator, &.{ "--max-turns", "60", "-p", "hi" }, false, false);
    defer bounded.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 60), bounded.max_turns);
    var inline_turns = try parse(std.testing.allocator, &.{ "--max-turns=1", "-p", "hi" }, false, false);
    defer inline_turns.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 1), inline_turns.max_turns);
    var default_turns = try parse(std.testing.allocator, &.{ "-p", "hi" }, false, false);
    defer default_turns.prompt.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, null), default_turns.max_turns);
    try std.testing.expectError(error.InvalidMaxTurns, parse(std.testing.allocator, &.{ "--max-turns", "0", "hi" }, false, false));
    try std.testing.expectError(error.InvalidMaxTurns, parse(std.testing.allocator, &.{ "--max-turns", "10001", "hi" }, false, false));
    try std.testing.expectError(error.InvalidMaxTurns, parse(std.testing.allocator, &.{ "--max-turns", "abc", "hi" }, false, false));
    try std.testing.expectError(error.MissingValue, parse(std.testing.allocator, &.{"--max-turns"}, false, false));
}
