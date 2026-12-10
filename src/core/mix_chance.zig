const std = @import("std");
const Allocator = std.mem.Allocator;
const MixLog = @import("mix_log.zig").MixLog;

pub const default_chance: f64 = 0.7;

/// Whether one song is mixed into the next: not all are, so the music gets a
/// rest from mixing now and then. Drawn once for a pair.
pub const MixChance = struct {
    gpa: Allocator,
    value: f64 = default_chance,
    rng: std.Random.DefaultPrng,
    drawn: std.StringHashMapUnmanaged(f64) = .empty,
    log: ?*MixLog = null,

    pub fn init(gpa: Allocator, seed: u64) MixChance {
        return .{ .gpa = gpa, .rng = std.Random.DefaultPrng.init(seed) };
    }

    pub fn deinit(self: *MixChance) void {
        self.clear();
        self.drawn.deinit(self.gpa);
    }

    pub fn allows(self: *MixChance, a_id: []const u8, a_title: []const u8, c_id: []const u8, c_title: []const u8) bool {
        var kbuf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}__{s}", .{ a_id, c_id }) catch return true;
        if (self.drawn.get(key)) |known| return known < self.value;
        const d = self.rng.random().float(f64);
        const owned = self.gpa.dupe(u8, key) catch return d < self.value;
        self.drawn.put(self.gpa, owned, d) catch {
            self.gpa.free(owned);
            return d < self.value;
        };
        if (d >= self.value) {
            if (self.log) |l| l.add("No mix this time ({d}% are mixed): \"{s}\" -> \"{s}\"", .{ @as(i64, @intFromFloat(@round(self.value * 100))), a_title, c_title });
        }
        return d < self.value;
    }

    /// The song is over: the next time it plays it is drawn again.
    pub fn forgetFrom(self: *MixChance, id: []const u8) void {
        var prefix_buf: [260]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{s}__", .{id}) catch return;
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.gpa);
        var it = self.drawn.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, prefix)) doomed.append(self.gpa, k.*) catch return;
        }
        for (doomed.items) |k| {
            _ = self.drawn.remove(k);
            self.gpa.free(k);
        }
    }

    pub fn clear(self: *MixChance) void {
        var it = self.drawn.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.drawn.clearRetainingCapacity();
    }
};

fn mixed(c: *MixChance, n: usize) !usize {
    var count: usize = 0;
    var abuf: [32]u8 = undefined;
    var bbuf: [32]u8 = undefined;
    for (0..n) |i| {
        const a = try std.fmt.bufPrint(&abuf, "a{d}", .{i});
        const b = try std.fmt.bufPrint(&bbuf, "b{d}", .{i});
        if (c.allows(a, a, b, b)) count += 1;
    }
    return count;
}

test "is 70% by default" {
    var c = MixChance.init(std.testing.allocator, 1);
    defer c.deinit();
    try std.testing.expectEqual(@as(f64, 0.7), c.value);
    const n = try mixed(&c, 5000);
    try std.testing.expectApproxEqAbs(0.7, @as(f64, @floatFromInt(n)) / 5000.0, 0.03);
}

test "0 mixes nothing, 1 mixes everything" {
    var c = MixChance.init(std.testing.allocator, 1);
    defer c.deinit();
    c.value = 0;
    try std.testing.expectEqual(@as(usize, 0), try mixed(&c, 500));
    var d = MixChance.init(std.testing.allocator, 1);
    defer d.deinit();
    d.value = 1;
    try std.testing.expectEqual(@as(usize, 500), try mixed(&d, 500));
}

test "is drawn once for a pair and a higher value only adds mixes" {
    var c = MixChance.init(std.testing.allocator, 2);
    defer c.deinit();
    c.value = 0.3;
    var few: [100]bool = undefined;
    var buf: [16]u8 = undefined;
    for (0..100) |i| {
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        few[i] = c.allows(id, id, "x", "x");
    }
    c.value = 0.8;
    var many_count: usize = 0;
    var few_count: usize = 0;
    for (0..100) |i| {
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        const m = c.allows(id, id, "x", "x");
        if (few[i]) {
            few_count += 1;
            try std.testing.expect(m);
        }
        if (m) many_count += 1;
    }
    try std.testing.expect(many_count > few_count);
    c.value = 0.3;
    for (0..100) |i| {
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try std.testing.expectEqual(few[i], c.allows(id, id, "x", "x"));
    }
}

test "is drawn again once the song is over" {
    var c = MixChance.init(std.testing.allocator, 3);
    defer c.deinit();
    c.value = 0.5;
    var seen_true = false;
    var seen_false = false;
    for (0..40) |_| {
        if (c.allows("a", "a", "b", "b")) seen_true = true else seen_false = true;
        c.forgetFrom("a");
    }
    try std.testing.expect(seen_true and seen_false);
    const other = c.allows("ab", "ab", "b", "b");
    c.forgetFrom("a");
    try std.testing.expectEqual(other, c.allows("ab", "ab", "b", "b"));
}

test "a pair that is not mixed is logged once" {
    const io = std.testing.io;
    var log = try MixLog.init(std.testing.allocator, io, null);
    defer log.deinit();
    var c = MixChance.init(std.testing.allocator, 1);
    defer c.deinit();
    c.log = &log;
    c.value = 0;
    _ = c.allows("a", "A", "b", "B");
    _ = c.allows("a", "A", "b", "B");
    try std.testing.expectEqual(@as(usize, 1), log.lines.items.len);
    try std.testing.expect(std.mem.indexOf(u8, log.lines.items[0], "No mix this time (0% are mixed): \"A\" -> \"B\"") != null);
}
