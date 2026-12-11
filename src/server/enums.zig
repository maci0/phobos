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
