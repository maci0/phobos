//! The page at `/`, Moonraker's `WelcomeHandler`: what the server knows about
//! itself, as one HTML document that loads nothing else. A visitor without
//! access learns only what the API tells it without access.

const std = @import("std");
const util_b64 = @import("../util/b64.zig");
const net = std.Io.net;
const Writer = std.Io.Writer;
const Value = std.json.Value;

const build_options = @import("build_options");
const http = @import("http.zig");
const jsonrpc = @import("../jsonrpc.zig");
const methods = @import("../server/methods.zig");
const truncateUtf8 = @import("../util/unicode_case.zig").truncateUtf8;
const KlippyState = @import("../components/klippy_connection.zig").State;

const template = @embedFile("welcome.html");

/// The page's own style sheet, by its hash, and the inline icon. No script.
const policy = blk: {
    @setEvalBranchQuota(1_000_000);
    const start = std.mem.find(u8, template, "<style>").? + "<style>".len;
    const end = std.mem.find(u8, template, "</style>").?;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(template[start..end], &digest, .{});
    var hash: [util_b64.standard.calcSize(digest.len)]u8 = undefined;
    _ = util_b64.standard.encode(&hash, &digest);
    break :blk "default-src 'none'; style-src 'sha256-" ++ hash ++ "'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
};

/// No CORS headers: as in Moonraker, no other origin may read the page.
pub const headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=UTF-8" },
    .{ .name = "Cache-Control", .value = "no-store" },
    .{ .name = "Content-Security-Policy", .value = policy },
    .{ .name = "X-Content-Type-Options", .value = "nosniff" },
    .{ .name = "X-Frame-Options", .value = "DENY" },
    .{ .name = "Referrer-Policy", .value = "no-referrer" },
};

const Slot = enum { theme, moon, state, details };
const Part = struct { text: []const u8, slot: ?Slot };

/// `template`, cut at each `{{slot}}`.
const parts = blk: {
    @setEvalBranchQuota(1_000_000);
    var list: []const Part = &.{};
    var rest: []const u8 = template;
    while (std.mem.cut(u8, rest, "{{")) |cut| {
        const name, const tail = std.mem.cut(u8, cut[1], "}}").?;
        list = list ++ [_]Part{.{ .text = cut[0], .slot = @field(Slot, name) }};
        rest = tail;
    }
    break :blk list ++ [_]Part{.{ .text = rest, .slot = null }};
};

/// The newest announcements shown; a web interface lists them all.
const max_announcements = 5;
const max_title_bytes = 200;
const max_description_bytes = 600;

/// What the page says. Strings are escaped as they are written.
const View = struct {
    /// Null for a visitor without access.
    server: ?Status = null,
    /// The visitor's address. Null when it is not an IP address.
    client: ?[]const u8 = null,
    /// A proxy passed the request on.
    proxied: bool = false,
    login_required: bool = false,
    /// The `Host` that the visitor asked for.
    host: ?[]const u8 = null,
    cors: bool = false,
};

const Status = struct {
    klippy: KlippyState = .disconnected,
    /// Klippy's own words about `klippy`, or "".
    message: []const u8 = "",
    socket_path: []const u8 = "",
    connections: i64 = 0,
    failed: []const Value = &.{},
    warnings: []const Value = &.{},
    announcements: []const Value = &.{},
};

/// GET `/`: 200 for every visitor. The body lives in `alloc`, the request arena.
pub fn response(srv: *http.Server, creds: http.HttpCreds, authorized: bool, alloc: std.mem.Allocator) !http.Response {
    const view = try gather(srv, creds, authorized, alloc);
    var out: Writer.Allocating = try .initCapacity(alloc, template.len + 4096);
    try render(&out.writer, view);
    return .{ .status = .ok, .body = out.written(), .headers = &headers };
}

/// Read the state from the handlers of the API and the Klippy connection, under
/// one Core lock so that a state and its message belong together.
fn gather(srv: *http.Server, creds: http.HttpCreds, authorized: bool, alloc: std.mem.Allocator) !View {
    var view: View = .{
        .client = if (creds.remote_ip) |ip| (if (isAddress(ip)) ip else null) else null,
        .proxied = creds.proxy_ip != null,
        .host = if (creds.host) |host| (if (isHost(host)) host else null) else null,
        .cors = srv.cors_domains.len != 0,
    };
    srv.core.lock(srv.io);
    defer srv.core.unlock(srv.io);
    if (!authorized) {
        const access = try answer(srv, "/access/info", .null, alloc);
        if (access.get("login_required")) |required| view.login_required = required == .bool and required.bool;
        return view;
    }

    var params: std.json.ObjectMap = .empty;
    try params.put(alloc, "raw", .{ .bool = true });
    try params.put(alloc, "include_dismissed", .{ .bool = false });
    const info = try answer(srv, "/server/info", .{ .object = params }, alloc);
    const news = try answer(srv, "/server/announcements/list", .{ .object = params }, alloc);
    var status: Status = .{
        .klippy = std.meta.stringToEnum(KlippyState, text(info, "klippy_state")) orelse .disconnected,
        .failed = items(info, "failed_components"),
        .warnings = items(info, "warnings"),
        .announcements = items(news, "entries"),
    };
    if (info.get("websocket_count")) |count| if (count == .integer) {
        status.connections = count.integer;
    };
    if (srv.klippy_ctx) |klippy| {
        status.message = try alloc.dupe(u8, klippy.state_message[0..klippy.state_message_len]);
        status.socket_path = klippy.uds_path;
    }
    view.server = status;
    return view;
}

/// The object that a GET route answers, empty when it is not registered. Core held.
fn answer(srv: *http.Server, path: []const u8, params: Value, alloc: std.mem.Allocator) !std.json.ObjectMap {
    const route = srv.reg.lookup(.GET, path) orelse return .empty;
    const result = try jsonrpc.callHandlerTramp(route.handler, route.ctx, params, alloc);
    return if (result == .object) result.object else .empty;
}

fn text(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

fn items(object: std.json.ObjectMap, key: []const u8) []const Value {
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

/// A forwarded client address is whatever the header says.
fn isAddress(address: []const u8) bool {
    _ = net.IpAddress.parse(address, 0) catch return false;
    return true;
}

/// True for the characters of a host name or address and a port, so that the
/// host is a link target without a path or credentials.
fn isHost(host: []const u8) bool {
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-_:[]", c) == null) return false;
    return host.len != 0 and host.len <= 255;
}

/// The host of `host:port`, null when it has no port.
fn withoutPort(host: []const u8) ?[]const u8 {
    const colon = std.mem.findScalarLast(u8, host, ':') orelse return null;
    if (colon == 0 or std.mem.findScalar(u8, host[colon..], ']') != null) return null;
    return host[0..colon];
}

const Escaped = struct {
    text: []const u8,

    pub fn format(self: Escaped, w: *Writer) Writer.Error!void {
        for (self.text) |c| switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            else => try w.writeByte(c),
        };
    }
};

/// `{f}` writes `unsafe` as HTML text or as a quoted attribute value.
fn esc(unsafe: []const u8) Escaped {
    return .{ .text = unsafe };
}

fn render(w: *Writer, view: View) Writer.Error!void {
    for (parts) |part| {
        try w.writeAll(part.text);
        switch (part.slot orelse continue) {
            .theme => try w.writeAll(theme(view)),
            .moon => try w.writeAll(if (view.server != null and view.server.?.klippy == .startup) "6 90" else "118 86"),
            .state => try writeState(w, view),
            .details => try writeDetails(w, view),
        }
    }
}

fn theme(view: View) []const u8 {
    const server = view.server orelse return "night";
    return switch (server.klippy) {
        .disconnected => "night",
        .startup => "sunset",
        .ready => if (server.failed.len + server.warnings.len == 0) "sunset" else "day",
        .@"error", .shutdown => "day",
    };
}

const check_again =
    \\
    \\<a class="again" href="?">Check again</a>
;

/// The state in one sentence, then what to do about it.
fn writeState(w: *Writer, view: View) Writer.Error!void {
    const server = view.server orelse {
        try writeStranger(w, view);
        return writeInterfaceHint(w, view);
    };
    switch (server.klippy) {
        .ready => {
            if (server.warnings.len != 0) {
                try w.print("<h1>Klipper is ready, but phobos has {d} warning{s}.</h1>", .{ server.warnings.len, if (server.warnings.len == 1) "" else "s" });
            } else if (server.failed.len != 0) {
                try w.writeAll("<h1>Klipper is ready, but part of phobos did not load.</h1>");
            } else try w.writeAll("<h1>All is well: Klipper is ready.</h1>");
            if (server.warnings.len + server.failed.len != 0) try w.writeAll(
                \\
                \\<p>The list is below. Correct the configuration file, then restart phobos.</p>
            );
            try writeInterfaceHint(w, view);
        },
        .startup => try w.writeAll(
            \\<h1>Klipper is still starting.</h1>
            \\<p>It needs a few seconds after a restart. If this page says the same in a minute, read <a href="server/files/klippy.log">klippy.log</a>.</p>
        ++ check_again),
        .@"error", .shutdown => {
            try w.writeAll(if (server.klippy == .shutdown) "<h1>Klipper has shut down.</h1>" else "<h1>Klipper reports an error.</h1>");
            if (server.message.len != 0) {
                const cause, const rest = std.mem.cutScalar(u8, server.message, '\n') orelse .{ server.message, "" };
                try w.print("\n<blockquote><b>{f}</b>{f}</blockquote>", .{ esc(cause), esc(rest) });
            }
            try w.writeAll(
                \\
                \\<p>The details are in <a href="server/files/klippy.log">klippy.log</a>. Correct the cause, then restart Klipper from your web interface.</p>
            ++ check_again);
        },
        .disconnected => {
            try w.writeAll(
                \\<h1>phobos cannot reach Klipper.</h1>
                \\<p>Check that the Klipper service is running
            );
            if (server.socket_path.len != 0) try w.print(" and opens its API socket at <code>{f}</code>", .{esc(server.socket_path)});
            try w.writeAll(". phobos tries again every second.</p>" ++ check_again);
        },
    }
}

/// `writeState` for a visitor without access.
fn writeStranger(w: *Writer, view: View) Writer.Error!void {
    try w.writeAll("<h1>phobos does not know this device.</h1>\n");
    if (view.login_required) {
        try w.writeAll("<p>Everyone has to sign in here. You can do that in your web interface.</p>");
    } else if (view.client) |client| {
        try w.print(
            \\<p>That is normal if you sign in or use an API key in your web interface. To let this device in without either, add it to the configuration file, usually moonraker.conf, and restart phobos:</p>
            \\<pre>[authorization]
            \\trusted_clients:
            \\    {f}</pre>
        , .{esc(client)});
        // A list replaces the trust in loopback that holds without the section.
        try w.writeAll(if (view.proxied)
            "\n<p>The request came through a proxy. The address of the proxy has to be in the list too.</p>"
        else
            "\n<p>If the file has no such section yet, add 127.0.0.1 as well, so that programs on the printer keep their access.</p>");
    } else try w.writeAll("<p>That is normal if you sign in or use an API key in your web interface.</p>");
    try w.writeAll(check_again);
}

/// Most visitors of this address look for a web interface on the default port.
fn writeInterfaceHint(w: *Writer, view: View) Writer.Error!void {
    const host = withoutPort(view.host orelse return) orelse return;
    try w.print(
        \\
        \\<p>Looking for Fluidd or Mainsail? They usually answer at <a href="//{f}/">{f}</a>, without the port.</p>
    , .{ esc(host), esc(host) });
}

fn writeDetails(w: *Writer, view: View) Writer.Error!void {
    if (view.server) |server| {
        try writeList(w, "Not loaded", server.failed);
        try writeList(w, "Warnings", server.warnings);
    }
    try w.writeAll("<dl>\n");
    if (view.host) |host| try w.print("<div><dt>This server</dt><dd>{f}</dd></div>\n", .{esc(host)});
    try w.print("<div><dt>Your device</dt><dd>{f}<small>{s}</small></dd></div>\n", .{
        esc(view.client orelse "Unknown address"),
        if (view.server != null) "May use the API." else "May not use the API.",
    });
    if (view.server) |server| try w.print("<div><dt>Open WebSocket connections</dt><dd>{d}</dd></div>\n", .{server.connections});
    try w.writeAll(if (view.cors)
        \\<div><dt>Requests from other websites</dt><dd>Allowed<small>If the site matches <code>cors_domains</code> in <code>[authorization]</code>.</small></dd></div>
        \\
    else
        \\<div><dt>Requests from other websites</dt><dd>Blocked<small>Set <code>cors_domains</code> in <code>[authorization]</code> to allow some.</small></dd></div>
        \\
    );
    if (view.server != null) try w.writeAll("<div><dt>Version</dt><dd>phobos " ++ build_options.phobos_version ++ "<small>Moonraker API " ++ methods.api_version_string ++ "</small></dd></div>\n");
    try w.writeAll("</dl>");
    if (view.server) |server| try writeAnnouncements(w, server.announcements);
}

/// A section with one line for each string of `lines`, or nothing.
fn writeList(w: *Writer, comptime title: []const u8, lines: []const Value) Writer.Error!void {
    if (lines.len == 0) return;
    try w.writeAll("<section>\n<h2>" ++ title ++ "</h2>\n<ul>\n");
    for (lines) |line| try w.print("<li>{f}</li>\n", .{esc(if (line == .string) line.string else "")});
    try w.writeAll("</ul>\n</section>\n");
}

/// `entries` of `/server/announcements/list`, newest first.
fn writeAnnouncements(w: *Writer, entries: []const Value) Writer.Error!void {
    if (entries.len == 0) return;
    try w.writeAll("\n<section>\n<h2>Announcements</h2>\n<ul>\n");
    for (entries[0..@min(entries.len, max_announcements)]) |entry| {
        if (entry != .object) continue;
        const title = esc(truncateUtf8(text(entry.object, "title"), max_title_bytes));
        const url = text(entry.object, "url");
        // A feed must not choose another scheme, such as `javascript:`.
        if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://"))
            try w.print("<li><a href=\"{f}\"><b>{f}</b></a>", .{ esc(url), title })
        else
            try w.print("<li><b>{f}</b>", .{title});
        try w.print("{f}</li>\n", .{esc(truncateUtf8(text(entry.object, "description"), max_description_bytes))});
    }
    try w.writeAll("</ul>\n");
    if (entries.len > max_announcements) try w.print("<p>Your web interface shows {d} more.</p>\n", .{entries.len - max_announcements});
    try w.writeAll("</section>");
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;
const TestServer = @import("../testutil/server.zig").TestServer;

fn has(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("not found: {s}\nin: {s}\n", .{ needle, haystack[std.mem.find(u8, haystack, "</svg>\n<h1>") orelse 0 ..] });
    return error.TestExpectedText;
}

fn lacks(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) return;
    std.debug.print("found: {s}\n", .{needle});
    return error.TestUnexpectedText;
}

/// The page for `view`, owned by the caller.
fn rendered(alloc: std.mem.Allocator, view: View) ![]u8 {
    var out: Writer.Allocating = .init(alloc);
    defer out.deinit();
    try render(&out.writer, view);
    return out.toOwnedSlice();
}

/// Send `request` and return everything the server answers until it closes.
fn exchange(ts: *TestServer, request: []const u8, out: []u8) ![]const u8 {
    const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
    const stream = try (try net.IpAddress.parse("127.0.0.1", ts.port())).connect(ts.io, .{ .mode = .stream });
    defer stream.close(ts.io);
    var deadline: SocketDeadline = .{ .base_io = ts.io, .timeout = .{ .deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var send: [256]u8 = undefined;
    var w = stream.writer(deadline.io(), &send);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var receive: [1024]u8 = undefined;
    var r = stream.reader(deadline.io(), &receive);
    return out[0..try r.interface.readSliceShort(out)];
}

test "esc: HTML text and quoted attributes keep their meaning" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("&lt;a href=&quot;x&quot;&gt;&#39;&amp;amp;", try std.mem.print(&buf, "{f}", .{esc("<a href=\"x\">'&amp;")}));
    try testing.expectEqualStrings("24 °C\n", try std.mem.print(&buf, "{f}", .{esc("24 °C\n")}));
    try testing.expectEqualStrings("", try std.mem.print(&buf, "{f}", .{esc("")}));
}

test "fuzz esc: no markup survives and the text can be recovered" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [64]u8 = undefined;
            const input = buf[0..smith.valueRangeAtMostWithHash(u8, 0, buf.len, 0)];
            smith.bytesWithHash(input, 1);
            var out: [buf.len * 6]u8 = undefined;
            const escaped = try std.mem.print(&out, "{f}", .{esc(input)});
            try testing.expect(std.mem.findAny(u8, escaped, "<>\"'") == null);
            var rest = escaped;
            for (input) |c| {
                const entity: []const u8 = switch (c) {
                    '&' => "&amp;",
                    '<' => "&lt;",
                    '>' => "&gt;",
                    '"' => "&quot;",
                    '\'' => "&#39;",
                    else => &.{c},
                };
                try testing.expect(std.mem.startsWith(u8, rest, entity));
                rest = rest[entity.len..];
            }
            try testing.expectEqual(@as(usize, 0), rest.len);
        }
    }.run, .{});
}

test "isAddress, isHost and withoutPort" {
    for ([_][]const u8{ "192.168.1.23", "::1", "fe80::1", "::ffff:10.0.0.1" }) |good| try testing.expect(isAddress(good));
    for ([_][]const u8{ "", "printer", "10.0.0.1<b>", "10.0.0.1, 10.0.0.2" }) |bad| try testing.expect(!isAddress(bad));
    for ([_][]const u8{ "printer.local", "192.168.1.5:7125", "[::1]:7125" }) |good| try testing.expect(isHost(good));
    for ([_][]const u8{ "", "a/b", "user@host", "a b", "a\"b", &@as([256]u8, @splat('x')) }) |bad| try testing.expect(!isHost(bad));
    try testing.expectEqualStrings("192.168.1.5", withoutPort("192.168.1.5:7125").?);
    try testing.expectEqualStrings("[::1]", withoutPort("[::1]:7125").?);
    for ([_][]const u8{ "", "printer.local", "[::1]", ":7125" }) |none| try testing.expectEqual(null, withoutPort(none));
}

test "fuzz isAddress, isHost and withoutPort" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [48]u8 = undefined;
            const input = buf[0..smith.valueRangeAtMostWithHash(u8, 0, buf.len, 0)];
            smith.bytesWithHash(input, 1);
            if (isAddress(input) or isHost(input)) try testing.expect(std.mem.findAny(u8, input, "<>\"'&/@? ") == null);
            if (withoutPort(input)) |host| {
                try testing.expect(host.len != 0 and host.len < input.len);
                try testing.expect(std.mem.startsWith(u8, input, host));
            }
        }
    }.run, .{});
}

test "the policy names the hash of the style sheet and allows no script" {
    const sheet = std.mem.cut(u8, std.mem.cut(u8, template, "<style>").?[1], "</style>").?[0];
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sheet, &digest, .{});
    var hash: [44]u8 = undefined;
    try has(policy, std.base64.standard.Encoder.encode(&hash, &digest));
    try has(policy, "default-src 'none'");
    // The policy would block these.
    for ([_][]const u8{ "<script", " style=", " onclick=", "{{", "\u{2014}" }) |banned| for (parts) |part| try lacks(part.text, banned);
    try testing.expectEqual(null, std.mem.find(u8, sheet, "url("));
}

test "each state has its sentence, its sky and its advice" {
    const alloc = testing.allocator;
    const warnings = [_]Value{ .{ .string = "[ldap] is not supported" }, .{ .string = "[power x] not loaded" } };
    const failed = [_]Value{.{ .string = "ldap" }};
    const host = "192.168.1.5:7125";
    const cases = [_]struct { View, []const u8, []const u8, []const u8 }{
        .{ .{ .host = host, .server = .{ .klippy = .ready } }, "sunset", "All is well: Klipper is ready.", "<a href=\"//192.168.1.5/\">192.168.1.5</a>" },
        .{ .{ .server = .{ .klippy = .startup } }, "sunset", "Klipper is still starting.", "translate(6 90)" },
        .{ .{ .server = .{ .klippy = .ready, .warnings = &warnings, .failed = &failed } }, "day", "Klipper is ready, but phobos has 2 warnings.", "<li>[ldap] is not supported</li>" },
        .{ .{ .server = .{ .klippy = .ready, .warnings = warnings[1..] } }, "day", "Klipper is ready, but phobos has 1 warning.", "<h2>Warnings</h2>" },
        .{ .{ .server = .{ .klippy = .ready, .failed = &failed } }, "day", "Klipper is ready, but part of phobos did not load.", "<h2>Not loaded</h2>\n<ul>\n<li>ldap</li>" },
        .{ .{ .server = .{ .klippy = .shutdown, .message = "Timer too close\nThis often" } }, "day", "Klipper has shut down.", "<blockquote><b>Timer too close</b>This often</blockquote>" },
        .{ .{ .server = .{ .klippy = .@"error", .message = "Unable to connect" } }, "day", "Klipper reports an error.", "<b>Unable to connect</b></blockquote>" },
        .{ .{ .server = .{ .socket_path = "/tmp/uds" } }, "night", "phobos cannot reach Klipper.", "its API socket at <code>/tmp/uds</code>." },
        .{ .{ .client = "10.0.0.7" }, "night", "phobos does not know this device.", "trusted_clients:\n    10.0.0.7</pre>" },
        .{ .{ .client = "10.0.0.7" }, "night", "phobos does not know this device.", "add 127.0.0.1 as well" },
        .{ .{ .client = "10.0.0.7", .proxied = true }, "night", "phobos does not know this device.", "The address of the proxy has to be in the list too." },
        .{ .{ .client = "10.0.0.7", .login_required = true }, "night", "phobos does not know this device.", "Everyone has to sign in here." },
    };
    for (cases) |case| {
        const view, const sky, const sentence, const advice = case;
        const page = try rendered(alloc, view);
        defer alloc.free(page);
        var buf: [128]u8 = undefined;
        try has(page, try std.mem.print(&buf, "class=\"{s}\"", .{sky}));
        try testing.expectEqualStrings(sky, theme(view));
        try has(page, try std.mem.print(&buf, "<h1>{s}</h1>", .{sentence}));
        try has(page, advice);
        try testing.expect(page.len < 12 * 1024);
        try lacks(page, "{{");
        if (view.login_required) try lacks(page, "trusted_clients");
    }
}

test "announcements: newest five, http links only, long text cut" {
    const alloc = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = (try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\[{"title":"A & B","url":"https://example.org/?a=1&b=\"","description":"<i>x</i>"},
        \\{"title":"script","url":"javascript:alert(1)","description":"y"},7,{},{},{},{}]
    , .{})).array.items;
    const page = try rendered(alloc, .{ .server = .{ .klippy = .ready, .announcements = entries } });
    defer alloc.free(page);
    try has(page, "<li><a href=\"https://example.org/?a=1&amp;b=&quot;\"><b>A &amp; B</b></a>&lt;i&gt;x&lt;/i&gt;</li>");
    try has(page, "<li><b>script</b>y</li>");
    try lacks(page, "javascript:");
    try has(page, "Your web interface shows 2 more.");
}

/// A view with `s` wherever text from outside phobos can be.
fn hostileView(s: []const u8, klippy: KlippyState, stranger: bool, arena: std.mem.Allocator) !View {
    const list = try arena.alloc(Value, 2);
    @memset(list, .{ .string = s });
    var entry: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "title", "description" }) |key| try entry.put(arena, key, .{ .string = s });
    try entry.put(arena, "url", .{ .string = try arena.print("https://{s}", .{s}) });
    const entries = try arena.dupe(Value, &.{.{ .object = entry }});
    return .{
        .client = s,
        .host = try arena.print("{s}:1", .{s}),
        .server = if (stranger) null else .{ .klippy = klippy, .message = s, .socket_path = s, .failed = list, .warnings = list, .announcements = entries },
    };
}

test "fuzz render: text from outside changes no markup" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [64]u8 = undefined;
            const input = buf[0..smith.valueRangeAtMostWithHash(u8, 1, buf.len, 0)];
            smith.bytesWithHash(input, 1);
            const states = std.enums.values(KlippyState);
            const state = states[smith.valueRangeAtMostWithHash(u8, 0, states.len - 1, 2)];
            const stranger = smith.valueRangeAtMostWithHash(u8, 0, 1, 3) == 1;
            const page = try rendered(a, try hostileView(input, state, stranger, a));
            const plain = try rendered(a, try hostileView("x", state, stranger, a));
            for ("<>\"") |c| try testing.expectEqual(std.mem.countScalar(u8, plain, c), std.mem.countScalar(u8, page, c));
        }
    }.run, .{});
}

test "GET / over a socket: the page, its headers and the other verbs" {
    const alloc = testing.allocator;
    const ts = try TestServer.init(alloc);
    defer ts.stop();
    var buf: [16 * 1024]u8 = undefined;
    const page = try exchange(ts, "GET /?x=1 HTTP/1.1\r\nHost: 192.168.1.5:7125\r\nOrigin: http://192.168.1.5:7125\r\nConnection: close\r\n\r\n", &buf);
    try testing.expect(std.mem.startsWith(u8, page, "HTTP/1.1 200 OK\r\n"));
    for (headers) |header| {
        var line: [512]u8 = undefined;
        try has(page, try std.mem.print(&line, "\r\n{s}: {s}\r\n", .{ header.name, header.value }));
    }
    try lacks(page, "Access-Control");
    try lacks(page, "application/json");
    for ([_][]const u8{ "phobos cannot reach Klipper.", "/tmp/klippy_uds", "192.168.1.5:7125", "127.0.0.1<small>May use the API.", "phobos " ++ build_options.phobos_version }) |shown| try has(page, shown);

    for ([_][]const u8{ "HEAD", "POST", "PUT", "DELETE", "PATCH" }) |verb| {
        var request: [128]u8 = undefined;
        const refused = try exchange(ts, try std.mem.print(&request, "{s} / HTTP/1.1\r\nHost: a\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{verb}), &buf);
        try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 405 Method Not Allowed\r\n"));
        try has(refused, "\r\nAllow: GET, OPTIONS\r\n");
    }
}

test "GET / follows Klippy and escapes hostile configuration and messages" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "m.cfg", .data = "[</li><script>alert('1')</script>]\nx: 1\n" });
    const config_path = try tmp.dir.realPathFileAlloc(testing.io, "m.cfg", alloc);
    defer alloc.free(config_path);
    const ts = try TestServer.initWithConfig(alloc, config_path);
    defer ts.stop();
    try ts.startKlippyBridge();
    const warned = try ts.get(alloc, "/");
    defer alloc.free(warned);
    try has(warned, "Klipper is ready, but phobos has 1 warning.");
    const escaped = "&lt;/li&gt;&lt;script&gt;alert(&#39;1&#39;)&lt;/script&gt;";
    try has(warned, "<h2>Not loaded</h2>\n<ul>\n<li>" ++ escaped ++ "</li>");
    try has(warned, "<li>[" ++ escaped ++ "] is not supported</li>");
    try lacks(warned, "<script");

    const hostile = "</b><script>alert('1')</script>";
    {
        ts.app.core.lock(ts.io);
        defer ts.app.core.unlock(ts.io);
        @memcpy(ts.app.klippy_ctx.state_message[0..hostile.len], hostile);
        ts.app.klippy_ctx.state_message_len = hostile.len;
        ts.serverInfo().klippy_state = "shutdown";
    }
    const stopped = try ts.get(alloc, "/");
    defer alloc.free(stopped);
    try has(stopped, "Klipper has shut down.");
    try has(stopped, "<blockquote><b>&lt;/b&gt;&lt;script&gt;");
    try lacks(stopped, "<script");
}

test "GET / without access: the advice works and nothing else is told" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const config_path = blk: {
        try tmp.dir.writeFile(io, .{ .sub_path = "m.cfg", .data = "[authorization]\ntrusted_clients:\n 10.0.0.0/8\n[ldap]\n" });
        break :blk try tmp.dir.realPathFileAlloc(io, "m.cfg", alloc);
    };
    defer alloc.free(config_path);
    {
        const ts = try TestServer.initWithConfig(alloc, config_path);
        defer ts.stop();
        const page = try ts.get(alloc, "/");
        defer alloc.free(page);
        try has(page, "phobos does not know this device.");
        try has(page, "May not use the API.");
        for ([_][]const u8{ "ldap", "Klipper", "klippy", "WebSocket", build_options.phobos_version, methods.api_version_string }) |secret| try lacks(page, secret);
        // What the page tells the visitor to add lets it in.
        const advice = std.mem.cut(u8, std.mem.cut(u8, page, "<pre>").?[1], "</pre>").?[0];
        try tmp.dir.writeFile(io, .{ .sub_path = "m.cfg", .data = advice });
    }
    const ts = try TestServer.initWithConfig(alloc, config_path);
    defer ts.stop();
    const page = try ts.get(alloc, "/");
    defer alloc.free(page);
    try has(page, "127.0.0.1<small>May use the API.");

    // The address that a trusted proxy names is what counts.
    const forwarded = try ts.getWithHeaders(alloc, "/", &.{.{ .name = "X-Real-Ip", .value = "192.0.2.7" }});
    defer alloc.free(forwarded);
    try has(forwarded, "    192.0.2.7</pre>");
    try has(forwarded, "came through a proxy");
    const nonsense = try ts.getWithHeaders(alloc, "/", &.{.{ .name = "X-Real-Ip", .value = "<b>1</b>" }});
    defer alloc.free(nonsense);
    try has(nonsense, "Unknown address<small>May not use the API.");
    try lacks(nonsense, "trusted_clients");
}

test "fuzz gather and response: any address and host give a page" {
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    try testing.fuzz(ts.srv, struct {
        fn run(srv: *http.Server, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var buf: [48]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const cut = smith.valueRangeAtMostWithHash(u8, 0, buf.len, 1);
            const authorized = smith.valueRangeAtMostWithHash(u8, 0, 1, 2) == 1;
            const reply = try response(srv, .{ .remote_ip = buf[0..cut], .host = buf[cut..] }, authorized, arena.allocator());
            try testing.expectEqual(std.http.Status.ok, reply.status);
            try testing.expectEqual(authorized, std.mem.find(u8, reply.body, "May use the API.") != null);
            try testing.expect(std.mem.endsWith(u8, reply.body, "</html>\n"));
        }
    }.run, .{});
}

test "answer, text and items: absent routes and other types are empty" {
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), (try answer(ts.srv, "/none", .null, a)).count());
    const access = try answer(ts.srv, "/access/info", .null, a);
    try testing.expectEqualStrings("moonraker", text(access, "default_source"));
    try testing.expectEqual(@as(usize, 1), items(access, "available_sources").len);
    for ([_][]const u8{ "none", "login_required" }) |key| {
        try testing.expectEqualStrings("", text(access, key));
        try testing.expectEqual(@as(usize, 0), items(access, key).len);
    }
}
