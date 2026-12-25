//! Bounded FIFO of applied `Idempotency-Key` values. A retry whose first
//! response was lost finds its key here and replays the recorded result
//! instead of applying the operation twice.

const std = @import("std");

pub fn ReplayLedger(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            /// gpa-owned `key ++ identity`.
            text: []u8,
            key_len: usize,
            action: []const u8,

            fn hasKey(self: Entry, key: []const u8) bool {
                return std.mem.eql(u8, self.text[0..self.key_len], key);
            }
        };

        entries: std.ArrayList(Entry) = .empty,

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.entries.items) |entry| gpa.free(entry.text);
            self.entries.deinit(gpa);
        }

        /// The action recorded for `key` applied to `identity`.
        pub fn find(self: *const Self, key: ?[]const u8, identity: []const u8) ?[]const u8 {
            const wanted = key orelse return null;
            for (self.entries.items) |entry| {
                if (entry.hasKey(wanted) and std.mem.eql(u8, entry.text[entry.key_len..], identity)) return entry.action;
            }
            return null;
        }

        /// True when `key` was recorded for any identity.
        pub fn contains(self: *const Self, key: []const u8) bool {
            for (self.entries.items) |entry| if (entry.hasKey(key)) return true;
            return false;
        }

        /// Copies `key` and `identity`; `action` must be static. A null or empty
        /// key records nothing. Best effort: after an allocation failure a retry
        /// is treated as a new request.
        pub fn record(self: *Self, gpa: std.mem.Allocator, key: ?[]const u8, identity: []const u8, action: []const u8) void {
            const used = key orelse return;
            if (used.len == 0) return;
            const text = std.mem.concat(gpa, u8, &.{ used, identity }) catch |err| return dropped(err);
            self.entries.ensureUnusedCapacity(gpa, 1) catch |err| {
                gpa.free(text);
                return dropped(err);
            };
            if (self.entries.items.len == capacity) gpa.free(self.entries.orderedRemove(0).text);
            self.entries.appendAssumeCapacity(.{ .text = text, .key_len = used.len, .action = action });
        }

        fn dropped(err: anyerror) void {
            std.log.warn("idempotency key not stored, a retry is treated as a new request: {s}", .{@errorName(err)});
        }
    };
}

test "ledger replays only the same key and identity and evicts the oldest" {
    const gpa = std.testing.allocator;
    var ledger: ReplayLedger(2) = .{};
    defer ledger.deinit(gpa);
    ledger.record(gpa, null, "a", "x");
    ledger.record(gpa, "", "a", "x");
    try std.testing.expectEqual(@as(usize, 0), ledger.entries.items.len);
    ledger.record(gpa, "k1", "a", "move_file");
    try std.testing.expectEqualStrings("move_file", ledger.find("k1", "a").?);
    try std.testing.expect(ledger.find("k1", "b") == null);
    try std.testing.expect(ledger.find("k", "1a") == null);
    try std.testing.expect(ledger.find(null, "a") == null);
    try std.testing.expect(ledger.contains("k1") and !ledger.contains("k"));
    ledger.record(gpa, "k2", "a", "x");
    ledger.record(gpa, "k3", "a", "x");
    try std.testing.expect(!ledger.contains("k1"));
    try std.testing.expect(ledger.contains("k2") and ledger.contains("k3"));
}

test "ledger releases partial records on allocation failure" {
    for (0..3) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const gpa = failing.allocator();
        var ledger: ReplayLedger(2) = .{};
        defer ledger.deinit(gpa);
        ledger.record(gpa, "key", "identity", "x");
        try std.testing.expectEqual(fail_index >= 2, ledger.contains("key"));
    }
}

test "fuzz ledger stays bounded and finds its newest record" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const gpa = std.testing.allocator;
            var ledger: ReplayLedger(4) = .{};
            defer ledger.deinit(gpa);
            for (0..16) |_| {
                var bytes: [8]u8 = undefined;
                smith.bytes(&bytes);
                const split = 1 + bytes[0] % (bytes.len - 1);
                ledger.record(gpa, bytes[0..split], bytes[split..], "x");
                try std.testing.expect(ledger.find(bytes[0..split], bytes[split..]) != null);
                try std.testing.expect(ledger.entries.items.len <= 4);
            }
        }
    }.run, .{});
}
