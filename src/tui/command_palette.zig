//! Searchable second-level menus for interactive commands.
const std = @import("std");
const agent = @import("agent");
const select_list = @import("components/select_list.zig");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");

const InputQueue = terminal.InputQueue;

pub const MenuItem = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8 = "",
};

pub fn selectMenu(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    title: []const u8,
    entries: []const MenuItem,
    th: theme.Theme,
    card_drawer: bool,
) !?[]const u8 {
    return selectMenuActive(allocator, io, input_fd, output, queue, cancel, title, entries, th, null, card_drawer);
}

pub fn selectMenuActive(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    title: []const u8,
    entries: []const MenuItem,
    th: theme.Theme,
    active_index: ?usize,
    card_drawer: bool,
) !?[]const u8 {
    const Adapter = struct {
        entries: []const MenuItem,
        active: ?usize,

        fn item(ctx: *const anyopaque, idx: usize) select_list.Item {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            const entry = self.entries[idx];
            const is_active = if (self.active) |active| active == idx else false;
            return .{ .id = entry.id, .role = entry.label, .preview = entry.description, .search_text = entry.label, .is_active = is_active };
        }
    };
    const adapter = Adapter{ .entries = entries, .active = active_index };
    const picked = try select_list.run(
        allocator,
        io,
        input_fd,
        output,
        queue,
        cancel,
        .{ .context = &adapter, .len = entries.len, .active = active_index, .initial_selection = active_index orelse 0, .item = Adapter.item },
        .{
            .title = title,
            .title_hint = "  type to filter",
            .mode = .direct_filter,
            .footer_full = "Up/Down move  Enter select  Esc cancel",
            .footer_medium = "Up/Down Enter Esc",
            .footer_narrow = "Up/Down Enter Esc",
            .max_visible = 12,
            .presentation = if (card_drawer) .drawer else .list,
        },
        th,
    );
    const chosen = picked orelse return null;
    return chosen.item.id;
}

pub fn indexForId(entries: []const MenuItem, id: []const u8) ?usize {
    for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.id, id)) return index;
    }
    return null;
}

pub const security = [_]MenuItem{
    .{ .id = "status", .label = "Current security status", .description = "Show active policy, sandbox, network, and environment isolation" },
    .{ .id = "full-access", .label = "Enable Full Access…", .description = "Disable sandbox and inherit the child environment for this process" },
    .{ .id = "sandbox", .label = "Sandbox settings…", .description = "Choose workspace-write, read-only, or disabled sandbox" },
    .{ .id = "secure", .label = "Secure policy", .description = "Startup policy. Requires an audit log and a restart to change" },
    .{ .id = "compatibility", .label = "Compatibility policy", .description = "Startup policy. Use --security compatibility or settings.json" },
};

pub const settings = [_]MenuItem{
    .{ .id = "general", .label = "General settings", .description = "Show current configuration and settings file" },
    .{ .id = "auth", .label = "Provider authentication", .description = "Show credential and OAuth status" },
    .{ .id = "plugins", .label = "Plugins", .description = "Show loaded plugins and their status" },
    .{ .id = "security", .label = "Security", .description = "Review active security policy and sandbox settings" },
};

pub const auth = [_]MenuItem{
    .{ .id = "status", .label = "Authentication status", .description = "Show configured credentials and OAuth logins" },
    .{ .id = "login", .label = "Log in to a provider…", .description = "Choose a provider and start OAuth login" },
    .{ .id = "logout", .label = "Log out of a provider…", .description = "Choose a provider and remove its OAuth login" },
};

pub const sandbox = [_]MenuItem{
    .{ .id = "status", .label = "Show sandbox status" },
    .{ .id = "mode workspace-write", .label = "Workspace write", .description = "Allow writes in the workspace and configured paths" },
    .{ .id = "mode workspace-write --save", .label = "Workspace write · save default", .description = "Set workspace-write and save it in settings.json" },
    .{ .id = "mode read-only", .label = "Read only", .description = "Allow reads while denying filesystem writes" },
    .{ .id = "mode read-only --save", .label = "Read only · save default", .description = "Set read-only and save it in settings.json" },
    .{ .id = "off", .label = "Disable sandbox…", .description = "Allow tools to access paths outside the workspace" },
};

fn sandboxIndexForMode(mode: []const u8) ?usize {
    const id = if (std.mem.eql(u8, mode, "workspace-write"))
        "mode workspace-write"
    else if (std.mem.eql(u8, mode, "read-only"))
        "mode read-only"
    else
        "status";
    return indexForId(&sandbox, id);
}

test "sandbox menu highlights the effective mode" {
    try std.testing.expectEqual(@as(?usize, 1), sandboxIndexForMode("workspace-write"));
    try std.testing.expectEqual(@as(?usize, 3), sandboxIndexForMode("read-only"));
    try std.testing.expectEqual(@as(?usize, 0), sandboxIndexForMode("off"));
}

pub const full_access_confirmation = [_]MenuItem{
    .{ .id = "cancel", .label = "Cancel", .description = "Keep the current security settings" },
    .{ .id = "enable", .label = "Enable Full Access", .description = "Equivalent to --security compatibility --sandbox off --env-isolation inherit" },
};

pub const sandbox_confirmation = [_]MenuItem{
    .{ .id = "cancel", .label = "Cancel", .description = "Keep the current sandbox" },
    .{ .id = "off", .label = "Disable sandbox", .description = "This reduces filesystem confinement for the current session" },
};

test "settings menus resolve their current choice to a source index" {
    try std.testing.expectEqual(@as(?usize, 4), indexForId(&thinking, "high"));
    try std.testing.expectEqual(@as(?usize, 2), indexForId(&plan, "on"));
    try std.testing.expectEqual(@as(?usize, 2), indexForId(&context, "mode auto"));
    try std.testing.expectEqual(@as(?usize, 4), indexForId(&themes, "nord"));
    try std.testing.expectEqual(@as(?usize, 2), indexForId(&auth, "logout"));
    try std.testing.expectEqual(@as(?usize, 3), indexForId(&settings, "security"));
    try std.testing.expectEqual(@as(?usize, null), indexForId(&thinking, "bogus"));
}

pub const thinking = [_]MenuItem{
    .{ .id = "off", .label = "Off", .description = "Disable extended reasoning" },
    .{ .id = "minimal", .label = "Minimal", .description = "Use the lowest available reasoning budget" },
    .{ .id = "low", .label = "Low", .description = "Light reasoning" },
    .{ .id = "medium", .label = "Medium", .description = "Balanced reasoning" },
    .{ .id = "high", .label = "High", .description = "More reasoning for complex tasks" },
    .{ .id = "xhigh", .label = "Extra high", .description = "Extended reasoning budget" },
    .{ .id = "max", .label = "Maximum", .description = "Highest available reasoning budget" },
};

pub const plan = [_]MenuItem{
    .{ .id = "status", .label = "Show Plan Mode status", .description = "Check whether tools are currently restricted to read-only planning" },
    .{ .id = "off", .label = "Disable Plan Mode", .description = "Restore the full tool set" },
    .{ .id = "on", .label = "Enable Plan Mode", .description = "Restrict tools to read-only planning actions" },
};

pub const context = [_]MenuItem{
    .{ .id = "view", .label = "Context overview", .description = "Show token usage and context breakdown" },
    .{ .id = "mode", .label = "Context Mode status", .description = "Show current mode, threshold, and index statistics" },
    .{ .id = "mode auto", .label = "Context Mode · Auto", .description = "Compress eligible tool output automatically" },
    .{ .id = "mode on", .label = "Context Mode · On", .description = "Enable tool-output compression" },
    .{ .id = "mode off", .label = "Context Mode · Off", .description = "Disable tool-output compression" },
    .{ .id = "list", .label = "List indexed outputs", .description = "Inspect outputs currently stored in the context index" },
};

pub const themes = [_]MenuItem{
    .{ .id = "amber", .label = "Amber · this session", .description = "Obsidian × Zig Amber" },
    .{ .id = "amber --save", .label = "Amber · save default", .description = "Use this palette and save it in settings.json" },
    .{ .id = "default", .label = "Classic · this session", .description = "Classic Dark Cyan" },
    .{ .id = "default --save", .label = "Classic · save default", .description = "Use this palette and save it in settings.json" },
    .{ .id = "nord", .label = "Nord · this session", .description = "Arctic Nord" },
    .{ .id = "nord --save", .label = "Nord · save default", .description = "Use this palette and save it in settings.json" },
    .{ .id = "catppuccin", .label = "Catppuccin · this session", .description = "Catppuccin Mocha" },
    .{ .id = "catppuccin --save", .label = "Catppuccin · save default", .description = "Use this palette and save it in settings.json" },
};

pub const SecurityAction = union(enum) {
    status,
    full_access,
    sandbox: []const u8,
    startup_secure,
    startup_compatibility,
};

pub fn chooseSecurityAction(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    sandbox_mode: []const u8,
    th: theme.Theme,
    card_drawer: bool,
) !?SecurityAction {
    const action = (try selectMenu(allocator, io, input_fd, output, queue, cancel, "Security", &security, th, card_drawer)) orelse return null;
    if (std.mem.eql(u8, action, "sandbox")) {
        const selected = (try chooseSandboxAction(allocator, io, input_fd, output, queue, cancel, sandbox_mode, th, card_drawer)) orelse return null;
        return .{ .sandbox = selected };
    }
    if (std.mem.eql(u8, action, "full-access")) {
        const confirm = (try selectMenu(allocator, io, input_fd, output, queue, cancel, "Confirm Full Access", &full_access_confirmation, th, card_drawer)) orelse return null;
        if (!std.mem.eql(u8, confirm, "enable")) return null;
        return .full_access;
    }
    if (std.mem.eql(u8, action, "secure")) return .startup_secure;
    if (std.mem.eql(u8, action, "compatibility")) return .startup_compatibility;
    return .status;
}

pub fn chooseSandboxAction(
    allocator: std.mem.Allocator,
    io: std.Io,
    input_fd: std.Io.File.Handle,
    output: std.Io.File,
    queue: *InputQueue,
    cancel: ?agent.model.Cancel,
    active_mode: []const u8,
    th: theme.Theme,
    card_drawer: bool,
) !?[]const u8 {
    const action = (try selectMenuActive(allocator, io, input_fd, output, queue, cancel, "Sandbox", &sandbox, th, sandboxIndexForMode(active_mode), card_drawer)) orelse return null;
    if (!std.mem.eql(u8, action, "off")) return action;
    const confirm = (try selectMenu(allocator, io, input_fd, output, queue, cancel, "Confirm sandbox change", &sandbox_confirmation, th, card_drawer)) orelse return null;
    if (!std.mem.eql(u8, confirm, "off")) return null;
    return action;
}
