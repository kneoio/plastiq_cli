const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

pub const Header = std.http.Header;

pub const TraceFn = *const fn (ctx: ?*anyopaque, line: []const u8) void;

pub const Body = struct {
    content_type: []const u8,
    bytes: []const u8,
};

pub const Options = struct {
    method: std.http.Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    body: ?Body = null,
    recv_timeout_s: u32 = 20,
    max_body: usize = 64 << 20,
};

pub const Response = struct {
    gpa: Allocator,
    status: u16,
    headers: []Header,
    body: []u8,

    pub fn deinit(self: *Response) void {
        for (self.headers) |h| {
            self.gpa.free(h.name);
            self.gpa.free(h.value);
        }
        self.gpa.free(self.headers);
        self.gpa.free(self.body);
    }

    pub fn header(self: *const Response, name: []const u8) ?[]const u8 {
        for (self.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    pub fn ok(self: *const Response) bool {
        return self.status >= 200 and self.status < 300;
    }
};

pub const DownloadResult = struct {
    status: u16,
    bytes: u64,
    content_length: ?u64,
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    inner: std.http.Client,
    proxies: std.heap.ArenaAllocator,
    user_agent: []u8,
    trace_ctx: ?*anyopaque = null,
    trace: ?TraceFn = null,

    pub fn init(gpa: Allocator, io: Io, env: ?*const Environ.Map, user_agent: []const u8) !*Client {
        const self = try gpa.create(Client);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .inner = .{ .allocator = gpa, .io = io },
            .proxies = std.heap.ArenaAllocator.init(gpa),
            .user_agent = try gpa.dupe(u8, user_agent),
        };
        if (env) |e| self.inner.initDefaultProxies(self.proxies.allocator(), e) catch {};
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.inner.deinit();
        self.proxies.deinit();
        self.gpa.free(self.user_agent);
        self.gpa.destroy(self);
    }

    fn log(self: *Client, comptime fmt: []const u8, args: anytype) void {
        const t = self.trace orelse return;
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch return;
        t(self.trace_ctx, line);
    }

    fn setTimeouts(req: *std.http.Client.Request, seconds: u32) void {
        if (builtin.os.tag == .windows or seconds == 0) return;
        const conn = req.connection orelse return;
        const fd = conn.stream_reader.stream.socket.handle;
        const tv = std.posix.timeval{ .sec = @intCast(seconds), .usec = 0 };
        const bytes = std.mem.asBytes(&tv);
        std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes) catch {};
        std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes) catch {};
    }

    const Sent = struct {
        req: std.http.Client.Request,
        resp: std.http.Client.Response,
        redirect: [8192]u8 = undefined,
    };

    fn open(self: *Client, opts: Options, extra: *std.ArrayList(Header)) !std.http.Client.Request {
        const uri = try std.Uri.parse(opts.url);
        extra.clearRetainingCapacity();
        for (opts.headers) |h| try extra.append(self.gpa, h);
        var req = try self.inner.request(opts.method, uri, .{
            .headers = .{ .user_agent = .{ .override = self.user_agent } },
            .extra_headers = extra.items,
            .keep_alive = false,
            .redirect_behavior = if (opts.body != null or opts.headers.len > 0) .unhandled else @enumFromInt(3),
        });
        errdefer req.deinit();
        setTimeouts(&req, opts.recv_timeout_s);
        if (opts.body) |b| {
            req.headers.content_type = .{ .override = b.content_type };
            req.transfer_encoding = .{ .content_length = b.bytes.len };
            var w = try req.sendBodyUnflushed(&.{});
            try w.writer.writeAll(b.bytes);
            try w.end();
            try req.connection.?.flush();
        } else {
            try req.sendBodiless();
        }
        return req;
    }

    fn copyHeaders(self: *Client, head_bytes: []const u8) ![]Header {
        var list: std.ArrayList(Header) = .empty;
        errdefer {
            for (list.items) |h| {
                self.gpa.free(h.name);
                self.gpa.free(h.value);
            }
            list.deinit(self.gpa);
        }
        var it = std.http.HeaderIterator.init(head_bytes);
        while (it.next()) |h| {
            const n = try self.gpa.dupe(u8, h.name);
            errdefer self.gpa.free(n);
            const v = try self.gpa.dupe(u8, h.value);
            errdefer self.gpa.free(v);
            try list.append(self.gpa, .{ .name = n, .value = v });
        }
        return list.toOwnedSlice(self.gpa);
    }

    pub fn send(self: *Client, opts: Options) !Response {
        var extra: std.ArrayList(Header) = .empty;
        defer extra.deinit(self.gpa);
        var req = try self.open(opts, &extra);
        defer req.deinit();
        var redirect: [8192]u8 = undefined;
        var resp = try req.receiveHead(&redirect);
        const status: u16 = @intFromEnum(resp.head.status);
        self.log("{s} {s} -> {d}", .{ @tagName(opts.method), opts.url, status });
        const headers = try self.copyHeaders(resp.head.bytes);
        errdefer {
            for (headers) |h| {
                self.gpa.free(h.name);
                self.gpa.free(h.value);
            }
            self.gpa.free(headers);
        }
        var decompress: std.http.Decompress = undefined;
        const dbuf = try self.gpa.alloc(u8, std.compress.flate.max_window_len);
        defer self.gpa.free(dbuf);
        var transfer: [64]u8 = undefined;
        const reader = resp.readerDecompressing(&transfer, &decompress, dbuf);
        const body = reader.allocRemaining(self.gpa, .limited(opts.max_body)) catch |e| switch (e) {
            error.ReadFailed => return resp.bodyErr() orelse error.ReadFailed,
            else => return e,
        };
        return .{ .gpa = self.gpa, .status = status, .headers = headers, .body = body };
    }

    /// Streams a 2xx body into `dest_path`; other statuses write nothing.
    pub fn download(self: *Client, opts: Options, dest_path: []const u8) !DownloadResult {
        var extra: std.ArrayList(Header) = .empty;
        defer extra.deinit(self.gpa);
        var req = try self.open(opts, &extra);
        defer req.deinit();
        var redirect: [8192]u8 = undefined;
        var resp = try req.receiveHead(&redirect);
        const status: u16 = @intFromEnum(resp.head.status);
        self.log("{s} {s} -> {d}", .{ @tagName(opts.method), opts.url, status });
        const clen = resp.head.content_length;
        if (status < 200 or status >= 300) return .{ .status = status, .bytes = 0, .content_length = clen };
        var decompress: std.http.Decompress = undefined;
        const dbuf = try self.gpa.alloc(u8, std.compress.flate.max_window_len);
        defer self.gpa.free(dbuf);
        var transfer: [64]u8 = undefined;
        const reader = resp.readerDecompressing(&transfer, &decompress, dbuf);
        const file = try Io.Dir.cwd().createFile(self.io, dest_path, .{ .truncate = true });
        defer file.close(self.io);
        var wbuf: [64 * 1024]u8 = undefined;
        var fw = file.writer(self.io, &wbuf);
        const n = reader.streamRemaining(&fw.interface) catch |e| switch (e) {
            error.ReadFailed => return resp.bodyErr() orelse error.ReadFailed,
            else => return e,
        };
        try fw.interface.flush();
        return .{ .status = status, .bytes = n, .content_length = clen };
    }
};

const ts = @import("test_server.zig");

fn echo(_: ?*anyopaque, req: *const ts.Req) ts.Reply {
    if (std.mem.eql(u8, req.target, "/missing")) return .{ .status = 404, .body = "nope" };
    if (std.mem.eql(u8, req.target, "/big")) return .{ .body = "0123456789" };
    return .{ .headers = &.{.{ .name = "X-Test", .value = "yes" }}, .body = "hello" };
}

test "GET and POST against a local server" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try ts.Server.start(gpa, io, echo, null);
    defer srv.stop();
    const client = try Client.init(gpa, io, null, "Plastiq/1.0.0");
    defer client.deinit();

    const u = try srv.url(gpa, "/x?a=1");
    defer gpa.free(u);
    var r = try client.send(.{ .url = u, .headers = &.{.{ .name = "Authorization", .value = "Bearer t" }} });
    defer r.deinit();
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("hello", r.body);
    try std.testing.expectEqualStrings("yes", r.header("x-test").?);
    const seen = srv.requestAt(0);
    try std.testing.expectEqualStrings("Plastiq/1.0.0", seen.header("user-agent").?);
    try std.testing.expectEqualStrings("Bearer t", seen.header("authorization").?);
    try std.testing.expectEqualStrings("/x?a=1", seen.target);

    var r2 = try client.send(.{ .method = .POST, .url = u, .body = .{ .content_type = "application/json", .bytes = "{\"a\":1}" } });
    defer r2.deinit();
    const seen2 = srv.requestAt(1);
    try std.testing.expectEqualStrings("POST", seen2.method);
    try std.testing.expectEqualStrings("application/json", seen2.header("content-type").?);
    try std.testing.expectEqualStrings("{\"a\":1}", seen2.body);

    const m = try srv.url(gpa, "/missing");
    defer gpa.free(m);
    var r3 = try client.send(.{ .url = m });
    defer r3.deinit();
    try std.testing.expectEqual(@as(u16, 404), r3.status);
}

test "download streams to a file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try ts.Server.start(gpa, io, echo, null);
    defer srv.stop();
    const client = try Client.init(gpa, io, null, "Plastiq/1.0.0");
    defer client.deinit();
    const u = try srv.url(gpa, "/big");
    defer gpa.free(u);
    const dest = "/tmp/pq-http-dl.bin";
    defer Io.Dir.cwd().deleteFile(io, dest) catch {};
    const res = try client.download(.{ .url = u }, dest);
    try std.testing.expectEqual(@as(u64, 10), res.bytes);
    try std.testing.expectEqual(@as(?u64, 10), res.content_length);
    const data = try Io.Dir.cwd().readFileAlloc(io, dest, gpa, .limited(100));
    defer gpa.free(data);
    try std.testing.expectEqualStrings("0123456789", data);
}

pub fn encodeComponent(gpa: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~' or ch == '!' or ch == '*' or ch == '\'' or ch == '(' or ch == ')') {
            try out.append(gpa, ch);
        } else {
            try out.print(gpa, "%{X:0>2}", .{ch});
        }
    }
    return out.toOwnedSlice(gpa);
}

test "encodeComponent" {
    const s = try encodeComponent(std.testing.allocator, "a b/ü(1)");
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("a%20b%2F%C3%BC(1)", s);
}
