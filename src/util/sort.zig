//! Compact type-erased stable sort replacing `std.mem.sort` (`std.sort.block`).
//! One shared implementation (~1.5 KiB) replaces ~450 KiB of monomorphized
//! `sort.block` instantiations across the binary while remaining 100% stable
//! and allocation-free.
const std = @import("std");

const LessFn = *const fn (ctx: *const anyopaque, a: *const anyopaque, b: *const anyopaque) bool;

/// Stably sorts `items` in place without heap allocation.
pub inline fn stable(
    comptime T: type,
    items: []T,
    context: anytype,
    comptime lessThan: fn (@TypeOf(context), T, T) bool,
) void {
    if (items.len < 2 or @sizeOf(T) == 0) return;
    const Ctx = @TypeOf(context);
    const Adapter = struct {
        fn less(ctx_ptr: *const anyopaque, a_ptr: *const anyopaque, b_ptr: *const anyopaque) bool {
            const ctx: Ctx = if (@sizeOf(Ctx) == 0) undefined else @as(*const Ctx, @ptrCast(@alignCast(ctx_ptr))).*;
            const a: *const T = @ptrCast(@alignCast(a_ptr));
            const b: *const T = @ptrCast(@alignCast(b_ptr));
            return lessThan(ctx, a.*, b.*);
        }
    };
    var ctx_copy = context;
    stableBytes(@ptrCast(items.ptr), items.len, @sizeOf(T), @ptrCast(&ctx_copy), Adapter.less);
}

fn swapRanges(a: [*]u8, b: [*]u8, len: usize) void {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const tmp = a[i];
        a[i] = b[i];
        b[i] = tmp;
    }
}

fn reverseElems(base: [*]u8, count: usize, elem_size: usize) void {
    var lo: usize = 0;
    var hi: usize = count;
    while (lo + 1 < hi) {
        hi -= 1;
        swapRanges(base + lo * elem_size, base + hi * elem_size, elem_size);
        lo += 1;
    }
}

/// Rotate `[0..mid)` and `[mid..count)` in place.
fn rotateElems(base: [*]u8, mid: usize, count: usize, elem_size: usize) void {
    if (mid == 0 or mid == count) return;
    reverseElems(base, mid, elem_size);
    reverseElems(base + mid * elem_size, count - mid, elem_size);
    reverseElems(base, count, elem_size);
}

/// First index in `[0..count)` where `!less(elem, pivot)` (lower bound).
fn lowerBound(base: [*]u8, count: usize, elem_size: usize, pivot: *const anyopaque, ctx: *const anyopaque, less: LessFn) usize {
    var lo: usize = 0;
    var hi: usize = count;
    while (lo < hi) {
        const m = lo + (hi - lo) / 2;
        if (less(ctx, base + m * elem_size, pivot)) lo = m + 1 else hi = m;
    }
    return lo;
}

/// First index in `[0..count)` where `less(pivot, elem)` (upper bound).
fn upperBound(base: [*]u8, count: usize, elem_size: usize, pivot: *const anyopaque, ctx: *const anyopaque, less: LessFn) usize {
    var lo: usize = 0;
    var hi: usize = count;
    while (lo < hi) {
        const m = lo + (hi - lo) / 2;
        if (less(ctx, pivot, base + m * elem_size)) hi = m else lo = m + 1;
    }
    return lo;
}

fn insertionSort(base: [*]u8, count: usize, elem_size: usize, ctx: *const anyopaque, less: LessFn) void {
    var tmp_buf: [256]u8 = undefined;
    var i: usize = 1;
    while (i < count) : (i += 1) {
        if (elem_size <= tmp_buf.len) {
            const cur = base + i * elem_size;
            if (!less(ctx, cur, base + (i - 1) * elem_size)) continue;
            @memcpy(tmp_buf[0..elem_size], cur[0..elem_size]);
            var j = i;
            while (j > 0 and less(ctx, &tmp_buf, base + (j - 1) * elem_size)) : (j -= 1) {
                @memcpy((base + j * elem_size)[0..elem_size], (base + (j - 1) * elem_size)[0..elem_size]);
            }
            @memcpy((base + j * elem_size)[0..elem_size], tmp_buf[0..elem_size]);
        } else {
            var j = i;
            while (j > 0 and less(ctx, base + j * elem_size, base + (j - 1) * elem_size)) : (j -= 1) {
                swapRanges(base + j * elem_size, base + (j - 1) * elem_size, elem_size);
            }
        }
    }
}

/// Stable merge of `[0..mid)` and `[mid..count)` using a stack scratch buffer
/// when the smaller half fits, falling back to zero-allocation in-place rotation merge.
fn mergeStable(base: [*]u8, mid: usize, count: usize, elem_size: usize, ctx: *const anyopaque, less: LessFn, scratch: []u8) void {
    if (mid == 0 or mid == count) return;
    if (!less(ctx, base + mid * elem_size, base + (mid - 1) * elem_size)) return;

    const left_bytes = mid * elem_size;
    const right_count = count - mid;
    const right_bytes = right_count * elem_size;

    if (left_bytes <= scratch.len) {
        @memcpy(scratch[0..left_bytes], base[0..left_bytes]);
        var li: usize = 0;
        var ri: usize = mid;
        var dst: usize = 0;
        while (li < mid and ri < count) : (dst += 1) {
            const lp = scratch.ptr + li * elem_size;
            const rp = base + ri * elem_size;
            if (less(ctx, rp, lp)) {
                @memcpy((base + dst * elem_size)[0..elem_size], rp[0..elem_size]);
                ri += 1;
            } else {
                @memcpy((base + dst * elem_size)[0..elem_size], lp[0..elem_size]);
                li += 1;
            }
        }
        if (li < mid) {
            @memcpy((base + dst * elem_size)[0 .. (mid - li) * elem_size], (scratch.ptr + li * elem_size)[0 .. (mid - li) * elem_size]);
        }
        return;
    }

    if (right_bytes <= scratch.len) {
        @memcpy(scratch[0..right_bytes], (base + mid * elem_size)[0..right_bytes]);
        var li: usize = mid;
        var ri: usize = right_count;
        var dst: usize = count;
        while (li > 0 and ri > 0) {
            dst -= 1;
            const lp = base + (li - 1) * elem_size;
            const rp = scratch.ptr + (ri - 1) * elem_size;
            if (less(ctx, rp, lp)) {
                @memcpy((base + dst * elem_size)[0..elem_size], lp[0..elem_size]);
                li -= 1;
            } else {
                @memcpy((base + dst * elem_size)[0..elem_size], rp[0..elem_size]);
                ri -= 1;
            }
        }
        if (ri > 0) {
            @memcpy(base[0 .. ri * elem_size], scratch[0 .. ri * elem_size]);
        }
        return;
    }

    // In-place stable merge (SymMerge / divide-and-conquer rotation).
    if (mid <= right_count) {
        const lmid = mid / 2;
        const rcut = lowerBound(base + mid * elem_size, right_count, elem_size, base + lmid * elem_size, ctx, less);
        rotateElems(base + lmid * elem_size, mid - lmid, (mid - lmid) + rcut, elem_size);
        const new_mid = lmid + rcut;
        mergeStable(base, lmid, new_mid, elem_size, ctx, less, scratch);
        mergeStable(base + (new_mid + 1) * elem_size, mid - lmid - 1, count - new_mid - 1, elem_size, ctx, less, scratch);
    } else {
        const rmid = right_count / 2;
        const lcut = upperBound(base, mid, elem_size, base + (mid + rmid) * elem_size, ctx, less);
        rotateElems(base + lcut * elem_size, mid - lcut, (mid - lcut) + rmid + 1, elem_size);
        const new_mid = lcut + rmid;
        mergeStable(base, lcut, new_mid, elem_size, ctx, less, scratch);
        mergeStable(base + (new_mid + 1) * elem_size, mid - lcut, count - new_mid - 1, elem_size, ctx, less, scratch);
    }
}

fn sortInner(base: [*]u8, count: usize, elem_size: usize, ctx: *const anyopaque, less: LessFn, scratch: []u8) void {
    if (count <= 16) {
        insertionSort(base, count, elem_size, ctx, less);
        return;
    }
    const mid = count / 2;
    sortInner(base, mid, elem_size, ctx, less, scratch);
    sortInner(base + mid * elem_size, count - mid, elem_size, ctx, less, scratch);
    mergeStable(base, mid, count, elem_size, ctx, less, scratch);
}

pub fn stableBytes(base: [*]u8, count: usize, elem_size: usize, ctx: *const anyopaque, less: LessFn) void {
    if (count < 2 or elem_size == 0) return;
    var scratch: [2048]u8 = undefined;
    sortInner(base, count, elem_size, ctx, less, &scratch);
}

test "stable sort preserves order of equal keys and handles large rotation merges" {
    const Pair = struct {
        key: u16,
        seq: u16,
        pad: [28]u8 = @splat(0),
        fn less(_: void, a: @This(), b: @This()) bool {
            return a.key < b.key;
        }
    };
    // 200 * 32 = 6400 B > 2048 B scratch, exercising in-place rotation merge.
    var items: [200]Pair = undefined;
    for (&items, 0..) |*it, i| {
        it.* = .{ .key = @intCast((i * 37) % 13), .seq = @intCast(i) };
    }
    stable(Pair, &items, {}, Pair.less);
    for (items[1..], 1..) |cur, i| {
        const prev = items[i - 1];
        try std.testing.expect(prev.key <= cur.key);
        if (prev.key == cur.key) try std.testing.expect(prev.seq < cur.seq);
    }

    // Exercise both branches of in-place rotation merge (including mid > right_count
    // with right_bytes > 2048) on 300+ elements across distinct and duplicate keys.
    var big: [305]Pair = undefined;
    for (&big, 0..) |*it, i| {
        it.* = .{ .key = @intCast(305 - i), .seq = @intCast(i) };
    }
    // Force an asymmetric merge (mid=180 > right_count=125, both > 2048 B).
    var scratch: [2048]u8 = undefined;
    sortInner(@ptrCast(&big), 180, @sizeOf(Pair), &{}, struct {
        fn less(_: *const anyopaque, a_ptr: *const anyopaque, b_ptr: *const anyopaque) bool {
            const a: *const Pair = @ptrCast(@alignCast(a_ptr));
            const b: *const Pair = @ptrCast(@alignCast(b_ptr));
            return Pair.less({}, a.*, b.*);
        }
    }.less, &scratch);
    sortInner(@ptrCast(&big[180]), 125, @sizeOf(Pair), &{}, struct {
        fn less(_: *const anyopaque, a_ptr: *const anyopaque, b_ptr: *const anyopaque) bool {
            const a: *const Pair = @ptrCast(@alignCast(a_ptr));
            const b: *const Pair = @ptrCast(@alignCast(b_ptr));
            return Pair.less({}, a.*, b.*);
        }
    }.less, &scratch);
    mergeStable(@ptrCast(&big), 180, 305, @sizeOf(Pair), &{}, struct {
        fn less(_: *const anyopaque, a_ptr: *const anyopaque, b_ptr: *const anyopaque) bool {
            const a: *const Pair = @ptrCast(@alignCast(a_ptr));
            const b: *const Pair = @ptrCast(@alignCast(b_ptr));
            return Pair.less({}, a.*, b.*);
        }
    }.less, &scratch);
    for (big, 0..) |cur, i| {
        try std.testing.expectEqual(@as(u16, @intCast(i + 1)), cur.key);
    }
}

test "fuzz stable sort matches insertion sort including tie stability" {
    const Item = struct {
        key: u8,
        idx: u16,
        pad: [13]u8 = @splat(0),
        fn less(rev: bool, a: @This(), b: @This()) bool {
            return if (rev) a.key > b.key else a.key < b.key;
        }
    };
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var raw: [200]u8 = undefined;
            const len: usize = smith.valueRangeAtMostWithHash(u16, 0, raw.len, 0);
            const rev = (smith.valueWithHash(u8, 1) & 1) != 0;
            smith.bytesWithHash(raw[0..len], 2);
            var got: [200]Item = undefined;
            var want: [200]Item = undefined;
            for (0..len) |i| {
                const it: Item = .{ .key = raw[i] & 0x0f, .idx = @intCast(i) };
                got[i] = it;
                want[i] = it;
            }
            std.sort.insertion(Item, want[0..len], rev, Item.less);
            stable(Item, got[0..len], rev, Item.less);
            for (want[0..len], got[0..len]) |w, g| {
                try std.testing.expectEqual(w.key, g.key);
                try std.testing.expectEqual(w.idx, g.idx);
            }
        }
    }.run, .{});
}
