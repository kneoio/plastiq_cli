const std = @import("std");
const Allocator = std.mem.Allocator;
const pcm = @import("pcm.zig");

pub const min_head: u64 = pcm.rate;

pub const Transition = struct {
    a_start: u64,
    duration: u64,
    c_resume: u64,
};

pub const Segment = struct {
    track_index: usize,
    start: u64,
    end: ?u64,
    clip: ?Transition = null,
    to_index: ?usize = null,

    pub fn isClip(self: Segment) bool {
        return self.clip != null;
    }
};

/// `order` lists queue indexes in play order, the first one being where playback is.
pub fn planSegments(
    gpa: Allocator,
    order: []const usize,
    from_pos: u64,
    ctx: anytype,
    comptime transitionFor: fn (@TypeOf(ctx), usize, usize) ?Transition,
) ![]Segment {
    var out: std.ArrayList(Segment) = .empty;
    errdefer out.deinit(gpa);
    var cursor = from_pos;
    for (order, 0..) |i, k| {
        const next: ?usize = if (k + 1 < order.len) order[k + 1] else null;
        const tr: ?Transition = if (next) |n| transitionFor(ctx, i, n) else null;
        if (tr) |t| {
            if (cursor + min_head <= t.a_start) {
                try out.append(gpa, .{ .track_index = i, .start = cursor, .end = t.a_start });
                try out.append(gpa, .{ .track_index = i, .start = 0, .end = null, .clip = t, .to_index = next });
                cursor = t.c_resume;
                continue;
            }
        }
        try out.append(gpa, .{ .track_index = i, .start = cursor, .end = null });
        cursor = 0;
    }
    return out.toOwnedSlice(gpa);
}

pub const TrackPosition = struct {
    track_index: usize,
    position: u64,
};

pub fn trackPositionOf(seg: Segment, position: u64, a_start: ?u64) TrackPosition {
    const clip = seg.clip orelse return .{ .track_index = seg.track_index, .position = seg.start + position };
    const half = clip.duration / 2;
    if (position < half) {
        return .{ .track_index = seg.track_index, .position = (a_start orelse clip.a_start) + position };
    }
    const remaining = clip.duration -| position;
    const resumed = clip.c_resume -| remaining;
    return .{ .track_index = seg.to_index.?, .position = resumed };
}

fn noMix(_: void, _: usize, _: usize) ?Transition {
    return null;
}

test "without transitions every song plays from the cursor to its end" {
    const gpa = std.testing.allocator;
    const segs = try planSegments(gpa, &.{ 2, 3, 4 }, 500, {}, noMix);
    defer gpa.free(segs);
    try std.testing.expectEqual(@as(usize, 3), segs.len);
    try std.testing.expectEqual(@as(u64, 500), segs[0].start);
    try std.testing.expectEqual(@as(u64, 0), segs[1].start);
    try std.testing.expect(segs[2].end == null);
    try std.testing.expectEqual(@as(usize, 4), segs[2].track_index);
}
