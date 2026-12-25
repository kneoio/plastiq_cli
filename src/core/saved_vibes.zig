const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;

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

fn write(arena: Allocator, io: Io, path: []const u8, list: []const Vibe) !void {
    const text = try std.fmt.allocPrint(arena, "{f}\n", .{json.fmt(list, .{ .emit_null_optional_fields = false })});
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
