//! Native power adapters. Configuration strings borrow the immutable startup
//! parser. Calls run off Core and all transient data belongs to the caller.
const std = @import("std");
const Config = @import("../config/confighelper.zig").ConfigParser;
const gpio = @import("gpio_sysfs.zig");
const process = @import("../util/process.zig");
const creds = @import("mqtt_credentials.zig");
const Alloc = std.mem.Allocator;
const Io = std.Io;
const V = std.json.Value;
const Str = []const u8;
const eql = std.mem.eql;
pub const Kind = enum { gpio, http, tasmota, shelly, klipper_device, rf, uhubctl, tplink_smartplug, homeseer, homeassistant, loxonev1, smartthings, hue, mqtt };
pub const Links = struct {
    klippy: ?*@import("klippy_connection.zig").KlippyCtx = null,
    mqtt: ?*@import("mqtt.zig").MqttCtx = null,
    root: Str = "/sys/class/gpio",
    datadir: Str = "",
    home: ?Str = null,
    /// `secrets` for credential templates; owned by `PowerCtx`.
    globals: std.json.ObjectMap = .empty,
};
pub const Driver = struct {
    kind: Kind,
    cfg: *const Config,
    section: Str,
    port: ?u16 = null,
    output: ?u16 = null,
    /// Seconds until the device switches itself off, as written in the config.
    timer: ?Str = null,
    delay: f64 = 1,

    pub fn opt(d: Driver, k: Str) ?Str {
        return d.cfg.get(d.section, k);
    }
    /// Null when `timer` is blank or zero. Only plain decimals are accepted: a
    /// relay that ignores a value it cannot read would stay on after an "off".
    fn delayedOff(d: Driver) !?Str {
        const value = d.opt("timer") orelse return null;
        if (value.len == 0) return null;
        if (std.mem.findNone(u8, value, "0123456789.") != null) return error.InvalidValue;
        return if (try std.fmt.parseFloat(f64, value) == 0) null else value;
    }
    fn req(d: Driver, k: Str) !Str {
        const value = d.opt(k) orelse return error.InvalidValue;
        if (value.len == 0) return error.InvalidValue;
        return value;
    }
    pub fn flag(d: Driver, k: Str) !bool {
        if (d.opt(k) == null) return false;
        return d.cfg.getBoolean(d.section, k);
    }
    pub fn init(cfg: *const Config, section: Str, kind: Kind) !Driver {
        var d = Driver{ .kind = kind, .cfg = cfg, .section = section };
        if (d.opt("port")) |v| {
            d.port = try std.fmt.parseInt(u16, v, 10);
            if (d.port == 0) return error.InvalidValue;
        }
        switch (kind) {
            .http, .gpio => return error.InvalidValue,
            .uhubctl => {
                const loc = try d.req("location");
                for (loc) |c| if (!std.ascii.isDigit(c) and c != '-' and c != '.' and c != ':') return error.InvalidValue;
            },
            .klipper_device => {
                const name = try d.req("object_name");
                const id = if (std.mem.startsWith(u8, name, "output_pin ")) name[11..] else if (std.mem.startsWith(u8, name, "gcode_macro ")) name[12..] else return error.InvalidValue;
                if (id.len == 0) return error.InvalidValue;
                for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.InvalidValue;
            },
            .rf => {
                _ = gpio.parsePin(try d.req("pin")) orelse return error.InvalidValue;
                for ([_]Str{ "on_code", "off_code" }) |key| {
                    const code = try d.req(key);
                    if (code.len > 24 or std.mem.findNone(u8, code, "01") != null) return error.InvalidValue;
                }
            },
            .mqtt => {
                for ([_]Str{ "state_topic", "command_topic", "command_payload" }) |key| _ = try d.req(key);
                if (d.opt("qos")) |q| if (try std.fmt.parseInt(u8, q, 10) > 2) return error.InvalidValue;
                d.delay = if (d.opt("state_timeout") != null) try cfg.getFloat(section, "state_timeout") else 2;
            },
            .tplink_smartplug, .tasmota, .shelly, .homeseer, .homeassistant, .loxonev1, .smartthings, .hue => {
                const addr = try d.req("address");
                if (d.opt("protocol")) |scheme| if (!eql(u8, scheme, "http") and !eql(u8, scheme, "https")) return error.InvalidValue;
                if (kind == .homeassistant or kind == .smartthings or kind == .homeseer) _ = try d.req("device");
                if (kind == .homeassistant or kind == .smartthings) _ = try d.req("token");
                if (kind == .homeassistant and d.opt("status_delay") != null) d.delay = try cfg.getFloat(section, "status_delay");
                if (kind == .loxonev1) _ = try d.req("output_id");
                if (kind == .hue) {
                    _ = try d.req("device_id");
                    _ = try d.req("user");
                    if (d.opt("device_type")) |v| if (!eql(u8, v, "light") and !eql(u8, v, "group")) return error.InvalidValue;
                }
                if (kind == .tplink_smartplug or kind == .shelly or kind == .tasmota) {
                    d.timer = try d.delayedOff();
                    if (d.opt("output_id")) |v| d.output = try std.fmt.parseInt(u16, v, 10);
                    if (kind == .tplink_smartplug) {
                        if (std.mem.findScalar(u8, addr, '/')) |i| d.output = try std.fmt.parseInt(u16, addr[i + 1 ..], 10);
                        if (d.timer) |t| _ = try std.fmt.parseInt(u32, t, 10);
                    }
                }
            },
        }
        if (!std.math.isFinite(d.delay) or d.delay < 0 or d.delay > 300) return error.InvalidValue;
        return d;
    }

    pub fn run(d: Driver, links: Links, io: Io, a: Alloc, on: ?bool) !bool {
        return switch (d.kind) {
            .gpio, .http => error.InvalidValue,
            .uhubctl => d.hub(io, a, on),
            .rf => d.radio(links, io, on orelse return error.InvalidValue),
            .klipper_device => d.klipper(links, io, a, on),
            .mqtt => d.broker(links, a, on),
            .tplink_smartplug => d.plug(io, a, on),
            .tasmota, .shelly, .homeseer, .homeassistant, .loxonev1, .smartthings, .hue => d.http(links.globals, io, a, on),
        };
    }

    /// `scheme://host[:port]` plus any path in `address` (power.py strips the
    /// outer slashes). A port in the address wins over the default.
    fn baseUrl(d: Driver, a: Alloc) !Str {
        const scheme = d.opt("protocol") orelse if (d.kind == .smartthings) "https" else "http";
        const address = std.mem.trim(u8, try d.req("address"), "/");
        const split = std.mem.findScalar(u8, address, '/') orelse address.len;
        const host = address[0..split];
        const path = address[split..];
        if (d.port == null and (std.mem.findScalar(u8, host, ':') != null or d.kind == .smartthings)) return a.print("{s}://{s}{s}", .{ scheme, host, path });
        const port = d.port orelse @as(u16, if (d.kind == .homeassistant) 8123 else if (eql(u8, scheme, "https")) 443 else 80);
        return a.print("{s}://{s}:{d}{s}", .{ scheme, host, port, path });
    }

    const Request = struct {
        method: std.http.Method = .GET,
        url: Str = "",
        payload: ?Str = null,
        headers: [2]std.http.Header = undefined,
        header_count: usize = 0,

        fn header(self: *Request, name: Str, value: Str) void {
            self.headers[self.header_count] = .{ .name = name, .value = value };
            self.header_count += 1;
        }
    };

    /// The request for a switch (`on` set) or a state query, built in the arena `a`.
    fn httpRequest(d: Driver, globals: std.json.ObjectMap, a: Alloc, on: ?bool) !Request {
        const user = try creds.render(a, d.opt("user") orelse "admin", globals);
        const pass = try creds.render(a, d.opt("password") orelse if (d.kind == .loxonev1) "admin" else "", globals);
        const base = try d.baseUrl(a);
        var request: Request = .{};
        const action = if (on) |b| label(b) else "";
        const device = d.opt("device") orelse "";
        if (d.kind == .smartthings or d.kind == .homeassistant) {
            const token = try creds.render(a, try d.req("token"), globals);
            if (std.mem.findAny(u8, token, "\r\n") != null) return error.InvalidValue;
            request.header("authorization", try a.print("Bearer {s}", .{token}));
        } else if (d.kind == .homeseer or d.kind == .loxonev1 or d.kind == .shelly) {
            if (try basicAuthorization(a, user, pass)) |value| request.header("authorization", value);
        }
        switch (d.kind) {
            .homeseer => {
                const cmd = if (on) |b| if (b) "controldevicebylabel&label=On" else "controldevicebylabel&label=Off" else "getstatus";
                request.url = try a.print("{s}/JSON?user={f}&pass={f}&ref={f}&request={s}", .{ base, escape(user), escape(pass), escape(device), cmd });
            },
            .homeassistant => {
                if (on != null) {
                    request.method = .POST;
                    request.url = try a.print("{s}/api/services/{f}/turn_{s}", .{ base, escape(d.opt("domain") orelse "switch"), action });
                    request.payload = try std.json.Stringify.valueAlloc(a, .{ .entity_id = device }, .{});
                } else request.url = try a.print("{s}/api/states/{f}", .{ base, escape(device) });
            },
            .smartthings => {
                request.url = try a.print("{s}/v1/devices/{f}/{s}", .{ base, escape(device), if (on != null) "commands" else "components/main/capabilities/switch/status" });
                if (on != null) {
                    request.method = .POST;
                    request.payload = try std.json.Stringify.valueAlloc(a, .{.{ .component = "main", .capability = "switch", .command = action }}, .{});
                }
            },
            .loxonev1 => request.url = try a.print("{s}/jdev/sps/io/{f}{s}{s}", .{ base, escape(try d.req("output_id")), if (on != null) "/" else "", action }),
            .hue => {
                request.url = try a.print("{s}/api/{f}/{s}s/{f}", .{ base, escape(user), d.opt("device_type") orelse "light", escape(try d.req("device_id")) });
                if (on) |b| {
                    request.method = .PUT;
                    request.url = try a.print("{s}/{s}", .{ request.url, if (d.group()) "action" else "state" });
                    request.payload = if (b) "{\"on\":true}" else "{\"on\":false}";
                }
            },
            .shelly => {
                var query: Str = if (on != null) try a.print("?turn={s}", .{action}) else "";
                if (on == false) {
                    if (d.timer) |t| query = try a.print("?turn=on&timer={f}", .{escape(t)});
                }
                request.url = try a.print("{s}/relay/{d}{s}", .{ base, d.output orelse 0, query });
            },
            .tasmota => {
                const relay = try a.print("Power{d}", .{d.output orelse 1});
                var command = if (on != null) try a.print("{s} {s}", .{ relay, action }) else relay;
                if (on == false) {
                    if (d.timer) |t| command = try a.print("Backlog Delay {s}0; {s}", .{ t, command });
                }
                request.url = try a.print("{s}/cm?user={f}&password={f}&cmnd={f}", .{ base, escape(user), escape(pass), escape(command) });
            },
            .rf, .uhubctl, .mqtt, .klipper_device, .tplink_smartplug, .gpio, .http => return error.InvalidValue,
        }
        if (request.payload != null) request.header("content-type", "application/json");
        return request;
    }

    fn http(d: Driver, globals: std.json.ObjectMap, io: Io, a: Alloc, on: ?bool) anyerror!bool {
        const request = try d.httpRequest(globals, a, on);
        const headers = request.headers[0..request.header_count];
        var buf: [16384]u8 = undefined;
        const power = @import("power.zig");
        // Status queries are repeated by the timer worker, commands are not.
        const body = if (on == null)
            try power.deviceRequestHeaders(std.heap.smp_allocator, io, request.method, request.url, request.payload, headers, power.http_timeout, &buf, null)
        else
            try power.requestWithRetry(std.heap.smp_allocator, io, request.method, request.url, request.payload, headers, &buf, null);
        if (d.kind == .homeassistant and on != null) {
            try Io.sleep(io, .fromNanoseconds(@intFromFloat(d.delay * std.time.ns_per_s)), .awake);
            return d.http(globals, io, a, null);
        }
        const v = try std.json.parseFromSliceLeaky(V, a, body, .{});
        return d.response(a, v, on);
    }

    fn group(d: Driver) bool {
        return eql(u8, d.opt("device_type") orelse "light", "group");
    }
    fn response(d: Driver, a: Alloc, v: V, on: ?bool) !bool {
        switch (d.kind) {
            .homeseer => return on orelse state(try field(try at(try field(v, "Devices"), 0), "status")),
            .homeassistant => return state(try field(v, "state")),
            .smartthings => {
                if (on) |b| {
                    const ack = try field(try at(try field(v, "results"), 0), "status");
                    if (ack != .string or !std.ascii.eqlIgnoreCase(ack.string, "accepted")) return error.InvalidResponse;
                    return b;
                }
                return state(try field(try field(v, "switch"), "value"));
            },
            .loxonev1 => return state(try field(try field(v, "LL"), "value")),
            .hue => {
                if (on != null) {
                    const key = try a.print("/{s}s/{s}/{s}/on", .{ d.opt("device_type") orelse "light", try d.req("device_id"), if (d.group()) "action" else "state" });
                    return state(try field(try field(try at(v, 0), "success"), key));
                }
                return state(try field(try field(v, "state"), if (d.group()) "all_on" else "on"));
            },
            .shelly => {
                const active = try state(try field(v, "ison"));
                if (d.timer != null) {
                    const t = try field(v, "timer_remaining");
                    return active and switch (t) {
                        .integer => t.integer == 0,
                        .float => t.float == 0,
                        else => return error.InvalidResponse,
                    };
                }
                return active;
            },
            .tasmota => {
                if (on == false and d.timer != null) return false;
                const id = d.output orelse 1;
                const key = try a.print("POWER{d}", .{id});
                const power = field(v, key) catch if (id == 1) try field(v, "POWER") else return error.InvalidResponse;
                return state(power);
            },
            .rf, .mqtt, .klipper_device, .tplink_smartplug, .gpio, .http, .uhubctl => return error.InvalidValue,
        }
    }
    fn klipper(d: Driver, links: Links, io: Io, a: Alloc, on: ?bool) !bool {
        const k = links.klippy orelse return error.NotReady;
        const name = try d.req("object_name");
        if (on) |b| {
            const cmd = if (std.mem.startsWith(u8, name, "output_pin ")) try a.print("SET_PIN PIN={s}", .{name[11..]}) else name[12..];
            var params: std.json.ObjectMap = .empty;
            try params.put(a, "script", .{ .string = try a.print("{s} VALUE={d}", .{ cmd, @intFromBool(b) }) });
            _ = try k.requestQuiet("gcode/script", .{ .object = params }, a);
        }
        var objects: std.json.ObjectMap = .empty;
        try objects.put(a, name, .null);
        var params: std.json.ObjectMap = .empty;
        try params.put(a, "objects", .{ .object = objects });
        // SET_PIN can return before Klipper's motion queue applies the value;
        // power.py waits one second for the object to report it.
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake });
        while (true) {
            const result = try k.requestQuiet("objects/query", .{ .object = params }, a);
            const value = try truthy(try field(try field(try field(result, "status"), name), "value"));
            if (on == null or value == on.?) return value;
            if (deadline.compare(.lte, .now(io, .awake))) return error.Timeout;
            try Io.sleep(io, .fromMilliseconds(100), .awake);
        }
    }

    fn broker(d: Driver, links: Links, a: Alloc, on: ?bool) !bool {
        const m = links.mqtt orelse return error.NotReady;
        var vars: std.json.ObjectMap = .empty;
        if (on) |b| try vars.put(a, "command", .{ .string = label(b) });
        const query = if (on == null or try d.flag("query_after_command")) d.opt("query_topic") else null;
        const Filter = struct {
            driver: Driver,
            request: Str,
            count: i64 = 0,
            result: anyerror!bool = error.InvalidResponse,
            // Called on the broker reader. No I/O or Core access.
            fn accept(ptr: *anyopaque, bytes: Str) bool {
                const f: *@This() = @ptrCast(@alignCast(ptr));
                f.count +|= 1;
                var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer scratch.deinit();
                const value = f.driver.message(scratch.allocator(), bytes, f.request, f.count) catch |err| {
                    f.result = err;
                    return true;
                };
                f.result = value orelse return false;
                return true;
            }
        };
        var filter = Filter{ .driver = d, .request = if (on) |b| if (b) "power_on" else "power_off" else "refresh" };
        const bytes = try m.powerExchange(a, .{
            .filter = .{ .ptr = &filter, .accept = Filter.accept },
            .topic = try d.req("state_topic"),
            .qos = if (d.opt("qos")) |q| try std.fmt.parseInt(u2, q, 10) else null,
            .timeout = .fromNanoseconds(@intFromFloat(d.delay * std.time.ns_per_s)),
            .command = if (on != null) try d.req("command_topic") else null,
            .payload = if (on != null) try creds.render(a, try d.req("command_payload"), vars) else "",
            .retain = try d.flag("retain_command_state"),
            .query = query,
            .query_payload = if (query != null) try creds.render(a, d.opt("query_payload") orelse "", .empty) else "",
        });
        defer a.free(bytes);
        return filter.result;
    }

    pub fn message(d: Driver, a: Alloc, bytes: Str, request: Str, count: i64) !?bool {
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        var vars: std.json.ObjectMap = .empty;
        try vars.put(a, "payload", .{ .string = bytes });
        try vars.put(a, "last_request", .{ .string = request });
        try vars.put(a, "response_count", .{ .integer = count });
        const result = try creds.render(a, d.opt("state_response_template") orelse "{payload}", vars);
        if (std.ascii.eqlIgnoreCase(result, "discard")) return null;
        return try state(.{ .string = result });
    }

    fn hub(d: Driver, io: Io, a: Alloc, on: ?bool) !bool {
        var argv: [7]Str = undefined;
        argv[0] = "uhubctl";
        argv[1] = "-l";
        argv[2] = try d.req("location");
        var n: usize = 3;
        if (d.port) |port| {
            argv[n] = "-p";
            argv[n + 1] = try a.print("{d}", .{port});
            n += 2;
        }
        if (on) |b| {
            argv[n] = "-a";
            argv[n + 1] = label(b);
            n += 2;
        }
        const result = try process.run(a, io, .{ .argv = argv[0..n], .stdout_limit = .limited(65536), .stderr_limit = .limited(4096), .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(10) }) } });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.DeviceRequestFailed;
        return hubState(result.stdout, argv[2], d.port, on != null);
    }

    fn radio(d: Driver, links: Links, io: Io, on: bool) !bool {
        const pin = gpio.parsePin(try d.req("pin")) orelse return error.InvalidValue;
        const code = try d.req(if (on) "on_code" else "off_code");
        const g = gpio.SysfsGpio{ .io = io, .root = links.root };
        try g.setValue(pin.line, pin.inverted);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.mem.print(&buf, "{s}/gpio{d}/value", .{ links.root, pin.line });
        const file = try Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only });
        defer file.close(io);
        const low: Str = if (pin.inverted) "1" else "0";
        defer file.writePositionalAll(io, low, 0) catch |err| std.log.warn("RF idle write failed: {s}", .{@errorName(err)});
        for (0..10) |_| for (0..25) |i| {
            const bit = i < 24 and i >= 24 - code.len and code[i + code.len - 24] == '1';
            try file.writePositionalAll(io, if (pin.inverted) "0" else "1", 0);
            try Io.sleep(io, .fromMicroseconds(if (bit) 1050 else 350), .awake);
            try file.writePositionalAll(io, low, 0);
            try Io.sleep(io, .fromMicroseconds(if (i == 24) 10850 else if (bit) 350 else 1050), .awake);
        };
        return on;
    }

    fn plug(d: Driver, io: Io, a: Alloc, on: ?bool) !bool {
        const Result = union(enum) { done: anyerror!bool, expired: Io.Cancelable!void };
        var queue: [2]Result = undefined;
        var tasks = Io.Select(Result).init(io, &queue);
        defer tasks.cancelDiscard();
        try tasks.concurrent(.done, plugCommand, .{ d, io, a, on });
        try tasks.concurrent(.expired, Io.sleep, .{ io, Io.Duration.fromSeconds(10), .awake });
        switch (try tasks.await()) {
            .done => |v| return v,
            .expired => |v| {
                try v;
                return error.Timeout;
            },
        }
    }
    fn plugCommand(d: Driver, io: Io, a: Alloc, on: ?bool) !bool {
        if (on == false) if (d.timer) |timer| {
            const clear = try d.exchange(io, a, "{\"count_down\":{\"delete_all_rules\":null}}");
            try acknowledge(clear, "count_down", "delete_all_rules");
            const cmd = try std.json.Stringify.valueAlloc(a, .{ .count_down = .{ .add_rule = .{ .enable = 1, .delay = try std.fmt.parseInt(u32, timer, 10), .act = 0, .name = "turn off" } } }, .{});
            try acknowledge(try d.exchange(io, a, cmd), "count_down", "add_rule");
            return false;
        };
        var child: ?Str = null;
        if (on == null or d.output != null) {
            const result = try d.exchange(io, a, "{\"system\":{\"get_sysinfo\":{}}}");
            const info = try field(try field(result, "system"), "get_sysinfo");
            if (d.output) |index| {
                const item = try at(try field(info, "children"), index);
                if (on == null) return state(try field(item, "state"));
                const id = try field(item, "id");
                if (id != .string) return error.InvalidResponse;
                child = id.string;
            } else return state(try field(info, "relay_state"));
        }
        const system = .{ .set_relay_state = .{ .state = @intFromBool(on.?) } };
        const command = if (child) |id| try std.json.Stringify.valueAlloc(a, .{ .system = system, .context = .{ .child_ids = .{id} } }, .{}) else try std.json.Stringify.valueAlloc(a, .{ .system = system }, .{});
        try acknowledge(try d.exchange(io, a, command), "system", "set_relay_state");
        return on.?;
    }
    fn exchange(d: Driver, io: Io, a: Alloc, command: Str) !V {
        const address = try d.req("address");
        const host = address[0 .. std.mem.findScalar(u8, address, '/') orelse address.len];
        const port = d.port orelse 9999;
        const stream = if (Io.net.IpAddress.parse(host, port)) |ip| try ip.connect(io, .{ .mode = .stream }) else |_| try (try Io.net.HostName.init(host)).connect(io, port, .{ .mode = .stream });
        defer stream.close(io);
        var buf: [4096]u8 = undefined;
        if (command.len > buf.len - 4) return error.InvalidValue;
        std.mem.writeInt(u32, buf[0..4], @intCast(command.len), .big);
        @memcpy(buf[4..][0..command.len], command);
        transform(buf[4..][0..command.len], false);
        var writer = stream.writer(io, &.{});
        try writer.interface.writeAll(buf[0 .. 4 + command.len]);
        try writer.interface.flush();
        var storage: [1024]u8 = undefined;
        var reader = stream.reader(io, &storage);
        try reader.interface.readSliceAll(buf[0..4]);
        const len = std.mem.readInt(u32, buf[0..4], .big);
        if (len > buf.len) return error.InvalidResponse;
        try reader.interface.readSliceAll(buf[0..len]);
        transform(buf[0..len], true);
        return std.json.parseFromSliceLeaky(V, a, buf[0..len], .{ .allocate = .alloc_always });
    }
};

pub fn transform(bytes: []u8, decode: bool) void {
    var key: u8 = 0xab;
    for (bytes) |*b| {
        const prev = b.*;
        b.* ^= key;
        key = if (decode) prev else b.*;
    }
}
fn acknowledge(v: V, component: Str, cmd: Str) !void {
    const err = try field(try field(try field(v, component), cmd), "err_code");
    if (err != .integer or err.integer != 0) return error.DeviceRequestFailed;
}
fn hubState(text: Str, location: Str, port: ?u16, changed: bool) !bool {
    const prefix = if (changed) "New status for hub " else "Current status for hub ";
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    var active = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            var parts = std.mem.tokenizeScalar(u8, trimmed[prefix.len..], ' ');
            active = eql(u8, parts.next() orelse "", location);
        } else if (active and std.mem.startsWith(u8, trimmed, "Port ")) {
            var parts = std.mem.tokenizeAny(u8, trimmed[5..], ": \t");
            const id = std.fmt.parseInt(u16, parts.next() orelse continue, 10) catch continue;
            if (port != null and id != port.?) continue;
            while (parts.next()) |part| {
                if (eql(u8, part, "power")) return true;
                if (eql(u8, part, "off")) return false;
            }
        }
    }
    return error.InvalidResponse;
}
fn escape(raw: Str) @TypeOf(std.fmt.alt(std.Uri.Component{ .raw = "" }, .formatEscaped)) {
    return std.fmt.alt(std.Uri.Component{ .raw = raw }, .formatEscaped);
}
fn field(v: V, key: Str) !V {
    if (v != .object) return error.InvalidResponse;
    return v.object.get(key) orelse error.InvalidResponse;
}
fn at(v: V, i: usize) !V {
    if (v != .array or i >= v.array.items.len) return error.InvalidResponse;
    return v.array.items[i];
}
/// Python truth of a Klipper object's `value`.
pub fn truthy(v: V) !bool {
    return switch (v) {
        .bool => v.bool,
        .integer => v.integer != 0,
        .float => v.float != 0,
        else => error.InvalidResponse,
    };
}
/// Null unless both parts are set (power.py `enable_basic_authentication`).
pub fn basicAuthorization(a: Alloc, user: Str, password: Str) !?Str {
    if (user.len == 0 or password.len == 0) return null;
    const text = try a.print("{s}:{s}", .{ user, password });
    defer a.free(text);
    return try a.print("Basic {b64}", .{text});
}
fn label(b: bool) Str {
    return if (b) "on" else "off";
}
fn state(v: V) !bool {
    switch (v) {
        .bool => return v.bool,
        .integer => if (v.integer == 0 or v.integer == 1) return v.integer == 1,
        .string => {
            if (std.ascii.eqlIgnoreCase(v.string, "on") or eql(u8, v.string, "1")) return true;
            if (std.ascii.eqlIgnoreCase(v.string, "off") or eql(u8, v.string, "0")) return false;
        },
        else => {},
    }
    return error.InvalidResponse;
}

const testing = std.testing;
test "native power responses select only configured output and respect timers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power d]\naddress: localhost\noutput_id: 2\ntimer: 5\nuser: u\ntoken: t\ndevice: lamp\ndevice_id: 1\n");
    for ([_]struct { Kind, Str, bool }{
        .{ .tasmota, "{\"POWER1\":\"ON\",\"POWER2\":\"OFF\"}", false },
        .{ .shelly, "{\"ison\":true,\"timer_remaining\":2}", false },
        .{ .homeassistant, "{\"state\":\"on\"}", true },
        .{ .homeseer, "{\"Devices\":[{\"status\":\"Off\"}]}", false },
        .{ .hue, "{\"state\":{\"on\":true}}", true },
        .{ .loxonev1, "{\"LL\":{\"value\":\"1\"}}", true },
        .{ .smartthings, "{\"switch\":{\"value\":\"on\"}}", true },
    }) |case| {
        const driver = try Driver.init(&cfg, "power d", case[0]);
        const v = try std.json.parseFromSliceLeaky(V, a, case[1], .{});
        try testing.expectEqual(case[2], try driver.response(a, v, null));
        try testing.expectError(error.InvalidResponse, driver.response(a, .null, null));
    }
    try testing.expect(!try hubState("Current status for hub 1-1 [x]\n  Port 1: 0100 power\n  Port 2: 0000 off\n", "1-1", 2, false));
    try testing.expectError(error.InvalidResponse, hubState("Current status for hub 1-12\n Port 2: 0000 off", "1-1", 2, false));
    const plug = try Driver.init(&cfg, "power d", .tplink_smartplug);
    try testing.expectEqual(@as(?u16, 2), plug.output);
    try acknowledge(try std.json.parseFromSliceLeaky(V, a, "{\"system\":{\"set_relay_state\":{\"err_code\":0}}}", .{}), "system", "set_relay_state");
    var bytes = "abc".*;
    transform(&bytes, false);
    try testing.expectEqualSlices(u8, &.{ 0xca, 0xa8, 0xcb }, &bytes);
    transform(&bytes, true);
    try testing.expectEqualStrings("abc", &bytes);
}

test "device base URLs keep address paths and drop outer slashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Kind, Str, Str }{
        .{ .tasmota, "10.0.0.2/", "http://10.0.0.2:80" },
        .{ .tasmota, "10.0.0.2:8080", "http://10.0.0.2:8080" },
        .{ .shelly, "host/proxy/plug", "http://host:80/proxy/plug" },
        .{ .smartthings, "api.smartthings.com", "https://api.smartthings.com" },
    }) |case| {
        var cfg = Config.init(a);
        defer cfg.deinit();
        try cfg.parseString(try a.print("[power d]\naddress: {s}\ntoken: t\ndevice: lamp\n", .{case[1]}));
        try testing.expectEqualStrings(case[2], try (try Driver.init(&cfg, "power d", case[0])).baseUrl(a));
    }
}

fn testRequest(a: Alloc, kind: Kind, options: Str, on: ?bool) !Driver.Request {
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power d]\naddress: host\n");
    try cfg.parseString(options);
    return (try Driver.init(&cfg, "power d", kind)).httpRequest(.empty, a, on);
}

test "Tasmota and Shelly requests name the relay, state, timer and escaped password" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [256]u8 = @splat('p');
    for ([_]struct { Kind, Str, ?bool, Str }{
        .{ .tasmota, "", true, "http://host:80/cm?user=admin&password=&cmnd=Power1%20on" },
        .{ .tasmota, "", false, "http://host:80/cm?user=admin&password=&cmnd=Power1%20off" },
        .{ .tasmota, "", null, "http://host:80/cm?user=admin&password=&cmnd=Power1" },
        .{ .tasmota, "[power d]\noutput_id: 2\npassword: a&b+c=d\n", true, "http://host:80/cm?user=admin&password=a%26b%2Bc%3Dd&cmnd=Power2%20on" },
        .{ .tasmota, "[power d]\ntimer: 5\n", false, "http://host:80/cm?user=admin&password=&cmnd=Backlog%20Delay%2050%3B%20Power1%20off" },
        .{ .tasmota, "[power d]\npassword: " ++ long ++ "\n", null, "http://host:80/cm?user=admin&password=" ++ long ++ "&cmnd=Power1" },
        .{ .shelly, "", true, "http://host:80/relay/0?turn=on" },
        .{ .shelly, "", false, "http://host:80/relay/0?turn=off" },
        .{ .shelly, "", null, "http://host:80/relay/0" },
        .{ .shelly, "[power d]\noutput_id: 1\ntimer: 5\n", true, "http://host:80/relay/1?turn=on" },
        .{ .shelly, "[power d]\noutput_id: 1\ntimer: 5\n", false, "http://host:80/relay/1?turn=on&timer=5" },
        .{ .shelly, "[power d]\ntimer: 5\n", null, "http://host:80/relay/0" },
        .{ .shelly, "[power d]\ntimer:\n", false, "http://host:80/relay/0?turn=off" },
        .{ .tasmota, "[power d]\ntimer:\n", false, "http://host:80/cm?user=admin&password=&cmnd=Power1%20off" },
    }) |case| {
        const request = try testRequest(a, case[0], case[1], case[2]);
        try testing.expectEqualStrings(case[3], request.url);
        try testing.expectEqual(std.http.Method.GET, request.method);
        try testing.expectEqual(@as(usize, 0), request.header_count);
    }
}

test "a blank timer is no timer in responses and TP-Link setup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg = Config.init(a);
    defer cfg.deinit();
    try cfg.parseString("[power d]\naddress: host\ntimer:\n");
    const shelly = try Driver.init(&cfg, "power d", .shelly);
    try testing.expect(try shelly.response(a, try std.json.parseFromSliceLeaky(V, a, "{\"ison\":true}", .{}), null));
    const tasmota = try Driver.init(&cfg, "power d", .tasmota);
    try testing.expect(try tasmota.response(a, try std.json.parseFromSliceLeaky(V, a, "{\"POWER1\":\"ON\"}", .{}), false));
    try testing.expectEqual(@as(?Str, null), (try Driver.init(&cfg, "power d", .tplink_smartplug)).timer);
}

test "device requests release partial allocations" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: Alloc) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const options = "[power d]\npassword: a&b\ntoken: t\ndevice: lamp\ndevice_id: 1\nuser: u\noutput_id: 1\n";
            for ([_]Kind{ .tasmota, .shelly, .homeseer, .homeassistant, .loxonev1, .smartthings, .hue }) |kind|
                for ([_]?bool{ true, false, null }) |on| {
                    _ = try testRequest(arena.allocator(), kind, options, on);
                };
        }
    }.run, .{});
}

test "fuzz device requests: arbitrary addresses never crash and passwords stay one query value" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var raw: [24]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            // Printable, so the bytes survive as one option line.
            for (&raw) |*byte| byte.* = '!' + byte.* % ('~' - '!' + 1);
            const on: ?bool = switch (smith.valueRangeAtMostWithHash(u8, 0, 2, 1)) {
                0 => null,
                1 => false,
                else => true,
            };
            for ([_]Kind{ .tasmota, .shelly }) |kind|
                _ = testRequest(a, kind, try a.print("[power d]\naddress: {s}\n", .{raw}), on) catch |err| {
                    if (err == error.OutOfMemory) return err;
                };
            var vars: std.json.ObjectMap = .empty;
            try vars.put(a, "secret", .{ .string = &raw });
            var cfg = Config.init(a);
            defer cfg.deinit();
            try cfg.parseString("[power d]\naddress: host\npassword: {secret}\n");
            const url = (try (try Driver.init(&cfg, "power d", .tasmota)).httpRequest(vars, a, on)).url;
            const start = std.mem.find(u8, url, "password=").? + "password=".len;
            const encoded = url[start..std.mem.findPos(u8, url, start, "&cmnd=").?];
            try testing.expect(std.mem.findAny(u8, encoded, "&+#? ") == null);
            try testing.expectEqualStrings(&raw, try (std.Uri.Component{ .percent_encoded = encoded }).toRawMaybeAlloc(a));
        }
    }.run, .{});
}

test "basic credentials need both parts and object values follow Python truth" {
    const a = testing.allocator;
    try testing.expectEqual(@as(?Str, null), try basicAuthorization(a, "admin", ""));
    const value = (try basicAuthorization(a, "admin", "pw")).?;
    defer a.free(value);
    try testing.expectEqualStrings("Basic YWRtaW46cHc=", value);
    try testing.expect(try truthy(.{ .integer = 2 }));
    try testing.expect(!try truthy(.{ .float = 0 }));
    try testing.expectError(error.InvalidResponse, truthy(.null));
}

test "native adapters fail without providers or invalid radio codes" {
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[power d]\nobject_name: output_pin test\ncommand_payload: {command}\ncommand_topic: out\nstate_topic: in\npin: gpio7\non_code: 12\noff_code: 0\nlocation: 1-1\n");
    for ([_]Kind{ .mqtt, .klipper_device }) |kind| {
        const d = try Driver.init(&cfg, "power d", kind);
        try testing.expectError(error.NotReady, d.run(.{}, testing.io, testing.allocator, true));
    }
    try testing.expectError(error.InvalidValue, Driver.init(&cfg, "power d", .rf));
    _ = try Driver.init(&cfg, "power d", .uhubctl);
}

test "fuzz native power response and plug frame handling" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var raw: [80]u8 = undefined;
            smith.bytesWithHash(&raw, 1);
            const saved = raw;
            transform(&raw, false);
            transform(&raw, true);
            try testing.expectEqualSlices(u8, &saved, &raw);
            _ = hubState(&raw, "1", null, false) catch false;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var cfg = Config.init(a);
            defer cfg.deinit();
            try cfg.parseString("[power d]\naddress: localhost\n");
            const d = try Driver.init(&cfg, "power d", .tasmota);
            const v = std.json.parseFromSliceLeaky(V, a, &raw, .{}) catch V{ .string = &raw };
            _ = d.response(a, v, null) catch false;
            _ = state(v) catch false;
            _ = truthy(v) catch false;
            const authorization = (try basicAuthorization(a, raw[0..40], raw[40..])).?;
            try testing.expect(std.mem.findAny(u8, authorization, "\r\n") == null);
        }
    }.run, .{});
}
