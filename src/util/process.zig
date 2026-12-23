//! Child-process deadlines include termination after the output pipes close.
//!
//! Children run in their own process group (`pgid: 0` at spawn). On
//! timeout or cancellation the whole group is ended, so grandchildren
//! spawned by the child (a shell script's `sleep`, a pipeline stage) are
//! not orphaned holding the output pipes open. `std.process.run`/`Child.kill` signals only the
//! direct pid, which leaves those grandchildren behind.

const builtin = @import("builtin");
const std = @import("std");

const group_capable = builtin.os.tag != .windows;

/// Time a group gets to clean up after SIGTERM. Git removes its lock files then;
/// after a SIGKILL they stay and refuse every later command. Below the time the
/// listener waits for connections at shutdown.
const term_grace: std.Io.Duration = .fromSeconds(1);

/// Caller owns stdout and stderr. Cancellation kills and reaps the child
/// (and its process group).
pub fn run(alloc: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) !std.process.RunResult {
    if (options.timeout == .none) return runGroup(alloc, io, options);
    const Result = union(enum) {
        child: anyerror!std.process.RunResult,
        deadline: std.Io.Cancelable!void,
    };
    var buffer: [2]Result = undefined;
    var tasks = std.Io.Select(Result).init(io, &buffer);
    defer while (tasks.cancel()) |result| {
        if (result == .child) {
            if (result.child) |output| {
                alloc.free(output.stdout);
                alloc.free(output.stderr);
            } else |_| {}
        }
    };
    try tasks.concurrent(.child, runGroup, .{ alloc, io, options });
    try tasks.concurrent(.deadline, std.Io.Timeout.sleep, .{ options.timeout, io });
    return switch (try tasks.await()) {
        .child => |output| output,
        .deadline => |result| {
            try result;
            return error.Timeout;
        },
    };
}

/// `std.process.run` equivalent that spawns in a new process group and,
/// on any exit path, kills the group (after a normal completion that
/// reaches only grandchildren that outlived the leader).
fn runGroup(alloc: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .exe = options.exe,
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (group_capable) 0 else null,
    });
    const pid = child.id.?;
    defer killGroup(io, &child, pid);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    while (multi_reader.fill(options.reserve_amount, options.timeout)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    try multi_reader.checkAnyError();

    const term = try child.wait(io);

    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer alloc.free(stdout_slice);

    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer alloc.free(stderr_slice);

    return .{
        .stdout = stdout_slice,
        .stderr = stderr_slice,
        .term = term,
    };
}

/// End the child's process group and reap the child: SIGTERM, up to `term_grace`
/// for the group to exit, then SIGKILL. A child that was already waited for gets
/// no grace; only processes it left behind remain. Uncancelable. Group signalling
/// is unavailable on Windows, where `child.kill` alone applies.
/// Exported for callers that spawn directly (e.g. machine's password
/// check) and must not orphan grandchildren the way a leader-only
/// `child.kill` would; such callers spawn with `pgid = 0` on Linux.
pub fn killGroup(io: std.Io, child: *std.process.Child, pid: std.posix.pid_t) void {
    if (!group_capable) return child.kill(io);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    // Reaping the leader closes its pipes. A process that writes a message while it
    // cleans up would then get SIGPIPE, so they stay open until the group has ended.
    const pipes = [_]?std.Io.File{ child.stdout, child.stderr };
    child.stdout = null;
    child.stderr = null;
    defer for (pipes) |pipe| if (pipe) |file| file.close(io);
    // The group exists until its leader is reaped.
    var reaper: ?std.Io.Future(void) = if (child.id != null) io.concurrent(reap, .{ io, child }) catch null else null;
    if (reaper != null) {
        std.posix.kill(-pid, .TERM) catch {};
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        while (start.untilNow(io).raw.nanoseconds < term_grace.nanoseconds) {
            std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch break;
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
    }
    std.posix.kill(-pid, .KILL) catch {};
    if (reaper) |*task| task.await(io) else child.kill(io);
}

fn reap(io: std.Io, child: *std.process.Child) void {
    _ = child.wait(io) catch {};
}

test "process deadline includes children that close both output pipes" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "close-output", .data = "#!/bin/sh\nexec 1>&- 2>&-\nexec sleep 5\n", .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(io, "close-output", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, io, .{
        .argv = &.{path},
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(100), .clock = .awake }) },
    }));
    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 3000);
}

test "process deadline retains output and termination status" {
    const output = try run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "printf", "completed" },
        .timeout = .{ .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(3), .clock = .awake }) },
    });
    defer std.testing.allocator.free(output.stdout);
    defer std.testing.allocator.free(output.stderr);
    try std.testing.expectEqualStrings("completed", output.stdout);
    try std.testing.expectEqualStrings("", output.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, output.term);
}

test "process timeout kills the whole process group, not just the child" {
    if (!group_capable) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const marker = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(marker);
    const script = try std.testing.allocator.print("sleep 30 & echo $! > {s}/gc_pid; wait", .{marker});
    defer std.testing.allocator.free(script);
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", script },
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(300), .clock = .awake }) },
    }));
    const pid_path = try std.testing.allocator.print("{s}/gc_pid", .{marker});
    defer std.testing.allocator.free(pid_path);
    var alive = true;
    var tries: usize = 0;
    while (tries < 50) : (tries += 1) {
        alive = grandchildAlive(pid_path);
        if (!alive) break;
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    try std.testing.expect(!alive);
}

test "an ended process group may remove its lock files" {
    if (!group_capable) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const holder = "trap 'sleep 0.1; echo ending >&2; rm lock; exit 1' TERM; : > lock; while :; do sleep 0.02; done";
    // The holder leads the group, or outlives a leader that exits at once.
    for ([_][]const u8{ holder, "sh -c \"" ++ holder ++ "\" & wait" }) |script| for ([_]bool{ false, true }) |cancel| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const options: std.process.RunOptions = .{
            .argv = &.{ "sh", "-c", script },
            .cwd = .{ .dir = tmp.dir },
            .timeout = .{ .duration = .{ .raw = if (cancel) .fromSeconds(30) else .fromMilliseconds(500), .clock = .awake } },
        };
        var child = try io.concurrent(run, .{ std.heap.smp_allocator, io, options });
        if (cancel) {
            var tries: usize = 0;
            while (tries < 1000 and std.meta.isError(tmp.dir.access(io, "lock", .{}))) : (tries += 1) try io.sleep(.fromMilliseconds(10), .awake);
            try std.testing.expectError(error.Canceled, child.cancel(io));
        } else try std.testing.expectError(error.Timeout, child.await(io));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "lock", .{}));
    };
}

test "a process group that ignores SIGTERM is killed after the grace" {
    if (!group_capable) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Timeout, run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "trap '' TERM; while :; do sleep 0.02; done" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } },
    }));
    const elapsed = start.untilNow(io).raw.toMilliseconds();
    try std.testing.expect(elapsed >= term_grace.toMilliseconds() and elapsed < 10_000);
}

fn grandchildAlive(pid_path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(std.testing.io, pid_path, .{ .mode = .read_only }) catch return false;
    defer file.close(std.testing.io);
    var buf: [32]u8 = undefined;
    var reader = file.reader(std.testing.io, &buf);
    const text = reader.interface.takeDelimiterExclusive('\n') catch return false;
    const pid = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n\r\t"), 10) catch return false;
    if (pid <= 0) return false;
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch return false;
    return true;
}

test "fuzz process output limits preserve bounded arguments" {
    try std.testing.fuzz({}, struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var value: [64]u8 = undefined;
            smith.bytes(&value);
            for (&value) |*byte| byte.* = 'a' + byte.* % 26;
            const size = smith.valueRangeAtMost(u8, 0, value.len);
            const limit = smith.valueRangeAtMost(u8, 0, value.len);
            const result = run(std.testing.allocator, std.testing.io, .{
                .argv = &.{ "printf", "%s", value[0..size] },
                .stdout_limit = .limited(limit),
                .timeout = .{ .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(3), .clock = .awake }) },
            }) catch |err| {
                try std.testing.expectEqual(error.StreamTooLong, err);
                try std.testing.expect(size > limit);
                return;
            };
            defer std.testing.allocator.free(result.stdout);
            defer std.testing.allocator.free(result.stderr);
            try std.testing.expect(size <= limit);
            try std.testing.expectEqualStrings(value[0..size], result.stdout);
        }
    }.check, .{});
}
