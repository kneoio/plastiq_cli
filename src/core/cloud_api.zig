const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const http = @import("http.zig");
const models = @import("models.zig");

pub const page_size = 100;

pub const Listing = struct {
    arena: std.heap.ArenaAllocator,
    songs: []models.CloudSong,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
    }
};

pub const Details = struct {
    arena: std.heap.ArenaAllocator,
    file_slug: []const u8,
    kind: []const u8,
    add_info: json.Value,

    pub fn deinit(self: *Details) void {
        self.arena.deinit();
    }
};

pub const Api = struct {
    gpa: Allocator,
    http: *http.Client,
    base: []const u8,
    status: u16 = 0,

    fn authHeader(self: *Api, token: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "Bearer {s}", .{token});
    }

    fn get(self: *Api, url: []const u8, token: []const u8) !http.Response {
        const auth = try self.authHeader(token);
        defer self.gpa.free(auth);
        var r = try self.http.send(.{ .url = url, .headers = &.{.{ .name = "Authorization", .value = auth }}, .recv_timeout_s = 30 });
        self.status = r.status;
        if (!r.ok()) {
            r.deinit();
            return error.HttpStatus;
        }
        return r;
    }

    pub fn list(self: *Api, token: []const u8) !Listing {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var songs: std.ArrayList(models.CloudSong) = .empty;
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        defer seen.deinit(self.gpa);
        var page: i64 = 1;
        var pages: i64 = 1;
        while (page <= pages) : (page += 1) {
            const url = try std.fmt.allocPrint(self.gpa, "{s}/public/soundfragments/available-soundfragments?page={d}&size={d}", .{ self.base, page, page_size });
            defer self.gpa.free(url);
            var r = try self.get(url, token);
            defer r.deinit();
            const root = json.parseFromSliceLeaky(json.Value, a, r.body, .{}) catch return error.BadResponse;
            const view = try payload(root, "viewData");
            if (view.get("maxPage")) |mp| switch (mp) {
                .integer => |i| pages = i,
                .float => |f| pages = @intFromFloat(f),
                else => pages = 1,
            } else pages = 1;
            const entries = switch (view.get("entries") orelse continue) {
                .array => |arr| arr,
                else => continue,
            };
            for (entries.items) |e| {
                const o = switch (e) {
                    .object => |o| o,
                    else => continue,
                };
                if (o.get("source")) |src| switch (src) {
                    .string => |s| if (std.mem.eql(u8, s, "STREAM")) continue,
                    else => {},
                };
                const slug = switch (o.get("slugName") orelse continue) {
                    .string => |s| s,
                    else => continue,
                };
                if (slug.len == 0) continue;
                var info: ?models.SongInfo = null;
                if (o.get("addInfo")) |ai| {
                    if (ai == .object) info = models.songInfoFromAnalysis(a, ai);
                }
                const song = models.CloudSong{
                    .slug = slug,
                    .title = try textOf(a, o.get("title")),
                    .artist = try textOf(a, o.get("artist")),
                    .genres = try models.cloudTagsOf(a, o.get("genres")),
                    .labels = try models.cloudTagsOf(a, o.get("labels")),
                    .info = info,
                };
                if (seen.get(slug)) |at| {
                    songs.items[at] = song;
                } else {
                    try seen.put(self.gpa, slug, songs.items.len);
                    try songs.append(a, song);
                }
            }
        }
        return .{ .arena = arena, .songs = try songs.toOwnedSlice(a) };
    }

    pub fn details(self: *Api, token: []const u8, slug: []const u8) !Details {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const enc = try http.encodeComponent(self.gpa, slug);
        defer self.gpa.free(enc);
        const url = try std.fmt.allocPrint(self.gpa, "{s}/public/soundfragments/{s}", .{ self.base, enc });
        defer self.gpa.free(url);
        var r = try self.get(url, token);
        defer r.deinit();
        const root = json.parseFromSliceLeaky(json.Value, a, r.body, .{}) catch return error.BadResponse;
        const doc = try payload(root, "docData");
        const files = switch (doc.get("uploadedFiles") orelse return error.NoFile) {
            .array => |arr| arr,
            else => return error.NoFile,
        };
        var chosen: ?json.ObjectMap = null;
        for (files.items) |f| {
            const o = switch (f) {
                .object => |o| o,
                else => continue,
            };
            if (o.get("id") == null or o.get("id").? != .string) continue;
            if (chosen == null) chosen = o;
            if (o.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "opus")) {
                chosen = o;
                break;
            };
        }
        const file = chosen orelse return error.NoFile;
        const kind: []const u8 = if (file.get("type")) |t| (if (t == .string) t.string else "original") else "original";
        return .{
            .arena = arena,
            .file_slug = file.get("id").?.string,
            .kind = kind,
            .add_info = if (doc.get("addInfo")) |ai| ai else .null,
        };
    }

    /// Streams the song file into `dest`; fails when it is empty or shorter than announced.
    pub fn download(self: *Api, token: []const u8, slug: []const u8, file_slug: []const u8, dest: []const u8) !u64 {
        const es = try http.encodeComponent(self.gpa, slug);
        defer self.gpa.free(es);
        const ef = try http.encodeComponent(self.gpa, file_slug);
        defer self.gpa.free(ef);
        const url = try std.fmt.allocPrint(self.gpa, "{s}/public/soundfragments/files/{s}/{s}", .{ self.base, es, ef });
        defer self.gpa.free(url);
        const auth = try self.authHeader(token);
        defer self.gpa.free(auth);
        const res = try self.http.download(.{ .url = url, .headers = &.{.{ .name = "Authorization", .value = auth }}, .recv_timeout_s = 30 }, dest);
        self.status = res.status;
        if (res.status < 200 or res.status >= 300) return error.HttpStatus;
        if (res.bytes == 0) return error.IncompleteFile;
        if (res.content_length) |cl| if (cl > res.bytes) return error.IncompleteFile;
        return res.bytes;
    }
};

fn textOf(a: Allocator, v: ?json.Value) ![]const u8 {
    const x = v orelse return "";
    return switch (x) {
        .string => |s| try a.dupe(u8, std.mem.trim(u8, s, " \t\r\n")),
        .null => "",
        else => "",
    };
}

fn payload(root: json.Value, name: []const u8) !json.ObjectMap {
    const top = switch (root) {
        .object => |o| o,
        else => return error.BadResponse,
    };
    if (top.get("payload")) |p| if (p == .object) {
        if (p.object.get(name)) |v| if (v == .object) return v.object;
    };
    if (top.get(name)) |v| if (v == .object) return v.object;
    return error.BadResponse;
}

const ts = @import("test_server.zig");

const analysis =
    \\{"bpm":99.9,"key":"F","scale":"minor","top_genres":[{"genre":"Electronic---Synth-pop","score":0.4}],"moods":{"happy":0.4,"relaxed":0.7,"party":0.6}}
;

fn handler(_: ?*anyopaque, req: *const ts.Req) ts.Reply {
    const auth = req.header("authorization") orelse "";
    if (!std.mem.eql(u8, auth, "Bearer t")) return .{ .status = 401 };
    const t = req.target;
    if (std.mem.indexOf(u8, t, "/files/") != null) {
        if (std.mem.indexOf(u8, t, "/files/bad/") != null) return .{ .status = 500 };
        return .{ .body = "AUDIO-BYTES" };
    }
    if (std.mem.indexOf(u8, t, "available-soundfragments?page=1") != null) {
        return .{ .body = "{\"payload\":{\"viewData\":{\"maxPage\":2,\"entries\":[{\"slugName\":\"s1\",\"title\":\" Song 1 \",\"artist\":\"A\",\"addInfo\":" ++ analysis ++ ",\"genres\":[{\"identifier\":\"chill\",\"color\":\"#334455\"}],\"labels\":[{\"identifier\":\"late\"}]},{\"slugName\":\"x\",\"title\":\"Live\",\"source\":\"STREAM\"},{\"slugName\":\"\",\"title\":\"empty\"}]}}}" };
    }
    if (std.mem.indexOf(u8, t, "available-soundfragments?page=2") != null) {
        return .{ .body = "{\"viewData\":{\"maxPage\":2,\"entries\":[{\"slugName\":\"s2\",\"title\":\"Song 2\",\"artist\":\"A\",\"addInfo\":{}},{\"slugName\":\"s1\",\"title\":\"Song 1 again\"}]}}" };
    }
    if (std.mem.indexOf(u8, t, "/nofile") != null) return .{ .body = "{\"payload\":{\"docData\":{\"uploadedFiles\":[]}}}" };
    return .{ .body = "{\"payload\":{\"docData\":{\"addInfo\":" ++ analysis ++ ",\"uploadedFiles\":[{\"id\":\"one-mp3\",\"type\":\"original\"},{\"id\":\"one-mp3-opus\",\"type\":\"opus\"}]}}}" };
}

fn testApi(gpa: Allocator, io: std.Io, srv: *ts.Server, h: **http.Client) !Api {
    h.* = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    return .{ .gpa = gpa, .http = h.*, .base = try srv.url(gpa, "/datanest") };
}

test "lists all pages without streams, de-duplicated by slug" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try ts.Server.start(gpa, io, handler, null);
    defer srv.stop();
    var h: *http.Client = undefined;
    var api = try testApi(gpa, io, srv, &h);
    defer h.deinit();
    defer gpa.free(api.base);
    var l = try api.list("t");
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 2), l.songs.len);
    try std.testing.expectEqualStrings("s1", l.songs[0].slug);
    try std.testing.expectEqualStrings("Song 1 again", l.songs[0].title);
    try std.testing.expectEqualStrings("s2", l.songs[1].slug);
    try std.testing.expect(l.songs[1].info == null);
    try std.testing.expectEqual(@as(usize, 2), srv.requestCount());
    try std.testing.expectError(error.HttpStatus, api.list("wrong"));
    try std.testing.expectEqual(@as(u16, 401), api.status);
}

test "details prefer the opus file, download is checked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try ts.Server.start(gpa, io, handler, null);
    defer srv.stop();
    var h: *http.Client = undefined;
    var api = try testApi(gpa, io, srv, &h);
    defer h.deinit();
    defer gpa.free(api.base);
    var d = try api.details("t", "one");
    defer d.deinit();
    try std.testing.expectEqualStrings("one-mp3-opus", d.file_slug);
    try std.testing.expectEqualStrings("opus", d.kind);
    try std.testing.expectError(error.NoFile, api.details("t", "nofile"));
    const dest = "/tmp/pq-cloud-dl.bin";
    defer std.Io.Dir.cwd().deleteFile(io, dest) catch {};
    try std.testing.expectEqual(@as(u64, 11), try api.download("t", "one", "one-mp3-opus", dest));
    try std.testing.expectError(error.HttpStatus, api.download("t", "bad", "f", dest));
}

test "a half-sent file is not taken for a song" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const net = std.Io.net;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    const T = struct {
        fn run(l: *net.Server, i: std.Io) void {
            const s = l.accept(i) catch return;
            defer s.close(i);
            var rb: [2048]u8 = undefined;
            var sr = s.reader(i, &rb);
            _ = sr.interface.peekDelimiterInclusive('\n') catch {};
            var wb: [256]u8 = undefined;
            var sw = s.writer(i, &wb);
            sw.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 900\r\nConnection: close\r\n\r\nabc") catch return;
            sw.interface.flush() catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, T.run, .{ &listener, io });
    defer th.join();
    var h = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    defer h.deinit();
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{port});
    defer gpa.free(base);
    var api = Api{ .gpa = gpa, .http = h, .base = base };
    const dest = "/tmp/pq-halfsent.bin";
    defer std.Io.Dir.cwd().deleteFile(io, dest) catch {};
    try std.testing.expect(std.meta.isError(api.download("t", "a", "b", dest)));
}
