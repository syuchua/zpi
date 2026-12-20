const std = @import("std");
const files = @import("platform").filesystem;

pub const max_plugins = 8;
const max_bytes = 32 * 1024;

pub const Runtime = enum {
    node,
    executable,
};

pub const Kind = enum {
    worker,
    app,
};

pub const DownloadSpec = struct {
    url: []const u8,
    sha256: []const u8,
};

pub const InstallPrep = struct {
    id: []const u8,
    version: []const u8,
    directory: []const u8,
    manifest_path: []const u8,
    kind: Kind = .worker,
    runtime: Runtime,
    rel_entry: []const u8,
    download: ?DownloadSpec = null,
};

pub const Manifest = struct {
    id: []const u8,
    version: []const u8,
    directory: []const u8,
    entry: []const u8,
    manifest_path: []const u8 = "",
    kind: Kind = .worker,
    runtime: Runtime = .node,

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

pub fn hostPlatformKeys() []const []const u8 {
    return comptime switch (@import("builtin").os.tag) {
        .macos => switch (@import("builtin").cpu.arch) {
            .aarch64 => &.{ "darwin-arm64", "macos-arm64" },
            .x86_64 => &.{ "darwin-x64", "macos-x64" },
            else => &.{},
        },
        .linux => switch (@import("builtin").cpu.arch) {
            .aarch64 => &.{"linux-arm64"},
            .x86_64 => &.{"linux-x64"},
            else => &.{},
        },
        .windows => switch (@import("builtin").cpu.arch) {
            .x86_64 => &.{"windows-x64"},
            .aarch64 => &.{"windows-arm64"},
            else => &.{},
        },
        else => &.{},
    };
}

fn validPlatformKey(key: []const u8) bool {
    const allowed = [_][]const u8{
        "darwin-arm64",
        "darwin-x64",
        "macos-arm64",
        "macos-x64",
        "linux-x64",
        "linux-arm64",
        "windows-x64",
        "windows-arm64",
    };
    for (allowed) |item| {
        if (std.mem.eql(u8, key, item)) return true;
    }
    return false;
}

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

fn validRelativeEntry(path: []const u8, require_js_ext: bool) bool {
    if (!validPath(path) or path.len > 1024 or std.fs.path.isAbsolute(path)) return false;
    if (require_js_ext and !std.mem.endsWith(u8, path, ".mjs") and !std.mem.endsWith(u8, path, ".mts")) return false;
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

fn validEntry(path: []const u8) bool {
    return validRelativeEntry(path, true);
}

fn validSha256Hex(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn validDownloadUrl(url: []const u8) bool {
    if (!validPath(url) or url.len > 2048) return false;
    if (std.mem.indexOfAny(u8, url, " \t\r\n") != null) return false;
    return std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "file://");
}

pub fn load(a: std.mem.Allocator, io: std.Io, cwd: []const u8, input: []const u8) !Manifest {
    return loadWithHome(a, io, cwd, null, input);
}

pub fn loadForInstall(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, input: []const u8) !InstallPrep {
    return parseManifestFile(a, io, cwd, home, input);
}

fn parseManifestFile(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, input: []const u8) !InstallPrep {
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
    const file = try files.openNoFollow(io, dir, canonical, .read);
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
        kind: ?[]const u8 = null,
        runtime: ?[]const u8 = null,
        entry: ?[]const u8 = null,
        entries: ?std.json.Value = null,
        downloads: ?std.json.Value = null,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, a, storage[0..size], .{ .allocate = .alloc_always, .ignore_unknown_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidPluginManifest,
    };
    if (raw.manifestVersion != 1 or raw.apiMajor != 1) return error.UnsupportedPluginVersion;
    if (!validName(raw.id) or raw.version.len > 64) return error.InvalidPluginManifest;
    _ = std.SemanticVersion.parse(raw.version) catch return error.InvalidPluginManifest;

    const kind: Kind = if (raw.kind) |k| blk: {
        if (std.mem.eql(u8, k, "worker")) break :blk .worker;
        if (std.mem.eql(u8, k, "app")) break :blk .app;
        return error.InvalidPluginManifest;
    } else .worker;

    const runtime: Runtime = if (raw.runtime) |rt| blk: {
        if (std.mem.eql(u8, rt, "node")) break :blk .node;
        if (std.mem.eql(u8, rt, "executable")) break :blk .executable;
        return error.InvalidPluginManifest;
    } else .node;

    var download: ?DownloadSpec = null;
    const selected_entry: []const u8 = switch (runtime) {
        .node => blk: {
            if (raw.entries != null or raw.downloads != null) return error.InvalidPluginManifest;
            const e = raw.entry orelse return error.InvalidPluginManifest;
            if (!validEntry(e)) return error.InvalidPluginManifest;
            break :blk e;
        },
        .executable => blk: {
            if (raw.entry) |e| {
                if (!validRelativeEntry(e, false)) return error.InvalidPluginManifest;
            }
            if (raw.downloads) |dl_val| {
                if (dl_val != .object or dl_val.object.count() == 0) return error.InvalidPluginManifest;
                var dit = dl_val.object.iterator();
                while (dit.next()) |kv| {
                    if (!validPlatformKey(kv.key_ptr.*)) return error.InvalidPluginManifest;
                    if (kv.value_ptr.* != .object) return error.InvalidPluginManifest;
                    const dobj = kv.value_ptr.object;
                    if (dobj.count() != 2) return error.InvalidPluginManifest;
                    const url_v = dobj.get("url") orelse return error.InvalidPluginManifest;
                    const sha_v = dobj.get("sha256") orelse return error.InvalidPluginManifest;
                    if (url_v != .string or sha_v != .string) return error.InvalidPluginManifest;
                    if (!validDownloadUrl(url_v.string) or !validSha256Hex(sha_v.string)) return error.InvalidPluginManifest;
                }
                for (hostPlatformKeys()) |host_key| {
                    if (dl_val.object.get(host_key)) |v| {
                        download = .{
                            .url = v.object.get("url").?.string,
                            .sha256 = v.object.get("sha256").?.string,
                        };
                        break;
                    }
                }
            }
            var platform_match: ?[]const u8 = null;
            if (raw.entries) |entries_val| {
                if (entries_val != .object or entries_val.object.count() == 0) return error.InvalidPluginManifest;
                var it = entries_val.object.iterator();
                while (it.next()) |kv| {
                    if (!validPlatformKey(kv.key_ptr.*)) return error.InvalidPluginManifest;
                    if (kv.value_ptr.* != .string or !validRelativeEntry(kv.value_ptr.string, false)) {
                        return error.InvalidPluginManifest;
                    }
                }
                for (hostPlatformKeys()) |host_key| {
                    if (entries_val.object.get(host_key)) |v| {
                        platform_match = v.string;
                        break;
                    }
                }
            }
            if (platform_match) |matched| break :blk matched;
            if (raw.entry) |fallback| break :blk fallback;
            if (raw.entries != null) return error.PluginPlatformUnsupported;
            return error.InvalidPluginManifest;
        },
    };

    return .{
        .id = raw.id,
        .version = raw.version,
        .directory = directory,
        .manifest_path = canonical,
        .kind = kind,
        .runtime = runtime,
        .rel_entry = selected_entry,
        .download = download,
    };
}

pub fn loadWithHome(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, input: []const u8) !Manifest {
    const prep = try parseManifestFile(a, io, cwd, home, input);
    const dir = std.Io.Dir.cwd();
    const entry_path = try std.fs.path.join(a, &.{ prep.directory, prep.rel_entry });
    const entry = try dir.realPathFileAlloc(io, entry_path, a);
    if (!validPath(entry) or !std.mem.startsWith(u8, entry, prep.directory) or entry.len <= prep.directory.len or
        (prep.directory.len > 1 and !std.fs.path.isSep(entry[prep.directory.len]))) return error.InvalidPluginEntry;
    const entry_stat = try dir.statFile(io, entry, .{});
    if (entry_stat.kind != .file) return error.InvalidPluginEntry;
    switch (prep.runtime) {
        .node => {
            if (!std.mem.endsWith(u8, entry, ".mjs") and !std.mem.endsWith(u8, entry, ".mts")) {
                return error.InvalidPluginEntry;
            }
        },
        .executable => {
            if (!files.executableCandidate(entry, entry_stat)) return error.InvalidPluginEntry;
        },
    }
    return .{
        .id = prep.id,
        .version = prep.version,
        .directory = prep.directory,
        .entry = entry,
        .manifest_path = prep.manifest_path,
        .kind = prep.kind,
        .runtime = prep.runtime,
    };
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
    try std.testing.expect(validRelativeEntry("./bin/zpi-lsp", false));
    try std.testing.expect(!validRelativeEntry("../bin/zpi-lsp", false));
}

test "executable worker manifests resolve platform entries and require execute bit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Create executable file (0o755) and non-executable file (0o644)
    try tmp.dir.createDirPath(io, "bin");
    const exec_path = try std.fs.path.join(a, &.{ cwd, "bin", "worker" });
    {
        const fd = try std.posix.openat(std.Io.Dir.cwd().handle, exec_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755);
        const f: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexit 0\n");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/noexec", .data = "#!/bin/sh\nexit 0\n" });

    const host_key = hostPlatformKeys()[0];
    const plat_manifest = try std.fmt.allocPrint(
        a,
        "{{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"bin-plug\",\"version\":\"0.1.0\",\"runtime\":\"executable\",\"entries\":{{\"{s}\":\"./bin/worker\"}}}}",
        .{host_key},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-plugin.json", .data = plat_manifest });
    const loaded = try load(a, io, cwd, ".");
    try std.testing.expectEqual(Runtime.executable, loaded.runtime);
    try std.testing.expectEqualStrings("bin-plug", loaded.id);
    try std.testing.expect(std.mem.endsWith(u8, loaded.entry, "/bin/worker"));

    // Missing execute permission is rejected.
    try tmp.dir.writeFile(io, .{
        .sub_path = "noexec.json",
        .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"noexec\",\"version\":\"0.1.0\",\"runtime\":\"executable\",\"entry\":\"./bin/noexec\"}",
    });
    try std.testing.expectError(error.InvalidPluginEntry, load(a, io, cwd, "./noexec.json"));

    // Node runtime rejects `entries`.
    try tmp.dir.writeFile(io, .{
        .sub_path = "bad-node.json",
        .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"bad-node\",\"version\":\"0.1.0\",\"entries\":{\"linux-x64\":\"./bin/worker\"}}",
    });
    try std.testing.expectError(error.InvalidPluginManifest, load(a, io, cwd, "./bad-node.json"));

    // Unsupported platform key-only map returns PluginPlatformUnsupported.
    const other_key = if (std.mem.eql(u8, host_key, "linux-x64")) "darwin-arm64" else "linux-x64";
    const unsupported = try std.fmt.allocPrint(
        a,
        "{{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"other-plat\",\"version\":\"0.1.0\",\"runtime\":\"executable\",\"entries\":{{\"{s}\":\"./bin/worker\"}}}}",
        .{other_key},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "other.json", .data = unsupported });
    try std.testing.expectError(error.PluginPlatformUnsupported, load(a, io, cwd, "./other.json"));

    // Optional `kind: "app"` is accepted for standalone frontend/CLI plugins; invalid kind is rejected.
    try tmp.dir.writeFile(io, .{
        .sub_path = "app.json",
        .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"web\",\"version\":\"0.1.0\",\"kind\":\"app\",\"runtime\":\"executable\",\"entry\":\"./bin/worker\"}",
    });
    const app_loaded = try load(a, io, cwd, "./app.json");
    try std.testing.expectEqual(Kind.app, app_loaded.kind);
    try std.testing.expectEqual(Runtime.executable, app_loaded.runtime);

    try tmp.dir.writeFile(io, .{
        .sub_path = "bad-kind.json",
        .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"web\",\"version\":\"0.1.0\",\"kind\":\"daemon\",\"runtime\":\"executable\",\"entry\":\"./bin/worker\"}",
    });
    try std.testing.expectError(error.InvalidPluginManifest, load(a, io, cwd, "./bad-kind.json"));
}
