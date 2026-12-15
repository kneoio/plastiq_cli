const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const http = @import("http.zig");

/// The most the server takes in one request.
pub const max_body = 16 * 1024;
/// The model and the agenda build are slow.
const timeout_s = 90;

/// What jesoos thinks of a party script.
pub const Assessment = struct {
    verdict: enum { allow, clarify, reject },
    /// In the language of the script; never translated.
    reason: []const u8 = "",
    add: []const []const u8 = &.{},
    remove: []const []const u8 = &.{},
    otsSlug: ?[]const u8 = null,
    category: ?[]const u8 = null,
};

pub const Scene = struct { title: []const u8 = "", entries: u32 = 0 };

pub const Started = struct {
    slug: []const u8 = "",
    status: []const u8 = "",
    scenes: []const Scene = &.{},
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

pub const Api = struct {
    gpa: Allocator,
    http: *http.Client,
    /// The jesoos root, such as https://mixpla.online/jesoos
    base: []const u8,
    status: u16 = 0,

    fn post(self: *Api, comptime T: type, arena: Allocator, path: []const u8, token: []const u8, body: []const u8) !T {
        const url = try std.fmt.allocPrint(self.gpa, "{s}{s}", .{ self.base, path });
        defer self.gpa.free(url);
        const auth = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{token});
        defer self.gpa.free(auth);
        var r = try self.http.send(.{
            .method = .POST,
            .url = url,
            .headers = &.{.{ .name = "Authorization", .value = auth }},
            .body = .{ .content_type = "application/json", .bytes = body },
            .recv_timeout_s = timeout_s,
        });
        defer r.deinit();
        self.status = r.status;
        if (!r.ok()) return error.HttpStatus;
        return json.parseFromSliceLeaky(T, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return error.BadResponse;
    }

    /// Every call can cost a model call: never call it without the user asking.
    pub fn assess(self: *Api, arena: Allocator, token: []const u8, body: []const u8) !Assessment {
        return self.post(Assessment, arena, "/party/assess", token, body);
    }

    pub fn start(self: *Api, arena: Allocator, token: []const u8, slug: []const u8, ots_slug: []const u8) !Started {
        const body = try std.fmt.allocPrint(self.gpa, "{f}", .{json.fmt(.{ .slug = slug, .otsSlug = ots_slug }, .{})});
        defer self.gpa.free(body);
        return self.post(Started, arena, "/ots/start", token, body);
    }
};

/// A random UUID, the name of a new party stream.
pub fn newSlug(io: std.Io) [36]u8 {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const h = std.fmt.bytesToHex(b, .lower);
    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{s}-{s}-{s}-{s}-{s}", .{ h[0..8], h[8..12], h[12..16], h[16..20], h[20..32] }) catch unreachable;
    return out;
}

const ts = @import("test_server.zig");

fn handler(_: ?*anyopaque, req: *const ts.Req) ts.Reply {
    const auth = req.header("authorization") orelse "";
    if (!std.mem.eql(u8, auth, "Bearer t")) return .{ .status = 401 };
    if (std.mem.endsWith(u8, req.target, "/ots/start")) {
        if (std.mem.indexOf(u8, req.body, "\"slug\":\"taken\"") != null) return .{ .status = 409 };
        return .{ .body = "{\"slug\":\"p\",\"status\":\"WARMING_UP\",\"scenes\":[{\"sceneId\":\"x\",\"title\":\"Intro\",\"entries\":2}]}" };
    }
    if (std.mem.indexOf(u8, req.body, "boom") != null) return .{ .status = 500 };
    if (std.mem.indexOf(u8, req.body, "spam") != null) return .{ .body = "{\"verdict\":\"reject\",\"reason\":\"\",\"add\":[],\"remove\":[],\"category\":\"spam\"}" };
    return .{ .body = "{\"verdict\":\"allow\",\"reason\":\"\",\"add\":[\"a venue\"],\"remove\":[],\"otsSlug\":\"disco\"}" };
}

test "assess and start" {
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

    const body = try assessBody(a, "we \"just\"\nwant to dance");
    const ok = try api.assess(a, "t", body);
    try std.testing.expect(ok.verdict == .allow);
    try std.testing.expectEqualStrings("disco", ok.otsSlug.?);
    try std.testing.expectEqualStrings("a venue", ok.add[0]);

    const no = try api.assess(a, "t", try assessBody(a, "spam"));
    try std.testing.expect(no.verdict == .reject);
    try std.testing.expectEqualStrings("spam", no.category.?);

    try std.testing.expectError(error.HttpStatus, api.assess(a, "t", try assessBody(a, "boom")));
    try std.testing.expectEqual(@as(u16, 500), api.status);

    const started = try api.start(a, "t", "p", "disco");
    try std.testing.expectEqualStrings("WARMING_UP", started.status);
    try std.testing.expectEqualStrings("Intro", started.scenes[0].title);
    try std.testing.expectError(error.HttpStatus, api.start(a, "t", "taken", "disco"));
    try std.testing.expectEqual(@as(u16, 409), api.status);
}

test "too long a script is not sent" {
    const long: [max_body]u8 = @splat('a');
    try std.testing.expectError(error.TooLong, assessBody(std.testing.allocator, &long));
}

test "slug is a version 4 uuid" {
    const s = newSlug(std.testing.io);
    try std.testing.expectEqual(@as(u8, '-'), s[8]);
    try std.testing.expectEqual(@as(u8, '4'), s[14]);
}
