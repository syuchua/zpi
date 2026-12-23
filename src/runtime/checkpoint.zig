//! Bounded per-turn filesystem checkpoints for `/rewind`.
//!
//! Captures pre-mutation file snapshots right before `write` or `edit` modifies
//! a workspace file. Multiple edits to the same file within one turn keep the
//! original pre-turn state. Evicts oldest checkpoints when count or memory
//! bounds are reached so long sessions stay bounded.
const std = @import("std");

pub const max_checkpoints: usize = 24;
pub const max_file_bytes: usize = 2 * 1024 * 1024;
pub const max_total_bytes: usize = 16 * 1024 * 1024;

pub const FileSnapshot = struct {
    abs_path: []u8,
    rel_path: []u8,
    existed: bool,
    bytes: ?[]u8 = null,

    pub fn deinit(self: *FileSnapshot, gpa: std.mem.Allocator) void {
        gpa.free(self.abs_path);
        gpa.free(self.rel_path);
        if (self.bytes) |b| gpa.free(b);
        self.* = undefined;
    }
};

pub const Checkpoint = struct {
    id: usize,
    label: []u8,
    leaf_before: ?[]u8 = null,
    files: std.ArrayList(FileSnapshot) = .empty,
    total_bytes: usize = 0,
    skipped_large: usize = 0,

    pub fn deinit(self: *Checkpoint, gpa: std.mem.Allocator) void {
        gpa.free(self.label);
        if (self.leaf_before) |l| gpa.free(l);
        for (self.files.items) |*f| f.deinit(gpa);
        self.files.deinit(gpa);
        self.* = undefined;
    }
};

pub const RewindSummary = struct {
    checkpoints_undone: usize = 0,
    restored_files: usize = 0,
    deleted_files: usize = 0,
    target_id: usize = 0,
    target_leaf: ?[]u8 = null,

    pub fn deinit(self: *RewindSummary, gpa: std.mem.Allocator) void {
        if (self.target_leaf) |l| gpa.free(l);
        self.* = undefined;
    }
};

pub const Store = struct {
    next_id: usize = 1,
    total_bytes: usize = 0,
    checkpoints: std.ArrayList(Checkpoint) = .empty,
    pending: ?Checkpoint = null,

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        if (self.pending) |*p| p.deinit(gpa);
        for (self.checkpoints.items) |*cp| cp.deinit(gpa);
        self.checkpoints.deinit(gpa);
        self.* = .{};
    }

    pub fn clear(self: *Store, gpa: std.mem.Allocator) void {
        self.deinit(gpa);
    }

    pub fn count(self: *const Store) usize {
        return self.checkpoints.items.len;
    }

    pub fn beginTurn(self: *Store, gpa: std.mem.Allocator, raw_label: []const u8, leaf_before: ?[]const u8) !void {
        if (self.pending) |*old| {
            old.deinit(gpa);
            self.pending = null;
        }
        const trimmed = std.mem.trim(u8, raw_label, " \t\r\n");
        const nl = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
        const preview = trimmed[0..clippedUtf8(trimmed[0..nl], 72)];
        const label = try gpa.dupe(u8, if (preview.len > 0) preview else "(turn)");
        errdefer gpa.free(label);
        const leaf = if (leaf_before) |l| try gpa.dupe(u8, l) else null;
        self.pending = .{
            .id = self.next_id,
            .label = label,
            .leaf_before = leaf,
        };
    }

    /// Snapshot `raw_path` before a mutating tool (`write`/`edit`) runs.
    /// Idempotent per file within the active turn so original pre-turn bytes win.
    pub fn recordBeforeWrite(
        self: *Store,
        gpa: std.mem.Allocator,
        io: std.Io,
        workspace_root: []const u8,
        raw_path: []const u8,
    ) !void {
        const pending = if (self.pending) |*p| p else return;
        if (raw_path.len == 0 or std.mem.indexOfScalar(u8, raw_path, 0) != null) return;
        const abs_path = try std.fs.path.resolveAlloc(gpa, &.{ workspace_root, raw_path });
        errdefer gpa.free(abs_path);

        for (pending.files.items) |existing| {
            if (std.mem.eql(u8, existing.abs_path, abs_path)) {
                gpa.free(abs_path);
                return;
            }
        }

        const rel = computeRelLabel(workspace_root, abs_path);
        const rel_duped = try gpa.dupe(u8, rel);
        errdefer gpa.free(rel_duped);

        const stat = std.Io.Dir.cwd().statFile(io, abs_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                try pending.files.append(gpa, .{
                    .abs_path = abs_path,
                    .rel_path = rel_duped,
                    .existed = false,
                    .bytes = null,
                });
                return;
            },
            else => {
                gpa.free(rel_duped);
                gpa.free(abs_path);
                return;
            },
        };
        if (stat.kind != .file) {
            gpa.free(rel_duped);
            gpa.free(abs_path);
            return;
        }
        if (stat.size > max_file_bytes) {
            pending.skipped_large += 1;
            gpa.free(rel_duped);
            gpa.free(abs_path);
            return;
        }
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, abs_path, gpa, .limited(max_file_bytes)) catch {
            gpa.free(rel_duped);
            gpa.free(abs_path);
            return;
        };
        errdefer gpa.free(bytes);
        pending.total_bytes += bytes.len;
        try pending.files.append(gpa, .{
            .abs_path = abs_path,
            .rel_path = rel_duped,
            .existed = true,
            .bytes = bytes,
        });
    }

    pub fn commitTurn(self: *Store, gpa: std.mem.Allocator) void {
        var pending = self.pending orelse return;
        self.pending = null;
        if (pending.files.items.len == 0) {
            pending.deinit(gpa);
            return;
        }
        self.next_id += 1;
        self.total_bytes += pending.total_bytes;
        self.checkpoints.append(gpa, pending) catch {
            self.total_bytes -|= pending.total_bytes;
            pending.deinit(gpa);
            return;
        };
        while (self.checkpoints.items.len > max_checkpoints or (self.checkpoints.items.len > 1 and self.total_bytes > max_total_bytes)) {
            var oldest = self.checkpoints.orderedRemove(0);
            self.total_bytes -|= oldest.total_bytes;
            oldest.deinit(gpa);
        }
    }

    pub fn formatListAlloc(self: *const Store, a: std.mem.Allocator) ![]u8 {
        if (self.checkpoints.items.len == 0) {
            return a.dupe(u8, "No file checkpoints recorded in this process.\nNote: checkpoints only track in-process write/edit tool edits and are not persisted across /resume.\nAfter any turn that edits files, run `/rewind list`, then `/rewind last` or `/rewind <N>` (add `--branch` to also switch conversation branch).\n");
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.appendSlice(a, "File Checkpoints (newest last)\n\n");
        for (self.checkpoints.items) |cp| {
            try out.print(a, "  #{d}  {s}  ({d} file(s):", .{ cp.id, cp.label, cp.files.items.len });
            const show = @min(cp.files.items.len, 4);
            for (cp.files.items[0..show], 0..) |f, i| {
                try out.print(a, "{s}{s}{s}", .{ if (i == 0) " " else ", ", f.rel_path, if (!f.existed) " [new]" else "" });
            }
            if (cp.files.items.len > show) try out.print(a, ", +{d} more", .{cp.files.items.len - show});
            try out.appendSlice(a, ")\n");
        }
        try out.appendSlice(a, "\nRun `/rewind last` or `/rewind <N>` to restore files (add `--branch` to also switch conversation branch).\n");
        return out.toOwnedSlice(a);
    }

    pub fn rewindTo(self: *Store, gpa: std.mem.Allocator, io: std.Io, target_id_opt: ?usize) !RewindSummary {
        if (self.checkpoints.items.len == 0) return error.NoCheckpointsAvailable;
        const target_idx: usize = if (target_id_opt) |tid| blk: {
            for (self.checkpoints.items, 0..) |cp, i| {
                if (cp.id == tid) break :blk i;
            }
            return error.UnknownCheckpoint;
        } else self.checkpoints.items.len - 1;

        var summary: RewindSummary = .{
            .target_id = self.checkpoints.items[target_idx].id,
            .target_leaf = if (self.checkpoints.items[target_idx].leaf_before) |l| try gpa.dupe(u8, l) else null,
        };
        errdefer summary.deinit(gpa);

        while (self.checkpoints.items.len > target_idx) {
            var cp = self.checkpoints.pop().?;
            defer cp.deinit(gpa);
            self.total_bytes -|= cp.total_bytes;
            summary.checkpoints_undone += 1;

            // Restore files in reverse order of recording.
            var i = cp.files.items.len;
            while (i > 0) {
                i -= 1;
                const snap = cp.files.items[i];
                if (snap.existed) {
                    if (std.fs.path.dirname(snap.abs_path)) |parent| {
                        try std.Io.Dir.cwd().createDirPath(io, parent);
                    }
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = snap.abs_path, .data = snap.bytes.? });
                    summary.restored_files += 1;
                } else {
                    std.Io.Dir.cwd().deleteFile(io, snap.abs_path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => return err,
                    };
                    summary.deleted_files += 1;
                }
            }
        }
        return summary;
    }
};

fn computeRelLabel(root: []const u8, abs_path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, abs_path, root)) {
        const tail = abs_path[root.len..];
        if (tail.len > 1 and tail[0] == '/') return tail[1..];
    }
    return abs_path;
}

fn clippedUtf8(text: []const u8, limit: usize) usize {
    var len = @min(text.len, limit);
    while (len > 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
    return len;
}

test "checkpoint store snapshots pre-turn state, preserves original across multi-edits, and rewinds cleanly" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const existing_path = try std.fs.path.join(a, &.{ root, "a.txt" });
    defer a.free(existing_path);
    const created_path = try std.fs.path.join(a, &.{ root, "b.txt" });
    defer a.free(created_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = existing_path, .data = "v1\n" });

    var store: Store = .{};
    defer store.deinit(a);

    // Turn 1: edits a.txt twice and creates b.txt.
    try store.beginTurn(a, "Edit a and create b", "leaf-0");
    try store.recordBeforeWrite(a, io, root, "a.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = existing_path, .data = "v2\n" });
    try store.recordBeforeWrite(a, io, root, "a.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = existing_path, .data = "v3\n" });
    try store.recordBeforeWrite(a, io, root, "b.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = created_path, .data = "brand new\n" });
    store.commitTurn(a);
    try std.testing.expectEqual(@as(usize, 1), store.count());

    // Turn 2: modifies a.txt again.
    try store.beginTurn(a, "Edit a again", "leaf-1");
    try store.recordBeforeWrite(a, io, root, "a.txt");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = existing_path, .data = "v4\n" });
    store.commitTurn(a);
    try std.testing.expectEqual(@as(usize, 2), store.count());

    // Rewind last (#2) -> restores a.txt to v3, b.txt stays.
    var s2 = try store.rewindTo(a, io, null);
    defer s2.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), s2.checkpoints_undone);
    try std.testing.expectEqualStrings("leaf-1", s2.target_leaf.?);
    const after_s2 = try std.Io.Dir.cwd().readFileAlloc(io, existing_path, a, .limited(1024));
    defer a.free(after_s2);
    try std.testing.expectEqualStrings("v3\n", after_s2);

    // Rewind #1 -> restores a.txt to v1 and deletes created b.txt.
    var s1 = try store.rewindTo(a, io, 1);
    defer s1.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), s1.restored_files);
    try std.testing.expectEqual(@as(usize, 1), s1.deleted_files);
    const after_s1 = try std.Io.Dir.cwd().readFileAlloc(io, existing_path, a, .limited(1024));
    defer a.free(after_s1);
    try std.testing.expectEqualStrings("v1\n", after_s1);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, created_path, .{}));
}
