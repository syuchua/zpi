//! Zpi-owned, versioned append-only JSONL sessions. This schema is not pi v3.
//! Parsed and appended messages live in the store arena until deinit. One
//! writer holds an exclusive advisory lock; writes use explicit file offsets.
const std = @import("std");
const model = @import("model");
const agent = @import("agent");
const compaction = @import("compaction");
const builtin = @import("builtin");

pub const max_session_bytes = 128 * 1024 * 1024;
pub const max_record_bytes = 8 * 1024 * 1024;

pub const CompactionView = struct {
    summary: []const u8,
    first_kept_id: ?[]const u8 = null,
    tokens_before: u64 = 0,
};

pub const EntryView = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    message: model.Message,
    compaction: ?CompactionView = null,
    branch_summary: ?BranchSummaryView = null,
};

pub const BranchSummaryView = struct {
    from_id: []const u8,
    summary: []const u8,
};

/// The caller supplies an arena for the synthetic message's content.
pub fn branchSummaryMessage(a: std.mem.Allocator, summary: []const u8) !model.Message {
    const text = try a.print("The following is a summary of a branch that this conversation came back from:\n\n<summary>\n{s}</summary>", .{summary});
    return .{ .role = .user, .content = try a.dupe(model.Content, &.{.{ .text = text }}) };
}

pub const SessionConfig = struct {
    provider: []const u8,
    model: []const u8,
    thinking: model.ThinkingLevel,
    explicit_thinking: bool = false,
};

const SessionConfigFile = struct {
    version: u32,
    session_path: []const u8,
    session_inode: u64,
    config: SessionConfig,
};

const Record = struct {
    type: enum { session, message, leaf, compaction, branch_summary, config, title },
    version: u32 = 1,
    format: []const u8 = "zpi",
    cwd: ?[]const u8 = null,
    id: ?[]const u8 = null,
    parent_id: ?[]const u8 = null,
    message: ?model.Message = null,
    summary: ?[]const u8 = null,
    first_kept_id: ?[]const u8 = null,
    tokens_before: ?u64 = null,
    from_id: ?[]const u8 = null,
    config: ?SessionConfig = null,
    title: ?[]const u8 = null,
};

fn messageVersion(message: model.Message) !u32 {
    try model.validateSystemCheckpoint(message);
    if (try model.validateMessageImages(message) > 0) return 3;
    return if (message.system_prompt_replace) 2 else 1;
}

/// Publish a linear transcript under a new path after all records are written.
pub fn writeTranscript(allocator: std.mem.Allocator, io: std.Io, path: []const u8, cwd: []const u8, messages: []const model.Message) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .permissions = .fromMode(0o600) });
    defer atomic.deinit(io);
    var offset: u64 = 0;
    try writeRecordAt(allocator, io, atomic.file, &offset, .{ .type = .session, .cwd = cwd });
    for (messages, 0..) |message, i| {
        const version = try messageVersion(message);
        var id: [16]u8 = undefined;
        var parent_id: [16]u8 = undefined;
        try writeRecordAt(allocator, io, atomic.file, &offset, .{
            .type = .message,
            .version = version,
            .id = try std.fmt.bufPrint(&id, "{x:0>16}", .{i + 1}),
            .parent_id = if (i == 0) null else try std.fmt.bufPrint(&parent_id, "{x:0>16}", .{i}),
            .message = message,
        });
    }
    try atomic.file.sync(io);
    try atomic.link(io);
}

fn writeRecordAt(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, offset: *u64, record: Record) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, record, .{ .emit_null_optional_fields = false });
    defer allocator.free(encoded);
    try checkRecordSize(encoded.len, offset.*);
    try file.writePositionalAll(io, encoded, offset.*);
    try file.writePositionalAll(io, "\n", offset.* + encoded.len);
    offset.* += encoded.len + 1;
}

fn checkRecordSize(len: usize, offset: u64) !void {
    if (len > max_record_bytes) return error.SessionRecordTooLarge;
    if (offset > max_session_bytes or len + 1 > max_session_bytes - offset) return error.SessionTooLarge;
}

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    file_path: ?[]const u8 = null,
    entries: std.ArrayList(EntryView) = .empty,
    id_index: std.StringHashMapUnmanaged(usize) = .empty,
    active_leaf: ?[]const u8 = null,
    cwd: []const u8 = "",
    next_id: u64 = 1,
    file: ?std.Io.File = null,
    pending_create: bool = false,
    write_offset: u64 = 0,
    file_inode: u64 = 0,
    corrupt_line: ?usize = null,
    failed: bool = false,
    session_config: ?SessionConfig = null,
    title: ?[]const u8 = null,

    pub fn memory(allocator: std.mem.Allocator, io: std.Io) Store {
        return .{ .allocator = allocator, .io = io, .arena = .init(allocator) };
    }
    /// Stage a fresh session path in memory without creating the file until a
    /// non-system conversation record is appended.
    pub fn deferred(allocator: std.mem.Allocator, io: std.Io, path: []const u8, cwd: []const u8) !Store {
        var store = memory(allocator, io);
        errdefer store.deinit();
        store.cwd = try store.arena.allocator().dupe(u8, cwd);
        store.file_path = try store.arena.allocator().dupe(u8, path);
        store.pending_create = true;
        return store;
    }
    /// Never truncate an existing session: creation must use a fresh path.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, path: []const u8, cwd: []const u8) !Store {
        var store = try deferred(allocator, io, path, cwd);
        errdefer store.deinit();
        try store.ensureMaterialized();
        return store;
    }
    pub fn ensureMaterialized(self: *Store) !void {
        if (self.failed) return error.SessionWriteFailed;
        if (!self.pending_create) return;
        const path = self.file_path orelse return;
        if (std.fs.path.dirname(path)) |parent| if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(self.io, parent);
        self.file = try std.Io.Dir.cwd().createFile(self.io, path, .{
            .read = true,
            .exclusive = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = .fromMode(0o600),
        });
        // Bind the sidecar identity before any record write refreshes it.
        self.file_inode = @intCast((try self.file.?.stat(self.io)).inode);
        try self.writeRecord(.{ .type = .session, .cwd = self.cwd });
        for (self.entries.items) |entry| {
            if (entry.branch_summary) |bs| {
                try self.writeRecord(.{ .type = .branch_summary, .id = entry.id, .parent_id = entry.parent_id, .from_id = bs.from_id, .summary = bs.summary });
            } else if (entry.compaction) |comp| {
                try self.writeRecord(.{ .type = .compaction, .version = 1, .id = entry.id, .parent_id = entry.parent_id, .summary = comp.summary, .first_kept_id = comp.first_kept_id, .tokens_before = comp.tokens_before });
            } else {
                try self.writeRecord(.{ .type = .message, .version = try messageVersion(entry.message), .id = entry.id, .parent_id = entry.parent_id, .message = entry.message });
            }
        }
        self.pending_create = false;
        errdefer self.failed = true;
        try self.refreshSessionConfigSidecar();
    }
    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Store {
        return openForWorkspace(allocator, io, path, null);
    }

    /// Validate and copy one bounded read of the source's complete records. The
    /// source writer can keep its lock because committed records are append-only.
    pub fn forkSnapshot(allocator: std.mem.Allocator, io: std.Io, source_path: []const u8, destination_path: []const u8) !void {
        if (std.mem.eql(u8, source_path, destination_path)) return error.SameSessionPath;
        var source = memory(allocator, io);
        defer source.deinit();
        const handle = try std.posix.openat(std.Io.Dir.cwd().handle, source_path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0);
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = true } };
        defer file.close(io);
        const metadata = try file.stat(io);
        if (metadata.kind != .file) return error.SessionNotRegularFile;
        if (metadata.size > max_session_bytes) return error.SessionTooLarge;
        source.file_inode = @intCast(metadata.inode);
        source.file_path = source_path;
        const bytes = try allocator.alloc(u8, @intCast(metadata.size));
        defer allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.SessionChanged;
        try source.parse(bytes);
        try source.loadSessionConfigSidecar();

        var target = try std.Io.Dir.cwd().createFileAtomic(io, destination_path, .{ .permissions = .fromMode(0o600) });
        defer target.deinit(io);
        var offset = source.write_offset;
        try target.file.writePositionalAll(io, bytes[0..@intCast(offset)], 0);
        // Embed the saved selection so the snapshot publishes as a single file.
        if (source.session_config) |config| try writeRecordAt(allocator, io, target.file, &offset, .{ .type = .config, .config = config });
        try target.file.sync(io);
        try target.link(io);
    }

    pub fn openForWorkspace(allocator: std.mem.Allocator, io: std.Io, path: []const u8, cwd: ?[]const u8) !Store {
        var store = memory(allocator, io);
        errdefer store.deinit();
        // Do not follow a session symlink or block while opening a FIFO swapped
        // into the selected path. Check the type before locking or reading.
        const handle = try std.posix.openat(std.Io.Dir.cwd().handle, path, .{
            .ACCMODE = .RDWR,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0);
        store.file = .{ .handle = handle, .flags = .{ .nonblocking = true } };
        const file = store.file.?;
        const metadata = try file.stat(io);
        if (metadata.kind != .file) return error.SessionNotRegularFile;
        store.file_inode = @intCast(metadata.inode);
        if (!try file.tryLock(io, .exclusive)) return error.SessionBusy;
        store.file_path = try store.arena.allocator().dupe(u8, path);
        const len = try file.length(io);
        if (len > max_session_bytes) return error.SessionTooLarge;
        const bytes = try allocator.alloc(u8, @intCast(len));
        defer allocator.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != len) return error.SessionChanged;
        try store.parse(bytes);
        if (cwd) |expected| {
            if (!std.fs.path.isAbsolute(store.cwd)) return error.SessionCwdMismatch;
            const normalized = try std.fs.path.resolveAlloc(allocator, &.{store.cwd});
            defer allocator.free(normalized);
            if (!std.mem.eql(u8, expected, normalized)) return error.SessionCwdMismatch;
        }
        try store.loadSessionConfigSidecar();
        // The newline commit marker excludes a torn final record.
        if (store.write_offset < len) try file.setLength(io, store.write_offset);
        return store;
    }
    pub fn deinit(self: *Store) void {
        if (self.file) |file| file.close(self.io);
        self.entries.deinit(self.allocator);
        self.id_index.deinit(self.allocator);
        self.clearSessionConfig();
        self.arena.deinit();
        self.* = undefined;
    }
    fn sessionConfigPath(self: *const Store, allocator: std.mem.Allocator) !?[]u8 {
        const path = self.file_path orelse return null;
        return try allocator.print("{s}.config.json", .{path});
    }

    fn loadSessionConfigSidecar(self: *Store) !void {
        const path = try self.sessionConfigPath(self.allocator) orelse return;
        defer self.allocator.free(path);
        const fd = std.posix.openat(std.Io.Dir.cwd().handle, path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return error.InvalidSessionConfig,
        };
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return error.InvalidSessionConfig;
        if (!privateConfigFile(file, stat) or stat.size > 4096) return error.InvalidSessionConfig;
        const bytes = try self.allocator.alloc(u8, @intCast(stat.size));
        defer self.allocator.free(bytes);
        if ((file.readPositionalAll(self.io, bytes, 0) catch return error.InvalidSessionConfig) != bytes.len) return error.InvalidSessionConfig;
        const parsed = std.json.parseFromSlice(SessionConfigFile, self.allocator, bytes, .{ .ignore_unknown_fields = false, .max_value_len = 4096 }) catch return error.InvalidSessionConfig;
        defer parsed.deinit();
        if (parsed.value.version != 1) return error.UnsupportedSessionConfigVersion;
        const session_path = self.file_path orelse return;
        if (self.file_inode == 0) return;
        if (!std.mem.eql(u8, parsed.value.session_path, session_path) or parsed.value.session_inode != self.file_inode) return;
        try self.updateSessionConfig(parsed.value.config, false);
    }

    fn privateConfigFile(file: std.Io.File, stat: std.Io.File.Stat) bool {
        if (stat.kind != .file or stat.nlink != 1 or stat.permissions.toMode() & 0o077 != 0) return false;
        if (comptime builtin.os.tag == .linux) {
            var metadata: std.os.linux.Statx = undefined;
            const rc = std.os.linux.statx(file.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .UID = true }, &metadata);
            return rc == 0 and metadata.mask.UID and metadata.uid == std.os.linux.geteuid();
        }
        if (comptime builtin.os.tag == .macos or builtin.os.tag.isBSD()) {
            var metadata: std.c.Stat = undefined;
            return std.c.fstat(file.handle, &metadata) == 0 and metadata.uid == std.c.geteuid();
        }
        return false;
    }

    fn clearSessionConfig(self: *Store) void {
        if (self.session_config) |config| {
            self.allocator.free(config.provider);
            self.allocator.free(config.model);
        }
        self.session_config = null;
    }

    pub fn setSessionConfig(self: *Store, config: SessionConfig) !void {
        if (self.failed) return error.SessionWriteFailed;
        try self.updateSessionConfig(config, true);
    }

    fn updateSessionConfig(self: *Store, config: SessionConfig, persist: bool) !void {
        for ([_][]const u8{ config.provider, config.model }) |id| {
            if (id.len == 0 or id.len > 1024 or std.mem.indexOfScalar(u8, id, 0) != null or !std.unicode.utf8ValidateSlice(id)) return error.InvalidSessionConfig;
        }
        if (self.session_config) |previous| {
            if (previous.thinking == config.thinking and previous.explicit_thinking == config.explicit_thinking and
                std.mem.eql(u8, previous.provider, config.provider) and std.mem.eql(u8, previous.model, config.model)) return;
        }
        var owned = config;
        owned.provider = try self.allocator.dupe(u8, config.provider);
        errdefer self.allocator.free(owned.provider);
        owned.model = try self.allocator.dupe(u8, config.model);
        errdefer self.allocator.free(owned.model);
        self.clearSessionConfig();
        self.session_config = owned;
        // The session record file is created lazily, so the sidecar is the only
        // durable copy of the config until the first record is written.
        if (persist) try self.refreshSessionConfigSidecar();
    }

    fn refreshSessionConfigSidecar(self: *Store) !void {
        // The sidecar is bound to one inode, so it is only meaningful once the
        // record file exists. Before that the config lives in memory and is
        // written together with the first record.
        if (self.file_inode == 0) return;
        if (self.session_config) |config| try self.writeSessionConfigSidecar(config);
    }

    fn writeSessionConfigSidecar(self: *Store, config: SessionConfig) !void {
        const path = try self.sessionConfigPath(self.allocator) orelse return;
        defer self.allocator.free(path);
        var atomic = try std.Io.Dir.cwd().createFileAtomic(self.io, path, .{ .permissions = .fromMode(0o600), .replace = true });
        defer atomic.deinit(self.io);
        const session_path = self.file_path orelse return;
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, SessionConfigFile{ .version = 1, .session_path = session_path, .session_inode = self.file_inode, .config = config }, .{});
        defer self.allocator.free(encoded);
        if (encoded.len + 1 > 4096) return error.InvalidSessionConfig;
        try atomic.file.writePositionalAll(self.io, encoded, 0);
        try atomic.file.writePositionalAll(self.io, "\n", encoded.len);
        try atomic.file.sync(self.io);
        try atomic.replace(self.io);
    }

    pub fn appendMessage(self: *Store, message: model.Message) ![]const u8 {
        if (self.failed) return error.SessionWriteFailed;
        if (self.next_id == std.math.maxInt(u64)) return error.SessionIdExhausted;
        const a = self.arena.allocator();
        const id = try std.fmt.allocPrint(a, "{x:0>16}", .{self.next_id});
        const version = try messageVersion(message);
        const owned = try agent.cloneMessage(a, message);
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        try self.id_index.ensureUnusedCapacity(self.allocator, 1);
        if (owned.role != .system) try self.ensureMaterialized();
        try self.writeRecord(.{ .type = .message, .version = version, .id = id, .parent_id = self.active_leaf, .message = owned });
        self.entries.appendAssumeCapacity(.{ .id = id, .parent_id = self.active_leaf, .message = owned });
        self.id_index.putAssumeCapacityNoClobber(id, self.entries.items.len - 1);
        self.next_id += 1;
        self.active_leaf = id;
        return id;
    }
    pub fn appendCompaction(self: *Store, summary: []const u8, first_kept_id: ?[]const u8, tokens_before: u64) ![]const u8 {
        if (self.failed) return error.SessionWriteFailed;
        if (self.next_id == std.math.maxInt(u64)) return error.SessionIdExhausted;
        if (summary.len == 0 or !std.unicode.utf8ValidateSlice(summary)) return error.InvalidCompactionSummary;
        if (first_kept_id) |kept| {
            if (self.find(kept) == null) return error.UnknownSessionEntry;
        }
        const a = self.arena.allocator();
        const id = try std.fmt.allocPrint(a, "{x:0>16}", .{self.next_id});
        const owned_summary = try a.dupe(u8, summary);
        const owned_kept = if (first_kept_id) |k| try a.dupe(u8, k) else null;
        const formatted = try compaction.formatSummaryUserText(a, owned_summary);
        const content = try a.dupe(model.Content, &.{.{ .text = formatted }});
        const synthetic = model.Message{ .role = .user, .content = content };
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        try self.id_index.ensureUnusedCapacity(self.allocator, 1);
        try self.ensureMaterialized();
        try self.writeRecord(.{
            .type = .compaction,
            .version = 1,
            .id = id,
            .parent_id = self.active_leaf,
            .summary = owned_summary,
            .first_kept_id = owned_kept,
            .tokens_before = tokens_before,
        });
        self.entries.appendAssumeCapacity(.{
            .id = id,
            .parent_id = self.active_leaf,
            .message = synthetic,
            .compaction = .{ .summary = owned_summary, .first_kept_id = owned_kept, .tokens_before = tokens_before },
        });
        self.id_index.putAssumeCapacityNoClobber(id, self.entries.items.len - 1);
        self.next_id += 1;
        self.active_leaf = id;
        return id;
    }

    pub fn branch(self: *Store, target: []const u8) !void {
        const index = self.find(target) orelse return error.UnknownSessionEntry;
        return self.setLeaf(self.entries.items[index].id);
    }

    /// Switch and attach a summary in one append, so interruption cannot
    /// commit a leaf change while losing the summary intended for that branch.
    pub fn branchWithSummary(self: *Store, target: []const u8, summary: []const u8) ![]const u8 {
        if (self.failed) return error.SessionWriteFailed;
        if (self.next_id == std.math.maxInt(u64)) return error.SessionIdExhausted;
        if (std.mem.trim(u8, summary, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(summary)) return error.InvalidBranchSummary;
        const from_id = self.active_leaf orelse return error.UnknownSessionEntry;
        const target_index = self.find(target) orelse return error.UnknownSessionEntry;
        const parent_id = self.entries.items[target_index].id;
        if (std.mem.eql(u8, from_id, parent_id)) return error.SameSessionEntry;
        const a = self.arena.allocator();
        const id = try a.print("{x:0>16}", .{self.next_id});
        const owned_summary = try a.dupe(u8, summary);
        const entry = EntryView{
            .id = id,
            .parent_id = parent_id,
            .message = try branchSummaryMessage(a, owned_summary),
            .branch_summary = .{ .from_id = from_id, .summary = owned_summary },
        };
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        try self.id_index.ensureUnusedCapacity(self.allocator, 1);
        try self.ensureMaterialized();
        try self.writeRecord(.{ .type = .branch_summary, .id = id, .parent_id = parent_id, .from_id = from_id, .summary = owned_summary });
        self.entries.appendAssumeCapacity(entry);
        self.id_index.putAssumeCapacityNoClobber(id, self.entries.items.len - 1);
        self.next_id += 1;
        self.active_leaf = id;
        return id;
    }

    /// Entries on the old branch after the common ancestor, in chronological order.
    pub fn departedPath(self: *const Store, a: std.mem.Allocator, target: []const u8) ![]EntryView {
        const prior = try self.activePath(a);
        defer a.free(prior);
        const destination = try self.pathFrom(a, target);
        defer a.free(destination);
        var common: usize = 0;
        while (common < @min(prior.len, destination.len) and std.mem.eql(u8, prior[common].id, destination[common].id)) : (common += 1) {}
        return a.dupe(EntryView, prior[common..]);
    }

    pub fn entryIndex(self: *const Store, id: []const u8) ?usize {
        return self.find(id);
    }

    /// Record the active tip, including null to return to an empty root. Entries
    /// remain append-only; rollback changes only which branch supplies context.
    pub fn setLeaf(self: *Store, target: ?[]const u8) !void {
        const path = try self.pathFrom(self.allocator, target);
        defer self.allocator.free(path);
        try self.ensureMaterialized();
        try self.writeRecord(.{ .type = .leaf, .id = target });
        self.active_leaf = if (target) |id| self.entries.items[self.find(id).?].id else null;
    }

    pub fn setTitle(self: *Store, raw_title: []const u8) ![]const u8 {
        if (self.failed) return error.SessionWriteFailed;
        const trimmed = std.mem.trim(u8, raw_title, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > 160) return error.InvalidSessionTitle;
        if (!std.unicode.utf8ValidateSlice(trimmed) or std.mem.indexOfAny(u8, trimmed, "\r\n\x00") != null) {
            return error.InvalidSessionTitle;
        }
        const owned = try self.arena.allocator().dupe(u8, trimmed);
        try self.ensureMaterialized();
        try self.writeRecord(.{ .type = .title, .title = owned });
        self.title = owned;
        return owned;
    }
    pub fn activePath(self: *const Store, allocator: std.mem.Allocator) ![]EntryView {
        return self.pathFrom(allocator, self.active_leaf);
    }
    pub fn projectedActivePath(self: *const Store, allocator: std.mem.Allocator) ![]EntryView {
        return self.projectedPathFrom(allocator, self.active_leaf);
    }
    /// Projects the active branch up to `target`, applying the latest active
    /// compaction entry while preserving the latest system prompt checkpoint.
    pub fn projectedPathFrom(self: *const Store, allocator: std.mem.Allocator, target: ?[]const u8) ![]EntryView {
        const raw = try self.pathFrom(allocator, target);
        var comp_idx: ?usize = null;
        for (raw, 0..) |entry, idx| {
            if (entry.compaction != null) comp_idx = idx;
        }
        const cidx = comp_idx orelse return raw;
        defer allocator.free(raw);
        const comp = raw[cidx].compaction.?;
        const first_kept_idx = if (comp.first_kept_id) |kept_id| blk: {
            if (std.mem.eql(u8, kept_id, raw[cidx].id)) break :blk cidx;
            var found: ?usize = null;
            for (raw[0..cidx], 0..) |entry, idx| {
                if (std.mem.eql(u8, entry.id, kept_id)) {
                    found = idx;
                    break;
                }
            }
            break :blk found orelse return error.InvalidCompactionRange;
        } else cidx;

        var latest_sys: ?usize = null;
        for (raw[0..cidx], 0..) |entry, idx| {
            if (entry.message.role == .system) latest_sys = idx;
        }
        var out: std.ArrayList(EntryView) = .empty;
        errdefer out.deinit(allocator);
        if (latest_sys) |sidx| try out.append(allocator, raw[sidx]);
        try out.append(allocator, raw[cidx]);
        for (raw[first_kept_idx..cidx]) |entry| {
            if (entry.message.role == .system or entry.compaction != null) continue;
            try out.append(allocator, entry);
        }
        for (raw[cidx + 1 ..]) |entry| {
            try out.append(allocator, entry);
        }
        return out.toOwnedSlice(allocator);
    }
    /// Inspect a proposed branch before committing the active-leaf record.
    pub fn pathFrom(self: *const Store, allocator: std.mem.Allocator, target: ?[]const u8) ![]EntryView {
        if (target) |id| _ = self.find(id) orelse return error.UnknownSessionEntry;
        var reverse: std.ArrayList(EntryView) = .empty;
        errdefer reverse.deinit(allocator);
        var cursor = target;
        while (cursor) |id| {
            const index = self.find(id) orelse return error.CorruptSession;
            const entry = self.entries.items[index];
            try reverse.append(allocator, entry);
            cursor = entry.parent_id;
            if (reverse.items.len > self.entries.items.len) return error.SessionCycle;
        }
        std.mem.reverse(EntryView, reverse.items);
        return reverse.toOwnedSlice(allocator);
    }
    fn find(self: *const Store, id: []const u8) ?usize {
        return self.id_index.get(id);
    }
    fn writeRecord(self: *Store, record: Record) !void {
        if (self.failed) return error.SessionWriteFailed;
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, record, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(encoded);
        try self.writeEncodedRecord(encoded);
    }
    fn writeEncodedRecord(self: *Store, encoded: []const u8) !void {
        if (self.failed) return error.SessionWriteFailed;
        const file = self.file orelse return;
        try checkRecordSize(encoded.len, self.write_offset);
        const line = try std.mem.concat(self.allocator, u8, &.{ encoded, "\n" });
        defer self.allocator.free(line);
        errdefer self.failed = true;
        try file.writePositionalAll(self.io, line, self.write_offset);
        try file.sync(self.io);
        self.write_offset += line.len;
        if (!self.pending_create and self.file_path != null) try self.refreshSessionConfigSidecar();
    }
    fn parse(self: *Store, bytes: []const u8) !void {
        var offset: usize = 0;
        var line_no: usize = 0;
        var header_seen = false;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        while (offset < bytes.len) {
            _ = scratch.reset(.retain_capacity);
            const lf = std.mem.indexOfScalarPos(u8, bytes, offset, '\n') orelse break;
            line_no += 1;
            self.corrupt_line = line_no;
            const line = std.mem.trimEnd(u8, bytes[offset..lf], "\r");
            if (line.len > max_record_bytes) return error.SessionRecordTooLarge;
            const record = std.json.parseFromSliceLeaky(Record, scratch.allocator(), line, .{
                .max_value_len = max_record_bytes,
                .parse_numbers = false,
            }) catch return error.CorruptSessionEntry;
            if (!std.mem.eql(u8, record.format, "zpi")) return error.UnsupportedSessionVersion;
            switch (record.type) {
                .session, .leaf, .compaction, .branch_summary, .config, .title => if (record.version != 1) return error.UnsupportedSessionVersion,
                .message => {
                    if (record.version < 1 or record.version > 3) return error.UnsupportedSessionVersion;
                    const message = record.message orelse return error.InvalidSessionEntry;
                    if (message.system_prompt_replace != (record.version == 2)) return error.UnsupportedSystemPromptCheckpointVersion;
                    if (try messageVersion(message) != record.version) return error.UnsupportedImageSessionVersion;
                },
            }
            switch (record.type) {
                .session => {
                    if (header_seen or line_no != 1 or record.cwd == null) return error.InvalidSessionHeader;
                    self.cwd = try self.arena.allocator().dupe(u8, record.cwd.?);
                    header_seen = true;
                },
                .message => {
                    if (!header_seen) return error.MissingSessionHeader;
                    const id = record.id orelse return error.InvalidSessionEntry;
                    if (self.find(id) != null) return error.DuplicateSessionEntry;
                    const number = std.fmt.parseInt(u64, id, 16) catch return error.InvalidSessionEntry;
                    if (number == std.math.maxInt(u64)) return error.SessionIdExhausted;
                    if (record.parent_id) |parent| if (self.find(parent) == null) return error.UnknownParentEntry;
                    const a = self.arena.allocator();
                    const restored_message = try agent.cloneMessage(a, record.message orelse return error.InvalidSessionEntry);
                    const entry = EntryView{
                        .id = try a.dupe(u8, id),
                        .parent_id = if (record.parent_id) |p| try a.dupe(u8, p) else null,
                        .message = restored_message,
                    };
                    try self.entries.ensureUnusedCapacity(self.allocator, 1);
                    try self.id_index.ensureUnusedCapacity(self.allocator, 1);
                    self.entries.appendAssumeCapacity(entry);
                    self.id_index.putAssumeCapacityNoClobber(entry.id, self.entries.items.len - 1);
                    self.active_leaf = entry.id;
                    self.next_id = @max(self.next_id, number + 1);
                },
                .compaction => {
                    if (!header_seen) return error.MissingSessionHeader;
                    const id = record.id orelse return error.InvalidSessionEntry;
                    if (self.find(id) != null) return error.DuplicateSessionEntry;
                    const number = std.fmt.parseInt(u64, id, 16) catch return error.InvalidSessionEntry;
                    if (number == std.math.maxInt(u64)) return error.SessionIdExhausted;
                    if (record.parent_id) |parent| if (self.find(parent) == null) return error.UnknownParentEntry;
                    const summary = record.summary orelse return error.InvalidSessionEntry;
                    if (summary.len == 0 or !std.unicode.utf8ValidateSlice(summary)) return error.InvalidSessionEntry;
                    if (record.first_kept_id) |kept| {
                        if (!std.mem.eql(u8, kept, id) and self.find(kept) == null) return error.InvalidCompactionRange;
                    }
                    const a = self.arena.allocator();
                    const owned_summary = try a.dupe(u8, summary);
                    const owned_kept = if (record.first_kept_id) |k| try a.dupe(u8, k) else null;
                    const formatted = try compaction.formatSummaryUserText(a, owned_summary);
                    const content = try a.dupe(model.Content, &.{.{ .text = formatted }});
                    const entry = EntryView{
                        .id = try a.dupe(u8, id),
                        .parent_id = if (record.parent_id) |p| try a.dupe(u8, p) else null,
                        .message = .{ .role = .user, .content = content },
                        .compaction = .{
                            .summary = owned_summary,
                            .first_kept_id = owned_kept,
                            .tokens_before = record.tokens_before orelse 0,
                        },
                    };
                    try self.entries.ensureUnusedCapacity(self.allocator, 1);
                    try self.id_index.ensureUnusedCapacity(self.allocator, 1);
                    self.entries.appendAssumeCapacity(entry);
                    self.id_index.putAssumeCapacityNoClobber(entry.id, self.entries.items.len - 1);
                    self.active_leaf = entry.id;
                    self.next_id = @max(self.next_id, number + 1);
                },
                .branch_summary => {
                    if (!header_seen) return error.MissingSessionHeader;
                    const id = record.id orelse return error.InvalidSessionEntry;
                    if (self.find(id) != null) return error.DuplicateSessionEntry;
                    const number = std.fmt.parseInt(u64, id, 16) catch return error.InvalidSessionEntry;
                    if (number == std.math.maxInt(u64)) return error.SessionIdExhausted;
                    const parent = self.find(record.parent_id orelse return error.InvalidSessionEntry) orelse return error.UnknownParentEntry;
                    const from = self.find(record.from_id orelse return error.InvalidSessionEntry) orelse return error.InvalidSessionEntry;
                    const old_leaf = self.active_leaf orelse return error.InvalidSessionEntry;
                    if (parent == from or !std.mem.eql(u8, self.entries.items[from].id, old_leaf)) return error.InvalidSessionEntry;
                    const summary = record.summary orelse return error.InvalidSessionEntry;
                    if (std.mem.trim(u8, summary, " \t\r\n").len == 0 or !std.unicode.utf8ValidateSlice(summary)) return error.InvalidSessionEntry;
                    const entry = EntryView{
                        .id = try self.arena.allocator().dupe(u8, id),
                        .parent_id = self.entries.items[parent].id,
                        .message = try branchSummaryMessage(self.arena.allocator(), summary),
                        .branch_summary = .{ .from_id = self.entries.items[from].id, .summary = try self.arena.allocator().dupe(u8, summary) },
                    };
                    try self.entries.ensureUnusedCapacity(self.allocator, 1);
                    try self.id_index.ensureUnusedCapacity(self.allocator, 1);
                    self.entries.appendAssumeCapacity(entry);
                    self.id_index.putAssumeCapacityNoClobber(entry.id, self.entries.items.len - 1);
                    self.active_leaf = entry.id;
                    self.next_id = @max(self.next_id, number + 1);
                },
                // Read the development format introduced before sidecars.
                .config => {
                    if (!header_seen) return error.MissingSessionHeader;
                    try self.updateSessionConfig(record.config orelse return error.InvalidSessionConfig, false);
                },
                .title => {
                    if (!header_seen) return error.MissingSessionHeader;
                    const t = record.title orelse return error.InvalidSessionEntry;
                    if (t.len == 0 or t.len > 160 or !std.unicode.utf8ValidateSlice(t)) return error.InvalidSessionEntry;
                    self.title = try self.arena.allocator().dupe(u8, t);
                },
                .leaf => {
                    if (!header_seen) return error.MissingSessionHeader;
                    if (record.id) |id| {
                        const index = self.find(id) orelse return error.UnknownSessionEntry;
                        self.active_leaf = self.entries.items[index].id;
                    } else {
                        self.active_leaf = null;
                    }
                },
            }
            offset = lf + 1;
            self.write_offset = offset;
        }
        if (!header_seen) return error.MissingSessionHeader;
        self.corrupt_line = null;
    }
};
