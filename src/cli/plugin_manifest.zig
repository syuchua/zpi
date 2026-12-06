const std = @import("std");

pub const max_plugins = 8;
const max_bytes = 32 * 1024;

pub const Manifest = struct {
    id: []const u8,
    version: []const u8,
    directory: []const u8,
    entry: []const u8,
    manifest_path: []const u8 = "",

    /// Returns the canonical absolute path to persist in user settings.json:
    /// the plugin directory when the manifest uses the standard `zpi-plugin.json`
    /// filename, or the canonical manifest file path for custom filenames (such
    /// as `typescript.json`).
    pub fn canonicalStoragePath(self: Manifest) []const u8 {
        if (self.manifest_path.len > 0 and !std.mem.eql(u8, std.fs.path.basename(self.manifest_path), "zpi-plugin.json")) {
            return self.manifest_path;
        }
        return self.directory;
    }
};

/// The caller supplies an invocation arena for the selected manifests.
pub fn loadAll(a: std.mem.Allocator, io: std.Io, cwd: []const u8, paths: []const []const u8) ![]const Manifest {
    return loadAllWithHome(a, io, cwd, null, paths);
}

pub fn loadAllWithHome(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, paths: []const []const u8) ![]const Manifest {
    if (paths.len > max_plugins) return error.TooManyPlugins;
    const manifests = try a.alloc(Manifest, paths.len);
    for (paths, manifests, 0..) |path, *out, index| {
        out.* = try loadWithHome(a, io, cwd, home, path);
        for (manifests[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, out.id)) return error.DuplicatePluginId;
        }
    }
    return manifests;
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 24 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    }
    return true;
}

fn validPath(path: []const u8) bool {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validEntry(path: []const u8) bool {
    if (!validPath(path) or path.len > 1024 or std.fs.path.isAbsolute(path)) return false;
    if (!std.mem.endsWith(u8, path, ".mjs") and !std.mem.endsWith(u8, path, ".mts")) return false;
    if (std.mem.findScalar(u8, path, '\\') != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
    }
    var index: usize = 0;
    while (index + 2 < path.len) : (index += 1) {
        if (path[index] != '%') continue;
        const byte = std.fmt.parseInt(u8, path[index + 1 ..][0..2], 16) catch continue;
        if (byte == '/' or byte == '\\') return false;
    }
    return true;
}

pub fn load(a: std.mem.Allocator, io: std.Io, cwd: []const u8, input: []const u8) !Manifest {
    return loadWithHome(a, io, cwd, null, input);
}

pub fn loadWithHome(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, input: []const u8) !Manifest {
    if (!validPath(input)) return error.InvalidPluginManifest;
    const dir = std.Io.Dir.cwd();
    const expanded = if (std.mem.eql(u8, input, "~") or std.mem.startsWith(u8, input, "~/")) blk: {
        const home_dir = home orelse return error.MissingHome;
        if (input.len == 1) break :blk home_dir;
        break :blk try std.fs.path.join(a, &.{ home_dir, input[2..] });
    } else input;
    const path = if (std.fs.path.isAbsolute(expanded)) expanded else try std.fs.path.join(a, &.{ cwd, expanded });
    const stat = try dir.statFile(io, path, .{});
    const candidate = if (stat.kind == .directory) try std.fs.path.join(a, &.{ path, "zpi-plugin.json" }) else path;
    const canonical = try dir.realPathFileAlloc(io, candidate, a);
    const directory = std.fs.path.dirname(canonical) orelse return error.InvalidPluginManifest;
    const fd = try std.posix.openat(dir.handle, canonical, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const metadata = try file.stat(io);
    if (metadata.kind != .file) return error.InvalidPluginManifest;
    if (metadata.size > max_bytes) return error.PluginManifestTooLarge;
    var storage: [max_bytes + 1]u8 = undefined;
    const size = try file.readPositionalAll(io, &storage, 0);
    if (size > max_bytes) return error.PluginManifestTooLarge;
    if (!std.unicode.utf8ValidateSlice(storage[0..size])) return error.InvalidPluginManifest;
    const Raw = struct {
        manifestVersion: u32,
        apiMajor: u32,
        id: []const u8,
        version: []const u8,
        entry: []const u8,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, a, storage[0..size], .{ .allocate = .alloc_always, .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidPluginManifest,
    };
    if (raw.manifestVersion != 1 or raw.apiMajor != 1) return error.UnsupportedPluginVersion;
    if (!validName(raw.id) or raw.version.len > 64 or !validEntry(raw.entry)) return error.InvalidPluginManifest;
    _ = std.SemanticVersion.parse(raw.version) catch return error.InvalidPluginManifest;
    const entry_path = try std.fs.path.join(a, &.{ directory, raw.entry });
    const entry = try dir.realPathFileAlloc(io, entry_path, a);
    if (!validPath(entry) or !std.mem.startsWith(u8, entry, directory) or entry.len <= directory.len or
        (directory.len > 1 and entry[directory.len] != '/')) return error.InvalidPluginEntry;
    if ((!std.mem.endsWith(u8, entry, ".mjs") and !std.mem.endsWith(u8, entry, ".mts")) or
        (try dir.statFile(io, entry, .{})).kind != .file) return error.InvalidPluginEntry;
    return .{ .id = raw.id, .version = raw.version, .directory = directory, .entry = entry, .manifest_path = canonical };
}

test "canonicalStoragePath preserves non-default manifest filenames" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin.mts", .data = "export default () => {};" });
    const body = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"ts-plug\",\"version\":\"1.0.0\",\"entry\":\"./plugin.mts\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "typescript.json", .data = body });
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-plugin.json", .data = body });
    const custom = try load(a, io, cwd, "./typescript.json");
    try std.testing.expect(std.mem.endsWith(u8, custom.canonicalStoragePath(), "/typescript.json"));
    const standard = try load(a, io, cwd, ".");
    try std.testing.expectEqualStrings(standard.directory, standard.canonicalStoragePath());
}

test "manifest preflight resolves entries and rejects duplicate IDs and keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "example.mts", .data = "export default () => {};" });
    const valid = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"example\",\"version\":\"1.0.0-alpha\",\"entry\":\"./example.mts\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-plugin.json", .data = valid });
    const loaded = try loadAll(a, io, cwd, &.{"."});
    try std.testing.expectEqualStrings("example", loaded[0].id);
    try std.testing.expectEqualStrings("example.mts", std.fs.path.basename(loaded[0].entry));
    try std.testing.expectError(error.DuplicatePluginId, loadAll(a, io, cwd, &.{ ".", "zpi-plugin.json" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-plugin.json", .data = "{\"entry\":\"example.mts\"," ++ valid[1..] });
    try std.testing.expectError(error.InvalidPluginManifest, loadAll(a, io, cwd, &.{"."}));
}

test "entry syntax rejects traversal and URL separators" {
    for ([_][]const u8{ "../a.mjs", "sub/../a.mjs", "/a.mts", "a%2fb.mts", "a\\b.mjs", "a\x00.mjs", "a.js" }) |path| {
        try std.testing.expect(!validEntry(path));
    }
    try std.testing.expect(validEntry("./sub/example.mts"));
}
