const std = @import("std");

pub fn trackIdOf(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var hash: u32 = 0x811c9dc5;
    var units: usize = 0;
    var it = std.unicode.Wtf8View.initUnchecked(name).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            const hi: u32 = 0xD800 + (v >> 10);
            const lo: u32 = 0xDC00 + (v & 0x3FF);
            hash = (hash ^ hi) *% 0x01000193;
            hash = (hash ^ lo) *% 0x01000193;
            units += 2;
        } else {
            hash = (hash ^ cp) *% 0x01000193;
            units += 1;
        }
    }
    return std.fmt.allocPrint(gpa, "{x:0>8}_{d}", .{ hash, units });
}

test "trackIdOf matches the Dart function" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "", "811c9dc5_0" },
        .{ "a", "e40c292c_1" },
        .{ "/music/a.mp3", "ac363a15_12" },
        .{ "/музика/Привіт 🎵.flac", "99ac26c7_22" },
        .{ "hero", "1b3b5c59_4" },
    };
    for (cases) |c| {
        const id = try trackIdOf(gpa, c[0]);
        defer gpa.free(id);
        try std.testing.expectEqualStrings(c[1], id);
    }
}
