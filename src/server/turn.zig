//! Order of the requests that one WebSocket connection sends.
//!
//! A connection starts its requests in the order it received them. The running
//! request holds the turn until it has only to wait: for Klippy's answer, for
//! an agent, or for slow work outside Core. The next request then starts. So
//! Klippy gets the requests of a connection in order, however long each takes.

/// What the request running on this thread does with its turn. A handler gets
/// no request context, and it runs on the thread of its transport task.
pub const Turn = struct {
    /// Called on the request's own thread, or on one that it waits for.
    /// Possibly more than once.
    pass: *const fn (*Turn) void,
    /// False when the request must end once it is sent to Klippy.
    awaits_reply: bool = true,
    /// The connection's latest change to files that had to wait for other
    /// changes, as its `Changes.done` target. Used only while holding the turn.
    waiting_change: ?*u64 = null,
    /// File listings/reads running off Core on this connection. Guarded by
    /// `FileCtx.changes.mutex`.
    active_reads: ?*usize = null,
};

/// Null outside a WebSocket request.
pub threadlocal var current: ?*Turn = null;

/// Let the connection's next request start.
pub fn pass() void {
    if (current) |turn| turn.pass(turn);
}

pub fn awaitsReply() bool {
    return if (current) |turn| turn.awaits_reply else true;
}

fn keep(_: *Turn) void {}

/// For a request that must not wait for Klippy and has no turn to pass.
pub fn sendOnly() Turn {
    return .{ .pass = keep, .awaits_reply = false };
}

const std = @import("std");

test "pass reaches the current turn only" {
    const Counted = struct {
        turn: Turn = .{ .pass = count },
        passed: usize = 0,

        fn count(turn: *Turn) void {
            const self: *@This() = @fieldParentPtr("turn", turn);
            self.passed += 1;
        }
    };
    var counted: Counted = .{};
    pass();
    try std.testing.expect(awaitsReply());
    {
        current = &counted.turn;
        defer current = null;
        pass();
        try std.testing.expect(awaitsReply());
    }
    pass();
    try std.testing.expectEqual(1, counted.passed);
    var sent = sendOnly();
    current = &sent;
    defer current = null;
    pass();
    try std.testing.expect(!awaitsReply());
}

test "fuzz turn: only the installed turn is passed" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var turns = [_]Turn{ sendOnly(), .{ .pass = keep } };
            defer current = null;
            for (0..16) |_| {
                const choice = smith.valueRangeAtMostWithHash(u8, 0, 2, 0);
                current = if (choice == 2) null else &turns[choice];
                pass();
                try std.testing.expectEqual(choice != 0, awaitsReply());
            }
        }
    }.run, .{});
}
