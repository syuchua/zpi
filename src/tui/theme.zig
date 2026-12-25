//! Terminal color capability detection and semantic palette roles.
//! Respects `NO_COLOR`, `TERM=dumb`, `COLORTERM`, and 256-color terminal hints.
const std = @import("std");

pub const ColorMode = enum {
    none,
    ansi16,
    ansi256,
    truecolor,

    pub fn name(self: ColorMode) []const u8 {
        return switch (self) {
            .none => "none",
            .ansi16 => "ansi16",
            .ansi256 => "ansi256",
            .truecolor => "truecolor",
        };
    }
};

pub const Preset = enum {
    default,
    amber,
    nord,
    catppuccin,

    pub fn parse(raw: []const u8) ?Preset {
        if (std.mem.eql(u8, raw, "default")) return .default;
        if (std.mem.eql(u8, raw, "amber")) return .amber;
        if (std.mem.eql(u8, raw, "nord")) return .nord;
        if (std.mem.eql(u8, raw, "catppuccin")) return .catppuccin;
        return null;
    }

    pub fn name(self: Preset) []const u8 {
        return switch (self) {
            .default => "default",
            .amber => "amber",
            .nord => "nord",
            .catppuccin => "catppuccin",
        };
    }
};

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const ColorSpec = struct {
    ansi16_fg: u8,
    ansi16_bg: u8 = 49,
    ansi256: u8,
    rgb: Rgb,
    bg_ansi256: ?u8 = null,
    bg_rgb: ?Rgb = null,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    strikethrough: bool = false,
    reverse: bool = false,
    background: bool = false,
};

pub const Theme = struct {
    mode: ColorMode = .ansi16,
    preset: Preset = .default,

    pub const accent = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 } };
    pub const muted = ColorSpec{ .ansi16_fg = 90, .ansi256 = 245, .rgb = .{ .r = 148, .g = 154, .b = 166 }, .dim = true };
    pub const border = ColorSpec{ .ansi16_fg = 90, .ansi256 = 240, .rgb = .{ .r = 88, .g = 96, .b = 110 }, .dim = true };
    pub const user_badge = ColorSpec{ .ansi16_fg = 36, .ansi256 = 117, .rgb = .{ .r = 132, .g = 204, .b = 248 }, .bold = true };
    pub const user_panel = ColorSpec{ .ansi16_fg = 39, .ansi16_bg = 44, .ansi256 = 24, .rgb = .{ .r = 25, .g = 43, .b = 61 }, .background = true };
    pub const thinking = ColorSpec{ .ansi16_fg = 90, .ansi256 = 246, .rgb = .{ .r = 156, .g = 163, .b = 175 }, .dim = true, .italic = true };
    pub const tool_input = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 }, .bold = true };
    pub const tool_output = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 }, .bold = true };
    pub const tool_panel = ColorSpec{ .ansi16_fg = 39, .ansi16_bg = 100, .ansi256 = 236, .rgb = .{ .r = 40, .g = 43, .b = 50 }, .background = true };
    pub const tool_hint = ColorSpec{ .ansi16_fg = 37, .ansi256 = 250, .rgb = .{ .r = 180, .g = 185, .b = 194 } };
    pub const tool_header = ColorSpec{ .ansi16_fg = 33, .ansi256 = 180, .rgb = .{ .r = 229, .g = 192, .b = 123 }, .bold = true };
    pub const warn = ColorSpec{ .ansi16_fg = 33, .ansi256 = 214, .rgb = .{ .r = 229, .g = 192, .b = 123 } };
    pub const tool_ok = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } };
    pub const tool_err = ColorSpec{ .ansi16_fg = 31, .ansi256 = 203, .rgb = .{ .r = 224, .g = 108, .b = 117 } };
    pub const diff_add = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } };
    pub const diff_del = ColorSpec{ .ansi16_fg = 31, .ansi256 = 203, .rgb = .{ .r = 224, .g = 108, .b = 117 } };
    pub const diff_add_tinted = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 166, .g = 218, .b = 149 }, .bg_ansi256 = 22, .bg_rgb = .{ .r = 20, .g = 40, .b = 29 } };
    pub const diff_del_tinted = ColorSpec{ .ansi16_fg = 31, .ansi256 = 203, .rgb = .{ .r = 238, .g = 135, .b = 143 }, .bg_ansi256 = 52, .bg_rgb = .{ .r = 48, .g = 22, .b = 28 } };
    pub const diff_add_emph = ColorSpec{ .ansi16_fg = 32, .ansi256 = 157, .rgb = .{ .r = 212, .g = 250, .b = 199 }, .bg_ansi256 = 28, .bg_rgb = .{ .r = 37, .g = 84, .b = 54 }, .bold = true };
    pub const diff_del_emph = ColorSpec{ .ansi16_fg = 31, .ansi256 = 217, .rgb = .{ .r = 255, .g = 198, .b = 202 }, .bg_ansi256 = 88, .bg_rgb = .{ .r = 92, .g = 35, .b = 45 }, .bold = true };
    pub const diff_hunk = ColorSpec{ .ansi16_fg = 36, .ansi256 = 75, .rgb = .{ .r = 97, .g = 175, .b = 239 } };
    pub const md_heading = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 }, .bold = true };
    pub const md_code = ColorSpec{ .ansi16_fg = 33, .ansi256 = 180, .rgb = .{ .r = 229, .g = 192, .b = 123 } };
    pub const md_quote = ColorSpec{ .ansi16_fg = 90, .ansi256 = 245, .rgb = .{ .r = 148, .g = 154, .b = 166 }, .italic = true };
    pub const md_italic = ColorSpec{ .ansi16_fg = 39, .ansi256 = 252, .rgb = .{ .r = 220, .g = 223, .b = 228 }, .italic = true };
    pub const md_strike = ColorSpec{ .ansi16_fg = 90, .ansi256 = 245, .rgb = .{ .r = 148, .g = 154, .b = 166 }, .dim = true, .strikethrough = true };
    pub const md_link = ColorSpec{ .ansi16_fg = 34, .ansi256 = 75, .rgb = .{ .r = 97, .g = 175, .b = 239 } };
    pub const md_fence = ColorSpec{ .ansi16_fg = 90, .ansi256 = 244, .rgb = .{ .r = 132, .g = 140, .b = 154 }, .bold = true };
    pub const md_table_header = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 }, .bold = true };
    pub const syn_keyword = ColorSpec{ .ansi16_fg = 35, .ansi256 = 176, .rgb = .{ .r = 198, .g = 120, .b = 221 } };
    pub const syn_string = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 } };
    pub const syn_comment = ColorSpec{ .ansi16_fg = 90, .ansi256 = 243, .rgb = .{ .r = 127, .g = 132, .b = 142 }, .dim = true, .italic = true };
    pub const syn_number = ColorSpec{ .ansi16_fg = 33, .ansi256 = 173, .rgb = .{ .r = 209, .g = 154, .b = 102 } };
    pub const syn_type = ColorSpec{ .ansi16_fg = 36, .ansi256 = 180, .rgb = .{ .r = 229, .g = 192, .b = 123 } };
    pub const badge_secure = ColorSpec{ .ansi16_fg = 32, .ansi256 = 114, .rgb = .{ .r = 152, .g = 195, .b = 121 }, .bold = true };
    pub const selection = ColorSpec{ .ansi16_fg = 39, .ansi256 = 255, .rgb = .{ .r = 255, .g = 255, .b = 255 }, .reverse = true };
    pub const selection_row = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 132, .g = 224, .b = 250 }, .bg_ansi256 = 24, .bg_rgb = .{ .r = 24, .g = 48, .b = 68 }, .bold = true };
    pub const panel_title = ColorSpec{ .ansi16_fg = 36, .ansi256 = 81, .rgb = .{ .r = 103, .g = 212, .b = 242 }, .bold = true };
    pub const panel_key = ColorSpec{ .ansi16_fg = 90, .ansi256 = 246, .rgb = .{ .r = 156, .g = 163, .b = 175 } };
    pub const panel_value = ColorSpec{ .ansi16_fg = 37, .ansi256 = 253, .rgb = .{ .r = 230, .g = 233, .b = 239 } };
    pub const bold_only = ColorSpec{ .ansi16_fg = 39, .ansi256 = 255, .rgb = .{ .r = 255, .g = 255, .b = 255 }, .bold = true };

    pub fn init(mode: ColorMode) Theme {
        return .{ .mode = mode, .preset = .default };
    }

    pub fn initWithPreset(mode: ColorMode, preset: Preset) Theme {
        return .{ .mode = mode, .preset = preset };
    }

    fn mapPresetSpec(self: Theme, spec: ColorSpec) ColorSpec {
        var out = spec;
        if (self.mode == .ansi16 and std.meta.eql(spec, selection_row)) {
            out.reverse = true;
        }
        if (self.preset == .default) return out;
        switch (self.preset) {
            .default => {},
            .amber => {
                // Obsidian × Zig Amber brand palette
                if (std.meta.eql(spec, accent) or std.meta.eql(spec, md_heading) or std.meta.eql(spec, md_table_header) or std.meta.eql(spec, tool_input) or std.meta.eql(spec, panel_title)) {
                    out.ansi16_fg = 33;
                    out.ansi256 = 214;
                    out.rgb = .{ .r = 247, .g = 164, .b = 29 };
                } else if (std.meta.eql(spec, selection_row)) {
                    out.ansi16_fg = 33;
                    out.ansi256 = 221;
                    out.rgb = .{ .r = 255, .g = 198, .b = 92 };
                    out.bg_ansi256 = 236;
                    out.bg_rgb = .{ .r = 45, .g = 35, .b = 21 };
                } else if (std.meta.eql(spec, user_badge)) {
                    out.ansi16_fg = 33;
                    out.ansi256 = 221;
                    out.rgb = .{ .r = 255, .g = 194, .b = 82 };
                } else if (std.meta.eql(spec, user_panel)) {
                    out.ansi256 = 235;
                    out.rgb = .{ .r = 28, .g = 26, .b = 24 };
                } else if (std.meta.eql(spec, tool_panel)) {
                    out.ansi256 = 234;
                    out.rgb = .{ .r = 24, .g = 25, .b = 30 };
                } else if (std.meta.eql(spec, border)) {
                    out.ansi256 = 239;
                    out.rgb = .{ .r = 86, .g = 82, .b = 76 };
                }
            },
            .nord => {
                if (std.meta.eql(spec, accent) or std.meta.eql(spec, md_heading) or std.meta.eql(spec, md_table_header) or std.meta.eql(spec, tool_input) or std.meta.eql(spec, panel_title)) {
                    out.ansi16_fg = 36;
                    out.ansi256 = 110;
                    out.rgb = .{ .r = 136, .g = 192, .b = 208 };
                } else if (std.meta.eql(spec, selection_row)) {
                    out.ansi16_fg = 36;
                    out.ansi256 = 117;
                    out.rgb = .{ .r = 143, .g = 188, .b = 187 };
                    out.bg_ansi256 = 237;
                    out.bg_rgb = .{ .r = 46, .g = 59, .b = 78 };
                } else if (std.meta.eql(spec, user_badge)) {
                    out.ansi256 = 111;
                    out.rgb = .{ .r = 129, .g = 161, .b = 193 };
                } else if (std.meta.eql(spec, user_panel)) {
                    out.ansi256 = 236;
                    out.rgb = .{ .r = 46, .g = 52, .b = 64 };
                } else if (std.meta.eql(spec, tool_panel)) {
                    out.ansi256 = 235;
                    out.rgb = .{ .r = 39, .g = 44, .b = 54 };
                } else if (std.meta.eql(spec, border)) {
                    out.ansi256 = 60;
                    out.rgb = .{ .r = 76, .g = 86, .b = 106 };
                }
            },
            .catppuccin => {
                if (std.meta.eql(spec, accent) or std.meta.eql(spec, md_heading) or std.meta.eql(spec, md_table_header) or std.meta.eql(spec, tool_input) or std.meta.eql(spec, panel_title)) {
                    out.ansi16_fg = 35;
                    out.ansi256 = 183;
                    out.rgb = .{ .r = 203, .g = 166, .b = 247 };
                } else if (std.meta.eql(spec, selection_row)) {
                    out.ansi16_fg = 35;
                    out.ansi256 = 183;
                    out.rgb = .{ .r = 203, .g = 166, .b = 247 };
                    out.bg_ansi256 = 237;
                    out.bg_rgb = .{ .r = 46, .g = 39, .b = 68 };
                } else if (std.meta.eql(spec, user_badge)) {
                    out.ansi256 = 216;
                    out.rgb = .{ .r = 250, .g = 179, .b = 135 };
                } else if (std.meta.eql(spec, user_panel)) {
                    out.ansi256 = 236;
                    out.rgb = .{ .r = 39, .g = 38, .b = 56 };
                } else if (std.meta.eql(spec, tool_panel)) {
                    out.ansi256 = 235;
                    out.rgb = .{ .r = 30, .g = 30, .b = 46 };
                } else if (std.meta.eql(spec, border)) {
                    out.ansi256 = 60;
                    out.rgb = .{ .r = 88, .g = 91, .b = 112 };
                }
            },
        }
        return out;
    }

    pub fn detect(environ: ?*const std.process.Environ.Map, supports_ansi: bool) ColorMode {
        if (!supports_ansi) return .none;
        if (environ) |env| {
            if (env.get("NO_COLOR")) |no_color| {
                if (no_color.len > 0) return .none;
            }
            if (env.get("TERM")) |term| {
                if (std.mem.eql(u8, term, "dumb")) return .none;
                if (std.mem.indexOf(u8, term, "256color") != null) {
                    if (env.get("COLORTERM")) |ct| {
                        if (std.mem.indexOf(u8, ct, "truecolor") != null or std.mem.indexOf(u8, ct, "24bit") != null) {
                            return .truecolor;
                        }
                    }
                    return .ansi256;
                }
            }
            if (env.get("COLORTERM")) |ct| {
                if (std.mem.indexOf(u8, ct, "truecolor") != null or std.mem.indexOf(u8, ct, "24bit") != null) {
                    return .truecolor;
                }
            }
            // Windows Terminal sets WT_SESSION; VS Code sets TERM_PROGRAM=vscode.
            if (env.get("WT_SESSION")) |wt| {
                if (wt.len > 0) return .truecolor;
            }
            if (env.get("TERM_PROGRAM")) |tp| {
                if (std.ascii.eqlIgnoreCase(tp, "vscode")) return .truecolor;
            }
        }
        return .ansi16;
    }

    pub fn appendOpen(self: Theme, out: *std.ArrayList(u8), a: std.mem.Allocator, raw_spec: ColorSpec) !void {
        if (self.mode == .none) return;
        const spec = self.mapPresetSpec(raw_spec);
        try out.appendSlice(a, "\x1b[");
        var first = true;
        if (spec.reverse) {
            try out.append(a, '7');
            first = false;
        }
        if (spec.bold) {
            if (!first) try out.append(a, ';');
            try out.append(a, '1');
            first = false;
        }
        if (spec.dim) {
            if (!first) try out.append(a, ';');
            try out.append(a, '2');
            first = false;
        }
        if (spec.italic) {
            if (!first) try out.append(a, ';');
            try out.append(a, '3');
            first = false;
        }
        if (spec.strikethrough) {
            if (!first) try out.append(a, ';');
            try out.append(a, '9');
            first = false;
        }
        if (spec.ansi16_fg != 39) {
            if (!first) try out.append(a, ';');
            switch (self.mode) {
                .none => unreachable,
                .ansi16 => try out.print(a, "{d}", .{spec.ansi16_fg}),
                .ansi256 => try out.print(a, "38;5;{d}", .{spec.ansi256}),
                .truecolor => try out.print(a, "38;2;{d};{d};{d}", .{ spec.rgb.r, spec.rgb.g, spec.rgb.b }),
            }
            first = false;
        }
        if (spec.background) {
            if (!first) try out.append(a, ';');
            switch (self.mode) {
                .none => unreachable,
                .ansi16 => try out.print(a, "{d}", .{if (spec.ansi16_bg < 10) spec.ansi16_bg + 40 else spec.ansi16_bg}),
                .ansi256 => try out.print(a, "48;5;{d}", .{spec.ansi256}),
                .truecolor => try out.print(a, "48;2;{d};{d};{d}", .{ spec.rgb.r, spec.rgb.g, spec.rgb.b }),
            }
            first = false;
        } else if (self.mode == .truecolor and spec.bg_rgb != null) {
            if (!first) try out.append(a, ';');
            const bg = spec.bg_rgb.?;
            try out.print(a, "48;2;{d};{d};{d}", .{ bg.r, bg.g, bg.b });
            first = false;
        } else if (self.mode == .ansi256 and spec.bg_ansi256 != null) {
            if (!first) try out.append(a, ';');
            try out.print(a, "48;5;{d}", .{spec.bg_ansi256.?});
            first = false;
        }
        try out.append(a, 'm');
    }

    pub fn appendClose(self: Theme, out: *std.ArrayList(u8), a: std.mem.Allocator) !void {
        if (self.mode == .none) return;
        try out.appendSlice(a, "\x1b[0m");
    }

    pub fn paint(self: Theme, out: *std.ArrayList(u8), a: std.mem.Allocator, spec: ColorSpec, text: []const u8) !void {
        if (text.len == 0) return;
        try self.appendOpen(out, a, spec);
        try out.appendSlice(a, text);
        try self.appendClose(out, a);
    }
};

test "Theme.detect respects NO_COLOR, TERM=dumb, 256color, and truecolor" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    try std.testing.expectEqual(ColorMode.none, Theme.detect(&env, false));
    try std.testing.expectEqual(ColorMode.ansi16, Theme.detect(&env, true));

    try env.put("TERM", "xterm-256color");
    try std.testing.expectEqual(ColorMode.ansi256, Theme.detect(&env, true));

    try env.put("COLORTERM", "truecolor");
    try std.testing.expectEqual(ColorMode.truecolor, Theme.detect(&env, true));

    try env.put("NO_COLOR", "1");
    try std.testing.expectEqual(ColorMode.none, Theme.detect(&env, true));

    try env.put("NO_COLOR", "");
    try env.put("TERM", "dumb");
    try std.testing.expectEqual(ColorMode.none, Theme.detect(&env, true));
}

test "Theme.paint emits expected SGR across color modes" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try Theme.init(.none).paint(&out, a, Theme.accent, "ok");
    try std.testing.expectEqualStrings("ok", out.items);

    out.clearRetainingCapacity();
    try Theme.init(.ansi16).paint(&out, a, Theme.accent, "ok");
    try std.testing.expectEqualStrings("\x1b[36mok\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try Theme.init(.ansi256).paint(&out, a, Theme.accent, "ok");
    try std.testing.expectEqualStrings("\x1b[38;5;81mok\x1b[0m", out.items);

    out.clearRetainingCapacity();
    try Theme.init(.truecolor).paint(&out, a, Theme.accent, "ok");
    try std.testing.expectEqualStrings("\x1b[38;2;103;212;242mok\x1b[0m", out.items);
}
