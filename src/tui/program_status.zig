//! OSC 7501 metadata carries only fixed identifiers. It does not move the cursor.
const std = @import("std");

pub const Transport = enum {
    disabled,
    direct,
    tmux,

    pub fn detect(io: std.Io, output: std.Io.File, environ: *const std.process.Environ.Map) Transport {
        const override = environ.get("ZPI_PROGRAM_STATUS") orelse "";
        if (std.mem.eql(u8, override, "0")) return .disabled;
        if (!std.mem.eql(u8, override, "1") and !(output.supportsAnsiEscapeCodes(io) catch false)) return .disabled;
        const tmux_socket: []const u8 = environ.get("TMUX") orelse "";
        return if (tmux_socket.len != 0) .tmux else .direct;
    }

    pub fn report(self: Transport, io: std.Io, output: std.Io.File, state: State) void {
        if (self == .disabled) return;
        output.writeStreamingAll(io, frame(state, self == .tmux)) catch {};
    }

    /// Update the terminal window/tab title via OSC 0 (with tmux DCS passthrough
    /// when inside tmux). Control characters are stripped defensively.
    pub fn setTitle(self: Transport, io: std.Io, output: std.Io.File, title: []const u8) void {
        if (self == .disabled) return;
        var buf: [256]u8 = undefined;
        const prefix = if (self == .tmux) "\x1bPtmux;\x1b\x1b]0;" else "\x1b]0;";
        const suffix = if (self == .tmux) "\x1b\x1b\\\x1b\\" else "\x1b\\";
        if (prefix.len + suffix.len >= buf.len) return;
        @memcpy(buf[0..prefix.len], prefix);
        var n: usize = prefix.len;
        const cap = buf.len - suffix.len;
        for (title) |ch| {
            if (n >= cap) break;
            if (ch < 0x20 or ch == 0x7f) continue;
            buf[n] = ch;
            n += 1;
        }
        @memcpy(buf[n .. n + suffix.len], suffix);
        n += suffix.len;
        output.writeStreamingAll(io, buf[0..n]) catch {};
    }

    /// Emit a single terminal bell (BEL) when user interaction is required.
    pub fn alert(self: Transport, io: std.Io, output: std.Io.File) void {
        if (self == .disabled) return;
        output.writeStreamingAll(io, "\x07") catch {};
    }
};

pub const State = enum { idle, working, permission, question, auth, clear };

fn frame(state: State, tmux: bool) []const u8 {
    return switch (state) {
        inline else => |value| if (tmux) sequence(value, true) else sequence(value, false),
    };
}

fn sequence(comptime state: State, comptime tmux: bool) []const u8 {
    const payload = comptime switch (state) {
        .permission, .question, .auth => "state=blocked:app=zpi:kind=" ++ @tagName(state),
        .idle, .working, .clear => "state=" ++ @tagName(state) ++ ":app=zpi",
    };
    // tmux unescapes doubled ESC bytes in the DCS passthrough payload.
    return if (tmux)
        "\x1bPtmux;\x1b\x1b]7501;" ++ payload ++ "\x1b\x1b\\\x1b\\"
    else
        "\x1b]7501;" ++ payload ++ "\x1b\\";
}

test "program status frames use OSC 7501 and tmux passthrough framing" {
    try std.testing.expectEqualStrings("\x1b]7501;state=working:app=zpi\x1b\\", frame(.working, false));
    try std.testing.expectEqualStrings("\x1b]7501;state=blocked:app=zpi:kind=permission\x1b\\", frame(.permission, false));
    try std.testing.expectEqualStrings("\x1bPtmux;\x1b\x1b]7501;state=idle:app=zpi\x1b\x1b\\\x1b\\", frame(.idle, true));
}
