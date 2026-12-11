const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c.zig");
const pcm = @import("pcm.zig");
const eq_mod = @import("eq.zig");
const PcmSource = @import("pcm_store.zig").PcmSource;

pub const Spec = struct {
    source: *PcmSource,
    start: u64 = 0,
    end: ?u64 = null,
    tag: u64,
};

pub const Audible = struct {
    tag: u64,
    frame: u64,
};

pub const Snapshot = struct {
    playing: bool,
    audible: ?Audible,
    last_taken: ?u64,
    ended: bool,
    buffering: bool,
    feeding: bool,
    feed_offset: u64,
};

const Mark = struct {
    pos: u64,
    tag: u64,
    frame: u64,
    len: u32,
};

const chunk_frames = 2048;

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    ring: []i16,
    cap: u64,
    r: u64 = 0,
    w: u64 = 0,
    marks: std.ArrayList(Mark) = .empty,
    cur: ?Spec = null,
    cur_off: u64 = 0,
    pending: std.ArrayList(Spec) = .empty,
    last_taken: ?u64 = null,
    gen: u64 = 0,
    playing: bool = false,
    underrun: bool = false,
    device: ?*c.Dev = null,
    thread: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),
    staging: []i16,
    peak_l: std.atomic.Value(u32) = .init(0),
    peak_r: std.atomic.Value(u32) = .init(0),
    volume_pct: std.atomic.Value(u32) = .init(100),
    eq: eq_mod.Eq = .{},

    pub fn init(gpa: Allocator, io: Io) !*Engine {
        const cap: u64 = pcm.rate;
        const self = try gpa.create(Engine);
        errdefer gpa.destroy(self);
        const ring = try gpa.alloc(i16, cap * 2);
        errdefer gpa.free(ring);
        const staging = try gpa.alloc(i16, chunk_frames * 2);
        self.* = .{ .gpa = gpa, .io = io, .ring = ring, .cap = cap, .staging = staging };
        return self;
    }

    pub fn deinit(self: *Engine) void {
        self.stopThread();
        if (self.device) |d| {
            _ = c.pq_dev_stop(d);
            c.pq_dev_close(d);
        }
        self.marks.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.gpa.free(self.ring);
        self.gpa.free(self.staging);
        self.gpa.destroy(self);
    }

    pub fn openDevice(self: *Engine, use_null: bool) !void {
        var dev: ?*c.Dev = null;
        if (c.pq_dev_open(audioCb, self, @intFromBool(use_null), &dev) != 0) return error.NoAudioDevice;
        self.device = dev;
        if (c.pq_dev_start(dev.?) != 0) return error.NoAudioDevice;
    }

    pub fn startThread(self: *Engine) !void {
        self.thread = try std.Thread.spawn(.{}, feeder, .{self});
    }

    fn stopThread(self: *Engine) void {
        self.quit.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn feeder(self: *Engine) void {
        while (!self.quit.load(.acquire)) {
            const filled = self.fill();
            if (!filled) self.io.sleep(.fromMilliseconds(4), .awake) catch {};
        }
    }

    fn audioCb(user: ?*anyopaque, out: [*]i16, frames: u32) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(user.?));
        self.pull(out[0 .. frames * 2]);
    }

    pub fn pull(self: *Engine, out: []i16) void {
        const frames: u64 = out.len / 2;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var n: u64 = 0;
        if (self.playing) {
            n = @min(frames, self.w - self.r);
            var i: u64 = 0;
            while (i < n) : (i += 1) {
                const p: usize = @intCast((self.r + i) % self.cap);
                out[i * 2] = self.ring[p * 2];
                out[i * 2 + 1] = self.ring[p * 2 + 1];
            }
            self.r += n;
            self.eq.process(out[0 .. n * 2]);
            const vol = self.volume_pct.load(.monotonic);
            if (vol < 100) {
                for (out[0 .. n * 2]) |*v| v.* = @intCast(@divTrunc(@as(i32, v.*) * @as(i32, @intCast(vol)), 100));
            }
            var pl: u32 = 0;
            var pr: u32 = 0;
            var k: usize = 0;
            while (k < n) : (k += 1) {
                pl = @max(pl, @abs(@as(i32, out[k * 2])));
                pr = @max(pr, @abs(@as(i32, out[k * 2 + 1])));
            }
            _ = self.peak_l.fetchMax(pl, .monotonic);
            _ = self.peak_r.fetchMax(pr, .monotonic);
            self.pruneMarks();
            self.underrun = n < frames and !self.exhaustedLocked();
        }
        @memset(out[n * 2 ..], 0);
    }

    fn pruneMarks(self: *Engine) void {
        var drop: usize = 0;
        while (drop < self.marks.items.len and self.marks.items[drop].pos + self.marks.items[drop].len <= self.r) drop += 1;
        if (drop > 1 or (drop == 1 and self.marks.items.len > 1)) {
            const keep = if (drop == self.marks.items.len) drop - 1 else drop;
            std.mem.copyForwards(Mark, self.marks.items[0..], self.marks.items[keep..]);
            self.marks.shrinkRetainingCapacity(self.marks.items.len - keep);
        }
    }

    fn exhaustedLocked(self: *Engine) bool {
        return self.cur == null and self.pending.items.len == 0;
    }

    pub fn playFrom(self: *Engine, specs: []const Spec, play: bool) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.gen += 1;
        self.r = 0;
        self.w = 0;
        self.marks.clearRetainingCapacity();
        self.cur = null;
        self.last_taken = null;
        self.pending.clearRetainingCapacity();
        try self.pending.appendSlice(self.gpa, specs);
        self.playing = play;
        self.underrun = false;
    }

    pub fn replaceAhead(self: *Engine, last_taken: ?u64, specs: []const Spec) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.last_taken != last_taken) return false;
        self.pending.clearRetainingCapacity();
        try self.pending.appendSlice(self.gpa, specs);
        return true;
    }

    pub fn retargetCurrent(self: *Engine, tag: u64, new_end: ?u64, specs: []const Spec) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var cur = self.cur orelse return false;
        if (cur.tag != tag) return false;
        if (new_end) |e| {
            if (self.cur_off > e) return false;
        } else if (cur.end) |old| {
            if (self.cur_off > old) return false;
        }
        cur.end = new_end;
        self.cur = cur;
        self.pending.clearRetainingCapacity();
        try self.pending.appendSlice(self.gpa, specs);
        return true;
    }

    pub fn setVolume(self: *Engine, pct: u32) void {
        self.volume_pct.store(@min(pct, 100), .monotonic);
    }

    pub fn volume(self: *Engine) u32 {
        return self.volume_pct.load(.monotonic);
    }

    pub fn setPlaying(self: *Engine, play: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.playing = play;
    }

    pub fn stop(self: *Engine) void {
        self.playFrom(&.{}, false) catch {};
    }

    pub fn snapshot(self: *Engine) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var aud: ?Audible = null;
        for (self.marks.items) |m| {
            if (self.r >= m.pos and self.r < m.pos + m.len) {
                aud = .{ .tag = m.tag, .frame = m.frame + (self.r - m.pos) };
                break;
            }
        }
        if (aud == null and self.marks.items.len > 0 and self.r == self.w) {
            const m = self.marks.items[self.marks.items.len - 1];
            aud = .{ .tag = m.tag, .frame = m.frame + m.len };
        }
        return .{
            .playing = self.playing,
            .audible = aud,
            .last_taken = self.last_taken,
            .ended = self.exhaustedLocked() and self.r == self.w,
            .buffering = self.underrun,
            .feeding = self.cur != null,
            .feed_offset = self.cur_off,
        };
    }

    /// One feeder step; returns true if it moved data.
    pub fn fill(self: *Engine) bool {
        var moved = false;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const free = self.cap - (self.w - self.r);
            if (free < chunk_frames) {
                self.mutex.unlock(self.io);
                return moved;
            }
            if (self.cur == null) {
                if (self.pending.items.len == 0) {
                    self.mutex.unlock(self.io);
                    return moved;
                }
                const s = self.pending.orderedRemove(0);
                self.cur = s;
                self.cur_off = s.start;
                self.last_taken = s.tag;
            }
            const spec = self.cur.?;
            const off = self.cur_off;
            const gen = self.gen;
            self.mutex.unlock(self.io);

            const src = spec.source;
            var limit: u64 = chunk_frames;
            var finished = false;
            if (spec.end) |e| {
                if (off >= e) finished = true else limit = @min(limit, e - off);
            }
            var n: usize = 0;
            if (!finished) {
                if (src.hasFailed()) {
                    finished = true;
                } else {
                    n = src.readFrames(self.staging[0 .. @as(usize, @intCast(limit)) * 2], off);
                    if (n == 0) {
                        if (src.isDone() and off >= src.totalFrames().?) {
                            finished = true;
                        } else {
                            return moved;
                        }
                    }
                }
            }

            self.mutex.lockUncancelable(self.io);
            if (self.gen != gen) {
                self.mutex.unlock(self.io);
                continue;
            }
            if (self.cur) |now| {
                if (now.end != spec.end) {
                    self.mutex.unlock(self.io);
                    continue;
                }
            }
            if (finished) {
                self.cur = null;
                self.mutex.unlock(self.io);
                moved = true;
                continue;
            }
            const free_now = self.cap - (self.w - self.r);
            const take: usize = @intCast(@min(@as(u64, n), free_now));
            var i: usize = 0;
            while (i < take) : (i += 1) {
                const p: usize = @intCast((self.w + i) % self.cap);
                self.ring[p * 2] = self.staging[i * 2];
                self.ring[p * 2 + 1] = self.staging[i * 2 + 1];
            }
            if (take > 0) {
                self.marks.append(self.gpa, .{ .pos = self.w, .tag = spec.tag, .frame = off, .len = @intCast(take) }) catch {};
                self.w += take;
                self.cur_off += take;
                moved = true;
            }
            self.mutex.unlock(self.io);
        }
    }
};

const testing = std.testing;
const Store = @import("pcm_store.zig").Store;

fn drain(e: *Engine, out: *std.ArrayList(i16), gpa: Allocator, frames: usize) !void {
    var buf: [1024]i16 = undefined;
    var left = frames;
    while (left > 0) {
        const n: usize = @min(left, 512);
        _ = e.fill();
        e.pull(buf[0 .. n * 2]);
        try out.appendSlice(gpa, buf[0 .. n * 2]);
        left -= n;
    }
}

fn makeSource(gpa: Allocator, io: Io, name: []const u8, frames: u64, seed: i16) !*PcmSource {
    const s = try gpa.create(PcmSource);
    s.* = .{ .gpa = gpa, .io = io, .id = try gpa.dupe(u8, name), .in_path = try gpa.dupe(u8, name), .final_path = try gpa.dupe(u8, name), .part_path = try gpa.dupe(u8, name) };
    const path = try std.fmt.allocPrint(gpa, "/tmp/pq-eng-{s}-{d}", .{ name, frames });
    defer gpa.free(path);
    const f = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true });
    const data = try gpa.alloc(i16, frames * 2);
    defer gpa.free(data);
    for (0..frames) |i| {
        data[i * 2] = seed +% @as(i16, @intCast(i % 20000));
        data[i * 2 + 1] = -data[i * 2];
    }
    try f.writePositionalAll(io, std.mem.sliceAsBytes(data), 0);
    s.reader = f;
    s.ready.store(frames, .release);
    s.total.store(frames, .release);
    s.done.store(true, .release);
    return s;
}

fn freeSource(s: *PcmSource) void {
    if (s.reader) |f| f.close(s.io);
    s.gpa.free(s.id);
    s.gpa.free(s.in_path);
    s.gpa.free(s.final_path);
    s.gpa.free(s.part_path);
    s.gpa.destroy(s);
}

test "segments join sample-exact and positions follow audible audio" {
    const gpa = testing.allocator;
    const io = testing.io;
    const a = try makeSource(gpa, io, "a", 5000, 100);
    defer freeSource(a);
    const b = try makeSource(gpa, io, "b", 7000, 3000);
    defer freeSource(b);
    const e = try Engine.init(gpa, io);
    defer e.deinit();
    try e.playFrom(&.{
        .{ .source = a, .start = 1000, .end = 4000, .tag = 1 },
        .{ .source = b, .start = 2500, .end = null, .tag = 2 },
    }, true);
    var out: std.ArrayList(i16) = .empty;
    defer out.deinit(gpa);
    try drain(e, &out, gpa, 3000 + 4500 + 100);
    for (0..3000) |i| {
        try testing.expectEqual(@as(i16, 100 +% @as(i16, @intCast((1000 + i) % 20000))), out.items[i * 2]);
    }
    for (0..4500) |i| {
        try testing.expectEqual(@as(i16, 3000 +% @as(i16, @intCast((2500 + i) % 20000))), out.items[(3000 + i) * 2]);
    }
    for (out.items[(7500) * 2 ..]) |v| try testing.expectEqual(@as(i16, 0), v);
    try testing.expect(e.snapshot().ended);
}

test "audible position and pause" {
    const gpa = testing.allocator;
    const io = testing.io;
    const a = try makeSource(gpa, io, "p", 20000, 0);
    defer freeSource(a);
    const e = try Engine.init(gpa, io);
    defer e.deinit();
    try e.playFrom(&.{.{ .source = a, .start = 0, .end = null, .tag = 7 }}, true);
    var out: std.ArrayList(i16) = .empty;
    defer out.deinit(gpa);
    try drain(e, &out, gpa, 1500);
    var s = e.snapshot();
    try testing.expectEqual(@as(u64, 7), s.audible.?.tag);
    try testing.expectEqual(@as(u64, 1500), s.audible.?.frame);
    e.setPlaying(false);
    try drain(e, &out, gpa, 512);
    s = e.snapshot();
    try testing.expectEqual(@as(u64, 1500), s.audible.?.frame);
    try testing.expect(!s.playing);
    for (out.items[1500 * 2 ..]) |v| try testing.expectEqual(@as(i16, 0), v);
}

test "a plan that arrives late only replaces segments still ahead" {
    const gpa = testing.allocator;
    const io = testing.io;
    const a = try makeSource(gpa, io, "l1", 70000, 0);
    defer freeSource(a);
    const b = try makeSource(gpa, io, "l2", 70000, 5);
    defer freeSource(b);
    const c3 = try makeSource(gpa, io, "l3", 70000, 9);
    defer freeSource(c3);
    const e = try Engine.init(gpa, io);
    defer e.deinit();
    try e.playFrom(&.{
        .{ .source = a, .end = 60000, .tag = 1 },
        .{ .source = b, .end = 60000, .tag = 2 },
    }, true);
    _ = e.fill();
    const snap = e.snapshot();
    try testing.expectEqual(@as(?u64, 1), snap.last_taken);
    try testing.expect(try e.replaceAhead(1, &.{.{ .source = c3, .end = 60000, .tag = 3 }}));
    try testing.expect(!(try e.replaceAhead(2, &.{})));
    var out: std.ArrayList(i16) = .empty;
    defer out.deinit(gpa);
    try drain(e, &out, gpa, 61000);
    try testing.expectEqual(@as(i16, 0), out.items[0]);
    try testing.expectEqual(@as(i16, 9), out.items[60000 * 2]);
    _ = Store;
}
