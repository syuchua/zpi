//! Unified OAuth 2.0 / 2.1 & `auth.json` credential engine.
//!
//! Supports:
//! - `openai-codex` (ChatGPT Plus/Pro OAuth 2.0 PKCE + localhost:1455 / manual fallback)
//! - `github-copilot` (GitHub OAuth Device Flow RFC 8628 + Copilot session token exchange)
//! - `anthropic` / `claude` (Anthropic OAuth 2.0 PKCE + paste-code flow + Bearer refresh)
//! - `gemini` / `google-gemini-cli` (Google OAuth 2.0 PKCE + loopback callback + refresh)
//! - `openrouter` (Official OpenRouter PKCE code -> API key exchange)
//! - `opencode-go` / `opencode` (OpenCode Go subscription token login)
//! - `mcp:<server>` (MCP OAuth 2.1: RFC 9728 PRM + RFC 8414 AS Metadata + DCR + PKCE + RFC 8707 resource)
//!
//! Security invariants:
//! - Credentials are persisted atomically to `~/.zpi/agent/auth.json` with mode `0600`.
//! - Never prints access tokens, refresh tokens, client secrets, or API keys.
const std = @import("std");
const builtin = @import("builtin");
const catalog = @import("catalog");
const mcp_config = @import("mcp_config");
const http_headers = @import("http_headers");

pub const max_auth_bytes: usize = 2 * 1024 * 1024;
pub const max_http_bytes: usize = 2 * 1024 * 1024;
pub const expiry_skew_seconds: i64 = 60;

pub const CredentialKind = enum {
    oauth,
    api_key,

    pub fn label(self: CredentialKind) []const u8 {
        return switch (self) {
            .oauth => "oauth",
            .api_key => "api_key",
        };
    }
};

pub const StoredCredential = struct {
    kind: CredentialKind = .oauth,
    access: []const u8,
    refresh: ?[]const u8 = null,
    expires: i64 = 0,
    account_id: ?[]const u8 = null,
    endpoint: ?[]const u8 = null,
    token_endpoint: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    resource: ?[]const u8 = null,
    scope: ?[]const u8 = null,
};

pub const NamedCredential = struct {
    provider: []const u8,
    cred: StoredCredential,
};

pub const ResolvedAuth = struct {
    token: []const u8,
    is_oauth: bool,
    endpoint_override: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    extra_headers: []const std.http.Header = &.{},
    refreshed: bool = false,
};

pub const LoginOptions = struct {
    provider: []const u8,
    manual: bool = false,
    no_browser: bool = false,
    use_stdin: bool = false,
    code_override: ?[]const u8 = null,
    stdin_override: ?[]const u8 = null,
    client_id_override: ?[]const u8 = null,
    client_secret_override: ?[]const u8 = null,
    scope_override: ?[]const u8 = null,
    callback_timeout_ms: i64 = 180_000,
    /// When set, runs MCP OAuth 2.1 discovery & login against this remote MCP URL.
    mcp_url: ?[]const u8 = null,
};

pub const LoginResult = struct {
    provider: []const u8,
    kind: CredentialKind,
    auth_path: []const u8,
    expires: i64 = 0,
    has_refresh: bool = false,
};

pub const PkcePair = struct {
    verifier: []const u8,
    challenge: []const u8,
    state: []const u8,
};

// Default public OAuth constants aligned with official CLIs & pi/opencode conventions.
pub const codex_default_auth_url = "https://auth.openai.com/oauth/authorize";
pub const codex_default_token_url = "https://auth.openai.com/oauth/token";
pub const codex_default_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const codex_default_port: u16 = 1455;

pub const copilot_default_device_url = "https://github.com/login/device/code";
pub const copilot_default_token_url = "https://github.com/login/oauth/access_token";
pub const copilot_default_exchange_url = "https://api.github.com/copilot_internal/v2/token";
pub const copilot_default_client_id = "Iv1.b507a08c87ecfe98";

pub const anthropic_default_auth_url = "https://claude.ai/oauth/authorize";
pub const anthropic_default_token_url = "https://console.anthropic.com/v1/oauth/token";
pub const anthropic_default_redirect_uri = "https://console.anthropic.com/oauth/code/callback";
pub const anthropic_default_client_id = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";

pub const gemini_default_auth_url = "https://accounts.google.com/o/oauth2/v2/auth";
pub const gemini_default_token_url = "https://oauth2.googleapis.com/token";
pub const gemini_default_client_id = "1056842563084-862rokg1g71ci9mli67el70ejmbkrhik.apps.googleusercontent.com";
pub const gemini_default_scope = "openid email profile https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/generative-language.retriever";

pub const openrouter_default_auth_url = "https://openrouter.ai/auth";
pub const openrouter_default_keys_url = "https://openrouter.ai/api/v1/auth/keys";

pub const opencode_default_auth_url = "https://opencode.ai/auth";

pub fn authFilePath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("ZPI_AUTH_FILE")) |explicit| {
        if (explicit.len > 0) return try allocator.dupe(u8, explicit);
    }
    if (env.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(allocator, &.{ dir, "auth.json" });
    }
    const home = env.get("HOME") orelse return null;
    return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent", "auth.json" });
}

pub fn nowEpochSeconds(io: std.Io) i64 {
    const now = std.Io.Clock.real.now(io);
    return @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_s));
}

pub fn normalizeAuthKey(provider: []const u8) []const u8 {
    if (std.mem.startsWith(u8, provider, "mcp:")) return provider;
    return catalog.normalizeProviderAlias(provider);
}

pub fn loadAll(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]NamedCredential {
    const path = (try authFilePath(allocator, env)) orelse return &.{};
    const root = try readAuthRootOrEmpty(allocator, io, path);
    var out: std.ArrayList(NamedCredential) = .empty;
    var it = root.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const cred = parseStoredCredential(allocator, kv.value_ptr.*) orelse continue;
        try out.append(allocator, .{
            .provider = try allocator.dupe(u8, kv.key_ptr.*),
            .cred = cred,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, provider: []const u8) !?StoredCredential {
    const path = (try authFilePath(allocator, env)) orelse return null;
    const root = try readAuthRootOrEmpty(allocator, io, path);
    const key = normalizeAuthKey(provider);
    if (root.get(key)) |val| {
        return parseStoredCredential(allocator, val);
    }
    // Fallback to raw key if caller passed an alias stored under original name.
    if (!std.mem.eql(u8, key, provider)) {
        if (root.get(provider)) |val| {
            return parseStoredCredential(allocator, val);
        }
    }
    return null;
}

pub fn save(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    provider: []const u8,
    cred: StoredCredential,
) ![]const u8 {
    const path = (try authFilePath(allocator, env)) orelse return error.MissingHome;
    var root = try readAuthRootOrEmpty(allocator, io, path);
    const key = normalizeAuthKey(provider);

    var obj: std.json.ObjectMap = .empty;
    try obj.put(allocator, "type", .{ .string = cred.kind.label() });
    if (cred.kind == .api_key) {
        try obj.put(allocator, "key", .{ .string = cred.access });
    } else {
        try obj.put(allocator, "access", .{ .string = cred.access });
    }
    if (cred.refresh) |r| if (r.len > 0) try obj.put(allocator, "refresh", .{ .string = r });
    if (cred.expires > 0) try obj.put(allocator, "expires", .{ .integer = cred.expires });
    if (cred.account_id) |acc| if (acc.len > 0) try obj.put(allocator, "accountId", .{ .string = acc });
    if (cred.endpoint) |ep| if (ep.len > 0) try obj.put(allocator, "endpoint", .{ .string = ep });
    if (cred.token_endpoint) |te| if (te.len > 0) try obj.put(allocator, "tokenEndpoint", .{ .string = te });
    if (cred.client_id) |cid| if (cid.len > 0) try obj.put(allocator, "clientId", .{ .string = cid });
    if (cred.client_secret) |cs| if (cs.len > 0) try obj.put(allocator, "clientSecret", .{ .string = cs });
    if (cred.resource) |res| if (res.len > 0) try obj.put(allocator, "resource", .{ .string = res });
    if (cred.scope) |sc| if (sc.len > 0) try obj.put(allocator, "scope", .{ .string = sc });

    try root.put(allocator, key, .{ .object = obj });
    try mcp_config.writeJsonPrivateAtomic(allocator, io, path, .{ .object = root });
    return path;
}

pub fn remove(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    provider: []const u8,
) !bool {
    const path = (try authFilePath(allocator, env)) orelse return false;
    var root = try readAuthRootOrEmpty(allocator, io, path);
    const key = normalizeAuthKey(provider);
    const removed_canonical = root.orderedRemove(key);
    const removed_raw = if (!std.mem.eql(u8, key, provider)) root.orderedRemove(provider) else false;
    if (!removed_canonical and !removed_raw) return false;
    try mcp_config.writeJsonPrivateAtomic(allocator, io, path, .{ .object = root });
    return true;
}

/// Resolves a credential from `auth.json` for `provider`, transparently
/// refreshing expired OAuth tokens when `allow_refresh` is true.
pub fn resolveValidCredential(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    provider: []const u8,
    allow_refresh: bool,
) !?ResolvedAuth {
    const key = normalizeAuthKey(provider);
    var cred = (try load(allocator, io, env, key)) orelse return null;
    var refreshed = false;

    if (cred.kind == .oauth and cred.expires > 0 and nowEpochSeconds(io) + expiry_skew_seconds >= cred.expires) {
        if (allow_refresh and cred.refresh != null and cred.refresh.?.len > 0) {
            if (refreshCredential(allocator, io, env, key, cred)) |updated| {
                cred = updated;
                refreshed = true;
                _ = save(allocator, io, env, key, cred) catch {};
            } else |_| {
                // Keep existing credential if refresh fails transiently; upstream request will surface 401.
            }
        }
    }

    const extra_headers = try providerRuntimeHeaders(allocator, key, cred);
    return .{
        .token = cred.access,
        .is_oauth = cred.kind == .oauth,
        .endpoint_override = cred.endpoint,
        .account_id = cred.account_id,
        .extra_headers = extra_headers,
        .refreshed = refreshed,
    };
}

pub fn providerRuntimeHeaders(
    allocator: std.mem.Allocator,
    canonical_provider: []const u8,
    cred: StoredCredential,
) ![]const std.http.Header {
    var headers: std.ArrayList(std.http.Header) = .empty;
    if (std.mem.eql(u8, canonical_provider, "openai-codex")) {
        try headers.append(allocator, .{ .name = "OpenAI-Beta", .value = "responses=experimental" });
        try headers.append(allocator, .{ .name = "originator", .value = "codex_cli_rs" });
        if (cred.account_id) |acc| {
            if (acc.len > 0) {
                try headers.append(allocator, .{ .name = "chatgpt-account-id", .value = try allocator.dupe(u8, acc) });
            }
        }
    } else if (std.mem.eql(u8, canonical_provider, "github-copilot")) {
        try headers.append(allocator, .{ .name = "Copilot-Integration-Id", .value = "vscode-chat" });
        try headers.append(allocator, .{ .name = "Editor-Version", .value = "vscode/1.99.0" });
        try headers.append(allocator, .{ .name = "Editor-Plugin-Version", .value = "copilot-chat/0.26.0" });
        try headers.append(allocator, .{ .name = "Openai-Intent", .value = "conversation-panel" });
    } else if (std.mem.eql(u8, canonical_provider, "openrouter")) {
        try headers.append(allocator, .{ .name = "HTTP-Referer", .value = "https://github.com/syuchua/zpi" });
        try headers.append(allocator, .{ .name = "X-Title", .value = "zpi" });
    }
    return headers.toOwnedSlice(allocator);
}

pub fn refreshCredential(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    canonical_provider: []const u8,
    cred: StoredCredential,
) !StoredCredential {
    const refresh_token = cred.refresh orelse return error.MissingRefreshToken;
    if (refresh_token.len == 0) return error.MissingRefreshToken;

    if (std.mem.eql(u8, canonical_provider, "github-copilot")) {
        return try exchangeCopilotSessionToken(allocator, io, env, refresh_token);
    }

    if (std.mem.eql(u8, canonical_provider, "anthropic")) {
        const token_url = cred.token_endpoint orelse env.get("ZPI_OAUTH_ANTHROPIC_TOKEN_URL") orelse anthropic_default_token_url;
        const client_id = cred.client_id orelse env.get("ZPI_OAUTH_ANTHROPIC_CLIENT_ID") orelse anthropic_default_client_id;
        var body_obj: std.json.ObjectMap = .empty;
        try body_obj.put(allocator, "grant_type", .{ .string = "refresh_token" });
        try body_obj.put(allocator, "refresh_token", .{ .string = refresh_token });
        try body_obj.put(allocator, "client_id", .{ .string = client_id });
        const payload = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = body_obj }, .{});
        const resp_body = try httpPost(allocator, io, env, token_url, "application/json", payload, &.{});
        return try parseTokenResponse(allocator, io, resp_body, cred, token_url, client_id, cred.client_secret);
    }

    const token_url = cred.token_endpoint orelse if (std.mem.eql(u8, canonical_provider, "openai-codex"))
        (env.get("ZPI_OAUTH_CODEX_TOKEN_URL") orelse codex_default_token_url)
    else if (std.mem.eql(u8, canonical_provider, "gemini"))
        (env.get("ZPI_OAUTH_GEMINI_TOKEN_URL") orelse gemini_default_token_url)
    else
        return error.MissingTokenEndpoint;

    const client_id = cred.client_id orelse if (std.mem.eql(u8, canonical_provider, "openai-codex"))
        (env.get("ZPI_OAUTH_CODEX_CLIENT_ID") orelse codex_default_client_id)
    else if (std.mem.eql(u8, canonical_provider, "gemini"))
        (env.get("ZPI_OAUTH_GEMINI_CLIENT_ID") orelse gemini_default_client_id)
    else
        null;

    var form: std.ArrayList(u8) = .empty;
    try appendFormField(allocator, &form, "grant_type", "refresh_token");
    try appendFormField(allocator, &form, "refresh_token", refresh_token);
    if (client_id) |cid| try appendFormField(allocator, &form, "client_id", cid);
    if (cred.client_secret) |cs| if (cs.len > 0) try appendFormField(allocator, &form, "client_secret", cs);
    if (cred.resource) |res| if (res.len > 0) try appendFormField(allocator, &form, "resource", res);

    const resp_body = try httpPost(allocator, io, env, token_url, "application/x-www-form-urlencoded", form.items, &.{});
    var updated = try parseTokenResponse(allocator, io, resp_body, cred, token_url, client_id, cred.client_secret);
    if (std.mem.eql(u8, canonical_provider, "openai-codex")) {
        if (extractJwtChatgptAccountId(allocator, updated.access)) |new_acc| {
            updated.account_id = new_acc;
        }
    }
    return updated;
}

/// Executes an interactive or non-interactive login flow and persists the
/// resulting credential in `~/.zpi/agent/auth.json` (mode 0600).
pub fn login(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const key = normalizeAuthKey(opts.provider);
    if (std.mem.startsWith(u8, key, "mcp:")) {
        const mcp_url = opts.mcp_url orelse return error.MissingMcpUrl;
        return try loginMcpOAuth21(allocator, io, env, key, mcp_url, opts, writer);
    }
    if (std.mem.eql(u8, key, "openai-codex")) {
        return try loginOpenAiCodex(allocator, io, env, opts, writer);
    }
    if (std.mem.eql(u8, key, "github-copilot")) {
        return try loginGitHubCopilot(allocator, io, env, opts, writer);
    }
    if (std.mem.eql(u8, key, "anthropic")) {
        return try loginAnthropic(allocator, io, env, opts, writer);
    }
    if (std.mem.eql(u8, key, "gemini")) {
        return try loginGemini(allocator, io, env, opts, writer);
    }
    if (std.mem.eql(u8, key, "openrouter")) {
        return try loginOpenRouter(allocator, io, env, opts, writer);
    }
    if (std.mem.eql(u8, key, "opencode-go")) {
        return try loginOpenCodeGo(allocator, io, env, opts, writer);
    }
    return error.UnsupportedOAuthProvider;
}

fn loginOpenAiCodex(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const pkce = try generatePkce(allocator, io);
    const auth_base = env.get("ZPI_OAUTH_CODEX_AUTH_URL") orelse codex_default_auth_url;
    const token_url = env.get("ZPI_OAUTH_CODEX_TOKEN_URL") orelse codex_default_token_url;
    const client_id = opts.client_id_override orelse env.get("ZPI_OAUTH_CODEX_CLIENT_ID") orelse codex_default_client_id;
    const scope = opts.scope_override orelse "openid profile email offline_access";

    var listener: ?CallbackListener = null;
    defer if (listener) |*l| l.deinit();

    var redirect_uri: []const u8 = "http://localhost:1455/auth/callback";
    if (!opts.manual and opts.code_override == null) {
        if (CallbackListener.start(io, codex_default_port, "/auth/callback")) |l| {
            listener = l;
            redirect_uri = try std.fmt.allocPrint(allocator, "http://localhost:{d}/auth/callback", .{l.port});
        } else |_| {
            // Port 1455 busy; gracefully fall back to manual callback paste.
        }
    }

    const auth_url = try std.fmt.allocPrint(
        allocator,
        "{s}?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&code_challenge={s}&code_challenge_method=S256&state={s}&id_token_add_organizations=true&codex_cli_simplified_flow=true",
        .{
            auth_base,
            try urlEncode(allocator, client_id),
            try urlEncode(allocator, redirect_uri),
            try urlEncode(allocator, scope),
            try urlEncode(allocator, pkce.challenge),
            try urlEncode(allocator, pkce.state),
        },
    );

    const code = try acquireAuthCode(allocator, io, "OpenAI Codex", auth_url, pkce.state, if (listener) |*l| l else null, opts, writer);

    var form: std.ArrayList(u8) = .empty;
    try appendFormField(allocator, &form, "grant_type", "authorization_code");
    try appendFormField(allocator, &form, "client_id", client_id);
    try appendFormField(allocator, &form, "code", code);
    try appendFormField(allocator, &form, "code_verifier", pkce.verifier);
    try appendFormField(allocator, &form, "redirect_uri", redirect_uri);

    const resp_body = try httpPost(allocator, io, env, token_url, "application/x-www-form-urlencoded", form.items, &.{});
    var cred = try parseTokenResponse(allocator, io, resp_body, .{
        .kind = .oauth,
        .access = "",
        .endpoint = env.get("OPENAI_CODEX_BASE_URL") orelse "https://chatgpt.com/backend-api/codex/responses",
    }, token_url, client_id, null);

    // Extract ChatGPT account ID from access_token or id_token JWT payload.
    if (cred.account_id == null) {
        cred.account_id = extractJwtChatgptAccountId(allocator, cred.access);
    }
    if (cred.account_id == null) {
        if (extractJsonString(allocator, resp_body, "id_token")) |id_tok| {
            cred.account_id = extractJwtChatgptAccountId(allocator, id_tok);
        }
    }

    const path = try save(allocator, io, env, "openai-codex", cred);
    return .{
        .provider = "openai-codex",
        .kind = .oauth,
        .auth_path = path,
        .expires = cred.expires,
        .has_refresh = cred.refresh != null,
    };
}

fn loginGitHubCopilot(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const device_url = env.get("ZPI_OAUTH_COPILOT_DEVICE_URL") orelse copilot_default_device_url;
    const token_url = env.get("ZPI_OAUTH_COPILOT_TOKEN_URL") orelse copilot_default_token_url;
    const client_id = opts.client_id_override orelse env.get("ZPI_OAUTH_COPILOT_CLIENT_ID") orelse copilot_default_client_id;
    const scope = opts.scope_override orelse "read:user";

    var form: std.ArrayList(u8) = .empty;
    try appendFormField(allocator, &form, "client_id", client_id);
    try appendFormField(allocator, &form, "scope", scope);

    const device_resp = try httpPost(allocator, io, env, device_url, "application/x-www-form-urlencoded", form.items, &.{
        .{ .name = "accept", .value = "application/json" },
    });
    const parsed_dev = std.json.parseFromSlice(std.json.Value, allocator, device_resp, .{ .parse_numbers = false }) catch return error.InvalidOAuthResponse;
    if (parsed_dev.value != .object) return error.InvalidOAuthResponse;
    const device_code = jsonStr(parsed_dev.value, "device_code") orelse return error.InvalidOAuthResponse;
    const user_code = jsonStr(parsed_dev.value, "user_code") orelse return error.InvalidOAuthResponse;
    const verification_uri = jsonStr(parsed_dev.value, "verification_uri") orelse "https://github.com/login/device";
    var interval_s: i64 = jsonInt(parsed_dev.value, "interval") orelse 5;
    if (interval_s < 1) interval_s = 1;
    const expires_in_s: i64 = jsonInt(parsed_dev.value, "expires_in") orelse 900;

    try writer.print("GitHub Copilot Device Login:\n  1. Open: {s}\n  2. Enter code: {s}\nWaiting for authorization...\n", .{ verification_uri, user_code });
    try writer.flush();
    if (!opts.no_browser and !opts.manual) openBrowserBestEffort(allocator, io, verification_uri);

    const deadline = nowEpochSeconds(io) + @min(expires_in_s, @divTrunc(opts.callback_timeout_ms, 1000) + 1);
    var gh_token: ?[]const u8 = null;
    var poll_attempt: usize = 0;
    while (nowEpochSeconds(io) <= deadline and poll_attempt < 300) : (poll_attempt += 1) {
        if (poll_attempt > 0) {
            io.sleep(.fromMilliseconds(interval_s * 1000), .awake) catch return error.Canceled;
        }
        var poll_form: std.ArrayList(u8) = .empty;
        try appendFormField(allocator, &poll_form, "client_id", client_id);
        try appendFormField(allocator, &poll_form, "device_code", device_code);
        try appendFormField(allocator, &poll_form, "grant_type", "urn:ietf:params:oauth:grant-type:device_code");

        const poll_resp = try httpPost(allocator, io, env, token_url, "application/x-www-form-urlencoded", poll_form.items, &.{
            .{ .name = "accept", .value = "application/json" },
        });
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, poll_resp, .{ .parse_numbers = false }) catch return error.InvalidOAuthResponse;
        if (parsed.value != .object) return error.InvalidOAuthResponse;
        if (jsonStr(parsed.value, "access_token")) |tok| {
            if (tok.len > 0) {
                gh_token = try allocator.dupe(u8, tok);
                break;
            }
        }
        if (jsonStr(parsed.value, "error")) |err_code| {
            if (std.mem.eql(u8, err_code, "authorization_pending")) continue;
            if (std.mem.eql(u8, err_code, "slow_down")) {
                interval_s += 5;
                continue;
            }
            if (std.mem.eql(u8, err_code, "access_denied")) return error.OAuthAccessDenied;
            if (std.mem.eql(u8, err_code, "expired_token")) return error.OAuthExpired;
            return error.OAuthFailed;
        }
    }
    const github_oauth_token = gh_token orelse return error.OAuthTimedOut;
    const copilot_cred = try exchangeCopilotSessionToken(allocator, io, env, github_oauth_token);
    const path = try save(allocator, io, env, "github-copilot", copilot_cred);
    return .{
        .provider = "github-copilot",
        .kind = .oauth,
        .auth_path = path,
        .expires = copilot_cred.expires,
        .has_refresh = true,
    };
}

pub fn exchangeCopilotSessionToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    github_token: []const u8,
) !StoredCredential {
    const exchange_url = env.get("ZPI_OAUTH_COPILOT_EXCHANGE_URL") orelse copilot_default_exchange_url;
    const auth_val = try std.fmt.allocPrint(allocator, "token {s}", .{github_token});
    const resp = try httpGet(allocator, io, env, exchange_url, &.{
        .{ .name = "authorization", .value = auth_val },
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "editor-version", .value = "vscode/1.99.0" },
        .{ .name = "editor-plugin-version", .value = "copilot-chat/0.26.0" },
    });
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp, .{ .parse_numbers = false }) catch return error.InvalidOAuthResponse;
    if (parsed.value != .object) return error.InvalidOAuthResponse;
    const token = jsonStr(parsed.value, "token") orelse return error.InvalidOAuthResponse;
    if (token.len == 0) return error.InvalidOAuthResponse;
    const expires_at = jsonInt(parsed.value, "expires_at") orelse (nowEpochSeconds(io) + 1800);
    var endpoint: []const u8 = "https://api.githubcopilot.com";
    if (parsed.value.object.get("endpoints")) |eps| {
        if (eps == .object) {
            if (jsonStr(eps, "api")) |api_ep| if (api_ep.len > 0) {
                endpoint = api_ep;
            };
        }
    }
    return .{
        .kind = .oauth,
        .access = try allocator.dupe(u8, token),
        .refresh = try allocator.dupe(u8, github_token),
        .expires = expires_at,
        .endpoint = try allocator.dupe(u8, endpoint),
    };
}

fn loginAnthropic(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const pkce = try generatePkce(allocator, io);
    const auth_base = env.get("ZPI_OAUTH_ANTHROPIC_AUTH_URL") orelse anthropic_default_auth_url;
    const token_url = env.get("ZPI_OAUTH_ANTHROPIC_TOKEN_URL") orelse anthropic_default_token_url;
    const client_id = opts.client_id_override orelse env.get("ZPI_OAUTH_ANTHROPIC_CLIENT_ID") orelse anthropic_default_client_id;
    const redirect_uri = env.get("ZPI_OAUTH_ANTHROPIC_REDIRECT_URI") orelse anthropic_default_redirect_uri;
    const scope = opts.scope_override orelse "org:create_api_key user:profile user:inference";

    const auth_url = try std.fmt.allocPrint(
        allocator,
        "{s}?code=true&client_id={s}&response_type=code&redirect_uri={s}&scope={s}&code_challenge={s}&code_challenge_method=S256&state={s}",
        .{
            auth_base,
            try urlEncode(allocator, client_id),
            try urlEncode(allocator, redirect_uri),
            try urlEncode(allocator, scope),
            try urlEncode(allocator, pkce.challenge),
            try urlEncode(allocator, pkce.state),
        },
    );

    try writer.writeAll("Note: Anthropic restricts consumer OAuth tokens on some accounts; Console API keys (`zpi auth set anthropic --api-key-env ANTHROPIC_API_KEY`) are always supported.\n");
    // Anthropic redirects to console.anthropic.com and shows `code#state` to paste.
    var manual_opts = opts;
    manual_opts.manual = true;
    const raw_code = try acquireAuthCode(allocator, io, "Anthropic Claude", auth_url, pkce.state, null, manual_opts, writer);

    // Split `code#state` if user pasted Anthropic's combined format.
    var code = raw_code;
    var returned_state = pkce.state;
    if (std.mem.indexOfScalar(u8, raw_code, '#')) |hash_idx| {
        code = raw_code[0..hash_idx];
        const s = raw_code[hash_idx + 1 ..];
        if (s.len > 0) returned_state = s;
    }

    var body_obj: std.json.ObjectMap = .empty;
    try body_obj.put(allocator, "grant_type", .{ .string = "authorization_code" });
    try body_obj.put(allocator, "code", .{ .string = code });
    try body_obj.put(allocator, "state", .{ .string = returned_state });
    try body_obj.put(allocator, "client_id", .{ .string = client_id });
    try body_obj.put(allocator, "redirect_uri", .{ .string = redirect_uri });
    try body_obj.put(allocator, "code_verifier", .{ .string = pkce.verifier });
    const payload = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = body_obj }, .{});

    const resp_body = try httpPost(allocator, io, env, token_url, "application/json", payload, &.{});
    const cred = try parseTokenResponse(allocator, io, resp_body, .{ .kind = .oauth, .access = "" }, token_url, client_id, null);
    const path = try save(allocator, io, env, "anthropic", cred);
    return .{
        .provider = "anthropic",
        .kind = .oauth,
        .auth_path = path,
        .expires = cred.expires,
        .has_refresh = cred.refresh != null,
    };
}

fn loginGemini(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const pkce = try generatePkce(allocator, io);
    const auth_base = env.get("ZPI_OAUTH_GEMINI_AUTH_URL") orelse gemini_default_auth_url;
    const token_url = env.get("ZPI_OAUTH_GEMINI_TOKEN_URL") orelse gemini_default_token_url;
    const client_id = opts.client_id_override orelse env.get("ZPI_OAUTH_GEMINI_CLIENT_ID") orelse gemini_default_client_id;
    const client_secret = opts.client_secret_override orelse env.get("ZPI_OAUTH_GEMINI_CLIENT_SECRET");
    const scope = opts.scope_override orelse gemini_default_scope;

    var listener: ?CallbackListener = null;
    defer if (listener) |*l| l.deinit();

    var redirect_uri: []const u8 = "http://127.0.0.1:8085/oauth/callback";
    if (!opts.manual and opts.code_override == null) {
        if (CallbackListener.start(io, 0, "/oauth/callback")) |l| {
            listener = l;
            redirect_uri = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/oauth/callback", .{l.port});
        } else |_| {}
    }

    const auth_url = try std.fmt.allocPrint(
        allocator,
        "{s}?response_type=code&client_id={s}&redirect_uri={s}&scope={s}&code_challenge={s}&code_challenge_method=S256&state={s}&access_type=offline&prompt=consent",
        .{
            auth_base,
            try urlEncode(allocator, client_id),
            try urlEncode(allocator, redirect_uri),
            try urlEncode(allocator, scope),
            try urlEncode(allocator, pkce.challenge),
            try urlEncode(allocator, pkce.state),
        },
    );

    const code = try acquireAuthCode(allocator, io, "Google Gemini", auth_url, pkce.state, if (listener) |*l| l else null, opts, writer);

    var form: std.ArrayList(u8) = .empty;
    try appendFormField(allocator, &form, "grant_type", "authorization_code");
    try appendFormField(allocator, &form, "client_id", client_id);
    if (client_secret) |cs| if (cs.len > 0) try appendFormField(allocator, &form, "client_secret", cs);
    try appendFormField(allocator, &form, "code", code);
    try appendFormField(allocator, &form, "code_verifier", pkce.verifier);
    try appendFormField(allocator, &form, "redirect_uri", redirect_uri);

    const resp_body = try httpPost(allocator, io, env, token_url, "application/x-www-form-urlencoded", form.items, &.{});
    const cred = try parseTokenResponse(allocator, io, resp_body, .{ .kind = .oauth, .access = "" }, token_url, client_id, client_secret);
    const path = try save(allocator, io, env, "gemini", cred);
    return .{
        .provider = "gemini",
        .kind = .oauth,
        .auth_path = path,
        .expires = cred.expires,
        .has_refresh = cred.refresh != null,
    };
}

fn loginOpenRouter(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const pkce = try generatePkce(allocator, io);
    const auth_base = env.get("ZPI_OAUTH_OPENROUTER_AUTH_URL") orelse openrouter_default_auth_url;
    const keys_url = env.get("ZPI_OAUTH_OPENROUTER_KEYS_URL") orelse openrouter_default_keys_url;

    var listener: ?CallbackListener = null;
    defer if (listener) |*l| l.deinit();

    var callback_url: []const u8 = "http://127.0.0.1:3000/callback";
    if (!opts.manual and opts.code_override == null) {
        if (CallbackListener.start(io, 0, "/callback")) |l| {
            listener = l;
            callback_url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/callback", .{l.port});
        } else |_| {}
    }

    const auth_url = try std.fmt.allocPrint(
        allocator,
        "{s}?callback_url={s}&code_challenge={s}&code_challenge_method=S256",
        .{
            auth_base,
            try urlEncode(allocator, callback_url),
            try urlEncode(allocator, pkce.challenge),
        },
    );

    const code = try acquireAuthCode(allocator, io, "OpenRouter", auth_url, null, if (listener) |*l| l else null, opts, writer);

    var body_obj: std.json.ObjectMap = .empty;
    try body_obj.put(allocator, "code", .{ .string = code });
    try body_obj.put(allocator, "code_verifier", .{ .string = pkce.verifier });
    try body_obj.put(allocator, "code_challenge_method", .{ .string = "S256" });
    const payload = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = body_obj }, .{});

    const resp_body = try httpPost(allocator, io, env, keys_url, "application/json", payload, &.{});
    const key = extractJsonString(allocator, resp_body, "key") orelse return error.InvalidOAuthResponse;
    if (key.len == 0) return error.InvalidOAuthResponse;

    const cred: StoredCredential = .{
        .kind = .api_key,
        .access = key,
        .endpoint = env.get("OPENROUTER_BASE_URL") orelse "https://openrouter.ai/api/v1",
    };
    const path = try save(allocator, io, env, "openrouter", cred);
    return .{
        .provider = "openrouter",
        .kind = .api_key,
        .auth_path = path,
    };
}

fn loginOpenCodeGo(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const auth_url = env.get("ZPI_OAUTH_OPENCODE_AUTH_URL") orelse opencode_default_auth_url;
    if (!opts.use_stdin and opts.stdin_override == null and opts.code_override == null) {
        try writer.print("OpenCode Go Login:\n  1. Sign in and copy your API key from: {s}\n  2. Paste your token and press Enter:\n", .{auth_url});
        try writer.flush();
        if (!opts.no_browser and !opts.manual) openBrowserBestEffort(allocator, io, auth_url);
    }

    const raw = if (opts.code_override) |c|
        c
    else if (opts.stdin_override) |s|
        s
    else
        try readSingleLineStdin(allocator, io);

    const token = std.mem.trim(u8, raw, " \t\r\n");
    if (token.len == 0 or token.len > 16 * 1024 or std.mem.indexOfAny(u8, token, "\r\n") != null or !std.unicode.utf8ValidateSlice(token)) {
        return error.InvalidCredential;
    }

    const cred: StoredCredential = .{
        .kind = .api_key,
        .access = try allocator.dupe(u8, token),
        .endpoint = env.get("OPENCODE_GO_BASE_URL") orelse "https://opencode.ai/zen/go/v1",
    };
    const path = try save(allocator, io, env, "opencode-go", cred);
    return .{
        .provider = "opencode-go",
        .kind = .api_key,
        .auth_path = path,
    };
}

/// MCP OAuth 2.1 discovery (RFC 9728 + RFC 8414 + DCR) and PKCE authorization.
pub fn loginMcpOAuth21(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    auth_key: []const u8,
    mcp_url: []const u8,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) !LoginResult {
    const origin = try extractOrigin(allocator, mcp_url);

    // 1. Discover Protected Resource Metadata (RFC 9728).
    var auth_server_url: []const u8 = origin;
    var default_scope: ?[]const u8 = opts.scope_override;

    const prm_url = try std.fmt.allocPrint(allocator, "{s}/.well-known/oauth-protected-resource", .{origin});
    if (httpGet(allocator, io, env, prm_url, &.{.{ .name = "accept", .value = "application/json" }})) |prm_body| {
        if (std.json.parseFromSlice(std.json.Value, allocator, prm_body, .{ .parse_numbers = false })) |parsed| {
            if (parsed.value == .object) {
                if (parsed.value.object.get("authorization_servers")) |as_arr| {
                    if (as_arr == .array and as_arr.array.items.len > 0 and as_arr.array.items[0] == .string) {
                        auth_server_url = std.mem.trimEnd(u8, as_arr.array.items[0].string, "/");
                    }
                }
                if (default_scope == null) {
                    if (parsed.value.object.get("scopes_supported")) |scopes| {
                        if (scopes == .array and scopes.array.items.len > 0) {
                            var s_buf: std.ArrayList(u8) = .empty;
                            for (scopes.array.items) |sc| {
                                if (sc == .string and sc.string.len > 0) {
                                    if (s_buf.items.len > 0) try s_buf.append(allocator, ' ');
                                    try s_buf.appendSlice(allocator, sc.string);
                                }
                            }
                            if (s_buf.items.len > 0) default_scope = s_buf.items;
                        }
                    }
                }
            }
        } else |_| {}
    } else |_| {}

    // 2. Discover Authorization Server Metadata (RFC 8414, fallback OIDC).
    const as_meta_url = try std.fmt.allocPrint(allocator, "{s}/.well-known/oauth-authorization-server", .{auth_server_url});
    const as_body = httpGet(allocator, io, env, as_meta_url, &.{.{ .name = "accept", .value = "application/json" }}) catch blk: {
        const oidc_url = try std.fmt.allocPrint(allocator, "{s}/.well-known/openid-configuration", .{auth_server_url});
        break :blk try httpGet(allocator, io, env, oidc_url, &.{.{ .name = "accept", .value = "application/json" }});
    };
    const as_parsed = std.json.parseFromSlice(std.json.Value, allocator, as_body, .{ .parse_numbers = false }) catch return error.InvalidOAuthMetadata;
    if (as_parsed.value != .object) return error.InvalidOAuthMetadata;

    const auth_endpoint = jsonStr(as_parsed.value, "authorization_endpoint") orelse return error.InvalidOAuthMetadata;
    const token_endpoint = jsonStr(as_parsed.value, "token_endpoint") orelse return error.InvalidOAuthMetadata;
    const reg_endpoint = jsonStr(as_parsed.value, "registration_endpoint");

    var listener: ?CallbackListener = null;
    defer if (listener) |*l| l.deinit();

    var redirect_uri: []const u8 = "http://127.0.0.1:8765/callback";
    if (!opts.manual and opts.code_override == null) {
        if (CallbackListener.start(io, 0, "/callback")) |l| {
            listener = l;
            redirect_uri = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/callback", .{l.port});
        } else |_| {}
    }

    // 3. Resolve client_id (configured override or Dynamic Client Registration).
    var client_id = opts.client_id_override;
    var client_secret = opts.client_secret_override;
    if (client_id == null) {
        const dcr_url = reg_endpoint orelse return error.MissingOAuthClientId;
        var reg_obj: std.json.ObjectMap = .empty;
        try reg_obj.put(allocator, "client_name", .{ .string = "zpi" });
        var redirects = std.json.Array.init(allocator);
        try redirects.append(.{ .string = redirect_uri });
        try reg_obj.put(allocator, "redirect_uris", .{ .array = redirects });
        var grants = std.json.Array.init(allocator);
        try grants.append(.{ .string = "authorization_code" });
        try grants.append(.{ .string = "refresh_token" });
        try reg_obj.put(allocator, "grant_types", .{ .array = grants });
        var resp_types = std.json.Array.init(allocator);
        try resp_types.append(.{ .string = "code" });
        try reg_obj.put(allocator, "response_types", .{ .array = resp_types });
        try reg_obj.put(allocator, "token_endpoint_auth_method", .{ .string = "none" });
        const dcr_payload = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = reg_obj }, .{});
        const dcr_resp = try httpPost(allocator, io, env, dcr_url, "application/json", dcr_payload, &.{});
        const dcr_parsed = std.json.parseFromSlice(std.json.Value, allocator, dcr_resp, .{ .parse_numbers = false }) catch return error.InvalidOAuthResponse;
        if (dcr_parsed.value != .object) return error.InvalidOAuthResponse;
        client_id = jsonStr(dcr_parsed.value, "client_id") orelse return error.InvalidOAuthResponse;
        if (client_secret == null) client_secret = jsonStr(dcr_parsed.value, "client_secret");
    }

    // 4. PKCE S256 + RFC 8707 resource parameter.
    const pkce = try generatePkce(allocator, io);
    var url_buf: std.ArrayList(u8) = .empty;
    try url_buf.appendSlice(allocator, auth_endpoint);
    try url_buf.append(allocator, if (std.mem.indexOfScalar(u8, auth_endpoint, '?') != null) '&' else '?');
    try url_buf.appendSlice(allocator, "response_type=code&client_id=");
    try url_buf.appendSlice(allocator, try urlEncode(allocator, client_id.?));
    try url_buf.appendSlice(allocator, "&redirect_uri=");
    try url_buf.appendSlice(allocator, try urlEncode(allocator, redirect_uri));
    try url_buf.appendSlice(allocator, "&code_challenge=");
    try url_buf.appendSlice(allocator, try urlEncode(allocator, pkce.challenge));
    try url_buf.appendSlice(allocator, "&code_challenge_method=S256&state=");
    try url_buf.appendSlice(allocator, try urlEncode(allocator, pkce.state));
    try url_buf.appendSlice(allocator, "&resource=");
    try url_buf.appendSlice(allocator, try urlEncode(allocator, mcp_url));
    if (default_scope) |sc| if (sc.len > 0) {
        try url_buf.appendSlice(allocator, "&scope=");
        try url_buf.appendSlice(allocator, try urlEncode(allocator, sc));
    };

    const code = try acquireAuthCode(allocator, io, auth_key, url_buf.items, pkce.state, if (listener) |*l| l else null, opts, writer);

    var form: std.ArrayList(u8) = .empty;
    try appendFormField(allocator, &form, "grant_type", "authorization_code");
    try appendFormField(allocator, &form, "client_id", client_id.?);
    if (client_secret) |cs| if (cs.len > 0) try appendFormField(allocator, &form, "client_secret", cs);
    try appendFormField(allocator, &form, "code", code);
    try appendFormField(allocator, &form, "code_verifier", pkce.verifier);
    try appendFormField(allocator, &form, "redirect_uri", redirect_uri);
    try appendFormField(allocator, &form, "resource", mcp_url);

    const resp_body = try httpPost(allocator, io, env, token_endpoint, "application/x-www-form-urlencoded", form.items, &.{});
    var cred = try parseTokenResponse(allocator, io, resp_body, .{
        .kind = .oauth,
        .access = "",
        .resource = try allocator.dupe(u8, mcp_url),
        .scope = if (default_scope) |s| try allocator.dupe(u8, s) else null,
    }, token_endpoint, client_id, client_secret);
    cred.resource = try allocator.dupe(u8, mcp_url);

    const path = try save(allocator, io, env, auth_key, cred);
    return .{
        .provider = try allocator.dupe(u8, auth_key),
        .kind = .oauth,
        .auth_path = path,
        .expires = cred.expires,
        .has_refresh = cred.refresh != null,
    };
}

// ---------------------------------------------------------------------------
// PKCE, Callback Listener, JWT, and HTTP helpers
// ---------------------------------------------------------------------------

pub fn generatePkce(allocator: std.mem.Allocator, io: std.Io) !PkcePair {
    var raw_verifier: [32]u8 = undefined;
    io.random(&raw_verifier);
    const enc = std.base64.url_safe_no_pad.Encoder;
    const verifier = try allocator.alloc(u8, enc.calcSize(raw_verifier.len));
    _ = enc.encode(verifier, &raw_verifier);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const challenge = try allocator.alloc(u8, enc.calcSize(digest.len));
    _ = enc.encode(challenge, &digest);

    var raw_state: [16]u8 = undefined;
    io.random(&raw_state);
    const state = try std.fmt.allocPrint(allocator, "{x}", .{&raw_state});

    return .{ .verifier = verifier, .challenge = challenge, .state = state };
}

pub fn extractJwtChatgptAccountId(allocator: std.mem.Allocator, jwt: []const u8) ?[]const u8 {
    const first_dot = std.mem.indexOfScalar(u8, jwt, '.') orelse return null;
    const rest = jwt[first_dot + 1 ..];
    const second_dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const payload_b64 = rest[0..second_dot];
    if (payload_b64.len == 0 or payload_b64.len > 64 * 1024) return null;

    const dec = std.base64.url_safe_no_pad.Decoder;
    const decoded_len = dec.calcSizeForSlice(payload_b64) catch return null;
    const decoded = allocator.alloc(u8, decoded_len) catch return null;
    dec.decode(decoded, payload_b64) catch return null;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, decoded, .{ .parse_numbers = false }) catch return null;
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("https://api.openai.com/auth")) |auth_claim| {
        if (auth_claim == .object) {
            if (jsonStr(auth_claim, "chatgpt_account_id")) |id| {
                if (id.len > 0) return allocator.dupe(u8, id) catch null;
            }
        }
    }
    if (jsonStr(parsed.value, "chatgpt_account_id")) |id| {
        if (id.len > 0) return allocator.dupe(u8, id) catch null;
    }
    return null;
}

const CallbackListener = struct {
    io: std.Io,
    server: std.Io.net.Server,
    port: u16,
    expected_path: []const u8,

    fn start(io: std.Io, port: u16, expected_path: []const u8) !CallbackListener {
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        const server = try addr.listen(io, .{ .reuse_address = true });
        return .{
            .io = io,
            .server = server,
            .port = server.socket.address.getPort(),
            .expected_path = expected_path,
        };
    }

    fn deinit(self: *CallbackListener) void {
        self.server.deinit(self.io);
    }

    fn waitForCode(self: *CallbackListener, allocator: std.mem.Allocator, expected_state: ?[]const u8) ![]const u8 {
        var attempts: usize = 0;
        while (attempts < 8) : (attempts += 1) {
            var stream = try self.server.accept(self.io);
            defer stream.close(self.io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var http_server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = http_server.receiveHead() catch continue;

            const target = req.head.target;
            const q_idx = std.mem.indexOfScalar(u8, target, '?');
            const path_part = if (q_idx) |q| target[0..q] else target;
            if (!std.mem.eql(u8, path_part, self.expected_path)) {
                req.respond("Not found", .{ .status = .not_found }) catch {};
                continue;
            }
            const query = if (q_idx) |q| target[q + 1 ..] else "";
            if (parseQueryParam(allocator, query, "error")) |_| {
                req.respond("<html><body><h2>Zpi authentication denied.</h2><p>You may close this tab.</p></body></html>", .{
                    .status = .bad_request,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
                }) catch {};
                return error.OAuthAccessDenied;
            }
            if (expected_state) |exp| {
                const got_state = parseQueryParam(allocator, query, "state") orelse {
                    req.respond("<html><body><h2>State mismatch.</h2></body></html>", .{ .status = .bad_request }) catch {};
                    return error.OAuthStateMismatch;
                };
                if (!std.mem.eql(u8, got_state, exp)) {
                    req.respond("<html><body><h2>State mismatch.</h2></body></html>", .{ .status = .bad_request }) catch {};
                    return error.OAuthStateMismatch;
                }
            }
            const code = parseQueryParam(allocator, query, "code") orelse {
                req.respond("<html><body><h2>Missing authorization code.</h2></body></html>", .{ .status = .bad_request }) catch {};
                continue;
            };
            req.respond("<html><body><h2>Zpi authentication complete!</h2><p>You can close this tab and return to your terminal.</p></body></html>", .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
            }) catch {};
            return code;
        }
        return error.OAuthCallbackFailed;
    }
};

fn acquireAuthCode(
    allocator: std.mem.Allocator,
    io: std.Io,
    display_name: []const u8,
    auth_url: []const u8,
    expected_state: ?[]const u8,
    listener: ?*CallbackListener,
    opts: LoginOptions,
    writer: *std.Io.Writer,
) ![]const u8 {
    if (opts.code_override) |raw| {
        return try extractCodeFromUserInput(allocator, raw, expected_state);
    }

    try writer.print("{s} Login:\n  Open this URL in your browser:\n  {s}\n", .{ display_name, auth_url });
    if (listener != null and !opts.manual) {
        try writer.writeAll("Waiting for local browser callback...\n");
        try writer.flush();
        if (!opts.no_browser) openBrowserBestEffort(allocator, io, auth_url);
        return try listener.?.waitForCode(allocator, expected_state);
    }

    try writer.writeAll("Paste the authorization code (or full redirect URL) and press Enter:\n");
    try writer.flush();
    if (!opts.no_browser and !opts.manual) openBrowserBestEffort(allocator, io, auth_url);

    const raw = if (opts.stdin_override) |s| s else try readSingleLineStdin(allocator, io);
    return try extractCodeFromUserInput(allocator, raw, expected_state);
}

pub fn extractCodeFromUserInput(allocator: std.mem.Allocator, raw: []const u8, expected_state: ?[]const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.MissingAuthorizationCode;

    if (std.mem.startsWith(u8, trimmed, "http://") or std.mem.startsWith(u8, trimmed, "https://")) {
        const q_idx = std.mem.indexOfScalar(u8, trimmed, '?') orelse return error.MissingAuthorizationCode;
        const query = trimmed[q_idx + 1 ..];
        if (expected_state) |exp| {
            if (parseQueryParam(allocator, query, "state")) |got| {
                if (!std.mem.eql(u8, got, exp)) return error.OAuthStateMismatch;
            }
        }
        return parseQueryParam(allocator, query, "code") orelse return error.MissingAuthorizationCode;
    }

    return try allocator.dupe(u8, trimmed);
}

fn openBrowserBestEffort(allocator: std.mem.Allocator, io: std.Io, url: []const u8) void {
    const cmd: []const u8 = switch (builtin.target.os.tag) {
        .macos => "open",
        .linux => "xdg-open",
        else => return,
    };
    var child = std.process.spawn(io, .{
        .argv = &.{ cmd, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = allocator;
    _ = child.wait(io) catch {};
}

fn readSingleLineStdin(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buf);
    const data = reader.interface.allocRemaining(allocator, .limited(16 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => return error.InvalidCredential,
        else => return err,
    };
    if (std.mem.indexOfScalar(u8, data, '\n')) |nl| return data[0..nl];
    return data;
}

fn parseTokenResponse(
    allocator: std.mem.Allocator,
    io: std.Io,
    body: []const u8,
    base: StoredCredential,
    token_endpoint: []const u8,
    client_id: ?[]const u8,
    client_secret: ?[]const u8,
) !StoredCredential {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return error.InvalidOAuthResponse;
    if (parsed.value != .object) return error.InvalidOAuthResponse;
    const access = jsonStr(parsed.value, "access_token") orelse return error.InvalidOAuthResponse;
    if (access.len == 0) return error.InvalidOAuthResponse;

    const refresh = jsonStr(parsed.value, "refresh_token") orelse base.refresh;
    const expires_in = jsonInt(parsed.value, "expires_in");
    const expires: i64 = if (expires_in) |secs| (nowEpochSeconds(io) + secs) else base.expires;

    return .{
        .kind = .oauth,
        .access = try allocator.dupe(u8, access),
        .refresh = if (refresh) |r| try allocator.dupe(u8, r) else null,
        .expires = expires,
        .account_id = base.account_id,
        .endpoint = base.endpoint,
        .token_endpoint = try allocator.dupe(u8, token_endpoint),
        .client_id = if (client_id) |c| try allocator.dupe(u8, c) else base.client_id,
        .client_secret = if (client_secret) |s| try allocator.dupe(u8, s) else base.client_secret,
        .resource = base.resource,
        .scope = jsonStr(parsed.value, "scope") orelse base.scope,
    };
}

fn parseStoredCredential(allocator: std.mem.Allocator, val: std.json.Value) ?StoredCredential {
    if (val != .object) return null;
    const type_str = jsonStr(val, "type") orelse "oauth";
    const kind: CredentialKind = if (std.mem.eql(u8, type_str, "api_key")) .api_key else .oauth;
    const access = (if (kind == .api_key) (jsonStr(val, "key") orelse jsonStr(val, "access")) else jsonStr(val, "access")) orelse return null;
    if (access.len == 0) return null;
    return .{
        .kind = kind,
        .access = allocator.dupe(u8, access) catch return null,
        .refresh = if (jsonStr(val, "refresh")) |r| (allocator.dupe(u8, r) catch null) else null,
        .expires = jsonInt(val, "expires") orelse 0,
        .account_id = if (jsonStr(val, "accountId")) |v| (allocator.dupe(u8, v) catch null) else null,
        .endpoint = if (jsonStr(val, "endpoint")) |v| (allocator.dupe(u8, v) catch null) else null,
        .token_endpoint = if (jsonStr(val, "tokenEndpoint")) |v| (allocator.dupe(u8, v) catch null) else null,
        .client_id = if (jsonStr(val, "clientId")) |v| (allocator.dupe(u8, v) catch null) else null,
        .client_secret = if (jsonStr(val, "clientSecret")) |v| (allocator.dupe(u8, v) catch null) else null,
        .resource = if (jsonStr(val, "resource")) |v| (allocator.dupe(u8, v) catch null) else null,
        .scope = if (jsonStr(val, "scope")) |v| (allocator.dupe(u8, v) catch null) else null,
    };
}

fn readAuthRootOrEmpty(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !std.json.ObjectMap {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_auth_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .empty,
        error.StreamTooLong => return error.AuthFileTooLarge,
        else => return err,
    };
    if (text.len == 0) return .empty;
    if (text.len > max_auth_bytes or !std.unicode.utf8ValidateSlice(text)) return error.InvalidAuthFile;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{ .parse_numbers = false }) catch return error.InvalidAuthFile;
    if (parsed.value != .object) return error.InvalidAuthFile;
    return parsed.value.object;
}

fn extractOrigin(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if (!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) return error.InvalidEndpoint;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = std.Io.net.HostName.fromUri(uri, &host_buf) catch return error.InvalidEndpoint;
    if (uri.port) |p| {
        return try std.fmt.allocPrint(allocator, "{s}://{s}:{d}", .{ uri.scheme, host.bytes, p });
    }
    return try std.fmt.allocPrint(allocator, "{s}://{s}", .{ uri.scheme, host.bytes });
}

fn httpGet(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    url: []const u8,
    headers: []const std.http.Header,
) ![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or uri.user != null or uri.password != null) {
        return error.InvalidEndpoint;
    }
    try http_headers.validateAll(headers);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var proxy_arena = std.heap.ArenaAllocator.init(allocator);
    defer proxy_arena.deinit();
    client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

    var req = try client.request(.GET, uri, .{ .extra_headers = headers, .redirect_behavior = @fromBackingInt(@intCast(3)) });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return error.HttpRequestFailed;

    var transfer_buf: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    return reader.allocRemaining(allocator, .limited(max_http_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => err,
    };
}

fn httpPost(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    url: []const u8,
    content_type: []const u8,
    payload: []const u8,
    extra_headers: []const std.http.Header,
) ![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or uri.user != null or uri.password != null) {
        return error.InvalidEndpoint;
    }
    try http_headers.validateAll(extra_headers);

    var all_headers: std.ArrayList(std.http.Header) = .empty;
    defer all_headers.deinit(allocator);
    try all_headers.append(allocator, .{ .name = "content-type", .value = content_type });
    if (http_headers.get(extra_headers, "accept") == null) {
        try all_headers.append(allocator, .{ .name = "accept", .value = "application/json" });
    }
    try all_headers.appendSlice(allocator, extra_headers);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var proxy_arena = std.heap.ArenaAllocator.init(allocator);
    defer proxy_arena.deinit();
    client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

    var req = try client.request(.POST, uri, .{ .extra_headers = all_headers.items, .redirect_behavior = .unhandled });
    defer req.deinit();
    req.transfer_encoding = .{ .content_length = payload.len };
    var body_writer = try req.sendBodyUnflushed(&.{});
    try body_writer.writer.writeAll(payload);
    try body_writer.end();
    try req.connection.?.flush();

    var redirect_buf: [4096]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const code = @backingInt(response.head.status);
    if (code < 200 or code >= 300) return error.HttpRequestFailed;

    var transfer_buf: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    return reader.allocRemaining(allocator, .limited(max_http_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => err,
    };
}

pub fn urlEncode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '%');
            const hex = "0123456789ABCDEF";
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn urlDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            const hi = hexDigit(input[i + 1]);
            const lo = hexDigit(input[i + 2]);
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                i += 3;
                continue;
            }
        } else if (input[i] == '+') {
            try out.append(allocator, ' ');
            i += 1;
            continue;
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn parseQueryParam(allocator: std.mem.Allocator, query: []const u8, name: []const u8) ?[]const u8 {
    const clean = if (std.mem.indexOfScalar(u8, query, '#')) |h| query[0..h] else query;
    var it = std.mem.splitScalar(u8, clean, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) {
            return urlDecode(allocator, pair[eq + 1 ..]) catch null;
        }
    }
    return null;
}

fn appendFormField(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), key: []const u8, val: []const u8) !void {
    if (buf.items.len > 0) try buf.append(allocator, '&');
    try buf.appendSlice(allocator, try urlEncode(allocator, key));
    try buf.append(allocator, '=');
    try buf.appendSlice(allocator, try urlEncode(allocator, val));
}

fn jsonStr(obj: std.json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonInt(obj: std.json.Value, key: []const u8) ?i64 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn extractJsonString(allocator: std.mem.Allocator, body: []const u8, key: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return null;
    const v = jsonStr(parsed.value, key) orelse return null;
    return allocator.dupe(u8, v) catch null;
}

test "PKCE generation and JWT account id extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkce = try generatePkce(a, std.testing.io);
    try std.testing.expect(pkce.verifier.len >= 43);
    try std.testing.expect(pkce.challenge.len == 43);
    try std.testing.expect(pkce.state.len == 32);

    // JWT with {"https://api.openai.com/auth":{"chatgpt_account_id":"acct_123"}}
    const payload = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_123\"}}";
    const enc = std.base64.url_safe_no_pad.Encoder;
    const b64 = try a.alloc(u8, enc.calcSize(payload.len));
    _ = enc.encode(b64, payload);
    const fake_jwt = try std.fmt.allocPrint(a, "eyJhbGciOiJub25lIn0.{s}.sig", .{b64});
    const acc = extractJwtChatgptAccountId(a, fake_jwt).?;
    try std.testing.expectEqualStrings("acct_123", acc);
}

test "OpenRouter PKCE exchange, Copilot device flow, and token refresh work against loopback mocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const MockServer = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        port: u16,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                var target_buf: [256]u8 = undefined;
                const target_len = @min(req.head.target.len, target_buf.len);
                @memcpy(target_buf[0..target_len], req.head.target[0..target_len]);
                const target = target_buf[0..target_len];
                if (req.head.method == .POST) {
                    var bbuf: [2048]u8 = undefined;
                    const br = req.readerExpectNone(&bbuf);
                    _ = br.discardRemaining() catch {};
                }

                if (std.mem.eql(u8, target, "/openrouter/keys")) {
                    req.respond("{\"key\":\"sk-or-v1-mock-key\"}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/copilot/device")) {
                    req.respond("{\"device_code\":\"dev123\",\"user_code\":\"ABCD-1234\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":300,\"interval\":1}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/copilot/access")) {
                    req.respond("{\"access_token\":\"gho_mock_token\"}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/copilot/exchange")) {
                    req.respond("{\"token\":\"tid=copilot_session_1\",\"expires_at\":4102444800,\"endpoints\":{\"api\":\"https://api.githubcopilot.com\"}}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/codex/token")) {
                    req.respond("{\"access_token\":\"codex_refreshed_tok\",\"refresh_token\":\"codex_rt_2\",\"expires_in\":3600}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/.well-known/oauth-protected-resource")) {
                    var jbuf: [256]u8 = undefined;
                    const body = std.fmt.bufPrint(&jbuf, "{{\"authorization_servers\":[\"http://127.0.0.1:{d}\"],\"scopes_supported\":[\"mcp:tools\"]}}", .{ctx.port}) catch "";
                    req.respond(body, .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/.well-known/oauth-authorization-server")) {
                    var jbuf: [512]u8 = undefined;
                    const body = std.fmt.bufPrint(&jbuf, "{{\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/mcp/token\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\"}}", .{ ctx.port, ctx.port, ctx.port }) catch "";
                    req.respond(body, .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/register")) {
                    req.respond("{\"client_id\":\"dcr-client-99\"}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, target, "/mcp/token")) {
                    req.respond("{\"access_token\":\"mcp_oauth_tok_1\",\"refresh_token\":\"mcp_rt_1\",\"expires_in\":3600}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    var stop_flag = std.atomic.Value(bool).init(false);
    var thread = try std.Thread.spawn(.{}, MockServer.run, .{MockServer{ .srv = &server, .io = io, .port = port, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        if (std.Io.net.IpAddress.parse("127.0.0.1", port)) |wake_addr| {
            if (wake_addr.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        } else |_| {}
        thread.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const auth_path = try std.fs.path.resolveAlloc(a, &.{
        try std.process.currentPathAlloc(io, a),
        try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path}),
    });

    var env = std.process.Environ.Map.init(a);
    try env.put("ZPI_AUTH_FILE", auth_path);
    try env.put("ZPI_OAUTH_OPENROUTER_KEYS_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/openrouter/keys", .{port}));
    try env.put("ZPI_OAUTH_COPILOT_DEVICE_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/copilot/device", .{port}));
    try env.put("ZPI_OAUTH_COPILOT_TOKEN_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/copilot/access", .{port}));
    try env.put("ZPI_OAUTH_COPILOT_EXCHANGE_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/copilot/exchange", .{port}));
    try env.put("ZPI_OAUTH_CODEX_TOKEN_URL", try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/codex/token", .{port}));

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    // 1. OpenRouter PKCE login
    const or_res = try login(a, io, &env, .{
        .provider = "openrouter",
        .manual = true,
        .no_browser = true,
        .code_override = "code_xyz",
    }, &out.writer);
    try std.testing.expectEqual(CredentialKind.api_key, or_res.kind);
    const loaded_or = (try resolveValidCredential(a, io, &env, "openrouter", false)).?;
    try std.testing.expectEqualStrings("sk-or-v1-mock-key", loaded_or.token);

    // 2. GitHub Copilot device flow + exchange
    const cop_res = try login(a, io, &env, .{
        .provider = "github-copilot",
        .no_browser = true,
    }, &out.writer);
    try std.testing.expectEqual(CredentialKind.oauth, cop_res.kind);
    const loaded_cop = (try resolveValidCredential(a, io, &env, "copilot", false)).?;
    try std.testing.expectEqualStrings("tid=copilot_session_1", loaded_cop.token);
    try std.testing.expect(loaded_cop.extra_headers.len >= 3);

    // 3. Automatic refresh on expired Codex OAuth token
    _ = try save(a, io, &env, "openai-codex", .{
        .kind = .oauth,
        .access = "expired_tok",
        .refresh = "codex_rt_1",
        .expires = 1000, // in the past
    });
    const refreshed = (try resolveValidCredential(a, io, &env, "codex", true)).?;
    try std.testing.expect(refreshed.refreshed);
    try std.testing.expectEqualStrings("codex_refreshed_tok", refreshed.token);

    // 4. MCP OAuth 2.1 discovery (RFC 9728 + RFC 8414 + DCR + PKCE + RFC 8707)
    const mcp_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/mcp", .{port});
    const mcp_res = try loginMcpOAuth21(a, io, &env, "mcp:remote", mcp_url, .{
        .provider = "mcp:remote",
        .manual = true,
        .no_browser = true,
        .code_override = "mcp_auth_code",
        .mcp_url = mcp_url,
    }, &out.writer);
    try std.testing.expectEqual(CredentialKind.oauth, mcp_res.kind);
    const loaded_mcp = (try resolveValidCredential(a, io, &env, "mcp:remote", false)).?;
    try std.testing.expectEqualStrings("mcp_oauth_tok_1", loaded_mcp.token);
}
