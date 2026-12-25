//! A websocket client for text messages (RFC 6455), over http or https.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The most one message may hold.
pub const max_message = 1 << 20;
const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

const Op = enum(u4) { more = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

pub const Socket = struct {
    gpa: Allocator,
    io: Io,
    client: std.http.Client,
    proxies: std.heap.ArenaAllocator,
    req: std.http.Client.Request,
    write_lock: Io.Mutex = .init,

    /// `url` is http:// or https://; the upgrade to a websocket is made on it.
    pub fn connect(gpa: Allocator, io: Io, env: ?*const std.process.Environ.Map, url: []const u8, user_agent: []const u8) !*Socket {
        const self = try gpa.create(Socket);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.io = io;
        self.write_lock = .init;
        self.client = .{ .allocator = gpa, .io = io };
        errdefer self.client.deinit();
        self.proxies = std.heap.ArenaAllocator.init(gpa);
        errdefer self.proxies.deinit();
        if (env) |e| self.client.initDefaultProxies(self.proxies.allocator(), e) catch {};

        var raw: [16]u8 = undefined;
        io.random(&raw);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &raw);
        self.req = try self.client.request(.GET, try std.Uri.parse(url), .{
            .headers = .{ .user_agent = .{ .override = user_agent }, .connection = .{ .override = "Upgrade" }, .accept_encoding = .omit },
            .extra_headers = &.{
                .{ .name = "Upgrade", .value = "websocket" },
                .{ .name = "Sec-WebSocket-Key", .value = &key },
                .{ .name = "Sec-WebSocket-Version", .value = "13" },
            },
            .redirect_behavior = .unhandled,
        });
        errdefer self.req.deinit();
        try self.req.sendBodiless();
        var redirect: [1024]u8 = undefined;
        const resp = try self.req.receiveHead(&redirect);
        if (resp.head.status != .switching_protocols) return error.NotUpgraded;
        var want: [28]u8 = undefined;
        acceptKey(&want, &key);
        var it = std.http.HeaderIterator.init(resp.head.bytes);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept") and std.mem.eql(u8, h.value, &want)) return self;
        }
        return error.NotUpgraded;
    }

    /// Makes a blocked `receive` return; safe from another thread.
    pub fn interrupt(self: *Socket) void {
        const conn = self.req.connection orelse return;
        conn.stream_reader.stream.shutdown(self.io, .both) catch {};
    }

    /// Only once nothing else uses the socket.
    pub fn destroy(self: *Socket) void {
        if (self.req.connection) |conn| conn.closing = true;
        self.req.deinit();
        self.client.deinit();
        self.proxies.deinit();
        self.gpa.destroy(self);
    }

    fn write(self: *Socket, op: Op, payload: []const u8) !void {
        self.write_lock.lockUncancelable(self.io);
        defer self.write_lock.unlock(self.io);
        const conn = self.req.connection orelse return error.Closed;
        const w = conn.writer();
        var mask: [4]u8 = undefined;
        self.io.random(&mask);
        try w.writeByte(0x80 | @as(u8, @intFromEnum(op)));
        if (payload.len < 126) {
            try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= 0xffff) {
            try w.writeByte(0x80 | 126);
            try w.writeInt(u16, @intCast(payload.len), .big);
        } else {
            try w.writeByte(0x80 | 127);
            try w.writeInt(u64, payload.len, .big);
        }
        try w.writeAll(&mask);
        for (payload, 0..) |b, i| try w.writeByte(b ^ mask[i % 4]);
        try conn.flush();
    }

    pub fn send(self: *Socket, text: []const u8) !void {
        try self.write(.text, text);
    }

    /// The next text message, owned by the caller; error.Closed at the end.
    pub fn receive(self: *Socket) ![]u8 {
        const conn = self.req.connection orelse return error.Closed;
        const r = conn.reader();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        while (true) {
            const head = try r.takeArray(2);
            const fin = head[0] & 0x80 != 0;
            const op: Op = @enumFromInt(@as(u4, @truncate(head[0])));
            const masked = head[1] & 0x80 != 0;
            var len: u64 = head[1] & 0x7f;
            if (len == 126) len = try r.takeInt(u16, .big) else if (len == 127) len = try r.takeInt(u64, .big);
            if (masked or len > max_message or out.items.len + len > max_message) return error.BadFrame;
            const n: usize = @intCast(len);
            switch (op) {
                .text, .binary, .more => {
                    const at = out.items.len;
                    try out.resize(self.gpa, at + n);
                    try r.readSliceAll(out.items[at..]);
                    if (fin) return out.toOwnedSlice(self.gpa);
                },
                .ping => {
                    var buf: [125]u8 = undefined;
                    if (n > buf.len) return error.BadFrame;
                    try r.readSliceAll(buf[0..n]);
                    try self.write(.pong, buf[0..n]);
                },
                .close => return error.Closed,
                else => try r.discardAll(n),
            }
        }
    }
};

fn acceptKey(out: *[28]u8, key: []const u8) void {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

test "accept key from the RFC" {
    var out: [28]u8 = undefined;
    acceptKey(&out, "dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &out);
}

const net = std.Io.net;

fn fakeServer(io: Io, listener: *net.Server) void {
    const stream = listener.accept(io) catch return;
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var sw = stream.writer(io, &wbuf);
    var server = std.http.Server.init(&sr.interface, &sw.interface);
    var req = server.receiveHead() catch return;
    var it = req.iterateHeaders();
    var accept: [28]u8 = undefined;
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-key")) acceptKey(&accept, h.value);
    const w = &sw.interface;
    w.print("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch return;
    w.writeAll("\x89\x01p\x01\x02he\x80\x03llo") catch return;
    w.flush() catch return;
    // The pong, then the client's masked text, echoed back unmasked.
    const r = &sr.interface;
    var frames: usize = 0;
    while (frames < 2) : (frames += 1) {
        const head = (r.takeArray(2) catch return).*;
        const n: usize = head[1] & 0x7f;
        const mask = (r.takeArray(4) catch return).*;
        var data: [125]u8 = undefined;
        r.readSliceAll(data[0..n]) catch return;
        for (data[0..n], 0..) |*b, i| b.* ^= mask[i % 4];
        if (head[0] == 0x81) {
            w.writeByte(0x81) catch return;
            w.writeByte(@intCast(n)) catch return;
            w.writeAll(data[0..n]) catch return;
        }
    }
    w.writeAll("\x88\x00") catch return;
    w.flush() catch return;
}

test "upgrade, fragments, ping, send, close" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const th = try std.Thread.spawn(.{}, fakeServer, .{ io, &listener });
    defer th.join();
    var url: [64]u8 = undefined;
    const s = try Socket.connect(gpa, io, null, try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/ws", .{listener.socket.address.getPort()}), "Plastiq/1.0.0");
    defer s.destroy();
    const first = try s.receive();
    defer gpa.free(first);
    try std.testing.expectEqualStrings("hello", first);
    try s.send("hi there");
    const echo = try s.receive();
    defer gpa.free(echo);
    try std.testing.expectEqualStrings("hi there", echo);
    try std.testing.expectError(error.Closed, s.receive());
}
