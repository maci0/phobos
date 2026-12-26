//! server.history.* component (mirrors `history.py`):
//!   GET    /server/history/list         → server.history.list
//!   GET    /server/history/totals       → server.history.totals
//!   POST   /server/history/reset_totals → server.history.reset_totals
//!   GET    /server/history/job          → server.history.get_job
//!   DELETE /server/history/job          → server.history.delete_job
//!
//! Persists jobs in DataStore `history` (6-char uppercase hex key) and totals
//! in `history_totals`/`totals`. `job_state.zig` drives `onJobStateChanged`,
//! emitting `notify_history_changed` on job add/finish.
//! Job shape (`PrinterJob`/`_prep_requested_job`): `job_id`, `filename`,
//! `status`, `start_time`, `end_time`, `print_duration`, `total_duration`,
//! `filament_used`, `metadata`, `auxiliary_data`, `user`, `exists`.

const std = @import("std");
const util_alloc = @import("../util/alloc.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const jv = @import("../json/value.zig");
const raw_scan = @import("../json/raw_scan.zig");
const registry = @import("../server/registry.zig");
const ds = @import("../store/datastore.zig");
const notify = @import("../server/notify.zig");
const clock = @import("../util/clock.zig");
const rounding = @import("../util/rounding.zig");
const unicode_case = @import("../util/unicode_case.zig");
const sqlite_store = @import("../store/sqlite_store.zig");
const json = std.json;

const Registry = registry.Registry;
const DataStore = ds.DataStore;
const NotifyBus = notify.NotifyBus;

// --- Base totals (mirrors history.py BASE_TOTALS) ---

pub const base_totals_keys = [_][]const u8{
    "total_jobs",
    "total_time",
    "total_print_time",
    "total_filament_used",
    "longest_job",
    "longest_print",
};

// --- Context ---

/// Reporting strategy for an auxiliary history field (Moonraker HistoryFieldData).
pub const AuxStrategy = enum {
    basic, // last value seen this job
    accumulate, // running sum of recorded values
    maximum,
    minimum,
    average, // mean of recorded values
    delta, // last - first
    collect,

    pub fn parse(s: []const u8) error{InvalidAuxStrategy}!AuxStrategy {
        return std.meta.stringToEnum(AuxStrategy, s) orelse return error.InvalidAuxStrategy;
    }
};

pub const AuxOptions = struct {
    description: ?[]const u8 = null,
    init_tracker: bool = false,
    exclude_paused: bool = false,
    report_total: bool = true,
    report_maximum: bool = false,
    precision: ?i64 = null,
    sensor_config: bool = false,
    /// The values are ids: integers, and a job starts with the latest one.
    ids: bool = false,
};
const max_collected_values = 100;
/// Hard cap on registered aux fields. Config can name many `[sensor]` /
/// `[history_field]` sections; without a bound a typo'd config claims
/// unbounded gpa memory (each `.collect` field also allocates a ring).
pub const max_aux_fields: usize = 512;

fn auxRounded(value: f64, precision: ?i64) f64 {
    const digits = precision orelse return value;
    return rounding.roundHalfEven(value, digits);
}

/// One sensor-provided auxiliary field tracked across a print job and totalled
/// across jobs (Moonraker `[history_field]` / sensor history_field config).
pub const AuxField = struct {
    provider: []const u8, // sensor name owning the value
    name: []const u8, // field name reported in job auxiliary_data
    field: []const u8, // parameter within the provider
    units: ?[]const u8,
    strategy: AuxStrategy,
    options: AuxOptions = .{},
    latest: ?f64 = null,
    delta_previous: ?f64 = null,
    delta_total: f64 = 0,
    collected: ?*[max_collected_values]f64 = null,
    collected_count: usize = 0,
    total_maximum: f64 = 0,
    /// Whether a finished job went into the totals. Zero is a valid extreme,
    /// so an unseeded total must not take part in a comparison.
    seeded: bool = false,
    /// Whether the totals are reported: after the first finished job, a reset,
    /// or with totals stored earlier.
    reported: bool = false,
    // Per-job accumulators (reset at job start):
    has_value: bool = false,
    count: u64 = 0,
    sum: f64 = 0,
    max: f64 = 0,
    min: f64 = 0,
    first: f64 = 0,
    last: f64 = 0,
    // Cross-job total (accumulated on each finish):
    total: f64 = 0,

    pub fn resetJob(self: *AuxField) void {
        if (self.options.sensor_config and self.strategy == .basic and !self.options.init_tracker) return;
        self.has_value = false;
        self.count = 0;
        self.sum = 0;
        self.max = 0;
        self.min = 0;
        self.first = 0;
        self.last = 0;
        self.delta_previous = null;
        self.delta_total = 0;
        self.collected_count = 0;
        if (self.options.init_tracker) {
            // No reading yet: seeding 0 would fabricate a value for delta/
            // maximum/minimum jobs (e.g. negative-only maxima report 0).
            const value = self.latest orelse return;
            if (self.strategy == .collect and !self.options.ids) return;
            if (self.strategy == .average) {
                self.has_value = true;
                self.last = value;
            } else self.record(value);
        }
    }

    pub fn record(self: *AuxField, value: f64) void {
        // Sensor measurements are finite-only (Sensor.replaceMeasurements drops
        // non-finite); enforce the same value invariant here so direct
        // callers cannot poison sums/maxima/totals with NaN/inf, which have
        // no JSON form and would corrupt persisted history.
        if (!std.math.isFinite(value)) return;
        self.latest = value;
        if (self.delta_previous) |previous| self.delta_total += value - previous;
        self.delta_previous = value;
        if (self.collected) |values| {
            for (values[0..self.collected_count]) |old| if (old == value) return;
            if (self.collected_count == values.len) {
                @memmove(values[0 .. values.len - 1], values[1..]);
                self.collected_count -= 1;
            }
            values[self.collected_count] = value;
            self.collected_count += 1;
        }
        if (!self.has_value) {
            self.has_value = true;
            self.first = value;
            self.max = value;
            self.min = value;
        } else {
            if (value > self.max) self.max = value;
            if (value < self.min) self.min = value;
        }
        self.last = value;
        self.sum += value;
        self.count += 1;
        // Prevent inf sum from poisoning `.average` (`inf/count == inf`): fold
        // overflowed prefix to `last` so subsequent finite readings recover.
        if (self.strategy == .average and !std.math.isFinite(self.sum) and self.count > 1) {
            self.sum = self.last;
            self.count = 1;
        }
    }

    /// Finalize this job's value per the strategy.
    pub fn jobValue(self: *const AuxField) f64 {
        if (!self.has_value) return 0;
        return switch (self.strategy) {
            .basic => self.last,
            .accumulate => self.sum,
            .maximum => self.max,
            .minimum => self.min,
            .average => if (self.count > 0) self.sum / @as(f64, @floatFromInt(self.count)) else self.last,
            .delta => self.delta_total,
            .collect => 0,
        };
    }

    /// Fold this job's value into the cross-job total (sum, or max for the
    /// max strategy).
    pub fn accumulateTotal(self: *AuxField) void {
        if (self.strategy == .collect) return;
        const sensor = self.options.sensor_config;
        if (!self.has_value and (self.strategy == .basic or (!sensor and (self.strategy == .maximum or self.strategy == .minimum)))) return;
        const v = self.jobValue();
        self.addToTotals(v, v);
    }

    fn addToTotals(self: *AuxField, total: f64, maximum: f64) void {
        if (!self.options.sensor_config and (self.strategy == .maximum or self.strategy == .minimum)) {
            if (!self.seeded or (if (self.strategy == .maximum) total > self.total else total < self.total)) self.total = total;
        } else if (std.math.isFinite(total)) self.total += total;
        self.total_maximum = if (self.seeded) @max(self.total_maximum, maximum) else maximum;
        self.seeded = true;
        self.reported = true;
    }

    fn resetTotals(self: *AuxField) void {
        self.total = 0;
        self.total_maximum = 0;
        self.seeded = false;
        self.reported = self.strategy != .basic or self.has_value;
    }

    /// Moonraker reports totals of numeric fields that ask for one.
    fn hasTotals(self: *const AuxField) bool {
        return self.reported and self.strategy != .collect and (self.options.report_total or self.options.report_maximum);
    }

    fn totals(self: *const AuxField, alloc: std.mem.Allocator) !std.json.Value {
        var o: std.json.ObjectMap = .empty;
        try o.put(alloc, "provider", .{ .string = self.provider });
        try o.put(alloc, "field", .{ .string = self.name });
        try o.put(alloc, "maximum", if (self.options.report_maximum) .{ .float = auxRounded(self.total_maximum, self.options.precision) } else .null);
        try o.put(alloc, "total", if (self.options.report_total) .{ .float = auxRounded(self.total, self.options.precision) } else .null);
        return .{ .object = o };
    }
};

/// Moonraker's user of a job that no known user started.
const no_user = "No User";

/// The job being printed.
const CurrentJob = struct {
    id: u64,
    start_time: f64 = 0,
    /// Owned by `HistoryCtx.gpa` once the job is current.
    filename: []const u8 = "",
    print_duration: f64 = 0,
    total_duration: f64 = 0,
    filament_used: f64 = 0,

    /// Take the stats Klipper reported; the others keep their value.
    fn update(self: *CurrentJob, stats: std.json.ObjectMap) void {
        inline for (.{ "print_duration", "total_duration", "filament_used" }) |name| {
            if (statNumber(stats, name)) |value| @field(self, name) = value;
        }
    }
};

pub const HistoryCtx = struct {
    clock_io: std.Io,
    store: DataStore,
    bus: *NotifyBus,
    io: ?std.Io,
    /// The job being printed. Job events, handlers and sensor readings all
    /// arrive under Core, which guards it and `aux_fields`.
    current_job: ?CurrentJob = null,
    /// Who started the current job, or the one about to start; null when not
    /// known. Owned by `gpa`; set by `setJobUser`.
    job_user: ?[]const u8 = null,
    /// Auxiliary fields registered by sensors, owned by gpa.
    aux_fields: std.ArrayList(AuxField) = .empty,
    aux_paused: bool = false,
    /// Whether the auxiliary totals include the stored ones. Until then they
    /// must not be stored.
    aux_restored: bool = false,
    /// Allocator for aux-field registrations and the current job's filename.
    gpa: std.mem.Allocator = util_alloc.gpa,
    /// Files under the gcodes root; unset in tests that need none.
    files: ?Files = null,

    /// File lookups that history needs from the file manager.
    pub const Files = struct {
        ctx: *anyopaque,
        /// Modification time of a gcode file; null when there is no such file.
        modified: *const fn (ctx: *anyopaque, filename: []const u8) ?f64,
        /// Metadata of a gcode file, allocated in the arena; null when the file
        /// has none or it has not been read yet. Called under Core.
        metadata: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, filename: []const u8) ?json.Value,
    };

    pub fn setIo(self: *HistoryCtx, io: std.Io) void {
        self.io = io;
    }

    pub fn deinit(self: *HistoryCtx) void {
        self.clearCurrentJob();
        self.setJobUser(null);
        self.truncateAuxFields(0);
        self.aux_fields.deinit(self.gpa);
    }

    fn freeAuxField(self: *HistoryCtx, f: AuxField) void {
        self.gpa.free(f.provider);
        self.gpa.free(f.name);
        self.gpa.free(f.field);
        if (f.units) |u| self.gpa.free(u);
        if (f.options.description) |description| self.gpa.free(description);
        if (f.collected) |values| self.gpa.destroy(values);
    }

    /// Roll back registrations after a sensor fails to configure.
    /// `count` may exceed the current length when the caller already
    /// removed prior fields before registering; clamp instead of slicing
    /// past the end.
    pub fn truncateAuxFields(self: *HistoryCtx, count: usize) void {
        const keep = @min(count, self.aux_fields.items.len);
        for (self.aux_fields.items[keep..]) |f| self.freeAuxField(f);
        self.aux_fields.shrinkRetainingCapacity(keep);
    }

    /// Remove every field registered by `provider`, appending the owned entries
    /// to `out` so a failed replacement can restore them without reallocating.
    /// `self.aux_fields` only shrinks via `swapRemove`, so `restoreAuxFields`
    /// always fits in its existing capacity.
    pub fn takeAuxFieldsForProvider(self: *HistoryCtx, out: *std.ArrayList(AuxField), alloc: std.mem.Allocator, provider: []const u8) !void {
        const start = out.items.len;
        errdefer {
            self.aux_fields.appendSliceAssumeCapacity(out.items[start..]);
            out.shrinkRetainingCapacity(start);
        }
        var i: usize = 0;
        while (i < self.aux_fields.items.len) {
            if (std.mem.eql(u8, self.aux_fields.items[i].provider, provider)) {
                try out.ensureUnusedCapacity(alloc, 1);
                out.appendAssumeCapacity(self.aux_fields.swapRemove(i));
            } else i += 1;
        }
    }

    pub fn restoreAuxFields(self: *HistoryCtx, saved: []const AuxField) void {
        self.aux_fields.appendSliceAssumeCapacity(saved);
    }

    pub fn freeAuxFields(self: *HistoryCtx, saved: []const AuxField) void {
        for (saved) |f| self.freeAuxField(f);
    }

    pub fn registerAuxFieldOptions(self: *HistoryCtx, provider: []const u8, name: []const u8, field: []const u8, units: ?[]const u8, strategy: AuxStrategy, options: AuxOptions) !void {
        for (self.aux_fields.items) |registered| if (std.mem.eql(u8, registered.provider, provider) and std.mem.eql(u8, registered.name, name)) return error.DuplicateField;
        if (self.aux_fields.items.len >= max_aux_fields) return error.TooManyAuxFields;
        const owned_provider = try self.gpa.dupe(u8, provider);
        errdefer self.gpa.free(owned_provider);
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        const owned_field = try self.gpa.dupe(u8, field);
        errdefer self.gpa.free(owned_field);
        const owned_units = if (units) |u| try self.gpa.dupe(u8, u) else null;
        errdefer if (owned_units) |u| self.gpa.free(u);
        var owned_options = options;
        owned_options.description = if (options.description) |description| try self.gpa.dupe(u8, description) else null;
        errdefer if (owned_options.description) |description| self.gpa.free(description);
        const collected = if (strategy == .collect) try self.gpa.create([max_collected_values]f64) else null;
        errdefer if (collected) |values| self.gpa.destroy(values);
        try self.aux_fields.append(self.gpa, .{
            .provider = owned_provider,
            .name = owned_name,
            .field = owned_field,
            .units = owned_units,
            .strategy = strategy,
            .options = owned_options,
            .collected = collected,
        });
    }

    /// Report the ids of the spools used by each job, as Moonraker's Spoolman
    /// component does.
    pub fn trackSpools(self: *HistoryCtx, active: ?i64) !void {
        try self.registerAuxFieldOptions("spoolman", "spool_ids", "spool_id", null, .collect, .{
            .description = "Spool IDs used",
            .init_tracker = true,
            .report_total = false,
            .sensor_config = true,
            .ids = true,
        });
        self.recordSpool(active);
    }

    pub fn spoolField(self: *HistoryCtx) ?*AuxField {
        for (self.aux_fields.items) |*f| if (f.options.ids) return f;
        return null;
    }

    /// The active spool changed; null for none. Caller holds Core.
    pub fn recordSpool(self: *HistoryCtx, spool_id: ?i64) void {
        const f = self.spoolField() orelse return;
        if (spool_id) |id| self.recordReading(f, @floatFromInt(id)) else f.latest = null;
    }

    /// Record a value for any aux field matching (provider, field).
    pub fn recordAuxValue(self: *HistoryCtx, provider: []const u8, field: []const u8, value: f64) void {
        for (self.aux_fields.items) |*f| {
            if (std.mem.eql(u8, f.provider, provider) and std.mem.eql(u8, f.field, field)) self.recordReading(f, value);
        }
    }

    /// Keep reset callbacks in step with the complete latest MQTT message.
    pub fn recordSensorValues(self: *HistoryCtx, provider: []const u8, values: ?*const std.StringHashMap(f64)) void {
        for (self.aux_fields.items) |*f| {
            if (!f.options.sensor_config or !std.mem.eql(u8, f.provider, provider)) continue;
            if (if (values) |map| map.get(f.field) else null) |reading| {
                self.recordReading(f, reading);
            } else {
                // Absent from this message, or the sensor disconnected: a job
                // with init_tracker must not start from a stale reading.
                f.latest = null;
                if (f.strategy == .delta) f.delta_previous = null;
            }
        }
    }

    /// A reading outside a job, or in a pause that the field leaves out, only
    /// moves the start of the next delta.
    fn recordReading(self: *const HistoryCtx, f: *AuxField, value: f64) void {
        if (!std.math.isFinite(value)) return;
        const idle = f.options.sensor_config and self.current_job == null;
        if (!idle and !(f.options.exclude_paused and self.aux_paused)) return f.record(value);
        f.latest = value;
        if (f.strategy == .delta) f.delta_previous = value;
    }

    fn resetAuxJob(self: *HistoryCtx) void {
        self.aux_paused = false;
        for (self.aux_fields.items) |*f| f.resetJob();
    }

    /// Build the per-job `auxiliary_data` array (only fields that saw a value).
    fn buildAuxData(self: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Array {
        var arr: std.json.Array = .init(alloc);
        for (self.aux_fields.items) |*f| {
            if (!f.has_value and !f.options.sensor_config) continue;
            var o: std.json.ObjectMap = .empty;
            try o.put(alloc, "provider", .{ .string = f.provider });
            try o.put(alloc, "name", .{ .string = f.name });
            if (f.strategy == .collect) {
                var values: std.json.Array = .init(alloc);
                if (f.collected) |items| for (items[0..f.collected_count]) |value| try values.append(if (f.options.ids) .{ .integer = std.math.lossyCast(i64, value) } else .{ .float = auxRounded(value, f.options.precision) });
                try o.put(alloc, "value", .{ .array = values });
            } else {
                const value: std.json.Value = if (!f.has_value and f.strategy == .basic) .null else .{ .float = auxRounded(f.jobValue(), f.options.precision) };
                try o.put(alloc, "value", value);
            }
            try o.put(alloc, "units", if (f.units) |u| .{ .string = u } else .null);
            if (f.options.description) |description| try o.put(alloc, "description", .{ .string = description });
            try arr.append(.{ .object = o });
        }
        return arr;
    }

    fn accumulateAux(self: *HistoryCtx) void {
        for (self.aux_fields.items) |*f| f.accumulateTotal();
    }

    /// Build the `auxiliary_totals` array across all registered fields.
    pub fn buildAuxTotals(self: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Array {
        var arr: std.json.Array = .init(alloc);
        for (self.aux_fields.items) |*f| if (f.hasTotals()) try arr.append(try f.totals(alloc));
        return arr;
    }

    /// The auxiliary totals to store, with those of fields that are not
    /// configured now. Null when no field has any.
    fn storedAuxTotals(self: *HistoryCtx, a: std.mem.Allocator) !?std.json.Value {
        try self.restoreAuxTotals();
        var arr: std.json.Array = .init(a);
        for (self.aux_fields.items) |*f| if (f.seeded and f.hasTotals()) try arr.append(try f.totals(a));
        if (arr.items.len == 0) return null;
        const stored = (try self.store.getItem(a, ns_totals, aux_totals_key)) orelse .null;
        if (stored == .array) for (stored.array.items) |item| {
            if (item == .object and self.findAuxField(item.object) == null) try arr.append(item);
        };
        return .{ .array = arr };
    }

    fn findAuxField(self: *HistoryCtx, total: std.json.ObjectMap) ?*AuxField {
        const provider = total.get("provider") orelse return null;
        const name = total.get("field") orelse return null;
        if (provider != .string or name != .string) return null;
        for (self.aux_fields.items) |*f| {
            if (std.mem.eql(u8, f.provider, provider.string) and std.mem.eql(u8, f.name, name.string)) return f;
        }
        return null;
    }

    /// Add the stored totals, unless that is done. Call once the configuration
    /// has registered the auxiliary fields; after an error it can be called again.
    pub fn restoreAuxTotals(self: *HistoryCtx) !void {
        if (self.aux_restored or self.aux_fields.items.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        const stored = (try self.store.getItem(arena.allocator(), ns_totals, aux_totals_key)) orelse .null;
        // A migrated table may repeat a field: the last entry counts.
        var last: std.AutoArrayHashMapUnmanaged(*AuxField, std.json.ObjectMap) = .empty;
        if (stored == .array) for (stored.array.items) |item| {
            if (item != .object) continue;
            try last.put(arena.allocator(), self.findAuxField(item.object) orelse continue, item.object);
        };
        self.aux_restored = true;
        for (last.keys(), last.values()) |f, item| f.addToTotals(statNumber(item, "total") orelse 0, statNumber(item, "maximum") orelse 0);
    }

    fn resetAuxTotals(self: *HistoryCtx) void {
        for (self.aux_fields.items) |*f| f.resetTotals();
    }

    /// Called by JobStateCtx (under Core) when a job state transition is
    /// detected. Store failures are logged: an event has no caller to report to.
    pub fn onJobStateChanged(self: *HistoryCtx, event: @import("job_state.zig").JobEvent, prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) void {
        switch (event) {
            .paused, .resumed => {
                self.aux_paused = event == .paused;
            },
            .started => {
                // Finish any previous in-progress job.
                if (self.current_job != null) self.finishOrWarn("cancelled", prev_ps);
                self.addJob(new_ps) catch |err|
                    std.log.warn("history could not add the started job: {}", .{err});
            },
            .complete => self.finishOrWarn("completed", new_ps),
            .@"error" => self.finishOrWarn("error", new_ps),
            .cancelled => self.finishOrWarn("cancelled", prev_ps),
            .standby => self.finishOrWarn("cancelled", prev_ps),
            .other => {}, // unknown/future state: never cancel a live job
        }
    }

    /// Finish the current job, logging a failure (the job then stays
    /// "in_progress" until the next startup marks it interrupted).
    fn finishOrWarn(self: *HistoryCtx, status: []const u8, ps: std.json.ObjectMap) void {
        self.finishJob(status, ps) catch |err|
            std.log.warn("history could not finish the job as {s}: {}", .{ status, err });
    }

    pub fn handleKlippyShutdown(self: *HistoryCtx, last_ps: std.json.ObjectMap) void {
        self.finishOrWarn("klippy_shutdown", last_ps);
    }

    pub fn handleKlippyDisconnect(self: *HistoryCtx, last_ps: std.json.ObjectMap) void {
        self.finishOrWarn("klippy_disconnect", last_ps);
    }

    pub fn handleServerExit(self: *HistoryCtx, last_ps: std.json.ObjectMap) void {
        self.finishOrWarn("server_exit", last_ps);
    }

    /// On startup, mark any stale "in_progress" jobs as "interrupted".
    /// Mirrors Moonraker's component_init interrupted-job detection.
    pub fn markInterruptedJobs(self: *HistoryCtx) !void {
        if (try self.store.hasInProgressHistoryJobs()) |has_any| {
            if (!has_any) return;
        }
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (try loadAllJobs(self, a)) |job| {
            if (job.val != .object) continue;
            var record = job.val.object;
            const status = record.get("status") orelse continue;
            if (status != .string or !std.mem.eql(u8, status.string, "in_progress")) continue;
            try record.put(a, "status", .{ .string = "interrupted" });
            try self.store.insertItem(a, ns_history, job.key, .{ .object = record });
        }
    }

    /// Store a new job started with `pstats`, then track and announce it.
    fn addJob(self: *HistoryCtx, pstats: std.json.ObjectMap) !void {
        self.resetAuxJob();
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var job: CurrentJob = .{ .id = try self.nextJobId(a), .start_time = clock.wallSeconds(self.clock_io), .filename = statFilename(pstats) };
        job.update(pstats);
        const record = try self.saveJob(a, job, "in_progress", null);
        // An unstored job is not tracked: there is no record to finish.
        job.filename = try self.gpa.dupe(u8, job.filename);
        self.clearCurrentJob();
        self.current_job = job;
        self.emitJob(a, "added", record);
    }

    /// Finish the current job with `status`. It stays current when it cannot
    /// be stored, so a later event can finish it.
    fn finishJob(self: *HistoryCtx, status: []const u8, pstats: std.json.ObjectMap) !void {
        const job = if (self.current_job) |*job| job else return self.setJobUser(null);
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Stats of another file, or of the same one after a reset, are not
        // this job's: keep what it already recorded.
        if (std.mem.eql(u8, job.filename, statFilename(pstats)) and
            (statNumber(pstats, "total_duration") orelse 0) >= job.total_duration) job.update(pstats);
        // The record is written whole: a client may have deleted it meanwhile.
        const record = try self.saveJob(a, job.*, status, clock.wallSeconds(self.clock_io));
        self.accumulateAux();
        self.saveTotals(a, job.*) catch |err|
            std.log.warn("history totals update failed: {}", .{err});
        self.emitJob(a, "finished", record);
        self.clearCurrentJob();
        self.setJobUser(null);
    }

    /// Attribute the job to `user`, who had Klipper start it (history.py
    /// `_on_job_requested`). Holds until the job finishes. Under Core.
    pub fn setJobUser(self: *HistoryCtx, user: ?[]const u8) void {
        const owned = if (user) |name| self.gpa.dupe(u8, name) catch |err| blk: {
            std.log.warn("history does not record who started the job: {}", .{err});
            break :blk null;
        } else null;
        if (self.job_user) |old| self.gpa.free(old);
        self.job_user = owned;
    }

    fn clearCurrentJob(self: *HistoryCtx) void {
        if (self.current_job) |job| self.gpa.free(job.filename);
        self.current_job = null;
    }

    /// Write the job's record and return it with its id, as clients see it.
    fn saveJob(self: *HistoryCtx, a: std.mem.Allocator, job: CurrentJob, status: []const u8, end_time: ?f64) !std.json.Value {
        const id = try jobKey(a, job.id);
        var obj: std.json.ObjectMap = .empty;
        try obj.put(a, "filename", .{ .string = job.filename });
        try obj.put(a, "status", .{ .string = status });
        try obj.put(a, "start_time", .{ .float = job.start_time });
        try obj.put(a, "end_time", if (end_time) |end| .{ .float = end } else .null);
        try obj.put(a, "print_duration", .{ .float = job.print_duration });
        try obj.put(a, "total_duration", .{ .float = job.total_duration });
        try obj.put(a, "filament_used", .{ .float = job.filament_used });
        try obj.put(a, "metadata", try self.jobMetadata(a, job, id));
        try obj.put(a, "auxiliary_data", .{ .array = try self.buildAuxData(a) });
        try obj.put(a, "user", .{ .string = self.job_user orelse no_user });
        try self.store.insertItem(a, ns_history, id, .{ .object = obj });
        return prepJobInPlace(self, a, .{ .object = obj }, id, null);
    }

    /// The file's metadata as stored with the job. Also remembers the job in
    /// the file's own metadata record for `fileJob`.
    fn jobMetadata(self: *HistoryCtx, a: std.mem.Allocator, job: CurrentJob, id: []const u8) !std.json.Value {
        const files = self.files orelse return .{ .object = .empty };
        const found = files.metadata(files.ctx, a, job.filename) orelse {
            if (files.modified(files.ctx, job.filename) == null) return .{ .object = .empty };
            // Keep what was stored when the job started.
            return try self.store.getItem(a, ns_history, ds.Key{ .segments = &.{ id, "metadata" } }) orelse .{ .object = .empty };
        };
        if (found != .object) return .{ .object = .empty };
        var metadata = found.object;
        for ([_][]const u8{ "filename", "print_start_time", "job_id" }) |redundant| _ = metadata.orderedRemove(redundant);
        if (statNumber(metadata, "modified")) |modified| {
            const last = self.fileJob(a, job.filename, modified) catch null;
            if (last == null or !std.mem.eql(u8, last.?.job_id, id)) {
                var record = try metadata.clone(a);
                try record.put(a, "print_start_time", .{ .float = job.start_time });
                try record.put(a, "job_id", .{ .string = id });
                self.store.insertItem(a, ns_file_metadata, ds.Key{ .segments = &.{job.filename} }, .{ .object = record }) catch |err|
                    std.log.warn("could not record the last job of a gcode file: {}", .{err});
            }
        }
        return .{ .object = metadata };
    }

    pub const FileJob = struct { start_time: f64, job_id: []const u8 };

    /// A gcode file with the modification time `modified`, and the last job that
    /// printed it like that.
    pub const PrintedFile = struct { filename: []const u8, modified: f64, job: ?FileJob = null };

    /// Look up the job of each file. Only the ids are allocated in `alloc`, which
    /// may be a small buffer.
    pub fn findFileJobs(self: *const HistoryCtx, alloc: std.mem.Allocator, files: []PrintedFile) !void {
        if (files.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        if (files.len > 1) {
            if (try self.store.getFileMetadataJobs(sa)) |rows| {
                if (rows.len == 0) return;
                if (rows.len <= 8) {
                    for (files) |*file| {
                        if (file.filename.len == 0) continue;
                        for (rows) |row| {
                            if (row.modified == file.modified and std.mem.eql(u8, row.filename, file.filename)) {
                                file.job = .{ .start_time = row.start_time, .job_id = try alloc.dupe(u8, row.job_id) };
                                break;
                            }
                        }
                    }
                    return;
                }
                var by_name: std.StringHashMapUnmanaged(ds.FileMetadataJob) = .empty;
                try by_name.ensureTotalCapacity(sa, @intCast(rows.len));
                for (rows) |row| by_name.putAssumeCapacity(row.filename, row);
                for (files) |*file| {
                    if (file.filename.len == 0) continue;
                    const row = by_name.get(file.filename) orelse continue;
                    if (row.modified != file.modified) continue;
                    file.job = .{ .start_time = row.start_time, .job_id = try alloc.dupe(u8, row.job_id) };
                }
                return;
            }
        }
        const all = if (files.len == 1) null else try self.store.readWhole(sa, ns_file_metadata);
        for (files) |*file| {
            if (file.filename.len == 0) continue;
            const record = (if (all) |records| records.object.get(file.filename) else blk: {
                _ = scratch.reset(.retain_capacity);
                break :blk try self.store.getItem(scratch.allocator(), ns_file_metadata, ds.Key{ .segments = &.{file.filename} });
            }) orelse continue;
            if (record != .object or statNumber(record.object, "modified") != file.modified) continue;
            const start_time = statNumber(record.object, "print_start_time") orelse continue;
            const id = record.object.get("job_id") orelse continue;
            if (id == .string) file.job = .{ .start_time = start_time, .job_id = try alloc.dupe(u8, id.string) };
        }
    }

    pub fn fileJob(self: *const HistoryCtx, alloc: std.mem.Allocator, filename: []const u8, modified: f64) !?FileJob {
        var file = [_]PrintedFile{.{ .filename = filename, .modified = modified }};
        try self.findFileJobs(alloc, &file);
        return file[0].job;
    }

    /// Let the stored metadata records follow a file or directory that moved from
    /// `old` to `new`, or delete them when it is gone.
    pub fn moveFileRecords(self: *const HistoryCtx, old: []const u8, new: ?[]const u8) void {
        if (old.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        self.store.moveRecords(arena.allocator(), ns_file_metadata, old, new) catch |err|
            std.log.warn("stored metadata of {s} not updated: {}", .{ old, err });
    }

    /// The largest stored job id plus one. The store answers from its keys;
    /// only one that cannot makes this read every record.
    fn nextJobId(self: *HistoryCtx, alloc: std.mem.Allocator) !u64 {
        const max_id = try self.store.getHistoryMaxJobId(alloc) orelse max: {
            const jobs = try loadAllJobs(self, alloc);
            break :max if (jobs.len > 0) try std.fmt.parseInt(u64, jobs[jobs.len - 1].key, 16) else 0;
        };
        return std.math.add(u64, max_id, 1) catch error.JobIdExhausted;
    }

    /// Store the totals with a finished job added. The auxiliary totals hold the
    /// job already; a later save makes up for one without them.
    fn saveTotals(self: *HistoryCtx, alloc: std.mem.Allocator, job: CurrentJob) !void {
        var records: std.json.ObjectMap = .empty;
        const totals = try loadTotals(self, alloc);
        if (totals == .object) try records.put(alloc, totals_key, .{ .object = try addToTotals(alloc, totals.object, job) });
        const aux = self.storedAuxTotals(alloc) catch |err| blk: {
            std.log.warn("history auxiliary totals not stored: {}", .{err});
            break :blk null;
        };
        if (aux) |value| try records.put(alloc, aux_totals_key, value);
        try self.store.insertItems(alloc, ns_totals, records);
    }

    /// `stored` with a finished job added. A field it does not have stays absent.
    fn addToTotals(alloc: std.mem.Allocator, stored: std.json.ObjectMap, job: CurrentJob) !std.json.ObjectMap {
        var totals = stored;
        for ([_]struct { []const u8, f64 }{
            .{ "total_jobs", 1 },
            .{ "total_time", job.total_duration },
            .{ "total_print_time", job.print_duration },
            .{ "total_filament_used", job.filament_used },
        }) |field| if (totals.contains(field[0]))
            try totals.put(alloc, field[0], .{ .float = (statNumber(totals, field[0]) orelse 0) + field[1] });
        for ([_]struct { []const u8, f64 }{
            .{ "longest_job", job.total_duration },
            .{ "longest_print", job.print_duration },
        }) |field| if (totals.contains(field[0]))
            try totals.put(alloc, field[0], .{ .float = @max(statNumber(totals, field[0]) orelse 0, field[1]) });
        return totals;
    }

    /// Send `notify_history_changed`. Runs under Core.
    fn emitJob(self: *HistoryCtx, alloc: std.mem.Allocator, action: []const u8, job: std.json.Value) void {
        const io = self.io orelse return;
        self.tryEmitJob(io, alloc, action, job) catch |err|
            std.log.warn("history_changed ({s}) notification failed: {}", .{ action, err });
    }

    fn tryEmitJob(self: *HistoryCtx, io: std.Io, alloc: std.mem.Allocator, action: []const u8, job: std.json.Value) !void {
        var item: std.json.ObjectMap = .empty;
        try item.put(alloc, "action", .{ .string = action });
        try item.put(alloc, "job", job);
        var params: std.json.Array = .init(alloc);
        try params.append(.{ .object = item });
        try self.bus.emitLocked(io, notify.names.history_changed, .{ .array = params });
    }
};

// --- Namespace constants ---

pub const ns_history: [:0]const u8 = "history";
pub const ns_totals: [:0]const u8 = "history_totals";
pub const totals_key = "totals";
/// Array of `{provider, field, maximum, total}`, one per auxiliary field.
const aux_totals_key = "aux_totals";
/// Moonraker's metadata namespace. Holds the last job of each printed file.
const ns_file_metadata: [:0]const u8 = "gcode_metadata";

// --- Helpers ---

/// Build a base-totals JSON object (zero-valued).
fn buildBaseTotals(alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (base_totals_keys) |k| {
        try obj.put(alloc, k, .{ .float = 0 });
    }
    return .{ .object = obj };
}

/// The record key and client id of a job.
fn jobKey(alloc: std.mem.Allocator, id: u64) ![]const u8 {
    return alloc.print("{X:0>6}", .{id});
}

/// `print_stats.filename`; Moonraker's default is an empty name.
fn statFilename(stats: std.json.ObjectMap) []const u8 {
    const value = stats.get("filename") orelse return "";
    return if (value == .string) value.string else "";
}

/// A finite number in a stats object, else null.
fn statNumber(stats: std.json.ObjectMap, name: []const u8) ?f64 {
    const value: f64 = switch (stats.get(name) orelse return null) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return null,
    };
    return if (std.math.isFinite(value)) value else null;
}

test "statNumber accepts finite numbers only" {
    var stats: std.json.ObjectMap = .empty;
    defer stats.deinit(testing.allocator);
    try stats.put(testing.allocator, "i", .{ .integer = 3 });
    try stats.put(testing.allocator, "f", .{ .float = 1.5 });
    try stats.put(testing.allocator, "inf", .{ .float = std.math.inf(f64) });
    try stats.put(testing.allocator, "null", .null);
    try testing.expectEqual(@as(?f64, 3), statNumber(stats, "i"));
    try testing.expectEqual(@as(?f64, 1.5), statNumber(stats, "f"));
    for ([_][]const u8{ "inf", "null", "missing" }) |name| try testing.expectEqual(@as(?f64, null), statNumber(stats, name));
}

test "fuzz statNumber never returns a non-finite number" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const value: f64 = @bitCast(bytes);
            var stats: std.json.ObjectMap = .empty;
            defer stats.deinit(testing.allocator);
            try stats.put(testing.allocator, "v", .{ .float = value });
            const got = statNumber(stats, "v");
            try testing.expectEqual(std.math.isFinite(value), got != null);
            if (got) |number| try testing.expectEqual(value, number);
        }
    }.run, .{});
}

/// Load totals from store, falling back to base totals on miss.
fn loadTotals(c: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Value {
    const stored = try c.store.getItem(alloc, ns_totals, totals_key);
    if (stored) |v| return v;
    return buildBaseTotals(alloc);
}

const JobEntry = ds.HistoryJob;

/// All job records, sorted by id. A store error propagates: an empty list
/// would make `nextJobId` reuse an id and overwrite that job.
fn loadAllJobs(c: *HistoryCtx, alloc: std.mem.Allocator) ![]JobEntry {
    const records = try c.store.getNamespace(alloc, ns_history);
    if (records != .object) return &.{};
    // Parse each key once: the comparator runs O(n log n) times.
    const Entry = struct { id: u64, job: JobEntry };
    var entries: std.ArrayList(Entry) = try .initCapacity(alloc, records.object.count());
    var it = records.object.iterator();
    while (it.next()) |record| {
        // Other clients may keep records of their own in the namespace.
        const id = std.fmt.parseInt(u64, record.key_ptr.*, 16) catch continue;
        entries.appendAssumeCapacity(.{ .id = id, .job = .{ .key = record.key_ptr.*, .val = record.value_ptr.* } });
    }
    std.sort.pdq(Entry, entries.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.id < b.id;
        }
    }.lt);
    const jobs = try alloc.alloc(JobEntry, entries.items.len);
    for (jobs, entries.items) |*job, entry| job.* = entry.job;
    return jobs;
}

/// Prep a caller-owned stored job object in place for the API response
/// (history.py `_prep_requested_job`): drop instance_id, add job_id and whether
/// the gcode file the job printed still exists. When `modified_cache` is
/// non-null, file mtime lookups are memoized across repeated filenames.
fn prepJobInPlace(
    c: *const HistoryCtx,
    alloc: std.mem.Allocator,
    job_val: std.json.Value,
    job_id: []const u8,
    modified_cache: ?*std.StringHashMapUnmanaged(?f64),
) !std.json.Value {
    var obj: std.json.ObjectMap = if (job_val == .object) job_val.object else .empty;
    _ = obj.swapRemove("instance_id");
    const filename = statFilename(obj);
    const metadata: std.json.Value = obj.get("metadata") orelse .null;
    const printed: ?f64 = if (metadata == .object) statNumber(metadata.object, "modified") else null;
    const modified: ?f64 = if (c.files) |files| blk: {
        if (modified_cache) |cache| {
            const gop = try cache.getOrPut(alloc, filename);
            if (!gop.found_existing) gop.value_ptr.* = files.modified(files.ctx, filename);
            break :blk gop.value_ptr.*;
        }
        break :blk files.modified(files.ctx, filename);
    } else null;
    try obj.ensureTotalCapacity(alloc, obj.count() + 2);
    obj.putAssumeCapacity("job_id", .{ .string = job_id });
    obj.putAssumeCapacity("exists", .{ .bool = if (modified) |now| std.math.approxEqRel(f64, now, printed orelse now, 1e-9) else false });
    return .{ .object = obj };
}

/// Prep a stored job object for the API response (history.py
/// `_prep_requested_job`), leaving `job_val` unmodified.
fn prepJob(c: *const HistoryCtx, alloc: std.mem.Allocator, job_val: std.json.Value, job_id: []const u8) !std.json.Value {
    const cloned: std.json.Value = if (job_val == .object) .{ .object = try job_val.object.clone(alloc) } else .null;
    return prepJobInPlace(c, alloc, cloned, job_id, null);
}

// --- Handlers ---

/// The since/before filter; a negative bound is none. A job without the time
/// in question does not match, nor does a record that is no job.
fn jobMatchesSinceBefore(job_val: std.json.Value, since: f64, before: f64) bool {
    if (job_val != .object) return false;
    if (since >= 0 and (statNumber(job_val.object, "start_time") orelse -1) <= since) return false;
    if (before >= 0) {
        const end = statNumber(job_val.object, "end_time") orelse return false;
        if (end < 0 or end >= before) return false;
    }
    return true;
}

fn listJobs(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Array {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));

    const limit = (try webreq.optional(i64, params, "limit")) orelse 50;
    const start = (try webreq.optional(i64, params, "start")) orelse 0;
    const since = ((try webreq.optional(f64, params, "since")) orelse -1.0);
    const before = ((try webreq.optional(f64, params, "before")) orelse -1.0);
    // Reject non-finite bounds (NaN/`+inf` disable filtering, `-inf` mimics
    // the absent sentinel; matches mqtt `requestTimeout`).
    if (!std.math.isFinite(since) or !std.math.isFinite(before))
        return error_text.fail(error.InvalidParams, "The 'since' and 'before' arguments must be finite", .{});
    const order_str_raw = ((try webreq.optional([]const u8, params, "order"))) orelse "desc";
    // Normalize: uppercase. Fast-path ASCII "asc"/"desc" without allocating;
    // fall back to full Unicode case mapping (matching Python `str.upper()`)
    // so e.g. "a\u{17f}c" (ſ uppercases to S) still matches.
    const ascending = if (std.ascii.eqlIgnoreCase(order_str_raw, "ASC"))
        true
    else if (std.ascii.eqlIgnoreCase(order_str_raw, "DESC"))
        false
    else blk: {
        const order = try unicode_case.upper(alloc, order_str_raw);
        defer alloc.free(order);
        if (std.mem.eql(u8, order, "ASC")) break :blk true;
        if (std.mem.eql(u8, order, "DESC")) break :blk false;
        return error_text.fail(error.InvalidParams, "Invalid `order` value: {s}", .{order});
    };

    // Moonraker applies `start` only with a positive `limit`.
    const limited = limit > 0;
    const wanted = if (limited) std.math.lossyCast(usize, limit) else std.math.maxInt(usize);
    const first = if (limited) std.math.lossyCast(usize, start) else 0;
    // Matches of a filter can be anywhere: walk the history in chunks, so that
    // a small window decodes only the jobs up to its end. The store steps over
    // the jobs before each chunk again, so the chunks grow.
    const chunked = limited and (since >= 0 or before >= 0);
    var page: ds.HistoryPage = .{ .limit = if (chunked) 64 else limit, .start = if (chunked) 0 else start, .ascending = ascending };
    var skip = if (chunked) first else 0;
    var jobs: std.json.Array = .init(alloc);
    var modified_cache: std.StringHashMapUnmanaged(?f64) = .empty;
    defer modified_cache.deinit(alloc);
    walk: while (true) {
        const stored = try c.store.getHistoryPage(alloc, page);
        const found = stored orelse all: {
            // The store cannot page these records: start over with all of them.
            jobs.clearRetainingCapacity();
            skip = first;
            const all = try loadAllJobs(c, alloc);
            if (!ascending) std.mem.reverse(JobEntry, all);
            break :all all;
        };
        if (jobs.items.len == 0) try jobs.ensureTotalCapacity(@min(wanted, found.len));
        for (found) |job| {
            if (!jobMatchesSinceBefore(job.val, since, before)) continue;
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            try jobs.append(try prepJobInPlace(c, alloc, job.val, job.key, &modified_cache));
            if (jobs.items.len >= wanted) break :walk;
        }
        if (stored == null or !chunked or found.len < page.limit) break;
        page.start += page.limit;
        page.limit *|= 2;
    }

    return jobs;
}

/// GET /server/history/list
pub fn handleList(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const jobs = try listJobs(ctx, params, alloc);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "count", .{ .integer = @intCast(jobs.items.len) });
    try obj.put(alloc, "jobs", .{ .array = jobs });
    return .{ .object = obj };
}

/// Parse list query arguments shared by `handleList` and `handleListRaw`.
const ListArgs = struct {
    limit: i64,
    start: i64,
    since: f64,
    before: f64,
    ascending: bool,
};

fn parseListArgs(params: std.json.Value, alloc: std.mem.Allocator) !ListArgs {
    const limit = (try webreq.optional(i64, params, "limit")) orelse 50;
    const start = (try webreq.optional(i64, params, "start")) orelse 0;
    const since = (try webreq.optional(f64, params, "since")) orelse -1.0;
    const before = (try webreq.optional(f64, params, "before")) orelse -1.0;
    if (!std.math.isFinite(since) or !std.math.isFinite(before))
        return error_text.fail(error.InvalidParams, "The 'since' and 'before' arguments must be finite", .{});
    const order_str_raw = (try webreq.optional([]const u8, params, "order")) orelse "desc";
    const ascending = if (std.ascii.eqlIgnoreCase(order_str_raw, "ASC"))
        true
    else if (std.ascii.eqlIgnoreCase(order_str_raw, "DESC"))
        false
    else blk: {
        const order = try unicode_case.upper(alloc, order_str_raw);
        defer alloc.free(order);
        if (std.mem.eql(u8, order, "ASC")) break :blk true;
        if (std.mem.eql(u8, order, "DESC")) break :blk false;
        return error_text.fail(error.InvalidParams, "Invalid `order` value: {s}", .{order});
    };
    return .{ .limit = limit, .start = start, .since = since, .before = before, .ascending = ascending };
}

fn checkFileExists(c: *const HistoryCtx, alloc: std.mem.Allocator, filename: []const u8, printed: ?f64, modified_cache: *std.StringHashMapUnmanaged(?f64)) !bool {
    const files = c.files orelse return false;
    const gop = try modified_cache.getOrPut(alloc, filename);
    if (!gop.found_existing) gop.value_ptr.* = files.modified(files.ctx, filename);
    return if (gop.value_ptr.*) |now| std.math.approxEqRel(f64, now, printed orelse now, 1e-9) else false;
}

fn writeJsonFloat(w: *std.Io.Writer, val: f64) std.Io.Writer.Error!void {
    if (!std.math.isFinite(val)) return w.writeAll("null");
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.write(val);
}

/// Zero-DOM raw-JSON fast path for GET /server/history/list.
pub fn handleListRaw(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!registry.RawReply {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const args = try parseListArgs(params, alloc);
    const raw_page = try c.store.getHistoryPageRaw(alloc, .{
        .limit = args.limit,
        .start = args.start,
        .ascending = args.ascending,
        .since = args.since,
        .before = args.before,
    });
    switch (raw_page) {
        .rows => |rows| {
            if (rows.len == 0) {
                return .{ .raw_cached = .{
                    .json = "{\"count\":0,\"jobs\":[]}",
                    .http = "{\"result\":{\"count\":0,\"jobs\":[]}}",
                } };
            }
            var modified_cache: std.StringHashMapUnmanaged(?f64) = .empty;
            defer modified_cache.deinit(alloc);
            var est: usize = 64;
            for (rows) |r| est += r.filename.len + r.metadata_json.len + r.auxiliary_data_json.len + 220;
            var out: std.Io.Writer.Allocating = try .initCapacity(alloc, est);
            errdefer out.deinit();
            const w = &out.writer;
            w.print("{{\"result\":{{\"count\":{d},\"jobs\":[", .{rows.len}) catch return error.OutOfMemory;
            for (rows, 0..) |r, idx| {
                if (idx > 0) w.writeByte(',') catch return error.OutOfMemory;
                const printed = raw_scan.findNumericField(r.metadata_json, "modified");
                const exists = try checkFileExists(c, alloc, r.filename, printed, &modified_cache);
                w.writeAll("{\"job_id\":\"") catch return error.OutOfMemory;
                w.writeAll(r.job_id) catch return error.OutOfMemory;
                w.writeAll("\",\"exists\":") catch return error.OutOfMemory;
                w.writeAll(if (exists) "true" else "false") catch return error.OutOfMemory;
                w.writeAll(",\"end_time\":") catch return error.OutOfMemory;
                if (r.end_time) |et| writeJsonFloat(w, et) catch return error.OutOfMemory else w.writeAll("null") catch return error.OutOfMemory;
                w.writeAll(",\"filament_used\":") catch return error.OutOfMemory;
                writeJsonFloat(w, r.filament_used) catch return error.OutOfMemory;
                w.writeAll(",\"filename\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, r.filename) catch return error.OutOfMemory;
                w.writeAll(",\"metadata\":") catch return error.OutOfMemory;
                w.writeAll(r.metadata_json) catch return error.OutOfMemory;
                w.writeAll(",\"print_duration\":") catch return error.OutOfMemory;
                writeJsonFloat(w, r.print_duration) catch return error.OutOfMemory;
                w.writeAll(",\"status\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, r.status) catch return error.OutOfMemory;
                w.writeAll(",\"start_time\":") catch return error.OutOfMemory;
                writeJsonFloat(w, r.start_time) catch return error.OutOfMemory;
                w.writeAll(",\"total_duration\":") catch return error.OutOfMemory;
                writeJsonFloat(w, r.total_duration) catch return error.OutOfMemory;
                w.writeAll(",\"auxiliary_data\":") catch return error.OutOfMemory;
                w.writeAll(r.auxiliary_data_json) catch return error.OutOfMemory;
                w.writeAll(",\"user\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, r.user) catch return error.OutOfMemory;
                w.writeByte('}') catch return error.OutOfMemory;
            }
            w.writeAll("]}}") catch return error.OutOfMemory;
            return .{ .raw_wrapped = try out.toOwnedSlice() };
        },
        .kv => |kv_jobs| {
            if (kv_jobs.len == 0) {
                return .{ .raw_cached = .{
                    .json = "{\"count\":0,\"jobs\":[]}",
                    .http = "{\"result\":{\"count\":0,\"jobs\":[]}}",
                } };
            }
            var modified_cache: std.StringHashMapUnmanaged(?f64) = .empty;
            defer modified_cache.deinit(alloc);
            var est: usize = 64;
            for (kv_jobs) |j| est += j.raw_json.len + 64;
            var out: std.Io.Writer.Allocating = try .initCapacity(alloc, est);
            errdefer out.deinit();
            const w = &out.writer;
            w.print("{{\"result\":{{\"count\":{d},\"jobs\":[", .{kv_jobs.len}) catch return error.OutOfMemory;
            kv_loop: for (kv_jobs, 0..) |job, idx| {
                if (idx > 0) w.writeByte(',') catch return error.OutOfMemory;
                var it = raw_scan.ObjectIter.init(job.raw_json, jv.max_value_depth) catch break :kv_loop;
                var filename: []const u8 = "";
                var printed: ?f64 = null;
                w.writeByte('{') catch return error.OutOfMemory;
                var wrote_any = false;
                while (it.next() catch break :kv_loop) |entry| {
                    if (!entry.key_has_escape) {
                        if (std.mem.eql(u8, entry.key, "instance_id") or
                            std.mem.eql(u8, entry.key, "job_id") or
                            std.mem.eql(u8, entry.key, "exists")) continue;
                        if (std.mem.eql(u8, entry.key, "filename")) {
                            const val = job.raw_json[entry.val_start..entry.val_end];
                            if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                                var esc = false;
                                if (raw_scan.skipString(val, 0, &esc) == val.len and !esc) filename = val[1 .. val.len - 1];
                            }
                        } else if (std.mem.eql(u8, entry.key, "metadata")) {
                            printed = raw_scan.findNumericField(job.raw_json[entry.val_start..entry.val_end], "modified");
                        }
                    }
                    if (wrote_any) w.writeByte(',') catch return error.OutOfMemory;
                    wrote_any = true;
                    w.writeByte('"') catch return error.OutOfMemory;
                    w.writeAll(entry.key) catch return error.OutOfMemory;
                    w.writeAll("\":") catch return error.OutOfMemory;
                    w.writeAll(job.raw_json[entry.val_start..entry.val_end]) catch return error.OutOfMemory;
                }
                const exists = try checkFileExists(c, alloc, filename, printed, &modified_cache);
                if (wrote_any) w.writeByte(',') catch return error.OutOfMemory;
                w.writeAll("\"job_id\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, job.key) catch return error.OutOfMemory;
                w.writeAll(",\"exists\":") catch return error.OutOfMemory;
                w.writeAll(if (exists) "true}" else "false}") catch return error.OutOfMemory;
            } else {
                w.writeAll("]}}") catch return error.OutOfMemory;
                return .{ .raw_wrapped = try out.toOwnedSlice() };
            }
            // Fallback if any KV entry had escaped filename or malformed structure.
            out.deinit();
        },
        .fallback => {},
    }
    const jobs = try listJobs(ctx, params, alloc);
    if (jobs.items.len == 0) {
        return .{ .raw_cached = .{
            .json = "{\"count\":0,\"jobs\":[]}",
            .http = "{\"result\":{\"count\":0,\"jobs\":[]}}",
        } };
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "count", .{ .integer = @intCast(jobs.items.len) });
    try obj.put(alloc, "jobs", .{ .array = jobs });
    return .{ .value = .{ .object = obj } };
}

/// GET /server/history/totals
pub fn handleTotals(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const totals = try loadTotals(c, alloc);
    try c.restoreAuxTotals();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "job_totals", totals);
    try obj.put(alloc, "auxiliary_totals", .{ .array = try c.buildAuxTotals(alloc) });
    return .{ .object = obj };
}

/// POST /server/history/reset_totals
pub fn handleResetTotals(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    // Refuse to reset while a job is running. Otherwise the in-flight job's
    // accounting is folded into a half-cleared total (Moonraker raises
    // a plain ServerError).
    if (c.current_job != null) return error_text.failWith(error.PrinterBusy, .bad_request, "Job in progress, cannot reset totals", .{});
    const last_totals = try loadTotals(c, alloc);
    try c.restoreAuxTotals();
    const last_aux = try c.buildAuxTotals(alloc);
    // Moonraker stores zeros for the fields of its sensors.
    var aux: std.json.Array = .init(alloc);
    for (c.aux_fields.items) |field| {
        var zeroed = field;
        zeroed.resetTotals();
        if (zeroed.options.sensor_config and zeroed.hasTotals()) try aux.append(try zeroed.totals(alloc));
    }
    var records: std.json.ObjectMap = .empty;
    try records.put(alloc, totals_key, try buildBaseTotals(alloc));
    try records.put(alloc, aux_totals_key, .{ .array = aux });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "last_totals", last_totals);
    try obj.put(alloc, "last_auxiliary_totals", .{ .array = last_aux });
    try c.store.insertItems(alloc, ns_totals, records);
    c.resetAuxTotals();
    return .{ .object = obj };
}

/// The record key named by the request's `uid`.
fn uidKey(params: std.json.Value, alloc: std.mem.Allocator) ![]const u8 {
    const uid = try webreq.required([]const u8, params, "uid");
    return jobKey(alloc, std.fmt.parseInt(u64, uid, 16) catch return error_text.fail(error.InvalidParams, "Invalid job uid: {s}", .{uid}));
}

fn unknownJob(params: std.json.Value) (webreq.Error || error{NotFound}) {
    return error_text.fail(error.NotFound, "Invalid job uid: {s}", .{webreq.required([]const u8, params, "uid") catch |err| return err});
}

/// GET /server/history/job: get by uid
pub fn handleGetJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const job_id = try uidKey(params, alloc);

    const val = (try c.store.getItem(alloc, ns_history, job_id)) orelse return unknownJob(params);
    const prepped = try prepJobInPlace(c, alloc, val, job_id, null);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "job", prepped);
    return .{ .object = obj };
}

/// GET and DELETE share the route; the transport names the verb in `_method`.
pub fn handleJobDispatch(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const verb = (try webreq.optional([]const u8, params, "_method")) orelse "GET";
    return if (std.mem.eql(u8, verb, "DELETE")) handleDeleteJob(ctx, params, alloc) else handleGetJob(ctx, params, alloc);
}

/// DELETE /server/history/job: delete by uid or all=true. Moonraker sends no
/// notification for this.
pub fn handleDeleteJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const all = ((try webreq.optional(bool, params, "all")) orelse false);

    var deleted: std.json.Array = .init(alloc);

    if (all) {
        const all_jobs = try loadAllJobs(c, alloc);
        try deleted.ensureTotalCapacity(all_jobs.len);
        for (all_jobs) |je| try deleted.append(.{ .string = je.key });
        // One bulk delete. A failure is reported, never listed as deleted.
        try c.store.deleteAllHistoryJobs(alloc);
    } else {
        const job_id = try uidKey(params, alloc);
        _ = c.store.deleteItem(alloc, ns_history, job_id) catch |err| switch (err) {
            ds.Error.KeyNotFound, ds.Error.NamespaceNotFound => return unknownJob(params),
            else => return err,
        };
        try deleted.append(.{ .string = job_id });
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "deleted_jobs", .{ .array = deleted });
    return .{ .object = obj };
}

// --- Registration ---
//
// Endpoint mapping:
//   /server/history/list        GET only      → "server.history.list"
//   /server/history/totals      GET only      → "server.history.totals"
//   /server/history/reset_totals POST only    → "server.history.reset_totals"
//   /server/history/job         GET+DELETE    → multi-verb → "server.history.get_job"
//                                                              "server.history.delete_job"

pub fn registerHistory(reg: *Registry, ctx: *HistoryCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpointRaw(
        .{ .path = "/server/history/list", .methods = &.{.GET}, .off_core = true, .brief = true },
        c,
        handleList,
        handleListRaw,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/history/totals", .methods = &.{.GET} },
        c,
        handleTotals,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/history/reset_totals", .methods = &.{.POST} },
        c,
        handleResetTotals,
    );
    // GET + DELETE in one call → "server.history.get_job" and
    // "server.history.delete_job"; handleJobDispatch picks the verb from the
    // transport's `_method` param.
    try reg.registerEndpoint(
        .{ .path = "/server/history/job", .methods = &.{ .GET, .DELETE } },
        c,
        handleJobDispatch,
    );
}

// --- Tests ---

const testing = std.testing;

// ---- AuxField tracker ----

test "AuxStrategy parse rejects unknown names instead of silently using basic" {
    inline for (std.enums.values(AuxStrategy)) |strategy| {
        try testing.expectEqual(strategy, try AuxStrategy.parse(@tagName(strategy)));
    }
    try testing.expectError(error.InvalidAuxStrategy, AuxStrategy.parse("total"));
    try testing.expectError(error.InvalidAuxStrategy, AuxStrategy.parse(""));
}

test "fuzz AuxStrategy parse never panics on arbitrary names" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (AuxStrategy.parse(&buf)) |strategy| {
                try testing.expectEqualStrings(&buf, @tagName(strategy));
            } else |_| {}
        }
    }.run, .{});
}

test "AuxField: per-strategy job value" {
    var f: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .accumulate };
    f.record(10);
    f.record(5);
    f.record(20);
    try testing.expectEqual(@as(f64, 35), f.jobValue()); // accumulate (sum)
    f.strategy = .maximum;
    try testing.expectEqual(@as(f64, 20), f.jobValue());
    f.strategy = .minimum;
    try testing.expectEqual(@as(f64, 5), f.jobValue());
    f.strategy = .basic;
    try testing.expectEqual(@as(f64, 20), f.jobValue()); // last
    f.strategy = .average;
    try testing.expectEqual(@as(f64, 35.0 / 3.0), f.jobValue());
    f.strategy = .delta;
    try testing.expectEqual(@as(f64, 10), f.jobValue()); // last(20) - first(10)
    f.resetJob();
    try testing.expect(!f.has_value);
    try testing.expectEqual(@as(f64, 0), f.jobValue());
}

test "AuxField: total accumulation across jobs" {
    var acc: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .accumulate };
    acc.record(10);
    acc.accumulateTotal();
    acc.resetJob();
    acc.record(5);
    acc.accumulateTotal();
    try testing.expectEqual(@as(f64, 15), acc.total);

    var mx: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .maximum };
    mx.record(3);
    mx.accumulateTotal();
    mx.resetJob();
    mx.record(7);
    mx.accumulateTotal();
    mx.resetJob();
    mx.record(2);
    mx.accumulateTotal();
    try testing.expectEqual(@as(f64, 7), mx.total); // max across jobs
}

test "AuxField: non-finite readings are dropped like sensor measurements" {
    var f: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .maximum };
    f.record(std.math.nan(f64));
    f.record(std.math.inf(f64));
    f.record(-std.math.inf(f64));
    try testing.expect(!f.has_value);
    try testing.expectEqual(@as(?f64, null), f.latest);
    f.record(40);
    f.record(std.math.nan(f64));
    f.record(55);
    try testing.expectEqual(@as(f64, 55), f.jobValue());
    const before = f.sum;
    f.record(std.math.inf(f64));
    try testing.expectEqual(before, f.sum);
    try testing.expectEqual(@as(f64, 55), f.jobValue());
}

test "AuxField average stays finite on near-max readings" {
    var f: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .average };
    f.record(1e308);
    f.record(1e308);
    try testing.expectEqual(@as(f64, 1e308), f.jobValue());
    f.record(1e308);
    try testing.expectEqual(@as(f64, 1e308), f.jobValue());
    f.accumulateTotal();
    try testing.expect(std.math.isFinite(f.total));
}

test "history aux fields: non-finite values via recordAuxValue never reach totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job = .{ .id = 1 }, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("chamber", "max_temp", "temperature", "C", .maximum, .{});
    ctx.recordAuxValue("chamber", "temperature", std.math.nan(f64));
    ctx.recordAuxValue("chamber", "temperature", std.math.inf(f64));
    try testing.expect(!ctx.aux_fields.items[0].has_value);
    ctx.recordAuxValue("chamber", "temperature", 40);
    ctx.recordAuxValue("chamber", "temperature", std.math.nan(f64));
    ctx.recordAuxValue("chamber", "temperature", 55);
    const aux = try ctx.buildAuxData(a);
    try testing.expectEqual(@as(f64, 55), aux.items[0].object.get("value").?.float);
    ctx.accumulateAux();
    try testing.expectEqual(@as(f64, 55), ctx.aux_fields.items[0].total);
}

test "a [history_field] with exclude_paused ignores readings while the job is paused" {
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = undefined, .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("env", "peak", "value", null, .maximum, .{ .exclude_paused = true });
    try ctx.registerAuxFieldOptions("env", "peak_all", "value", null, .maximum, .{});
    ctx.recordAuxValue("env", "value", 10);
    ctx.onJobStateChanged(.paused, .empty, .empty);
    ctx.recordAuxValue("env", "value", 30);
    ctx.onJobStateChanged(.resumed, .empty, .empty);
    ctx.recordAuxValue("env", "value", 20);
    try testing.expectEqual(@as(f64, 20), ctx.aux_fields.items[0].jobValue());
    try testing.expectEqual(@as(f64, 30), ctx.aux_fields.items[1].jobValue());
}

test "sensor history trackers honor initial readings, pauses, collection and report flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("sensor env", "usage", "value", "g", .delta, .{ .sensor_config = true, .init_tracker = true, .exclude_paused = true, .description = "Material", .report_total = true, .report_maximum = true, .precision = 1 });
    try ctx.registerAuxFieldOptions("sensor env", "values", "value", null, .collect, .{ .sensor_config = true, .exclude_paused = true, .report_total = false });
    ctx.recordAuxValue("sensor env", "value", 10);
    ctx.resetAuxJob();
    ctx.current_job = .{ .id = 1 };
    ctx.recordAuxValue("sensor env", "value", 14);
    ctx.onJobStateChanged(@import("job_state.zig").JobEvent.paused, .empty, .empty);
    ctx.recordAuxValue("sensor env", "value", 30);
    ctx.onJobStateChanged(@import("job_state.zig").JobEvent.resumed, .empty, .empty);
    ctx.recordAuxValue("sensor env", "value", 33);
    const data = try ctx.buildAuxData(a);
    try testing.expectEqual(@as(f64, 7), data.items[0].object.get("value").?.float);
    try testing.expectEqualStrings("Material", data.items[0].object.get("description").?.string);
    const collection = data.items[1].object.get("value").?.array.items;
    try testing.expectEqual(@as(usize, 2), collection.len);
    try testing.expectEqual(@as(f64, 14), collection[0].float);
    try testing.expectEqual(@as(f64, 33), collection[1].float);
    ctx.accumulateAux();
    const totals = try ctx.buildAuxTotals(a);
    try testing.expectEqual(@as(usize, 1), totals.items.len);
    try testing.expectEqualStrings("usage", totals.items[0].object.get("field").?.string);
    try testing.expectEqual(@as(f64, 7), totals.items[0].object.get("maximum").?.float);
}

test "a job lists the spools it used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    ctx.recordSpool(3); // Without [spoolman] there is no field.
    try ctx.trackSpools(3);
    ctx.recordSpool(4); // Between jobs.
    // Active before the job, changed during it, removed at its end.
    const jobs = [_]struct { []const ?i64, []const u8 }{
        .{ &.{ 7, 4, null }, "[4,7]" },
        .{ &.{}, "[]" },
        .{ &.{ 5, 5 }, "[5]" },
        .{ &.{}, "[5]" },
    };
    for (jobs) |job| {
        ctx.resetAuxJob();
        ctx.current_job = .{ .id = 1 };
        for (job[0]) |id| ctx.recordSpool(id);
        ctx.current_job = null;
        const data = (try ctx.buildAuxData(a)).items;
        try testing.expectEqual(1, data.len);
        try testing.expectEqualStrings("Spool IDs used", data[0].object.get("description").?.string);
        try testing.expectEqualStrings(job[1], try std.json.Stringify.valueAlloc(a, data[0].object.get("value").?, .{}));
    }
    ctx.accumulateAux();
    try testing.expectEqual(0, (try ctx.buildAuxTotals(a)).items.len);
}

test "fuzz recordSpool: ids stay integers without repeats" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var mem = MemStore.init(arena.allocator());
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
            defer ctx.deinit();
            try ctx.trackSpools(null);
            ctx.current_job = .{ .id = 1 };
            defer ctx.current_job = null;
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (bytes) |b| ctx.recordSpool(if (b == 0) null else b % 8);
            const values = (try ctx.buildAuxData(arena.allocator())).items[0].object.get("value").?.array.items;
            try testing.expect(values.len <= 8);
            for (values, 0..) |v, i| for (values[0..i]) |other| try testing.expect(v.integer != other.integer);
        }
    }.run, .{});
}

test "sensor history precision rounds exact ties to even without losing the original binary value" {
    try testing.expectEqual(@as(f64, 2), auxRounded(2.5, 0));
    try testing.expectEqual(@as(f64, 4), auxRounded(3.5, 0));
    try testing.expectEqual(@as(f64, -2), auxRounded(-2.5, 0));
    try testing.expectEqual(@as(f64, 2.67), auxRounded(2.675, 2));
    try testing.expectEqual(@as(f64, 43.12), auxRounded(43.125, 2));
    try testing.expectEqual(@as(f64, 120), auxRounded(125, -1));
    try testing.expectEqual(@as(f64, 0), auxRounded(5e-324, 309));
    try testing.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(auxRounded(-1, -400))));
}

test "sensor history maximum starts from the first completed value even when negative" {
    var field = AuxField{ .provider = "sensor env", .name = "low", .field = "temp", .units = null, .strategy = .maximum, .options = .{ .sensor_config = true, .report_total = false, .report_maximum = true } };
    field.record(-10);
    field.accumulateTotal();
    try testing.expectEqual(@as(f64, -10), field.total_maximum);
    field.resetJob();
    field.record(-20);
    field.accumulateTotal();
    try testing.expectEqual(@as(f64, -10), field.total_maximum);
    // After reset_totals the flag is cleared like a fresh field, so a
    // negative first value seeds total_maximum instead of reporting 0.
    // Exercised through a real HistoryCtx so the flag reset itself is pinned.
    var hctx = HistoryCtx{ .clock_io = testing.io, .store = undefined, .bus = undefined, .io = null, .gpa = testing.allocator };
    try hctx.aux_fields.append(testing.allocator, field);
    defer hctx.aux_fields.deinit(testing.allocator);
    hctx.resetAuxTotals();
    field = hctx.aux_fields.items[0];
    try testing.expect(!field.seeded);
    try testing.expectEqual(@as(f64, 0), field.total_maximum);
    field.resetJob();
    field.record(-33);
    field.accumulateTotal();
    try testing.expectEqual(@as(f64, -33), field.total_maximum);
}

test "AuxField init_tracker with no reading yet does not fabricate 0" {
    var mx: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .maximum, .options = .{ .init_tracker = true } };
    mx.resetJob();
    try testing.expect(!mx.has_value);
    mx.record(-5);
    try testing.expectEqual(@as(f64, -5), mx.jobValue());
    var d: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .delta, .options = .{ .init_tracker = true } };
    d.resetJob();
    try testing.expect(!d.has_value);
    try testing.expectEqual(@as(?f64, null), d.delta_previous);
}

test "AuxField: minimum/maximum totals do not treat 0 as a sentinel" {
    var mn: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .minimum };
    mn.record(0);
    mn.accumulateTotal();
    mn.resetJob();
    mn.record(5);
    mn.accumulateTotal();
    try testing.expectEqual(@as(f64, 0), mn.total);
    mn.resetJob();
    mn.record(-3);
    mn.accumulateTotal();
    try testing.expectEqual(@as(f64, -3), mn.total);

    var mx: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .maximum };
    mx.record(-10);
    mx.accumulateTotal();
    mx.resetJob();
    mx.record(-20);
    mx.accumulateTotal();
    try testing.expectEqual(@as(f64, -10), mx.total);
    mx.resetJob();
    mx.record(-5);
    mx.accumulateTotal();
    try testing.expectEqual(@as(f64, -5), mx.total);

    var empty: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = .maximum };
    empty.accumulateTotal();
    try testing.expect(!empty.seeded);
    empty.record(-7);
    empty.accumulateTotal();
    try testing.expectEqual(@as(f64, -7), empty.total);
}

test "fuzz AuxField minimum/maximum totals track true cross-job extremes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [24]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            inline for (.{ AuxStrategy.minimum, AuxStrategy.maximum }) |strategy| {
                var f: AuxField = .{ .provider = "s", .name = "n", .field = "p", .units = null, .strategy = strategy };
                var expected: ?f64 = null;
                for (bytes) |b| {
                    if (b & 1 == 0) {
                        f.resetJob();
                        continue;
                    }
                    const value: f64 = @as(f64, @floatFromInt(@as(i32, b) - 128));
                    f.record(value);
                    f.accumulateTotal();
                    expected = if (expected) |e| if (strategy == .minimum) @min(e, value) else @max(e, value) else value;
                    try testing.expectEqual(expected.?, f.total);
                }
            }
        }
    }.run, .{});
}

test "fuzz configured sensor trackers produce bounded history values and totals" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job = .{ .id = 1 }, .gpa = testing.allocator };
            defer ctx.deinit();
            var bytes: [24]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const strategies = std.enums.values(AuxStrategy);
            try ctx.registerAuxFieldOptions("sensor env", "field", "value", null, strategies[bytes[0] % strategies.len], .{
                .sensor_config = true,
                .init_tracker = bytes[1] & 1 == 0,
                .exclude_paused = bytes[1] & 2 == 0,
                .report_total = bytes[1] & 4 == 0,
                .report_maximum = bytes[1] & 8 == 0,
                .precision = @as(i64, bytes[2] % 7) - 3,
            });
            for (bytes[3..]) |byte| {
                ctx.aux_paused = byte & 1 == 0;
                ctx.recordAuxValue("sensor env", "value", @floatFromInt(byte));
                if (byte & 2 == 0) ctx.resetAuxJob();
            }
            ctx.accumulateAux();
            const data = try ctx.buildAuxData(a);
            _ = try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = data }, .{});
            _ = try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = try ctx.buildAuxTotals(a) }, .{});
            try testing.expect(ctx.aux_fields.items[0].collected_count <= 100);
        }
    }.run, .{});
}

test "history aux fields: record → job auxiliary_data → totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(tio);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();

    try ctx.registerAuxFieldOptions("chamber", "max_temp", "temperature", "C", .maximum, .{});
    ctx.resetAuxJob();
    ctx.recordAuxValue("chamber", "temperature", 40);
    ctx.recordAuxValue("chamber", "temperature", 55);
    ctx.recordAuxValue("other", "x", 999); // no matching field → ignored

    const aux = try ctx.buildAuxData(a);
    try testing.expectEqual(@as(usize, 1), aux.items.len);
    const e = aux.items[0].object;
    try testing.expectEqualStrings("chamber", e.get("provider").?.string);
    try testing.expectEqualStrings("max_temp", e.get("name").?.string);
    try testing.expectEqual(@as(f64, 55), e.get("value").?.float);
    try testing.expectEqualStrings("C", e.get("units").?.string);

    ctx.accumulateAux();
    const totals = try ctx.buildAuxTotals(a);
    try testing.expectEqual(@as(usize, 1), totals.items.len);
    try testing.expectEqual(@as(f64, 55), totals.items[0].object.get("total").?.float);

    ctx.resetAuxTotals();
    try testing.expectEqual(@as(f64, 0), (try ctx.buildAuxTotals(a)).items[0].object.get("total").?.float);
}

test "history aux cross-job min/max keep 0 and negative extremes" {
    var f: AuxField = .{ .provider = "chamber", .name = "t", .field = "temperature", .units = "C", .strategy = .minimum };
    for ([_]f64{ 5, 0, 3 }) |v| {
        f.resetJob();
        f.record(v);
        f.accumulateTotal();
    }
    try testing.expectEqual(@as(f64, 0), f.total);
    var m: AuxField = .{ .provider = "chamber", .name = "t", .field = "temperature", .units = "C", .strategy = .maximum };
    for ([_]f64{ -10, -20 }) |v| {
        m.resetJob();
        m.record(v);
        m.accumulateTotal();
    }
    try testing.expectEqual(@as(f64, -10), m.total);
}

test "history auxiliary allocation failures preserve complete totals" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var seed = std.heap.ArenaAllocator.init(testing.allocator);
            defer seed.deinit();
            const a = seed.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            const initial = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"total_jobs\":9}", .{});
            try mem.dataStore().insertItem(a, ns_totals, totals_key, initial);
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
            defer ctx.deinit();
            try ctx.registerAuxFieldOptions("one", "reading", "temperature", "C", .accumulate, .{});
            try ctx.registerAuxFieldOptions("two", "reading", "temperature", null, .maximum, .{});
            ctx.recordAuxValue("one", "temperature", 3);
            ctx.recordAuxValue("two", "temperature", 8);
            ctx.accumulateAux();
            var request = std.heap.ArenaAllocator.init(alloc);
            defer request.deinit();
            const req = request.allocator();
            const data = try ctx.buildAuxData(req);
            try testing.expectEqual(@as(usize, 2), data.items.len);
            const totals = try handleTotals(@ptrCast(&ctx), .null, req);
            try testing.expectEqual(@as(usize, 2), totals.object.get("auxiliary_totals").?.array.items.len);
            const reset = handleResetTotals(@ptrCast(&ctx), .null, req) catch |err| {
                try testing.expectEqual(@as(i64, 9), (try mem.dataStore().getItem(a, ns_totals, totals_key)).?.object.get("total_jobs").?.integer);
                try testing.expectEqual(@as(f64, 3), ctx.aux_fields.items[0].total);
                return err;
            };
            try testing.expectEqual(@as(usize, 2), reset.object.get("last_auxiliary_totals").?.array.items.len);
            try testing.expectEqual(@as(f64, 0), ctx.aux_fields.items[0].total);
        }
    };
    var baseline = testing.FailingAllocator.init(testing.allocator, .{});
    try Case.run(baseline.allocator());
    for (0..baseline.alloc_index) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        Case.run(failing.allocator()) catch |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

// ---- In-memory store for tests ----

const MemStore = @import("../testutil/mem_store.zig").MemStore;

// Null NotifyBus stub for tests (no connections needed).
const NullCore = @import("../server/core.zig").Core;
const NullConns = @import("../server/connections.zig").Connections;

const mkParams = jv.parseParams;

fn insertJob(mem: *MemStore, alloc: std.mem.Allocator, key: []const u8, job_json: []const u8) !void {
    const v = try std.json.parseFromSlice(std.json.Value, alloc, job_json, .{});
    const ns = try mem.getOrCreateNs(ns_history);
    try ns.data.put(mem.alloc, try mem.alloc.dupe(u8, key), v.value);
}

// --- Unit tests ---

test "history pages retain only requested job metadata" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var seed = std.heap.ArenaAllocator.init(testing.allocator);
    defer seed.deinit();
    const a = seed.allocator();
    var payload: [4096]u8 = undefined;
    @memset(&payload, 'x');
    var metadata: std.json.ObjectMap = .empty;
    try metadata.put(a, "payload", .{ .string = &payload });
    var job: std.json.ObjectMap = .empty;
    try job.put(a, "filename", .{ .string = "bench.gcode" });
    try job.put(a, "metadata", .{ .object = metadata });
    for (1..201) |id| {
        var key: [16]u8 = undefined;
        try db.insertItem(a, ns_history, try std.mem.print(&key, "{X:0>6}", .{id}), .{ .object = job });
    }
    var bus: NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null };
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var response = std.heap.ArenaAllocator.init(tracked.allocator());
    defer response.deinit();
    const params = try mkParams(a, "{\"limit\":20}");
    const result = try handleList(&ctx, params, response.allocator());
    const jobs = result.object.get("jobs").?.array.items;
    try testing.expectEqual(@as(usize, 20), jobs.len);
    try testing.expectEqualStrings("0000C8", jobs[0].object.get("job_id").?.string);
    try testing.expectEqualStrings("0000B5", jobs[19].object.get("job_id").?.string);
    try testing.expectEqualStrings(&payload, jobs[19].object.get("metadata").?.object.get("payload").?.string);
    const retained = tracked.allocated_bytes - tracked.freed_bytes;
    try testing.expect(retained < 512 * 1024);
}

test "handleList: empty store returns count=0 jobs=[]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const result = try handleList(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(i64, 0), result.object.get("count").?.integer);
    try testing.expectEqual(@as(usize, 0), result.object.get("jobs").?.array.items.len);
}

test "handleList: returns jobs in desc order by default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\",\"start_time\":1.0,\"end_time\":2.0}");
    try insertJob(&mem, a, "000002", "{\"filename\":\"b.gcode\",\"status\":\"completed\",\"start_time\":3.0,\"end_time\":4.0}");

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const result = try handleList(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(i64, 2), result.object.get("count").?.integer);
    const jobs = result.object.get("jobs").?.array;
    // desc: 000002 first
    try testing.expectEqualStrings("000002", jobs.items[0].object.get("job_id").?.string);
    try testing.expectEqualStrings("000001", jobs.items[1].object.get("job_id").?.string);
}

test "handleList: limit and start params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\",\"start_time\":1.0,\"end_time\":2.0}");
    try insertJob(&mem, a, "000002", "{\"filename\":\"b.gcode\",\"status\":\"completed\",\"start_time\":3.0,\"end_time\":4.0}");
    try insertJob(&mem, a, "000003", "{\"filename\":\"c.gcode\",\"status\":\"completed\",\"start_time\":5.0,\"end_time\":6.0}");

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const p = try mkParams(a, "{\"limit\":1,\"start\":1,\"order\":\"asc\"}");
    const result = try handleList(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(i64, 1), result.object.get("count").?.integer);
    const jobs = result.object.get("jobs").?.array;
    try testing.expectEqualStrings("000002", jobs.items[0].object.get("job_id").?.string);
}

test "handleList: order uses Unicode upper without byte truncation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\",\"start_time\":1.0,\"end_time\":2.0}");
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    // U+017F LATIN SMALL LETTER LONG S uppercases to S in Python str.upper().
    const asc = try mkParams(a, "{\"order\":\"a\\u017fc\"}");
    _ = try handleList(@ptrCast(&ctx), asc, a);
    // Overlong tokens must not be byte-truncated into a valid one.
    const long = try mkParams(a, "{\"order\":\"ascxxxxxxxxx\"}");
    try testing.expectError(error.InvalidParams, handleList(@ptrCast(&ctx), long, a));
}

test "handleList: non-finite since/before are InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\",\"start_time\":1.0,\"end_time\":2.0}");
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    for ([_][]const u8{
        "{\"since\":\"nan\"}",
        "{\"since\":\"inf\"}",
        "{\"since\":\"-inf\"}",
        "{\"since\":1e400}",
        "{\"before\":\"nan\"}",
        "{\"before\":\"inf\"}",
        "{\"before\":\"-inf\"}",
        "{\"before\":1e400}",
    }) |params_text| {
        const p = try mkParams(a, params_text);
        try testing.expectError(error.InvalidParams, handleList(@ptrCast(&ctx), p, a));
    }
    // Finite bounds still filter.
    const p = try mkParams(a, "{\"since\":0.0,\"before\":3.0}");
    const result = try handleList(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(i64, 1), result.object.get("count").?.integer);
}

test "handleGetJob: retrieves stored job" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"test.gcode\",\"status\":\"completed\"}");

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const p = try mkParams(a, "{\"uid\":\"000001\"}");
    const result = try handleGetJob(@ptrCast(&ctx), p, a);
    const job = result.object.get("job").?.object;
    try testing.expectEqualStrings("000001", job.get("job_id").?.string);
    try testing.expectEqualStrings("test.gcode", job.get("filename").?.string);
    try testing.expect(job.get("exists") != null);
}

test "handleGetJob: missing uid → NotFound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const p = try mkParams(a, "{\"uid\":\"FFFFFF\"}");
    try testing.expectError(error.NotFound, handleGetJob(@ptrCast(&ctx), p, a));
}

test "handleDeleteJob: single uid removes job" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"x.gcode\",\"status\":\"completed\"}");

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const p = try mkParams(a, "{\"uid\":\"000001\"}");
    const result = try handleDeleteJob(@ptrCast(&ctx), p, a);
    const dj = result.object.get("deleted_jobs").?.array;
    try testing.expectEqual(@as(usize, 1), dj.items.len);
    try testing.expectEqualStrings("000001", dj.items[0].string);
}

test "handleDeleteJob: all=true clears all jobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\"}");
    try insertJob(&mem, a, "000002", "{\"filename\":\"b.gcode\",\"status\":\"completed\"}");

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const p = try mkParams(a, "{\"all\":true}");
    const result = try handleDeleteJob(@ptrCast(&ctx), p, a);
    const dj = result.object.get("deleted_jobs").?.array;
    try testing.expectEqual(@as(usize, 2), dj.items.len);
}

test "handleDeleteJob: deleting jobs sends no notification" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    for ([_][]const u8{ "000001", "000002" }) |uid|
        try insertJob(&mem, a, uid, "{\"filename\":\"a.gcode\",\"status\":\"completed\"}");
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    const Counter = struct {
        frames: usize = 0,
        fn write(raw: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.frames += 1;
        }
    };
    var counter: Counter = .{};
    conns.attachWriter(testing.io, try conns.add(testing.io, false), &counter, Counter.write);
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = testing.io };
    ctx.emitJob(a, "added", .null);
    try testing.expectEqual(@as(usize, 1), counter.frames);
    for ([_][]const u8{ "{\"uid\":\"000001\"}", "{\"all\":true}" }) |text| {
        const result = try handleDeleteJob(&ctx, try mkParams(a, text), a);
        try testing.expectEqual(@as(usize, 1), result.object.get("deleted_jobs").?.array.items.len);
    }
    try testing.expectEqual(@as(usize, 1), counter.frames);
}

test "handleTotals: returns base totals when none stored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const result = try handleTotals(@ptrCast(&ctx), .null, a);
    const jt = result.object.get("job_totals").?.object;
    // Empty store → every base total is present and zero; a presence-only
    // check would pass if a key were renamed or seeded with junk.
    try testing.expectEqual(base_totals_keys.len, jt.count());
    for (base_totals_keys) |k| {
        try testing.expectEqual(@as(f64, 0), jt.get(k).?.float);
    }
    try testing.expectEqual(@as(usize, 0), result.object.get("auxiliary_totals").?.array.items.len);
}

test "handleResetTotals: resets and returns last_totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    // Seed non-zero totals: reset must snapshot them as last_totals and
    // leave base (zero) totals behind, not merely return the keys.
    var seeded: std.json.ObjectMap = .empty;
    try seeded.put(a, "total_jobs", .{ .float = 7 });
    try seeded.put(a, "total_time", .{ .float = 123.5 });
    try mem.dataStore().insertItem(a, ns_totals, totals_key, .{ .object = seeded });
    const result = try handleResetTotals(@ptrCast(&ctx), .null, a);
    const last = result.object.get("last_totals").?.object;
    try testing.expectEqual(@as(f64, 7), last.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 123.5), last.get("total_time").?.float);
    try testing.expectEqual(@as(usize, 0), result.object.get("last_auxiliary_totals").?.array.items.len);
    const after = try handleTotals(@ptrCast(&ctx), .null, a);
    const jt = after.object.get("job_totals").?.object;
    for (base_totals_keys) |k| try testing.expectEqual(@as(f64, 0), jt.get(k).?.float);
}

test "handleResetTotals: a second reset reports the zeroed totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    defer ctx.deinit();
    var seeded: std.json.ObjectMap = .empty;
    try seeded.put(a, "total_jobs", .{ .float = 7 });
    try seeded.put(a, "total_time", .{ .float = 123.5 });
    try mem.dataStore().insertItem(a, ns_totals, totals_key, .{ .object = seeded });
    const first = try handleResetTotals(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(f64, 7), first.object.get("last_totals").?.object.get("total_jobs").?.float);
    const dup = try handleResetTotals(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(f64, 0), dup.object.get("last_totals").?.object.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 0), dup.object.get("last_totals").?.object.get("total_time").?.float);
    const after_dup = try loadTotals(&ctx, a);
    try testing.expectEqual(@as(f64, 0), after_dup.object.get("total_jobs").?.float);
    // A job finishes after the first reset: a fresh reset (new intent)
    // must still zero, reporting the since-accumulated totals.
    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "after_reset.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    var ps_done: std.json.ObjectMap = .empty;
    try ps_done.put(a, "filename", .{ .string = "after_reset.gcode" });
    try ps_done.put(a, "total_duration", .{ .float = 100.0 });
    try ps_done.put(a, "print_duration", .{ .float = 90.0 });
    try ps_done.put(a, "filament_used", .{ .float = 5.0 });
    ctx.onJobStateChanged(JobEvent.complete, ps_start, ps_done);
    const fresh = try handleResetTotals(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(f64, 1), fresh.object.get("last_totals").?.object.get("total_jobs").?.float);
    const after_fresh = try loadTotals(&ctx, a);
    try testing.expectEqual(@as(f64, 0), after_fresh.object.get("total_jobs").?.float);
}

test "handleResetTotals: refuses to reset while a job is in progress" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);

    // A job is active → reset must be rejected (Moonraker parity), leaving totals
    // untouched so the running job's accounting isn't corrupted.
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job = .{ .id = 7 } };
    try testing.expectError(error.PrinterBusy, handleResetTotals(@ptrCast(&ctx), .null, a));
}

test "registerHistory: wires expected routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    try registerHistory(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/history/list") != null);
    try testing.expect(reg.lookup(.GET, "/server/history/totals") != null);
    try testing.expect(reg.lookup(.POST, "/server/history/reset_totals") != null);
    try testing.expect(reg.lookup(.GET, "/server/history/job") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/history/job") != null);

    try testing.expect(d.methods.get("server.history.list") != null);
    try testing.expect(d.methods.get("server.history.totals") != null);
    try testing.expect(d.methods.get("server.history.reset_totals") != null);
    // Multi-verb /server/history/job derives get_job and delete_job
    try testing.expect(d.methods.get("server.history.get_job") != null);
    try testing.expect(d.methods.get("server.history.delete_job") != null);
}

// --- Live job tracking tests (onJobStateChanged → addJob / finishJob) ---

const JobEvent = @import("job_state.zig").JobEvent;

test "onJobStateChanged started: creates job, sets the current job, emits added" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "live_test.gcode" });

    ctx.onJobStateChanged(JobEvent.started, .empty, ps);

    // The current job should be set.
    try testing.expect(ctx.current_job != null);
    // The job should be stored in the history namespace.
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{ctx.current_job.?.id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    // The stored record must be the started job, not merely present in the
    // namespace: wrong filename/status here is what markInterruptedJobs and
    // handleList key off, and a swapped-field bug would pass a null check.
    try testing.expectEqualStrings("live_test.gcode", stored.?.object.get("filename").?.string);
    try testing.expectEqualStrings("in_progress", stored.?.object.get("status").?.string);
    // No end yet, so a `before` filter must not match it.
    try testing.expect(stored.?.object.get("end_time").? == .null);
    try testing.expect(!jobMatchesSinceBefore(stored.?, -1, 1e12));
    // Totals count finished jobs only.
    try testing.expect(try mem.dataStore().getItem(a, ns_totals, totals_key) == null);
}

test "a job records who started it, the next one does not inherit the user" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "a.gcode" });

    // Klipper's answer may come before or after the first printing status.
    ctx.setJobUser("alice");
    ctx.onJobStateChanged(.started, .empty, ps);
    ctx.onJobStateChanged(.complete, ps, ps);
    ctx.onJobStateChanged(.started, ps, ps);
    ctx.setJobUser("bob");
    ctx.onJobStateChanged(.cancelled, ps, ps);
    // A start that Klipper never printed is forgotten with the next event.
    ctx.setJobUser("carol");
    ctx.onJobStateChanged(.standby, ps, ps);
    ctx.onJobStateChanged(.started, ps, ps);
    ctx.onJobStateChanged(.@"error", ps, ps);
    for ([_][]const u8{ "alice", "bob", "No User" }, 1..) |user, id| {
        const job = (try mem.dataStore().getItem(a, ns_history, try jobKey(a, id))).?;
        try testing.expectEqualStrings(user, job.object.get("user").?.string);
    }
}

test "fuzz setJobUser: the last user holds" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = undefined, .bus = &bus, .io = null, .gpa = testing.allocator };
            defer ctx.deinit();
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            for (0..buf.len) |i| {
                const user: ?[]const u8 = if (buf[i] & 1 == 0) null else buf[0..i];
                ctx.setJobUser(user);
                try testing.expectEqual(user == null, ctx.job_user == null);
                if (user) |name| try testing.expectEqualStrings(name, ctx.job_user.?);
            }
        }
    }.run, .{});
}

test "onJobStateChanged complete: finishes job, clears the current job" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    // First start a job.
    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "live_test.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);

    const job_id = ctx.current_job.?.id;

    // Now complete it.
    var ps_done: std.json.ObjectMap = .empty;
    try ps_done.put(a, "filename", .{ .string = "live_test.gcode" });
    try ps_done.put(a, "total_duration", .{ .float = 3600.0 });
    try ps_done.put(a, "print_duration", .{ .float = 3500.0 });
    try ps_done.put(a, "filament_used", .{ .float = 42.5 });

    ctx.onJobStateChanged(JobEvent.complete, ps_start, ps_done);

    // The current job should be cleared.
    try testing.expect(ctx.current_job == null);

    // The stored job should have status "completed".
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(stored != null);
    try testing.expectEqualStrings("completed", stored.?.object.get("status").?.string);
    try testing.expect(stored.?.object.get("total_duration").?.float == 3600.0);
}

test "onJobStateChanged started when previous in-progress: cancels previous, starts new" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    // Start first job.
    var ps1: std.json.ObjectMap = .empty;
    try ps1.put(a, "filename", .{ .string = "first.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps1);
    const first_id = ctx.current_job.?.id;

    // Start second job. It should cancel the first.
    var ps2: std.json.ObjectMap = .empty;
    try ps2.put(a, "filename", .{ .string = "second.gcode" });
    ctx.onJobStateChanged(JobEvent.started, ps1, ps2);

    // First job should now be "cancelled".
    var id_buf1: [16]u8 = undefined;
    const id_str1 = try std.mem.print(&id_buf1, "{X:0>6}", .{first_id});
    const stored1 = try mem.dataStore().getItem(a, "history", id_str1);
    try testing.expect(stored1 != null);
    try testing.expectEqualStrings("cancelled", stored1.?.object.get("status").?.string);

    // Second job should be "in_progress" with a different job id.
    try testing.expect(ctx.current_job != null);
    try testing.expect(ctx.current_job.?.id != first_id);
}

test "onJobStateChanged error: finishes job with error status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "fail.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job.?.id;

    ctx.onJobStateChanged(JobEvent.@"error", ps, ps);

    try testing.expect(ctx.current_job == null);
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expectEqualStrings("error", stored.?.object.get("status").?.string);
}

test "onJobStateChanged paused/resumed: preserves the current job and toggles auxiliary tracking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "pauseme.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job.?.id;

    ctx.onJobStateChanged(JobEvent.paused, ps, ps);
    try testing.expect(ctx.current_job != null);
    try testing.expect(ctx.aux_paused);

    ctx.onJobStateChanged(JobEvent.resumed, ps, ps);
    try testing.expect(ctx.current_job != null);
    try testing.expect(!ctx.aux_paused);

    // Job is still in_progress.
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expectEqualStrings("in_progress", stored.?.object.get("status").?.string);
}

test "handleKlippyShutdown: finishes in-progress job as klippy_shutdown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job.?.id;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 300.0 });
    try last_ps.put(a, "print_duration", .{ .float = 250.0 });
    try last_ps.put(a, "filament_used", .{ .float = 12.5 });
    ctx.handleKlippyShutdown(last_ps);

    try testing.expect(ctx.current_job == null);
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(stored != null);
    try testing.expectEqualStrings("klippy_shutdown", stored.?.object.get("status").?.string);
    try testing.expectEqual(@as(f64, 300.0), stored.?.object.get("total_duration").?.float);
}

test "handleKlippyDisconnect: finishes in-progress job as klippy_disconnect" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job.?.id;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 150.0 });
    ctx.handleKlippyDisconnect(last_ps);

    try testing.expect(ctx.current_job == null);
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(stored != null);
    try testing.expectEqualStrings("klippy_disconnect", stored.?.object.get("status").?.string);
}

test "handleServerExit: finishes in-progress job as server_exit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job.?.id;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 500.0 });
    ctx.handleServerExit(last_ps);

    try testing.expect(ctx.current_job == null);
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(stored != null);
    try testing.expectEqualStrings("server_exit", stored.?.object.get("status").?.string);
}

test "finishJob is idempotent: a second finish does not double-count totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("chamber", "energy", "power", "W", .accumulate, .{});
    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "twice.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    ctx.recordAuxValue("chamber", "power", 10);
    var ps_done: std.json.ObjectMap = .empty;
    try ps_done.put(a, "filename", .{ .string = "twice.gcode" });
    try ps_done.put(a, "total_duration", .{ .float = 100.0 });
    try ps_done.put(a, "print_duration", .{ .float = 90.0 });
    try ps_done.put(a, "filament_used", .{ .float = 5.0 });
    ctx.onJobStateChanged(JobEvent.complete, ps_start, ps_done);
    ctx.onJobStateChanged(JobEvent.complete, ps_start, ps_done);
    ctx.handleKlippyShutdown(ps_done);
    const totals = try loadTotals(&ctx, a);
    try testing.expectEqual(@as(f64, 1), totals.object.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 100), totals.object.get("total_time").?.float);
    try testing.expectEqual(@as(f64, 90), totals.object.get("total_print_time").?.float);
    try testing.expectEqual(@as(f64, 5), totals.object.get("total_filament_used").?.float);
    try testing.expectEqual(@as(f64, 10), ctx.aux_fields.items[0].total);
}

test "restarting the paused file cancels the job and adds a new one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    var paused: std.json.ObjectMap = .empty;
    try paused.put(a, "filename", .{ .string = "twice.gcode" });
    try paused.put(a, "total_duration", .{ .float = 50.0 });
    ctx.onJobStateChanged(JobEvent.started, .empty, paused);
    ctx.onJobStateChanged(JobEvent.paused, paused, paused);
    var restarted: std.json.ObjectMap = .empty;
    try restarted.put(a, "filename", .{ .string = "twice.gcode" });
    try restarted.put(a, "total_duration", .{ .float = 0.0 });
    // JobStateCtx reports `started` only for a real restart.
    ctx.onJobStateChanged(JobEvent.started, paused, restarted);
    try testing.expectEqual(@as(u64, 2), ctx.current_job.?.id);
    const first = (try ctx.store.getItem(a, "history", "000001")).?.object;
    try testing.expectEqualStrings("cancelled", first.get("status").?.string);
    try testing.expectEqual(@as(f64, 50), first.get("total_duration").?.float);
    ctx.onJobStateChanged(JobEvent.complete, restarted, restarted);
    try testing.expectEqual(@as(f64, 2), (try loadTotals(&ctx, a)).object.get("total_jobs").?.float);
}

test "handleKlippyShutdown with no in-progress job is no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    const last_ps: std.json.ObjectMap = .empty;
    ctx.handleKlippyShutdown(last_ps);
    try testing.expect(ctx.current_job == null);
}

test "markInterruptedJobs: marks in_progress as interrupted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var job_obj: std.json.ObjectMap = .empty;
    try job_obj.put(a, "filename", .{ .string = "stale.gcode" });
    try job_obj.put(a, "status", .{ .string = "in_progress" });
    try job_obj.put(a, "start_time", .{ .float = 1000.0 });
    try job_obj.put(a, "end_time", .{ .float = 0.0 });
    try job_obj.put(a, "print_duration", .{ .float = 0.0 });
    try job_obj.put(a, "total_duration", .{ .float = 0.0 });
    try job_obj.put(a, "filament_used", .{ .float = 0.0 });
    try job_obj.put(a, "metadata", .{ .object = .empty });
    try job_obj.put(a, "auxiliary_data", .{ .array = .init(a) });
    try job_obj.put(a, "user", .{ .string = "" });
    try mem.dataStore().insertItem(a, "history", "000001", .{ .object = job_obj });

    var done_obj: std.json.ObjectMap = .empty;
    try done_obj.put(a, "filename", .{ .string = "done.gcode" });
    try done_obj.put(a, "status", .{ .string = "completed" });
    try done_obj.put(a, "start_time", .{ .float = 500.0 });
    try done_obj.put(a, "end_time", .{ .float = 1000.0 });
    try done_obj.put(a, "print_duration", .{ .float = 400.0 });
    try done_obj.put(a, "total_duration", .{ .float = 500.0 });
    try done_obj.put(a, "filament_used", .{ .float = 10.0 });
    try done_obj.put(a, "metadata", .{ .object = .empty });
    try done_obj.put(a, "auxiliary_data", .{ .array = .init(a) });
    try done_obj.put(a, "user", .{ .string = "" });
    try mem.dataStore().insertItem(a, "history", "000002", .{ .object = done_obj });

    try ctx.markInterruptedJobs();

    const stale = try mem.dataStore().getItem(a, "history", "000001");
    try testing.expect(stale != null);
    try testing.expectEqualStrings("interrupted", stale.?.object.get("status").?.string);

    const done = try mem.dataStore().getItem(a, "history", "000002");
    try testing.expect(done != null);
    try testing.expectEqualStrings("completed", done.?.object.get("status").?.string);
}

test "markInterruptedJobs: no in_progress jobs is no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    // A completed job must survive untouched, and no phantom job may appear.
    var done_obj: std.json.ObjectMap = .empty;
    try done_obj.put(a, "filename", .{ .string = "done.gcode" });
    try done_obj.put(a, "status", .{ .string = "completed" });
    try mem.dataStore().insertItem(a, "history", "000001", .{ .object = done_obj });

    try ctx.markInterruptedJobs();

    const done = (try mem.dataStore().getItem(a, "history", "000001")).?;
    try testing.expectEqualStrings("completed", done.object.get("status").?.string);
    try testing.expectEqualStrings("done.gcode", done.object.get("filename").?.string);
    try testing.expectEqual(@as(usize, 1), (try loadAllJobs(&ctx, a)).len);
}

test "a running job deleted or overwritten by a client is stored whole when it finishes" {
    for ([_][]const u8{ "{\"uid\":\"1\"}", "{\"all\":true}", "1", "{}" }, 0..) |text, i| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var mem = MemStore.init(a);
        defer mem.deinit();
        var bus: NotifyBus = undefined;
        var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
        defer ctx.deinit();
        ctx.onJobStateChanged(JobEvent.started, .empty, (try mkParams(a, "{\"filename\":\"a.gcode\",\"filament_used\":2}")).object);
        if (i > 1) {
            try mem.dataStore().insertItem(a, ns_history, "000001", try mkParams(a, text));
        } else {
            const result = try handleDeleteJob(&ctx, try mkParams(a, text), a);
            try testing.expectEqualStrings("000001", result.object.get("deleted_jobs").?.array.items[0].string);
        }
        ctx.onJobStateChanged(JobEvent.complete, .empty, (try mkParams(a, "{\"filename\":\"a.gcode\",\"total_duration\":5}")).object);
        try testing.expect(ctx.current_job == null);
        const job = (try mem.dataStore().getItem(a, ns_history, "000001")).?.object;
        try testing.expectEqualStrings("completed", job.get("status").?.string);
        try testing.expectEqual(@as(f64, 5), job.get("total_duration").?.float);
        try testing.expectEqual(@as(f64, 2), job.get("filament_used").?.float);
        try testing.expectEqual(@as(f64, 1), (try loadTotals(&ctx, a)).object.get("total_jobs").?.float);
    }
}

test "history refuses an exhausted job id without overwriting history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    try insertJob(&mem, a, "FFFFFFFFFFFFFFFF", "{\"filename\":\"last.gcode\"}");
    try testing.expectError(error.JobIdExhausted, ctx.addJob(.empty));
    try testing.expect(ctx.current_job == null);
    const jobs = try loadAllJobs(&ctx, a);
    try testing.expectEqual(@as(usize, 1), jobs.len);
    try testing.expectEqualStrings("last.gcode", jobs[0].val.object.get("filename").?.string);
}

test "fuzz history job id increment checks overflow" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
            const id = smith.valueRangeAtMostWithHash(u64, 0, std.math.maxInt(u64), 0);
            const key = try a.print("{X:0>6}", .{id});
            try insertJob(&mem, a, key, "{}");
            if (id == std.math.maxInt(u64)) {
                try testing.expectError(error.JobIdExhausted, ctx.nextJobId(a));
            } else {
                try testing.expectEqual(id + 1, try ctx.nextJobId(a));
            }
        }
    }.run, .{});
}

test "handleList: start applies only with a positive limit and is clamped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"start_time\":1.0,\"end_time\":2.0}");
    try insertJob(&mem, a, "000002", "{\"filename\":\"b.gcode\",\"start_time\":3.0,\"end_time\":4.0}");
    try insertJob(&mem, a, "000003", "{\"filename\":\"c.gcode\",\"start_time\":5.0,\"end_time\":6.0}");
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    const cases = [_]struct { params: []const u8, count: i64 }{
        .{ .params = "{\"limit\":0,\"start\":2}", .count = 3 },
        .{ .params = "{\"limit\":-1,\"start\":2}", .count = 3 },
        .{ .params = "{\"limit\":2,\"start\":5000000000}", .count = 0 },
        .{ .params = "{\"limit\":5000000000,\"start\":-3}", .count = 3 },
    };
    for (cases) |case| {
        const result = try handleList(@ptrCast(&ctx), try mkParams(a, case.params), a);
        try testing.expectEqual(case.count, result.object.get("count").?.integer);
    }
}

test "history handlers report store failures instead of empty results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\"}");
    const failing = struct {
        fn deleteItem(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key) ds.Error!std.json.Value {
            return ds.Error.BackendError;
        }
        fn getNamespace(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8) ds.Error!std.json.Value {
            return ds.Error.BackendError;
        }
        fn insertItem(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key, _: std.json.Value) ds.Error!void {
            return ds.Error.BackendError;
        }
    };
    var bus: NotifyBus = undefined;

    var no_delete = MemStore.vtable;
    no_delete.deleteItem = failing.deleteItem;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = .{ .ctx = &mem, .vtable = &no_delete }, .bus = &bus, .io = null };
    try testing.expectError(ds.Error.BackendError, handleDeleteJob(@ptrCast(&ctx), try mkParams(a, "{\"all\":true}"), a));

    var no_read = MemStore.vtable;
    no_read.getNamespace = failing.getNamespace;
    no_read.getHistoryPage = struct {
        fn page(_: *anyopaque, _: std.mem.Allocator, _: ds.HistoryPage) ds.Error!?[]ds.HistoryJob {
            return ds.Error.BackendError;
        }
    }.page;
    ctx.store = .{ .ctx = &mem, .vtable = &no_read };
    try testing.expectError(ds.Error.BackendError, handleList(@ptrCast(&ctx), .null, a));
    // A new job must not reuse an id while the existing ids are unreadable.
    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "b.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    try testing.expect(ctx.current_job == null);
    try testing.expectEqualStrings("a.gcode", (try mem.dataStore().getItem(a, ns_history, "000001")).?.object.get("filename").?.string);

    var no_write = MemStore.vtable;
    no_write.insertItem = failing.insertItem;
    ctx.store = .{ .ctx = &mem, .vtable = &no_write };
    try testing.expectError(ds.Error.BackendError, handleResetTotals(@ptrCast(&ctx), .null, a));
}

test "prepJob: exists reports whether the gcode file is present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"here.gcode\"}");
    try insertJob(&mem, a, "000002", "{\"filename\":\"gone.gcode\"}");
    try insertJob(&mem, a, "000003", "{\"filename\":\"here.gcode\",\"metadata\":{\"modified\":7.5}}");
    try insertJob(&mem, a, "000004", "{\"filename\":\"here.gcode\",\"metadata\":{\"modified\":8}}");
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .files = TestFiles.files(&mem) };
    const result = try handleList(@ptrCast(&ctx), try mkParams(a, "{\"order\":\"asc\"}"), a);
    const jobs = result.object.get("jobs").?.array.items;
    try testing.expect(jobs[0].object.get("exists").?.bool);
    try testing.expect(!jobs[1].object.get("exists").?.bool);
    // The job printed another version of the file.
    try testing.expect(jobs[2].object.get("exists").?.bool);
    try testing.expect(!jobs[3].object.get("exists").?.bool);
}

/// One gcode file, `here.gcode`, modified at 7.5.
const TestFiles = struct {
    var unread = false;

    fn files(ctx: *anyopaque) HistoryCtx.Files {
        return .{ .ctx = ctx, .modified = modified, .metadata = metadata };
    }
    fn modified(_: *anyopaque, name: []const u8) ?f64 {
        return if (std.mem.eql(u8, name, "here.gcode")) 7.5 else null;
    }
    fn metadata(ctx: *anyopaque, a: std.mem.Allocator, name: []const u8) ?std.json.Value {
        if (unread or modified(ctx, name) == null) return null;
        return mkParams(a, "{\"filename\":\"here.gcode\",\"modified\":7.5,\"size\":3,\"print_start_time\":null,\"job_id\":null,\"slicer\":\"S\"}") catch null;
    }
};

test "a job stores its file's metadata and the file remembers its last job" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator, .files = TestFiles.files(&db) };
    defer ctx.deinit();
    const here = (try mkParams(a, "{\"filename\":\"here.gcode\"}")).object;
    try testing.expect(try ctx.fileJob(a, "here.gcode", 7.5) == null);
    for ([_][]const u8{ "000001", "000002" }) |id| {
        ctx.onJobStateChanged(JobEvent.started, .empty, here);
        const last = (try ctx.fileJob(a, "here.gcode", 7.5)).?;
        try testing.expectEqualStrings(id, last.job_id);
        try testing.expectEqual(ctx.current_job.?.start_time, last.start_time);
        // The second job ends while the file's metadata cannot be looked up.
        TestFiles.unread = std.mem.eql(u8, id, "000002");
        defer TestFiles.unread = false;
        ctx.onJobStateChanged(JobEvent.complete, here, here);
        const job = (try db.getItem(a, ns_history, id)).?.object;
        try testing.expectEqualStrings("{\"modified\":7.5,\"size\":3,\"slicer\":\"S\"}", try std.json.Stringify.valueAlloc(a, job.get("metadata").?, .{}));
    }
    // A changed file has not been printed yet.
    try testing.expect(try ctx.fileJob(a, "here.gcode", 8) == null);
    try testing.expect(try ctx.fileJob(a, "", 7.5) == null);
    ctx.onJobStateChanged(JobEvent.started, .empty, (try mkParams(a, "{\"filename\":\"gone.gcode\"}")).object);
    try testing.expectEqual(@as(usize, 0), (try db.getItem(a, ns_history, "000003")).?.object.get("metadata").?.object.count());
}

test "fuzz fileJob: arbitrary stored metadata never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
            const values = [_]std.json.Value{ .null, .{ .integer = 7 }, .{ .float = 7.5 }, .{ .string = "000001" }, .{ .bool = true } };
            var record: std.json.ObjectMap = .empty;
            var expected = true;
            for ([_][]const u8{ "modified", "print_start_time", "job_id" }, 0..) |name, i| {
                const pick = smith.valueRangeAtMostWithHash(u8, 0, values.len, @intCast(i));
                if (pick < values.len) try record.put(a, name, values[pick]);
                expected = expected and switch (i) {
                    0 => pick == 2,
                    1 => pick == 1 or pick == 2,
                    else => pick == 3,
                };
            }
            try mem.dataStore().insertItem(a, ns_file_metadata, ds.Key{ .segments = &.{"x.gcode"} }, .{ .object = record });
            try testing.expectEqual(expected, (try ctx.fileJob(a, "x.gcode", 7.5)) != null);
        }
    }.run, .{});
}

test "auxiliary totals continue after a restart and keep fields that are not configured" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    // Totals of a migrated Moonraker database.
    try db.execSql(
        \\CREATE TABLE job_totals (provider TEXT, field TEXT, maximum REAL, total REAL, instance_id TEXT);
        \\INSERT INTO job_totals VALUES ('history','total_jobs',NULL,3,'default'), ('sensor env','peak',50,NULL,'default'), ('sensor gone','use',NULL,4,'default');
    );
    var bus: NotifyBus = undefined;
    for ([_]f64{ 60, 55 }, [_][]const u8{ "50", "60" }) |reading, before| {
        var ctx = HistoryCtx{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
        defer ctx.deinit();
        try ctx.registerAuxFieldOptions("sensor env", "peak", "temp", null, .maximum, .{ .sensor_config = true, .report_total = false, .report_maximum = true });
        try ctx.restoreAuxTotals();
        try testing.expectEqualStrings(try a.print("[{{\"provider\":\"sensor env\",\"field\":\"peak\",\"maximum\":{s},\"total\":null}}]", .{before}), try std.json.Stringify.valueAlloc(a, std.json.Value{ .array = try ctx.buildAuxTotals(a) }, .{}));
        ctx.onJobStateChanged(JobEvent.started, .empty, .empty);
        ctx.recordAuxValue("sensor env", "temp", reading);
        ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
        try testing.expectEqual(@as(f64, 60), ctx.aux_fields.items[0].total_maximum);
    }
    const stored = (try db.getItem(a, ns_totals, aux_totals_key)).?.array.items;
    try testing.expectEqual(@as(usize, 2), stored.len);
    try testing.expectEqualStrings("sensor gone", stored[1].object.get("provider").?.string);
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("sensor env", "peak", "temp", null, .maximum, .{ .sensor_config = true, .report_total = false, .report_maximum = true });
    _ = try handleResetTotals(&ctx, .null, a);
    var restarted = HistoryCtx{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer restarted.deinit();
    try restarted.registerAuxFieldOptions("sensor env", "peak", "temp", null, .maximum, .{ .sensor_config = true, .report_total = false, .report_maximum = true });
    try restarted.restoreAuxTotals();
    // The totals of the field that is not configured are gone.
    for ([_]std.json.Value{ (try db.getItem(a, ns_totals, aux_totals_key)).?, .{ .array = try ctx.buildAuxTotals(a) }, .{ .array = try restarted.buildAuxTotals(a) } }) |totals|
        try testing.expectEqualStrings("[{\"provider\":\"sensor env\",\"field\":\"peak\",\"maximum\":0,\"total\":null}]", try std.json.Stringify.valueAlloc(a, totals, .{}));
}

test "auxiliary totals that cannot be read are not overwritten" {
    const Flaky = struct {
        var target: DataStore = undefined;
        var failures: usize = undefined;
        fn getItem(ctx: *anyopaque, a: std.mem.Allocator, ns: [:0]const u8, key: ds.Key) ds.Error!?std.json.Value {
            if (failures > 0 and key == .dotted and std.mem.eql(u8, key.dotted, aux_totals_key)) {
                failures -= 1;
                return error.BackendError;
            }
            return target.vtable.getItem(ctx, a, ns, key);
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The read at startup fails, then also those after the first job, or all.
    for ([_]usize{ 1, 2, 9 }, [_][3]f64{ .{ 106, 113, 113 }, .{ 100, 113, 113 }, .{ 100, 100, 113 } }) |failures, stored| {
        var db = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
        defer db.deinit();
        Flaky.target = db.dataStore();
        Flaky.failures = failures;
        var vtable = Flaky.target.vtable.*;
        vtable.getItem = Flaky.getItem;
        try db.insertItem(a, ns_totals, aux_totals_key, try mkParams(a, "[{\"provider\":\"sensor env\",\"field\":\"use\",\"maximum\":70,\"total\":50},{\"provider\":\"sensor env\",\"field\":\"use\",\"maximum\":60,\"total\":100}]"));
        var bus: NotifyBus = undefined;
        var ctx = HistoryCtx{ .clock_io = testing.io, .store = .{ .ctx = Flaky.target.ctx, .vtable = &vtable }, .bus = &bus, .io = null, .gpa = testing.allocator };
        defer ctx.deinit();
        try ctx.registerAuxFieldOptions("sensor env", "use", "use", null, .accumulate, .{ .sensor_config = true, .report_total = true, .report_maximum = true });
        try testing.expectError(error.BackendError, ctx.restoreAuxTotals());
        for ([_]f64{ 6, 7 }, stored[0..2], 1..) |reading, total, jobs| {
            ctx.onJobStateChanged(JobEvent.started, .empty, .empty);
            ctx.recordAuxValue("sensor env", "use", reading);
            ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
            const item = (try db.getItem(a, ns_totals, aux_totals_key)).?.array.getLast().object;
            try testing.expectEqual(total, statNumber(item, "total"));
            try testing.expectEqual(60, statNumber(item, "maximum"));
            // The job totals do not depend on the auxiliary ones.
            try testing.expectEqual(@as(f64, @floatFromInt(jobs)), statNumber((try db.getItem(a, ns_totals, totals_key)).?.object, "total_jobs"));
        }
        if (Flaky.failures > 0) try testing.expectError(error.BackendError, handleTotals(&ctx, .null, a));
        Flaky.failures = 0;
        const totals = (try handleTotals(&ctx, .null, a)).object.get("auxiliary_totals").?.array.items[0].object;
        try testing.expectEqual(stored[2], statNumber(totals, "total"));
    }
}

test "a totals reset that cannot be stored whole changes neither total" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("sensor env", "use", "use", null, .accumulate, .{ .sensor_config = true, .report_total = true });
    ctx.onJobStateChanged(JobEvent.started, .empty, .empty);
    ctx.recordAuxValue("sensor env", "use", 4);
    ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
    const before = try std.json.Stringify.valueAlloc(a, try db.getNamespace(a, ns_totals), .{});
    for ([_][]const u8{ totals_key, aux_totals_key }) |refused| {
        try db.execSql(try a.printSentinel("CREATE TRIGGER refuse BEFORE UPDATE ON namespace_store WHEN new.key='{s}' BEGIN SELECT RAISE(ABORT, 'refused'); END", .{refused}, 0));
        try testing.expectError(ds.Error.BackendError, handleResetTotals(&ctx, .null, a));
        try testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, try db.getNamespace(a, ns_totals), .{}));
        try testing.expectEqual(@as(f64, 4), ctx.aux_fields.items[0].total);
        try db.execSql("DROP TRIGGER refuse");
    }
}

test "prepJob preserves arbitrary fields and leaves its source unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
    const source = try mkParams(a, "{\"instance_id\":\"default\",\"job_id\":\"old\",\"exists\":true,\"filename\":\"missing.gcode\",\"metadata\":{\"custom\":42},\"end_time\":null}");
    const result = try prepJob(&ctx, a, source, "000123");
    try testing.expect(!result.object.contains("instance_id"));
    try testing.expectEqualStrings("000123", result.object.get("job_id").?.string);
    try testing.expect(!result.object.get("exists").?.bool);
    try testing.expectEqual(@as(i64, 42), result.object.get("metadata").?.object.get("custom").?.integer);
    try testing.expect(result.object.get("end_time").? == .null);
    try testing.expect(source.object.contains("instance_id"));
    try testing.expectEqualStrings("old", source.object.get("job_id").?.string);
    try testing.expect(source.object.get("exists").?.bool);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn prepare(allocator: std.mem.Allocator, context: *HistoryCtx, value: std.json.Value) !void {
            var request_arena = std.heap.ArenaAllocator.init(allocator);
            defer request_arena.deinit();
            _ = try prepJob(context, request_arena.allocator(), value, "000123");
        }
    }.prepare, .{ &ctx, source });
}

test "fuzz prepJob retains every extra field across map capacities" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };
            var source: std.json.ObjectMap = .empty;
            const count = smith.valueRangeAtMostWithHash(u8, 0, 40, 0);
            for (0..count) |index| try source.put(a, try a.print("extra{d}", .{index}), .{ .integer = @intCast(index) });
            try source.put(a, "instance_id", .{ .string = "default" });
            const result = try prepJob(&ctx, a, .{ .object = source }, "000123");
            try testing.expectEqual(@as(usize, count) + 2, result.object.count());
            var it = source.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "instance_id")) continue;
                try testing.expectEqual(entry.value_ptr.integer, result.object.get(entry.key_ptr.*).?.integer);
            }
        }
    }.run, .{});
}

test "finishJob stats guard: discards stats with wrong filename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "original.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    const job_id = ctx.current_job.?.id;

    var wrong_ps: std.json.ObjectMap = .empty;
    try wrong_ps.put(a, "filename", .{ .string = "different.gcode" });
    try wrong_ps.put(a, "total_duration", .{ .float = 999.0 });
    try wrong_ps.put(a, "print_duration", .{ .float = 888.0 });
    try wrong_ps.put(a, "filament_used", .{ .float = 777.0 });
    ctx.onJobStateChanged(JobEvent.complete, wrong_ps, wrong_ps);

    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(stored != null);
    try testing.expectEqualStrings("original.gcode", stored.?.object.get("filename").?.string);
    try testing.expectEqual(@as(f64, 0.0), stored.?.object.get("total_duration").?.float);
    try testing.expectEqual(@as(f64, 0.0), stored.?.object.get("print_duration").?.float);
    try testing.expectEqual(@as(f64, 0.0), stored.?.object.get("filament_used").?.float);
}

test "finishJob stats guard: discards stats when total_duration went backwards" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "print.gcode" });
    try ps_start.put(a, "total_duration", .{ .float = 500.0 });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    const job_id = ctx.current_job.?.id;

    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});

    // Finish with stats that have lower total_duration (reset).
    var reset_ps: std.json.ObjectMap = .empty;
    try reset_ps.put(a, "filename", .{ .string = "print.gcode" });
    try reset_ps.put(a, "total_duration", .{ .float = 100.0 });
    try reset_ps.put(a, "print_duration", .{ .float = 90.0 });
    ctx.onJobStateChanged(JobEvent.complete, reset_ps, reset_ps);

    const final_stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(final_stored != null);
    // Moonraker then keeps what the job already recorded.
    try testing.expectEqual(@as(f64, 500.0), final_stored.?.object.get("total_duration").?.float);
    try testing.expectEqual(@as(f64, 0.0), final_stored.?.object.get("print_duration").?.float);
}

test "fuzz handleKlippyShutdown/Disconnect/ServerExit: never panics" {
    const Runner = struct {
        fn run() void {
            var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var ps: std.json.ObjectMap = .empty;
            ps.put(a, "filename", .{ .string = "fuzz.gcode" }) catch {};
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);

            var stats: std.json.ObjectMap = .empty;
            stats.put(a, "filename", .{ .string = "fuzz.gcode" }) catch {};

            ctx.handleKlippyShutdown(stats);
            ctx.clearCurrentJob();

            // Restart and try disconnect.
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);
            ctx.handleKlippyDisconnect(stats);
            ctx.clearCurrentJob();

            // Restart and try server exit.
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);
            ctx.handleServerExit(stats);
            ctx.clearCurrentJob();

            // markInterruptedJobs on empty store should not panic.
            ctx.markInterruptedJobs() catch {};
        }
    }.run;
    Runner();
}

// ---------------------------------------------------------------------------
// Fuzz tests

test "fuzz onJobStateChanged: never panics on arbitrary state transitions" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            const events = [_]JobEvent{ .standby, .started, .paused, .resumed, .complete, .@"error", .cancelled, .other };
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const event = events[buf[0] % events.len];

            var ps: std.json.ObjectMap = .empty;
            try ps.put(a, "filename", .{ .string = "fuzz.gcode" });
            if (buf[1] & 1 == 0) {
                try ps.put(a, "total_duration", .{ .float = @as(f64, @floatFromInt(buf[2])) });
            }
            if (buf[3] & 1 == 0) {
                try ps.put(a, "print_duration", .{ .float = @as(f64, @floatFromInt(buf[4])) });
            }
            if (buf[5] & 1 == 0) {
                try ps.put(a, "filament_used", .{ .float = @as(f64, @floatFromInt(buf[6])) });
            }

            ctx.onJobStateChanged(event, .empty, ps);
        }
    }.run, .{});
}

// --- Fuzz tests (handlers) ---

test "fuzz handleList: never panics on arbitrary params" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"limit\":10,\"start\":0,\"order\":\"asc\"}",
                "{\"limit\":0,\"order\":\"DESC\"}",
                "{\"since\":100.0,\"before\":200.0}",
                "{\"order\":\"invalid\"}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleList(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleGetJob: never panics on arbitrary params" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{ "null", "{}", "{\"uid\":\"000001\"}", "{\"uid\":\"ZZZZZZ\"}" };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleGetJob(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleDeleteJob: never panics on arbitrary params" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\"}");
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{ "null", "{}", "{\"uid\":\"000001\"}", "{\"all\":true}", "{\"uid\":\"XXXXXX\"}" };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleDeleteJob(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleTotals: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = handleTotals(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleResetTotals: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = handleResetTotals(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleJobDispatch: never panics on arbitrary method" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"completed\"}");
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"method\":\"list\"}",
                "{\"method\":\"get_job\"}",
                "{\"method\":\"delete_job\"}",
                "{\"method\":\"totals\"}",
                "{\"method\":\"reset_totals\"}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleJobDispatch(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz markInterruptedJobs: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            // Optionally insert in-progress jobs.
            if (buf[0] & 3 == 0) {
                try insertJob(&mem, a, "000001", "{\"filename\":\"a.gcode\",\"status\":\"in_progress\"}");
            }
            if (buf[1] & 3 == 0) {
                try insertJob(&mem, a, "000002", "{\"filename\":\"b.gcode\",\"status\":\"in_progress\"}");
            }
            if (buf[2] & 3 == 0) {
                try insertJob(&mem, a, "000003", "{\"filename\":\"c.gcode\",\"status\":\"completed\"}");
            }
            ctx.markInterruptedJobs() catch {};
        }
    }.run, .{});
}

test "auxiliary field registration cleans up every allocation failure" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn register(alloc: std.mem.Allocator, store: DataStore) !void {
            var bus: NotifyBus = undefined;
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .gpa = alloc, .store = store, .bus = &bus, .io = null };
            defer ctx.deinit();
            try ctx.registerAuxFieldOptions("sensor", "weight", "value", "g", .average, .{});
        }
    }.register, .{db.dataStore()});
}

// --- SqliteStore-backed history paging tests ---
// Moved from store/sqlite_store.zig: store must not import components, and
// these tests drive handleList over a real store, so they belong with the
// consumer. The job_history fixture mirrors store's createJobHistory.

/// Moonraker job_history schema with rows 1, 2 and a foreign negative id.
fn createJobHistory(s: *sqlite_store.SqliteStore) !void {
    try s.execSql(
        \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
        \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
        \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
        \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
        \\INSERT INTO job_history VALUES
        \\ (1,'me','a.gcode','completed',100.0,200.0,90.0,100.0,42.5,'{"layers":3}','[]','default'),
        \\ (2,'me','b.gcode','cancelled',300.0,350.0,40.0,50.0,10.0,NULL,'[]','default'),
        \\ (-5,'me','c.gcode','completed',1.0,2.0,1.0,1.0,0.0,NULL,'[]','default');
    );
}

test "SqliteStore history pages preserve namespace ordering overrides and filters" {
    var s = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try json.parseFromSliceLeaky(json.Value, a, "{\"filename\":\"override.gcode\",\"metadata\":{},\"start_time\":250,\"end_time\":300}", .{});
    var bus: @import("../server/notify.zig").NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null };
    var fallback_vtable = sqlite_store.SqliteStore.vtable;
    fallback_vtable.getHistoryPage = null;
    var fallback = ctx;
    fallback.store.vtable = &fallback_vtable;
    for (0..2) |phase| {
        if (phase == 1) {
            try s.insertItem(a, "history", "000001", value);
            try s.insertItem(a, "history", "000003", value);
        }
        for ([_][]const u8{
            "{}",                                          "{\"limit\":1,\"order\":\"asc\"}", "{\"limit\":1,\"start\":1}",
            "{\"limit\":1,\"start\":-20}",                 "{\"limit\":0,\"start\":1}",       "{\"limit\":-1,\"start\":1}",
            "{\"since\":100}",                             "{\"before\":350}",                "{\"since\":0,\"before\":400,\"order\":\"asc\"}",
            "{\"limit\":1,\"start\":9223372036854775807}",
        }) |input| {
            const params = try json.parseFromSliceLeaky(json.Value, a, input, .{});
            const expected = try handleList(&fallback, params, a);
            const actual = try handleList(&ctx, params, a);
            try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, expected, .{}), try json.Stringify.valueAlloc(a, actual, .{}));
        }
    }
    try s.insertItem(a, "history", "3", value);
    try testing.expect((try s.getHistoryPage(a, .{ .limit = 20, .start = 0, .ascending = false })) == null);
    try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, try handleList(&fallback, .null, a), .{}), try json.Stringify.valueAlloc(a, try handleList(&ctx, .null, a), .{}));
    _ = try s.deleteItem(a, "history", "3");
    try s.insertItem(a, "history", "000004", .null);
    try testing.expect((try s.getHistoryPage(a, .{ .limit = 20, .start = 0, .ascending = false })) == null);
    try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, try handleList(&fallback, .null, a), .{}), try json.Stringify.valueAlloc(a, try handleList(&ctx, .null, a), .{}));
    try s.execSql("INSERT INTO namespace_store VALUES ('history','000005',x'7b00');");
    try testing.expectError(ds.Error.BackendError, handleList(&ctx, .null, a));
}

test "handleList: filtered paged window matches fallback and bounds decode" {
    var s = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    // 10000 migrated rows, all start_time=100: since=50 matches every row,
    // so a limit=1 filtered request must stop at the first chunk instead
    // of decoding the whole history (the fallback allocates megabytes).
    try s.execSql(
        \\DELETE FROM job_history;
        \\WITH RECURSIVE ids(id) AS (SELECT 1 UNION ALL SELECT id+1 FROM ids WHERE id<10000)
        \\INSERT INTO job_history SELECT id,'me','fixture.gcode','completed',100.0,200.0,
        \\ 90.0,100.0,42.5,'{"layers":3}','[]','default' FROM ids;
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bus: @import("../server/notify.zig").NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null };
    var fallback_vtable = sqlite_store.SqliteStore.vtable;
    fallback_vtable.getHistoryPage = null;
    var fallback = ctx;
    fallback.store.vtable = &fallback_vtable;
    for ([_][]const u8{
        "{\"since\":50,\"limit\":1}",
        "{\"since\":50,\"limit\":3,\"start\":2}",
        "{\"since\":50,\"limit\":2,\"order\":\"asc\"}",
        "{\"since\":50,\"before\":250,\"limit\":2,\"start\":1,\"order\":\"asc\"}",
        "{\"before\":150,\"limit\":5}",
        "{\"since\":150,\"limit\":5}",
    }) |input| {
        const params = try json.parseFromSliceLeaky(json.Value, a, input, .{});
        const expected = try handleList(&fallback, params, a);
        const actual = try handleList(&ctx, params, a);
        try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, expected, .{}), try json.Stringify.valueAlloc(a, actual, .{}));
    }
    // Bounded decode: one chunk (256 rows max) for limit=1, far below the
    // full-namespace fallback over 10000 rows.
    var params_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer params_arena.deinit();
    const params = try json.parseFromSliceLeaky(json.Value, params_arena.allocator(), "{\"since\":50,\"limit\":1}", .{});
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var request = std.heap.ArenaAllocator.init(tracked.allocator());
    defer request.deinit();
    const result = try handleList(&ctx, params, request.allocator());
    try testing.expectEqual(@as(i64, 1), result.object.get("count").?.integer);
    try testing.expect(tracked.allocated_bytes < 512 * 1024);
}

test "SqliteStore migrated history pages allocate only selected jobs" {
    var s = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.execSql(
        \\DELETE FROM job_history;
        \\WITH RECURSIVE ids(id) AS (SELECT 1 UNION ALL SELECT id+1 FROM ids WHERE id<10000)
        \\INSERT INTO job_history SELECT id,'me','fixture.gcode','completed',100.0,NULL,
        \\ 90.0,100.0,42.5,'{"layers":3}','[]','default' FROM ids;
    );
    var params_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer params_arena.deinit();
    const params = try json.parseFromSliceLeaky(json.Value, params_arena.allocator(), "{\"limit\":1}", .{});
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var request = std.heap.ArenaAllocator.init(tracked.allocator());
    defer request.deinit();
    var bus: @import("../server/notify.zig").NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null };
    const result = try handleList(&ctx, params, request.allocator());
    try testing.expectEqual(@as(i64, 1), result.object.get("count").?.integer);
    const job = result.object.get("jobs").?.array.items[0];
    try testing.expectEqualStrings("002710", job.object.get("job_id").?.string);
    try testing.expectEqualStrings("fixture.gcode", job.object.get("filename").?.string);
    try testing.expect(job.object.get("end_time").? == .null);
    try testing.expect(tracked.allocated_bytes < 64 * 1024);
}

test "SqliteStore history preserves nullable end times" {
    var s = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bus: @import("../server/notify.zig").NotifyBus = undefined;
    var ctx: @import("history.zig").HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null };
    const before = try json.parseFromSliceLeaky(json.Value, a, "{\"before\":350,\"limit\":0}", .{});
    for ([_]struct { sql: []const u8, expected: json.Value }{
        .{ .sql = "NULL", .expected = .null },
        .{ .sql = "0.0", .expected = .{ .float = 0 } },
        .{ .sql = "350.25", .expected = .{ .float = 350.25 } },
    }) |case| {
        try s.execSql(try a.printSentinel("UPDATE job_history SET end_time={s} WHERE job_id=2", .{case.sql}, 0));
        const direct = (try s.getItem(a, "history", "000002")).?.object.get("end_time").?;
        const namespace = (try s.getNamespace(a, "history")).object.get("000002").?.object.get("end_time").?;
        const page = (try s.getHistoryPage(a, .{ .limit = 1, .start = 0, .ascending = false })).?[0].val.object.get("end_time").?;
        for ([_]json.Value{ direct, namespace, page }) |actual| {
            try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, case.expected, .{}), try json.Stringify.valueAlloc(a, actual, .{}));
        }
        const filtered = try @import("history.zig").handleList(&ctx, before, a);
        try testing.expectEqual(@as(i64, if (std.mem.eql(u8, case.sql, "0.0")) 2 else 1), filtered.object.get("count").?.integer);
    }
}

test "fuzz SqliteStore history pages match namespace pagination" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bits: [8]u8 = undefined;
            smith.bytesWithHash(&bits, 0);
            var s = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
            defer s.deinit();
            try createJobHistory(&s);
            try s.execSql(
                \\INSERT INTO job_history VALUES
                \\ (4,'me','four.gcode','completed',400.0,500.0,0.0,0.0,0.0,'{"name":"four"}','[]','default'),
                \\ (5,'me','five.gcode','completed',500.0,NULL,0.0,0.0,0.0,'{"name":"five"}','[]','default');
            );
            try s.execSql("INSERT INTO job_history SELECT 9223372036854775807,user,filename,status,start_time,end_time,print_duration,total_duration,filament_used,metadata,auxiliary_data,instance_id FROM job_history WHERE job_id=1;");
            if (bits[5] & 1 != 0) try s.execSql("UPDATE job_history SET end_time=NULL WHERE job_id=2");
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            if (bits[5] & 1 != 0) try testing.expect((try s.getItem(a, "history", "000002")).?.object.get("end_time").? == .null);
            const job = try json.parseFromSliceLeaky(json.Value, a, "{\"filename\":\"new.gcode\",\"metadata\":{\"layers\":20}}", .{});
            if (bits[7] & 1 != 0) try s.insertItem(a, "history", "FFFFFFFFFFFFFFFF", job);
            if (bits[7] & 2 != 0) try s.insertItem(a, "history", "7FFFFFFFFFFFFFFF", job);
            if (bits[0] & 1 != 0) try s.insertItem(a, "history", "000001", job);
            if (bits[7] & 4 != 0) try s.insertItem(a, "history", if (bits[0] & 2 != 0) "000003" else "3", if (bits[0] & 4 != 0) job else .null);
            var params: json.ObjectMap = .empty;
            try params.put(a, "limit", .{ .integer = @as(i64, bits[1] % 7) - 2 });
            try params.put(a, "start", .{ .integer = @as(i64, bits[2] % 7) - 2 });
            try params.put(a, "order", .{ .string = if (bits[3] & 1 == 0) "asc" else "desc" });
            if (bits[4] & 1 != 0) try params.put(a, "since", .{ .integer = bits[5] });
            if (bits[6] & 1 != 0) try params.put(a, "before", .{ .integer = 400 });
            var bus: @import("../server/notify.zig").NotifyBus = undefined;
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null };
            var fallback_vtable = sqlite_store.SqliteStore.vtable;
            fallback_vtable.getHistoryPage = null;
            var fallback = ctx;
            fallback.store.vtable = &fallback_vtable;
            const expected = try handleList(&fallback, .{ .object = params }, a);
            const actual = try handleList(&ctx, .{ .object = params }, a);
            try testing.expectEqualStrings(try json.Stringify.valueAlloc(a, expected, .{}), try json.Stringify.valueAlloc(a, actual, .{}));
        }
    }.run, .{});
}
