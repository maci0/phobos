//! Adversarial-input and resource-stress scenarios (test-only).
//!
//! They probe the cases that a bounded handler stack (1 MB) or a fixed
//! serializer make dangerous: deeply nested JSON, very wide values, and the
//! depth cap that guards the serializer. Each parse or serialize runs on a new
//! thread with the production handler stack size, not the test runner's 16 MB
//! default, so an overflow crashes the test process here.

const std = @import("std");
const jv = @import("../json/value.zig");

const handler_stack = @import("../transport/listener.zig").Listener.handler_stack_size;

/// Build an `n`-deep nested-array JSON text ("[[[...1...]]]").
fn nestedArrayText(alloc: std.mem.Allocator, n: usize) ![]u8 {
    const buf = try alloc.alloc(u8, n * 2 + 1);
    @memset(buf[0..n], '[');
    buf[n] = '1';
    @memset(buf[n + 1 ..], ']');
    return buf;
}

fn parseWorker(payload: []const u8, ok: *bool) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), payload, .{}) catch {
        ok.* = false; // a parse error is fine; only an overflow fails the test
        return;
    };
    ok.* = true;
}

fn runOn1MbStack(comptime f: anytype, args: anytype) !void {
    const t = try std.Thread.spawn(.{ .stack_size = handler_stack }, f, args);
    t.join();
}

test "1MB stack: deeply nested JSON parses iteratively, no overflow" {
    const a = std.testing.allocator;
    // 20k levels would overflow any stack if std.json recursed per level. It
    // does not (the scanner tracks nesting on a heap BitStack), so this returns
    // cleanly. Reaching the assert at all means the 1 MB stack survived.
    const payload = try nestedArrayText(a, 20_000);
    defer a.free(payload);
    var ok = false;
    try runOn1MbStack(parseWorker, .{ payload, &ok });
    try std.testing.expect(ok);
}

fn serializeWorker(v: std.json.Value, ok: *bool) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const bytes = std.json.Stringify.valueAlloc(arena.allocator(), v, .{}) catch {
        ok.* = false;
        return;
    };
    ok.* = bytes.len > 0;
}

fn buildNested(alloc: std.mem.Allocator, depth: usize) !std.json.Value {
    var v: std.json.Value = .{ .integer = 1 };
    for (0..depth) |_| {
        var arr: std.json.Array = .init(alloc);
        try arr.append(v);
        v = .{ .array = arr };
    }
    return v;
}

test "1MB stack: serializing a value at the accepted depth limit is safe" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    // A value exactly at max_value_depth passes the guard and must serialize
    // without overflowing std.json.Stringify's fixed nesting stack or the thread's.
    const v = try buildNested(arena.allocator(), jv.max_value_depth);
    try std.testing.expect(!jv.exceedsDepth(v, jv.max_value_depth));
    var ok = false;
    try runOn1MbStack(serializeWorker, .{ v, &ok });
    try std.testing.expect(ok);
}

test "1MB stack: a very wide value (1M-element array) serializes (heap, not stack)" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    var arr: std.json.Array = .init(al);
    for (0..1_000_000) |i| try arr.append(.{ .integer = @intCast(i % 10) });
    const v: std.json.Value = .{ .array = arr };
    // Width is unbounded (no nesting), so this must serialize. The
    // small stack proves that width consumes none.
    var ok = false;
    try runOn1MbStack(serializeWorker, .{ v, &ok });
    try std.testing.expect(ok);
}

test "1MB stack: deeply nested OBJECT (not array) parses without overflow" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const n = 10_000;
    for (0..n) |_| try buf.appendSlice(a, "{\"a\":");
    try buf.append(a, '1');
    for (0..n) |_| try buf.append(a, '}');
    var ok = false;
    try runOn1MbStack(parseWorker, .{ buf.items, &ok });
    try std.testing.expect(ok);
}
