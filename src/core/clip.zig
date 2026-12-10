const std = @import("std");
const Io = std.Io;
const c = @import("c.zig");
const pcm = @import("pcm.zig");

pub fn decodeToRaw(gpa: std.mem.Allocator, io: Io, in_path: []const u8, out_path: []const u8) !u64 {
    const z = try gpa.dupeSentinel(u8, in_path, 0);
    defer gpa.free(z);
    var dec: ?*c.Dec = null;
    if (c.pq_dec_open(z.ptr, &dec) != 0) return error.DecodeFailed;
    defer c.pq_dec_close(dec.?);
    const w = try Io.Dir.cwd().createFile(io, out_path, .{ .truncate = true });
    defer w.close(io);
    const chunk = 16384;
    const buf = try gpa.alloc(i16, chunk * 2);
    defer gpa.free(buf);
    var off: u64 = 0;
    while (true) {
        var got: u32 = 0;
        if (c.pq_dec_read(dec.?, buf.ptr, chunk, &got) != 0) return error.DecodeFailed;
        if (got == 0) break;
        try w.writePositionalAll(io, std.mem.sliceAsBytes(buf[0 .. got * 2]), off * pcm.frame_bytes);
        off += got;
    }
    if (off == 0) return error.DecodeFailed;
    return off;
}
