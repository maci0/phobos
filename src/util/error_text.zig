//! The text a request handler gives with an error, for the reply to its client.
//! Zig errors carry no data, so the text waits in the handler's thread until
//! `jsonrpc.handlerErrorReply` takes it. An error returned without `fail` keeps
//! the general text of `jsonrpc.errorReply`.
//!
//! The text reaches the client: no absolute paths, secrets or raw system errors.

const std = @import("std");
const unicode_case = @import("unicode_case.zig");

pub const Reason = struct {
    text: []const u8,
    /// Replaces the status that the error maps to.
    status: ?std.http.Status,
};

threadlocal var buffer: [512]u8 = undefined;
threadlocal var length: usize = 0;
threadlocal var pending: ?anyerror = null;
threadlocal var pending_status: ?std.http.Status = null;

/// `err`, with a text for its reply. A text over 512 bytes is cut.
pub fn fail(err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    set(err, null, fmt, args);
    return err;
}

/// `fail` with another HTTP status than the one `err` maps to.
pub fn failWith(err: anytype, status: std.http.Status, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    set(err, status, fmt, args);
    return err;
}

fn set(err: anyerror, status: ?std.http.Status, comptime fmt: []const u8, args: anytype) void {
    var w: std.Io.Writer = .fixed(&buffer);
    w.print(fmt, args) catch {}; // Cut: the buffer holds the start of the text.
    length = unicode_case.truncateUtf8(w.buffered(), buffer.len).len;
    pending = err;
    pending_status = status;
}

/// Forget the text of an earlier request. Call before running a handler.
pub fn clear() void {
    pending = null;
}

/// The text given with `err`, once. Null when the handler returned another
/// error than the last one that got a text. Valid until the next `fail`.
pub fn take(err: anyerror) ?Reason {
    defer clear();
    if (pending == null or pending.? != err) return null;
    return .{ .text = buffer[0..length], .status = pending_status };
}

const testing = std.testing;

test "take returns the text of the same error once" {
    clear();
    try testing.expectEqual(null, take(error.NotFound));
    try testing.expectEqual(error.NotFound, fail(error.NotFound, "Webcam {s} not found", .{"front"}));
    const reason = take(error.NotFound).?;
    try testing.expectEqualStrings("Webcam front not found", reason.text);
    try testing.expectEqual(null, reason.status);
    try testing.expectEqual(null, take(error.NotFound));

    try testing.expectEqual(error.NotFound, failWith(error.NotFound, .bad_request, "No valid device named {s}", .{"psu"}));
    try testing.expectEqual(std.http.Status.bad_request, take(error.NotFound).?.status.?);
}

test "a text does not outlive its request or another error" {
    fail(error.InvalidParams, "old", .{}) catch {};
    clear();
    try testing.expectEqual(null, take(error.InvalidParams));
    fail(error.InvalidParams, "old", .{}) catch {};
    try testing.expectEqual(null, take(error.Forbidden));
    try testing.expectEqual(null, take(error.InvalidParams));
}

test "a long text is cut between characters" {
    const long: [300][2]u8 = @splat("\u{e9}".*);
    fail(error.InvalidParams, "x{s}", .{@as([]const u8, @ptrCast(&long))}) catch {};
    const text = take(error.InvalidParams).?.text;
    try testing.expectEqual(511, text.len);
    try testing.expect(std.unicode.utf8ValidateSlice(text));
}

test "fuzz fail: every text is valid UTF-8 within the limit" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [700]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            const status: ?std.http.Status = if (smith.value(bool)) .bad_request else null;
            if (status) |s| {
                failWith(error.InvalidParams, s, "[{s}]", .{text}) catch {};
            } else fail(error.InvalidParams, "[{s}]", .{text}) catch {};
            if (smith.value(bool)) {
                clear();
                return testing.expectEqual(null, take(error.InvalidParams));
            }
            const reason = take(error.InvalidParams).?;
            try testing.expectEqual(status, reason.status);
            try testing.expect(reason.text.len <= buffer.len);
            try testing.expect(std.unicode.utf8ValidateSlice(reason.text));
            try testing.expectEqual('[', reason.text[0]);
        }
    }.run, .{});
}
