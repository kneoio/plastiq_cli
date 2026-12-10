const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

pub const SongInfo = struct {
    bpm: f64,
    key: []const u8,
    scale: []const u8,
    camelot: []const u8,
    genre: []const u8,
    style: []const u8,
    mood: ?[]const u8 = null,

    pub fn tempo(self: SongInfo) Tempo {
        const bpm: i64 = @intFromFloat(@round(self.bpm));
        if (bpm < 100) return .slow;
        return if (bpm < 120) .medium else .fast;
    }
};

pub const Tempo = enum { slow, medium, fast };

fn camelot(buf: []u8, key: []const u8, scale: []const u8) ?[]const u8 {
    const table = [_]struct { []const u8, i64 }{
        .{ "C", 0 },  .{ "C#", 1 }, .{ "Db", 1 }, .{ "D", 2 },  .{ "D#", 3 }, .{ "Eb", 3 },
        .{ "E", 4 },  .{ "F", 5 },  .{ "F#", 6 }, .{ "Gb", 6 }, .{ "G", 7 },  .{ "G#", 8 },
        .{ "Ab", 8 }, .{ "A", 9 },  .{ "A#", 10 }, .{ "Bb", 10 }, .{ "B", 11 },
    };
    var pc: i64 = -1;
    for (table) |t| if (std.mem.eql(u8, t[0], key)) {
        pc = t[1];
    };
    if (pc < 0) return null;
    if (std.mem.eql(u8, scale, "minor")) {
        return std.fmt.bufPrint(buf, "{d}A", .{@mod(7 * (pc + 3) + 7, 12) + 1}) catch null;
    }
    return std.fmt.bufPrint(buf, "{d}B", .{@mod(7 * pc + 7, 12) + 1}) catch null;
}

fn asNum(v: json.Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn asStr(v: ?json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

/// From the full analysis stored with a Mixpla song. Strings are duplicated into `arena`.
pub fn songInfoFromAnalysis(arena: Allocator, root: json.Value) ?SongInfo {
    const obj = switch (root) {
        .object => |o| o,
        else => return null,
    };
    const key = asStr(obj.get("key")) orelse return null;
    const scale = asStr(obj.get("scale")) orelse return null;
    const bpm = asNum(obj.get("bpm") orelse return null) orelse return null;
    const genres = switch (obj.get("top_genres") orelse return null) {
        .array => |a| a,
        else => return null,
    };
    if (genres.items.len == 0) return null;
    const first = switch (genres.items[0]) {
        .object => |o| o,
        else => return null,
    };
    const genre_full = asStr(first.get("genre")) orelse return null;
    const moods = switch (obj.get("moods") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    var mood: ?[]const u8 = null;
    var best: f64 = 0.5;
    var it = moods.iterator();
    while (it.next()) |e| {
        const score = asNum(e.value_ptr.*) orelse return null;
        if (score >= best) {
            mood = e.key_ptr.*;
            best = score;
        }
    }
    var parts = std.mem.splitSequence(u8, genre_full, "---");
    const g_first = parts.first();
    var g_last = g_first;
    while (parts.next()) |p| g_last = p;
    var cbuf: [8]u8 = undefined;
    const cam = camelot(&cbuf, key, scale) orelse return null;
    return .{
        .bpm = bpm,
        .key = arena.dupe(u8, key) catch return null,
        .scale = arena.dupe(u8, scale) catch return null,
        .camelot = arena.dupe(u8, cam) catch return null,
        .genre = arena.dupe(u8, g_first) catch return null,
        .style = arena.dupe(u8, g_last) catch return null,
        .mood = if (mood) |m| (arena.dupe(u8, m) catch return null) else null,
    };
}

/// From the `x-mix-analysis` header (the flat form).
pub fn songInfoParse(arena: Allocator, root: json.Value) ?SongInfo {
    const obj = switch (root) {
        .object => |o| o,
        else => return null,
    };
    const bpm = asNum(obj.get("bpm") orelse return null) orelse return null;
    const key = asStr(obj.get("key")) orelse return null;
    const scale = asStr(obj.get("scale")) orelse return null;
    const cam = asStr(obj.get("camelot")) orelse return null;
    const genre = asStr(obj.get("genre")) orelse return null;
    const style = asStr(obj.get("style")) orelse return null;
    const mood: ?[]const u8 = switch (obj.get("mood") orelse .null) {
        .string => |s| s,
        .null => null,
        else => return null,
    };
    return .{
        .bpm = bpm,
        .key = arena.dupe(u8, key) catch return null,
        .scale = arena.dupe(u8, scale) catch return null,
        .camelot = arena.dupe(u8, cam) catch return null,
        .genre = arena.dupe(u8, genre) catch return null,
        .style = arena.dupe(u8, style) catch return null,
        .mood = if (mood) |m| (arena.dupe(u8, m) catch return null) else null,
    };
}

pub const Rgba = struct { r: u8, g: u8, b: u8, a: u8 };

fn hexv(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

pub fn parseCssColor(value: []const u8) ?Rgba {
    var buf: [64]u8 = undefined;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > buf.len) return null;
    const text = std.ascii.lowerString(&buf, trimmed);
    if (text[0] == '#') {
        const h = text[1..];
        switch (h.len) {
            3, 4 => {
                var v: [4]u8 = .{ 0, 0, 0, 15 };
                for (h, 0..) |c, i| v[i] = hexv(c) orelse return null;
                return .{ .r = v[0] * 17, .g = v[1] * 17, .b = v[2] * 17, .a = v[3] * 17 };
            },
            6, 8 => {
                var v: [4]u8 = .{ 0, 0, 0, 255 };
                var i: usize = 0;
                while (i < h.len) : (i += 2) {
                    const hi = hexv(h[i]) orelse return null;
                    const lo = hexv(h[i + 1]) orelse return null;
                    v[i / 2] = hi * 16 + lo;
                }
                return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
            },
            else => return null,
        }
    }
    const open = std.mem.indexOfScalar(u8, text, '(') orelse return null;
    const is_rgba = std.mem.eql(u8, text[0..open], "rgba");
    if (!is_rgba and !std.mem.eql(u8, text[0..open], "rgb")) return null;
    if (text[text.len - 1] != ')') return null;
    var it = std.mem.splitScalar(u8, text[open + 1 .. text.len - 1], ',');
    var ch: [3]u8 = undefined;
    for (&ch) |*c| {
        const part = std.mem.trim(u8, it.next() orelse return null, " ");
        const n = std.fmt.parseInt(u32, part, 10) catch return null;
        c.* = @intCast(@min(n, 255));
    }
    var alpha: f64 = 1;
    if (it.next()) |a| {
        alpha = std.fmt.parseFloat(f64, std.mem.trim(u8, a, " ")) catch return null;
    }
    if (it.next() != null) return null;
    const av = @round(std.math.clamp(alpha, 0, 1) * 255);
    return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = @intFromFloat(av) };
}

pub const CloudTag = struct {
    name: []const u8,
    color: ?Rgba = null,
    font_color: ?Rgba = null,
};

pub fn cloudTagsOf(arena: Allocator, v: ?json.Value) ![]CloudTag {
    var out: std.ArrayList(CloudTag) = .empty;
    const arr = switch (v orelse return out.toOwnedSlice(arena)) {
        .array => |a| a,
        else => return out.toOwnedSlice(arena),
    };
    for (arr.items) |e| {
        const o = switch (e) {
            .object => |o| o,
            else => continue,
        };
        const raw = asStr(o.get("identifier")) orelse continue;
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (name.len == 0) continue;
        try out.append(arena, .{
            .name = try arena.dupe(u8, name),
            .color = if (asStr(o.get("color"))) |c| parseCssColor(c) else null,
            .font_color = if (asStr(o.get("fontColor"))) |c| parseCssColor(c) else null,
        });
    }
    return out.toOwnedSlice(arena);
}

pub const CloudSong = struct {
    slug: []const u8,
    title: []const u8,
    artist: []const u8,
    genres: []const CloudTag = &.{},
    labels: []const CloudTag = &.{},
    info: ?SongInfo = null,
};

const analysis_json =
    \\{"bpm":99.9,"key":"F","scale":"minor","top_genres":[{"genre":"Electronic---Synth-pop","score":0.4}],
    \\ "moods":{"happy":0.4,"relaxed":0.7,"party":0.6}}
;

test "song info from analysis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try json.parseFromSliceLeaky(json.Value, a, analysis_json, .{});
    const info = songInfoFromAnalysis(a, v).?;
    try std.testing.expectEqualStrings("4A", info.camelot);
    try std.testing.expectEqualStrings("Electronic", info.genre);
    try std.testing.expectEqualStrings("Synth-pop", info.style);
    try std.testing.expectEqualStrings("relaxed", info.mood.?);
    try std.testing.expectEqual(Tempo.medium, info.tempo());
    try std.testing.expect(songInfoFromAnalysis(a, try json.parseFromSliceLeaky(json.Value, a, "{}", .{})) == null);
}

test "camelot codes as Spectra makes them" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("8A", camelot(&buf, "A", "minor").?);
    try std.testing.expectEqualStrings("8B", camelot(&buf, "C", "major").?);
    try std.testing.expectEqualStrings("1A", camelot(&buf, "Ab", "minor").?);
    try std.testing.expect(camelot(&buf, "H", "minor") == null);
}

test "reads the color forms Mixdeck saves" {
    try std.testing.expectEqual(Rgba{ .r = 0x33, .g = 0x44, .b = 0x55, .a = 255 }, parseCssColor("#334455").?);
    try std.testing.expectEqual(Rgba{ .r = 255, .g = 0xcc, .b = 0, .a = 255 }, parseCssColor(" #FC0 ").?);
    try std.testing.expectEqual(Rgba{ .r = 0x33, .g = 0x44, .b = 0x55, .a = 0x80 }, parseCssColor("#33445580").?);
    try std.testing.expectEqual(Rgba{ .r = 1, .g = 2, .b = 3, .a = 255 }, parseCssColor("rgb(1, 2, 3)").?);
    try std.testing.expectEqual(Rgba{ .r = 1, .g = 2, .b = 3, .a = 0 }, parseCssColor("rgba(1,2,3,0)").?);
    for ([_][]const u8{ "", "red", "#12345", "rgb(1,2)" }) |bad| try std.testing.expect(parseCssColor(bad) == null);
}

test "tags without a name are skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try json.parseFromSliceLeaky(json.Value, a,
        \\[{"identifier":"chill","color":"#334455","fontColor":"#fff"},{"identifier":""},"x",{"identifier":"plain"}]
    , .{});
    const tags = try cloudTagsOf(a, v);
    try std.testing.expectEqual(@as(usize, 2), tags.len);
    try std.testing.expectEqualStrings("chill", tags[0].name);
    try std.testing.expect(tags[0].font_color != null);
    try std.testing.expect(tags[1].color == null);
    try std.testing.expectEqual(@as(usize, 0), (try cloudTagsOf(a, null)).len);
}
