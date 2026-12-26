//! server.gcode_store + server.temperature_store (mirrors `data_store.py`):
//!   GET /server/gcode_store       (param: `count`, default cap 1000)
//!     → `{"gcode_store": [{"message", "time", "type": "response"|"command"}]}`
//!   GET /server/temperature_store (param: `include_monitors`, default false, cap 1200/sensor)
//!     → `{"<sensor>": {"temperatures": [...], "targets": [...], ...}}`
//!
//! Temperature store has no timer: updates and reads append all 1 s samples due
//! since the previous call (empty until Klippy sends readings; pause of N s adds
//! N samples vs Moonraker's 1).

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const webreq = @import("../json/params.zig");
const jv = @import("../json/value.zig");
const rounding = @import("../util/rounding.zig");
const registry = @import("../server/registry.zig");

const Registry = registry.Registry;

// --- Gcode Store entry (matches data_store.py GCodeStore deque element) ---

/// Hard ceiling for `[data_store]` ring sizes (rings pre-allocate full
/// capacity; prevents config typos or 32-bit casts from OOMing startup).
pub const max_store_capacity: usize = 1_000_000;

/// Bound on distinct sensor/monitor names retained by the temperature store.
/// Names come from Klippy status frames; without a bound a peer emitting
/// ever-new object names grows both maps (and every retained ring) forever.
pub const max_tracked_sensors: usize = 256;

pub const GcodeEntryType = enum { response, command };

/// Round to 2 decimals for JSON output (Python `round(x, 2)`: half-even).
/// Non-finite input has no JSON form and reads as 0. Delegating to
/// `roundHalfEven` also avoids `* 100` overflowing to inf on huge inputs.
fn round2(value: f64) f64 {
    if (!std.math.isFinite(value)) return 0;
    return rounding.roundHalfEven(value, 2);
}

test "round2: half-even ties match Python round(x, 2)" {
    // Exact binary ties at the 2nd decimal: half-even, not half-away
    // (@round on the scaled value sent 43.125 -> 43.13 instead of 43.12).
    try std.testing.expectEqual(@as(f64, 43.12), round2(43.125));
    try std.testing.expectEqual(@as(f64, 0.12), round2(0.125));
    try std.testing.expectEqual(@as(f64, 0.38), round2(0.375));
    try std.testing.expectEqual(@as(f64, -43.12), round2(-43.125));
    // 2.675 is stored just below the decimal tie, so it rounds down.
    try std.testing.expectEqual(@as(f64, 2.67), round2(2.675));
    try std.testing.expectEqual(@as(f64, 0), round2(std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0), round2(std.math.inf(f64)));
    try std.testing.expectEqual(@as(f64, 1e308), round2(1e308));
}

pub const GcodeEntry = struct {
    message: []const u8,
    time: f64,
    type: GcodeEntryType,
};

// --- Bounded ring-buffer for gcode entries ---

/// Bounded ring-buffer of GcodeEntry. Entries are heap-allocated (message
/// strings duplicated). Grows lazily up to `capacity` and evicts oldest when full,
/// matching Python's deque(maxlen=N) without pre-allocating unused idle memory.
pub const GcodeRingBuffer = struct {
    alloc: std.mem.Allocator,
    capacity: usize,
    entries: std.Deque(GcodeEntry) = .empty,

    pub fn init(alloc: std.mem.Allocator, capacity: usize) !GcodeRingBuffer {
        if (capacity == 0 or capacity > max_store_capacity) return error.InvalidCapacity;
        return .{ .alloc = alloc, .capacity = capacity, .entries = .empty };
    }

    pub fn deinit(self: *GcodeRingBuffer) void {
        while (self.entries.popFront()) |entry| self.alloc.free(entry.message);
        self.entries.deinit(self.alloc);
    }

    /// Duplicates the message before evicting, so allocation failure preserves the store.
    pub fn push(self: *GcodeRingBuffer, message: []const u8, time: f64, entry_type: GcodeEntryType) !void {
        const owned = try self.alloc.dupe(u8, message);
        errdefer self.alloc.free(owned);
        if (self.entries.len == self.capacity) {
            self.alloc.free(self.entries.popFront().?.message);
        } else if (self.entries.len == self.entries.buffer.len) {
            const next_cap = @min(self.capacity, @max(@as(usize, 16), self.entries.buffer.len *| 2));
            try self.entries.ensureTotalCapacityPrecise(self.alloc, next_cap);
        }
        self.entries.pushBackAssumeCapacity(.{ .message = owned, .time = time, .type = entry_type });
    }
};

// --- Context ---

/// Capacity of each per-field temperature store (about 20 minutes at 1 Hz).
pub const temp_store_size = 1200;

/// Readings a sensor can report, in response order. Heaters report a target
/// and power, fans a target and speed, plain sensors only a temperature.
pub const TempField = enum { temperature, target, power, speed };

/// Newest reading and stored samples of one reported field. NaN stands for
/// a reading Klippy reports as null.
pub const Series = struct {
    last: f64,
    capacity: usize,
    samples: std.Deque(f64) = .empty,

    fn sample(self: *Series, alloc: std.mem.Allocator, count: usize) void {
        const n = @min(count, self.capacity);
        if (n == 0) return;
        const needed = @min(self.capacity, self.samples.len + n);
        if (needed > self.samples.buffer.len) {
            const target = @min(self.capacity, @max(needed, @max(@as(usize, 16), self.samples.buffer.len *| 2)));
            self.samples.ensureTotalCapacityPrecise(alloc, target) catch return;
        }
        for (0..n) |_| {
            if (self.samples.len == self.capacity) _ = self.samples.popFront();
            self.samples.pushBackAssumeCapacity(self.last);
        }
    }
};

pub const SensorStore = struct {
    /// Null for a field the sensor does not report.
    series: std.EnumArray(TempField, ?Series) = .initFill(null),

    /// Newest reading, 0 for a field the sensor does not report.
    pub fn last(self: *const SensorStore, field: TempField) f64 {
        return if (self.series.get(field)) |series| series.last else 0;
    }

    fn deinit(self: *SensorStore, alloc: std.mem.Allocator) void {
        for (&self.series.values) |*slot| if (slot.*) |*series| series.samples.deinit(alloc);
    }
};

/// Moonraker's TEMP_UPDATE_TIME.
const sample_interval = std.time.ns_per_s;

fn awakeNow(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn reading(obj: std.json.ObjectMap, field: TempField) ?f64 {
    const number: f64 = switch (obj.get(@tagName(field)) orelse return null) {
        .null => return std.math.nan(f64),
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => return null,
    };
    return if (std.math.isFinite(number)) round2(number) else null;
}

fn freeSensors(alloc: std.mem.Allocator, sensors: *std.StringHashMapUnmanaged(SensorStore)) void {
    var it = sensors.iterator();
    while (it.next()) |entry| {
        entry.value_ptr.deinit(alloc);
        alloc.free(entry.key_ptr.*);
    }
    sensors.deinit(alloc);
}

fn freeNames(alloc: std.mem.Allocator, names: *std.StringHashMapUnmanaged(void)) void {
    var it = names.keyIterator();
    while (it.next()) |name| alloc.free(name.*);
    names.deinit(alloc);
}

pub const DataStoreCtx = struct {
    gcode_ring: GcodeRingBuffer,
    /// Per-sensor temperature history, fed from the Klippy status stream and
    /// returned by server.temperature_store. Keys are owned (duped on insert).
    sensors: std.StringHashMapUnmanaged(SensorStore) = .empty,
    /// `heaters.available_monitors`. Hidden unless `include_monitors` is set.
    /// Keys are owned.
    monitors: std.StringHashMapUnmanaged(void) = .empty,
    temp_mutex: std.Io.Mutex = .init,
    /// Leaf lock for `gcode_ring`: its writers (Klippy reader path) and
    /// readers (server.gcode_store handler) are not serialized by Core, and
    /// `setGcodeStoreSize` swaps the ring. Held only for ring operations,
    /// never across I/O or callbacks.
    gcode_mutex: std.Io.Mutex = .init,
    /// Live io handle (set via setIo); the store handlers need it to
    /// lock `temp_mutex`/`gcode_mutex`, since JSON-RPC handlers are not passed an io.
    io: ?std.Io = null,
    gpa: std.mem.Allocator,
    /// `[data_store] temperature_store_size`. Default 1200.
    temp_capacity: usize = temp_store_size,
    /// When the next sample is due, on the awake clock. Null outside the
    /// daemon, where time adds no samples.
    next_sample: ?i96 = null,

    pub fn setIo(self: *DataStoreCtx, io: std.Io) void {
        self.io = io;
    }

    pub fn init(alloc: std.mem.Allocator) !DataStoreCtx {
        return .{
            .gcode_ring = try GcodeRingBuffer.init(alloc, 1000),
            .gpa = alloc,
        };
    }

    /// `[data_store] gcode_store_size`. Keeps the newest entries that fit.
    pub fn setGcodeStoreSize(self: *DataStoreCtx, capacity: usize) !void {
        // Config is applied before setIo (App.setConfig runs at startup,
        // setIo in httpServer wiring). Without io no other thread can be
        // running, so the leaf lock is skipped like in pushGcode*.
        if (self.io) |io| self.gcode_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.gcode_mutex.unlock(io);
        if (capacity == 0 or capacity == self.gcode_ring.capacity) return;
        var next = try GcodeRingBuffer.init(self.gpa, capacity);
        errdefer next.deinit();
        const old = &self.gcode_ring.entries;
        const keep = @min(old.len, capacity);
        if (keep > 0) try next.entries.ensureTotalCapacityPrecise(self.gpa, keep);
        while (old.popFront()) |entry| {
            if (old.len < capacity) next.entries.pushBackAssumeCapacity(entry) else self.gpa.free(entry.message);
        }
        self.gcode_ring.deinit();
        self.gcode_ring = next;
    }

    /// `[data_store] temperature_store_size`. Sensors already tracked change
    /// size, and lose their samples, at the next `reconcileTemperatures`.
    pub fn setTemperatureStoreSize(self: *DataStoreCtx, capacity: usize) !void {
        if (capacity == 0 or capacity > max_store_capacity) return error.InvalidCapacity;
        // See setGcodeStoreSize: config applies before setIo.
        if (self.io) |io| self.temp_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.temp_mutex.unlock(io);
        self.temp_capacity = capacity;
    }

    pub fn deinit(self: *DataStoreCtx) void {
        self.gcode_ring.deinit();
        freeSensors(self.gpa, &self.sensors);
        freeNames(self.gpa, &self.monitors);
    }

    /// Track the sensors Klippy reports after a ready handshake. A field that
    /// was already tracked keeps its samples. A failure leaves the store as it was.
    pub fn reconcileTemperatures(self: *DataStoreCtx, io: std.Io, names: []const []const u8, monitors: []const []const u8, status: std.json.ObjectMap) !void {
        self.temp_mutex.lockUncancelable(io);
        defer self.temp_mutex.unlock(io);
        var next: std.StringHashMapUnmanaged(SensorStore) = .empty;
        defer freeSensors(self.gpa, &next);
        var hidden: std.StringHashMapUnmanaged(void) = .empty;
        defer freeNames(self.gpa, &hidden);
        for ([_][]const []const u8{ names, monitors }, 0..) |list, index| {
            for (list) |name| {
                const value = status.get(name) orelse continue;
                if (value != .object) continue;
                if (!next.contains(name)) {
                    if (next.count() >= max_tracked_sensors) continue;
                    var sensor = try self.newSensor(name, value.object) orelse continue;
                    errdefer sensor.deinit(self.gpa);
                    try next.ensureUnusedCapacity(self.gpa, 1);
                    next.putAssumeCapacity(try self.gpa.dupe(u8, name), sensor);
                }
                if (index == 1 and !hidden.contains(name)) {
                    try hidden.ensureUnusedCapacity(self.gpa, 1);
                    hidden.putAssumeCapacity(try self.gpa.dupe(u8, name), {});
                }
            }
        }
        // Nothing can fail from here on, so retained samples can move.
        self.addDueSamples(awakeNow(io));
        // As in Moonraker, the first sample comes one second after the sensors.
        if (self.next_sample != null and self.sensors.count() == 0) self.next_sample = awakeNow(io) + sample_interval;
        var it = next.iterator();
        while (it.next()) |entry| {
            for (&entry.value_ptr.series.values, 0..) |*slot, i| {
                const series = if (slot.*) |*series| series else continue;
                if (series.samples.buffer.len == 0) {
                    if (self.sensors.getPtr(entry.key_ptr.*)) |prev_sensor| {
                        if (prev_sensor.series.values[i]) |*prev_series| {
                            if (prev_series.capacity == series.capacity) {
                                std.mem.swap(std.Deque(f64), &series.samples, &prev_series.samples);
                            }
                        }
                    }
                }
                series.sample(self.gpa, 1);
            }
        }
        std.mem.swap(@TypeOf(next), &next, &self.sensors);
        std.mem.swap(@TypeOf(hidden), &hidden, &self.monitors);
    }

    /// The fields `obj` reports, or null when it reports none. A field whose
    /// samples are kept from `self.sensors` gets no buffer; new series start
    /// with a small initial capacity (up to 16 samples) and grow lazily.
    fn newSensor(self: *DataStoreCtx, name: []const u8, obj: std.json.ObjectMap) !?SensorStore {
        const previous = self.sensors.getPtr(name);
        var sensor: SensorStore = .{};
        errdefer sensor.deinit(self.gpa);
        var reported = false;
        for (std.enums.values(TempField)) |field| {
            const value = reading(obj, field) orelse continue;
            reported = true;
            const kept = if (previous) |p| if (p.series.get(field)) |series| series.capacity == self.temp_capacity else false else false;
            const initial = @min(self.temp_capacity, @as(usize, 16));
            sensor.series.set(field, .{ .last = value, .capacity = self.temp_capacity, .samples = if (kept) .empty else try .initCapacity(self.gpa, initial) });
        }
        return if (reported) sensor else null;
    }

    /// Replace the newest readings with those in a status update. Omitted
    /// fields keep theirs, and fields the sensor did not report at the
    /// handshake are ignored.
    pub fn cacheReadings(self: *DataStoreCtx, io: std.Io, name: []const u8, obj: std.json.ObjectMap) void {
        self.temp_mutex.lockUncancelable(io);
        defer self.temp_mutex.unlock(io);
        const sensor = self.sensors.getPtr(name) orelse return;
        self.addDueSamples(awakeNow(io));
        for (&sensor.series.values, std.enums.values(TempField)) |*slot, field| {
            if (slot.*) |*series| series.last = reading(obj, field) orelse series.last;
        }
    }

    /// Replace the newest readings for all sensors present in a status update
    /// under a single lock acquisition and clock read. Omitted fields keep
    /// theirs, and fields the sensor did not report at the handshake are ignored.
    pub fn cacheStatusReadings(self: *DataStoreCtx, io: std.Io, status_obj: std.json.ObjectMap) void {
        self.temp_mutex.lockUncancelable(io);
        defer self.temp_mutex.unlock(io);
        var sampled = false;
        var it = status_obj.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .object) continue;
            const sensor = self.sensors.getPtr(entry.key_ptr.*) orelse continue;
            if (!sampled) {
                self.addDueSamples(awakeNow(io));
                sampled = true;
            }
            for (&sensor.series.values, std.enums.values(TempField)) |*slot, field| {
                if (slot.*) |*series| series.last = reading(entry.value_ptr.object, field) orelse series.last;
            }
        }
    }

    /// Let time add samples. Only the daemon calls this, before Klippy connects.
    pub fn startSampling(self: *DataStoreCtx, io: std.Io) void {
        self.temp_mutex.lockUncancelable(io);
        defer self.temp_mutex.unlock(io);
        self.next_sample = awakeNow(io) + sample_interval;
    }

    /// Add the samples due by `now`. Readings change only under `temp_mutex`,
    /// which the caller holds, so all of them have the current readings.
    fn addDueSamples(self: *DataStoreCtx, now: i96) void {
        const next = self.next_sample orelse return;
        if (now < next) return;
        const due = @divFloor(now - next, sample_interval) + 1;
        self.next_sample = next + due * sample_interval;
        self.addSamples(std.math.lossyCast(usize, due));
    }

    fn addSamples(self: *DataStoreCtx, count: usize) void {
        var it = self.sensors.valueIterator();
        while (it.next()) |sensor| {
            for (&sensor.series.values) |*slot| if (slot.*) |*series| series.sample(self.gpa, count);
        }
    }

    /// Record a Klippy gcode response (type="response") before notification.
    pub fn pushGcodeResponse(self: *DataStoreCtx, message: []const u8, time: f64) !void {
        const io_opt = self.io;
        if (io_opt) |io| self.gcode_mutex.lockUncancelable(io);
        defer if (io_opt) |io| self.gcode_mutex.unlock(io);
        try self.gcode_ring.push(message, time, .response);
    }

    /// Push a gcode command entry (type="command").
    pub fn pushGcodeCommand(self: *DataStoreCtx, message: []const u8, time: f64) !void {
        if (std.mem.trim(u8, message, " \t\r\n").len == 0) return;
        const io_opt = self.io;
        if (io_opt) |io| self.gcode_mutex.lockUncancelable(io);
        defer if (io_opt) |io| self.gcode_mutex.unlock(io);
        try self.gcode_ring.push(message, time, .command);
    }
};

// --- Handlers ---

/// GET /server/gcode_store → {"gcode_store": [...]}
pub fn handleGcodeStore(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DataStoreCtx = @ptrCast(@alignCast(ctx));
    // Copy only the selected window into request storage before eviction
    // can invalidate any of its message strings.
    const count = try webreq.optional(i64, params, "count");
    if (c.io) |io| c.gcode_mutex.lockUncancelable(io);
    defer if (c.io) |io| c.gcode_mutex.unlock(io);
    const n = c.gcode_ring.entries.len;
    // data_store.py returns `list(queue)[-count:]`: 0 keeps every entry and a
    // negative count drops the oldest |count|. lossyCast clamps i64 counts a
    // 32-bit usize cannot hold.
    const first: usize = if (count) |cnt|
        if (cnt > 0) n - @min(std.math.lossyCast(usize, cnt), n) else @min(std.math.lossyCast(usize, @abs(cnt)), n)
    else
        0;

    var arr = try std.json.Array.initCapacity(alloc, n - first);
    for (first..n) |index| {
        const entry = c.gcode_ring.entries.at(index);
        var obj: std.json.ObjectMap = .empty;
        // The fixed schema needs no growth slack.
        try obj.entries.setCapacity(alloc, @typeInfo(GcodeEntry).@"struct".field_names.len);
        try obj.reIndex(alloc);
        obj.putAssumeCapacity("message", .{ .string = try alloc.dupe(u8, entry.message) });
        obj.putAssumeCapacity("time", .{ .float = entry.time });
        obj.putAssumeCapacity("type", .{ .string = @tagName(entry.type) });
        arr.appendAssumeCapacity(.{ .object = obj });
    }

    var result: std.json.ObjectMap = .empty;
    try result.put(alloc, "gcode_store", .{ .array = arr });
    return .{ .object = result };
}

/// Zero-DOM raw JSON fast path for `GET /server/gcode_store`.
pub fn handleGcodeStoreRaw(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!registry.RawReply {
    const c: *DataStoreCtx = @ptrCast(@alignCast(ctx));
    const count = try webreq.optional(i64, params, "count");
    if (c.io) |io| c.gcode_mutex.lockUncancelable(io);
    defer if (c.io) |io| c.gcode_mutex.unlock(io);
    const n = c.gcode_ring.entries.len;
    const first: usize = if (count) |cnt|
        if (cnt > 0) n - @min(std.math.lossyCast(usize, cnt), n) else @min(std.math.lossyCast(usize, @abs(cnt)), n)
    else
        0;
    const items = n - first;
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 48 + items * 64);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"result\":{\"gcode_store\":[") catch return error.OutOfMemory;
    for (first..n, 0..) |index, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        const entry = c.gcode_ring.entries.at(index);
        w.writeAll("{\"message\":") catch return error.OutOfMemory;
        jv.writeJsonString(w, entry.message) catch return error.OutOfMemory;
        w.writeAll(",\"time\":") catch return error.OutOfMemory;
        jv.writeJsonFloat(w, entry.time) catch return error.OutOfMemory;
        w.writeAll(",\"type\":\"") catch return error.OutOfMemory;
        w.writeAll(@tagName(entry.type)) catch return error.OutOfMemory;
        w.writeAll("\"}") catch return error.OutOfMemory;
    }
    w.writeAll("]}}") catch return error.OutOfMemory;
    return .{ .raw_wrapped = try aw.toOwnedSlice() };
}

/// GET /server/temperature_store → {"<sensor>": {"temperatures": [...], ...}}
/// Snapshots the per-sensor ring buffers fed from the Klippy status stream.
/// Heaters include targets+powers; fans include targets+speeds; plain sensors
/// only temperatures, as in Moonraker's data_store.
pub fn handleTempStore(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DataStoreCtx = @ptrCast(@alignCast(ctx));
    const include_monitors = ((try webreq.optional(bool, params, "include_monitors")) orelse false);

    const io = c.io orelse return .{ .object = .empty };

    c.temp_mutex.lockUncancelable(io);
    defer c.temp_mutex.unlock(io);
    c.addDueSamples(awakeNow(io));
    // Sorted names: StringHashMap iteration is hash order, so an unsorted
    // walk makes response bytes depend on insertion/capacity history (DST).
    var names: std.ArrayList([]const u8) = try .initCapacity(alloc, c.sensors.count());
    defer names.deinit(alloc);
    {
        var kit = c.sensors.keyIterator();
        while (kit.next()) |k| {
            if (!include_monitors and c.monitors.contains(k.*)) continue;
            names.appendAssumeCapacity(k.*);
        }
    }
    sort_strings.sort(names.items);
    var result: std.json.ObjectMap = .empty;
    try result.ensureTotalCapacity(alloc, names.items.len);
    for (names.items) |name| {
        const s = c.sensors.getPtr(name).?;
        var field_count: usize = 0;
        inline for (comptime std.enums.values(TempField)) |field| {
            if (s.series.get(field) != null) field_count += 1;
        }
        var obj: std.json.ObjectMap = .empty;
        try obj.ensureTotalCapacity(alloc, field_count);
        inline for (comptime std.enums.values(TempField)) |field| {
            if (s.series.get(field)) |series| {
                var samples = try std.json.Array.initCapacity(alloc, series.samples.len);
                for (0..series.samples.len) |i| {
                    const value = series.samples.at(i);
                    samples.appendAssumeCapacity(if (std.math.isNan(value)) .null else .{ .float = value });
                }
                obj.putAssumeCapacity(@tagName(field) ++ "s", .{ .array = samples });
            }
        }
        result.putAssumeCapacity(try alloc.dupe(u8, name), .{ .object = obj });
    }
    return .{ .object = result };
}

/// Zero-DOM raw JSON fast path for `GET /server/temperature_store`.
pub fn handleTempStoreRaw(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!registry.RawReply {
    const c: *DataStoreCtx = @ptrCast(@alignCast(ctx));
    const include_monitors = ((try webreq.optional(bool, params, "include_monitors")) orelse false);

    const io = c.io orelse return .{ .raw_wrapped = try alloc.dupe(u8, "{\"result\":{}}") };

    c.temp_mutex.lockUncancelable(io);
    defer c.temp_mutex.unlock(io);
    c.addDueSamples(awakeNow(io));
    var names: std.ArrayList([]const u8) = try .initCapacity(alloc, c.sensors.count());
    defer names.deinit(alloc);
    {
        var kit = c.sensors.keyIterator();
        while (kit.next()) |k| {
            if (!include_monitors and c.monitors.contains(k.*)) continue;
            names.appendAssumeCapacity(k.*);
        }
    }
    sort_strings.sort(names.items);

    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, 32 + names.items.len * 128);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"result\":{") catch return error.OutOfMemory;
    for (names.items, 0..) |name, ni| {
        if (ni != 0) w.writeByte(',') catch return error.OutOfMemory;
        jv.writeJsonString(w, name) catch return error.OutOfMemory;
        w.writeAll(":{") catch return error.OutOfMemory;
        const s = c.sensors.getPtr(name).?;
        var first_field = true;
        inline for (comptime std.enums.values(TempField)) |field| {
            if (s.series.get(field)) |series| {
                if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
                first_field = false;
                w.writeAll("\"" ++ @tagName(field) ++ "s\":[") catch return error.OutOfMemory;
                for (0..series.samples.len) |i| {
                    if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                    const value = series.samples.at(i);
                    if (std.math.isNan(value)) {
                        w.writeAll("null") catch return error.OutOfMemory;
                    } else {
                        jv.writeJsonFloat(w, value) catch return error.OutOfMemory;
                    }
                }
                w.writeByte(']') catch return error.OutOfMemory;
            }
        }
        w.writeByte('}') catch return error.OutOfMemory;
    }
    w.writeAll("}}") catch return error.OutOfMemory;
    return .{ .raw_wrapped = try aw.toOwnedSlice() };
}

// --- Registration ---

pub fn registerDataStore(reg: *Registry, ctx: *DataStoreCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpointRaw(
        .{ .path = "/server/gcode_store", .methods = &.{.GET} },
        c,
        handleGcodeStore,
        handleGcodeStoreRaw,
    );
    try reg.registerEndpointRaw(
        .{ .path = "/server/temperature_store", .methods = &.{.GET} },
        c,
        handleTempStore,
        handleTempStoreRaw,
    );
}

// --- Tests ---

const testing = std.testing;

// --- Ring buffer unit tests ---

test "GcodeRingBuffer rejects a capacity outside its bounds" {
    try testing.expectError(error.InvalidCapacity, GcodeRingBuffer.init(testing.allocator, 0));
    try testing.expectError(error.InvalidCapacity, GcodeRingBuffer.init(testing.allocator, max_store_capacity + 1));
}

test "fuzz GcodeRingBuffer: keeps the newest entries in order, also after a resize" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var ctx = try DataStoreCtx.init(testing.allocator);
            defer ctx.deinit();
            const capacity = smith.valueRangeAtMostWithHash(u8, 1, 8, 0);
            try ctx.setGcodeStoreSize(capacity);
            const pushes = smith.valueRangeAtMostWithHash(u8, 0, 20, 1);
            var buf: [8]u8 = undefined;
            for (0..pushes) |i| {
                const message = try std.mem.print(&buf, "line {d}", .{i});
                if (i % 2 == 0) try ctx.pushGcodeResponse(message, @floatFromInt(i)) else try ctx.pushGcodeCommand(message, @floatFromInt(i));
            }
            const resized = smith.valueRangeAtMostWithHash(u8, 1, 8, 2);
            try ctx.setGcodeStoreSize(resized);
            const entries = &ctx.gcode_ring.entries;
            try testing.expectEqual(resized, ctx.gcode_ring.capacity);
            try testing.expectEqual(@min(pushes, capacity, resized), entries.len);
            for (0..entries.len) |i| {
                const n = pushes - entries.len + i;
                const entry = entries.at(i);
                try testing.expectEqualStrings(try std.mem.print(&buf, "line {d}", .{n}), entry.message);
                try testing.expectEqual(@as(f64, @floatFromInt(n)), entry.time);
                try testing.expectEqual(if (n % 2 == 0) GcodeEntryType.response else .command, entry.type);
            }
        }
    }.run, .{});
}

test "bounded stores stay whole when an allocation fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first = try mkParams(arena.allocator(), "{\"bed\":{\"temperature\":1,\"target\":2},\"fan\":{\"temperature\":3}}");
    const second = try mkParams(arena.allocator(), "{\"bed\":{\"temperature\":4,\"power\":1},\"new\":{\"temperature\":5}}");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, before: std.json.ObjectMap, after: std.json.ObjectMap) !void {
            var ctx = try DataStoreCtx.init(alloc);
            defer ctx.deinit();
            ctx.setIo(testing.io);
            try ctx.setTemperatureStoreSize(3);
            for (0..3) |i| try ctx.pushGcodeResponse("entry", @floatFromInt(i));
            try ctx.setGcodeStoreSize(2);
            try testing.expectEqual(@as(f64, 1), ctx.gcode_ring.entries.at(0).time);
            try ctx.reconcileTemperatures(testing.io, &.{ "bed", "fan" }, &.{"fan"}, before);
            ctx.reconcileTemperatures(testing.io, &.{ "bed", "new" }, &.{"new"}, after) catch |err| {
                try testing.expectEqual(@as(f64, 2), ctx.sensors.get("bed").?.last(.target));
                try testing.expectEqual(@as(usize, 1), ctx.sensors.get("bed").?.series.get(.temperature).?.samples.len);
                try testing.expect(ctx.monitors.contains("fan"));
                return err;
            };
            try testing.expectEqual(@as(usize, 2), ctx.sensors.get("bed").?.series.get(.temperature).?.samples.len);
            try testing.expect(ctx.monitors.contains("new") and !ctx.sensors.contains("fan"));
        }
    }.run, .{ first.object, second.object });
}

// --- Handler tests ---

const mkParams = jv.parseParams;

/// Track the sensors in the JSON object `status`, hiding those in `monitors`.
fn track(ctx: *DataStoreCtx, monitors: []const []const u8, status: []const u8) !void {
    return trackAt(ctx, testing.io, monitors, status);
}

fn trackAt(ctx: *DataStoreCtx, io: std.Io, monitors: []const []const u8, status: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, status, .{});
    defer parsed.deinit();
    try ctx.reconcileTemperatures(io, parsed.value.object.keys(), monitors, parsed.value.object);
}

fn cache(ctx: *DataStoreCtx, name: []const u8, update: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, update, .{});
    defer parsed.deinit();
    ctx.cacheReadings(testing.io, name, parsed.value.object);
}

test "handleGcodeStore: empty store returns empty array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();

    for ([_][]const u8{ "null", "{\"count\":0}", "{\"count\":3}", "{\"count\":-3}" }) |params| {
        const result = try handleGcodeStore(@ptrCast(&ctx), try mkParams(a, params), a);
        try testing.expectEqual(@as(usize, 0), result.object.get("gcode_store").?.array.items.len);
    }
}

test "setGcodeStoreSize: keeps only the newest entries that fit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();
    ctx.setIo(std.testing.io);
    try ctx.setGcodeStoreSize(2);
    try ctx.pushGcodeCommand("one", 1);
    try ctx.pushGcodeCommand("two", 2);
    try ctx.pushGcodeCommand("three", 3);
    const result = try handleGcodeStore(@ptrCast(&ctx), .null, a);
    const arr = result.object.get("gcode_store").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    try testing.expectEqualStrings("two", arr.items[0].object.get("message").?.string);
    try testing.expectEqualStrings("three", arr.items[1].object.get("message").?.string);
}

test "handleGcodeStore: entries appear with correct shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();

    try ctx.pushGcodeResponse("OK", 100.0);
    try ctx.pushGcodeCommand("G28", 101.0);

    const result = try handleGcodeStore(@ptrCast(&ctx), .null, a);
    const arr = result.object.get("gcode_store").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    try testing.expectEqualStrings("OK", arr.items[0].object.get("message").?.string);
    try testing.expectEqualStrings("response", arr.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("G28", arr.items[1].object.get("message").?.string);
    try testing.expectEqualStrings("command", arr.items[1].object.get("type").?.string);
}

test "handleGcodeStore: count param limits entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();

    try ctx.pushGcodeResponse("msg1", 1.0);
    try ctx.pushGcodeResponse("msg2", 2.0);
    try ctx.pushGcodeResponse("msg3", 3.0);

    const params = try mkParams(a, "{\"count\":2}");
    const result = try handleGcodeStore(@ptrCast(&ctx), params, a);
    const arr = result.object.get("gcode_store").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
    try testing.expectEqualStrings("msg2", arr.items[0].object.get("message").?.string);
    try testing.expectEqualStrings("msg3", arr.items[1].object.get("message").?.string);
}

test "handleGcodeStore: count follows Python list[-count:] slicing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();
    try ctx.pushGcodeResponse("msg1", 1.0);
    try ctx.pushGcodeResponse("msg2", 2.0);
    try ctx.pushGcodeResponse("msg3", 3.0);

    const cases = [_]struct { params: []const u8, len: usize, first: []const u8 }{
        .{ .params = "{\"count\":0}", .len = 3, .first = "msg1" },
        .{ .params = "{\"count\":-1}", .len = 2, .first = "msg2" },
        .{ .params = "{\"count\":-9223372036854775808}", .len = 0, .first = "" },
        .{ .params = "{\"count\":9223372036854775807}", .len = 3, .first = "msg1" },
    };
    for (cases) |case| {
        const result = try handleGcodeStore(@ptrCast(&ctx), try mkParams(a, case.params), a);
        const arr = result.object.get("gcode_store").?.array;
        try testing.expectEqual(case.len, arr.items.len);
        if (case.len > 0) try testing.expectEqualStrings(case.first, arr.items[0].object.get("message").?.string);
    }
}

test "gcode snapshots allocate for the requested count and preserve wrapped order" {
    const a = testing.allocator;
    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();
    for (0..1024) |index| try ctx.pushGcodeResponse("kept", @floatFromInt(index));
    var params: std.json.ObjectMap = .empty;
    defer params.deinit(a);
    try params.put(a, "count", .{ .integer = 1 });
    var tracked = testing.FailingAllocator.init(a, .{});
    var arena = std.heap.ArenaAllocator.init(tracked.allocator());
    defer arena.deinit();
    const result = try handleGcodeStore(&ctx, .{ .object = params }, arena.allocator());
    const entries = result.object.get("gcode_store").?.array.items;
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqual(@as(f64, 1023), entries[0].object.get("time").?.float);
    try testing.expectEqualStrings("kept", entries[0].object.get("message").?.string);
    try testing.expect(tracked.allocated_bytes < 8192);
    const full = try handleGcodeStore(&ctx, .null, arena.allocator());
    const all = full.object.get("gcode_store").?.array.items;
    try testing.expectEqual(@as(usize, 1000), all.len);
    for (all, 24..) |entry, index| {
        try testing.expectEqual(@as(f64, @floatFromInt(index)), entry.object.get("time").?.float);
        try testing.expectEqualStrings("response", entry.object.get("type").?.string);
    }
    try testing.expect(tracked.allocated_bytes < 512 * 1024);
}

test "gcode snapshots release partial output after every allocation failure" {
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    for (0..3) |index| try ctx.pushGcodeCommand("kept", @floatFromInt(index));
    var no_resize = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(alloc: std.mem.Allocator, store: *DataStoreCtx) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const result = try handleGcodeStore(store, .null, arena.allocator());
            const entries = result.object.get("gcode_store").?.array.items;
            try testing.expectEqual(@as(usize, 3), entries.len);
            for (entries, 0..) |entry, index| try testing.expectEqual(@as(f64, @floatFromInt(index)), entry.object.get("time").?.float);
        }
    }.run, .{&ctx});
}

test "handleTempStore: returns empty object (no Klippy)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();

    const result = try handleTempStore(@ptrCast(&ctx), .null, a);
    try testing.expect(result == .object);
    try testing.expectEqual(@as(usize, 0), result.object.count());
}

test "handleTempStore: include_monitors param accepted without error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(std.testing.io);
    try track(&ctx, &.{"temperature_fan exhaust"},
        \\{"temperature_fan exhaust":{"temperature":40},"heater_bed":{"temperature":60,"target":60,"power":0.5}}
    );

    // Default and explicit false hide monitors but keep plain sensors;
    // only include_monitors=true reveals them. Asserting just ".object"
    // would pass if the flag were ignored (and monitors leaked by default).
    const hidden = try handleTempStore(@ptrCast(&ctx), .null, a);
    try testing.expect(hidden.object.get("temperature_fan exhaust") == null);
    try testing.expect(hidden.object.get("heater_bed") != null);
    const off = try handleTempStore(@ptrCast(&ctx), try mkParams(a, "{\"include_monitors\":false}"), a);
    try testing.expect(off.object.get("temperature_fan exhaust") == null);
    const params = try mkParams(a, "{\"include_monitors\":true}");
    const result = try handleTempStore(@ptrCast(&ctx), params, a);
    const shown = result.object.get("temperature_fan exhaust").?.object;
    try testing.expectEqual(@as(f64, 40.0), shown.get("temperatures").?.array.items[0].float);
    try testing.expect(result.object.contains("heater_bed"));
    // Wrong-typed flag is a type error, not silently coerced.
    try testing.expectError(error.InvalidParams, handleTempStore(@ptrCast(&ctx), try mkParams(a, "{\"include_monitors\":\"yes\"}"), a));
}

test "handleTempStore: sensor keys serialize sorted for byte-for-byte replay (DST)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(std.testing.io);
    // Insert in reverse-sorted order; serialized keys must still be sorted.
    try track(&ctx, &.{},
        \\{"z-extruder":{"temperature":200},"a-bed":{"temperature":60},"m-chamber":{"temperature":40}}
    );
    const result = try handleTempStore(@ptrCast(&ctx), .null, a);
    const keys = result.object.keys();
    try testing.expectEqual(@as(usize, 3), keys.len);
    try testing.expectEqualStrings("a-bed", keys[0]);
    try testing.expectEqualStrings("m-chamber", keys[1]);
    try testing.expectEqualStrings("z-extruder", keys[2]);
}

test "pushGcodeCommand: empty/whitespace-only message is not stored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = try DataStoreCtx.init(a);
    defer ctx.deinit();

    try ctx.pushGcodeCommand("   ", 1.0);
    try ctx.pushGcodeCommand("\n\t", 2.0);

    const result = try handleGcodeStore(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(usize, 0), result.object.get("gcode_store").?.array.items.len);
}

test "registerDataStore: wires routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var ctx = try DataStoreCtx.init(alloc);
    defer ctx.deinit();

    try registerDataStore(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/gcode_store") != null);
    try testing.expect(reg.lookup(.GET, "/server/temperature_store") != null);
    try testing.expect(d.methods.get("server.gcode_store") != null);
    try testing.expect(d.methods.get("server.temperature_store") != null);
}

// --- Fuzz tests ---

test "fuzz handleGcodeStore: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var ctx = DataStoreCtx.init(a) catch return;
            defer ctx.deinit();

            ctx.pushGcodeResponse("ok", 1.0) catch {};
            ctx.pushGcodeCommand("G28", 2.0) catch {};

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"count\":0}",
                "{\"count\":1}",
                "{\"count\":9999}",
                "{\"count\":-1}",
                "1",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handleGcodeStore(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "temperature updates replace the reading, the sampler stores it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(testing.io);
    try ctx.setTemperatureStoreSize(3);
    try track(&ctx, &.{},
        \\{"extruder":{"temperature":30,"target":0,"power":0},"plain":{"temperature":25,"humidity":4}}
    );
    try cache(&ctx, "extruder", "{\"temperature\":31.234}");
    try cache(&ctx, "extruder", "{\"target\":20,\"power\":0.1234,\"speed\":1}");
    try cache(&ctx, "unknown", "{\"temperature\":1}");
    for (0..3) |_| ctx.addSamples(1);
    const store = (try handleTempStore(&ctx, .null, arena.allocator())).object;
    try testing.expectEqualStrings(
        \\{"extruder":{"temperatures":[31.23,31.23,31.23],"targets":[20,20,20],"powers":[0.12,0.12,0.12]},"plain":{"temperatures":[25,25,25]}}
    , try std.json.Stringify.valueAlloc(arena.allocator(), std.json.Value{ .object = store }, .{}));
    // Readings JSON cannot represent, or of another type, are not stored.
    try cache(&ctx, "extruder", "{\"temperature\":1e999,\"target\":\"hot\",\"power\":1e308}");
    const extruder = ctx.sensors.get("extruder").?;
    try testing.expectEqual(@as(f64, 31.23), extruder.last(.temperature));
    try testing.expectEqual(@as(f64, 20), extruder.last(.target));
    try testing.expectEqual(@as(f64, 1e308), extruder.last(.power));
    try testing.expectEqual(@as(f64, 0), extruder.last(.speed));
}

test "plain temperature sensors allocate only their reported field" {
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var ctx = try DataStoreCtx.init(tracked.allocator());
    defer ctx.deinit();
    ctx.setIo(testing.io);
    const before = tracked.allocated_bytes;
    try track(&ctx, &.{}, "{\"plain\":{\"temperature\":25}}");
    try testing.expect(tracked.allocated_bytes - before < 2 * temp_store_size * @sizeOf(f64));
}

test "temperature response retains less than two full JSON windows" {
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(testing.io);
    try track(&ctx, &.{}, "{\"plain\":{\"temperature\":0}}");
    var update: std.json.ObjectMap = .empty;
    defer update.deinit(testing.allocator);
    for (1..temp_store_size + 50) |value| {
        try update.put(testing.allocator, "temperature", .{ .integer = @intCast(value) });
        ctx.cacheReadings(testing.io, "plain", update);
        ctx.addSamples(1);
    }
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var req_arena = std.heap.ArenaAllocator.init(tracked.allocator());
    defer req_arena.deinit();
    const response = try handleTempStore(&ctx, .null, req_arena.allocator());
    const values = response.object.get("plain").?.object.get("temperatures").?.array.items;
    try testing.expectEqual(temp_store_size, values.len);
    try testing.expectEqual(@as(f64, 50), values[0].float);
    try testing.expectEqual(@as(f64, temp_store_size + 49), values[values.len - 1].float);
    const retained = tracked.allocated_bytes - tracked.freed_bytes;
    try testing.expect(retained < 2 * temp_store_size * @sizeOf(std.json.Value));
}

test "temperature store bounds tracked sensor and monitor names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    const reported = try mkParams(a, "{\"temperature\":25}");
    var status: std.json.ObjectMap = .empty;
    for (0..max_tracked_sensors + 32) |i| try status.put(a, try a.print("sensor {d}", .{i}), reported);
    try ctx.setTemperatureStoreSize(1);
    try ctx.reconcileTemperatures(testing.io, status.keys(), status.keys(), status);
    try testing.expectEqual(max_tracked_sensors, ctx.sensors.count());
    try testing.expectEqual(max_tracked_sensors, ctx.monitors.count());
    try cache(&ctx, "sensor 0", "{\"temperature\":26}");
    try testing.expectEqual(@as(f64, 26), ctx.sensors.get("sensor 0").?.last(.temperature));
}

/// Monotonic and wall time set by the test; every other operation fails.
const FakeClock = struct {
    awake: i96 = 0,
    wall: i96 = 0,
    vtable: std.Io.VTable = std.Io.failing.vtable.*,

    fn now(raw: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        const self: *FakeClock = @ptrCast(@alignCast(raw.?));
        return .{ .nanoseconds = if (clock == .awake) self.awake else self.wall };
    }

    fn io(self: *FakeClock) std.Io {
        self.vtable.now = now;
        return .{ .userdata = self, .vtable = &self.vtable };
    }
};

// Klippy leaves after 1002.5 s without the store being told. The expected
// readings are the output of Moonraker's data_store.py for the same events.
test "temperature store reads as Moonraker's after idle time, a reconnect and a clock jump" {
    var clock: FakeClock = .{};
    const io = clock.io();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    try ctx.setTemperatureStoreSize(6);
    ctx.startSampling(io);
    const Step = struct { ms: i96, ready: ?[]const u8 = null, update: ?[]const u8 = null, wall: ?i96 = null, read: ?[]const u8 = null };
    for ([_]Step{
        .{ .ms = 0, .ready = "{\"extruder\":{\"temperature\":20,\"target\":0}}" },
        .{ .ms = 400, .update = "{\"extruder\":{\"temperature\":21}}" },
        .{ .ms = 1600, .update = "{\"extruder\":{\"temperature\":22}}" },
        .{ .ms = 2500, .read = "{\"extruder\":{\"temperatures\":[20,21,22],\"targets\":[0,0,0]}}" },
        .{ .ms = 1000500, .read = "{\"extruder\":{\"temperatures\":[22,22,22,22,22,22],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1000600, .update = "{\"extruder\":{\"temperature\":23}}" },
        .{ .ms = 1002500, .read = "{\"extruder\":{\"temperatures\":[22,22,22,22,23,23],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1005500, .read = "{\"extruder\":{\"temperatures\":[22,23,23,23,23,23],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1010300, .ready = "{\"extruder\":{\"temperature\":40,\"target\":0}}" },
        .{ .ms = 1010400, .read = "{\"extruder\":{\"temperatures\":[23,23,23,23,23,40],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1012500, .read = "{\"extruder\":{\"temperatures\":[23,23,23,40,40,40],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1012600, .wall = 4000000000 },
        .{ .ms = 1013500, .read = "{\"extruder\":{\"temperatures\":[23,23,40,40,40,40],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1013600, .wall = 1000000000 },
        .{ .ms = 1014500, .read = "{\"extruder\":{\"temperatures\":[23,40,40,40,40,40],\"targets\":[0,0,0,0,0,0]}}" },
        .{ .ms = 1016400, .ready = "{\"extruder\":{\"temperature\":41},\"bed\":{\"temperature\":60}}" },
        .{ .ms = 1017500, .read = "{\"bed\":{\"temperatures\":[60,60]},\"extruder\":{\"temperatures\":[40,40,40,40,41,41]}}" },
        .{ .ms = 1020200, .ready = "{}" },
        .{ .ms = 1025500, .read = "{}" },
        .{ .ms = 1030700, .ready = "{\"extruder\":{\"temperature\":10}}" },
        .{ .ms = 1031600, .read = "{\"extruder\":{\"temperatures\":[10]}}" },
        .{ .ms = 1031800, .read = "{\"extruder\":{\"temperatures\":[10,10]}}" },
    }) |step| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        clock.awake = step.ms * std.time.ns_per_ms;
        if (step.wall) |seconds| clock.wall = seconds * std.time.ns_per_s;
        if (step.ready) |text| {
            const status = (try mkParams(a, text)).object;
            try ctx.reconcileTemperatures(io, status.keys(), &.{}, status);
        }
        if (step.update) |text| ctx.cacheReadings(io, "extruder", (try mkParams(a, text)).object.get("extruder").?.object);
        if (step.read) |expected|
            try testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(a, try handleTempStore(&ctx, .null, a), .{}));
    }
}

test "addDueSamples: random update times give the series of a one-second timer" {
    var prng = std.Random.DefaultPrng.init(0x5A3);
    const random = prng.random();
    for (0..200) |_| {
        var clock: FakeClock = .{};
        const io = clock.io();
        var ctx = try DataStoreCtx.init(testing.allocator);
        defer ctx.deinit();
        const capacity = random.intRangeAtMost(usize, 1, 8);
        try ctx.setTemperatureStoreSize(capacity);
        ctx.startSampling(io);
        try trackAt(&ctx, io, &.{}, "{\"s\":{\"temperature\":0,\"target\":0}}");
        // Every reading the timer would have stored.
        var expected: [1 + 16 * 4]f64 = @splat(0);
        var len: usize = 1;
        for (1..17) |i| {
            const before = @divFloor(clock.awake, sample_interval);
            clock.awake += random.intRangeAtMost(i96, 0, 3999) * std.time.ns_per_ms;
            const due: usize = @intCast(@divFloor(clock.awake, sample_interval) - before);
            @memset(expected[len..][0..due], @floatFromInt(i - 1));
            len += due;
            var update: std.json.ObjectMap = .empty;
            defer update.deinit(testing.allocator);
            try update.put(testing.allocator, "temperature", .{ .integer = @intCast(i) });
            ctx.cacheReadings(io, "s", update);
            const stored = ctx.sensors.get("s").?.series;
            const samples = stored.get(.temperature).?.samples;
            try testing.expectEqual(@min(len, capacity), samples.len);
            try testing.expectEqual(samples.len, stored.get(.target).?.samples.len);
            for (expected[len - samples.len .. len], 0..) |value, at| try testing.expectEqual(value, samples.at(at));
        }
    }
}

test "startSampling: reading the store adds the samples due" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(testing.io);
    try ctx.setTemperatureStoreSize(3);
    ctx.startSampling(testing.io);
    const started = ctx.next_sample.?;
    try track(&ctx, &.{}, "{\"extruder\":{\"temperature\":1}}");
    // The first sensors restart the second.
    try testing.expect(ctx.next_sample.? >= started);
    ctx.next_sample.? -= 60 * sample_interval;
    const store = try handleTempStore(&ctx, .null, arena.allocator());
    try testing.expectEqual(@as(usize, 3), store.object.get("extruder").?.object.get("temperatures").?.array.items.len);
    // Without the daemon's call, time adds nothing.
    ctx.next_sample = null;
    try cache(&ctx, "extruder", "{\"temperature\":2}");
    try testing.expectEqual(@as(?i96, null), ctx.next_sample);
}

test "fuzz handleTempStore: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var ctx = DataStoreCtx.init(a) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"include_monitors\":true}",
                "{\"include_monitors\":false}",
                "{\"include_monitors\":\"yes\"}",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handleTempStore(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "regression: snapshot owns selected messages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    try ctx.setGcodeStoreSize(1);
    try ctx.pushGcodeResponse("old", 1);
    const result = try handleGcodeStore(&ctx, .null, arena.allocator());
    const msg = result.object.get("gcode_store").?.array.items[0].object.get("message").?.string;
    try testing.expect(msg.ptr != ctx.gcode_ring.entries.at(0).message.ptr);
    try ctx.pushGcodeResponse("new", 2);
    try testing.expectEqualStrings("old", msg);
}

test "temperature reconciliation retains shared fields and records null" {
    const io = testing.io;
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    try track(&ctx, &.{"bed"}, "{\"old\":{\"temperature\":22},\"bed\":{\"temperature\":25,\"target\":50}}");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const status = try mkParams(a, "{\"bed\":{\"temperature\":null,\"power\":0.5},\"extra\":{\"temperature\":42}}");
    try ctx.reconcileTemperatures(io, &.{"bed"}, &.{}, status.object);
    ctx.addSamples(1);
    const res = try handleTempStore(&ctx, .null, a);
    try testing.expectEqual(@as(usize, 1), res.object.count());
    const bed = res.object.get("bed").?.object;
    try testing.expect(!bed.contains("targets"));
    const temps = bed.get("temperatures").?.array.items;
    try testing.expectEqual(@as(usize, 3), temps.len);
    try testing.expectEqual(@as(f64, 25), temps[0].float);
    try testing.expect(temps[1] == .null and temps[2] == .null);
    // A new size drops the samples.
    try ctx.setTemperatureStoreSize(2);
    try ctx.reconcileTemperatures(io, &.{"bed"}, &.{}, status.object);
    try testing.expectEqual(@as(usize, 1), ctx.sensors.get("bed").?.series.get(.temperature).?.samples.len);
    try ctx.reconcileTemperatures(io, &.{}, &.{}, .empty);
    try testing.expectEqual(@as(usize, 0), ctx.sensors.count());
}

test "fuzz reconcile temperature snapshots and cache partial updates" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const io = testing.io;
            var ctx = try DataStoreCtx.init(testing.allocator);
            defer ctx.deinit();
            ctx.setIo(io);
            try ctx.setTemperatureStoreSize(2);
            const init = try mkParams(a, "{\"s\":{\"temperature\":1,\"target\":2}}");
            const change = try mkParams(a, "{\"target\":null}");
            const count = smith.valueRangeAtMostWithHash(u8, 1, 12, 0);
            for (0..count) |i| {
                try ctx.reconcileTemperatures(io, &.{"s"}, if (i % 2 == 0) &.{"s"} else &.{}, init.object);
                ctx.cacheReadings(io, "s", change.object);
                ctx.addSamples(1);
                const result = try handleTempStore(&ctx, try mkParams(a, "{\"include_monitors\":true}"), a);
                const s = result.object.get("s").?.object;
                try testing.expectEqual(@as(f64, 1), s.get("temperatures").?.array.items[1].float);
                try testing.expect(s.get("targets").?.array.items[1] == .null);
            }
        }
    }.run, .{});
}

test "handleGcodeStoreRaw and handleTempStoreRaw match DOM handlers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var ctx = try DataStoreCtx.init(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    try ctx.pushGcodeCommand("G28", 1.5);
    try ctx.pushGcodeResponse("ok \"quoted\"", 2.25);
    const status = try mkParams(a, "{\"bed\":{\"temperature\":25.5,\"target\":60.25}}");
    try ctx.reconcileTemperatures(io, &.{"bed"}, &.{}, status.object);
    ctx.addSamples(1);

    const g_raw = try handleGcodeStoreRaw(@ptrCast(&ctx), .null, a);
    const g_parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, g_raw.raw_wrapped, .{});
    const g_items = g_parsed.object.get("result").?.object.get("gcode_store").?.array.items;
    try testing.expectEqual(@as(usize, 2), g_items.len);
    try testing.expectEqualStrings("G28", g_items[0].object.get("message").?.string);
    try testing.expectEqualStrings("ok \"quoted\"", g_items[1].object.get("message").?.string);

    const t_raw = try handleTempStoreRaw(@ptrCast(&ctx), .null, a);
    const t_parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, t_raw.raw_wrapped, .{});
    const bed = t_parsed.object.get("result").?.object.get("bed").?.object;
    try testing.expectEqual(@as(f64, 25.5), bed.get("temperatures").?.array.items[0].float);
    try testing.expectEqual(@as(f64, 60.25), bed.get("targets").?.array.items[0].float);
}
