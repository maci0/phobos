//! GPIO buttons with debounced edge events and bounded action templates.
const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const gpio = @import("gpio_input.zig");
const templates = @import("sensor_template.zig");
const notify = @import("../server/notify.zig");
const Core = @import("../server/core.zig").Core;
const Config = @import("../config/confighelper.zig").ConfigParser;
const clock = @import("../util/clock.zig");
const sleep = @import("../util/sleep.zig");
const json = @import("../json/value.zig");
const Value = std.json.Value;
const max_user_data_bytes = 64 * 1024;
/// Cap on configured buttons. Each live button pins a GPIO input handle and
/// two tasks in `start`, so the map must not grow unbounded from a fat config.
pub const max_buttons: usize = 64;
/// Debounced events held while a template of the same button still runs.
const max_pending_events = 8;

pub const Event = struct {
    elapsed_time: f64 = 0,
    received_time: f64 = 0,
    render_time: f64 = 0,
    pressed: bool = false,
};

pub const Button = struct {
    name: []const u8,
    pin: gpio.Pin,
    minimum_event_time: f64 = 0,
    debounce_period: f64 = 0.05,
    on_press: ?templates.Template = null,
    on_release: ?templates.Template = null,
    event: Event = .{},
    user_data: Value = .{ .object = .empty },
    candidate: bool = false,
    stable: bool = false,
    debounce_at: ?f64 = null,
    last_event_time: f64 = 0,
    pending: [max_pending_events]Event = undefined,
    pending_count: usize = 0,
    input: ?gpio.Input = null,
    reader: ?std.Io.Future(void) = null,
    /// Set under Core when a debounce period starts.
    wake: std.Io.Event = .unset,
    worker: ?std.Io.Future(void) = null,
    owner: *ButtonCtx,

    fn deinit(self: *Button, alloc: std.mem.Allocator) void {
        if (self.on_press) |*template| template.deinit();
        if (self.on_release) |*template| template.deinit();
        json.free(alloc, self.user_data);
        alloc.free(self.name);
    }

    /// Core held: turn an expired debounce period into a pending event.
    fn settle(self: *Button, now: f64) void {
        const at = self.debounce_at orelse return;
        if (now < at) return;
        self.debounce_at = null;
        if (self.stable == self.candidate) return;
        self.stable = self.candidate;
        const elapsed = @max(0, at - self.last_event_time);
        self.last_event_time = at;
        if (elapsed < self.minimum_event_time) return;
        if ((if (self.stable) self.on_press else self.on_release) == null) return;
        if (self.pending_count == self.pending.len) {
            std.log.warn("button '{s}' event dropped, its templates are still running", .{self.name});
            return;
        }
        self.pending[self.pending_count] = .{ .pressed = self.stable, .elapsed_time = elapsed, .received_time = at };
        self.pending_count += 1;
    }
};

pub const ButtonCtx = struct {
    gpa: std.mem.Allocator,
    bus: ?*notify.NotifyBus,
    io: ?std.Io = null,
    core: ?*Core = null,
    gpio_root: []const u8 = "/dev",
    buttons: std.StringHashMap(*Button),
    stopped: std.Io.Event = .unset,
    method_ctx: ?*anyopaque = null,
    /// Called under Core. Blocking methods must release Core themselves.
    call_method: ?*const fn (*anyopaque, []const u8, Value, std.mem.Allocator) anyerror!Value = null,

    pub fn init(alloc: std.mem.Allocator, bus: ?*notify.NotifyBus) ButtonCtx {
        return .{ .gpa = alloc, .bus = bus, .buttons = std.StringHashMap(*Button).init(alloc) };
    }

    pub fn deinit(self: *ButtonCtx) void {
        self.stop();
        var it = self.buttons.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(self.gpa);
            self.gpa.destroy(entry.value_ptr.*);
        }
        self.buttons.deinit();
    }

    /// A button with an invalid option is logged and skipped, as in button.py.
    pub fn configure(self: *ButtonCtx, cfg: *const Config) !void {
        const sections = try cfg.sectionNames(self.gpa);
        defer self.gpa.free(sections);
        for (sections) |section| {
            if (!std.mem.startsWith(u8, section, "button ")) continue;
            self.configureButton(cfg, section) catch |err| {
                if (err == error.OutOfMemory) return err;
                std.log.warn("failed to load button [{s}]: {}", .{ section, err });
            };
        }
    }

    fn configureButton(self: *ButtonCtx, cfg: *const Config, section: []const u8) !void {
        // button.py names a button after the last word of its section.
        const name = section[std.mem.findScalarLast(u8, section, ' ').? + 1 ..];
        if (name.len == 0 or self.buttons.contains(name)) return error.InvalidButton;
        if (self.buttons.count() >= max_buttons) return error.InvalidButton;
        const press = cfg.get(section, "on_press");
        const release = cfg.get(section, "on_release");
        if (press == null and release == null) return error.MissingButtonTemplate;
        const minimum = cfg.getFloat(section, "minimum_event_time") catch |err| if (err == error.NoOption) @as(f64, 0) else return err;
        const debounce = cfg.getFloat(section, "debounce_period") catch |err| if (err == error.NoOption) @as(f64, 0.05) else return err;
        if (minimum < 0 or debounce < 0.01) return error.InvalidButton;
        const pin = try gpio.parsePin(cfg.get(section, "pin") orelse return error.InvalidPin);
        const button = try self.gpa.create(Button);
        errdefer self.gpa.destroy(button);
        button.* = .{ .name = try self.gpa.dupe(u8, name), .pin = pin, .minimum_event_time = minimum, .debounce_period = debounce, .owner = self };
        errdefer button.deinit(self.gpa);
        if (press) |source| button.on_press = try templates.Template.init(self.gpa, source);
        if (release) |source| button.on_release = try templates.Template.init(self.gpa, source);
        const key = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(key);
        try self.buttons.put(key, button);
    }

    /// Explicit daemon startup; tests ingest fake edges and tick synchronously.
    /// A button whose GPIO line is unavailable stays idle.
    pub fn start(self: *ButtonCtx, io: std.Io) void {
        self.io = io;
        self.stopped.reset();
        var it = self.buttons.valueIterator();
        while (it.next()) |item| self.startButton(item.*, io) catch |err| {
            std.log.warn("button '{s}' not started: {}", .{ item.*.name, err });
            stopButton(item.*, io);
        };
    }

    fn startButton(self: *ButtonCtx, button: *Button, io: std.Io) !void {
        if (button.input != null) return;
        button.input = try gpio.Input.open(io, self.gpio_root, button.pin);
        self.initialize(button, try button.input.?.value(io), clock.monotonicSeconds(io));
        button.worker = try io.concurrent(runTemplates, .{button});
        button.reader = try io.concurrent(readEdges, .{button});
    }

    pub fn stop(self: *ButtonCtx) void {
        const io = self.io orelse return;
        self.stopped.set(io);
        var it = self.buttons.valueIterator();
        while (it.next()) |item| stopButton(item.*, io);
    }

    /// Core must be free: a running template may need it to finish.
    fn stopButton(button: *Button, io: std.Io) void {
        if (button.reader) |*reader| reader.cancel(io);
        button.reader = null;
        if (button.worker) |*worker| worker.cancel(io);
        button.worker = null;
        if (button.input) |input| input.close(io);
        button.input = null;
    }

    pub fn initialize(_: *ButtonCtx, button: *Button, pressed: bool, now: f64) void {
        button.stable = pressed;
        button.candidate = pressed;
        button.event.pressed = pressed;
        button.last_event_time = now;
        button.debounce_at = null;
    }

    /// Edge readers call under Core; templates run on the button's own worker.
    pub fn edge(self: *ButtonCtx, name: []const u8, pressed: bool, now: f64) !void {
        const button = self.buttons.get(name) orelse return error.NotFound;
        // The worker may still be rendering when the last period ends.
        button.settle(now);
        button.candidate = pressed;
        if (button.debounce_at == null) button.debounce_at = now + button.debounce_period;
        if (self.io) |io| button.wake.set(io);
    }

    pub fn tick(self: *ButtonCtx, now: f64, alloc: std.mem.Allocator) !void {
        // Sorted by name: hash iteration order would fire same-tick button
        // templates (and their side effects) in allocation-dependent order.
        var names = try self.gpa.alloc([]const u8, self.buttons.count());
        defer self.gpa.free(names);
        var it = self.buttons.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| {
            names[i] = k.*;
            i += 1;
        }
        sort_strings.sort(names);
        for (names) |name| {
            const button = self.buttons.get(name).?;
            button.settle(now);
            while (button.pending_count != 0) try self.renderNext(button, now, alloc);
        }
    }

    /// Core held; a template method may release it. `now` is passed in so a
    /// seeded tick replay keeps its timeline.
    fn renderNext(self: *ButtonCtx, button: *Button, now: f64, alloc: std.mem.Allocator) !void {
        button.event = button.pending[0];
        button.event.render_time = now;
        button.pending_count -= 1;
        @memmove(button.pending[0..button.pending_count], button.pending[1..][0..button.pending_count]);
        const template = if (button.event.pressed) &button.on_press.? else &button.on_release.?;
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "event", try eventValue(alloc, button.event));
        var user_data = (try json.deepCopy(alloc, button.user_data)).object;
        try user_data.put(alloc, "__native", .{ .string = "user_data" });
        try vars.put(alloc, "user_data", .{ .object = user_data });
        var rendering = Render{ .ctx = self, .button = button };
        _ = template.renderText(alloc, vars, .{ .ctx = &rendering, .call = Render.call }) catch |err|
            std.log.warn("button '{s}' template failed: {}", .{ button.name, err });
    }
};

const Render = struct {
    ctx: *ButtonCtx,
    button: *Button,
    notified: bool = false,

    fn call(raw: *anyopaque, name: []const u8, args: []const Value, kwargs: std.json.ObjectMap, alloc: std.mem.Allocator) templates.RenderError!Value {
        const self: *Render = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, name, "call_method")) {
            if (args.len == 0 or args.len > 2 or args[0] != .string) return error.EvalError;
            const params: Value = if (args.len == 2) args[1] else .{ .object = kwargs };
            if (params != .object) return error.EvalError;
            const method = self.ctx.call_method orelse return error.EvalError;
            return method(self.ctx.method_ctx orelse return error.EvalError, args[0].string, params, alloc) catch |err| {
                std.log.warn("button '{s}' call_method '{s}' failed: {}", .{ self.button.name, args[0].string, err });
                return error.EvalError;
            };
        }
        if (std.mem.eql(u8, name, "user_data.__setitem__")) {
            if (args.len != 2 or args[0] != .string or std.mem.eql(u8, args[0].string, "__native")) return error.EvalError;
            var updated = (try json.deepCopy(alloc, self.button.user_data)).object;
            try updated.put(alloc, args[0].string, args[1]);
            var storage: [max_user_data_bytes]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&storage);
            std.json.Stringify.value(Value{ .object = updated }, .{}, &writer) catch return error.OutOfMemory;
            const owned = try json.deepCopy(self.ctx.gpa, .{ .object = updated });
            json.free(self.ctx.gpa, self.button.user_data);
            self.button.user_data = owned;
            return .null;
        }
        if (std.mem.eql(u8, name, "send_notification")) {
            if (args.len > 1) return error.EvalError;
            if (self.notified) return .null;
            self.notified = true;
            const bus = self.ctx.bus orelse return .null;
            const io = self.ctx.io orelse return .null;
            var status: std.json.ObjectMap = .empty;
            try status.put(alloc, "name", .{ .string = self.button.name });
            try status.put(alloc, "type", .{ .string = "gpio" });
            try status.put(alloc, "event", try eventValue(alloc, self.button.event));
            try status.put(alloc, "aux", if (args.len == 1) args[0] else .null);
            var params: std.json.Array = .init(alloc);
            try params.append(.{ .object = status });
            bus.emitLocked(io, notify.names.button_event, .{ .array = params }) catch |err| {
                std.log.warn("button '{s}' event notification failed: {}", .{ self.button.name, err });
                return error.EvalError;
            };
            return .null;
        }
        return error.EvalError;
    }
};

fn eventValue(alloc: std.mem.Allocator, event: Event) error{OutOfMemory}!Value {
    var value: std.json.ObjectMap = .empty;
    try value.put(alloc, "elapsed_time", .{ .float = event.elapsed_time });
    try value.put(alloc, "received_time", .{ .float = event.received_time });
    try value.put(alloc, "render_time", .{ .float = event.render_time });
    try value.put(alloc, "pressed", .{ .bool = event.pressed });
    return .{ .object = value };
}

fn readEdges(button: *Button) void {
    const ctx = button.owner;
    const io = ctx.io orelse return;
    const input = button.input orelse return;
    while (!ctx.stopped.isSet()) {
        const pressed = input.read(io) catch |err| {
            if (err != error.Canceled) std.log.warn("button '{s}' GPIO read failed: {}", .{ button.name, err });
            return;
        };
        if (ctx.core) |core| core.lock(io);
        defer if (ctx.core) |core| core.unlock(io);
        ctx.edge(button.name, pressed, clock.monotonicSeconds(io)) catch |err|
            std.log.warn("button '{s}' edge failed: {}", .{ button.name, err });
    }
}

/// One worker per button, as button.py locks per button: a template waiting on
/// a long gcode script must not hold back another button's emergency stop.
fn runTemplates(button: *Button) void {
    const ctx = button.owner;
    const io = ctx.io orelse return;
    // A canceled template method consumes the cancellation, hence the flag.
    while (!ctx.stopped.isSet()) {
        button.wake.wait(io) catch return;
        const deadline = blk: {
            if (ctx.core) |core| core.lock(io);
            defer if (ctx.core) |core| core.unlock(io);
            button.wake.reset();
            break :blk button.debounce_at;
        };
        if (deadline) |at| {
            const seconds = @max(0, at - clock.monotonicSeconds(io));
            if (sleep.untilStopped(io, .fromNanoseconds(std.math.lossyCast(i96, @ceil(seconds * std.time.ns_per_s))), &ctx.stopped)) return;
        }
        if (ctx.core) |core| core.lock(io);
        defer if (ctx.core) |core| core.unlock(io);
        button.settle(@max(clock.monotonicSeconds(io), deadline orelse 0));
        while (button.pending_count != 0 and !ctx.stopped.isSet()) {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            ctx.renderNext(button, clock.monotonicSeconds(io), arena.allocator()) catch |err|
                std.log.warn("button '{s}' event failed: {}", .{ button.name, err });
        }
    }
}

test "button templates dispatch methods, persist user data and debounce GPIO edges" {
    const Calls = struct {
        count: usize = 0,
        fn call(raw: *anyopaque, method: []const u8, params: Value, _: std.mem.Allocator) !Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("test.action", method);
            try std.testing.expectEqualStrings("psu", params.object.get("device").?.string);
            self.count += 1;
            return .null;
        }
    };
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button front test]\npin: !gpiochip0/gpio23\nminimum_event_time: 0.1\non_press:\n {% do user_data.__setitem__('count', user_data.count|default(0) + 1) %}\n {% do call_method('test.action', device='psu') %}\non_release:\n {% do user_data.__setitem__('released', event.pressed) %}\n");
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    var calls: Calls = .{};
    ctx.method_ctx = &calls;
    ctx.call_method = Calls.call;
    const button = ctx.buttons.get("test").?;
    ctx.initialize(button, false, 1);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try ctx.edge("test", true, 1.2);
    try ctx.edge("test", false, 1.21);
    try ctx.tick(1.26, a);
    try std.testing.expectEqual(@as(usize, 0), calls.count);
    try ctx.edge("test", true, 1.3);
    try ctx.tick(1.34, a);
    try std.testing.expectEqual(@as(usize, 0), calls.count);
    try ctx.tick(1.36, a);
    try std.testing.expectEqual(@as(usize, 1), calls.count);
    try std.testing.expectEqual(@as(i64, 1), button.user_data.object.get("count").?.integer);
    try std.testing.expect(button.event.pressed);
    try ctx.edge("test", false, 1.5);
    try ctx.tick(1.56, a);
    try std.testing.expectEqual(false, button.user_data.object.get("released").?.bool);
    try ctx.edge("test", true, 1.7);
    try ctx.tick(1.76, a);
    try std.testing.expectEqual(@as(i64, 2), button.user_data.object.get("count").?.integer);
}

test "configure caps buttons at max_buttons" {
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    for (0..max_buttons + 1) |i| {
        const text = try std.fmt.allocPrint(std.testing.allocator, "[button b{d}]\npin: !gpiochip0/gpio23\non_press: G28\n", .{i});
        defer std.testing.allocator.free(text);
        var cfg = Config.init(std.testing.allocator);
        defer cfg.deinit();
        try cfg.parseString(text);
        if (i == max_buttons) {
            var name: [16]u8 = undefined;
            try std.testing.expectError(error.InvalidButton, ctx.configureButton(&cfg, try std.mem.print(&name, "button b{d}", .{i})));
        }
        try ctx.configure(&cfg);
    }
    try std.testing.expectEqual(max_buttons, ctx.buttons.count());
}

test "button config skips only buttons with missing templates, invalid pins and invalid timings" {
    for ([_][]const u8{
        "[button test]\npin: gpio2\n[button good]\npin: gpio3\non_press: test\n",
        "[button test]\npin: invalid\non_press: test\n[button good]\npin: gpio3\non_press: test\n",
        "[button test]\npin: gpio2\non_press: test\ndebounce_period: 0.001\n[button good]\npin: gpio3\non_press: test\n",
    }) |source| {
        var cfg = Config.init(std.testing.allocator);
        defer cfg.deinit();
        try cfg.parseString(source);
        var ctx = ButtonCtx.init(std.testing.allocator, null);
        defer ctx.deinit();
        if (ctx.configureButton(&cfg, "button test")) |_| return error.TestUnexpectedResult else |_| {}
        try ctx.configure(&cfg);
        try std.testing.expect(ctx.buttons.get("test") == null and ctx.buttons.get("good") != null);
    }
}

test "button configuration releases partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var cfg = Config.init(alloc);
            defer cfg.deinit();
            try cfg.parseString("[button test]\npin: gpio2\non_press: {% do send_notification() %}\non_release: {% do send_notification('released') %}\n");
            var ctx = ButtonCtx.init(alloc, null);
            defer ctx.deinit();
            try ctx.configure(&cfg);
        }
    }.run, .{});
}

test "button reader consumes a fake GPIO edge and joins before closing its input" {
    const io = std.testing.io;
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\non_press: {% do send_notification() %}\n");
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes: [16]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[8..12], 1, .native);
    try tmp.dir.writeFile(io, .{ .sub_path = "events", .data = &bytes });
    const button = ctx.buttons.get("test").?;
    ctx.io = io;
    button.input = .{ .file = try tmp.dir.openFile(io, "events", .{}) };
    var done: std.Io.Event = .unset;
    const Reader = struct {
        fn run(btn: *Button, completed: *std.Io.Event, aio: std.Io) void {
            defer completed.set(aio);
            readEdges(btn);
        }
    };
    button.reader = try io.concurrent(Reader.run, .{ button, &done, io });
    try done.waitTimeout(io, .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) });
    ctx.stop();
    try std.testing.expect(button.candidate);
    try std.testing.expect(button.input == null and button.reader == null);
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    ctx.gpio_root = root;
    try std.testing.expectError(error.FileNotFound, ctx.startButton(button, io));
    ctx.start(io);
    try std.testing.expect(button.input == null and button.reader == null and button.worker == null);
}

test "a button waiting on its method does not delay another button" {
    const io = std.testing.io;
    const Calls = struct {
        core: Core = .init(),
        slow_started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        stopped: std.Io.Event = .unset,
        repeats: usize = 0,
        fn call(raw: *anyopaque, method: []const u8, _: Value, _: std.mem.Allocator) !Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, method, "estop")) {
                self.stopped.set(std.testing.io);
                return .null;
            }
            self.repeats += 1;
            self.core.unlock(std.testing.io);
            defer self.core.lock(std.testing.io);
            self.slow_started.set(std.testing.io);
            try self.release.wait(std.testing.io);
            return .null;
        }
    };
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button heat]\npin: gpio2\ndebounce_period: 0.01\non_press: {% do call_method('slow') %}\non_release: {% do call_method('slow') %}\n[button estop]\npin: gpio3\ndebounce_period: 0.01\non_press: {% do call_method('estop') %}\n");
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    var calls: Calls = .{};
    ctx.io = io;
    ctx.core = &calls.core;
    ctx.method_ctx = &calls;
    ctx.call_method = Calls.call;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    var it = ctx.buttons.valueIterator();
    while (it.next()) |item| item.*.worker = try io.concurrent(runTemplates, .{item.*});
    const press = struct {
        fn at(context: *ButtonCtx, name: []const u8, pressed: bool) !void {
            try context.edge(name, pressed, clock.monotonicSeconds(std.testing.io));
        }
    }.at;
    try calls.core.run(io, press, .{ &ctx, "heat", true });
    try calls.slow_started.waitTimeout(io, timeout);
    try calls.core.run(io, press, .{ &ctx, "estop", true });
    try calls.stopped.waitTimeout(io, timeout);
    // A release and a new press during the first template are both kept.
    const button = ctx.buttons.get("heat").?;
    const now = clock.monotonicSeconds(io);
    try calls.core.run(io, ButtonCtx.edge, .{ &ctx, "heat", false, now });
    try calls.core.run(io, ButtonCtx.edge, .{ &ctx, "heat", true, now + 1 });
    try std.testing.expectEqual(@as(usize, 1), button.pending_count);
    try std.testing.expectApproxEqAbs(now + 0.01, button.pending[0].received_time, 1e-6);
    ctx.stop();
    try std.testing.expectEqual(@as(usize, 1), calls.repeats);
}

test "button notification reaches a socket once with event fields and auxiliary data" {
    const io = std.testing.io;
    const Connections = @import("../server/connections.zig").Connections;
    const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
    var core = Core.init();
    var connections = Connections.init(std.testing.allocator, &core);
    defer connections.deinit(io);
    var bus = notify.NotifyBus.init(&core, &connections);
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
    const Writer = struct {
        writer: std.Io.net.Stream.Writer,
        fn write(raw: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.writer.interface.writeAll(bytes);
            try self.writer.interface.writeByte('\n');
            try self.writer.interface.flush();
        }
    };
    var writer: Writer = .{ .writer = server.writer(deadline.io(), &.{}) };
    const connection = try connections.add(io, false);
    connections.attachWriter(io, connection, &writer, Writer.write);
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\non_press: {% do send_notification('first') %}{% do send_notification('second') %}\n");
    var ctx = ButtonCtx.init(std.testing.allocator, &bus);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    ctx.io = io;
    ctx.core = &core;
    ctx.initialize(ctx.buttons.get("test").?, false, 1);
    try ctx.edge("test", true, 2);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try core.run(io, ButtonCtx.tick, .{ &ctx, 2.1, arena.allocator() });
    var read_buffer: [2048]u8 = undefined;
    var reader = client.reader(deadline.io(), &read_buffer);
    const frame = try reader.interface.takeDelimiterExclusive('\n');
    const parsed = try std.json.parseFromSliceLeaky(Value, arena.allocator(), frame, .{});
    try std.testing.expectEqualStrings("notify_button_event", parsed.object.get("method").?.string);
    const status = parsed.object.get("params").?.array.items[0].object;
    try std.testing.expectEqualStrings("test", status.get("name").?.string);
    try std.testing.expectEqualStrings("first", status.get("aux").?.string);
    try std.testing.expect(status.get("event").?.object.get("pressed").?.bool);
    try std.testing.expectEqual(@as(u8, '\n'), try reader.interface.takeByte());
    try std.testing.expectEqual(@as(usize, 0), reader.interface.bufferedLen());
}

test "fuzz button edge timing and templates stay bounded" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var cfg = Config.init(std.testing.allocator);
            defer cfg.deinit();
            try cfg.parseString("[button test]\npin: gpio2\non_press: {% do user_data.__setitem__('pressed', true) %}\non_release: {% do send_notification() %}\n");
            var ctx = ButtonCtx.init(std.testing.allocator, null);
            defer ctx.deinit();
            try ctx.configure(&cfg);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var now: f64 = 0;
            for (0..16) |index| {
                now += @as(f64, @floatFromInt(smith.valueRangeAtMostWithHash(u8, 0, 100, @intCast(index)))) / 100;
                try ctx.edge("test", index % 2 == 0, now);
                try std.testing.expect(ctx.buttons.get("test").?.pending_count <= max_pending_events);
                try ctx.tick(now + 0.1, arena.allocator());
            }
        }
    }.run, .{});
}
