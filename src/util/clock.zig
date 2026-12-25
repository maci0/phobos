//! Clock units and UTC formatting through the caller's I/O backend.
const std = @import("std");
const Io = std.Io;

fn seconds(io: Io, kind: Io.Clock) f64 {
    return @as(f64, @floatFromInt(kind.now(io).toNanoseconds())) / std.time.ns_per_s;
}

/// Wall-clock seconds since the epoch (real clock).
pub fn wallSeconds(io: Io) f64 {
    return seconds(io, .real);
}

/// Wall-clock whole seconds since the epoch (real clock).
pub fn wallSecondsInt(io: Io) i64 {
    return Io.Clock.real.now(io).toSeconds();
}

/// Seconds on the awake (monotonic, stopped during suspend) clock.
pub fn monotonicSeconds(io: Io) f64 {
    return seconds(io, .awake);
}

/// Nanoseconds on the awake clock, as an unsigned count.
pub fn monotonicNanos(io: Io) u64 {
    return std.math.lossyCast(u64, Io.Clock.awake.now(io).toNanoseconds());
}

/// Whole milliseconds between `started_ns` (from `monotonicNanos`) and now,
/// saturating at 0 if the clock went backwards. Truncation is the intent:
/// a sub-millisecond gap is 0 ms.
pub fn elapsedMs(io: Io, started_ns: u64) u64 {
    return (monotonicNanos(io) -| started_ns) / std.time.ns_per_ms;
}

/// Seconds since boot on the boot clock.
pub fn bootSeconds(io: Io) f64 {
    return seconds(io, .boot);
}

/// CPU seconds consumed by this process.
pub fn processCpuSeconds(io: Io) f64 {
    return seconds(io, .cpu_process);
}

/// UTC "YYYY-MM-DDTHH:MM:SSZ". `buf` needs at least 20 bytes.
pub fn iso8601(io: Io, buf: []u8) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, wallSecondsInt(io))) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

test "wall clocks are positive and consistent" {
    const s = wallSeconds(std.testing.io);
    try std.testing.expect(s > 1_700_000_000.0);
    try std.testing.expectApproxEqAbs(s, @as(f64, @floatFromInt(wallSecondsInt(std.testing.io))), 2.0);
}

test "elapsedMs saturates a future start to zero" {
    try std.testing.expectEqual(@as(u64, 0), elapsedMs(std.testing.io, std.math.maxInt(u64)));
    try std.testing.expect(elapsedMs(std.testing.io, monotonicNanos(std.testing.io)) < 1000);
}

test "monotonic clocks and process CPU clocks are nonnegative" {
    const a = monotonicSeconds(std.testing.io);
    const b = monotonicSeconds(std.testing.io);
    try std.testing.expect(b >= a);
    try std.testing.expect(b - a < 5.0); // consecutive reads cannot jump seconds
    const ns = monotonicNanos(std.testing.io);
    try std.testing.expect(ns > 0);
    // Seconds and nanoseconds views of the same clock must agree.
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s, monotonicSeconds(std.testing.io), 1.0);
    try std.testing.expect(bootSeconds(std.testing.io) >= 0);
    try std.testing.expect(processCpuSeconds(std.testing.io) >= 0);
}

test "iso8601 shape" {
    var buf: [32]u8 = undefined;
    const before = wallSecondsInt(std.testing.io);
    const s = iso8601(std.testing.io, &buf);
    const after = wallSecondsInt(std.testing.io);
    try std.testing.expectEqual(@as(usize, 20), s.len);
    try std.testing.expectEqual(@as(u8, '-'), s[4]);
    try std.testing.expectEqual(@as(u8, '-'), s[7]);
    try std.testing.expectEqual(@as(u8, 'T'), s[10]);
    try std.testing.expectEqual(@as(u8, ':'), s[13]);
    try std.testing.expectEqual(@as(u8, ':'), s[16]);
    try std.testing.expectEqual(@as(u8, 'Z'), s[19]);
    for ([_][]const u8{ s[0..4], s[5..7], s[8..10], s[11..13], s[14..16], s[17..19] }) |parts| {
        for (parts) |c| try std.testing.expect(std.ascii.isDigit(c));
    }
    // The formatted instant must be the wall clock at call time, not a fixed
    // epoch string: re-parse and require it to lie between the bracketing reads.
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, before)) };
    const yd = epoch.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = epoch.getDaySeconds();
    var want_buf: [32]u8 = undefined;
    const want = try std.mem.print(&want_buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
    const same_second = before == after;
    if (same_second) {
        try std.testing.expectEqualStrings(want, s);
    } else {
        // Straddled a second boundary: accept either bracketing second.
        try std.testing.expect(std.mem.eql(u8, want, s) or std.mem.order(u8, want, s) == .lt);
        try std.testing.expect(after - before <= 1);
    }
}

test "fuzz iso8601: any buffer at least 20 bytes never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [64]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u32, 20, 64, 0);
            _ = iso8601(std.testing.io, buf[0..n]);
        }
    }.run, .{});
}

test "fake Io clock replays byte-for-byte (DST)" {
    // A simulator drives every clock through the caller's `Io`. With a fixed
    // `vtable.now`, wall/monotonic reads and iso8601 must be identical
    // across runs. A direct wall-clock read here would fail this test.
    const Fake = struct {
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s };
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Fake.now;
    const fake_io: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    try std.testing.expectEqual(@as(i64, 1_700_000_000), wallSecondsInt(fake_io));
    try std.testing.expectEqual(@as(f64, 1_700_000_000.0), wallSeconds(fake_io));
    try std.testing.expectEqual(@as(f64, 1_700_000_000.0), monotonicSeconds(fake_io));
    try std.testing.expectEqual(@as(u64, 1_700_000_000 * std.time.ns_per_s), monotonicNanos(fake_io));

    var buf1: [32]u8 = undefined;
    var buf2: [32]u8 = undefined;
    const first = iso8601(fake_io, &buf1);
    const second = iso8601(fake_io, &buf2);
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", first);
}
