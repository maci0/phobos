//! Python's spelling of a float, which clients see in template output and MQTT
//! payloads.

const std = @import("std");

/// Write `value` as Python's `repr` does: the shortest spelling that reads back
/// unchanged, with `.0` on integral values and a signed, two-digit exponent.
pub fn write(w: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    var buf: [std.fmt.float.min_buffer_size]u8 = undefined;
    if (!std.math.isFinite(value)) return w.writeAll(std.fmt.float.render(&buf, value, .{}) catch unreachable);
    const absolute = @abs(value);
    if (absolute >= 1e16 or (absolute != 0 and absolute < 1e-4)) {
        const text = std.fmt.float.render(&buf, value, .{}) catch unreachable;
        const e = std.mem.findScalar(u8, text, 'e').?;
        const exponent = std.fmt.parseInt(i16, text[e + 1 ..], 10) catch unreachable;
        try w.writeAll(text[0 .. e + 1]);
        try w.writeByte(if (exponent < 0) '-' else '+');
        try w.print("{d:0>2}", .{@abs(exponent)});
    } else {
        const text = std.fmt.float.render(&buf, value, .{ .mode = .decimal }) catch unreachable;
        try w.writeAll(text);
        if (std.mem.findScalar(u8, text, '.') == null) try w.writeAll(".0");
    }
}

test "write matches Python repr" {
    const Case = struct { f64, []const u8 };
    for ([_]Case{
        .{ 21, "21.0" },                                   .{ -0.0, "-0.0" },   .{ 0.1, "0.1" },    .{ 1e15, "1000000000000000.0" }, .{ 1e16, "1e+16" },
        .{ 123456789012345680, "1.2345678901234568e+17" }, .{ 1e-4, "0.0001" }, .{ 1e-5, "1e-05" }, .{ 1.5e300, "1.5e+300" },        .{ std.math.inf(f64), "inf" },
        .{ std.math.nan(f64), "nan" },
    }) |case| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try write(&w, case[0]);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "fuzz write preserves every finite f64 value and signed zero" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const value: f64 = @bitCast(std.mem.readInt(u64, &bytes, .little));
            var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer writer.deinit();
            try write(&writer.writer, value);
            const parsed = try std.fmt.parseFloat(f64, writer.written());
            if (std.math.isNan(value)) {
                try std.testing.expect(std.math.isNan(parsed));
            } else {
                try std.testing.expectEqual(@as(u64, @bitCast(value)), @as(u64, @bitCast(parsed)));
            }
        }
    }.run, .{});
}
