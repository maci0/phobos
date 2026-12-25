//! confighelper.zig — configparser-compatible INI parser.
//!
//! Matches Moonraker's `confighelper.py` / Python `configparser` semantics:
//!
//!  * Sections:   [section name]  — names may contain spaces.
//!  * Options:    key: value  OR  key = value  (both separators). Option
//!                names are case-insensitive (configparser
//!                `optionxform`, Unicode `str.lower`); section names are case-sensitive. An
//!                option before any section header, a line without a
//!                separator, or a repeated option within one section of one
//!                file is a ParseError, as in Moonraker.
//!  * Comments:   lines whose first non-whitespace char is `#` or `;` are
//!                skipped entirely.  Moonraker's FileSourceWrapper ALSO
//!                strips inline comments preceded by at least one space
//!                (` #` / ` ;`), and un-escapes ` \#` / ` \;`.
//!                We reproduce that behaviour.
//!  * Multi-line: a value continues on subsequent lines that are MORE
//!                indented than the option key line (configparser semantics).
//!  * Includes:   [include <glob>] — resolved relative to the config-file
//!                dir; later writes override earlier ones (last-write wins).
//!                A file reached twice (a cycle or a repeated include) is
//!                rejected; files are matched by inode because
//!                `std.Io.File.Stat` has no device field.
//!  * Duplicate sections across files are allowed (merged); duplicate
//!                sections within the same file raise ParseError (matching
//!                Moonraker's FileSourceWrapper._parse_file).
//!
//! Deviation from raw configparser: inline comment stripping is performed by
//! Moonraker's FileSourceWrapper wrapper, not by configparser itself (which
//! has inline_comment_prefixes unset).  We match the wrapper.
const std = @import("std");
const backend = @import("backend.zig");
const error_text = @import("../util/error_text.zig");
const unicode_case = @import("../util/unicode_case.zig");

pub const ConfigError = backend.Error;
const parseBool = backend.parseBool;

/// Cap on any single config file (main file or one include). Matches the
/// largest existing config cap in the tree (printer.cfg, 4 MiB).
pub const max_config_file_bytes: usize = 4 * 1024 * 1024;

// --- Internal data model ---

const Section = struct {
    name: []const u8, // owned by alloc
    options: std.StringHashMap([]const u8), // key → value (alloc-owned)
    option_order: std.ArrayList([]const u8) = .empty, // borrows map keys
};

/// One file read by `ConfigParser.parseFile`.
pub const File = struct {
    path: []const u8, // owned by alloc
    sections: std.ArrayList([]const u8) = .empty, // borrows section names
};

/// The line being parsed, for the text of an error.
const Place = struct {
    file: ?[]const u8,
    text: []const u8,
    line: []const u8, // slice of `text`

    fn refuse(self: Place, comptime fmt: []const u8, args: anytype) ConfigError {
        const number = lineNumber(self.text, self.line.ptr - self.text.ptr);
        return error_text.fail(ConfigError.ParseError, "{s}, line {d}: " ++ fmt, .{ self.file orelse "text", number } ++ args);
    }
};

/// Number, from 1, of the line at `offset`. Lines end with LF, CR LF or CR.
fn lineNumber(text: []const u8, offset: usize) usize {
    var number: usize = 1;
    for (text[0..offset], 0..) |c, i| {
        if (c == '\r' or (c == '\n' and (i == 0 or text[i - 1] != '\r'))) number += 1;
    }
    return number;
}

/// The lines of a file. Moonraker splits a config file with `str.splitlines`,
/// which also ends a line at the rarer separators. Blank lines may be added.
const Lines = struct {
    text: []const u8,
    /// Split at LF and CR only, as `configparser` alone does.
    plain: bool,
    index: ?usize = 0,

    fn next(self: *Lines) ?[]const u8 {
        const start = self.index orelse return null;
        var i = start;
        while (i < self.text.len) {
            const size = self.separator(self.text[i..]);
            if (size > 0) {
                self.index = i + size;
                return self.text[start..i];
            }
            i += unicode_case.firstCodepointLen(self.text[i..]);
        }
        self.index = null;
        return self.text[start..];
    }

    /// Length of the separator that `rest` starts with, or 0.
    fn separator(self: Lines, rest: []const u8) usize {
        return switch (rest[0]) {
            '\n', '\r' => 1,
            0x0b, 0x0c, 0x1c...0x1e => if (self.plain) 0 else 1,
            0xc2, 0xe2 => {
                if (self.plain) return 0;
                for ([_][]const u8{ "\u{85}", "\u{2028}", "\u{2029}" }) |s| if (std.mem.startsWith(u8, rest, s)) return s.len;
                return 0;
            },
            else => 0,
        };
    }
};

// --- ConfigParser ---

/// True when the text contains x/X: std.fmt.parseFloat would read a
/// hexadecimal float Python float() rejects.
pub fn isHexFloat(text: []const u8) bool {
    return std.mem.findAny(u8, text, "xX") != null;
}

/// Python permits underscores only between decimal digits (int()/float(),
/// Nd digits included); std.fmt.parseInt otherwise accepts runs like "1__0".
pub fn validSeparators(text: []const u8) bool {
    var prev_digit = false;
    var i: usize = 0;
    while (i < text.len) {
        const len = unicode_case.firstCodepointLen(text[i..]);
        if (len == 0) {
            prev_digit = false;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch {
            prev_digit = false;
            i += 1;
            continue;
        };
        if (cp == '_') {
            if (!prev_digit) return false;
            const next_at = i + len;
            if (next_at >= text.len) return false;
            const nlen = unicode_case.firstCodepointLen(text[next_at..]);
            if (nlen == 0) return false;
            const ncp = std.unicode.utf8Decode(text[next_at..][0..nlen]) catch return false;
            if (unicode_case.decimalDigit(ncp) == null) return false;
            prev_digit = false;
        } else {
            prev_digit = unicode_case.decimalDigit(cp) != null;
        }
        i += len;
    }
    return true;
}

pub const ConfigParser = struct {
    alloc: std.mem.Allocator,
    section_order: std.ArrayList([]const u8),
    sections_map: std.StringHashMap(Section),
    /// The main file, then its includes in reading order. Empty after `parseString`.
    files: std.ArrayList(File) = .empty,
    /// Moonraker config strips inline comments; secrets INI preserves them.
    inline_comments: bool = true,
    /// Secrets INI treats include-named sections as ordinary data.
    process_includes: bool = true,
    /// Receives the option that `getInt`, `getFloat`, `getBoolean` or `reject`
    /// refused, so a loader can name it. The name is borrowed from that call.
    rejected: ?*?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator) ConfigParser {
        return .{
            .alloc = alloc,
            .section_order = .empty,
            .sections_map = std.StringHashMap(Section).init(alloc),
        };
    }

    pub fn deinit(self: *ConfigParser) void {
        // Free all section option keys and values.
        var it = self.sections_map.iterator();
        while (it.next()) |entry| {
            var oit = entry.value_ptr.options.iterator();
            while (oit.next()) |opt| {
                self.alloc.free(opt.key_ptr.*);
                self.alloc.free(opt.value_ptr.*);
            }
            entry.value_ptr.options.deinit();
            entry.value_ptr.option_order.deinit(self.alloc);
            // Section name is owned; free it.  section_order also holds a
            // pointer to the same string, so only free once here.
            self.alloc.free(entry.key_ptr.*);
        }
        self.sections_map.deinit();
        // section_order items point to already-freed strings; just free the list.
        self.section_order.deinit(self.alloc);
        for (self.files.items) |*file| {
            self.alloc.free(file.path);
            file.sections.deinit(self.alloc);
        }
        self.files.deinit(self.alloc);
    }

    // --- Public entry points ---

    /// Parse an INI string.  Include directives are silently ignored because
    /// there is no file-system context.
    pub fn parseString(
        self: *ConfigParser,
        source: []const u8,
    ) ConfigError!void {
        var visited: std.ArrayList(u64) = .empty;
        defer visited.deinit(self.alloc);
        try self.parseInner(null, source, null, &visited);
    }

    /// Parse from a file path, resolving [include ...] directives.
    pub fn parseFile(
        self: *ConfigParser,
        io: std.Io,
        file_path: []const u8,
    ) ConfigError!void {
        const data = try self.readFile(io, file_path);
        defer self.alloc.free(data);

        var visited: std.ArrayList(u64) = .empty;
        defer visited.deinit(self.alloc);

        // Record this file's inode to detect recursive includes.
        if (std.Io.Dir.cwd().statFile(io, file_path, .{}) catch null) |st| {
            visited.append(self.alloc, st.inode) catch return ConfigError.OutOfMemory;
        }
        try self.parseInner(io, data, file_path, &visited);
    }

    // --- Core parser ---

    /// `io_opt`: null when parsing a bare string (no include support).
    /// `base_file`: if non-null, the file path used for include resolution.
    /// `visited`: inodes already seen (cycle detection).
    fn parseInner(
        self: *ConfigParser,
        io_opt: ?std.Io,
        source: []const u8,
        base_file: ?[]const u8,
        visited: *std.ArrayList(u64),
    ) ConfigError!void {
        if (!std.unicode.utf8ValidateSlice(source))
            return error_text.fail(ConfigError.ParseError, "{s}: not valid UTF-8", .{base_file orelse "text"});
        const file_index = self.files.items.len;
        if (base_file) |path| {
            const owned = self.alloc.dupe(u8, path) catch return ConfigError.OutOfMemory;
            errdefer self.alloc.free(owned);
            self.files.append(self.alloc, .{ .path = owned }) catch return ConfigError.OutOfMemory;
        }
        // A UTF-8 BOM at the very start (utf-8-sig files from Windows
        // editors) is an encoding signature, not content: without stripping
        // it the first line fails the `[section]` check and the whole file
        // is a ParseError. Only the leading BOM is dropped; a BOM elsewhere
        // remains data.
        const text: []const u8 = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source;

        var current_section: ?[]const u8 = null;
        var current_key: ?[]const u8 = null;
        var current_indent: usize = 0;
        var value_parts: std.ArrayList([]const u8) = .empty;
        defer {
            // Free pending key (not yet flushed to the section map).
            if (current_key) |k| self.alloc.free(k);
            for (value_parts.items) |p| self.alloc.free(p);
            value_parts.deinit(self.alloc);
        }

        // Section names seen in this parse call (for dup detection within one file).
        var file_sections = std.StringHashMap(void).init(self.alloc);
        defer {
            var ki = file_sections.keyIterator();
            while (ki.next()) |k| self.alloc.free(k.*);
            file_sections.deinit();
        }
        // Lowercased option names seen since the current section header
        // (Moonraker rejects a duplicate option within one file).
        var section_options: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            freeKeys(self.alloc, &section_options);
            section_options.deinit(self.alloc);
        }

        var lines: Lines = .{ .text = text, .plain = !self.process_includes };
        while (lines.next()) |raw_line| {
            const place: Place = .{ .file = base_file, .text = text, .line = raw_line };
            // Expand tabs (4-space stops — Moonraker uses expandtabs(4)).
            // Stack buffer for normal lines; heap for over-long lines so a long
            // config value is never silently truncated (worst case 4× on tabs).
            var tab_stack: [4096]u8 = undefined;
            const tab_heap: ?[]u8 = if (raw_line.len * 4 + 1 > tab_stack.len)
                self.alloc.alloc(u8, raw_line.len * 4 + 1) catch return ConfigError.OutOfMemory
            else
                null;
            defer if (tab_heap) |h| self.alloc.free(h);
            const line_exp = expandTabs(raw_line, tab_heap orelse &tab_stack, 4);

            const trimmed = unicode_case.trim(line_exp);
            if (trimmed.len == 0) continue;
            if (trimmed[0] == '#' or trimmed[0] == ';') continue;

            const processed = if (self.inline_comments) stripInlineComment(line_exp) else line_exp;

            const margin = processed.len - unicode_case.trimStartWhere(processed, unicode_case.isWhitespace).len;
            const line_indent = unicode_case.codepointCount(processed[0..margin]);

            // Multi-line continuation: more indented than the key line.
            if (current_key != null and line_indent > current_indent) {
                const cont = unicode_case.trim(processed);
                const duped = self.alloc.dupe(u8, cont) catch return ConfigError.OutOfMemory;
                value_parts.append(self.alloc, duped) catch {
                    self.alloc.free(duped);
                    return ConfigError.OutOfMemory;
                };
                continue;
            }

            // Flush accumulated value before processing new line.
            if (current_key != null) {
                try self.flushOption(current_section.?, current_key.?, &value_parts);
                current_key = null;
                for (value_parts.items) |p| self.alloc.free(p);
                value_parts.clearRetainingCapacity();
            }

            const stripped = unicode_case.trim(processed);
            if (stripped.len == 0) continue;

            // Section header?
            if (stripped[0] == '[') {
                const close = std.mem.findScalar(u8, stripped, ']') orelse
                    return place.refuse("section header without ']'", .{});
                const sec_name = unicode_case.trim(stripped[1..close]);
                if (sec_name.len == 0) return place.refuse("section without a name", .{});

                // Include directive?
                if (self.process_includes and std.mem.startsWith(u8, sec_name, "include ")) {
                    const glob_pat = unicode_case.trim(sec_name[8..]);
                    if (glob_pat.len == 0) return place.refuse("include without a file name", .{});
                    if (io_opt) |io| {
                        if (base_file) |bf| {
                            try self.handleInclude(io, glob_pat, bf, visited, place);
                        }
                    }
                    current_section = null;
                    continue;
                }

                // Duplicate section within this file?
                if (file_sections.contains(sec_name)) return place.refuse("section [{s}] is already in this file", .{sec_name});
                const owned_for_set = self.alloc.dupe(u8, sec_name) catch return ConfigError.OutOfMemory;
                file_sections.put(owned_for_set, {}) catch {
                    self.alloc.free(owned_for_set);
                    return ConfigError.OutOfMemory;
                };

                // `configparser` reads up to the last bracket: [power relay[1]].
                current_section = try self.getOrCreateSection(unicode_case.trim(stripped[1..std.mem.findScalarLast(u8, stripped, ']').?]));
                if (base_file != null)
                    self.files.items[file_index].sections.append(self.alloc, current_section.?) catch return ConfigError.OutOfMemory;
                current_indent = 0;
                freeKeys(self.alloc, &section_options);
                section_options.clearRetainingCapacity();
                continue;
            }

            // Option line. configparser raises MissingSectionHeaderError for
            // an option before any header (also after an include) and
            // ParsingError for a line without a separator.
            if (current_section == null) return place.refuse("option outside a section", .{});
            const sep_idx = std.mem.findAny(u8, stripped, ":=") orelse return place.refuse("option without ':' or '='", .{});
            const key = unicode_case.trim(stripped[0..sep_idx]);
            if (key.len == 0) return place.refuse("option without a name", .{});
            const val = unicode_case.trim(stripped[sep_idx + 1 ..]);

            const owned_key = unicode_case.lower(self.alloc, key) catch return ConfigError.OutOfMemory;
            current_key = owned_key;
            const gop = section_options.getOrPut(self.alloc, current_key.?) catch return ConfigError.OutOfMemory;
            if (gop.found_existing) return place.refuse("option '{s}' is already in section [{s}]", .{ key, current_section.? });
            gop.key_ptr.* = self.alloc.dupe(u8, current_key.?) catch {
                _ = section_options.remove(current_key.?);
                return ConfigError.OutOfMemory;
            };
            current_indent = line_indent;
            const val_duped = self.alloc.dupe(u8, val) catch return ConfigError.OutOfMemory;
            value_parts.append(self.alloc, val_duped) catch {
                self.alloc.free(val_duped);
                return ConfigError.OutOfMemory;
            };
        }

        // Flush last pending option.
        if (current_key != null) {
            try self.flushOption(current_section.?, current_key.?, &value_parts);
            current_key = null; // transferred to options map; defer must not free.
        }
    }

    fn flushOption(
        self: *ConfigParser,
        section_name: []const u8,
        key: []const u8,
        value_parts: *std.ArrayList([]const u8),
    ) ConfigError!void {
        const sec = self.sections_map.getPtr(section_name) orelse return;
        const joined = std.mem.join(self.alloc, "\n", value_parts.items) catch return ConfigError.OutOfMemory;
        errdefer self.alloc.free(joined);
        if (!sec.options.contains(key)) sec.option_order.ensureUnusedCapacity(self.alloc, 1) catch return ConfigError.OutOfMemory;
        const gop = sec.options.getOrPut(key) catch return ConfigError.OutOfMemory;
        if (gop.found_existing) {
            // Overwrite: free old value and the new key (map keeps old key pointer).
            self.alloc.free(gop.value_ptr.*);
            self.alloc.free(key);
        } else sec.option_order.appendAssumeCapacity(gop.key_ptr.*);
        // If new entry, key is now owned by the map; value is set below.
        gop.value_ptr.* = joined;
    }

    fn getOrCreateSection(self: *ConfigParser, name: []const u8) ConfigError![]const u8 {
        if (self.sections_map.getKey(name)) |existing| return existing;
        const owned = self.alloc.dupe(u8, name) catch return ConfigError.OutOfMemory;
        const sec = Section{
            .name = owned,
            .options = std.StringHashMap([]const u8).init(self.alloc),
        };
        self.sections_map.put(owned, sec) catch {
            self.alloc.free(owned);
            return ConfigError.OutOfMemory;
        };
        self.section_order.append(self.alloc, owned) catch return ConfigError.OutOfMemory;
        return owned;
    }

    fn handleInclude(
        self: *ConfigParser,
        io: std.Io,
        glob_pat: []const u8,
        base_file: []const u8,
        visited: *std.ArrayList(u64),
        place: Place,
    ) ConfigError!void {
        // Moonraker expands wildcards in the last component of an absolute
        // path and in every component of a relative one.
        const absolute = std.Io.Dir.path.isAbsolute(glob_pat);
        const dir_path = std.Io.Dir.path.dirname(if (absolute) glob_pat else base_file) orelse ".";
        const pattern = if (absolute) std.Io.Dir.path.basename(glob_pat) else glob_pat;

        var paths = globExpandIo(self.alloc, io, dir_path, pattern) catch |err| return switch (err) {
            error.OutOfMemory => ConfigError.OutOfMemory,
            else => place.refuse("cannot list the files of [include {s}]: {s}", .{ glob_pat, @errorName(err) }),
        };
        defer {
            for (paths.items) |p| self.alloc.free(p);
            paths.deinit(self.alloc);
        }

        if (paths.items.len == 0) return place.refuse("no file matches [include {s}]", .{glob_pat});

        for (paths.items) |inc_path| {
            // Moonraker never forgets a visited file: a cycle or a second
            // include of the same file is an error.
            const st = std.Io.Dir.cwd().statFile(io, inc_path, .{}) catch |err|
                return place.refuse("cannot read {s}: {s}", .{ inc_path, @errorName(err) });
            const inode: u64 = st.inode;
            for (visited.items) |v| {
                if (v == inode) return place.refuse("{s} is already included", .{inc_path});
            }
            visited.append(self.alloc, inode) catch return ConfigError.OutOfMemory;

            const data = try self.readFile(io, inc_path);
            defer self.alloc.free(data);
            try self.parseInner(io, data, inc_path, visited);
        }
    }

    /// Whole config file, owned by the caller. A missing or unreadable file
    /// is a ParseError; allocation failure stays OutOfMemory. Bounded like
    /// every other config read in the tree (printer.cfg caps at 4 MiB): an
    /// unbounded read turns a corrupt/huge config into an unbounded alloc.
    fn readFile(self: *ConfigParser, io: std.Io, path: []const u8) ConfigError![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, path, self.alloc, .limited(max_config_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => ConfigError.OutOfMemory,
            else => error_text.fail(ConfigError.ParseError, "cannot read {s}: {s}", .{ path, @errorName(err) }),
        };
    }

    // --- Accessors ---

    /// Option names match case-insensitively (configparser
    /// `optionxform` = Unicode `str.lower`, so "CAFÉ" matches "café").
    pub fn get(self: *const ConfigParser, section: []const u8, option: []const u8) ?[]const u8 {
        const sec = self.sections_map.get(section) orelse return null;
        // Names of ordinary length need no heap, so a lookup cannot fail.
        var buf: [256]u8 = undefined;
        var stack: std.heap.BufferFirstAllocator = .init(&buf, self.alloc);
        const lowered = unicode_case.lower(stack.allocator(), option) catch return null;
        defer stack.allocator().free(lowered);
        return sec.options.get(lowered);
    }

    pub fn hasSection(self: *const ConfigParser, section: []const u8) bool {
        return self.sections_map.contains(section);
    }

    pub fn hasOption(self: *const ConfigParser, section: []const u8, option: []const u8) bool {
        return self.get(section, option) != null;
    }

    pub fn getInt(self: *const ConfigParser, section: []const u8, option: []const u8) ConfigError!i64 {
        const raw = self.get(section, option) orelse return ConfigError.NoOption;
        return parseInt(raw) catch |err| self.refuse(section, option, err);
    }

    pub fn getFloat(self: *const ConfigParser, section: []const u8, option: []const u8) ConfigError!f64 {
        const raw = self.get(section, option) orelse return ConfigError.NoOption;
        return parseFloat(raw) catch |err| self.refuse(section, option, err);
    }

    pub fn getBoolean(self: *const ConfigParser, section: []const u8, option: []const u8) ConfigError!bool {
        const raw = self.get(section, option) orelse return ConfigError.NoOption;
        return parseBool(raw) orelse self.refuse(section, option, ConfigError.InvalidValue);
    }

    /// `reject`, with a text that names the section too (`error_text.take`).
    pub fn refuse(self: *const ConfigParser, section: []const u8, option: []const u8, err: anytype) @TypeOf(err) {
        if (@as(anyerror, err) == error.OutOfMemory) return err;
        return self.reject(option, error_text.fail(err, "[{s}] option '{s}' has an invalid value", .{ section, option }));
    }

    /// `err`, after recording `option` as its cause.
    pub fn reject(self: *const ConfigParser, option: []const u8, err: anytype) @TypeOf(err) {
        if (self.rejected) |slot| slot.* = option;
        return err;
    }

    /// The option refused since the last call.
    pub fn takeRejected(self: *const ConfigParser) ?[]const u8 {
        const slot = self.rejected orelse return null;
        defer slot.* = null;
        return slot.*;
    }

    /// Caller owns the returned slice but NOT the strings (parser-owned).
    pub fn sectionNames(self: *const ConfigParser, alloc: std.mem.Allocator) ConfigError![][]const u8 {
        return alloc.dupe([]const u8, self.section_order.items) catch ConfigError.OutOfMemory;
    }

    /// Caller owns the returned slice but NOT the strings.
    pub fn optionNames(self: *const ConfigParser, section: []const u8, alloc: std.mem.Allocator) ConfigError![][]const u8 {
        const sec = self.sections_map.get(section) orelse return ConfigError.NoSection;
        return alloc.dupe([]const u8, sec.option_order.items) catch ConfigError.OutOfMemory;
    }
};

/// The trimmed, non-empty lines of a multi-line option (Moonraker `getlist`
/// with a newline separator), each duped into `alloc`. Free with `freeLines`.
pub fn dupeLines(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |s| alloc.free(s);
        list.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = unicode_case.trim(raw);
        if (line.len == 0) continue;
        const name = try alloc.dupe(u8, line);
        errdefer alloc.free(name);
        try list.append(alloc, name);
    }
    return list.toOwnedSlice(alloc);
}

pub fn freeLines(alloc: std.mem.Allocator, lines: [][]const u8) void {
    for (lines) |s| alloc.free(s);
    alloc.free(lines);
}

// --- Private helpers ---

fn parseInt(raw: []const u8) error{InvalidValue}!i64 {
    const t = unicode_case.trim(raw);
    if (!validSeparators(t)) return error.InvalidValue;
    var buf: [256]u8 = undefined;
    const ascii = if (t.len <= buf.len) (unicode_case.asciiDigits(t, &buf) orelse t) else t;
    return std.fmt.parseInt(i64, ascii, 10) catch error.InvalidValue;
}

fn parseFloat(raw: []const u8) error{InvalidValue}!f64 {
    const t = unicode_case.trim(raw);
    if (!validSeparators(t) or isHexFloat(t)) return error.InvalidValue;
    var buf: [512]u8 = undefined;
    const ascii = if (t.len <= buf.len) (unicode_case.asciiDigits(t, &buf) orelse t) else t;
    const value = std.fmt.parseFloat(f64, ascii) catch return error.InvalidValue;
    return if (std.math.isFinite(value)) value else error.InvalidValue;
}

fn freeKeys(alloc: std.mem.Allocator, set: *std.StringHashMapUnmanaged(void)) void {
    var it = set.keyIterator();
    while (it.next()) |k| alloc.free(k.*);
}

/// `src` with tabs expanded to `tab_size` stops. Like Python's
/// `str.expandtabs`, columns count characters, not bytes, and restart at a line
/// break. `src` is valid UTF-8, and `buf` holds at least `tab_size` bytes for
/// each of its bytes.
fn expandTabs(src: []const u8, buf: []u8, tab_size: usize) []u8 {
    var len: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '\t') {
            const spaces = tab_size - col % tab_size;
            @memset(buf[len..][0..spaces], ' ');
            len += spaces;
            col += spaces;
            i += 1;
        } else {
            const size = std.unicode.utf8ByteSequenceLength(c) catch unreachable;
            @memcpy(buf[len..][0..size], src[i..][0..size]);
            len += size;
            col = if (c == '\r' or c == '\n') 0 else col + 1;
            i += size;
        }
    }
    return buf[0..len];
}

/// Cut `line` at its first ` #` or ` ;`, then unescape ` \#` and ` \;` in
/// place.
fn stripInlineComment(line: []u8) []u8 {
    var end = line.len;
    for (line, 0..) |c, i| {
        if (i > 0 and line[i - 1] == ' ' and (c == '#' or c == ';')) {
            end = i - 1;
            break;
        }
    }
    var len: usize = 0;
    for (line[0..end], 0..) |c, i| {
        if (c == '\\' and i > 0 and line[i - 1] == ' ' and i + 1 < end and (line[i + 1] == '#' or line[i + 1] == ';')) continue;
        line[len] = c;
        len += 1;
    }
    return line[0..len];
}

/// Paths matching `pattern` below `dir`, in the order Python sorts `Path`s: by
/// name, one component at a time. `*` and `?` match within a component; `**/`
/// matches any number of directories. A path is listed once. Unreadable
/// directories hold no match.
/// Caller frees paths and list.
fn globExpandIo(
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    pattern: []const u8,
) !std.ArrayList([]const u8) {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |p| alloc.free(p);
        result.deinit(alloc);
    }
    try globInto(alloc, io, dir, pattern, &result);
    std.mem.sortUnstable([]const u8, result.items, {}, pathLessThan);
    // `**/**/x` reaches the same path in several ways.
    var kept: usize = 0;
    for (result.items) |path| {
        if (kept > 0 and std.mem.eql(u8, path, result.items[kept - 1])) {
            alloc.free(path);
            continue;
        }
        result.items[kept] = path;
        kept += 1;
    }
    result.shrinkRetainingCapacity(kept);
    return result;
}

/// Order paths component by component, as Python sorts `Path` objects.
fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    const common = std.mem.findDiff(u8, a, b) orelse return false;
    if (common == a.len or common == b.len) return a.len < b.len;
    if (a[common] == '/' or b[common] == '/') return a[common] == '/';
    return a[common] < b[common];
}

fn globInto(
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    pattern: []const u8,
    out: *std.ArrayList([]const u8),
) (std.Io.Dir.Iterator.Error || std.mem.Allocator.Error)!void {
    const wildcard = std.mem.findAny(u8, pattern, "*?") orelse {
        const path = try std.Io.Dir.path.join(alloc, &.{ dir, pattern });
        errdefer alloc.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch {
            alloc.free(path);
            return;
        };
        return out.append(alloc, path);
    };
    // Literal components, the first component with a wildcard, the rest.
    const start = if (std.mem.findScalarLast(u8, pattern[0..wildcard], '/')) |slash| slash + 1 else 0;
    const end = std.mem.findScalarPos(u8, pattern, wildcard, '/') orelse pattern.len;
    const rest = std.mem.trimStart(u8, pattern[end..], "/");
    const base = try std.Io.Dir.path.join(alloc, &.{ dir, pattern[0..start] });
    defer alloc.free(base);
    // `**/` stands for any number of directories, none included. As in Python
    // it does not follow links, so the walk ends.
    const recursive = rest.len > 0 and std.mem.eql(u8, pattern[start..end], "**");
    if (recursive) try globInto(alloc, io, base, rest, out);

    var matches: std.ArrayList([]const u8) = .empty;
    defer {
        for (matches.items) |p| alloc.free(p);
        matches.deinit(alloc);
    }
    {
        var handle = std.Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return;
        defer handle.close(io);
        var it = handle.iterateAssumeFirstIteration();
        while (try it.next(io)) |entry| {
            if (recursive) {
                // Some filesystems do not report the kind with the name.
                const kind = if (entry.kind == .unknown) (handle.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind else entry.kind;
                if (kind != .directory) continue;
            } else if (!globMatch(pattern[start..end], entry.name)) continue;
            try matches.ensureUnusedCapacity(alloc, 1);
            matches.appendAssumeCapacity(try std.Io.Dir.path.join(alloc, &.{ base, entry.name }));
        }
    }
    if (rest.len > 0) {
        for (matches.items) |match| try globInto(alloc, io, match, if (recursive) pattern[start..] else rest, out);
        return;
    }
    try out.appendSlice(alloc, matches.items);
    matches.clearRetainingCapacity();
}

fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var matched: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[n])) {
            p += 1;
            n += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            matched = n;
        } else if (star) |last| {
            p = last + 1;
            matched += 1;
            n = matched;
        } else {
            return false;
        }
    }
    return std.mem.trimStart(u8, pattern[p..], "*").len == 0;
}

// --- Tests ---

const tmp_path = @import("../testutil/tmp_path.zig");

test "parse: basic key:value and key=value" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[mysec]\nkey1: hello\nkey2 = world\n");
    try std.testing.expect(p.hasSection("mysec"));
    try std.testing.expectEqualStrings("hello", p.get("mysec", "key1").?);
    try std.testing.expectEqualStrings("world", p.get("mysec", "key2").?);
}

test "parse: CRLF line endings from Windows-edited configs" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\r\nkey: value\r\nlist:\r\n    one\r\n    two\r\n");
    try std.testing.expectEqualStrings("value", p.get("sec", "key").?);
    try std.testing.expectEqualStrings("\none\ntwo", p.get("sec", "list").?);
}

test "parse: CR line endings" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\rkey: value\rlist:\r    one\r    two\r");
    try std.testing.expectEqualStrings("value", p.get("sec", "key").?);
    try std.testing.expectEqualStrings("\none\ntwo", p.get("sec", "list").?);
}

test "parse: a section needs a name" {
    for ([_][]const u8{ "[]\n", "[ ]\nkey: value\n" }) |text| {
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        try std.testing.expectError(ConfigError.ParseError, p.parseString(text));
    }
}

test "parse: section names with spaces" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[printer kinematics]\nspeed: 100\n");
    try std.testing.expect(p.hasSection("printer kinematics"));
    try std.testing.expectEqualStrings("100", p.get("printer kinematics", "speed").?);
}

test "parse: full-line comments ignored (#)" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\n# comment\nkey: value\n");
    try std.testing.expect(!p.hasOption("sec", "# comment"));
    try std.testing.expectEqualStrings("value", p.get("sec", "key").?);
}

test "parse: full-line comments ignored (;)" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\n; semicolon comment\nkey: value\n");
    try std.testing.expectEqualStrings("value", p.get("sec", "key").?);
}

test "parse: inline hash comment stripped" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\nkey: hello world # trailing\n");
    try std.testing.expectEqualStrings("hello world", p.get("sec", "key").?);
}

test "parse: inline semicolon comment stripped" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\nkey: hello ; comment\n");
    try std.testing.expectEqualStrings("hello", p.get("sec", "key").?);
}

test "parse: escaped inline comment not stripped" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    // " \#" should become " #", not be treated as a comment.
    try p.parseString("[sec]\nkey: hello \\# not a comment\n");
    try std.testing.expectEqualStrings("hello # not a comment", p.get("sec", "key").?);
}

test "parse: multiline indented continuation" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString(
        \\[test_options]
        \\test_list:
        \\    one
        \\    two
        \\    three
    );
    const val = p.get("test_options", "test_list").?;
    var iter = std.mem.splitScalar(u8, val, '\n');
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(std.testing.allocator);
    while (iter.next()) |l| {
        const t = std.mem.trim(u8, l, &std.ascii.whitespace);
        if (t.len > 0) try parts.append(std.testing.allocator, t);
    }
    try std.testing.expectEqual(@as(usize, 3), parts.items.len);
    try std.testing.expectEqualStrings("one", parts.items[0]);
    try std.testing.expectEqualStrings("two", parts.items[1]);
    try std.testing.expectEqualStrings("three", parts.items[2]);
}

test "parse: multiple sections" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[a]\nx: 1\n[b]\ny: 2\n");
    try std.testing.expectEqualStrings("1", p.get("a", "x").?);
    try std.testing.expectEqualStrings("2", p.get("b", "y").?);
}

test "parse: missing section returns null" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[a]\nx: 1\n");
    try std.testing.expect(p.get("b", "x") == null);
}

test "parse: missing option returns null" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[a]\nx: 1\n");
    try std.testing.expect(p.get("a", "nope") == null);
}

test "getInt: valid" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\ntest_int: 1\n");
    try std.testing.expectEqual(@as(i64, 1), try p.getInt("s", "test_int"));
}

test "getInt: missing returns NoOption" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\n");
    try std.testing.expectError(ConfigError.NoOption, p.getInt("s", "missing"));
}

test "getInt: bad value returns InvalidValue" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\nv: not_a_number\n");
    try std.testing.expectError(ConfigError.InvalidValue, p.getInt("s", "v"));
}

test "getFloat: valid" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\ntest_float: 3.5\n");
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), try p.getFloat("s", "test_float"), 1e-9);
}

test "getFloat: missing returns NoOption" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\n");
    try std.testing.expectError(ConfigError.NoOption, p.getFloat("s", "missing"));
}

test "getFloat: bad value returns InvalidValue" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\nv: abc\n");
    try std.testing.expectError(ConfigError.InvalidValue, p.getFloat("s", "v"));
}

test "getBoolean: true spellings" {
    for (&[_][]const u8{ "true", "True", "TRUE", "yes", "YES", "1", "on", "ON" }) |s| {
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        const src = try std.testing.allocator.print("[s]\nv: {s}\n", .{s});
        defer std.testing.allocator.free(src);
        try p.parseString(src);
        try std.testing.expect(try p.getBoolean("s", "v") == true);
    }
}

test "getBoolean: false spellings" {
    for (&[_][]const u8{ "false", "False", "FALSE", "no", "NO", "0", "off", "OFF" }) |s| {
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        const src = try std.testing.allocator.print("[s]\nv: {s}\n", .{s});
        defer std.testing.allocator.free(src);
        try p.parseString(src);
        try std.testing.expect(try p.getBoolean("s", "v") == false);
    }
}

test "getBoolean: missing returns NoOption" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\n");
    try std.testing.expectError(ConfigError.NoOption, p.getBoolean("s", "missing"));
}

test "getBoolean: invalid returns InvalidValue" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\nv: maybe\n");
    try std.testing.expectError(ConfigError.InvalidValue, p.getBoolean("s", "v"));
}

test "hasSection / hasOption" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\nkey: val\n");
    try std.testing.expect(p.hasSection("sec"));
    try std.testing.expect(!p.hasSection("other"));
    try std.testing.expect(p.hasOption("sec", "key"));
    try std.testing.expect(!p.hasOption("sec", "other"));
    try std.testing.expect(!p.hasOption("nosec", "key"));
}

test "sectionNames: parse order preserved" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[a]\n[b]\n[c]\n");
    const names = try p.sectionNames(std.testing.allocator);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 3), names.len);
    try std.testing.expectEqualStrings("a", names[0]);
    try std.testing.expectEqualStrings("b", names[1]);
    try std.testing.expectEqualStrings("c", names[2]);
}

test "optionNames: returns all option names" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\nfoo: 1\nbar: 2\n");
    const names = try p.optionNames("sec", std.testing.allocator);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 2), names.len);
}

test "optionNames preserves insertion order across overrides and additional files" {
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.parseString("[sensor env]\nparameter_z: 1\nhistory_field_a: 2\nparameter_b: 3\n");
    try parser.parseString("[sensor env]\nparameter_z: replaced\nparameter_c: 4\n");
    const names = try parser.optionNames("sensor env", std.testing.allocator);
    defer std.testing.allocator.free(names);
    const expected = [_][]const u8{ "parameter_z", "history_field_a", "parameter_b", "parameter_c" };
    try std.testing.expectEqual(expected.len, names.len);
    for (expected, names) |want, actual| try std.testing.expectEqualStrings(want, actual);
}

test "fuzz optionNames keeps the first insertion when values are replaced" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var parser = ConfigParser.init(std.testing.allocator);
            defer parser.deinit();
            const count = smith.valueRangeAtMostWithHash(u8, 1, 16, 0);
            for (0..count) |index| {
                var buf: [80]u8 = undefined;
                const text = try std.mem.print(&buf, "[s]\np{d}: {d}\n", .{ index, index });
                try parser.parseString(text);
            }
            const replace = smith.valueRangeAtMostWithHash(u8, 0, count - 1, 1);
            var buf: [80]u8 = undefined;
            try parser.parseString(try std.mem.print(&buf, "[s]\np{d}: changed\n", .{replace}));
            const names = try parser.optionNames("s", std.testing.allocator);
            defer std.testing.allocator.free(names);
            try std.testing.expectEqual(count, names.len);
            for (names, 0..) |name, index| try std.testing.expectEqualStrings(try std.mem.print(&buf, "p{d}", .{index}), name);
        }
    }.run, .{});
}

test "optionNames: missing section returns NoSection" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[sec]\n");
    try std.testing.expectError(ConfigError.NoSection, p.optionNames("nosec", std.testing.allocator));
}

test "parse: supplemental.conf (ported from test_config.py)" {
    // Matches vendor/moonraker/tests/assets/moonraker/supplemental.conf
    const src =
        \\[prefix_sec one]
        \\
        \\[prefix_sec two]
        \\
        \\[prefix_sec three]
        \\
        \\[test_options]
        \\test_int: 1
        \\test_float: 3.5
        \\test_bool: True
        \\test_string: Hello World
        \\test_list:
        \\    one
        \\    two
        \\    three
    ;
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString(src);

    try std.testing.expect(p.hasSection("prefix_sec one"));
    try std.testing.expect(p.hasSection("prefix_sec two"));
    try std.testing.expect(p.hasSection("prefix_sec three"));
    try std.testing.expect(p.hasSection("test_options"));

    // test_config.py: TestGetString.test_get_str_exists
    try std.testing.expectEqualStrings("Hello World", p.get("test_options", "test_string").?);
    // TestGetInt.test_get_int_exists
    try std.testing.expectEqual(@as(i64, 1), try p.getInt("test_options", "test_int"));
    // TestGetFloat.test_get_float_exists
    try std.testing.expectApproxEqAbs(@as(f64, 3.5), try p.getFloat("test_options", "test_float"), 1e-9);
    // TestGetBoolean.test_get_boolean_exists
    try std.testing.expect(try p.getBoolean("test_options", "test_bool") == true);
}

test "parse: malformed section header returns ParseError" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseString("[unclosed\nkey: val\n"));
}

test "parse: invalid UTF-8 is rejected before any configuration is stored" {
    const bad = [_][]const u8{
        "[section\xff]\nkey: value\n",
        "[section]\nkey\xfe: value\n",
        "[section]\nkey: \xc3(\n",
    };
    for (bad) |source| {
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        try std.testing.expectError(ConfigError.ParseError, p.parseString(source));
        try std.testing.expectEqual(@as(usize, 0), p.sections_map.count());
    }
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[section]\nkey: température\n");
    try std.testing.expectEqualStrings("température", p.get("section", "key").?);
}

test "parseFile: invalid UTF-8 in an included file is a parse error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include child.conf]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "child.conf", .data = "[child]\nkey: \xff\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "main.conf", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseFile(io, path));
}

test "a refused file names the place and the reason" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPathFile(io, ".", &path_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "part.cfg", .data = "[a]\r\n\r\nx: 1\r\nX: 2\r\n" });
    inline for (.{
        .{ "# head\n[include part.cfg]\n", "/part.cfg, line 4: option 'X' is already in section [a]" },
        .{ "[a]\n\n[a]\n", "/main.conf, line 3: section [a] is already in this file" },
        .{ "[a\n", "/main.conf, line 1: section header without ']'" },
        .{ "[]\n", "/main.conf, line 1: section without a name" },
        .{ "\rx: 1\n", "/main.conf, line 2: option outside a section" },
        .{ "[a]\nsecret text\n", "/main.conf, line 2: option without ':' or '='" },
        .{ "[a]\n: 1\n", "/main.conf, line 2: option without a name" },
        .{ "[a]\n[include no*.cfg]\n", "/main.conf, line 2: no file matches [include no*.cfg]" },
        .{ "[include main.conf]\n", "/main.conf is already included" },
        .{ "[a]\nx: \xff\n", "/main.conf: not valid UTF-8" },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = case[0] });
        const main_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ base, "main.conf" });
        defer std.testing.allocator.free(main_path);
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        error_text.clear();
        try std.testing.expectError(ConfigError.ParseError, p.parseFile(io, main_path));
        const text = error_text.take(ConfigError.ParseError).?.text;
        try std.testing.expect(std.mem.startsWith(u8, text, base));
        try std.testing.expectStringEndsWith(text, case[1]);
    }
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseFile(io, "missing-dir/main.conf"));
    try std.testing.expectEqualStrings("cannot read missing-dir/main.conf: FileNotFound", error_text.take(ConfigError.ParseError).?.text);
}

test "files lists every file with its sections" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[a]\n[include b.cfg]\n[c]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.cfg", .data = "[b]\n[a]\nx: 1\n" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseFile(io, path_buf[0..try tmp.dir.realPathFile(io, "main.conf", &path_buf)]);
    try std.testing.expectEqual(2, p.files.items.len);
    try std.testing.expectStringEndsWith(p.files.items[0].path, "/main.conf");
    try std.testing.expectStringEndsWith(p.files.items[1].path, "/b.cfg");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "a", "c" }), p.files.items[0].sections.items);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "b", "a" }), p.files.items[1].sections.items);
}

test "parse: lines, margins and names as in Moonraker" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[power relay[1]] x\na: 1\n\u{a0}\u{a0}two\n\u{2003}three\nb: 1\u{85}c: 2\x0cd: 3\u{2028}e: \x1c 4\nf: \u{e2}\u{c2}\n");
    for ([_][2][]const u8{ .{ "a", "1\ntwo\nthree" }, .{ "b", "1" }, .{ "c", "2" }, .{ "d", "3" }, .{ "e", "\n4" }, .{ "f", "\u{e2}\u{c2}" } }) |case|
        try std.testing.expectEqualStrings(case[1], p.get("power relay[1]", case[0]).?);

    var plain = ConfigParser.init(std.testing.allocator);
    defer plain.deinit();
    plain.process_includes = false;
    try plain.parseString("[a]\nx: 1\x0cy: 2\u{2028}\n");
    try std.testing.expectEqualStrings("1\x0cy: 2", plain.get("a", "x").?);
}

test "fuzz Lines: the parts and their separators make up the text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const parts = [_][]const u8{ "a", "\n", "\r", "\x0b", "\x1e", "\u{85}", "\u{2028}", "\u{2027}", "\u{e9}" };
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 20, 0)) |_|
                w.writeAll(parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, 1)]) catch unreachable;
            const text = w.buffered();
            var lines: Lines = .{ .text = text, .plain = false };
            var end: usize = 0;
            while (lines.next()) |line| {
                try std.testing.expectEqual(@intFromPtr(text.ptr) + end, @intFromPtr(line.ptr));
                for (parts[1..7]) |s| try std.testing.expectEqual(null, std.mem.find(u8, line, s));
                end = lines.index orelse text.len;
            }
            try std.testing.expectEqual(text.len, end);
        }
    }.run, .{});
}

test "refuse names the section and option, out of memory stays unnamed" {
    var cfg = ConfigParser.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[a]\nint: x\n");
    error_text.clear();
    try std.testing.expectError(error.InvalidValue, cfg.getInt("a", "int"));
    try std.testing.expectEqualStrings("[a] option 'int' has an invalid value", error_text.take(error.InvalidValue).?.text);
    try std.testing.expectEqual(error.OutOfMemory, cfg.refuse("a", "int", error.OutOfMemory));
    try std.testing.expectEqual(null, error_text.take(error.OutOfMemory));
}

test "fuzz lineNumber: counts as splitting the text does" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            for (text) |*c| if (c.* < 64) {
                c.* = '\n';
            } else if (c.* < 128) {
                c.* = '\r';
            };
            var expected: usize = 1;
            for (0..text.len + 1) |offset| {
                try std.testing.expectEqual(expected, lineNumber(text, offset));
                if (offset == text.len) break;
                if (text[offset] == '\r' or (text[offset] == '\n' and (offset == 0 or text[offset - 1] != '\r'))) expected += 1;
            }
        }
    }.run, .{});
}

test "parse: duplicate section within same file returns ParseError" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseString("[sec]\nkey: 1\n[sec]\nkey: 2\n"));
}

test "parse: include merges two files via parseFile" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "included.conf", .data = "[included]\nfoo: from_include\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include included.conf]\n[main]\nbar: from_main\n" });

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPathFile(io, "main.conf", &path_buf);
    const main_path = path_buf[0..plen];

    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseFile(io, main_path);

    try std.testing.expect(p.hasSection("included"));
    try std.testing.expectEqualStrings("from_include", p.get("included", "foo").?);
    try std.testing.expect(p.hasSection("main"));
    try std.testing.expectEqualStrings("from_main", p.get("main", "bar").?);
}

test "parse: include glob with .inc extension merges multiple files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "part1.inc", .data = "[sec_a]\nv: 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "part2.inc", .data = "[sec_b]\nv: 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include *.inc]\n" });

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPathFile(io, "main.conf", &path_buf);
    const main_path = path_buf[0..plen];

    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseFile(io, main_path);

    try std.testing.expect(p.hasSection("sec_a"));
    try std.testing.expect(p.hasSection("sec_b"));
    try std.testing.expectEqualStrings("1", p.get("sec_a", "v").?);
    try std.testing.expectEqualStrings("2", p.get("sec_b", "v").?);
}

test "parse: include wildcards match in every component, in component order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // "a-b/x" sorts before "a/x" as bytes and after it as path components.
    for ([_][]const u8{ "parts/a", "parts/a-b", "parts/empty" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/a/x.inc", .data = "[server]\nport: 1\n[only_a]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/a-b/x.inc", .data = "[server]\nport: 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/plain", .data = "" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "[include parts/*/x.inc]\n", "[include part?/a*/*.inc]\n" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = text });
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        try p.parseFile(io, path_buf[0..try tmp.dir.realPathFile(io, "main.conf", &path_buf)]);
        try std.testing.expect(p.hasSection("only_a"));
        try std.testing.expectEqualStrings("2", p.get("server", "port").?);
    }
}

test "parse: include missing file returns ParseError" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include nonexistent.conf]\n" });

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPathFile(io, "main.conf", &path_buf);
    const main_path = path_buf[0..plen];

    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseFile(io, main_path));
}

test "parse: option names are case-insensitive, section names are not" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[Server]\nPort: 8080\n");
    try std.testing.expectEqualStrings("8080", p.get("Server", "port").?);
    try std.testing.expectEqualStrings("8080", p.get("Server", "PORT").?);
    try std.testing.expect(p.hasOption("Server", "pOrT"));
    try std.testing.expect(p.get("server", "port") == null);
    const names = try p.optionNames("Server", std.testing.allocator);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqualStrings("port", names[0]);
}

test "get: non-ASCII option names fold like Python str.lower" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[s]\nCAF\u{c9}: 1\n\u{c9}LAN: 2\n");
    // É lowers to é on both write and lookup; ASCII-only lowering kept
    // the stored key "CAFÉ" distinct from a "café" lookup.
    try std.testing.expectEqualStrings("1", p.get("s", "caf\u{e9}").?);
    try std.testing.expectEqualStrings("1", p.get("s", "CAF\u{c9}").?);
    try std.testing.expect(p.hasOption("s", "caf\u{e9}"));
    try std.testing.expectEqualStrings("2", p.get("s", "\u{e9}lan").?);
    // Duplicate detection folds the same way: CAFÉ then café is a dup.
    var p_dup = ConfigParser.init(std.testing.allocator);
    defer p_dup.deinit();
    try std.testing.expectError(ConfigError.ParseError, p_dup.parseString("[s]\nCAF\u{c9}: 1\ncaf\u{e9}: 2\n"));
}

test "get: long option names stay case-insensitive without allocating" {
    const upper: [256]u8 = @splat('A');
    var lower: [upper.len]u8 = undefined;
    _ = std.ascii.lowerString(&lower, &upper);
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    var source_buf: [288]u8 = undefined;
    const source = try std.mem.print(&source_buf, "[section]\n{s}: configured\n", .{upper});
    try p.parseString(source);
    try std.testing.expectEqualStrings("configured", p.get("section", &upper).?);
    try std.testing.expectEqualStrings("configured", p.get("section", &lower).?);
    try std.testing.expect(p.hasOption("section", &upper));
    try std.testing.expect(p.get("section", upper[0 .. upper.len - 1]) == null);
}

test "fuzz get: case-insensitive lookup covers short and long names" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var key: [256]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u16, 1, key.len, 0);
            smith.bytesWithHash(key[0..len], 1);
            for (key[0..len]) |*byte| byte.* = 'A' + byte.* % 26;
            var source_buf: [288]u8 = undefined;
            const source = try std.mem.print(&source_buf, "[section]\n{s}: configured\n", .{key[0..len]});
            var p = ConfigParser.init(std.testing.allocator);
            defer p.deinit();
            try p.parseString(source);
            try std.testing.expectEqualStrings("configured", p.get("section", key[0..len]).?);
        }
    }.run, .{});
}

test "parse: rejects what Moonraker's parser rejects" {
    const bad = [_][]const u8{
        "port: 1\n[server]\n", // option before any section
        "[server]\nport\n", // no separator
        "[server]\n: 1\n", // empty option name
        "[server]\nport: 1\nPort: 2\n", // duplicate option in one file
        "[a]\n[include x.conf]\nport: 1\n", // option after an include, before a section
    };
    for (bad) |src| {
        var p = ConfigParser.init(std.testing.allocator);
        defer p.deinit();
        try std.testing.expectError(ConfigError.ParseError, p.parseString(src));
    }
    // The same option in different sections is fine.
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseString("[a]\nport: 1\n[b]\nport: 2\n");
    try std.testing.expectEqualStrings("2", p.get("b", "port").?);
}

test "parse: a later file overrides an option; one file included twice is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "over.conf", .data = "[server]\nPORT: 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[server]\nport: 1\n[include over.conf]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "twice.conf", .data = "[include over.conf]\n[include over.conf]\n" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try p.parseFile(io, path_buf[0..try tmp.dir.realPathFile(io, "main.conf", &path_buf)]);
    try std.testing.expectEqualStrings("2", p.get("server", "port").?);

    var twice = ConfigParser.init(std.testing.allocator);
    defer twice.deinit();
    try std.testing.expectError(ConfigError.ParseError, twice.parseFile(io, path_buf[0..try tmp.dir.realPathFile(io, "twice.conf", &path_buf)]));
}

test "parseFile: include glob frees every path on allocation failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.inc", .data = "[a]\nv: 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.inc", .data = "[b]\nv: 2\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/c.conf", .data = "[c]\nv: 3\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.conf", .data = "[include *.inc]\n[include s*/*.conf]\n" });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const main_path = path_buf[0..try tmp.dir.realPathFile(io, "main.conf", &path_buf)];
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn parse(alloc: std.mem.Allocator, path: []const u8) !void {
            var p = ConfigParser.init(alloc);
            defer p.deinit();
            try p.parseFile(std.testing.io, path);
        }
    }.parse, .{main_path});
}

test "parseFile: oversized config file is a parse error, not an unbounded alloc" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // One byte over the cap: a valid-looking section padded past the limit.
    const big = try std.testing.allocator.alloc(u8, max_config_file_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    @memcpy(big[0..9], "[s]\nk: v\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "big.conf", .data = big });
    const path = try tmp.dir.realPathFileAlloc(io, "big.conf", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    try std.testing.expectError(ConfigError.ParseError, p.parseFile(io, path));
}

test "globExpandIo: ** matches any number of directories, in path order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_][]const u8{ "a.cfg", "m.cfg", "m/b.cfg", "m/deep/c.cfg", "m/deep/note.txt", "z.cfg" }) |name| {
        if (std.Io.Dir.path.dirname(name)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    try tmp.dir.symLink(io, "..", "m/up", .{ .is_directory = true });
    var buf: [256]u8 = undefined;
    const root = try tmp_path.path(&buf, &tmp, "");
    for ([_][]const u8{ "**/*.cfg", "**/**/*.cfg" }) |pattern| {
        var paths = try globExpandIo(std.testing.allocator, io, root, pattern);
        defer {
            for (paths.items) |p| std.testing.allocator.free(p);
            paths.deinit(std.testing.allocator);
        }
        const expected = [_][]const u8{ "a.cfg", "m/b.cfg", "m/deep/c.cfg", "m.cfg", "z.cfg" };
        try std.testing.expectEqual(expected.len, paths.items.len);
        for (expected, paths.items) |name, path| try std.testing.expectStringEndsWith(path, name);
    }
}

test "fuzz globExpandIo: arbitrary patterns return only existing paths" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "a/b");
            try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c", .data = "" });
            var pattern: [8]u8 = undefined;
            smith.bytesWithHash(&pattern, 0);
            for (&pattern) |*byte| byte.* = "abc*?/"[byte.* % 6];
            var buf: [256]u8 = undefined;
            var paths = try globExpandIo(std.testing.allocator, io, try tmp_path.path(&buf, &tmp, ""), &pattern);
            defer {
                for (paths.items) |p| std.testing.allocator.free(p);
                paths.deinit(std.testing.allocator);
            }
            for (paths.items) |path| try std.Io.Dir.cwd().access(io, path, .{});
        }
    }.run, .{});
}

test "globMatch: patterns" {
    try std.testing.expect(globMatch("*.conf", "foo.conf"));
    try std.testing.expect(!globMatch("*.conf", "foo.txt"));
    try std.testing.expect(globMatch("*.inc", "part1.inc"));
    try std.testing.expect(!globMatch("*.inc", "part1.conf"));
    try std.testing.expect(globMatch("foo?", "foox"));
    try std.testing.expect(!globMatch("foo?", "foo"));
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(globMatch("exact", "exact"));
    try std.testing.expect(!globMatch("exact", "inexact"));
    try std.testing.expect(globMatch("*a?c*d?e", "prefixabc_middledee"));
    try std.testing.expect(!globMatch("*a?c*d?e", "prefixabc_middledf"));
    try std.testing.expect(globMatch("", ""));
    try std.testing.expect(!globMatch("", "name"));
    try std.testing.expect(!globMatch("?", ""));
}

test "globMatch: repeated wildcards do not recurse or retry exponentially" {
    try std.testing.expect(!globMatch("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*ab", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    const stars: [8192]u8 = @splat('*');
    try std.testing.expect(globMatch(&stars, ""));
    try std.testing.expect(globMatch(&stars, "name"));
}

test "expandTabs: tab → 4 spaces" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("    foo", expandTabs("\tfoo", &buf, 4));
}

test "expandTabs: no tabs unchanged" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello", expandTabs("hello", &buf, 4));
}

test "expandTabs: column counts code points, not bytes" {
    var buf: [64]u8 = undefined;
    // Python: "\u{e9}\tfoo".expandtabs(4) == "\u{e9}   foo" (one column for é).
    try std.testing.expectEqualStrings("\u{e9}   foo", expandTabs("\u{e9}\tfoo", &buf, 4));
    try std.testing.expectEqualStrings("\u{1f600}   foo", expandTabs("\u{1f600}\tfoo", &buf, 4));
    try std.testing.expectEqualStrings("a\n    foo", expandTabs("a\n\tfoo", &buf, 4));
}

test "parseString: leading UTF-8 BOM is stripped" {
    const a = std.testing.allocator;
    var cfg = ConfigParser.init(a);
    defer cfg.deinit();
    try cfg.parseString("\xef\xbb\xbf[server]\nhost: example.local\n");
    try std.testing.expectEqualStrings("example.local", cfg.get("server", "host").?);
}

test "stripInlineComment: cuts comments and unescapes comment characters" {
    for ([_][2][]const u8{
        .{ "hello # comment", "hello" },
        .{ "hello ; comment", "hello" },
        .{ "hello \\# not comment", "hello # not comment" },
        .{ "a \\; b \\# c ; d", "a ; b # c" },
        .{ "a#b \\", "a#b \\" },
        .{ "abcd\u{20ac}xyz # \u{20ac}", "abcd\u{20ac}xyz" },
        .{ " #", "" },
        .{ "plain text", "plain text" },
    }) |case| {
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..case[0].len], case[0]);
        try std.testing.expectEqualStrings(case[1], stripInlineComment(buf[0..case[0].len]));
    }
}

test "fuzz parseString: never crashes on arbitrary input" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var p = ConfigParser.init(std.testing.allocator);
            defer p.deinit();
            if (std.unicode.utf8ValidateSlice(&buf)) {
                _ = p.parseString(&buf) catch {};
            } else {
                try std.testing.expectError(ConfigError.ParseError, p.parseString(&buf));
                try std.testing.expectEqual(@as(usize, 0), p.sections_map.count());
            }
        }
    }.run, .{});
}

test "fuzz getters: typed errors only, no panics" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const len = @min(@as(usize, buf[0]) + 1, 64);
            var val_clean: [64]u8 = undefined;
            for (buf[1 .. 1 + len], 0..) |c, i| {
                val_clean[i] = if (c == 0 or c == '\n') ' ' else c;
            }
            const val = val_clean[0..len];
            const src = try std.testing.allocator.print("[s]\nv: {s}\n", .{val});
            defer std.testing.allocator.free(src);
            var p = ConfigParser.init(std.testing.allocator);
            defer p.deinit();
            p.parseString(src) catch {};
            _ = p.getInt("s", "v") catch {};
            _ = p.getFloat("s", "v") catch {};
            _ = p.getBoolean("s", "v") catch {};
        }
    }.run, .{});
}

test "fuzz globMatch: no panics" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const half = buf.len / 2;
            _ = globMatch(buf[0..half], buf[half..]);
        }
    }.run, .{});
}

test "fuzz expandTabs and stripInlineComment stay within the line" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            // The parser refuses invalid UTF-8 before it expands tabs.
            const pieces = [_][]const u8{ " ", "\t", "\\", "#", ";", "a", "\u{e9}", "\u{20ac}", "\u{1f600}" };
            var picks: [64]u8 = undefined;
            smith.bytesWithHash(&picks, 0);
            var storage: [picks.len * 4]u8 = undefined;
            var in: std.ArrayList(u8) = .initBuffer(&storage);
            for (picks) |pick| in.appendSliceAssumeCapacity(pieces[pick % pieces.len]);
            var buf: [storage.len * 4]u8 = undefined;
            const expanded = expandTabs(in.items, &buf, 4);
            try std.testing.expect(expanded.len >= in.items.len);
            try std.testing.expect(std.mem.findScalar(u8, expanded, '\t') == null);
            const len = expanded.len;
            try std.testing.expect(stripInlineComment(expanded).len <= len);
        }
    }.run, .{});
}

test "parse: value longer than the line stack buffer is not truncated" {
    var p = ConfigParser.init(std.testing.allocator);
    defer p.deinit();
    // 5000-byte value exceeds the 4096 per-line stack buffer → heap fallback.
    const big: [5000]u8 = @splat('x');
    const src = "[s]\nkey: " ++ big ++ "\n";
    try p.parseString(src);
    try std.testing.expectEqualStrings(&big, p.get("s", "key").?);
}

test "getInt/getFloat: Python-invalid underscore and hex forms rejected" {
    // Python int()/float() permit an underscore only between digits and
    // reject hex strings; std.fmt.parseInt accepts "1__0" and
    // parseFloat accepts "0x1p3". configparser goes through int()/float().
    for ([_][]const u8{ "1__0", "_1", "1_", "1__000" }) |raw| {
        var parser = ConfigParser.init(std.testing.allocator);
        defer parser.deinit();
        var buf: [80]u8 = undefined;
        try parser.parseString(try std.mem.print(&buf, "[s]\nv: {s}\n", .{raw}));
        try std.testing.expectError(ConfigError.InvalidValue, parser.getInt("s", "v"));
    }
    for ([_][]const u8{ "1__0.5", "_1.5", "1_.5", "1._5", "1e_5", "0x1p3", "0x10" }) |raw| {
        var parser = ConfigParser.init(std.testing.allocator);
        defer parser.deinit();
        var buf: [80]u8 = undefined;
        try parser.parseString(try std.mem.print(&buf, "[s]\nv: {s}\n", .{raw}));
        try std.testing.expectError(ConfigError.InvalidValue, parser.getFloat("s", "v"));
    }
    // Underscores between digits stay valid, as in Python.
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.parseString("[s]\na: 1_0\nb: 1_0.5\n");
    try std.testing.expectEqual(@as(i64, 10), try parser.getInt("s", "a"));
    try std.testing.expectEqual(@as(f64, 10.5), try parser.getFloat("s", "b"));
}

test "getInt/getFloat: Unicode decimal digits and separators accepted like Python" {
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.parseString("[s]\na: \u{661}\u{662}\nb: \u{661}_\u{662}.5\nc: \u{ff11}\u{ff12}\n");
    try std.testing.expectEqual(@as(i64, 12), try parser.getInt("s", "a"));
    try std.testing.expectApproxEqAbs(@as(f64, 12.5), try parser.getFloat("s", "b"), 1e-9);
    try std.testing.expectEqual(@as(i64, 12), try parser.getInt("s", "c"));
}

test "getInt/getFloat: Unicode whitespace around value accepted like Python" {
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.parseString("[s]\na: \u{a0}12\u{a0}\nb: \u{3000}1.5\u{a0}\n");
    try std.testing.expectEqual(@as(i64, 12), try parser.getInt("s", "a"));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), try parser.getFloat("s", "b"), 1e-9);
}

test "parse: Unicode whitespace around section and key names is trimmed like Python" {
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    try parser.parseString("[\u{a0}s\u{a0}]\n\u{a0}host\u{a0}: example.local\n");
    try std.testing.expectEqualStrings("example.local", parser.get("s", "host").?);
    // Lookup does not strip (Python configparser parity): padded names miss.
    try std.testing.expect(parser.get("\u{a0}s\u{a0}", "host") == null);
    try std.testing.expect(parser.get("s", "\u{a0}host\u{a0}") == null);
}

test "float options reject non-finite values" {
    for ([_][]const u8{ "nan", "inf", "-inf", "1e999" }) |raw| {
        var parser = ConfigParser.init(std.testing.allocator);
        defer parser.deinit();
        var buf: [80]u8 = undefined;
        try parser.parseString(try std.mem.print(&buf, "[s]\nv: {s}\n", .{raw}));
        try std.testing.expectError(ConfigError.InvalidValue, parser.getFloat("s", "v"));
    }
}

test "a refused option is recorded once, a missing or valid one is not" {
    var cfg = ConfigParser.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[a]\nint: x\nfloat: inf\nbool: maybe\ngood: 1\n");
    try std.testing.expectError(error.InvalidValue, cfg.getInt("a", "int"));
    try std.testing.expectEqual(null, cfg.takeRejected());
    var slot: ?[]const u8 = null;
    cfg.rejected = &slot;
    _ = try cfg.getInt("a", "good");
    try std.testing.expectError(error.NoOption, cfg.getInt("a", "missing"));
    try std.testing.expectEqual(null, cfg.takeRejected());
    try std.testing.expectError(error.InvalidValue, cfg.getInt("a", "int"));
    try std.testing.expectEqualStrings("int", cfg.takeRejected().?);
    try std.testing.expectError(error.InvalidValue, cfg.getFloat("a", "float"));
    try std.testing.expectEqualStrings("float", cfg.takeRejected().?);
    try std.testing.expectError(error.InvalidValue, cfg.getBoolean("a", "bool"));
    try std.testing.expectEqualStrings("bool", cfg.takeRejected().?);
    try std.testing.expectEqual(error.InvalidPin, cfg.reject("pin", error.InvalidPin));
    try std.testing.expectEqualStrings("pin", cfg.takeRejected().?);
    try std.testing.expectEqual(null, cfg.takeRejected());
}

test "dupeLines: trimmed non-empty lines, freed on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const lines = try dupeLines(alloc, "  one\r\n\n\ttwo three \n");
            defer freeLines(alloc, lines);
            try std.testing.expectEqual(@as(usize, 2), lines.len);
            try std.testing.expectEqualStrings("one", lines[0]);
            try std.testing.expectEqualStrings("two three", lines[1]);
        }
    }.run, .{});
}

test "fuzz dupeLines: lines are trimmed, non-empty and newline-free" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const lines = try dupeLines(std.testing.allocator, &buf);
            defer freeLines(std.testing.allocator, lines);
            for (lines) |line| {
                try std.testing.expect(line.len > 0);
                try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);
                try std.testing.expectEqualStrings(std.mem.trim(u8, line, " \t\r"), line);
            }
        }
    }.run, .{});
}

test "INI without inline comments preserves literal comment and escape characters" {
    var parser = ConfigParser.init(std.testing.allocator);
    defer parser.deinit();
    parser.inline_comments = false;
    try parser.parseString("[mqtt]\npassword: a # b ; c\nliteral: d \\# e\n  f ; g\n");
    try std.testing.expectEqualStrings("a # b ; c", parser.get("mqtt", "password").?);
    try std.testing.expectEqualStrings("d \\# e\nf ; g", parser.get("mqtt", "literal").?);
}
