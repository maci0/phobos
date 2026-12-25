//! Print-start configuration: profile-selected print macro, Forge-X
//! packaged-file handling, and filename sanitizing for `SDCARD_PRINT_FILE`.
//!
//! Split out of `printer.zig` so `file_manager`, `job_queue` and `printer`
//! can share one `PrintConfig` value (set identically by `App`) without
//! importing each other for the type. `printer.zig` re-exports
//! `PrintConfig`; `startPrint` lives in `print_start.zig` (it needs a live
//! KlippyCtx, which would cycle back through `job_queue` here).

const std = @import("std");
const Profile = @import("../compat.zig").Profile;
const max_printer_config_bytes = 4 * 1024 * 1024;
const max_variables_config_bytes = 1024 * 1024;

/// Sanitize a print filename for embedding in a Klippy `SDCARD_PRINT_FILE
/// FILENAME="..."` gcode command: strip a single leading '/', then escape
/// backslashes and double-quotes (`\` → `\\`, `"` → `\"`).
/// Order matters: escaping only quotes (as a bare `replace('"', '\\"')`)
/// leaves a literal backslash in the name free for Klippy's quoted-string
/// parser to consume (`a\"b.gcode` would end the string early), and a
/// filename ending in `\` would escape the closing quote.
/// Returns a slice owned by `alloc`.
pub fn sanitizePrintFilename(alloc: std.mem.Allocator, filename: []const u8) ![]u8 {
    const stripped = if (std.mem.startsWith(u8, filename, "/")) filename[1..] else filename;
    const no_backslash = try std.mem.replaceOwned(u8, alloc, stripped, "\\", "\\\\");
    defer alloc.free(no_backslash);
    return std.mem.replaceOwned(u8, alloc, no_backslash, "\"", "\\\"");
}

pub const PrintConfig = struct {
    profile: Profile = .moonraker,
    io: ?std.Io = null,
    root: []const u8 = "",
    /// Forge-X gcodes directory. A `.gcode.3mf` start prints the extracted
    /// sibling when the archive is not itself a printable file.
    gcodes: []const u8 = "",

    /// The file Klipper should load. Forge-X extracts `name.gcode.3mf` to
    /// `name.gcode` and does not keep the archive, so a client that repeats
    /// the upload name is aimed at that extracted file.
    pub fn printFilename(self: PrintConfig, alloc: std.mem.Allocator, filename: []const u8) ![]const u8 {
        if (self.profile != .forge_x or !@import("gcode_3mf.zig").isPackaged(filename)) return filename;
        if (self.io == null or self.gcodes.len == 0) return filename;
        const stripped = if (std.mem.startsWith(u8, filename, "/")) filename[1..] else filename;
        if (try self.gcodeFile(stripped)) return filename;
        const extracted = stripped[0 .. stripped.len - 4];
        if (try self.gcodeFile(extracted)) return try alloc.dupe(u8, extracted);
        return filename;
    }

    fn gcodeFile(self: PrintConfig, rel: []const u8) !bool {
        if (rel.len == 0) return false;
        // Only decides which name Klipper gets, but never probe outside gcodes.
        var parts = std.mem.splitScalar(u8, rel, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
        const io = self.io orelse return false;
        var dir = std.Io.Dir.cwd().openDir(io, self.gcodes, .{}) catch return false;
        defer dir.close(io);
        const file = dir.openFile(io, rel, .{ .follow_symlinks = false, .allow_directory = false }) catch return false;
        defer file.close(io);
        return true;
    }

    pub fn script(self: PrintConfig, alloc: std.mem.Allocator, filename: []const u8) ![]u8 {
        if (std.mem.findAny(u8, filename, "\r\n\x00") != null) return error.InvalidParams;
        const escaped = try sanitizePrintFilename(alloc, filename);
        defer alloc.free(escaped);
        var command: []const u8 = "SDCARD_PRINT_FILE";
        if (self.profile == .forge_x) {
            const io = self.io orelse return error.NotReady;
            var dir = std.Io.Dir.cwd().openDir(io, self.root, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return alloc.print("{s} FILENAME=\"{s}\"", .{ command, escaped }),
                else => return err,
            };
            defer dir.close(io);
            const config = dir.readFileAlloc(io, "printer.cfg", alloc, .limited(max_printer_config_bytes)) catch |err| switch (err) {
                error.FileNotFound => return alloc.print("{s} FILENAME=\"{s}\"", .{ command, escaped }),
                else => return err,
            };
            defer alloc.free(config);
            var lines = std.mem.splitScalar(u8, config, '\n');
            var stock = false;
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (std.mem.startsWith(u8, trimmed, "[include ")) {
                    const end = std.mem.findScalar(u8, trimmed, ']') orelse continue;
                    if (std.mem.endsWith(u8, trimmed[0 .. end + 1], "stock.cfg]")) stock = true;
                }
            }
            if (stock) {
                var leveling = false;
                if (dir.readFileAlloc(io, "mod_data/variables.cfg", alloc, .limited(max_variables_config_bytes))) |vars| {
                    defer alloc.free(vars);
                    var variables = std.mem.splitScalar(u8, vars, '\n');
                    while (variables.next()) |line| {
                        const at = std.mem.findScalar(u8, line, '=') orelse continue;
                        if (std.mem.eql(u8, std.mem.trim(u8, line[0..at], " \t\r"), "print_leveling")) {
                            var values = std.mem.tokenizeAny(u8, line[at + 1 ..], " \t\r#;");
                            leveling = std.mem.eql(u8, values.next() orelse "", "1");
                        }
                    }
                } else |err| switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    else => return err,
                }
                command = if (leveling) "LEVELING_PRINT_FILE" else "NOLEVELING_PRINT_FILE";
            }
        }
        return alloc.print("{s} FILENAME=\"{s}\"", .{ command, escaped });
    }
};

test "print profile uses stock leveling macros and rereads the configuration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "mod_data", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "printer.cfg", .data = "[include mod/stock.cfg] # stock mode\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mod_data/variables.cfg", .data = "[Variables]\nprint_leveling = 1 # enabled\n" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const config: PrintConfig = .{ .profile = .forge_x, .io = io, .root = path[0..try tmp.dir.realPath(io, &path)] };
    const leveling = try config.script(alloc, "/part.gcode");
    defer alloc.free(leveling);
    try std.testing.expectEqualStrings("LEVELING_PRINT_FILE FILENAME=\"part.gcode\"", leveling);
    try tmp.dir.writeFile(io, .{ .sub_path = "mod_data/variables.cfg", .data = "print_leveling = 0\r\n" });
    const plain = try config.script(alloc, "part.gcode");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("NOLEVELING_PRINT_FILE FILENAME=\"part.gcode\"", plain);
    try tmp.dir.writeFile(io, .{ .sub_path = "printer.cfg", .data = "# [include stock.cfg]\n[include mod/native.cfg]\n" });
    const native = try config.script(alloc, "part.gcode");
    defer alloc.free(native);
    try std.testing.expectEqualStrings("SDCARD_PRINT_FILE FILENAME=\"part.gcode\"", native);
    // Missing variables.cfg under stock mode defaults to NOLEVELING_PRINT_FILE;
    // missing printer.cfg falls back to SDCARD_PRINT_FILE.
    try tmp.dir.writeFile(io, .{ .sub_path = "printer.cfg", .data = "[include mod/stock.cfg]\n" });
    try tmp.dir.deleteFile(io, "mod_data/variables.cfg");
    const no_vars = try config.script(alloc, "part.gcode");
    defer alloc.free(no_vars);
    try std.testing.expectEqualStrings("NOLEVELING_PRINT_FILE FILENAME=\"part.gcode\"", no_vars);
    try tmp.dir.deleteFile(io, "printer.cfg");
    const no_cfg = try config.script(alloc, "part.gcode");
    defer alloc.free(no_cfg);
    try std.testing.expectEqualStrings("SDCARD_PRINT_FILE FILENAME=\"part.gcode\"", no_cfg);
    const upstream = try (PrintConfig{}).script(alloc, "part.gcode");
    defer alloc.free(upstream);
    try std.testing.expectEqualStrings(native, upstream);
}

test "a packaged Forge-X start prints the extracted gcode" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bracket.gcode", .data = "; extracted\n" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const config: PrintConfig = .{ .profile = .forge_x, .io = io, .gcodes = path[0..try tmp.dir.realPath(io, &path)] };
    const extracted = try config.printFilename(alloc, "bracket.gcode.3mf");
    defer if (extracted.ptr != "bracket.gcode.3mf".ptr) alloc.free(extracted);
    try std.testing.expectEqualStrings("bracket.gcode", extracted);
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/v1..2.gcode", .data = "; extracted\n" });
    const nested = try config.printFilename(alloc, "/sub/v1..2.gcode.3mf");
    defer if (nested.ptr != "/sub/v1..2.gcode.3mf".ptr) alloc.free(nested);
    try std.testing.expectEqualStrings("sub/v1..2.gcode", nested);
    const outside = try config.printFilename(alloc, "sub/../../bracket.gcode.3mf");
    try std.testing.expectEqualStrings("sub/../../bracket.gcode.3mf", outside);
    const plain = try config.printFilename(alloc, "bracket.gcode");
    try std.testing.expectEqualStrings("bracket.gcode", plain);
    const missing = try config.printFilename(alloc, "other.gcode.3mf");
    try std.testing.expectEqualStrings("other.gcode.3mf", missing);
    const stock = try (PrintConfig{}).printFilename(alloc, "bracket.gcode.3mf");
    try std.testing.expectEqualStrings("bracket.gcode.3mf", stock);
}

test "fuzz print scripts retain filename escaping" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const value = (PrintConfig{}).script(std.testing.allocator, &bytes) catch return;
            defer std.testing.allocator.free(value);
            try std.testing.expect(std.mem.startsWith(u8, value, "SDCARD_PRINT_FILE FILENAME=\""));
            try std.testing.expect(std.mem.findAny(u8, value, "\r\n\x00") == null);
        }
    }.run, .{});
}

test "fuzz print filename sanitizer escapes backslashes before quotes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const alloc = std.testing.allocator;
            const sanitized = try sanitizePrintFilename(alloc, &bytes);
            defer alloc.free(sanitized);
            // Pair assertion: unescaping sanitized must reproduce the input
            // minus one leading slash; a quote-escape-order bug breaks this
            // even when the output still looks plausible.
            const stripped = if (std.mem.startsWith(u8, &bytes, "/")) bytes[1..] else &bytes;
            var roundtrip: [128]u8 = undefined;
            var out: usize = 0;
            var i: usize = 0;
            while (i < sanitized.len) {
                if (sanitized[i] == '\\' and i + 1 < sanitized.len) {
                    roundtrip[out] = sanitized[i + 1];
                    out += 1;
                    i += 2;
                } else {
                    roundtrip[out] = sanitized[i];
                    out += 1;
                    i += 1;
                }
            }
            try std.testing.expectEqualSlices(u8, stripped, roundtrip[0..out]);
        }
    }.run, .{});
}
