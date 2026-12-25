//! Bounded release downloads and staged directory installation for web/ZIP sources.
const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const update_source = @import("update_source.zig");
const Source = update_source.Source;
const http_get = @import("http_get.zig");
const power = @import("power.zig");
const jv = @import("../json/value.zig");
const dir_sync = @import("../util/dir_sync.zig");
const host_mod = @import("../util/host.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const max_archive = 128 * 1024 * 1024;
const max_expanded = 512 * 1024 * 1024;
const max_entries = 16384;

pub const Installed = struct { version: []const u8, asset_name: []const u8 = "" };
pub const Release = struct { version: []const u8, url: []const u8, size: u64 = 0 };

fn text(value: std.json.Value, key: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidRelease;
    const field = value.object.get(key) orelse return error.InvalidRelease;
    if (field != .string or field.string.len == 0) return error.InvalidRelease;
    return field.string;
}

fn readText(alloc: Allocator, io: Io, dir: Dir, path: []const u8) ![]const u8 {
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.InvalidRelease;
    var buffer: [1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.allocRemaining(alloc, .limited(64 * 1024));
}

/// Returned strings belong to alloc. The configured repo must match the bundle.
pub fn installed(alloc: Allocator, io: Io, dir: Dir, src: Source) !Installed {
    if (dir.statFile(io, ".git", .{ .follow_symlinks = false })) |_| return error.GitDirectory else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    const body = readText(alloc, io, dir, "release_info.json") catch |err| switch (err) {
        error.FileNotFound => {
            if (src.type != .web) return error.InvalidRelease;
            const version = std.mem.trim(u8, try readText(alloc, io, dir, ".version"), " \r\n\t");
            if (version.len == 0 or !std.unicode.utf8ValidateSlice(version)) return error.InvalidRelease;
            const manifest = readText(alloc, io, dir, "manifest.json") catch |e| switch (e) {
                error.FileNotFound => try readText(alloc, io, dir, "manifest.webmanifest"),
                else => return e,
            };
            const data = try std.json.parseFromSliceLeaky(std.json.Value, alloc, manifest, .{ .allocate = .alloc_always });
            if (jv.exceedsDepth(data, jv.max_value_depth)) return error.InvalidRelease;
            const name = try text(data, "name");
            if (!(std.ascii.eqlIgnoreCase(name, "fluidd") and std.ascii.eqlIgnoreCase(src.owner, "fluidd-core") and std.ascii.eqlIgnoreCase(src.repo_name, "fluidd")) and
                !(std.ascii.eqlIgnoreCase(name, "mainsail") and std.ascii.eqlIgnoreCase(src.owner, "mainsail-crew") and std.ascii.eqlIgnoreCase(src.repo_name, "mainsail"))) return error.InvalidRelease;
            return .{ .version = version };
        },
        else => return err,
    };
    const data = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always });
    if (jv.exceedsDepth(data, jv.max_value_depth)) return error.InvalidRelease;
    if (!std.ascii.eqlIgnoreCase(try text(data, "project_owner"), src.owner) or
        !std.ascii.eqlIgnoreCase(try text(data, "project_name"), src.repo_name)) return error.InvalidRelease;
    return .{ .version = try text(data, "version"), .asset_name = if (data.object.get("asset_name")) |asset| if (asset == .string) asset.string else return error.InvalidRelease else "" };
}

pub const validRelative = update_source.validRelative;

/// Forge-X runs Moonraker inside this chroot. A host-started phobos sees the
/// same config, whose `/root/www` paths exist only under the chroot.
pub const forge_x_chroot = "/data/.mod/.forge-x";

/// The configured path when it exists, otherwise `fallback`. A path that exists
/// in both keeps the configured one.
pub fn hostPath(alloc: Allocator, io: Io, path: []const u8, fallback: []const u8) ![]u8 {
    const resolved = Dir.cwd().realPathFileAlloc(io, path, alloc) catch |err| blk: {
        if (fallback.len == 0 or !std.Io.Dir.path.isAbsolute(path) or std.mem.eql(u8, path, "/")) return err;
        const joined = try std.Io.Dir.path.join(alloc, &.{ fallback, path });
        defer alloc.free(joined);
        break :blk Dir.cwd().realPathFileAlloc(io, joined, alloc) catch return err;
    };
    defer alloc.free(resolved);
    return alloc.dupe(u8, resolved);
}

/// Where `path` leads when its last component is missing, following dangling
/// links. FileNotFound when a parent directory is missing too.
fn missingPath(alloc: Allocator, io: Io, path: []const u8) ![]const u8 {
    var current = path;
    for (0..8) |_| {
        const parent = try Dir.cwd().realPathFileAlloc(io, Dir.path.dirname(current) orelse ".", alloc);
        const full = try Dir.path.join(alloc, &.{ parent, Dir.path.basename(current) });
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = Dir.cwd().readLink(io, full, &buffer) catch |err| switch (err) {
            error.NotLink, error.FileNotFound => return full,
            else => return err,
        };
        const link = buffer[0..length];
        current = if (Dir.path.isAbsolute(link)) try alloc.dupe(u8, link) else try Dir.path.join(alloc, &.{ parent, link });
    }
    return error.SymLinkLoop;
}

/// Name of the rollback copy beside the install `name`.
fn backupName(alloc: Allocator, name: []const u8) ![]const u8 {
    return alloc.print(".{s}.phobos-rollback", .{name});
}

/// An install or rollback that was cut short between its renames leaves only
/// the rollback copy. Put it back at `path`, or at `path` under `fallback`, and
/// return the resolved path. FileNotFound when neither has a rollback copy.
fn restoreMissing(alloc: Allocator, io: Io, path: []const u8, fallback: []const u8) ![]const u8 {
    for ([_][]const u8{ path, if (Dir.path.isAbsolute(path)) try Dir.path.join(alloc, &.{ fallback, path }) else path }) |candidate| {
        const missing = missingPath(alloc, io, candidate) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const name = Dir.path.basename(missing);
        if (!validRelative(name)) continue;
        const parent = try Dir.openDirAbsolute(io, Dir.path.dirname(missing).?, .{});
        defer parent.close(io);
        parent.renamePreserve(try backupName(alloc, name), parent, name, io) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        std.log.warn("an update of {s} was interrupted; its previous install is back in place", .{missing});
        syncDirectory(io, parent);
        return missing;
    }
    return error.FileNotFound;
}

/// Make renames in `dir` survive power loss. They are already in effect, so a
/// failure is only logged.
fn syncDirectory(io: Io, dir: Dir) void {
    dir_sync.syncHandle(dir, io) catch |err|
        std.log.warn("update directory sync failed: {s}", .{@errorName(err)});
}

pub const Target = struct {
    parent: Dir,
    name: []const u8,
    backup: []const u8,

    /// Open the install at `path`, first repairing what an interrupted install or
    /// rollback left behind. The caller serializes installs. `alloc` is an arena.
    pub fn open(alloc: Allocator, io: Io, path: []const u8, environment: ?*const std.process.Environ.Map) !Target {
        const home: ?[]const u8 = if (environment) |env| env.get("HOME") else null;
        // Accept "~<sep>..." as well as "~/...": POSIX configs keep '/' for
        // Moonraker parity, a Windows-written config uses Dir.path.sep.
        const home_rhs: ?[]const u8 = if (path.len >= 2 and path[0] == '~' and (path[1] == '/' or path[1] == std.Io.Dir.path.sep)) path[2..] else null;
        const expanded = if (home_rhs) |rhs| try std.Io.Dir.path.join(alloc, &.{ home orelse return error.InvalidPath, rhs }) else host_mod.expandHome(alloc, path, home) catch return error.InvalidPath;
        const resolved = hostPath(alloc, io, expanded, forge_x_chroot) catch |err| switch (err) {
            error.FileNotFound => try restoreMissing(alloc, io, expanded, forge_x_chroot),
            else => return err,
        };
        const name = std.Io.Dir.path.basename(resolved);
        const parent_path = std.Io.Dir.path.dirname(resolved) orelse return error.InvalidPath;
        if (!validRelative(name) or std.mem.eql(u8, resolved, "/")) return error.InvalidPath;
        const parent = try Dir.openDirAbsolute(io, parent_path, .{});
        errdefer parent.close(io);
        var target = try parent.openDir(io, name, .{ .follow_symlinks = false });
        target.close(io);
        const opened: Target = .{ .parent = parent, .name = name, .backup = try backupName(alloc, name) };
        opened.sweepStages(io) catch |err| std.log.warn("cannot remove old update staging: {s}", .{@errorName(err)});
        return opened;
    }

    /// Remove staging directories that a crash or power loss left in `parent`.
    /// A rollback copy found in one returns to its place unless there is one
    /// already. Staging with any other displaced install stays: it belongs to
    /// another target, and may be the only copy.
    fn sweepStages(self: Target, io: Io) !void {
        const listing = try self.parent.openDir(io, ".", .{ .iterate = true });
        defer listing.close(io);
        var entries = listing.iterate();
        while (try entries.next(io)) |entry| {
            if (!isStageName(entry.name)) continue;
            {
                const stage = listing.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                defer stage.close(io);
                if (stage.renamePreserve(self.backup, listing, self.backup, io)) |_| {
                    syncDirectory(io, listing);
                } else |err| switch (err) {
                    error.FileNotFound, error.PathAlreadyExists => {},
                    else => return err,
                }
                var contents = stage.iterate();
                const foreign = while (try contents.next(io)) |item| {
                    for ([_][]const u8{ "release.zip", "new", self.backup }) |own| {
                        if (std.mem.eql(u8, item.name, own)) break;
                    } else break true;
                } else false;
                if (foreign) continue;
            }
            try listing.deleteTree(io, entry.name);
        }
    }

    pub fn close(self: Target, io: Io) void {
        self.parent.close(io);
    }

    pub fn read(self: Target, alloc: Allocator, io: Io, src: Source) !Installed {
        const dir = try self.parent.openDir(io, self.name, .{ .follow_symlinks = false });
        defer dir.close(io);
        return installed(alloc, io, dir, src);
    }
};

fn urlAllowed(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (uri.host == null or uri.user != null or uri.password != null) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    // Plaintext HTTP is only acceptable for a loopback literal (local mirror
    // or test server): the downloaded zip replaces a web UI, so a network
    // attacker must not be able to serve it unauthenticated.
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = uri.host.?.toRaw(&buf) catch return false;
    const bare = host_mod.unbracket(host);
    const ip = std.Io.net.IpAddress.parse(bare, 0) catch return false;
    return switch (ip) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| std.mem.eql(u8, &v.bytes, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

/// Cached Moonraker dl_info is used without contacting a release API.
pub fn cachedRelease(cache: std.json.Value) ?Release {
    const version = text(cache, "remote_version") catch return null;
    if (std.mem.eql(u8, version, "?")) return null;
    const info = cache.object.get("dl_info") orelse return null;
    if (info != .array or info.array.items.len != 3 or info.array.items[0] != .string or info.array.items[2] != .integer or info.array.items[2].integer <= 0 or info.array.items[2].integer > max_archive) return null;
    const url = info.array.items[0].string;
    if (!urlAllowed(url)) return null;
    return .{ .version = version, .url = url, .size = @intCast(info.array.items[2].integer) };
}

/// Select one release asset. All returned strings belong to alloc.
pub fn parseRelease(alloc: Allocator, body: []const u8, asset_name: []const u8) !Release {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{ .allocate = .alloc_always });
    if (jv.exceedsDepth(parsed, jv.max_value_depth)) return error.InvalidRelease;
    var value = parsed;
    if (value == .array) {
        if (value.array.items.len == 0) return error.InvalidRelease;
        value = value.array.items[0];
    }
    // Moonraker reads the release tag_name, falling back to its name.
    const version = try text(value, if (value == .object and value.object.contains("tag_name")) "tag_name" else "name");
    const assets = if (value == .object) value.object.get("assets") orelse return error.InvalidRelease else return error.InvalidRelease;
    if (assets != .array or assets.array.items.len > 128) return error.InvalidRelease;
    for (assets.array.items) |asset| {
        const name = try text(asset, "name");
        if (asset_name.len != 0) {
            if (!std.mem.eql(u8, name, asset_name)) continue;
        } else if (!std.mem.endsWith(u8, name, ".zip")) continue;
        const url = try text(asset, "browser_download_url");
        if (!urlAllowed(url)) return error.InvalidRelease;
        const size = asset.object.get("size") orelse return error.InvalidRelease;
        if (size != .integer or size.integer <= 0 or size.integer > max_archive) return error.ReleaseTooLarge;
        return .{ .version = version, .url = url, .size = @intCast(size.integer) };
    }
    return error.ReleaseAssetMissing;
}

fn repoPartValid(part: []const u8) bool {
    if (part.len == 0 or part.len > 128 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub fn refresh(alloc: Allocator, io: Io, src: Source, current: Installed, api_base: []const u8, rate_out: *http_get.RateLimit) !Release {
    if (!repoPartValid(src.owner) or !repoPartValid(src.repo_name)) return error.InvalidRelease;
    const url = try alloc.print("{s}/repos/{s}/{s}/releases{s}", .{ api_base, src.owner, src.repo_name, if (std.mem.eql(u8, src.channel, "beta")) "?per_page=1" else "/latest" });
    const buffer = try alloc.alloc(u8, 256 * 1024);
    const body = try power.deviceRequestRateLimit(alloc, io, url, .fromSeconds(30), buffer, rate_out);
    return parseRelease(alloc, body, current.asset_name);
}

fn downloadRequest(alloc: Allocator, io: Io, url: []const u8, file: Io.File) !u64 {
    const size = http_get.downloadToFile(io, alloc, url, file, .{ .max_bytes = max_archive, .sync = false, .keep_tls = true }) catch |err| switch (err) {
        error.TooLarge => return error.ReleaseTooLarge,
        else => return err,
    };
    return @intCast(size);
}

fn download(alloc: Allocator, io: Io, release: Release, file: Io.File) !void {
    if (!urlAllowed(release.url) or release.size > max_archive) return error.InvalidRelease;
    const Outcome = union(enum) { downloaded: @typeInfo(@TypeOf(downloadRequest)).@"fn".return_type.?, expired: Io.Cancelable!void };
    var outcomes: [2]Outcome = undefined;
    var select: Io.Select(Outcome) = .init(io, &outcomes);
    defer select.cancelDiscard();
    try select.concurrent(.downloaded, downloadRequest, .{ alloc, io, release.url, file });
    try select.concurrent(.expired, Io.sleep, .{ io, Io.Duration.fromSeconds(120), .awake });
    switch (try select.await()) {
        .expired => |result| {
            try result;
            return error.Timeout;
        },
        .downloaded => |result| {
            const count = try result;
            if (count == 0 or (release.size != 0 and release.size != count)) return error.ReleaseSizeMismatch;
        },
    }
}

/// Extract into a new private directory. Links, devices, traversal and bad CRCs fail.
pub fn extract(io: Io, archive: Io.File, dest: Dir) !void {
    const size = (try archive.stat(io)).size;
    if (size > max_archive) return error.ReleaseTooLarge;
    var input: [32768]u8 = undefined;
    var reader = archive.reader(io, &input);
    var iter = try std.zip.Iterator.init(&reader);
    if (iter.cd_record_count > max_entries or iter.cd_zip_offset > size or iter.cd_size > size - iter.cd_zip_offset) return error.ReleaseTooLarge;
    var total: u64 = 0;
    while (try iter.next()) |entry| {
        if (entry.file_offset > size or entry.compressed_size > size - entry.file_offset or entry.uncompressed_size > max_expanded - total) return error.ReleaseTooLarge;
        total += entry.uncompressed_size;
        var filename: [Dir.max_path_bytes]u8 = undefined;
        var name = try entry.getFilename(&reader, &filename, .{});
        const directory = std.mem.endsWith(u8, name, "/");
        if (directory) name = name[0 .. name.len - 1];
        if (!validRelative(name)) return error.UnsafeArchivePath;
        try reader.seekTo(entry.header_zip_offset);
        const header = try reader.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const mode = if (header.version_made_by >> 8 == 3) header.external_file_attributes >> 16 else 0;
        const kind = mode & 0xf000;
        if (kind != 0 and kind != (if (directory) @as(u32, 0x4000) else 0x8000)) return error.UnsafeArchiveType;
        if (directory) {
            if (entry.uncompressed_size != 0) return error.InvalidRelease;
            if (entry.crc32 != 0) return error.ZipChecksumMismatch;
            try dest.createDirPath(io, name);
            continue;
        }
        if (std.Io.Dir.path.dirname(name)) |parent| try dest.createDirPath(io, parent);
        const permissions: Io.File.Permissions = .fromMode(@as(u12, @intCast(if (mode & 0o777 != 0) mode & 0o777 else 0o644)));
        const file = try dest.createFile(io, name, .{ .exclusive = true, .permissions = permissions });
        defer file.close(io);
        try file.setPermissions(io, permissions);
        var output = file.writer(io, &.{});
        var hash_buffer: [32768]u8 = undefined;
        var hashing = output.interface.hashed(std.hash.Crc32.init(), &hash_buffer);
        try entry.extractTo(&reader, &hashing.writer);
        try hashing.writer.flush();
        try output.end();
        if (hashing.hasher.final() != entry.crc32) return error.ZipChecksumMismatch;
        try file.sync(io);
    }
}

/// Whether a path separated from others by spaces in `path` exists in `dir`.
fn namesSeveral(io: Io, dir: Dir, path: []const u8) Io.Cancelable!bool {
    var parts = std.mem.tokenizeAny(u8, path, " \t");
    while (parts.next()) |part| {
        if (!validRelative(part)) continue;
        _ = dir.statFile(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        return true;
    }
    return false;
}

fn copyPersistent(io: Io, alloc: Allocator, source: Dir, target: Dir, path: []const u8, budget: *u64, entries: *usize, depth: usize) anyerror!void {
    if (depth > 64 or entries.* >= max_entries) return error.ReleaseTooLarge;
    entries.* += 1;
    const stat = source.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    switch (stat.kind) {
        .file => {
            if (stat.size > budget.*) return error.ReleaseTooLarge;
            budget.* -= stat.size;
            const file = try source.openFile(io, path, .{ .follow_symlinks = false });
            defer file.close(io);
            if ((try file.stat(io)).kind != .file) return error.UnsafePersistentFile;
            const permissions: Io.File.Permissions = .fromMode(stat.permissions.toMode() & 0o777);
            const out = try target.createFile(io, path, .{ .permissions = permissions });
            defer out.close(io);
            try out.setPermissions(io, permissions);
            var output_buffer: [1024]u8 = undefined;
            var input_buffer: [1024]u8 = undefined;
            var writer = out.writer(io, &output_buffer);
            var reader = file.reader(io, &input_buffer);
            if (try writer.interface.sendFileAll(&reader, .limited64(stat.size)) != stat.size) return error.UnsafePersistentFile;
            try writer.end();
            try out.sync(io);
        },
        .directory => {
            const child = try source.openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(io);
            const output = try target.createDirPathOpen(io, path, .{});
            defer output.close(io);
            // Byte order, not readdir order: a stop on the budget or an error
            // must leave the same files behind in every replay.
            var names: std.ArrayList([]const u8) = .empty;
            defer {
                for (names.items) |n| alloc.free(n);
                names.deinit(alloc);
            }
            var iter = child.iterate();
            while (try iter.next(io)) |entry| try names.append(alloc, try alloc.dupe(u8, entry.name));
            sort_strings.sort(names.items);
            for (names.items) |name| try copyPersistent(io, alloc, child, output, name, budget, entries, depth + 1);
        },
        else => return error.UnsafePersistentFile,
    }
}

const stage_prefix = ".phobos-update-";
const stage_random = 12;

fn isStageName(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, stage_prefix)) return false;
    const suffix = name[stage_prefix.len..];
    if (suffix.len != 2 * stage_random) return false;
    for (suffix) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

fn temporary(io: Io, parent: Dir, name_buffer: []u8) ![]const u8 {
    for (0..8) |_| {
        var random: [stage_random]u8 = undefined;
        try io.randomSecure(&random);
        const name = try std.mem.print(name_buffer, stage_prefix ++ "{x}", .{random});
        parent.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return name;
    }
    return error.PathAlreadyExists;
}

/// Install `release` over the target. A normal update returns false when the
/// installed version already matches. `recover` (Forge-X `ZipDeploy.recover`)
/// installs over a missing or invalid release and over the same version; an
/// install that is a git checkout is still refused.
/// The old directory is retained for rollback. A failed publish restores it, and
/// `Target.open` repairs an interrupted one.
pub fn install(alloc: Allocator, io: Io, target: Target, src: Source, release: Release, recover: bool) !bool {
    if (target.read(alloc, io, src)) |old| {
        if (!recover and std.mem.eql(u8, std.mem.trimStart(u8, old.version, "v"), std.mem.trimStart(u8, release.version, "v"))) return false;
    } else |err| if (!recover or err == error.GitDirectory) return err;
    var name_buffer: [96]u8 = undefined;
    const stage_name = try temporary(io, target.parent, &name_buffer);
    var cleanup = true;
    defer if (cleanup) target.parent.deleteTree(io, stage_name) catch |err|
        std.log.warn("update staging cleanup failed for {s}: {s}", .{ stage_name, @errorName(err) });
    const stage = try target.parent.openDir(io, stage_name, .{ .follow_symlinks = false });
    defer stage.close(io);
    const archive = try stage.createFile(io, "release.zip", .{ .read = true, .exclusive = true });
    defer archive.close(io);
    try download(alloc, io, release, archive);
    try stage.createDir(io, "new", .fromMode(0o755));
    const bundle = try stage.openDir(io, "new", .{});
    defer bundle.close(io);
    try extract(io, archive, bundle);
    const next = try installed(alloc, io, bundle, src);
    if (!std.mem.eql(u8, std.mem.trimStart(u8, next.version, "v"), std.mem.trimStart(u8, release.version, "v"))) return error.ReleaseVersionMismatch;
    const current = try target.parent.openDir(io, target.name, .{ .follow_symlinks = false });
    defer current.close(io);
    var budget: u64 = max_expanded;
    var entries: usize = 0;
    for (src.persistent_files) |path| {
        if (!validRelative(path) or std.mem.eql(u8, path, ".version") or std.mem.eql(u8, path, "release_info.json")) return error.UnsafePersistentFile;
        // Walk each parent without following links in the installed tree.
        var parts = std.mem.splitScalar(u8, path, '/');
        var from = current;
        var to = bundle;
        var close_from = false;
        var close_to = false;
        defer {
            if (close_from) from.close(io);
            if (close_to) to.close(io);
        }
        var part = parts.next().?;
        var missing = false;
        while (parts.next()) |next_part| {
            const next_from = from.openDir(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => {
                    missing = true;
                    break;
                },
                else => return err,
            };
            if (close_from) from.close(io);
            from = next_from;
            close_from = true;
            const next_to = try to.createDirPathOpen(io, part, .{});
            if (close_to) to.close(io);
            to = next_to;
            close_to = true;
            part = next_part;
        }
        if (!missing) _ = from.statFile(io, part, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => missing = true,
            else => return err,
        };
        if (missing) {
            if (try namesSeveral(io, current, path)) std.log.warn("[{s}] persistent file '{s}' not found: write one path per line", .{ src.name, path });
            continue;
        }
        try to.deleteTree(io, part);
        try copyPersistent(io, alloc, from, to, part, &budget, &entries, 0);
    }
    const has_backup = if (target.parent.openDir(io, target.backup, .{ .follow_symlinks = false })) |backup| blk: {
        defer backup.close(io);
        // Recovery leaves the broken install here. Rollback validates it again,
        // so it must not stop a newer install from replacing it.
        _ = installed(alloc, io, backup, src) catch |err| switch (err) {
            error.GitDirectory, error.OutOfMemory, error.Canceled => return err,
            else => {},
        };
        break :blk true;
    } else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    try publish(io, target, stage, has_backup, &cleanup);
    return true;
}

const RenameStep = struct {
    src_dir: Dir,
    src: []const u8,
    dst_dir: Dir,
    dst: []const u8,
    active: bool = true,
};

fn swapEntries(io: Io, parent: Dir, stage: Dir, steps: [3]RenameStep, cleanup: *bool) !void {
    if (steps[0].active) try steps[0].src_dir.renamePreserve(steps[0].src, steps[0].dst_dir, steps[0].dst, io);
    steps[1].src_dir.renamePreserve(steps[1].src, steps[1].dst_dir, steps[1].dst, io) catch |err| {
        if (steps[0].active) steps[0].dst_dir.renamePreserve(steps[0].dst, steps[0].src_dir, steps[0].src, io) catch {
            cleanup.* = false;
            return error.RestoreFailed;
        };
        return err;
    };
    steps[2].src_dir.renamePreserve(steps[2].src, steps[2].dst_dir, steps[2].dst, io) catch |err| {
        steps[1].dst_dir.renamePreserve(steps[1].dst, steps[1].src_dir, steps[1].src, io) catch {
            cleanup.* = false;
            return error.RestoreFailed;
        };
        if (steps[0].active) steps[0].dst_dir.renamePreserve(steps[0].dst, steps[0].src_dir, steps[0].src, io) catch {
            cleanup.* = false;
            return error.RestoreFailed;
        };
        return err;
    };
    syncDirectory(io, parent);
    syncDirectory(io, stage);
}

fn publish(io: Io, target: Target, stage: Dir, has_backup: bool, cleanup: *bool) !void {
    try swapEntries(io, target.parent, stage, .{
        .{ .src_dir = target.parent, .src = target.backup, .dst_dir = stage, .dst = target.backup, .active = has_backup },
        .{ .src_dir = target.parent, .src = target.name, .dst_dir = target.parent, .dst = target.backup },
        .{ .src_dir = stage, .src = "new", .dst_dir = target.parent, .dst = target.name },
    }, cleanup);
}

pub fn rollback(alloc: Allocator, io: Io, target: Target, src: Source) !void {
    _ = try target.read(alloc, io, src);
    const backup = try target.parent.openDir(io, target.backup, .{ .follow_symlinks = false });
    defer backup.close(io);
    _ = try installed(alloc, io, backup, src);
    var name_buffer: [96]u8 = undefined;
    const stage_name = try temporary(io, target.parent, &name_buffer);
    var cleanup = true;
    defer if (cleanup) target.parent.deleteTree(io, stage_name) catch |err|
        std.log.warn("rollback staging cleanup failed for {s}: {s}", .{ stage_name, @errorName(err) });
    const stage = try target.parent.openDir(io, stage_name, .{});
    defer stage.close(io);
    try swapEntries(io, target.parent, stage, .{
        .{ .src_dir = target.parent, .src = target.name, .dst_dir = stage, .dst = target.backup },
        .{ .src_dir = target.parent, .src = target.backup, .dst_dir = target.parent, .dst = target.name },
        .{ .src_dir = stage, .src = target.backup, .dst_dir = target.parent, .dst = target.backup },
    }, &cleanup);
}

const testing = std.testing;
const fixture_source: Source = .{ .name = "client", .type = .zip, .owner = "owner", .repo_name = "project" };
const fixture_v1 = "{\"project_owner\":\"owner\",\"project_name\":\"project\",\"version\":\"1.0\",\"asset_name\":\"client.zip\"}";
const fixture_v2 = "{\"project_owner\":\"owner\",\"project_name\":\"project\",\"version\":\"2.0\",\"asset_name\":\"client.zip\"}";

fn fixtureArchive(io: Io, dir: Dir, store: bool) !Io.File {
    const Archive = @import("../util/zip_writer.zig").Archive;
    const archive = try dir.createFile(io, "bundle.zip", .{ .read = true });
    errdefer archive.close(io);
    var buffer: [32768]u8 = undefined;
    var writer = archive.writer(io, &buffer);
    var zip = Archive.init(testing.allocator, &writer, store);
    defer zip.deinit();
    for ([_]struct { name: []const u8, data: []const u8, mode: u16 = 0o644 }{
        .{ .name = "release_info.json", .data = fixture_v2 },
        .{ .name = "index.html", .data = "new client" },
        .{ .name = "run", .data = "executable", .mode = 0o755 },
        .{ .name = "settings/theme", .data = "bundled theme" },
        .{ .name = "absent.txt", .data = "new default" },
    }) |entry| {
        const input = try dir.createFile(io, "input", .{ .read = true, .permissions = .fromMode(entry.mode) });
        defer input.close(io);
        try input.setPermissions(io, .fromMode(entry.mode));
        try input.writeStreamingAll(io, entry.data);
        try zip.addFile(input, entry.name);
    }
    try zip.finish();
    try writer.end();
    return archive;
}

const FixtureHttp = struct {
    io: Io,
    server: Io.net.Server,
    file: ?Io.File = null,
    body: []const u8 = "",
    status: u16 = 200,
    extra_length: u64 = 0,
    rate_headers: []const u8 = "",
    /// Request line of the last request.
    request: [256]u8 = undefined,
    request_len: usize = 0,

    fn init(io: Io) !FixtureHttp {
        return .{ .io = io, .server = try (try Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{}) };
    }
    fn url(self: *FixtureHttp, buf: []u8) ![]const u8 {
        return std.mem.print(buf, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
    }
    fn serve(self: *FixtureHttp) void {
        const stream = self.server.accept(self.io) catch return;
        defer stream.close(self.io);
        var input: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &input);
        self.request_len = 0;
        while (true) {
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            if (line.len <= 2) break;
            if (self.request_len != 0) continue;
            self.request_len = @min(line.len, self.request.len);
            @memcpy(self.request[0..self.request_len], line[0..self.request_len]);
        }
        var output: [32768]u8 = undefined;
        var writer = stream.writer(self.io, &output);
        const length = if (self.file) |file| (file.stat(self.io) catch return).size else self.body.len;
        writer.interface.print("HTTP/1.1 {d} Fixture\r\nContent-Length: {d}\r\n{s}Connection: close\r\n\r\n", .{ self.status, length + self.extra_length, self.rate_headers }) catch return;
        if (self.file) |file| {
            var file_buffer: [32768]u8 = undefined;
            var file_reader = file.reader(self.io, &file_buffer);
            _ = writer.interface.sendFileAll(&file_reader, .limited64(length)) catch return;
        } else writer.interface.writeAll(self.body) catch return;
        writer.interface.flush() catch return;
    }
};

test "web ZIP install preserves settings executable modes and both rollback versions" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const archive = try fixtureArchive(io, temp.dir, false);
    defer archive.close(io);
    try temp.dir.createDir(io, "client", .default_dir);
    const client = try temp.dir.openDir(io, "client", .{});
    defer client.close(io);
    try client.writeFile(io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    try client.writeFile(io, .{ .sub_path = "index.html", .data = "old client" });
    try client.createDir(io, "settings", .default_dir);
    try client.writeFile(io, .{ .sub_path = "settings/theme", .data = "user theme" });
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var source = fixture_source;
    source.persistent_files = &.{ "settings/theme", "absent.txt" };
    const target = try Target.open(alloc, io, try temp.dir.realPathFileAlloc(io, "client", alloc), null);
    defer target.close(io);
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    server.file = archive;
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    var url_buffer: [96]u8 = undefined;
    const release: Release = .{ .version = "2.0", .url = try server.url(&url_buffer), .size = (try archive.stat(io)).size };
    try testing.expect(try install(alloc, io, target, source, release, false));
    serving.await(io);
    try testing.expectEqualStrings("2.0", (try target.read(alloc, io, source)).version);
    const updated = try target.parent.openDir(io, target.name, .{});
    defer updated.close(io);
    try testing.expectEqualStrings("new client", try readText(alloc, io, updated, "index.html"));
    try testing.expectEqualStrings("user theme", try readText(alloc, io, updated, "settings/theme"));
    try testing.expectEqualStrings("new default", try readText(alloc, io, updated, "absent.txt"));
    try testing.expectEqual(@as(u32, 0o755), (try updated.statFile(io, "run", .{})).permissions.toMode() & 0o777);
    try testing.expect(!try install(alloc, io, target, source, release, false));
    try rollback(alloc, io, target, source);
    try testing.expectEqualStrings("1.0", (try target.read(alloc, io, source)).version);
    try rollback(alloc, io, target, source);
    try testing.expectEqualStrings("2.0", (try target.read(alloc, io, source)).version);
}

test "an abandoned staging directory is removed unless it holds a displaced install" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const io = testing.io;
    const partial = stage_prefix ++ "00112233445566778899aabb";
    const previous = stage_prefix ++ "10112233445566778899aabb";
    const other = stage_prefix ++ "20112233445566778899aabb";
    const linked = stage_prefix ++ "30112233445566778899aabb";
    for ([_][]const u8{ partial ++ "/new", previous ++ "/previous", other ++ "/.other.phobos-rollback", stage_prefix ++ "notes", "client/new" }) |path|
        try temp.dir.createDirPath(io, path);
    try temp.dir.writeFile(io, .{ .sub_path = partial ++ "/release.zip", .data = "partial" });
    try temp.dir.symLink(io, "client", linked, .{ .is_directory = true });
    const target = try Target.open(arena.allocator(), io, try temp.dir.realPathFileAlloc(io, "client", arena.allocator()), null);
    defer target.close(io);
    try testing.expectError(error.FileNotFound, temp.dir.access(io, partial, .{}));
    for ([_][]const u8{ previous ++ "/previous", other ++ "/.other.phobos-rollback", stage_prefix ++ "notes", linked, "client/new" }) |path|
        try temp.dir.access(io, path, .{});
}

/// `testing.io` that stops renaming after `renames` calls, as a crash does, or
/// that cannot sync.
const CutShort = struct {
    var renames: usize = 0;

    fn rename(userdata: ?*anyopaque, old_dir: Dir, old_path: []const u8, new_dir: Dir, new_path: []const u8) Dir.RenamePreserveError!void {
        if (renames == 0) return error.Unexpected;
        renames -= 1;
        return testing.io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
    }

    fn sync(_: ?*anyopaque, _: Io.File) Io.File.SyncError!void {
        return error.InputOutput;
    }
};

fn writeInstall(dir: Dir, path: []const u8, version: []const u8) !void {
    try dir.createDirPath(testing.io, path);
    const install_dir = try dir.openDir(testing.io, path, .{});
    defer install_dir.close(testing.io);
    var buffer: [128]u8 = undefined;
    const data = try std.mem.print(&buffer, "{{\"project_owner\":\"owner\",\"project_name\":\"project\",\"version\":\"{s}\"}}", .{version});
    try install_dir.writeFile(testing.io, .{ .sub_path = "release_info.json", .data = data });
}

/// Install 2.0 over 1.0, or roll 1.0 back to 0.9, and stop after `renames`
/// renames. Then open the target again and check both installs.
fn expectRepaired(op: enum { first_install, install, rollback }, renames: usize, sync_fails: bool) !void {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try writeInstall(temp.dir, "client", "1.0");
    if (op != .first_install) try writeInstall(temp.dir, ".client.phobos-rollback", "0.9");
    const path = try temp.dir.realPathFileAlloc(testing.io, "client", alloc);
    var vtable = testing.io.vtable.*;
    vtable.dirRenamePreserve = CutShort.rename;
    if (sync_fails) vtable.fileSync = CutShort.sync;
    const io: Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const total: usize = if (op == .first_install) 2 else 3;
    {
        const target = try Target.open(alloc, testing.io, path, null);
        defer target.close(testing.io);
        CutShort.renames = renames;
        const outcome = if (op == .rollback) rollback(alloc, io, target, fixture_source) else outcome: {
            var name_buffer: [96]u8 = undefined;
            const stage = try temp.dir.openDir(testing.io, try temporary(testing.io, target.parent, &name_buffer), .{});
            defer stage.close(testing.io);
            try writeInstall(stage, "new", "2.0");
            var cleanup = true;
            break :outcome publish(io, target, stage, op == .install, &cleanup);
        };
        if (renames >= total) try outcome else if (outcome) |_| return error.TestUnexpectedResult else |_| {}
    }
    const target = try Target.open(alloc, testing.io, path, null);
    defer target.close(testing.io);
    const finished = if (op == .rollback) renames > 0 else renames >= total;
    const expected: [2]?[]const u8 = if (op == .rollback)
        if (finished) .{ "0.9", "1.0" } else .{ "1.0", "0.9" }
    else if (finished) .{ "2.0", "1.0" } else .{ "1.0", if (op == .install) "0.9" else null };
    for ([_][]const u8{ target.name, target.backup }, expected) |name, version| {
        const dir = target.parent.openDir(testing.io, name, .{}) catch |err| {
            try testing.expectEqual(error.FileNotFound, err);
            try testing.expectEqual(null, version);
            continue;
        };
        defer dir.close(testing.io);
        try testing.expectEqualStrings(version orelse "", (try installed(alloc, testing.io, dir, fixture_source)).version);
    }
    const listing = try temp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer listing.close(testing.io);
    var entries = listing.iterate();
    while (try entries.next(testing.io)) |entry| try testing.expect(!isStageName(entry.name));
}

test "an install or rollback cut short after any rename is repaired when the target opens" {
    for (0..3) |renames| try expectRepaired(.first_install, renames, false);
    for (0..4) |renames| try expectRepaired(.install, renames, false);
    for (0..4) |renames| try expectRepaired(.rollback, renames, false);
}

test "a completed install or rollback succeeds when the directory cannot be synced" {
    try expectRepaired(.first_install, 2, true);
    try expectRepaired(.install, 3, true);
    try expectRepaired(.rollback, 3, true);
}

test "fuzz an interrupted install or rollback keeps every version" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [3]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            try expectRepaired(@fromBackingInt(@as(u2, @intCast(bytes[0] % 3))), bytes[1] % 5, bytes[2] & 1 != 0);
        }
    }.run, .{});
}

test "a missing install is restored through a dangling link and under the fallback root" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(testing.io, ".", alloc);
    try writeInstall(temp.dir, "www/.client.phobos-rollback", "1.0");
    try temp.dir.symLink(testing.io, "www/client", "link", .{ .is_directory = true });
    const linked = try Target.open(alloc, testing.io, try Dir.path.join(alloc, &.{ root, "link" }), null);
    defer linked.close(testing.io);
    try testing.expectEqualStrings("1.0", (try linked.read(alloc, testing.io, fixture_source)).version);

    try writeInstall(temp.dir, "chroot/phobos-test/.client.phobos-rollback", "1.0");
    const restored = try restoreMissing(alloc, testing.io, "/phobos-test/client", try Dir.path.join(alloc, &.{ root, "chroot" }));
    try testing.expectEqualStrings(try Dir.path.join(alloc, &.{ root, "chroot/phobos-test/client" }), restored);
    try temp.dir.access(testing.io, "chroot/phobos-test/client/release_info.json", .{});

    try temp.dir.symLink(testing.io, "loop", "loop", .{});
    try testing.expectError(error.SymLinkLoop, missingPath(alloc, testing.io, try Dir.path.join(alloc, &.{ root, "loop" })));
    try testing.expectError(error.FileNotFound, restoreMissing(alloc, testing.io, try Dir.path.join(alloc, &.{ root, "gone/client" }), ""));
    try testing.expectError(error.FileNotFound, Target.open(alloc, testing.io, try Dir.path.join(alloc, &.{ root, "gone" }), null));
}

test "fuzz missing paths resolve below their parent" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const root = try temp.dir.realPathFileAlloc(testing.io, ".", alloc);
            var bytes: [12]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const name = try alloc.print("{x}", .{bytes});
            const path = try Dir.path.join(alloc, &.{ root, name });
            try testing.expectEqualStrings(path, try missingPath(alloc, testing.io, path));
            try testing.expectError(error.FileNotFound, restoreMissing(alloc, testing.io, path, root));
            try writeInstall(temp.dir, try backupName(alloc, name), "1.0");
            try testing.expectEqualStrings(path, try restoreMissing(alloc, testing.io, path, root));
        }
    }.run, .{});
}

test "fuzz staging names accept only generated directories" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var random: [stage_random]u8 = undefined;
            smith.bytesWithHash(&random, 0);
            var buffer: [96]u8 = undefined;
            const name = try std.mem.print(&buffer, stage_prefix ++ "{x}", .{random});
            try testing.expect(isStageName(name));
            try testing.expect(!isStageName(name[0 .. name.len - 1]));
            try testing.expect(!isStageName(name[1..]));
            buffer[stage_prefix.len + random[0] % (2 * stage_random)] = '/';
            try testing.expect(!isStageName(name));
        }
    }.run, .{});
}

test "recover reinstalls over an invalid install but refuses a git checkout" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const archive = try fixtureArchive(io, temp.dir, false);
    defer archive.close(io);
    try temp.dir.createDir(io, "client", .default_dir);
    const client = try temp.dir.openDir(io, "client", .{});
    defer client.close(io);
    try client.writeFile(io, .{ .sub_path = "index.html", .data = "broken client" });
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = try Target.open(alloc, io, try temp.dir.realPathFileAlloc(io, "client", alloc), null);
    defer target.close(io);
    const release: Release = .{ .version = "2.0", .url = "http://127.0.0.1:1/unused", .size = (try archive.stat(io)).size };
    // Without release_info.json an update refuses and recovery proceeds.
    try testing.expectError(error.InvalidRelease, install(alloc, io, target, fixture_source, release, false));
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    server.file = archive;
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    var url_buffer: [96]u8 = undefined;
    var served = release;
    served.url = try server.url(&url_buffer);
    try testing.expect(try install(alloc, io, target, fixture_source, served, true));
    serving.await(io);
    try testing.expectEqualStrings("2.0", (try target.read(alloc, io, fixture_source)).version);
    const recovered = try target.parent.openDir(io, target.name, .{});
    defer recovered.close(io);
    try testing.expectEqualStrings("new client", try readText(alloc, io, recovered, "index.html"));

    // The broken tree is now the rollback copy. It cannot be rolled back to,
    // and the next install replaces it.
    try testing.expectError(error.InvalidRelease, rollback(alloc, io, target, fixture_source));
    try recovered.writeFile(io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    serving = try io.concurrent(FixtureHttp.serve, .{&server});
    try testing.expect(try install(alloc, io, target, fixture_source, served, false));
    serving.await(io);
    try rollback(alloc, io, target, fixture_source);
    try testing.expectEqualStrings("1.0", (try target.read(alloc, io, fixture_source)).version);

    const current = try target.parent.openDir(io, target.name, .{});
    defer current.close(io);
    try current.createDir(io, ".git", .default_dir);
    try testing.expectError(error.GitDirectory, install(alloc, io, target, fixture_source, release, true));
}

test "ZIP extraction rejects traversal symlinks bad checksums and excessive output" {
    const Mutation = enum { traversal, symlink, checksum, expanded };
    inline for (std.meta.tags(Mutation)) |mutation| {
        var temp = testing.tmpDir(.{});
        defer temp.cleanup();
        const archive = try fixtureArchive(testing.io, temp.dir, true);
        defer archive.close(testing.io);
        var buffer: [4096]u8 = undefined;
        var reader = archive.reader(testing.io, &buffer);
        var iterator = try std.zip.Iterator.init(&reader);
        _ = try iterator.next();
        const entry = (try iterator.next()).?;
        switch (mutation) {
            .traversal => try archive.writePositionalAll(testing.io, "../outside", entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader)),
            .symlink => {
                var mode: [4]u8 = undefined;
                std.mem.writeInt(u32, &mode, 0xa1ff << 16, .little);
                try archive.writePositionalAll(testing.io, &mode, entry.header_zip_offset + @offsetOf(std.zip.CentralDirectoryFileHeader, "external_file_attributes"));
            },
            .checksum => try archive.writePositionalAll(testing.io, &.{ 0, 0, 0, 0 }, entry.header_zip_offset + @offsetOf(std.zip.CentralDirectoryFileHeader, "crc32")),
            .expanded => {
                var bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &bytes, max_expanded + 1, .little);
                try archive.writePositionalAll(testing.io, &bytes, entry.header_zip_offset + @offsetOf(std.zip.CentralDirectoryFileHeader, "uncompressed_size"));
            },
        }
        try temp.dir.createDir(testing.io, "out", .default_dir);
        const out = try temp.dir.openDir(testing.io, "out", .{});
        defer out.close(testing.io);
        try testing.expectError(switch (mutation) {
            .traversal => error.ZipBadFilename,
            .symlink => error.UnsafeArchiveType,
            .checksum => error.ZipChecksumMismatch,
            .expanded => error.ReleaseTooLarge,
        }, extract(testing.io, archive, out));
        try testing.expectError(error.FileNotFound, temp.dir.statFile(testing.io, "outside", .{}));
    }
}

test "refresh retains GitHub rate-limit headers" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    var url_buffer: [96]u8 = undefined;
    const url = try server.url(&url_buffer);
    server.body = try alloc.print("{{\"name\":\"2.0\",\"assets\":[{{\"name\":\"client.zip\",\"browser_download_url\":\"{s}/client.zip\",\"size\":10}}]}}", .{url});
    server.rate_headers = "X-RateLimit-Limit: 60\r\nX-RateLimit-Remaining: 59\r\nX-RateLimit-Reset: 1893456000\r\n";
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    var rate: http_get.RateLimit = .{};
    const release = try refresh(alloc, io, fixture_source, .{ .version = "1.0", .asset_name = "client.zip" }, url, &rate);
    serving.await(io);
    try testing.expectEqualStrings("2.0", release.version);
    try testing.expectEqual(@as(?i64, 60), rate.limit);
    try testing.expectEqual(@as(?i64, 59), rate.remaining);
    try testing.expectEqual(@as(?i64, 1893456000), rate.reset);
}

test "only the beta channel considers prereleases" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    var url_buffer: [96]u8 = undefined;
    const url = try server.url(&url_buffer);
    const release = try alloc.print("{{\"name\":\"2.0\",\"assets\":[{{\"name\":\"client.zip\",\"browser_download_url\":\"{s}/client.zip\",\"size\":10}}]}}", .{url});
    for ([_]struct { channel: []const u8, target: []const u8 }{
        .{ .channel = "", .target = "/latest " },
        .{ .channel = "stable", .target = "/latest " },
        .{ .channel = "dev", .target = "/latest " },
        .{ .channel = "beta", .target = "?per_page=1 " },
    }) |case| {
        server.body = if (std.mem.eql(u8, case.channel, "beta")) try alloc.print("[{s}]", .{release}) else release;
        var source = fixture_source;
        source.channel = case.channel;
        var serving = try io.concurrent(FixtureHttp.serve, .{&server});
        defer serving.cancel(io);
        var rate: http_get.RateLimit = .{};
        try testing.expectEqualStrings("2.0", (try refresh(alloc, io, source, .{ .version = "1.0" }, url, &rate)).version);
        serving.await(io);
        const expected = try alloc.print("GET /repos/owner/project/releases{s}", .{case.target});
        try testing.expectStringStartsWith(server.request[0..server.request_len], expected);
    }
}

test "release API refresh uses loopback metadata and truncated downloads retain the installation" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(io, "client", .default_dir);
    const client = try temp.dir.openDir(io, "client", .{});
    defer client.close(io);
    try client.writeFile(io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = try Target.open(alloc, io, try temp.dir.realPathFileAlloc(io, "client", alloc), null);
    defer target.close(io);
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    var url_buffer: [96]u8 = undefined;
    const url = try server.url(&url_buffer);
    server.body = try alloc.print("{{\"name\":\"2.0\",\"assets\":[{{\"name\":\"client.zip\",\"browser_download_url\":\"{s}/client.zip\",\"size\":10}}]}}", .{url});
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    var rate: http_get.RateLimit = .{};
    const release = try refresh(alloc, io, fixture_source, .{ .version = "1.0", .asset_name = "client.zip" }, url, &rate);
    serving.await(io);
    try testing.expectEqualStrings("2.0", release.version);
    server.body = "truncated";
    server.extra_length = 100;
    serving = try io.concurrent(FixtureHttp.serve, .{&server});
    if (install(alloc, io, target, fixture_source, release, false)) |_| return error.TestUnexpectedResult else |_| {}
    serving.await(io);
    try testing.expectEqualStrings("1.0", (try target.read(alloc, io, fixture_source)).version);
    try testing.expectError(error.FileNotFound, target.parent.statFile(io, target.backup, .{}));
}

test "client handlers refresh cached releases install restart and roll back through injected services" {
    const manager = @import("update_manager.zig");
    const Restart = struct {
        calls: usize = 0,
        ctx: *manager.UpdateCtx,
        fail: bool = false,
        fn run(raw: *anyopaque, _: Allocator, service: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expectEqualStrings("klipper", service);
            try testing.expect(self.ctx.commands.tryLock());
            self.ctx.commands.unlock(self.ctx.clock_io);
            try testing.expect(self.ctx.busy.load(.acquire));
            self.calls += 1;
            if (self.fail) return error.MockServiceFailure;
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const archive = try fixtureArchive(io, temp.dir, true);
    defer archive.close(io);
    try temp.dir.createDir(io, "client", .default_dir);
    const client = try temp.dir.openDir(io, "client", .{});
    defer client.close(io);
    try client.writeFile(io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var source = fixture_source;
    source.repo_path = try temp.dir.realPathFileAlloc(io, "client", alloc);
    source.managed_services = &.{"klipper"};
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(io, ":memory:");
    defer db.deinit();
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    var url_buffer: [96]u8 = undefined;
    const url = try server.url(&url_buffer);
    server.body = try alloc.print("{{\"name\":\"2.0\",\"assets\":[{{\"name\":\"client.zip\",\"browser_download_url\":\"{s}/client.zip\",\"size\":{d}}}]}}", .{ url, (try archive.stat(io)).size });
    var ctx: manager.UpdateCtx = .{ .clock_io = io, .gpa = std.heap.smp_allocator, .io = io, .bus = null, .sources = &.{source}, .store = db.dataStore(), .github_api_base = url };
    defer ctx.deinit();
    var restart: Restart = .{ .ctx = &ctx };
    ctx.restart_service = Restart.run;
    ctx.service_ctx = &restart;
    const params = try std.json.parseFromSliceLeaky(std.json.Value, alloc, "{\"name\":\"client\"}", .{});
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    const refreshed = try manager.handleRefresh(&ctx, params, alloc);
    serving.await(io);
    const info = refreshed.object.get("version_info").?.object.get("client").?.object;
    try testing.expectEqualStrings("2.0", info.get("remote_version").?.string);
    server.file = archive;
    serving = try io.concurrent(FixtureHttp.serve, .{&server});
    try testing.expectEqualStrings("ok", (try manager.handleUpdateClient(&ctx, params, alloc)).string);
    serving.await(io);
    try testing.expectEqual(@as(usize, 1), restart.calls);
    const payload = try manager.handleStatus(&ctx, .null, alloc);
    const installed_info = payload.object.get("version_info").?.object.get("client").?.object;
    try testing.expectEqualStrings("2.0", installed_info.get("version").?.string);
    try testing.expectEqualStrings("1.0", installed_info.get("rollback_version").?.string);
    _ = try manager.handleUpdateClient(&ctx, params, alloc);
    try testing.expectEqual(@as(usize, 1), restart.calls);
    _ = try manager.handleRollback(&ctx, params, alloc);
    try testing.expectEqual(@as(usize, 2), restart.calls);
    restart.fail = true;
    serving = try io.concurrent(FixtureHttp.serve, .{&server});
    try testing.expectError(error.MockServiceFailure, manager.handleUpdateClient(&ctx, params, alloc));
    serving.await(io);
    try testing.expect(!ctx.busy.load(.acquire));
    restart.fail = false;
    _ = try manager.handleRollback(&ctx, params, alloc);
    restart.fail = true;
    try testing.expectError(error.MockServiceFailure, manager.handleRollback(&ctx, params, alloc));
    try testing.expect(!ctx.busy.load(.acquire));
    restart.fail = false;
    _ = try manager.handleRollback(&ctx, params, alloc);
    const final = try manager.handleStatus(&ctx, .null, alloc);
    try testing.expectEqualStrings("1.0", final.object.get("version_info").?.object.get("client").?.object.get("version").?.string);

    // The files are live once installed: a store that rejects the record must
    // not keep the service on the old version.
    const datastore = @import("../store/datastore.zig");
    var failing = db.dataStore().vtable.*;
    failing.insertItem = struct {
        fn run(_: *anyopaque, _: Allocator, _: [:0]const u8, _: datastore.Key, _: std.json.Value) datastore.Error!void {
            return error.BackendError;
        }
    }.run;
    ctx.store = .{ .ctx = db.dataStore().ctx, .vtable = &failing };
    const calls = restart.calls;
    serving = try io.concurrent(FixtureHttp.serve, .{&server});
    try testing.expectEqualStrings("ok", (try manager.handleUpdateClient(&ctx, params, alloc)).string);
    serving.await(io);
    try testing.expectEqual(calls + 1, restart.calls);
}

test "a persistent parent symlink aborts installation without changing either tree" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const archive = try fixtureArchive(io, temp.dir, true);
    defer archive.close(io);
    try temp.dir.createDir(io, "client", .default_dir);
    try temp.dir.createDir(io, "outside", .default_dir);
    try temp.dir.writeFile(io, .{ .sub_path = "outside/theme", .data = "outside data" });
    const client = try temp.dir.openDir(io, "client", .{});
    defer client.close(io);
    try client.writeFile(io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    try client.symLink(io, "../outside", "settings", .{ .is_directory = true });
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = try Target.open(alloc, io, try temp.dir.realPathFileAlloc(io, "client", alloc), null);
    defer target.close(io);
    var source = fixture_source;
    source.persistent_files = &.{"settings/theme"};
    var server = try FixtureHttp.init(io);
    defer server.server.deinit(io);
    server.file = archive;
    var url_buffer: [96]u8 = undefined;
    var serving = try io.concurrent(FixtureHttp.serve, .{&server});
    defer serving.cancel(io);
    if (install(alloc, io, target, source, .{ .version = "2.0", .url = try server.url(&url_buffer) }, false)) |_| return error.TestUnexpectedResult else |_| {}
    serving.await(io);
    try testing.expectEqualStrings("1.0", (try target.read(alloc, io, source)).version);
    try testing.expectEqualStrings("outside data", try readText(alloc, io, temp.dir, "outside/theme"));
    try testing.expectError(error.FileNotFound, target.parent.statFile(io, target.backup, .{}));
}

test "fuzz install refusal and rollback preserve validated directories" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            try temp.dir.createDir(testing.io, "client", .default_dir);
            try temp.dir.writeFile(testing.io, .{ .sub_path = "client/release_info.json", .data = fixture_v1 });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const target = try Target.open(alloc, testing.io, try temp.dir.realPathFileAlloc(testing.io, "client", alloc), null);
            defer target.close(testing.io);
            const manager = @import("update_manager.zig");
            var source = fixture_source;
            source.repo_path = try temp.dir.realPathFileAlloc(testing.io, "client", alloc);
            var ctx: manager.UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .io = testing.io, .bus = null, .sources = &.{source} };
            defer ctx.deinit();
            const params = try std.json.parseFromSliceLeaky(std.json.Value, alloc, "{\"name\":\"client\"}", .{});
            try testing.expectError(error.InvalidRelease, install(alloc, testing.io, target, fixture_source, .{ .version = "2.0", .url = "file:///forbidden" }, false));
            if (smith.value(bool)) {
                try target.parent.createDir(testing.io, target.backup, .default_dir);
                const backup = try target.parent.openDir(testing.io, target.backup, .{});
                defer backup.close(testing.io);
                try backup.writeFile(testing.io, .{ .sub_path = "release_info.json", .data = fixture_v2 });
                _ = try manager.handleRollback(&ctx, params, alloc);
                try testing.expectEqualStrings("2.0", (try target.read(alloc, testing.io, fixture_source)).version);
            } else {
                try testing.expectError(error.FileNotFound, manager.handleRollback(&ctx, params, alloc));
                try testing.expectEqualStrings("1.0", (try target.read(alloc, testing.io, fixture_source)).version);
            }
            try testing.expect(!ctx.busy.load(.acquire));
        }
    }.run, .{});
}

test "failed publication restores the current install and its previous rollback copy" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, "client", .default_dir);
    try temp.dir.writeFile(testing.io, .{ .sub_path = "client/release_info.json", .data = fixture_v1 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const target = try Target.open(alloc, testing.io, try temp.dir.realPathFileAlloc(testing.io, "client", alloc), null);
    defer target.close(testing.io);
    try target.parent.createDir(testing.io, target.backup, .default_dir);
    const backup = try target.parent.openDir(testing.io, target.backup, .{});
    defer backup.close(testing.io);
    try backup.writeFile(testing.io, .{ .sub_path = "release_info.json", .data = fixture_v2 });
    try temp.dir.createDir(testing.io, "stage", .default_dir);
    const stage = try temp.dir.openDir(testing.io, "stage", .{});
    defer stage.close(testing.io);
    var cleanup = true;
    try testing.expectError(error.FileNotFound, publish(testing.io, target, stage, true, &cleanup));
    try testing.expect(cleanup);
    try testing.expectEqualStrings("1.0", (try target.read(alloc, testing.io, fixture_source)).version);
    const restored = try target.parent.openDir(testing.io, target.backup, .{});
    defer restored.close(testing.io);
    try testing.expectEqualStrings("2.0", (try installed(alloc, testing.io, restored, fixture_source)).version);
}

test "a missing persistent path that names several existing ones is recognized" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "" });
    for ([_][]const u8{ "config.json theme", "theme\tconfig.json" }) |path| try testing.expect(try namesSeveral(testing.io, temp.dir, path));
    for ([_][]const u8{ "my theme", "theme", "/etc .. .", "" }) |path| try testing.expect(!try namesSeveral(testing.io, temp.dir, path));
}

test "fuzz namesSeveral finds the one file that exists" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            try temp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "" });
            var path: [12]u8 = undefined;
            smith.bytesWithHash(&path, 0);
            for (&path) |*byte| byte.* = "a b/.\x00\t\xff"[byte.* % 8];
            var expected = false;
            var parts = std.mem.tokenizeAny(u8, &path, " \t");
            while (parts.next()) |part| expected = expected or std.mem.eql(u8, part, "a");
            try testing.expectEqual(expected, try namesSeveral(testing.io, temp.dir, &path));
        }
    }.run, .{});
}

test "fuzz persistent copies enforce byte budgets and preserve arbitrary contents" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            var bytes: [256]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const count = smith.valueRangeAtMost(u16, 0, bytes.len);
            try temp.dir.createDir(testing.io, "src", .default_dir);
            try temp.dir.createDir(testing.io, "dest", .default_dir);
            const src = try temp.dir.openDir(testing.io, "src", .{});
            defer src.close(testing.io);
            const dest = try temp.dir.openDir(testing.io, "dest", .{});
            defer dest.close(testing.io);
            try src.writeFile(testing.io, .{ .sub_path = "file", .data = bytes[0..count] });
            var budget: u64 = count;
            var entries: usize = 0;
            try copyPersistent(testing.io, testing.allocator, src, dest, "file", &budget, &entries, 0);
            try testing.expectEqual(@as(u64, 0), budget);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try testing.expectEqualSlices(u8, bytes[0..count], try readText(arena.allocator(), testing.io, dest, "file"));
            if (count > 0) {
                budget = count - 1;
                try testing.expectError(error.ReleaseTooLarge, copyPersistent(testing.io, testing.allocator, src, dest, "file", &budget, &entries, 0));
            }
        }
    }.run, .{});
}

test "fuzz publication restores failures and keeps completed versions" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            try temp.dir.createDir(testing.io, "client", .default_dir);
            try temp.dir.createDir(testing.io, "stage", .default_dir);
            try temp.dir.writeFile(testing.io, .{ .sub_path = "client/release_info.json", .data = fixture_v1 });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const target = try Target.open(alloc, testing.io, try temp.dir.realPathFileAlloc(testing.io, "client", alloc), null);
            defer target.close(testing.io);
            const stage = try temp.dir.openDir(testing.io, "stage", .{});
            defer stage.close(testing.io);
            const has_backup = smith.value(bool);
            if (has_backup) {
                try target.parent.createDir(testing.io, target.backup, .default_dir);
                const backup = try target.parent.openDir(testing.io, target.backup, .{});
                defer backup.close(testing.io);
                try backup.writeFile(testing.io, .{ .sub_path = "release_info.json", .data = fixture_v2 });
            }
            const succeeds = smith.value(bool);
            if (succeeds) {
                try stage.createDir(testing.io, "new", .default_dir);
                try stage.writeFile(testing.io, .{ .sub_path = "new/release_info.json", .data = fixture_v2 });
            }
            var cleanup = true;
            if (succeeds) {
                try publish(testing.io, target, stage, has_backup, &cleanup);
            } else try testing.expectError(error.FileNotFound, publish(testing.io, target, stage, has_backup, &cleanup));
            try testing.expectEqualStrings(if (succeeds) "2.0" else "1.0", (try target.read(alloc, testing.io, fixture_source)).version);
            try testing.expect(cleanup);
        }
    }.run, .{});
}

test "fuzz release HTTP URLs reject unsupported schemes before making a connection" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            const file = try temp.dir.createFile(testing.io, "download", .{});
            defer file.close(testing.io);
            var bytes: [64]u8 = undefined;
            @memcpy(bytes[0.."unsupported:".len], "unsupported:");
            smith.bytesWithHash(bytes["unsupported:".len..], 0);
            if (downloadRequest(testing.allocator, testing.io, &bytes, file)) |_| return error.TestUnexpectedResult else |_| {}
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var bad = fixture_source;
            bad.owner = "../invalid";
            var rate: http_get.RateLimit = .{};
            try testing.expectError(error.InvalidRelease, refresh(arena.allocator(), testing.io, bad, .{ .version = "1.0" }, "file:///invalid", &rate));
        }
    }.run, .{});
}

test "fuzz malformed ZIP archives fail inside a private directory" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            var bytes: [1024]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            // Half the iterations mutate a valid archive so the
            // central-directory walk, filename/type checks and CRC and
            // inflate paths are reached, not only the EOCD rejection.
            // Mutations are bounded (one byte flip, occasional truncation)
            // so decompression stays small: extract caps total output at
            // max_expanded and streamExact64 caps each entry.
            if (smith.value(bool)) {
                const archive = try fixtureArchive(testing.io, temp.dir, smith.value(bool));
                archive.close(testing.io);
                const valid = try temp.dir.readFileAlloc(testing.io, "bundle.zip", testing.allocator, .limited(bytes.len));
                defer testing.allocator.free(valid);
                if (valid.len == 0) return;
                const keep = if (smith.value(bool))
                    smith.valueRangeAtMostWithHash(u16, 0, @intCast(valid.len), 1)
                else
                    valid.len;
                @memcpy(bytes[0..keep], valid[0..keep]);
                if (keep > 0) {
                    const at = smith.valueRangeAtMostWithHash(u16, 0, @intCast(keep - 1), 2);
                    bytes[at] ^= smith.valueWithHash(u8, 3);
                }
                smith.bytesWithHash(bytes[keep..], 4);
                const file = try temp.dir.createFile(testing.io, "bad.zip", .{ .read = true, .truncate = true });
                defer file.close(testing.io);
                try file.writeStreamingAll(testing.io, &bytes);
                try temp.dir.createDir(testing.io, "out", .default_dir);
                const out = try temp.dir.openDir(testing.io, "out", .{});
                defer out.close(testing.io);
                extract(testing.io, file, out) catch |err| switch (err) {
                    error.FileNotFound => return error.TestUnexpectedResult,
                    else => {},
                };
                // Check what extraction left behind: every regular file in
                // `out` must be a plain file strictly inside it whose contents
                // match the bytes the archive claimed. On error `extract` may
                // leave earlier entries behind (callers install into a private
                // staging dir, never the live tree). So after success and after
                // an error, this checks only that nothing escapes, nothing is a
                // link and the contents are true.
                var stack: std.ArrayList(Io.Dir) = .empty;
                defer {
                    for (stack.items) |d| d.close(testing.io);
                    stack.deinit(testing.allocator);
                }
                try stack.append(testing.allocator, try out.openDir(testing.io, ".", .{ .iterate = true }));
                var prefix: std.ArrayList(u8) = .empty;
                defer prefix.deinit(testing.allocator);
                while (stack.items.len > 0) {
                    const dir = stack.items[stack.items.len - 1];
                    var it = dir.iterate();
                    const entry = try it.next(testing.io) orelse {
                        _ = stack.pop();
                        continue;
                    };
                    try testing.expect(entry.name.len > 0);
                    try testing.expect(!std.mem.eql(u8, entry.name, ".") and !std.mem.eql(u8, entry.name, ".."));
                    try testing.expect(std.mem.findScalar(u8, entry.name, 0) == null);
                    try testing.expect(std.mem.findScalar(u8, entry.name, '/') == null);
                    const saved = prefix.items.len;
                    defer prefix.shrinkRetainingCapacity(saved);
                    if (saved > 0) try prefix.append(testing.allocator, '/');
                    try prefix.appendSlice(testing.allocator, entry.name);
                    const st = try dir.statFile(testing.io, entry.name, .{ .follow_symlinks = false });
                    switch (st.kind) {
                        .file => {
                            try testing.expect(st.size <= max_expanded);
                            const body = try readText(testing.allocator, testing.io, dir, entry.name);
                            defer testing.allocator.free(body);
                            try testing.expectEqual(body.len, st.size);
                        },
                        .directory => try stack.append(testing.allocator, try dir.openDir(testing.io, entry.name, .{ .iterate = true, .follow_symlinks = false })),
                        else => return error.TestUnexpectedResult,
                    }
                }
                return;
            }
            const file = try temp.dir.createFile(testing.io, "bad.zip", .{ .read = true });
            defer file.close(testing.io);
            try file.writeStreamingAll(testing.io, &bytes);
            try temp.dir.createDir(testing.io, "out", .default_dir);
            const out = try temp.dir.openDir(testing.io, "out", .{});
            defer out.close(testing.io);
            extract(testing.io, file, out) catch {};
            try testing.expectError(error.FileNotFound, temp.dir.statFile(testing.io, "outside", .{}));
        }
    }.run, .{});
}

test "release metadata selects the named ZIP and reads a Moonraker download cache" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const body = "[{\"name\":\"2.0\",\"assets\":[{\"name\":\"other.zip\",\"browser_download_url\":\"https://example.invalid/other.zip\",\"size\":12},{\"name\":\"client.zip\",\"browser_download_url\":\"http://127.0.0.1/client.zip\",\"size\":42}]}]";
    const release = try parseRelease(alloc, body, "client.zip");
    try testing.expectEqualStrings("2.0", release.version);
    try testing.expectEqual(@as(u64, 42), release.size);
    try testing.expectEqualStrings("http://127.0.0.1/client.zip", release.url);
    try testing.expectError(error.ReleaseAssetMissing, parseRelease(alloc, body, "missing.zip"));
    const tagged = "{\"tag_name\":\"v2.1.0\",\"name\":\"Release 2.1\",\"assets\":[{\"name\":\"client.zip\",\"browser_download_url\":\"http://127.0.0.1/client.zip\",\"size\":42}]}";
    try testing.expectEqualStrings("v2.1.0", (try parseRelease(alloc, tagged, "client.zip")).version);
    const empty_tag = "{\"tag_name\":\"\",\"name\":\"2.1\",\"assets\":[{\"name\":\"client.zip\",\"browser_download_url\":\"http://127.0.0.1/client.zip\",\"size\":42}]}";
    try testing.expectError(error.InvalidRelease, parseRelease(alloc, empty_tag, "client.zip"));
    const cache = try std.json.parseFromSliceLeaky(std.json.Value, alloc, "{\"remote_version\":\"2.0\",\"dl_info\":[\"http://127.0.0.1/a.zip\",\"application/zip\",42]}", .{});
    try testing.expectEqual(@as(u64, 42), cachedRelease(cache).?.size);
    try testing.expect(cachedRelease(.null) == null);
    try testing.expect(!urlAllowed("file:///etc/passwd"));
    try testing.expect(urlAllowed("https://example.invalid/a.zip"));
    try testing.expect(urlAllowed("http://127.0.0.1/a.zip"));
    try testing.expect(urlAllowed("http://[::1]/a.zip"));
    try testing.expect(!urlAllowed("http://example.invalid/a.zip"));
    try testing.expect(!urlAllowed("http://192.168.1.9/a.zip"));
    try testing.expect(!urlAllowed("http://localhost/a.zip"));
    try testing.expect(!repoPartValid("../escape"));
}

test "relative update paths reject links traversal and reserved Git directories" {
    for ([_][]const u8{ "", "/absolute", "../escape", "a/../b", "a//b", "a\\b", ".git/config", "a/./b", "a/", "a\x00b" }) |path| try testing.expect(!validRelative(path));
    try testing.expect(validRelative("settings/theme.json"));
}

test "installed releases validate identity and persistent copies reject symlinks" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, "client", .default_dir);
    const client = try temp.dir.openDir(testing.io, "client", .{});
    defer client.close(testing.io);
    try client.writeFile(testing.io, .{ .sub_path = "release_info.json", .data = fixture_v1 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectEqualStrings("1.0", (try installed(alloc, testing.io, client, fixture_source)).version);
    var wrong = fixture_source;
    wrong.owner = "another";
    try testing.expectError(error.InvalidRelease, installed(alloc, testing.io, client, wrong));
    try client.symLink(testing.io, "release_info.json", "link", .{});
    try temp.dir.createDir(testing.io, "output", .default_dir);
    const output = try temp.dir.openDir(testing.io, "output", .{});
    defer output.close(testing.io);
    var bytes: u64 = 1024;
    var entries: usize = 0;
    try testing.expectError(error.UnsafePersistentFile, copyPersistent(testing.io, testing.allocator, client, output, "link", &bytes, &entries, 0));
    try copyPersistent(testing.io, testing.allocator, client, output, "release_info.json", &bytes, &entries, 0);
    try testing.expectEqualStrings(fixture_v1, try readText(alloc, testing.io, output, "release_info.json"));
    try client.createDir(testing.io, ".git", .default_dir);
    try testing.expectError(error.GitDirectory, installed(alloc, testing.io, client, fixture_source));
}

test "a missing host path resolves inside the Forge-X chroot" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    // The configured path must be absent on the runner. /root exists on CI.
    try temp.dir.createDirPath(testing.io, "chroot/phobos-missing/www/fluidd");
    try temp.dir.writeFile(testing.io, .{ .sub_path = "chroot/phobos-missing/www/fluidd/release_info.json", .data = fixture_v1 });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(testing.io, "chroot", alloc);
    const configured = "/phobos-missing/www/fluidd";
    const resolved = try hostPath(alloc, testing.io, configured, root);
    try testing.expect(std.mem.endsWith(u8, resolved, "/chroot/phobos-missing/www/fluidd"));
    const present = try hostPath(alloc, testing.io, root, "/missing");
    try testing.expectEqualStrings(root, present);
    try testing.expectError(error.FileNotFound, hostPath(alloc, testing.io, "/phobos-missing/www/absent", root));
}

test "web manifest fallback and configured home symlinks resolve to a checked target" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.createDir(testing.io, "fluidd", .default_dir);
    try temp.dir.writeFile(testing.io, .{ .sub_path = "fluidd/.version", .data = "v1.37.7\n" });
    try temp.dir.writeFile(testing.io, .{ .sub_path = "fluidd/manifest.webmanifest", .data = "{\"name\":\"Fluidd\"}" });
    try temp.dir.symLink(testing.io, "fluidd", "alias", .{ .is_directory = true });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("HOME", try temp.dir.realPathFileAlloc(testing.io, ".", alloc));
    const target = try Target.open(alloc, testing.io, "~/alias", &environment);
    defer target.close(testing.io);
    try testing.expectEqualStrings("fluidd", target.name);
    const source: Source = .{ .name = "fluidd", .type = .web, .owner = "fluidd-core", .repo_name = "fluidd" };
    try testing.expectEqualStrings("v1.37.7", (try target.read(alloc, testing.io, source)).version);
    try testing.expectError(error.InvalidPath, Target.open(alloc, testing.io, "~/alias", null));
    try testing.expectError(error.InvalidPath, Target.open(alloc, testing.io, "/", null));
}

test "fuzz release and cached metadata remains bounded" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var bytes: [1024]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const body = bytes[0..smith.valueRangeAtMost(u16, 0, bytes.len)];
            _ = validRelative(body);
            _ = urlAllowed(body);
            _ = repoPartValid(body);
            _ = parseRelease(alloc, body, "") catch {};
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{}) catch return;
            _ = cachedRelease(parsed);
        }
    }.run, .{});
}

test "fuzz structured release metadata preserves selection and URL invariants" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var version_buf: [24]u8 = undefined;
            smith.bytesWithHash(&version_buf, 1);
            const version = version_buf[0..smith.valueRangeAtMostWithHash(u16, 1, version_buf.len, 2)];
            const asset_names = [_][]const u8{ "client.zip", "other.zip", "x.ZIP", "noext", "" };
            const asset_name = asset_names[smith.valueWithHash(u8, 3) % asset_names.len];
            const urls = [_][]const u8{ "https://example.invalid/a.zip", "http://127.0.0.1/a.zip", "file:///etc/passwd", "https://user@example.invalid/a.zip", "ftp://example.invalid/a.zip", "" };
            const url = urls[smith.valueWithHash(u8, 4) % urls.len];
            const sizes = [_]i64{ 42, 0, -1, @as(i64, @intCast(max_archive)), @as(i64, @intCast(max_archive)) + 1 };
            const size = sizes[smith.valueWithHash(u8, 5) % sizes.len];
            var asset: std.json.ObjectMap = .empty;
            try asset.put(alloc, "name", .{ .string = asset_name });
            try asset.put(alloc, "browser_download_url", .{ .string = url });
            try asset.put(alloc, "size", .{ .integer = size });
            var other: std.json.ObjectMap = .empty;
            try other.put(alloc, "name", .{ .string = "other.zip" });
            try other.put(alloc, "browser_download_url", .{ .string = "https://example.invalid/other.zip" });
            try other.put(alloc, "size", .{ .integer = 12 });
            var assets: std.json.Array = .init(alloc);
            try assets.append(.{ .object = asset });
            try assets.append(.{ .object = other });
            var want: std.json.ObjectMap = .empty;
            try want.put(alloc, "name", .{ .string = version });
            try want.put(alloc, "assets", .{ .array = assets });
            var doc: std.json.Value = .{ .object = want };
            if (smith.valueWithHash(u8, 6) % 2 == 0) {
                var root: std.json.Array = .init(alloc);
                try root.append(doc);
                doc = .{ .array = root };
            }
            const body = try std.json.Stringify.valueAlloc(alloc, doc, .{});
            _ = cachedRelease(doc);
            if (parseRelease(alloc, body, asset_name)) |release| {
                try testing.expectEqualStrings(version, release.version);
                try testing.expect(urlAllowed(release.url));
                try testing.expect(release.size > 0 and release.size <= max_archive);
                try testing.expect(release.url.len > 0);
                const again = try parseRelease(alloc, body, asset_name);
                try testing.expectEqualStrings(release.url, again.url);
                try testing.expectEqual(release.size, again.size);
            } else |err| switch (err) {
                error.InvalidRelease, error.ReleaseTooLarge, error.ReleaseAssetMissing => {},
                else => return err,
            }
            if (parseRelease(alloc, body, "")) |release| {
                try testing.expect(urlAllowed(release.url));
                try testing.expect(release.size > 0 and release.size <= max_archive);
            } else |err| switch (err) {
                error.InvalidRelease, error.ReleaseTooLarge, error.ReleaseAssetMissing => {},
                else => return err,
            }
        }
    }.run, .{});
}

test "fuzz installed metadata cannot follow a release-info symlink" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            var body: [128]u8 = undefined;
            smith.bytesWithHash(&body, 0);
            try temp.dir.writeFile(testing.io, .{ .sub_path = "info", .data = &body });
            try temp.dir.symLink(testing.io, "info", "release_info.json", .{});
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            if (installed(arena.allocator(), testing.io, temp.dir, fixture_source)) |_| return error.TestUnexpectedResult else |_| {}
        }
    }.run, .{});
}
