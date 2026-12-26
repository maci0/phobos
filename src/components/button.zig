//! GPIO buttons with debounced edge events and bounded action templates.
const std = @import("std");
const util_alloc = @import("../util/alloc.zig");
const sortedKeys = @import("power.zig").sortedKeys;
const gpio = @import("gpio_input.zig");
const templates = @import("sensor_template.zig");
const notify = @import("../server/notify.zig");
const Core = @import("../server/core.zig").Core;
const ServerInfo = @import("../server/methods.zig").ServerInfo;
const Config = @import("../config/confighelper.zig").ConfigParser;
const clock = @import("../util/clock.zig");
const sleep = @import("../util/sleep.zig");
const json = @import("../json/value.zig");
const Value = std.json.Value;
const max_user_data_bytes = 64 * 1024;
/// Limit on configured buttons. Each live button holds a GPIO input handle and
/// two tasks in `start`, so a large config must not grow the map without bound.
pub const max_buttons: usize = 64;
/// Debounced events of one button that are running or waiting. A template that
/// can stop the printer gets one more slot, so waiting events never refuse it.
const max_events = 9;
const stop_method = "printer.emergency_stop";

pub const Event = struct {
    elapsed_time: f64 = 0,
    received_time: f64 = 0,
    render_time: f64 = 0,
    pressed: bool = false,
};

const Pending = struct {
    id: u64,
    event: Event,
    started: bool = false,
};

const Action = struct {
    template: templates.Template,
    /// The template names the emergency stop, so it does not wait for the
    /// earlier templates of its button.
    stops: bool,

    fn init(alloc: std.mem.Allocator, source: []const u8) !Action {
        return .{ .template = try .init(alloc, source), .stops = std.mem.find(u8, source, stop_method) != null };
    }
};

pub const Button = struct {
    name: []const u8,
    pin: gpio.Pin,
    minimum_event_time: f64 = 0,
    debounce_period: f64 = 0.05,
    on_press: ?Action = null,
    on_release: ?Action = null,
    user_data: Value = .{ .object = .empty },
    candidate: bool = false,
    stable: bool = false,
    debounce_at: ?f64 = null,
    last_event_time: f64 = 0,
    /// Unfinished events, oldest first.
    events: [max_events + 1]Pending = undefined,
    event_count: usize = 0,
    next_id: u64 = 0,
    /// Signaled when an event leaves `events`.
    finished: std.Io.Condition = .init,
    input: ?gpio.Input = null,
    reader: ?std.Io.Future(void) = null,
    /// Set under Core when a debounce period starts or an event finishes.
    wake: std.Io.Event = .unset,
    worker: ?std.Io.Future(void) = null,
    renders: std.Io.Group = .init,
    owner: *ButtonCtx,

    /// Keep a copy of `value` in `user_data`, unless that would exceed its limit.
    fn store(self: *Button, alloc: std.mem.Allocator, key: Value, value: Value) templates.RenderError!void {
        const data = &self.user_data.object;
        if (json.exceedsDepth(value, json.max_value_depth)) return error.EvalError;
        var size = textSize(self.user_data) + textSize(key) + textSize(value);
        if (data.get(key.string)) |old| size -= textSize(old);
        if (size > max_user_data_bytes) return error.OutOfMemory;
        try data.ensureUnusedCapacity(alloc, 1);
        const name = try json.deepCopy(alloc, key);
        errdefer json.free(alloc, name);
        const copy = try json.deepCopy(alloc, value);
        const slot = data.getOrPutAssumeCapacity(name.string);
        if (slot.found_existing) {
            json.free(alloc, name);
            json.free(alloc, slot.value_ptr.*);
        }
        slot.value_ptr.* = copy;
    }

    fn deinit(self: *Button, alloc: std.mem.Allocator) void {
        if (self.on_press) |*action| action.template.deinit();
        if (self.on_release) |*action| action.template.deinit();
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
        const action = if (self.stable) self.on_press else self.on_release;
        const limit: usize = if ((action orelse return).stops) max_events + 1 else max_events;
        if (self.event_count >= limit) {
            std.log.warn("button '{s}' event dropped, its templates are still running", .{self.name});
            return;
        }
        self.events[self.event_count] = .{ .id = self.next_id, .event = .{ .pressed = self.stable, .elapsed_time = elapsed, .received_time = at } };
        self.event_count += 1;
        self.next_id += 1;
    }

    fn actionFor(self: *const Button, event: Event) *const Action {
        return if (event.pressed) &self.on_press.? else &self.on_release.?;
    }

    /// Core held: claim the oldest event that may start now.
    fn takeEvent(self: *Button) ?Pending {
        for (self.events[0..self.event_count], 0..) |*pending, i| {
            if (pending.started or (i != 0 and !self.actionFor(pending.event).stops)) continue;
            pending.started = true;
            return pending.*;
        }
        return null;
    }

    /// Core held, released while waiting: return once every earlier event of
    /// this button has finished. An event in the slot kept for stops may not wait.
    fn awaitTurn(self: *Button, id: u64) !void {
        if (self.event_count > max_events and self.events[max_events].id == id) return error.TooManyEvents;
        while (self.events[0].id != id) {
            const io = self.owner.io orelse return error.Canceled;
            const core = self.owner.core orelse return error.Canceled;
            try self.finished.wait(io, &core.mutex);
            if (self.owner.stopped.isSet()) return error.Canceled;
        }
    }

    /// Core held.
    fn finish(self: *Button, id: u64) void {
        const index = for (self.events[0..self.event_count], 0..) |pending, i| {
            if (pending.id == id) break i;
        } else unreachable;
        self.event_count -= 1;
        @memmove(self.events[index..self.event_count], self.events[index + 1 ..][0 .. self.event_count - index]);
        const io = self.owner.io orelse return;
        self.finished.broadcast(io);
        self.wake.set(io);
    }
};

pub const ButtonCtx = struct {
    gpa: std.mem.Allocator,
    bus: ?*notify.NotifyBus,
    io: ?std.Io = null,
    core: ?*Core = null,
    gpio_root: []const u8 = "/dev",
    /// Shows a rejected section to clients.
    server_info: ?*ServerInfo = null,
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
                ServerInfo.skipSection(self.server_info, cfg, section, err);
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
        if (press == null and release == null) return cfg.reject("on_press", error.MissingButtonTemplate);
        const minimum = cfg.getFloat(section, "minimum_event_time") catch |err| if (err == error.NoOption) @as(f64, 0) else return err;
        const debounce = cfg.getFloat(section, "debounce_period") catch |err| if (err == error.NoOption) @as(f64, 0.05) else return err;
        if (minimum < 0) return cfg.reject("minimum_event_time", error.InvalidValue);
        if (debounce < 0.01) return cfg.reject("debounce_period", error.InvalidValue);
        const pin = gpio.parsePin(cfg.get(section, "pin") orelse return cfg.reject("pin", error.NoOption)) catch |err| return cfg.reject("pin", err);
        const button = try self.gpa.create(Button);
        errdefer self.gpa.destroy(button);
        button.* = .{ .name = try self.gpa.dupe(u8, name), .pin = pin, .minimum_event_time = minimum, .debounce_period = debounce, .owner = self };
        errdefer button.deinit(self.gpa);
        if (press) |source| button.on_press = Action.init(self.gpa, source) catch |err| return cfg.reject("on_press", err);
        if (release) |source| button.on_release = Action.init(self.gpa, source) catch |err| return cfg.reject("on_release", err);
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

    /// Joins every worker; see `stopButton`.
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
        // The worker is gone, so no template can start any more.
        button.renders.cancel(io);
        if (button.input) |input| input.close(io);
        button.input = null;
    }

    pub fn initialize(_: *ButtonCtx, button: *Button, pressed: bool, now: f64) void {
        button.stable = pressed;
        button.candidate = pressed;
        button.last_event_time = now;
        button.debounce_at = null;
    }

    /// Edge readers call under Core; `runTemplates` starts the templates.
    pub fn edge(self: *ButtonCtx, name: []const u8, pressed: bool, now: f64) !void {
        const button = self.buttons.get(name) orelse return error.NotFound;
        // The worker may still be rendering when the last period ends.
        button.settle(now);
        button.candidate = pressed;
        if (button.debounce_at == null) button.debounce_at = now + button.debounce_period;
        if (self.io) |io| button.wake.set(io);
    }

    pub fn tick(self: *ButtonCtx, now: f64, alloc: std.mem.Allocator) !void {
        const names = try sortedKeys(self.gpa, self.buttons);
        defer self.gpa.free(names);
        for (names) |name| {
            const button = self.buttons.get(name).?;
            button.settle(now);
            while (button.takeEvent()) |pending| try self.render(button, pending, now, alloc);
        }
    }

    /// Core held; a template method may release it. A null `now` reads the clock;
    /// a seeded tick replay passes its own time.
    fn render(self: *ButtonCtx, button: *Button, pending: Pending, now: ?f64, alloc: std.mem.Allocator) !void {
        defer button.finish(pending.id);
        var event = pending.event;
        event.render_time = now orelse clock.monotonicSeconds(self.io.?);
        var vars: std.json.ObjectMap = .empty;
        try vars.put(alloc, "event", try eventValue(alloc, event));
        var user_data = (try json.deepCopy(alloc, button.user_data)).object;
        // The template engine knows the map by its entries.
        try user_data.ensureUnusedCapacity(alloc, 1);
        try vars.put(alloc, "user_data", .{ .object = user_data });
        var rendering = Render{ .ctx = self, .button = button, .id = pending.id, .event = event };
        _ = button.actionFor(event).template.renderText(alloc, vars, .{ .ctx = &rendering, .call = Render.call, .dict = "user_data" }) catch |err|
            std.log.warn("button '{s}' template failed: {}", .{ button.name, err });
    }
};

const Render = struct {
    ctx: *ButtonCtx,
    button: *Button,
    id: u64,
    event: Event,
    notified: bool = false,

    fn call(raw: *anyopaque, name: []const u8, args: []const Value, kwargs: std.json.ObjectMap, alloc: std.mem.Allocator) templates.RenderError!Value {
        const self: *Render = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, name, "call_method")) {
            if (args.len == 0 or args.len > 2 or args[0] != .string) return error.EvalError;
            const params: Value = if (args.len == 2) args[1] else .{ .object = kwargs };
            if (params != .object) return error.EvalError;
            const method = self.ctx.call_method orelse return error.EvalError;
            // Only the stop itself may overtake; other methods keep their order.
            if (!std.mem.eql(u8, args[0].string, stop_method)) self.button.awaitTurn(self.id) catch |err| {
                if (err != error.Canceled) std.log.warn("button '{s}' call_method '{s}' dropped: {}", .{ self.button.name, args[0].string, err });
                return error.EvalError;
            };
            return method(self.ctx.method_ctx orelse return error.EvalError, args[0].string, params, alloc) catch |err| {
                std.log.warn("button '{s}' call_method '{s}' failed: {}", .{ self.button.name, args[0].string, err });
                return error.EvalError;
            };
        }
        if (std.mem.eql(u8, name, "user_data.__setitem__")) {
            if (args.len != 2 or args[0] != .string or std.mem.eql(u8, args[0].string, "__native")) return error.EvalError;
            try self.button.store(self.ctx.gpa, args[0], args[1]);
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
            try status.put(alloc, "event", try eventValue(alloc, self.event));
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

/// Bytes of `value` as JSON.
fn textSize(value: Value) usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    std.json.Stringify.value(value, .{}, &counter.writer) catch unreachable;
    return @intCast(counter.fullCount());
}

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

/// Each button debounces and starts its templates on its own worker. A template
/// waiting on a long gcode script holds back later templates of its button, as
/// button.py's lock does, except one that sends an emergency stop.
fn runTemplates(button: *Button) void {
    const ctx = button.owner;
    const io = ctx.io orelse return;
    // A canceled template method may consume the cancellation, hence the flag.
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
        while (button.takeEvent()) |pending| button.renders.concurrent(io, renderEvent, .{ button, pending }) catch {
            // Without a free task this worker renders the template and may block.
            if (ctx.core) |core| core.unlock(io);
            defer if (ctx.core) |core| core.lock(io);
            renderEvent(button, pending);
        };
    }
}

fn renderEvent(button: *Button, pending: Pending) void {
    const ctx = button.owner;
    const io = ctx.io.?;
    var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
    defer arena.deinit();
    if (ctx.core) |core| core.lock(io);
    defer if (ctx.core) |core| core.unlock(io);
    if (ctx.stopped.isSet()) return button.finish(pending.id);
    ctx.render(button, pending, null, arena.allocator()) catch |err|
        std.log.warn("button '{s}' event failed: {}", .{ button.name, err });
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
    try ctx.edge("test", false, 1.5);
    try ctx.tick(1.56, a);
    try std.testing.expectEqual(false, button.user_data.object.get("released").?.bool);
    try ctx.edge("test", true, 1.7);
    try ctx.tick(1.76, a);
    try std.testing.expectEqual(@as(i64, 2), button.user_data.object.get("count").?.integer);
}

test "user data cannot hold itself" {
    // Printing, comparing or encoding such a value would never end.
    for ([_][]const u8{
        "{% do user_data.__setitem__('a', user_data) %}{ user_data }",
        "{% do user_data.__setitem__('a', user_data) %}{ user_data == user_data }",
        "{% do user_data.__setitem__('a', user_data) %}{ user_data|tojson }",
        "{% do user_data.__setitem__('a', [user_data]) %}{ user_data == user_data }",
        "{% set held = {'b': {'c': user_data}} %}{% do user_data.__setitem__('a', held) %}{ held == held }",
    }) |template| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var cfg = Config.init(a);
        try cfg.parseString(try a.print("[button test]\npin: gpiochip0/gpio23\non_press: {{% do user_data.__setitem__('a', 1) %}}{s}{{% do user_data.__setitem__('a', 2) %}}\n", .{template}));
        var ctx = ButtonCtx.init(std.testing.allocator, null);
        defer ctx.deinit();
        try ctx.configure(&cfg);
        const button = ctx.buttons.get("test").?;
        ctx.initialize(button, false, 1);
        try ctx.edge("test", true, 1);
        // The stack of a server task.
        const press = struct {
            fn run(owner: *ButtonCtx, alloc: std.mem.Allocator, result: *anyerror!void) void {
                result.* = owner.tick(2, alloc);
            }
        }.run;
        var result: anyerror!void = {};
        (try std.Thread.spawn(.{ .stack_size = @import("../transport/listener.zig").Listener.handler_stack_size }, press, .{ &ctx, a, &result })).join();
        try result;
        try std.testing.expectEqual(1, button.user_data.object.get("a").?.integer);
    }
}

test "user data is a plain dictionary to a template" {
    const alloc = std.testing.allocator;
    var ctx = ButtonCtx.init(alloc, null);
    defer ctx.deinit();
    var cfg = Config.init(alloc);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\non_press:\n {% set before = 'full' if user_data else 'empty' %}\n {% do user_data.__setitem__('a', 1) %}\n {% do user_data.__setitem__('seen', [before, user_data|string, user_data|length, user_data.get('b', 2), user_data.keys()|join]) %}\n");
    try ctx.configure(&cfg);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try ctx.edge("test", true, 0);
    try ctx.tick(1, arena.allocator());
    const data = ctx.buttons.get("test").?.user_data;
    const text = try std.json.Stringify.valueAlloc(arena.allocator(), data, .{});
    try std.testing.expectEqualStrings("{\"a\":1,\"seen\":[\"empty\",\"{'a': 1}\",1,2,\"a\"]}", text);
}

test "user data fills its limit, and a value above it changes nothing" {
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\non_press: {% do user_data.__setitem__('k' ~ user_data|length, 'x' * 20000) %}\non_release: {% do user_data.__setitem__('k0', 'y' * 20000) %}\n");
    try ctx.configure(&cfg);
    const button = ctx.buttons.get("test").?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..5) |i| {
        const now: f64 = @floatFromInt(i);
        try ctx.edge("test", i != 4, now);
        button.stable = i == 4;
        try ctx.tick(now + 0.5, arena.allocator());
    }
    const data = button.user_data.object;
    try std.testing.expectEqual(@as(usize, 3), data.count());
    for ([_]u8{ 'y', 'x', 'x' }, data.values()) |byte, value| {
        try std.testing.expectEqual(@as(usize, 20000), value.string.len);
        try std.testing.expectEqual(byte, value.string[0]);
    }
}

test "storing user data releases a value it cannot keep" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var button: Button = undefined;
            button.user_data = .{ .object = .empty };
            defer json.free(alloc, button.user_data);
            for ([_][]const u8{ "a", "b", "a" }, 0..) |key, i| try button.store(alloc, .{ .string = key }, .{ .string = if (i == 2) "last" else "first" });
            try std.testing.expectEqualStrings("last", button.user_data.object.get("a").?.string);
        }
    }.run, .{});
    // Storing the data in itself again and again would nest it without end.
    var button: Button = undefined;
    button.user_data = .{ .object = .empty };
    defer json.free(std.testing.allocator, button.user_data);
    for (0..json.max_value_depth) |_| try button.store(std.testing.allocator, .{ .string = "a" }, button.user_data);
    try std.testing.expectError(error.EvalError, button.store(std.testing.allocator, .{ .string = "a" }, button.user_data));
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
    {
        calls.core.lock(io);
        defer calls.core.unlock(io);
        try std.testing.expectEqual(@as(usize, 2), button.event_count);
        try std.testing.expectApproxEqAbs(now + 0.01, button.events[1].event.received_time, 1e-6);
    }
    ctx.stop();
    try std.testing.expectEqual(@as(usize, 1), calls.repeats);
}

test "an emergency stop overtakes a gcode script of the same button on the Klippy socket" {
    const Klippy = @import("klippy_connection.zig");
    const printer = @import("printer.zig");
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    var server = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer server.deinit(io);
    const stream = try server.socket.address.connect(io, .{ .mode = .stream });
    const peer = try server.accept(io);
    defer peer.close(io);
    var core: Core = .init();
    var connections = @import("../server/connections.zig").Connections.init(alloc, &core);
    defer connections.deinit(io);
    var bus = notify.NotifyBus.init(&core, &connections);
    var klippy = try Klippy.KlippyCtx.init(alloc, &bus);
    defer klippy.deinit();
    klippy.setIo(io);
    klippy.stream = stream;
    klippy.state = .ready;
    klippy.connected.store(true, .release);
    var owner: printer.PrinterCtx = .{ .klippy = &klippy };
    const Handlers = struct {
        fn call(raw: *anyopaque, method: []const u8, params: Value, a: std.mem.Allocator) !Value {
            if (std.mem.eql(u8, method, stop_method)) return printer.handleEmergencyStop(raw, params, a);
            return printer.handleRestart(raw, params, a);
        }
    };
    var cfg = Config.init(alloc);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\ndebounce_period: 0.01\non_press: {% do call_method('printer.restart') %}\non_release: {% do call_method('printer.emergency_stop') %}\n");
    var ctx = ButtonCtx.init(alloc, &bus);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    ctx.io = io;
    ctx.core = &core;
    ctx.method_ctx = &owner;
    ctx.call_method = Handlers.call;
    const button = ctx.buttons.get("test").?;
    button.worker = try io.concurrent(runTemplates, .{button});
    var deadline: @import("../util/socket_deadline.zig").SocketDeadline = .{ .base_io = io, .timeout = timeout };
    var buffer: [1024]u8 = undefined;
    var reader = peer.reader(deadline.io(), &buffer);
    for ([_][]const u8{ "gcode/script", "emergency_stop" }, 0..) |method, index| {
        try core.run(io, ButtonCtx.edge, .{ &ctx, "test", index == 0, clock.monotonicSeconds(io) });
        // No request is answered.
        const wire = try reader.interface.takeDelimiterInclusive(0x03);
        const request = try std.json.parseFromSlice(Value, alloc, wire[0 .. wire.len - 1], .{});
        defer request.deinit();
        try std.testing.expectEqualStrings(method, request.value.object.get("method").?.string);
    }
}

test "a full button queue takes a stop and keeps the order of other methods" {
    const io = std.testing.io;
    const Calls = struct {
        core: Core = .init(),
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        stopped: std.Io.Event = .unset,
        finished: std.Io.Event = .unset,
        times: [max_events + 1]f64 = undefined,
        count: usize = 0,
        fn call(raw: *anyopaque, method: []const u8, params: Value, _: std.mem.Allocator) !Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const aio = std.testing.io;
            if (std.mem.eql(u8, method, stop_method)) {
                self.stopped.set(aio);
                return .null;
            }
            self.times[self.count] = params.object.get("at").?.float;
            self.count += 1;
            self.core.unlock(aio);
            defer self.core.lock(aio);
            self.started.set(aio);
            try self.release.wait(aio);
            if (self.count == max_events) self.finished.set(aio);
            return .null;
        }
        fn waitForEvents(self: *@This(), button: *Button, count: usize) !void {
            for (0..2000) |_| {
                self.core.lock(std.testing.io);
                const reached = button.event_count == count;
                self.core.unlock(std.testing.io);
                if (reached) return;
                try std.testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.TestTimeout;
        }
    };
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    // A long hold stops the printer, a short one runs a script.
    try cfg.parseString("[button test]\npin: gpio2\ndebounce_period: 0.01\non_press: {% do call_method('script', at=event.received_time) %}\non_release: {% if event.elapsed_time > 3 %}{% do call_method('printer.emergency_stop') %}{% else %}{% do call_method('script', at=event.received_time) %}{% endif %}\n");
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    var calls: Calls = .{};
    ctx.io = io;
    ctx.core = &calls.core;
    ctx.method_ctx = &calls;
    ctx.call_method = Calls.call;
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    const button = ctx.buttons.get("test").?;
    button.worker = try io.concurrent(runTemplates, .{button});
    // Past times, so that each debounce period has already ended.
    var now = clock.monotonicSeconds(io) - 100;
    ctx.initialize(button, false, now);
    var pressed = false;
    for (1..max_events + 1) |count| {
        now += 1;
        pressed = !pressed;
        try calls.core.run(io, ButtonCtx.edge, .{ &ctx, "test", pressed, now });
        try calls.waitForEvents(button, count);
    }
    try calls.started.waitTimeout(io, timeout);
    // With every place taken, a short hold is refused and a long one stops.
    for ([_]f64{ 1, 1, 5 }) |hold| {
        now += hold;
        pressed = !pressed;
        try calls.core.run(io, ButtonCtx.edge, .{ &ctx, "test", pressed, now });
        try io.sleep(.fromMilliseconds(20), .awake);
        try calls.waitForEvents(button, max_events);
    }
    try calls.stopped.waitTimeout(io, timeout);
    try std.testing.expectEqual(@as(usize, 1), calls.count);
    calls.release.set(io);
    try calls.finished.waitTimeout(io, timeout);
    ctx.stop();
    try std.testing.expectEqual(max_events, calls.count);
    try std.testing.expect(std.sort.isSorted(f64, calls.times[0..max_events], {}, std.sort.asc(f64)));
}

test "a button renders on its worker when no other task is free" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    const Calls = struct {
        io: std.Io,
        called: std.Io.Event = .unset,
        fn call(raw: *anyopaque, _: []const u8, _: Value, _: std.mem.Allocator) !Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called.set(self.io);
            return .null;
        }
    };
    var cfg = Config.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpio2\ndebounce_period: 0.01\non_press: {% do call_method('go') %}\n");
    var core: Core = .init();
    var ctx = ButtonCtx.init(std.testing.allocator, null);
    defer ctx.deinit();
    try ctx.configure(&cfg);
    var calls: Calls = .{ .io = io };
    ctx.io = io;
    ctx.core = &core;
    ctx.method_ctx = &calls;
    ctx.call_method = Calls.call;
    const button = ctx.buttons.get("test").?;
    button.worker = try io.concurrent(runTemplates, .{button});
    try core.run(io, ButtonCtx.edge, .{ &ctx, "test", true, clock.monotonicSeconds(io) });
    try calls.called.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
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
                try std.testing.expect(ctx.buttons.get("test").?.event_count <= max_events);
                try ctx.tick(now + 0.1, arena.allocator());
            }
        }
    }.run, .{});
}
