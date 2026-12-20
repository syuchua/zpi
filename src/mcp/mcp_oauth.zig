const std = @import("std");
const builtin = @import("builtin");

pub const access_token_prefix = "zpmo_";
pub const refresh_token_prefix = "zpmr_";
pub const code_prefix = "zpma_";
pub const client_id_prefix = "zpmc_";
pub const client_secret_prefix = "zpms_";

pub const access_ttl_sec: i64 = 3600; // 1 hour
pub const refresh_ttl_sec: i64 = 60 * 60 * 24 * 30; // 30 days
pub const code_ttl_sec: i64 = 60; // 60 seconds

const max_clients: usize = 100;
const max_tokens: usize = 100;
const max_codes: usize = 64;

pub const ClientRecord = struct {
    client_id: []u8,
    client_secret_hash: ?[64]u8 = null,
    client_name: []u8,
    redirect_uris: [][]u8,
    token_endpoint_auth_method: []u8,
    created_at_sec: i64,

    pub fn deinit(self: *ClientRecord, a: std.mem.Allocator) void {
        a.free(self.client_id);
        a.free(self.client_name);
        for (self.redirect_uris) |u| a.free(u);
        a.free(self.redirect_uris);
        a.free(self.token_endpoint_auth_method);
    }

    pub fn hasRedirectUri(self: *const ClientRecord, uri: []const u8) bool {
        for (self.redirect_uris) |u| {
            if (std.mem.eql(u8, u, uri)) return true;
        }
        return false;
    }
};

const CodeRecord = struct {
    code_hash: [64]u8,
    client_id: []u8,
    redirect_uri: []u8,
    code_challenge: []u8,
    scope: []u8,
    expires_at_sec: i64,

    fn deinit(self: *CodeRecord, a: std.mem.Allocator) void {
        a.free(self.client_id);
        a.free(self.redirect_uri);
        a.free(self.code_challenge);
        a.free(self.scope);
    }
};

const TokenRecord = struct {
    token_id: []u8,
    access_hash: [64]u8,
    refresh_hash: [64]u8,
    client_id: []u8,
    client_name: []u8,
    scope: []u8,
    access_expires_at_sec: i64,
    refresh_expires_at_sec: i64,
    created_at_sec: i64,

    fn deinit(self: *TokenRecord, a: std.mem.Allocator) void {
        a.free(self.token_id);
        a.free(self.client_id);
        a.free(self.client_name);
        a.free(self.scope);
    }
};

pub const RegisterResult = struct {
    response_json: []u8,
};

pub const TokenResult = struct {
    status: u16,
    response_json: []u8,
};

pub const ClientSummary = struct {
    client_id: []u8,
    client_name: []u8,
    redirect_uri_valid: bool,
};

pub const OAuthStore = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    state_path: ?[]u8 = null,
    clients: std.ArrayList(ClientRecord) = .empty,
    codes: std.ArrayList(CodeRecord) = .empty,
    tokens: std.ArrayList(TokenRecord) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, state_path: ?[]const u8) !OAuthStore {
        var self: OAuthStore = .{
            .gpa = gpa,
            .io = io,
            .state_path = if (state_path) |p| try gpa.dupe(u8, p) else null,
        };
        errdefer self.deinit();
        if (self.state_path != null) {
            self.loadFromDisk() catch {};
        }
        return self;
    }

    pub fn deinit(self: *OAuthStore) void {
        for (self.clients.items) |*c| c.deinit(self.gpa);
        self.clients.deinit(self.gpa);
        for (self.codes.items) |*c| c.deinit(self.gpa);
        self.codes.deinit(self.gpa);
        for (self.tokens.items) |*t| t.deinit(self.gpa);
        self.tokens.deinit(self.gpa);
        if (self.state_path) |p| self.gpa.free(p);
        self.* = undefined;
    }

    fn nowSec(self: *const OAuthStore) i64 {
        return std.Io.Timestamp.now(self.io, .real).toSeconds();
    }

    pub fn registerClientJson(self: *OAuthStore, a: std.mem.Allocator, body: []const u8) !RegisterResult {
        const parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch {
            return error.InvalidJson;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidClientMetadata;
        const obj = parsed.value.object;

        const uris_val = obj.get("redirect_uris") orelse return error.InvalidRedirectUris;
        if (uris_val != .array) return error.InvalidRedirectUris;
        if (uris_val.array.items.len == 0 or uris_val.array.items.len > 32) return error.InvalidRedirectUris;

        var uris_list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (uris_list.items) |u| self.gpa.free(u);
            uris_list.deinit(self.gpa);
        }
        for (uris_val.array.items) |item| {
            if (item != .string) return error.InvalidRedirectUris;
            const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
            if (!isAllowedRedirectUri(trimmed)) return error.InvalidRedirectUris;
            try uris_list.append(self.gpa, try self.gpa.dupe(u8, trimmed));
        }

        const raw_name: []const u8 = if (obj.get("client_name")) |nv|
            (if (nv == .string) std.mem.trim(u8, nv.string, " \t\r\n") else "MCP Client")
        else
            "MCP Client";
        const clean_name = if (raw_name.len == 0) "MCP Client" else raw_name[0..@min(raw_name.len, 80)];

        const raw_auth: []const u8 = if (obj.get("token_endpoint_auth_method")) |av|
            (if (av == .string) std.mem.trim(u8, av.string, " \t\r\n") else "none")
        else
            "none";
        const auth_method: []const u8 = if (std.mem.eql(u8, raw_auth, "client_secret_post") or std.mem.eql(u8, raw_auth, "client_secret_basic"))
            raw_auth
        else
            "none";

        const client_id = try makeRandomToken(self.gpa, self.io, client_id_prefix, 16);
        errdefer self.gpa.free(client_id);

        var client_secret_opt: ?[]u8 = null;
        defer if (client_secret_opt) |s| self.gpa.free(s);
        var secret_hash: ?[64]u8 = null;
        if (!std.mem.eql(u8, auth_method, "none")) {
            client_secret_opt = try makeRandomToken(self.gpa, self.io, client_secret_prefix, 24);
            secret_hash = sha256Hex(client_secret_opt.?);
        }

        const client_name_owned = try self.gpa.dupe(u8, clean_name);
        errdefer self.gpa.free(client_name_owned);
        const auth_method_owned = try self.gpa.dupe(u8, auth_method);
        errdefer self.gpa.free(auth_method_owned);
        const redirect_uris_owned = try uris_list.toOwnedSlice(self.gpa);
        const now = self.nowSec();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.clients.append(self.gpa, .{
            .client_id = client_id,
            .client_secret_hash = secret_hash,
            .client_name = client_name_owned,
            .redirect_uris = redirect_uris_owned,
            .token_endpoint_auth_method = auth_method_owned,
            .created_at_sec = now,
        });
        while (self.clients.items.len > max_clients) {
            var old = self.clients.orderedRemove(0);
            old.deinit(self.gpa);
        }
        self.saveToDiskLocked();

        var out = std.Io.Writer.Allocating.init(a);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("client_id");
        try json.write(client_id);
        if (client_secret_opt) |sec| {
            try json.objectField("client_secret");
            try json.write(sec);
            try json.objectField("client_secret_expires_at");
            try json.write(@as(i64, 0));
        }
        try json.objectField("client_name");
        try json.write(client_name_owned);
        try json.objectField("redirect_uris");
        try json.beginArray();
        for (redirect_uris_owned) |u| try json.write(u);
        try json.endArray();
        try json.objectField("grant_types");
        try json.write(.{ "authorization_code", "refresh_token" });
        try json.objectField("response_types");
        try json.write(.{"code"});
        try json.objectField("token_endpoint_auth_method");
        try json.write(auth_method_owned);
        try json.objectField("client_id_issued_at");
        try json.write(now);
        try json.endObject();

        return .{ .response_json = try a.dupe(u8, out.written()) };
    }

    pub fn lookupClientForAuthorize(self: *OAuthStore, a: std.mem.Allocator, client_id: []const u8, redirect_uri: []const u8) !?ClientSummary {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.clients.items) |*c| {
            if (std.mem.eql(u8, c.client_id, client_id)) {
                return .{
                    .client_id = try a.dupe(u8, c.client_id),
                    .client_name = try a.dupe(u8, c.client_name),
                    .redirect_uri_valid = c.hasRedirectUri(redirect_uri),
                };
            }
        }
        return null;
    }

    pub fn createCode(
        self: *OAuthStore,
        a: std.mem.Allocator,
        client_id: []const u8,
        redirect_uri: []const u8,
        code_challenge: []const u8,
        scope: []const u8,
    ) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var found = false;
        for (self.clients.items) |*c| {
            if (std.mem.eql(u8, c.client_id, client_id) and c.hasRedirectUri(redirect_uri)) {
                found = true;
                break;
            }
        }
        if (!found) return error.UnknownClientOrRedirect;

        const now = self.nowSec();
        self.pruneExpiredCodesLocked(now);

        const code = try makeRandomToken(a, self.io, code_prefix, 24);
        errdefer a.free(code);

        const cid_copy = try self.gpa.dupe(u8, client_id);
        errdefer self.gpa.free(cid_copy);
        const ruri_copy = try self.gpa.dupe(u8, redirect_uri);
        errdefer self.gpa.free(ruri_copy);
        const ch_copy = try self.gpa.dupe(u8, code_challenge);
        errdefer self.gpa.free(ch_copy);
        const sc_copy = try self.gpa.dupe(u8, if (scope.len > 0) scope else "mcp");
        errdefer self.gpa.free(sc_copy);

        try self.codes.append(self.gpa, .{
            .code_hash = sha256Hex(code),
            .client_id = cid_copy,
            .redirect_uri = ruri_copy,
            .code_challenge = ch_copy,
            .scope = sc_copy,
            .expires_at_sec = now + code_ttl_sec,
        });
        while (self.codes.items.len > max_codes) {
            var old = self.codes.orderedRemove(0);
            old.deinit(self.gpa);
        }
        return code;
    }

    pub fn exchangeCode(
        self: *OAuthStore,
        a: std.mem.Allocator,
        code: []const u8,
        client_id: []const u8,
        client_secret: ?[]const u8,
        redirect_uri: []const u8,
        code_verifier: []const u8,
    ) !TokenResult {
        const code_hash = sha256Hex(code);
        const now = self.nowSec();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var rec_opt: ?CodeRecord = null;
        for (self.codes.items, 0..) |*item, idx| {
            if (constantTimeEql(&item.code_hash, &code_hash)) {
                rec_opt = self.codes.swapRemove(idx);
                break;
            }
        }
        var rec = rec_opt orelse {
            return oauthErrJson(a, 400, "invalid_grant", "Authorization code is invalid or already used");
        };
        defer rec.deinit(self.gpa);

        if (rec.expires_at_sec < now) {
            return oauthErrJson(a, 400, "invalid_grant", "Authorization code expired");
        }
        if (!std.mem.eql(u8, rec.client_id, client_id)) {
            return oauthErrJson(a, 400, "invalid_grant", "client_id mismatch");
        }
        if (redirect_uri.len > 0 and !std.mem.eql(u8, rec.redirect_uri, redirect_uri)) {
            return oauthErrJson(a, 400, "invalid_grant", "redirect_uri mismatch");
        }

        const client = self.findClientLocked(rec.client_id) orelse {
            return oauthErrJson(a, 401, "invalid_client", "Unknown OAuth client");
        };

        if (client.client_secret_hash) |expected_hash| {
            const sec = client_secret orelse return oauthErrJson(a, 401, "invalid_client", "Missing client_secret");
            const got_hash = sha256Hex(sec);
            if (!constantTimeEql(&got_hash, &expected_hash)) {
                return oauthErrJson(a, 401, "invalid_client", "Invalid client_secret");
            }
        }

        if (rec.code_challenge.len > 0) {
            if (!verifyPkceS256(code_verifier, rec.code_challenge)) {
                return oauthErrJson(a, 400, "invalid_grant", "PKCE code_verifier verification failed");
            }
        } else if (client.client_secret_hash == null) {
            return oauthErrJson(a, 400, "invalid_grant", "PKCE code_challenge is required for public clients");
        }

        const access_tok = try makeRandomToken(a, self.io, access_token_prefix, 28);
        const refresh_tok = try makeRandomToken(a, self.io, refresh_token_prefix, 28);
        const tok_id = try makeRandomToken(self.gpa, self.io, "tok", 12);
        errdefer self.gpa.free(tok_id);
        const cid_copy = try self.gpa.dupe(u8, client.client_id);
        errdefer self.gpa.free(cid_copy);
        const cname_copy = try self.gpa.dupe(u8, client.client_name);
        errdefer self.gpa.free(cname_copy);
        const sc_copy = try self.gpa.dupe(u8, rec.scope);
        errdefer self.gpa.free(sc_copy);

        try self.tokens.append(self.gpa, .{
            .token_id = tok_id,
            .access_hash = sha256Hex(access_tok),
            .refresh_hash = sha256Hex(refresh_tok),
            .client_id = cid_copy,
            .client_name = cname_copy,
            .scope = sc_copy,
            .access_expires_at_sec = now + access_ttl_sec,
            .refresh_expires_at_sec = now + refresh_ttl_sec,
            .created_at_sec = now,
        });
        while (self.tokens.items.len > max_tokens) {
            var old = self.tokens.orderedRemove(0);
            old.deinit(self.gpa);
        }
        self.saveToDiskLocked();

        return .{
            .status = 200,
            .response_json = try formatTokenSuccessJson(a, access_tok, refresh_tok, rec.scope),
        };
    }

    pub fn refreshToken(
        self: *OAuthStore,
        a: std.mem.Allocator,
        refresh_tok: []const u8,
        client_id: ?[]const u8,
        client_secret: ?[]const u8,
    ) !TokenResult {
        const ref_hash = sha256Hex(refresh_tok);
        const now = self.nowSec();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var target: ?*TokenRecord = null;
        for (self.tokens.items) |*t| {
            if (constantTimeEql(&t.refresh_hash, &ref_hash)) {
                target = t;
                break;
            }
        }
        const tok = target orelse {
            return oauthErrJson(a, 400, "invalid_grant", "Refresh token is invalid or expired");
        };
        if (tok.refresh_expires_at_sec < now) {
            return oauthErrJson(a, 400, "invalid_grant", "Refresh token expired");
        }
        if (client_id) |cid| {
            if (cid.len > 0 and !std.mem.eql(u8, tok.client_id, cid)) {
                return oauthErrJson(a, 400, "invalid_grant", "client_id mismatch");
            }
        }
        if (self.findClientLocked(tok.client_id)) |client| {
            if (client.client_secret_hash) |expected_hash| {
                const sec = client_secret orelse return oauthErrJson(a, 401, "invalid_client", "Missing client_secret");
                const got_hash = sha256Hex(sec);
                if (!constantTimeEql(&got_hash, &expected_hash)) {
                    return oauthErrJson(a, 401, "invalid_client", "Invalid client_secret");
                }
            }
        }

        const next_access = try makeRandomToken(a, self.io, access_token_prefix, 28);
        const next_refresh = try makeRandomToken(a, self.io, refresh_token_prefix, 28);
        tok.access_hash = sha256Hex(next_access);
        tok.refresh_hash = sha256Hex(next_refresh);
        tok.access_expires_at_sec = now + access_ttl_sec;
        tok.refresh_expires_at_sec = now + refresh_ttl_sec;
        self.saveToDiskLocked();

        return .{
            .status = 200,
            .response_json = try formatTokenSuccessJson(a, next_access, next_refresh, tok.scope),
        };
    }

    pub fn verifyAccessToken(self: *OAuthStore, access_tok: []const u8) bool {
        if (!std.mem.startsWith(u8, access_tok, access_token_prefix)) return false;
        const hash = sha256Hex(access_tok);
        const now = self.nowSec();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.tokens.items) |*t| {
            if (constantTimeEql(&t.access_hash, &hash)) {
                return t.access_expires_at_sec >= now;
            }
        }
        return false;
    }

    fn findClientLocked(self: *OAuthStore, client_id: []const u8) ?*ClientRecord {
        for (self.clients.items) |*c| {
            if (std.mem.eql(u8, c.client_id, client_id)) return c;
        }
        return null;
    }

    fn pruneExpiredCodesLocked(self: *OAuthStore, now: i64) void {
        var i: usize = 0;
        while (i < self.codes.items.len) {
            if (self.codes.items[i].expires_at_sec < now) {
                var removed = self.codes.swapRemove(i);
                removed.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    // -----------------------------------------------------------------------
    // Disk Persistence (`~/.zpi/mcp-oauth.json`, 0o600 permissions)
    // -----------------------------------------------------------------------

    fn loadFromDisk(self: *OAuthStore) !void {
        const path = self.state_path orelse return;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(2 * 1024 * 1024)) catch return;
        defer self.gpa.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), raw, .{}) catch return;
        if (parsed.value != .object) return;
        const root = parsed.value.object;
        const now = self.nowSec();

        if (root.get("clients")) |cv| if (cv == .array) {
            for (cv.array.items) |item| {
                if (item != .object) continue;
                const co = item.object;
                const cid = getStr(co, "client_id") orelse continue;
                const cname = getStr(co, "client_name") orelse "MCP Client";
                const auth_m = getStr(co, "token_endpoint_auth_method") orelse "none";
                const uris_v = co.get("redirect_uris") orelse continue;
                if (uris_v != .array or uris_v.array.items.len == 0) continue;

                var uris_list: std.ArrayList([]u8) = .empty;
                errdefer {
                    for (uris_list.items) |u| self.gpa.free(u);
                    uris_list.deinit(self.gpa);
                }
                for (uris_v.array.items) |uv| {
                    if (uv == .string and isAllowedRedirectUri(uv.string)) {
                        try uris_list.append(self.gpa, try self.gpa.dupe(u8, uv.string));
                    }
                }
                if (uris_list.items.len == 0) {
                    uris_list.deinit(self.gpa);
                    continue;
                }

                var sec_hash: ?[64]u8 = null;
                if (getStr(co, "client_secret_hash")) |sh| {
                    if (sh.len == 64) {
                        var h: [64]u8 = undefined;
                        @memcpy(&h, sh);
                        sec_hash = h;
                    }
                }
                const created = getI64(co, "created_at_sec") orelse now;
                try self.clients.append(self.gpa, .{
                    .client_id = try self.gpa.dupe(u8, cid),
                    .client_secret_hash = sec_hash,
                    .client_name = try self.gpa.dupe(u8, cname),
                    .redirect_uris = try uris_list.toOwnedSlice(self.gpa),
                    .token_endpoint_auth_method = try self.gpa.dupe(u8, auth_m),
                    .created_at_sec = created,
                });
            }
        };

        if (root.get("tokens")) |tv| if (tv == .array) {
            for (tv.array.items) |item| {
                if (item != .object) continue;
                const to = item.object;
                const tid = getStr(to, "token_id") orelse continue;
                const ah = getStr(to, "access_hash") orelse continue;
                const rh = getStr(to, "refresh_hash") orelse continue;
                const cid = getStr(to, "client_id") orelse continue;
                const cname = getStr(to, "client_name") orelse "MCP Client";
                const sc = getStr(to, "scope") orelse "mcp";
                const aexp = getI64(to, "access_expires_at_sec") orelse 0;
                const rexp = getI64(to, "refresh_expires_at_sec") orelse 0;
                const created = getI64(to, "created_at_sec") orelse now;
                if (ah.len != 64 or rh.len != 64 or rexp < now) continue;

                var a_arr: [64]u8 = undefined;
                var r_arr: [64]u8 = undefined;
                @memcpy(&a_arr, ah);
                @memcpy(&r_arr, rh);

                try self.tokens.append(self.gpa, .{
                    .token_id = try self.gpa.dupe(u8, tid),
                    .access_hash = a_arr,
                    .refresh_hash = r_arr,
                    .client_id = try self.gpa.dupe(u8, cid),
                    .client_name = try self.gpa.dupe(u8, cname),
                    .scope = try self.gpa.dupe(u8, sc),
                    .access_expires_at_sec = aexp,
                    .refresh_expires_at_sec = rexp,
                    .created_at_sec = created,
                });
            }
        };
    }

    fn saveToDiskLocked(self: *OAuthStore) void {
        const path = self.state_path orelse return;
        var out = std.Io.Writer.Allocating.init(self.gpa);
        defer out.deinit();

        var json: std.json.Stringify = .{ .writer = &out.writer };
        json.beginObject() catch return;
        json.objectField("schema_version") catch return;
        json.write(@as(u32, 1)) catch return;

        json.objectField("clients") catch return;
        json.beginArray() catch return;
        for (self.clients.items) |*c| {
            json.beginObject() catch return;
            json.objectField("client_id") catch return;
            json.write(c.client_id) catch return;
            if (c.client_secret_hash) |*sh| {
                json.objectField("client_secret_hash") catch return;
                json.write(sh[0..]) catch return;
            }
            json.objectField("client_name") catch return;
            json.write(c.client_name) catch return;
            json.objectField("redirect_uris") catch return;
            json.beginArray() catch return;
            for (c.redirect_uris) |u| json.write(u) catch return;
            json.endArray() catch return;
            json.objectField("token_endpoint_auth_method") catch return;
            json.write(c.token_endpoint_auth_method) catch return;
            json.objectField("created_at_sec") catch return;
            json.write(c.created_at_sec) catch return;
            json.endObject() catch return;
        }
        json.endArray() catch return;

        json.objectField("tokens") catch return;
        json.beginArray() catch return;
        const now = self.nowSec();
        for (self.tokens.items) |*t| {
            if (t.refresh_expires_at_sec < now) continue;
            json.beginObject() catch return;
            json.objectField("token_id") catch return;
            json.write(t.token_id) catch return;
            json.objectField("access_hash") catch return;
            json.write(t.access_hash[0..]) catch return;
            json.objectField("refresh_hash") catch return;
            json.write(t.refresh_hash[0..]) catch return;
            json.objectField("client_id") catch return;
            json.write(t.client_id) catch return;
            json.objectField("client_name") catch return;
            json.write(t.client_name) catch return;
            json.objectField("scope") catch return;
            json.write(t.scope) catch return;
            json.objectField("access_expires_at_sec") catch return;
            json.write(t.access_expires_at_sec) catch return;
            json.objectField("refresh_expires_at_sec") catch return;
            json.write(t.refresh_expires_at_sec) catch return;
            json.objectField("created_at_sec") catch return;
            json.write(t.created_at_sec) catch return;
            json.endObject() catch return;
        }
        json.endArray() catch return;
        json.endObject() catch return;

        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        }
        const perms = @import("platform").filesystem.privatePermissions() catch return;
        const file = std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true, .permissions = perms }) catch return;
        defer file.close(self.io);
        @import("platform").filesystem.restrictPrivate(file) catch {};
        file.writeStreamingAll(self.io, out.written()) catch {};
    }
};

// ---------------------------------------------------------------------------
// Crypto, PKCE, Redirect Validation & Form / Query Parsing Helpers
// ---------------------------------------------------------------------------

pub fn sha256Hex(input: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

pub fn sha256Base64Url(input: []const u8) [43]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    var out: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &digest);
    return out;
}

pub fn verifyPkceS256(verifier: []const u8, expected_challenge: []const u8) bool {
    if (verifier.len < 43 or verifier.len > 128) return false;
    const computed = sha256Base64Url(verifier);
    return constantTimeEql(&computed, expected_challenge);
}

pub fn makeRandomToken(a: std.mem.Allocator, io: std.Io, prefix: []const u8, comptime byte_len: usize) ![]u8 {
    var raw: [byte_len]u8 = undefined;
    io.random(&raw);
    const enc_len = std.base64.url_safe_no_pad.Encoder.calcSize(byte_len);
    const out = try a.alloc(u8, prefix.len + enc_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.url_safe_no_pad.Encoder.encode(out[prefix.len..], &raw);
    return out;
}

pub fn isAllowedRedirectUri(uri: []const u8) bool {
    if (uri.len < 10 or uri.len > 2048) return false;
    if (std.mem.indexOfAny(u8, uri, "\r\n \t#") != null) return false;
    if (std.mem.startsWith(u8, uri, "https://")) {
        const rest = uri["https://".len..];
        const host_end = std.mem.indexOfAny(u8, rest, "/?:") orelse rest.len;
        return host_end > 0;
    }
    if (std.mem.startsWith(u8, uri, "http://127.0.0.1:") or
        std.mem.startsWith(u8, uri, "http://127.0.0.1/") or
        std.mem.startsWith(u8, uri, "http://localhost:") or
        std.mem.startsWith(u8, uri, "http://localhost/") or
        std.mem.startsWith(u8, uri, "http://[::1]:") or
        std.mem.startsWith(u8, uri, "http://[::1]/"))
    {
        return true;
    }
    return false;
}

pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= (x ^ y);
    return diff == 0;
}

pub const BasicCreds = struct {
    client_id: []u8,
    client_secret: []u8,
};

pub fn parseBasicAuth(a: std.mem.Allocator, header_opt: ?[]const u8) ?BasicCreds {
    const header = header_opt orelse return null;
    if (!std.mem.startsWith(u8, header, "Basic ")) return null;
    const b64 = std.mem.trim(u8, header[6..], " \t");
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return null;
    const dec = a.alloc(u8, dec_len) catch return null;
    std.base64.standard.Decoder.decode(dec, b64) catch return null;
    const colon = std.mem.indexOfScalar(u8, dec, ':') orelse return null;
    const cid = urlDecode(a, dec[0..colon]) catch return null;
    const csec = urlDecode(a, dec[colon + 1 ..]) catch return null;
    return .{ .client_id = cid, .client_secret = csec };
}

pub fn urlDecode(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const ch = raw[i];
        if (ch == '+') {
            try out.append(a, ' ');
        } else if (ch == '%' and i + 2 < raw.len) {
            const hi = hexVal(raw[i + 1]) orelse {
                try out.append(a, ch);
                continue;
            };
            const lo = hexVal(raw[i + 2]) orelse {
                try out.append(a, ch);
                continue;
            };
            try out.append(a, (hi << 4) | lo);
            i += 2;
        } else {
            try out.append(a, ch);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn urlEncode(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const hex = "0123456789ABCDEF";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (raw) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else {
            try out.append(a, '%');
            try out.append(a, hex[c >> 4]);
            try out.append(a, hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn parseQueryOrForm(a: std.mem.Allocator, raw: []const u8) !std.StringHashMapUnmanaged([]u8) {
    var map: std.StringHashMapUnmanaged([]u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            const k = try urlDecode(a, pair[0..eq]);
            const v = try urlDecode(a, pair[eq + 1 ..]);
            try map.put(a, k, v);
        } else {
            const k = try urlDecode(a, pair);
            try map.put(a, k, try a.dupe(u8, ""));
        }
    }
    return map;
}

pub fn appendQueryParam(a: std.mem.Allocator, base_uri: []const u8, key: []const u8, val: []const u8) ![]u8 {
    const sep: u8 = if (std.mem.indexOfScalar(u8, base_uri, '?') != null) '&' else '?';
    const ek = try urlEncode(a, key);
    const ev = try urlEncode(a, val);
    return std.fmt.allocPrint(a, "{s}{c}{s}={s}", .{ base_uri, sep, ek, ev });
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => v.integer,
        else => null,
    };
}

fn oauthErrJson(a: std.mem.Allocator, status: u16, code: []const u8, desc: []const u8) !TokenResult {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("error");
    try json.write(code);
    try json.objectField("error_description");
    try json.write(desc);
    try json.endObject();
    return .{ .status = status, .response_json = try a.dupe(u8, out.written()) };
}

fn formatTokenSuccessJson(a: std.mem.Allocator, access_tok: []const u8, refresh_tok: []const u8, scope: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("access_token");
    try json.write(access_tok);
    try json.objectField("token_type");
    try json.write("Bearer");
    try json.objectField("expires_in");
    try json.write(access_ttl_sec);
    try json.objectField("refresh_token");
    try json.write(refresh_tok);
    try json.objectField("scope");
    try json.write(scope);
    try json.endObject();
    return a.dupe(u8, out.written());
}

// ---------------------------------------------------------------------------
// Dark Terminal OAuth 2.1 Authorization Screen HTML
// ---------------------------------------------------------------------------

fn writeHtmlEscaped(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        }
    }
}

pub fn renderErrorHtml(a: std.mem.Allocator, title: []const u8, msg: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"/><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"/>" ++
            "<title>ZPI // OAUTH ERROR</title><style>:root{color-scheme:dark}*{box-sizing:border-box}" ++
            "html,body{margin:0;height:100%;background:#09090b;color:#a1a1aa;font-family:ui-monospace,Menlo,monospace;font-size:13px}" ++
            "body{display:grid;place-items:center;padding:24px}.box{width:min(540px,100%);border:1px solid #1f1f23;background:#0e0e11;padding:22px;border-radius:3px}" ++
            ".err{color:#e11d48;font-weight:700;margin:0 0 8px}p{margin:0;line-height:1.6}</style></head><body><main class=\"box\"><p class=\"err\">[ZPI MCP] ",
    );
    try writeHtmlEscaped(w, title);
    try w.writeAll("</p><p>");
    try writeHtmlEscaped(w, msg);
    try w.writeAll("</p></main></body></html>");
    return a.dupe(u8, out.written());
}

pub const AuthorizePageParams = struct {
    client_id: []const u8,
    client_name: []const u8,
    redirect_uri: []const u8,
    scope: []const u8,
    state: []const u8,
    code_challenge: []const u8,
    workspace: []const u8,
    sandbox_label: []const u8,
    error_msg: ?[]const u8 = null,
};

pub fn renderAuthorizeHtml(a: std.mem.Allocator, p: AuthorizePageParams) ![]u8 {
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"/><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"/>" ++
            "<title>ZPI // AUTHORIZE MCP CLIENT</title><meta name=\"robots\" content=\"noindex,nofollow\"/>" ++
            "<style>:root{color-scheme:dark}*{box-sizing:border-box}" ++
            "html,body{margin:0;min-height:100%;background:#09090b;color:#f4f4f5;font-family:ui-monospace,Menlo,monospace;font-size:13px;line-height:1.55}" ++
            "body{display:grid;place-items:center;padding:24px}" ++
            ".card{width:min(560px,100%);border:1px solid #1f1f23;background:#0e0e11;border-radius:3px;padding:22px 24px}" ++
            ".kicker{color:#e11d48;font-weight:700;letter-spacing:.06em;margin:0 0 6px}" ++
            ".sub{color:#71717a;font-size:11.5px;margin:0 0 16px}" ++
            ".meta{border:1px solid #1f1f23;background:#09090b;border-radius:3px;padding:12px 14px;margin-bottom:16px;display:grid;gap:7px}" ++
            ".row{display:flex;justify-content:space-between;gap:12px;font-size:12px}.k{color:#71717a;flex-shrink:0}.v{color:#f4f4f5;text-align:right;word-break:break-all}" ++
            ".field{display:flex;flex-direction:column;gap:6px;margin-bottom:14px}.field label{color:#a1a1aa;font-size:11.5px}" ++
            "input[type=password]{width:100%;background:#09090b;border:1px solid #2e2e36;border-radius:3px;color:#f4f4f5;font:inherit;padding:8px 10px;outline:none}" ++
            "input:focus{border-color:#e11d48}" ++
            ".err{color:#fda4af;background:rgba(225,29,72,.12);border:1px solid rgba(225,29,72,.4);border-radius:3px;padding:8px 10px;margin-bottom:14px;font-size:12px}" ++
            ".actions{display:flex;gap:10px;justify-content:flex-end;margin-top:6px}" ++
            "button{font:inherit;font-size:12px;padding:8px 14px;border-radius:3px;cursor:pointer}" ++
            ".btn-deny{background:#121216;color:#a1a1aa;border:1px solid #2e2e36}.btn-deny:hover{color:#fff}" ++
            ".btn-ok{background:#e11d48;color:#fff;border:1px solid #e11d48;font-weight:700}.btn-ok:hover{filter:brightness(1.08)}</style>" ++
            "</head><body><main class=\"card\"><p class=\"kicker\">[ZPI] MCP LINK AUTHORIZATION</p>" ++
            "<p class=\"sub\">LOCAL ZPI MCP SERVER // OAUTH 2.1 PKCE HANDSHAKE</p><div class=\"meta\">" ++
            "<div class=\"row\"><span class=\"k\">CLIENT</span><span class=\"v\">",
    );
    try writeHtmlEscaped(w, p.client_name);
    try w.writeAll("</span></div><div class=\"row\"><span class=\"k\">CLIENT ID</span><span class=\"v\">");
    try writeHtmlEscaped(w, p.client_id);
    try w.writeAll("</span></div><div class=\"row\"><span class=\"k\">CALLBACK</span><span class=\"v\">");
    try writeHtmlEscaped(w, p.redirect_uri);
    try w.writeAll("</span></div><div class=\"row\"><span class=\"k\">WORKSPACE</span><span class=\"v\">");
    try writeHtmlEscaped(w, p.workspace);
    try w.writeAll("</span></div><div class=\"row\"><span class=\"k\">SANDBOX</span><span class=\"v\">");
    try writeHtmlEscaped(w, p.sandbox_label);
    try w.writeAll("</span></div></div>");

    if (p.error_msg) |em| {
        try w.writeAll("<div class=\"err\">");
        try writeHtmlEscaped(w, em);
        try w.writeAll("</div>");
    }

    try w.writeAll("<form method=\"POST\" action=\"/oauth/authorize\" autocomplete=\"off\">");
    try writeHiddenField(w, "client_id", p.client_id);
    try writeHiddenField(w, "redirect_uri", p.redirect_uri);
    try writeHiddenField(w, "scope", p.scope);
    try writeHiddenField(w, "state", p.state);
    try writeHiddenField(w, "code_challenge", p.code_challenge);
    try w.writeAll(
        "<div class=\"field\"><label for=\"tok\">ZPI MCP BEARER TOKEN</label>" ++
            "<input id=\"tok\" name=\"operator_token\" type=\"password\" placeholder=\"Enter zpi mcp serve --token\" autofocus required/></div>" ++
            "<div class=\"actions\"><button type=\"submit\" name=\"decision\" value=\"deny\" class=\"btn-deny\" formnovalidate>DENY</button>" ++
            "<button type=\"submit\" name=\"decision\" value=\"approve\" class=\"btn-ok\">APPROVE ACCESS</button></div>" ++
            "</form></main></body></html>",
    );
    return a.dupe(u8, out.written());
}

fn writeHiddenField(w: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try w.writeAll("<input type=\"hidden\" name=\"");
    try writeHtmlEscaped(w, name);
    try w.writeAll("\" value=\"");
    try writeHtmlEscaped(w, value);
    try w.writeAll("\"/>");
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "mcp_oauth PKCE S256 and redirect URI validation" {
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";
    try std.testing.expect(verifyPkceS256(verifier, expected));
    try std.testing.expect(!verifyPkceS256("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXl", expected));
    try std.testing.expect(!verifyPkceS256("short", expected));

    try std.testing.expect(isAllowedRedirectUri("https://gemini.google.com/oauth/callback"));
    try std.testing.expect(isAllowedRedirectUri("http://127.0.0.1:41234/cb"));
    try std.testing.expect(isAllowedRedirectUri("http://localhost:3000/cb"));
    try std.testing.expect(!isAllowedRedirectUri("http://evil.example.com/cb"));
    try std.testing.expect(!isAllowedRedirectUri("javascript:alert(1)"));
    try std.testing.expect(!isAllowedRedirectUri("https://example.com/cb#frag"));
}

test "mcp_oauth full DCR, PKCE exchange, verify, refresh rotation, and disk reload" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/oauth.json", .{tmp.sub_path});
    defer a.free(state_path);

    var store = try OAuthStore.init(a, io, state_path);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ta = arena.allocator();

    // 1. Register public PKCE client via DCR
    const reg = try store.registerClientJson(ta, "{\"client_name\":\"Gemini Test\",\"redirect_uris\":[\"https://gemini.google.com/cb\"],\"token_endpoint_auth_method\":\"none\"}");
    const reg_parsed = try std.json.parseFromSlice(std.json.Value, ta, reg.response_json, .{});
    const client_id = reg_parsed.value.object.get("client_id").?.string;
    try std.testing.expect(std.mem.startsWith(u8, client_id, client_id_prefix));

    // 2. Mint code with PKCE challenge
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    const challenge = sha256Base64Url(verifier);
    const code = try store.createCode(ta, client_id, "https://gemini.google.com/cb", &challenge, "mcp");
    try std.testing.expect(std.mem.startsWith(u8, code, code_prefix));

    // 3. Wrong PKCE verifier rejected (and code consumed)
    const code2 = try store.createCode(ta, client_id, "https://gemini.google.com/cb", &challenge, "mcp");
    const bad_ex = try store.exchangeCode(ta, code2, client_id, null, "https://gemini.google.com/cb", "wrong_verifier_0123456789012345678901234567890123");
    try std.testing.expectEqual(@as(u16, 400), bad_ex.status);

    // 4. Valid PKCE exchange issues access_token + refresh_token
    const ex = try store.exchangeCode(ta, code, client_id, null, "https://gemini.google.com/cb", verifier);
    try std.testing.expectEqual(@as(u16, 200), ex.status);
    const ex_parsed = try std.json.parseFromSlice(std.json.Value, ta, ex.response_json, .{});
    const access_tok = ex_parsed.value.object.get("access_token").?.string;
    const refresh_tok = ex_parsed.value.object.get("refresh_token").?.string;
    try std.testing.expect(store.verifyAccessToken(access_tok));

    // 5. Reload from disk into a brand-new OAuthStore and verify token + refresh rotation
    var reloaded = try OAuthStore.init(a, io, state_path);
    defer reloaded.deinit();
    try std.testing.expect(reloaded.verifyAccessToken(access_tok));

    const ref = try reloaded.refreshToken(ta, refresh_tok, client_id, null);
    try std.testing.expectEqual(@as(u16, 200), ref.status);
    const ref_parsed = try std.json.parseFromSlice(std.json.Value, ta, ref.response_json, .{});
    const next_access = ref_parsed.value.object.get("access_token").?.string;
    try std.testing.expect(reloaded.verifyAccessToken(next_access));
    try std.testing.expect(!reloaded.verifyAccessToken(access_tok));
}
