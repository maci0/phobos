//! Core server API method handlers: `server.info` and `server.config`.
//!
//! Shapes mirror Moonraker exactly (vendor/moonraker/moonraker/server.py
//! `_handle_info_request` / `_handle_config_request`). `klippy_connected` /
//! `klippy_state` are live fields the KlippyCtx updates on connection-state
//! transitions; they default to the disconnected shape until Klippy connects. The
//! reported component set is `components` plus the optional ones whose config
//! section is present (`ServerInfo.addComponent`).

const std = @import("std");
const webreq = @import("../json/params.zig");
const build_options = @import("build_options");
const registry = @import("registry.zig");
const config_mod = @import("../config/confighelper.zig");
const config_backend = @import("../config/backend.zig");
const Connections = @import("connections.zig").Connections;
const jv = @import("../json/value.zig");
const unicode_case = @import("../util/unicode_case.zig");

/// `(major, minor, patch)` returned both as the `api_version` array and the
/// `api_version_string`. Matches Moonraker `API_VERSION = (1, 5, 0)`.
pub const api_version = [3]i64{ 1, 5, 0 };
pub const api_version_string = "1.5.0";

/// Components Moonraker loads without a config section. Moonraker reports
/// `list(self.components.keys())`; optional components join through
/// `ServerInfo.addComponent` when their section is configured.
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

/// Optional components phobos loads from config: update_manager,
/// octoprint_compat, feather_updates and timelapse.
const max_extra_components = 4;

/// Server-wide context shared by the core handlers. Owns the bits of state the
/// `server.info` payload needs (websocket count, warnings). Allocated and held
/// by the application for the lifetime of the process.
pub const ServerInfo = struct {
    /// Startup/runtime warning strings (may contain '\n', substituted with
    /// "<br/>" unless `raw` is requested).
    warnings: []const []const u8 = &.{},
    /// Dynamic Klippy connection state. Updated by the KlippyCtx on state
    /// transitions. Defaults match the disconnected spine.
    klippy_connected: bool = false,
    klippy_state: []const u8 = "disconnected",
    /// Parsed config (set by App after init). Null during tests/dump-api.
    cfg: ?*const config_mod.ConfigParser = null,
    /// Config file path (set by App via setConfig). Used for the `files`
    /// field in server.config response.
    config_file_path: ?[]const u8 = null,
    /// Live connection registry (set by App.httpServer). When non-null,
    /// `serverInfoHandler` queries the live websocket count.
    conns: ?*Connections = null,
    /// Live io handle (set by App.httpServer). Needed to lock the
    /// Connections mutex for count queries.
    io: ?std.Io = null,
    /// Optional component names whose config section is present, in load order.
    extra_components: [max_extra_components][]const u8 = undefined,
    extra_count: u8 = 0,
    /// Live file-manager root names. Empty means the default config/logs/gcodes
    /// list. Updated under `state_mutex` when Klippy registers more roots.
    directory_names: [8][]const u8 = .{ "", "", "", "", "", "", "", "" },
    directory_count: u8 = 0,
    /// Guards the runtime-mutated fields (klippy_connected, klippy_state) so the
    /// off-Core `server.info` handler reads a consistent snapshot while the Klippy
    /// reader updates them. A small leaf lock — not the global Core lock.
    state_mutex: std.Io.Mutex = .init,

    pub fn ctx(self: *ServerInfo) *anyopaque {
        return @ptrCast(self);
    }

    /// Report an optional component as loaded. Called once per section during
    /// config load; more than `max_extra_components` names is a programming error.
    pub fn addComponent(self: *ServerInfo, name: []const u8) void {
        self.extra_components[self.extra_count] = name;
        self.extra_count += 1;
    }

    pub fn extraComponents(self: *const ServerInfo) []const []const u8 {
        return self.extra_components[0..self.extra_count];
    }
};

/// Substitute literal newlines in `w` with "<br/>" into `alloc`-owned memory.
/// Returned slice always borrows or allocates fresh; caller owns it.
fn substituteNewlines(alloc: std.mem.Allocator, w: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, w, '\n') == null) return alloc.dupe(u8, w);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (w) |c| {
        if (c == '\n') {
            try out.appendSlice(alloc, "<br/>");
        } else {
            try out.append(alloc, c);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Build the `server.info` payload as an `std.json.Value`. Allocations are made
/// in `alloc` (caller owns; in production this is the per-request arena).
/// `websocket_count` is the live Connections count (0 when no registry is
/// wired, e.g. tests/dump-api).
pub fn buildServerInfo(info: *const ServerInfo, websocket_count: u64, raw: bool, alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;

    try obj.put(alloc, "klippy_connected", .{ .bool = info.klippy_connected });
    try obj.put(alloc, "klippy_state", .{ .string = info.klippy_state });

    var comps: std.json.Array = .init(alloc);
    for (components) |c| try comps.append(.{ .string = c });
    for (info.extraComponents()) |c| try comps.append(.{ .string = c });
    try obj.put(alloc, "components", .{ .array = comps });

    try obj.put(alloc, "failed_components", .{ .array = .init(alloc) });
    var dirs: std.json.Array = .init(alloc);
    if (info.directory_count > 0) {
        for (info.directory_names[0..info.directory_count]) |d| try dirs.append(.{ .string = d });
    } else {
        for ([_][]const u8{ "config", "logs", "gcodes" }) |d| try dirs.append(.{ .string = d });
    }
    try obj.put(alloc, "registered_directories", .{ .array = dirs });

    var warns: std.json.Array = .init(alloc);
    for (info.warnings) |w| {
        const text = if (raw) try alloc.dupe(u8, w) else try substituteNewlines(alloc, w);
        try warns.append(.{ .string = text });
    }
    try obj.put(alloc, "warnings", .{ .array = warns });

    try obj.put(alloc, "websocket_count", .{ .integer = @intCast(websocket_count) });
    try obj.put(alloc, "moonraker_version", .{ .string = build_options.moonraker_version });
    try obj.put(alloc, "missing_klippy_requirements", .{ .array = .init(alloc) });

    var api_arr: std.json.Array = .init(alloc);
    for (api_version) |v| try api_arr.append(.{ .integer = v });
    try obj.put(alloc, "api_version", .{ .array = api_arr });
    try obj.put(alloc, "api_version_string", .{ .string = api_version_string });

    return .{ .object = obj };
}

/// Build the `server.config` payload. Returns the full set of Moonraker
/// component config sections (with defaults matching stock Moonraker),
/// overlayed with the parsed `ConfigParser` data when available.
/// `orig` reflects the raw config-file values (strings, pre-coercion).
/// `files` lists config files and their sections when known.
/// When `cfg` is null (tests/dump-api), returns defaults only.
///
/// Mirror of Moonraker's `_handle_config_request` which returns every
/// component's config section with per-component defaults.
///
/// Credential-bearing option values are replaced with `********`: unlike
/// upstream, phobos must not echo plaintext credentials (mqtt bases,
/// tasmota device passwords, custom-section tokens, key files) to any
/// authenticated user via `server.config`/`orig`. Option-name match is
/// case-insensitive on the lowercased parsed name.
fn isCredentialOption(name: []const u8) bool {
    if (name.len == 0) return false;
    // Match under Unicode case folding (allocation-free, no length cap):
    // a fixed ASCII-lower buffer missed spellings Python's `str.lower`
    // maps onto a needle (Kelvin sign U+212A -> "k", so "api_<K>ey" is
    // "api_key") and returned false for names over 256 bytes, echoing
    // plaintext credentials. '_' and '-' are ASCII and cannot occur
    // inside a multi-byte UTF-8 sequence, so byte scans stay sound.
    // Any `_`- or `-`-delimited segment matching a needle redacts:
    // `auth_token_val`, `x_api_key_y`, `signing_key`, `tls_key` and
    // `api-key` all carry credential values, while benign names like
    // `job_transition_delay` contain no needle segment.
    inline for (.{ "username", "address", "port", "plain", "enable_api_key" }) |excluded| {
        if (unicode_case.eqlFoldToken(name, excluded)) return false;
    }
    inline for (.{ "password", "passwd", "pwd", "secret", "token", "apikey", "credential", "credentials", "privatekey", "authkey", "private_key", "auth_key", "api_key" }) |needle| {
        if (unicode_case.eqlFoldToken(name, needle)) return true;
    }
    {
        var pos: usize = 0;
        while (pos <= name.len) {
            const end = findSegmentEnd(name, pos);
            const segment = name[pos..end];
            inline for (.{ "password", "passwd", "pwd", "secret", "token", "apikey", "key", "credential", "credentials" }) |needle| {
                if (unicode_case.eqlFoldToken(segment, needle)) return true;
            }
            if (end >= name.len) break;
            pos = end + 1;
        }
    }
    // Value-holding file options that name a secret on disk.
    if (unicode_case.eqlFoldToken(name, "password_file") or unicode_case.eqlFoldToken(name, "secrets_path")) return true;
    return false;
}

fn findSegmentEnd(name: []const u8, start: usize) usize {
    var i = start;
    while (i < name.len) : (i += 1) {
        if (name[i] == '_' or name[i] == '-') return i;
    }
    return name.len;
}

/// True when `val` carries a credential in URL userinfo or a credential
/// query parameter (power `on_url`/`off_url`/`status_url` with embedded
/// passwords, device URLs with `?password=`). The option name itself is
/// benign (`on_url`), so the name check alone echoes the secret; scrub
/// only the credential part, keeping the rest of the URL readable.
fn urlCarriesCredential(val: []const u8) bool {
    if (findCredentialQueryValue(val) != null) return true;
    const scheme_end = std.mem.find(u8, val, "://") orelse return false;
    const after = val[scheme_end + 3 ..];
    const authority_end = std.mem.findAny(u8, after, "/?#") orelse after.len;
    const authority = after[0..authority_end];
    return std.mem.findScalar(u8, authority, '@') != null;
}

fn findCredentialQueryValue(val: []const u8) ?[]const u8 {
    var rest = val;
    while (std.mem.findScalar(u8, rest, '?')) |q| {
        const query = rest[q + 1 ..];
        var pos: usize = 0;
        while (pos < query.len) {
            const amp = std.mem.findScalarPos(u8, query, pos, '&') orelse query.len;
            const pair = query[pos..amp];
            const eq = std.mem.findScalar(u8, pair, '=');
            const pname = if (eq) |e| pair[0..e] else pair;
            inline for (.{ "password", "passwd", "pwd", "secret", "token", "api_key", "apikey", "auth", "key" }) |needle| {
                if (unicode_case.eqlFoldToken(pname, needle)) {
                    if (eq) |e| return pair[e + 1 ..];
                    return pair[pair.len..];
                }
            }
            if (amp >= query.len) break;
            pos = amp + 1;
        }
        _ = &rest;
        break;
    }
    return null;
}

/// Replace URL-embedded credentials with `********`, preserving the rest
/// of the value. Caller owns the result.
fn scrubUrlCredential(alloc: std.mem.Allocator, val: []const u8) ![]const u8 {
    if (!urlCarriesCredential(val)) return try alloc.dupe(u8, val);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var rest = val;
    // Scrub userinfo: scheme://<userinfo>@host -> scheme://********@host,
    // also JWT-style scheme://user:pass@host.
    if (std.mem.find(u8, rest, "://")) |scheme_end| {
        const after = rest[scheme_end + 3 ..];
        const authority_end = std.mem.findAny(u8, after, "/?#") orelse after.len;
        const authority = after[0..authority_end];
        if (std.mem.findScalar(u8, authority, '@')) |at| {
            try out.appendSlice(alloc, rest[0 .. scheme_end + 3]);
            try out.appendSlice(alloc, "********");
            try out.appendSlice(alloc, authority[at..]);
            rest = after[authority_end..];
        }
    }
    // Scrub credential query values.
    if (std.mem.findScalar(u8, rest, '?')) |q| {
        try out.appendSlice(alloc, rest[0 .. q + 1]);
        const query = rest[q + 1 ..];
        var pos: usize = 0;
        var first = true;
        while (pos <= query.len) {
            const amp = std.mem.findScalarPos(u8, query, pos, '&') orelse query.len;
            const pair = query[pos..@min(amp, query.len)];
            if (!first) try out.append(alloc, '&');
            first = false;
            const eq = std.mem.findScalar(u8, pair, '=');
            const pname = if (eq) |e| pair[0..e] else pair;
            var is_cred = false;
            inline for (.{ "password", "passwd", "pwd", "secret", "token", "api_key", "apikey", "auth", "key" }) |needle| {
                if (unicode_case.eqlFoldToken(pname, needle)) is_cred = true;
            }
            if (is_cred and eq != null) {
                try out.appendSlice(alloc, pair[0 .. eq.? + 1]);
                try out.appendSlice(alloc, "********");
            } else {
                try out.appendSlice(alloc, pair);
            }
            if (amp >= query.len) break;
            pos = amp + 1;
        }
    } else {
        try out.appendSlice(alloc, rest);
    }
    return out.toOwnedSlice(alloc);
}

fn redactedValue(alloc: std.mem.Allocator, option: []const u8, val: []const u8) ![]const u8 {
    if (isCredentialOption(option)) return try alloc.dupe(u8, "********");
    return scrubUrlCredential(alloc, val);
}

pub fn buildServerConfig(alloc: std.mem.Allocator, cfg: ?*const config_mod.ConfigParser, config_file_path: ?[]const u8) !std.json.Value {
    // Moonraker's exact component config defaults, extracted from the golden
    // capture of a stock Moonraker (commit 73e8d79) started without Klippy.
    // Each known section gets these defaults unless overridden by the parsed
    // config file.  Sorted alphabetically to match Moonraker serialization.
    var config_obj = try buildConfigDefaults(alloc);

    // Track which sections came from the parsed config file for the `files` field.
    var file_sections: std.ArrayList([]const u8) = .empty;

    // Overlay parsed config sections on top of defaults.
    if (cfg) |c| {
        const sections = try c.sectionNames(alloc);
        defer alloc.free(sections);
        for (sections) |sec_name| {
            try file_sections.append(alloc, try alloc.dupe(u8, sec_name));

            var sec_obj: std.json.ObjectMap = .empty;
            const opts = try c.optionNames(sec_name, alloc);
            defer alloc.free(opts);
            for (opts) |opt_name| {
                if (c.get(sec_name, opt_name)) |val| {
                    try sec_obj.put(alloc, try alloc.dupe(u8, opt_name), .{ .string = try redactedValue(alloc, opt_name, val) });
                }
            }

            // Merge: start from defaults (if any), then overlay parsed values.
            // Preserve the default's type when coercing string values from the
            // config file (matching Moonraker's get_parsed_config behaviour).
            const existing_default = config_obj.get(sec_name);
            if (existing_default != null and existing_default.? == .object) {
                var merged: std.json.ObjectMap = .empty;
                var it = existing_default.?.object.iterator();
                while (it.next()) |entry| {
                    const default_key = entry.key_ptr.*;
                    const default_val = entry.value_ptr.*;

                    // If the parsed config has this key, coerce its string
                    // value to match the default type.
                    const override_val = sec_obj.get(default_key);
                    if (override_val != null and override_val.? == .string) {
                        const final_val = try coerceStringToValue(alloc, override_val.?.string, default_val);
                        try merged.put(alloc, try alloc.dupe(u8, default_key), final_val);
                    } else {
                        try merged.put(alloc, try alloc.dupe(u8, default_key), try jv.deepCopy(alloc, default_val));
                    }
                }
                // Add any parsed keys not present in defaults.
                var oit = sec_obj.iterator();
                while (oit.next()) |entry| {
                    if (!merged.contains(entry.key_ptr.*)) {
                        try merged.put(alloc, try alloc.dupe(u8, entry.key_ptr.*), try jv.deepCopy(alloc, entry.value_ptr.*));
                    }
                }
                try config_obj.put(alloc, try alloc.dupe(u8, sec_name), .{ .object = merged });
            } else {
                try config_obj.put(alloc, try alloc.dupe(u8, sec_name), .{ .object = sec_obj });
            }
        }
    }

    // Build `orig`: raw config-file values as strings (pre-coercion), with
    // a `DEFAULT` section for any DEFAULT-annotated entries.
    var orig_obj: std.json.ObjectMap = .empty;
    try orig_obj.put(alloc, "DEFAULT", .{ .object = .empty });
    if (cfg) |c| {
        const sections = try c.sectionNames(alloc);
        defer alloc.free(sections);
        for (sections) |sec_name| {
            var sec_obj: std.json.ObjectMap = .empty;
            const opts = try c.optionNames(sec_name, alloc);
            defer alloc.free(opts);
            for (opts) |opt_name| {
                if (c.get(sec_name, opt_name)) |val| {
                    try sec_obj.put(alloc, try alloc.dupe(u8, opt_name), .{ .string = try redactedValue(alloc, opt_name, val) });
                }
            }
            try orig_obj.put(alloc, try alloc.dupe(u8, sec_name), .{ .object = sec_obj });
        }
    }

    // Build `files` array (matches Moonraker's `get_file_sections`).
    var files_arr: std.json.Array = .init(alloc);
    if (config_file_path) |path| {
        const basename = std.Io.Dir.path.basename(path);
        var fobj: std.json.ObjectMap = .empty;
        try fobj.put(alloc, "filename", .{ .string = try alloc.dupe(u8, basename) });
        var sarr: std.json.Array = .init(alloc);
        for (file_sections.items) |s| {
            try sarr.append(.{ .string = s });
        }
        try fobj.put(alloc, "sections", .{ .array = sarr });
        try files_arr.append(.{ .object = fobj });
    }

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "config", .{ .object = config_obj });
    try obj.put(alloc, "orig", .{ .object = orig_obj });
    try obj.put(alloc, "files", .{ .array = files_arr });
    return .{ .object = obj };
}

/// Build the component config section defaults matching stock Moonraker.
fn buildConfigDefaults(alloc: std.mem.Allocator) !std.json.ObjectMap {
    var obj: std.json.ObjectMap = .empty;

    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "dev_mode", .{ .bool = false });
        try sec.put(alloc, "enable_moonlight", .{ .bool = true });
        const subs: std.json.Array = .init(alloc);
        try sec.put(alloc, "subscriptions", .{ .array = subs });
        try obj.put(alloc, "announcements", .{ .object = sec });
    }
    {
        var sec: std.json.ObjectMap = .empty;
        const cd: std.json.Array = .init(alloc);
        try sec.put(alloc, "cors_domains", .{ .array = cd });
        try sec.put(alloc, "default_source", .{ .string = "moonraker" });
        try sec.put(alloc, "enable_api_key", .{ .bool = true });
        try sec.put(alloc, "force_logins", .{ .bool = false });
        try sec.put(alloc, "login_timeout", .{ .integer = 90 });
        try sec.put(alloc, "max_login_attempts", .null);
        var tc: std.json.Array = .init(alloc);
        try tc.append(.{ .string = "127.0.0.1" });
        try sec.put(alloc, "trusted_clients", .{ .array = tc });
        try obj.put(alloc, "authorization", .{ .object = sec });
    }
    {
        var sec: std.json.ObjectMap = .empty;
        // Moonraker's data_store.py defaults — UIs read these as the history
        // window length. Reporting 0 makes Mainsail's tempHistory size 0, which
        // empties its chart series and crashes its init (Object.keys on it).
        try sec.put(alloc, "gcode_store_size", .{ .integer = 1000 });
        try sec.put(alloc, "temperature_store_size", .{ .integer = 1200 });
        try obj.put(alloc, "data_store", .{ .object = sec });
    }
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "database_path", .null);
        try sec.put(alloc, "enable_database_debug", .{ .bool = false });
        try obj.put(alloc, "database", .{ .object = sec });
    }
    try obj.put(alloc, "dbus_manager", .{ .object = .empty });
    try obj.put(alloc, "extensions", .{ .object = .empty });
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "check_klipper_config_path", .{ .bool = true });
        try sec.put(alloc, "config_path", .null);
        try sec.put(alloc, "default_metadata_parser_timeout", .{ .float = 20.0 });
        try sec.put(alloc, "enable_config_write_access", .{ .bool = true });
        try sec.put(alloc, "enable_inotify_warnings", .{ .bool = true });
        try sec.put(alloc, "enable_object_processing", .{ .bool = false });
        try sec.put(alloc, "enable_observer_warnings", .{ .bool = true });
        try sec.put(alloc, "file_system_observer", .{ .string = "inotify" });
        try sec.put(alloc, "log_path", .null);
        try sec.put(alloc, "queue_gcode_uploads", .{ .bool = false });
        try obj.put(alloc, "file_manager", .{ .object = sec });
    }
    try obj.put(alloc, "history", .{ .object = .empty });
    try obj.put(alloc, "http_client", .{ .object = .empty });
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "automatic_transition", .{ .bool = false });
        try sec.put(alloc, "job_transition_delay", .{ .float = 0.01 });
        try sec.put(alloc, "job_transition_gcode", .{ .string = "" });
        try sec.put(alloc, "load_on_startup", .{ .bool = false });
        try obj.put(alloc, "job_queue", .{ .object = sec });
    }
    try obj.put(alloc, "job_state", .{ .object = .empty });
    try obj.put(alloc, "klippy_apis", .{ .object = .empty });
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "force_validation", .{ .bool = false });
        // Moonraker default; the golden capture's "none" is its configured
        // value, not the default. Must match MachineCtx.provider_name.
        try sec.put(alloc, "provider", .{ .string = "systemd_dbus" });
        try sec.put(alloc, "shutdown_action", .{ .string = "poweroff" });
        try sec.put(alloc, "sudo_password", .null);
        try sec.put(alloc, "validate_config", .{ .bool = true });
        try sec.put(alloc, "validate_service", .{ .bool = true });
        try obj.put(alloc, "machine", .{ .object = sec });
    }
    try obj.put(alloc, "proc_stats", .{ .object = .empty });
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "secrets_path", .null);
        try obj.put(alloc, "secrets", .{ .object = sec });
    }
    {
        var sec: std.json.ObjectMap = .empty;
        try sec.put(alloc, "enable_debug_logging", .{ .bool = false });
        try sec.put(alloc, "host", .{ .string = "127.0.0.1" });
        try sec.put(alloc, "klippy_uds_address", .{ .string = "/tmp/klippy_uds" });
        try sec.put(alloc, "max_upload_size", .{ .integer = 1024 });
        try sec.put(alloc, "max_websocket_connections", .{ .integer = 50 });
        try sec.put(alloc, "port", .{ .integer = 7125 });
        try sec.put(alloc, "route_prefix", .null);
        try sec.put(alloc, "ssl_certificate_path", .null);
        try sec.put(alloc, "ssl_key_path", .null);
        try sec.put(alloc, "ssl_port", .{ .integer = 7130 });
        try sec.put(alloc, "use_xheaders", .{ .bool = true });
        try obj.put(alloc, "server", .{ .object = sec });
    }
    try obj.put(alloc, "shell_command", .{ .object = .empty });
    try obj.put(alloc, "template", .{ .object = .empty });
    try obj.put(alloc, "webcam", .{ .object = .empty });

    return obj;
}

/// Coerce a string (parsed from config) to a JSON value matching the type of
/// `default_val`. Mirrors Moonraker's per-component config coercion rules.
fn coerceStringToValue(alloc: std.mem.Allocator, s: []const u8, default_val: std.json.Value) !std.json.Value {
    return switch (default_val) {
        .bool => .{ .bool = config_backend.parseBool(s) orelse {
            std.log.warn("cannot coerce '{s}' to boolean — keeping string", .{s});
            return .{ .string = try alloc.dupe(u8, s) };
        } },
        .integer => blk: {
            if (!config_mod.validSeparators(s)) return .{ .string = try alloc.dupe(u8, s) };
            var buf: [256]u8 = undefined;
            const ascii = if (s.len <= buf.len) (unicode_case.asciiDigits(s, &buf) orelse s) else s;
            break :blk .{ .integer = std.fmt.parseInt(i64, ascii, 10) catch |e| {
                std.log.warn("cannot coerce '{s}' to integer: {} — keeping string", .{ s, e });
                return .{ .string = try alloc.dupe(u8, s) };
            } };
        },
        .float => blk: {
            if (!config_mod.validSeparators(s) or config_mod.isHexFloat(s)) return .{ .string = try alloc.dupe(u8, s) };
            var buf: [512]u8 = undefined;
            const ascii = if (s.len <= buf.len) (unicode_case.asciiDigits(s, &buf) orelse s) else s;
            break :blk .{ .float = std.fmt.parseFloat(f64, ascii) catch |e| {
                std.log.warn("cannot coerce '{s}' to float: {} — keeping string", .{ s, e });
                return .{ .string = try alloc.dupe(u8, s) };
            } };
        },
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
                    // Unicode trim, matching confighelper.dupeLines (the
                    // sibling Moonraker `getlist` newline split): a NBSP-
                    // padded element must not keep its padding here.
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

pub fn serverInfoHandler(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const info: *ServerInfo = @ptrCast(@alignCast(ctx));
    // server.info is off_core (runs lock-free, in parallel). Build a local
    // snapshot: the immutable fields by reference, the Klippy-mutated fields read
    // under the leaf `state_mutex`, and the websocket count into the local (never
    // mutate the shared `info` from a concurrent read handler).
    var snap = ServerInfo{
        .warnings = info.warnings,
        .cfg = info.cfg,
        .config_file_path = info.config_file_path,
        .extra_components = info.extra_components,
        .extra_count = info.extra_count,
    };
    var websocket_count: u64 = 0;
    if (info.io) |io| {
        info.state_mutex.lockUncancelable(io);
        snap.klippy_connected = info.klippy_connected;
        snap.klippy_state = info.klippy_state;
        snap.directory_count = info.directory_count;
        snap.directory_names = info.directory_names;
        info.state_mutex.unlock(io);
        if (info.conns) |c| websocket_count = @intCast(c.count(io));
    } else {
        snap.klippy_connected = info.klippy_connected;
        snap.klippy_state = info.klippy_state;
        snap.directory_count = info.directory_count;
        snap.directory_names = info.directory_names;
    }
    return buildServerInfo(&snap, websocket_count, (try webreq.optional(bool, params, "raw")) orelse false, alloc);
}

pub fn serverConfigHandler(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const info: *const ServerInfo = @ptrCast(@alignCast(ctx));
    return buildServerConfig(alloc, info.cfg, info.config_file_path);
}

/// Register the core endpoints into a `Registry`.
pub fn registerCore(reg: *registry.Registry, info: *ServerInfo) !void {
    try reg.registerEndpoint(
        .{ .path = "/server/info", .methods = &.{.GET}, .wrap_result = true, .off_core = true },
        info.ctx(),
        serverInfoHandler,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/config", .methods = &.{.GET}, .wrap_result = true, .off_core = true },
        info.ctx(),
        serverConfigHandler,
    );
}

// --- tests ---------------------------------------------------------------

const jsonrpc = @import("../jsonrpc.zig");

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
    // configparser/Moonraker go through int()/float(): "1__0" and hex
    // floats are not numbers there, so the parsed-config coercion must
    // keep the raw string (its parse-failure fallback), not a number.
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
    try cfg.parseString("[server]\nuse_xheaders: False\n");
    const configured = (try buildServerConfig(a, &cfg, null)).object.get("config").?.object;
    try std.testing.expectEqual(false, configured.get("server").?.object.get("use_xheaders").?.bool);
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
    try std.testing.expectEqualStrings("http://host/path", try scrubUrlCredential(a, "http://host/path"));
}

test "isCredentialOption: long and non-ASCII spellings still redact" {
    // A >256-byte name ending in `_password` and Kelvin-sign spellings of
    // `api_key`/`token` must redact. The old fixed 256-byte ASCII-lower
    // buffer returned false for both, echoing plaintext credentials.
    var long_name: [259]u8 = @splat('x');
    @memcpy(long_name[250..], "_password");
    try std.testing.expect(isCredentialOption(&long_name));
    try std.testing.expect(isCredentialOption("api_\u{212a}ey"));
    try std.testing.expect(isCredentialOption("to\u{212a}en_value"));
    try std.testing.expect(!isCredentialOption("username"));
    try std.testing.expect(!isCredentialOption("plain"));
    try std.testing.expect(!isCredentialOption("caf\u{e9}_setting"));
    // Long non-credential names still pass through (no buffer cap false hit).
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
            // websocket_count, klippy spine, api version, components, and
            // the warning verbatim (raw) or newline-substituted (cooked).
            // `s.len > 0` alone let a dropped/renamed key or a swallowed
            // warning pass, since any non-empty object serializes.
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
            // Exact shape, not just non-empty: defaults carry the known
            // sections, an empty files array, and the Moonraker 0.11
            // defaults. A dropped/renamed section serializes fine and
            // would pass `s.len > 0` while breaking server.config clients.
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
