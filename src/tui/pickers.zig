//! Interactive TUI pickers for session tree, auth providers, models, and sessions.
const std = @import("std");
const agent = @import("agent");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");
const select_list = @import("components/select_list.zig");

const InputQueue = terminal.InputQueue;

pub const summary_confirmation = "Send departed branch to provider? y/n";

pub const auth_provider_choices = [_]struct { id: []const u8, summary: []const u8 }{
    .{ .id = "openai-codex", .summary = "ChatGPT Plus/Pro OAuth PKCE" },
    .{ .id = "github-copilot", .summary = "GitHub Device Flow (RFC 8628)" },
    .{ .id = "openrouter", .summary = "OpenRouter official PKCE" },
    .{ .id = "opencode-go", .summary = "OpenCode Go subscription token" },
    .{ .id = "anthropic", .summary = "Anthropic OAuth PKCE (paste code)" },
    .{ .id = "gemini", .summary = "Google Cloud OAuth PKCE" },
};

/// Opens an interactive branch picker over `source`.
/// Uses a centered floating drawer when `submit.fullscreen` is true and the
/// terminal is at least 40×12; otherwise falls back to an inline list.
/// Any returned slices (`id`, `prefill`) borrow directly from `source` and stay
/// valid only for the lifetime of `source`.
pub fn selectTree(
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    submit: anytype,
    source: anytype,
    comptime TreeSelection: type,
    th: theme.Theme,
) !?TreeSelection {
    if (source.len == 0) {
        try output.writeStreamingAll(io, "No entries in session.\n");
        return null;
    }
    const SourceType = @TypeOf(source);
    const Adapter = struct {
        src: SourceType,
        fn item(ctx: *const anyopaque, idx: usize) select_list.Item {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const ti = self.src.item(self.src.context, idx);
            return .{
                .id = ti.id,
                .role = ti.role,
                .preview = ti.preview,
                .search_text = ti.preview,
                .depth = ti.depth,
                .is_active = self.src.active == idx,
                .is_user_message = ti.is_user_message,
                .parent_id = ti.parent_id,
                .full_text = ti.full_text,
            };
        }
    };
    const adapter = Adapter{ .src = source };
    const picked = try select_list.run(
        submit.allocator,
        io,
        input_fd,
        output,
        queue,
        submit.cancel,
        .{ .context = &adapter, .len = source.len, .active = source.active, .item = Adapter.item },
        .{
            .title = "Session tree",
            .title_hint = "  / filter · p prefill",
            .mode = .tree,
            .footer_full = "Up/Down move  Enter switch  s summarize  Esc cancel",
            .footer_medium = "Up/Down Enter s=summary Esc",
            .footer_narrow = "Up/Down Enter Esc",
            .confirm_prompt = summary_confirmation,
            .status_transport = submit.status_transport,
            .presentation = if (submit.fullscreen) .drawer else .list,
            .primary_field = .id_first,
            .max_width = 84,
            .max_visible = 16,
        },
        th,
    );
    const chosen = picked orelse return null;
    return switch (chosen.action) {
        .select => .{ .id = chosen.item.id },
        .summarize => .{ .id = chosen.item.id, .summarize = true },
        .prefill => .{
            .id = chosen.item.parent_id orelse chosen.item.id,
            .prefill = chosen.item.full_text,
            .branch_to_parent = chosen.item.parent_id != null,
        },
    };
}

/// Opens an interactive OAuth provider picker.
/// When `card_drawer` is true (and the terminal is at least 40×12), renders as
/// a centered floating card; otherwise renders an inline list.
/// Returns a static provider ID slice from `auth_provider_choices`, or `null`
/// when canceled.
pub fn selectAuthProvider(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    title: []const u8,
    th: theme.Theme,
    card_drawer: bool,
) !?[]const u8 {
    const Adapter = struct {
        fn item(_: *const anyopaque, idx: usize) select_list.Item {
            const entry = auth_provider_choices[idx];
            return .{
                .id = entry.id,
                .role = entry.summary,
                .search_text = entry.id,
            };
        }
    };
    const dummy: u8 = 0;
    const picked = try select_list.run(
        allocator,
        io,
        input_fd,
        output,
        queue,
        cancel,
        .{ .context = &dummy, .len = auth_provider_choices.len, .active = 0, .item = Adapter.item },
        .{
            .title = title,
            .title_hint = "  type to filter",
            .mode = .direct_filter,
            .footer_full = "Type to filter  Up/Down move  Enter select  Esc cancel",
            .footer_medium = "Filter Up/Down Enter Esc",
            .footer_narrow = "Up/Down Enter Esc",
            .presentation = if (card_drawer) .drawer else .list,
            .primary_field = .id_first,
            .max_width = 76,
            .max_visible = 8,
        },
        th,
    );
    const chosen = picked orelse return null;
    return chosen.item.id;
}

/// Opens a fuzzy-filterable model picker over `source`.
/// When `card_drawer` is true (and the terminal is at least 40×12), renders as
/// a centered floating card capped at 84 terminal columns; otherwise renders an
/// inline list. Returns a model ref slice borrowed from `source`, or `null`
/// when canceled or when `source` is empty.
pub fn selectModel(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    source: anytype,
    th: theme.Theme,
    card_drawer: bool,
) !?[]const u8 {
    if (source.len == 0) {
        try output.writeStreamingAll(io, "No configured models.\n");
        return null;
    }
    const SourceType = @TypeOf(source);
    const Adapter = struct {
        src: SourceType,
        fn item(ctx: *const anyopaque, idx: usize) select_list.Item {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const mi = self.src.item(self.src.context, idx);
            return .{
                .id = mi.ref,
                .role = mi.api,
                .search_text = mi.ref,
                .is_active = mi.is_active,
            };
        }
    };
    const adapter = Adapter{ .src = source };
    const picked = try select_list.run(
        allocator,
        io,
        input_fd,
        output,
        queue,
        cancel,
        .{ .context = &adapter, .len = source.len, .active = source.active, .item = Adapter.item },
        .{
            .title = "Models",
            .title_hint = "  type to filter",
            .mode = .direct_filter,
            .footer_full = "Type to filter  Up/Down move  Enter switch  Esc cancel",
            .footer_medium = "Filter Up/Down Enter Esc",
            .footer_narrow = "Up/Down Enter Esc",
            .presentation = if (card_drawer) .drawer else .list,
            .primary_field = .id_first,
            .max_width = 84,
            .max_visible = 16,
        },
        th,
    );
    const chosen = picked orelse return null;
    return chosen.item.id;
}

/// Opens a fuzzy-filterable session picker over `source`.
/// When `card_drawer` is true (and the terminal is at least 40×12), renders as
/// a centered floating card capped at 84 terminal columns; otherwise renders an
/// inline list. Returns a session path slice borrowed from `source`, or `null`
/// when canceled or when `source` is empty.
pub fn selectSession(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    source: anytype,
    th: theme.Theme,
    card_drawer: bool,
) !?[]const u8 {
    if (source.len == 0) {
        try output.writeStreamingAll(io, "No matching sessions found.\n");
        return null;
    }
    const SourceType = @TypeOf(source);
    const Adapter = struct {
        src: SourceType,
        fn item(ctx: *const anyopaque, idx: usize) select_list.Item {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const si = self.src.item(self.src.context, idx);
            return .{
                .id = si.label,
                .preview = si.preview,
                .search_text = si.preview,
                .is_active = si.is_active,
                .full_text = si.path,
            };
        }
    };
    const adapter = Adapter{ .src = source };
    const picked = try select_list.run(
        allocator,
        io,
        input_fd,
        output,
        queue,
        cancel,
        .{ .context = &adapter, .len = source.len, .active = source.active, .item = Adapter.item },
        .{
            .title = "Sessions",
            .title_hint = "  type to filter",
            .mode = .direct_filter,
            .footer_full = "Type to filter  Up/Down move  Enter resume  Esc cancel",
            .footer_medium = "Filter Up/Down Enter Esc",
            .footer_narrow = "Up/Down Enter Esc",
            .presentation = if (card_drawer) .drawer else .list,
            .primary_field = .id_first,
            .max_width = 84,
            .max_visible = 16,
        },
        th,
    );
    const chosen = picked orelse return null;
    return chosen.item.full_text;
}
