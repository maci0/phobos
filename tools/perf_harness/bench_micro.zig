//! Deterministic Zig microbenchmark & logarithmic scaling suite (1 -> 100B).
//! Measures wall time (ns/op, throughput), allocation counts, cumulative
//! allocated bytes, and peak live heap via a CountingAllocator over c_allocator.
//! Supports `--only <bench>` for valgrind/callgrind repeatable instruction counts.
const std = @import("std");
const phobos = @import("phobos");

const POWERS = [_]u64{
    1,
    10,
    100,
    1_000,
    10_000,
    100_000,
    1_000_000,
    10_000_000,
    100_000_000,
    1_000_000_000,
    10_000_000_000,
    100_000_000_000,
};

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,

    fn init(child: std.mem.Allocator) CountingAllocator {
        return .{ .child = child };
    }

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.alloc_bytes = 0;
        self.live_bytes = 0;
        self.peak_live_bytes = 0;
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.alloc_bytes += len;
        self.live_bytes += len;
        if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        return res;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            const delta = new_len - memory.len;
            self.alloc_bytes += delta;
            self.live_bytes += delta;
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.alloc_count += 1;
        if (new_len > memory.len) {
            self.alloc_bytes += new_len;
            self.live_bytes += (new_len - memory.len);
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return res;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

const StepRow = struct {
    n: u64,
    label: []const u8, // "M", "P", "N/A"
    reason: []const u8 = "",
    elapsed_ns: f64 = 0,
    ns_per_unit: f64 = 0,
    throughput_per_s: f64 = 0,
    alloc_count: u64 = 0,
    alloc_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,
    samples: u32 = 0,
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn medianF64(buf: []f64) f64 {
    std.mem.sort(f64, buf, {}, std.sort.asc(f64));
    return buf[buf.len / 2];
}

fn writeJsonRow(w: *std.Io.Writer, row: StepRow, comma: bool) !void {
    if (comma) try w.writeAll(",\n");
    try w.print(
        "        {{\"n\": {d}, \"label\": \"{s}\", \"reason\": \"{s}\", " ++
            "\"elapsed_ns\": {d:.2}, \"ns_per_unit\": {d:.4}, \"throughput_per_s\": {d:.2}, " ++
            "\"alloc_count\": {d}, \"alloc_bytes\": {d}, \"peak_live_bytes\": {d}, \"samples\": {d}}}",
        .{
            row.n,
            row.label,
            row.reason,
            row.elapsed_ns,
            row.ns_per_unit,
            row.throughput_per_s,
            row.alloc_count,
            row.alloc_bytes,
            row.peak_live_bytes,
            row.samples,
        },
    );
}

fn buildJsonPayload(alloc: std.mem.Allocator, target_bytes: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, target_bytes + 256);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"eventtime\":1234.5,\"status\":{\"configfile\":{\"config\":{");
    var i: usize = 0;
    while (out.written().len + 180 < target_bytes) : (i += 1) {
        if (i > 0) try w.writeByte(',');
        try w.print(
            "\"gcode_macro M_{d}\":{{\"gcode\":\"\\nG1 X{d} Y{d} F3000 ; move\\nM117 step {d}\\n\",\"desc\":\"bench macro\"}}",
            .{ i, i % 300, (i * 2) % 300, i },
        );
    }
    try w.writeAll("}}}}");
    return try out.toOwnedSlice();
}

fn buildGcodeWindow(alloc: std.mem.Allocator, target_bytes: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, target_bytes + 512);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("; generated by OrcaSlicer 2.2.0 on 2026-10-01 at 12:00:00 UTC\n");
    try w.writeAll("; thumbnail begin 32x32 104\n");
    try w.writeAll("; iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9aw==\n");
    try w.writeAll("; thumbnail end\n");
    try w.writeAll("; layer_height = 0.2\n; first_layer_height = 0.2\n; total layer number: 120\n");
    try w.writeAll("G28\nG1 Z0.2 F1200\n");
    const footer =
        "; filament used [mm] = 4321.5\n" ++
        "; filament used [cm3] = 10.39\n" ++
        "; filament used [g] = 12.88\n" ++
        "; estimated printing time (normal mode) = 42m 15s\n" ++
        "; max_z_height: 24.00\n";
    while (out.written().len + footer.len + 32 < target_bytes) {
        try w.writeAll("G1 X100.0 Y100.0 E0.50 F3000\n");
    }
    try w.writeAll(footer);
    return try out.toOwnedSlice();
}

fn projectRows(rows: *[12]StepRow, model: enum { linear, constant_page }) void {
    // Fit rate from the largest directly measured points (last 2 M rows).
    var last_idx: ?usize = null;
    for (rows, 0..) |r, idx| {
        if (std.mem.eql(u8, r.label, "M")) last_idx = idx;
    }
    const anchor_i = last_idx orelse return;
    const anchor = rows[anchor_i];
    for (rows, 0..) |*r, idx| {
        if (idx <= anchor_i or !std.mem.eql(u8, r.label, "P")) continue;
        switch (model) {
            .linear => {
                const factor = @as(f64, @floatFromInt(r.n)) / @as(f64, @floatFromInt(anchor.n));
                r.elapsed_ns = anchor.elapsed_ns * factor;
                r.ns_per_unit = anchor.ns_per_unit;
                r.throughput_per_s = if (r.ns_per_unit > 0) 1e9 / r.ns_per_unit else 0;
                r.alloc_bytes = @intFromFloat(@min(1.8e19, @as(f64, @floatFromInt(anchor.alloc_bytes)) * factor));
                r.peak_live_bytes = @intFromFloat(@min(1.8e19, @as(f64, @floatFromInt(anchor.peak_live_bytes)) * factor));
            },
            .constant_page => {
                // B-tree index lookup O(log N) for fixed 20-row page
                const log_ratio = @log2(@as(f64, @floatFromInt(r.n))) / @log2(@as(f64, @floatFromInt(@max(anchor.n, 2))));
                r.elapsed_ns = anchor.elapsed_ns * log_ratio;
                r.ns_per_unit = r.elapsed_ns / 20.0;
                r.throughput_per_s = if (r.elapsed_ns > 0) 1e9 / r.elapsed_ns else 0;
                r.alloc_bytes = anchor.alloc_bytes;
                r.peak_live_bytes = anchor.peak_live_bytes;
            },
        }
    }
}

fn benchJsonParse(io: std.Io, ca: *CountingAllocator, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    for (POWERS, 0..) |n, idx| {
        if (n < 100) {
            rows[idx] = .{ .n = n, .label = "N/A", .reason = "below minimum JSON object payload (~60 B)" };
            continue;
        }
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M B" };
            continue;
        }
        const payload = try buildJsonPayload(std.heap.c_allocator, @intCast(n));
        defer std.heap.c_allocator.free(payload);
        const iters: usize = if (n <= 1000) 200 else if (n <= 100_000) 20 else if (n <= 1_000_000) 5 else 2;
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        var last_ac: u64 = 0;
        var last_ab: u64 = 0;
        var last_pk: u64 = 0;
        for (0..trials) |t| {
            ca.reset();
            const t0 = nowNs(io);
            for (0..iters) |_| {
                var arena = std.heap.ArenaAllocator.init(ca.allocator());
                defer arena.deinit();
                const val = try phobos.json_parse.parseLeaky(arena.allocator(), payload);
                std.mem.doNotOptimizeAway(val);
            }
            const dt: f64 = @floatFromInt(nowNs(io) - t0);
            times[t] = dt / @as(f64, @floatFromInt(iters));
            last_ac = ca.alloc_count / iters;
            last_ab = ca.alloc_bytes / iters;
            last_pk = ca.peak_live_bytes;
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(payload.len));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .alloc_count = last_ac,
            .alloc_bytes = last_ab,
            .peak_live_bytes = last_pk,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchJsonStringify(io: std.Io, ca: *CountingAllocator, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    for (POWERS, 0..) |n, idx| {
        if (n < 100) {
            rows[idx] = .{ .n = n, .label = "N/A", .reason = "below minimum JSON object payload" };
            continue;
        }
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M B" };
            continue;
        }
        const payload = try buildJsonPayload(std.heap.c_allocator, @intCast(n));
        defer std.heap.c_allocator.free(payload);
        var parse_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer parse_arena.deinit();
        const val = try phobos.json_parse.parseLeaky(parse_arena.allocator(), payload);

        const iters: usize = if (n <= 1000) 200 else if (n <= 100_000) 20 else if (n <= 1_000_000) 5 else 2;
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        var last_ac: u64 = 0;
        var last_ab: u64 = 0;
        var last_pk: u64 = 0;
        var out_len: usize = payload.len;
        for (0..trials) |t| {
            ca.reset();
            const t0 = nowNs(io);
            for (0..iters) |_| {
                var aw: std.Io.Writer.Allocating = try .initCapacity(ca.allocator(), 128);
                defer aw.deinit();
                try std.json.Stringify.value(phobos.json_value.StringifyValue{ .value = val }, .{}, &aw.writer);
                out_len = aw.written().len;
                std.mem.doNotOptimizeAway(aw.written().ptr);
            }
            const dt: f64 = @floatFromInt(nowNs(io) - t0);
            times[t] = dt / @as(f64, @floatFromInt(iters));
            last_ac = ca.alloc_count / iters;
            last_ab = ca.alloc_bytes / iters;
            last_pk = ca.peak_live_bytes;
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(out_len));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .alloc_count = last_ac,
            .alloc_bytes = last_ab,
            .peak_live_bytes = last_pk,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchUnicodeCase(io: std.Io, ca: *CountingAllocator, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    for (POWERS, 0..) |n, idx| {
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M B" };
            continue;
        }
        const buf = try std.heap.c_allocator.alloc(u8, @intCast(n));
        defer std.heap.c_allocator.free(buf);
        for (buf, 0..) |*b, i| b.* = @intCast('A' + (i % 26));
        const iters: usize = if (n <= 100) 2000 else if (n <= 10_000) 200 else if (n <= 100_000) 30 else if (n <= 1_000_000) 5 else 2;
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        var last_ac: u64 = 0;
        var last_ab: u64 = 0;
        var last_pk: u64 = 0;
        for (0..trials) |t| {
            ca.reset();
            const t0 = nowNs(io);
            for (0..iters) |_| {
                const low = try phobos.unicode_case.lower(ca.allocator(), buf);
                const eq = phobos.unicode_case.eqlFoldToken(buf[0..@min(buf.len, 8)], "password");
                std.mem.doNotOptimizeAway(eq);
                std.mem.doNotOptimizeAway(low.ptr);
                ca.allocator().free(low);
            }
            const dt: f64 = @floatFromInt(nowNs(io) - t0);
            times[t] = dt / @as(f64, @floatFromInt(iters));
            last_ac = ca.alloc_count / iters;
            last_ab = ca.alloc_bytes / iters;
            last_pk = ca.peak_live_bytes;
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(n));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .alloc_count = last_ac,
            .alloc_bytes = last_ab,
            .peak_live_bytes = last_pk,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchGcodeMetadata(io: std.Io, ca: *CountingAllocator, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    for (POWERS, 0..) |n, idx| {
        if (n < 100) {
            rows[idx] = .{ .n = n, .label = "N/A", .reason = "below minimum G-code header+footer" };
            continue;
        }
        if (n > 1_000_000) {
            rows[idx] = .{ .n = n, .label = "N/A", .reason = "exceeds 1 MiB header + 256 KiB footer window cap" };
            continue;
        }
        const win = try buildGcodeWindow(std.heap.c_allocator, @intCast(n));
        defer std.heap.c_allocator.free(win);
        const iters: usize = if (n <= 1000) 200 else if (n <= 100_000) 30 else 5;
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        var last_ac: u64 = 0;
        var last_ab: u64 = 0;
        var last_pk: u64 = 0;
        for (0..trials) |t| {
            ca.reset();
            const t0 = nowNs(io);
            for (0..iters) |_| {
                var arena = std.heap.ArenaAllocator.init(ca.allocator());
                defer arena.deinit();
                const res = try phobos.gcode_metadata.parse(arena.allocator(), win, win, win.len);
                std.mem.doNotOptimizeAway(res);
            }
            const dt: f64 = @floatFromInt(nowNs(io) - t0);
            times[t] = dt / @as(f64, @floatFromInt(iters));
            last_ac = ca.alloc_count / iters;
            last_ab = ca.alloc_bytes / iters;
            last_pk = ca.peak_live_bytes;
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(win.len));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .alloc_count = last_ac,
            .alloc_bytes = last_ab,
            .peak_live_bytes = last_pk,
            .samples = @intCast(trials),
        };
    }
    return rows;
}

fn benchSensorTemplate(io: std.Io, ca: *CountingAllocator, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 10_000 else 100_000;
    const src =
        "{% set data = payload|fromjson %}" ++
        "{% set t = data.temperature|float(0) %}" ++
        "{% set h = data.humidity|float(0) %}" ++
        "{% set status = 'hot' if t > 40 else 'ok' %}" ++
        "{% do set_result('temperature', t * 1.0 + 0.5) %}" ++
        "{% do set_result('humidity', h) %}";
    var tmpl = try phobos.sensor_template.Template.init(std.heap.c_allocator, src);
    defer tmpl.deinit();
    const payload = "{\"temperature\": 38.45, \"humidity\": 52.1, \"voltage\": 230.2}";

    for (POWERS, 0..) |n, idx| {
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=100K renders" };
            continue;
        }
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        var last_ac: u64 = 0;
        var last_ab: u64 = 0;
        var last_pk: u64 = 0;
        for (0..trials) |t| {
            ca.reset();
            const t0 = nowNs(io);
            for (0..@as(usize, @intCast(n))) |_| {
                var arena = std.heap.ArenaAllocator.init(ca.allocator());
                defer arena.deinit();
                var out: std.json.ObjectMap = .empty;
                try tmpl.render(arena.allocator(), payload, &out);
                std.mem.doNotOptimizeAway(out.count());
            }
            times[t] = @floatFromInt(nowNs(io) - t0);
            last_ac = ca.alloc_count;
            last_ab = ca.alloc_bytes;
            last_pk = ca.peak_live_bytes;
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(n));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .alloc_count = last_ac,
            .alloc_bytes = last_ab,
            .peak_live_bytes = last_pk,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchAuthTrustedIp(io: std.Io, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    const entries = [_][]const u8{
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "169.254.0.0/16",
        "FE80::/10",
        "FC00::/7",
        "::1/128",
        "127.0.0.1",
    };
    var ips: std.ArrayList(std.Io.net.IpAddress) = .empty;
    defer ips.deinit(std.heap.c_allocator);
    var ranges: std.ArrayList(phobos.authorization.TrustedConfig.Cidr) = .empty;
    defer ranges.deinit(std.heap.c_allocator);
    for (entries) |e| {
        switch (try phobos.authorization.parseTrustedEntry(e)) {
            .ip => |ip| try ips.append(std.heap.c_allocator, ip),
            .cidr => |c| try ranges.append(std.heap.c_allocator, c),
            .domain => {},
        }
    }
    const cfg = phobos.authorization.TrustedConfig{
        .ips = ips.items,
        .ranges = ranges.items,
    };
    const peer = try std.Io.net.IpAddress.parse("127.0.0.1", 0);

    for (POWERS, 0..) |n, idx| {
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M checks" };
            continue;
        }
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        for (0..trials) |t| {
            const t0 = nowNs(io);
            var ok_cnt: usize = 0;
            for (0..@as(usize, @intCast(n))) |_| {
                if (cfg.isTrusted(peer)) ok_cnt += 1;
            }
            std.mem.doNotOptimizeAway(ok_cnt);
            times[t] = @floatFromInt(nowNs(io) - t0);
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(n));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchRounding(io: std.Io, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    const inputs = [_]f64{ 24.315, 215.675, 60.125, 0.0, -12.345, 199.995, 43.125, 2.675 };
    for (POWERS, 0..) |n, idx| {
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M ops" };
            continue;
        }
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        for (0..trials) |t| {
            const t0 = nowNs(io);
            var sum: f64 = 0;
            for (0..@as(usize, @intCast(n))) |i| {
                sum += phobos.rounding.roundHalfEven(inputs[i & 7], 2);
            }
            std.mem.doNotOptimizeAway(sum);
            times[t] = @floatFromInt(nowNs(io) - t0);
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(n));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

fn benchParamsFloat(io: std.Io, quick: bool) ![12]StepRow {
    var rows: [12]StepRow = undefined;
    const max_measured: u64 = if (quick) 1_000_000 else 10_000_000;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena.allocator(), "since", .{ .string = "1700010000.5" });
    const params = std.json.Value{ .object = obj };

    for (POWERS, 0..) |n, idx| {
        if (n > max_measured) {
            rows[idx] = .{ .n = n, .label = "P", .reason = "linear O(N) projection from measured <=10M ops" };
            continue;
        }
        var times: [5]f64 = undefined;
        const trials: usize = if (quick) 3 else 5;
        for (0..trials) |t| {
            const t0 = nowNs(io);
            var sum: f64 = 0;
            for (0..@as(usize, @intCast(n))) |_| {
                const v = (try phobos.json_params.optional(f64, params, "since")) orelse 0.0;
                sum += v;
            }
            std.mem.doNotOptimizeAway(sum);
            times[t] = @floatFromInt(nowNs(io) - t0);
        }
        const med = medianF64(times[0..trials]);
        const unit_ns = med / @as(f64, @floatFromInt(n));
        rows[idx] = .{
            .n = n,
            .label = "M",
            .elapsed_ns = med,
            .ns_per_unit = unit_ns,
            .throughput_per_s = if (unit_ns > 0) 1e9 / unit_ns else 0,
            .samples = @intCast(trials),
        };
    }
    projectRows(&rows, .linear);
    return rows;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var quick = false;
    var only: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--quick")) {
            quick = true;
        } else if (std.mem.eql(u8, args[i], "--only") and i + 1 < args.len) {
            i += 1;
            only = args[i];
        }
    }

    var ca = CountingAllocator.init(std.heap.c_allocator);
    var out_buf: [65536]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;

    try w.writeAll("{\n  \"benchmarks\": {\n");
    var emitted: usize = 0;

    const specs = [_]struct { name: []const u8, unit: []const u8 }{
        .{ .name = "json_parse", .unit = "bytes" },
        .{ .name = "json_stringify", .unit = "bytes" },
        .{ .name = "unicode_case", .unit = "bytes" },
        .{ .name = "gcode_metadata", .unit = "bytes" },
        .{ .name = "sensor_template", .unit = "renders" },
        .{ .name = "auth_trusted_ip", .unit = "checks" },
        .{ .name = "params_parse_float", .unit = "parses" },
        .{ .name = "rounding_round2", .unit = "ops" },
    };

    for (specs) |sp| {
        if (only) |want| {
            if (!std.mem.eql(u8, sp.name, want)) continue;
        }
        const rows = if (std.mem.eql(u8, sp.name, "json_parse"))
            try benchJsonParse(io, &ca, quick)
        else if (std.mem.eql(u8, sp.name, "json_stringify"))
            try benchJsonStringify(io, &ca, quick)
        else if (std.mem.eql(u8, sp.name, "unicode_case"))
            try benchUnicodeCase(io, &ca, quick)
        else if (std.mem.eql(u8, sp.name, "gcode_metadata"))
            try benchGcodeMetadata(io, &ca, quick)
        else if (std.mem.eql(u8, sp.name, "sensor_template"))
            try benchSensorTemplate(io, &ca, quick)
        else if (std.mem.eql(u8, sp.name, "auth_trusted_ip"))
            try benchAuthTrustedIp(io, quick)
        else if (std.mem.eql(u8, sp.name, "params_parse_float"))
            try benchParamsFloat(io, quick)
        else
            try benchRounding(io, quick);

        if (emitted > 0) try w.writeAll(",\n");
        emitted += 1;
        try w.print("    \"{s}\": {{\n      \"unit\": \"{s}\",\n      \"rows\": [\n", .{ sp.name, sp.unit });
        for (rows, 0..) |row, ri| try writeJsonRow(w, row, ri > 0);
        try w.writeAll("\n      ]\n    }");
    }

    try w.writeAll("\n  }\n}\n");
    try w.flush();
}
