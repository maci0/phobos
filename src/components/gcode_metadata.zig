//! G-code metadata parser: the slicer tables of Moonraker's
//! `file_manager/metadata.py` applied to the first and last part of a file.
//! No I/O: callers pass both windows.
//!
//! Differences from Moonraker: a pattern's `\s` is a plain space, an
//! estimated-time comment must start its line (OrcaSlicer embeds templates of
//! it in serialized settings), a trailing CR is not part of a string, and
//! QOI thumbnails are skipped because they would need an image encoder.

const std = @import("std");

/// Parsed fields, named and ordered as Moonraker's metadata record. Null means
/// absent. Everything lives in the arena or windows given to `parse`.
pub const Metadata = struct {
    slicer: ?[]const u8 = "Unknown",
    slicer_version: ?[]const u8 = "?",
    gcode_start_byte: ?i64 = null,
    gcode_end_byte: ?i64 = null,
    layer_count: ?i64 = null,
    object_height: ?f64 = null,
    estimated_time: ?f64 = null,
    nozzle_diameter: ?f64 = null,
    layer_height: ?f64 = null,
    first_layer_height: ?f64 = null,
    first_layer_extr_temp: ?f64 = null,
    first_layer_bed_temp: ?f64 = null,
    chamber_temp: ?f64 = null,
    filament_name: ?[]const u8 = null,
    filament_type: ?[]const u8 = null,
    filament_colors: ?[]const []const u8 = null,
    filament_change_count: ?i64 = null,
    extruder_colors: ?[]const []const u8 = null,
    filament_temps: ?[]const i64 = null,
    referenced_tools: ?[]const i64 = null,
    mmu_print: ?i64 = null,
    filament_total: ?f64 = null,
    filament_weight_total: ?f64 = null,
    filament_weights: ?[]const f64 = null,
    printer_vendor: ?[]const u8 = null,
    printer_model: ?[]const u8 = null,
    printer_variant: ?[]const u8 = null,
    profile_version: ?[]const u8 = null,
};

/// One `parsing_errors` entry.
pub const FieldError = struct { field: []const u8, message: []const u8 };

pub const Thumbnail = struct {
    width: i64,
    height: i64,
    extension: []const u8,
    /// Base64 text, exactly as long as the block header declares.
    data: []const u8,
};

pub const Result = struct {
    metadata: Metadata = .{},
    errors: []const FieldError = &.{},
    thumbnails: []const Thumbnail = &.{},
};

const Window = enum { header, footer, config };

/// Numbers written as `key` [... `mid`] number `unit`. A space in `unit`
/// matches any whitespace.
const Number = struct {
    key: []const u8,
    mid: []const u8 = "",
    unit: []const u8 = "",
    /// The key follows `;` and one or more spaces.
    indented: bool = false,
    at: Window = .header,
    pick: enum { first, last, min, max, sum, line_sum } = .first,
    scale: f64 = 1,
};

/// The rest of the line after `key` [... `mid`], without surrounding quotes.
/// `aligned` values may have more spaces before them.
const Text = struct { key: []const u8, mid: []const u8 = "", indented: bool = false, aligned: bool = false, at: Window = .header };

/// Sources per field, tried in order. Fields that need more than a key are in
/// `Parser.special`.
const Slicer = struct {
    family: enum { unknown, prusa, cura, simplify3d, kisslicer, ideamaker, icesl, kirimoto } = .unknown,
    config: Window = .footer,
    thumbnails: bool = true,
    layer_count: []const Number = &.{},
    object_height: []const Number = &.{},
    estimated_time: []const Number = &.{},
    nozzle_diameter: []const Number = &.{},
    layer_height: []const Number = &.{},
    first_layer_height: []const Number = &.{},
    first_layer_extr_temp: []const Number = &.{},
    first_layer_bed_temp: []const Number = &.{},
    chamber_temp: []const Number = &.{},
    filament_change_count: []const Number = &.{},
    mmu_print: []const Number = &.{},
    filament_total: []const Number = &.{},
    filament_weight_total: []const Number = &.{},
    filament_name: []const Text = &.{},
    filament_type: []const Text = &.{},
    printer_vendor: []const Text = &.{},
    printer_model: []const Text = &.{},
    printer_variant: []const Text = &.{},
    profile_version: []const Text = &.{},
};

const unknown: Slicer = .{
    .first_layer_height = &.{.{ .key = "G1 Z", .unit = " ", .pick = .min }},
    .object_height = &.{.{ .key = "G1 Z", .unit = " ", .at = .footer, .pick = .max }},
    .first_layer_extr_temp = &.{.{ .key = "M109 S" }},
    .first_layer_bed_temp = &.{.{ .key = "M190 S" }},
    .chamber_temp = &.{.{ .key = "M191 S" }},
};

/// PrusaSlicer and its forks.
const prusa: Slicer = .{
    .family = .prusa,
    .layer_height = &.{.{ .key = "; layer_height = ", .at = .config }},
    .first_layer_height = &.{.{ .key = "; first_layer_height = ", .at = .config }},
    .object_height = &.{
        .{ .key = "; max_z_height: " },
        .{ .key = ";LAYER_CHANGE\n;Z:", .at = .footer, .pick = .max },
    },
    .filament_total = &.{.{ .key = "filament used [mm] = ", .at = .config, .pick = .line_sum }},
    .filament_weight_total = &.{.{ .key = "total filament used [g] = ", .at = .config }},
    .first_layer_extr_temp = &.{.{ .key = "; first_layer_temperature = ", .at = .config }},
    .first_layer_bed_temp = &.{.{ .key = "; first_layer_bed_temperature = ", .at = .config }},
    .chamber_temp = &.{.{ .key = "; chamber_temperature = ", .at = .config }},
    .nozzle_diameter = &.{.{ .key = "; nozzle_diameter = ", .at = .config }},
    .layer_count = &.{.{ .key = "; total layers count = ", .at = .config }},
    .filament_change_count = &.{
        .{ .key = "; total toolchanges = ", .at = .config },
        .{ .key = "; total filament change = ", .at = .config },
    },
    .mmu_print = &.{.{ .key = "; single_extruder_multi_material = ", .at = .config }},
    .printer_vendor = &.{.{ .key = "; printer_vendor = ", .at = .footer }},
    .printer_model = &.{.{ .key = "; printer_model = ", .at = .footer }},
    .printer_variant = &.{.{ .key = "; printer_variant = ", .at = .footer }},
    .profile_version = &.{.{ .key = "; profile_version = ", .at = .footer }},
};

const slic3r_pe: Slicer = blk: {
    var s = prusa;
    s.thumbnails = false;
    s.filament_total = &.{.{ .key = "filament used = ", .unit = "mm", .at = .footer }};
    break :blk s;
};

const slic3r: Slicer = blk: {
    var s = prusa;
    s.thumbnails = false;
    s.filament_total = &.{.{ .key = "; filament_length_m = ", .at = .footer, .scale = 1000 }};
    s.filament_weight_total = &.{.{ .key = "; filament mass_g = ", .at = .footer }};
    break :blk s;
};

const bambu: Slicer = blk: {
    var s = prusa;
    s.config = .header;
    s.first_layer_height = &.{.{ .key = "; initial_layer_print_height = " }};
    s.object_height = &.{.{ .key = "; max_z_height: " }};
    s.filament_total = &.{.{ .key = "; total filament length [mm] : " }};
    s.filament_weight_total = &.{.{ .key = "; total filament weight [g] : " }};
    s.first_layer_extr_temp = &.{.{ .key = "; nozzle_temperature_initial_layer = " }};
    s.first_layer_bed_temp = &.{.{ .key = "; hot_plate_temp_initial_layer = " }};
    s.chamber_temp = &.{.{ .key = "; chamber_temperatures = " }};
    s.layer_count = &.{.{ .key = "; total layer number: " }};
    break :blk s;
};

const cura: Slicer = .{
    .family = .cura,
    .first_layer_height = &.{.{ .key = ";MINZ:" }},
    .layer_height = &.{.{ .key = ";Layer height: " }},
    .object_height = &.{.{ .key = ";MAXZ:" }},
    .filament_total = &.{.{ .key = ";Filament used: ", .pick = .line_sum, .scale = 1000 }},
    .filament_type = &.{.{ .key = ";Filament type = " }},
    .filament_name = &.{.{ .key = ";Filament name = " }},
    .estimated_time = &.{.{ .key = ";TIME:", .pick = .max }},
    .first_layer_extr_temp = &.{.{ .key = "M109 S" }},
    .first_layer_bed_temp = &.{.{ .key = "M190 S" }},
    .chamber_temp = &.{.{ .key = "M191 S" }},
    .layer_count = &.{.{ .key = ";LAYER_COUNT:" }},
    .nozzle_diameter = &.{.{ .key = ";Nozzle diameter = " }},
};

const simplify3d: Slicer = .{
    .family = .simplify3d,
    .first_layer_height = &.{.{ .key = "G1 Z", .unit = " ", .pick = .min }},
    .layer_height = &.{.{ .key = "layerHeight,", .indented = true }},
    .object_height = &.{.{ .key = "G1 Z", .unit = " ", .at = .footer, .pick = .max }},
    .filament_total = &.{
        .{ .key = "Filament length: ", .unit = " mm", .indented = true, .at = .footer },
        .{ .key = "Material Length: ", .unit = " mm", .indented = true, .at = .footer },
    },
    .filament_weight_total = &.{
        .{ .key = "Plastic weight: ", .unit = " g", .indented = true, .at = .footer },
        .{ .key = "Material Weight: ", .unit = " g", .indented = true, .at = .footer },
    },
    .filament_name = &.{.{ .key = "printMaterial,", .indented = true }},
    .filament_type = &.{.{ .key = "makerBotModelMaterial,", .indented = true, .at = .footer }},
    .nozzle_diameter = &.{
        .{ .key = "extruderDiameter,", .indented = true },
        .{ .key = "nozzleDiameter,", .indented = true },
    },
};

const kisslicer: Slicer = .{
    .family = .kisslicer,
    .first_layer_height = &.{.{ .key = "first_layer_thickness_mm = ", .indented = true }},
    .layer_height = &.{.{ .key = "max_layer_thickness_mm = ", .indented = true }},
    .object_height = &.{.{ .key = "; END_LAYER_OBJECT z=", .at = .footer, .pick = .max }},
    .filament_total = &.{
        .{ .key = "Ext #", .mid = "=", .unit = " mm", .indented = true, .at = .footer, .pick = .sum },
        .{ .key = "Ext #", .mid = "=", .unit = "mm", .indented = true, .at = .footer, .pick = .sum },
    },
    .estimated_time = &.{.{ .key = "; Calculated", .mid = "Build Time: ", .unit = " minutes", .at = .footer, .scale = 60 }},
    .first_layer_extr_temp = &.{.{ .key = "; first_layer_C = " }},
    .first_layer_bed_temp = &.{.{ .key = "; bed_C = " }},
    .chamber_temp = &.{.{ .key = "; chamber_C = " }},
};

const ideamaker_length: Number = .{ .key = ";Material", .mid = " Used:", .at = .footer, .pick = .sum };
const ideamaker_diameter: Number = .{ .key = ";Filament Diameter ", .mid = ":" };
const ideamaker_density: Number = .{ .key = ";Filament Density ", .mid = ":" };
const ideamaker: Slicer = .{
    .family = .ideamaker,
    .filament_total = &.{ideamaker_length},
    .filament_type = &.{ .{ .key = ";Filament Type ", .mid = ": " }, .{ .key = ";Filament type = " } },
    .filament_name = &.{ .{ .key = ";Filament Name ", .mid = ": " }, .{ .key = ";Filament name = " } },
    .estimated_time = &.{.{ .key = ";Print Time: ", .at = .footer }},
    .first_layer_extr_temp = &.{.{ .key = "M109 T0 S" }},
    .first_layer_bed_temp = &.{.{ .key = "M190 S" }},
    .chamber_temp = &.{.{ .key = "M191 S" }},
};

const icesl: Slicer = .{
    .family = .icesl,
    .first_layer_height = &.{.{ .key = "; z_layer_height_first_layer_mm : " }},
    .layer_height = &.{.{ .key = "; z_layer_height_mm : " }},
    .object_height = &.{.{ .key = "; print_height_mm : " }},
    .first_layer_extr_temp = &.{.{ .key = "; extruder_temp_degree_c_0 : " }},
    .first_layer_bed_temp = &.{.{ .key = "; bed_temp_degree_c : " }},
    .chamber_temp = &.{.{ .key = "; chamber_temp_degree_c : " }},
    .filament_total = &.{.{ .key = "; filament_used_mm : " }},
    .filament_weight_total = &.{.{ .key = "; filament_used_g : " }},
    .filament_name = &.{.{ .key = "; filament_name : ", .aligned = true }},
    .filament_type = &.{.{ .key = "; filament_type : ", .aligned = true }},
    .estimated_time = &.{.{ .key = "; estimated_print_time_s : " }},
    .layer_count = &.{.{ .key = "; layer_count : " }},
    .nozzle_diameter = &.{.{ .key = "; nozzle_diameter_mm_0 : " }},
};

const kirimoto: Slicer = .{
    .family = .kirimoto,
    .first_layer_height = &.{.{ .key = "; firstSliceHeight = " }},
    .layer_height = &.{.{ .key = "; sliceHeight = " }},
    .estimated_time = &.{.{ .key = "; --- print time: ", .unit = "s", .at = .footer }},
    .filament_total = &.{.{ .key = "; --- filament used: ", .unit = " mm", .at = .footer }},
    .first_layer_extr_temp = &.{.{ .key = "; firstLayerNozzleTemp = " }},
    .first_layer_bed_temp = &.{.{ .key = "; firstLayerBedTemp = " }},
    .layer_count = &.{.{ .key = ";; --- layer ", .unit = " (", .at = .footer, .pick = .last }},
};

const Identity = struct { name: []const u8, version: []const u8, slicer: *const Slicer };

/// The slicer named in the header, tried in Moonraker's registration order.
fn identify(arena: std.mem.Allocator, header: []const u8) error{OutOfMemory}!Identity {
    if (versionBeforeOn(header, "Slic3r Prusa Edition ", false)) |v| return .{ .name = "Slic3r PE", .version = v, .slicer = &slic3r_pe };
    if (versionBeforeOn(header, "Slic3r ", true)) |v| return .{ .name = "Slic3r", .version = v, .slicer = &slic3r };
    if (lineAfter(header, "; BambuStudio")) |rest| if (std.mem.findScalar(u8, rest, ' ')) |i| {
        if (i + 1 < rest.len) return .{ .name = "BambuStudio", .version = rest[i + 1 ..], .slicer = &bambu };
    };
    if (generatedBy(header)) |by| {
        const space = std.mem.findScalarLast(u8, by, ' ');
        const name = by[0 .. space orelse 0];
        for ([_][]const u8{ "Slic3r Prusa Edition", "Slic3r", "BambuStudio" }) |other| {
            if (std.ascii.eqlIgnoreCase(name, other)) break;
        } else return .{ .name = name, .version = by[if (space) |i| i + 1 else 0..], .slicer = &prusa };
    } else for ([_][]const u8{ "PrusaSlicer", "SuperSlicer", "OrcaSlicer", "MomentSlicer", "SliCR-3D", "A3dp-Slicer", "QIDISlicer" }) |name| {
        var key: [16]u8 = undefined;
        if (versionBeforeOn(header, std.mem.print(&key, "{s} ", .{name}) catch unreachable, false)) |v| return .{ .name = name, .version = v, .slicer = &prusa };
    }
    if (lineAfter(header, "Cura_SteamEngine ")) |v| return .{ .name = "Cura", .version = v, .slicer = &cura };
    if (lineAfter(header, "Simplify3D(R) Version ")) |v| return .{ .name = "Simplify3D", .version = v, .slicer = &simplify3d };
    if (std.mem.find(u8, header, "; KISSlicer") != null) {
        const version = try arena.dupe(u8, lineAfter(header, "; version ") orelse "?");
        std.mem.replaceScalar(u8, version, ' ', '-');
        return .{ .name = "KISSlicer", .version = version, .slicer = &kisslicer };
    }
    if (lineAfter(header, " ideaMaker ")) |rest| if (std.mem.findScalarLast(u8, rest, ',')) |i|
        return .{ .name = "IdeaMaker", .version = rest[0..i], .slicer = &ideamaker };
    if (lineAfter(header, "<IceSL ")) |rest| if (std.mem.findScalarLast(u8, rest, '>')) |i|
        return .{ .name = "IceSL", .version = if (i > 0 and std.ascii.isDigit(rest[0])) rest[0..i] else "-", .slicer = &icesl };
    if (lineAfter(header, "; Generated by Kiri:Moto (SimplyPrint) ")) |v| return .{ .name = "SimplyPrint", .version = v, .slicer = &kirimoto };
    if (lineAfter(header, "; Generated by Kiri:Moto ")) |v| if (v.len > 0 and std.ascii.isDigit(v[0]))
        return .{ .name = "Kiri:Moto", .version = v, .slicer = &kirimoto };
    return .{ .name = "Unknown", .version = "?", .slicer = &unknown };
}

/// `<name> <version>` of `; generated by <name> <version> on <date> at <time>`.
fn generatedBy(header: []const u8) ?[]const u8 {
    const line = lineAfter(header, "; generated by ") orelse return null;
    var pos: usize = 1;
    while (std.mem.findPos(u8, line, pos, " on ")) |on| : (pos = on + 1) {
        const shape = "dddd-dd-dd at dd:dd:dd";
        const date = line[on + " on ".len ..];
        if (date.len < shape.len) return null;
        for (shape, date[0..shape.len]) |want, c| {
            if (if (want == 'd') !std.ascii.isDigit(c) else c != want) break;
        } else return line[0..on];
    }
    return null;
}

/// The text between `key` and the last " on" of its line.
fn versionBeforeOn(header: []const u8, key: []const u8, digit: bool) ?[]const u8 {
    const line = lineAfter(header, key) orelse return null;
    if (digit and (line.len == 0 or !std.ascii.isDigit(line[0]))) return null;
    return line[0 .. std.mem.findLast(u8, line, " on") orelse return null];
}

/// Moonraker's limits on parsed lists and strings.
const max_list_len = 100;
const max_string_len = 10 * 1024;

/// `footer` is the end of a file of `size` bytes; pass `header` twice when it
/// holds the whole file. Results borrow both windows and `arena`.
pub fn parse(arena: std.mem.Allocator, header: []const u8, footer: []const u8, size: u64) error{OutOfMemory}!Result {
    const id = try identify(arena, header);
    var p: Parser = .{ .arena = arena, .header = header, .footer = footer, .slicer = id.slicer };
    const m = &p.metadata;
    m.slicer = id.name;
    m.slicer_version = id.version;
    if (gcodeStart(header)) |at| m.gcode_start_byte = @intCast(at);
    if (gcodeEnd(footer)) |at| m.gcode_end_byte = @intCast(size - footer.len + at);
    inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
        if (@hasField(Slicer, name)) {
            const sources = @field(id.slicer, name);
            @field(m, name) = switch (@TypeOf(sources)) {
                []const Text => try p.string(name, sources),
                else => switch (@TypeOf(@field(m, name))) {
                    ?i64 => p.integer(sources),
                    else => p.float(sources),
                },
            };
        }
    }
    try p.special();
    // An overlong digit run parses as infinity, which JSON cannot hold.
    inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
        if (@TypeOf(@field(m, name)) == ?f64) {
            if (@field(m, name)) |v| if (!std.math.isFinite(v)) {
                @field(m, name) = null;
            };
        }
    }
    var thumbnails: std.ArrayList(Thumbnail) = .empty;
    if (id.slicer.thumbnails) {
        try parseThumbnails(arena, header, &thumbnails);
        const overlap = footer.len -| std.math.lossyCast(usize, size - header.len);
        try parseThumbnails(arena, footer[overlap..], &thumbnails);
    }
    return .{ .metadata = p.metadata, .errors = p.errors.items, .thumbnails = thumbnails.items };
}

const Parser = struct {
    arena: std.mem.Allocator,
    header: []const u8,
    footer: []const u8,
    slicer: *const Slicer,
    metadata: Metadata = .{},
    errors: std.ArrayList(FieldError) = .empty,

    fn window(self: *const Parser, at: Window) []const u8 {
        return switch (at) {
            .header => self.header,
            .footer => self.footer,
            .config => self.window(self.slicer.config),
        };
    }

    fn config(self: *const Parser, key: []const u8) ?[]const u8 {
        return lineAfter(self.window(.config), key);
    }

    fn float(self: *const Parser, sources: []const Number) ?f64 {
        for (sources) |source| {
            const text = self.window(source.at);
            var it: Numbers = .{ .text = text, .source = source };
            if (source.pick == .line_sum) {
                const line = lineAfter(text, source.key) orelse continue;
                if (sumTokens(line)) |total| return total * source.scale;
                continue;
            }
            var result: ?f64 = null;
            while (it.next()) |digits| {
                const v = std.fmt.parseFloat(f64, digits) catch continue;
                const old = result orelse v;
                result = switch (source.pick) {
                    .first, .last => v,
                    .min => @min(old, v),
                    .max => @max(old, v),
                    .sum => if (result == null) v else old + v,
                    .line_sum => unreachable,
                };
                if (source.pick == .first) break;
            }
            if (result) |v| return v * source.scale;
        }
        return null;
    }

    fn integer(self: *const Parser, sources: []const Number) ?i64 {
        for (sources) |source| {
            var result: ?i64 = null;
            var it: Numbers = .{ .text = self.window(source.at), .source = source };
            while (it.next()) |digits| {
                const len = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
                result = std.fmt.parseInt(i64, digits[0..len], 10) catch continue;
                if (source.pick == .first) break;
            }
            if (result) |v| return v;
        }
        return null;
    }

    fn string(self: *Parser, field: []const u8, sources: []const Text) !?[]const u8 {
        for (sources, 1..) |source, n| {
            const line = textAfter(self.window(source.at), source) orelse continue;
            const value = std.mem.trim(u8, if (source.aligned) std.mem.trimStart(u8, line, " \t") else line, "\"");
            const len = codepoints(value);
            if (len > max_string_len) {
                try self.fail(field, "Parsed string longer than maximum allowed length. Detected length: {d}, Max Length: {d}", .{ len, max_string_len });
                return null;
            }
            if (value.len > 0 or n == sources.len) return value;
        }
        return null;
    }

    fn fail(self: *Parser, field: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try self.errors.append(self.arena, .{ .field = field, .message = try self.arena.print(fmt, args) });
    }

    /// `text` split at `,` and `;`, honoring double quotes. Null after an error.
    fn list(self: *Parser, field: []const u8, text: []const u8) !?[]const []const u8 {
        var values: std.ArrayList([]const u8) = .empty;
        var it: ListTokens = .{ .text = text };
        var index: usize = 0;
        while (it.next()) |token| : (index += 1) {
            var value = std.mem.trim(u8, token.text, &std.ascii.whitespace);
            if (token.quoted) {
                const inner = value[1 .. value.len - 1];
                value = std.mem.trim(u8, try std.mem.replaceOwned(u8, self.arena, inner, "\\\"", "\""), &std.ascii.whitespace);
            }
            if (value.len == 0) continue;
            const len = codepoints(value);
            if (len > max_string_len) {
                try self.fail(field, "Parsed array contains string longer than maximum allowed  length at index {d}.  Detected length: {d}, Max Length: {d}", .{ index, len, max_string_len });
                return null;
            }
            try values.append(self.arena, value);
        }
        if (try self.tooMany(field, values.items.len)) return null;
        return values.items;
    }

    fn tooMany(self: *Parser, field: []const u8, count: usize) !bool {
        if (count <= max_list_len) return false;
        try self.fail(field, "Parsed value contains too many elements. Detected Count: {d}, Max Allowed: {d}", .{ count, max_list_len });
        return true;
    }

    /// One value as is, several as a JSON array in a string.
    fn joined(self: *Parser, field: []const u8, key: []const u8) !?[]const u8 {
        const values = try self.list(field, self.config(key) orelse return null) orelse return null;
        return switch (values.len) {
            0 => null,
            1 => values[0],
            else => try std.json.Stringify.valueAlloc(self.arena, values, .{}),
        };
    }

    /// Absent when any value is not an integer.
    fn integers(self: *Parser, field: []const u8, text: []const u8) !?[]const i64 {
        const values = try self.list(field, text) orelse return null;
        const out = try self.arena.alloc(i64, values.len);
        for (out, values) |*slot, value| slot.* = std.fmt.parseInt(i64, value, 10) catch return null;
        return out;
    }

    fn weights(self: *Parser, field: []const u8, text: []const u8) !?[]const f64 {
        var values: std.ArrayList(f64) = .empty;
        var count: usize = 0;
        var it: FloatTokens = .{ .text = text };
        while (it.next()) |v| {
            count += 1;
            if (count <= max_list_len and std.math.isFinite(v)) try values.append(self.arena, v);
        }
        if (count == 0 or try self.tooMany(field, count)) return null;
        return values.items;
    }

    fn special(self: *Parser) !void {
        const m = &self.metadata;
        switch (self.slicer.family) {
            .prusa => {
                if (m.first_layer_height != null and self.slicer.config == .footer) {
                    const height: Number = .{ .key = "; first_layer_height = ", .unit = "%", .at = .config };
                    if (self.float(&.{height})) |percent| {
                        m.first_layer_height = if (m.layer_height) |layer| round(percent / 100 * layer, 1e6) else null;
                    }
                }
                if (m.object_height == null and self.slicer.config == .footer) {
                    m.object_height = maxBeforeLayerChange(self.footer) orelse
                        self.float(&.{.{ .key = "G1 Z", .unit = " F", .at = .footer, .pick = .max }});
                }
                if (self.slicer != &slic3r) if (standaloneComment(self.window(.config), "; estimated printing time")) |line| {
                    m.estimated_time = duration(line, &.{ .{ "d", 86400 }, .{ "h", 3600 }, .{ "m", 60 }, .{ "s", 1 } });
                };
                m.filament_name = try self.joined("filament_name", "; filament_settings_id = ");
                m.filament_type = try self.joined("filament_type", "; filament_type = ");
                m.filament_colors = try self.list("filament_colors", self.config("; filament_colour = ") orelse "");
                m.extruder_colors = try self.list("extruder_colors", self.config("; extruder_colour = ") orelse "");
                const text = self.window(.config);
                const plain = std.mem.find(u8, text, "; temperature = ") orelse text.len;
                const nozzle = std.mem.find(u8, text, "; nozzle_temperature = ") orelse text.len;
                m.filament_temps = try self.integers("filament_temps", lineAfter(text[@min(plain, nozzle)..], "temperature = ") orelse "");
                m.referenced_tools = try self.integers("referenced_tools", self.config("; referenced_tools = ") orelse "");
                if (self.slicer.config == .footer) if (self.config("; filament used [g] = ")) |line| {
                    m.filament_weights = try self.weights("filament_weights", line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len]);
                };
            },
            .cura => if (lineAfter(self.header, ";Filament weight = [")) |line| if (std.mem.findScalarLast(u8, line, ']')) |end| {
                // The total sums the same list, so it fails with it.
                m.filament_weights = try self.weights("filament_weight_total", line[0..end]);
                if (m.filament_weights) |values| {
                    var total: f64 = 0;
                    for (values) |v| total += v;
                    m.filament_weight_total = total;
                } else _ = try self.weights("filament_weights", line[0..end]);
            },
            .simplify3d => {
                const start = standaloneLine(self.footer, "Build Time:") orelse standaloneLine(self.footer, "Build time:");
                if (start) |line| m.estimated_time = duration(line, &.{ .{ " hour", 3600 }, .{ " min", 60 }, .{ " sec", 1 } });
                const v5 = std.mem.startsWith(u8, m.slicer_version.?, "5");
                m.first_layer_extr_temp = if (v5) self.setpoint("extruder") else self.namedTemperature("Extruder 1");
                m.first_layer_bed_temp = if (v5) self.setpoint("platform") else self.namedTemperature("Heated Bed");
            },
            .kisslicer => if (m.estimated_time) |v| {
                m.estimated_time = round(v, 100);
            },
            .ideamaker => {
                m.first_layer_height = heightOfLayer(self.header, ";LAYER:0");
                m.layer_height = heightOfLayer(self.header, ";LAYER:1");
                if (lineAfter(self.header, ";Bounding Box:")) |line| {
                    var it = std.mem.tokenizeAny(u8, line, " \t");
                    while (it.next()) |token| {
                        const len = floatTokenLen(token);
                        if (len != 0) m.object_height = std.fmt.parseFloat(f64, token[0..len]) catch null;
                        if (len != token.len) break;
                    }
                }
                if (lineAfter(self.header, ";Dimension:")) |line| {
                    var it = std.mem.tokenizeScalar(u8, line, ' ');
                    for (0..3) |_| _ = it.next();
                    if (it.next()) |token| m.nozzle_diameter = std.fmt.parseFloat(f64, token[0..floatTokenLen(token)]) catch null;
                }
                m.filament_weight_total = self.ideamakerWeight();
            },
            .kirimoto => {
                if (m.layer_count) |last| m.layer_count = last +| 1;
                m.object_height = maxKiriZ(self.footer);
            },
            .icesl, .unknown => {},
        }
    }

    /// Simplify3D 5: the first setpoint of the first controller of `kind`.
    fn setpoint(self: *const Parser, kind: []const u8) ?f64 {
        var text = self.header;
        const controller = std.mem.find(u8, text, " temperatureController,") orelse return null;
        text = text[controller..];
        while (std.mem.find(u8, text, " temperatureType,")) |i| {
            text = text[i + " temperatureType,".len ..];
            if (std.mem.startsWith(u8, text, kind)) break;
        } else return null;
        while (lineAfter(text, " temperatureSetpoints,")) |line| {
            text = text[@intFromPtr(line.ptr) - @intFromPtr(text.ptr) ..];
            const bar = std.mem.findScalar(u8, line, '|') orelse continue;
            const value = line[bar + 1 ..];
            const len = std.mem.findNone(u8, value, "0123456789") orelse value.len;
            if (bar != 0 and len != 0 and std.mem.findNone(u8, line[0..bar], "0123456789") == null)
                return std.fmt.parseFloat(f64, value[0..len]) catch null;
        }
        return null;
    }

    /// Simplify3D 4: parallel comma lists of heater names and temperatures.
    fn namedTemperature(self: *const Parser, heater: []const u8) ?f64 {
        var names = std.mem.splitScalar(u8, lineAfter(self.header, "temperatureName") orelse return null, ',');
        var temps = std.mem.splitScalar(u8, lineAfter(self.header, "temperatureSetpointTemperatures") orelse return null, ',');
        _ = names.next();
        _ = temps.next();
        while (names.next()) |name| {
            const temp = temps.next() orelse return null;
            if (std.mem.eql(u8, name, heater)) return std.fmt.parseFloat(f64, std.mem.trim(u8, temp, " \t\r")) catch null;
        }
        return null;
    }

    /// Sum of pi/4 * diameter^2 * length * density over all filaments.
    fn ideamakerWeight(self: *const Parser) ?f64 {
        var lengths: Numbers = .{ .text = self.footer, .source = ideamaker_length };
        var diameters: Numbers = .{ .text = self.header, .source = ideamaker_diameter };
        var densities: Numbers = .{ .text = self.header, .source = ideamaker_density };
        var total: f64 = 0;
        while (true) {
            const length = lengths.next();
            const diameter = diameters.next();
            const density = densities.next();
            if (length == null and diameter == null and density == null) return total;
            const l = std.fmt.parseFloat(f64, length orelse return null) catch return null;
            const d = std.fmt.parseFloat(f64, diameter orelse return null) catch return null;
            const r = std.fmt.parseFloat(f64, density orelse return null) catch return null;
            total += std.math.pi / 4.0 * d * d * l * r / 1e6;
        }
    }
};

fn round(v: f64, scale: f64) f64 {
    return @round(v * scale) / scale;
}

fn codepoints(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

// --- Text scanning ---

/// Bytes searched for `mid` after a key, so a line of repeated keys cannot make
/// the scan quadratic.
const max_label_len = 64;

/// The digits of each `source` match.
const Numbers = struct {
    text: []const u8,
    source: Number,
    pos: usize = 0,

    fn next(self: *Numbers) ?[]const u8 {
        while (std.mem.findPos(u8, self.text, self.pos, self.source.key)) |i| {
            self.pos = i + self.source.key.len;
            if (self.source.indented and !isIndented(self.text, i)) continue;
            var at = self.pos;
            if (self.source.mid.len != 0) at += endOfLabel(self.text[at..], self.source.mid) orelse continue;
            at = std.mem.findNonePos(u8, self.text, at, " \t") orelse return null;
            const len = floatTokenLen(self.text[at..]);
            if (len == 0 or !hasUnit(self.text[at + len ..], self.source.unit)) continue;
            self.pos = at + len;
            return self.text[at..][0..len];
        }
        return null;
    }
};

/// Offset just past `mid` in the first line of `text`.
fn endOfLabel(text: []const u8, mid: []const u8) ?usize {
    const near = text[0..@min(text.len, max_label_len)];
    const line = near[0 .. std.mem.findScalar(u8, near, '\n') orelse near.len];
    return (std.mem.find(u8, line, mid) orelse return null) + mid.len;
}

fn hasUnit(text: []const u8, unit: []const u8) bool {
    if (text.len < unit.len) return false;
    for (unit, text[0..unit.len]) |want, c| if (c != want and !(want == ' ' and std.ascii.isWhitespace(c))) return false;
    return true;
}

/// True when only spaces, at least one, separate `at` from a `;`.
fn isIndented(text: []const u8, at: usize) bool {
    const before = std.mem.trimEnd(u8, text[at -| max_label_len..at], " \t");
    return before.len < @min(at, max_label_len) and std.mem.endsWith(u8, before, ";");
}

fn textAfter(text: []const u8, source: Text) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, source.key)) |i| {
        pos = i + source.key.len;
        if (source.indented and !isIndented(text, i)) continue;
        const skip = if (source.mid.len != 0) endOfLabel(text[pos..], source.mid) orelse continue else 0;
        return lineAt(text, pos + skip);
    }
    return null;
}

/// The rest of the line after the first `key`.
fn lineAfter(text: []const u8, key: []const u8) ?[]const u8 {
    const i = std.mem.find(u8, text, key) orelse return null;
    return lineAt(text, i + key.len);
}

fn lineAt(text: []const u8, start: usize) []const u8 {
    const line = text[start .. std.mem.findScalarPos(u8, text, start, '\n') orelse text.len];
    return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

/// The rest of the first line that starts with `key`, after optional spaces.
fn standaloneComment(text: []const u8, key: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, key)) |i| {
        pos = i + key.len;
        const before = std.mem.trimEnd(u8, text[i -| max_label_len..i], " \t");
        if (i == 0 or before.len == 0 or before[before.len - 1] == '\n') return lineAt(text, pos);
    }
    return null;
}

/// The rest of the first `;   key` line.
fn standaloneLine(text: []const u8, key: []const u8) ?[]const u8 {
    return textAfter(text, .{ .key = key, .indented = true });
}

/// Seconds: for each unit, the first integer written directly before it.
fn duration(line: []const u8, units: []const struct { []const u8, f64 }) f64 {
    var total: f64 = 0;
    for (units) |unit| {
        var pos: usize = 0;
        while (std.mem.findAnyPos(u8, line, pos, "0123456789")) |start| {
            pos = std.mem.findNonePos(u8, line, start, "0123456789") orelse break;
            if (!std.mem.startsWith(u8, line[pos..], unit[0])) continue;
            total += unit[1] * (std.fmt.parseFloat(f64, line[start..pos]) catch 0);
            break;
        }
    }
    return total;
}

fn sumTokens(text: []const u8) ?f64 {
    var total: ?f64 = null;
    var it: FloatTokens = .{ .text = text };
    while (it.next()) |v| total = (total orelse 0) + v;
    return total;
}

/// Unsigned decimals as Moonraker's `[0-9]*\.?[0-9]+` finds them.
const FloatTokens = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *FloatTokens) ?f64 {
        while (self.pos < self.text.len) {
            const len = floatTokenLen(self.text[self.pos..]);
            defer self.pos += @max(len, 1);
            if (len != 0) return std.fmt.parseFloat(f64, self.text[self.pos..][0..len]) catch continue;
        }
        return null;
    }
};

/// Length of the `[0-9]*\.?[0-9]+` match at the start of `t`, 0 if none.
fn floatTokenLen(t: []const u8) usize {
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i + 1 < t.len and t[i] == '.' and std.ascii.isDigit(t[i + 1])) {
        i += 1;
        while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    }
    return i;
}

/// Pieces between `,` and `;`; a double-quoted piece may contain both.
const ListTokens = struct {
    text: []const u8,
    pos: usize = 0,

    const Token = struct { text: []const u8, quoted: bool };

    fn next(self: *ListTokens) ?Token {
        const start = std.mem.findNonePos(u8, self.text, self.pos, ",;") orelse return null;
        const quote = std.mem.findNonePos(u8, self.text, start, &std.ascii.whitespace) orelse self.text.len;
        if (quote < self.text.len and self.text[quote] == '"') if (closingQuote(self.text, quote + 1)) |end| {
            self.pos = end + 1;
            return .{ .text = self.text[start..self.pos], .quoted = true };
        };
        self.pos = std.mem.findAnyPos(u8, self.text, start, ",;") orelse self.text.len;
        return .{ .text = self.text[start..self.pos], .quoted = false };
    }

    /// The first unescaped quote, else the last escaped one.
    fn closingQuote(text: []const u8, start: usize) ?usize {
        var escaped: ?usize = null;
        var pos = start;
        while (std.mem.findScalarPos(u8, text, pos, '"')) |i| : (pos = i + 1) {
            if (i == start or text[i - 1] != '\\') return i;
            escaped = i;
        }
        return escaped;
    }
};

/// Largest Z written as `;<z>` one or two lines below `;BEFORE_LAYER_CHANGE`.
fn maxBeforeLayerChange(text: []const u8) ?f64 {
    var best: ?f64 = null;
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, ";BEFORE_LAYER_CHANGE\n")) |i| {
        pos = i + ";BEFORE_LAYER_CHANGE\n".len;
        const second = if (std.mem.findScalarPos(u8, text, pos, '\n')) |end| end + 1 else text.len;
        for ([_]usize{ second, pos }) |line| {
            if (line >= text.len or text[line] != ';') continue;
            const len = floatTokenLen(text[line + 1 ..]);
            if (len == 0) continue;
            const z = std.fmt.parseFloat(f64, text[line + 1 ..][0..len]) catch continue;
            best = @max(best orelse z, z);
            break;
        }
    }
    return best;
}

/// ideaMaker: `;HEIGHT:` at most one line below the layer comment.
fn heightOfLayer(text: []const u8, key: []const u8) ?f64 {
    const height = ";HEIGHT:";
    var pos: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, text, pos, key)) |i| {
        const from = i + key.len;
        if (at < from) at = std.mem.findPos(u8, text, from, height) orelse return null;
        const between = std.mem.trim(u8, text[from..at], &std.ascii.whitespace);
        const digits = text[at + height.len ..];
        const len = floatTokenLen(digits);
        if (len != 0 and std.mem.findScalar(u8, between, '\n') == null) return std.fmt.parseFloat(f64, digits[0..len]) catch null;
        // Keys further along this line would fail the same way.
        pos = std.mem.findScalarPos(u8, text, from, '\n') orelse return null;
    }
    return null;
}

/// Kiri:Moto: `G1 Z<z> ; z-hop end` or `G1 Z<z> F<digits>` moves.
fn maxKiriZ(text: []const u8) ?f64 {
    var best: ?f64 = null;
    var it: Numbers = .{ .text = text, .source = .{ .key = "G1 Z", .unit = " " } };
    while (it.next()) |digits| {
        const rest = text[it.pos..];
        const feed = std.mem.startsWith(u8, rest, " F") and blk: {
            const end = std.mem.findNonePos(u8, rest, 2, "0123456789") orelse break :blk false;
            break :blk end > 2 and (rest[end] == '\n' or std.mem.startsWith(u8, rest[end..], "\r\n"));
        };
        if (!feed and !std.mem.startsWith(u8, rest, " ; z-hop end")) continue;
        const z = std.fmt.parseFloat(f64, digits) catch continue;
        best = @max(best orelse z, z);
    }
    return best;
}

/// For a newline at `at`: the offset of the newline ending the `G<n>`/`M<n>`
/// command that follows it. A bare command borrows the next line.
fn commandEnd(text: []const u8, at: usize) ?usize {
    if (at + 2 >= text.len or (text[at + 1] != 'G' and text[at + 1] != 'M')) return null;
    const space = std.mem.findNonePos(u8, text, at + 2, "0123456789") orelse return null;
    if (space == at + 2 or !std.ascii.isWhitespace(text[space])) return null;
    return std.mem.findScalarPos(u8, text, space + 1, '\n');
}

/// Offset of the newline before the first command.
fn gcodeStart(text: []const u8) ?usize {
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '\n')) |at| : (pos = at + 1) {
        if (commandEnd(text, at) != null) return at;
    }
    return null;
}

/// Offset just past the last command line.
fn gcodeEnd(text: []const u8) ?usize {
    var end = text.len;
    while (std.mem.findScalarLast(u8, text[0..end], '\n')) |at| : (end = at) {
        if (commandEnd(text, at)) |stop| return stop + 1;
    }
    return null;
}

// --- Thumbnails ---

/// True when `header` ends inside a thumbnail block, so a longer read is needed.
pub fn endsInsideThumbnail(header: []const u8) bool {
    const i = std.mem.findLast(u8, header, "; thumbnail") orelse return false;
    return std.mem.find(u8, lineAt(header, i), " begin") != null;
}

/// Blocks of `; thumbnail[_PNG|_JPG] begin <w>x<h> <len>`, base64 comment
/// lines, `; thumbnail[...] end`. A block whose text is not `len` bytes is
/// dropped.
fn parseThumbnails(arena: std.mem.Allocator, text: []const u8, list: *std.ArrayList(Thumbnail)) !void {
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "thumbnail")) |start| {
        pos = start + "thumbnail".len;
        const name_end = if (pos < text.len and text[pos] == '_')
            for (text[pos + 1 ..], pos + 1..) |c, i| {
                if (!std.ascii.isAlphanumeric(c)) break i;
            } else text.len
        else
            pos;
        const extension = for ([_][]const u8{ "png", "jpg" }) |known| {
            if (name_end == pos or std.ascii.eqlIgnoreCase(text[pos + 1 .. name_end], known)) break known;
        } else continue;
        if (!std.mem.startsWith(u8, text[name_end..], " begin")) continue;
        const begin = name_end + " begin".len;
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "; {s} end", .{text[start..name_end]}) catch unreachable;
        const end = std.mem.findPos(u8, text, begin, tag) orelse return;
        pos = end + tag.len;

        var lines = std.mem.splitScalar(u8, text[begin..end], '\n');
        const width, const height, const len = blockHeader(lines.first()) orelse continue;
        const data = try arena.alloc(u8, end - begin);
        var used: usize = 0;
        while (lines.next()) |raw| {
            if (lines.index == null) break; // the rest of the end line
            const line = std.mem.trimEnd(u8, raw, "\r");
            const content = if (std.mem.startsWith(u8, line, "; ")) line[2..] else line;
            @memcpy(data[used..][0..content.len], content);
            used += content.len;
        }
        if (used != len) continue;
        try list.append(arena, .{ .width = width, .height = height, .extension = extension, .data = data[0..used] });
    }
}

/// The three integers of ` <w>x<h> <len>`.
fn blockHeader(line: []const u8) ?struct { i64, i64, i64 } {
    var values: [3]i64 = undefined;
    var pos: usize = 0;
    for (&values) |*value| {
        const start = std.mem.findAnyPos(u8, line, pos, "0123456789") orelse return null;
        pos = std.mem.findNonePos(u8, line, start, "0123456789") orelse line.len;
        value.* = std.fmt.parseInt(i64, line[start..pos], 10) catch return null;
    }
    if (std.mem.findAnyPos(u8, line, pos, "0123456789") != null) return null;
    return .{ values[0], values[1], values[2] };
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// Parse `text` as a whole file and compare the listed fields; every field not
/// listed must be absent (`slicer*` and the byte offsets are always compared
/// only when listed).
fn expectParsed(text: []const u8, expected: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = (try parse(arena.allocator(), text, text, text.len)).metadata;
    inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
        errdefer std.log.warn("metadata field {s}", .{name});
        const T = @TypeOf(@field(got, name));
        if (@hasField(@TypeOf(expected), name)) {
            const want: T = @field(expected, name);
            if (T == ?f64) {
                try testing.expectApproxEqAbs(want.?, @field(got, name) orelse return error.TestExpectedEqual, 1e-6);
            } else try testing.expectEqualDeep(want, @field(got, name));
        } else if (comptime !std.mem.startsWith(u8, name, "slicer") and !std.mem.startsWith(u8, name, "gcode_")) {
            try testing.expect(@field(got, name) == null);
        }
    }
}

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(count * 4);
        var out: [text.len * count]u8 = undefined;
        for (0..count) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        const final = out;
        return &final;
    }
}

const no_strings: []const []const u8 = &.{};
const no_integers: []const i64 = &.{};

test "PrusaSlicer fields come from the config block" {
    try expectParsed(
        \\; generated by PrusaSlicer 2.7.4+linux-x64 on 2024-01-15 at 08:30:00 UTC
        \\G1 Z99 F720
        \\;LAYER_CHANGE
        \\;Z:0.2
        \\;LAYER_CHANGE
        \\;Z:12.6
        \\; filament used [mm] = 1000.5, 200
        \\; filament used [g] = 1.5, 2.25; filament used [cm3] = 9.0
        \\; total filament used [g] = 3.75
        \\; total toolchanges = 7
        \\; estimated printing time (normal mode) = 1d 2h 3m 4s
        \\; chamber_temperature = 45
        \\; extruder_colour = ""
        \\; filament_colour = #FF8000;#0000FF
        \\; filament_settings_id = "Generic; PLA";"My \"best\" PETG"
        \\; filament_type = PLA
        \\; first_layer_bed_temperature = 60,65
        \\; first_layer_height = 50%
        \\; first_layer_temperature = 215,240
        \\; layer_height = 0.3
        \\; nozzle_diameter = 0.4,0.6
        \\; printer_model = "MK4"
        \\; printer_vendor = Prusa
        \\; single_extruder_multi_material = 1
        \\; temperature = 210,235
        \\
    , .{
        .slicer = "PrusaSlicer",
        .slicer_version = "2.7.4+linux-x64",
        .object_height = 12.6,
        .estimated_time = 93784,
        .nozzle_diameter = 0.4,
        .layer_height = 0.3,
        .first_layer_height = 0.15,
        .first_layer_extr_temp = 215,
        .first_layer_bed_temp = 60,
        .chamber_temp = 45,
        .filament_name = "[\"Generic; PLA\",\"My \\\"best\\\" PETG\"]",
        .filament_type = "PLA",
        .filament_colors = @as([]const []const u8, &.{ "#FF8000", "#0000FF" }),
        .filament_change_count = 7,
        .extruder_colors = no_strings,
        .filament_temps = @as([]const i64, &.{ 210, 235 }),
        .referenced_tools = no_integers,
        .mmu_print = 1,
        .filament_total = 1200.5,
        .filament_weight_total = 3.75,
        .filament_weights = @as([]const f64, &.{ 1.5, 2.25 }),
        .printer_vendor = "Prusa",
        .printer_model = "MK4",
    });
}

test "OrcaSlicer names a layer count, tools and nozzle temperatures" {
    try expectParsed(
        \\; HEADER_BLOCK_START
        \\; generated by OrcaSlicer 2.1.1 on 2024-08-09 at 09:14:27
        \\; max_z_height: 25.40
        \\; HEADER_BLOCK_END
        \\; estimated printing time (normal mode) = 17m 32s
        \\; total layers count = 127
        \\; first_layer_height = 0.25
        \\; layer_height = 0.2
        \\; nozzle_temperature = 220
        \\; referenced_tools = 0,2
        \\; total filament change = 3
        \\; profile_version = 1.9
        \\; printer_variant = 0.4
        \\
    , .{
        .slicer = "OrcaSlicer",
        .slicer_version = "2.1.1",
        .layer_count = 127,
        .object_height = 25.4,
        .estimated_time = 1052,
        .layer_height = 0.2,
        .first_layer_height = 0.25,
        .filament_colors = no_strings,
        .extruder_colors = no_strings,
        .filament_change_count = 3,
        .filament_temps = @as([]const i64, &.{220}),
        .referenced_tools = @as([]const i64, &.{ 0, 2 }),
        .printer_variant = "0.4",
        .profile_version = "1.9",
    });
}

test "older Slic3r versions keep their own filament fields" {
    try expectParsed("; generated by Slic3r Prusa Edition 1.41.0 on 2018-09-01 at 10:00:00\n; filament used = 512.3mm (1.2cm3)\n", .{
        .slicer = "Slic3r PE",
        .slicer_version = "1.41.0",
        .filament_total = 512.3,
        .filament_colors = no_strings,
        .extruder_colors = no_strings,
        .filament_temps = no_integers,
        .referenced_tools = no_integers,
    });
    try expectParsed("; generated by Slic3r 1.3.0 on 2018-09-01 at 10:00:00\n; filament_length_m = 1.25\n; filament mass_g = 3.5\n; estimated printing time = 5m\n", .{
        .slicer = "Slic3r",
        .slicer_version = "1.3.0",
        .filament_total = 1250,
        .filament_weight_total = 3.5,
        .filament_colors = no_strings,
        .extruder_colors = no_strings,
        .filament_temps = no_integers,
        .referenced_tools = no_integers,
    });
}

test "BambuStudio keeps its config in the header" {
    try expectParsed(
        \\; HEADER_BLOCK_START
        \\; BambuStudio 01.09.05.51
        \\; total layer number: 100
        \\; total filament length [mm] : 4321.5
        \\; total filament weight [g] : 12.9
        \\; max_z_height: 20.00
        \\; hot_plate_temp_initial_layer = 55
        \\; initial_layer_print_height = 0.2
        \\; layer_height = 0.16
        \\; nozzle_temperature_initial_layer = 220
        \\; chamber_temperatures = 0
        \\; filament used [g] = 12.9
        \\
    , .{
        .slicer = "BambuStudio",
        .slicer_version = "01.09.05.51",
        .layer_count = 100,
        .object_height = 20,
        .layer_height = 0.16,
        .first_layer_height = 0.2,
        .first_layer_extr_temp = 220,
        .first_layer_bed_temp = 55,
        .chamber_temp = 0,
        .filament_colors = no_strings,
        .extruder_colors = no_strings,
        .filament_temps = no_integers,
        .referenced_tools = no_integers,
        .filament_total = 4321.5,
        .filament_weight_total = 12.9,
    });
}

test "Cura lengths are meters and times are the largest TIME" {
    try expectParsed(
        \\;FLAVOR:Marlin
        \\;TIME:6666
        \\;Filament used: 3.2m, 0.5m
        \\;Layer height: 0.2
        \\;MINZ:0.3
        \\;MAXZ:48.1
        \\;Filament weight = [9.5, 1.5]
        \\;Filament type = PLA
        \\;Filament name = "Generic PLA"
        \\;Nozzle diameter = 0.4
        \\;Generated with Cura_SteamEngine 5.6.0
        \\M190 S60
        \\M109 S205
        \\;LAYER_COUNT:239
        \\;TIME_ELAPSED:12.5
        \\
    , .{
        .slicer = "Cura",
        .slicer_version = "5.6.0",
        .layer_count = 239,
        .object_height = 48.1,
        .estimated_time = 6666,
        .nozzle_diameter = 0.4,
        .layer_height = 0.2,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 205,
        .first_layer_bed_temp = 60,
        .filament_name = "Generic PLA",
        .filament_type = "PLA",
        .filament_total = 3700,
        .filament_weight_total = 11,
        .filament_weights = @as([]const f64, &.{ 9.5, 1.5 }),
    });
}

test "Simplify3D 4 and 5 store temperatures differently" {
    try expectParsed(
        \\; G-Code generated by Simplify3D(R) Version 4.1.2
        \\;   extruderDiameter,0.4
        \\;   layerHeight,0.2
        \\;   printMaterial,PLA
        \\;   temperatureName,Extruder 1,Heated Bed
        \\;   temperatureSetpointTemperatures,205, 60
        \\G1 Z0.3 F1000
        \\G1 Z30.2 F1000
        \\;   Build time: 2 hours 5 minutes
        \\;   Filament length: 8021.2 mm (8.02 m)
        \\;   Plastic weight: 24.1 g (0.05 lb)
        \\
    , .{
        .slicer = "Simplify3D",
        .slicer_version = "4.1.2",
        .object_height = 30.2,
        .estimated_time = 7500,
        .nozzle_diameter = 0.4,
        .layer_height = 0.2,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 205,
        .first_layer_bed_temp = 60,
        .filament_name = "PLA",
        .filament_total = 8021.2,
        .filament_weight_total = 24.1,
    });
    try expectParsed(
        \\; G-Code generated by Simplify3D(R) Version 5.0.0
        \\;   temperatureController,Extruder 1
        \\;   temperatureType,extruder
        \\;   temperatureSetpoints,1|210
        \\;   temperatureController,Heated Bed
        \\;   temperatureType,platform
        \\;   temperatureSetpoints,1|65
        \\;   Build Time: 1 hour 1 min 9 sec
        \\;   Material Length: 100.5 mm
        \\;   Material Weight: 0.3 g
        \\
    , .{
        .slicer = "Simplify3D",
        .slicer_version = "5.0.0",
        .estimated_time = 3669,
        .first_layer_extr_temp = 210,
        .first_layer_bed_temp = 65,
        .filament_total = 100.5,
        .filament_weight_total = 0.3,
    });
}

test "KISSlicer sums its extruders" {
    try expectParsed(
        \\; KISSlicer - PRO
        \\; version 1.6 rev 3
        \\; first_layer_thickness_mm = 0.3
        \\; max_layer_thickness_mm = 0.25
        \\; first_layer_C = 200
        \\; bed_C = 55
        \\; END_LAYER_OBJECT z=0.300
        \\; END_LAYER_OBJECT z=10.500
        \\; Calculated-during-export Build Time: 12.34 minutes
        \\;    Ext #1 =  100.50 mm  (0.2 cm^3)
        \\;    Ext #2 =   20.25 mm  (0.1 cm^3)
        \\
    , .{
        .slicer = "KISSlicer",
        .slicer_version = "1.6-rev-3",
        .object_height = 10.5,
        .estimated_time = 740.4,
        .layer_height = 0.25,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 200,
        .first_layer_bed_temp = 55,
        .filament_total = 120.75,
    });
}

test "ideaMaker derives its weight from length, diameter and density" {
    try expectParsed(
        \\;Sliced by ideaMaker 4.2.3.5400, 2022-03-01
        \\;Dimension: 300.000 300.000 300.000 0.400
        \\;Filament Diameter #1: 1.750
        \\;Filament Density #1: 1240.000
        \\;Filament Type #1: PLA
        \\;Filament Name #1: PLA 1.75mm
        \\M190 S60
        \\M109 T0 S215
        \\;LAYER:0
        \\;WIDTH:0.4
        \\;HEIGHT:0.300
        \\;LAYER:1
        \\;WIDTH:0.4
        \\;HEIGHT:0.200
        \\;Bounding Box: 10.0 20.0 30.0 40.0 0.0 55.5
        \\;Print Time: 4321
        \\;Material#1 Used: 1000.0
        \\
    , .{
        .slicer = "IdeaMaker",
        .slicer_version = "4.2.3.5400",
        .object_height = 55.5,
        .estimated_time = 4321,
        .nozzle_diameter = 0.4,
        .layer_height = 0.2,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 215,
        .first_layer_bed_temp = 60,
        .filament_name = "PLA 1.75mm",
        .filament_type = "PLA",
        .filament_total = 1000,
        .filament_weight_total = 2.982550,
    });
}

test "IceSL and Kiri:Moto fields" {
    try expectParsed(
        \\; <IceSL 2.5.1>
        \\; bed_temp_degree_c :  60
        \\; extruder_temp_degree_c_0 : 205
        \\; estimated_print_time_s : 301.5
        \\; filament_name : esun
        \\; filament_type :   PLA
        \\; filament_used_g : 1.5
        \\; filament_used_mm : 500.5
        \\; layer_count : 42
        \\; nozzle_diameter_mm_0 : 0.4
        \\; print_height_mm : 8.4
        \\; z_layer_height_first_layer_mm : 0.3
        \\; z_layer_height_mm : 0.2
        \\
    , .{
        .slicer = "IceSL",
        .slicer_version = "2.5.1",
        .layer_count = 42,
        .object_height = 8.4,
        .estimated_time = 301.5,
        .nozzle_diameter = 0.4,
        .layer_height = 0.2,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 205,
        .first_layer_bed_temp = 60,
        .filament_name = "esun",
        .filament_type = "PLA",
        .filament_total = 500.5,
        .filament_weight_total = 1.5,
    });
    try expectParsed(
        \\; Generated by Kiri:Moto 3.9.1
        \\; firstSliceHeight = 0.25
        \\; sliceHeight = 0.2
        \\; firstLayerNozzleTemp = 220
        \\; firstLayerBedTemp = 60
        \\;; --- layer 0 (0.25mm @ 0.25) ---
        \\G1 Z5.5 F300
        \\G1 Z7.5 ; z-hop end
        \\G1 Z9.5 E1
        \\;; --- layer 9 (0.2mm @ 2.05) ---
        \\; --- filament used: 101.5 mm ---
        \\; --- print time: 77s ---
        \\
    , .{
        .slicer = "Kiri:Moto",
        .slicer_version = "3.9.1",
        .layer_count = 10,
        .object_height = 7.5,
        .estimated_time = 77,
        .layer_height = 0.2,
        .first_layer_height = 0.25,
        .first_layer_extr_temp = 220,
        .first_layer_bed_temp = 60,
        .filament_total = 101.5,
    });
}

test "unknown files report moves and heater commands" {
    try expectParsed("G28\nM190 S60\nM109 S210.5\nG1 Z0.3\nG1 Z12.5 F300\nG1 Z8\n", .{
        .slicer = "Unknown",
        .slicer_version = "?",
        .gcode_start_byte = 3,
        .gcode_end_byte = 53,
        .object_height = 12.5,
        .first_layer_height = 0.3,
        .first_layer_extr_temp = 210.5,
        .first_layer_bed_temp = 60,
    });
    try expectParsed("", .{ .slicer = "Unknown", .gcode_start_byte = null, .gcode_end_byte = null });
}

test "slicer identification follows Moonraker's order and exclusions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "; generated by A Fork 1.2 on 2024-01-15 at 08:30:00\n", "A Fork", "1.2" },
        .{ "; generated by BambuStudio 1.2 on 2024-01-15 at 08:30:00\n", "Unknown", "?" },
        .{ "; SuperSlicer 2.5 on yesterday\n", "SuperSlicer", "2.5" },
        .{ "; generated by PrusaSlicer 2.7.4 on 2024-01-15\n", "PrusaSlicer", "2.7.4" },
        .{ "; <IceSL dev>\n", "IceSL", "-" },
        .{ "; Generated by Kiri:Moto (SimplyPrint) 1.0\n", "SimplyPrint", "1.0" },
        .{ "; KISSlicer\n", "KISSlicer", "?" },
        .{ "; Cura_SteamEngine main\r\n", "Cura", "main" },
        .{ "; generated by SuperSlicer 2.5.59.0 on 2024-01-15 at 12:30:00 UTC\n", "SuperSlicer", "2.5.59.0" },
        .{ "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00 UTC\n; KISSlicer\n", "PrusaSlicer", "2.7.4" },
        .{ "; Simplify3D(R) Version 5.1.2\n", "Simplify3D", "5.1.2" },
        .{ "; KISSlicer 1.7.0\n", "KISSlicer", "?" },
        .{ "; ideaMaker 4.3.2\n", "Unknown", "?" },
        .{ "; sliced by Ultimaker Cura 5.6.0\n", "Unknown", "?" },
        .{ ";Sliced by CuraEngine 4.13.0\n", "Unknown", "?" },
        .{ "G28\nG1 X0 Y0 Z0\n", "Unknown", "?" },
    }) |case| {
        const id = try identify(arena.allocator(), case[0]);
        try testing.expectEqualStrings(case[1], id.name);
        try testing.expectEqualStrings(case[2], id.version);
    }
}

test "an estimate template inside serialized settings is not the estimate" {
    try testing.expectEqualStrings(" (normal mode) = 1h 5m 2s", standaloneComment(
        \\; file_start_gcode = G28\n; estimated printing time (normal mode) = {print_time}
        \\  ; estimated printing time (normal mode) = 1h 5m 2s
    , "; estimated printing time").?);
}

const prusa_line = "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00\n";
const orca_line = "; generated by OrcaSlicer 2.1.1 on 2024-08-09 at 09:14:27\n";
const cura_line = ";Generated with Cura_SteamEngine 5.6.0\n";
const bambu_line = "; BambuStudio 1.9\n";
const simplify_line = "; G-Code generated by Simplify3D(R) Version 4.1.2\n";

/// Like `expectParsed` for one field, null when it must be absent.
fn expectField(text: []const u8, comptime name: []const u8, want: @FieldType(Metadata, name)) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = (try parse(arena.allocator(), text, text, text.len)).metadata;
    errdefer std.log.warn("{s} of {s}", .{ name, text });
    try testing.expectEqualDeep(want, @field(got, name));
}

// The expected values of the next five tests are metadata.py's for the same text.

test "a sign never becomes part of a number" {
    // A field whose key must be followed by the number is absent.
    inline for (.{
        .{ prusa_line ++ "; layer_height = -0.2\n", "layer_height" },
        .{ prusa_line ++ "; first_layer_height = -0.3\n", "first_layer_height" },
        .{ prusa_line ++ "; first_layer_temperature = -1\n", "first_layer_extr_temp" },
        .{ prusa_line ++ "; first_layer_bed_temperature = -1\n", "first_layer_bed_temp" },
        .{ prusa_line ++ "; max_z_height: -4\n", "object_height" },
        .{ prusa_line ++ "; total filament used [g] = -1.5\n", "filament_weight_total" },
        .{ prusa_line ++ "; total layers count = -3\n", "layer_count" },
        .{ bambu_line ++ "; total layer number: -1\n", "layer_count" },
        .{ bambu_line ++ "; total filament length [mm] : -2\n", "filament_total" },
        .{ bambu_line ++ "; total filament weight [g] : -3\n", "filament_weight_total" },
        .{ cura_line ++ ";LAYER_COUNT:-3\n", "layer_count" },
        .{ cura_line ++ ";TIME:-5\n", "estimated_time" },
        .{ cura_line ++ ";MAXZ:-1\n", "object_height" },
        .{ simplify_line ++ ";   Plastic weight: -1 g\n", "filament_weight_total" },
        .{ simplify_line ++ ";   Filament length: -5 mm\n", "filament_total" },
    }) |case| try expectField(case[0], case[1], null);
    // Moonraker searches the rest of these lines for digits.
    try expectField(prusa_line ++ "; filament used [mm] = -10\n", "filament_total", 10);
    try expectField(prusa_line ++ "; filament used [g] = -1.5, 2\n", "filament_weights", &.{ 1.5, 2 });
    try expectField(cura_line ++ ";Filament weight = [-5, 10]\n", "filament_weight_total", 15);
    try expectField(prusa_line ++ "; estimated printing time = -5\n", "estimated_time", 0);
    try expectField(simplify_line ++ ";   Build time: -2 hours 30 minutes\n", "estimated_time", 9000);
}

test "malformed and non-finite values serialize as JSON" {
    const text = prusa_line ++ "; layer_height = inf\n; first_layer_temperature = nan\n; filament used [mm] = 1e309\n; nozzle_diameter = \n; total filament used [g] = x\n; estimated printing time (normal mode) = infh nans\n";
    try expectParsed(text, .{
        .slicer = "PrusaSlicer",
        .estimated_time = 0,
        .filament_total = 310,
        .filament_colors = no_strings,
        .extruder_colors = no_strings,
        .filament_temps = no_integers,
        .referenced_tools = no_integers,
    });
    try expectParsed(cura_line ++ ";TIME:-inf\n;MAXZ:nan\n;LAYER_COUNT:x\n;Filament weight = []\n;Filament used: m\n", .{ .slicer = "Cura" });
    try expectField(simplify_line ++ ";   Build time: 1e308 hours\n", "estimated_time", 308 * 3600);
    try expectField(simplify_line ++ ";   Build time: inf hours\n", "estimated_time", 0);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overflow = comptime text ++ "; filament used [g] = " ++ repeat("9", 400) ++ ", 2.5\n; max_z_height: " ++ repeat("9", 400) ++ "\n";
    const got = (try parse(a, overflow, overflow, overflow.len)).metadata;
    try testing.expectEqual(@as(?f64, null), got.object_height);
    try testing.expectEqualSlices(f64, &.{2.5}, got.filament_weights.?);
    const json = try std.json.Stringify.valueAlloc(a, got, .{});
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
}

test "layer counts come from the slicer's own field" {
    try expectField(cura_line ++ ";LAYER_COUNT:120\nG28\n", "layer_count", 120);
    try expectField("; x\n;LAYER_COUNT:120\nG28\n", "layer_count", null);
    try expectField(orca_line ++ "; total layer number: 239\n;LAYER_CHANGE\n;LAYER_CHANGE\n; total layers count = 240\n", "layer_count", 240);
    try expectField(bambu_line ++ "; total layer number: 240\n;LAYER_CHANGE\n", "layer_count", 240);
    // metadata.py does not count layer changes, nor read Bambu's field for OrcaSlicer.
    try expectField(prusa_line ++ ";LAYER_CHANGE\n;LAYER_CHANGE\n", "layer_count", null);
    try expectField(orca_line ++ "; total layer number: 240\n;LAYER_CHANGE\n", "layer_count", null);
}

test "estimated times add each unit once" {
    inline for (.{
        .{ "1h 16m 59s", 4619 }, .{ "16m", 960 },   .{ "1h", 3600 },        .{ "1d 1h", 90000 },
        .{ "1h nope", 3600 },    .{ "3600.5s", 5 }, .{ "1e309h", 1112400 }, .{ "1800", 0 },
    }) |case| try expectField(prusa_line ++ "; estimated printing time (normal mode) = " ++ case[0] ++ "\n", "estimated_time", case[1]);
}

test "object height sources in order of preference" {
    for ([_]struct { []const u8, ?f64 }{
        .{ "; max_z_height: 155.0\n;LAYER_CHANGE\n;Z:1\n", 155 },
        .{ ";LAYER_CHANGE\n;Z:0.2\nG1 Z0.6 F720\n;LAYER_CHANGE\n;Z:12.6\nG1 Z13.2 F720\n", 12.6 },
        .{ ";LAYER_CHANGE\n;Z:x 99\nG1 Z13.2 F720\n", 13.2 },
        .{ ";BEFORE_LAYER_CHANGE\n;0.2\n;BEFORE_LAYER_CHANGE\n;0.4\n;BEFORE_LAYER_CHANGE\n;0.3\nG1 Z9 F1\n", 0.4 },
        .{ "G1 Z0.3 F6000\nG1 Z5.5 F6000\nG1 Z3.2 F6000\n", 5.5 },
        // Only a pure `G1 Z` move counts.
        .{ "G1 X10 Y20 Z5.5 F6000\nG0 Z10.0 F1\n", null },
        .{ "G28\nM106 S255\n", null },
    }) |case| {
        const text = try testing.allocator.print("{s}{s}", .{ prusa_line, case[0] });
        defer testing.allocator.free(text);
        try expectField(text, "object_height", case[1]);
    }
}

test "each window supplies its own fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const block = "; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n";
    const header = prusa_line ++ "; layer_height = 0.3\nG1 Z1.5 F1\n" ++ block;
    const footer = "G1 Z18.6 F1\n; estimated printing time (normal mode) = 2h\n; layer_height = 0.2\n; nozzle_diameter = 0.4\n" ++ block;
    const both = try parse(a, header, footer, 1 << 40);
    try testing.expectEqualStrings("PrusaSlicer", both.metadata.slicer.?);
    // PrusaSlicer.config_data is the end of the file.
    try testing.expectEqual(@as(?f64, 0.2), both.metadata.layer_height);
    try testing.expectEqual(@as(?f64, 0.4), both.metadata.nozzle_diameter);
    try testing.expectEqual(@as(?f64, 7200), both.metadata.estimated_time);
    try testing.expectEqual(@as(?f64, 18.6), both.metadata.object_height);
    try testing.expectEqual(@as(usize, 2), both.thumbnails.len);
    // BambuStudio.config_data is the start.
    const bambu_file = try parse(a, bambu_line ++ "; layer_height = 0.3\n", footer, 1 << 40);
    try testing.expectEqual(@as(?f64, 0.3), bambu_file.metadata.layer_height);
    try testing.expectEqual(@as(?f64, null), bambu_file.metadata.nozzle_diameter);
    // Windows that overlap by one block.
    const whole = header ++ footer;
    const overlapping = try parse(a, header, whole[header.len - block.len ..], whole.len);
    try testing.expectEqual(@as(usize, 2), overlapping.thumbnails.len);
}

test "an empty window or file has no fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualDeep(Result{}, try parse(a, "", "", 0));
    const footer = prusa_line ++ "; layer_height = 0.2\n";
    try testing.expectEqualDeep(Metadata{}, (try parse(a, "", footer, footer.len)).metadata);
    const header_only = try parse(a, footer, "", footer.len);
    try testing.expectEqualStrings("PrusaSlicer", header_only.metadata.slicer.?);
    try testing.expectEqual(@as(?f64, null), header_only.metadata.layer_height);
}

test "parse reports every allocation failure and leaves nothing outside its arena" {
    const block = "; thumbnail begin 32x32 4\n; QUJD\n; thumbnail end\n";
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            for ([_][]const u8{
                prusa_line ++ "; filament_type = PLA;\"A \\\"B\\\"\"\n; filament_colour = #1;#2\n; temperature = 1,2\n; filament used [g] = 1, 2\n" ++ block ++ block,
                "; KISSlicer\n; version 1.6 rev 3\n",
                comptime prusa_line ++ "; filament used [g] = " ++ repeat("1,", 101) ++ "\n; printer_model = " ++ repeat("x", max_string_len + 1) ++ "\n",
            }, [_]usize{ 2, 0, 0 }, [_]usize{ 0, 0, 2 }) |text, thumbnails, errors| {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                const result = try parse(arena.allocator(), text, text, text.len);
                try testing.expectEqual(thumbnails, result.thumbnails.len);
                try testing.expectEqual(errors, result.errors.len);
            }
        }
    }.run, .{});
}

test "lists over 100 entries and strings over 10 KiB fail their field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const many = comptime repeat("1,", 101);
    const long = comptime repeat("x", max_string_len + 1);
    const head = prusa_line;
    for ([_]struct { text: []const u8, errors: []const FieldError }{
        .{ .text = head ++ "; filament used [g] = " ++ many ++ "\n", .errors = &.{.{ .field = "filament_weights", .message = "Parsed value contains too many elements. Detected Count: 101, Max Allowed: 100" }} },
        .{ .text = head ++ "; filament_colour = " ++ many ++ "\n", .errors = &.{.{ .field = "filament_colors", .message = "Parsed value contains too many elements. Detected Count: 101, Max Allowed: 100" }} },
        .{ .text = head ++ "; printer_model = " ++ long ++ "\n", .errors = &.{.{ .field = "printer_model", .message = "Parsed string longer than maximum allowed length. Detected length: 10241, Max Length: 10240" }} },
        .{ .text = head ++ "; filament_type = PLA;" ++ long ++ "\n", .errors = &.{.{ .field = "filament_type", .message = "Parsed array contains string longer than maximum allowed  length at index 1.  Detected length: 10241, Max Length: 10240" }} },
        .{ .text = ";Generated with Cura_SteamEngine 5\n;Filament weight = [" ++ many ++ "]\n", .errors = &.{
            .{ .field = "filament_weight_total", .message = "Parsed value contains too many elements. Detected Count: 101, Max Allowed: 100" },
            .{ .field = "filament_weights", .message = "Parsed value contains too many elements. Detected Count: 101, Max Allowed: 100" },
        } },
    }) |case| {
        const result = try parse(a, case.text, case.text, case.text.len);
        try testing.expectEqualDeep(case.errors, result.errors);
    }
}

test "an overflowing number is absent, not infinity" {
    try expectParsed(comptime "G1 Z" ++ repeat("9", 400) ++ " F1\n", .{});
}

test "ListTokens splits like Moonraker's quoted list pattern" {
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "a,b;c", &.{ "a", "b", "c" } },
        .{ ",;a;;", &.{"a"} },
        .{ "\"a;b\" ;c", &.{ "\"a;b\"", " ", "c" } },
        .{ "\"a\\\"b\",c", &.{ "\"a\\\"b\"", "c" } },
        .{ "\"a,b", &.{ "\"a", "b" } },
        .{ "\"a\\\",b", &.{ "\"a\\\"", "b" } },
    }) |case| {
        var it: ListTokens = .{ .text = case[0] };
        for (case[1]) |want| try testing.expectEqualStrings(want, it.next().?.text);
        try testing.expect(it.next() == null);
    }
}

test "FloatTokens and floatTokenLen match Moonraker's float pattern" {
    var tokens: FloatTokens = .{ .text = "a1.5, -2, .25 3. 1.2.3" };
    for ([_]f64{ 1.5, 2, 0.25, 3, 1.2, 0.3 }) |want| try testing.expectEqual(@as(?f64, want), tokens.next());
    try testing.expectEqual(@as(?f64, null), tokens.next());
    // `parse` drops the infinity.
    tokens = .{ .text = comptime repeat("9", 400) ++ " 2.5" };
    try testing.expectEqual(@as(?f64, std.math.inf(f64)), tokens.next());
    try testing.expectEqual(@as(?f64, 2.5), tokens.next());
    try testing.expectEqual(@as(?f64, 7), sumTokens("1.5, 2.5, 3.0"));
    try testing.expectEqual(@as(?f64, 42), sumTokens("42.0"));
    try testing.expectEqual(@as(?f64, null), sumTokens("n/a"));
}

test "command offsets include bare commands followed by another line" {
    try testing.expectEqual(@as(?usize, 5), gcodeStart("; top\nG28\n; end\n"));
    try testing.expectEqual(@as(?usize, 16), gcodeEnd("; top\nG28\n; end\n"));
    try testing.expectEqual(@as(?usize, 15), gcodeEnd("; top\nG1 X1 Y1\n; end\n"));
    for ([_][]const u8{ "", "\n", "G28 X\n", "\nG28", "\nG28\n", "\nGX 1\n", "\nT0 \n" }) |text| {
        try testing.expectEqual(@as(?usize, null), gcodeStart(text));
        try testing.expectEqual(@as(?usize, null), gcodeEnd(text));
    }
}

test "the older layer comment may have one line between tag and height" {
    try testing.expectEqual(@as(?f64, 3.4), maxBeforeLayerChange(";BEFORE_LAYER_CHANGE\n;0.2\nG1\n;BEFORE_LAYER_CHANGE\nG92 E0\n;3.4\n"));
    try testing.expectEqual(@as(?f64, null), maxBeforeLayerChange(";BEFORE_LAYER_CHANGE\nG1\nG1\n;9\n"));
    try testing.expectEqual(@as(?f64, null), maxBeforeLayerChange(";BEFORE_LAYER_CHANGE\n"));
}

test "thumbnails keep their format and need their declared length" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text =
        "; thumbnail begin 16x24 8\r\n; QUJD\r\n; QUJD\r\n; thumbnail end\r\n" ++
        "; thumbnail_JPG begin 32x32 4\n; QUJD\n; thumbnail_JPG end\n" ++
        "; thumbnail_QOI begin 1x1 4\n; QUJD\n; thumbnail_QOI end\n" ++
        "; thumbnail begin 1x1 5\n; QUJD\n; thumbnail end\n" ++
        "; thumbnail begin 1x1 5000000000\n; QUJD\n; thumbnail end\n" ++
        "; thumbnail begin 1x1\n; QUJD\n; thumbnail end\n" ++
        "; thumbnail begin 1x99999999999999999999 4\n; QUJD\n; thumbnail end\n" ++
        "; thumbnail begin 1x1 4\n; QUJD\n";
    try testing.expect(endsInsideThumbnail(text));
    try testing.expect(!endsInsideThumbnail(text ++ "; thumbnail end\n"));
    try testing.expect(!endsInsideThumbnail("G28\n"));
    var list: std.ArrayList(Thumbnail) = .empty;
    try parseThumbnails(arena.allocator(), text, &list);
    try testing.expectEqualDeep(@as([]const Thumbnail, &.{
        .{ .width = 16, .height = 24, .extension = "png", .data = "QUJDQUJD" },
        .{ .width = 32, .height = 32, .extension = "jpg", .data = "QUJD" },
    }), list.items);
    // Overlapping windows report a block once.
    const block = "; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n";
    const both = try parse(arena.allocator(), block, block, block.len);
    try testing.expectEqual(@as(usize, 1), both.thumbnails.len);
}

const fragments = [_][]const u8{
    "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00\n", "; BambuStudio 1\n",            "; generated by Slic3r 1.3 on x\n",  "Cura_SteamEngine 5\n",
    "Simplify3D(R) Version 5\n",                                    "Simplify3D(R) Version 4\n",    "; KISSlicer\n; version 1 2\n",      " ideaMaker 4,\n",
    "<IceSL 2>\n",                                                  "; Generated by Kiri:Moto 3\n", "; filament used [g] = ",            "; filament_type = \"",
    "; temperature = ",                                             "; first_layer_height = ",      "%",                                 "; estimated printing time",
    ";BEFORE_LAYER_CHANGE\n",                                       ";LAYER_CHANGE\n;Z:",           ";LAYER:0",                          ";HEIGHT:",
    ";Bounding Box: ",                                              ";Dimension: ",                 ";Material Used: ",                  ";Filament Density : ",
    ";Filament weight = [",                                         "]",                            "; temperatureController,\n",        "; temperatureType,extruder\n",
    "; temperatureSetpoints,1|",                                    "temperatureName,Extruder 1\n", "temperatureSetpointTemperatures,",  "G1 Z",
    " F1\n",                                                        " ; z-hop end",                 "; thumbnail begin 1x1 4\n; QUJD\n", "; thumbnail end\n",
    "\n",                                                           " ",                            "; Ext #1 = ",                       "9.5",
    ";Filament Diameter :",                                         "\"",                           "\\\"",                              ",",
    "\nG1 ",
};

/// Text made of `fragments` and single bytes.
fn spliced(alloc: std.mem.Allocator, smith: *testing.Smith) ![]u8 {
    var picks: [24]u8 = undefined;
    smith.bytesWithHash(&picks, 0);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (picks) |pick| {
        if (pick < fragments.len) try text.appendSlice(alloc, fragments[pick]) else try text.append(alloc, pick);
    }
    return text.toOwnedSlice(alloc);
}

fn expectSane(result: Result, size: usize) !void {
    inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
        if (@TypeOf(@field(result.metadata, name)) == ?f64) {
            if (@field(result.metadata, name)) |v| try testing.expect(std.math.isFinite(v) and v >= 0);
        }
    }
    if (result.metadata.gcode_end_byte) |end| try testing.expect(end <= size);
}

test "fuzz parse: spliced fragments of every slicer never crash and give finite values" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const text = try spliced(arena.allocator(), smith);
            const cut = smith.valueRangeAtMostWithHash(u16, 0, @intCast(text.len), 1);
            const from = smith.valueRangeAtMostWithHash(u16, 0, @intCast(text.len), 2);
            try expectSane(try parse(arena.allocator(), text[0..cut], text[from..], text.len), text.len);
        }
    }.run, .{});
}

test "fuzz parse: arbitrary bytes in either window never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var buf: [2048]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const cut = smith.valueRangeAtMostWithHash(u16, 0, buf.len, 1);
            try expectSane(try parse(arena.allocator(), buf[0..cut], buf[cut..], buf.len), buf.len);
        }
    }.run, .{});
}

test "fuzz OrcaSlicer fields keep their durations and layer counts" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            const hours = smith.valueRangeAtMostWithHash(u16, 0, 1000, 0);
            const minutes = smith.valueRangeAtMostWithHash(u16, 0, 59, 1);
            const seconds = smith.valueRangeAtMostWithHash(u16, 0, 59, 2);
            const layers = smith.valueRangeAtMostWithHash(u16, 0, 65535, 3);
            var buf: [512]u8 = undefined;
            // The template in serialized settings comes first and must lose.
            const text = try std.mem.print(&buf, "{s}; start = {s} 9h\r\n\t{s} (normal mode) = {d}h {d}m {d}s\n;LAYER_CHANGE\n; total layers count = {d}\n", .{ orca_line, estimate, estimate, hours, minutes, seconds, layers });
            const expected: f64 = @floatFromInt(@as(u32, hours) * 3600 + @as(u32, minutes) * 60 + seconds);
            try expectField(text, "estimated_time", expected);
            try expectField(text, "layer_count", layers);
        }
        const estimate = "; estimated printing time";
    }.run, .{});
}

test "fuzz thumbnail data is copied out of its source" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const data = std.fmt.bytesToHex(bytes, .lower);
            const split = smith.valueRangeAtMostWithHash(u8, 0, data.len, 1);
            const text = try a.print("; thumbnail begin 32x24 {d}\n; {s}\n; {s}\n; thumbnail end\n", .{ data.len, data[0..split], data[split..] });
            var list: std.ArrayList(Thumbnail) = .empty;
            try parseThumbnails(a, text, &list);
            @memset(text, 0);
            try testing.expectEqualDeep(@as([]const Thumbnail, &.{.{ .width = 32, .height = 24, .extension = "png", .data = &data }}), list.items);
        }
    }.run, .{});
}

test "fuzz parseThumbnails: every block has its declared length" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var fill: [256]u8 = undefined;
            smith.bytesWithHash(&fill, 0);
            for (&fill, 0..) |*c, i| if (i < 12) {
                c.* = "0123456789 x"[c.* % 12];
            };
            const text = try arena.allocator().print("; thumbnail begin {s}\n; thumbnail end\n", .{fill[0..smith.valueRangeAtMostWithHash(u16, 0, fill.len, 1)]});
            const cut = text[0..smith.valueRangeAtMostWithHash(u16, 0, @intCast(text.len), 2)];
            _ = endsInsideThumbnail(cut);
            var list: std.ArrayList(Thumbnail) = .empty;
            try parseThumbnails(arena.allocator(), cut, &list);
            for (list.items) |thumbnail| try testing.expect(thumbnail.data.len <= cut.len and thumbnail.width >= 0 and thumbnail.height >= 0);
            if (blockHeader(cut)) |values| try testing.expect(values[0] >= 0 and values[1] >= 0 and values[2] >= 0);
        }
    }.run, .{});
}

test "fuzz identify: a name and version come from one header line" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const text = try spliced(arena.allocator(), smith);
            const id = try identify(arena.allocator(), text);
            try testing.expect(std.mem.findScalar(u8, id.name, '\n') == null and std.mem.findScalar(u8, id.version, '\n') == null);
            try testing.expectEqual(id.slicer == &unknown, std.mem.eql(u8, id.name, "Unknown"));
            if (generatedBy(text)) |by| try testing.expect(std.mem.find(u8, text, by) != null);
            if (versionBeforeOn(text, "Slic3r ", true)) |version| try testing.expect(std.ascii.isDigit(version[0]));
        }
    }.run, .{});
}

test "fuzz line lookups stay inside one line of the text" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            for (&buf) |*c| c.* = "k:; \t\r\nx"[c.* % 8];
            const text = buf[0..smith.valueRangeAtMostWithHash(u16, 0, buf.len, 1)];
            const found = [_]?[]const u8{
                lineAfter(text, "k"),                         standaloneComment(text, "k"),                       standaloneLine(text, "k"),
                textAfter(text, .{ .key = "k", .mid = ":" }), textAfter(text, .{ .key = "k", .indented = true }), textAfter(text, .{ .key = "k", .mid = ":", .indented = true }),
            };
            for (found) |maybe| if (maybe) |line| {
                try testing.expect(@intFromPtr(line.ptr) >= @intFromPtr(text.ptr) and @intFromPtr(line.ptr) + line.len <= @intFromPtr(text.ptr) + text.len);
                try testing.expect(std.mem.findScalar(u8, line, '\n') == null);
            };
            try testing.expectEqual(std.mem.findScalar(u8, text, 'k') != null, found[0] != null);
            if (endOfLabel(text, ":")) |end| try testing.expect(text[end - 1] == ':' and end <= max_label_len);
            for (0..text.len) |at| if (isIndented(text, at)) try testing.expect(std.mem.findScalar(u8, text[0..at], ';') != null);
        }
    }.run, .{});
}

test "fuzz Numbers: matches are digits in order with their unit" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            for (&buf) |*c| c.* = "k#=; \n1.m"[c.* % 9];
            const text = buf[0..smith.valueRangeAtMostWithHash(u16, 0, buf.len, 1)];
            for ([_]Number{ .{ .key = "k" }, .{ .key = "k", .unit = " m" }, .{ .key = "k", .mid = "=" }, .{ .key = "k", .indented = true, .unit = "m" } }) |source| {
                var it: Numbers = .{ .text = text, .source = source };
                var last: usize = 0;
                while (it.next()) |digits| {
                    try testing.expect(it.pos > last and it.pos <= text.len);
                    last = it.pos;
                    try testing.expect(try std.fmt.parseFloat(f64, digits) >= 0);
                    try testing.expect(hasUnit(text[it.pos..], source.unit));
                }
            }
        }
    }.run, .{});
}

test "fuzz heights and temperatures are absent or not negative" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const text = try spliced(arena.allocator(), smith);
            const p: Parser = .{ .arena = arena.allocator(), .header = text, .footer = text, .slicer = &ideamaker };
            for ([_]?f64{
                maxBeforeLayerChange(text), heightOfLayer(text, ";LAYER:0"), maxKiriZ(text),  p.setpoint("extruder"),
                p.setpoint("platform"),     p.ideamakerWeight(),             sumTokens(text), p.float(unknown.object_height),
            }) |value| if (value) |v| try testing.expect(v >= 0);
            // Taken whole from its list, where a sign may precede it.
            _ = p.namedTemperature("Extruder 1");
            if (p.integer(cura.layer_count)) |count| try testing.expect(count >= 0);
        }
    }.run, .{});
}

test "fuzz lists and strings respect their limits" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [512]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            for (&buf, 0..) |*c, i| if (i % 4 != 0) {
                c.* = "\"\\,; 19."[c.* % 8];
            };
            const text = buf[0..smith.valueRangeAtMostWithHash(u16, 0, buf.len, 1)];
            const line = try std.mem.concat(a, u8, &.{ "key ", text });
            var p: Parser = .{ .arena = a, .header = line, .footer = line, .slicer = &prusa };
            const list = try p.list("f", text);
            if (list) |values| {
                try testing.expect(values.len <= max_list_len);
                for (values) |value| try testing.expect(value.len > 0);
            }
            try testing.expectEqual(list == null, p.errors.items.len == 1);
            if (try p.integers("f", text)) |values| try testing.expectEqual(list.?.len, values.len);
            if (try p.weights("f", text)) |values| for (values) |value| try testing.expect(value >= 0);
            if (try p.joined("f", "key ")) |value| try testing.expect(value.len > 0);
            if (try p.string("f", &.{.{ .key = "key " }})) |value| try testing.expect(codepoints(value) <= max_string_len and !std.mem.startsWith(u8, value, "\""));
        }
    }.run, .{});
}

test "fuzz scanners: arbitrary bytes stay in bounds and terminate" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            for (&buf, 0..) |*c, i| if (i % 2 == 0) {
                c.* = "\"\\,; \n\rGM1.x"[c.* % 12];
            };
            const text = buf[0..smith.valueRangeAtMostWithHash(u8, 0, 255, 1)];
            var floats: FloatTokens = .{ .text = text };
            var n: usize = 0;
            while (floats.next()) |v| : (n += 1) try testing.expect(v >= 0 and n < text.len);
            var list: ListTokens = .{ .text = text };
            var last: usize = 0;
            while (list.next()) |token| {
                try testing.expect(token.text.len > 0 and list.pos > last and list.pos <= text.len);
                last = list.pos;
            }
            const start = gcodeStart(text);
            const end = gcodeEnd(text);
            try testing.expectEqual(start == null, end == null);
            if (start) |s| try testing.expect(s < end.? and end.? <= text.len);
            var thumbnails: std.ArrayList(Thumbnail) = .empty;
            try parseThumbnails(arena.allocator(), text, &thumbnails);
            _ = duration(text, &.{ .{ "x", 60 }, .{ "G", 1 } });
        }
    }.run, .{});
}
