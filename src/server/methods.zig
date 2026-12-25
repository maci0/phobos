//! Core server API method handlers: `server.info` and `server.config`.
//!
//! The response fields are exactly Moonraker's (vendor/moonraker/moonraker/server.py
//! `_handle_info_request` / `_handle_config_request`). `klippy_connected` /
//! `klippy_state` are live fields the KlippyCtx updates on connection-state
//! transitions; until Klippy connects they say "disconnected". The
//! reported component set is `components` plus the optional ones whose config
//! section is present (`ServerInfo.loadSections`).

const std = @import("std");
const webreq = @import("../json/params.zig");
const jv = @import("../json/value.zig");
const jsonrpc = @import("../jsonrpc.zig");
const build_options = @import("build_options");
const registry = @import("registry.zig");
const config_mod = @import("../config/confighelper.zig");
const config_backend = @import("../config/backend.zig");
const Connections = @import("connections.zig").Connections;
const unicode_case = @import("../util/unicode_case.zig");

/// `(major, minor, patch)` returned both as the `api_version` array and the
/// `api_version_string`. Matches Moonraker `API_VERSION = (1, 5, 0)`.
pub const api_version = [3]i64{ 1, 5, 0 };
pub const api_version_string = "1.5.0";

/// Components Moonraker loads without a config section. Moonraker reports
/// `list(self.components.keys())`; optional components join through
/// `ServerInfo.loadSections` when their section is configured.
pub const components = [_][]const u8{
    "application",
    "websockets",
    "internal_transport",
    "klippy_connection",
    "database",
    "file_manager",
    "authorization",
    "klippy_apis",
    "shell_command",
    "machine",
    "data_store",
    "proc_stats",
    "job_state",
    "job_queue",
    "history",
    "http_client",
    "announcements",
    "webcam",
    "extensions",
    "secrets",
    "template",
    "dbus_manager",
    "jsonrpc",
};

/// Components that Moonraker loads for a section `[<name>]` or `[<name> ...]`.
/// Clients show power devices, sensors, the spool and more only for a reported
/// component.
pub const OptionalComponent = enum {
    analysis,
    button,
    feather_updates,
    mqtt,
    notifier,
    octoprint_compat,
    paneldue,
    power,
    sensor,
    spoolman,
    td1,
    timelapse,
    update_manager,
    wled,
    // Not implemented in phobos, so a section for one of these is a failure.
    ldap,
    simplyprint,
    zeroconf,

    const unsupported: std.EnumSet(OptionalComponent) = .initMany(&.{ .ldap, .simplyprint, .zeroconf });
};

/// Sections that are no component of their own: the server, and an option
/// group of the history component.
const other_sections = [_][]const u8{ "server", "history_field" };

/// Limits of `ServerInfo.warn`.
const max_warnings = 32;
const max_warning_bytes = 256;

/// Printer objects Moonraker expects from Klipper.
pub const KlippyRequirement = enum { display_status, pause_resume, virtual_sdcard };

pub fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |known| if (std.mem.eql(u8, known, name)) return true;
    return false;
}

/// Server-wide context shared by the core handlers. Owns the bits of state the
/// `server.info` payload needs (websocket count, warnings). Allocated and held
/// by the application for the lifetime of the process.
pub const ServerInfo = struct {
    /// Startup/runtime warning strings (may contain '\n', substituted with
    /// "<br/>" unless `raw` is requested).
    warnings: []const []const u8 = &.{},
    /// Owns `warnings` and `unknown`. Null: `warn` only logs.
    arena: ?std.mem.Allocator = null,
    /// Dynamic Klippy connection state. Updated by the KlippyCtx on state
    /// transitions. The defaults mean disconnected.
    klippy_connected: bool = false,
    klippy_state: []const u8 = "disconnected",
    /// Parsed config (set by App after init). Null during tests/dump-api.
    cfg: ?*const config_mod.ConfigParser = null,
    /// Config file path (set by App via setConfig). Used for the `files`
    /// field in server.config response.
    config_file_path: ?[]const u8 = null,
    /// Pre-serialized `server.config` JSON payload and HTTP `{"result":...}`
    /// wrapper, owned by `arena` and populated once at startup.
    cached_config_json: ?[]const u8 = null,
    cached_config_http: ?[]const u8 = null,
    /// Live connection registry (set by App.httpServer). When non-null,
    /// `serverInfoHandler` queries the live websocket count.
    conns: ?*Connections = null,
    /// Live io handle (set by App.httpServer). Needed to lock the
    /// Connections mutex for count queries.
    io: ?std.Io = null,
    /// Optional components whose config section is present.
    loaded: std.EnumSet(OptionalComponent) = .empty,
    /// Optional components whose section is present but cannot be used.
    failed: std.EnumSet(OptionalComponent) = .empty,
    /// First words, each once, of the sections phobos does not know. Borrowed
    /// from the configuration.
    unknown: []const []const u8 = &.{},
    /// Required objects the connected Klippy lacks. Guarded by `state_mutex`.
    missing_requirements: std.EnumSet(KlippyRequirement) = .empty,
    /// Live file-manager root names. Empty means the default config/logs/gcodes
    /// list. Updated under `state_mutex` when Klippy registers more roots.
    directory_names: [8][]const u8 = .{ "", "", "", "", "", "", "", "" },
    directory_count: u8 = 0,
    /// Guards the runtime-mutated fields (klippy_connected, klippy_state) so the
    /// off-Core `server.info` handler reads a consistent snapshot while the Klippy
    /// reader updates them. A small leaf lock, not the global Core lock.
    state_mutex: std.Io.Mutex = .init,

    pub fn ctx(self: *ServerInfo) *anyopaque {
        return @ptrCast(self);
    }

    /// Pre-serialize `server.config` once into `self.arena` using a temporary
    /// scratch arena for the intermediate JSON tree.
    pub fn cacheConfig(self: *ServerInfo, scratch_gpa: std.mem.Allocator) !void {
        const arena = self.arena orelse return;
        var scratch = std.heap.ArenaAllocator.init(scratch_gpa);
        defer scratch.deinit();
        const val = try buildServerConfig(scratch.allocator(), self.cfg, self.config_file_path);
        const raw = try std.json.Stringify.valueAlloc(arena, jv.StringifyValue{ .value = val }, .{});
        const prefix = "{\"result\":";
        const http = try arena.alloc(u8, prefix.len + raw.len + 1);
        @memcpy(http[0..prefix.len], prefix);
        @memcpy(http[prefix.len..][0..raw.len], raw);
        http[prefix.len + raw.len] = '}';
        self.cached_config_json = raw;
        self.cached_config_http = http;
    }

    /// Report the optional components of the configured sections, before the
    /// server accepts requests. The section names must outlive `self`.
    pub fn loadSections(self: *ServerInfo, sections: []const []const u8) error{OutOfMemory}!void {
        var unknown: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (sections) |section| {
            const word = section[0 .. std.mem.findAny(u8, section, " \t") orelse section.len];
            if (std.meta.stringToEnum(OptionalComponent, word)) |component| {
                const supported = !OptionalComponent.unsupported.contains(component);
                (if (supported) &self.loaded else &self.failed).insert(component);
                if (supported) continue;
            } else {
                if (contains(&components, word) or contains(&other_sections, word)) continue;
                if (self.arena) |arena| try unknown.put(arena, word, {});
            }
            self.warn("[{s}] is not supported", .{section});
        }
        self.unknown = unknown.keys();
    }

    /// Log a problem in the configuration and show it to clients, before the
    /// server accepts requests. Name the section, the option and the reason,
    /// never a configured value: it may be a secret. Clients see the first
    /// `max_warnings` problems, each cut after `max_warning_bytes`.
    pub fn warn(self: ?*ServerInfo, comptime format: []const u8, args: anytype) void {
        std.log.warn(format, args);
        const info = self orelse return;
        const arena = info.arena orelse return;
        if (info.warnings.len == max_warnings) return;
        var buf: [max_warning_bytes + 1]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        writer.print(format, args) catch {}; // Full: the text is cut.
        info.addWarning(arena, writer.buffered()) catch |err| std.log.warn("warning not shown to clients: {}", .{err});
    }

    /// `warn` that `section` is not loaded, with the option `cfg` refused.
    pub fn skipSection(self: ?*ServerInfo, cfg: *const config_mod.ConfigParser, section: []const u8, err: anyerror) void {
        error_text.clear();
        if (cfg.takeRejected()) |option|
            warn(self, "[{s}] not loaded: option '{s}': {s}", .{ section, option, @errorName(err) })
        else
            warn(self, "[{s}] not loaded: {s}", .{ section, @errorName(err) });
    }

    /// Report once that a loaded component cannot work. As in Moonraker it is
    /// then listed as loaded and as failed. Callable while requests are served.
    pub fn failRunning(self: *ServerInfo, io: std.Io, component: OptionalComponent, warning: []const u8) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.failed.contains(component)) return;
        self.failed.insert(component);
        const arena = self.arena orelse return;
        if (self.warnings.len == max_warnings) return;
        self.addWarning(arena, warning) catch |err| std.log.warn("warning not shown to clients: {}", .{err});
    }

    fn addWarning(self: *ServerInfo, arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!void {
        const list = try arena.alloc([]const u8, self.warnings.len + 1);
        @memcpy(list[0..self.warnings.len], self.warnings);
        list[self.warnings.len] = try arena.dupe(u8, unicode_case.truncateUtf8(text, max_warning_bytes));
        self.warnings = list;
    }

    /// Report a component as failed instead of loaded, before the server
    /// accepts requests.
    pub fn failComponent(self: *ServerInfo, component: OptionalComponent) void {
        self.loaded.remove(component);
        self.failed.insert(component);
    }
};

/// Build the `server.info` payload as an `std.json.Value`. Allocations are made
/// in `alloc` (the caller owns them; in production this is the per-request
/// arena). `websocket_count` is the live Connections count (0 without a
/// registry, e.g. in tests or dump-api).
pub fn buildServerInfo(info: *const ServerInfo, websocket_count: u64, raw: bool, alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.ensureTotalCapacity(alloc, 11);

    obj.putAssumeCapacity("klippy_connected", .{ .bool = info.klippy_connected });
    obj.putAssumeCapacity("klippy_state", .{ .string = info.klippy_state });

    var comps: std.json.Array = try .initCapacity(alloc, components.len + info.loaded.count());
    for (components) |c| comps.appendAssumeCapacity(.{ .string = c });
    var loaded = info.loaded.iterator();
    while (loaded.next()) |c| comps.appendAssumeCapacity(.{ .string = @tagName(c) });
    obj.putAssumeCapacity("components", .{ .array = comps });

    const failure_count = info.failed.count() + info.unknown.len;
    var failures: std.json.Array = if (failure_count > 0) try .initCapacity(alloc, failure_count) else .init(alloc);
    var failed = info.failed.iterator();
    while (failed.next()) |c| failures.appendAssumeCapacity(.{ .string = @tagName(c) });
    for (info.unknown) |name| failures.appendAssumeCapacity(.{ .string = name });
    obj.putAssumeCapacity("failed_components", .{ .array = failures });

    var dirs: std.json.Array = try .initCapacity(alloc, if (info.directory_count > 0) info.directory_count else 3);
    if (info.directory_count > 0) {
        for (info.directory_names[0..info.directory_count]) |d| dirs.appendAssumeCapacity(.{ .string = d });
    } else {
        for ([_][]const u8{ "config", "logs", "gcodes" }) |d| dirs.appendAssumeCapacity(.{ .string = d });
    }
    obj.putAssumeCapacity("registered_directories", .{ .array = dirs });

    var warns: std.json.Array = if (info.warnings.len > 0) try .initCapacity(alloc, info.warnings.len) else .init(alloc);
    for (info.warnings) |w| {
        const text = if (raw) try alloc.dupe(u8, w) else try std.mem.replaceOwned(u8, alloc, w, "\n", "<br/>");
        warns.appendAssumeCapacity(.{ .string = text });
    }
    obj.putAssumeCapacity("warnings", .{ .array = warns });

    obj.putAssumeCapacity("websocket_count", .{ .integer = @intCast(websocket_count) });
    obj.putAssumeCapacity("moonraker_version", .{ .string = build_options.moonraker_version });

    const missing_count = info.missing_requirements.count();
    var requirements: std.json.Array = if (missing_count > 0) try .initCapacity(alloc, missing_count) else .init(alloc);
    var missing = info.missing_requirements.iterator();
    while (missing.next()) |name| requirements.appendAssumeCapacity(.{ .string = @tagName(name) });
    obj.putAssumeCapacity("missing_klippy_requirements", .{ .array = requirements });

    var api_arr: std.json.Array = try .initCapacity(alloc, api_version.len);
    for (api_version) |v| api_arr.appendAssumeCapacity(.{ .integer = v });
    obj.putAssumeCapacity("api_version", .{ .array = api_arr });
    obj.putAssumeCapacity("api_version_string", .{ .string = api_version_string });

    return .{ .object = obj };
}

/// Credential-bearing option values are replaced with `********`: unlike
/// Moonraker, phobos must not echo plaintext credentials (mqtt bases,
/// tasmota device passwords, custom-section tokens, key files) to any
/// authenticated user via `server.config`/`orig`. Option-name match is
/// case-insensitive on the lowercased parsed name.
fn isCredentialOption(name: []const u8) bool {
    // Match under Unicode case folding: Python's `str.lower` maps e.g. the Kelvin
    // sign U+212A to "k", so "api_<K>ey" is "api_key". '_' and '-' cannot occur
    // inside a multi-byte UTF-8 sequence.
    inline for (.{ "username", "address", "port", "plain", "enable_api_key" }) |excluded| {
        if (unicode_case.eqlFoldToken(name, excluded)) return false;
    }
    // Names a secret on disk.
    if (unicode_case.eqlFoldToken(name, "secrets_path")) return true;
    // A name is redacted when any segment between `_` or `-` matches a needle:
    // `auth_token_val`, `x_api_key_y`, `signing_key` and `password_file` all
    // carry credentials, while `job_transition_delay` has no such segment.
    var segments = std.mem.tokenizeAny(u8, name, "_-");
    while (segments.next()) |segment| {
        inline for (.{ "password", "passwd", "pwd", "secret", "token", "apikey", "key", "credential", "credentials", "privatekey", "authkey" }) |needle| {
            if (unicode_case.eqlFoldToken(segment, needle)) return true;
        }
    }
    return false;
}

/// Whether URL `authority` has no userinfo to judge or ends in a port number.
fn hasValidPort(authority: []const u8) bool {
    if (std.mem.findScalar(u8, authority, '@') != null) return true;
    const host_end = if (std.mem.startsWith(u8, authority, "[")) std.mem.findScalar(u8, authority, ']') orelse 0 else 0;
    const colon = std.mem.findScalarPos(u8, authority, host_end, ':') orelse return true;
    _ = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return false;
    return true;
}

/// Replace credentials in URL userinfo and credential query values (power
/// `on_url`, device URLs with `?password=`) with `********`. Everything else is
/// kept as it is. When no `://` or `?` is present, returns `val` unchanged
/// without allocating; otherwise the caller owns the result.
fn scrubUrlCredential(alloc: std.mem.Allocator, val: []const u8) ![]const u8 {
    if (std.mem.find(u8, val, "://") == null and std.mem.findScalar(u8, val, '?') == null) {
        return val;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var rest = val;
    if (std.mem.find(u8, rest, "://")) |scheme_end| {
        const after = rest[scheme_end + 3 ..];
        var authority_end = std.mem.findAny(u8, after, "/?#") orelse after.len;
        // `user:p/ss@host`: what precedes the '/' has no valid port, so it is a
        // password with an unescaped delimiter. No client accepts such a URL,
        // but the config still shows it.
        if (!hasValidPort(after[0..authority_end])) authority_end = after.len;
        // A password may hold an unescaped '@'; the host follows the last one.
        if (std.mem.findScalarLast(u8, after[0..authority_end], '@')) |at| {
            try out.print(alloc, "{s}********", .{rest[0 .. scheme_end + 3]});
            rest = after[at..];
        }
    }
    const query_start = if (std.mem.findScalar(u8, rest, '?')) |q| q + 1 else rest.len;
    try out.appendSlice(alloc, rest[0..query_start]);
    var pairs = std.mem.splitScalar(u8, rest[query_start..], '&');
    while (pairs.next()) |pair| {
        if (pair.ptr != rest[query_start..].ptr) try out.append(alloc, '&');
        const name, _ = std.mem.cutScalar(u8, pair, '=') orelse .{ "", "" };
        if (isCredentialOption(name) or unicode_case.eqlFoldToken(name, "auth")) try out.print(alloc, "{s}=********", .{name}) else try out.appendSlice(alloc, pair);
    }
    return out.toOwnedSlice(alloc);
}

fn redactedValue(alloc: std.mem.Allocator, option: []const u8, val: []const u8) ![]const u8 {
    if (isCredentialOption(option)) return "********";
    return scrubUrlCredential(alloc, val);
}

/// Build the `server.config` payload. Returns the full set of Moonraker
/// component config sections (with defaults matching stock Moonraker),
/// overlaid with the parsed `ConfigParser` data when available.
/// `orig` holds the raw config-file values (strings, before coercion).
/// `files` lists config files and their sections when known. The result
/// borrows names from `cfg`; `alloc` is the request arena.
/// When `cfg` is null (tests/dump-api), returns defaults only.
///
/// Mirrors Moonraker's `_handle_config_request`, which returns every
/// component's config section with per-component defaults.
pub fn buildServerConfig(alloc: std.mem.Allocator, cfg: ?*const config_mod.ConfigParser, config_file_path: ?[]const u8) !std.json.Value {
    const section_names: []const []const u8 = if (cfg) |c| try c.sectionNames(alloc) else &.{};
    var config_obj: std.json.ObjectMap = .empty;
    try config_obj.ensureTotalCapacity(alloc, config_defaults.len + section_names.len);
    for (&config_defaults) |*sec| {
        config_obj.putAssumeCapacity(sec.name, .{ .object = try buildDefaultSection(alloc, sec.fields) });
    }

    // `orig`: raw config-file values as strings (before coercion).
    var orig_obj: std.json.ObjectMap = .empty;
    try orig_obj.ensureTotalCapacity(alloc, 1 + section_names.len);
    orig_obj.putAssumeCapacity("DEFAULT", .{ .object = .empty });
    var file_sections: std.json.Array = if (section_names.len > 0) try .initCapacity(alloc, section_names.len) else .init(alloc);
    if (cfg) |c| for (section_names) |name| {
        file_sections.appendAssumeCapacity(.{ .string = name });
        const option_names = try c.optionNames(name, alloc);
        var raw: std.json.ObjectMap = .empty;
        if (option_names.len > 0) try raw.ensureTotalCapacity(alloc, option_names.len);
        // Moonraker coerces a configured value to the type its component reads.
        // Mutate the freshly built default section in place when present to avoid cloning it.
        const existing_ptr = config_obj.getPtr(name);
        var section: std.json.ObjectMap = if (existing_ptr) |p| p.object else if (findOptionalSectionDefaults(name)) |fields|
            try buildDefaultSection(alloc, fields)
        else
            .empty;
        if (option_names.len > 0) try section.ensureTotalCapacity(alloc, section.count() + option_names.len);
        // Loopback is trusted only without the section (`App.setConfig`).
        if (std.mem.eql(u8, name, "authorization")) try section.put(alloc, "trusted_clients", .{ .array = .init(alloc) });
        for (option_names) |option| {
            const value = try redactedValue(alloc, option, c.get(name, option) orelse continue);
            raw.putAssumeCapacity(option, .{ .string = value });
            // Null without a value, else a number.
            if (std.mem.eql(u8, option, "max_login_attempts") and std.mem.eql(u8, name, "authorization")) {
                try section.put(alloc, option, try coerceStringToValue(alloc, value, .{ .integer = 0 }));
                continue;
            }
            // Written "0-5", unlike other lists.
            const text = if (std.mem.eql(u8, option, "refresh_window")) try std.mem.replaceOwned(u8, alloc, value, "-", ",") else value;
            try section.put(alloc, option, if (section.get(option)) |default| try coerceStringToValue(alloc, text, default) else .{ .string = value });
        }
        orig_obj.putAssumeCapacity(name, .{ .object = raw });
        if (existing_ptr) |p| {
            p.object = section;
        } else {
            config_obj.putAssumeCapacity(name, .{ .object = section });
        }
    };

    // Build `files` array (matches Moonraker's `get_file_sections`).
    const parsed_files: []const config_mod.File = if (cfg) |c| c.files.items else &.{};
    var files_arr: std.json.Array = if (parsed_files.len > 0 or config_file_path != null)
        try .initCapacity(alloc, if (parsed_files.len > 0) parsed_files.len else 1)
    else
        .init(alloc);
    if (parsed_files.len == 0) {
        if (config_file_path) |path| try appendConfigFile(alloc, &files_arr, std.Io.Dir.path.basename(path), file_sections);
    } else {
        const main_dir = std.Io.Dir.path.dirname(parsed_files[0].path) orelse "";
        for (parsed_files) |file| {
            var sections: std.json.Array = if (file.sections.items.len > 0) try .initCapacity(alloc, file.sections.items.len) else .init(alloc);
            for (file.sections.items) |name| sections.appendAssumeCapacity(.{ .string = name });
            try appendConfigFile(alloc, &files_arr, relativeTo(main_dir, file.path), sections);
        }
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.ensureTotalCapacity(alloc, 3);
    obj.putAssumeCapacity("config", .{ .object = config_obj });
    obj.putAssumeCapacity("orig", .{ .object = orig_obj });
    obj.putAssumeCapacity("files", .{ .array = files_arr });
    return .{ .object = obj };
}

fn appendConfigFile(alloc: std.mem.Allocator, files: *std.json.Array, name: []const u8, sections: std.json.Array) !void {
    var file: std.json.ObjectMap = .empty;
    try file.ensureTotalCapacity(alloc, 2);
    file.putAssumeCapacity("filename", .{ .string = name });
    file.putAssumeCapacity("sections", .{ .array = sections });
    files.appendAssumeCapacity(.{ .object = file });
}

/// `path` without the leading `dir`, or unchanged outside it.
fn relativeTo(dir: []const u8, path: []const u8) []const u8 {
    if (dir.len == 0) return path;
    const root = std.mem.trimEnd(u8, dir, "/");
    if (!std.mem.startsWith(u8, path, root) or path.len < root.len + 2 or path[root.len] != '/') return path;
    return path[root.len + 1 ..];
}

const DefaultValue = union(enum) {
    null_val,
    bool_val: bool,
    int_val: i64,
    float_val: f64,
    string_val: []const u8,
    string_array: []const []const u8,
    int_array: []const i64,

    fn toJson(self: DefaultValue, alloc: std.mem.Allocator) error{OutOfMemory}!std.json.Value {
        return switch (self) {
            .null_val => .null,
            .bool_val => |b| .{ .bool = b },
            .int_val => |i| .{ .integer = i },
            .float_val => |f| .{ .float = f },
            .string_val => |s| .{ .string = s },
            .string_array => |items| blk: {
                if (items.len == 0) break :blk .{ .array = .init(alloc) };
                var arr = try std.json.Array.initCapacity(alloc, items.len);
                for (items) |s| arr.appendAssumeCapacity(.{ .string = s });
                break :blk .{ .array = arr };
            },
            .int_array => |items| blk: {
                if (items.len == 0) break :blk .{ .array = .init(alloc) };
                var arr = try std.json.Array.initCapacity(alloc, items.len);
                for (items) |i| arr.appendAssumeCapacity(.{ .integer = i });
                break :blk .{ .array = arr };
            },
        };
    }
};

const DefaultField = struct {
    key: []const u8,
    value: DefaultValue,
};

const DefaultSection = struct {
    name: []const u8,
    fields: []const DefaultField,
};

fn buildDefaultSection(alloc: std.mem.Allocator, fields: []const DefaultField) error{OutOfMemory}!std.json.ObjectMap {
    if (fields.len == 0) return .empty;
    var map: std.json.ObjectMap = .empty;
    try map.ensureTotalCapacity(alloc, fields.len);
    for (fields) |f| {
        map.putAssumeCapacity(f.key, try f.value.toJson(alloc));
    }
    return map;
}

fn findOptionalSectionDefaults(name: []const u8) ?[]const DefaultField {
    const key = if (std.mem.startsWith(u8, name, "webcam ")) "webcam " else name;
    for (&optional_section_defaults) |*sec| {
        if (std.mem.eql(u8, sec.name, key)) return sec.fields;
    }
    return null;
}

/// Defaults of sections missing from `config_defaults`: Moonraker reports them
/// only when the section is in the file. "webcam " is for `[webcam <name>]`.
const optional_section_defaults = [_]DefaultSection{
    .{ .name = "octoprint_compat", .fields = &.{
        .{ .key = "enable_ufp", .value = .{ .bool_val = true } },
        .{ .key = "flip_h", .value = .{ .bool_val = false } },
        .{ .key = "flip_v", .value = .{ .bool_val = false } },
        .{ .key = "rotate_90", .value = .{ .bool_val = false } },
        .{ .key = "stream_url", .value = .{ .string_val = "/webcam/?action=stream" } },
        .{ .key = "webcam_enabled", .value = .{ .bool_val = true } },
    } },
    .{ .name = "update_manager", .fields = &.{
        .{ .key = "channel", .value = .null_val },
        .{ .key = "client_path", .value = .null_val },
        .{ .key = "client_repo", .value = .null_val },
        .{ .key = "enable_auto_refresh", .value = .{ .bool_val = false } },
        .{ .key = "enable_packagekit", .value = .{ .bool_val = true } },
        .{ .key = "enable_repo_debug", .value = .{ .bool_val = false } },
        .{ .key = "enable_system_updates", .value = .{ .bool_val = true } },
        .{ .key = "refresh_interval", .value = .{ .int_val = 168 } },
        .{ .key = "refresh_window", .value = .{ .int_array = &.{ 0, 5 } } },
    } },
    .{ .name = "webcam ", .fields = &.{
        .{ .key = "aspect_ratio", .value = .{ .string_val = "4:3" } },
        .{ .key = "enabled", .value = .{ .bool_val = true } },
        .{ .key = "flip_horizontal", .value = .{ .bool_val = false } },
        .{ .key = "flip_vertical", .value = .{ .bool_val = false } },
        .{ .key = "icon", .value = .{ .string_val = "mdiWebcam" } },
        .{ .key = "location", .value = .{ .string_val = "printer" } },
        .{ .key = "rotation", .value = .{ .int_val = 0 } },
        .{ .key = "service", .value = .{ .string_val = "mjpegstreamer" } },
        .{ .key = "snapshot_url", .value = .{ .string_val = "" } },
        .{ .key = "target_fps", .value = .{ .int_val = 15 } },
        .{ .key = "target_fps_idle", .value = .{ .int_val = 5 } },
    } },
};

/// Component config defaults from the golden capture of a stock Moonraker (commit
/// 73e8d79) started without Klippy, sorted as it serializes them.
///
/// `data_store` sizes are the history windows UIs read: 0 would make Mainsail's
/// tempHistory empty and crash its init. `machine.provider` must match
/// `MachineCtx.provider_name`.
const config_defaults = [_]DefaultSection{
    .{ .name = "announcements", .fields = &.{
        .{ .key = "dev_mode", .value = .{ .bool_val = false } },
        .{ .key = "enable_moonlight", .value = .{ .bool_val = true } },
        .{ .key = "subscriptions", .value = .{ .string_array = &.{} } },
    } },
    .{ .name = "authorization", .fields = &.{
        .{ .key = "cors_domains", .value = .{ .string_array = &.{} } },
        .{ .key = "default_source", .value = .{ .string_val = "moonraker" } },
        .{ .key = "enable_api_key", .value = .{ .bool_val = true } },
        .{ .key = "force_logins", .value = .{ .bool_val = false } },
        .{ .key = "login_timeout", .value = .{ .int_val = 90 } },
        .{ .key = "max_login_attempts", .value = .null_val },
        .{ .key = "trusted_clients", .value = .{ .string_array = &.{"127.0.0.1"} } },
    } },
    .{ .name = "data_store", .fields = &.{
        .{ .key = "gcode_store_size", .value = .{ .int_val = 1000 } },
        .{ .key = "temperature_store_size", .value = .{ .int_val = 1200 } },
    } },
    .{ .name = "database", .fields = &.{
        .{ .key = "database_path", .value = .null_val },
        .{ .key = "enable_database_debug", .value = .{ .bool_val = false } },
    } },
    .{ .name = "dbus_manager", .fields = &.{} },
    .{ .name = "extensions", .fields = &.{} },
    .{ .name = "file_manager", .fields = &.{
        .{ .key = "check_klipper_config_path", .value = .{ .bool_val = true } },
        .{ .key = "config_path", .value = .null_val },
        .{ .key = "default_metadata_parser_timeout", .value = .{ .float_val = 20.0 } },
        .{ .key = "enable_config_write_access", .value = .{ .bool_val = true } },
        .{ .key = "enable_inotify_warnings", .value = .{ .bool_val = true } },
        .{ .key = "enable_object_processing", .value = .{ .bool_val = false } },
        .{ .key = "enable_observer_warnings", .value = .{ .bool_val = true } },
        .{ .key = "file_system_observer", .value = .{ .string_val = "inotify" } },
        .{ .key = "log_path", .value = .null_val },
        .{ .key = "queue_gcode_uploads", .value = .{ .bool_val = false } },
    } },
    .{ .name = "history", .fields = &.{} },
    .{ .name = "http_client", .fields = &.{} },
    .{ .name = "job_queue", .fields = &.{
        .{ .key = "automatic_transition", .value = .{ .bool_val = false } },
        .{ .key = "job_transition_delay", .value = .{ .float_val = 0.01 } },
        .{ .key = "job_transition_gcode", .value = .{ .string_val = "" } },
        .{ .key = "load_on_startup", .value = .{ .bool_val = false } },
    } },
    .{ .name = "job_state", .fields = &.{} },
    .{ .name = "klippy_apis", .fields = &.{} },
    .{ .name = "machine", .fields = &.{
        .{ .key = "force_validation", .value = .{ .bool_val = false } },
        .{ .key = "provider", .value = .{ .string_val = "systemd_dbus" } },
        .{ .key = "shutdown_action", .value = .{ .string_val = "poweroff" } },
        .{ .key = "sudo_password", .value = .null_val },
        .{ .key = "validate_config", .value = .{ .bool_val = true } },
        .{ .key = "validate_service", .value = .{ .bool_val = true } },
    } },
    .{ .name = "proc_stats", .fields = &.{} },
    .{ .name = "secrets", .fields = &.{
        .{ .key = "secrets_path", .value = .null_val },
    } },
    .{ .name = "server", .fields = &.{
        .{ .key = "enable_debug_logging", .value = .{ .bool_val = false } },
        .{ .key = "host", .value = .{ .string_val = "127.0.0.1" } },
        .{ .key = "klippy_uds_address", .value = .{ .string_val = "/tmp/klippy_uds" } },
        .{ .key = "max_upload_size", .value = .{ .int_val = 1024 } },
        .{ .key = "max_websocket_connections", .value = .{ .int_val = 50 } },
        .{ .key = "port", .value = .{ .int_val = 7125 } },
        .{ .key = "route_prefix", .value = .null_val },
        .{ .key = "ssl_certificate_path", .value = .null_val },
        .{ .key = "ssl_key_path", .value = .null_val },
        .{ .key = "ssl_port", .value = .{ .int_val = 7130 } },
        .{ .key = "use_xheaders", .value = .{ .bool_val = true } },
    } },
    .{ .name = "shell_command", .fields = &.{} },
    .{ .name = "template", .fields = &.{} },
    .{ .name = "webcam", .fields = &.{} },
};

/// Coerce a string (parsed from config) to a JSON value matching the type of
/// `default_val`. Mirrors Moonraker's per-component config coercion rules.
fn coerceStringToValue(alloc: std.mem.Allocator, s: []const u8, default_val: std.json.Value) !std.json.Value {
    return switch (default_val) {
        .bool => .{ .bool = config_backend.parseBool(s) orelse {
            std.log.warn("cannot read '{s}' as a boolean; server.config keeps it as text", .{s});
            return .{ .string = try alloc.dupe(u8, s) };
        } },
        .integer => .{ .integer = config_mod.parseInt(s) catch |e| {
            std.log.warn("cannot read '{s}' as an integer: {}; server.config keeps it as text", .{ s, e });
            return .{ .string = try alloc.dupe(u8, s) };
        } },
        .float => .{ .float = config_mod.parseFloat(s) catch |e| {
            std.log.warn("cannot read '{s}' as a number: {}; server.config keeps it as text", .{ s, e });
            return .{ .string = try alloc.dupe(u8, s) };
        } },
        // A `.null` default means "unset unless configured": Moonraker's
        // `get(key, None)` returns the configured string when present, so a
        // configured path/value must echo here instead of staying null.
        .null => .{ .string = try alloc.dupe(u8, s) },
        .string => .{ .string = try alloc.dupe(u8, s) },
        .array => |arr| {
            // Split config string by newline into array elements, coercing each
            // element to match the first element's type from the default array.
            // Comma is a separator too: Moonraker operators write
            // `trusted_clients: 127.0.0.1, 10.0.0.1` and `cors_domains:
            // https://a, https://b` (the example config documents
            // "space/comma separated"), so a comma-joined line must yield
            // separate elements, not one element containing the comma.
            var result: std.json.Array = .init(alloc);
            if (s.len > 0) {
                var lines = std.mem.tokenizeAny(u8, s, " \t\r\n,");
                while (lines.next()) |line| {
                    // Unicode trim, matching confighelper.dupeLines (which splits
                    // lines for Moonraker's `getlist`): a NBSP-padded element must
                    // not keep its padding here.
                    const trimmed = unicode_case.trim(line);
                    if (trimmed.len == 0) continue;
                    // Coerce each element using the first default element as type hint.
                    const sample = if (arr.items.len > 0) arr.items[0] else null;
                    if (sample) |sample_val| {
                        try result.append(try coerceStringToValue(alloc, trimmed, sample_val));
                    } else {
                        try result.append(.{ .string = try alloc.dupe(u8, trimmed) });
                    }
                }
            }
            return .{ .array = result };
        },
        .object => |obj| if (obj.count() == 0) .{ .object = .empty } else .{ .string = try alloc.dupe(u8, s) },
        .number_string => .{ .string = try alloc.dupe(u8, s) },
    };
}

// --- handlers (registry/dispatcher entry points) -------------------------

const components_json_prefix = blk: {
    var s: []const u8 = "";
    for (components, 0..) |c, i| {
        if (i != 0) s = s ++ ",";
        s = s ++ "\"" ++ c ++ "\"";
    }
    break :blk s;
};

fn snapshotServerInfo(info: *ServerInfo) struct { snap: ServerInfo, websocket_count: u64 } {
    // Off Core: copy the fields of the answer under their own lock. A copy of the
    // whole struct would read the mutex while another task tries to take it.
    if (info.io) |io| info.state_mutex.lockUncancelable(io);
    const snap: ServerInfo = .{
        .warnings = info.warnings,
        .klippy_connected = info.klippy_connected,
        .klippy_state = info.klippy_state,
        .loaded = info.loaded,
        .failed = info.failed,
        .unknown = info.unknown,
        .missing_requirements = info.missing_requirements,
        .directory_names = info.directory_names,
        .directory_count = info.directory_count,
    };
    if (info.io) |io| info.state_mutex.unlock(io);
    const websocket_count = if (info.io) |io| (if (info.conns) |conns| conns.count(io) else 0) else 0;
    return .{ .snap = snap, .websocket_count = websocket_count };
}

fn writeJsonString(w: *std.Io.Writer, s: []const u8) error{OutOfMemory}!void {
    std.json.Stringify.encodeJsonString(s, .{}, w) catch return error.OutOfMemory;
}

fn writeWarningJsonString(w: *std.Io.Writer, text: []const u8, raw: bool) error{OutOfMemory}!void {
    if (raw or std.mem.findScalar(u8, text, '\n') == null) {
        return writeJsonString(w, text);
    }
    w.writeByte('"') catch return error.OutOfMemory;
    var rest = text;
    while (std.mem.findScalar(u8, rest, '\n')) |nl| {
        std.json.Stringify.encodeJsonStringChars(rest[0..nl], .{}, w) catch return error.OutOfMemory;
        w.writeAll("<br/>") catch return error.OutOfMemory;
        rest = rest[nl + 1 ..];
    }
    std.json.Stringify.encodeJsonStringChars(rest, .{}, w) catch return error.OutOfMemory;
    w.writeByte('"') catch return error.OutOfMemory;
}

const api_version_json = std.fmt.comptimePrint("[{d},{d},{d}]", .{ api_version[0], api_version[1], api_version[2] });

fn writeServerInfoBody(w: *std.Io.Writer, info: *const ServerInfo, websocket_count: u64, raw: bool) error{OutOfMemory}!void {
    w.writeAll("{\"klippy_connected\":") catch return error.OutOfMemory;
    w.writeAll(if (info.klippy_connected) "true" else "false") catch return error.OutOfMemory;

    w.writeAll(",\"klippy_state\":") catch return error.OutOfMemory;
    try writeJsonString(w, info.klippy_state);

    w.writeAll(",\"components\":[" ++ components_json_prefix) catch return error.OutOfMemory;
    var loaded = info.loaded.iterator();
    while (loaded.next()) |c| {
        w.writeByte(',') catch return error.OutOfMemory;
        try writeJsonString(w, @tagName(c));
    }

    w.writeAll("],\"failed_components\":[") catch return error.OutOfMemory;
    var first = true;
    var failed = info.failed.iterator();
    while (failed.next()) |c| {
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        first = false;
        try writeJsonString(w, @tagName(c));
    }
    for (info.unknown) |name| {
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        first = false;
        try writeJsonString(w, name);
    }

    w.writeAll("],\"registered_directories\":[") catch return error.OutOfMemory;
    if (info.directory_count > 0) {
        for (info.directory_names[0..info.directory_count], 0..) |d, i| {
            if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
            try writeJsonString(w, d);
        }
    } else {
        w.writeAll("\"config\",\"logs\",\"gcodes\"") catch return error.OutOfMemory;
    }

    w.writeAll("],\"warnings\":[") catch return error.OutOfMemory;
    for (info.warnings, 0..) |warn_text, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        try writeWarningJsonString(w, warn_text, raw);
    }

    w.print("],\"websocket_count\":{d},\"moonraker_version\":", .{websocket_count}) catch return error.OutOfMemory;
    try writeJsonString(w, build_options.moonraker_version);

    w.writeAll(",\"missing_klippy_requirements\":[") catch return error.OutOfMemory;
    first = true;
    var missing = info.missing_requirements.iterator();
    while (missing.next()) |name| {
        if (!first) w.writeByte(',') catch return error.OutOfMemory;
        first = false;
        try writeJsonString(w, @tagName(name));
    }

    w.writeAll("],\"api_version\":" ++ api_version_json ++ ",\"api_version_string\":\"" ++ api_version_string ++ "\"}") catch return error.OutOfMemory;
}

/// Format the `server.info` JSON payload directly into a pre-sized buffer,
/// matching `buildServerInfo`'s exact keys, types, and field order without
/// building an intermediate `std.json.Value` tree.
pub fn writeServerInfoJson(info: *const ServerInfo, websocket_count: u64, raw: bool, alloc: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 512);
    errdefer out.deinit();
    try writeServerInfoBody(&out.writer, info, websocket_count, raw);
    return out.toOwnedSlice();
}

/// Format the `server.info` payload directly wrapped as `{"result":...}` in a
/// single buffer so HTTP responses avoid a second allocation and copy.
pub fn writeServerInfoWrapped(info: *const ServerInfo, websocket_count: u64, raw: bool, alloc: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, 512);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"result\":") catch return error.OutOfMemory;
    try writeServerInfoBody(w, info, websocket_count, raw);
    w.writeByte('}') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn serverInfoHandler(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const info: *ServerInfo = @ptrCast(@alignCast(ctx));
    const s = snapshotServerInfo(info);
    return buildServerInfo(&s.snap, s.websocket_count, (try webreq.optional(bool, params, "raw")) orelse false, alloc);
}

pub fn serverInfoRawHandler(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
    const info: *ServerInfo = @ptrCast(@alignCast(ctx));
    const raw = (try webreq.optional(bool, params, "raw")) orelse false;
    const s = snapshotServerInfo(info);
    return .{ .raw_wrapped = try writeServerInfoWrapped(&s.snap, s.websocket_count, raw, alloc) };
}

pub fn serverConfigHandler(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const info: *const ServerInfo = @ptrCast(@alignCast(ctx));
    return buildServerConfig(alloc, info.cfg, info.config_file_path);
}

pub fn serverConfigRawHandler(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
    const info: *const ServerInfo = @ptrCast(@alignCast(ctx));
    if (info.cached_config_json) |raw| {
        if (info.cached_config_http) |http| return .{ .raw_cached = .{ .json = raw, .http = http } };
        return .{ .raw_json = raw };
    }
    return .{ .value = try buildServerConfig(alloc, info.cfg, info.config_file_path) };
}

/// Register the core endpoints into a `Registry`.
pub fn registerCore(reg: *registry.Registry, info: *ServerInfo) !void {
    try reg.registerEndpointRaw(
        .{ .path = "/server/info", .methods = &.{.GET}, .wrap_result = true, .off_core = true, .brief = true },
        info.ctx(),
        serverInfoHandler,
        serverInfoRawHandler,
    );
    try reg.registerEndpointRaw(
        .{ .path = "/server/config", .methods = &.{.GET}, .wrap_result = true, .off_core = true, .brief = true },
        info.ctx(),
        serverConfigHandler,
        serverConfigRawHandler,
    );
}

// --- tests ---------------------------------------------------------------

const error_text = @import("../util/error_text.zig");

test "buildServerInfo: disconnected shape and keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var info = ServerInfo{};
    const v = try buildServerInfo(&info, 0, false, a);
    const o = v.object;

    try std.testing.expectEqual(false, o.get("klippy_connected").?.bool);
    try std.testing.expectEqualStrings("disconnected", o.get("klippy_state").?.string);
    try std.testing.expectEqualStrings("1.5.0", o.get("api_version_string").?.string);

    // api_version is the array form [1,5,0].
    const arr = o.get("api_version").?.array;
    try std.testing.expectEqual(@as(usize, 3), arr.items.len);
    try std.testing.expectEqual(@as(i64, 1), arr.items[0].integer);
    try std.testing.expectEqual(@as(i64, 5), arr.items[1].integer);
    try std.testing.expectEqual(@as(i64, 0), arr.items[2].integer);

    // Empty dynamic collections present.
    try std.testing.expectEqual(@as(usize, 0), o.get("failed_components").?.array.items.len);
    {
        const rd = o.get("registered_directories").?.array;
        try std.testing.expectEqual(@as(usize, 3), rd.items.len);
        try std.testing.expectEqualStrings("config", rd.items[0].string);
        try std.testing.expectEqualStrings("logs", rd.items[1].string);
        try std.testing.expectEqualStrings("gcodes", rd.items[2].string);
    }
    try std.testing.expectEqual(@as(usize, 0), o.get("missing_klippy_requirements").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 0), o.get("warnings").?.array.items.len);

    // Components is the known set.
    try std.testing.expectEqual(components.len, o.get("components").?.array.items.len);

    try std.testing.expectEqual(@as(i64, 0), o.get("websocket_count").?.integer);
    try std.testing.expect(o.get("moonraker_version") != null);
}

test "server.info reports the component of every configured section once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var info = ServerInfo{ .arena = arena.allocator() };
    try info.loadSections(&.{ "server", "power psu", "power lamp", "spoolman", "sensor\troom", "mqtt", "simplyprint", "pwer psu", "history_field x", "webcam front", "powerful", "pwer lamp" });
    info.failComponent(.mqtt);
    const result = (try buildServerInfo(&info, 0, false, arena.allocator())).object;
    const reported = result.get("components").?.array.items[components.len..];
    try std.testing.expectEqual(@as(usize, 3), reported.len);
    for ([_][]const u8{ "power", "sensor", "spoolman" }, reported) |expected, c| try std.testing.expectEqualStrings(expected, c.string);
    const failed = result.get("failed_components").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), failed.len);
    for ([_][]const u8{ "mqtt", "simplyprint", "pwer", "powerful" }, failed) |expected, c| try std.testing.expectEqualStrings(expected, c.string);
    const warnings = result.get("warnings").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), warnings.len);
    for ([_][]const u8{ "simplyprint", "pwer psu", "powerful", "pwer lamp" }, warnings) |section, w| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.mem.print(&buf, "[{s}] is not supported", .{section}), w.string);
    }
}

test "skipSection names the refused option, failRunning reports a component once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = config_mod.ConfigParser.init(std.testing.allocator);
    defer cfg.deinit();
    var slot: ?[]const u8 = null;
    cfg.rejected = &slot;
    var info = ServerInfo{ .arena = arena.allocator() };
    try info.loadSections(&.{"mqtt"});
    info.skipSection(&cfg, "power a", cfg.reject("pin", error.InvalidPin));
    info.skipSection(&cfg, "power b", error.InvalidName);
    for (0..2) |_| info.failRunning(std.testing.io, .mqtt, "[mqtt] refused");
    try std.testing.expect(info.loaded.contains(.mqtt) and info.failed.contains(.mqtt));
    const all = try std.mem.join(arena.allocator(), "\n", info.warnings);
    try std.testing.expectEqualStrings("[power a] not loaded: option 'pin': InvalidPin\n[power b] not loaded: InvalidName\n[mqtt] refused", all);
}

test "ServerInfo.warn keeps a bounded number of warnings of bounded length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var info = ServerInfo{};
    info.warn("[a] not loaded: {d}", .{1});
    ServerInfo.warn(null, "[a] not loaded: {d}", .{1});
    try std.testing.expectEqual(@as(usize, 0), info.warnings.len);
    info.arena = arena.allocator();
    // The limit falls inside a two-byte character.
    const long: [max_warning_bytes][2]u8 = @splat("\u{e9}".*);
    info.warn("[a{s}]", .{std.mem.sliceAsBytes(&long)});
    try std.testing.expectEqual(max_warning_bytes, info.warnings[0].len);
    info.warn("[ab{s}]", .{std.mem.sliceAsBytes(&long)});
    try std.testing.expectEqual(max_warning_bytes - 1, info.warnings[1].len);
    for (0..max_warnings) |n| info.warn("[b {d}]", .{n});
    try std.testing.expectEqual(max_warnings, info.warnings.len);
    try std.testing.expectEqualStrings("[b 0]", info.warnings[2]);
}

test "fuzz ServerInfo.warn: warnings are bounded UTF-8" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var info = ServerInfo{ .arena = arena.allocator() };
            var text: [400]u8 = undefined;
            const len = smith.sliceWithHash(&text, 0);
            info.warn("{s}", .{text[0..len]});
            try std.testing.expect(info.warnings[0].len <= max_warning_bytes);
            try std.testing.expect(std.unicode.utf8ValidateSlice(info.warnings[0]));
            try std.testing.expect(std.mem.startsWith(u8, text[0..len], info.warnings[0]));
        }
    }.run, .{});
}

test "fuzz loadSections: a component is loaded or failed, never both" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var noise: [16]u8 = undefined;
            smith.bytesWithHash(&noise, 0);
            const component = smith.valueWithHash(OptionalComponent, 1);
            var buf: [64]u8 = undefined;
            const section = try std.mem.print(&buf, "{s} {s}", .{ @tagName(component), noise });
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var info = ServerInfo{ .arena = arena.allocator() };
            try info.loadSections(&.{ &noise, section, &noise });
            try std.testing.expect(info.unknown.len <= 1);
            try std.testing.expect(info.loaded.contains(component) != info.failed.contains(component));
            info.failComponent(component);
            try std.testing.expect(!info.loaded.contains(component) and info.failed.contains(component));
            try std.testing.expectEqual(@as(usize, 0), info.loaded.intersectWith(info.failed).count());
        }
    }.run, .{});
}

test "buildServerInfo: websocket count reflected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const info = ServerInfo{};
    const v = try buildServerInfo(&info, 3, false, arena.allocator());
    try std.testing.expectEqual(@as(i64, 3), v.object.get("websocket_count").?.integer);
}

test "buildServerInfo: raw=false substitutes newlines, raw=true preserves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const warns = [_][]const u8{"line one\nline two"};
    var info = ServerInfo{ .warnings = &warns };

    const cooked = try buildServerInfo(&info, 0, false, a);
    try std.testing.expectEqualStrings("line one<br/>line two", cooked.object.get("warnings").?.array.items[0].string);

    const rawv = try buildServerInfo(&info, 0, true, a);
    try std.testing.expectEqualStrings("line one\nline two", rawv.object.get("warnings").?.array.items[0].string);
}

test "server info raw parameter accepts booleans and strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var o1: std.json.ObjectMap = .empty;
    try o1.put(a, "raw", .{ .bool = true });
    try std.testing.expect((try webreq.optional(bool, .{ .object = o1 }, "raw")) orelse false);

    var o2: std.json.ObjectMap = .empty;
    try o2.put(a, "raw", .{ .string = "true" });
    try std.testing.expect((try webreq.optional(bool, .{ .object = o2 }, "raw")) orelse false);

    const o3: std.json.ObjectMap = .empty;
    try std.testing.expect(!((try webreq.optional(bool, .{ .object = o3 }, "raw")) orelse false));

    try std.testing.expect(!((try webreq.optional(bool, .null, "raw")) orelse false));
}

test "buildServerConfig: Python-invalid numeric forms stay strings" {
    // configparser/Moonraker go through int()/float(), where "1__0" and hex
    // floats are not numbers. So the parsed-config coercion must keep the raw
    // string (its parse-failure fallback), not a number.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString("[server]\nport: 1__0\n[job_queue]\njob_transition_delay: 0x1p3\n");
    const v = try buildServerConfig(a, &cfg, null);
    const config_obj = v.object.get("config").?.object;
    const port = config_obj.get("server").?.object.get("port").?;
    try std.testing.expect(port == .string);
    try std.testing.expectEqualStrings("1__0", port.string);
    const delay = config_obj.get("job_queue").?.object.get("job_transition_delay").?;
    try std.testing.expect(delay == .string);
    try std.testing.expectEqualStrings("0x1p3", delay.string);
}

test "buildServerConfig: configparser bool spellings coerce, invalid stays string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString("[server]\nuse_xheaders: yes\n");
    const v = try buildServerConfig(a, &cfg, null);
    const config_obj = v.object.get("config").?.object;
    try std.testing.expectEqual(true, config_obj.get("server").?.object.get("use_xheaders").?.bool);
    var bad = config_mod.ConfigParser.init(a);
    defer bad.deinit();
    try bad.parseString("[server]\nuse_xheaders: perhap\n");
    const bv = try buildServerConfig(a, &bad, null);
    const bad_use = bv.object.get("config").?.object.get("server").?.object.get("use_xheaders").?;
    try std.testing.expect(bad_use == .string);
    try std.testing.expectEqualStrings("perhap", bad_use.string);
}

test "buildServerConfig reports Moonraker 0.11 enable_moonlight and use_xheaders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = (try buildServerConfig(a, null, null)).object.get("config").?.object;
    try std.testing.expectEqual(true, defaults.get("announcements").?.object.get("enable_moonlight").?.bool);
    try std.testing.expectEqual(true, defaults.get("server").?.object.get("use_xheaders").?.bool);
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString("[server]\nuse_xheaders: False\n[authorization]\nmax_login_attempts: 6\n");
    const configured = (try buildServerConfig(a, &cfg, null)).object.get("config").?.object;
    try std.testing.expectEqual(false, configured.get("server").?.object.get("use_xheaders").?.bool);
    try std.testing.expectEqual(6, configured.get("authorization").?.object.get("max_login_attempts").?.integer);
    // Loopback is trusted only without the section.
    try std.testing.expectEqual(1, defaults.get("authorization").?.object.get("trusted_clients").?.array.items.len);
    try std.testing.expectEqual(0, configured.get("authorization").?.object.get("trusted_clients").?.array.items.len);
}

test "buildServerConfig defaults match enforced defaults (provider, transition delay)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = (try buildServerConfig(a, null, null)).object.get("config").?.object;
    // MachineCtx.provider_name default; the golden capture's "none" is its
    // configured value, not Moonraker's default.
    try std.testing.expectEqualStrings("systemd_dbus", defaults.get("machine").?.object.get("provider").?.string);
    // JobQueueCtx.transition_delay default.
    try std.testing.expectEqual(@as(f64, 0.01), defaults.get("job_queue").?.object.get("job_transition_delay").?.float);
}

test "buildServerConfig: options of optional sections have their type and default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString(
        \\[update_manager]
        \\refresh_window: 2-7
        \\[update_manager x]
        \\type: web
        \\[webcam  a]
        \\rotation: 180
        \\stream_url: /s
        \\[octoprint_compat]
        \\flip_h: yes
    );
    const config_obj = (try buildServerConfig(a, &cfg, null)).object.get("config").?.object;
    const update = config_obj.get("update_manager").?.object;
    try std.testing.expectEqual(2, update.get("refresh_window").?.array.items[0].integer);
    try std.testing.expectEqual(7, update.get("refresh_window").?.array.items[1].integer);
    try std.testing.expectEqual(168, update.get("refresh_interval").?.integer);
    try std.testing.expectEqual(1, config_obj.get("update_manager x").?.object.count());
    const cam = config_obj.get("webcam  a").?.object;
    try std.testing.expectEqual(180, cam.get("rotation").?.integer);
    try std.testing.expectEqual(15, cam.get("target_fps").?.integer);
    try std.testing.expectEqualStrings("/s", cam.get("stream_url").?.string);
    try std.testing.expect(config_obj.get("octoprint_compat").?.object.get("flip_h").?.bool);
    // Without their section they are not reported.
    const stock = (try buildServerConfig(a, null, null)).object.get("config").?.object;
    for ([_][]const u8{ "update_manager", "octoprint_compat", "webcam " }) |name| try std.testing.expect(!stock.contains(name));
}

test "buildServerConfig: files names every file relative to the main one" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "extra");
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include extra/*.conf]\n[b]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "extra/a.conf", .data = "[a]\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "main.conf", a);
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseFile(io, path);
    const files = (try buildServerConfig(a, &cfg, path)).object.get("files").?;
    try std.testing.expectEqualStrings(
        \\[{"filename":"main.conf","sections":["b"]},{"filename":"extra/a.conf","sections":["a"]}]
    , try std.json.Stringify.valueAlloc(a, files, .{}));
}

test "relativeTo cuts only the directory itself" {
    for ([_][3][]const u8{
        .{ "/c", "/c/a.conf", "a.conf" },
        .{ "/c", "/c/x/a.conf", "x/a.conf" },
        .{ "/", "/a.conf", "a.conf" },
        .{ "/c", "/cd/a.conf", "/cd/a.conf" },
        .{ "/c", "/c/", "/c/" },
        .{ "", "a.conf", "a.conf" },
        .{ "", "/a.conf", "/a.conf" },
    }) |case| try std.testing.expectEqualStrings(case[2], relativeTo(case[0], case[1]));
}

test "fuzz relativeTo: the result is the end of the path" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [2][16]u8 = undefined;
            const dir = buf[0][0..smith.slice(&buf[0])];
            const path = buf[1][0..smith.slice(&buf[1])];
            try std.testing.expect(std.mem.endsWith(u8, path, relativeTo(dir, path)));
        }
    }.run, .{});
}

test "buildServerConfig: credential options are redacted, others pass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = config_mod.ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString(
        \\[mqtt]
        \\username: broker-user
        \\password: hunter2-real
        \\[power tasmota]
        \\address: 10.0.0.9
        \\password: tasmota-real
        \\[custom]
        \\api_token: tok-real
        \\plain: visible
    );
    const v = try buildServerConfig(a, &cfg, null);
    const serialized = try std.json.Stringify.valueAlloc(a, v, .{});
    for ([_][]const u8{ "hunter2-real", "tasmota-real", "tok-real" }) |secret| {
        try std.testing.expect(std.mem.find(u8, serialized, secret) == null);
    }
    try std.testing.expect(std.mem.find(u8, serialized, "visible") != null);
    const orig = v.object.get("orig").?.object;
    try std.testing.expectEqualStrings("********", orig.get("mqtt").?.object.get("password").?.string);
    try std.testing.expectEqualStrings("********", orig.get("power tasmota").?.object.get("password").?.string);
    try std.testing.expectEqualStrings("********", orig.get("custom").?.object.get("api_token").?.string);
    try std.testing.expectEqualStrings("visible", orig.get("custom").?.object.get("plain").?.string);
}

test "isCredentialOption: compound and URL-embedded credentials redact" {
    try std.testing.expect(isCredentialOption("auth_token_val"));
    try std.testing.expect(isCredentialOption("signing_key"));
    try std.testing.expect(isCredentialOption("encryption_key"));
    try std.testing.expect(isCredentialOption("api-key"));
    try std.testing.expect(isCredentialOption("tls_key"));
    try std.testing.expect(isCredentialOption("x_api_key_y"));
    try std.testing.expect(!isCredentialOption("job_transition_delay"));
    try std.testing.expect(!isCredentialOption("job_transition_gcode"));
    try std.testing.expect(!isCredentialOption("enable_api_key"));
    try std.testing.expect(!isCredentialOption("config_path"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("http://********@10.0.0.9/relay/0", try scrubUrlCredential(a, "http://user:pass@10.0.0.9/relay/0"));
    try std.testing.expectEqualStrings("http://host/cm?cmnd=Power0&password=********", try scrubUrlCredential(a, "http://host/cm?cmnd=Power0&password=hunter2"));
    try std.testing.expectEqualStrings("http://********@host/", try scrubUrlCredential(a, "http://user:p@ss@host/"));
    try std.testing.expectEqualStrings("http://host/?access_token=********&auth=********&username=me", try scrubUrlCredential(a, "http://host/?access_token=abc&auth=def&username=me"));
    try std.testing.expectEqualStrings("http://host/path", try scrubUrlCredential(a, "http://host/path"));
    for ([_][]const u8{ "http://user:p/ss@host", "http://user:p?ss@host", "http://user:p#ss@host", "http://user:/pass@host", "http://user:99999/pass@host" }) |url|
        try std.testing.expectEqualStrings("http://********@host", try scrubUrlCredential(a, url));
    for ([_][]const u8{ "http://host/a@2x.png", "http://host:8080/a@2x.png", "http://[fe80::1]/a@2x.png", "http://[::1]:80/?to=a@b" }) |url|
        try std.testing.expectEqualStrings(url, try scrubUrlCredential(a, url));
}

test "fuzz scrubUrlCredential: no part of a password or token survives" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const alphabet = "@a:%=.";
            var around: [8]u8 = undefined;
            for (&around, 0..) |*c, i| c.* = alphabet[smith.valueRangeAtMostWithHash(u8, 0, alphabet.len - 1, @intCast(i))];
            const secret = try a.print("{s}S3CRET{s}", .{ around[0..4], around[4..] });
            const url = try a.print("http://user:{s}@host/path?x=1&api_token={s}&y=2", .{ secret, secret });
            try std.testing.expectEqualStrings("http://********@host/path?x=1&api_token=********&y=2", try scrubUrlCredential(a, url));
        }
    }.run, .{});
}

test "fuzz scrubUrlCredential: a password with unescaped delimiters is redacted whole" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const alphabet = "/?#x:";
            var noise: [8]u8 = undefined;
            for (&noise, 0..) |*c, i| c.* = alphabet[smith.valueRangeAtMostWithHash(u8, 0, alphabet.len - 1, @intCast(i))];
            const url = try a.print("http://user:{s}S3CRET{s}@host/path?x=1&token=S3CRET", .{ noise[0..4], noise[4..] });
            try std.testing.expectEqualStrings("http://********@host/path?x=1&token=********", try scrubUrlCredential(a, url));
        }
    }.run, .{});
}

test "isCredentialOption: long and non-ASCII spellings still redact" {
    // A >256-byte name ending in `_password` and Kelvin-sign spellings of
    // `api_key`/`token` must redact. Lowercasing ASCII in a fixed 256-byte
    // buffer would miss both and show plaintext credentials.
    var long_name: [259]u8 = @splat('x');
    @memcpy(long_name[250..], "_password");
    try std.testing.expect(isCredentialOption(&long_name));
    try std.testing.expect(isCredentialOption("api_\u{212a}ey"));
    try std.testing.expect(isCredentialOption("to\u{212a}en_value"));
    try std.testing.expect(!isCredentialOption("username"));
    try std.testing.expect(!isCredentialOption("plain"));
    try std.testing.expect(!isCredentialOption("caf\u{e9}_setting"));
    // Long names that are no credentials still pass through.
    var long_plain: [300]u8 = @splat('y');
    try std.testing.expect(!isCredentialOption(&long_plain));
}

test "buildServerConfig: shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const v = try buildServerConfig(arena.allocator(), null, null);
    const o = v.object;
    try std.testing.expect(o.get("config").? == .object);
    try std.testing.expect(o.get("orig").? == .object);
    try std.testing.expect(o.get("files").? == .array);

    // Verify all known sections are present in the null case.
    const config_obj = o.get("config").?.object;
    const known_sections = [_][]const u8{
        "announcements", "authorization", "data_store",   "database",
        "dbus_manager",  "extensions",    "file_manager", "history",
        "http_client",   "job_queue",     "job_state",    "klippy_apis",
        "machine",       "proc_stats",    "secrets",      "server",
        "shell_command", "template",      "webcam",
    };
    for (known_sections) |sec| {
        try std.testing.expect(config_obj.get(sec) != null);
        try std.testing.expect(config_obj.get(sec).? == .object);
    }
}

test "serverInfoHandler is serializable and round-trips through dispatcher" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var info = ServerInfo{};
    try d.register("server.info", info.ctx(), serverInfoHandler);

    // Handlers allocate their result tree in the request allocator; in
    // production that is a per-request arena. Mirror that here so the
    // intermediate ObjectMap/Array nodes are reclaimed.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try d.handle(
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
    , arena.allocator());

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, resp, .{});
    defer parsed.deinit();
    const result = parsed.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("1.5.0", result.get("api_version_string").?.string);
    try std.testing.expectEqual(false, result.get("klippy_connected").?.bool);
}

test "registerCore wires both endpoints" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = registry.Registry.init(alloc, &d);
    defer reg.deinit();
    var info = ServerInfo{};

    try registerCore(&reg, &info);
    try std.testing.expect(reg.lookup(.GET, "/server/info") != null);
    try std.testing.expect(reg.lookup(.GET, "/server/config") != null);
    try std.testing.expect(d.methods.get("server.info") != null);
    try std.testing.expect(d.methods.get("server.config") != null);
}

test "fuzz_methods: buildServerInfo never crashes for arbitrary warnings/raw" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var raw_bytes: [128]u8 = undefined;
            smith.bytesWithHash(&raw_bytes, 0);

            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const n = @as(usize, raw_bytes[0]) % raw_bytes.len;
            const warn = raw_bytes[0..n];
            const warns = [_][]const u8{warn};
            const info = ServerInfo{ .warnings = &warns };

            const raw_flag = (raw_bytes[1] & 1) == 0;
            const v = try buildServerInfo(&info, raw_bytes[1], raw_flag, a);

            // Must serialize without error, and carry the exact inputs:
            // websocket_count, the Klippy state, api version, components, and
            // the warning verbatim (raw) or with newlines replaced (cooked).
            // `s.len > 0` alone would accept a dropped/renamed key or a
            // lost warning, since any non-empty object serializes.
            const s = try std.json.Stringify.valueAlloc(a, v, .{});
            try std.testing.expect(s.len > 0);
            const o = v.object;
            try std.testing.expectEqual(@as(i64, raw_bytes[1]), o.get("websocket_count").?.integer);
            try std.testing.expectEqual(false, o.get("klippy_connected").?.bool);
            try std.testing.expectEqualStrings("disconnected", o.get("klippy_state").?.string);
            try std.testing.expectEqualStrings(api_version_string, o.get("api_version_string").?.string);
            try std.testing.expectEqual(@as(usize, 3), o.get("api_version").?.array.items.len);
            try std.testing.expectEqual(components.len, o.get("components").?.array.items.len);
            try std.testing.expectEqualStrings(components[0], o.get("components").?.array.items[0].string);
            const warnings = o.get("warnings").?.array;
            try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
            if (raw_flag) {
                try std.testing.expectEqualStrings(warn, warnings.items[0].string);
            } else {
                try std.testing.expect(std.mem.findScalar(u8, warnings.items[0].string, '\n') == null);
                if (std.mem.findScalar(u8, warn, '\n') == null)
                    try std.testing.expectEqualStrings(warn, warnings.items[0].string);
            }
        }
    }.run, .{});
}

test "fuzz_methods: buildServerConfig always serializes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var b: [8]u8 = undefined;
            smith.bytesWithHash(&b, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = try buildServerConfig(a, null, null);
            const s = try std.json.Stringify.valueAlloc(a, v, .{});
            try std.testing.expect(s.len > 0);
            // Check the content too: defaults carry the known sections, an
            // empty files array, and the Moonraker 0.11 defaults. With a
            // dropped/renamed section the result serializes and passes
            // `s.len > 0`, but breaks server.config clients.
            const o = v.object;
            try std.testing.expect(o.get("config").? == .object);
            try std.testing.expect(o.get("orig").? == .object);
            try std.testing.expectEqual(@as(usize, 0), o.get("files").?.array.items.len);
            const config_obj = o.get("config").?.object;
            for ([_][]const u8{ "server", "announcements", "authorization", "file_manager", "history" }) |sec| {
                try std.testing.expect(config_obj.get(sec).? == .object);
            }
            try std.testing.expectEqual(true, config_obj.get("server").?.object.get("use_xheaders").?.bool);
            try std.testing.expectEqual(true, config_obj.get("announcements").?.object.get("enable_moonlight").?.bool);
        }
    }.run, .{});
}

test "coerceStringToValue: Unicode decimal digits coerce like Python int/float" {
    const a = std.testing.allocator;
    const i = try coerceStringToValue(a, "\u{661}\u{662}", .{ .integer = 0 });
    try std.testing.expectEqual(@as(i64, 12), i.integer);
    const f = try coerceStringToValue(a, "\u{ff11}.5", .{ .float = 0 });
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), f.float, 1e-9);
}

test "coerceStringToValue: newline list elements trim Unicode whitespace" {
    const a = std.testing.allocator;
    var defaults: std.json.Array = .init(a);
    defer defaults.deinit();
    try defaults.append(.{ .string = "x" });
    const coerced = try coerceStringToValue(a, "\u{a0}caf\u{e9}\u{a0}\n\u{3000}plain \n\n", .{ .array = defaults });
    defer {
        var items = coerced.array;
        for (items.items) |item| a.free(item.string);
        items.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), coerced.array.items.len);
    try std.testing.expectEqualStrings("caf\u{e9}", coerced.array.items[0].string);
    try std.testing.expectEqualStrings("plain", coerced.array.items[1].string);
}

test "writeServerInfoJson matches buildServerInfo byte-for-byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var info: ServerInfo = .{
        .klippy_connected = true,
        .klippy_state = "ready",
        .warnings = &.{ "plain warning", "line1\nline2\n\"quoted\"\\" },
        .unknown = &.{ "bogus", "other\"x" },
        .directory_names = .{ "config", "logs", "gcodes", "timelapse", "", "", "", "" },
        .directory_count = 4,
    };
    info.loaded.insert(.power);
    info.loaded.insert(.sensor);
    info.failed.insert(.mqtt);
    info.missing_requirements.insert(.display_status);
    info.missing_requirements.insert(.virtual_sdcard);

    for ([_]bool{ false, true }) |raw| {
        const val = try buildServerInfo(&info, 7, raw, a);
        const expected = try std.json.Stringify.valueAlloc(a, jv.StringifyValue{ .value = val }, .{});
        const actual = try writeServerInfoJson(&info, 7, raw, a);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "fuzz writeServerInfoJson matches buildServerInfo" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var buf: [48]u8 = undefined;
            const n = smith.sliceWithHash(&buf, 0);
            const raw_bytes = buf[0..n];
            // Keep valid UTF-8 so both encoders compare identically.
            const text = if (std.unicode.utf8ValidateSlice(raw_bytes)) raw_bytes else "a\nb\"c\\d";
            const raw = (n & 1) != 0;
            var info: ServerInfo = .{
                .klippy_connected = (n & 2) != 0,
                .warnings = &.{text},
                .unknown = if (n > 4) &.{"extra"} else &.{},
            };
            if ((n & 4) != 0) info.loaded.insert(.power);
            if ((n & 8) != 0) info.failed.insert(.mqtt);
            if ((n & 16) != 0) info.missing_requirements.insert(.pause_resume);
            const val = try buildServerInfo(&info, @intCast(n), raw, a);
            const expected = try std.json.Stringify.valueAlloc(a, jv.StringifyValue{ .value = val }, .{});
            const actual = try writeServerInfoJson(&info, @intCast(n), raw, a);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }.run, .{});
}
