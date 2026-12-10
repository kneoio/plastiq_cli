const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = @import("http.zig");
const mix_transition = @import("mix_transition.zig");
const Mix = mix_transition.Mix;
const MixLog = @import("mix_log.zig").MixLog;
const Excerpt = @import("excerpt.zig").Excerpt;

/// Goes to the servers as X-Request-Id, so a line of the app's log can be found in theirs.
pub fn newRef(io: Io, buf: *[8]u8) []const u8 {
    var r: [4]u8 = undefined;
    io.random(&r);
    return std.fmt.bufPrint(buf, "{x:0>8}", .{std.mem.readInt(u32, &r, .little)}) catch unreachable;
}

const trace_headers = [_][]const u8{ "date", "server", "cf-ray", "via", "x-request-id", "retry-after", "content-type" };

const Form = struct {
    gpa: Allocator,
    boundary: []const u8,
    body: std.ArrayList(u8) = .empty,

    fn deinit(self: *Form) void {
        self.body.deinit(self.gpa);
    }

    fn field(self: *Form, name: []const u8, value: []const u8) !void {
        try self.body.print(self.gpa, "--{s}\r\ncontent-disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ self.boundary, name, value });
    }

    fn file(self: *Form, io: Io, name: []const u8, path: []const u8) !void {
        const data = try Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .limited(1 << 30));
        defer self.gpa.free(data);
        try self.body.print(self.gpa, "--{s}\r\ncontent-disposition: form-data; name=\"{s}\"; filename=\"{s}\"\r\ncontent-type: application/octet-stream\r\n\r\n", .{ self.boundary, name, std.fs.path.basename(path) });
        try self.body.appendSlice(self.gpa, data);
        try self.body.appendSlice(self.gpa, "\r\n");
    }

    fn finish(self: *Form) !void {
        try self.body.print(self.gpa, "--{s}--\r\n", .{self.boundary});
    }
};

pub const MixClient = struct {
    gpa: Allocator,
    io: Io,
    http: *http.Client,
    base: []const u8,
    log: ?*MixLog = null,
    status: u16 = 0,
    error_body: [600]u8 = undefined,
    error_body_len: usize = 0,

    pub fn lastErrorBody(self: *const MixClient) []const u8 {
        return self.error_body[0..self.error_body_len];
    }

    pub fn mixSongs(self: *MixClient, token: []const u8, slug_a: []const u8, slug_c: []const u8, clip_path: []const u8, analyze: []const u8) !*Mix {
        var bb: [24]u8 = undefined;
        var form = try self.newForm(&bb);
        defer form.deinit();
        try form.field("song_a", slug_a);
        try form.field("song_c", slug_c);
        try form.field("transition_only", "true");
        try form.field("format", "wav");
        try form.field("analyze_songs", analyze);
        try form.finish();
        var what: [512]u8 = undefined;
        const w = std.fmt.bufPrint(&what, "songs {s} -> {s}, analyze \"{s}\"", .{ slug_a, slug_c, analyze }) catch "songs";
        return self.request(token, &form, clip_path, w);
    }

    pub fn mix(self: *MixClient, token: []const u8, a: Excerpt, c: Excerpt, clip_path: []const u8, analyze: []const u8) !*Mix {
        if (token.len == 0) return error.NotSignedIn;
        var bb: [24]u8 = undefined;
        var form = try self.newForm(&bb);
        defer form.deinit();
        try form.file(self.io, "file_a", a.path);
        try form.file(self.io, "file_c", c.path);
        try form.field("transition_only", "true");
        try form.field("format", "wav");
        var ao: [32]u8 = undefined;
        var co: [32]u8 = undefined;
        const a_off = try std.fmt.bufPrint(&ao, "{d}.000", .{a.offset_s});
        const c_off = try std.fmt.bufPrint(&co, "{d}.000", .{c.offset_s});
        try form.field("a_offset_sec", a_off);
        try form.field("c_offset_sec", c_off);
        try form.field("analyze_songs", analyze);
        try form.finish();
        var what: [256]u8 = undefined;
        const w = std.fmt.bufPrint(&what, "A from {s}s, C from {s}s, analyze \"{s}\"", .{ a_off, c_off, analyze }) catch "excerpts";
        return self.request(token, &form, clip_path, w);
    }

    fn newForm(self: *MixClient, bb: *[24]u8) !Form {
        var r: [8]u8 = undefined;
        self.io.random(&r);
        const b = try std.fmt.bufPrint(bb, "plastiq{x:0>16}", .{std.mem.readInt(u64, &r, .little)});
        return .{ .gpa = self.gpa, .boundary = b };
    }

    fn request(self: *MixClient, token: []const u8, form: *Form, clip_path: []const u8, what: []const u8) !*Mix {
        if (token.len == 0) return error.NotSignedIn;
        var rb: [8]u8 = undefined;
        const ref = newRef(self.io, &rb);
        const url = try std.fmt.allocPrint(self.gpa, "{s}/public/mix/transition", .{self.base});
        defer self.gpa.free(url);
        if (self.log) |l| l.add("[{s}] POST {s}, {s}", .{ ref, url, what });
        const t0 = Io.Clock.awake.now(self.io);
        const auth = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{token});
        defer self.gpa.free(auth);
        const ctype = try std.fmt.allocPrint(self.gpa, "multipart/form-data; boundary={s}", .{form.boundary});
        defer self.gpa.free(ctype);
        var resp = self.http.send(.{
            .method = .POST,
            .url = url,
            .headers = &.{
                .{ .name = "Authorization", .value = auth },
                .{ .name = "X-Request-Id", .value = ref },
            },
            .body = .{ .content_type = ctype, .bytes = form.body.items },
            .recv_timeout_s = 300,
            .max_body = 512 << 20,
        }) catch |e| {
            if (self.log) |l| l.add("[{s}] {d} ms: no answer ({s})", .{ ref, t0.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds(), @errorName(e) });
            return e;
        };
        defer resp.deinit();
        const ms = t0.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds();
        self.status = resp.status;
        if (self.log) |l| self.logAnswer(l, ref, ms, &resp);
        if (!resp.ok()) {
            self.error_body_len = @min(resp.body.len, self.error_body.len);
            @memcpy(self.error_body[0..self.error_body_len], resp.body[0..self.error_body_len]);
            return error.HttpStatus;
        }
        const header = resp.header("x-mix-transition");
        if (header == null or resp.body.len == 0) return error.NoClip;
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = clip_path, .data = resp.body });
        return mix_transition.fromSpectra(self.gpa, header.?, clip_path, resp.header("x-mix-analysis"));
    }

    fn logAnswer(self: *MixClient, l: *MixLog, ref: []const u8, ms: i64, resp: *const http.Response) void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);
        var hsize: usize = 0;
        for (resp.headers) |h| hsize += h.name.len + h.value.len + 4;
        line.print(self.gpa, "HTTP {d}, body {d} B, headers {d} B, plan header {d} B", .{
            resp.status,
            resp.body.len,
            hsize,
            if (resp.header("x-mix-plan")) |p| p.len else 0,
        }) catch return;
        if (resp.header("x-mix-transition")) |t| line.print(self.gpa, ", transition {s}", .{t}) catch return;
        for (trace_headers) |name| {
            if (resp.header(name)) |v| line.print(self.gpa, ", {s}: {s}", .{ name, v }) catch return;
        }
        l.add("[{s}] {d} ms: {s}", .{ ref, ms, line.items });
    }
};

const ts = @import("test_server.zig");

const Answer = struct {
    status: u16 = 200,
    headers: []const std.http.Header = &.{},
    body: []const u8 = "\x01\x02",
};

fn handler(ctx: ?*anyopaque, _: *const ts.Req) ts.Reply {
    const a: *Answer = @ptrCast(@alignCast(ctx.?));
    return .{ .status = a.status, .headers = a.headers, .body = a.body };
}

const good_header = "{\"a_start_sec\":181,\"duration_sec\":20,\"c_resume_sec\":12,\"strategy_name\":\"Stem Blend\"}";

fn setup(gpa: Allocator, io: Io, srv: *ts.Server, log: *MixLog) !struct { *http.Client, MixClient } {
    const h = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    return .{ h, .{ .gpa = gpa, .io = io, .http = h, .base = try srv.url(gpa, "/datanest"), .log = log } };
}

test "two songs go by their slugs, without files or offsets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ans = Answer{ .headers = &.{.{ .name = "x-mix-transition", .value = good_header }} };
    const srv = try ts.Server.start(gpa, io, handler, &ans);
    defer srv.stop();
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const h, var client = try setup(gpa, io, srv, &log);
    defer {
        gpa.free(client.base);
        h.deinit();
    }
    const clip = "/tmp/pq-mixclient-clip";
    defer Io.Dir.cwd().deleteFile(io, clip) catch {};
    const t = try client.mixSongs("SECRET", "song-a", "song-c", clip, "ac");
    defer t.deinit();
    const req = srv.requestAt(0);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "name=\"song_a\"\r\n\r\nsong-a") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "name=\"song_c\"\r\n\r\nsong-c") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "name=\"transition_only\"\r\n\r\ntrue") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "name=\"format\"\r\n\r\nwav") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "name=\"analyze_songs\"\r\n\r\nac") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "file_a") == null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "a_offset_sec") == null);
    try std.testing.expectEqualStrings("Bearer SECRET", req.header("authorization").?);
    try std.testing.expectEqual(@as(usize, 8), req.header("x-request-id").?.len);
    try std.testing.expect(std.mem.startsWith(u8, req.header("content-type").?, "multipart/form-data; boundary="));
    try std.testing.expectEqual(@as(i64, 181_000_000), t.t.a_start_us);
    try std.testing.expectEqualStrings("Stem Blend", t.t.strategy.?);
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (log.lines.items) |l| try joined.print(gpa, "{s}\n", .{l});
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "songs song-a -> song-c") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "SECRET") == null);
    const clip_data = try Io.Dir.cwd().readFileAlloc(io, clip, gpa, .limited(10));
    defer gpa.free(clip_data);
    try std.testing.expectEqualStrings("\x01\x02", clip_data);
}

test "excerpts go as files with offsets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ans = Answer{ .headers = &.{.{ .name = "x-mix-transition", .value = good_header }} };
    const srv = try ts.Server.start(gpa, io, handler, &ans);
    defer srv.stop();
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const h, var client = try setup(gpa, io, srv, &log);
    defer {
        gpa.free(client.base);
        h.deinit();
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = "/tmp/pq-mixclient-x.ogg", .data = "\x01\x02\x03" });
    defer Io.Dir.cwd().deleteFile(io, "/tmp/pq-mixclient-x.ogg") catch {};
    const clip = "/tmp/pq-mixclient-clip2";
    defer Io.Dir.cwd().deleteFile(io, clip) catch {};
    var ex = Excerpt{ .path = try gpa.dupe(u8, "/tmp/pq-mixclient-x.ogg"), .offset_s = 7, .temporary = false };
    defer ex.dispose(gpa, io);
    const t = try client.mix("SECRET", ex, ex, clip, "");
    defer t.deinit();
    const body = srv.requestAt(0).body;
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"file_a\"; filename=\"pq-mixclient-x.ogg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"file_c\"; filename=") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"a_offset_sec\"\r\n\r\n7.000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"c_offset_sec\"\r\n\r\n7.000") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\x01\x02\x03") != null);
}

test "a failed request leaves its ref and what the server said" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ans = Answer{ .status = 502, .headers = &.{ .{ .name = "cf-ray", .value = "ray1" }, .{ .name = "server", .value = "cloudflare" } }, .body = "error code: 502" };
    const srv = try ts.Server.start(gpa, io, handler, &ans);
    defer srv.stop();
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const h, var client = try setup(gpa, io, srv, &log);
    defer {
        gpa.free(client.base);
        h.deinit();
    }
    try std.testing.expectError(error.HttpStatus, client.mixSongs("SECRET", "a", "c", "/tmp/pq-never-clip", ""));
    try std.testing.expectEqual(@as(u16, 502), client.status);
    try std.testing.expectEqualStrings("error code: 502", client.lastErrorBody());
    const ref = srv.requestAt(0).header("x-request-id").?;
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(gpa);
    for (log.lines.items) |l| try joined.print(gpa, "{s}\n", .{l});
    const needle = try std.fmt.allocPrint(gpa, "[{s}]", .{ref});
    defer gpa.free(needle);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, joined.items, needle));
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "HTTP 502, body 15 B") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "cf-ray: ray1") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "server: cloudflare") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "SECRET") == null);
}

test "no clip header or an empty body is a failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var ans = Answer{};
    const srv = try ts.Server.start(gpa, io, handler, &ans);
    defer srv.stop();
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const h, var client = try setup(gpa, io, srv, &log);
    defer {
        gpa.free(client.base);
        h.deinit();
    }
    try std.testing.expectError(error.NoClip, client.mixSongs("t", "a", "c", "/tmp/pq-never-clip", ""));
    ans.headers = &.{.{ .name = "x-mix-transition", .value = good_header }};
    ans.body = "";
    try std.testing.expectError(error.NoClip, client.mixSongs("t", "a", "c", "/tmp/pq-never-clip", ""));
}
