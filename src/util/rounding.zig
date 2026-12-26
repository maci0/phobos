//! Round-half-even of binary64 to decimal precision, matching Python `round(x, ndigits)`:
//! retains binary64 decimal tie direction, ties go even, zero keeps input sign.
//! Shared by `history` (negative precision allowed) and `paneldue` (non-negative).

const std = @import("std");

/// Round `value` to `precision` decimal digits (negative = tens/hundreds/...).
/// Non-finite inputs or binary64-overflowing results return `value` unchanged.
pub fn roundHalfEven(value: f64, precision: i64) f64 {
    if (!std.math.isFinite(value)) return value;
    // Fast path for precision 0..7 and |value| <= 1e8: Dekker error-free two-product
    // in f64 (avoids soft f128 on ARM32) preserving binary64 tie direction (2.675 -> 2.67);
    // `c * value` cannot overflow and `scale` (<= 1e7 < 2^24) needs no split.
    if (precision >= 0 and precision <= 7 and @abs(value) <= 1e8) {
        const scales = [_]f64{ 1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000 };
        const scale = scales[@intCast(precision)];
        const hi = value * scale;
        // Dekker split of `value` (27-bit hi, 26-bit lo); `scale` fits in <= 24 bits.
        const c: f64 = 134_217_729.0; // 2^27 + 1
        const t = c * value;
        const v_hi = t - (t - value);
        const v_lo = value - v_hi;
        const lo = ((v_hi * scale) - hi) + (v_lo * scale);
        const lower = @floor(hi);
        const rounded = if (hi == lower and lo < 0)
            lower
        else blk: {
            const rem = hi - lower;
            if (rem < 0.5 or (rem == 0.5 and (lo < 0 or (lo == 0 and @mod(lower, 2) == 0))))
                break :blk lower;
            break :blk lower + 1;
        };
        return std.math.copysign(@abs(rounded / scale), value);
    }
    return roundHalfEvenF128(value, precision);
}

fn roundHalfEvenF128(value: f64, precision: i64) f64 {
    if (precision > 323) return value;
    if (precision < -308) return std.math.copysign(@as(f64, 0), value);
    var exponent: u16 = @intCast(@abs(precision));
    var base: f128 = 10;
    var scale: f128 = 1;
    while (exponent != 0) : (exponent >>= 1) {
        if (exponent & 1 != 0) scale *= base;
        base *= base;
    }
    if (precision < 0) scale = 1 / scale;
    const scaled = @as(f128, value) * scale;
    const lower = @floor(scaled);
    const fraction = scaled - lower;
    const rounded = if (fraction < 0.5 or (fraction == 0.5 and @mod(lower, 2) == 0)) lower else lower + 1;
    const result: f64 = @floatCast(std.math.copysign(@abs(rounded / scale), value));
    return if (std.math.isFinite(result)) result else value;
}

test "roundHalfEven: exact ties to even, binary64 ties keep direction" {
    try std.testing.expectEqual(@as(f64, 2), roundHalfEven(2.5, 0));
    try std.testing.expectEqual(@as(f64, 4), roundHalfEven(3.5, 0));
    try std.testing.expectEqual(@as(f64, -2), roundHalfEven(-2.5, 0));
    try std.testing.expectEqual(@as(f64, 2.67), roundHalfEven(2.675, 2));
    try std.testing.expectEqual(@as(f64, 43.12), roundHalfEven(43.125, 2));
    try std.testing.expectEqual(@as(f64, 50.5), roundHalfEven(50.55, 1));
    try std.testing.expectEqual(@as(f64, 120), roundHalfEven(125, -1));
    try std.testing.expectEqual(@as(f64, 0), roundHalfEven(5e-324, 309));
    try std.testing.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(roundHalfEven(-1, -400))));
    try std.testing.expectEqual(std.math.floatMax(f64), roundHalfEven(std.math.floatMax(f64), 3));
}

test "fuzz roundHalfEven: fast Dekker path matches f128 reference bit-for-bit" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const bits = smith.valueWithHash(u64, 0);
            const value: f64 = @bitCast(bits);
            const precision = smith.valueRangeAtMostWithHash(i64, 0, 7, 1);
            if (!std.math.isFinite(value) or @abs(value) > 1e8) return;
            const fast = roundHalfEven(value, precision);
            const ref = roundHalfEvenF128(value, precision);
            try std.testing.expectEqual(@as(u64, @bitCast(ref)), @as(u64, @bitCast(fast)));
        }
    }.run, .{});
}

test "fuzz roundHalfEven: finite in, finite-or-input out, sign of zero kept" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const mantissa = @as(f64, @floatFromInt(smith.valueRangeAtMostWithHash(i32, -1_000_000, 1_000_000, 0)));
            const exponent = smith.valueRangeAtMostWithHash(i32, -300, 300, 1);
            const value = mantissa * std.math.pow(f64, 10, @floatFromInt(exponent));
            const precision = smith.valueRangeAtMostWithHash(i64, -320, 320, 2);
            const result = roundHalfEven(value, precision);
            if (!std.math.isFinite(value)) {
                try std.testing.expectEqual(value, result);
            } else {
                try std.testing.expect(std.math.isFinite(result));
                if (result == 0) try std.testing.expectEqual(std.math.signbit(value), std.math.signbit(result));
            }
        }
    }.run, .{});
}
