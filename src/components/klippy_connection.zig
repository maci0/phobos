//! Klippy Unix-socket bridge.
//!
//! Connects to Klippy's Unix socket (default `/tmp/klippy_uds`), performs the
//! identify/subscribe handshake, then runs one persistent reader that drains
//! the socket, dispatches Klippy's pushes under `Core` and routes responses to
//! per-id waiters. Each `/klippysocket` client gets its own Unix connection
//! (`serveBridge`), as Moonraker's `BridgeSocket` does.
//!
//! Wire protocol: JSON-RPC 2.0 messages delimited by `\x03` (ASCII ETX).
//! Klippy's `register_remote_method` stores `response_template` (the method
//! name) plus `remote_method`. `call_remote_method` then sends that template
//! merged with `params` and no id. Status and gcode pushes are the same shape.
//!
//! References:
//!   vendor/moonraker/moonraker/components/klippy_connection.py
//!   vendor/moonraker/moonraker/components/websockets.py (BridgeSocket)
//!   https://www.klipper3d.org/API_Server.html

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const sleep = @import("../util/sleep.zig");
const net = std.Io.net;
const framing = @import("klippy_frame.zig");
const jv = @import("../json/value.zig");
const raw_scan = @import("../json/raw_scan.zig");
const jsonrpc = @import("../jsonrpc.zig");
const notify = @import("../server/notify.zig");
const methods = @import("../server/methods.zig");
const server_core = @import("../server/core.zig");
const turn = @import("../server/turn.zig");
const clock = @import("../util/clock.zig");
const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
const DeadlineWriter = @import("../util/deadline_writer.zig").DeadlineWriter;
const MessageBuffer = @import("../util/ws_message.zig").MessageBuffer;
const connections = @import("../server/connections.zig");
const json_parse = @import("../json/parse.zig");
const unicode_case = @import("../util/unicode_case.zig");
const error_text = @import("../util/error_text.zig");
const util_alloc = @import("../util/alloc.zig");
const read_buffer_size = 16 * 1024;

/// Who sent an `objects/subscribe`. Klippy reports what changed since its last
/// push only in that response, so the reader also publishes it to everyone else.
const Subscriber = struct {
    /// The client that receives the response itself, or null for phobos.
    connection_id: ?u64 = null,
    /// The subscription. `call` copies only this part of the response, which
    /// covers every client. Phobos reads its own values from the published status.
    objects: std.json.ObjectMap = .empty,
};

/// One in-flight request awaiting its response. The persistent reader routes
/// a matching response frame here and posts the semaphore.
pub const Waiter = struct {
    subscriber: ?Subscriber = null,
    sem: std.Io.Semaphore = .{},
    /// gpa-owned decoded frame, set by the reader before posting.
    response: ?std.json.Parsed(std.json.Value) = null,
    /// gpa-owned raw JSON frame bytes, transferred from `readerLoop` when
    /// `want_raw` is set and the frame is a non-error reply.
    raw: ?[]u8 = null,
    /// Caller prefers raw JSON bytes over a cloned `std.json.Value` tree.
    want_raw: bool = false,
    /// Byte range of top-level `"result"` in `raw` and Python-falsy flag,
    /// populated by `scanRawReply` so `callInner` skips a second scan.
    raw_result_start: usize = 0,
    raw_result_len: usize = 0,
    raw_is_falsy: bool = false,
    /// Byte span of `status.configfile` within `status` (populated by
    /// `buildFilteredPublishJson`) so `filterRawSubscribeResult` skips it in O(1).
    raw_cf_start: usize = 0,
    raw_cf_end: usize = 0,
    /// Set when the connection drops while waiting.
    failed: bool = false,
    /// Set by the reader under `pending_mutex` after removing this waiter from
    /// `pending` and populating its reply fields, so `callInner`'s defer can
    /// skip a second `pending_mutex` lock/unlock + remove on normal replies.
    removed: std.atomic.Value(bool) = .init(false),
};

pub const RawResult = union(enum) {
    value: []const u8,
    falsy,
    err,
    none,
};

fn isJsonWhitespace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n';
}

/// True when a validated raw JSON value slice is falsy under Python truthiness.
fn isRawFalsy(slice: []const u8) bool {
    if (slice.len == 0) return true;
    if (std.mem.eql(u8, slice, "null") or std.mem.eql(u8, slice, "false") or std.mem.eql(u8, slice, "\"\"")) return true;
    if (slice.len >= 2 and ((slice[0] == '[' and slice[slice.len - 1] == ']') or (slice[0] == '{' and slice[slice.len - 1] == '}'))) {
        for (slice[1 .. slice.len - 1]) |b| {
            if (!isJsonWhitespace(b)) return false;
        }
        return true;
    }
    var i: usize = 0;
    if (slice[i] == '-') {
        i += 1;
        if (i >= slice.len) return false;
    }
    if (slice[i] != '0') return false;
    i += 1;
    if (i == slice.len) return true;
    if (slice[i] == '.') {
        i += 1;
        if (i >= slice.len) return false;
        while (i < slice.len and slice[i] == '0') i += 1;
        if (i == slice.len) return true;
    }
    if (slice[i] == 'e' or slice[i] == 'E') {
        i += 1;
        if (i < slice.len and (slice[i] == '+' or slice[i] == '-')) i += 1;
        if (i >= slice.len) return false;
        while (i < slice.len) : (i += 1) {
            if (slice[i] < '0' or slice[i] > '9') return false;
        }
        return true;
    }
    return false;
}

/// Extract the raw byte slice of the top-level `"result"` field from a
/// validated JSON-RPC response frame without allocating on the heap.
/// Returns `.err` if an `"error"` key exists or `"result"` is absent,
/// `.falsy` for Python-falsy results, or `.none` on any scanner fallback case.
pub fn extractRawResult(payload: []const u8) RawResult {
    var iter = raw_scan.ObjectIter.init(payload, jv.max_value_depth - 1) catch return .none;
    var saw_result = false;
    var result_slice: []const u8 = "";

    while (iter.next() catch return .none) |entry| {
        if (entry.key_has_escape) return .none;
        if (std.mem.eql(u8, entry.key, "error")) return .err;
        if (std.mem.eql(u8, entry.key, "result")) {
            result_slice = payload[entry.val_start..entry.val_end];
            saw_result = true;
        }
    }
    if (iter.has_non_ascii and !std.unicode.utf8ValidateSlice(payload)) return .none;
    if (!saw_result) return .err;
    if (isRawFalsy(result_slice)) return .falsy;
    return .{ .value = result_slice };
}

const RawReplyScan = union(enum) {
    match: struct {
        id: u64,
        result_start: usize,
        result_len: usize,
        falsy: bool,
    },
    fallback,
};

/// Zero-alloc scanner for trusted Klippy `want_raw` replies. Checks JSON
/// syntax, strict UTF-8, depth <= `jv.max_value_depth`, trailing EOF,
/// unescaped top-level keys, no duplicate top-level `"id"`/`"result"`, and no
/// `"method"`/`"error"`. Cannot reject duplicate keys nested inside `"result"`;
/// returns `.fallback` on any mismatch/escape/error for `json_parse.parse`.
fn scanRawReply(payload: []const u8) RawReplyScan {
    var iter = raw_scan.ObjectIter.init(payload, jv.max_value_depth - 1) catch return .fallback;

    var saw_id = false;
    var saw_result = false;
    var id_num: u64 = 0;
    var result_start: usize = 0;
    var result_len: usize = 0;

    while (iter.next() catch return .fallback) |entry| {
        if (entry.key_has_escape) return .fallback;
        if (std.mem.eql(u8, entry.key, "method") or std.mem.eql(u8, entry.key, "error")) return .fallback;
        if (std.mem.eql(u8, entry.key, "id")) {
            if (saw_id) return .fallback;
            const rv = payload[entry.val_start..entry.val_end];
            if (rv.len < 3 or rv[0] != '"' or rv[rv.len - 1] != '"') return .fallback;
            id_num = std.fmt.parseInt(u64, rv[1 .. rv.len - 1], 10) catch return .fallback;
            saw_id = true;
            continue;
        }
        if (std.mem.eql(u8, entry.key, "result")) {
            if (saw_result) return .fallback;
            result_start = entry.val_start;
            result_len = entry.val_end - entry.val_start;
            saw_result = true;
        }
    }

    if (iter.has_non_ascii and !std.unicode.utf8ValidateSlice(payload)) return .fallback;
    if (!saw_id or !saw_result) return .fallback;

    const slice = payload[result_start..][0..result_len];
    return .{ .match = .{
        .id = id_num,
        .result_start = result_start,
        .result_len = result_len,
        .falsy = isRawFalsy(slice),
    } };
}

fn isEmptyRawObject(raw: []const u8) bool {
    if (raw.len < 2 or raw[0] != '{' or raw[raw.len - 1] != '}') return false;
    for (raw[1 .. raw.len - 1]) |b| {
        if (!isJsonWhitespace(b)) return false;
    }
    return true;
}

const FilteredPublish = struct {
    json: []u8,
    cf_start: usize = 0,
    cf_end: usize = 0,
};

/// Strip `configfile.{config,settings}` and empty `{}` status objects from a
/// validated `objects/subscribe` `result` JSON slice so `prepareStatus` +
/// `publishSubscribeResult` only parse the small dynamic status fields.
/// Returns null on escaped/unexpected keys so callers fall back to full parse.
fn buildFilteredPublishJson(alloc: std.mem.Allocator, result_slice: []const u8) error{OutOfMemory}!?FilteredPublish {
    var top = raw_scan.ObjectIter.init(result_slice, jv.max_value_depth) catch return null;
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 2048);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeByte('{') catch return error.OutOfMemory;
    var first_top = true;
    var saw_status = false;
    var cf_start: usize = 0;
    var cf_end: usize = 0;

    while (top.next() catch return null) |entry| {
        if (entry.key_has_escape) return null;
        const entry_raw = result_slice[entry.val_start..entry.val_end];
        if (!first_top) w.writeByte(',') catch return error.OutOfMemory;
        first_top = false;
        if (!std.mem.eql(u8, entry.key, "status")) {
            w.writeByte('"') catch return error.OutOfMemory;
            w.writeAll(entry.key) catch return error.OutOfMemory;
            w.writeAll("\":") catch return error.OutOfMemory;
            w.writeAll(entry_raw) catch return error.OutOfMemory;
            continue;
        }
        if (saw_status) return null;
        saw_status = true;
        if (entry_raw.len < 2 or entry_raw[0] != '{') {
            w.writeAll("\"status\":") catch return error.OutOfMemory;
            w.writeAll(entry_raw) catch return error.OutOfMemory;
            continue;
        }
        w.writeAll("\"status\":{") catch return error.OutOfMemory;
        var st = raw_scan.ObjectIter.init(entry_raw, jv.max_value_depth) catch return null;
        var first_obj = true;
        while (st.next() catch return null) |obj| {
            if (obj.key_has_escape) return null;
            const obj_raw = entry_raw[obj.val_start..obj.val_end];
            if (obj_raw.len >= 2 and obj_raw[0] == '{') {
                if (isEmptyRawObject(obj_raw)) continue;
                if (std.mem.eql(u8, obj.key, "configfile")) {
                    cf_start = obj.val_start;
                    cf_end = obj.val_end;
                    var cf = raw_scan.ObjectIter.init(obj_raw, jv.max_value_depth) catch return null;
                    var wrote_cf_header = false;
                    while (cf.next() catch return null) |field| {
                        if (field.key_has_escape) return null;
                        if (std.mem.eql(u8, field.key, "config") or std.mem.eql(u8, field.key, "settings")) continue;
                        const field_raw = obj_raw[field.val_start..field.val_end];
                        if (!wrote_cf_header) {
                            if (!first_obj) w.writeByte(',') catch return error.OutOfMemory;
                            first_obj = false;
                            w.writeAll("\"configfile\":{") catch return error.OutOfMemory;
                            wrote_cf_header = true;
                        } else {
                            w.writeByte(',') catch return error.OutOfMemory;
                        }
                        w.writeByte('"') catch return error.OutOfMemory;
                        w.writeAll(field.key) catch return error.OutOfMemory;
                        w.writeAll("\":") catch return error.OutOfMemory;
                        w.writeAll(field_raw) catch return error.OutOfMemory;
                    }
                    if (wrote_cf_header) w.writeByte('}') catch return error.OutOfMemory;
                    continue;
                }
            }
            if (!first_obj) w.writeByte(',') catch return error.OutOfMemory;
            first_obj = false;
            w.writeByte('"') catch return error.OutOfMemory;
            w.writeAll(obj.key) catch return error.OutOfMemory;
            w.writeAll("\":") catch return error.OutOfMemory;
            w.writeAll(obj_raw) catch return error.OutOfMemory;
        }
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeByte('}') catch return error.OutOfMemory;
    return .{ .json = try aw.toOwnedSlice(), .cf_start = cf_start, .cf_end = cf_end };
}

/// Filter a validated `objects/subscribe` `result` JSON slice directly into
/// `alloc` using `raw_scan.ObjectIter` (`@memcpy`ing full subscribed objects
/// verbatim with zero DOM parse/stringify). Returns null on escaped/unexpected
/// keys so callers fall back to DOM filtering.
fn filterRawSubscribeResult(
    alloc: std.mem.Allocator,
    result_slice: []const u8,
    subs: std.json.ObjectMap,
    wrap_raw_http: bool,
    cf_start: usize,
    cf_end: usize,
) error{OutOfMemory}!?[]u8 {
    var top = raw_scan.ObjectIter.init(result_slice, jv.max_value_depth) catch return null;
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, @min(result_slice.len + 16, 512 * 1024));
    defer aw.deinit();
    const w = &aw.writer;
    if (wrap_raw_http) w.writeAll("{\"result\":") catch return error.OutOfMemory;
    w.writeByte('{') catch return error.OutOfMemory;
    var first_top = true;
    var saw_status = false;

    var field_map: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer field_map.deinit(alloc);

    while (top.next() catch return null) |entry| {
        if (entry.key_has_escape) return null;
        const entry_raw = result_slice[entry.val_start..entry.val_end];
        if (!first_top) w.writeByte(',') catch return error.OutOfMemory;
        first_top = false;
        if (!std.mem.eql(u8, entry.key, "status")) {
            w.writeByte('"') catch return error.OutOfMemory;
            w.writeAll(entry.key) catch return error.OutOfMemory;
            w.writeAll("\":") catch return error.OutOfMemory;
            w.writeAll(entry_raw) catch return error.OutOfMemory;
            continue;
        }
        if (saw_status) return null;
        saw_status = true;
        w.writeAll("\"status\":{") catch return error.OutOfMemory;
        if (entry_raw.len >= 2 and entry_raw[0] == '{') {
            var st = raw_scan.ObjectIter.init(entry_raw, jv.max_value_depth) catch return null;
            var first_obj = true;
            while (st.nextWithSkip(cf_start, cf_end) catch return null) |obj| {
                if (obj.key_has_escape) return null;
                const obj_raw = entry_raw[obj.val_start..obj.val_end];
                const fields = subs.get(obj.key) orelse continue;
                if (fields == .null) {
                    if (!first_obj) w.writeByte(',') catch return error.OutOfMemory;
                    first_obj = false;
                    w.writeByte('"') catch return error.OutOfMemory;
                    w.writeAll(obj.key) catch return error.OutOfMemory;
                    w.writeAll("\":") catch return error.OutOfMemory;
                    w.writeAll(obj_raw) catch return error.OutOfMemory;
                } else if (fields == .array and obj_raw.len >= 2 and obj_raw[0] == '{') {
                    if (!first_obj) w.writeByte(',') catch return error.OutOfMemory;
                    first_obj = false;
                    w.writeByte('"') catch return error.OutOfMemory;
                    w.writeAll(obj.key) catch return error.OutOfMemory;
                    w.writeAll("\":{") catch return error.OutOfMemory;
                    if (fields.array.items.len > 0) {
                        field_map.clearRetainingCapacity();
                        var obj_it = raw_scan.ObjectIter.init(obj_raw, jv.max_value_depth) catch return null;
                        while (obj_it.next() catch return null) |f| {
                            if (f.key_has_escape) return null;
                            try field_map.put(alloc, f.key, obj_raw[f.val_start..f.val_end]);
                        }
                        var first_f = true;
                        for (fields.array.items, 0..) |req_field, idx| {
                            if (req_field != .string) continue;
                            var dup = false;
                            for (fields.array.items[0..idx]) |prev| {
                                if (prev == .string and std.mem.eql(u8, prev.string, req_field.string)) {
                                    dup = true;
                                    break;
                                }
                            }
                            if (dup) continue;
                            if (field_map.get(req_field.string)) |raw_val| {
                                if (!first_f) w.writeByte(',') catch return error.OutOfMemory;
                                first_f = false;
                                jv.writeJsonString(w, req_field.string) catch return error.OutOfMemory;
                                w.writeByte(':') catch return error.OutOfMemory;
                                w.writeAll(raw_val) catch return error.OutOfMemory;
                            }
                        }
                    }
                    w.writeByte('}') catch return error.OutOfMemory;
                }
            }
        }
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeByte('}') catch return error.OutOfMemory;
    if (wrap_raw_http) w.writeByte('}') catch return error.OutOfMemory;
    return try aw.toOwnedSlice();
}

/// Moonraker's message for a Klippy error result (`_process_command`): the
/// string `error`, or `error.message`, else "Malformed Klippy Response".
pub fn klippyErrorMessage(response: std.json.Value) []const u8 {
    const err = if (response == .object) response.object.get("error") orelse .null else .null;
    const raw: []const u8 = switch (err) {
        .object => if (err.object.get("message")) |message| switch (message) {
            .string => |text| text,
            else => "",
        } else "",
        .string => |text| text,
        else => "",
    };
    return if (raw.len == 0) "Malformed Klippy Response" else raw;
}

/// Feed a status value to `hasher`. Its type and length come first, so
/// different nested values cannot produce the same input.
fn hashValue(hasher: *std.hash.Wyhash, value: std.json.Value) void {
    hasher.update(std.mem.asBytes(&std.meta.activeTag(value)));
    switch (value) {
        .null => {},
        .bool => |v| hasher.update(std.mem.asBytes(&v)),
        .integer => |v| hasher.update(std.mem.asBytes(&v)),
        .float => |v| hasher.update(std.mem.asBytes(&v)),
        .number_string, .string => |v| hashText(hasher, v),
        .array => |v| {
            hasher.update(std.mem.asBytes(&v.items.len));
            for (v.items) |item| hashValue(hasher, item);
        },
        .object => |v| {
            hasher.update(std.mem.asBytes(&v.count()));
            for (v.keys(), v.values()) |key, item| {
                hashText(hasher, key);
                hashValue(hasher, item);
            }
        },
    }
}

fn hashText(hasher: *std.hash.Wyhash, text: []const u8) void {
    hasher.update(std.mem.asBytes(&text.len));
    hasher.update(text);
}

/// Python truthiness. Moonraker answers a falsy Klippy result with "ok".
fn isFalsy(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .bool => |v| !v,
        .integer => |v| v == 0,
        .float => |v| v == 0,
        .number_string, .string => |v| v.len == 0,
        .array => |v| v.items.len == 0,
        .object => |v| v.count() == 0,
    };
}

// --- Klippy connection state ---

/// Moonraker's `KlippyState`, reported as `server.info` `klippy_state`.
pub const State = enum {
    disconnected,
    startup,
    ready,
    @"error",
    shutdown,
};

/// Comptime map of `State` tags (`info`/`webhooks.state`), including internal
/// `disconnected` (socket loss, never on wire), staying closed under `State`.
const klippy_state_map = blk: {
    const tags = std.meta.tags(State);
    var kvs: [tags.len]struct { []const u8, State } = undefined;
    for (tags, 0..) |tag, i| kvs[i] = .{ @tagName(tag), tag };
    break :blk std.StaticStringMap(State).initComptime(kvs);
};

/// Request params sent during the handshake.
const identify_params = "{\"client_info\":{\"program\":\"phobos\",\"version\":\"1.0.0\"}}";
const heaters_query_params = "{\"objects\":{\"heaters\":null}}";
const gcode_subscribe_params = "{\"response_template\":{\"method\":\"process_gcode_response\"}}";
/// Objects phobos always subscribes for its own state tracking.
const base_sub_objects = [_][]const u8{ "webhooks", "toolhead", "print_stats" };
/// Bounds on the client-extended subscription set.
const max_sub_objects = connections.max_subscription_objects;
/// Status values whose digest is kept: 16 bytes each. A large printer has about 1500.
const max_status_digests = 4096;
const max_sub_object_name_len = connections.max_subscription_name_len;
/// Delay between `info` polls while Klippy reports `startup`.
const startup_poll_delay: std.Io.Duration = .fromMilliseconds(250);
const reconnect_max_delay_s: i64 = 10;
const write_timeout: std.Io.Duration = .fromSeconds(5);
/// Requests phobos makes for itself, and subscriptions as in Moonraker.
const internal_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };
/// Frames read while waiting for one handshake response.
const handshake_max_frames = 40;
/// Bound on in-flight Klippy request waiters. Each entry lives until its
/// call times out; without a bound a stalled Klippy + hot callers grow it.
pub const max_pending_requests: usize = 256;
/// Waiters above `max_pending_requests` that only emergency stops may use.
const reserved_stop_requests = 16;
/// Klippy's method for an emergency stop.
pub const emergency_stop = "emergency_stop";
/// Cap on registered agent remote methods (matches extensions registry cap);
/// freed via `removeAgentMethod` or `addAgentMethod` errdefer.
pub const max_agent_methods: usize = 256;
/// Round-trips at/above this duration log one warn line (see `noteKlippyLatency`).
pub const slow_klippy_ms: u64 = 1_000;
/// WebSocket close sent to `/klippysocket` clients (BridgeSocket.close_socket).
const bridge_close_code = 1001;
const bridge_close_reason = "Klippy Disconnected";

/// Klippy state from an `info` result; null when `state` is absent or unknown.
pub fn parseKlippyState(result: std.json.Value) ?State {
    if (result != .object) return null;
    const s = result.object.get("state") orelse return null;
    if (s != .string) return null;
    return klippy_state_map.get(s.string);
}

/// Required objects an `objects/list` result lacks; null without a list.
fn missingRequirements(result: std.json.Value) ?std.EnumSet(methods.KlippyRequirement) {
    if (result != .object) return null;
    const objects = result.object.get("objects") orelse return null;
    if (objects != .array) return null;
    var missing: std.EnumSet(methods.KlippyRequirement) = .full;
    for (objects.array.items) |object| {
        if (object != .string) continue;
        missing.remove(std.meta.stringToEnum(methods.KlippyRequirement, object.string) orelse continue);
    }
    return missing;
}

/// A JSON-RPC request frame with the string id waiters are keyed by.
/// `method` is a phobos constant; `params_json` is serialized JSON, "" for `{}`.
fn formatRequest(alloc: std.mem.Allocator, method: []const u8, id: u64, params_json: []const u8) ![]u8 {
    return alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"id\":\"{d}\",\"params\":{s}}}", .{
        method,
        id,
        if (params_json.len == 0) "{}" else params_json,
    });
}

/// Format a JSON-RPC request frame into `buf`, returning null if it does not fit.
fn formatRequestInto(buf: []u8, method: []const u8, id: u64, params_json: []const u8) ?[]u8 {
    return std.mem.print(buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"id\":\"{d}\",\"params\":{s}}}", .{
        method,
        id,
        if (params_json.len == 0) "{}" else params_json,
    }) catch null;
}

/// Copy `heaters.<field>` strings out of an `objects/query` result.
/// `available_monitors: null` and a missing heaters object yield nothing.
fn collectHeaterNames(result: std.json.Value, field: []const u8, alloc: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
    if (result != .object) return;
    const status = result.object.get("status") orelse return;
    if (status != .object) return;
    const heaters = status.object.get("heaters") orelse return;
    if (heaters != .object) return;
    const arr_v = heaters.object.get(field) orelse return;
    if (arr_v != .array) return;
    for (arr_v.array.items) |item| {
        if (item != .string) continue;
        const name = item.string;
        if (name.len == 0 or name.len > max_sub_object_name_len) continue;
        if (out.items.len >= max_sub_objects) break;
        var seen = false;
        for (out.items) |n| if (std.mem.eql(u8, n, name)) {
            seen = true;
            break;
        };
        if (seen) continue;
        try out.append(alloc, name);
    }
}

/// Handshake-only match of phobos's own string id in a raw frame.
fn frameIdMatches(alloc: std.mem.Allocator, payload: []const u8, id: u64) bool {
    const parsed = std.json.parseFromSlice(FrameRoute, alloc, payload, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    const value = parsed.value.id;
    if (value != .string) return false;
    return (std.fmt.parseInt(u64, value.string, 10) catch return false) == id;
}

// The handshake matches IDs without retaining a decoded result.
const FrameRoute = struct {
    id: std.json.Value = .null,
};

/// Serialize client `params` to JSON in `alloc` ("" for null), rejecting
/// values nested deeper than std.json.Stringify's fixed 256-level stack.
fn serializeParams(alloc: std.mem.Allocator, params: std.json.Value) ![]const u8 {
    if (params == .null) return "";
    if (jv.exceedsDepth(params, jv.max_value_depth)) return error.InvalidParams;
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 128);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.write(jv.StringifyValue{ .value = params });
    return aw.toOwnedSlice();
}

/// Parse a Klippy response payload and extract `result`. `.alloc_always`
/// copies every string into `alloc`, so the result outlives `payload`.
fn parseKlippyResult(alloc: std.mem.Allocator, payload: []const u8) !std.json.Value {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, payload, .{ .allocate = .alloc_always });
    if (root != .object) return error.KlippyRequestFailed;
    if (jv.exceedsDepth(root, jv.max_value_depth)) return error.InvalidFrame;
    if (root.object.get("error")) |_| return error.KlippyRequestFailed;
    return root.object.get("result") orelse .null;
}

/// Close a `/klippysocket` WebSocket with 1001 "Klippy Disconnected".
fn closeBridge(ws: *std.http.Server.WebSocket, writer: ?*DeadlineWriter) void {
    if (writer) |out| out.beginFrame();
    var payload: [2 + bridge_close_reason.len]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], bridge_close_code, .big);
    @memcpy(payload[2..], bridge_close_reason);
    ws.writeMessage(&payload, .connection_close) catch {};
}

/// One `/klippysocket` session: a WebSocket client and its own Klippy
/// connection.
const Bridge = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ws: *std.http.Server.WebSocket,
    stream: net.Stream,
    client_stream: net.Stream,
    writer: ?*DeadlineWriter,
    /// Serializes WebSocket writes (relayed frames, pongs, close).
    ws_mutex: std.Io.Mutex = std.Io.Mutex.init,

    fn writeWs(self: *Bridge, data: []const u8, op: std.http.Server.WebSocket.Opcode) !void {
        self.ws_mutex.lockUncancelable(self.io);
        defer self.ws_mutex.unlock(self.io);
        if (self.writer) |writer| writer.beginFrame();
        try self.ws.writeMessage(data, op);
    }

    /// Klippy → client; closes WS with 1001 on EOF/error/cancel (silent on
    /// clean `EndOfStream`, logs other read/write failures).
    fn relayKlippy(self: *Bridge) void {
        defer self.client_stream.shutdown(self.io, .both) catch {};
        var buf: [4096]u8 = undefined;
        var reader = self.stream.reader(self.io, &buf);
        while (true) {
            const payload = framing.read(self.gpa, &reader.interface) catch |err| {
                if (err != error.EndOfStream and err != error.Canceled)
                    std.log.warn("klippysocket bridge: klippy read failed: {s}", .{@errorName(err)});
                break;
            };
            defer self.gpa.free(payload);
            self.writeWs(payload, .text) catch |err| {
                if (err != error.Canceled)
                    std.log.warn("klippysocket bridge: client write failed: {s}", .{@errorName(err)});
                break;
            };
        }
        self.ws_mutex.lockUncancelable(self.io);
        defer self.ws_mutex.unlock(self.io);
        closeBridge(self.ws, self.writer);
    }

    /// Client to Klippy, on the calling task. Returns when the client closes
    /// or either socket fails. Clean EOF/close stays silent; other failures
    /// log with the failing direction so a dropped bridge is attributable.
    fn relayClient(self: *Bridge) void {
        var input = MessageBuffer.init(self.gpa, self.ws.input);
        defer input.deinit();
        var buf: [4096]u8 = undefined;
        var writer = self.stream.writer(self.io, &buf);
        while (true) {
            const msg = input.read(self.ws) catch |err| {
                if (err != error.EndOfStream and err != error.ConnectionClose and err != error.Canceled)
                    std.log.warn("klippysocket bridge: client read failed: {s}", .{@errorName(err)});
                return;
            };
            const logFailure = struct {
                fn log(label: []const u8, err: anyerror) void {
                    if (err != error.Canceled)
                        std.log.warn("klippysocket bridge: {s} failed: {s}", .{ label, @errorName(err) });
                }
            }.log;
            switch (msg.opcode) {
                .text, .binary => {
                    framing.write(&writer.interface, msg.data) catch |err| return logFailure("klippy write", err);
                    writer.interface.flush() catch |err| return logFailure("klippy flush", err);
                },
                .ping => self.writeWs(msg.data, .pong) catch |err| return logFailure("pong write", err),
                else => return,
            }
        }
    }
};

// --- Context ---

/// Feather and other components handle Klippy remote methods through this.
pub const RemoteHandler = *const fn (*anyopaque, std.mem.Allocator, []const u8, std.json.Value) anyerror!void;

pub const KlippyCtx = struct {
    gpa: std.mem.Allocator,
    io: ?std.Io = null,
    /// Its `core` serializes dispatch and is released by `request` waits.
    bus: *notify.NotifyBus,

    /// `server.info` state block mirrored by `setState`.
    server_info: ?*methods.ServerInfo = null,

    /// Path to the Klippy Unix socket. Default: /tmp/klippy_uds.
    uds_path: []const u8,

    /// Written only by the Klippy task, under Core.
    state: State = .disconnected,
    /// Klippy's `state_message`, cut to fit: the reason for an error or a
    /// shutdown. Empty while disconnected. Guarded by Core.
    state_message: [1024]u8 = undefined,
    state_message_len: usize = 0,
    /// True from handshake completion until the reader fails, in any Klippy
    /// state. Changed under `pending_mutex`, so a waiter can never register
    /// after `failAllWaiters`.
    connected: std.atomic.Value(bool) = .init(false),

    next_id: u64 = 0,
    /// In-flight request waiters keyed by request id; the reader routes responses.
    pending: std.AutoHashMapUnmanaged(u64, *Waiter) = .empty,
    /// Guards `pending`, `next_id` and transitions of `connected`.
    pending_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// Guards `stream` and serializes socket writes. Only the Klippy task reads.
    write_mutex: std.Io.Mutex = std.Io.Mutex.init,

    read_buffer: [read_buffer_size]u8 = undefined,
    /// Size hint for multi-buffer Klippy frames (reader task only; avoids growth reallocs).
    last_large_frame_cap: usize = 0,
    reader: ?net.Stream.Reader = null,
    /// Active Unix socket stream; null when disconnected.
    stream: ?net.Stream = null,

    /// Job state component (set by App). Fed print_stats; failed on disconnect.
    job_state: ?*@import("job_state.zig").JobStateCtx = null,
    /// History component (set by App). Finishes the job on disconnect/shutdown.
    history: ?*@import("history.zig").HistoryCtx = null,
    /// Temperature store (set by App). Fed a sample per temperature object.
    temp_store: ?*@import("data_store.zig").DataStoreCtx = null,

    /// Optional handler for remote methods other than status and gcode.
    remote_handler: ?RemoteHandler = null,
    remote_handler_ctx: ?*anyopaque = null,
    /// Called with Klippy's `klipper_path` and `log_file` ("" when absent)
    /// while the info JSON is still alive.
    /// The slice is borrowed; the handler must copy it before returning.
    on_klipper_paths: ?*const fn (*anyopaque, klipper_path: []const u8, log_file: []const u8) void = null,
    on_klipper_paths_ctx: ?*anyopaque = null,
    /// Called off Core with Klippy's `list_endpoints` result at every connect.
    /// The result is borrowed; `alloc` is `gpa`.
    on_endpoints: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator, result: std.json.Value) void = null,
    on_endpoints_ctx: ?*anyopaque = null,
    event_ctx: ?*anyopaque = null,
    /// Called with a status before Core is taken to process it, for file reads
    /// that the callbacks below must not do. The status is borrowed.
    before_status: ?*const fn (*anyopaque, std.json.Value) void = null,
    /// Borrowed callbacks run under Core. They copy or queue work; no round trips.
    on_state: ?*const fn (*anyopaque, std.Io, State) void = null,
    on_status: ?*const fn (*anyopaque, std.Io, std.json.Value, std.json.Value) void = null,
    on_gcode: ?*const fn (*anyopaque, std.Io, std.json.Value) void = null,
    /// Registered with Klippy once it is ready.
    remote_methods: []const []const u8 = &.{},
    agent_methods: std.StringHashMapUnmanaged(u64) = .empty,
    agent_methods_mutex: std.Io.Mutex = .init,

    startup_poll_delay: std.Io.Duration = startup_poll_delay,

    /// Digest of the last value seen of each status field, keyed by a hash of
    /// object and field. Guarded by Core; emptied when Klippy disconnects.
    status_digests: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// Set by stop() to signal the background klippyTask to exit.
    stopping: std.Io.Event = .unset,
    task: ?std.Io.Future(void) = null,

    /// Objects Klippy's heater list adds to the base subscription.
    /// Keys are gpa-owned; bounded by `max_sub_objects`. Guarded by `sub_mutex`.
    heater_objects: std.StringHashMapUnmanaged(void) = .empty,
    extra_sub_objects: std.StringHashMapUnmanaged(void) = .empty,
    sub_mutex: std.Io.Mutex = std.Io.Mutex.init,
    subscribe_mutex: std.Io.Mutex = .init,
    /// Latest accepted print filename + monotonic time (covers second starts
    /// of the file or its `.gcode.3mf` before `print_stats` updates). Guarded
    /// by `recent_print_mutex` because Core is released across Klippy calls;
    /// `repeatPrint` also expires stale entries in place.
    recent_print: [256]u8 = undefined,
    recent_print_len: usize = 0,
    recent_print_at: u64 = 0,
    recent_print_mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, bus: *notify.NotifyBus) !KlippyCtx {
        return KlippyCtx{
            .gpa = gpa,
            .bus = bus,
            .uds_path = "/tmp/klippy_uds",
        };
    }

    pub fn setIo(self: *KlippyCtx, io: std.Io) void {
        self.io = io;
    }

    pub fn deinit(self: *KlippyCtx) void {
        if (self.io) |io| self.stop(io);
        self.status_digests.deinit(self.gpa);
        var agent_names = self.agent_methods.keyIterator();
        while (agent_names.next()) |name| self.gpa.free(name.*);
        self.agent_methods.deinit(self.gpa);
        var sit = self.extra_sub_objects.keyIterator();
        while (sit.next()) |k| self.gpa.free(k.*);
        self.extra_sub_objects.deinit(self.gpa);
        var heaters = self.heater_objects.keyIterator();
        while (heaters.next()) |k| self.gpa.free(k.*);
        self.heater_objects.deinit(self.gpa);
        self.pending.deinit(self.gpa);
    }

    /// True once the handshake completed on the live connection, in any
    /// Klippy state (`printer.firmware_restart` must work after a shutdown).
    pub fn isConnected(self: *const KlippyCtx) bool {
        return self.connected.load(.acquire);
    }

    /// Add a Klipper object to the aggregate `objects/subscribe` set, sent at
    /// the next subscribe. Requires `setIo`.
    pub fn addSubscriptionObject(self: *KlippyCtx, name: []const u8) !void {
        if (name.len > max_sub_object_name_len) return error.InvalidParams;
        for (base_sub_objects) |base| if (std.mem.eql(u8, base, name)) return;
        const io = self.io orelse return error.NotReady;
        self.sub_mutex.lockUncancelable(io);
        defer self.sub_mutex.unlock(io);
        if (self.extra_sub_objects.contains(name)) return;
        if (self.extra_sub_objects.count() >= max_sub_objects) return error.TooManyObjects;
        const k = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(k);
        try self.extra_sub_objects.put(self.gpa, k, {});
    }

    /// `objects/subscribe` params: the base objects plus every registered
    /// extra, and the `response_template` without which Klippy pushes no
    /// updates (klippy_connection.py:644).
    fn buildSubscribeParams(self: *KlippyCtx, io: std.Io, alloc: std.mem.Allocator) ![]u8 {
        var objects: std.json.ObjectMap = .empty;
        defer jv.free(alloc, .{ .object = objects });
        for (base_sub_objects) |name| {
            const owned = try alloc.dupe(u8, name);
            errdefer alloc.free(owned);
            try objects.put(alloc, owned, .null);
        }
        {
            // Sort extras: StringHashMap iteration is hash order, so an
            // unsorted append makes subscribe bytes differ run-to-run for
            // the same registered set (DST replay leak).
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            var extras: std.ArrayList([]const u8) = .empty;
            defer extras.deinit(alloc);
            var it = self.extra_sub_objects.keyIterator();
            while (it.next()) |k| try extras.append(alloc, k.*);
            var heaters = self.heater_objects.keyIterator();
            while (heaters.next()) |k| if (!objects.contains(k.*) and !self.extra_sub_objects.contains(k.*)) {
                try extras.append(alloc, k.*);
            };
            sort_strings.sort(extras.items);
            for (extras.items) |name| {
                const owned = try alloc.dupe(u8, name);
                errdefer alloc.free(owned);
                try objects.put(alloc, owned, .null);
            }
        }
        try self.bus.conns.appendSubscriptionObjects(io, alloc, &objects);
        return std.json.Stringify.valueAlloc(alloc, .{ .objects = std.json.Value{ .object = objects }, .response_template = .{ .method = "process_status_update" } }, .{});
    }

    /// Start the background Klippy connection task. Must be called after setIo().
    pub fn start(self: *KlippyCtx) !void {
        if (self.task != null) return;
        const io = self.io orelse return error.NotReady;
        self.stopping.reset();
        self.task = try io.concurrent(klippyTask, .{self});
    }

    /// Cancel and join the owned task before closing its stream. Idempotent.
    /// The task takes Core while exiting, so the caller must not hold it.
    pub fn stop(self: *KlippyCtx, io: std.Io) void {
        self.stopping.set(io);
        if (self.task) |*task| {
            task.cancel(io);
            self.task = null;
        }
        self.closeStream(io);
    }

    /// Serve one `/klippysocket` client (`BridgeSocket`) over its own Klippy
    /// Unix socket, relaying ETX frames both ways without replacing phobos's
    /// subscription. Closes with 1001 while disconnected; `session` is bus-registered.
    pub fn serveBridge(self: *KlippyCtx, io: std.Io, ws: *std.http.Server.WebSocket, session: *connections.Bridge, writer: ?*DeadlineWriter) void {
        if (!self.isConnected()) return closeBridge(ws, writer);
        const addr = net.UnixAddress.init(self.uds_path) catch |err| {
            std.log.warn("klippysocket bridge: bad klippy address {s}: {s}", .{ self.uds_path, @errorName(err) });
            return closeBridge(ws, writer);
        };
        const stream = addr.connect(io) catch |err| {
            std.log.warn("klippysocket bridge: connect to {s} failed: {s}", .{ self.uds_path, @errorName(err) });
            return closeBridge(ws, writer);
        };
        defer stream.close(io);
        if (!self.bus.conns.setBridgeKlippy(io, session, stream)) return;
        defer _ = self.bus.conns.setBridgeKlippy(io, session, null);
        // Send the upgrade response: Klippy says nothing until the client does.
        ws.flush() catch |err| {
            std.log.warn("klippysocket bridge: websocket flush failed: {s}", .{@errorName(err)});
            return;
        };
        var bridge: Bridge = .{ .gpa = self.gpa, .io = io, .ws = ws, .stream = stream, .client_stream = session.client, .writer = writer };
        var klippy_side = io.concurrent(Bridge.relayKlippy, .{&bridge}) catch |err| {
            std.log.warn("klippysocket bridge: spawn relay failed: {s}", .{@errorName(err)});
            return closeBridge(ws, writer);
        };
        bridge.relayClient();
        klippy_side.cancel(io);
    }

    // --- Background task: connect, handshake, read, reconnect ---

    fn klippyTask(self: *KlippyCtx) void {
        const io = self.io.?;
        // A printer that is off leaves the socket absent for hours: log a
        // connect error once, not on every retry.
        var logged: ?anyerror = null;
        var delay_s: i64 = 1;
        while (!self.stopping.isSet()) {
            if (self.openStream(io)) |_| {
                logged = null;
                delay_s = 1;
                if (self.handshake(io)) |_| {
                    // Any error here means the connection ended.
                    self.readerLoop(io) catch |err|
                        std.log.warn("klippy reader loop ended ({s}); will reconnect", .{@errorName(err)});
                } else |err| {
                    std.log.warn("klippy handshake failed ({s}); will reconnect", .{@errorName(err)});
                }
                self.failAllWaiters(io);
                self.closeStream(io);
                self.bus.core.run(io, disconnectedLocked, .{ self, io });
            } else |err| {
                if (logged == null or logged.? != err) std.log.warn("klippy connect to {s} failed ({s}); retrying", .{ self.uds_path, @errorName(err) });
                logged = err;
            }
            if (sleep.untilStopped(io, .fromSeconds(delay_s), &self.stopping)) break;
            if (logged != null) delay_s = @min(delay_s * 2, reconnect_max_delay_s);
        }
    }

    fn openStream(self: *KlippyCtx, io: std.Io) !void {
        const addr = try net.UnixAddress.init(self.uds_path);
        const s = try addr.connect(io);
        self.write_mutex.lockUncancelable(io);
        self.stream = s;
        self.write_mutex.unlock(io);
        self.reader = s.reader(io, &self.read_buffer);
        self.bus.core.run(io, streamStartedLocked, .{ self, io });
    }

    fn streamStartedLocked(self: *KlippyCtx, io: std.Io) void {
        _ = self.setState(.startup);
        if (self.on_state) |callback| if (self.event_ctx) |ctx| callback(ctx, io, .startup);
    }

    /// Null the stream under `write_mutex` (no write can be in flight on it),
    /// then close it. Only the caller that observes non-null closes.
    fn closeStream(self: *KlippyCtx, io: std.Io) void {
        self.write_mutex.lockUncancelable(io);
        const s = self.stream;
        self.stream = null;
        self.write_mutex.unlock(io);
        if (s) |sock| sock.close(io);
    }

    // --- Handshake ---

    /// Handshake after connect (`_check_ready`): (1) poll `info` while `startup`;
    /// (2) `objects/subscribe` for status pushes; (3) if ready, subscribe required
    /// objects + heater sensors + `list_endpoints`; (4) `gcode/subscribe_output`;
    /// (5) if ready, register remote methods + `notify_klippy_ready`. `shutdown`/
    /// `error` keep socket; Klippy error results don't abort, socket errors do.
    fn handshake(self: *KlippyCtx, io: std.Io) !void {
        const startup_state = try self.pollInfo(io);
        {
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            var heaters = self.heater_objects.keyIterator();
            while (heaters.next()) |k| self.gpa.free(k.*);
            self.heater_objects.clearRetainingCapacity();
        }
        {
            const params = try self.buildSubscribeParams(io, self.gpa);
            defer self.gpa.free(params);
            const resp = try self.handshakeRequest(io, "objects/subscribe", params);
            defer self.gpa.free(resp);
            self.seedSubscribedStatus(io, resp);
        }
        if (self.state == .ready) {
            try self.checkRequirements(io);
            try self.subscribeTemperatureSensors(io);
        }
        try self.requestEndpoints(io);
        self.gpa.free(try self.handshakeRequest(io, "gcode/subscribe_output", gcode_subscribe_params));
        if (self.state == .ready) {
            for (self.remote_methods) |name| try self.registerRemoteMethod(io, self.gpa, name);
        }
        // Publish connected while holding the dynamic-method mutex: a method
        // added concurrently is registered here or by addAgentMethod.
        var registered: std.StringHashMapUnmanaged(void) = .empty;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        while (true) {
            var names: std.ArrayList([]const u8) = .empty;
            {
                self.agent_methods_mutex.lockUncancelable(io);
                defer self.agent_methods_mutex.unlock(io);
                var it = self.agent_methods.keyIterator();
                while (it.next()) |name| if (!registered.contains(name.*)) try names.append(alloc, try alloc.dupe(u8, name.*));
                // Deterministic registration order: hash iteration would
                // make the Klippy request sequence seed-dependent.
                sort_strings.sort(names.items);
                if (names.items.len == 0 or self.state != .ready) {
                    self.pending_mutex.lockUncancelable(io);
                    self.connected.store(true, .release);
                    self.pending_mutex.unlock(io);
                    break;
                }
            }
            for (names.items) |name| {
                try self.registerRemoteMethod(io, alloc, name);
                try registered.put(alloc, name, {});
            }
        }
        self.bus.core.run(io, handshakeCompleteLocked, .{ self, io, startup_state });
        util_alloc.purge();
    }

    fn registerRemoteMethod(self: *KlippyCtx, io: std.Io, alloc: std.mem.Allocator, name: []const u8) !void {
        const params = try std.json.Stringify.valueAlloc(alloc, .{
            .response_template = .{ .method = name },
            .remote_method = name,
        }, .{});
        defer alloc.free(params);
        self.gpa.free(try self.handshakeRequest(io, "register_remote_method", params));
    }

    fn handshakeCompleteLocked(self: *KlippyCtx, io: std.Io, startup_state: State) void {
        _ = self.setState(self.state);
        if (self.state == .shutdown and startup_state != .shutdown) {
            self.shutdownLocked(io);
            return;
        }
        if (self.on_state) |callback| if (self.event_ctx) |ctx| callback(ctx, io, self.state);
        if (self.state == .ready) self.bus.emitLocked(io, notify.names.klippy_ready, .null) catch |err|
            std.log.warn("klippy_ready notification failed: {s}", .{@errorName(err)});
    }

    /// Send `info` until Klippy leaves `startup`, however long that takes. The
    /// first response with a state identifies phobos; later polls omit `client_info`.
    fn pollInfo(self: *KlippyCtx, io: std.Io) !State {
        const base_ms: i64 = @max(0, self.startup_poll_delay.toMilliseconds());
        const max_ms: i64 = if (base_ms == 0) 0 else @max(base_ms, 2000);
        var delay_ms: i64 = base_ms;
        var last_state: ?State = null;
        var params: []const u8 = identify_params;
        while (true) {
            const payload = try self.handshakeRequest(io, "info", params);
            defer self.gpa.free(payload);
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            if (parseKlippyResult(arena.allocator(), payload)) |result| {
                if (parseKlippyState(result)) |state| {
                    params = "{}";
                    self.reportKlipperPaths(result);
                    self.bus.core.run(io, applyInfo, .{ self, state, result });
                    if (state != .startup) return state;
                    if (last_state != state) {
                        last_state = state;
                        delay_ms = base_ms;
                    } else {
                        delay_ms = @min(delay_ms *| 2, max_ms);
                    }
                }
            } else |err| switch (err) {
                // Moonraker logs an info error and polls again.
                error.KlippyRequestFailed => {
                    delay_ms = @min(delay_ms *| 2, max_ms);
                },
                else => |e| return e,
            }
            if (sleep.untilStopped(io, .fromMilliseconds(delay_ms), &self.stopping)) return error.Canceled;
        }
    }

    fn applyInfo(self: *KlippyCtx, state: State, result: std.json.Value) void {
        self.noteStateMessage(result);
        _ = self.setState(state);
    }

    /// Keep the `state_message` of an `info` result or a `webhooks` status, which
    /// omits it when it did not change. Core held.
    fn noteStateMessage(self: *KlippyCtx, source: std.json.Value) void {
        if (source != .object) return;
        const message = source.object.get("state_message") orelse return;
        if (message != .string) return;
        const text = unicode_case.truncateUtf8(message.string, self.state_message.len);
        @memcpy(self.state_message[0..text.len], text);
        self.state_message_len = text.len;
    }

    fn reportKlipperPaths(self: *KlippyCtx, result: std.json.Value) void {
        if (result != .object) return;
        const cb = self.on_klipper_paths orelse return;
        var paths: [2][]const u8 = undefined;
        for (&paths, [_][]const u8{ "klipper_path", "log_file" }) |*path, name| {
            const value = result.object.get(name) orelse .null;
            path.* = if (value == .string) value.string else "";
        }
        cb(self.on_klipper_paths_ctx orelse return, paths[0], paths[1]);
    }

    /// Send `method` and read until its response, dispatching frames in
    /// between. Handshake only: the persistent reader is not running yet.
    /// Returns the gpa-owned response frame.
    fn handshakeRequest(self: *KlippyCtx, io: std.Io, method: []const u8, params_json: []const u8) ![]u8 {
        const id = self.nextId(io);
        var frame_buf: [512]u8 = undefined;
        var heap_frame: ?[]u8 = null;
        defer if (heap_frame) |f| self.gpa.free(f);
        const frame = formatRequestInto(&frame_buf, method, id, params_json) orelse blk: {
            const f = try formatRequest(self.gpa, method, id, params_json);
            heap_frame = f;
            break :blk f;
        };
        try self.writeFrame(io, frame);
        for (0..handshake_max_frames) |_| {
            const payload = try self.readFrame();
            if (frameIdMatches(self.gpa, payload, id)) return payload;
            defer self.gpa.free(payload);
            self.dispatchFrame(io, payload) catch |err|
                std.log.warn("klippy handshake dispatch skipped frame during '{s}': {s}", .{ method, @errorName(err) });
        }
        return error.KlippyRequestFailed;
    }

    /// Like Moonraker, serve no further endpoints when Klippy sends no list.
    fn requestEndpoints(self: *KlippyCtx, io: std.Io) !void {
        const callback = self.on_endpoints orelse return;
        const response = try self.handshakeRequest(io, "list_endpoints", "{}");
        defer self.gpa.free(response);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const result = parseKlippyResult(arena.allocator(), response) catch |err|
            return std.log.warn("klippy endpoint list not read: {s}", .{@errorName(err)});
        callback(self.on_endpoints_ctx orelse return, self.gpa, result);
    }

    /// Report the required objects missing from `objects/list` in
    /// `server.info`. Like Moonraker, report none when Klippy sends no list.
    fn checkRequirements(self: *KlippyCtx, io: std.Io) !void {
        const info = self.server_info orelse return;
        const response = try self.handshakeRequest(io, "objects/list", "{}");
        defer self.gpa.free(response);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const result = parseKlippyResult(arena.allocator(), response) catch |err|
            return std.log.warn("klippy object list not read: {s}", .{@errorName(err)});
        const missing = missingRequirements(result) orelse return std.log.warn("klippy sent no object list", .{});
        var it = missing.iterator();
        while (it.next()) |name| std.log.warn("printer.cfg has no [{s}], which clients need", .{@tagName(name)});
        info.state_mutex.lockUncancelable(io);
        defer info.state_mutex.unlock(io);
        info.missing_requirements = missing;
    }

    /// `objects/query` `heaters`, then subscribe `available_sensors` and
    /// `available_monitors`. Moonraker does this on `klippy_ready` so
    /// `server.temperature_store` has the same keys, and like Moonraker carries on
    /// without them when Klippy rejects either request.
    fn subscribeTemperatureSensors(self: *KlippyCtx, io: std.Io) !void {
        const qresp = try self.handshakeRequest(io, "objects/query", heaters_query_params);
        defer self.gpa.free(qresp);

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const result = parseKlippyResult(arena.allocator(), qresp) catch |err| {
            std.log.warn("klippy temperature subscription skipped, heaters query unparsable: {s}", .{@errorName(err)});
            return;
        };

        var sensors: std.ArrayList([]const u8) = .empty;
        defer sensors.deinit(self.gpa);
        var monitors: std.ArrayList([]const u8) = .empty;
        defer monitors.deinit(self.gpa);
        try collectHeaterNames(result, "available_sensors", self.gpa, &sensors);
        try collectHeaterNames(result, "available_monitors", self.gpa, &monitors);
        if (sensors.items.len == 0 and monitors.items.len == 0) {
            if (self.temp_store) |ts| try ts.reconcileTemperatures(io, &.{}, &.{}, .empty);
            return;
        }
        {
            self.sub_mutex.lockUncancelable(io);
            defer self.sub_mutex.unlock(io);
            for ([_][]const []const u8{ sensors.items, monitors.items }) |names| {
                for (names) |name| {
                    if (self.heater_objects.count() >= max_sub_objects) break;
                    if (self.heater_objects.contains(name)) continue;
                    try self.heater_objects.ensureUnusedCapacity(self.gpa, 1);
                    self.heater_objects.putAssumeCapacity(try self.gpa.dupe(u8, name), {});
                }
            }
        }
        const params = try self.buildSubscribeParams(io, self.gpa);
        defer self.gpa.free(params);
        const sresp = try self.handshakeRequest(io, "objects/subscribe", params);
        defer self.gpa.free(sresp);

        const subscribed = parseKlippyResult(arena.allocator(), sresp) catch |err| {
            std.log.warn("klippy temperature sensors not subscribed: {s}", .{@errorName(err)});
            return;
        };
        if (self.temp_store) |ts| if (subscribed == .object) {
            const status = subscribed.object.get("status") orelse .null;
            if (status == .object) try ts.reconcileTemperatures(io, sensors.items, monitors.items, status.object);
        };
        self.bus.core.run(io, seedSubscribedStatusLocked, .{ self, io, subscribed });
    }

    /// Seed job state and the temperature store from an
    /// `objects/subscribe` response frame. Later pushes take the reader path.
    fn seedSubscribedStatus(self: *KlippyCtx, io: std.Io, payload: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const result = parseKlippyResult(arena.allocator(), payload) catch |err| {
            std.log.warn("failed to seed subscribed Klippy status: {s}", .{@errorName(err)});
            return;
        };
        self.bus.core.run(io, seedSubscribedStatusLocked, .{ self, io, result });
    }

    fn seedSubscribedStatusLocked(self: *KlippyCtx, io: std.Io, result: std.json.Value) void {
        if (result != .object) return;
        const status = result.object.get("status") orelse return;
        if (status != .object) return;
        if (status.object.get("webhooks")) |wh| {
            self.noteStateMessage(wh);
            const st: std.json.Value = if (wh == .object) wh.object.get("state") orelse .null else .null;
            if (st == .string) if (klippy_state_map.get(st.string)) |new_state| {
                _ = self.setState(new_state);
            };
        }
        if (status.object.get("print_stats")) |ps| {
            if (self.job_state) |js| js.initialize(ps);
        }
        if (self.on_status) |callback| if (self.event_ctx) |ctx|
            callback(ctx, io, status, result.object.get("eventtime") orelse .{ .float = 0 });
        if (self.temp_store) |ts| ts.cacheStatusReadings(io, status.object);
    }

    // --- Read loop and dispatch ---

    /// Handle one frame from Klippy. Method frames (status and gcode pushes,
    /// `call_remote_method`) run under Core; Moonraker sends no reply to them.
    /// Responses go to the waiter registered under their string id.
    pub fn dispatchFrame(self: *KlippyCtx, io: std.Io, payload: []const u8) !void {
        var owned = false;
        return self.dispatchFrameInner(io, payload, null, &owned);
    }

    /// Like `dispatchFrame`, but allows transferring ownership of `payload`
    /// (allocated with `self.gpa`) to a waiter with `want_raw = true`. When
    /// transferred, `owned.*` is set to true and the caller must not free it.
    pub fn dispatchFrameOwned(self: *KlippyCtx, io: std.Io, payload: []u8, owned: *bool) !void {
        return self.dispatchFrameInner(io, payload, payload, owned);
    }

    fn dispatchFrameInner(self: *KlippyCtx, io: std.Io, payload: []const u8, raw_payload: ?[]u8, owned: *bool) !void {
        if (raw_payload) |raw| {
            switch (scanRawReply(raw)) {
                .match => |m| {
                    const sub_opt: ?Subscriber = blk: {
                        self.pending_mutex.lockUncancelable(io);
                        defer self.pending_mutex.unlock(io);
                        const waiter = self.pending.get(m.id) orelse break :blk null;
                        if (!waiter.want_raw or waiter.raw != null or waiter.response != null or waiter.failed) break :blk null;
                        if (waiter.subscriber) |from| break :blk from;
                        _ = self.pending.remove(m.id);
                        waiter.raw = raw;
                        waiter.raw_result_start = m.result_start;
                        waiter.raw_result_len = m.result_len;
                        waiter.raw_is_falsy = m.falsy;
                        waiter.removed.store(true, .release);
                        owned.* = true;
                        waiter.sem.post(io);
                        return;
                    };
                    if (sub_opt) |subscriber| {
                        const result_slice = raw[m.result_start..][0..m.result_len];
                        if (try buildFilteredPublishJson(self.gpa, result_slice)) |pub_res| {
                            defer self.gpa.free(pub_res.json);
                            if (json_parse.parse(self.gpa, pub_res.json)) |pub_parsed| {
                                defer pub_parsed.deinit();
                                self.prepareStatus(pub_parsed.value);
                                self.bus.core.run(io, publishSubscribeResult, .{ self, io, pub_parsed.value, subscriber }) catch |err|
                                    std.log.warn("klippy subscription status not published: {s}", .{@errorName(err)});
                                self.pending_mutex.lockUncancelable(io);
                                defer self.pending_mutex.unlock(io);
                                if (self.pending.get(m.id)) |waiter| {
                                    if (waiter.raw == null and waiter.response == null and !waiter.failed) {
                                        _ = self.pending.remove(m.id);
                                        waiter.raw = raw;
                                        waiter.raw_result_start = m.result_start;
                                        waiter.raw_result_len = m.result_len;
                                        waiter.raw_is_falsy = m.falsy;
                                        waiter.raw_cf_start = pub_res.cf_start;
                                        waiter.raw_cf_end = pub_res.cf_end;
                                        waiter.removed.store(true, .release);
                                        owned.* = true;
                                        waiter.sem.post(io);
                                    }
                                }
                                return;
                            } else |_| {}
                        }
                    }
                },
                .fallback => {},
            }
        }
        const parsed = try json_parse.parse(self.gpa, payload);
        var retained = false;
        defer if (!retained) parsed.deinit();
        const frame = parsed.value;
        if (frame != .object or jv.exceedsDepth(frame, jv.max_value_depth)) return error.InvalidFrame;
        if (frame.object.get("method")) |method| {
            if (method != .string) return error.InvalidFrame;
            self.prepareStatus(frame.object.get("params"));
            return self.bus.core.run(io, dispatchRemoteMethod, .{ self, io, method.string, frame });
        }
        const id = frame.object.get("id") orelse return;
        if (id != .string) return;
        const id_num = std.fmt.parseInt(u64, id.string, 10) catch return;
        const subscriber = blk: {
            self.pending_mutex.lockUncancelable(io);
            defer self.pending_mutex.unlock(io);
            const waiter = self.pending.get(id_num) orelse return;
            if (waiter.subscriber) |from| break :blk from;
            completeWaiterLocked(waiter, io, parsed, &retained);
            return;
        };
        // Before the response is handed over and before the next push. Core is
        // never taken under `pending_mutex`.
        self.prepareStatus(frame.object.get("result"));
        self.bus.core.run(io, publishSubscribeResult, .{ self, io, frame.object.get("result") orelse .null, subscriber }) catch |err|
            std.log.warn("klippy subscription status not published: {s}", .{@errorName(err)});
        self.completeWaiter(io, id_num, parsed, &retained);
    }

    /// Attach `parsed` to `id_num`'s waiter and wake it, transferring ownership
    /// by setting `retained.* = true`.
    fn completeWaiter(self: *KlippyCtx, io: std.Io, id_num: u64, parsed: std.json.Parsed(std.json.Value), retained: *bool) void {
        self.pending_mutex.lockUncancelable(io);
        defer self.pending_mutex.unlock(io);
        const waiter = self.pending.get(id_num) orelse return;
        completeWaiterLocked(waiter, io, parsed, retained);
    }

    fn completeWaiterLocked(waiter: *Waiter, io: std.Io, parsed: std.json.Parsed(std.json.Value), retained: *bool) void {
        if (waiter.response != null or waiter.failed) return;
        waiter.response = parsed;
        retained.* = true;
        waiter.sem.post(io);
    }

    /// Announce the status in `container`, if any, to `before_status`.
    fn prepareStatus(self: *const KlippyCtx, container: ?std.json.Value) void {
        const object = container orelse return;
        if (object != .object) return;
        const status = object.object.get("status") orelse return;
        if (self.before_status) |callback| if (self.event_ctx) |ctx| callback(ctx, status);
    }

    /// Record a status value under Core. False when it equals the last one seen.
    fn noteStatusValue(self: *KlippyCtx, object: []const u8, field: []const u8, value: std.json.Value) bool {
        var hasher: std.hash.Wyhash = .init(0);
        hashText(&hasher, object);
        hashText(&hasher, field);
        const key = hasher.final();
        hasher = .init(0);
        hashValue(&hasher, value);
        const digest = hasher.final();
        if (self.status_digests.getPtr(key)) |known| {
            defer known.* = digest;
            return known.* != digest;
        }
        // An untracked value always counts as changed.
        if (self.status_digests.count() < max_status_digests) self.status_digests.put(self.gpa, key, digest) catch return true;
        return true;
    }

    /// Handle what changed in an `objects/subscribe` result like a push, except for
    /// the subscriber (klippy_connection.py `_request_subscripton`). Core held.
    /// Phobos takes every value of its own subscriptions. The two large
    /// configfile fields never change while Klippy runs.
    fn publishSubscribeResult(self: *KlippyCtx, io: std.Io, result: std.json.Value, from: Subscriber) !void {
        if (from.connection_id) |id| self.bus.conns.holdUpdates(io, id);
        if (result != .object) return;
        const status = result.object.get("status") orelse return;
        if (status != .object) return;
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var objects: std.json.ObjectMap = .empty;
        var it = status.object.iterator();
        while (it.next()) |object| {
            if (object.value_ptr.* != .object) continue;
            const name = object.key_ptr.*;
            var changed: std.json.ObjectMap = .empty;
            var fields = object.value_ptr.object.iterator();
            while (fields.next()) |field| {
                const key = field.key_ptr.*;
                if (std.mem.eql(u8, name, "configfile") and (std.mem.eql(u8, key, "config") or std.mem.eql(u8, key, "settings"))) continue;
                if (self.noteStatusValue(name, key, field.value_ptr.*) or from.connection_id == null) try changed.put(a, key, field.value_ptr.*);
            }
            if (changed.count() != 0) try objects.put(a, name, .{ .object = changed });
        }
        try self.applyStatus(io, .{ .object = objects }, result.object.get("eventtime") orelse .{ .float = 0 }, from.connection_id);
    }

    /// The sole reader once the handshake completes. Returns when the socket
    /// fails; a malformed frame is skipped, as Moonraker does.
    fn readerLoop(self: *KlippyCtx, io: std.Io) !void {
        while (!self.stopping.isSet()) {
            const payload = try self.readFrame();
            var owned = false;
            defer if (!owned) self.gpa.free(payload);
            // Malformed frames are skipped (Moonraker parity), but log so a
            // permanently-broken peer is not indistinguishable from silence.
            self.dispatchFrameOwned(io, payload, &owned) catch |err|
                std.log.warn("klippy dispatch skipped malformed frame: {s}", .{@errorName(err)});
        }
    }

    /// Close waiter registration and fail every in-flight waiter.
    fn failAllWaiters(self: *KlippyCtx, io: std.Io) void {
        self.pending_mutex.lockUncancelable(io);
        defer self.pending_mutex.unlock(io);
        self.connected.store(false, .release);
        var it = self.pending.valueIterator();
        while (it.next()) |wp| {
            wp.*.failed = true;
            wp.*.sem.post(io);
        }
    }

    /// Run one Klippy method frame. Caller holds Core.
    pub fn dispatchRemoteMethod(self: *KlippyCtx, io: std.Io, method: []const u8, frame: std.json.Value) !void {
        const params: std.json.Value = if (frame == .object) frame.object.get("params") orelse .null else .null;
        if (std.mem.eql(u8, method, "process_status_update") or std.mem.eql(u8, method, "notify_status_update")) {
            try self.processStatusUpdate(io, params);
        } else if (std.mem.eql(u8, method, "process_gcode_response") or std.mem.eql(u8, method, "notify_gcode_response")) {
            try self.emitGcodeResponse(io, params);
        } else if (self.remote_handler) |handler| {
            try handler(self.remote_handler_ctx orelse return, util_alloc.gpa, method, params);
        }
    }

    /// Process `process_status_update` params (Core held):
    /// `{"eventtime": t, "status": {obj:{..}}}`.
    fn processStatusUpdate(self: *KlippyCtx, io: std.Io, params: std.json.Value) !void {
        if (params != .object) return;
        const status = params.object.get("status") orelse return;
        if (status != .object) return;
        var it = status.object.iterator();
        while (it.next()) |object| if (object.value_ptr.* == .object) {
            var fields = object.value_ptr.object.iterator();
            while (fields.next()) |field| _ = self.noteStatusValue(object.key_ptr.*, field.key_ptr.*, field.value_ptr.*);
        };
        return self.applyStatus(io, status, params.object.get("eventtime") orelse .{ .float = 0 }, null);
    }

    /// Track `webhooks.state`, send `[status, eventtime]` to every subscribed
    /// client but `exclude`, feed job state and the temperature store. Core held.
    fn applyStatus(self: *KlippyCtx, io: std.Io, status_dict: std.json.Value, eventtime: std.json.Value, exclude: ?u64) !void {
        if (status_dict.object.get("webhooks")) |wh| {
            self.noteStateMessage(wh);
            const st: std.json.Value = if (wh == .object) wh.object.get("state") orelse .null else .null;
            if (st == .string) {
                if (klippy_state_map.get(st.string)) |new_state| {
                    // Moonraker defers a shutdown seen during the handshake.
                    const changed = self.setState(new_state);
                    if (changed and self.isConnected()) {
                        if (new_state == .shutdown) {
                            self.shutdownLocked(io);
                        } else if (self.on_state) |callback| if (self.event_ctx) |ctx| callback(ctx, io, new_state);
                    }
                }
            }
        }

        if (self.on_status) |callback| if (self.event_ctx) |ctx| callback(ctx, io, status_dict, eventtime);

        // Any object with a numeric `temperature` is a heater, sensor or fan.
        if (self.temp_store) |ts| ts.cacheStatusReadings(io, status_dict.object);

        self.bus.emitStatusLocked(io, status_dict, eventtime, exclude) catch |err|
            std.log.warn("status_update notification failed: {s}", .{@errorName(err)});

        if (status_dict.object.get("print_stats")) |ps| {
            if (self.job_state) |js| js.statusUpdate(ps);
        }
    }

    /// Emit a `notify_gcode_response` (Core held). Klippy's params are the
    /// kwarg object `{"response": "..."}`; Moonraker forwards only the string,
    /// so clients get `[response]`. String responses also enter the gcode
    /// store (data_store.py `_update_gcode_store`).
    fn emitGcodeResponse(self: *KlippyCtx, io: std.Io, params: std.json.Value) !void {
        if (self.on_gcode) |callback| if (self.event_ctx) |ctx| callback(ctx, io, params);
        const resp: std.json.Value = switch (params) {
            .array => return self.bus.emitLocked(io, notify.names.gcode_response, params),
            .object => params.object.get("response") orelse return,
            .null => return,
            else => params,
        };
        if (resp == .string) {
            if (self.temp_store) |ts| try ts.pushGcodeResponse(resp.string, clock.wallSeconds(io));
        }
        var arr: std.json.Array = .init(util_alloc.gpa);
        defer arr.deinit();
        try arr.append(resp);
        try self.bus.emitLocked(io, notify.names.gcode_response, .{ .array = arr });
    }

    // --- I/O primitives ---

    /// Write a framed message to the Klippy socket. A failed write may leave part
    /// of a frame behind, so it ends the connection; the reader then reconnects.
    fn writeFrame(self: *KlippyCtx, io: std.Io, payload: []const u8) !void {
        // Nothing is written yet, so an oversized request keeps the connection.
        if (payload.len >= framing.max_size) return error.FrameTooLarge;
        self.write_mutex.lockUncancelable(io);
        defer self.write_mutex.unlock(io);
        const stream = self.stream orelse return error.KlippyDisconnected;
        var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = write_timeout, .clock = .awake }) } };
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(deadline.io(), &wbuf);
        errdefer stream.shutdown(io, .both) catch {};
        framing.write(&w.interface, payload) catch return error.KlippyDisconnected;
        w.interface.flush() catch return error.KlippyDisconnected;
    }

    /// Read one framed payload (gpa-owned). Klippy task only.
    fn readFrame(self: *KlippyCtx) ![]u8 {
        const reader = if (self.reader) |*r| r else return error.KlippyDisconnected;
        const payload = try framing.readWithHint(self.gpa, &reader.interface, self.last_large_frame_cap);
        if (payload.len >= read_buffer_size) {
            const rounded = std.mem.alignForward(usize, payload.len, 64 * 1024);
            self.last_large_frame_cap = @min(rounded, 512 * 1024);
        }
        return payload;
    }

    fn nextId(self: *KlippyCtx, io: std.Io) u64 {
        self.pending_mutex.lockUncancelable(io);
        defer self.pending_mutex.unlock(io);
        self.next_id += 1;
        return self.next_id;
    }

    const CallOptions = struct {
        /// The Core lock the caller holds. It is dropped for the write and wait so
        /// the reader can dispatch pushes, and retaken before returning.
        release: ?*server_core.Core = null,
        timeout: std.Io.Timeout = .none,
        /// Params of the client request being served, or null. A Klippy error
        /// becomes its reply, with `error.UpstreamRequestFailed`.
        client: std.json.Value = .null,
        subscriber: ?Subscriber = null,
        /// Optional flag set to true once `writeFrame` succeeds.
        sent: ?*bool = null,
        /// When `want_raw` is set and the reply is non-falsy, allocate and return
        /// `{"result":<raw>}` as `RawReply.raw_wrapped` in a single copy.
        wrap_raw_http: bool = false,
    };

    /// Send request and wait for reply (result in `alloc`); passes turn once
    /// sent. `emergency_stop` writes to any open socket without a waiter or reply.
    fn call(
        self: *KlippyCtx,
        method: []const u8,
        params_json: []const u8,
        options: CallOptions,
        alloc: std.mem.Allocator,
    ) !std.json.Value {
        return switch (try self.callInner(method, params_json, options, false, alloc)) {
            .value => |v| v,
            .raw_json, .raw_wrapped, .raw_cached => unreachable,
        };
    }

    fn callRaw(
        self: *KlippyCtx,
        method: []const u8,
        params_json: []const u8,
        options: CallOptions,
        alloc: std.mem.Allocator,
    ) !jsonrpc.RawReply {
        return self.callInner(method, params_json, options, true, alloc);
    }

    fn callInner(
        self: *KlippyCtx,
        method: []const u8,
        params_json: []const u8,
        options: CallOptions,
        want_raw: bool,
        alloc: std.mem.Allocator,
    ) !jsonrpc.RawReply {
        const io = self.io orelse return error.KlippyDisconnected;
        const deadline = options.timeout.toDeadline(io);
        const started_ns = clock.monotonicNanos(io);
        const is_stop = std.mem.eql(u8, method, emergency_stop);
        const use_raw = want_raw;
        var waiter: Waiter = .{ .subscriber = options.subscriber, .want_raw = use_raw };
        var id: u64 = 0;
        const registered = registered: {
            self.pending_mutex.lockUncancelable(io);
            defer self.pending_mutex.unlock(io);
            self.next_id += 1;
            id = self.next_id;
            if (!self.connected.load(.acquire)) {
                // The socket may be open already, while Klippy starts.
                if (is_stop) break :registered false;
                return error.KlippyDisconnected;
            }
            const limit: usize = if (is_stop) max_pending_requests + reserved_stop_requests else max_pending_requests;
            if (self.pending.count() >= limit) {
                std.log.warn("klippy pending table full ({d}) for '{s}'", .{ self.pending.count(), method });
                if (is_stop) break :registered false;
                return error.KlippyRequestTimedOut;
            }
            self.pending.put(self.gpa, id, &waiter) catch |err| if (is_stop) break :registered false else return err;
            break :registered true;
        };
        defer {
            if (registered and !waiter.removed.load(.acquire)) {
                self.pending_mutex.lockUncancelable(io);
                _ = self.pending.remove(id);
                self.pending_mutex.unlock(io);
            }
            if (waiter.raw) |raw| self.gpa.free(raw);
            if (waiter.response) |response| response.deinit();
            noteKlippyLatency(io, method, id, started_ns);
        }

        var frame_buf: [512]u8 = undefined;
        var heap_frame: ?[]u8 = null;
        defer if (heap_frame) |f| alloc.free(f);
        const frame = formatRequestInto(&frame_buf, method, id, params_json) orelse blk: {
            const f = try formatRequest(alloc, method, id, params_json);
            heap_frame = f;
            break :blk f;
        };
        {
            if (options.release) |core| core.unlock(io);
            defer if (options.release) |core| core.lock(io);
            // A stop is sent even while the server shuts down.
            if (!is_stop) io.checkCancel() catch |err| {
                io.recancel();
                return err;
            };
            {
                // Canceled half way, it would close the socket all clients share.
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                try self.writeFrame(io, frame);
                if (options.sent) |flag| flag.* = true;
            }
            turn.pass();
            if (!registered or !turn.awaitsReply()) {
                return if (use_raw and !options.wrap_raw_http) .{ .raw_json = "\"ok\"" } else .{ .value = .{ .string = "ok" } };
            }
            waiter.sem.waitTimeout(io, deadline) catch |err| switch (err) {
                error.Timeout => {
                    std.log.warn("klippy request '{s}' timed out (id {d})", .{ method, id });
                    return error.KlippyRequestTimedOut;
                },
                // The session must end too, not start its next request.
                error.Canceled => {
                    io.recancel();
                    return error.Canceled;
                },
            };
            if (waiter.raw) |raw| {
                if (waiter.raw_is_falsy) return if (options.wrap_raw_http) .{ .value = .{ .string = "ok" } } else .{ .raw_json = "\"ok\"" };
                const result_slice = raw[waiter.raw_result_start..][0..waiter.raw_result_len];
                if (options.subscriber) |from| {
                    if (try filterRawSubscribeResult(alloc, result_slice, from.objects, options.wrap_raw_http, waiter.raw_cf_start, waiter.raw_cf_end)) |filtered| {
                        return if (options.wrap_raw_http) .{ .raw_wrapped = filtered } else .{ .raw_json = filtered };
                    }
                    // Fallback for escaped keys inside a subscribed object: DOM filter + stringify.
                    const parsed = try json_parse.parse(self.gpa, result_slice);
                    defer parsed.deinit();
                    var res_val = parsed.value;
                    if (res_val == .object) if (res_val.object.getPtr("status")) |status| {
                        status.* = try connections.filterStatus(parsed.arena.allocator(), from.objects, status.*, true);
                    };
                    var aw: std.Io.Writer.Allocating = .init(alloc);
                    errdefer aw.deinit();
                    if (options.wrap_raw_http) aw.writer.writeAll("{\"result\":") catch return error.OutOfMemory;
                    var jw: std.json.Stringify = .{ .writer = &aw.writer };
                    jw.write(jv.StringifyValue{ .value = res_val }) catch return error.OutOfMemory;
                    if (options.wrap_raw_http) aw.writer.writeByte('}') catch return error.OutOfMemory;
                    const out = try aw.toOwnedSlice();
                    return if (options.wrap_raw_http) .{ .raw_wrapped = out } else .{ .raw_json = out };
                }
                if (options.wrap_raw_http) {
                    const prefix = "{\"result\":";
                    const wrapped = try alloc.alloc(u8, prefix.len + result_slice.len + 1);
                    @memcpy(wrapped[0..prefix.len], prefix);
                    @memcpy(wrapped[prefix.len .. prefix.len + result_slice.len], result_slice);
                    wrapped[prefix.len + result_slice.len] = '}';
                    return .{ .raw_wrapped = wrapped };
                }
                return .{ .raw_json = try alloc.dupe(u8, result_slice) };
            }
            if (waiter.response) |response| {
                const result = response.value.object.get("result");
                if (result == null or response.value.object.contains("error")) {
                    const message = klippyErrorMessage(response.value);
                    return if (try jsonrpc.setErrorReply(alloc, options.client, .bad_request, message)) error.UpstreamRequestFailed else error.KlippyRequestFailed;
                }
                if (options.subscriber) |from| if (result.? == .object) if (result.?.object.getPtr("status")) |status| {
                    status.* = try connections.filterStatus(response.arena.allocator(), from.objects, status.*, true);
                };
                if (want_raw) {
                    if (isFalsy(result.?)) return if (options.wrap_raw_http) .{ .value = .{ .string = "ok" } } else .{ .raw_json = try alloc.dupe(u8, "\"ok\"") };
                    var aw: std.Io.Writer.Allocating = .init(alloc);
                    errdefer aw.deinit();
                    if (options.wrap_raw_http) aw.writer.writeAll("{\"result\":") catch return error.OutOfMemory;
                    var jw: std.json.Stringify = .{ .writer = &aw.writer };
                    jw.write(jv.StringifyValue{ .value = result.? }) catch return error.OutOfMemory;
                    if (options.wrap_raw_http) aw.writer.writeByte('}') catch return error.OutOfMemory;
                    const out = try aw.toOwnedSlice();
                    return if (options.wrap_raw_http) .{ .raw_wrapped = out } else .{ .raw_json = out };
                }
                return .{ .value = if (isFalsy(result.?)) .{ .string = "ok" } else try cloneValue(alloc, result.?) };
            }
            return if (waiter.failed) error.KlippyConnectionLost else error.OutOfMemory;
        }
    }

    /// Copy a pre-validated JSON tree (UTF-8 + unique keys from `json_parse.parse`/
    /// `filterStatus`), skipping re-validation; caller frees via `jv.free` or arena.
    fn cloneValue(alloc: std.mem.Allocator, val: std.json.Value) error{OutOfMemory}!std.json.Value {
        return switch (val) {
            .string => |s| .{ .string = try alloc.dupe(u8, s) },
            .integer, .float, .bool, .null => val,
            .number_string => |s| .{ .number_string = try alloc.dupe(u8, s) },
            .object => |obj| {
                var new_obj: std.json.ObjectMap = .empty;
                errdefer jv.free(alloc, .{ .object = new_obj });
                try new_obj.ensureTotalCapacity(alloc, obj.count());
                var it = obj.iterator();
                while (it.next()) |kv| {
                    const key = try alloc.dupe(u8, kv.key_ptr.*);
                    const value = cloneValue(alloc, kv.value_ptr.*) catch |err| {
                        alloc.free(key);
                        return err;
                    };
                    new_obj.putAssumeCapacityNoClobber(key, value);
                }
                return .{ .object = new_obj };
            },
            .array => |arr| {
                var new_arr: std.json.Array = .init(alloc);
                errdefer jv.free(alloc, .{ .array = new_arr });
                try new_arr.ensureTotalCapacity(arr.items.len);
                for (arr.items) |item| new_arr.appendAssumeCapacity(try cloneValue(alloc, item));
                return .{ .array = new_arr };
            },
        };
    }

    /// Log Klippy round-trips >= `slow_klippy_ms` (1 s, matching WS/REST);
    /// fast calls stay silent and timeouts are warned separately.
    fn noteKlippyLatency(io: std.Io, method: []const u8, id: u64, started_ns: u64) void {
        const elapsed_ms = clock.elapsedMs(io, started_ns);
        if (elapsed_ms >= slow_klippy_ms) std.log.warn("klippy request '{s}' (id {d}) took {d} ms", .{ method, id, elapsed_ms });
    }

    /// After a shutdown or an error Klipper prints nothing until it restarts,
    /// though print_stats keeps its last state. Under Core.
    pub fn isHalted(self: *const KlippyCtx) bool {
        return self.state == .shutdown or self.state == .@"error";
    }

    /// True when `filename` is the print already accepted. That stays true while
    /// the job is printing or paused, and for two seconds before print_stats
    /// moves, but not once Klipper halts. The `.gcode.3mf` archive name matches
    /// the extracted gcode.
    pub fn repeatPrint(self: *KlippyCtx, filename: []const u8) bool {
        const io = self.io orelse return false;
        if (self.isHalted()) return false;
        self.recent_print_mutex.lockUncancelable(io);
        defer self.recent_print_mutex.unlock(io);
        const recent = self.recent_print[0..self.recent_print_len];
        if (recent.len == 0) return false;
        const same = std.mem.eql(u8, recent, filename) or
            (std.ascii.endsWithIgnoreCase(filename, ".gcode.3mf") and filename.len > 4 and std.mem.eql(u8, recent, filename[0 .. filename.len - 4]));
        if (!same) return false;
        if (self.job_state) |state| if (state.isActive()) return true;
        if (self.recent_print_at == 0) return false;
        const now = clock.monotonicNanos(io);
        if (now -| self.recent_print_at > 2 * std.time.ns_per_s) {
            self.recent_print_len = 0;
            self.recent_print_at = 0;
            return false;
        }
        return true;
    }

    pub fn notePrint(self: *KlippyCtx, filename: []const u8) void {
        const stored = unicode_case.truncateUtf8(filename, self.recent_print.len);
        if (self.io) |io| {
            self.recent_print_mutex.lockUncancelable(io);
            defer self.recent_print_mutex.unlock(io);
            @memcpy(self.recent_print[0..stored.len], stored);
            self.recent_print_len = stored.len;
            self.recent_print_at = clock.monotonicNanos(io);
        } else {
            @memcpy(self.recent_print[0..stored.len], stored);
            self.recent_print_len = stored.len;
            self.recent_print_at = 0;
        }
    }

    /// Send a request from a handler that holds Core and return the result.
    /// Core is released while waiting (see `call`).
    pub fn request(self: *KlippyCtx, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        return self.requestFor(.null, self.bus.core, method, params, alloc);
    }

    /// Send a request on behalf of a client. `client` holds its params. `held` is Core
    /// when the caller holds it; it is released while waiting.
    pub fn requestFor(self: *KlippyCtx, client: std.json.Value, held: ?*server_core.Core, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        return self.requestForWithTimeout(client, held, method, params, .none, null, alloc);
    }

    /// Like `requestFor`, with a bounded wait for the reply after the frame is sent.
    /// When `sent` is non-null, it is set to true once `writeFrame` succeeds so
    /// callers can distinguish a slow executing request from a pre-send failure.
    pub fn requestForWithTimeout(self: *KlippyCtx, client: std.json.Value, held: ?*server_core.Core, method: []const u8, params: std.json.Value, timeout: std.Io.Timeout, sent: ?*bool, alloc: std.mem.Allocator) anyerror!std.json.Value {
        // Only a script needs Core here, so an emergency stop never waits for it.
        if (std.mem.eql(u8, method, "gcode/script")) {
            if (held != null) {
                try self.recordGcodeCommand(params);
            } else if (self.io) |io| {
                // The job queue joins its worker under Core.
                try self.bus.core.lockCancelable(io);
                defer self.bus.core.unlock(io);
                try self.recordGcodeCommand(params);
            }
        }
        const params_json = try serializeParams(alloc, params);
        defer if (params_json.len > 0) alloc.free(params_json);
        return self.call(method, params_json, .{ .release = held, .client = client, .timeout = timeout, .sent = sent }, alloc);
    }

    /// Like `requestFor`, but returns raw validated JSON bytes when available
    /// to avoid cloning and re-stringifying Klippy replies.
    pub fn requestRawFor(self: *KlippyCtx, client: std.json.Value, held: ?*server_core.Core, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
        return self.requestRawForInner(client, held, method, params, false, alloc);
    }

    /// Like `requestRawFor`, but returns `RawReply.raw_wrapped` (`{"result":...}`)
    /// for non-falsy raw replies so HTTP can respond without a second copy.
    pub fn requestRawWrappedFor(self: *KlippyCtx, client: std.json.Value, held: ?*server_core.Core, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
        return self.requestRawForInner(client, held, method, params, true, alloc);
    }

    fn requestRawForInner(self: *KlippyCtx, client: std.json.Value, held: ?*server_core.Core, method: []const u8, params: std.json.Value, wrap_raw_http: bool, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
        if (std.mem.eql(u8, method, "gcode/script")) {
            if (held != null) {
                try self.recordGcodeCommand(params);
            } else if (self.io) |io| {
                try self.bus.core.lockCancelable(io);
                defer self.bus.core.unlock(io);
                try self.recordGcodeCommand(params);
            }
        }
        const params_json = try serializeParams(alloc, params);
        defer if (params_json.len > 0) alloc.free(params_json);
        return self.callRaw(method, params_json, .{ .release = held, .client = client, .wrap_raw_http = wrap_raw_http }, alloc);
    }

    /// Agent registration runs under Core and drops it for the Klippy RPC.
    pub fn addAgentMethod(self: *KlippyCtx, io: std.Io, name: []const u8, owner: u64, alloc: std.mem.Allocator) !void {
        for (self.remote_methods) |builtin| if (std.mem.eql(u8, name, builtin)) return error.AgentMethodDuplicate;
        if (std.mem.eql(u8, name, "process_status_update") or std.mem.eql(u8, name, "process_gcode_response")) return error.AgentMethodDuplicate;
        const connected = blk: {
            self.agent_methods_mutex.lockUncancelable(io);
            defer self.agent_methods_mutex.unlock(io);
            if (self.agent_methods.contains(name)) return error.AgentMethodDuplicate;
            if (self.agent_methods.count() >= max_agent_methods) return error.AgentCapacity;
            const owned = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(owned);
            try self.agent_methods.put(self.gpa, owned, owner);
            break :blk self.connected.load(.acquire);
        };
        if (!connected) return;
        errdefer self.removeAgentMethod(io, name, owner);
        const params = try std.json.Stringify.valueAlloc(alloc, .{ .response_template = .{ .method = name }, .remote_method = name }, .{});
        defer alloc.free(params);
        _ = try self.call("register_remote_method", params, .{ .release = self.bus.core, .timeout = internal_timeout }, alloc);
    }

    pub fn removeAgentMethod(self: *KlippyCtx, io: std.Io, name: []const u8, owner: u64) void {
        self.agent_methods_mutex.lockUncancelable(io);
        defer self.agent_methods_mutex.unlock(io);
        if (self.agent_methods.get(name)) |id| if (id == owner) {
            const removed = self.agent_methods.fetchRemove(name).?;
            self.gpa.free(removed.key);
        };
    }

    /// `request` for callers that do NOT hold Core (off-Core proxies, the job
    /// queue worker).
    pub fn requestOffCore(self: *KlippyCtx, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        return self.requestFor(.null, null, method, params, alloc);
    }

    /// Internal off-Core requests do not add housekeeping scripts to command history.
    pub fn requestQuiet(self: *KlippyCtx, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) !std.json.Value {
        const encoded = try serializeParams(alloc, params);
        defer if (encoded.len != 0) alloc.free(encoded);
        return self.call(method, encoded, .{ .timeout = internal_timeout }, alloc);
    }

    /// Store the non-empty script of a `gcode/script` request as a gcode store command
    /// (klippy_connection.py `gcode_received`), unless Klippy is disconnected.
    /// Core held: the store is read under Core.
    fn recordGcodeCommand(self: *KlippyCtx, params: std.json.Value) !void {
        if (!self.isConnected() or params != .object) return;
        const ts = self.temp_store orelse return;
        const io = self.io orelse return;
        const script = params.object.get("script") orelse return;
        if (script == .string) try ts.pushGcodeCommand(script.string, clock.wallSeconds(io));
    }

    /// Replace a client's subscription, resubscribe Klippy to the aggregate
    /// (off Core, serialized, 20 s Moonraker bound), and return its requested
    /// fields. Updates wait for `releaseUpdatesFor`; failure clears its sub.
    pub fn subscribe(self: *KlippyCtx, client: std.json.Value, conn: *connections.Connection, objects: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        const io = self.io orelse return error.KlippyDisconnected;
        try self.subscribe_mutex.lock(io);
        defer self.subscribe_mutex.unlock(io);
        if (!self.isConnected()) return error.KlippyDisconnected;
        errdefer self.bus.conns.clearSubscriptions(io, conn);
        self.bus.conns.dropUpdates(io, conn);
        // Klipper's answer to objects or fields of another type.
        self.bus.conns.replaceSubscriptions(io, conn, objects) catch |err| return switch (err) {
            error.InvalidParams => error_text.fail(error.InvalidParams, "Invalid argument", .{}),
            else => |e| e,
        };
        const params_json = try self.buildSubscribeParams(io, alloc);
        defer alloc.free(params_json);
        return self.call("objects/subscribe", params_json, .{ .timeout = internal_timeout, .client = client, .subscriber = .{ .connection_id = conn.id, .objects = objects.object } }, alloc);
    }

    /// Like `subscribe`, serializing the filtered response directly to JSON bytes
    /// without cloning the entire status AST a second time into `alloc`.
    pub fn subscribeRaw(self: *KlippyCtx, client: std.json.Value, conn: *connections.Connection, objects: std.json.Value, alloc: std.mem.Allocator) anyerror![]const u8 {
        const io = self.io orelse return error.KlippyDisconnected;
        try self.subscribe_mutex.lock(io);
        defer self.subscribe_mutex.unlock(io);
        if (!self.isConnected()) return error.KlippyDisconnected;
        errdefer self.bus.conns.clearSubscriptions(io, conn);
        self.bus.conns.dropUpdates(io, conn);
        self.bus.conns.replaceSubscriptions(io, conn, objects) catch |err| return switch (err) {
            error.InvalidParams => error_text.fail(error.InvalidParams, "Invalid argument", .{}),
            else => |e| e,
        };
        const params_json = try self.buildSubscribeParams(io, alloc);
        defer alloc.free(params_json);
        return switch (try self.callInner("objects/subscribe", params_json, .{ .timeout = internal_timeout, .client = client, .subscriber = .{ .connection_id = conn.id, .objects = objects.object } }, true, alloc)) {
            .raw_json, .raw_wrapped => |s| s,
            .raw_cached => unreachable,
            .value => |v| std.json.Stringify.valueAlloc(alloc, jv.StringifyValue{ .value = v }, .{}),
        };
    }

    /// Resubscribe after an internal component adds objects. Caller is off Core.
    pub fn refreshSubscriptions(self: *KlippyCtx, alloc: std.mem.Allocator) !void {
        const io = self.io orelse return error.KlippyDisconnected;
        try self.subscribe_mutex.lock(io);
        defer self.subscribe_mutex.unlock(io);
        const params = try self.buildSubscribeParams(io, alloc);
        defer alloc.free(params);
        _ = try self.call("objects/subscribe", params, .{ .timeout = internal_timeout, .subscriber = .{} }, alloc);
    }

    /// Send a request without waiting for its response. Used for Feather
    /// replies from inside the reader, where waiting would deadlock.
    pub fn postMethod(self: *KlippyCtx, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) !void {
        const io = self.io orelse return error.KlippyDisconnected;
        const params_json = try serializeParams(alloc, params);
        defer if (params_json.len > 0) alloc.free(params_json);
        var frame_buf: [512]u8 = undefined;
        var heap_frame: ?[]u8 = null;
        defer if (heap_frame) |f| alloc.free(f);
        const id = self.nextId(io);
        const frame = formatRequestInto(&frame_buf, method, id, params_json) orelse blk: {
            const f = try formatRequest(alloc, method, id, params_json);
            heap_frame = f;
            break :blk f;
        };
        try self.writeFrame(io, frame);
    }

    /// Publish ready only after the RPC gate opens; initial subscribers still
    /// see the internal ready state. `klippy_connected` includes startup and
    /// shutdown, matching Moonraker's open-socket semantics. Caller holds Core:
    /// handlers read `state` and `server_info` under it.
    fn setState(self: *KlippyCtx, new_state: State) bool {
        const changed = self.state != new_state;
        // Log only real state transitions (avoid handshake re-publish spam;
        // logs `disconnected` once per drop, never per reconnect retry).
        if (changed) std.log.info("klippy state {s} -> {s}", .{ @tagName(self.state), @tagName(new_state) });
        self.state = new_state;
        if (new_state == .disconnected) self.state_message_len = 0;
        if (self.server_info) |info| {
            if (self.io) |io| info.state_mutex.lockUncancelable(io);
            defer if (self.io) |io| info.state_mutex.unlock(io);
            info.klippy_connected = new_state != .disconnected;
            if (new_state == .disconnected) info.missing_requirements = .empty;
            info.klippy_state = if (new_state == .ready and !self.isConnected()) "startup" else @tagName(new_state);
        }
        return changed;
    }

    // --- Moonraker server events (Core held) ---

    /// `server:klippy_disconnect`: notify clients, mark the active job errored
    /// and finish it as `klippy_disconnect`.
    fn disconnectedLocked(self: *KlippyCtx, io: std.Io) void {
        _ = self.setState(.disconnected);
        // Clients subscribe again after notify_klippy_ready.
        self.bus.conns.clearSubscriptions(io, null);
        self.status_digests.clearAndFree(self.gpa);
        if (self.on_state) |callback| if (self.event_ctx) |ctx| callback(ctx, io, .disconnected);
        self.bus.emitLocked(io, notify.names.klippy_disconnected, .null) catch |err|
            std.log.warn("klippy_disconnected notification failed: {s}", .{@errorName(err)});
        if (self.job_state) |js| {
            js.handleDisconnect();
            if (self.history) |h| h.handleKlippyDisconnect(js.getLastStats());
        }
    }

    /// `server:klippy_shutdown`: notify clients and finish the active job as
    /// `klippy_shutdown`.
    fn shutdownLocked(self: *KlippyCtx, io: std.Io) void {
        if (self.on_state) |callback| if (self.event_ctx) |ctx| callback(ctx, io, .shutdown);
        self.bus.emitLocked(io, notify.names.klippy_shutdown, .null) catch |err|
            std.log.warn("klippy_shutdown notification failed: {s}", .{@errorName(err)});
        if (self.history) |h| {
            if (self.job_state) |js| h.handleKlippyShutdown(js.getLastStats());
        }
    }
};

// ===========================================================================
// Test helpers
// ===========================================================================

const tmp_path = @import("../testutil/tmp_path.zig");

// NullBus must not be moved after init (contains self-referential pointers).
const NullBus = struct {
    core: server_core.Core,
    conns_obj: @import("../server/connections.zig").Connections,
    bus: notify.NotifyBus,

    /// Heap-allocated so internal pointers (bus → conns_obj) stay valid
    /// after the struct leaves this function's stack frame.
    fn init(alloc: std.mem.Allocator) !*NullBus {
        const nb = try alloc.create(NullBus);
        errdefer alloc.destroy(nb);
        nb.core = server_core.Core.init();
        nb.conns_obj = @import("../server/connections.zig").Connections.init(alloc, &nb.core);
        nb.bus = notify.NotifyBus.init(&nb.core, &nb.conns_obj);
        return nb;
    }

    fn deinit(self: *NullBus, alloc: std.mem.Allocator) void {
        self.conns_obj.list.deinit(self.conns_obj.alloc);
        alloc.destroy(self);
    }
};

/// `name` inside `tmp`, relative to the cwd (short enough for `sun_path`).
fn tmpSocketPath(buf: []u8, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return tmp_path.path(buf, tmp, name);
}

/// Counts notification frames containing `needle` written to one connection.
const NotifyCounter = struct {
    needle: []const u8,
    count: std.atomic.Value(u32) = .init(0),
    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *NotifyCounter = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, bytes, self.needle) != null) _ = self.count.fetchAdd(1, .monotonic);
    }
};

// ===========================================================================
// Tests: context lifecycle and subscriptions
// ===========================================================================

test "KlippyCtx.init: starts disconnected" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    try std.testing.expect(!ctx.isConnected());
    try std.testing.expectEqual(State.disconnected, ctx.state);
}

test "concurrent failures each answer their own client" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const peer = try listener.accept(io);
    defer peer.close(io);
    ctx.connected.store(true, .release);
    const Client = struct {
        /// Copies the reply text into `buf`, which outlives the request arena.
        fn run(k: *KlippyCtx, method: []const u8, buf: []u8) ![]const u8 {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var params: std.json.ObjectMap = .empty;
            try params.put(a, jsonrpc.method_key, .null);
            const client: std.json.Value = .{ .object = params };
            _ = k.requestFor(client, null, method, .null, a) catch |err| return std.mem.print(buf, "{s}", .{(try jsonrpc.errorReply(err, client, a)).message});
            return error.TestUnexpectedResult;
        }
    };
    var bufs: [2][64]u8 = undefined;
    var first = try io.concurrent(Client.run, .{ &ctx, "first", &bufs[0] });
    defer _ = first.cancel(io) catch "";
    var second = try io.concurrent(Client.run, .{ &ctx, "second", &bufs[1] });
    defer _ = second.cancel(io) catch "";
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var buffer: [1024]u8 = undefined;
    var reader = peer.reader(deadline.io(), &buffer);
    // Read both requests first, so both clients are waiting when they fail.
    var replies: [2][128]u8 = undefined;
    var frames: [2][]const u8 = undefined;
    for (&replies, &frames) |*reply, *frame| {
        const payload = try framing.read(std.testing.allocator, &reader.interface);
        defer std.testing.allocator.free(payload);
        const request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        defer request.deinit();
        frame.* = try std.mem.print(reply, "{{\"id\":\"{s}\",\"error\":{{\"message\":\"{s} failed\"}}}}", .{ request.value.object.get("id").?.string, request.value.object.get("method").?.string });
    }
    for (frames) |frame| try ctx.dispatchFrame(io, frame);
    try std.testing.expectEqualStrings("first failed", try first.await(io));
    try std.testing.expectEqualStrings("second failed", try second.await(io));
}

test "repeatPrint/notePrint: concurrent starts never tear the recent-print entry" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const alloc = std.testing.allocator;
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
    defer conns.deinit(io);
    var bus = @import("../server/notify.zig").NotifyBus.init(&core, &conns);
    var ctx = try KlippyCtx.init(alloc, &bus);
    defer ctx.deinit();
    ctx.io = io;
    const Worker = struct {
        ctx: *KlippyCtx,
        names: []const []const u8,
        bad: *std.atomic.Value(bool),
        fn run(self: *@This(), task_io: std.Io) void {
            var i: usize = 0;
            while (i < 2000) : (i += 1) {
                const name = self.names[i % self.names.len];
                self.ctx.notePrint(name);
                if (self.ctx.repeatPrint(name)) {
                    self.ctx.recent_print_mutex.lockUncancelable(task_io);
                    defer self.ctx.recent_print_mutex.unlock(task_io);
                    const stored = self.ctx.recent_print[0..self.ctx.recent_print_len];
                    if (!std.unicode.utf8ValidateSlice(stored)) self.bad.store(true, .release);
                }
            }
        }
    };
    const names = [_][]const u8{ "a.gcode", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.gcode", "b.gcode.3mf", "c.gcode" };
    var bad = std.atomic.Value(bool).init(false);
    const workers = 4;
    var ws: [workers]Worker = undefined;
    for (&ws) |*w| w.* = .{ .ctx = &ctx, .names = &names, .bad = &bad };
    var futs: [workers]@TypeOf(io.async(Worker.run, .{ &ws[0], io })) = undefined;
    for (&futs, 0..) |*f, i| f.* = try io.concurrent(Worker.run, .{ &ws[i], io });
    for (&futs) |*f| f.await(io);
    try std.testing.expect(!bad.load(.acquire));
    ctx.notePrint("final.gcode");
    try std.testing.expect(ctx.repeatPrint("final.gcode"));
    try std.testing.expect(!ctx.repeatPrint("other.gcode"));
    // A halted Klipper does not print: the next start is a new request.
    for ([_]State{ .shutdown, .@"error" }) |state| {
        ctx.state = state;
        try std.testing.expect(!ctx.repeatPrint("final.gcode"));
    }
    ctx.state = .ready;
    try std.testing.expect(ctx.repeatPrint("final.gcode"));
}

test "KlippyCtx notePrint truncates on a UTF-8 boundary" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    var name_buf: [300]u8 = undefined;
    @memset(name_buf[0..254], 'a');
    @memcpy(name_buf[254..257], "\u{20ac}");
    @memcpy(name_buf[257..264], "b.gcode");
    ctx.notePrint(name_buf[0..264]);
    const stored = ctx.recent_print[0..ctx.recent_print_len];
    try std.testing.expect(std.unicode.utf8ValidateSlice(stored));
    try std.testing.expectEqual(@as(usize, 254), stored.len);
}

test "buildSubscribeParams: base set, deduped extras and response_template" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.io = std.testing.io;

    try ctx.addSubscriptionObject("extruder");
    try ctx.addSubscriptionObject("extruder");
    try ctx.addSubscriptionObject("heater_bed");
    try ctx.addSubscriptionObject("print_stats");

    const raw = try ctx.buildSubscribeParams(std.testing.io, alloc);
    defer alloc.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    const objects = parsed.value.object.get("objects").?.object;
    try std.testing.expectEqual(@as(usize, 5), objects.count());
    for ([_][]const u8{ "webhooks", "toolhead", "print_stats", "extruder", "heater_bed" }) |name| {
        try std.testing.expect(objects.get(name).? == .null);
    }
    try std.testing.expectEqualStrings("process_status_update", parsed.value.object.get("response_template").?.object.get("method").?.string);
}

test "buildSubscribeParams: extras sorted, bytes replay identically" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.io = std.testing.io;
    for ([_][]const u8{ "zeta", "alpha", "mid", "beta" }) |n| try ctx.addSubscriptionObject(n);
    const raw1 = try ctx.buildSubscribeParams(std.testing.io, alloc);
    defer alloc.free(raw1);
    const raw2 = try ctx.buildSubscribeParams(std.testing.io, alloc);
    defer alloc.free(raw2);
    try std.testing.expectEqualStrings(raw1, raw2);
    const ia = std.mem.find(u8, raw1, "\"alpha\"").?;
    const ib = std.mem.find(u8, raw1, "\"beta\"").?;
    const im = std.mem.find(u8, raw1, "\"mid\"").?;
    const iz = std.mem.find(u8, raw1, "\"zeta\"").?;
    try std.testing.expect(ia < ib and ib < im and im < iz);
}

test "addSubscriptionObject escapes client names and bounds the set" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.io = std.testing.io;

    const hostile = "x\":null},\"response_template\":{\"method\":\"evil";
    try ctx.addSubscriptionObject(hostile);
    try ctx.addSubscriptionObject("back\\slash\n");
    const raw = try ctx.buildSubscribeParams(std.testing.io, alloc);
    defer alloc.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    const objects = parsed.value.object.get("objects").?.object;
    try std.testing.expect(objects.contains(hostile));
    try std.testing.expect(objects.contains("back\\slash\n"));
    try std.testing.expectEqualStrings("process_status_update", parsed.value.object.get("response_template").?.object.get("method").?.string);

    const long: [max_sub_object_name_len + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidParams, ctx.addSubscriptionObject(&long));
    var buf: [16]u8 = undefined;
    var i: usize = ctx.extra_sub_objects.count();
    while (i < max_sub_objects) : (i += 1) {
        try ctx.addSubscriptionObject(try std.mem.print(&buf, "obj{d}", .{i}));
    }
    try std.testing.expectError(error.TooManyObjects, ctx.addSubscriptionObject("one_more"));
    // Already-present names stay accepted when the set is full.
    try ctx.addSubscriptionObject("obj5");
}

test "fuzz addSubscriptionObject + buildSubscribeParams: valid JSON, names round-trip" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            const nb = try NullBus.init(alloc);
            defer nb.deinit(alloc);
            var ctx = try KlippyCtx.init(alloc, &nb.bus);
            defer ctx.deinit();
            ctx.io = std.testing.io;
            var name: [12]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            // Client names come from parsed JSON keys, so they are valid UTF-8.
            if (!std.unicode.utf8ValidateSlice(&name)) return;
            try ctx.addSubscriptionObject(&name);
            const j = try ctx.buildSubscribeParams(std.testing.io, alloc);
            defer alloc.free(j);
            const p = try std.json.parseFromSlice(std.json.Value, alloc, j, .{});
            defer p.deinit();
            try std.testing.expect(p.value.object.get("objects").?.object.contains(&name));
        }
    }.run, .{});
}

test "KlippyCtx.nextId: monotonic" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    try std.testing.expectEqual(@as(u64, 1), ctx.nextId(std.testing.io));
    try std.testing.expectEqual(@as(u64, 2), ctx.nextId(std.testing.io));
}

// ===========================================================================
// Tests: builders and parsing
// ===========================================================================

test "formatRequest: string id and params" {
    const alloc = std.testing.allocator;
    const got = try formatRequest(alloc, "objects/list", 1, "[\"gcode\"]");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"objects/list\",\"id\":\"1\",\"params\":[\"gcode\"]}", got);
    const empty = try formatRequest(alloc, "info", 42, "");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"info\",\"id\":\"42\",\"params\":{}}", empty);
}

test "fuzz formatRequest: valid JSON for any JSON params and id" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            var raw: [8]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            const id = std.mem.readInt(u64, &raw, .little);
            const params = [_][]const u8{ "", "{}", "[1,2]", "{\"a\":\"\\\"\"}", "null" };
            const got = try formatRequest(alloc, "gcode/script", id, params[raw[0] % params.len]);
            defer alloc.free(got);
            const p = try std.json.parseFromSlice(std.json.Value, alloc, got, .{});
            defer p.deinit();
            try std.testing.expect(frameIdMatches(alloc, got, id));
        }
    }.run, .{});
}

test "collectHeaterNames reads sensors and ignores null monitors" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"eventtime":1,"status":{"heaters":{"available_sensors":["extruder","heater_bed","temperature_sensor weightValue"],"available_monitors":null}}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    var sensors: std.ArrayList([]const u8) = .empty;
    defer sensors.deinit(alloc);
    var monitors: std.ArrayList([]const u8) = .empty;
    defer monitors.deinit(alloc);
    try collectHeaterNames(parsed.value, "available_sensors", alloc, &sensors);
    try collectHeaterNames(parsed.value, "available_monitors", alloc, &monitors);
    try std.testing.expectEqual(@as(usize, 3), sensors.items.len);
    try std.testing.expectEqualStrings("temperature_sensor weightValue", sensors.items[2]);
    try std.testing.expectEqual(@as(usize, 0), monitors.items.len);
}

test "frameIdMatches does not accept a longer id" {
    const a = std.testing.allocator;
    try std.testing.expect(frameIdMatches(a, "{\"id\":\"12\",\"result\":1}", 12));
    try std.testing.expect(!frameIdMatches(a, "{\"id\":\"12\",\"result\":1}", 1));
    try std.testing.expect(frameIdMatches(a, "{\"id\" : \"12\",\"result\":1}", 12));
    try std.testing.expect(!frameIdMatches(a, "{\"result\":{\"id\":\"12\"}}", 12));
    try std.testing.expect(!frameIdMatches(a, "{\"id\":12}", 12));
}

test "fuzz frameIdMatches reads only the root JSON string id" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const a = std.testing.allocator;
            const id = smith.valueRangeAtMostWithHash(u64, 0, std.math.maxInt(u64), 0);
            const root = try a.print("{{\"id\" : \"{d}\"}}", .{id});
            defer a.free(root);
            try std.testing.expect(frameIdMatches(a, root, id));
            const nested = try a.print("{{\"params\":{{\"id\":\"{d}\"}}}}", .{id});
            defer a.free(nested);
            try std.testing.expect(!frameIdMatches(a, nested, id));
        }
    }.run, .{});
}

test "parseKlippyState maps every Klippy state" {
    const cases = [_]struct { json: []const u8, state: ?State }{
        .{ .json = "{\"state\":\"disconnected\"}", .state = .disconnected },
        .{ .json = "{\"state\":\"ready\"}", .state = .ready },
        .{ .json = "{\"state\":\"startup\"}", .state = .startup },
        .{ .json = "{\"state\":\"shutdown\"}", .state = .shutdown },
        .{ .json = "{\"state\":\"error\"}", .state = .@"error" },
        .{ .json = "{\"state\":\"bogus\"}", .state = null },
        .{ .json = "{\"state\":1}", .state = null },
        .{ .json = "{}", .state = null },
        .{ .json = "\"ready\"", .state = null },
    };
    for (cases) |c| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, c.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(c.state, parseKlippyState(parsed.value));
    }
}

test "fuzz parseKlippyState: never crashes on arbitrary JSON" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var json_bytes: [256]u8 = undefined;
            smith.bytesWithHash(&json_bytes, 0);
            const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, &json_bytes, .{}) catch return;
            defer parsed.deinit();
            _ = parseKlippyState(parsed.value);
        }
    }.run, .{});
}

test "parseKlippyResult copies strings (no use-after-free on the freed payload)" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const payload = try a.dupe(u8, "{\"result\":{\"msg\":\"hello world\",\"state\":\"ready\"}}");
    defer a.free(payload);
    const result = try parseKlippyResult(arena.allocator(), payload);
    @memset(payload, 'X'); // would corrupt an aliasing result
    try std.testing.expectEqualStrings("hello world", result.object.get("msg").?.string);
    try std.testing.expectEqualStrings("ready", result.object.get("state").?.string);
}

test "Klippy frames reject values deeper than the serialization bound" {
    const depth = jv.max_value_depth + 1;
    const nested = @as([depth]u8, @splat('[')) ++ "0" ++ @as([depth]u8, @splat(']'));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidFrame, parseKlippyResult(arena.allocator(), "{\"result\":" ++ nested ++ "}"));
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidFrame, ctx.dispatchFrame(std.testing.io, "{\"method\":\"process_gcode_response\",\"params\":" ++ nested ++ "}"));
}

test "serializeParams rejects pathologically deep params (guards the Stringify nesting stack)" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var v: std.json.Value = .{ .integer = 1 };
    for (0..400) |_| {
        var arr: std.json.Array = .init(al);
        try arr.append(v);
        v = .{ .array = arr };
    }
    try std.testing.expectError(error.InvalidParams, serializeParams(al, v));
    var o: std.json.ObjectMap = .empty;
    try o.put(al, "x", .{ .integer = 1 });
    try std.testing.expectEqualStrings("{\"x\":1}", try serializeParams(al, .{ .object = o }));
}

// ===========================================================================
// Tests: state and dispatch
// ===========================================================================

test "setState mirrors Moonraker klippy_connected and klippy_state" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    var info: methods.ServerInfo = .{};
    ctx.server_info = &info;

    try std.testing.expect(ctx.setState(.shutdown));
    try std.testing.expect(!ctx.setState(.shutdown));
    try std.testing.expect(info.klippy_connected);
    try std.testing.expectEqualStrings("shutdown", info.klippy_state);
    try std.testing.expect(ctx.setState(.@"error"));
    try std.testing.expectEqualStrings("error", info.klippy_state);
    try std.testing.expect(ctx.setState(.disconnected));
    try std.testing.expect(!info.klippy_connected);
    try std.testing.expect(ctx.setState(.ready));
    try std.testing.expectEqual(State.ready, ctx.state);
    try std.testing.expect(info.klippy_connected);
    try std.testing.expectEqualStrings("startup", info.klippy_state);
    ctx.connected.store(true, .release);
    try std.testing.expect(!ctx.setState(.ready));
    try std.testing.expectEqualStrings("ready", info.klippy_state);
}

test "Klippy's state message follows info results and webhooks and ends with the connection" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    ctx.applyInfo(.@"error", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"state_message\":\"Option 'x' is not valid\"}", .{}));
    try std.testing.expectEqual(State.@"error", ctx.state);
    try std.testing.expectEqualStrings("Option 'x' is not valid", ctx.state_message[0..ctx.state_message_len]);
    const pushed = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"webhooks\":{\"state\":\"shutdown\",\"state_message\":\"Timer too close\"}}", .{});
    try ctx.applyStatus(std.testing.io, pushed, .{ .float = 0 }, null);
    try std.testing.expectEqualStrings("Timer too close", ctx.state_message[0..ctx.state_message_len]);
    for ([_]std.json.Value{ .null, .{ .object = .empty }, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"state_message\":7}", .{}) }) |source| ctx.noteStateMessage(source);
    try std.testing.expectEqualStrings("Timer too close", ctx.state_message[0..ctx.state_message_len]);
    _ = ctx.setState(.disconnected);
    try std.testing.expectEqual(@as(usize, 0), ctx.state_message_len);
}

test "fuzz noteStateMessage and applyInfo keep a valid UTF-8 prefix that fits" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const nb = try NullBus.init(std.testing.allocator);
            defer nb.deinit(std.testing.allocator);
            var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
            defer ctx.deinit();
            var buf: [1200]u8 = undefined;
            const text = buf[0..smith.valueRangeAtMostWithHash(u16, 0, buf.len, 0)];
            smith.bytesWithHash(text, 1);
            var result: std.json.ObjectMap = .empty;
            defer result.deinit(std.testing.allocator);
            try result.put(std.testing.allocator, "state_message", .{ .string = text });
            ctx.applyInfo(.shutdown, .{ .object = result });
            const kept = ctx.state_message[0..ctx.state_message_len];
            try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
            try std.testing.expect(std.mem.startsWith(u8, text, kept));
        }
    }.run, .{});
}

test "fuzz state publication never exposes ready before the proxy gate opens" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const nb = try NullBus.init(std.testing.allocator);
            defer nb.deinit(std.testing.allocator);
            var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
            defer ctx.deinit();
            var info: methods.ServerInfo = .{};
            ctx.server_info = &info;
            const states = std.enums.values(State);
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (bytes) |byte| {
                ctx.connected.store(byte & 1 != 0, .release);
                const state = states[byte % states.len];
                const changed = ctx.state != state;
                try std.testing.expectEqual(changed, ctx.setState(state));
                try std.testing.expectEqual(state, ctx.state);
                try std.testing.expectEqual(state != .disconnected, info.klippy_connected);
                if (std.mem.eql(u8, info.klippy_state, "ready")) try std.testing.expect(ctx.isConnected());
                if (state == .ready and !ctx.isConnected()) try std.testing.expectEqualStrings("startup", info.klippy_state);
            }
        }
    }.run, .{});
}

fn statusParams(a: std.mem.Allocator, webhooks_state: []const u8) !std.json.Value {
    var sd: std.json.ObjectMap = .empty;
    var wh: std.json.ObjectMap = .empty;
    try wh.put(a, "state", .{ .string = webhooks_state });
    try sd.put(a, "webhooks", .{ .object = wh });
    var pobj: std.json.ObjectMap = .empty;
    try pobj.put(a, "eventtime", .{ .float = 0.0 });
    try pobj.put(a, "status", .{ .object = sd });
    return .{ .object = pobj };
}

test "processStatusUpdate: live shutdown sets state and emits once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    const io = std.testing.io;
    var counter = NotifyCounter{ .needle = "notify_klippy_shutdown" };
    const conn = try nb.conns_obj.add(io, false);
    nb.conns_obj.attachWriter(io, conn, &counter, NotifyCounter.write);

    _ = ctx.setState(.ready);
    ctx.connected.store(true, .release);
    const params = try statusParams(a, "shutdown");
    try ctx.processStatusUpdate(io, params);
    try ctx.processStatusUpdate(io, params);
    try std.testing.expectEqual(State.shutdown, ctx.state);
    try std.testing.expectEqual(@as(u32, 1), counter.count.load(.monotonic));

    try ctx.processStatusUpdate(io, try statusParams(a, "ready"));
    try std.testing.expectEqual(State.ready, ctx.state);
}

test "Klippy component hooks see initial status, pushes, state and gcode" {
    const Capture = struct {
        status_count: usize = 0,
        startup_count: usize = 0,
        shutdown_count: usize = 0,
        disconnected_count: usize = 0,
        gcode_count: usize = 0,
        fn state(raw: *anyopaque, _: std.Io, value: State) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value == .startup) self.startup_count += 1;
            if (value == .shutdown) self.shutdown_count += 1;
            if (value == .disconnected) self.disconnected_count += 1;
        }
        fn status(raw: *anyopaque, _: std.Io, value: std.json.Value, time: std.json.Value) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(value == .object);
            std.debug.assert(time == .float);
            self.status_count += 1;
        }
        fn gcode(raw: *anyopaque, _: std.Io, value: std.json.Value) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(value == .object);
            self.gcode_count += 1;
        }
    };
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    var capture = Capture{};
    ctx.event_ctx = &capture;
    ctx.on_state = Capture.state;
    ctx.on_status = Capture.status;
    ctx.on_gcode = Capture.gcode;
    ctx.bus.core.run(std.testing.io, KlippyCtx.streamStartedLocked, .{ &ctx, std.testing.io });
    ctx.seedSubscribedStatus(std.testing.io, "{\"result\":{\"status\":{\"toolhead\":{\"position\":[0,0,0,2]}},\"eventtime\":1.5}}");
    _ = ctx.setState(.ready);
    ctx.connected.store(true, .release);
    const params = try statusParams(a, "shutdown");
    try ctx.processStatusUpdate(std.testing.io, params);
    try ctx.processStatusUpdate(std.testing.io, params);
    try ctx.dispatchRemoteMethod(std.testing.io, "process_gcode_response", try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"params\":{\"response\":\"ok\"}}", .{}));
    ctx.disconnectedLocked(std.testing.io);
    try std.testing.expectEqual(State.disconnected, ctx.state);
    try std.testing.expectEqual(@as(usize, 3), capture.status_count);
    try std.testing.expectEqual(@as(usize, 1), capture.startup_count);
    try std.testing.expectEqual(@as(usize, 1), capture.shutdown_count);
    try std.testing.expectEqual(@as(usize, 1), capture.disconnected_count);
    try std.testing.expectEqual(@as(usize, 1), capture.gcode_count);
}

test "gcode scripts and responses enter the gcode store like data_store.py" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    var store = try @import("data_store.zig").DataStoreCtx.init(std.testing.allocator);
    defer store.deinit();
    const io = std.testing.io;
    ctx.io = io;
    ctx.temp_store = &store;

    var params: std.json.ObjectMap = .empty;
    try params.put(a, "script", .{ .string = "G28" });
    // A script that Klippy cannot receive is not history.
    try std.testing.expectError(error.KlippyDisconnected, ctx.requestOffCore("gcode/script", .{ .object = params }, a));
    ctx.connected.store(true, .release);
    try ctx.recordGcodeCommand(.{ .object = params });
    // Blank scripts and other methods are not stored.
    var blank: std.json.ObjectMap = .empty;
    try blank.put(a, "script", .{ .string = "  " });
    try ctx.recordGcodeCommand(.{ .object = blank });
    var resp: std.json.ObjectMap = .empty;
    try resp.put(a, "response", .{ .string = "ok" });
    try ctx.emitGcodeResponse(io, .{ .object = resp });

    const stored = &store.gcode_ring.entries;
    try std.testing.expectEqual(@as(usize, 2), stored.len);
    try std.testing.expectEqualStrings("G28", stored.at(0).message);
    try std.testing.expectEqual(.command, stored.at(0).type);
    try std.testing.expectEqualStrings("ok", stored.at(1).message);
    try std.testing.expectEqual(.response, stored.at(1).type);
}

test "processStatusUpdate: malformed params return early" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    const io = std.testing.io;

    var arr = std.json.Array.init(a);
    try arr.append(.{ .float = 0.0 });
    try arr.append(.{ .string = "not-an-object" });
    try ctx.processStatusUpdate(io, .{ .array = arr });
    try ctx.processStatusUpdate(io, .{ .object = .empty });
    try ctx.processStatusUpdate(io, try statusParams(a, "bogus"));
    try std.testing.expectEqual(State.disconnected, ctx.state);
}

// Capturing connection sink: records the last notification bytes written.
const GcodeCapture = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,
    count: usize = 0,
    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *GcodeCapture = @ptrCast(@alignCast(ctx));
        const n = @min(bytes.len, self.buf.len);
        @memcpy(self.buf[0..n], bytes[0..n]);
        self.len = n;
        self.count += 1;
    }
    fn slice(self: *const GcodeCapture) []const u8 {
        return self.buf[0..self.len];
    }
};

test "Klippy status changes reach each authorized subscriber in one filtered frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io_handle = std.testing.io;
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    var captures: [4]GcodeCapture = @splat(.{});
    for (&captures, 0..) |*capture, index| {
        const conn = try nb.conns_obj.add(io_handle, index == 3);
        nb.conns_obj.attachWriter(io_handle, conn, capture, GcodeCapture.write);
        const raw = switch (index) {
            0, 3 => "{\"toolhead\":[\"position\"],\"extruder\":[\"temperature\"]}",
            1 => "{\"heater_bed\":null}",
            else => "{}",
        };
        try nb.conns_obj.replaceSubscriptions(io_handle, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}));
    }
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"status":{"toolhead":{"position":[1,2,3],"velocity":4},"extruder":{"temperature":200,"target":0},"heater_bed":{"temperature":30,"target":0}},"eventtime":12.5}
    , .{});
    try nb.bus.core.run(io_handle, KlippyCtx.processStatusUpdate, .{ &ctx, io_handle, params });
    for (captures, 0..) |capture, index| try std.testing.expectEqual(@as(usize, if (index < 2) 1 else 0), capture.count);
    const frame = try std.json.parseFromSliceLeaky(std.json.Value, a, captures[0].slice(), .{});
    try std.testing.expectEqualStrings(notify.names.status_update, frame.object.get("method").?.string);
    const arguments = frame.object.get("params").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), arguments.len);
    try std.testing.expectEqual(@as(f64, 12.5), arguments[1].float);
    const status = arguments[0].object;
    try std.testing.expectEqual(@as(usize, 2), status.count());
    try std.testing.expectEqual(@as(usize, 1), status.get("toolhead").?.object.count());
    try std.testing.expect(status.get("toolhead").?.object.contains("position"));
    try std.testing.expectEqual(@as(usize, 1), status.get("extruder").?.object.count());
    try std.testing.expect(status.get("extruder").?.object.contains("temperature"));
    const bed = try std.json.parseFromSliceLeaky(std.json.Value, a, captures[1].slice(), .{});
    const bed_status = bed.object.get("params").?.array.items[0].object;
    try std.testing.expectEqual(@as(usize, 1), bed_status.count());
    try std.testing.expectEqual(@as(usize, 2), bed_status.get("heater_bed").?.object.count());
    try std.testing.expectEqual(@as(usize, 3), params.object.get("status").?.object.count());
}

test "process_gcode_response: forwards the response STRING as a [response] array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nb = try NullBus.init(a);
    defer nb.deinit(a);
    var ctx = try KlippyCtx.init(a, &nb.bus);
    defer ctx.deinit();
    const io = std.testing.io;

    var cap = GcodeCapture{};
    const conn = try nb.conns_obj.add(io, false);
    nb.conns_obj.attachWriter(io, conn, &cap, GcodeCapture.write);

    var pobj: std.json.ObjectMap = .empty;
    try pobj.put(a, "response", .{ .string = "// ok" });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "params", .{ .object = pobj });
    try ctx.dispatchRemoteMethod(io, "process_gcode_response", .{ .object = obj });

    try std.testing.expect(std.mem.find(u8, cap.slice(), "\"method\":\"notify_gcode_response\"") != null);
    try std.testing.expect(std.mem.find(u8, cap.slice(), "\"params\":[\"// ok\"]") != null);
    try std.testing.expect(std.mem.find(u8, cap.slice(), "\"response\"") == null);

    // Missing params and a non-object frame emit nothing and do not crash.
    cap.len = 0;
    try ctx.dispatchRemoteMethod(io, "process_gcode_response", .{ .object = .empty });
    try ctx.dispatchRemoteMethod(io, "process_gcode_response", .null);
    try std.testing.expectEqual(@as(usize, 0), cap.len);
}

test "dispatchFrame rejects non-object roots and non-string methods" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    for ([_][]const u8{ "[]", "null", "42", "{\"method\":4}", "{\"method\":null}" }) |wire| {
        try std.testing.expectError(error.InvalidFrame, ctx.dispatchFrame(std.testing.io, wire));
    }
    // Responses nobody waits for are dropped.
    try ctx.dispatchFrame(std.testing.io, "{\"id\":\"7\",\"result\":{}}");
    try ctx.dispatchFrame(std.testing.io, "{\"id\":7,\"result\":{}}");
}

test "dispatchFrame retains one decoded reply independently of its input" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var tracked = std.testing.FailingAllocator.init(alloc, .{});
    var ctx = try KlippyCtx.init(tracked.allocator(), &nb.bus);
    defer ctx.deinit();
    var waiter: Waiter = .{};
    try ctx.pending.put(ctx.gpa, 7, &waiter);
    defer if (waiter.response) |response| response.deinit();
    const text = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(text);
    @memset(text, 'x');
    const wire = try std.json.Stringify.valueAlloc(alloc, .{ .id = "7", .result = .{ .payload = text } }, .{});
    defer alloc.free(wire);
    const before = tracked.allocated_bytes;
    try ctx.dispatchFrame(std.testing.io, wire);
    try std.testing.expectEqualStrings(text, waiter.response.?.value.object.get("result").?.object.get("payload").?.string);
    // Long ASCII values reserve once; only arena growth adds spare capacity.
    try std.testing.expect(tracked.allocated_bytes - before < wire.len * 2 + 4096);
    @memset(wire, ' ');
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const result = try jv.deepCopy(arena.allocator(), waiter.response.?.value.object.get("result").?);
    try std.testing.expectEqualStrings(text, result.object.get("payload").?.string);
}

test "dispatchFrame releases partial decoded replies on allocation failure" {
    var no_resize = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(alloc: std.mem.Allocator) !void {
            const nb = try NullBus.init(std.testing.allocator);
            defer nb.deinit(std.testing.allocator);
            var ctx = try KlippyCtx.init(alloc, &nb.bus);
            defer ctx.deinit();
            var waiter: Waiter = .{};
            try ctx.pending.put(alloc, 7, &waiter);
            defer if (waiter.response) |response| response.deinit();
            try ctx.dispatchFrame(std.testing.io,
                \\{"id":"7","result":{"config":{"macro":"M117 test\nM117 \"quoted\"\n"},"status":[1,true,null]}}
            );
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const copy = try jv.deepCopy(arena.allocator(), waiter.response.?.value);
            try std.testing.expectEqualStrings("M117 test\nM117 \"quoted\"\n", copy.object.get("result").?.object.get("config").?.object.get("macro").?.string);
        }
    }.run, .{});
}

test "frame routing validates skipped JSON and escaped route keys" {
    const alloc = std.testing.allocator;
    try std.testing.expect(frameIdMatches(alloc, "{\"result\":{\"items\":[true,null,1,{\"id\":\"8\"}]},\"\\u0069d\":\"7\"}", 7));
    for ([_][]const u8{
        "{\"id\":\"7\",\"result\":[1,]}",
        "{\"id\":\"7\",\"result\":{\"x\":}}",
        "{\"id\":\"7\",\"id\":\"7\"}",
        "{\"id\":\"7\"} trailing",
    }) |wire| try std.testing.expect(!frameIdMatches(alloc, wire, 7));
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    try std.testing.expectError(error.InvalidFrame, ctx.dispatchFrame(std.testing.io, "{\"id\":\"7\",\"me\\u0074hod\":null}"));
}

test "fuzz frame routing preserves reply IDs and decoded result ownership" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            const id = smith.value(u64);
            var id_buf: [20]u8 = undefined;
            const id_text = try std.mem.print(&id_buf, "{d}", .{id});
            var bytes: [512]u8 = undefined;
            smith.bytesWithHash(&bytes, 1);
            const wire = try std.json.Stringify.valueAlloc(alloc, .{ .result = .{ .payload = &bytes }, .id = id_text }, .{});
            defer alloc.free(wire);
            try std.testing.expect(frameIdMatches(alloc, wire, id));
            try std.testing.expect(!frameIdMatches(alloc, wire, id +% 1));
            const nb = try NullBus.init(alloc);
            defer nb.deinit(alloc);
            var ctx = try KlippyCtx.init(alloc, &nb.bus);
            defer ctx.deinit();
            var waiter: Waiter = .{};
            try ctx.pending.put(alloc, id, &waiter);
            defer if (waiter.response) |response| response.deinit();
            const expected = try std.json.Stringify.valueAlloc(alloc, .{ .payload = &bytes }, .{});
            defer alloc.free(expected);
            try ctx.dispatchFrame(std.testing.io, wire);
            @memset(wire, ' ');
            const actual = try std.json.Stringify.valueAlloc(alloc, waiter.response.?.value.object.get("result").?, .{});
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }.run, .{});
}

test "fuzz dispatchFrame: arbitrary frames never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            const nb = try NullBus.init(alloc);
            defer nb.deinit(alloc);
            var ctx = try KlippyCtx.init(alloc, &nb.bus);
            defer ctx.deinit();
            const frames = [_][]const u8{
                "{\"method\":\"process_status_update\",\"params\":{\"eventtime\":1,\"status\":{\"webhooks\":{\"state\":\"shutdown\"}}}}",
                "{\"method\":\"process_status_update\",\"params\":[1,{}]}",
                "{\"method\":\"process_gcode_response\",\"params\":{\"response\":7}}",
                "{\"method\":\"unknown\",\"id\":\"3\"}",
                "{\"id\":\"18446744073709551616\",\"result\":null}",
            };
            var b: [1]u8 = undefined;
            smith.bytesWithHash(&b, 0);
            ctx.dispatchFrame(std.testing.io, frames[b[0] % frames.len]) catch {};
        }
    }.run, .{});
}

test "fuzz parseKlippyResult: arbitrary frames never crash; success owns and bounds result" {
    // Directly fuzz `parseKlippyResult`: errors stay in declared set, results
    // are caller-owned (payload mutation safe), serializable, and depth-bounded.
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [1024]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const mode = smith.valueRangeAtMostWithHash(u8, 0, 2, 1);
            const len = smith.valueRangeAtMostWithHash(u16, 0, 300, 2);
            var payload: []const u8 = buf[0..len];
            var owned: []u8 = undefined;
            if (mode == 1) {
                // Structured shape: random result payload, maybe an
                // error member, sometimes truncated/mutated.
                var sbuf: [2048]u8 = undefined;
                var w = std.Io.Writer.fixed(&sbuf);
                const use_error = smith.value(bool);
                try w.print("{{\"result\":{{\"m\":\"{s}\"}}{s}}}", .{ buf[0..@min(len, @as(usize, 64))], if (use_error) ",\"error\":{{\"code\":1}}" else "" });
                owned = try a.dupe(u8, w.buffered());
                if (smith.value(bool) and owned.len > 0) {
                    const at = smith.valueRangeAtMostWithHash(u32, 0, @intCast(owned.len - 1), 3);
                    owned[at] = smith.value(u8);
                }
                payload = owned;
            } else if (mode == 2) {
                const depth = smith.valueRangeAtMostWithHash(u16, 0, 300, 4);
                var sbuf: [1024]u8 = undefined;
                var w = std.Io.Writer.fixed(&sbuf);
                try w.writeAll("{\"result\":");
                var d: usize = 0;
                while (d < depth) : (d += 1) try w.writeAll("[");
                try w.writeAll("0");
                d = 0;
                while (d < depth) : (d += 1) try w.writeAll("]");
                try w.writeAll("}");
                owned = try a.dupe(u8, w.buffered());
                payload = owned;
            }
            var mutable: []u8 = undefined;
            var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena2.deinit();
            if (mode == 0) {
                mutable = try arena2.allocator().dupe(u8, payload);
                payload = mutable;
            }
            const result = parseKlippyResult(a, payload) catch |err| switch (err) {
                else => {
                    // Only parse/depth/protocol failures are acceptable;
                    // anything else is a contract break.
                    const allowed = [_]anyerror{ error.SyntaxError, error.InvalidFrame, error.KlippyRequestFailed, error.OutOfMemory, error.UnexpectedEndOfInput, error.InvalidValue, error.ValueTooLong, error.DuplicateField, error.InvalidField, error.StreamTooLong };
                    var ok = false;
                    for (allowed) |e| if (e == err) {
                        ok = true;
                    };
                    try std.testing.expect(ok);
                    return;
                },
            };
            // Success must respect the depth bound and stay serializable.
            try std.testing.expect(!jv.exceedsDepth(result, jv.max_value_depth));
            const before = try std.json.Stringify.valueAlloc(a, result, .{});
            defer a.free(before);
            if (mode == 0) {
                // Ownership: scribbling over the payload must not change
                // an already-returned result.
                @memset(mutable, 'X');
                const after = try std.json.Stringify.valueAlloc(a, result, .{});
                defer a.free(after);
                try std.testing.expectEqualStrings(before, after);
            }
        }
    }.run, .{});
}

test "subscription snapshots seed owned print state" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var js = @import("job_state.zig").JobStateCtx.init(alloc);
    defer js.deinit();
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.job_state = &js;
    ctx.seedSubscribedStatus(std.testing.io,
        \\{"id":"2","result":{"status":{"print_stats":{"state":"printing","filename":"benchy.gcode"}}}}
    );
    try std.testing.expect(js.isActive());
    try std.testing.expectEqualStrings("benchy.gcode", js.getLastStats().get("filename").?.string);
    try std.testing.expectEqual(@import("job_state.zig").JobEvent.standby, js.getLastEvent());
}

// ===========================================================================
// Tests: sockets
// ===========================================================================

test "Klippy reader preserves a large frame and its pipelined successor" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const aio = threaded.io();
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(aio);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(aio, .{});
    defer listener.deinit(aio);
    const stream = try listener.socket.address.connect(aio, .{ .mode = .stream });
    ctx.stream = stream;
    const peer = try listener.accept(aio);
    var peer_owned = true;
    defer if (peer_owned) peer.close(aio);
    var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    ctx.reader = stream.reader(deadline.io(), &ctx.read_buffer);
    const Peer = struct {
        fn send(io_handle: std.Io, socket: net.Stream) !void {
            defer socket.close(io_handle);
            var buffer: [512]u8 = undefined;
            var writer = socket.writer(io_handle, &buffer);
            const large: [64 * 1024 + 1]u8 = @splat('x');
            try framing.write(&writer.interface, &large);
            try framing.write(&writer.interface, "{}");
            try writer.interface.flush();
        }
    };
    var sender = try aio.concurrent(Peer.send, .{ aio, peer });
    peer_owned = false;
    defer _ = sender.cancel(aio) catch {};
    const large = try ctx.readFrame();
    defer std.testing.allocator.free(large);
    try std.testing.expectEqual(@as(usize, 64 * 1024 + 1), large.len);
    for (large) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
    const next = try ctx.readFrame();
    defer std.testing.allocator.free(next);
    try std.testing.expectEqualStrings("{}", next);
    try std.testing.expectError(error.EndOfStream, ctx.readFrame());
    try sender.await(aio);
}

test "postMethod sends a frame without waiting for a reply" {
    const aio = std.testing.io;
    var server = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(aio, .{});
    defer server.deinit(aio);
    const stream = try server.socket.address.connect(aio, .{ .mode = .stream });
    const peer = try server.accept(aio);
    defer peer.close(aio);
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.io = aio;
    ctx.stream = stream;
    try ctx.postMethod("feather/update_status", .null, std.testing.allocator);
    var buf: [512]u8 = undefined;
    var reader = peer.reader(aio, &buf);
    const wire = try reader.interface.takeDelimiterInclusive(framing.delimiter);
    const frame = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, wire[0 .. wire.len - 1], .{});
    defer frame.deinit();
    try std.testing.expectEqualStrings("feather/update_status", frame.value.object.get("method").?.string);
}

test "a failed write ends the connection and reports Klippy as disconnected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const addr = try net.UnixAddress.init(try tmpSocketPath(&path_buf, &tmp, "klippy.sock"));
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.stream = try addr.connect(io);
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    ctx.reader = ctx.stream.?.reader(deadline.io(), &ctx.read_buffer);
    const peer = try listener.accept(io);
    defer peer.close(io);
    ctx.connected.store(true, .release);
    // Klippy stops reading but keeps its write side open.
    try peer.shutdown(io, .recv);
    try std.testing.expectError(error.KlippyDisconnected, ctx.requestOffCore("info", .null, std.testing.allocator));
    try std.testing.expectError(error.EndOfStream, ctx.readFrame());
}

fn underCore(core: *server_core.Core, io: std.Io, handler: @import("../server/registry.zig").HandlerFn, ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!std.json.Value {
    core.lock(io);
    defer core.unlock(io);
    return handler(ctx, .null, alloc);
}

test "a restart succeeds when Klippy disconnects before answering, other requests fail" {
    const printer = @import("printer.zig");
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Disconnect = struct {
        fn run(k: *KlippyCtx, stream: net.Stream) void {
            const aio = k.io.?;
            var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var buffer: [256]u8 = undefined;
            var reader = stream.reader(deadline.io(), &buffer);
            if (framing.read(std.heap.smp_allocator, &reader.interface)) |frame| std.heap.smp_allocator.free(frame) else |_| {}
            k.failAllWaiters(aio);
        }
    };
    const Case = struct { handler: @import("../server/registry.zig").HandlerFn, ok: bool };
    for ([_]Case{
        .{ .handler = printer.handleRestart, .ok = true },
        .{ .handler = printer.handleFirmwareRestart, .ok = true },
        .{ .handler = printer.handlePrintPause, .ok = false },
    }) |case| {
        const nb = try NullBus.init(std.testing.allocator);
        defer nb.deinit(std.testing.allocator);
        var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
        defer ctx.deinit();
        ctx.setIo(io);
        var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        const peer = try listener.accept(io);
        defer peer.close(io);
        ctx.connected.store(true, .release);
        var printer_ctx: printer.PrinterCtx = .{ .klippy = &ctx };
        var task = try io.concurrent(Disconnect.run, .{ &ctx, peer });
        defer task.cancel(io);
        const result = underCore(&nb.core, io, case.handler, &printer_ctx, arena.allocator());
        if (case.ok) {
            try std.testing.expectEqualStrings("ok", (try result).string);
        } else try std.testing.expectError(error.KlippyConnectionLost, result);
        // The connection is gone now, so the same request is refused up front.
        try std.testing.expectError(error.KlippyDisconnected, underCore(&nb.core, io, case.handler, &printer_ctx, arena.allocator()));
    }
}

test "an oversized request is refused and leaves the connection usable" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const peer = try listener.accept(io);
    defer peer.close(io);
    const large = try std.testing.allocator.alloc(u8, framing.max_size);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    try std.testing.expectError(error.FrameTooLarge, ctx.writeFrame(io, large));
    try ctx.writeFrame(io, "{}");
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    var buffer: [16]u8 = undefined;
    var reader = peer.reader(deadline.io(), &buffer);
    const frame = try framing.read(std.testing.allocator, &reader.interface);
    defer std.testing.allocator.free(frame);
    try std.testing.expectEqualStrings("{}", frame);
}

test "requests are refused once waiters are failed, without writing" {
    const aio = std.testing.io;
    var server = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(aio, .{});
    defer server.deinit(aio);
    const stream = try server.socket.address.connect(aio, .{ .mode = .stream });
    const peer = try server.accept(aio);
    defer peer.close(aio);
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.io = aio;
    ctx.stream = stream;
    ctx.connected.store(true, .release);
    ctx.failAllWaiters(aio);
    try std.testing.expect(!ctx.isConnected());
    try std.testing.expectError(error.KlippyDisconnected, ctx.requestOffCore("info", .null, std.testing.allocator));
    try std.testing.expectEqual(@as(u32, 0), ctx.pending.count());
}

test "request releases Core before a socket write needs the reader to drain" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const peer = try listener.accept(io);
    defer peer.close(io);
    ctx.connected.store(true, .release);
    const Peer = struct {
        fn run(k: *KlippyCtx, stream: net.Stream) void {
            const aio = k.io.?;
            k.bus.core.lock(aio);
            k.bus.core.unlock(aio);
            var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(deadline.io(), &buffer);
            const frame = framing.read(std.heap.smp_allocator, &reader.interface) catch return;
            defer std.heap.smp_allocator.free(frame);
            k.dispatchFrame(aio, "{\"id\":\"1\",\"result\":\"ok\"}") catch {};
        }
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const large = try a.alloc(u8, 8 * 1024 * 1024);
    @memset(large, 'x');
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "data", .{ .string = large });
    nb.core.lock(io);
    var peer_task = try io.concurrent(Peer.run, .{ &ctx, peer });
    const result = ctx.request("info", .{ .object = params }, a);
    nb.core.unlock(io);
    // Wake a reader on a partial request when testing a failed write.
    if (result) |_| {} else |_| ctx.stream.?.shutdown(io, .both) catch {};
    peer_task.cancel(io);
    try std.testing.expectEqualStrings("ok", (try result).string);
}

test "the handshake hands over Klippy's endpoints, and goes on without a list" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    const Seen = struct {
        calls: usize = 0,
        fn endpoints(raw: *anyopaque, _: std.mem.Allocator, result: std.json.Value) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (result == .object) self.calls += 1;
        }
    };
    for ([_]bool{ false, true }) |reject| {
        var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
        defer ctx.deinit();
        ctx.setIo(io);
        var seen: Seen = .{};
        ctx.on_endpoints = Seen.endpoints;
        ctx.on_endpoints_ctx = &seen;
        var fake: FakeKlippy = .{ .server = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}), .state = "shutdown", .reject_endpoints = reject };
        defer fake.server.deinit(io);
        ctx.stream = try fake.server.socket.address.connect(io, .{ .mode = .stream });
        var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
        ctx.reader = ctx.stream.?.reader(deadline.io(), &ctx.read_buffer);
        var task = try io.concurrent(FakeKlippy.run, .{ &fake, io });
        defer task.cancel(io) catch {};
        try ctx.handshake(io);
        try std.testing.expect(ctx.isConnected());
        try std.testing.expect(fake.saw("list_endpoints"));
        try std.testing.expectEqual(@as(usize, if (reject) 0 else 1), seen.calls);
    }
}

test "pollInfo waits out a long startup and a reply without a state" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.startup_poll_delay = .zero;
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    ctx.reader = ctx.stream.?.reader(deadline.io(), &ctx.read_buffer);
    const peer = try listener.accept(io);
    defer peer.close(io);
    const polls = 120;
    var task = try io.concurrent(struct {
        fn run(aio: std.Io, stream: net.Stream) !void {
            var limit: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
            var buffer: [1024]u8 = undefined;
            var reader = stream.reader(limit.io(), &buffer);
            var out: [128]u8 = undefined;
            var writer = stream.writer(limit.io(), &out);
            for (0..polls) |i| {
                const payload = try framing.read(std.heap.smp_allocator, &reader.interface);
                defer std.heap.smp_allocator.free(payload);
                const request = try std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, payload, .{});
                defer request.deinit();
                // The stateless first reply does not identify phobos.
                try std.testing.expectEqual(i < 2, request.value.object.get("params").?.object.contains("client_info"));
                const result = if (i == 0) "{}" else if (i + 1 < polls) "{\"state\":\"startup\"}" else "{\"state\":\"ready\"}";
                var frame: [128]u8 = undefined;
                try framing.write(&writer.interface, try std.mem.print(&frame, "{{\"id\":\"{s}\",\"result\":{s}}}", .{ request.value.object.get("id").?.string, result }));
                try writer.interface.flush();
            }
        }
    }.run, .{ io, peer });
    defer task.cancel(io) catch {};
    try std.testing.expectEqual(State.ready, try ctx.pollInfo(io));
    try std.testing.expectEqual(State.ready, ctx.state);
    try task.await(io);
}

test "the handshake completes when Klippy rejects the temperature sensors" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var store = try @import("data_store.zig").DataStoreCtx.init(std.testing.allocator);
    defer store.deinit();
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.temp_store = &store;
    var fake: FakeKlippy = .{ .server = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{}), .state = "ready", .reject_sensors = true };
    defer fake.server.deinit(io);
    ctx.stream = try fake.server.socket.address.connect(io, .{ .mode = .stream });
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    ctx.reader = ctx.stream.?.reader(deadline.io(), &ctx.read_buffer);
    var task = try io.concurrent(FakeKlippy.run, .{ &fake, io });
    defer task.cancel(io) catch {};
    try ctx.handshake(io);
    try std.testing.expect(ctx.isConnected());
    try std.testing.expectEqual(@as(u32, 2), fake.subscribes);
}

test "agent methods register during handshake and on the active Klippy connection" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.remote_methods = &.{"builtin"};
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    ctx.reader = ctx.stream.?.reader(io, &ctx.read_buffer);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    nb.core.lock(io);
    const initial = ctx.addAgentMethod(io, "before", 1, a);
    nb.core.unlock(io);
    try initial;
    var task = try io.concurrent(struct {
        fn run(k: *KlippyCtx, stream: net.Stream) !u32 {
            const aio = k.io.?;
            var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var read_buffer: [1024]u8 = undefined;
            var reader = stream.reader(deadline.io(), &read_buffer);
            var writer = stream.writer(deadline.io(), &.{});
            var seen: u32 = 0;
            while (true) {
                const payload = try framing.read(std.heap.smp_allocator, &reader.interface);
                defer std.heap.smp_allocator.free(payload);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, payload, .{});
                defer parsed.deinit();
                const request = parsed.value.object;
                const method = request.get("method").?.string;
                const id = request.get("id").?.string;
                var frame: [256]u8 = undefined;
                const response = if (std.mem.eql(u8, method, "info"))
                    try std.mem.print(&frame, "{{\"id\":\"{s}\",\"result\":{{\"state\":\"ready\"}}}}", .{id})
                else
                    try std.mem.print(&frame, "{{\"id\":\"{s}\",\"result\":{{}}}}", .{id});
                if (std.mem.eql(u8, method, "register_remote_method")) {
                    const name = request.get("params").?.object.get("remote_method").?.string;
                    if (std.mem.eql(u8, name, "before")) seen |= 1;
                    if (std.mem.eql(u8, name, "after")) {
                        try std.testing.expect(k.bus.core.mutex.tryLock());
                        k.bus.core.unlock(aio);
                        try k.dispatchFrame(aio, response);
                        return seen | 2;
                    }
                }
                try framing.write(&writer.interface, response);
                try writer.interface.flush();
            }
        }
    }.run, .{ &ctx, peer });
    defer _ = task.cancel(io) catch {};
    try ctx.handshake(io);
    nb.core.lock(io);
    const active = ctx.addAgentMethod(io, "after", 2, a);
    nb.core.unlock(io);
    try active;
    try std.testing.expectEqual(@as(u32, 3), try task.await(io));
    ctx.removeAgentMethod(io, "after", 1);
    try std.testing.expectEqual(@as(u64, 2), ctx.agent_methods.get("after").?);
    ctx.removeAgentMethod(io, "after", 2);
    try std.testing.expect(!ctx.agent_methods.contains("after"));
}

test "agent methods are bounded at the owning map" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(std.testing.io);
    // Disconnected: registration inserts and returns without a Klippy RPC.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..max_agent_methods) |i| {
        try ctx.addAgentMethod(std.testing.io, try std.fmt.allocPrint(a, "m{d}", .{i}), 1, a);
    }
    try std.testing.expectEqual(max_agent_methods, ctx.agent_methods.count());
    try std.testing.expectError(error.AgentCapacity, ctx.addAgentMethod(std.testing.io, "overflow", 1, a));
    // Removal frees a slot for a later registration.
    ctx.removeAgentMethod(std.testing.io, "m0", 1);
    try ctx.addAgentMethod(std.testing.io, "overflow", 1, a);
    try std.testing.expectEqual(max_agent_methods, ctx.agent_methods.count());
}

test "subscribe returns requested fields and replaces the aggregate client set" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    const conn = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, conn);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    ctx.reader = ctx.stream.?.reader(io, &ctx.read_buffer);
    ctx.connected.store(true, .release);
    const peer = try listener.accept(io);
    defer peer.close(io);
    const Peer = struct {
        fn run(aio: std.Io, stream: net.Stream) !void {
            var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(deadline.io(), &buffer);
            var writer = stream.writer(deadline.io(), &.{});
            for (0..3) |iteration| {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const frame = try framing.read(a, &reader.interface);
                const request = try std.json.parseFromSliceLeaky(std.json.Value, a, frame, .{});
                const objects = request.object.get("params").?.object.get("objects").?.object;
                try std.testing.expectEqual(iteration == 0, objects.contains("extruder"));
                try std.testing.expectEqual(iteration >= 1, objects.contains("gcode_move"));
                try std.testing.expectEqual(iteration == 2, objects.contains("motion_report"));
                try std.testing.expect(objects.contains("webhooks"));
                const response = try a.print(
                    "{{\"id\":\"{s}\",\"result\":{{\"eventtime\":1,\"status\":{{\"webhooks\":{{\"state\":\"ready\"}},\"toolhead\":{{\"position\":[1,2,3],\"velocity\":20}},\"extruder\":{{\"temperature\":21}},\"gcode_move\":{{\"speed_factor\":1}}}}}}}}",
                    .{request.object.get("id").?.string},
                );
                try framing.write(&writer.interface, response);
                try writer.interface.flush();
            }
        }
    };
    var peer_task = try io.concurrent(Peer.run, .{ io, peer });
    defer peer_task.cancel(io) catch {};
    var reader_task = try io.concurrent(KlippyCtx.readerLoop, .{ &ctx, io });
    defer reader_task.cancel(io) catch {};
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try ctx.subscribe(.null, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":[\"position\"],\"extruder\":[]}", .{}), a);
    const status = first.object.get("status").?.object;
    try std.testing.expectEqual(@as(usize, 2), status.count());
    try std.testing.expectEqual(@as(usize, 1), status.get("toolhead").?.object.count());
    try std.testing.expect(status.get("toolhead").?.object.contains("position"));
    try std.testing.expectEqual(@as(usize, 0), status.get("extruder").?.object.count());
    const second = try ctx.subscribe(.null, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"gcode_move\":null}", .{}), a);
    try std.testing.expectEqual(@as(usize, 1), second.object.get("status").?.object.count());
    try std.testing.expect(second.object.get("status").?.object.contains("gcode_move"));
    try std.testing.expectEqual(@as(usize, 0), ctx.extra_sub_objects.count());
    try ctx.addSubscriptionObject("motion_report");
    try ctx.refreshSubscriptions(a);
    try peer_task.await(io);
}

test "changes in a subscribe response reach the other clients and phobos itself" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(std.heap.smp_allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var counters = @as([2]NotifyCounter, @splat(.{ .needle = "\"state\":\"shutdown\"" }));
    var config: NotifyCounter = .{ .needle = "\"config\":" };
    var conns: [2]*connections.Connection = undefined;
    for (&conns, &counters) |*conn, *counter| {
        conn.* = try nb.conns_obj.add(io, false);
        nb.conns_obj.attachWriter(io, conn.*, counter, NotifyCounter.write);
    }
    defer for (conns) |conn| nb.conns_obj.remove(io, conn);
    const watcher = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, watcher);
    nb.conns_obj.attachWriter(io, watcher, &config, NotifyCounter.write);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try nb.conns_obj.replaceSubscriptions(io, conns[0], try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"webhooks\":null}", .{}));
    try nb.conns_obj.replaceSubscriptions(io, watcher, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"configfile\":null}", .{}));
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const peer = try listener.accept(io);
    defer peer.close(io);
    ctx.connected.store(true, .release);
    ctx.state = .ready;
    const Peer = struct {
        fn run(k: *KlippyCtx, stream: net.Stream) !void {
            const aio = k.io.?;
            var deadline: SocketDeadline = .{ .base_io = aio, .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var buffer: [4096]u8 = undefined;
            var reader = stream.reader(deadline.io(), &buffer);
            const frame = try framing.read(std.heap.smp_allocator, &reader.interface);
            defer std.heap.smp_allocator.free(frame);
            const request = try std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, frame, .{});
            defer request.deinit();
            var reply: [512]u8 = undefined;
            try k.dispatchFrame(aio, try std.mem.print(&reply, "{{\"id\":\"{s}\",\"result\":{{\"eventtime\":1,\"status\":{{\"webhooks\":{{\"state\":\"shutdown\"}},\"configfile\":{{\"config\":{{}},\"settings\":{{}}}}}}}}}}", .{request.value.object.get("id").?.string}));
        }
    };
    var task = try io.concurrent(Peer.run, .{ &ctx, peer });
    defer task.cancel(io) catch {};
    const result = try ctx.subscribe(.null, conns[1], try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"webhooks\":null,\"configfile\":null}", .{}), a);
    try task.await(io);
    try std.testing.expect(result.object.get("status").?.object.get("configfile").?.object.contains("config"));
    try std.testing.expectEqual(State.shutdown, ctx.state);
    try std.testing.expectEqual(@as(u32, 1), counters[0].count.load(.monotonic));
    // The subscriber has the change in its response.
    try std.testing.expectEqual(@as(u32, 0), counters[1].count.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), config.count.load(.monotonic));
}

test "a subscribe response sends other clients only the values that differ" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var all: NotifyCounter = .{ .needle = "notify_status_update" };
    var steady: NotifyCounter = .{ .needle = "\"target\"" };
    var conns: [2]*connections.Connection = undefined;
    for (&conns, [_]*NotifyCounter{ &all, &steady }) |*conn, counter| {
        conn.* = try nb.conns_obj.add(io, false);
        nb.conns_obj.attachWriter(io, conn.*, counter, NotifyCounter.write);
    }
    defer for (conns) |conn| nb.conns_obj.remove(io, conn);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const everything = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"extruder\":null}", .{});
    for (conns) |conn| try nb.conns_obj.replaceSubscriptions(io, conn, everything);
    const push = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"status\":{\"extruder\":{\"temperature\":21.5,\"target\":60}}}", .{});
    try ctx.processStatusUpdate(io, push);
    try std.testing.expectEqual(@as(u32, 1), all.count.load(.monotonic));
    try ctx.publishSubscribeResult(io, push, .{ .connection_id = 99 });
    try std.testing.expectEqual(@as(u32, 1), all.count.load(.monotonic));
    const warmer = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"status\":{\"extruder\":{\"temperature\":22.5,\"target\":60}}}", .{});
    try ctx.publishSubscribeResult(io, warmer, .{ .connection_id = 99 });
    try std.testing.expectEqual(@as(u32, 2), all.count.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), steady.count.load(.monotonic));
    // Phobos reads every value of its own subscription.
    try ctx.publishSubscribeResult(io, warmer, .{});
    try std.testing.expectEqual(@as(u32, 3), all.count.load(.monotonic));
    // A new Klippy session starts without known values.
    nb.core.run(io, KlippyCtx.disconnectedLocked, .{ &ctx, io });
    try std.testing.expectEqual(@as(u32, 0), ctx.status_digests.count());
}

test "noteStatusValue: values past the table bound always count as changed" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    var name: [16]u8 = undefined;
    for (0..max_status_digests) |i| {
        const field = try std.mem.print(&name, "f{d}", .{i});
        try std.testing.expect(ctx.noteStatusValue("o", field, .{ .integer = 1 }));
        try std.testing.expect(!ctx.noteStatusValue("o", field, .{ .integer = 1 }));
    }
    try std.testing.expect(ctx.noteStatusValue("o", "past", .{ .integer = 1 }));
    try std.testing.expect(ctx.noteStatusValue("o", "past", .{ .integer = 1 }));
    try std.testing.expectEqual(@as(u32, max_status_digests), ctx.status_digests.count());
    // Object and field names are separate parts of the key.
    try std.testing.expect(ctx.noteStatusValue("o", "f0", .{ .bool = true }));
    try std.testing.expect(ctx.noteStatusValue("of", "0", .{ .bool = true }));
}

test "hashValue tells apart values of every JSON type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const texts = [_][]const u8{ "null", "true", "false", "1", "1.5", "\"\"", "\"1\"", "[]", "[1]", "[1,1]", "[[1],1]", "[\"ab\",\"c\"]", "[\"a\",\"bc\"]", "{\"a\":1}", "{\"a\":2}", "{\"b\":1}" };
    var digests: [texts.len]u64 = undefined;
    for (texts, &digests, 0..) |text, *digest, i| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
        var hasher: std.hash.Wyhash = .init(0);
        hashValue(&hasher, value);
        digest.* = hasher.final();
        try std.testing.expect(std.mem.findScalar(u64, digests[0..i], digest.*) == null);
    }
}

test "fuzz hashValue: equal text shares a digest and a changed one does not" {
    try std.testing.fuzz({}, struct {
        fn digestOf(text: []const u8) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            hashValue(&hasher, .{ .string = text });
            return hasher.final();
        }
        fn run(_: void, smith: *std.testing.Smith) !void {
            var text: [32]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u8, 1, text.len, 0);
            for (text[0..len], 0..) |*c, i| c.* = smith.valueRangeAtMostWithHash(u8, 'a', 'z', @intCast(i + 1));
            const before = digestOf(text[0..len]);
            try std.testing.expectEqual(before, digestOf(text[0..len]));
            text[0] = '0';
            try std.testing.expect(before != digestOf(text[0..len]));
        }
    }.run, .{});
}

test "fuzz publishSubscribeResult: any result is applied or ignored" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            const nb = try NullBus.init(alloc);
            defer nb.deinit(alloc);
            var ctx = try KlippyCtx.init(alloc, &nb.bus);
            defer ctx.deinit();
            const samples = [_][]const u8{ "null", "[]", "{}", "{\"status\":1}", "{\"status\":{}}", "{\"status\":{\"configfile\":3,\"webhooks\":null}}", "{\"eventtime\":\"x\",\"status\":{\"configfile\":{\"config\":1,\"warnings\":[]}}}" };
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, samples[smith.valueRangeAtMostWithHash(u8, 0, samples.len - 1, 0)], .{});
            defer parsed.deinit();
            try ctx.publishSubscribeResult(std.testing.io, parsed.value, .{ .connection_id = smith.valueRangeAtMostWithHash(u8, 0, 2, 1) });
        }
    }.run, .{});
}

test "client subscriptions end with the Klippy connection and with a failed request" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    const first = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, first);
    const second = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, second);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const objects = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"toolhead\":[\"position\"]}", .{});
    try nb.conns_obj.replaceSubscriptions(io, first, objects);
    // No stream: the request fails after the subscription was stored.
    ctx.connected.store(true, .release);
    try std.testing.expectError(error.KlippyDisconnected, ctx.subscribe(.null, second, objects, arena.allocator()));
    try std.testing.expectEqual(@as(usize, 0), second.subs.count());
    try std.testing.expectEqual(@as(usize, 1), first.subs.count());
    ctx.connected.store(false, .release);
    ctx.bus.core.run(io, KlippyCtx.disconnectedLocked, .{ &ctx, io });
    try std.testing.expectEqual(@as(usize, 0), first.subs.count());
}

test "a timed request removes its waiter when Klippy never responds" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    ctx.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    const peer = try listener.accept(io);
    defer peer.close(io);
    ctx.connected.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.KlippyRequestTimedOut, ctx.call("info", "{}", .{ .timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } } }, arena.allocator()));
    try std.testing.expectEqual(@as(u32, 0), ctx.pending.count());
}

test "call rejects at pending bound without registering" {
    const io = std.testing.io;
    const nb = try NullBus.init(std.testing.allocator);
    defer nb.deinit(std.testing.allocator);
    var ctx = try KlippyCtx.init(std.testing.allocator, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.connected.store(true, .release);
    var waiters: [max_pending_requests]Waiter = @splat(.{});
    for (&waiters, 0..) |*waiter, i| try ctx.pending.put(std.testing.allocator, @as(u64, i + 1_000_000), waiter);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.KlippyRequestTimedOut, ctx.call("info", "{}", .{}, arena.allocator()));
    try std.testing.expectEqual(@as(u32, max_pending_requests), ctx.pending.count());
    _ = ctx.pending.remove(1_000_000);
    try std.testing.expectEqual(@as(u32, max_pending_requests - 1), ctx.pending.count());
}

test "klippy error messages follow Moonraker" {
    const rows = [_]struct { []const u8, []const u8 }{
        .{ "{\"error\":{\"message\":\"SD busy\",\"code\":400}}", "SD busy" },
        .{ "{\"error\":\"SD busy\"}", "SD busy" },
        .{ "{\"error\":{\"code\":400}}", "Malformed Klippy Response" },
        .{ "{\"error\":null}", "Malformed Klippy Response" },
        .{ "{}", "Malformed Klippy Response" },
    };
    for (rows) |row| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, row[0], .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(row[1], klippyErrorMessage(parsed.value));
    }
}

test "isFalsy follows Python truthiness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "null", "false", "0", "0.0", "\"\"", "[]", "{}" }) |text|
        try std.testing.expect(isFalsy(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{})));
    for ([_][]const u8{ "true", "1", "0.5", "\"0\"", "[0]", "{\"a\":null}" }) |text|
        try std.testing.expect(!isFalsy(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{})));
}

test "fuzz isFalsy: only zero is falsy among numbers" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const n = smith.valueWithHash(i64, 0);
            try std.testing.expectEqual(n == 0, isFalsy(.{ .integer = n }));
            try std.testing.expectEqual(n == 0, isFalsy(.{ .float = @floatFromInt(n) }));
        }
    }.run, .{});
}

/// Test-local Klippy: accepts one connection, answers `info` with `state`,
/// `objects/subscribe` with an empty status and anything else with `{}`,
/// records methods, and closes after `gcode/script`.
const FakeKlippy = struct {
    server: net.Server,
    state: []const u8,
    seen: [16][32]u8 = undefined,
    seen_len: [16]usize = @splat(0),
    seen_count: usize = 0,
    /// Report a heater sensor and reject the second `objects/subscribe`.
    reject_sensors: bool = false,
    reject_endpoints: bool = false,
    subscribes: u32 = 0,

    fn saw(self: *const FakeKlippy, method: []const u8) bool {
        for (0..self.seen_count) |i| {
            if (std.mem.eql(u8, self.seen[i][0..self.seen_len[i]], method)) return true;
        }
        return false;
    }

    fn run(self: *FakeKlippy, io: std.Io) !void {
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var rbuf: [4096]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var wbuf: [512]u8 = undefined;
        var writer = stream.writer(io, &wbuf);
        while (true) {
            const payload = try framing.read(std.testing.allocator, &reader.interface);
            defer std.testing.allocator.free(payload);
            const req = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
            defer req.deinit();
            const method = req.value.object.get("method").?.string;
            const id = req.value.object.get("id").?.string;
            if (self.seen_count < self.seen.len) {
                const n = @min(method.len, self.seen[0].len);
                @memcpy(self.seen[self.seen_count][0..n], method[0..n]);
                self.seen_len[self.seen_count] = n;
                self.seen_count += 1;
            }
            var out: [256]u8 = undefined;
            const resp = if (std.mem.eql(u8, method, "info"))
                try std.mem.print(&out, "{{\"id\":\"{s}\",\"result\":{{\"state\":\"{s}\"}}}}", .{ id, self.state })
            else if (std.mem.eql(u8, method, "objects/subscribe")) subscribe: {
                self.subscribes += 1;
                break :subscribe if (self.reject_sensors and self.subscribes == 2)
                    try std.mem.print(&out, "{{\"id\":\"{s}\",\"error\":{{\"message\":\"rejected\"}}}}", .{id})
                else
                    try std.mem.print(&out, "{{\"id\":\"{s}\",\"result\":{{\"eventtime\":1,\"status\":{{}}}}}}", .{id});
            } else if (self.reject_endpoints and std.mem.eql(u8, method, "list_endpoints"))
                try std.mem.print(&out, "{{\"id\":\"{s}\",\"error\":{{\"message\":\"rejected\"}}}}", .{id})
            else if (self.reject_sensors and std.mem.eql(u8, method, "objects/query"))
                try std.mem.print(&out, "{{\"id\":\"{s}\",\"result\":{{\"status\":{{\"heaters\":{{\"available_sensors\":[\"extruder\"]}}}}}}}}", .{id})
            else
                try std.mem.print(&out, "{{\"id\":\"{s}\",\"result\":{{}}}}", .{id});
            try framing.write(&writer.interface, resp);
            try writer.interface.flush();
            if (std.mem.eql(u8, method, "gcode/script")) return;
        }
    }
};

test "missingRequirements names the objects a list lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, ?std.EnumSet(methods.KlippyRequirement) }{
        .{ "{\"objects\":[\"gcode\",\"virtual_sdcard\",\"display_status\",\"pause_resume\"]}", .empty },
        .{ "{\"objects\":[\"virtual_sdcard 2\",1,null,\"display_status\"]}", .initMany(&.{ .pause_resume, .virtual_sdcard }) },
        .{ "{\"objects\":[]}", .full },
        .{ "{\"objects\":{}}", null },
        .{ "{}", null },
        .{ "null", null },
    };
    for (cases) |case| {
        const result = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case[0], .{});
        const missing = missingRequirements(result);
        try std.testing.expectEqual(case[1] == null, missing == null);
        if (case[1]) |expected| try std.testing.expect(expected.eql(missing.?));
    }
}

test "fuzz missingRequirements: listed and missing objects are complements" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var noise: [16]u8 = undefined;
            smith.bytesWithHash(&noise, 0);
            const listed = smith.valueWithHash(methods.KlippyRequirement, 1);
            var items = [_]std.json.Value{ .{ .string = &noise }, .{ .integer = 1 }, .{ .string = @tagName(listed) } };
            var object: std.json.ObjectMap = .empty;
            defer object.deinit(std.testing.allocator);
            try object.put(std.testing.allocator, "objects", .{ .array = .fromOwnedSlice(std.testing.allocator, &items) });
            const missing = missingRequirements(.{ .object = object }).?;
            try std.testing.expect(!missing.contains(listed));
            try std.testing.expectEqual(std.enums.values(methods.KlippyRequirement).len - 1, missing.count());
        }
    }.run, .{});
}

test "Klippy shutdown keeps the connection, allows FIRMWARE_RESTART and disconnects once" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try tmpSocketPath(&path_buf, &tmp, "klippy.sock");

    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var counter = NotifyCounter{ .needle = "notify_klippy_disconnected" };
    const conn = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, conn);
    nb.conns_obj.attachWriter(io, conn, &counter, NotifyCounter.write);
    var info: methods.ServerInfo = .{};
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.uds_path = path;
    ctx.server_info = &info;
    ctx.remote_methods = &.{"feather_x"};

    const addr = try net.UnixAddress.init(path);
    var fake = FakeKlippy{ .server = try addr.listen(io, .{}), .state = "shutdown" };
    var fake_task = try io.concurrent(FakeKlippy.run, .{ &fake, io });
    try ctx.start();

    var waited: usize = 0;
    while (!ctx.isConnected() and waited < 500) : (waited += 1) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    try std.testing.expect(ctx.isConnected());
    {
        nb.core.lock(io);
        defer nb.core.unlock(io);
        try std.testing.expectEqual(State.shutdown, ctx.state);
        try std.testing.expect(info.klippy_connected);
        try std.testing.expectEqualStrings("shutdown", info.klippy_state);
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var params: std.json.ObjectMap = .empty;
    try params.put(arena.allocator(), "script", .{ .string = "FIRMWARE_RESTART" });
    const result = try ctx.requestOffCore("gcode/script", .{ .object = params }, arena.allocator());
    // Klippy answers a script with `{}`.
    try std.testing.expectEqualStrings("ok", result.string);
    try fake_task.await(io);
    fake.server.deinit(io);
    try std.Io.Dir.cwd().deleteFile(io, path);

    // Methods are registered and heaters queried only when Klippy is ready.
    try std.testing.expect(fake.saw("gcode/subscribe_output"));
    try std.testing.expect(!fake.saw("register_remote_method"));
    try std.testing.expect(!fake.saw("objects/query"));

    // The closed connection is reported once; failed reconnects are silent.
    while (ctx.isConnected() and waited < 1000) : (waited += 1) try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    try std.Io.sleep(io, .fromMilliseconds(2500), .awake);
    try std.testing.expectEqual(@as(u32, 1), counter.count.load(.monotonic));
    {
        nb.core.lock(io);
        defer nb.core.unlock(io);
        try std.testing.expect(!info.klippy_connected);
    }
    ctx.stop(io);
}

test "serveBridge relays over a dedicated Klippy connection" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try tmpSocketPath(&path_buf, &tmp, "klippy.sock");
    const addr = try net.UnixAddress.init(path);
    var klippy_server = try addr.listen(io, .{});
    defer klippy_server.deinit(io);

    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.uds_path = path;
    ctx.connected.store(true, .release);

    // WebSocket over a loopback TCP pair; the test plays the client.
    var tcp = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer tcp.deinit(io);
    const client = try tcp.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server_side = try tcp.accept(io);
    defer server_side.close(io);
    var srbuf: [4096]u8 = undefined;
    var sr = server_side.reader(io, &srbuf);
    var swbuf: [4096]u8 = undefined;
    var sw = server_side.writer(io, &swbuf);
    var ws: std.http.Server.WebSocket = .{ .key = "", .input = &sr.interface, .output = &sw.interface };
    var session: connections.Bridge = .{ .client = server_side };
    try nb.conns_obj.addBridge(io, &session, null);
    defer nb.conns_obj.removeBridge(io, &session);
    var bridge_task = try io.concurrent(KlippyCtx.serveBridge, .{ &ctx, io, &ws, &session, null });

    const klippy_side = try klippy_server.accept(io);
    var krbuf: [512]u8 = undefined;
    var kr = klippy_side.reader(io, &krbuf);
    var kwbuf: [512]u8 = undefined;
    var kw = klippy_side.writer(io, &kwbuf);
    var cwbuf: [256]u8 = undefined;
    var cw = client.writer(io, &cwbuf);
    var crbuf: [512]u8 = undefined;
    var cr = client.reader(io, &crbuf);

    // Client text frame (zero mask key) reaches Klippy as one ETX frame.
    const request = "{\"id\":\"17\",\"method\":\"info\"}";
    try cw.interface.writeAll(&.{ 0x81, 0x80 | request.len, 0, 0, 0, 0 });
    try cw.interface.writeAll(request);
    try cw.interface.flush();
    const got = try framing.read(alloc, &kr.interface);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(request, got);

    // Klippy's reply reaches the client as one text frame.
    const reply = "{\"id\":\"17\",\"result\":{}}";
    try framing.write(&kw.interface, reply);
    try kw.interface.flush();
    const head = try cr.interface.takeArray(2);
    try std.testing.expectEqual(@as(u8, 0x81), head[0]);
    try std.testing.expectEqualStrings(reply, try cr.interface.take(head[1]));

    // Klippy closing the socket closes the WebSocket with 1001.
    klippy_side.close(io);
    const close_head = try cr.interface.takeArray(2);
    try std.testing.expectEqual(@as(u8, 0x88), close_head[0]);
    const close_body = try cr.interface.take(close_head[1]);
    try std.testing.expectEqual(@as(u16, bridge_close_code), std.mem.readInt(u16, close_body[0..2], .big));
    try std.testing.expectEqualStrings(bridge_close_reason, close_body[2..]);
    // The bridge must end even when the client never answers the close frame.
    bridge_task.await(io);
}

test "serveBridge refuses while Klippy is not connected" {
    const alloc = std.testing.allocator;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    var in: std.Io.Reader = .fixed("");
    var out_buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var ws: std.http.Server.WebSocket = .{ .key = "", .input = &in, .output = &out };
    var session: connections.Bridge = .{ .client = undefined };
    ctx.serveBridge(std.testing.io, &ws, &session, null);
    const frame = out.buffered();
    try std.testing.expectEqual(@as(u8, 0x88), frame[0]);
    try std.testing.expectEqualStrings(bridge_close_reason, frame[4..]);
}

test "cloneValue matches deepCopy on parsed JSON without leaks" {
    const alloc = std.testing.allocator;
    const input =
        \\{"config":{"extruder":{"step_pin":"PF13","dir_pin":"!PF12","microsteps":16,"rotation_distance":33.5,"enabled":true,"note":null},"items":[1,2.5,"abc",{"nested":"é水"}]}}
    ;
    const parsed = try json_parse.parse(alloc, input);
    defer parsed.deinit();
    const cloned = try KlippyCtx.cloneValue(alloc, parsed.value);
    defer jv.free(alloc, cloned);
    const copied = try jv.deepCopy(alloc, parsed.value);
    defer jv.free(alloc, copied);
    const cloned_json = try std.json.Stringify.valueAlloc(alloc, cloned, .{});
    defer alloc.free(cloned_json);
    const copied_json = try std.json.Stringify.valueAlloc(alloc, copied, .{});
    defer alloc.free(copied_json);
    try std.testing.expectEqualStrings(copied_json, cloned_json);
}

test "fuzz cloneValue: preserves valid parsed JSON trees" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [64]u8 = undefined;
            const len = smith.sliceWithHash(&buf, 0);
            const parsed = json_parse.parse(alloc, buf[0..len]) catch return;
            defer parsed.deinit();
            if (jv.exceedsDepth(parsed.value, jv.max_value_depth)) return;
            const cloned = try KlippyCtx.cloneValue(alloc, parsed.value);
            defer jv.free(alloc, cloned);
            const expected = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
            defer alloc.free(expected);
            const actual = try std.json.Stringify.valueAlloc(alloc, cloned, .{});
            defer alloc.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }.run, .{});
}

test "extractRawResult extracts values, classifies falsy, and detects errors" {
    switch (extractRawResult("{\"id\":\"1\",\"result\":{\"state\":\"ready\",\"n\":2}}")) {
        .value => |slice| try std.testing.expectEqualStrings("{\"state\":\"ready\",\"n\":2}", slice),
        else => return error.TestUnexpectedResult,
    }
    switch (extractRawResult("{\"result\" : [1, 2, 3] , \"id\":\"2\"}")) {
        .value => |slice| try std.testing.expectEqualStrings("[1, 2, 3]", slice),
        else => return error.TestUnexpectedResult,
    }
    for ([_][]const u8{
        "{\"id\":\"1\",\"result\":null}",
        "{\"id\":\"1\",\"result\":false}",
        "{\"id\":\"1\",\"result\":\"\"}",
        "{\"id\":\"1\",\"result\":[]}",
        "{\"id\":\"1\",\"result\":{}}",
        "{\"id\":\"1\",\"result\":0}",
        "{\"id\":\"1\",\"result\":-0.0}",
        "{\"id\":\"1\",\"result\":0e0}",
        "{\"id\":\"1\",\"result\":{ }}",
    }) |frame| {
        try std.testing.expectEqual(RawResult.falsy, extractRawResult(frame));
    }
    for ([_][]const u8{
        "{\"id\":\"1\",\"error\":{\"message\":\"boom\"}}",
        "{\"id\":\"1\",\"result\":{\"ok\":1},\"error\":\"after\"}",
        "{\"id\":\"1\"}",
    }) |frame| {
        try std.testing.expectEqual(RawResult.err, extractRawResult(frame));
    }
    switch (extractRawResult("{\"id\":\"1\",\"result\":1e-5}")) {
        .value => |slice| try std.testing.expectEqualStrings("1e-5", slice),
        else => return error.TestUnexpectedResult,
    }
    // Escaped top-level key safely falls back to `.none`.
    try std.testing.expectEqual(RawResult.none, extractRawResult("{\"\\u0072esult\":1}"));
}

test "fuzz extractRawResult agrees with parsed JSON result/error classification" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [96]u8 = undefined;
            const len = smith.sliceWithHash(&buf, 0);
            const slice = buf[0..len];
            const parsed = json_parse.parse(alloc, slice) catch {
                _ = extractRawResult(slice);
                return;
            };
            defer parsed.deinit();
            if (parsed.value != .object or jv.exceedsDepth(parsed.value, jv.max_value_depth)) return;
            const got = extractRawResult(slice);
            const res = parsed.value.object.get("result");
            const has_err = parsed.value.object.contains("error");
            switch (got) {
                .none => {},
                .err => try std.testing.expect(res == null or has_err),
                .falsy => {
                    try std.testing.expect(res != null and !has_err);
                    try std.testing.expect(isFalsy(res.?));
                },
                .value => |raw_val| {
                    try std.testing.expect(res != null and !has_err);
                    try std.testing.expect(!isFalsy(res.?));
                    const reparsed = try json_parse.parse(alloc, raw_val);
                    defer reparsed.deinit();
                },
            }
        }
    }.run, .{});
}

test "scanRawReply matches valid replies and falls back on errors, escapes, duplicates, depth, and trailing bytes" {
    const valid = "{\"id\":\"42\",\"result\":{\"state\":\"ready\",\"n\":2}}";
    switch (scanRawReply(valid)) {
        .match => |m| {
            try std.testing.expectEqual(@as(u64, 42), m.id);
            try std.testing.expect(!m.falsy);
            try std.testing.expectEqualStrings("{\"state\":\"ready\",\"n\":2}", valid[m.result_start..][0..m.result_len]);
        },
        .fallback => return error.TestUnexpectedResult,
    }

    const reversed = "{\"result\" : [1, \"a\\nb\", 3] , \"id\":\"7\"}";
    switch (scanRawReply(reversed)) {
        .match => |m| {
            try std.testing.expectEqual(@as(u64, 7), m.id);
            try std.testing.expect(!m.falsy);
            try std.testing.expectEqualStrings("[1, \"a\\nb\", 3]", reversed[m.result_start..][0..m.result_len]);
        },
        .fallback => return error.TestUnexpectedResult,
    }

    const falsy_frame = "{\"id\":\"9\",\"result\":{}}";
    switch (scanRawReply(falsy_frame)) {
        .match => |m| {
            try std.testing.expectEqual(@as(u64, 9), m.id);
            try std.testing.expect(m.falsy);
        },
        .fallback => return error.TestUnexpectedResult,
    }

    // Must fall back on errors, methods, escaped keys, duplicates, missing fields, trailing bytes, invalid UTF-8, or excess depth.
    for ([_][]const u8{
        "{\"id\":\"1\",\"error\":{\"message\":\"boom\"}}",
        "{\"id\":\"1\",\"result\":1,\"error\":\"x\"}",
        "{\"method\":\"notify_status_update\",\"params\":[]}",
        "{\"id\":\"1\",\"\\u0072esult\":1}",
        "{\"\\u0069d\":\"1\",\"result\":1}",
        "{\"id\":\"1\",\"id\":\"2\",\"result\":1}",
        "{\"id\":\"1\",\"result\":1,\"result\":2}",
        "{\"id\":1,\"result\":1}",
        "{\"id\":\"1\"}",
        "{\"result\":1}",
        "{\"id\":\"1\",\"result\":1} trailing",
        "{\"id\":\"1\",\"result\":\"\xff\"}",
        "[]",
    }) |frame| {
        try std.testing.expectEqual(RawReplyScan.fallback, scanRawReply(frame));
    }

    // Nesting depth > jv.max_value_depth must fall back.
    var deep_buf: [256]u8 = undefined;
    var pos: usize = 0;
    const prefix = "{\"id\":\"1\",\"result\":";
    @memcpy(deep_buf[pos..][0..prefix.len], prefix);
    pos += prefix.len;
    @memset(deep_buf[pos..][0..101], '[');
    pos += 101;
    @memset(deep_buf[pos..][0..101], ']');
    pos += 101;
    deep_buf[pos] = '}';
    pos += 1;
    try std.testing.expectEqual(RawReplyScan.fallback, scanRawReply(deep_buf[0..pos]));
}

test "fuzz scanRawReply agrees with json_parse on matched frames" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [128]u8 = undefined;
            const len = smith.sliceWithHash(&buf, 0);
            const slice = buf[0..len];
            switch (scanRawReply(slice)) {
                .fallback => {},
                .match => |m| {
                    const parsed = try json_parse.parse(alloc, slice);
                    defer parsed.deinit();
                    try std.testing.expect(parsed.value == .object);
                    try std.testing.expect(!jv.exceedsDepth(parsed.value, jv.max_value_depth));
                    try std.testing.expect(!parsed.value.object.contains("method"));
                    try std.testing.expect(!parsed.value.object.contains("error"));
                    const id = parsed.value.object.get("id").?;
                    try std.testing.expect(id == .string);
                    try std.testing.expectEqual(m.id, try std.fmt.parseInt(u64, id.string, 10));
                    const res = parsed.value.object.get("result").?;
                    try std.testing.expectEqual(m.falsy, isFalsy(res));
                    const raw_val = slice[m.result_start..][0..m.result_len];
                    const reparsed = try json_parse.parse(alloc, raw_val);
                    defer reparsed.deinit();
                },
            }
        }
    }.run, .{});
}

test "buildFilteredPublishJson strips configfile config/settings and empty objects" {
    const alloc = std.testing.allocator;
    const raw =
        \\{"eventtime":12.5,"status":{"webhooks":{"state":"ready"},"gcode_macro A":{},"gcode_macro B":{  },"configfile":{"config":{"printer":{}},"settings":{"printer":{}},"save_config_pending":false},"extruder":{"temperature":21.5}}}
    ;
    const filtered = (try buildFilteredPublishJson(alloc, raw)).?;
    defer alloc.free(filtered.json);
    try std.testing.expect(filtered.cf_end > filtered.cf_start);
    const parsed = try json_parse.parse(alloc, filtered.json);
    defer parsed.deinit();
    const st = parsed.value.object.get("status").?.object;
    try std.testing.expect(st.contains("webhooks"));
    try std.testing.expect(st.contains("extruder"));
    try std.testing.expect(!st.contains("gcode_macro A"));
    try std.testing.expect(!st.contains("gcode_macro B"));
    const cf = st.get("configfile").?.object;
    try std.testing.expect(!cf.contains("config"));
    try std.testing.expect(!cf.contains("settings"));
    try std.testing.expectEqual(false, cf.get("save_config_pending").?.bool);
}

test "filterRawSubscribeResult matches connections.filterStatus for null and field-list subs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"eventtime":42.25,"status":{"webhooks":{"state":"ready"},"toolhead":{"position":[1,2,3,4],"homed_axes":"xyz"},"configfile":{"config":{"a":1},"warnings":[]},"ignored":{"x":1}}}
    ;
    const subs = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"toolhead":["position","position","missing"],"configfile":null,"webhooks":[]}
    , .{});
    const pub_res = (try buildFilteredPublishJson(a, raw)).?;
    const out = (try filterRawSubscribeResult(a, raw, subs.object, false, pub_res.cf_start, pub_res.cf_end)).?;
    const got = try json_parse.parse(a, out);
    const expected_full = try json_parse.parse(a, raw);
    const expected_st = try connections.filterStatus(a, subs.object, expected_full.value.object.get("status").?, true);
    const got_st = got.value.object.get("status").?;
    try std.testing.expectEqual(expected_st.object.count(), got_st.object.count());
    try std.testing.expect(got_st.object.get("toolhead").?.object.contains("position"));
    try std.testing.expect(!got_st.object.get("toolhead").?.object.contains("homed_axes"));
    try std.testing.expectEqual(@as(usize, 0), got_st.object.get("webhooks").?.object.count());
    try std.testing.expect(got_st.object.get("configfile").?.object.contains("config"));
    try std.testing.expect(!got_st.object.contains("ignored"));
}

test "fuzz buildFilteredPublishJson and filterRawSubscribeResult never crash and emit valid JSON" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [160]u8 = undefined;
            const len = smith.sliceWithHash(&buf, 0);
            const slice = buf[0..len];
            if (!std.unicode.utf8ValidateSlice(slice)) return;
            if (try buildFilteredPublishJson(a, slice)) |pub_res| {
                const parsed = try json_parse.parse(a, pub_res.json);
                defer parsed.deinit();
            }
            var subs: std.json.ObjectMap = .empty;
            try subs.put(a, "a", .null);
            if (try filterRawSubscribeResult(a, slice, subs, false, 0, 0)) |filt_json| {
                const parsed = try json_parse.parse(a, filt_json);
                defer parsed.deinit();
            }
        }
    }.run, .{});
}

test "handshake shutdown transition emits notify_klippy_shutdown instead of ready" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const nb = try NullBus.init(alloc);
    defer nb.deinit(alloc);
    var shutdown_counter = NotifyCounter{ .needle = "notify_klippy_shutdown" };
    var ready_counter = NotifyCounter{ .needle = "notify_klippy_ready" };
    const c1 = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, c1);
    nb.conns_obj.attachWriter(io, c1, &shutdown_counter, NotifyCounter.write);
    const c2 = try nb.conns_obj.add(io, false);
    defer nb.conns_obj.remove(io, c2);
    nb.conns_obj.attachWriter(io, c2, &ready_counter, NotifyCounter.write);

    var ctx = try KlippyCtx.init(alloc, &nb.bus);
    defer ctx.deinit();
    ctx.setIo(io);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const sub_shutdown = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        "{\"eventtime\":1,\"status\":{\"webhooks\":{\"state\":\"shutdown\",\"state_message\":\"Load cell tripped\"}}}",
        .{},
    );

    nb.core.lock(io);
    defer nb.core.unlock(io);
    _ = ctx.setState(.ready);
    ctx.seedSubscribedStatusLocked(io, sub_shutdown);
    try std.testing.expectEqual(State.shutdown, ctx.state);
    try std.testing.expectEqualStrings("Load cell tripped", ctx.state_message[0..ctx.state_message_len]);

    // Transition ready -> shutdown during handshake emits notify_klippy_shutdown once.
    ctx.handshakeCompleteLocked(io, .ready);
    try std.testing.expectEqual(@as(u32, 1), shutdown_counter.count.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), ready_counter.count.load(.monotonic));

    // Starting already in shutdown does not emit a duplicate shutdown notification.
    ctx.handshakeCompleteLocked(io, .shutdown);
    try std.testing.expectEqual(@as(u32, 1), shutdown_counter.count.load(.monotonic));
}
