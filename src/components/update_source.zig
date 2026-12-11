//! Update source model and config parsing: Source/SourceType, the
//! Moonraker default source set, and sourcesFromConfig.
//!
//! Split out of update_manager.zig so update_net.zig (release download /
//! install) can take a Source without importing the manager, and the
//! manager can import update_net without a cycle. update_manager
//! re-exports these names; external callers may still use
//! update_manager.Source etc.

const std = @import("std");
const config_helper = @import("../config/confighelper.zig");
const testing = std.testing;

/// Shared by persistent-file validation here and archive handling in
/// update_net.zig (which re-exports it).
pub fn validRelative(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.findAny(u8, path, "\\\x00") != null) return false;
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
};

/// A configured update source. The `moonraker`, `klipper` and `system` sources
/// are always present; `client` sources come from `[update_manager <name>]`
/// config sections (none in the phobos spine, but the shape supports them).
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
    /// repo is not present on this host. When non-empty AND io is available,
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
    /// Commit `rollback` resets to. Empty means rollback is not performed.
    rollback_ref: []const u8 = "",
    managed_services: []const []const u8 = &.{},
    persistent_files: []const []const u8 = &.{},
    /// Whether this source is a git repository eligible for recover/rollback.
    pub fn isGit(self: Source) bool {
        return self.type == .git_repo;
    }
};

/// The default source set Moonraker creates: system (package), moonraker and
/// klipper (git repos). Mirrors UpdateManager.__init__.
pub const default_sources = [_]Source{
    .{ .name = "system", .type = .system, .owner = "", .repo_name = "" },
    .{ .name = "moonraker", .type = .git_repo, .owner = "Arksine", .repo_name = "moonraker", .branch = "master", .managed_services = &.{"moonraker"} },
    .{ .name = "klipper", .type = .git_repo, .owner = "Klipper3d", .repo_name = "klipper", .branch = "master", .managed_services = &.{"klipper"} },
};

/// `github.com/<owner>/<repo>` from an origin URL. Slices borrow `origin`.
fn githubOwnerRepo(origin: []const u8) struct { owner: []const u8, repo: []const u8 } {
    const marker = "github.com/";
    const at = std.mem.find(u8, origin, marker) orelse return .{ .owner = "?", .repo = "?" };
    var rest = origin[at + marker.len ..];
    if (std.mem.endsWith(u8, rest, ".git")) rest = rest[0 .. rest.len - 4];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return .{ .owner = "?", .repo = "?" };
    if (slash + 1 >= rest.len) return .{ .owner = "?", .repo = "?" };
    return .{ .owner = rest[0..slash], .repo = rest[slash + 1 ..] };
}

/// Moonraker's updater set: `system` only when `enable_system_updates` is true
/// (default true), plus moonraker, klipper, and each `[update_manager <name>]`.
/// `arena` owns the result and every config string in it; the caller frees
/// them together by freeing the arena (nothing is freed individually, so an
/// error part-way leaks nothing beyond the arena). Default sources keep their
/// static strings.
pub fn sourcesFromConfig(arena: std.mem.Allocator, cfg: *const config_helper.ConfigParser) ![]Source {
    var list: std.ArrayList(Source) = .empty;
    const system_on = cfg.getBoolean("update_manager", "enable_system_updates") catch true;
    if (system_on) try list.append(arena, default_sources[0]);
    try list.appendSlice(arena, default_sources[1..]);

    const names = cfg.sectionNames(arena) catch return list.items;
    const prefix = "update_manager ";
    for (names) |sect| {
        if (!std.mem.startsWith(u8, sect, prefix)) continue;
        const name = sect[prefix.len..];
        if (name.len == 0) continue;
        if (std.mem.eql(u8, name, "moonraker") or std.mem.eql(u8, name, "klipper")) continue;
        const typ_raw = cfg.get(sect, "type") orelse "git_repo";
        const stype: SourceType = if (std.mem.eql(u8, typ_raw, "web"))
            .web
        else if (std.mem.eql(u8, typ_raw, "zip"))
            .zip
        else if (std.mem.eql(u8, typ_raw, "git_repo"))
            .git_repo
        else
            continue;
        const repo = cfg.get(sect, "repo") orelse "";
        const origin = cfg.get(sect, "origin") orelse "";
        var owner: []const u8 = "?";
        var repo_name: []const u8 = "?";
        if (std.mem.findScalar(u8, repo, '/')) |slash| {
            owner = repo[0..slash];
            repo_name = repo[slash + 1 ..];
        } else if (origin.len > 0) {
            const parsed = githubOwnerRepo(origin);
            owner = parsed.owner;
            repo_name = parsed.repo;
        }
        const branch = cfg.get(sect, "primary_branch") orelse if (stype == .git_repo) "master" else "";
        const channel = cfg.get(sect, "channel") orelse if (stype == .git_repo) "dev" else "stable";
        const path = cfg.get(sect, "path") orelse "";
        var services: std.ArrayList([]const u8) = .empty;
        var persistent: std.ArrayList([]const u8) = .empty;
        if (cfg.get(sect, "persistent_files")) |raw| {
            var paths = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
            while (paths.next()) |file| {
                if (!validRelative(file) or std.mem.eql(u8, file, ".version") or std.mem.eql(u8, file, "release_info.json")) return error.InvalidPersistentFile;
                try persistent.append(arena, try arena.dupe(u8, file));
            }
        }
        if (stype != .web) {
            if (cfg.get(sect, "managed_services")) |raw| {
                var names_iter = std.mem.tokenizeAny(u8, raw, ", \t\r\n");
                while (names_iter.next()) |service| {
                    if (!std.mem.eql(u8, service, name) and !std.mem.eql(u8, service, "klipper") and !std.mem.eql(u8, service, "moonraker")) return error.InvalidManagedService;
                    try services.append(arena, try arena.dupe(u8, service));
                }
            } else if ((cfg.getBoolean(sect, "is_system_service") catch true) and @import("machine.zig").isServiceAllowed(name)) {
                try services.append(arena, try arena.dupe(u8, name));
            }
        }
        try list.append(arena, .{
            .name = try arena.dupe(u8, name),
            .type = stype,
            .owner = try arena.dupe(u8, owner),
            .repo_name = try arena.dupe(u8, repo_name),
            .branch = try arena.dupe(u8, branch),
            .repo_path = try arena.dupe(u8, path),
            .channel = try arena.dupe(u8, channel),
            .origin = try arena.dupe(u8, origin),
            .managed_services = try services.toOwnedSlice(arena),
            .persistent_files = try persistent.toOwnedSlice(arena),
        });
    }
    return list.items;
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
    try cfg.parseString(body, "<test>");
    var sources_arena = std.heap.ArenaAllocator.init(alloc);
    defer sources_arena.deinit();
    const sources = try sourcesFromConfig(sources_arena.allocator(), &cfg);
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
    try cfg.parseString("[update_manager client]\ntype: zip\npersistent_files: settings/theme, local.json\n", "<test>");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try sourcesFromConfig(arena.allocator(), &cfg);
    const paths = sources[sources.len - 1].persistent_files;
    try testing.expectEqual(@as(usize, 2), paths.len);
    try testing.expectEqualStrings("settings/theme", paths[0]);
    try testing.expectEqualStrings("local.json", paths[1]);
    for ([_][]const u8{ ".version", "release_info.json", "../escape", ".git/config" }) |path| {
        cfg.deinit();
        cfg = config_helper.ConfigParser.init(testing.allocator);
        const body = try arena.allocator().print("[update_manager client]\ntype: zip\npersistent_files: {s}\n", .{path});
        try cfg.parseString(body, "<test>");
        try testing.expectError(error.InvalidPersistentFile, sourcesFromConfig(arena.allocator(), &cfg));
    }
}

