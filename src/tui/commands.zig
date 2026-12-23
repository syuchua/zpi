//! Slash-command parsing helpers and plain-text help catalog extracted from `tui.zig`.
const std = @import("std");

pub fn clearsLocalCommandOutput(text: []const u8) bool {
    if (text.len == 0 or text[0] != '/') return false;
    const command = text[0 .. std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len];
    inline for (.{
        "/auth",    "/security", "/full-access", "/sandbox", "/settings", "/plugins", "/mcp", "/jobs", "/session", "/cost", "/stats",
        "/context", "/todo",     "/plan",
    }) |transient| {
        if (std.mem.eql(u8, command, transient)) return true;
    }
    return false;
}

pub const plain_hotkeys_text =
    "Keyboard shortcuts\n" ++
    "Enter     Submit prompt (or queue follow-up while busy)\n" ++
    "Ctrl-C    Cancel current turn or clear prompt\n" ++
    "Ctrl-D    Exit on empty line / delete char\n" ++
    "Ctrl-V    Attach an image from the clipboard (Alt+V on Windows Terminal)\n" ++
    "Up/Down   Navigate history or lines\n" ++
    "Left/Right Move cursor (Ctrl-A/E home/end)\n" ++
    "Ctrl-W/U/K Delete word / to start / to end\n" ++
    "Type /    Browse slash commands; Enter accepts suggestion, then runs it\n" ++
    "Tab       Complete command or @path (@git:diff, @git:staged)\n" ++
    "Shift+Enter / Alt+Enter  Insert newline (or trailing \\)\n" ++
    "Alt+Up    Edit queued follow-up messages\n" ++
    "Ctrl-F    Search transcript (/search)\n" ++
    "Ctrl-P/N  Previous/next user message (Alt+Up/Alt+Down)\n" ++
    "Esc       Cancel active turn / dismiss popup (keeps draft intact)\n" ++
    "/model    Fuzzy model picker (or /model [provider/id] | --list)\n" ++
    "/login    Interactive OAuth/provider login (/login [provider])\n" ++
    "/logout   Remove stored OAuth login (/logout [provider])\n" ++
    "/auth     Provider status, login, and logout actions\n" ++
    "/security Security policy, sandbox options, and confirmed Full Access\n" ++
    "/full-access Enable unrestricted access after confirmation\n" ++
    "/thinking Choose a level or set /thinking [off|minimal|low|medium|high|xhigh|max]\n" ++
    "/theme    Choose a palette or use /theme <name> [--save]\n" ++
    "/tree     Branch picker (/ filter, p prefill user msg, s summarize, Enter switch)\n" ++
    "/new      Start a fresh session\n" ++
    "/compact  Summarize older context (/compact [focus])\n" ++
    "/goal     Autonomous goal loop (/goal [--max-iterations N] [--verify CMD] <objective> | status)\n" ++
    "/plan     Open Plan Mode actions or use /plan [on|off|toggle|status]\n" ++
    "/todo     Show current session task list\n" ++
    "/context  Context overview and mode menu (/context mode <auto|on|off>)\n" ++
    "/settings Open a drawer for general, authentication, plugin, and security status\n" ++
    "/diff     Show workspace git diff (/diff [--staged|--stat])\n" ++
    "/export   Export full uncompacted session to Markdown (/export [path.md])\n" ++
    "/history  Show full uncompacted session history (/history [N|full|compact])\n" ++
    "/rewind   Undo file edits from recent turns (/rewind [last|N|list] [--branch])\n" ++
    "/exit     Exit (/quit)\n" ++
    "/help     Show help\n" ++
    "/search   Search the fullscreen transcript (Ctrl-F)\n" ++
    "/session  Show current session summary\n" ++
    "/hotkeys  Show shortcuts\n";

/// Matches exact `/cmd` or `/cmd <arg>` and returns the trimmed argument slice.
pub fn matchSlashCommand(text: []const u8, cmd: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, cmd)) return "";
    if (text.len > cmd.len and std.mem.startsWith(u8, text, cmd) and text[cmd.len] == ' ') {
        return std.mem.trim(u8, text[cmd.len + 1 ..], " \t");
    }
    return null;
}

/// Built-in local TUI slash commands that must never be queued as plain text
/// follow-ups to the LLM while a turn is active.
pub fn isBuiltinLocalSlashCommand(text: []const u8) bool {
    if (text.len == 0 or text[0] != '/') return false;
    const command = text[0 .. std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len];
    inline for (.{
        "/help",      "/hotkeys",  "/exit",        "/quit",    "/new",      "/resume",   "/compact",
        "/tree",      "/rewind",   "/search",      "/copy",    "/model",    "/login",    "/logout",
        "/auth",      "/security", "/full-access", "/sandbox", "/settings", "/plugins",  "/mcp",
        "/jobs",      "/session",  "/cost",        "/stats",   "/context",  "/todo",     "/plan",
        "/diff",      "/export",   "/history",     "/rename",  "/theme",    "/thinking", "/goal",
        "/changelog", "/whatsnew", "/clear",
    }) |builtin_cmd| {
        if (std.mem.eql(u8, command, builtin_cmd)) return true;
    }
    return false;
}

test "isBuiltinLocalSlashCommand identifies built-in slash commands without matching skill/template prompts" {
    try std.testing.expect(isBuiltinLocalSlashCommand("/full-access"));
    try std.testing.expect(isBuiltinLocalSlashCommand("/goal status"));
    try std.testing.expect(isBuiltinLocalSlashCommand("/rename my-session"));
    try std.testing.expect(isBuiltinLocalSlashCommand("/thinking high"));
    try std.testing.expect(!isBuiltinLocalSlashCommand("/skill:review"));
    try std.testing.expect(!isBuiltinLocalSlashCommand("/custom-template"));
    try std.testing.expect(!isBuiltinLocalSlashCommand("regular prompt"));
}

test "matchSlashCommand parses bare commands and arguments without prefix collision" {
    try std.testing.expectEqualStrings("", matchSlashCommand("/plan", "/plan").?);
    try std.testing.expectEqualStrings("on", matchSlashCommand("/plan  on ", "/plan").?);
    try std.testing.expect(matchSlashCommand("/planner", "/plan") == null);
}

test "short local status commands clear their transcript output while durable commands remain" {
    try std.testing.expect(clearsLocalCommandOutput("/plugins"));
    try std.testing.expect(clearsLocalCommandOutput("/sandbox status"));
    try std.testing.expect(clearsLocalCommandOutput("/full-access"));
    try std.testing.expect(!clearsLocalCommandOutput("/my-plugin-command"));
    try std.testing.expect(!clearsLocalCommandOutput("/model"));
    try std.testing.expect(!clearsLocalCommandOutput("/theme nord"));
    try std.testing.expect(!clearsLocalCommandOutput("/history full"));
    try std.testing.expect(!clearsLocalCommandOutput("Explain this code"));
}
