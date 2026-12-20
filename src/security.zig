//! Pure capability policy evaluation for the opt-in security layer.
//! This module does not start processes, inspect the filesystem, or emit audit records.
const std = @import("std");

pub const Mode = enum { compatibility, secure };
pub const Scope = enum { request, invocation, session, persistent };
pub const Effect = enum { allow, deny };
pub const Decision = enum { allow, deny, invalid };
pub const Outcome = enum { allowed, denied, failed, cancelled, unknown };
pub const max_policy_bytes = 64 * 1024;
pub const Authorization = struct {
    request: Request,
    result: Result,
    event_id: ?u64,
};

pub const Capability = enum {
    filesystem_read,
    filesystem_write,
    process_exec,
    network_connect,
    clipboard_write,
    clipboard_read,
    extension_load,
    native_plugin_load,
    mcp_start,
    rpc_control,

    pub fn parse(value: []const u8) ?Capability {
        inline for (.{
            .{ "filesystem.read", Capability.filesystem_read },
            .{ "filesystem.write", Capability.filesystem_write },
            .{ "process.exec", Capability.process_exec },
            .{ "network.connect", Capability.network_connect },
            .{ "clipboard.write", Capability.clipboard_write },
            .{ "clipboard.read", Capability.clipboard_read },
            .{ "extension.load", Capability.extension_load },
            .{ "native_plugin.load", Capability.native_plugin_load },
            .{ "mcp.start", Capability.mcp_start },
            .{ "rpc.control", Capability.rpc_control },
        }) |entry| if (std.mem.eql(u8, value, entry[0])) return entry[1];
        return null;
    }

    pub fn name(self: Capability) []const u8 {
        return switch (self) {
            .filesystem_read => "filesystem.read",
            .filesystem_write => "filesystem.write",
            .process_exec => "process.exec",
            .network_connect => "network.connect",
            .clipboard_write => "clipboard.write",
            .clipboard_read => "clipboard.read",
            .extension_load => "extension.load",
            .native_plugin_load => "native_plugin.load",
            .mcp_start => "mcp.start",
            .rpc_control => "rpc.control",
        };
    }
};

pub const Source = enum { builtin_tool, mcp, typescript, native_plugin, skill, rpc, provider, session, system };
pub const TargetKind = enum { path, command, url, server, plugin, tool, request };
pub const PolicySource = enum { compatibility, request, invocation, session, persistent, selection, validation, system, approval };

pub const Target = struct {
    kind: TargetKind,
    value: ?[]const u8 = null,
};
pub const Request = struct {
    capability: Capability,
    source: Source,
    target: Target = .{ .kind = .request },
};

pub const TargetMatch = enum { exact, subtree, prefix, origin, host };
pub const ApprovalOutcome = enum { unavailable, approved, approved_session, approved_always, denied };
pub const Grant = struct {
    capability: Capability,
    scope: Scope = .invocation,
    effect: Effect = .allow,
    target_kind: ?TargetKind = null,
    target_value: ?[]const u8 = null,
    target_match: TargetMatch = .exact,
};

pub const ScopeState = struct {
    request: bool = false,
    invocation: bool = true,
    session: bool = false,
    persistent: bool = false,

    fn active(self: ScopeState, scope: Scope) bool {
        return switch (scope) {
            .request => self.request,
            .invocation => self.invocation,
            .session => self.session,
            .persistent => self.persistent,
        };
    }
};

pub const Policy = struct {
    mode: Mode = .compatibility,
    grants: []const Grant = &.{},
    active_scopes: ScopeState = .{},
    consumed_request_grants: []const bool = &.{},
};

pub fn parsePolicy(a: std.mem.Allocator, source: []const u8) ![]Grant {
    const TargetRule = struct { kind: TargetKind, value: []const u8, match: TargetMatch = .exact };
    const Rule = struct { capability: []const u8, effect: Effect, scope: Scope = .persistent, targetKind: ?TargetKind = null, target: ?TargetRule = null };
    const File = struct { version: u32, grants: []const Rule };
    if (source.len > max_policy_bytes) return error.SecurityPolicyTooLarge;
    var parsed = std.json.parseFromSlice(File, a, source, .{ .ignore_unknown_fields = false, .max_value_len = max_policy_bytes }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSecurityPolicy,
    };
    defer parsed.deinit();
    if (parsed.value.version != 1 or parsed.value.grants.len > 256) return error.InvalidSecurityPolicy;
    const grants = try a.alloc(Grant, parsed.value.grants.len);
    var initialized: usize = 0;
    errdefer {
        for (grants[0..initialized]) |grant| if (grant.target_value) |value| a.free(value);
        a.free(grants);
    }
    for (parsed.value.grants, grants, 0..) |entry, *grant, index| {
        if (entry.scope != .persistent) return error.InvalidSecurityPolicy;
        if (entry.targetKind != null) return error.UnsupportedTargetScopedGrant;
        const capability = Capability.parse(entry.capability) orelse return error.InvalidSecurityPolicy;
        const target_kind = if (entry.target) |target| target.kind else null;
        const target_value = if (entry.target) |target| target.value else null;
        const target_match = if (entry.target) |target| target.match else .exact;
        if (target_value) |value| {
            if (value.len == 0 or value.len > 4096 or std.mem.indexOfScalar(u8, value, 0) != null or std.mem.indexOfAny(u8, value, "\r\n") != null or !std.unicode.utf8ValidateSlice(value)) return error.InvalidSecurityPolicy;
            switch (target_kind.?) {
                .path => {
                    if (capability != .filesystem_read and capability != .filesystem_write) return error.InvalidSecurityPolicy;
                    if (target_match != .exact and target_match != .subtree) return error.InvalidSecurityPolicy;
                    if (!std.fs.path.isAbsolute(value)) return error.InvalidSecurityPolicy;
                    const normalized = try std.fs.path.resolveAlloc(a, &.{value});
                    defer a.free(normalized);
                    if (!std.mem.eql(u8, normalized, value)) return error.InvalidSecurityPolicy;
                },
                .command => {
                    if (capability != .process_exec) return error.InvalidSecurityPolicy;
                    switch (target_match) {
                        .exact => {},
                        .prefix => {
                            if (value[0] == ' ' or value[value.len - 1] == ' ' or !isSafePrefixCommand(value)) return error.InvalidSecurityPolicy;
                        },
                        else => return error.InvalidSecurityPolicy,
                    }
                },
                .url => {
                    if (capability != .network_connect) return error.InvalidSecurityPolicy;
                    switch (target_match) {
                        .exact => {
                            const uri = std.Uri.parse(value) catch return error.InvalidSecurityPolicy;
                            if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or
                                !(std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "http"))) return error.InvalidSecurityPolicy;
                        },
                        .origin => {
                            const uri = std.Uri.parse(value) catch return error.InvalidSecurityPolicy;
                            if (uri.host == null or uri.user != null or uri.password != null or uri.fragment != null or uri.query != null or
                                !(std.ascii.eqlIgnoreCase(uri.scheme, "https") or std.ascii.eqlIgnoreCase(uri.scheme, "http"))) return error.InvalidSecurityPolicy;
                            const raw_path = switch (uri.path) {
                                .raw => |p| p,
                                .percent_encoded => |p| p,
                            };
                            if (raw_path.len > 0 and !std.mem.eql(u8, raw_path, "/")) return error.InvalidSecurityPolicy;
                        },
                        .host => {
                            if (!isValidHostPattern(value)) return error.InvalidSecurityPolicy;
                        },
                        else => return error.InvalidSecurityPolicy,
                    }
                },
                else => return error.UnsupportedTargetScopedGrant,
            }
        }
        for (parsed.value.grants[0..index]) |prior| {
            const prior_kind = if (prior.target) |target| target.kind else prior.targetKind;
            const prior_value = if (prior.target) |target| target.value else null;
            const prior_match = if (prior.target) |target| target.match else .exact;
            const same_value = if (prior_value) |value| if (target_value) |current| std.mem.eql(u8, value, current) else false else target_value == null;
            if (std.mem.eql(u8, prior.capability, entry.capability) and prior.scope == entry.scope and prior.effect == entry.effect and prior_kind == target_kind and prior_match == target_match and same_value) return error.InvalidSecurityPolicy;
        }
        grant.* = .{
            .capability = capability,
            .scope = .persistent,
            .effect = entry.effect,
            .target_kind = target_kind,
            .target_value = if (target_value) |value| try a.dupe(u8, value) else null,
            .target_match = target_match,
        };
        initialized += 1;
    }
    return grants;
}

pub const Result = struct {
    decision: Decision,
    policy_source: PolicySource,
    reason: []const u8,
    consume: ?usize = null,

    pub fn allowed(self: Result) bool {
        return self.decision == .allow;
    }
};

pub fn evaluate(policy: Policy, request: Request) Result {
    for (policy.grants, 0..) |grant, index| {
        if (grant.scope == .request and index < policy.consumed_request_grants.len and policy.consumed_request_grants[index]) continue;
        if (!policy.active_scopes.active(grant.scope) or grant.capability != request.capability or grant.effect != .deny) continue;
        if (!targetMatches(grant, request.target)) continue;
        return .{ .decision = .deny, .policy_source = scopePolicySource(grant.scope), .reason = "explicit-deny" };
    }
    var matching_grant: ?usize = null;
    for (policy.grants, 0..) |grant, index| {
        if (grant.scope == .request and index < policy.consumed_request_grants.len and policy.consumed_request_grants[index]) continue;
        if (!policy.active_scopes.active(grant.scope) or grant.capability != request.capability or grant.effect != .allow) continue;
        if (!targetMatches(grant, request.target)) continue;
        // Prefer an ongoing grant over consuming a redundant one-shot grant.
        if (matching_grant == null or policy.grants[matching_grant.?].scope == .request) matching_grant = index;
        if (grant.scope != .request) break;
    }
    if (matching_grant) |index| {
        const scope = policy.grants[index].scope;
        return .{
            .decision = .allow,
            .policy_source = scopePolicySource(scope),
            .reason = "explicit-grant",
            .consume = if (scope == .request) index else null,
        };
    }
    if (policy.mode == .compatibility) return .{
        .decision = .allow,
        .policy_source = .compatibility,
        .reason = "compatibility-implicit-allow",
    };
    return .{ .decision = .deny, .policy_source = .validation, .reason = "missing-grant" };
}

fn targetMatches(grant: Grant, target: Target) bool {
    if (grant.target_kind) |kind| if (kind != target.kind) return false;
    if (grant.target_value) |expected| {
        const actual = target.value orelse return false;
        return switch (grant.target_match) {
            .exact => std.mem.eql(u8, actual, expected),
            .subtree => target.kind == .path and pathSubtreeMatches(actual, expected),
            .prefix => target.kind == .command and commandPrefixMatches(actual, expected, grant.effect),
            .origin => target.kind == .url and urlOriginMatches(actual, expected),
            .host => target.kind == .url and urlHostMatches(actual, expected),
        };
    }
    return true;
}

fn pathSubtreeMatches(actual: []const u8, expected: []const u8) bool {
    if (!std.fs.path.isAbsolute(actual)) return false;
    if (comptime @import("builtin").target.os.tag == .windows) {
        const norm_exp = std.mem.trimEnd(u8, expected, "/\\");
        const norm_act = std.mem.trimEnd(u8, actual, "/\\");
        if (norm_act.len < norm_exp.len) return false;
        for (norm_act[0..norm_exp.len], norm_exp) |ca, ce| {
            const na: u8 = if (ca == '/') '\\' else std.ascii.toLower(ca);
            const ne: u8 = if (ce == '/') '\\' else std.ascii.toLower(ce);
            if (na != ne) return false;
        }
        if (norm_act.len == norm_exp.len) return true;
        if (norm_exp.len == 2 and std.ascii.isAlphabetic(norm_exp[0]) and norm_exp[1] == ':') {
            return norm_act[2] == '\\' or norm_act[2] == '/';
        }
        return norm_act[norm_exp.len] == '\\' or norm_act[norm_exp.len] == '/';
    }
    return std.mem.eql(u8, actual, expected) or (std.mem.startsWith(u8, actual, expected) and
        (std.mem.eql(u8, expected, "/") or actual[expected.len] == '/'));
}

fn isSafePrefixCommand(command: []const u8) bool {
    if (command.len == 0) return false;
    for (command) |c| {
        if (c < 0x20 or c > 0x7e) return false;
        switch (c) {
            ';', '|', '&', '$', '`', '(', ')', '<', '>', '\\', '\'', '"', '#', '*', '?', '[', ']', '{', '}', '~' => return false,
            else => {},
        }
    }
    return true;
}

fn isShellBoundary(c: u8) bool {
    return c == ' ' or c == '\t' or c == ';' or c == '|' or c == '&' or c == '\n' or c == '\r';
}

fn commandPrefixMatches(actual: []const u8, expected: []const u8, effect: Effect) bool {
    if (actual.len < expected.len) return false;
    if (!std.mem.startsWith(u8, actual, expected)) return false;
    if (effect == .allow) {
        if (!isSafePrefixCommand(actual)) return false;
        return actual.len == expected.len or actual[expected.len] == ' ';
    }
    // For explicit deny rules, match even when trailing shell operators appear so
    // chained commands cannot bypass a deny prefix.
    return actual.len == expected.len or isShellBoundary(actual[expected.len]);
}

fn uriHostRaw(uri: std.Uri) ?[]const u8 {
    const host = uri.host orelse return null;
    return switch (host) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}

fn effectivePort(uri: std.Uri) ?u16 {
    if (uri.port) |p| return p;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) return 80;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return 443;
    return null;
}

fn isValidHostPattern(host: []const u8) bool {
    if (host.len == 0 or host.len > 255) return false;
    if (host[0] == '[' and host[host.len - 1] == ']') {
        if (host.len < 4) return false;
        for (host[1 .. host.len - 1]) |c| {
            if (!(std.ascii.isHex(c) or c == ':')) return false;
        }
        return true;
    }
    for (host) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    }
    return host[0] != '.' and host[host.len - 1] != '.';
}

fn urlOriginMatches(actual: []const u8, expected: []const u8) bool {
    const actual_uri = std.Uri.parse(actual) catch return false;
    const expected_uri = std.Uri.parse(expected) catch return false;
    if (actual_uri.user != null or actual_uri.password != null) return false;
    if (!std.ascii.eqlIgnoreCase(actual_uri.scheme, expected_uri.scheme)) return false;
    const actual_host = uriHostRaw(actual_uri) orelse return false;
    const expected_host = uriHostRaw(expected_uri) orelse return false;
    if (!std.ascii.eqlIgnoreCase(actual_host, expected_host)) return false;
    const actual_port = effectivePort(actual_uri) orelse return false;
    const expected_port = effectivePort(expected_uri) orelse return false;
    return actual_port == expected_port;
}

fn urlHostMatches(actual: []const u8, expected: []const u8) bool {
    const actual_uri = std.Uri.parse(actual) catch return false;
    if (actual_uri.user != null or actual_uri.password != null) return false;
    if (!(std.ascii.eqlIgnoreCase(actual_uri.scheme, "http") or std.ascii.eqlIgnoreCase(actual_uri.scheme, "https"))) return false;
    const actual_host = uriHostRaw(actual_uri) orelse return false;
    return std.ascii.eqlIgnoreCase(actual_host, expected);
}

pub fn require(policy: Policy, request: Request) error{CapabilityDenied}!Result {
    const result = evaluate(policy, request);
    if (!result.allowed()) return error.CapabilityDenied;
    return result;
}

test "versioned security policy parser validates scopes and rejects unknown values" {
    const grants = try parsePolicy(std.testing.allocator, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"scope\":\"persistent\",\"effect\":\"allow\"},{\"capability\":\"network.connect\",\"scope\":\"persistent\",\"effect\":\"deny\"}]}");
    defer std.testing.allocator.free(grants);
    try std.testing.expectEqual(@as(usize, 2), grants.len);
    try std.testing.expectEqual(Scope.persistent, grants[0].scope);
    try std.testing.expectEqual(Effect.deny, grants[1].effect);
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(std.testing.allocator, "{\"version\":2,\"grants\":[]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(std.testing.allocator, "{\"version\":1,\"grants\":[{\"capability\":\"unknown\",\"scope\":\"persistent\",\"effect\":\"allow\"}]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(std.testing.allocator, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"scope\":\"invocation\",\"effect\":\"allow\"}]}"));
}

test "reasonForOutcome maps every terminal state to a stable identifier" {
    try std.testing.expectEqualStrings("allowed", reasonForOutcome(.allowed));
    try std.testing.expectEqualStrings("denied", reasonForOutcome(.denied));
    try std.testing.expectEqualStrings("failed", reasonForOutcome(.failed));
    try std.testing.expectEqualStrings("cancelled", reasonForOutcome(.cancelled));
    try std.testing.expectEqualStrings("unknown", reasonForOutcome(.unknown));
}

pub fn reasonForOutcome(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .allowed => "allowed",
        .denied => "denied",
        .failed => "failed",
        .cancelled => "cancelled",
        .unknown => "unknown",
    };
}

fn scopePolicySource(scope: Scope) PolicySource {
    return switch (scope) {
        .request => .request,
        .invocation => .invocation,
        .session => .session,
        .persistent => .persistent,
    };
}

test "capability names are stable and reject unknown values" {
    const cases = .{
        .{ Capability.filesystem_read, "filesystem.read" },
        .{ Capability.filesystem_write, "filesystem.write" },
        .{ Capability.process_exec, "process.exec" },
        .{ Capability.network_connect, "network.connect" },
        .{ Capability.clipboard_write, "clipboard.write" },
        .{ Capability.clipboard_read, "clipboard.read" },
        .{ Capability.extension_load, "extension.load" },
        .{ Capability.native_plugin_load, "native_plugin.load" },
        .{ Capability.mcp_start, "mcp.start" },
        .{ Capability.rpc_control, "rpc.control" },
    };
    inline for (cases) |case| try std.testing.expectEqual(case[0], Capability.parse(case[1]).?);
    try std.testing.expect(Capability.parse("filesystem") == null);
    try std.testing.expect(Capability.parse("*") == null);
}

test "compatibility mode preserves implicit allow" {
    const result = evaluate(.{}, .{ .capability = .filesystem_write, .source = .builtin_tool, .target = .{ .kind = .path } });
    try std.testing.expect(result.allowed());
    try std.testing.expectEqual(PolicySource.compatibility, result.policy_source);
    try std.testing.expectEqualStrings("compatibility-implicit-allow", result.reason);
}

test "secure mode denies missing grants and allows matching capability and target kind" {
    const request: Request = .{ .capability = .filesystem_write, .source = .builtin_tool, .target = .{ .kind = .path } };
    const denied = evaluate(.{ .mode = .secure }, request);
    try std.testing.expectEqual(Decision.deny, denied.decision);
    try std.testing.expectEqualStrings("missing-grant", denied.reason);

    const allowed = evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .filesystem_write, .target_kind = .path, .scope = .invocation }} }, request);
    try std.testing.expect(allowed.allowed());
    try std.testing.expectEqual(PolicySource.invocation, allowed.policy_source);
    try std.testing.expectEqualStrings("explicit-grant", allowed.reason);
    try std.testing.expectError(error.CapabilityDenied, require(.{ .mode = .secure }, request));
    try std.testing.expect((try require(.{ .mode = .secure, .grants = &.{.{ .capability = .filesystem_write }} }, request)).allowed());
    const target_mismatch = evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .filesystem_write, .target_kind = .command }} }, request);
    try std.testing.expectEqual(Decision.deny, target_mismatch.decision);
}

test "explicit deny wins regardless of rule order" {
    const request: Request = .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command } };
    const denied = evaluate(.{ .mode = .secure, .grants = &.{
        .{ .capability = .process_exec, .target_kind = .command },
        .{ .capability = .process_exec, .target_kind = .command, .effect = .deny },
    } }, request);
    try std.testing.expectEqual(Decision.deny, denied.decision);
    try std.testing.expectEqual(PolicySource.invocation, denied.policy_source);
    try std.testing.expectEqualStrings("explicit-deny", denied.reason);
}

test "grant scopes are evaluated only during their declared lifecycle" {
    const request: Request = .{ .capability = .native_plugin_load, .source = .native_plugin, .target = .{ .kind = .plugin } };
    const grants = &.{Grant{ .capability = .native_plugin_load, .scope = .invocation, .target_kind = .plugin }};
    try std.testing.expect(evaluate(.{ .mode = .secure, .grants = grants, .active_scopes = .{ .invocation = true } }, request).allowed());
    const expired = evaluate(.{ .mode = .secure, .grants = grants, .active_scopes = .{ .invocation = false } }, request);
    try std.testing.expectEqual(Decision.deny, expired.decision);
    const request_scope = evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .native_plugin_load, .scope = .request }}, .active_scopes = .{ .request = true } }, request);
    try std.testing.expect(request_scope.allowed());
    try std.testing.expectEqual(@as(?usize, 0), request_scope.consume);
    try std.testing.expectEqual(Decision.deny, evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .native_plugin_load, .scope = .request }}, .active_scopes = .{ .request = true }, .consumed_request_grants = &.{true} }, request).decision);
    const session_scope = evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .native_plugin_load, .scope = .session }}, .active_scopes = .{ .session = true } }, request);
    try std.testing.expect(session_scope.allowed());
    const persistent = evaluate(.{ .mode = .secure, .grants = &.{.{ .capability = .native_plugin_load, .scope = .persistent }}, .active_scopes = .{ .persistent = true } }, request);
    try std.testing.expect(persistent.allowed());
}

test "explicit grants remain authoritative in compatibility mode" {
    const request: Request = .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command } };
    const result = evaluate(.{ .grants = &.{.{ .capability = .process_exec, .effect = .deny }} }, request);
    try std.testing.expectEqual(Decision.deny, result.decision);
    try std.testing.expectEqualStrings("explicit-deny", result.reason);
}

test "one-shot grants authorize exactly once and other scopes follow lifetime" {
    const request: Request = .{ .capability = .filesystem_write, .source = .builtin_tool, .target = .{ .kind = .path } };
    const once = &.{Grant{ .capability = .filesystem_write, .scope = .request }};
    const first = evaluate(.{ .mode = .secure, .grants = once, .active_scopes = .{ .request = true } }, request);
    try std.testing.expect(first.allowed());
    try std.testing.expectEqual(@as(?usize, 0), first.consume);
    const consumed = evaluate(.{ .mode = .secure, .grants = once, .active_scopes = .{ .request = true }, .consumed_request_grants = &.{true} }, request);
    try std.testing.expectEqual(Decision.deny, consumed.decision);

    const session = &.{Grant{ .capability = .filesystem_write, .scope = .session }};
    try std.testing.expect(evaluate(.{ .mode = .secure, .grants = session, .active_scopes = .{ .session = true } }, request).allowed());
    try std.testing.expectEqual(Decision.deny, evaluate(.{ .mode = .secure, .grants = session, .active_scopes = .{ .session = false } }, request).decision);

    const persistent = &.{Grant{ .capability = .filesystem_write, .scope = .persistent }};
    try std.testing.expect(evaluate(.{ .mode = .secure, .grants = persistent, .active_scopes = .{ .persistent = true } }, request).allowed());
    try std.testing.expectEqual(Decision.deny, evaluate(.{ .mode = .secure, .grants = persistent, .active_scopes = .{ .persistent = false } }, request).decision);

    const mixed = &.{
        Grant{ .capability = .filesystem_write, .scope = .session },
        Grant{ .capability = .filesystem_write, .scope = .invocation },
    };
    try std.testing.expect(evaluate(.{ .mode = .secure, .grants = mixed, .active_scopes = .{ .invocation = true, .session = false } }, request).allowed());
}

test "expired session grants do not override independent active grants" {
    const grants = &.{
        Grant{ .capability = .filesystem_write, .scope = .session },
        Grant{ .capability = .process_exec },
    };
    const policy: Policy = .{ .mode = .secure, .grants = grants };
    try std.testing.expect(evaluate(policy, .{ .capability = .process_exec, .source = .system }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .filesystem_write, .source = .system }).allowed());
}

test "target-scoped rules match exact commands and path subtrees" {
    const request: Request = .{ .capability = .process_exec, .source = .system, .target = .{ .kind = .command, .value = "/bin/git" } };
    const exact = Grant{ .capability = .process_exec, .scope = .persistent, .target_kind = .command, .target_value = "/bin/git" };
    try std.testing.expect(evaluate(.{ .mode = .secure, .grants = &.{exact}, .active_scopes = .{ .persistent = true } }, request).allowed());
    const subtree = Grant{ .capability = .filesystem_write, .scope = .persistent, .target_kind = .path, .target_value = "/workspace", .target_match = .subtree };
    const policy = Policy{ .mode = .secure, .grants = &.{subtree}, .active_scopes = .{ .persistent = true } };
    try std.testing.expect(evaluate(policy, .{ .capability = .filesystem_write, .source = .system, .target = .{ .kind = .path, .value = "/workspace/file" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .filesystem_write, .source = .system, .target = .{ .kind = .path, .value = "/workspace-other/file" } }).allowed());
}

test "targeted rules distinguish overlapping effects" {
    const request: Request = .{ .capability = .process_exec, .source = .system, .target = .{ .kind = .command, .value = "/bin/git" } };
    const grants = &.{
        Grant{ .capability = .process_exec, .scope = .persistent, .effect = .allow },
        Grant{ .capability = .process_exec, .scope = .persistent, .effect = .deny, .target_kind = .command, .target_value = "/bin/git" },
    };
    const denied = evaluate(.{ .mode = .secure, .grants = grants, .active_scopes = .{ .persistent = true } }, request);
    try std.testing.expectEqual(Decision.deny, denied.decision);
    try std.testing.expectEqualStrings("explicit-deny", denied.reason);
}

test "security policy parser validates version fields and grant scope" {
    const a = std.testing.allocator;
    const grants = try parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"scope\":\"persistent\",\"effect\":\"allow\"}]}");
    defer a.free(grants);
    try std.testing.expectEqual(@as(usize, 1), grants.len);
    try std.testing.expectEqual(Capability.process_exec, grants[0].capability);
    try std.testing.expectEqual(Scope.persistent, grants[0].scope);
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":2,\"grants\":[]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"unknown\",\"scope\":\"persistent\",\"effect\":\"allow\"}]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"scope\":\"invocation\",\"effect\":\"allow\"}]}"));
    const targeted = try parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"scope\":\"persistent\",\"effect\":\"allow\",\"target\":{\"kind\":\"command\",\"value\":\"/bin/git\",\"match\":\"exact\"}}]}");
    defer {
        if (targeted[0].target_value) |value| a.free(value);
        a.free(targeted);
    }
    try std.testing.expectEqualStrings("/bin/git", targeted[0].target_value.?);
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"effect\":\"allow\",\"target\":{\"kind\":\"command\",\"value\":\"git\",\"match\":\"subtree\"}}]}"));
    // A later invalid grant must release values allocated for earlier rules.
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"effect\":\"allow\",\"target\":{\"kind\":\"command\",\"value\":\"git status\"}},{\"capability\":\"unknown\",\"effect\":\"allow\"}]}"));
}

test "command prefix and network origin/host rules enforce safe boundaries" {
    const a = std.testing.allocator;
    const grants = try parsePolicy(a,
        \\{"version":1,"grants":[
        \\  {"capability":"process.exec","effect":"allow","target":{"kind":"command","value":"git","match":"prefix"}},
        \\  {"capability":"process.exec","effect":"deny","target":{"kind":"command","value":"git push","match":"prefix"}},
        \\  {"capability":"network.connect","effect":"allow","target":{"kind":"url","value":"https://api.example.com","match":"origin"}},
        \\  {"capability":"network.connect","effect":"allow","target":{"kind":"url","value":"docs.example.org","match":"host"}},
        \\  {"capability":"network.connect","effect":"deny","target":{"kind":"url","value":"https://api.example.com/secret","match":"exact"}}
        \\]}
    );
    defer {
        for (grants) |g| if (g.target_value) |v| a.free(v);
        a.free(grants);
    }
    const policy: Policy = .{ .mode = .secure, .grants = grants, .active_scopes = .{ .persistent = true } };
    // Safe command prefix matches at word boundary only and blocks shell injection.
    try std.testing.expect(evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "git status" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "git-evil" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "git status; rm -rf /" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "git status && curl evil" } }).allowed());
    // Explicit deny prefix blocks even chained commands.
    const deny_push = evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "git push; echo hi" } });
    try std.testing.expectEqual(Decision.deny, deny_push.decision);
    try std.testing.expectEqualStrings("explicit-deny", deny_push.reason);
    // Network origin matches scheme+host+port (including default 443) and rejects different scheme/port/host.
    try std.testing.expect(evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "https://API.EXAMPLE.COM:443/v1/items" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "http://api.example.com/v1/items" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "https://api.example.com:8443/v1/items" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "https://api.example.com/secret" } }).allowed());
    // Host rule matches exact hostname case-insensitively and rejects suffix confusion.
    try std.testing.expect(evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "http://docs.example.org:8080/guide" } }).allowed());
    try std.testing.expect(!evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "https://evil-docs.example.org/guide" } }).allowed());
    // Invalid rule shapes are rejected fail-closed.
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"process.exec\",\"effect\":\"allow\",\"target\":{\"kind\":\"command\",\"value\":\"git;sh\",\"match\":\"prefix\"}}]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"network.connect\",\"effect\":\"allow\",\"target\":{\"kind\":\"url\",\"value\":\"https://api.example.com/path\",\"match\":\"origin\"}}]}"));
    try std.testing.expectError(error.InvalidSecurityPolicy, parsePolicy(a, "{\"version\":1,\"grants\":[{\"capability\":\"network.connect\",\"effect\":\"allow\",\"target\":{\"kind\":\"url\",\"value\":\"https://host\",\"match\":\"host\"}}]}"));
}

/// Derive a safe persistent allow rule from an interactive approval request
/// (e.g. command prefix for `process.exec`, parent subtree for `filesystem.*`,
/// host rule for `network.connect`). Falls back to exact or capability grant.
pub fn derivePersistentGrant(a: std.mem.Allocator, request: Request) !Grant {
    const raw = request.target.value orelse return .{
        .capability = request.capability,
        .scope = .persistent,
        .effect = .allow,
    };
    switch (request.target.kind) {
        .command => if (request.capability == .process_exec) {
            if (isSafePrefixCommand(raw)) {
                var tok = std.mem.tokenizeAny(u8, raw, " \t");
                const first = tok.next() orelse return .{ .capability = request.capability, .scope = .persistent, .effect = .allow };
                const second = tok.next();
                const is_subcommand_cli = blk: {
                    inline for (.{ "git", "zig", "cargo", "npm", "pnpm", "yarn", "bun", "go", "docker", "kubectl", "gh", "uv", "pip", "brew", "jj", "hg", "nix", "zpi" }) |cli| {
                        if (std.mem.eql(u8, first, cli)) break :blk true;
                    }
                    break :blk false;
                };
                const prefix = if (is_subcommand_cli and second != null) blk: {
                    const s = second.?;
                    if (!std.mem.startsWith(u8, s, "-") and std.mem.indexOfScalar(u8, s, '/') == null and std.mem.indexOfScalar(u8, s, '.') == null)
                        break :blk try std.fmt.allocPrint(a, "{s} {s}", .{ first, s });
                    break :blk try a.dupe(u8, first);
                } else try a.dupe(u8, first);
                if (isSafePrefixCommand(prefix)) {
                    return .{
                        .capability = .process_exec,
                        .scope = .persistent,
                        .effect = .allow,
                        .target_kind = .command,
                        .target_value = prefix,
                        .target_match = .prefix,
                    };
                }
                a.free(prefix);
            }
            if (raw.len > 0 and raw.len <= 4096 and std.mem.indexOfAny(u8, raw, "\r\n\x00") == null and std.unicode.utf8ValidateSlice(raw)) {
                return .{
                    .capability = .process_exec,
                    .scope = .persistent,
                    .effect = .allow,
                    .target_kind = .command,
                    .target_value = try a.dupe(u8, raw),
                    .target_match = .exact,
                };
            }
        },
        .path => if (request.capability == .filesystem_read or request.capability == .filesystem_write) {
            if (std.fs.path.isAbsolute(raw) and std.unicode.utf8ValidateSlice(raw) and std.mem.indexOfAny(u8, raw, "\r\n\x00") == null) {
                const norm = try std.fs.path.resolveAlloc(a, &.{raw});
                defer a.free(norm);
                const dir = std.fs.path.dirname(norm) orelse norm;
                return .{
                    .capability = request.capability,
                    .scope = .persistent,
                    .effect = .allow,
                    .target_kind = .path,
                    .target_value = try a.dupe(u8, dir),
                    .target_match = .subtree,
                };
            }
        },
        .url => if (request.capability == .network_connect) {
            if (std.Uri.parse(raw)) |uri| {
                if (uriHostRaw(uri)) |host| {
                    if (isValidHostPattern(host)) {
                        const lower = try a.alloc(u8, host.len);
                        for (host, lower) |c, *dst| dst.* = std.ascii.toLower(c);
                        return .{
                            .capability = .network_connect,
                            .scope = .persistent,
                            .effect = .allow,
                            .target_kind = .url,
                            .target_value = lower,
                            .target_match = .host,
                        };
                    }
                }
            } else |_| {}
        },
        else => {},
    }
    return .{
        .capability = request.capability,
        .scope = .persistent,
        .effect = .allow,
    };
}

/// Serialize persistent grants to a v1 JSON security policy document parseable by `parsePolicy`.
pub fn serializePolicy(a: std.mem.Allocator, grants: []const Grant) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("version");
    try json.write(@as(u32, 1));
    try json.objectField("grants");
    try json.beginArray();
    for (grants) |grant| {
        if (grant.scope != .persistent) continue;
        try json.beginObject();
        try json.objectField("capability");
        try json.write(grant.capability.name());
        try json.objectField("effect");
        try json.write(@tagName(grant.effect));
        try json.objectField("scope");
        try json.write("persistent");
        if (grant.target_kind) |kind| if (grant.target_value) |val| {
            try json.objectField("target");
            try json.beginObject();
            try json.objectField("kind");
            try json.write(@tagName(kind));
            try json.objectField("value");
            try json.write(val);
            try json.objectField("match");
            try json.write(@tagName(grant.target_match));
            try json.endObject();
        };
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    return out.toOwnedSlice();
}

test "derivePersistentGrant creates safe scoped rules and round-trips through serializePolicy/parsePolicy" {
    const a = std.testing.allocator;
    const g_cmd = try derivePersistentGrant(a, .{
        .capability = .process_exec,
        .source = .builtin_tool,
        .target = .{ .kind = .command, .value = "zig build test" },
    });
    defer if (g_cmd.target_value) |v| a.free(v);
    try std.testing.expectEqual(TargetMatch.prefix, g_cmd.target_match);
    try std.testing.expectEqualStrings("zig build", g_cmd.target_value.?);

    const is_win = comptime @import("builtin").target.os.tag == .windows;
    const sample_file = if (is_win) "C:\\tmp\\workspace\\中文文件.txt" else "/tmp/workspace/中文文件.txt";
    const expected_dir = if (is_win) "C:\\tmp\\workspace" else "/tmp/workspace";
    const sample_sub = if (is_win) "C:\\tmp\\workspace\\sub\\a.zig" else "/tmp/workspace/sub/a.zig";

    const g_path = try derivePersistentGrant(a, .{
        .capability = .filesystem_write,
        .source = .builtin_tool,
        .target = .{ .kind = .path, .value = sample_file },
    });
    defer if (g_path.target_value) |v| a.free(v);
    try std.testing.expectEqual(TargetMatch.subtree, g_path.target_match);
    try std.testing.expectEqualStrings(expected_dir, g_path.target_value.?);

    const g_url = try derivePersistentGrant(a, .{
        .capability = .network_connect,
        .source = .builtin_tool,
        .target = .{ .kind = .url, .value = "https://Docs.Example.org/api" },
    });
    defer if (g_url.target_value) |v| a.free(v);
    try std.testing.expectEqual(TargetMatch.host, g_url.target_match);
    try std.testing.expectEqualStrings("docs.example.org", g_url.target_value.?);

    const serialized = try serializePolicy(a, &.{ g_cmd, g_path, g_url });
    defer a.free(serialized);
    const parsed = try parsePolicy(a, serialized);
    defer {
        for (parsed) |g| if (g.target_value) |v| a.free(v);
        a.free(parsed);
    }
    try std.testing.expectEqual(@as(usize, 3), parsed.len);
    const policy: Policy = .{ .mode = .secure, .grants = parsed, .active_scopes = .{ .persistent = true } };
    try std.testing.expect(evaluate(policy, .{ .capability = .process_exec, .source = .builtin_tool, .target = .{ .kind = .command, .value = "zig build install" } }).allowed());
    try std.testing.expect(evaluate(policy, .{ .capability = .filesystem_write, .source = .builtin_tool, .target = .{ .kind = .path, .value = sample_sub } }).allowed());
    try std.testing.expect(evaluate(policy, .{ .capability = .network_connect, .source = .builtin_tool, .target = .{ .kind = .url, .value = "https://docs.example.org/other" } }).allowed());
}
