const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const http = @import("http.zig");

/// The most a preset file may hold.
pub const max_body = 16 * 1024;
/// The agenda build is slow.
const timeout_s = 90;
/// How much of an error answer is kept to show.
const max_error = 300;

/// A ready-made party: the script's slug and the values of its variables, sent
/// to the server as they are, without the assess step.
pub const Preset = struct {
    scriptSlug: []const u8,
    variables: json.ArrayHashMap([]const u8) = .{},
};

pub const Scene = struct { title: []const u8 = "", entries: u32 = 0 };

pub const Started = struct {
    status: []const u8 = "",
    scenes: []const Scene = &.{},
};

pub const Playing = struct { streamUrl: []const u8 = "" };

/// The preset in a file's text, or error.BadPreset when it is not
/// {"scriptSlug": "...", "variables": {"name": "value", ...}}.
pub fn parsePreset(arena: Allocator, text: []const u8) !Preset {
    const p = json.parseFromSliceLeaky(Preset, arena, text, .{ .allocate = .alloc_always }) catch return error.BadPreset;
    if (std.mem.trim(u8, p.scriptSlug, " \t\r\n").len == 0) return error.BadPreset;
    return p;
}

/// The body of a start call.
pub fn startBody(gpa: Allocator, p: Preset) ![]u8 {
    return std.fmt.allocPrint(gpa, "{f}", .{json.fmt(p, .{})});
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
        if (!r.ok()) {
            self.error_text = try arena.dupe(u8, r.body[0..@min(r.body.len, max_error)]);
            return error.HttpStatus;
        }
        return json.parseFromSliceLeaky(T, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            return error.BadResponse;
    }

    /// Starts the user's party (the server keys it by the token) from a preset.
    pub fn start(self: *Api, arena: Allocator, token: []const u8, p: Preset) !Started {
        const body = try startBody(self.gpa, p);
        defer self.gpa.free(body);
        return self.call(Started, arena, "/ots/start", token, body);
    }

    /// The URL of the user's party stream.
    pub fn play(self: *Api, arena: Allocator, token: []const u8) !Playing {
        return self.call(Playing, arena, "/ots/play", token, "");
    }
};

const ts = @import("test_server.zig");

fn handler(_: ?*anyopaque, req: *const ts.Req) ts.Reply {
    const auth = req.header("authorization") orelse "";
    if (!std.mem.eql(u8, auth, "Bearer t")) return .{ .status = 401 };
    if (std.mem.endsWith(u8, req.target, "/ots/play")) return .{ .body = "{\"streamUrl\":\"https://x/live/p/index.m3u8\"}" };
    if (std.mem.indexOf(u8, req.body, "\"scriptSlug\":\"nope\"") != null) {
        return .{ .status = 400, .body = "OTS definition not found: nope" };
    }
    const want = "{\"scriptSlug\":\"birthday-party\",\"variables\":{\"age\":\"30\",\"music_taste\":\"pop\"}}";
    if (!std.mem.eql(u8, req.body, want)) return .{ .status = 400, .body = "Missing required variables: age" };
    return .{ .body = "{\"status\":\"PENDING\",\"scenes\":[{\"sceneId\":\"x\",\"title\":\"Intro\",\"entries\":2}]}" };
}

test "start a preset and get its stream" {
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

    const p = try parsePreset(a, "{\"scriptSlug\": \"birthday-party\", \"variables\": {\"age\": \"30\", \"music_taste\": \"pop\"}}");
    try std.testing.expectEqualStrings("music_taste", p.variables.map.keys()[1]);
    const started = try api.start(a, "t", p);
    try std.testing.expectEqualStrings("PENDING", started.status);
    try std.testing.expectEqualStrings("Intro", started.scenes[0].title);
    try std.testing.expectEqualStrings("https://x/live/p/index.m3u8", (try api.play(a, "t")).streamUrl);

    try std.testing.expectError(error.HttpStatus, api.start(a, "t", try parsePreset(a, "{\"scriptSlug\":\"nope\"}")));
    try std.testing.expectEqual(@as(u16, 400), api.status);
    try std.testing.expectEqualStrings("OTS definition not found: nope", api.error_text);
    try std.testing.expectError(error.HttpStatus, api.start(a, "x", p));
    try std.testing.expectEqual(@as(u16, 401), api.status);
}

test "bad presets are refused before sending" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.BadPreset, parsePreset(a, "{\"variables\":{}}"));
    try std.testing.expectError(error.BadPreset, parsePreset(a, "{\"scriptSlug\":\"  \"}"));
    try std.testing.expectError(error.BadPreset, parsePreset(a, "{\"scriptSlug\":\"x\",\"variables\":{\"age\":30}}"));
    try std.testing.expectError(error.BadPreset, parsePreset(a, "not json"));
    try std.testing.expectEqual(@as(usize, 0), (try parsePreset(a, "{\"scriptSlug\":\"x\"}")).variables.map.count());
}

test "readable variable names" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Music taste", readableName(&buf, "music_taste"));
    try std.testing.expectEqualStrings("Age", readableName(&buf, "age"));
}
