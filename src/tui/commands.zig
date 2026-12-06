//! Slash-command parsing helpers and plain-text help catalog extracted from `tui.zig`.
const std = @import("std");

pub const plain_hotkeys_text =
    "Keyboard shortcuts\n" ++
    "Enter     Submit prompt (or queue follow-up while busy)\n" ++
    "Ctrl-C    Cancel current turn or clear prompt\n" ++
    "Ctrl-D    Exit on empty line / delete char\n" ++
    "Ctrl-V    Attach an image from the clipboard\n" ++
    "Up/Down   Navigate history or lines\n" ++
    "Left/Right Move cursor (Ctrl-A/E home/end)\n" ++
    "Ctrl-W/U/K Delete word / to start / to end\n" ++
    "Tab       Complete /command or @path (@git:diff, @git:staged)\n" ++
    "Alt+Enter Insert newline (or trailing \\)\n" ++
    "Alt+Up    Edit queued follow-up messages\n" ++
    "Ctrl-F    Search transcript (/search, or Esc on an empty prompt)\n" ++
    "Ctrl-P/N  Previous/next user message (Alt+Up/Alt+Down)\n" ++
    "Esc       Clear draft while busy / cancel selector / open search when empty\n" ++
    "/model    Fuzzy model picker (or /model [provider/id] | --list)\n" ++
    "/login    Interactive OAuth/provider login (/login [provider])\n" ++
    "/logout   Remove stored OAuth login (/logout [provider])\n" ++
    "/auth     Show provider credential & OAuth status\n" ++
    "/thinking Show or set thinking level (/thinking [off|minimal|low|medium|high|xhigh|max])\n" ++
    "/tree     Branch picker (/ filter, p prefill user msg, s summarize, Enter switch)\n" ++
    "/new      Start a fresh session\n" ++
    "/compact  Summarize older context (/compact [focus])\n" ++
    "/goal     Autonomous goal loop (/goal [--max-iterations N] [--verify CMD] <objective> | status)\n" ++
    "/plan     Toggle read-only Plan Mode (/plan [on|off|toggle|status])\n" ++
    "/todo     Show current session task list\n" ++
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

test "matchSlashCommand parses bare commands and arguments without prefix collision" {
    try std.testing.expectEqualStrings("", matchSlashCommand("/plan", "/plan").?);
    try std.testing.expectEqualStrings("on", matchSlashCommand("/plan  on ", "/plan").?);
    try std.testing.expect(matchSlashCommand("/planner", "/plan") == null);
}
