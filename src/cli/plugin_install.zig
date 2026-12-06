//! Explicit user-initiated plugin installer (`zpi plugin install <github-url-or-local>`).
//! Installs validated Zpi JS/TS plugins into `<agent-dir>/plugins/<id>`.
const std = @import("std");
const plugin_manifest = @import("plugin_manifest");

const max_copy_files: usize = 256;
const max_copy_bytes: usize = 64 * 1024 * 1024;

pub const ParsedSource = union(enum) {
    local: []const u8,
    git: struct {
        url: []const u8,
        ref: ?[]const u8 = null,
        subdir: ?[]const u8 = null,
    },
};

pub const InstallResult = struct {
    id: []const u8,
    version: []const u8,
    stored_path: []const u8,
    installed_dir: []const u8,
};

fn isSafeSegment(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn validateSubdir(subdir: []const u8) !void {
    if (subdir.len == 0 or subdir.len > 512 or std.fs.path.isAbsolute(subdir)) return error.InvalidPluginArguments;
    if (std.mem.indexOfScalar(u8, subdir, '\\') != null) return error.InvalidPluginArguments;
    var parts = std.mem.splitScalar(u8, subdir, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.InvalidPluginArguments;
        for (part) |c| if (c < 0x20 or c == 0x7f) return error.InvalidPluginArguments;
    }
}

pub fn validateRef(ref: []const u8) !void {
    if (ref.len == 0 or ref.len > 128 or ref[0] == '-') return error.InvalidPluginArguments;
    for (ref) |c| {
        if (c <= 0x20 or c == 0x7f or c == '\\' or c == ':' or c == '*' or c == '?') return error.InvalidPluginArguments;
    }
}

pub fn parseSource(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    home: ?[]const u8,
    raw_source: []const u8,
    subdir_override: ?[]const u8,
    ref_override: ?[]const u8,
) !ParsedSource {
    if (raw_source.len == 0 or raw_source[0] == '-') return error.InvalidPluginArguments;
    if (subdir_override) |sub| try validateSubdir(sub);
    if (ref_override) |ref| try validateRef(ref);

    // Explicit git/remote schemes first.
    if (std.mem.startsWith(u8, raw_source, "https://") or std.mem.startsWith(u8, raw_source, "file://")) {
        var base = raw_source;
        var parsed_ref: ?[]const u8 = ref_override;
        if (std.mem.indexOfScalar(u8, base, '#')) |hash| {
            const frag = base[hash + 1 ..];
            base = base[0..hash];
            if (parsed_ref == null and frag.len > 0) {
                try validateRef(frag);
                parsed_ref = frag;
            }
        }
        var parsed_subdir: ?[]const u8 = subdir_override;
        // Support GitHub tree URLs: https://github.com/<owner>/<repo>/tree/<ref>/<subdir>
        const gh_prefix = "https://github.com/";
        if (std.mem.startsWith(u8, base, gh_prefix)) {
            const rest = base[gh_prefix.len..];
            if (std.mem.indexOf(u8, rest, "/tree/")) |tree_pos| {
                const repo_part = rest[0..tree_pos];
                const after_tree = rest[tree_pos + "/tree/".len ..];
                const slash = std.mem.indexOfScalar(u8, after_tree, '/');
                const ref_part = if (slash) |s| after_tree[0..s] else after_tree;
                const sub_part = if (slash) |s| std.mem.trimEnd(u8, after_tree[s + 1 ..], "/") else "";
                if (parsed_ref == null and ref_part.len > 0) {
                    try validateRef(ref_part);
                    parsed_ref = ref_part;
                }
                if (parsed_subdir == null and sub_part.len > 0) {
                    try validateSubdir(sub_part);
                    parsed_subdir = sub_part;
                }
                base = try std.fmt.allocPrint(a, "https://github.com/{s}.git", .{std.mem.trimEnd(u8, repo_part, "/")});
            }
        }
        return .{ .git = .{ .url = base, .ref = parsed_ref, .subdir = parsed_subdir } };
    }

    if (std.mem.startsWith(u8, raw_source, "github:")) {
        var spec = raw_source["github:".len..];
        var parsed_ref: ?[]const u8 = ref_override;
        if (std.mem.indexOfScalar(u8, spec, '#')) |hash| {
            const frag = spec[hash + 1 ..];
            spec = spec[0..hash];
            if (parsed_ref == null and frag.len > 0) {
                try validateRef(frag);
                parsed_ref = frag;
            }
        }
        const trimmed = std.mem.trim(u8, spec, "/");
        var parts = std.mem.splitScalar(u8, trimmed, '/');
        const owner = parts.next() orelse return error.InvalidPluginArguments;
        const repo = parts.next() orelse return error.InvalidPluginArguments;
        if (!isSafeSegment(owner) or !isSafeSegment(repo)) return error.InvalidPluginArguments;
        const rest = parts.rest();
        var parsed_subdir: ?[]const u8 = subdir_override;
        if (parsed_subdir == null and rest.len > 0) {
            try validateSubdir(rest);
            parsed_subdir = rest;
        }
        const url = try std.fmt.allocPrint(a, "https://github.com/{s}/{s}.git", .{ owner, repo });
        return .{ .git = .{ .url = url, .ref = parsed_ref, .subdir = parsed_subdir } };
    }

    // Check if the path exists locally (including ./, ../, /, ~/).
    const expanded = if (std.mem.eql(u8, raw_source, "~") or std.mem.startsWith(u8, raw_source, "~/")) blk: {
        const home_dir = home orelse return error.MissingHome;
        break :blk if (raw_source.len == 1) home_dir else try std.fs.path.join(a, &.{ home_dir, raw_source[2..] });
    } else raw_source;
    const local_candidate = if (std.fs.path.isAbsolute(expanded)) expanded else try std.fs.path.join(a, &.{ launch_cwd, expanded });
    if (std.Io.Dir.cwd().statFile(io, local_candidate, .{})) |_| {
        return .{ .local = raw_source };
    } else |_| {}

    // If it wasn't an existing local path and doesn't look explicitly local, check GitHub `owner/repo[/subdir][#ref]` shorthand.
    if (!std.mem.startsWith(u8, raw_source, ".") and !std.mem.startsWith(u8, raw_source, "/") and !std.mem.startsWith(u8, raw_source, "~")) {
        var spec = raw_source;
        var parsed_ref: ?[]const u8 = ref_override;
        if (std.mem.indexOfScalar(u8, spec, '#')) |hash| {
            const frag = spec[hash + 1 ..];
            spec = spec[0..hash];
            if (parsed_ref == null and frag.len > 0) {
                try validateRef(frag);
                parsed_ref = frag;
            }
        }
        var parts = std.mem.splitScalar(u8, spec, '/');
        const owner = parts.next() orelse return error.InvalidPluginArguments;
        const repo = parts.next() orelse return error.FileNotFound;
        if (isSafeSegment(owner) and isSafeSegment(repo)) {
            const rest = parts.rest();
            var parsed_subdir: ?[]const u8 = subdir_override;
            if (parsed_subdir == null and rest.len > 0) {
                try validateSubdir(rest);
                parsed_subdir = rest;
            }
            const url = try std.fmt.allocPrint(a, "https://github.com/{s}/{s}.git", .{ owner, repo });
            return .{ .git = .{ .url = url, .ref = parsed_ref, .subdir = parsed_subdir } };
        }
    }
    return .{ .local = raw_source };
}

pub fn install(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    agent_dir: []const u8,
    raw_source: []const u8,
    subdir_override: ?[]const u8,
    ref_override: ?[]const u8,
) !InstallResult {
    const parsed = try parseSource(a, io, launch_cwd, env.get("HOME"), raw_source, subdir_override, ref_override);
    const plugins_root = try std.fs.path.join(a, &.{ agent_dir, "plugins" });
    try std.Io.Dir.cwd().createDirPath(io, plugins_root);

    var tmp_clone: ?[]const u8 = null;
    defer if (tmp_clone) |dir| {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    };

    const prep: plugin_manifest.InstallPrep = switch (parsed) {
        .local => |path_in| blk: {
            const target = if (subdir_override) |sub|
                try std.fs.path.join(a, &.{ path_in, sub })
            else
                path_in;
            break :blk try plugin_manifest.loadForInstall(a, io, launch_cwd, env.get("HOME"), target);
        },
        .git => |g| blk: {
            var rand: [8]u8 = undefined;
            io.random(&rand);
            const clone_dir = try std.fmt.allocPrint(a, "{s}/.tmp-clone-{x}", .{ plugins_root, &rand });
            tmp_clone = clone_dir;

            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ "git", "clone", "--depth", "1" });
            if (g.ref) |ref| {
                try argv.appendSlice(a, &.{ "--branch", ref });
            }
            try argv.appendSlice(a, &.{ "--", g.url, clone_dir });

            var clone_env = try env.clone(a);
            defer clone_env.deinit();
            try clone_env.put("GIT_TERMINAL_PROMPT", "0");

            const run_res = std.process.run(a, io, .{
                .argv = argv.items,
                .cwd = .{ .path = launch_cwd },
                .environ_map = &clone_env,
                .stdout_limit = .limited(64 * 1024),
                .stderr_limit = .limited(64 * 1024),
            }) catch return error.PluginInstallFailed;
            const ok = switch (run_res.term) {
                .exited => |code| code == 0,
                else => false,
            };
            if (!ok) return error.PluginInstallFailed;

            const manifest_input = if (g.subdir) |sub|
                try std.fs.path.join(a, &.{ clone_dir, sub })
            else
                clone_dir;
            break :blk try plugin_manifest.loadForInstall(a, io, clone_dir, null, manifest_input);
        },
    };

    // Copy validated plugin directory into staging dir, then atomically replace `<agent_dir>/plugins/<id>`.
    var rand: [8]u8 = undefined;
    io.random(&rand);
    const stage_dir = try std.fmt.allocPrint(a, "{s}/.tmp-stage-{s}-{x}", .{ plugins_root, prep.id, &rand });
    var stage_active = true;
    defer if (stage_active) {
        std.Io.Dir.cwd().deleteTree(io, stage_dir) catch {};
    };
    try std.Io.Dir.cwd().createDirPath(io, stage_dir);

    var stats: CopyStats = .{};
    try copyTreeBounded(a, io, prep.directory, stage_dir, &stats);

    // For `runtime: "executable"`, if the target binary isn't present in the repo copy
    // and `downloads[platform]` is declared, fetch & SHA-256 verify it into `stage_dir`.
    if (prep.runtime == .executable) {
        const staged_entry = try std.fs.path.join(a, &.{ stage_dir, prep.rel_entry });
        const exists_already = if (std.Io.Dir.cwd().statFile(io, staged_entry, .{})) |st|
            st.kind == .file and (st.permissions.toMode() & 0o111) != 0
        else |_|
            false;
        if (!exists_already) {
            const dl = prep.download orelse return error.InvalidPluginEntry;
            try downloadVerifiedExecutable(a, io, launch_cwd, env, dl.url, dl.sha256, staged_entry);
        }
    }

    // Record installation source metadata so `zpi plugin update` and `zpi update --plugins` work.
    const recorded_source: []const u8 = switch (parsed) {
        .local => prep.directory,
        .git => raw_source,
    };
    try writeSourceMetadata(a, io, stage_dir, recorded_source, subdir_override, ref_override);

    const dest_dir = try std.fs.path.join(a, &.{ plugins_root, prep.id });
    // Avoid self-overwrite if prep.directory is already dest_dir.
    const same_dest = if (std.Io.Dir.cwd().realPathFileAlloc(io, dest_dir, a)) |real_dest|
        std.mem.eql(u8, real_dest, prep.directory)
    else |_|
        false;
    if (!same_dest) {
        std.Io.Dir.cwd().deleteTree(io, dest_dir) catch {};
        try std.Io.Dir.rename(std.Io.Dir.cwd(), stage_dir, std.Io.Dir.cwd(), dest_dir, io);
        stage_active = false;
    }

    const manifest_base = std.fs.path.basename(prep.manifest_path);
    const final_target = if (std.mem.eql(u8, manifest_base, "zpi-plugin.json"))
        dest_dir
    else
        try std.fs.path.join(a, &.{ dest_dir, manifest_base });
    // Re-validate installed copy to guarantee completeness.
    const verified = try plugin_manifest.load(a, io, launch_cwd, final_target);
    return .{
        .id = verified.id,
        .version = verified.version,
        .stored_path = verified.canonicalStoragePath(),
        .installed_dir = verified.directory,
    };
}

pub const UpdateOutcome = struct {
    updated: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
};

pub fn updateManagedPlugins(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    agent_dir: []const u8,
    target_id: ?[]const u8,
    writer: anytype,
) !UpdateOutcome {
    const plugins_root = try std.fs.path.join(a, &.{ agent_dir, "plugins" });
    var dir = std.Io.Dir.cwd().openDir(io, plugins_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            if (target_id != null) return error.PluginNotFound;
            try writer.writeAll("No managed plugins installed.\n");
            return .{};
        },
        else => return err,
    };
    defer dir.close(io);

    var ids: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.startsWith(u8, entry.name, ".tmp-")) continue;
        if (target_id) |want| {
            if (!std.mem.eql(u8, entry.name, want)) continue;
        }
        try ids.append(a, try a.dupe(u8, entry.name));
    }
    if (target_id != null and ids.items.len == 0) return error.PluginNotFound;
    if (ids.items.len == 0) {
        try writer.writeAll("No managed plugins installed.\n");
        return .{};
    }

    var outcome: UpdateOutcome = .{};
    for (ids.items) |id| {
        const meta_path = try std.fs.path.join(a, &.{ plugins_root, id, ".zpi-source.json" });
        const meta_bytes = std.Io.Dir.cwd().readFileAlloc(io, meta_path, a, .limited(32 * 1024)) catch {
            outcome.skipped += 1;
            try writer.print("  skip  {s} (no .zpi-source.json metadata)\n", .{id});
            continue;
        };
        const SourceMeta = struct {
            source: []const u8,
            subdir: ?[]const u8 = null,
            ref: ?[]const u8 = null,
        };
        const meta = std.json.parseFromSliceLeaky(SourceMeta, a, meta_bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch {
            outcome.failed += 1;
            try writer.print("  fail  {s} (invalid .zpi-source.json)\n", .{id});
            continue;
        };
        if (install(a, io, launch_cwd, env, agent_dir, meta.source, meta.subdir, meta.ref)) |res| {
            outcome.updated += 1;
            try writer.print("  ok    {s} -> v{s}\n", .{ res.id, res.version });
        } else |err| {
            outcome.failed += 1;
            try writer.print("  fail  {s} ({s})\n", .{ id, @errorName(err) });
        }
    }
    return outcome;
}

fn writeSourceMetadata(
    a: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    source: []const u8,
    subdir: ?[]const u8,
    ref: ?[]const u8,
) !void {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "source", .{ .string = source });
    if (subdir) |s| try obj.put(a, "subdir", .{ .string = s });
    if (ref) |r| try obj.put(a, "ref", .{ .string = r });
    const encoded = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
    const payload = try std.fmt.allocPrint(a, "{s}\n", .{encoded});
    const meta_path = try std.fs.path.join(a, &.{ dir_path, ".zpi-source.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_path, .data = payload });
}

pub fn verifySha256(bytes: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len != 64) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    var diff: u8 = 0;
    for (actual_hex, expected_hex) |a_ch, e_ch| {
        diff |= a_ch ^ std.ascii.toLower(e_ch);
    }
    return diff == 0;
}

fn downloadVerifiedExecutable(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    url: []const u8,
    expected_sha256: []const u8,
    dest_path: []const u8,
) !void {
    if (std.fs.path.dirname(dest_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    const bytes: []u8 = if (std.mem.startsWith(u8, url, "file://")) blk: {
        const local_path = url["file://".len..];
        break :blk std.Io.Dir.cwd().readFileAlloc(io, local_path, a, .limited(max_copy_bytes + 1)) catch return error.PluginInstallFailed;
    } else blk: {
        var rand: [8]u8 = undefined;
        io.random(&rand);
        const tmp_dl = try std.fmt.allocPrint(a, "{s}.dl-{x}.tmp", .{ dest_path, &rand });
        defer std.Io.Dir.cwd().deleteFile(io, tmp_dl) catch {};
        const run_res = std.process.run(a, io, .{
            .argv = &.{ "curl", "-fsSL", "--proto", "=https", "--connect-timeout", "15", "--max-time", "120", "-o", tmp_dl, url },
            .cwd = .{ .path = launch_cwd },
            .environ_map = env,
            .stdout_limit = .limited(16 * 1024),
            .stderr_limit = .limited(16 * 1024),
        }) catch return error.PluginInstallFailed;
        const ok = switch (run_res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) return error.PluginInstallFailed;
        break :blk std.Io.Dir.cwd().readFileAlloc(io, tmp_dl, a, .limited(max_copy_bytes + 1)) catch return error.PluginInstallFailed;
    };
    if (bytes.len == 0 or bytes.len > max_copy_bytes) return error.PluginInstallFailed;
    if (!verifySha256(bytes, expected_sha256)) return error.PluginChecksumMismatch;
    const fd = try std.posix.openat(
        std.Io.Dir.cwd().handle,
        dest_path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        0o755,
    );
    const out_file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, bytes);
}

const CopyStats = struct {
    files: usize = 0,
    bytes: usize = 0,
};

fn copyTreeBounded(a: std.mem.Allocator, io: std.Io, src_path: []const u8, dst_path: []const u8, stats: *CopyStats) !void {
    var src_dir = try std.Io.Dir.cwd().openDir(io, src_path, .{ .iterate = true });
    defer src_dir.close(io);
    try std.Io.Dir.cwd().createDirPath(io, dst_path);

    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, "node_modules")) continue;
        const child_src = try std.fs.path.join(a, &.{ src_path, entry.name });
        const child_dst = try std.fs.path.join(a, &.{ dst_path, entry.name });
        switch (entry.kind) {
            .directory => try copyTreeBounded(a, io, child_src, child_dst, stats),
            .file => {
                stats.files += 1;
                if (stats.files > max_copy_files) return error.PluginInstallFailed;
                const src_stat = try std.Io.Dir.cwd().statFile(io, child_src, .{});
                const data = try std.Io.Dir.cwd().readFileAlloc(io, child_src, a, .limited(max_copy_bytes + 1));
                stats.bytes += data.len;
                if (stats.bytes > max_copy_bytes) return error.PluginInstallFailed;
                const mode: std.posix.mode_t = if ((src_stat.permissions.toMode() & 0o111) != 0) 0o755 else 0o644;
                const fd = try std.posix.openat(
                    std.Io.Dir.cwd().handle,
                    child_dst,
                    .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
                    mode,
                );
                const out_file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
                defer out_file.close(io);
                try out_file.writeStreamingAll(io, data);
            },
            else => {},
        }
    }
}

test "parseSource handles GitHub shorthand, tree URLs, file:// repos, and local paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const gh_tree = try parseSource(a, io, "/tmp", null, "https://github.com/syuchua/zpi-plugins/tree/main/plugins/lsp", null, null);
    try std.testing.expect(gh_tree == .git);
    try std.testing.expectEqualStrings("https://github.com/syuchua/zpi-plugins.git", gh_tree.git.url);
    try std.testing.expectEqualStrings("main", gh_tree.git.ref.?);
    try std.testing.expectEqualStrings("plugins/lsp", gh_tree.git.subdir.?);

    const shorthand = try parseSource(a, io, "/tmp", null, "syuchua/zpi-plugins/plugins/memory#v1.0.0", null, null);
    try std.testing.expect(shorthand == .git);
    try std.testing.expectEqualStrings("https://github.com/syuchua/zpi-plugins.git", shorthand.git.url);
    try std.testing.expectEqualStrings("v1.0.0", shorthand.git.ref.?);
    try std.testing.expectEqualStrings("plugins/memory", shorthand.git.subdir.?);

    try std.testing.expectError(error.InvalidPluginArguments, validateSubdir("../escape"));
    try std.testing.expectError(error.InvalidPluginArguments, validateRef("--upload-pack=evil"));
}
