const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const http = @import("http.zig");
const trip = @import("trip.zig");

/// The most a preset file may hold.
pub const max_body = 16 * 1024;
/// The agenda build is slow.
const timeout_s = 90;
/// How much of an error answer is kept to show.
const max_error = 300;

/// What a start call sends; unset fields are left out.
pub const Start = struct {
    scriptSlug: []const u8,
    djId: []const u8,
    variables: json.ArrayHashMap([]const u8) = .{},
    durationMinutes: ?u32 = null,
    music: ?json.Value = null,
    userName: ?[]const u8 = null,
    public: ?bool = null,
};

pub const Scene = struct { title: []const u8 = "", entries: u32 = 0 };

pub const Started = struct {
    slug: []const u8 = "",
    status: []const u8 = "",
    djName: []const u8 = "",
    djLanguages: []const []const u8 = &.{},
    scenes: []const Scene = &.{},
    music: ?MusicFit = null,
};

/// How the chosen songs fit the wished music.
pub const MusicFit = struct { matched: u32 = 0, fitting: u32 = 0, unanalysed: u32 = 0, clashing: u32 = 0 };

/// What jesoos thinks of a party script.
pub const Assessment = struct {
    verdict: enum { allow, clarify, reject } = .reject,
    /// In the language of the script; never translated.
    reason: []const u8 = "",
    add: []const []const u8 = &.{},
    remove: []const []const u8 = &.{},
    stream: ?[]const u8 = null,
    scriptSlug: ?[]const u8 = null,
    details: json.ArrayHashMap([]const u8) = .{},
    category: ?[]const u8 = null,
    djId: []const u8 = "",
    djName: []const u8 = "",
    djLanguages: []const []const u8 = &.{},
    durationMinutes: ?u32 = null,
    music: ?json.Value = null,
    public: bool = false,
};

/// The body of an assess call, or error.TooLong when the server would refuse it.
pub fn assessBody(gpa: Allocator, text: []const u8) ![]u8 {
    const body = try std.fmt.allocPrint(gpa, "{f}", .{json.fmt(.{ .text = text }, .{})});
    if (body.len > max_body) {
        gpa.free(body);
        return error.TooLong;
    }
    return body;
}

pub const Playing = struct { streamUrl: []const u8 = "" };

/// The body of a start call. Only wished music is sent back; the script's own
/// music stays with the server.
pub fn startBody(gpa: Allocator, start_: Start) ![]u8 {
    var s = start_;
    if (s.music) |m| {
        if (!fromWish(m)) s.music = null;
    }
    return std.fmt.allocPrint(gpa, "{f}", .{json.fmt(s, .{ .emit_null_optional_fields = false })});
}

pub fn fromWish(music: json.Value) bool {
    if (music != .object) return false;
    const source = music.object.get("source") orelse return false;
    return source == .string and std.mem.eql(u8, source.string, "wish");
}

/// A variable's name as a person reads it: music_taste is "Music taste".
pub fn readableName(buf: []u8, name: []const u8) []const u8 {
    const n = @min(buf.len, name.len);
    for (name[0..n], 0..) |c, i| buf[i] = if (c == '_') ' ' else c;
    if (n > 0) buf[0] = std.ascii.toUpper(buf[0]);
    return buf[0..n];
}

pub const Api = struct {
    gpa: Allocator,
    http: *http.Client,
    /// The jesoos root, such as https://mixpla.online/jesoos
    base: []const u8,
    status: u16 = 0,
    /// The start of the last error answer's body, kept in the call's arena.
    error_text: []const u8 = "",

    fn call(self: *Api, comptime T: type, arena: Allocator, path: []const u8, token: []const u8, body: []const u8) !T {
        return self.request(T, arena, .POST, path, token, body);
    }

    fn request(self: *Api, comptime T: type, arena: Allocator, method: std.http.Method, path: []const u8, token: []const u8, body: []const u8) !T {
        const url = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ self.base, path });
        defer self.gpa.free(url);
        const auth = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{token});
        defer self.gpa.free(auth);
        var r = try self.http.send(.{
            .method = method,
            .url = url,
            .headers = &.{.{ .name = "Authorization", .value = auth }},
            .body = if (method == .GET) null else .{ .content_type = "application/json", .bytes = body },
            .recv_timeout_s = timeout_s,
        });
        defer r.deinit();
        self.status = r.status;
        if (!r.ok()) {
            self.error_text = try arena.dupe(u8, r.body[0..@min(r.body.len, max_error)]);
            return error.HttpStatus;
        }
        if (T == void) return;
        return json.parseFromSliceLeaky(T, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return error.BadResponse;
    }

    /// Every call can cost a model call: only when the user asks.
    pub fn assess(self: *Api, arena: Allocator, token: []const u8, text: []const u8) !Assessment {
        const body = try assessBody(self.gpa, text);
        defer self.gpa.free(body);
        return self.call(Assessment, arena, "/party/assess", token, body);
    }

    /// Ends the user's running party; a 404 means none runs.
    pub fn stop(self: *Api, arena: Allocator, token: []const u8) !void {
        self.call(void, arena, "/ots/stop", token, "") catch |e| {
            if (e == error.HttpStatus and self.status == 404) return;
            return e;
        };
    }

    /// Starts the user's party (the server keys it by the token) and ends the one that ran.
    pub fn start(self: *Api, arena: Allocator, token: []const u8, p: Start) !Started {
        const body = try startBody(self.gpa, p);
        defer self.gpa.free(body);
        return self.call(Started, arena, "/ots/start", token, body);
    }

    /// Holds the party on the server; a party that is gone or already held is fine.
    pub fn pause(self: *Api, arena: Allocator, token: []const u8) !void {
        self.call(void, arena, "/ots/pause", token, "") catch |e| {
            if (e == error.HttpStatus and (self.status == 404 or self.status == 409)) return;
            return e;
        };
    }

    /// Goes on with a held party; false when it has ended meanwhile.
    pub fn resumeParty(self: *Api, arena: Allocator, token: []const u8) !bool {
        self.call(void, arena, "/ots/resume", token, "") catch |e| {
            if (e == error.HttpStatus and (self.status == 404 or self.status == 409)) return false;
            return e;
        };
        return true;
    }

    /// False when the party has ended or the server no longer has it.
    pub fn alive(self: *Api, arena: Allocator, token: []const u8) !bool {
        const Status = struct { endedReason: ?[]const u8 = null };
        const s = self.request(Status, arena, .GET, "/ots", token, "") catch |e| {
            if (e == error.HttpStatus and self.status == 404) return false;
            return e;
        };
        return s.endedReason == null;
    }

    /// Where the listener is now, for the DJ; a 404 means no vibe runs.
    pub fn location(self: *Api, token: []const u8, fix: trip.Fix) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var buf: [128]u8 = undefined;
        try self.call(void, arena.allocator(), "/ots/location", token, try trip.body(&buf, fix));
    }

    /// The party's playlist text. The server answers a playlist with 404 and a
    /// valid body while the party warms up, so the body counts, not the status.
    pub fn playlist(self: *Api, arena: Allocator, url: []const u8) ![]const u8 {
        var r = try self.http.send(.{ .url = url, .recv_timeout_s = 10, .max_body = 4 << 20 });
        defer r.deinit();
        self.status = r.status;
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, r.body, " \r\n"), "#EXTM3U")) return error.HttpStatus;
        return arena.dupe(u8, r.body);
    }

    /// The URL of the user's party stream.
    pub fn play(self: *Api, arena: Allocator, token: []const u8) !Playing {
        return self.call(Playing, arena, "/ots/play", token, "");
    }
};

const ts = @import("test_server.zig");

fn handler(_: ?*anyopaque, req: *const ts.Req) ts.Reply {
    if (std.mem.endsWith(u8, req.target, "/live/p/index.m3u8")) return .{ .status = 404, .body = "#EXTM3U\n#EXT-X-CUSTOM-PARTY:{\"status\":\"warming_up\"}\n" };
    const auth = req.header("authorization") orelse "";
    if (std.mem.endsWith(u8, req.target, "/ots/resume") and std.mem.eql(u8, auth, "Bearer gone")) return .{ .status = 404 };
    if (std.mem.endsWith(u8, req.target, "/ots/pause") and std.mem.eql(u8, auth, "Bearer gone")) return .{ .status = 409 };
    if (std.mem.endsWith(u8, req.target, "/ots") and std.mem.eql(u8, auth, "Bearer gone")) return .{ .status = 404 };
    if (std.mem.endsWith(u8, req.target, "/ots") and std.mem.eql(u8, auth, "Bearer over")) return .{ .body = "{\"endedReason\":\"finished\"}" };
    if (!std.mem.eql(u8, auth, "Bearer t")) return .{ .status = 401 };
    if (std.mem.endsWith(u8, req.target, "/ots")) return .{ .body = "{\"status\":\"RUNNING\"}" };
    if (std.mem.endsWith(u8, req.target, "/ots/pause") or std.mem.endsWith(u8, req.target, "/ots/resume")) return .{};
    if (std.mem.endsWith(u8, req.target, "/ots/stop")) return .{};
    if (std.mem.endsWith(u8, req.target, "/party/assess")) {
        if (std.mem.indexOf(u8, req.body, "spam") != null) return .{ .body = "{\"verdict\":\"reject\",\"category\":\"spam\"}" };
        return .{ .body = "{\"verdict\":\"allow\",\"scriptSlug\":\"disco\",\"stream\":\"Disco\",\"details\":{\"age\":\"30\"},\"djId\":\"dj1\",\"djName\":\"Gloria\",\"djLanguages\":[\"en\"],\"durationMinutes\":90,\"public\":true,\"music\":{\"source\":\"wish\",\"genreNames\":[\"disco\"]}}" };
    }
    if (std.mem.endsWith(u8, req.target, "/ots/play")) return .{ .body = "{\"streamUrl\":\"https://x/live/p/index.m3u8\"}" };
    if (std.mem.indexOf(u8, req.body, "\"scriptSlug\":\"nope\"") != null) {
        return .{ .status = 400, .body = "OTS definition not found: nope" };
    }
    const want = "{\"scriptSlug\":\"disco\",\"djId\":\"dj1\",\"variables\":{\"age\":\"30\"},\"durationMinutes\":90,\"music\":{\"source\":\"wish\",\"genreNames\":[\"disco\"]},\"userName\":\"Sam\",\"public\":true}";
    if (!std.mem.eql(u8, req.body, want)) return .{ .status = 400, .body = "unexpected body" };
    return .{ .body = "{\"slug\":\"p\",\"status\":\"PENDING\",\"music\":{\"matched\":3,\"fitting\":1,\"unanalysed\":0,\"clashing\":0},\"scenes\":[{\"sceneId\":\"x\",\"title\":\"Intro\",\"entries\":2}]}" };
}

test "assess, start, hold and stop a party" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try ts.Server.start(gpa, io, handler, null);
    defer srv.stop();
    var h = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    defer h.deinit();
    const base = try srv.url(gpa, "/jesoos");
    defer gpa.free(base);
    var api = Api{ .gpa = gpa, .http = h, .base = base };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const ok = try api.assess(a, "t", "we \"just\"\nwant to dance");
    try std.testing.expect(ok.verdict == .allow);
    try std.testing.expect(ok.public);
    try std.testing.expectEqual(@as(?u32, 90), ok.durationMinutes);
    const p = Start{ .scriptSlug = ok.scriptSlug.?, .djId = ok.djId, .variables = ok.details, .durationMinutes = ok.durationMinutes, .music = ok.music, .userName = "Sam", .public = true };
    const started = try api.start(a, "t", p);
    try std.testing.expectEqualStrings("p", started.slug);
    try std.testing.expectEqual(@as(u32, 3), started.music.?.matched);
    try std.testing.expectEqualStrings("https://x/live/p/index.m3u8", (try api.play(a, "t")).streamUrl);

    const bad = try api.assess(a, "t", "spam");
    try std.testing.expect(bad.verdict == .reject);
    try std.testing.expectEqualStrings("spam", bad.category.?);
    const long = try a.alloc(u8, max_body + 1);
    @memset(long, 'x');
    try std.testing.expectError(error.TooLong, api.assess(a, "t", long));

    try api.pause(a, "t");
    try api.pause(a, "gone");
    try std.testing.expect(try api.resumeParty(a, "t"));
    try std.testing.expect(!try api.resumeParty(a, "gone"));
    try std.testing.expect(try api.alive(a, "t"));
    try std.testing.expect(!try api.alive(a, "gone"));
    try std.testing.expect(!try api.alive(a, "over"));
    try api.stop(a, "t");

    const list_url = try std.fmt.allocPrint(a, "{s}/live/p/index.m3u8", .{base});
    try std.testing.expect(std.mem.indexOf(u8, try api.playlist(a, list_url), "warming_up") != null);
    try std.testing.expectError(error.HttpStatus, api.start(a, "t", .{ .scriptSlug = "nope", .djId = "d" }));
    try std.testing.expectEqual(@as(u16, 400), api.status);
    try std.testing.expectEqualStrings("OTS definition not found: nope", api.error_text);
    try std.testing.expectError(error.HttpStatus, api.start(a, "x", p));
    try std.testing.expectEqual(@as(u16, 401), api.status);
}

test "the script's own music is not sent back" {
    const gpa = std.testing.allocator;
    var v = try json.parseFromSlice(json.Value, gpa, "{\"source\":\"script\"}", .{});
    defer v.deinit();
    const body = try startBody(gpa, .{ .scriptSlug = "s", .djId = "d", .music = v.value });
    defer gpa.free(body);
    try std.testing.expectEqualStrings("{\"scriptSlug\":\"s\",\"djId\":\"d\",\"variables\":{}}", body);
}

test "readable variable names" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Music taste", readableName(&buf, "music_taste"));
    try std.testing.expectEqualStrings("Age", readableName(&buf, "age"));
}
