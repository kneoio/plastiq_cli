const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const party = @import("party.zig");

/// A vibe that was started, kept to start again without asking the DJ.
pub const Vibe = struct {
    text: []const u8,
    scriptSlug: []const u8,
    stream: []const u8 = "",
    variables: json.ArrayHashMap([]const u8) = .{},
    djId: []const u8,
    djName: []const u8 = "",
    durationMinutes: ?u32 = null,
    music: ?json.Value = null,
    public: bool = false,
    languages: []const []const u8 = &.{},
};

/// The vibe the server runs and what was decided for it. The server does not
/// tell this again, so it is kept here to show on going back to the vibe.
pub const Running = struct {
    vibe: Vibe,
    djName: []const u8 = "",
    languages: []const []const u8 = &.{},
    fit: ?party.MusicFit = null,
    /// Started from the saved list, so the event's music may have changed since.
    saved: bool = false,
    started_ms: i64,
    /// The playlist's start time, once seen; it tells one vibe from another.
    show_start_ms: ?i64 = null,

    /// Whether a playlist that started at `start_ms` is this vibe.
    pub fn isFor(self: Running, start_ms: i64) bool {
        if (self.show_start_ms) |seen| return @abs(start_ms - seen) <= 2000;
        return @abs(start_ms - self.started_ms) <= 15 * std.time.ms_per_min;
    }
};

const file_limit = 1 << 20;

/// The saved vibes, newest first; no file means none.
pub fn load(arena: Allocator, io: Io, path: []const u8) ![]const Vibe {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(file_limit)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    return json.parseFromSliceLeaky([]const Vibe, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

pub fn saveRunning(arena: Allocator, io: Io, path: []const u8, running: Running) !void {
    try write(arena, io, path, running);
}

/// Null when there is none or it cannot be read.
pub fn loadRunning(arena: Allocator, io: Io, path: []const u8) ?Running {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(file_limit)) catch return null;
    return json.parseFromSliceLeaky(Running, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

fn write(arena: Allocator, io: Io, path: []const u8, value: anytype) !void {
    const text = try std.fmt.allocPrint(arena, "{f}\n", .{json.fmt(value, .{ .emit_null_optional_fields = false })});
    if (std.fs.path.dirname(path)) |dir| try Io.Dir.cwd().createDirPath(io, dir);
    const tmp = try std.fmt.allocPrint(arena, "{s}.part", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = text });
    try Io.Dir.rename(.cwd(), tmp, .cwd(), path, io);
}

fn same(a: Vibe, b: Vibe) bool {
    return std.mem.eql(u8, a.text, b.text) and std.mem.eql(u8, a.scriptSlug, b.scriptSlug);
}

/// Puts `vibe` first; the same script is kept once, with its latest values.
pub fn add(arena: Allocator, io: Io, path: []const u8, vibe: Vibe) !void {
    var out: std.ArrayList(Vibe) = .empty;
    try out.append(arena, vibe);
    for (try load(arena, io, path)) |v| if (!same(v, vibe)) try out.append(arena, v);
    try write(arena, io, path, out.items);
}

pub fn remove(arena: Allocator, io: Io, path: []const u8, index: usize) !void {
    var out: std.ArrayList(Vibe) = .empty;
    for (try load(arena, io, path), 0..) |v, i| if (i != index) try out.append(arena, v);
    try write(arena, io, path, out.items);
}

test "newest first, the same vibe once, removal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const dir = try std.fmt.allocPrint(a, "/tmp/pq-vibes-{x}", .{rnd});
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/vibes.json", .{dir});
    try std.testing.expectEqual(@as(usize, 0), (try load(a, io, path)).len);
    try add(a, io, path, .{ .text = "one", .scriptSlug = "s", .djId = "d" });
    try add(a, io, path, .{ .text = "two", .scriptSlug = "s", .djId = "d", .durationMinutes = 30 });
    try add(a, io, path, .{ .text = "one", .scriptSlug = "s", .djId = "d2" });
    var list = try load(a, io, path);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("d2", list[0].djId);
    try std.testing.expectEqual(@as(?u32, 30), list[1].durationMinutes);
    try remove(a, io, path, 0);
    list = try load(a, io, path);
    try std.testing.expectEqualStrings("two", list[0].text);
}

test "the running vibe is kept and told apart by its start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const dir = try std.fmt.allocPrint(a, "/tmp/pq-running-{x}", .{rnd});
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = try std.fmt.allocPrint(a, "{s}/running.json", .{dir});
    try std.testing.expect(loadRunning(a, io, path) == null);
    try saveRunning(a, io, path, .{
        .vibe = .{ .text = "viagem", .scriptSlug = "s", .djId = "d" },
        .djName = "Fumo",
        .languages = &.{"pt-PT"},
        .fit = .{ .matched = 3, .clashing = 1 },
        .started_ms = 1_000_000,
    });
    var r = loadRunning(a, io, path).?;
    try std.testing.expectEqualStrings("viagem", r.vibe.text);
    try std.testing.expectEqualStrings("pt-PT", r.languages[0]);
    try std.testing.expectEqual(@as(u32, 3), r.fit.?.matched);
    try std.testing.expect(r.isFor(1_060_000));
    try std.testing.expect(!r.isFor(3_000_000));
    r.show_start_ms = 1_060_000;
    try std.testing.expect(r.isFor(1_061_000));
    try std.testing.expect(!r.isFor(1_070_000));
}
