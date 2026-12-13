//! Child-process deadlines include termination after the output pipes close.
//!
//! Children run in their own process group (`pgid: 0` at spawn). On
//! timeout or cancellation the whole group is signalled (TERM, then KILL
//! after a short grace), so grandchildren spawned by the child — e.g. a
//! shell script's `sleep` or a pipeline stage — are not orphaned holding
//! the output pipes open. `std.process.run`/`Child.kill` signals only the
//! direct pid, which leaves those grandchildren behind.

const builtin = @import("builtin");
const std = @import("std");

const group_capable = builtin.os.tag != .windows;

fn signalGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (!group_capable) return;
    _ = std.posix.kill(-pid, sig) catch {};
}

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
/// on any exit path, kills the group before reaping (normal completion
/// signals a group whose leader already exited but whose grandchildren
/// may still hold the pipes: they get TERM, then the leader is waited).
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

/// Terminate the child's process group, escalating TERM -> KILL, then
/// reap via `child.kill` (no-op if already waited). Best-effort: group
/// signalling is unavailable on Windows, where `child.kill` alone applies.
/// Exported for callers that spawn directly (e.g. machine's password
/// check) and must not orphan grandchildren the way a leader-only
/// `child.kill` would; such callers spawn with `pgid = 0` on Linux.
pub fn killGroup(io: std.Io, child: *std.process.Child, pid: std.posix.pid_t) void {
    if (!group_capable) {
        child.kill(io);
        return;
    }
    signalGroup(pid, .TERM);
    signalGroup(pid, .KILL);
    child.kill(io);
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
