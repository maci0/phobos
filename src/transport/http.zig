//! HTTP transport over `std.http.Server` (driven on top of an `std.Io.net`
//! stream — no hand-rolled HTTP).
//!
//! A single `Registry` + `Dispatcher` back both transports:
//!   * REST: look up the route by (method, path), authenticate, run the
//!     handler under the serialized `Core`, then respond — wrapping the result
//!     as `{"result": <r>}` unless the endpoint sets `wrap_result = false`.
//!   * JSON-RPC: `POST /server/jsonrpc` authenticates like Moonraker's
//!     `RPCHandler` (auth optional for the request, enforced per method) and
//!     returns the JSON-RPC envelope verbatim.
//!   * WebSocket: `/websocket` and `/klippysocket` upgrades pass tornado's
//!     origin check (or `cors_domains`) and authenticate at the upgrade.
//!
//! Unknown route -> 404 with Moonraker's `{"error":{"code","message"}}` shape.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

const Core = @import("../server/core.zig").Core;
const registry = @import("../server/registry.zig");
const jsonrpc = @import("../jsonrpc.zig");
const jv = @import("../json/value.zig");
const connections = @import("../server/connections.zig");
const ws = @import("ws.zig");
const authz = @import("../components/authorization.zig");
const file_manager = @import("../components/file_manager.zig");
const klippy_connection = @import("../components/klippy_connection.zig");
const DeadlineWriter = @import("../util/deadline_writer.zig").DeadlineWriter;
const ExtensionsCtx = @import("../components/extensions.zig").ExtensionsCtx;
const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
const clock = @import("../util/clock.zig");
const decodeUriPart = @import("../util/uri_decode.zig").decodeUriPart;

const Registry = registry.Registry;
const RequestType = registry.RequestType;
const TransportType = registry.TransportType;
const Route = registry.Route;

/// The JSON-RPC bridge path. POSTs here are dispatched as JSON-RPC.
pub const jsonrpc_path = "/server/jsonrpc";

/// Moonraker `[server] max_websocket_connections` default.
pub const default_max_websocket_connections = 50;

/// Default absolute deadline for receiving one HTTP head (request line +
/// headers). Tornado's idle default is 3600 s, but that lets a slow-loris
/// client pin one of the bounded connection slots for an hour per byte-trickle;
/// 60 s is the conventional head deadline (nginx `client_header_timeout`
/// default) and far above any real client's head time. Operators may raise it
/// via `[server] http_header_timeout` (seconds, 1..3600; a present-but-
/// out-of-range value fails startup — see `App.setParsedConfig`).
pub const default_http_header_timeout: Io.Duration = .fromSeconds(60);

/// Default idle timeout for one HTTP request body read: each underlying
/// socket read gets this long, so a steadily progressing upload is not
/// capped total-time but a peer that stops sending cannot hold the
/// connection forever (the head deadline is lifted once headers parse).
/// nginx client_body_timeout semantics. Operators may raise it via
/// [server] http_body_timeout (seconds, 1..3600; out-of-range fails
/// startup - see App.setParsedConfig).
pub const default_http_body_timeout: Io.Duration = .fromSeconds(60);

fn routeHasTransport(route: *const Route, kind: TransportType) bool {
    for (route.transports) |t| if (t == kind) return true;
    return false;
}

/// Run the auth chain (JWT → oneshot → API key → trusted client) for `creds`.
/// Without an authorization component (bare-Server tests) every request is
/// anonymous and allowed.
fn authenticate(srv: *Server, transport: TransportType, creds: HttpCreds, alloc: std.mem.Allocator, auth_required: bool) authz.AuthOutcome {
    resolvePeers(srv, creds);
    return authenticateCached(srv, transport, creds, alloc, auth_required);
}

fn resolvePeers(srv: *Server, creds: HttpCreds) void {
    const ctx = srv.auth orelse return;
    ctx.resolvePeer(creds.proxy_ip);
    ctx.resolvePeer(creds.remote_ip);
}

fn authenticateCached(srv: *Server, transport: TransportType, creds: HttpCreds, alloc: std.mem.Allocator, auth_required: bool) authz.AuthOutcome {
    const auth_ctx = srv.auth orelse return .{ .anonymous = {} };
    return authz.authenticateRequest(auth_ctx, alloc, transport, .{
        .jwt = creds.jwt,
        .oneshot = creds.oneshot,
        .api_key = creds.api_key,
        .remote_ip = creds.remote_ip,
        .proxy_ip = creds.proxy_ip,
    }, auth_required);
}

/// A built HTTP response: status + JSON body. The body is owned by the caller's
/// allocator (typically a per-request arena).
pub const Response = struct {
    status: std.http.Status,
    body: []const u8,
    /// `Allow` header value for a 405 response (RFC 9110 §15.5.6). Null on every
    /// other response; the transport appends it from here so the header is
    /// derived once, in `handleParsed`, where the route is known.
    allow: ?[]const u8 = null,
    /// `Retry-After` header value (seconds) for a 429, arena-owned like
    /// `allow`. Null on every other response.
    retry_after: ?[]const u8 = null,
    /// When set, the transport streams this file from disk in fixed-size chunks
    /// instead of sending `body` — so large gcode downloads use constant memory
    /// rather than buffering the whole file in the request arena. `body` is
    /// ignored when this is non-null.
    file_request: ?file_manager.Resolved = null,
    /// Authenticated username for the access log; null for anonymous or
    /// unrouted requests.
    user: ?[]const u8 = null,
};

/// Context bundling the shared state a connection needs.
pub const Server = struct {
    io: Io,
    core: *Core,
    reg: *Registry,
    dispatcher: *jsonrpc.Dispatcher,
    /// Active WebSocket connection registry. Optional so non-WS callers/tests
    /// can construct a Server without it; when null, upgrade requests are
    /// rejected (400) instead of handed off.
    conns: ?*connections.Connections = null,
    /// Authorization component. When set, requests are authenticated via the
    /// JWT → oneshot → API key → trusted chain and the resolved user is
    /// injected into access.* params. When null, every request is allowed.
    auth: ?*authz.AuthCtx = null,
    /// File manager context backing upload/download + the
    /// GET/DELETE /server/files/<root>/<path> routes. Optional so tests can
    /// build a Server without it.
    file_ctx: ?*file_manager.FileCtx = null,
    /// Absolute datadir; used only for diagnostics around the file routes.
    datadir: ?[]const u8 = null,
    /// Klippy Unix-socket bridge context. When set, /klippysocket WebSocket
    /// connections relay frames to/from the live Klippy process.
    klippy_ctx: ?*klippy_connection.KlippyCtx = null,
    extensions_ctx: ?*ExtensionsCtx = null,
    /// Allowed CORS origin patterns from `[authorization] cors_domains`; see
    /// `corsOriginAllowed`. Empty = no CORS.
    cors_domains: []const []const u8 = &.{},
    /// Moonraker `[server] use_xheaders`, default true. When set, `X-Real-Ip`
    /// and `X-Forwarded-For` replace the socket peer for trusted-client checks
    /// and the socket peer must itself be trusted.
    use_xheaders: bool = true,
    /// Upgrades are refused once this many WebSocket sessions are open.
    max_websocket_connections: usize = default_max_websocket_connections,
    /// One absolute deadline for each HTTP head, including partial headers.
    http_header_timeout: Io.Duration = default_http_header_timeout,
    /// Idle timeout applied to each socket read of a request body
    /// (buffered bodies and streaming uploads alike).
    http_body_timeout: Io.Duration = default_http_body_timeout,
};

/// Credentials and client headers carried by an HTTP request. All slices
/// live in the request arena.
pub const HttpCreds = struct {
    jwt: ?[]const u8 = null,
    oneshot: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    remote_ip: ?[]const u8 = null,
    /// Socket peer when `use_xheaders` rewrote `remote_ip`. Null otherwise.
    proxy_ip: ?[]const u8 = null,
    x_real_ip: ?[]const u8 = null,
    x_forwarded_for: ?[]const u8 = null,
    /// `Origin` header, else `Sec-WebSocket-Origin`.
    origin: ?[]const u8 = null,
    /// `Idempotency-Key` header. Empty value is treated as absent.
    idempotency_key: ?[]const u8 = null,
    host: ?[]const u8 = null,
    /// `Content-Type` header.
    content_type: ?[]const u8 = null,
    /// `Range`, `If-Range` and `If-Modified-Since`, used by file downloads.
    range: ?[]const u8 = null,
    if_range: ?[]const u8 = null,
    if_modified_since: ?[]const u8 = null,
};

/// Shared dispatch trampoline (see jsonrpc.callHandlerTramp) — one definition
/// for both transports.
const callHandler = jsonrpc.callHandlerTramp;

/// Strip an optional query string and fragment from an HTTP target, returning
/// just the path component used for route matching.
pub fn pathOf(target: []const u8) []const u8 {
    const q = std.mem.findScalar(u8, target, '?') orelse target.len;
    const h = std.mem.findScalar(u8, target, '#') orelse target.len;
    return target[0..@min(q, h)];
}

/// Parse a target's query string ("...?a=1&b=two") into a JSON object with
/// string values. Returns `.null` when there is no query string. Keys/values
/// use request-arena storage when decoding is needed, otherwise borrow `target`.
/// Form query strings decode '+' as a space; URL paths keep literal '+'.
pub fn queryParams(alloc: std.mem.Allocator, target: []const u8) !std.json.Value {
    const q_idx = std.mem.findScalar(u8, target, '?') orelse return .null;
    var query = target[q_idx + 1 ..];
    // Drop a trailing fragment if present.
    if (std.mem.findScalar(u8, query, '#')) |h| query = query[0..h];
    if (query.len == 0) return .null;

    var obj: std.json.ObjectMap = .empty;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=');
        const key = if (eq) |e| pair[0..e] else pair;
        const value = if (eq) |e| pair[e + 1 ..] else "";
        if (key.len == 0) continue;
        try obj.put(alloc, try decodeUriPart(alloc, key, true), .{ .string = try decodeUriPart(alloc, value, true) });
    }
    if (obj.count() == 0) return .null;
    return .{ .object = obj };
}

/// Arguments the transport consumes; Moonraker never passes them to a handler.
const excluded_args = [_][]const u8{ "_", "token", "access_token", "connection_id" };

/// Put the query arguments of `target` into `args`. With `typed`, a
/// `name:int`, `:float`, `:bool` or `:json` suffix converts the value, which
/// stays a string when it does not convert (Moonraker `_convert_type`).
fn addQueryArgs(alloc: std.mem.Allocator, args: *std.json.ObjectMap, target: []const u8, typed: bool) !void {
    const query = try queryParams(alloc, target);
    if (query != .object) return;
    var it = query.object.iterator();
    next: while (it.next()) |arg| {
        const key = arg.key_ptr.*;
        for (excluded_args) |name| if (std.mem.eql(u8, key, name)) continue :next;
        const hint = if (typed) std.mem.findScalarLast(u8, key, ':') else null;
        const value = if (hint) |i| try convertArg(alloc, arg.value_ptr.string, key[i + 1 ..]) else arg.value_ptr.*;
        try args.put(alloc, key[0 .. hint orelse key.len], value);
    }
}

fn convertArg(alloc: std.mem.Allocator, text: []const u8, hint: []const u8) error{OutOfMemory}!std.json.Value {
    const number = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, hint, "int")) {
        if (std.fmt.parseInt(i64, number, 10)) |v| return .{ .integer = v } else |_| {}
    } else if (std.mem.eql(u8, hint, "float")) {
        const v = std.fmt.parseFloat(f64, number) catch std.math.nan(f64);
        if (std.math.isFinite(v)) return .{ .float = v };
    } else if (std.mem.eql(u8, hint, "bool")) {
        return .{ .bool = std.ascii.eqlIgnoreCase(text, "true") };
    } else if (std.mem.eql(u8, hint, "json")) {
        const v = std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .string = text },
        };
        if (!jv.exceedsDepth(v, jv.max_value_depth)) return v;
    }
    return .{ .string = text };
}

/// Build a Moonraker-shaped error body `{"error":{"code":<code>,"message":<m>}}`.
fn errorBody(alloc: std.mem.Allocator, code: i64, message: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, .{ .@"error" = .{ .code = code, .message = message } }, .{});
}

/// An error response whose body code is the HTTP status.
fn errorResponse(alloc: std.mem.Allocator, status: std.http.Status, message: []const u8) !Response {
    return .{ .status = status, .body = try errorBody(alloc, @backingInt(status), message) };
}

/// True if `path` matches any route (exact or pattern) on an HTTP transport.
/// Used to answer 405 (not 404) when the path exists but not for this verb.
fn hasRouteForPath(srv: *Server, path: []const u8) bool {
    return allowedMethodsForPath(srv, path).len > 0;
}

/// Verbs served for a path as a value (never a slice of a local: callers dupe
/// out of their own copy). `len == 0` means no HTTP route serves the path.
const AllowList = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const AllowList) []const u8 {
        return self.buf[0..self.len];
    }
};

fn verbName(v: RequestType) []const u8 {
    return switch (v) {
        .GET => "GET",
        .POST => "POST",
        .DELETE => "DELETE",
    };
}

/// Verbs the path actually serves over HTTP, in GET/POST/DELETE order, as a
/// ready-made `Allow` value. HTTP-transport only: a WebSocket-only route must
/// not advertise methods the client cannot use (it 404s over HTTP). File-serve
/// paths (GET/DELETE download/delete) fold in as a literal route, since they
/// are matched by prefix and never enter the registry. OPTIONS is appended
/// because the transport answers preflight on every path.
fn allowedMethodsForPath(srv: *Server, path: []const u8) AllowList {
    var out: AllowList = .{};
    var len: usize = 0;
    for ([_]RequestType{ .GET, .POST, .DELETE }) |v| {
        const served = blk: {
            if (srv.reg.lookup(v, path)) |r| if (routeHasTransport(r, .HTTP)) break :blk true;
            if (srv.reg.lookupPattern(v, path)) |m| if (routeHasTransport(m.route, .HTTP)) break :blk true;
            // File-serve prefix: GET (download) / DELETE only, never POST.
            if (srv.file_ctx != null and isFileServePath(path) and v != .POST) break :blk true;
            break :blk false;
        };
        if (!served) continue;
        if (len > 0) {
            out.buf[len] = ',';
            len += 1;
            out.buf[len] = ' ';
            len += 1;
        }
        const name = verbName(v);
        @memcpy(out.buf[len .. len + name.len], name);
        len += name.len;
    }
    if (len == 0) return .{};
    const sep = ", OPTIONS";
    @memcpy(out.buf[len .. len + sep.len], sep);
    len += sep.len;
    out.len = len;
    return out;
}

/// A 405 with the mandatory `Allow` header (RFC 9110 §15.5.6). Body keeps the
/// existing `{"error":{"code":405,...}}` envelope; `Allow` rides on
/// `Response.allow` and the transport emits it.
fn methodNotAllowedResponse(srv: *Server, path: []const u8, alloc: std.mem.Allocator) !Response {
    var resp = try errorResponse(alloc, .method_not_allowed, "Method Not Allowed");
    const allow = allowedMethodsForPath(srv, path);
    if (allow.len > 0) resp.allow = try alloc.dupe(u8, allow.slice());
    return resp;
}

/// Wrap a handler result as `{"result": <r>}`.
fn wrapResult(alloc: std.mem.Allocator, result: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, .{ .result = jv.StringifyValue{ .value = result } }, .{});
}

/// Handle GET /server/redirect. Mirrors Moonraker's RedirectHandler under the
/// default configuration (no CORS domains): the URL is taken from `?url=` or a
/// JSON body `{"url": ...}`, and — because no origin can pass the CORS check —
/// the request is always rejected with a 400 error envelope. The two distinct
/// messages ("No url argument provided" vs "Unauthorized URL redirect: <url>")
/// match Moonraker exactly so clients see identical behavior.
pub fn handleRedirect(target: []const u8, body: []const u8, alloc: std.mem.Allocator) !Response {
    // Resolve the url: query string takes precedence, then JSON body.
    var url: ?[]const u8 = null;
    const qp = queryParams(alloc, target) catch |err| return fileErrResponse(alloc, err);
    if (qp == .object) {
        if (qp.object.get("url")) |v| switch (v) {
            .string => |s| url = s,
            else => {},
        };
    }
    if (url == null and body.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, alloc, body, .{})) |p| {
            if (p.value == .object) {
                if (p.value.object.get("url")) |v| switch (v) {
                    .string => |s| url = try alloc.dupe(u8, s),
                    else => {},
                };
            }
        } else |_| {}
    }

    if (url) |u| return errorResponse(alloc, .bad_request, try alloc.print("Unauthorized URL redirect: {s}", .{u}));
    return errorResponse(alloc, .bad_request, "No url argument provided");
}

/// POST /server/jsonrpc, Moonraker's `RPCHandler`: the request authenticates
/// with auth optional; without a user, `auth_required` methods answer -32602
/// "Unauthorized". An invalid JWT or API key is a 401 for the whole request.
fn handleJsonRpc(srv: *Server, transport: TransportType, body: []const u8, creds: HttpCreds, alloc: std.mem.Allocator) !Response {
    var caller: jsonrpc.Caller = .{ .transport = transport, .remote_ip = creds.remote_ip, .idempotency_key = creds.idempotency_key, .trusted = srv.auth == null };
    if (srv.auth != null and transport != .INTERNAL) switch (authenticate(srv, transport, creds, alloc, false)) {
        .user => |u| caller.user = u,
        .anonymous => caller.need_auth = true,
        .unauthorized => return errorResponse(alloc, .unauthorized, "Unauthorized"),
    };
    const bytes = if (std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{})) |root|
        try srv.dispatcher.handleParsedRoot(caller, root, alloc)
    else |_|
        try jv.errorResponse(alloc, .null, -32700, "Parse error");
    // Nothing to send (e.g. an id-less request): keep the body valid JSON.
    return .{ .status = .ok, .body = if (bytes.len == 0) "{}" else bytes };
}

/// Core request handling, independent of sockets, so it can be unit- and
/// fuzz-tested directly. Produces the response body + status for a parsed
/// request. `creds` are the credentials extracted by the socket layer;
/// `alloc` should be a per-request arena.
pub fn handleParsed(
    srv: *Server,
    transport: TransportType,
    method: ?RequestType,
    target: []const u8,
    body: []const u8,
    creds: HttpCreds,
    alloc: std.mem.Allocator,
) !Response {
    const path = pathOf(target);

    if (method == .POST and std.mem.eql(u8, path, jsonrpc_path)) return handleJsonRpc(srv, transport, body, creds, alloc);

    // CORS redirect: GET /server/redirect (a Tornado router route, not a
    // register_endpoint). With no CORS check wired every candidate URL is
    // rejected (see handleRedirect).
    if (method == .GET and std.mem.eql(u8, path, "/server/redirect")) {
        return handleRedirect(target, body, alloc);
    }

    // File manager download / delete: /server/files/<root>/<path...>. Matched by
    // prefix so the dynamic tail is captured. Skips the named sub-routes
    // (list, roots, directory, ...) which the registry already owns. Moonraker
    // serves these through AuthorizedFileHandler (auth required).
    if ((method == .GET or method == .DELETE) and isFileServePath(path)) {
        if (srv.file_ctx) |fctx| {
            if (authenticate(srv, transport, creds, alloc, true) == .unauthorized) {
                return errorResponse(alloc, .unauthorized, "Unauthorized");
            }
            return handleFileServe(srv, fctx, method.?, path, alloc);
        }
    }

    // Unsupported HTTP verb (PUT/PATCH/HEAD/...): 405 when the path is a known
    // HTTP route, else 404. serveConnInner maps HEAD to GET
    // for file downloads only, as Moonraker does.
    const verb = method orelse {
        if (hasRouteForPath(srv, path)) return methodNotAllowedResponse(srv, path, alloc);
        // File-serve paths accept GET/DELETE only (folded into the Allow set).
        if (isFileServePath(path) and srv.file_ctx != null) return methodNotAllowedResponse(srv, path, alloc);
        return errorResponse(alloc, .not_found, "Not Found");
    };

    // A regex route such as `/api/files/moonraker/(?P<relative_path>.+)`
    // passes its captured tail as a param.
    const pattern = if (srv.reg.lookup(verb, path) == null) srv.reg.lookupPattern(verb, path) else null;
    const route = srv.reg.lookup(verb, path) orelse if (pattern) |m| m.route else {
        // Distinguish wrong-verb (405, exact or pattern route) from a
        // genuinely-unknown path (404).
        if (hasRouteForPath(srv, path)) return methodNotAllowedResponse(srv, path, alloc);
        return errorResponse(alloc, .not_found, "Not Found");
    };

    // Websocket-only routes (server.websocket.id, server.connection.identify)
    // are still registered so the API surface lists them. HTTP must 404, the
    // same as Moonraker. The handler would otherwise answer 500.
    if (!routeHasTransport(route, .HTTP)) return errorResponse(alloc, .not_found, "Not Found");

    var caller: jsonrpc.Caller = .{ .transport = transport, .remote_ip = creds.remote_ip, .idempotency_key = creds.idempotency_key };
    switch (authenticate(srv, transport, creds, alloc, route.auth_required)) {
        .user => |u| caller.user = u,
        .anonymous => {},
        .unauthorized => return errorResponse(alloc, .unauthorized, "Unauthorized"),
    }

    var resp = try routeResponse(srv, transport, verb, target, path, body, route, pattern, caller, alloc);
    resp.user = caller.user;
    return resp;
}

/// Parse params for an authenticated `route` and run its handler.
fn routeResponse(
    srv: *Server,
    transport: TransportType,
    verb: RequestType,
    target: []const u8,
    path: []const u8,
    body: []const u8,
    route: *const Route,
    pattern: ?registry.Registry.PatternMatch,
    caller: jsonrpc.Caller,
    alloc: std.mem.Allocator,
) !Response {
    // Moonraker merges query and form arguments, then a JSON object body over
    // them. A non-empty body that is neither is a client error (400), so a
    // typo in it is never hidden by the query string. Any body that parses as
    // form pairs is form data: handleParsed receives no Content-Type.
    var args: std.json.ObjectMap = .empty;
    // `objects/` routes name Klipper objects, which may contain a colon.
    const typed = !std.mem.startsWith(u8, path, "/printer/objects/");
    addQueryArgs(alloc, &args, target, typed) catch |err| return fileErrResponse(alloc, err);
    if (body.len > 0) {
        if (std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{})) |parsed| {
            if (jv.exceedsDepth(parsed, jv.max_value_depth)) return errorResponse(alloc, .bad_request, "Request body nested too deeply");
            switch (parsed) {
                .object => |fields| {
                    var it = fields.iterator();
                    while (it.next()) |field| try args.put(alloc, field.key_ptr.*, field.value_ptr.*);
                },
                .null => {},
                else => return errorResponse(alloc, .bad_request, "Invalid params"),
            }
        } else |_| {
            // Only a body with at least one explicit `key=value` pair is a
            // form. A bare token (no '=') is almost certainly broken JSON.
            var pairs = std.mem.splitScalar(u8, body, '&');
            while (pairs.next()) |pair| {
                if ((std.mem.findScalar(u8, pair, '=') orelse 0) > 0) break;
            } else return errorResponse(alloc, .bad_request, "Invalid params");
            addQueryArgs(alloc, &args, try alloc.print("?{s}", .{body}), typed) catch |err| return fileErrResponse(alloc, err);
        }
    }
    // `_method` for every route; the caller's identity for access.* and for
    // the privileged-principal handlers (database backup/restore lifecycle,
    // debug.database.* namespace-guard bypasses, machine.sudo.password,
    // machine.sudo.info).
    const injects_identity = std.mem.startsWith(u8, path, "/access/") or
        std.mem.startsWith(u8, path, "/debug/database/") or
        std.mem.eql(u8, path, "/server/database/backup") or
        std.mem.eql(u8, path, "/server/database/restore") or
        std.mem.eql(u8, path, "/server/database/compact") or
        std.mem.eql(u8, path, "/machine/sudo/info") or
        std.mem.eql(u8, path, "/machine/sudo/password");
    var params = try jsonrpc.requestParams(alloc, args, verb, caller, injects_identity);
    if (pattern) |m| try params.object.put(alloc, m.name, .{ .string = m.value });

    // Run the handler under the serialized core. `Core.run` needs a
    // comptime-known function, so dispatch the runtime handler pointer through a
    // fixed trampoline. `off_core` read routes skip the lock and run in parallel
    // (same decision the JSON-RPC dispatcher makes, so both transports agree).
    // Timing starts before the lock so Core contention counts toward latency,
    // matching the JSON-RPC dispatcher: without this, a slow REST handler
    // (e.g. a Klippy round-trip stall) left no line at all -- its 200 stayed
    // silent and `logAccess` drops 2xx -- while the same method via
    // JSON-RPC logged.
    const started_ns = clock.monotonicNanos(srv.io);
    defer jsonrpc.logSlowDispatch(transport, path, started_ns, srv.io, .{});
    if (!route.off_core) srv.core.lock(srv.io);
    defer if (!route.off_core) srv.core.unlock(srv.io);
    const result = callHandler(route.handler, route.ctx, params, alloc) catch |err| {
        const reply = try jsonrpc.errorReply(err, params, alloc);
        jsonrpc.logFault(transport, path, err, reply, .{ .request_id = null, .connection_id = null });
        const retry_after: ?[]const u8 = if (reply.retry_after) |secs| try alloc.print("{d}", .{secs}) else null;
        if (reply.data) |data| return .{ .status = reply.status, .retry_after = retry_after, .body = try std.json.Stringify.valueAlloc(alloc, .{ .@"error" = .{ .code = @backingInt(reply.status), .message = reply.message, .data = data } }, .{}) };
        var resp = try errorResponse(alloc, reply.status, reply.message);
        resp.retry_after = retry_after;
        return resp;
    };

    // Moonraker answers an unwrapped None result with 204 No Content.
    if (!route.wrap_result and result == .null) return .{ .status = .no_content, .body = "" };
    const out = if (route.wrap_result)
        try wrapResult(alloc, result)
    else
        try std.json.Stringify.valueAlloc(alloc, jv.StringifyValue{ .value = result }, .{});

    return .{ .status = .ok, .body = out };
}

/// Adapter matching `io.CtxHandler` so `serveConn` can be wired straight into
/// `Listener.serveWith`. The opaque context is the `*Server`.
pub fn connHandler(ctx: *anyopaque, _: Io, stream: net.Stream) void {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    serveConn(srv, stream);
}

/// The client address of a socket peer, without the port.
fn peerAddress(buf: []u8, address: net.IpAddress) ![]const u8 {
    return switch (address) {
        .ip4 => |ip| std.mem.print(buf, "{d}.{d}.{d}.{d}", .{ ip.bytes[0], ip.bytes[1], ip.bytes[2], ip.bytes[3] }),
        .ip6 => |ip| std.mem.print(buf, "{f}", .{net.Ip6Address.Unresolved{ .bytes = ip.bytes, .interface_name = null }}),
    };
}

/// Serve a single HTTP connection: build the std.http.Server over the stream,
/// receive the head, dispatch, and respond. Keeps the connection alive for
/// subsequent requests until the client closes or an error occurs.
pub fn serveConn(srv: *Server, stream: net.Stream) void {
    // Disconnect/read/write failures are handled (and swallowed) inside
    // serveConnInner; anything escaping here is a handler fault worth logging.
    serveConnInner(srv, stream) catch |err|
        std.log.warn("http connection handler failed: {s}", .{@errorName(err)});
}

fn serveConnInner(srv: *Server, stream: net.Stream) !void {
    const io = srv.io;

    var peer_ip_buf: [64]u8 = undefined;
    const peer_ip = try peerAddress(&peer_ip_buf, stream.socket.address);

    // Reader storage also backs WebSocket input after upgrade. Keep the normal
    // input buffer at 16 KiB; larger messages grow lazily in util/ws_message.zig.
    // The writer streams responses and notifications through its 8 KiB buffer.
    var sbuf: [16 * 1024]u8 = undefined;
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .none };
    var s_r = stream.reader(read_deadline.io(), &sbuf);
    var wbuf: [8 * 1024]u8 = undefined;
    var s_w = stream.writer(io, &wbuf);

    var http_server = std.http.Server.init(&s_r.interface, &s_w.interface);

    while (true) {
        read_deadline.timeout = .{ .deadline = .fromNow(io, .{ .raw = srv.http_header_timeout, .clock = .awake }) };
        var req = http_server.receiveHead() catch |err| {
            // A connection that ends between requests (peer close, or the
            // deadline expiring while idle) is a normal keep-alive end.
            if (err == error.HttpConnectionClosing or (err == error.ReadFailed and s_r.interface.buffered().len == 0)) return;
            std.log.warn("http head read from {s} failed ({s})", .{ peer_ip, @errorName(err) });
            switch (err) {
                error.HttpHeadersInvalid => refuseHead(&s_w.interface, .bad_request),
                error.HttpHeadersOversize => refuseHead(&s_w.interface, .request_header_fields_too_large),
                else => {},
            }
            return;
        };
        if (!headUnambiguous(req.head_buffer)) {
            std.log.warn("http request from {s} refused: ambiguous framing", .{peer_ip});
            return refuseHead(&s_w.interface, .bad_request);
        }
        if (req.head.expect) |expect| {
            if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return refuseHead(&s_w.interface, .expectation_failed);
            // std.http compares case-sensitively; HTTP/1.0 has no interim responses.
            req.head.expect = if (req.head.version == .@"HTTP/1.0") null else "100-continue";
        }
        // std.http never reads a HEAD request's body, so the connection is not
        // byte-synced for another request.
        if (req.head.method == .HEAD and (req.head.content_length != null or req.head.transfer_encoding != .none)) req.head.keep_alive = false;
        read_deadline.timeout = .none; // upgraded sessions set their own bounds
        const started_ns = clock.monotonicNanos(io);

        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // Copy head fields before reading the body: the body reader
        // invalidates the string memory backing `req.head`.
        const target = try alloc.dupe(u8, req.head.target);
        // HEAD exists for file downloads only, as in Moonraker; std.http omits
        // the body.
        const verb: ?RequestType = if (req.head.method == .HEAD and srv.file_ctx != null and isFileServePath(pathOf(target))) .GET else RequestType.fromHttp(req.head.method);
        var creds = try extractCreds(&req, target, alloc);
        const addr = authz.resolveClientAddr(peer_ip, creds.x_real_ip, creds.x_forwarded_for, srv.use_xheaders);
        creds.remote_ip = try alloc.dupe(u8, addr.client);
        if (addr.proxy) |proxy| creds.proxy_ip = try alloc.dupe(u8, proxy);
        const path = pathOf(target);
        const headers = buildResponseHeaders(alloc, srv.cors_domains, creds.origin, srv.auth);

        switch (req.upgradeRequested()) {
            .websocket => |key| {
                // /klippysocket is the bridge; any other path is the client
                // socket. The session consumes the connection.
                serveUpgrade(srv, &req, key, path, creds, headers, alloc, stream, &wbuf);
                return;
            },
            .other, .none => {},
        }

        // Body reads (buffered and streaming upload) run under an idle
        // timeout: the absolute head deadline no longer applies, and
        // without this a peer that sends headers then nothing pins the
        // connection indefinitely.
        read_deadline.timeout = .{ .duration = .{ .raw = srv.http_body_timeout, .clock = .awake } };

        // CSRF guard for ambient (trusted-IP) auth: a cross-origin browser
        // "simple" request (e.g. text/plain POST, no preflight) carries the
        // victim's source IP, which trusted_clients may authenticate. When
        // an Origin is present on a state-changing method, it must pass the
        // same check as WebSocket upgrades. No Origin (non-browser clients)
        // passes; safe methods and preflight are unaffected.
        switch (req.head.method) {
            .POST, .PUT, .DELETE, .PATCH => {
                if (!originAllowed(srv.cors_domains, creds.origin, creds.host, srv.auth, false)) {
                    req.head.expect = null;
                    const eb = try errorBody(alloc, 403, "Cross origin requests not allowed");
                    req.respond(eb, .{ .status = .forbidden, .extra_headers = headers, .keep_alive = false }) catch {};
                    logAccess(.forbidden, req.head.method, target, creds, null, started_ns, io);
                    return;
                }
            },
            else => {},
        }

        // Streaming upload: handle POST /server/files/upload before reading the
        // body, so a large gcode streams to disk in constant memory instead of
        // buffering the whole multipart blob in the request arena.
        // `/api/files/local` is the OctoPrint slicer-upload alias (different
        // response shape; same streaming multipart body).
        const is_octo_upload = std.mem.eql(u8, path, "/api/files/local");
        if (req.head.method == .POST and (std.mem.eql(u8, path, "/server/files/upload") or is_octo_upload)) {
            if (srv.file_ctx) |fctx| {
                // File upload is a write primitive and must pass the same auth
                // chain as every other REST route (Moonraker's upload handler is
                // auth_required). Reject before touching the multipart body,
                // without a 100 Continue, then close.
                const outcome = authenticate(srv, .HTTP, creds, alloc, true);
                if (outcome == .unauthorized) {
                    req.head.expect = null;
                    const eb = try errorBody(alloc, 401, "Unauthorized");
                    req.respond(eb, .{ .status = .unauthorized, .extra_headers = headers, .keep_alive = false }) catch {};
                    logAccess(.unauthorized, req.head.method, target, creds, null, started_ns, io);
                    return;
                }
                // The parser consumes the body only up to the closing boundary,
                // so the connection is not byte-synced for another request.
                const status = handleUploadStreaming(srv, fctx, &req, alloc, headers, is_octo_upload) catch |err| {
                    // No response reached the client (it left, or OOM).
                    std.log.warn("streaming upload failed for {s}: {s}", .{ path, @errorName(err) });
                    return;
                };
                logAccess(status, req.head.method, target, creds, if (outcome == .user) outcome.user else null, started_ns, io);
                return;
            }
        }

        // Content-Type gate: JSON-RPC and form bodies are parsed as JSON
        // below. A browser "simple request" (no preflight) can send
        // text/plain; requiring application/json for a nonempty JSON-RPC
        // body forces a preflight cross-origin, defence in depth beside
        // the Origin guard above. GET/HEAD/OPTIONS and empty bodies pass;
        // curl-style clients that omit the header on an empty body still work.
        const has_body = req.head.transfer_encoding != .none or (req.head.content_length orelse 0) != 0;
        if (has_body and req.head.method == .POST and std.mem.eql(u8, path, "/server/jsonrpc") and
            !contentTypeIs(creds.content_type, "application/json"))
        {
            req.head.expect = null;
            const eb = try errorBody(alloc, 415, "Unsupported Media Type");
            req.respond(eb, .{ .status = .unsupported_media_type, .extra_headers = headers, .keep_alive = false }) catch {};
            logAccess(.unsupported_media_type, req.head.method, target, creds, null, started_ns, io);
            return;
        }

        const body = readBody(&req, alloc) catch |err| {
            // The body is not fully consumed: answer and close so its
            // remainder is never parsed as the next request.
            // A dropped peer mid-body (ReadFailed/WriteFailed) cannot be
            // answered, but it is still an attributable failure: without a
            // line, an upload that died halfway looks like a clean close.
            if (err == error.ReadFailed or err == error.WriteFailed) {
                std.log.warn("http {t} {s} body read from {s} failed ({s})", .{ req.head.method, path, creds.remote_ip orelse "?", @errorName(err) });
                return;
            }
            const status: std.http.Status, const message: []const u8 = switch (err) {
                error.StreamTooLong => .{ .payload_too_large, "Request body too large" },
                error.OutOfMemory => .{ .internal_server_error, "Internal Server Error" },
                error.ReadFailed, error.WriteFailed => unreachable,
            };
            req.head.expect = null;
            const eb = try errorBody(alloc, @backingInt(status), message);
            req.respond(eb, .{ .status = status, .extra_headers = headers, .keep_alive = false }) catch {};
            logAccess(status, req.head.method, target, creds, null, started_ns, io);
            return;
        };

        // CORS preflight: answer OPTIONS directly with the allow headers, no auth.
        if (req.head.method == .OPTIONS) {
            req.respond("", .{ .status = .no_content, .extra_headers = headers }) catch |err| {
                std.log.warn("http OPTIONS preflight respond to {s} failed ({s})", .{ creds.remote_ip orelse "?", @errorName(err) });
                return;
            };
            if (!req.head.keep_alive) return;
            continue;
        }

        const resp = handleParsed(srv, .HTTP, verb, target, body, creds, alloc) catch |err| blk: {
            // Nothing above logged this: an allocation failure building the
            // request (arena dupe of target/creds) escapes the handler-error
            // logging inside handleParsed. Name the target so the 500 is
            // attributable; the body itself stays generic.
            std.log.warn("http {s} failed before dispatch ({s})", .{ pathOf(target), @errorName(err) });
            break :blk Response{ .status = .internal_server_error, .body = "{\"error\":{\"code\":500,\"message\":\"Internal Server Error\"}}" };
        };

        if (resp.file_request) |file_request| {
            // Stream the file from disk in 64 KB chunks — constant memory
            // regardless of file size. Falls back to a 404 on open failure.
            // sendFileStreaming logs its own failures (open/stat/stream);
            // logAccess stays off this path to avoid double lines.
            // A failure escaping after the head is sent truncates the
            // download; name the file and error so it is not a silent close.
            sendFileStreaming(io, &req, file_request, creds, alloc, headers) catch |err| {
                std.log.warn("file download failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
                return;
            };
        } else {
            // A 405 carries its Allow list as a real header, not just fields
            // in the body: clients discover the supported verbs from it.
            var resp_headers = headers;
            const extra: usize = @intFromBool(resp.allow != null) + @intFromBool(resp.retry_after != null);
            if (extra > 0) {
                const with_extra = try alloc.alloc(std.http.Header, headers.len + extra);
                @memcpy(with_extra[0..headers.len], headers);
                var n: usize = headers.len;
                if (resp.allow) |allow| {
                    with_extra[n] = .{ .name = "Allow", .value = allow };
                    n += 1;
                }
                if (resp.retry_after) |retry_after| {
                    with_extra[n] = .{ .name = "Retry-After", .value = retry_after };
                    n += 1;
                }
                resp_headers = with_extra;
            }
            req.respond(resp.body, .{
                .status = resp.status,
                .extra_headers = resp_headers,
            }) catch |err| {
                // The handler already ran (side effects included); a failed
                // write means the client never saw the result. Without this
                // line a "handler succeeded, reply lost" fault is invisible.
                std.log.warn("http {t} {s} respond to {s} failed ({s})", .{ req.head.method, path, creds.remote_ip orelse "?", @errorName(err) });
                return;
            };
            logAccess(resp.status, req.head.method, target, creds, resp.user, started_ns, io);
        }

        if (!req.head.keep_alive) return;
    }
}

/// Answer a request that cannot be parsed safely. The caller closes the
/// connection: its remaining bytes have no known framing.
fn refuseHead(w: *std.Io.Writer, status: std.http.Status) void {
    w.print("HTTP/1.1 {d} {s}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", .{ @backingInt(status), status.phrase() orelse "" }) catch return;
    w.flush() catch return;
}

/// False for a head that a proxy in front could frame differently from
/// std.http (request smuggling, RFC 9112 §6 and §11.2): both body-length
/// headers, a transfer coding other than plain `chunked`, a Content-Length
/// that is not all digits, a name that is not a token, or a bare CR, LF or NUL.
/// `head` is a complete head that std.http already parsed.
fn headUnambiguous(head: []const u8) bool {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.first();
    if (std.mem.findAny(u8, request_line, "\r\n\x00") != null) return false;
    var has_length = false;
    var has_coding = false;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        if (name.len == 0) return false;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.findAny(u8, value, "\r\n\x00") != null) return false;
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return false;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            has_length = true;
            for (value) |c| if (!std.ascii.isDigit(c)) return false;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            has_coding = true;
            if (!std.mem.eql(u8, value, "chunked")) return false;
        }
    }
    if (has_coding and std.mem.endsWith(u8, request_line, "HTTP/1.0")) return false;
    return !(has_length and has_coding);
}

/// Moonraker's `PrimaryRouter.log_request` without verbose logging: 200,
/// 204, 206 and 304 are silent; other statuses log at info below 400, else
/// warn. Moonraker logs 5xx at error; phobos keeps request failures at warn,
/// as `jsonrpc.logFault` does. The log function escapes control bytes in
/// `target`.
/// Streaming-path failures log their own warn line rather than an access
/// line (a truncated download/open failure names the file from
/// `sendFileStreaming`).
/// WebSocket upgrades answer outside this path and are not access-logged.
fn logAccess(status: std.http.Status, method: std.http.Method, target: []const u8, creds: HttpCreds, user: ?[]const u8, started_ns: u64, io: Io) void {
    switch (status) {
        .ok, .no_content, .partial_content, .not_modified => return,
        else => {},
    }
    var buf: [access_line_max]u8 = undefined;
    const elapsed_ns = clock.monotonicNanos(io) -| started_ns;
    const line = accessLine(&buf, status, method, target, creds, user, elapsed_ns);
    if (@backingInt(status) < 400) std.log.info("{s}", .{line}) else std.log.warn("{s}", .{line});
}

/// Access lines longer than this are cut (long query strings).
const access_line_max = 1024;

/// `<status> <METHOD> <uri> (<ip>[ via <proxy>]) [<user>] <ms>ms`, Moonraker's
/// access-log text. A proxy shows only when `use_xheaders` rewrote the client.
/// Write `s` with control bytes shown as `\xNN` (and `\n`/`\r` as `\\n`/`\\r`),
/// so an attacker-chosen target/user can neither forge log lines nor smuggle
/// raw bytes into the log. Also drops credential-bearing query values.
fn writeLogSafe(w: *std.Io.Writer, s: []const u8) !void {
    const hex = "0123456789abcdef";
    for (s) |c| {
        switch (c) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => if (c < 0x20 or c == 0x7f) {
                try w.writeAll("\\x");
                try w.writeByte(hex[c >> 4]);
                try w.writeByte(hex[c & 0xf]);
            } else try w.writeByte(c),
        }
    }
}

/// Redact `access_token`/`token` query values in a request target before it
/// reaches the access log; a printed token is a reusable credential until
/// expiry (access) — oneshot tokens are single-use but still secret.
fn writeLogTarget(w: *std.Io.Writer, target: []const u8) !void {
    const q = std.mem.findScalar(u8, target, '?') orelse {
        try writeLogSafe(w, target);
        return;
    };
    try writeLogSafe(w, target[0 .. q + 1]);
    var rest = target[q + 1 ..];
    while (rest.len > 0) {
        const amp = std.mem.findScalar(u8, rest, '&') orelse rest.len;
        const pair = rest[0..amp];
        const eq = std.mem.findScalar(u8, pair, '=');
        const name = if (eq) |e| pair[0..e] else pair;
        if (std.ascii.eqlIgnoreCase(name, "access_token") or std.ascii.eqlIgnoreCase(name, "token")) {
            if (eq) |e| {
                try writeLogSafe(w, pair[0 .. e + 1]);
                try w.writeAll("[redacted]");
            } else try writeLogSafe(w, pair);
        } else try writeLogSafe(w, pair);
        if (amp < rest.len) try w.writeByte('&');
        rest = if (amp < rest.len) rest[amp + 1 ..] else "";
    }
}

fn accessLine(buf: []u8, status: std.http.Status, method: std.http.Method, target: []const u8, creds: HttpCreds, user: ?[]const u8, elapsed_ns: u64) []const u8 {
    const ms = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms;
    const ip = creds.remote_ip orelse "";
    const who = user orelse "No User";
    var w: std.Io.Writer = .fixed(buf);
    // A full buffer keeps what fit. Attacker-controlled fields are
    // control-escaped so a crafted target or user name cannot forge log
    // entries or inject terminal escapes.
    writeAccessLine(&w, status, method, target, ip, creds.proxy_ip, who, ms) catch {};
    return w.buffered();
}

fn writeAccessLine(w: *std.Io.Writer, status: std.http.Status, method: std.http.Method, target: []const u8, ip: []const u8, proxy: ?[]const u8, who: []const u8, ms: f64) !void {
    try w.print("{d} {t} ", .{ @backingInt(status), method });
    try writeLogTarget(w, target);
    try w.writeAll(" (");
    try writeLogSafe(w, ip);
    if (proxy) |p| {
        try w.writeAll(" via ");
        try writeLogSafe(w, p);
    }
    try w.writeAll(") [");
    try writeLogSafe(w, who);
    try w.print("] {d:.2}ms", .{ms});
}

test "accessLine matches Moonraker's access-log text" {
    var buf: [access_line_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "404 GET /server/nope?x=1 (10.0.0.5) [No User] 1.50ms",
        accessLine(&buf, .not_found, .GET, "/server/nope?x=1", .{ .remote_ip = "10.0.0.5" }, null, 1_500_000),
    );
    try std.testing.expectEqualStrings(
        "401 POST /printer/print/start (192.168.1.9 via 127.0.0.1) [alice] 0.00ms",
        accessLine(&buf, .unauthorized, .POST, "/printer/print/start", .{ .remote_ip = "192.168.1.9", .proxy_ip = "127.0.0.1" }, "alice", 0),
    );
    var small: [12]u8 = undefined;
    try std.testing.expectEqualStrings("500 GET /abc", accessLine(&small, .internal_server_error, .GET, "/abcdef", .{}, null, 0));
    // Control bytes in the target/user are escaped (no log injection) and
    // credential query values are redacted.
    const dirty = accessLine(&buf, .not_found, .GET, "/x\nFAKE\r\x01?access_token=sekrit&ok=1&token=abc", .{ .remote_ip = "10.0.0.5" }, "a\nb", 0);
    try std.testing.expectEqualStrings("404 GET /x\\nFAKE\\r\\x01?access_token=[redacted]&ok=1&token=[redacted] (10.0.0.5) [a\\nb] 0.00ms", dirty);
    // Control bytes in the target or user name (forged access-log entries,
    // ANSI terminal escapes) are \xNN-escaped, never emitted raw.
    const dirty2 = accessLine(&buf, .forbidden, .GET, "/x\x1b[31m\r\nforged", .{ .remote_ip = "10.0.0.5\x07" }, "a\x1bb", 0);
    try std.testing.expect(std.mem.find(u8, dirty2, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, dirty2, "\r") == null);
    try std.testing.expect(std.mem.find(u8, dirty2, "\n") == null);
    try std.testing.expect(std.mem.find(u8, dirty2, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, dirty2, "\\x07") != null);
}

/// Upgrade `/websocket` or `/klippysocket`, following Moonraker's
/// `WebSocket.prepare` / `BridgeSocket.prepare` and tornado's origin check.
/// The client socket authenticates at the upgrade; a failure leaves the
/// session open but unauthenticated. The bridge socket requires it.
fn serveUpgrade(
    srv: *Server,
    req: *std.http.Server.Request,
    client_key: ?[]const u8,
    path: []const u8,
    creds: HttpCreds,
    headers: []const std.http.Header,
    alloc: std.mem.Allocator,
    stream: net.Stream,
    /// The HTTP writer buffer, free once the handshake is flushed.
    out_buf: []u8,
) void {
    const refuse = struct {
        fn f(r: *std.http.Server.Request, a: std.mem.Allocator, h: []const std.http.Header, status: std.http.Status, msg: []const u8) void {
            // Upgrade refusals answer outside `logAccess` (accepted upgrades
            // are not access-logged either), so without this line a refused
            // Klippy bridge or client socket -- auth failure, connection cap,
            // cross-origin -- leaves no trace at all. Log before responding:
            // the respond can fail on a dead socket, which must not take the
            // evidence with it. `msg` is a compile-time literal here, never
            // wire data, so no escaping is needed (the sink escapes anyway).
            std.log.warn("websocket upgrade refused ({d} {s})", .{ @backingInt(status), msg });
            const b = errorBody(a, @backingInt(status), msg) catch return;
            r.respond(b, .{ .status = status, .extra_headers = h, .keep_alive = false }) catch {};
        }
    }.f;
    const key = client_key orelse return refuse(req, alloc, headers, .bad_request, "Sec-WebSocket-Key missing");
    if (!webSocketVersionSupported(req)) {
        const with_version = std.mem.concat(alloc, std.http.Header, &.{ headers, &.{.{ .name = "Sec-WebSocket-Version", .value = "13" }} }) catch headers;
        return refuse(req, alloc, with_version, .upgrade_required, "Unsupported WebSocket version");
    }
    if (!originAllowed(srv.cors_domains, creds.origin, creds.host, srv.auth, true)) return refuse(req, alloc, headers, .forbidden, "Cross origin websockets not allowed");
    const conns = srv.conns orelse return refuse(req, alloc, headers, .bad_request, "WebSocket unsupported");
    if (std.mem.eql(u8, path, "/klippysocket")) {
        if (conns.count(srv.io) >= srv.max_websocket_connections) return refuse(req, alloc, headers, .service_unavailable, "Maximum Number of Websocket Connections Reached");
        const outcome = authenticate(srv, .HTTP, creds, alloc, true);
        if (outcome == .unauthorized) return refuse(req, alloc, headers, .unauthorized, "Unauthorized");
        const kc = srv.klippy_ctx orelse return refuse(req, alloc, headers, .service_unavailable, "Failed to open connection to Klippy");
        var bridge = req.respondWebSocket(.{ .key = key }) catch |err| {
            std.log.warn("klippysocket upgrade handshake failed: {s}", .{@errorName(err)});
            return;
        };
        bridge.flush() catch |err| {
            std.log.warn("klippysocket upgrade flush failed: {s}", .{@errorName(err)});
            return;
        };
        var out = DeadlineWriter.init(srv.io, stream, out_buf);
        bridge.output = &out.interface;
        kc.serveBridge(srv.io, &bridge, stream, &out);
        return;
    }

    const conn = prepareWebSocket(srv, conns, creds, alloc) catch |err| return refuse(req, alloc, headers, if (err == error.TooManyConnections) .service_unavailable else .internal_server_error, if (err == error.TooManyConnections) "Maximum Number of Websocket Connections Reached" else "Internal Server Error");
    defer conns.remove(srv.io, conn);
    var web_socket = req.respondWebSocket(.{ .key = key }) catch |err| {
        std.log.warn("websocket upgrade handshake failed: {s}", .{@errorName(err)});
        return;
    };
    web_socket.flush() catch |err| {
        std.log.warn("websocket upgrade flush failed: {s}", .{@errorName(err)});
        return;
    };
    var out = DeadlineWriter.init(srv.io, stream, out_buf);
    web_socket.output = &out.interface;
    var ws_srv = ws.WsServer{
        .io = srv.io,
        .dispatcher = srv.dispatcher,
        .conns = conns,
        .klippy = srv.klippy_ctx,
        .auth = srv.auth,
        .writer = &out,
        .extensions = srv.extensions_ctx,
    };
    ws.serveWebSocket(&ws_srv, &web_socket, conn);
}

/// Version 13 is RFC 6455, the only framing implemented here.
fn webSocketVersionSupported(req: *const std.http.Server.Request) bool {
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-version")) return std.mem.eql(u8, h.value, "13");
    }
    return false;
}

/// Keep authentication and registry insertion ordered with logout handlers.
fn prepareWebSocket(srv: *Server, conns: *connections.Connections, creds: HttpCreds, alloc: std.mem.Allocator) !*connections.Connection {
    resolvePeers(srv, creds);
    srv.core.lock(srv.io);
    defer srv.core.unlock(srv.io);
    if (conns.count(srv.io) >= srv.max_websocket_connections) return error.TooManyConnections;
    const outcome = authenticateCached(srv, .HTTP, creds, alloc, true);
    const conn = try conns.addLocked(srv.io, outcome == .unauthorized);
    errdefer conns.remove(srv.io, conn);
    conn.remote_ip = creds.remote_ip;
    if (outcome == .user) try conns.setUser(srv.io, conn, outcome.user);
    return conn;
}

test "WebSocket preparation enforces capacity before publishing a connection" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var dispatcher = jsonrpc.Dispatcher.init(alloc);
    defer dispatcher.deinit();
    var reg = Registry.init(alloc, &dispatcher);
    defer reg.deinit();
    var conns = connections.Connections.init(alloc, &core);
    defer conns.deinit(io);
    var srv: Server = .{ .io = io, .core = &core, .reg = &reg, .dispatcher = &dispatcher, .max_websocket_connections = 1 };
    const conn = try prepareWebSocket(&srv, &conns, .{ .remote_ip = "127.0.0.1" }, alloc);
    const original_id = conn.id;
    try std.testing.expectEqual(@as(usize, 1), conns.count(io));
    try std.testing.expectError(error.TooManyConnections, prepareWebSocket(&srv, &conns, .{}, alloc));
    conns.remove(io, conn);
    const replacement = try prepareWebSocket(&srv, &conns, .{}, alloc);
    try std.testing.expect(replacement.id > original_id);
}

test "fuzz WebSocket preparation respects capacity across removals" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            const alloc = std.testing.allocator;
            var core = Core.init();
            var dispatcher = jsonrpc.Dispatcher.init(alloc);
            defer dispatcher.deinit();
            var reg = Registry.init(alloc, &dispatcher);
            defer reg.deinit();
            var conns = connections.Connections.init(alloc, &core);
            defer conns.deinit(io);
            const limit = smith.valueRangeAtMostWithHash(u8, 0, 3, 0);
            var srv: Server = .{ .io = io, .core = &core, .reg = &reg, .dispatcher = &dispatcher, .max_websocket_connections = limit };
            var live: [4]?*connections.Connection = @splat(null);
            for (0..16) |i| {
                const slot = smith.valueRangeAtMostWithHash(u8, 0, live.len - 1, @intCast(i + 1));
                if (live[slot]) |conn| {
                    conns.remove(io, conn);
                    live[slot] = null;
                } else {
                    live[slot] = prepareWebSocket(&srv, &conns, .{}, alloc) catch |err| switch (err) {
                        error.TooManyConnections => blk: {
                            try std.testing.expectEqual(@as(usize, limit), conns.count(io));
                            break :blk null;
                        },
                        else => return err,
                    };
                }
                try std.testing.expect(conns.count(io) <= limit);
            }
        }
    }.run, .{});
}

/// Tornado `WebSocketHandler.check_origin` with Moonraker's CORS fallback: no
/// origin, or one whose host[:port] equals the Host header, is allowed;
/// otherwise CORS patterns or trusted Origin IPs must allow it.
fn originAllowed(cors_domains: []const []const u8, origin: ?[]const u8, host: ?[]const u8, auth: ?*const authz.AuthCtx, allow_wildcard: bool) bool {
    const o = origin orelse return true;
    const rest = if (std.mem.find(u8, o, "://")) |i| o[i + 3 ..] else o;
    const netloc = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    if (host) |h| if (std.ascii.eqlIgnoreCase(netloc, h)) return true;
    return corsOriginAllowed(cors_domains, o, auth, allow_wildcard);
}

/// Parsed single `Range: bytes=` request: `.satisfiable(start, end_incl)`,
/// `.unsatisfiable` (416), or `.ignore` (serve the full body with 200 —
/// other units, multi-range sets, and malformed values; RFC 9110 §14.2
/// permits ignoring a Range header entirely).
const ByteRange = union(enum) {
    ignore,
    unsatisfiable,
    satisfiable: struct { start: u64, end: u64 },

    /// Decimal digits only; saturates to u64 max on overflow (null if
    /// a non-digit is present), so an overflowing start is past EOF and
    /// an overflowing end/suffix clamps instead of reading as malformed.
    fn parseDecimalSaturating(text: []const u8) ?u64 {
        var value: u64 = 0;
        for (text) |c| {
            if (c < '0' or c > '9') return null;
            const digit: u64 = c - '0';
            if (value > (std.math.maxInt(u64) - digit) / 10) {
                value = std.math.maxInt(u64);
                continue;
            }
            value = value * 10 + digit;
        }
        return value;
    }

    fn parse(value: []const u8, size: u64) ByteRange {
        const spec = std.mem.trim(u8, value, " \t");
        if (!std.mem.startsWith(u8, spec, "bytes=")) return .ignore;
        const range = spec["bytes=".len..];
        if (std.mem.findScalar(u8, range, ',') != null) return .ignore;
        const dash = std.mem.findScalar(u8, range, '-') orelse return .ignore;
        const first = std.mem.trim(u8, range[0..dash], " \t");
        const last = std.mem.trim(u8, range[dash + 1 ..], " \t");
        if (first.len == 0 and last.len == 0) return .ignore;
        if (size == 0) return .unsatisfiable;
        if (first.len == 0) {
            // Suffix range: the last N bytes (N == 0 is unsatisfiable).
            const n = parseDecimalSaturating(last) orelse return .ignore;
            if (n == 0) return .unsatisfiable;
            const start = if (n >= size) @as(u64, 0) else size - n;
            return .{ .satisfiable = .{ .start = start, .end = size - 1 } };
        }
        const start = parseDecimalSaturating(first) orelse return .ignore;
        if (start >= size) return .unsatisfiable;
        const end = if (last.len == 0) size - 1 else blk: {
            const e = parseDecimalSaturating(last) orelse return .ignore;
            break :blk @min(e, size - 1);
        };
        if (end < start) return .unsatisfiable;
        return .{ .satisfiable = .{ .start = start, .end = end } };
    }
};

/// What a download request asks of a file with this size and modification date.
/// Conditions compare the date text: clients echo the `Last-Modified` they got.
fn downloadRange(creds: HttpCreds, size: u64, last_modified: []const u8) union(enum) { not_modified, range: ByteRange } {
    if (creds.if_modified_since) |date| if (std.mem.eql(u8, date, last_modified)) return .not_modified;
    // A resumed download of a changed file restarts from the beginning.
    if (creds.if_range) |version| if (!std.mem.eql(u8, version, last_modified)) return .{ .range = .ignore };
    return .{ .range = .parse(creds.range orelse "", size) };
}

/// `seconds` since the epoch as an HTTP date, e.g. `Sun, 06 Nov 1994 08:49:37 GMT`.
fn httpDate(buf: *[29]u8, seconds: i64) []const u8 {
    // Clamp to years 1970..9999, which always fill the buffer exactly.
    const time: std.time.epoch.EpochSeconds = .{ .secs = @intCast(std.math.clamp(seconds, 0, 253_402_300_799)) };
    const day = time.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock_time = time.getDaySeconds();
    // 1970-01-01 was a Thursday.
    const weekday = ([_][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" })[@intCast(day.day % 7)];
    const month = ([_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" })[month_day.month.numeric() - 1];
    return std.mem.print(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekday,                      @as(u32, month_day.day_index) + 1, month,                             year_day.year,
        clock_time.getHoursIntoDay(), clock_time.getMinutesIntoHour(),   clock_time.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// `Content-Disposition` naming the download `name`: an ASCII fallback plus the
/// exact UTF-8 name (RFC 6266).
fn attachmentHeader(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("attachment; filename=\"");
    for (name) |c| switch (c) {
        '"', '\\' => try w.writeAll(&.{ '\\', c }),
        // One mark per character: the lead byte of a UTF-8 sequence counts.
        0...0x1f, 0x7f, 0xc0...0xff => try w.writeByte('?'),
        0x80...0xbf => {},
        else => try w.writeByte(c),
    };
    try w.writeAll("\"; filename*=UTF-8''");
    try std.Uri.Component.percentEncode(w, name, struct {
        fn plain(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
        }
    }.plain);
    return out.toOwnedSlice();
}

/// Stream a file from disk to the HTTP response in 64 KB chunks, with
/// content-length set from the file size, so a download uses constant memory
/// regardless of file size (large gcode would otherwise buffer whole-file in the
/// request arena). Replies 404 if the file can't be opened. A satisfiable
/// single `Range` request answers 206 with `Content-Range` (Tornado's
/// StaticFileHandler parity); an unsatisfiable one answers 416, and a matching
/// `If-Modified-Since` 304.
fn sendFileStreaming(io: Io, req: *std.http.Server.Request, file_request: file_manager.Resolved, creds: HttpCreds, alloc: std.mem.Allocator, headers: []const std.http.Header) !void {
    const f = file_request.openFile(io, alloc) catch |err| {
        if (err == error.Forbidden) return req.respond("{\"error\":{\"code\":403,\"message\":\"Forbidden\"}}", .{ .status = .forbidden, .extra_headers = headers });
        if (err != error.FileNotFound and err != error.NotFound and err != error.NotDir) {
            std.log.warn("file download open failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
        }
        return req.respond("{\"error\":{\"code\":404,\"message\":\"File not found\"}}", .{
            .status = .not_found,
            .extra_headers = headers,
        });
    };
    defer f.close(io);
    const st = f.stat(io) catch |err| {
        std.log.warn("file download stat failed ({s})", .{@errorName(err)});
        return req.respond("{\"error\":{\"code\":500,\"message\":\"Read error\"}}", .{
            .status = .internal_server_error,
            .extra_headers = headers,
        });
    };

    var date_buf: [29]u8 = undefined;
    const last_modified = httpDate(&date_buf, st.mtime.toSeconds());
    const wanted = downloadRange(creds, st.size, last_modified);
    const range: ByteRange = if (wanted == .range) wanted.range else .ignore;
    if (range == .unsatisfiable) {
        const hdrs = try alloc.alloc(std.http.Header, headers.len + 1);
        @memcpy(hdrs[0..headers.len], headers);
        hdrs[headers.len] = .{ .name = "Content-Range", .value = try alloc.print("bytes */{d}", .{st.size}) };
        return req.respond("{\"error\":{\"code\":416,\"message\":\"Range Not Satisfiable\"}}", .{
            .status = .range_not_satisfiable,
            .extra_headers = hdrs,
        });
    }

    var rbuf: [64 * 1024]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    var start: u64 = 0;
    var length: u64 = st.size;
    var status: std.http.Status = if (wanted == .not_modified) .not_modified else .ok;
    if (range == .satisfiable) {
        start = range.satisfiable.start;
        length = range.satisfiable.end - range.satisfiable.start + 1;
        status = .partial_content;
        if (start > 0) fr.seekTo(start) catch |err| {
            std.log.warn("file download seek failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
            return error.DownloadAborted;
        };
    }
    var list: std.ArrayList(std.http.Header) = try .initCapacity(alloc, headers.len + 5);
    list.appendSliceAssumeCapacity(headers);
    const extension = std.Io.Dir.path.extension(file_request.rel);
    const mime: []const u8 = if (std.ascii.eqlIgnoreCase(extension, ".png")) "image/png" else if (std.ascii.eqlIgnoreCase(extension, ".jpg") or std.ascii.eqlIgnoreCase(extension, ".jpeg")) "image/jpeg" else if (std.ascii.eqlIgnoreCase(extension, ".zip")) "application/zip" else "application/octet-stream";
    for (list.items) |*header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) header.value = mime;
    }
    list.appendAssumeCapacity(.{ .name = "Accept-Ranges", .value = "bytes" });
    list.appendAssumeCapacity(.{ .name = "Last-Modified", .value = last_modified });
    list.appendAssumeCapacity(.{ .name = "Content-Disposition", .value = try attachmentHeader(alloc, std.Io.Dir.path.basename(file_request.rel)) });
    // Downloads are inert bytes, never a document in this origin: sandbox
    // the response so a served .svg/.html (custom macros, uploads) cannot
    // run script under the API origin even if a client sniffs past the
    // octet-stream type and nosniff. JSON responses keep the shared set.
    list.appendAssumeCapacity(.{ .name = "Content-Security-Policy", .value = "default-src 'none'; sandbox" });
    if (range == .satisfiable) {
        list.appendAssumeCapacity(.{ .name = "Content-Range", .value = try alloc.print("bytes {d}-{d}/{d}", .{ range.satisfiable.start, range.satisfiable.end, st.size }) });
    }
    var send_buf: [16 * 1024]u8 = undefined;
    var bw = try req.respondStreaming(&send_buf, .{
        .content_length = length,
        .respond_options = .{ .status = status, .extra_headers = list.items },
    });
    // Both keep the Content-Length a full GET would send, without the body.
    if (req.head.method == .HEAD or status == .not_modified) return bw.flush();
    // Send the advertised size; growth is ignored and truncation aborts the response.
    fr.interface.streamExact64(&bw.writer, length) catch |err| {
        // A mid-stream failure (file shrank, disk error, client gone) leaves
        // the response truncated; name the file so the 200-advertised partial
        // download is attributable instead of a silent connection close.
        std.log.warn("file download stream failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
        return error.DownloadAborted;
    };
    try bw.end();
}

/// Host of `origin` without scheme, user info and port; an IPv6 literal keeps
/// its brackets and port.
fn originHost(origin: []const u8) []const u8 {
    var rest = if (std.mem.find(u8, origin, "://")) |i| origin[i + 3 ..] else origin;
    const authority_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    rest = rest[0..authority_end];
    if (std.mem.findScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];
    if (std.mem.findScalar(u8, rest, ']') != null) return rest;
    return rest[0 .. std.mem.findScalar(u8, rest, ':') orelse rest.len];
}

/// `*` matches any run of characters, every other byte itself.
fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var retry: ?struct { p: usize, t: usize } = null;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            retry = .{ .p = p, .t = t };
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (retry) |*r| {
            r.t += 1;
            p = r.p;
            t = r.t;
        } else return false;
    }
    return std.mem.allEqual(u8, pattern[p..], '*');
}

/// True when `pattern` admits web hosts it does not name (`*`, `*://*`,
/// `http://*:8080`): the probe host cannot occur in a configured pattern.
fn corsPatternNamesNoHost(pattern: []const u8) bool {
    const port = if (std.mem.findScalarLast(u8, pattern, ':')) |i| i + 1 else pattern.len;
    const has_port = port < pattern.len and for (pattern[port..]) |c| {
        if (!std.ascii.isDigit(c) and c != '*') break false;
    } else true;
    const base = if (has_port) pattern[0 .. port - 1] else pattern;
    return globMatch(base, "http://\x01") or globMatch(base, "https://\x01");
}

/// Moonraker drops patterns with a wildcard after a dot of the host
/// (`example.*`): anyone can register a matching domain.
fn corsPatternUnsafe(pattern: []const u8) bool {
    var after_dot = false;
    for (pattern, 0..) |c, i| switch (c) {
        '.' => after_dot = after_dot or i > 0,
        ':' => after_dot = false,
        '*' => if (after_dot) return true,
        else => {},
    };
    return false;
}

/// True if `cors_domains` permits `origin`. As in Moonraker, a pattern's `*`
/// matches anything and the pattern covers the whole origin
/// (`*://app.example.com`, `http://*.lan:*`). Phobos also accepts a bare host,
/// host:port, or `*.domain` for any scheme and port. A nonempty list enables
/// the trusted-Origin-IP fallback. `allow_wildcard` false skips patterns that
/// name no host.
fn corsOriginAllowed(cors_domains: []const []const u8, origin: []const u8, auth: ?*const authz.AuthCtx, allow_wildcard: bool) bool {
    if (origin.len == 0) return false;
    const host = originHost(origin);
    // Authority with port (for host:port patterns) alongside stripped host.
    const after_scheme = if (std.mem.find(u8, origin, "://")) |i| origin[i + 3 ..] else origin;
    var authority = after_scheme[0 .. std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len];
    if (std.mem.findScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    // Browsers send scheme://authority only; anything longer could smuggle a
    // permitted name past a wildcard.
    const plain = authority.len == after_scheme.len;
    for (cors_domains) |d| {
        if (!allow_wildcard and corsPatternNamesNoHost(d)) continue;
        for ([_][]const u8{ "*", origin, host, authority }) |exact| if (std.mem.eql(u8, d, exact)) return true;
        if (std.mem.startsWith(u8, d, "*.") and host.len > d.len - 1 and std.mem.endsWith(u8, host, d[1..])) return true;
        if (plain and !corsPatternUnsafe(d) and globMatch(d, origin)) return true;
    }
    const ctx = auth orelse return false;
    return cors_domains.len != 0 and trustedOriginIP(&ctx.trusted, origin);
}

fn trustedOriginIP(trusted: *const authz.TrustedConfig, origin: []const u8) bool {
    if (!std.mem.startsWith(u8, origin, "http://") and !std.mem.startsWith(u8, origin, "https://")) return false;
    const uri = std.Uri.parse(origin) catch return false;
    if (uri.user != null or uri.password != null) return false;
    const host = uri.host orelse return false;
    // Moonraker's Origin fallback only extracts unbracketed IPv4 literals.
    const ip = net.IpAddress.parseIp4(host.percent_encoded, 0) catch return false;
    return trusted.isTrusted(ip);
}

/// Build the response header list: always content-type; plus the CORS allow
/// headers (echoing `origin`) when it is permitted. Arena-allocated.
fn buildResponseHeaders(alloc: std.mem.Allocator, cors_domains: []const []const u8, origin: ?[]const u8, auth: ?*const authz.AuthCtx) []const std.http.Header {
    var list: std.ArrayList(std.http.Header) = .empty;
    // 5 base headers + up to 4 CORS headers: one allocation instead of
    // recompaction on every request.
    list.ensureTotalCapacityPrecise(alloc, 9) catch {};
    list.append(alloc, .{ .name = "content-type", .value = "application/json" }) catch |err| {
        std.log.warn("response header assembly failed (content-type): {s}", .{@errorName(err)});
        return &.{};
    };
    // Low-cost hardening on every response: stop MIME sniffing turning a
    // JSON/error body (or an uploaded file served below) into active
    // content, and refuse framing by other origins. No CSP/HSTS: this is a
    // JSON API over often-plain-HTTP LAN sockets, and a CSP would only
    // affect the web UI served by the browser app, not these endpoints.
    // A failed append drops only that header; log so OOM is visible.
    list.append(alloc, .{ .name = "X-Content-Type-Options", .value = "nosniff" }) catch |err|
        std.log.warn("response header assembly failed (X-Content-Type-Options): {s}", .{@errorName(err)});
    list.append(alloc, .{ .name = "X-Frame-Options", .value = "DENY" }) catch |err|
        std.log.warn("response header assembly failed (X-Frame-Options): {s}", .{@errorName(err)});
    list.append(alloc, .{ .name = "Referrer-Policy", .value = "no-referrer" }) catch |err|
        std.log.warn("response header assembly failed (Referrer-Policy): {s}", .{@errorName(err)});
    // ACAO varies by Origin: tell shared caches not to serve one origin's
    // grant to another. Without it a proxy/CDN can cache an allowed
    // reflection (or a missing ACAO) across origins.
    list.append(alloc, .{ .name = "Vary", .value = "Origin" }) catch |err|
        std.log.warn("response header assembly failed (Vary): {s}", .{@errorName(err)});
    if (origin) |o| {
        // Never reflect an Origin carrying CR/LF (or other controls) into a
        // response header value: that is response splitting. std.http would
        // also reject most of these, but refuse before it gets there.
        // One pass: \r and \n are < 0x20, so they are covered here too.
        const origin_clean = blk: {
            for (o) |c| if (c < 0x20 or c == 0x7f) break :blk false;
            break :blk true;
        };
        if (origin_clean and corsOriginAllowed(cors_domains, o, auth, true)) {
            // A wildcard cors_domain must never be combined with credentialed
            // reflection: `Access-Control-Allow-Origin: <any-origin>` plus
            // `Allow-Credentials: true` lets any website read authenticated
            // responses. An origin only a wildcard admits is echoed without
            // credentials so the browser blocks credentialed reads.
            const credentials = corsOriginAllowed(cors_domains, o, auth, false);
            list.append(alloc, .{ .name = "Access-Control-Allow-Origin", .value = o }) catch |err|
                std.log.warn("response header assembly failed (Access-Control-Allow-Origin): {s}", .{@errorName(err)});
            if (credentials) list.append(alloc, .{ .name = "Access-Control-Allow-Credentials", .value = "true" }) catch |err|
                std.log.warn("response header assembly failed (Access-Control-Allow-Credentials): {s}", .{@errorName(err)});
            // Only verbs this server routes (RequestType) plus OPTIONS preflight;
            // advertising PUT promised a verb that always answered 405/404.
            list.append(alloc, .{ .name = "Access-Control-Allow-Methods", .value = "GET, POST, DELETE, OPTIONS" }) catch |err|
                std.log.warn("response header assembly failed (Access-Control-Allow-Methods): {s}", .{@errorName(err)});
            list.append(alloc, .{ .name = "Access-Control-Allow-Headers", .value = "Origin, Accept, Content-Type, X-Requested-With, X-CRSF-Token, Authorization, X-Access-Token, X-Api-Key" }) catch |err|
                std.log.warn("response header assembly failed (Access-Control-Allow-Headers): {s}", .{@errorName(err)});
        }
    }
    return list.items;
}

/// Extract the auth credentials Moonraker recognizes from the request:
///   * JWT: "Authorization: Bearer <t>" / "X-Access-Token" / "?access_token="
///   * Oneshot: "?token="
///   * API key: "X-Api-Key"
/// plus the client headers the transport needs. All returned slices are duped
/// into `alloc` so they survive the body read.
fn extractCreds(req: *std.http.Server.Request, target: []const u8, alloc: std.mem.Allocator) !HttpCreds {
    var creds = HttpCreds{};

    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            // Other schemes (a reverse proxy's Basic credentials) are not ours.
            const bearer = "Bearer ";
            if (std.mem.startsWith(u8, h.value, bearer)) creds.jwt = try alloc.dupe(u8, h.value[bearer.len..]);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-access-token")) {
            if (creds.jwt == null) creds.jwt = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-api-key")) {
            creds.api_key = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-real-ip")) {
            creds.x_real_ip = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-for")) {
            creds.x_forwarded_for = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
            creds.origin = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-origin")) {
            if (creds.origin == null) creds.origin = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            creds.host = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "idempotency-key")) {
            if (h.value.len != 0) creds.idempotency_key = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            creds.content_type = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "range")) {
            creds.range = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "if-range")) {
            creds.if_range = try alloc.dupe(u8, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "if-modified-since")) {
            creds.if_modified_since = try alloc.dupe(u8, h.value);
        }
    }

    // Query params: access_token (JWT) and token (oneshot). An undecodable
    // query carries no credentials; the route reports the bad query.
    const qp = queryParams(alloc, target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidParams => std.json.Value.null,
    };
    if (qp == .object) {
        if (qp.object.get("access_token")) |v| switch (v) {
            .string => |s| if (creds.jwt == null) {
                creds.jwt = s;
            },
            else => {},
        };
        if (qp.object.get("token")) |v| switch (v) {
            .string => |s| creds.oneshot = s,
            else => {},
        };
    }

    return creds;
}

/// Cap for non-upload request bodies, which are buffered and parsed in the
/// request arena (uploads stream to disk instead). Moonraker applies
/// `max_upload_size` (1 GiB) to every body; phobos bounds buffered JSON to
/// 1 MiB because a body costs several times its size once parsed and up to
/// `listener.Listener.max_concurrent_conns` requests run at once.
const max_request_body = 1024 * 1024;

/// Hard upper bound on a single streamed file-upload part. Real gcode is far
/// smaller; this only backstops an unbounded/never-terminating upload body from
/// filling the disk. (Free-space is the practical limit; this bounds the stream.)
const max_upload_bytes = 2 * 1024 * 1024 * 1024;
/// Multipart form fields (root/path) are a few bytes; cap them tight so a giant
/// field value can't balloon the request arena before the file part is reached.
const max_field_bytes = 64 * 1024;
/// Moonraker reads five fields. These caps bound the request arena, since every
/// field value and disposition line stays allocated until the upload ends.
const max_upload_parts = 32;
const max_part_header_lines = 16;
/// RFC 2046 boundary: at most 70 characters, after the leading "--".
const max_boundary_line = 2 + 70;

/// Read the full request body into `alloc`, answering `Expect: 100-continue`.
/// Returns an empty slice when there is no body.
fn readBody(req: *std.http.Server.Request, alloc: std.mem.Allocator) ![]const u8 {
    if (req.head.transfer_encoding == .none and (req.head.content_length orelse 0) == 0) return &.{};
    var rbuf: [16 * 1024]u8 = undefined;
    const reader = req.readerExpectContinue(&rbuf) catch |err| switch (err) {
        error.HttpExpectationFailed => unreachable, // serveConnInner refused it
        error.WriteFailed => return error.WriteFailed,
    };
    return reader.allocRemaining(alloc, .limited(max_request_body));
}

/// True when `content_type` is `media_type` optionally followed by `; params`
/// (case-insensitive on the media type). A missing header is false.
fn contentTypeIs(content_type: ?[]const u8, media_type: []const u8) bool {
    const ct = std.mem.trim(u8, content_type orelse return false, " \t");
    const semi = std.mem.findScalar(u8, ct, ';') orelse ct.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, ct[0..semi], " \t"), media_type);
}

test "contentTypeIs: media type with optional parameters" {
    try std.testing.expect(contentTypeIs("application/json", "application/json"));
    try std.testing.expect(contentTypeIs("Application/JSON; charset=utf-8", "application/json"));
    try std.testing.expect(contentTypeIs(" multipart/form-data ; boundary=x", "multipart/form-data"));
    try std.testing.expect(!contentTypeIs("text/plain", "application/json"));
    try std.testing.expect(!contentTypeIs("application/jsonx", "application/json"));
    try std.testing.expect(!contentTypeIs(null, "application/json"));
}

// --- File manager upload / download / delete wiring ---

/// The reserved named sub-routes under /server/files/ that are handled by the
/// registry, NOT by the dynamic file-serve handler.
const reserved_file_subpaths = [_][]const u8{
    "list",        "roots", "directory", "metadata", "metascan",
    "thumbnails",  "move",  "copy",      "zip",      "upload",
    "delete_file",
};

/// True if `path` is a `/server/files/<root>/<...>` path that should be served
/// as a file (download/delete), i.e. not one of the reserved named sub-routes.
pub fn isFileServePath(path: []const u8) bool {
    const prefix = "/server/files/";
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    const rest = path[prefix.len..];
    if (rest.len == 0) return false;
    // First segment is the root; if there's no '/', it's just "/server/files/x"
    // which must still not collide with a reserved single-segment name.
    const first = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    for (reserved_file_subpaths) |r| {
        if (std.mem.eql(u8, r, first)) return false;
    }
    return true;
}

/// Serve GET (download) / DELETE for /server/files/<root>/<path...>.
fn handleFileServe(
    srv: *Server,
    fctx: *file_manager.FileCtx,
    verb: RequestType,
    path: []const u8,
    alloc: std.mem.Allocator,
) !Response {
    const prefix = "/server/files/";
    const request_path = decodeUriPart(alloc, path[prefix.len..], false) catch |err| return fileErrResponse(alloc, err);

    if (verb == .DELETE) {
        // Delete via the file_manager (runs under the serialized core).
        const result = srv.core.run(srv.io, file_manager.deleteFileImpl, .{ fctx, alloc, request_path }) catch |err| {
            return fileErrResponse(alloc, err);
        };
        const b = try wrapResult(alloc, result);
        return .{ .status = .ok, .body = b };
    }

    // GET: resolve the path and hand it to the transport to stream from disk in
    // fixed-size chunks (constant memory), rather than buffering the whole file
    // in the request arena — large gcode files would otherwise spike RSS by their
    // full size. The streamed body is HTTP-only (serveConnInner); non-streaming
    // consumers of the Response (tests / INTERNAL transport) see an empty body.
    const resolved = file_manager.resolveRequestPath(fctx, alloc, request_path) catch |err| {
        return fileErrResponse(alloc, err);
    };
    // Verify the file exists here so the 404 is correct for ALL consumers, not
    // only the streaming HTTP path (which opens it again — a tiny benign re-open).
    const probe = resolved.openFile(srv.io, alloc) catch |err| {
        if (err == error.Forbidden or err == error.InvalidParams) return fileErrResponse(alloc, err);
        return errorResponse(alloc, .not_found, "File not found");
    };
    probe.close(srv.io);
    return .{ .status = .ok, .body = "", .file_request = resolved };
}

fn fileErrResponse(alloc: std.mem.Allocator, err: anyerror) !Response {
    const reply = try jsonrpc.errorReply(err, .null, alloc);
    return errorResponse(alloc, reply.status, reply.message);
}

/// Lowercase hex SHA-256 of all of `file`.
fn fileSha256(io: Io, file: std.Io.File) ![64]u8 {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buf: [16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositionalAll(io, &buf, offset);
        if (n == 0) return std.fmt.bytesToHex(hash.finalResult(), .lower);
        hash.update(buf[0..n]);
        offset += n;
    }
}

/// `fileSha256` of a staged upload, whose own handle is write-only.
fn stagedSha256(io: Io, staged: *const std.Io.File.Atomic) ![64]u8 {
    const file = try staged.dir.openFile(io, &std.fmt.hex(staged.file_basename_hex), .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    return fileSha256(io, file);
}

/// Response for a failed `streamUntilSeparator`. A write failure is ours (a
/// full disk, or memory for a field), never a malformed form.
fn uploadStreamFailure(err: UploadStreamError) struct { std.http.Status, []const u8 } {
    return switch (err) {
        error.UploadTooLarge => .{ .payload_too_large, "Upload too large" },
        error.MalformedUpload => .{ .bad_request, "Invalid upload form" },
        error.WriteFailed => .{ .internal_server_error, "Write error" },
    };
}

const UploadStreamError = error{ UploadTooLarge, MalformedUpload, WriteFailed };

/// Read from `r` into `out` (or discard, when null) until `sep` is found,
/// consuming `sep`. Holds back at most `sep.len - 1` bytes between reads, so it
/// works in bounded memory regardless of the part size (the whole point — a
/// gcode upload streams to disk instead of buffering). Errors if the stream ends
/// before `sep` (a malformed body).
fn streamUntilSeparator(r: *std.Io.Reader, out: ?*std.Io.Writer, sep: []const u8, max: usize) UploadStreamError!void {
    var consumed: usize = 0;
    while (true) {
        const win = r.peekGreedy(sep.len) catch return error.MalformedUpload;
        if (std.mem.find(u8, win, sep)) |idx| {
            // Cap is enforced on the part content (excludes the separator) so a
            // client can neither fill the disk with a huge file part nor balloon
            // the request arena with a huge form field (CWE-400).
            if (consumed + idx > max) return error.UploadTooLarge;
            if (out) |w| try w.writeAll(win[0..idx]);
            r.toss(idx + sep.len);
            return;
        }
        // No full match in the window; the tail might be a partial `sep`, so keep
        // the last sep.len-1 bytes and flush the rest, then pull more.
        const flush = win.len - (sep.len - 1);
        if (consumed + flush > max) return error.UploadTooLarge;
        consumed += flush;
        if (out) |w| try w.writeAll(win[0..flush]);
        r.toss(flush);
        r.fillMore() catch return error.MalformedUpload;
    }
}

/// Answer an upload with an error. Upload responses never keep the connection
/// alive: the body may be unread past the point of failure.
fn uploadError(req: *std.http.Server.Request, alloc: std.mem.Allocator, headers: []const std.http.Header, status: std.http.Status, message: []const u8) !std.http.Status {
    const body = try errorBody(alloc, @backingInt(status), message);
    try req.respond(body, .{ .status = status, .extra_headers = headers, .keep_alive = false });
    return status;
}

/// Stream a multipart/form-data upload straight from the socket to disk, so a
/// large gcode upload runs in constant memory instead of buffering the whole body
/// in the request arena. Form fields may precede or follow the staged file.
/// Responds to `req` directly and returns the status sent. Auth matches the non-streaming path (unchanged).
fn handleUploadStreaming(
    srv: *Server,
    fctx: *file_manager.FileCtx,
    req: *std.http.Server.Request,
    alloc: std.mem.Allocator,
    headers: []const std.http.Header,
    /// true for the OctoPrint `/api/files/local` slicer-upload endpoint, which
    /// returns the OctoPrint response shape (raw, wrap_result=false) instead of
    /// Moonraker's `{result: ...}`.
    octoprint: bool,
) !std.http.Status {
    const io = srv.io;
    var rbuf: [64 * 1024]u8 = undefined;
    const r = req.readerExpectContinue(&rbuf) catch |err| switch (err) {
        error.HttpExpectationFailed => unreachable, // serveConnInner refused it
        error.WriteFailed => return err,
    };

    // First line is "--<boundary>\r\n"; the inter-part separator is "\r\n--<boundary>".
    const first = r.takeDelimiterInclusive('\n') catch return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
    const boundary_line = std.mem.trimEnd(u8, first, "\r\n");
    // An over-long boundary would make the separator outgrow the read buffer.
    if (!std.mem.startsWith(u8, boundary_line, "--") or boundary_line.len > max_boundary_line) return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
    const part_sep = try alloc.print("\r\n{s}", .{boundary_line});

    var root_field: ?[]const u8 = null;
    var path_field: ?[]const u8 = null;
    var print_requested = false;
    var file_name: ?[]const u8 = null;
    var plate_index: ?[]const u8 = null;
    var checksum: []const u8 = "";
    var upload_parent: ?file_manager.Resolved.Parent = null;
    var staged_destination: ?file_manager.Resolved = null;
    defer if (upload_parent) |*parent| parent.close(io);
    var staged: ?std.Io.File.Atomic = null;
    defer if (staged) |*file| file.deinit(io);

    var parts_seen: usize = 0;
    parts: while (true) {
        parts_seen += 1;
        if (parts_seen > max_upload_parts) return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
        // Part headers: lines until a blank line.
        var disp: ?[]const u8 = null;
        for (0..max_part_header_lines) |_| {
            const line = r.takeDelimiterInclusive('\n') catch return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
            const l = std.mem.trimEnd(u8, line, "\r\n");
            if (l.len == 0) break;
            if (disp == null and std.ascii.startsWithIgnoreCase(l, "content-disposition:")) disp = try alloc.dupe(u8, l);
        } else return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
        const cd = disp orelse return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");

        const upload_filename = extractUploadFilename(alloc, cd) catch
            return uploadError(req, alloc, headers, .bad_request, "Invalid upload filename encoding");
        if (upload_filename) |filename| {
            if (file_name != null) return uploadError(req, alloc, headers, .bad_request, "Only one upload file is permitted");
            file_name = try alloc.dupe(u8, filename);
            // File part: resolve the destination from the fields seen so far and
            // stream its content straight to disk.
            const root_name = root_field orelse "gcodes";
            const req_path = if (path_field) |p|
                try alloc.print("{s}/{s}/{s}", .{ root_name, std.mem.trim(u8, p, "/"), filename })
            else
                try alloc.print("{s}/{s}", .{ root_name, filename });
            const res = file_manager.resolveRequestPath(fctx, alloc, req_path) catch
                return uploadError(req, alloc, headers, .bad_request, "Invalid upload path");
            staged_destination = res;
            if (!res.root.full_access or res.rel.len == 0) return uploadError(req, alloc, headers, .bad_request, "Invalid upload path");
            upload_parent = res.parent(io, alloc, .{ .make_path = true }) catch return uploadError(req, alloc, headers, .bad_request, "Invalid upload path");
            staged = upload_parent.?.dir.createFileAtomic(io, upload_parent.?.name, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return uploadError(req, alloc, headers, .internal_server_error, "Write error");
            var wbuf2: [32 * 1024]u8 = undefined;
            var fw = staged.?.file.writer(io, &wbuf2);
            streamUntilSeparator(r, &fw.interface, part_sep, max_upload_bytes) catch |err| {
                const status, const message = uploadStreamFailure(err);
                return uploadError(req, alloc, headers, status, message);
            };
            fw.interface.flush() catch return uploadError(req, alloc, headers, .internal_server_error, "Write error");
            staged.?.file.sync(io) catch return uploadError(req, alloc, headers, .internal_server_error, "Write error");
        } else if (extractDispositionField(cd, "name")) |n| {
            // Small field value. Print/select fields may follow the file part.
            var vb: std.Io.Writer.Allocating = .init(alloc);
            streamUntilSeparator(r, &vb.writer, part_sep, max_field_bytes) catch |err| {
                const status, const message = uploadStreamFailure(err);
                return uploadError(req, alloc, headers, status, message);
            };
            if (std.mem.eql(u8, n, "root")) {
                root_field = vb.written();
            } else if (std.mem.eql(u8, n, "path")) {
                path_field = vb.written();
            } else if (std.mem.eql(u8, n, "plateindex")) {
                plate_index = vb.written();
            } else if (std.mem.eql(u8, n, "checksum")) {
                checksum = vb.written();
            } else if (std.mem.eql(u8, n, "print")) {
                var params: std.json.ObjectMap = .empty;
                try params.put(alloc, "print", .{ .string = vb.written() });
                print_requested = @import("../json/params.zig").required(bool, .{ .object = params }, "print") catch
                    return uploadError(req, alloc, headers, .bad_request, "Invalid print argument");
            }
        } else {
            // Unknown field: discard, but still bound it so it can't run forever.
            streamUntilSeparator(r, null, part_sep, max_field_bytes) catch |err| {
                const status, const message = uploadStreamFailure(err);
                return uploadError(req, alloc, headers, status, message);
            };
        }

        // After the separator: "--" terminates the body; otherwise "\r\n" then the next part.
        const lead = r.peek(2) catch return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
        if (lead[0] == '-' and lead[1] == '-') break :parts;
        if (!std.mem.eql(u8, lead, "\r\n")) return uploadError(req, alloc, headers, .bad_request, "Invalid upload form");
        r.toss(2);
    }

    const filename = file_name orelse return uploadError(req, alloc, headers, .bad_request, "No file name specified in upload form");
    // The field may follow the file, so hash the staged copy, and only on request.
    if (checksum.len != 0) {
        const actual = stagedSha256(io, &staged.?) catch |err| {
            std.log.warn("upload checksum read failed ({s})", .{@errorName(err)});
            return uploadError(req, alloc, headers, .internal_server_error, "Read error");
        };
        if (!std.ascii.eqlIgnoreCase(&actual, checksum)) {
            const message = try alloc.print("File checksum mismatch: expected {f}, calculated {s}", .{ std.ascii.hexEscape(checksum[0..@min(checksum.len, 64)], .lower), &actual });
            return uploadError(req, alloc, headers, .unprocessable_entity, message);
        }
    }
    const res = file_manager.finishUpload(fctx, alloc, &staged.?, staged_destination.?, root_field orelse "gcodes", path_field orelse "", filename, plate_index) catch |err| {
        if (err == error.FileInUse or err == error.Forbidden) {
            return uploadError(req, alloc, headers, .forbidden, if (err == error.FileInUse) "File currently in use" else "Path forbidden");
        }
        // A traversal/escape or unknown root is the client's bad path (400 +
        // the same message the sibling resolve calls above use), not a 400
        // whose body is the raw Zig error name. Everything else is an
        // internal write failure: surface a stable message, never @errorName.
        if (err == error.InvalidParams) return uploadError(req, alloc, headers, .bad_request, "Invalid upload path");
        if (err == error.UploadChanged) {
            return uploadError(req, alloc, headers, .conflict, "Upload storage changed during upload");
        }
        // Packaged (.gcode.3mf) extraction failures are caused by the
        // uploaded bytes or the `plateindex` field, so they take a client
        // status/message rather than the generic "Write error" below —
        // ArchiveTooLarge is 413, the rest 400, malformed-zip errors from
        // std.zip included. errorReply maps the named extraction errors;
        // the std.zip parse errors it does not know are still the client's
        // bad archive, never a server write failure.
        if (err == error.ZipNoEndRecord or err == error.ZipInvalid or err == error.ZipTruncated or
            err == error.ZipBadCdOffset or err == error.ZipBadCd64Size or err == error.ZipBadDirectorySize or
            err == error.ZipCdOversized or err == error.ZipCdUndersized or err == error.ZipBadFilename or
            err == error.ZipFilenameHasBackslash or err == error.ZipBadExtraFieldSize or
            err == error.ZipBadFileOffset or err == error.ZipMismatchVersionNeeded or
            err == error.ZipMismatchFlags or err == error.ZipMismatchCrc32 or err == error.ZipMismatchCompLen or
            err == error.ZipMismatchUncompLen or err == error.ZipMismatchFilenameLen or
            err == error.ZipDecompressTruncated or err == error.UnsupportedCompressionMethod or
            err == error.ZipEncryptionUnsupported or err == error.ZipMultiDiskUnsupported or
            err == error.EndOfStream)
        {
            return uploadError(req, alloc, headers, .bad_request, "Invalid archive");
        }
        {
            const reply = try jsonrpc.errorReply(err, .null, alloc);
            const code: u32 = @backingInt(reply.status);
            if (code >= 400 and code < 500 and err != error.InvalidParams) {
                return uploadError(req, alloc, headers, reply.status, reply.message);
            }
        }
        std.log.warn("finishUpload failed: {s}", .{@errorName(err)});
        return uploadError(req, alloc, headers, .internal_server_error, "Write error");
    };
    const packaged = fctx.print_config.profile == .forge_x and std.mem.eql(u8, root_field orelse "gcodes", "gcodes") and @import("../components/gcode_3mf.zig").isPackaged(filename);
    if (packaged) {
        if (print_requested) fctx.promptUpload(alloc, "stage", filename, "Starting print...");
        fctx.promptUpload(alloc, "close", filename, "");
    }
    // notify_filelist_changed + result build run under Core (emitLocked assumes it).
    const result = srv.core.run(io, file_manager.buildUploadResult, .{ fctx, alloc, res, print_requested }) catch |err| {
        std.log.warn("upload '{s}' post-write failed: {s}", .{ filename, @errorName(err) });
        return uploadError(req, alloc, headers, .internal_server_error, "Write error");
    };
    if (packaged and print_requested and !result.object.get("print_started").?.bool and !result.object.get("print_queued").?.bool)
        fctx.promptUpload(alloc, "failed", filename, "Print did not start. The file was saved.");
    if (octoprint) {
        // OctoPrint upload response (wrap_result=false): slicers ("Upload to
        // OctoPrint") expect { files: { local: { name, path, origin } }, done }.
        const name = std.Io.Dir.path.basename(res.rel);
        var local: std.json.ObjectMap = .empty;
        try local.put(alloc, "name", .{ .string = name });
        try local.put(alloc, "path", .{ .string = res.rel });
        try local.put(alloc, "origin", .{ .string = "local" });
        var files: std.json.ObjectMap = .empty;
        try files.put(alloc, "local", .{ .object = local });
        var out: std.json.ObjectMap = .empty;
        try out.put(alloc, "files", .{ .object = files });
        try out.put(alloc, "done", .{ .bool = true });
        const ov: std.json.Value = .{ .object = out };
        const ob = try std.json.Stringify.valueAlloc(alloc, ov, .{});
        try req.respond(ob, .{ .status = .ok, .extra_headers = headers, .keep_alive = false });
        return .ok;
    }
    const b = try wrapResult(alloc, result);
    try req.respond(b, .{ .status = .ok, .extra_headers = headers, .keep_alive = false });
    return .ok;
}

/// Extract a `key="value"` parameter from a Content-Disposition header block.
fn extractDispositionField(headers: []const u8, key: []const u8) ?[]const u8 {
    var search_buf: [80]u8 = undefined;
    if (key.len + 2 > search_buf.len) return null;
    const needle = std.mem.print(&search_buf, "{s}=\"", .{key}) catch return null;
    const idx = std.mem.find(u8, headers, needle) orelse return null;
    const start = idx + needle.len;
    const end = std.mem.findScalarPos(u8, headers, start, '"') orelse return null;
    return headers[start..end];
}

/// RFC 5987 `filename*` value: `charset'lang'percent-encoded`.
/// Only UTF-8 is accepted; other charsets and malformed values yield
/// null so the caller falls back to plain `filename`.
fn extractDispositionFieldStar(alloc: std.mem.Allocator, headers: []const u8) ?[]const u8 {
    // filename* is normally an unquoted token; accept a quoted form too.
    const raw = blk: {
        if (extractDispositionField(headers, "filename*")) |quoted| break :blk quoted;
        const idx = std.mem.findPos(u8, headers, 0, "filename*=") orelse return null;
        const start = idx + "filename*=".len;
        const end = std.mem.findAnyPos(u8, headers, start, "; \t\r\n\"") orelse headers.len;
        break :blk headers[start..end];
    };
    const q1 = std.mem.findScalar(u8, raw, 0x27) orelse return null;
    const rest = raw[q1 + 1 ..];
    const q2 = std.mem.findScalar(u8, rest, 0x27) orelse return null;
    const charset = raw[0..q1];
    if (!std.ascii.eqlIgnoreCase(charset, "utf-8") and !std.ascii.eqlIgnoreCase(charset, "utf8")) return null;
    const encoded = rest[q2 + 1 ..];
    const decoded = (std.Uri.Component{ .percent_encoded = encoded }).toRawMaybeAlloc(alloc) catch return null;
    if (!std.unicode.utf8ValidateSlice(decoded)) {
        // toRawMaybeAlloc may have allocated; free only owned storage.
        if (decoded.ptr != encoded.ptr) alloc.free(decoded);
        return null;
    }
    return decoded;
}

/// Upload filename from a Content-Disposition header: RFC 5987 `filename*`
/// first, then plain `filename`. The plain form is raw header bytes with
/// no declared encoding; only valid UTF-8 is accepted, matching the
/// `filename*` rule. Returns error.InvalidParams when a plain `filename`
/// is present but not valid UTF-8 (e.g. a latin-1 `caf\xe9.gcode`): such a
/// name would create a file skipped by every listing (see
/// file_manager.RootWalker) and stringified as a byte array in JSON, so
/// the upload succeeded yet was unreachable. Callers reject the upload
/// instead of treating the part as a plain form field.
fn extractUploadFilename(alloc: std.mem.Allocator, headers: []const u8) error{InvalidParams}!?[]const u8 {
    if (extractDispositionFieldStar(alloc, headers)) |star| return star;
    const plain = extractDispositionField(headers, "filename") orelse return null;
    if (!std.unicode.utf8ValidateSlice(plain)) return error.InvalidParams;
    return plain;
}

// --- tests ---------------------------------------------------------------

const methods = @import("../server/methods.zig");

test "streamUntilSeparator: extracts content before the separator and consumes it" {
    const a = std.testing.allocator;
    const sep = "\r\n--BOUNDARY";
    var rdr = std.Io.Reader.fixed("FILEDATA" ++ sep ++ "TRAILING");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try streamUntilSeparator(&rdr, &out.writer, sep, max_upload_bytes);
    try std.testing.expectEqualStrings("FILEDATA", out.written());
    // The separator is consumed; the trailing bytes remain.
    const rest = try rdr.peekGreedy(1);
    try std.testing.expectEqualStrings("TRAILING", rest);
}

test "streamUntilSeparator: binary content with near-boundary bytes is not split early" {
    const a = std.testing.allocator;
    const sep = "\r\n--BOUNDARY";
    // Content contains a *partial* boundary ("\r\n--X") and a stray CRLF that must
    // NOT be mistaken for the real separator.
    const content = "line1\r\n--X\r\nstill data";
    var rdr = std.Io.Reader.fixed(content ++ sep);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try streamUntilSeparator(&rdr, &out.writer, sep, max_upload_bytes);
    try std.testing.expectEqualStrings(content, out.written());
}

test "streamUntilSeparator: empty content (separator at start)" {
    const a = std.testing.allocator;
    const sep = "\r\n--BOUNDARY";
    var rdr = std.Io.Reader.fixed(sep ++ "rest");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try streamUntilSeparator(&rdr, &out.writer, sep, max_upload_bytes);
    try std.testing.expectEqualStrings("", out.written());
}

test "streamUntilSeparator: missing separator errors (malformed body)" {
    var rdr = std.Io.Reader.fixed("data with no boundary at all");
    try std.testing.expectError(error.MalformedUpload, streamUntilSeparator(&rdr, null, "\r\n--BOUNDARY", max_upload_bytes));
}

test "streamUntilSeparator: discards body when out is null and still consumes the separator" {
    const sep = "\r\n--B";
    var rdr = std.Io.Reader.fixed("ignored field value" ++ sep ++ "next");
    try streamUntilSeparator(&rdr, null, sep, max_upload_bytes);
    const rest = try rdr.peekGreedy(1);
    try std.testing.expectEqualStrings("next", rest);
}

test "streamUntilSeparator: content exceeding the cap returns UploadTooLarge" {
    const a = std.testing.allocator;
    const sep = "\r\n--B";
    var rdr = std.Io.Reader.fixed("0123456789" ++ sep);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    // Cap of 5 < 10 bytes of content before the separator.
    try std.testing.expectError(error.UploadTooLarge, streamUntilSeparator(&rdr, &out.writer, sep, 5));
}

test "streamUntilSeparator: a failed write is a server error, not a malformed form" {
    const sep = "\r\n--B";
    var rdr = std.Io.Reader.fixed("0123456789" ++ sep);
    var full: [4]u8 = undefined;
    var out = std.Io.Writer.fixed(&full);
    try std.testing.expectError(error.WriteFailed, streamUntilSeparator(&rdr, &out, sep, 64));
    try std.testing.expectEqual(std.http.Status.internal_server_error, uploadStreamFailure(error.WriteFailed)[0]);
    try std.testing.expectEqual(std.http.Status.bad_request, uploadStreamFailure(error.MalformedUpload)[0]);
    try std.testing.expectEqual(std.http.Status.payload_too_large, uploadStreamFailure(error.UploadTooLarge)[0]);
}

test "streamUntilSeparator: content exactly at the cap is allowed" {
    const a = std.testing.allocator;
    const sep = "\r\n--B";
    var rdr = std.Io.Reader.fixed("01234" ++ sep);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try streamUntilSeparator(&rdr, &out.writer, sep, 5);
    try std.testing.expectEqualStrings("01234", out.written());
}

test "fuzz streamUntilSeparator: arbitrary body + separator never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var body_buf: [256]u8 = undefined;
            const blen = smith.valueRangeAtMostWithHash(u32, 0, body_buf.len, 1);
            smith.bytesWithHash(body_buf[0..blen], 2);
            var sep_buf: [8]u8 = undefined;
            const slen = smith.valueRangeAtMostWithHash(u32, 1, sep_buf.len, 3);
            smith.bytesWithHash(sep_buf[0..slen], 4);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            var rdr = std.Io.Reader.fixed(body_buf[0..blen]);
            var out: std.Io.Writer.Allocating = .init(arena.allocator());
            // Must return one of the typed errors or succeed — never panic, never
            // write past the separator, never over-read.
            _ = streamUntilSeparator(&rdr, &out.writer, sep_buf[0..slen], max_field_bytes) catch {};
        }
    }.run, .{});
}

test "extractDispositionFieldStar: RFC5987 UTF-8 filename, fallback otherwise" {
    const a = std.testing.allocator;
    const cd = "Content-Disposition: form-data; name=\"file\"; filename*=UTF-8''caf%C3%A9-%F0%9F%98%80.gcode";
    const decoded = extractDispositionFieldStar(a, cd).?;
    defer if (decoded.ptr != cd.ptr) a.free(decoded);
    try std.testing.expectEqualStrings("caf\xc3\xa9-\xf0\x9f\x98\x80.gcode", decoded);
    // Non-UTF-8 charset rejected (caller falls back to plain filename).
    try std.testing.expect(extractDispositionFieldStar(a, "filename*=ISO-8859-1''caf%E9.gcode") == null);
    // Malformed (no quotes / bad percent) rejected.
    try std.testing.expect(extractDispositionFieldStar(a, "filename*=UTF-8caf.gcode") == null);
    try std.testing.expect(extractDispositionFieldStar(a, "filename*=UTF-8''caf%FF.gcode") == null);
    // Language tag tolerated; plain filename still parses alongside.
    try std.testing.expectEqualStrings("x.gcode", extractDispositionFieldStar(a, "filename*=utf-8'en'x.gcode").?);
    try std.testing.expectEqualStrings("a b.gcode", extractDispositionField("filename=\"a b.gcode\"", "filename").?);
}

test "extractUploadFilename: plain filename rules and invalid UTF-8 rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Valid UTF-8 plain filename passes through.
    try std.testing.expectEqualStrings("caf\xc3\xa9.gcode", (try extractUploadFilename(a, "filename=\"caf\xc3\xa9.gcode\"")).?);
    // Latin-1 byte 0xE9 alone is invalid UTF-8: rejected, not stored raw.
    try std.testing.expectError(error.InvalidParams, extractUploadFilename(a, "filename=\"caf\xe9.gcode\""));
    // No filename at all: null (plain form field), not an error.
    try std.testing.expect((try extractUploadFilename(a, "name=\"root\"")) == null);
    // RFC 5987 star still wins over an invalid plain filename.
    try std.testing.expectEqualStrings("ok.gcode", (try extractUploadFilename(a, "filename=\"caf\xe9.gcode\"; filename*=UTF-8''ok.gcode")).?);
}

test "extractDispositionField: parses filename and name, handles missing/oversized" {
    const cd = "Content-Disposition: form-data; name=\"file\"; filename=\"a b.gcode\"";
    try std.testing.expectEqualStrings("a b.gcode", extractDispositionField(cd, "filename").?);
    try std.testing.expectEqualStrings("file", extractDispositionField(cd, "name").?);
    // Missing key → null.
    try std.testing.expect(extractDispositionField(cd, "charset") == null);
    // Unterminated quote → null (no closing ").
    try std.testing.expect(extractDispositionField("name=\"unterminated", "name") == null);
    // Key longer than the search buffer → null, no overflow.
    const long_key: [64]u8 = @splat('x');
    try std.testing.expect(extractDispositionField(cd, &long_key) == null);
    // Empty value is valid and returns "".
    try std.testing.expectEqualStrings("", extractDispositionField("name=\"\"", "name").?);
}

test "fuzz extractDispositionField: arbitrary header bytes never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var hdr: [256]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u32, 0, hdr.len, 1);
            smith.bytesWithHash(hdr[0..n], 2);
            // Any returned slice must lie within the input header bytes.
            inline for (.{ "filename", "name", "charset" }) |key| {
                if (extractDispositionField(hdr[0..n], key)) |v| {
                    const base = @intFromPtr(hdr[0..n].ptr);
                    const vp = @intFromPtr(v.ptr);
                    try std.testing.expect(vp >= base and vp + v.len <= base + n);
                }
            }
        }
    }.run, .{});
}

test "fuzz extractDispositionFieldStar: arbitrary RFC5987 filename star yields valid UTF-8 or null" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = std.testing.allocator;
            const prefix = "Content-Disposition: form-data; name=\"file\"; filename*=";
            var hdr: [256]u8 = undefined;
            @memcpy(hdr[0..prefix.len], prefix);
            const tail_len = smith.valueRangeAtMostWithHash(u32, 0, hdr.len - prefix.len, 1);
            smith.bytesWithHash(hdr[prefix.len .. prefix.len + tail_len], 2);
            if (smith.valueWithHash(u8, 3) % 2 == 0 and tail_len + 8 < hdr.len - prefix.len) {
                const cs = "UTF-8\'\'";
                @memcpy(hdr[prefix.len + tail_len ..][0..cs.len], cs);
                const total = prefix.len + tail_len + cs.len;
                const decoded = extractDispositionFieldStar(a, hdr[0..total]) orelse return;
                defer if (decoded.ptr != hdr[0..].ptr) a.free(decoded);
                try std.testing.expect(std.unicode.utf8ValidateSlice(decoded));
                return;
            }
            const decoded = extractDispositionFieldStar(a, hdr[0 .. prefix.len + tail_len]) orelse return;
            defer if (decoded.ptr != hdr[0..].ptr) a.free(decoded);
            try std.testing.expect(std.unicode.utf8ValidateSlice(decoded));
            try std.testing.expect(decoded.len <= tail_len);
        }
    }.run, .{});
}

fn buildTestServer(alloc: std.mem.Allocator, io: Io, core: *Core, d: *jsonrpc.Dispatcher, reg: *Registry, info: *methods.ServerInfo) !Server {
    d.* = jsonrpc.Dispatcher.init(alloc);
    reg.* = Registry.init(alloc, d);
    info.* = .{};
    try methods.registerCore(reg, info);
    return Server{ .io = io, .core = core, .reg = reg, .dispatcher = d };
}

test "pathOf strips query and fragment" {
    try std.testing.expectEqualStrings("/server/info", pathOf("/server/info"));
    try std.testing.expectEqualStrings("/server/info", pathOf("/server/info?raw=true"));
    try std.testing.expectEqualStrings("/server/info", pathOf("/server/info#frag"));
}

test "queryParams parses key/value pairs into a string-valued object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect((try queryParams(a, "/server/info")) == .null);

    const v = try queryParams(a, "/server/info?raw=true&n=2");
    const o = v.object;
    try std.testing.expectEqualStrings("true", o.get("raw").?.string);
    try std.testing.expectEqualStrings("2", o.get("n").?.string);

    const encoded = try queryParams(a, "/printer/objects/query?temperature_sensor+tvocValue=temperature&file=hello%20%2B%25.gcode&%E9%87%8D=%E9%87%8F");
    try std.testing.expectEqualStrings("temperature", encoded.object.get("temperature_sensor tvocValue").?.string);
    try std.testing.expectEqualStrings("hello +%.gcode", encoded.object.get("file").?.string);
    try std.testing.expectEqualStrings("量", encoded.object.get("重").?.string);
}

test "addQueryArgs: type hints convert and transport arguments are dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.json.ObjectMap = .empty;
    try addQueryArgs(a, &args, "/x?i:int=7&bad:int=7x&f:float=1.5&n:float=nan&t:bool=True&z:bool=1&j:json=%7B%22k%22:%5B1%5D%7D&bj:json=%7B&u:what=v&p=q&_=1&token=t&access_token=a&connection_id=3", true);
    const out = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = args }, .{});
    try std.testing.expectEqualStrings(
        \\{"i":7,"bad":"7x","f":1.5,"n":"nan","t":true,"z":false,"j":{"k":[1]},"bj":"{","u":"v","p":"q"}
    , out);
    // Klipper object names keep their colon.
    args = .empty;
    try addQueryArgs(a, &args, "/x?sensor%20a:int=temperature", false);
    try std.testing.expectEqualStrings("temperature", args.get("sensor a:int").?.string);
}

test "fuzz addQueryArgs: arbitrary queries convert or are refused" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var value: [24]u8 = undefined;
            smith.bytesWithHash(&value, 0);
            const hint = ([_][]const u8{ "int", "float", "bool", "json", "" })[smith.valueRangeAtMostWithHash(u8, 0, 4, 1)];
            const target = try arena.allocator().print("?k:{s}={s}", .{ hint, value });
            var args: std.json.ObjectMap = .empty;
            addQueryArgs(arena.allocator(), &args, target, true) catch |err| return try std.testing.expectEqual(error.InvalidParams, err);
            for (excluded_args) |name| try std.testing.expect(args.get(name) == null);
        }
    }.run, .{});
}

test "handleParsed: query arguments reach a handler beside a JSON body" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const stored = try ts.postJson(alloc, "/server/database/item?namespace=merge&key=from_query&value=1",
        \\{"key":"from_body","value":{"n":2}}
    );
    defer alloc.free(stored);
    const item = try ts.get(alloc, "/server/database/item?namespace=merge&key=from_body");
    defer alloc.free(item);
    try std.testing.expect(std.mem.find(u8, item, "{\"n\":2}") != null);
}

test "handleParsed: GET /server/info wraps result with klippy_connected false" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try handleParsed(&srv, .HTTP, .GET, "/server/info", "", .{}, arena.allocator());
    try std.testing.expectEqual(std.http.Status.ok, resp.status);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"result\"") != null);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"klippy_connected\":false") != null);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"api_version_string\":\"1.5.0\"") != null);
}

test "handleParsed: GET /server/config present" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try handleParsed(&srv, .HTTP, .GET, "/server/config", "", .{}, arena.allocator());
    try std.testing.expectEqual(std.http.Status.ok, resp.status);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"result\"") != null);
    try std.testing.expect(std.mem.find(u8, resp.body, "\"config\"") != null);
}

test "handleParsed: POST /server/jsonrpc returns raw envelope matching REST" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const rpc = try handleParsed(&srv, .HTTP, .POST, jsonrpc_path,
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
    , .{}, a);
    try std.testing.expectEqual(std.http.Status.ok, rpc.status);

    // The JSON-RPC result payload must equal the REST result payload.
    const rest = try handleParsed(&srv, .HTTP, .GET, "/server/info", "", .{}, a);

    const rpc_parsed = try std.json.parseFromSlice(std.json.Value, a, rpc.body, .{});
    const rest_parsed = try std.json.parseFromSlice(std.json.Value, a, rest.body, .{});
    const rpc_result = rpc_parsed.value.object.get("result").?;
    const rest_result = rest_parsed.value.object.get("result").?;

    const rpc_s = try std.json.Stringify.valueAlloc(a, rpc_result, .{});
    const rest_s = try std.json.Stringify.valueAlloc(a, rest_result, .{});
    try std.testing.expectEqualStrings(rest_s, rpc_s);
}

test "handleParsed: websocket-only route is 404 over HTTP" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    const wsOnly = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return error.WsOnlyMethod;
        }
    }.f;
    try srv.reg.registerEndpoint(
        .{ .path = "/server/websocket/id", .methods = &.{.GET}, .transports = &.{.WEBSOCKET} },
        @ptrCast(&info),
        wsOnly,
    );
    try srv.reg.registerEndpoint(
        .{ .path = "/server/connection/identify", .methods = &.{.POST}, .transports = &.{.WEBSOCKET} },
        @ptrCast(&info),
        wsOnly,
    );

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const resp = try handleParsed(&srv, .HTTP, .GET, "/server/websocket/id", "", .{}, arena.allocator());
    try std.testing.expectEqual(std.http.Status.not_found, resp.status);
    inline for (.{ RequestType.GET, RequestType.POST, RequestType.DELETE }) |verb| {
        const wrong_verb = try handleParsed(&srv, .HTTP, verb, "/server/connection/identify", "", .{}, arena.allocator());
        try std.testing.expectEqual(std.http.Status.not_found, wrong_verb.status);
    }
}

test "handleParsed: handler 429 carries Retry-After only with an honest delay" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();
    const throttle = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return error.TooManyAttempts;
        }
    }.f;
    const queue_full = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return error.TooManyJobs;
        }
    }.f;
    try srv.reg.registerEndpoint(.{ .path = "/access/login", .methods = &.{.POST} }, @ptrCast(&info), throttle);
    try srv.reg.registerEndpoint(.{ .path = "/server/job_queue/post", .methods = &.{.POST} }, @ptrCast(&info), queue_full);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const login = try handleParsed(&srv, .HTTP, .POST, "/access/login", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.too_many_requests, login.status);
    try std.testing.expectEqualStrings("300", login.retry_after.?);
    const job = try handleParsed(&srv, .HTTP, .POST, "/server/job_queue/post", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.too_many_requests, job.status);
    try std.testing.expect(job.retry_after == null);
}

test "handleParsed: wrong verb on known path is 405 (exact, pattern, and unsupported verb)" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const wrong = try handleParsed(&srv, .HTTP, .POST, "/server/info", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, wrong.status);
    const wrong_parsed = try std.json.parseFromSlice(std.json.Value, a, wrong.body, .{});
    try std.testing.expectEqual(@as(i64, 405), wrong_parsed.value.object.get("error").?.object.get("code").?.integer);
    // RFC 9110 §15.5.6: the 405 carries an Allow header naming exactly the
    // verbs served (plus OPTIONS preflight), not the global CORS list.
    try std.testing.expect(wrong.allow != null);
    try std.testing.expectEqualStrings("GET, OPTIONS", wrong.allow.?);
    const put_known = try handleParsed(&srv, .HTTP, null, "/server/info", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, put_known.status);
    try std.testing.expectEqualStrings("GET, OPTIONS", put_known.allow.?);
    const put_unknown = try handleParsed(&srv, .HTTP, null, "/does/not/exist", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.not_found, put_unknown.status);
    // Pattern route with a supported-but-wrong verb: register a DELETE-only
    // pattern, then GET it — must be 405 via the pattern lookup, not 404.
    const pat = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return .null;
        }
    }.f;
    try srv.reg.registerEndpoint(
        .{ .path = "/server/files/(?P<root>.+)", .methods = &.{.DELETE} },
        @ptrCast(&info),
        pat,
    );
    const wrong_pattern = try handleParsed(&srv, .HTTP, .GET, "/server/files/gcodes", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, wrong_pattern.status);
    try std.testing.expectEqualStrings("DELETE, OPTIONS", wrong_pattern.allow.?);
    const put_pattern = try handleParsed(&srv, .HTTP, null, "/server/files/gcodes", "", .{}, a);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, put_pattern.status);
    try std.testing.expectEqualStrings("DELETE, OPTIONS", put_pattern.allow.?);
}

test "handleParsed: malformed JSON body is 400, not silently discarded" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const post_h = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return .null;
        }
    }.f;
    try srv.reg.registerEndpoint(.{ .path = "/server/echo", .methods = &.{.POST} }, @ptrCast(&info), post_h);
    const garbage = try handleParsed(&srv, .HTTP, .POST, "/server/echo", "%zz", .{}, a);
    try std.testing.expectEqual(std.http.Status.bad_request, garbage.status);
    try std.testing.expect(std.mem.find(u8, garbage.body, "Invalid params") != null);
    const array_body = try handleParsed(&srv, .HTTP, .POST, "/server/echo", "[1,2]", .{}, a);
    try std.testing.expectEqual(std.http.Status.bad_request, array_body.status);
    const form_body = try handleParsed(&srv, .HTTP, .POST, "/server/echo?x=1", "foo=bar&baz=2", .{}, a);
    try std.testing.expectEqual(std.http.Status.ok, form_body.status);
}

test "handleParsed: unknown route is 404 with Moonraker error shape" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try handleParsed(&srv, .HTTP, .GET, "/does/not/exist", "", .{}, arena.allocator());
    try std.testing.expectEqual(std.http.Status.not_found, resp.status);

    const p = try std.json.parseFromSlice(std.json.Value, arena.allocator(), resp.body, .{});
    const err = p.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, 404), err.get("code").?.integer);
    try std.testing.expectEqualStrings("Not Found", err.get("message").?.string);
}

test "allowedMethodsForPath: HTTP verbs only, WS-only route is empty, multi-verb lists all" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();
    try std.testing.expectEqualStrings("GET, OPTIONS", allowedMethodsForPath(&srv, "/server/info").slice());
    try std.testing.expectEqualStrings("", allowedMethodsForPath(&srv, "/does/not/exist").slice());
    const wsOnly = struct {
        fn f(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return .null;
        }
    }.f;
    try srv.reg.registerEndpoint(
        .{ .path = "/server/websocket/id", .methods = &.{.GET}, .transports = &.{.WEBSOCKET} },
        @ptrCast(&info),
        wsOnly,
    );
    try std.testing.expectEqualStrings("", allowedMethodsForPath(&srv, "/server/websocket/id").slice());
    try srv.reg.registerEndpoint(
        .{ .path = "/server/multi", .methods = &.{ .DELETE, .POST, .GET } },
        @ptrCast(&info),
        wsOnly,
    );
    try std.testing.expectEqualStrings("GET, POST, DELETE, OPTIONS", allowedMethodsForPath(&srv, "/server/multi").slice());
}

test "corsOriginAllowed: wildcard, exact, subdomain, host" {
    const star = [_][]const u8{"*"};
    try std.testing.expect(corsOriginAllowed(&star, "http://anything.com", null, true));
    const exact = [_][]const u8{"http://app.example.com"};
    try std.testing.expect(corsOriginAllowed(&exact, "http://app.example.com", null, true));
    try std.testing.expect(!corsOriginAllowed(&exact, "http://evil.com", null, true));
    const sub = [_][]const u8{"*.local"};
    try std.testing.expect(corsOriginAllowed(&sub, "http://printer.local", null, true));
    try std.testing.expect(!corsOriginAllowed(&sub, "http://printer.remote", null, true));
    const host = [_][]const u8{"192.168.0.150:7199"};
    try std.testing.expect(corsOriginAllowed(&host, "http://192.168.0.150:7199", null, true));
    // Empty origin / empty list never allowed.
    try std.testing.expect(!corsOriginAllowed(&star, "", null, true));
    try std.testing.expect(!corsOriginAllowed(&.{}, "http://x", null, true));
}

test "buildResponseHeaders: CORS headers only when origin allowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const allow = [_][]const u8{"*"};
    const h1 = buildResponseHeaders(a, &allow, "http://ui.example", null);
    var has_acao = false;
    for (h1) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Origin")) {
        has_acao = true;
        try std.testing.expectEqualStrings("http://ui.example", h.value);
    };
    try std.testing.expect(has_acao);
    // No origin / no cors config → just content-type, no ACAO.
    const h2 = buildResponseHeaders(a, &.{}, "http://ui.example", null);
    for (h2) |h| try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Origin"));
    // Wildcard origin: reflected ACAO but no credentials grant.
    var star_has_creds = false;
    for (h1) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Credentials")) {
        star_has_creds = true;
    };
    try std.testing.expect(!star_has_creds);
    // Explicit origin keeps the credentials grant.
    const exact = [_][]const u8{"http://ui.example"};
    const h3 = buildResponseHeaders(a, &exact, "http://ui.example", null);
    var exact_has_creds = false;
    for (h3) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Credentials")) {
        exact_has_creds = true;
        try std.testing.expectEqualStrings("true", h.value);
    };
    try std.testing.expect(exact_has_creds);
    // CR/LF in Origin is never reflected (response splitting).
    const h4 = buildResponseHeaders(a, &allow, "http://ui.example\r\nX-Injected: 1", null);
    for (h4) |h| try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Origin"));
    // Hardening headers ride on every response, CORS or not.
    var nosniff = false;
    var framed = false;
    var varied = false;
    for (h2) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "X-Content-Type-Options") and std.mem.eql(u8, h.value, "nosniff")) nosniff = true;
        if (std.ascii.eqlIgnoreCase(h.name, "X-Frame-Options") and std.mem.eql(u8, h.value, "DENY")) framed = true;
        if (std.ascii.eqlIgnoreCase(h.name, "Vary") and std.mem.eql(u8, h.value, "Origin")) varied = true;
    }
    try std.testing.expect(nosniff and framed and varied);
}

test "CORS responses and WebSocket upgrades accept trusted Origin IPs only with configured domains" {
    const alloc = std.testing.allocator;
    const TestServer = @import("../testutil/server.zig").TestServer;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |configured| {
        try tmp.dir.writeFile(io, .{ .sub_path = "cors.cfg", .data = if (configured)
            "[authorization]\ntrusted_clients: 10.0.0.0/8\ncors_domains: https://ui.example\n"
        else
            "[authorization]\ntrusted_clients: 10.0.0.0/8\n" });
        const path = try tmp.dir.realPathFileAlloc(io, "cors.cfg", alloc);
        defer alloc.free(path);
        const ts = try TestServer.initWithConfig(alloc, path);
        defer ts.stop();
        for ([_]struct { origin: []const u8, trusted: bool }{
            .{ .origin = "http://10.4.5.6:8080", .trusted = true },
            .{ .origin = "https://10.255.0.1", .trusted = true },
            .{ .origin = "http://11.4.5.6", .trusted = false },
            .{ .origin = "http://10.4.5.6.evil.example", .trusted = false },
            .{ .origin = "http://10.4.5.6@evil.example", .trusted = false },
            .{ .origin = "ftp://10.4.5.6", .trusted = false },
            .{ .origin = "https://ui.example", .trusted = true },
        }) |case| {
            const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
            defer stream.close(ts.io);
            var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
            var wb: [512]u8 = undefined;
            var writer = stream.writer(deadline.io(), &wb);
            try writer.interface.print("OPTIONS /server/info HTTP/1.1\r\nHost: printer.local\r\nOrigin: {s}\r\nConnection: close\r\n\r\n", .{case.origin});
            try writer.interface.flush();
            var rb: [2048]u8 = undefined;
            var reader = stream.reader(deadline.io(), &rb);
            try std.testing.expectEqualStrings("HTTP/1.1 204 No Content\r\n", try reader.interface.takeDelimiterInclusive('\n'));
            var allowed = false;
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, line, "\r\n")) break;
                if (std.mem.startsWith(u8, line, "Access-Control-Allow-Origin: ")) {
                    try std.testing.expectEqualStrings(case.origin, std.mem.trimEnd(u8, line[29..], "\r\n"));
                    allowed = true;
                }
            }
            try std.testing.expectEqual(configured and case.trusted, allowed);
        }
        var rb: [1024]u8 = undefined;
        const status = try rawStatusLine(ts.io, ts.port(), "GET /websocket HTTP/1.1\r\nHost: printer.local\r\nOrigin: http://10.4.5.6:8080\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", &rb);
        try std.testing.expectEqualStrings(if (configured) "HTTP/1.1 101 Switching Protocols" else "HTTP/1.1 403 Forbidden", status);
    }
}

test "trustedOriginIP accepts literal IPv4 hosts without credentials" {
    const ips = [_]net.IpAddress{try net.IpAddress.parse("192.168.0.150", 0)};
    const trusted: authz.TrustedConfig = .{ .ips = &ips };
    try std.testing.expect(trustedOriginIP(&trusted, "http://192.168.0.150:8080"));
    for ([_][]const u8{
        "https://192.168.0.151",
        "http://printer.local",
        "http://user@192.168.0.150",
        "http://192.168.0.150.evil.example",
        "http://192.168.0.150:99999",
        "http://%31%39%32.168.0.150",
        "http://[::1]",
        "ftp://192.168.0.150",
        "HTTP://192.168.0.150",
        "null",
        "",
    }) |origin| try std.testing.expect(!trustedOriginIP(&trusted, origin));
}

test "fuzz trustedOriginIP parses bounded origins and honors IPv4 ranges" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const ranges = [_]authz.TrustedConfig.Cidr{.{ .addr = try net.IpAddress.parse("10.0.0.0", 0), .prefix = 8 }};
            const trusted: authz.TrustedConfig = .{ .ranges = &ranges };
            var bytes: [256]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u16, 0, bytes.len, 0);
            smith.bytesWithHash(bytes[0..len], 1);
            _ = trustedOriginIP(&trusted, bytes[0..len]);
            const prefix = smith.valueRangeAtMostWithHash(u8, 0, 255, 2);
            const tail = smith.valueRangeAtMostWithHash(u8, 0, 255, 3);
            const origin = try std.mem.print(&bytes, "https://{d}.3.4.{d}:7125", .{ prefix, tail });
            try std.testing.expectEqual(prefix == 10, trustedOriginIP(&trusted, origin));
        }
    }.run, .{});
}

test "HTTP header deadlines close initial partial and keepalive idle connections" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    ts.srv.http_header_timeout = .fromMilliseconds(100);
    for ([_][]const u8{ "", "GET /server/info HTTP/1.1\r\nHost:", "OPTIONS /server/info HTTP/1.1\r\nHost: localhost\r\n\r\n" }, 0..) |prefix, i| {
        const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        defer stream.close(ts.io);
        var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
        var writer = stream.writer(deadline.io(), &.{});
        try writer.interface.writeAll(prefix);
        var rb: [2048]u8 = undefined;
        var reader = stream.reader(deadline.io(), &rb);
        if (i == 2) {
            try std.testing.expectEqualStrings("HTTP/1.1 204 No Content\r\n", try reader.interface.takeDelimiterInclusive('\n'));
            while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
        }
        try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
    }
    const body = try ts.get(std.testing.allocator, "/server/info");
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"result\"") != null);
}

test "HTTP header deadline does not limit a request body" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    ts.srv.http_header_timeout = .fromMilliseconds(100);
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    var wb: [512]u8 = undefined;
    var writer = stream.writer(deadline.io(), &wb);
    const payload = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server.info\"}";
    try writer.interface.print("POST /server/jsonrpc HTTP/1.1\r\nHost: localhost\r\ncontent-type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{payload.len});
    try writer.interface.flush();
    try ts.io.sleep(.fromMilliseconds(200), .awake);
    try writer.interface.writeAll(payload);
    try writer.interface.flush();
    var rb: [2048]u8 = undefined;
    var reader = stream.reader(deadline.io(), &rb);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n", try reader.interface.takeDelimiterInclusive('\n'));
}

test "HTTP body idle timeout closes a stalled request body" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    ts.srv.http_body_timeout = .fromMilliseconds(100);
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    var writer = stream.writer(deadline.io(), &.{});
    try writer.interface.writeAll("POST /server/jsonrpc HTTP/1.1\r\nHost: localhost\r\ncontent-type: application/json\r\nContent-Length: 10\r\n\r\n");
    try writer.interface.flush();
    var rb: [128]u8 = undefined;
    var reader = stream.reader(deadline.io(), &rb);
    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "fuzz incomplete HTTP headers expire without occupying a handler indefinitely" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
            defer ts.stop();
            ts.srv.http_header_timeout = .fromMilliseconds(20);
            const head = "GET /server/info HTTP/1.1\r\nHost: localhost\r\nX-Partial: ";
            const len = smith.valueRangeAtMostWithHash(u8, 0, head.len, 0);
            const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
            defer stream.close(ts.io);
            var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var writer = stream.writer(deadline.io(), &.{});
            try writer.interface.writeAll(head[0..len]);
            var rb: [128]u8 = undefined;
            var reader = stream.reader(deadline.io(), &rb);
            try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
        }
    }.run, .{});
}

test "fuzz_http_transport: random request bytes never crash, always a well-formed response" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var d: jsonrpc.Dispatcher = undefined;
    var reg: Registry = undefined;
    var info: methods.ServerInfo = undefined;
    var srv = try buildTestServer(alloc, io, &core, &d, &reg, &info);
    defer d.deinit();
    defer reg.deinit();

    try std.testing.fuzz(&srv, struct {
        fn run(s: *Server, smith: *std.testing.Smith) anyerror!void {
            var raw: [256]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            const n = @as(usize, raw[0]) % raw.len;

            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            // Random verb, random target/body drawn from fuzz bytes.
            const verb: ?RequestType = switch (raw[0] % 4) {
                0 => .GET,
                1 => .POST,
                2 => .DELETE,
                else => null,
            };
            const split = if (n > 0) raw[1] % @as(u8, @intCast(@min(n, 255))) else 0;
            const target = raw[0..split];
            const body = raw[split..n];

            const resp = try handleParsed(s, .HTTP, verb, target, body, .{}, a);

            // Body must always be valid JSON (result/error envelope or {} ).
            const parsed = std.json.parseFromSlice(std.json.Value, a, resp.body, .{}) catch {
                return error.FuzzResponseNotValidJson;
            };
            _ = parsed;
            // Status must be a sane HTTP status.
            try std.testing.expect(@backingInt(resp.status) >= 200);
        }
    }.run, .{});
}

test "peer addresses exclude ports for both IP families" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("127.0.0.1", try peerAddress(&buf, try net.IpAddress.parse("127.0.0.1", 1234)));
    try std.testing.expectEqualStrings("::1", try peerAddress(&buf, try net.IpAddress.parse("::1", 1234)));
}

test "fuzz peer address formatting stays within its buffer" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [16]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var buf: [64]u8 = undefined;
            _ = try peerAddress(&buf, .{ .ip6 = .{ .bytes = bytes, .port = 65535, .interface = .none } });
        }
    }.run, .{});
}

test "file downloads send exactly the advertised size for a virtual file" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    ts.app.file_ctx.roots = &.{.{ .name = "virtual", .path = "/proc", .full_access = false }};
    const file = try std.Io.Dir.cwd().openFile(ts.io, "/proc/version", .{});
    defer file.close(ts.io);
    try std.testing.expectEqual(@as(u64, 0), (try file.stat(ts.io)).size);
    const contents = try ts.get(std.testing.allocator, "/server/files/virtual/version");
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqual(@as(usize, 0), contents.len);
}

test "file downloads carry a sandbox CSP" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    ts.app.file_ctx.roots = &.{.{ .name = "virtual", .path = "/proc", .full_access = false }};
    // Raw socket read: headers must name the sandbox CSP on the download.
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    var wb: [512]u8 = undefined;
    var writer = stream.writer(deadline.io(), &wb);
    try writer.interface.writeAll("GET /server/files/virtual/version HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();
    var rb: [4096]u8 = undefined;
    var reader = stream.reader(deadline.io(), &rb);
    var found_csp = false;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (line.len >= 24 and std.ascii.eqlIgnoreCase(line[0..24], "content-security-policy:"))
            found_csp = true;
    }
    try std.testing.expect(found_csp);
}

test "httpDate formats IMF-fixdate and clamps" {
    var buf: [29]u8 = undefined;
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", httpDate(&buf, 784111777));
    try std.testing.expectEqualStrings("Thu, 29 Feb 2024 00:00:00 GMT", httpDate(&buf, 1709164800));
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", httpDate(&buf, -5));
    try std.testing.expectEqualStrings("Fri, 31 Dec 9999 23:59:59 GMT", httpDate(&buf, std.math.maxInt(i64)));
}

test "fuzz httpDate always fills its buffer" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [29]u8 = undefined;
            const text = httpDate(&buf, smith.valueWithHash(i64, 0));
            try std.testing.expectEqual(@as(usize, 29), text.len);
            try std.testing.expect(std.mem.endsWith(u8, text, " GMT"));
        }
    }.run, .{});
}

test "attachmentHeader escapes quotes, controls and non-ASCII names" {
    const a = std.testing.allocator;
    const value = try attachmentHeader(a, "a \"\xc3\xa9\r\n.gcode");
    defer a.free(value);
    try std.testing.expectEqualStrings("attachment; filename=\"a \\\"???.gcode\"; filename*=UTF-8''a%20%22%C3%A9%0D%0A.gcode", value);
}

test "fuzz attachmentHeader never emits a control or non-ASCII byte" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var name: [32]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            const value = try attachmentHeader(std.testing.allocator, &name);
            defer std.testing.allocator.free(value);
            for (value) |c| try std.testing.expect(c >= 0x20 and c < 0x7f);
        }
    }.run, .{});
}

test "downloads answer HEAD, conditional and resumed requests" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const uploaded = try ts.uploadFile(alloc, "gcodes", null, "d.gcode", "0123456789");
    defer alloc.free(uploaded);
    const stat = try ts.tmp.dir.statFile(ts.io, "gcodes/d.gcode", .{});
    var date_buf: [29]u8 = undefined;
    const date = httpDate(&date_buf, stat.mtime.toSeconds());
    const old = "Thu, 01 Jan 1970 00:00:00 GMT";

    for ([_]struct { method: []const u8 = "GET", name: []const u8 = "X", value: []const u8 = "", tail: []const u8 = "", status: []const u8, length: usize, body: []const u8 }{
        .{ .status = "200 OK", .length = 10, .body = "0123456789" },
        .{ .method = "HEAD", .status = "200 OK", .length = 10, .body = "" },
        .{ .name = "If-Modified-Since", .value = date, .status = "304 Not Modified", .length = 10, .body = "" },
        .{ .name = "If-Modified-Since", .value = old, .status = "200 OK", .length = 10, .body = "0123456789" },
        .{ .name = "If-Range", .value = date, .tail = "Range: bytes=8-\r\n\r\n", .status = "206 Partial Content", .length = 2, .body = "89" },
        .{ .name = "If-Range", .value = old, .tail = "Range: bytes=8-\r\n\r\n", .status = "200 OK", .length = 10, .body = "0123456789" },
        // The headers survive reading a request body.
        .{ .name = "Range", .value = "bytes=8-", .tail = "Content-Length: 2\r\n\r\n{}", .status = "206 Partial Content", .length = 2, .body = "89" },
    }) |case| {
        const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        defer stream.close(ts.io);
        var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
        var wb: [512]u8 = undefined;
        var writer = stream.writer(deadline.io(), &wb);
        try writer.interface.print("{s} /server/files/gcodes/d.gcode HTTP/1.1\r\nHost: x\r\nConnection: close\r\n{s}: {s}\r\n{s}", .{ case.method, case.name, case.value, if (case.tail.len != 0) case.tail else "\r\n" });
        try writer.interface.flush();
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(deadline.io(), &rb);
        const reply = try reader.interface.allocRemaining(alloc, .limited(4096));
        defer alloc.free(reply);
        try std.testing.expectStringStartsWith(reply["HTTP/1.1 ".len..], case.status);
        const head_end = std.mem.find(u8, reply, "\r\n\r\n").?;
        try std.testing.expectEqualStrings(case.body, reply[head_end + 4 ..]);
        var length_buf: [32]u8 = undefined;
        for ([_][]const u8{ try std.mem.print(&length_buf, "content-length: {d}\r\n", .{case.length}), "Content-Disposition: attachment; filename=\"d.gcode\"", "Last-Modified: " }) |line|
            try std.testing.expect(std.mem.find(u8, reply, line) != null);
    }
}

test "ByteRange.parse: single-range forms, suffix, unsatisfiable, ignored" {
    const T = std.testing;
    try T.expectEqual(ByteRange.ignore, ByteRange.parse("items=0-3", 10));
    try T.expectEqual(ByteRange.ignore, ByteRange.parse("bytes=0-3,5-6", 10));
    try T.expectEqual(ByteRange.ignore, ByteRange.parse("bytes=-", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 2, .end = 5 } }, ByteRange.parse("bytes=2-5", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 2, .end = 9 } }, ByteRange.parse("bytes=2-99", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 2, .end = 9 } }, ByteRange.parse("bytes=2-", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 7, .end = 9 } }, ByteRange.parse("bytes=-3", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 0, .end = 9 } }, ByteRange.parse("bytes=-99", 10));
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=-0", 10));
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=10-", 10));
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=5-3", 10));
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=0-", 0));
    // A range covering the whole file still answers satisfiable (206): the
    // client asked for bytes, and Content-Range names them.
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 0, .end = 9 } }, ByteRange.parse("bytes=0-9", 10));
    // Decimal overflow (>u64::max) must not be treated as malformed: an
    // overflowing start is past EOF, an overflowing end/suffix clamps.
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=99999999999999999999-", 10));
    try T.expectEqual(ByteRange.unsatisfiable, ByteRange.parse("bytes=99999999999999999999-99999999999999999999", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 9, .end = 9 } }, ByteRange.parse("bytes=9-99999999999999999999", 10));
    try T.expectEqual(ByteRange{ .satisfiable = .{ .start = 0, .end = 9 } }, ByteRange.parse("bytes=-99999999999999999999", 10));
    try T.expectEqual(ByteRange.ignore, ByteRange.parse("bytes=12a-", 10));
    try T.expectEqual(ByteRange.ignore, ByteRange.parse("bytes=-12a", 10));
}

test "fuzz ByteRange.parse: arbitrary values stay in bounds" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const len = smith.valueRangeAtMostWithHash(u16, 0, bytes.len, 1);
            const size = smith.valueRangeAtMostWithHash(u64, 0, 10_000, 2);
            switch (ByteRange.parse(bytes[0..len], size)) {
                .ignore, .unsatisfiable => {},
                .satisfiable => |r| {
                    try std.testing.expect(r.start <= r.end);
                    try std.testing.expect(r.end < size);
                },
            }
        }
    }.run, .{});
}

test "file download Range: 206 partial, 416 unsatisfiable, full ignores bad ranges" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    // Serve a known file through a temp root, then ask for slices of it.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(ts.io, .{ .sub_path = "slice.gcode", .data = "0123456789" });
    const root_path = try tmp.dir.realPathFileAlloc(ts.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root_path);
    ts.app.file_ctx.roots = &.{.{ .name = "slicetest", .path = root_path, .full_access = false }};

    const a = std.testing.allocator;
    const ranged = try ts.getWithHeaders(a, "/server/files/slicetest/slice.gcode", &.{.{ .name = "Range", .value = "bytes=2-5" }});
    defer a.free(ranged);
    try std.testing.expectEqualStrings("2345", ranged);
    const suffix = try ts.getWithHeaders(a, "/server/files/slicetest/slice.gcode", &.{.{ .name = "Range", .value = "bytes=-3" }});
    defer a.free(suffix);
    try std.testing.expectEqualStrings("789", suffix);
    const bad = try ts.getWithHeaders(a, "/server/files/slicetest/slice.gcode", &.{.{ .name = "Range", .value = "bytes=99-" }});
    defer a.free(bad);
    try std.testing.expectStringStartsWith(bad, "{\"error\":{\"code\":416");
    const ignored = try ts.getWithHeaders(a, "/server/files/slicetest/slice.gcode", &.{.{ .name = "Range", .value = "items=0-3" }});
    defer a.free(ignored);
    try std.testing.expectEqualStrings("0123456789", ignored);
}

test "fuzz HTTP query decoding returns UTF-8 or rejects the request" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [128]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const target = try alloc.print("/?{s}", .{bytes});
            const params = queryParams(alloc, target) catch |err| switch (err) {
                error.InvalidParams => return,
                else => return err,
            };
            if (params != .object) return;
            var it = params.object.iterator();
            while (it.next()) |entry| {
                try std.testing.expect(std.unicode.utf8ValidateSlice(entry.key_ptr.*));
                try std.testing.expect(std.unicode.utf8ValidateSlice(entry.value_ptr.string));
            }
        }
    }.run, .{});
}

/// A live test server that trusts no client address.
fn untrustedServer(alloc: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) !*@import("../testutil/server.zig").TestServer {
    try tmp.dir.writeFile(io, .{ .sub_path = "m.cfg", .data = "[authorization]\ntrusted_clients:\n 10.0.0.0/8\n" });
    const cfg_path = try tmp.dir.realPathFileAlloc(io, "m.cfg", alloc);
    defer alloc.free(cfg_path);
    return @import("../testutil/server.zig").TestServer.initWithConfig(alloc, cfg_path);
}

/// Send raw request bytes to the live server and return the response status line.
fn rawStatusLine(io: Io, port: u16, request: []const u8, out: []u8) ![]const u8 {
    const stream = try (try net.IpAddress.parse("127.0.0.1", port)).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [1024]u8 = undefined;
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    var w = stream.writer(deadline.io(), &wbuf);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var r = stream.reader(deadline.io(), out);
    return std.mem.trimEnd(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
}

test "an unauthenticated /server/jsonrpc caller runs only auth-free methods" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();

    const denied = try ts.postJson(alloc, jsonrpc_path,
        \\{"jsonrpc":"2.0","method":"access.get_api_key","id":1}
    );
    defer alloc.free(denied);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","error":{"code":-32602,"message":"Unauthorized"},"id":1}
    , denied);
    const open = try ts.postJson(alloc, jsonrpc_path,
        \\{"jsonrpc":"2.0","method":"access.info","id":2}
    );
    defer alloc.free(open);
    try std.testing.expect(std.mem.find(u8, open, "\"result\"") != null);
}

test "client-supplied _current_user does not make a request trusted" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();

    const rest = try ts.get(alloc, "/access/info?_current_user=_TRUSTED_USER_&_remote_ip=10.0.0.1");
    defer alloc.free(rest);
    try std.testing.expect(std.mem.find(u8, rest, "\"trusted\":false") != null);
    const rpc = try ts.postJson(alloc, jsonrpc_path,
        \\{"jsonrpc":"2.0","method":"access.info","params":{"_current_user":"_TRUSTED_USER_","_remote_ip":"10.0.0.1"},"id":1}
    );
    defer alloc.free(rpc);
    try std.testing.expect(std.mem.find(u8, rpc, "\"trusted\":false") != null);
}

test "Authorization: only the Bearer scheme carries a JWT" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();
    var buf: [1024]u8 = undefined;
    var req_buf: [512]u8 = undefined;

    // A reverse proxy's Basic credentials do not mask a valid API key.
    const basic = try std.mem.print(&req_buf, "GET /server/files/roots HTTP/1.1\r\nHost: x\r\nAuthorization: Basic dTpw\r\nX-Api-Key: {s}\r\n\r\n", .{&ts.app.auth_ctx.api_key});
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK", try rawStatusLine(ts.io, ts.port(), basic, &buf));
    try std.testing.expectEqualStrings("HTTP/1.1 401 Unauthorized", try rawStatusLine(ts.io, ts.port(), "GET /access/info HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer junk\r\n\r\n", &buf));
}

test "an untrusted WebSocket client must identify with credentials" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();
    const ws_client = @import("../testutil/ws_client.zig");
    const c = try ws_client.connect(ts, alloc);
    defer c.close();

    const denied = try c.call(alloc, "access.get_api_key", null);
    defer alloc.free(denied);
    try std.testing.expect(std.mem.find(u8, denied, "\"Unauthorized\"") != null);
    const no_creds = try c.call(alloc, "server.connection.identify",
        \\{"client_name":"t","version":"1","type":"web","url":"u"}
    );
    defer alloc.free(no_creds);
    try std.testing.expect(std.mem.find(u8, no_creds, "\"Unauthorized\"") != null);

    var params_buf: [192]u8 = undefined;
    const params = try std.mem.print(&params_buf,
        \\{{"client_name":"t","version":"1","type":"web","url":"u","api_key":"{s}"}}
    , .{&ts.app.auth_ctx.api_key});
    const ok = try c.call(alloc, "server.connection.identify", params);
    defer alloc.free(ok);
    try std.testing.expect(std.mem.find(u8, ok, "\"connection_id\"") != null);
    const key = try c.call(alloc, "access.get_api_key", null);
    defer alloc.free(key);
    try std.testing.expect(std.mem.find(u8, key, &ts.app.auth_ctx.api_key) != null);
}

test "access.login authenticates the WebSocket connection that sent it" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();
    const created = try ts.postJsonWithHeaders(alloc, "/access/user",
        \\{"username":"alice","password":"pw"}
    , &.{.{ .name = "X-Api-Key", .value = &ts.app.auth_ctx.api_key }});
    defer alloc.free(created);
    try std.testing.expect(std.mem.find(u8, created, "\"user_created\"") != null);
    const c = try @import("../testutil/ws_client.zig").connect(ts, alloc);
    defer c.close();

    const wrong = try c.call(alloc, "access.login",
        \\{"username":"alice","password":"no"}
    );
    defer alloc.free(wrong);
    try std.testing.expect(std.mem.find(u8, wrong, "\"error\"") != null);
    const denied = try c.call(alloc, "access.get_user", null);
    defer alloc.free(denied);
    try std.testing.expect(std.mem.find(u8, denied, "\"Unauthorized\"") != null);
    const login = try c.call(alloc, "access.login",
        \\{"username":"alice","password":"pw"}
    );
    defer alloc.free(login);
    try std.testing.expect(std.mem.find(u8, login, "\"user_logged_in\"") != null);
    const user = try c.call(alloc, "access.get_user", null);
    defer alloc.free(user);
    try std.testing.expect(std.mem.find(u8, user, "\"username\":\"alice\"") != null);
}

test "WebSocket upgrades check the origin and the bridge requires auth" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();
    const upgrade = "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n";
    var buf: [1024]u8 = undefined;

    try std.testing.expectEqualStrings("HTTP/1.1 400 Bad Request", try rawStatusLine(ts.io, ts.port(), "GET /websocket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n", &buf));
    try std.testing.expectEqualStrings("HTTP/1.1 426 Upgrade Required", try rawStatusLine(ts.io, ts.port(), "GET /websocket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n", &buf));
    try std.testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatusLine(ts.io, ts.port(), "GET /websocket HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://evil.example\r\n" ++ upgrade ++ "\r\n", &buf));
    var req_buf: [512]u8 = undefined;
    const same = try std.mem.print(&req_buf, "GET /websocket HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\n" ++ upgrade ++ "\r\n", .{ ts.port(), ts.port() });
    try std.testing.expectEqualStrings("HTTP/1.1 101 Switching Protocols", try rawStatusLine(ts.io, ts.port(), same, &buf));
    try std.testing.expectEqualStrings("HTTP/1.1 401 Unauthorized", try rawStatusLine(ts.io, ts.port(), "GET /klippysocket HTTP/1.1\r\nHost: 127.0.0.1\r\n" ++ upgrade ++ "\r\n", &buf));
}

test "cross-origin state-changing HTTP requests are refused (CSRF guard)" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, threaded.io(), &tmp);
    defer ts.stop();
    var buf: [1024]u8 = undefined;
    const body = "{\"jsonrpc\":\"2.0\",\"method\":\"server.info\",\"id\":1}";
    var req_buf: [1024]u8 = undefined;
    // Cross-origin simple POST (text/plain: no preflight in a browser): 403
    // before auth/dispatch, even though the source IP could be trusted.
    const evil = try std.mem.print(&req_buf, "POST /server/jsonrpc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://evil.example\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n\r\n{s}", .{ ts.port(), body.len, body });
    try std.testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try rawStatusLine(ts.io, ts.port(), evil, &buf));
    // Same-origin POST passes the guard and dispatches (server.info is open).
    const same = try std.mem.print(&req_buf, "POST /server/jsonrpc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ ts.port(), ts.port(), body.len, body });
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK", try rawStatusLine(ts.io, ts.port(), same, &buf));
    // No Origin (non-browser client) also passes the guard.
    const none = try std.mem.print(&req_buf, "POST /server/jsonrpc HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ ts.port(), body.len, body });
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK", try rawStatusLine(ts.io, ts.port(), none, &buf));
    // Safe methods are not gated.
    try std.testing.expect(!std.mem.startsWith(u8, try rawStatusLine(ts.io, ts.port(), "GET /access/info HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: http://evil.example\r\n\r\n", &buf), "HTTP/1.1 403"));
}

test "originAllowed matches the Host header or cors_domains" {
    const cors = [_][]const u8{"*.example.com"};
    try std.testing.expect(originAllowed(&.{}, null, "h:1", null, true));
    try std.testing.expect(originAllowed(&.{}, "http://Printer.local:7125/path", "printer.local:7125", null, true));
    try std.testing.expect(!originAllowed(&.{}, "http://evil.example", "printer.local:7125", null, true));
    try std.testing.expect(!originAllowed(&.{}, "http://printer.local", "printer.local:7125", null, true));
    try std.testing.expect(originAllowed(&cors, "https://ui.example.com", "printer.local", null, true));
}

test "corsOriginAllowed: wildcard requires a real subdomain" {
    const wild = [_][]const u8{"*.example.com"};
    try std.testing.expect(!corsOriginAllowed(&wild, "https://example.com", null, true));
    try std.testing.expect(corsOriginAllowed(&wild, "https://ui.example.com", null, true));
    try std.testing.expect(corsOriginAllowed(&wild, "https://ui.example.com:8443", null, true));
    try std.testing.expect(!corsOriginAllowed(&wild, "https://evil.example.com.attacker.com", null, true));
    try std.testing.expect(!corsOriginAllowed(&wild, "https://attacker.com/.example.com", null, true));
    try std.testing.expect(corsOriginAllowed(&wild, "https://user@ui.example.com", null, true));
    try std.testing.expect(!corsOriginAllowed(&wild, "https://ui.example.com@attacker.com", null, true));
}

test "corsOriginAllowed: Moonraker's documented glob patterns" {
    const Case = struct { pattern: []const u8, origin: []const u8, allowed: bool, guard: bool };
    for ([_]Case{
        .{ .pattern = "*://app.fluidd.xyz", .origin = "https://app.fluidd.xyz", .allowed = true, .guard = true },
        .{ .pattern = "*://app.fluidd.xyz", .origin = "https://app.fluidd.xyz.evil.com", .allowed = false, .guard = false },
        .{ .pattern = "*://app.fluidd.xyz", .origin = "http://evil.com/://app.fluidd.xyz", .allowed = false, .guard = false },
        .{ .pattern = "*://app.fluidd.xyz", .origin = "http://a@evil.com://app.fluidd.xyz", .allowed = false, .guard = false },
        .{ .pattern = "*://localhost:*", .origin = "http://localhost:8080", .allowed = true, .guard = true },
        .{ .pattern = "*://localhost:*", .origin = "http://localhost", .allowed = false, .guard = false },
        .{ .pattern = "http://*.lan:*", .origin = "http://a.b.lan:81", .allowed = true, .guard = true },
        .{ .pattern = "http://example.*", .origin = "http://example.evil", .allowed = false, .guard = false },
        .{ .pattern = "192.168.*", .origin = "http://192.168.0.2", .allowed = false, .guard = false },
        // Patterns that name no host never satisfy the CSRF guard.
        .{ .pattern = "*", .origin = "http://evil.com", .allowed = true, .guard = false },
        .{ .pattern = "*://*", .origin = "http://evil.com", .allowed = true, .guard = false },
        .{ .pattern = "http*", .origin = "https://evil.com", .allowed = true, .guard = false },
        .{ .pattern = "https://*", .origin = "https://evil.com", .allowed = true, .guard = false },
        .{ .pattern = "http://*:8080", .origin = "http://evil.com:8080", .allowed = true, .guard = false },
        .{ .pattern = "*:*", .origin = "http://evil.com:1", .allowed = true, .guard = false },
    }) |case| {
        errdefer std.log.warn("cors case {s} {s}", .{ case.pattern, case.origin });
        try std.testing.expectEqual(case.allowed, corsOriginAllowed(&.{case.pattern}, case.origin, null, true));
        try std.testing.expectEqual(case.guard, corsOriginAllowed(&.{case.pattern}, case.origin, null, false));
    }
}

test "fuzz globMatch: agrees with a recursive reference" {
    try std.testing.fuzz({}, struct {
        fn reference(p: []const u8, t: []const u8) bool {
            if (p.len == 0) return t.len == 0;
            if (p[0] == '*') return reference(p[1..], t) or (t.len != 0 and reference(p, t[1..]));
            return t.len != 0 and p[0] == t[0] and reference(p[1..], t[1..]);
        }
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var p: [8]u8 = undefined;
            var t: [10]u8 = undefined;
            smith.bytesWithHash(&p, 0);
            smith.bytesWithHash(&t, 1);
            for (&p) |*c| c.* = "*ab"[c.* % 3];
            for (&t) |*c| c.* = "ab"[c.* % 2];
            const pattern = p[0..smith.valueRangeAtMostWithHash(u8, 0, p.len, 2)];
            const text = t[0..smith.valueRangeAtMostWithHash(u8, 0, t.len, 3)];
            try std.testing.expectEqual(reference(pattern, text), globMatch(pattern, text));
        }
    }.run, .{});
}

test "fuzz originAllowed never crashes and allows a missing origin" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var o: [48]u8 = undefined;
            var h: [24]u8 = undefined;
            const ol = smith.valueRangeAtMostWithHash(u8, 0, o.len, 0);
            const hl = smith.valueRangeAtMostWithHash(u8, 0, h.len, 1);
            smith.bytesWithHash(o[0..ol], 2);
            smith.bytesWithHash(h[0..hl], 3);
            _ = originAllowed(&.{"*.x"}, o[0..ol], h[0..hl], null, true);
            try std.testing.expect(originAllowed(&.{}, null, h[0..hl], null, true));
        }
    }.run, .{});
}

test "Expect: 100-continue gets an interim response, then the body is read" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    const body =
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
    ;
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(ts.io, &wbuf);
    try w.interface.print("POST /server/jsonrpc HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: {d}\r\n\r\n", .{body.len});
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(ts.io, &rbuf);
    try std.testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n", try r.interface.takeDelimiterInclusive('\n'));
    try std.testing.expectEqualStrings("\r\n", try r.interface.takeDelimiterInclusive('\n'));
    try w.interface.writeAll(body);
    try w.interface.flush();
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n", try r.interface.takeDelimiterInclusive('\n'));
}

test "headUnambiguous: accepts ordinary heads and refuses smuggling shapes" {
    const post = "POST / HTTP/1.1\r\n";
    for ([_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",
        post ++ "Host: x\r\nContent-Length: 5\r\nX-Empty:\r\nX-Odd!#$: a:b\tc\r\n\r\n",
        post ++ "Transfer-Encoding: chunked\r\n\r\n",
    }) |head| try std.testing.expect(headUnambiguous(head));
    for ([_][]const u8{
        post ++ "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
        post ++ "Transfer-Encoding: gzip, chunked\r\n\r\n",
        post ++ "Transfer-Encoding: gzip\r\n\r\n",
        post ++ "Content-Length: +5\r\n\r\n",
        post ++ "Content-Length: 1_0\r\n\r\n",
        post ++ "Content-Length : 5\r\n\r\n",
        post ++ "Content-Length\r\n\r\n",
        post ++ "X: a\nContent-Length: 5\r\n\r\n",
        post ++ "X: a\rb\r\n\r\n",
        post ++ "X: a\x00b\r\n\r\n",
        "GET /\n HTTP/1.1\r\n\r\n",
        "POST / HTTP/1.0\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\n: nameless\r\n\r\n",
    }) |head| try std.testing.expect(!headUnambiguous(head));
}

test "fuzz headUnambiguous: accepted heads never carry two body lengths" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [128]u8 = undefined;
            const pieces = [_][]const u8{ "Content-Length", "Transfer-Encoding", ":", " ", "5", "chunked", "\r\n", "\r", "\n", "X", "\x00", "+" };
            var w = std.Io.Writer.fixed(&buf);
            try w.writeAll("POST / HTTP/1.1\r\n");
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 7, 0)) |i|
                try w.writeAll(pieces[smith.valueRangeAtMostWithHash(u8, 0, pieces.len - 1, @intCast(i + 1))]);
            try w.writeAll("\r\n\r\n");
            const head = w.buffered();
            if (!headUnambiguous(head)) return;
            const end = std.mem.find(u8, head, "\r\n\r\n").?;
            try std.testing.expect(std.mem.find(u8, head[0..end], "\nContent-Length:") == null or
                std.mem.find(u8, head[0..end], "\nTransfer-Encoding:") == null);
        }
    }.run, .{});
}

test "unparsable, ambiguous and unsupported heads are answered and closed" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    var buf: [1024]u8 = undefined;
    const Case = struct { request: []const u8, status: []const u8 };
    for ([_]Case{
        .{ .request = "NOPE / HTTP/1.1\r\n\r\n", .status = "HTTP/1.1 400 Bad Request" },
        .{ .request = "GET / HTTP/1.1\r\nX: " ++ @as([16 * 1024 - 19]u8, @splat('a')), .status = "HTTP/1.1 431 Request Header Fields Too Large" },
        .{ .request = "POST /server/jsonrpc HTTP/1.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", .status = "HTTP/1.1 400 Bad Request" },
        .{ .request = "GET /server/info HTTP/1.1\r\nExpect: teapot\r\n\r\n", .status = "HTTP/1.1 417 Expectation Failed" },
    }) |case| try std.testing.expectEqualStrings(case.status, try rawStatusLine(ts.io, ts.port(), case.request, &buf));
}

test "a HEAD request with body headers is answered and closes the connection" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    for ([_][]const u8{ "Content-Length: 0", "Content-Length: 4", "Transfer-Encoding: chunked" }) |framing| {
        const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        defer stream.close(ts.io);
        var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
        var writer = stream.writer(deadline.io(), &.{});
        try writer.interface.print("HEAD / HTTP/1.1\r\nHost: x\r\n{s}\r\n\r\n", .{framing});
        var rb: [2048]u8 = undefined;
        var reader = stream.reader(deadline.io(), &rb);
        var closes = false;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.ascii.eqlIgnoreCase(line, "connection: close\r\n")) closes = true;
        }
        try std.testing.expect(closes);
        try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
    }
}

test "upload forms with unbounded parts or part headers are refused" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const file = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.gcode\"\r\n\r\nG28\n\r\n--b--\r\n";
    for ([_]struct { repeat: []const u8, count: usize, accepted: bool }{
        .{ .repeat = "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv\r\n", .count = max_upload_parts - 1, .accepted = true },
        .{ .repeat = "--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv\r\n", .count = max_upload_parts, .accepted = false },
        .{ .repeat = "Content-Disposition: form-data; name=\"x\"\r\n", .count = max_part_header_lines, .accepted = false },
    }) |case| {
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        if (std.mem.startsWith(u8, case.repeat, "Content")) try body.writer.writeAll("--b\r\n");
        for (0..case.count) |_| try body.writer.writeAll(case.repeat);
        if (std.mem.startsWith(u8, case.repeat, "Content")) try body.writer.writeAll("\r\nv\r\n");
        try body.writer.writeAll(file);
        const reply = try ts.postJson(alloc, "/server/files/upload", body.written());
        defer alloc.free(reply);
        try std.testing.expectEqual(case.accepted, std.mem.find(u8, reply, "\"error\"") == null);
    }
}

test "upload checksum: a match publishes, a mismatch is 422 and publishes nothing" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const good = std.fmt.bytesToHex(blk: {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("G28\n", &digest, .{});
        break :blk digest;
    }, .upper);
    for ([_]struct { name: []const u8, sum: []const u8, accepted: bool }{
        .{ .name = "good.gcode", .sum = &good, .accepted = true },
        .{ .name = "bad.gcode", .sum = "00ff", .accepted = false },
    }) |case| {
        const form = try alloc.print("--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\n\r\nG28\n\r\n--b\r\nContent-Disposition: form-data; name=\"checksum\"\r\n\r\n{s}\r\n--b--\r\n", .{ case.name, case.sum });
        defer alloc.free(form);
        const reply = try ts.postJson(alloc, "/server/files/upload", form);
        defer alloc.free(reply);
        try std.testing.expectEqual(!case.accepted, std.mem.find(u8, reply, "\"code\":422") != null);
        try std.testing.expectEqual(case.accepted, ts.app.file_ctx.fileExists("gcodes", case.name));
    }
}

test "fuzz stagedSha256 matches a one-shot hash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const data = bytes[0..smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1)];
            var staged = try tmp.dir.createFileAtomic(io, "f", .{ .replace = true });
            defer staged.deinit(io);
            try staged.file.writeStreamingAll(io, data);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
            try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), &try stagedSha256(io, &staged));
        }
    }.run, .{});
}

test "upload responses announce the connection close" {
    const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
    defer ts.stop();
    const good = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.gcode\"\r\n\r\nG28\n\r\n--b--\r\n";
    for ([_][]const u8{ good, "not a form\r\n" }) |body| {
        const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        defer stream.close(ts.io);
        var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
        var wb: [512]u8 = undefined;
        var writer = stream.writer(deadline.io(), &wb);
        try writer.interface.print("POST /server/files/upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=b\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        try writer.interface.flush();
        var rb: [2048]u8 = undefined;
        var reader = stream.reader(deadline.io(), &rb);
        var closes = false;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.ascii.eqlIgnoreCase(line, "connection: close\r\n")) closes = true;
        }
        try std.testing.expect(closes);
    }
}

test "an oversized body gets 413 and the connection closes before its remainder" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(ts.io, &wbuf);
    try w.interface.print("POST /server/database/item HTTP/1.1\r\nHost: x\r\nContent-Length: {d}\r\n\r\n", .{max_request_body + 64});
    try w.interface.splatByteAll(' ', max_request_body + 1);
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(ts.io, &rbuf);
    try std.testing.expectEqualStrings("HTTP/1.1 413 Payload Too Large\r\n", try r.interface.takeDelimiterInclusive('\n'));
    // The server closes instead of parsing the rest of the body as a request.
    var closes = false;
    while (true) {
        const line = try r.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.ascii.eqlIgnoreCase(line, "connection: close\r\n")) closes = true;
    }
    try std.testing.expect(closes);
}

test "fuzz streaming multipart upload: mutated forms never crash or publish partials" {
    // Streaming upload has no socket-free entry point, so fuzz through the
    // live TestServer socket, seeded from a valid multipart form so the
    // boundary, disposition, file-part and publish paths are reached.
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
            defer ts.stop();
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const valid =
                "--upload\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\ngcodes\r\n" ++
                "--upload\r\nContent-Disposition: form-data; name=\"file\"; filename=\"fuzz.gcode\"\r\n\r\nG28\n" ++
                "\r\n--upload--\r\n";
            const mode = smith.valueRangeAtMostWithHash(u8, 0, 3, 0);
            const pos = smith.valueRangeAtMostWithHash(u16, 0, @intCast(valid.len - 1), 1);
            const span_len = smith.valueRangeAtMostWithHash(u16, 0, 32, 2);
            var scratch: [32]u8 = undefined;
            smith.bytesWithHash(&scratch, 3);
            var body: std.Io.Writer.Allocating = .init(a);
            try body.writer.writeAll(valid[0..pos]);
            try body.writer.writeAll(scratch[0..span_len]);
            try body.writer.writeAll(valid[@min(valid.len, pos +| span_len)..]);
            const wire = if (mode == 3) blk: {
                const keep = smith.valueRangeAtMostWithHash(u16, 0, @intCast(body.written().len), 4);
                break :blk body.written()[0..keep];
            } else body.written();
            const resp = ts.postJson(a, "/server/files/upload", wire) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                else => return,
            };
            const parsed = std.json.parseFromSlice(std.json.Value, a, resp, .{}) catch return error.FuzzUploadNotJson;
            defer parsed.deinit();
            try std.testing.expect(parsed.value == .object);
            if (parsed.value.object.get("error")) |e| {
                try std.testing.expect(e == .object and e.object.get("code") != null);
                try std.testing.expectError(error.FileNotFound, ts.tmp.dir.access(ts.io, "gcodes/fuzz.gcode", .{}));
            } else {
                const item = parsed.value.object.get("result").?.object.get("item").?;
                try std.testing.expectEqualStrings("gcodes", item.object.get("root").?.string);
            }
        }
    }.run, .{});
}

test "a multipart boundary longer than RFC 2046 allows is refused" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    // A 65535-byte boundary line fills the 64 KiB upload buffer; its
    // separator would not fit the buffer.
    const line_len = 64 * 1024 - 1;
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(ts.io, &wbuf);
    try w.interface.print("POST /server/files/upload HTTP/1.1\r\nHost: x\r\nContent-Length: {d}\r\n\r\n", .{line_len + 1 + 8});
    try w.interface.splatByteAll('-', line_len);
    try w.interface.writeAll("\nxxxxxxxx");
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = stream.reader(ts.io, &rbuf);
    try std.testing.expectEqualStrings("HTTP/1.1 400 Bad Request\r\n", try r.interface.takeDelimiterInclusive('\n'));
}
