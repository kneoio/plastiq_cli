const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = std.Io.net;

pub const Req = struct {
    method: []u8,
    target: []u8,
    headers: []std.http.Header,
    body: []u8,

    pub fn header(self: *const Req, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

pub const Reply = struct {
    status: u16 = 200,
    headers: []const std.http.Header = &.{},
    body: []const u8 = "",
};

pub const Handler = *const fn (ctx: ?*anyopaque, req: *const Req) Reply;

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    listener: net.Server,
    port: u16,
    thread: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),
    handler: Handler,
    ctx: ?*anyopaque,
    mutex: Io.Mutex = .init,
    log: std.ArrayList(Req) = .empty,

    pub fn start(gpa: Allocator, io: Io, handler: Handler, ctx: ?*anyopaque) !*Server {
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        const addr = try net.IpAddress.parse("127.0.0.1", 0);
        const listener = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .handler = handler,
            .ctx = ctx,
        };
        self.thread = try std.Thread.spawn(.{}, loop, .{self});
        return self;
    }

    pub fn url(self: *Server, gpa: Allocator, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    pub fn stop(self: *Server) void {
        self.quit.store(true, .release);
        const addr = net.IpAddress.parse("127.0.0.1", self.port) catch unreachable;
        if (addr.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
        if (self.thread) |t| t.join();
        self.listener.deinit(self.io);
        for (self.log.items) |r| freeReq(self.gpa, r);
        self.log.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn freeReq(gpa: Allocator, r: Req) void {
        gpa.free(r.method);
        gpa.free(r.target);
        for (r.headers) |h| {
            gpa.free(h.name);
            gpa.free(h.value);
        }
        gpa.free(r.headers);
        gpa.free(r.body);
    }

    pub fn requestCount(self: *Server) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.log.items.len;
    }

    pub fn requestAt(self: *Server, i: usize) *const Req {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return &self.log.items[i];
    }

    fn loop(self: *Server) void {
        while (!self.quit.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch continue;
            if (self.quit.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.serve(stream) catch |e| std.debug.print("test server: {s}\n", .{@errorName(e)});
            stream.close(self.io);
        }
    }

    fn serve(self: *Server, stream: net.Stream) !void {
        var rbuf: [16384]u8 = undefined;
        var wbuf: [16384]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var sw = stream.writer(self.io, &wbuf);
        var http_server = std.http.Server.init(&sr.interface, &sw.interface);
        while (true) {
            var request = http_server.receiveHead() catch return;
            const gpa = self.gpa;
            var headers: std.ArrayList(std.http.Header) = .empty;
            var it = request.iterateHeaders();
            while (it.next()) |h| {
                try headers.append(gpa, .{ .name = try gpa.dupe(u8, h.name), .value = try gpa.dupe(u8, h.value) });
            }
            const method = try gpa.dupe(u8, @tagName(request.head.method));
            const target = try gpa.dupe(u8, request.head.target);
            var body: []u8 = &.{};
            if (request.head.content_length) |len| {
                var tb: [64]u8 = undefined;
                const r = request.readerExpectNone(&tb);
                body = try r.readAllocAll(gpa, @intCast(len));
            }
            const req = Req{
                .method = method,
                .target = target,
                .headers = try headers.toOwnedSlice(gpa),
                .body = body,
            };
            self.mutex.lockUncancelable(self.io);
            try self.log.append(gpa, req);
            const stored = &self.log.items[self.log.items.len - 1];
            self.mutex.unlock(self.io);
            const reply = self.handler(self.ctx, stored);
            try request.respond(reply.body, .{
                .status = @enumFromInt(reply.status),
                .extra_headers = reply.headers,
                .keep_alive = false,
            });
            return;
        }
    }
};
