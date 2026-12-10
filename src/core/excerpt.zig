const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c.zig");
const pcm = @import("pcm.zig");
const PcmSource = @import("pcm_store.zig").PcmSource;

pub const excerpt_seconds: u64 = 40;
pub const bitrate: c_int = 192_000;

pub const Excerpt = struct {
    path: []u8,
    offset_s: u64,
    temporary: bool,

    pub fn dispose(self: *Excerpt, gpa: Allocator, io: Io) void {
        if (self.temporary) Io.Dir.cwd().deleteFile(io, self.path) catch {};
        gpa.free(self.path);
    }
};

/// Whole second where the tail excerpt starts: the last 40 s of the song.
pub fn tailStart(samples: u64) u64 {
    const secs = @as(f64, @floatFromInt(samples)) / @as(f64, pcm.rate) - @as(f64, excerpt_seconds);
    const v = @ceil(secs);
    return if (v <= 0) 0 else @intFromFloat(v);
}

/// Cuts from the same decoded samples that are played, at a whole second, so
/// the server's times mean exactly the same place in the song.
pub fn cut(gpa: Allocator, io: Io, source: *PcmSource, dir: []const u8, id: []const u8, side: enum { tail, head }) !Excerpt {
    const total = source.totalFrames() orelse return error.SongNotDecoded;
    const start_s: u64 = switch (side) {
        .tail => tailStart(total),
        .head => 0,
    };
    try Io.Dir.cwd().createDirPath(io, dir);
    const name = try std.fmt.allocPrint(gpa, "{s}_{s}.ogg", .{ id, @tagName(side) });
    defer gpa.free(name);
    const out = try std.fs.path.join(gpa, &.{ dir, name });
    errdefer gpa.free(out);
    const out_z = try gpa.dupeSentinel(u8, out, 0);
    defer gpa.free(out_z);
    var enc: ?*c.Enc = null;
    if (c.pq_enc_open(out_z.ptr, bitrate, &enc) != 0) return error.EncoderFailed;
    var closed = false;
    defer if (!closed) {
        _ = c.pq_enc_close(enc.?);
        Io.Dir.cwd().deleteFile(io, out) catch {};
    };
    const chunk = 16384;
    const buf = try gpa.alloc(i16, chunk * 2);
    defer gpa.free(buf);
    var from = start_s * pcm.rate;
    const end = @min(total, from + excerpt_seconds * pcm.rate);
    while (from < end) {
        const want: usize = @intCast(@min(@as(u64, chunk), end - from));
        const n = source.readFrames(buf[0 .. want * 2], from);
        if (n == 0) return error.SongTooShort;
        if (c.pq_enc_write(enc.?, buf.ptr, @intCast(n)) != 0) return error.EncoderFailed;
        from += n;
    }
    closed = true;
    if (c.pq_enc_close(enc.?) != 0) {
        Io.Dir.cwd().deleteFile(io, out) catch {};
        return error.EncoderFailed;
    }
    return .{ .path = out, .offset_s = start_s, .temporary = true };
}

const tu = @import("test_util.zig");

test "tail starts at a whole second, 40 s before the end" {
    try std.testing.expectEqual(@as(u64, 0), tailStart(10 * pcm.rate));
    try std.testing.expectEqual(@as(u64, 0), tailStart(40 * pcm.rate));
    try std.testing.expectEqual(@as(u64, 1), tailStart(40 * pcm.rate + 1));
    try std.testing.expectEqual(@as(u64, 160), tailStart(200 * pcm.rate));
    try std.testing.expectEqual(@as(u64, 161), tailStart(200 * pcm.rate + 5000));
}

test "an excerpt is Ogg Opus that decodes back to about 40 s" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const dir = "/tmp/pq-excerpt-test";
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const src = try tu.makeSource(gpa, io, "ex", 45 * pcm.rate + 100, 7);
    defer tu.freeSource(src);
    var tail = try cut(gpa, io, src, dir, "song", .tail);
    defer tail.dispose(gpa, io);
    try std.testing.expectEqual(@as(u64, 6), tail.offset_s);
    var head = try cut(gpa, io, src, dir, "song", .head);
    defer head.dispose(gpa, io);
    try std.testing.expectEqual(@as(u64, 0), head.offset_s);
    const wants = [_]i64{ 39 * pcm.rate + 100, 40 * pcm.rate };
    for ([_][]const u8{ tail.path, head.path }, wants) |p, want| {
        const z = try gpa.dupeSentinel(u8, p, 0);
        defer gpa.free(z);
        const frames = c.pq_probe_frames(z.ptr);
        try std.testing.expect(@abs(frames - want) < 200);
    }
    const path = try gpa.dupe(u8, tail.path);
    defer gpa.free(path);
    var t2 = tail;
    tail = .{ .path = try gpa.dupe(u8, "/nonexistent"), .offset_s = 0, .temporary = false };
    t2.dispose(gpa, io);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}
