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
