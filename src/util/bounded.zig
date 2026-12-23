//! Operations that std.Io cannot bound itself, raced against a timeout. The
//! installed `std.Io.Threaded` backend panics on a socket connect timeout and
//! has none for a whole HTTP exchange or a terminal write.

const std = @import("std");
const Io = std.Io;

fn Bounded(comptime function: anytype) type {
    const result = @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union;
    return (result.error_set || Io.Cancelable || Io.ConcurrentError || error{Timeout})!result.payload;
}

/// Call `function` as a concurrent task. When `timeout` expires the task is
/// canceled and joined, so it may borrow from the caller. Its result is then
/// dropped: `function` must not return something the caller has to release.
pub fn run(io: Io, timeout: Io.Timeout, comptime function: anytype, args: anytype) Bounded(function) {
    const Outcome = union(enum) {
        done: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        expired: Io.Cancelable!void,
    };
    var outcomes: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &outcomes);
    defer select.cancelDiscard();
    try select.concurrent(.done, function, args);
    try select.concurrent(.expired, Io.Timeout.sleep, .{ timeout, io });
    switch (try select.await()) {
        .done => |result| return result,
        .expired => |result| {
            try result;
            return error.Timeout;
        },
    }
}

/// TCP connect to the address or name `host`. `.none` waits without bound.
pub fn connectTcp(io: Io, timeout: Io.Timeout, host: []const u8, port: u16) !Io.net.Stream {
    if (timeout == .none) return connectOnce(io, host, port);
    const Outcome = union(enum) { connected: anyerror!Io.net.Stream, expired: Io.Cancelable!void };
    var outcomes: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &outcomes);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .connected => |result| if (result) |stream| stream.close(io) else |_| {},
        .expired => {},
    };
    try select.concurrent(.connected, connectOnce, .{ io, host, port });
    try select.concurrent(.expired, Io.Timeout.sleep, .{ timeout, io });
    switch (try select.await()) {
        .connected => |result| return result,
        .expired => |result| {
            try result;
            return error.ConnectTimeout;
        },
    }
}

fn connectOnce(io: Io, host: []const u8, port: u16) !Io.net.Stream {
    return if (Io.net.IpAddress.parse(host, port)) |ip|
        ip.connect(io, .{ .mode = .stream })
    else |_|
        (try Io.net.HostName.init(host)).connect(io, port, .{ .mode = .stream });
}

const testing = std.testing;

test "run returns the result, the error or the timeout and joins the task" {
    const Task = struct {
        fn finish(value: u8) error{Odd}!u8 {
            return if (value % 2 == 0) value else error.Odd;
        }
        fn wait(io: Io, joined: *bool) Io.Cancelable!void {
            defer joined.* = true;
            var never: Io.Event = .unset;
            try never.wait(io);
        }
    };
    const io = testing.io;
    const second: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    try testing.expectEqual(4, try run(io, second, Task.finish, .{4}));
    try testing.expectError(error.Odd, run(io, second, Task.finish, .{3}));
    var joined = false;
    try testing.expectError(error.Timeout, run(io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }, Task.wait, .{ io, &joined }));
    try testing.expect(joined);
}

test "connectTcp reaches a listener and refuses a malformed name" {
    const io = testing.io;
    var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const second: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    for ([_]Io.Timeout{ second, .none }) |timeout| {
        const stream = try connectTcp(io, timeout, "127.0.0.1", server.socket.address.getPort());
        stream.close(io);
    }
    try testing.expectError(error.InvalidHostName, connectTcp(io, second, "bad host", 80));
}

test "fuzz connectTcp refuses arbitrary host text without a crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var host: [16]u8 = undefined;
            smith.bytesWithHash(&host, 0);
            // Never a valid address or name, so nothing is resolved.
            host[0] = ' ';
            if (connectTcp(testing.io, .none, &host, 1)) |_| return error.TestUnexpectedResult else |_| {}
        }
    }.run, .{});
}
