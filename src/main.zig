//! Root module: process entrypoint (`main`, after the barrel below) and
//! the public barrel that re-exports every phobos module. Importing
//! `@import("main.zig")` (or the package root) gives access to the whole
//! tree via the `pub const` aliases below; `src/app.zig` is the runtime
//! assembly point those modules wire into.
//!
//! Barrel layout (read this before adding a module): logging helpers, then
//! the re-exports (util, store, config, server, transport, json, and
//! components modules, interleaved in dependency order), then testutil
//! (test-only fixtures, incl. `test_stress`), then `app`/`oracle`.
//! Dependency direction is util/json/store (low) -> server/transport ->
//! components -> app/main (high); lower layers must not import higher ones
//! (components reach server/store via type-erased hosts/callbacks instead).
//! `main` sits after the barrel because it needs the aliases; find it with
//! `grep "pub fn main" src/main.zig`.
const std = @import("std");
const sort_strings = @import("util/sort_strings.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
/// Production log floor: `std.log.debug` is dev-only detail (the klippy
/// frame pump, per-read traces); every operational failure path logs at
/// warn or above. Pinning it here makes that contract explicit instead of
/// depending on the stdlib default, and keeps debug noise out of the
/// journal even if a future stdlib changes the default.
pub const std_options: std.Options = .{ .log_level = .info, .logFn = logFn };

/// Io handle captured at startup so `logFn` can stamp each line. `main`
/// sets it once, before any worker thread starts; before that (unit tests)
/// lines carry no timestamp rather than a fabricated one.
var log_io: ?std.Io = null;

pub fn setLogIo(handle: std.Io) void {
    log_io = handle;
}

/// `std.log` sink that escapes control bytes in the formatted message.
/// Log lines routinely embed request paths, filenames, and monitor names
/// (`{s}`), so an embedded newline must not be able to forge a new log
/// line (log injection). Formatting goes through a fixed buffer; a
/// message longer than the buffer is truncated, never allocated.
///
/// Every line is prefixed with an ISO-8601 UTC timestamp (`clock.iso8601`)
/// when an Io handle was captured: journald/syslog already stamp lines
/// they collect, but a bare stderr redirect loses all timing, which is
/// what makes "when did Klippy drop" unanswerable after the fact.
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var msg_buf: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&msg_buf);
    writer.print(format, args) catch {};
    const msg = writer.buffered();

    var ts_buf: [32]u8 = undefined;
    const timestamp: ?[]const u8 = if (log_io) |handle| clock.iso8601(handle, &ts_buf) else null;

    var err_buf: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&err_buf).terminal();
    defer std.debug.unlockStderr();
    const w = stderr.writer;
    writeLogLine(w, level.asText(), if (scope != .default) @tagName(scope) else null, timestamp, msg) catch {};
    _ = w.writeAll("\n") catch {};
    _ = w.flush() catch {};
}

/// One log line: `[<timestamp> ]<level>[(<scope>)]: <escaped message>`.
/// Split out of `logFn` so the shape is unit-testable without stderr.
fn writeLogLine(w: *std.Io.Writer, level_text: []const u8, scope_text: ?[]const u8, timestamp: ?[]const u8, msg: []const u8) !void {
    if (timestamp) |ts| {
        try w.writeAll(ts);
        try w.writeByte(' ');
    }
    try w.writeAll(level_text);
    if (scope_text) |scope| {
        try w.writeByte('(');
        try w.writeAll(scope);
        try w.writeByte(')');
    }
    try w.writeAll(": ");
    try writeEscaped(w, msg);
}

/// Write `bytes`, replacing control bytes (except tab) and DEL with
/// `\xNN` escapes so embedded newlines cannot forge log lines.
fn writeEscaped(w: *std.Io.Writer, bytes: []const u8) !void {
    for (bytes) |b| {
        if (std.ascii.isControl(b) and b != '\t') try w.print("\\x{x:0>2}", .{b}) else try w.writeByte(b);
    }
}

test "log line shape: timestamp, level, scope, escaped message" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeLogLine(&w, "warn", "http", "2026-01-02T03:04:05Z", "bad\npath");
    try std.testing.expectEqualStrings("2026-01-02T03:04:05Z warn(http): bad\\x0apath", w.buffered());
    w = .fixed(&buf);
    try writeLogLine(&w, "info", null, null, "hello");
    try std.testing.expectEqualStrings("info: hello", w.buffered());
}

test "fuzz log line: no raw control byte (except tab) reaches the sink" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var input: [64]u8 = undefined;
            smith.bytesWithHash(&input, 0);
            var output: [384]u8 = undefined;
            var w: std.Io.Writer = .fixed(&output);
            try writeLogLine(&w, "warn", "x", "2026-01-02T03:04:05Z", &input);
            for (w.buffered()) |b| try std.testing.expect(b == '\t' or b >= 0x20 and b != 0x7f);
        }
    }.run, .{});
}

pub const clock = @import("util/clock.zig");
pub const compat = @import("compat.zig");

pub const datastore = @import("store/datastore.zig");
pub const file_store = @import("store/file_store.zig");
pub const sqlite_c = @import("store/sqlite_c.zig");
pub const sqlite_store = @import("store/sqlite_store.zig");
pub const config_backend = @import("config/backend.zig");
pub const config = @import("config/confighelper.zig");
pub const listener = @import("transport/listener.zig");
pub const core = @import("server/core.zig");
pub const turn = @import("server/turn.zig");
pub const outbox = @import("server/outbox.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const json_value = @import("json/value.zig");
pub const json_params = @import("json/params.zig");
pub const json_parse = @import("json/parse.zig");
pub const registry = @import("server/registry.zig");
pub const methods = @import("server/methods.zig");
pub const zip_writer = @import("util/zip_writer.zig");
pub const sleep = @import("util/sleep.zig");
pub const replay_ledger = @import("util/replay_ledger.zig");
pub const python_float = @import("util/python_float.zig");
pub const python_repr = @import("util/python_repr.zig");
pub const error_text = @import("util/error_text.zig");
pub const rounding = @import("util/rounding.zig");
pub const tls = @import("util/tls.zig");
pub const process = @import("util/process.zig");
pub const bounded = @import("util/bounded.zig");
pub const deadline_writer = @import("util/deadline_writer.zig");
pub const socket_deadline = @import("util/socket_deadline.zig");
pub const ws_message = @import("util/ws_message.zig");
pub const uri_decode = @import("util/uri_decode.zig");
pub const klippy_frame = @import("components/klippy_frame.zig");
pub const dir_sync = @import("util/dir_sync.zig");
pub const unicode_case = @import("util/unicode_case.zig");
pub const util_host = @import("util/host.zig");
pub const file_roots = @import("components/file_roots.zig");
pub const print_config = @import("components/print_config.zig");
pub const print_start = @import("components/print_start.zig");
pub const update_source = @import("components/update_source.zig");
pub const server_enums = @import("server/enums.zig");
pub const http_transport = @import("transport/http.zig");
pub const local_socket = @import("transport/local_socket.zig");
pub const connections = @import("server/connections.zig");
pub const notify = @import("server/notify.zig");
pub const ws_transport = @import("transport/ws.zig");
pub const database_component = @import("components/database.zig");
pub const klippy_connection = @import("components/klippy_connection.zig");
pub const ws_client = @import("components/ws_client.zig");
pub const sensor_template = @import("components/sensor_template.zig");
pub const paneldue = @import("components/paneldue.zig");
pub const feather_updates = @import("components/feather_updates.zig");
pub const gcode_3mf = @import("components/gcode_3mf.zig");
pub const announcements = @import("components/announcements.zig");
pub const analysis = @import("components/analysis.zig");
pub const authorization = @import("components/authorization.zig");
pub const button = @import("components/button.zig");
pub const canbus = @import("components/canbus.zig");
pub const data_store = @import("components/data_store.zig");
pub const extensions = @import("components/extensions.zig");
pub const file_manager = @import("components/file_manager.zig");
pub const file_observer = @import("components/file_observer.zig");
pub const gcode_metadata = @import("components/gcode_metadata.zig");
pub const gpio_input = @import("components/gpio_input.zig");
pub const gpio_sysfs = @import("components/gpio_sysfs.zig");
pub const history = @import("components/history.zig");
pub const http_get = @import("components/http_get.zig");
pub const job_queue = @import("components/job_queue.zig");
pub const job_state = @import("components/job_state.zig");
pub const machine = @import("components/machine.zig");
pub const mqtt = @import("components/mqtt.zig");
pub const mqtt_client = @import("components/mqtt_client.zig");
pub const mqtt_credentials = @import("components/mqtt_credentials.zig");
pub const mqtt_proto = @import("components/mqtt_proto.zig");
pub const mqtt_status = @import("components/mqtt_status.zig");
pub const notifier = @import("components/notifier.zig");
pub const octoprint_compat = @import("components/octoprint_compat.zig");
pub const printer = @import("components/printer.zig");
pub const rss = @import("components/rss.zig");
pub const sensor = @import("components/sensor.zig");
pub const sensor_config = @import("components/sensor_config.zig");
pub const serial = @import("components/serial.zig");
pub const server_misc = @import("components/server_misc.zig");
pub const spoolman = @import("components/spoolman.zig");
pub const td1 = @import("components/td1.zig");
pub const timelapse = @import("components/timelapse.zig");
pub const update_manager = @import("components/update_manager.zig");
pub const update_net = @import("components/update_net.zig");
pub const upload_prompt = @import("components/upload_prompt.zig");
pub const usb_ids = @import("components/usb_ids.zig");
pub const video_modes = @import("components/video_modes.zig");
pub const webcam = @import("components/webcam.zig");
pub const wled = @import("components/wled.zig");
pub const zeroconf = @import("components/zeroconf.zig");
pub const power = @import("components/power.zig");
pub const testutil_server = @import("testutil/server.zig");
pub const testutil_ws_client = @import("testutil/ws_client.zig");
pub const testutil_klippy_sim = @import("testutil/klippy_sim.zig");
pub const testutil_pty = @import("testutil/pty.zig");
pub const testutil_tmp_path = @import("testutil/tmp_path.zig");
pub const testutil_mem_store = @import("testutil/mem_store.zig");
pub const testutil_ws_peer = @import("testutil/ws_peer.zig");
pub const testutil_turn_probe = @import("testutil/turn_probe.zig");
pub const test_stress = @import("testutil/test_stress.zig");
pub const app = @import("app.zig");
pub const oracle_replay = @import("oracle/replay.zig");

const usage_text =
    \\phobos: Moonraker-compatible print server
    \\
    \\Usage: phobos [options]
    \\       phobos schema [command]
    \\
    \\Options:
    \\  -c, --config <path>      Moonraker-style config file to load
    \\  -d, --data-path <path>   Absolute data directory. With no --config, loads <path>/config/moonraker.conf
    \\                           and opens <path>/database/moonraker-sql.db
    \\      --compat PROFILE     moonraker (default) or forge-x
    \\      --dump-api           Print the API surface as JSON to stdout and exit
    \\  -o, --output FMT         auto, text, or json. auto stays text on a pipe
    \\      --version            Print the phobos version and exit
    \\  -h, --help               Show this help and exit
    \\
    \\Commands:
    \\  schema [command]         Print the CLI Spec document for schema, version, dump-api, or serve
    \\
    \\Examples:
    \\  phobos --data-path ~/printer_data
    \\  phobos --compat forge-x --data-path /root/printer_data
    \\  phobos --output json --version
    \\  phobos schema serve
    \\
    \\Exit codes: 0 success (including --help and a one-shot output cut short
    \\by a closed pipe), 1 failure, 2 usage error. Full --help text goes to
    \\stdout; errors go to stderr. With --output json, the error is one JSON
    \\object as the last line on stderr: {"error":{"kind":...,
    \\"message":...,"hint":...}}.
    \\
    \\Docs and issues: https://github.com/maci0/phobos
    \\
;

const usage_hint = "run 'phobos --help' for usage";

const OutputMode = enum { auto, text, json };

/// The CLI Spec error kinds `renderSchema` declares.
const ErrorKind = enum {
    usage,
    failure,

    fn exitCode(kind: ErrorKind) u8 {
        return switch (kind) {
            .usage => 2,
            .failure => 1,
        };
    }
};

/// A reported error. `subject` is the argument or path it concerns.
const Failure = struct {
    kind: ErrorKind,
    message: []const u8,
    subject: ?[]const u8 = null,
    cause: ?anyerror = null,
    /// What exactly is wrong with the subject.
    reason: ?[]const u8 = null,
    /// Nearest known flag or command name, when the subject is a near miss.
    suggestion: ?[]const u8 = null,
    /// The other mode in a conflicting-arguments error. Kept apart from
    /// `suggestion` so the text reads "conflicts with", not "did you mean".
    conflicts_with: ?[]const u8 = null,
    hint: []const u8 = usage_hint,
};

const max_schema_filter_len = 96;

/// Parsed command line. Help, version, schema and dump-api exit before serving.
const Cli = struct {
    output: OutputMode = .auto,
    help: bool = false,
    version: bool = false,
    schema: bool = false,
    dump_api: bool = false,
    config_path: ?[]const u8 = null,
    data_path: ?[]const u8 = null,
    compatibility: compat.Profile = .moonraker,
    /// Whether `--compat` was typed (even as the default `moonraker`):
    /// version/schema reject it instead of silently ignoring it.
    compat_explicit: bool = false,
    filter_buf: [max_schema_filter_len]u8 = undefined,
    filter_len: usize = 0,

    fn schemaFilter(self: *const Cli) []const u8 {
        return self.filter_buf[0..self.filter_len];
    }

    fn appendSchemaFilter(self: *Cli, word: []const u8) error{NoSpaceLeft}!void {
        const separator = if (self.filter_len == 0) "" else " ";
        self.filter_len += (try std.mem.print(self.filter_buf[self.filter_len..], "{s}{s}", .{ separator, word })).len;
    }
};

const ParseResult = struct {
    cli: Cli,
    /// The first usage error. `-h`/`--help` anywhere clears it.
    failure: ?Failure,
};

const ValueFlag = enum { output, compat, config, data_path };

const value_flags = [_]struct { flag: ValueFlag, short: []const u8, long: []const u8, expects: []const u8 }{
    .{ .flag = .output, .short = "-o", .long = "--output", .expects = "auto, text, or json" },
    .{ .flag = .compat, .short = "", .long = "--compat", .expects = "moonraker or forge-x" },
    .{ .flag = .config, .short = "-c", .long = "--config", .expects = "a <path>" },
    .{ .flag = .data_path, .short = "-d", .long = "--data-path", .expects = "a <path>" },
};

const known_long_flags = [_][]const u8{ "--help", "--version", "--dump-api", "--output", "--compat", "--config", "--data-path" };
const known_short_flags = [_][]const u8{ "-h", "-o", "-c", "-d" };
const known_schema_commands = [_][]const u8{ "schema", "version", "dump-api", "serve" };
/// Bare-word near misses also consider the one typed command and the
/// default command name, so `schem` suggests `schema` like `--versio`
/// suggests `--version`.
const known_bare_words = [_][]const u8{ "--help", "--version", "--dump-api", "--output", "--compat", "--config", "--data-path", "schema", "serve" };

/// The nearest known name to `input` (dashes and any `=value` stripped), for
/// "did you mean" hints: a prefix match, or edit distance at most 2.
fn suggestName(input: []const u8, candidates: []const []const u8) ?[]const u8 {
    const name = std.mem.sliceTo(std.mem.trimStart(u8, input, "-"), '=');
    if (name.len == 0 or name.len > 32) return null;
    // Flags are lower-case, but `--OUTPUT`/`--HELP` are one case flip from a
    // known flag, not a stranger: match them case-insensitively when the
    // edit distance below would miss entirely. An exact match is not a near
    // miss (e.g. `-- --help`): no suggestion. A bare word (`version`) or a
    // boolean given a value (`--help=x`) does name a known flag in the wrong
    // form, so suggest its canonical spelling.
    for (candidates) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, bareName(candidate))) return if (std.mem.eql(u8, input, candidate)) null else candidate;
    }
    for (candidates) |candidate| {
        const known = bareName(candidate);
        if (name.len >= 3 and (std.mem.startsWith(u8, known, name) or std.mem.startsWith(u8, name, known))) return candidate;
    }
    // Single-character short flags (`-x`) are one edit from every known short
    // flag, so suggesting `-h` for `-x`/`-V` is noise. Only suggest for them
    // on a prefix match (handled above, e.g. `-ojson` -> `-o`).
    const single_short = name.len == 1 and candidates.len > 0 and candidates[0].len == 2 and candidates[0][0] == '-';
    if (single_short) return null;
    var best: ?[]const u8 = null;
    var best_dist: usize = 3;
    var tied = false;
    for (candidates) |candidate| {
        const dist = editDistance(name, bareName(candidate));
        if (dist < best_dist) {
            best = candidate;
            best_dist = dist;
            tied = false;
        } else if (dist == best_dist) {
            tied = true;
        }
    }
    // A tied nearest match (every one-letter short flag is distance 1 from
    // any unknown one-letter flag) points at an arbitrary candidate.
    return if (best_dist <= 2 and !tied) best else null;
}

fn bareName(flag: []const u8) []const u8 {
    return std.mem.trimStart(u8, flag, "-");
}

fn isFlagWord(word: []const u8) bool {
    return word.len > 1 and word[0] == '-';
}

/// Candidates for a mistyped word: short flags for single-dash words,
/// schema paths under `schema`, bare words against flags plus commands.
fn bareCandidates(cli: *const Cli, a: []const u8) []const []const u8 {
    if (std.mem.startsWith(u8, a, "--")) return &known_long_flags;
    if (std.mem.startsWith(u8, a, "-")) return &known_short_flags;
    return if (cli.schema) &known_schema_commands else &known_bare_words;
}

fn unsupportedFlag(comptime flag: []const u8, comptime mode: []const u8, subject: []const u8) Failure {
    return .{ .kind = .usage, .message = flag ++ " is not supported with " ++ mode, .subject = subject };
}

/// Failure for a word that is not a known flag or (under `schema`) path.
fn unknownArg(cli: *const Cli, a: []const u8) Failure {
    if (cli.schema and a.len == 0) {
        return .{ .kind = .usage, .message = "unknown command path", .subject = a, .hint = "run 'phobos schema' to list commands" };
    }
    var f: Failure = .{ .kind = .usage, .message = "unknown argument", .subject = a, .suggestion = suggestName(a, bareCandidates(cli, a)) };
    if (std.mem.eql(u8, a, "serve")) f.hint = "omit 'serve': it is the default command";
    return f;
}

fn editDistance(a: []const u8, b: []const u8) usize {
    // Callers pass a <= 32 bytes and candidates are short literals.
    var prev: [33]usize = undefined;
    var curr: [33]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (1..a.len + 1) |i| {
        curr[0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = @intFromBool(a[i - 1] != b[j - 1]);
            curr[j] = @min(prev[j] + 1, @min(curr[j - 1] + 1, prev[j - 1] + cost));
        }
        prev = curr;
    }
    return prev[b.len];
}

/// Parse arguments after argv[0]. Every argument is read before an error is
/// returned, so `-o json` and `-h` apply wherever they appear. `--` ends flag
/// parsing: later words are positional (only `schema` takes one). A flag-like
/// word after a value flag is not its value (use `--flag=value` for a path
/// starting with `-`), so `-d --help` shows help instead of serving `--help`.
fn parseArgs(args: []const []const u8) ParseResult {
    var cli: Cli = .{};
    var failure: ?Failure = null;
    var positional_only = false;
    var i: usize = 0;
    args: while (i < args.len) : (i += 1) {
        const a = args[i];
        if (cli.schema and a.len > 0 and a[0] != '-') {
            cli.appendSchemaFilter(a) catch {
                failure = failure orelse .{ .kind = .usage, .message = "command path too long", .subject = a };
            };
            continue;
        }
        if (positional_only) {
            failure = failure orelse unknownArg(&cli, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            positional_only = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            cli.help = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            cli.version = true;
        } else if (std.mem.eql(u8, a, "--dump-api")) {
            cli.dump_api = true;
        } else if (std.mem.eql(u8, a, "schema") and !cli.schema) {
            cli.schema = true;
        } else {
            inline for (value_flags) |f| {
                const inline_value = std.mem.startsWith(u8, a, f.long ++ "=");
                // Attached short values (`-ojson`, `-d/path`, `-o=json`) are
                // the POSIX spelling scripts reach for; accept them like
                // `--flag=value` instead of rejecting with a suggestion.
                const attached_short = f.short.len != 0 and a.len > f.short.len and std.mem.startsWith(u8, a, f.short);
                if (inline_value or attached_short or std.mem.eql(u8, a, f.long) or (f.short.len != 0 and std.mem.eql(u8, a, f.short))) {
                    // A following flag word is not this flag's value: report
                    // the missing value and let that word parse on its own,
                    // so `-o --help` shows help instead of a value error.
                    const separate_value = if (inline_value) a[f.long.len + 1 ..] else if (attached_short) blk: {
                        const rest = a[f.short.len..];
                        break :blk if (rest.len > 0 and rest[0] == '=') rest[1..] else rest;
                    } else if (i + 1 < args.len and !isFlagWord(args[i + 1])) next: {
                        i += 1;
                        break :next args[i];
                    } else null;
                    const value = separate_value orelse {
                        failure = failure orelse .{ .kind = .usage, .message = f.long ++ " requires " ++ f.expects };
                        continue :args;
                    };
                    const invalid: Failure = .{ .kind = .usage, .message = f.long ++ " requires " ++ f.expects, .subject = value };
                    switch (f.flag) {
                        .output => if (std.meta.stringToEnum(OutputMode, value)) |mode| {
                            cli.output = mode;
                        } else {
                            failure = failure orelse invalid;
                        },
                        .compat => if (compat.Profile.parse(value)) |profile| {
                            cli.compatibility = profile;
                            cli.compat_explicit = true;
                        } else |_| {
                            failure = failure orelse invalid;
                        },
                        .config => if (value.len == 0) {
                            failure = failure orelse invalid;
                        } else {
                            cli.config_path = value;
                        },
                        .data_path => if (value.len == 0) {
                            failure = failure orelse invalid;
                        } else {
                            cli.data_path = value;
                        },
                    }
                    continue :args;
                }
            }
            // A silently dropped flag would look like it took effect.
            failure = failure orelse unknownArg(&cli, a);
        }
    }
    // --dump-api ignores --config by construction; refuse it instead of
    // silently running as if the config had been read. Same rule for the
    // other one-shot modes: --version and schema read no config or data
    // directory, so `--config`/`--data-path` there would silently do
    // nothing (the schema document declares them only for serve, and
    // --data-path also for dump-api).
    if (failure == null and cli.dump_api and cli.config_path != null) {
        failure = unsupportedFlag("--config", "--dump-api", cli.config_path.?);
    }
    // --compat is read only by serve and --dump-api, as the schema declares.
    inline for (.{ .{ cli.version, "--version" }, .{ cli.schema, "schema" } }) |mode| {
        if (failure == null and mode[0]) {
            if (cli.config_path) |path| {
                failure = unsupportedFlag("--config", mode[1], path);
            } else if (cli.data_path) |path| {
                failure = unsupportedFlag("--data-path", mode[1], path);
            } else if (cli.compat_explicit) {
                failure = unsupportedFlag("--compat", mode[1], cli.compatibility.name());
            }
        }
    }
    // One output mode per invocation: combining two would silently drop one
    // (e.g. `--version --dump-api` printed only the version). --help is the
    // documented exception and wins over every error, conflicts included.
    if (failure == null and !cli.help) {
        const modes = [_]struct { set: bool, name: []const u8 }{
            .{ .set = cli.version, .name = "--version" },
            .{ .set = cli.schema, .name = "schema" },
            .{ .set = cli.dump_api, .name = "--dump-api" },
        };
        var first: ?[]const u8 = null;
        for (modes) |m| {
            if (!m.set) continue;
            if (first) |f| {
                failure = .{ .kind = .usage, .message = "conflicting arguments", .subject = f, .conflicts_with = m.name, .hint = "pass only one of --help, --version, schema, or --dump-api" };
                break;
            }
            first = m.name;
        }
    }
    // A relative --data-path is a usage error in the modes that accept it
    // (serve, --dump-api): App rejects it deep in startup, which used to
    // surface as a generic failure after the daemon logged its bind lines.
    // Checked last so the unsupported/conflict errors above keep precedence;
    // the version/schema checks already cover -d in those modes.
    if (failure == null) {
        if (cli.data_path) |path| {
            if (!std.Io.Dir.path.isAbsolute(path)) {
                failure = .{ .kind = .usage, .message = "--data-path requires an absolute path", .subject = path };
            }
        }
    }
    const result_failure = if (cli.help) null else failure;
    return .{ .cli = cli, .failure = result_failure };
}

/// Write `bytes` as one JSON string. A subject can be an arbitrary argv
/// word or path, so it may not be valid UTF-8: `std.json` would then
/// encode a `[]const u8` as an array of byte values, changing the field's
/// type. Invalid bytes become U+FFFD instead, so every field stays a
/// string and the envelope stays one line.
fn writeJsonString(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    const hex = "0123456789abcdef";
    try w.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        defer i += 1;
        switch (b) {
            '"', '\\' => {
                try w.writeByte('\\');
                try w.writeByte(b);
            },
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x08 => try w.writeAll("\\b"),
            0x0c => try w.writeAll("\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f, 0x7f => {
                try w.writeAll("\\u00");
                try w.writeByte(hex[b >> 4]);
                try w.writeByte(hex[b & 0xf]);
            },
            0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try w.writeByte(b),
            else => {
                const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
                if (seq_len != 0 and i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                    try w.writeAll(bytes[i .. i + seq_len]);
                    i += seq_len - 1;
                } else {
                    try w.writeAll("\\ufffd");
                }
            },
        }
    }
    try w.writeByte('"');
}

/// Render `f` for stderr: a message and hint line in text, or the CLI Spec
/// error envelope as one JSON line. Text subjects go through
/// `writeEscaped` so a subject containing a newline cannot forge a second
/// stderr line (the hint must stay the last line).
fn writeFailure(w: *std.Io.Writer, mode: OutputMode, f: Failure) std.Io.Writer.Error!void {
    switch (mode) {
        .auto, .text => {
            try w.print("phobos: error: {s}", .{f.message});
            if (f.subject) |subject| {
                try w.writeAll(": '");
                try writeEscaped(w, subject);
                try w.writeByte('\'');
            }
            if (f.reason) |reason| {
                try w.writeAll(": ");
                try writeEscaped(w, reason);
            }
            if (f.conflicts_with) |other| {
                try w.writeAll("; conflicts with '");
                try writeEscaped(w, other);
                try w.writeByte('\'');
            }
            if (f.suggestion) |suggestion| {
                try w.writeAll("; did you mean '");
                try writeEscaped(w, suggestion);
                try w.writeAll("'?");
            }
            if (f.cause) |cause| try w.print(" ({s})", .{@errorName(cause)});
            try w.print("\n{s}\n", .{f.hint});
        },
        .json => {
            try w.writeAll("{\"error\":{\"kind\":");
            try writeJsonString(w, @tagName(f.kind));
            try w.writeAll(",\"message\":");
            try writeJsonString(w, f.message);
            try w.writeAll(",\"hint\":");
            try writeJsonString(w, f.hint);
            const details = [_]struct { []const u8, ?[]const u8 }{
                .{ "subject", f.subject },
                .{ "reason", f.reason },
                .{ "cause", if (f.cause) |cause| @errorName(cause) else null },
                .{ "suggestion", f.suggestion },
                .{ "conflicts_with", f.conflicts_with },
            };
            var opening: []const u8 = ",\"details\":{";
            for (details) |detail| {
                const value = detail[1] orelse continue;
                try w.print("{s}\"{s}\":", .{ opening, detail[0] });
                try writeJsonString(w, value);
                opening = ",";
            }
            if (opening.len == 1) try w.writeByte('}');
            try w.writeAll("}}\n");
        },
    }
}

/// Report `f` on stderr and exit with its kind's code.
fn fail(mode: OutputMode, f: Failure) noreturn {
    var buf: [512]u8 = undefined;
    const stderr = std.debug.lockStderr(&buf);
    // The process exits next; a failed stderr write has nowhere to be reported.
    writeFailure(&stderr.file_writer.interface, mode, f) catch {};
    stderr.file_writer.interface.flush() catch {};
    std.debug.unlockStderr();
    std.process.exit(f.kind.exitCode());
}

/// Report a config load failure. `subject` names the resolved config file,
/// not the bare data directory: with only `-d <dir>` the file that could not
/// be read is `<dir>/config/moonraker.conf`. The process exits next, so the
/// joined path is deliberately not freed.
fn configLoadFail(mode: OutputMode, alloc: std.mem.Allocator, config_path: ?[]const u8, data_path: ?[]const u8, err: anyerror, reason: ?[]const u8) noreturn {
    const subject = config_path orelse if (data_path) |path| std.Io.Dir.path.join(alloc, &.{ path, "config", "moonraker.conf" }) catch path else null;
    // Name the ephemeral-store refusal directly: a parse-generic message
    // would send the operator hunting for a syntax error that is not there.
    const ephemeral = err == error.InvalidDatabasePath;
    fail(mode, .{
        .kind = .failure,
        .message = if (ephemeral) "[database] path ':memory:' is not durable for the daemon" else if (reason != null and err != error.ParseError) "cannot use an option of the config file" else "cannot read or parse the config file",
        .subject = subject,
        .cause = err,
        .reason = reason,
        .hint = if (ephemeral) "remove the path or point it at a file under the data path; every restart would lose the datastore" else "check the file, or pass -c/--config or -d/--data-path",
    });
}

fn schemaSelected(name: []const u8, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, name, filter)) return true;
    return name.len > filter.len and std.mem.startsWith(u8, name, filter) and name[filter.len] == ' ';
}

const SpecCmd = struct {
    name: []const u8,
    description: []const u8,
    effects: []const u8,
    body: []const u8,
};

const config_arg = "{\"name\":\"--config\",\"short\":\"-c\",\"type\":\"path\",\"required\":false,\"description\":\"Moonraker-style config file to load.\"}";
const data_path_arg = "{\"name\":\"--data-path\",\"short\":\"-d\",\"type\":\"path\",\"required\":false,\"description\":\"Absolute data directory. With no --config, loads <path>/config/moonraker.conf.\"}";
const help_arg = "{\"name\":\"--help\",\"short\":\"-h\",\"type\":\"boolean\",\"required\":false,\"description\":\"Show help and exit. Wins over every argument error.\"}";
const version_arg = "{\"name\":\"--version\",\"type\":\"boolean\",\"required\":false,\"description\":\"Print the phobos version and exit.\"}";
const dump_api_arg = "{\"name\":\"--dump-api\",\"type\":\"boolean\",\"required\":false,\"description\":\"Print the API surface as JSON to stdout and exit.\"}";
const schema_filter_arg = "{\"name\":\"command\",\"type\":\"string\",\"required\":false,\"description\":\"Command path to filter the document to (schema, version, dump-api, or serve).\"}";

fn specCmds() [4]SpecCmd {
    return .{
        .{
            .name = "schema",
            .effects = "read_only",
            .description = "Print this CLI Spec document. schema <command> returns the same document filtered to that command. Stdout stays that JSON document in every output mode.",
            .body = "\"output_kind\":\"opaque\",\"media_type\":\"application/json\",\"args\":[" ++ schema_filter_arg ++ "," ++ help_arg ++ "]",
        },
        .{
            .name = "version",
            .effects = "read_only",
            .description = "Print the phobos release: phobos <version> (<build mode>) as text, or version and build_mode fields as JSON. Typed as --version.",
            .body = "\"cardinality\":\"single\",\"output_fields\":[{\"name\":\"version\",\"type\":\"string\"},{\"name\":\"build_mode\",\"type\":\"string\"}],\"args\":[" ++ version_arg ++ "," ++ help_arg ++ "]",
        },
        .{
            .name = "dump-api",
            .effects = "read_only",
            .description = "Print the API surface as a bounded JSON document (the registered endpoint and method lists). Stdout stays that JSON document in every output mode. Does not bind a socket. Typed as --dump-api.",
            .body = "\"cardinality\":\"bounded\",\"pagination\":{\"style\":\"none\"},\"args\":[" ++ dump_api_arg ++ "," ++ data_path_arg ++ "," ++ help_arg ++ "]",
        },
        .{
            .name = "serve",
            .effects = "non_idempotent",
            .description = "Listen for Moonraker clients. The word serve is not typed. A retry is not safe.",
            .body = "\"output_kind\":\"opaque\",\"media_type\":\"text/plain\",\"args\":[" ++ config_arg ++ "," ++ data_path_arg ++ "," ++ help_arg ++ "]",
        },
    };
}

fn renderSchema(alloc: std.mem.Allocator, filter: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, "{\"clispec\":\"0.3\",\"name\":\"phobos\",\"version\":\"");
    try list.appendSlice(alloc, build_options.phobos_version);
    try list.appendSlice(alloc, "\",\"description\":\"Moonraker-compatible print server.\",\"output\":{\"tty\":\"text\",\"piped\":\"text\"},\"global_args\":[{\"name\":\"--output\",\"short\":\"-o\",\"type\":\"string\",\"required\":false,\"description\":\"auto, text, or json. auto stays text when piped.\",\"default\":\"auto\",\"enum\":[\"auto\",\"text\",\"json\"]},{\"name\":\"--compat\",\"type\":\"string\",\"required\":false,\"description\":\"Select Moonraker or Forge-X behavior.\",\"default\":\"moonraker\",\"enum\":[\"moonraker\",\"forge-x\"]}],\"commands\":[");
    var count: usize = 0;
    for (specCmds()) |cmd| {
        if (!schemaSelected(cmd.name, filter)) continue;
        if (count != 0) try list.append(alloc, ',');
        try list.print(alloc, "{{\"name\":\"{s}\",\"description\":\"{s}\",\"effects\":\"{s}\",{s}}}", .{ cmd.name, cmd.description, cmd.effects, cmd.body });
        count += 1;
    }
    if (count == 0) return error.UnknownPath;
    try list.appendSlice(alloc, "],\"errors\":[{\"kind\":\"usage\",\"exit_code\":2,\"retryable\":false,\"description\":\"The arguments are not valid.\"},{\"kind\":\"failure\",\"exit_code\":1,\"retryable\":true,\"description\":\"The command failed. For serve, the server failed to start.\"}]}\n");
    return list.toOwnedSlice(alloc);
}

/// Write to stdout with a small bounded buffer. Used for --help/--version so
/// requested output lands on stdout (parseable), not the stderr debug channel.
fn writeStdout(aio: std.Io, bytes: []const u8) !void {
    try writeOutput(std.Io.File.stdout(), aio, bytes);
}

/// Optimization mode of this binary, spelled as the `-Doptimize=` flag that
/// builds it. Printed wherever a person reads figures (version line, startup
/// log), so a Debug build cannot pass for the shipped ReleaseFast one.
inline fn optimizeModeName(optimize: std.builtin.Optimize) []const u8 {
    return switch (optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

inline fn currentOptimizeModeName() []const u8 {
    return optimizeModeName(builtin.optimize);
}

fn writeOutput(file: std.Io.File, aio: std.Io, bytes: []const u8) !void {
    var wbuf: [512]u8 = undefined;
    var sw = file.writerStreaming(aio, &wbuf);
    try sw.interface.writeAll(bytes);
    try sw.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const parsed = parseArgs(args[@min(args.len, 1)..]);
    if (parsed.failure) |f| fail(parsed.cli.output, f);
    restart_argv = args;
    run(init, &parsed.cli) catch |err| {
        // Writing requested output (`--help`/`--version`/`schema`/`--dump-api`)
        // to a pipe whose reader has gone away is not a server failure: exit 0
        // silently, as Unix filters do, instead of reporting "the server
        // stopped" on stderr and exiting 1.
        if (isBrokenPipeExit(cliMode(parsed.cli), stdoutIsPipe(), err)) std.process.exit(0);
        // One-shot modes never started a server, so "the server stopped"
        // would misdescribe e.g. `--dump-api` failing on a bad data path.
        const mode = cliMode(parsed.cli);
        const message: []const u8 = switch (mode) {
            .serve => "the server stopped",
            .help, .version, .schema, .dump_api => "cannot produce the requested output",
        };
        const hint: []const u8 = switch (mode) {
            .serve => "see the messages above; report unexpected errors at https://github.com/maci0/phobos/issues",
            .dump_api => "check --data-path, or pass --data-path with an existing directory",
            .help, .version, .schema => "report unexpected errors at https://github.com/maci0/phobos/issues",
        };
        fail(parsed.cli.output, .{
            .kind = .failure,
            .message = message,
            .subject = if (mode == .dump_api) parsed.cli.data_path else null,
            .cause = err,
            .hint = hint,
        });
    };
}

/// Which one-shot output `run` was producing when it failed, if any.
const CliMode = enum { help, version, schema, dump_api, serve };
fn cliMode(cli: Cli) CliMode {
    if (cli.help) return .help;
    if (cli.version) return .version;
    if (cli.schema) return .schema;
    if (cli.dump_api) return .dump_api;
    return .serve;
}

/// True only for a one-shot stdout write that failed because the reader went
/// away (EPIPE), in either output mode. `std.Io`'s streaming writer folds
/// EPIPE into `error.WriteFailed`, so the caller also passes whether stdout
/// is a pipe; a non-pipe WriteFailed (closed/full) and every serve failure
/// keep their existing exit-1 reporting.
fn isBrokenPipeExit(mode: CliMode, stdout_is_pipe: bool, err: anyerror) bool {
    if (mode == .serve) return false;
    if (err == error.BrokenPipe) return true;
    return err == error.WriteFailed and stdout_is_pipe;
}

/// Whether stdout is a named pipe. Only used on the error path, where the
/// threaded backend's `File.stat` would panic in Debug on a closed stdout
/// (EBADF is a programmer bug to it), and a closed stdout is exactly the
/// WriteFailed case that must stay exit 1. Any failure conservatively
/// answers false. `std.c` is the same typed-libc surface
/// `transport/listener.zig` already uses for socket options std.Io cannot
/// express; the stat result type differs per libc (Linux struct stat;
/// macOS `std.c.stat` is the stat64 function), so branch on the OS tag.
fn stdoutIsPipe() bool {
    if (builtin.os.tag == .windows) return false;
    var st = std.mem.zeroes(if (builtin.os.tag == .macos) std.c.Stat else std.os.linux.Statx);
    if (builtin.os.tag == .linux) {
        if (std.c.statx(1, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st) != 0) return false;
        return st.mode & std.c.S.IFMT == std.c.S.IFIFO;
    }
    if (std.c.fstat(1, &st) != 0) return false;
    return st.mode & std.c.S.IFMT == std.c.S.IFIFO;
}

/// A tree over the observer's bounds is served without watching it. A kernel
/// without inotify still fails startup.
fn startObserver(files: *file_manager.FileCtx) !void {
    files.startObserver() catch |err| switch (err) {
        error.ObserverWatchLimit, error.ObserverPathLimit => std.log.warn("file changes made outside phobos are not reported: {s}; exclude directories or set [file_manager] file_system_observer: none", .{@errorName(err)}),
        else => return err,
    };
}

fn run(init: std.process.Init, cli: *const Cli) !void {
    const alloc = init.gpa;
    var threaded = listener.initThreaded(alloc, init.minimal.environ);
    setLogIo(threaded.io());
    defer threaded.deinit();
    const aio = threaded.io();

    if (cli.help) return writeStdout(aio, usage_text);
    if (cli.version) {
        return switch (cli.output) {
            .json => writeStdout(aio, "{\"version\":\"" ++ build_options.phobos_version ++ "\",\"build_mode\":\"" ++ currentOptimizeModeName() ++ "\"}\n"),
            .auto, .text => writeStdout(aio, comptime "phobos " ++ build_options.phobos_version ++ " (" ++ currentOptimizeModeName() ++ ")\n"),
        };
    }
    if (cli.schema) {
        const doc = renderSchema(alloc, cli.schemaFilter()) catch |err| switch (err) {
            error.UnknownPath => fail(cli.output, .{ .kind = .usage, .message = "unknown command path", .subject = cli.schemaFilter(), .suggestion = suggestName(cli.schemaFilter(), &known_schema_commands), .hint = "run 'phobos schema' to list commands" }),
            else => return err,
        };
        defer alloc.free(doc);
        return writeStdout(aio, doc);
    }

    const data_path = cli.data_path;
    if (cli.dump_api) return dumpApi(alloc, aio, data_path, init.environ_map.get("TMPDIR"), cli.compatibility);

    var startup = StartupConfig.load(alloc, aio, cli.config_path, data_path) catch |err| {
        const reason = error_text.take(err);
        configLoadFail(cli.output, alloc, cli.config_path, data_path, err, if (reason) |r| r.text else null);
    };
    defer startup.deinit();
    std.log.info("bind host='{s}' port={d} version={s} mode={s}", .{ startup.host, startup.port, build_options.phobos_version, currentOptimizeModeName() });
    std.log.info("datastore backend={s} path={s}", .{ @tagName(startup.backend), startup.db_path orelse "(data path)" });
    if (data_path) |dp| std.log.info("data path={s}", .{dp});
    var server_app = startup.createApp(aio, data_path, init.environ_map.get("HOME"), init.environ_map.get("TMPDIR"), cli.compatibility) catch |err| {
        const reason = error_text.take(err) orelse return err;
        configLoadFail(cli.output, alloc, cli.config_path, data_path, err, reason.text);
    };
    defer server_app.deinit(aio);
    try server_app.update_ctx.setGitEnvironment(init.environ_map);

    var srv = server_app.httpServer(aio);
    try server_app.analysis_ctx.start(aio, startup.host, startup.port);
    // Validate bindings before any initial power state can start a service.
    // Moonraker marks the power component failed here and keeps serving.
    server_app.power_ctx.validateBoundServices(alloc) catch |err|
        std.log.warn("[power] service bindings are invalid: {s}", .{@errorName(err)});
    server_app.core.run(aio, @import("components/power.zig").PowerCtx.applyInitialStates, .{server_app.power_ctx});
    try server_app.power_ctx.startTimerWorker();
    server_app.button_ctx.start(aio);
    server_app.machine_ctx.startServicePolling();
    try server_app.machine_ctx.startUsbIdsUpdate(false);

    // Start the background Klippy Unix-socket bridge. Only the real daemon
    // path calls start(); tests go through App.init/httpServer which only
    // calls setIo() so no background task is spawned during testing.
    server_app.data_store_ctx.startSampling(aio);
    try server_app.klippy_ctx.start();
    try server_app.sensor_ctx.startSampler();
    try startObserver(server_app.file_ctx);
    try server_app.announcements_ctx.startWorkers();
    try server_app.update_ctx.startWorkers();
    // Moonraker fetches announcements at startup; the refresh worker first
    // waits its interval. Fetch in the background so the listener starts now.
    var startup_announcements = try aio.concurrent(refreshAnnouncements, .{ &server_app, aio });
    defer startup_announcements.cancel(aio);

    var tcp_listener = listener.Listener.bind(aio, startup.host, startup.port) catch |err| fail(cli.output, .{
        .kind = .failure,
        .message = "cannot listen on the [server] host and port shown above",
        .subject = startup.host,
        .cause = err,
        .hint = "stop the other API daemon on this port, or change [server] port",
    });
    defer tcp_listener.deinit(aio);

    std.log.info("listening on http://{s}:{d}", .{ startup.host, startup.port });
    stopAcceptingOnTerm(tcp_listener.server.socket.handle);
    // serveWith already warns on the accept-loop faults it returns, but an
    // error reaching here without that line (spawn/concurrency failure in
    // client reaping) must not end the daemon on a bare stack dump: log it
    // with the bind address, then fail like the bind error above.
    tcp_listener.reserve_handler = http_transport.reserveHandler;
    tcp_listener.on_stop = http_transport.onStop;
    term_app = &server_app;
    server_app.core.run(aio, setRestart, .{&server_app});
    tcp_listener.on_overdue = exitOverdue;
    // After the TCP port, which a second daemon on this data path cannot bind.
    var local_listener = if (data_path) |path| openLocalSocket(aio, path) else null;
    defer if (local_listener) |*local| local.deinit(aio);
    var local_serving = if (local_listener) |*local| try aio.concurrent(serveLocalSocket, .{ local, aio, &srv }) else null;
    tcp_listener.serveWith(aio, @ptrCast(&srv), http_transport.connHandler) catch |err| {
        std.log.err("http listener on {s}:{d} serving failed: {s}", .{ startup.host, startup.port, @errorName(err) });
        fail(cli.output, .{
            .kind = .failure,
            .message = "http listener stopped serving",
            .subject = startup.host,
            .cause = err,
            .hint = "check the log above for the accept-loop fault; see journalctl/syslog for the daemon's previous lines",
        });
    };
    if (local_serving) |*serving| serving.cancel(aio);
    exitAfterStop();
}

/// Moonraker's local socket under `data_path`. Like Moonraker, phobos serves
/// without it when it cannot be created.
fn openLocalSocket(aio: std.Io, data_path: []const u8) ?listener.Listener {
    var local = local_socket.listen(aio, data_path) catch |err| {
        std.log.warn("local socket " ++ local_socket.sub_path ++ " under the data path is not available: {s}", .{@errorName(err)});
        return null;
    };
    local.on_overdue = exitOverdue;
    return local;
}

fn serveLocalSocket(local: *listener.Listener, aio: std.Io, srv: *http_transport.Server) void {
    local.serveWith(aio, @ptrCast(srv), local_socket.connHandler) catch |err|
        std.log.warn("local socket stopped serving: {s}", .{@errorName(err)});
}

/// The App whose running job `exitAfterStop` records.
var term_app: *app.App = undefined;

/// Record the running job and exit without joining the component workers: they
/// could wait on a network timeout, and a restart needs the port. Core stays
/// held, so a second caller cannot record the job again.
///
/// `server.restart` replaces the process image, so the process id stays the
/// same and no service manager is needed. Every descriptor but the standard
/// streams closes on exec. A SIGTERM received meanwhile wins.
fn exitAfterStop() noreturn {
    const io = term_app.machine_ctx.clock_io;
    term_app.core.lock(io);
    term_app.recordExitLocked();
    // A SIGTERM from here on ends the process.
    std.posix.sigaction(.TERM, &.{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    if (term_received.load(.acquire) or !restart_requested.load(.acquire)) {
        std.log.info("exiting on SIGTERM", .{});
        std.process.exit(0);
    }
    std.log.info("restarting", .{});
    const err = std.process.replace(io, .{ .argv = @ptrCast(restart_argv) });
    std.log.err("restart failed, cannot run '{s}': {t}", .{ restart_argv[0], err });
    std.process.exit(1);
}

/// The arguments of this process, for `server.restart`.
var restart_argv: []const [:0]const u8 = &.{};
var restart_requested: std.atomic.Value(bool) = .init(false);
var term_received: std.atomic.Value(bool) = .init(false);

/// Runs under Core, like `server.restart`.
fn setRestart(server_app: *app.App) void {
    server_app.server_misc_ctx.on_restart = requestRestart;
}

/// End the accept loop like SIGTERM; `exitAfterStop` then restarts.
fn requestRestart() void {
    restart_requested.store(true, .release);
    _ = std.c.shutdown(term_socket, std.c.SHUT.RDWR);
}

/// `Listener.on_overdue`.
fn exitOverdue() void {
    std.log.warn("connections are still open, exiting without them", .{});
    exitAfterStop();
}

/// Listening socket of the accept loop SIGTERM ends.
var term_socket: std.posix.fd_t = undefined;

/// Make the next SIGTERM end the accept loop on `socket`; a second one kills
/// the process. shutdown(2) is async-signal-safe and wakes a blocked accept(2).
fn stopAcceptingOnTerm(socket: std.posix.fd_t) void {
    term_socket = socket;
    std.posix.sigaction(.TERM, &.{
        .handler = .{ .handler = struct {
            fn handle(_: std.posix.SIG) callconv(.c) void {
                term_received.store(true, .release);
                _ = std.c.shutdown(term_socket, std.c.SHUT.RDWR);
            }
        }.handle },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.RESETHAND,
    }, null);
}

/// Fetch every announcement feed once, under Core like the refresh worker.
/// A failed fetch is logged; the worker retries on its interval.
fn refreshAnnouncements(server_app: *app.App, aio: std.Io) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    _ = server_app.core.run(aio, announcements.handleUpdate, .{ @as(*anyopaque, server_app.announcements_ctx), std.json.Value.null, arena.allocator() }) catch |err|
        std.log.warn("startup announcements refresh failed: {s}", .{@errorName(err)});
}

/// Owns the startup file snapshot until createApp transfers its parser to App.
const StartupConfig = struct {
    alloc: std.mem.Allocator,
    cfg: ?*config.ConfigParser = null,
    path: ?[]u8 = null,
    host: []const u8 = "127.0.0.1",
    port: u16 = 7125,
    backend: app.StoreBackend = .sqlite,
    db_path: ?[]const u8 = null,

    fn load(alloc: std.mem.Allocator, aio: std.Io, explicit_path: ?[]const u8, data_path: ?[]const u8) !StartupConfig {
        var result: StartupConfig = .{ .alloc = alloc };
        errdefer result.deinit();
        result.path = if (explicit_path) |path|
            try alloc.dupe(u8, path)
        else if (data_path) |path|
            try std.Io.Dir.path.join(alloc, &.{ path, "config", "moonraker.conf" })
        else
            return result;
        const cfg = try alloc.create(config.ConfigParser);
        cfg.* = config.ConfigParser.init(alloc);
        result.cfg = cfg;
        try cfg.parseFile(aio, result.path.?);
        result.host, result.port = try extractBindAddr(cfg, result.host, result.port);
        if (cfg.get("database", "backend")) |backend| {
            result.backend = app.StoreBackend.parse(backend) orelse return cfg.refuse("database", "backend", error.InvalidDatabaseBackend);
        }
        if (cfg.get("database", "path")) |path| {
            // The daemon must never run on the ephemeral in-memory store:
            // every credential, history record and queue entry would
            // vanish on restart with no error. Tests and --dump-api use
            // :memory: through App.initWithStoreTmp directly, never here.
            if (std.mem.eql(u8, path, ":memory:")) return error.InvalidDatabasePath;
            if (path.len > 0) result.db_path = path;
        }
        return result;
    }

    fn deinit(self: *StartupConfig) void {
        if (self.cfg) |cfg| {
            cfg.deinit();
            self.alloc.destroy(cfg);
        }
        if (self.path) |path| self.alloc.free(path);
        self.* = .{ .alloc = self.alloc };
    }

    fn createApp(self: *StartupConfig, aio: std.Io, data_path: ?[]const u8, home_directory: ?[]const u8, tmpdir: ?[]const u8, profile: compat.Profile) !app.App {
        var result = try app.App.initWithStoreTmp(self.alloc, self.backend, aio, self.db_path, data_path, tmpdir);
        errdefer result.deinit(aio);
        result.setCompatibility(profile);
        try result.mqtt_ctx.setHomeDirectory(home_directory);
        if (self.cfg) |cfg| {
            self.cfg = null;
            try result.setParsedConfig(aio, self.path.?, cfg);
        }
        return result;
    }
};

/// Extract host/port from an already-parsed ConfigParser.
/// Testable without filesystem access (pair with parseString).
/// Fail-fast: a present-but-invalid host/port is a startup error, never a
/// silent fallback to the default bind: the operator believes the typo'd
/// port is in effect while clients connect (or fail) elsewhere.
pub fn extractBindAddr(cfg: *const config.ConfigParser, default_host: []const u8, default_port: u16) !struct { []const u8, u16 } {
    const host = cfg.get("server", "host") orelse default_host;
    if (host.len == 0) return cfg.refuse("server", "host", error.InvalidValue);
    var port: u16 = default_port;
    if (cfg.hasOption("server", "port")) {
        const raw = try cfg.getInt("server", "port");
        // Range-check before @intCast: getInt returns i64, so an out-of-range
        // value (e.g. 70000 or -1) parses fine and would panic the cast.
        if (raw < 1 or raw > 65535) return cfg.refuse("server", "port", error.InvalidValue);
        port = @intCast(raw);
    }

    return .{ host, port };
}

/// Build an App, enumerate its registrations, and print a deterministic JSON
/// document to stdout describing phobos's current API surface.
///
/// Shape:
///   { "endpoints": [...], "jsonrpc_methods": [...], "notifications": [...],
///     "router_routes": [...] }
///
/// All arrays are sorted. Does not bind sockets; the database is in memory.
/// An explicit datadir persists; the default temporary datadir is removed.
pub fn dumpApi(alloc: std.mem.Allocator, aio: std.Io, data_path: ?[]const u8, tmpdir: ?[]const u8, profile: compat.Profile) !void {
    const out = try buildDumpApiJson(alloc, aio, data_path, tmpdir, profile);
    defer alloc.free(out);
    try writeStdout(aio, out);
    try writeStdout(aio, "\n");
}

test "CLI output chunks append to redirected regular files" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(aio, "stdout", .{});
    defer file.close(aio);
    try writeOutput(file, aio, "{\"version\":\"");
    try writeOutput(file, aio, build_options.phobos_version);
    try writeOutput(file, aio, "\",\"build_mode\":\"");
    try writeOutput(file, aio, currentOptimizeModeName());
    try writeOutput(file, aio, "\"}\n");
    const text = try tmp.dir.readFileAlloc(aio, "stdout", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(build_options.phobos_version, parsed.value.object.get("version").?.string);
    try std.testing.expectEqualStrings(currentOptimizeModeName(), parsed.value.object.get("build_mode").?.string);
    try std.testing.expectEqual(@as(u8, '\n'), text[text.len - 1]);
}

test "optimize mode names match the -Doptimize flag spellings" {
    try std.testing.expectEqualStrings("Debug", optimizeModeName(.debug));
    try std.testing.expectEqualStrings("ReleaseSafe", optimizeModeName(.safe));
    try std.testing.expectEqualStrings("ReleaseFast", optimizeModeName(.fast));
    try std.testing.expectEqualStrings("ReleaseSmall", optimizeModeName(.small));
    try std.testing.expectEqualStrings(optimizeModeName(builtin.optimize), currentOptimizeModeName());
}

test "fuzz optimize mode name is nonempty for any encoded mode" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [1]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const modes = std.enums.values(std.builtin.Optimize);
            const mode = modes[bytes[0] % modes.len];
            try std.testing.expect(optimizeModeName(mode).len != 0);
        }
    }.run, .{});
}

test "fuzz CLI output chunks preserve their full regular file bytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const aio = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var data: [1024]u8 = undefined;
            smith.bytesWithHash(&data, 0);
            const split = smith.valueRangeAtMostWithHash(u16, 0, data.len, 1);
            const file = try tmp.dir.createFile(aio, "stdout", .{});
            defer file.close(aio);
            try writeOutput(file, aio, data[0..split]);
            try writeOutput(file, aio, data[split..]);
            const actual = try tmp.dir.readFileAlloc(aio, "stdout", std.testing.allocator, .limited(data.len + 1));
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqualSlices(u8, &data, actual);
        }
    }.run, .{});
}

/// Build the --dump-api JSON without touching stdout (testable). `data_path`
/// is as for `App.initWithStore`.
pub fn buildDumpApiJson(alloc: std.mem.Allocator, aio: std.Io, data_path: ?[]const u8, tmpdir: ?[]const u8, profile: compat.Profile) ![]u8 {
    var server_app = try app.App.initWithStoreTmp(alloc, .sqlite, aio, ":memory:", data_path, tmpdir);
    defer server_app.deinit(aio);
    server_app.setCompatibility(profile);

    const routes = try alloc.dupe(registry.Route, server_app.reg.routes.items);
    defer alloc.free(routes);
    // The sort is stable: the first registered route of a path supplies its flags.
    std.mem.sort(registry.Route, routes, {}, routePathLessThan);

    var method_names: std.ArrayList([]const u8) = .empty;
    defer method_names.deinit(alloc);
    var method_it = server_app.dispatcher.methods.keyIterator();
    while (method_it.next()) |name| try method_names.append(alloc, name.*);
    sort_strings.sort(method_names.items);

    var notifications = notify.all_names;
    sort_strings.sort(&notifications);

    // Transport routes phobos serves (sorted). These are the non-register_endpoint
    // Tornado routes (api/api_surface.json router_routes): the welcome page
    // (`<dynamic>` there), the JSON-RPC bridge, the client websocket, the Klippy
    // bridge socket, and the CORS redirect.
    const router_routes = [_][]const u8{ "/", "/klippysocket", "/server/jsonrpc", "/server/redirect", "/websocket" };

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var w: std.json.Stringify = .{ .writer = &aw.writer };
    try w.beginObject();
    try w.objectField("compatibility");
    try w.write(profile.name());
    try w.objectField("endpoints");
    try w.beginArray();
    var rest: []const registry.Route = routes;
    while (rest.len > 0) {
        const first = rest[0];
        var verb_buf: [std.enums.values(registry.RequestType).len]registry.RequestType = undefined;
        var verbs: std.ArrayList(registry.RequestType) = .initBuffer(&verb_buf);
        while (rest.len > 0 and std.mem.eql(u8, rest[0].path, first.path)) : (rest = rest[1..]) verbs.appendAssumeCapacity(rest[0].method);
        std.mem.sort(registry.RequestType, verbs.items, {}, verbLessThan);
        var name_buf: [registry.max_method_name]u8 = undefined;
        const name: []const u8 = if (verbs.items.len > 1) "" else registry.deriveMethodName(&name_buf, first.path, first.method, false) catch "";
        try w.write(.{
            .auth_required = first.auth_required,
            .jsonrpc_method = name,
            .methods = verbs.items,
            .path = first.path,
            .wrap_result = first.wrap_result,
        });
    }
    try w.endArray();
    try w.objectField("jsonrpc_methods");
    try w.write(method_names.items);
    try w.objectField("notifications");
    try w.write(notifications);
    try w.objectField("router_routes");
    try w.write(router_routes);
    try w.endObject();
    return aw.toOwnedSlice();
}

fn routePathLessThan(_: void, a: registry.Route, b: registry.Route) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}

fn verbLessThan(_: void, a: registry.RequestType, b: registry.RequestType) bool {
    return @backingInt(a) < @backingInt(b);
}

// --- tests ---------------------------------------------------------------

fn expectFailureText(mode: OutputMode, f: Failure, expected: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFailure(&w, mode, f);
    try std.testing.expectEqualStrings(expected, w.buffered());
}

test "parseArgs reads flags in any order and both value forms" {
    const p = parseArgs(&.{ "-d", "/data", "--compat=forge-x", "-o", "json", "--config", "/c.conf" });
    try std.testing.expect(p.failure == null);
    try std.testing.expectEqual(OutputMode.json, p.cli.output);
    try std.testing.expectEqual(compat.Profile.forge_x, p.cli.compatibility);
    try std.testing.expectEqualStrings("/data", p.cli.data_path.?);
    try std.testing.expectEqualStrings("/c.conf", p.cli.config_path.?);
    const s = parseArgs(&.{ "schema", "serve", "--output=text" });
    try std.testing.expect(s.cli.schema);
    try std.testing.expectEqualStrings("serve", s.cli.schemaFilter());
    try std.testing.expectEqual(OutputMode.text, s.cli.output);
}

test "parseArgs reads attached short values" {
    // `-ojson`, `-d/path` and `-o=json` are the POSIX spellings; accept
    // them like `--flag=value` instead of rejecting with a suggestion.
    const p = parseArgs(&.{ "-ojson", "-d/data", "-c/x.conf" });
    try std.testing.expect(p.failure == null);
    try std.testing.expectEqual(OutputMode.json, p.cli.output);
    try std.testing.expectEqualStrings("/data", p.cli.data_path.?);
    try std.testing.expectEqualStrings("/x.conf", p.cli.config_path.?);
    const eq = parseArgs(&.{"-o=text"});
    try std.testing.expect(eq.failure == null);
    try std.testing.expectEqual(OutputMode.text, eq.cli.output);
    // An attached invalid value is a usage error naming the value.
    const bad = parseArgs(&.{"-obogus"});
    try std.testing.expectEqualStrings("--output requires auto, text, or json", bad.failure.?.message);
    try std.testing.expectEqualStrings("bogus", bad.failure.?.subject.?);
    try std.testing.expectEqual(@as(u8, 2), bad.failure.?.kind.exitCode());
    // A bare short flag with no attached text still takes the next word.
    const bare = parseArgs(&.{ "-o", "json" });
    try std.testing.expectEqual(OutputMode.json, bare.cli.output);
}

test "parseArgs reports the first usage error in the format chosen anywhere" {
    const unknown = parseArgs(&.{ "--bogus", "--worse", "-o", "json" });
    try std.testing.expectEqual(OutputMode.json, unknown.cli.output);
    try std.testing.expectEqualStrings("unknown argument", unknown.failure.?.message);
    try std.testing.expectEqualStrings("--bogus", unknown.failure.?.subject.?);
    const bad_compat = parseArgs(&.{ "--compat", "nope" });
    try std.testing.expectEqualStrings("--compat requires moonraker or forge-x", bad_compat.failure.?.message);
    try std.testing.expectEqualStrings("nope", bad_compat.failure.?.subject.?);
    const missing = parseArgs(&.{"-d"});
    try std.testing.expectEqualStrings("--data-path requires a <path>", missing.failure.?.message);
    try std.testing.expect(missing.failure.?.subject == null);
    try std.testing.expectEqual(ErrorKind.usage, parseArgs(&.{ "-o", "yaml" }).failure.?.kind);
    var long: [max_schema_filter_len + 1]u8 = @splat('a');
    try std.testing.expectEqualStrings("command path too long", parseArgs(&.{ "schema", &long }).failure.?.message);
}

test "parseArgs lets help override every error" {
    const p = parseArgs(&.{ "--bogus", "-o", "yaml", "-h", "-d" });
    try std.testing.expect(p.cli.help);
    try std.testing.expect(p.failure == null);
}

test "parseArgs rejects empty path values as usage errors" {
    for ([2][]const []const u8{
        &.{"--config="},
        &.{"--data-path="},
    }) |argv| {
        const parsed = parseArgs(argv);
        try std.testing.expect(parsed.failure != null);
        try std.testing.expectEqual(ErrorKind.usage, parsed.failure.?.kind);
        try std.testing.expectEqual(@as(u8, 2), parsed.failure.?.kind.exitCode());
    }
    const empty_data = parseArgs(&.{ "-d", "" });
    try std.testing.expectEqualStrings("--data-path requires a <path>", empty_data.failure.?.message);
    try std.testing.expectEqualStrings("", empty_data.failure.?.subject.?);
    try std.testing.expectEqual(ErrorKind.usage, empty_data.failure.?.kind);
}

test "parseArgs rejects a relative --data-path as a usage error" {
    // App requires an absolute datadir; rejecting it here keeps the error a
    // usage error (exit 2) instead of a generic startup failure (exit 1)
    // after the daemon logs its bind lines.
    for ([_][]const []const u8{
        &.{ "-d", "relative/path" },
        &.{ "--data-path=data", "--dump-api" },
        &.{ "-d", "./data" },
    }) |argv| {
        const parsed = parseArgs(argv);
        try std.testing.expect(parsed.failure != null);
        try std.testing.expectEqualStrings("--data-path requires an absolute path", parsed.failure.?.message);
        try std.testing.expectEqual(ErrorKind.usage, parsed.failure.?.kind);
        try std.testing.expectEqual(@as(u8, 2), parsed.failure.?.kind.exitCode());
    }
    // Help still wins, absolute paths pass, and the version/schema
    // unsupported-flag errors keep precedence over this check.
    try std.testing.expect(parseArgs(&.{ "-d", "relative", "--help" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "-d", "/data" }).failure == null);
    const version = parseArgs(&.{ "--version", "-d", "relative" });
    try std.testing.expectEqualStrings("--data-path is not supported with --version", version.failure.?.message);
}

test "parseArgs stops flag parsing at --" {
    const after = parseArgs(&.{ "--", "--help" });
    try std.testing.expect(!after.cli.help);
    try std.testing.expectEqualStrings("unknown argument", after.failure.?.message);
    try std.testing.expectEqualStrings("--help", after.failure.?.subject.?);
    try std.testing.expect(after.failure.?.suggestion == null);
    const schema_after = parseArgs(&.{ "schema", "--", "serve" });
    try std.testing.expect(schema_after.failure == null);
    try std.testing.expectEqualStrings("serve", schema_after.cli.schemaFilter());
    const bare = parseArgs(&.{"--"});
    try std.testing.expect(bare.failure == null);
}

test "parseArgs does not swallow a following flag as a value" {
    const output_help = parseArgs(&.{ "--output", "--help" });
    try std.testing.expect(output_help.cli.help);
    try std.testing.expect(output_help.failure == null);
    const data_help = parseArgs(&.{ "-d", "--help" });
    try std.testing.expect(data_help.cli.help);
    try std.testing.expect(data_help.failure == null);
    const inline_dash = parseArgs(&.{"--data-path=--help"});
    try std.testing.expect(!inline_dash.cli.help);
    try std.testing.expectEqualStrings("--help", inline_dash.cli.data_path.?);
    const lone_dash = parseArgs(&.{ "-d", "-" });
    // `-` is consumed as the value (not a following flag, not an unknown
    // argument), then rejected by the absolute-path check below.
    try std.testing.expectEqualStrings("-", lone_dash.cli.data_path.?);
    try std.testing.expectEqualStrings("--data-path requires an absolute path", lone_dash.failure.?.message);
}

test "parseArgs rejects conflicting output modes" {
    for ([_]struct { argv: []const []const u8, subject: []const u8, conflicts_with: []const u8 }{
        .{ .argv = &.{ "--version", "--dump-api" }, .subject = "--version", .conflicts_with = "--dump-api" },
        .{ .argv = &.{ "--dump-api", "--version" }, .subject = "--version", .conflicts_with = "--dump-api" },
        .{ .argv = &.{ "schema", "--version" }, .subject = "--version", .conflicts_with = "schema" },
        .{ .argv = &.{ "--version", "schema" }, .subject = "--version", .conflicts_with = "schema" },
        .{ .argv = &.{ "schema", "--dump-api" }, .subject = "schema", .conflicts_with = "--dump-api" },
        .{ .argv = &.{ "--dump-api", "schema" }, .subject = "schema", .conflicts_with = "--dump-api" },
    }) |case| {
        const parsed = parseArgs(case.argv);
        try std.testing.expect(parsed.failure != null);
        try std.testing.expectEqualStrings("conflicting arguments", parsed.failure.?.message);
        try std.testing.expectEqualStrings(case.subject, parsed.failure.?.subject.?);
        try std.testing.expectEqualStrings(case.conflicts_with, parsed.failure.?.conflicts_with.?);
        try std.testing.expect(parsed.failure.?.suggestion == null);
        try std.testing.expectEqual(@as(u8, 2), parsed.failure.?.kind.exitCode());
    }
    // --help still wins over conflicts, and repeats of one mode are fine.
    try std.testing.expect(parseArgs(&.{ "--version", "--dump-api", "--help" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "--version", "--version" }).failure == null);
    // A second `schema` is the command filter naming the schema command,
    // not a repeat of the mode word: `phobos schema schema` selects it.
    const schema_schema = parseArgs(&.{ "schema", "schema" });
    try std.testing.expect(schema_schema.failure == null);
    try std.testing.expect(schema_schema.cli.schema);
    try std.testing.expectEqualStrings("schema", schema_schema.cli.schemaFilter());
}

test "broken pipe on one-shot output exits 0, serve does not" {
    try std.testing.expect(isBrokenPipeExit(.help, true, error.WriteFailed));
    try std.testing.expect(isBrokenPipeExit(.version, true, error.WriteFailed));
    try std.testing.expect(isBrokenPipeExit(.schema, true, error.WriteFailed));
    try std.testing.expect(isBrokenPipeExit(.dump_api, true, error.WriteFailed));
    try std.testing.expect(isBrokenPipeExit(.help, false, error.BrokenPipe));
    try std.testing.expect(!isBrokenPipeExit(.help, false, error.WriteFailed));
    try std.testing.expect(!isBrokenPipeExit(.serve, true, error.WriteFailed));
    try std.testing.expect(!isBrokenPipeExit(.serve, true, error.BrokenPipe));
    try std.testing.expect(!isBrokenPipeExit(.dump_api, true, error.InvalidDataPath));
}

test "suggestName does not guess between single-letter short flags" {
    try std.testing.expect(parseArgs(&.{"-x"}).failure.?.suggestion == null);
    try std.testing.expect(parseArgs(&.{"-V"}).failure.?.suggestion == null);
}

test "parseArgs rejects --config with --dump-api" {
    const parsed = parseArgs(&.{ "--dump-api", "--config", "/x.conf" });
    try std.testing.expectEqualStrings("--config is not supported with --dump-api", parsed.failure.?.message);
    try std.testing.expectEqualStrings("/x.conf", parsed.failure.?.subject.?);
    const ok = parseArgs(&.{ "--dump-api", "-d", "/data" });
    try std.testing.expect(ok.failure == null);
}

test "parseArgs rejects --config and --data-path with --version and schema" {
    // The schema document declares those flags only for serve (and
    // --data-path for dump-api): accepting them here would silently ignore
    // a path the caller believes was read.
    const cases = [_]struct { argv: []const []const u8, message: []const u8, subject: []const u8 }{
        .{ .argv = &.{ "--version", "-c", "/x.conf" }, .message = "--config is not supported with --version", .subject = "/x.conf" },
        .{ .argv = &.{ "--version", "-d", "/data" }, .message = "--data-path is not supported with --version", .subject = "/data" },
        .{ .argv = &.{ "schema", "-c", "/x.conf" }, .message = "--config is not supported with schema", .subject = "/x.conf" },
        .{ .argv = &.{ "schema", "-d", "/data" }, .message = "--data-path is not supported with schema", .subject = "/data" },
    };
    for (cases) |case| {
        const parsed = parseArgs(case.argv);
        try std.testing.expect(parsed.failure != null);
        try std.testing.expectEqualStrings(case.message, parsed.failure.?.message);
        try std.testing.expectEqualStrings(case.subject, parsed.failure.?.subject.?);
        try std.testing.expectEqual(ErrorKind.usage, parsed.failure.?.kind);
    }
    // Global flags stay valid with the one-shot modes, and --help still wins.
    // --output is global (it formats errors everywhere); --compat is read
    // only by serve and --dump-api, so version/schema reject it rather
    // than silently ignoring a typed profile.
    try std.testing.expect(parseArgs(&.{ "--version", "-o", "json" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "--dump-api", "--compat", "forge-x" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "--compat", "forge-x" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "--version", "-c", "/x.conf", "--help" }).failure == null);
    try std.testing.expect(parseArgs(&.{ "-c", "/x.conf", "-d", "/data" }).failure == null);
    const compat_cases = [_]struct { argv: []const []const u8, message: []const u8, subject: []const u8 }{
        .{ .argv = &.{ "--version", "--compat", "forge-x" }, .message = "--compat is not supported with --version", .subject = "forge-x" },
        .{ .argv = &.{ "--compat=moonraker", "--version" }, .message = "--compat is not supported with --version", .subject = "moonraker" },
        .{ .argv = &.{ "schema", "--compat", "forge-x" }, .message = "--compat is not supported with schema", .subject = "forge-x" },
    };
    for (compat_cases) |case| {
        const parsed = parseArgs(case.argv);
        try std.testing.expect(parsed.failure != null);
        try std.testing.expectEqualStrings(case.message, parsed.failure.?.message);
        try std.testing.expectEqualStrings(case.subject, parsed.failure.?.subject.?);
        try std.testing.expectEqual(ErrorKind.usage, parsed.failure.?.kind);
        try std.testing.expectEqual(@as(u8, 2), parsed.failure.?.kind.exitCode());
    }
    // --help still wins over the --compat rejection, like every error.
    try std.testing.expect(parseArgs(&.{ "--version", "--compat", "forge-x", "--help" }).failure == null);
}

test "parseArgs suggests the nearest known flag or command" {
    try std.testing.expectEqualStrings("--output", parseArgs(&.{"--OUTPUT"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--help", parseArgs(&.{"--HELP"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--version", parseArgs(&.{"--versio"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--output", parseArgs(&.{"--outpu"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--help", parseArgs(&.{"--hel"}).failure.?.suggestion.?);
    try std.testing.expect(parseArgs(&.{"--bogus"}).failure.?.suggestion == null);
    // Every one-letter short flag is edit distance 1 from "-x"; an arbitrary
    // first-wins pick would point at "-h" for any unknown short flag.
    try std.testing.expect(parseArgs(&.{
        "-x",
    }).failure.?.suggestion == null);
}

test "parseArgs suggests canonical flags for wrong-form known names" {
    // Bare words naming a flag, and booleans given `=value`, are wrong form,
    // not strangers: suggest the flag instead of a bare hint.
    try std.testing.expectEqualStrings("--version", parseArgs(&.{"version"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--help", parseArgs(&.{"help"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--help", parseArgs(&.{"--help=x"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--version", parseArgs(&.{"--version=x"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("--dump-api", parseArgs(&.{"dump-api"}).failure.?.suggestion.?);
    // The exact typed form stays suggestion-free (`-- --help`), and the
    // default command's name keeps its omit-it hint instead of a suggestion.
    try std.testing.expect(parseArgs(&.{ "--", "--help" }).failure.?.suggestion == null);
    const serve = parseArgs(&.{"serve"});
    try std.testing.expectEqualStrings("serve", serve.failure.?.subject.?);
    try std.testing.expectEqualStrings("omit 'serve': it is the default command", serve.failure.?.hint);
    try std.testing.expectEqualStrings("schema", parseArgs(&.{"schem"}).failure.?.suggestion.?);
    try std.testing.expectEqualStrings("schema", parseArgs(&.{ "--", "schem" }).failure.?.suggestion.?);
    // An empty schema filter is an unknown command path, not an argument.
    const empty = parseArgs(&.{ "schema", "" });
    try std.testing.expectEqualStrings("unknown command path", empty.failure.?.message);
    try std.testing.expectEqualStrings("run 'phobos schema' to list commands", empty.failure.?.hint);
}

test "writeFailure renders text and the CLI Spec JSON envelope" {
    const usage: Failure = .{ .kind = .usage, .message = "unknown argument", .subject = "--bo\"gus\n" };
    try expectFailureText(.auto, usage, "phobos: error: unknown argument: '--bo\"gus\\x0a'\nrun 'phobos --help' for usage\n");
    try expectFailureText(.json, usage, "{\"error\":{\"kind\":\"usage\",\"message\":\"unknown argument\",\"hint\":\"run 'phobos --help' for usage\",\"details\":{\"subject\":\"--bo\\\"gus\\n\"}}}\n");
    const runtime: Failure = .{ .kind = .failure, .message = "cannot read", .subject = "/x", .cause = error.ParseError, .hint = "check it" };
    try expectFailureText(.text, runtime, "phobos: error: cannot read: '/x' (ParseError)\ncheck it\n");
    try expectFailureText(.json, runtime, "{\"error\":{\"kind\":\"failure\",\"message\":\"cannot read\",\"hint\":\"check it\",\"details\":{\"subject\":\"/x\",\"cause\":\"ParseError\"}}}\n");
    try expectFailureText(.json, .{ .kind = .usage, .message = "m" }, "{\"error\":{\"kind\":\"usage\",\"message\":\"m\",\"hint\":\"run 'phobos --help' for usage\"}}\n");
    try expectFailureText(.auto, .{ .kind = .usage, .message = "unknown argument", .subject = "--versio", .suggestion = "--version" }, "phobos: error: unknown argument: '--versio'; did you mean '--version'?\nrun 'phobos --help' for usage\n");
    try expectFailureText(.json, .{ .kind = .usage, .message = "unknown argument", .subject = "--versio", .suggestion = "--version" }, "{\"error\":{\"kind\":\"usage\",\"message\":\"unknown argument\",\"hint\":\"run 'phobos --help' for usage\",\"details\":{\"subject\":\"--versio\",\"suggestion\":\"--version\"}}}\n");
    const conflict: Failure = .{ .kind = .usage, .message = "conflicting arguments", .subject = "--version", .conflicts_with = "--dump-api", .hint = "pass only one" };
    try expectFailureText(.auto, conflict, "phobos: error: conflicting arguments: '--version'; conflicts with '--dump-api'\npass only one\n");
    try expectFailureText(.json, conflict, "{\"error\":{\"kind\":\"usage\",\"message\":\"conflicting arguments\",\"hint\":\"pass only one\",\"details\":{\"subject\":\"--version\",\"conflicts_with\":\"--dump-api\"}}}\n");
    try std.testing.expectEqual(@as(u8, 2), ErrorKind.usage.exitCode());
    try std.testing.expectEqual(@as(u8, 1), ErrorKind.failure.exitCode());
}

test "writeFailure keeps JSON string fields for non-UTF-8 subjects" {
    // An arbitrary argv word can be invalid UTF-8. The JSON envelope must
    // still carry it as one string (invalid bytes become U+FFFD), never as
    // an array of byte values, and must stay exactly one line.
    const bad: Failure = .{ .kind = .usage, .message = "unknown argument", .subject = "--bad\xfflag", .hint = "run 'phobos --help' for usage" };
    try expectFailureText(.json, bad, "{\"error\":{\"kind\":\"usage\",\"message\":\"unknown argument\",\"hint\":\"run 'phobos --help' for usage\",\"details\":{\"subject\":\"--bad\\ufffdlag\"}}}\n");
    // Valid multibyte UTF-8 passes through unchanged.
    const utf8: Failure = .{ .kind = .usage, .message = "m", .subject = "caf\xc3\xa9\x01\x7f", .hint = "h" };
    try expectFailureText(.json, utf8, "{\"error\":{\"kind\":\"usage\",\"message\":\"m\",\"hint\":\"h\",\"details\":{\"subject\":\"caf\xc3\xa9\\u0001\\u007f\"}}}\n");
}

test "fuzz parseArgs and writeFailure accept arbitrary arguments" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            const len = smith.slice(&bytes);
            var args: [8][]const u8 = undefined;
            var count: usize = 0;
            var it = std.mem.splitScalar(u8, bytes[0..len], 0);
            while (it.next()) |arg| : (count += 1) {
                if (count == args.len) break;
                args[count] = arg;
            }
            const p = parseArgs(args[0..count]);
            try std.testing.expect(p.cli.filter_len <= max_schema_filter_len);
            if (p.failure) |f| {
                var out: [1024]u8 = undefined;
                var w: std.Io.Writer = .fixed(&out);
                try writeFailure(&w, .json, f);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
                defer parsed.deinit();
                try std.testing.expect(parsed.value.object.get("error").?.object.get("kind") != null);
            }
        }
    }.run, .{});
}

test "schemaSelected matches a command and rejects a prefix" {
    try std.testing.expect(schemaSelected("dump-api", ""));
    try std.testing.expect(schemaSelected("dump-api", "dump-api"));
    try std.testing.expect(!schemaSelected("serve", "dump-api"));
    try std.testing.expect(!schemaSelected("dump-api", "dump"));
}

test "fuzz schemaSelected never panics" {
    var prng = std.Random.DefaultPrng.init(0xC11_5EC);
    const rnd = prng.random();
    var buf: [24]u8 = undefined;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const len = rnd.uintLessThan(usize, buf.len + 1);
        rnd.bytes(buf[0..len]);
        _ = schemaSelected("dump-api", buf[0..len]);
        _ = schemaSelected("serve", buf[0..len]);
    }
}

test "renderSchema is clispec 0.3 and filters" {
    const doc = try renderSchema(std.testing.allocator, "");
    defer std.testing.allocator.free(doc);
    try std.testing.expect(std.mem.find(u8, doc, "\"clispec\":\"0.3\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"dump-api\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"--compat\"") != null);
    const one = try renderSchema(std.testing.allocator, "serve");
    defer std.testing.allocator.free(one);
    try std.testing.expect(std.mem.find(u8, one, "\"name\":\"serve\"") != null);
    try std.testing.expect(std.mem.find(u8, one, "\"name\":\"dump-api\"") == null);
    // Every invocable mode declares the flags it actually accepts, so a
    // consumer never has to guess: version/dump-api/serve take their
    // boolean mode flag plus --help, schema takes its command filter
    // plus --help, and dump-api is a bounded data document, not opaque bytes.
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"--help\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"--version\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"--dump-api\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"name\":\"command\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"cardinality\":\"bounded\"") != null);
    try std.testing.expect(std.mem.find(u8, doc, "\"pagination\":{\"style\":\"none\"}") != null);
}

test "dumpApi: output contains server.info and server.config" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
    defer threaded.deinit();
    const aio = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(data_path);
    const out = try buildDumpApiJson(alloc, aio, data_path, null, .moonraker);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "\"server.info\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"server.config\"") != null);
}

test "dumpApi: output contains WS-only methods" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
    defer threaded.deinit();
    const aio = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(data_path);
    const out = try buildDumpApiJson(alloc, aio, data_path, null, .moonraker);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "\"server.connection.identify\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"server.websocket.id\"") != null);
}

test "dumpApi: output contains upstream and timelapse notifications" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
    defer threaded.deinit();
    const aio = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(data_path);
    const out = try buildDumpApiJson(alloc, aio, data_path, null, .moonraker);
    defer alloc.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();

    const notifs = parsed.value.object.get("notifications").?.array;
    try std.testing.expectEqual(@as(usize, 28), notifs.items.len);
}

test "dumpApi: output contains all five router routes" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
    defer threaded.deinit();
    const aio = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(data_path);
    const out = try buildDumpApiJson(alloc, aio, data_path, null, .moonraker);
    defer alloc.free(out);

    try std.testing.expect(std.mem.find(u8, out, "\"/server/jsonrpc\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"/websocket\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"/klippysocket\"") != null);
    try std.testing.expect(std.mem.find(u8, out, "\"/server/redirect\"") != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    const routes = parsed.value.object.get("router_routes").?.array;
    try std.testing.expectEqual(@as(usize, 5), routes.items.len);
    try std.testing.expectEqualStrings("/", routes.items[0].string);
}

test "dumpApi: output is valid JSON with all required top-level keys" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
    defer threaded.deinit();
    const aio = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(data_path);
    const out = try buildDumpApiJson(alloc, aio, data_path, null, .moonraker);
    defer alloc.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try std.testing.expect(obj.get("endpoints") != null);
    try std.testing.expect(obj.get("jsonrpc_methods") != null);
    try std.testing.expect(obj.get("notifications") != null);
    try std.testing.expect(obj.get("router_routes") != null);
}

test "fuzz_dumpApi: output is always valid JSON" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var b: [4]u8 = undefined;
            smith.bytesWithHash(&b, 0);

            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = listener.Listener.handler_stack_size });
            defer threaded.deinit();
            const io2 = threaded.io();

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const data_path = try tmp.dir.realPathFileAlloc(io2, ".", std.heap.smp_allocator);
            defer std.heap.smp_allocator.free(data_path);
            const out = try buildDumpApiJson(std.heap.smp_allocator, io2, data_path, null, .moonraker);
            defer std.heap.smp_allocator.free(out);

            const parsed = std.json.parseFromSlice(
                std.json.Value,
                std.heap.smp_allocator,
                out,
                .{},
            ) catch return error.FuzzDumpApiNotJson;
            parsed.deinit();
        }
    }.run, .{});
}

test "extractBindAddr: defaults when [server] section missing" {
    const alloc = std.testing.allocator;
    var cfg = config.ConfigParser.init(alloc);
    defer cfg.deinit();

    const host, const port = try extractBindAddr(&cfg, "127.0.0.1", 7125);
    try std.testing.expectEqualStrings("127.0.0.1", host);
    try std.testing.expectEqual(@as(u16, 7125), port);
}

test "extractBindAddr: reads host and port from [server]" {
    const alloc = std.testing.allocator;
    const src =
        \\[server]
        \\host: 0.0.0.0
        \\port = 8080
        \\
    ;
    var cfg = config.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString(src);

    const host, const port = try extractBindAddr(&cfg, "127.0.0.1", 7125);
    try std.testing.expectEqualStrings("0.0.0.0", host);
    try std.testing.expectEqual(@as(u16, 8080), port);
}

test "extractBindAddr: host-only falls back on default port" {
    const alloc = std.testing.allocator;
    const src =
        \\[server]
        \\host: 0.0.0.0
        \\
    ;
    var cfg = config.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString(src);

    const host, const port = try extractBindAddr(&cfg, "127.0.0.1", 7125);
    try std.testing.expectEqualStrings("0.0.0.0", host);
    try std.testing.expectEqual(@as(u16, 7125), port);
}

test "extractBindAddr: invalid port fails fast instead of using default" {
    const alloc = std.testing.allocator;
    var cfg = config.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString("[server]\nport: notanumber\n");
    try std.testing.expectError(error.InvalidValue, extractBindAddr(&cfg, "127.0.0.1", 7125));

    var cfg2 = config.ConfigParser.init(alloc);
    defer cfg2.deinit();
    try cfg2.parseString("[server]\nport: 70000\n");
    try std.testing.expectError(error.InvalidValue, extractBindAddr(&cfg2, "127.0.0.1", 7125));

    var cfg3 = config.ConfigParser.init(alloc);
    defer cfg3.deinit();
    try cfg3.parseString("[server]\nhost:\n");
    try std.testing.expectError(error.InvalidValue, extractBindAddr(&cfg3, "127.0.0.1", 7125));
}

test "fuzz extractBindAddr: arbitrary port/host text returns a value or error.Describe" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (&bytes) |*b| b.* = 'a' + b.* % 26;
            var buf: [128]u8 = undefined;
            const src = try std.mem.print(&buf, "[server]\nport: {s}\n", .{bytes});
            var cfg = config.ConfigParser.init(alloc);
            defer cfg.deinit();
            try cfg.parseString(src);
            const host, const port = extractBindAddr(&cfg, "127.0.0.1", 7125) catch return;
            try std.testing.expectEqualStrings("127.0.0.1", host);
            try std.testing.expect(port >= 1);
        }
    }.run, .{});
}

test "extractBindAddr: enabled boolean has no effect on bind addr" {
    const alloc = std.testing.allocator;
    const src =
        \\[server]
        \\enabled: false
        \\
    ;
    var cfg = config.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString(src);

    const host, const port = try extractBindAddr(&cfg, "127.0.0.1", 7125);
    try std.testing.expectEqualStrings("127.0.0.1", host);
    try std.testing.expectEqual(@as(u16, 7125), port);
}

test "startup uses one config snapshot for bind, storage and components" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(aio, "config");
    try tmp.dir.writeFile(aio, .{ .sub_path = "config/moonraker.conf", .data = "[server]\nhost: ::1\nport: 7126\nuse_xheaders: false\n[database]\npath: scratch.db\n" });
    const base = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(base);
    var startup = try StartupConfig.load(alloc, aio, null, base);
    defer startup.deinit();
    try std.testing.expectEqualStrings("::1", startup.host);
    try std.testing.expectEqual(@as(u16, 7126), startup.port);
    try std.testing.expectEqualStrings("scratch.db", startup.db_path.?);
    const parsed = startup.cfg.?;
    try tmp.dir.deleteFile(aio, "config/moonraker.conf");
    var server_app = try startup.createApp(aio, base, "/startup-home", null, .moonraker);
    defer server_app.deinit(aio);
    try std.testing.expectEqual(parsed, server_app.cfg.?);
    try std.testing.expect(startup.cfg == null);
    startup.deinit();
    try std.testing.expect(!server_app.use_xheaders);
    try std.testing.expectEqualStrings("/startup-home", server_app.mqtt_ctx.home_directory.?);
    try std.testing.expect(std.mem.endsWith(u8, server_app.info.config_file_path.?, "/config/moonraker.conf"));
    try std.testing.expectEqualStrings("false", server_app.cfg.?.get("server", "use_xheaders").?);
}

test "startup refuses the ephemeral :memory: database path" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(aio, "config");
    try tmp.dir.writeFile(aio, .{ .sub_path = "config/moonraker.conf", .data = "[database]\npath: :memory:\n" });
    const base = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(base);
    try std.testing.expectError(error.InvalidDatabasePath, StartupConfig.load(alloc, aio, null, base));
    // Refusal happens before any database directory is created.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(aio, "database", .{}));
}

test "startup explicit config wins and absent options keep storage defaults" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(aio, .{ .sub_path = "override.conf", .data = "[database]\nbackend: file\npath:\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "override.conf", alloc);
    defer alloc.free(path);
    var startup = try StartupConfig.load(alloc, aio, path, "missing-data-directory");
    defer startup.deinit();
    try std.testing.expectEqual(app.StoreBackend.file, startup.backend);
    try std.testing.expect(startup.db_path == null);
    var defaults = try StartupConfig.load(alloc, aio, null, null);
    defer defaults.deinit();
    try std.testing.expect(defaults.cfg == null);
    try std.testing.expectEqual(app.StoreBackend.sqlite, defaults.backend);
    try std.testing.expectEqualStrings("127.0.0.1", defaults.host);
    try std.testing.expectEqual(@as(u16, 7125), defaults.port);
}

test "a config failure names its reason" {
    const f: Failure = .{ .kind = .failure, .message = "bad config", .subject = "/c.conf", .reason = "line\n1", .cause = error.ParseError, .hint = "check" };
    try expectFailureText(.text, f, "phobos: error: bad config: '/c.conf': line\\x0a1 (ParseError)\ncheck\n");
    try expectFailureText(.json, f, "{\"error\":{\"kind\":\"failure\",\"message\":\"bad config\",\"hint\":\"check\",\"details\":{\"subject\":\"/c.conf\",\"reason\":\"line\\n1\",\"cause\":\"ParseError\"}}}\n");
    var cfg = config.ConfigParser.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[server]\nport: 70000\n");
    try std.testing.expectError(error.InvalidValue, extractBindAddr(&cfg, "h", 1));
    try std.testing.expectEqualStrings("[server] option 'port' has an invalid value", error_text.take(error.InvalidValue).?.text);
}

test "startup rejects unreadable and invalid config before database creation" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(base);
    try std.testing.expectError(error.ParseError, StartupConfig.load(alloc, aio, null, base));
    try tmp.dir.createDirPath(aio, "config");
    const path = try std.Io.Dir.path.join(alloc, &.{ base, "config", "moonraker.conf" });
    defer alloc.free(path);
    try tmp.dir.writeFile(aio, .{ .sub_path = "config/moonraker.conf", .data = "[database]\nbackend: file\n[broken\n" });
    try std.testing.expectError(error.ParseError, StartupConfig.load(alloc, aio, path, base));
    try tmp.dir.writeFile(aio, .{ .sub_path = "config/moonraker.conf", .data = "[database]\nbackend: misspelled\n" });
    try std.testing.expectError(error.InvalidDatabaseBackend, StartupConfig.load(alloc, aio, path, base));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(aio, "database", .{}));
}

test "fuzz startup rejects malformed config without leaking its partial parser" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (&bytes) |*byte| byte.* = 'a' + byte.* % 26;
            var buf: [128]u8 = undefined;
            const data = try std.mem.print(&buf, "[database]\nbackend: {s}\n[broken\n", .{bytes});
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad.conf", .data = data });
            const path = try tmp.dir.realPathFileAlloc(std.testing.io, "bad.conf", std.testing.allocator);
            defer std.testing.allocator.free(path);
            try std.testing.expectError(error.ParseError, StartupConfig.load(std.testing.allocator, std.testing.io, path, null));
        }
    }.run, .{});
}

test {
    std.testing.refAllDecls(@This());
}

test "startup serves a tree with more directories than the observer can watch" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [16]u8 = undefined;
    for (0..file_observer.max_watches) |index| try tmp.dir.createDir(io, try std.mem.print(&name, "dir-{d}", .{index}), .default_dir);
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const roots = [_]@import("components/file_roots.zig").Root{.{ .name = "gcodes", .path = path, .full_access = true }};
    var files: file_manager.FileCtx = .{ .gpa = std.testing.allocator, .roots = &roots, .bus = null, .io = io };
    defer files.deinit();
    try startObserver(&files);
    try std.testing.expect(files.observer == null);
    try tmp.dir.deleteDir(io, "dir-0");
    try startObserver(&files);
    try std.testing.expect(files.observer != null);
    files.stopObserver();
    files.io = null;
    try std.testing.expectError(error.NotReady, startObserver(&files));
}

test "fuzz startObserver: small trees are always watched" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var name: [8]u8 = undefined;
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 8, 0)) |index| try tmp.dir.createDir(io, try std.mem.print(&name, "{d}", .{index}), .default_dir);
            const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
            defer std.testing.allocator.free(path);
            const roots = [_]@import("components/file_roots.zig").Root{.{ .name = "gcodes", .path = path, .full_access = true }};
            var files: file_manager.FileCtx = .{ .gpa = std.testing.allocator, .roots = &roots, .bus = null, .io = io };
            defer files.deinit();
            defer files.stopObserver();
            try startObserver(&files);
            try std.testing.expect(files.observer != null);
        }
    }.run, .{});
}

test "startup releases every partial configuration on allocation failure" {
    const aio = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(aio, .{ .sub_path = "startup.conf", .data = "[server]\nhost: ::1\n[database]\nbackend: file\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "startup.conf", alloc);
    defer alloc.free(path);
    var baseline = std.testing.FailingAllocator.init(alloc, .{});
    var complete = try StartupConfig.load(baseline.allocator(), aio, path, null);
    const count = baseline.alloc_index;
    complete.deinit();
    for (0..count) |index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        if (StartupConfig.load(failing.allocator(), aio, path, null)) |loaded| {
            var partial = loaded;
            partial.deinit();
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "log escape: control bytes become hex escapes, text passes through" {
    var storage: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&storage);
    try writeEscaped(&writer, "a\nb\x00c\x7fd\te");
    try std.testing.expectEqualStrings("a\\x0ab\\x00c\\x7fd\te", writer.buffered());
}

test "SIGTERM ends the accept loop" {
    const io = std.testing.io;
    var tcp_listener = try listener.Listener.bind(io, "127.0.0.1", 0);
    defer tcp_listener.deinit(io);
    stopAcceptingOnTerm(tcp_listener.server.socket.handle);
    var serving = try io.concurrent(listener.Listener.serveWith, .{ &tcp_listener, io, @as(*anyopaque, &tcp_listener), struct {
        fn handle(_: *anyopaque, _: std.Io, _: std.Io.net.Stream) void {}
    }.handle });
    defer serving.cancel(io) catch {};
    // Give the task time to block in accept; an earlier signal must end it too.
    try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    try std.posix.raise(.TERM);
    try serving.await(io);
}

test "SIGTERM ends the sessions and records the job while a script waits for Klippy" {
    const a = std.testing.allocator;
    const TestServer = testutil_server.TestServer;
    const ts = try TestServer.init(a);
    defer ts.stop();
    try ts.startKlippyBridge();
    const sim = ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    const client = try testutil_ws_client.connect(ts, a);
    defer client.close();
    for ([_][]const u8{ "standby", "printing" }) |state| {
        const stats = try std.json.parseFromSlice(std.json.Value, a, "{\"filename\":\"a.gcode\",\"total_duration\":1.0}", .{});
        defer stats.deinit();
        var object = stats.value.object;
        try object.put(stats.arena.allocator(), "state", .{ .string = state });
        ts.app.core.run(ts.io, @TypeOf(ts.app.job_state_ctx.*).statusUpdate, .{ ts.app.job_state_ctx, std.json.Value{ .object = object } });
    }
    try client.sendFrame(.text, "{\"jsonrpc\":\"2.0\",\"method\":\"printer.gcode.script\",\"params\":{\"script\":\"M109 S200\"},\"id\":1}");
    try sim.waitReceived(1);

    stopAcceptingOnTerm(ts.listener.server.socket.handle);
    var ended: std.Io.Event = .unset;
    var serving = try ts.io.concurrent(struct {
        fn run(server: *TestServer, done: *std.Io.Event) void {
            server.serve_fut.await(server.io);
            done.set(server.io);
        }
    }.run, .{ ts, &ended });
    defer serving.await(ts.io);
    // Ends an accept loop that waits for the script.
    defer sim.release() catch {};
    try std.posix.raise(.TERM);
    try ended.waitTimeout(ts.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    ts.app.core.run(ts.io, app.App.recordExitLocked, .{ts.app});
    const jobs = try ts.app.dispatcher.handle("{\"jsonrpc\":\"2.0\",\"method\":\"server.history.list\",\"id\":1}", a);
    defer a.free(jobs);
    try std.testing.expect(std.mem.find(u8, jobs, "\"status\":\"server_exit\"") != null);
}
