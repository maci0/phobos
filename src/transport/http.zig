//! HTTP transport over `std.http.Server` (driven on top of an `std.Io.net`
//! stream).
//!
//! A single `Registry` + `Dispatcher` back both transports:
//!   * REST: look up the route by (method, path), authenticate, run the
//!     handler under the serialized `Core`, then respond, wrapping the result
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
const turn = @import("../server/turn.zig");
const jv = @import("../json/value.zig");
const connections = @import("../server/connections.zig");
const ws = @import("ws.zig");
const welcome = @import("welcome.zig");
const authz = @import("../components/authorization.zig");
const file_manager = @import("../components/file_manager.zig");
const klippy_connection = @import("../components/klippy_connection.zig");
const DeadlineWriter = @import("../util/deadline_writer.zig").DeadlineWriter;
const ExtensionsCtx = @import("../components/extensions.zig").ExtensionsCtx;
const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
const clock = @import("../util/clock.zig");
const decodeUriPart = @import("../util/uri_decode.zig").decodeUriPart;
const error_text = @import("../util/error_text.zig");

const Registry = registry.Registry;
const RequestType = registry.RequestType;
const TransportType = registry.TransportType;
const Route = registry.Route;

/// The JSON-RPC bridge path. POSTs here are dispatched as JSON-RPC.
pub const jsonrpc_path = "/server/jsonrpc";
const upload_path = "/server/files/upload";
const octoprint_upload_path = "/api/files/local";

/// Moonraker `[server] max_websocket_connections` default.
pub const default_max_websocket_connections = 50;

/// Default absolute deadline for receiving one HTTP head (request line +
/// headers). Tornado's idle default is 3600 s, but that lets a slow-loris
/// client pin one of the bounded connection slots for an hour per byte-trickle;
/// 60 s is the conventional head deadline (nginx `client_header_timeout`
/// default) and far above any real client's head time. Operators may raise it
/// via `[server] http_header_timeout` (seconds, 1..3600; a present-but-
/// out-of-range value fails startup; see `App.setParsedConfig`).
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
    // A JWT or an API key decides alone. A lookup can take seconds, which an
    // emergency stop must not wait for.
    if (creds.jwt) |token| if (token.len != 0) return;
    if (creds.api_key) |key| if (ctx.enable_api_key and std.mem.trim(u8, key, " \t").len != 0) return;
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
/// allocator (typically a per-request arena), or points to static/cached bytes
/// that outlive the request and are never freed individually.
pub const Response = struct {
    status: std.http.Status,
    body: []const u8,
    /// Sent in place of the JSON and CORS headers.
    headers: ?[]const std.http.Header = null,
    /// `Allow` header value for a 405 response (RFC 9110 §15.5.6). Null on every
    /// other response; the transport appends it from here so the header is
    /// derived once, in `handleParsed`, where the route is known.
    allow: ?[]const u8 = null,
    /// `Retry-After` header value (seconds) for a 429, arena-owned like
    /// `allow`. Null on every other response.
    retry_after: ?[]const u8 = null,
    /// `Location` header value of a stored upload, arena-owned.
    location: ?[]const u8 = null,
    /// When set, the transport streams this file from disk in fixed-size chunks
    /// instead of sending `body`, so large gcode downloads use constant memory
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
    /// Set by `onStop`: no connection waits for another request.
    stopping: std.atomic.Value(bool) = .init(false),
    /// How long a peer on a reserved connection may take to send its request,
    /// and after the answer the rest of its body.
    reserve_timeout: Io.Duration = .fromSeconds(2),
    /// False when `[octoprint_compat]` failed to load: its upload path, which
    /// has no route, answers Not Found.
    octoprint_upload: bool = true,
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
    /// `Sec-Fetch-Site` header.
    fetch_site: FetchSite = .other,
    /// `Idempotency-Key` header. Empty value is treated as absent.
    idempotency_key: ?[]const u8 = null,
    host: ?[]const u8 = null,
    /// `X-Scheme` and `X-Forwarded-Proto`, the scheme a proxy was reached by.
    x_scheme: ?[]const u8 = null,
    x_forwarded_proto: ?[]const u8 = null,
    /// `Content-Type` header.
    content_type: ?[]const u8 = null,
    /// `Range`, `If-Range` and `If-Modified-Since`, used by file downloads.
    range: ?[]const u8 = null,
    if_range: ?[]const u8 = null,
    if_modified_since: ?[]const u8 = null,
};

/// Shared dispatch trampoline (see jsonrpc.callHandlerTramp): one definition
/// for both transports.
const callHandler = jsonrpc.callHandlerTramp;

/// Strip an optional query string and fragment from an HTTP target, returning
/// just the path component used for route matching.
pub fn pathOf(target: []const u8) []const u8 {
    return target[0 .. std.mem.findAny(u8, target, "?#") orelse target.len];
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
    const q_idx = std.mem.findScalar(u8, target, '?') orelse return;
    var query = target[q_idx + 1 ..];
    // Drop a trailing fragment if present.
    if (std.mem.findScalar(u8, query, '#')) |h| query = query[0..h];
    if (query.len == 0) return;

    var it = std.mem.splitScalar(u8, query, '&');
    next: while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=');
        const raw_key = if (eq) |e| pair[0..e] else pair;
        if (raw_key.len == 0) continue;
        const key = try decodeUriPart(alloc, raw_key, true);
        const raw_val = if (eq) |e| pair[e + 1 ..] else "";
        const decoded_val = try decodeUriPart(alloc, raw_val, true);
        for (excluded_args) |name| if (std.mem.eql(u8, key, name)) continue :next;
        const hint = if (typed) std.mem.findScalarLast(u8, key, ':') else null;
        const name = key[0 .. hint orelse key.len];
        if (jsonrpc.isTransportKey(name)) continue :next;
        const value = if (hint) |i| try convertArg(alloc, decoded_val, key[i + 1 ..]) else std.json.Value{ .string = decoded_val };
        try args.put(alloc, name, value);
    }
}

/// Moonraker `_object_parser`: `?heater_bed&toolhead=position,status` names the
/// objects `{"objects":{"heater_bed":null,"toolhead":["position","status"]}}`.
fn objectArgs(alloc: std.mem.Allocator, args: std.json.ObjectMap) error{OutOfMemory}!std.json.ObjectMap {
    var objects: std.json.ObjectMap = .empty;
    if (args.count() > 0) try objects.ensureTotalCapacity(alloc, args.count());
    for (args.keys(), args.values()) |name, value| {
        if (value.string.len == 0) {
            objects.putAssumeCapacity(name, .null);
            continue;
        }
        var fields: std.json.Array = .init(alloc);
        var parts = std.mem.splitScalar(u8, value.string, ',');
        while (parts.next()) |part| try fields.append(.{ .string = part });
        objects.putAssumeCapacity(name, .{ .array = fields });
    }
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.ensureTotalCapacity(alloc, 1);
    wrapped.putAssumeCapacity("objects", .{ .object = objects });
    return wrapped;
}

test "objectArgs maps query names to Klipper objects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "/printer/objects/query", "{\"objects\":{}}" },
        .{ "/printer/objects/query?heater_bed&toolhead=position,status&token=x", "{\"objects\":{\"heater_bed\":null,\"toolhead\":[\"position\",\"status\"]}}" },
    }) |case| {
        var args: std.json.ObjectMap = .empty;
        try addQueryArgs(a, &args, case[0], false);
        const json = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = try objectArgs(a, args) }, .{});
        try std.testing.expectEqualStrings(case[1], json);
    }
}

test "fuzz objectArgs: every query name becomes one object" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var text: [16]u8 = undefined;
            smith.bytesWithHash(&text, 0);
            var args: std.json.ObjectMap = .empty;
            for (0..text.len / 2) |i| try args.put(a, text[i .. i + 1], .{ .string = text[i..][0 .. text[i] % 8] });
            const objects = (try objectArgs(a, args)).get("objects").?.object;
            try std.testing.expectEqual(args.count(), objects.count());
            for (args.keys(), args.values()) |name, value| {
                const fields = objects.get(name).?;
                if (value.string.len == 0) try std.testing.expect(fields == .null) else try std.testing.expectEqual(std.mem.countScalar(u8, value.string, ',') + 1, fields.array.items.len);
            }
        }
    }.run, .{});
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

/// The verb of a route the transport serves itself, outside the registry.
fn transportRouteVerb(srv: *const Server, path: []const u8) ?RequestType {
    if (std.mem.eql(u8, path, jsonrpc_path)) return .POST;
    if (std.mem.eql(u8, path, upload_path)) return if (srv.file_ctx != null) .POST else null;
    if (std.mem.eql(u8, path, octoprint_upload_path)) return if (srv.file_ctx != null and srv.octoprint_upload) .POST else null;
    for ([_][]const u8{ "/", "/server/redirect", "/websocket", "/klippysocket" }) |name| if (std.mem.eql(u8, path, name)) return .GET;
    return null;
}

/// `Allow` value for the verbs the path serves over HTTP, in `alloc`; null when
/// no HTTP route serves it. File downloads and deletes are matched by prefix and
/// never enter the registry. OPTIONS is answered on every path.
fn allowedMethodsForPath(srv: *Server, path: []const u8, alloc: std.mem.Allocator) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (std.enums.values(RequestType)) |v| {
        const served = blk: {
            if (srv.reg.lookup(v, path)) |r| if (routeHasTransport(r, .HTTP)) break :blk true;
            if (srv.reg.lookupPattern(v, path)) |m| if (routeHasTransport(m.route, .HTTP)) break :blk true;
            if (transportRouteVerb(srv, path)) |verb| break :blk v == verb;
            break :blk srv.file_ctx != null and isFileServePath(path) and v != .POST;
        };
        if (served) try out.print(alloc, "{t}, ", .{v});
    }
    if (out.items.len == 0) return null;
    try out.appendSlice(alloc, "OPTIONS");
    return out.items;
}

/// The response when no route serves this verb at `path`: 405 with the `Allow`
/// header RFC 9110 §15.5.6 requires when other verbs do, else 404.
fn noRouteResponse(srv: *Server, path: []const u8, alloc: std.mem.Allocator) !Response {
    const allow = try allowedMethodsForPath(srv, path, alloc) orelse return errorResponse(alloc, .not_found, "Not Found");
    var resp = try errorResponse(alloc, .method_not_allowed, "Method Not Allowed");
    resp.allow = allow;
    return resp;
}

/// Wrap a handler result as `{"result": <r>}`.
fn wrapResult(alloc: std.mem.Allocator, result: std.json.Value) ![]const u8 {
    var out: Io.Writer.Allocating = try .initCapacity(alloc, 1024);
    errdefer out.deinit();
    std.json.Stringify.value(.{ .result = jv.StringifyValue{ .value = result } }, .{}, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// GET /server/redirect. Moonraker's RedirectHandler without `cors_domains`
/// rejects every URL, taken from `?url=` or a JSON body `{"url": ...}`, with
/// these two messages.
pub fn handleRedirect(target: []const u8, body: []const u8, alloc: std.mem.Allocator) !Response {
    const query = queryParams(alloc, target) catch |err| return fileErrResponse(alloc, err);
    const fields = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch .null;
    for ([_]std.json.Value{ query, fields }) |source| {
        if (source != .object) continue;
        const url = source.object.get("url") orelse continue;
        if (url == .string) return errorResponse(alloc, .bad_request, try alloc.print("Unauthorized URL redirect: {s}", .{url.string}));
    }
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
    // A request without an id has no reply: the body is empty, as Moonraker's.
    return .{ .status = .ok, .body = bytes };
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
    return handleParsedWithStart(srv, transport, method, target, body, creds, null, alloc);
}

fn handleParsedWithStart(
    srv: *Server,
    transport: TransportType,
    method: ?RequestType,
    target: []const u8,
    body: []const u8,
    creds: HttpCreds,
    started_ns_opt: ?u64,
    alloc: std.mem.Allocator,
) !Response {
    const path = pathOf(target);
    error_text.clear();

    if (method == .POST and std.mem.eql(u8, path, jsonrpc_path)) return handleJsonRpc(srv, transport, body, creds, alloc);

    // CORS redirect: GET /server/redirect (a Tornado router route, not a
    // register_endpoint). With no CORS check wired every candidate URL is
    // rejected (see handleRedirect).
    if (method == .GET and std.mem.eql(u8, path, "/server/redirect")) {
        return handleRedirect(target, body, alloc);
    }

    // serveConnInner handles upgrades; these are plain requests.
    if (method == .GET and (std.mem.eql(u8, path, "/websocket") or std.mem.eql(u8, path, "/klippysocket")))
        return errorResponse(alloc, .bad_request, "Can \"Upgrade\" only to \"WebSocket\".");

    // The page answers a client without access too, but tells it less.
    if (method == .GET and std.mem.eql(u8, path, "/"))
        return welcome.response(srv, creds, authenticate(srv, transport, creds, alloc, true) != .unauthorized, alloc);

    // File manager download / delete: /server/files/<root>/<path...>. Matched by
    // prefix so the dynamic tail is captured. Skips the named sub-routes
    // (list, roots, directory, ...) which the registry already owns. Moonraker
    // serves these through AuthorizedFileHandler (auth required).
    if ((method == .GET or method == .DELETE) and isFileServePath(path)) {
        if (srv.file_ctx) |fctx| {
            const outcome = authenticate(srv, transport, creds, alloc, true);
            if (outcome == .unauthorized) return errorResponse(alloc, .unauthorized, "Unauthorized");
            var resp = try handleFileServe(srv, fctx, method.?, path, alloc);
            if (outcome == .user) resp.user = outcome.user;
            return resp;
        }
    }

    // PUT, PATCH, HEAD and other unrouted verbs. serveConnInner maps HEAD to GET
    // for file downloads only, as Moonraker does.
    const verb = method orelse return noRouteResponse(srv, path, alloc);

    // A regex route such as `/api/files/moonraker/(?P<relative_path>.+)`
    // passes its captured tail as a param.
    const exact = srv.reg.lookup(verb, path);
    const pattern = if (exact == null) srv.reg.lookupPattern(verb, path) else null;
    const route = exact orelse if (pattern) |m| m.route else return noRouteResponse(srv, path, alloc);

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

    var resp = try routeResponse(srv, transport, verb, target, path, body, route, pattern, caller, started_ns_opt, alloc);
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
    started_ns_opt: ?u64,
    alloc: std.mem.Allocator,
) !Response {
    // Moonraker merges query and form arguments, then a JSON object body over
    // them. A non-empty body that is neither is a client error (400), so a
    // typo in it is never hidden by the query string. Any body that parses as
    // form pairs is form data: handleParsed receives no Content-Type.
    var args: std.json.ObjectMap = .empty;
    var fields: std.json.ObjectMap = .empty;
    // `objects/` routes name Klipper objects, which may contain a colon.
    const typed = !std.mem.startsWith(u8, path, "/printer/objects/");
    addQueryArgs(alloc, &args, target, typed) catch |err| return fileErrResponse(alloc, err);
    if (body.len > 0) {
        if (std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{})) |parsed| {
            if (jv.exceedsDepth(parsed, jv.max_value_depth)) return errorResponse(alloc, .bad_request, "Request body nested too deeply");
            switch (parsed) {
                .object => |object| fields = object,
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
    if (std.mem.eql(u8, path, "/printer/objects/query")) args = try objectArgs(alloc, args);
    if (fields.count() > 0) {
        try args.ensureTotalCapacity(alloc, args.count() + fields.count() + 4);
        for (fields.keys(), fields.values()) |key, value| {
            if (!jsonrpc.isTransportKey(key)) try args.put(alloc, key, value);
        }
    }
    try jsonrpc.injectTransportKeys(alloc, &args, verb, caller, route.identity);
    if (pattern) |m| try args.put(alloc, m.name, .{ .string = m.value });
    const params: std.json.Value = .{ .object = args };

    // Run the handler under the serialized core. `Core.run` needs a
    // comptime-known function, so dispatch the runtime handler pointer through a
    // fixed trampoline. `off_core` read routes skip the lock and run in parallel
    // (same decision the JSON-RPC dispatcher makes, so both transports agree).
    // Timing starts before the lock so Core contention counts toward latency,
    // matching the JSON-RPC dispatcher: without this, a slow REST handler
    // (e.g. a Klippy round-trip stall) left no line at all -- its 200 stayed
    // silent and `logAccess` drops 2xx -- while the same method via
    // JSON-RPC logged.
    const started_ns = started_ns_opt orelse clock.monotonicNanos(srv.io);
    defer jsonrpc.logSlowDispatch(transport, path, started_ns, srv.io, .{});
    if (!route.off_core) srv.core.lock(srv.io);
    defer if (!route.off_core) srv.core.unlock(srv.io);
    if (route.raw_handler) |raw_handler| {
        const reply = raw_handler(route.ctx, params, alloc) catch |err| {
            const err_reply = try jsonrpc.handlerErrorReply(err, params, alloc);
            jsonrpc.logFault(transport, path, err, err_reply, .{});
            const retry_after: ?[]const u8 = if (err_reply.retry_after) |secs| try alloc.print("{d}", .{secs}) else null;
            if (err_reply.data) |data| return .{ .status = err_reply.status, .retry_after = retry_after, .body = try std.json.Stringify.valueAlloc(alloc, .{ .@"error" = .{ .code = @backingInt(err_reply.status), .message = err_reply.message, .data = data } }, .{}) };
            var resp = try errorResponse(alloc, err_reply.status, err_reply.message);
            resp.retry_after = retry_after;
            return resp;
        };
        return switch (reply) {
            .raw_json => |raw| blk: {
                if (!route.wrap_result) {
                    if (std.mem.eql(u8, raw, "null")) break :blk .{ .status = .no_content, .body = "" };
                    break :blk .{ .status = .ok, .body = try alloc.dupe(u8, raw) };
                }
                const prefix = "{\"result\":";
                const out = try alloc.alloc(u8, prefix.len + raw.len + 1);
                @memcpy(out[0..prefix.len], prefix);
                @memcpy(out[prefix.len..][0..raw.len], raw);
                out[prefix.len + raw.len] = '}';
                break :blk .{ .status = .ok, .body = out };
            },
            .raw_wrapped => |wrapped| blk: {
                if (route.wrap_result) break :blk .{ .status = .ok, .body = wrapped };
                const raw = wrapped[10 .. wrapped.len - 1];
                if (std.mem.eql(u8, raw, "null")) break :blk .{ .status = .no_content, .body = "" };
                break :blk .{ .status = .ok, .body = raw };
            },
            .raw_cached => |c| blk: {
                if (route.wrap_result) break :blk .{ .status = .ok, .body = c.http };
                if (std.mem.eql(u8, c.json, "null")) break :blk .{ .status = .no_content, .body = "" };
                break :blk .{ .status = .ok, .body = c.json };
            },
            .value => |result| blk: {
                if (!route.wrap_result and result == .null) break :blk .{ .status = .no_content, .body = "" };
                const out = if (route.wrap_result)
                    try wrapResult(alloc, result)
                else
                    try std.json.Stringify.valueAlloc(alloc, jv.StringifyValue{ .value = result }, .{});
                break :blk .{ .status = .ok, .body = out };
            },
        };
    }
    const result = callHandler(route.handler, route.ctx, params, alloc) catch |err| {
        const reply = try jsonrpc.handlerErrorReply(err, params, alloc);
        jsonrpc.logFault(transport, path, err, reply, .{});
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

/// `Listener.reserve_handler`: serve one emergency stop, refuse anything else.
pub fn reserveHandler(ctx: *anyopaque, _: Io, stream: net.Stream) void {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    // Klippy may take long to answer, and the reserved handler is needed again.
    var send_only = turn.sendOnly();
    turn.current = &send_only;
    defer turn.current = null;
    serveConnInner(srv, stream, true) catch |err|
        std.log.warn("http reserved connection handler failed: {s}", .{@errorName(err)});
}

/// `Listener.on_stop`: end each connection after its current request.
pub fn onStop(ctx: *anyopaque) void {
    const srv: *Server = @ptrCast(@alignCast(ctx));
    srv.stopping.store(true, .release);
}

/// True when `body` is one JSON-RPC emergency stop request.
fn isStopBody(body: []const u8, alloc: std.mem.Allocator) bool {
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch return false;
    return jsonrpc.isStop(root);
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
    serveConnInner(srv, stream, false) catch |err|
        std.log.warn("http connection handler failed: {s}", .{@errorName(err)});
}

/// `reserved` serves a single request, which must be an emergency stop.
fn serveConnInner(srv: *Server, stream: net.Stream, reserved: bool) !void {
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
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();

    while (!srv.stopping.load(.acquire)) {
        _ = arena.reset(.{ .retain_with_limit = 64 * 1024 });
        read_deadline.timeout = .{ .deadline = .fromNow(io, .{ .raw = if (reserved) srv.reserve_timeout else srv.http_header_timeout, .clock = .awake }) };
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
        const reserve_deadline = read_deadline.timeout;
        read_deadline.timeout = .none; // upgraded sessions set their own bounds
        const started_ns = clock.monotonicNanos(io);

        const alloc = arena.allocator();

        // Copy head fields before reading the body or upgrading: the body
        // reader invalidates the string memory backing `req.head`. Bodyless
        // non-upgrade GET/HEAD requests never read a body, so borrow directly.
        const has_body = req.head.transfer_encoding != .none or (req.head.content_length orelse 0) != 0;
        const upgrade = if (reserved) .none else req.upgradeRequested();
        const borrow_head = !has_body and upgrade == .none and (req.head.method == .GET or req.head.method == .HEAD);
        const target = if (borrow_head)
            req.head.target
        else
            try alloc.dupe(u8, req.head.target);
        const path = pathOf(target);
        // HEAD exists for file downloads only, as in Moonraker; std.http omits
        // the body.
        const verb: ?RequestType = if (req.head.method == .HEAD and srv.file_ctx != null and isFileServePath(path)) .GET else RequestType.fromHttp(req.head.method);
        const query_slice = if (path.len < target.len and target[path.len] == '?') target[path.len..] else "";
        var creds = try extractCreds(&req, query_slice, alloc, borrow_head);
        if (creds.x_real_ip != null or creds.x_forwarded_for != null) {
            const addr = authz.resolveClientAddr(peer_ip, creds.x_real_ip, creds.x_forwarded_for, srv.use_xheaders);
            creds.remote_ip = addr.client;
            creds.proxy_ip = addr.proxy;
        } else {
            creds.remote_ip = peer_ip;
            creds.proxy_ip = null;
        }
        const headers = try buildResponseHeaders(alloc, srv.cors_domains, creds.origin, srv.auth);

        const is_jsonrpc = req.head.method == .POST and std.mem.eql(u8, path, "/server/jsonrpc");
        if (reserved and !is_jsonrpc and !(req.head.method == .POST and std.mem.eql(u8, path, "/printer/emergency_stop")))
            return refuseRequest(io, &req, alloc, headers, .service_unavailable, too_many_connections, target, creds, started_ns);

        switch (upgrade) {
            .websocket => |key| {
                // /klippysocket is the bridge; any other path is the client
                // socket. The session consumes the connection.
                serveUpgrade(srv, &req, key, path, creds, headers, alloc, &s_r, &wbuf);
                return;
            },
            .other, .none => {},
        }

        // Body reads (buffered and streaming upload) run under an idle
        // timeout: the absolute head deadline no longer applies, and
        // without this a peer that sends headers then nothing pins the
        // connection indefinitely.
        if (reserved) {
            read_deadline.timeout = reserve_deadline;
        } else if (has_body) {
            read_deadline.timeout = .{ .duration = .{ .raw = srv.http_body_timeout, .clock = .awake } };
        }

        // CSRF guard for ambient (trusted-IP) auth: a cross-origin browser
        // "simple" request (e.g. text/plain POST, no preflight) carries the
        // victim's source IP, which trusted_clients may authenticate. When
        // an Origin is present on a state-changing method, `changeAllowed`
        // decides. No Origin (non-browser clients) passes; safe methods and
        // preflight are unaffected.
        switch (req.head.method) {
            .POST, .PUT, .DELETE, .PATCH => {
                if (!changeAllowed(srv.cors_domains, creds.origin, creds.host, creds.fetch_site, srv.auth)) {
                    const wildcard_only = originAllowed(srv.cors_domains, creds.origin, creds.host, srv.auth, true);
                    std.log.warn("http {t} {s} refused (403 CSRF): Origin '{s}' Host '{s}'{s}", .{
                        req.head.method,
                        path,
                        creds.origin orelse "",
                        creds.host orelse "",
                        if (wildcard_only) " (a wildcard in cors_domains does not let other websites change things; if this is your web interface, add its Origin to cors_domains)" else "",
                    });
                    return refuseRequest(io, &req, alloc, headers, .forbidden, "Cross origin requests not allowed", target, creds, started_ns);
                }
            },
            else => {},
        }

        // Streaming upload: handle POST /server/files/upload before reading the
        // body, so a large gcode streams to disk in constant memory instead of
        // buffering the whole multipart blob in the request arena.
        // `/api/files/local` is the OctoPrint slicer-upload alias.
        const is_octo_upload = std.mem.eql(u8, path, octoprint_upload_path);
        if (req.head.method == .POST and (std.mem.eql(u8, path, upload_path) or is_octo_upload)) {
            if (srv.file_ctx) |fctx| {
                // File upload is a write primitive and must pass the same auth
                // chain as every other REST route (Moonraker's upload handler is
                // auth_required). Reject before touching the multipart body,
                // without a 100 Continue, then close.
                const outcome = authenticate(srv, .HTTP, creds, alloc, true);
                if (outcome == .unauthorized) return refuseRequest(io, &req, alloc, headers, .unauthorized, "Unauthorized", target, creds, started_ns);
                if (is_octo_upload and !srv.octoprint_upload) return refuseRequest(io, &req, alloc, headers, .not_found, "Not Found", target, creds, started_ns);
                const reply = handleUploadStreaming(srv, fctx, &req, creds, alloc, if (outcome == .user) outcome.user else null, if (is_octo_upload) "api/files/local" else "server/files") catch |err|
                    return std.log.warn("streaming upload failed for {s}: {s}", .{ path, @errorName(err) });
                // The body may hold unread bytes past the closing boundary or
                // the point of failure, so the connection cannot be reused.
                const reply_headers = if (reply.location) |location| try std.mem.concat(alloc, std.http.Header, &.{ headers, &.{.{ .name = "Location", .value = location }} }) else headers;
                req.respond(reply.body, .{ .status = reply.status, .extra_headers = reply_headers, .keep_alive = false }) catch |err|
                    return std.log.warn("upload response to {s} failed ({s})", .{ creds.remote_ip orelse "?", @errorName(err) });
                logAccess(reply.status, req.head.method, target, creds, if (outcome == .user) outcome.user else null, started_ns, io);
                // Half-close cleanly so the peer reads the response before the
                // socket tears down.
                stream.shutdown(io, .send) catch {};
                return;
            }
        }

        // Content-Type gate: JSON-RPC and form bodies are parsed as JSON
        // below. A browser "simple request" (no preflight) can send
        // text/plain; requiring application/json for a nonempty JSON-RPC
        // body forces a preflight cross-origin, defence in depth beside
        // the Origin guard above. GET/HEAD/OPTIONS and empty bodies pass;
        // curl-style clients that omit the header on an empty body still work.
        if (has_body and is_jsonrpc and !contentTypeIs(creds.content_type, "application/json")) {
            return refuseRequest(io, &req, alloc, headers, .unsupported_media_type, "Unsupported Media Type", target, creds, started_ns);
        }

        // After a failure the body is not fully consumed, so its remainder must
        // not be parsed as the next request.
        // The path alone names a stop, so its handler waits for no body.
        const body = if (reserved and !is_jsonrpc) "" else readBody(&req, alloc) catch |err| switch (err) {
            error.ReadFailed, error.WriteFailed => return std.log.warn("http {t} {s} body read from {s} failed ({s})", .{ req.head.method, path, creds.remote_ip orelse "?", @errorName(err) }),
            error.StreamTooLong => return refuseRequest(io, &req, alloc, headers, .payload_too_large, "Request body too large", target, creds, started_ns),
            error.OutOfMemory => return refuseRequest(io, &req, alloc, headers, .internal_server_error, "Internal Server Error", target, creds, started_ns),
        };

        if (reserved and is_jsonrpc and !isStopBody(body, alloc))
            return refuseRequest(io, &req, alloc, headers, .service_unavailable, too_many_connections, target, creds, started_ns);

        // CORS preflight: answer OPTIONS directly with the allow headers, no auth.
        if (req.head.method == .OPTIONS) {
            req.respond("", .{ .status = .no_content, .extra_headers = headers }) catch |err| {
                std.log.warn("http OPTIONS preflight respond to {s} failed ({s})", .{ creds.remote_ip orelse "?", @errorName(err) });
                return;
            };
            if (!req.head.keep_alive) return;
            continue;
        }

        const resp = handleParsedWithStart(srv, .HTTP, verb, target, body, creds, started_ns, alloc) catch |err| blk: {
            // Nothing above logged this: an allocation failure building the
            // request (arena dupe of target/creds) escapes the handler-error
            // logging inside handleParsed. Name the target so the 500 is
            // attributable; the body itself stays generic.
            std.log.warn("http {s} failed before dispatch ({s})", .{ pathOf(target), @errorName(err) });
            break :blk Response{ .status = .internal_server_error, .body = "{\"error\":{\"code\":500,\"message\":\"Internal Server Error\"}}" };
        };

        if (resp.file_request) |file_request| {
            const status = sendFileStreaming(io, &req, file_request, creds, alloc, headers) catch |err|
                return std.log.warn("file download failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
            logAccess(status, req.head.method, target, creds, resp.user, started_ns, io);
        } else {
            // A 405 carries its Allow list as a real header, not just fields
            // in the body: clients discover the supported verbs from it.
            var resp_headers = resp.headers orelse headers;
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
                .keep_alive = !reserved,
            }) catch |err| {
                // The handler already ran (side effects included); a failed
                // write means the client never saw the result. Without this
                // line a "handler succeeded, reply lost" fault is invisible.
                std.log.warn("http {t} {s} respond to {s} failed ({s})", .{ req.head.method, path, creds.remote_ip orelse "?", @errorName(err) });
                return;
            };
            logAccess(resp.status, req.head.method, target, creds, resp.user, started_ns, io);
        }

        if (reserved and has_body and !is_jsonrpc) {
            // Closing with unread input resets the connection, and the client
            // may lose the answer.
            stream.shutdown(io, .send) catch return;
            read_deadline.timeout = .{ .deadline = .fromNow(io, .{ .raw = srv.reserve_timeout, .clock = .awake }) };
            _ = s_r.interface.discardShort(max_discarded_body) catch return;
        }
        if (!req.head.keep_alive or reserved) return;
    }
}

/// Unread body of an emergency stop that a reserved connection reads.
const max_discarded_body = 64 * 1024;

const too_many_connections = "Too many connections";

/// Answer a request before its body is read, without a 100 Continue. The caller
/// closes the connection.
fn refuseRequest(io: Io, req: *std.http.Server.Request, alloc: std.mem.Allocator, headers: []const std.http.Header, status: std.http.Status, message: []const u8, target: []const u8, creds: HttpCreds, started_ns: u64) !void {
    req.head.expect = null;
    const body = try errorBody(alloc, @backingInt(status), message);
    req.respond(body, .{ .status = status, .extra_headers = headers, .keep_alive = false }) catch {};
    logAccess(status, req.head.method, target, creds, null, started_ns, io);
}

/// Answer a request that cannot be parsed safely. The caller closes the
/// connection: its remaining bytes have no known framing.
fn refuseHead(w: *std.Io.Writer, status: std.http.Status) void {
    w.print("HTTP/1.1 {d} {s}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", .{ @backingInt(status), status.phrase() orelse "" }) catch return;
    w.flush() catch return;
}

/// RFC 9110 §5.6.2 `tchar` token characters.
const tchar_lut: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    for ("!#$%&'*+-.^_`|~") |c| table[c] = true;
    for ('0'..'9' + 1) |c| table[c] = true;
    for ('A'..'Z' + 1) |c| table[c] = true;
    for ('a'..'z' + 1) |c| table[c] = true;
    break :blk table;
};

/// False for a head that a proxy in front could frame differently from
/// std.http (request smuggling, RFC 9112 §6 and §11.2): both body-length
/// headers, a transfer coding other than plain `chunked`, a Content-Length
/// that is not all digits, a name that is not a token, or a bare CR, LF or NUL.
/// `head` is a complete head that std.http already parsed.
fn hasCtlBreak(s: []const u8) bool {
    for (s) |c| {
        if (c <= '\r' and (c == 0 or c == '\r' or c == '\n')) return true;
    }
    return false;
}

fn headUnambiguous(head: []const u8) bool {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const request_line = lines.first();
    if (hasCtlBreak(request_line)) return false;
    var has_length = false;
    var has_coding = false;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        if (name.len == 0) return false;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (hasCtlBreak(value)) return false;
        for (name) |c| if (!tchar_lut[c]) return false;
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
/// A response that was never sent, or a download cut short, gets its own warn
/// line instead.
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

/// Write `s` with control bytes shown as `\xNN` (and `\n`/`\r` as `\\n`/`\\r`),
/// so an attacker-chosen target/user can neither forge log lines nor smuggle
/// raw bytes into the log.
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
/// expiry (access); oneshot tokens are single-use but still secret.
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

/// `<status> <METHOD> <uri> (<ip>[ via <proxy>]) [<user>] <ms>ms`, Moonraker's
/// access-log text. A proxy shows only when `use_xheaders` rewrote the client.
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
    s_r: *const net.Stream.Reader,
    /// The HTTP writer buffer, empty between responses.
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
    const stream = s_r.stream;
    const key = client_key orelse return refuse(req, alloc, headers, .bad_request, "Sec-WebSocket-Key missing");
    if (!webSocketVersionSupported(req)) {
        const with_version = std.mem.concat(alloc, std.http.Header, &.{ headers, &.{.{ .name = "Sec-WebSocket-Version", .value = "13" }} }) catch headers;
        return refuse(req, alloc, with_version, .upgrade_required, "Unsupported WebSocket version");
    }
    if (!originAllowed(srv.cors_domains, creds.origin, creds.host, srv.auth, true)) return refuse(req, alloc, headers, .forbidden, "Cross origin websockets not allowed");
    const conns = srv.conns orelse return refuse(req, alloc, headers, .bad_request, "WebSocket unsupported");
    var out = DeadlineWriter.init(srv.io, stream, out_buf);
    req.server.out = &out.interface;
    if (std.mem.eql(u8, path, "/klippysocket")) {
        var session: connections.Bridge = .{ .client = stream };
        prepareBridge(srv, conns, creds, &session, alloc) catch |err| return switch (err) {
            error.TooManyConnections => refuse(req, alloc, headers, .service_unavailable, "Maximum Number of Websocket Connections Reached"),
            error.Unauthorized => refuse(req, alloc, headers, .unauthorized, "Unauthorized"),
            error.OutOfMemory => refuse(req, alloc, headers, .internal_server_error, "Internal Server Error"),
        };
        defer conns.removeBridge(srv.io, &session);
        const kc = srv.klippy_ctx orelse return refuse(req, alloc, headers, .service_unavailable, "Failed to open connection to Klippy");
        var bridge = req.respondWebSocket(.{ .key = key }) catch |err| {
            std.log.warn("klippysocket upgrade handshake failed: {s}", .{@errorName(err)});
            return;
        };
        bridge.flush() catch |err| {
            std.log.warn("klippysocket upgrade flush failed: {s}", .{@errorName(err)});
            return;
        };
        kc.serveBridge(srv.io, &bridge, &session, &out);
        return;
    }

    const conn = prepareWebSocket(srv, conns, creds, alloc) catch |err| return refuse(req, alloc, headers, if (err == error.TooManyConnections) .service_unavailable else .internal_server_error, if (err == error.TooManyConnections) "Maximum Number of Websocket Connections Reached" else "Internal Server Error");
    defer conns.remove(srv.io, conn);
    var ws_srv = ws.WsServer{
        .io = srv.io,
        .dispatcher = srv.dispatcher,
        .conns = conns,
        .klippy = srv.klippy_ctx,
        .auth = srv.auth,
        .writer = &out,
        .reader = s_r,
        .extensions = srv.extensions_ctx,
    };
    ws.serveWebSocket(&ws_srv, req, key, conn);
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
fn prepareBridge(srv: *Server, conns: *connections.Connections, creds: HttpCreds, bridge: *connections.Bridge, alloc: std.mem.Allocator) !void {
    resolvePeers(srv, creds);
    srv.core.lock(srv.io);
    defer srv.core.unlock(srv.io);
    if (conns.sockets(srv.io) >= srv.max_websocket_connections) return error.TooManyConnections;
    try conns.addBridge(srv.io, bridge, switch (authenticateCached(srv, .HTTP, creds, alloc, true)) {
        .unauthorized => return error.Unauthorized,
        .anonymous => null,
        .user => |name| name,
    });
}

/// Keep authentication and registry insertion ordered with logout handlers.
fn prepareWebSocket(srv: *Server, conns: *connections.Connections, creds: HttpCreds, alloc: std.mem.Allocator) !*connections.Connection {
    resolvePeers(srv, creds);
    srv.core.lock(srv.io);
    defer srv.core.unlock(srv.io);
    if (conns.sockets(srv.io) >= srv.max_websocket_connections) return error.TooManyConnections;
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

test "bridges and WebSockets share one connection limit" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var dispatcher = jsonrpc.Dispatcher.init(alloc);
    defer dispatcher.deinit();
    var reg = Registry.init(alloc, &dispatcher);
    defer reg.deinit();
    var conns = connections.Connections.init(alloc, &core);
    defer conns.deinit(io);
    var srv: Server = .{ .io = io, .core = &core, .reg = &reg, .dispatcher = &dispatcher, .max_websocket_connections = 2 };
    var bridges: [2]connections.Bridge = @splat(.{ .client = undefined });
    try prepareBridge(&srv, &conns, .{}, &bridges[0], alloc);
    const conn = try prepareWebSocket(&srv, &conns, .{}, alloc);
    try std.testing.expectEqual(@as(usize, 2), conns.sockets(io));
    try std.testing.expectEqual(@as(usize, 1), conns.count(io));
    try std.testing.expectError(error.TooManyConnections, prepareWebSocket(&srv, &conns, .{}, alloc));
    try std.testing.expectError(error.TooManyConnections, prepareBridge(&srv, &conns, .{}, &bridges[1], alloc));
    conns.removeBridge(io, &bridges[0]);
    try prepareBridge(&srv, &conns, .{}, &bridges[1], alloc);
    conns.remove(io, conn);
    conns.removeBridge(io, &bridges[1]);
    try std.testing.expectEqual(@as(usize, 0), conns.sockets(io));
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
            var bridges: [2]connections.Bridge = undefined;
            var open: [bridges.len]bool = @splat(false);
            defer for (&bridges, open) |*bridge, is_open| if (is_open) conns.removeBridge(io, bridge);
            for (0..16) |i| {
                const slot = smith.valueRangeAtMostWithHash(u8, 0, live.len + bridges.len - 1, @intCast(i + 1));
                if (slot >= live.len) {
                    const k = slot - live.len;
                    if (open[k]) conns.removeBridge(io, &bridges[k]) else {
                        bridges[k] = .{ .client = undefined };
                        prepareBridge(&srv, &conns, .{}, &bridges[k], alloc) catch |err| {
                            if (err != error.TooManyConnections) return err;
                            try std.testing.expectEqual(@as(usize, limit), conns.sockets(io));
                            continue;
                        };
                    }
                    open[k] = !open[k];
                } else if (live[slot]) |conn| {
                    conns.remove(io, conn);
                    live[slot] = null;
                } else {
                    live[slot] = prepareWebSocket(&srv, &conns, .{}, alloc) catch |err| switch (err) {
                        error.TooManyConnections => blk: {
                            try std.testing.expectEqual(@as(usize, limit), conns.sockets(io));
                            break :blk null;
                        },
                        else => return err,
                    };
                }
                try std.testing.expect(conns.sockets(io) <= limit);
            }
        }
    }.run, .{});
}

/// Strip a scheme's default port (`:80` for http, `:443` for https) so
/// `http://host` and `host:80` compare equal as the same origin.
fn stripDefaultPort(netloc: []const u8, default_port: []const u8) []const u8 {
    if (default_port.len != 0 and netloc.len > default_port.len and std.mem.endsWith(u8, netloc, default_port)) {
        const prefix = netloc[0 .. netloc.len - default_port.len];
        if (prefix.len != 0 and (prefix[prefix.len - 1] == ']' or std.mem.findScalar(u8, prefix, ':') == null)) return prefix;
    }
    return netloc;
}

/// Split an Origin URL's authority after the optional `scheme://` prefix.
/// `netloc` keeps any userinfo; `hostport` strips it; `plain` is true when
/// nothing follows the authority and no userinfo was present.
fn originAuthority(origin: []const u8) struct { netloc: []const u8, hostport: []const u8, plain: bool } {
    const after_scheme = if (std.mem.find(u8, origin, "://")) |i| origin[i + 3 ..] else origin;
    const netloc = after_scheme[0 .. std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len];
    const hostport = if (std.mem.findScalar(u8, netloc, '@')) |at| netloc[at + 1 ..] else netloc;
    return .{ .netloc = netloc, .hostport = hostport, .plain = hostport.len == after_scheme.len };
}

/// Tornado `WebSocketHandler.check_origin` with Moonraker's CORS fallback: no
/// origin, or one whose host[:port] equals the Host header, is allowed;
/// otherwise CORS patterns or trusted Origin IPs must allow it. A pattern that
/// names no host counts if `allow_wildcard` is set or the page is on the host of
/// the request, such as a web interface on port 80.
fn originAllowed(cors_domains: []const []const u8, origin: ?[]const u8, host: ?[]const u8, auth: ?*const authz.AuthCtx, allow_wildcard: bool) bool {
    const o = origin orelse return true;
    const scheme_sep = std.mem.find(u8, o, "://");
    const default_port: []const u8 = if (scheme_sep) |i|
        if (std.ascii.eqlIgnoreCase(o[0..i], "http")) ":80" else if (std.ascii.eqlIgnoreCase(o[0..i], "https")) ":443" else ""
    else
        "";
    const netloc = originAuthority(o).netloc;
    if (host) |h| if (std.ascii.eqlIgnoreCase(stripDefaultPort(netloc, default_port), stripDefaultPort(h, default_port))) return true;
    return corsOriginAllowed(cors_domains, o, auth, allow_wildcard or (host != null and sameHostName(o, host.?)));
}

/// What the browser says about the page that sent a request, from
/// `Sec-Fetch-Site`. Pages cannot set or change this header, and it stays true
/// behind a reverse proxy that rewrites Host. Browsers send it to HTTPS
/// and loopback addresses only.
const FetchSite = enum {
    same_origin,
    same_site,
    /// Absent, `cross-site`, `none` or unknown: no reason to trust the page.
    other,

    fn parse(value: []const u8) FetchSite {
        if (std.mem.eql(u8, value, "same-origin")) return .same_origin;
        if (std.mem.eql(u8, value, "same-site")) return .same_site;
        return .other;
    }
};

/// True if a state-changing HTTP request may run. Besides the origins of
/// `originAllowed`, a page of the same origin may always change things. With a
/// wildcard in `cors_domains`, so may a page of the same site (another port or
/// subdomain), on the host name of the request, or with a name of the home network.
fn changeAllowed(cors_domains: []const []const u8, origin: ?[]const u8, host: ?[]const u8, site: FetchSite, auth: ?*const authz.AuthCtx) bool {
    return switch (site) {
        .same_origin => true,
        .same_site => originAllowed(cors_domains, origin, host, auth, true),
        .other => originAllowed(cors_domains, origin, host, auth, if (origin) |o| onHomeNetwork(o) else false),
    };
}

/// Endings of names that only a home network resolves. No public website can
/// have one: the public DNS has none of them. `.lan` and `.home` are not formally
/// reserved. Endings of public domains, such as `fritz.box`, do not belong here.
const home_suffixes = [_][]const u8{ ".lan", ".local", ".home", ".home.arpa", ".internal", ".localdomain" };

/// True if a web page's `origin` has a name that ends in one of `home_suffixes`.
fn onHomeNetwork(origin: []const u8) bool {
    const parts = originAuthority(origin);
    const name = withoutPort(parts.hostport);
    if (!parts.plain) return false;
    for (home_suffixes) |suffix| {
        if (name.len > suffix.len and std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    }
    return false;
}

/// True if a web page's `origin` and the Host header name one host, whatever the
/// ports. Browsers send neither user info nor a path; such an origin never matches.
fn sameHostName(origin: []const u8, host: []const u8) bool {
    const parts = originAuthority(origin);
    const name = withoutPort(parts.hostport);
    return parts.plain and name.len != 0 and std.ascii.eqlIgnoreCase(name, withoutPort(host));
}

/// `authority` without its port. An IPv6 literal keeps its brackets.
fn withoutPort(authority: []const u8) []const u8 {
    if (std.mem.startsWith(u8, authority, "[")) return authority[0 .. (std.mem.findScalar(u8, authority, ']') orelse return authority) + 1];
    return authority[0 .. std.mem.findScalar(u8, authority, ':') orelse authority.len];
}

/// Parsed single `Range: bytes=` request: `.satisfiable(start, end_incl)`,
/// `.unsatisfiable` (416), or `.ignore` (serve the full body with 200:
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

/// The `Content-Type` of a download with the file `extension`. Browsers refuse a
/// style sheet or an SVG image with another type, as in the themes of the web
/// interfaces. HTML and scripts stay plain bytes: they could be uploads.
fn downloadType(extension: []const u8) []const u8 {
    const types: std.StaticStringMapWithEql([]const u8, std.ascii.eqlIgnoreCase) = .initComptime(.{
        .{ ".avif", "image/avif" },
        .{ ".bmp", "image/bmp" },
        .{ ".cfg", "text/plain" },
        .{ ".conf", "text/plain" },
        .{ ".css", "text/css" },
        .{ ".csv", "text/csv" },
        .{ ".gcode", "text/plain" },
        .{ ".gif", "image/gif" },
        .{ ".ico", "image/vnd.microsoft.icon" },
        .{ ".ini", "text/plain" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".jpg", "image/jpeg" },
        .{ ".json", "application/json" },
        .{ ".log", "text/plain" },
        .{ ".md", "text/markdown" },
        .{ ".mp4", "video/mp4" },
        .{ ".otf", "font/otf" },
        .{ ".pdf", "application/pdf" },
        .{ ".png", "image/png" },
        .{ ".svg", "image/svg+xml" },
        .{ ".ttf", "font/ttf" },
        .{ ".txt", "text/plain" },
        .{ ".webm", "video/webm" },
        .{ ".webp", "image/webp" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".yaml", "text/yaml" },
        .{ ".yml", "text/yaml" },
        .{ ".zip", "application/zip" },
    });
    return types.get(extension) orelse "application/octet-stream";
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
    try std.Uri.Component.percentEncode(w, name, isUnreserved);
    return out.toOwnedSlice();
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// URL of the stored upload `rel` of `root` below `prefix`, on the host the
/// client named.
fn uploadLocation(alloc: std.mem.Allocator, creds: HttpCreds, use_xheaders: bool, prefix: []const u8, root: []const u8, rel: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{s}://{s}/{s}/{s}/", .{ requestScheme(creds, use_xheaders), creds.host orelse "127.0.0.1", prefix, root });
    try std.Uri.Component.percentEncode(w, rel, struct {
        fn plain(c: u8) bool {
            return c == '/' or isUnreserved(c);
        }
    }.plain);
    return out.toOwnedSlice();
}

/// `https` when a trusted proxy header says so. The last of a list counts, as
/// in tornado: the nearest proxy wrote it.
fn requestScheme(creds: HttpCreds, use_xheaders: bool) []const u8 {
    if (!use_xheaders) return "http";
    const header = creds.x_scheme orelse creds.x_forwarded_proto orelse return "http";
    const last = if (std.mem.findScalarLast(u8, header, ',')) |comma| header[comma + 1 ..] else header;
    return if (std.mem.eql(u8, std.mem.trim(u8, last, " \t"), "https")) "https" else "http";
}

/// Stream a file from disk to the HTTP response in 64 KB chunks, with
/// content-length set from the file size, so a download uses constant memory
/// regardless of file size. Replies 404 if the file can't be opened. A satisfiable
/// single `Range` request answers 206 with `Content-Range` (Tornado's
/// StaticFileHandler parity); an unsatisfiable one answers 416, and a matching
/// `If-Modified-Since` 304. Returns the status sent.
fn sendFileStreaming(io: Io, req: *std.http.Server.Request, file_request: file_manager.Resolved, creds: HttpCreds, alloc: std.mem.Allocator, headers: []const std.http.Header) !std.http.Status {
    const f = file_request.openFile(io, alloc) catch |err| {
        if (err == error.Forbidden) return sendError(req, alloc, headers, .forbidden, "Forbidden");
        if (err != error.FileNotFound and err != error.NotFound and err != error.NotDir) {
            std.log.warn("file download open failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
        }
        return sendError(req, alloc, headers, .not_found, "Not Found");
    };
    defer f.close(io);
    const st = f.stat(io) catch |err| {
        std.log.warn("file download stat failed for {s} ({s})", .{ file_request.abs, @errorName(err) });
        return sendError(req, alloc, headers, .internal_server_error, "Read error");
    };

    var date_buf: [29]u8 = undefined;
    const last_modified = httpDate(&date_buf, st.mtime.toSeconds());
    const wanted = downloadRange(creds, st.size, last_modified);
    const range: ByteRange = if (wanted == .range) wanted.range else .ignore;
    if (range == .unsatisfiable) {
        const content_range: std.http.Header = .{ .name = "Content-Range", .value = try alloc.print("bytes */{d}", .{st.size}) };
        return sendError(req, alloc, try std.mem.concat(alloc, std.http.Header, &.{ headers, &.{content_range} }), .range_not_satisfiable, "Range Not Satisfiable");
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
        if (start > 0) try fr.seekTo(start);
    }
    var list: std.ArrayList(std.http.Header) = try .initCapacity(alloc, headers.len + 5);
    list.appendSliceAssumeCapacity(headers);
    const extension = std.Io.Dir.path.extension(file_request.rel);
    const mime = downloadType(extension);
    for (list.items) |*header| {
        if (std.ascii.eqlIgnoreCase(header.name, "content-type")) header.value = mime;
    }
    list.appendAssumeCapacity(.{ .name = "Accept-Ranges", .value = "bytes" });
    list.appendAssumeCapacity(.{ .name = "Last-Modified", .value = last_modified });
    list.appendAssumeCapacity(.{ .name = "Content-Disposition", .value = try attachmentHeader(alloc, std.Io.Dir.path.basename(file_request.rel)) });
    // Downloads are inert bytes, never a document in this origin: sandbox
    // the response so a served .svg/.html (custom macros, uploads) cannot
    // run script under the API origin even if a client sniffs past the
    // type and nosniff. JSON responses keep the shared set.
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
    if (req.head.method == .HEAD or status == .not_modified) {
        try bw.flush();
        return status;
    }
    // Send the advertised size; growth is ignored and truncation aborts the response.
    try fr.interface.streamExact64(&bw.writer, length);
    try bw.end();
    return status;
}

fn sendError(req: *std.http.Server.Request, alloc: std.mem.Allocator, headers: []const std.http.Header, status: std.http.Status, message: []const u8) !std.http.Status {
    try req.respond(try errorBody(alloc, @backingInt(status), message), .{ .status = status, .extra_headers = headers });
    return status;
}

/// Host of an authority string without port; an IPv6 literal keeps its
/// brackets and port.
fn hostFromAuthority(rest: []const u8) []const u8 {
    if (std.mem.findScalar(u8, rest, ']') != null) return rest;
    return rest[0 .. std.mem.findScalar(u8, rest, ':') orelse rest.len];
}

/// Host of `origin` without scheme, user info and port; an IPv6 literal keeps
/// its brackets and port.
fn originHost(origin: []const u8) []const u8 {
    return hostFromAuthority(originAuthority(origin).hostport);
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
pub fn corsPatternNamesNoHost(pattern: []const u8) bool {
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
    // Authority with port (for host:port patterns) alongside stripped host.
    // Browsers send scheme://authority only; anything longer could smuggle a
    // permitted name past a wildcard.
    const auth_parts = originAuthority(origin);
    const authority = auth_parts.hostport;
    const host = hostFromAuthority(authority);
    const plain = auth_parts.plain;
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
    const raw = (uri.host orelse return false).percent_encoded;
    const host = if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']') raw[1 .. raw.len - 1] else raw;
    const ip = net.IpAddress.parseIp4(host, 0) catch net.IpAddress.parseIp6(host, 0) catch return false;
    return trusted.isTrusted(ip);
}

const base_response_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=UTF-8" },
    // An uploaded file served by a download route must not be sniffed into
    // active content, and no other origin may frame a response.
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "X-Frame-Options", .value = "DENY" },
    .{ .name = "Referrer-Policy", .value = "no-referrer" },
    // Shared caches must not serve one origin's grant to another.
    .{ .name = "Vary", .value = "Origin" },
};

/// The headers of every response, plus the CORS allow headers (echoing
/// `origin`) when it is permitted. Allocated in `alloc`; `origin` is borrowed.
fn buildResponseHeaders(alloc: std.mem.Allocator, cors_domains: []const []const u8, origin: ?[]const u8, auth: ?*const authz.AuthCtx) ![]const std.http.Header {
    const o = origin orelse return &base_response_headers;
    // Control bytes in a reflected value would split the response.
    for (o) |c| if (std.ascii.isControl(c)) return &base_response_headers;
    // An origin that only a wildcard admits gets no credentials: otherwise any
    // website could read authenticated responses.
    const allow_credentials = corsOriginAllowed(cors_domains, o, auth, false);
    if (!allow_credentials and !corsOriginAllowed(cors_domains, o, auth, true)) return &base_response_headers;
    var list: std.ArrayList(std.http.Header) = try .initCapacity(alloc, base_response_headers.len + 4);
    list.appendSliceAssumeCapacity(&base_response_headers);
    list.appendAssumeCapacity(.{ .name = "Access-Control-Allow-Origin", .value = o });
    if (allow_credentials) list.appendAssumeCapacity(.{ .name = "Access-Control-Allow-Credentials", .value = "true" });
    list.appendAssumeCapacity(.{ .name = "Access-Control-Allow-Methods", .value = "GET, POST, DELETE, OPTIONS" });
    list.appendAssumeCapacity(.{ .name = "Access-Control-Allow-Headers", .value = "Origin, Accept, Content-Type, X-Requested-With, X-CRSF-Token, Authorization, X-Access-Token, X-Api-Key" });
    return list.items;
}

/// Extract the auth credentials Moonraker recognizes from the request:
///   * JWT: "Authorization: Bearer <t>" / "X-Access-Token" / "?access_token="
///   * Oneshot: "?token="
///   * API key: "X-Api-Key"
/// plus the client headers the transport needs. When `borrow_head` is true
/// (bodyless non-upgrade GET/HEAD), slices borrow `req.head_buffer` directly;
/// otherwise they are duped into `alloc` so they survive the body read.
fn extractCreds(req: *std.http.Server.Request, target: []const u8, alloc: std.mem.Allocator, borrow_head: bool) !HttpCreds {
    var creds = HttpCreds{};

    var it = req.iterateHeaders();
    while (it.next()) |h| {
        switch (h.name.len) {
            4 => {
                if (std.ascii.eqlIgnoreCase(h.name, "host")) {
                    creds.host = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            5 => {
                if (std.ascii.eqlIgnoreCase(h.name, "range")) {
                    creds.range = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            6 => {
                if (std.ascii.eqlIgnoreCase(h.name, "origin")) {
                    creds.origin = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            8 => {
                if (std.ascii.eqlIgnoreCase(h.name, "x-scheme")) {
                    creds.x_scheme = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                } else if (std.ascii.eqlIgnoreCase(h.name, "if-range")) {
                    creds.if_range = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            9 => {
                if (std.ascii.eqlIgnoreCase(h.name, "x-api-key")) {
                    creds.api_key = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                } else if (std.ascii.eqlIgnoreCase(h.name, "x-real-ip")) {
                    creds.x_real_ip = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            12 => {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                    creds.content_type = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            13 => {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                    // Other schemes (a reverse proxy's Basic credentials) are not ours.
                    const bearer = "Bearer ";
                    if (std.mem.startsWith(u8, h.value, bearer)) creds.jwt = if (borrow_head) h.value[bearer.len..] else try alloc.dupe(u8, h.value[bearer.len..]);
                }
            },
            14 => {
                if (std.ascii.eqlIgnoreCase(h.name, "x-access-token")) {
                    if (creds.jwt == null) creds.jwt = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                } else if (std.ascii.eqlIgnoreCase(h.name, "sec-fetch-site")) {
                    creds.fetch_site = .parse(h.value);
                }
            },
            15 => {
                if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-for")) {
                    creds.x_forwarded_for = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                } else if (std.ascii.eqlIgnoreCase(h.name, "idempotency-key")) {
                    if (h.value.len != 0) creds.idempotency_key = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            17 => {
                if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-proto")) {
                    creds.x_forwarded_proto = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                } else if (std.ascii.eqlIgnoreCase(h.name, "if-modified-since")) {
                    creds.if_modified_since = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            20 => {
                if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-origin")) {
                    if (creds.origin == null) creds.origin = if (borrow_head) h.value else try alloc.dupe(u8, h.value);
                }
            },
            else => {},
        }
    }

    // Query params: access_token (JWT) and token (oneshot). Scan raw pairs so
    // unrelated parameters are neither decoded nor put in an ObjectMap.
    if (target.len > 1 and target[0] == '?') {
        var query = target[1..];
        if (std.mem.findScalar(u8, query, '#')) |h| query = query[0..h];
        const jwt_from_header = creds.jwt != null;
        var pairs = std.mem.splitScalar(u8, query, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.findScalar(u8, pair, '=');
            const key = if (eq) |e| pair[0..e] else pair;
            const raw_val = if (eq) |e| pair[e + 1 ..] else "";
            if (!jwt_from_header and std.mem.eql(u8, key, "access_token")) {
                creds.jwt = decodeUriPart(alloc, raw_val, true) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidParams => null,
                };
            } else if (std.mem.eql(u8, key, "token")) {
                creds.oneshot = decodeUriPart(alloc, raw_val, true) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidParams => null,
                };
            }
        }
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
/// Cap on an optional RFC 2046 preamble before the opening boundary line.
const max_preamble_bytes = 16 * 1024;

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
    // in the request arena: large gcode files would otherwise spike RSS by their
    // full size. The streamed body is HTTP-only (serveConnInner); non-streaming
    // consumers of the Response (tests / INTERNAL transport) see an empty body.
    const log_file = file_manager.resolveLogFile(fctx, srv.io, alloc, request_path) catch |err| return fileErrResponse(alloc, err);
    const resolved = if (log_file) |log| log else file_manager.resolveRequestPath(fctx, alloc, request_path) catch |err| {
        // The text and status are for the file requests, not for a download.
        error_text.clear();
        if (err == error.InvalidParams) return errorResponse(alloc, .not_found, "Not Found");
        return fileErrResponse(alloc, err);
    };
    // Verify the file exists here so the 404 is correct for ALL consumers, not
    // only the streaming HTTP path (which opens it again).
    const probe = resolved.openFile(srv.io, alloc) catch |err| {
        if (err == error.Forbidden or err == error.InvalidParams) return fileErrResponse(alloc, err);
        const found = resolved.stat(srv.io, alloc) catch null;
        if (found != null and found.?.kind == .directory and std.mem.findScalar(u8, request_path, '/') != null) return errorResponse(alloc, .forbidden, "Forbidden");
        return errorResponse(alloc, .not_found, "Not Found");
    };
    probe.close(srv.io);
    return .{ .status = .ok, .body = "", .file_request = resolved };
}

fn fileErrResponse(alloc: std.mem.Allocator, err: anyerror) !Response {
    const reply = try jsonrpc.handlerErrorReply(err, .null, alloc);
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
/// works in bounded memory regardless of the part size (a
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

fn streamPart(r: *std.Io.Reader, out: ?*std.Io.Writer, sep: []const u8, max: usize, alloc: std.mem.Allocator) !?Response {
    streamUntilSeparator(r, out, sep, max) catch |err| {
        const status, const message = uploadStreamFailure(err);
        return try errorResponse(alloc, status, message);
    };
    return null;
}

/// Stream a multipart/form-data upload straight from the socket to disk, so a
/// large gcode upload runs in constant memory instead of buffering the whole body
/// in the request arena. Form fields may precede or follow the staged file.
/// The caller authenticates first and sends the response.
fn handleUploadStreaming(
    srv: *Server,
    fctx: *file_manager.FileCtx,
    req: *std.http.Server.Request,
    creds: HttpCreds,
    alloc: std.mem.Allocator,
    /// The sender, for the history of the print; null when not known.
    user: ?[]const u8,
    /// Path below which the `Location` header names the file.
    location_prefix: []const u8,
) !Response {
    const io = srv.io;
    var rbuf: [64 * 1024]u8 = undefined;
    const r = req.readerExpectContinue(&rbuf) catch |err| switch (err) {
        error.HttpExpectationFailed => unreachable, // serveConnInner refused it
        error.WriteFailed => return err,
    };

    const header_boundary = if (creds.content_type) |ct| extractHeaderParam(alloc, ct, "boundary") else null;
    const expected_line = if (header_boundary) |b| blk: {
        if (b.len == 0 or b.len + 2 > max_boundary_line) return errorResponse(alloc, .bad_request, "Invalid upload form");
        break :blk try alloc.print("--{s}", .{b});
    } else null;

    // Opening boundary line ("--<boundary>\r\n"). When Content-Type supplies a
    // boundary, match it strictly and allow a bounded RFC 2046 preamble before it.
    const first = r.takeDelimiterInclusive('\n') catch return errorResponse(alloc, .bad_request, "Invalid upload form");
    var boundary_line = std.mem.trimEnd(u8, first, "\r\n");
    if (expected_line) |expected| {
        if (!std.mem.eql(u8, boundary_line, expected)) {
            var skipped: usize = first.len;
            while (skipped < max_preamble_bytes) {
                const line = r.takeDelimiterInclusive('\n') catch return errorResponse(alloc, .bad_request, "Invalid upload form");
                skipped += line.len;
                const trimmed = std.mem.trimEnd(u8, line, "\r\n");
                if (std.mem.eql(u8, trimmed, expected)) {
                    boundary_line = expected;
                    break;
                }
            } else return errorResponse(alloc, .bad_request, "Invalid upload form");
        }
    }
    // An over-long boundary would make the separator outgrow the read buffer.
    if (!std.mem.startsWith(u8, boundary_line, "--") or boundary_line.len <= 2 or boundary_line.len > max_boundary_line) return errorResponse(alloc, .bad_request, "Invalid upload form");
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
        if (parts_seen > max_upload_parts) return errorResponse(alloc, .bad_request, "Invalid upload form");
        // Part headers: lines until a blank line.
        var disp: ?[]const u8 = null;
        for (0..max_part_header_lines) |_| {
            const line = r.takeDelimiterInclusive('\n') catch return errorResponse(alloc, .bad_request, "Invalid upload form");
            const l = std.mem.trimEnd(u8, line, "\r\n");
            if (l.len == 0) break;
            if (disp == null and std.ascii.startsWithIgnoreCase(l, "content-disposition:")) disp = try alloc.dupe(u8, l);
        } else return errorResponse(alloc, .bad_request, "Invalid upload form");
        const cd = disp orelse return errorResponse(alloc, .bad_request, "Invalid upload form");

        const upload_filename = extractUploadFilename(alloc, cd) catch
            return errorResponse(alloc, .bad_request, "Invalid upload filename encoding");
        if (upload_filename) |filename| {
            if (file_name != null) return errorResponse(alloc, .bad_request, "Only one upload file is permitted");
            file_name = try alloc.dupe(u8, filename);
            // Stream the file straight to disk without creating directories
            // before later form fields (`root`, `path`) arrive: clients such as
            // Fluidd send `file` (with a nested filename like `mod_data/user.cfg`)
            // before `root=config`. Stage directly in the destination directory
            // only when it already exists and the root is known (or top-level
            // gcodes), else stage in a writable root and let `finishUpload`
            // relocate it once every field has been read.
            const root_name = root_field orelse "gcodes";
            const req_path = if (path_field) |p|
                try alloc.print("{s}/{s}/{s}", .{ root_name, std.mem.trim(u8, p, "/"), filename })
            else
                try alloc.print("{s}/{s}", .{ root_name, filename });
            const explicit_root = root_field != null;
            if (explicit_root or (path_field == null and std.mem.findScalar(u8, std.mem.trim(u8, filename, "/"), '/') == null)) {
                if (file_manager.resolveRequestPath(fctx, alloc, req_path)) |res| {
                    if (!res.root.full_access or res.rel.len == 0) {
                        if (explicit_root) return errorResponse(alloc, .bad_request, "Invalid upload path");
                    } else if (res.parent(io, alloc, .{ .make_path = false, .follow_leaf = true })) |parent| {
                        upload_parent = parent;
                        staged_destination = res;
                    } else |err| if (explicit_root and err != error.FileNotFound) {
                        return errorResponse(alloc, .bad_request, "Invalid upload path");
                    }
                } else |_| if (explicit_root) {
                    return errorResponse(alloc, .bad_request, "Invalid upload path");
                }
            }
            if (upload_parent == null) {
                const stage_root = blk: {
                    if (root_field) |rname| if (fctx.findRoot(rname)) |rt| if (rt.full_access) break :blk rt;
                    if (fctx.findRoot("gcodes")) |rt| if (rt.full_access) break :blk rt;
                    for (fctx.roots) |rt| if (rt.full_access) break :blk rt;
                    return errorResponse(alloc, .bad_request, "Invalid upload path");
                };
                const stage_res: file_manager.Resolved = .{ .root = stage_root, .rel = "upload", .abs = stage_root.path };
                upload_parent = stage_res.parent(io, alloc, .{ .make_path = false }) catch return errorResponse(alloc, .bad_request, "Invalid upload path");
                staged_destination = null;
            }
            staged = upload_parent.?.dir.createFileAtomic(io, upload_parent.?.name, .{ .replace = true }) catch return errorResponse(alloc, .internal_server_error, "Write error");
            var wbuf2: [32 * 1024]u8 = undefined;
            var fw = staged.?.file.writer(io, &wbuf2);
            if (try streamPart(r, &fw.interface, part_sep, max_upload_bytes, alloc)) |resp| return resp;
            fw.interface.flush() catch return errorResponse(alloc, .internal_server_error, "Write error");
            staged.?.file.sync(io) catch return errorResponse(alloc, .internal_server_error, "Write error");
        } else if (extractDispositionField(alloc, cd, "name")) |n| {
            // Small field value. Print/select fields may follow the file part.
            var vb: std.Io.Writer.Allocating = .init(alloc);
            if (try streamPart(r, &vb.writer, part_sep, max_field_bytes, alloc)) |resp| return resp;
            if (std.mem.eql(u8, n, "root")) {
                const trimmed = std.mem.trim(u8, vb.written(), " \t\r\n");
                if (trimmed.len != 0) root_field = try std.ascii.allocLowerString(alloc, trimmed);
            } else if (std.mem.eql(u8, n, "path")) {
                path_field = vb.written();
            } else if (std.mem.eql(u8, n, "plateindex")) {
                plate_index = vb.written();
            } else if (std.mem.eql(u8, n, "checksum")) {
                checksum = vb.written();
            } else if (std.mem.eql(u8, n, "print")) {
                const value = std.mem.trim(u8, vb.written(), " \t\r\n");
                if (value.len == 0) {
                    print_requested = false;
                } else {
                    var params: std.json.ObjectMap = .empty;
                    try params.put(alloc, "print", .{ .string = value });
                    print_requested = @import("../json/params.zig").required(bool, .{ .object = params }, "print") catch
                        return errorResponse(alloc, .bad_request, "Invalid print argument");
                }
            }
        } else {
            // Unknown field: discard, but still bound it so it can't run forever.
            if (try streamPart(r, null, part_sep, max_field_bytes, alloc)) |resp| return resp;
        }

        // After the separator: "--" terminates the body; otherwise "\r\n" then the next part.
        const lead = r.peek(2) catch return errorResponse(alloc, .bad_request, "Invalid upload form");
        if (lead[0] == '-' and lead[1] == '-') {
            // Drain the closing "--\r\n" (and any chunked trailer) so closing
            // the socket does not send a TCP RST while unread bytes remain.
            _ = r.discardShort(max_discarded_body) catch {};
            break :parts;
        }
        if (!std.mem.eql(u8, lead, "\r\n")) return errorResponse(alloc, .bad_request, "Invalid upload form");
        r.toss(2);
    }

    const filename = file_name orelse return errorResponse(alloc, .bad_request, "No file name specified in upload form");
    // The field may follow the file, so hash the staged copy, and only on request.
    if (checksum.len != 0) {
        const actual = stagedSha256(io, &staged.?) catch |err| {
            std.log.warn("upload checksum read failed ({s})", .{@errorName(err)});
            return errorResponse(alloc, .internal_server_error, "Read error");
        };
        if (!std.ascii.eqlIgnoreCase(&actual, checksum)) {
            const message = try alloc.print("File checksum mismatch: expected {f}, calculated {s}", .{ std.ascii.hexEscape(checksum[0..@min(checksum.len, 64)], .lower), &actual });
            return errorResponse(alloc, .unprocessable_entity, message);
        }
    }
    error_text.clear();
    const res = file_manager.finishUpload(fctx, alloc, &staged.?, staged_destination, root_field orelse "gcodes", path_field orelse "", filename, plate_index) catch |err| {
        const status: std.http.Status, const message: []const u8 = switch (err) {
            error.FileInUse => .{ .forbidden, "File currently in use" },
            error.Forbidden => .{ .forbidden, "Path forbidden" },
            error.InvalidParams => .{ .bad_request, "Invalid upload path" },
            error.IsDir => .{ .bad_request, "A directory has the name of the upload" },
            error.UploadChanged => .{ .conflict, "Upload storage changed during upload" },
            // std.zip rejected the client's packaged (.gcode.3mf) upload.
            error.ZipNoEndRecord,
            error.ZipInvalid,
            error.ZipTruncated,
            error.ZipBadCdOffset,
            error.ZipBadCd64Size,
            error.ZipBadDirectorySize,
            error.ZipCdOversized,
            error.ZipCdUndersized,
            error.ZipBadFilename,
            error.ZipFilenameHasBackslash,
            error.ZipBadExtraFieldSize,
            error.ZipBadFileOffset,
            error.ZipMismatchVersionNeeded,
            error.ZipMismatchFlags,
            error.ZipMismatchCrc32,
            error.ZipMismatchCompLen,
            error.ZipMismatchUncompLen,
            error.ZipMismatchFilenameLen,
            error.ZipDecompressTruncated,
            error.UnsupportedCompressionMethod,
            error.ZipEncryptionUnsupported,
            error.ZipMultiDiskUnsupported,
            error.EndOfStream,
            => .{ .bad_request, "Invalid archive" },
            // errorReply maps the other packaged-upload errors to 4xx.
            else => mapped: {
                const reply = try jsonrpc.handlerErrorReply(err, .null, alloc);
                if (reply.status.class() == .client_error) break :mapped .{ reply.status, reply.message };
                std.log.warn("finishUpload failed: {s}", .{@errorName(err)});
                break :mapped .{ .internal_server_error, "Write error" };
            },
        };
        return errorResponse(alloc, status, message);
    };
    const packaged = fctx.print_config.profile == .forge_x and std.mem.eql(u8, root_field orelse "gcodes", "gcodes") and @import("../components/gcode_3mf.zig").isPackaged(filename);
    if (packaged) {
        if (print_requested) fctx.promptUpload(alloc, "stage", filename, "Starting print...");
        fctx.promptUpload(alloc, "close", filename, "");
    }
    // notify_filelist_changed + result build run under Core (emitLocked assumes it).
    const result = srv.core.run(io, file_manager.buildUploadResult, .{ fctx, alloc, res, print_requested, user }) catch |err| {
        std.log.warn("upload '{s}' post-write failed: {s}", .{ filename, @errorName(err) });
        return errorResponse(alloc, .internal_server_error, "Write error");
    };
    if (packaged and print_requested and !result.object.get("print_started").?.bool and !result.object.get("print_queued").?.bool)
        fctx.promptUpload(alloc, "failed", filename, "Print did not start. The file was saved.");
    // Moonraker's upload replies are not wrapped in `result`.
    return .{
        .status = .created,
        .body = try std.json.Stringify.valueAlloc(alloc, jv.StringifyValue{ .value = result }, .{}),
        .location = try uploadLocation(alloc, creds, srv.use_xheaders, location_prefix, res.root.name, res.rel),
    };
}

/// Extract a parameter (`key="value"` or `key=token`) from a header value
/// (`Content-Type` or `Content-Disposition`). Case-insensitive on `key`,
/// enforces parameter boundaries, allows optional whitespace around `=`, and
/// unescapes `\"`/`\\` inside quoted strings.
fn extractHeaderParam(alloc: std.mem.Allocator, headers: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    // Skip a leading header name such as "Content-Disposition:" only when the
    // prefix before ':' is a valid HTTP field-name token (so values like
    // filename="12:00.gcode" are never discarded).
    if (std.mem.findScalar(u8, headers, ':')) |colon| {
        const prefix = headers[0..colon];
        const is_field_name = prefix.len != 0 and for (prefix) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') break false;
        } else true;
        if (is_field_name) {
            pos = std.mem.findScalarPos(u8, headers, colon + 1, ';') orelse return null;
            pos += 1;
        }
    }
    while (pos < headers.len) {
        while (pos < headers.len and (headers[pos] == ' ' or headers[pos] == '\t' or headers[pos] == ';')) pos += 1;
        if (pos >= headers.len) return null;
        const name_start = pos;
        while (pos < headers.len and headers[pos] != '=' and headers[pos] != ';' and headers[pos] != ' ' and headers[pos] != '\t') pos += 1;
        const param_name = headers[name_start..pos];
        while (pos < headers.len and (headers[pos] == ' ' or headers[pos] == '\t')) pos += 1;
        if (pos >= headers.len or headers[pos] != '=') {
            pos = (std.mem.findScalarPos(u8, headers, pos, ';') orelse return null) + 1;
            continue;
        }
        pos += 1; // '='
        while (pos < headers.len and (headers[pos] == ' ' or headers[pos] == '\t')) pos += 1;
        const matches = std.ascii.eqlIgnoreCase(param_name, key);
        if (pos >= headers.len or headers[pos] == ';') {
            if (matches) return "";
            continue;
        }
        if (headers[pos] == '"') {
            const start = pos + 1;
            var i = start;
            var has_escape = false;
            while (i < headers.len) : (i += 1) {
                if (headers[i] == '\\' and i + 1 < headers.len) {
                    has_escape = true;
                    i += 1;
                } else if (headers[i] == '"') {
                    if (matches) {
                        if (!has_escape) return headers[start..i];
                        var out: std.Io.Writer.Allocating = .init(alloc);
                        var j = start;
                        while (j < i) : (j += 1) {
                            if (headers[j] == '\\' and j + 1 < i) j += 1;
                            out.writer.writeByte(headers[j]) catch {
                                out.deinit();
                                return null;
                            };
                        }
                        return out.toOwnedSlice() catch {
                            out.deinit();
                            return null;
                        };
                    }
                    pos = i + 1;
                    break;
                }
            } else return null;
            const next_semi = std.mem.findScalarPos(u8, headers, pos, ';') orelse return null;
            pos = next_semi + 1;
            continue;
        }
        const end = std.mem.findAnyPos(u8, headers, pos, "; \t\r\n") orelse headers.len;
        if (matches) return headers[pos..end];
        pos = (std.mem.findScalarPos(u8, headers, end, ';') orelse return null) + 1;
    }
    return null;
}

/// Extract a parameter from a Content-Disposition header line.
fn extractDispositionField(alloc: std.mem.Allocator, headers: []const u8, key: []const u8) ?[]const u8 {
    return extractHeaderParam(alloc, headers, key);
}

/// RFC 5987 `filename*` value: `charset'lang'percent-encoded`.
/// Only UTF-8 is accepted; other charsets and malformed values yield
/// null so the caller falls back to plain `filename`.
fn extractDispositionFieldStar(alloc: std.mem.Allocator, headers: []const u8) ?[]const u8 {
    const raw = extractDispositionField(alloc, headers, "filename*") orelse return null;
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
    const plain = extractDispositionField(alloc, headers, "filename") orelse return null;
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
            // Must return one of the typed errors or succeed: never panic, never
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
    try std.testing.expectEqualStrings("a b.gcode", extractDispositionField(a, "filename=\"a b.gcode\"", "filename").?);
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cd = "Content-Disposition: form-data; name=\"file\"; filename=\"a b.gcode\"";
    try std.testing.expectEqualStrings("a b.gcode", extractDispositionField(a, cd, "filename").?);
    try std.testing.expectEqualStrings("file", extractDispositionField(a, cd, "name").?);
    // Case-insensitive keys, whitespace around '=', unquoted tokens, escapes, and boundaries.
    try std.testing.expectEqualStrings("tok.gcode", extractDispositionField(a, "Content-Disposition: form-data; FILENAME = tok.gcode", "filename").?);
    try std.testing.expectEqualStrings("a\"b\\c.gcode", extractDispositionField(a, "Content-Disposition: form-data; filename=\"a\\\"b\\\\c.gcode\"", "filename").?);
    try std.testing.expect(extractDispositionField(a, "xname=\"evil\"; filename*=UTF-8''ok.gcode", "name") == null);
    try std.testing.expect(extractDispositionField(a, "xname=\"evil\"; filename*=UTF-8''ok.gcode", "filename") == null);
    try std.testing.expect(extractDispositionField(a, "form-data; name=\"a;filename=evil.gcode\"", "filename") == null);
    try std.testing.expectEqualStrings("12:00.gcode", extractDispositionField(a, "form-data; filename=\"12:00.gcode\"", "filename").?);
    try std.testing.expectEqualStrings("ok.gcode", extractDispositionField(a, "Content-Disposition: form-data; name=\"a\\\"b\"; filename=\"ok.gcode\"", "filename").?);
    // Boundary extraction from Content-Type (quoted and unquoted).
    try std.testing.expectEqualStrings("abc-123", extractHeaderParam(a, "multipart/form-data; boundary=\"abc-123\"", "boundary").?);
    try std.testing.expectEqualStrings("xyz", extractHeaderParam(a, "multipart/form-data; charset=utf-8; BOUNDARY=xyz", "boundary").?);
    // Missing key → null.
    try std.testing.expect(extractDispositionField(a, cd, "charset") == null);
    // Unterminated quote → null (no closing ").
    try std.testing.expect(extractDispositionField(a, "name=\"unterminated", "name") == null);
    // Key longer than the header → null, no overflow.
    const long_key: [128]u8 = @splat('x');
    try std.testing.expect(extractDispositionField(a, cd, &long_key) == null);
    // Empty value is valid and returns "".
    try std.testing.expectEqualStrings("", extractDispositionField(a, "name=\"\"", "name").?);
}

test "fuzz extractDispositionField: arbitrary header bytes never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var hdr: [256]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u32, 0, hdr.len, 1);
            smith.bytesWithHash(hdr[0..n], 2);
            inline for (.{ "filename", "name", "charset", "boundary" }) |key| {
                if (extractDispositionField(arena.allocator(), hdr[0..n], key)) |v| {
                    try std.testing.expect(v.len <= n);
                }
            }
        }
    }.run, .{});
}

test "fuzz extractDispositionFieldStar: arbitrary RFC5987 filename star yields valid UTF-8 or null" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const prefix = "Content-Disposition: form-data; name=\"file\"; filename*=";
            var hdr: [256]u8 = undefined;
            @memcpy(hdr[0..prefix.len], prefix);
            const tail_len = smith.valueRangeAtMostWithHash(u32, 0, hdr.len - prefix.len, 1);
            smith.bytesWithHash(hdr[prefix.len .. prefix.len + tail_len], 2);
            if (smith.valueWithHash(u8, 3) % 2 == 0 and tail_len + 8 < hdr.len - prefix.len) {
                const cs = "UTF-8''";
                @memcpy(hdr[prefix.len + tail_len ..][0..cs.len], cs);
                const total = prefix.len + tail_len + cs.len;
                const decoded = extractDispositionFieldStar(a, hdr[0..total]) orelse return;
                try std.testing.expect(std.unicode.utf8ValidateSlice(decoded));
                return;
            }
            const decoded = extractDispositionFieldStar(a, hdr[0 .. prefix.len + tail_len]) orelse return;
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
    // pattern, then GET it: must be 405 via the pattern lookup, not 404.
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
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("GET, OPTIONS", (try allowedMethodsForPath(&srv, "/server/info", a)).?);
    try std.testing.expectEqual(null, try allowedMethodsForPath(&srv, "/does/not/exist", a));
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
    try std.testing.expectEqual(null, try allowedMethodsForPath(&srv, "/server/websocket/id", a));
    try srv.reg.registerEndpoint(
        .{ .path = "/server/multi", .methods = &.{ .DELETE, .POST, .GET } },
        @ptrCast(&info),
        wsOnly,
    );
    try std.testing.expectEqualStrings("GET, POST, DELETE, OPTIONS", (try allowedMethodsForPath(&srv, "/server/multi", a)).?);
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
    const h1 = try buildResponseHeaders(a, &allow, "http://ui.example", null);
    var has_acao = false;
    for (h1) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Origin")) {
        has_acao = true;
        try std.testing.expectEqualStrings("http://ui.example", h.value);
    };
    try std.testing.expect(has_acao);
    // No origin / no cors config → just content-type, no ACAO.
    const h2 = try buildResponseHeaders(a, &.{}, "http://ui.example", null);
    for (h2) |h| try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Origin"));
    // Wildcard origin: reflected ACAO but no credentials grant.
    var star_has_creds = false;
    for (h1) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Credentials")) {
        star_has_creds = true;
    };
    try std.testing.expect(!star_has_creds);
    // Explicit origin keeps the credentials grant.
    const exact = [_][]const u8{"http://ui.example"};
    const h3 = try buildResponseHeaders(a, &exact, "http://ui.example", null);
    var exact_has_creds = false;
    for (h3) |h| if (std.ascii.eqlIgnoreCase(h.name, "Access-Control-Allow-Credentials")) {
        exact_has_creds = true;
        try std.testing.expectEqualStrings("true", h.value);
    };
    try std.testing.expect(exact_has_creds);
    // CR/LF in Origin is never reflected (response splitting).
    const h4 = try buildResponseHeaders(a, &allow, "http://ui.example\r\nX-Injected: 1", null);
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

/// A request on a connection that stays open, for the shutdown tests.
const StopTest = struct {
    ts: *@import("../testutil/server.zig").TestServer,
    client: net.Stream,

    fn init(request: []const u8) !StopTest {
        const ts = try @import("../testutil/server.zig").TestServer.init(std.testing.allocator);
        errdefer ts.stop();
        ts.srv.http_header_timeout = .fromSeconds(10);
        try ts.startKlippyBridge();
        ts.klippy_sim.?.hold_scripts.store(true, .release);
        const client = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        errdefer client.close(ts.io);
        var writer = client.writer(ts.io, &.{});
        try writer.interface.writeAll(request);
        return .{ .ts = ts, .client = client };
    }

    fn deinit(self: *StopTest) void {
        self.client.close(self.ts.io);
        self.ts.stop();
    }

    /// Shut the server down. Its connection must not wait for another request.
    fn expectPromptStop(self: *StopTest) !void {
        const io = self.ts.io;
        const start: Io.Clock.Timestamp = .now(io, .awake);
        self.ts.serve_fut.cancel(io);
        try std.testing.expect(start.untilNow(io).raw.toSeconds() < 5);
    }
};

test "shutdown ends an HTTP connection whose script is pending" {
    var t: StopTest = try .init("POST /printer/gcode/script?script=G1 HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    defer t.deinit();
    try t.ts.klippy_sim.?.waitReceived(1);
    try t.expectPromptStop();
}

test "shutdown ends an HTTP connection whose database backup is running" {
    var t: StopTest = try .init("POST /server/database/backup HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n");
    defer t.deinit();
    const io = t.ts.io;
    const lock = &t.ts.app.db_store.sqlite.rmw_lock;
    lock.lockUncancelable(io);
    var release = try io.concurrent(struct {
        fn run(srv: *Server, held: *Io.Mutex) void {
            defer held.unlock(srv.io);
            // The unlock follows the cancellation, or 5 s.
            for (0..500) |_| {
                srv.io.sleep(.fromMilliseconds(10), .awake) catch return;
                if (srv.stopping.load(.acquire)) break;
            }
            srv.io.sleep(.fromMilliseconds(50), .awake) catch return;
        }
    }.run, .{ t.ts.srv, lock });
    defer release.await(io);
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    while (lock.state.load(.monotonic) != .contended) {
        try std.testing.expect(deadline.compare(.gt, .now(io, .awake)));
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try t.expectPromptStop();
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

test "klippy.log is served without a root and cannot be deleted" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const alloc = std.testing.allocator;
    const ts = try TestServer.init(alloc);
    defer ts.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(ts.io, .{ .sub_path = "printer.log", .data = "started\n" });
    const path = try tmp.dir.realPathFileAlloc(ts.io, "printer.log", alloc);
    defer alloc.free(path);
    ts.app.core.run(ts.io, file_manager.FileCtx.setKlippyLog, .{ ts.app.file_ctx, path });
    const body = try ts.get(alloc, "/server/files/klippy.log");
    defer alloc.free(body);
    try std.testing.expectEqualStrings("started\n", body);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const creds: HttpCreds = .{ .api_key = &ts.app.auth_ctx.api_key, .remote_ip = "127.0.0.1" };
    const deleted = try handleParsed(ts.srv, .HTTP, .DELETE, "/server/files/klippy.log", "", creds, arena.allocator());
    try std.testing.expectEqual(std.http.Status.bad_request, deleted.status);
    try std.testing.expectEqual(@as(u64, 8), (try tmp.dir.statFile(ts.io, "printer.log", .{})).size);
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

test "downloadType names the types of theme files and never one that runs" {
    for ([_][2][]const u8{
        .{ ".css", "text/css" },
        .{ ".SVG", "image/svg+xml" },
        .{ ".woff2", "font/woff2" },
        .{ ".woff", "font/woff" },
        .{ ".ttf", "font/ttf" },
        .{ ".otf", "font/otf" },
        .{ ".csv", "text/csv" },
        .{ ".md", "text/markdown" },
        .{ ".pdf", "application/pdf" },
        .{ ".yaml", "text/yaml" },
        .{ ".yml", "text/yaml" },
        .{ ".ini", "text/plain" },
        .{ ".conf", "text/plain" },
        .{ ".webm", "video/webm" },
        .{ ".bmp", "image/bmp" },
        .{ ".avif", "image/avif" },
        .{ ".gcode", "text/plain" },
        .{ ".html", "application/octet-stream" },
        .{ ".js", "application/octet-stream" },
        .{ "", "application/octet-stream" },
    }) |case| try std.testing.expectEqualStrings(case[1], downloadType(case[0]));
}

test "fuzz downloadType: any extension has a type without markup or script" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [8]u8 = undefined;
            const mime = downloadType(bytes[0..smith.slice(&bytes)]);
            try std.testing.expect(mime.len != 0 and std.mem.find(u8, mime, "html") == null and std.mem.find(u8, mime, "script") == null);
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
        for ([_][]const u8{ try std.mem.print(&length_buf, "content-length: {d}\r\n", .{case.length}), "content-type: text/plain\r\n", "Content-Disposition: attachment; filename=\"d.gcode\"", "Last-Modified: " }) |line|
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

test "a client that sends an API key or a JWT waits for no name lookup" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const auth = ts.app.auth_ctx;
    try auth.setTrustedClients("printer.local");
    const Lookup = struct {
        var count: usize = 0;
        fn run(_: Io, _: net.IpAddress, _: []u8) ![]const u8 {
            count += 1;
            return error.UnknownHost;
        }
    };
    Lookup.count = 0;
    auth.domains.?.lookup = Lookup.run;
    alloc.free(try ts.getWithHeaders(alloc, "/access/user", &.{.{ .name = "X-Api-Key", .value = &auth.api_key }}));
    alloc.free(try ts.getWithHeaders(alloc, "/access/user", &.{.{ .name = "Authorization", .value = "Bearer x" }}));
    try std.testing.expectEqual(0, Lookup.count);
    const refused = try ts.get(alloc, "/access/user");
    defer alloc.free(refused);
    try std.testing.expect(std.mem.find(u8, refused, "\"code\":401") != null);
    try std.testing.expectEqual(1, Lookup.count);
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

test "file downloads and deletes name their user for the access log" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const creds: HttpCreds = .{ .api_key = &ts.app.auth_ctx.api_key, .remote_ip = "127.0.0.1" };
    for ([_]RequestType{ .GET, .DELETE }) |verb| {
        const resp = try handleParsed(ts.srv, .HTTP, verb, "/server/files/gcodes/absent.gcode", "", creds, arena.allocator());
        try std.testing.expectEqual(if (verb == .GET) std.http.Status.not_found else .bad_request, resp.status);
        try std.testing.expectEqualStrings(authz.api_user, resp.user orelse return error.TestUnexpectedResult);
    }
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

test "Core and the auth lock are free while a password is hashed" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ts = try untrustedServer(alloc, io, &tmp);
    defer ts.stop();
    const auth = ts.app.auth_ctx;
    const account = "{\"username\":\"alice\",\"password\":\"pw\"}";
    // One hash takes about 2 s in a Debug build on a busy machine.
    ts.request_timeout = .fromSeconds(60);
    alloc.free(try ts.postJsonWithHeaders(alloc, "/access/user", account, &.{.{ .name = "X-Api-Key", .value = &auth.api_key }}));
    const c = try @import("../testutil/ws_client.zig").connect(ts, alloc);
    defer c.close();
    c.read_timeout_secs = 60;
    const Request = enum {
        http_login,
        ws_login,
        create,
        reset,

        fn send(self: @This(), server: @TypeOf(ts), client: @TypeOf(c), key: []const u8) anyerror![]u8 {
            const a = std.testing.allocator;
            return switch (self) {
                .http_login => server.postJson(a, "/access/login", account),
                .ws_login => client.call(a, "access.login", account),
                .create => server.postJsonWithHeaders(a, "/access/user", "{\"username\":\"bob\",\"password\":\"pw\"}", &.{.{ .name = "X-Api-Key", .value = key }}),
                // The connection is logged in as alice by now.
                .reset => client.call(a, "access.user.password", "{\"password\":\"pw\",\"new_password\":\"new\"}"),
            };
        }
    };
    for (std.enums.values(Request)) |request| {
        var pending = try io.concurrent(Request.send, .{ request, ts, c, &auth.api_key });
        var waited: usize = 0;
        while (auth.login_mutex.state.load(.acquire) == .unlocked and waited < 10_000) : (waited += 1) try io.sleep(.fromMilliseconds(1), .awake);
        // Blocks until the request ends if it holds either lock while hashing.
        ts.app.core.lock(io);
        auth.mutex.lockUncancelable(io);
        const hashing = auth.login_mutex.state.load(.acquire) != .unlocked;
        auth.mutex.unlock(io);
        ts.app.core.unlock(io);
        const reply = try pending.await(io);
        defer alloc.free(reply);
        try std.testing.expect(std.mem.find(u8, reply, switch (request) {
            .http_login, .ws_login => "\"user_logged_in\"",
            .create => "\"user_created\"",
            .reset => "\"user_password_reset\"",
        }) != null);
        try std.testing.expect(hashing);
    }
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

/// Send a query over a bridge whose Klippy side is `klippy`. True when the answer comes back.
fn bridgeAnswers(io: Io, client: *@import("../testutil/ws_client.zig").WsTestConn, klippy: net.Stream) !bool {
    const framing = @import("../components/klippy_frame.zig");
    const alloc = std.testing.allocator;
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var rbuf: [256]u8 = undefined;
    var wbuf: [256]u8 = undefined;
    var reader = klippy.reader(deadline.io(), &rbuf);
    var writer = klippy.writer(deadline.io(), &wbuf);
    client.sendFrame(.text, "{\"id\":1,\"method\":\"info\"}") catch return false;
    alloc.free(framing.read(alloc, &reader.interface) catch |err| return if (err == error.EndOfStream) false else err);
    try framing.write(&writer.interface, "{\"id\":1,\"result\":{}}");
    try writer.interface.flush();
    client.read_deadline = deadline.timeout.deadline;
    const frame = try client.readFrame();
    defer alloc.free(frame.data);
    return frame.opcode == .text;
}

test "a Klippy bridge ends when its user logs out or is deleted" {
    const ws_client = @import("../testutil/ws_client.zig");
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var path_buf: [128]u8 = undefined;
    const path = try @import("../testutil/tmp_path.zig").path(&path_buf, &ts.tmp, "klippy.sock");
    var klippy = try (try net.UnixAddress.init(path)).listen(ts.io, .{});
    defer klippy.deinit(ts.io);
    ts.app.klippy_ctx.uds_path = path;
    ts.app.klippy_ctx.connected.store(true, .release);
    defer ts.app.klippy_ctx.connected.store(false, .release);

    const Event = enum { deletion, logout, password, other_user };
    const Login = enum { jwt, api_key, trusted };
    for ([_]struct { Login, Event, bool }{
        .{ .jwt, .deletion, false },
        .{ .jwt, .logout, false },
        // As for a WebSocket: neither revokes the credentials it was opened with.
        .{ .jwt, .password, true },
        .{ .jwt, .other_user, true },
        .{ .api_key, .deletion, true },
        .{ .trusted, .deletion, true },
    }) |case| {
        const login, const event, const stays = case;
        errdefer std.debug.print("bridge opened by {t}, {t}\n", .{ login, event });
        for ([_][]const u8{ "alice", "bob" }) |name| _ = try ts.postJson(a, "/access/user", try a.print("{{\"username\":\"{s}\",\"password\":\"pw\"}}", .{name}));
        const session = try std.json.parseFromSliceLeaky(std.json.Value, a, try ts.postJson(a, "/access/login", "{\"username\":\"alice\",\"password\":\"pw\"}"), .{});
        const token = session.object.get("result").?.object.get("token").?.string;
        const credentials: std.http.Header = .{ .name = "Authorization", .value = try a.print("Bearer {s}", .{token}) };
        const client = try ws_client.connectTo(ts, alloc, switch (login) {
            .jwt => try a.print("/klippysocket?access_token={s}", .{token}),
            .api_key => blk: {
                const answer = try std.json.parseFromSliceLeaky(std.json.Value, a, try ts.get(a, "/access/api_key"), .{});
                const minted = try std.json.parseFromSliceLeaky(std.json.Value, a, try ts.getWithHeaders(a, "/access/oneshot_token", &.{.{ .name = "X-Api-Key", .value = answer.object.get("result").?.string }}), .{});
                break :blk try a.print("/klippysocket?token={s}", .{minted.object.get("result").?.string});
            },
            .trusted => "/klippysocket",
        });
        defer client.close();
        const klippy_side = try klippy.accept(ts.io);
        defer klippy_side.close(ts.io);
        try std.testing.expect(try bridgeAnswers(ts.io, client, klippy_side));
        const answer = switch (event) {
            .deletion => try ts.delete(a, "/access/user?username=alice"),
            .other_user => try ts.delete(a, "/access/user?username=bob"),
            .logout => try ts.postJsonWithHeaders(a, "/access/logout", "{}", &.{credentials}),
            .password => try ts.postJsonWithHeaders(a, "/access/user/password", "{\"password\":\"pw\",\"new_password\":\"pw\"}", &.{credentials}),
        };
        try std.testing.expect(std.mem.find(u8, answer, "\"action\"") != null);
        try std.testing.expectEqual(stays, try bridgeAnswers(ts.io, client, klippy_side));
        _ = try ts.delete(a, "/access/user?username=alice");
    }
}

/// Wait until every bridge has ended.
fn awaitNoBridges(io: Io, conns: *connections.Connections) !void {
    for (0..500) |_| {
        conns.mutex.lockUncancelable(io);
        const none = conns.bridges.first == null;
        conns.mutex.unlock(io);
        if (none) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.BridgeStillOpen;
}

test "a deletion while a Klippy bridge is being authenticated ends it" {
    const alloc = std.testing.allocator;
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(alloc);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var path_buf: [128]u8 = undefined;
    const path = try @import("../testutil/tmp_path.zig").path(&path_buf, &ts.tmp, "klippy.sock");
    var klippy = try (try net.UnixAddress.init(path)).listen(ts.io, .{});
    defer klippy.deinit(ts.io);
    ts.app.klippy_ctx.uds_path = path;
    ts.app.klippy_ctx.connected.store(true, .release);
    defer ts.app.klippy_ctx.connected.store(false, .release);
    const session = try std.json.parseFromSliceLeaky(std.json.Value, a, try ts.postJson(a, "/access/user", "{\"username\":\"alice\",\"password\":\"pw\"}"), .{});
    const token = session.object.get("result").?.object.get("token").?.string;

    // The registry copies the user name between the authentication and the
    // registration. The deletion gets 200 ms to finish there.
    const Deleter = struct {
        ts: *TestServer,
        child: std.mem.Allocator,
        task: ?Io.Future(anyerror![]u8) = null,
        done: Io.Event = .unset,

        fn run(self: *@This()) anyerror![]u8 {
            defer self.done.set(self.ts.io);
            return self.ts.delete(std.testing.allocator, "/access/user?username=alice");
        }
        fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.task == null) {
                self.task = self.ts.io.concurrent(run, .{self}) catch return null;
                self.done.waitTimeout(self.ts.io, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }) catch {};
            }
            return self.child.rawAlloc(len, alignment, ra);
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ra);
        }
    };
    var deleter: Deleter = .{ .ts = ts, .child = ts.conns.alloc };
    ts.conns.alloc = .{ .ptr = &deleter, .vtable = &.{ .alloc = Deleter.allocate, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = Deleter.free } };
    // The upgrade fails when the bridge is ended before it is answered.
    const client = @import("../testutil/ws_client.zig").connectTo(ts, alloc, try a.print("/klippysocket?access_token={s}", .{token})) catch null;
    defer if (client) |c| c.close();
    const answer = try deleter.task.?.await(ts.io);
    defer alloc.free(answer);
    try std.testing.expect(std.mem.find(u8, answer, "\"user_deleted\"") != null);
    const ended = awaitNoBridges(ts.io, ts.conns);
    if (ended) |_| {
        ts.conns.mutex.lockUncancelable(ts.io);
        defer ts.conns.mutex.unlock(ts.io);
        ts.conns.alloc = deleter.child;
    } else |_| {}
    try ended;
}

test "a deletion does not wait for a Klippy bridge whose peers do not read" {
    const ws_client = @import("../testutil/ws_client.zig");
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var path_buf: [128]u8 = undefined;
    const path = try @import("../testutil/tmp_path.zig").path(&path_buf, &ts.tmp, "klippy.sock");
    var klippy = try (try net.UnixAddress.init(path)).listen(ts.io, .{});
    defer klippy.deinit(ts.io);
    ts.app.klippy_ctx.uds_path = path;
    ts.app.klippy_ctx.connected.store(true, .release);
    defer ts.app.klippy_ctx.connected.store(false, .release);
    const session = try std.json.parseFromSliceLeaky(std.json.Value, a, try ts.postJson(a, "/access/user", "{\"username\":\"alice\",\"password\":\"pw\"}"), .{});
    const client = try ws_client.connectTo(ts, alloc, try a.print("/klippysocket?access_token={s}", .{session.object.get("result").?.object.get("token").?.string}));
    defer client.close();
    const klippy_side = try klippy.accept(ts.io);
    defer klippy_side.close(ts.io);

    const Flood = struct {
        fn up(c: *ws_client.WsTestConn, payload: []const u8, blocked: *std.atomic.Value(u32)) void {
            for (0..16) |_| c.sendFrame(.text, payload) catch break;
            _ = blocked.fetchAdd(1, .monotonic);
        }
        fn down(io: Io, stream: net.Stream, payload: []const u8, ended: *std.atomic.Value(u32)) void {
            var buf: [256]u8 = undefined;
            var writer = stream.writer(io, &buf);
            for (0..64) |_| {
                @import("../components/klippy_frame.zig").write(&writer.interface, payload) catch break;
                writer.interface.flush() catch break;
            }
            _ = ended.fetchAdd(1, .monotonic);
        }
    };
    const payload = try a.alloc(u8, 1 << 20);
    @memset(payload, 'x');
    var ended: std.atomic.Value(u32) = .init(0);
    var up = try ts.io.concurrent(Flood.up, .{ client, payload, &ended });
    defer up.cancel(ts.io);
    var down = try ts.io.concurrent(Flood.down, .{ ts.io, klippy_side, payload, &ended });
    defer down.cancel(ts.io);
    try ts.io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expectEqual(@as(u32, 0), ended.load(.monotonic));

    const start = Io.Clock.awake.now(ts.io);
    const answer = try ts.delete(a, "/access/user?username=alice");
    try awaitNoBridges(ts.io, ts.conns);
    const elapsed = start.durationTo(Io.Clock.awake.now(ts.io)).toMilliseconds();
    try std.testing.expect(std.mem.find(u8, answer, "\"user_deleted\"") != null);
    // Far below the deadline of a client write.
    try std.testing.expect(elapsed < 2000);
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
    try std.testing.expect(originAllowed(&.{}, "http://printer.local", "printer.local:80", null, false));
    try std.testing.expect(originAllowed(&.{}, "http://printer.local:80", "printer.local", null, false));
    try std.testing.expect(originAllowed(&.{}, "https://printer.local", "printer.local:443", null, false));
    try std.testing.expect(originAllowed(&.{}, "http://[::1]:80", "[::1]", null, false));
    try std.testing.expect(!originAllowed(&.{}, "http://printer.local", "printer.local:443", null, false));
    try std.testing.expect(!originAllowed(&.{}, "http://evil.example", "printer.local:7125", null, true));
    try std.testing.expect(!originAllowed(&.{}, "http://printer.local", "printer.local:7125", null, true));
    try std.testing.expect(originAllowed(&cors, "https://ui.example.com", "printer.local", null, true));
}

test "originAllowed: a wildcard admits changes only from pages on the host of the request" {
    const star = [_][]const u8{"*"};
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "http://printer.local", "printer.local:7125", true },
        .{ "http://Printer", "printer:7125", true },
        .{ "https://printer.local:8443", "printer.local", true },
        .{ "http://[fd00::1]", "[fd00::1]:7125", true },
        .{ "http://[fd00::2]", "[fd00::1]:7125", false },
        .{ "http://evil.example", "printer.local:7125", false },
        .{ "http://printer.local.evil.example", "printer.local:7125", false },
        .{ "http://evil-printer.local", "printer.local:7125", false },
        .{ "http://printer.local@evil.example", "printer.local:7125", false },
        .{ "http://evil.example@printer.local", "printer.local:7125", false },
        .{ "http://evil.example/printer.local", "printer.local:7125", false },
        .{ "null", "printer.local:7125", false },
        .{ "http://", ":7125", false },
    }) |case| {
        errdefer std.log.warn("origin '{s}' host '{s}'", .{ case[0], case[1] });
        try std.testing.expectEqual(case[2], originAllowed(&star, case[0], case[1], null, false));
        // Without cors_domains the port has to match as well.
        try std.testing.expect(!originAllowed(&.{}, case[0], case[1], null, false));
    }
    try std.testing.expect(!originAllowed(&star, "http://printer.local", null, null, false));
    // A list that names another host does not admit this one.
    try std.testing.expect(!originAllowed(&.{"http://ui.example"}, "http://printer.local", "printer.local:7125", null, false));
}

test "with cors_domains '*' a page on the printer's host name can save, another website cannot" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // Forge-X's defaults, with the web interface on port 80.
    try tmp.dir.writeFile(io, .{ .sub_path = "m.cfg", .data = "[authorization]\ntrusted_clients:\n 0.0.0.0/0\ncors_domains:\n *\n" });
    const cfg_path = try tmp.dir.realPathFileAlloc(io, "m.cfg", alloc);
    defer alloc.free(cfg_path);
    const ts = try @import("../testutil/server.zig").TestServer.initWithConfig(alloc, cfg_path);
    defer ts.stop();
    const body = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"user.cfg\"\r\n\r\nok\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"path\"\r\n\r\nmod_data\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\nconfig\r\n--b--\r\n";
    for ([_]struct { []const u8, []const u8 }{
        .{ "http://evil.example", "HTTP/1.1 403 Forbidden" },
        .{ "http://printer.local", "HTTP/1.1 201 Created" },
    }) |case| {
        var req_buf: [1024]u8 = undefined;
        const request = try std.mem.print(&req_buf, "POST /server/files/upload HTTP/1.1\r\nHost: printer.local:7125\r\nOrigin: {s}\r\nContent-Type: multipart/form-data; boundary=b\r\nContent-Length: {d}\r\n\r\n{s}", .{ case[0], body.len, body });
        var buf: [1024]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], try rawStatusLine(ts.io, ts.port(), request, &buf));
        const saved = ts.app.file_ctx.fileExists("config", "mod_data/user.cfg");
        try std.testing.expectEqual(std.mem.endsWith(u8, case[1], "Created"), saved);
    }
}

test "changeAllowed: the browser's word for the same origin counts, for the same site only with a wildcard" {
    const star = [_][]const u8{"*"};
    const page = "https://printer.example";
    for ([_]struct { FetchSite, bool, bool }{
        .{ .same_origin, true, true },
        .{ .same_site, false, true },
        .{ .other, false, false },
    }) |case| {
        errdefer std.log.warn("site {t}", .{case[0]});
        try std.testing.expectEqual(case[1], changeAllowed(&.{}, page, "127.0.0.1:7125", case[0], null));
        try std.testing.expectEqual(case[2], changeAllowed(&star, page, "127.0.0.1:7125", case[0], null));
        // A named origin and a request without one need no such word.
        try std.testing.expect(changeAllowed(&.{page}, page, "127.0.0.1:7125", case[0], null));
        try std.testing.expect(changeAllowed(&.{}, null, "127.0.0.1:7125", case[0], null));
    }
    try std.testing.expectEqual(FetchSite.same_origin, FetchSite.parse("same-origin"));
    try std.testing.expectEqual(FetchSite.same_site, FetchSite.parse("same-site"));
    for ([_][]const u8{ "", "none", "cross-site", "Same-Origin", "same-origin, cross-site", "same-origin " }) |value|
        try std.testing.expectEqual(FetchSite.other, FetchSite.parse(value));
}

test "behind an HTTPS reverse proxy (Caddy) the web interface can save, another website cannot" {
    const alloc = std.testing.allocator;
    const body = "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"user.cfg\"\r\n\r\nok\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"path\"\r\n\r\nmod_data\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\nconfig\r\n--b--\r\n";
    const created = "HTTP/1.1 201 Created";
    const refused = "HTTP/1.1 403 Forbidden";
    const Case = struct { host: []const u8, origin: []const u8, site: []const u8, plain: []const u8, star: []const u8 };
    const cases = [_]Case{
        // `reverse_proxy printer:7125` keeps the Host of the browser.
        .{ .host = "printer.example", .origin = "https://printer.example", .site = "same-origin", .plain = created, .star = created },
        // `header_up Host {upstream_hostport}` replaces it.
        .{ .host = "192.168.0.2:7125", .origin = "https://printer.example", .site = "same-origin", .plain = created, .star = created },
        // The interface and the API have names of their own.
        .{ .host = "api.example.com", .origin = "https://ui.example.com", .site = "same-site", .plain = refused, .star = created },
        // The browser sees two unrelated sites, and Caddy sends the interface's name:
        // `header_up Host ui.lan`.
        .{ .host = "ui.lan", .origin = "https://ui.lan", .site = "cross-site", .plain = created, .star = created },
        // The same without a setting in Caddy.
        .{ .host = "api.lan", .origin = "https://ui.lan", .site = "cross-site", .plain = refused, .star = created },
        .{ .host = "api.lan", .origin = "https://evil.example", .site = "cross-site", .plain = refused, .star = refused },
        .{ .host = "192.168.0.2:7125", .origin = "https://evil.example", .site = "cross-site", .plain = refused, .star = refused },
        .{ .host = "printer.example", .origin = "https://evil.example", .site = "cross-site", .plain = refused, .star = refused },
    };
    // Without `cors_domains`, and with the `*` that Forge-X sets.
    for ([_][]const u8{ "", "cors_domains:\n *\n" }, 0..) |cors, with_star| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = std.testing.io;
        var cfg_buf: [128]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = "m.cfg", .data = try std.mem.print(&cfg_buf, "[authorization]\ntrusted_clients:\n 0.0.0.0/0\n{s}", .{cors}) });
        const cfg_path = try tmp.dir.realPathFileAlloc(io, "m.cfg", alloc);
        defer alloc.free(cfg_path);
        const ts = try @import("../testutil/server.zig").TestServer.initWithConfig(alloc, cfg_path);
        defer ts.stop();
        for (cases) |case| {
            errdefer std.log.warn("cors_domains '{s}' host '{s}' origin '{s}'", .{ cors, case.host, case.origin });
            // The headers Caddy 2.11 passes on from Chromium.
            var req_buf: [1536]u8 = undefined;
            const request = try std.mem.print(&req_buf, "POST /server/files/upload HTTP/1.1\r\nHost: {s}\r\nOrigin: {s}\r\nSec-Fetch-Dest: empty\r\nSec-Fetch-Mode: cors\r\nSec-Fetch-Site: {s}\r\n" ++
                "Via: 2.0 Caddy\r\nX-Forwarded-For: 192.168.0.3\r\nX-Forwarded-Host: printer.example\r\nX-Forwarded-Proto: https\r\n" ++
                "Content-Type: multipart/form-data; boundary=b\r\nContent-Length: {d}\r\n\r\n{s}", .{ case.host, case.origin, case.site, body.len, body });
            var buf: [1024]u8 = undefined;
            try std.testing.expectEqualStrings(if (with_star == 1) case.star else case.plain, try rawStatusLine(ts.io, ts.port(), request, &buf));
        }
        try std.testing.expect(ts.app.file_ctx.fileExists("config", "mod_data/user.cfg"));
    }
}

test "onHomeNetwork: only names that the public DNS cannot have" {
    for ([_][]const u8{ "https://fluidd.lan", "http://Fluidd.LAN:8080", "https://a.b.home.arpa", "http://printer.local", "https://ui.internal", "http://ui.home", "http://ui.localdomain" }) |origin| {
        errdefer std.log.warn("{s}", .{origin});
        try std.testing.expect(onHomeNetwork(origin));
    }
    for ([_][]const u8{
        "",                            "null",                        "https://",
        "https://.lan",                "https://lan",                 "https://evil-lan",
        "https://evilhome",            "https://fluidd.lan.evil.com", "https://evil.com/.lan",
        "https://evil.com?x.lan",      "https://evil.com#x.lan",      "https://fluidd.lan@evil.com",
        "https://evil.com@fluidd.lan", "https://evil.com:.lan",       "http://home.arpa.evil.com",
        "http://arpa",                 "http://fritz.box",            "http://[::1].lan",
    }) |origin| {
        errdefer std.log.warn("{s}", .{origin});
        try std.testing.expect(!onHomeNetwork(origin));
    }
    // Only a wildcard makes use of it.
    try std.testing.expect(!changeAllowed(&.{}, "https://fluidd.lan", "moonraker.lan", .other, null));
    try std.testing.expect(!changeAllowed(&.{"https://ui.example"}, "https://fluidd.lan", "moonraker.lan", .other, null));
    try std.testing.expect(changeAllowed(&.{"*"}, "https://fluidd.lan", "moonraker.lan", .other, null));
}

test "fuzz onHomeNetwork: a public ending never passes, a home ending always does" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var raw: [24]u8 = undefined;
            const text = raw[0..smith.valueRangeAtMostWithHash(u8, 0, raw.len, 0)];
            smith.bytesWithHash(text, 1);
            _ = onHomeNetwork(text);
            var name: [8]u8 = undefined;
            smith.bytesWithHash(&name, 2);
            for (&name) |*c| c.* = 'a' + c.* % 26;
            const suffix = home_suffixes[smith.valueRangeAtMostWithHash(u8, 0, home_suffixes.len - 1, 3)];
            var origin: [64]u8 = undefined;
            try std.testing.expect(onHomeNetwork(try std.mem.print(&origin, "https://{s}{s}:{d}", .{ &name, suffix, smith.valueRangeAtMostWithHash(u16, 0, 65535, 4) })));
            try std.testing.expect(!onHomeNetwork(try std.mem.print(&origin, "https://{s}{s}.com", .{ &name, suffix })));
        }
    }.run, .{});
}

test "fuzz changeAllowed: never less than the origin check, and without Sec-Fetch-Site only home names add to it" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var o: [48]u8 = undefined;
            var h: [24]u8 = undefined;
            var v: [16]u8 = undefined;
            const origin = o[0..smith.valueRangeAtMostWithHash(u8, 0, o.len, 0)];
            const host = h[0..smith.valueRangeAtMostWithHash(u8, 0, h.len, 1)];
            const value = v[0..smith.valueRangeAtMostWithHash(u8, 0, v.len, 2)];
            smith.bytesWithHash(origin, 3);
            smith.bytesWithHash(host, 4);
            smith.bytesWithHash(value, 5);
            const cors = [_][]const u8{"*"};
            const base = originAllowed(&cors, origin, host, null, false);
            const site: FetchSite = .parse(value);
            if (base) try std.testing.expect(changeAllowed(&cors, origin, host, site, null));
            if (site == .other) try std.testing.expectEqual(base or onHomeNetwork(origin), changeAllowed(&cors, origin, host, site, null));
            try std.testing.expect(changeAllowed(&.{}, origin, host, .same_origin, null));
        }
    }.run, .{});
}

test "fuzz sameHostName and withoutPort: ports never matter, a longer name never matches" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var raw: [24]u8 = undefined;
            const text = raw[0..smith.valueRangeAtMostWithHash(u8, 0, raw.len, 0)];
            smith.bytesWithHash(text, 1);
            try std.testing.expect(std.mem.startsWith(u8, text, withoutPort(text)));
            _ = sameHostName(text, text);
            var name: [8]u8 = undefined;
            smith.bytesWithHash(&name, 2);
            for (&name) |*c| c.* = 'a' + c.* % 26;
            var origin: [40]u8 = undefined;
            var host: [40]u8 = undefined;
            const o = try std.mem.print(&origin, "http://{s}:{d}", .{ &name, smith.valueRangeAtMostWithHash(u16, 0, 65535, 3) });
            try std.testing.expect(sameHostName(o, try std.mem.print(&host, "{s}:7125", .{&name})));
            try std.testing.expect(!sameHostName(o, try std.mem.print(&host, "{s}.x:7125", .{&name})));
        }
    }.run, .{});
}

test "trustedOriginIP trusts configured IPv4 and IPv6 LAN origins" {
    const trusted: authz.TrustedConfig = .{
        .ips = &.{try net.IpAddress.parseIp6("::1", 0)},
        .ranges = &.{
            .{ .addr = try net.IpAddress.parseIp4("192.168.0.0", 0), .prefix = 16 },
            .{ .addr = try net.IpAddress.parseIp6("fd00::", 0), .prefix = 8 },
        },
    };
    try std.testing.expect(trustedOriginIP(&trusted, "http://192.168.1.50"));
    try std.testing.expect(trustedOriginIP(&trusted, "http://[::1]"));
    try std.testing.expect(trustedOriginIP(&trusted, "http://[fd00::1]:8080"));
    try std.testing.expect(!trustedOriginIP(&trusted, "http://[2001:db8::1]"));
    try std.testing.expect(!trustedOriginIP(&trusted, "http://evil.example"));
}

test "fuzz stripDefaultPort and trustedOriginIP accept arbitrary inputs" {
    const trusted: authz.TrustedConfig = .{
        .ips = &.{try net.IpAddress.parseIp6("::1", 0)},
        .ranges = &.{.{ .addr = try net.IpAddress.parseIp4("127.0.0.0", 0), .prefix = 8 }},
    };
    try std.testing.fuzz(&trusted, struct {
        fn run(cfg: *const authz.TrustedConfig, smith: *std.testing.Smith) anyerror!void {
            var buf: [48]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u8, 0, buf.len, 0);
            smith.bytesWithHash(buf[0..len], 1);
            const slice = buf[0..len];
            for ([_][]const u8{ ":80", ":443", "" }) |port| {
                const stripped = stripDefaultPort(slice, port);
                try std.testing.expect(stripped.len <= slice.len);
                try std.testing.expect(std.mem.startsWith(u8, slice, stripped));
            }
            _ = trustedOriginIP(cfg, slice);
        }
    }.run, .{});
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

test "an uploaded file has the default mode, so Klippy can read it as another user" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const reply = try ts.postJson(alloc, "/server/files/upload", "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.gcode\"\r\n\r\nG28\n\r\n--b--\r\n");
    defer alloc.free(reply);
    var dir = try Io.Dir.openDirAbsolute(ts.io, ts.app.file_ctx.findRoot("gcodes").?.path, .{});
    defer dir.close(ts.io);
    (try dir.createFile(ts.io, "plain", .{})).close(ts.io);
    try std.testing.expectEqual((try dir.statFile(ts.io, "plain", .{})).permissions, (try dir.statFile(ts.io, "a.gcode", .{})).permissions);
}

test "upload with file before root and path does not create or clash with gcodes subdirs" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    // Place a regular file at gcodes/mod_data: staging config/mod_data/user.cfg
    // must neither fail on it nor create a directory in gcodes.
    try ts.tmp.dir.writeFile(ts.io, .{ .sub_path = "gcodes/mod_data", .data = "keep" });
    // Fluidd editor save order: file with nested filename first, then root=config.
    const nested =
        "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"mod_data/user.cfg\"\r\nContent-Type: text/plain\r\n\r\n[gcode_macro TEST]\n\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\nconfig\r\n" ++
        "--b--\r\n";
    const r1 = try ts.postJson(alloc, "/server/files/upload", nested);
    defer alloc.free(r1);
    try std.testing.expect(std.mem.find(u8, r1, "\"error\"") == null);
    const saved = try ts.tmp.dir.readFileAlloc(ts.io, "config/mod_data/user.cfg", alloc, .limited(256));
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("[gcode_macro TEST]\n", saved);
    const intact = try ts.tmp.dir.readFileAlloc(ts.io, "gcodes/mod_data", alloc, .limited(32));
    defer alloc.free(intact);
    try std.testing.expectEqualStrings("keep", intact);

    // File first, then path, uppercase root, and empty print flag.
    const split =
        "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"second.cfg\"\r\n\r\nok=1\n\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"path\"\r\n\r\nmod_data\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\nCONFIG\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"print\"\r\n\r\n\r\n" ++
        "--b--\r\n";
    const r2 = try ts.postJson(alloc, "/server/files/upload", split);
    defer alloc.free(r2);
    try std.testing.expect(std.mem.find(u8, r2, "\"error\"") == null);
    const second = try ts.tmp.dir.readFileAlloc(ts.io, "config/mod_data/second.cfg", alloc, .limited(256));
    defer alloc.free(second);
    try std.testing.expectEqualStrings("ok=1\n", second);

    // Empty root field falls back to gcodes.
    const empty_root =
        "--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\n\r\n" ++
        "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"fallback.gcode\"\r\n\r\nG28\n\r\n" ++
        "--b--\r\n";
    const r3 = try ts.postJson(alloc, "/server/files/upload", empty_root);
    defer alloc.free(r3);
    try std.testing.expect(std.mem.find(u8, r3, "\"error\"") == null);
    try std.testing.expect(ts.app.file_ctx.fileExists("gcodes", "fallback.gcode"));

    // RFC 2046 preamble + quoted boundary + HTTP 201 Created + Location header + unwrapped body.
    const preamble_body =
        "This is a preamble\r\n" ++
        "--real-b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\nconfig\r\n" ++
        "--real-b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"sub/my file.cfg\"\r\n\r\nx=1\n\r\n" ++
        "--real-b--\r\n";
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var wb: [1024]u8 = undefined;
    var writer = stream.writer(deadline.io(), &wb);
    try writer.interface.print("POST /server/files/upload HTTP/1.1\r\nHost: printer.local:7125\r\nContent-Type: multipart/form-data; boundary=\"real-b\"\r\nContent-Length: {d}\r\n\r\n{s}", .{ preamble_body.len, preamble_body });
    try writer.interface.flush();
    var rb: [4096]u8 = undefined;
    var reader = stream.reader(deadline.io(), &rb);
    try std.testing.expectEqualStrings("HTTP/1.1 201 Created\r\n", try reader.interface.takeDelimiterInclusive('\n'));
    var got_location = false;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.ascii.eqlIgnoreCase(line, "Location: http://printer.local:7125/server/files/config/sub/my%20file.cfg\r\n")) got_location = true;
    }
    try std.testing.expect(got_location);
    const body = try reader.interface.allocRemaining(alloc, .limited(4096));
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("result") == null);
    try std.testing.expectEqualStrings("sub/my file.cfg", parsed.value.object.get("item").?.object.get("path").?.string);

    // In-root leaf symlink upload updates the target while preserving the symlink.
    try ts.tmp.dir.writeFile(ts.io, .{ .sub_path = "config/mod_data/target.cfg", .data = "old\n" });
    try ts.tmp.dir.symLink(ts.io, "mod_data/target.cfg", "config/linked.cfg", .{});
    const r4 = try ts.uploadFile(alloc, "config", null, "linked.cfg", "new\n");
    defer alloc.free(r4);
    try std.testing.expect(std.mem.find(u8, r4, "\"error\"") == null);
    const linked_target = try ts.tmp.dir.readFileAlloc(ts.io, "config/mod_data/target.cfg", alloc, .limited(64));
    defer alloc.free(linked_target);
    try std.testing.expectEqualStrings("new\n", linked_target);
    try std.testing.expectEqual(Io.File.Kind.sym_link, (try ts.tmp.dir.statFile(ts.io, "config/linked.cfg", .{ .follow_symlinks = false })).kind);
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

test "uploads answer 201 with the location of the file, unwrapped" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    try ts.tmp.dir.createDirPath(ts.io, "gcodes/dir/taken");
    for ([_]struct { path: []const u8 = upload_path, header: []const u8 = "", root: []const u8 = "gcodes", name: []const u8, status: []const u8 = "201 Created", location: []const u8 = "", printable: bool = true }{
        .{ .name = "a b.gcode", .location = "http://printer:80/server/files/gcodes/dir/a%20b.gcode" },
        .{ .path = octoprint_upload_path, .name = "o.gcode", .location = "http://printer:80/api/files/local/gcodes/dir/o.gcode" },
        .{ .header = "X-Forwarded-Proto: https\r\n", .name = "\xc3\xa4.gcode", .location = "https://printer:80/server/files/gcodes/dir/%C3%A4.gcode" },
        .{ .root = "config", .name = "x.cfg", .location = "http://printer:80/server/files/config/dir/x.cfg", .printable = false },
        .{ .name = "taken", .status = "400 Bad Request" },
    }) |case| {
        const body = try alloc.print("--b\r\nContent-Disposition: form-data; name=\"root\"\r\n\r\n{s}\r\n--b\r\nContent-Disposition: form-data; name=\"path\"\r\n\r\ndir\r\n--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\n\r\nG28\n\r\n--b--\r\n", .{ case.root, case.name });
        defer alloc.free(body);
        const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
        defer stream.close(ts.io);
        var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
        var wb: [512]u8 = undefined;
        var writer = stream.writer(deadline.io(), &wb);
        try writer.interface.print("POST {s} HTTP/1.1\r\nHost: printer:80\r\n{s}Content-Length: {d}\r\n\r\n{s}", .{ case.path, case.header, body.len, body });
        try writer.interface.flush();
        var rb: [4096]u8 = undefined;
        var reader = stream.reader(deadline.io(), &rb);
        const reply = try reader.interface.allocRemaining(alloc, .limited(4096));
        defer alloc.free(reply);
        errdefer std.debug.print("{s}\n", .{reply});
        try std.testing.expectStringStartsWith(reply["HTTP/1.1 ".len..], case.status);
        try std.testing.expect(std.mem.find(u8, reply, "content-type: application/json; charset=UTF-8\r\n") != null);
        const location = if (std.mem.find(u8, reply, "Location: ")) |at| std.mem.sliceTo(reply[at + "Location: ".len ..], '\r') else "";
        try std.testing.expectEqualStrings(case.location, location);
        if (case.location.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, reply[std.mem.find(u8, reply, "\r\n\r\n").? + 4 ..], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("create_file", parsed.value.object.get("action").?.string);
        try std.testing.expectEqualStrings(case.root, parsed.value.object.get("item").?.object.get("root").?.string);
        try std.testing.expectEqual(case.printable, parsed.value.object.contains("print_started"));
        try std.testing.expectEqual(case.printable, parsed.value.object.contains("print_queued"));
    }
}

test "requestScheme trusts the nearest proxy, and only with use_xheaders" {
    for ([_]struct { HttpCreds, bool, []const u8 }{
        .{ .{}, true, "http" },
        .{ .{ .x_scheme = "https" }, true, "https" },
        .{ .{ .x_scheme = "https" }, false, "http" },
        .{ .{ .x_scheme = "http", .x_forwarded_proto = "https" }, true, "http" },
        .{ .{ .x_forwarded_proto = "http, https" }, true, "https" },
        .{ .{ .x_forwarded_proto = "https,http" }, true, "http" },
        .{ .{ .x_forwarded_proto = "javascript" }, true, "http" },
    }) |case| try std.testing.expectEqualStrings(case[2], requestScheme(case[0], case[1]));
}

test "fuzz uploadLocation: any name and header give one line that names the file" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            var buf: [64]u8 = undefined;
            const name = buf[0..smith.sliceWithHash(&buf, 0)];
            var header: [16]u8 = undefined;
            const proto = header[0..smith.sliceWithHash(&header, 1)];
            const location = try uploadLocation(alloc, .{ .host = "h", .x_forwarded_proto = proto }, true, "server/files", "gcodes", name);
            defer alloc.free(location);
            for (location) |c| try std.testing.expect(c > 0x20 and c < 0x7f);
            const tail = location[std.mem.find(u8, location, "/gcodes/").? + "/gcodes/".len ..];
            const decoded = try alloc.dupe(u8, tail);
            defer alloc.free(decoded);
            try std.testing.expectEqualStrings(name, std.Uri.percentDecodeInPlace(decoded));
        }
    }.run, .{});
}

test "routes outside the registry answer wrong verbs, plain socket requests and notifications" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const creds: HttpCreds = .{ .api_key = &ts.app.auth_ctx.api_key, .remote_ip = "127.0.0.1" };
    try ts.tmp.dir.createDirPath(ts.io, "gcodes/sub");
    for ([_]struct { ?RequestType, []const u8, []const u8, u10, ?[]const u8 }{
        .{ .GET, upload_path, "", 405, "POST, OPTIONS" },
        .{ null, upload_path, "", 405, "POST, OPTIONS" },
        .{ .DELETE, octoprint_upload_path, "", 405, "POST, OPTIONS" },
        .{ .GET, jsonrpc_path, "", 405, "POST, OPTIONS" },
        .{ .POST, "/server/redirect", "", 405, "GET, OPTIONS" },
        .{ .POST, "/websocket", "", 405, "GET, OPTIONS" },
        .{ .POST, "/", "", 405, "GET, OPTIONS" },
        .{ null, "/", "", 405, "GET, OPTIONS" },
        .{ .GET, "/websocket", "", 400, null },
        .{ .GET, "/klippysocket", "", 400, null },
        .{ .GET, "/server/files/gcodes/sub", "", 403, null },
        .{ .GET, "/server/files/gcodes/", "", 403, null },
        .{ .GET, "/server/files/gcodes", "", 404, null },
        .{ .GET, "/server/files/gcodes/none", "", 404, null },
        .{ .GET, "/server/files/none/x", "", 404, null },
        .{ .GET, "/server/files/gcodes/../../x", "", 403, null },
        .{ .POST, jsonrpc_path, "{\"jsonrpc\":\"2.0\",\"method\":\"server.info\"}", 200, null },
    }) |case| {
        errdefer std.debug.print("{any} {s}\n", .{ case[0], case[1] });
        const reply = try handleParsed(ts.srv, .HTTP, case[0], case[1], case[2], creds, a);
        try std.testing.expectEqual(case[3], @backingInt(reply.status));
        if (case[4]) |allow| try std.testing.expectEqualStrings(allow, reply.allow.?) else try std.testing.expect(reply.allow == null);
        try std.testing.expectEqual(case[3] == 200, reply.body.len == 0);
    }
    ts.srv.octoprint_upload = false;
    try std.testing.expectEqual(.not_found, (try handleParsed(ts.srv, .HTTP, .GET, octoprint_upload_path, "", creds, a)).status);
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
                const item = parsed.value.object.get("item").?;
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

test "an emergency stop is served while every connection handler is in use" {
    const alloc = std.testing.allocator;
    const Listener = @import("listener.zig").Listener;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    try ts.startKlippyBridge();
    // Longer than the requests below may take: only a new connection ends an old one.
    ts.srv.reserve_timeout = .fromSeconds(60);
    const address = try net.IpAddress.parse("127.0.0.1", ts.port());
    // Silent peers hold all handlers, and have used up the reserved ones too.
    var clients: [Listener.max_concurrent_conns + Listener.reserved_conns]net.Stream = undefined;
    var count: usize = 0;
    defer for (clients[0..count]) |client| client.close(ts.io);
    for (&clients) |*client| {
        client.* = try address.connect(ts.io, .{ .mode = .stream });
        count += 1;
    }
    const refused = try ts.get(alloc, "/server/info");
    defer alloc.free(refused);
    try std.testing.expectEqualStrings("{\"error\":{\"code\":503,\"message\":\"Too many connections\"}}", refused);
    const script = try ts.postJson(alloc, "/server/jsonrpc", "{\"jsonrpc\":\"2.0\",\"method\":\"printer.gcode.script\",\"params\":{\"script\":\"G1\"},\"id\":1}");
    defer alloc.free(script);
    try std.testing.expectEqualStrings(refused, script);
    // The reserved handlers do not wait for Klippy's answer.
    ts.klippy_sim.?.hold_stops.store(true, .release);
    const rest = try ts.postJson(alloc, "/printer/emergency_stop", "{}");
    defer alloc.free(rest);
    try std.testing.expectEqualStrings("{\"result\":\"ok\"}", rest);
    const rpc = try ts.postJson(alloc, "/server/jsonrpc", "{\"jsonrpc\":\"2.0\",\"method\":\"printer.emergency_stop\",\"id\":1}");
    defer alloc.free(rpc);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":1}", rpc);
    try ts.klippy_sim.?.waitReceived(2);
    // A body that arrives after the answer does not reset the connection.
    const late = try address.connect(ts.io, .{ .mode = .stream });
    defer late.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var writer = late.writer(deadline.io(), &.{});
    try writer.interface.writeAll("POST /printer/emergency_stop HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n");
    try ts.klippy_sim.?.waitReceived(3);
    try ts.io.sleep(.fromMilliseconds(20), .awake);
    try writer.interface.writeAll("{}");
    try ts.io.sleep(.fromMilliseconds(20), .awake);
    var answer_buf: [1024]u8 = undefined;
    var reader = late.reader(deadline.io(), &answer_buf);
    const answer = try reader.interface.allocRemaining(alloc, .limited(answer_buf.len));
    defer alloc.free(answer);
    try std.testing.expect(std.mem.endsWith(u8, answer, "{\"result\":\"ok\"}"));
    // Linux keeps the answer after a reset, so look for the reset itself.
    for (0..2) |_| {
        try writer.interface.writeAll(" ");
        try ts.io.sleep(.fromMilliseconds(20), .awake);
    }
    // They check authorization like the others.
    try ts.app.auth_ctx.setTrustedClients("192.0.2.1");
    const denied = try ts.postJson(alloc, "/printer/emergency_stop", "{}");
    defer alloc.free(denied);
    try std.testing.expect(std.mem.find(u8, denied, "\"code\":401") != null);
    try std.testing.expectEqual(3, ts.klippy_sim.?.received.items.len);
}

test "fuzz isStopBody accepts one emergency stop only" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var body = "{\"method\":\"printer.emergency_stop\"}".*;
            try std.testing.expect(isStopBody(&body, arena.allocator()));
            const at = smith.valueRangeAtMostWithHash(u8, 0, body.len - 1, 0);
            const byte = smith.valueRangeAtMostWithHash(u8, 'a', 'z', 1);
            const same = body[at] == byte;
            body[at] = byte;
            try std.testing.expectEqual(same, isStopBody(&body, arena.allocator()));
        }
    }.run, .{});
}
