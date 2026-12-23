//! machine.* core API component — Moonraker-compatible machine management.
//!
//! Mirrors the endpoints registered in
//! `vendor/moonraker/moonraker/components/machine.py` and the `machine.proc_stats`
//! endpoint from `vendor/moonraker/moonraker/components/proc_stats.py`:
//!
//!   GET  /machine/system_info        → machine.system_info
//!   GET  /machine/proc_stats         → machine.proc_stats
//!   POST /machine/reboot             → machine.reboot
//!   POST /machine/shutdown           → machine.shutdown
//!   POST /machine/services/restart   → machine.services.restart
//!   POST /machine/services/stop      → machine.services.stop
//!   POST /machine/services/start     → machine.services.start
//!   GET  /machine/sudo/info          → machine.sudo.info
//!   POST /machine/sudo/password      → machine.sudo.password
//!   GET  /machine/peripherals/usb    → machine.peripherals.usb
//!   GET  /machine/peripherals/serial → machine.peripherals.serial
//!   GET  /machine/peripherals/video  → machine.peripherals.video
//!   GET  /machine/peripherals/canbus → machine.peripherals.canbus
//!
//! Reboot/shutdown are DELIBERATE NO-OPs: they return Moonraker's "ok" shape
//! but never touch the host. AGENT: do not implement them, not behind a flag
//! and not as a provider. `systemctl reboot` rebooted the dev host. See
//! handleReboot/handleShutdown.
//! Service actions (start/stop/restart) run real `systemctl` commands when io is
//! wired; they fall back to optimistic in-memory state in unit tests (io == null).
//!
//! REAL DATA WHERE READABLE. system_info and proc_stats read the live Linux
//! /proc and /sys trees (cpuinfo, meminfo, os-release, /proc/stat,
//! /proc/net/dev, thermal zones). Every parser is split into a pure function
//! that takes the file *contents* as a slice (so it can be fuzzed with
//! malformed/truncated input without touching the real filesystem) plus a thin
//! wrapper that reads the file and feeds the parser. Parsers never crash on
//! garbage; they return the zeroed/empty default shape instead.
//!
//! Fields that require systemd / dbus / a Raspberry Pi mailbox (service_state,
//! virtualization details, throttled_state, canbus enumeration) get faithful
//! empty/default values matching what Moonraker reports when those subsystems
//! are unavailable. The SHAPE of every response matches upstream exactly.

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const webreq = @import("../json/params.zig");
const registry = @import("../server/registry.zig");
const notify = @import("../server/notify.zig");
const jv = @import("../json/value.zig");
const usb_ids = @import("usb_ids.zig");
const clock = @import("../util/clock.zig");
const sleep = @import("../util/sleep.zig");
const rounding = @import("../util/rounding.zig");
const process = @import("../util/process.zig");
const Core = @import("../server/core.zig").Core;
const video_modes = @import("video_modes.zig");
const canbus = @import("canbus.zig");
const authorization = @import("authorization.zig");
const jsonrpc = @import("../jsonrpc.zig");

const Registry = registry.Registry;
const NotifyBus = notify.NotifyBus;
const Dir = std.Io.Dir;
/// Bounded FIFO replay ledger for service actions under an HTTP
/// Idempotency-Key (transport-injected key). Restart is relative
/// (stop+start), not set-to-state: a lost-response retry must not
/// bounce the service again. Keys older than the newest 128 logical
/// operations may be forgotten; a replay after that window restarts
/// again (documented retention ceiling, same as power ledgers).
const max_service_action_replays: usize = 128;
const ServiceActionReplay = struct {
    key: []const u8,
    action: ServiceAction,
    service: []const u8,
};

// --- File paths (mirrors machine.py / proc_stats.py constants) ---

const CPUINFO_PATH = "/proc/cpuinfo";
const MEMINFO_PATH = "/proc/meminfo";
const OS_RELEASE_PATH = "/etc/os-release";
const CGROUP_PATH = "/proc/1/cgroup";
const CPU_STAT_PATH = "/proc/stat";
const NET_DEV_PATH = "/proc/net/dev";
const TEMPERATURE_PATH = "/sys/class/thermal/thermal_zone0/temp";
const SD_CID_PATH = "/sys/block/mmcblk0/device/cid";
const SD_CSD_PATH = "/sys/block/mmcblk0/device/csd";

/// SD card manufacturer IDs (hex string → name), from Moonraker's SD_MFGRS.
const sd_manufacturers = std.StaticStringMap([]const u8).initComptime(.{
    .{ "1b", "Samsung" },
    .{ "03", "Sandisk" },
    .{ "74", "PNY" },
});

/// Moonraker's assets/default_allowed_services. With the moonraker/klipper
/// prefixes in `isServiceAllowed`, the only services discovery reports and
/// service actions accept.
pub const default_allowed_services = [_][]const u8{
    "klipper",
    "klipper_mcu",
    "webcamd",
    "MoonCord",
    "KlipperScreen",
    "moonraker-telegram-bot",
    "moonraker-obico",
    "sonar",
    "crowsnest",
    "octoeverywhere",
    "ratos-configurator",
};

/// System provider kind — which init/service manager drives machine.services.*
/// (Moonraker's `provider` config). phobos collapses systemd_cli/systemd_dbus to
/// one `systemd` path (both shell out to `systemctl`); `supervisord*` uses
/// `supervisorctl`; Forge-X `simple` runs `<script_path>/<service> <action>`.
/// `none` keeps service state in-memory only. reboot/shutdown stay deliberate
/// no-ops for every provider, including `simple` (host safety).
pub const Provider = enum { systemd, supervisord, simple, none };

/// Parse a Moonraker `provider` config string; null if unknown, so a typo
/// (`systemd..dbus`, `supervizor`) fails startup instead of silently
/// running systemctl against a supervisor host (or vice versa).
pub fn parseProvider(name: []const u8) ?Provider {
    if (std.mem.eql(u8, name, "systemd_dbus") or std.mem.eql(u8, name, "systemd_cli")) return .systemd;
    if (std.mem.startsWith(u8, name, "supervisord")) return .supervisord;
    if (std.mem.eql(u8, name, "simple")) return .simple;
    if (std.mem.eql(u8, name, "none")) return .none;
    return null;
}

/// Map a Moonraker `provider` config string to phobos's provider kind.
/// Unknown strings fall back to systemd (internal/test use); startup
/// config must use `parseProvider` and reject null.
pub fn providerKind(name: []const u8) Provider {
    return parseProvider(name) orelse .systemd;
}

/// Kill bound for one service-manager or `ip` command, in seconds. Moonraker
/// gives supervisorctl 6 s; the commands run under Core.
const cmd_timeout_s: f64 = 6;
/// Cap on the stdout and on the stderr bytes one spawned command may buffer.
const cmd_output_limit = 256 * 1024;
const service_poll_ticks = 2;
/// Cap on the services registry. Discovery admits at most
/// `max_allowed_services` config-listed names plus the arbitrary
/// moonraker*/klipper* prefix names; a hostile or broken provider
/// inventory must not grow this map without bound.
const max_registered_services = 512;

/// systemd ActiveState values (unit_active_state_table).
const known_active_states = [_][]const u8{ "active", "reloading", "inactive", "failed", "activating", "deactivating", "maintenance", "refreshing" };
/// systemd SubState values of a service unit (service_state_table).
const known_sub_states = [_][]const u8{
    "dead",                  "condition",     "start-pre",                "start",
    "start-post",            "running",       "exited",                   "refresh-extensions",
    "refresh-credentials",   "reload",        "reload-signal",            "reload-notify",
    "reload-post",           "mounting",      "stop",                     "stop-watchdog",
    "stop-sigterm",          "stop-sigkill",  "stop-post",                "final-watchdog",
    "final-sigterm",         "final-sigkill", "dead-before-auto-restart", "failed-before-auto-restart",
    "dead-resources-pinned", "auto-restart",  "auto-restart-queued",      "cleaning",
};

/// Comptime perfect-hash intern map: a known systemd state string → its static
/// literal. Derived from the arrays above at compile time (no duplication, no
/// runtime/heap cost), replacing the per-query linear scan in `internState`.
const state_intern_map = blk: {
    const all = known_active_states ++ known_sub_states;
    var kvs: [all.len]struct { []const u8, []const u8 } = undefined;
    for (all, 0..) |s, i| kvs[i] = .{ s, s };
    break :blk std.StaticStringMap([]const u8).initComptime(kvs);
};

// --- Context ---

/// machine.* state. Mostly stateless; holds the sudo password (set via
/// machine.sudo.password) and the live io used for reading /proc & /sys. io is
/// wired after the event loop starts (setIo); handlers fall back to empty
/// shapes when io is absent (pure unit tests).
///
/// run_cmd_fn, when non-null, replaces std.process.run calls in handlers
/// (services.*, reboot, shutdown) so integration tests can intercept systemctl
/// invocations without touching the host.
pub const MachineCtx = struct {
    pub const RunCmdResult = struct { stdout: []u8, stderr: []u8 };
    pub const RunCmdFn = *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!RunCmdResult;

    /// Length of the moonraker_stats ring buffer (Moonraker keeps 30 samples).
    pub const moonraker_stats_len = 30;

    gpa: std.mem.Allocator,
    clock_io: std.Io,
    usb_ids: ?usb_ids.Ctx = null,
    proc_cpu_wall: f64 = 0,
    proc_cpu_time: f64 = 0,
    io: ?std.Io = null,
    bus: ?*NotifyBus = null,
    /// Runtime handlers hold Core; command execution releases it while waiting.
    core: ?*Core = null,
    service_mutex: std.Io.Mutex = .init,
    peripheral_mutex: std.Io.Mutex = .init,
    service_poll_enabled: std.atomic.Value(bool) = .init(false),
    /// Borrowed startup identity, also reported in system_info.instance_ids.
    unit_name: []const u8 = "moonraker",
    /// Host identity seam (system_info processor/kernel_version, sudo
    /// linux_user). Null = live host via uname/geteuid; tests/sim set all
    /// three for byte-for-byte replay under a fake `std.Io`.
    uname_machine: ?[]const u8 = null,
    uname_release: ?[]const u8 = null,
    euid: ?u32 = null,
    /// Host filesystem seam for `system_info` host facts (/proc/cpuinfo,
    /// /etc/os-release, ...). Null = live host paths via `io`. When set,
    /// `buildSystemInfoValue` reads each fixed host file through this root
    /// instead, so a simulator can point every read at a canned tree and
    /// replay byte-for-byte. The existing uname/euid fields above still
    /// win for the fields they cover; this seam covers the file-backed
    /// remainder (cpu_count/desc, total_memory, distribution, sd_info,
    /// virtualization, /etc/passwd user lookup). Test/sim only: production
    /// wiring leaves it null.
    host_root: ?[]const u8 = null,
    /// Optional reference to the live connection registry for websocket_connections count.
    conns: ?*@import("../server/connections.zig").Connections = null,
    /// Configured system `provider` string (Moonraker's `[machine] provider`),
    /// reported verbatim in system_info and used to pick the service manager.
    /// Default matches Moonraker. `provider_owned` is true once setProvider has
    /// duped a config value (so deinit frees it; the default literal is not).
    provider_name: []const u8 = "systemd_dbus",
    provider_owned: bool = false,
    /// Forge-X `[machine] script_path`. `simple` runs `<script_path>/<service> <action>`.
    /// Empty means the action stays in-memory and no script is spawned.
    script_path: []const u8 = "",
    script_path_owned: bool = false,
    supervisord_config_path: ?[]u8 = null,
    /// `[machine] script_timeout` seconds: kill bound for each simple-provider script.
    script_timeout_s: f64 = 30,
    /// Serializes sudo requests, whose handlers run outside Core. Guards the sudo fields.
    sudo_mutex: std.Io.Mutex = .init,
    /// Set when a sudo password has been supplied. Owned by the ctx allocator.
    sudo_password: ?[]const u8 = null,
    /// Cached result of the last sudo validation (via sudo -S -l).
    /// Internal only: `sudo/info` reports it solely on a fresh
    /// `check_access` run (Moonraker returns null otherwise).
    sudo_validated: ?bool = null,
    /// Command that validates the stored sudo password on stdin.
    sudo_check_argv: []const []const u8 = &sudo_list_argv,
    /// Proc stat timer stop flag. Set by deinit, polled by the timer thread.
    proc_stat_stop: std.Io.Event = .unset,
    /// Successful keyed service actions, oldest first (see ledger above).
    /// Guarded by service_mutex: check+record bracket the command run.
    service_action_replays: std.ArrayList(ServiceActionReplay) = .empty,
    /// Handle for the proc_stat timer thread, joined in deinit.
    proc_stat_thread: ?std.Thread = null,
    /// Rolling sample buffer for moonraker_stats (length `moonraker_stats_len`).
    moonraker_stats: [moonraker_stats_len]MoonrakerSample = @splat(.{}),
    moonraker_stats_head: usize = 0,
    moonraker_stats_count: usize = 0,
    /// Guards the ring above and the host readings below. Taken after Core, never before it.
    stats_mutex: std.Io.Mutex = .init,
    host_stats: ?HostStats = null,
    /// Counters of the previous host reading, for per-tick CPU and bandwidth deltas.
    cpu_prev: std.ArrayList(CpuSample) = .empty,
    net_prev: [max_net_ifaces]NetSample = @splat(.{}),
    /// Resolved at the first reading. Owned by `gpa`.
    cpu_temp_path: ?[]const u8 = null,
    /// Cached system_info, invalidated by service actions, polled changes and age
    /// (`system_info_max_age_s`). Cache replacement and copies hold Core; provider
    /// I/O releases it.
    system_info_cache: ?std.json.Value = null,
    system_info_arena: ?std.heap.ArenaAllocator = null,
    system_info_time: f64 = 0,
    /// Service state: name → { active_state, sub_state }, in discovery order.
    /// Holds discovered allowed services, or a fixed allowed name for providers
    /// without discovery. Requests cannot add arbitrary names. Keys own `gpa` storage.
    services: std.array_hash_map.String(ServiceEntry) = .empty,
    /// Set once service discovery has run (it runs at most once, like Moonraker).
    services_discovered: bool = false,
    allowed_services: ?[][]const u8 = null,
    /// When true, setIo will NOT spawn a proc_stat timer thread. Set by test
    /// harnesses before calling httpServer to avoid background-thread + thread-
    /// pool interactions that can deadlock tests.
    no_proc_stat_timer: bool = false,
    /// Mockable command-runner. When non-null, service / reboot / shutdown
    /// handlers call this instead of std.process.run. Opaque pointer is
    /// typically the test harness. Caller owns returned stdout and stderr.
    run_cmd_fn: ?RunCmdFn = null,
    run_cmd_ctx: ?*anyopaque = null,

    pub const ServiceEntry = struct {
        active_state: []const u8,
        sub_state: []const u8,

        fn active(active_state: []const u8, sub_state: []const u8) ServiceEntry {
            return .{ .active_state = active_state, .sub_state = sub_state };
        }
    };

    pub const MoonrakerSample = struct {
        time: f64 = 0,
        cpu_usage: f64 = 0,
        memory: i64 = 0,
        // mem_units is always "kB", so `sampleJson` adds it.
    };

    /// Map a systemctl state string to an interned (static) slice. Returns
    /// "unknown" for states not in the known set. Callers strip a trailing
    /// CR (CRLF output) via trimCr before lookup.
    fn internState(state: []const u8) []const u8 {
        return state_intern_map.get(state) orelse "unknown";
    }

    /// Set the configured system provider (from `[machine] provider`). The string
    /// is duped + owned; reported verbatim and used to pick the service manager.
    pub fn setProvider(self: *MachineCtx, name: []const u8) !void {
        const dup = try self.gpa.dupe(u8, name);
        if (self.provider_owned) self.gpa.free(self.provider_name);
        self.provider_name = dup;
        self.provider_owned = true;
    }

    /// Directory of Forge-X init scripts. A trailing slash is kept as given;
    /// `std.Io.Dir.path.join` builds `<dir>/<service>`.
    pub fn setScriptPath(self: *MachineCtx, path: []const u8) !void {
        const dup = try self.gpa.dupe(u8, path);
        if (self.script_path_owned) self.gpa.free(self.script_path);
        self.script_path = dup;
        self.script_path_owned = true;
    }

    pub fn setSupervisordConfigPath(self: *MachineCtx, path: []const u8) !void {
        if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidParams;
        const copy = try self.gpa.dupe(u8, path);
        if (self.supervisord_config_path) |old| self.gpa.free(old);
        self.supervisord_config_path = copy;
    }

    pub fn serviceAllowed(self: *const MachineCtx, name: []const u8) bool {
        if (!validServiceName(name)) return false;
        if (std.mem.startsWith(u8, name, "moonraker") or std.mem.startsWith(u8, name, "klipper")) return true;
        return self.listedService(name);
    }

    fn listedService(self: *const MachineCtx, name: []const u8) bool {
        if (self.allowed_services) |services| {
            for (services) |service| if (std.mem.eql(u8, service, name)) return true;
            return false;
        }
        return allowed_services_set.has(name);
    }

    pub fn loadAllowedServices(self: *MachineCtx, io: std.Io, datadir: []const u8) !void {
        const path = try std.Io.Dir.path.join(self.gpa, &.{ datadir, "moonraker.asvc" });
        defer self.gpa.free(path);
        const contents = std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(max_service_list_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.gpa.free(contents);
        try self.setAllowedServices(contents);
    }

    pub fn setAllowedServices(self: *MachineCtx, contents: []const u8) !void {
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| self.gpa.free(name);
            names.deinit(self.gpa);
        }
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            var name = std.mem.trim(u8, line, " \t\r");
            if (name.len == 0) continue;
            name = std.mem.cutSuffix(u8, name, ".service") orelse name;
            if (!validServiceName(name) or names.items.len >= max_allowed_services) return error.InvalidServiceName;
            const copy = try self.gpa.dupe(u8, name);
            names.append(self.gpa, copy) catch |err| {
                self.gpa.free(copy);
                return err;
            };
        }
        const owned = try names.toOwnedSlice(self.gpa);
        if (self.allowed_services) |old| {
            for (old) |name| self.gpa.free(name);
            self.gpa.free(old);
        }
        self.allowed_services = owned;
    }

    pub fn setIo(self: *MachineCtx, io: std.Io) !void {
        self.io = io;
        // Start the periodic proc_stat emission if a bus is wired.
        if (self.bus != null and !self.no_proc_stat_timer and self.proc_stat_thread == null) {
            self.proc_stat_stop.reset();
            self.proc_stat_thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, procStatTimerThread, .{self}) catch |err| {
                std.log.warn("machine proc_stat worker spawn failed: {s}", .{@errorName(err)});
                return err;
            };
        }
    }

    /// Set a mock command-runner for integration tests. When non-null,
    /// handler functions call fn(ctx, alloc, argv) instead of std.process.run.
    pub fn setRunCmdFn(self: *MachineCtx, run_cmd_fn: RunCmdFn, ctx: *anyopaque) void {
        self.run_cmd_fn = run_cmd_fn;
        self.run_cmd_ctx = ctx;
    }

    /// Call outside Core. Service commands retain the provider's allow-list.
    pub fn serviceAction(self: *MachineCtx, alloc: std.mem.Allocator, action: ServiceAction, name: []const u8) !void {
        if (self.core) |core| core.lock(self.clock_io);
        defer if (self.core) |core| core.unlock(self.clock_io);
        try self.serviceActionLocked(alloc, action, name);
    }

    /// Call under Core when runtime is wired, or before runtime starts.
    pub fn serviceActionLocked(self: *MachineCtx, alloc: std.mem.Allocator, action: ServiceAction, name: []const u8) !void {
        try performServiceAction(self, name, alloc, action, null);
    }

    /// Keyed variant: replay of (idem_key, action, service) is a no-op
    /// success. Caller holds Core (see serviceActionLocked).
    pub fn serviceActionKeyedLocked(self: *MachineCtx, alloc: std.mem.Allocator, action: ServiceAction, name: []const u8, idem_key: ?[]const u8) !void {
        try performServiceAction(self, name, alloc, action, idem_key);
    }

    /// Forge-X updater preflight. This action is never exposed as a public verb.
    pub fn verifyService(self: *MachineCtx, alloc: std.mem.Allocator, name: []const u8) !void {
        if (self.core) |core| core.lock(self.clock_io);
        defer if (self.core) |core| core.unlock(self.clock_io);
        self.lockServices();
        defer self.service_mutex.unlock(self.clock_io);
        if (!self.serviceAllowed(name) or !self.listedService(name)) return error.ServiceNotAllowed;
        if (providerKind(self.provider_name) != .simple or self.script_path.len == 0) return error.ServiceUnavailable;
        const path = try std.Io.Dir.path.join(alloc, &.{ self.script_path, name });
        defer alloc.free(path);
        try runDiscardingOutput(self, alloc, &.{ path, "verify" }, self.script_timeout_s);
    }

    /// Read-only power binding validation, called outside Core.
    pub fn validateBoundService(self: *MachineCtx, alloc: std.mem.Allocator, name: []const u8) !void {
        if (!self.serviceAllowed(name) or std.mem.eql(u8, name, self.unit_name)) return error.ServiceNotAllowed;
        if (self.core) |core| core.lock(self.clock_io);
        defer if (self.core) |core| core.unlock(self.clock_io);
        self.lockServices();
        defer self.service_mutex.unlock(self.clock_io);
        const provider = providerKind(self.provider_name);
        if (provider == .simple or provider == .none) return error.ServiceNotInstalled;
        try discoverServices(self, alloc);
        if (!self.services.contains(name)) return error.ServiceNotInstalled;
    }

    /// Refresh external service changes, emitting one notification per changed service.
    pub fn pollServices(self: *MachineCtx, alloc: std.mem.Allocator) !void {
        if (self.core) |core| core.lock(self.clock_io);
        defer if (self.core) |core| core.unlock(self.clock_io);
        self.lockServices();
        defer self.service_mutex.unlock(self.clock_io);
        try discoverServices(self, alloc);
        try refreshServiceStates(self, alloc, true);
    }

    /// Enable only in the daemon; tests poll synchronously with an injected runner.
    pub fn startServicePolling(self: *MachineCtx) void {
        self.service_poll_enabled.store(true, .release);
    }

    fn lockServices(self: *MachineCtx) void {
        // Never wait for the provider mutex while preventing its owner from retaking Core.
        if (self.core) |core| core.unlock(self.clock_io);
        self.service_mutex.lockUncancelable(self.clock_io);
        if (self.core) |core| core.lock(self.clock_io);
    }

    fn runServiceCmd(self: *MachineCtx, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: f64) !RunCmdResult {
        var expanded: ?[][]const u8 = null;
        defer if (expanded) |args| alloc.free(args);
        if (self.supervisord_config_path) |path| {
            if (path.len != 0 and argv.len != 0 and std.mem.eql(u8, argv[0], "supervisorctl")) {
                const prefix = [_][]const u8{ argv[0], "-c", path };
                expanded = try std.mem.concat(alloc, []const u8, &.{ &prefix, argv[1..] });
            }
        }
        if (self.core) |core| core.unlock(self.clock_io);
        defer if (self.core) |core| core.lock(self.clock_io);
        return self.runCmd(alloc, expanded orelse argv, timeout_s);
    }

    /// The live io when host processes may be spawned directly; null when a
    /// mock command runner is installed or io is absent.
    fn hostIo(self: *const MachineCtx) ?std.Io {
        return if (self.run_cmd_fn == null) self.io else null;
    }

    /// Run a command via the mock (when set) or std.process.run. A real process
    /// is killed after `timeout_s` seconds (error.Timeout) and fails with
    /// error.StreamTooLong once stdout or stderr exceeds `cmd_output_limit`.
    fn runCmd(self: *MachineCtx, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: f64) !RunCmdResult {
        if (self.run_cmd_fn) |f| {
            return f(self.run_cmd_ctx.?, alloc, argv);
        }
        if (self.io) |io| {
            const timeout: std.Io.Clock.Duration = .{
                // Leave timestamp headroom even for enormous finite config values.
                .raw = .fromNanoseconds(std.math.lossyCast(i64, timeout_s * std.time.ns_per_s)),
                .clock = .awake,
            };
            const result = try process.run(alloc, io, .{
                .argv = argv,
                .stdout_limit = .limited(cmd_output_limit),
                .stderr_limit = .limited(cmd_output_limit),
                .timeout = .{ .deadline = .fromNow(io, timeout) },
            });
            const succeeded = switch (result.term) {
                // supervisorctl status exits 3 when any requested program is stopped.
                .exited => |code| code == 0 or (code == 3 and argv.len >= 2 and std.mem.eql(u8, argv[0], "supervisorctl") and
                    (std.mem.eql(u8, argv[1], "status") or (argv.len >= 4 and std.mem.eql(u8, argv[1], "-c") and std.mem.eql(u8, argv[3], "status")))),
                else => false,
            };
            if (!succeeded) {
                alloc.free(result.stdout);
                alloc.free(result.stderr);
                return error.CommandFailed;
            }
            return .{ .stdout = result.stdout, .stderr = result.stderr };
        }
        return .{ .stdout = &.{}, .stderr = &.{} };
    }

    /// Only the daemon calls this; App.httpServer never starts network downloads.
    pub fn startUsbIdsUpdate(self: *MachineCtx, force: bool) !void {
        if (self.usb_ids) |*ids| try ids.start(force);
    }

    pub fn deinit(self: *MachineCtx) void {
        if (self.usb_ids) |*ids| ids.deinit();
        self.usb_ids = null;
        self.proc_stat_stop.set(self.clock_io);
        if (self.proc_stat_thread) |th| {
            th.join();
            self.proc_stat_thread = null;
        }
        self.io = null;
        self.conns = null;
        self.bus = null;
        if (self.system_info_arena) |*ar| ar.deinit();
        if (self.host_stats) |*stats| stats.arena.deinit();
        self.cpu_prev.deinit(self.gpa);
        if (self.cpu_temp_path) |path| self.gpa.free(path);
        if (self.sudo_password) |p| self.gpa.free(p);
        if (self.provider_owned) self.gpa.free(self.provider_name);
        if (self.script_path_owned) self.gpa.free(self.script_path);
        if (self.supervisord_config_path) |path| self.gpa.free(path);
        if (self.allowed_services) |services| {
            for (services) |name| self.gpa.free(name);
            self.gpa.free(services);
        }
        self.sudo_password = null;
        for (self.service_action_replays.items) |r| {
            self.gpa.free(r.key);
            self.gpa.free(r.service);
        }
        self.service_action_replays.deinit(self.gpa);
        for (self.services.keys()) |key| self.gpa.free(key);
        self.services.deinit(self.gpa);
    }
};

// --- Proc stat timer — periodic notify_proc_stat_update emission ---

/// Samples process statistics every second, emits `notify_proc_stat_update` and
/// polls services every other tick. The first pass is immediate.
fn procStatTimerThread(self: *MachineCtx) void {
    const io = self.io orelse return;
    var sequence: usize = 0;
    while (true) {
        emitProcStatUpdate(self, io) catch |err| std.log.warn("proc_stat update failed: {s}", .{@errorName(err)});
        if (self.service_poll_enabled.load(.acquire) and sequence % service_poll_ticks == 0) pollServicesForClients(self, io);
        sequence +%= 1;
        if (sleep.untilStopped(io, .fromSeconds(1), &self.proc_stat_stop)) return;
    }
}

/// Poll while a client can receive the changes. Otherwise spawn nothing and drop
/// the cached system_info, so the next GET queries the provider itself.
fn pollServicesForClients(self: *MachineCtx, io: std.Io) void {
    const bus = self.bus orelse return;
    if (bus.conns.count(io) == 0) {
        bus.core.lock(io);
        defer bus.core.unlock(io);
        return invalidateSystemInfo(self);
    }
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    self.pollServices(arena.allocator()) catch |err| std.log.warn("service poll failed: {}", .{err});
}

/// Record this process's sample, then emit `notify_proc_stat_update` with it and
/// the host readings. Without a client the host files are not read.
fn emitProcStatUpdate(self: *MachineCtx, io: std.Io) !void {
    const bus = self.bus orelse return;
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const memory = if (readFile(io, alloc, "/proc/self/statm")) |txt| parseProcMem(txt) else 0;
    const sample: MachineCtx.MoonrakerSample = .{ .time = clock.wallSeconds(io), .cpu_usage = procCpuUsage(self, io), .memory = memory };
    pushMoonrakerSample(self, io, sample);
    const clients = bus.conns.count(io);
    if (clients == 0) return;

    {
        // Read the files before taking Core; the reading stays fresh for the emit below.
        self.stats_mutex.lockUncancelable(io);
        defer self.stats_mutex.unlock(io);
        _ = try refreshHostStats(self, io, alloc);
    }
    bus.core.lock(io);
    defer bus.core.unlock(io);
    self.stats_mutex.lockUncancelable(io);
    defer self.stats_mutex.unlock(io);
    const stats = try refreshHostStats(self, io, alloc);
    var event: std.json.ObjectMap = .empty;
    // The queue is only in the GET reply; the notification carries the newest sample.
    try event.put(alloc, "moonraker_stats", try sampleJson(alloc, sample));
    inline for (host_stat_keys) |key| try event.put(alloc, key, @field(stats, key));
    try event.put(alloc, "websocket_connections", .{ .integer = std.math.lossyCast(i64, clients) });
    var params: std.json.Array = .init(alloc);
    try params.append(.{ .object = event });
    try bus.emitLocked(io, notify.names.proc_stat_update, .{ .array = params });
}

/// Host readings from one pass over /proc and /sys. `arena` owns the values.
const HostStats = struct {
    arena: std.heap.ArenaAllocator,
    time: f64,
    cpu_temp: std.json.Value = .null,
    network: std.json.Value = .{ .object = .empty },
    system_cpu_usage: std.json.Value = .{ .object = .empty },
    system_memory: std.json.Value = .{ .object = .empty },
};
/// `HostStats` fields under their proc_stats response names.
const host_stat_keys = .{ "cpu_temp", "network", "system_cpu_usage", "system_memory" };
/// Shorter than the timer period, so every tick reads and a GET in between
/// reuses that reading instead of shortening the next delta.
const host_stats_max_age_s = 0.9;

/// The current host readings, taken again when older than `host_stats_max_age_s`.
/// Caller holds `stats_mutex` for as long as it uses the result. File text goes
/// to `scratch`.
fn refreshHostStats(self: *MachineCtx, io: std.Io, scratch: std.mem.Allocator) !*const HostStats {
    const now = clock.monotonicSeconds(io);
    if (self.host_stats) |*stats| if (now - stats.time < host_stats_max_age_s) return stats;
    var next: HostStats = .{ .arena = .init(self.gpa), .time = now };
    errdefer next.arena.deinit();
    const alloc = next.arena.allocator();
    if (self.cpu_temp_path == null) self.cpu_temp_path = try cpuTempPath(self.gpa, io, "/sys/class/hwmon");
    if (readFile(io, scratch, self.cpu_temp_path.?)) |txt| {
        if (parseCpuTemp(txt)) |t| next.cpu_temp = .{ .float = t };
    }
    if (readFile(io, scratch, NET_DEV_PATH)) |txt| {
        next.network = try parseNetDev(alloc, txt);
        applyBandwidth(&self.net_prev, next.network, now);
    }
    if (readFile(io, scratch, CPU_STAT_PATH)) |txt| next.system_cpu_usage = try parseCpuStat(alloc, txt, self.gpa, &self.cpu_prev);
    if (readFile(io, scratch, MEMINFO_PATH)) |txt| next.system_memory = try parseSystemMemory(alloc, txt);
    if (self.host_stats) |*stats| stats.arena.deinit();
    self.host_stats = next;
    return &self.host_stats.?;
}

/// The CPU temperature file: the hwmon node of a known CPU driver (proc_stats.py
/// HWMON_PLATFORMS), else the first thermal zone. Caller frees with `alloc`.
fn cpuTempPath(alloc: std.mem.Allocator, io: std.Io, hwmon_root: []const u8) ![]const u8 {
    scan: {
        var dir = Dir.cwd().openDir(io, hwmon_root, .{ .iterate = true }) catch break :scan;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            var path_buf: [Dir.max_path_bytes]u8 = undefined;
            var name_buf: [32]u8 = undefined;
            const name_path = std.mem.print(&path_buf, "{s}/{s}/name", .{ hwmon_root, entry.name }) catch continue;
            const name = std.mem.trim(u8, Dir.cwd().readFile(io, name_path, &name_buf) catch continue, " \t\r\n");
            for ([_][]const u8{ "coretemp", "k10temp", "cpu_thermal" }) |driver| {
                if (std.mem.eql(u8, name, driver)) return alloc.print("{s}/{s}/temp1_input", .{ hwmon_root, entry.name });
            }
        }
    }
    return alloc.dupe(u8, TEMPERATURE_PATH);
}

/// Parse RSS (resident set size in kB) from /proc/self/statm field 1.
/// Page count is in pages, not kB: multiply by the page size from the
/// platform (4 KiB on the target ARM, 16 KiB on some modern kernels) and
/// convert bytes -> kB. Saturate instead of overflowing on a forged huge
/// page count; a negative count is malformed and reads 0.
fn parseProcMem(text: []const u8) i64 {
    var fields = std.mem.tokenizeAny(u8, text, " \t\r\n");
    _ = fields.next(); // size
    const rss_str = fields.next() orelse return 0;
    const pages = std.fmt.parseInt(i64, rss_str, 10) catch return 0;
    if (pages <= 0) return 0;
    const page_bytes: i64 = @intCast(std.heap.pageSize());
    const kib_per_page: i64 = @divTrunc(page_bytes, 1024);
    return std.math.mul(i64, pages, kib_per_page) catch std.math.maxInt(i64);
}

/// Process CPU usage since last call for this context. Returns 0 on first
/// call, then the percentage of one CPU core consumed between successive calls.
fn procCpuUsage(self: *MachineCtx, io: std.Io) f64 {
    const proc_now = clock.processCpuSeconds(io);
    const wall_now = clock.monotonicSeconds(io);
    const usage: f64 = if (self.proc_cpu_wall > 0 and wall_now > self.proc_cpu_wall) blk: {
        const wall_diff = wall_now - self.proc_cpu_wall;
        const proc_diff = proc_now - self.proc_cpu_time;
        break :blk if (wall_diff > 0) rounding.roundHalfEven(100.0 * (proc_diff / wall_diff), 2) else 0.0;
    } else 0.0;

    self.proc_cpu_wall = wall_now;
    self.proc_cpu_time = proc_now;
    return usage;
}

/// Push a sample into the rolling moonraker_stats ring buffer. Thread-safe.
fn pushMoonrakerSample(self: *MachineCtx, io: std.Io, sample: MachineCtx.MoonrakerSample) void {
    self.stats_mutex.lockUncancelable(io);
    defer self.stats_mutex.unlock(io);

    self.moonraker_stats[self.moonraker_stats_head] = sample;
    self.moonraker_stats_head = (self.moonraker_stats_head + 1) % MachineCtx.moonraker_stats_len;
    if (self.moonraker_stats_count < MachineCtx.moonraker_stats_len) {
        self.moonraker_stats_count += 1;
    }
}

/// One moonraker_stats entry.
fn sampleJson(alloc: std.mem.Allocator, sample: MachineCtx.MoonrakerSample) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "time", .{ .float = sample.time });
    try obj.put(alloc, "cpu_usage", .{ .float = sample.cpu_usage });
    try obj.put(alloc, "memory", .{ .integer = sample.memory });
    try obj.put(alloc, "mem_units", .{ .string = "kB" });
    return .{ .object = obj };
}

/// The ring as a JSON array, oldest first. Before the first sample it holds one
/// zeroed entry. Caller holds `stats_mutex` when the timer runs.
fn buildMoonrakerStats(self: *const MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var arr: std.json.Array = .init(alloc);
    if (self.moonraker_stats_count == 0) try arr.append(try sampleJson(alloc, .{}));
    const len = MachineCtx.moonraker_stats_len;
    const start = self.moonraker_stats_head + len - self.moonraker_stats_count;
    for (0..self.moonraker_stats_count) |i| try arr.append(try sampleJson(alloc, self.moonraker_stats[(start + i) % len]));
    return .{ .array = arr };
}

// --- File reading helper ---

const max_file_bytes = 4 * 1024 * 1024;

/// Read bounded file contents into an owned slice, including size-zero proc/sys files.
/// Returns null on I/O or allocation failure.
fn readFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const f = Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [4096]u8 = undefined;
    var fr = f.readerStreaming(io, &rbuf);
    return fr.interface.allocRemaining(alloc, .limited(max_file_bytes)) catch null;
}

/// `readFile` through the host-root seam: when the simulator has set
/// `ctx.host_root`, fixed host paths (`/proc/...`, `/sys/...`,
/// `/etc/os-release`, `/etc/passwd`) resolve under that root so the
/// canned tree replaces the live host. Null root keeps live-host
/// behaviour byte-identical.
fn readHostFile(ctx: *MachineCtx, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const io = ctx.io orelse return null;
    if (ctx.host_root) |root| {
        const joined = std.Io.Dir.path.join(alloc, &.{ root, path }) catch return null;
        defer alloc.free(joined);
        return readFile(io, alloc, joined);
    }
    return readFile(io, alloc, path);
}

/// Existence probe through the host-root seam (see `readHostFile`).
fn hostFileExists(ctx: *MachineCtx, path: []const u8) bool {
    const io = ctx.io orelse return false;
    if (ctx.host_root) |root| {
        var buf: [512]u8 = undefined;
        const joined = std.mem.print(&buf, "{s}{s}", .{ root, path }) catch return false;
        const f = Dir.cwd().openFile(io, joined, .{}) catch return false;
        f.close(io);
        return true;
    }
    const f = Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

// ===========================================================================
// CPU info parser (/proc/cpuinfo) + memory (/proc/meminfo)
// ===========================================================================

/// Parsed pieces of /proc/cpuinfo we expose. All optional / defaulted.
pub const CpuParse = struct {
    cpu_desc: []const u8 = "",
    serial_number: []const u8 = "",
    hardware_desc: []const u8 = "",
    model: []const u8 = "",
};

/// Pure parser for /proc/cpuinfo text: only fills fields it finds,
/// otherwise leaves the "" default. Returned slices borrow `text`.
pub fn parseCpuinfo(text: []const u8) CpuParse {
    var out: CpuParse = .{};
    // cpu_desc: first "model name : <desc>" line.
    out.cpu_desc = matchKeyColon(text, "model name") orelse "";
    // ARM SBC fields, present only on the last cpuinfo block in practice but a
    // line scan is sufficient and robust.
    out.hardware_desc = matchKeyColon(text, "Hardware") orelse "";
    out.model = matchKeyColon(text, "Model") orelse "";
    if (matchKeyColon(text, "Serial")) |sn| {
        // Moonraker's `0*(.+)` leaves a single 0 when the serial is all zeros.
        const stripped = std.mem.trimStart(u8, sn, "0");
        out.serial_number = if (stripped.len == 0) "0" else stripped;
    }
    return out;
}

/// Find a line of the form "<key><whitespace>:<whitespace><value>" and return
/// the trimmed value, or null. Scans line by line so partial files are safe.
fn matchKeyColon(text: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const lhs = std.mem.trim(u8, line[0..colon], " \t\r");
        if (!std.mem.eql(u8, lhs, key)) continue;
        const rhs = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (rhs.len == 0) continue;
        return rhs;
    }
    return null;
}

/// Parse MemTotal from /proc/meminfo. Returns (kib, units) or (0, "") on any
/// failure. Units mirror Moonraker (`parts[2]`, typically "kB").
pub fn parseMemTotal(text: []const u8) struct { total: i64, units: []const u8 } {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "MemTotal:")) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        _ = fields.next(); // "MemTotal:"
        const num = fields.next() orelse return .{ .total = 0, .units = "" };
        const units = fields.next() orelse "";
        const val = std.fmt.parseInt(i64, num, 10) catch return .{ .total = 0, .units = "" };
        return .{ .total = val, .units = units };
    }
    return .{ .total = 0, .units = "" };
}

/// Count online CPUs from /proc/cpuinfo by counting "processor" lines. Falls
/// back to 1 when none are found (always at least one logical CPU).
pub fn parseCpuCount(text: []const u8) i64 {
    var count: i64 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const lhs = std.mem.trim(u8, line[0..colon], " \t\r");
        if (std.mem.eql(u8, lhs, "processor")) count += 1;
    }
    return if (count == 0) 1 else count;
}

/// Build the `cpu_info` object (Moonraker `_get_cpu_info`). Always returns the
/// full key set; fields default to ""/null when /proc is unreadable.
fn buildCpuInfo(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var cpu: CpuParse = .{};
    var cpu_count: i64 = 1;
    var total_memory: ?i64 = null;
    var mem_units: []const u8 = "";

    if (ctx.io) |_| {
        if (readHostFile(ctx, alloc, CPUINFO_PATH)) |txt| {
            cpu = parseCpuinfo(txt);
            cpu_count = parseCpuCount(txt);
        }
        if (readHostFile(ctx, alloc, MEMINFO_PATH)) |txt| {
            const mem = parseMemTotal(txt);
            if (mem.total > 0) {
                total_memory = mem.total;
                mem_units = mem.units;
            }
        }
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "cpu_count", .{ .integer = cpu_count });
    try obj.put(alloc, "bits", .{ .string = if (@bitSizeOf(usize) == 64) "64bit" else "32bit" });
    try obj.put(alloc, "processor", .{ .string = unameField(ctx, .machine, alloc) });
    try obj.put(alloc, "cpu_desc", .{ .string = cpu.cpu_desc });
    try obj.put(alloc, "serial_number", .{ .string = cpu.serial_number });
    try obj.put(alloc, "hardware_desc", .{ .string = cpu.hardware_desc });
    try obj.put(alloc, "model", .{ .string = cpu.model });
    if (total_memory) |tm| {
        try obj.put(alloc, "total_memory", .{ .integer = tm });
    } else {
        try obj.put(alloc, "total_memory", .null);
    }
    try obj.put(alloc, "memory_units", .{ .string = mem_units });
    return .{ .object = obj };
}

// ===========================================================================
// Distribution info (/etc/os-release)
// ===========================================================================

pub const DistroParse = struct {
    name: []const u8 = "",
    id: []const u8 = "",
    version: []const u8 = "",
    version_codename: []const u8 = "",
    like: []const u8 = "",
};

/// Pure parser for os-release syntax (KEY=VALUE, value optionally quoted).
/// Returned slices borrow `text`.
/// `distro.version_parts()`: the first three numeric dot fields of VERSION_ID.
/// `1.4.2-6966333` is major 1, minor 4, build_number 2. A version with no
/// digits yields empty strings. The slices borrow `version`.
pub fn parseVersionParts(version: []const u8) struct { major: []const u8 = "", minor: []const u8 = "", build_number: []const u8 = "" } {
    var out: [3][]const u8 = .{ "", "", "" };
    var n: usize = 0;
    var i: usize = 0;
    while (i < version.len and n < 3) {
        const start = std.mem.findAnyPos(u8, version, i, "0123456789") orelse break;
        i = std.mem.findNonePos(u8, version, start, "0123456789") orelse version.len;
        out[n] = version[start..i];
        n += 1;
        if (i < version.len and version[i] == '.') i += 1;
    }
    return .{ .major = out[0], .minor = out[1], .build_number = out[2] };
}

fn osReleaseValue(line: []const u8) ?struct { key: []const u8, value: []const u8 } {
    const eq = std.mem.findScalar(u8, line, '=') orelse return null;
    var val = line[eq + 1 ..];
    // Strip surrounding quotes.
    if (val.len >= 2 and (val[0] == '"' or val[0] == '\'') and val[val.len - 1] == val[0]) {
        val = val[1 .. val.len - 1];
    }
    return .{ .key = line[0..eq], .value = val };
}

pub fn parseOsRelease(text: []const u8) DistroParse {
    var out: DistroParse = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const kv = osReleaseValue(line) orelse continue;
        if (std.mem.eql(u8, kv.key, "PRETTY_NAME")) {
            out.name = kv.value;
        } else if (std.mem.eql(u8, kv.key, "ID")) {
            out.id = kv.value;
        } else if (std.mem.eql(u8, kv.key, "VERSION_ID")) {
            out.version = kv.value;
        } else if (std.mem.eql(u8, kv.key, "VERSION_CODENAME")) {
            out.version_codename = kv.value;
        } else if (std.mem.eql(u8, kv.key, "ID_LIKE")) {
            out.like = kv.value;
        } else if (std.mem.eql(u8, kv.key, "NAME") and out.name.len == 0) {
            out.name = kv.value;
        }
    }
    return out;
}

/// Build the `sd_info` object from /sys/block/mmcblk0/device/{cid,csd}.
/// Returns an empty object when no SD card is detected (no cid file).
fn buildSdInfo(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    _ = ctx.io orelse return .{ .object = .empty };
    const cid_raw = readHostFile(ctx, alloc, SD_CID_PATH) orelse return .{ .object = .empty };
    return parseSdInfo(alloc, cid_raw, readHostFile(ctx, alloc, SD_CSD_PATH));
}

/// Pure parser for the SD CID and CSD register texts (Moonraker
/// `_get_sdcard_info`). A malformed CID yields `{}`; a missing or malformed CSD
/// keeps capacity "Unknown" and total_bytes 0. Allocates from `alloc` (an arena).
pub fn parseSdInfo(alloc: std.mem.Allocator, cid_raw: []const u8, csd_raw: ?[]const u8) !std.json.Value {
    const empty: std.json.Value = .{ .object = .empty };
    const cid_text = try std.ascii.allocLowerString(alloc, std.mem.trim(u8, cid_raw, &std.ascii.whitespace));
    if (cid_text.len < 30) return empty;

    // Offsets match Moonraker's CID slicing.
    var name_buf: [5]u8 = undefined;
    const name_raw = std.fmt.hexToBytes(&name_buf, cid_text[6..16]) catch return empty;
    // `decode("ascii", errors="ignore")` drops non-ASCII bytes.
    var name_len: usize = 0;
    for (name_raw) |b| {
        if (!std.ascii.isAscii(b)) continue;
        name_buf[name_len] = b;
        name_len += 1;
    }
    const rev_major = std.fmt.parseInt(u8, cid_text[16..17], 16) catch return empty;
    const rev_minor = std.fmt.parseInt(u8, cid_text[17..18], 16) catch return empty;
    const mfg_year = std.fmt.parseInt(u16, cid_text[27..29], 16) catch return empty;
    const mfg_month = std.fmt.parseInt(u8, cid_text[29..30], 16) catch return empty;

    var obj: std.json.ObjectMap = .empty;
    const mid = cid_text[0..2];
    try obj.put(alloc, "manufacturer_id", .{ .string = mid });
    try obj.put(alloc, "manufacturer", .{ .string = sd_manufacturers.get(mid) orelse "Unknown" });
    try obj.put(alloc, "oem_id", .{ .string = cid_text[2..6] });
    try obj.put(alloc, "product_name", .{ .string = try alloc.dupe(u8, name_buf[0..name_len]) });
    try obj.put(alloc, "product_revision", .{ .string = try alloc.print("{d}.{d}", .{ rev_major, rev_minor }) });
    try obj.put(alloc, "serial_number", .{ .string = cid_text[18..26] });
    try obj.put(alloc, "manufacturer_date", .{ .string = try alloc.print("{d}/{d}", .{ mfg_month, mfg_year + 2000 }) });

    var capacity_str: []const u8 = "Unknown";
    var total_bytes: u64 = 0;
    if (csd_raw) |raw| {
        if (parseCsdCapacity(std.mem.trim(u8, raw, &std.ascii.whitespace))) |cap| {
            total_bytes = cap.total_bytes;
            const scaled = @as(f64, @floatFromInt(total_bytes)) / cap.divisor;
            capacity_str = try alloc.print("{d:.1} {s}", .{ scaled, cap.unit });
        }
    }
    try obj.put(alloc, "capacity", .{ .string = capacity_str });
    // At most 2^47 bytes (CSD v3.0), so the cast cannot fail.
    try obj.put(alloc, "total_bytes", .{ .integer = @intCast(total_bytes) });
    return .{ .object = obj };
}

/// SD card capacity decoded from the CSD register, with Moonraker's display unit.
const SdCapacity = struct { total_bytes: u64, divisor: f64, unit: []const u8 };

/// Decode the 128-bit CSD register (32 hex digits) into the card capacity.
/// Returns null for malformed text or an unknown CSD structure version.
fn parseCsdCapacity(csd_text: []const u8) ?SdCapacity {
    if (csd_text.len != 32) return null;
    var csd: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&csd, csd_text) catch return null;
    switch (csd[0] >> 6) {
        0 => {
            // Standard Capacity (CSD v1.0): (C_SIZE + 1) * 2^(C_SIZE_MULT + 2) * 2^READ_BL_LEN.
            const read_bl_len: u6 = @intCast(csd[5] & 0xF);
            const c_size: u64 = (@as(u64, csd[6] & 0x3) << 10) | (@as(u64, csd[7]) << 2) | (csd[8] >> 6);
            const c_size_mult: u6 = @intCast(((csd[9] & 0x3) << 1) | (csd[10] >> 7));
            return .{ .total_bytes = (c_size + 1) << (c_size_mult + 2) << read_bl_len, .divisor = 1024.0 * 1024.0, .unit = "MiB" };
        },
        1 => {
            // High Capacity (CSD v2.0)
            const c_size: u64 = (@as(u64, csd[7] & 0x3F) << 16) | (@as(u64, csd[8]) << 8) | csd[9];
            return .{ .total_bytes = (c_size + 1) * 512 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0, .unit = "GiB" };
        },
        2 => {
            // Ultra Capacity (CSD v3.0)
            const c_size: u64 = (@as(u64, csd[6] & 0xF) << 24) | (@as(u64, csd[7]) << 16) | (@as(u64, csd[8]) << 8) | csd[9];
            return .{ .total_bytes = (c_size + 1) * 512 * 1024, .divisor = 1024.0 * 1024.0 * 1024.0 * 1024.0, .unit = "TiB" };
        },
        else => return null,
    }
}

/// Build the `distribution` object. Matches the key set Moonraker derives from
/// the `distro` library (name, id, version, codename, release_info, like,
/// kernel_version).
fn buildDistribution(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var d: DistroParse = .{};
    if (ctx.io) |_| {
        if (readHostFile(ctx, alloc, OS_RELEASE_PATH)) |txt| {
            d = parseOsRelease(txt);
        }
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "name", .{ .string = d.name });
    try obj.put(alloc, "id", .{ .string = d.id });
    try obj.put(alloc, "version", .{ .string = d.version });
    const parts = parseVersionParts(d.version);
    var version_parts: std.json.ObjectMap = .empty;
    try version_parts.put(alloc, "major", .{ .string = parts.major });
    try version_parts.put(alloc, "minor", .{ .string = parts.minor });
    try version_parts.put(alloc, "build_number", .{ .string = parts.build_number });
    try obj.put(alloc, "version_parts", .{ .object = version_parts });
    try obj.put(alloc, "codename", .{ .string = d.version_codename });
    // release_info: distro.distro_release_info() — empty dict on os-release
    // based distros.
    try obj.put(alloc, "release_info", .{ .object = .empty });
    try obj.put(alloc, "like", .{ .string = d.like });
    try obj.put(alloc, "kernel_version", .{ .string = readKernelVersion(ctx, alloc) });
    return .{ .object = obj };
}

const UnameField = enum { release, machine };

/// `release` is the kernel version. `machine` is `uname -m` (`armv7l` on the
/// printer), which is what Moonraker uses for `processor` when
/// `platform.processor()` is empty. Injected ctx fields win over the live
/// host so a fake `std.Io` run replays byte-for-byte.
fn unameField(ctx: *MachineCtx, which: UnameField, alloc: std.mem.Allocator) []const u8 {
    const injected = switch (which) {
        .release => ctx.uname_release,
        .machine => ctx.uname_machine,
    };
    if (injected) |raw| return alloc.dupe(u8, raw) catch "";
    const uts = std.posix.uname();
    const raw = switch (which) {
        .release => std.mem.sliceTo(&uts.release, 0),
        .machine => std.mem.sliceTo(&uts.machine, 0),
    };
    return alloc.dupe(u8, raw) catch "";
}

/// Kernel release string from uname(2). Empty string on failure.
fn readKernelVersion(ctx: *MachineCtx, alloc: std.mem.Allocator) []const u8 {
    return unameField(ctx, .release, alloc);
}

// ===========================================================================
// Virtualization (/proc/1/cgroup container detection)
// ===========================================================================

pub const VirtParse = struct {
    virt_type: []const u8 = "none",
    virt_identifier: []const u8 = "none",
};

/// Pure container detection from /proc/1/cgroup contents. Matches machine.py's
/// `_check_inside_container` cgroup branch (docker / lxc substrings). systemd's
/// `systemd-detect-virt` (VM detection) is unavailable in phobos so VM types
/// are not reported — faithful to Moonraker's "none" default with no dbus.
pub fn parseVirtualization(cgroup_text: []const u8) VirtParse {
    const types = [_][]const u8{ "docker", "lxc" };
    for (types) |t| {
        if (std.mem.find(u8, cgroup_text, t) != null) {
            return .{ .virt_type = "container", .virt_identifier = t };
        }
    }
    return .{};
}

/// Fallback container detection from /proc/1/sched + /.dockerenv, used when the
/// cgroup text is inconclusive (common under cgroup v2). Matches the second half
/// of machine.py's `_check_inside_container`: if pid 1's comm is not init/systemd
/// we are in a container (lxc); the presence of /.dockerenv refines it to docker.
/// Pure given its inputs.
pub fn parseSchedContainer(sched_first_line: []const u8, has_dockerenv: bool) VirtParse {
    const trimmed = std.mem.trim(u8, sched_first_line, " \t\r\n");
    const sp = std.mem.findScalar(u8, trimmed, ' ') orelse trimmed.len;
    const comm = trimmed[0..sp];
    if (comm.len == 0) return .{};
    const is_init = std.mem.eql(u8, comm, "systemd") or std.mem.eql(u8, comm, "init");
    if (!is_init) {
        return .{ .virt_type = "container", .virt_identifier = if (has_dockerenv) "docker" else "lxc" };
    }
    return .{};
}

// ===========================================================================
// Network / canbus enumeration (parses `ip -json -det address`)
// ===========================================================================

const NetInfo = struct { network: std.json.Value, canbus: std.json.Value };

fn jsonStr(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn jsonInt(o: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| jv.floatToInt(f),
        else => null,
    };
}

/// Parse `ip -json -det address` output into Moonraker's network/canbus maps.
/// network[ifname] = {mac_address, ip_addresses:[{family,address,is_link_local}]}
/// for UP ethernet links; canbus[ifname] = {tx_queue_len, bitrate, driver} for
/// CAN links. Mirrors machine.py `_parse_network_interfaces`. Pure given `text`;
/// returns empty maps on any parse failure. Strings borrow `alloc`.
fn parseIpAddrJson(alloc: std.mem.Allocator, text: []const u8) NetInfo {
    var net: std.json.ObjectMap = .empty;
    var can: std.json.ObjectMap = .empty;
    const empty: NetInfo = .{ .network = .{ .object = net }, .canbus = .{ .object = can } };

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return empty;
    if (parsed.value != .array) return empty;

    for (parsed.value.array.items) |ifc| {
        if (ifc != .object) continue;
        const o = ifc.object;
        const name = jsonStr(o, "ifname") orelse continue;
        const link_type = jsonStr(o, "link_type") orelse "";

        // Moonraker gates ALL interfaces on operstate == "UP" (machine.py:677),
        // including canbus.
        const operstate = jsonStr(o, "operstate") orelse "";
        if (!std.mem.eql(u8, operstate, "UP")) continue;

        if (std.mem.eql(u8, link_type, "can")) {
            var c: std.json.ObjectMap = .empty;
            // Real `ip -json` uses `txqlen`, not `txqueuelen` (machine.py:683).
            c.put(alloc, "tx_queue_len", .{ .integer = jsonInt(o, "txqlen") orelse 0 }) catch continue;
            // Moonraker reads bitrate from linkinfo.info_data.bittiming.bitrate
            // (default -1) and driver from linkinfo.info_data.bittiming_const.name
            // (default "unknown") — machine.py:684-689.
            var bitrate: i64 = -1;
            var driver: []const u8 = "unknown";
            if (o.get("linkinfo")) |li| {
                if (li == .object) {
                    if (li.object.get("info_data")) |idv| {
                        if (idv == .object) {
                            if (idv.object.get("bittiming")) |bt| {
                                if (bt == .object) bitrate = jsonInt(bt.object, "bitrate") orelse -1;
                            }
                            if (idv.object.get("bittiming_const")) |bc| {
                                if (bc == .object) driver = jsonStr(bc.object, "name") orelse "unknown";
                            }
                        }
                    }
                }
            }
            c.put(alloc, "bitrate", .{ .integer = bitrate }) catch continue;
            c.put(alloc, "driver", .{ .string = alloc.dupe(u8, driver) catch "unknown" }) catch continue;
            can.put(alloc, alloc.dupe(u8, name) catch continue, .{ .object = c }) catch continue;
            continue;
        }

        // Only UP ethernet links with a MAC appear in `network` (machine.py:691-693).
        if (!std.mem.eql(u8, link_type, "ether")) continue;
        if (o.get("address") == null) continue;

        var ips: std.json.Array = .init(alloc);
        if (o.get("addr_info")) |ai| {
            if (ai == .array) {
                for (ai.array.items) |a| {
                    if (a != .object) continue;
                    const fam = jsonStr(a.object, "family") orelse continue;
                    const local = jsonStr(a.object, "local") orelse continue;
                    const famname = if (std.mem.eql(u8, fam, "inet")) "ipv4" else if (std.mem.eql(u8, fam, "inet6")) "ipv6" else fam;
                    // Moonraker uses the authoritative `scope` field (machine.py:699).
                    const is_ll = std.mem.eql(u8, jsonStr(a.object, "scope") orelse "", "link");
                    var e: std.json.ObjectMap = .empty;
                    e.put(alloc, "family", .{ .string = famname }) catch continue;
                    e.put(alloc, "address", .{ .string = alloc.dupe(u8, local) catch continue }) catch continue;
                    e.put(alloc, "is_link_local", .{ .bool = is_ll }) catch continue;
                    ips.append(.{ .object = e }) catch continue;
                }
            }
        }
        // Moonraker drops interfaces with no usable addresses (machine.py:704).
        if (ips.items.len == 0) continue;
        var n: std.json.ObjectMap = .empty;
        n.put(alloc, "mac_address", .{ .string = alloc.dupe(u8, jsonStr(o, "address") orelse "") catch "" }) catch continue;
        n.put(alloc, "ip_addresses", .{ .array = ips }) catch continue;
        net.put(alloc, alloc.dupe(u8, name) catch continue, .{ .object = n }) catch continue;
    }
    return .{ .network = .{ .object = net }, .canbus = .{ .object = can } };
}

/// Run `ip -json -det address` and parse it. Returns empty maps when io is
/// absent or `ip` is unavailable/failed. Call without Core.
pub fn buildNetworkInfo(ctx: *MachineCtx, alloc: std.mem.Allocator) NetInfo {
    const empty: NetInfo = .{ .network = .{ .object = .empty }, .canbus = .{ .object = .empty } };
    // Forge-X keeps `ip` in /usr/sbin, which is not on a chroot daemon PATH.
    const tries = [_][]const []const u8{
        &.{ "ip", "-json", "-det", "address" },
        &.{ "/usr/sbin/ip", "-json", "-det", "address" },
        &.{ "/sbin/ip", "-json", "-det", "address" },
    };
    for (tries) |argv| {
        const res = ctx.runCmd(alloc, argv, cmd_timeout_s) catch |err| {
            std.log.warn("network info probe '{s}' failed: {}", .{ argv[0], err });
            continue;
        };
        if (res.stdout.len == 0) continue;
        return parseIpAddrJson(alloc, res.stdout);
    }
    return empty;
}

fn buildVirtualization(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var v: VirtParse = .{};
    if (ctx.io) |_| {
        if (readHostFile(ctx, alloc, CGROUP_PATH)) |txt| {
            v = parseVirtualization(txt);
        }
        // cgroup inconclusive (e.g. cgroup v2): fall back to /proc/1/sched + /.dockerenv.
        if (std.mem.eql(u8, v.virt_type, "none")) {
            if (readHostFile(ctx, alloc, "/proc/1/sched")) |sched| {
                const nl = std.mem.findScalar(u8, sched, '\n') orelse sched.len;
                const has_dockerenv = hostFileExists(ctx, "/.dockerenv");
                v = parseSchedContainer(sched[0..nl], has_dockerenv);
            }
        }
    }
    // Moonraker's simple/none provider replaces a bare-metal "none" with
    // unknown/unknown (BaseProvider.check_virt_status). A detected container
    // is kept. The live Forge-X printer reports unknown/unknown.
    const kind = providerKind(ctx.provider_name);
    if ((kind == .simple or kind == .none) and std.mem.eql(u8, v.virt_type, "none")) {
        v.virt_type = "unknown";
        v.virt_identifier = "unknown";
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "virt_type", .{ .string = v.virt_type });
    try obj.put(alloc, "virt_identifier", .{ .string = v.virt_identifier });
    return .{ .object = obj };
}

// ===========================================================================
// available_services / service_state builders
// ===========================================================================

/// `available_services`: the services discovery found (Moonraker reports its
/// provider's discovered units). Empty for the `simple` and `none` providers,
/// which discover nothing.
pub fn buildAvailableServices(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var arr: std.json.Array = .init(alloc);
    const kind = providerKind(ctx.provider_name);
    if (kind == .simple or kind == .none) return .{ .array = arr };
    ctx.lockServices();
    defer ctx.service_mutex.unlock(ctx.clock_io);
    try discoverServices(ctx, alloc);
    const names = try sortedServiceNames(ctx, alloc);
    defer alloc.free(names);
    for (names) |name| try arr.append(.{ .string = try alloc.dupe(u8, name) });
    return .{ .array = arr };
}

/// Sorted service names: insertion-ordered map would leak discovery
/// order (DST). Caller holds the service lock.
fn sortedServiceNames(ctx: *MachineCtx, alloc: std.mem.Allocator) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    for (ctx.services.keys()) |name| try names.append(alloc, name);
    sort_strings.sort(names.items);
    return names.toOwnedSlice(alloc);
}

/// `service_state`: { name: { active_state, sub_state } } for every discovered
/// service, refreshed through `systemctl show` for the systemd provider.
pub fn buildServiceState(ctx: *MachineCtx, alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    const kind = providerKind(ctx.provider_name);
    if (kind == .simple or kind == .none) return .{ .object = obj };
    ctx.lockServices();
    defer ctx.service_mutex.unlock(ctx.clock_io);
    try discoverServices(ctx, alloc);
    try refreshServiceStates(ctx, alloc, false);
    const names = try sortedServiceNames(ctx, alloc);
    defer alloc.free(names);
    for (names) |name| {
        const e = ctx.services.getPtr(name).?;
        var entry: std.json.ObjectMap = .empty;
        try entry.put(alloc, "active_state", .{ .string = e.active_state });
        try entry.put(alloc, "sub_state", .{ .string = e.sub_state });
        try obj.put(alloc, try alloc.dupe(u8, name), .{ .object = entry });
    }
    return .{ .object = obj };
}

/// Find the allowed services the provider manages, once (Moonraker
/// `_detect_active_services`): `.service` unit names from `systemctl
/// list-units`, or program names from `supervisorctl status`. A discovered
/// service starts as unknown/unknown. A failed command discovers nothing.
fn discoverServices(ctx: *MachineCtx, alloc: std.mem.Allocator) !void {
    if (ctx.services_discovered or (ctx.io == null and ctx.run_cmd_fn == null)) return;
    const kind = providerKind(ctx.provider_name);
    const argv: []const []const u8 = switch (kind) {
        .systemd => &.{ "systemctl", "list-units", "--all", "--type=service", "--plain", "--no-legend" },
        .supervisord => &.{ "supervisorctl", "status" },
        .simple, .none => return,
    };
    const result = ctx.runServiceCmd(alloc, argv, cmd_timeout_s) catch |err| {
        std.log.warn("service discovery via '{s}' failed; no services discovered: {s}", .{ argv[0], @errorName(err) });
        return;
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
        const unit = tokens.next() orelse continue;
        const name = if (kind == .systemd) std.mem.cutSuffix(u8, unit, ".service") orelse continue else unit;
        if (!ctx.serviceAllowed(name) or ctx.services.contains(name)) continue;
        if (ctx.services.count() >= max_registered_services) break;
        const key = try ctx.gpa.dupe(u8, name);
        errdefer ctx.gpa.free(key);
        try ctx.services.put(ctx.gpa, key, .active("unknown", "unknown"));
    }
    ctx.services_discovered = true;
}

/// Update every discovered service from `systemctl show -p
/// ActiveState,SubState --value <services...>` (systemd provider only). A
/// failed query keeps the stored state.
fn refreshServiceStates(ctx: *MachineCtx, alloc: std.mem.Allocator, emit_changes: bool) !void {
    const provider = providerKind(ctx.provider_name);
    if (provider == .simple or provider == .none or ctx.services.count() == 0) return;
    const prefix: []const []const u8 = if (provider == .systemd)
        &.{ "systemctl", "show", "-p", "ActiveState,SubState", "--value" }
    else
        &.{ "supervisorctl", "status" };
    // Sorted names: argv order must match the positional reply blocks
    // below, and hash iteration would assign each block to a different
    // service run-to-run (DST replay leak, same as sortedServiceNames).
    const names = try sortedServiceNames(ctx, alloc);
    defer alloc.free(names);
    const argv = try std.mem.concat(alloc, []const u8, &.{ prefix, names });
    defer alloc.free(argv);
    const result = ctx.runServiceCmd(alloc, argv, cmd_timeout_s) catch |err| {
        std.log.warn("service state refresh via '{s}' failed; keeping stored state: {s}", .{ argv[0], @errorName(err) });
        return;
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    // One "ActiveState\nSubState" block per service, separated by a blank
    // line. Moonraker splits on "\n\n".
    var svc_blocks = std.mem.splitSequence(u8, std.mem.trim(u8, result.stdout, "\r\n"), svcSeparator(provider, result.stdout));
    for (names) |name| {
        const entry = ctx.services.getPtr(name).?;
        const block = svc_blocks.next() orelse break;
        const active, const sub = if (provider == .supervisord) supervisorState(block) else state: {
            var lines = std.mem.splitScalar(u8, block, '\n');
            const active_line = lines.next() orelse continue;
            const sub_line = lines.next() orelse continue;
            if (active_line.len == 0) continue;
            break :state .{ MachineCtx.internState(trimCr(active_line)), MachineCtx.internState(trimCr(sub_line)) };
        };
        if (std.mem.eql(u8, entry.active_state, active) and std.mem.eql(u8, entry.sub_state, sub)) continue;
        entry.* = .active(active, sub);
        invalidateSystemInfo(ctx);
        if (emit_changes) try emitServiceState(ctx, alloc, name, entry.*);
    }
}

// ===========================================================================
// system_info handler
// ===========================================================================

/// GET /machine/system_info → { "system_info": { ... } }
///
/// Full Moonraker shape: cpu_info, sd_info, distribution, virtualization,
/// network, canbus, python, available_services, service_state, instance_ids,
/// provider. Real values where readable; empty/default for systemd/dbus-only
/// fields.
///
/// The cached value saves two subprocesses per call. Callers get a copy, because
/// an invalidation may free the cache while their response is written.
pub fn handleSystemInfo(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = ctx.io orelse return buildSystemInfoValue(ctx, alloc); // bare tests
    const now = clock.monotonicSeconds(io);
    if (now - ctx.system_info_time >= system_info_max_age_s) invalidateSystemInfo(ctx);
    if (ctx.system_info_cache == null) {
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        errdefer arena.deinit(); // build failure must not leak the arena
        const built = try buildSystemInfoValue(ctx, arena.allocator());
        if (ctx.system_info_cache == null) {
            ctx.system_info_arena = arena;
            ctx.system_info_cache = built;
            ctx.system_info_time = now;
        } else arena.deinit();
    }
    return jv.deepCopy(alloc, ctx.system_info_cache.?);
}

/// Moonraker's NETWORK_UPDATE_SEQUENCE: addresses in system_info are at most this old.
const system_info_max_age_s = 10;

/// Drop the cached system_info. Caller holds Core.
fn invalidateSystemInfo(ctx: *MachineCtx) void {
    if (ctx.system_info_arena) |*ar| ar.deinit();
    ctx.system_info_arena = null;
    ctx.system_info_cache = null;
}

fn buildSystemInfoValue(ctx: *MachineCtx, alloc: std.mem.Allocator) anyerror!std.json.Value {
    var sys: std.json.ObjectMap = .empty;

    try sys.put(alloc, "cpu_info", try buildCpuInfo(ctx, alloc));
    try sys.put(alloc, "sd_info", try buildSdInfo(ctx, alloc));
    try sys.put(alloc, "distribution", try buildDistribution(ctx, alloc));
    try sys.put(alloc, "virtualization", try buildVirtualization(ctx, alloc));
    // network/canbus from `ip -json -det address` (empty when ip is absent).
    const netinfo = blk: {
        // The probe may block for its whole timeout.
        if (ctx.core) |core| core.unlock(ctx.clock_io);
        defer if (ctx.core) |core| core.lock(ctx.clock_io);
        break :blk buildNetworkInfo(ctx, alloc);
    };
    try sys.put(alloc, "network", netinfo.network);
    try sys.put(alloc, "canbus", netinfo.canbus);
    try sys.put(alloc, "python", try buildPython(alloc));
    try sys.put(alloc, "available_services", try buildAvailableServices(ctx, alloc));
    try sys.put(alloc, "service_state", try buildServiceState(ctx, alloc));
    try sys.put(alloc, "provider", .{ .string = ctx.provider_name });

    // instance_ids: Moonraker's unit names. Defaults match a standard install.
    var ids: std.json.ObjectMap = .empty;
    try ids.put(alloc, "moonraker", .{ .string = ctx.unit_name });
    try ids.put(alloc, "klipper", .{ .string = "klipper" });
    try sys.put(alloc, "instance_ids", .{ .object = ids });

    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "system_info", .{ .object = sys });
    return .{ .object = out };
}

/// The `python` sub-object. phobos is not Python; we report the interpreter
/// shape Moonraker emits (version tuple + string) with phobos' identity so the
/// key set is present and honest.
fn buildPython(alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    var ver: std.json.Array = .init(alloc);
    // Moonraker reports sys.version_info as a 5-tuple. phobos has no Python; we
    // emit a zeroed tuple so the shape (array of ints) is faithful.
    try ver.append(.{ .integer = 0 });
    try ver.append(.{ .integer = 0 });
    try ver.append(.{ .integer = 0 });
    try ver.append(.{ .string = "final" });
    try ver.append(.{ .integer = 0 });
    try obj.put(alloc, "version", .{ .array = ver });
    try obj.put(alloc, "version_string", .{ .string = "phobos (Zig reimplementation, no Python)" });
    return .{ .object = obj };
}

// ===========================================================================
// proc_stats handler
// ===========================================================================

/// Previous totals of one /proc/stat row.
const CpuSample = struct { sum: u64 = 0, idle: u64 = 0 };
/// Rows past the kernel's largest NR_CPUS are ignored.
const max_cpu_rows = 8193;

/// Per-CPU busy percent since the totals in `prev`, which this call replaces.
/// Slot 0 is the aggregate row and slot n + 1 is `cpuN`; `gpa` owns the list.
/// Like Moonraker, a row without a previous sample is not reported.
fn parseCpuStat(alloc: std.mem.Allocator, text: []const u8, gpa: std.mem.Allocator, prev: *std.ArrayList(CpuSample)) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = fields.next() orelse continue;
        const number = std.mem.cutPrefix(u8, name, "cpu") orelse continue;
        const slot = if (number.len == 0) 0 else (std.fmt.parseInt(usize, number, 10) catch continue) +| 1;
        if (slot >= max_cpu_rows) continue;
        var cur: CpuSample = .{};
        var idx: usize = 0;
        while (fields.next()) |tok| : (idx += 1) {
            const v = std.fmt.parseInt(u64, tok, 10) catch break;
            cur.sum +|= v;
            if (idx == 3) cur.idle = v;
        }
        if (cur.sum == 0) continue;
        if (slot >= prev.items.len) try prev.appendNTimes(gpa, .{}, slot + 1 - prev.items.len);
        const last = prev.items[slot];
        prev.items[slot] = cur;
        // The kernel's idle count can step back, so neither difference may wrap.
        const total = cur.sum -| last.sum;
        if (last.sum == 0 or total == 0) continue;
        const used = total -| (cur.idle -| last.idle);
        const percent = 100.0 * (@as(f64, @floatFromInt(used)) / @as(f64, @floatFromInt(total)));
        try obj.put(alloc, try alloc.dupe(u8, name), .{ .float = rounding.roundHalfEven(percent, 2) });
    }
    return .{ .object = obj };
}

/// Parse MemTotal / MemAvailable into the system_memory shape
/// { total, available, used }. Missing keys are omitted.
pub fn parseSystemMemory(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var total: ?i64 = null;
    var avail: ?i64 = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "MemTotal:")) {
            total = parseSecondInt(trimmed);
        } else if (std.mem.startsWith(u8, trimmed, "MemAvailable:")) {
            avail = parseSecondInt(trimmed);
        }
    }
    var obj: std.json.ObjectMap = .empty;
    if (total) |t| try obj.put(alloc, "total", .{ .integer = t });
    if (avail) |a| try obj.put(alloc, "available", .{ .integer = a });
    if (total != null and avail != null) {
        // Available can exceed total only on a malformed/reused counter
        // snapshot; clamp instead of reporting negative used memory.
        try obj.put(alloc, "used", .{ .integer = @max(0, total.? - avail.?) });
    }
    return .{ .object = obj };
}

/// Extract the integer after the first token of a "Key: <int> kB" line.
fn parseSecondInt(line: []const u8) ?i64 {
    var fields = std.mem.tokenizeAny(u8, line, " \t\r");
    _ = fields.next(); // key
    const num = fields.next() orelse return null;
    return std.fmt.parseInt(i64, num, 10) catch null;
}

/// Interfaces with a stored bandwidth baseline.
const max_net_ifaces = 16;

/// One interface's byte total at `time`. An unused slot has time 0.
const NetSample = struct {
    name: [16]u8 = undefined,
    name_len: u8 = 0,
    total: u64 = 0,
    time: f64 = 0,
};

/// Bytes/sec between two cumulative totals over `dt` seconds. Returns 0 for a
/// non-positive interval or a counter reset/rollover (cur < prev).
fn computeBandwidth(prev_total: u64, cur_total: u64, dt: f64) f64 {
    if (!std.math.isFinite(dt) or dt <= 0) return 0;
    return rounding.roundHalfEven(@as(f64, @floatFromInt(cur_total -| prev_total)) / dt, 2);
}

/// Fill each interface's `bandwidth` with the rx+tx bytes per second since its
/// sample in `prev`, and replace that sample. An interface without one keeps 0
/// and takes the slot that was updated longest ago.
fn applyBandwidth(prev: *[max_net_ifaces]NetSample, network: std.json.Value, now: f64) void {
    for (network.object.keys(), network.object.values()) |name, *dev| {
        const rx: u64 = @intCast(@max(0, dev.object.get("rx_bytes").?.integer));
        const tx: u64 = @intCast(@max(0, dev.object.get("tx_bytes").?.integer));
        const total = rx +| tx;
        var slot = &prev[0];
        const known = for (prev) |*sample| {
            if (std.mem.eql(u8, sample.name[0..sample.name_len], name)) {
                slot = sample;
                break true;
            }
            if (sample.time < slot.time) slot = sample;
        } else false;
        if (known) {
            dev.object.getPtr("bandwidth").?.* = .{ .float = computeBandwidth(slot.total, total, now - slot.time) };
        } else {
            if (name.len > slot.name.len) continue;
            @memcpy(slot.name[0..name.len], name);
            slot.name_len = @intCast(name.len);
        }
        slot.total = total;
        slot.time = now;
    }
}

/// Parse /proc/net/dev into the network shape:
///   { "<dev>": { rx_bytes, tx_bytes, rx_packets, tx_packets,
///                rx_errs, tx_errs, rx_drop, tx_drop, bandwidth } }
/// `bandwidth` is 0 until `applyBandwidth`. Strings are owned by `alloc`.
pub fn parseNetDev(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t\r");
        if (name.len == 0) continue;
        // Skip header rows ("Inter-|", "face |") which contain no colon+digits.
        var fields = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t\r");
        var vals: [16]i64 = undefined;
        var n: usize = 0;
        while (fields.next()) |tok| {
            if (n >= vals.len) break;
            vals[n] = std.fmt.parseInt(i64, tok, 10) catch {
                n = 0;
                break;
            };
            n += 1;
        }
        if (n < 16) continue;
        var dev: std.json.ObjectMap = .empty;
        try dev.put(alloc, "rx_bytes", .{ .integer = vals[0] });
        try dev.put(alloc, "tx_bytes", .{ .integer = vals[8] });
        try dev.put(alloc, "rx_packets", .{ .integer = vals[1] });
        try dev.put(alloc, "tx_packets", .{ .integer = vals[9] });
        try dev.put(alloc, "rx_errs", .{ .integer = vals[2] });
        try dev.put(alloc, "tx_errs", .{ .integer = vals[10] });
        try dev.put(alloc, "rx_drop", .{ .integer = vals[3] });
        try dev.put(alloc, "tx_drop", .{ .integer = vals[11] });
        try dev.put(alloc, "bandwidth", .{ .float = 0.0 });
        try obj.put(alloc, try alloc.dupe(u8, name), .{ .object = dev });
    }
    return .{ .object = obj };
}

/// Parse a thermal zone temp file (millidegrees C → float degrees). Returns
/// null on malformed input.
pub fn parseCpuTemp(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const milli = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    return @as(f64, @floatFromInt(milli)) / 1000.0;
}

/// GET /machine/proc_stats → Moonraker's proc_stats shape:
///   { moonraker_stats, throttled_state, cpu_temp, network,
///     system_cpu_usage, system_uptime, system_memory,
///     websocket_connections }
///
/// moonraker_stats holds up to 30 one-second samples. Without io every reading
/// is empty and moonraker_stats is one zeroed sample.
pub fn handleProcStats(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    var out: std.json.ObjectMap = .empty;
    {
        if (ctx.io) |io| ctx.stats_mutex.lockUncancelable(io);
        defer if (ctx.io) |io| ctx.stats_mutex.unlock(io);
        const stats: ?*const HostStats = if (ctx.io) |io| try refreshHostStats(ctx, io, alloc) else null;
        try out.put(alloc, "moonraker_stats", try buildMoonrakerStats(ctx, alloc));
        inline for (host_stat_keys) |key| {
            const empty: std.json.Value = if (comptime std.mem.eql(u8, key, "cpu_temp")) .null else .{ .object = .empty };
            try out.put(alloc, key, if (stats) |s| try jv.deepCopy(alloc, @field(s, key)) else empty);
        }
    }
    try out.put(alloc, "throttled_state", .null);
    try out.put(alloc, "system_uptime", .{ .float = clock.bootSeconds(ctx.clock_io) });
    const ws_count: i64 = if (ctx.conns) |c| blk: {
        const cio = ctx.io orelse break :blk 0;
        break :blk @intCast(c.count(cio));
    } else 0;
    try out.put(alloc, "websocket_connections", .{ .integer = ws_count });
    return .{ .object = out };
}

// ===========================================================================
// reboot / shutdown
// ===========================================================================

/// POST /machine/reboot → "ok".
///
/// AGENT: NEVER implement this. It stays a no-op that returns "ok".
/// Do not call systemctl reboot, systemctl poweroff, shutdown, reboot,
/// poweroff, or a guest/host halt. Do not add a flag or a provider that
/// runs those commands. Doing so reboots the machine that runs the tests.
/// `sudo systemctl reboot` already rebooted the developer host once.
/// The "ok" string is Moonraker's response shape and nothing else.
pub fn handleReboot(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return .{ .string = "ok" };
}

/// POST /machine/shutdown → "ok".
///
/// AGENT: NEVER implement this. Same rule as `handleReboot`. It returns
/// "ok" and must not power off, shut down, or halt the host or the guest.
/// Do not wire systemctl, shutdown, poweroff, or reboot behind a flag.
pub fn handleShutdown(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return .{ .string = "ok" };
}

// ===========================================================================
// services.{restart,stop,start}
// ===========================================================================

/// Moonraker `is_service_allowed`: a default allowed service, or a name that
/// `re.match`es `moonraker[_-]?\d*` or `klipper[_-]?\d*`. `re.match` anchors
/// only the start, so any name beginning with `moonraker` or `klipper` passes.
const allowed_services_set = std.StaticStringMap(void).initComptime(blk: {
    var kvs: [default_allowed_services.len]struct { []const u8 } = undefined;
    for (default_allowed_services, 0..) |s, i| kvs[i] = .{s};
    break :blk kvs;
});
const max_service_list_bytes = 64 * 1024;
const max_allowed_services = 256;
const max_service_name_bytes = 255;

pub fn isServiceAllowed(name: []const u8) bool {
    return validServiceName(name) and (allowed_services_set.has(name) or
        std.mem.startsWith(u8, name, "moonraker") or
        std.mem.startsWith(u8, name, "klipper"));
}

fn validServiceName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_service_name_bytes or name[0] == '.' or name[0] == '-') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_-.@", c) == null) return false;
    return true;
}

test "service allowlist loads custom names and preserves them on invalid replacement" {
    var ctx: MachineCtx = .{ .gpa = std.testing.allocator, .clock_io = std.testing.io };
    defer ctx.deinit();
    try std.testing.expect(!ctx.serviceAllowed("forge-x"));
    try ctx.setAllowedServices("forge-x\nguppyscreen.service\n\r\n");
    try std.testing.expect(ctx.serviceAllowed("forge-x"));
    try std.testing.expect(ctx.serviceAllowed("guppyscreen"));
    try std.testing.expect(ctx.serviceAllowed("moonraker-2"));
    try std.testing.expect(!ctx.serviceAllowed("sshd"));
    for ([_][]const u8{ "../forge-x", "forge-x;reboot", "-forge-x", "forge-x/sh", "forge-x\x00x" }) |bad| {
        try std.testing.expectError(error.InvalidServiceName, ctx.setAllowedServices(bad));
        try std.testing.expect(ctx.serviceAllowed("forge-x"));
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "moonraker.asvc", .data = "fixture.service\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try ctx.loadAllowedServices(std.testing.io, buf[0..try tmp.dir.realPath(std.testing.io, &buf)]);
    try std.testing.expect(ctx.serviceAllowed("fixture"));
    try std.testing.expect(!ctx.serviceAllowed("forge-x"));
}

test "Forge-X service verification is private, allowlisted and uses the simple runner" {
    const VerifyRunner = struct {
        calls: usize = 0,
        fail: bool = false,
        fn run(raw: *anyopaque, _: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqual(@as(usize, 2), argv.len);
            try testing.expectEqualStrings("/fixture/forge-x", argv[0]);
            try testing.expectEqualStrings("verify", argv[1]);
            self.calls += 1;
            if (self.fail) return error.ServiceCommandFailed;
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var recorder: VerifyRunner = .{};
    var ctx: MachineCtx = .{ .gpa = testing.allocator, .clock_io = testing.io, .provider_name = "simple", .script_path = "/fixture" };
    defer ctx.deinit();
    ctx.setRunCmdFn(VerifyRunner.run, &recorder);
    try ctx.setAllowedServices("forge-x\n");
    try ctx.verifyService(testing.allocator, "forge-x");
    recorder.fail = true;
    try testing.expectError(error.ServiceCommandFailed, ctx.verifyService(testing.allocator, "forge-x"));
    try testing.expectError(error.ServiceNotAllowed, ctx.verifyService(testing.allocator, "../forge-x"));
    ctx.provider_name = "none";
    try testing.expectError(error.ServiceUnavailable, ctx.verifyService(testing.allocator, "forge-x"));
    try testing.expectEqual(@as(usize, 2), recorder.calls);
}

test "service allowlist allocation failures retain the previous policy" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var ctx: MachineCtx = .{ .gpa = alloc, .clock_io = std.testing.io };
            defer ctx.deinit();
            try ctx.setAllowedServices("forge-x\nguppyscreen\n");
            try std.testing.expect(ctx.serviceAllowed("forge-x"));
            try ctx.setAllowedServices("replacement\n");
            try std.testing.expect(!ctx.serviceAllowed("forge-x"));
        }
    }.run, .{});
}

test "fuzz service allowlist rejects unsafe names" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var data: [128]u8 = undefined;
            smith.bytesWithHash(&data, 0);
            var ctx: MachineCtx = .{ .gpa = std.testing.allocator, .clock_io = std.testing.io };
            defer ctx.deinit();
            ctx.setAllowedServices(&data) catch return;
            for (ctx.allowed_services.?) |name| try std.testing.expect(validServiceName(name));
        }
    }.run, .{});
}

/// Optimistic post-action state for a service when the manager can't be queried
/// (the `none` provider, no io, or a failed status query).
fn optimisticState(action: ServiceAction) struct { []const u8, []const u8 } {
    return switch (action) {
        .start, .restart => .{ "active", "running" },
        .stop => .{ "inactive", "dead" },
    };
}

/// Strip trailing CR left by CRLF line splitting; state must still intern.
fn trimCr(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

/// Block separator for `systemctl show --value` multi-service output:
/// blank-line separated records; accept CRLF ("\r\n\r\n") if present.
fn svcSeparator(provider: Provider, stdout: []const u8) []const u8 {
    if (provider != .systemd) return "\n";
    if (std.mem.find(u8, stdout, "\n\n") != null) return "\n\n";
    if (std.mem.find(u8, stdout, "\r\n\r\n") != null) return "\r\n\r\n";
    return "\n\n";
}

/// Parse `supervisorctl status <name>` output → (active_state, sub_state). The
/// state is the second whitespace-separated token (RUNNING/STOPPED/STARTING/…).
fn supervisorState(out: []const u8) struct { []const u8, []const u8 } {
    var it = std.mem.tokenizeAny(u8, out, " \t\r\n");
    _ = it.next(); // program name
    const st = it.next() orelse return .{ "unknown", "unknown" };
    for ([_][]const u8{ "stopped", "starting", "running", "backoff", "stopping", "exited", "fatal", "unknown" }) |sub| {
        if (std.ascii.eqlIgnoreCase(st, sub)) return .{
            if (std.mem.eql(u8, sub, "running")) "active" else if (std.mem.eql(u8, sub, "stopping")) "deactivating" else "inactive",
            sub,
        };
    }
    return .{ "unknown", "unknown" };
}

/// Discard successful output; preserve failures before publishing service state.
fn runDiscardingOutput(ctx: *MachineCtx, alloc: std.mem.Allocator, argv: []const []const u8, timeout_s: f64) !void {
    const result = try ctx.runServiceCmd(alloc, argv, timeout_s);
    alloc.free(result.stdout);
    alloc.free(result.stderr);
}

/// Shared helper for the three service action endpoints. Validates the
/// `service` param against the allow-list, runs the provider's action command,
/// reads the resulting state, stores it and emits
/// `notify_service_state_changed`. The `none` provider, and a ctx without io or
/// a command runner, store the optimistic state without running anything.
/// Reboot, shutdown and poweroff cannot reach a command: `action` is a
/// `ServiceAction` and no allowed name is a host power word.
fn doServiceAction(ctx: *MachineCtx, params: std.json.Value, alloc: std.mem.Allocator, action: ServiceAction) !std.json.Value {
    const name = try webreq.required([]const u8, params, "service");
    // Lost-response retry under the same Idempotency-Key must not re-run:
    // restart is relative, and every action re-emits state changed. The
    // check and the record run under service_mutex inside perform*, so
    // concurrent duplicates cannot both proceed. Keyless calls unguarded.
    const idem = webreq.optional([]const u8, params, jsonrpc.idempotency_key_key) catch null;
    try ctx.serviceActionKeyedLocked(alloc, action, name, idem);
    return .{ .string = "ok" };
}

fn performServiceAction(ctx: *MachineCtx, name: []const u8, alloc: std.mem.Allocator, action: ServiceAction, idem_key: ?[]const u8) !void {
    ctx.lockServices();
    defer ctx.service_mutex.unlock(ctx.clock_io);
    if (idem_key) |k| {
        for (ctx.service_action_replays.items) |r| {
            if (r.action == action and std.mem.eql(u8, r.key, k) and std.mem.eql(u8, r.service, name)) return;
        }
    }
    if (!ctx.serviceAllowed(name)) return error.ServiceNotAllowed;
    // Like Moonraker, the server restarts its own unit but never stops or starts it.
    if (action != .restart and std.mem.eql(u8, name, ctx.unit_name)) return error.ServiceNotAllowed;
    const provider = providerKind(ctx.provider_name);
    if ((provider == .systemd or provider == .supervisord) and (ctx.io != null or ctx.run_cmd_fn != null)) {
        try discoverServices(ctx, alloc);
        if (!ctx.services.contains(name)) return if (allowed_services_set.has(name)) error.ServiceNotInstalled else error.ServiceNotAllowed;
    } else if (!ctx.listedService(name) and !std.mem.eql(u8, name, "moonraker")) {
        return error.ServiceNotAllowed;
    }
    // This action changes service_state, so the cached system_info is now stale —
    // drop it (covers every exit below). Runs under Core, same as handleSystemInfo.
    defer invalidateSystemInfo(ctx);

    const action_str = @tagName(action);
    var new_active: []const u8, var new_sub: []const u8 = optimisticState(action);
    if (ctx.io != null or ctx.run_cmd_fn != null) switch (provider) {
        .none => {},
        .systemd => {
            try runDiscardingOutput(ctx, alloc, &.{ "systemctl", action_str, "--no-block", name }, cmd_timeout_s);
            if (ctx.runServiceCmd(alloc, &.{ "systemctl", "show", "-p", "ActiveState,SubState", "--value", name }, cmd_timeout_s)) |show| {
                defer alloc.free(show.stdout);
                defer alloc.free(show.stderr);
                var lines = std.mem.splitScalar(u8, show.stdout, '\n');
                const active_line = lines.next() orelse "";
                const sub_line = lines.next() orelse "";
                new_active = if (active_line.len > 0) MachineCtx.internState(trimCr(active_line)) else "unknown";
                new_sub = if (sub_line.len > 0) MachineCtx.internState(trimCr(sub_line)) else "unknown";
            } else |_| {}
        },
        .supervisord => {
            try runDiscardingOutput(ctx, alloc, &.{ "supervisorctl", action_str, name }, cmd_timeout_s);
            if (ctx.runServiceCmd(alloc, &.{ "supervisorctl", "status", name }, cmd_timeout_s)) |st| {
                defer alloc.free(st.stdout);
                defer alloc.free(st.stderr);
                new_active, new_sub = supervisorState(st.stdout);
            } else |_| {}
        },
        .simple => {
            // Forge-X SimpleProvider: `<script_path>/<service> <action>`, no
            // shell. An empty script_path spawns nothing.
            if (ctx.script_path.len != 0) {
                const script = try std.Io.Dir.path.join(alloc, &.{ ctx.script_path, name });
                defer alloc.free(script);
                try runDiscardingOutput(ctx, alloc, &.{ script, action_str }, ctx.script_timeout_s);
            }
        },
    };

    const entry: MachineCtx.ServiceEntry = .active(new_active, new_sub);
    if (ctx.services.getPtr(name)) |existing| {
        existing.* = entry;
    } else {
        if (ctx.services.count() >= max_registered_services) return error.ServiceUnavailable;
        const key = try ctx.gpa.dupe(u8, name);
        errdefer ctx.gpa.free(key);
        try ctx.services.put(ctx.gpa, key, entry);
    }

    // Record before notifying: a notify failure must not leave a completed
    // action re-runnable under the same key. Recording is best-effort — a
    // failed dupe logs and proceeds (keyless behaviour), never fails a
    // command that already ran. Runs under service_mutex, so the check at
    // entry and this record bracket the whole command.
    if (idem_key) |k| recordServiceActionReplay(ctx, k, action, name);

    try emitServiceState(ctx, alloc, name, entry);
}

/// Best-effort ledger append (caller holds service_mutex): a failed dupe
/// logs and proceeds as keyless, never fails a command that already ran.
fn recordServiceActionReplay(ctx: *MachineCtx, k: []const u8, action: ServiceAction, name: []const u8) void {
    const key_copy = ctx.gpa.dupe(u8, k) catch |err| {
        std.log.warn("service action replay record dropped (key dupe failed: {s})", .{@errorName(err)});
        return;
    };
    const svc_copy = ctx.gpa.dupe(u8, name) catch |err| {
        std.log.warn("service action replay record dropped (service dupe failed: {s})", .{@errorName(err)});
        ctx.gpa.free(key_copy);
        return;
    };
    ctx.service_action_replays.append(ctx.gpa, .{ .key = key_copy, .action = action, .service = svc_copy }) catch |err| {
        std.log.warn("service action replay record dropped (append failed: {s})", .{@errorName(err)});
        ctx.gpa.free(key_copy);
        ctx.gpa.free(svc_copy);
        return;
    };
    if (ctx.service_action_replays.items.len > max_service_action_replays) {
        const excess = ctx.service_action_replays.items.len - max_service_action_replays;
        for (ctx.service_action_replays.items[0..excess]) |*old| {
            ctx.gpa.free(old.key);
            ctx.gpa.free(old.service);
        }
        std.mem.copyForwards(ServiceActionReplay, ctx.service_action_replays.items[0..max_service_action_replays], ctx.service_action_replays.items[excess..]);
        ctx.service_action_replays.shrinkRetainingCapacity(max_service_action_replays);
    }
}

fn emitServiceState(ctx: *MachineCtx, alloc: std.mem.Allocator, name: []const u8, entry: MachineCtx.ServiceEntry) !void {
    if (ctx.bus) |bus| if (ctx.io) |io| {
        var svc_obj: std.json.ObjectMap = .empty;
        try svc_obj.put(alloc, "active_state", .{ .string = entry.active_state });
        try svc_obj.put(alloc, "sub_state", .{ .string = entry.sub_state });
        var outer: std.json.ObjectMap = .empty;
        try outer.put(alloc, name, .{ .object = svc_obj });
        var args: std.json.Array = .init(alloc);
        try args.append(.{ .object = outer });
        try bus.emitLocked(io, notify.names.service_state_changed, .{ .array = args });
    };
}

pub const ServiceAction = enum {
    start,
    stop,
    restart,

    /// Inverse of `name`; null for any other action word. Co-locating the
    /// parse with the enum keeps the valid action set in one place (power
    /// templates dispatch through `parse`, not a bare `stringToEnum`).
    pub fn parse(s: []const u8) ?ServiceAction {
        return std.meta.stringToEnum(ServiceAction, s);
    }

    pub fn name(self: ServiceAction) []const u8 {
        return @tagName(self);
    }
};

/// POST /machine/services/start → "ok"
pub fn handleServiceStart(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    return doServiceAction(ctx, params, alloc, .start);
}

/// POST /machine/services/stop → "ok"
pub fn handleServiceStop(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    return doServiceAction(ctx, params, alloc, .stop);
}

/// POST /machine/services/restart → "ok"
pub fn handleServiceRestart(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    return doServiceAction(ctx, params, alloc, .restart);
}

// ===========================================================================
// sudo.info / sudo.password
// ===========================================================================

/// GET /machine/sudo/info → { sudo_access, linux_user, sudo_requested,
///                            request_messages }
/// Moonraker (`_handle_sudo_info`): `sudo_access` is null unless
/// `check_access` is true, in which case a fresh `sudo -S -l` runs with
/// the stored password. A non-bool `check_access` is InvalidParams via
/// the shared WebRequest conversion (HTTP query strings convert too).
pub fn handleSudoInfo(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));

    var sudo_access: std.json.Value = .null;
    const check = (try webreq.optional(bool, params, "check_access")) orelse false;
    // Running `sudo -S -l` spends the stored host credential: only the
    // privileged principals may trigger it (mirror of
    // handleSudoPassword). The plain info read stays open to any
    // authenticated user, as in Moonraker. An absent identity is an
    // internal caller (transports inject `_current_user` for this method).
    if (check) {
        if (authorization.currentUser(params)) |cur| {
            if (!authorization.isPrivilegedUser(cur)) return error.Forbidden;
        }
        ctx.sudo_mutex.lockUncancelable(ctx.clock_io);
        defer ctx.sudo_mutex.unlock(ctx.clock_io);
        if (ctx.sudo_password) |pwd| {
            if (ctx.hostIo()) |io| {
                const valid = runPasswordCheck(io, ctx.sudo_check_argv, pwd);
                ctx.sudo_validated = valid;
                if (valid) |v| sudo_access = .{ .bool = v };
            }
        }
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "sudo_access", sudo_access);
    try obj.put(alloc, "linux_user", .{ .string = linuxUser(ctx, alloc) });
    try obj.put(alloc, "sudo_requested", .{ .bool = false });
    try obj.put(alloc, "request_messages", .{ .array = .init(alloc) });
    return .{ .object = obj };
}

/// Best-effort current username, resolved from the effective uid via
/// /etc/passwd (read through the ctx io). Falls back to the numeric uid string.
/// (std.posix.getenv / std.process env access are unavailable on the static
/// musl target, so we resolve through passwd instead.)
fn linuxUser(ctx: *MachineCtx, alloc: std.mem.Allocator) []const u8 {
    const uid = ctx.euid orelse std.os.linux.geteuid();
    if (ctx.io) |_| {
        if (readHostFile(ctx, alloc, "/etc/passwd")) |txt| {
            if (userForUid(txt, uid)) |name| return name;
        }
    }
    return alloc.print("{d}", .{uid}) catch "";
}

/// Resolve a username for `uid` from /etc/passwd text. Pure & robust: scans
/// "name:x:uid:..." lines, returns the name slice (borrowing `text`) or null.
pub fn userForUid(text: []const u8, uid: u32) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue; // passwd field
        const uid_str = fields.next() orelse continue;
        const parsed = std.fmt.parseInt(u32, uid_str, 10) catch continue;
        if (parsed == uid and name.len != 0) return name;
    }
    return null;
}

/// POST /machine/sudo/password → { sudo_responses, is_restarting }
/// Stores the supplied password and validates it via `sudo -S -l`.
/// If the password is invalid, clears storage and returns an error.
pub fn handleSudoPassword(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    // Setting (or probing) the host sudo credential is a privileged
    // action: only the API-key / trusted principals may do it. Any other
    // authenticated user is refused before the password is stored or
    // validated against `sudo -S -l` — otherwise a low-privilege account
    // could overwrite the stored credential and use the daemon to
    // oracle-test host passwords. Internal callers carry no
    // `_current_user` and are trusted (see database.zig backup gate).
    if (authorization.currentUser(params)) |cur| {
        if (!authorization.isPrivilegedUser(cur)) return error.Forbidden;
    }
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    const pwd = try webreq.required([]const u8, params, "password");

    // Copy first: a failed allocation must leave the stored password valid.
    const copy = try ctx.gpa.dupe(u8, pwd);
    ctx.sudo_mutex.lockUncancelable(ctx.clock_io);
    defer ctx.sudo_mutex.unlock(ctx.clock_io);
    if (ctx.sudo_password) |old| ctx.gpa.free(old);
    ctx.sudo_password = copy;
    ctx.sudo_validated = null;

    // Validate the password via sudo -S -l when host processes may run.
    // An undetermined check (spawn/timeout failure) must not be reported
    // as success: the stored credential is unvalidated, so surface the
    // failure instead of claiming "successfully set".
    if (ctx.hostIo()) |io| {
        const valid = runPasswordCheck(io, ctx.sudo_check_argv, pwd);
        ctx.sudo_validated = valid;
        if (valid == false) {
            // Clear the stored password on invalid, matching Moonraker's behaviour.
            ctx.gpa.free(ctx.sudo_password.?);
            ctx.sudo_password = null;
            return error.InvalidParams; // "Invalid Password"
        }
        if (valid == null) return error.ServiceUnavailable;
    }

    var responses: std.json.Array = .init(alloc);
    try responses.append(.{ .string = "Sudo password successfully set." });

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "sudo_responses", .{ .array = responses });
    try obj.put(alloc, "is_restarting", .{ .bool = false });
    return .{ .object = obj };
}

const sudo_list_argv = [_][]const u8{ "sudo", "-S", "-l" };

/// Run `argv` with `password` and a newline on stdin. Returns true when it
/// exits 0 with output, false on a non-zero exit, and null when the command
/// cannot run or the result is undetermined. Production passes
/// `sudo_list_argv`; the password never reaches argv. Bounded by
/// `cmd_timeout_s`: a hung `sudo` must not hold `sudo_mutex` forever, so the
/// stdout drain is raced against that deadline and the child is killed on expiry.
fn runPasswordCheck(io: std.Io, argv: []const []const u8, password: []const u8) ?bool {
    const group_capable = @import("builtin").os.tag == .linux;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        // Own process group so a timeout kill reaches grandchildren
        // (e.g. the command sudo runs), not just the leader — a
        // survivor would hold stdout open and outlive the check.
        .pgid = if (group_capable) 0 else null,
    }) catch return null;
    const pid = child.id.?;
    defer process.killGroup(io, &child, pid);

    // Write the password + newline to stdin, then close it so the command reads EOF.
    // A failed write/flush usually means the child already exited (e.g. it
    // rejected the password without reading further); record it and let the
    // exit status speak below instead of guessing from the write alone.
    var input_delivered = true;
    if (child.stdin) |sin| {
        var wbuf: [128]u8 = undefined;
        var writer = sin.writer(io, &wbuf);
        writer.interface.writeAll(password) catch {
            input_delivered = false;
        };
        writer.interface.writeAll("\n") catch {
            input_delivered = false;
        };
        writer.interface.flush() catch {
            input_delivered = false;
        };
        sin.close(io);
        child.stdin = null;
    }

    // Drain stdout on a side task raced against the deadline. The child stays
    // owned here: on expiry we kill it, which closes its stdout write end and
    // ends the drain — cancelling a task blocked in the pipe read would not.
    const Outcome = union(enum) {
        drained: ?usize,
        expired: std.Io.Cancelable!void,
    };
    var outcomes: [2]Outcome = undefined;
    var select: std.Io.Select(Outcome) = .init(io, &outcomes);
    defer select.cancelDiscard();
    if (child.stdout) |sout| {
        child.stdout = null;
        select.concurrent(.drained, discardStdout, .{ io, sout }) catch {
            sout.close(io);
            return null;
        };
    } else {
        select.concurrent(.drained, discardStdout, .{ io, null }) catch return null;
    }
    select.concurrent(.expired, std.Io.sleep, .{ io, .fromSeconds(@intFromFloat(cmd_timeout_s)), .awake }) catch return null;
    var out_len: usize = 0;
    var output_unknown = false;
    switch (select.await() catch return null) {
        .drained => |len| {
            if (len) |n| {
                out_len = n;
            } else {
                output_unknown = true;
            }
        },
        .expired => {
            // Deadline elapsed (or the sleep itself was cancelled): either
            // way the check is undetermined, never a verdict. Kill from here
            // so the drain task unblocks on EOF instead of outliving us.
            process.killGroup(io, &child, pid);
            return null;
        },
    }
    const term = child.wait(io) catch return null;

    // A non-zero exit is the child's own verdict (wrong password) and stands
    // even when stdin closed early. Acceptance (exit 0) is only trusted when
    // the password was actually delivered and the output actually read.
    if (term == .exited and term.exited != 0) {
        return false;
    }
    if (term == .exited and term.exited == 0 and input_delivered and !output_unknown and out_len > 0) {
        return true;
    }
    return null;
}

/// Drain `file` to EOF; null when there is no file or the read fails, so an
/// unreadable stdout is "unknown output", never "no output".
fn discardStdout(io: std.Io, file: ?std.Io.File) ?usize {
    const sout = file orelse return 0;
    // Caller hands over its pipe handle, so this drain is its one release.
    defer sout.close(io);
    var rbuf: [256]u8 = undefined;
    var reader = sout.reader(io, &rbuf);
    return reader.interface.discardRemaining() catch null;
}

// ===========================================================================
// peripherals.{usb,serial,video,canbus}
// ===========================================================================
//
// Enumerate from /sys and /dev where readable. Each handler returns the exact
// Moonraker response wrapper; the device lists are empty when the relevant
// sysfs trees are absent (typical on a dev workstation without the hardware).

/// GET /machine/peripherals/usb → { "usb_devices": [...] }
/// Enumerates /sys/bus/usb/devices. Each entry mirrors sysfs_devs.find_usb_devices.
pub fn handleUsb(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    var arr: std.json.Array = .init(alloc);
    if (ctx.io) |io| {
        try enumUsb(io, alloc, &arr, if (ctx.usb_ids) |*ids| ids.path else null);
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "usb_devices", .{ .array = arr });
    return .{ .object = obj };
}

/// Build the JSON object for one USB device folder `base` (e.g.
/// /sys/bus/usb/devices/1-1), as `sysfs_devs.find_usb_devices` plus machine.py
/// `_do_usb_detect`. Returns null when `base` is not a device folder or a
/// required attribute is missing or malformed. The caller supplies a request arena.
fn buildUsbDevice(io: std.Io, alloc: std.mem.Allocator, base: []const u8, ids_path: ?[]const u8) !?std.json.Value {
    const class_text = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "bDeviceClass" })) orelse return null;
    const subclass_text = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "bDeviceSubClass" })) orelse return null;
    const protocol_text = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "bDeviceProtocol" })) orelse return null;
    const devnum_text = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "devnum" })) orelse return null;
    const busnum_text = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "busnum" })) orelse return null;
    const devnum = std.fmt.parseInt(i64, devnum_text, 10) catch return null;
    const busnum = std.fmt.parseInt(i64, busnum_text, 10) catch return null;
    const vid = try std.ascii.allocLowerString(alloc, sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "idVendor" })) orelse return null);
    const pid = try std.ascii.allocLowerString(alloc, sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "idProduct" })) orelse return null);

    const ids: usb_ids.Ids = .{
        .vendor = std.fmt.parseInt(u16, vid, 16) catch return null,
        .product = std.fmt.parseInt(u16, pid, 16) catch return null,
        .class = std.fmt.parseInt(u8, class_text, 16) catch return null,
        .subclass = std.fmt.parseInt(u8, subclass_text, 16) catch return null,
        .protocol = std.fmt.parseInt(u8, protocol_text, 16) catch return null,
    };
    const names = try usb_ids.lookup(io, alloc, ids_path, ids);
    if (names.version) |version| alloc.free(version);
    const vendor_name = names.manufacturer;
    const product_name = names.product;
    var dev: std.json.ObjectMap = .empty;
    try dev.put(alloc, "device_num", .{ .integer = devnum });
    try dev.put(alloc, "bus_num", .{ .integer = busnum });
    try dev.put(alloc, "vendor_id", .{ .string = vid });
    try dev.put(alloc, "product_id", .{ .string = pid });
    try dev.put(alloc, "usb_location", .{ .string = try alloc.print("{d}:{d}", .{ busnum, devnum }) });
    try dev.put(alloc, "manufacturer", attrOrDefault(io, alloc, base, "manufacturer", vendor_name));
    try dev.put(alloc, "product", attrOrDefault(io, alloc, base, "product", product_name));
    try dev.put(alloc, "serial", attrOrDefault(io, alloc, base, "serial", null));
    inline for (.{ "manufacturer", "product", "serial" }) |field| {
        const value = dev.get(field).?;
        if (value == .string and !std.unicode.utf8ValidateSlice(value.string)) return null;
    }
    inline for (.{ .{ "class", "class_name" }, .{ "subclass", "subclass" }, .{ "protocol", "protocol" }, .{ "description", "description" } }) |field| {
        try dev.put(alloc, field[0], if (@field(names, field[1])) |value| .{ .string = value } else .null);
    }
    return .{ .object = dev };
}

fn enumUsb(io: std.Io, alloc: std.mem.Allocator, arr: *std.json.Array, ids_path: ?[]const u8) !void {
    var dir = Dir.cwd().openDir(io, "/sys/bus/usb/devices", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    // readdir order is filesystem-defined; sort names so the response
    // bytes replay identically for a given simulated sysfs tree.
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(alloc, try alloc.dupe(u8, entry.name));
    sort_strings.sort(names.items);
    for (names.items) |name| {
        const base = try std.Io.Dir.path.join(alloc, &.{ "/sys/bus/usb/devices", name });
        if (try buildUsbDevice(io, alloc, base, ids_path)) |dev| try arr.append(dev);
    }
}

/// The sysfs attribute `base/name` as a string, else `default` or null.
fn attrOrDefault(io: std.Io, alloc: std.mem.Allocator, base: []const u8, name: []const u8, default: ?[]const u8) std.json.Value {
    const p = std.Io.Dir.path.join(alloc, &.{ base, name }) catch return .null;
    const v = sysAttr(io, alloc, p) orelse default orelse return .null;
    return .{ .string = v };
}

/// Read a single sysfs attribute (one line), trimmed. null on any error.
fn sysAttr(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const raw = readFile(io, alloc, path) orelse return null;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    return t;
}

/// `sysfs_devs.find_usb_folder`: "<busnum>:<devnum>" from the nearest
/// ancestor of the resolved `device_dir` that holds both files, else null.
fn findUsbLocation(io: std.Io, alloc: std.mem.Allocator, device_dir: []const u8) ?[]const u8 {
    var path: []const u8 = Dir.cwd().realPathFileAlloc(io, device_dir, alloc) catch return null;
    while (std.Io.Dir.path.dirname(path)) |parent| : (path = parent) {
        const devnum = sysAttr(io, alloc, std.Io.Dir.path.join(alloc, &.{ path, "devnum" }) catch return null) orelse continue;
        const busnum = sysAttr(io, alloc, std.Io.Dir.path.join(alloc, &.{ path, "busnum" }) catch return null) orelse continue;
        const d = std.fmt.parseInt(u32, devnum, 10) catch return null;
        const b = std.fmt.parseInt(u32, busnum, 10) catch return null;
        return alloc.print("{d}:{d}", .{ b, d }) catch null;
    }
    return null;
}

/// GET /machine/peripherals/serial → { "serial_devices": [...] }
/// Enumerates /sys/class/tty entries that have a backing device.
pub fn handleSerial(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    var arr: std.json.Array = .init(alloc);
    if (ctx.io) |io| {
        enumSerial(io, alloc, &arr) catch |err| std.log.warn("serial device enumeration failed: {s}", .{@errorName(err)});
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "serial_devices", .{ .array = arr });
    return .{ .object = obj };
}

/// Read a symlink and return the basename of its target, duped into `alloc`.
fn readLinkBasename(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]const u8 {
    var buf: [512]u8 = undefined;
    const n = Dir.cwd().readLink(io, path, &buf) catch return null;
    if (n == 0) return null;
    return alloc.dupe(u8, std.Io.Dir.path.basename(buf[0..n])) catch null;
}

/// A /dev/{serial,v4l}/by-{id,path} symlink: its full path + the device basename it
/// points at (e.g. link=/dev/serial/by-id/usb-Klipper..., target_base=ttyACM0).
const DevLink = struct { link: []const u8, target_base: []const u8 };

/// Scan a /dev/*/by-* directory into a list of (link, target-basename).
/// Returns an empty slice when the directory is absent.
fn collectDevLinks(io: std.Io, alloc: std.mem.Allocator, dir_path: []const u8) []const DevLink {
    var list: std.ArrayList(DevLink) = .empty;
    var dir = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => {
            std.log.warn("device link directory {s} open failed: {s}", .{ dir_path, @errorName(err) });
            return &.{};
        },
    };
    defer dir.close(io);
    // Sorted by link path: findDevLink returns the first match, so readdir
    // order would pick among duplicate targets nondeterministically.
    defer std.mem.sort(DevLink, list.items, {}, struct {
        fn lessThan(_: void, a: DevLink, b: DevLink) bool {
            return std.mem.lessThan(u8, a.link, b.link);
        }
    }.lessThan);
    var it = dir.iterate();
    while (it.next(io) catch |err| blk: {
        std.log.warn("device link directory {s} iteration failed: {s}; returning partial list", .{ dir_path, @errorName(err) });
        break :blk null;
    }) |entry| {
        const link = std.Io.Dir.path.join(alloc, &.{ dir_path, entry.name }) catch |err| {
            std.log.warn("device link path for {s} allocation failed: {s}", .{ entry.name, @errorName(err) });
            continue;
        };
        const target_base = readLinkBasename(io, alloc, link) orelse {
            alloc.free(link);
            continue;
        };
        list.append(alloc, .{ .link = link, .target_base = target_base }) catch |err| {
            std.log.warn("device link entry {s} allocation failed: {s}", .{ link, @errorName(err) });
            alloc.free(link);
            alloc.free(target_base);
            continue;
        };
    }
    return list.items;
}

/// The by-* link for `dev_name` as a JSON string, or null.
fn findDevLink(links: []const DevLink, dev_name: []const u8) std.json.Value {
    for (links) |l| {
        if (std.mem.eql(u8, l.target_base, dev_name)) return .{ .string = l.link };
    }
    return .null;
}

/// Build the JSON object for one tty under `tty_root` (e.g. /sys/class/tty),
/// as `sysfs_devs.find_serial_devices`. Returns null when the tty has no
/// backing `device` folder, or is a serial8250 port with a non-zero `port`.
/// A tty with `uartclk` and `port` is a hardware_uart; otherwise it is usb when
/// an ancestor of its device folder holds devnum/busnum, else unknown.
fn buildSerialDevice(
    io: std.Io,
    alloc: std.mem.Allocator,
    tty_root: []const u8,
    dev_name: []const u8,
    by_id: []const DevLink,
    by_path: []const DevLink,
) !?std.json.Value {
    const tty_dir = try std.Io.Dir.path.join(alloc, &.{ tty_root, dev_name });
    const dev_dir = try std.Io.Dir.path.join(alloc, &.{ tty_dir, "device" });
    _ = Dir.cwd().statFile(io, dev_dir, .{}) catch return null;
    const driver = readLinkBasename(io, alloc, try std.Io.Dir.path.join(alloc, &.{ dev_dir, "driver" })) orelse "";

    var device_type: []const u8 = "unknown";
    var usb_location: std.json.Value = .null;
    const has_uartclk = if (Dir.cwd().access(io, try std.Io.Dir.path.join(alloc, &.{ tty_dir, "uartclk" }), .{})) true else |_| false;
    const port = sysAttr(io, alloc, try std.Io.Dir.path.join(alloc, &.{ tty_dir, "port" }));
    if (has_uartclk and port != null) {
        if (std.mem.eql(u8, driver, "serial8250")) {
            const digits = std.mem.cutPrefix(u8, port.?, "0x") orelse port.?;
            if ((std.fmt.parseInt(u64, digits, 16) catch return null) != 0) return null;
        }
        device_type = "hardware_uart";
    } else if (findUsbLocation(io, alloc, dev_dir)) |loc| {
        device_type = "usb";
        usb_location = .{ .string = loc };
    }

    var dev: std.json.ObjectMap = .empty;
    try dev.put(alloc, "device_type", .{ .string = device_type });
    try dev.put(alloc, "device_path", .{ .string = try std.Io.Dir.path.join(alloc, &.{ "/dev", dev_name }) });
    try dev.put(alloc, "device_name", .{ .string = try alloc.dupe(u8, dev_name) });
    try dev.put(alloc, "driver_name", .{ .string = driver });
    try dev.put(alloc, "path_by_hardware", findDevLink(by_path, dev_name));
    try dev.put(alloc, "path_by_id", findDevLink(by_id, dev_name));
    try dev.put(alloc, "usb_location", usb_location);
    return .{ .object = dev };
}

fn enumSerial(io: std.Io, alloc: std.mem.Allocator, arr: *std.json.Array) !void {
    const by_id = collectDevLinks(io, alloc, "/dev/serial/by-id");
    const by_path = collectDevLinks(io, alloc, "/dev/serial/by-path");
    var dir = Dir.cwd().openDir(io, "/sys/class/tty", .{ .iterate = true }) catch |err| {
        std.log.warn("serial device enumeration failed opening /sys/class/tty: {s}", .{@errorName(err)});
        return err;
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(alloc, try alloc.dupe(u8, entry.name));
    sort_strings.sort(names.items);
    for (names.items) |name| {
        if (try buildSerialDevice(io, alloc, "/sys/class/tty", name, by_id, by_path)) |dev| try arr.append(dev);
    }
}

/// GET /machine/peripherals/video → { v4l2_devices, libcamera_devices }
/// Enumerates /sys/class/video4linux. Libcamera devices are the CSI nodes
/// whose sysfs `name` attr names a libcamera pipeline (see `enumLibcamera`);
/// empty when no such node is present.
pub fn handleVideo(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(ctx_ptr));
    var v4l2: std.json.Array = .init(alloc);
    var libcamera: std.json.Array = .init(alloc);
    if (ctx.io) |io| {
        enumVideo(io, alloc, &v4l2) catch |err| std.log.warn("video device enumeration failed: {s}", .{@errorName(err)});
        enumLibcamera(io, alloc, &libcamera) catch |err| std.log.warn("libcamera device enumeration failed: {s}", .{@errorName(err)});
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "libcamera_devices", .{ .array = libcamera });
    try obj.put(alloc, "v4l2_devices", .{ .array = v4l2 });
    return .{ .object = obj };
}

/// Libcamera captures appear in /sys/class/video4linux as V4L2 nodes whose
/// sysfs `name` attribute differs from the QUERYCAP card name: libcamera
/// pipeline nodes report the pipeline name in `name`, USB nodes report the
/// card name. Mirror `enumVideo`'s object shape; the pipeline owns the
/// sensor, so `modes` stays empty (no ioctl enumeration).
fn enumLibcamera(io: std.Io, alloc: std.mem.Allocator, arr: *std.json.Array) !void {
    const by_path = collectDevLinks(io, alloc, "/dev/v4l/by-path");
    const by_id = collectDevLinks(io, alloc, "/dev/v4l/by-id");
    var dir = Dir.cwd().openDir(io, "/sys/class/video4linux", .{ .iterate = true }) catch |err| {
        std.log.warn("libcamera device enumeration failed opening /sys/class/video4linux: {s}", .{@errorName(err)});
        return err;
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(alloc, try alloc.dupe(u8, entry.name));
    sort_strings.sort(names.items);
    for (names.items) |entry_name| {
        const base = try std.Io.Dir.path.join(alloc, &.{ "/sys/class/video4linux", entry_name });
        const alt = attrOrDefault(io, alloc, base, "name", null);
        if (alt == .null or alt.string.len == 0) continue;
        const dev_path = try std.Io.Dir.path.join(alloc, &.{ "/dev", entry_name });
        const cap = queryV4l2Cap(io, alloc, dev_path) orelse continue;
        if (std.mem.eql(u8, alt.string, cap.card)) continue;
        const name = entry_name;
        var dev: std.json.ObjectMap = .empty;
        try dev.put(alloc, "device_name", .{ .string = name });
        try dev.put(alloc, "device_path", .{ .string = dev_path });
        try dev.put(alloc, "camera_name", .{ .string = cap.card });
        try dev.put(alloc, "driver_name", .{ .string = cap.driver });
        try dev.put(alloc, "hardware_bus", .{ .string = cap.bus_info });
        try dev.put(alloc, "capabilities", .{ .array = decodeV4l2Caps(alloc, cap.caps) });
        try dev.put(alloc, "version", .{ .string = formatV4l2Version(alloc, cap.version) });
        try dev.put(alloc, "path_by_hardware", findDevLink(by_path, name));
        try dev.put(alloc, "path_by_id", findDevLink(by_id, name));
        try dev.put(alloc, "alt_name", alt);
        const loc = findUsbLocation(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "device" }));
        try dev.put(alloc, "usb_location", if (loc) |l| .{ .string = l } else .null);
        try dev.put(alloc, "modes", .{ .array = .init(alloc) });
        try arr.append(.{ .object = dev });
    }
}

// linux/videodev2.h; the standard library provides the ioctl encoder, not this ABI.
const V4l2Capability = extern struct {
    driver: [16]u8,
    card: [32]u8,
    bus_info: [32]u8,
    version: u32,
    capabilities: u32,
    device_caps: u32,
    reserved: [3]u32,
};
const VIDIOC_QUERYCAP = std.os.linux.IOCTL.IOR('V', 0, V4l2Capability);
/// V4L2_CAP_VIDEO_CAPTURE: Moonraker lists only nodes whose device_caps have it.
const V4L2_CAP_VIDEO_CAPTURE: u32 = 0x00000001;

const V4l2Cap = struct {
    driver: []const u8,
    card: []const u8,
    bus_info: []const u8,
    version: u32,
    /// The node's `device_caps` (not the physical device's `capabilities`).
    caps: u32,

    fn read(io: std.Io, file: std.Io.File, alloc: std.mem.Allocator) !?V4l2Cap {
        var raw: V4l2Capability = std.mem.zeroes(V4l2Capability);
        const result = try io.operate(.{ .device_io_control = .{ .file = file, .code = VIDIOC_QUERYCAP, .arg = &raw } });
        if (result.device_io_control < 0) return null;
        for ([_][]const u8{ cField(&raw.driver), cField(&raw.card), cField(&raw.bus_info) }) |field| {
            if (!std.unicode.utf8ValidateSlice(field)) return error.InvalidUtf8;
        }
        const driver = try alloc.dupe(u8, cField(&raw.driver));
        errdefer alloc.free(driver);
        const card = try alloc.dupe(u8, cField(&raw.card));
        errdefer alloc.free(card);
        return .{
            .driver = driver,
            .card = card,
            .bus_info = try alloc.dupe(u8, cField(&raw.bus_info)),
            .version = raw.version,
            .caps = raw.device_caps,
        };
    }
};

/// Trim a fixed-size C string field at its first NUL.
fn cField(buf: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

/// Decode a v4l2 capability bitmask into the `V4L2Capability` flag names of
/// `sysfs_devs.py`, in bit order.
fn decodeV4l2Caps(alloc: std.mem.Allocator, caps: u32) std.json.Array {
    const flags = [_]struct { bit: u32, name: []const u8 }{
        .{ .bit = 0x00000001, .name = "VIDEO_CAPTURE" },
        .{ .bit = 0x00000002, .name = "VIDEO_OUTPUT" },
        .{ .bit = 0x00000004, .name = "VIDEO_OVERLAY" },
        .{ .bit = 0x00000010, .name = "VBI_CAPTURE" },
        .{ .bit = 0x00000020, .name = "VBI_OUTPUT" },
        .{ .bit = 0x00000040, .name = "SLICED_VBI_CAPTURE" },
        .{ .bit = 0x00000080, .name = "SLICED_VBI_OUTPUT" },
        .{ .bit = 0x00000100, .name = "RDS_CAPTURE" },
        .{ .bit = 0x00000200, .name = "VIDEO_OUTPUT_OVERLAY" },
        .{ .bit = 0x00000400, .name = "HW_FREQ_SEEK" },
        .{ .bit = 0x00000800, .name = "RDS_OUTPUT" },
        .{ .bit = 0x00001000, .name = "VIDEO_CAPTURE_MPLANE" },
        .{ .bit = 0x00002000, .name = "VIDEO_OUTPUT_MPLANE" },
        .{ .bit = 0x00004000, .name = "VIDEO_M2M_MPLANE" },
        .{ .bit = 0x00008000, .name = "VIDEO_M2M" },
        .{ .bit = 0x00010000, .name = "TUNER" },
        .{ .bit = 0x00020000, .name = "AUDIO" },
        .{ .bit = 0x00040000, .name = "RADIO" },
        .{ .bit = 0x00080000, .name = "MODULATOR" },
        .{ .bit = 0x00100000, .name = "SDR_CAPTURE" },
        .{ .bit = 0x00200000, .name = "EXT_PIX_FORMAT" },
        .{ .bit = 0x00400000, .name = "SDR_OUTPUT" },
        .{ .bit = 0x00800000, .name = "META_CAPTURE" },
        .{ .bit = 0x01000000, .name = "READWRITE" },
        .{ .bit = 0x04000000, .name = "STREAMING" },
        .{ .bit = 0x08000000, .name = "META_OUTPUT" },
        .{ .bit = 0x10000000, .name = "TOUCH" },
        .{ .bit = 0x20000000, .name = "IO_MC" },
        .{ .bit = 0x80000000, .name = "SET_DEVICE_CAPS" },
    };
    var arr: std.json.Array = .init(alloc);
    for (flags) |f| {
        if (caps & f.bit != 0) arr.append(.{ .string = f.name }) catch |err| std.log.warn("v4l2 capability list append failed: {s}", .{@errorName(err)});
    }
    return arr;
}

/// Format a v4l2 KERNEL_VERSION u32 as "major.minor.patch".
fn formatV4l2Version(alloc: std.mem.Allocator, v: u32) []const u8 {
    return alloc.print("{d}.{d}.{d}", .{ (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff }) catch "";
}

/// Issue VIDIOC_QUERYCAP on a /dev/videoN node. Read-only ioctl; returns null
/// when the node can't be opened or the ioctl fails (no device / not a v4l2 cap).
fn queryV4l2Cap(io: std.Io, alloc: std.mem.Allocator, dev_path: []const u8) ?V4l2Cap {
    const f = Dir.cwd().openFile(io, dev_path, .{}) catch return null;
    defer f.close(io);
    return V4l2Cap.read(io, f, alloc) catch null;
}

/// Only nodes whose QUERYCAP succeeds with VIDEO_CAPTURE in device_caps.
fn enumVideo(io: std.Io, alloc: std.mem.Allocator, arr: *std.json.Array) !void {
    const by_path = collectDevLinks(io, alloc, "/dev/v4l/by-path");
    const by_id = collectDevLinks(io, alloc, "/dev/v4l/by-id");
    var found: std.ArrayList(VideoEntry) = .empty;
    var dir = Dir.cwd().openDir(io, "/sys/class/video4linux", .{ .iterate = true }) catch |err| {
        std.log.warn("video device enumeration failed opening /sys/class/video4linux: {s}", .{@errorName(err)});
        return err;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const dev_path = try std.Io.Dir.path.join(alloc, &.{ "/dev", entry.name });
        const cap = queryV4l2Cap(io, alloc, dev_path) orelse continue;
        if (cap.caps & V4L2_CAP_VIDEO_CAPTURE == 0) continue;
        const base = try std.Io.Dir.path.join(alloc, &.{ "/sys/class/video4linux", entry.name });
        const name = try alloc.dupe(u8, entry.name);
        var dev: std.json.ObjectMap = .empty;
        try dev.put(alloc, "device_name", .{ .string = name });
        try dev.put(alloc, "device_path", .{ .string = dev_path });
        try dev.put(alloc, "camera_name", .{ .string = cap.card });
        try dev.put(alloc, "driver_name", .{ .string = cap.driver });
        try dev.put(alloc, "hardware_bus", .{ .string = cap.bus_info });
        try dev.put(alloc, "capabilities", .{ .array = decodeV4l2Caps(alloc, cap.caps) });
        try dev.put(alloc, "version", .{ .string = formatV4l2Version(alloc, cap.version) });
        try dev.put(alloc, "path_by_hardware", findDevLink(by_path, name));
        try dev.put(alloc, "path_by_id", findDevLink(by_id, name));
        try dev.put(alloc, "alt_name", attrOrDefault(io, alloc, base, "name", null));
        const loc = findUsbLocation(io, alloc, try std.Io.Dir.path.join(alloc, &.{ base, "device" }));
        try dev.put(alloc, "usb_location", if (loc) |l| .{ .string = l } else .null);
        const video_file = Dir.cwd().openFile(io, dev_path, .{}) catch continue;
        const modes = video_modes.enumerate(io, video_file, alloc) catch |err| {
            video_file.close(io);
            if (err == error.Canceled) return err;
            continue;
        };
        video_file.close(io);
        try dev.put(alloc, "modes", .{ .array = modes });
        try found.append(alloc, .{ .name = name, .dev = .{ .object = dev } });
    }
    std.mem.sort(VideoEntry, found.items, {}, VideoEntry.lessThan);
    for (found.items) |e| try arr.append(e.dev);
}

const VideoEntry = struct {
    name: []const u8,
    dev: std.json.Value,

    /// Moonraker's video sort: by the index after "video" (names without one
    /// first), then by device name.
    fn lessThan(_: void, a: VideoEntry, b: VideoEntry) bool {
        const ai = videoIndex(a.name);
        const bi = videoIndex(b.name);
        if (ai != bi) return ai < bi;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// `int(device_name[5:])`, or -1 when that is not an integer.
fn videoIndex(name: []const u8) i64 {
    if (name.len < 5) return -1;
    return std.fmt.parseInt(i64, name[5..], 10) catch -1;
}

/// GET /machine/peripherals/canbus → { "can_uuids": [...] }
/// Only the unassigned-node query is transmitted. Missing interfaces remain [].
pub fn handleCanbus(raw: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *MachineCtx = @ptrCast(@alignCast(raw));
    const interface = (try webreq.optional([]const u8, params, "interface")) orelse "can0";
    var nodes: std.json.Array = .init(alloc);
    if (ctx.io) |io| {
        try ctx.peripheral_mutex.lock(io);
        defer ctx.peripheral_mutex.unlock(io);
        if (try canbus.open(io, interface)) |file| {
            defer file.close(io);
            nodes = canbus.query(io, file, alloc, canbus.query_timeout) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => .init(alloc),
            };
        }
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "can_uuids", .{ .array = nodes });
    return .{ .object = obj };
}

// ===========================================================================
// Registration
// ===========================================================================

pub fn registerMachine(reg: *Registry, ctx: *MachineCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    // Under Core: it guards ctx.services and the system_info cache.
    try reg.registerEndpoint(.{ .path = "/machine/system_info", .methods = &.{.GET} }, c, handleSystemInfo);
    try reg.registerEndpoint(.{ .path = "/machine/proc_stats", .methods = &.{.GET} }, c, handleProcStats);

    try reg.registerEndpoint(.{ .path = "/machine/reboot", .methods = &.{.POST} }, c, handleReboot);
    try reg.registerEndpoint(.{ .path = "/machine/shutdown", .methods = &.{.POST} }, c, handleShutdown);

    try reg.registerEndpoint(.{ .path = "/machine/services/restart", .methods = &.{.POST} }, c, handleServiceRestart);
    try reg.registerEndpoint(.{ .path = "/machine/services/stop", .methods = &.{.POST} }, c, handleServiceStop);
    try reg.registerEndpoint(.{ .path = "/machine/services/start", .methods = &.{.POST} }, c, handleServiceStart);

    // Outside Core: these touch no Core state and may block on sudo or device files.
    try reg.registerEndpoint(.{ .path = "/machine/sudo/info", .methods = &.{.GET}, .off_core = true }, c, handleSudoInfo);
    try reg.registerEndpoint(.{ .path = "/machine/sudo/password", .methods = &.{.POST}, .off_core = true }, c, handleSudoPassword);

    try reg.registerEndpoint(.{ .path = "/machine/peripherals/usb", .methods = &.{.GET}, .off_core = true }, c, handleUsb);
    try reg.registerEndpoint(.{ .path = "/machine/peripherals/serial", .methods = &.{.GET}, .off_core = true }, c, handleSerial);
    try reg.registerEndpoint(.{ .path = "/machine/peripherals/video", .methods = &.{.GET}, .off_core = true }, c, handleVideo);
    try reg.registerEndpoint(.{ .path = "/machine/peripherals/canbus", .methods = &.{.GET}, .off_core = true }, c, handleCanbus);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn objParams(alloc: std.mem.Allocator, json_str: []const u8) !std.json.Value {
    const p = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    return p.value;
}

fn testCtx(alloc: std.mem.Allocator) MachineCtx {
    return .{ .clock_io = std.testing.io, .gpa = alloc, .io = null };
}

// ---- parseCpuinfo ----

test "parseCpuinfo: extracts model name as cpu_desc" {
    const txt = "processor\t: 0\nmodel name\t: AMD Ryzen 9 9950X 16-Core Processor\n\n" ++
        "processor\t: 1\nmodel name\t: AMD Ryzen 9 9950X 16-Core Processor\n";
    const r = parseCpuinfo(txt);
    try testing.expectEqualStrings("AMD Ryzen 9 9950X 16-Core Processor", r.cpu_desc);
}

test "parseCpuinfo: ARM Hardware/Serial/Model fields" {
    const txt = "processor\t: 0\nHardware\t: BCM2835\nSerial\t\t: 0000000012345678\n" ++
        "Model\t\t: Raspberry Pi 4 Model B Rev 1.4\n";
    const r = parseCpuinfo(txt);
    try testing.expectEqualStrings("BCM2835", r.hardware_desc);
    try testing.expectEqualStrings("12345678", r.serial_number); // leading zeros stripped
    const zero = parseCpuinfo("Serial\t\t: 0000000000000000\n");
    try testing.expectEqualStrings("0", zero.serial_number);
    try testing.expectEqualStrings("Raspberry Pi 4 Model B Rev 1.4", r.model);
}

test "parseCpuinfo: empty/garbage yields defaults" {
    try testing.expectEqualStrings("", parseCpuinfo("").cpu_desc);
    try testing.expectEqualStrings("", parseCpuinfo("garbage with no colon").cpu_desc);
    try testing.expectEqualStrings("", parseCpuinfo("model name :").cpu_desc); // empty value
}

test "parseCpuCount: counts processor lines, min 1" {
    try testing.expectEqual(@as(i64, 2), parseCpuCount("processor : 0\nprocessor : 1\n"));
    try testing.expectEqual(@as(i64, 1), parseCpuCount("no cpus here"));
    try testing.expectEqual(@as(i64, 1), parseCpuCount(""));
}

// ---- parseMemTotal ----

test "parseMemTotal: parses kB value and units" {
    const r = parseMemTotal("MemTotal:       129446704 kB\nMemFree: 5 kB\n");
    try testing.expectEqual(@as(i64, 129446704), r.total);
    try testing.expectEqualStrings("kB", r.units);
}

test "parseMemTotal: missing/garbage yields zero" {
    try testing.expectEqual(@as(i64, 0), parseMemTotal("").total);
    try testing.expectEqual(@as(i64, 0), parseMemTotal("MemTotal: notanumber kB").total);
    try testing.expectEqual(@as(i64, 0), parseMemTotal("MemFree: 5 kB").total);
}

// ---- parseOsRelease ----

test "parseVersionParts: Forge-X VERSION_ID 1.4.2-6966333" {
    const p = parseVersionParts("1.4.2-6966333");
    try testing.expectEqualStrings("1", p.major);
    try testing.expectEqualStrings("4", p.minor);
    try testing.expectEqualStrings("2", p.build_number);
    const partial = parseVersionParts("7.2");
    try testing.expectEqualStrings("7", partial.major);
    try testing.expectEqualStrings("2", partial.minor);
    try testing.expectEqualStrings("", partial.build_number);
    const empty = parseVersionParts("");
    try testing.expectEqualStrings("", empty.major);
    try testing.expectEqualStrings("", empty.build_number);
}

test "buildDistribution includes version_parts" {
    var c = testCtx(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try buildDistribution(&c, a);
    const parts = v.object.get("version_parts").?.object;
    // Existence alone passes even if version_parts copies the wrong fields
    // (e.g. codename into major). Pin them to parseVersionParts(version) and
    // to the documented Moonraker key set.
    const expected = parseVersionParts(v.object.get("version").?.string);
    try testing.expectEqualStrings(expected.major, parts.get("major").?.string);
    try testing.expectEqualStrings(expected.minor, parts.get("minor").?.string);
    try testing.expectEqualStrings(expected.build_number, parts.get("build_number").?.string);
    for ([_][]const u8{ "name", "id", "version", "codename", "release_info", "like", "kernel_version" }) |k|
        try testing.expect(v.object.get(k) != null);
    try testing.expectEqual(@as(usize, 0), v.object.get("release_info").?.object.count());
}

test "simple provider virtualization is unknown outside a container" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
    defer c.deinit();
    try c.setProvider("simple");
    const v = try buildVirtualization(&c, a);
    try testing.expectEqualStrings("unknown", v.object.get("virt_type").?.string);
    try testing.expectEqualStrings("unknown", v.object.get("virt_identifier").?.string);
}

test "simple provider reports no discovered services" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
    defer c.deinit();
    try c.setProvider("simple");
    const listed = try buildAvailableServices(&c, a);
    try testing.expectEqual(@as(usize, 0), listed.array.items.len);
    const state = try buildServiceState(&c, a);
    try testing.expectEqual(@as(usize, 0), state.object.count());
}

test "parseOsRelease: quoted PRETTY_NAME and ID" {
    const txt =
        \\NAME="CachyOS Linux"
        \\PRETTY_NAME="CachyOS"
        \\ID=cachyos
        \\ID_LIKE=arch
        \\VERSION_ID=rolling
    ;
    const r = parseOsRelease(txt);
    try testing.expectEqualStrings("CachyOS", r.name);
    try testing.expectEqualStrings("cachyos", r.id);
    try testing.expectEqualStrings("arch", r.like);
    try testing.expectEqualStrings("rolling", r.version);
}

test "parseOsRelease: falls back to NAME when no PRETTY_NAME" {
    const r = parseOsRelease("NAME=\"Debian GNU/Linux\"\nID=debian\n");
    try testing.expectEqualStrings("Debian GNU/Linux", r.name);
    try testing.expectEqualStrings("debian", r.id);
}

test "parseOsRelease: empty/comment lines safe" {
    const r = parseOsRelease("# comment\n\nbadline_no_eq\nID=x\n");
    try testing.expectEqualStrings("x", r.id);
    try testing.expectEqualStrings("", r.name);
}

// ---- parseVirtualization ----

test "parseVirtualization: detects docker and lxc" {
    var r = parseVirtualization("0::/docker/abc123");
    try testing.expectEqualStrings("container", r.virt_type);
    try testing.expectEqualStrings("docker", r.virt_identifier);
    r = parseVirtualization("12:cpuset:/lxc/foo");
    try testing.expectEqualStrings("lxc", r.virt_identifier);
}

test "parseVirtualization: bare metal yields none" {
    const r = parseVirtualization("0::/init.scope\n");
    try testing.expectEqualStrings("none", r.virt_type);
    try testing.expectEqualStrings("none", r.virt_identifier);
    try testing.expectEqualStrings("none", parseVirtualization("").virt_type);
}

// ---- decodeV4l2Caps / formatV4l2Version ----

test "decodeV4l2Caps: sysfs_devs.py names in bit order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A UVC capture node: VIDEO_CAPTURE | EXT_PIX_FORMAT | STREAMING, plus SET_DEVICE_CAPS.
    const arr = decodeV4l2Caps(a, 0x00000001 | 0x00200000 | 0x04000000 | 0x80000000);
    try testing.expectEqual(@as(usize, 4), arr.items.len);
    for ([_][]const u8{ "VIDEO_CAPTURE", "EXT_PIX_FORMAT", "STREAMING", "SET_DEVICE_CAPS" }, arr.items) |want, got| {
        try testing.expectEqualStrings(want, got.string);
    }
    try testing.expectEqual(@as(usize, 0), decodeV4l2Caps(a, 0).items.len);
}

test "formatV4l2Version: KERNEL_VERSION u32 → major.minor.patch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 5.15.0 = (5<<16)|(15<<8)|0 = 0x050F00
    try testing.expectEqualStrings("5.15.0", formatV4l2Version(a, 0x050F00));
    try testing.expectEqualStrings("6.1.27", formatV4l2Version(a, (6 << 16) | (1 << 8) | 27));
}

test "fuzz decodeV4l2Caps: any bitmask never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            _ = decodeV4l2Caps(arena.allocator(), smith.valueWithHash(u32, 0));
        }
    }.run, .{});
}

// ---- buildSerialDevice ----

test "buildSerialDevice: device_type, port filter and usb_location from a sysfs fixture" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "drivers/cdc_acm");
    try tmp.dir.createDirPath(io, "drivers/serial8250");
    // ttyACM0: device folder inside a USB device (1-1 holds busnum/devnum).
    try tmp.dir.createDirPath(io, "usb/1-1/1-1:1.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/busnum", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/devnum", .data = "5\n" });
    try tmp.dir.symLink(io, "../../../drivers/cdc_acm", "usb/1-1/1-1:1.0/driver", .{});
    try tmp.dir.createDirPath(io, "tty/ttyACM0");
    try tmp.dir.symLink(io, "../../usb/1-1/1-1:1.0", "tty/ttyACM0/device", .{});
    // ttyS0 / ttyS1: serial8250 ports; only port 0 is a usable UART.
    inline for (.{ .{ "ttyS0", "0x0" }, .{ "ttyS1", "0x2F8" } }) |p| {
        try tmp.dir.createDirPath(io, "tty/" ++ p[0] ++ "/device");
        try tmp.dir.symLink(io, "../../../drivers/serial8250", "tty/" ++ p[0] ++ "/device/driver", .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "tty/" ++ p[0] ++ "/uartclk", .data = "1843200\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "tty/" ++ p[0] ++ "/port", .data = p[1] ++ "\n" });
    }
    // ttyGS0: a device with neither uart files nor a USB ancestor.
    try tmp.dir.createDirPath(io, "tty/ttyGS0/device");
    // tty0: no device folder.
    try tmp.dir.createDirPath(io, "tty/tty0");
    try tmp.dir.createDirPath(io, "by-id");
    try tmp.dir.symLink(io, "../tty/ttyACM0", "by-id/usb-Klipper_stm32-if00", .{});
    const byid_dir = try std.Io.Dir.path.join(a, &.{ root, "by-id" });
    const by_id = collectDevLinks(io, a, byid_dir);
    const tty_root = try std.Io.Dir.path.join(a, &.{ root, "tty" });

    const acm = (try buildSerialDevice(io, a, tty_root, "ttyACM0", by_id, &.{})).?.object;
    try testing.expectEqualStrings("/dev/ttyACM0", acm.get("device_path").?.string);
    try testing.expectEqualStrings("cdc_acm", acm.get("driver_name").?.string);
    try testing.expectEqualStrings("usb", acm.get("device_type").?.string);
    try testing.expectEqualStrings("1:5", acm.get("usb_location").?.string);
    try testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ byid_dir, "usb-Klipper_stm32-if00" }), acm.get("path_by_id").?.string);
    try testing.expectEqual(std.json.Value.null, acm.get("path_by_hardware").?);

    const uart = (try buildSerialDevice(io, a, tty_root, "ttyS0", &.{}, &.{})).?.object;
    try testing.expectEqualStrings("hardware_uart", uart.get("device_type").?.string);
    try testing.expectEqualStrings("serial8250", uart.get("driver_name").?.string);
    try testing.expectEqual(std.json.Value.null, uart.get("usb_location").?);
    try testing.expect((try buildSerialDevice(io, a, tty_root, "ttyS1", &.{}, &.{})) == null);
    const gadget = (try buildSerialDevice(io, a, tty_root, "ttyGS0", &.{}, &.{})).?.object;
    try testing.expectEqualStrings("unknown", gadget.get("device_type").?.string);
    try testing.expect((try buildSerialDevice(io, a, tty_root, "tty0", &.{}, &.{})) == null);
}

test "buildUsbDevice: ids, null class fields and built-in vendor names" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    inline for (.{ "1-1", "1-2" }, .{ "614E", "6177" }) |dev, pid| {
        try tmp.dir.createDirPath(io, dev);
        inline for (.{
            .{ "bDeviceClass", "02" }, .{ "bDeviceSubClass", "00" }, .{ "bDeviceProtocol", "00" },
            .{ "devnum", "4" },        .{ "busnum", "1" },           .{ "idVendor", "1D50" },
            .{ "idProduct", pid },
        }) |kv| {
            try tmp.dir.writeFile(io, .{ .sub_path = dev ++ "/" ++ kv[0], .data = kv[1] ++ "\n" });
        }
    }
    // 1-1 reports its own strings; 1-2 has none and takes the built-in names.
    try tmp.dir.writeFile(io, .{ .sub_path = "1-1/manufacturer", .data = "Klipper\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "1-1/product", .data = "stm32f446xx\n" });

    const o = (try buildUsbDevice(io, a, try std.Io.Dir.path.join(a, &.{ root, "1-1" }), null)).?.object;
    try testing.expectEqual(@as(i64, 4), o.get("device_num").?.integer);
    try testing.expectEqual(@as(i64, 1), o.get("bus_num").?.integer);
    try testing.expectEqualStrings("1d50", o.get("vendor_id").?.string); // lower-cased
    try testing.expectEqualStrings("614e", o.get("product_id").?.string);
    try testing.expectEqualStrings("1:4", o.get("usb_location").?.string);
    try testing.expectEqualStrings("Klipper", o.get("manufacturer").?.string);
    try testing.expectEqualStrings("stm32f446xx", o.get("product").?.string);
    try testing.expectEqual(std.json.Value.null, o.get("serial").?);
    for ([_][]const u8{ "class", "subclass", "protocol" }) |k| try testing.expectEqual(std.json.Value.null, o.get(k).?);
    try testing.expectEqualStrings("OpenMoko, Inc Klipper 3d-Printer Firmware", o.get("description").?.string);

    const k = (try buildUsbDevice(io, a, try std.Io.Dir.path.join(a, &.{ root, "1-2" }), null)).?.object;
    try testing.expectEqualStrings("OpenMoko, Inc", k.get("manufacturer").?.string);
    try testing.expectEqualStrings("Katapult Bootloader (CDC_ACM)", k.get("product").?.string);

    // A non-device folder (no bDeviceClass) and a malformed devnum → null.
    try tmp.dir.createDirPath(io, "usb1");
    try testing.expect((try buildUsbDevice(io, a, try std.Io.Dir.path.join(a, &.{ root, "usb1" }), null)) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "1-2/devnum", .data = "x\n" });
    try testing.expect((try buildUsbDevice(io, a, try std.Io.Dir.path.join(a, &.{ root, "1-2" }), null)) == null);
}

test "video entries sort by device index, then name" {
    var entries = [_]VideoEntry{
        .{ .name = "video10", .dev = .null },
        .{ .name = "video2", .dev = .null },
        .{ .name = "v4l-subdev0", .dev = .null },
        .{ .name = "video0", .dev = .null },
    };
    std.mem.sort(VideoEntry, &entries, {}, VideoEntry.lessThan);
    for ([_][]const u8{ "v4l-subdev0", "video0", "video2", "video10" }, entries) |want, got| {
        try testing.expectEqualStrings(want, got.name);
    }
    try testing.expectEqual(@as(i64, -1), videoIndex("vid"));
}

test "fuzz videoIndex: arbitrary device names" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = smith.valueRangeAtMostWithHash(u8, 0, buf.len, 1);
            _ = videoIndex(buf[0..n]);
        }
    }.run, .{});
}

// ---- parseIpAddrJson ----

test "parseIpAddrJson: UP ethernet + CAN interfaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const txt =
        \\[
        \\ {"ifname":"lo","link_type":"loopback","operstate":"UNKNOWN","address":"00:00:00:00:00:00","addr_info":[]},
        \\ {"ifname":"eth0","link_type":"ether","operstate":"UP","address":"aa:bb:cc:dd:ee:ff",
        \\  "addr_info":[{"family":"inet","local":"192.168.1.5","scope":"global"},{"family":"inet6","local":"fe80::1","scope":"link"}]},
        \\ {"ifname":"wlan0","link_type":"ether","operstate":"DOWN","address":"11:22:33:44:55:66","addr_info":[]},
        \\ {"ifname":"can0","link_type":"can","operstate":"UP","txqlen":10,
        \\  "linkinfo":{"info_kind":"can","info_data":{"bittiming":{"bitrate":500000},"bittiming_const":{"name":"mcp251xfd"}}}}
        \\]
    ;
    const r = parseIpAddrJson(a, txt);
    const net = r.network.object;
    // Only the UP ethernet link is present (lo/loopback + DOWN wlan0 excluded).
    try testing.expectEqual(@as(usize, 1), net.count());
    const eth0 = net.get("eth0").?.object;
    try testing.expectEqualStrings("aa:bb:cc:dd:ee:ff", eth0.get("mac_address").?.string);
    const ips = eth0.get("ip_addresses").?.array;
    try testing.expectEqual(@as(usize, 2), ips.items.len);
    try testing.expectEqualStrings("ipv4", ips.items[0].object.get("family").?.string);
    try testing.expectEqualStrings("192.168.1.5", ips.items[0].object.get("address").?.string);
    try testing.expectEqual(false, ips.items[0].object.get("is_link_local").?.bool);
    try testing.expectEqualStrings("ipv6", ips.items[1].object.get("family").?.string);
    try testing.expectEqual(true, ips.items[1].object.get("is_link_local").?.bool); // fe80::

    const can = r.canbus.object;
    try testing.expectEqual(@as(usize, 1), can.count());
    const can0 = can.get("can0").?.object;
    try testing.expectEqual(@as(i64, 10), can0.get("tx_queue_len").?.integer);
    try testing.expectEqual(@as(i64, 500000), can0.get("bitrate").?.integer);
    try testing.expectEqualStrings("mcp251xfd", can0.get("driver").?.string);
}

test "buildNetworkInfo uses /usr/sbin/ip when ip is not on PATH" {
    const Mock = struct {
        fn run(_: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            if (argv.len > 0 and std.mem.eql(u8, argv[0], "/usr/sbin/ip")) {
                const out = try gpa.dupe(u8,
                    \\[{"ifname":"wlan0","link_type":"ether","operstate":"UP","address":"dc:84:03:6d:ea:6a","addr_info":[{"family":"inet","local":"192.168.0.150","scope":"global"}]}]
                );
                return .{ .stdout = out, .stderr = &.{} };
            }
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var dummy: u8 = 0;
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    c.setRunCmdFn(Mock.run, @ptrCast(&dummy));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const net = buildNetworkInfo(&c, arena.allocator());
    try testing.expectEqual(@as(usize, 1), net.network.object.count());
    const wlan0 = net.network.object.get("wlan0").?.object;
    try testing.expectEqualStrings("dc:84:03:6d:ea:6a", wlan0.get("mac_address").?.string);
    const ips = wlan0.get("ip_addresses").?.array;
    try testing.expectEqual(@as(usize, 1), ips.items.len);
    try testing.expectEqualStrings("ipv4", ips.items[0].object.get("family").?.string);
    try testing.expectEqualStrings("192.168.0.150", ips.items[0].object.get("address").?.string);
    try testing.expectEqual(false, ips.items[0].object.get("is_link_local").?.bool);
}

test "parseIpAddrJson: garbage/empty yields empty maps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), parseIpAddrJson(a, "").network.object.count());
    try testing.expectEqual(@as(usize, 0), parseIpAddrJson(a, "not json").network.object.count());
    try testing.expectEqual(@as(usize, 0), parseIpAddrJson(a, "{}").canbus.object.count());
}

test "fuzz parseIpAddrJson: arbitrary input never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [96]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = parseIpAddrJson(a, &buf);
        }
    }.run, .{});
}

// ---- parseSchedContainer ----

test "parseSchedContainer: pid1 init/systemd yields none" {
    try testing.expectEqualStrings("none", parseSchedContainer("systemd (1, #threads: 1)", false).virt_type);
    try testing.expectEqualStrings("none", parseSchedContainer("init (1, #threads: 1)", true).virt_type);
    try testing.expectEqualStrings("none", parseSchedContainer("", true).virt_type);
}

test "parseSchedContainer: non-init pid1 is a container; dockerenv refines to docker" {
    const lxc = parseSchedContainer("bash (1, #threads: 1)", false);
    try testing.expectEqualStrings("container", lxc.virt_type);
    try testing.expectEqualStrings("lxc", lxc.virt_identifier);
    const docker = parseSchedContainer("sh (1, #threads: 1)", true);
    try testing.expectEqualStrings("container", docker.virt_type);
    try testing.expectEqualStrings("docker", docker.virt_identifier);
}

test "fuzz parseSchedContainer: arbitrary first line never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [48]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const has_dockerenv = smith.valueWithHash(bool, 1);
            const r = parseSchedContainer(&buf, has_dockerenv);
            const ok = std.mem.eql(u8, r.virt_type, "none") or std.mem.eql(u8, r.virt_type, "container");
            try testing.expect(ok);
        }
    }.run, .{});
}

// ---- parseCpuStat ----

test "parseCpuStat: busy percent covers only the time since the previous sample" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prev: std.ArrayList(CpuSample) = .empty;
    defer prev.deinit(testing.allocator);
    // cpu: user nice system idle iowait irq softirq ...
    const first = try parseCpuStat(a, "cpu  100 0 50 850 0 0 0 0\ncpu1 10 0 5 85 0 0 0\nintr 999\n", testing.allocator, &prev);
    try testing.expectEqual(@as(usize, 0), first.object.count());
    // cpu: 200 more ticks, 150 idle. cpu1: 100 more, 100 idle. cpu0 came online.
    const v = try parseCpuStat(a, "cpu  140 0 60 1000 0 0 0 0\ncpu0 1 0 0 9\ncpu1 10 0 5 185 0 0 0\nintr 999\n", testing.allocator, &prev);
    try testing.expectEqual(@as(usize, 2), v.object.count());
    try testing.expectEqual(@as(f64, 25.0), v.object.get("cpu").?.float);
    try testing.expectEqual(@as(f64, 0.0), v.object.get("cpu1").?.float);
    // A stepped-back idle count and unchanged rows neither wrap nor divide by zero.
    const w = try parseCpuStat(a, "cpu  340 0 60 900 0 0 0 0\ncpu0 1 0 0 9\n", testing.allocator, &prev);
    try testing.expectEqual(@as(f64, 100.0), w.object.get("cpu").?.float);
    try testing.expect(w.object.get("cpu0") == null);
}

test "parseCpuStat: exact percent ties round half-even" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prev: std.ArrayList(CpuSample) = .empty;
    defer prev.deinit(testing.allocator);
    _ = try parseCpuStat(a, "cpu  1 0 0 1 0 0 0 0\n", testing.allocator, &prev);
    // used=1, total=800 -> 0.125% -> 0.12 (half-even), not 0.13.
    const v = try parseCpuStat(a, "cpu  2 0 0 800 0 0 0 0\n", testing.allocator, &prev);
    try testing.expectEqual(@as(f64, 0.12), v.object.get("cpu").?.float);
}

test "parseCpuStat: garbage safe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prev: std.ArrayList(CpuSample) = .empty;
    defer prev.deinit(testing.allocator);
    for (0..2) |_| {
        const v = try parseCpuStat(a, "cpu garbage tokens here\ncpu\ncpufreq 1 2 3 4\ncpu99999999999999999999 1 1 1 1\ncpu8192 1 1 1 1\n", testing.allocator, &prev);
        try testing.expectEqual(@as(usize, 0), v.object.count());
    }
    try testing.expectEqual(@as(usize, 0), prev.items.len);
}

// ---- parseSystemMemory ----

test "parseSystemMemory: total/available/used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parseSystemMemory(a, "MemTotal: 1000 kB\nMemAvailable: 400 kB\n");
    try testing.expectEqual(@as(i64, 1000), v.object.get("total").?.integer);
    try testing.expectEqual(@as(i64, 400), v.object.get("available").?.integer);
    try testing.expectEqual(@as(i64, 600), v.object.get("used").?.integer);
}

test "parseSystemMemory: missing available omits used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parseSystemMemory(a, "MemTotal: 1000 kB\n");
    try testing.expectEqual(@as(i64, 1000), v.object.get("total").?.integer);
    try testing.expect(v.object.get("used") == null);
}

test "parseSystemMemory: available above total clamps used to zero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parseSystemMemory(a, "MemTotal: 100 kB\nMemAvailable: 400 kB\n");
    try testing.expectEqual(@as(i64, 0), v.object.get("used").?.integer);
}

// ---- parseNetDev ----

test "parseNetDev: parses device rows, skips headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const txt =
        \\Inter-|   Receive
        \\ face |bytes    packets errs drop fifo frame compressed multicast|bytes packets
        \\    lo: 1142450583 2033434 0 0 0 0 0 0 1142450583 2033434 0 0 0 0 0 0
    ;
    const v = try parseNetDev(a, txt);
    const lo = v.object.get("lo").?.object;
    try testing.expectEqual(@as(i64, 1142450583), lo.get("rx_bytes").?.integer);
    try testing.expectEqual(@as(i64, 1142450583), lo.get("tx_bytes").?.integer);
    try testing.expectEqual(@as(i64, 2033434), lo.get("rx_packets").?.integer);
    // parseNetDev seeds bandwidth at 0.0 (filled later by delta); a stray
    // non-float or missing key would break that later overwrite.
    try testing.expectEqual(@as(f64, 0.0), lo.get("bandwidth").?.float);
}

test "parseNetDev: garbage safe (no crash, empty)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try parseNetDev(a, "eth0: not enough fields\nrandom\n");
    try testing.expectEqual(@as(usize, 0), v.object.count());
}

// ---- computeBandwidth ----

test "computeBandwidth: bytes/sec delta, guards reset and zero interval" {
    try testing.expectEqual(@as(f64, 1000.0), computeBandwidth(1000, 2000, 1.0));
    try testing.expectEqual(@as(f64, 500.0), computeBandwidth(0, 1000, 2.0));
    try testing.expectEqual(@as(f64, 333.33), computeBandwidth(0, 1000, 3.0));
    try testing.expectEqual(@as(f64, 0.0), computeBandwidth(2000, 1000, 1.0)); // counter reset
    try testing.expectEqual(@as(f64, 0.0), computeBandwidth(1000, 2000, 0.0)); // zero interval
    try testing.expectEqual(@as(f64, 0.0), computeBandwidth(1000, 2000, -1.0)); // negative interval
}

test "fuzz computeBandwidth: never crashes, never negative" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const prev = smith.valueWithHash(u64, 0);
            const cur = smith.valueWithHash(u64, 1);
            const dt: f64 = @floatFromInt(smith.valueRangeAtMostWithHash(u32, 0, 1_000_000, 2));
            const bw = computeBandwidth(prev, cur, dt);
            try testing.expect(bw >= 0.0);
        }
    }.run, .{});
}

// ---- applyBandwidth ----

test "applyBandwidth: zero on first sight, real delta on second tick" {
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const t1 =
        \\eth0: 1000 0 0 0 0 0 0 0 500 0 0 0 0 0 0 0
    ;
    const n1 = try parseNetDev(a, t1);
    applyBandwidth(&c.net_prev, n1, 10.0);
    // First sighting: no baseline → bandwidth stays 0.
    try testing.expectEqual(@as(f64, 0.0), n1.object.get("eth0").?.object.get("bandwidth").?.float);

    // Second tick 2s later: rx+tx grew 1500→4500 → 3000 bytes / 2s = 1500 B/s.
    const t2 =
        \\eth0: 3000 0 0 0 0 0 0 0 1500 0 0 0 0 0 0 0
    ;
    const n2 = try parseNetDev(a, t2);
    applyBandwidth(&c.net_prev, n2, 12.0);
    try testing.expectEqual(@as(f64, 1500.0), n2.object.get("eth0").?.object.get("bandwidth").?.float);
}

test "applyBandwidth: a new interface takes the slot of one that disappeared" {
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const row = "{s}: {d} 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n";
    for (0..max_net_ifaces) |i| {
        const name = try a.print("veth{d}", .{i});
        applyBandwidth(&c.net_prev, try parseNetDev(a, try a.print(row, .{ name, 100 })), @floatFromInt(i + 1));
    }
    applyBandwidth(&c.net_prev, try parseNetDev(a, try a.print(row, .{ "wlan0", 100 })), 20.0);
    const net = try parseNetDev(a, try a.print(row, .{ "wlan0", 300 }));
    applyBandwidth(&c.net_prev, net, 21.0);
    try testing.expectEqual(@as(f64, 200.0), net.object.get("wlan0").?.object.get("bandwidth").?.float);
    // Only the interface seen longest ago lost its sample.
    const kept = try parseNetDev(a, try a.print(row, .{ "veth1", 290 }));
    applyBandwidth(&c.net_prev, kept, 21.0);
    try testing.expectEqual(@as(f64, 10.0), kept.object.get("veth1").?.object.get("bandwidth").?.float);
}

test "parseProcMem: page-size math, negative and overflow saturate" {
    const kib = @divTrunc(@as(i64, @intCast(std.heap.pageSize())), 1024);
    try testing.expectEqual(4 * kib, parseProcMem("100 4 0"));
    try testing.expectEqual(@as(i64, 0), parseProcMem("100 -4 0"));
    try testing.expectEqual(@as(i64, 0), parseProcMem("bad"));
    try testing.expectEqual(std.math.maxInt(i64), parseProcMem("0 9223372036854775807 0"));
}

test "applyBandwidth: rx+tx at i64 max saturates instead of overflowing" {
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t =
        \\eth0: 9223372036854775807 0 0 0 0 0 0 0 9223372036854775807 0 0 0 0 0 0 0
    ;
    const n = try parseNetDev(a, t);
    applyBandwidth(&c.net_prev, n, 10.0);
    applyBandwidth(&c.net_prev, n, 11.0);
    const bw = n.object.get("eth0").?.object.get("bandwidth").?.float;
    // Saturating u64 total is identical on both ticks, so delta is exactly 0;
    // a non-saturating i64 sum would overflow/panic (Debug) or wrap negative.
    try testing.expectEqual(@as(f64, 0.0), bw);
}

test "fuzz applyBandwidth: arbitrary net objects never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
            defer c.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var raw: [64]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            const net = parseNetDev(a, &raw) catch return;
            applyBandwidth(&c.net_prev, net, 1.0);
            applyBandwidth(&c.net_prev, net, 2.0);
        }
    }.run, .{});
}

// ---- parseCpuTemp ----

test "parseCpuTemp: millidegrees to degrees" {
    try testing.expectEqual(@as(f64, 42.5), parseCpuTemp("42500\n").?);
    try testing.expect(parseCpuTemp("") == null);
    try testing.expect(parseCpuTemp("notanumber") == null);
}

// ---- isServiceAllowed ----

test "isServiceAllowed: defaults and moonraker/klipper patterns" {
    try testing.expect(isServiceAllowed("klipper"));
    try testing.expect(isServiceAllowed("crowsnest"));
    try testing.expect(isServiceAllowed("moonraker"));
    try testing.expect(isServiceAllowed("moonraker_1"));
    try testing.expect(isServiceAllowed("klipper-2"));
    try testing.expect(isServiceAllowed("moonraker2"));
    // `re.match` anchors only the start of the name.
    try testing.expect(isServiceAllowed("moonraker_foo"));
    try testing.expect(isServiceAllowed("klipper_mcu2"));
    try testing.expect(!isServiceAllowed("sshd"));
    try testing.expect(!isServiceAllowed("my-klipper"));
    // phobos component names are not services.
    try testing.expect(!isServiceAllowed("history"));
    try testing.expect(!isServiceAllowed("mqtt"));
    try testing.expect(!isServiceAllowed(""));
}

// ---- userForUid ----

test "userForUid: resolves name from passwd text" {
    const txt = "root:x:0:0:root:/root:/bin/bash\nmaci:x:1000:1000::/home/maci:/bin/zsh\n";
    try testing.expectEqualStrings("root", userForUid(txt, 0).?);
    try testing.expectEqualStrings("maci", userForUid(txt, 1000).?);
    try testing.expect(userForUid(txt, 4242) == null);
    try testing.expect(userForUid("garbage\nno colons", 0) == null);
    try testing.expect(userForUid("", 0) == null);
}

// ---- handlers (unit, io=null → empty/default shapes) ----

test "handleSystemInfo: full shape present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    const r = try handleSystemInfo(@ptrCast(&c), .null, a);
    const si = r.object.get("system_info").?.object;
    for ([_][]const u8{ "cpu_info", "sd_info", "distribution", "virtualization", "network", "canbus", "python", "available_services", "service_state", "instance_ids", "provider" }) |k| {
        try testing.expect(si.get(k) != null);
    }
    // io == null defaults: presence-only checks would pass with swapped or
    // garbage values (e.g. count="moonraker"). Pin the documented defaults.
    const cpu = si.get("cpu_info").?.object;
    try testing.expectEqual(@as(i64, 1), cpu.get("cpu_count").?.integer);
    try testing.expectEqualStrings("", cpu.get("cpu_desc").?.string);
    try testing.expectEqualStrings("", cpu.get("serial_number").?.string);
    try testing.expect(si.get("sd_info").? == .object);
    try testing.expectEqual(@as(usize, 0), si.get("sd_info").?.object.count());
    try testing.expectEqualStrings("klipper", si.get("instance_ids").?.object.get("klipper").?.string);
    try testing.expectEqualStrings("moonraker", si.get("instance_ids").?.object.get("moonraker").?.string);
    try testing.expectEqualStrings("systemd_dbus", si.get("provider").?.string);
    const distro = si.get("distribution").?.object;
    try testing.expectEqualStrings("", distro.get("name").?.string);
    try testing.expectEqualStrings("", distro.get("id").?.string);
}

test "handleProcStats: full shape present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    const r = try handleProcStats(@ptrCast(&c), .null, a);
    const o = r.object;
    for ([_][]const u8{ "moonraker_stats", "throttled_state", "cpu_temp", "network", "system_cpu_usage", "system_uptime", "system_memory", "websocket_connections" }) |k| {
        try testing.expect(o.get(k) != null);
    }
    // io == null: pin the zeroed-sample fallback and empty shapes, not just
    // key presence (a garbage sample would pass presence checks).
    try testing.expectEqual(@as(usize, 1), o.get("moonraker_stats").?.array.items.len);
    const sample = o.get("moonraker_stats").?.array.items[0].object;
    try testing.expectEqual(@as(f64, 0), sample.get("time").?.float);
    try testing.expectEqual(@as(f64, 0), sample.get("cpu_usage").?.float);
    try testing.expectEqual(@as(i64, 0), sample.get("memory").?.integer);
    try testing.expectEqualStrings("kB", sample.get("mem_units").?.string);
    try testing.expect(o.get("throttled_state").? == .null);
    try testing.expect(o.get("cpu_temp").? == .null);
    try testing.expectEqual(@as(usize, 0), o.get("network").?.object.count());
    try testing.expectEqual(@as(usize, 0), o.get("system_cpu_usage").?.object.count());
    try testing.expectEqual(@as(usize, 0), o.get("system_memory").?.object.count());
    try testing.expectEqual(@as(i64, 0), o.get("websocket_connections").?.integer);
}

/// A bus with one connected client whose frames are captured.
const FrameCapture = struct {
    core: Core = .init(),
    conns: @import("../server/connections.zig").Connections = undefined,
    bus: NotifyBus = undefined,
    frames: std.ArrayList([]u8) = .empty,

    fn init(self: *FrameCapture) void {
        self.conns = .init(testing.allocator, &self.core);
        self.bus = .init(&self.core, &self.conns);
    }

    fn connect(self: *FrameCapture) !void {
        self.conns.attachWriter(testing.io, try self.conns.add(testing.io, false), self, write);
    }

    fn deinit(self: *FrameCapture) void {
        for (self.frames.items) |frame| testing.allocator.free(frame);
        self.frames.deinit(testing.allocator);
        self.conns.deinit(testing.io);
    }

    fn write(raw: *anyopaque, bytes: []const u8) !void {
        const self: *FrameCapture = @ptrCast(@alignCast(raw));
        const copy = try testing.allocator.dupe(u8, bytes);
        errdefer testing.allocator.free(copy);
        try self.frames.append(testing.allocator, copy);
    }
};

test "proc_stat notification carries one sample object, and idle ticks read no host files" {
    var capture: FrameCapture = .{};
    capture.init();
    defer capture.deinit();
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = testing.io, .core = &capture.core, .bus = &capture.bus, .conns = &capture.conns };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try emitProcStatUpdate(&ctx, testing.io);
    try testing.expectEqual(@as(usize, 1), ctx.moonraker_stats_count);
    try testing.expect(ctx.host_stats == null);

    try capture.connect();
    try emitProcStatUpdate(&ctx, testing.io);
    try testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    const frame = try std.json.parseFromSliceLeaky(std.json.Value, a, capture.frames.items[0], .{});
    try testing.expectEqualStrings(notify.names.proc_stat_update, frame.object.get("method").?.string);
    const event = frame.object.get("params").?.array.items[0].object;
    // The golden capture's notify_proc_stat_update keys.
    for ([_][]const u8{ "cpu_temp", "moonraker_stats", "network", "system_cpu_usage", "system_memory", "websocket_connections" }) |key| {
        try testing.expect(event.contains(key));
    }
    try testing.expectEqual(@as(usize, 6), event.count());
    try testing.expectEqualStrings("kB", event.get("moonraker_stats").?.object.get("mem_units").?.string);
    try testing.expectEqual(@as(i64, 1), event.get("websocket_connections").?.integer);

    // The GET right after reuses that reading and returns the whole queue.
    const taken = ctx.host_stats.?.time;
    const get = (try handleProcStats(&ctx, .null, a)).object;
    try testing.expectEqual(taken, ctx.host_stats.?.time);
    try testing.expectEqual(@as(usize, 2), get.get("moonraker_stats").?.array.items.len);
    try testing.expectEqual(event.get("network").?.object.count(), get.get("network").?.object.count());
}

test "moonraker_stats keeps the newest samples in order after the ring wraps" {
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const len = MachineCtx.moonraker_stats_len;
    for (0..len + 5) |i| {
        pushMoonrakerSample(&ctx, testing.io, .{ .memory = @intCast(i) });
        const items = (try buildMoonrakerStats(&ctx, arena.allocator())).array.items;
        try testing.expectEqual(@min(i + 1, len), items.len);
        for (items, i + 1 - items.len..) |item, want| try testing.expectEqual(@as(i64, @intCast(want)), item.object.get("memory").?.integer);
    }
}

test "cpuTempPath: a known CPU driver wins over the thermal zone" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "hwmon0");
    try tmp.dir.createDirPath(io, "hwmon1");
    try tmp.dir.writeFile(io, .{ .sub_path = "hwmon0/name", .data = "nvme\n" });
    const zone = try cpuTempPath(testing.allocator, io, root);
    defer testing.allocator.free(zone);
    try testing.expectEqualStrings(TEMPERATURE_PATH, zone);
    try tmp.dir.writeFile(io, .{ .sub_path = "hwmon1/name", .data = "cpu_thermal\n" });
    const node = try cpuTempPath(testing.allocator, io, root);
    defer testing.allocator.free(node);
    try testing.expect(std.mem.endsWith(u8, node, "/hwmon1/temp1_input"));
}

test "fuzz cpuTempPath: arbitrary driver names keep the thermal zone" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var bytes: [48]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const n = smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1);
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(testing.io, "hwmon0");
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "hwmon0/name", .data = bytes[0..n] });
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(root);
            const path = try cpuTempPath(testing.allocator, testing.io, root);
            defer testing.allocator.free(path);
            try testing.expect(std.mem.eql(u8, path, TEMPERATURE_PATH) or std.mem.endsWith(u8, path, "/hwmon0/temp1_input"));
        }
    }.run, .{});
}

test "service polling spawns nothing without clients and drops the cached system_info" {
    const Mock = struct {
        calls: usize = 0,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, _: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .stdout = try alloc.dupe(u8, "klipper RUNNING pid 1\n"), .stderr = &.{} };
        }
    };
    var mock: Mock = .{};
    var capture: FrameCapture = .{};
    capture.init();
    defer capture.deinit();
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = testing.io, .core = &capture.core, .bus = &capture.bus, .provider_name = "supervisord_cli" };
    defer ctx.deinit();
    ctx.setRunCmdFn(Mock.run, &mock);
    ctx.system_info_cache = .null;
    pollServicesForClients(&ctx, testing.io);
    try testing.expectEqual(@as(usize, 0), mock.calls);
    try testing.expect(ctx.system_info_cache == null);
    try capture.connect();
    pollServicesForClients(&ctx, testing.io);
    try testing.expect(mock.calls != 0);
    try testing.expectEqual(@as(usize, 1), capture.frames.items.len);
}

test "system_info: the address probe runs without Core and is repeated once the cache is old" {
    const Mock = struct {
        core: *Core,
        probes: usize = 0,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.core.mutex.tryLock()) return error.CoreWasHeld;
            self.core.unlock(testing.io);
            if (!std.mem.eql(u8, argv[0], "ip")) return error.CommandFailed;
            self.probes += 1;
            const out = if (self.probes == 1) "[]" else
                \\[{"ifname":"wlan0","link_type":"ether","operstate":"UP","address":"aa:bb:cc:dd:ee:ff","addr_info":[{"family":"inet","local":"192.0.2.7","scope":"global"}]}]
            ;
            return .{ .stdout = try alloc.dupe(u8, out), .stderr = &.{} };
        }
    };
    var core = Core.init();
    var mock: Mock = .{ .core = &core };
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = testing.io, .core = &core, .provider_name = "simple" };
    defer ctx.deinit();
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    core.lock(testing.io);
    defer core.unlock(testing.io);
    // The first request comes before the network is up.
    for (0..2) |_| {
        const info = (try handleSystemInfo(&ctx, .null, a)).object.get("system_info").?.object;
        try testing.expectEqual(@as(usize, 0), info.get("network").?.object.count());
    }
    try testing.expectEqual(@as(usize, 1), mock.probes);
    ctx.system_info_time -= system_info_max_age_s;
    const info = (try handleSystemInfo(&ctx, .null, a)).object.get("system_info").?.object;
    try testing.expect(info.get("network").?.object.contains("wlan0"));
}

// AGENT: NEVER implement this test for real. machine.reboot and
// machine.shutdown stay no-ops that return "ok". Running systemctl reboot,
// systemctl poweroff, shutdown, reboot, or poweroff halts the machine that
// runs the tests. Do not add a flag, a provider, or a real path behind the
// stub. A skipped or no-op assertion is the correct result.
test "handleReboot/handleShutdown: ack ok (io null)" {
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ok", (try handleReboot(@ptrCast(&c), .null, a)).string);
    try testing.expectEqualStrings("ok", (try handleShutdown(@ptrCast(&c), .null, a)).string);
}

test "service restart: keyed replay runs the command once" {
    const Counter = struct {
        starts: usize = 0,
        stops: usize = 0,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, argv[0], "systemctl")) {
                if (argv.len > 1 and std.mem.eql(u8, argv[1], "restart")) self.starts += 1;
                if (argv.len > 1 and std.mem.eql(u8, argv[1], "stop")) self.stops += 1;
                if (argv.len > 1 and std.mem.eql(u8, argv[1], "show")) return .{ .stdout = try alloc.dupe(u8, "active\nrunning\n"), .stderr = &.{} };
                if (argv.len > 1 and std.mem.eql(u8, argv[1], "list-units")) return .{ .stdout = try alloc.dupe(u8, "klipper.service loaded active running\n"), .stderr = &.{} };
            }
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var counter: Counter = .{};
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .provider_name = "systemd_cli" };
    defer c.deinit();
    c.setRunCmdFn(Counter.run, &counter);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const keyed = "{\"service\":\"klipper\",\"_idempotency_key\":\"svc-key-1\"}";
    _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, keyed), a);
    _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, keyed), a);
    try testing.expectEqual(@as(usize, 1), counter.starts);
    // Different key = new logical operation.
    _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\",\"_idempotency_key\":\"svc-key-2\"}"), a);
    try testing.expectEqual(@as(usize, 2), counter.starts);
    // Keyless calls stay unguarded.
    _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqual(@as(usize, 3), counter.starts);
    // Same key, different action = different operation.
    _ = try handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\",\"_idempotency_key\":\"svc-key-1\"}"), a);
    try testing.expectEqual(@as(usize, 1), counter.stops);
}

test "service handlers: start/stop/restart update state; disallowed names refused" {
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // start: should set active/running
    const ok = try handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqualStrings("ok", ok.string);
    try testing.expect(c.services.get("klipper") != null);
    try testing.expectEqualStrings("active", c.services.get("klipper").?.active_state);
    try testing.expectEqualStrings("running", c.services.get("klipper").?.sub_state);

    // stop: should set inactive/dead
    _ = try handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqualStrings("inactive", c.services.get("klipper").?.active_state);
    try testing.expectEqualStrings("dead", c.services.get("klipper").?.sub_state);

    // restart: should set active/running
    _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqualStrings("active", c.services.get("klipper").?.active_state);
    try testing.expectEqualStrings("running", c.services.get("klipper").?.sub_state);

    // disallowed service
    try testing.expectError(error.ServiceNotAllowed, handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"sshd\"}"), a));
    try testing.expectError(error.ServiceNotAllowed, handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"sshd\"}"), a));
    try testing.expectError(error.ServiceNotAllowed, handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"sshd\"}"), a));

    // missing param
    try testing.expectError(error.InvalidParams, handleServiceStart(@ptrCast(&c), .null, a));
    try testing.expectError(error.InvalidParams, handleServiceStop(@ptrCast(&c), .null, a));
    try testing.expectError(error.InvalidParams, handleServiceRestart(@ptrCast(&c), .null, a));

    // The server's own unit can only be restarted.
    try testing.expectError(error.ServiceNotAllowed, handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"moonraker\"}"), a));
    try testing.expectError(error.ServiceNotAllowed, handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"moonraker\"}"), a));
    try testing.expectEqualStrings("ok", (try handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"moonraker\"}"), a)).string);

    // A phobos component name is not a systemd unit to restart.
    try testing.expectError(error.ServiceNotAllowed, handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"history\"}"), a));
    try testing.expect(c.services.get("history") == null);
}

test "refreshServiceStates: argv and reply blocks pair in sorted order (DST)" {
    // systemctl show returns one block per argv service, positionally.
    // Pairing those blocks to hash-ordered map entries would assign each
    // service another's state run-to-run; the mock replies in argv order
    // with a distinct state per slot so a mis-pairing is caught exactly.
    const Runner = struct {
        argv_log: std.ArrayList([]const u8) = .empty,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, argv[0], "systemctl") and argv.len > 1 and std.mem.eql(u8, argv[1], "list-units")) {
                return .{ .stdout = try alloc.dupe(u8, "moonraker.service loaded active running\nklipper.service loaded active running\ncrowsnest.service loaded active running\n"), .stderr = &.{} };
            }
            // systemctl show -p ActiveState,SubState --value <names...>
            try testing.expectEqualStrings("show", argv[1]);
            for (argv[5..]) |name| try self.argv_log.append(alloc, try alloc.dupe(u8, name));
            // Slot 0 active/running, slot 1 inactive/dead, slot 2 failed/failed.
            const states = [_][]const u8{ "active\nrunning\n", "inactive\ndead\n", "failed\nfailed\n" };
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (argv[5..], 0..) |_, i| {
                if (i > 0) try out.appendSlice(alloc, "\n");
                try out.appendSlice(alloc, states[i]);
            }
            return .{ .stdout = try out.toOwnedSlice(alloc), .stderr = &.{} };
        }
    };
    var runner: Runner = .{};
    defer {
        for (runner.argv_log.items) |name| testing.allocator.free(name);
        runner.argv_log.deinit(testing.allocator);
    }
    var c: MachineCtx = .{ .gpa = testing.allocator, .clock_io = testing.io, .provider_name = "systemd_cli" };
    defer c.deinit();
    c.setRunCmdFn(Runner.run, &runner);
    try c.pollServices(testing.allocator);
    const want_names = [_][]const u8{ "crowsnest", "klipper", "moonraker" };
    const want_states = [_][2][]const u8{ .{ "active", "running" }, .{ "inactive", "dead" }, .{ "failed", "failed" } };
    try testing.expectEqual(want_names.len, runner.argv_log.items.len);
    for (want_names, runner.argv_log.items) |want, got| try testing.expectEqualStrings(want, got);
    for (want_names, want_states) |name, want| {
        const entry = c.services.get(name).?;
        try testing.expectEqualStrings(want[0], entry.active_state);
        try testing.expectEqualStrings(want[1], entry.sub_state);
    }
    // Paired assertions: every argv name is a known service and every
    // known service was queried exactly once.
    try testing.expectEqual(want_names.len, c.services.count());
}

test "runCmd: delegates to mock when set, returns empty when no io" {
    const MockCtx = struct {
        captured_argv: ?[]const []const u8 = null,
        fn runCmd(ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.captured_argv = argv;
            const out = try gpa.dupe(u8, "mock_stdout");
            return .{ .stdout = out, .stderr = &.{} };
        }
    };
    var mock = MockCtx{};
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();

    // Without mock and without io → returns empty.
    {
        const r = try c.runCmd(testing.allocator, &.{ "echo", "hello" }, cmd_timeout_s);
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        try testing.expectEqualStrings("", r.stdout);
        try testing.expectEqualStrings("", r.stderr);
    }

    // With mock → delegates.
    c.setRunCmdFn(MockCtx.runCmd, @ptrCast(&mock));
    {
        const r = try c.runCmd(testing.allocator, &.{ "systemctl", "show", "-p", "ActiveState", "--value", "klipper" }, cmd_timeout_s);
        defer testing.allocator.free(r.stdout);
        defer testing.allocator.free(r.stderr);
        try testing.expectEqualStrings("mock_stdout", r.stdout);
        try testing.expectEqualStrings("", r.stderr);
        try testing.expect(mock.captured_argv != null);
        try testing.expectEqual(@as(usize, 6), mock.captured_argv.?.len);
        try testing.expectEqualStrings("systemctl", mock.captured_argv.?[0]);
    }
}

test "providerKind + supervisorState parsing" {
    try testing.expectEqual(Provider.systemd, providerKind("systemd_dbus"));
    try testing.expectEqual(Provider.systemd, providerKind("systemd_cli"));
    try testing.expectEqual(Provider.systemd, providerKind("anything_else"));
    try testing.expectEqual(null, parseProvider("anything_else"));
    try testing.expectEqual(Provider.systemd, parseProvider("systemd_dbus").?);
    try testing.expectEqual(Provider.supervisord, providerKind("supervisord_cli"));
    try testing.expectEqual(Provider.simple, providerKind("simple"));
    try testing.expectEqual(Provider.none, providerKind("none"));
    // CRLF line endings must not poison systemctl state lookup: "active\r"
    // is not a known state and would silently degrade to "unknown".
    try testing.expectEqualStrings("active", MachineCtx.internState(trimCr("active\r")));
    try testing.expectEqualStrings("running", MachineCtx.internState(trimCr("running\r")));
    try testing.expectEqualStrings("unknown", MachineCtx.internState("bogus"));
    // A stopping or restarting service reports these between polls.
    for ([_][]const u8{ "stop-sigterm", "start-post", "final-sigkill", "auto-restart-queued" }) |state| try testing.expectEqualStrings(state, MachineCtx.internState(state));
    const run = supervisorState("klipper                          RUNNING   pid 1, uptime 0:00:05");
    try testing.expectEqualStrings("active", run[0]);
    try testing.expectEqualStrings("running", run[1]);
    const stop = supervisorState("klipper STOPPED");
    try testing.expectEqualStrings("inactive", stop[0]);
    try testing.expectEqualStrings("stopped", stop[1]);
    for ([_][]const u8{ "STARTING", "BACKOFF", "EXITED", "FATAL", "UNKNOWN" }, [_][]const u8{ "starting", "backoff", "exited", "fatal", "unknown" }) |input, sub| {
        var buf: [64]u8 = undefined;
        const state = supervisorState(try std.mem.print(&buf, "klipper {s}", .{input}));
        try testing.expectEqualStrings("inactive", state[0]);
        try testing.expectEqualStrings(sub, state[1]);
    }
    const stopping = supervisorState("klipper STOPPING");
    try testing.expectEqualStrings("deactivating", stopping[0]);
    try testing.expectEqualStrings("stopping", stopping[1]);
    const unk = supervisorState("");
    try testing.expectEqualStrings("unknown", unk[0]);
}

test "ServiceAction parse/name round-trip covers every variant" {
    inline for (std.meta.tags(ServiceAction)) |tag| {
        try testing.expectEqual(tag, ServiceAction.parse(tag.name()).?);
    }
    try testing.expectEqual(null, ServiceAction.parse("reload"));
    try testing.expectEqual(null, ServiceAction.parse(""));
}

test "fuzz ServiceAction parse: round-trips tag names, rejects others" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (ServiceAction.parse(&buf)) |tag| try testing.expectEqualStrings(&buf, tag.name());
        }
    }.run, .{});
}

test "fuzz supervisorState: arbitrary output never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = supervisorState(&buf);
            _ = providerKind(&buf);
        }
    }.run, .{});
}

test "service polling observes external changes and emits only changes with Core released for commands" {
    const Connections = @import("../server/connections.zig").Connections;
    const Capture = struct {
        frames: std.ArrayList([]u8) = .empty,
        fn write(raw: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const copy = try testing.allocator.dupe(u8, bytes);
            errdefer testing.allocator.free(copy);
            try self.frames.append(testing.allocator, copy);
        }
    };
    var core = Core.init();
    var conns = Connections.init(testing.allocator, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    const conn = try conns.add(testing.io, false);
    var capture: Capture = .{};
    defer {
        for (capture.frames.items) |frame| testing.allocator.free(frame);
        capture.frames.deinit(testing.allocator);
    }
    conns.attachWriter(testing.io, conn, &capture, Capture.write);
    const Mock = struct {
        core: *Core,
        status: []const u8 = "klipper RUNNING pid 1\n",
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, _: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.core.mutex.tryLock()) return error.CoreWasHeld;
            self.core.unlock(testing.io);
            return .{ .stdout = try alloc.dupe(u8, self.status), .stderr = &.{} };
        }
    };
    var mock = Mock{ .core = &core };
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = testing.io, .core = &core, .bus = &bus };
    defer ctx.deinit();
    try ctx.setProvider("supervisord_cli");
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try ctx.pollServices(arena.allocator());
    try testing.expectEqualStrings("running", ctx.services.get("klipper").?.sub_state);
    try testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    try ctx.pollServices(arena.allocator());
    try testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    mock.status = "klipper STOPPED Not started\n";
    ctx.system_info_cache = .null;
    try ctx.pollServices(arena.allocator());
    try testing.expect(ctx.system_info_cache == null);
    try testing.expectEqual(@as(usize, 2), capture.frames.items.len);
    const event = try std.json.parseFromSlice(std.json.Value, arena.allocator(), capture.frames.items[1], .{});
    try testing.expectEqualStrings(notify.names.service_state_changed, event.value.object.get("method").?.string);
    const params = event.value.object.get("params").?.array.items;
    try testing.expectEqual(@as(usize, 1), params.len);
    try testing.expectEqualStrings("stopped", params[0].object.get("klipper").?.object.get("sub_state").?.string);
    try ctx.serviceAction(arena.allocator(), .restart, "klipper");
    try testing.expectError(error.ServiceNotAllowed, ctx.serviceAction(arena.allocator(), .restart, "shutdown"));
}

test "fuzz service polling parses bounded provider replies without host commands" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [128]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const Mock = struct {
                text: []const u8,
                fn run(raw: *anyopaque, alloc: std.mem.Allocator, _: []const []const u8) !MachineCtx.RunCmdResult {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    return .{ .stdout = try alloc.dupe(u8, self.text), .stderr = &.{} };
                }
            };
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mock = Mock{ .text = &bytes };
            var ctx = testCtx(a);
            defer ctx.deinit();
            try ctx.setProvider(if (smith.valueWithHash(bool, 1)) "supervisord_cli" else "systemd_cli");
            if (smith.valueWithHash(bool, 2)) ctx.setSupervisordConfigPath(&bytes) catch |err| switch (err) {
                error.InvalidParams => {},
                else => return err,
            };
            ctx.services_discovered = true;
            try ctx.services.put(a, try a.dupe(u8, "klipper"), .active("unknown", "unknown"));
            ctx.setRunCmdFn(Mock.run, &mock);
            try ctx.pollServices(a);
            try testing.expectEqual(@as(usize, 1), ctx.services.count());
            try ctx.validateBoundService(a, "klipper");
            ctx.validateBoundService(a, &bytes) catch |err| switch (err) {
                error.ServiceNotAllowed, error.ServiceNotInstalled => {},
                else => return err,
            };
        }
    }.run, .{});
}

test "service polling retries discovery after a transient provider failure" {
    const Mock = struct {
        fail: bool = true,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail) return error.CommandFailed;
            return .{ .stdout = try alloc.dupe(u8, if (std.mem.eql(u8, argv[1], "list-units")) "klipper.service loaded active running\n" else "active\nrunning\n"), .stderr = &.{} };
        }
    };
    var mock: Mock = .{};
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try ctx.pollServices(arena.allocator());
    try testing.expect(!ctx.services_discovered);
    try testing.expectEqual(@as(usize, 0), ctx.services.count());
    mock.fail = false;
    try ctx.pollServices(arena.allocator());
    try testing.expect(ctx.services_discovered);
    try testing.expectEqualStrings("running", ctx.services.get("klipper").?.sub_state);
}

test "supervisord config path reaches discovery, actions and polling as one argument" {
    const Mock = struct {
        calls: usize = 0,
        running: bool = true,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expect(argv.len >= 4);
            try testing.expectEqualStrings("supervisorctl", argv[0]);
            try testing.expectEqualStrings("-c", argv[1]);
            try testing.expectEqualStrings("config with spaces; literal.conf", argv[2]);
            self.calls += 1;
            if (std.mem.eql(u8, argv[3], "stop")) self.running = false;
            return .{ .stdout = try alloc.dupe(u8, if (std.mem.eql(u8, argv[3], "status"))
                (if (self.running) "klipper RUNNING pid 1\n" else "klipper STOPPED Not started\n")
            else
                ""), .stderr = &.{} };
        }
    };
    var mock: Mock = .{};
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try ctx.setProvider("supervisord_cli");
    try ctx.setSupervisordConfigPath("replaced.conf");
    try ctx.setSupervisordConfigPath("config with spaces; literal.conf");
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try ctx.serviceAction(arena.allocator(), .stop, "klipper");
    try ctx.pollServices(arena.allocator());
    try testing.expectEqual(@as(usize, 4), mock.calls);
    try testing.expectEqualStrings("stopped", ctx.services.get("klipper").?.sub_state);
    try testing.expectError(error.InvalidParams, ctx.setSupervisordConfigPath("bad\x00path"));
}

test "power binding validation permits only available services and never acts on them" {
    const Mock = struct {
        calls: usize = 0,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqualStrings("systemctl", argv[0]);
            try testing.expectEqualStrings("list-units", argv[1]);
            self.calls += 1;
            return .{ .stdout = try alloc.dupe(u8, "klipper.service loaded active running\nmoonraker-2.service loaded active running\nsshd.service loaded active running\n"), .stderr = &.{} };
        }
    };
    var mock: Mock = .{};
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    ctx.unit_name = "moonraker-2";
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try ctx.validateBoundService(a, "klipper");
    try testing.expectError(error.ServiceNotAllowed, ctx.validateBoundService(a, "moonraker-2"));
    try testing.expectError(error.ServiceNotAllowed, ctx.validateBoundService(a, "sshd"));
    try testing.expectError(error.ServiceNotInstalled, ctx.validateBoundService(a, "webcamd"));
    try testing.expectEqualStrings("unknown", ctx.services.get("klipper").?.active_state);
    try ctx.setProvider("simple");
    try testing.expectError(error.ServiceNotInstalled, ctx.validateBoundService(a, "klipper"));
    try ctx.setProvider("none");
    try testing.expectError(error.ServiceNotInstalled, ctx.validateBoundService(a, "klipper"));
    try testing.expectEqual(@as(usize, 1), mock.calls);
}

test "provider abstraction: service action dispatches to the right manager" {
    const Mock = struct {
        first_cmd: ?[]const u8 = null,
        calls: usize = 0,
        fn run(ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.first_cmd == null and argv.len > 0) self.first_cmd = argv[0];
            self.calls += 1;
            const is_status = argv.len >= 2 and (std.mem.eql(u8, argv[1], "status") or std.mem.eql(u8, argv[1], "show"));
            const out = try gpa.dupe(u8, if (argv.len >= 2 and std.mem.eql(u8, argv[1], "list-units")) "klipper.service loaded active running\n" else if (is_status) "klipper RUNNING pid 1\n" else "");
            return .{ .stdout = out, .stderr = &.{} };
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Default provider → systemctl.
    {
        var mock = Mock{};
        var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
        defer c.deinit();
        c.setRunCmdFn(Mock.run, @ptrCast(&mock));
        _ = try handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
        try testing.expectEqualStrings("systemctl", mock.first_cmd.?);
    }
    // supervisord → supervisorctl, RUNNING → active/running.
    {
        var mock = Mock{};
        var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
        defer c.deinit();
        try c.setProvider("supervisord_cli");
        c.setRunCmdFn(Mock.run, @ptrCast(&mock));
        _ = try handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
        try testing.expectEqualStrings("supervisorctl", mock.first_cmd.?);
        try testing.expectEqualStrings("active", c.services.get("klipper").?.active_state);
    }
    // none → no real command is ever run; state is in-memory only.
    {
        var mock = Mock{};
        var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
        defer c.deinit();
        try c.setProvider("none");
        c.setRunCmdFn(Mock.run, @ptrCast(&mock));
        _ = try handleServiceStart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
        try testing.expectEqual(@as(usize, 0), mock.calls);
        try testing.expectEqualStrings("active", c.services.get("klipper").?.active_state);
    }
    // simple → <script_path>/<service> <action>, never systemctl.
    // The mock records the path; the test does not spawn the script.
    {
        const Rec = struct {
            path: []const u8 = "",
            action: []const u8 = "",
            calls: usize = 0,
            alloc: std.mem.Allocator,
            fn run(ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.calls += 1;
                if (argv.len >= 1) self.path = try self.alloc.dupe(u8, argv[0]);
                if (argv.len >= 2) self.action = try self.alloc.dupe(u8, argv[1]);
                _ = gpa;
                return .{ .stdout = &.{}, .stderr = &.{} };
            }
        };
        var rec = Rec{ .alloc = testing.allocator };
        defer if (rec.path.len > 0) testing.allocator.free(rec.path);
        defer if (rec.action.len > 0) testing.allocator.free(rec.action);
        var c = MachineCtx{ .gpa = a, .clock_io = testing.io };
        defer c.deinit();
        try c.setProvider("simple");
        try c.setScriptPath("/no/such/scripts");
        c.setRunCmdFn(Rec.run, @ptrCast(&rec));
        _ = try handleServiceRestart(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
        try testing.expectEqual(@as(usize, 1), rec.calls);
        try testing.expectEqualStrings("/no/such/scripts/klipper", rec.path);
        try testing.expectEqualStrings("restart", rec.action);
        _ = try handleReboot(@ptrCast(&c), .null, a);
        _ = try handleShutdown(@ptrCast(&c), .null, a);
        try testing.expectEqual(@as(usize, 1), rec.calls);
    }
}

test "service handler with runCmd mock: uses mock output for state" {
    const MockCtx = struct {
        call_count: usize = 0,
        fn runCmd(ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.call_count += 1;
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "list-units")) {
                return .{ .stdout = try gpa.dupe(u8, "klipper.service loaded active running\n"), .stderr = &.{} };
            }
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "show")) {
                const out = try gpa.dupe(u8, "inactive\ndead\n");
                return .{ .stdout = out, .stderr = &.{} };
            }
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var mock = MockCtx{};
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    c.setRunCmdFn(MockCtx.runCmd, @ptrCast(&mock));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = try handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqualStrings("ok", ok.string);
    try testing.expectEqual(@as(usize, 3), mock.call_count);
    try testing.expect(c.services.get("klipper") != null);
    try testing.expectEqualStrings("inactive", c.services.get("klipper").?.active_state);
    try testing.expectEqualStrings("dead", c.services.get("klipper").?.sub_state);
}

test "service discovery: allowed systemd units only, discovered once" {
    const Mock = struct {
        list_calls: usize = 0,
        show_names: usize = 0,
        fn run(ctx: *anyopaque, gpa: std.mem.Allocator, argv: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, argv[1], "list-units")) {
                self.list_calls += 1;
                return .{ .stdout = try gpa.dupe(u8, "klipper.service loaded active running Klipper\n" ++
                    "moonraker-2.service loaded active running API\n" ++
                    "sshd.service loaded active running OpenSSH\n" ++
                    "crowsnest.socket loaded active listening Socket\n" ++
                    "KlipperScreen.service loaded inactive dead Screen\n"), .stderr = &.{} };
            }
            if (std.mem.eql(u8, argv[1], "show")) {
                self.show_names = argv.len - 5;
                return .{ .stdout = try gpa.dupe(u8, "active\nrunning\n\ninactive\ndead\n\nfailed\nfailed\n"), .stderr = &.{} };
            }
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var mock = Mock{};
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
    defer c.deinit();
    c.setRunCmdFn(Mock.run, @ptrCast(&mock));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const avail = try buildAvailableServices(&c, a);
    try testing.expectEqual(@as(usize, 3), avail.array.items.len);
    // Sorted for byte-for-byte replay (DST), not discovery order.
    for ([_][]const u8{ "KlipperScreen", "klipper", "moonraker-2" }, avail.array.items) |want, got| {
        try testing.expectEqualStrings(want, got.string);
    }
    const state = try buildServiceState(&c, a);
    try testing.expectEqual(@as(usize, 1), mock.list_calls);
    try testing.expectEqual(@as(usize, 3), mock.show_names);
    try testing.expectEqual(@as(usize, 3), state.object.count());
    // State object keys serialize in the same sorted order (DST).
    const state_keys = state.object.keys();
    try testing.expectEqualStrings("KlipperScreen", state_keys[0]);
    try testing.expectEqualStrings("klipper", state_keys[1]);
    try testing.expectEqualStrings("moonraker-2", state_keys[2]);
    // Sorted argv order is KlipperScreen, klipper, moonraker-2, so the
    // mock's positional blocks (slot0=running, slot1=dead, slot2=failed)
    // pair in that order — the pre-sort pairing was hash-dependent.
    try testing.expectEqualStrings("running", state.object.get("KlipperScreen").?.object.get("sub_state").?.string);
    try testing.expectEqualStrings("inactive", state.object.get("klipper").?.object.get("active_state").?.string);
    try testing.expectEqualStrings("failed", state.object.get("moonraker-2").?.object.get("active_state").?.string);
    try testing.expect(state.object.get("sshd") == null);
}

test "service discovery: no runner and simple provider report nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    try testing.expectEqual(@as(usize, 0), (try buildAvailableServices(&c, a)).array.items.len);
    try testing.expectEqual(@as(usize, 0), (try buildServiceState(&c, a)).object.count());
    try testing.expect(!c.services_discovered);
    try c.setProvider("simple");
    _ = try handleServiceStop(@ptrCast(&c), try objParams(a, "{\"service\":\"klipper\"}"), a);
    try testing.expectEqual(@as(usize, 0), (try buildServiceState(&c, a)).object.count());
}

test "service actions accept discovered units and fixed script names only" {
    const Mock = struct {
        commands: usize = 0,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, argv[1], "list-units")) {
                return .{ .stdout = try alloc.dupe(u8, "klipper.service loaded active running\n"), .stderr = &.{} };
            }
            self.commands += 1;
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var mock: Mock = .{};
    var ctx: MachineCtx = .{ .gpa = testing.allocator, .clock_io = testing.io };
    defer ctx.deinit();
    ctx.setRunCmdFn(Mock.run, &mock);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    for ([_][]const u8{ "klipper-unavailable", "moonraker-extra", "klipper/../../other", "klipper\xff" }) |name| {
        var params: std.json.ObjectMap = .empty;
        try params.put(alloc, "service", .{ .string = name });
        try testing.expectError(error.ServiceNotAllowed, handleServiceRestart(&ctx, .{ .object = params }, alloc));
    }
    try testing.expectEqual(@as(usize, 0), mock.commands);
    try testing.expectEqual(@as(usize, 1), ctx.services.count());
    const missing = try objParams(alloc, "{\"service\":\"webcamd\"}");
    try testing.expectError(error.ServiceNotInstalled, handleServiceStart(&ctx, missing, alloc));
    try testing.expectError(error.ServiceNotInstalled, handleServiceStop(&ctx, missing, alloc));
    try testing.expectError(error.ServiceNotInstalled, handleServiceRestart(&ctx, missing, alloc));
    try testing.expectEqual(@as(usize, 0), mock.commands);
    for ([_][]const u8{ "simple", "none" }) |provider| {
        try ctx.setProvider(provider);
        try testing.expectError(error.ServiceNotAllowed, handleServiceStart(&ctx, try objParams(alloc, "{\"service\":\"klipper-extra\"}"), alloc));
    }
    try testing.expectEqual(@as(usize, 0), mock.commands);
    try testing.expectEqual(@as(usize, 1), ctx.services.count());
}

test "fuzz service discovery: arbitrary list-units output" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const Mock = struct {
                out: []const u8,
                fn run(ctx: *anyopaque, gpa: std.mem.Allocator, _: []const []const u8) anyerror!MachineCtx.RunCmdResult {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    return .{ .stdout = try gpa.dupe(u8, self.out), .stderr = &.{} };
                }
            };
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var mock = Mock{ .out = &buf };
            var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io };
            defer c.deinit();
            c.setRunCmdFn(Mock.run, @ptrCast(&mock));
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const state = try buildServiceState(&c, arena.allocator());
            for (state.object.keys()) |name| try testing.expect(isServiceAllowed(name));
        }
    }.run, .{});
}

test "runCmd: real processes are bounded by time and output size" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = threaded.io() };
    defer c.deinit();
    const start = std.Io.Clock.Timestamp.now(threaded.io(), .awake);
    try testing.expectError(error.Timeout, c.runCmd(testing.allocator, &.{ "sleep", "5" }, 0.2));
    try testing.expect(start.untilNow(threaded.io()).raw.toMilliseconds() < 3000);
    try testing.expectError(error.StreamTooLong, c.runCmd(testing.allocator, &.{ "head", "-c", "300000", "/dev/zero" }, cmd_timeout_s));
    try testing.expectError(error.CommandFailed, c.runCmd(testing.allocator, &.{"false"}, cmd_timeout_s));
}

test "service action failures preserve state and reach the caller" {
    const Mock = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: []const []const u8) !MachineCtx.RunCmdResult {
            return error.CommandFailed;
        }
    };
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try ctx.setProvider("simple");
    try ctx.setScriptPath(".");
    var unused: u8 = 0;
    ctx.setRunCmdFn(Mock.run, &unused);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const params = try objParams(arena_state.allocator(), "{\"service\":\"klipper\"}");
    inline for (.{ handleServiceStart, handleServiceStop, handleServiceRestart }) |handler| {
        try testing.expectError(error.CommandFailed, handler(&ctx, params, arena_state.allocator()));
        try testing.expectEqual(@as(usize, 0), ctx.services.count());
    }
}

test "runCmd: enormous finite timeouts leave timestamp headroom" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ctx = MachineCtx{ .gpa = testing.allocator, .clock_io = io, .io = io };
    defer ctx.deinit();
    for ([_]f64{ 1e20, 1e200, std.math.floatMax(f64) }) |seconds| {
        const result = try ctx.runCmd(testing.allocator, &.{ "printf", "done" }, seconds);
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqualStrings("done", result.stdout);
    }
}

test "simple provider: script_timeout kills a hung script" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "klipper", .data = "#!/bin/sh\nexec sleep 5\n", .flags = .{ .permissions = .executable_file } });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var c = MachineCtx{ .gpa = testing.allocator, .clock_io = testing.io, .io = io, .script_timeout_s = 0.2 };
    defer c.deinit();
    try c.setProvider("simple");
    try c.setScriptPath(dir);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try testing.expectError(error.Timeout, handleServiceRestart(@ptrCast(&c), try objParams(arena.allocator(), "{\"service\":\"klipper\"}"), arena.allocator()));
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 3000);
}

test "handleSudoInfo: check_access is privileged-only; plain read stays open" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    defer c.deinit();
    // A regular user must not spend the stored credential via
    // `sudo -S -l` (function-level twin of sudo.password).
    try testing.expectError(error.Forbidden, handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":true,\"_current_user\":\"alice\"}"), a));
    // Plain info read still works for a regular user. testCtx has io=null and
    // no euid override, so linuxUser falls back to the numeric effective uid:
    // pin string type + non-empty (a swapped/wrong-typed field would pass a
    // bare !=null check). userForUid/numeric fallback are pinned exactly in
    // the userForUid + handleSudoInfo shape tests with a known uid.
    const plain = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"_current_user\":\"alice\"}"), a);
    try testing.expect(plain.object.get("linux_user").? == .string);
    try testing.expect(plain.object.get("linux_user").?.string.len > 0);
    const unchecked = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":false,\"_current_user\":\"alice\"}"), a);
    try testing.expect(unchecked.object.get("sudo_access").? == .null);
    // Privileged principals may check (no stored password here -> null, no error).
    const priv = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":true,\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    try testing.expect(priv.object.get("sudo_access").? == .null);
    const api = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":true,\"_current_user\":\"_API_KEY_USER_\"}"), a);
    try testing.expect(api.object.get("sudo_access").? == .null);
}

test "handleSudoInfo: shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    // io=null + no euid override: linuxUser is the numeric-uid fallback.
    // Pin it exactly as a decimal string (catches username/uid swaps and
    // wrong-field values that a bare !=null check would wave through).
    const expected_uid = try std.fmt.allocPrint(a, "{d}", .{std.os.linux.geteuid()});
    const r = try handleSudoInfo(@ptrCast(&c), .null, a);
    try testing.expect(r.object.get("sudo_access").? == .null);
    try testing.expectEqualStrings(expected_uid, r.object.get("linux_user").?.string);
    try testing.expectEqual(false, r.object.get("sudo_requested").?.bool);
    try testing.expectEqual(@as(usize, 0), r.object.get("request_messages").?.array.items.len);
}

test "handleSudoInfo: cached validation never leaks without check_access" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    defer c.deinit();
    c.sudo_password = try a.dupe(u8, "pw");
    c.sudo_validated = true;
    // Moonraker: sudo_access is null unless check_access ran a fresh check.
    const plain = try handleSudoInfo(@ptrCast(&c), .null, a);
    try testing.expect(plain.object.get("sudo_access").? == .null);
    const unchecked = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":false}"), a);
    try testing.expect(unchecked.object.get("sudo_access").? == .null);
    const bad = try objParams(a, "{\"check_access\":\"yes\"}");
    try testing.expectError(error.InvalidParams, handleSudoInfo(@ptrCast(&c), bad, a));
    const str_false = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":\"false\"}"), a);
    try testing.expect(str_false.object.get("sudo_access").? == .null);
}

test "fuzz handleSudoInfo: arbitrary check_access never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = testCtx(a);
            defer c.deinit();
            c.sudo_validated = true;
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const lens: usize = smith.valueRangeAtMostWithHash(u8, 0, 63, 1);
            const params: std.json.Value = .{ .object = blk: {
                var obj: std.json.ObjectMap = .empty;
                const s = try a.dupe(u8, buf[0..lens]);
                try obj.put(a, "check_access", .{ .string = s });
                break :blk obj;
            } };
            const r = handleSudoInfo(@ptrCast(&c), params, a) catch |err| {
                try testing.expectEqual(error.InvalidParams, err);
                return;
            };
            try testing.expect(r.object.get("sudo_access").? == .null);
        }
    }.run, .{});
}

test "host identity seam: injected uname/euid replay byte-for-byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    c.uname_machine = "sim-arch";
    c.uname_release = "sim-kernel";
    c.euid = 4242;
    const si = try handleSystemInfo(@ptrCast(&c), .null, a);
    const cpu = si.object.get("system_info").?.object.get("cpu_info").?.object;
    try testing.expectEqualStrings("sim-arch", cpu.get("processor").?.string);
    try testing.expectEqualStrings("sim-kernel", readKernelVersion(&c, a));
    try testing.expectEqualStrings("4242", linuxUser(&c, a));
}

test "host root seam: canned tree replays system_info byte-for-byte (DST)" {
    // The simulator's counterpart to the uname/euid seam above: every
    // fixed-host-path read in buildSystemInfoValue resolves under
    // `host_root`, so identical canned files must produce identical
    // bytes on any host. Writes the whole tree the handlers can read,
    // then asserts the parsed fields came from the canned files, not
    // the live host (cpu_count=2 and MemTotal=42 would never match a
    // real host), and that two builds are byte-identical.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "proc/1");
    try tmp.dir.createDirPath(io, "sys/block/mmcblk0/device");
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "proc/cpuinfo", .data = "processor\t: 0\nprocessor\t: 1\nmodel name\t: SimCPU 3000\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proc/meminfo", .data = "MemTotal:       42 kB\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proc/1/cgroup", .data = "0::/sim\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proc/1/sched", .data = "systemd   (1, #threads: 1)\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/os-release", .data = "PRETTY_NAME=\"SimOS 1.0\"\nID=sim\nVERSION_ID=\"1.0\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/passwd", .data = "sim:x:4242:4242::/home/sim:/bin/false\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/block/mmcblk0/device/cid", .data = "035344534c303847801a2b3c4d017ac5\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/block/mmcblk0/device/csd", .data = "005e00325f5a83c4edb7bf9f96400089\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", aa);
    var c = testCtx(aa);
    c.io = io;
    c.host_root = root;
    c.uname_machine = "sim-arch";
    c.uname_release = "sim-kernel";
    c.euid = 4242;

    const si = try handleSystemInfo(@ptrCast(&c), .null, aa);
    const sys = si.object.get("system_info").?.object;
    const cpu = sys.get("cpu_info").?.object;
    try testing.expectEqual(@as(i64, 2), cpu.get("cpu_count").?.integer);
    try testing.expectEqualStrings("SimCPU 3000", cpu.get("cpu_desc").?.string);
    try testing.expectEqual(@as(i64, 42), cpu.get("total_memory").?.integer);
    try testing.expectEqualStrings("kB", cpu.get("memory_units").?.string);
    try testing.expectEqualStrings("sim-arch", cpu.get("processor").?.string);
    const dist = sys.get("distribution").?.object;
    try testing.expectEqualStrings("SimOS 1.0", dist.get("name").?.string);
    try testing.expectEqualStrings("sim", dist.get("id").?.string);
    try testing.expectEqualStrings("sim-kernel", dist.get("kernel_version").?.string);
    const sd = sys.get("sd_info").?.object;
    try testing.expectEqualStrings("Sandisk", sd.get("manufacturer").?.string);
    try testing.expectEqual(@as(i64, 2023751680), sd.get("total_bytes").?.integer);
    const virt = sys.get("virtualization").?.object;
    try testing.expectEqualStrings("none", virt.get("virt_type").?.string);

    // Byte-for-byte: a second build from the same canned tree serializes
    // identically.
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    const si2 = try handleSystemInfo(@ptrCast(&c), .null, arena2.allocator());
    var buf1: std.Io.Writer.Allocating = .init(aa);
    defer buf1.deinit();
    try std.json.Stringify.value(si, .{}, &buf1.writer);
    var buf2: std.Io.Writer.Allocating = .init(arena2.allocator());
    defer buf2.deinit();
    try std.json.Stringify.value(si2, .{}, &buf2.writer);
    try testing.expectEqualSlices(u8, buf1.written(), buf2.written());
    // And the canned passwd row resolves the injected euid's username.
    try testing.expectEqualStrings("sim", linuxUser(&c, aa));
}

test "fuzz host identity seam: injected fields never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer ar.deinit();
            var cc = testCtx(ar.allocator());
            defer cc.deinit();
            var buf: [16]u8 = undefined;
            const arch = std.mem.print(&buf, "arch{d}", .{smith.valueRangeAtMostWithHash(u32, 0, 9999, 0)}) catch return;
            cc.uname_machine = arch;
            cc.uname_release = arch;
            cc.euid = smith.valueRangeAtMostWithHash(u32, 0, 65534, 0);
            _ = unameField(&cc, .machine, ar.allocator());
            _ = linuxUser(&cc, ar.allocator());
        }
    }.run, .{});
}

test "handleSudoPassword: stores password and acks" {
    var c = testCtx(testing.allocator);
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"hunter2\"}"), a);
    try testing.expectEqual(false, r.object.get("is_restarting").?.bool);
    try testing.expectEqual(@as(usize, 1), r.object.get("sudo_responses").?.array.items.len);
    try testing.expectEqualStrings("hunter2", c.sudo_password.?);
    // overwrite works without leaking (checked by allocator)
    _ = try handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"new\"}"), a);
    try testing.expectEqualStrings("new", c.sudo_password.?);
}

test "handleSudoPassword: non-privileged user is refused before storing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    defer c.deinit();
    try testing.expectError(error.Forbidden, handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"hunter2\",\"_current_user\":\"alice\"}"), a));
    try testing.expect(c.sudo_password == null);
    _ = try handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"hunter2\",\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    try testing.expectEqualStrings("hunter2", c.sudo_password.?);
}

test "handleSudoPassword: a failed copy keeps the stored password valid" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var c = MachineCtx{ .gpa = failing.allocator(), .clock_io = testing.io };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"first\"}"), a);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"second\"}"), a));
    try testing.expectEqualStrings("first", c.sudo_password.?);
}

test "handleSudoPassword: missing param errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);
    try testing.expectError(error.InvalidParams, handleSudoPassword(@ptrCast(&c), .null, a));
}

test "handleSudoPassword: undetermined sudo check is not reported as success" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The host's own sudo is never run: CI runners have passwordless sudo,
    // which accepts any password. A missing binary is undetermined
    // (ServiceUnavailable, password kept); `false` rejects (InvalidParams,
    // password cleared). Neither is reported as success.
    var c = MachineCtx{ .clock_io = io, .gpa = a, .io = io, .sudo_check_argv = &.{"/nonexistent/phobos-sudo"} };
    defer c.deinit();
    const params = try objParams(a, "{\"password\":\"x\"}");
    try testing.expectError(error.ServiceUnavailable, handleSudoPassword(@ptrCast(&c), params, a));
    try testing.expectEqual(@as(?bool, null), c.sudo_validated);
    try testing.expectEqualStrings("x", c.sudo_password.?);
    c.sudo_check_argv = &.{"false"};
    try testing.expectError(error.InvalidParams, handleSudoPassword(@ptrCast(&c), params, a));
    try testing.expectEqual(@as(?bool, false), c.sudo_validated);
    try testing.expect(c.sudo_password == null);
}

test "peripherals: empty/default shapes with io=null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = testCtx(a);

    const usb = try handleUsb(@ptrCast(&c), .null, a);
    try testing.expectEqual(@as(usize, 0), usb.object.get("usb_devices").?.array.items.len);

    const ser = try handleSerial(@ptrCast(&c), .null, a);
    try testing.expectEqual(@as(usize, 0), ser.object.get("serial_devices").?.array.items.len);

    const vid = try handleVideo(@ptrCast(&c), .null, a);
    // io=null: handlers must return empty arrays, not populated/garbage lists
    // (a type-only == .array check passes even if io=null leaked host devices).
    try testing.expectEqual(@as(usize, 0), vid.object.get("v4l2_devices").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), vid.object.get("libcamera_devices").?.array.items.len);

    const can = try handleCanbus(@ptrCast(&c), .null, a);
    try testing.expectEqual(@as(usize, 0), can.object.get("can_uuids").?.array.items.len);
}

test "registerMachine: wires routes and JSON-RPC methods" {
    var d = jsonrpc.Dispatcher.init(testing.allocator);
    defer d.deinit();
    var reg = Registry.init(testing.allocator, &d);
    defer reg.deinit();

    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    try registerMachine(&reg, &ctx);

    const get_routes = [_][]const u8{
        "/machine/system_info",        "/machine/proc_stats",         "/machine/sudo/info",
        "/machine/peripherals/usb",    "/machine/peripherals/serial", "/machine/peripherals/video",
        "/machine/peripherals/canbus",
    };
    for (get_routes) |path| try testing.expect(reg.lookup(.GET, path) != null);
    const post_routes = [_][]const u8{
        "/machine/reboot",           "/machine/shutdown",
        "/machine/services/restart", "/machine/services/stop",
        "/machine/services/start",   "/machine/sudo/password",
    };
    for (post_routes) |path| try testing.expect(reg.lookup(.POST, path) != null);
    // sudo and device enumeration may block for seconds, so they run without Core.
    for (get_routes) |path| {
        const locked = std.mem.eql(u8, path, "/machine/system_info") or std.mem.eql(u8, path, "/machine/proc_stats");
        try testing.expectEqual(!locked, reg.lookup(.GET, path).?.off_core);
    }
    try testing.expect(reg.lookup(.POST, "/machine/sudo/password").?.off_core);
    // Wrong-verb registrations must not exist (e.g. reboot as GET).
    try testing.expect(reg.lookup(.GET, "/machine/reboot") == null);
    try testing.expect(reg.lookup(.POST, "/machine/system_info") == null);
}

// ---- fuzz: proc parsers must never crash on malformed/truncated input ----

test "fuzz_machine_parsers: arbitrary bytes never crash any /proc parser" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = @as(usize, buf[0]) % buf.len;
            const text = buf[0..n];

            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            // None of these may panic on garbage.
            _ = parseCpuinfo(text);
            _ = parseCpuCount(text);
            _ = parseMemTotal(text);
            _ = parseOsRelease(text);
            _ = parseVirtualization(text);
            _ = parseCpuTemp(text);
            _ = userForUid(text, 0);
            var prev: std.ArrayList(CpuSample) = .empty;
            defer prev.deinit(testing.allocator);
            _ = try parseCpuStat(a, text, testing.allocator, &prev);
            _ = try parseCpuStat(a, text, testing.allocator, &prev);
            _ = try parseSystemMemory(a, text);
            _ = try parseNetDev(a, text);
        }
    }.run, .{});
}

test "fuzz_machine_service: isServiceAllowed never crashes on arbitrary names" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = @as(usize, buf[0]) % buf.len;
            _ = isServiceAllowed(buf[0..n]);
        }
    }.run, .{});
}

test "fuzz_machine_handlers: system_info/proc_stats never crash with arbitrary params" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = MachineCtx{ .clock_io = std.testing.io, .gpa = a, .io = null };
            // params irrelevant for these GET handlers; pass null.
            _ = handleSystemInfo(@ptrCast(&c), .null, a) catch {};
            _ = handleProcStats(@ptrCast(&c), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz_machine_handlers_reboot_shutdown: never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = MachineCtx{ .clock_io = std.testing.io, .gpa = a, .io = null };
            _ = handleReboot(@ptrCast(&c), .null, a) catch {};
            _ = handleShutdown(@ptrCast(&c), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz_machine_handlers_services: never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = MachineCtx{ .clock_io = std.testing.io, .gpa = a, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"service\":\"klipper\"}",
                "{\"name\":\"klipper\"}",
                "{\"service\":\"moonraker\"}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleServiceStart(@ptrCast(&c), p.value, a) catch {};
            _ = handleServiceStop(@ptrCast(&c), p.value, a) catch {};
            _ = handleServiceRestart(@ptrCast(&c), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz_machine_handlers_sudo: never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = MachineCtx{ .clock_io = std.testing.io, .gpa = a, .io = null };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"check_access\":true}",
                "{\"check_access\":false}",
                "{\"password\":\"test123\"}",
                "{\"password\":\"\"}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleSudoInfo(@ptrCast(&c), p.value, a) catch {};
            _ = handleSudoPassword(@ptrCast(&c), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz_machine_handlers_peripherals: never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var c = MachineCtx{ .clock_io = std.testing.io, .gpa = a, .io = null };

            var b: [8]u8 = undefined;
            smith.bytesWithHash(&b, 1);
            const canbus_strs = [_][]const u8{
                "null",
                "{}",
                "{\"interface\":\"can0\"}",
                "{\"interface\":\"can1\"}",
            };
            const can_p = std.json.parseFromSlice(std.json.Value, a, canbus_strs[b[0] % canbus_strs.len], .{}) catch return;
            _ = handleUsb(@ptrCast(&c), .null, a) catch {};
            _ = handleSerial(@ptrCast(&c), .null, a) catch {};
            _ = handleVideo(@ptrCast(&c), .null, a) catch {};
            _ = handleCanbus(@ptrCast(&c), can_p.value, a) catch {};
        }
    }.run, .{});
}

test "buildSdInfo: no io returns empty object" {
    var ctx = testCtx(testing.allocator);
    const info = try buildSdInfo(&ctx, testing.allocator);
    try testing.expect(info.object.count() == 0);
}

test "parseCsdCapacity: CSD v1.0, v2.0 and v3.0 registers" {
    // 2 GB standard-capacity card: C_SIZE 3859, C_SIZE_MULT 7, READ_BL_LEN 10.
    const v1 = parseCsdCapacity("005e00325f5a83c4edb7bf9f96400089").?;
    try testing.expectEqual(@as(u64, 2023751680), v1.total_bytes);
    try testing.expectEqualStrings("MiB", v1.unit);
    // 8 GB SDHC card: C_SIZE 0x3b37.
    try testing.expectEqual(@as(u64, 7948206080), parseCsdCapacity("400e00325b5900003b377f800a40008d").?.total_bytes);
    // SDUC layout: C_SIZE 0x03ba2b.
    try testing.expectEqual(@as(u64, 128066781184), parseCsdCapacity("800e00325b590003ba2b7f800a400000").?.total_bytes);
    // Reserved structure version, truncated and non-hex registers.
    try testing.expectEqual(@as(?SdCapacity, null), parseCsdCapacity("c00e00325b5900003b377f800a40008d"));
    try testing.expectEqual(@as(?SdCapacity, null), parseCsdCapacity("005e00325f5a83c4edb7"));
    try testing.expectEqual(@as(?SdCapacity, null), parseCsdCapacity("zz5e00325f5a83c4edb7bf9f96400089"));
}

test "parseSdInfo: real CID and CSD registers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = try parseSdInfo(a, "035344534C303847801A2B3C4D017AC5\n", "005e00325f5a83c4edb7bf9f96400089\n");
    const o = info.object;
    try testing.expectEqualStrings("03", o.get("manufacturer_id").?.string);
    try testing.expectEqualStrings("Sandisk", o.get("manufacturer").?.string);
    try testing.expectEqualStrings("5344", o.get("oem_id").?.string);
    try testing.expectEqualStrings("SL08G", o.get("product_name").?.string);
    try testing.expectEqualStrings("8.0", o.get("product_revision").?.string);
    try testing.expectEqualStrings("1a2b3c4d", o.get("serial_number").?.string);
    try testing.expectEqualStrings("10/2023", o.get("manufacturer_date").?.string);
    try testing.expectEqualStrings("1930.0 MiB", o.get("capacity").?.string);
    try testing.expectEqual(@as(i64, 2023751680), o.get("total_bytes").?.integer);

    const hc = try parseSdInfo(a, "035344534c303847801a2b3c4d017ac5", "400e00325b5900003b377f800a40008d");
    try testing.expectEqualStrings("7.4 GiB", hc.object.get("capacity").?.string);

    const no_csd = try parseSdInfo(a, "035344534c303847801a2b3c4d017ac5", null);
    try testing.expectEqualStrings("Unknown", no_csd.object.get("capacity").?.string);
    try testing.expectEqual(@as(i64, 0), no_csd.object.get("total_bytes").?.integer);

    // Non-ASCII product-name bytes are dropped, as `errors="ignore"` does.
    const named = try parseSdInfo(a, "03534453ff303847801a2b3c4d017ac5", null);
    try testing.expectEqualStrings("S08G", named.object.get("product_name").?.string);
}

test "parseSdInfo: malformed CID yields an empty object" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "0353", "035344534c303847801a2b3c4d017zc5", "035344534c3038zz801a2b3c4d017ac5" }) |cid| {
        const info = try parseSdInfo(a, cid, "400e00325b5900003b377f800a40008d");
        try testing.expectEqual(@as(usize, 0), info.object.count());
    }
}

test "fuzz parseSdInfo: arbitrary register text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var cid: [34]u8 = undefined;
            var csd: [34]u8 = undefined;
            smith.bytesWithHash(&cid, 0);
            smith.bytesWithHash(&csd, 1);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const info = try parseSdInfo(arena.allocator(), &cid, &csd);
            const n = info.object.count();
            try testing.expect(n == 0 or n == 9);
            _ = parseCsdCapacity(csd[0..32]);
        }
    }.run, .{});
}

test "runPasswordCheck: exit status and output decide the result" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    // `cat` echoes the password and exits 0; `false` exits 1 without output.
    try testing.expectEqual(@as(?bool, true), runPasswordCheck(io, &.{"cat"}, "pwd; rm -rf /"));
    try testing.expectEqual(@as(?bool, false), runPasswordCheck(io, &.{"false"}, "x"));
    try testing.expectEqual(@as(?bool, null), runPasswordCheck(io, &.{"/nonexistent/phobos-check"}, "x"));
}

test "runPasswordCheck: a child that never exits is bounded, not a verdict" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    // `sleep` ignores stdin and never closes stdout early; without the
    // deadline this would block until it exits on its own.
    try testing.expectEqual(@as(?bool, null), runPasswordCheck(io, &.{ "sleep", "30" }, "x"));
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 20_000);
}

test "runPasswordCheck: timeout kills the whole process group, not just the child" {
    // Linux-only fixture: on other OSes the kill checks below cannot run,
    // so skip there; on Linux a missing gc_pid file is a failure (the
    // script always writes it), never a skip.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(marker);
    const script = try std.testing.allocator.print("sleep 30 & echo $! > {s}/gc_pid; wait", .{marker});
    defer std.testing.allocator.free(script);
    try testing.expectEqual(@as(?bool, null), runPasswordCheck(io, &.{ "sh", "-c", script }, "x"));
    const pid_path = try std.testing.allocator.print("{s}/gc_pid", .{marker});
    defer std.testing.allocator.free(pid_path);
    var buf: [64]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, pid_path, &buf);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n\r\t"), 10);
    var alive = true;
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        alive = pid > 0 and std.os.linux.kill(pid, @fromBackingInt(@intCast(0))) == 0;
        if (!alive) break;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    try testing.expect(!alive);
}

test "sudo handlers never spawn when a command runner is installed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Mock = struct {
        fn run(_: *anyopaque, _: std.mem.Allocator, _: []const []const u8) anyerror!MachineCtx.RunCmdResult {
            return error.Unexpected;
        }
    };
    var dummy: u8 = 0;
    var c = MachineCtx{ .clock_io = testing.io, .gpa = a, .io = testing.io };
    c.setRunCmdFn(Mock.run, @ptrCast(&dummy));
    _ = try handleSudoPassword(@ptrCast(&c), try objParams(a, "{\"password\":\"x\"}"), a);
    try testing.expectEqual(@as(?bool, null), c.sudo_validated);
    const info = try handleSudoInfo(@ptrCast(&c), try objParams(a, "{\"check_access\":true}"), a);
    try testing.expect(info.object.get("sudo_access").? == .null);
}

test "process CPU samples belong to each machine context" {
    const Clocks = struct {
        wall: i96 = std.time.ns_per_s,
        cpu: i96 = 0,
        fn now(userdata: ?*anyopaque, kind: std.Io.Clock) std.Io.Timestamp {
            const state: *@This() = @ptrCast(@alignCast(userdata.?));
            return .{ .nanoseconds = if (kind == .cpu_process) state.cpu else state.wall };
        }
    };
    var state: Clocks = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.now = Clocks.now;
    const io: std.Io = .{ .userdata = &state, .vtable = &vtable };
    var first = MachineCtx{ .gpa = std.testing.allocator, .clock_io = io };
    defer first.deinit();
    var second = MachineCtx{ .gpa = std.testing.allocator, .clock_io = io };
    defer second.deinit();
    try std.testing.expectEqual(@as(f64, 0), procCpuUsage(&first, io));
    state.wall += std.time.ns_per_s;
    state.cpu += std.time.ns_per_s / 4;
    try std.testing.expectEqual(@as(f64, 25), procCpuUsage(&first, io));
    try std.testing.expectEqual(@as(f64, 0), procCpuUsage(&second, io));
    // Exact tie at the 2nd decimal: 1/800 s of CPU in 1 s = 0.125% must
    // round half-even to 0.12 like Python, not half-away to 0.13.
    state.wall += std.time.ns_per_s;
    state.cpu += std.time.ns_per_s / 800;
    try std.testing.expectEqual(@as(f64, 0.12), procCpuUsage(&first, io));
}

test "fuzz process CPU sample starts independently of other contexts" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var first = MachineCtx{ .gpa = std.testing.allocator, .clock_io = std.testing.io };
            defer first.deinit();
            first.proc_cpu_wall = @floatFromInt(smith.valueRangeAtMostWithHash(u32, 1, 1000, 0));
            _ = procCpuUsage(&first, std.testing.io);
            var second = MachineCtx{ .gpa = std.testing.allocator, .clock_io = std.testing.io };
            defer second.deinit();
            try std.testing.expectEqual(@as(f64, 0), procCpuUsage(&second, std.testing.io));
        }
    }.run, .{});
}

const V4l2IoStub = struct {
    raw: V4l2Capability = std.mem.zeroes(V4l2Capability),
    result: i32 = 0,
    canceled: bool = false,

    const vtable: std.Io.VTable = blk: {
        var table = std.Io.failing.vtable.*;
        table.operate = operate;
        break :blk table;
    };

    fn io(self: *@This()) std.Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const self: *@This() = @ptrCast(@alignCast(userdata.?));
        std.debug.assert(operation == .device_io_control);
        const request = operation.device_io_control;
        std.debug.assert(request.code == std.os.linux.IOCTL.IOR('V', 0, V4l2Capability));
        if (self.canceled) return error.Canceled;
        const out: *V4l2Capability = @ptrCast(@alignCast(request.arg.?));
        out.* = self.raw;
        return .{ .device_io_control = self.result };
    }
};

test "video query uses native device control and owns typed capability fields" {
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(V4l2Capability));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(V4l2Capability, "bus_info"));
    try std.testing.expectEqual(@as(usize, 80), @offsetOf(V4l2Capability, "version"));
    var stub: V4l2IoStub = .{};
    @memcpy(stub.raw.driver[0..6], "uvcvid");
    @memcpy(stub.raw.bus_info[0..5], "usb-1");
    stub.raw.version = 0x060c05;
    // The physical device also has a metadata node; the node's device_caps decide.
    stub.raw.capabilities = 0x84a00001;
    stub.raw.device_caps = 0x04200001;
    @memcpy(stub.raw.card[0..9], "HD Webcam");
    const file: std.Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
    const cap = (try V4l2Cap.read(stub.io(), file, std.testing.allocator)).?;
    defer std.testing.allocator.free(cap.driver);
    defer std.testing.allocator.free(cap.card);
    defer std.testing.allocator.free(cap.bus_info);
    @memset(std.mem.asBytes(&stub.raw), 0);
    try std.testing.expectEqualStrings("uvcvid", cap.driver);
    try std.testing.expectEqualStrings("HD Webcam", cap.card);
    try std.testing.expectEqualStrings("usb-1", cap.bus_info);
    try std.testing.expectEqual(@as(u32, 0x060c05), cap.version);
    try std.testing.expectEqual(@as(u32, 0x04200001), cap.caps);
    stub.raw.card[0] = 0xff;
    try std.testing.expectError(error.InvalidUtf8, V4l2Cap.read(stub.io(), file, std.testing.allocator));
    stub.raw.card[0] = 'H';
    stub.result = -1;
    try std.testing.expectEqual(null, try V4l2Cap.read(stub.io(), file, std.testing.allocator));
    stub.canceled = true;
    try std.testing.expectError(error.Canceled, V4l2Cap.read(stub.io(), file, std.testing.allocator));
    stub.canceled = false;
    stub.result = 0;
    @memcpy(stub.raw.driver[0..6], "uvcvid");
    @memcpy(stub.raw.bus_info[0..5], "usb-1");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn read(alloc: std.mem.Allocator, peer: *V4l2IoStub, f: std.Io.File) !void {
            const result = (try V4l2Cap.read(peer.io(), f, alloc)).?;
            defer alloc.free(result.driver);
            defer alloc.free(result.card);
            defer alloc.free(result.bus_info);
        }
    }.read, .{ &stub, file });
}

test "fuzz video capability fields stay bounded with native device control" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var stub: V4l2IoStub = .{};
            smith.bytesWithHash(std.mem.asBytes(&stub.raw), 0);
            const file: std.Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
            const cap = (V4l2Cap.read(stub.io(), file, std.testing.allocator) catch |err| switch (err) {
                error.InvalidUtf8 => return,
                else => return err,
            }).?;
            defer std.testing.allocator.free(cap.driver);
            defer std.testing.allocator.free(cap.card);
            defer std.testing.allocator.free(cap.bus_info);
            try std.testing.expect(cap.driver.len <= stub.raw.driver.len);
            try std.testing.expect(cap.card.len <= stub.raw.card.len);
            try std.testing.expect(cap.bus_info.len <= stub.raw.bus_info.len);
            try std.testing.expectEqual(stub.raw.version, cap.version);
        }
    }.run, .{});
}

test "machine file reads own exact storage and stream virtual files" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(aio, .{ .sub_path = "sample", .data = "abc" });
    const path = try tmp.dir.realPathFileAlloc(aio, "sample", alloc);
    defer alloc.free(path);
    const contents = readFile(aio, alloc, path) orelse return error.MissingFile;
    defer alloc.free(contents);
    try std.testing.expectEqualStrings("abc", contents);
    const virtual = readFile(aio, alloc, "/proc/version") orelse return error.MissingFile;
    defer alloc.free(virtual);
    try std.testing.expect(std.mem.startsWith(u8, virtual, "Linux version "));
}

test "machine file reads reject oversized inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try alloc.alloc(u8, max_file_bytes + 1);
    @memset(bytes, 'x');
    try tmp.dir.writeFile(aio, .{ .sub_path = "large", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(aio, "large", alloc);
    try std.testing.expect(readFile(aio, alloc, path) == null);
    try tmp.dir.writeFile(aio, .{ .sub_path = "large", .data = bytes[0..max_file_bytes] });
    try std.testing.expectEqual(max_file_bytes, (readFile(aio, alloc, path) orelse return error.MissingFile).len);
}

test "fuzz machine file reads preserve bytes with exact owned storage" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            const aio = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var bytes: [128]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const len = smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1);
            try tmp.dir.writeFile(aio, .{ .sub_path = "sample", .data = bytes[0..len] });
            const path = try tmp.dir.realPathFileAlloc(aio, "sample", alloc);
            defer alloc.free(path);
            const contents = readFile(aio, alloc, path) orelse return error.MissingFile;
            defer alloc.free(contents);
            try std.testing.expectEqualSlices(u8, bytes[0..len], contents);
        }
    }.run, .{});
}

test "buildUsbDevice: cached class names and malformed required or optional attributes" {
    const aio = std.testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(aio, "device");
    inline for (.{
        .{ "bDeviceClass", "03" }, .{ "bDeviceSubClass", "01" }, .{ "bDeviceProtocol", "02" },
        .{ "devnum", "4" },        .{ "busnum", "1" },           .{ "idVendor", "1234" },
        .{ "idProduct", "5678" },
    }) |attribute| try tmp.dir.writeFile(aio, .{ .sub_path = "device/" ++ attribute[0], .data = attribute[1] });
    try tmp.dir.writeFile(aio, .{ .sub_path = "usb.ids", .data = "1234 Vendor\n\t5678 Device\nC 03 HID\n\t01 Boot\n\t\t02 Mouse\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "usb.ids", a);
    const device = try tmp.dir.realPathFileAlloc(aio, "device", a);
    const value = (try buildUsbDevice(aio, a, device, path)).?.object;
    try testing.expectEqualStrings("Vendor", value.get("manufacturer").?.string);
    try testing.expectEqualStrings("Vendor Device", value.get("description").?.string);
    try testing.expectEqualStrings("HID", value.get("class").?.string);
    try testing.expectEqualStrings("Boot", value.get("subclass").?.string);
    try testing.expectEqualStrings("Mouse", value.get("protocol").?.string);
    try tmp.dir.writeFile(aio, .{ .sub_path = "device/serial", .data = "\xff" });
    try testing.expect((try buildUsbDevice(aio, a, device, path)) == null);
    try tmp.dir.deleteFile(aio, "device/serial");
    try tmp.dir.deleteFile(aio, "device/bDeviceProtocol");
    try testing.expect((try buildUsbDevice(aio, a, device, path)) == null);
}

test "service discovery caps the registry at max_registered_services" {
    const Mock = struct {
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            _ = raw;
            if (!std.mem.eql(u8, argv[1], "list-units")) return .{ .stdout = try alloc.dupe(u8, "active\nrunning\n"), .stderr = &.{} };
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            for (0..max_registered_services + 16) |i| {
                const line = try std.fmt.allocPrint(alloc, "moonraker-extra-{d}.service loaded active running\n", .{i});
                defer alloc.free(line);
                try out.appendSlice(alloc, line);
            }
            return .{ .stdout = try out.toOwnedSlice(alloc), .stderr = &.{} };
        }
    };
    var ctx = testCtx(testing.allocator);
    defer ctx.deinit();
    var unused: u8 = 0;
    ctx.setRunCmdFn(Mock.run, &unused);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try discoverServices(&ctx, arena.allocator());
    try testing.expectEqual(max_registered_services, ctx.services.count());
}
