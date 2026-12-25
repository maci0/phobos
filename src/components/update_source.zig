//! Update source model and config parsing: Source/SourceType, the
//! Moonraker default source set, and sourcesFromConfig.
//!
//! Separate from update_manager.zig so that update_net.zig (release download
//! and install) can take a Source without importing the manager, and the
//! manager can import update_net without a cycle. update_manager
//! re-exports these names; external callers may still use
//! update_manager.Source etc.

const std = @import("std");
const config_helper = @import("../config/confighelper.zig");
const ServerInfo = @import("../server/methods.zig").ServerInfo;
const testing = std.testing;

/// Shared by persistent-file validation here and archive handling in
/// update_net.zig (which re-exports it).
pub fn validRelative(path: []const u8) bool {
    if (path.len == 0 or std.Io.Dir.path.isAbsolute(path) or std.mem.findAny(u8, path, "\\\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".git")) return false;
    return true;
}

/// The kind of an update source, controlling which status shape it emits.
pub const SourceType = enum {
    git_repo,
    system,
    web,
    zip,

    /// The kind for a config string (`type:` in `[update_manager <name>]`), null
    /// if unknown. `system` is a valid kind (the built-in source); client
    /// sections naming it are kept as system-type sources, not dropped.
    pub fn parse(s: []const u8) ?SourceType {
        return std.meta.stringToEnum(SourceType, s);
    }

    /// Moonraker `configured_type` string for this kind.
    pub fn name(self: SourceType) []const u8 {
        return @tagName(self);
    }
};

/// A configured update source. The default set is `moonraker`, `klipper` and
/// `system`. `enable_system_updates: false` leaves out `system`, and a section
/// with a bad option removes its built-in source. `client` sources come from
/// `[update_manager <name>]` sections.
pub const Source = struct {
    /// The key under `version_info` (e.g. "moonraker", "klipper", "system").
    name: []const u8,
    type: SourceType,
    /// Repo owner (git/web sources). Empty for system.
    owner: []const u8 = "?",
    /// Repo name (git/web sources). Empty for system.
    repo_name: []const u8 = "?",
    /// Tracked branch (git sources).
    branch: []const u8 = "master",
    /// Filesystem path to the git working directory. Empty string means the
    /// repo is not present on this host. When it is set and io is available,
    /// buildGitStatus runs real git commands to populate version/hash/branch.
    repo_path: []const u8 = "",
    /// Python requirements file. When set, a git update also runs
    /// `pip install -r <path>` (Moonraker `_update_python_requirements`).
    requirements: []const u8 = "",
    /// Moonraker `channel` (`dev` / `stable`). Empty means the type default.
    channel: []const u8 = "",
    /// Explicit git remote. Empty means `https://github.com/<owner>/<repo>.git`.
    origin: []const u8 = "",
    /// Versions used when the repo is not on disk. Empty keeps the "?" default.
    pinned_version: []const u8 = "",
    pinned_remote_version: []const u8 = "",
    pinned_hash: []const u8 = "",
    pinned_remote_hash: []const u8 = "",
    pinned_behind: i64 = 0,
    pinned_repo_detected: bool = false,
    /// Git commit (8 or more hex digits) updates do not go past. Empty follows
    /// `channel`.
    pinned_commit: []const u8 = "",
    managed_services: []const []const u8 = &.{},
    persistent_files: []const []const u8 = &.{},
    /// Moonraker `report_anomalies`: false leaves `anomalies` empty.
    report_anomalies: bool = true,
    /// Whether this source is a git repository eligible for recover/rollback.
    pub fn isGit(self: Source) bool {
        return self.type == .git_repo;
    }

    /// A git source without a path, Moonraker's `BaseDeploy`: its status is
    /// empty, an update does nothing, recover and rollback are refused.
    pub fn undetected(self: Source) bool {
        return self.isGit() and self.repo_path.len == 0;
    }

    /// Whether a git source follows release tags instead of its branch.
    pub fn tracksTags(self: Source) bool {
        return std.mem.eql(u8, self.channel, "stable") or std.mem.eql(u8, self.channel, "beta");
    }
};

/// The default source set Moonraker creates: system (package), moonraker and
/// klipper (git repos). Mirrors UpdateManager.__init__.
pub const default_sources = [_]Source{
    .{ .name = "system", .type = .system, .owner = "", .repo_name = "" },
    .{ .name = "moonraker", .type = .git_repo, .owner = "Arksine", .repo_name = "moonraker", .branch = "master", .managed_services = &.{"moonraker"} },
    .{ .name = "klipper", .type = .git_repo, .owner = "Klipper3d", .repo_name = "klipper", .branch = "master", .managed_services = &.{"klipper"} },
};

/// `url` without the user info of an http(s) authority, which can hold an
/// access token. `arena` owns a changed result; an unchanged one is `url`.
pub fn withoutCredentials(arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    if (!std.ascii.startsWithIgnoreCase(url, "http")) return url;
    const start = (std.mem.find(u8, url, "://") orelse return url) + 3;
    const end = std.mem.findScalarPos(u8, url, start, '/') orelse url.len;
    const at = std.mem.findScalarLast(u8, url[start..end], '@') orelse return url;
    return arena.print("{s}{s}", .{ url[0..start], url[start + at + 1 ..] });
}

/// Whether two remote URLs name one repository to Moonraker: equal without
/// case and without a trailing `.git`.
pub fn sameRemote(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.cutSuffix(u8, a, ".git") orelse a, std.mem.cutSuffix(u8, b, ".git") orelse b);
}

/// Owner and repository of a git remote on any host. As in Moonraker, only an
/// HTTP URL names an owner; "?" stands for what is not known. Slices borrow
/// `remote`.
pub fn remoteOwnerRepo(remote: []const u8) struct { owner: []const u8, repo: []const u8 } {
    var owner: []const u8 = "?";
    var repo: []const u8 = "";
    if (std.mem.cutPrefix(u8, remote, "https://") orelse std.mem.cutPrefix(u8, remote, "http://")) |address| {
        var segments = std.mem.splitScalar(u8, address, '/');
        _ = segments.first();
        owner = segments.next() orelse "";
        repo = segments.next() orelse "";
    } else {
        const path = std.mem.trimEnd(u8, remote, "/");
        repo = path[if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else path.len..];
    }
    repo = std.mem.cutSuffix(u8, repo, ".git") orelse repo;
    if (owner.len == 0 or repo.len == 0) return .{ .owner = "?", .repo = "?" };
    return .{ .owner = owner, .repo = repo };
}

/// Moonraker's updater set: `system` only when `enable_system_updates` is true
/// (default true), plus moonraker, klipper, and each `[update_manager <name>]`.
/// A section with a bad option is reported to `info`, and no source of its name
/// is left: a built-in one would lack the refused pin or channel.
/// `arena` owns the result and every config string in it; the caller frees
/// them together by freeing the arena (nothing is freed individually, so an
/// error part-way leaks nothing beyond the arena). Default sources keep their
/// static strings.
pub fn sourcesFromConfig(arena: std.mem.Allocator, cfg: *const config_helper.ConfigParser, info: ?*ServerInfo) ![]Source {
    var list: std.ArrayList(Source) = .empty;
    const system_on = try booleanOption(cfg, "update_manager", "enable_system_updates", true);
    if (system_on) try list.append(arena, default_sources[0]);
    try list.appendSlice(arena, default_sources[1..]);

    for (try cfg.sectionNames(arena)) |sect| {
        const rest = std.mem.cutPrefix(u8, sect, "update_manager ") orelse continue;
        // Moonraker still accepts `[update_manager client <name>]`.
        const name = std.mem.cutPrefix(u8, rest, "client ") orelse rest;
        if (name.len == 0) continue;
        const known = for (list.items, 0..) |source, index| {
            if (std.mem.eql(u8, source.name, name)) break index;
        } else null;
        const source = clientSource(arena, cfg, sect, name, known != null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (known) |index| _ = list.orderedRemove(index);
            ServerInfo.skipSection(info, cfg, sect, err);
            continue;
        };
        if (known != null) {
            ServerInfo.warn(info, "[{s}] ignored: update source '{s}' already added", .{ sect, name });
            continue;
        }
        if ((source.type == .web or source.type == .zip) and std.mem.eql(u8, source.channel, "dev"))
            ServerInfo.warn(info, "[{s}] option 'channel': this type has no dev channel, stable is used", .{sect});
        try list.append(arena, source);
    }
    return list.items;
}

fn booleanOption(cfg: *const config_helper.ConfigParser, sect: []const u8, option: []const u8, default: bool) !bool {
    return cfg.getBoolean(sect, option) catch |err| if (err == error.NoOption) default else return err;
}

/// The source of `[update_manager <name>]`, in `arena`. A section for a
/// `known` source needs no path.
fn clientSource(arena: std.mem.Allocator, cfg: *const config_helper.ConfigParser, sect: []const u8, name: []const u8, known: bool) !Source {
    const stype = SourceType.parse(cfg.get(sect, "type") orelse "git_repo") orelse return cfg.reject("type", error.InvalidSourceType);
    const repo = std.mem.trim(u8, cfg.get(sect, "repo") orelse "", " \t\r\n/");
    const origin = cfg.get(sect, "origin") orelse "";
    var owner: []const u8 = "?";
    var repo_name: []const u8 = "?";
    if (std.mem.findScalar(u8, repo, '/')) |slash| {
        owner = repo[0..slash];
        repo_name = repo[slash + 1 ..];
    } else if (stype == .git_repo) {
        const parsed = remoteOwnerRepo(origin);
        owner = parsed.owner;
        repo_name = parsed.repo;
    }
    const channel = if (cfg.get(sect, "channel")) |text| channel: {
        for ([_][]const u8{ "stable", "beta", "dev" }) |word| if (std.mem.eql(u8, text, word)) break :channel word;
        return cfg.reject("channel", error.InvalidChannel);
    } else if (stype == .git_repo) "dev" else "stable";
    const pinned_commit = cfg.get(sect, "pinned_commit") orelse "";
    if (stype == .git_repo and pinned_commit.len > 0) {
        if (pinned_commit.len < 8) return cfg.reject("pinned_commit", error.InvalidPinnedCommit);
        for (pinned_commit) |c| if (!std.ascii.isHex(c)) return cfg.reject("pinned_commit", error.InvalidPinnedCommit);
    }
    const report_anomalies = try booleanOption(cfg, sect, "report_anomalies", true);
    var services: std.ArrayList([]const u8) = .empty;
    var persistent: std.ArrayList([]const u8) = .empty;
    if (cfg.get(sect, "persistent_files")) |raw| {
        // One path per line. Commas also separate; spaces belong to a path.
        var paths = std.mem.tokenizeAny(u8, raw, ",\n");
        while (paths.next()) |line| {
            const file = std.mem.trim(u8, std.mem.trim(u8, line, " \t\r"), "/");
            if (file.len == 0) continue;
            if (!validRelative(file) or std.mem.eql(u8, file, ".version") or std.mem.eql(u8, file, "release_info.json")) return cfg.reject("persistent_files", error.InvalidPersistentFile);
            try persistent.append(arena, try arena.dupe(u8, file));
        }
    }
    if (stype != .web) {
        if (cfg.get(sect, "managed_services")) |raw| {
            var names_iter = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
            while (names_iter.next()) |service| {
                if (!std.mem.eql(u8, service, name) and !std.mem.eql(u8, service, "klipper") and !std.mem.eql(u8, service, "moonraker")) return cfg.reject("managed_services", error.InvalidManagedService);
                try services.append(arena, try arena.dupe(u8, service));
            }
        } else if (try booleanOption(cfg, sect, "is_system_service", true) and @import("machine.zig").isServiceAllowed(name)) {
            try services.append(arena, try arena.dupe(u8, name));
        }
    }
    const path = cfg.get(sect, "path") orelse "";
    if (path.len == 0 and stype != .system and !known) return cfg.reject("path", error.NoOption);
    return .{
        .name = try arena.dupe(u8, name),
        .type = stype,
        .owner = try arena.dupe(u8, owner),
        .repo_name = try arena.dupe(u8, repo_name),
        .branch = try arena.dupe(u8, cfg.get(sect, "primary_branch") orelse if (stype == .git_repo) "master" else ""),
        .repo_path = try arena.dupe(u8, path),
        .requirements = try arena.dupe(u8, cfg.get(sect, "requirements") orelse ""),
        .channel = channel,
        .pinned_commit = try arena.dupe(u8, pinned_commit),
        .origin = try arena.dupe(u8, origin),
        .managed_services = try services.toOwnedSlice(arena),
        .persistent_files = try persistent.toOwnedSlice(arena),
        .report_anomalies = report_anomalies,
    };
}

test "withoutCredentials drops http user info and keeps other URLs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("https://github.com/o/r.git", try withoutCredentials(a, "https://user:t@ken@github.com/o/r.git"));
    for ([_][]const u8{ "https://github.com/o/r@v1", "git@github.com:o/r.git", "ssh://git@host/r", "/srv/a@b", "http", "" }) |url|
        try testing.expectEqualStrings(url, try withoutCredentials(a, url));
}

test "only a git source without a path is undetected" {
    for (std.enums.values(SourceType)) |kind| for ([_][]const u8{ "", "/srv/klipper" }) |path| {
        const src: Source = .{ .name = "klipper", .type = kind, .owner = "", .repo_name = "", .repo_path = path };
        try testing.expectEqual(kind == .git_repo and path.len == 0, src.undetected());
    };
}

test "sameRemote ignores case and .git" {
    try testing.expect(sameRemote("https://GitHub.com/O/r.git", "https://github.com/o/R"));
    try testing.expect(!sameRemote("https://github.com/o/r", "https://github.com/fork/r"));
}

test "fuzz withoutCredentials removes the user info and nothing else" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var secret: [16]u8 = undefined;
            smith.bytesWithHash(&secret, 0);
            std.mem.replaceScalar(u8, &secret, '/', '@');
            const clean = "https://host/path@x";
            const url = try a.print("https://{s}@host/path@x", .{secret});
            try testing.expectEqualStrings(clean, try withoutCredentials(a, url));
            try testing.expect(sameRemote(clean, clean ++ ".git"));
            const rest = try withoutCredentials(a, &secret);
            try testing.expect(std.mem.endsWith(u8, &secret, rest[@min(rest.len, "https://".len)..]));
        }
    }.run, .{});
}

test "sourcesFromConfig: forge-x clients and system updates off" {
    const alloc = std.testing.allocator;
    const body =
        \\[update_manager]
        \\enable_system_updates: False
        \\
        \\[update_manager forge-x]
        \\type: git_repo
        \\channel: dev
        \\path: /no/such/forge-x
        \\origin: https://github.com/DrA1ex/ff5m.git
        \\primary_branch: 1.4.2
        \\
        \\[update_manager fluidd]
        \\type: web
        \\repo: fluidd-core/fluidd
        \\path: /no/such/fluidd
        \\
        \\[update_manager guppyscreen]
        \\type: zip
        \\channel: stable
        \\repo: DrA1ex/guppyscreen
        \\path: /no/such/guppy
        \\
    ;
    var cfg = config_helper.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString(body);
    var sources_arena = std.heap.ArenaAllocator.init(alloc);
    defer sources_arena.deinit();
    const sources = try sourcesFromConfig(sources_arena.allocator(), &cfg, null);
    // Sources must not borrow the parser's strings.
    cfg.deinit();
    cfg = config_helper.ConfigParser.init(alloc);

    var saw_system = false;
    var forge: ?Source = null;
    var fluidd: ?Source = null;
    var guppy: ?Source = null;
    for (sources) |s| {
        if (std.mem.eql(u8, s.name, "system")) saw_system = true;
        if (std.mem.eql(u8, s.name, "forge-x")) forge = s;
        if (std.mem.eql(u8, s.name, "fluidd")) fluidd = s;
        if (std.mem.eql(u8, s.name, "guppyscreen")) guppy = s;
    }
    try std.testing.expect(!saw_system);
    try std.testing.expectEqualStrings("DrA1ex", forge.?.owner);
    try std.testing.expectEqualStrings("ff5m", forge.?.repo_name);
    try std.testing.expectEqualStrings("1.4.2", forge.?.branch);
    try std.testing.expectEqualStrings("dev", forge.?.channel);
    try std.testing.expectEqualStrings("https://github.com/DrA1ex/ff5m.git", forge.?.origin);
    try std.testing.expect(fluidd.?.type == .web);
    try std.testing.expectEqualStrings("fluidd-core", fluidd.?.owner);
    try std.testing.expect(guppy.?.type == .zip);
    try std.testing.expectEqualStrings("stable", guppy.?.channel);

    // Status-shape coverage lives in update_manager tests (handleStatus).

}

test "source persistent files retain relative names and reject reserved paths" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager client]\ntype: zip\npath: /srv/client\npersistent_files: settings/theme, local.json\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
    const paths = sources[sources.len - 1].persistent_files;
    try testing.expectEqual(@as(usize, 2), paths.len);
    try testing.expectEqualStrings("settings/theme", paths[0]);
    try testing.expectEqualStrings("local.json", paths[1]);
    for ([_][]const u8{ ".version", "release_info.json", "../escape", ".git/config" }) |path| {
        cfg.deinit();
        cfg = config_helper.ConfigParser.init(testing.allocator);
        const body = try arena.allocator().print("[update_manager client]\ntype: zip\npath: /srv/client\npersistent_files: {s}\n", .{path});
        try cfg.parseString(body);
        try testing.expectError(error.InvalidPersistentFile, clientSource(arena.allocator(), &cfg, "update_manager client", "client", false));
    }
}

test "sourcesFromConfig rejects malformed system-update booleans instead of defaulting on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager client]\ntype: git_repo\npath: /srv/client\nis_system_service: maybe\n");
    try testing.expectError(error.InvalidValue, clientSource(alloc, &cfg, "update_manager client", "client", false));
    try cfg.parseString("[update_manager]\nenable_system_updates: maybe\n");
    try testing.expectError(error.InvalidValue, sourcesFromConfig(alloc, &cfg, null));
}

test "sourcesFromConfig accepts Moonraker's client section, repo and persistent file spellings" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager client ui]\ntype: web\npath: /srv/ui\nrepo: /owner/ui/\npersistent_files:\n  my themes/\n  /config.json\nreport_anomalies: false\n\n[update_manager ui]\ntype: web\nrepo: other/ui\n\n[update_manager system]\ntype: web\nrepo: other/system\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
    try testing.expectEqual(default_sources.len + 1, sources.len);
    const ui = sources[sources.len - 1];
    try testing.expectEqualStrings("ui", ui.name);
    try testing.expectEqualStrings("owner", ui.owner);
    try testing.expectEqualStrings("ui", ui.repo_name);
    try testing.expectEqual(2, ui.persistent_files.len);
    try testing.expect(!ui.report_anomalies);
    try testing.expectEqualStrings("my themes", ui.persistent_files[0]);
    try testing.expectEqualStrings("config.json", ui.persistent_files[1]);
}

test "sourcesFromConfig reads channel and pinned_commit and rejects a malformed pin" {
    for ([_]struct { pin: []const u8, valid: bool }{
        .{ .pin = "0123abcdEF", .valid = true },
        .{ .pin = "0123abc", .valid = false },
        .{ .pin = "--upload-pack=x", .valid = false },
        .{ .pin = "v1.2.3-rc1", .valid = false },
    }) |case| {
        var cfg = config_helper.ConfigParser.init(testing.allocator);
        defer cfg.deinit();
        var buffer: [160]u8 = undefined;
        try cfg.parseString(try std.mem.print(&buffer, "[update_manager plugin]\ntype: git_repo\npath: /tmp/plugin\norigin: https://github.com/o/r\nchannel: beta\npinned_commit: {s}\n", .{case.pin}));
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
        if (!case.valid) {
            try testing.expectError(error.InvalidPinnedCommit, clientSource(arena.allocator(), &cfg, "update_manager plugin", "plugin", false));
            try testing.expectEqual(default_sources.len, sources.len);
            continue;
        }
        const plugin = sources[sources.len - 1];
        try testing.expectEqualStrings(case.pin, plugin.pinned_commit);
        try testing.expect(plugin.tracksTags());
    }
}

test "remoteOwnerRepo takes only the owner and repository segments" {
    const cases = [_][3][]const u8{
        .{ "https://github.com/Arksine/moonraker.git", "Arksine", "moonraker" },
        .{ "https://github.com/Arksine/moonraker/", "Arksine", "moonraker" },
        .{ "https://github.com/Arksine/moonraker.git/", "Arksine", "moonraker" },
        .{ "https://github.com/Arksine/moonraker/tree/master", "Arksine", "moonraker" },
        .{ "https://github.com//moonraker", "?", "?" },
        .{ "https://github.com/Arksine/.git", "?", "?" },
        .{ "https://github.com/Arksine", "?", "?" },
        .{ "https://example.com/Arksine/moonraker", "Arksine", "moonraker" },
        .{ "http://192.168.1.5:3000/Arksine/moonraker.git", "Arksine", "moonraker" },
        .{ "https://example.com", "?", "?" },
        .{ "git@github.com:Arksine/moonraker.git", "?", "moonraker" },
        .{ "ssh://git@github.com/Arksine/moonraker", "?", "moonraker" },
        .{ "/srv/git/moonraker/", "?", "moonraker" },
        .{ "moonraker", "?", "?" },
        .{ "/", "?", "?" },
        .{ "", "?", "?" },
    };
    for (cases) |case| {
        const parsed = remoteOwnerRepo(case[0]);
        try testing.expectEqualStrings(case[1], parsed.owner);
        try testing.expectEqualStrings(case[2], parsed.repo);
    }
}

test "fuzz remoteOwnerRepo returns non-empty segments without a separator" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var buffer: [64]u8 = undefined;
            smith.bytesWithHash(&buffer, 0);
            const markers = [_][]const u8{ "https://github.com/", "http://host/", "git@host:", "" };
            const marker = markers[buffer[buffer.len - 1] % markers.len];
            @memcpy(buffer[0..marker.len], marker);
            const parsed = remoteOwnerRepo(&buffer);
            inline for (.{ parsed.owner, parsed.repo }) |segment| {
                try testing.expect(segment.len != 0);
                try testing.expect(std.mem.findScalar(u8, segment, '/') == null);
            }
        }
    }.run, .{});
}

test "SourceType parse/name round-trip covers every variant" {
    inline for (std.meta.tags(SourceType)) |tag| {
        try testing.expectEqual(tag, SourceType.parse(tag.name()).?);
        try testing.expectEqualStrings(@tagName(tag), tag.name());
    }
    try testing.expectEqual(null, SourceType.parse("bogus"));
    try testing.expectEqual(null, SourceType.parse(""));
    try testing.expectEqual(SourceType.system, SourceType.parse("system").?);
}

test "a rejected section leaves no source of its name" {
    for ([_][]const u8{ "system", "moonraker", "klipper", "ui" }) |name| {
        for ([_][2][]const u8{ .{ "type", "bogus" }, .{ "pinned_commit", "main" }, .{ "channel", "nightly" }, .{ "report_anomalies", "maybe" } }) |bad| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var cfg = config_helper.ConfigParser.init(a);
            var slot: ?[]const u8 = null;
            cfg.rejected = &slot;
            try cfg.parseString(try a.print("[update_manager {s}]\npath: /srv/x\n{s}: {s}\n[update_manager last]\npath: /srv/last\n", .{ name, bad[0], bad[1] }));
            var info: ServerInfo = .{ .arena = a };
            const sources = try sourcesFromConfig(a, &cfg, &info);
            for (sources) |source| try testing.expect(!std.mem.eql(u8, source.name, name));
            try testing.expectEqualStrings("last", sources[sources.len - 1].name);
            // The warning names the option, not its value.
            try testing.expectEqual(@as(usize, 1), info.warnings.len);
            try testing.expect(std.mem.startsWith(u8, info.warnings[0], try a.print("[update_manager {s}] not loaded: option '{s}': ", .{ name, bad[0] })));
            try testing.expect(std.mem.find(u8, info.warnings[0], bad[1]) == null);
        }
    }
}

test "sourcesFromConfig leaves out a client without a path and keeps the next one" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager a]\ntype: git_repo\n\n[update_manager b]\ntype: web\nrepo: o/b\n\n[update_manager c]\ntype: zip\nrepo: o/c\npath: /srv/c\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
    try testing.expectEqual(default_sources.len + 1, sources.len);
    try testing.expectEqualStrings("c", sources[sources.len - 1].name);
}

test "sourcesFromConfig keeps type: system client sections" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager pkg]\ntype: system\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
    var found: ?Source = null;
    for (sources) |s| if (std.mem.eql(u8, s.name, "pkg")) {
        found = s;
    };
    try testing.expect(found != null);
    try testing.expectEqual(SourceType.system, found.?.type);
}

test "sourcesFromConfig parses requirements into the Source field pip reads" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[update_manager moonraker2]\ntype: git_repo\npath: /srv/moonraker\nrequirements: scripts/moonraker-requirements.txt\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg, null);
    var found: ?Source = null;
    for (sources) |s| if (std.mem.eql(u8, s.name, "moonraker2")) {
        found = s;
    };
    try testing.expect(found != null);
    try testing.expectEqualStrings("scripts/moonraker-requirements.txt", found.?.requirements);
}

test "fuzz SourceType parse: round-trips tag names, rejects others" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (SourceType.parse(&buf)) |tag| try testing.expectEqualStrings(&buf, tag.name());
        }
    }.run, .{});
}

test "fuzz validRelative: accepted paths are normalized relative paths" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alphabet = "abcXYZ09._-/\\\x00";
            var buf: [128]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u8, 0, @intCast(buf.len), 0);
            for (buf[0..len], 0..) |*byte, i| {
                byte.* = alphabet[smith.valueRangeAtMostWithHash(u8, 0, @intCast(alphabet.len - 1), @intCast(i + 1))];
            }
            const path = buf[0..len];
            if (!validRelative(path)) return;
            try testing.expect(path.len > 0);
            try testing.expect(!std.Io.Dir.path.isAbsolute(path));
            try testing.expect(std.mem.findScalar(u8, path, 0) == null);
            try testing.expect(std.mem.findScalar(u8, path, '\\') == null);
            var parts = std.mem.splitScalar(u8, path, '/');
            while (parts.next()) |part| {
                try testing.expect(part.len > 0);
                try testing.expect(!std.mem.eql(u8, part, "."));
                try testing.expect(!std.mem.eql(u8, part, ".."));
                try testing.expect(!std.mem.eql(u8, part, ".git"));
            }
            try testing.expect(validRelative(path));
        }
    }.run, .{});
}

test "fuzz sourcesFromConfig: arbitrary sections never crash and keep invariants" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alloc = testing.allocator;
            const fragments = [_][]const u8{
                "git_repo",                          "web",                 "zip",                          "system",            "moonraker",      "klipper",
                "../escape",                         ".git/config",         ".version",                     "release_info.json", "settings/theme", "local.json",
                "a/b",                               "a//b",                "./x",                          "/abs",              "a\\b",           "owner/repo",
                "https://github.com/Owner/Repo.git", "https://github.com/", "https://github.com/OnlyOwner", "dev",               "stable",         "master",
                "",                                  " ",                   ",",                            "x y",               "x\x00y",         "0123abcdEF",
            };
            var storage: [1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&storage);
            const names = [_][]const u8{ "fuzzclient", "klipper", "client moonraker" };
            try writer.print("[update_manager {s}]\npath: /srv/client\ntype: {s}\nrepo: {s}\norigin: {s}\npersistent_files: {s}\nmanaged_services: {s}\nchannel: {s}\nprimary_branch: {s}\npinned_commit: {s}\n", .{
                names[smith.valueRangeAtMostWithHash(u8, 0, names.len - 1, 10)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 0)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 1)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 2)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 3)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 4)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 5)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 6)],
                fragments[smith.valueRangeAtMostWithHash(u8, 0, @intCast(fragments.len - 1), 9)],
            });
            const random = smith.value(bool);
            const body: []const u8 = if (random) blk: {
                smith.bytesWithHash(&storage, 7);
                const len = smith.valueRangeAtMostWithHash(u16, 0, @intCast(storage.len), 8);
                break :blk storage[0..len];
            } else writer.buffered();
            var cfg = config_helper.ConfigParser.init(alloc);
            defer cfg.deinit();
            cfg.parseString(body) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return,
            };
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const sources = sourcesFromConfig(arena.allocator(), &cfg, null) catch |err| switch (err) {
                error.InvalidValue => return, // enable_system_updates
                else => return err,
            };
            // One section can remove one of the three built-in sources.
            if (!random) try testing.expect(sources.len >= default_sources.len - 1);
            for (sources) |source| {
                const built_in = for (default_sources) |known| {
                    if (std.mem.eql(u8, known.name, source.name)) break true;
                } else false;
                try testing.expect(built_in or source.type == .system or source.repo_path.len > 0);
            }
            for (sources) |source| {
                if (source.isGit()) for (source.pinned_commit) |ch| try testing.expect(std.ascii.isHex(ch));
                for (source.persistent_files) |file| {
                    try testing.expect(validRelative(file));
                    try testing.expect(!std.mem.eql(u8, file, ".version"));
                    try testing.expect(!std.mem.eql(u8, file, "release_info.json"));
                }
                for (source.managed_services) |service| {
                    try testing.expect(std.mem.eql(u8, service, source.name) or std.mem.eql(u8, service, "klipper") or std.mem.eql(u8, service, "moonraker"));
                }
            }
            cfg.deinit();
            cfg = config_helper.ConfigParser.init(alloc);
            for (sources) |source| {
                try testing.expect(source.name.len > 0);
                _ = std.mem.find(u8, source.owner, "\x00");
                _ = std.mem.find(u8, source.repo_name, "\x00");
            }
        }
    }.run, .{});
}
