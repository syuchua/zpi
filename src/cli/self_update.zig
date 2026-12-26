//! Self-updater (`zpi update` and `zpi update --plugins`).
const builtin = @import("builtin");
const build_options = @import("build_options");
const std = @import("std");
const mcp_config = @import("mcp_config");
const plugin_install = @import("plugin_install.zig");

const repo_url = "https://github.com/syuchua/zpi";
const max_archive_bytes: usize = 64 * 1024 * 1024;

pub const update_help =
    \\Usage:
    \\  zpi update [options]
    \\
    \\Options:
    \\  --check            Check whether a newer release is available without modifying files
    \\  --version VERSION  Install a specific release version (for example v0.3.4 or 0.3.4)
    \\  --plugins          Also update managed plugins installed via `zpi plugin install`
    \\  --only-plugins     Update only managed plugins without updating the zpi binary
    \\  -h, --help         Show this help
    \\
    \\Examples:
    \\  zpi update
    \\  zpi update --check
    \\  zpi update --plugins
    \\  zpi update --only-plugins
    \\  zpi update --version v0.3.4
    \\
;

pub const Options = struct {
    check_only: bool = false,
    version_override: ?[]const u8 = null,
    include_plugins: bool = false,
    only_plugins: bool = false,
    print_help: bool = false,
};

pub fn parseArgs(args: []const [:0]const u8) !Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.print_help = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            opts.check_only = true;
        } else if (std.mem.eql(u8, arg, "--plugins")) {
            opts.include_plugins = true;
        } else if (std.mem.eql(u8, arg, "--only-plugins")) {
            opts.only_plugins = true;
            opts.include_plugins = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.version_override = args[i];
        } else if (std.mem.startsWith(u8, arg, "--version=")) {
            opts.version_override = arg["--version=".len..];
        } else {
            return error.InvalidUpdateArguments;
        }
    }
    return opts;
}

pub fn releasePlatformFor(
    comptime os_tag: std.Target.Os.Tag,
    comptime arch: std.Target.Cpu.Arch,
    comptime abi: std.Target.Abi,
    comptime enable_tui: bool,
) ![]const u8 {
    return comptime switch (os_tag) {
        .macos => switch (arch) {
            .aarch64 => "macos-arm64",
            .x86_64 => "macos-x64",
            else => error.UnsupportedPlatform,
        },
        .linux => blk: {
            const base = switch (arch) {
                .x86_64 => if (abi.isMusl()) "linux-x64-musl" else "linux-x64-gnu",
                .aarch64 => if (abi.isMusl()) "linux-arm64-musl" else "linux-arm64-gnu",
                else => break :blk error.UnsupportedPlatform,
            };
            break :blk if (enable_tui) base else base ++ "-headless";
        },
        .windows => switch (arch) {
            .x86_64 => "windows-x64",
            .aarch64 => "windows-arm64",
            else => error.UnsupportedPlatform,
        },
        else => error.UnsupportedPlatform,
    };
}

pub fn hostReleasePlatform() ![]const u8 {
    return releasePlatformFor(builtin.os.tag, builtin.cpu.arch, builtin.abi, build_options.enable_tui);
}

pub fn normalizeVersion(raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const stripped = if (std.mem.startsWith(u8, trimmed, "v")) trimmed[1..] else trimmed;
    if (stripped.len == 0 or stripped.len > 64) return error.InvalidUpdateVersion;
    _ = std.SemanticVersion.parse(stripped) catch return error.InvalidUpdateVersion;
    return stripped;
}

pub fn parseChecksumFile(content: []const u8, expected_archive: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '\n') != null) return error.UpdateChecksumMismatch;
    var parts = std.mem.tokenizeAny(u8, trimmed, " \t");
    const hash = parts.next() orelse return error.UpdateChecksumMismatch;
    const filename = parts.next() orelse return error.UpdateChecksumMismatch;
    if (parts.next() != null) return error.UpdateChecksumMismatch;
    if (hash.len != 64 or !std.mem.eql(u8, filename, expected_archive)) return error.UpdateChecksumMismatch;
    for (hash) |c| if (!std.ascii.isHex(c)) return error.UpdateChecksumMismatch;
    return hash;
}

pub fn run(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    current_version: []const u8,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    const opts = try parseArgs(args);
    if (opts.print_help) {
        try writer.writeAll(update_help);
        return;
    }

    if (!opts.only_plugins) {
        try updateBinary(io, a, launch_cwd, env, current_version, opts, writer);
    }

    if (opts.include_plugins) {
        const agent_dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        if (opts.check_only) {
            try writer.print("Managed plugins directory: {s}/plugins (run without --check to update)\n", .{agent_dir});
            return;
        }
        try writer.writeAll("Updating managed plugins...\n");
        const outcome = try plugin_install.updateManagedPlugins(a, io, launch_cwd, env, agent_dir, null, writer);
        if (outcome.updated + outcome.skipped + outcome.failed > 0) {
            try writer.print("Plugin update complete: {d} updated, {d} skipped, {d} failed\n", .{
                outcome.updated,
                outcome.skipped,
                outcome.failed,
            });
        }
        if (outcome.failed > 0) return error.PluginInstallFailed;
    }
}

fn resolveLatestVersion(a: std.mem.Allocator, io: std.Io, launch_cwd: []const u8, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("ZPI_UPDATE_LATEST_VERSION")) |override| {
        if (override.len > 0) return try normalizeVersion(override);
    }
    const latest_url = repo_url ++ "/releases/latest";
    const run_res = std.process.run(a, io, .{
        .argv = &.{
            "curl",             "-q",
            "--proto",          "=https",
            "--proto-redir",    "=https",
            "-fsSL",            "--retry",
            "2",                "--connect-timeout",
            "15",               "--max-time",
            "30",               "-o",
            "/dev/null",        "-w",
            "%{url_effective}", latest_url,
        },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return error.UpdateFailed;
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.UpdateFailed;
    const effective = std.mem.trim(u8, run_res.stdout, " \t\r\n");
    const marker = "/releases/tag/";
    const idx = std.mem.lastIndexOf(u8, effective, marker) orelse return error.UpdateFailed;
    return try normalizeVersion(effective[idx + marker.len ..]);
}

fn fetchBytes(a: std.mem.Allocator, io: std.Io, launch_cwd: []const u8, env: *const std.process.Environ.Map, url: []const u8, tmp_file: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, url, "file://")) {
        return std.Io.Dir.cwd().readFileAlloc(io, url["file://".len..], a, .limited(max_archive_bytes + 1)) catch return error.UpdateFailed;
    }
    if (!std.mem.startsWith(u8, url, "https://")) return error.UpdateFailed;
    defer std.Io.Dir.cwd().deleteFile(io, tmp_file) catch {};
    const run_res = std.process.run(a, io, .{
        .argv = &.{
            "curl",          "-q",
            "--proto",       "=https",
            "--proto-redir", "=https",
            "-fsSL",         "--retry",
            "3",             "--connect-timeout",
            "15",            "--max-time",
            "300",           "-o",
            tmp_file,        url,
        },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.UpdateFailed;
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.UpdateFailed;
    return std.Io.Dir.cwd().readFileAlloc(io, tmp_file, a, .limited(max_archive_bytes + 1)) catch return error.UpdateFailed;
}

fn updateBinary(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    current_version: []const u8,
    opts: Options,
    writer: *std.Io.Writer,
) !void {
    const platform = try hostReleasePlatform();
    const target_version = if (opts.version_override) |v|
        try normalizeVersion(v)
    else
        try resolveLatestVersion(a, io, launch_cwd, env);

    const current_ver = std.SemanticVersion.parse(current_version) catch return error.UpdateFailed;
    const target_ver = std.SemanticVersion.parse(target_version) catch return error.InvalidUpdateVersion;
    const cmp = target_ver.order(current_ver);

    if (opts.check_only) {
        if (cmp == .gt) {
            try writer.print("Update available: zpi {s} -> {s} ({s})\nRun `zpi update` to install.\n", .{ current_version, target_version, platform });
        } else if (cmp == .eq) {
            try writer.print("zpi {s} is already up to date ({s}).\n", .{ current_version, platform });
        } else {
            try writer.print("Current zpi {s} is newer than {s} ({s}).\n", .{ current_version, target_version, platform });
        }
        return;
    }

    if (cmp == .eq and opts.version_override == null) {
        try writer.print("zpi {s} is already up to date ({s}).\n", .{ current_version, platform });
        return;
    }

    const is_windows = comptime builtin.os.tag == .windows;
    const home = @import("platform").env.homeDir(env) orelse return error.MissingHome;
    const local_root = if (env.get("ZPI_INSTALL_ROOT")) |r|
        if (r.len > 0) r else if (is_windows) blk: {
            if (env.get("LOCALAPPDATA")) |lad| {
                if (lad.len > 0) break :blk try std.fs.path.join(a, &.{ lad, "Programs", "zpi" });
            }
            break :blk try std.fs.path.join(a, &.{ home, "AppData", "Local", "Programs", "zpi" });
        } else try std.fs.path.join(a, &.{ home, ".local" })
    else if (is_windows) blk: {
        if (env.get("LOCALAPPDATA")) |lad| {
            if (lad.len > 0) break :blk try std.fs.path.join(a, &.{ lad, "Programs", "zpi" });
        }
        break :blk try std.fs.path.join(a, &.{ home, "AppData", "Local", "Programs", "zpi" });
    } else try std.fs.path.join(a, &.{ home, ".local" });
    const opt_dir = try std.fs.path.join(a, &.{ local_root, "opt", "zpi" });
    const bin_dir = try std.fs.path.join(a, &.{ local_root, "bin" });
    const bin_name = if (is_windows) "zpi.exe" else "zpi";
    const link_path = try std.fs.path.join(a, &.{ bin_dir, bin_name });
    try std.Io.Dir.cwd().createDirPath(io, opt_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    // Match install.sh safety check on POSIX: refuse to overwrite a regular non-symlink binary.
    if (!is_windows) {
        if (std.Io.Dir.cwd().statFile(io, link_path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .sym_link) return error.UpdateRefusedNonSymlink;
        } else |_| {}
    }

    const release_name = try std.fmt.allocPrint(a, "zpi-{s}-{s}", .{ target_version, platform });
    const archive_name = try std.fmt.allocPrint(a, "{s}{s}", .{ release_name, if (is_windows) ".zip" else ".tar.gz" });
    const base_url = if (env.get("ZPI_UPDATE_BASE_URL")) |u|
        if (u.len > 0) std.mem.trimEnd(u8, u, "/") else try std.fmt.allocPrint(a, "{s}/releases/download/v{s}", .{ repo_url, target_version })
    else
        try std.fmt.allocPrint(a, "{s}/releases/download/v{s}", .{ repo_url, target_version });

    const archive_url = try std.fmt.allocPrint(a, "{s}/{s}", .{ base_url, archive_name });
    const checksum_url = try std.fmt.allocPrint(a, "{s}/{s}.sha256", .{ base_url, archive_name });

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const stage_dir = try std.fmt.allocPrint(a, "{s}/.update-{x}", .{ opt_dir, &rand });
    defer std.Io.Dir.cwd().deleteTree(io, stage_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, stage_dir);

    const tmp_archive = try std.fs.path.join(a, &.{ stage_dir, archive_name });
    const tmp_sha = try std.fs.path.join(a, &.{ stage_dir, "archive.sha256" });
    const tmp_dl = try std.fs.path.join(a, &.{ stage_dir, "dl.tmp" });

    const sha_bytes = try fetchBytes(a, io, launch_cwd, env, checksum_url, tmp_sha);
    const expected_hash = try parseChecksumFile(sha_bytes, archive_name);
    const archive_bytes = try fetchBytes(a, io, launch_cwd, env, archive_url, tmp_dl);
    if (!plugin_install.verifySha256(archive_bytes, expected_hash)) return error.UpdateChecksumMismatch;

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_archive, .data = archive_bytes });
    const extract_dir = try std.fs.path.join(a, &.{ stage_dir, "extract" });
    try std.Io.Dir.cwd().createDirPath(io, extract_dir);

    const tar_argv: []const []const u8 = if (is_windows)
        &.{ "tar", "-xf", tmp_archive, "-C", extract_dir }
    else
        &.{ "tar", "-xzf", tmp_archive, "-C", extract_dir };
    const tar_res = std.process.run(a, io, .{
        .argv = tar_argv,
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch return error.UpdateFailed;
    const tar_ok = switch (tar_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!tar_ok) return error.UpdateFailed;

    const extracted_runtime = try std.fs.path.join(a, &.{ extract_dir, release_name });
    const extracted_bin = try std.fs.path.join(a, &.{ extracted_runtime, "bin", bin_name });
    const bin_stat = std.Io.Dir.cwd().statFile(io, extracted_bin, .{}) catch return error.UpdateFailed;
    if (bin_stat.kind != .file) return error.UpdateFailed;

    // Verify extracted binary runs and reports the exact expected version.
    const ver_res = std.process.run(a, io, .{
        .argv = &.{ extracted_bin, "--version" },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch return error.UpdateFailed;
    const expected_ver_line = try std.fmt.allocPrint(a, "zpi {s}", .{target_version});
    if (!std.mem.eql(u8, std.mem.trim(u8, ver_res.stdout, " \t\r\n"), expected_ver_line)) {
        return error.UpdateFailed;
    }

    var rand2: [6]u8 = undefined;
    io.random(&rand2);
    const dest_parent = try std.fmt.allocPrint(a, "{s}/{s}-{s}.{x}", .{ opt_dir, target_version, platform, &rand2 });
    try std.Io.Dir.cwd().createDirPath(io, dest_parent);
    const dest_runtime = try std.fs.path.join(a, &.{ dest_parent, "runtime" });
    try std.Io.Dir.rename(std.Io.Dir.cwd(), extracted_runtime, std.Io.Dir.cwd(), dest_runtime, io);

    const target_bin = try std.fs.path.join(a, &.{ dest_runtime, "bin", bin_name });
    if (is_windows) {
        // Windows locks running .exe files against overwrite, but allows renaming them.
        const old_path = try std.fs.path.join(a, &.{ bin_dir, "zpi.exe.old" });
        std.Io.Dir.cwd().deleteFile(io, old_path) catch {};
        std.Io.Dir.rename(std.Io.Dir.cwd(), link_path, std.Io.Dir.cwd(), old_path, io) catch {};
        const bin_bytes = try std.Io.Dir.cwd().readFileAlloc(io, target_bin, a, .limited(max_archive_bytes));
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = link_path, .data = bin_bytes });
    } else {
        const tmp_link = try std.fmt.allocPrint(a, "{s}/.zpi-link-{x}", .{ bin_dir, &rand2 });
        defer std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};
        try std.Io.Dir.cwd().symLink(io, target_bin, tmp_link, .{});
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_link, std.Io.Dir.cwd(), link_path, io);
    }

    try writer.print("Updated Zpi {s} -> {s} ({s}) at {s}\n", .{ current_version, target_version, platform, link_path });
}

test "parseChecksumFile and normalizeVersion validate release metadata strictly" {
    try std.testing.expectEqualStrings("0.3.4", try normalizeVersion("v0.3.4"));
    try std.testing.expectEqualStrings("0.3.4-rc.1", try normalizeVersion("0.3.4-rc.1"));
    try std.testing.expectError(error.InvalidUpdateVersion, normalizeVersion("not-a-version"));

    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const valid = hash ++ "  zpi-0.3.4-macos-arm64.tar.gz\n";
    try std.testing.expectEqualStrings(hash, try parseChecksumFile(valid, "zpi-0.3.4-macos-arm64.tar.gz"));
    try std.testing.expectError(error.UpdateChecksumMismatch, parseChecksumFile(valid, "other.tar.gz"));
    try std.testing.expectError(error.UpdateChecksumMismatch, parseChecksumFile("short  zpi-0.3.4-macos-arm64.tar.gz", "zpi-0.3.4-macos-arm64.tar.gz"));
}

test "parseArgs parses update flags cleanly" {
    const o1 = try parseArgs(&.{ "--check", "--plugins" });
    try std.testing.expect(o1.check_only and o1.include_plugins and !o1.only_plugins);
    const o2 = try parseArgs(&.{"--only-plugins"});
    try std.testing.expect(o2.only_plugins and o2.include_plugins);
    const o3 = try parseArgs(&.{ "--version", "v0.3.4" });
    try std.testing.expectEqualStrings("v0.3.4", o3.version_override.?);
    try std.testing.expectError(error.InvalidUpdateArguments, parseArgs(&.{"--bogus"}));
}

test "releasePlatformFor preserves Linux headless variant during self-updates" {
    try std.testing.expectEqualStrings("linux-x64-gnu", try releasePlatformFor(.linux, .x86_64, .gnu, true));
    try std.testing.expectEqualStrings("linux-x64-gnu-headless", try releasePlatformFor(.linux, .x86_64, .gnu, false));
    try std.testing.expectEqualStrings("linux-arm64-musl", try releasePlatformFor(.linux, .aarch64, .musl, true));
    try std.testing.expectEqualStrings("linux-arm64-musl-headless", try releasePlatformFor(.linux, .aarch64, .musl, false));
    try std.testing.expectEqualStrings("macos-arm64", try releasePlatformFor(.macos, .aarch64, .none, true));
    try std.testing.expectEqualStrings("macos-arm64", try releasePlatformFor(.macos, .aarch64, .none, false));
    try std.testing.expectEqualStrings("windows-x64", try releasePlatformFor(.windows, .x86_64, .gnu, true));
}
