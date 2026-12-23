//! server.announcements.* API component — Moonraker-compatible announcements.
//!
//! Matches the endpoints registered in
//! `vendor/moonraker/moonraker/components/announcements.py`:
//!
//!   GET    /server/announcements/list    → server.announcements.list
//!   POST   /server/announcements/update  → server.announcements.update
//!   POST   /server/announcements/dismiss → server.announcements.dismiss
//!   POST   /server/announcements/feed    → server.announcements.post_feed
//!   DELETE /server/announcements/feed    → server.announcements.delete_feed
//!   GET    /server/announcements/feeds   → server.announcements.feeds
//!
//! DataStore layout (as announcements.py):
//!   namespace "announcements" — key per entry (hex sequence), value = entry object
//!   namespace "moonraker" — `announcements.stored_feeds` (feeds added through
//!     POST, a JSON array of names) and `announcements.<feed>.etag`
//!
//! Feeds are fetched from Moonlight (arksine.github.io/moonlight) with an
//! ETag conditional GET: the stored ETag is sent as If-None-Match and a 304
//! skips the parse. Downloads run with the Core lock released and a time
//! bound; parsing and store updates run under Core. A worker refreshes every
//! feed every 30 minutes and wakes dismissed entries whose wake time passed.
//!
//! Announcement entry shape (matches announcements.py):
//!   entry_id, url, title, description, priority, date,
//!   dismissed, date_dismissed, dismiss_wake, source, feed
//!
//! list params: include_dismissed (bool, true) → {"entries": [...], "feeds": [...]}
//! update params: subscriptions (list, default all) → {"entries": [...], "modified": bool}
//! dismiss params: entry_id (str), wake_time (int, null) → {"entry_id": str}
//! feeds → {"feeds": [...]}
//! post_feed params: name (str) → {"feed": str, "action": "added"|"skipped"}
//! delete_feed params: name (str) → {"feed": str, "action": "removed"}
//!
//! Notifications emitted (params is a one-element array):
//!   notify_announcement_update    [{"entries": [...]}] (entries changed)
//!   notify_announcement_dismissed [{"entry_id": str}]
//!   notify_announcement_wake      [{"entry_id": str}]

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const registry = @import("../server/registry.zig");
const clock = @import("../util/clock.zig");
const sleep = @import("../util/sleep.zig");
const unicode_case = @import("../util/unicode_case.zig");
const ds = @import("../store/datastore.zig");
const notify = @import("../server/notify.zig");
const webreq = @import("../json/params.zig");
const rss = @import("rss.zig");
const http_get = @import("http_get.zig");
const json_value = @import("../json/value.zig");

const Registry = registry.Registry;
const DataStore = ds.DataStore;
const NotifyBus = notify.NotifyBus;

const MOONLIGHT_BASE_URL = "https://arksine.github.io/moonlight";

/// Moonlight fetch URL for a validated feed name. The name is a single
/// path segment: percent-encode it as raw UTF-8 (RFC 3986) so non-ASCII
/// names such as "café" travel as `caf%C3%A9` instead of raw bytes in
/// the request-target, which strict servers reject (400) or mojibake.
/// ASCII slug characters pass through unchanged.
fn feedUrl(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.writeAll(MOONLIGHT_BASE_URL ++ "/assets/");
    try (std.Uri.Component{ .raw = name }).formatPath(&aw.writer);
    try aw.writer.writeAll(".xml");
    return aw.toOwnedSlice();
}

/// Moonraker's announcements update interval: 1800 seconds = 30 minutes.
const UPDATE_CHECK_TIME: u64 = 1800;
/// Bound on one feed download: Moonraker's http_client defaults,
/// connect_timeout 5 s plus request_timeout 10 s.
const FETCH_TIMEOUT: std.Io.Duration = .fromSeconds(15);
/// `wake_at` value when no dismissed entry has a wake time.
const no_wake = std.math.maxInt(u32);
const notification_delay_ns = 50 * std.time.ns_per_ms;
const max_pending_notifications = 128;
const max_feed_bytes = 16 * 1024 * 1024;
/// Cap on stored+configured feed names; post_feed is per-request growth persisted to the store.
pub const max_feeds: usize = 64;
/// Cap on stored announcement entries. applyFeed only prunes ids that
/// vanish from a feed's current body under its channel prefix, so entries
/// from feeds that stop publishing (or drop their channel title) would
/// otherwise accumulate in the datastore without bound.
pub const max_entries: usize = 1024;
/// A feed name is interpolated verbatim into the Moonlight URL
/// (`/assets/<name>.xml`) and, in dev mode, into a local filename, so it
/// must be a bare slug: Unicode letters/digits plus `-`, `_`, `.`, never
/// empty, `.`/`..`, or containing `/`, `\`, `?`, `#`, `%`, controls, or
/// spaces. Without this an authenticated caller can steer the daemon's
/// periodic fetches to arbitrary paths on the Moonlight host (and, in dev
/// mode, arbitrary `*.xml` reads under the announcements folder).
pub fn validFeedName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    // ASCII URL/path structure, controls, and bidi controls can never
    // appear in a slug; other non-ASCII text (letters such as the tested
    // "café") stays allowed (percent-encoded on the wire by feedUrl).
    // Invisible format characters (zero-width space/joiner/non-joiner,
    // word joiner and other Cf, variation selectors, soft hyphen) are
    // also rejected: they render identically to the bare name in a
    // subscriptions list while fetching/storing a different identity,
    // the same policy as authorization.validateUsername. Combining
    // marks (NFD spellings) stay allowed; no normalization is applied,
    // matching Moonraker/Python byte-exact name handling.
    if (std.mem.findAny(u8, name, "/\\?#% \t\r\n\x00\x01\x02\x03\x04\x05\x06\x07\x08\x0b\x0c\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f") != null) return false;
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    var view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (unicode_case.isBidiControl(cp)) return false;
        if (cp >= 0x80 and cp <= 0x9F) return false; // C1 controls
        if (switch (cp) {
            0x00AD, // soft hyphen (format)
            0x0600...0x0605,
            0x06DD,
            0x070F,
            0x0890...0x0891,
            0x08E2,
            0x180E,
            0x200B...0x200F,
            0x202A...0x202E,
            0x2060...0x206F,
            0xFE00...0xFE0F, // variation selectors
            0xFFF9...0xFFFB,
            0x110BD,
            0x110CD,
            0x13430...0x13438,
            0x1BCA0...0x1BCA3,
            0x1D173...0x1D182,
            0xE0001,
            0xE0020...0xE007F,
            0xE0100...0xE01EF, // variation selectors supplement
            => true,
            else => false,
        }) return false;
    }
    return true;
}

const PendingNotification = struct {
    deadline: i96,
    method: []const u8,
    params: std.json.Value,
};

// --- Context ---

pub const AnnouncementsCtx = struct {
    clock_io: std.Io,
    store: DataStore,
    bus: *NotifyBus,
    io: ?std.Io,
    /// Owned allocator for the feed lists.
    gpa: std.mem.Allocator,
    /// Built-in feeds and `[announcements] subscriptions`, gpa-owned. These
    /// cannot be deleted.
    configured: std.ArrayList([]u8),
    /// Feeds added through POST /server/announcements/feed, persisted at
    /// `moonraker` / `announcements.stored_feeds`. gpa-owned; may repeat a
    /// configured name, like Moonraker's `stored_feeds`.
    stored: std.ArrayList([]u8),
    /// Counter for new entry keys (hex sequence).
    next_key: u64,
    /// Unix second at or after which a dismissed entry wakes; `no_wake` when
    /// none. Written under Core, read by the refresh worker without it. u32
    /// because 32-bit ARM has no 64-bit atomics; it saturates in 2106.
    wake_at: std.atomic.Value(u32) = .init(no_wake),
    /// Background worker stop flag. Set by deinit.
    refresh_stop: std.Io.Event = .unset,
    /// Set after `wake_at` moves, so the refresh worker recomputes its wait.
    refresh_wake: std.Io.Event = .unset,
    /// Handle for the background refresh timer thread, joined in deinit.
    refresh_thread: ?std.Io.Future(void) = null,
    /// `[announcements] enable_moonlight`. Moonraker default is true. When
    /// false, remote Moonlight fetches return no XML.
    moonlight_enabled: bool = true,
    /// `[announcements] dev_mode` reads XML from the data directory.
    dev_mode: bool = false,
    /// Borrowed from App; lives until this context has stopped.
    data_path: ?[]const u8 = null,
    local_mtimes: std.StringHashMapUnmanaged(i96) = .empty,
    pending: std.ArrayList(PendingNotification) = .empty,
    notification_wake: std.Io.Event = .unset,
    notification_thread: ?std.Io.Future(void) = null,

    pub fn setIo(self: *AnnouncementsCtx, io: std.Io) void {
        self.io = io;
    }

    /// Daemon-only timers. Tests perform refreshes and notification ticks directly.
    pub fn startWorkers(self: *AnnouncementsCtx) !void {
        if (self.refresh_thread != null) return;
        const io = self.io orelse return error.IoNotSet;
        self.refresh_stop.reset();
        self.notification_wake.reset();
        self.refresh_thread = try io.concurrent(announcementsRefreshTimerThread, .{self});
        errdefer {
            self.refresh_stop.set(io);
            self.refresh_thread.?.cancel(io);
            self.refresh_thread = null;
        }
        self.notification_thread = try io.concurrent(notificationThread, .{self});
    }

    /// Built-in feeds (always present, cannot be deleted).
    pub const builtin_feeds = [_][]const u8{ "moonraker", "klipper" };

    pub fn init(alloc: std.mem.Allocator, clock_io: std.Io, store: DataStore, bus: *NotifyBus) !AnnouncementsCtx {
        var ctx = AnnouncementsCtx{
            .clock_io = clock_io,
            .store = store,
            .bus = bus,
            .io = null,
            .gpa = alloc,
            .configured = .empty,
            .stored = .empty,
            .next_key = 0,
        };
        errdefer ctx.deinit();
        for (builtin_feeds) |f| try appendOwned(alloc, &ctx.configured, f);
        ctx.loadStoredFeeds() catch |err|
            std.log.warn("failed to load stored announcement feeds: {}", .{err});
        ctx.scanEntries() catch |err|
            std.log.warn("failed to read announcements: {}", .{err});
        return ctx;
    }

    pub fn deinit(self: *AnnouncementsCtx) void {
        self.refresh_stop.set(self.clock_io);
        self.notification_wake.set(self.clock_io);
        // `cancel` joins; the feed lists below are freed right after, so a
        // worker still iterating them would read freed memory.
        if (self.notification_thread) |*worker| _ = worker.cancel(self.clock_io);
        self.notification_thread = null;
        if (self.refresh_thread) |*th| {
            _ = th.cancel(self.io.?);
            self.refresh_thread = null;
        }
        self.io = null;
        for (self.configured.items) |f| self.gpa.free(f);
        self.configured.deinit(self.gpa);
        for (self.stored.items) |f| self.gpa.free(f);
        self.stored.deinit(self.gpa);
        var mtimes = self.local_mtimes.keyIterator();
        while (mtimes.next()) |name| self.gpa.free(name.*);
        self.local_mtimes.deinit(self.gpa);
        for (self.pending.items) |event| json_value.free(self.gpa, event.params);
        self.pending.deinit(self.gpa);
    }

    fn loadStoredFeeds(self: *AnnouncementsCtx) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const val = (try self.store.getItem(arena.allocator(), ns_moonraker, stored_feeds_key)) orelse return;
        if (val != .array) return;
        for (val.array.items) |item| {
            if (item != .string or contains(self.stored.items, item.string)) continue;
            // Bound the persisted list at load like the post_feed path does:
            // a hand-edited or corrupted stored_feeds row must not grow the
            // feed lists (and the per-refresh fetch set) without limit.
            if (self.stored.items.len + self.configured.items.len >= max_feeds) break;
            try appendOwned(self.gpa, &self.stored, item.string);
        }
    }

    /// Set `next_key` past the largest hex key and `wake_at` to the earliest
    /// pending wake among stored entries.
    fn scanEntries(self: *AnnouncementsCtx) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const ns_obj = try self.store.getNamespace(arena.allocator(), ns_entries);
        if (ns_obj != .object) return;
        var it = ns_obj.object.iterator();
        while (it.next()) |kv| {
            const k = std.fmt.parseInt(u64, kv.key_ptr.*, 16) catch continue;
            const next = std.math.add(u64, k, 1) catch continue;
            if (next > self.next_key) self.next_key = next;
        }
        self.wake_at.store(earliestWake(ns_obj.object), .monotonic);
    }

    /// True when `name` is a subscription (configured or stored).
    fn hasFeed(self: *const AnnouncementsCtx, name: []const u8) bool {
        return contains(self.configured.items, name) or contains(self.stored.items, name);
    }

    /// Subscription names in Moonraker's order: configured, then stored.
    /// The slice borrows the feed lists; valid while Core is held.
    fn feedNames(self: *const AnnouncementsCtx, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(arena, self.configured.items);
        for (self.stored.items) |s| if (!contains(self.configured.items, s)) try names.append(arena, s);
        return names.items;
    }

    fn saveStoredFeeds(self: *AnnouncementsCtx, arena: std.mem.Allocator) !void {
        var arr: std.json.Array = .init(arena);
        for (self.stored.items) |f| try arr.append(.{ .string = f });
        self.store.insertItem(arena, ns_moonraker, stored_feeds_key, .{ .array = arr }) catch |err|
            std.log.warn("failed to persist announcement feeds: {}, feed list lost on restart", .{err});
    }

    fn nextKeyStr(self: *AnnouncementsCtx, buf: *[16]u8) []u8 {
        const s = std.mem.print(buf, "{X:0>6}", .{self.next_key}) catch unreachable; // u64 is at most 16 hex digits
        self.next_key +|= 1;
        return s;
    }

    /// List all entries from store, sorted by date descending. A store
    /// failure propagates: returning an empty list would report "no
    /// announcements" for a database that could not be read at all.
    fn listEntries(self: *AnnouncementsCtx, arena: std.mem.Allocator, include_dismissed: bool) !std.json.Array {
        const ns_obj = try self.store.getNamespace(arena, ns_entries);
        var arr: std.json.Array = .init(arena);
        switch (ns_obj) {
            .object => |obj| {
                var it = obj.iterator();
                while (it.next()) |kv| {
                    const entry = kv.value_ptr.*;
                    if (!include_dismissed and boolMember(entry, "dismissed")) continue;
                    try arr.append(entry);
                }
            },
            else => {},
        }
        // Sort descending by date, ties by entry_id: `pdq` is unstable, so
        // equal-date entries would otherwise replay in iteration order (DST).
        std.sort.pdq(std.json.Value, arr.items, {}, struct {
            fn lt(_: void, a: std.json.Value, b: std.json.Value) bool {
                const da = floatMember(a, "date") orelse 0;
                const db = floatMember(b, "date") orelse 0;
                if (da != db) return da > db;
                const ea = stringMember(a, "entry_id") orelse "";
                const eb = stringMember(b, "entry_id") orelse "";
                return std.mem.lessThan(u8, ea, eb);
            }
        }.lt);
        return arr;
    }

    /// Add a configured subscription. Built-in and existing names are left as they are.
    /// Does not fetch the feed.
    pub fn addSubscription(self: *AnnouncementsCtx, name: []const u8) !void {
        if (name.len == 0 or !validFeedName(name)) return;
        // Full Unicode lower (as in handlePostFeed): ASCII-only folding left
        // "CAFÉ" configured but "café" stored, so hasFeed/dedup missed.
        const owned = try unicode_case.lower(self.gpa, name);
        errdefer self.gpa.free(owned);
        if (contains(self.configured.items, owned)) {
            self.gpa.free(owned);
            return;
        }
        if (self.configured.items.len + self.stored.items.len >= max_feeds) {
            self.gpa.free(owned);
            return error.ServiceUnavailable;
        }
        try self.configured.append(self.gpa, owned);
    }

    fn fetchEnabled(self: *const AnnouncementsCtx) bool {
        return self.moonlight_enabled and self.io != null;
    }

    /// Fetch `names` from Moonlight and store new entries; returns true when
    /// entries were added or removed. The caller holds the Core lock; it is
    /// released during the downloads, so feed lists may change meanwhile.
    /// Development feeds are read locally. Disabled Moonlight or missing I/O
    /// leaves the store unchanged.
    fn refreshFeeds(self: *AnnouncementsCtx, arena: std.mem.Allocator, names: []const []const u8) !bool {
        if (!self.fetchEnabled() or names.len == 0) return false;
        const io = self.io.?;
        if (self.dev_mode) return self.refreshLocalFeeds(arena, names);
        const downloads = try self.prepareDownloads(arena, names);
        {
            self.bus.core.unlock(io);
            defer self.bus.core.lock(io);
            for (downloads) |*d| {
                if (self.refresh_stop.isSet()) break;
                d.fetch(arena, io, FETCH_TIMEOUT);
            }
        }
        var changed = false;
        var index: ?EntryIndex = null;
        for (downloads) |d| {
            const resp = d.response orelse continue;
            if (resp.not_modified or resp.status != 200 or !self.hasFeed(d.name)) continue;
            self.storeEtag(arena, d.name, resp.etag);
            if (index == null) index = try EntryIndex.load(self, arena);
            changed = (self.applyFeed(arena, &index.?, d.name, resp.body) catch |err| blk: {
                std.log.warn("failed to apply announcement feed '{s}': {}", .{ d.name, err });
                break :blk false;
            }) or changed;
        }
        return changed;
    }

    /// The requests for `names`. A stored name can predate the check in
    /// `handlePostFeed`; an invalid one is left out, never put into a URL.
    fn prepareDownloads(self: *AnnouncementsCtx, arena: std.mem.Allocator, names: []const []const u8) ![]Download {
        var downloads: std.ArrayList(Download) = try .initCapacity(arena, names.len);
        for (names) |name| if (validFeedName(name)) downloads.appendAssumeCapacity(.{
            .name = try arena.dupe(u8, name),
            .url = try feedUrl(arena, name),
            .etag = try self.loadEtag(arena, name),
        });
        return downloads.items;
    }

    fn refreshLocalFeeds(self: *AnnouncementsCtx, arena: std.mem.Allocator, names: []const []const u8) !bool {
        const io = self.io orelse return false;
        const data_path = self.data_path orelse return false;
        const folder = try std.Io.Dir.path.join(arena, &.{ data_path, "development", "announcements" });
        try std.Io.Dir.cwd().createDirPath(io, folder);
        var index: ?EntryIndex = null;
        var changed = false;
        for (names) |name| {
            if (name.len == 0 or std.mem.findAny(u8, name, "/\\") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // `local_mtimes` holds subscribed feeds only; deleting a feed
            // drops its entry.
            if (!self.hasFeed(name)) continue;
            const filename = try arena.print("{s}.xml", .{name});
            const path = try std.Io.Dir.path.join(arena, &.{ folder, filename });
            var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
                if (err != error.FileNotFound) std.log.warn("failed to read local announcement feed '{s}' from {s}: {}", .{ name, path, err });
                continue;
            };
            // Inner block: `defer` at loop-body level runs only at function
            // exit, holding one fd per feed until refreshLocalFeeds returns.
            {
                defer file.close(io);
                const stat = file.stat(io) catch |err| {
                    std.log.warn("failed to stat local announcement feed '{s}' from {s}: {}", .{ name, path, err });
                    continue;
                };
                if (stat.kind != .file) continue;
                const mtime = stat.mtime.nanoseconds;
                if (mtime <= (self.local_mtimes.get(name) orelse 0)) continue;
                var read_buf: [4096]u8 = undefined;
                var reader = file.reader(io, &read_buf);
                const body = reader.interface.allocRemaining(arena, .limited(max_feed_bytes)) catch |err| {
                    std.log.warn("failed to read local announcement feed '{s}' from {s}: {}", .{ name, path, err });
                    continue;
                };
                // rss.parse validates UTF-8 after transcoding a declared
                // ISO-8859-1/windows-1252 body; gating on raw UTF-8 here
                // would drop such local feeds before that boundary.
                {
                    const key = try self.gpa.dupe(u8, name);
                    errdefer self.gpa.free(key);
                    if (try self.local_mtimes.fetchPut(self.gpa, key, mtime)) |_| self.gpa.free(key);
                }
                if (index == null) index = try EntryIndex.load(self, arena);
                changed = (self.applyFeed(arena, &index.?, name, body) catch |err| blk: {
                    std.log.warn("failed to apply announcement feed '{s}': {}", .{ name, err });
                    break :blk false;
                }) or changed;
            }
        }
        return changed;
    }

    fn etagKey(arena: std.mem.Allocator, feed_name: []const u8) ![]const u8 {
        return arena.print("announcements.{s}.etag", .{feed_name});
    }

    fn loadEtag(self: *AnnouncementsCtx, arena: std.mem.Allocator, feed_name: []const u8) !?[]const u8 {
        const v = self.store.getItem(arena, ns_moonraker, try etagKey(arena, feed_name)) catch |err| switch (err) {
            error.NamespaceNotFound, error.KeyNotFound => return null,
            else => return err,
        };
        return if (v) |s| if (s == .string) s.string else null else null;
    }

    /// Persist the response ETag, or delete the stored one when absent
    /// (announcements.py `_fetch_moonlight`).
    fn storeEtag(self: *AnnouncementsCtx, arena: std.mem.Allocator, feed_name: []const u8, etag: ?[]const u8) void {
        const key = etagKey(arena, feed_name) catch |err| {
            std.log.warn("failed to persist ETag for feed '{s}': {}", .{ feed_name, err });
            return;
        };
        if (etag) |e| {
            self.store.insertItem(arena, ns_moonraker, key, .{ .string = e }) catch |err|
                std.log.warn("failed to persist ETag for feed '{s}': {}", .{ feed_name, err });
        } else {
            _ = self.store.deleteItem(arena, ns_moonraker, key) catch |err| switch (err) {
                // Absent entry/namespace is the expected no-op; anything
                // else leaves a stale ETag that must not be mistaken for
                // "nothing to delete" in logs or debugging.
                error.NamespaceNotFound, error.KeyNotFound => {},
                else => std.log.warn("failed to delete ETag for feed '{s}': {}", .{ feed_name, err }),
            };
        }
    }

    /// Parse one feed body and update the store (announcements.py `_parse_xml`).
    /// Returns true when entries were added or pruned.
    fn applyFeed(self: *AnnouncementsCtx, arena: std.mem.Allocator, index: *EntryIndex, feed_name: []const u8, body: []const u8) !bool {
        const feed = try rss.parse(arena, body);
        // Prune prefix: the lowercased channel title, else the first two
        // `/`-separated segments of the first guid.
        var prefix = try unicode_case.lower(arena, feed.title);
        if (prefix.len == 0 and feed.items.len > 0) {
            const g = feed.items[0].guid;
            var end = g.len;
            if (std.mem.findScalar(u8, g, '/')) |first| {
                end = std.mem.findScalarPos(u8, g, first + 1, '/') orelse g.len;
            }
            prefix = @constCast(g[0..end]);
        }

        var changed = false;
        var valid_ids: std.StringHashMapUnmanaged(void) = .empty;
        for (feed.items) |item| {
            try valid_ids.put(arena, item.guid, {});
            if (index.keys.contains(item.guid)) continue;

            var entry_obj: std.json.ObjectMap = .empty;
            try entry_obj.put(arena, "entry_id", .{ .string = item.guid });
            try entry_obj.put(arena, "url", if (item.link.len > 0) .{ .string = item.link } else .null);
            try entry_obj.put(arena, "title", if (item.title.len > 0) .{ .string = item.title } else .null);
            try entry_obj.put(arena, "description", if (item.description.len > 0) .{ .string = item.description } else .null);
            try entry_obj.put(arena, "priority", if (item.category.len > 0) .{ .string = item.category } else .null);
            try entry_obj.put(arena, "date", .{ .float = item.date orelse clock.wallSeconds(self.clock_io) });
            try entry_obj.put(arena, "dismissed", .{ .bool = false });
            try entry_obj.put(arena, "date_dismissed", .null);
            try entry_obj.put(arena, "dismiss_wake", .null);
            try entry_obj.put(arena, "source", .{ .string = "moonlight" });
            try entry_obj.put(arena, "feed", .{ .string = feed_name });

            var key_buf: [16]u8 = undefined;
            const key = try arena.dupe(u8, self.nextKeyStr(&key_buf));
            self.store.insertItem(arena, ns_entries, key, .{ .object = entry_obj }) catch |err| {
                std.log.warn("failed to store announcement '{s}': {}", .{ item.guid, err });
                continue;
            };
            try index.keys.put(arena, item.guid, key);
            changed = true;
        }

        if (prefix.len > 0) {
            var it = index.keys.iterator();
            var stale: std.ArrayList([]const u8) = .empty;
            while (it.next()) |kv| {
                if (std.mem.startsWith(u8, kv.key_ptr.*, prefix) and !valid_ids.contains(kv.key_ptr.*))
                    try stale.append(arena, kv.key_ptr.*);
            }
            for (stale.items) |entry_id| {
                const key = index.keys.fetchSwapRemove(entry_id).?.value;
                _ = self.store.deleteItem(arena, ns_entries, key) catch |err|
                    std.log.warn("failed to remove stale announcement '{s}': {}", .{ key, err });
                changed = true;
            }
        }
        changed = (try pruneExcessEntries(self, arena, &index.keys)) or changed;
        return changed;
    }

    /// Delete oldest dismissed entries (then oldest overall) until the
    /// store holds at most `max_entries`. Live (undismissed) entries are
    /// evicted only when dismissed ones cannot bring the count down.
    /// Returns true when anything was removed.
    fn pruneExcessEntries(self: *AnnouncementsCtx, arena: std.mem.Allocator, index: *std.array_hash_map.String([]const u8)) !bool {
        if (index.count() <= max_entries) return false;
        const ns_obj = try self.store.getNamespace(arena, ns_entries);
        if (ns_obj != .object) return false;
        const excess = index.count() - max_entries;
        var evict: std.ArrayList([]const u8) = .empty;
        defer evict.deinit(arena);
        const Cand = struct { key: []const u8, date: f64, dismissed: bool };
        var pool: std.ArrayList(Cand) = .empty;
        defer pool.deinit(arena);
        var it = ns_obj.object.iterator();
        while (it.next()) |kv| {
            try pool.append(arena, .{
                .key = kv.key_ptr.*,
                .date = floatMember(kv.value_ptr.*, "date") orelse 0,
                .dismissed = boolMember(kv.value_ptr.*, "dismissed"),
            });
        }
        std.mem.sort(Cand, pool.items, {}, struct {
            fn lessThan(_: void, a: Cand, b: Cand) bool {
                if (a.dismissed != b.dismissed) return a.dismissed;
                if (a.date != b.date) return a.date < b.date;
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);
        for (pool.items[0..@min(excess, pool.items.len)]) |cand| {
            try evict.append(arena, cand.key);
        }
        var removed = false;
        for (evict.items) |key| {
            _ = self.store.deleteItem(arena, ns_entries, key) catch |err| {
                std.log.warn("failed to prune excess announcement '{s}': {}", .{ key, err });
                continue;
            };
            var kit = index.iterator();
            while (kit.next()) |e| {
                if (std.mem.eql(u8, e.value_ptr.*, key)) {
                    _ = index.swapRemove(e.key_ptr.*);
                    break;
                }
            }
            removed = true;
        }
        return removed;
    }

    /// Emit notify_announcement_update. Core must be held.
    fn notifyUpdate(self: *AnnouncementsCtx, arena: std.mem.Allocator, delayed: bool) void {
        const io = self.io orelse return;
        const entries = self.listEntries(arena, true) catch |err| {
            std.log.warn("announcement update not emitted, entries unreadable: {}", .{err});
            return;
        };
        var map: std.json.ObjectMap = .empty;
        map.put(arena, "entries", .{ .array = entries }) catch |err| {
            std.log.warn("announcement update not emitted, payload assembly failed: {}", .{err});
            return;
        };
        var params: std.json.Array = .init(arena);
        params.append(.{ .object = map }) catch |err| {
            std.log.warn("announcement update not emitted, payload assembly failed: {}", .{err});
            return;
        };
        if (delayed) self.queueNotification(notify.names.announcement_update, .{ .array = params }) else self.bus.emitLocked(io, notify.names.announcement_update, .{ .array = params }) catch |err| {
            std.log.warn("announcement update notification failed: {}", .{err});
        };
    }

    fn queueNotification(self: *AnnouncementsCtx, method: []const u8, params: std.json.Value) void {
        const io = self.io orelse return;
        if (self.pending.items.len >= max_pending_notifications) {
            std.log.warn("announcement notification queue full", .{});
            return;
        }
        if (json_value.exceedsDepth(params, json_value.max_value_depth)) return;
        const owned = json_value.deepCopy(self.gpa, params) catch |err| {
            std.log.warn("announcement notification '{s}' not queued, copy failed: {}", .{ method, err });
            return;
        };
        self.pending.append(self.gpa, .{
            .deadline = std.Io.Clock.awake.now(self.clock_io).nanoseconds +| notification_delay_ns,
            .method = method,
            .params = owned,
        }) catch |err| {
            json_value.free(self.gpa, owned);
            std.log.warn("announcement notification '{s}' not queued: {}", .{ method, err });
            return;
        };
        self.notification_wake.set(io);
    }

    /// Deliver due callbacks under Core. Tests supply the tick time explicitly.
    pub fn dispatchNotifications(self: *AnnouncementsCtx, now: i96) void {
        const io = self.io orelse return;
        // Deadlines are non-decreasing (appended at now+delay), so due
        // events form a prefix. Drain that prefix in one pass instead of
        // orderedRemove(0) per event (O(pending²) memmove storm).
        var due: usize = 0;
        while (due < self.pending.items.len and self.pending.items[due].deadline <= now) due += 1;
        if (due == 0) return;
        const drained = self.pending.items[0..due];
        for (drained) |*event| {
            defer json_value.free(self.gpa, event.params);
            self.bus.emitLocked(io, event.method, event.params) catch |err| {
                std.log.warn("queued announcement notification '{s}' failed: {}", .{ event.method, err });
            };
        }
        std.mem.copyForwards(PendingNotification, self.pending.items[0..], self.pending.items[due..]);
        self.pending.shrinkRetainingCapacity(self.pending.items.len - due);
    }

    fn prepareNotificationWait(self: *AnnouncementsCtx) ?std.Io.Clock.Timestamp {
        self.notification_wake.reset();
        self.dispatchNotifications(std.Io.Clock.awake.now(self.clock_io).nanoseconds);
        if (self.pending.items.len == 0) return null;
        return .{ .clock = .awake, .raw = .{ .nanoseconds = self.pending.items[0].deadline } };
    }

    fn notificationThread(self: *AnnouncementsCtx) void {
        const io = self.io.?;
        while (!self.refresh_stop.isSet()) {
            const deadline = self.bus.core.run(io, prepareNotificationWait, .{self});
            if (self.refresh_stop.isSet()) return;
            if (deadline) |at| {
                self.notification_wake.waitTimeout(io, .{ .deadline = at }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return,
                };
            } else self.notification_wake.wait(io) catch return;
        }
    }
};

/// entry_id → store key for every stored entry, read once per refresh.
const EntryIndex = struct {
    keys: std.array_hash_map.String([]const u8) = .empty,

    fn load(ctx: *AnnouncementsCtx, arena: std.mem.Allocator) !EntryIndex {
        var index: EntryIndex = .{};
        const ns_obj = try ctx.store.getNamespace(arena, ns_entries);
        if (ns_obj != .object) return index;
        var it = ns_obj.object.iterator();
        while (it.next()) |kv| {
            const eid = stringMember(kv.value_ptr.*, "entry_id") orelse continue;
            try index.keys.put(arena, eid, kv.key_ptr.*);
        }
        return index;
    }
};

/// One feed download for `refreshFeeds`; all memory is in the refresh arena.
const Download = struct {
    name: []const u8,
    url: []const u8,
    etag: ?[]const u8 = null,
    /// Null when the request failed or timed out.
    response: ?http_get.Result = null,

    /// Request the feed with the stored ETag, giving up after `timeout`.
    fn fetch(self: *Download, arena: std.mem.Allocator, io: std.Io, timeout: std.Io.Duration) void {
        const Task = struct {
            fn run(a: std.mem.Allocator, tio: std.Io, u: []const u8, etag: ?[]const u8, done: *std.Io.Event) anyerror!http_get.Result {
                defer done.set(tio);
                return http_get.getConditional(a, tio, u, etag);
            }
        };
        var done: std.Io.Event = .unset;
        var task = io.concurrent(Task.run, .{ arena, io, self.url, self.etag, &done }) catch |err| {
            std.log.warn("failed to update subscription '{s}' from {s}: {}", .{ self.name, self.url, err });
            return;
        };
        _ = sleep.untilStopped(io, timeout, &done);
        self.response = task.cancel(io) catch |err| {
            std.log.warn("failed to update subscription '{s}': {}", .{ self.name, err });
            return;
        };
    }
};

fn appendOwned(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), name: []const u8) !void {
    const owned = try gpa.dupe(u8, name);
    errdefer gpa.free(owned);
    try list.append(gpa, owned);
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn stringMember(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const m = v.object.get(key) orelse return null;
    return if (m == .string) m.string else null;
}

fn boolMember(v: std.json.Value, key: []const u8) bool {
    if (v != .object) return false;
    const m = v.object.get(key) orelse return false;
    return m == .bool and m.bool;
}

fn floatMember(v: std.json.Value, key: []const u8) ?f64 {
    if (v != .object) return null;
    return switch (v.object.get(key) orelse return null) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

// --- Background refresh timer ---

/// True if a stored entry is dismissed with a `dismiss_wake` time at/<= `now`.
/// Pure; the unit of wake detection.
fn entryShouldWake(entry: std.json.Value, now: f64) bool {
    if (!boolMember(entry, "dismissed")) return false;
    const wake = floatMember(entry, "dismiss_wake") orelse return false; // no wake time → stays dismissed
    // NaN wake (corrupt/forged store): comparisons are false, so it would
    // stay dismissed forever; treat it as already due.
    if (std.math.isNan(wake)) return true;
    return wake <= now;
}

/// Earliest whole second at which a dismissed entry wakes, or `no_wake`.
fn earliestWake(entries: std.json.ObjectMap) u32 {
    var earliest: u32 = no_wake;
    for (entries.values()) |entry| {
        if (!boolMember(entry, "dismissed")) continue;
        const wake = floatMember(entry, "dismiss_wake") orelse continue;
        // NaN must not saturate to `no_wake` via lossyCast the way -Inf/0 do;
        // entryShouldWake treats NaN as due now, so wake_at is 0.
        if (std.math.isNan(wake)) return 0;
        earliest = @min(earliest, std.math.lossyCast(u32, @ceil(wake)));
    }
    return earliest;
}

/// Re-surface dismissed entries whose `dismiss_wake` time has passed, emitting
/// notify_announcement_wake (Moonraker `_wake_dismissed`), and recompute
/// `wake_at`. Runs under the Core lock.
fn checkWakes(self: *AnnouncementsCtx, arena: std.mem.Allocator) !void {
    const io = self.io orelse return;
    // Propagate: silently skipping reads as "nothing due" while dismissed
    // entries stay buried until some later cycle happens to succeed.
    const ns = try self.store.getNamespace(arena, ns_entries);
    if (ns != .object) return;

    const now = clock.wallSeconds(self.clock_io);
    // Collect due keys first, then wake in key order: emission order must
    // not depend on ObjectMap insertion history or a seeded replay of the
    // same entries diverges byte-for-byte.
    var due: std.ArrayList([]const u8) = .empty;
    defer due.deinit(arena);
    {
        var it = ns.object.iterator();
        while (it.next()) |kv| {
            if (!entryShouldWake(kv.value_ptr.*, now)) continue;
            due.append(arena, kv.key_ptr.*) catch continue;
        }
    }
    sort_strings.sort(due.items);
    for (due.items) |due_key| {
        const entry = ns.object.getPtr(due_key) orelse continue;
        const eid = stringMember(entry.*, "entry_id") orelse continue;

        // Un-dismiss and persist.
        entry.object.put(arena, "dismissed", .{ .bool = false }) catch continue;
        entry.object.put(arena, "date_dismissed", .null) catch continue;
        entry.object.put(arena, "dismiss_wake", .null) catch continue;
        self.store.insertItem(arena, ns_entries, due_key, entry.*) catch |err| {
            std.log.warn("failed to persist announcement '{s}': {}, dismiss state lost on restart", .{ due_key, err });
        };

        var inner: std.json.ObjectMap = .empty;
        inner.put(arena, "entry_id", .{ .string = eid }) catch continue;
        var params: std.json.Array = .init(arena);
        params.append(.{ .object = inner }) catch continue;
        self.bus.emitLocked(io, notify.names.announcement_wake, .{ .array = params }) catch |err| {
            std.log.warn("announcement wake notification failed: {}", .{err});
        };
    }
    self.wake_at.store(earliestWake(ns.object), .monotonic);
}

/// Refresh every subscription and notify on change. Runs under the Core lock.
fn refreshAll(self: *AnnouncementsCtx, arena: std.mem.Allocator) void {
    const names = self.feedNames(arena) catch |err| {
        std.log.warn("announcement refresh skipped, feeds unreadable: {}", .{err});
        return;
    };
    const changed = self.refreshFeeds(arena, names) catch |err| {
        std.log.warn("announcement refresh failed: {}", .{err});
        return;
    };
    if (changed) self.notifyUpdate(arena, false);
}

/// Awake-clock deadline of the refresh worker's next wait: `next_refresh`, or
/// the wake time of a dismissed entry when that comes first. At least one
/// second away, so an entry that cannot be woken is retried once a second.
/// A wall clock step while waiting is noticed at `next_refresh` at the latest.
fn refreshDeadline(now: i96, next_refresh: i96, wall_now: i64, wake_at: u32) i96 {
    if (wake_at == no_wake) return next_refresh;
    const wake_in: i96 = @max(1, @as(i96, wake_at) - wall_now);
    return @min(next_refresh, now + wake_in * std.time.ns_per_s);
}

/// Runs under Core, which `handleDismiss` holds while it moves `wake_at`: a
/// dismissal is either seen here or sets `refresh_wake` after the reset.
fn prepareRefreshWait(self: *AnnouncementsCtx, next_refresh: i96) i96 {
    self.refresh_wake.reset();
    const now = std.Io.Clock.awake.now(self.clock_io).nanoseconds;
    return refreshDeadline(now, next_refresh, clock.wallSecondsInt(self.clock_io), self.wake_at.load(.monotonic));
}

fn announcementsRefreshTimerThread(self: *AnnouncementsCtx) void {
    const io = self.io orelse return;
    const interval = UPDATE_CHECK_TIME * std.time.ns_per_s;
    var next_refresh = std.Io.Clock.awake.now(self.clock_io).nanoseconds + interval;
    while (!self.refresh_stop.isSet()) {
        const deadline = self.bus.core.run(io, prepareRefreshWait, .{ self, next_refresh });
        self.refresh_wake.waitTimeout(io, .{ .deadline = .{ .clock = .awake, .raw = .{ .nanoseconds = deadline } } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
        };
        if (self.refresh_stop.isSet()) return;

        // Arena for one cycle. smp_allocator is thread-safe.
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        if (clock.wallSecondsInt(self.clock_io) >= self.wake_at.load(.monotonic)) {
            self.bus.core.run(io, checkWakes, .{ self, arena.allocator() }) catch |err|
                std.log.warn("announcement wake check failed: {}", .{err});
        }
        const now = std.Io.Clock.awake.now(self.clock_io).nanoseconds;
        if (now < next_refresh) continue;
        next_refresh = now + interval;
        self.bus.core.run(io, refreshAll, .{ self, arena.allocator() });
    }
}

// --- Namespace constants ---

pub const ns_entries: [:0]const u8 = "announcements";
const ns_moonraker: [:0]const u8 = "moonraker";
const stored_feeds_key = "announcements.stored_feeds";

// --- Handlers ---

/// GET /server/announcements/list
pub fn handleList(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    const include_dismissed = (try webreq.optional(bool, params, "include_dismissed")) orelse true;
    const entries = try c.listEntries(alloc, include_dismissed);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "entries", .{ .array = entries });
    try obj.put(alloc, "feeds", try feedsJson(c, alloc));
    return .{ .object = obj };
}

fn feedsJson(c: *AnnouncementsCtx, alloc: std.mem.Allocator) !std.json.Value {
    var arr: std.json.Array = .init(alloc);
    for (try c.feedNames(alloc)) |f| try arr.append(.{ .string = f });
    return .{ .array = arr };
}

/// POST /server/announcements/update
/// Fetches the requested subscriptions (all when the param is absent).
/// Returns current entries and whether any were added/modified.
pub fn handleUpdate(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    const names = (try webreq.optionalList(alloc, params, "subscriptions")) orelse try c.feedNames(alloc);
    for (names) |name| if (!c.hasFeed(name)) return error.InvalidParams;

    const changed = try c.refreshFeeds(alloc, names);
    if (changed) c.notifyUpdate(alloc, true);

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "entries", .{ .array = try c.listEntries(alloc, true) });
    try obj.put(alloc, "modified", .{ .bool = changed });
    return .{ .object = obj };
}

/// POST /server/announcements/dismiss
pub fn handleDismiss(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    const entry_id = try webreq.required([]const u8, params, "entry_id");
    const wake_time = try webreq.optional(i64, params, "wake_time");

    // Unknown entry: Moonraker raises a plain ServerError (400).
    const index = try EntryIndex.load(c, alloc);
    const key = index.keys.get(entry_id) orelse return error.InvalidParams;
    var entry = (try c.store.getItem(alloc, ns_entries, key)) orelse return error.InvalidParams;
    if (entry != .object) return error.InvalidParams;

    var result: std.json.ObjectMap = .empty;
    try result.put(alloc, "entry_id", .{ .string = entry_id });
    if (boolMember(entry, "dismissed")) return .{ .object = result };

    try entry.object.put(alloc, "dismissed", .{ .bool = true });
    const cur_time = clock.wallSeconds(c.clock_io);
    try entry.object.put(alloc, "date_dismissed", .{ .float = cur_time });
    if (wake_time) |wt| {
        const wake = cur_time + @as(f64, @floatFromInt(wt));
        try entry.object.put(alloc, "dismiss_wake", .{ .float = wake });
        _ = c.wake_at.fetchMin(std.math.lossyCast(u32, @ceil(wake)), .monotonic);
        c.refresh_wake.set(c.clock_io);
    } else {
        try entry.object.put(alloc, "dismiss_wake", .null);
    }

    c.store.insertItem(alloc, ns_entries, key, entry) catch |err| {
        std.log.warn("failed to persist dismissed announcement '{s}': {}, dismiss state lost on restart", .{ key, err });
    };

    // Emit notify_announcement_dismissed (uses emitLocked — handler runs under Core lock).
    emitAnnouncementDismissed(c, alloc, entry_id);
    return .{ .object = result };
}

// --- Notification emission ---

/// Emit `notify_announcement_dismissed` for a single entry.
fn emitAnnouncementDismissed(ctx: *AnnouncementsCtx, alloc: std.mem.Allocator, entry_id: []const u8) void {
    _ = ctx.io orelse return;
    var inner: std.json.ObjectMap = .empty;
    inner.put(alloc, "entry_id", .{ .string = entry_id }) catch |err| {
        std.log.warn("announcement_dismissed notification for {s} dropped (params alloc failed: {s})", .{ entry_id, @errorName(err) });
        return;
    };
    var params: std.json.Array = .init(alloc);
    params.append(.{ .object = inner }) catch |err| {
        std.log.warn("announcement_dismissed notification for {s} dropped (params alloc failed: {s})", .{ entry_id, @errorName(err) });
        return;
    };
    ctx.queueNotification(notify.names.announcement_dismissed, .{ .array = params });
}

/// GET /server/announcements/feeds
pub fn handleListFeeds(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "feeds", try feedsJson(c, alloc));
    return .{ .object = obj };
}

/// POST /server/announcements/feed — add a new feed
pub fn handlePostFeed(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    // Normalize to lowercase (matches announcements.py `name.lower()`);
    // full Unicode mapping so non-ASCII names fold like Python's.
    const name = try unicode_case.lower(alloc, try webreq.required([]const u8, params, "name"));
    if (!validFeedName(name)) return error.InvalidParams;

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "feed", .{ .string = name });
    if (c.hasFeed(name)) {
        try obj.put(alloc, "action", .{ .string = "skipped" });
        return .{ .object = obj };
    }
    if (c.stored.items.len + c.configured.items.len >= max_feeds) return error.ServiceUnavailable;
    try appendOwned(c.gpa, &c.stored, name);
    try c.saveStoredFeeds(alloc);
    if (try c.refreshFeeds(alloc, &.{name})) c.notifyUpdate(alloc, true);
    try obj.put(alloc, "action", .{ .string = "added" });
    return .{ .object = obj };
}

/// DELETE /server/announcements/feed — remove a stored feed
pub fn handleDeleteFeed(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *AnnouncementsCtx = @ptrCast(@alignCast(ctx));
    const name = try unicode_case.lower(alloc, try webreq.required([]const u8, params, "name"));

    // Moonraker: "Feed '<name>' not stored" and "exists in the configuration,
    // cannot remove" are plain ServerErrors (400).
    const i = for (c.stored.items, 0..) |f, idx| {
        if (std.mem.eql(u8, f, name)) break idx;
    } else return error.InvalidParams;
    if (contains(c.configured.items, name)) return error.InvalidParams;

    c.gpa.free(c.stored.orderedRemove(i));
    if (c.local_mtimes.fetchRemove(name)) |removed| c.gpa.free(removed.key);
    try c.saveStoredFeeds(alloc);
    if (try pruneEntriesByFeed(c, alloc, name)) c.notifyUpdate(alloc, true);

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "feed", .{ .string = name });
    try obj.put(alloc, "action", .{ .string = "removed" });
    return .{ .object = obj };
}

/// Remove all entries belonging to a feed from the store. Returns true when
/// any entry was removed.
fn pruneEntriesByFeed(c: *AnnouncementsCtx, alloc: std.mem.Allocator, feed_name: []const u8) !bool {
    const ns_obj = try c.store.getNamespace(alloc, ns_entries);
    if (ns_obj != .object) return false;
    var removed = false;
    var it = ns_obj.object.iterator();
    while (it.next()) |kv| {
        const efeed = stringMember(kv.value_ptr.*, "feed") orelse continue;
        // feed_name is already Unicode-lowered; compare after lowering the
        // stored value the same way (ASCII eqlIgnoreCase misses "CAFÉ").
        const lowered = unicode_case.lower(alloc, efeed) catch continue;
        if (!std.mem.eql(u8, lowered, feed_name)) continue;
        _ = c.store.deleteItem(alloc, ns_entries, kv.key_ptr.*) catch |err| {
            std.log.warn("failed to remove announcement '{s}': {}", .{ kv.key_ptr.*, err });
            continue;
        };
        removed = true;
    }
    return removed;
}

// --- Registration ---
//
// Endpoint mapping (from announcements.py):
//   /server/announcements/list    GET       → "server.announcements.list"
//   /server/announcements/dismiss POST      → "server.announcements.dismiss"
//   /server/announcements/update  POST      → "server.announcements.update"
//   /server/announcements/feed    POST+DEL  → "server.announcements.post_feed"
//                                             "server.announcements.delete_feed"
//   /server/announcements/feeds   GET       → "server.announcements.feeds"

pub fn registerAnnouncements(reg: *Registry, ctx: *AnnouncementsCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(
        .{ .path = "/server/announcements/list", .methods = &.{.GET} },
        c,
        handleList,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/announcements/dismiss", .methods = &.{.POST} },
        c,
        handleDismiss,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/announcements/update", .methods = &.{.POST} },
        c,
        handleUpdate,
    );
    // POST + DELETE → multi-verb → post_feed / delete_feed
    // Both verbs use the same underlying dispatch that routes to the correct
    // per-operation handler.
    try reg.registerEndpoint(
        .{ .path = "/server/announcements/feed", .methods = &.{ .POST, .DELETE } },
        c,
        handleFeedDispatchMulti,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/announcements/feeds", .methods = &.{.GET} },
        c,
        handleListFeeds,
    );
}

/// Multi-verb dispatch for /server/announcements/feed.
/// Both HTTP and JSON-RPC transports inject `_method` into params
/// (HTTP calls `jsonrpc.requestParams` in `transport/http.zig`; JSON-RPC
/// does likewise in `jsonrpc.zig`)
/// so we can branch on the verb, matching Moonraker's `_handle_feed_request`
/// which checks `web_request.get_request_type()`.
fn handleFeedDispatchMulti(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const verb: []const u8 = switch (params) {
        .object => |o| if (o.get("_method")) |v| switch (v) {
            .string => |s| s,
            else => "POST",
        } else "POST",
        else => "POST",
    };
    if (std.mem.eql(u8, verb, "DELETE")) {
        return handleDeleteFeed(ctx, params, alloc);
    }
    return handlePostFeed(ctx, params, alloc);
}

// --- Tests ---

const testing = std.testing;

// ---- entryShouldWake ----

test "entryShouldWake: only dismissed entries past their wake time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { json: []const u8, now: f64, want: bool }{
        .{ .json = "{\"dismissed\":true,\"dismiss_wake\":100}", .now = 150, .want = true }, // past wake
        .{ .json = "{\"dismissed\":true,\"dismiss_wake\":100}", .now = 50, .want = false }, // before wake
        .{ .json = "{\"dismissed\":true,\"dismiss_wake\":100.0}", .now = 100, .want = true }, // exactly at wake
        .{ .json = "{\"dismissed\":true,\"dismiss_wake\":null}", .now = 1e12, .want = false }, // no wake → never
        .{ .json = "{\"dismissed\":false,\"dismiss_wake\":1}", .now = 1e12, .want = false }, // not dismissed
        .{ .json = "{}", .now = 1e12, .want = false },
    };
    for (cases) |c| {
        const v = (try std.json.parseFromSlice(std.json.Value, a, c.json, .{})).value;
        try testing.expectEqual(c.want, entryShouldWake(v, c.now));
    }
    // Non-object value.
    try testing.expectEqual(false, entryShouldWake(.{ .integer = 5 }, 1e12));
}

test "refreshDeadline: the earlier of the refresh and the wake, one second away at least" {
    const s = std.time.ns_per_s;
    try testing.expectEqual(@as(i96, 1800 * s), refreshDeadline(0, 1800 * s, 1000, no_wake));
    try testing.expectEqual(@as(i96, 65 * s), refreshDeadline(5 * s, 1800 * s, 1000, 1060));
    try testing.expectEqual(@as(i96, 1800 * s), refreshDeadline(0, 1800 * s, 1000, 9000));
    try testing.expectEqual(@as(i96, 6 * s), refreshDeadline(5 * s, 1800 * s, 1000, 1000));
    try testing.expectEqual(@as(i96, 6 * s), refreshDeadline(5 * s, 1800 * s, 1000, 1));
}

test "fuzz refreshDeadline: never past the refresh, never in a busy loop" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const now: i96 = smith.valueWithHash(u64, 0);
            const next = now + std.time.ns_per_s + smith.valueWithHash(u64, 1);
            const deadline = refreshDeadline(now, next, smith.valueWithHash(i64, 2), smith.valueWithHash(u32, 3));
            try testing.expect(deadline <= next);
            try testing.expect(deadline >= now + std.time.ns_per_s);
        }
    }.run, .{});
}

test "refresh worker wakes an entry dismissed while it waits for the next refresh" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: TestEnv = undefined;
    try env.init(a, io);
    defer env.deinit(io);
    try insertEntry(&env.mem, a, "000001", "{\"entry_id\":\"e1\",\"dismissed\":false,\"date\":100,\"feed\":\"moonraker\"}");
    env.ctx.refresh_thread = try io.concurrent(announcementsRefreshTimerThread, .{&env.ctx});
    // Let the worker reach its half-hour wait first.
    try io.sleep(.fromMilliseconds(50), .awake);
    _ = try env.core.run(io, handleDismiss, .{ @as(*anyopaque, &env.ctx), try mkParams(a, "{\"entry_id\":\"e1\",\"wake_time\":0}"), a });
    try testing.expect(env.ctx.wake_at.load(.monotonic) != no_wake);
    for (0..500) |_| {
        if (env.ctx.wake_at.load(.monotonic) == no_wake) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.TestUnexpectedResult;
    const stored = (try env.mem.dataStore().getItem(a, ns_entries, "000001")).?.object;
    try testing.expect(!stored.get("dismissed").?.bool);
}

test "fuzz entryShouldWake: arbitrary JSON never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [48]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const parsed = std.json.parseFromSlice(std.json.Value, a, &buf, .{}) catch return;
            _ = entryShouldWake(parsed.value, 1234.0);
        }
    }.run, .{});
}

// ---- In-memory store for tests ----

const MemStore = @import("../testutil/mem_store.zig").MemStore;

const NullCore = @import("../server/core.zig").Core;
const NullConns = @import("../server/connections.zig").Connections;

const mkParams = json_value.parseParams;

fn insertEntry(mem: *MemStore, alloc: std.mem.Allocator, key: []const u8, entry_json: []const u8) !void {
    const v = try std.json.parseFromSlice(std.json.Value, alloc, entry_json, .{});
    const ns = try mem.getOrCreateNs(ns_entries);
    try ns.data.put(mem.alloc, try mem.alloc.dupe(u8, key), v.value);
}

// --- Unit tests ---

test "handleListFeeds: returns built-in feeds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const result = try handleListFeeds(@ptrCast(&ctx), .null, a);
    const feeds = result.object.get("feeds").?.array;
    // Exact: empty store lists only the two built-ins. >=2 passed even if a
    // duplicate "moonraker" entry crept in (found_mr/found_kl below still pass).
    try testing.expectEqual(@as(usize, 2), feeds.items.len);
    var found_mr = false;
    var found_kl = false;
    for (feeds.items) |f| {
        if (std.mem.eql(u8, f.string, "moonraker")) found_mr = true;
        if (std.mem.eql(u8, f.string, "klipper")) found_kl = true;
    }
    try testing.expect(found_mr);
    try testing.expect(found_kl);
}

test "addSubscription: configured feed is listed and a missing development path skips fetch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    ctx.dev_mode = true;
    try ctx.addSubscription("Fluidd");
    try ctx.addSubscription("moonraker");
    const result = try handleListFeeds(@ptrCast(&ctx), .null, a);
    var found = false;
    for (result.object.get("feeds").?.array.items) |f| {
        if (std.mem.eql(u8, f.string, "fluidd")) found = true;
    }
    try testing.expect(found);
    try testing.expectEqual(@as(usize, 3), result.object.get("feeds").?.array.items.len);
    try testing.expect(!(try ctx.refreshFeeds(a, &.{"fluidd"})));
}

test "handleList: empty store returns empty entries and built-in feeds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const result = try handleList(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(usize, 0), result.object.get("entries").?.array.items.len);
    // Exact built-in count, as in handleListFeeds test above.
    try testing.expectEqual(@as(usize, 2), result.object.get("feeds").?.array.items.len);
}

test "handleList: unreadable store errors instead of reporting no entries" {
    const FailStore = struct {
        fn getItem(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key) ds.Error!?std.json.Value {
            return error.BackendError;
        }
        fn insertItem(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key, _: std.json.Value) ds.Error!void {
            return error.BackendError;
        }
        fn deleteItem(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key) ds.Error!std.json.Value {
            return error.BackendError;
        }
        fn listNamespaces(_: *anyopaque, _: std.mem.Allocator) ds.Error![][]const u8 {
            return error.BackendError;
        }
        fn getNamespace(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8) ds.Error!std.json.Value {
            return error.BackendError;
        }
        const vtable: ds.VTable = .{
            .getItem = getItem,
            .insertItem = insertItem,
            .updateItem = insertItem,
            .deleteItem = deleteItem,
            .listNamespaces = listNamespaces,
            .getNamespace = getNamespace,
        };
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var dummy: u8 = 0;
    var ctx = try AnnouncementsCtx.init(a, testing.io, .{ .ctx = @ptrCast(&dummy), .vtable = &FailStore.vtable }, &bus);
    defer ctx.deinit();

    try testing.expectError(error.BackendError, ctx.listEntries(a, true));
    try testing.expectError(error.BackendError, handleList(@ptrCast(&ctx), .null, a));
    ctx.io = testing.io;
    try testing.expectError(error.BackendError, checkWakes(&ctx, a));
}

test "handleList: include_dismissed=false filters dismissed entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertEntry(&mem, a, "000001",
        \\{"entry_id":"e1","dismissed":false,"date":100.0,"feed":"moonraker"}
    );
    try insertEntry(&mem, a, "000002",
        \\{"entry_id":"e2","dismissed":true,"date":200.0,"feed":"moonraker"}
    );

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"include_dismissed\":false}");
    const result = try handleList(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(usize, 1), result.object.get("entries").?.array.items.len);
}

test "prepareDownloads: an invalid stored name leaves the other feeds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    try mem.dataStore().insertItem(a, ns_moonraker, "announcements.klipper.etag", .{ .string = "tag" });
    var bus: NotifyBus = undefined;
    var ctx = try AnnouncementsCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    const downloads = try ctx.prepareDownloads(a, &.{ "moonraker", "../secret", "", "klipper" });
    try testing.expectEqual(@as(usize, 2), downloads.len);
    try testing.expect(downloads[0].etag == null);
    try testing.expectEqualStrings(MOONLIGHT_BASE_URL ++ "/assets/klipper.xml", downloads[1].url);
    try testing.expectEqualStrings("tag", downloads[1].etag.?);
}

test "fuzz prepareDownloads: every request stays below the feed directory" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var bus: NotifyBus = undefined;
            var ctx = try AnnouncementsCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
            defer ctx.deinit();
            var name: [12]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            const len = smith.valueRangeAtMostWithHash(u8, 0, name.len, 1);
            for (try ctx.prepareDownloads(arena.allocator(), &.{ name[0..len], "klipper" })) |download| {
                const rest = std.mem.cutPrefix(u8, download.url, MOONLIGHT_BASE_URL ++ "/assets/").?;
                try testing.expect(std.mem.findAny(u8, rest, "/?#\\") == null);
            }
        }
    }.run, .{});
}

test "feedUrl percent-encodes non-ASCII feed names" {
    const a = std.testing.allocator;
    const nfc = try feedUrl(a, "caf\u{e9}");
    defer a.free(nfc);
    try std.testing.expectEqualStrings(
        "https://arksine.github.io/moonlight/assets/caf%C3%A9.xml",
        nfc,
    );
    const nfd = try feedUrl(a, "cafe\u{301}");
    defer a.free(nfd);
    try std.testing.expectEqualStrings(
        "https://arksine.github.io/moonlight/assets/cafe%CC%81.xml",
        nfd,
    );
    const ascii = try feedUrl(a, "fluidd");
    defer a.free(ascii);
    try std.testing.expectEqualStrings(
        "https://arksine.github.io/moonlight/assets/fluidd.xml",
        ascii,
    );
    const emoji = try feedUrl(a, "\u{1f600}");
    defer a.free(emoji);
    try std.testing.expectEqualStrings(
        "https://arksine.github.io/moonlight/assets/%F0%9F%98%80.xml",
        emoji,
    );
}

test "handlePostFeed: adds new feed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"name\":\"myapp\"}");
    const result = try handlePostFeed(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("myapp", result.object.get("feed").?.string);
    try testing.expectEqualStrings("added", result.object.get("action").?.string);
    try testing.expect(ctx.hasFeed("myapp"));
    // URL/path-structure names are rejected, never stored or fetched.
    for ([_][]const u8{ "../../etc/passwd", "a/b", "x?admin=1", "x#frag", "a b", "a%2fb", "..", ".", "", "a\\b" }) |bad| {
        const bad_params = try mkParams(a, try std.fmt.allocPrint(a, "{{\"name\":\"{s}\"}}", .{bad}));
        try testing.expectError(error.InvalidParams, handlePostFeed(@ptrCast(&ctx), bad_params, a));
        try testing.expect(!validFeedName(bad));
    }
    try testing.expect(validFeedName("fluidd"));
    try testing.expect(validFeedName("my-app_2.0"));
    try testing.expect(validFeedName("caf\u{e9}"));
    try testing.expect(validFeedName("cafe\u{301}")); // NFD combining mark stays allowed
    try testing.expect(!validFeedName("evil\u{202e}name"));
    // Invisible format characters render as the bare name but are a
    // different identity/feed: rejected like bidi controls.
    try testing.expect(!validFeedName("fluidd\u{200b}")); // zero-width space
    try testing.expect(!validFeedName("fluidd\u{200d}")); // zero-width joiner
    try testing.expect(!validFeedName("fluidd\u{2060}")); // word joiner
    try testing.expect(!validFeedName("fluidd\u{fe0f}")); // variation selector
    try testing.expect(!validFeedName("fluidd\u{ad}")); // soft hyphen
}

test "handlePostFeed: stored feeds are capped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    const room = max_feeds - (ctx.stored.items.len + ctx.configured.items.len);
    for (0..room) |i| {
        const body = try a.print("{{\"name\":\"feed{d}\"}}", .{i});
        _ = try handlePostFeed(@ptrCast(&ctx), try mkParams(a, body), a);
    }
    try testing.expectError(error.ServiceUnavailable, handlePostFeed(@ptrCast(&ctx), try mkParams(a, "{\"name\":\"overflow\"}"), a));
}

test "handlePostFeed: duplicate feed returns skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"name\":\"moonraker\"}");
    const result = try handlePostFeed(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("skipped", result.object.get("action").?.string);
}

test "handleDeleteFeed: removes stored feed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // Add it first
    const p1 = try mkParams(a, "{\"name\":\"myclient\"}");
    _ = try handlePostFeed(@ptrCast(&ctx), p1, a);

    // Now delete
    const p2 = try mkParams(a, "{\"name\":\"myclient\"}");
    const result = try handleDeleteFeed(@ptrCast(&ctx), p2, a);
    try testing.expectEqualStrings("removed", result.object.get("action").?.string);
    try testing.expect(!ctx.hasFeed("myclient"));
}

test "handlePostFeed/DeleteFeed: non-ASCII feed names fold like Python lower()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // Python "CAF\u{c9}".lower() == "caf\u{e9}"; ASCII-only folding left the
    // accented letter unfolded, so the same feed under two spellings diverged.
    const p1 = try mkParams(a, "{\"name\":\"CAF\u{c9}\"}");
    const added = try handlePostFeed(@ptrCast(&ctx), p1, a);
    try testing.expectEqualStrings("caf\u{e9}", added.object.get("feed").?.string);
    try testing.expectEqualStrings("added", added.object.get("action").?.string);
    const p2 = try mkParams(a, "{\"name\":\"caf\u{e9}\"}");
    const skipped = try handlePostFeed(@ptrCast(&ctx), p2, a);
    try testing.expectEqualStrings("skipped", skipped.object.get("action").?.string);
    const p3 = try mkParams(a, "{\"name\":\"CAF\u{c9}\"}");
    const removed = try handleDeleteFeed(@ptrCast(&ctx), p3, a);
    try testing.expectEqualStrings("removed", removed.object.get("action").?.string);
    try testing.expect(!ctx.hasFeed("caf\u{e9}"));
}

test "handleDeleteFeed: builtin feed → InvalidParams (not a stored feed)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"name\":\"moonraker\"}");
    try testing.expectError(error.InvalidParams, handleDeleteFeed(@ptrCast(&ctx), p, a));
}

test "handleDismiss: marks entry dismissed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertEntry(&mem, a, "000001",
        \\{"entry_id":"e1","dismissed":false,"date":100.0,"feed":"moonraker"}
    );

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"entry_id\":\"e1\"}");
    const result = try handleDismiss(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("e1", result.object.get("entry_id").?.string);
}

test "handleDismiss: unknown entry_id → InvalidParams (Moonraker 400)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"entry_id\":\"nope\"}");
    try testing.expectError(error.InvalidParams, handleDismiss(@ptrCast(&ctx), p, a));
}

test "handleUpdate: returns entries and modified=false" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const result = try handleUpdate(@ptrCast(&ctx), .null, a);
    // No feeds configured and nothing stored: entries is an empty array, not
    // merely present (a null/garbage value would break JSON-RPC clients).
    try testing.expectEqual(@as(usize, 0), result.object.get("entries").?.array.items.len);
    try testing.expectEqual(false, result.object.get("modified").?.bool);
}

test "registerAnnouncements: wires expected routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(alloc, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    try registerAnnouncements(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/announcements/list") != null);
    try testing.expect(reg.lookup(.POST, "/server/announcements/dismiss") != null);
    try testing.expect(reg.lookup(.POST, "/server/announcements/update") != null);
    try testing.expect(reg.lookup(.POST, "/server/announcements/feed") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/announcements/feed") != null);
    try testing.expect(reg.lookup(.GET, "/server/announcements/feeds") != null);

    try testing.expect(d.methods.get("server.announcements.list") != null);
    try testing.expect(d.methods.get("server.announcements.dismiss") != null);
    try testing.expect(d.methods.get("server.announcements.update") != null);
    try testing.expect(d.methods.get("server.announcements.post_feed") != null);
    try testing.expect(d.methods.get("server.announcements.delete_feed") != null);
    try testing.expect(d.methods.get("server.announcements.feeds") != null);
}

// --- Background refresh timer tests ---

test "deinit: without a refresh worker it still marks the context stopped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    ctx.deinit();
    try testing.expect(ctx.refresh_thread == null);
    try testing.expect(ctx.refresh_stop.isSet());
}

test "deinit: sets refresh_stop and nulls io" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(std.heap.smp_allocator, std.testing.io, mem.dataStore(), &bus);
    ctx.io = io;

    ctx.refresh_thread = io.concurrent(announcementsRefreshTimerThread, .{&ctx}) catch null;

    // deinit must set the stop flag, null io, and join the thread.
    ctx.deinit();
    try testing.expect(ctx.refresh_thread == null);
    try testing.expect(ctx.io == null);
    try testing.expect(ctx.refresh_stop.isSet());
}

test "announcementsRefreshTimerThread: returns at once when stopped or without io, doing no work" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var mem = MemStore.init(a);
    defer mem.deinit();
    // A dismissed entry that is already due: a worker iteration would wake it.
    try insertEntry(&mem, a, "000001",
        \\{"entry_id":"due","dismissed":true,"date":1.0,"dismiss_wake":1.0}
    );
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    try testing.expectEqual(@as(u32, 1), ctx.wake_at.load(.monotonic));

    const start = std.Io.Clock.Timestamp.now(io, .awake);
    // No io: returns before the first wait.
    announcementsRefreshTimerThread(&ctx);
    // Stopped: returns before the first iteration.
    ctx.io = io;
    ctx.refresh_stop.set(io);
    announcementsRefreshTimerThread(&ctx);
    ctx.io = null;
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 900);
    const entry = (try mem.dataStore().getItem(a, ns_entries, "000001")).?;
    try testing.expect(entry.object.get("dismissed").?.bool);
}

// --- Fuzz tests ---

test "fuzz handleList: never panics on arbitrary params" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"include_dismissed\":true}",
                "{\"include_dismissed\":false}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleList(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handlePostFeed: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"name\":\"moonraker\"}",
                "{\"name\":\"newapp\"}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handlePostFeed(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleDismiss: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"entry_id\":\"e1\"}",
                "{\"entry_id\":\"e1\",\"wake_time\":3600}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleDismiss(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleListFeeds: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const result = try handleListFeeds(@ptrCast(&ctx), .null, a);
            try testing.expectEqual(@as(usize, 2), result.object.get("feeds").?.array.items.len);
        }
    }.run, .{});
}

test "fuzz handleDeleteFeed: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"name\":\"klipper\"}",
                "{\"name\":\"custom\"}",
                "{\"name\":\"nonexistent\"}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleDeleteFeed(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleUpdate: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"subscriptions\":[\"klipper\"]}",
                "{\"subscriptions\":[\"klipper\",\"moonraker\"]}",
                "{\"subscriptions\":[]}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleUpdate(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "handleFeedDispatchMulti: POST dispatches to post_feed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const params = try std.json.parseFromSlice(std.json.Value, a,
        \\{"name":"newfeed","_method":"POST"}
    , .{});
    const result = try handleFeedDispatchMulti(@ptrCast(&ctx), params.value, a);
    try testing.expectEqualStrings("newfeed", result.object.get("feed").?.string);
    try testing.expectEqualStrings("added", result.object.get("action").?.string);
}

test "handleFeedDispatchMulti: DELETE dispatches to delete_feed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // First add a feed via POST
    const p1 = try std.json.parseFromSlice(std.json.Value, a,
        \\{"name":"to_delete","_method":"POST"}
    , .{});
    _ = try handleFeedDispatchMulti(@ptrCast(&ctx), p1.value, a);

    // Then delete it via DELETE
    const p2 = try std.json.parseFromSlice(std.json.Value, a,
        \\{"name":"to_delete","_method":"DELETE"}
    , .{});
    const result = try handleFeedDispatchMulti(@ptrCast(&ctx), p2.value, a);
    try testing.expectEqualStrings("to_delete", result.object.get("feed").?.string);
    try testing.expectEqualStrings("removed", result.object.get("action").?.string);
}

test "handleFeedDispatchMulti: missing _method defaults to POST" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const params = try std.json.parseFromSlice(std.json.Value, a,
        \\{"name":"defaulttest"}
    , .{});
    const result = try handleFeedDispatchMulti(@ptrCast(&ctx), params.value, a);
    try testing.expectEqualStrings("defaulttest", result.object.get("feed").?.string);
    try testing.expectEqualStrings("added", result.object.get("action").?.string);
}

test "fuzz handleFeedDispatchMulti: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"method\":\"list\"}",
                "{\"method\":\"update\"}",
                "{\"method\":\"dismiss\"}",
                "{\"method\":\"feeds\"}",
                "{\"method\":\"post_feed\"}",
                "{\"method\":\"delete_feed\"}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleFeedDispatchMulti(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}
// --- Feed refresh, notification payloads and wake timers ---

/// A store, a bus with one recorded connection, and a context with io wired
/// and Moonlight fetches off. Initialise in place: members point at each other.
const TestEnv = struct {
    mem: MemStore,
    core: NullCore = .init(),
    conns: NullConns,
    bus: NotifyBus,
    ctx: AnnouncementsCtx,
    frames: std.ArrayList([]const u8) = .empty,
    arena: std.mem.Allocator,

    fn init(self: *TestEnv, arena: std.mem.Allocator, io: std.Io) !void {
        self.* = .{ .mem = .init(arena), .conns = undefined, .bus = undefined, .ctx = undefined, .arena = arena };
        self.conns = .init(arena, &self.core);
        self.bus = .init(&self.core, &self.conns);
        const conn = try self.conns.add(io, false);
        self.conns.attachWriter(io, conn, self, record);
        self.ctx = try .init(arena, std.testing.io, self.mem.dataStore(), &self.bus);
        self.ctx.io = io;
        self.ctx.dev_mode = true;
    }

    fn deinit(self: *TestEnv, io: std.Io) void {
        self.ctx.deinit();
        self.conns.deinit(io);
        self.mem.deinit();
    }

    fn record(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *TestEnv = @ptrCast(@alignCast(ctx));
        try self.frames.append(self.arena, try self.arena.dupe(u8, bytes));
    }

    /// `params` of the only recorded frame, after checking its method.
    fn onlyParams(self: *TestEnv, method: []const u8) !std.json.Array {
        self.ctx.dispatchNotifications(std.math.maxInt(i96));
        try testing.expectEqual(@as(usize, 1), self.frames.items.len);
        const frame = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, self.frames.items[0], .{});
        try testing.expectEqualStrings(method, frame.object.get("method").?.string);
        const params = frame.object.get("params").?.array;
        try testing.expectEqual(@as(usize, 1), params.items.len);
        return params;
    }
};

const feed_xml =
    \\<rss><channel><title>Moonraker</title>
    \\<item><guid>moonraker/2024/a</guid><title>A &amp; B</title><pubDate>Mon, 15 Jan 2024 12:00 GMT</pubDate><category>high</category></item>
    \\<item><guid>moonraker/2024/b</guid><title>B</title><pubDate>whenever</pubDate></item>
    \\</channel></rss>
;

test "applyFeed: stores items, dates bad pubDates now, prunes by channel title" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    // A stale entry under the channel prefix and an unrelated one.
    try insertEntry(&env.mem, a, "000010",
        \\{"entry_id":"moonraker/2023/old","dismissed":false,"date":1.0,"feed":"moonraker"}
    );
    try insertEntry(&env.mem, a, "000011",
        \\{"entry_id":"klipper/2023/x","dismissed":false,"date":1.0,"feed":"klipper"}
    );
    try env.ctx.scanEntries();

    var index = try EntryIndex.load(&env.ctx, a);
    const before = clock.wallSeconds(std.testing.io);
    try testing.expect(try env.ctx.applyFeed(a, &index, "moonraker", feed_xml));

    const ns = (try env.mem.dataStore().getNamespace(a, ns_entries)).object;
    try testing.expectEqual(@as(usize, 3), ns.count());
    try testing.expect(ns.get("000010") == null); // pruned
    try testing.expect(ns.get("000011") != null); // other prefix kept
    const first = ns.get("000012").?.object;
    try testing.expectEqualStrings("moonraker/2024/a", first.get("entry_id").?.string);
    try testing.expectEqualStrings("A & B", first.get("title").?.string);
    try testing.expectEqualStrings("high", first.get("priority").?.string);
    try testing.expectEqual(@as(f64, 1705320000), first.get("date").?.float);
    try testing.expect(first.get("url").? == .null);
    try testing.expect(ns.get("000013").?.object.get("date").?.float >= before);

    // A second pass adds nothing and prunes nothing.
    try testing.expect(!try env.ctx.applyFeed(a, &index, "moonraker", feed_xml));
    // An empty channel prunes every entry under its title.
    try testing.expect(try env.ctx.applyFeed(a, &index, "moonraker", "<rss><channel><title>MoonRaker</title></channel></rss>"));
    try testing.expectEqual(@as(usize, 1), (try env.mem.dataStore().getNamespace(a, ns_entries)).object.count());
}

test "applyFeed: without a channel title the prefix is the first two guid segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    try insertEntry(&env.mem, a, "000001",
        \\{"entry_id":"fluidd/x/old","dismissed":false,"date":1.0,"feed":"fluidd"}
    );
    try insertEntry(&env.mem, a, "000002",
        \\{"entry_id":"fluidd/y/other","dismissed":false,"date":1.0,"feed":"fluidd"}
    );
    var index = try EntryIndex.load(&env.ctx, a);
    try testing.expect(try env.ctx.applyFeed(a, &index, "fluidd", "<rss><channel><item><guid>fluidd/x/new</guid></item></channel></rss>"));
    const ns = (try env.mem.dataStore().getNamespace(a, ns_entries)).object;
    try testing.expect(ns.get("000001") == null);
    try testing.expect(ns.get("000002") != null);
}

test "applyFeed: entries over max_entries are pruned oldest dismissed first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < max_entries + 5) : (i += 1) {
        const key = try std.fmt.bufPrint(&buf, "{X:0>6}", .{i});
        const body = try std.fmt.allocPrint(a, "{{\"entry_id\":\"old/{d}\",\"dismissed\":{},\"date\":{d}.0,\"feed\":\"other\"}}", .{ i, i < 5, i });
        try insertEntry(&env.mem, a, try a.dupe(u8, key), body);
    }
    try env.ctx.scanEntries();
    var index = try EntryIndex.load(&env.ctx, a);
    try testing.expectEqual(@as(usize, max_entries + 5), index.keys.count());
    try testing.expect(try env.ctx.applyFeed(a, &index, "moonraker", feed_xml));
    const ns = (try env.mem.dataStore().getNamespace(a, ns_entries)).object;
    try testing.expect(ns.count() <= max_entries);
    try testing.expectEqual(ns.count(), index.keys.count());
    try testing.expect(ns.get("000000") == null);
    try testing.expect(ns.get("000007") != null); // excess is 7: 5 dismissed + 2 oldest live evicted
}

test "fuzz applyFeed: arbitrary feed bodies never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(std.testing.io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
            defer ctx.deinit();

            var buf: [160]u8 = undefined;
            const prefix = "<rss><channel><item><guid>a/b/";
            @memcpy(buf[0..prefix.len], prefix);
            smith.bytesWithHash(buf[prefix.len..], 0);
            const len = smith.valueRangeAtMostWithHash(u8, 0, buf.len, 1);
            var index = try EntryIndex.load(&ctx, a);
            _ = ctx.applyFeed(a, &index, "f", buf[0..len]) catch {};
            _ = ctx.applyFeed(a, &index, "f", buf[0..len]) catch {};
        }
    }.run, .{});
}

test "notifyUpdate: params is [{entries: [...]}]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    try insertEntry(&env.mem, a, "000001",
        \\{"entry_id":"e1","dismissed":false,"date":100.0,"feed":"moonraker"}
    );
    env.ctx.notifyUpdate(a, true);
    const params = try env.onlyParams(notify.names.announcement_update);
    const entries = params.items[0].object.get("entries").?.array;
    try testing.expectEqual(@as(usize, 1), entries.items.len);
    try testing.expectEqualStrings("e1", entries.items[0].object.get("entry_id").?.string);
}

test "dev_mode reads local RSS once per modification and delays the handler notification" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: TestEnv = undefined;
    try env.init(a, testing.io);
    defer env.deinit(testing.io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    env.ctx.data_path = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.createDirPath(testing.io, "development/announcements");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "development/announcements/moonraker.xml", .data = feed_xml });
    const result = try handleUpdate(&env.ctx, .null, a);
    try testing.expect(result.object.get("modified").?.bool);
    try testing.expectEqual(@as(usize, 2), result.object.get("entries").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), env.frames.items.len);
    try testing.expectEqual(@as(usize, 1), env.ctx.pending.items.len);
    const due = env.ctx.pending.items[0].deadline;
    env.ctx.dispatchNotifications(due - 1);
    try testing.expectEqual(@as(usize, 0), env.frames.items.len);
    env.ctx.dispatchNotifications(due);
    _ = try env.onlyParams(notify.names.announcement_update);
    const unchanged = try handleUpdate(&env.ctx, .null, a);
    try testing.expect(!unchanged.object.get("modified").?.bool);
    try testing.expectEqual(@as(usize, 0), env.ctx.pending.items.len);
    try testing.expect(env.ctx.local_mtimes.contains("moonraker"));
    const previous_mtime = env.ctx.local_mtimes.get("moonraker").?;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "development/announcements/moonraker.xml", .data = "<rss><channel><title>Moonraker</title><item><guid>moonraker/2024/c</guid><title>C</title></item></channel></rss>" });
    var modified_file = try tmp.dir.openFile(testing.io, "development/announcements/moonraker.xml", .{});
    defer modified_file.close(testing.io);
    try modified_file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = previous_mtime + std.time.ns_per_s } } });
    const modified = try handleUpdate(&env.ctx, .null, a);
    try testing.expect(modified.object.get("modified").?.bool);
    const entries = modified.object.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("moonraker/2024/c", entries[0].object.get("entry_id").?.string);

    // The local reader must not attempt HTTP when a development file is absent.
    try env.ctx.addSubscription("missing");
    try testing.expect(!(try env.ctx.refreshFeeds(a, &.{"missing"})));
}

test "refreshLocalFeeds honors a declared latin-1 XML encoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: TestEnv = undefined;
    try env.init(a, testing.io);
    defer env.deinit(testing.io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    env.ctx.data_path = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.createDirPath(testing.io, "development/announcements");
    const latin1_xml = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><rss><channel><title>Caf\xe9</title><item><guid>moonraker/2024/a</guid><title>L\xe9on</title></item></channel></rss>";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "development/announcements/moonraker.xml", .data = latin1_xml });
    const result = try handleUpdate(&env.ctx, .null, a);
    try testing.expect(result.object.get("modified").?.bool);
    const entries = result.object.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("L\u{e9}on", entries[0].object.get("title").?.string);
}

test "refreshLocalFeeds closes each feed file during the loop, not at exit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: TestEnv = undefined;
    try env.init(a, testing.io);
    defer env.deinit(testing.io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    env.ctx.data_path = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.createDirPath(testing.io, "development/announcements");
    try env.ctx.addSubscription("klipper");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "development/announcements/moonraker.xml", .data = feed_xml });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "development/announcements/klipper.xml", .data = feed_xml });
    var fd_dir = try std.Io.Dir.cwd().openDir(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer fd_dir.close(testing.io);
    var count_before: usize = 0;
    {
        var it = fd_dir.iterate();
        while (try it.next(testing.io)) |_| count_before += 1;
    }
    _ = try handleUpdate(&env.ctx, .null, a);
    var count_after: usize = 0;
    {
        var it = fd_dir.iterate();
        while (try it.next(testing.io)) |_| count_after += 1;
    }
    try testing.expectEqual(count_before, count_after);
}

test "delayed announcement callbacks own request data until the 50 ms deadline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: TestEnv = undefined;
    try env.init(a, testing.io);
    defer env.deinit(testing.io);
    try insertEntry(&env.mem, a, "000001", "{\"entry_id\":\"e1\",\"dismissed\":false,\"date\":100,\"feed\":\"moonraker\"}");
    const before = std.Io.Clock.awake.now(testing.io).nanoseconds;
    {
        var request = std.heap.ArenaAllocator.init(testing.allocator);
        defer request.deinit();
        const params = try mkParams(request.allocator(), "{\"entry_id\":\"e1\"}");
        const response = try handleDismiss(&env.ctx, params, request.allocator());
        try testing.expectEqualStrings("e1", response.object.get("entry_id").?.string);
        try testing.expectEqual(@as(usize, 0), env.frames.items.len);
    }
    const deadline = env.ctx.pending.items[0].deadline;
    try testing.expect(deadline >= before + notification_delay_ns);
    env.ctx.dispatchNotifications(deadline - 1);
    try testing.expectEqual(@as(usize, 0), env.frames.items.len);
    env.ctx.dispatchNotifications(deadline);
    const params = try env.onlyParams(notify.names.announcement_dismissed);
    try testing.expectEqualStrings("e1", params.items[0].object.get("entry_id").?.string);
}

test "fuzz delayed announcement callbacks preserve payloads and drain in order" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var env: TestEnv = undefined;
            try env.init(arena.allocator(), testing.io);
            defer env.deinit(testing.io);
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (bytes) |byte| {
                var request = std.heap.ArenaAllocator.init(testing.allocator);
                defer request.deinit();
                const id = try request.allocator().print("e{d}", .{byte});
                emitAnnouncementDismissed(&env.ctx, request.allocator(), id);
            }
            try testing.expectEqual(bytes.len, env.ctx.pending.items.len);
            env.ctx.dispatchNotifications(std.math.maxInt(i96));
            try testing.expectEqual(bytes.len, env.frames.items.len);
            try testing.expectEqual(@as(usize, 0), env.ctx.pending.items.len);
            for (bytes, env.frames.items) |byte, frame| {
                const expected = try arena.allocator().print("e{d}", .{byte});
                const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), frame, .{});
                try testing.expectEqualStrings(expected, parsed.object.get("params").?.array.items[0].object.get("entry_id").?.string);
            }
        }
    }.run, .{});
}

test "announcement workers are opt-in, deliver delayed callbacks and join before teardown" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(io, ":memory:");
    defer db.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    const Recorder = struct {
        io: std.Io,
        done: std.Io.Event = .unset,
        arrived: i96 = 0,
        bytes: [1024]u8 = undefined,
        len: usize = 0,
        fn write(raw: *anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (bytes.len > self.bytes.len) return error.FrameTooLarge;
            @memcpy(self.bytes[0..bytes.len], bytes);
            self.len = bytes.len;
            self.arrived = std.Io.Clock.awake.now(self.io).nanoseconds;
            self.done.set(self.io);
        }
    };
    var recorder = Recorder{ .io = io };
    conns.attachWriter(io, try conns.add(io, false), &recorder, Recorder.write);
    const before = std.Io.Clock.awake.now(io).nanoseconds;
    {
        var ctx = try AnnouncementsCtx.init(alloc, io, db.dataStore(), &bus);
        defer ctx.deinit();
        try testing.expectError(error.IoNotSet, ctx.startWorkers());
        ctx.setIo(io);
        try testing.expect(ctx.refresh_thread == null and ctx.notification_thread == null);
        try ctx.startWorkers();
        {
            var request = std.heap.ArenaAllocator.init(alloc);
            defer request.deinit();
            core.run(io, emitAnnouncementDismissed, .{ &ctx, request.allocator(), @as([]const u8, "owned-entry") });
        }
        try testing.expect(sleep.untilStopped(io, .fromSeconds(2), &recorder.done));
    }
    try testing.expect(recorder.arrived >= before + notification_delay_ns);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const frame = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), recorder.bytes[0..recorder.len], .{});
    try testing.expectEqualStrings("owned-entry", frame.object.get("params").?.array.items[0].object.get("entry_id").?.string);
}

test "handleDismiss: emits [{entry_id}] and schedules the wake" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    try insertEntry(&env.mem, a, "000001",
        \\{"entry_id":"e1","dismissed":false,"date":100.0,"feed":"moonraker"}
    );
    try testing.expectEqual(no_wake, env.ctx.wake_at.load(.monotonic));
    _ = try handleDismiss(@ptrCast(&env.ctx), try mkParams(a, "{\"entry_id\":\"e1\",\"wake_time\":60}"), a);
    const params = try env.onlyParams(notify.names.announcement_dismissed);
    try testing.expectEqualStrings("e1", params.items[0].object.get("entry_id").?.string);
    const now = clock.wallSecondsInt(std.testing.io);
    const wake = env.ctx.wake_at.load(.monotonic);
    try testing.expect(wake >= now + 59 and wake <= now + 62);
    const stored = (try env.mem.dataStore().getItem(a, ns_entries, "000001")).?.object;
    try testing.expect(stored.get("dismissed").?.bool);
}

test "checkWakes: wakes due entries, emits [{entry_id}], recomputes wake_at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    try insertEntry(&env.mem, a, "000001",
        \\{"entry_id":"due","dismissed":true,"date":1.0,"date_dismissed":1.0,"dismiss_wake":2.5,"feed":"moonraker"}
    );
    try insertEntry(&env.mem, a, "000002",
        \\{"entry_id":"later","dismissed":true,"date":1.0,"date_dismissed":1.0,"dismiss_wake":9e15,"feed":"moonraker"}
    );
    try env.ctx.scanEntries();
    try testing.expectEqual(@as(u32, 3), env.ctx.wake_at.load(.monotonic));

    try checkWakes(&env.ctx, a);
    const params = try env.onlyParams(notify.names.announcement_wake);
    try testing.expectEqualStrings("due", params.items[0].object.get("entry_id").?.string);
    const woken = (try env.mem.dataStore().getItem(a, ns_entries, "000001")).?.object;
    try testing.expect(!woken.get("dismissed").?.bool);
    try testing.expect(woken.get("dismiss_wake").? == .null);
    // Wake times past 2106 saturate to `no_wake`.
    try testing.expectEqual(no_wake, env.ctx.wake_at.load(.monotonic));
}

test "fuzz earliestWake: any wake time, including NaN and infinities, never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var bits: [8]u8 = undefined;
            smith.bytesWithHash(&bits, 0);
            const wake: f64 = @bitCast(bits);
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "dismissed", .{ .bool = true });
            try entry.put(a, "dismiss_wake", .{ .float = wake });
            var entries: std.json.ObjectMap = .empty;
            try entries.put(a, "000001", .{ .object = entry });
            const earliest = earliestWake(entries);
            if (wake <= 0 or std.math.isNan(wake)) try testing.expect(earliest <= 0);
            if (std.math.isNan(wake)) {
                try testing.expect(entryShouldWake(.{ .object = entry }, 0));
            }
        }
    }.run, .{});
}

test "scanEntries: a maximal hex key neither overflows nor blocks new keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    try insertEntry(&mem, a, "FFFFFFFFFFFFFFFF",
        \\{"entry_id":"max","dismissed":false,"date":1.0}
    );
    try insertEntry(&mem, a, "FFFFFFF",
        \\{"entry_id":"big","dismissed":false,"date":1.0}
    );
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try AnnouncementsCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    try testing.expectEqual(@as(u64, 0x10000000), ctx.next_key);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("10000000", ctx.nextKeyStr(&buf));
    ctx.next_key = std.math.maxInt(u64);
    try testing.expectEqualStrings("FFFFFFFFFFFFFFFF", ctx.nextKeyStr(&buf));
}

test "Download.fetch: a stalled server is cancelled after the timeout" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Listening but never accepting: connect succeeds, no response arrives.
    var ip = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const url = try arena.allocator().print("http://127.0.0.1:{d}/assets/f.xml", .{server.socket.address.getPort()});

    var d: Download = .{ .name = "f", .url = url };
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    d.fetch(arena.allocator(), io, .fromMilliseconds(200));
    try testing.expect(d.response == null);
    try testing.expect(start.untilNow(io).raw.toMilliseconds() < 5000);
}

test "feeds: stored feeds persist under moonraker and configured feeds cannot be deleted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());
    try env.ctx.addSubscription("Fluidd");

    _ = try handlePostFeed(@ptrCast(&env.ctx), try mkParams(a, "{\"name\":\"MyApp\"}"), a);
    _ = try handlePostFeed(@ptrCast(&env.ctx), try mkParams(a, "{\"name\":\"fluidd\"}"), a);
    const stored = (try env.mem.dataStore().getItem(a, "moonraker", stored_feeds_key)).?.array;
    try testing.expectEqual(@as(usize, 1), stored.items.len);
    try testing.expectEqualStrings("myapp", stored.items[0].string);

    const feeds = (try handleListFeeds(@ptrCast(&env.ctx), .null, a)).object.get("feeds").?.array;
    try testing.expectEqual(@as(usize, 4), feeds.items.len);
    try testing.expectEqualStrings("fluidd", feeds.items[2].string);
    try testing.expectEqualStrings("myapp", feeds.items[3].string);

    // Configured and unknown names are not stored feeds.
    for ([_][]const u8{ "{\"name\":\"fluidd\"}", "{\"name\":\"klipper\"}", "{\"name\":\"nope\"}" }) |p|
        try testing.expectError(error.InvalidParams, handleDeleteFeed(@ptrCast(&env.ctx), try mkParams(a, p), a));

    // Deleting a stored feed prunes its entries and notifies.
    try insertEntry(&env.mem, a, "000001",
        \\{"entry_id":"myapp/1","dismissed":false,"date":1.0,"feed":"myapp"}
    );
    _ = try handleDeleteFeed(@ptrCast(&env.ctx), try mkParams(a, "{\"name\":\"myapp\"}"), a);
    const params = try env.onlyParams(notify.names.announcement_update);
    try testing.expectEqual(@as(usize, 0), params.items[0].object.get("entries").?.array.items.len);
    try testing.expectEqual(@as(usize, 0), (try env.mem.dataStore().getItem(a, "moonraker", stored_feeds_key)).?.array.items.len);

    // A restart reloads the stored list.
    _ = try handlePostFeed(@ptrCast(&env.ctx), try mkParams(a, "{\"name\":\"other\"}"), a);
    var reloaded = try AnnouncementsCtx.init(a, std.testing.io, env.mem.dataStore(), &env.bus);
    defer reloaded.deinit();
    try testing.expect(reloaded.hasFeed("other"));
}

test "handleUpdate: explicit empty list, comma-separated names and unknown names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var env: TestEnv = undefined;
    try env.init(a, threaded.io());
    defer env.deinit(threaded.io());

    const result = try handleUpdate(@ptrCast(&env.ctx), try mkParams(a, "{\"subscriptions\":[]}"), a);
    try testing.expect(!result.object.get("modified").?.bool);
    try testing.expectError(error.InvalidParams, handleUpdate(@ptrCast(&env.ctx), try mkParams(a, "{\"subscriptions\":[\"nope\"]}"), a));
    // Moonraker get_list: a string is a comma-separated list.
    const csv = try handleUpdate(@ptrCast(&env.ctx), try mkParams(a, "{\"subscriptions\":\"klipper, moonraker\"}"), a);
    try testing.expect(!csv.object.get("modified").?.bool);
    try testing.expectError(error.InvalidParams, handleUpdate(@ptrCast(&env.ctx), try mkParams(a, "{\"subscriptions\":\"klipper,nope\"}"), a));
    try testing.expectError(error.InvalidParams, handleUpdate(@ptrCast(&env.ctx), try mkParams(a, "{\"subscriptions\":1}"), a));
    try testing.expectEqual(@as(usize, 0), env.frames.items.len);
}

test "announcement refresh stops before starting another feed download" {
    const Fake = struct {
        ctx: *AnnouncementsCtx,
        attempts: usize = 0,
        stop_after: usize = 1,

        fn launch(raw: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) std.Io.ConcurrentError!*std.Io.AnyFuture {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.attempts += 1;
            if (self.attempts == self.stop_after) self.ctx.refresh_stop = .is_set;
            return error.ConcurrencyUnavailable;
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var env: TestEnv = undefined;
    try env.init(arena.allocator(), testing.io);
    defer env.deinit(testing.io);
    var fake: Fake = .{ .ctx = &env.ctx };
    var vtable = std.Io.failing.vtable.*;
    vtable.concurrent = Fake.launch;
    env.ctx.io = .{ .userdata = &fake, .vtable = &vtable };
    env.ctx.dev_mode = false;
    for (0..4) |stop_after| {
        fake.attempts = 0;
        fake.stop_after = stop_after;
        env.ctx.refresh_stop = if (stop_after == 0) .is_set else .unset;
        const result = try env.core.run(testing.io, handleUpdate, .{ @as(*anyopaque, &env.ctx), std.json.Value.null, arena.allocator() });
        try testing.expectEqual(@min(stop_after, AnnouncementsCtx.builtin_feeds.len), fake.attempts);
        try testing.expect(!result.object.get("modified").?.bool);
    }
    // A name stored without the current check is skipped, not a stop.
    for ([_][]const u8{ "../secret", "extra" }) |name| try appendOwned(env.ctx.gpa, &env.ctx.stored, name);
    fake.attempts = 0;
    fake.stop_after = 0;
    env.ctx.refresh_stop = .unset;
    _ = try env.core.run(testing.io, handleUpdate, .{ @as(*anyopaque, &env.ctx), std.json.Value.null, arena.allocator() });
    try testing.expectEqual(AnnouncementsCtx.builtin_feeds.len + 1, fake.attempts);
}
