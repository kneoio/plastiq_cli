const std = @import("std");

pub const rate: u32 = 44100;
pub const frame_bytes: usize = 4;

pub fn samplesOf(us: i64) u64 {
    const v: f64 = @as(f64, @floatFromInt(us)) * @as(f64, rate) / 1_000_000.0;
    const r = @round(v);
    return if (r <= 0) 0 else @intFromFloat(r);
}

pub fn durationOf(samples: u64) i64 {
    const v: f64 = @as(f64, @floatFromInt(samples)) * 1_000_000.0 / @as(f64, rate);
    return @intFromFloat(@round(v));
}

pub fn secondsToFrames(s: f64) u64 {
    return samplesOf(@intFromFloat(@round(s * 1_000_000.0)));
}

pub fn framesToSeconds(frames: u64) f64 {
    return @as(f64, @floatFromInt(frames)) / @as(f64, rate);
}

pub const wav_header_len = 44;

pub fn wavHeader(samples: u64) [wav_header_len]u8 {
    const data: u32 = @intCast(samples * frame_bytes);
    var b: [wav_header_len]u8 = undefined;
    @memcpy(b[0..4], "RIFF");
    std.mem.writeInt(u32, b[4..8], 36 + data, .little);
    @memcpy(b[8..12], "WAVE");
    @memcpy(b[12..16], "fmt ");
    std.mem.writeInt(u32, b[16..20], 16, .little);
    std.mem.writeInt(u16, b[20..22], 1, .little);
    std.mem.writeInt(u16, b[22..24], 2, .little);
    std.mem.writeInt(u32, b[24..28], rate, .little);
    std.mem.writeInt(u32, b[28..32], rate * frame_bytes, .little);
    std.mem.writeInt(u16, b[32..34], frame_bytes, .little);
    std.mem.writeInt(u16, b[34..36], 16, .little);
    @memcpy(b[36..40], "data");
    std.mem.writeInt(u32, b[40..44], data, .little);
    return b;
}

/// Reads interleaved samples; parts outside the file are silence.
pub fn readPcm(io: std.Io, path: []const u8, from: i64, out: []i16) !void {
    @memset(out, 0);
    const count: i64 = @intCast(out.len / 2);
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const length: i64 = @intCast((try f.length(io)) / frame_bytes);
    const a = @max(from, 0);
    const b = @min(from + count, length);
    if (b <= a) return;
    const at: usize = @intCast(a - from);
    const dst = std.mem.sliceAsBytes(out[at * 2 .. at * 2 + @as(usize, @intCast(b - a)) * 2]);
    const n = try f.readPositionalAll(io, dst, @as(u64, @intCast(a)) * frame_bytes);
    if (n != dst.len) return error.ShortRead;
}

pub fn writeWavFile(io: std.Io, path: []const u8, samples: []const i16) !void {
    const part_buf = try std.heap.page_allocator.alloc(u8, path.len + 5);
    defer std.heap.page_allocator.free(part_buf);
    const part = std.fmt.bufPrint(part_buf, "{s}.part", .{path}) catch unreachable;
    {
        const f = try std.Io.Dir.cwd().createFile(io, part, .{});
        defer f.close(io);
        const header = wavHeader(samples.len / 2);
        try f.writeStreamingAll(io, &header);
        try f.writeStreamingAll(io, std.mem.sliceAsBytes(samples));
    }
    try std.Io.Dir.rename(.cwd(), part, .cwd(), path, io);
}

pub const max_wav_frames: u64 = (std.math.maxInt(u32) - 36) / frame_bytes;

test "samplesOf and durationOf round like the app" {
    try std.testing.expectEqual(@as(u64, 44100), samplesOf(1_000_000));
    try std.testing.expectEqual(@as(u64, 22050), samplesOf(500_000));
    try std.testing.expectEqual(@as(u64, 0), samplesOf(0));
    try std.testing.expectEqual(@as(i64, 1_000_000), durationOf(44100));
    try std.testing.expectEqual(@as(i64, 23), durationOf(1));
    for ([_]u64{ 0, 1, 441, 44100, 1234567, 44100 * 300 + 17 }) |n| {
        try std.testing.expectEqual(n, samplesOf(durationOf(n)));
    }
}

test "wav header" {
    const h = wavHeader(100);
    try std.testing.expectEqualStrings("RIFF", h[0..4]);
    try std.testing.expectEqual(@as(u32, 436), std.mem.readInt(u32, h[4..8], .little));
    try std.testing.expectEqual(@as(u32, 400), std.mem.readInt(u32, h[40..44], .little));
    try std.testing.expectEqual(@as(u32, 44100), std.mem.readInt(u32, h[24..28], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, h[22..24], .little));
}
