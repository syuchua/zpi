//! Shared HTTP/HTTPS SSE transport with `NO_PROXY` matching and HTTPS `CONNECT`
//! TLS tunneling so all provider adapters support system proxies uniformly.
const builtin = @import("builtin");
const std = @import("std");
const model = @import("model");
const sse = @import("sse");
const http_headers = @import("http_headers");

/// Wall-clock budget for one provider request, including its SSE stream.
pub const default_request_timeout_ms: i64 = 300_000;

test "provider request timeout default is five minutes" {
    try std.testing.expectEqual(@as(i64, 300_000), default_request_timeout_ms);
}

pub const ProxyPolicy = enum { system, none };

/// Reusable thread-safe HTTP/HTTPS keep-alive connection pool and CA cache.
/// Owned by a long-lived session/harness and shared across turns and subagents.
pub const ConnectionPool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    ca_mutex: std.Io.Mutex = .init,
    custom_ca_path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ConnectionPool {
        return .{
            .allocator = allocator,
            .io = io,
            .client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *ConnectionPool) void {
        self.client.deinit();
        if (self.custom_ca_path) |p| self.allocator.free(p);
        self.* = undefined;
    }

    fn ensureCustomCa(self: *ConnectionPool, cert_file: []const u8) !void {
        self.ca_mutex.lockUncancelable(self.io);
        defer self.ca_mutex.unlock(self.io);
        if (self.custom_ca_path) |existing| {
            if (std.mem.eql(u8, existing, cert_file)) return;
        }
        const now = std.Io.Clock.real.now(self.io);
        var custom: std.crypto.Certificate.Bundle = .empty;
        errdefer custom.deinit(self.allocator);
        try loadCertFile(&custom, self.allocator, self.io, now, cert_file);
        const duped = try self.allocator.dupe(u8, cert_file);
        self.client.ca_bundle_lock.lock(self.io) catch {
            self.allocator.free(duped);
            return error.Canceled;
        };
        defer self.client.ca_bundle_lock.unlock(self.io);
        self.client.ca_bundle.deinit(self.allocator);
        self.client.ca_bundle = custom;
        self.client.now = now;
        if (self.custom_ca_path) |old| self.allocator.free(old);
        self.custom_ca_path = duped;
    }
};

pub const ErrorBodyFlags = struct {
    context_overflow: bool = false,
    transient: bool = false,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return needle.len > 0 and @import("text").containsIgnoreCase(haystack, needle);
}

/// Classify a bounded non-200 HTTP error body into two safe booleans without
/// retaining or reflecting any upstream response text.
pub fn classifyErrorBody(body: []const u8) ErrorBodyFlags {
    if (body.len == 0) return .{};
    const overflow_markers = [_][]const u8{
        "context_length_exceeded",
        "maximum context length",
        "prompt is too long",
        "input is too long",
        "request too large",
        "exceeds the maximum number of tokens",
        "exceeds the context window",
        "too many tokens",
        "token count exceeds",
        "context window exceeded",
        "context_window_exceeded",
    };
    var overflow = false;
    for (overflow_markers) |marker| {
        if (containsIgnoreCase(body, marker)) {
            overflow = true;
            break;
        }
    }
    const transient_markers = [_][]const u8{
        "overloaded_error",
        "overloaded",
        "rate_limit",
        "rate limit",
        "too many requests",
        "try again later",
        "temporarily unavailable",
        "service unavailable",
        "upstream error",
        "bad gateway",
        "server_error",
    };
    var transient = false;
    for (transient_markers) |marker| {
        if (containsIgnoreCase(body, marker)) {
            transient = true;
            break;
        }
    }
    return .{ .context_overflow = overflow, .transient = transient };
}

fn classifyErrorReader(body_reader: *std.Io.Reader) ErrorBodyFlags {
    var buf: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = body_reader.readSliceShort(buf[total..]) catch break;
        if (n == 0) break;
        total += n;
    }
    return classifyErrorBody(buf[0..total]);
}

pub fn retryHint(err: anyerror, status: ?std.http.Status, retry_after_ms: ?u64) model.RetryHint {
    return retryHintWithFlags(err, status, retry_after_ms, .{});
}

pub fn retryHintWithFlags(err: anyerror, status: ?std.http.Status, retry_after_ms: ?u64, flags: ErrorBodyFlags) model.RetryHint {
    return switch (err) {
        error.HttpRequestFailed => if (status) |code| blk: {
            const is_auth_or_missing = switch (code) {
                .unauthorized, .forbidden, .proxy_auth_required, .not_found, .method_not_allowed => true,
                else => false,
            };
            // A misdirected request can be retried over a different connection.
            const retryable = code == .misdirected_request or http_headers.isRetryableHttpStatus(code) or (!is_auth_or_missing and flags.transient);
            const overflow = code == .payload_too_large or
                ((code == .bad_request or code == .unprocessable_entity) and flags.context_overflow);
            break :blk .{
                .retryable = retryable,
                .retry_after_ms = retry_after_ms,
                .context_overflow = overflow,
            };
        } else .{ .retryable = flags.transient },
        error.ProxyConnectFailed => if (status != null and http_headers.isRetryableHttpStatus(status.?))
            .{ .retryable = true, .retry_after_ms = retry_after_ms }
        else
            .{ .retryable = false },
        error.RequestTimeout,
        error.TruncatedStream,
        error.IncompleteStream,
        error.IncompleteToolCall,
        error.StreamTruncated,
        // A malformed/incomplete provider SSE event is treated as transient:
        // gateways occasionally truncate a chunk or emit a partial item, and a
        // fresh request usually succeeds.
        error.InvalidResponse,
        error.EndOfStream,
        error.UnexpectedEndOfStream,
        error.ResponseReadFailed,
        error.ReadFailed,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.ConnectionAborted,
        error.NotConnected,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.TemporaryNameServerFailure,
        error.UnknownHostName,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.NetworkDown,
        error.NetworkSubsystemFailed,
        error.Timeout,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkInvalid,
        error.HttpHeadersInvalid,
        error.WriteFailed,
        error.BrokenPipe,
        error.TlsConnectionTruncated,
        error.TlsAlert,
        => .{ .retryable = true },
        else => .{ .retryable = false },
    };
}

pub const Request = struct {
    uri: std.Uri,
    authorization: ?[]const u8 = null,
    extra_headers: []const std.http.Header = &.{},
    payload: []const u8,
    environ: ?*const std.process.Environ.Map = null,
    proxy_policy: ProxyPolicy = .system,
    cancel_socket: ?*model.CancelSocket = null,
    /// Optional caller-supplied CA bundle (primarily for tests). When null,
    /// loads `SSL_CERT_FILE` (if set) or rescans OS root certificates.
    ca_bundle: ?*std.crypto.Certificate.Bundle = null,
    /// Optional reusable keep-alive connection pool for direct HTTP/HTTPS calls.
    pool: ?*ConnectionPool = null,
    timing: ?model.Timing = null,
};

pub fn postSse(
    allocator: std.mem.Allocator,
    io: std.Io,
    req_opts: Request,
    sse_sink: sse.Sink,
    done_flag: *const bool,
    out_status: *?std.http.Status,
    out_retry_after_ms: *?u64,
) !void {
    return postSseWithFlags(allocator, io, req_opts, sse_sink, done_flag, out_status, out_retry_after_ms, null);
}

pub fn postSseWithFlags(
    allocator: std.mem.Allocator,
    io: std.Io,
    req_opts: Request,
    sse_sink: sse.Sink,
    done_flag: *const bool,
    out_status: *?std.http.Status,
    out_retry_after_ms: *?u64,
    out_error_flags: ?*ErrorBodyFlags,
) !void {
    if (out_error_flags) |f| f.* = .{};
    const uri = req_opts.uri;
    const is_https = std.mem.eql(u8, uri.scheme, "https");
    const request_started = model.Timing.start(req_opts.timing, io);
    if (!is_https and !std.mem.eql(u8, uri.scheme, "http")) return error.InvalidEndpoint;
    if (uri.user != null or uri.password != null) return error.InvalidEndpoint;
    try http_headers.validateAll(req_opts.extra_headers);

    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const origin_host = std.Io.net.HostName.fromUri(uri, &host_buf) catch |err| switch (err) {
        error.UriMissingHost => return error.InvalidEndpoint,
        error.NameTooLong, error.InvalidHostName => return error.InvalidEndpoint,
    };
    const origin_port: u16 = uri.port orelse if (is_https) 443 else 80;

    var proxy_arena = std.heap.ArenaAllocator.init(allocator);
    defer proxy_arena.deinit();

    var probe_client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer probe_client.deinit();

    if (req_opts.proxy_policy == .system) {
        if (req_opts.environ) |env| {
            const bypass_loopback_http = !is_https and isLoopbackHost(origin_host.bytes);
            if (!bypass_loopback_http and !shouldBypassProxy(env, origin_host.bytes, origin_port)) {
                try probe_client.initDefaultProxies(proxy_arena.allocator(), env);
            }
        }
    }

    if (is_https) {
        if (probe_client.https_proxy) |proxy| {
            if (!(proxy.host.eql(origin_host) and proxy.port == origin_port and proxy.protocol == .tls)) {
                return runTunneledPost(
                    allocator,
                    io,
                    proxy.*,
                    origin_host,
                    origin_port,
                    req_opts,
                    sse_sink,
                    done_flag,
                    out_status,
                    out_retry_after_ms,
                    out_error_flags,
                );
            }
        }
    }

    const has_proxy = (is_https and probe_client.https_proxy != null) or (!is_https and probe_client.http_proxy != null);
    const use_pool = req_opts.pool != null and !has_proxy and req_opts.ca_bundle == null;
    const http_client: *std.http.Client = if (use_pool) &req_opts.pool.?.client else &probe_client;

    // If SSL_CERT_FILE was supplied for direct HTTPS, load it into std.http.Client's
    // bundle so custom roots work identically with and without a proxy.
    if (is_https) {
        if (req_opts.environ) |env| {
            if (env.get("SSL_CERT_FILE")) |cert_file| {
                if (cert_file.len > 0) {
                    if (use_pool) {
                        try req_opts.pool.?.ensureCustomCa(cert_file);
                    } else {
                        const now = std.Io.Clock.real.now(io);
                        var custom: std.crypto.Certificate.Bundle = .empty;
                        errdefer custom.deinit(allocator);
                        try loadCertFile(&custom, allocator, io, now, cert_file);
                        probe_client.now = now;
                        probe_client.ca_bundle = custom;
                    }
                }
            }
        }
    }

    const body_copy = try allocator.dupe(u8, req_opts.payload);
    defer allocator.free(body_copy);

    const max_attempts: usize = if (use_pool) 2 else 1;
    var attempt: usize = 0;
    while (attempt < max_attempts) : (attempt += 1) {
        var req = try http_client.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = use_pool,
            .headers = .{
                .authorization = if (req_opts.authorization) |value| .{ .override = value } else .omit,
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = req_opts.extra_headers,
        });
        defer req.deinit();
        if (req.connection) |conn| {
            if (req_opts.cancel_socket) |cs| cs.set(io, conn.stream_reader.stream);
        }
        defer if (req_opts.cancel_socket) |cs| cs.clear(io);

        req.sendBodyComplete(body_copy) catch |err| {
            if (use_pool and attempt == 0 and isStalePoolError(err)) {
                if (req.connection) |conn| conn.closing = true;
                continue;
            }
            return err;
        };
        model.Timing.finish(req_opts.timing, io, request_started, "http_connect_and_send");
        const response_started = model.Timing.start(req_opts.timing, io);
        var response = req.receiveHead(&.{}) catch |err| {
            const mapped = switch (err) {
                error.ReadFailed => if (req.connection) |conn| conn.getReadError() orelse error.ResponseReadFailed else error.ResponseReadFailed,
                else => err,
            };
            if (use_pool and attempt == 0 and isStalePoolError(mapped)) {
                if (req.connection) |conn| conn.closing = true;
                continue;
            }
            return mapped;
        };
        model.Timing.finish(req_opts.timing, io, response_started, "http_wait_for_response_headers");
        out_status.* = response.head.status;
        if (response.head.status != .ok) {
            if (response.head.status == .misdirected_request) {
                if (req.connection) |conn| conn.closing = true;
            }
            out_retry_after_ms.* = http_headers.parseRetryAfterMs(response.head);
            if (out_error_flags) |flags| {
                var err_buf: [4096]u8 = undefined;
                flags.* = classifyErrorReader(response.reader(&err_buf));
            }
            return error.HttpRequestFailed;
        }
        if (response.head.content_encoding != .identity) return error.UnsupportedContentEncoding;
        const content_type = response.head.content_type orelse return error.InvalidContentType;
        const delimiter = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, content_type[0..delimiter], " \t"), "text/event-stream")) {
            return error.InvalidContentType;
        }

        var transfer_buffer: [8192]u8 = undefined;
        const body_reader = response.reader(&transfer_buffer);
        try timedDrainSseStream(allocator, io, req_opts.timing, body_reader, sse_sink, done_flag);
        if (use_pool) drainTrailingEof(body_reader);
        return;
    }
}

fn isStalePoolError(err: anyerror) bool {
    return switch (err) {
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.WriteFailed,
        error.EndOfStream,
        error.ResponseReadFailed,
        error.TlsConnectionTruncated,
        => true,
        else => false,
    };
}

fn drainTrailingEof(body_reader: *std.Io.Reader) void {
    var discard: [1024]u8 = undefined;
    var drained: usize = 0;
    while (drained < 4096) {
        const buffered = body_reader.buffered();
        if (buffered.len > 0) {
            body_reader.toss(buffered.len);
            drained += buffered.len;
            continue;
        }
        var vec = [_][]u8{&discard};
        const n = body_reader.readVec(&vec) catch return;
        if (n == 0) return;
        drained += n;
    }
}

fn runTunneledPost(
    allocator: std.mem.Allocator,
    io: std.Io,
    proxy: std.http.Client.Proxy,
    origin_host: std.Io.net.HostName,
    origin_port: u16,
    req_opts: Request,
    sse_sink: sse.Sink,
    done_flag: *const bool,
    out_status: *?std.http.Status,
    out_retry_after_ms: *?u64,
    out_error_flags: ?*ErrorBodyFlags,
) !void {
    const request_started = model.Timing.start(req_opts.timing, io);
    const tls_buf_len = std.crypto.tls.Client.min_buffer_len;
    const max_head_len: usize = 16 * 1024;
    const now = std.Io.Clock.real.now(io);

    var owned_bundle: std.crypto.Certificate.Bundle = .empty;
    defer owned_bundle.deinit(allocator);
    var bundle_lock: std.Io.RwLock = .init;
    const active_bundle: *std.crypto.Certificate.Bundle = if (req_opts.ca_bundle) |provided|
        provided
    else blk: {
        if (req_opts.environ) |env| {
            if (env.get("SSL_CERT_FILE")) |cert_file| {
                if (cert_file.len > 0) {
                    try loadCertFile(&owned_bundle, allocator, io, now, cert_file);
                    break :blk &owned_bundle;
                }
            }
        }
        owned_bundle.rescan(allocator, io, now) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return error.CertificateBundleLoadFailure,
        };
        break :blk &owned_bundle;
    };

    var stream = try proxy.host.connect(io, proxy.port, .{ .mode = .stream });
    defer stream.close(io);
    if (req_opts.cancel_socket) |cs| cs.set(io, stream);
    defer if (req_opts.cancel_socket) |cs| cs.clear(io);

    const sock_read_buf = try allocator.alloc(u8, tls_buf_len + max_head_len);
    defer allocator.free(sock_read_buf);
    const sock_write_buf = try allocator.alloc(u8, tls_buf_len);
    defer allocator.free(sock_write_buf);
    var sock_reader = stream.reader(io, sock_read_buf);
    var sock_writer = stream.writer(io, sock_write_buf);

    var outer_tls_read_buf: ?[]u8 = null;
    defer if (outer_tls_read_buf) |b| allocator.free(b);
    var outer_tls_write_buf: ?[]u8 = null;
    defer if (outer_tls_write_buf) |b| allocator.free(b);
    var outer_tls: std.crypto.tls.Client = undefined;
    var has_outer_tls = false;

    if (proxy.protocol == .tls) {
        outer_tls_read_buf = try allocator.alloc(u8, tls_buf_len + max_head_len);
        outer_tls_write_buf = try allocator.alloc(u8, tls_buf_len);
        var outer_entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&outer_entropy);
        outer_tls = std.crypto.tls.Client.init(&sock_reader.interface, &sock_writer.interface, .{
            .host = .{ .explicit = proxy.host.bytes },
            .ca = .{ .bundle = .{
                .gpa = allocator,
                .io = io,
                .lock = &bundle_lock,
                .bundle = active_bundle,
            } },
            .read_buffer = outer_tls_read_buf.?,
            .write_buffer = outer_tls_write_buf.?,
            .entropy = &outer_entropy,
            .realtime_now = now,
            .allow_truncation_attacks = true,
        }) catch |err| switch (err) {
            error.WriteFailed => return sock_writer.err orelse error.TlsInitializationFailed,
            error.ReadFailed => return sock_reader.err orelse error.TlsInitializationFailed,
            error.Canceled => |e| return e,
            else => return error.TlsInitializationFailed,
        };
        has_outer_tls = true;
    }

    const tunnel_in: *std.Io.Reader = if (has_outer_tls) &outer_tls.reader else &sock_reader.interface;
    const tunnel_out: *std.Io.Writer = if (has_outer_tls) &outer_tls.writer else &sock_writer.interface;

    // 1. Establish HTTP CONNECT tunnel to origin_host:origin_port.
    try writeAuthorityRequestLine(tunnel_out, "CONNECT ", origin_host.bytes, origin_port, " HTTP/1.1\r\n");
    try writeAuthorityHeader(tunnel_out, "host: ", origin_host.bytes, origin_port);
    if (proxy.authorization) |auth| {
        try tunnel_out.writeAll("proxy-authorization: ");
        try tunnel_out.writeAll(auth);
        try tunnel_out.writeAll("\r\n");
    }
    try tunnel_out.writeAll("proxy-connection: keep-alive\r\n\r\n");
    try tunnel_out.flush();
    if (has_outer_tls) try sock_writer.interface.flush();

    var connect_http = std.http.Reader{
        .in = tunnel_in,
        .state = .ready,
        .interface = undefined,
        .max_head_len = max_head_len,
    };
    const connect_head_bytes = connect_http.receiveHead() catch |err| switch (err) {
        error.ReadFailed => return sock_reader.err orelse error.ResponseReadFailed,
        error.HttpConnectionClosing, error.HttpRequestTruncated => |e| return e,
        else => return error.ProxyConnectFailed,
    };
    const connect_head = std.http.Client.Response.Head.parse(connect_head_bytes) catch return error.ProxyConnectFailed;
    if (connect_head.status.class() != .success) {
        out_status.* = connect_head.status;
        out_retry_after_ms.* = http_headers.parseRetryAfterMs(connect_head);
        return error.ProxyConnectFailed;
    }

    // 2. Negotiate origin TLS inside the established tunnel.
    const tls_read_buf = try allocator.alloc(u8, tls_buf_len + max_head_len);
    defer allocator.free(tls_read_buf);
    const tls_write_buf = try allocator.alloc(u8, tls_buf_len);
    defer allocator.free(tls_write_buf);
    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);

    var origin_tls = std.crypto.tls.Client.init(tunnel_in, tunnel_out, .{
        .host = .{ .explicit = origin_host.bytes },
        .ca = .{ .bundle = .{
            .gpa = allocator,
            .io = io,
            .lock = &bundle_lock,
            .bundle = active_bundle,
        } },
        .read_buffer = tls_read_buf,
        .write_buffer = tls_write_buf,
        .entropy = &entropy,
        .realtime_now = now,
        .allow_truncation_attacks = true,
    }) catch |err| switch (err) {
        error.WriteFailed => return sock_writer.err orelse error.TlsInitializationFailed,
        error.ReadFailed => return sock_reader.err orelse error.TlsInitializationFailed,
        error.Canceled => |e| return e,
        else => return error.TlsInitializationFailed,
    };

    // 3. Send HTTP/1.1 POST request over origin TLS.
    const w = &origin_tls.writer;
    try w.writeAll("POST ");
    if (req_opts.uri.path.isEmpty()) {
        try w.writeByte('/');
        try req_opts.uri.writeToStream(w, .{ .query = true });
    } else {
        try req_opts.uri.writeToStream(w, .{ .path = true, .query = true });
    }
    try w.writeAll(" HTTP/1.1\r\n");
    try w.writeAll("host: ");
    try req_opts.uri.writeToStream(w, .{ .authority = true });
    try w.writeAll("\r\n");
    if (req_opts.authorization) |auth| {
        try w.writeAll("authorization: ");
        try w.writeAll(auth);
        try w.writeAll("\r\n");
    }
    try w.writeAll("user-agent: zig/");
    try w.writeAll(builtin.zig_version_string);
    try w.writeAll(" (std.http)\r\n");
    try w.writeAll("connection: close\r\n");
    try w.writeAll("accept-encoding: identity\r\n");
    try w.print("content-length: {d}\r\n", .{req_opts.payload.len});
    try w.writeAll("content-type: application/json\r\n");
    for (req_opts.extra_headers) |header| {
        try w.writeAll(header.name);
        try w.writeAll(": ");
        try w.writeAll(header.value);
        try w.writeAll("\r\n");
    }
    try w.writeAll("\r\n");
    try w.writeAll(req_opts.payload);
    try w.flush();
    try tunnel_out.flush();
    if (has_outer_tls) try sock_writer.interface.flush();

    // 4. Read HTTP response head and stream SSE body.
    var resp_http = std.http.Reader{
        .in = &origin_tls.reader,
        .state = .ready,
        .interface = undefined,
        .max_head_len = max_head_len,
    };
    model.Timing.finish(req_opts.timing, io, request_started, "http_connect_and_send");
    const response_started = model.Timing.start(req_opts.timing, io);
    const resp_head_bytes = resp_http.receiveHead() catch |err| switch (err) {
        error.ReadFailed => return if (origin_tls.read_err) |e| e else if (sock_reader.err) |e| e else error.ResponseReadFailed,
        else => |e| return e,
    };
    const head = try std.http.Client.Response.Head.parse(resp_head_bytes);
    model.Timing.finish(req_opts.timing, io, response_started, "http_wait_for_response_headers");
    out_status.* = head.status;
    if (head.status != .ok) {
        out_retry_after_ms.* = http_headers.parseRetryAfterMs(head);
        if (out_error_flags) |flags| {
            var err_buf: [4096]u8 = undefined;
            flags.* = classifyErrorReader(resp_http.bodyReader(&err_buf, head.transfer_encoding, head.content_length));
        }
        return error.HttpRequestFailed;
    }
    if (head.content_encoding != .identity) return error.UnsupportedContentEncoding;
    const content_type = head.content_type orelse return error.InvalidContentType;
    const delimiter = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, content_type[0..delimiter], " \t"), "text/event-stream")) {
        return error.InvalidContentType;
    }

    var transfer_buffer: [8192]u8 = undefined;
    const body_reader = resp_http.bodyReader(&transfer_buffer, head.transfer_encoding, head.content_length);
    try timedDrainSseStream(allocator, io, req_opts.timing, body_reader, sse_sink, done_flag);
}

fn timedDrainSseStream(allocator: std.mem.Allocator, io: std.Io, timing: ?model.Timing, reader: *std.Io.Reader, sink: sse.Sink, done: *const bool) !void {
    const started = model.Timing.start(timing, io);
    try drainSseStream(allocator, reader, sink, done);
    model.Timing.finish(timing, io, started, "sse_read_decode_and_delivery");
}

fn drainSseStream(
    allocator: std.mem.Allocator,
    body_reader: *std.Io.Reader,
    sse_sink: sse.Sink,
    done_flag: *const bool,
) !void {
    var framing = sse.Decoder.init(allocator, 1024 * 1024);
    defer framing.deinit();
    var chunk: [8192]u8 = undefined;
    while (!done_flag.*) {
        const buffered = body_reader.buffered();
        if (buffered.len > 0) {
            try framing.feed(buffered, sse_sink);
            body_reader.toss(buffered.len);
            continue;
        }
        var vectors = [_][]u8{&chunk};
        const count = body_reader.readVec(&vectors) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return error.ResponseReadFailed,
        };
        if (count > 0) try framing.feed(chunk[0..count], sse_sink);
    }
    try framing.finish();
    if (!done_flag.*) return error.TruncatedStream;
}

fn loadCertFile(
    bundle: *std.crypto.Certificate.Bundle,
    allocator: std.mem.Allocator,
    io: std.Io,
    now: std.Io.Timestamp,
    path: []const u8,
) !void {
    if (std.fs.path.isAbsolute(path)) {
        bundle.addCertsFromFilePathAbsolute(allocator, io, now, path) catch return error.CertificateBundleLoadFailure;
    } else {
        bundle.addCertsFromFilePath(allocator, io, now, std.Io.Dir.cwd(), path) catch return error.CertificateBundleLoadFailure;
    }
}

fn writeAuthorityRequestLine(w: *std.Io.Writer, prefix: []const u8, host: []const u8, port: u16, suffix: []const u8) !void {
    try w.writeAll(prefix);
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[")) {
        try w.print("[{s}]:{d}", .{ host, port });
    } else {
        try w.print("{s}:{d}", .{ host, port });
    }
    try w.writeAll(suffix);
}

fn writeAuthorityHeader(w: *std.Io.Writer, prefix: []const u8, host: []const u8, port: u16) !void {
    try w.writeAll(prefix);
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[")) {
        try w.print("[{s}]:{d}\r\n", .{ host, port });
    } else {
        try w.print("{s}:{d}\r\n", .{ host, port });
    }
}

pub fn isLoopbackHost(raw_host: []const u8) bool {
    const host = trimBrackets(raw_host);
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (host.len > ".localhost".len and std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    if (parseIpv4(host)) |v4| return v4[0] == 127;
    if (parseIpv6(host)) |v6| {
        for (v6[0..15]) |b| if (b != 0) return false;
        return v6[15] == 1;
    }
    return false;
}

pub fn shouldBypassProxy(env: *const std.process.Environ.Map, raw_host: []const u8, port: u16) bool {
    const raw_list = blk: {
        if (env.get("NO_PROXY")) |v| {
            if (v.len > 0) break :blk v;
        }
        if (env.get("no_proxy")) |v| {
            if (v.len > 0) break :blk v;
        }
        return false;
    };
    const host = trimBrackets(raw_host);
    var it = std.mem.splitScalar(u8, raw_list, ',');
    while (it.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t\r\n");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (std.ascii.eqlIgnoreCase(entry, "<local>")) {
            if (std.mem.indexOfScalar(u8, host, '.') == null and std.mem.indexOfScalar(u8, host, ':') == null) {
                return true;
            }
            continue;
        }

        var rule_host = entry;
        if (std.mem.startsWith(u8, entry, "[")) {
            const close = std.mem.indexOfScalar(u8, entry, ']') orelse continue;
            rule_host = entry[1..close];
            const rest = entry[close + 1 ..];
            if (rest.len > 0) {
                if (rest[0] != ':') continue;
                const rule_port = std.fmt.parseInt(u16, rest[1..], 10) catch continue;
                if (rule_port != port) continue;
            }
        } else if (std.mem.indexOfScalar(u8, entry, '/') == null) {
            if (std.mem.indexOfScalar(u8, entry, ':')) |colon| {
                // Only treat as host:port when there is a single colon (not bare IPv6 literal).
                if (std.mem.lastIndexOfScalar(u8, entry, ':') == colon) {
                    const rule_port = std.fmt.parseInt(u16, entry[colon + 1 ..], 10) catch continue;
                    if (rule_port != port) continue;
                    rule_host = entry[0..colon];
                }
            }
        }

        if (std.mem.indexOfScalar(u8, rule_host, '/')) |slash| {
            if (matchCidr(host, rule_host[0..slash], rule_host[slash + 1 ..])) return true;
            continue;
        }

        if (std.mem.indexOfScalar(u8, rule_host, '*') != null) {
            if (matchGlobCaseInsensitive(rule_host, host)) return true;
            continue;
        }

        const norm_rule = std.mem.trimStart(u8, rule_host, ".");
        if (norm_rule.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, norm_rule)) return true;
        if (host.len > norm_rule.len and host[host.len - norm_rule.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - norm_rule.len ..], norm_rule))
        {
            return true;
        }
    }
    return false;
}

fn matchGlobCaseInsensitive(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            star_t = t;
            p += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
    return p == pattern.len;
}

fn parseIpv4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, text, '.');
    var idx: usize = 0;
    while (it.next()) |part| : (idx += 1) {
        if (idx >= 4 or part.len == 0 or part.len > 3) return null;
        out[idx] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (idx == 4) out else null;
}

fn parseIpv6(text: []const u8) ?[16]u8 {
    const addr = std.Io.net.Ip6Address.parse(text, 0) catch return null;
    return addr.bytes;
}

fn matchCidr(host: []const u8, net_str: []const u8, prefix_str: []const u8) bool {
    const prefix = std.fmt.parseInt(u8, prefix_str, 10) catch return false;
    if (parseIpv4(net_str)) |net_v4| {
        if (prefix > 32) return false;
        const host_v4 = parseIpv4(host) orelse return false;
        const host_u32 = std.mem.readInt(u32, &host_v4, .big);
        const net_u32 = std.mem.readInt(u32, &net_v4, .big);
        if (prefix == 0) return true;
        const shift: u5 = @intCast(32 - prefix);
        const mask: u32 = (~@as(u32, 0)) << shift;
        return (host_u32 & mask) == (net_u32 & mask);
    }
    if (parseIpv6(trimBrackets(net_str))) |net_v6| {
        if (prefix > 128) return false;
        const host_v6 = parseIpv6(host) orelse return false;
        const full_bytes = prefix / 8;
        const rem_bits: u3 = @intCast(prefix % 8);
        if (!std.mem.eql(u8, host_v6[0..full_bytes], net_v6[0..full_bytes])) return false;
        if (rem_bits == 0) return true;
        const mask: u8 = @as(u8, 0xff) << @intCast(8 - @as(u4, rem_bits));
        return (host_v6[full_bytes] & mask) == (net_v6[full_bytes] & mask);
    }
    return false;
}

fn trimBrackets(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') return host[1 .. host.len - 1];
    return host;
}
