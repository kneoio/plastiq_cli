const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const PcmSource = @import("pcm_store.zig").PcmSource;

/// A finished source of `frames` frames of a sine-like signal, backed by a temp file.
pub fn makeSource(gpa: Allocator, io: Io, name: []const u8, frames: u64, freq_div: u64) !*PcmSource {
    const s = try gpa.create(PcmSource);
    s.* = .{ .gpa = gpa, .io = io, .id = try gpa.dupe(u8, name), .in_path = try gpa.dupe(u8, name), .final_path = try gpa.dupe(u8, name), .part_path = try gpa.dupe(u8, name) };
    const path = try std.fmt.allocPrint(gpa, "/tmp/pq-tu-{s}-{d}.pcm", .{ name, frames });
    defer gpa.free(path);
    const f = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true });
    const data = try gpa.alloc(i16, frames * 2);
    defer gpa.free(data);
    for (0..frames) |i| {
        const ph = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(freq_div));
        const v: i16 = @intFromFloat(@sin(ph) * 8000);
        data[i * 2] = v;
        data[i * 2 + 1] = v;
    }
    try f.writePositionalAll(io, std.mem.sliceAsBytes(data), 0);
    s.reader = f;
    s.ready.store(frames, .release);
    s.total.store(frames, .release);
    s.done.store(true, .release);
    Io.Dir.cwd().deleteFile(io, path) catch {};
    return s;
}

pub fn freeSource(s: *PcmSource) void {
    if (s.reader) |f| f.close(s.io);
    s.gpa.free(s.id);
    s.gpa.free(s.in_path);
    s.gpa.free(s.final_path);
    s.gpa.free(s.part_path);
    s.gpa.destroy(s);
}
