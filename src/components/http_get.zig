//! Conditional HTTP GET helper built on the lower-level `std.http.Client.request`
//! API so response headers (notably `ETag`) are observable; `Client.fetch`
//! returns only the status. Announcements (RSS) use it for `If-None-Match`
//! conditional fetches that skip unchanged downloads (304).
//!
//! Requests ask for `identity` encoding: `Response.reader` returns encoded
//! bytes as-is, so an encoded reply fails with `HttpContentEncodingUnsupported`
//! instead of handing compressed data to a parser.
//! `requestToWriter` also streams plain or JSON request responses into a
//! caller-owned writer; callers own deadlines and cancellation.

const std = @import("std");
const http = std.http;
const Io = std.Io;
const host_mod = @import("../util/host.zig");

/// Request headers that advertise only the identity encoding.
pub const identity_headers: http.Client.Request.Headers = .{ .accept_encoding = .{ .override = "identity" } };

/// `Request.accept_encoding` value that rejects any encoded response body.
pub const identity_only = blk: {
    var accepted: @TypeOf(http.Client.Request.default_accept_encoding) = @splat(false);
    accepted[@backingInt(http.ContentEncoding.identity)] = true;
    break :blk accepted;
};

/// `Client.request` that also accepts an IPv6 literal host. The client refuses
/// the brackets as a host name, but can connect to the address. A certificate
/// must name the address.
pub fn openRequest(client: *http.Client, method: http.Method, uri: std.Uri, options: http.Client.RequestOptions) !http.Client.Request {
    var opened = options;
    if (opened.connection == null) if (http.Client.Protocol.fromUri(uri)) |protocol| {
        var buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return error.UriMissingHost).toRaw(&buf) catch return error.NameTooLong;
        const address = host_mod.unbracket(host);
        if (address.len != host.len) {
            _ = Io.net.IpAddress.parseIp6(address, 0) catch return error.InvalidHostName;
            if (protocol == .tls) try loadCertificates(client);
            opened.connection = try client.connectTcp(.{ .bytes = address }, uri.port orelse switch (protocol) {
                .plain => 80,
                .tls => 443,
            }, protocol);
        }
    };
    return client.request(method, uri, opened);
}

/// Load the system's certificates once, as `Client.request` does before it
/// opens a TLS connection itself.
fn loadCertificates(client: *http.Client) !void {
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

/// GitHub rate-limit headers from one response. Fields stay null when the
/// header was absent or did not parse as a decimal integer.
pub const RateLimit = struct {
    limit: ?i64 = null,
    remaining: ?i64 = null,
    reset: ?i64 = null,

    fn capture(self: *RateLimit, head: *const http.Client.Response.Head) void {
        var it = head.iterateHeaders();
        while (it.next()) |h| {
            const value = std.mem.trim(u8, h.value, " \t");
            if (std.ascii.eqlIgnoreCase(h.name, "x-ratelimit-limit")) {
                self.limit = std.fmt.parseInt(i64, value, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "x-ratelimit-remaining")) {
                self.remaining = std.fmt.parseInt(i64, value, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "x-ratelimit-reset")) {
                self.reset = std.fmt.parseInt(i64, value, 10) catch null;
            }
        }
    }
};

/// Send one request and stream its identity-encoded response to `writer`.
/// All arguments borrow for the call; the caller keeps the client alive until
/// any concurrent invocation has joined.
pub fn requestToWriter(client: *http.Client, method: http.Method, url: []const u8, payload: ?[]const u8, headers: []const http.Header, writer: *Io.Writer) !http.Status {
    return requestToWriterRate(client, method, url, payload, headers, writer, null);
}

/// Whether a redirect from `from` to `to` keeps the transport security of `from`.
fn redirectKeepsTls(from: std.Uri, to: std.Uri) bool {
    const Protocol = http.Client.Protocol;
    return Protocol.fromUri(from) != .tls or Protocol.fromUri(to) == .tls;
}

/// `Request.receiveHead` for a bodiless request whose response will be trusted
/// or installed: any redirect from https to http fails with `InsecureRedirect`
/// before the plaintext host is contacted. Call it in place of `receiveHead`,
/// after `sendBodiless`; it honors `redirect_behavior`, and `req` stays owned by
/// the caller. `redirect_buffer` must outlive `req`, whose `uri` may point into it.
pub fn receiveHeadKeepingTls(req: *http.Client.Request, redirect_buffer: []u8) !http.Client.Response {
    if (req.redirect_behavior == .unhandled) return req.receiveHead(redirect_buffer);
    // Bump-allocate from `redirect_buffer` so earlier hops' slices (scheme,
    // host, path, query) referenced by `req.uri` are never overwritten by a
    // subsequent `resolveInPlace` (including relative redirects).
    var remaining_buf = redirect_buffer;
    const accept_encoding = req.accept_encoding;
    var remaining = req.redirect_behavior.remaining();
    req.redirect_behavior = .unhandled;
    while (true) : (remaining -= 1) {
        // The encoding of a redirect body is irrelevant; the final one is checked below.
        req.accept_encoding = @splat(true);
        const response = try req.receiveHead(&.{});
        const head = &response.head;
        if (head.status.class() != .redirect or head.status == .not_modified) {
            if (!accept_encoding[@backingInt(head.content_encoding)]) return error.HttpContentEncodingUnsupported;
            return response;
        }
        if (remaining == 0) return error.TooManyHttpRedirects;
        const location = head.location orelse return error.HttpRedirectLocationMissing;
        var aux = remaining_buf;
        if (location.len > aux.len) return error.HttpRedirectLocationOversize;
        @memcpy(aux[0..location.len], location);
        const uri = req.uri.resolveInPlace(location.len, &aux) catch |err| switch (err) {
            error.NoSpaceLeft => return error.HttpRedirectLocationOversize,
            else => return error.HttpRedirectLocationInvalid,
        };
        remaining_buf = aux;
        if (!redirectKeepsTls(req.uri, uri)) return error.InsecureRedirect;
        const next = try openRequest(req.client, req.method, uri, .{
            .headers = req.headers,
            .extra_headers = req.extra_headers,
            .keep_alive = req.keep_alive,
            .redirect_behavior = .unhandled,
        });
        req.deinit();
        req.* = next;
        try req.sendBodiless();
    }
}

/// Fail when the connection closed before the whole body arrived, which the
/// reader reports as a normal end. Call it once the body reader has ended.
pub fn expectWholeBody(response: *const http.Client.Response) error{HttpBodyTruncated}!void {
    switch (response.head.status) {
        // These have no body, whatever length they name.
        .no_content, .not_modified => return,
        else => if (response.request.reader.state == .body_remaining_content_length) return error.HttpBodyTruncated,
    }
}

pub const DownloadOptions = struct {
    max_bytes: usize,
    require_nonempty: bool = false,
    /// Sync `output` before returning. Required when the caller publishes it by
    /// rename or link; not when it is read and discarded.
    sync: bool,
    /// Refuse redirects from https to http. For bodies that get installed.
    keep_tls: bool,
};

/// Stream a bounded GET body to `output` with identity encoding.
/// Errors: HttpStatus on non-2xx, TooLarge past `max_bytes`, Empty on a
/// zero-length body when `require_nonempty`, HttpBodyTruncated on a body
/// shorter than its Content-Length, InsecureRedirect under `keep_tls`.
pub fn downloadToFile(io: Io, alloc: std.mem.Allocator, url: []const u8, output: Io.File, options: DownloadOptions) !usize {
    var client: http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    var req = try client.request(.GET, try std.Uri.parse(url), .{ .headers = identity_headers, .keep_alive = false, .redirect_behavior = @fromBackingInt(3) });
    defer req.deinit();
    req.accept_encoding = identity_only;
    try req.sendBodiless();
    var head: [8192]u8 = undefined;
    var response = try if (options.keep_tls) receiveHeadKeepingTls(&req, &head) else req.receiveHead(&head);
    if (response.head.status.class() != .success) return error.HttpStatus;
    var transfer: [16384]u8 = undefined;
    const reader = response.reader(&transfer);
    var limited = reader.limited(.limited(options.max_bytes), &.{});
    var output_buffer: [32768]u8 = undefined;
    var writer = output.writer(io, &output_buffer);
    const size = try limited.interface.streamRemaining(&writer.interface);
    if (options.require_nonempty and size == 0) return error.Empty;
    _ = reader.takeByte() catch |err| switch (err) {
        error.EndOfStream => {
            try expectWholeBody(&response);
            try writer.end();
            if (options.sync) try output.sync(io);
            return size;
        },
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
    };
    return error.TooLarge;
}

/// `requestToWriter` plus GitHub rate-limit capture from the response head.
/// A caller that passes `rate_out` reads release metadata, which decides what
/// gets installed, so its redirects must keep TLS.
pub fn requestToWriterRate(client: *http.Client, method: http.Method, url: []const u8, payload: ?[]const u8, headers: []const http.Header, writer: *Io.Writer, rate_out: ?*RateLimit) !http.Status {
    // Caller headers (e.g. a device-template Authorization) travel in
    // `extra_headers`, the only tier stdlib 0.17.1 actually emits in
    // `sendHead` (`privileged_headers` is stripped on redirect but never
    // written). Stdlib keeps `extra_headers` across cross-domain
    // redirects, so when headers are present, redirects are not followed:
    // the 3xx status is returned and the headers never reach a new origin.
    // Header-less requests (release downloads) keep auto-redirects.
    const follow_redirects = payload == null and headers.len == 0;
    var req = try openRequest(client, method, try std.Uri.parse(url), .{
        .headers = identity_headers,
        .extra_headers = headers,
        .keep_alive = false,
        .redirect_behavior = if (follow_redirects) @fromBackingInt(3) else .unhandled,
    });
    defer req.deinit();
    req.accept_encoding = identity_only;
    if (payload) |data| {
        req.transfer_encoding = .{ .content_length = data.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(data);
        try body.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var redirect_buf: [8192]u8 = undefined;
    const aux: []u8 = if (follow_redirects) &redirect_buf else &.{};
    var response = try if (rate_out != null) receiveHeadKeepingTls(&req, aux) else req.receiveHead(aux);
    if (rate_out) |out| out.capture(&response.head);
    var transfer_buf: [1024]u8 = undefined;
    _ = response.reader(&transfer_buf).streamRemaining(writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => return err,
    };
    try expectWholeBody(&response);
    return response.head.status;
}

pub const Result = struct {
    status: u16,
    /// Response body (gpa-owned). Empty on 304.
    body: []u8,
    /// UTF-8 response ETag (gpa-owned). Opaque non-UTF-8 values are omitted.
    etag: ?[]u8,
    /// True when the server returned 304 Not Modified.
    not_modified: bool,

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        if (self.etag) |e| gpa.free(e);
    }
};

/// Perform a GET on `url`. When `if_none_match` is non-null it is sent as the
/// `If-None-Match` request header; a 304 response sets `not_modified=true` with
/// an empty body. Captures the response `ETag` for the caller to persist.
pub fn getConditional(
    gpa: std.mem.Allocator,
    io: Io,
    url: []const u8,
    if_none_match: ?[]const u8,
) !Result {
    const uri = try std.Uri.parse(url);

    var client: http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var extra_storage: [1]http.Header = undefined;
    var extra: []const http.Header = &.{};
    if (if_none_match) |etag| {
        extra_storage[0] = .{ .name = "If-None-Match", .value = etag };
        extra = extra_storage[0..1];
    }

    // Send validators via `extra_headers` (the only tier stdlib emits);
    // when validators are present, do not follow redirects so they can
    // never leak to a cross-origin target; a 3xx is returned as-is.
    const has_validator = extra.len != 0;
    var req = try client.request(.GET, uri, .{ .headers = identity_headers, .extra_headers = extra, .keep_alive = false, .redirect_behavior = if (has_validator) .unhandled else @fromBackingInt(3) });
    defer req.deinit();
    req.accept_encoding = identity_only;
    try req.sendBodiless();

    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(if (has_validator) &.{} else &redirect_buf);

    const status: u16 = @backingInt(response.head.status);

    // Capture the ETag header (case-insensitive).
    var etag_out: ?[]u8 = null;
    errdefer if (etag_out) |e| gpa.free(e);
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "etag")) {
            if (std.unicode.utf8ValidateSlice(h.value)) etag_out = try gpa.dupe(u8, h.value);
            break;
        }
    }

    if (status == 304) {
        return .{ .status = status, .body = try gpa.alloc(u8, 0), .etag = etag_out, .not_modified = true };
    }

    var transfer_buf: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const body = reader.allocRemaining(gpa, .limited(16 * 1024 * 1024)) catch |e| switch (e) {
        error.ReadFailed => return error.HttpBodyReadFailed,
        else => |err| return err,
    };
    errdefer gpa.free(body);
    try expectWholeBody(&response);
    return .{ .status = status, .body = body, .etag = etag_out, .not_modified = false };
}

// ===========================================================================
// Tests against a local raw-HTTP server double (no gzip; identity body).
// ===========================================================================

const testing = std.testing;
const net = std.Io.net;

const EtagServer = struct {
    io: Io,
    server: net.Server,
    etag: []const u8 = "\"v1\"",

    fn bind(io: Io) !EtagServer {
        return bindTo(io, try net.IpAddress.parseIp4("127.0.0.1", 0));
    }
    fn bindTo(io: Io, address: net.IpAddress) !EtagServer {
        var ip = address;
        return .{ .io = io, .server = try ip.listen(io, .{ .reuse_address = true }) };
    }
    fn port(self: *const EtagServer) u16 {
        return self.server.socket.address.getPort();
    }
    fn deinit(self: *EtagServer) void {
        self.server.deinit(self.io);
    }

    /// Serve one request: 304 when the request carries `If-None-Match: "v1"`,
    /// otherwise 200 with an ETag and a small body.
    fn serveOne(self: *EtagServer) void {
        const stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var rbuf: [4096]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        // Read request headers up to the blank line.
        const head = r.interface.takeDelimiterInclusive('\n') catch return;
        _ = head;
        var has_inm = false;
        while (true) {
            const line = r.interface.takeDelimiterInclusive('\n') catch break;
            if (line.len <= 2) break; // blank line terminates headers
            if (line.len >= 13 and std.ascii.eqlIgnoreCase(line[0..13], "if-none-match") and
                std.mem.find(u8, line, "\"v1\"") != null) has_inm = true;
        }
        var wbuf: [512]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        if (has_inm) {
            w.interface.print("HTTP/1.1 304 Not Modified\r\nETag: {s}\r\nContent-Length: 0\r\n\r\n", .{self.etag}) catch return;
        } else {
            w.interface.print("HTTP/1.1 200 OK\r\nETag: {s}\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello", .{self.etag}) catch return;
        }
        w.interface.flush() catch return;
    }
};

test "getConditional: 200 returns body + ETag; conditional re-fetch returns 304" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var srv = try EtagServer.bind(io);
    defer srv.deinit();
    const p = srv.port();
    const url = try testing.allocator.print("http://127.0.0.1:{d}/feed", .{p});
    defer testing.allocator.free(url);

    // First fetch: no validator → 200 with body + ETag.
    var f1 = try io.concurrent(EtagServer.serveOne, .{&srv});
    defer f1.cancel(io);
    var r1 = try getConditional(testing.allocator, io, url, null);
    f1.await(io);
    defer r1.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 200), r1.status);
    try testing.expectEqualStrings("hello", r1.body);
    try testing.expect(r1.etag != null);
    try testing.expectEqualStrings("\"v1\"", r1.etag.?);

    // Second fetch with the ETag → 304 Not Modified, empty body.
    var f2 = try io.concurrent(EtagServer.serveOne, .{&srv});
    defer f2.cancel(io);
    var r2 = try getConditional(testing.allocator, io, url, r1.etag.?);
    f2.await(io);
    defer r2.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 304), r2.status);
    try testing.expect(r2.not_modified);
    try testing.expectEqual(@as(usize, 0), r2.body.len);
}

test "getConditional omits opaque ETag bytes that cannot be stored as JSON text" {
    const Task = struct {
        fn run(alloc: std.mem.Allocator, aio: Io, url: []const u8, done: *Io.Event) !Result {
            defer done.set(aio);
            return getConditional(alloc, aio, url, null);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var server = try EtagServer.bind(aio);
    defer server.deinit();
    server.etag = "\"\xff\"";
    var serving = try aio.concurrent(EtagServer.serveOne, .{&server});
    defer serving.cancel(aio);
    var url_buf: [96]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{server.port()});
    var done: Io.Event = .unset;
    var fetching = try aio.concurrent(Task.run, .{ arena.allocator(), aio, url, &done });
    defer _ = fetching.cancel(aio) catch {};
    try done.waitTimeout(aio, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    const result = try fetching.await(aio);
    try testing.expect(result.etag == null);
    try testing.expectEqualStrings("hello", result.body);
}

test "getConditional asks for identity and rejects a gzip body" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var srv = try EtagServer.bind(io);
    defer srv.deinit();
    const Gzip = struct {
        fn serve(s: *EtagServer, accept: *[64]u8, accept_len: *usize) void {
            const stream = s.server.accept(s.io) catch return;
            defer stream.close(s.io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(s.io, &rbuf);
            while (true) {
                const line = r.interface.takeDelimiterInclusive('\n') catch return;
                if (line.len <= 2) break;
                if (std.ascii.startsWithIgnoreCase(line, "accept-encoding:")) {
                    const value = std.mem.trim(u8, line["accept-encoding:".len..], " \r\n");
                    @memcpy(accept[0..value.len], value);
                    accept_len.* = value.len;
                }
            }
            var wbuf: [256]u8 = undefined;
            var w = stream.writer(s.io, &wbuf);
            // gzip of "hello".
            const body = [_]u8{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x07, 0, 0x86, 0xa6, 0x10, 0x36, 5, 0, 0, 0 };
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
            w.interface.writeAll(&body) catch return;
            w.interface.flush() catch return;
        }
    };
    var accept: [64]u8 = undefined;
    var accept_len: usize = 0;
    var server_task = try io.concurrent(Gzip.serve, .{ &srv, &accept, &accept_len });
    defer server_task.cancel(io);
    const url = try testing.allocator.print("http://127.0.0.1:{d}/feed", .{srv.port()});
    defer testing.allocator.free(url);
    try testing.expectError(error.HttpContentEncodingUnsupported, getConditional(testing.allocator, io, url, null));
    server_task.await(io);
    try testing.expectEqualStrings("identity", accept[0..accept_len]);
}

test "fuzz getConditional validates unsupported URLs without network access" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            // An unsupported scheme exercises parsing without DNS or sockets.
            const prefix = "unsupported://127.0.0.1/";
            var buf: [prefix.len + 48]u8 = undefined;
            @memcpy(buf[0..prefix.len], prefix);
            smith.bytesWithHash(buf[prefix.len..], 0);
            // Bad/unreachable URLs must return an error, never crash.
            var result = getConditional(testing.allocator, testing.io, &buf, null) catch return;
            defer result.deinit(testing.allocator);
        }
    }.run, .{});
}

test "requestToWriter streams a bounded response through the native request API" {
    const Task = struct {
        fn run(client: *http.Client, url: []const u8, writer: *Io.Writer, done: *Io.Event) !http.Status {
            defer done.set(client.io);
            return requestToWriter(client, .GET, url, null, &.{}, writer);
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var server = try EtagServer.bind(aio);
    defer server.deinit();
    var serving = try aio.concurrent(EtagServer.serveOne, .{&server});
    defer serving.cancel(aio);
    var url_buf: [96]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{server.port()});
    var buffer: [16]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    var client: http.Client = .{ .allocator = std.heap.smp_allocator, .io = aio };
    defer client.deinit();
    var done: Io.Event = .unset;
    var fetching = try aio.concurrent(Task.run, .{ &client, url, &writer, &done });
    defer _ = fetching.cancel(aio) catch {};
    try done.waitTimeout(aio, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqual(http.Status.ok, try fetching.await(aio));
    try testing.expectEqualStrings("hello", writer.buffered());
}

test "requestToWriter reaches an IPv6 literal host" {
    const Task = struct {
        fn run(client: *http.Client, url: []const u8, writer: *Io.Writer, done: *Io.Event) !http.Status {
            defer done.set(client.io);
            return requestToWriter(client, .GET, url, null, &.{}, writer);
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var server = EtagServer.bindTo(aio, try net.IpAddress.parseIp6("::1", 0)) catch |err| switch (err) {
        // A host without IPv6.
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    defer server.deinit();
    var serving = try aio.concurrent(EtagServer.serveOne, .{&server});
    defer serving.cancel(aio);
    var url_buf: [96]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://[::1]:{d}/?action=snapshot", .{server.port()});
    var buffer: [16]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    var client: http.Client = .{ .allocator = std.heap.smp_allocator, .io = aio };
    defer client.deinit();
    var done: Io.Event = .unset;
    var fetching = try aio.concurrent(Task.run, .{ &client, url, &writer, &done });
    defer _ = fetching.cancel(aio) catch {};
    try done.waitTimeout(aio, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqual(http.Status.ok, try fetching.await(aio));
    try testing.expectEqualStrings("hello", writer.buffered());
}

test "openRequest checks the certificate of an IPv6 literal host" {
    const aio = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    const cert = try Io.Dir.path.join(alloc, &.{ dir, "cert.pem" });
    const key = try Io.Dir.path.join(alloc, &.{ dir, "key.pem" });
    const gen = std.process.run(alloc, aio, .{ .argv = &.{ "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=printer", "-addext", "subjectAltName=IP:::1" } }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try testing.expect(gen.term == .exited and gen.term.exited == 0);
    var server = try EtagServer.bind(aio);
    defer server.deinit();
    var reserve = (try net.IpAddress.parseIp6("::1", 0)).listen(aio, .{}) catch |err| switch (err) {
        // A host without IPv6.
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    const port = reserve.socket.address.getPort();
    reserve.deinit(aio);
    const listen = try alloc.print("OPENSSL-LISTEN:{d},pf=ip6,bind=[::1],cert={s},key={s},verify=0,reuseaddr,fork", .{ port, cert, key });
    const forward = try alloc.print("TCP:127.0.0.1:{d}", .{server.port()});
    var proxy = std.process.spawn(aio, .{ .argv = &.{ "socat", listen, forward }, .stdout = .ignore, .stderr = .ignore }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer proxy.kill(aio);
    var serving = try aio.concurrent(EtagServer.serveOne, .{&server});
    defer serving.cancel(aio);

    const uri = try std.Uri.parse(try alloc.print("https://[::1]:{d}/", .{port}));
    var client: http.Client = .{ .allocator = testing.allocator, .io = aio };
    defer client.deinit();
    client.now = Io.Clock.real.now(aio);
    // Nothing trusts the certificate yet. Until socat listens, the connection is refused.
    for (0..100) |_| {
        if (openRequest(&client, .GET, uri, .{})) |_| return error.TestUnexpectedResult else |err| switch (err) {
            error.ConnectionRefused => {},
            else => {
                try testing.expectEqual(error.TlsInitializationFailed, err);
                break;
            },
        }
        try aio.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    try client.ca_bundle.addCertsFromFilePathAbsolute(testing.allocator, aio, client.now.?, cert);
    var req = try openRequest(&client, .GET, uri, .{});
    defer req.deinit();
    try req.sendBodiless();
    const response = try req.receiveHead(&.{});
    try testing.expectEqual(http.Status.ok, response.head.status);
}

test "loadCertificates keeps certificates that are already loaded" {
    var client: http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    client.now = .fromNanoseconds(1);
    try loadCertificates(&client);
    try testing.expectEqual(1, client.now.?.nanoseconds);
    try testing.expectEqual(0, client.ca_bundle.bytes.items.len);
}

test "fuzz openRequest refuses bracketed hosts that are not IPv6 addresses" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            // No generated letter is a hex digit, so no address can result.
            var host = "[xxxxxxxx]".*;
            for (host[1 .. host.len - 1]) |*ch| ch.* = 'g' + smith.value(u8) % 20;
            var client: http.Client = .{ .allocator = testing.allocator, .io = testing.io };
            defer client.deinit();
            const uri: std.Uri = .{ .scheme = if (smith.value(bool)) "https" else "http", .host = .{ .raw = &host } };
            try testing.expectError(error.InvalidHostName, openRequest(&client, .GET, uri, .{}));
        }
    }.run, .{});
}

test "requestToWriter sends caller headers and does not follow redirects with them" {
    const Task = struct {
        fn run(client: *http.Client, url: []const u8, writer: *Io.Writer, done: *Io.Event) !http.Status {
            defer done.set(client.io);
            const hdrs = [_]http.Header{.{ .name = "Authorization", .value = "Bearer test-token" }};
            return requestToWriter(client, .GET, url, null, &hdrs, writer);
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    const Srv = struct {
        fn serve(server: *net.Server, io: Io, seen: *std.atomic.Value(bool)) void {
            const stream = server.accept(io) catch return;
            defer stream.close(io);
            var rbuf: [4096]u8 = undefined;
            var r = stream.reader(io, &rbuf);
            while (true) {
                const line = r.interface.takeDelimiterInclusive('\n') catch break;
                if (line.len <= 2) break;
                if (std.mem.find(u8, line, "Bearer test-token") != null) seen.store(true, .release);
            }
            var wbuf: [256]u8 = undefined;
            var w = stream.writer(io, &wbuf);
            w.interface.print("HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/evil\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{}) catch return;
            w.interface.flush() catch return;
        }
    };
    var srv = try EtagServer.bind(aio);
    defer srv.deinit();
    var seen: std.atomic.Value(bool) = .init(false);
    var serving = try aio.concurrent(Srv.serve, .{ &srv.server, aio, &seen });
    defer serving.cancel(aio);
    var url_buf: [96]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{srv.port()});
    var buffer: [16]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    var client: http.Client = .{ .allocator = std.heap.smp_allocator, .io = aio };
    defer client.deinit();
    var done: Io.Event = .unset;
    var fetching = try aio.concurrent(Task.run, .{ &client, url, &writer, &done });
    defer _ = fetching.cancel(aio) catch {};
    try done.waitTimeout(aio, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    serving.await(aio);
    try testing.expect(seen.load(.acquire));
    try testing.expectEqual(http.Status.found, try fetching.await(aio));
}

test "fuzz RateLimit capture: remote headers never crash and fields match trimmed decimal parse" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const names = [_][]const u8{ "x-ratelimit-limit", "X-RateLimit-Remaining", "x-ratelimit-reset", "etag" };
            const name = names[smith.valueWithHash(u8, 0) % names.len];
            var val_buf: [48]u8 = undefined;
            const vlen = smith.valueRangeAtMostWithHash(u16, 0, val_buf.len, 1);
            smith.bytesWithHash(val_buf[0..vlen], 2);
            const value = val_buf[0..vlen];
            var raw: [128]u8 = undefined;
            const head_bytes = std.fmt.bufPrint(&raw, "HTTP/1.1 200 OK\r\n{s}: {s}\r\n\r\n", .{ name, value }) catch return;
            const head = http.Client.Response.Head.parse(head_bytes) catch return;
            var rate: RateLimit = .{};
            rate.capture(&head);
            // Pair invariant: a captured field must equal the decimal
            // parse of the trimmed header value that supplied it;
            // non-target names and unparseable values stay null.
            const trimmed = std.mem.trim(u8, value, " \t");
            const expected = std.fmt.parseInt(i64, trimmed, 10) catch null;
            if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-limit")) {
                try testing.expectEqual(expected, rate.limit);
            } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-remaining")) {
                try testing.expectEqual(expected, rate.remaining);
            } else if (std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset")) {
                try testing.expectEqual(expected, rate.reset);
            } else {
                try testing.expect(rate.limit == null and rate.remaining == null and rate.reset == null);
            }
        }
    }.run, .{});
}

test "fuzz requestToWriter validates unsupported URLs without network access" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const prefix = "unsupported://127.0.0.1/";
            var url: [prefix.len + 32]u8 = undefined;
            @memcpy(url[0..prefix.len], prefix);
            smith.bytesWithHash(url[prefix.len..], 0);
            var client: http.Client = .{ .allocator = testing.allocator, .io = testing.io };
            defer client.deinit();
            var body: [64]u8 = undefined;
            var writer = Io.Writer.fixed(&body);
            _ = requestToWriter(&client, .GET, &url, null, &.{}, &writer) catch return;
        }
    }.run, .{});
}

// Structure-aware response fuzz: a local evil server replies with Smith-built
// status line, ETag and body. Existing fuzz here covers only unsupported URLs
// and RateLimit header parsing, never the response path of `getConditional`
// (status handling, ETag UTF-8 capture, 16 MiB body cap). Invariants: on
// success the body never exceeds the cap, a captured ETag is valid UTF-8,
// and a 304 reports `not_modified` with an empty body.
test "fuzz getConditional response: malformed remote replies stay bounded" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = testing.io;
            var seed: [48]u8 = undefined;
            smith.bytesWithHash(&seed, 0);
            const statuses = [_]u16{ 200, 204, 301, 304, 404, 500 };
            const status = statuses[seed[0] % statuses.len];
            var etag_raw: [16]u8 = undefined;
            smith.bytesWithHash(&etag_raw, 1);
            const etag_len = @as(usize, seed[1]) % (etag_raw.len + 1);
            const etag = etag_raw[0..etag_len];
            const body_len = @as(usize, seed[2]) % 65;
            var body_raw: [64]u8 = undefined;
            smith.bytesWithHash(&body_raw, 2);
            const body = body_raw[0..body_len];
            const Evil = struct {
                status: u16,
                etag: []const u8,
                body: []const u8,
                fn serve(server: *net.Server, aio: Io, code: u16, tag: []const u8, payload: []const u8) void {
                    const stream = server.accept(aio) catch return;
                    defer stream.close(aio);
                    var rbuf: [4096]u8 = undefined;
                    var r = stream.reader(aio, &rbuf);
                    while (true) {
                        const line = r.interface.takeDelimiterInclusive('\n') catch break;
                        if (line.len <= 2) break;
                    }
                    var wbuf: [512]u8 = undefined;
                    var w = stream.writer(aio, &wbuf);
                    w.interface.print("HTTP/1.1 {d} X\r\nETag: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, tag, payload.len }) catch return;
                    w.interface.writeAll(payload) catch return;
                    w.interface.flush() catch return;
                }
            };
            var srv = try EtagServer.bind(io);
            defer srv.deinit();
            var serving = try io.concurrent(Evil.serve, .{ &srv.server, io, status, etag, body });
            defer serving.cancel(io);
            var url_buf: [96]u8 = undefined;
            const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/feed", .{srv.port()});
            var result = getConditional(testing.allocator, io, url, null) catch |err| switch (err) {
                else => return,
            };
            defer result.deinit(testing.allocator);
            try testing.expect(result.body.len <= 16 * 1024 * 1024);
            if (result.etag) |e| try testing.expect(std.unicode.utf8ValidateSlice(e));
            if (result.not_modified) {
                try testing.expectEqual(@as(u16, 304), result.status);
                try testing.expectEqual(@as(usize, 0), result.body.len);
            }
            serving.await(io);
        }
    }.run, .{});
}

// Counterpart for downloadToFile (update archive fetch): no fuzz test
// reached it, so its max_bytes cap, require_nonempty Empty path and
// HttpStatus handling over a hostile Content-Length/chunked-like reply
// were unverified. Cap is small in the harness so truncation is cheap;
// invariants: success implies written bytes == returned size <= cap and
// (nonempty required => size > 0); a TooLarge reply never reports success.
test "fuzz downloadToFile response: hostile replies stay within the byte cap" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = testing.io;
            var seed: [48]u8 = undefined;
            smith.bytesWithHash(&seed, 0);
            const statuses = [_]u16{ 200, 201, 204, 301, 304, 404, 500 };
            const status = statuses[seed[0] % statuses.len];
            const cap: usize = 64;
            // Declared length may lie: under, at, over the cap, or absent
            // via a mismatched body the server actually sends.
            const declared_choices = [_]usize{ 0, 1, cap, cap + 1, 4096 };
            const declared = declared_choices[seed[1] % declared_choices.len];
            const body_len = @as(usize, seed[2]) % 129;
            var body_raw: [128]u8 = undefined;
            smith.bytesWithHash(&body_raw, 2);
            const body = body_raw[0..body_len];
            const require_nonempty = seed[3] % 2 == 0;
            const Evil = struct {
                fn serve(server: *net.Server, aio: Io, code: u16, declared_len: usize, payload: []const u8) void {
                    const stream = server.accept(aio) catch return;
                    defer stream.close(aio);
                    var rbuf: [4096]u8 = undefined;
                    var r = stream.reader(aio, &rbuf);
                    while (true) {
                        const line = r.interface.takeDelimiterInclusive('\n') catch break;
                        if (line.len <= 2) break;
                    }
                    var wbuf: [512]u8 = undefined;
                    var w = stream.writer(aio, &wbuf);
                    w.interface.print("HTTP/1.1 {d} X\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, declared_len }) catch return;
                    w.interface.writeAll(payload) catch return;
                    w.interface.flush() catch return;
                }
            };
            var srv = try EtagServer.bind(io);
            defer srv.deinit();
            var serving = try io.concurrent(Evil.serve, .{ &srv.server, io, status, declared, body });
            defer serving.cancel(io);
            var url_buf: [96]u8 = undefined;
            const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/dl", .{srv.port()});
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var out_path: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const out_rel = try @import("../testutil/tmp_path.zig").path(&out_path, &tmp, "out.bin");
            var file = try std.Io.Dir.cwd().createFile(io, out_rel, .{});
            defer file.close(io);
            defer std.Io.Dir.cwd().deleteFile(io, out_rel) catch {};
            const size = downloadToFile(io, testing.allocator, url, file, .{ .max_bytes = cap, .require_nonempty = require_nonempty, .sync = seed[4] % 2 == 0, .keep_tls = seed[5] % 2 == 0 }) catch |err| switch (err) {
                error.HttpStatus, error.TooLarge, error.Empty, error.ReadFailed, error.ConnectionResetByPeer, error.HttpContentEncodingUnsupported, error.HttpBodyTruncated, error.HttpRedirectLocationMissing => {
                    serving.await(io);
                    return;
                },
                else => |e| return e,
            };
            defer serving.await(io);
            try testing.expect(size <= cap);
            if (require_nonempty) try testing.expect(size > 0);
            const written = try std.Io.Dir.cwd().readFileAlloc(io, out_rel, testing.allocator, .limited(cap + 1));
            defer testing.allocator.free(written);
            try testing.expectEqual(size, written.len);
        }
    }.run, .{});
}

test "redirectKeepsTls refuses only https to http" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "https://a/", "http://a/", false },
        .{ "https://a/", "https://b/", true },
        .{ "http://a/", "https://a/", true },
        .{ "http://a/", "http://b/", true },
        .{ "https://a/", "HTTP://a/", false },
        .{ "https://a/", "ftp://a/", false },
    }) |case| try testing.expectEqual(case[2], redirectKeepsTls(try .parse(case[0]), try .parse(case[1])));
}

test "fuzz redirectKeepsTls: a chain that starts on https never reaches http" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var hops: [6]u8 = undefined;
            smith.bytesWithHash(&hops, 0);
            const urls = [_][]const u8{ "http://a/", "https://a/", "https://b/x" };
            var at = try std.Uri.parse("https://start/");
            for (hops) |hop| {
                const next = try std.Uri.parse(urls[hop % urls.len]);
                if (!redirectKeepsTls(at, next)) break;
                at = next;
                try testing.expectEqualStrings("https", at.scheme);
            }
        }
    }.run, .{});
}

/// Answers one connection per reply, in order.
const RedirectServer = struct {
    server: *EtagServer,
    replies: []const []const u8,
    served: usize = 0,

    fn serve(self: *RedirectServer) void {
        const io = self.server.io;
        for (self.replies) |reply| {
            const stream = self.server.server.accept(io) catch return;
            defer stream.close(io);
            var rbuf: [2048]u8 = undefined;
            var r = stream.reader(io, &rbuf);
            while (true) {
                const line = r.interface.takeDelimiterInclusive('\n') catch return;
                if (line.len <= 2) break;
            }
            var wbuf: [512]u8 = undefined;
            var w = stream.writer(io, &wbuf);
            w.interface.writeAll(reply) catch return;
            w.interface.flush() catch return;
            self.served += 1;
        }
    }
};

test "receiveHeadKeepingTls follows http hops up to the limit" {
    const hop = "HTTP/1.1 302 Found\r\nLocation: next\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const end = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    const gzip = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    const lost = "HTTP/1.1 302 Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var abs_hop_buf: [256]u8 = undefined;
    const Fetch = struct {
        fn run(io: Io, url: []const u8, file: Io.File, done: *Io.Event) !usize {
            defer done.set(io);
            return downloadToFile(io, std.heap.smp_allocator, url, file, .{ .max_bytes = 16, .sync = false, .keep_tls = true });
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { replies: []const []const u8, result: anyerror!usize, use_abs_first: bool = false }{
        .{ .replies = &.{end}, .result = 5 },
        .{ .replies = &.{ hop, hop, hop, end }, .result = 5 },
        // Absolute hop followed by two relative hops must keep the resolved host intact.
        .{ .replies = &.{ "", hop, hop, end }, .result = 5, .use_abs_first = true },
        .{ .replies = &.{ hop, hop, hop, hop }, .result = error.TooManyHttpRedirects },
        .{ .replies = &.{ hop, gzip }, .result = error.HttpContentEncodingUnsupported },
        .{ .replies = &.{lost}, .result = error.HttpRedirectLocationMissing },
    }) |case| {
        var bound = try EtagServer.bind(io);
        defer bound.deinit();
        var abs_replies: [4][]const u8 = undefined;
        const replies = if (case.use_abs_first) blk: {
            abs_replies[0] = try std.mem.print(&abs_hop_buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/abs/start\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{bound.port()});
            @memcpy(abs_replies[1..case.replies.len], case.replies[1..]);
            break :blk abs_replies[0..case.replies.len];
        } else case.replies;
        var server: RedirectServer = .{ .server = &bound, .replies = replies };
        var serving = try io.concurrent(RedirectServer.serve, .{&server});
        defer serving.cancel(io);
        var url_buf: [96]u8 = undefined;
        const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/dir/file", .{bound.port()});
        const file = try tmp.dir.createFile(io, "out", .{});
        defer file.close(io);
        var done: Io.Event = .unset;
        var fetching = try io.concurrent(Fetch.run, .{ io, url, file, &done });
        defer _ = fetching.cancel(io) catch {};
        try done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try testing.expectEqual(case.result, @as(anyerror!usize, fetching.await(io)));
        serving.await(io);
        try testing.expectEqual(case.replies.len, server.served);
    }
}

test "a body shorter than its Content-Length is an error" {
    const Fetch = struct {
        fn request(io: Io, method: http.Method, url: []const u8) !usize {
            var client: http.Client = .{ .allocator = std.heap.smp_allocator, .io = io };
            defer client.deinit();
            var buf: [16]u8 = undefined;
            var writer: Io.Writer = .fixed(&buf);
            _ = try requestToWriter(&client, method, url, null, &.{}, &writer);
            return writer.end;
        }
        fn stream(io: Io, url: []const u8, _: Io.File) anyerror!usize {
            return request(io, .GET, url);
        }
        /// The length in an answer to HEAD is that of the body GET would get.
        fn head(io: Io, url: []const u8, _: Io.File) anyerror!usize {
            return request(io, .HEAD, url);
        }
        fn conditional(io: Io, url: []const u8, _: Io.File) anyerror!usize {
            var result = try getConditional(testing.allocator, io, url, null);
            defer result.deinit(testing.allocator);
            return result.body.len;
        }
        fn download(io: Io, url: []const u8, file: Io.File) anyerror!usize {
            return downloadToFile(io, std.heap.smp_allocator, url, file, .{ .max_bytes = 16, .sync = false, .keep_tls = false });
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "out", .{});
    defer file.close(io);
    for ([_]struct { []const u8, anyerror!usize }{
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", 5 },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello", error.HttpBodyTruncated },
        .{ "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n", error.HttpBodyTruncated },
        .{ "HTTP/1.1 200 OK\r\n\r\nhello", 5 },
        .{ "HTTP/1.1 204 No Content\r\nContent-Length: 6\r\n\r\n", 0 },
    }) |case| {
        inline for (.{ Fetch.stream, Fetch.conditional, Fetch.download, Fetch.head }) |fetch| {
            var bound = try EtagServer.bind(io);
            defer bound.deinit();
            var server: RedirectServer = .{ .server = &bound, .replies = &.{case[0]} };
            var serving = try io.concurrent(RedirectServer.serve, .{&server});
            defer serving.cancel(io);
            var url_buf: [96]u8 = undefined;
            const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/", .{bound.port()});
            const limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
            const expected: anyerror!usize = if (fetch == Fetch.head) 0 else case[1];
            try testing.expectEqual(expected, @as(anyerror!usize, @import("../util/bounded.zig").run(io, limit, fetch, .{ io, url, file })));
        }
    }
}
