const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pcm = @import("pcm.zig");

/// How far the server's clip may be off the song, in samples. It is cut from
/// re-encoded excerpts with rounded times; in practice it is within 2.
pub const max_lag: i64 = 128;

/// The clip blends into the song's own samples over this long at both ends.
pub const edge: usize = 882;

const match_len: usize = 4096;

/// Below this the clip's edge does not look like the song at that place.
pub const min_match: f64 = 0.7;

pub const Request = struct {
    pcm_a: []const u8,
    pcm_c: []const u8,
    clip_pcm: []const u8,
    a_start: i64,
    c_resume: i64,
    out: []const u8,
};

pub const Result = struct {
    /// Song A plays up to here (exclusive), then the clip.
    a_start: i64,
    length: u64,
    /// Song C continues from here after the clip.
    c_resume: i64,
    lag_a: i64,
    lag_c: i64,
    match_a: f64,
    match_c: f64,
};

const Aligned = struct { lag: i64, score: f64 };

/// Fits a clip between two songs to the sample: finds where its first and last
/// samples really are in the songs and blends the edges into the songs' own
/// audio, so that A + clip + C has no seam.
pub fn stitch(gpa: Allocator, io: Io, r: Request) !Result {
    const f = try Io.Dir.cwd().openFile(io, r.clip_pcm, .{});
    const length: usize = @intCast((try f.length(io)) / pcm.frame_bytes);
    f.close(io);
    if (length < 2 * match_len) return error.ClipTooShort;
    const clip = try gpa.alloc(i16, length * 2);
    defer gpa.free(clip);
    try pcm.readPcm(io, r.clip_pcm, 0, clip);

    const span = match_len + 2 * @as(usize, @intCast(max_lag));
    const song = try gpa.alloc(i16, span * 2);
    defer gpa.free(song);

    try pcm.readPcm(io, r.pcm_a, r.a_start - max_lag, song);
    const al_a = alignClip(song, clip, 0);
    try pcm.readPcm(io, r.pcm_c, r.c_resume - @as(i64, match_len) - max_lag, song);
    const al_c = alignClip(song, clip, length - match_len);

    const a_start = r.a_start + al_a.lag;
    const c_resume = r.c_resume + al_c.lag;

    const edge_buf = try gpa.alloc(i16, edge * 2);
    defer gpa.free(edge_buf);
    if (al_a.score >= min_match) {
        try pcm.readPcm(io, r.pcm_a, a_start, edge_buf);
        blend(clip, 0, edge_buf, true);
    }
    if (al_c.score >= min_match) {
        try pcm.readPcm(io, r.pcm_c, c_resume - @as(i64, edge), edge_buf);
        blend(clip, length - edge, edge_buf, false);
    }
    try pcm.writeWavFile(io, r.out, clip);
    return .{
        .a_start = a_start,
        .length = length,
        .c_resume = c_resume,
        .lag_a = al_a.lag,
        .lag_c = al_c.lag,
        .match_a = al_a.score,
        .match_c = al_c.score,
    };
}

fn sq(v: i16) f64 {
    const x: i64 = v;
    return @floatFromInt(x * x);
}

fn mul(a: i16, b: i16) f64 {
    const x: i64 = a;
    const y: i64 = b;
    return @floatFromInt(x * y);
}

/// Shift of `song` against `clip[at..]` with the best correlation, and how
/// good it is. Silence matches anything: no shift, perfect.
fn alignClip(song: []const i16, clip: []const i16, at: usize) Aligned {
    var clip_power: f64 = 0;
    var song_power: f64 = 0;
    for (0..match_len * 2) |i| clip_power += sq(clip[at * 2 + i]);
    for (song) |s| song_power += sq(s);
    const quiet = 8.0 * 8.0;
    if (clip_power / @as(f64, match_len * 2) < quiet and song_power / @as(f64, @floatFromInt(song.len)) < quiet) {
        return .{ .lag = 0, .score = 1 };
    }
    var best: i64 = 0;
    var best_score: f64 = -1.0;
    const lags: usize = @intCast(2 * max_lag);
    for (0..lags + 1) |k| {
        var dot: f64 = 0;
        var power: f64 = 0;
        for (0..match_len * 2) |i| {
            const s = song[k * 2 + i];
            dot += mul(s, clip[at * 2 + i]);
            power += sq(s);
        }
        const score = dot / @sqrt(power * clip_power + 1);
        if (score > best_score) {
            best_score = score;
            best = @intCast(k);
        }
    }
    return if (best_score < min_match) .{ .lag = 0, .score = best_score } else .{ .lag = best - max_lag, .score = best_score };
}

fn blend(clip: []i16, at: usize, song: []const i16, song_first: bool) void {
    for (0..edge) |i| {
        // Zero slope at both ends, so the blend itself has no corners.
        const t = 0.5 - 0.5 * @cos(std.math.pi * (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, edge));
        const w = if (song_first) 1 - t else t;
        for (0..2) |ch| {
            const j = (at + i) * 2 + ch;
            const v = @round(@as(f64, @floatFromInt(song[i * 2 + ch])) * w + @as(f64, @floatFromInt(clip[j])) * (1 - w));
            clip[j] = @intFromFloat(std.math.clamp(v, -32768, 32767));
        }
    }
}

fn makeSong(gpa: Allocator, seed: u64, samples: usize) ![]i16 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const Tone = struct { f: f64, p: f64, a: f64 };
    var tones: [12]Tone = undefined;
    for (&tones) |*t| t.* = .{ .f = 60 + rnd.float(f64) * 4000, .p = rnd.float(f64) * 6, .a = 800 + rnd.float(f64) * 800 };
    const out = try gpa.alloc(i16, samples * 2);
    for (0..samples) |n| {
        var v: f64 = (rnd.float(f64) - 0.5) * 600;
        for (tones) |t| v += t.a * @sin(2 * std.math.pi * t.f * @as(f64, @floatFromInt(n)) / @as(f64, pcm.rate) + t.p);
        out[n * 2] = @intFromFloat(@round(v));
        out[n * 2 + 1] = @intFromFloat(@round(v * 0.8));
    }
    return out;
}

fn writeRaw(io: Io, path: []const u8, data: []const i16) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = std.mem.sliceAsBytes(data) });
}

fn stitchCase(shift_a: i64, shift_c: i64) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/pq-stitch-test";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const a = try makeSong(gpa, 1, 6 * pcm.rate);
    defer gpa.free(a);
    const c = try makeSong(gpa, 2, 5 * pcm.rate);
    defer gpa.free(c);
    const true_a: usize = 3 * pcm.rate + 123;
    const true_c: usize = 2 * pcm.rate + 77;
    const length: usize = 2 * pcm.rate;
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    const clip = try gpa.alloc(i16, length * 2);
    defer gpa.free(clip);
    for (0..length) |n| {
        const w = std.math.clamp((@as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(length)) - 0.25) / 0.5, 0.0, 1.0);
        for (0..2) |ch| {
            const v = @as(f64, @floatFromInt(a[(true_a + n) * 2 + ch])) * (1 - w) + @as(f64, @floatFromInt(c[(true_c - length + n) * 2 + ch])) * w;
            clip[n * 2 + ch] = @intFromFloat(@round(v * 0.99 + (rnd.float(f64) - 0.5) * 300));
        }
    }
    try writeRaw(io, dir ++ "/a.pcm", a);
    try writeRaw(io, dir ++ "/c.pcm", c);
    try writeRaw(io, dir ++ "/k.pcm", clip);
    const r = try stitch(gpa, io, .{
        .pcm_a = dir ++ "/a.pcm",
        .pcm_c = dir ++ "/c.pcm",
        .clip_pcm = dir ++ "/k.pcm",
        .a_start = @as(i64, @intCast(true_a)) - shift_a,
        .c_resume = @as(i64, @intCast(true_c)) - shift_c,
        .out = dir ++ "/k.wav",
    });
    try std.testing.expectEqual(@as(i64, @intCast(true_a)), r.a_start);
    try std.testing.expectEqual(@as(i64, @intCast(true_c)), r.c_resume);
    try std.testing.expectEqual(length, r.length);

    const wav = try Io.Dir.cwd().readFileAlloc(io, dir ++ "/k.wav", gpa, .limited(1 << 26));
    defer gpa.free(wav);
    try std.testing.expectEqual(44 + length * pcm.frame_bytes, wav.len);
    const fit = try gpa.alloc(i16, length * 2);
    defer gpa.free(fit);
    @memcpy(std.mem.sliceAsBytes(fit), wav[44..]);
    for (0..2) |ch| {
        try std.testing.expect(@abs(@as(i32, fit[ch]) - a[true_a * 2 + ch]) <= 2);
        const last = (length - 1) * 2 + ch;
        try std.testing.expect(@abs(@as(i32, fit[last]) - c[(true_c - 1) * 2 + ch]) <= 2);
    }
    var n: usize = edge;
    while (n < length - edge) : (n += 997) try std.testing.expectEqual(clip[n * 2], fit[n * 2]);
}

test "A + clip + C is one unbroken sound, server exact" {
    try stitchCase(0, 0);
}

test "A + clip + C is one unbroken sound, server off by 2/-1" {
    try stitchCase(2, -1);
}

test "A + clip + C is one unbroken sound, server off by -37/80" {
    try stitchCase(-37, 80);
}

test "a clip that is too short is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/pq-stitch-test2";
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const tiny: [100]i16 = @splat(0);
    try writeRaw(io, dir ++ "/k.pcm", &tiny);
    try writeRaw(io, dir ++ "/a.pcm", &tiny);
    try std.testing.expectError(error.ClipTooShort, stitch(gpa, io, .{ .pcm_a = dir ++ "/a.pcm", .pcm_c = dir ++ "/a.pcm", .clip_pcm = dir ++ "/k.pcm", .a_start = 0, .c_resume = 0, .out = dir ++ "/o.wav" }));
}

test "silence matches anything with no shift" {
    const song: [(match_len + 256) * 2]i16 = @splat(0);
    const clip: [match_len * 2]i16 = @splat(0);
    const r = alignClip(&song, &clip, 0);
    try std.testing.expectEqual(@as(i64, 0), r.lag);
    try std.testing.expectEqual(@as(f64, 1), r.score);
}
