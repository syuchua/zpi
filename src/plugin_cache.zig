//! Private per-user catalog cache for first-party Zpi JS/TS plugins.
//! Enables on-demand (lazy) worker startup for unchanged plugins that do not
//! subscribe to `session_open`.
const std = @import("std");
const manifest_mod = @import("plugin_manifest");

const max_cache_bytes = 1024 * 1024;
const max_cached_entries = 64;

pub fn cacheFilePath(a: std.mem.Allocator, host_cwd: []const u8, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0) {
            if (std.mem.eql(u8, dir, "~") or std.mem.startsWith(u8, dir, "~/")) {
                const home = env.get("HOME") orelse return null;
                const expanded = if (dir.len == 1) home else try std.fs.path.join(a, &.{ home, dir[2..] });
                return try std.fs.path.join(a, &.{ expanded, "plugin-cache.json" });
            }
            const resolved = if (std.fs.path.isAbsolute(dir)) dir else try std.fs.path.join(a, &.{ host_cwd, dir });
            return try std.fs.path.join(a, &.{ resolved, "plugin-cache.json" });
        }
    }
    const home = env.get("HOME") orelse return null;
    return try std.fs.path.join(a, &.{ home, ".zpi", "agent", "plugin-cache.json" });
}

const Fingerprint = struct {
    manifest_mtime_ns: i128,
    manifest_size: u64,
    entry_mtime_ns: i128,
    entry_size: u64,
};

fn statFingerprint(io: std.Io, manifest: manifest_mod.Manifest) ?Fingerprint {
    if (manifest.manifest_path.len == 0 or manifest.entry.len == 0) return null;
    const dir = std.Io.Dir.cwd();
    const mstat = dir.statFile(io, manifest.manifest_path, .{}) catch return null;
    if (mstat.kind != .file) return null;
    const estat = dir.statFile(io, manifest.entry, .{}) catch return null;
    if (estat.kind != .file) return null;
    return .{
        .manifest_mtime_ns = mstat.mtime.nanoseconds,
        .manifest_size = mstat.size,
        .entry_mtime_ns = estat.mtime.nanoseconds,
        .entry_size = estat.size,
    };
}

pub const Store = struct {
    path: ?[]const u8 = null,
    entries: std.json.ObjectMap = .empty,
    dirty: bool = false,

    pub fn load(a: std.mem.Allocator, io: std.Io, host_cwd: []const u8, env: *const std.process.Environ.Map) Store {
        const path = (cacheFilePath(a, host_cwd, env) catch null) orelse return .{};
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_cache_bytes)) catch return .{ .path = path };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = false }) catch return .{ .path = path };
        if (parsed != .object) return .{ .path = path };
        const ver = parsed.object.get("version") orelse return .{ .path = path };
        const ver_ok = switch (ver) {
            .number_string => |s| std.mem.eql(u8, s, "1"),
            .integer => |n| n == 1,
            else => false,
        };
        if (!ver_ok) return .{ .path = path };
        const entries_val = parsed.object.get("entries") orelse return .{ .path = path };
        if (entries_val != .object) return .{ .path = path };
        return .{ .path = path, .entries = entries_val.object };
    }

    pub fn lookup(self: *const Store, io: std.Io, manifest: manifest_mod.Manifest) ?std.json.Value {
        const fp = statFingerprint(io, manifest) orelse return null;
        const record = self.entries.get(manifest.manifest_path) orelse return null;
        if (record != .object) return null;
        const obj = record.object;
        if (!strEq(obj.get("id"), manifest.id)) return null;
        if (!strEq(obj.get("version"), manifest.version)) return null;
        if (!strEq(obj.get("entryPath"), manifest.entry)) return null;
        if (int128Field(obj.get("manifestMtimeNs")) != fp.manifest_mtime_ns) return null;
        if (u64Field(obj.get("manifestSize")) != fp.manifest_size) return null;
        if (int128Field(obj.get("entryMtimeNs")) != fp.entry_mtime_ns) return null;
        if (u64Field(obj.get("entrySize")) != fp.entry_size) return null;
        const catalog = obj.get("catalog") orelse return null;
        if (catalog != .object) return null;
        return catalog;
    }

    pub fn put(self: *Store, a: std.mem.Allocator, io: std.Io, manifest: manifest_mod.Manifest, catalog: std.json.Value) void {
        const fp = statFingerprint(io, manifest) orelse return;
        if (self.entries.count() >= max_cached_entries and !self.entries.contains(manifest.manifest_path)) {
            self.entries = .empty;
        }
        var rec: std.json.ObjectMap = .empty;
        rec.put(a, "id", .{ .string = manifest.id }) catch return;
        rec.put(a, "version", .{ .string = manifest.version }) catch return;
        rec.put(a, "entryPath", .{ .string = manifest.entry }) catch return;
        const mtime_str = std.fmt.allocPrint(a, "{d}", .{fp.manifest_mtime_ns}) catch return;
        const msize_str = std.fmt.allocPrint(a, "{d}", .{fp.manifest_size}) catch return;
        const etime_str = std.fmt.allocPrint(a, "{d}", .{fp.entry_mtime_ns}) catch return;
        const esize_str = std.fmt.allocPrint(a, "{d}", .{fp.entry_size}) catch return;
        rec.put(a, "manifestMtimeNs", .{ .string = mtime_str }) catch return;
        rec.put(a, "manifestSize", .{ .number_string = msize_str }) catch return;
        rec.put(a, "entryMtimeNs", .{ .string = etime_str }) catch return;
        rec.put(a, "entrySize", .{ .number_string = esize_str }) catch return;
        rec.put(a, "catalog", catalog) catch return;
        self.entries.put(a, manifest.manifest_path, .{ .object = rec }) catch return;
        self.dirty = true;
    }

    pub fn save(self: *Store, a: std.mem.Allocator, io: std.Io) void {
        if (!self.dirty) return;
        const path = self.path orelse return;
        var root: std.json.ObjectMap = .empty;
        root.put(a, "version", .{ .integer = 1 }) catch return;
        root.put(a, "entries", .{ .object = self.entries }) catch return;
        const encoded = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }) catch return;
        const payload = std.fmt.allocPrint(a, "{s}\n", .{encoded}) catch return;
        if (payload.len > max_cache_bytes) return;
        if (std.fs.path.dirname(path)) |parent| {
            std.Io.Dir.cwd().createDirPath(io, parent) catch return;
        }
        var rand: [8]u8 = undefined;
        io.random(&rand);
        const tmp_path = std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ path, &rand }) catch return;
        const fd = std.posix.openat(
            std.Io.Dir.cwd().handle,
            tmp_path,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            0o600,
        ) catch return;
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        var ok = false;
        defer {
            file.close(io);
            if (!ok) std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        file.writeStreamingAll(io, payload) catch return;
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), path, io) catch return;
        ok = true;
        self.dirty = false;
    }
};

fn strEq(val: ?std.json.Value, expected: []const u8) bool {
    const v = val orelse return false;
    return v == .string and std.mem.eql(u8, v.string, expected);
}

fn int128Field(val: ?std.json.Value) ?i128 {
    const v = val orelse return null;
    return switch (v) {
        .string => |s| std.fmt.parseInt(i128, s, 10) catch null,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch null,
        .integer => |n| n,
        else => null,
    };
}

fn u64Field(val: ?std.json.Value) ?u64 {
    const v = val orelse return null;
    return switch (v) {
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        .string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

test "plugin catalog cache hits on unchanged files and invalidates on entry edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin.mjs", .data = "export default () => {};" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-plugin.json", .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"cached\",\"version\":\"1.0.0\",\"entry\":\"./plugin.mjs\"}" });
    const manifest = try manifest_mod.load(a, io, root, ".");

    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", root);

    var store = Store.load(a, io, root, &env);
    try std.testing.expect(store.lookup(io, manifest) == null);

    const sample = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[],\"commands\":[],\"hooks\":[]}", .{ .parse_numbers = false });
    store.put(a, io, manifest, sample);
    store.save(a, io);

    const reloaded = Store.load(a, io, root, &env);
    try std.testing.expect(reloaded.lookup(io, manifest) != null);

    // Editing plugin.mjs changes size/mtime and invalidates the cache entry.
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin.mjs", .data = "export default () => { /* updated */ };" });
    try std.testing.expect(reloaded.lookup(io, manifest) == null);
}
