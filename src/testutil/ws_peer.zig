//! Minimal scripted WebSocket peer for tests.
//!
//! Accepts one upgrade, sends `payload` as one text frame, then drains until
//! the peer closes. Best-effort: any failure ends it. Test-only: shipped
//! code must not depend on it (it lives in `testutil`, not `util`, so the
//! shipped binary never links a test peer).
const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

/// Accept one WebSocket upgrade, send `payload` as one text frame, then
/// drain until the peer closes. Best-effort: any failure ends it.
pub fn servePayload(server: *net.Server, io: Io, payload: []const u8) void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [2048]u8 = undefined;
    var wbuf: [512]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var w = stream.writer(io, &wbuf);
    var http = std.http.Server.init(&r.interface, &w.interface);
    var request = http.receiveHead() catch return;
    const key = switch (request.upgradeRequested()) {
        .websocket => |key| key orelse return,
        else => return,
    };
    var ws = request.respondWebSocket(.{ .key = key }) catch return;
    ws.writeMessage(payload, .text) catch return;
    while (true) _ = r.interface.takeByte() catch break;
}
