//! JSON-RPC 2.0 dispatcher, following Moonraker's `JsonRPC.dispatch`
//! (common.py).
//!
//! Handler signature:
//!   fn(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value
//!
//! Request processing, in Moonraker's order: parse error -32700; a batch array
//! answers with an array of the item responses; `jsonrpc` other than "2.0"
//! -32600; an object without `method` is a response and gets no reply; a
//! non-string method -32600; unknown method -32601; a method not exposed on the
//! caller's transport -32601 "Method not found for transport <T>"; non-object
//! params -32602 "Invalid params:"; an `auth_required` method on an
//! unauthenticated caller -32602 "Unauthorized". `errorReply` maps handler
//! errors (404 becomes -32601, 401 becomes -32602, any other keeps its HTTP
//! status). Requests without an id (or with `"id": null`) get no reply on
//! success; errors are still sent.
const std = @import("std");
const jv = @import("json/value.zig");
const Core = @import("server/core.zig").Core;
const turn = @import("server/turn.zig");
const enums = @import("server/enums.zig");
const clock = @import("util/clock.zig");
const unicode_case = @import("util/unicode_case.zig");
const error_text = @import("util/error_text.zig");

const RequestType = enums.RequestType;
const TransportType = enums.TransportType;

/// Erased handler function pointer.
pub const HandlerFn = *const fn (ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value;

pub const CachedReply = struct {
    json: []const u8,
    http: []const u8,
};

/// Handler result that can bypass `std.json.Value` re-serialization when a
/// handler already holds validated JSON bytes.
pub const RawReply = union(enum) {
    raw_json: []const u8,
    /// Owned `alloc`-allocated JSON already wrapped as `{"result":<raw>}`.
    raw_wrapped: []const u8,
    /// Pre-serialized JSON and its HTTP `{"result":...}` wrapper with
    /// process-lifetime ownership (never copied or freed per request).
    raw_cached: CachedReply,
    value: std.json.Value,
};

/// Erased handler function pointer that may return pre-encoded JSON bytes.
pub const RawHandlerFn = *const fn (ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!RawReply;

/// Params keys owned by the transports. Client-supplied values are removed
/// before injection.
pub const method_key = "_method";
pub const current_user_key = "_current_user";
pub const current_ip_key = "_remote_ip";
pub const connection_key = "_connection_id";
/// HTTP `Idempotency-Key` header value, injected by the HTTP transport so
/// handlers with a dedup ledger (job_queue post_job) can suppress a retry
/// after a lost response. Client-supplied values are stripped.
pub const idempotency_key_key = "_idempotency_key";

/// True for a params key that only a transport may set.
pub fn isTransportKey(key: []const u8) bool {
    for ([_][]const u8{ method_key, current_user_key, current_ip_key, connection_key, idempotency_key_key }) |owned| {
        if (std.mem.eql(u8, key, owned)) return true;
    }
    return false;
}

pub const Entry = struct {
    ctx: *anyopaque,
    handler: HandlerFn,
    /// Optional raw-JSON fast path used by transports when present.
    raw_handler: ?RawHandlerFn = null,
    /// Run without the Core lock (read-only handler, see ApiDef.off_core).
    off_core: bool = false,
    /// Keep the connection's turn while an off-Core handler runs (see
    /// ApiDef.brief). One that sends to Klippy passes the turn itself.
    keeps_turn: bool = false,
    auth_required: bool = true,
    /// Request type injected as `_method` (Moonraker passes it to the callback).
    verb: RequestType = .POST,
    transports: []const TransportType = std.enums.values(TransportType),
};

/// Who sent a request. In-process callers use the default (INTERNAL, trusted).
pub const Caller = struct {
    transport: TransportType = .INTERNAL,
    /// Authenticated user, injected as `_current_user` for access.* methods.
    user: ?[]const u8 = null,
    /// Client address, injected as `_remote_ip` for access.* methods.
    remote_ip: ?[]const u8 = null,
    /// HTTP `Idempotency-Key` header, injected as `_idempotency_key`.
    /// Null on WS/MQTT/internal transports (those carry job_ids in the body).
    idempotency_key: ?[]const u8 = null,
    /// No authenticated user: `auth_required` methods answer "Unauthorized".
    /// `processObject` also applies this to every network caller that is neither
    /// `trusted` nor has a `user`, so a transport that omits it stays denied.
    need_auth: bool = false,
    /// Explicitly trusted in-process caller (bare test servers with no auth
    /// component). Network transports never set this; without it, a caller
    /// with no `user` is unauthenticated regardless of `need_auth`.
    trusted: bool = false,
    connection_id: ?u64 = null,
    screen: ?Screen = null,
};

/// Transport-specific screening after method, params and authentication checks.
pub const Screen = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, *std.json.Value, std.mem.Allocator) anyerror!void,
};

/// Comptime-known wrapper, so that a runtime handler pointer can run inside
/// `Core.run` (which requires a comptime-known function). Shared by the REST
/// and JSON-RPC paths.
pub fn callHandlerTramp(handler: HandlerFn, ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return handler(ctx, params, alloc);
}

/// A handler error as Moonraker reports it: the ServerError status and message.
pub const ErrorReply = struct {
    status: std.http.Status,
    message: []const u8,
    /// JSON-RPC code: `JsonRPC.execute_method` maps 404 to -32601 and 401 to
    /// -32602; any other ServerError, including a bad argument (400), keeps
    /// its status. -32602 "Invalid params:" is only for non-object params.
    rpc_code: i64,
    data: ?std.json.Value = null,
    /// `Retry-After` seconds for a 429 (login throttle window). Null when the
    /// delay is not known (a full job queue depends on print progress).
    retry_after: ?u64 = null,
};

/// Map a handler error to its HTTP status, JSON-RPC code and message. The
/// message may be allocated in `alloc`.
pub fn errorReply(err: anyerror, params: std.json.Value, alloc: std.mem.Allocator) error{OutOfMemory}!ErrorReply {
    if (err == error.UpstreamRequestFailed and params == .object) {
        const slot = params.object.get(method_key) orelse .null;
        if (slot == .object) {
            const code = slot.object.get("status") orelse .null;
            const message = slot.object.get("message") orelse .null;
            if (code == .integer and code.integer >= 400 and code.integer <= 599 and message == .string) {
                return .{ .status = @fromBackingInt(@intCast(code.integer)), .message = message.string, .data = slot.object.get("data"), .rpc_code = switch (code.integer) {
                    404 => -32601,
                    401 => -32602,
                    else => code.integer,
                } };
            }
        }
    }
    const status: std.http.Status, const message: []const u8 = switch (err) {
        error.InvalidParams => .{ .bad_request, "Invalid params" },
        error.MissingFilename => .{ .bad_request, "No data for argument: filename" },
        error.ConfigWebcam => .{ .bad_request, "Cannot change a webcam sourced from Moonraker configuration" },
        error.MissingWebcamName => .{ .bad_request, "No data for argument: name" },
        error.Forbidden => .{ .forbidden, "Forbidden" },
        // file_manager.py _handle_operation_check.
        error.FileInUse => .{ .forbidden, "File currently in use" },
        // os.mkdir, os.rmdir and shutil refusals.
        error.FileExists => .{ .bad_request, "File exists" },
        error.DirNotEmpty => .{ .bad_request, "Directory not empty" },
        error.SourceNotRemoved => .{ .internal_server_error, "The copy is complete, but the source could not be removed" },
        error.NotFound => .{ .not_found, "Not Found" },
        // file_manager.py get_file_metadata.
        error.MetadataNotAvailable => .{ .not_found, try alloc.print("Metadata not available for <{s}>", .{paramStr(params, "filename")}) },
        // analysis.py; the "exit" typo is Moonraker's.
        error.GcodeNotFound => .{ .bad_request, try alloc.print("GCode File '{s}' does not exit in gcodes path", .{std.mem.trim(u8, paramStr(params, "filename"), "/")}) },
        error.UnknownDbNamespace => .{ .not_found, try alloc.print("Namespace {s} not found", .{paramStr(params, "namespace")}) },
        error.MissingDbKey => .{ .not_found, try alloc.print("Key '{s}' in namespace '{s}' not found", .{ paramStr(params, "key"), paramStr(params, "namespace") }) },
        // The store's NotAnObject is a client-caused dotted-path conflict
        // (an intermediate segment is not an object), like a bad key.
        error.NotAnObject => .{ .bad_request, "Key path segment is not an object" },
        // Moonraker ServerError("Klippy Host not connected", 503).
        error.KlippyDisconnected => .{ .service_unavailable, "Klippy Host not connected" },
        // The connection closed while the request was waiting for its reply.
        error.KlippyConnectionLost => .{ .service_unavailable, "Klippy Disconnected" },
        error.MqttNotConfigured => .{ .service_unavailable, "MQTT not configured" },
        error.MqttTimeout => .{ .gateway_timeout, "MQTT Subscribe Timed Out" },
        error.MqttPublishTimeout => .{ .gateway_timeout, "MQTT Publish Timed Out" },
        error.DuplicateMqttRequest => .{ .bad_request, "Duplicate MQTT Request" },
        error.ServiceUnavailable, error.NotReady => .{ .service_unavailable, "Service Unavailable" },
        error.UpdateRefusedPrinting => .{ .service_unavailable, "Update Refused: Klippy is printing" },
        error.UpdateBusy => .{ .service_unavailable, "Server is busy, cannot perform refresh" },
        // power.py process_request with locked_while_printing.
        error.PrinterLocked => .{ .bad_request, try alloc.print("Unable to change power for {s} while printing", .{paramStr(params, "device")}) },
        // power.py _send_power_request failure, or wled.py _send_wled_command.
        error.DeviceRequestFailed => .{ .bad_request, if (paramStr(params, "strip").len > 0)
            "WLED: Error"
        else
            try alloc.print("Error Setting Device Status: {s} to {s}", .{ paramStr(params, "device"), paramStr(params, "action") }) },
        // machine.py _handle_service_request.
        error.ServiceNotAllowed => .{ .bad_request, try alloc.print("Service '{s}' not allowed", .{paramStr(params, "service")}) },
        error.ServiceNotInstalled => .{ .bad_request, try alloc.print("Service '{s}' not installed", .{paramStr(params, "service")}) },
        // A service action whose provider command exited nonzero (systemctl /
        // supervisorctl / simple script) is an upstream failure, like
        // GitFailed/DeviceRequestFailed: the request was well formed.
        error.CommandFailed => .{ .bad_gateway, "Service command failed" },
        // Update shell / service-restart / zip-deploy failures are upstream
        // failures like GitFailed (502), not malformed requests. A zip
        // source that is a git checkout is refused before any network
        // work (update_net GitDirectory): a conflict with current state.
        error.ShellFailed => .{ .bad_gateway, "Shell command failed" },
        error.GitDirectory => .{ .conflict, "Destination is a git checkout" },
        error.UnsafeArchivePath => .{ .bad_gateway, "Unsafe archive path in release" },
        error.ReleaseTooLarge => .{ .bad_gateway, "Release archive too large" },
        error.InvalidRelease => .{ .bad_gateway, "Invalid release archive" },
        error.ReleaseAssetMissing => .{ .bad_gateway, "Release asset missing" },
        error.ReleaseVersionMismatch => .{ .bad_gateway, "Release version mismatch" },
        error.UnsafePersistentFile => .{ .bad_gateway, "Unsafe persistent file in release" },
        // Bounded command output (machine runCmd.StreamTooLong) and a spoolman
        // upstream that drops the connection mid-flight are upstream faults,
        // like the mapped upstream timeouts, never a generic 500.
        error.StreamTooLong => .{ .bad_gateway, "Upstream output too large" },
        error.ConnectionResetByPeer => .{ .bad_gateway, "Upstream connection reset by peer" },
        error.BrokenPipe => .{ .bad_gateway, "Upstream connection broken" },
        // The secure random source failed while an API key was created
        // (authorization): the server is not available, like IoUnavailable.
        error.EntropyUnavailable => .{ .service_unavailable, "Secure random unavailable" },
        // confighelper list-length bounds (machine service allowlist,
        // database namespace list): a request/config value over the bound
        // is a bad request, like InvalidParams.
        error.InvalidServiceName => .{ .bad_request, "Invalid service name" },
        // loghelper.py rollover.
        error.UnknownApplication => .{ .bad_request, try alloc.print("Unknown application {s}", .{paramStr(params, "application")}) },
        // system_deploy.py without a package provider.
        error.NoPackageProvider => .{ .bad_request, "Cannot upgrade packages, no provider set" },
        // octoprint_compat.py _select_file.
        error.UnsupportedCommand => .{ .bad_request, try alloc.print("Unsupported Command: {s}", .{paramStr(params, "command")}) },
        error.SelectNotGcodes => .{ .bad_request, "File must be located in the 'gcodes' root" },
        error.FileDoesNotExist => .{ .bad_request, "File does not exist" },
        // Forge-X packaged G-code upload (gcode_3mf.zig extract, reached via
        // the multipart upload path). Every failure here is caused by the
        // bytes the client sent: a non-numeric/zero `plateindex`, a plate
        // that is not in the archive, several plates with no selection, a
        // linked/special entry, a corrupt zip/MD5, or an archive over the
        // size/entry bound. ArchiveTooLarge is 413 like the upload handler's
        // own UploadTooLarge; the rest are 400 like FileDoesNotExist.
        error.InvalidPlateIndex => .{ .bad_request, "Invalid plateindex" },
        error.PlateNotFound => .{ .bad_request, "Plate not found in archive" },
        error.MultiplePlates => .{ .bad_request, "Multiple plates in archive; specify plateindex" },
        error.DuplicatePlate => .{ .bad_request, "Duplicate plate in archive" },
        error.UnsafeArchiveType => .{ .bad_request, "Unsafe archive entry type" },
        error.InvalidMd5 => .{ .bad_request, "Invalid MD5 in archive" },
        error.Md5Mismatch => .{ .bad_request, "MD5 mismatch in archive" },
        error.ZipChecksumMismatch => .{ .bad_request, "Archive checksum mismatch" },
        error.ArchiveTooLarge => .{ .payload_too_large, "Archive too large" },
        error.Conflict => .{ .conflict, "Conflict" },
        error.AgentNotConnected => .{ .bad_request, try alloc.print("Agent {s} not connected", .{paramStr(params, "agent")}) },
        error.ReservedEvent => .{ .bad_request, try alloc.print("Event '{s}' is reserved", .{paramStr(params, "event")}) },
        error.NoAgentConnection => .{ .bad_request, "No connection detected" },
        error.AgentEventsOnly => .{ .bad_request, "Only connections of the 'agent' type can send events" },
        error.AgentMethodsOnly => .{ .bad_request, "Only connections of the 'agent' type can register methods" },
        error.AgentArgumentsInvalid => .{ .bad_request, "The 'arguments' field must contain an object or a list" },
        error.AgentDuplicate => .{ .bad_request, try alloc.print("Agent '{s}' already registered and connected'", .{paramStr(params, "client_name")}) },
        error.AgentMethodDuplicate => .{ .bad_request, try alloc.print("Remote method ({s}) already registered", .{paramStr(params, "method_name")}) },
        error.AgentDisconnected => .{ .internal_server_error, "Client Socket Disconnected" },
        error.AgentRequestTimedOut => .{ .internal_server_error, "Agent request timed out" },
        // Moonraker login failures (authorization.py): unknown user and wrong
        // password are client errors naming which one failed.
        error.UnknownUser => .{ .bad_request, "Invalid username" },
        error.InvalidPassword => .{ .bad_request, "Invalid Password" },
        error.InvalidSource => .{ .bad_request, "Invalid source" },
        error.ReservedUser => .{ .bad_request, "Username is reserved" },
        error.UserExists => .{ .bad_request, "User already exists" },
        error.AppriseNotAvailable => .{ .bad_request, "Apprise not available" },
        error.AgentCapacity => .{ .service_unavailable, "Too many pending agent requests" },
        error.EstimatorNotAvailable => .{ .bad_request, "Estimator not available" },
        error.EstimatorConfigNotFound => .{ .bad_request, "Estimator config file does not exist" },
        error.EstimatorKlippyNotReady => .{ .gateway_timeout, "Klipper Estimator cannot dump configuration, Klippy not ready" },
        error.EstimatorTimedOut => .{ .internal_server_error, "Klipper Estimator timed out" },
        error.EstimatorCommandFailed => .{ .internal_server_error, "Klipper Estimator command failed" },
        error.EstimatorInvalidOutput => .{ .internal_server_error, "Invalid Klipper Estimator output" },
        error.EstimatorFileChanged => .{ .conflict, "GCode file changed during analysis" },
        // A Klippy error result carries its message (`klippy_connection.py`
        // `_process_command`). This fallback is only for a rejection that
        // arrived without one.
        error.KlippyRequestFailed => .{ .bad_request, "Malformed Klippy Response" },
        // A second start while print_stats is already printing or paused.
        error.PrinterBusy => .{ .conflict, "Printer is busy" },
        error.KlippyRequestTimedOut => .{ .internal_server_error, "Klippy request timed out" },
        error.Unauthorized => .{ .unauthorized, "Unauthorized" },
        // Login throttle (authorization login path): failed passwords
        // answer 429 once they reach the limit of the window.
        error.TooManyAttempts => .{ .too_many_requests, "Too Many Attempts" },
        // Bad client input arriving inside a component parser (invalid UTF-8
        // in a proxy/subscription body, oversized MQTT subscription names):
        // the same 400 as InvalidParams, not a 500.
        error.InvalidStatusObjects, error.InvalidTopic, error.InvalidUtf8 => .{ .bad_request, "Invalid params" },
        // Client-caused conflicts/validation from component handlers that
        // reach errorReply directly (timelapse render/settings/backup,
        // database backup paths, sensor/power/wled lookups, canceled
        // upstream waits): 409 like Conflict/PrinterBusy/PreflightRejected,
        // 400 like InvalidParams, or 408 for a canceled wait, never
        // a generic 500 for a client mistake. Timelapse internals that are
        // not the client's bytes (camera/ffmpeg) stay 502.
        error.PrinterNotIdle, error.PathAlreadyExists, error.UploadChanged => .{ .conflict, "Conflict" },
        error.InvalidPath, error.InvalidSnapshot, error.InvalidValue, error.InvalidUuid => .{ .bad_request, "Invalid params" },
        // Client mistakes that handlers can return and that must not become a
        // generic 500: an oversized timelapse extra-args list, a power device
        // whose response template yields neither on nor off, a WS-only
        // method invoked off-WS (the transport check normally refuses it
        // first), and a missing command runner (503, not an internal fault).
        error.TooManyArguments, error.InvalidTemplateResult => .{ .bad_request, "Invalid params" },
        error.WsOnlyMethod => .{ .not_found, "Not Found" },
        error.NoCommandRunner => .{ .service_unavailable, "Service Unavailable" },
        error.AccessDenied => .{ .forbidden, "Forbidden" },
        error.Canceled => .{ .request_timeout, "Request Canceled" },
        error.CameraOffline, error.PreviewFailed, error.InvalidTimeFormat => .{ .bad_gateway, "Bad Gateway" },
        // Update preflight (service verification) refused before any git ran:
        // the request conflicts with current server state, like
        // UpdateRefusedPrinting.
        error.PreflightRejected => .{ .conflict, "Update preflight rejected" },
        // Oversized snapshot download in timelapse, like ArchiveTooLarge.
        error.SnapshotTooLarge => .{ .payload_too_large, "Snapshot too large" },
        // Upstream subprocess/device failures, like KlippyRequestFailed.
        error.GitFailed => .{ .bad_gateway, "Git operation failed" },
        error.Td1RebootFailed => .{ .bad_gateway, "Device reboot failed" },
        // Component not wired on this server (no io handle): not ready,
        // like ServiceUnavailable, not an internal fault.
        error.IoUnavailable => .{ .service_unavailable, "Service Unavailable" },
        // Upstream proxy timeout (spoolman), like MqttTimeout.
        error.Timeout => .{ .gateway_timeout, "Gateway Timeout" },
        // No room to store (timelapse render/save space reserve).
        error.InsufficientSpace => .{ .insufficient_storage, "Insufficient Storage" },
        // The client cannot fix a statvfs failure. Moonraker's shutil raise
        // is a 500 there too, so this 500 is on purpose.
        error.DiskUsageUnavailable => .{ .internal_server_error, "Internal Server Error" },
        error.BackendError => .{ .internal_server_error, "Internal Server Error" },
        // Job-queue bound (post_job past max_queued_jobs): full queue is a
        // client-visible limit, not an internal error.
        error.TooManyJobs => .{ .too_many_requests, "Too Many Jobs" },
        // Moonraker klippy_connection.py: objects/subscribe needs a socket.
        error.NoSubscriptionConnection => .{ .bad_request, "No connection associated with subscription request" },
        else => .{ .internal_server_error, "Internal Server Error" },
    };
    const rpc_code: i64 = if (err == error.DuplicateMqttRequest) -10000 else rpcCode(status);
    // Login throttle window (authorization.login_failure_window_s = 300):
    // retrying sooner cannot succeed while the trailing window is spent.
    const retry_after: ?u64 = if (err == error.TooManyAttempts) 300 else null;
    return .{ .status = status, .message = message, .rpc_code = rpc_code, .retry_after = retry_after };
}

/// `errorReply` for the error of a request handler that ran on this thread, with
/// the text the handler gave (`error_text.fail`). Call `error_text.clear` before the
/// handler.
pub fn handlerErrorReply(err: anyerror, params: std.json.Value, alloc: std.mem.Allocator) error{OutOfMemory}!ErrorReply {
    var reply = try errorReply(err, params, alloc);
    const given = error_text.take(err) orelse return reply;
    reply.message = try alloc.dupe(u8, given.text);
    if (given.status) |status| {
        reply.status = status;
        reply.rpc_code = rpcCode(status);
    }
    return reply;
}

/// The JSON-RPC code of a ServerError status.
fn rpcCode(status: std.http.Status) i64 {
    return switch (status) {
        .not_found => -32601,
        .unauthorized => -32602,
        else => @backingInt(status),
    };
}

/// A handler that runs this long or longer logs one warning. Faster handlers
/// stay silent, so that there is no log line per request. 1 s is well above
/// healthy handlers and well below a stall that a client notices. The JSON-RPC
/// dispatcher (`processObject`) and the REST transport (`routeResponse`) both
/// report through `logSlowDispatch`.
pub const slow_dispatch_ms: u64 = 1_000;

/// True when `elapsed_ms` reaches the threshold.
pub fn isSlowDispatch(elapsed_ms: u64) bool {
    return elapsed_ms >= slow_dispatch_ms;
}

/// Which request a log line is about. REST requests have neither value.
pub const LogContext = struct {
    /// From `formatRequestId`.
    request_id: ?[]const u8 = null,
    connection_id: ?u64 = null,

    pub fn format(self: LogContext, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.connection_id) |id| try w.print("connection {d}, ", .{id});
        try w.print("request {s}", .{self.request_id orelse "-"});
    }
};

pub fn logSlowDispatch(transport: TransportType, method: []const u8, started_ns: u64, io: std.Io, ctx: LogContext) void {
    const elapsed_ms = clock.elapsedMs(io, started_ns);
    if (isSlowDispatch(elapsed_ms)) std.log.warn("{t} {s} ({f}) took {d} ms", .{ transport, method, ctx, elapsed_ms });
}

/// Render a JSON-RPC id for a log line without allocating: numbers and
/// strings print directly, null/absent print as "-", and
/// any other value prints as "?". An id longer than `buf` is cut. Strings are
/// cut at a UTF-8 boundary (`truncateUtf8`), because a byte cut would leave
/// a dangling lead byte in the log line. Invalid interior bytes are cut at
/// their position, so the result always validates.
pub fn formatRequestId(buf: []u8, id: std.json.Value) []const u8 {
    return switch (id) {
        .null => "-",
        .integer => |n| std.mem.print(buf, "{d}", .{n}) catch buf[0..@min(buf.len, 1)],
        .float => |f| std.mem.print(buf, "{d}", .{f}) catch "-",
        .string => |s| blk: {
            const cut = unicode_case.truncateUtf8(s, buf.len);
            @memcpy(buf[0..cut.len], cut);
            break :blk buf[0..cut.len];
        },
        else => "?",
    };
}

/// Log a handler fault that maps to a 5xx reply. Expected client errors
/// (4xx: bad params, not found, unauthorized) stay silent, because the caller
/// sees them in the reply. 5xx means this process failed to serve a valid
/// request, and the generic "Internal Server Error" reply names neither the
/// method nor the cause. `reply.status` decides, so a handler error with an
/// explicit 5xx mapping (klippy timeout, agent gone) logs too.
/// Method and request id come from the wire; `main.logFn` escapes them.
pub fn logFault(transport: TransportType, method: []const u8, err: anyerror, reply: ErrorReply, ctx: LogContext) void {
    if (@backingInt(reply.status) < 500) return;
    std.log.warn("{t} {s} ({f}) failed ({s}): {s}", .{ transport, method, ctx, @errorName(err), reply.message });
}

/// Replace the reserved verb slot after an upstream failure. The caller must
/// immediately return UpstreamRequestFailed. Storage belongs to alloc.
/// Returns false when `params` has no server-owned slot (a direct internal
/// call that never went through `requestParams`); the caller should then
/// return its own error instead of UpstreamRequestFailed, whose reply would
/// otherwise be the generic 500 with no status/message.
pub fn setErrorReply(alloc: std.mem.Allocator, params: std.json.Value, status: std.http.Status, message: []const u8) error{OutOfMemory}!bool {
    if (params != .object) return false;
    const slot = params.object.getPtr(method_key) orelse return false;
    var fields: std.json.ObjectMap = .empty;
    try fields.put(alloc, "status", .{ .integer = @backingInt(status) });
    try fields.put(alloc, "message", .{ .string = try alloc.dupe(u8, message) });
    slot.* = .{ .object = fields };
    return true;
}

test "a 5xx handler fault is logged with method and error; a 4xx is not" {
    // The log goes to stderr and cannot be captured portably, so check what
    // can be observed: both faults still map to their unchanged replies
    // (logging adds a line, never changes the answer), and logFault accepts
    // the mapped replies for both classes.
    const a = std.testing.allocator;
    var d = try makeDispatcher(a);
    defer d.deinit();
    const boom = try d.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"bang\",\"params\":{}}", a);
    defer a.free(boom);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, boom, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 400), parsed.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("Invalid params", parsed.value.object.get("error").?.object.get("message").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("id").?.integer);
    // errorReply maps an unknown error to 500.
    const reply5 = try errorReply(error.BackendBoom, .null, a);
    try std.testing.expectEqual(std.http.Status.internal_server_error, reply5.status);
    try std.testing.expectEqual(@as(i64, 500), reply5.rpc_code);
    logFault(.INTERNAL, "bang", error.InvalidParams, .{ .status = .bad_request, .rpc_code = 400, .message = "Invalid params" }, .{});
    logFault(.INTERNAL, "bang", error.BackendBoom, .{ .status = .internal_server_error, .rpc_code = 500, .message = "Internal Server Error" }, .{});
    // A method name that fills the line and holds a multi-byte character must
    // not panic or be split: the fixed log buffer cuts the finished line at a
    // UTF-8 boundary.
    var long_method: [2048]u8 = @splat('m');
    @memcpy(long_method[1500..1502], "\u{e9}");
    logFault(.INTERNAL, &long_method, error.BackendBoom, .{ .status = .internal_server_error, .rpc_code = 500, .message = "x" }, .{});
}

test "a batch runs its emergency stop first and keeps the reply order" {
    const Log = struct {
        calls: [3]u8 = undefined,
        len: usize = 0,

        fn note(ctx: *anyopaque, name: u8) std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls[self.len] = name;
            self.len += 1;
            return .{ .string = "ok" };
        }
        fn script(ctx: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return note(ctx, 'g');
        }
        fn halt(ctx: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return note(ctx, 's');
        }
    };
    var log: Log = .{};
    var d = Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    try d.register("script", &log, Log.script);
    try d.register(stop_method, &log, Log.halt);
    const reply = try d.handle("[{\"jsonrpc\":\"2.0\",\"method\":\"script\",\"id\":1},{\"jsonrpc\":\"2.0\",\"method\":\"printer.emergency_stop\",\"id\":2},{\"jsonrpc\":\"2.0\",\"method\":\"script\",\"id\":3}]", std.testing.allocator);
    defer std.testing.allocator.free(reply);
    try std.testing.expectEqualStrings("sgg", &log.calls);
    try std.testing.expectEqualStrings("[{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":1},{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":2},{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":3}]", reply);
}

test "LogContext names the connection and the request" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("request -", try std.mem.print(&buf, "{f}", .{LogContext{}}));
    try std.testing.expectEqualStrings("connection 3, request 42", try std.mem.print(&buf, "{f}", .{LogContext{ .request_id = "42", .connection_id = 3 }}));
}

test "formatRequestId renders wire ids and degrades safely" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("-", formatRequestId(&buf, .null));
    try std.testing.expectEqualStrings("42", formatRequestId(&buf, .{ .integer = 42 }));
    try std.testing.expectEqualStrings("-7", formatRequestId(&buf, .{ .integer = -7 }));
    try std.testing.expectEqualStrings("abc", formatRequestId(&buf, .{ .string = "abc" }));
    try std.testing.expectEqualStrings("?", formatRequestId(&buf, .{ .bool = true }));
    // Truncation must not split a multi-byte sequence nor keep invalid
    // bytes: the result feeds a log line as text.
    var small: [16]u8 = undefined;
    const split = formatRequestId(&small, .{ .string = "123456789012345" ++ "\xc3\xa9" ++ "tail" });
    try std.testing.expectEqualStrings("123456789012345", split);
    try std.testing.expect(std.unicode.utf8ValidateSlice(split));
    try std.testing.expectEqualStrings("a", formatRequestId(&small, .{ .string = "a\xffb" }));
}

test "fuzz formatRequestId never crashes on arbitrary ids" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [16]u8 = undefined;
            const v = smith.value(i64);
            _ = formatRequestId(&buf, .{ .integer = v });
            var bytes: [40]u8 = undefined;
            smith.bytesWithHash(&bytes, 3);
            try std.testing.expect(std.unicode.utf8ValidateSlice(formatRequestId(&buf, .{ .string = &bytes })));
            _ = formatRequestId(&buf, .{ .float = @floatFromInt(v) });
        }
    }.run, .{});
}

test "slow dispatch threshold gates the latency warn" {
    try std.testing.expect(!isSlowDispatch(0));
    try std.testing.expect(!isSlowDispatch(slow_dispatch_ms - 1));
    try std.testing.expect(isSlowDispatch(slow_dispatch_ms));
    try std.testing.expect(isSlowDispatch(slow_dispatch_ms + 1));
}

test "fuzz slow dispatch threshold never underflows" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const v = smith.value(u64);
            _ = isSlowDispatch(v);
            try std.testing.expect(isSlowDispatch(v) == (v >= slow_dispatch_ms));
        }
    }.run, .{});
}

test "MQTT publish timeout preserves its gateway status and message" {
    const reply = try errorReply(error.MqttPublishTimeout, .null, std.testing.allocator);
    try std.testing.expectEqual(std.http.Status.gateway_timeout, reply.status);
    try std.testing.expectEqual(@as(i64, 504), reply.rpc_code);
    try std.testing.expectEqualStrings("MQTT Publish Timed Out", reply.message);
}

/// The string at `key` in `params`, or "" when absent or not a string.
fn paramStr(params: std.json.Value, key: []const u8) []const u8 {
    if (params != .object) return "";
    return switch (params.object.get(key) orelse return "") {
        .string => |s| s,
        else => "",
    };
}

/// True for methods whose handler reads the caller's identity: access.*, those
/// that only the privileged principals may call, and those that start or queue a
/// print, for the user in its history. A handler that gates on the identity must
/// be listed here, because it trusts a call without one as internal. Both
/// transports use this list (HTTP through `registry.Route`).
pub fn takesIdentity(method: []const u8) bool {
    if (std.mem.startsWith(u8, method, "access.") or std.mem.startsWith(u8, method, "debug.database.")) return true;
    for ([_][]const u8{
        "server.database.post_backup",               "server.database.delete_backup",
        "server.database.restore",                   "server.database.compact",
        "machine.sudo.info",                         "machine.sudo.password",
        "printer.print.start",                       "server.job_queue.post_job",
        "api.files.moonraker.(?P<relative_path>.+)",
    }) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

/// Overtakes every other request of its connection or batch.
pub const stop_method = "printer.emergency_stop";

/// True when `request` is a JSON object whose `method` field equals `name`.
pub fn hasMethod(request: std.json.Value, name: []const u8) bool {
    if (request != .object) return false;
    const method = request.object.get("method") orelse return false;
    return method == .string and std.mem.eql(u8, method.string, name);
}

pub fn isStop(request: std.json.Value) bool {
    return hasMethod(request, stop_method);
}

/// Index of the first emergency stop in a batch.
pub fn stopIndex(batch: []const std.json.Value) ?usize {
    for (batch, 0..) |item, i| if (isStop(item)) return i;
    return null;
}

/// Set `_method` and any applicable transport/identity keys on `obj`.
/// Callers must strip client-supplied transport keys before calling this.
pub fn injectTransportKeys(
    alloc: std.mem.Allocator,
    obj: *std.json.ObjectMap,
    verb: RequestType,
    caller: Caller,
    identity: bool,
) error{OutOfMemory}!void {
    const extra: usize = @as(usize, 1) +
        @intFromBool(caller.transport == .WEBSOCKET and caller.connection_id != null) +
        @intFromBool(identity and caller.user != null) +
        @intFromBool(identity and caller.remote_ip != null) +
        @intFromBool(caller.idempotency_key != null);
    try obj.ensureTotalCapacity(alloc, obj.count() + extra);
    try obj.put(alloc, method_key, .{ .string = @tagName(verb) });
    if (caller.transport == .WEBSOCKET) if (caller.connection_id) |id| try obj.put(alloc, connection_key, .{ .integer = @intCast(id) });
    if (identity) {
        if (caller.user) |u| try obj.put(alloc, current_user_key, .{ .string = u });
        if (caller.remote_ip) |ip| try obj.put(alloc, current_ip_key, .{ .string = ip });
    }
    if (caller.idempotency_key) |k| try obj.put(alloc, idempotency_key_key, .{ .string = k });
}

/// Build handler params from the request's object: drop client-supplied
/// transport keys, set `_method` to `verb`, and when `identity` is set add the
/// caller's user and client address. Entries are copied shallowly into `alloc`.
pub fn requestParams(
    alloc: std.mem.Allocator,
    src: ?std.json.ObjectMap,
    verb: RequestType,
    caller: Caller,
    identity: bool,
) error{OutOfMemory}!std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (src) |s| {
        try obj.ensureTotalCapacity(alloc, s.count() + 4);
        var it = s.iterator();
        while (it.next()) |e| {
            if (!isTransportKey(e.key_ptr.*)) obj.putAssumeCapacity(e.key_ptr.*, e.value_ptr.*);
        }
    }
    try injectTransportKeys(alloc, &obj, verb, caller, identity);
    return .{ .object = obj };
}

pub const Dispatcher = struct {
    alloc: std.mem.Allocator,
    methods: std.StringHashMap(Entry),
    /// Finds methods that become known while the server runs.
    fallback: ?Fallback = null,
    /// Serialized-core handle. Set by App after init so `handle` can acquire Core
    /// per method (read-only methods skip it). Null in bare unit tests, whose
    /// handlers run unlocked (single-threaded, no concurrency to serialize).
    core: ?*Core = null,
    io: ?std.Io = null,

    pub const Fallback = struct {
        ctx: *anyopaque,
        /// Called without locks, from any task.
        find: *const fn (*anyopaque, method: []const u8) ?Entry,
    };

    /// The entry of `method`. A registered one hides that of the fallback.
    pub fn find(self: *const Dispatcher, method: []const u8) ?Entry {
        if (self.methods.get(method)) |entry| return entry;
        const fallback = self.fallback orelse return null;
        return fallback.find(fallback.ctx, method);
    }

    pub fn init(alloc: std.mem.Allocator) Dispatcher {
        return .{
            .alloc = alloc,
            .methods = std.StringHashMap(Entry).init(alloc),
        };
    }

    pub fn deinit(self: *Dispatcher) void {
        self.methods.deinit();
    }

    /// Set the runtime Core and io, so that `handle` serializes methods that are not read-only.
    pub fn setRuntime(self: *Dispatcher, core: *Core, io: std.Io) void {
        self.core = core;
        self.io = io;
    }

    /// Register a method with default `Entry` settings. `name` must outlive
    /// the Dispatcher.
    pub fn register(
        self: *Dispatcher,
        name: []const u8,
        ctx: *anyopaque,
        handler: HandlerFn,
    ) error{OutOfMemory}!void {
        try self.registerEntry(name, .{ .ctx = ctx, .handler = handler });
    }

    /// Register a method with explicit settings. `name` must outlive the
    /// Dispatcher.
    pub fn registerEntry(self: *Dispatcher, name: []const u8, entry: Entry) error{OutOfMemory}!void {
        try self.methods.put(name, entry);
    }

    /// Process a raw request from an in-process caller (INTERNAL transport, no
    /// authentication). Returns owned response bytes, or an empty slice when
    /// there is nothing to send. Malformed input produces a JSON-RPC error.
    pub fn handle(self: *Dispatcher, request_json: []const u8, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, request_json, .{}) catch {
            return jv.errorResponse(alloc, .null, -32700, "Parse error");
        };
        defer parsed.deinit();
        return self.handleParsedRoot(.{}, parsed.value, alloc);
    }

    /// Log and reject a request that exceeded `jv.max_value_depth`.
    pub fn rejectTooDeep(alloc: std.mem.Allocator, caller: Caller) error{OutOfMemory}![]u8 {
        return invalidRequest(alloc, caller, .null, "nested too deeply");
    }

    /// Process an already-parsed request for `caller`. `root`'s backing memory
    /// must outlive this call. Returns owned bytes in `alloc`; empty when
    /// there is nothing to send.
    pub fn handleParsedRoot(self: *Dispatcher, caller: Caller, root: std.json.Value, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        // std.json.Stringify recurses per nesting level; the id is echoed, so
        // an over-deep request is refused before anything is serialized.
        if (jv.exceedsDepth(root, jv.max_value_depth)) {
            return rejectTooDeep(alloc, caller);
        }
        return self.handleParsedRootChecked(caller, root, alloc);
    }

    /// Like `handleParsedRoot`, for callers that already verified
    /// `!jv.exceedsDepth(root, jv.max_value_depth)`.
    pub fn handleParsedRootChecked(self: *Dispatcher, caller: Caller, root: std.json.Value, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        switch (root) {
            .object => |obj| return (try self.processObject(caller, obj, alloc)) orelse alloc.dupe(u8, &.{}),
            .array => |items| {
                // An empty batch is an invalid request, like a non-object batch
                // item below. A client could not tell an empty reply from the
                // one to a batch of notifications.
                if (items.items.len == 0) return invalidRequest(alloc, caller, .null, "empty batch");
                var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 128);
                defer out.deinit();
                // An emergency stop does not wait for the items before it.
                const stop = stopIndex(items.items);
                const stop_reply = if (stop) |i| try self.processObject(caller, items.items[i].object, alloc) else null;
                defer if (stop_reply) |reply| alloc.free(reply);
                for (items.items, 0..) |item, i| {
                    const resp = (if (i == stop) stop_reply else switch (item) {
                        .object => |obj| try self.processObject(caller, obj, alloc),
                        else => try invalidRequest(alloc, caller, .null, "non-object batch item"),
                    }) orelse continue;
                    defer if (i != stop) alloc.free(resp);
                    out.writer.writeByte(if (out.written().len == 0) '[' else ',') catch return error.OutOfMemory;
                    out.writer.writeAll(resp) catch return error.OutOfMemory;
                }
                if (out.written().len == 0) return alloc.dupe(u8, &.{});
                out.writer.writeByte(']') catch return error.OutOfMemory;
                return out.toOwnedSlice();
            },
            else => return invalidRequest(alloc, caller, .null, "non-object request"),
        }
    }

    /// Log and answer a request that is not valid JSON-RPC. The log line never
    /// includes the frame, which comes from the client.
    fn invalidRequest(alloc: std.mem.Allocator, caller: Caller, id: std.json.Value, reason: []const u8) error{OutOfMemory}![]u8 {
        var buf: [64]u8 = undefined;
        const ctx: LogContext = .{ .request_id = formatRequestId(&buf, id), .connection_id = caller.connection_id };
        std.log.warn("{t} malformed request ({f}): {s}", .{ caller.transport, ctx, reason });
        return jv.errorResponse(alloc, id, -32600, "Invalid Request");
    }

    /// One request object. Null means no reply (a response object, or a
    /// successful request without an id).
    fn processObject(self: *Dispatcher, caller: Caller, obj: std.json.ObjectMap, alloc: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        // Everything except the returned bytes is freed on return.
        var handler_arena = std.heap.ArenaAllocator.init(alloc);
        defer handler_arena.deinit();
        const handler_alloc = handler_arena.allocator();

        const id: std.json.Value = obj.get("id") orelse .null;
        var id_buf: [64]u8 = undefined;
        const log_ctx: LogContext = .{ .request_id = formatRequestId(&id_buf, id), .connection_id = caller.connection_id };
        const jsonrpc_field = obj.get("jsonrpc") orelse .null;
        if (jsonrpc_field != .string or !std.mem.eql(u8, jsonrpc_field.string, "2.0")) return try invalidRequest(alloc, caller, id, "bad or missing jsonrpc field");
        const method_field = obj.get("method") orelse return null;
        if (method_field != .string) return try invalidRequest(alloc, caller, id, "method is not a string");
        const method = method_field.string;

        const entry = self.find(method) orelse return try jv.errorResponse(alloc, id, -32601, "Method not found");
        if (std.mem.findScalar(TransportType, entry.transports, caller.transport) == null) {
            const msg = try handler_alloc.print("Method not found for transport {t}", .{caller.transport});
            return try jv.errorResponse(alloc, id, -32601, msg);
        }
        const src: ?std.json.ObjectMap = switch (obj.get("params") orelse std.json.Value{ .object = .empty }) {
            .object => |o| o,
            else => return try jv.errorResponse(alloc, id, -32602, "Invalid params:"),
        };
        // Default-deny for network transports: a caller with no authenticated
        // user is unauthenticated even if it forgot to set need_auth. Only
        // INTERNAL (in-process) callers are trusted by default.
        const need_auth = caller.need_auth or (!caller.trusted and caller.transport != .INTERNAL and caller.user == null);
        if (need_auth and entry.auth_required) return try jv.errorResponse(alloc, id, -32602, "Unauthorized");

        var scoped_caller = caller;
        if (!std.mem.startsWith(u8, method, "connection.")) scoped_caller.connection_id = null;
        var params = try requestParams(handler_alloc, src, entry.verb, scoped_caller, takesIdentity(method));
        error_text.clear();
        if (caller.screen) |screen| screen.run(screen.ctx, &params, handler_alloc) catch |err| {
            const reply = try handlerErrorReply(err, params, handler_alloc);
            logFault(caller.transport, method, err, reply, log_ctx);
            return try formatError(alloc, id, reply);
        };

        // As for REST, off_core methods skip the Core lock and the rest hold
        // it. Bare tests have no Core. Timing starts before the lock, so that
        // waiting for Core counts toward latency: an operator sees that wait
        // as a stalled request.
        const started_ns: u64 = if (self.io) |io| clock.monotonicNanos(io) else 0;
        if (entry.off_core and !entry.keeps_turn) turn.pass();
        defer if (self.io) |io| logSlowDispatch(caller.transport, method, started_ns, io, log_ctx);
        if (!entry.off_core) if (self.core) |core| core.lock(self.io.?);
        defer if (!entry.off_core) if (self.core) |core| core.unlock(self.io.?);
        if (entry.raw_handler) |raw_handler| {
            const reply = raw_handler(entry.ctx, params, handler_alloc) catch |err| {
                const err_reply = try handlerErrorReply(err, params, handler_alloc);
                logFault(caller.transport, method, err, err_reply, log_ctx);
                return try formatError(alloc, id, err_reply);
            };
            if (id == .null) return null;
            return switch (reply) {
                .raw_json => |raw| try jv.successResponseRaw(alloc, id, raw),
                .raw_wrapped => |wrapped| try jv.successResponseRaw(alloc, id, wrapped[10 .. wrapped.len - 1]),
                .raw_cached => |c| try jv.successResponseRaw(alloc, id, c.json),
                .value => |v| try jv.successResponse(alloc, id, v),
            };
        }
        const result = entry.handler(entry.ctx, params, handler_alloc) catch |err| {
            const reply = try handlerErrorReply(err, params, handler_alloc);
            logFault(caller.transport, method, err, reply, log_ctx);
            return try formatError(alloc, id, reply);
        };
        if (id == .null) return null;
        return try jv.successResponse(alloc, id, result);
    }
};

pub fn formatError(alloc: std.mem.Allocator, id: std.json.Value, reply: ErrorReply) error{OutOfMemory}![]u8 {
    if (reply.data) |data| return std.json.Stringify.valueAlloc(alloc, .{
        .jsonrpc = "2.0",
        .@"error" = .{ .code = reply.rpc_code, .message = reply.message, .data = data },
        .id = id,
    }, .{});
    return jv.errorResponse(alloc, id, reply.rpc_code, reply.message);
}

// =============================================================================
// Tests
// =============================================================================

// --- helpers for tests ---

/// A context that is not void. Tests pass only its address.
var _dummy_ctx: u8 = 0;

fn echoHandler(_: *anyopaque, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return params;
}

fn invalidParamsHandler(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return error.InvalidParams;
}

var notification_ran: bool = false;

fn sideEffectHandler(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    notification_ran = true;
    return std.json.Value{ .integer = 0 };
}

fn makeDispatcher(alloc: std.mem.Allocator) !Dispatcher {
    var d = Dispatcher.init(alloc);
    try d.register("echo", @ptrCast(&_dummy_ctx), echoHandler);
    try d.register("bang", @ptrCast(&_dummy_ctx), invalidParamsHandler);
    try d.register("notify_me", @ptrCast(&_dummy_ctx), sideEffectHandler);
    return d;
}

test "unknown method returns -32601 and echoes id" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const req =
        \\{"jsonrpc":"2.0","method":"nonexistent","id":1}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    const err_obj = obj.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32601), err_obj.get("code").?.integer);
    try std.testing.expectEqual(@as(i64, 1), obj.get("id").?.integer);
}

test "screening follows validation and applies to each batch request" {
    const ScreenCtx = struct {
        calls: usize = 0,
        fn screen(ctx: *anyopaque, params: *std.json.Value, _: std.mem.Allocator) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            _ = params.object.swapRemove("mqtt_timestamp");
            if (self.calls == 2) return error.DuplicateMqttRequest;
        }
    };
    const a = std.testing.allocator;
    var d = try makeDispatcher(a);
    defer d.deinit();
    var screen: ScreenCtx = .{};
    const root = try std.json.parseFromSlice(std.json.Value, a,
        \\[{"jsonrpc":"2.0","method":"missing","id":0},{"jsonrpc":"2.0","method":"echo","params":[],"id":1},{"jsonrpc":"2.0","method":"echo","params":{"mqtt_timestamp":1},"id":2},{"jsonrpc":"2.0","method":"echo","params":{"mqtt_timestamp":1},"id":3}]
    , .{});
    defer root.deinit();
    const bytes = try d.handleParsedRoot(.{ .screen = .{ .ctx = &screen, .run = ScreenCtx.screen } }, root.value, a);
    defer a.free(bytes);
    const result = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), screen.calls);
    try std.testing.expect(result.value.array.items[2].object.get("result").?.object.get("mqtt_timestamp") == null);
    try std.testing.expectEqual(@as(i64, -10000), result.value.array.items[3].object.get("error").?.object.get("code").?.integer);
}

test "upstream error uses only the server-owned request slot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forged = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"_method":{"status":418,"message":"forged"}}
    , .{});
    const params = try requestParams(a, forged.object, .GET, .{}, false);
    try std.testing.expectEqual(@as(i64, 500), (try errorReply(error.UpstreamRequestFailed, params, a)).rpc_code);
    try std.testing.expect(try setErrorReply(a, params, .conflict, "upstream conflict"));
    const reply = try errorReply(error.UpstreamRequestFailed, params, a);
    try std.testing.expectEqual(std.http.Status.conflict, reply.status);
    try std.testing.expectEqualStrings("upstream conflict", reply.message);
    try std.testing.expectEqual(@as(i64, 409), reply.rpc_code);
    try std.testing.expect(try setErrorReply(a, params, .ok, "invalid success"));
    try std.testing.expectEqual(@as(i64, 500), (try errorReply(error.UpstreamRequestFailed, params, a)).rpc_code);
    // Without a server-owned slot (a direct internal call) it returns false and does not panic.
    try std.testing.expect(!try setErrorReply(a, .null, .bad_request, "x"));
    try std.testing.expect(!try setErrorReply(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{}), .bad_request, "x"));
}

test "every transport replaces a forged upstream error with its verb" {
    const a = std.testing.allocator;
    var d = Dispatcher.init(a);
    defer d.deinit();
    const Handler = struct {
        fn fail(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return error.UpstreamRequestFailed;
        }
    };
    try d.register("fail", &_dummy_ctx, Handler.fail);
    try d.register("echo", &_dummy_ctx, echoHandler);
    const root = try std.json.parseFromSlice(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"fail","params":{"_method":{"status":418,"message":"forged"}},"id":1}
    , .{});
    defer root.deinit();
    for (std.enums.values(TransportType)) |transport| {
        // Authenticated network callers (INTERNAL is trusted by default).
        const caller: Caller = if (transport == .INTERNAL) .{ .transport = transport } else .{ .transport = transport, .user = "tester" };
        const bytes = try d.handleParsedRoot(caller, root.value, a);
        defer a.free(bytes);
        const result = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer result.deinit();
        try std.testing.expectEqual(@as(i64, 500), result.value.object.get("error").?.object.get("code").?.integer);
    }
}

test "fuzz upstream error carrier validates status and retains owned text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var message: [32]u8 = undefined;
            smith.bytesWithHash(&message, 0);
            const params = try requestParams(a, null, .POST, .{}, false);
            const status = smith.valueRangeAtMostWithHash(u16, 100, 999, 1);
            try std.testing.expect(try setErrorReply(a, params, @fromBackingInt(@intCast(status)), &message));
            const reply = try errorReply(error.UpstreamRequestFailed, params, a);
            if (status >= 400 and status <= 599) {
                try std.testing.expectEqual(status, @backingInt(reply.status));
                try std.testing.expectEqualSlices(u8, &message, reply.message);
                try std.testing.expect(reply.message.ptr != &message);
            } else try std.testing.expectEqual(std.http.Status.internal_server_error, reply.status);
        }
    }.run, .{});
}

test "handler borrowed strings are serialized while Core is held" {
    const Probe = struct {
        core: Core = .{},
        text: [4]u8 = "good".*,
        armed: bool = false,
        checks: usize = 0,
        fn handler(raw: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.armed = true;
            return .{ .string = &self.text };
        }
        fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.armed) {
                self.checks += 1;
                if (self.core.mutex.tryLock()) {
                    self.text = "bad!".*;
                    self.core.unlock(std.testing.io);
                }
            }
            return std.testing.allocator.rawAlloc(len, alignment, ret);
        }
        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
            return std.testing.allocator.rawResize(memory, alignment, len, ret);
        }
        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(memory, alignment, len, ret);
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
            std.testing.allocator.rawFree(memory, alignment, ret);
        }
    };
    var probe: Probe = .{};
    const alloc: std.mem.Allocator = .{ .ptr = &probe, .vtable = &.{ .alloc = Probe.alloc, .resize = Probe.resize, .remap = Probe.remap, .free = Probe.free } };
    var d = Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    d.setRuntime(&probe.core, std.testing.io);
    try d.register("borrow", &probe, Probe.handler);
    const response = try d.handle("{\"jsonrpc\":\"2.0\",\"method\":\"borrow\",\"id\":1}", alloc);
    defer alloc.free(response);
    try std.testing.expect(probe.checks > 0);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"result\":\"good\",\"id\":1}", response);
}

test "invalid JSON returns -32700" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const resp = try d.handle("not json {{{{", alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const err_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32700), err_obj.get("code").?.integer);
}

test "missing jsonrpc field returns -32600" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const req =
        \\{"method":"echo","id":2}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const err_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32600), err_obj.get("code").?.integer);
}

test "wrong jsonrpc version returns -32600" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const req =
        \\{"jsonrpc":"1.0","method":"echo","id":3}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const err_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32600), err_obj.get("code").?.integer);
}

test "echo method returns params as result" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const req =
        \\{"jsonrpc":"2.0","method":"echo","params":{"foo":"bar"},"id":4}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("result") != null);
    const result = obj.get("result").?.object;
    try std.testing.expectEqualStrings("bar", result.get("foo").?.string);
    try std.testing.expectEqual(@as(i64, 4), obj.get("id").?.integer);
}

test "handler raising invalid params returns Moonraker's ServerError code 400" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    const req =
        \\{"jsonrpc":"2.0","method":"bang","id":5}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const err_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, 400), err_obj.get("code").?.integer);
}

test "notification: handle returns empty slice, handler still ran" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();
    notification_ran = false;

    // No "id" field = notification
    const req =
        \\{"jsonrpc":"2.0","method":"notify_me"}
    ;
    const resp = try d.handle(req, alloc);
    defer alloc.free(resp);

    try std.testing.expectEqual(@as(usize, 0), resp.len);
    try std.testing.expect(notification_ran);
}

test "fuzz_jsonrpc: arbitrary bytes never crash, always valid JSON or empty" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();

    try std.testing.fuzz(&d, struct {
        fn run(dp: *Dispatcher, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const len = @as(usize, buf[0]) % buf.len;
            const input = buf[0..len];

            const resp = try dp.handle(input, std.testing.allocator);
            defer std.testing.allocator.free(resp);

            if (resp.len == 0) return; // notification or nothing to return

            // Response must be valid JSON
            const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, resp, .{}) catch {
                return error.FuzzResponseNotValidJson;
            };
            defer parsed.deinit();

            // A batch answers with an array of responses.
            const items: []const std.json.Value = switch (parsed.value) {
                .array => |a| a.items,
                else => &.{parsed.value},
            };
            for (items) |item| {
                const obj = item.object;
                const jsonrpc = obj.get("jsonrpc") orelse return error.FuzzMissingJsonrpc;
                if (!std.mem.eql(u8, jsonrpc.string, "2.0")) return error.FuzzBadJsonrpcVersion;
                if (obj.get("result") == null and obj.get("error") == null) {
                    return error.FuzzNoResultOrError;
                }
            }
        }
    }.run, .{});
}

fn expectErrorCode(d: *Dispatcher, caller: Caller, req: []const u8, code: i64, message: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, req, .{});
    const resp = try d.handleParsedRoot(caller, root, a);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, resp, .{});
    const err = parsed.object.get("error").?.object;
    try std.testing.expectEqual(code, err.get("code").?.integer);
    try std.testing.expectEqualStrings(message, err.get("message").?.string);
}

test "unauthenticated callers cannot run auth_required methods" {
    var d = try makeDispatcher(std.testing.allocator);
    defer d.deinit();
    try d.registerEntry("open", .{ .ctx = @ptrCast(&_dummy_ctx), .handler = echoHandler, .auth_required = false });
    const anon: Caller = .{ .transport = .WEBSOCKET, .need_auth = true };
    try expectErrorCode(&d, anon,
        \\{"jsonrpc":"2.0","method":"echo","id":1}
    , -32602, "Unauthorized");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"open","id":2}
    , .{});
    const ok = try d.handleParsedRoot(anon, root, a);
    try std.testing.expect(std.mem.find(u8, ok, "\"result\"") != null);
}

test "client-supplied identity keys are replaced by the caller's" {
    var d = Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    try d.register("access.echo", @ptrCast(&_dummy_ctx), echoHandler);
    try d.register("other.echo", @ptrCast(&_dummy_ctx), echoHandler);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caller: Caller = .{ .transport = .WEBSOCKET, .user = "bob", .remote_ip = "10.0.0.2" };

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"access.echo","params":{"_current_user":"alice","_remote_ip":"1.2.3.4","_method":"DELETE"},"id":1}
    , .{});
    const resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(caller, root, a), .{});
    const result = resp.object.get("result").?.object;
    try std.testing.expectEqualStrings("bob", result.get(current_user_key).?.string);
    try std.testing.expectEqualStrings("10.0.0.2", result.get(current_ip_key).?.string);
    try std.testing.expectEqualStrings("POST", result.get(method_key).?.string);

    // Outside access.* the keys are stripped and not injected.
    const other = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"other.echo","params":{"_current_user":"alice"},"id":2}
    , .{});
    const other_resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(caller, other, a), .{});
    try std.testing.expect(other_resp.object.get("result").?.object.get(current_user_key) == null);
}

test "network caller omitting need_auth is still denied auth_required methods" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();
    try d.registerEntry("open", .{ .ctx = @ptrCast(&_dummy_ctx), .handler = echoHandler, .auth_required = false });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]TransportType{ .HTTP, .WEBSOCKET, .MQTT }) |transport| {
        const caller: Caller = .{ .transport = transport };
        const denied = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"jsonrpc":"2.0","method":"echo","id":1}
        , .{});
        const denied_resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(caller, denied, a), .{});
        try std.testing.expectEqual(@as(i64, -32602), denied_resp.object.get("error").?.object.get("code").?.integer);
        const open = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"jsonrpc":"2.0","method":"open","id":2}
        , .{});
        const open_resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(caller, open, a), .{});
        try std.testing.expect(open_resp.object.contains("result"));
    }
    const internal: Caller = .{ .transport = .INTERNAL };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"echo","id":3}
    , .{});
    const resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(internal, root, a), .{});
    try std.testing.expect(resp.object.contains("result"));
}

test "MQTT caller without credentials is denied auth_required methods" {
    const alloc = std.testing.allocator;
    var d = try makeDispatcher(alloc);
    defer d.deinit();
    try d.registerEntry("open", .{ .ctx = @ptrCast(&_dummy_ctx), .handler = echoHandler, .auth_required = false });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const mqtt: Caller = .{ .transport = .MQTT, .need_auth = true };

    // A privileged or ordinary auth_required method is denied before the handler.
    const denied = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"echo","params":{"_current_user":"alice"},"id":1}
    , .{});
    const denied_resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(mqtt, denied, a), .{});
    const derr = denied_resp.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32602), derr.get("code").?.integer);
    try std.testing.expectEqualStrings("Unauthorized", derr.get("message").?.string);

    // An open method (auth_required=false) still runs, without injected identity.
    const open = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"open","params":{"_current_user":"alice"},"id":2}
    , .{});
    const open_resp = try std.json.parseFromSliceLeaky(std.json.Value, a, try d.handleParsedRoot(mqtt, open, a), .{});
    try std.testing.expect(open_resp.object.contains("result"));
    try std.testing.expect(open_resp.object.get("result").?.object.get(current_user_key) == null);
}

test "requests follow Moonraker's JsonRPC.process_object order" {
    var d = try makeDispatcher(std.testing.allocator);
    defer d.deinit();
    const ws_only = [_]TransportType{.WEBSOCKET};
    try d.registerEntry("ws.only", .{ .ctx = @ptrCast(&_dummy_ctx), .handler = echoHandler, .transports = &ws_only });
    const http: Caller = .{ .transport = .HTTP };
    try expectErrorCode(&d, http,
        \\{"jsonrpc":"2.0","method":"ws.only","id":1}
    , -32601, "Method not found for transport HTTP");
    try expectErrorCode(&d, http,
        \\{"jsonrpc":"2.0","method":"echo","params":[1],"id":1}
    , -32602, "Invalid params:");
    // Errors are sent for id-less requests too.
    try expectErrorCode(&d, http,
        \\{"jsonrpc":"2.0","method":"nope"}
    , -32601, "Method not found");

    const alloc = std.testing.allocator;
    // A response object (no method) gets no reply; "id": null success is silent.
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","result":1,"id":3}
        ,
        \\{"jsonrpc":"2.0","method":"echo","id":null}
    }) |req| {
        const resp = try d.handle(req, alloc);
        defer alloc.free(resp);
        try std.testing.expectEqual(@as(usize, 0), resp.len);
    }
    // An empty batch is invalid, like a non-object batch item, and gets a reply.
    {
        const resp = try d.handle("[]", alloc);
        defer alloc.free(resp);
        try std.testing.expectEqualStrings(
            \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}
        , resp);
    }
}

test "absent params still carry the request verb" {
    var d = Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    try d.registerEntry("x.get_y", .{ .ctx = @ptrCast(&_dummy_ctx), .handler = echoHandler, .verb = .GET });
    const resp = try d.handle(
        \\{"jsonrpc":"2.0","method":"x.get_y","id":1}
    , std.testing.allocator);
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","result":{"_method":"GET"},"id":1}
    , resp);
}

test "a batch answers with an array of the item responses" {
    var d = try makeDispatcher(std.testing.allocator);
    defer d.deinit();
    const resp = try d.handle(
        \\[{"jsonrpc":"2.0","method":"echo","params":{"a":1},"id":1},{"jsonrpc":"2.0","method":"notify_me"},{"jsonrpc":"2.0","method":"nope","id":2}]
    , std.testing.allocator);
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings(
        \\[{"jsonrpc":"2.0","result":{"a":1,"_method":"POST"},"id":1},{"jsonrpc":"2.0","error":{"code":-32601,"message":"Method not found"},"id":2}]
    , resp);
}

test "a request nested past max_value_depth is refused before serialization" {
    var d = try makeDispatcher(std.testing.allocator);
    defer d.deinit();
    const depth = 300;
    const req = "{\"jsonrpc\":\"2.0\",\"method\":\"echo\",\"id\":" ++ @as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']')) ++ "}";
    const resp = try d.handle(req, std.testing.allocator);
    defer std.testing.allocator.free(resp);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}
    , resp);
}

test "errorReply maps statuses to Moonraker JSON-RPC codes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nf = try errorReply(error.NotFound, .null, a);
    try std.testing.expectEqual(std.http.Status.not_found, nf.status);
    try std.testing.expectEqual(@as(i64, -32601), nf.rpc_code);
    try std.testing.expectEqual(@as(i64, -32602), (try errorReply(error.Unauthorized, .null, a)).rpc_code);
    try std.testing.expectEqual(@as(i64, 429), (try errorReply(error.TooManyAttempts, .null, a)).rpc_code);
    try std.testing.expectEqual(@as(i64, 429), (try errorReply(error.TooManyJobs, .null, a)).rpc_code);
    try std.testing.expectEqual(@as(i64, 400), (try errorReply(error.InvalidParams, .null, a)).rpc_code);
    const exists = try errorReply(error.FileExists, .null, a);
    try std.testing.expectEqual(std.http.Status.bad_request, exists.status);
    try std.testing.expectEqualStrings("File exists", exists.message);
    const not_empty = try errorReply(error.DirNotEmpty, .null, a);
    try std.testing.expectEqual(std.http.Status.bad_request, not_empty.status);
    try std.testing.expectEqualStrings("Directory not empty", not_empty.message);
    try std.testing.expectEqual(@as(i64, 503), (try errorReply(error.KlippyDisconnected, .null, a)).rpc_code);
    const lost = try errorReply(error.KlippyConnectionLost, .null, a);
    try std.testing.expectEqual(@as(i64, 503), lost.rpc_code);
    try std.testing.expectEqualStrings("Klippy Disconnected", lost.message);
    const mqtt_timeout = try errorReply(error.MqttTimeout, .null, a);
    try std.testing.expectEqual(@as(i64, 504), mqtt_timeout.rpc_code);
    try std.testing.expectEqualStrings("MQTT Subscribe Timed Out", mqtt_timeout.message);
    // Component errors that handlers can return keep their HTTP status and do
    // not become a generic 500 (timelapse space reserve, update
    // git/preflight, TD1 reboot, spoolman proxy timeout, MQTT subscribe
    // validation, invalid UTF-8 bodies). DiskUsageUnavailable is a 500 on
    // purpose: Moonraker's shutil raise gives one too.
    try std.testing.expectEqual(std.http.Status.insufficient_storage, (try errorReply(error.InsufficientSpace, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.internal_server_error, (try errorReply(error.DiskUsageUnavailable, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.conflict, (try errorReply(error.PreflightRejected, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.GitFailed, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.Td1RebootFailed, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.NotAnObject, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidServiceName, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.CommandFailed, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.ShellFailed, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.conflict, (try errorReply(error.GitDirectory, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.UnsafeArchivePath, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.ReleaseTooLarge, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.InvalidRelease, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.ReleaseAssetMissing, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.ReleaseVersionMismatch, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.UnsafePersistentFile, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.StreamTooLong, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.ConnectionResetByPeer, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.BrokenPipe, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.service_unavailable, (try errorReply(error.EntropyUnavailable, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.service_unavailable, (try errorReply(error.IoUnavailable, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.gateway_timeout, (try errorReply(error.Timeout, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.payload_too_large, (try errorReply(error.SnapshotTooLarge, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidStatusObjects, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidTopic, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidUtf8, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.AppriseNotAvailable, .null, a)).status);
    // Errors that a client causes in timelapse, database and sensor handlers
    // have the status of similar errors, not a generic 500: render-while-printing
    // and name collisions conflict (409), bad paths/values are 400, a canceled
    // upstream wait is 408, camera/ffmpeg are 502.
    try std.testing.expectEqual(std.http.Status.conflict, (try errorReply(error.PrinterNotIdle, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.conflict, (try errorReply(error.PathAlreadyExists, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.conflict, (try errorReply(error.UploadChanged, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidPath, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidSnapshot, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidValue, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidUuid, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.forbidden, (try errorReply(error.AccessDenied, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.request_timeout, (try errorReply(error.Canceled, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.CameraOffline, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.PreviewFailed, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_gateway, (try errorReply(error.InvalidTimeFormat, .null, a)).status);
    // Client mistakes that handlers can return must not become a 500.
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.TooManyArguments, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.InvalidTemplateResult, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.not_found, (try errorReply(error.WsOnlyMethod, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.service_unavailable, (try errorReply(error.NoCommandRunner, .null, a)).status);
    // Moonraker's plain ServerErrors.
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.UserExists, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.AgentDuplicate, .null, a)).status);
    try std.testing.expectEqual(std.http.Status.bad_request, (try errorReply(error.AgentMethodDuplicate, .null, a)).status);
    // The login throttle sends its window as Retry-After. The delay for the
    // job-queue 429 is not known, so it sends none.
    try std.testing.expectEqual(@as(?u64, 300), (try errorReply(error.TooManyAttempts, .null, a)).retry_after);
    try std.testing.expectEqual(@as(?u64, null), (try errorReply(error.TooManyJobs, .null, a)).retry_after);
    const no_conn = try errorReply(error.NoSubscriptionConnection, .null, a);
    try std.testing.expectEqual(@as(i64, 400), no_conn.rpc_code);
    try std.testing.expectEqualStrings("No connection associated with subscription request", no_conn.message);
    const unknown = try errorReply(error.SomethingElse, .null, a);
    try std.testing.expectEqual(@as(i64, 500), unknown.rpc_code);
    // A missing namespace param does not crash the message builder.
    try std.testing.expectEqualStrings("Namespace  not found", (try errorReply(error.UnknownDbNamespace, .null, a)).message);

    const kept = try errorReply(error.SourceNotRemoved, .null, a);
    try std.testing.expectEqual(std.http.Status.internal_server_error, kept.status);
    try std.testing.expectEqualStrings("The copy is complete, but the source could not be removed", kept.message);

    // Moonraker's ServerError texts for service, log, power and WLED requests.
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"service":"sshd","application":"x","device":"psu","action":"on"}
    , .{});
    const cases = [_]struct { err: anyerror, message: []const u8 }{
        .{ .err = error.ServiceNotAllowed, .message = "Service 'sshd' not allowed" },
        .{ .err = error.ServiceNotInstalled, .message = "Service 'sshd' not installed" },
        .{ .err = error.UnknownApplication, .message = "Unknown application x" },
        .{ .err = error.PrinterLocked, .message = "Unable to change power for psu while printing" },
        .{ .err = error.DeviceRequestFailed, .message = "Error Setting Device Status: psu to on" },
        .{ .err = error.NoPackageProvider, .message = "Cannot upgrade packages, no provider set" },
    };
    for (cases) |c| {
        const reply = try errorReply(c.err, params, a);
        try std.testing.expectEqual(@as(i64, 400), reply.rpc_code);
        try std.testing.expectEqualStrings(c.message, reply.message);
    }
    var strip: std.json.ObjectMap = .empty;
    try strip.put(a, "strip", .{ .string = "lights" });
    try std.testing.expectEqualStrings("WLED: Error", (try errorReply(error.DeviceRequestFailed, .{ .object = strip }, a)).message);

    // Packaged G-code upload failures are client errors in the uploaded
    // archive / plateindex field, never a generic 500.
    const archive_cases = [_]struct { err: anyerror, status: std.http.Status, message: []const u8 }{
        .{ .err = error.InvalidPlateIndex, .status = .bad_request, .message = "Invalid plateindex" },
        .{ .err = error.PlateNotFound, .status = .bad_request, .message = "Plate not found in archive" },
        .{ .err = error.MultiplePlates, .status = .bad_request, .message = "Multiple plates in archive; specify plateindex" },
        .{ .err = error.DuplicatePlate, .status = .bad_request, .message = "Duplicate plate in archive" },
        .{ .err = error.UnsafeArchiveType, .status = .bad_request, .message = "Unsafe archive entry type" },
        .{ .err = error.InvalidMd5, .status = .bad_request, .message = "Invalid MD5 in archive" },
        .{ .err = error.Md5Mismatch, .status = .bad_request, .message = "MD5 mismatch in archive" },
        .{ .err = error.ZipChecksumMismatch, .status = .bad_request, .message = "Archive checksum mismatch" },
        .{ .err = error.ArchiveTooLarge, .status = .payload_too_large, .message = "Archive too large" },
    };
    for (archive_cases) |c| {
        const reply = try errorReply(c.err, .null, a);
        try std.testing.expectEqual(c.status, reply.status);
        try std.testing.expectEqual(@as(i64, @intCast(@backingInt(c.status))), reply.rpc_code);
        try std.testing.expectEqualStrings(c.message, reply.message);
    }
}

test "a handler's text replaces the general one, for its own error only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Handler = struct {
        fn run(_: *anyopaque, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            const which = params.object.get("which").?.string;
            if (std.mem.eql(u8, which, "text")) return error_text.fail(error.NotFound, "Webcam {s} not found", .{"front"});
            if (std.mem.eql(u8, which, "status")) return error_text.failWith(error.NotFound, .bad_request, "No valid device named {s}", .{"psu"});
            // Handled inside the handler, so its text must not reach the reply.
            std.debug.assert(error_text.fail(error.InvalidParams, "inner", .{}) == error.InvalidParams);
            if (std.mem.eql(u8, which, "handled")) return .null;
            return error.NotFound;
        }
    };
    var d = Dispatcher.init(a);
    try d.register("fails", @ptrCast(&_dummy_ctx), Handler.run);
    for ([_]struct { []const u8, i64, []const u8 }{
        .{ "text", -32601, "Webcam front not found" },
        .{ "status", 400, "No valid device named psu" },
        .{ "handled", 0, "" },
        .{ "other", -32601, "Not Found" },
    }) |case| {
        const body = (try d.handle(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"fails\",\"params\":{{\"which\":\"{s}\"}}}}", .{case[0]}), a));
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
        const err = (reply.object.get("error") orelse {
            try std.testing.expectEqual(0, case[1]);
            continue;
        }).object;
        try std.testing.expectEqual(case[1], err.get("code").?.integer);
        try std.testing.expectEqualStrings(case[2], err.get("message").?.string);
    }
    // The text of the handled error does not reach the next request.
    const bang = try d.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"gone\"}", a);
    try std.testing.expect(std.mem.find(u8, bang, "inner") == null);
}

test "fuzz handlerErrorReply: the JSON-RPC code follows the status" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var buf: [64]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            error_text.clear();
            const statuses = [_]std.http.Status{ .bad_request, .unauthorized, .forbidden, .not_found, .conflict };
            const status = statuses[smith.valueRangeAtMost(u8, 0, statuses.len - 1)];
            const err = error_text.failWith(error.NotFound, status, "{s}", .{text});
            const reply = try handlerErrorReply(err, .null, arena.allocator());
            try std.testing.expectEqual(status, reply.status);
            try std.testing.expectEqual(rpcCode(status), reply.rpc_code);
            try std.testing.expect(std.mem.startsWith(u8, text, reply.message));
        }
    }.run, .{});
}

test "fuzz requestParams never keeps a client-supplied transport key" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const keys = [_][]const u8{ method_key, current_user_key, current_ip_key, connection_key, idempotency_key_key, "x", "" };
            var src: std.json.ObjectMap = .empty;
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 8, 0)) |i| {
                const k = keys[smith.valueRangeAtMostWithHash(u8, 0, keys.len - 1, @intCast(i + 1))];
                try src.put(a, k, .{ .string = "client" });
            }
            const identity = smith.valueRangeAtMostWithHash(u8, 0, 1, 99) == 1;
            const kinds = std.enums.values(TransportType);
            const kind = kinds[smith.valueRangeAtMostWithHash(u8, 0, kinds.len - 1, 98)];
            const params = try requestParams(a, src, .GET, .{ .user = "u", .transport = kind, .connection_id = 7, .idempotency_key = "hdr-key" }, identity);
            const o = params.object;
            try std.testing.expectEqualStrings("GET", o.get(method_key).?.string);
            if (o.get(current_user_key)) |u| try std.testing.expectEqualStrings("u", u.string);
            try std.testing.expect(o.get(current_ip_key) == null);
            if (kind == .WEBSOCKET) {
                try std.testing.expectEqual(@as(i64, 7), o.get(connection_key).?.integer);
            } else try std.testing.expect(o.get(connection_key) == null);
            try std.testing.expectEqual(identity, o.get(current_user_key) != null);
            try std.testing.expectEqualStrings("hdr-key", o.get(idempotency_key_key).?.string);
        }
    }.run, .{});
}

test "successResponse and errorResponse write the Moonraker envelopes" {
    const alloc = std.testing.allocator;
    const ok = try jv.successResponse(alloc, .{ .integer = 1 }, .{ .string = "ok" });
    defer alloc.free(ok);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","result":"ok","id":1}
    , ok);
    const err = try jv.errorResponse(alloc, .null, -32601, "Method not found");
    defer alloc.free(err);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","error":{"code":-32601,"message":"Method not found"},"id":null}
    , err);
}

test "fuzz successResponse and errorResponse always produce parseable JSON" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u8, 0, buf.len, 0);
            smith.bytesWithHash(buf[0..n], 1);
            // Printable ASCII plus quotes and backslashes that need escaping.
            for (buf[0..n]) |*b| b.* = 0x20 + b.* % 0x5f;
            const alloc = std.testing.allocator;
            const ok = try jv.successResponse(alloc, .{ .string = buf[0..n] }, .{ .string = buf[0..n] });
            defer alloc.free(ok);
            const err = try jv.errorResponse(alloc, .{ .integer = n }, -1, buf[0..n]);
            defer alloc.free(err);
            for ([_][]const u8{ ok, err }) |bytes| {
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
                parsed.deinit();
            }
        }
    }.run, .{});
}
