const std = @import("std");
const models = @import("models.zig");

pub const Tempo = models.Tempo;

pub const SongFilter = struct {
    tempos: []const Tempo = &.{},
    moods: []const []const u8 = &.{},
    genres: []const []const u8 = &.{},

    pub fn isEmpty(self: SongFilter) bool {
        return self.tempos.len == 0 and self.moods.len == 0 and self.genres.len == 0;
    }

    /// Songs nothing is known about only pass when nothing is asked for.
    pub fn matches(self: SongFilter, info: ?models.SongInfo) bool {
        if (self.isEmpty()) return true;
        const i = info orelse return false;
        if (self.tempos.len > 0 and std.mem.indexOfScalar(Tempo, self.tempos, i.tempo()) == null) return false;
        if (self.moods.len > 0) {
            const m = i.mood orelse return false;
            if (!contains(self.moods, m)) return false;
        }
        if (self.genres.len > 0) {
            if (!contains(self.genres, i.genre) and !contains(self.genres, i.style)) return false;
        }
        return true;
    }
};

fn contains(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, v)) return true;
    return false;
}

fn s(bpm: f64, genre: []const u8, style: []const u8, mood: ?[]const u8) models.SongInfo {
    return .{ .bpm = bpm, .key = "A", .scale = "minor", .camelot = "8A", .genre = genre, .style = style, .mood = mood };
}

test "tempo follows the rounded number on the label" {
    try std.testing.expectEqual(Tempo.slow, s(99.4, "Rock", "Rock", null).tempo());
    try std.testing.expectEqual(Tempo.medium, s(99.5, "", "", null).tempo());
    try std.testing.expectEqual(Tempo.fast, s(119.6, "", "", null).tempo());
}

test "no filter lets everything through, a filter only known songs" {
    try std.testing.expect((SongFilter{}).matches(null));
    try std.testing.expect(!(SongFilter{ .tempos = &.{.fast} }).matches(null));
    try std.testing.expect(!(SongFilter{ .moods = &.{"party"} }).matches(s(99.4, "Rock", "Rock", null)));
}

test "labels of a kind are alternatives, kinds narrow down" {
    const house = s(128, "Electronic", "House", "party");
    const deep = s(119.6, "Electronic", "Deep House", "relaxed");
    const rock = s(99.4, "Rock", "Rock", null);
    const f = SongFilter{ .tempos = &.{.fast}, .moods = &.{ "party", "relaxed" } };
    try std.testing.expect(f.matches(house) and f.matches(deep) and !f.matches(rock));
    const g = SongFilter{ .tempos = &.{.fast}, .moods = &.{ "party", "relaxed" }, .genres = &.{"Deep House"} };
    try std.testing.expect(!g.matches(house) and g.matches(deep));
    try std.testing.expect((SongFilter{ .genres = &.{"Electronic"} }).matches(house));
}
