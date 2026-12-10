const std = @import("std");

pub const Global = struct {
    json: bool = false,
    verbose: bool = false,
};

pub const Parsed = struct {
    global: Global,
    rest: []const []const u8,
};

pub fn parse(gpa: std.mem.Allocator, argv: []const []const u8) !Parsed {
    var g = Global{};
    var rest: std.ArrayList([]const u8) = .empty;
    errdefer rest.deinit(gpa);
    for (argv) |a| {
        if (std.mem.eql(u8, a, "--json")) {
            g.json = true;
        } else if (std.mem.eql(u8, a, "-v")) {
            g.verbose = true;
        } else try rest.append(gpa, a);
    }
    return .{ .global = g, .rest = try rest.toOwnedSlice(gpa) };
}

test "global flags are extracted anywhere" {
    const gpa = std.testing.allocator;
    const p = try parse(gpa, &.{ "config", "--json", "show", "-v" });
    defer gpa.free(p.rest);
    try std.testing.expect(p.global.json and p.global.verbose);
    try std.testing.expectEqual(@as(usize, 2), p.rest.len);
    try std.testing.expectEqualStrings("show", p.rest[1]);
}
