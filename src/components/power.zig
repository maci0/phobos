//! machine.device_power.* API component: Moonraker-compatible power device control.
//!
//! Mirrors the endpoints registered in
//! `vendor/moonraker/moonraker/components/power.py`:
//!
//!   GET  /machine/device_power/devices → machine.device_power.devices
//!   GET  /machine/device_power/status  → machine.device_power.status  (batch)
//!   POST /machine/device_power/on      → machine.device_power.on      (batch)
//!   POST /machine/device_power/off     → machine.device_power.off     (batch)
//!   GET  /machine/device_power/device  → machine.device_power.get_device (single)
//!   POST /machine/device_power/device  → machine.device_power.post_device (single)
//!
//! Configured devices use GPIO, explicit HTTP URLs or a native adapter.
//! Formerly simulated adapters require enable_native_driver before any I/O.
//!
//! CORE LOCK. Handlers run under Core; device I/O releases it for the round
//! trip and re-resolves the device by name afterwards. Each request is bounded
//! by `http_timeout`. Requests to one device are serialized by `Device.busy`,
//! so an unreachable device never delays another.
//!
//! STARTUP. GPIO lines are driven before the timer worker starts. The worker
//! reads the state of network devices, retrying until they answer, and then
//! applies `initial_state`. It runs each device's scheduled work as its own
//! task, at most `max_running` at once: a device that does not answer cannot
//! lengthen a GPIO `timer` pulse.
//!
//! DEVICES FROM CONFIG. Without `[power <name>]` config sections (the spine
//! carries none), the devices map is empty and the list endpoint returns [].
//! Device-specific requests return a device-not-found error matching Moonraker's
//! `"No valid device named <x>"` message.
//!
//! NOTIFICATIONS. State changes emit `notify_power_changed` with the per-device
//! info payload via `bus.emitLocked`: handlers run under the held Core lock.

const native = @import("power_driver.zig");
const std = @import("std");
const bounded = @import("../util/bounded.zig");
const sort_strings = @import("../util/sort_strings.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const unicode_case = @import("../util/unicode_case.zig");
const registry = @import("../server/registry.zig");
const notify = @import("../server/notify.zig");
const NotifyBus = @import("../server/notify.zig").NotifyBus;
const Core = @import("../server/core.zig").Core;
const ServerInfo = @import("../server/methods.zig").ServerInfo;
const gpio_sysfs = @import("gpio_sysfs.zig");
const http_get = @import("http_get.zig");
const templates = @import("sensor_template.zig");
const credentials = @import("mqtt_credentials.zig");
const clock = @import("../util/clock.zig");
const sleep = @import("../util/sleep.zig");
const jsonrpc = @import("../jsonrpc.zig");
const Config = @import("../config/confighelper.zig").ConfigParser;

const Registry = registry.Registry;

/// Bounded replay ledger for `toggle` under an HTTP `Idempotency-Key`
/// (transport-injected `_idempotency_key`): a lost-response retry must not
/// flip the device back. Only the newest `capacity` operations are kept; a
/// replay after that toggles again (same ceiling as the job_queue and api_key
/// ledgers). Used under Core. Also serves WLED strips.
pub const ToggleLedger = struct {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const Id = [Sha256.digest_length]u8;
    const capacity = 128;

    entries: std.ArrayList(struct { id: Id, result: [:0]const u8 }) = .empty,

    pub fn deinit(self: *ToggleLedger, gpa: std.mem.Allocator) void {
        self.entries.deinit(gpa);
    }

    /// One client key applied to one device or strip.
    pub fn id(key: []const u8, target: []const u8) Id {
        var hash = Sha256.init(.{});
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, key.len, .big);
        hash.update(&len);
        hash.update(key);
        hash.update(target);
        return hash.finalResult();
    }

    fn index(self: *const ToggleLedger, wanted: Id) ?usize {
        for (self.entries.items, 0..) |*entry, i| if (std.mem.eql(u8, &entry.id, &wanted)) return i;
        return null;
    }

    pub fn find(self: *const ToggleLedger, wanted: Id) ?[:0]const u8 {
        return self.entries.items[self.index(wanted) orelse return null].result;
    }

    /// `result` must be static. Without memory the operation loses its replay
    /// protection but does not fail.
    pub fn record(self: *ToggleLedger, gpa: std.mem.Allocator, fresh: Id, result: [:0]const u8) void {
        if (self.entries.items.len == capacity) _ = self.entries.orderedRemove(0);
        self.entries.append(gpa, .{ .id = fresh, .result = result }) catch |err|
            std.log.warn("toggle replay record dropped: {}", .{err});
    }

    pub fn forget(self: *ToggleLedger, failed: Id) void {
        if (self.index(failed)) |i| _ = self.entries.orderedRemove(i);
    }
};

/// Request timeout of Moonraker's HTTP power devices (power.py `_send_http_command`).
pub const http_timeout: std.Io.Duration = .fromSeconds(20);
/// Largest device response body kept. Status replies are a few hundred bytes.
const max_response_bytes = 4096;
const generic_request_attempts = 3;
const generic_retry_pause: std.Io.Duration = .fromSeconds(1);
/// Seconds between state queries of a device that has not answered yet
/// (power.py `init_state`), and between attempts of a failed scheduled action.
const retry_interval: f64 = 5;
const max_request_template_bytes = 64 * 1024;
/// Cap on registered devices. Sections come from trusted config, but an
/// unbounded count would let a fat-fingered or hostile config grow the
/// registry (and template memory) without limit.
pub const max_devices: usize = 256;
/// Devices whose scheduled work runs at the same time.
const max_running = 16;

/// Whether re-sending after `err` cannot deliver the request twice.
/// A timeout, a closed connection or a truncated body is ambiguous: the
/// device may already have acted on a request whose reply was lost, so only
/// idempotent methods (GET/HEAD/PUT/DELETE/OPTIONS/TRACE) may be retried.
/// `error.HttpStatusBeforeEffect` proves the device answered with a final
/// status before applying any success effect (see `HttpStatus`), `error.HttpStatus`
/// is ambiguous (a 5xx may follow the effect), and connect refusals never
/// reached it, so only the former two are retryable for every method.
fn genericRequestRetryable(method: std.http.Method, err: anyerror) bool {
    if (err == error.Canceled) return false;
    const idempotent = switch (method) {
        .GET, .HEAD, .PUT, .DELETE, .OPTIONS, .TRACE => true,
        else => false,
    };
    return switch (err) {
        // Proven no-success-effect outcomes: the device answered before any
        // success effect, or the request never reached it.
        error.HttpStatusBeforeEffect, error.ConnectionRefused => true,
        else => idempotent,
    };
}

/// Send one HTTP request to a power or WLED device and return the 2xx response
/// body, a slice of `body`. A longer body, a non-2xx status or an expired
/// `timeout` is an error: 4xx yields `error.HttpStatusBeforeEffect`, other
/// non-2xx yields `error.HttpStatus` (see `genericRequestRetryable`).
pub fn deviceRequest(
    gpa: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    timeout: std.Io.Duration,
    body: []u8,
) ![]u8 {
    const json_header = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};
    return deviceRequestHeaders(gpa, io, method, url, payload, if (payload != null) &json_header else &.{}, timeout, body, null);
}

/// GET with `deviceRequest` semantics, additionally retaining the
/// `x-ratelimit-*` response headers (release-metadata fetch).
pub fn deviceRequestRateLimit(gpa: std.mem.Allocator, io: std.Io, url: []const u8, timeout: std.Io.Duration, body: []u8, rate_out: *http_get.RateLimit) ![]u8 {
    return deviceRequestHeadersRate(gpa, io, .GET, url, null, &.{}, timeout, body, null, rate_out);
}

/// The device's answer, kept also when its status makes the request an error.
/// Without an answer the status is 500, as in Moonraker.
pub const Reply = struct { status: std.http.Status = .internal_server_error, body: []const u8 = "" };

pub fn deviceRequestHeaders(gpa: std.mem.Allocator, io: std.Io, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header, timeout: std.Io.Duration, body: []u8, reply_out: ?*Reply) ![]u8 {
    return deviceRequestHeadersRate(gpa, io, method, url, payload, headers, timeout, body, reply_out, null);
}

fn deviceRequestHeadersRate(gpa: std.mem.Allocator, io: std.Io, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header, timeout: std.Io.Duration, body: []u8, reply_out: ?*Reply, rate_out: ?*http_get.RateLimit) ![]u8 {
    if (reply_out) |out| out.* = .{};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var writer: std.Io.Writer = .fixed(body);
    const status = try bounded.run(io, .{ .duration = .{ .raw = timeout, .clock = .awake } }, http_get.requestToWriterRate, .{ &client, method, url, payload, headers, &writer, rate_out });
    if (reply_out) |out| out.* = .{ .status = status, .body = writer.buffered() };
    return switch (status.class()) {
        .success => writer.buffered(),
        // A final verdict given before the effect (bad request, auth, not
        // found): sending again cannot apply the request twice.
        .client_error => error.HttpStatusBeforeEffect,
        // A 5xx may follow the effect.
        else => error.HttpStatus,
    };
}

/// Up to three attempts of `http_timeout` each, one second apart. A request
/// that a retry could deliver twice is sent once (`genericRequestRetryable`).
pub fn requestWithRetry(gpa: std.mem.Allocator, io: std.Io, method: std.http.Method, url: []const u8, payload: ?[]const u8, headers: []const std.http.Header, body: []u8, reply: ?*Reply) ![]u8 {
    for (1..generic_request_attempts) |_| {
        return deviceRequestHeaders(gpa, io, method, url, payload, headers, http_timeout, body, reply) catch |err| {
            if (!genericRequestRetryable(method, err)) return err;
            try io.sleep(generic_retry_pause, .awake);
            continue;
        };
    }
    return deviceRequestHeaders(gpa, io, method, url, payload, headers, http_timeout, body, reply);
}

/// The keys of a string map in name order; the caller frees the slice only.
/// Hash order would make side effects depend on insertion history instead
/// of the seed (DST). Also serves WLED strips, buttons and TD-1 devices.
pub fn sortedKeys(alloc: std.mem.Allocator, map: anytype) ![][]const u8 {
    const names = try alloc.alloc([]const u8, map.count());
    var it = map.keyIterator();
    for (names) |*name| name.* = it.next().?.*;
    sort_strings.sort(names);
    return names;
}

// --- Device types (matches power.py dev_types) ---

/// The static text for `state`, or null when no power device may report it.
fn canonicalState(state: []const u8) ?[:0]const u8 {
    for ([_][:0]const u8{ "on", "off", "init", "error" }) |known| if (std.mem.eql(u8, state, known)) return known;
    return null;
}

/// A configured power device. State is tracked in memory and, for HTTP and
/// `type: gpio` devices, mirrored to real hardware on on/off (see setPower).
/// `[]const u8` fields are owned; `[:0]const u8` fields hold static text, which
/// stays valid while Core is released.
pub const Device = struct {
    driver: ?native.Driver = null,
    disabled: bool = false,
    configured: bool = false,
    /// `initial_state` waits for the device's transport and first state.
    pending_initial: bool = false,
    /// The device has not reported a state yet; the timer worker queries it.
    awaiting_status: bool = false,
    /// One request at a time; see `PowerCtx.acquire`.
    busy: bool = false,
    /// A task of the timer worker is running this device's scheduled work.
    running: bool = false,

    /// Position in the configuration, in which clients list the devices.
    order: usize = 0,
    name: []const u8,
    type_str: []const u8,
    state: [:0]const u8, // "on" | "off" | "init" | "error"
    locked_while_printing: bool = false,
    /// KlipperDevice-specific field; always false for other types.
    is_shutdown: bool = false,
    external_change: bool = false,
    /// Whether that change also runs services and restarts.
    external_actions: bool = false,
    /// The driver owns the state while its request is on the wire.
    exchanging: bool = false,
    poll_interval: ?f64 = null,
    next_poll: f64 = 0,
    /// The worker does not wake for this device earlier; set when an action fails.
    retry_at: f64 = 0,
    /// Desired initial state on startup ("on" | "off" | null).
    initial_state: ?[:0]const u8 = null,
    /// HTTP device URLs. When non-null and io is wired, real HTTP GET
    /// requests are sent. on_url / off_url are used for power state changes;
    /// status_url is used for status-refresh queries.
    on_url: ?[]const u8 = null,
    off_url: ?[]const u8 = null,
    status_url: ?[]const u8 = null,
    /// Basic credentials for the URLs above (power.py `enable_basic_authentication`).
    authorization: ?[]const u8 = null,
    /// sysfs GPIO line number (config `pin`). When set and io is wired,
    /// on/off drives the line via `gpio_sysfs`.
    gpio_pin: ?u32 = null,
    /// Active-low line: "on" drives the physical level low (Moonraker "!pin").
    gpio_active_low: bool = false,
    off_when_shutdown: bool = false,
    off_when_shutdown_delay: f64 = 0,
    on_when_job_queued: bool = false,
    bound_services: ?[]const u8 = null,
    restart_klipper_when_powered: bool = false,
    restart_delay: f64 = 1,
    restrict_action_processing: bool = true,
    timer: ?f64 = null,
    request_template: ?[]const u8 = null,
    /// Parsed `request_template`/`response_template`, built once in
    /// `addDevice` (configure already validates them) instead of re-parsing
    /// on every `genericRequest`. Owned by the device via `gpa`.
    parsed_request_template: ?templates.Template = null,
    parsed_response_template: ?templates.Template = null,
    response_template: ?[]const u8 = null,
    auto_off_at: ?f64 = null,
    shutdown_off_at: ?f64 = null,
    restart_at: ?f64 = null,
    need_scheduled_restart: bool = false,
    queued_on: bool = false,
    request_error: ?[:0]const u8 = null,
    requested_state: ?[:0]const u8 = null,

    fn dupe(self: Device, alloc: std.mem.Allocator) !Device {
        var owned = self;
        inline for (@typeInfo(Device).@"struct".field_names) |field| {
            const T = @TypeOf(@field(owned, field));
            if (T == []const u8) @field(owned, field) = "";
            if (T == ?[]const u8) @field(owned, field) = null;
        }
        errdefer owned.deinit(alloc);
        inline for (@typeInfo(Device).@"struct".field_names) |field| {
            const T = @TypeOf(@field(owned, field));
            if (T == []const u8) @field(owned, field) = try alloc.dupe(u8, @field(self, field));
            if (T == ?[]const u8) @field(owned, field) = if (@field(self, field)) |value| try alloc.dupe(u8, value) else null;
        }
        return owned;
    }

    fn deinit(self: *Device, alloc: std.mem.Allocator) void {
        if (self.parsed_request_template) |*t| t.deinit();
        if (self.parsed_response_template) |*t| t.deinit();
        inline for (@typeInfo(Device).@"struct".field_names) |field| {
            const T = @TypeOf(@field(self, field));
            if (T == []const u8) alloc.free(@field(self, field));
            if (T == ?[]const u8) if (@field(self, field)) |value| alloc.free(value);
        }
    }
};

// --- Context ---

pub const PowerCtx = struct {
    links: native.Links = .{},
    /// Shows a rejected section to clients.
    server_info: ?*ServerInfo = null,
    /// Owns the template globals in `links`.
    secrets: std.heap.ArenaAllocator,
    mqtt_ready: bool = false,
    gpa: std.mem.Allocator,
    bus: ?*NotifyBus,
    io: ?std.Io,
    /// Held by the caller of every handler once wired; released for device HTTP.
    core: ?*Core = null,
    /// Configured devices. Owned by the ctx; keys/values allocated with gpa.
    devices: std.StringHashMap(Device),
    /// Reports an active print. Mutating requests on `locked_while_printing`
    /// devices are rejected while it returns true (Moonraker `kconn.is_printing()`).
    printing_check: ?*const fn (*anyopaque) bool = null,
    printing_ctx: ?*anyopaque = null,
    /// sysfs GPIO controller root. Overridable so tests can target a temp dir.
    gpio_root: []const u8 = "/sys/class/gpio",
    /// Signaled under Core when a device's request ends.
    idle: std.Io.Condition = .init,
    toggles: ToggleLedger = .{},
    timer_stop: std.Io.Event = .unset,
    /// Set under Core whenever scheduled work may have moved earlier.
    timer_wake: std.Io.Event = .unset,
    timer_worker: ?std.Io.Future(void) = null,
    /// Devices with `running` set.
    running: usize = 0,
    klippy_shutdown: bool = false,
    klippy_started: bool = false,
    klippy_ready: bool = false,
    tick_time: ?f64 = null,
    action_ctx: ?*anyopaque = null,
    service_action: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) anyerror!void = null,
    service_validate: ?*const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!void = null,
    firmware_restart: ?*const fn (*anyopaque, std.mem.Allocator) anyerror!void = null,

    pub fn init(alloc: std.mem.Allocator, bus: ?*NotifyBus) PowerCtx {
        return .{
            .gpa = alloc,
            .bus = bus,
            .io = null,
            .secrets = .init(alloc),
            .devices = std.StringHashMap(Device).init(alloc),
        };
    }

    pub fn deinit(self: *PowerCtx) void {
        self.stopTimerWorker();
        self.toggles.deinit(self.gpa);
        var it = self.devices.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.gpa);
        }
        self.devices.deinit();
        self.secrets.deinit();
    }

    pub fn setIo(self: *PowerCtx, io: std.Io) void {
        self.io = io;
    }

    /// Load every `[power <name>]` section. `cfg` must outlive this context. A
    /// device with an invalid option is logged and skipped; an unsupported
    /// type fails the component, as in power.py.
    pub fn configure(self: *PowerCtx, io: std.Io, cfg: *const Config) !void {
        const names = try cfg.sectionNames(self.gpa);
        defer self.gpa.free(names);
        for (names) |section| {
            if (!std.mem.startsWith(u8, section, "power ")) continue;
            const kind = cfg.get(section, "type") orelse "";
            if (std.meta.stringToEnum(native.Kind, kind) != null) continue;
            ServerInfo.skipSection(self.server_info, cfg, section, cfg.reject("type", error.UnsupportedType));
            return error.UnsupportedType;
        }
        var secrets_loaded = false;
        for (names) |section| {
            if (!std.mem.startsWith(u8, section, "power ")) continue;
            const kind = cfg.get(section, "type").?;
            const adapter = std.meta.stringToEnum(native.Kind, kind).?;
            if (!secrets_loaded and self.links.datadir.len != 0) {
                secrets_loaded = true;
                const a = self.secrets.allocator();
                const value = credentials.loadSecrets(a, io, self.links.datadir, self.links.home, cfg.get("secrets", "secrets_path")) catch |err| blk: {
                    if (err == error.OutOfMemory or err == error.Canceled) return err;
                    std.log.warn("power device secrets unavailable: {}", .{err});
                    break :blk std.json.Value{ .object = .empty };
                };
                try self.links.globals.put(a, "secrets", value);
            }
            self.configureDevice(cfg, section, kind, adapter) catch |err| {
                if (err == error.OutOfMemory) return err;
                ServerInfo.skipSection(self.server_info, cfg, section, err);
            };
        }
    }

    fn configureDevice(self: *PowerCtx, cfg: *const Config, section: []const u8, kind: []const u8, adapter: native.Kind) !void {
        const name = section["power ".len..];
        if (name.len == 0) return error.InvalidValue;
        if (adapter == .mqtt) if (self.links.mqtt) |mqtt| if (mqtt.config == null) {
            // As in Moonraker, the device needs [mqtt].
            if (self.server_info) |info| info.failComponent(.mqtt);
            return cfg.reject("type", error.MqttNotConfigured);
        };
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var urls: [3]?[]const u8 = undefined;
        var explicit = false;
        for (&urls, [_][]const u8{ "on_url", "off_url", "status_url" }) |*url, option| {
            url.* = if (cfg.get(section, option)) |source| credentials.render(a, source, self.links.globals) catch |err| return cfg.reject(option, err) else null;
            if (url.* != null) explicit = true;
        }
        const needs_opt_in = switch (adapter) {
            .gpio, .http, .shelly, .tasmota => false,
            .rf, .uhubctl, .klipper_device, .tplink_smartplug, .homeseer, .homeassistant, .loxonev1, .smartthings, .hue, .mqtt => true,
        };
        const disabled = needs_opt_in and !explicit and !try configBool(cfg, section, "enable_native_driver", false);
        if (disabled) std.log.warn("power device '{s}' unavailable until enable_native_driver is set", .{name});
        const driver = if (!disabled and !explicit and adapter != .gpio and adapter != .http) try native.Driver.init(cfg, section, adapter) else null;
        const pin = if (adapter != .gpio) null else if (cfg.get(section, "pin")) |spec| gpio_sysfs.parsePin(spec) orelse return cfg.reject("pin", error.InvalidPin) else null;
        const restart_delay = try configFloat(cfg, section, "restart_delay", 1, 0.000001);
        if (restart_delay <= 0.000001) return cfg.reject("restart_delay", error.InvalidValue);
        const off_when_shutdown = try configBool(cfg, section, "off_when_shutdown", false);
        const restart_klipper = try configBool(cfg, section, "restart_klipper_when_powered", false);
        if (adapter == .klipper_device and (off_when_shutdown or restart_klipper)) return cfg.reject(if (off_when_shutdown) "off_when_shutdown" else "restart_klipper_when_powered", error.InvalidValue);
        // The network drivers check their own timer.
        const own_timer = adapter == .gpio or adapter == .klipper_device or adapter == .rf;
        const timer: ?f64 = if (own_timer and cfg.get(section, "timer") != null) try configFloat(cfg, section, "timer", 0, 0.000001) else null;
        const queries = if (driver != null) adapter != .rf and adapter != .klipper_device and adapter != .mqtt else urls[2] != null;
        const basic = if (adapter == .http and cfg.get(section, "user") != null and cfg.get(section, "password") != null)
            try native.basicAuthorization(
                a,
                credentials.render(a, cfg.get(section, "user").?, self.links.globals) catch |err| return cfg.reject("user", err),
                credentials.render(a, cfg.get(section, "password").?, self.links.globals) catch |err| return cfg.reject("password", err),
            )
        else
            null;
        for ([_][]const u8{ "request_template", "response_template" }) |option| if (cfg.get(section, option)) |source| {
            _ = templates.Template.init(a, source) catch |err| return cfg.reject(option, err);
        };
        try self.addDevice(.{
            .name = name,
            .type_str = kind,
            .state = if (disabled) "error" else if (driver != null or queries) "init" else "off",
            .disabled = disabled,
            .configured = true,
            .awaiting_status = queries,
            .poll_interval = if (queries and cfg.get(section, "poll_interval") != null) try configFloat(cfg, section, "poll_interval", 0, 1) else null,
            .driver = driver,
            .gpio_pin = if (pin) |p| p.line else null,
            .gpio_active_low = if (pin) |p| p.inverted else false,
            .locked_while_printing = try configBool(cfg, section, "locked_while_printing", false),
            .initial_state = if (disabled) null else if (cfg.get(section, "initial_state") != null) (if (try cfg.getBoolean(section, "initial_state")) "on" else "off") else null,
            .on_url = urls[0],
            .off_url = urls[1],
            .status_url = urls[2],
            .authorization = basic,
            .off_when_shutdown = off_when_shutdown,
            .off_when_shutdown_delay = try configFloat(cfg, section, "off_when_shutdown_delay", 0, 0),
            .on_when_job_queued = try configBool(cfg, section, if (cfg.get(section, "on_when_upload_queued") != null) "on_when_upload_queued" else "on_when_job_queued", false),
            .bound_services = try a.print("{s}\n{s}", .{ cfg.get(section, "bound_services") orelse "", cfg.get(section, "bound_service") orelse "" }),
            .restart_klipper_when_powered = restart_klipper,
            .restart_delay = restart_delay,
            .restrict_action_processing = try configBool(cfg, section, "restrict_action_processing", true),
            .timer = timer,
            .request_template = cfg.get(section, "request_template"),
            .response_template = cfg.get(section, "response_template"),
        });
    }

    pub fn startTimerWorker(self: *PowerCtx) !void {
        const io = self.io orelse return error.NotReady;
        if (self.timer_worker != null or self.devices.count() == 0) return;
        self.timer_stop.reset();
        self.timer_worker = try io.concurrent(timerWorker, .{self});
    }

    /// Joins the timer worker. Core must be free: the worker takes it.
    pub fn stopTimerWorker(self: *PowerCtx) void {
        const io = self.io orelse return;
        self.timer_stop.set(io);
        self.timer_wake.set(io);
        // `cancel` joins; `deinit` frees `devices` right after, so the timer
        // worker must not still be inside `tick` when this returns.
        if (self.timer_worker) |*worker| worker.cancel(io);
        self.timer_worker = null;
    }

    /// Core held: recompute the worker's next deadline.
    fn wakeTimer(self: *PowerCtx) void {
        if (self.io) |io| self.timer_wake.set(io);
    }

    fn now(self: *const PowerCtx) f64 {
        // tick_time is the injected (simulated) clock set by tick(); it must
        // win over the real clock or a tick-driven run replays differently
        // from its requested timeline whenever io is wired.
        if (self.tick_time) |t| return t;
        return if (self.io) |io| clock.monotonicSeconds(io) else 0;
    }

    pub fn onBrokerState(self: *PowerCtx, connected: bool) void {
        self.mqtt_ready = connected;
        var it = self.devices.valueIterator();
        while (it.next()) |dev| {
            const driver = dev.driver orelse continue;
            if (driver.kind != .mqtt) continue;
            if (!connected) self.observe(dev, "error") else if (!isDriven(dev.state)) self.observe(dev, "init");
            if (connected and driver.opt("query_topic") != null) dev.next_poll = 0;
        }
        self.wakeTimer();
    }

    // Reader callbacks only record state. Bound services run on the timer worker.
    fn observe(self: *PowerCtx, dev: *Device, value: []const u8) void {
        if (std.mem.eql(u8, dev.state, value)) return;
        const actions = externalActions(dev, dev.state);
        self.setStateForced(dev.name, value, true) catch |err| {
            std.log.warn("power state update failed: {}", .{err});
            return;
        };
        dev.external_change = true;
        dev.external_actions = actions;
        self.wakeTimer();
    }

    pub fn onBrokerMessage(self: *PowerCtx, topic: []const u8, payload: []const u8, arena: std.mem.Allocator) void {
        var it = self.devices.valueIterator();
        while (it.next()) |dev| {
            const driver = dev.driver orelse continue;
            if (dev.exchanging or driver.kind != .mqtt or !std.mem.eql(u8, driver.opt("state_topic").?, topic)) continue;
            const result = driver.message(arena, payload, "", 1) catch {
                self.observe(dev, "error");
                continue;
            };
            if (result) |on| self.observe(dev, if (on) "on" else "off");
        }
    }

    pub fn onKlippyStatus(self: *PowerCtx, status: std.json.Value) void {
        if (status != .object or self.klippy_shutdown) return;
        var it = self.devices.valueIterator();
        while (it.next()) |dev| {
            const driver = dev.driver orelse continue;
            if (dev.exchanging or driver.kind != .klipper_device) continue;
            const obj = status.object.get(driver.opt("object_name").?) orelse continue;
            if (obj != .object) continue;
            const value = obj.object.get("value") orelse continue;
            const on = native.truthy(value) catch continue;
            self.observe(dev, if (on) "on" else "off");
        }
    }

    /// Klippy callbacks run under Core and only schedule device work.
    pub fn onKlippyState(self: *PowerCtx, state: []const u8, now_seconds: f64) void {
        self.klippy_shutdown = std.mem.eql(u8, state, "shutdown");
        self.klippy_ready = std.mem.eql(u8, state, "ready");
        self.klippy_started = self.klippy_ready or self.klippy_shutdown or std.mem.eql(u8, state, "error");
        var it = self.devices.valueIterator();
        while (it.next()) |dev| {
            if (std.mem.eql(u8, dev.type_str, "klipper_device")) dev.is_shutdown = self.klippy_shutdown;
            if (dev.driver != null and dev.driver.?.kind == .klipper_device) {
                // Klipper restores its own pin defaults on every restart.
                if (self.klippy_ready) dev.pending_initial = dev.initial_state != null else {
                    dev.auto_off_at = null;
                    self.observe(dev, if (self.klippy_shutdown) "error" else "init");
                }
            }
            if (self.klippy_shutdown and dev.off_when_shutdown) dev.shutdown_off_at = now_seconds + dev.off_when_shutdown_delay;
            if (!self.klippy_shutdown) dev.shutdown_off_at = null;
            if (self.klippy_started and dev.need_scheduled_restart) {
                dev.need_scheduled_restart = false;
                dev.restart_at = if (self.klippy_ready) null else now_seconds + dev.restart_delay;
            }
        }
        self.wakeTimer();
    }

    pub fn onJobQueued(self: *PowerCtx) void {
        var it = self.devices.valueIterator();
        while (it.next()) |dev| if (dev.on_when_job_queued) {
            dev.queued_on = true;
        };
        self.wakeTimer();
    }

    pub fn validateBoundServices(self: *PowerCtx, alloc: std.mem.Allocator) !void {
        var it = self.devices.valueIterator();
        while (it.next()) |dev| {
            const names = try serviceNames(alloc, dev.bound_services orelse "");
            defer alloc.free(names);
            for (names) |name| {
                const validate = self.service_validate orelse return error.NotReady;
                try validate(self.action_ctx orelse return error.NotReady, alloc, name);
            }
        }
    }

    /// Tick under Core; callers provide monotonic seconds for deterministic tests.
    pub fn tick(self: *PowerCtx, now_seconds: f64, alloc: std.mem.Allocator) !void {
        self.tick_time = now_seconds;
        defer self.tick_time = null;
        return self.runDue(now_seconds, alloc);
    }

    /// Run every due action. One failing device does not hold back the rest;
    /// the first error is returned.
    fn runDue(self: *PowerCtx, now_seconds: f64, alloc: std.mem.Allocator) !void {
        const names = try sortedKeys(alloc, self.devices);
        defer alloc.free(names);
        var failure: ?anyerror = null;
        for (names) |name| self.runDevice(name, now_seconds, alloc) catch |err| {
            if (failure == null) failure = err;
            self.retryLater(name);
        };
        if (failure) |err| return err;
    }

    /// Do not repeat a failed action at once.
    fn retryLater(self: *PowerCtx, name: []const u8) void {
        if (self.findDevice(name)) |dev| dev.retry_at = self.now() + retry_interval;
    }

    fn runDevice(self: *PowerCtx, name: []const u8, now_seconds: f64, alloc: std.mem.Allocator) !void {
        var dev = self.findDevice(name) orelse return;
        if (dev.disabled) return;
        if (dev.external_change) {
            dev.external_change = false;
            try self.processChanged(name, alloc, dev.external_actions);
            dev = self.findDevice(name) orelse return;
        }
        const queued = dev.queued_on;
        const off = reached(dev.auto_off_at, now_seconds) or (self.klippy_shutdown and reached(dev.shutdown_off_at, now_seconds));
        const restart = reached(dev.restart_at, now_seconds);
        if (!off and !queued and !restart and self.polls(dev) and dev.next_poll <= now_seconds) {
            dev.next_poll = now_seconds + if (dev.awaiting_status) retry_interval else dev.poll_interval orelse 2;
            _ = self.processDevice(name, "status", false, alloc) catch |err| std.log.warn("power poll failed: {}", .{err});
            dev = self.findDevice(name) orelse return;
        }
        // A scheduled action replaces an initial state that still waits.
        if (!off and !queued and dev.pending_initial and self.initialReady(dev)) {
            dev.pending_initial = false;
            return self.applyInitialState(name, alloc) catch |err| std.log.warn("power device '{s}' initial state failed: {}", .{ name, err });
        }
        if (off or queued) _ = self.processDevice(name, if (off) "off" else "on", false, alloc) catch |err| {
            // The action stays pending, so a print that holds the lock would
            // repeat this message until it ends.
            if (err != error.PrinterLocked) std.log.warn("power device '{s}' scheduled request failed: {}", .{ name, err });
            return self.retryLater(name);
        };
        dev = self.findDevice(name) orelse return;
        // Clear only after the scheduled request succeeded: clearing
        // auto_off_at/queued_on before the attempt dropped the intent
        // on a rejected action (e.g. locked_while_printing mid-print).
        if (queued and !off) dev.queued_on = false;
        if (off) {
            dev.auto_off_at = null;
            dev.shutdown_off_at = null;
        }
        // Clear only after the device action above succeeded: a failed
        // firmware restart must likewise retry, not vanish.
        if (restart) if (self.firmware_restart) |run| {
            try run(self.action_ctx orelse return error.NotReady, alloc);
            if (self.findDevice(name)) |current| current.restart_at = null;
        };
    }

    /// Whether the worker queries this device's state on a schedule.
    fn polls(self: *const PowerCtx, dev: *const Device) bool {
        if (dev.poll_interval != null or dev.awaiting_status) return true;
        const driver = dev.driver orelse return false;
        return driver.kind == .mqtt and self.mqtt_ready and driver.opt("query_topic") != null and !isDriven(dev.state);
    }

    /// A request on the wire goes first: it replaces the initial state.
    fn initialReady(self: *const PowerCtx, dev: *const Device) bool {
        if (dev.busy) return false;
        const driver = dev.driver orelse return !dev.awaiting_status;
        return switch (driver.kind) {
            .mqtt => self.mqtt_ready,
            .klipper_device => self.klippy_ready,
            else => !dev.awaiting_status,
        };
    }

    /// When `runDevice` has work, infinity when only an event creates it.
    fn dueAt(self: *const PowerCtx, dev: *const Device, now_seconds: f64) f64 {
        var due = std.math.inf(f64);
        if (dev.disabled or dev.running) return due;
        if (dev.external_change or dev.queued_on or (dev.pending_initial and self.initialReady(dev))) due = now_seconds;
        if (self.polls(dev)) due = @min(due, dev.next_poll);
        if (dev.auto_off_at) |at| due = @min(due, at);
        if (self.klippy_shutdown) if (dev.shutdown_off_at) |at| {
            due = @min(due, at);
        };
        if (self.firmware_restart != null) if (dev.restart_at) |at| {
            due = @min(due, at);
        };
        return @max(due, dev.retry_at);
    }

    /// Seconds until a device is due, or null when only an event creates work.
    fn nextDelay(self: *PowerCtx, now_seconds: f64) ?f64 {
        var next = std.math.inf(f64);
        var it = self.devices.valueIterator();
        while (it.next()) |dev| next = @min(next, self.dueAt(dev, now_seconds));
        return if (std.math.isFinite(next)) @max(0, next - now_seconds) else null;
    }

    /// Core held: start a task for every due device, then return the seconds
    /// until the next one. A finished task wakes the worker.
    fn startDue(self: *PowerCtx, io: std.Io, tasks: *std.Io.Group) ?f64 {
        const now_seconds = self.now();
        var it = self.devices.iterator();
        while (it.next()) |entry| {
            if (self.running == max_running) return null;
            const dev = entry.value_ptr;
            if (self.dueAt(dev, now_seconds) > now_seconds) continue;
            dev.running = true;
            tasks.concurrent(io, runScheduled, .{ self, entry.key_ptr.* }) catch |err| {
                std.log.warn("power device '{s}' task not started: {}", .{ dev.name, err });
                dev.running = false;
                dev.retry_at = now_seconds + retry_interval;
                continue;
            };
            self.running += 1;
        }
        return self.nextDelay(now_seconds);
    }

    /// `name` is a map key.
    fn runScheduled(self: *PowerCtx, name: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const io = self.io.?;
        if (self.core) |core| core.lock(io);
        defer if (self.core) |core| core.unlock(io);
        self.runDevice(name, self.now(), arena.allocator()) catch |err| {
            std.log.warn("power device '{s}' scheduled work failed: {}", .{ name, err });
            self.retryLater(name);
        };
        self.running -= 1;
        if (self.findDevice(name)) |dev| dev.running = false;
        self.wakeTimer();
    }

    fn processChanged(self: *PowerCtx, name: []const u8, alloc: std.mem.Allocator, actions: bool) !void {
        const dev = self.findDevice(name) orelse return error.NotFound;
        emitPowerChanged(self, alloc, dev);
        if (!actions or !isDriven(dev.state)) return;
        if (dev.restart_klipper_when_powered and std.mem.eql(u8, dev.state, "on")) {
            dev.need_scheduled_restart = !self.klippy_started;
            dev.restart_at = if (self.klippy_started and !self.klippy_ready) self.now() + dev.restart_delay else null;
        }
        try self.processServices(name, alloc);
    }

    fn processServices(self: *PowerCtx, name: []const u8, alloc: std.mem.Allocator) !void {
        const dev = self.findDevice(name) orelse return error.NotFound;
        if (!isDriven(dev.state)) return;
        // The action may release Core; keep nothing borrowed from `dev`.
        const action: []const u8 = if (std.mem.eql(u8, dev.state, "on")) "start" else "stop";
        const services = try alloc.dupe(u8, dev.bound_services orelse "");
        defer alloc.free(services);
        const names = try serviceNames(alloc, services);
        defer alloc.free(names);
        for (names) |service| {
            const run = self.service_action orelse return error.NotReady;
            run(self.action_ctx orelse return error.NotReady, alloc, action, service) catch |err|
                std.log.warn("bound service '{s}' action failed: {}", .{ service, err });
        }
    }

    /// Core held. Wait until no other request uses the device, then claim it.
    fn acquire(self: *PowerCtx, name: []const u8) !*Device {
        while (true) {
            const dev = self.findDevice(name) orelse return error.NotFound;
            if (!dev.busy) {
                dev.busy = true;
                return dev;
            }
            const core = self.core orelse return error.NotReady;
            self.idle.waitUncancelable(self.io.?, &core.mutex);
        }
    }

    fn release(self: *PowerCtx, name: []const u8) void {
        if (self.findDevice(name)) |dev| dev.busy = false;
        if (self.io) |io| self.idle.broadcast(io);
        self.wakeTimer();
    }

    /// Trusted callers may force a request past the printing lock.
    pub fn processDevice(self: *PowerCtx, name: []const u8, action: []const u8, force: bool, alloc: std.mem.Allocator) ![:0]const u8 {
        return self.processDeviceKeyed(name, action, force, alloc, null);
    }

    /// processDevice with a bounded `toggle` replay ledger: when `idem_key`
    /// is set (HTTP Idempotency-Key for a toggle), a repeat returns the
    /// recorded result without flipping again. The device stays claimed from
    /// the check to the record, so concurrent duplicates cannot both proceed.
    /// Keyless calls are unguarded. Only successful toggles are recorded; a
    /// failed request may be retried.
    pub fn processDeviceKeyed(self: *PowerCtx, name: []const u8, action: []const u8, force: bool, alloc: std.mem.Allocator, idem_key: ?[]const u8) ![:0]const u8 {
        const dev_name = try alloc.dupe(u8, name);
        defer alloc.free(dev_name);
        const target = try self.acquire(dev_name);
        defer self.release(dev_name);
        const id = if (idem_key) |key| ToggleLedger.id(key, dev_name) else null;
        if (id) |repeat| if (self.toggles.find(repeat)) |state| return state;
        const state = try processRequest(self, target, action, alloc, force);
        if (id) |fresh| self.toggles.record(self.gpa, fresh, state);
        return state;
    }

    /// Set the boot baseline (Moonraker `_set_initial_state`). Runtime callers
    /// hold Core after validating bound services. GPIO lines are driven here,
    /// off when no `initial_state` is configured, so a reported "off" is the
    /// level on the pin. Other devices are left to the timer worker: their
    /// transport may be down and must not delay startup. A failed device is
    /// left in "error". Devices are driven in name order.
    pub fn applyInitialStates(self: *PowerCtx) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const names = sortedKeys(alloc, self.devices) catch |err| {
            std.log.warn("power initial states not applied: {}", .{err});
            return;
        };
        for (names) |name| {
            const dev = self.findDevice(name) orelse continue;
            if (dev.disabled) continue;
            const transmitter = if (dev.driver) |driver| driver.kind == .rf else false;
            if (dev.initial_state == null and dev.gpio_pin == null and !transmitter) continue;
            if (dev.driver != null or dev.on_url != null or dev.off_url != null) {
                dev.pending_initial = true;
                continue;
            }
            self.applyInitialState(name, alloc) catch |err|
                std.log.warn("power device '{s}' initial state failed: {}", .{ name, err });
        }
        self.wakeTimer();
    }

    fn applyInitialState(self: *PowerCtx, name: []const u8, alloc: std.mem.Allocator) !void {
        const dev = try self.acquire(name);
        defer self.release(name);
        const configured = dev.initial_state != null;
        const target = dev.initial_state orelse "off";
        const on = std.mem.eql(u8, target, "on");
        if (dev.gpio_pin != null or !std.mem.eql(u8, dev.state, target)) try self.setPower(alloc, name, on);
        if (configured) try self.processServices(name, alloc);
        emitPowerChanged(self, alloc, self.findDevice(name) orelse return error.NotFound);
    }

    /// Drive a device's sysfs line. No-op without a configured pin or when io is
    /// not wired (unit-test path).
    fn driveGpio(self: *PowerCtx, dev: *const Device, on: bool) !void {
        const io = self.io orelse return;
        const pin = dev.gpio_pin orelse return;
        const g = gpio_sysfs.SysfsGpio{ .io = io, .root = self.gpio_root };
        // active_low: "on" places a LOW level on the line.
        try g.setValue(pin, on != dev.gpio_active_low);
    }

    /// HTTP GET `url` (borrowed from `alloc`, not from a device) with Core
    /// released. Returns the body in `alloc`, or null when io is not wired.
    /// A `status` query is sent once: the timer worker repeats it, and retrying
    /// here would keep the device claimed for longer.
    fn deviceGet(self: *PowerCtx, alloc: std.mem.Allocator, url: []const u8, authorization: ?[]const u8, status: bool) !?[]u8 {
        const io = self.io orelse return null;
        const body = try alloc.alloc(u8, max_response_bytes);
        const basic = [1]std.http.Header{.{ .name = "authorization", .value = try alloc.dupe(u8, authorization orelse "") }};
        if (self.core) |core| core.unlock(io);
        defer if (self.core) |core| core.lock(io);
        const headers = basic[0..@intFromBool(authorization != null)];
        return if (status) try deviceRequestHeaders(self.gpa, io, .GET, url, null, headers, http_timeout, body, null) else try requestWithRetry(self.gpa, io, .GET, url, null, headers, body, null);
    }

    /// Core held; released for the exchange. Broker and Klippy updates for the
    /// device are ignored only while the driver itself is consuming them.
    fn runDriver(self: *PowerCtx, name: []const u8, driver: native.Driver, alloc: std.mem.Allocator, on: ?bool) !bool {
        const io = self.io orelse return error.NotReady;
        var links = self.links;
        links.root = self.gpio_root;
        if (self.findDevice(name)) |dev| dev.exchanging = true;
        defer if (self.findDevice(name)) |dev| {
            dev.exchanging = false;
        };
        if (self.core) |core| core.unlock(io);
        defer if (self.core) |core| core.lock(io);
        return driver.run(links, io, alloc, on);
    }

    /// Switch device `name` on or off: drive its GPIO line or send its on/off
    /// URL, then record the new state. On a device failure the state becomes
    /// "error" and `error.DeviceRequestFailed` is returned. `name` must not
    /// borrow from a device: Core is released during HTTP. The caller has
    /// checked the printing lock; a print that starts during the request does
    /// not undo the switch, so the result is recorded regardless.
    fn setPower(self: *PowerCtx, alloc: std.mem.Allocator, name: []const u8, on: bool) !void {
        const dev = self.findDevice(name) orelse return error.NotFound;
        if (dev.disabled) return error.DeviceRequestFailed;
        dev.requested_state = if (on) "on" else "off";
        if (dev.driver) |driver| {
            const actual = self.runDriver(name, driver, alloc, on) catch |err| {
                self.recordError(name, err);
                try self.setStateForced(name, "error", true);
                return error.DeviceRequestFailed;
            };
            return self.recordPower(name, actual);
        }
        const url: ?[]const u8 = if (on) dev.on_url else dev.off_url;
        if (dev.configured and (self.io == null or (url == null and dev.gpio_pin == null))) {
            try self.setStateForced(name, "error", true);
            return error.DeviceRequestFailed;
        }
        const owned_url = if (url) |u| try alloc.dupe(u8, u) else null;
        var actual = on;
        const ok = blk: {
            self.driveGpio(dev, on) catch |err| {
                std.log.warn("power device '{s}' gpio drive failed: {}", .{ name, err });
                self.recordError(name, err);
                break :blk false;
            };
            if (dev.response_template != null and self.io != null) {
                const result = self.genericRequest(alloc, name, if (on) "on" else "off") catch |err| {
                    self.recordError(name, err);
                    break :blk false;
                };
                actual = std.mem.eql(u8, result, "on");
            } else if (owned_url) |u| _ = self.deviceGet(alloc, u, dev.authorization, false) catch |err| {
                std.log.warn("power device '{s}' http request failed: {}", .{ name, err });
                self.recordError(name, err);
                break :blk false;
            };
            break :blk true;
        };
        if (!ok) {
            try self.setStateForced(name, "error", true);
            return error.DeviceRequestFailed;
        }
        return self.recordPower(name, actual);
    }

    fn recordPower(self: *PowerCtx, name: []const u8, on: bool) !void {
        try self.setStateForced(name, if (on) "on" else "off", true);
        const dev = self.findDevice(name) orelse return error.NotFound;
        dev.auto_off_at = if (!on) null else if (dev.timer) |timer| self.now() + timer else null;
    }

    /// Record a state query. A device that never answered stays "init"; the
    /// first failure of one that did is logged, not every poll.
    fn recordStatus(self: *PowerCtx, name: []const u8, before: []const u8, actual: ?bool) !void {
        const dev = self.findDevice(name) orelse return error.NotFound;
        const state = if (actual) |on| (if (on) "on" else "off") else if (dev.awaiting_status) "init" else "error";
        if (actual == null and !std.mem.eql(u8, before, state))
            std.log.warn("power device '{s}' status request failed: {s}", .{ name, dev.request_error orelse "" });
        if (actual != null) if (dev.poll_interval) |interval| {
            dev.next_poll = self.now() + interval;
        };
        try self.setStateForced(name, state, true);
    }

    fn recordError(self: *PowerCtx, name: []const u8, err: anyerror) void {
        if (self.findDevice(name)) |dev| dev.request_error = @errorName(err);
    }

    fn genericRequest(self: *PowerCtx, alloc: std.mem.Allocator, name: []const u8, command: []const u8) ![]const u8 {
        const dev = self.findDevice(name) orelse return error.NotFound;
        const url = try alloc.dupe(u8, if (std.mem.eql(u8, command, "status")) dev.status_url orelse return error.InvalidParams else if (std.mem.eql(u8, command, "on")) dev.on_url orelse return error.InvalidParams else dev.off_url orelse return error.InvalidParams);
        var request_storage: [max_request_template_bytes]u8 = undefined;
        var request_alloc = std.heap.FixedBufferAllocator.init(&request_storage);
        var request = GenericRequest{ .ctx = self, .alloc = request_alloc.allocator(), .url = url, .default_url = url, .authorization = if (dev.authorization) |value| try alloc.dupe(u8, value) else null };
        var vars: std.json.ObjectMap = .empty;
        var marker: std.json.ObjectMap = .empty;
        try marker.put(alloc, "__native", .{ .string = "http_request" });
        try vars.put(alloc, "http_request", .{ .object = marker });
        try vars.put(alloc, "command", .{ .string = command });
        var urls: std.json.ObjectMap = .empty;
        try urls.put(alloc, "on", .{ .string = try alloc.dupe(u8, dev.on_url orelse "") });
        try urls.put(alloc, "off", .{ .string = try alloc.dupe(u8, dev.off_url orelse "") });
        try urls.put(alloc, "status", .{ .string = try alloc.dupe(u8, dev.status_url orelse "") });
        try vars.put(alloc, "urls", .{ .object = urls });
        if (dev.parsed_request_template) |*template| {
            _ = template.renderText(alloc, vars, .{ .ctx = &request, .call = GenericRequest.call }) catch |err| return request.failure orelse err;
            if (!request.sent) return error.NoHttpResponse;
        } else try request.send(.GET, url, null, &.{});
        if (request.response_error) |err| return err;
        const response_template = &(dev.parsed_response_template orelse return error.InvalidParams);
        const response = try response_template.renderText(alloc, vars, .{ .ctx = &request, .call = GenericRequest.call });
        if (unicode_case.eqlFoldToken(response, "on")) return "on";
        if (unicode_case.eqlFoldToken(response, "off")) return "off";
        return error.InvalidTemplateResult;
    }

    /// Get a device by name (borrowed pointer into the map).
    pub fn findDevice(self: *PowerCtx, name: []const u8) ?*Device {
        return self.devices.getPtr(name);
    }

    /// Update a device's state in-place. `force` admits the move past the
    /// `locked_while_printing` rule on either driven-state move: internal
    /// drivers that already checked the lock (or were trusted to skip it)
    /// pass true; the public `setState` below never does.
    fn setStateForced(self: *PowerCtx, name: []const u8, new_state: []const u8, force: bool) !void {
        const dev = self.devices.getPtr(name) orelse return error.NotFound;
        const state = canonicalState(new_state) orelse return error.InvalidParams;
        const drives = isDriven(new_state);
        if (!force and drives and isDriven(dev.state) and !std.mem.eql(u8, dev.state, new_state))
            try self.checkPrintingLock(dev);
        dev.state = state;
        if (drives) dev.awaiting_status = false;
    }

    /// Update a device's state in-place, enforcing the
    /// `locked_while_printing` rule for moves between the driven states
    /// ("on"/"off"): a locked device mid-print cannot be recorded as
    /// switched through this entry point. Moves into the reported states
    /// ("init"/"error") and same-state writes stay unrestricted: they
    /// record what the device reported and never drive it. Callers that
    /// already enforced the lock inside a driven operation keep using
    /// `setStateForced` so a trusted `force` request is not re-rejected.
    pub fn setState(self: *PowerCtx, name: []const u8, new_state: []const u8) !void {
        return self.setStateForced(name, new_state, false);
    }

    /// Reject a mutating request on a `locked_while_printing` device during a
    /// print, matching Moonraker's `process_request` lock check.
    pub fn checkPrintingLock(self: *const PowerCtx, dev: *const Device) !void {
        if (!dev.locked_while_printing) return;
        const check = self.printing_check orelse return;
        if (check(self.printing_ctx orelse return)) return error.PrinterLocked;
    }

    /// Add or replace a device, copying all configuration strings.
    /// `opts.state` must satisfy the same rule as `setState`, and
    /// `opts.initial_state` must be on/off when set (the only values
    /// `applyInitialStates` acts on); a rejected replacement leaves the
    /// existing device untouched. Timer fields obey the same rules
    /// `configure` enforces via `configFloat`: finite, shutdown delay
    /// >= 0, restart delay and timer > 0. Otherwise scheduled
    /// off/restart deadlines fire at once, never, or never compare.
    pub fn addDevice(self: *PowerCtx, opts: Device) !void {
        if (canonicalState(opts.state) == null) return error.InvalidParams;
        if (opts.initial_state) |initial| if (!isDriven(initial)) return error.InvalidParams;
        if (!std.math.isFinite(opts.off_when_shutdown_delay) or opts.off_when_shutdown_delay < 0) return error.InvalidParams;
        if (!std.math.isFinite(opts.restart_delay) or opts.restart_delay <= 0) return error.InvalidParams;
        if (opts.timer) |timer| {
            if (!std.math.isFinite(timer) or timer <= 0) return error.InvalidParams;
        }
        if (!self.devices.contains(opts.name) and self.devices.count() >= max_devices) return error.ServiceUnavailable;
        const k = try self.gpa.dupe(u8, opts.name);
        errdefer self.gpa.free(k);
        var dev = try opts.dupe(self.gpa);
        errdefer dev.deinit(self.gpa);
        dev.order = if (self.devices.getPtr(opts.name)) |prior| prior.order else self.devices.count();
        // Parse once at add time (configure already validated). Devices
        // added directly in tests pass templates too.
        if (dev.request_template) |source| dev.parsed_request_template = try templates.Template.init(self.gpa, source);
        if (dev.response_template) |source| dev.parsed_response_template = try templates.Template.init(self.gpa, source);
        if (try self.devices.fetchPut(k, dev)) |prior| {
            self.gpa.free(k); // Replacements retain the map's existing key.
            var old = prior.value;
            old.deinit(self.gpa);
        }
    }
};

const GenericRequest = struct {
    ctx: *PowerCtx,
    alloc: std.mem.Allocator,
    url: []const u8,
    default_url: []const u8,
    /// Sent with every request; `reset` and `set_headers` do not clear it.
    authorization: ?[]const u8 = null,
    method: std.http.Method = .GET,
    payload: ?Payload = null,
    headers: std.ArrayList(std.http.Header) = .empty,
    body: [max_response_bytes]u8 = undefined,
    /// The last answer; `response_error` is set without one.
    response: Reply = .{},
    response_url: []const u8 = "",
    response_error: ?anyerror = null,
    sent: bool = false,
    failure: ?anyerror = null,

    const Payload = struct { text: []const u8, json: bool };

    /// An error status or an unreachable device is a response, which the
    /// template may inspect. `response_error` tells.
    fn send(self: *GenericRequest, method: std.http.Method, url: []const u8, payload: ?Payload, headers: []const std.http.Header) !void {
        const io = self.ctx.io orelse return error.NotReady;
        const json = if (payload) |body| body.json else false;
        var all: std.ArrayList(std.http.Header) = try .initCapacity(self.alloc, headers.len + 2);
        defer all.deinit(self.alloc);
        for (headers) |header| if (!json or !std.ascii.eqlIgnoreCase(header.name, "content-type")) all.appendAssumeCapacity(header);
        if (json) all.appendAssumeCapacity(.{ .name = "content-type", .value = "application/json" });
        if (self.authorization) |value| all.appendAssumeCapacity(.{ .name = "authorization", .value = value });
        self.response_url = try self.alloc.dupe(u8, url);
        self.response = .{};
        self.response_error = null;
        self.sent = true;
        if (self.ctx.core) |core| core.unlock(io);
        defer if (self.ctx.core) |core| core.lock(io);
        _ = requestWithRetry(self.ctx.gpa, io, method, url, if (payload) |body| body.text else null, all.items, &self.body, &self.response) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
            self.response_error = err;
        };
        // The template may keep an answer and its URL while it sends another.
        self.response.body = try self.alloc.dupe(u8, self.response.body);
    }

    /// Free a setter-owned url, sparing the borrowed default url (initial
    /// value / reset target). In production self.alloc is a fixed buffer
    /// (genericRequest) whose free is a no-op; in tests the same alloc
    /// owns the slice and needs the free on replacement.
    fn freeOwnedUrl(self: *GenericRequest) void {
        if (self.url.ptr != self.default_url.ptr) self.alloc.free(self.url);
    }

    fn setUrl(self: *GenericRequest, url: []const u8) !void {
        const owned = try self.alloc.dupe(u8, url);
        self.freeOwnedUrl();
        self.url = owned;
    }

    fn setBody(self: *GenericRequest, body: std.json.Value) error{OutOfMemory}!void {
        const owned = try encodeBody(self.alloc, body);
        if (self.payload) |old| self.alloc.free(old.text);
        self.payload = owned;
    }

    /// A string is sent as is, null is no body, the rest becomes JSON.
    fn encodeBody(alloc: std.mem.Allocator, body: std.json.Value) error{OutOfMemory}!?Payload {
        return switch (body) {
            .null => null,
            .string => |text| .{ .text = try alloc.dupe(u8, text), .json = false },
            else => .{ .text = try std.json.Stringify.valueAlloc(alloc, body, .{}), .json = true },
        };
    }

    fn parseMethod(value: std.json.Value) error{EvalError}!std.http.Method {
        var buf: [16]u8 = undefined;
        if (value != .string or value.string.len > buf.len) return error.EvalError;
        return std.meta.stringToEnum(std.http.Method, std.ascii.upperString(&buf, value.string)) orelse error.EvalError;
    }

    fn marker(self: *const GenericRequest, alloc: std.mem.Allocator) !std.json.Value {
        var object: std.json.ObjectMap = .empty;
        try object.put(alloc, "__native", .{ .string = "response" });
        try object.put(alloc, "text", .{ .string = self.response.body });
        try object.put(alloc, "content", .{ .string = self.response.body });
        try object.put(alloc, "status_code", .{ .integer = @backingInt(self.response.status) });
        try object.put(alloc, "url", .{ .string = self.response_url });
        return .{ .object = object };
    }

    fn call(raw: *anyopaque, name: []const u8, args: []const std.json.Value, kwargs: std.json.ObjectMap, alloc: std.mem.Allocator) templates.RenderError!std.json.Value {
        const self: *GenericRequest = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, name, "async_sleep")) {
            if (args.len != 1) return error.EvalError;
            const seconds: f64 = switch (args[0]) {
                .integer => |n| @floatFromInt(n),
                .float => |n| n,
                else => return error.EvalError,
            };
            if (!std.math.isFinite(seconds) or seconds < 0 or seconds > std.time.s_per_day) return error.EvalError;
            const io = self.ctx.io orelse return error.EvalError;
            if (self.ctx.core) |core| core.unlock(io);
            defer if (self.ctx.core) |core| core.lock(io);
            io.sleep(.fromMilliseconds(@intFromFloat(seconds * std.time.ms_per_s)), .awake) catch return error.EvalError;
            return .null;
        }
        if (std.mem.eql(u8, name, "http_request.send")) {
            if (args.len != 0) return error.EvalError;
            const method = if (kwargs.get("method")) |value| try parseMethod(value) else self.method;
            const url = if (kwargs.get("url")) |value| (if (value == .string) value.string else return error.EvalError) else self.url;
            const payload = if (kwargs.get("body")) |value| try encodeBody(alloc, value) else self.payload;
            var headers = self.headers.items;
            if (kwargs.get("headers")) |value| {
                if (value != .object) return error.EvalError;
                headers = try alloc.alloc(std.http.Header, value.object.count());
                for (headers, value.object.keys(), value.object.values()) |*header, key, text| {
                    if (text != .string or !validHeader(key, text.string)) return error.EvalError;
                    header.* = .{ .name = key, .value = text.string };
                }
            }
            self.send(method, url, payload, headers) catch |err| {
                self.failure = err;
                return error.EvalError;
            };
            return self.marker(alloc);
        }
        if (std.mem.eql(u8, name, "http_request.last_response")) return if (self.sent) self.marker(alloc) else .null;
        if (std.mem.eql(u8, name, "response.json")) return templates.parseJson(alloc, self.response.body);
        if (std.mem.eql(u8, name, "response.text")) return .{ .string = self.response.body };
        if (std.mem.eql(u8, name, "response.has_error")) return .{ .bool = self.response_error != null };
        if (std.mem.eql(u8, name, "response.raise_for_status")) {
            self.failure = self.response_error orelse return .null;
            return error.EvalError;
        }
        if (std.mem.eql(u8, name, "http_request.set_method")) {
            if (args.len != 1) return error.EvalError;
            self.method = try parseMethod(args[0]);
        } else if (std.mem.eql(u8, name, "http_request.set_url")) {
            if (args.len != 1 or args[0] != .string) return error.EvalError;
            try self.setUrl(args[0].string);
        } else if (std.mem.eql(u8, name, "http_request.set_body")) {
            if (args.len != 1) return error.EvalError;
            try self.setBody(args[0]);
        } else if (std.mem.eql(u8, name, "http_request.add_header")) {
            if (args.len != 2 or args[0] != .string or args[1] != .string) return error.EvalError;
            try self.addHeader(args[0].string, args[1].string);
        } else if (std.mem.eql(u8, name, "http_request.set_headers")) {
            if (args.len != 1 or args[0] != .object) return error.EvalError;
            self.clearHeaders();
            var it = args[0].object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .string) return error.EvalError;
                try self.addHeader(entry.key_ptr.*, entry.value_ptr.string);
            }
        } else if (std.mem.eql(u8, name, "http_request.reset")) {
            self.method = .GET;
            self.freeOwnedUrl();
            self.url = self.default_url;
            try self.setBody(.null);
            self.clearHeaders();
        } else return error.EvalError;
        return .null;
    }

    fn clearHeaders(self: *GenericRequest) void {
        for (self.headers.items) |h| {
            self.alloc.free(h.name);
            self.alloc.free(h.value);
        }
        self.headers.clearRetainingCapacity();
    }

    /// Set a header, replacing one of the same name.
    fn addHeader(self: *GenericRequest, name: []const u8, value: []const u8) templates.RenderError!void {
        if (!validHeader(name, value)) return error.EvalError;
        const owned = try self.alloc.dupe(u8, value);
        errdefer self.alloc.free(owned);
        for (self.headers.items) |*header| if (std.ascii.eqlIgnoreCase(header.name, name)) {
            self.alloc.free(header.value);
            header.value = owned;
            return;
        };
        try self.headers.ensureUnusedCapacity(self.alloc, 1);
        self.headers.appendAssumeCapacity(.{ .name = try self.alloc.dupe(u8, name), .value = owned });
    }

    fn validHeader(name: []const u8, value: []const u8) bool {
        for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
        for (value) |byte| if ((byte < 32 and byte != '\t') or byte == 127) return false;
        return name.len != 0;
    }
};

/// Sleeps until the next deadline or `timer_wake`; idle devices cost no wakeups.
fn timerWorker(ctx: *PowerCtx) void {
    const io = ctx.io orelse return;
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    while (!ctx.timer_stop.isSet()) {
        const delay = blk: {
            if (ctx.core) |core| core.lock(io);
            defer if (ctx.core) |core| core.unlock(io);
            // Under Core, so every wake before this point is reflected in the
            // result. `stopTimerWorker` also cancels the wait below.
            ctx.timer_wake.reset();
            break :blk ctx.startDue(io, &tasks);
        };
        if (ctx.timer_stop.isSet()) return;
        if (delay) |seconds| {
            _ = sleep.untilStopped(io, .fromNanoseconds(std.math.lossyCast(i96, @ceil(seconds * std.time.ns_per_s))), &ctx.timer_wake);
        } else ctx.timer_wake.wait(io) catch {};
    }
}

/// Bound service names with `.service` removed, each once, borrowed from `raw`.
fn serviceNames(alloc: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    var names: std.array_hash_map.String(void) = .empty;
    defer names.deinit(alloc);
    var tokens = std.mem.tokenizeAny(u8, raw, ",\n");
    while (tokens.next()) |token| {
        var name = std.mem.trim(u8, token, " \t\r");
        if (std.mem.endsWith(u8, name, ".service")) name = name[0 .. name.len - ".service".len];
        if (name.len != 0) try names.put(alloc, name, {});
    }
    return alloc.dupe([]const u8, names.keys());
}

fn isDriven(state: []const u8) bool {
    return std.mem.eql(u8, state, "on") or std.mem.eql(u8, state, "off");
}

fn reached(deadline: ?f64, now_seconds: f64) bool {
    return if (deadline) |at| at <= now_seconds else false;
}

/// Whether a change seen outside an on/off request runs services and restarts.
/// Learning the state of an uninitialized device only notifies.
fn externalActions(dev: *const Device, before: []const u8) bool {
    return !dev.restrict_action_processing and !std.mem.eql(u8, before, "init");
}

fn configBool(cfg: *const Config, section: []const u8, option: []const u8, default: bool) !bool {
    return cfg.getBoolean(section, option) catch |err| if (err == error.NoOption) default else return err;
}

fn configFloat(cfg: *const Config, section: []const u8, option: []const u8, default: f64, minimum: f64) !f64 {
    const value = cfg.getFloat(section, option) catch |err| if (err == error.NoOption) default else return err;
    if (value < minimum) return cfg.reject(option, error.InvalidValue);
    return value;
}

// --- Device info shape ---

/// Build the per-device info object matching PowerDevice.get_device_info():
///   { device, status, locked_while_printing, type }
/// and, for a Klipper device, `is_shutdown`.
pub fn buildDeviceInfo(alloc: std.mem.Allocator, dev: *const Device) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "device", .{ .string = dev.name });
    try obj.put(alloc, "status", .{ .string = dev.state });
    try obj.put(alloc, "locked_while_printing", .{ .bool = dev.locked_while_printing });
    try obj.put(alloc, "type", .{ .string = dev.type_str });
    if (std.mem.eql(u8, dev.type_str, "klipper_device")) try obj.put(alloc, "is_shutdown", .{ .bool = dev.is_shutdown });
    return .{ .object = obj };
}

// --- Notification ---

/// Emit `notify_power_changed` with the device info payload.
/// Uses emitLocked: handlers run under the held Core lock.
fn emitPowerChanged(ctx: *PowerCtx, alloc: std.mem.Allocator, dev: *const Device) void {
    const bus = ctx.bus orelse return;
    const io = ctx.io orelse return;
    const info = buildDeviceInfo(alloc, dev) catch |err| {
        std.log.warn("power change notification for device '{s}' aborted, info build failed: {s}", .{ dev.name, @errorName(err) });
        return;
    };
    var arr: std.json.Array = .init(alloc);
    arr.append(info) catch |err| {
        std.log.warn("power change notification for device '{s}' aborted, payload assembly failed: {s}", .{ dev.name, @errorName(err) });
        return;
    };
    bus.emitLocked(io, notify.names.power_changed, .{ .array = arr }) catch |err|
        std.log.warn("power change notification failed for device '{s}': {s}", .{ dev.name, @errorName(err) });
}

// --- Protocol helpers ---

/// Parse a status reply into on (true) / off (false); null when unrecognised.
/// Shelly reads `ison` (shelly.py `_send_status_request`); Tasmota reads the
/// `POWER<id>` or `POWER` key, ON/OFF in any case (tasmota.py). Other types
/// accept a body that names exactly one of on/off.
pub fn parseStatus(alloc: std.mem.Allocator, type_str: []const u8, body: []const u8) ?bool {
    if (std.mem.eql(u8, type_str, "shelly") or std.mem.eql(u8, type_str, "tasmota")) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch return null;
        if (parsed != .object) return null;
        if (std.mem.eql(u8, type_str, "shelly")) {
            const ison = parsed.object.get("ison") orelse return null;
            return if (ison == .bool) ison.bool else null;
        }
        var it = parsed.object.iterator();
        while (it.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, "POWER") or entry.value_ptr.* != .string) continue;
            const value = entry.value_ptr.string;
            if (unicode_case.eqlFoldToken(value, "on")) return true;
            if (unicode_case.eqlFoldToken(value, "off")) return false;
        }
        return null;
    }
    const has_on = std.mem.find(u8, body, "\"on\"") != null or std.mem.find(u8, body, "ON") != null;
    const has_off = std.mem.find(u8, body, "\"off\"") != null or std.mem.find(u8, body, "OFF") != null;
    if (has_on == has_off) return null;
    return has_on;
}

// --- State machine ---

/// Apply a power request ("on" | "off" | "toggle" | "status") to a device and
/// return the resulting state, which is static.
/// A status request with a `status_url` refreshes the state from the device; a
/// failed or unrecognised reply sets "error" (Moonraker `refresh_status`).
fn processRequest(ctx: *PowerCtx, dev: *Device, req: []const u8, alloc: std.mem.Allocator, force: bool) ![:0]const u8 {
    // Device HTTP releases Core, which may replace `dev`; work by name.
    const name = try alloc.dupe(u8, dev.name);
    const before = dev.state;
    if (dev.disabled) {
        if (std.mem.eql(u8, req, "status")) return "error";
        return error.DeviceRequestFailed;
    }
    if (dev.driver) |driver| {
        if (driver.kind == .klipper_device and dev.is_shutdown) {
            if (std.mem.eql(u8, req, "status")) return "error";
            return error.DeviceRequestFailed;
        }
        const refresh = driver.kind != .mqtt or (driver.opt("query_topic") != null and
            (try driver.flag("query_after_command") or !isDriven(before)));
        if (driver.kind != .rf and refresh) {
            const actual: ?bool = ctx.runDriver(name, driver, alloc, null) catch |err| blk: {
                ctx.recordError(name, err);
                break :blk null;
            };
            try ctx.recordStatus(name, before, actual);
        }
    } else if (dev.status_url != null) {
        if (ctx.io != null) {
            const actual: ?bool = queryUrl(ctx, dev, name, alloc) catch |err| blk: {
                ctx.recordError(name, err);
                break :blk null;
            };
            try ctx.recordStatus(name, before, actual);
        }
    }
    const current = ctx.findDevice(name) orelse return error.NotFound;
    if (std.mem.eql(u8, req, "status")) {
        if (!std.mem.eql(u8, before, current.state)) try ctx.processChanged(name, alloc, externalActions(current, before));
        return (ctx.findDevice(name) orelse return error.NotFound).state;
    }
    // Resolve "toggle" to the opposite of the current state. A device in
    // "init"/"error" was never confirmed on or off, so it has no opposite
    // to toggle to: reject rather than silently reporting a state that
    // was never driven (the old else-branch resolved toggle of an
    // unknown-state device to "off", matching no action and succeeding
    // as a no-op). Status queries remain the way to re-read such a device.
    const action: []const u8 = blk: {
        if (!std.mem.eql(u8, req, "toggle")) break :blk req;
        if (std.mem.eql(u8, current.state, "off")) break :blk "on";
        if (std.mem.eql(u8, current.state, "on")) break :blk "off";
        return error_text.fail(error.InvalidParams, "Cannot toggle {s}: its state is {s}", .{ name, current.state });
    };
    if (!isDriven(action)) return error.InvalidParams;
    if (current.configured and current.driver == null and current.gpio_pin == null and (if (std.mem.eql(u8, action, "on")) current.on_url else current.off_url) == null) return error.DeviceRequestFailed;
    const unchanged = std.mem.eql(u8, action, current.state);
    if (!unchanged) {
        if (!force) try ctx.checkPrintingLock(current);
        try ctx.setPower(alloc, name, std.mem.eql(u8, action, "on"));
    }
    const dev_now = ctx.findDevice(name) orelse return error.NotFound;
    // An explicit request supersedes an initial state still waiting for its transport.
    dev_now.pending_initial = false;
    if (!unchanged or !std.mem.eql(u8, before, dev_now.state)) try ctx.processChanged(name, alloc, !unchanged or externalActions(dev_now, before));
    return (ctx.findDevice(name) orelse return error.NotFound).state;
}

/// Core held; released for the request.
fn queryUrl(ctx: *PowerCtx, dev: *const Device, name: []const u8, alloc: std.mem.Allocator) !bool {
    if (dev.response_template != null) return std.mem.eql(u8, try ctx.genericRequest(alloc, name, "status"), "on");
    const type_str = try alloc.dupe(u8, dev.type_str);
    const body = try ctx.deviceGet(alloc, try alloc.dupe(u8, dev.status_url.?), dev.authorization, true) orelse return error.NotReady;
    return parseStatus(alloc, type_str, body) orelse error.InvalidResponse;
}

/// The entry of `actions` that `text` spells. The protocol-token fold (either
/// Python case direction) accepts spellings such as "oﬀ", as Moonraker does.
pub fn canonicalAction(text: []const u8, actions: []const []const u8) ?[]const u8 {
    for (actions) |action| if (unicode_case.eqlFoldToken(text, action)) return action;
    return null;
}

/// The refusal of an action that `canonicalAction` does not know.
pub fn invalidAction(alloc: std.mem.Allocator, requested: []const u8) error{ InvalidParams, OutOfMemory } {
    const action = try unicode_case.lower(alloc, requested);
    defer alloc.free(action);
    return error_text.fail(error.InvalidParams, "Invalid requested action '{s}'", .{action});
}

// --- GET /machine/device_power/devices → machine.device_power.devices ---

/// Returns `{ "devices": [ buildDeviceInfo(), ... ] }`.
/// Without configured devices the list is empty, matching Moonraker when no
/// `[power <name>]` sections are present.
pub fn handleDevices(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *PowerCtx = @ptrCast(@alignCast(ctx_ptr));
    var arr: std.json.Array = .init(alloc);
    const devices = try alloc.alloc(*const Device, ctx.devices.count());
    var it = ctx.devices.valueIterator();
    for (devices) |*dev| dev.* = it.next().?;
    std.mem.sort(*const Device, devices, {}, struct {
        fn before(_: void, a: *const Device, b: *const Device) bool {
            return a.order < b.order;
        }
    }.before);
    for (devices) |dev| try arr.append(try buildDeviceInfo(alloc, dev));
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "devices", .{ .array = arr });
    return .{ .object = obj };
}

// ---------------------------------------------------------------------------
// GET /machine/device_power/device?device=  → machine.device_power.get_device
// POST /machine/device_power/device?device=&action=  → machine.device_power.post_device
// ---------------------------------------------------------------------------

/// Shared handler for GET + POST /machine/device_power/device.
/// GET → returns { "<device>": "<state>" } (status query).
/// POST → requires `action` in [on|off|toggle], returns { "<device>": "<new_state>" }.
pub fn handleSingleDevice(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *PowerCtx = @ptrCast(@alignCast(ctx_ptr));
    const dev_name = try webreq.required([]const u8, params, "device");
    if (ctx.findDevice(dev_name) == null) return error_text.failWith(error.NotFound, .bad_request, "No valid device named {s}", .{dev_name});
    // GET = status query; POST applies `action` (on/off/toggle). Key on the
    // transport's injected `_method`, NOT on whether `action` is present:
    // otherwise `GET ...?action=on` would power the device on (unsafe method).
    const is_post = if (try webreq.optional([]const u8, params, "_method")) |m| std.mem.eql(u8, m, "POST") else false;
    const action: []const u8 = if (is_post) blk: {
        const requested = try webreq.required([]const u8, params, "action");
        break :blk canonicalAction(requested, &.{ "on", "off", "toggle" }) orelse return invalidAction(alloc, requested);
    } else "status";

    // `toggle` is relative, not absolute: a lost-response retry with the
    // same HTTP Idempotency-Key would flip the device back. The key is
    // checked and recorded inside processDeviceKeyed while the device stays
    // claimed, so concurrent duplicates serialize.
    // Keyless calls keep Moonraker toggle-each-time behavior. `on`/`off`
    // are absolute and need no ledger.
    const idem: ?[]const u8 = if (std.mem.eql(u8, action, "toggle"))
        (webreq.optional([]const u8, params, jsonrpc.idempotency_key_key) catch null)
    else
        null;
    const result_state = ctx.processDeviceKeyed(dev_name, action, false, alloc, if (idem) |k| (if (k.len == 0) null else k) else null) catch |err|
        return requestFailure(ctx, params, dev_name, action, err, alloc);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, dev_name, .{ .string = result_state });
    return .{ .object = obj };
}

/// Put the device and the cause into the reply of a failed device request.
fn requestFailure(ctx: *PowerCtx, params: std.json.Value, name: []const u8, action: []const u8, err: anyerror, alloc: std.mem.Allocator) anyerror {
    if (err != error.DeviceRequestFailed) return err;
    const failed = ctx.findDevice(name) orelse return error.NotFound;
    const target = failed.requested_state orelse action;
    std.log.warn("power device '{s}' not switched to {s}: {s}", .{ name, target, failed.request_error orelse "no answer" });
    const message = try alloc.print("Error Setting Device Status: {s} to {s}", .{ name, target });
    return if (try jsonrpc.setErrorReply(alloc, params, .bad_request, message)) error.UpstreamRequestFailed else err;
}

// ---------------------------------------------------------------------------
// GET  /machine/device_power/status   → batch status
// POST /machine/device_power/on       → batch on
// POST /machine/device_power/off      → batch off
// ---------------------------------------------------------------------------

/// Batch handler: each param key is a device name (values are ignored by
/// Moonraker); keys starting with `_` are transport-injected and skipped.
/// Returns `{ "<device>": "<state>" | "device_not_found" }`. As in Moonraker,
/// the first device that cannot be switched fails the request and the devices
/// after it are left alone.
fn handleBatch(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator, action: []const u8) anyerror!std.json.Value {
    const ctx: *PowerCtx = @ptrCast(@alignCast(ctx_ptr));
    var out: std.json.ObjectMap = .empty;
    switch (params) {
        .object => |obj| {
            var it = obj.iterator();
            var device_count: usize = 0;
            while (it.next()) |entry| {
                const name = entry.key_ptr.*;
                if (std.mem.startsWith(u8, name, "_")) continue;
                device_count += 1;
                if (ctx.findDevice(name) != null) {
                    const state = ctx.processDevice(name, action, false, alloc) catch |err| {
                        // The generic reply takes the name from a `device` parameter.
                        if (err == error.PrinterLocked and try jsonrpc.setErrorReply(alloc, params, .bad_request, try alloc.print("Unable to change power for {s} while printing", .{name})))
                            return error.UpstreamRequestFailed;
                        return requestFailure(ctx, params, name, action, err, alloc);
                    };
                    try out.put(alloc, name, .{ .string = state });
                } else {
                    try out.put(alloc, name, .{ .string = "device_not_found" });
                }
            }
            // If nothing was requested (all keys were internal) it's an empty param set.
            if (device_count == 0) return error_text.fail(error.InvalidParams, "No arguments provided", .{});
        },
        else => return error_text.fail(error.InvalidParams, "No arguments provided", .{}),
    }
    return .{ .object = out };
}

pub fn handleStatus(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return handleBatch(ctx_ptr, params, alloc, "status");
}

pub fn handleOn(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return handleBatch(ctx_ptr, params, alloc, "on");
}

pub fn handleOff(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return handleBatch(ctx_ptr, params, alloc, "off");
}

// --- Registration ---

pub fn registerPower(reg: *Registry, ctx: *PowerCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(.{ .path = "/machine/device_power/devices", .methods = &.{.GET} }, c, handleDevices);
    try reg.registerEndpoint(.{ .path = "/machine/device_power/status", .methods = &.{.GET} }, c, handleStatus);
    try reg.registerEndpoint(.{ .path = "/machine/device_power/on", .methods = &.{.POST} }, c, handleOn);
    try reg.registerEndpoint(.{ .path = "/machine/device_power/off", .methods = &.{.POST} }, c, handleOff);
    try reg.registerEndpoint(.{ .path = "/machine/device_power/device", .methods = &.{ .GET, .POST } }, c, handleSingleDevice);
    try reg.dispatcher.registerEntry("set_device_power", .{ .ctx = c, .handler = handleRemotePower, .transports = &.{.INTERNAL} });
}

pub fn handleRemotePower(raw: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *PowerCtx = @ptrCast(@alignCast(raw));
    const name = try webreq.required([]const u8, params, "device");
    const state = if (params == .object) params.object.get("state") orelse return .null else return error.InvalidParams;
    const action: []const u8 = if (state == .bool) (if (state.bool) "on" else "off") else if (state == .string) blk: {
        const sv = state.string;
        if (unicode_case.eqlFoldToken(sv, "true") or unicode_case.eqlFoldToken(sv, "on")) break :blk "on";
        if (unicode_case.eqlFoldToken(sv, "false") or unicode_case.eqlFoldToken(sv, "off")) break :blk "off";
        if (unicode_case.eqlFoldToken(sv, "toggle")) break :blk "toggle";
        return .null;
    } else return .null;
    _ = try ctx.processDevice(name, action, (try webreq.optional(bool, params, "force")) orelse false, alloc);
    return .null;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn objParams(alloc: std.mem.Allocator, json_str: []const u8) !std.json.Value {
    const p = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    return p.value;
}

fn testCtx(alloc: std.mem.Allocator) PowerCtx {
    return PowerCtx.init(alloc, null);
}

fn alwaysPrinting(_: *anyopaque) bool {
    return true;
}

/// Loopback HTTP device double: accepts one connection, reads the request
/// head, optionally takes `core` (blocks while a handler holds it), then
/// writes `reply` (or nothing when null) and closes.
pub const DeviceDouble = struct {
    io: std.Io,
    server: std.Io.net.Server,
    reply: ?[]const u8,
    stall_after_reply: bool = false,
    core: ?*Core = null,
    /// Runs before the reply, while the client waits.
    on_request: ?*const fn (*DeviceDouble) void = null,
    request_line: [128]u8 = undefined,
    request_len: usize = 0,
    requests: usize = 0,

    pub fn bind(io: std.Io, reply: ?[]const u8) !DeviceDouble {
        var ip = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .io = io, .server = try ip.listen(io, .{ .reuse_address = true }), .reply = reply };
    }

    pub fn url(self: *const DeviceDouble, buf: []u8, path: []const u8) ![]const u8 {
        return std.mem.print(buf, "http://127.0.0.1:{d}{s}", .{ self.server.socket.address.getPort(), path });
    }

    pub fn serveOne(self: *DeviceDouble) void {
        _ = self.serveNext();
    }

    /// Answer every request until canceled.
    pub fn serveAll(self: *DeviceDouble) void {
        while (self.serveNext()) {}
    }

    fn serveNext(self: *DeviceDouble) bool {
        const stream = self.server.accept(self.io) catch return false;
        defer stream.close(self.io);
        var rbuf: [1024]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        const first = r.interface.takeDelimiterInclusive('\n') catch return false;
        self.request_len = @min(first.len, self.request_line.len);
        @memcpy(self.request_line[0..self.request_len], first[0..self.request_len]);
        while (r.interface.takeDelimiterInclusive('\n')) |line| {
            if (line.len <= 2) break;
        } else |_| return false;
        self.requests += 1;
        if (self.core) |core| core.run(self.io, struct {
            fn noop() void {}
        }.noop, .{});
        if (self.on_request) |run| run(self);
        const reply = self.reply orelse {
            // Hold the connection open until the client gives up.
            _ = r.interface.takeDelimiterInclusive('\n') catch {};
            return false;
        };
        var wbuf: [256]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(reply) catch return false;
        w.interface.flush() catch return false;
        if (self.stall_after_reply) _ = r.interface.takeDelimiterInclusive('\n') catch {};
        return true;
    }
};

/// Loopback Shelly, Tasmota and TP-Link double: a relay that starts on and
/// records the last command.
const RelayDouble = struct {
    io: std.Io,
    server: std.Io.net.Server,
    kind: native.Kind,
    on: bool = true,
    buf: [512]u8 = undefined,
    command: []const u8 = "",

    fn serve(self: *RelayDouble) void {
        while (true) self.serveNext() catch return;
    }

    fn serveNext(self: *RelayDouble) !void {
        const stream = try self.server.accept(self.io);
        defer stream.close(self.io);
        var rbuf: [1024]u8 = undefined;
        var r = stream.reader(self.io, &rbuf);
        var w = stream.writer(self.io, &.{});
        if (self.kind == .tplink_smartplug) {
            const command = self.buf[0..try r.interface.takeInt(u32, .big)];
            try r.interface.readSliceAll(command);
            native.transform(command, true);
            self.command = command;
            var reply = "{\"system\":{\"get_sysinfo\":{\"relay_state\":1},\"set_relay_state\":{\"err_code\":0}},\"count_down\":{\"delete_all_rules\":{\"err_code\":0},\"add_rule\":{\"err_code\":0}}}".*;
            native.transform(&reply, false);
            try w.interface.writeInt(u32, reply.len, .big);
            return w.interface.writeAll(&reply);
        }
        const line = try r.interface.takeDelimiterInclusive('\n');
        self.command = self.buf[0..line.len];
        @memcpy(self.buf[0..line.len], line);
        while ((try r.interface.takeDelimiterInclusive('\n')).len > 2) {}
        const counting = std.mem.find(u8, self.command, "turn=on&timer=") != null;
        if (std.mem.find(u8, self.command, "off") != null) self.on = false;
        try w.interface.print("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{{\"ison\":{},\"timer_remaining\":{d},\"POWER1\":\"{s}\"}}", .{ self.on, @intFromBool(counting), if (self.on) "ON" else "OFF" });
    }
};

/// Switch a configured device off and return what the relay received, or null
/// when the device was not loaded.
fn offCommand(arena: std.mem.Allocator, kind: native.Kind, timer: []const u8) !?[]const u8 {
    const io = testing.io;
    var ip = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var relay: RelayDouble = .{ .io = io, .server = try ip.listen(io, .{ .reuse_address = true }), .kind = kind };
    defer relay.server.deinit(io);
    var serving = try io.concurrent(RelayDouble.serve, .{&relay});
    defer serving.cancel(io);
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    var cfg = Config.init(arena);
    try cfg.parseString(try arena.print("[power d]\ntype: {t}\nenable_native_driver: true\naddress: 127.0.0.1\nport: {d}\ntimer: {s}\n", .{ kind, relay.server.socket.address.getPort(), timer }));
    try ctx.configure(io, &cfg);
    if (ctx.findDevice("d") == null) return null;
    try testing.expectEqualStrings("off", try ctx.processDevice("d", "off", false, arena));
    return try arena.dupe(u8, relay.command);
}

test "switching a relay with a configured timer off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Case = struct { native.Kind, []const u8, []const u8 };
    for ([_]Case{
        .{ .shelly, "GET /relay/0?turn=off HTTP/1.1\r\n", "GET /relay/0?turn=on&timer=5 HTTP/1.1\r\n" },
        .{
            .tasmota,
            "GET /cm?user=admin&password=&cmnd=Power1%20off HTTP/1.1\r\n",
            "GET /cm?user=admin&password=&cmnd=Backlog%20Delay%2050%3B%20Power1%20off HTTP/1.1\r\n",
        },
        .{
            .tplink_smartplug,
            "{\"system\":{\"set_relay_state\":{\"state\":0}}}",
            "{\"count_down\":{\"add_rule\":{\"enable\":1,\"delay\":5,\"act\":0,\"name\":\"turn off\"}}}",
        },
    }) |case| {
        const a = arena.allocator();
        for ([_][]const u8{ "", "0", "0.0", "00" }) |none| try testing.expectEqualStrings(case[1], (try offCommand(a, case[0], none)).?);
        try testing.expectEqualStrings(case[2], (try offCommand(a, case[0], "5")).?);
        for ([_][]const u8{ "-1", "-0", "text", "1e3", ".", "5 s", "nan" }) |bad| try testing.expectEqual(null, try offCommand(a, case[0], bad));
    }
    // A plug counts whole seconds; Moonraker refuses this value too.
    try testing.expectEqual(null, try offCommand(arena.allocator(), .tplink_smartplug, "5.5"));
    try testing.expectEqualStrings("GET /relay/0?turn=on&timer=5.5 HTTP/1.1\r\n", (try offCommand(arena.allocator(), .shelly, "5.5")).?);
}

test "a GPIO timer must be a positive number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "0", "-1", "text" }) |timer| {
        var ctx = PowerCtx.init(testing.allocator, null);
        defer ctx.deinit();
        var cfg = Config.init(arena.allocator());
        try cfg.parseString(try arena.allocator().print("[power relay]\ntype: gpio\npin: gpio4\ntimer: {s}\n", .{timer}));
        try ctx.configure(testing.io, &cfg);
        try testing.expect(ctx.findDevice("relay") == null);
    }
}

test "deviceRequest: 2xx body, non-2xx and an expired deadline" {
    const io = testing.io;
    var body: [64]u8 = undefined;
    var url_buf: [64]u8 = undefined;
    {
        var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"ison\":true}");
        defer device.server.deinit(io);
        var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
        defer serving.cancel(io);
        const reply = try deviceRequest(testing.allocator, io, .GET, try device.url(&url_buf, "/relay/0"), null, .fromSeconds(5), &body);
        try testing.expectEqualStrings("{\"ison\":true}", reply);
    }
    {
        var device = try DeviceDouble.bind(io, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        defer device.server.deinit(io);
        var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
        defer serving.cancel(io);
        try testing.expectError(error.HttpStatus, deviceRequest(testing.allocator, io, .GET, try device.url(&url_buf, "/"), null, .fromSeconds(5), &body));
    }
    {
        var device = try DeviceDouble.bind(io, null);
        defer device.server.deinit(io);
        var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
        defer serving.cancel(io);
        try testing.expectError(error.Timeout, deviceRequest(testing.allocator, io, .GET, try device.url(&url_buf, "/"), null, .fromMilliseconds(100), &body));
    }
}

test "deviceRequest cancels a partial Content-Length body without panicking" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var device = try DeviceDouble.bind(aio, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nx");
    defer device.server.deinit(aio);
    device.stall_after_reply = true;
    var serving = try aio.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(aio);
    var url: [96]u8 = undefined;
    var body: [16]u8 = undefined;
    const start = std.Io.Clock.Timestamp.now(aio, .awake);
    try testing.expectError(error.Timeout, deviceRequest(std.heap.smp_allocator, aio, .GET, try device.url(&url, "/"), null, .fromMilliseconds(20), &body));
    try testing.expect(start.untilNow(aio).raw.toMilliseconds() < 5000);
}

test "fuzz deviceRequest: malformed URLs fail without a request" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var raw: [24]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            // A scheme-less URL never reaches the network.
            for (&raw) |*byte| if (byte.* == ':') {
                byte.* = '_';
            };
            var body: [16]u8 = undefined;
            if (deviceRequest(testing.allocator, testing.io, .GET, &raw, null, .fromMilliseconds(100), &body)) |_| {
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }.run, .{});
}

test "handleSingleDevice: releases Core for device HTTP" {
    const io = testing.io;
    var core = Core.init();
    var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}");
    defer device.server.deinit(io);
    // The double takes Core before replying: it would block until the
    // request timed out if the handler kept Core during the round trip.
    device.core = &core;
    var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.core = &core;
    var url_buf: [64]u8 = undefined;
    try ctx.addDevice(.{ .name = "psu", .type_str = "http", .state = "off", .on_url = try device.url(&url_buf, "/on") });
    const params = try objParams(a, "{\"device\":\"psu\",\"action\":\"on\",\"_method\":\"POST\"}");
    const v = try core.run(io, handleSingleDevice, .{ @as(*anyopaque, @ptrCast(&ctx)), params, a });
    try testing.expectEqualStrings("on", v.object.get("psu").?.string);
    try testing.expectEqualStrings("GET /on HTTP/1.1\r\n", device.request_line[0..device.request_len]);
}

test "handleSingleDevice: a failed device request sets error and fails" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    var url_buf: [64]u8 = undefined;
    try ctx.addDevice(.{ .name = "psu", .type_str = "http", .state = "off", .on_url = try device.url(&url_buf, "/on") });
    const params = try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\"}");
    try testing.expectError(error.UpstreamRequestFailed, handleSingleDevice(@ptrCast(&ctx), params, a));
    const reply = try jsonrpc.errorReply(error.UpstreamRequestFailed, params, a);
    try testing.expectEqualStrings("Error Setting Device Status: psu to on", reply.message);
    try testing.expectEqual(@as(usize, generic_request_attempts), device.requests);
    try testing.expectEqualStrings("error", ctx.findDevice("psu").?.state);
}

test "handleSingleDevice: shelly status reads ison" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 47\r\nConnection: close\r\n\r\n{\"ison\":true,\"has_timer\":false,\"source\":\"http\"}");
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    var url_buf: [64]u8 = undefined;
    try ctx.addDevice(.{ .name = "relay", .type_str = "shelly", .state = "off", .status_url = try device.url(&url_buf, "/relay/0") });
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"relay\"}"), a);
    try testing.expectEqualStrings("on", v.object.get("relay").?.string);
}

test "parseStatus: shelly ison, tasmota POWER keys, generic on/off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(?bool, true), parseStatus(a, "shelly", "{\"ison\":true,\"timer_remaining\":0}"));
    try testing.expectEqual(@as(?bool, false), parseStatus(a, "shelly", "{\"ison\":false}"));
    try testing.expectEqual(@as(?bool, null), parseStatus(a, "shelly", "{\"ison\":\"on\"}"));
    try testing.expectEqual(@as(?bool, true), parseStatus(a, "tasmota", "{\"POWER2\":\"ON\"}"));
    try testing.expectEqual(@as(?bool, false), parseStatus(a, "tasmota", "{\"POWER\":\"off\"}"));
    try testing.expectEqual(@as(?bool, null), parseStatus(a, "tasmota", "{\"Power\":\"ON\"}"));
    try testing.expectEqual(@as(?bool, null), parseStatus(a, "tasmota", "not json"));
    try testing.expectEqual(@as(?bool, true), parseStatus(a, "http", "{\"state\":\"on\"}"));
    try testing.expectEqual(@as(?bool, null), parseStatus(a, "http", "{\"on\":\"off\"}"));
}

test "fuzz parseStatus: arbitrary bodies never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var body: [32]u8 = undefined;
            smith.bytesWithHash(&body, 0);
            const types = [_][]const u8{ "shelly", "tasmota", "http" };
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            _ = parseStatus(arena.allocator(), types[smith.valueRangeLessThanWithHash(u8, 0, types.len, 1)], &body);
        }
    }.run, .{});
}

test "handleOn: an empty device name is reported, not indexed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const v = try handleOn(@ptrCast(&ctx), try objParams(a, "{\"\":null}"), a);
    try testing.expectEqualStrings("device_not_found", v.object.get("").?.string);
}

// ---- handleDevices ----

test "handleDevices: empty list when no devices configured" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const v = try handleDevices(@ptrCast(&ctx), .null, a);
    const arr = v.object.get("devices").?.array;
    try testing.expectEqual(@as(usize, 0), arr.items.len);
}

test "handleDevices: returns device info shape for configured device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "printer_psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const v = try handleDevices(@ptrCast(&ctx), .null, a);
    const arr = v.object.get("devices").?.array;
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    const d = arr.items[0].object;
    try testing.expectEqualStrings("printer_psu", d.get("device").?.string);
    try testing.expectEqualStrings("off", d.get("status").?.string);
    try testing.expectEqualStrings("gpio", d.get("type").?.string);
    try testing.expectEqual(false, d.get("locked_while_printing").?.bool);
    try testing.expect(d.get("is_shutdown") == null);
}

test "handleDevices: lists the devices in the order of the configuration" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    // The last one replaces the second.
    for ([_][]const u8{ "psu", "lamp", "fan", "lamp" }) |name| try ctx.addDevice(.{ .name = name, .type_str = "gpio", .state = "off" });
    const devices = (try handleDevices(@ptrCast(&ctx), .null, a)).object.get("devices").?.array.items;
    try testing.expectEqual(3, devices.len);
    for ([_][]const u8{ "psu", "lamp", "fan" }, devices) |name, dev| try testing.expectEqualStrings(name, dev.object.get("device").?.string);
}

// ---- handleSingleDevice (GET semantics) ----

test "handleSingleDevice: GET device=unknown returns NotFound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try testing.expectError(error.NotFound, handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"ghost\"}"), a));
}

test "handleSingleDevice: GET returns current status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\"}"), a);
    try testing.expectEqualStrings("off", v.object.get("psu").?.string);
}

// ---- handleSingleDevice (POST semantics, action param) ----

test "handleSingleDevice: POST action=on changes state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"on\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("on", v.object.get("psu").?.string);
    // State persisted.
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
}

test "handleSingleDevice: POST action=toggle flips state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const v1 = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("on", v1.object.get("psu").?.string);
    const v2 = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("off", v2.object.get("psu").?.string);
}

test "handleSingleDevice: toggle replay with same Idempotency-Key does not flip back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const p = try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\",\"_idempotency_key\":\"k1\"}");
    const v1 = try handleSingleDevice(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("on", v1.object.get("psu").?.string);
    // Lost-response retry of the same logical operation: no second flip.
    const v2 = try handleSingleDevice(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("on", v2.object.get("psu").?.string);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    // A different key is a new logical toggle.
    const p2 = try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\",\"_idempotency_key\":\"k2\"}");
    const v3 = try handleSingleDevice(@ptrCast(&ctx), p2, a);
    try testing.expectEqualStrings("off", v3.object.get("psu").?.string);
    // Keyless calls keep toggle-each-time behavior.
    const p3 = try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\"}");
    const v4 = try handleSingleDevice(@ptrCast(&ctx), p3, a);
    try testing.expectEqualStrings("on", v4.object.get("psu").?.string);
    // Same key on a different device is a distinct operation.
    try ctx.addDevice(.{ .name = "led", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const p4 = try objParams(a, "{\"device\":\"led\",\"action\":\"toggle\",\"_method\":\"POST\",\"_idempotency_key\":\"k1\"}");
    const v5 = try handleSingleDevice(@ptrCast(&ctx), p4, a);
    try testing.expectEqualStrings("on", v5.object.get("led").?.string);
}

test "ToggleLedger keeps the newest operations and separates key from target" {
    var ledger: ToggleLedger = .{};
    defer ledger.deinit(testing.allocator);
    const split = ToggleLedger.id("ab", "c");
    try testing.expect(!std.mem.eql(u8, &split, &ToggleLedger.id("a", "bc")));
    ledger.record(testing.allocator, split, "on");
    try testing.expectEqualStrings("on", ledger.find(split).?);
    ledger.forget(split);
    ledger.forget(split);
    try testing.expect(ledger.find(split) == null);
    var name: [8]u8 = undefined;
    for (0..ToggleLedger.capacity + 1) |i|
        ledger.record(testing.allocator, ToggleLedger.id(try std.mem.print(&name, "{d}", .{i}), "psu"), "off");
    try testing.expect(ledger.find(ToggleLedger.id("0", "psu")) == null);
    try testing.expect(ledger.find(ToggleLedger.id("1", "psu")) != null);
    try testing.expectEqual(@as(usize, ToggleLedger.capacity), ledger.entries.items.len);
    var broke: ToggleLedger = .{};
    broke.record(testing.failing_allocator, split, "on");
    try testing.expect(broke.find(split) == null);
}

test "fuzz ToggleLedger: arbitrary operations stay bounded and findable" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var ledger: ToggleLedger = .{};
            defer ledger.deinit(testing.allocator);
            for (0..200) |_| {
                var text: [3]u8 = undefined;
                smith.bytesWithHash(&text, 0);
                const id = ToggleLedger.id(text[0..1], text[1..]);
                if (text[0] & 1 == 0) {
                    if (ledger.find(id) == null) ledger.record(testing.allocator, id, "on");
                    try testing.expect(ledger.find(id) != null);
                } else {
                    ledger.forget(id);
                    try testing.expect(ledger.find(id) == null);
                }
                try testing.expect(ledger.entries.items.len <= ToggleLedger.capacity);
            }
        }
    }.run, .{});
}

test "handleSingleDevice: POST action=invalid returns InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    try testing.expectError(error.InvalidParams, handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"banana\",\"_method\":\"POST\"}"), a));
}

test "handleSingleDevice: actions fold full Unicode like Moonraker lower()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    // "oﬀ" ligature action is "off" to Python lower(); ASCII folding rejected it.
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"o\\uFB00\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("off", v.object.get("psu").?.string);
    // Remote state "falſe" (long s) is "false" -> off.
    try ctx.addDevice(.{ .name = "psu2", .type_str = "gpio", .state = "on", .locked_while_printing = false });
    _ = try handleRemotePower(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu2\",\"state\":\"fal\\u017Fe\"}"), a);
    try testing.expectEqualStrings("off", ctx.findDevice("psu2").?.state);
}

test "handleSingleDevice: locked_while_printing blocks mutating actions while printing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = true }); // locked_while_printing=true
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;

    try testing.expectError(error.PrinterLocked, handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"on\",\"_method\":\"POST\"}"), a));
    const unchanged = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"off\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("off", unchanged.object.get("psu").?.string);
    try testing.expectError(error.PrinterLocked, handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"toggle\",\"_method\":\"POST\"}"), a));
    // status is allowed even when locked (read-only).
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\"}"), a);
    try testing.expectEqualStrings("off", v.object.get("psu").?.string);
    // Device state unchanged.
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
}

test "processRequest: toggle of init/error device is rejected, state unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    // "init"/"error" devices were never confirmed on/off, so toggle has no
    // opposite to resolve to; answering with the current state would
    // report success for a transition that never happened.
    for ([_][]const u8{ "init", "error" }) |unknown| {
        try ctx.setState("psu", unknown);
        try testing.expectError(error.InvalidParams, ctx.processDevice("psu", "toggle", false, a));
        try testing.expectEqualStrings(unknown, ctx.findDevice("psu").?.state);
    }
    // Confirmed on/off still toggle.
    try ctx.setState("psu", "off");
    try testing.expectEqualStrings("on", try ctx.processDevice("psu", "toggle", false, a));
    try testing.expectEqualStrings("off", try ctx.processDevice("psu", "toggle", false, a));
}

test "handleSingleDevice: locked_while_printing allows operations when not printing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = true }); // locked_while_printing=true
    // printing_active defaults to false: lock not enforced.
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"psu\",\"action\":\"on\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("on", v.object.get("psu").?.string);
}

test "handleSingleDevice: unlocked device unaffected by printing_active" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "fan", .type_str = "gpio", .state = "off", .locked_while_printing = false }); // locked_while_printing=false
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;
    const v = try handleSingleDevice(@ptrCast(&ctx), try objParams(a, "{\"device\":\"fan\",\"action\":\"on\",\"_method\":\"POST\"}"), a);
    try testing.expectEqualStrings("on", v.object.get("fan").?.string);
}

// ---- batch handlers ----

test "handleOn: turns on named device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const v = try handleOn(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a);
    try testing.expectEqualStrings("on", v.object.get("psu").?.string);
}

test "power batch results own state before another device releases Core" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    const value = try handleStatus(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a);
    const state = value.object.get("psu").?.string;
    try ctx.setState("psu", "on");
    try testing.expectEqualStrings("off", state);
}

test "handleOff: turns off named device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "on", .locked_while_printing = false });
    const v = try handleOff(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a);
    try testing.expectEqualStrings("off", v.object.get("psu").?.string);
}

test "handleStatus: unknown device → device_not_found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    const v = try handleStatus(@ptrCast(&ctx), try objParams(a, "{\"ghost\":null}"), a);
    try testing.expectEqualStrings("device_not_found", v.object.get("ghost").?.string);
}

test "batch handlers: empty params returns InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try testing.expectError(error.InvalidParams, handleOn(@ptrCast(&ctx), .null, a));
    try testing.expectError(error.InvalidParams, handleOn(@ptrCast(&ctx), try objParams(a, "{}"), a));
}

test "batch handlers: locked_while_printing blocks on/off but not status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = true }); // locked_while_printing=true
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;

    try testing.expectError(error.PrinterLocked, handleOn(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a));
    const v_off = try handleOff(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a);
    try testing.expectEqualStrings("off", v_off.object.get("psu").?.string);
    // Status is still allowed.
    const v = try handleStatus(@ptrCast(&ctx), try objParams(a, "{\"psu\":null}"), a);
    try testing.expectEqualStrings("off", v.object.get("psu").?.string);
}

test "a device that cannot be switched fails the batch request" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;
    var cfg = Config.init(a);
    const url = try device.url(try a.alloc(u8, 64), "");
    try cfg.parseString(try a.print(
        \\[power broken]
        \\type: http
        \\on_url: {s}/on
        \\off_url: {s}/off
        \\status_url: {s}/status
        \\response_template: on
        \\[power locked]
        \\type: shelly
        \\address: {s}
        \\locked_while_printing: true
        \\
    , .{ url, url, url, url["http://".len..] }));
    try ctx.configure(io, &cfg);
    var d = jsonrpc.Dispatcher.init(testing.allocator);
    defer d.deinit();
    var reg = Registry.init(testing.allocator, &d);
    defer reg.deinit();
    try registerPower(&reg, &ctx);
    for ([_][2][]const u8{
        .{ "on\",\"params\":{\"none\":null,\"broken\":null}", "\"Error Setting Device Status: broken to on\"" },
        .{ "off\",\"params\":{\"locked\":null}", "Unable to change power for locked while printing" },
        .{ "status\",\"params\":{\"none\":null,\"broken\":null}", "{\"none\":\"device_not_found\",\"broken\":\"init\"}" },
    }) |case| {
        const reply = try d.handle(try a.print("{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"machine.device_power.{s}}}", .{case[0]}), a);
        if (std.mem.find(u8, reply, case[1]) == null) {
            std.debug.print("{s}\n", .{reply});
            return error.TestUnexpectedResult;
        }
    }
}

// ---- buildDeviceInfo ----

test "buildDeviceInfo: full key set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev: Device = .{ .name = "test", .type_str = "gpio", .state = "on", .locked_while_printing = true, .is_shutdown = false };
    const v = try buildDeviceInfo(a, &dev);
    const o = v.object;
    try testing.expectEqualStrings("test", o.get("device").?.string);
    try testing.expectEqualStrings("on", o.get("status").?.string);
    try testing.expectEqualStrings("gpio", o.get("type").?.string);
    try testing.expectEqual(true, o.get("locked_while_printing").?.bool);
    try testing.expect(o.get("is_shutdown") == null);
}

// ---- fuzz ----

test "fuzz_single_device: arbitrary params never crash handleSingleDevice" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();
            ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false }) catch {};

            const alphabet = "abcdefghijklmnopqrstuvwxyz_";
            var name_buf: [16]u8 = undefined;
            for (buf[0..@min(16, buf.len)], 0..) |b, i| {
                name_buf[i] = alphabet[b % alphabet.len];
            }
            const name = name_buf[0..@min(8, buf[0] % 16 + 1)];
            const actions = [_][]const u8{ "on", "off", "toggle", "status", "banana", "" };
            const action = actions[buf[1] % actions.len];
            const params_str = try a.print("{{\"device\":\"{s}\",\"action\":\"{s}\"}}", .{ name, action });
            const pv = try std.json.parseFromSlice(std.json.Value, a, params_str, .{});
            _ = handleSingleDevice(@ptrCast(&ctx), pv.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz_batch: arbitrary batch params never crash handleOn/Off/Status" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();
            ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false }) catch {};
            ctx.addDevice(.{ .name = "fan", .type_str = "gpio", .state = "on", .locked_while_printing = true }) catch {};

            // Alternate between known and unknown device names.
            const names = [_][]const u8{ "psu", "fan", "unknown", "" };
            const nm = names[buf[0] % names.len];
            const params_str = try a.print("{{\"{s}\":null}}", .{nm});
            const pv = std.json.parseFromSlice(std.json.Value, a, params_str, .{}) catch return;
            _ = handleOn(@ptrCast(&ctx), pv.value, a) catch {};
            _ = handleOff(@ptrCast(&ctx), pv.value, a) catch {};
            const snapshot = handleStatus(@ptrCast(&ctx), pv.value, a) catch return;
            if (ctx.findDevice(nm) != null) {
                const state = snapshot.object.get(nm).?.string;
                const saved = try a.dupe(u8, state);
                try ctx.setState(nm, if (std.mem.eql(u8, state, "on")) "off" else "on");
                try testing.expectEqualStrings(saved, state);
            }
        }
    }.run, .{});
}

test "fuzz_handleDevices: arbitrary params never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();
            ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false }) catch {};
            ctx.addDevice(.{ .name = "fan", .type_str = "gpio", .state = "on", .locked_while_printing = true }) catch {};
            _ = handleDevices(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "registerPower: wires expected routes and JSON-RPC methods" {
    var d = jsonrpc.Dispatcher.init(testing.allocator);
    defer d.deinit();
    var reg = Registry.init(testing.allocator, &d);
    defer reg.deinit();

    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try registerPower(&reg, &ctx);

    // GET routes
    try testing.expect(reg.lookup(.GET, "/machine/device_power/devices") != null);
    try testing.expect(reg.lookup(.GET, "/machine/device_power/status") != null);
    try testing.expect(reg.lookup(.GET, "/machine/device_power/device") != null);
    // POST routes
    try testing.expect(reg.lookup(.POST, "/machine/device_power/on") != null);
    try testing.expect(reg.lookup(.POST, "/machine/device_power/off") != null);
    try testing.expect(reg.lookup(.POST, "/machine/device_power/device") != null);
}

// ---- addDevice + new device fields ----

test "addDevice: accepts full Device opts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();

    try ctx.addDevice(.{
        .name = "printer",
        .type_str = "gpio",
        .state = "off",
        .locked_while_printing = true,
        .initial_state = "on",
    });

    const dev = ctx.findDevice("printer").?;
    try testing.expectEqual(true, dev.locked_while_printing);
    try testing.expectEqualStrings("on", dev.initial_state.?);
}

test "applyInitialStates: drives configured devices to their initial_state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();

    try ctx.addDevice(.{ .name = "lamp", .type_str = "gpio", .state = "off", .locked_while_printing = false, .is_shutdown = false, .initial_state = "on" });
    try ctx.addDevice(.{ .name = "fan", .type_str = "gpio", .state = "on", .locked_while_printing = false, .is_shutdown = false, .initial_state = "off" });
    try ctx.addDevice(.{ .name = "keep", .type_str = "gpio", .state = "off", .locked_while_printing = false, .is_shutdown = false }); // no initial_state

    ctx.applyInitialStates();
    try testing.expectEqualStrings("on", ctx.findDevice("lamp").?.state);
    try testing.expectEqualStrings("off", ctx.findDevice("fan").?.state);
    try testing.expectEqualStrings("off", ctx.findDevice("keep").?.state); // untouched
}

test "addDevice: optional fields default to null/false" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();

    try ctx.addDevice(.{
        .name = "simple",
        .type_str = "gpio",
        .state = "off",
        .locked_while_printing = false,
        .is_shutdown = false,
    });

    const dev = ctx.findDevice("simple").?;
    try testing.expectEqual(false, dev.is_shutdown);
    try testing.expectEqual(null, dev.gpio_pin);
    try testing.expectEqual(null, dev.initial_state);
    try testing.expectEqual(null, dev.on_url);
    try testing.expectEqual(null, dev.off_url);
    try testing.expectEqual(null, dev.status_url);
}

test "addDevice: http device with URLs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx(a);
    defer ctx.deinit();

    try ctx.addDevice(.{
        .name = "wled",
        .type_str = "http",
        .state = "off",
        .locked_while_printing = false,
        .is_shutdown = false,
        .on_url = "http://10.0.0.1/on",
        .off_url = "http://10.0.0.1/off",
        .status_url = "http://10.0.0.1/status",
    });

    const dev = ctx.findDevice("wled").?;
    try testing.expectEqualStrings("http", dev.type_str);
    try testing.expectEqualStrings("http://10.0.0.1/on", dev.on_url.?);
    try testing.expectEqualStrings("http://10.0.0.1/off", dev.off_url.?);
    try testing.expectEqualStrings("http://10.0.0.1/status", dev.status_url.?);
}

// --- Fuzz tests for internal functions ---

test "fuzz buildDeviceInfo: never panics, returns expected shape" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const dev: Device = .{
                .name = "test_dev",
                .type_str = if (buf[0] % 3 == 0) "gpio" else if (buf[0] % 3 == 1) "tasmota" else "klipper_device",
                .state = if (buf[1] % 2 == 0) "on" else "off",
                .locked_while_printing = buf[2] % 2 == 0,
                .is_shutdown = buf[3] % 2 == 0,
            };

            const info = try buildDeviceInfo(a, &dev);
            try testing.expect(info.object.get("device") != null);
            try testing.expect(info.object.get("status") != null);
            try testing.expect(info.object.get("locked_while_printing") != null);
            try testing.expect(info.object.get("type") != null);
            try testing.expectEqual(std.mem.eql(u8, dev.type_str, "klipper_device"), info.object.get("is_shutdown") != null);
        }
    }.run, .{});
}

test "fuzz processRequest: never panics, handles all action states" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();

            const name = try a.print("d_{d}", .{buf[0] % 16});
            ctx.addDevice(.{ .name = name, .type_str = "gpio", .state = if (buf[1] % 2 == 0) "on" else "off", .locked_while_printing = false }) catch return;

            const dev = ctx.findDevice(name) orelse return;
            const actions = [_][]const u8{ "on", "off", "toggle", "status", "invalid" };
            const action = actions[buf[2] % actions.len];
            const force = buf[3] % 2 == 0;

            const result = processRequest(&ctx, dev, action, a, force);
            _ = result catch {};
        }
    }.run, .{});
}

test "fuzz addDevice/findDevice: round-trip, handles duplicates" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();

            const alphabet = "abcdefghijklmnopqrstuvwxyz_-";
            var name_buf: [12]u8 = undefined;
            for (buf[0..@min(8, buf.len)], 0..) |b, i| {
                name_buf[i] = alphabet[b % alphabet.len];
            }
            const name = name_buf[0..@min(6, @max(1, buf[0] % 8))];

            const types = [_][]const u8{ "gpio", "tasmota", "shelly", "mqtt", "http" };
            const t = types[buf[1] % types.len];
            const state = if (buf[2] % 2 == 0) "on" else "off";

            // Adding same name twice is an error
            ctx.addDevice(.{ .name = name, .type_str = t, .state = state, .locked_while_printing = buf[3] % 2 == 0 }) catch {};

            // Should be findable
            const found = ctx.findDevice(name);
            if (found) |d| {
                try testing.expectEqualStrings(t, d.type_str);
            }
        }
    }.run, .{});
}

test "fuzz checkPrintingLock: correct gating behaviour" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const val = smith.valueWithHash(bool, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();

            const dev: Device = .{
                .name = "x",
                .type_str = "gpio",
                .state = "on",
                .locked_while_printing = val,
                .is_shutdown = false,
            };

            // No printing = always allowed
            ctx.printing_check = null;
            try ctx.checkPrintingLock(&dev);

            // Printing active, only locked if locked_while_printing
            ctx.printing_check = alwaysPrinting;
            ctx.printing_ctx = &ctx;
            const result = ctx.checkPrintingLock(&dev);
            if (val) {
                try testing.expectError(error.PrinterLocked, result);
            } else {
                try result;
            }
        }
    }.run, .{});
}

test "setState: rejects states outside on|off|init|error, leaves state unchanged" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    for ([_][]const u8{ "changed", "", "ON", "on ", "ready" }) |bad| {
        try testing.expectError(error.InvalidParams, ctx.setState("d", bad));
        try testing.expectEqualStrings("off", ctx.findDevice("d").?.state);
    }
    for ([_][]const u8{ "on", "off", "init", "error" }) |good| {
        try ctx.setState("d", good);
        try testing.expectEqualStrings(good, ctx.findDevice("d").?.state);
    }
    try testing.expectError(error.NotFound, ctx.setState("ghost", "on"));
}

test "setState: locked_while_printing blocks driven moves during a print, leaves state unchanged" {
    const Printing = struct {
        active: bool,
        fn check(raw: *anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(raw))).active;
        }
    };
    var printing: Printing = .{ .active = true };
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.printing_check = Printing.check;
    ctx.printing_ctx = &printing;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "on", .locked_while_printing = true });
    try testing.expectError(error.PrinterLocked, ctx.setState("psu", "off"));
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    // Same-state write and reported-state moves are not drives.
    try ctx.setState("psu", "on");
    try ctx.setState("psu", "error");
    // Unlocked devices stay writable mid-print.
    try ctx.addDevice(.{ .name = "fan", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    try ctx.setState("fan", "on");
    // Once the print ends the locked device moves again.
    printing.active = false;
    try ctx.setState("psu", "off");
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
}

test "addDevice: rejects state outside on|off|init|error, leaves prior device unchanged" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = false });
    for ([_][:0]const u8{ "changed", "", "ON", "on ", "ready" }) |bad| {
        try testing.expectError(error.InvalidParams, ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = bad, .locked_while_printing = true }));
        const dev = ctx.findDevice("d").?;
        try testing.expectEqualStrings("off", dev.state);
        try testing.expect(!dev.locked_while_printing);
        try testing.expectError(error.InvalidParams, ctx.addDevice(.{ .name = "new", .type_str = "gpio", .state = bad }));
        try testing.expectEqual(@as(?*Device, null), ctx.findDevice("new"));
    }
    for ([_][:0]const u8{ "on", "off", "init", "error" }) |good| {
        try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = good });
        try testing.expectEqualStrings(good, ctx.findDevice("d").?.state);
    }
}

test "addDevice: rejects initial_state outside on|off, leaves prior device unchanged" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .initial_state = "on" });
    for ([_][:0]const u8{ "changed", "", "ON", "on ", "init", "error" }) |bad| {
        try testing.expectError(error.InvalidParams, ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .initial_state = bad, .locked_while_printing = true }));
        const dev = ctx.findDevice("d").?;
        try testing.expectEqualStrings("on", dev.initial_state.?);
        try testing.expect(!dev.locked_while_printing);
        try testing.expectError(error.InvalidParams, ctx.addDevice(.{ .name = "new", .type_str = "gpio", .state = "off", .initial_state = bad }));
        try testing.expectEqual(@as(?*Device, null), ctx.findDevice("new"));
    }
    for ([_][:0]const u8{ "on", "off" }) |good| {
        try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .initial_state = good });
        try testing.expectEqualStrings(good, ctx.findDevice("d").?.initial_state.?);
    }
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off" });
    try testing.expectEqual(@as(?[]const u8, null), ctx.findDevice("d").?.initial_state);
}

test "addDevice: rejects non-finite/negative timers and non-positive restart_delay, leaves prior device unchanged" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .restart_delay = 2, .timer = 5 });
    // Same rules configure() enforces via configFloat (finite, >= minima,
    // restart_delay > 1e-6): a direct addDevice must not smuggle in a
    // deadline that fires immediately (negative/zero), never (inf), or
    // never compares (NaN) in onKlippyState/tick/setPower.
    const bads = [_]Device{
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .off_when_shutdown_delay = std.math.nan(f64) },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .off_when_shutdown_delay = -1 },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .restart_delay = std.math.nan(f64) },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .restart_delay = 0 },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .restart_delay = -1 },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .timer = std.math.nan(f64) },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .timer = std.math.inf(f64) },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .timer = 0 },
        .{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = true, .timer = -1 },
    };
    for (bads) |bad| {
        try testing.expectError(error.InvalidParams, ctx.addDevice(bad));
        const kept = ctx.findDevice("d").?;
        try testing.expect(!kept.locked_while_printing);
        try testing.expectEqual(@as(f64, 2), kept.restart_delay);
        try testing.expectEqual(@as(?f64, 5), kept.timer);
        try testing.expectEqual(@as(f64, 0), kept.off_when_shutdown_delay);
    }
    // Valid edge: zero shutdown delay (off immediately on shutdown) is allowed.
    try ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .off_when_shutdown_delay = 0, .restart_delay = 1 });
}

test "fuzz setState: never panics, updates correctly" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PowerCtx.init(a, null);
            defer ctx.deinit();

            ctx.addDevice(.{ .name = "d", .type_str = "gpio", .state = "off", .locked_while_printing = false }) catch return;
            const new_state = if (buf[0] % 2 == 0) "on" else "off";
            ctx.setState("d", new_state) catch return;
            try testing.expectEqualStrings(new_state, ctx.findDevice("d").?.state);

            // Unknown device errors
            try testing.expectError(error.NotFound, ctx.setState("ghost", "on"));
        }
    }.run, .{});
}

// --- GPIO hardware wiring ---

test "driveGpio: drives sysfs line on/off, honouring active_low" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gpio23");
    try tmp.dir.writeFile(io, .{ .sub_path = "gpio23/direction", .data = "in" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gpio23/value", .data = "0" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    const readVal = struct {
        fn f(i: std.Io, d: std.Io.Dir) ![]const u8 {
            const fh = try d.openFile(i, "gpio23/value", .{});
            defer fh.close(i);
            var buf: [8]u8 = undefined;
            var r = fh.reader(i, &.{});
            const n = try r.interface.readSliceShort(&buf);
            return std.testing.allocator.dupe(u8, buf[0..n]);
        }
    }.f;

    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.gpio_root = root;

    // Active-high gpio device: on → 1, off → 0.
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = false, .is_shutdown = false, .gpio_pin = 23 });
    const dev = ctx.findDevice("psu").?;

    try ctx.driveGpio(dev, true);
    {
        const v = try readVal(io, tmp.dir);
        defer testing.allocator.free(v);
        try testing.expectEqualStrings("1", v);
    }
    try ctx.driveGpio(dev, false);
    {
        const v = try readVal(io, tmp.dir);
        defer testing.allocator.free(v);
        try testing.expectEqualStrings("0", v);
    }

    // Active-low: on → physical 0.
    dev.gpio_active_low = true;
    try ctx.driveGpio(dev, true);
    {
        const v = try readVal(io, tmp.dir);
        defer testing.allocator.free(v);
        try testing.expectEqualStrings("0", v);
    }
}

test "driveGpio: writes nothing without io or without a pin" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.gpio_root = root;
    try ctx.addDevice(.{ .name = "pinned", .type_str = "gpio", .state = "off", .gpio_pin = 5 });
    try ctx.addDevice(.{ .name = "bare", .type_str = "gpio", .state = "off" });
    try ctx.driveGpio(ctx.findDevice("pinned").?, true); // io not wired
    ctx.setIo(io);
    try ctx.driveGpio(ctx.findDevice("bare").?, true); // no pin
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "export", .{}));
}

test "power devices preserve ownership on replacement and allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var ctx = PowerCtx.init(alloc, null);
            defer ctx.deinit();
            const device: Device = .{
                .name = "test",
                .type_str = "mock",
                .state = "off",
                .locked_while_printing = false,
                .is_shutdown = false,
                .initial_state = "off",
                .on_url = "on",
                .off_url = "off",
                .status_url = "status",
            };
            try ctx.addDevice(device);
            try ctx.addDevice(ctx.findDevice("test").?.*);
            try ctx.setState("test", ctx.findDevice("test").?.state);
            try std.testing.expectEqualStrings("off", ctx.findDevice("test").?.state);
        }
    }.check, .{});
}

test "power schedules queue, shutdown, services, firmware restart and automatic off" {
    const Actions = struct {
        starts: usize = 0,
        stops: usize = 0,
        restarts: usize = 0,
        fn service(raw: *anyopaque, _: std.mem.Allocator, action: []const u8, name: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqualStrings("klipper", name);
            if (std.mem.eql(u8, action, "start")) self.starts += 1 else self.stops += 1;
        }
        fn restart(raw: *anyopaque, _: std.mem.Allocator) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.restarts += 1;
        }
    };
    var actions: Actions = .{};
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.action_ctx = &actions;
    ctx.service_action = Actions.service;
    ctx.firmware_restart = Actions.restart;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .on_when_job_queued = true, .off_when_shutdown = true, .off_when_shutdown_delay = 2, .bound_services = "klipper.service", .restart_klipper_when_powered = true, .restart_delay = 1, .timer = 10 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    ctx.onJobQueued();
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
    try ctx.tick(5, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try testing.expectEqual(@as(usize, 1), actions.starts);
    ctx.onKlippyState("error", 5);
    try ctx.tick(5.9, a);
    try testing.expectEqual(@as(usize, 0), actions.restarts);
    try ctx.tick(6, a);
    try testing.expectEqual(@as(usize, 1), actions.restarts);
    ctx.onKlippyState("shutdown", 7);
    try testing.expectEqual(false, ctx.findDevice("psu").?.is_shutdown); // gpio: sibling field stays false (see buildDeviceInfo)
    try ctx.tick(8, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    ctx.onKlippyState("ready", 8);
    try ctx.tick(9, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try ctx.tick(14.9, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try ctx.tick(15, a);
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
    try testing.expectEqual(@as(usize, 1), actions.stops);
    ctx.onJobQueued();
    try ctx.tick(20, a);
    ctx.onKlippyState("shutdown", 20);
    try ctx.tick(22, a);
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
    try testing.expectEqual(@as(usize, 2), actions.stops);
    // KlipperDevice.is_shutdown (buildDeviceInfo comment): set on shutdown,
    // cleared on ready/error; gpio sibling above stays false.
    try ctx.addDevice(.{ .name = "kdev", .type_str = "klipper_device", .state = "on" });
    ctx.onKlippyState("shutdown", 30);
    try testing.expectEqual(true, ctx.findDevice("kdev").?.is_shutdown);
    const kinfo = try buildDeviceInfo(a, ctx.findDevice("kdev").?);
    try testing.expectEqual(true, kinfo.object.get("is_shutdown").?.bool);
    ctx.onKlippyState("ready", 31);
    try testing.expectEqual(false, ctx.findDevice("kdev").?.is_shutdown);
    ctx.onKlippyState("error", 32);
    try testing.expectEqual(false, ctx.findDevice("kdev").?.is_shutdown);
    // A failed scheduled firmware restart stays pending and retries next tick.
    {
        const Flaky = struct {
            attempts: usize = 0,
            fn restart(raw: *anyopaque, _: std.mem.Allocator) !void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.attempts += 1;
                if (self.attempts == 1) return error.RestartFailed;
            }
        };
        var flaky: Flaky = .{};
        ctx.action_ctx = &flaky;
        ctx.firmware_restart = Flaky.restart;
        ctx.findDevice("psu").?.restart_at = 21;
        try testing.expectError(error.RestartFailed, ctx.tick(21, a));
        try testing.expect(ctx.findDevice("psu").?.restart_at != null);
        try ctx.tick(21, a);
        try testing.expectEqual(@as(usize, 2), flaky.attempts);
        try testing.expect(ctx.findDevice("psu").?.restart_at == null);
    }
}

test "tick: failed scheduled power action stays pending and retries" {
    const MutablePrinting = struct {
        printing: bool,
        fn check(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.printing;
        }
    };
    var printing: MutablePrinting = .{ .printing = true };
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.printing_check = MutablePrinting.check;
    ctx.printing_ctx = &printing;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "on", .locked_while_printing = true, .on_when_job_queued = true, .timer = 10 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    ctx.findDevice("psu").?.auto_off_at = 100;
    try ctx.tick(100, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try testing.expect(ctx.findDevice("psu").?.auto_off_at != null);
    ctx.onJobQueued();
    try ctx.tick(100, a);
    try testing.expect(ctx.findDevice("psu").?.queued_on);
    printing.printing = false;
    try ctx.tick(100, a);
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
    try testing.expect(ctx.findDevice("psu").?.queued_on);
    try ctx.tick(100, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try testing.expect(!ctx.findDevice("psu").?.queued_on);
}

test "tick_time drives auto-off even when io is wired (seeded replay)" {
    // Regression: now() preferred the real clock over tick_time, so a
    // tick-driven run with io wired scheduled auto_off_at from wall
    // time and diverged from its requested timeline.
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(testing.io);
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .on_when_job_queued = true, .timer = 10 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    ctx.onJobQueued();
    try ctx.tick(100, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try testing.expectEqual(@as(f64, 110), ctx.findDevice("psu").?.auto_off_at orelse -1);
    try ctx.tick(109.9, a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    try ctx.tick(110, a);
    try testing.expectEqualStrings("off", ctx.findDevice("psu").?.state);
}

test "remote power force bypasses the printing lock only on the internal method" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .locked_while_printing = true });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.PrinterLocked, handleSingleDevice(&ctx, try objParams(a, "{\"device\":\"psu\",\"action\":\"on\",\"force\":true,\"_method\":\"POST\"}"), a));
    _ = try handleRemotePower(&ctx, try objParams(a, "{\"device\":\"psu\",\"state\":\"TRUE\",\"force\":true}"), a);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
    var dispatcher = jsonrpc.Dispatcher.init(testing.allocator);
    defer dispatcher.deinit();
    var reg = Registry.init(testing.allocator, &dispatcher);
    defer reg.deinit();
    try registerPower(&reg, &ctx);
    const request = try objParams(a, "{\"jsonrpc\":\"2.0\",\"method\":\"set_device_power\",\"params\":{\"device\":\"psu\",\"state\":false,\"force\":true},\"id\":1}");
    const response = try dispatcher.handleParsedRoot(.{ .transport = .WEBSOCKET }, request, a);
    try testing.expect(std.mem.find(u8, response, "Method not found for transport") != null);
    try testing.expectEqualStrings("on", ctx.findDevice("psu").?.state);
}

test "retryable HTTP outcome: 4xx is proven no-effect, 5xx is ambiguous" {
    try testing.expect(genericRequestRetryable(.POST, error.HttpStatusBeforeEffect));
    try testing.expect(genericRequestRetryable(.POST, error.ConnectionRefused));
    try testing.expect(!genericRequestRetryable(.POST, error.HttpStatus));
    try testing.expect(!genericRequestRetryable(.POST, error.Timeout));
    try testing.expect(genericRequestRetryable(.GET, error.HttpStatus));
    try testing.expect(genericRequestRetryable(.GET, error.Timeout));
}

test "generic non-idempotent request is not retried after an ambiguous 5xx" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var url: [96]u8 = undefined;
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = try device.url(&url, "/switch"), .request_template = "{% do http_request.set_method('POST') %}{% do http_request.set_body('on') %}{% do http_request.send() %}", .response_template = "on" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.DeviceRequestFailed, ctx.processDevice("plug", "on", false, arena.allocator()));
    // A 5xx may follow the device applying the POST; no idempotency key, so
    // the POST must be delivered exactly once.
    try testing.expectEqual(@as(usize, 1), device.requests);
}

test "generic non-idempotent request is not retried after an ambiguous timeout" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, null);
    defer device.server.deinit(io);
    const Counting = struct {
        device: *DeviceDouble,
        count: usize = 0,
        fn run(self: *@This()) void {
            while (true) {
                const stream = self.device.server.accept(self.device.io) catch return;
                self.count += 1;
                var rbuf: [1024]u8 = undefined;
                var r = stream.reader(self.device.io, &rbuf);
                while (r.interface.takeDelimiterInclusive('\n')) |line| {
                    if (line.len <= 2) break;
                } else |_| {}
                _ = r.interface.takeDelimiterInclusive('\n') catch {};
                stream.close(self.device.io);
            }
        }
    };
    var counting: Counting = .{ .device = &device };
    var serving = try io.concurrent(Counting.run, .{&counting});
    defer serving.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var url: [96]u8 = undefined;
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = try device.url(&url, "/switch"), .request_template = "{% do http_request.set_method('POST') %}{% do http_request.set_body('on') %}{% do http_request.send() %}", .response_template = "on" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.DeviceRequestFailed, ctx.processDevice("plug", "on", false, arena.allocator()));
    serving.cancel(io);
    // The server read the request but never replied; the client timed out.
    // A POST has no idempotency key, so exactly one attempt may be made.
    try testing.expectEqual(@as(usize, 1), counting.count);
}

test "generic HTTP renders request and response templates against a local device" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"power\":1}");
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var url: [96]u8 = undefined;
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = try device.url(&url, "/switch"), .request_template = "{% do http_request.set_method('POST') %}{% do http_request.set_body('on') %}{% do http_request.add_header('content-type', 'text/plain') %}{% do http_request.send() %}", .response_template = "{% set response = http_request.last_response().json() %}\n{% if response.power == 1 %}\non\n{% else %}\noff\n{% endif %}" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("on", try ctx.processDevice("plug", "on", false, arena.allocator()));
    try testing.expectEqualStrings("POST /switch HTTP/1.1\r\n", device.request_line[0..device.request_len]);
}

test "addDevice parses templates once and rejects malformed ones" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = "http://127.0.0.1/switch", .request_template = "{% do http_request.send() %}", .response_template = "on" });
    const dev = ctx.findDevice("plug").?;
    try testing.expect(dev.parsed_request_template != null);
    try testing.expect(dev.parsed_response_template != null);
    // Malformed template fails at add time, not on first request.
    try testing.expectError(error.ParseError, ctx.addDevice(.{ .name = "bad", .type_str = "http", .state = "off", .on_url = "http://127.0.0.1/switch", .response_template = "{% if x %}no end" }));
    try testing.expect(ctx.findDevice("bad") == null);
}

test "power config validates timers and reads action options" {
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[power psu]\ntype: gpio\npin: !gpio23\noff_when_shutdown: true\noff_when_shutdown_delay: 2\non_when_job_queued: true\nbound_services: klipper.service\nrestart_klipper_when_powered: true\nrestart_delay: 3\nrestrict_action_processing: false\ntimer: 5\n[power plug]\ntype: shelly\naddress: localhost\ntimer: 4\n");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(testing.io, &cfg);
    const dev = ctx.findDevice("psu").?;
    try testing.expect(dev.off_when_shutdown and dev.on_when_job_queued and dev.restart_klipper_when_powered);
    try testing.expect(!dev.restrict_action_processing);
    try testing.expectEqual(@as(f64, 2), dev.off_when_shutdown_delay);
    try testing.expectEqual(@as(f64, 3), dev.restart_delay);
    try testing.expectEqual(@as(?f64, 5), dev.timer);
    const plug = ctx.findDevice("plug").?;
    try testing.expectEqual(@as(?f64, null), plug.timer);
    try testing.expectEqualStrings("4", plug.driver.?.opt("timer").?);
    var bad = Config.init(testing.allocator);
    defer bad.deinit();
    try bad.parseString("[power bad]\ntype: gpio\npin: gpio2\ntimer: -1\n");
    // An invalid device is skipped; the others and the component still load.
    try bad.parseString("[power good]\ntype: gpio\npin: gpio3\n");
    try ctx.configure(testing.io, &bad);
    try testing.expect(ctx.findDevice("bad") == null);
    try testing.expect(ctx.findDevice("good") != null);
    // As in Moonraker, a section of missing or unknown type fails the component.
    for ([_][]const u8{ "type: unknown", "pin: gpio5" }) |line| {
        var unsupported = Config.init(testing.allocator);
        defer unsupported.deinit();
        var text: [128]u8 = undefined;
        try unsupported.parseString(try std.mem.print(&text, "[power first]\ntype: gpio\npin: gpio4\n[power odd]\n{s}\n", .{line}));
        var failed = PowerCtx.init(testing.allocator, null);
        defer failed.deinit();
        try testing.expectError(error.UnsupportedType, failed.configure(testing.io, &unsupported));
        try testing.expectEqual(@as(usize, 0), failed.devices.count());
    }
}

test "power config renders URL secrets, basic credentials and both service options" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const datadir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(datadir);
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.secrets", .data = "{\"plug\":{\"key\":\"abc\",\"pass\":\"open\"}}" });
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[power plug]\ntype: http\non_url: http://h/on?k={secrets.plug.key}\noff_url: http://h/off\nstatus_url: http://h/s\nresponse_template: on\nuser: me\npassword: {secrets.plug.pass}\nbound_services: klipper.service\nbound_service: crowsnest\n");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.links.datadir = datadir;
    try ctx.configure(io, &cfg);
    const dev = ctx.findDevice("plug").?;
    try testing.expectEqualStrings("http://h/on?k=abc", dev.on_url.?);
    try testing.expectEqualStrings("Basic bWU6b3Blbg==", dev.authorization.?);
    try testing.expectEqualStrings("init", dev.state);
    const names = try serviceNames(testing.allocator, dev.bound_services.?);
    defer testing.allocator.free(names);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("klipper", names[0]);
    try testing.expectEqualStrings("crowsnest", names[1]);
}

test "worker reads the first state before applying initial_state and never runs services for it" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 14\r\nConnection: close\r\n\r\n{\"POWER\":\"ON\"}");
    defer device.server.deinit(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString(try a.print("[power plug]\ntype: tasmota\naddress: 127.0.0.1\nport: {d}\npassword: a&b+c=d\nrestrict_action_processing: false\nbound_services: klipper\n", .{device.server.socket.address.getPort()}));
    const Actions = struct {
        calls: usize = 0,
        fn service(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    var actions: Actions = .{};
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.action_ctx = &actions;
    ctx.service_action = Actions.service;
    try ctx.configure(io, &cfg);
    ctx.applyInitialStates();
    try testing.expectEqualStrings("init", ctx.findDevice("plug").?.state);
    try testing.expectEqual(@as(?f64, 0), ctx.nextDelay(10));
    var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(io);
    try ctx.tick(10, a);
    serving.await(io);
    try testing.expectEqualStrings("on", ctx.findDevice("plug").?.state);
    try testing.expectEqualStrings("GET /cm?user=admin&password=a%26b%2Bc%3Dd&cmnd=Power1 HTTP/1.1\r\n", device.request_line[0..device.request_len]);
    try testing.expectEqual(@as(usize, 0), actions.calls);
    // Nothing left to do: the worker sleeps until an event.
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(11));
}

test "a request replaces an initial_state that still waits for the device" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 14\r\nConnection: close\r\n\r\n{\"POWER\":\"ON\"}");
    defer device.server.deinit(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var url: [96]u8 = undefined;
    const target = try device.url(&url, "/");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    try ctx.addDevice(.{ .name = "plug", .type_str = "tasmota", .state = "init", .awaiting_status = true, .initial_state = "off", .on_url = target, .off_url = target, .status_url = target });
    ctx.applyInitialStates();
    try testing.expect(ctx.findDevice("plug").?.pending_initial);
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    // The device is already on, so the request itself sends nothing more.
    try testing.expectEqualStrings("on", try ctx.processDevice("plug", "on", false, a));
    const dev = ctx.findDevice("plug").?;
    try testing.expect(!dev.pending_initial);
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(1));
    dev.pending_initial = true;
    dev.busy = true;
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(1));
}

test "scheduled work runs while initial_state still waits for the device" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.addDevice(.{ .name = "plug", .type_str = "tasmota", .state = "init", .awaiting_status = true, .initial_state = "off", .on_url = "http://plug/on", .off_url = "http://plug/off", .on_when_job_queued = true, .off_when_shutdown = true });
    ctx.applyInitialStates();
    ctx.onJobQueued();
    try ctx.tick(1, arena.allocator());
    try testing.expectEqualStrings("on", ctx.findDevice("plug").?.state);
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(1));

    const dev = ctx.findDevice("plug").?;
    dev.state = "init";
    dev.awaiting_status = true;
    dev.pending_initial = true;
    ctx.onKlippyState("shutdown", 2);
    try ctx.tick(2, arena.allocator());
    try testing.expectEqualStrings("off", ctx.findDevice("plug").?.state);
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(2));
}

test "nextDelay follows the earliest deadline and paces failed actions" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.printing_check = alwaysPrinting;
    ctx.printing_ctx = &ctx;
    try ctx.addDevice(.{ .name = "a", .type_str = "gpio", .state = "on", .locked_while_printing = true });
    try ctx.addDevice(.{ .name = "b", .type_str = "gpio", .state = "off", .off_when_shutdown = true, .off_when_shutdown_delay = 3 });
    try testing.expectEqual(@as(?f64, null), ctx.nextDelay(100));
    ctx.findDevice("a").?.auto_off_at = 110;
    try testing.expectEqual(@as(?f64, 10), ctx.nextDelay(100));
    ctx.onKlippyState("shutdown", 100);
    try testing.expectEqual(@as(?f64, 3), ctx.nextDelay(100));
    ctx.onKlippyState("ready", 101);
    try testing.expectEqual(@as(?f64, 0), ctx.nextDelay(110));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try ctx.tick(110, arena.allocator());
    try testing.expectEqualStrings("on", ctx.findDevice("a").?.state);
    try testing.expectEqual(@as(?f64, retry_interval), ctx.nextDelay(110));
}

test "timer worker sleeps past its first pass, wakes for new deadlines and stops promptly" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var ctx = PowerCtx.init(std.heap.smp_allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.core = &core;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .timer = 0.02 });
    // The worker resets the event right before it sleeps.
    ctx.timer_wake.set(io);
    try ctx.startTimerWorker();
    for (0..400) |_| {
        if (!ctx.timer_wake.isSet()) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    _ = try core.run(io, PowerCtx.processDevice, .{ &ctx, "psu", "on", false, arena.allocator() });
    const off = for (0..400) |_| {
        core.lock(io);
        const done = std.mem.eql(u8, ctx.findDevice("psu").?.state, "off");
        core.unlock(io);
        if (done) break true;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else false;
    try testing.expect(off);
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    ctx.stopTimerWorker();
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 1000);
}

test "an unreachable device does not delay requests to another" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, null);
    defer device.server.deinit(io);
    var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
    defer serving.cancel(io);
    var core = Core.init();
    var ctx = PowerCtx.init(std.heap.smp_allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.core = &core;
    var url: [96]u8 = undefined;
    try ctx.addDevice(.{ .name = "dead", .type_str = "http", .state = "off", .on_url = try device.url(&url, "/on") });
    try ctx.addDevice(.{ .name = "relay", .type_str = "gpio", .state = "off" });
    const Request = struct {
        fn run(c: *PowerCtx, name: []const u8) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            _ = c.core.?.run(c.io.?, PowerCtx.processDevice, .{ c, name, "on", false, arena.allocator() }) catch {};
        }
    };
    var stalled = try io.concurrent(Request.run, .{ &ctx, "dead" });
    defer stalled.cancel(io);
    for (0..400) |_| {
        core.lock(io);
        const busy = ctx.findDevice("dead").?.busy;
        core.unlock(io);
        if (busy) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    Request.run(&ctx, "relay");
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 1000);
    try testing.expectEqualStrings("on", ctx.findDevice("relay").?.state);
}

test "a status query without an answer does not lengthen another device's timer" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, null);
    defer device.server.deinit(io);
    var core = Core.init();
    var ctx = PowerCtx.init(std.heap.smp_allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.core = &core;
    var url: [96]u8 = undefined;
    try ctx.addDevice(.{ .name = "dead", .type_str = "http", .state = "init", .status_url = try device.url(&url, "/status"), .awaiting_status = true });
    try ctx.addDevice(.{ .name = "pulse", .type_str = "gpio", .state = "off", .timer = 0.02 });
    try ctx.startTimerWorker();
    const query = try device.server.accept(io);
    defer query.close(io);
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    _ = try core.run(io, PowerCtx.processDevice, .{ &ctx, "pulse", "on", false, arena.allocator() });
    for (0..400) |_| {
        core.lock(io);
        const off = std.mem.eql(u8, ctx.findDevice("pulse").?.state, "off");
        const querying = ctx.findDevice("dead").?.running;
        core.unlock(io);
        try testing.expect(querying);
        if (off) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.Timeout;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    ctx.stopTimerWorker();
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 1000);
}

test "the timer worker runs at most max_running devices at once" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var ctx = PowerCtx.init(std.heap.smp_allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.core = &core;
    var name: [8]u8 = undefined;
    for (0..max_running + 2) |i| {
        try ctx.addDevice(.{ .name = try std.mem.print(&name, "d{d}", .{i}), .type_str = "gpio", .state = "off", .on_when_job_queued = true });
    }
    ctx.onJobQueued();
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    {
        core.lock(io);
        defer core.unlock(io);
        try testing.expectEqual(@as(?f64, null), ctx.startDue(io, &tasks));
        try testing.expectEqual(@as(usize, max_running), ctx.running);
    }
    try tasks.await(io);
    try testing.expectEqual(@as(usize, 0), ctx.running);
    try testing.expect(ctx.timer_wake.isSet());
    {
        core.lock(io);
        defer core.unlock(io);
        try testing.expectEqual(@as(?f64, null), ctx.startDue(io, &tasks));
        try testing.expectEqual(@as(usize, 2), ctx.running);
    }
    try tasks.await(io);
    var it = ctx.devices.valueIterator();
    while (it.next()) |dev| try testing.expectEqualStrings("on", dev.state);
}

test "sortedKeys returns every key in byte order and survives allocation failure" {
    var map = std.StringHashMap(u8).init(testing.allocator);
    defer map.deinit();
    for ([_][]const u8{ "b", "aa", "\xff", "", "a" }) |key| try map.put(key, 0);
    const keys = try sortedKeys(testing.allocator, map);
    defer testing.allocator.free(keys);
    for ([_][]const u8{ "", "a", "aa", "b", "\xff" }, keys) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectError(error.OutOfMemory, sortedKeys(testing.failing_allocator, map));
}

test "fuzz sortedKeys: ordered and complete" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [48]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var map = std.StringHashMap(void).init(testing.allocator);
            defer map.deinit();
            for (0..bytes.len / 3) |i| try map.put(bytes[i * 3 ..][0 .. 1 + bytes[i * 3] % 3], {});
            const keys = try sortedKeys(testing.allocator, map);
            defer testing.allocator.free(keys);
            try testing.expectEqual(map.count(), keys.len);
            for (keys[1..], keys[0 .. keys.len - 1]) |next, previous| try testing.expect(std.mem.lessThan(u8, previous, next));
        }
    }.run, .{});
}

test "fuzz canonicalAction: returns a listed action or null" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var bytes: [12]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const text = bytes[0..smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1)];
            const actions = [_][]const u8{ "on", "off", "toggle" };
            const action = canonicalAction(text, &actions) orelse return;
            for (actions) |listed| if (listed.ptr == action.ptr) return;
            return error.TestUnexpectedResult;
        }
    }.run, .{});
}

test "GPIO lines without initial_state are driven off at startup" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gpio23");
    for ([_][]const u8{ "export", "gpio23/direction" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gpio23/value", .data = "1" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power relay]\ntype: gpio\npin: gpio23\n");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.gpio_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try ctx.configure(io, &cfg);
    ctx.applyInitialStates();
    try testing.expectEqualStrings("off", ctx.findDevice("relay").?.state);
    try testing.expectEqualStrings("0", try tmp.dir.readFileAlloc(io, "gpio23/value", a, .limited(8)));
}

test "a Klipper device returns to init on disconnect and reapplies initial_state when ready" {
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[power pin]\ntype: klipper_device\nobject_name: output_pin test\nenable_native_driver: true\ninitial_state: on\n");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(testing.io, &cfg);
    const dev = ctx.findDevice("pin").?;
    ctx.onKlippyState("ready", 1);
    try testing.expect(dev.pending_initial);
    dev.pending_initial = false;
    ctx.onKlippyState("shutdown", 2);
    try testing.expectEqualStrings("error", dev.state);
    ctx.onKlippyState("disconnected", 3);
    try testing.expectEqualStrings("init", dev.state);
    ctx.onKlippyState("ready", 4);
    try testing.expect(dev.pending_initial);
}

test "generic request wrapper validates headers, resets defaults and exposes response text" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var request: GenericRequest = .{ .ctx = &ctx, .alloc = a, .url = "http://device/on", .default_url = "http://device/on" };
    _ = try GenericRequest.call(&request, "http_request.set_url", &.{.{ .string = "http://device/other" }}, .empty, a);
    _ = try GenericRequest.call(&request, "http_request.set_method", &.{.{ .string = "POST" }}, .empty, a);
    try testing.expectError(error.EvalError, request.addHeader("bad\nname", "value"));
    try testing.expectError(error.EvalError, request.addHeader("valid", "bad\r\nvalue"));
    try request.addHeader("x-device", "value");
    _ = try GenericRequest.call(&request, "http_request.reset", &.{}, .empty, a);
    try testing.expectEqualStrings("http://device/on", request.url);
    try testing.expectEqual(.GET, request.method);
    try testing.expectEqual(@as(usize, 0), request.headers.items.len);
    request.response.body = "on";
    request.sent = true;
    var marker: std.json.ObjectMap = .empty;
    try marker.put(a, "__native", .{ .string = "http_request" });
    var vars: std.json.ObjectMap = .empty;
    try vars.put(a, "http_request", .{ .object = marker });
    var template = try templates.Template.init(testing.allocator, "{ http_request.last_response().text }");
    defer template.deinit();
    try testing.expectEqualStrings("on", try template.renderText(a, vars, .{ .ctx = &request, .call = GenericRequest.call }));
}

test "a request template inspects failed answers and may try again" {
    const io = testing.io;
    const refused = "HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnope";
    var device = try DeviceDouble.bind(io, refused);
    defer device.server.deinit(io);
    device.on_request = struct {
        fn run(self: *DeviceDouble) void {
            // The second URL works.
            self.reply = if (std.mem.startsWith(u8, self.request_line[0..self.request_len], "GET /b ")) "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\non" else refused;
        }
    }.run;
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var url_buf: [64]u8 = undefined;
    const url = try device.url(&url_buf, "/a");
    const again = "{% set r = http_request.send(method='post') %}{% if r.has_error() and r.status_code == 404 and r.text == 'nope' %}{% do http_request.send(url=urls.off) %}{% endif %}";
    for ([_]struct { []const u8, ?anyerror }{
        .{ again, null },
        .{ "{% do http_request.send(method='post') %}", error.HttpStatusBeforeEffect },
        .{ "{% do http_request.send(method='post').raise_for_status() %}{% do http_request.send(url=urls.off) %}", error.HttpStatusBeforeEffect },
        .{ "{% do http_request.send(url='http://127.0.0.1:1/', method='post') %}{% if http_request.last_response().status_code != 500 %}{% do http_request.send(url=urls.off) %}{% endif %}", error.ConnectionRefused },
    }) |case| {
        if (ctx.devices.fetchRemove("plug")) |removed| {
            var old = removed.value;
            ctx.gpa.free(removed.key);
            old.deinit(ctx.gpa);
        }
        try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = url, .off_url = try a.print("{s}b", .{url[0 .. url.len - 1]}), .request_template = case[0], .response_template = "{ http_request.last_response().text }" });
        if (case[1]) |expected| try testing.expectError(expected, ctx.genericRequest(a, "plug", "on")) else try testing.expectEqualStrings("on", try ctx.genericRequest(a, "plug", "on"));
    }
}

test "an attempt without an answer drops the answer of the attempt before" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, null);
    defer device.server.deinit(io);
    device.on_request = struct {
        fn run(self: *DeviceDouble) void {
            self.reply = if (self.requests == 1) "HTTP/1.1 503 Busy\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbusy" else "no HTTP\r\n\r\n";
        }
    }.run;
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var url_buf: [64]u8 = undefined;
    const url = try device.url(&url_buf, "/");
    var body: [64]u8 = undefined;
    var reply: Reply = .{};
    try testing.expectError(error.HttpStatus, deviceRequestHeaders(testing.allocator, io, .GET, url, null, &.{}, http_timeout, &body, &reply));
    try testing.expectEqualDeep(Reply{ .status = .service_unavailable, .body = "busy" }, reply);
    if (deviceRequestHeaders(testing.allocator, io, .GET, url, null, &.{}, http_timeout, &body, &reply)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expectEqualDeep(Reply{}, reply);
}

test "an answer stays as it was when another request follows" {
    const io = testing.io;
    var device = try DeviceDouble.bind(io, null);
    defer device.server.deinit(io);
    device.on_request = struct {
        fn run(self: *DeviceDouble) void {
            self.reply = if (std.mem.startsWith(u8, self.request_line[0..self.request_len], "GET /login ")) "HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"token\":\"abc\"}" else "HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\nxxxxxxxxxxxxxxx";
        }
    }.run;
    var serving = try io.concurrent(DeviceDouble.serveAll, .{&device});
    defer serving.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(a);
    const url = try device.url(try a.alloc(u8, 64), "");
    try cfg.parseString(try a.print(
        \\[power plug]
        \\type: http
        \\on_url: {s}/login
        \\off_url: {s}/off
        \\status_url: {s}/status
        \\request_template:
        \\  {{% if command == "on" %}}
        \\    {{% set login = http_request.send() %}}
        \\    {{% set token = login.json().token %}}
        \\    {{% do http_request.send(url=urls.off) %}}
        \\    {{% do http_request.send(url=urls.off ~ "/" ~ token ~ "/" ~ login.text|length ~ login.text[2]) %}}
        \\  {{% else %}}{{% do http_request.send() %}}{{% endif %}}
        \\response_template: {{command if command != "status" else "off"}}
        \\
    , .{ url, url, url }));
    try ctx.configure(io, &cfg);
    try testing.expectEqualStrings("on", try ctx.processDevice("plug", "on", false, a));
    try testing.expectEqualStrings("GET /off/abc/15t HTTP/1.1\r\n", device.request_line[0..device.request_len]);
}

test "a JSON body carries its content type and send overrides last for one request" {
    const io = testing.io;
    var ip = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const Recorder = struct {
        fn run(aio: std.Io, listener: *std.Io.net.Server, heads: *[2][1024]u8) void {
            for (heads) |*head| {
                const stream = listener.accept(aio) catch return;
                defer stream.close(aio);
                var rbuf: [1024]u8 = undefined;
                var r = stream.reader(aio, &rbuf);
                var w: std.Io.Writer = .fixed(head);
                while (r.interface.takeDelimiterInclusive('\n')) |line| {
                    w.writeAll(line) catch return;
                    if (line.len <= 2) break;
                } else |_| return;
                @memset(head[w.end..], 0);
                var wbuf: [128]u8 = undefined;
                var out = stream.writer(aio, &wbuf);
                out.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\non") catch return;
                out.interface.flush() catch return;
            }
        }
    };
    var heads: [2][1024]u8 = undefined;
    var recording = try io.concurrent(Recorder.run, .{ io, &server, &heads });
    defer recording.cancel(io);
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try a.print("http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = url, .request_template = "{% do http_request.add_header('X-A', 'old') %}{% do http_request.add_header('x-a', 'new') %}" ++
        "{% do http_request.send(method='post', body={'on': true}) %}{% do http_request.send(headers={'x-b': 'c'}) %}", .response_template = "on" });
    try testing.expectEqualStrings("on", try ctx.genericRequest(a, "plug", "on"));
    recording.await(io);
    for ([_]struct { usize, []const u8, bool }{
        .{ 0, "POST / ", true }, .{ 0, "content-type: application/json\r\n", true }, .{ 0, ": new\r\n", true },  .{ 0, ": old\r\n", false },
        .{ 1, "GET / ", true },  .{ 1, "content-type", false },                      .{ 1, "x-b: c\r\n", true }, .{ 1, ": new\r\n", false },
    }) |case| {
        errdefer std.debug.print("{s} in:\n{s}\n", .{ case[1], std.mem.sliceTo(&heads[case[0]], 0) });
        try testing.expectEqual(case[2], std.mem.find(u8, &heads[case[0]], case[1]) != null);
    }
}

test "request template method calls cannot retain more than the request memory budget" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(testing.io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target: [1024]u8 = @splat('x');
    const source = try a.print("{{% for i in range(1000) %}}{{% do http_request.set_url('{s}') %}}{{% endfor %}}", .{target});
    try ctx.addDevice(.{ .name = "plug", .type_str = "http", .state = "off", .on_url = "invalid", .request_template = source, .response_template = "on" });
    try testing.expectError(error.OutOfMemory, ctx.genericRequest(a, "plug", "on"));
}

test "generic request setters free replaced url, payload and headers" {
    // Testing allocator catches a missing free on replace/reset/clear:
    // leaked dupes surface as leak reports at scope exit.
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    const a = testing.allocator;
    var request: GenericRequest = .{ .ctx = &ctx, .alloc = a, .url = "http://device/on", .default_url = "http://device/on" };
    defer {
        if (request.url.ptr != request.default_url.ptr) a.free(request.url);
        if (request.payload) |p| a.free(p.text);
        for (request.headers.items) |h| {
            a.free(h.name);
            a.free(h.value);
        }
        request.headers.deinit(a);
    }
    _ = try GenericRequest.call(&request, "http_request.set_url", &.{.{ .string = "http://device/other" }}, .empty, a);
    _ = try GenericRequest.call(&request, "http_request.set_url", &.{.{ .string = "http://device/third" }}, .empty, a);
    _ = try GenericRequest.call(&request, "http_request.set_body", &.{.{ .string = "one" }}, .empty, a);
    _ = try GenericRequest.call(&request, "http_request.set_body", &.{.{ .string = "two" }}, .empty, a);
    try request.addHeader("x-one", "1");
    try request.addHeader("x-two", "2");
    _ = try GenericRequest.call(&request, "http_request.reset", &.{}, .empty, a);
    try testing.expectEqualStrings("http://device/on", request.url);
    try testing.expect(request.payload == null);
    try testing.expectEqual(@as(usize, 0), request.headers.items.len);
    try request.addHeader("x-three", "3");
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(a);
    try object.put(a, "x-four", .{ .string = "4" });
    _ = try GenericRequest.call(&request, "http_request.set_headers", &.{.{ .object = object }}, .empty, a);
    try testing.expectEqual(@as(usize, 1), request.headers.items.len);
}

test "fuzz generic request wrapper rejects unsafe header bytes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var ctx = PowerCtx.init(testing.allocator, null);
            defer ctx.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var request: GenericRequest = .{ .ctx = &ctx, .alloc = arena.allocator(), .url = "", .default_url = "" };
            const methods = [_][]const u8{ "http_request.set_url", "http_request.set_method", "http_request.set_body", "http_request.add_header", "http_request.set_headers", "http_request.reset", "http_request.last_response", "response.json", "response.text", "async_sleep" };
            const method = methods[bytes[0] % methods.len];
            _ = GenericRequest.call(&request, method, &.{ .{ .string = bytes[0..32] }, .{ .string = bytes[32..] } }, .empty, arena.allocator()) catch {};
            request.addHeader(bytes[0..32], bytes[32..]) catch return;
            try testing.expect(std.mem.findAny(u8, request.headers.items[0].name, "\r\n") == null);
            try testing.expect(std.mem.findAny(u8, request.headers.items[0].value, "\r\n") == null);
        }
    }.run, .{});
}

test "external status changes run services only when action processing is unrestricted" {
    const Actions = struct {
        calls: usize = 0,
        fn service(raw: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    const io = testing.io;
    for ([_]bool{ true, false }) |restrict| {
        var device = try DeviceDouble.bind(io, "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"ison\":true}");
        defer device.server.deinit(io);
        var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
        defer serving.cancel(io);
        var ctx = PowerCtx.init(testing.allocator, null);
        defer ctx.deinit();
        ctx.setIo(io);
        var actions: Actions = .{};
        ctx.action_ctx = &actions;
        ctx.service_action = Actions.service;
        var url: [96]u8 = undefined;
        try ctx.addDevice(.{ .name = "plug", .type_str = "shelly", .state = "off", .status_url = try device.url(&url, "/status"), .restrict_action_processing = restrict, .bound_services = "klipper,klipper.service" });
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectEqualStrings("on", try ctx.processDevice("plug", "status", false, arena.allocator()));
        try testing.expectEqual(@as(usize, if (restrict) 0 else 1), actions.calls);
    }
}

test "bound service validation normalizes names and rejects unavailable bindings" {
    const Validation = struct {
        calls: usize = 0,
        fn validate(raw: *anyopaque, _: std.mem.Allocator, name: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (!std.mem.eql(u8, name, "klipper")) return error.ServiceNotInstalled;
        }
    };
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    var validation: Validation = .{};
    ctx.action_ctx = &validation;
    ctx.service_validate = Validation.validate;
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .bound_services = " klipper.service,klipper" });
    try ctx.validateBoundServices(testing.allocator);
    try testing.expectEqual(@as(usize, 1), validation.calls);
    try ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .bound_services = "unknown" });
    try testing.expectError(error.ServiceNotInstalled, ctx.validateBoundServices(testing.allocator));
}

test "fuzz power config validates numeric and template fields without leaking" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var cfg = Config.init(testing.allocator);
            defer cfg.deinit();
            const source = try arena.allocator().print("[power test]\ntype: gpio\npin: gpio2\ntimer: {s}\nresponse_template: {s}\n", .{ bytes[0..16], bytes[16..] });
            cfg.parseString(source) catch return;
            var ctx = PowerCtx.init(testing.allocator, null);
            defer ctx.deinit();
            ctx.configure(testing.io, &cfg) catch {};
        }
    }.run, .{});
}

test "fuzz power timers and internal requests preserve valid states" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const n = smith.valueRangeAtMostWithHash(u16, 0, 1000, 0);
            var ctx = PowerCtx.init(testing.allocator, null);
            defer ctx.deinit();
            try ctx.addDevice(.{ .name = "p", .type_str = "gpio", .state = "off", .on_when_job_queued = true, .off_when_shutdown = true, .timer = @as(f64, @floatFromInt(n)) + 1 });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            ctx.onJobQueued();
            try ctx.tick(n, arena.allocator());
            ctx.onKlippyState("shutdown", n);
            try ctx.tick(@as(f64, @floatFromInt(n)) + 2, arena.allocator());
            try testing.expectEqualStrings("off", ctx.findDevice("p").?.state);
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 1);
            _ = handleRemotePower(&ctx, .{ .string = &bytes }, arena.allocator()) catch {};
            try ctx.addDevice(.{ .name = "bound", .type_str = "gpio", .state = "off", .bound_services = &bytes });
            const Validator = struct {
                fn validate(_: *anyopaque, _: std.mem.Allocator, _: []const u8) !void {}
            };
            ctx.action_ctx = &ctx;
            ctx.service_validate = Validator.validate;
            try ctx.validateBoundServices(arena.allocator());
        }
    }.run, .{});
}

test "addDevice caps the registry at max_devices, replacements still work" {
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    var name_buf: [32]u8 = undefined;
    for (0..max_devices) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "dev{d}", .{i});
        try ctx.addDevice(.{ .name = name, .type_str = "gpio", .state = "off" });
    }
    try testing.expectEqual(max_devices, ctx.devices.count());
    const extra = try std.fmt.bufPrint(&name_buf, "dev{d}", .{max_devices});
    try testing.expectError(error.ServiceUnavailable, ctx.addDevice(.{ .name = extra, .type_str = "gpio", .state = "off" }));
    try ctx.addDevice(.{ .name = "dev0", .type_str = "gpio", .state = "on" });
    try testing.expectEqual(max_devices, ctx.devices.count());
    try testing.expectEqualStrings("on", ctx.findDevice("dev0").?.state);
}

test "power migration requires activation for simulated drivers" {
    const a = testing.allocator;
    var cfg = Config.init(a);
    defer cfg.deinit();
    var ctx = PowerCtx.init(a, null);
    defer ctx.deinit();
    for ([_][]const u8{ "tplink_smartplug", "homeseer", "homeassistant", "loxonev1", "smartthings", "hue", "rf", "mqtt", "uhubctl", "klipper_device" }) |kind| {
        const section = try a.print("[power {s}]\ntype: {s}\ninitial_state: on\n", .{ kind, kind });
        defer a.free(section);
        try cfg.parseString(section);
    }
    try ctx.configure(testing.io, &cfg);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var devices = ctx.devices.valueIterator();
    while (devices.next()) |dev| {
        try testing.expectEqualStrings("error", dev.state);
        try testing.expectError(error.DeviceRequestFailed, ctx.processDevice(dev.name, "on", true, arena.allocator()));
    }
}

test "native network drivers issue status requests with Core unlocked" {
    const io = testing.io;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "homeseer", "{\"Devices\":[{\"status\":\"On\"}]}", "/JSON?" },
        .{ "homeassistant", "{\"state\":\"on\"}", "/api/states/1" },
        .{ "loxonev1", "{\"LL\":{\"value\":\"1\"}}", "/jdev/sps/io/2" },
        .{ "smartthings", "{\"switch\":{\"value\":\"on\"}}", "/v1/devices/1/components/main/capabilities/switch/status" },
        .{ "hue", "{\"state\":{\"on\":true}}", "/api/test/lights/1" },
        .{ "tasmota", "{\"POWER1\":\"OFF\",\"POWER2\":\"ON\"}", "/cm?" },
        .{ "shelly", "{\"ison\":true}", "/relay/2" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var core = Core.init();
        const reply = try a.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ case[1].len, case[1] });
        var device = try DeviceDouble.bind(io, reply);
        defer device.server.deinit(io);
        device.core = &core;
        var cfg = Config.init(a);
        defer cfg.deinit();
        try cfg.parseString(try a.print("[power test]\ntype: {s}\nenable_native_driver: true\nprotocol: http\naddress: 127.0.0.1\nport: {d}\nuser: test\ntoken: x\ndevice: 1\ndevice_id: 1\noutput_id: 2\n", .{ case[0], device.server.socket.address.getPort() }));
        var ctx = PowerCtx.init(testing.allocator, null);
        defer ctx.deinit();
        ctx.core = &core;
        ctx.setIo(io);
        try ctx.configure(testing.io, &cfg);
        var serving = try io.concurrent(DeviceDouble.serveOne, .{&device});
        defer serving.cancel(io);
        const actual = try core.run(io, PowerCtx.processDevice, .{ &ctx, "test", "status", false, a });
        try testing.expectEqualStrings("on", actual);
        serving.await(io);
        try testing.expect(std.mem.find(u8, device.request_line[0..device.request_len], case[2]) != null);
    }
}

test "power devices without a transport cannot simulate successful switching" {
    const a = testing.allocator;
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power broken]\ntype: http\nstatus_url: http://127.0.0.1/status\n");
    var ctx = PowerCtx.init(a, null);
    defer ctx.deinit();
    try ctx.configure(testing.io, &cfg);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectError(error.DeviceRequestFailed, ctx.processDevice("broken", "on", false, arena.allocator()));
}

test "native power subscriptions track external changes and disconnects" {
    const a = testing.allocator;
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power pin]\ntype: klipper_device\nobject_name: output_pin test\nenable_native_driver: true\n[power lamp]\ntype: mqtt\ncommand_topic: set\nstate_topic: state\ncommand_payload: {command}\nenable_native_driver: true\n");
    var ctx = PowerCtx.init(a, null);
    defer ctx.deinit();
    try ctx.configure(testing.io, &cfg);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    ctx.onBrokerState(true);
    ctx.onBrokerMessage("state", "ON", tmp);
    try testing.expectEqualStrings("on", try ctx.processDevice("lamp", "status", false, tmp));
    ctx.onBrokerMessage("other", "off", tmp);
    try testing.expectEqualStrings("on", ctx.findDevice("lamp").?.state);
    ctx.onBrokerState(false);
    try testing.expectEqualStrings("error", ctx.findDevice("lamp").?.state);
    ctx.onKlippyState("ready", 0);
    ctx.onKlippyStatus(try std.json.parseFromSliceLeaky(std.json.Value, tmp, "{\"output_pin test\":{\"value\":1.0}}", .{}));
    try testing.expectEqualStrings("on", ctx.findDevice("pin").?.state);
    ctx.onKlippyState("shutdown", 1);
    try testing.expectError(error.DeviceRequestFailed, ctx.processDevice("pin", "on", false, tmp));
    try testing.expectEqualStrings("error", ctx.findDevice("pin").?.state);
    try ctx.tick(2, tmp);
    try testing.expect(!ctx.findDevice("pin").?.external_change);
}

test "native power RF transmission returns the fixture pin to idle" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gpio23");
    for ([_][]const u8{ "export", "gpio23/direction", "gpio23/value" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power rf]\ntype: rf\npin: gpio23\non_code: 10\noff_code: 01\nenable_native_driver: true\ntimer: 10\n");
    var ctx = PowerCtx.init(testing.allocator, null);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.gpio_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try ctx.configure(testing.io, &cfg);
    try testing.expectEqualStrings("on", try ctx.processDevice("rf", "on", false, a));
    try testing.expect(ctx.findDevice("rf").?.auto_off_at != null);
    try testing.expectEqualStrings("0", try tmp.dir.readFileAlloc(io, "gpio23/value", a, .limited(8)));
}

test "fuzz native power unsolicited MQTT and Klippy status" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var raw: [100]u8 = undefined;
            smith.bytesWithHash(&raw, 1);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var cfg = Config.init(a);
            defer cfg.deinit();
            try cfg.parseString("[power p]\ntype: mqtt\ncommand_topic: set\ncommand_payload: {command}\nstate_topic: state\nenable_native_driver: true\n[power k]\ntype: klipper_device\nobject_name: output_pin test\nenable_native_driver: true\n");
            var ctx = PowerCtx.init(testing.allocator, null);
            defer ctx.deinit();
            try ctx.configure(testing.io, &cfg);
            ctx.onBrokerState(true);
            ctx.onBrokerMessage("state", &raw, a);
            ctx.onKlippyStatus(std.json.parseFromSliceLeaky(std.json.Value, a, &raw, .{}) catch .null);
            ctx.onBrokerState(false);
            try testing.expectEqualStrings("error", ctx.findDevice("p").?.state);
        }
    }.run, .{});
}
