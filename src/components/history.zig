//! server.history.* API component — Moonraker-compatible print job history.
//!
//! Matches the endpoints registered in
//! `vendor/moonraker/moonraker/components/history.py`:
//!
//!   GET    /server/history/list        → server.history.list
//!   GET    /server/history/totals      → server.history.totals
//!   POST   /server/history/reset_totals → server.history.reset_totals
//!   GET    /server/history/job         → server.history.get_job  (multi-verb: get_job)
//!   DELETE /server/history/job         → server.history.delete_job
//!
//! Jobs are persisted in the DataStore under namespace "history" with key
//! format "<job_id_hex>" (6-char uppercase hex, e.g. "000001").
//! Totals are persisted under namespace "history_totals" with key "totals".
//!
//! `job_state.zig` reports print_stats transitions through `onJobStateChanged`,
//! which adds and finishes jobs. notify_history_changed is emitted when a job
//! is added, finished or deleted.
//!
//! Job record shape (matches history.py PrinterJob / _prep_requested_job):
//!   job_id, filename, status, start_time, end_time, print_duration,
//!   total_duration, filament_used, metadata, auxiliary_data, user, exists
//!
//! list params: limit(int,50), start(int,0), since(float,-1),
//!              before(float,-1), order(string,"desc")
//! → {"count": N, "jobs": [...]}
//!
//! totals → {"job_totals": {...}, "auxiliary_totals": []}
//! reset_totals → {"last_totals": {...}, "last_auxiliary_totals": []}
//! get_job (uid) → {"job": {...}}
//! delete_job (uid / all) → {"deleted_jobs": [...]}

const std = @import("std");
const webreq = @import("../json/params.zig");
const jv = @import("../json/value.zig");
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
    has_totals_value: bool = false,
    /// Whether `total` was seeded by a finished job (min/max strategies).
    /// `0` is a legitimate value, never a sentinel: seeding must not
    /// depend on it, or a first job at 0 is overwritten by any later job
    /// and negative-only maxima report 0.
    total_seeded: bool = false,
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
            if (self.strategy == .collect) return;
            if (self.strategy == .average) {
                self.has_value = true;
                self.last = value;
            } else self.record(value);
        }
    }

    pub fn record(self: *AuxField, value: f64) void {
        // Sensor measurements are finite-only (Sensor.setMeasurement drops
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
        // The running sum of near-max readings overflows to inf, which
        // would poison later averages (inf/count stays inf). Fold to a
        // finite sum once inf is reached; only .average reads sum/count
        // as a mean. The folded prefix mean is approximated by `last`
        // (exact when readings are near-identical, the overflow regime),
        // and later finite readings pull the mean back to finite values.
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
        const v = self.jobValue();
        if (self.options.sensor_config) {
            if (self.strategy != .collect) {
                if (self.strategy == .basic and !self.has_value) return;
                if (self.options.report_total and std.math.isFinite(v)) self.total += v;
                if (self.options.report_maximum) self.total_maximum = if (self.has_totals_value) @max(self.total_maximum, v) else v;
                self.has_totals_value = true;
            }
            return;
        }
        switch (self.strategy) {
            .maximum, .minimum => {
                if (!self.has_value) return;
                const wins = !self.total_seeded or
                    (if (self.strategy == .maximum) v > self.total else v < self.total);
                if (wins) {
                    self.total = v;
                    self.total_seeded = true;
                }
            },
            else => if (std.math.isFinite(v)) {
                self.total += v;
            },
        }
    }
};

pub const HistoryCtx = struct {
    clock_io: std.Io,
    store: DataStore,
    bus: *NotifyBus,
    io: ?std.Io,
    /// Current in-progress job_id (numeric), if any. Written by addJob/finishJob
    /// (job-state events under Core; Klippy disconnect/shutdown off Core) and
    /// read by Core-locked handlers (e.g. reset_totals); guard with
    /// cur_job_mutex to avoid a torn read.
    current_job_id: ?u64,
    /// Filename of the current job, owned by `gpa`; null with no job. Lets a
    /// replayed `started` for the same job be recognized (see onJobStateChanged).
    /// Guarded by `cur_job_mutex` together with `current_job_id`.
    current_filename: ?[]u8 = null,
    /// Guards `current_job_id`. No-op when io is unset — see getCurrentJobId.
    cur_job_mutex: std.Io.Mutex = .init,
    /// Guards the *values* of `aux_fields` (the list itself is registered once at
    /// config time and stable thereafter). The per-field accumulators are mutated
    /// both by the Core-locked MQTT sensor bridge (recordAuxValue) and by the
    /// off-Core Klippy reader (resetAuxJob/accumulateAux via job start/finish), so
    /// without this they race. A leaf lock — these helpers never take Core or emit.
    aux_mutex: std.Io.Mutex = .init,
    /// Username attributed to the current job.
    job_user: []const u8,
    /// Registered auxiliary fields (sensor-provided), owned by gpa.
    aux_fields: std.ArrayList(AuxField) = .empty,
    aux_paused: bool = false,
    /// Allocator for aux-field registrations.
    gpa: std.mem.Allocator = std.heap.smp_allocator,
    /// Does "gcodes/<filename>" exist (file_manager.gcodeExistsErased)? Sets a
    /// job's `exists` (history.py `_prep_requested_job`); unset reports false.
    file_check: ?*const fn (*anyopaque, []const u8) bool = null,
    file_check_ctx: ?*anyopaque = null,

    fn fileExists(self: *const HistoryCtx, filename: []const u8) bool {
        const f = self.file_check orelse return false;
        return f(self.file_check_ctx orelse return false, filename);
    }

    pub fn setIo(self: *HistoryCtx, io: std.Io) void {
        self.io = io;
    }

    /// Thread-safe access to `current_job_id`. Locks no-op when io is unset
    /// (single-threaded init / unit tests have no concurrent mutator).
    fn getCurrentJobId(self: *HistoryCtx) ?u64 {
        if (self.io) |io| self.cur_job_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.cur_job_mutex.unlock(io);
        return self.current_job_id;
    }

    fn setCurrentJobId(self: *HistoryCtx, v: ?u64) void {
        if (self.io) |io| self.cur_job_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.cur_job_mutex.unlock(io);
        self.current_job_id = v;
        if (v == null) {
            if (self.current_filename) |f| self.gpa.free(f);
            self.current_filename = null;
        }
    }

    /// Record the current job's filename (owned copy). On allocation
    /// failure the previous filename is kept and the failure logged — the
    /// replay guard may then miss a match, but never silently.
    fn setCurrentFilename(self: *HistoryCtx, filename: []const u8) void {
        const owned = self.gpa.dupe(u8, filename) catch |err| {
            std.log.warn("history current-job filename recording failed for '{s}': {s}", .{ filename, @errorName(err) });
            return;
        };
        if (self.io) |io| self.cur_job_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.cur_job_mutex.unlock(io);
        if (self.current_filename) |old| self.gpa.free(old);
        self.current_filename = owned;
    }

    fn isCurrentJob(self: *HistoryCtx, filename: []const u8) bool {
        if (self.io) |io| self.cur_job_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.cur_job_mutex.unlock(io);
        if (self.current_job_id == null) return false;
        const cur = self.current_filename orelse return false;
        return std.mem.eql(u8, cur, filename);
    }

    /// Serialize access to the aux-field value accumulators (no-op when io unset).
    fn lockAux(self: *HistoryCtx) void {
        if (self.io) |io| self.aux_mutex.lockUncancelable(io);
    }
    fn unlockAux(self: *HistoryCtx) void {
        if (self.io) |io| self.aux_mutex.unlock(io);
    }

    pub fn deinit(self: *HistoryCtx) void {
        if (self.current_filename) |f| self.gpa.free(f);
        self.current_filename = null;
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
        self.lockAux();
        defer self.unlockAux();
        const keep = @min(count, self.aux_fields.items.len);
        for (self.aux_fields.items[keep..]) |f| self.freeAuxField(f);
        self.aux_fields.shrinkRetainingCapacity(keep);
    }

    /// Remove every field registered by `provider`. A replaced sensor
    /// re-registers under the same provider; leaving the prior fields
    /// behind would grow the list without bound and collide on re-add.
    pub fn removeAuxFieldsForProvider(self: *HistoryCtx, provider: []const u8) void {
        self.lockAux();
        defer self.unlockAux();
        var i: usize = 0;
        while (i < self.aux_fields.items.len) {
            if (std.mem.eql(u8, self.aux_fields.items[i].provider, provider)) {
                self.freeAuxField(self.aux_fields.items[i]);
                _ = self.aux_fields.swapRemove(i);
            } else i += 1;
        }
    }

    pub fn registerAuxFieldOptions(self: *HistoryCtx, provider: []const u8, name: []const u8, field: []const u8, units: ?[]const u8, strategy: AuxStrategy, options: AuxOptions) !void {
        // Hold aux_mutex across the duplicate/cap check and the append:
        // `recordAuxValue`/`resetAuxFields` iterate `aux_fields` under it on
        // the sampler thread, and an unsynchronized append reallocating the
        // list (or a concurrent register racing this one) corrupts the read.
        self.lockAux();
        defer self.unlockAux();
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

    /// Record a value for any aux field matching (provider, field).
    pub fn recordAuxValue(self: *HistoryCtx, provider: []const u8, field: []const u8, value: f64) void {
        if (!std.math.isFinite(value)) return;
        const active = self.getCurrentJobId() != null;
        self.lockAux();
        defer self.unlockAux();
        for (self.aux_fields.items) |*f| {
            if (!std.mem.eql(u8, f.provider, provider) or !std.mem.eql(u8, f.field, field)) continue;
            f.latest = value;
            if (f.options.sensor_config and (!active or (f.options.exclude_paused and self.aux_paused))) {
                if (f.strategy == .delta) f.delta_previous = value;
                continue;
            }
            f.record(value);
        }
    }

    /// Keep reset callbacks in step with the complete latest MQTT message.
    pub fn recordSensorValues(self: *HistoryCtx, provider: []const u8, values: ?*const std.StringHashMap(f64)) void {
        const active = self.getCurrentJobId() != null;
        self.lockAux();
        defer self.unlockAux();
        for (self.aux_fields.items) |*f| {
            if (!f.options.sensor_config or !std.mem.eql(u8, f.provider, provider)) continue;
            const value = if (values) |map| map.get(f.field) else null;
            const reading = value orelse {
                // Field absent from this message (or sensor disconnected):
                // clear the stale reading so a later init_tracker job does
                // not seed from a fabricated 0. latest is ?f64 precisely so
                // "no reading" is representable separately from 0.
                f.latest = null;
                if (f.strategy == .delta) f.delta_previous = null;
                continue;
            };
            if (!std.math.isFinite(reading)) continue;
            f.latest = reading;
            if (!active or (f.options.exclude_paused and self.aux_paused)) {
                if (f.strategy == .delta) f.delta_previous = reading;
                continue;
            }
            f.record(reading);
        }
    }

    fn resetAuxJob(self: *HistoryCtx) void {
        self.lockAux();
        defer self.unlockAux();
        self.aux_paused = false;
        for (self.aux_fields.items) |*f| f.resetJob();
    }

    /// Build the per-job `auxiliary_data` array (only fields that saw a value).
    fn buildAuxData(self: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Array {
        self.lockAux();
        defer self.unlockAux();
        var arr: std.json.Array = .init(alloc);
        for (self.aux_fields.items) |*f| {
            if (!f.has_value and !f.options.sensor_config) continue;
            var o: std.json.ObjectMap = .empty;
            try o.put(alloc, "provider", .{ .string = f.provider });
            try o.put(alloc, "name", .{ .string = f.name });
            if (f.strategy == .collect) {
                var values: std.json.Array = .init(alloc);
                if (f.collected) |items| for (items[0..f.collected_count]) |value| try values.append(.{ .float = auxRounded(value, f.options.precision) });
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
        self.lockAux();
        defer self.unlockAux();
        for (self.aux_fields.items) |*f| f.accumulateTotal();
    }

    /// Build the `auxiliary_totals` array across all registered fields.
    pub fn buildAuxTotals(self: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Array {
        self.lockAux();
        defer self.unlockAux();
        var arr: std.json.Array = .init(alloc);
        for (self.aux_fields.items) |*f| {
            if (f.strategy == .collect or (f.options.sensor_config and !f.options.report_total and !f.options.report_maximum)) continue;
            if (f.options.sensor_config and f.strategy == .basic and !f.has_value and !f.has_totals_value) continue;
            var o: std.json.ObjectMap = .empty;
            try o.put(alloc, "provider", .{ .string = f.provider });
            try o.put(alloc, if (f.options.sensor_config) "field" else "name", .{ .string = f.name });
            try o.put(alloc, "total", if (f.options.report_total) .{ .float = auxRounded(f.total, f.options.precision) } else .null);
            if (f.options.sensor_config) try o.put(alloc, "maximum", if (f.options.report_maximum) .{ .float = auxRounded(f.total_maximum, f.options.precision) } else .null);
            try o.put(alloc, "units", if (f.units) |u| .{ .string = u } else .null);
            try arr.append(.{ .object = o });
        }
        return arr;
    }

    fn resetAuxTotals(self: *HistoryCtx) void {
        self.lockAux();
        defer self.unlockAux();
        for (self.aux_fields.items) |*f| {
            f.total = 0;
            f.total_maximum = 0;
            // Not seeded: a zeroed sentinel left via has_totals_value=true
            // would win @max over a first negative maximum after a reset.
            f.has_totals_value = false;
            f.total_seeded = false;
        }
    }

    /// Called by JobStateCtx (under Core) when a job state transition is
    /// detected. Store failures are logged: an event has no caller to report to.
    pub fn onJobStateChanged(self: *HistoryCtx, event: @import("job_state.zig").JobEvent, prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) void {
        switch (event) {
            .paused, .resumed => {
                self.lockAux();
                defer self.unlockAux();
                self.aux_paused = event == .paused;
            },
            .started => {
                // A replayed `started` for the job already in progress (duplicate
                // status delivery) must not cancel it, recount total_jobs or
                // reset aux accumulators: recognize it by filename and keep
                // the existing record. A different filename is a new job.
                const new_fn: []const u8 = if (new_ps.get("filename")) |v| switch (v) {
                    .string => |s| s,
                    else => "unknown",
                } else "unknown";
                if (self.isCurrentJob(new_fn)) return;
                // Finish any previous in-progress job.
                if (self.getCurrentJobId() != null) self.finishOrWarn("cancelled", prev_ps);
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
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const all = try loadAllJobs(self, a);
        for (all) |je| {
            if (je.val != .object) continue;
            const status_val = je.val.object.get("status") orelse continue;
            if (status_val != .string) continue;
            if (!std.mem.eql(u8, status_val.string, "in_progress")) continue;

            var updated: std.json.ObjectMap = .empty;
            var it = je.val.object.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "status")) {
                    try updated.put(a, "status", .{ .string = "interrupted" });
                } else {
                    try updated.put(a, kv.key_ptr.*, kv.value_ptr.*);
                }
            }
            // insertItem, not updateItem: a migrated job_history row has no KV
            // record to update; the KV copy shadows the row.
            try self.store.insertItem(a, ns_history, je.key, .{ .object = updated });
        }
    }

    /// Create a new job record from print_stats and persist it.
    fn addJob(self: *HistoryCtx, pstats: std.json.ObjectMap) !void {
        // Reset per-job auxiliary-field accumulators at the start of the job.
        self.resetAuxJob();
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const filename = if (pstats.get("filename")) |v| switch (v) {
            .string => |s| s,
            else => "unknown",
        } else "unknown";
        const start_time = self.nowSecs();

        // Build job record.
        var job_obj: std.json.ObjectMap = .empty;
        try job_obj.put(a, "filename", .{ .string = filename });
        try job_obj.put(a, "status", .{ .string = "in_progress" });
        try job_obj.put(a, "start_time", .{ .float = start_time });
        try job_obj.put(a, "end_time", .null);
        try job_obj.put(a, "print_duration", .{ .float = 0.0 });
        try job_obj.put(a, "total_duration", .{ .float = 0.0 });
        try job_obj.put(a, "filament_used", .{ .float = 0.0 });
        try job_obj.put(a, "metadata", .{ .object = .empty });
        try job_obj.put(a, "auxiliary_data", .{ .array = .init(a) });
        try job_obj.put(a, "user", .{ .string = self.job_user });

        const job_id_u64 = try self.nextJobId(a);

        var id_buf: [16]u8 = undefined;
        const job_id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id_u64});

        try self.store.insertItem(a, ns_history, job_id_str, .{ .object = job_obj });
        // Only track the job once it is durably stored — otherwise a failed
        // insert would leave current_job_id pointing at a record finishJob can
        // never load, silently dropping the subsequent finish.
        self.setCurrentJobId(job_id_u64);
        self.setCurrentFilename(filename);

        // Update totals.
        self.incrementTotalJobs(a) catch |err|
            std.log.warn("history total_jobs update failed: {}", .{err});

        // Emit.
        const prepped = try prepJob(self, a, .{ .object = job_obj }, job_id_str);
        emitHistoryChanged(self, a, "added", prepped);
    }

    /// Finish the current in-progress job with the given status.
    fn finishJob(self: *HistoryCtx, status: []const u8, pstats: std.json.ObjectMap) !void {
        const job_id_u64 = self.getCurrentJobId() orelse return;
        // NB: do NOT clear current_job_id until the record is durably updated
        // below. Clearing it up-front meant a transient store error left the job
        // marked "in_progress" forever (its id already discarded) — silent loss.

        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var id_buf: [16]u8 = undefined;
        const job_id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id_u64});

        // A record that vanished or was overwritten with a non-object (the
        // history namespace is writable through /server/database/item) leaves
        // nothing to finish; a retry could never succeed, so drop the id.
        const stored = switch ((try self.store.getItem(a, ns_history, job_id_str)) orelse .null) {
            .object => |o| o,
            else => {
                self.setCurrentJobId(null);
                return;
            },
        };

        // Stats guard (matches Moonraker finish_job guard):
        // discard print_stats if they belong to a different job or were reset.
        var p = pstats;
        const stored_fn = if (stored.get("filename")) |v| switch (v) {
            .string => |s| s,
            else => "",
        } else "";
        const stored_td: f64 = finiteOrZero(switch (stored.get("total_duration") orelse std.json.Value{ .float = 0.0 }) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => 0.0,
        });
        const pstat_fn = if (pstats.get("filename")) |v| switch (v) {
            .string => |s| s,
            else => "",
        } else "";
        const pstat_td: f64 = finiteOrZero(switch (pstats.get("total_duration") orelse std.json.Value{ .float = 0.0 }) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => 0.0,
        });
        if (!std.mem.eql(u8, stored_fn, pstat_fn) or pstat_td < stored_td) {
            p = .empty;
        }

        var job_obj: std.json.ObjectMap = .empty;
        if (stored.get("start_time")) |st| {
            try job_obj.put(a, "start_time", st);
        } else {
            try job_obj.put(a, "start_time", .{ .float = 0.0 });
        }

        const end_time = self.nowSecs();
        const total_duration: f64 = finiteOrZero(switch (p.get("total_duration") orelse std.json.Value{ .float = 0.0 }) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => 0.0,
        });
        const print_duration: f64 = finiteOrZero(switch (p.get("print_duration") orelse std.json.Value{ .float = 0.0 }) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => 0.0,
        });
        const filament_used: f64 = finiteOrZero(switch (p.get("filament_used") orelse std.json.Value{ .float = 0.0 }) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => 0.0,
        });
        const filename = if (p.get("filename")) |v| switch (v) {
            .string => |s| s,
            else => "unknown",
        } else stored_fn;

        // Update job record.
        try job_obj.put(a, "filename", .{ .string = filename });
        try job_obj.put(a, "status", .{ .string = status });
        try job_obj.put(a, "end_time", .{ .float = end_time });
        try job_obj.put(a, "print_duration", .{ .float = print_duration });
        try job_obj.put(a, "total_duration", .{ .float = total_duration });
        try job_obj.put(a, "filament_used", .{ .float = filament_used });
        try job_obj.put(a, "metadata", .{ .object = .empty });
        try job_obj.put(a, "auxiliary_data", .{ .array = try self.buildAuxData(a) });
        try job_obj.put(a, "user", .{ .string = self.job_user });

        try self.store.updateItem(a, ns_history, job_id_str, .{ .object = job_obj });
        // The finished record is now durable — safe to drop the in-progress id.
        self.setCurrentJobId(null);
        // Fold this job's aux values into the cross-job totals.
        self.accumulateAux();

        // Update totals: total_time += total_duration, total_print_time += print_duration,
        // total_filament_used += filament_used, longest_job/longest_print = max.
        self.updateTotalsOnFinish(a, total_duration, print_duration, filament_used) catch |err|
            std.log.warn("history totals update failed: {}", .{err});

        // Emit.
        const prepped = try prepJob(self, a, .{ .object = job_obj }, job_id_str);
        emitHistoryChanged(self, a, "finished", prepped);
    }

    /// Find the next available job ID (max existing + 1, or 1 if none).
    /// Backends that can answer from their index alone (sqlite `MAX`, file
    /// keys-only) do so without decoding any job record; the namespace scan
    /// is only the fallback for backends without that fast path.
    fn nextJobId(self: *HistoryCtx, alloc: std.mem.Allocator) !u64 {
        var max_id: u64 = 0;
        if (try self.store.getHistoryMaxJobId(alloc)) |m| {
            max_id = m;
        } else {
            const all = try loadAllJobs(self, alloc);
            for (all) |je| {
                const id = std.fmt.parseInt(u64, je.key, 16) catch continue;
                if (id > max_id) max_id = id;
            }
        }
        return std.math.add(u64, max_id, 1) catch error.JobIdExhausted;
    }

    fn incrementTotalJobs(self: *HistoryCtx, alloc: std.mem.Allocator) !void {
        const totals = try loadTotals(self, alloc);
        if (totals == .object) {
            if (totals.object.get("total_jobs")) |v| {
                const cur: f64 = switch (v) {
                    .float => |f| f,
                    .integer => |i| @floatFromInt(i),
                    else => 0.0,
                };
                var new_obj: std.json.ObjectMap = .empty;
                var it = totals.object.iterator();
                while (it.next()) |kv| {
                    try new_obj.put(alloc, kv.key_ptr.*, kv.value_ptr.*);
                }
                try new_obj.put(alloc, "total_jobs", .{ .float = cur + 1.0 });
                try saveTotals(self, alloc, .{ .object = new_obj });
            }
        }
    }

    /// Update totals after a job finishes.
    fn updateTotalsOnFinish(self: *HistoryCtx, alloc: std.mem.Allocator, total_dur: f64, print_dur: f64, filament: f64) !void {
        const totals = try loadTotals(self, alloc);
        if (totals != .object) return;

        var new_obj: std.json.ObjectMap = .empty;
        var it = totals.object.iterator();
        while (it.next()) |kv| {
            try new_obj.put(alloc, kv.key_ptr.*, kv.value_ptr.*);
        }

        const addTotal = struct {
            fn numeric(v: std.json.Value) f64 {
                const n = switch (v) {
                    .float => |f| f,
                    .integer => |i| @as(f64, @floatFromInt(i)),
                    else => 0.0,
                };
                return finiteOrZero(n);
            }
            fn add(obj: *std.json.ObjectMap, a: std.mem.Allocator, key: []const u8, delta: f64) !void {
                if (obj.get(key)) |v| try obj.put(a, key, .{ .float = numeric(v) + delta });
            }
            fn maxField(obj: *std.json.ObjectMap, a: std.mem.Allocator, key: []const u8, candidate: f64) !void {
                if (obj.get(key)) |v| {
                    if (candidate > numeric(v)) try obj.put(a, key, .{ .float = candidate });
                }
            }
        };
        try addTotal.add(&new_obj, alloc, "total_time", total_dur);
        try addTotal.add(&new_obj, alloc, "total_print_time", print_dur);
        try addTotal.add(&new_obj, alloc, "total_filament_used", filament);
        try addTotal.maxField(&new_obj, alloc, "longest_job", total_dur);
        try addTotal.maxField(&new_obj, alloc, "longest_print", print_dur);
        try saveTotals(self, alloc, .{ .object = new_obj });
    }

    fn nowSecs(self: *HistoryCtx) f64 {
        return clock.wallSeconds(self.clock_io);
    }
};

// --- Namespace constants ---

pub const ns_history: [:0]const u8 = "history";
pub const ns_totals: [:0]const u8 = "history_totals";
pub const totals_key = "totals";
/// Persisted marker left by the last successful `reset_totals`: the totals
/// it zeroed plus the aux totals it cleared. A duplicate reset (lost
/// response + client retry) with no new totals accumulated since the first
/// reset returns this snapshot instead of re-zeroing and reporting zeros,
/// so a duplicate execution observes the first run's result. (A reset
/// arriving after new totals accumulated is a fresh intent and still
/// zeroes; without a client idempotency key the two are indistinguishable.)
/// A single bounded record (fixed 6 base keys + at most `max_aux_fields`
/// aux entries), overwritten on each real reset; never grows without bound.
pub const reset_marker_key = "reset_marker";

// --- Helpers ---

/// Build a base-totals JSON object (zero-valued).
fn buildBaseTotals(alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (base_totals_keys) |k| {
        try obj.put(alloc, k, .{ .float = 0 });
    }
    return .{ .object = obj };
}

/// Non-finite peer/store numbers (JSON `1e400` parses as +inf) have no JSON
/// form and would poison persisted durations/totals if copied through.
fn finiteOrZero(v: f64) f64 {
    return if (std.math.isFinite(v)) v else 0.0;
}

/// Load totals from store, falling back to base totals on miss.
fn loadTotals(c: *HistoryCtx, alloc: std.mem.Allocator) !std.json.Value {
    const stored = try c.store.getItem(alloc, ns_totals, totals_key);
    if (stored) |v| return v;
    return buildBaseTotals(alloc);
}

/// Save totals to store.
fn saveTotals(c: *HistoryCtx, alloc: std.mem.Allocator, totals: std.json.Value) !void {
    try c.store.insertItem(alloc, ns_totals, totals_key, totals);
}

/// Collect all job records from the history namespace, sorted by job_id.
/// Returns slice of {hex_key, job_value} pairs, sorted ascending by integer key.
const JobEntry = ds.HistoryJob;

/// A store error propagates: an empty list would make `nextJobId` reuse an
/// existing id and overwrite that job.
fn loadAllJobs(c: *HistoryCtx, alloc: std.mem.Allocator) ![]JobEntry {
    switch (try c.store.getNamespace(alloc, ns_history)) {
        .object => |obj| {
            // Parse each hex key once here; the comparator below is O(n log n)
            // and must not re-parse both keys on every comparison.
            const Entry = struct { key: []const u8, id: u64, val: std.json.Value };
            var entries: std.ArrayList(Entry) = .empty;
            // Namespace count bounds entries: reserve once instead of
            // regrowing (alloc+copy) log2(count) times on this path.
            try entries.ensureTotalCapacityPrecise(alloc, obj.count());
            var it = obj.iterator();
            while (it.next()) |kv| {
                // only include numeric-hex keys (job records, not meta-keys)
                const id = std.fmt.parseInt(u64, kv.key_ptr.*, 16) catch continue;
                try entries.append(alloc, .{ .key = kv.key_ptr.*, .id = id, .val = kv.value_ptr.* });
            }
            std.sort.pdq(Entry, entries.items, {}, struct {
                fn lt(_: void, a: Entry, b: Entry) bool {
                    return a.id < b.id;
                }
            }.lt);
            const out = try alloc.alloc(JobEntry, entries.items.len);
            for (out, entries.items) |*job, entry| job.* = .{ .key = entry.key, .val = entry.val };
            return out;
        },
        else => return &.{},
    }
}

/// Prep a stored job object for the API response (history.py
/// `_prep_requested_job`): drop instance_id, add job_id and whether the gcode
/// file still exists. Moonraker also compares `metadata.modified` with the
/// file's mtime; phobos jobs store empty metadata, so only presence is checked.
fn prepJob(c: *const HistoryCtx, alloc: std.mem.Allocator, job_val: std.json.Value, job_id: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    // Copy existing fields
    switch (job_val) {
        .object => |src| {
            try obj.ensureTotalCapacity(alloc, src.count() + 2);
            var it = src.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "instance_id")) continue;
                obj.putAssumeCapacity(kv.key_ptr.*, kv.value_ptr.*);
            }
        },
        else => {},
    }
    const filename: []const u8 = switch (obj.get("filename") orelse .null) {
        .string => |s| s,
        else => "",
    };
    try obj.put(alloc, "job_id", .{ .string = job_id });
    // putAssumeCapacity is safe here: capacity was count()+2 (or 0 when the
    // source was not an object — then insert into empty via put).
    if (obj.getPtr("exists") == null and job_val == .object) {
        obj.putAssumeCapacity("exists", .{ .bool = filename.len > 0 and c.fileExists(filename) });
    } else {
        try obj.put(alloc, "exists", .{ .bool = filename.len > 0 and c.fileExists(filename) });
    }
    return .{ .object = obj };
}

// --- Handlers ---

/// since/before predicate shared by the full-namespace fallback in
/// `handleList` and the paged walk in `collectFilteredPage`, so both paths
/// filter identically (non-object records never match).
fn jobMatchesSinceBefore(job_val: std.json.Value, since: f64, before: f64) bool {
    const job_obj = switch (job_val) {
        .object => |o| o,
        else => return false,
    };
    if (since >= 0) {
        const st = switch (job_obj.get("start_time") orelse .null) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => -1.0,
        };
        if (st <= since) return false;
    }
    if (before >= 0) {
        const et = switch (job_obj.get("end_time") orelse .null) {
            .float => |f| f,
            .integer => |i| @as(f64, @floatFromInt(i)),
            else => -1.0,
        };
        if (et < 0 or et >= before) return false;
    }
    return true;
}

/// Paged filtered history list: returns the `start`/`limit` window of
/// matches in `ascending` order, or null when the backend has no page
/// fast path (caller falls back to loadAllJobs). Walks the store in
/// bounded chunks so a small window never decodes the whole namespace;
/// a mid-walk null abandons the partial result (returns null) rather
/// than emitting a truncated list.
fn collectFilteredPage(
    c: *HistoryCtx,
    alloc: std.mem.Allocator,
    opts: struct { limit: i64, start: i64, ascending: bool, since: f64, before: f64 },
) !?[]JobEntry {
    const want_skip = std.math.lossyCast(usize, @max(@as(i64, 0), opts.start));
    const want_take = std.math.lossyCast(usize, @max(@as(i64, 0), opts.limit));
    const chunk: i64 = 64;
    const chunk_usize: usize = @intCast(chunk);
    var out: std.ArrayList(JobEntry) = .empty;
    defer out.deinit(alloc);
    try out.ensureTotalCapacityPrecise(alloc, @min(want_take, chunk_usize));
    var offset: i64 = 0;
    var skipped: usize = 0;
    while (true) {
        const page = (try c.store.getHistoryPage(alloc, .{ .limit = chunk, .start = offset, .ascending = opts.ascending })) orelse return null;
        if (page.len == 0) break;
        for (page) |je| {
            if (!jobMatchesSinceBefore(je.val, opts.since, opts.before)) continue;
            if (skipped < want_skip) {
                skipped += 1;
                continue;
            }
            try out.append(alloc, je);
            if (out.items.len >= want_take) return try out.toOwnedSlice(alloc);
        }
        if (page.len < chunk_usize) break;
        offset += chunk;
    }
    return try out.toOwnedSlice(alloc);
}

/// GET /server/history/list
pub fn handleList(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));

    const limit_raw = ((try webreq.optional(i64, params, "limit")) orelse 50);
    const start = ((try webreq.optional(i64, params, "start")) orelse 0);
    const since = ((try webreq.optional(f64, params, "since")) orelse -1.0);
    const before = ((try webreq.optional(f64, params, "before")) orelse -1.0);
    // A non-finite bound has no time meaning: "nan" fails both `< 0` tests
    // below and would silently disable filtering, "+inf" disables one
    // side, "-inf" masquerades as the absent sentinel. Reject them, as
    // mqtt's timeout conversion (requestTimeout) does.
    if (!std.math.isFinite(since) or !std.math.isFinite(before)) return error.InvalidParams;
    const order_str_raw = ((try webreq.optional([]const u8, params, "order"))) orelse "desc";
    // Normalize: uppercase. Match Moonraker's Python `str.upper()` (full
    // Unicode mapping, no byte truncation): `std.ascii.upperString` on an
    // 8-byte prefix rejected e.g. "a\u{17f}c" (ſ uppercases to S), and a
    // fixed-size cut could in principle accept a truncated token.
    const order = try unicode_case.upper(alloc, order_str_raw);
    defer alloc.free(order);
    if (!std.mem.eql(u8, order, "ASC") and !std.mem.eql(u8, order, "DESC")) {
        return error.InvalidParams;
    }
    const ascending = std.mem.eql(u8, order, "ASC");

    // Filtered list with a positive limit: walk the store page in the
    // requested order, applying the same since/before predicates, and stop
    // once `start + limit` matches are collected. This bounds decoding to
    // the scanned window instead of decoding the whole namespace
    // (loadAllJobs) for every filtered request. A backend without page
    // support (null) falls back to the full-namespace path below; a
    // mid-walk null likewise discards the partial walk and falls back, so
    // ordering/filter semantics never depend on page support.
    const filtered_page = if ((since >= 0 or before >= 0) and limit_raw > 0)
        try collectFilteredPage(c, alloc, .{
            .limit = limit_raw,
            .start = start,
            .ascending = ascending,
            .since = since,
            .before = before,
        })
    else
        null;
    if (filtered_page) |jobs| {
        var jobs_arr: std.json.Array = .init(alloc);
        try jobs_arr.ensureTotalCapacityPrecise(jobs.len);
        for (jobs) |je| {
            const prepped = try prepJob(c, alloc, je.val, je.key);
            try jobs_arr.append(prepped);
        }
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "count", .{ .integer = @intCast(jobs_arr.items.len) });
        try obj.put(alloc, "jobs", .{ .array = jobs_arr });
        return .{ .object = obj };
    }

    const page = if (since < 0 and before < 0)
        try c.store.getHistoryPage(alloc, .{ .limit = limit_raw, .start = start, .ascending = ascending })
    else
        null;
    const all_jobs = page orelse try loadAllJobs(c, alloc);

    // Filter by since/before. Pre-size: with no time filter every entry
    // passes, so the list would otherwise grow by doubling (realloc
    // churn on the 266-job benchmark fixture) for no reason.
    var filtered: std.ArrayList(JobEntry) = .empty;
    try filtered.ensureTotalCapacityPrecise(alloc, all_jobs.len);
    for (all_jobs) |je| {
        if (!jobMatchesSinceBefore(je.val, since, before)) continue;
        try filtered.append(alloc, je);
    }

    // Reverse if DESC
    if (!ascending and page == null) {
        std.mem.reverse(JobEntry, filtered.items);
    }

    // Moonraker applies `start` only with a positive `limit` (history.py
    // "LIMIT ? OFFSET ?"); SQLite treats a negative OFFSET as 0. lossyCast
    // clamps i64 values that a 32-bit usize cannot hold.
    var remaining = filtered.items;
    if (limit_raw > 0 and page == null) {
        remaining = remaining[@min(std.math.lossyCast(usize, start), remaining.len)..];
        remaining = remaining[0..@min(std.math.lossyCast(usize, limit_raw), remaining.len)];
    }

    var jobs_arr: std.json.Array = .init(alloc);
    try jobs_arr.ensureTotalCapacityPrecise(remaining.len);
    for (remaining) |je| {
        const prepped = try prepJob(c, alloc, je.val, je.key);
        try jobs_arr.append(prepped);
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "count", .{ .integer = @intCast(jobs_arr.items.len) });
    try obj.put(alloc, "jobs", .{ .array = jobs_arr });
    return .{ .object = obj };
}

/// GET /server/history/totals
pub fn handleTotals(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const totals = try loadTotals(c, alloc);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "job_totals", totals);
    try obj.put(alloc, "auxiliary_totals", .{ .array = try c.buildAuxTotals(alloc) });
    return .{ .object = obj };
}

fn totalsIsZero(totals: std.json.Value) bool {
    if (totals != .object) return false;
    for (base_totals_keys) |k| {
        const v = totals.object.get(k) orelse return false;
        const n: f64 = switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => return false,
        };
        if (n != 0) return false;
    }
    return true;
}

fn auxTotalsAreZero(aux: std.json.Array) bool {
    for (aux.items) |item| {
        if (item != .object) continue;
        for ([_][]const u8{ "total", "maximum" }) |k| {
            const v = item.object.get(k) orelse continue;
            const n: f64 = switch (v) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => continue,
            };
            if (n != 0) return false;
        }
    }
    return true;
}

/// POST /server/history/reset_totals
pub fn handleResetTotals(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    // Refuse to reset while a job is running — otherwise the in-flight job's
    // accounting is folded into a half-cleared total (Moonraker raises
    // "Job in progress, cannot reset totals"). A state conflict (409), like
    // database/printer busy refusals, not a malformed request (400).
    if (c.getCurrentJobId() != null) return error.PrinterBusy;
    const last_totals = try loadTotals(c, alloc);
    // Snapshot aux totals before clearing them.
    const last_aux = try c.buildAuxTotals(alloc);
    if (totalsIsZero(last_totals) and auxTotalsAreZero(last_aux)) {
        // Nothing accumulated since the last reset: this is a duplicate
        // delivery (retry after a lost response) of that reset, not a new
        // intent. Zeroing again is already done; erasing is a no-op on the
        // totals themselves, but the snapshot must be the previous one so
        // the caller sees the same result as the first execution.
        if (try c.store.getItem(alloc, ns_totals, reset_marker_key)) |marker| {
            if (marker == .object) {
                var obj: std.json.ObjectMap = .empty;
                try obj.put(alloc, "last_totals", marker.object.get("last_totals") orelse last_totals);
                try obj.put(alloc, "last_auxiliary_totals", marker.object.get("last_auxiliary_totals") orelse .{ .array = last_aux });
                return .{ .object = obj };
            }
        }
    }
    const snap_totals = try jv.deepCopy(alloc, last_totals);
    const snap_aux = try jv.deepCopy(alloc, .{ .array = last_aux });
    const new_totals = try buildBaseTotals(alloc);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "last_totals", last_totals);
    try obj.put(alloc, "last_auxiliary_totals", .{ .array = last_aux });
    try saveTotals(c, alloc, new_totals);
    c.resetAuxTotals();
    // Persist the snapshot just applied (request-arena copies; the store
    // copies on insert). Failure here only loses duplicate suppression.
    var marker: std.json.ObjectMap = .empty;
    try marker.put(alloc, "last_totals", snap_totals);
    try marker.put(alloc, "last_auxiliary_totals", snap_aux);
    c.store.insertItem(alloc, ns_totals, reset_marker_key, .{ .object = marker }) catch |err| {
        std.log.warn("history reset_totals marker persist failed: {s}", .{@errorName(err)});
    };
    return .{ .object = obj };
}

/// GET /server/history/job — get by uid
pub fn handleGetJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    const uid_raw = ((try webreq.optional([]const u8, params, "uid"))) orelse return error.InvalidParams;
    // Normalize uid to 6-char uppercase hex
    const job_id_int = std.fmt.parseInt(u64, uid_raw, 16) catch return error.InvalidParams;
    var id_buf: [16]u8 = undefined;
    const job_id_tmp = std.mem.print(&id_buf, "{X:0>6}", .{job_id_int}) catch return error.InvalidParams;
    const job_id = try alloc.dupe(u8, job_id_tmp);

    const val = (try c.store.getItem(alloc, ns_history, job_id)) orelse return error.NotFound;
    const prepped = try prepJob(c, alloc, val, job_id);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "job", prepped);
    return .{ .object = obj };
}

/// Multi-verb dispatch for /server/history/job (GET vs DELETE).
/// Called for both "server.history.get_job" and "server.history.delete_job"
/// JSON-RPC methods, and for both HTTP GET/DELETE routes.
/// The transport injects "_method" so we can distinguish.
pub fn handleJobDispatch(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    // The transport injects "_method" (HTTP verb or JSON-RPC method name).
    // DELETE is explicit; absent or anything else defaults to GET.
    const is_delete = switch (params) {
        .object => |o| switch (o.get("_method") orelse std.json.Value{ .null = {} }) {
            .string => |s| unicode_case.eqlFoldToken(s, "delete"),
            else => false,
        },
        else => false,
    };
    if (is_delete) return handleDeleteJob(ctx, params, alloc);
    return handleGetJob(ctx, params, alloc);
}

/// DELETE /server/history/job — delete by uid or all=true
pub fn handleDeleteJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *HistoryCtx = @ptrCast(@alignCast(ctx));
    // An in-progress job is live aggregate state, not deletable history:
    // removing its record would leave `current_job_id` pointing at a gone
    // record, so the eventual finish is silently dropped and the job is
    // never counted in totals. Refuse while any job is in progress,
    // mirroring reset_totals' guard in the same aggregate. State conflict
    // (409), like the sibling busy refusals.
    if (c.getCurrentJobId() != null) return error.PrinterBusy;
    const all = ((try webreq.optional(bool, params, "all")) orelse false);

    var deleted: std.json.Array = .init(alloc);

    if (all) {
        const all_jobs = try loadAllJobs(c, alloc);
        // Prepped shapes are captured before deleting so notifications
        // carry full data; the records themselves go in ONE bulk delete
        // (one transaction / namespace save) instead of one store
        // round-trip per job. A failed bulk delete is reported, never
        // listed as deleted.
        try deleted.ensureTotalCapacity(all_jobs.len);
        var prepped_jobs: std.ArrayList(std.json.Value) = .empty;
        defer prepped_jobs.deinit(alloc);
        try prepped_jobs.ensureTotalCapacity(alloc, all_jobs.len);
        for (all_jobs) |je| {
            try prepped_jobs.append(alloc, try prepJob(c, alloc, je.val, je.key));
            try deleted.append(.{ .string = je.key });
        }
        try c.store.deleteAllHistoryJobs(alloc);
        for (prepped_jobs.items) |prepped| emitHistoryChanged(c, alloc, "deleted", prepped);
    } else {
        const uid_raw = ((try webreq.optional([]const u8, params, "uid"))) orelse return error.InvalidParams;
        const job_id_int = std.fmt.parseInt(u64, uid_raw, 16) catch return error.InvalidParams;
        var id_buf: [16]u8 = undefined;
        const job_id_tmp = std.mem.print(&id_buf, "{X:0>6}", .{job_id_int}) catch return error.InvalidParams;
        const job_id = try alloc.dupe(u8, job_id_tmp);

        // Capture the prepped job before deleting.
        const val = c.store.getItem(alloc, ns_history, job_id) catch |err| switch (err) {
            ds.Error.KeyNotFound, ds.Error.NamespaceNotFound => return error.NotFound,
            else => return err,
        };
        const job_to_emit: ?std.json.Value = if (val) |v| try prepJob(c, alloc, v, job_id) else null;

        _ = c.store.deleteItem(alloc, ns_history, job_id) catch |err| switch (err) {
            ds.Error.KeyNotFound, ds.Error.NamespaceNotFound => return error.NotFound,
            else => return err,
        };
        try deleted.append(.{ .string = job_id });
        if (job_to_emit) |job| emitHistoryChanged(c, alloc, "deleted", job);
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "deleted_jobs", .{ .array = deleted });
    return .{ .object = obj };
}

// --- Notification emission ---

/// Emit `notify_history_changed` with the given action and job payload.
/// Uses emitLocked — handlers run under the held Core lock.
fn emitHistoryChanged(ctx: *HistoryCtx, alloc: std.mem.Allocator, action: []const u8, job: std.json.Value) void {
    const bus = ctx.bus;
    const io = ctx.io orelse return;
    var arr: std.json.Array = .init(alloc);
    var item: std.json.ObjectMap = .empty;
    item.put(alloc, "action", .{ .string = action }) catch |err| {
        std.log.warn("history_changed ({s}) payload assembly failed: {s}", .{ action, @errorName(err) });
        return;
    };
    item.put(alloc, "job", job) catch |err| {
        std.log.warn("history_changed ({s}) payload assembly failed: {s}", .{ action, @errorName(err) });
        return;
    };
    arr.append(.{ .object = item }) catch |err| {
        std.log.warn("history_changed ({s}) payload assembly failed: {s}", .{ action, @errorName(err) });
        return;
    };
    bus.emitLocked(io, notify.names.history_changed, .{ .array = arr }) catch |err|
        std.log.warn("history_changed notification failed ({s}): {s}", .{ action, @errorName(err) });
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

    try reg.registerEndpoint(
        .{ .path = "/server/history/list", .methods = &.{.GET} },
        c,
        handleList,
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
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = 1, .job_user = "", .gpa = testing.allocator };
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

test "sensor history trackers honor initial readings, pauses, collection and report flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("sensor env", "usage", "value", "g", .delta, .{ .sensor_config = true, .init_tracker = true, .exclude_paused = true, .description = "Material", .report_total = true, .report_maximum = true, .precision = 1 });
    try ctx.registerAuxFieldOptions("sensor env", "values", "value", null, .collect, .{ .sensor_config = true, .exclude_paused = true, .report_total = false });
    ctx.recordAuxValue("sensor env", "value", 10);
    ctx.resetAuxJob();
    ctx.setCurrentJobId(1);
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
    var hctx = HistoryCtx{ .clock_io = testing.io, .store = undefined, .bus = undefined, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
    try hctx.aux_fields.append(testing.allocator, field);
    defer hctx.aux_fields.deinit(testing.allocator);
    hctx.resetAuxTotals();
    field = hctx.aux_fields.items[0];
    try testing.expect(!field.has_totals_value);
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
    try testing.expect(!empty.total_seeded);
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
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = 1, .job_user = "", .gpa = testing.allocator };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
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
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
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
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = db.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
    const p = try mkParams(a, "{\"all\":true}");
    const result = try handleDeleteJob(@ptrCast(&ctx), p, a);
    const dj = result.object.get("deleted_jobs").?.array;
    try testing.expectEqual(@as(usize, 2), dj.items.len);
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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

test "handleDeleteJob: refuses to delete while a job is in progress" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertJob(&mem, a, "000001", "{\"filename\":\"x.gcode\",\"status\":\"in_progress\"}");
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = 1, .job_user = "" };
    try testing.expectError(error.PrinterBusy, handleDeleteJob(@ptrCast(&ctx), try mkParams(a, "{\"uid\":\"000001\"}"), a));
    try testing.expectError(error.PrinterBusy, handleDeleteJob(@ptrCast(&ctx), try mkParams(a, "{\"all\":true}"), a));
    try testing.expectEqual(@as(?u64, 1), ctx.getCurrentJobId());
    var id_buf: [16]u8 = undefined;
    const key = try std.mem.print(&id_buf, "{X:0>6}", .{@as(u64, 1)});
    try testing.expect((try mem.dataStore().getItem(a, ns_history, key)) != null);
}

test "handleResetTotals: duplicate retry returns first snapshot, fresh reset still zeroes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
    defer ctx.deinit();
    var seeded: std.json.ObjectMap = .empty;
    try seeded.put(a, "total_jobs", .{ .float = 7 });
    try seeded.put(a, "total_time", .{ .float = 123.5 });
    try mem.dataStore().insertItem(a, ns_totals, totals_key, .{ .object = seeded });
    const first = try handleResetTotals(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(f64, 7), first.object.get("last_totals").?.object.get("total_jobs").?.float);
    // Duplicate delivery (lost response + retry) with nothing accumulated
    // since: same snapshot as the first run, totals stay zero.
    const dup = try handleResetTotals(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(f64, 7), dup.object.get("last_totals").?.object.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 123.5), dup.object.get("last_totals").?.object.get("total_time").?.float);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = 7, .job_user = "" };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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

test "onJobStateChanged started: creates job, sets current_job_id, emits added" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "live_test.gcode" });

    ctx.onJobStateChanged(JobEvent.started, .empty, ps);

    // current_job_id should be set.
    try testing.expect(ctx.current_job_id != null);
    // The job should be stored in the history namespace.
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{ctx.current_job_id.?});
    const stored = try mem.dataStore().getItem(a, "history", id_str);
    // The stored record must be the started job, not merely present in the
    // namespace: wrong filename/status here is what markInterruptedJobs and
    // handleList key off, and a swapped-field bug would pass a null check.
    try testing.expectEqualStrings("live_test.gcode", stored.?.object.get("filename").?.string);
    try testing.expectEqualStrings("in_progress", stored.?.object.get("status").?.string);
    // No end yet, so a `before` filter must not match it.
    try testing.expect(stored.?.object.get("end_time").? == .null);
    try testing.expect(!jobMatchesSinceBefore(stored.?, -1, 1e12));
}

test "onJobStateChanged complete: finishes job, clears current_job_id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    // First start a job.
    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "live_test.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);

    const job_id = ctx.current_job_id.?;

    // Now complete it.
    var ps_done: std.json.ObjectMap = .empty;
    try ps_done.put(a, "filename", .{ .string = "live_test.gcode" });
    try ps_done.put(a, "total_duration", .{ .float = 3600.0 });
    try ps_done.put(a, "print_duration", .{ .float = 3500.0 });
    try ps_done.put(a, "filament_used", .{ .float = 42.5 });

    ctx.onJobStateChanged(JobEvent.complete, ps_start, ps_done);

    // current_job_id should be cleared.
    try testing.expect(ctx.current_job_id == null);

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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    // Start first job.
    var ps1: std.json.ObjectMap = .empty;
    try ps1.put(a, "filename", .{ .string = "first.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps1);
    const first_id = ctx.current_job_id.?;

    // Start second job — should cancel first.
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
    try testing.expect(ctx.current_job_id != null);
    try testing.expect(ctx.current_job_id.? != first_id);
}

test "onJobStateChanged error: finishes job with error status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "fail.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job_id.?;

    ctx.onJobStateChanged(JobEvent.@"error", ps, ps);

    try testing.expect(ctx.current_job_id == null);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "pauseme.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job_id.?;

    ctx.onJobStateChanged(JobEvent.paused, ps, ps);
    try testing.expect(ctx.current_job_id != null);
    try testing.expect(ctx.aux_paused);

    ctx.onJobStateChanged(JobEvent.resumed, ps, ps);
    try testing.expect(ctx.current_job_id != null);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job_id.?;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 300.0 });
    try last_ps.put(a, "print_duration", .{ .float = 250.0 });
    try last_ps.put(a, "filament_used", .{ .float = 12.5 });
    ctx.handleKlippyShutdown(last_ps);

    try testing.expectEqual(@as(?u64, null), ctx.current_job_id);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job_id.?;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 150.0 });
    ctx.handleKlippyDisconnect(last_ps);

    try testing.expectEqual(@as(?u64, null), ctx.current_job_id);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const job_id = ctx.current_job_id.?;

    var last_ps: std.json.ObjectMap = .empty;
    try last_ps.put(a, "filename", .{ .string = "print.gcode" });
    try last_ps.put(a, "total_duration", .{ .float = 500.0 });
    ctx.handleServerExit(last_ps);

    try testing.expectEqual(@as(?u64, null), ctx.current_job_id);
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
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
    try testing.expectEqual(@as(f64, 100), totals.object.get("total_time").?.float);
    try testing.expectEqual(@as(f64, 90), totals.object.get("total_print_time").?.float);
    try testing.expectEqual(@as(f64, 5), totals.object.get("total_filament_used").?.float);
    try testing.expectEqual(@as(f64, 10), ctx.aux_fields.items[0].total);
}

test "started replay: duplicate started for same job does not cancel, recount or reset aux" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .gpa = testing.allocator };
    defer ctx.deinit();
    try ctx.registerAuxFieldOptions("chamber", "energy", "power", "W", .accumulate, .{});
    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "twice.gcode" });
    try ps.put(a, "state", .{ .string = "printing" });
    try ps.put(a, "total_duration", .{ .float = 5.0 });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    const first_id = ctx.current_job_id.?;
    ctx.recordAuxValue("chamber", "power", 10);
    // Exact replay of the same started event (redelivery / duplicate status).
    ctx.onJobStateChanged(JobEvent.started, ps, ps);
    try testing.expectEqual(first_id, ctx.current_job_id.?);
    const totals0 = try loadTotals(&ctx, a);
    try testing.expectEqual(@as(f64, 1), totals0.object.get("total_jobs").?.float);
    const mid = try ctx.store.getItem(a, "history", "000001");
    try testing.expectEqualStrings("in_progress", mid.?.object.get("status").?.string);
    // Finish once; aux recorded before the replay must survive.
    ctx.recordAuxValue("chamber", "power", 5);
    var ps_done: std.json.ObjectMap = .empty;
    try ps_done.put(a, "filename", .{ .string = "twice.gcode" });
    try ps_done.put(a, "total_duration", .{ .float = 100.0 });
    ctx.onJobStateChanged(JobEvent.complete, ps, ps_done);
    try testing.expectEqual(@as(f64, 15), ctx.aux_fields.items[0].total);
    try testing.expectEqual(@as(f64, 1), (try loadTotals(&ctx, a)).object.get("total_jobs").?.float);
}

test "handleKlippyShutdown with no in-progress job is no-op" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    const last_ps: std.json.ObjectMap = .empty;
    ctx.handleKlippyShutdown(last_ps);
    try testing.expectEqual(@as(?u64, null), ctx.current_job_id);
}

test "markInterruptedJobs: marks in_progress as interrupted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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

test "finishJob: a non-object history record clears the job instead of panicking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "filename", .{ .string = "a.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps);
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{ctx.current_job_id.?});
    // POST /server/database/item may overwrite the running job's record.
    try mem.dataStore().insertItem(a, ns_history, id_str, .{ .integer = 1 });
    ctx.onJobStateChanged(JobEvent.complete, ps, ps);
    try testing.expect(ctx.current_job_id == null);
    try testing.expectEqual(@as(i64, 1), (try mem.dataStore().getItem(a, ns_history, id_str)).?.integer);
}

test "history refuses an exhausted job id without overwriting history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
    try insertJob(&mem, a, "FFFFFFFFFFFFFFFF", "{\"filename\":\"last.gcode\"}");
    try testing.expectError(error.JobIdExhausted, ctx.addJob(.empty));
    try testing.expect(ctx.getCurrentJobId() == null);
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
            var ctx = HistoryCtx{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = .{ .ctx = &mem, .vtable = &no_delete }, .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    try testing.expect(ctx.current_job_id == null);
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
    const files = struct {
        fn exists(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "here.gcode");
        }
    };
    var bus: NotifyBus = undefined;
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "", .file_check = files.exists, .file_check_ctx = &mem };
    const result = try handleList(@ptrCast(&ctx), try mkParams(a, "{\"order\":\"asc\"}"), a);
    const jobs = result.object.get("jobs").?.array.items;
    try testing.expect(jobs[0].object.get("exists").?.bool);
    try testing.expect(!jobs[1].object.get("exists").?.bool);
}

test "prepJob preserves arbitrary fields and leaves its source unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "original.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    const job_id = ctx.current_job_id.?;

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
    var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

    var ps_start: std.json.ObjectMap = .empty;
    try ps_start.put(a, "filename", .{ .string = "print.gcode" });
    ctx.onJobStateChanged(JobEvent.started, .empty, ps_start);
    const job_id = ctx.current_job_id.?;

    // Manually update the stored job to have a higher total_duration.
    var id_buf: [16]u8 = undefined;
    const id_str = try std.mem.print(&id_buf, "{X:0>6}", .{job_id});
    var stored = try mem.dataStore().getItem(a, "history", id_str);
    try stored.?.object.put(a, "total_duration", .{ .float = 500.0 });
    try mem.dataStore().updateItem(a, "history", id_str, stored.?);

    // Finish with stats that have lower total_duration (reset).
    var reset_ps: std.json.ObjectMap = .empty;
    try reset_ps.put(a, "filename", .{ .string = "print.gcode" });
    try reset_ps.put(a, "total_duration", .{ .float = 100.0 });
    try reset_ps.put(a, "print_duration", .{ .float = 90.0 });
    ctx.onJobStateChanged(JobEvent.complete, reset_ps, reset_ps);

    const final_stored = try mem.dataStore().getItem(a, "history", id_str);
    try testing.expect(final_stored != null);
    try testing.expectEqual(@as(f64, 0.0), final_stored.?.object.get("total_duration").?.float);
    try testing.expectEqual(@as(f64, 0.0), final_stored.?.object.get("print_duration").?.float);
}

test "fuzz handleKlippyShutdown/Disconnect/ServerExit: never panics" {
    const Runner = struct {
        fn run() void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

            var ps: std.json.ObjectMap = .empty;
            ps.put(a, "filename", .{ .string = "fuzz.gcode" }) catch {};
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);

            var stats: std.json.ObjectMap = .empty;
            stats.put(a, "filename", .{ .string = "fuzz.gcode" }) catch {};

            ctx.handleKlippyShutdown(stats);
            ctx.current_job_id = null;

            // Restart and try disconnect.
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);
            ctx.handleKlippyDisconnect(stats);
            ctx.current_job_id = null;

            // Restart and try server exit.
            ctx.onJobStateChanged(JobEvent.started, .empty, ps);
            ctx.handleServerExit(stats);
            ctx.current_job_id = null;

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx = HistoryCtx{ .clock_io = std.testing.io, .store = mem.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };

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
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .gpa = alloc, .store = store, .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
    var ctx: @import("history.zig").HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
            var ctx: HistoryCtx = .{ .clock_io = testing.io, .store = s.dataStore(), .bus = &bus, .io = null, .current_job_id = null, .job_user = "" };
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
