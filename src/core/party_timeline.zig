const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const models = @import("models.zig");
const pcm = @import("pcm.zig");

/// The song tag before a song's first chunk.
pub const Tag = struct {
    title: []const u8 = "",
    artist: []const u8 = "",
    genres: []const []const u8 = &.{},
    labels: []const []const u8 = &.{},
    /// When its song starts, on the playlist's clock; 0 until the playlist gives one.
    at_ms: i64 = 0,
    genreTags: json.Value = .null,
    labelTags: json.Value = .null,
    analysis: json.Value = .null,
    /// The labels to show, as the player draws them: genres, labels, then tempo, key and mood.
    chips: []const models.CloudTag = &.{},
};

fn chipsOf(arena: Allocator, t: Tag) ![]const models.CloudTag {
    var out: std.ArrayList(models.CloudTag) = .empty;
    for ([2]struct { json.Value, []const []const u8 }{ .{ t.genreTags, t.genres }, .{ t.labelTags, t.labels } }) |pair| {
        const coloured = try models.cloudTagsOf(arena, pair[0]);
        if (coloured.len > 0) {
            try out.appendSlice(arena, coloured);
        } else for (pair[1]) |name| try out.append(arena, .{ .name = name });
    }
    if (models.songInfoFromAnalysis(arena, t.analysis)) |i| {
        try out.append(arena, .{ .name = try std.fmt.allocPrint(arena, "{d} bpm", .{@as(i64, @intFromFloat(@round(i.bpm)))}) });
        const key = try std.fmt.allocPrint(arena, "{s} {s} · {s}", .{ i.key, i.scale, i.camelot });
        try out.append(arena, .{ .name = try std.ascii.allocLowerString(arena, key) });
        if (i.mood) |m| try out.append(arena, .{ .name = try std.ascii.allocLowerString(arena, m) });
    }
    return out.toOwnedSlice(arena);
}

pub const Status = enum { warming_up, running, finished };

pub const Song = struct {
    title: []const u8,
    artist: []const u8,
    start_ms: i64,
    duration_ms: i64,

    pub fn end(self: Song) i64 {
        return self.start_ms + self.duration_ms;
    }
};

/// What a party playlist says about time. All dates are on its own clock.
pub const Timeline = struct {
    start_ms: ?i64 = null,
    first_segment_ms: ?i64 = null,
    /// The end of the last segment: the live edge.
    edge_ms: ?i64 = null,
    /// The estimated length of the whole vibe; the server revises it as songs start.
    duration_ms: ?i64 = null,
    songs: []const Song = &.{},
    tags: []const Tag = &.{},
    /// A playlist without a status comes from an older server: it is running.
    status: Status = .running,
    ended: bool = false,

    pub fn songAt(self: Timeline, pos_ms: i64) ?Song {
        for (self.songs) |s| {
            if (pos_ms >= s.start_ms and pos_ms < s.end()) return s;
        }
        return null;
    }
};

/// Where the listener is on the playlist's clock. The playlist only says where
/// its live edge is, and the sound only how many frames were heard, so the date
/// of the first frame is worked out from the two. The time shown never goes back.
pub const Heard = struct {
    origin_ms: ?i64 = null,
    shown_ms: ?i64 = null,
    ready: u64 = 0,
    /// When the sound's first frames came, and when more last came.
    began_ms: ?u64 = null,
    grew_ms: u64 = 0,
    anchors: u8 = 0,

    /// A new sound starts its frames at zero again.
    pub fn restart(self: *Heard) void {
        self.* = .{ .shown_ms = self.shown_ms };
    }

    /// Call often. True once a new sound's opening download is over, or has
    /// gone on so long that it will not be waited for: only then does the
    /// download end close to the live edge.
    pub fn settled(self: *Heard, ready: u64, now_ms: u64) bool {
        if (ready == 0) return false;
        const began = self.began_ms orelse now_ms;
        self.began_ms = began;
        if (ready != self.ready) {
            self.ready = ready;
            self.grew_ms = now_ms;
        }
        return now_ms - self.grew_ms >= 500 or now_ms - began >= 5000;
    }

    /// Call with a freshly read playlist and the frames downloaded so far.
    pub fn anchor(self: *Heard, edge_ms: i64, ready: u64) void {
        if (ready == 0) return;
        const estimate = edge_ms - frameMs(ready);
        // The download trails the edge, so the lowest estimate is the closest;
        // one far later means the stream skipped ahead.
        const old = self.origin_ms orelse estimate;
        self.origin_ms = if (estimate > old + 10_000) estimate else @min(old, estimate);
        self.anchors +|= 1;
    }

    pub fn follow(self: *Heard, heard: u64) void {
        // One estimate can be a chunk late, listed but not downloaded yet.
        if (self.anchors < 2) return;
        if (self.origin_ms) |o| self.advance(o + frameMs(heard));
    }

    pub fn advance(self: *Heard, to_ms: i64) void {
        self.shown_ms = @max(self.shown_ms orelse to_ms, to_ms);
    }

    fn frameMs(frames: u64) i64 {
        return @intCast(frames * 1000 / pcm.rate);
    }
};

test "a new sound is placed only after its opening download" {
    var h = Heard{};
    try std.testing.expect(!h.settled(0, 0));
    try std.testing.expect(!h.settled(pcm.rate, 100));
    try std.testing.expect(!h.settled(pcm.rate * 4, 400));
    try std.testing.expect(!h.settled(pcm.rate * 4, 800));
    try std.testing.expect(h.settled(pcm.rate * 4, 900));
    // A download that never pauses is not waited for.
    h.restart();
    for (1..100) |i| try std.testing.expect(!h.settled(i, i * 50));
    try std.testing.expect(h.settled(100, 5050));
}

test "the heard time follows the sound and never goes back" {
    var h = Heard{};
    h.follow(100);
    try std.testing.expectEqual(@as(?i64, null), h.shown_ms);
    h.anchor(100_000, 0);
    try std.testing.expectEqual(@as(?i64, null), h.origin_ms);
    h.anchor(100_000, pcm.rate * 4);
    h.follow(pcm.rate);
    try std.testing.expectEqual(@as(?i64, null), h.shown_ms);
    h.anchor(100_000, pcm.rate * 6);
    h.follow(pcm.rate);
    try std.testing.expectEqual(@as(?i64, 95_000), h.shown_ms);
    // The playlist moved on and nothing new was downloaded yet.
    h.anchor(103_000, pcm.rate * 6);
    h.follow(pcm.rate * 2);
    try std.testing.expectEqual(@as(?i64, 96_000), h.shown_ms);
    // A better estimate is earlier: the time waits instead of stepping back.
    h.anchor(103_000, pcm.rate * 11);
    h.follow(pcm.rate * 3);
    try std.testing.expectEqual(@as(?i64, 96_000), h.shown_ms);
    // Resumed: the new sound counts from zero.
    h.restart();
    h.anchor(200_000, pcm.rate * 6);
    h.anchor(200_000, pcm.rate * 6);
    h.follow(0);
    try std.testing.expectEqual(@as(?i64, 194_000), h.shown_ms);
}

/// Milliseconds since the epoch of an ISO 8601 date such as
/// 2026-12-18T17:21:34.250Z or 2026-12-18T19:21:34+02:00; null when it is not one.
pub fn parseDate(text: []const u8) ?i64 {
    const t = std.mem.trim(u8, text, " \t\r");
    if (t.len < 19 or t[4] != '-' or t[7] != '-' or (t[10] != 'T' and t[10] != ' ') or t[13] != ':' or t[16] != ':') return null;
    const year = std.fmt.parseInt(i64, t[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, t[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, t[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, t[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, t[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, t[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    var i: usize = 19;
    var ms: i64 = 0;
    if (i < t.len and t[i] == '.') {
        i += 1;
        var scale: i64 = 100;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) {
            ms += @as(i64, t[i] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    var offset_min: i64 = 0;
    if (i < t.len) {
        if (t[i] == 'Z' or t[i] == 'z') {
            i += 1;
        } else if ((t[i] == '+' or t[i] == '-') and t.len - i >= 3) {
            const sign: i64 = if (t[i] == '-') -1 else 1;
            const hh = std.fmt.parseInt(i64, t[i + 1 .. i + 3], 10) catch return null;
            var mm: i64 = 0;
            var rest = t[i + 3 ..];
            if (rest.len > 0 and rest[0] == ':') rest = rest[1..];
            if (rest.len >= 2) mm = std.fmt.parseInt(i64, rest[0..2], 10) catch return null;
            offset_min = sign * (hh * 60 + mm);
            i = t.len;
        }
        if (i != t.len) return null;
    }
    const epoch_day = daysFromCivil(year, month, day);
    return ((epoch_day * 24 + hour) * 60 + minute - offset_min) * 60_000 + second * 1000 + ms;
}

fn daysFromCivil(y_in: i64, m: u8, d: u8) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) @as(i64, m) - 3 else @as(i64, m) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

const Attrs = struct {
    body: []const u8,
    pos: usize = 0,

    fn next(self: *Attrs) ?struct { key: []const u8, value: []const u8 } {
        while (self.pos < self.body.len) {
            const eq = std.mem.indexOfScalarPos(u8, self.body, self.pos, '=') orelse return null;
            const key = std.mem.trim(u8, self.body[self.pos..eq], ", ");
            var v = eq + 1;
            var value: []const u8 = undefined;
            if (v < self.body.len and self.body[v] == '"') {
                const close = std.mem.indexOfScalarPos(u8, self.body, v + 1, '"') orelse self.body.len;
                value = self.body[v + 1 .. close];
                self.pos = @min(close + 1, self.body.len);
            } else {
                const comma = std.mem.indexOfScalarPos(u8, self.body, v, ',') orelse self.body.len;
                value = self.body[v..comma];
                self.pos = comma;
            }
            v = 0;
            if (key.len == 0) continue;
            return .{ .key = key, .value = value };
        }
        return null;
    }
};

const Custom = struct { startDate: ?[]const u8 = null, status: ?[]const u8 = null, durationSec: ?i64 = null };

/// The timeline in a party playlist's text. Songs come from the DATERANGE
/// lines, one per ID.
pub fn parse(arena: Allocator, body: []const u8) !Timeline {
    var tl = Timeline{};
    var songs: std.ArrayList(Song) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var total_ms: i64 = 0;
    var tags: std.ArrayList(Tag) = .empty;
    var offsets: std.ArrayList(i64) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "#EXT-X-CUSTOM-PARTY:")) {
            const c = json.parseFromSliceLeaky(Custom, arena, line["#EXT-X-CUSTOM-PARTY:".len..], .{ .ignore_unknown_fields = true }) catch continue;
            if (c.startDate) |d| tl.start_ms = parseDate(d);
            if (c.durationSec) |d| if (d > 0) {
                tl.duration_ms = d *| 1000;
            };
            if (c.status) |s| {
                tl.status = if (std.mem.eql(u8, s, "warming_up")) .warming_up else if (std.mem.eql(u8, s, "finished")) .finished else .running;
            }
        } else if (std.mem.eql(u8, line, "#EXT-X-ENDLIST")) {
            tl.ended = true;
        } else if (std.mem.startsWith(u8, line, "#EXT-X-PROGRAM-DATE-TIME:")) {
            if (tl.first_segment_ms == null) tl.first_segment_ms = parseDate(line["#EXT-X-PROGRAM-DATE-TIME:".len..]);
        } else if (std.mem.startsWith(u8, line, "#EXT-X-CUSTOM-SONG:")) {
            const t = json.parseFromSliceLeaky(Tag, arena, line["#EXT-X-CUSTOM-SONG:".len..], .{ .ignore_unknown_fields = true }) catch continue;
            var tag = t;
            tag.chips = try chipsOf(arena, t);
            try tags.append(arena, tag);
            try offsets.append(arena, total_ms);
        } else if (std.mem.startsWith(u8, line, "#EXTINF:")) {
            const rest = line["#EXTINF:".len..];
            const sec = std.fmt.parseFloat(f64, rest[0 .. std.mem.indexOfScalar(u8, rest, ',') orelse rest.len]) catch continue;
            total_ms += @intFromFloat(@round(sec * 1000));
        } else if (std.mem.startsWith(u8, line, "#EXT-X-DATERANGE:")) {
            var it = Attrs{ .body = line["#EXT-X-DATERANGE:".len..] };
            var id: ?[]const u8 = null;
            var start: ?i64 = null;
            var seconds: ?f64 = null;
            var title: []const u8 = "";
            var artist: []const u8 = "";
            while (it.next()) |a| {
                if (std.mem.eql(u8, a.key, "ID")) id = a.value;
                if (std.mem.eql(u8, a.key, "START-DATE")) start = parseDate(a.value);
                if (std.mem.eql(u8, a.key, "DURATION")) seconds = std.fmt.parseFloat(f64, a.value) catch null;
                if (std.mem.eql(u8, a.key, "X-TITLE")) title = a.value;
                if (std.mem.eql(u8, a.key, "X-ARTIST")) artist = a.value;
            }
            if (id == null or start == null or seconds == null) continue;
            const song = Song{ .title = title, .artist = artist, .start_ms = start.?, .duration_ms = @intFromFloat(@round(seconds.? * 1000)) };
            for (ids.items, 0..) |known, i| {
                if (std.mem.eql(u8, known, id.?)) {
                    songs.items[i] = song;
                    break;
                }
            } else {
                try ids.append(arena, id.?);
                try songs.append(arena, song);
            }
        }
    }
    tl.songs = try songs.toOwnedSlice(arena);
    if (tl.first_segment_ms) |f| {
        tl.edge_ms = f + total_ms;
        for (tags.items, offsets.items) |*t, o| t.at_ms = f + o;
    }
    tl.tags = try tags.toOwnedSlice(arena);
    return tl;
}

pub const SeenTag = struct {
    tag: Tag,
    fn free(self: SeenTag, gpa: Allocator) void {
        gpa.free(self.tag.title);
        gpa.free(self.tag.artist);
        for (self.tag.genres) |g| gpa.free(g);
        gpa.free(self.tag.genres);
        for (self.tag.labels) |g| gpa.free(g);
        gpa.free(self.tag.labels);
        for (self.tag.chips) |c| gpa.free(c.name);
        gpa.free(self.tag.chips);
    }
};

fn dupeAll(gpa: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, list.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |x| gpa.free(x);
        gpa.free(out);
    }
    for (list) |x| {
        out[n] = try gpa.dupe(u8, x);
        n += 1;
    }
    return out;
}

fn dupeChips(gpa: Allocator, list: []const models.CloudTag) ![]const models.CloudTag {
    const out = try gpa.alloc(models.CloudTag, list.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |c| gpa.free(c.name);
        gpa.free(out);
    }
    for (list) |c| {
        out[n] = .{ .name = try gpa.dupe(u8, c.name), .color = c.color, .font_color = c.font_color };
        n += 1;
    }
    return out;
}

pub fn freeTags(gpa: Allocator, seen: *std.ArrayList(SeenTag)) void {
    for (seen.items) |t| t.free(gpa);
    seen.deinit(gpa);
}

/// Tags seen so far stay after they leave the playlist.
pub fn rememberTags(gpa: Allocator, seen: *std.ArrayList(SeenTag), tl: Timeline) !void {
    for (tl.tags) |t| {
        if (t.at_ms == 0) continue;
        for (seen.items) |k| if (k.tag.at_ms == t.at_ms) break else {} else {
            const title = try gpa.dupe(u8, t.title);
            errdefer gpa.free(title);
            const artist = try gpa.dupe(u8, t.artist);
            errdefer gpa.free(artist);
            const genres = try dupeAll(gpa, t.genres);
            errdefer gpa.free(genres);
            const labels = try dupeAll(gpa, t.labels);
            errdefer gpa.free(labels);
            const chips = try dupeChips(gpa, t.chips);
            errdefer gpa.free(chips);
            try seen.append(gpa, .{ .tag = .{ .title = title, .artist = artist, .genres = genres, .labels = labels, .at_ms = t.at_ms, .chips = chips } });
        }
    }
}

/// The tag of the song playing at `pos_ms`: the last one that started before it.
pub fn tagAt(seen: []const SeenTag, pos_ms: i64) ?Tag {
    var best: ?Tag = null;
    for (seen) |k| {
        if (k.tag.at_ms <= pos_ms and (best == null or k.tag.at_ms > best.?.at_ms)) best = k.tag;
    }
    return best;
}

/// Songs seen so far stay after their tag leaves the playlist; `seen` holds them.
pub fn remember(gpa: Allocator, seen: *std.ArrayList(Song), tl: Timeline) !void {
    for (tl.songs) |s| {
        for (seen.items) |*k| {
            if (k.start_ms == s.start_ms) {
                const title = try gpa.dupe(u8, s.title);
                errdefer gpa.free(title);
                const artist = try gpa.dupe(u8, s.artist);
                gpa.free(k.title);
                gpa.free(k.artist);
                k.* = .{ .title = title, .artist = artist, .start_ms = s.start_ms, .duration_ms = s.duration_ms };
                break;
            }
        } else try seen.append(gpa, .{
            .title = try gpa.dupe(u8, s.title),
            .artist = try gpa.dupe(u8, s.artist),
            .start_ms = s.start_ms,
            .duration_ms = s.duration_ms,
        });
    }
}

test "remember keeps songs and updates them" {
    const gpa = std.testing.allocator;
    var seen: std.ArrayList(Song) = .empty;
    defer {
        for (seen.items) |s| {
            gpa.free(s.title);
            gpa.free(s.artist);
        }
        seen.deinit(gpa);
    }
    const one = [_]Song{.{ .title = "A", .artist = "x", .start_ms = 0, .duration_ms = 10 }};
    try remember(gpa, &seen, .{ .songs = &one });
    const two = [_]Song{.{ .title = "A2", .artist = "x", .start_ms = 0, .duration_ms = 20 }};
    try remember(gpa, &seen, .{ .songs = &two });
    try remember(gpa, &seen, .{});
    try std.testing.expectEqual(@as(usize, 1), seen.items.len);
    try std.testing.expectEqualStrings("A2", seen.items[0].title);
}

test "dates" {
    try std.testing.expectEqual(@as(?i64, 0), parseDate("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_250), parseDate("2023-11-14T22:13:20.250Z"));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_000), parseDate("2023-11-15T00:13:20+02:00"));
    try std.testing.expectEqual(@as(?i64, null), parseDate("yesterday"));
}

test "a party playlist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\#EXTM3U
        \\#EXT-X-CUSTOM-PARTY:{"startDate":"2023-11-14T22:13:20Z","status":"warming_up"}
        \\#EXT-X-PROGRAM-DATE-TIME:2023-11-14T22:13:20.000Z
        \\#EXT-X-DATERANGE:ID="s1",START-DATE="2023-11-14T22:13:20.000Z",DURATION=180.5,X-TITLE="Hey, you",X-ARTIST="A"
        \\#EXT-X-DATERANGE:ID="s2",START-DATE="2023-11-14T22:16:20.500Z",DURATION=100,X-TITLE="Two",X-ARTIST="B"
        \\#EXT-X-DATERANGE:ID="s2",START-DATE="2023-11-14T22:16:20.500Z",DURATION=120,X-TITLE="Two",X-ARTIST="B"
        \\#EXT-X-DATERANGE:ID="bad",DURATION=3
        \\#EXT-X-CUSTOM-SONG:{"title":"Hey, you","artist":"A","slugName":"s","genres":["Rock","Pop"]}
        \\#EXTINF:6.5,
        \\a.ts
        \\#EXT-X-CUSTOM-SONG:{"title":"Two","labels":["Indie"]}
        \\#EXTINF:6,
        \\b.ts
    ;
    const tl = try parse(a, text);
    try std.testing.expect(tl.status == .warming_up);
    try std.testing.expect(!tl.ended);
    try std.testing.expectEqual(@as(usize, 2), tl.songs.len);
    try std.testing.expectEqualStrings("Hey, you", tl.songs[0].title);
    try std.testing.expectEqual(@as(i64, 120_000), tl.songs[1].duration_ms);
    const t0 = tl.start_ms.?;
    try std.testing.expectEqual(t0, tl.first_segment_ms.?);
    try std.testing.expectEqual(t0 + 12_500, tl.edge_ms.?);
    try std.testing.expectEqualStrings("Two", tl.songAt(t0 + 200_000).?.title);
    try std.testing.expect(tl.songAt(t0 + 400_000) == null);
    try std.testing.expectEqual(@as(usize, 2), tl.tags.len);
    try std.testing.expectEqualStrings("Pop", tl.tags[0].genres[1]);
    try std.testing.expectEqual(@as(usize, 0), tl.tags[0].labels.len);
    try std.testing.expectEqual(t0, tl.tags[0].at_ms);
    try std.testing.expectEqual(t0 + 6500, tl.tags[1].at_ms);
    var seen: std.ArrayList(SeenTag) = .empty;
    defer freeTags(std.testing.allocator, &seen);
    try rememberTags(std.testing.allocator, &seen, tl);
    try rememberTags(std.testing.allocator, &seen, tl);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);
    try std.testing.expectEqualStrings("Indie", tagAt(seen.items, t0 + 7000).?.labels[0]);
    try std.testing.expectEqualStrings("Rock", tagAt(seen.items, t0 + 1000).?.genres[0]);
    try std.testing.expect((try parse(a, "#EXTM3U\n#EXT-X-ENDLIST\n")).ended);
    try std.testing.expect((try parse(a, "#EXTM3U\n")).status == .running);
    try std.testing.expectEqual(@as(?i64, null), tl.duration_ms);
    const long = try parse(a, "#EXT-X-CUSTOM-PARTY:{\"startDate\":null,\"durationSec\":3600,\"status\":\"running\"}\n");
    try std.testing.expectEqual(@as(?i64, 3_600_000), long.duration_ms);
    const none = try parse(a, "#EXT-X-CUSTOM-PARTY:{\"startDate\":null,\"durationSec\":null,\"status\":\"warming_up\"}\n");
    try std.testing.expect(none.duration_ms == null and none.status == .warming_up);
}

test "a song's labels keep their colours, with tempo, key and mood after them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body =
        \\#EXTM3U
        \\#EXT-X-PROGRAM-DATE-TIME:2026-12-31T21:00:00Z
        \\#EXT-X-CUSTOM-SONG:{"title":"A","genres":["pop"],"labels":["english"],"genreTags":[{"identifier":"pop","color":"#FFEE00","fontColor":"#000000"}],"analysis":{"bpm":71.99,"key":"C","scale":"minor","top_genres":[{"genre":"Funk / Soul---Soul"}],"moods":{"sad":0.5,"relaxed":0.9}}}
        \\#EXTINF:2.0,
        \\seg_0.ts
    ;
    const tl = try parse(arena.allocator(), body);
    const chips = tl.tags[0].chips;
    try std.testing.expectEqual(@as(usize, 5), chips.len);
    try std.testing.expectEqual(models.Rgba{ .r = 255, .g = 0xEE, .b = 0, .a = 255 }, chips[0].color.?);
    try std.testing.expectEqualStrings("english", chips[1].name);
    try std.testing.expectEqualStrings("72 bpm", chips[2].name);
    try std.testing.expectEqualStrings("c minor · 5a", chips[3].name);
    try std.testing.expectEqualStrings("relaxed", chips[4].name);
    var seen: std.ArrayList(SeenTag) = .empty;
    defer freeTags(std.testing.allocator, &seen);
    try rememberTags(std.testing.allocator, &seen, tl);
    try std.testing.expectEqual(@as(usize, 5), seen.items[0].tag.chips.len);
}
