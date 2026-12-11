//! Shared routing enums: `RequestType` and `TransportType`.
//!
//! Declared here, below both the dispatcher (`src/jsonrpc.zig`) and the
//! registry (`src/server/registry.zig`), so neither has to import the other
//! for these values. `registry` re-exports them; `jsonrpc` consumes them
//! directly. Declaration order of `RequestType` is significant: it drives
//! the iteration order used when deriving multi-verb JSON-RPC method names.
const std = @import("std");

/// HTTP request verbs we route on.
pub const RequestType = enum {
    GET,
    POST,
    DELETE,

    /// Lower-cased verb name used as the JSON-RPC method-name prefix.
    pub fn prefix(self: RequestType) []const u8 {
        return switch (self) {
            .GET => "get_",
            .POST => "post_",
            .DELETE => "delete_",
        };
    }

    /// Map an `std.http.Method` to our `RequestType`, or null if unsupported.
    pub fn fromHttp(m: std.http.Method) ?RequestType {
        return switch (m) {
            .GET => .GET,
            .POST => .POST,
            .DELETE => .DELETE,
            else => null,
        };
    }
};

/// Transport channels an endpoint is reachable over.
pub const TransportType = enum {
    HTTP,
    WEBSOCKET,
    MQTT,
    INTERNAL,
};

const testing = std.testing;

// Declaration order is load-bearing (registry derives multi-verb method
// names in it), and fromHttp/prefix drive all HTTP routing: PUT/HEAD must
// stay unrouted (null), not alias to GET/POST.
test "RequestType: prefix, fromHttp, and declaration order" {
    try testing.expectEqualStrings("get_", RequestType.GET.prefix());
    try testing.expectEqualStrings("post_", RequestType.POST.prefix());
    try testing.expectEqualStrings("delete_", RequestType.DELETE.prefix());
    try testing.expectEqual(RequestType.GET, RequestType.fromHttp(.GET).?);
    try testing.expectEqual(RequestType.POST, RequestType.fromHttp(.POST).?);
    try testing.expectEqual(RequestType.DELETE, RequestType.fromHttp(.DELETE).?);
    inline for (.{ std.http.Method.PUT, std.http.Method.HEAD, std.http.Method.OPTIONS, std.http.Method.PATCH }) |m| {
        try testing.expectEqual(@as(?RequestType, null), RequestType.fromHttp(m));
    }
    try testing.expectEqual(@as(usize, 0), @backingInt(RequestType.GET));
    try testing.expectEqual(@as(usize, 1), @backingInt(RequestType.POST));
    try testing.expectEqual(@as(usize, 2), @backingInt(RequestType.DELETE));
    // (declaration order is pinned above)
}

test "fuzz RequestType.fromHttp: arbitrary method tags route only routed verbs" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const tag = smith.valueRangeAtMostWithHash(u4, 0, 15, 0);
            const method: std.http.Method = @fromBackingInt(tag);
            const routed: ?RequestType = switch (method) {
                .GET => .GET,
                .POST => .POST,
                .DELETE => .DELETE,
                else => null,
            };
            try testing.expectEqual(routed, RequestType.fromHttp(method));
            if (RequestType.fromHttp(method)) |rt| {
                try testing.expect(rt.prefix().len > 0);
                try testing.expectEqualStrings(switch (rt) {
                    .GET => "get_",
                    .POST => "post_",
                    .DELETE => "delete_",
                }, rt.prefix());
                try testing.expectEqual(rt, RequestType.fromHttp(switch (rt) {
                    .GET => std.http.Method.GET,
                    .POST => std.http.Method.POST,
                    .DELETE => std.http.Method.DELETE,
                }).?);
            }
        }
    }.run, .{});
}
