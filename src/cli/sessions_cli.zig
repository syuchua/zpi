//! Offline `zpi sessions list|export` subcommand and `zpi doctor --help` text.
const std = @import("std");
const zpi = @import("zpi");
const harness = @import("harness");

pub const doctor_help =
    \\Usage:
    \\  zpi doctor [options]
    \\
    \\Offline configuration, credential, plugin, MCP, and runtime diagnostic checks.
    \\
    \\Options:
    \\  --trust-project            Include project skills, prompts, context settings, and MCP config
    \\  --trust-project-skills     Include project skills from .agents/skills and .zpi/agent/skills
    \\  --trust-project-prompts    Include project prompt templates from .zpi/prompts
    \\  --trust-project-mcp        Include project MCP servers from .zpi/mcp.json or .mcp.json
    \\  --enable-project-context   Inspect project AGENTS.md/CLAUDE.md context loading
    \\  --no-context-files         Disable project context loading checks
    \\  --no-skills                Disable skill discovery checks
    \\  --no-prompt-templates      Disable prompt template discovery checks
    \\  --strict                   Exit non-zero if any warning is reported
    \\  -h, --help                 Show this help
    \\
;

pub const sessions_help =
    \\Usage:
    \\  zpi sessions list [--cwd PATH] [--session-dir PATH] [--limit N]
    \\  zpi sessions export <session.jsonl> [output.md | -]
    \\
    \\Commands:
    \\  list     List saved sessions for a workspace directory (newest first)
    \\  export   Export a Zpi JSONL session transcript to Markdown
    \\
    \\Options:
    \\  --cwd PATH          Workspace directory to filter sessions by (default: current directory)
    \\  --session-dir PATH  Override session directory (default: PI_CODING_AGENT_SESSION_DIR,
    \\                      settings.json sessionDir, or ~/.zpi/agent/sessions/)
    \\  --limit N           Maximum number of sessions to show (1..500; default: 30)
    \\  output.md | -       Markdown destination path (default: zpi-session-export.md; `-` for stdout)
    \\  -h, --help          Show this help
    \\
    \\Examples:
    \\  zpi sessions list --limit 10
    \\  zpi sessions export ~/.zpi/agent/sessions/<id>.jsonl -
    \\  zpi sessions export ~/.zpi/agent/sessions/<id>.jsonl transcript.md
    \\
;

pub fn run(
    init: std.process.Init,
    a: std.mem.Allocator,
    host_cwd: []const u8,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try writer.writeAll(sessions_help);
            return;
        }
    }
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        var cwd_opt: ?[]const u8 = null;
        var session_dir_opt: ?[]const u8 = null;
        var limit: usize = 30;
        var i: usize = if (args.len > 0) 1 else 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--cwd")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                cwd_opt = args[i];
            } else if (std.mem.startsWith(u8, arg, "--cwd=")) {
                cwd_opt = arg["--cwd=".len..];
            } else if (std.mem.eql(u8, arg, "--session-dir")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                session_dir_opt = args[i];
            } else if (std.mem.startsWith(u8, arg, "--session-dir=")) {
                session_dir_opt = arg["--session-dir=".len..];
            } else if (std.mem.eql(u8, arg, "--limit")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                limit = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidSessionsArguments;
                if (limit == 0 or limit > 500) return error.InvalidSessionsArguments;
            } else if (std.mem.startsWith(u8, arg, "--limit=")) {
                limit = std.fmt.parseInt(usize, arg["--limit=".len..], 10) catch return error.InvalidSessionsArguments;
                if (limit == 0 or limit > 500) return error.InvalidSessionsArguments;
            } else return error.InvalidSessionsArguments;
        }
        const target_cwd = if (cwd_opt) |c| try std.fs.path.resolveAlloc(a, &.{ host_cwd, c }) else host_cwd;
        const user_settings = harness.loadSettings(a, init.io, host_cwd, init.environ_map) catch harness.Settings{};
        const env_dir = init.environ_map.get("PI_CODING_AGENT_SESSION_DIR");
        const fallback = if (env_dir != null and env_dir.?.len > 0) env_dir else user_settings.session_dir;
        const dir = try harness.resolveSessionDirectory(a, host_cwd, init.environ_map.get("HOME"), session_dir_opt, fallback);
        const list = try harness.listSessionsInDir(a, init.io, dir, target_cwd, limit);
        defer harness.freeSessionList(a, list);
        if (list.len == 0) {
            try writer.print("No saved sessions for {s} in {s}\n", .{ target_cwd, dir });
            return;
        }
        try writer.print("Sessions for {s} ({d}):\n", .{ target_cwd, list.len });
        for (list) |s| {
            try writer.print("  {s}  ({d} msgs)  {s}\n", .{ s.basename, s.message_count, s.preview });
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "export")) {
        if (args.len < 2 or args.len > 3) return error.InvalidSessionsArguments;
        const source = try std.fs.path.resolveAlloc(a, &.{ host_cwd, args[1] });
        var store = try zpi.session.Store.open(init.gpa, init.io, source);
        defer store.deinit();
        const entries = try store.activePath(a);
        const provider = if (store.session_config) |sc| sc.provider else "unknown";
        const model = if (store.session_config) |sc| sc.model else "unknown";
        const md = try harness.renderSessionMarkdown(a, provider, model, store.cwd, store.file_path, entries);
        if (args.len == 3 and std.mem.eql(u8, args[2], "-")) {
            try writer.writeAll(md);
            return;
        }
        const out_raw = if (args.len == 3) args[2] else "zpi-session-export.md";
        const out_path = try std.fs.path.resolveAlloc(a, &.{ host_cwd, out_raw });
        if (std.fs.path.dirname(out_path)) |parent| {
            std.Io.Dir.cwd().createDirPath(init.io, parent) catch {};
        }
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = md });
        try writer.print("Exported session ({d} entries) to {s}\n", .{ entries.len, out_path });
        return;
    }
    return error.InvalidSessionsArguments;
}
