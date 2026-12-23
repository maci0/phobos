//! server.sensors.* API component — Moonraker-compatible generic sensor support.
//!
//! Matches the endpoints registered in
//! `vendor/moonraker/moonraker/components/sensor.py` (Sensors):
//!
//!   GET /server/sensors/list         → server.sensors.list
//!   GET /server/sensors/info         → server.sensors.info
//!   GET /server/sensors/measurements → server.sensors.measurements
//!
//! Sensor info shape (BaseSensor.get_sensor_info):
//!   id, friendly_name, type, values (dict). `extended` adds parameter_info
//!   and history_fields parsed from the sensor section.
//!
//! Sensor measurements shape (BaseSensor.get_sensor_measurements):
//!   {"<parameter>": [...values]}, at most `sensor_store_size` values each.
//!
//! An unknown sensor name is a 400 error, as Moonraker's plain ServerError:
//!   list → {"sensors": {}}
//!   measurements (no sensor param) → {}
//!
//! MQTT source: `ingestMqttMessage(topic, payload)` feeds inbound MQTT messages
//! into the matching sensor's latest readings. A one-second sampler appends
//! history and emits `notify_sensor_update` for changed readings. The live path is
//! MqttClient reader → MqttCtx.on_message → app bridge → core.run → ingest
//! (under the Core lock); topics are subscribed on connect. A sensor's
//! `state_response_template` is parsed once at configuration and rendered per
//! message (`set_result(name, value)` records measurements). Without a
//! template, each numeric field of a JSON object payload becomes a
//! measurement; Moonraker requires the template.

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const registry = @import("../server/registry.zig");
const notify = @import("../server/notify.zig");
const webreq = @import("../json/params.zig");
const jv = @import("../json/value.zig");
const sensor_template = @import("sensor_template.zig");
const sleep = @import("../util/sleep.zig");
const sensor_config = @import("sensor_config.zig");
const confighelper = @import("../config/confighelper.zig");

const Registry = registry.Registry;
const NotifyBus = notify.NotifyBus;

/// Moonraker's `sensor_store_size` default.
pub const default_store_size: usize = 1200;
/// Distinct measurement names kept per sensor. A payload naming more is
/// truncated: every name holds a `store_size` ring, so the bound caps memory
/// a publisher can claim.
pub const max_parameters: usize = 64;
/// Hard ceiling for `sensor_store_size`: each parameter ring allocates its
/// full capacity up front, and 64 parameters × a typo'd huge size would
/// pre-allocate gigabytes (same bound as `[data_store]` sizes).
pub const max_store_size: usize = 1_000_000;
/// Cap on registered sensors. Each sensor pre-allocates per-parameter
/// history rings, so an unbounded count multiplies straight into RSS.
pub const max_sensors: usize = 256;

// --- Sensor state ---

/// `[sensor <id>]` options. Strings are borrowed for the `addSensor` call.
pub const SensorConfig = struct {
    type: []const u8,
    /// `name`, the friendly name; defaults to the id.
    name: ?[]const u8 = null,
    store_size: usize = default_store_size,
    state_topic: ?[]const u8 = null,
    state_response_template: ?[]const u8 = null,
    config: ?*const confighelper.ConfigParser = null,
    section: ?[]const u8 = null,
};

pub const Sensor = struct {
    id: []const u8,
    type_str: []const u8,
    name: []const u8,
    last_measurements: std.StringHashMap(f64),
    last_value: std.StringHashMap(f64),
    /// Per-parameter history, oldest first, at most `store_size` each.
    history: std.StringHashMap(std.Deque(f64)),
    store_size: usize,
    error_state: ?[]const u8,
    /// MQTT state topic (Moonraker `[sensor] type: mqtt`, `state_topic:`). When
    /// set, inbound MQTT messages on this topic feed measurements.
    state_topic: ?[]const u8 = null,
    /// Parsed `state_response_template`; when set, payloads are rendered through
    /// it instead of the direct JSON-field mapping.
    state_response_template: ?sensor_template.Template = null,
    metadata: ?*sensor_config.Metadata = null,

    pub fn init(alloc: std.mem.Allocator, sensor_id: []const u8, cfg: SensorConfig) !Sensor {
        // store_size bounds each history ring; zero would silently drop every
        // sample (sampleHistory skips empty buffers) while measurements pile
        // up unbounded in the other maps. Config entry rejects negatives the
        // same way; direct callers get the same rule here. The ceiling stops
        // a typo'd huge value pre-allocating gigabytes per parameter ring.
        if (cfg.store_size == 0 or cfg.store_size > max_store_size) return error.InvalidConfig;
        const metadata = if (cfg.config) |parser| try sensor_config.Metadata.create(alloc, parser, cfg.section orelse return error.InvalidConfig) else null;
        errdefer if (metadata) |m| m.destroy(alloc);
        var tmpl: ?sensor_template.Template = if (cfg.state_response_template) |src| try .init(alloc, src) else null;
        errdefer if (tmpl) |*t| t.deinit();
        const id = try alloc.dupe(u8, sensor_id);
        errdefer alloc.free(id);
        const type_str = try alloc.dupe(u8, cfg.type);
        errdefer alloc.free(type_str);
        const name = try alloc.dupe(u8, cfg.name orelse sensor_id);
        errdefer alloc.free(name);
        const topic = if (cfg.state_topic) |t| try alloc.dupe(u8, t) else null;
        return .{
            .id = id,
            .type_str = type_str,
            .name = name,
            .last_measurements = std.StringHashMap(f64).init(alloc),
            .last_value = std.StringHashMap(f64).init(alloc),
            .history = std.StringHashMap(std.Deque(f64)).init(alloc),
            .store_size = cfg.store_size,
            .error_state = null,
            .state_topic = topic,
            .state_response_template = tmpl,
            .metadata = metadata,
        };
    }

    pub fn deinit(self: *Sensor, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.type_str);
        alloc.free(self.name);
        if (self.error_state) |e| alloc.free(e);
        if (self.state_topic) |t| alloc.free(t);
        if (self.state_response_template) |*t| t.deinit();
        if (self.metadata) |m| m.destroy(alloc);
        freeKeys(alloc, &self.last_measurements);
        freeKeys(alloc, &self.last_value);
        var it = self.history.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(alloc);
            alloc.free(entry.key_ptr.*);
        }
        self.history.deinit();
    }

    fn freeKeys(alloc: std.mem.Allocator, map: *std.StringHashMap(f64)) void {
        var it = map.keyIterator();
        while (it.next()) |key| alloc.free(key.*);
        map.deinit();
    }

    /// Record one value. Non-finite values are dropped (they have no JSON
    /// form), as are new names beyond `max_parameters`.
    pub fn setMeasurement(self: *Sensor, alloc: std.mem.Allocator, param: []const u8, value: f64) !void {
        if (!std.math.isFinite(value)) return;
        if (!self.history.contains(param) and self.history.count() >= max_parameters) return;
        if (!self.last_measurements.contains(param) and self.last_measurements.count() >= max_parameters) return;
        try self.last_measurements.ensureUnusedCapacity(1);
        const lm = self.last_measurements.getOrPutAssumeCapacity(param);
        if (!lm.found_existing) {
            lm.key_ptr.* = alloc.dupe(u8, param) catch |err| {
                _ = self.last_measurements.remove(param);
                return err;
            };
        }
        lm.value_ptr.* = value;
    }

    /// Append one sample of each cached value, independent of message rate.
    pub fn sampleHistory(self: *Sensor, alloc: std.mem.Allocator) !void {
        var values = self.last_measurements.iterator();
        while (values.next()) |entry| {
            const param = entry.key_ptr.*;
            if (!self.history.contains(param) and self.history.count() >= max_parameters) continue;
            try self.history.ensureUnusedCapacity(1);
            const gop = self.history.getOrPutAssumeCapacity(param);
            if (!gop.found_existing) {
                var ring = std.Deque(f64).initCapacity(alloc, self.store_size) catch |err| {
                    _ = self.history.remove(param);
                    return err;
                };
                gop.key_ptr.* = alloc.dupe(u8, param) catch |err| {
                    ring.deinit(alloc);
                    _ = self.history.remove(param);
                    return err;
                };
                gop.value_ptr.* = ring;
            }
            const ring = gop.value_ptr;
            if (ring.buffer.len == 0) continue;
            if (ring.len == ring.buffer.len) _ = ring.popFront();
            ring.pushBackAssumeCapacity(entry.value_ptr.*);
        }
    }

    fn replaceMeasurements(self: *Sensor, alloc: std.mem.Allocator, values: std.json.ObjectMap) !void {
        // Reuse existing keys when alloc is the map allocator: MQTT messages
        // repeat parameter names, so duping every key per message churned
        // allocations even when names were unchanged. A different allocator
        // must still get fresh keys. The new map is fully built before the
        // old one is touched, so any failure leaves previous values intact.
        const same_alloc = alloc.ptr == self.last_measurements.allocator.ptr and
            alloc.vtable == self.last_measurements.allocator.vtable;
        var fresh = std.StringHashMap(f64).init(alloc);
        errdefer {
            // Adopted keys still belong to `last_measurements`.
            var it = fresh.keyIterator();
            while (it.next()) |key| {
                const owned = self.last_measurements.getKey(key.*);
                if (owned == null or owned.?.ptr != key.ptr) alloc.free(key.*);
            }
            fresh.deinit();
        }
        try fresh.ensureTotalCapacity(@intCast(@min(values.count(), max_parameters)));
        // Sorted keys (DST): walking the source ObjectMap in hash order
        // makes which names survive the max_parameters cap below depend
        // on insertion/capacity history, not the seed. Sorting first
        // keeps the lexicographically-first names deterministically.
        var sorted_keys: std.ArrayList([]const u8) = .empty;
        defer sorted_keys.deinit(alloc);
        {
            var kit = values.iterator();
            while (kit.next()) |entry| try sorted_keys.append(alloc, entry.key_ptr.*);
        }
        sort_strings.sort(sorted_keys.items);
        for (sorted_keys.items) |key| {
            const lookup = values.get(key) orelse continue;
            const value: f64 = switch (lookup) {
                .float => |v| v,
                .integer => |v| @floatFromInt(v),
                else => continue,
            };
            if (!std.math.isFinite(value)) continue;
            if (fresh.count() >= max_parameters) break;
            if (same_alloc) {
                if (self.last_measurements.getKey(key)) |existing| {
                    fresh.putAssumeCapacity(existing, value);
                    continue;
                }
            }
            if (!self.history.contains(key) and self.history.count() >= max_parameters) continue;
            const dup_key = try alloc.dupe(u8, key);
            errdefer alloc.free(dup_key);
            fresh.putAssumeCapacity(dup_key, value);
        }
        // Success: free old keys not adopted into fresh, then swap.
        if (same_alloc) {
            var old = self.last_measurements.iterator();
            while (old.next()) |old_entry| {
                if (fresh.contains(old_entry.key_ptr.*)) continue;
                alloc.free(old_entry.key_ptr.*);
            }
            self.last_measurements.deinit();
        } else {
            freeKeys(alloc, &self.last_measurements);
        }
        self.last_measurements = fresh;
    }

    pub fn hasChanges(self: *const Sensor) bool {
        if (self.last_measurements.count() != self.last_value.count()) return true;
        var it = self.last_measurements.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const v = self.last_value.get(key) orelse return true;
            if (v != entry.value_ptr.*) return true;
        }
        return false;
    }

    pub fn snapshotValues(self: *Sensor, alloc: std.mem.Allocator) !void {
        var snapshot = std.StringHashMap(f64).init(alloc);
        errdefer freeKeys(alloc, &snapshot);
        var it = self.last_measurements.iterator();
        while (it.next()) |entry| {
            const key = try alloc.dupe(u8, entry.key_ptr.*);
            errdefer alloc.free(key);
            try snapshot.put(key, entry.value_ptr.*);
        }
        freeKeys(alloc, &self.last_value);
        self.last_value = snapshot;
    }

    fn getSensorInfoExtended(self: *const Sensor, alloc: std.mem.Allocator, extended: bool) !std.json.Value {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "id", .{ .string = self.id });
        try obj.put(alloc, "friendly_name", .{ .string = self.name });
        try obj.put(alloc, "type", .{ .string = self.type_str });
        var vals: std.json.ObjectMap = .empty;
        // Sorted params: hash iteration would leak insertion/capacity history
        // into serialized bytes (DST replay leak).
        {
            var params: std.ArrayList([]const u8) = .empty;
            defer params.deinit(alloc);
            var pit = self.last_measurements.keyIterator();
            while (pit.next()) |pk| try params.append(alloc, pk.*);
            sort_strings.sort(params.items);
            for (params.items) |pname| {
                try vals.put(alloc, pname, .{ .float = self.last_measurements.get(pname).? });
            }
        }
        try obj.put(alloc, "values", .{ .object = vals });
        if (extended) {
            try obj.put(alloc, "parameter_info", .{ .array = if (self.metadata) |m| m.parameters else .init(alloc) });
            var fields: std.json.Array = .init(alloc);
            if (self.metadata) |metadata| {
                // Group fields by parameter, each group at its first
                // occurrence. A seen-set makes the dedup O(n) instead of
                // rescanning all prior fields per field; the regroup scan
                // below keeps the original group order and member order.
                var seen_params: std.StringHashMap(void) = .init(alloc);
                defer seen_params.deinit();
                var groups: std.ArrayList([]const u8) = .empty;
                defer groups.deinit(alloc);
                for (metadata.fields.items) |field| {
                    const parameter = field.object.get("parameter").?.string;
                    if (seen_params.contains(parameter)) continue;
                    try seen_params.put(parameter, {});
                    try groups.append(alloc, parameter);
                }
                for (groups.items) |parameter| {
                    for (metadata.fields.items) |member| {
                        if (std.mem.eql(u8, parameter, member.object.get("parameter").?.string)) try fields.append(member);
                    }
                }
            }
            try obj.put(alloc, "history_fields", .{ .array = fields });
        }
        return .{ .object = obj };
    }

    pub fn getSensorMeasurements(self: *const Sensor, alloc: std.mem.Allocator) !std.json.Value {
        var obj: std.json.ObjectMap = .empty;
        // Sorted params for byte-for-byte replay (DST); see getSensorInfoExtended.
        var params: std.ArrayList([]const u8) = .empty;
        defer params.deinit(alloc);
        {
            var pit = self.history.keyIterator();
            while (pit.next()) |pk| try params.append(alloc, pk.*);
        }
        sort_strings.sort(params.items);
        for (params.items) |pname| {
            const ring = self.history.getPtr(pname).?;
            var arr: std.json.Array = try .initCapacity(alloc, ring.len);
            var values = ring.iterator();
            while (values.next()) |v| arr.appendAssumeCapacity(.{ .float = v });
            try obj.put(alloc, pname, .{ .array = arr });
        }
        return .{ .object = obj };
    }
};

// --- Context ---

pub const SensorCtx = struct {
    gpa: std.mem.Allocator,
    bus: ?*NotifyBus,
    io: ?std.Io,
    sensors: std.StringHashMap(Sensor),
    /// Optional history component for auxiliary-field value reporting (set by App).
    history_ctx: ?*@import("history.zig").HistoryCtx = null,
    sampler_stop: std.Io.Event = .unset,
    sampler_thread: ?std.Io.Future(void) = null,

    pub fn init(alloc: std.mem.Allocator, bus: ?*NotifyBus) SensorCtx {
        return .{
            .gpa = alloc,
            .bus = bus,
            .io = null,
            .sensors = std.StringHashMap(Sensor).init(alloc),
        };
    }

    pub fn deinit(self: *SensorCtx) void {
        self.stopSampler();
        var it = self.sensors.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(self.gpa);
            self.gpa.free(entry.key_ptr.*);
        }
        self.sensors.deinit();
    }

    pub fn setIo(self: *SensorCtx, io: std.Io) void {
        self.io = io;
    }

    /// Only the daemon starts a sampler. Tests tick sampleSensors directly.
    pub fn startSampler(self: *SensorCtx) !void {
        if (self.sampler_thread != null) return;
        const io = self.io orelse return error.IoNotSet;
        if (self.bus == null) return error.NotifyBusNotSet;
        // Sensors come only from the config, read before this call.
        if (self.sensors.count() == 0) return;
        self.sampler_stop.reset();
        self.sampler_thread = try io.concurrent(samplerThread, .{self});
    }

    pub fn stopSampler(self: *SensorCtx) void {
        const io = self.io orelse return;
        self.sampler_stop.set(io);
        // `cancel` joins; `deinit` frees the sensors map right after, so the
        // sampler must not still be inside `sampleSensors` when it returns.
        if (self.sampler_thread) |*worker| _ = worker.cancel(io);
        self.sampler_thread = null;
    }

    fn samplerThread(self: *SensorCtx) void {
        const io = self.io.?;
        while (!sleep.untilStopped(io, .fromSeconds(1), &self.sampler_stop)) {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            self.bus.?.core.run(io, sampleSensors, .{ self, arena.allocator() });
        }
    }

    /// One Moonraker sensor timer tick. Caller holds Core when notifications are wired.
    pub fn sampleSensors(self: *SensorCtx, a: std.mem.Allocator) void {
        var sensors = self.sensors.valueIterator();
        while (sensors.next()) |s| s.sampleHistory(self.gpa) catch |err|
            std.log.warn("sensor '{s}' sample dropped: {}", .{ s.id, err });
        self.emitSensorUpdate(a);
    }

    pub fn onMqttConnection(self: *SensorCtx, connected: bool) void {
        var sensors = self.sensors.valueIterator();
        while (sensors.next()) |s| {
            if (!std.ascii.eqlIgnoreCase(s.type_str, "mqtt")) continue;
            if (connected) {
                if (s.error_state) |err| self.gpa.free(err);
                s.error_state = null;
            } else {
                self.setSensorError(s, "MQTT Disconnected");
                Sensor.freeKeys(self.gpa, &s.last_measurements);
                s.last_measurements = std.StringHashMap(f64).init(self.gpa);
                if (self.history_ctx) |history| if (s.metadata) |metadata| if (metadata.fields.items.len > 0) {
                    history.recordSensorValues(metadata.fields.items[0].object.get("provider").?.string, null);
                };
            }
        }
    }

    pub fn findSensor(self: *SensorCtx, id: []const u8) ?*Sensor {
        return self.sensors.getPtr(id);
    }

    /// Add or replace a sensor. A malformed `state_response_template` fails
    /// here (`error.ParseError`) and adds nothing, like Moonraker skipping a
    /// sensor whose configuration raises.
    pub fn addSensor(self: *SensorCtx, sensor_id: []const u8, cfg: SensorConfig) !*Sensor {
        if (!self.sensors.contains(sensor_id) and self.sensors.count() >= max_sensors) return error.ServiceUnavailable;
        var s = try Sensor.init(self.gpa, sensor_id, cfg);
        errdefer s.deinit(self.gpa);
        // Replacing a sensor supersedes its prior history fields: drop the
        // replaced sensor's fields (same id) before registering the new
        // set, so re-registration cannot collide (DuplicateField) and
        // stale fields cannot accumulate. On registration failure the
        // errdefer drops the new fields; the prior sensor in the map stays
        // (publish happens below).
        const history = self.history_ctx;
        if (history) |h| if (self.sensors.getPtr(sensor_id)) |prior| if (prior.metadata) |pm| {
            for (pm.fields.items) |value| h.removeAuxFieldsForProvider(value.object.get("provider").?.string);
        };
        const kept_fields = if (history) |h| h.aux_fields.items.len else 0;
        errdefer if (history) |h| h.truncateAuxFields(kept_fields);
        if (history) |h| if (s.metadata) |metadata| {
            for (metadata.fields.items) |value| {
                const field = value.object;
                const units = field.get("units").?;
                const precision = field.get("precision").?;
                try h.registerAuxFieldOptions(
                    field.get("provider").?.string,
                    field.get("field").?.string,
                    field.get("parameter").?.string,
                    if (units == .string) units.string else null,
                    try @import("history.zig").AuxStrategy.parse(field.get("strategy").?.string),
                    .{
                        .description = field.get("description").?.string,
                        .init_tracker = field.get("init_tracker").?.bool,
                        .exclude_paused = field.get("exclude_paused").?.bool,
                        .report_total = field.get("report_total").?.bool,
                        .report_maximum = field.get("report_maximum").?.bool,
                        .precision = if (precision == .integer) precision.integer else null,
                        .sensor_config = true,
                    },
                );
            }
        };
        const key = try self.gpa.dupe(u8, sensor_id);
        errdefer self.gpa.free(key);
        if (try self.sensors.fetchPut(key, s)) |prior| {
            self.gpa.free(key); // Replacements retain the map's existing key.
            var old = prior.value;
            old.deinit(self.gpa);
        }
        return self.sensors.getPtr(s.id).?;
    }

    /// Feed an inbound MQTT message to every sensor subscribed to `topic`.
    ///
    /// With a `state_response_template`, the payload is rendered and each
    /// `set_result(name, value)` records a measurement. Without one, each
    /// numeric field of a JSON object payload becomes a measurement. Successful
    /// messages replace the previous readings; sampling and notifications wait
    /// for the timer tick.
    ///
    /// MUST be called under the Core lock; the MQTT
    /// reader path wraps it via `core.run`.
    pub fn ingestMqttMessage(self: *SensorCtx, topic: []const u8, payload: []const u8, a: std.mem.Allocator) void {
        var it = self.sensors.iterator();
        while (it.next()) |entry| {
            const s = entry.value_ptr;
            const st = s.state_topic orelse continue;
            if (!std.mem.eql(u8, st, topic)) continue;

            var values: std.json.ObjectMap = .empty;
            if (s.state_response_template) |*tmpl| {
                tmpl.render(a, payload, &values) catch {
                    self.setSensorError(s, "sensor: template render error");
                    continue;
                };
            } else {
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, payload, .{}) catch {
                    self.setSensorError(s, "sensor: invalid JSON payload");
                    continue;
                };
                if (parsed != .object) continue;
                values = parsed.object;
            }
            s.replaceMeasurements(self.gpa, values) catch {
                self.setSensorError(s, "sensor: out of memory");
                continue;
            };
            if (s.error_state) |e| {
                self.gpa.free(e);
                s.error_state = null;
            }
            if (self.history_ctx) |history| if (s.metadata) |metadata| if (metadata.fields.items.len > 0) {
                history.recordSensorValues(metadata.fields.items[0].object.get("provider").?.string, &s.last_measurements);
            };
            var measurements = s.last_measurements.iterator();
            while (measurements.next()) |m| {
                const v = m.value_ptr.*;
                // Report to history auxiliary fields (provider = sensor id).
                if (self.history_ctx) |h| {
                    h.recordAuxValue(s.id, m.key_ptr.*, v);
                }
            }
        }
    }

    fn setSensorError(self: *SensorCtx, s: *Sensor, msg: []const u8) void {
        const owned = self.gpa.dupe(u8, msg) catch |err| {
            // Keep the previous error visible rather than silently clearing
            // it on allocation failure.
            std.log.warn("sensor '{s}' error-state allocation failed: {s}", .{ s.id, @errorName(err) });
            return;
        };
        if (s.error_state) |e| self.gpa.free(e);
        s.error_state = owned;
    }

    pub fn emitSensorUpdate(self: *SensorCtx, a: std.mem.Allocator) void {
        // Build payload: { "<sensor_id>": { "<param>": value, ... }, ... }
        // Sorted ids/params: StringHashMap iteration is hash order, so an
        // unsorted walk makes notification bytes depend on insertion and
        // capacity history rather than the seed (DST replay leak).
        var payload: std.json.ObjectMap = .empty;
        var changed = false;
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(a);
        {
            var it = self.sensors.keyIterator();
            while (it.next()) |k| ids.append(a, k.*) catch |err| {
                std.log.warn("sensor_update id collection failed: {s}", .{@errorName(err)});
                return;
            };
        }
        sort_strings.sort(ids.items);
        for (ids.items) |id| {
            const s = self.sensors.getPtr(id) orelse continue;
            if (!s.hasChanges()) continue;
            var svals: std.json.ObjectMap = .empty;
            var params: std.ArrayList([]const u8) = .empty;
            defer params.deinit(a);
            var collect_failed = false;
            {
                var mit = s.last_measurements.keyIterator();
                while (mit.next()) |pk| params.append(a, pk.*) catch |err| {
                    std.log.warn("sensor '{s}' param collection failed: {s}", .{ id, @errorName(err) });
                    collect_failed = true;
                    break;
                };
            }
            if (collect_failed) continue;
            sort_strings.sort(params.items);
            var put_failed = false;
            for (params.items) |pname| {
                const v = s.last_measurements.get(pname) orelse continue;
                svals.put(a, pname, .{ .float = v }) catch |err| {
                    std.log.warn("sensor '{s}' param '{s}' assembly failed: {s}", .{ id, pname, @errorName(err) });
                    put_failed = true;
                    break;
                };
            }
            if (put_failed) continue;
            payload.put(a, id, .{ .object = svals }) catch |err| {
                std.log.warn("sensor_update payload assembly failed for '{s}': {s}", .{ id, @errorName(err) });
                continue;
            };
            // Snapshot into the STABLE ctx allocator, not `a`: `last_value`
            // outlives this call (the timer passes a temporary arena freed on
            // return). Keys must be gpa-owned to match
            // last_measurements + Sensor.deinit, else UAF / cross-allocator free.
            s.snapshotValues(self.gpa) catch |err| {
                std.log.warn("sensor '{s}' snapshot failed, update not emitted: {s}", .{ id, @errorName(err) });
                continue;
            };
            changed = true;
        }
        if (!changed) return;
        const bus = self.bus orelse return;
        const io = self.io orelse return;
        // Moonraker send_event(SENSOR_EVENT_NAME, changed_data) → params is the
        // single-element data tuple [changed_data]; emit requires a JSON array.
        var arr: std.json.Array = .init(a);
        arr.append(.{ .object = payload }) catch |err| {
            std.log.warn("sensor_update payload assembly failed: {s}", .{@errorName(err)});
            return;
        };
        bus.emitLocked(io, notify.names.sensor_update, .{ .array = arr }) catch |err|
            std.log.warn("sensor_update notification failed: {s}", .{@errorName(err)});
    }
};

// --- Handlers ---

/// GET /server/sensors/list → {"sensors": {<id>: {sensor_info}, ...}}
pub fn handleSensorList(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *SensorCtx = @ptrCast(@alignCast(ctx_ptr));
    const extended = (try webreq.optional(bool, params, "extended")) orelse false;
    var sensors_obj: std.json.ObjectMap = .empty;
    // Sorted ids: identical replay must serialize identically regardless of
    // registration order history (DST).
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    {
        var kit = ctx.sensors.keyIterator();
        while (kit.next()) |k| try ids.append(alloc, k.*);
    }
    sort_strings.sort(ids.items);
    for (ids.items) |id| {
        const info = try ctx.sensors.getPtr(id).?.getSensorInfoExtended(alloc, extended);
        try sensors_obj.put(alloc, id, info);
    }
    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "sensors", .{ .object = sensors_obj });
    return .{ .object = out };
}

/// GET /server/sensors/info → sensor info for a named sensor
pub fn handleSensorInfo(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *SensorCtx = @ptrCast(@alignCast(ctx_ptr));
    const sensor_name = try webreq.required([]const u8, params, "sensor");
    const extended = (try webreq.optional(bool, params, "extended")) orelse false;
    const s = ctx.findSensor(sensor_name) orelse return error.InvalidParams;
    return s.getSensorInfoExtended(alloc, extended);
}

/// GET /server/sensors/measurements → measurement history
pub fn handleSensorMeasurements(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *SensorCtx = @ptrCast(@alignCast(ctx_ptr));
    const sensor_name = (try webreq.optional([]const u8, params, "sensor")) orelse "";
    if (sensor_name.len > 0) {
        const s = ctx.findSensor(sensor_name) orelse return error.InvalidParams;
        // Moonraker wraps the result under the sensor name (sensor.py:331).
        const m = try s.getSensorMeasurements(alloc);
        var out: std.json.ObjectMap = .empty;
        try out.put(alloc, sensor_name, m);
        return .{ .object = out };
    }
    // All sensors. Sorted ids for byte-for-byte replay (DST).
    var out: std.json.ObjectMap = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    {
        var kit = ctx.sensors.keyIterator();
        while (kit.next()) |k| try ids.append(alloc, k.*);
    }
    sort_strings.sort(ids.items);
    for (ids.items) |id| {
        const m = try ctx.sensors.getPtr(id).?.getSensorMeasurements(alloc);
        try out.put(alloc, id, m);
    }
    return .{ .object = out };
}

// --- Registration ---

pub fn registerSensor(reg: *Registry, ctx: *SensorCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(
        .{ .path = "/server/sensors/list", .methods = &.{.GET} },
        c,
        handleSensorList,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/sensors/info", .methods = &.{.GET} },
        c,
        handleSensorInfo,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/sensors/measurements", .methods = &.{.GET} },
        c,
        handleSensorMeasurements,
    );
}

// --- Tests ---

const testing = std.testing;

const mkParams = jv.parseParams;

fn testCtx(alloc: std.mem.Allocator) SensorCtx {
    return SensorCtx.init(alloc, null);
}

test "SensorCtx: init/deinit no leak" {
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try testing.expectEqual(@as(usize, 0), ctx.sensors.count());
}

test "addSensor: stores sensor with friendly name, topic and store size" {
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    const s = try ctx.addSensor("temp_sensor", .{ .type = "mqtt", .name = "Chamber", .state_topic = "t", .store_size = 2 });
    try testing.expectEqual(@as(usize, 1), ctx.sensors.count());
    try testing.expectEqualStrings("temp_sensor", s.id);
    try testing.expectEqualStrings("mqtt", s.type_str);
    try testing.expectEqualStrings("Chamber", s.name);
    try testing.expectEqualStrings("t", s.state_topic.?);
    for (0..5) |i| {
        try s.setMeasurement(testing.allocator, "v", @floatFromInt(i));
        try s.sampleHistory(testing.allocator);
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const m = try s.getSensorMeasurements(arena.allocator());
    const arr = m.object.get("v").?.array.items;
    try testing.expectEqual(@as(usize, 2), arr.len);
    try testing.expectEqual(@as(f64, 3), arr[0].float);
    try testing.expectEqual(@as(f64, 4), arr[1].float);
}

test "Sensor.init/addSensor: zero store_size rejected, prior sensor unchanged" {
    try testing.expectError(error.InvalidConfig, Sensor.init(testing.allocator, "s", .{ .type = "t", .store_size = 0 }));
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("s1", .{ .type = "test", .store_size = 2 });
    try testing.expectError(error.InvalidConfig, ctx.addSensor("s1", .{ .type = "test", .store_size = 0 }));
    try testing.expectEqual(@as(usize, 2), ctx.findSensor("s1").?.store_size);
    try testing.expectError(error.InvalidConfig, ctx.addSensor("new", .{ .type = "test", .store_size = 0 }));
    try testing.expectEqual(@as(?*Sensor, null), ctx.findSensor("new"));
}

test "Sensor.init: store_size above ceiling rejected without allocating" {
    try testing.expectError(error.InvalidConfig, Sensor.init(testing.allocator, "s", .{ .type = "t", .store_size = max_store_size + 1 }));
    try testing.expectError(error.InvalidConfig, Sensor.init(testing.allocator, "s", .{ .type = "t", .store_size = std.math.maxInt(usize) }));
}

test "addSensor: a malformed template fails and adds nothing" {
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try testing.expectError(error.ParseError, ctx.addSensor("bad", .{ .type = "mqtt", .state_topic = "t", .state_response_template = "{% if x %}" }));
    try testing.expectEqual(@as(usize, 0), ctx.sensors.count());
}

test "Sensor.setMeasurement: stores value and history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Sensor.init(a, "s1", .{ .type = "test" });
    defer s.deinit(a);
    try s.setMeasurement(a, "temperature", 25.5);
    try s.sampleHistory(a);
    try testing.expectEqual(@as(f64, 25.5), s.last_measurements.get("temperature").?);
    try testing.expectEqual(@as(usize, 1), s.history.get("temperature").?.len);
}

test "Sensor.setMeasurement: drops non-finite values and names past the cap" {
    var s = try Sensor.init(testing.allocator, "s1", .{ .type = "test", .store_size = 4 });
    defer s.deinit(testing.allocator);
    try s.setMeasurement(testing.allocator, "inf", std.math.inf(f64));
    try s.sampleHistory(testing.allocator);
    try s.setMeasurement(testing.allocator, "nan", std.math.nan(f64));
    try s.sampleHistory(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.last_measurements.count());

    var name_buf: [16]u8 = undefined;
    for (0..max_parameters + 10) |i| {
        try s.setMeasurement(testing.allocator, try std.mem.print(&name_buf, "p{d}", .{i}), 1);
        try s.sampleHistory(testing.allocator);
    }
    try testing.expectEqual(max_parameters, s.history.count());
    try testing.expectEqual(max_parameters, s.last_measurements.count());
    // Known names still update.
    try s.setMeasurement(testing.allocator, "p0", 2);
    try s.sampleHistory(testing.allocator);
    try testing.expectEqual(@as(f64, 2), s.last_measurements.get("p0").?);
}

test "fuzz setMeasurement: arbitrary names, values and store sizes stay bounded" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const store_size = smith.valueRangeAtMostWithHash(u8, 1, 8, 0);
            var s = try Sensor.init(testing.allocator, "s", .{ .type = "t", .store_size = store_size });
            defer s.deinit(testing.allocator);
            const n = smith.valueRangeAtMostWithHash(u8, 0, 200, 1);
            for (0..n) |i| {
                var name: [2]u8 = undefined;
                smith.bytesWithHash(&name, @intCast(2 + i));
                var bits: [8]u8 = undefined;
                smith.bytesWithHash(&bits, 3);
                try s.setMeasurement(testing.allocator, &name, @bitCast(bits));
                try s.sampleHistory(testing.allocator);
            }
            try testing.expect(s.history.count() <= max_parameters);
            var it = s.history.valueIterator();
            while (it.next()) |ring| {
                try testing.expect(ring.len <= store_size);
                var values = ring.iterator();
                while (values.next()) |v| try testing.expect(std.math.isFinite(v));
            }
        }
    }.run, .{});
}

test "Sensor.hasChanges: detects new measurements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Sensor.init(a, "s1", .{ .type = "test" });
    defer s.deinit(a);
    try s.setMeasurement(a, "temp", 20.0);
    try s.sampleHistory(a);
    try testing.expect(s.hasChanges()); // not yet snapshotted
    try s.snapshotValues(a);
    try testing.expect(!s.hasChanges()); // snapshotted, no new measurements
    try s.setMeasurement(a, "temp", 21.0);
    try s.sampleHistory(a);
    try testing.expect(s.hasChanges()); // value changed
}

test "Sensor info: correct shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Sensor.init(a, "sensor_a", .{ .type = "temperature_sensor" });
    defer s.deinit(a);
    try s.setMeasurement(a, "temperature", 22.3);
    try s.sampleHistory(a);
    try s.setMeasurement(a, "humidity", 55.0);
    try s.sampleHistory(a);

    const info = try s.getSensorInfoExtended(a, false);
    try testing.expectEqualStrings("sensor_a", info.object.get("id").?.string);
    try testing.expectEqualStrings("sensor_a", info.object.get("friendly_name").?.string);
    try testing.expectEqualStrings("temperature_sensor", info.object.get("type").?.string);
    const vals = info.object.get("values").?.object;
    try testing.expectEqual(@as(f64, 22.3), vals.get("temperature").?.float);
    try testing.expectEqual(@as(f64, 55.0), vals.get("humidity").?.float);
    try testing.expectEqual(@as(usize, 4), info.object.count());
}

test "Sensor.getSensorMeasurements: returns history array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try Sensor.init(a, "s1", .{ .type = "test" });
    defer s.deinit(a);
    try s.setMeasurement(a, "temp", 10.0);
    try s.sampleHistory(a);
    try s.setMeasurement(a, "temp", 11.0);
    try s.sampleHistory(a);
    try s.setMeasurement(a, "temp", 12.0);
    try s.sampleHistory(a);

    const m = try s.getSensorMeasurements(a);
    const arr = m.object.get("temp").?.array;
    try testing.expectEqual(@as(usize, 3), arr.items.len);
    try testing.expectEqual(@as(f64, 10.0), arr.items[0].float);
    try testing.expectEqual(@as(f64, 11.0), arr.items[1].float);
    try testing.expectEqual(@as(f64, 12.0), arr.items[2].float);
}

test "handleSensorList: returns empty sensors object when empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = testCtx(arena.allocator());
    defer ctx.deinit();
    const result = try handleSensorList(@ptrCast(&ctx), .null, arena.allocator());
    const sensors = result.object.get("sensors").?.object;
    try testing.expectEqual(@as(usize, 0), sensors.count());
}

test "handleSensorList: returns sensor info when sensors present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const s = try ctx.addSensor("s1", .{ .type = "temp" });
    try s.setMeasurement(a, "temp", 25.0);
    try s.sampleHistory(a);
    const result = try handleSensorList(@ptrCast(&ctx), .null, a);
    const sensors = result.object.get("sensors").?.object;
    try testing.expectEqual(@as(usize, 1), sensors.count());
    try testing.expect(sensors.get("s1") != null);
}

test "handleSensorInfo: missing or non-string sensor param → InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try testing.expectError(error.InvalidParams, handleSensorInfo(@ptrCast(&ctx), .null, a));
    try testing.expectError(error.InvalidParams, handleSensorInfo(@ptrCast(&ctx), try mkParams(a, "{\"sensor\":5}"), a));
}

test "handleSensorInfo: unknown sensor → InvalidParams (Moonraker 400)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const params = try mkParams(a, "{\"sensor\":\"ghost\"}");
    try testing.expectError(error.InvalidParams, handleSensorInfo(@ptrCast(&ctx), params, a));
}

test "handleSensorInfo: returns sensor info for existing sensor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const s = try ctx.addSensor("s1", .{ .type = "temp" });
    try s.setMeasurement(a, "temperature", 30.0);
    try s.sampleHistory(a);
    const params = try mkParams(a, "{\"sensor\":\"s1\"}");
    const info = try handleSensorInfo(@ptrCast(&ctx), params, a);
    try testing.expectEqualStrings("s1", info.object.get("id").?.string);
}

test "handleSensorMeasurements: no param → empty object when no sensors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const result = try handleSensorMeasurements(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(usize, 0), result.object.count());
}

test "handleSensorMeasurements: unknown sensor → InvalidParams (Moonraker 400)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const params = try mkParams(a, "{\"sensor\":\"ghost\"}");
    try testing.expectError(error.InvalidParams, handleSensorMeasurements(@ptrCast(&ctx), params, a));
}

test "handleSensorMeasurements: returns measurement history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const s = try ctx.addSensor("s1", .{ .type = "test" });
    try s.setMeasurement(a, "temp", 10.0);
    try s.sampleHistory(a);
    try s.setMeasurement(a, "temp", 20.0);
    try s.sampleHistory(a);
    const params = try mkParams(a, "{\"sensor\":\"s1\"}");
    const result = try handleSensorMeasurements(@ptrCast(&ctx), params, a);
    // Moonraker wraps the result under the sensor name (sensor.py:331).
    const meas = result.object.get("s1").?.object;
    const arr = meas.get("temp").?.array;
    try testing.expectEqual(@as(usize, 2), arr.items.len);
}

test "emitSensorUpdate: snapshots without notification I/O" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const s = try ctx.addSensor("s1", .{ .type = "test" });
    try s.setMeasurement(a, "temp", 25.0);
    try s.sampleHistory(a);
    ctx.emitSensorUpdate(a);
    try testing.expect(!s.hasChanges());
}

test "emitSensorUpdate: assembly failure leaves changes pending for retry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Sweep the allocation points in payload assembly (id list, param list,
    // svals/payload puts): a failure at any of them must leave the change
    // unsnapshotted so a later tick retries instead of dropping it.
    var pending_retries: usize = 0;
    for (0..12) |index| {
        var ctx = testCtx(a);
        defer ctx.deinit();
        const s = try ctx.addSensor("s1", .{ .type = "test" });
        try s.setMeasurement(a, "temp", 25.0);
        try s.sampleHistory(a);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        ctx.emitSensorUpdate(failing.allocator());
        if (!s.hasChanges()) continue; // this index hit no assembly allocation
        pending_retries += 1;
        ctx.emitSensorUpdate(a);
        try testing.expect(!s.hasChanges());
    }
    try testing.expect(pending_retries >= 3);
}

test "ingestMqttMessage: notify_sensor_update params is [{id: {param: value}}], only on change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Recorder = struct {
        frames: std.ArrayList([]const u8) = .empty,
        arena: std.mem.Allocator,
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.append(self.arena, try self.arena.dupe(u8, bytes));
        }
    };
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var rec: Recorder = .{ .arena = a };
    conns.attachWriter(io, try conns.add(io, false), &rec, Recorder.write);

    var ctx = SensorCtx.init(testing.allocator, &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    _ = try ctx.addSensor("c", .{ .type = "mqtt", .state_topic = "t" });
    ctx.ingestMqttMessage("t", "{\"temp\":1.5,\"label\":\"x\"}", a);
    ctx.ingestMqttMessage("t", "{\"temp\":1.5}", a);
    try testing.expectEqual(@as(usize, 0), rec.frames.items.len);
    ctx.sampleSensors(a);
    ctx.sampleSensors(a);

    try testing.expectEqual(@as(usize, 1), rec.frames.items.len);
    const frame = try std.json.parseFromSliceLeaky(std.json.Value, a, rec.frames.items[0], .{});
    try testing.expectEqualStrings(notify.names.sensor_update, frame.object.get("method").?.string);
    const params = frame.object.get("params").?.array;
    try testing.expectEqual(@as(usize, 1), params.items.len);
    const values = params.items[0].object.get("c").?.object;
    try testing.expectEqual(@as(usize, 1), values.count());
    try testing.expectEqual(@as(f64, 1.5), values.get("temp").?.float);
}

test "registerSensor: wires routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var ctx = testCtx(alloc);
    defer ctx.deinit();
    try registerSensor(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/sensors/list") != null);
    try testing.expect(reg.lookup(.GET, "/server/sensors/info") != null);
    try testing.expect(reg.lookup(.GET, "/server/sensors/measurements") != null);
}

// --- Fuzz tests ---

test "fuzz handleSensorList: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = SensorCtx.init(a, null);
            defer ctx.deinit();
            const s = try ctx.addSensor("s1", .{ .type = "test" });
            try s.setMeasurement(a, "t", 1.0);
            try s.sampleHistory(a);
            var buf: [4]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{ "null", "{}", "{\"extended\":true}" };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            const result = try handleSensorList(@ptrCast(&ctx), p.value, a);
            try testing.expectEqual(@as(usize, 1), result.object.get("sensors").?.object.count());
        }
    }.run, .{});
}

test "fuzz handleSensorInfo: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = SensorCtx.init(a, null);
            defer ctx.deinit();
            _ = try ctx.addSensor("s1", .{ .type = "test" });

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",                   "{}",                "{\"sensor\":\"s1\"}",
                "{\"sensor\":\"ghost\"}", "{\"sensor\":\"\"}", "{\"sensor\":[1]}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleSensorInfo(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleSensorMeasurements: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = SensorCtx.init(a, null);
            defer ctx.deinit();
            _ = try ctx.addSensor("s1", .{ .type = "test" });

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",                   "{}",                "{\"sensor\":\"s1\"}",
                "{\"sensor\":\"ghost\"}", "{\"sensor\":\"\"}", "{\"sensor\":7}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleSensorMeasurements(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

// --- MQTT sensor source ---

test "ingestMqttMessage: JSON numeric fields become measurements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("chamber", .{ .type = "mqtt", .state_topic = "printer/chamber/state" });

    ctx.ingestMqttMessage("printer/chamber/state", "{\"temperature\":42.5,\"humidity\":60,\"far\":1e999}", a);

    const s = ctx.findSensor("chamber").?;
    try std.testing.expectEqual(@as(f64, 42.5), s.last_measurements.get("temperature").?);
    try std.testing.expectEqual(@as(f64, 60.0), s.last_measurements.get("humidity").?);
    // A non-finite value has no JSON form and is dropped.
    try std.testing.expect(s.last_measurements.get("far") == null);
    try std.testing.expect(s.error_state == null);
    ctx.sampleSensors(a);
    try std.testing.expectEqual(@as(usize, 1), s.history.get("temperature").?.len);
}

test "replaceMeasurements reuses key allocations across repeated MQTT messages" {
    const alloc = std.testing.allocator;
    var ctx = testCtx(alloc);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "env" });
    const sensor = ctx.findSensor("env").?;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    ctx.ingestMqttMessage("env", "{\"temperature\":20,\"humidity\":50}", a);
    const temp_key = sensor.last_measurements.getKey("temperature").?;
    const hum_key = sensor.last_measurements.getKey("humidity").?;
    ctx.ingestMqttMessage("env", "{\"temperature\":21,\"humidity\":51}", a);
    try testing.expectEqual(temp_key.ptr, sensor.last_measurements.getKey("temperature").?.ptr);
    try testing.expectEqual(hum_key.ptr, sensor.last_measurements.getKey("humidity").?.ptr);
    try testing.expectEqual(@as(f64, 21), sensor.last_measurements.get("temperature").?);
}

test "replaceMeasurements failure preserves previous measurements" {
    const alloc = std.testing.allocator;
    var ctx = testCtx(alloc);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "env" });
    const sensor = ctx.findSensor("env").?;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    ctx.ingestMqttMessage("env", "{\"temperature\":20}", arena.allocator());
    try testing.expectEqual(@as(f64, 20), sensor.last_measurements.get("temperature").?);
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var values: std.json.ObjectMap = .empty;
    defer values.deinit(alloc);
    try values.put(alloc, "humidity", .{ .integer = 50 });
    // Cross-allocator path: `failing` wraps `alloc` but does not share its
    // vtable, so this exercises the fresh-keys branch and its rollback.
    try testing.expectError(error.OutOfMemory, sensor.replaceMeasurements(failing.allocator(), values));
    try testing.expectEqual(@as(f64, 20), sensor.last_measurements.get("temperature").?);
}

test "replaceMeasurements: a failure after adopting a key leaves that key owned once" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var ctx = testCtx(failing.allocator());
    defer ctx.deinit();
    const sensor = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "env" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    ctx.ingestMqttMessage("env", "{\"humidity\":50}", arena.allocator());
    const values = (try mkParams(arena.allocator(), "{\"humidity\":51,\"temperature\":20}")).object;
    for (0..16) |allowed| {
        failing.fail_index = failing.alloc_index + allowed;
        defer failing.fail_index = std.math.maxInt(usize);
        sensor.replaceMeasurements(failing.allocator(), values) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(usize, 1), sensor.last_measurements.count());
            try testing.expectEqual(@as(f64, 50), sensor.last_measurements.get("humidity").?);
            continue;
        };
        try testing.expect(allowed > 0);
        break;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(f64, 51), sensor.last_measurements.get("humidity").?);
    try testing.expectEqual(@as(f64, 20), sensor.last_measurements.get("temperature").?);
}

test "replaceMeasurements: cap keeps lexicographically-first names (DST)" {
    const alloc = std.testing.allocator;
    var ctx = testCtx(alloc);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "env" });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var payload: std.Io.Writer.Allocating = .init(a);
    defer payload.deinit();
    try payload.writer.writeAll("{");
    var i: usize = max_parameters + 1;
    while (i > 0) {
        i -= 1;
        if (i != max_parameters) try payload.writer.writeAll(",");
        try payload.writer.print("\"p{d:0>3}\":{d}", .{ i, i });
    }
    try payload.writer.writeAll("}");
    ctx.ingestMqttMessage("env", payload.written(), a);
    const sensor = ctx.findSensor("env").?;
    try testing.expectEqual(@as(usize, max_parameters), sensor.last_measurements.count());
    try testing.expectEqual(@as(f64, 0), sensor.last_measurements.get("p000").?);
    try testing.expectEqual(@as(f64, 63), sensor.last_measurements.get("p063").?);
    try testing.expect(sensor.last_measurements.get("p064") == null);
}

test "MQTT readings replace the previous message and wait for the sampling tick" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "env" });
    ctx.ingestMqttMessage("env", "{\"temperature\":20,\"humidity\":50}", arena.allocator());
    ctx.ingestMqttMessage("env", "{\"temperature\":21}", arena.allocator());
    const sensor = ctx.findSensor("env").?;
    try testing.expect(sensor.last_measurements.get("humidity") == null);
    try testing.expectEqual(@as(usize, 0), sensor.history.count());
    ctx.sampleSensors(arena.allocator());
    ctx.sampleSensors(arena.allocator());
    try testing.expectEqual(@as(usize, 2), sensor.history.get("temperature").?.len);
    try testing.expect(sensor.history.get("humidity") == null);
    ctx.onMqttConnection(false);
    try testing.expectEqualStrings("MQTT Disconnected", sensor.error_state.?);
    try testing.expectEqual(@as(usize, 0), sensor.last_measurements.count());
    ctx.sampleSensors(arena.allocator());
    try testing.expectEqual(@as(usize, 2), sensor.history.get("temperature").?.len);
    ctx.onMqttConnection(true);
    try testing.expect(sensor.error_state == null);
}

test "sensor sampler is opt-in and teardown joins the owned worker" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = SensorCtx.init(alloc, &bus);
    defer ctx.deinit();
    try testing.expectError(error.IoNotSet, ctx.startSampler());
    ctx.setIo(io);
    // Without sensors there is nothing to wake up for.
    try ctx.startSampler();
    try testing.expect(ctx.sampler_thread == null);
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "t" });
    try ctx.startSampler();
    try testing.expect(ctx.sampler_thread != null);
    ctx.stopSampler();
    try testing.expect(ctx.sampler_thread == null);
    try testing.expect(ctx.sampler_stop.isSet());
}

test "fuzz sensor samples and disconnects preserve bounded history" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var ctx = SensorCtx.init(testing.allocator, null);
            defer ctx.deinit();
            _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "t", .store_size = 3 });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var bytes: [16]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (bytes) |byte| {
                const payload = try arena.allocator().print("{{\"value\":{d}}}", .{byte});
                ctx.ingestMqttMessage("t", payload, arena.allocator());
                if (byte & 1 == 0) ctx.sampleSensors(arena.allocator());
                if (byte & 2 == 0) ctx.onMqttConnection(false);
                if (byte & 4 == 0) ctx.onMqttConnection(true);
                const sensor = ctx.findSensor("env").?;
                if (sensor.history.get("value")) |ring| try testing.expect(ring.len <= 3);
                try testing.expect(ctx.sampler_thread == null);
            }
        }
    }.run, .{});
}

test "ingestMqttMessage: state_response_template renders measurements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{
        .type = "mqtt",
        .state_topic = "tele/env",
        .state_response_template =
        \\{% set d = payload|fromjson %}
        \\{% set _ = set_result("temperature", d.DHT.Temperature|float) %}
        \\{% set _ = set_result("humidity", d.DHT.Humidity|int) %}
        ,
    });

    ctx.ingestMqttMessage("tele/env", "{\"DHT\":{\"Temperature\":23.4,\"Humidity\":51}}", a);

    const s = ctx.findSensor("env").?;
    try std.testing.expectEqual(@as(f64, 23.4), s.last_measurements.get("temperature").?);
    try std.testing.expectEqual(@as(f64, 51.0), s.last_measurements.get("humidity").?);
    try std.testing.expect(s.error_state == null);
}

test "ingestMqttMessage: template render error sets error_state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "t", .state_response_template = "{% set d = payload|fromjson %}{% set _ = set_result(\"x\", d.missing.deep) %}" });

    ctx.ingestMqttMessage("t", "{}", a); // d.missing → null, .deep on null → EvalError
    const s = ctx.findSensor("env").?;
    try std.testing.expectEqualStrings("sensor: template render error", s.error_state.?);
    try std.testing.expectEqual(@as(usize, 0), s.last_measurements.count());
}

test "ingestMqttMessage: non-matching topic is ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("chamber", .{ .type = "mqtt", .state_topic = "printer/chamber/state" });

    ctx.ingestMqttMessage("some/other/topic", "{\"temperature\":99}", arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), ctx.findSensor("chamber").?.last_measurements.count());
}

test "ingestMqttMessage: invalid JSON sets error_state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("c", .{ .type = "mqtt", .state_topic = "t" });

    ctx.ingestMqttMessage("t", "not json{", arena.allocator());
    try std.testing.expectEqualStrings("sensor: invalid JSON payload", ctx.findSensor("c").?.error_state.?);
    try std.testing.expectEqual(@as(usize, 0), ctx.findSensor("c").?.last_measurements.count());
}

test "setSensorError: allocation failure keeps previous error visible" {
    var ctx = testCtx(std.testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("c", .{ .type = "mqtt", .state_topic = "t" });
    const s = ctx.findSensor("c").?;
    ctx.setSensorError(s, "sensor: invalid JSON payload");
    try std.testing.expectEqualStrings("sensor: invalid JSON payload", s.error_state.?);
    const stable = ctx.gpa;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ctx.gpa = failing.allocator();
    ctx.setSensorError(s, "sensor: template render error");
    try std.testing.expectEqualStrings("sensor: invalid JSON payload", s.error_state.?);
    ctx.gpa = stable;
    ctx.setSensorError(s, "sensor: template render error");
    try std.testing.expectEqualStrings("sensor: template render error", s.error_state.?);
}

test "fuzz ingestMqttMessage: arbitrary payloads never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var ctx = testCtx(std.testing.allocator);
            defer ctx.deinit();
            _ = try ctx.addSensor("c", .{ .type = "mqtt", .state_topic = "t" });
            var buf: [48]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            ctx.ingestMqttMessage("t", &buf, arena.allocator());
        }
    }.run, .{});
}

test "ingestMqttMessage: last_value snapshot is gpa-stable across per-message arenas" {
    // Regression for the snapshotValues cross-allocator/UAF: each message uses
    // its own arena that is freed on return; last_value keys must be gpa-owned.
    // Each tick snapshots keys into the stable allocator.
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = @import("../server/core.zig").Core{};
    var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = SensorCtx.init(alloc, &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    _ = try ctx.addSensor("c", .{ .type = "mqtt", .state_topic = "t" });

    {
        var a1 = std.heap.ArenaAllocator.init(alloc);
        defer a1.deinit();
        ctx.ingestMqttMessage("t", "{\"temp\":1.0}", a1.allocator());
        ctx.sampleSensors(a1.allocator());
    }
    {
        var a2 = std.heap.ArenaAllocator.init(alloc);
        defer a2.deinit();
        ctx.ingestMqttMessage("t", "{\"temp\":2.0}", a2.allocator());
        ctx.sampleSensors(a2.allocator());
    }
    try testing.expectEqual(@as(f64, 2.0), ctx.findSensor("c").?.last_measurements.get("temp").?);
}

test "sensors free partial fields and replaced records on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var core = @import("../server/core.zig").Core.init();
            var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
            defer conns.deinit(std.testing.io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = SensorCtx.init(alloc, &bus);
            defer ctx.deinit();
            const first = try ctx.addSensor("test", .{ .type = "mqtt", .name = "T", .state_topic = "t", .state_response_template = "{ set_result(\"a\", 1) }" });
            try first.setMeasurement(alloc, "temperature", 20);
            try first.sampleHistory(alloc);
            try first.snapshotValues(alloc);
            try first.setMeasurement(alloc, "temperature", 21);
            try first.sampleHistory(alloc);
            const second = try ctx.addSensor(first.id, .{ .type = first.type_str });
            try std.testing.expectEqualStrings("test", second.id);
        }
    }.check, .{});
}

test "sensor metadata registration rolls back all history fields on allocation failure" {
    var cfg = confighelper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[sensor env]\nparameter_temp:\n  units = C\nhistory_field_max:\n  parameter = temp\n  strategy = maximum\nhistory_field_values:\n  parameter = temp\n  strategy = collect\n");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, parser: *const confighelper.ConfigParser) !void {
            var history = @import("history.zig").HistoryCtx{
                .clock_io = testing.io,
                .store = undefined,
                .bus = undefined,
                .io = null,
                .current_job_id = null,
                .job_user = "",
                .gpa = alloc,
            };
            defer history.deinit();
            var ctx = SensorCtx.init(alloc, null);
            defer ctx.deinit();
            ctx.history_ctx = &history;
            const sensor = ctx.addSensor("env", .{ .type = "mqtt", .config = parser, .section = "sensor env" }) catch |err| {
                try testing.expectEqual(@as(usize, 0), history.aux_fields.items.len);
                try testing.expectEqual(@as(usize, 0), ctx.sensors.count());
                return err;
            };
            try testing.expectEqual(@as(usize, 2), history.aux_fields.items.len);
            try testing.expectEqual(@as(usize, 2), sensor.metadata.?.fields.items.len);
        }
    }.run, .{&cfg});
}

test "sensor replacement removes the prior sensor's history fields" {
    var cfg = confighelper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[sensor env]\nparameter_temp:\n  units = C\nhistory_field_max:\n  parameter = temp\n  strategy = maximum\nhistory_field_values:\n  parameter = temp\n  strategy = collect\n");
    var cfg2 = confighelper.ConfigParser.init(testing.allocator);
    defer cfg2.deinit();
    try cfg2.parseString("[sensor env]\nparameter_temp:\n  units = C\nhistory_field_max:\n  parameter = temp\n  strategy = maximum\n");
    var history = @import("history.zig").HistoryCtx{
        .clock_io = testing.io,
        .store = undefined,
        .bus = undefined,
        .io = null,
        .current_job_id = null,
        .job_user = "",
        .gpa = testing.allocator,
    };
    defer history.deinit();
    var ctx = SensorCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.history_ctx = &history;
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .config = &cfg, .section = "sensor env" });
    try testing.expectEqual(@as(usize, 2), history.aux_fields.items.len);
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .config = &cfg, .section = "sensor env" });
    try testing.expectEqual(@as(usize, 2), history.aux_fields.items.len);
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .config = &cfg2, .section = "sensor env" });
    try testing.expectEqual(@as(usize, 1), history.aux_fields.items.len);
    try testing.expectEqualStrings("max", history.aux_fields.items[0].name);
    try testing.expectEqual(@as(usize, 1), ctx.sensors.count());
}

test "a failed sensor replacement leaves none of its new history fields" {
    var cfg = confighelper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[sensor env]\nparameter_temp:\n  units = C\nhistory_field_max:\n  parameter = temp\n  strategy = maximum\nhistory_field_values:\n  parameter = temp\n  strategy = collect\n");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, parser: *const confighelper.ConfigParser) !void {
            var history = @import("history.zig").HistoryCtx{
                .clock_io = testing.io,
                .store = undefined,
                .bus = undefined,
                .io = null,
                .current_job_id = null,
                .job_user = "",
                .gpa = alloc,
            };
            defer history.deinit();
            var ctx = SensorCtx.init(alloc, null);
            defer ctx.deinit();
            ctx.history_ctx = &history;
            _ = try ctx.addSensor("env", .{ .type = "mqtt", .config = parser, .section = "sensor env" });
            _ = ctx.addSensor("env", .{ .type = "mqtt", .config = parser, .section = "sensor env" }) catch |err| {
                // Both prior fields before the swap started, or none.
                try testing.expect(history.aux_fields.items.len != 1);
                try testing.expectEqual(@as(usize, 1), ctx.sensors.count());
                return err;
            };
        }
    }.run, .{&cfg});
}

test "extended sensor metadata preserves option order and groups history fields by parameter" {
    var cfg = confighelper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[sensor env]\nparameter_z:\n  units = z\nparameter_a:\n  units = a\nhistory_field_first:\n  parameter = z\nhistory_field_second:\n  parameter = a\nhistory_field_third:\n  parameter = z\n");
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    _ = try ctx.addSensor("env", .{ .type = "mqtt", .config = &cfg, .section = "sensor env" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const params = try mkParams(a, "{\"sensor\":\"env\",\"extended\":true}");
    const response = try handleSensorInfo(&ctx, params, a);
    const parameters = response.object.get("parameter_info").?.array.items;
    try testing.expectEqualStrings("z", parameters[0].object.get("name").?.string);
    try testing.expectEqualStrings("a", parameters[1].object.get("name").?.string);
    const fields = response.object.get("history_fields").?.array.items;
    const expected = [_][]const u8{ "first", "third", "second" };
    for (expected, fields) |name, field| try testing.expectEqualStrings(name, field.object.get("field").?.string);
}

test "addSensor caps the registry at max_sensors, replacements still work" {
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    var id_buf: [32]u8 = undefined;
    for (0..max_sensors) |i| {
        const id = try std.fmt.bufPrint(&id_buf, "sensor{d}", .{i});
        _ = try ctx.addSensor(id, .{ .type = "mqtt" });
    }
    try testing.expectEqual(max_sensors, ctx.sensors.count());
    const extra = try std.fmt.bufPrint(&id_buf, "sensor{d}", .{max_sensors});
    try testing.expectError(error.ServiceUnavailable, ctx.addSensor(extra, .{ .type = "mqtt" }));
    _ = try ctx.addSensor("sensor0", .{ .type = "mqtt" });
    try testing.expectEqual(max_sensors, ctx.sensors.count());
}
