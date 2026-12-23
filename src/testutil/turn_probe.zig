//! Checks when a handler lets the connection's next request start.

const std = @import("std");
const turn = @import("../server/turn.zig");

/// A turn that records whether `started(context)` held at each `pass`.
pub fn TurnProbe(comptime Context: type, comptime started: fn (Context) bool) type {
    return struct {
        turn: turn.Turn = .{ .pass = pass },
        context: Context,
        early: usize = 0,
        passed: usize = 0,

        fn pass(held: *turn.Turn) void {
            const self: *@This() = @fieldParentPtr("turn", held);
            if (started(self.context)) self.passed += 1 else self.early += 1;
        }

        pub fn install(self: *@This()) void {
            turn.current = &self.turn;
        }

        /// Remove it, and expect that it was passed `count` times, each after
        /// the start.
        pub fn expectPassed(self: *@This(), count: usize) !void {
            turn.current = null;
            try std.testing.expectEqual(0, self.early);
            try std.testing.expectEqual(count, self.passed);
        }
    };
}

test "TurnProbe tells an early pass from a later one" {
    var started = false;
    var probe: TurnProbe(*bool, struct {
        fn check(flag: *bool) bool {
            return flag.*;
        }
    }.check) = .{ .context = &started };
    probe.install();
    turn.pass();
    try std.testing.expectError(error.TestExpectedEqual, probe.expectPassed(1));
    turn.pass();
    probe = .{ .context = &started };
    probe.install();
    started = true;
    turn.pass();
    try probe.expectPassed(1);
}
