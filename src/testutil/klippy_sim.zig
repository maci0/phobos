//! Minimal Klippy simulator for integration-testing the phobos Klippy bridge.
//!
//! Runs as an owned task with a `std.Io.Threaded` backend, creates a
//! Unix-domain socket, accepts a single connection, and speaks the
//! \x03-delimited JSON-RPC 2.0 protocol that the real Klippy uses. The
//! simulator answers the bridge handshake (`info` polls, `objects/subscribe`,
//! `objects/list` without `pause_resume`, `objects/query`,
//! `list_endpoints`, `gcode/subscribe_output`), then answers gcode, print and
//! query requests and its own endpoint `sim/echo` with fixed results. It pushes
//! status only for the object `sim_changing`, before and after it answers the
//! subscription.
//!
//! Usage:
//!   var sim = try KlippySim.init(alloc, ".zig-cache/tmp/<sub_path>/klippy.sock");
//!   defer sim.deinit();
//!   try sim.start();
//!   try sim.waitReady();

const std = @import("std");
const tmp_path = @import("tmp_path.zig");
const net = std.Io.net;
const Io = std.Io;

const framing = @import("../components/klippy_frame.zig");

pub const KlippySim = struct {
    const Self = @This();

    const ready_polls = 200;
    const ready_poll_ns = 10 * std.time.ns_per_ms;

    alloc: std.mem.Allocator,
    socket_path: []const u8,

    /// Owned IO backend (created by start, referenced by the simulator thread).
    threaded: ?*std.Io.Threaded = null,
    io: ?Io = null,

    /// Listener socket (created by start, closed after the task is joined).
    listener: ?net.Server = null,
    read_buffer: [4096]u8 = undefined,
    reader: ?net.Stream.Reader = null,

    task: ?Io.Future(void) = null,

    /// Atomic flags for synchronization with the test thread.
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// How many `info` polls return "startup" before switching to
    /// "ready" (default 2).
    startup_polls: u32 = 2,

    /// Withhold the replies to scripts or emergency stops until `release`.
    hold_scripts: std.atomic.Value(bool) = .init(false),
    hold_stops: std.atomic.Value(bool) = .init(false),
    /// Guards the fields below and writes after the handshake.
    mutex: Io.Mutex = .init,
    received_changed: Io.Condition = .init,
    /// Scripts and emergency stops in arrival order, as "gcode/script G28".
    received: std.ArrayList([]const u8) = .empty,
    held_ids: std.ArrayList([]const u8) = .empty,
    /// Set by the first `info` poll.
    polled: Io.Event = .unset,
    stream: ?net.Stream = null,

    pub fn init(alloc: std.mem.Allocator, socket_path: []const u8) !*Self {
        const self = try alloc.create(Self);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .socket_path = try alloc.dupe(u8, socket_path),
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.stop();
        for ([_]*std.ArrayList([]const u8){ &self.received, &self.held_ids }) |list| {
            for (list.items) |item| self.alloc.free(item);
            list.deinit(self.alloc);
        }
        self.alloc.free(self.socket_path);
        self.alloc.destroy(self);
    }

    /// Start the simulator as a concurrent task. Returns immediately.
    /// On error the simulator is left stopped, with no I/O backend.
    pub fn start(self: *Self) !void {
        const threaded = try self.alloc.create(std.Io.Threaded);
        errdefer self.alloc.destroy(threaded);
        threaded.* = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
        errdefer threaded.deinit();
        const io = threaded.io();

        // Remove a stale socket file from an earlier run.
        std.Io.Dir.cwd().deleteFile(io, self.socket_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        const addr = try net.UnixAddress.init(self.socket_path);
        var listener = try addr.listen(io, .{});
        errdefer {
            listener.deinit(io);
            std.Io.Dir.cwd().deleteFile(io, self.socket_path) catch {};
        }

        // runTask reads these, so publish them before spawning it.
        self.threaded = threaded;
        self.io = io;
        self.listener = listener;
        self.stop_flag.store(false, .release);
        self.ready.store(false, .release);
        self.running.store(true, .release);
        errdefer {
            self.running.store(false, .release);
            self.threaded = null;
            self.io = null;
            self.listener = null;
        }
        self.task = try io.concurrent(runTask, .{self});
    }

    /// Wait up to `ready_polls` x `ready_poll_ns` for the handshake. Fails
    /// when the simulator stops or the bridge never completes it.
    pub fn waitReady(self: *Self) !void {
        var polls: u32 = 0;
        while (!self.ready.load(.acquire)) : (polls += 1) {
            if (polls == ready_polls or !self.running.load(.acquire)) return error.KlippySimNotReady;
            std.Io.sleep(self.io.?, .{ .nanoseconds = ready_poll_ns }, .awake) catch {};
        }
    }

    /// Wait up to 5 s until `count` scripts and emergency stops have arrived.
    pub fn waitReceived(self: *Self, count: usize) !void {
        const io = self.io.?;
        const deadline: Io.Timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.received.items.len < count) try self.received_changed.waitTimeout(io, &self.mutex, deadline);
    }

    /// Wait up to 5 s for the bridge's first `info` poll.
    pub fn waitPolled(self: *Self) !void {
        try self.polled.waitTimeout(self.io.?, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    }

    /// The `index`th script or emergency stop; valid until `deinit`.
    pub fn receivedAt(self: *Self, index: usize) []const u8 {
        self.mutex.lockUncancelable(self.io.?);
        defer self.mutex.unlock(self.io.?);
        return self.received.items[index];
    }

    /// Answer the withheld requests and withhold no more.
    pub fn release(self: *Self) !void {
        const io = self.io.?;
        self.hold_scripts.store(false, .release);
        self.hold_stops.store(false, .release);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.held_ids.items) |id| {
            defer self.alloc.free(id);
            try reply(io, self.stream.?, .{ .method = "", .id = id }, "\"result\":\"ok\"");
        }
        self.held_ids.clearRetainingCapacity();
    }

    /// Record a script or emergency stop. True when its reply is withheld.
    fn record(self: *Self, io: Io, request: Request) !bool {
        const is_stop = std.mem.eql(u8, request.method, "emergency_stop");
        if (!is_stop and !std.mem.eql(u8, request.method, "gcode/script")) return false;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.received.ensureUnusedCapacity(self.alloc, 1);
        self.received.appendAssumeCapacity(if (is_stop) try self.alloc.dupe(u8, request.method) else try self.alloc.print("{s} {s}", .{ request.method, request.params.script orelse "" }));
        self.received_changed.broadcast(io);
        if (!(if (is_stop) &self.hold_stops else &self.hold_scripts).load(.acquire)) return false;
        try self.held_ids.ensureUnusedCapacity(self.alloc, 1);
        self.held_ids.appendAssumeCapacity(try self.alloc.dupe(u8, request.id));
        return true;
    }

    /// Cancel and join pending accept, read or write operations. Idempotent.
    pub fn stop(self: *Self) void {
        self.running.store(false, .release);
        self.stop_flag.store(true, .release);
        if (self.task) |*task| {
            task.cancel(self.io.?);
            self.task = null;
        }
        if (self.listener) |l| l.socket.close(self.io.?);
        self.listener = null;
        // Clean up the socket file.
        if (self.io) |sio| {
            std.Io.Dir.cwd().deleteFile(sio, self.socket_path) catch {};
        }
        if (self.threaded) |thr| {
            thr.deinit();
            self.alloc.destroy(thr);
            self.threaded = null;
            self.io = null;
        }
    }

    // --- Internal: concurrent task ---

    fn runTask(self: *Self) void {
        defer self.running.store(false, .release);
        var task_gpa = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
        defer if (task_gpa.deinit() != 0) std.log.err("KlippySim: the task leaked memory", .{});
        const alloc = task_gpa.allocator();

        const io = self.io.?;

        // Check stop flag before blocking on accept.
        if (self.stop_flag.load(.acquire)) return;

        // Use Io-based accept so the non-blocking listener socket works
        // correctly with the Threaded backend.
        const stream = self.listener.?.accept(io) catch return;
        defer stream.close(io);
        self.reader = stream.reader(io, &self.read_buffer);

        // ----- Handshake -----
        if (!self.doHandshake(io, stream, alloc)) return;

        self.stream = stream;
        self.ready.store(true, .release);

        // ----- Ready: read/respond loop -----
        self.readLoop(io, stream, alloc);
    }

    // --- Handshake ---

    /// Real Klippy handshake: `info` (identify + state polls), then
    /// `objects/subscribe` and `gcode/subscribe_output` (each with a
    /// response_template). No `server.connection.identify` exists.
    fn doHandshake(self: *Self, io: Io, stream: net.Stream, alloc: std.mem.Allocator) bool {
        var poll_count: u32 = 0;
        var ready_sent = false;
        var sub_done = false;
        var gcode_done = false;
        while (!(ready_sent and sub_done and gcode_done)) {
            const parsed = self.readRequest(alloc) catch return false;
            defer parsed.deinit();
            const request = parsed.value;
            if (self.record(io, request) catch return false) continue;
            const result = if (std.mem.eql(u8, request.method, "info")) info: {
                self.polled.set(io);
                ready_sent = poll_count >= self.startup_polls;
                poll_count += 1;
                break :info if (ready_sent) comptime infoResult("ready") else comptime infoResult("startup");
            } else if (std.mem.eql(u8, request.method, "objects/subscribe")) subscribe: {
                sub_done = true;
                break :subscribe "\"result\":{\"eventtime\":0.0,\"status\":{}}";
            } else if (std.mem.eql(u8, request.method, "objects/query"))
                // Heaters for the temperature store. No sensors here: the
                // client skips the second subscribe and stays ready.
                "\"result\":{\"eventtime\":1.0,\"status\":{\"heaters\":{\"available_sensors\":[],\"available_monitors\":[]}}}"
            else if (std.mem.eql(u8, request.method, "objects/list"))
                "\"result\":{\"objects\":[\"webhooks\",\"display_status\",\"virtual_sdcard\"]}"
            else if (std.mem.eql(u8, request.method, "list_endpoints"))
                "\"result\":{\"endpoints\":[\"emergency_stop\",\"gcode/script\",\"register_remote_method\",\"sim/echo\"]}"
            else if (std.mem.eql(u8, request.method, "gcode/subscribe_output")) gcode: {
                gcode_done = true;
                break :gcode "\"result\":{}";
            } else if (std.mem.eql(u8, request.method, "emergency_stop"))
                "\"result\":{}"
            else
                return false;
            reply(io, stream, request, result) catch return false;
        }
        return true;
    }

    fn infoResult(comptime state: []const u8) []const u8 {
        return "\"result\":{\"state\":\"" ++ state ++ "\",\"state_message\":\"Printer is ready\",\"software_version\":\"v0.12.0-sim\",\"hostname\":\"sim\"}";
    }

    // --- Read/respond loop (post-handshake) ---

    fn readLoop(self: *Self, io: Io, stream: net.Stream, alloc: std.mem.Allocator) void {
        while (self.readRequest(alloc)) |parsed| {
            defer parsed.deinit();
            const request = parsed.value;
            if (self.record(io, request) catch return) continue;
            const script = if (std.mem.eql(u8, request.method, "gcode/script")) request.params.script orelse "" else null;
            // Klipper answers an error object; Moonraker forwards its message.
            // The print macro embeds the filename, so match it anywhere.
            const busy = script != null and std.mem.find(u8, script.?, "SD_BUSY") != null;
            const subscribed = if (std.mem.eql(u8, request.method, "objects/subscribe")) request.params.objects.?.object else null;
            // A status that changes around the subscribe answer.
            const changing = subscribed != null and subscribed.?.contains("sim_changing");
            const result = if (busy)
                "\"error\":{\"code\":400,\"message\":\"SD busy\"}"
            else if (script != null or std.mem.eql(u8, request.method, "emergency_stop") or std.mem.startsWith(u8, request.method, "pause_resume/"))
                "\"result\":\"ok\""
            else if (subscribed) |objects|
                if (objects.contains("sim_reject"))
                    "\"error\":{\"error\":\"WebRequestError\",\"message\":\"Invalid argument\"}"
                else if (changing)
                    "\"result\":{\"eventtime\":2,\"status\":{\"sim_changing\":{\"value\":2}}}"
                else
                    "\"result\":{\"eventtime\":1,\"status\":{}}"
            else if (std.mem.eql(u8, request.method, "sim/echo"))
                "\"result\":{\"echo\":true}"
            else if (std.mem.eql(u8, request.method, "objects/query") and request.params.objects == null)
                "\"error\":{\"error\":\"WebRequestError\",\"message\":\"Missing Argument [objects]\"}"
            else if (std.mem.eql(u8, request.method, "objects/query") and request.params.objects.? == .object and request.params.objects.?.object.contains("mcu"))
                "\"result\":{\"eventtime\":2,\"status\":{\"mcu\":{\"mcu_version\":\"sim\",\"freq\":1}}}"
            else if (std.mem.eql(u8, request.method, "objects/query") or std.mem.eql(u8, request.method, "register_remote_method"))
                "\"result\":null"
            else
                continue;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (changing) writeFrame(io, stream, comptime changingStatus("1")) catch return;
            reply(io, stream, request, result) catch return;
            if (changing) for ([_][]const u8{ comptime changingStatus("3"), comptime changingStatus("4") }) |update| writeFrame(io, stream, update) catch return;
            if (busy or script == null) continue;
            writeFrame(io, stream, "{\"method\":\"process_gcode_response\",\"params\":{\"response\":\"ok\"}}") catch return;
            // Real Klippy restarts its connection after RESTART / FIRMWARE_RESTART.
            if (std.mem.eql(u8, script.?, "RESTART") or std.mem.eql(u8, script.?, "FIRMWARE_RESTART")) {
                // Let the buffered result drain before the restart closes the socket.
                std.Io.sleep(io, .{ .nanoseconds = 50_000_000 }, .real) catch {};
                return;
            }
        } else |_| {}
    }

    fn changingStatus(comptime value: []const u8) []const u8 {
        return "{\"method\":\"process_status_update\",\"params\":{\"eventtime\":" ++ value ++ ",\"status\":{\"sim_changing\":{\"value\":" ++ value ++ "}}}}";
    }

    // --- Wire helpers ---

    const Request = struct {
        method: []const u8,
        id: []const u8 = "0",
        params: struct { script: ?[]const u8 = null, objects: ?std.json.Value = null } = .{},
    };

    fn readRequest(self: *Self, alloc: std.mem.Allocator) !std.json.Parsed(Request) {
        if (self.stop_flag.load(.acquire)) return error.SimulatorStopped;
        const payload = try framing.read(alloc, &self.reader.?.interface);
        defer alloc.free(payload);
        return std.json.parseFromSlice(Request, alloc, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// `result` is the `"result":...` or `"error":...` member.
    fn reply(io: Io, stream: net.Stream, request: Request, result: []const u8) !void {
        var buf: [512]u8 = undefined;
        try writeFrame(io, stream, try std.mem.print(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",{s}}}", .{ request.id, result }));
    }

    fn writeFrame(io: Io, stream: net.Stream, payload: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try framing.write(&w.interface, payload);
        try w.interface.flush();
    }
};

// --- Tests ---

const testing = std.testing;

/// `name` inside `tmp`, relative to the cwd (short enough for `sun_path`).
fn tmpSocketPath(buf: []u8, tmp: *const testing.TmpDir, name: []const u8) ![]u8 {
    return tmp_path.path(buf, tmp, name);
}

test "KlippySim: init/deinit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try tmpSocketPath(&buf, &tmp, "sim.sock");
    const sim = try KlippySim.init(testing.allocator, path);
    defer sim.deinit();
    try testing.expectEqualStrings(path, sim.socket_path);
    try testing.expect(sim.socket_path.ptr != path.ptr);
    try testing.expect(!sim.running.load(.acquire));
    try testing.expect(sim.io == null);
}

test "KlippySim: start/stop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const sim = try KlippySim.init(testing.allocator, try tmpSocketPath(&buf, &tmp, "sim.sock"));
    defer sim.deinit();
    try sim.start();
    try testing.expect(sim.running.load(.acquire));
    try tmp.dir.access(sim.io.?, "sim.sock", .{});
    sim.stop();
    try testing.expect(!sim.running.load(.acquire));
    try testing.expect(sim.io == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "sim.sock", .{}));
}

test "KlippySim: failed start leaves the simulator stopped" {
    // Longer than sun_path, so listen fails after the I/O backend exists.
    const path: [200]u8 = @splat('s');
    const sim = try KlippySim.init(testing.allocator, &path);
    defer sim.deinit();
    try testing.expectError(error.NameTooLong, sim.start());
    try testing.expect(!sim.running.load(.acquire));
    try testing.expect(sim.io == null);
    try testing.expect(sim.threaded == null);
    try testing.expect(sim.listener == null);
}

test "KlippySim: stop wakes a thread blocked in accept" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const sim = try KlippySim.init(testing.allocator, try tmpSocketPath(&buf, &tmp, "sim.sock"));
    defer sim.deinit();
    try sim.start();
    // Give the sim thread time to block in accept before stopping it.
    try std.Io.sleep(sim.io.?, .{ .nanoseconds = 200 * std.time.ns_per_ms }, .awake);
    sim.stop();
    try testing.expect(!sim.running.load(.acquire));
}

test "KlippySim: stop interrupts an accepted silent peer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const sim = try KlippySim.init(testing.allocator, try tmpSocketPath(&buf, &tmp, "sim.sock"));
    defer sim.deinit();
    try sim.start();
    const io = testing.io;
    const stream = try (try net.UnixAddress.init(sim.socket_path)).connect(io);
    defer stream.close(io);
    var write_buf: [128]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll("{\"method\":\"info\",\"id\":\"1\"}\x03");
    try writer.interface.flush();
    var read_buf: [512]u8 = undefined;
    var data = [_][]u8{&read_buf};
    const response = try io.operateTimeout(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } }, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
    const read_result = try response.net_read;
    try testing.expect(read_result.data_len != 0);
    var release = try io.concurrent(struct {
        fn later(pio: Io, peer: net.Stream) !void {
            try pio.sleep(.fromMilliseconds(500), .awake);
            try peer.shutdown(pio, .both);
        }
    }.later, .{ io, stream });
    defer release.cancel(io) catch {};
    const start = Io.Clock.Timestamp.now(io, .awake);
    sim.stop();
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 250);
    try testing.expect(!sim.running.load(.acquire));
}

test "KlippySim: waitReady fails when no bridge connects" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const sim = try KlippySim.init(testing.allocator, try tmpSocketPath(&buf, &tmp, "sim.sock"));
    defer sim.deinit();
    try sim.start();
    try testing.expectError(error.KlippySimNotReady, sim.waitReady());
}

test "KlippySim: fuzz init/start/stop never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var path_buf: [64]u8 = undefined;
            smith.bytesWithHash(&path_buf, 0);
            var safe: [32]u8 = undefined;
            var len: usize = 0;
            for (path_buf[0..@min(path_buf.len, 30)]) |b| {
                const c: u8 = 'a' + (b % 26);
                safe[len] = c;
                len += 1;
            }
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var buf: [128]u8 = undefined;
            const sim = try KlippySim.init(testing.allocator, try tmpSocketPath(&buf, &tmp, safe[0..len]));
            defer sim.deinit();
            try sim.start();
            try testing.expect(sim.running.load(.acquire));
            const peer = if (smith.valueWithHash(bool, 1)) try (try net.UnixAddress.init(sim.socket_path)).connect(testing.io) else null;
            defer if (peer) |stream| stream.close(testing.io);
            if (peer) |stream| {
                var write_buf: [128]u8 = undefined;
                var writer = stream.writer(testing.io, &write_buf);
                try writer.interface.writeAll("{\"method\":\"info\"");
                try writer.interface.flush();
            }
            sim.stop();
            try testing.expect(!sim.running.load(.acquire));
        }
    }.run, .{});
}
