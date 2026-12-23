//! Owned, heap-stable standard TLS client state. The caller owns the stream.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const tls = std.crypto.tls;
const Certificate = std.crypto.Certificate;
const socket_deadline = @import("socket_deadline.zig");

/// Options for `connect`. When `insecure` is set, the server
/// certificate is accepted as a self-signed cert with no host verification
/// (for self-signed brokers / tests). Otherwise the cert is verified for `host`
/// against `ca_path` (a PEM bundle) when given, or the system CA bundle.
pub const Options = struct {
    host: []const u8,
    insecure: bool = false,
    ca_path: ?[]const u8 = null,
};

/// Heap-stable TLS transport state. The std `tls.Client` recovers itself from
/// `&client.reader`/`&client.writer` via @fieldParentPtr, and holds pointers to
/// `net_reader`/`net_writer`, so this whole struct must never move after init.
pub const State = struct {
    nrbuf: []u8, // ciphertext transport read buffer (>= tls min_buffer_len)
    nwbuf: []u8, // ciphertext transport write buffer
    rbuf: []u8, // decrypted read buffer
    wbuf: []u8, // decrypted write buffer
    net_reader: net.Stream.Reader,
    net_writer: net.Stream.Writer,
    client: tls.Client = undefined,
};

/// Run the TLS handshake on `stream`, failing once `timeout` expires.
/// Later I/O on `stream` has no deadline until `rebindIo` sets one.
pub fn connect(gpa: std.mem.Allocator, io: Io, stream: net.Stream, to: Options, timeout: Io.Timeout) !*State {
    const t = try gpa.create(State);
    errdefer gpa.destroy(t);
    const min = tls.Client.min_buffer_len;
    const nrbuf = try gpa.alloc(u8, min + 256);
    errdefer gpa.free(nrbuf);
    const nwbuf = try gpa.alloc(u8, min + 256);
    errdefer gpa.free(nwbuf);
    const rbuf = try gpa.alloc(u8, 16384);
    errdefer gpa.free(rbuf);
    const wbuf = try gpa.alloc(u8, 16384);
    errdefer gpa.free(wbuf);
    t.* = .{
        .nrbuf = nrbuf,
        .nwbuf = nwbuf,
        .rbuf = rbuf,
        .wbuf = wbuf,
        .net_reader = undefined,
        .net_writer = undefined,
    };
    var deadline: socket_deadline.SocketDeadline = .{ .base_io = io, .timeout = timeout };
    t.net_reader = stream.reader(deadline.io(), t.nrbuf);
    t.net_writer = stream.writer(deadline.io(), t.nwbuf);

    var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
    try io.randomSecure(&entropy);
    const now = Io.Timestamp.now(io, .real);

    var options: tls.Client.Options = .{
        .host = if (to.insecure) .no_verification else .{ .explicit = to.host },
        .ca = .self_signed, // overridden below when verifying
        .write_buffer = t.wbuf,
        .read_buffer = t.rbuf,
        .entropy = &entropy,
        .realtime_now = now,
    };
    // `tls.Client.init` reads the CA bundle only during the handshake, so the
    // parsed system bundle is freed on return rather than held per connection.
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(gpa);
    var lock: Io.RwLock = .init;
    if (!to.insecure) {
        if (to.ca_path) |p| {
            // std Bundle.addCertsFromFile panics (index out of bounds in
            // Certificate.parse) on an empty PEM block; reject empty or
            // whitespace-only blocks here so a bad ca_path fails closed.
            const pem = try Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1 << 20));
            defer gpa.free(pem);
            try rejectEmptyCertBlocks(pem);
            try bundle.addCertsFromFilePath(gpa, io, now, .cwd(), p);
        } else try bundle.rescan(gpa, io, now);
        options.ca = .{ .bundle = .{ .gpa = gpa, .io = io, .lock = &lock, .bundle = &bundle } };
    }
    t.client = try tls.Client.init(&t.net_reader.interface, &t.net_writer.interface, options);
    // `deadline` dies on return; the client's interface pointers stay valid.
    t.net_reader.io = io;
    t.net_writer.io = io;
    return t;
}

pub fn deinit(gpa: std.mem.Allocator, t: *State) void {
    gpa.free(t.nrbuf);
    gpa.free(t.nwbuf);
    gpa.free(t.rbuf);
    gpa.free(t.wbuf);
    gpa.destroy(t);
}

/// Point the underlying net reader/writer at `io`, e.g. a deadline adapter
/// for a bounded exchange. The TLS client's interface pointers stay valid.
pub fn rebindIo(state: *State, io: Io) void {
    state.net_reader.io = io;
    state.net_writer.io = io;
}

fn rejectEmptyCertBlocks(pem: []const u8) !void {
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    var pos: usize = 0;
    while (std.mem.findPos(u8, pem, pos, begin)) |b| {
        const body_start = b + begin.len;
        const e = std.mem.findPos(u8, pem, body_start, end) orelse return error.MissingEndCertificateMarker;
        if (std.mem.trim(u8, pem[body_start..e], " \t\r\n").len == 0) return error.InvalidCertificate;
        pos = e + end.len;
    }
}

pub fn flush(state: *State) !void {
    try state.client.writer.flush();
    try state.net_writer.interface.flush();
}

// TLS endpoint parsing. The handshake runs std.crypto.tls over bytes an
// untrusted peer sends; these harnesses keep that path reachable without a
// usable certificate.

test "fuzz connect fails closed on arbitrary peer handshake bytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            const io = std.testing.io;
            var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
            defer listener.deinit(io);
            const client_stream = try listener.socket.address.connect(io, .{ .mode = .stream });
            defer client_stream.close(io);
            const server_stream = try listener.accept(io);
            defer server_stream.close(io);
            var payload: [512]u8 = undefined;
            const payload_len = smith.valueRangeAtMostWithHash(u16, 0, payload.len - 12, 0);
            smith.bytesWithHash(payload[0..payload_len], 1);
            if (payload_len >= 8) {
                payload[0] = 0x16;
                payload[1] = 0x03;
                payload[2] = 0x03;
                const rec_len: u16 = @intCast(payload_len - 5);
                std.mem.writeInt(u16, payload[3..][0..2], rec_len, .big);
                payload[5] = 0x02;
                payload[6] = 0x00;
                payload[7] = 0x00;
                const hs_len: u24 = @intCast(payload_len - 8);
                std.mem.writeInt(u24, payload[6..][0..3], hs_len, .big);
            }
            var peer_buf: [256]u8 = undefined;
            var peer = server_stream.writer(io, &peer_buf);
            peer.interface.writeAll(payload[0..payload_len]) catch return;
            peer.interface.flush() catch return;
            server_stream.shutdown(io, .send) catch {};
            if (connect(alloc, io, client_stream, .{ .host = "localhost", .ca_path = null }, .none)) |state| {
                deinit(alloc, state);
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }.run, .{});
}

test "fuzz rejectEmptyCertBlocks then addCertsFromFile reject arbitrary PEM" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            const io = std.testing.io;
            var body: [384]u8 = undefined;
            const body_len = smith.valueRangeAtMostWithHash(u16, 0, body.len, 0);
            smith.bytesWithHash(body[0..body_len], 0);
            var pem: [448]u8 = undefined;
            const begin = "-----BEGIN CERTIFICATE-----\n";
            const end = "-----END CERTIFICATE-----\n";
            @memcpy(pem[0..begin.len], begin);
            @memcpy(pem[begin.len .. begin.len + body_len], body[0..body_len]);
            @memcpy(pem[begin.len + body_len .. begin.len + body_len + end.len], end);
            const pem_bytes = pem[0 .. begin.len + body_len + end.len];
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = pem_bytes });
            var file = try tmp.dir.openFile(io, "ca.pem", .{});
            defer file.close(io);
            var fbuf: [2048]u8 = undefined;
            var reader = file.reader(io, &fbuf);
            var bundle: Certificate.Bundle = .empty;
            defer bundle.deinit(alloc);
            const now = Io.Timestamp.now(io, .real);
            rejectEmptyCertBlocks(pem_bytes) catch return;
            bundle.addCertsFromFile(alloc, &reader, now.toSeconds()) catch return;
            try std.testing.expectEqual(@as(usize, 0), bundle.map.count());
        }
    }.run, .{});
}
