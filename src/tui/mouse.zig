//! Xterm SGR mouse reports used by the fullscreen UI.
const std = @import("std");

pub const enable = "\x1b[?1006h\x1b[?1002h";
pub const disable = "\x1b[?1002l\x1b[?1006l";
/// Negotiate Kitty keyboard protocol (disambiguate) + xterm modifyOtherKeys
/// level 2 so terminals (Windows Terminal, Ghostty, Kitty, WezTerm, WSL2)
/// report Shift+Enter and Alt+Enter distinctly from plain Enter.
pub const enhanced_keys_enable = "\x1b[>1u\x1b[>4;2m";
pub const enhanced_keys_disable = "\x1b[<u\x1b[>4;0m";

pub const Kind = enum { left, left_motion, left_release, wheel_up, wheel_down, ignored };

pub const Event = struct {
    row: usize,
    col: usize,
    kind: Kind,

    pub fn parse(final: u8, params: []const u8) ?Event {
        if ((final != 'M' and final != 'm') or params.len == 0 or params[0] != '<') return null;
        var fields = std.mem.splitScalar(u8, params[1..], ';');
        const code = decimal(u8, fields.next() orelse return null) orelse return null;
        const col = decimal(u16, fields.next() orelse return null) orelse return null;
        const row = decimal(u16, fields.next() orelse return null) orelse return null;
        if (fields.next() != null or row == 0 or col == 0) return null;
        const kind: Kind = if (final == 'm' and (code == 0 or code == 3))
            .left_release
        else if (final == 'M') switch (code) {
            0 => .left,
            32 => .left_motion,
            64 => .wheel_up,
            65 => .wheel_down,
            else => .ignored,
        } else .ignored;
        return .{ .row = row, .col = col, .kind = kind };
    }
};

pub const EnhancedKey = union(enum) {
    /// Normalized legacy raw byte (e.g. Ctrl+A..Z -> 0x01..0x1a, Enter -> '\r',
    /// Tab -> '\t', Backspace -> 0x7f, Shift+Space -> ' ').
    byte: u8,
    /// Normalized legacy Alt+<char> (`ESC <char>`, e.g. Alt+b, Alt+f, Alt+v, Alt+V).
    alt_byte: u8,
    /// Standalone Escape key (`CSI 27 u`, `CSI 27;1u`, `CSI 91;5u`, `CSI 27;5;91~`).
    escape,
    /// Shift+Enter or Alt+Enter (`13;2u`, `13;3u`, `27;2;13~`, `27;3;13~`).
    newline,
    /// Shift+Tab (`9;2u`, `27;2;9~`).
    shift_tab,
    /// Valid Kitty / modifyOtherKeys sequence that should be swallowed (e.g. key
    /// release `:3`, Super/Meta combos, or Ctrl+Shift+<letter>).
    ignore,

    /// Decode Kitty CSI-u (`CSI <key>[;<mod>[:<event>]] u`) and xterm
    /// `modifyOtherKeys` (`CSI 27;<mod>;<key> ~`) sequences.
    /// Returns `null` for all other CSI sequences (arrows, paste, SGR mouse, etc.).
    pub fn parse(final: u8, params: []const u8) ?EnhancedKey {
        if (final == 'u') return parseKittyCsiU(params);
        if (final == '~' and std.mem.startsWith(u8, params, "27;")) return parseModifyOtherKeys(params);
        return null;
    }

    fn parseKittyCsiU(params: []const u8) ?EnhancedKey {
        if (params.len == 0) return null;
        var fields = std.mem.splitScalar(u8, params, ';');
        const key_field = fields.next() orelse return null;
        var key_parts = std.mem.splitScalar(u8, key_field, ':');
        const cp = decimal(u32, key_parts.next() orelse return null) orelse return null;
        const shifted_cp: ?u32 = if (key_parts.next()) |s| (if (s.len > 0) decimal(u32, s) orelse return null else null) else null;
        const base_cp: ?u32 = if (key_parts.next()) |b| (if (b.len > 0) decimal(u32, b) orelse return null else null) else null;

        var mod_raw: u32 = 1;
        var event_type: u8 = 1;
        if (fields.next()) |mod_field| {
            if (mod_field.len > 0) {
                var mod_parts = std.mem.splitScalar(u8, mod_field, ':');
                const m_str = mod_parts.next() orelse return null;
                if (m_str.len > 0) mod_raw = decimal(u32, m_str) orelse return null;
                if (mod_parts.next()) |ev_str| {
                    if (ev_str.len > 0) event_type = decimal(u8, ev_str) orelse return null;
                }
            }
        }
        if (mod_raw == 0) return null;
        if (event_type == 3) return .ignore;
        return decode(cp, shifted_cp, base_cp, mod_raw);
    }

    fn parseModifyOtherKeys(params: []const u8) ?EnhancedKey {
        var fields = std.mem.splitScalar(u8, params, ';');
        const tag = fields.next() orelse return null;
        if (!std.mem.eql(u8, tag, "27")) return null;
        const mod_raw = decimal(u32, fields.next() orelse return null) orelse return null;
        const cp = decimal(u32, fields.next() orelse return null) orelse return null;
        if (fields.next() != null or mod_raw == 0) return null;
        return decode(cp, null, null, mod_raw);
    }

    fn decode(cp: u32, shifted_cp: ?u32, base_cp: ?u32, mod_raw: u32) EnhancedKey {
        // Ignore CapsLock (64) and NumLock (128) lock bits when inspecting modifiers.
        const mask: u32 = (mod_raw - 1) & 0x3F;
        const shift = (mask & 1) != 0;
        const alt = (mask & 2) != 0;
        const ctrl = (mask & 4) != 0;
        const other = (mask & ~@as(u32, 7)) != 0;
        if (other) return .ignore;

        const key_cp: u32 = if (cp < 128) cp else (base_cp orelse cp);

        // Special keys (Enter, KP_Enter, Tab, Escape, Backspace).
        if (key_cp == 13 or key_cp == 57414) {
            if (!ctrl and (shift or alt)) return .newline;
            if (mask == 0) return .{ .byte = '\r' };
            return .ignore;
        }
        if (key_cp == 9) {
            if (mask == 1) return .shift_tab;
            if (mask == 0) return .{ .byte = '\t' };
            return .ignore;
        }
        if (key_cp == 27) {
            if (mask == 0) return .escape;
            return .ignore;
        }
        if (key_cp == 127 or key_cp == 8) {
            if (mask == 0) return .{ .byte = 0x7f };
            if (mask == 2 or mask == 4) return .{ .byte = 0x17 };
            return .ignore;
        }

        // Ctrl+<key> (exact modifier 5 after ignoring lock bits).
        if (mask == 4) {
            if (key_cp >= 'a' and key_cp <= 'z') return .{ .byte = @intCast(key_cp - 96) };
            if (key_cp >= 'A' and key_cp <= 'Z') return .{ .byte = @intCast(key_cp - 64) };
            return switch (key_cp) {
                '[' => .escape,
                '\\' => .{ .byte = 0x1c },
                ']' => .{ .byte = 0x1d },
                '^' => .{ .byte = 0x1e },
                '_', '/' => .{ .byte = 0x1f },
                '?' => .{ .byte = 0x7f },
                else => .ignore,
            };
        }

        // Alt+<key> / Alt+Shift+<key> (modifier 3 or 4).
        if (alt and !ctrl) {
            const eff: u32 = if (shift) blk: {
                if (shifted_cp) |sc| break :blk sc;
                if (key_cp >= 'a' and key_cp <= 'z') break :blk key_cp - 32;
                break :blk key_cp;
            } else key_cp;
            if (eff >= 0x20 and eff < 0x7f) return .{ .alt_byte = @intCast(eff) };
            return .ignore;
        }

        // Unmodified or Shift-only printable ASCII (e.g. Shift+Space).
        if (!ctrl and !alt) {
            if (shift) {
                if (shifted_cp) |sc| {
                    if (sc >= 0x20 and sc < 0x7f) return .{ .byte = @intCast(sc) };
                }
                if (cp == ' ') return .{ .byte = ' ' };
                if (cp >= 'a' and cp <= 'z') return .{ .byte = @intCast(cp - 32) };
                return .ignore;
            }
            if (cp >= 0x20 and cp < 0x7f) return .{ .byte = @intCast(cp) };
        }

        return .ignore;
    }
};

fn decimal(comptime T: type, field: []const u8) ?T {
    if (field.len == 0) return null;
    for (field) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(T, field, 10) catch null;
}

test "EnhancedKey normalizes Kitty CSI-u and modifyOtherKeys Ctrl/Alt/special keys" {
    // Ctrl+A..Z under Kitty CSI-u and xterm modifyOtherKeys.
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x01 }, EnhancedKey.parse('u', "97;5").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x03 }, EnhancedKey.parse('u', "99;5").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x03 }, EnhancedKey.parse('u', "99;5:1").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x03 }, EnhancedKey.parse('u', "99;5:2").?);
    try std.testing.expectEqual(EnhancedKey.ignore, EnhancedKey.parse('u', "99;5:3").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x13 }, EnhancedKey.parse('u', "115;5").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x13 }, EnhancedKey.parse('u', "115;69").?); // CapsLock + Ctrl
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x13 }, EnhancedKey.parse('~', "27;5;115").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x03 }, EnhancedKey.parse('~', "27;5;99").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x17 }, EnhancedKey.parse('~', "27;5;119").?);
    // Ctrl+Shift+<letter> must not trigger bare Ctrl+<letter>.
    try std.testing.expectEqual(EnhancedKey.ignore, EnhancedKey.parse('u', "99;6").?);
    try std.testing.expectEqual(EnhancedKey.ignore, EnhancedKey.parse('~', "27;6;99").?);
    // Shift+Enter, Alt+Enter, plain Enter, Shift+Tab, Tab, Esc, Backspace.
    try std.testing.expectEqual(EnhancedKey.newline, EnhancedKey.parse('u', "13;2").?);
    try std.testing.expectEqual(EnhancedKey.newline, EnhancedKey.parse('u', "13;2:1").?);
    try std.testing.expectEqual(EnhancedKey.ignore, EnhancedKey.parse('u', "13;2:3").?);
    try std.testing.expectEqual(EnhancedKey.newline, EnhancedKey.parse('u', "13;3").?);
    try std.testing.expectEqual(EnhancedKey.newline, EnhancedKey.parse('~', "27;2;13").?);
    try std.testing.expectEqual(EnhancedKey.newline, EnhancedKey.parse('~', "27;3;13").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = '\r' }, EnhancedKey.parse('u', "13").?);
    try std.testing.expectEqual(EnhancedKey.shift_tab, EnhancedKey.parse('u', "9;2").?);
    try std.testing.expectEqual(EnhancedKey.shift_tab, EnhancedKey.parse('~', "27;2;9").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = '\t' }, EnhancedKey.parse('u', "9").?);
    try std.testing.expectEqual(EnhancedKey.escape, EnhancedKey.parse('u', "27").?);
    try std.testing.expectEqual(EnhancedKey.escape, EnhancedKey.parse('u', "27;1:1").?);
    try std.testing.expectEqual(EnhancedKey.ignore, EnhancedKey.parse('u', "27;1:3").?);
    try std.testing.expectEqual(EnhancedKey.escape, EnhancedKey.parse('u', "91;5").?);
    try std.testing.expectEqual(EnhancedKey.escape, EnhancedKey.parse('~', "27;5;91").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x7f }, EnhancedKey.parse('u', "127").?);
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x17 }, EnhancedKey.parse('u', "127;5").?);
    // Alt+b / Alt+f / Alt+v / Alt+V.
    try std.testing.expectEqual(EnhancedKey{ .alt_byte = 'b' }, EnhancedKey.parse('u', "98;3").?);
    try std.testing.expectEqual(EnhancedKey{ .alt_byte = 'f' }, EnhancedKey.parse('~', "27;3;102").?);
    try std.testing.expectEqual(EnhancedKey{ .alt_byte = 'v' }, EnhancedKey.parse('u', "118;3").?);
    try std.testing.expectEqual(EnhancedKey{ .alt_byte = 'V' }, EnhancedKey.parse('u', "118:86;4").?);
    // Non-Latin layout base key fallback (e.g. Cyrillic 'с' U+0441 with base Latin 'c' 99).
    try std.testing.expectEqual(EnhancedKey{ .byte = 0x03 }, EnhancedKey.parse('u', "1089::99;5").?);
    // Non-enhanced sequences return null so normal CSI handlers run untouched.
    try std.testing.expect(EnhancedKey.parse('~', "200") == null);
    try std.testing.expect(EnhancedKey.parse('~', "201") == null);
    try std.testing.expect(EnhancedKey.parse('~', "3") == null);
    try std.testing.expect(EnhancedKey.parse('A', "1;5") == null);
    try std.testing.expect(EnhancedKey.parse('M', "<0;5;5") == null);
}

test "SGR reports identify presses, releases and wheel directions" {
    const click = Event.parse('M', "<0;8;15").?;
    try std.testing.expectEqual(@as(usize, 15), click.row);
    try std.testing.expectEqual(@as(usize, 8), click.col);
    try std.testing.expect(click.kind == .left);
    try std.testing.expect(Event.parse('m', "<0;8;15").?.kind == .left_release);
    try std.testing.expect(Event.parse('m', "<3;8;15").?.kind == .left_release);
    try std.testing.expect(Event.parse('m', "<1;8;15").?.kind == .ignored);
    try std.testing.expect(Event.parse('M', "<32;8;15").?.kind == .left_motion);
    try std.testing.expect(Event.parse('M', "<64;1;1").?.kind == .wheel_up);
    try std.testing.expect(Event.parse('M', "<65;1;1").?.kind == .wheel_down);
    for ([_][]const u8{ "5", "<0;0;1", "<0;1;65536", "<0;1;1;2", "<0;+1;1" }) |bad| {
        try std.testing.expect(Event.parse('M', bad) == null);
    }
}
